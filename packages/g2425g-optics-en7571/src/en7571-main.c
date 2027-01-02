// SPDX-License-Identifier: GPL-2.0-only
/*
 * EcoNet/Airoha EN7571 optics (laser driver, receiver, photodiode bias) as
 * an optical frontend, RECEIVE-ONLY. For the Richerlink RH821GWV-DG, where the
 * build with the transmitter runs on a live line.
 *
 * It also takes the EN7570 (en7570-hw.h), UNTESTED: no router with one has run
 * this. Only the receive-only build does; the other one refuses that chip.
 *
 * Why this cannot switch the laser on:
 *  - en7571_update() is the only function that writes to the chip. It takes
 *    a byte address and a bit mask and refuses whatever is not in
 *    en7571_rx_fields[] (en7571-hw.h); no transmitter register is in there.
 *    On an EN7570 it also takes en7570_off_steps[]: no current, loops out;
 *  - ->tx_enable(true) and ->tx_rearm() return -EPERM;
 *  - no GPIO is requested: the board's transmit-disable pin is not touched;
 * That is this file as en7571.ko. The other build, en7571-laser.ko, is the
 * chip half of the transmit-capable ONU (package g2425g-gpon-onu): there
 * gpon-onu.ko switches the laser, through the ops table at the end.
 *  - en7571-tx.c, which does have the transmitter's registers, is compiled
 *    only with EN7571_ALLOW_LASER_TRANSMIT=y (see Kbuild), into a module
 *    with another name.
 *
 * Loading the module only reads (an EN7570's laser is also set to no current).
 * Two steps are then asked for by hand, so
 * that each can be judged on its own (sysfs, on the I2C device):
 *   echo 1 > ddm_start   ADC references, temperature trim, RSSI zero:
 *                        temperature, supply and RX power become valid
 *   echo 1 > rx_start    loss-of-signal detector, then the photodiode bias,
 *                        which follows the temperature from then on
 *   echo 0 > rx_start    photodiode bias off
 * Both refuse to run while the chip shows any laser current.
 */
#include <linux/debugfs.h>
#include <linux/delay.h>
#include <linux/i2c.h>
#include <linux/math64.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/nvmem-consumer.h>
#include <linux/optical_frontend.h>
#include <linux/seq_file.h>
#include <linux/slab.h>
#include <linux/workqueue.h>

#include "en7571-hw.h"
#include "en7570-hw.h"
#ifdef EN7571_ALLOW_LASER_TRANSMIT
#include <linux/of.h>
#include "en7571-tx.h"
#include "onu-optics.h"
#define EN7571_BUILD	"LASER-TRANSMIT"
#define EN7571_DRIVER	"en7571-laser"
#else
#define EN7571_BUILD	"rx-only"
#define EN7571_DRIVER	"en7571"
#endif
#define EN7571_VERSION	"0.1"

/* Stock tracks the photodiode bias once a minute. */
#define EN7571_APD_PERIOD	(60 * HZ)

struct en7571 {
	struct i2c_client *client;
	struct optical_frontend *frontend;
	struct delayed_work apd_work;
	struct dentry *debugfs;
	struct mutex lock;		/* the chip: multiplexer, triggers */
	u8 id, rev;
	u8 open;			/* EN7571_GRP_* that may be written */
	bool cal_ok;
	bool ddm_on, rx_on;
	u32 cal[EN7571_CAL_WORDS];
	struct en7571_adc adc;
	s32 efuse_mc;
	u32 rssi_vref;
	s32 apd_mv;
	int apd_code;
	unsigned int writes;
#ifdef EN7571_ALLOW_LASER_TRANSMIT
	struct en7571_tx *tx;
	int setup;			/* 0: the chip is set up for the laser */
	u32 polls;
	struct onu_optics_ddm ddm;	/* what is not read every time */
#endif
};

/* Nothing of the EN7570 is in the build that can send. */
static inline bool is_en7570(const struct en7571 *priv)
{
#ifdef EN7571_ALLOW_LASER_TRANSMIT
	return false;
#else
	return priv->rev < EN7571_REV_MIN;
#endif
}

static int en7571_read(struct en7571 *priv, u16 reg, void *data, u16 len)
{
	u8 addr[] = { reg >> 8, reg & 0xff };
	struct i2c_msg msgs[] = {
		{ .addr = priv->client->addr, .len = sizeof(addr), .buf = addr },
		{ .addr = priv->client->addr, .flags = I2C_M_RD, .len = len, .buf = data },
	};
	int ret = i2c_transfer(priv->client->adapter, msgs, ARRAY_SIZE(msgs));

	return ret == ARRAY_SIZE(msgs) ? 0 : ret < 0 ? ret : -EIO;
}

/*
 * The one place that writes: the bits @mask of byte @reg become @val, the
 * others are written back as read. Caller holds priv->lock.
 */
static int en7571_update(struct en7571 *priv, u16 reg, u8 mask, u8 val)
{
	u8 buf[] = { reg >> 8, reg & 0xff, 0 };
	int ret;

	if (WARN_ON_ONCE((val & ~mask) ||
			 !(en7571_rx_write_ok(reg, mask, priv->open) ||
			   (is_en7570(priv) && en7570_off_write_ok(reg, mask, val)))))
		return -EPERM;
	ret = en7571_read(priv, reg, &buf[2], 1);
	if (ret)
		return ret;
	buf[2] = (buf[2] & ~mask) | val;
	ret = i2c_master_send(priv->client, buf, sizeof(buf));
	if (ret != sizeof(buf))
		return ret < 0 ? ret : -EIO;
	priv->writes++;
	return 0;
}

static int en7571_read12(struct en7571 *priv, u16 reg, u32 *val)
{
	u8 b[2];
	int ret = en7571_read(priv, reg, b, sizeof(b));

	*val = (b[0] | b[1] << 8) & 0xfff;
	return ret;
}

struct en7571_laser {
	u32 ibias, imod;
	u8 safe, stat, loop;
};

static int en7571_laser_read(struct en7571 *priv, struct en7571_laser *l)
{
	int ret;

	memset(l, 0, sizeof(*l));
	ret = en7571_read12(priv, EN7571_REG_IBIAS_NOW, &l->ibias);
	ret = ret ?: en7571_read12(priv, EN7571_REG_IMOD_NOW, &l->imod);
	ret = ret ?: en7571_read(priv, EN7571_REG_SAFE, &l->safe, 1);
	ret = ret ?: en7571_read(priv, EN7571_REG_TX_STAT, &l->stat, 1);
	if (is_en7570(priv)) {
		u8 bias = 0, mod = 0;

		ret = ret ?: en7571_read(priv, EN7570_REG_IBIAS_MODE, &bias, 1);
		ret = ret ?: en7571_read(priv, EN7570_REG_IMOD_MODE, &mod, 1);
		/* anything but "open loop" may set a current by itself */
		l->loop = (bias & EN7570_MODE_MASK) == EN7570_MODE_OPEN &&
			  (mod & EN7570_MODE_MASK) == EN7570_MODE_OPEN ? 0 : EN7571_LOOP_RUN;
		l->stat &= ~EN7571_TX_SD;	/* not known on this chip */
		return ret;
	}
	return ret ?: en7571_read(priv, EN7571_REG_LOOP, &l->loop, 1);
}

/*
 * No laser current and no power loop? After a warm start from the stock
 * firmware the chip can still hold stock's transmitter settings; only taking
 * the power away clears them for sure.
 */
static bool en7571_laser_dark(const struct en7571_laser *l)
{
	return !l->ibias && !l->imod && !(l->stat & EN7571_TX_SD) &&
	       !(l->loop & EN7571_LOOP_RUN);
}

/* Both laser currents of an EN7570 to 0, and read back. */
static int en7570_laser_off(struct en7571 *priv)
{
	const struct en7570_off_step *s = en7570_off_steps;
	struct en7571_laser l;
	int i, ret = 0, err;

	/* every step, also after a failed one: each of them only takes away */
	for (i = 0; i < ARRAY_SIZE(en7570_off_steps); i++, s++) {
		err = en7571_update(priv, s->reg, s->mask, s->val);
		ret = ret ?: err;
	}
	usleep_range(1000, 2000);
	ret = ret ?: en7571_laser_read(priv, &l);
	return ret ?: en7571_laser_dark(&l) ? 0 : -EBUSY;
}

static int en7571_need_dark(struct en7571 *priv)
{
	struct en7571_laser l;
	int ret;

#ifdef EN7571_ALLOW_LASER_TRANSMIT
	/* the ONU's own laser, or currents that cannot get out */
	if (en7571_tx_is_on(priv->tx) || en7571_tx_held_off(priv->tx))
		return 0;
#endif
	ret = en7571_laser_read(priv, &l);
	if (ret)
		return ret;
	if (en7571_laser_dark(&l))
		return 0;
	if (is_en7570(priv)) {
		/* the chip restarted, or never took it: take it back, go on without */
		ret = en7570_laser_off(priv);
		dev_warn(&priv->client->dev,
			 "transmitter not idle (bias %#x, modulation %#x, loop %u): switched off (%d)\n",
			 l.ibias, l.imod, l.loop, ret);
		return -EBUSY;
	}
	dev_warn(&priv->client->dev,
		 "transmitter not idle (bias %#x, modulation %#x, loop %u, light %u): unplug the power for 10 s first\n",
		 l.ibias, l.imod, l.loop & EN7571_LOOP_RUN, !!(l.stat & EN7571_TX_SD));
	return -EBUSY;
}

/* --- ADC ---------------------------------------------------------------- */
static int en7571_adc_latch(struct en7571 *priv, u32 *code)
{
	u8 b[2];
	int ret;

	ret = en7571_update(priv, EN7571_REG_ADC_LATCH, 0x10, 0x10);
	ret = ret ?: en7571_read(priv, EN7571_REG_ADC_SAMPLE, b, sizeof(b));
	if (!ret)
		*code = b[0] | b[1] << 8;
	return ret;
}

/* The mean of @n samples of an input: bits @on of @reg select it. */
static int en7571_adc_input(struct en7571 *priv, u16 reg, u8 mask, u8 on, int n, u32 *code)
{
	u32 sum = 0, v = 0;
	int i, ret, ret2;

	ret = en7571_update(priv, reg, mask, on);
	for (i = 0; !ret && i < n; i++) {
		ret = en7571_adc_latch(priv, &v);
		sum += v;
	}
	ret2 = en7571_update(priv, reg, mask, 0);
	*code = (sum + n / 2) / n;
	return ret ?: ret2;
}

static int en7571_read_temp(struct en7571 *priv, s32 *chip_mc)
{
	u32 code;
	int ret;

	ret = en7571_adc_input(priv, EN7571_REG_ADC_MUX, EN7571_MUX_MASK,
			       EN7571_MUX_TEMP, is_en7570(priv) ? EN7570_TEMP_SAMPLES : 1, &code);
	if (ret)
		return ret;
	if (is_en7570(priv))
		*chip_mc = en7570_chip_mc(priv->cal, en7571_adc_uv(&priv->adc, code));
	else
		*chip_mc = en7571_chip_mc(en7571_adc_uv(&priv->adc, code), priv->efuse_mc);
	return en7571_temp_sane(*chip_mc) ? 0 : -ERANGE;
}

static int en7571_read_supply(struct en7571 *priv, u32 *uv)
{
	u32 code;
	int ret, ret2;

	ret = en7571_update(priv, EN7571_REG_LA_VCC, 0x10, 0x10);
	ret = ret ?: en7571_adc_input(priv, EN7571_REG_ADC_MUX, EN7571_MUX_MASK,
				      EN7571_MUX_VCC, 1, &code);
	ret2 = en7571_update(priv, EN7571_REG_LA_VCC, 0x10, 0);
	if (!ret && !ret2)
		*uv = en7571_supply_uv(en7571_adc_uv(&priv->adc, code));
	return ret ?: ret2;
}

/* The same on an EN7570: a few samples of the ADC (stock mt7570_RSSI_current()). */
static int en7570_read_rssi(struct en7571 *priv, u32 *rssi)
{
	u32 avg = 0, sum, v = 0;
	int gain, i, ret, ret2;

	ret = en7571_update(priv, EN7571_REG_ADC_MUX, EN7571_MUX_MASK, EN7571_MUX_RSSI);
	for (gain = EN7571_RSSI_GAIN_MAX; !ret; gain--) {
		ret = en7571_update(priv, EN7571_REG_RSSI_GAIN, 0x07, gain);
		for (i = 0, sum = 0; !ret && i < EN7570_RSSI_SAMPLES; i++) {
			ret = en7571_adc_latch(priv, &v);
			sum += v;
		}
		avg = (sum + EN7570_RSSI_SAMPLES / 2) / EN7570_RSSI_SAMPLES;
		if (!gain || en7571_rssi_enough(priv->rssi_vref, avg))
			break;
	}
	ret2 = en7571_update(priv, EN7571_REG_RSSI_GAIN, 0x07, EN7571_RSSI_GAIN_MAX);
	ret2 = en7571_update(priv, EN7571_REG_ADC_MUX, EN7571_MUX_MASK, 0) ?: ret2;
	if (ret || ret2)
		return ret ?: ret2;
	*rssi = en7571_rssi(priv->rssi_vref, avg, gain);
	return 0;
}

/* Current of the receiving photodiode: 1024 samples, from the top gain down. */
static int en7571_read_rssi(struct en7571 *priv, u32 *rssi)
{
	int gain, got = -1, ret, ret2;
	u32 avg = 0;
	u8 b[4];

	if (is_en7570(priv))
		return en7570_read_rssi(priv, rssi);
	ret = en7571_update(priv, EN7571_REG_ADC_MUX, EN7571_MUX_MASK, EN7571_MUX_RSSI);
	ret = ret ?: en7571_update(priv, EN7571_REG_RSSI_CTRL, 0x70, EN7571_RSSI_1024);
	for (gain = EN7571_RSSI_GAIN_MAX; !ret && gain >= 0; gain--) {
		ret = en7571_update(priv, EN7571_REG_RSSI_GAIN, 0x07, gain);
		ret = ret ?: en7571_update(priv, EN7571_REG_RSSI_CTRL,
					   EN7571_RSSI_START, EN7571_RSSI_START);
		if (ret)
			break;
		msleep(20);
		ret = en7571_read(priv, EN7571_REG_RSSI_SUM, b, sizeof(b));
		if (ret || !(b[2] & EN7571_RSSI_VALID))
			continue;
		avg = ((b[2] & 0xf) << 16 | b[1] << 8 | b[0]) >> 10;
		got = gain;
		if (en7571_rssi_enough(priv->rssi_vref, avg))
			break;
	}
	ret2 = en7571_update(priv, EN7571_REG_RSSI_CTRL, 0x70, 0);
	ret2 = en7571_update(priv, EN7571_REG_RSSI_GAIN, 0x07, EN7571_RSSI_GAIN_MAX) ?: ret2;
	ret2 = en7571_update(priv, EN7571_REG_ADC_MUX, EN7571_MUX_MASK, 0) ?: ret2;
	if (ret || ret2)
		return ret ?: ret2;
	if (got < 0)
		return -ENODATA;
	*rssi = en7571_rssi(priv->rssi_vref, avg, got);
	return 0;
}

/* Step 1: the ADC part of stock en7571_init(). Caller holds priv->lock. */
static int en7571_ddm_start(struct en7571 *priv)
{
	struct device *dev = &priv->client->dev;
	u32 bg1v76, bg0v875, vzero;
	s32 mc;
	u8 v;
	int ret, ret2;

	ret = en7571_need_dark(priv);
	if (ret)
		return ret;
	priv->ddm_on = false;
	priv->open |= EN7571_GRP_ADC;

	ret = en7571_adc_input(priv, EN7571_REG_ADC_MUX, EN7571_MUX_MASK,
			       EN7571_MUX_BG1V76, 8, &bg1v76);
	ret = ret ?: en7571_adc_input(priv, EN7571_REG_ADC_BG, EN7571_BG0V875,
				      EN7571_BG0V875, 8, &bg0v875);
	if (ret)
		return ret;
	if (!en7571_adc_line(&priv->adc, bg1v76, bg0v875)) {
		dev_warn(dev, "ADC references make no sense (%#x, %#x)\n", bg1v76, bg0v875);
		return -ERANGE;
	}

	ret = en7571_update(priv, EN7571_REG_RSSI_MODE, 0x50, 0x50);
	ret = ret ?: en7571_adc_input(priv, EN7571_REG_ADC_MUX, EN7571_MUX_MASK,
				      EN7571_MUX_RSSI, 1, &priv->rssi_vref);
	ret = ret ?: en7571_update(priv, EN7571_REG_RSSI_MODE, 0x40, 0);
	ret = ret ?: en7571_adc_input(priv, EN7571_REG_ADC_MUX, EN7571_MUX_MASK,
				      EN7571_MUX_RSSI, 1, &vzero);
	ret2 = en7571_update(priv, EN7571_REG_RSSI_MODE, 0x50, 0);
	if (ret || ret2)
		return ret ?: ret2;
	if (vzero <= priv->rssi_vref)
		dev_warn(dev, "RSSI calibration failed (%#x, %#x)\n", priv->rssi_vref, vzero);

	if (!is_en7570(priv)) {		/* which has no such trim */
		ret = en7571_update(priv, EN7571_REG_EFUSE_TRIG, 0x01, 0x01);
		if (ret)
			return ret;
		msleep(50);
		ret = en7571_read(priv, EN7571_REG_EFUSE, &v, 1);
		if (ret)
			return ret;
		priv->efuse_mc = en7571_efuse_mc(v);
	}

	ret = en7571_read_temp(priv, &mc);
	if (ret) {
		dev_warn(dev, "temperature makes no sense (%d)\n", ret);
		return ret;
	}
	priv->ddm_on = true;
	dev_info(dev, "ADC ready: references %#x and %#x, RSSI zero %#x, chip %d mdegC\n",
		 bg1v76, bg0v875, priv->rssi_vref, mc);
	return 0;
}

/* --- receiver ------------------------------------------------------------ */
static void en7571_apd_off(struct en7571 *priv)
{
	if (!(priv->open & EN7571_GRP_APD))
		return;
	if (en7571_update(priv, EN7571_REG_APD_EN, 0x01, 0) |
	    en7571_update(priv, EN7571_REG_APD_DAC, 0xff, 0))
		dev_err(&priv->client->dev, "could not switch the photodiode bias off\n");
	priv->rx_on = false;
	priv->apd_code = 0;
	priv->apd_mv = 0;
	priv->open &= ~EN7571_GRP_APD;
}

static int en7571_apd_set(struct en7571 *priv)
{
	s32 mc, mv = 0;
	int code, ret;

	ret = en7571_read_temp(priv, &mc);
	if (ret)
		return ret;
	if (is_en7570(priv))
		code = en7570_apd_code(priv->cal, en7570_bosa_mc(priv->cal, mc), &mv);
	else
		code = en7571_apd_code(priv->cal, en7571_bosa_mc(priv->cal, mc), &mv);
	if (code < 0)
		return code;
	ret = en7571_update(priv, EN7571_REG_APD_DAC, 0xff, code);
	if (ret)
		return ret;
	priv->apd_code = code;
	priv->apd_mv = mv;
	return 0;
}

/*
 * Step 2. The detector as in stock en7571_LOS_level_set(). For the
 * photodiode the DAC is written before the bias is switched on; stock does
 * it the other way round, with whatever the DAC held.
 */
static int en7571_rx_start(struct en7571 *priv)
{
	struct device *dev = &priv->client->dev;
	u8 los, sd;
	int ret;

	if (!priv->ddm_on)
		return -EAGAIN;		/* the bias needs the temperature */
	if (!priv->cal_ok) {
		dev_warn(dev, "no calibration for this unit: receiver stays off\n");
		return -ENODATA;
	}
	ret = en7571_need_dark(priv);
	if (ret)
		return ret;

	priv->open |= EN7571_GRP_LOS;
	if (is_en7570(priv)) {
		en7570_los_thresholds(priv->cal, &los, &sd);
		ret = en7571_update(priv, EN7571_REG_RSSI_GAIN, 0x07, EN7571_RSSI_GAIN_MAX);
	} else {
		en7571_los_thresholds(priv->cal, &los, &sd);
	}
	ret = ret ?: en7571_update(priv, EN7571_REG_LOS_CAL, 0x01, 0x01);
	ret = ret ?: en7571_update(priv, EN7571_REG_LOS_STABLE, 0x1f, 0x1f);
	ret = ret ?: en7571_update(priv, EN7571_REG_LOS_ADC2, 0x04, 0x04);
	ret = ret ?: en7571_update(priv, EN7571_REG_LOS_ADC1, 0x40, 0x40);
	ret = ret ?: en7571_update(priv, EN7571_REG_LOS_CONF, 0x1f, 0x1f);
	ret = ret ?: en7571_update(priv, EN7571_REG_LOS_COUNT, 0x7f, 0x05);
	ret = ret ?: en7571_update(priv, EN7571_REG_LOS_THR, 0x7f, los);
	ret = ret ?: en7571_update(priv, EN7571_REG_SD_THR, 0x7f, sd);
	if (ret)
		return ret;

	priv->open |= EN7571_GRP_APD;
	ret = en7571_apd_set(priv);
	ret = ret ?: en7571_update(priv, EN7571_REG_APD_SOFT, 0x20, 0x20);
	ret = ret ?: en7571_update(priv, EN7571_REG_APD_EN, 0x01, 0x01);
	ret = ret ?: en7571_need_dark(priv);
	if (ret) {
		dev_err(dev, "photodiode bias not started (%d)\n", ret);
		en7571_apd_off(priv);
		return ret;
	}
	priv->rx_on = true;
	schedule_delayed_work(&priv->apd_work, EN7571_APD_PERIOD);
	dev_info(dev, "receiver on: photodiode bias %d mV (code %#x)\n",
		 priv->apd_mv, priv->apd_code);
	return 0;
}

static void en7571_apd_work(struct work_struct *work)
{
	struct en7571 *priv = container_of(to_delayed_work(work), struct en7571, apd_work);
	int ret;

	mutex_lock(&priv->lock);
	if (priv->rx_on) {
		ret = en7571_need_dark(priv) ?: en7571_apd_set(priv);
		if (ret) {
			dev_err(&priv->client->dev,
				"photodiode bias switched off (%d)\n", ret);
			en7571_apd_off(priv);
		} else {
			schedule_delayed_work(&priv->apd_work, EN7571_APD_PERIOD);
		}
	}
	mutex_unlock(&priv->lock);
}

static void en7571_quiet(void *data)
{
	struct en7571 *priv = data;

	cancel_delayed_work_sync(&priv->apd_work);
	mutex_lock(&priv->lock);
#ifdef EN7571_ALLOW_LASER_TRANSMIT
	en7571_tx_off(priv->tx);
#endif
	en7571_apd_off(priv);
	mutex_unlock(&priv->lock);
}

/* --- optical frontend ---------------------------------------------------- */
static int en7571_set_mode(struct optical_frontend *frontend,
			   const struct optical_frontend_mode *mode)
{
	if (mode->protocol != OPTICAL_FRONTEND_PROTO_GPON ||
	    mode->tx_rate != 1244160000ULL || mode->rx_rate != 2488320000ULL ||
	    mode->flags != OPTICAL_FRONTEND_MODE_BURST_TX)
		return -EOPNOTSUPP;
	return 0;
}

static int en7571_tx_enable(struct optical_frontend *frontend, bool enable)
{
	struct en7571 *priv = optical_frontend_get_drvdata(frontend);

	if (!enable)
		return 0;	/* nothing here ever switched anything on */
	dev_warn_ratelimited(&priv->client->dev,
			     EN7571_BUILD " build: refusing to switch the laser on from here\n");
	return -EPERM;
}

static int en7571_tx_rearm(struct optical_frontend *frontend)
{
	struct en7571 *priv = optical_frontend_get_drvdata(frontend);

	dev_warn_ratelimited(&priv->client->dev,
			     EN7571_BUILD " build: refusing to re-arm the laser from here\n");
	return -EPERM;
}

static int en7571_get_state(struct optical_frontend *frontend,
			    struct optical_frontend_state *state)
{
	struct en7571 *priv = optical_frontend_get_drvdata(frontend);
	struct en7571_laser l;
	u8 los = 0;
	int ret;

	mutex_lock(&priv->lock);
	ret = en7571_laser_read(priv, &l);
	ret = ret ?: en7571_read(priv, EN7571_REG_LOS, &los, 1);
	if (!ret) {
		state->valid = OPTICAL_FRONTEND_STATE_F_PRESENT |
			       OPTICAL_FRONTEND_STATE_F_READY |
			       OPTICAL_FRONTEND_STATE_F_TX_FAULT |
			       OPTICAL_FRONTEND_STATE_F_TX_ENABLED;
		state->present = true;
		state->ready = priv->rx_on;
		/* the detector means nothing before its set-up */
		if (priv->rx_on)
			state->valid |= OPTICAL_FRONTEND_STATE_F_RX_LOS;
		state->rx_los = los & EN7571_LOS;
		state->tx_fault = l.safe & EN7571_SAFE_TX_FAULT;
		/* on the chip; the board's pin may still hold the laser off */
		state->tx_enabled = !en7571_laser_dark(&l);
	}
	mutex_unlock(&priv->lock);
	return ret;
}

/* No TX power: measuring it means writing to the transmitter's registers. */
static int en7571_measure(struct en7571 *priv, struct optical_frontend_telemetry *t)
{
	u32 code, rssi;
	s32 mc;
	int ret;

	lockdep_assert_held(&priv->lock);
	ret = en7571_read12(priv, EN7571_REG_IBIAS_NOW, &code);
	if (ret)
		return ret;
	t->bias_ua = en7571_bias_ua(code);
	t->valid = OPTICAL_FRONTEND_TELEMETRY_F_BIAS;
	if (!priv->ddm_on)
		return 0;

	ret = en7571_read_supply(priv, &t->voltage_uv);
	if (ret)
		return ret;
	t->valid |= OPTICAL_FRONTEND_TELEMETRY_F_VOLTAGE;

	ret = en7571_read_temp(priv, &mc);
	if (ret && ret != -ERANGE)
		return ret;
	if (!ret) {
		t->temperature_mc = mc;		/* stock shows the chip's too */
		t->valid |= OPTICAL_FRONTEND_TELEMETRY_F_TEMPERATURE;
	}

	ret = en7571_read_rssi(priv, &rssi);
	if (ret && ret != -ENODATA)
		return ret;
	/* without the photodiode bias the figure would be far too low */
	if (!ret && priv->rx_on &&
	    (is_en7570(priv) ? en7570_rx_power_nw(priv->cal, rssi, &t->rx_power_nw) :
			       en7571_rx_power_nw(priv->cal, rssi, &t->rx_power_nw)))
		t->valid |= OPTICAL_FRONTEND_TELEMETRY_F_RX_POWER;
	return 0;
}

static int en7571_get_telemetry(struct optical_frontend *frontend,
				struct optical_frontend_telemetry *telemetry)
{
	struct en7571 *priv = optical_frontend_get_drvdata(frontend);
	int ret;

	mutex_lock(&priv->lock);
	ret = en7571_measure(priv, telemetry);
	mutex_unlock(&priv->lock);
	return ret;
}

#define EN7571_DESC(_name, _part) { \
	.name = _name, \
	.type = "lddla", \
	.vendor_name = "EcoNet", \
	.part_number = _part, \
	.protocols = OPTICAL_FRONTEND_PROTO_GPON, \
	.capabilities = OPTICAL_FRONTEND_CAP_TEMPERATURE | \
		OPTICAL_FRONTEND_CAP_VOLTAGE | OPTICAL_FRONTEND_CAP_BIAS | \
		OPTICAL_FRONTEND_CAP_RX_POWER | OPTICAL_FRONTEND_CAP_TX_FAULT | \
		OPTICAL_FRONTEND_CAP_RX_LOS | OPTICAL_FRONTEND_CAP_APD | \
		OPTICAL_FRONTEND_CAP_BURST_TX, \
	.telemetry_cache_ms = 1000, \
}

static const struct optical_frontend_desc en7571_desc = EN7571_DESC("en7571", "EN7571");
#ifndef EN7571_ALLOW_LASER_TRANSMIT
static const struct optical_frontend_desc en7570_desc = EN7571_DESC("en7570", "EN7570");
#endif

static const struct optical_frontend_ops en7571_ops = {
	.set_mode = en7571_set_mode,
	.tx_enable = en7571_tx_enable,
	.tx_rearm = en7571_tx_rearm,
	.get_state = en7571_get_state,
	.get_telemetry = en7571_get_telemetry,
};

#ifdef EN7571_ALLOW_LASER_TRANSMIT
/* --- for gpon-onu.ko (onu-optics.h) -------------------------------------- */
static struct i2c_driver en7571_driver;

/* The order of stock en7571_init(). The pin holds the laser off throughout. */
static int en7571_laser_setup(struct en7571 *priv)
{
	int ret = en7571_tx_reset(priv->tx);

	if (ret)
		return ret;
	priv->ddm_on = false;		/* the reset cleared the receiver too */
	priv->rx_on = false;
	ret = en7571_ddm_start(priv);
	ret = ret ?: en7571_rx_start(priv);
	return ret ?: en7571_tx_program(priv->tx, priv->cal);
}

static void *en7571_optics_get(struct device_node *np, struct device **devp)
{
	struct i2c_client *client = of_find_i2c_device_by_node(np);
	void *priv;

	if (!client)
		return ERR_PTR(-EPROBE_DEFER);
	device_lock(&client->dev);
	if (client->dev.driver != &en7571_driver.driver) {
		device_unlock(&client->dev);
		put_device(&client->dev);
		return ERR_PTR(-EPROBE_DEFER);
	}
	priv = i2c_get_clientdata(client);
	device_unlock(&client->dev);
	*devp = &client->dev;
	return priv;
}

static void en7571_optics_put(void *chip)
{
	struct en7571 *priv = chip;

	put_device(&priv->client->dev);
}

static int en7571_optics_soft_tx_disable(void *chip, bool disable)
{
	struct en7571 *priv = chip;
	int ret;

	mutex_lock(&priv->lock);
	if (disable)
		ret = en7571_tx_off(priv->tx);
	else
		ret = priv->setup ?: en7571_tx_go(priv->tx);
	mutex_unlock(&priv->lock);
	return ret;
}

static int en7571_optics_released(void *chip)
{
	struct en7571 *priv = chip;
	int ret;

	mutex_lock(&priv->lock);
	ret = en7571_tx_clear_latches(priv->tx);
	mutex_unlock(&priv->lock);
	return ret;
}

static void en7571_optics_track(void *chip, bool operation)
{
	struct en7571 *priv = chip;
	int ret = 0;

	mutex_lock(&priv->lock);
	if (operation)
		ret = en7571_tx_track(priv->tx);
	mutex_unlock(&priv->lock);
	if (ret)
		dev_warn_ratelimited(&priv->client->dev, "power loop: %d\n", ret);
}

static int en7571_optics_tx_ready(void *chip)
{
	struct en7571 *priv = chip;

	return priv->setup || !priv->rx_on ? -ENODEV : 0;
}

/*
 * The ONU polls this once a second and answers no PLOAM message meanwhile, so
 * the slow readings (the received power takes up to 120 ms) come one at a
 * time, every tenth call, as in stock en7571_internal_clock().
 */
static int en7571_optics_read_ddm(void *chip, struct onu_optics_ddm *d)
{
	struct en7571 *priv = chip;
	struct onu_optics_ddm *c = &priv->ddm;
	struct en7571_laser l;
	u32 n, uw = 0, again, rssi;
	u8 los = 0;
	int ret;

	mutex_lock(&priv->lock);
	n = priv->polls++ % 10;
	ret = en7571_laser_read(priv, &l);
	ret = ret ?: en7571_read(priv, EN7571_REG_LOS, &los, 1);
	if (ret)
		goto out;
	c->status = l.stat << 8 | l.safe;
	c->rx_los = los & EN7571_LOS;
	c->bias_ua = en7571_bias_ua(l.ibias);
	c->soft_tx_disable = !en7571_tx_is_on(priv->tx);
	c->tx_disable_pin = en7571_tx_held_off(priv->tx);
	/* The latch is always set while the pin holds the laser off (seen on
	 * the RH821GWV-DG; clearing it does nothing then). Stock clears it right
	 * after it lets the pin go: from there on it is a fault. */
	c->tx_fault = !c->tx_disable_pin && ((l.safe & EN7571_SAFE_TX_FAULT) ||
					     (l.stat & EN7571_TX_ROGUE));
	c->data_not_ready = !priv->ddm_on;
	ret = en7571_tx_power(priv->tx, priv->cal, &uw);
	/* The first sample after a cold start read 91 uW once on the RH821GWV-DG,
	 * with the pin holding the laser off and no current: the ONU driver
	 * halted for good. Light that is really there is in the next 1024
	 * samples too, so ask again and take the lower one. */
	if (!ret && uw && c->tx_disable_pin &&
	    !en7571_tx_power(priv->tx, priv->cal, &again))
		uw = min(uw, again);
	if (ret == -ENODATA)
		ret = 0;
	c->tx_power_uw = uw;
	c->tx_power_raw = uw > 6553 ? 0xffff : uw * 10;
	if (!ret && priv->ddm_on && n == 4)
		ret = en7571_read_temp(priv, &c->temperature_mc);
	else if (!ret && priv->ddm_on && n == 2)
		ret = en7571_read_supply(priv, &c->voltage_uv);
	else if (!ret && priv->rx_on && n == 0 && !en7571_read_rssi(priv, &rssi) &&
		 !en7571_rx_power_nw(priv->cal, rssi, &c->rx_power_nw))
		c->rx_power_nw = 0;
	*d = *c;
out:
	mutex_unlock(&priv->lock);
	return ret;
}

const struct onu_optics_ops g2425g_en7571_optics = {
	.get = en7571_optics_get,
	.put = en7571_optics_put,
	.soft_tx_disable = en7571_optics_soft_tx_disable,
	.read_ddm = en7571_optics_read_ddm,
	.tx_ready = en7571_optics_tx_ready,
	.released = en7571_optics_released,
	.track = en7571_optics_track,
};
EXPORT_SYMBOL_GPL(g2425g_en7571_optics);
#endif

/* --- sysfs ----------------------------------------------------------------- */
static ssize_t status_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct en7571 *priv = i2c_get_clientdata(to_i2c_client(dev));
	struct optical_frontend_telemetry t = {};
	struct en7571_laser l;
	u8 los = 0;
	int ret, n;

	mutex_lock(&priv->lock);
	ret = en7571_laser_read(priv, &l);
	ret = ret ?: en7571_read(priv, EN7571_REG_LOS, &los, 1);
	ret = ret ?: en7571_measure(priv, &t);
	if (ret) {
		mutex_unlock(&priv->lock);
		return ret;
	}
	n = sysfs_emit(buf,
		"driver=en7571 " EN7571_VERSION "\n"
		"build=" EN7571_BUILD "\n"
		"id=%u\n"
		"revision=%u\n"
		"calibration=%u\n"
		"ddm_on=%u\n"
		"rx_on=%u\n"
		"writes=%u\n"
		"apd_mv=%d\n"
		"rx_los=%u\n"
		"tx_fault=%u\n"
		"%s"
		"tx_loop=%u\n"
		"tx_bias_code=%u\n"
		"tx_mod_code=%u\n"
		"tx_enabled=%u\n",
		priv->id, priv->rev, priv->cal_ok, priv->ddm_on, priv->rx_on,
		priv->writes, priv->apd_mv, !!(los & EN7571_LOS),
		!!(l.safe & EN7571_SAFE_TX_FAULT),
		is_en7570(priv) ? "chip=EN7570\ntested=0\n" :
		l.stat & EN7571_TX_SD ? "tx_light=1\n" : "tx_light=0\n",
		l.loop & EN7571_LOOP_RUN, l.ibias, l.imod, !en7571_laser_dark(&l));
	mutex_unlock(&priv->lock);

	/* only what was measured: a missing line is not a zero */
	if (t.valid & OPTICAL_FRONTEND_TELEMETRY_F_TEMPERATURE)
		n += sysfs_emit_at(buf, n, "temperature_mc=%d\n", t.temperature_mc);
	if (t.valid & OPTICAL_FRONTEND_TELEMETRY_F_VOLTAGE)
		n += sysfs_emit_at(buf, n, "voltage_uv=%u\n", t.voltage_uv);
	if (t.valid & OPTICAL_FRONTEND_TELEMETRY_F_BIAS)
		n += sysfs_emit_at(buf, n, "bias_ua=%u\n", t.bias_ua);
	if (t.valid & OPTICAL_FRONTEND_TELEMETRY_F_RX_POWER)
		n += sysfs_emit_at(buf, n, "rx_power_nw=%u\n", t.rx_power_nw);
#ifdef EN7571_ALLOW_LASER_TRANSMIT
	{
		struct en7571_tx_info i;

		mutex_lock(&priv->lock);
		en7571_tx_show(priv->tx, &i);
		mutex_unlock(&priv->lock);
		n += sysfs_emit_at(buf, n,
			"laser_setup=%d\nlaser_programmed=%u\nlaser_released=%u\n"
			"laser_held_off=%u\nset_bias_code=%u\nset_mod_code=%u\n"
			"current_percent=%u\n",
			priv->setup, i.programmed, i.on, en7571_tx_held_off(priv->tx),
			i.ibias, i.imod, i.iav_percent);
	}
#endif
	return n;
}
static DEVICE_ATTR_RO(status);

static ssize_t ddm_start_store(struct device *dev, struct device_attribute *attr,
			       const char *buf, size_t count)
{
	struct en7571 *priv = i2c_get_clientdata(to_i2c_client(dev));
	bool on;
	int ret;

	ret = kstrtobool(buf, &on);
	if (ret || !on)
		return ret ?: -EINVAL;
	mutex_lock(&priv->lock);
	ret = priv->rx_on ? -EBUSY : en7571_ddm_start(priv);
	mutex_unlock(&priv->lock);
	optical_frontend_invalidate_telemetry(priv->frontend);
	return ret ?: count;
}
static DEVICE_ATTR_WO(ddm_start);

static ssize_t rx_start_store(struct device *dev, struct device_attribute *attr,
			      const char *buf, size_t count)
{
	struct en7571 *priv = i2c_get_clientdata(to_i2c_client(dev));
	bool on;
	int ret;

	ret = kstrtobool(buf, &on);
	if (ret)
		return ret;
	mutex_lock(&priv->lock);
	if (!on)
		en7571_apd_off(priv);
	else if (!priv->rx_on)
		ret = en7571_rx_start(priv);
	mutex_unlock(&priv->lock);
	optical_frontend_invalidate_telemetry(priv->frontend);
	return ret ?: count;
}
static DEVICE_ATTR_WO(rx_start);

static struct attribute *en7571_attrs[] = {
	&dev_attr_status.attr,
	&dev_attr_ddm_start.attr,
	&dev_attr_rx_start.attr,
	NULL,
};
ATTRIBUTE_GROUPS(en7571);

/*
 * debugfs "regs", root only: the registers this driver knows, read-only.
 * After a warm start from stock they hold this unit's calibration: never
 * paste them into a public place.
 */
static int en7571_regs_show(struct seq_file *s, void *unused)
{
	static const struct { u16 from, to; } r[] = {
		{ 0x000, 0x04c }, { 0x100, 0x104 }, { 0x11c, 0x174 },
		{ 0x200, 0x2b8 },
	};
	struct en7571 *priv = s->private;
	unsigned int i;
	u16 reg;
	u8 b[4];
	int ret = 0;

	mutex_lock(&priv->lock);
	for (i = 0; !ret && i < ARRAY_SIZE(r); i++) {
		for (reg = r[i].from; reg < r[i].to; reg += 4) {
			ret = en7571_read(priv, reg, b, sizeof(b));
			if (ret)
				break;
			seq_printf(s, "%03x %02x%02x%02x%02x\n", reg, b[3], b[2], b[1], b[0]);
		}
	}
	mutex_unlock(&priv->lock);
	return ret;
}
DEFINE_SHOW_ATTRIBUTE(en7571_regs);

static void en7571_debugfs_remove(void *data)
{
	debugfs_remove_recursive(data);
}

/* --- probe ------------------------------------------------------------------ */
/* The unit's calibration, from an nvmem cell. Without one: no receiver. */
static int en7571_load_cal(struct en7571 *priv)
{
	struct device *dev = &priv->client->dev;
	struct nvmem_cell *cell;
	size_t len;
	u8 *raw;

	cell = devm_nvmem_cell_get(dev, "calibration");
	if (IS_ERR(cell)) {
		if (PTR_ERR(cell) == -EPROBE_DEFER)
			return -EPROBE_DEFER;
		dev_warn(dev, "no calibration cell (%pe)\n", cell);
		return 0;
	}
	raw = nvmem_cell_read(cell, &len);
	if (IS_ERR(raw)) {
		dev_warn(dev, "calibration not readable (%pe)\n", raw);
		return 0;
	}
	if (len >= EN7571_CAL_MAGIC + 4) {
		en7571_cal_parse(priv->cal, raw, len);
		priv->cal_ok = is_en7570(priv) ? en7570_cal_ok(priv->cal) :
						 en7571_cal_ok(priv->cal);
	}
	kfree_sensitive(raw);
	if (!priv->cal_ok)
		dev_warn(dev, "the calibration is not one for GPON on an %s\n",
			 is_en7570(priv) ? "EN7570" : "EN7571");
	return 0;
}

static int en7571_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct en7571_laser l;
	struct en7571 *priv;
	int ret;

	if (!i2c_check_functionality(client->adapter, I2C_FUNC_I2C))
		return -EOPNOTSUPP;
	priv = devm_kzalloc(dev, sizeof(*priv), GFP_KERNEL);
	if (!priv)
		return -ENOMEM;
	priv->client = client;
	ret = devm_mutex_init(dev, &priv->lock);
	if (ret)
		return ret;
	INIT_DELAYED_WORK(&priv->apd_work, en7571_apd_work);
	i2c_set_clientdata(client, priv);

	ret = en7571_read(priv, EN7571_REG_ID, &priv->id, 1);
	ret = ret ?: en7571_read(priv, EN7571_REG_REV, &priv->rev, 1);
	if (ret)
		return dev_err_probe(dev, ret, "no answer at %#04x\n", client->addr);
	switch (en7571_identify(priv->id, priv->rev)) {
	case EN757X_EN7571:
		break;
	case EN757X_EN7570:
#ifdef EN7571_ALLOW_LASER_TRANSMIT
		return dev_err_probe(dev, -ENODEV,
				     "EN7570 (revision %u): only the receive-only en7571.ko knows it\n",
				     priv->rev);
#else
		dev_warn(dev, "EN7570 (revision %u): UNTESTED, please report how it does\n",
			 priv->rev);
		mutex_lock(&priv->lock);
		ret = en7570_laser_off(priv);
		mutex_unlock(&priv->lock);
		if (ret)
			return dev_err_probe(dev, ret, "the laser current does not go to 0\n");
		break;
#endif
	default:
		return dev_err_probe(dev, -ENODEV, "unknown chip (ID %#x, revision %#x)\n",
				     priv->id, priv->rev);
	}

	ret = en7571_load_cal(priv);
	if (ret)
		return ret;
	ret = en7571_laser_read(priv, &l);
	if (ret)
		return ret;
#ifdef EN7571_ALLOW_LASER_TRANSMIT
	priv->setup = -ENODEV;
	priv->tx = en7571_tx_probe(client);
	if (IS_ERR(priv->tx))
		return PTR_ERR(priv->tx);
#endif
	ret = devm_add_action_or_reset(dev, en7571_quiet, priv);
	if (ret)
		return ret;

	priv->frontend = devm_optical_frontend_register(dev,
#ifndef EN7571_ALLOW_LASER_TRANSMIT
			is_en7570(priv) ? &en7570_desc :
#endif
			&en7571_desc, &en7571_ops, priv);
	if (IS_ERR(priv->frontend))
		return PTR_ERR(priv->frontend);
	ret = devm_optical_frontend_hwmon_register(priv->frontend);
	if (ret)
		return ret;

#ifdef EN7571_ALLOW_LASER_TRANSMIT
	mutex_lock(&priv->lock);
	priv->setup = en7571_laser_setup(priv);
	mutex_unlock(&priv->lock);
	if (priv->setup)
		dev_err(dev, "chip not set up (%d): the laser stays off\n", priv->setup);
#endif

	priv->debugfs = debugfs_create_dir(dev_name(dev), NULL);
	debugfs_create_file("regs", 0400, priv->debugfs, priv, &en7571_regs_fops);
	ret = devm_add_action_or_reset(dev, en7571_debugfs_remove, priv->debugfs);
	if (ret)
		return ret;

	dev_info(dev, "%s revision %u, " EN7571_BUILD " build, calibration %s, transmitter %s\n",
		 is_en7570(priv) ? "EN7570" : "EN7571", priv->rev, priv->cal_ok ? "found" : "missing",
		 en7571_laser_dark(&l) ? "idle" : "NOT IDLE");
	return 0;
}

static void en7571_shutdown(struct i2c_client *client)
{
	en7571_quiet(i2c_get_clientdata(client));
}

/* No MODULE_DEVICE_TABLE on purpose: nothing may load this by itself. */
static const struct of_device_id en7571_of_match[] = {
	{ .compatible = "airoha,en7571" },
	{ }
};

static const struct i2c_device_id en7571_i2c_ids[] = {
	{ "en7571" },
	{ }
};

static struct i2c_driver en7571_driver = {
	.driver = {
		.name = EN7571_DRIVER,
		.of_match_table = en7571_of_match,
		.dev_groups = en7571_groups,
#ifdef EN7571_ALLOW_LASER_TRANSMIT
		/* unbinding under gpon-onu would pull the optics away mid-burst */
		.suppress_bind_attrs = true,
#endif
	},
	.probe = en7571_probe,
	.shutdown = en7571_shutdown,
	.id_table = en7571_i2c_ids,
};
module_i2c_driver(en7571_driver);

MODULE_DESCRIPTION("EcoNet EN7571 optical frontend (" EN7571_BUILD " build)");
MODULE_VERSION(EN7571_VERSION);
MODULE_LICENSE("GPL");
