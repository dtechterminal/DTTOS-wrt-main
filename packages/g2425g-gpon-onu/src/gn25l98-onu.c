// SPDX-License-Identifier: GPL-2.0-only
/*
 * Semtech GN25L98 optics chip, TRANSMIT-CAPABLE, for gpon-onu.ko.
 *
 * NOT IN ANY IMAGE, NOT TESTED ON A UNIT. Built only with
 * G2425G_GN25L98_TX=m (Kbuild), which no Makefile of ours sets. It waits until
 * the receive-only driver (bosa-rx.ko, package g2425g-gpon) has worked on a
 * real unit: notes/research/optics-chips.md, "Transmit".
 *
 * At bind: laser held off by the chip's soft TX disable (and by the board's
 * pin, which belongs to gpon-onu.ko); this unit's record read from the "bosa"
 * partition and checked; from it and stock's constants one complete image of
 * the registers is made; only then is that image written, read back, and the
 * chip started, still held off. Anything wrong on the way: the chip goes back
 * to its safe mode and tx_ready() says no, so gpon-onu never releases it.
 *
 * gn25_w() is the only way to the chip. It takes nothing but the checked
 * image's own bytes, 0 for what drives the laser, and soft TX disable; it takes
 * "soft TX disable off" only from gn25l98_soft_tx_disable(), for a loaded chip.
 *
 * While the laser is released the chip drives it only in the bursts the PON PHY
 * asks for; gpon-onu.ko watches those. On top, once a second, bias current,
 * light and temperature are held against stock's own alarm limits, and over one
 * of them the laser goes off and stays off until the driver is loaded again.
 */
#include <linux/delay.h>
#include <linux/i2c.h>
#include <linux/module.h>
#include <linux/mtd/mtd.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/unaligned.h>

#include "g2425g_onu.h"
#include "onu-optics.h"
#include "g2425g_gn25.h"
#include "gn25l98-tables.h"

#define REG_DDM			0x60
#define REG_STATUS		0x6e
#define ST_NOT_READY		BIT(0)
#define ST_RX_LOS		BIT(1)
#define ST_TX_FAULT		BIT(2)
#define ST_SOFT_TX_DISABLE	BIT(6)
#define ST_TX_DISABLE_PIN	BIT(7)
#define TX_OFF			ST_SOFT_TX_DISABLE
#define TX_ON			0
#define REG_PAGE		0x7f

/* bank 2 */
#define CTRL_KEY		0x98
#define CTRL_FIRST		0x99	/* also the APD controller */
#define CTRL_POWER_RANGE	0xa5
#define CTRL_POWER_TARGET	0xa8
#define CTRL_LASER_TRIM		0xb0
#define CTRL_LOS_LEVEL		0xbc
#define CTRL_STATE		0xc0	/* bit 0 has an EEPROM, bit 1 ready */
#define CTRL_EE			0xc7	/* stock's value stops EEPROM updates */
#define CTRL_ID			0xd1
#define CTRL_TEMP_SLOPE		0xd2
#define CTRL_TEMP_OFFSET	0xd4
#define CTRL_TX_SCALE		0xde
#define CTRL_RX_SCALE		0xe2
#define CTRL_SCALE_END		0xe8

/* alarm limits in gn25l98_t_low */
#define LIM_TEMP_HIGH		0x00	/* be16, 1/256 degree */
#define LIM_BIAS_HIGH		0x10	/* be16, 2 uA */
#define LIM_TX_HIGH		0x18	/* be16, 0.1 uW */

#define DARK_BIAS_UA		1000
#define DARK_TX_UW		50
#define REC_LEN			128
#define REC_CRC_AT		126
#define REC_HEAD		0x55aa
#define TEMP_SLOPE_STOCK	0x0156

/* what goes into the chip: made and checked before the first write */
struct gn25_image {
	u8 ctrl[256];		/* bank 2 by register, from CTRL_FIRST on */
	u8 mod[128], bias[128], apd[2 * GN25_APD_LUT_N];
};

struct g2425g_gn25l98 {
	struct i2c_client *client;
	struct mutex lock;	/* the chip and its page register */
	int bank;
	bool have_image;
	bool loaded;		/* image in the chip, read back, started, dark */
	bool release;		/* soft TX disable may go off now */
	const char *why;	/* not loaded, or off for good: the reason */
	unsigned int writes;
	struct gn25_image img;
};

static struct i2c_driver gn25l98_onu_driver;

/* stock's four mask bytes of bank 0 */
static const struct { u8 reg, val; } gn25_masks[] = {
	{ 0xf8, 0xff }, { 0xf9, 0xc0 }, { 0xfc, 0xff }, { 0xfd, 0xc0 },
};

static bool gn25_w_ok(const struct g2425g_gn25l98 *g, u8 reg, u8 val)
{
	const struct gn25_image *m = &g->img;
	int i;

	if (reg == REG_PAGE)
		return val == 0 || val == GN25_BANK_CTRL ||
		       (val >= GN25_BANK_MOD && val <= GN25_BANK_APD);
	if (reg == REG_STATUS)
		return val == TX_OFF || (val == TX_ON && g->release);
	/* 0 takes the laser's drive away, whatever the state */
	if (g->bank == GN25_BANK_CTRL && (reg == CTRL_KEY || reg == CTRL_POWER_TARGET) && !val)
		return true;
	if (!g->have_image)
		return false;
	if (reg < sizeof(gn25l98_t_low))
		return val == gn25l98_t_low[reg];
	if (reg < 0x80)
		return false;
	switch (g->bank) {
	case 0:
		for (i = 0; i < ARRAY_SIZE(gn25_masks); i++)
			if (gn25_masks[i].reg == reg)
				return val == gn25_masks[i].val;
		return false;
	case GN25_BANK_CTRL:
		if (reg == CTRL_KEY)
			return val == GN25_KEY;
		return reg >= CTRL_FIRST && val == m->ctrl[reg];
	case GN25_BANK_MOD:
		return val == m->mod[reg - 0x80];
	case GN25_BANK_BIAS:
		return val == m->bias[reg - 0x80];
	case GN25_BANK_APD:
		return reg >= GN25_APD_LUT && val == m->apd[reg - GN25_APD_LUT];
	default:
		return false;
	}
}

static int gn25_w(struct g2425g_gn25l98 *g, u8 reg, u8 val)
{
	u8 buf[] = { reg, val };
	int ret;

	if (WARN_ON_ONCE(!gn25_w_ok(g, reg, val)))
		return -EPERM;
	ret = i2c_master_send(g->client, buf, sizeof(buf));
	if (ret != sizeof(buf)) {
		if (reg == REG_PAGE)
			g->bank = -1;
		return ret < 0 ? ret : -EIO;
	}
	g->writes++;
	if (reg == REG_PAGE)
		g->bank = val;
	return 0;
}

static int gn25_r(struct g2425g_gn25l98 *g, u8 reg, void *data, u16 len)
{
	struct i2c_msg msgs[] = {
		{ .addr = g->client->addr, .len = 1, .buf = &reg },
		{ .addr = g->client->addr, .flags = I2C_M_RD, .len = len, .buf = data },
	};
	int ret = i2c_transfer(g->client->adapter, msgs, ARRAY_SIZE(msgs));

	return ret == ARRAY_SIZE(msgs) ? 0 : ret < 0 ? ret : -EIO;
}

static int gn25_bank(struct g2425g_gn25l98 *g, u8 bank)
{
	return g->bank == bank ? 0 : gn25_w(g, REG_PAGE, bank);
}

static int gn25_same(struct g2425g_gn25l98 *g, u8 reg, const u8 *want, u16 len)
{
	u8 back[16];
	u16 i, n;
	int ret = 0;

	for (i = 0; !ret && i < len; i += n) {
		n = min_t(u16, sizeof(back), len - i);
		ret = gn25_r(g, reg + i, back, n);
		if (!ret && memcmp(back, want + i, n))
			ret = -EIO;
	}
	return ret;
}

static int gn25_put(struct g2425g_gn25l98 *g, u8 bank, u8 reg, const u8 *data, u16 len)
{
	u16 i;
	int ret = gn25_bank(g, bank);

	for (i = 0; !ret && i < len; i++)
		ret = gn25_w(g, reg + i, data[i]);
	return ret ?: gn25_same(g, reg, data, len);
}

/* soft TX disable on or off, read back */
static int gn25_soft(struct g2425g_gn25l98 *g, bool off)
{
	u8 st;
	int ret = gn25_w(g, REG_STATUS, off ? TX_OFF : TX_ON);

	if (!ret)
		ret = gn25_r(g, REG_STATUS, &st, 1);
	return ret ?: !!(st & ST_SOFT_TX_DISABLE) == off ? 0 : -EIO;
}

/* off in every way the chip has; each step is tried whatever the others say */
static int gn25_safe(struct g2425g_gn25l98 *g)
{
	int ret = gn25_soft(g, true), ret2 = gn25_w(g, REG_PAGE, GN25_BANK_CTRL);

	g->loaded = false;
	if (!ret2) {
		ret2 = gn25_w(g, CTRL_KEY, 0);
		ret2 = gn25_w(g, CTRL_POWER_TARGET, 0) ?: ret2;
	}
	return ret ?: ret2;
}

static void gn25_decode(const u8 b[16], struct onu_optics_ddm *d)
{
	u8 st = b[REG_STATUS - REG_DDM];

	memset(d, 0, sizeof(*d));
	d->status = st;
	d->data_not_ready = st & ST_NOT_READY;
	d->rx_los = st & ST_RX_LOS;
	d->tx_fault = st & ST_TX_FAULT;
	d->soft_tx_disable = st & ST_SOFT_TX_DISABLE;
	d->tx_disable_pin = st & ST_TX_DISABLE_PIN;
	d->temperature_mc = (s16)get_unaligned_be16(b) * 1000 / 256;
	d->voltage_uv = get_unaligned_be16(b + 2) * 100;
	d->bias_ua = get_unaligned_be16(b + 4) * 2;
	d->tx_power_raw = get_unaligned_be16(b + 6);
	d->tx_power_uw = d->tx_power_raw / 10;
	d->rx_power_nw = get_unaligned_be16(b + 8) * 100;
}

static int gn25_ddm(struct g2425g_gn25l98 *g, struct onu_optics_ddm *d)
{
	u8 b[16];
	int ret = gn25_r(g, REG_DDM, b, sizeof(b));

	if (!ret)
		gn25_decode(b, d);
	return ret;
}

/*
 * The registers from this unit's record, or why not. What decides over the
 * laser has to make sense by itself: a good checksum only says that the record
 * was written like this. The ranges are ours, wide around stock's constants.
 */
static const char *gn25_make_image(const u8 *rec, struct gn25_image *m)
{
	s8 trim = rec[REC_LASER_TRIM];
	u16 slope = rec[REC_TEMP_SLOPE_HI] << 8 | rec[REC_TEMP_SLOPE_LO];
	u16 tx = get_unaligned_le16(rec + REC_TX_SCALE);
	u8 *c = m->ctrl;
	int i;

	if (get_unaligned_le16(rec) != REC_HEAD)
		return "no calibration record";
	if (get_unaligned_le16(rec + REC_CRC_AT) != g2425g_bosa_crc16(rec, REC_CRC_AT))
		return "calibration record: wrong checksum";
	if (gn25_apd_lut(rec, m->apd))
		return "calibration record: no APD has these values";
	if (!rec[REC_POWER_TARGET] || rec[REC_POWER_TARGET] == 0xff || rec[REC_POWER_RANGE] > 15)
		return "calibration record: no laser power target";
	if (trim < -32 || trim > 31)
		return "calibration record: laser trim out of range";
	/* without these the bias table and the limits below would go by wrong readings */
	if (slope < TEMP_SLOPE_STOCK / 2 || slope > TEMP_SLOPE_STOCK * 2)
		return "calibration record: temperature scale out of range";
	if (!tx || tx == 0xffff)
		return "calibration record: no light power scale";

	memset(m->ctrl, 0, sizeof(m->ctrl));
	memcpy(c + CTRL_FIRST, gn25l98_t_ctrl, sizeof(gn25l98_t_ctrl));
	if (rec[REC_APD_CTRL])
		c[CTRL_FIRST] = rec[REC_APD_CTRL];
	c[CTRL_POWER_TARGET] = rec[REC_POWER_TARGET];
	c[CTRL_POWER_RANGE] = rec[REC_POWER_RANGE] << 4 | 3;
	c[CTRL_LASER_TRIM] = trim & 0x3f;
	c[CTRL_LOS_LEVEL] = rec[REC_LOS_LEVEL] ^ 0x80;
	put_unaligned_be16(slope, c + CTRL_TEMP_SLOPE);
	put_unaligned_be16(get_unaligned_le16(rec + REC_TEMP_OFFSET) - REC_TEMP_OFFSET_BASE,
			   c + CTRL_TEMP_OFFSET);
	/* le16 in the record, be16 in the chip */
	for (i = 0; i < 4; i++)
		c[CTRL_TX_SCALE + i] = rec[REC_TX_SCALE + (i ^ 1)];
	for (i = 0; i < 6; i++)
		c[CTRL_RX_SCALE + i] = rec[REC_RX_SCALE + (i ^ 1)];
	for (i = 0; i < 64; i++) {
		put_unaligned_be16(gn25l98_t_mod[i], m->mod + 2 * i);
		put_unaligned_be16(gn25l98_t_bias[i], m->bias + 2 * i);
	}
	return NULL;
}

/* registers of bank 2 that have to read as written; the others are states, or
 * nothing is known about them */
static int gn25_ctrl_same(struct g2425g_gn25l98 *g, bool started)
{
	const u8 *c = g->img.ctrl;
	u8 v;
	int ret = gn25_bank(g, GN25_BANK_CTRL);

	if (!ret)
		ret = gn25_same(g, CTRL_FIRST, c + CTRL_FIRST, CTRL_POWER_TARGET - CTRL_FIRST);
	if (!ret)
		ret = gn25_same(g, CTRL_POWER_TARGET + 1, c + CTRL_POWER_TARGET + 1,
				CTRL_STATE - CTRL_POWER_TARGET - 1);
	if (!ret)
		ret = gn25_same(g, CTRL_EE, c + CTRL_EE, 1);
	if (!ret)
		ret = gn25_same(g, CTRL_TEMP_SLOPE, c + CTRL_TEMP_SLOPE, CTRL_SCALE_END - CTRL_TEMP_SLOPE);
	if (!ret)
		ret = gn25_r(g, CTRL_POWER_TARGET, &v, 1);
	if (!ret && v != (started ? c[CTRL_POWER_TARGET] : 0))
		ret = -EIO;
	if (!ret)
		ret = gn25_r(g, CTRL_KEY, &v, 1);
	if (!ret && (v == GN25_KEY) != started)
		ret = -EIO;
	return ret;
}

static int gn25_load(struct g2425g_gn25l98 *g)
{
	const u8 *c = g->img.ctrl;
	int i, ret;

	/* first of all: nothing that follows may reach an EEPROM */
	ret = gn25_put(g, GN25_BANK_CTRL, CTRL_EE, c + CTRL_EE, 1);
	if (!ret)
		ret = gn25_put(g, GN25_BANK_MOD, 0x80, g->img.mod, 128);
	if (!ret)
		ret = gn25_put(g, GN25_BANK_BIAS, 0x80, g->img.bias, 128);
	if (!ret)
		ret = gn25_put(g, GN25_BANK_APD, GN25_APD_LUT, g->img.apd, sizeof(g->img.apd));
	if (!ret)
		ret = gn25_put(g, 0, 0, gn25l98_t_low, sizeof(gn25l98_t_low));
	for (i = 0; !ret && i < ARRAY_SIZE(gn25_masks); i++)
		ret = gn25_w(g, gn25_masks[i].reg, gn25_masks[i].val);
	if (!ret)
		ret = gn25_bank(g, GN25_BANK_CTRL);
	for (i = CTRL_FIRST; !ret && i <= 0xff; i++)
		if (i != CTRL_POWER_TARGET)
			ret = gn25_w(g, i, c[i]);
	return ret ?: gn25_ctrl_same(g, false);
}

/* the chip's normal mode, the laser still held off */
static const char *gn25_start(struct g2425g_gn25l98 *g)
{
	const u8 *c = g->img.ctrl;
	struct onu_optics_ddm d;
	int ret;

	msleep(25);
	ret = gn25_bank(g, GN25_BANK_CTRL);
	if (!ret)
		ret = gn25_w(g, CTRL_POWER_TARGET, c[CTRL_POWER_TARGET]);
	if (!ret)
		ret = gn25_w(g, CTRL_KEY, GN25_KEY);
	msleep(50);
	if (!ret)
		ret = gn25_ctrl_same(g, true);
	if (!ret)
		ret = gn25_ddm(g, &d);
	if (ret)
		return "the chip does not keep its settings";
	if (!d.soft_tx_disable || d.bias_ua > DARK_BIAS_UA || d.tx_power_uw > DARK_TX_UW)
		return "laser current or light although held off";
	if (d.data_not_ready || d.temperature_mc < -40000 || d.temperature_mc > 95000)
		return "the chip's temperature reading makes no sense";
	return NULL;
}

static int gn25_read_record(u8 *rec)
{
	struct mtd_info *mtd = get_mtd_device_nm("bosa");
	size_t got = 0;
	int ret;

	if (IS_ERR(mtd))
		return PTR_ERR(mtd);
	ret = mtd_read(mtd, 0, REC_LEN, &got, rec);
	put_mtd_device(mtd);
	if (mtd_is_bitflip(ret))
		ret = 0;
	return ret ?: got == REC_LEN ? 0 : -EIO;
}

/* caller holds the lock and has the soft TX disable on */
static void gn25_set_up(struct g2425g_gn25l98 *g)
{
	u8 rec[REC_LEN], st = 0;
	int ret, tries;

	g->why = "the chip does not answer";
	ret = gn25_bank(g, GN25_BANK_CTRL);
	for (tries = 0; !ret && tries < 50; tries++) {
		ret = gn25_r(g, CTRL_STATE, &st, 1);
		if (ret || st & BIT(1))
			break;
		msleep(20);
	}
	if (ret)
		return;
	if (!(st & BIT(1))) {
		g->why = "the chip does not get ready";
		return;
	}
	/* what it has in there, and whether it keeps what we write, is not known */
	if (st & BIT(0)) {
		g->why = "the chip has an EEPROM of its own";
		return;
	}
	if (gn25_safe(g))
		return;
	if (gn25_read_record(rec)) {
		g->why = "the bosa partition can't be read";
		return;
	}
	g->why = gn25_make_image(rec, &g->img);
	memzero_explicit(rec, sizeof(rec));
	if (g->why)
		return;
	g->have_image = true;
	g->why = gn25_load(g) ? "the chip does not keep its settings" : gn25_start(g);
	if (g->why)
		gn25_safe(g);
	else
		g->loaded = true;
}

/* caller holds the lock: is everything still as it was loaded? */
static int gn25_intact(struct g2425g_gn25l98 *g)
{
	int ret = g->loaded ? gn25_ctrl_same(g, true) : -ENODEV;

	if (!ret)
		ret = gn25_bank(g, GN25_BANK_MOD);
	if (!ret)
		ret = gn25_same(g, 0x80, g->img.mod, 128);
	if (!ret)
		ret = gn25_bank(g, GN25_BANK_BIAS);
	return ret ?: gn25_same(g, 0x80, g->img.bias, 128);
}

static int gn25l98_soft_tx_disable(void *chip, bool disable)
{
	struct g2425g_gn25l98 *g = chip;
	int ret;

	mutex_lock(&g->lock);
	if (disable) {
		ret = gn25_soft(g, true);
		if (ret) {
			g->why = "the soft TX disable did not hold";
			gn25_safe(g);
		}
	} else {
		ret = gn25_intact(g);
		if (!ret) {
			g->release = true;
			ret = gn25_soft(g, false);
			g->release = false;
			if (ret)
				gn25_soft(g, true);
		}
	}
	mutex_unlock(&g->lock);
	return ret;
}

static int gn25l98_read_ddm(void *chip, struct onu_optics_ddm *d)
{
	struct g2425g_gn25l98 *g = chip;
	int ret;

	mutex_lock(&g->lock);
	ret = gn25_ddm(g, d);
	mutex_unlock(&g->lock);
	return ret;
}

static int gn25l98_tx_ready(void *chip)
{
	struct g2425g_gn25l98 *g = chip;
	int ret;

	mutex_lock(&g->lock);
	ret = gn25_intact(g);
	mutex_unlock(&g->lock);
	return ret;
}

/* once a second while released; gpon-onu halts when it finds the laser off */
static void gn25l98_track(void *chip, bool operation)
{
	struct g2425g_gn25l98 *g = chip;
	struct onu_optics_ddm d;

	mutex_lock(&g->lock);
	if (gn25_ddm(g, &d))
		g->why = "no readings while the laser was released";
	else if (d.bias_ua > get_unaligned_be16(gn25l98_t_low + LIM_BIAS_HIGH) * 2)
		g->why = "laser current over the limit";
	else if (d.tx_power_raw > get_unaligned_be16(gn25l98_t_low + LIM_TX_HIGH))
		g->why = "light power over the limit";
	else if (d.temperature_mc > (s16)get_unaligned_be16(gn25l98_t_low + LIM_TEMP_HIGH) * 1000 / 256)
		g->why = "temperature over the limit";
	if (g->why && g->loaded) {
		gn25_safe(g);
		dev_err(&g->client->dev, "%s: laser off until the driver is loaded again\n", g->why);
	}
	mutex_unlock(&g->lock);
}

static void *gn25l98_get(struct device_node *np, struct device **devp)
{
	struct i2c_client *client = of_find_i2c_device_by_node(np);
	struct g2425g_gn25l98 *g;

	if (!client)
		return ERR_PTR(-EPROBE_DEFER);
	device_lock(&client->dev);
	if (client->dev.driver != &gn25l98_onu_driver.driver) {
		device_unlock(&client->dev);
		put_device(&client->dev);
		return ERR_PTR(-EPROBE_DEFER);
	}
	g = i2c_get_clientdata(client);
	device_unlock(&client->dev);
	*devp = &client->dev;
	return g;
}

static void gn25l98_put(void *chip)
{
	struct g2425g_gn25l98 *g = chip;

	put_device(&g->client->dev);
}

const struct onu_optics_ops g2425g_gn25l98_optics = {
	.get = gn25l98_get,
	.put = gn25l98_put,
	.soft_tx_disable = gn25l98_soft_tx_disable,
	.read_ddm = gn25l98_read_ddm,
	.tx_ready = gn25l98_tx_ready,
	.track = gn25l98_track,
};
EXPORT_SYMBOL_GPL(g2425g_gn25l98_optics);

static ssize_t status_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct g2425g_gn25l98 *g = i2c_get_clientdata(to_i2c_client(dev));
	struct onu_optics_ddm d;
	int ret = gn25l98_read_ddm(g, &d);

	if (ret)
		return ret;
	return sysfs_emit(buf,
		"driver=gn25l98-onu " G2425G_ONU_VERSION "\n"
		"build=" G2425G_ONU_BUILD "\n"
		"chip_id=GN25L98\n"
		"tested=0\n"
		"calibrated=%u\n"
		"reason=%s\n"
		"temperature_mc=%d\n"
		"voltage_uv=%u\n"
		"bias_ua=%u\n"
		"tx_power_uw=%u\n"
		"rx_power_nw=%u\n"
		"status=0x%02x\n"
		"data_not_ready=%u\n"
		"tx_fault=%u\n"
		"soft_tx_disable=%u\n"
		"tx_disable_pin=%u\n"
		"tx_enabled=%u\n"
		"writes=%u\n",
		g->loaded, g->why ?: "", d.temperature_mc, d.voltage_uv, d.bias_ua,
		d.tx_power_uw, d.rx_power_nw, d.status, d.data_not_ready,
		d.tx_fault, d.soft_tx_disable, d.tx_disable_pin,
		!(d.soft_tx_disable || d.tx_disable_pin), g->writes);
}
static DEVICE_ATTR_RO(status);

static struct attribute *gn25l98_onu_attrs[] = {
	&dev_attr_status.attr,
	NULL,
};
ATTRIBUTE_GROUPS(gn25l98_onu);

/* only the chip that says so itself, or that our or stock's set-up left running */
static int gn25_identify(struct g2425g_gn25l98 *g)
{
	u8 id, key;
	int ret = gn25_bank(g, GN25_BANK_CTRL);

	if (!ret)
		ret = gn25_r(g, CTRL_ID, &id, 1);
	if (!ret)
		ret = gn25_r(g, CTRL_KEY, &key, 1);
	if (ret)
		return ret;
	return (id & 0xf0) == 0xc0 ||
	       (id == gn25l98_t_ctrl[CTRL_ID - CTRL_FIRST] && key == GN25_KEY) ? 0 : -ENODEV;
}

static int gn25l98_onu_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct g2425g_gn25l98 *g;
	int ret;

	if (!i2c_check_functionality(client->adapter, I2C_FUNC_I2C))
		return -EOPNOTSUPP;
	g = devm_kzalloc(dev, sizeof(*g), GFP_KERNEL);
	if (!g)
		return -ENOMEM;
	g->client = client;
	g->bank = -1;
	mutex_init(&g->lock);
	i2c_set_clientdata(client, g);

	mutex_lock(&g->lock);
	ret = gn25_identify(g);
	if (!ret)
		ret = gn25_soft(g, true);
	if (!ret)
		gn25_set_up(g);
	mutex_unlock(&g->lock);
	if (ret)
		return dev_err_probe(dev, ret, "no GN25L98, or its laser can't be held off\n");
	if (g->loaded)
		dev_info(dev, "GN25L98 (untested), " G2425G_ONU_BUILD " build: set up, soft TX disable on\n");
	else
		dev_err(dev, "GN25L98: the laser stays off: %s\n", g->why);
	return 0;
}

static void gn25l98_onu_remove(struct i2c_client *client)
{
	struct g2425g_gn25l98 *g = i2c_get_clientdata(client);

	mutex_lock(&g->lock);
	if (gn25_safe(g))
		dev_crit(&client->dev, "could not hold the laser off at unbind\n");
	mutex_unlock(&g->lock);
}

static const struct of_device_id gn25l98_onu_of_match[] = {
	{ .compatible = "ux,ux3320b1" },	/* the node is the same on every unit */
	{ }
};
MODULE_DEVICE_TABLE(of, gn25l98_onu_of_match);

static struct i2c_driver gn25l98_onu_driver = {
	.driver = {
		.name = "gn25l98-onu",
		.of_match_table = gn25l98_onu_of_match,
		.dev_groups = gn25l98_onu_groups,
		/* unbinding under gpon-onu would pull the optics away mid-burst */
		.suppress_bind_attrs = true,
	},
	.probe = gn25l98_onu_probe,
	.remove = gn25l98_onu_remove,
};
module_i2c_driver(gn25l98_onu_driver);

MODULE_DESCRIPTION("Semtech GN25L98 optics, transmit-capable, untested, in no image");
MODULE_VERSION(G2425G_ONU_VERSION);
MODULE_LICENSE("GPL");
