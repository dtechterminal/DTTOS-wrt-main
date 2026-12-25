// SPDX-License-Identifier: GPL-2.0-only
/*
 * EcoNet/Airoha EN7571: the TRANSMITTER. Written from the stock phy.ko of
 * the RH821GWV-DG and the GPL-2.0 driver named in en7571-hw.h. Compiled only with
 * EN7571_ALLOW_LASER_TRANSMIT=y, into en7571-laser.ko (package
 * g2425g-gpon-onu).
 *
 * This file never touches the board's transmit-disable pin: gpon-onu.ko owns
 * it, behind its gates (onu-ctl.h). It only looks at the pin, and every step
 * that sets the transmitter up refuses to run unless the pin is an output
 * driven to "off". On an unknown board nothing here works. Also needed:
 *  - laser_unlock=1 at load;
 *  - a calibration with the current, power and burst timing words.
 *
 * Order, as stock: reset, set points, loop limits (en7571_tx_program(), at
 * bind), then for each laser-on en7571_tx_go() with the pin still off, the
 * pin (gpon-onu.ko), en7571_tx_clear_latches().
 *
 * Once a link is there stock takes the chip's own power loops out ("open
 * loop"), sets both currents itself and trims the bias once a second towards
 * the power set point (en7571_Pavg_close_loop) and the modulation every 30 s
 * from the average current (en7571_OPKT). So does en7571_tx_track(), with two
 * limits stock does not have: it moves the current only in O5, when bursts
 * are really sent, and never above 1.6 times the unit's calibrated current.
 *
 * What stock does and this does not: the PRBS burst-timing search (it sends
 * light while calibrating; the unit's stored timing is used instead) and the
 * single and open loop modes with a temperature table.
 */
#include <linux/delay.h>
#include <linux/i2c.h>
#include <linux/io.h>
#include <linux/math64.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/slab.h>

#include "en7571-hw.h"
#include "en7571-tx.h"

static bool laser_unlock;
module_param(laser_unlock, bool, 0444);
MODULE_PARM_DESC(laser_unlock, "allow the laser to be switched on (default: no)");

#define TX_TIA_MUX	0x000	/* [3:1] monitor diode path */
#define TX_T0T1_DELAY	0x008
#define TX_T1C		0x009
#define TX_T0C		0x00a
#define TX_TGEN		0x00b	/* bit 3: extinction control, bit 5: reset */
#define TX_SD_LEVEL	0x00c	/* 9 bits */
#define TX_IBIAS	0x138	/* 12 bits: bias DAC in open loop */
#define TX_IBIAS_MODE	0x13c	/* [1:0] 2: DAC above, 0: the loop */
#define TX_IMOD		0x148	/* the same for the modulation */
#define TX_IMOD_MODE	0x14c
#define TX_PWRADC_CAL	0x03b	/* bit 4: no diode, measure the zero */
#define TX_SAFE		0x101	/* bit 6: clear the safety latch */
#define TX_RESET	0x15d	/* bit 0: run, bit 2: burst control */
#define TX_ROGUE	0x169	/* bit 0: clear the rogue latch */
#define TX_PWRADC_NOW	0x204
#define TX_PWRADC_SUM	0x208
#define TX_IBIAS_MIN	0x222
#define TX_IMOD_MIN	0x226
#define TX_CTRL_EN	0x228	/* bit 0 */
#define TX_LOOP_RUN	0x229	/* bit 0 */
#define TX_IMAX_BIAS	0x240
#define TX_IMAX_MOD	0x244
#define TX_CMD_IAV_IMOD	0x24c
#define TX_FORCE	0x25b
#define TX_CMD_PAV_P1	0x25c
#define TX_FLASH1	0x27c
#define TX_PAV_NOW	0x2a4	/* 12 bits: average power measured */
#define TX_FLASH2	0x280
#define TX_PWRADC_EN	0x2b4
#define TX_SW_RESET	0x300

/* stock's limits for the bias DAC (0x80, 0xf7f), and 49 mA as our own top */
#define TX_IBIAS_FLOOR	0x080
#define TX_IBIAS_CEIL	0x7ff
#define TX_IMOD_FLOOR	0x032

struct en7571_tx {
	struct i2c_client *client;
	int pin;			/* transmit disable, high = off; -1: unknown board */
	void __iomem *gpio;
	u32 zero;			/* monitor diode reading in the dark */
	u16 cal_iav, cal_imod, cal_pav;	/* the unit's set points */
	u16 ibias, imod;		/* what is in the DACs, open loop */
	s32 iav;			/* the average current those make */
	u32 ticks;
	bool programmed, on;
};

/* The GPIO block, only read. Pins 16..31, two mode bits each. */
#define TX_GPIO_BASE	0x1fbf0200
#define TX_GPIO_DATA	0x04
#define TX_GPIO_OE	0x14
#define TX_GPIO_CTRL1	0x20

/* Is the transmit-disable pin an output, driven to "laser off"? */
static bool tx_pin_off(struct en7571_tx *tx)
{
	if (tx->pin < 16 || !tx->gpio)
		return false;
	return (readl(tx->gpio + TX_GPIO_CTRL1) & BIT(2 * (tx->pin - 16))) &&
	       (readl(tx->gpio + TX_GPIO_OE) & BIT(tx->pin)) &&
	       (readl(tx->gpio + TX_GPIO_DATA) & BIT(tx->pin));
}

static int tx_read(struct en7571_tx *tx, u16 reg, void *data, u16 len)
{
	u8 addr[] = { reg >> 8, reg & 0xff };
	struct i2c_msg msgs[] = {
		{ .addr = tx->client->addr, .len = sizeof(addr), .buf = addr },
		{ .addr = tx->client->addr, .flags = I2C_M_RD, .len = len, .buf = data },
	};
	int ret = i2c_transfer(tx->client->adapter, msgs, ARRAY_SIZE(msgs));

	return ret == ARRAY_SIZE(msgs) ? 0 : ret < 0 ? ret : -EIO;
}

static int tx_write(struct en7571_tx *tx, u16 reg, const u8 *data, int len)
{
	u8 buf[6] = { reg >> 8, reg & 0xff };
	int ret;

	if (len > 4)
		return -EINVAL;
	memcpy(buf + 2, data, len);
	ret = i2c_master_send(tx->client, buf, len + 2);
	return ret == len + 2 ? 0 : ret < 0 ? ret : -EIO;
}

static int tx_bits(struct en7571_tx *tx, u16 reg, u8 mask, u8 val)
{
	u8 v;
	int ret = tx_read(tx, reg, &v, 1);

	if (ret)
		return ret;
	v = (v & ~mask) | val;
	return tx_write(tx, reg, &v, 1);
}

/* two 16-bit halves of a register, low half first */
static int tx_write_pair(struct en7571_tx *tx, u16 reg, u16 lo, u16 hi)
{
	u8 b[] = { lo & 0xff, lo >> 8, hi & 0xff, hi >> 8 };

	return tx_write(tx, reg, b, sizeof(b));
}

struct tx_step {
	u16 reg;
	u8 mask, val;
};

static int tx_steps(struct en7571_tx *tx, const struct tx_step *s, int n)
{
	int ret = 0;

	for (; !ret && n; s++, n--)
		ret = tx_bits(tx, s->reg, s->mask, s->val);
	return ret;
}

/* May the transmitter be touched at all? */
static int tx_allowed(struct en7571_tx *tx)
{
	if (laser_unlock && tx->pin >= 0)
		return 0;
	dev_warn_ratelimited(&tx->client->dev, "laser locked: %s\n",
			     laser_unlock ? "unknown board" : "laser_unlock is not set");
	return -EPERM;
}

/* The same, for the steps that need the laser held off by the board. */
static int tx_allowed_dark(struct en7571_tx *tx)
{
	int ret = tx_allowed(tx);

	if (ret || tx_pin_off(tx))
		return ret;
	dev_err(&tx->client->dev, "GPIO %d does not hold the laser off: refusing\n", tx->pin);
	return -EPERM;
}

struct en7571_tx *en7571_tx_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct en7571_tx *tx = devm_kzalloc(dev, sizeof(*tx), GFP_KERNEL);

	if (!tx)
		return ERR_PTR(-ENOMEM);
	tx->client = client;
	tx->pin = -1;
	if (!laser_unlock)
		return tx;
	/* measured on this board: low = laser on, high = off */
	if (of_machine_is_compatible("richerlink,rh821gwv-dg"))
		tx->pin = 16;
	tx->gpio = devm_ioremap(dev, TX_GPIO_BASE, 0x80);
	if (!tx->gpio)
		return ERR_PTR(-ENOMEM);
	dev_warn(dev, "LASER UNLOCKED (GPIO %d: %s)\n", tx->pin,
		 tx_pin_off(tx) ? "held off by the pin" : "the pin does not hold it off");
	return tx;
}

bool en7571_tx_is_on(const struct en7571_tx *tx)
{
	return tx->on;
}

/* Is the pin holding the laser off, so that currents in the chip are dark? */
bool en7571_tx_held_off(struct en7571_tx *tx)
{
	return laser_unlock && tx_pin_off(tx);
}

bool en7571_tx_programmed(const struct en7571_tx *tx)
{
	return tx->programmed;
}

static int tx_open_loop(struct en7571_tx *tx, bool on)
{
	int ret = tx_bits(tx, TX_IBIAS_MODE, 0x03, on ? 0x02 : 0);

	return tx_bits(tx, TX_IMOD_MODE, 0x03, on ? 0x02 : 0) ?: ret;
}

/*
 * The chip side of "laser off": currents to nothing, then the loop stopped
 * and handed back the DACs, as after stock en7571_closeloop_reset(). The pin
 * is the caller's, and comes first there.
 */
int en7571_tx_off(struct en7571_tx *tx)
{
	int ret = 0;

	if (!laser_unlock || tx->pin < 0)
		return 0;	/* nothing here ever switched it on */
	if (tx->on || tx->programmed) {
		ret = tx_bits(tx, TX_LOOP_RUN, 0x01, 0);
		ret = tx_open_loop(tx, false) ?: ret;
	}
	if (ret)
		dev_err(&tx->client->dev, "power loop not stopped (%d)\n", ret);
	tx->on = false;
	return ret;
}

/* stock en7571_sw_reset(), en7571_hw_reset() */
int en7571_tx_reset(struct en7571_tx *tx)
{
	int ret = tx_allowed_dark(tx);

	if (ret)
		return ret;
	tx->on = false;
	tx->programmed = false;
	ret = tx_bits(tx, TX_SW_RESET, 0x07, 0x01);
	usleep_range(1000, 2000);
	ret = ret ?: tx_bits(tx, TX_RESET, 0x01, 0);
	return ret ?: tx_bits(tx, TX_RESET, 0x01, 0x01);
}

/* 1024 samples of the monitor diode, as stock en7571_PWRADC_calibration() */
static int tx_pwradc(struct en7571_tx *tx, u32 *val)
{
	u8 b[4];
	int ret, ret2;

	ret = tx_bits(tx, TX_PWRADC_SUM + 3, 0x07, 0x07);
	ret = ret ?: tx_bits(tx, TX_PWRADC_SUM + 3, 0x80, 0x80);
	msleep(20);
	ret = ret ?: tx_read(tx, TX_PWRADC_SUM, b, sizeof(b));
	ret2 = tx_bits(tx, TX_PWRADC_SUM + 3, 0x07, 0);
	if (ret || ret2)
		return ret ?: ret2;
	if (!(b[2] & 0x10))
		return -ENODATA;
	*val = ((b[2] & 0xf) << 16 | b[1] << 8 | b[0]) >> 4;
	return 0;
}

static int tx_pwradc_sample(struct en7571_tx *tx, u8 path, s32 *val)
{
	u8 b[2];
	int ret;

	ret = tx_bits(tx, TX_TIA_MUX, 0x0e, path);
	/* stock clears the old level between the two samples */
	if (path == 0x02) {
		ret = ret ?: tx_bits(tx, TX_SD_LEVEL, 0xff, 0);
		ret = ret ?: tx_bits(tx, TX_SD_LEVEL + 1, 0x01, 0);
	}
	ret = ret ?: tx_bits(tx, TX_PWRADC_SUM + 3, 0x80, 0x80);
	ret = ret ?: tx_read(tx, TX_PWRADC_NOW, b, sizeof(b));
	if (!ret)
		*val = (b[0] | b[1] << 8) & 0x3ff;
	return ret;
}

/* Level of the "light is being sent" detector, stock en7571_TxSD_level_set() */
static int tx_sd_level(struct en7571_tx *tx, u32 pav)
{
	s32 a, b, level;
	u8 mux;
	int ret, ret2;

	ret = tx_read(tx, TX_TIA_MUX, &mux, 1);
	if (ret)
		return ret;
	ret = tx_pwradc_sample(tx, 0x08, &a);
	ret = ret ?: tx_pwradc_sample(tx, 0x02, &b);
	if (!ret) {
		/* 7/45 * (Pav/4 - zero/64) + 14/9 * (a - b) + 6 */
		level = (s32)div_s64(7 * ((s64)(pav >> 2) - (tx->zero >> 6)) +
				     70 * (s64)(a - b), 45) + 6;
		level = clamp(level, 0, 0x1ff);
		ret = tx_bits(tx, TX_SD_LEVEL, 0xff, level & 0xff);
		ret = ret ?: tx_bits(tx, TX_SD_LEVEL + 1, 0x01, level >> 8);
	}
	ret2 = tx_write(tx, TX_TIA_MUX, &mux, 1);
	return ret ?: ret2;
}

/* The unit's burst timing instead of the search of stock en7571_TGEN(). */
static int tx_burst_timing(struct en7571_tx *tx, u32 word, u32 magic)
{
	int ret;

	ret = tx_bits(tx, TX_T0T1_DELAY, 0xff, magic == EN7571_MAGIC_GPON ? 0xaa : 0x77);
	ret = ret ?: tx_bits(tx, TX_T1C, 0xff, word >> 24);
	ret = ret ?: tx_bits(tx, TX_T0C, 0xff, (word >> 16) & 0xff);
	msleep(10);
	ret = ret ?: tx_bits(tx, TX_TGEN, 0x20, 0x20);
	msleep(10);
	ret = ret ?: tx_bits(tx, TX_TGEN, 0x20, 0);
	msleep(10);
	return ret ?: tx_bits(tx, TX_TGEN, 0x08, 0x08);
}

/* Everything of stock en7571_init() that belongs to the laser. Pin asserted. */
int en7571_tx_program(struct en7571_tx *tx, const u32 *cal)
{
	/* stock en7571_reg_init(): limits and steps of the power loop */
	static const struct tx_step loop[] = {
		{ TX_IBIAS_MIN, 0xff, 0x80 }, { TX_IBIAS_MIN + 1, 0x0f, 0x00 },
		{ TX_IMOD_MIN, 0xff, 0x32 }, { TX_IMOD_MIN + 1, 0x0f, 0x00 },
		{ 0x234, 0x03, 0x02 }, { 0x235, 0x3f, 0x3f },
		{ 0x236, 0x3f, 0x25 }, { 0x237, 0x3f, 0x3f },
		{ 0x238, 0x3f, 0x25 }, { 0x239, 0x3f, 0x3f }, { 0x23a, 0x3f, 0x25 },
		{ 0x248, 0xff, 0x04 }, { 0x249, 0xff, 0x02 }, { 0x24b, 0x07, 0x01 },
		{ TX_FORCE, 0x03, 0x03 },
		{ 0x23c, 0xff, 0x07 }, { 0x23d, 0x03, 0x00 },
		{ 0x22c, 0x07, 0x07 }, { 0x22f, 0x3f, 0x02 },
		{ 0x263, 0x07, 0x03 },
		{ 0x256, 0xff, 0x00 }, { 0x257, 0xff, 0x00 },
		{ 0x252, 0x7f, 0x00 },
		{ 0x230, 0x01, 0x00 },
	};
	/* stock en7571_link_reg(1) on this chip revision */
	static const struct tx_step link[] = {
		{ 0x236, 0x3f, 0x00 }, { 0x23a, 0x3f, 0x00 }, { 0x238, 0x3f, 0x00 },
		{ TX_T0T1_DELAY, 0x0f, 0x00 },
		{ TX_RESET, 0x04, 0x04 },
	};
	u32 current_w = en7571_cal(cal, EN7571_CAL_IAV_IMOD);
	u32 power_w = en7571_cal(cal, EN7571_CAL_PAV_P1);
	u32 timing_w = en7571_cal(cal, EN7571_CAL_T0C_T1C);
	u32 mode = en7571_cal(cal, EN7571_CAL_LOOP);
	u16 iav = (current_w >> 16) & 0xfff, imod = current_w & 0xfff;
	u16 pav = (power_w >> 16) & 0xfff, p1 = power_w & 0x3ff;
	u8 b[4];
	int ret;

	ret = tx_allowed_dark(tx);
	if (ret)
		return ret;
	if (!en7571_cal_ok(cal) || !iav || !imod || !pav || !p1 ||
	    current_w == EN7571_CAL_UNSET || power_w == EN7571_CAL_UNSET ||
	    timing_w == EN7571_CAL_UNSET || !(timing_w >> 24) || !((timing_w >> 16) & 0xff)) {
		dev_err(&tx->client->dev, "no usable laser calibration\n");
		return -ENODATA;
	}
	if (mode == 1 || mode == 2)
		return -EOPNOTSUPP;	/* single and open loop */

	ret = tx_bits(tx, TX_CTRL_EN, 0x01, 0x01);
	ret = ret ?: tx_bits(tx, TX_PWRADC_CAL, 0x10, 0x10);
	ret = ret ?: tx_pwradc(tx, &tx->zero);
	ret = ret ?: tx_bits(tx, TX_PWRADC_CAL, 0x10, 0);
	ret = ret ?: tx_bits(tx, TX_TIA_MUX, 0x0e, 0);
	ret = ret ?: tx_bits(tx, TX_PWRADC_EN, 0x03, 0x01);
	ret = ret ?: tx_burst_timing(tx, timing_w, en7571_cal(cal, EN7571_CAL_MAGIC));
	ret = ret ?: tx_write_pair(tx, TX_IMAX_BIAS, 0, 0xfff);
	ret = ret ?: tx_write_pair(tx, TX_IMAX_MOD, 0, 0xfff);
	ret = ret ?: tx_steps(tx, loop, ARRAY_SIZE(loop));
	ret = ret ?: tx_write_pair(tx, TX_CMD_IAV_IMOD, iav, imod);
	ret = ret ?: tx_write_pair(tx, TX_FLASH1, iav, imod);
	ret = ret ?: tx_write_pair(tx, TX_CMD_PAV_P1, pav, p1);
	ret = ret ?: tx_write_pair(tx, TX_FLASH2, p1, pav);
	ret = ret ?: tx_sd_level(tx, pav);
	ret = ret ?: tx_steps(tx, link, ARRAY_SIZE(link));
	/* the set points must read back before any current may flow */
	ret = ret ?: tx_read(tx, TX_CMD_IAV_IMOD, b, sizeof(b));
	if (!ret && ((b[0] | b[1] << 8) != iav || (b[2] | b[3] << 8) != imod))
		ret = -EIO;
	ret = ret ?: tx_read(tx, TX_CMD_PAV_P1, b, sizeof(b));
	if (!ret && ((b[0] | b[1] << 8) != pav || (b[2] | b[3] << 8) != p1))
		ret = -EIO;
	tx->cal_iav = iav;
	tx->cal_imod = imod;
	tx->cal_pav = pav;
	tx->programmed = !ret;
	/* as stock's start-up; the fault latch stays set as long as the pin
	 * holds the laser off, so gpon-onu.ko has it cleared again after that */
	return ret ?: en7571_tx_clear_latches(tx);
}

/* stock en7571_RogueONU_clear(), en7571_safe_circuit_reset() */
int en7571_tx_clear_latches(struct en7571_tx *tx)
{
	int ret = tx_allowed(tx);

	if (ret)
		return ret;
	if (!tx->programmed)
		return -EPERM;
	ret = tx_bits(tx, TX_ROGUE, 0x01, 0x01);
	return ret ?: tx_bits(tx, TX_SAFE, 0x40, 0x40);
}

/* --- currents, open loop ------------------------------------------------- */
/* One DAC step: 0.02442 mA for the bias, 0.02198 for modulation and average. */
static s32 tx_iav(s32 ibias, s32 imod)
{
	return (ibias * 2442 + 1099) / 2198 + imod / 2;
}

static s32 tx_ibias(s32 iav, s32 imod)
{
	return ((2 * iav - imod) * 1099 + 1221) / 2442;
}

/*
 * A 12-bit DAC takes two bytes. Going through 0x1ff -> 0x200 in either
 * direction, write them so that the value in between is too low, never too
 * high (stock stops the MAC's transmitter for a moment instead).
 */
static int tx_dac(struct en7571_tx *tx, u16 reg, u16 old, u16 val)
{
	u8 lo = val & 0xff, hi = val >> 8 & 0x0f;
	int ret;

	if (val >> 8 == old >> 8)
		return tx_write(tx, reg, &lo, 1);
	if (val > old) {
		ret = tx_write(tx, reg, &lo, 1);
		return ret ?: tx_bits(tx, reg + 1, 0x0f, hi);
	}
	ret = tx_bits(tx, reg + 1, 0x0f, hi);
	return ret ?: tx_write(tx, reg, &lo, 1);
}

/*
 * Loop on, then straight to open loop with the unit's own currents, all with
 * the pin still at "off". Stock reaches the same state in two steps: closed
 * loop from start-up, open loop at the first downstream sync.
 */
int en7571_tx_go(struct en7571_tx *tx)
{
	int ret = tx_allowed_dark(tx), i;
	u32 adc = 0;
	s32 ibias;

	if (ret)
		return ret;
	if (!tx->programmed)
		return -EPERM;
	ibias = tx_ibias(tx->cal_iav, tx->cal_imod);
	if (ibias < TX_IBIAS_FLOOR || ibias > TX_IBIAS_CEIL)
		return -ERANGE;
	ret = tx_dac(tx, TX_IBIAS, 0xfff, ibias);
	ret = ret ?: tx_dac(tx, TX_IMOD, 0xfff, tx->cal_imod);
	ret = ret ?: tx_open_loop(tx, true);
	ret = ret ?: en7571_tx_clear_latches(tx);
	ret = ret ?: tx_bits(tx, TX_LOOP_RUN, 0x01, 0x01);
	if (ret) {
		en7571_tx_off(tx);
		return ret;
	}
	/*
	 * The monitor diode's reading is a held level that only bursts renew:
	 * after a session it takes seconds to run down. Wait for that with the
	 * pin still off, so that what is measured from here on is new light.
	 */
	for (i = 0; !ret && i < 100; i++) {
		ret = tx_pwradc(tx, &adc);
		if (ret == -ENODATA)
			ret = 0;
		else if (!ret && adc <= tx->zero)
			break;
	}
	if (ret) {
		en7571_tx_off(tx);
		return ret;
	}
	tx->ibias = ibias;
	tx->imod = tx->cal_imod;
	tx->iav = tx->cal_iav;
	tx->ticks = 0;
	tx->on = true;
	return 0;
}

/* Two readings that agree in the high byte, or the third (stock info(7)). */
static int tx_pav(struct en7571_tx *tx, s32 *val)
{
	u8 a[2], b[2];
	int ret = tx_read(tx, TX_PAV_NOW, a, 2);

	ret = ret ?: tx_read(tx, TX_PAV_NOW, b, 2);
	if (!ret && a[1] != b[1])
		ret = tx_read(tx, TX_PAV_NOW, b, 2);
	*val = (b[0] | b[1] << 8) & 0xfff;
	return ret;
}

/* Once a second in O5. Caller holds the driver's lock. */
int en7571_tx_track(struct en7571_tx *tx)
{
	s32 pav, delta, iav, want, limit = tx->cal_iav * 8 / 5;
	int ret;

	if (!tx->on)
		return 0;
	if (tx->ticks++ % 30 == 27) {
		/* stock en7571_OPKT(), KT mode 1 with its default 0x00060020 */
		delta = tx->iav - tx->cal_iav;
		want = (s32)((s64)tx->cal_imod * (131072 + delta * (delta < 0 ? 6 : 32)) >> 17);
		want = clamp(want, TX_IMOD_FLOOR, (s32)tx->cal_imod * 5 / 4);
		if (want == tx->imod)
			return 0;
		ret = tx_dac(tx, TX_IMOD, tx->imod, want);
		if (ret)
			return ret;
		tx->imod = want;
		tx->iav = tx_iav(tx->ibias, tx->imod);
		return 0;
	}
	ret = tx_pav(tx, &pav);
	if (ret)
		return ret;
	delta = tx->cal_pav - pav;
	if (!delta || !pav)	/* no reading: no reason to turn it up */
		return 0;
	iav = min(tx->iav + (delta < 0 ? -4 : 4), limit);
	want = clamp(tx_ibias(iav, tx->imod), TX_IBIAS_FLOOR, TX_IBIAS_CEIL);
	/* stock's hysteresis: no change of the high byte for a small error */
	if (want == tx->ibias || (want >> 8 != tx->ibias >> 8 && abs(delta) < 0x10))
		return 0;
	ret = tx_dac(tx, TX_IBIAS, tx->ibias, want);
	if (ret)
		return ret;
	tx->ibias = want;
	tx->iav = tx_iav(tx->ibias, tx->imod);
	return 0;
}

/* Light by the laser's monitor diode, stock en7571_TxPower_get_8472(). */
int en7571_tx_power(struct en7571_tx *tx, const u32 *cal, u32 *uw)
{
	u32 w = en7571_cal(cal, EN7571_CAL_TX_POINT), adc;
	s32 span = (s32)(w & 0xffff) - (s32)tx->zero;
	int ret;

	if (w == EN7571_CAL_UNSET || span <= 0 || !tx->programmed)
		return -ENODATA;
	ret = tx_pwradc(tx, &adc);
	if (ret)
		return ret;
	/* the point's high half is mW x100 */
	*uw = adc > tx->zero ? (u32)div_s64((s64)(adc - tx->zero) * (w >> 16) * 10, span) : 0;
	return 0;
}

void en7571_tx_show(const struct en7571_tx *tx, struct en7571_tx_info *i)
{
	i->programmed = tx->programmed;
	i->on = tx->on;
	i->ibias = tx->ibias;
	i->imod = tx->imod;
	i->iav_percent = tx->cal_iav ? 100 * tx->iav / tx->cal_iav : 0;
	i->power_target = tx->cal_pav;
}
