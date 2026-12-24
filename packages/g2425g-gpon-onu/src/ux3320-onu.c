// SPDX-License-Identifier: GPL-2.0-only
/*
 * Xiamen UX UX3320 optics controller, Nokia G-2425G GPON ONU variant.
 *
 * Derived from drivers/net/optical/ux/ux3320.c in
 * github.com/Sirherobrine23/airoha_kernel branch airoha_all, commit
 * 83fc64e197ba81758c38054245335d4d81ea7816 (GPL-2.0-only, Matheus Sampaio
 * Queiroga), by way of the RX-only ux3320.c of package g2425g-gpon. The A2
 * lower half is shared; 0x7f selects the upper 128-byte bank.
 *
 * At runtime this variant writes only (ux3320_onu_write()):
 *  - the bank selector 0x7f (restored after every banked read);
 *  - A2 0x6e = 0x42 (soft TX disable on) or 0x02 (off): the two values
 *    stock ux3320_chip_init() writes there.
 * At bind, if the chip's volatile registers hold no transmitter setup
 * (power cut straight into OpenWrt), ux3320_tx_cal_load() loads it the way
 * stock does at every boot: constant tables plus this unit's own values
 * from the read-only "bosa" partition, with soft TX disable held on. It
 * never writes the chip's NVM or any flash. g2425g_ux3320_tx_calibrated()
 * checks, read-only, that a setup is there before gpon-onu may arm.
 *
 * Mutually exclusive with ux3320.ko (both bind "ux,ux3320b1"): the helper
 * unloads one before loading the other. The receive-side init (rx_init)
 * stays in the RX-only driver. No hwmon/optical_frontend registration: the
 * consumer is gpon-onu.ko, through the exported functions below.
 */
#include <linux/delay.h>
#include <linux/i2c.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/mtd/mtd.h>
#include <linux/of.h>
#include <linux/slab.h>
#include <linux/unaligned.h>

#include "g2425g_onu.h"
#include "ux3320-onu.h"
#include "ux3320-tables.h"

#define UX3320_PAGE_SELECT		0x7f
#define UX3320_STATUS			0x6e
#define UX3320_DATA_NOT_READY		BIT(0)
#define UX3320_RX_LOS			BIT(1)
#define UX3320_TX_FAULT			BIT(2)
#define UX3320_SOFT_TX_DISABLE		BIT(6)
#define UX3320_TX_DISABLE		BIT(7)
#define UX3320_CTRL_TX_OFF		0x42	/* stock: soft TX disable on */
#define UX3320_CTRL_TX_ON		0x02	/* stock: soft TX disable off */
#define UX3320_CHIP_ID			0xf5
#define UX3320_CHIP_ID_SIZE		8
#define UX3320_ID_BANK			3
#define UX3320_LUT_LEN			105	/* 0x80..0xe8, banks 4 and 5 */

/* calibrated: at least this many non-zero bytes (blank chip: none) */
#define UX3320_CAL_MIN_LUT		52
#define UX3320_CAL_MIN_BANK0		8
#define UX3320_CAL_MIN_BANK3		4

struct g2425g_ux3320 {
	struct i2c_client *client;
	struct mutex lock;	/* register access and the bank selector */
	u8 bank_at_probe;
	u32 tx_ctrl_writes;
	char chip_id[UX3320_CHIP_ID_SIZE + 1];
};

static struct i2c_driver ux3320_onu_driver;

/* stock per-unit TX calibration registers in bank 3 (gpon.md 12.9.1) */
static bool ux3320_bank3_cal_reg(u8 reg)
{
	switch (reg) {
	case 0x83:
	case 0x95:
	case 0x9d:
	case 0xa8 ... 0xb3:
	case 0xb6 ... 0xb7:
	case 0xbc ... 0xc9:
	case 0xce ... 0xcf:
		return true;
	default:
		return false;
	}
}

static int ux3320_i2c_write(struct g2425g_ux3320 *u, u8 reg, u8 val)
{
	u8 buf[] = { reg, val };
	int ret = i2c_master_send(u->client, buf, sizeof(buf));

	return ret == sizeof(buf) ? 0 : ret < 0 ? ret : -EIO;
}

/* The runtime write path: bank select, or 0x6e = 0x42 / 0x02. */
static int ux3320_onu_write(struct g2425g_ux3320 *u, u8 reg, u8 val)
{
	if (WARN_ON_ONCE(reg != UX3320_PAGE_SELECT &&
			 !(reg == UX3320_STATUS &&
			   (val == UX3320_CTRL_TX_OFF || val == UX3320_CTRL_TX_ON))))
		return -EPERM;
	return ux3320_i2c_write(u, reg, val);
}

static int ux3320_onu_read(struct g2425g_ux3320 *u, u8 reg, void *data, u16 len)
{
	struct i2c_msg msgs[] = {
		{ .addr = u->client->addr, .len = 1, .buf = &reg },
		{ .addr = u->client->addr, .flags = I2C_M_RD, .len = len, .buf = data },
	};
	int ret = i2c_transfer(u->client->adapter, msgs, ARRAY_SIZE(msgs));

	return ret == ARRAY_SIZE(msgs) ? 0 : ret < 0 ? ret : -EIO;
}

/* Caller holds u->lock. Reads 0x80..0x80+len-1 of @bank, then restores. */
static int ux3320_onu_read_bank(struct g2425g_ux3320 *u, u8 bank, u8 *data, u16 len)
{
	int ret, ret2;
	u16 pos, n;

	ret = ux3320_onu_write(u, UX3320_PAGE_SELECT, bank);
	for (pos = 0; !ret && pos < len; pos += n) {
		n = min_t(u16, 16, len - pos);
		ret = ux3320_onu_read(u, 0x80 + pos, data + pos, n);
	}
	ret2 = ux3320_onu_write(u, UX3320_PAGE_SELECT, u->bank_at_probe);
	return ret ?: ret2;
}

static void ux3320_onu_decode(const u8 ddm[16], struct onu_optics_ddm *d)
{
	u8 st = ddm[UX3320_STATUS - 0x60];

	d->status = st;
	d->data_not_ready = st & UX3320_DATA_NOT_READY;
	d->rx_los = st & UX3320_RX_LOS;
	d->tx_fault = st & UX3320_TX_FAULT;
	d->soft_tx_disable = st & UX3320_SOFT_TX_DISABLE;
	d->tx_disable_pin = st & UX3320_TX_DISABLE;
	d->temperature_mc = (s16)get_unaligned_be16(ddm) * 1000 / 256;
	d->voltage_uv = get_unaligned_be16(ddm + 2) * 100;
	d->bias_ua = get_unaligned_be16(ddm + 4) * 2;
	d->tx_power_raw = get_unaligned_be16(ddm + 6);
	d->tx_power_uw = d->tx_power_raw / 10;
	d->rx_power_nw = get_unaligned_be16(ddm + 8) * 100;
}

int g2425g_ux3320_read_ddm(struct g2425g_ux3320 *u, struct onu_optics_ddm *d)
{
	u8 ddm[16];
	int ret;

	mutex_lock(&u->lock);
	ret = ux3320_onu_read(u, 0x60, ddm, sizeof(ddm));
	mutex_unlock(&u->lock);
	if (!ret)
		ux3320_onu_decode(ddm, d);
	return ret;
}

/*
 * Soft TX disable (A2 0x6e bit 6) with readback. The board TX_DISABLE line
 * (GPIO21) is the primary laser gate and is driven by gpon-onu.ko; this is
 * the second, chip-side gate.
 */
int g2425g_ux3320_soft_tx_disable(struct g2425g_ux3320 *u, bool disable)
{
	u8 st;
	int ret;

	mutex_lock(&u->lock);
	ret = ux3320_onu_write(u, UX3320_STATUS,
			       disable ? UX3320_CTRL_TX_OFF : UX3320_CTRL_TX_ON);
	if (!ret)
		ret = ux3320_onu_read(u, UX3320_STATUS, &st, 1);
	if (!ret && !!(st & UX3320_SOFT_TX_DISABLE) != disable)
		ret = -EIO;
	if (!ret)
		u->tx_ctrl_writes++;
	mutex_unlock(&u->lock);
	return ret;
}

/*
 * Read-only check that the chip holds a transmitter setup. Stock firmware
 * loads it into volatile registers at every boot (bank 0 user settings,
 * bank 3 calibration words, bank 4 bias LUT, bank 5 modulation LUT); after
 * a power cycle straight into OpenWrt all of these read zero
 * (notes/research/gpon.md 12.9). Only counts are reported.
 */
int g2425g_ux3320_tx_calibrated(struct g2425g_ux3320 *u, struct g2425g_ux3320_cal *cal)
{
	u8 *buf, st;
	int ret, i;

	memset(cal, 0, sizeof(*cal));
	buf = kzalloc(128, GFP_KERNEL);
	if (!buf)
		return -ENOMEM;

	mutex_lock(&u->lock);
	ret = ux3320_onu_read(u, UX3320_STATUS, &st, 1);
	if (!ret)
		ret = ux3320_onu_read_bank(u, 0, buf, 128);
	for (i = 0; !ret && i < 128; i++)
		cal->bank0_nz += !!buf[i];
	if (!ret)
		ret = ux3320_onu_read_bank(u, 3, buf, 128);
	for (i = 0; !ret && i < 128; i++)
		if (ux3320_bank3_cal_reg(0x80 + i))
			cal->bank3_cal_nz += !!buf[i];
	if (!ret)
		ret = ux3320_onu_read_bank(u, 4, buf, UX3320_LUT_LEN);
	for (i = 0; !ret && i < UX3320_LUT_LEN; i++)
		cal->bank4_nz += !!buf[i];
	if (!ret)
		ret = ux3320_onu_read_bank(u, 5, buf, UX3320_LUT_LEN);
	for (i = 0; !ret && i < UX3320_LUT_LEN; i++)
		cal->bank5_nz += !!buf[i];
	mutex_unlock(&u->lock);
	kfree_sensitive(buf);
	if (ret)
		return ret;

	cal->ok = !(st & (UX3320_DATA_NOT_READY | UX3320_TX_FAULT)) &&
		  cal->bank0_nz >= UX3320_CAL_MIN_BANK0 &&
		  cal->bank3_cal_nz >= UX3320_CAL_MIN_BANK3 &&
		  cal->bank4_nz >= UX3320_CAL_MIN_LUT &&
		  cal->bank5_nz >= UX3320_CAL_MIN_LUT;
	return cal->ok ? 0 : -ENODEV;
}

/*
 * TX calibration restore. The chip's registers are volatile: after a power
 * cut they are blank, and stock firmware reloads them at every boot from
 * the unit's own "bosa" partition plus constant tables (ux3320-tables.h).
 * This is a clean-room implementation of that load, written from the
 * documented sequence (notes/research/gpon.md 7) and checked against an
 * emulation of stock on every branch and against a calibrated chip.
 * Differences from stock: soft TX disable (0x6e = 0x42) stays on the whole
 * time (stock ends by switching it off), a bosa partition with a bad head
 * or CRC is refused (stock falls back to defaults), and every written byte
 * that the chip does not update itself is read back and compared.
 * Nothing per-unit is logged.
 */
static int tx_cal_restore = 1;
module_param(tx_cal_restore, int, 0444);
MODULE_PARM_DESC(tx_cal_restore,
	"at bind, load the TX calibration from the bosa partition into the chip's volatile registers: 0 never, 1 if the chip holds none (default), 2 always");

#define UX3320_BOSA_LEN		0x200
#define UX3320_BOSA_HEAD	0x55aa
#define UX3320_BOSA_LUT		0x100
#define UX3320_BOSA_LUT_BASE	16	/* LE16 entries from here */
#define UX3320_LUT_N		84	/* 10-bit entries in a 105-byte LUT */

/* image slots: 0 = lower page, then banks 0, 3, 4, 5, 6 */
struct ux3320_cal_ctx {
	struct g2425g_ux3320 *u;
	int bank;
	int err;
	u32 writes;
	u8 img[6][128];
	bool set[6][128];
};

static int ux3320_cal_slot(int bank)
{
	switch (bank) {
	case 0: return 1;
	case 3: return 2;
	case 4: return 3;
	case 5: return 4;
	case 6: return 5;
	default: return -1;
	}
}

static void ux3320_cal_sel(struct ux3320_cal_ctx *c, u8 bank)
{
	if (c->err)
		return;
	if (ux3320_cal_slot(bank) < 0) {
		c->err = -EINVAL;
		return;
	}
	c->err = ux3320_i2c_write(c->u, UX3320_PAGE_SELECT, bank);
	c->bank = bank;
	c->writes++;
}

static void ux3320_cal_w(struct ux3320_cal_ctx *c, u8 reg, u8 val)
{
	int slot = reg < 0x80 ? 0 : ux3320_cal_slot(c->bank);

	if (c->err)
		return;
	/* the laser stays gated: 0x6e only ever gets soft TX disable */
	if (reg == UX3320_PAGE_SELECT || slot < 0 ||
	    WARN_ON_ONCE(reg == UX3320_STATUS && val != UX3320_CTRL_TX_OFF)) {
		c->err = -EPERM;
		return;
	}
	c->err = ux3320_i2c_write(c->u, reg, val);
	c->img[slot][reg & 0x7f] = val;
	c->set[slot][reg & 0x7f] = true;
	c->writes++;
}

static void ux3320_cal_wtab(struct ux3320_cal_ctx *c, const u8 *t, int n)
{
	int i;

	for (i = 0; i < n; i++)
		ux3320_cal_w(c, 0x80 + i, t[i]);
}

/* new = (old & keep) | or, in the selected bank */
static void ux3320_cal_rmw(struct ux3320_cal_ctx *c, u8 reg, u8 keep, u8 or)
{
	u8 old;

	if (c->err)
		return;
	c->err = ux3320_onu_read(c->u, reg, &old, 1);
	ux3320_cal_w(c, reg, (old & keep) | or);
}

static void ux3320_unpack10(const u8 *b, u16 *v)
{
	int i;

	for (i = 0; i < UX3320_LUT_N; i += 4, b += 5) {
		v[i] = b[0] << 2 | b[1] >> 6;
		v[i + 1] = (b[1] & 0x3f) << 4 | b[2] >> 4;
		v[i + 2] = (b[2] & 0xf) << 6 | b[3] >> 2;
		v[i + 3] = (b[3] & 3) << 8 | b[4];
	}
}

static void ux3320_pack10(const u16 *v, u8 *b)
{
	int i;

	for (i = 0; i < UX3320_LUT_N; i += 4, b += 5) {
		b[0] = v[i] >> 2;
		b[1] = (v[i] << 6) + (v[i + 1] >> 4);
		b[2] = (v[i + 1] << 4) + (v[i + 2] >> 6);
		b[3] = (v[i + 2] << 2) + (v[i + 3] >> 8);
		b[4] = v[i + 3];
	}
}

static u16 ux3320_crc16_modbus(const u8 *d, int n)
{
	u16 crc = 0xffff;
	int i;

	while (n--) {
		crc ^= *d++;
		for (i = 0; i < 8; i++)
			crc = crc & 1 ? (crc >> 1) ^ 0xa001 : crc >> 1;
	}
	return crc;
}

static int ux3320_read_bosa(u8 *buf)
{
	struct mtd_info *mtd = get_mtd_device_nm("bosa");
	size_t got = 0;
	int ret;

	if (IS_ERR(mtd))
		return PTR_ERR(mtd);
	ret = mtd_read(mtd, 0, UX3320_BOSA_LEN, &got, buf);
	put_mtd_device(mtd);
	if (mtd_is_bitflip(ret))
		ret = 0;
	if (!ret && got != UX3320_BOSA_LEN)
		ret = -EIO;
	if (ret)
		return ret;
	if (get_unaligned_le16(buf) != UX3320_BOSA_HEAD ||
	    get_unaligned_le16(buf + 0x7e) != ux3320_crc16_modbus(buf, 0x7e))
		return -EBADMSG;
	return 0;
}

/* stock closed-loop setup for bosa param 87 == 0 (single loop) */
static void ux3320_cal_single_loop(struct ux3320_cal_ctx *c, const u8 *p, const u8 *lut)
{
	u16 *v, *gen;
	u8 *packed;
	u32 tgt, idx, ref, scale, x;
	int i;

	ux3320_cal_sel(c, 3);
	ux3320_cal_w(c, 0x89, 0xc0);
	ux3320_cal_w(c, 0x91, 0xc8);
	ux3320_cal_w(c, 0x8c, p[50]);
	if (c->err)
		return;

	v = kcalloc(2 * UX3320_LUT_N, sizeof(*v), GFP_KERNEL);
	packed = kzalloc(UX3320_LUT_LEN, GFP_KERNEL);
	if (!v || !packed) {
		c->err = -ENOMEM;
		goto out;
	}
	gen = v + UX3320_LUT_N;
	idx = p[47] | p[48] << 8;

	/* modulation LUT: the unit's base LUT scaled to its target */
	tgt = p[45] | p[46] << 8;
	if (tgt < 1024 && idx < 256) {
		/* stock indexes past the 120-entry table here; refuse instead */
		i = ((idx - 65) & 0x1fe) / 2;
		ref = i < 120 ? get_unaligned_le16(lut + UX3320_BOSA_LUT_BASE + 2 * i) : 0;
		if (!ref) {
			c->err = -EBADMSG;
			goto out;
		}
		scale = tgt * 10000 / ref;
		for (i = 0; i < UX3320_LUT_N; i++) {
			x = get_unaligned_le16(lut + UX3320_BOSA_LUT_BASE + 2 * i) * scale + 5000;
			v[i] = min_t(u32, 1023, (x / 10000) & 0xffff);
		}
		ux3320_pack10(v, packed);
		ux3320_cal_sel(c, 5);
		ux3320_cal_wtab(c, packed, UX3320_LUT_LEN);
		ux3320_cal_sel(c, 3);
		ux3320_cal_rmw(c, 0x82, 0xff, 0x40);
	}

	/* bias LUT: the generic table scaled to the unit's target */
	tgt = p[88] | p[89] << 8;
	if (tgt < 1024 && idx < 256) {
		ux3320_unpack10(ux3320_t_bias, gen);
		i = ((idx - 65) & 0x1fe) / 2;
		ref = i < UX3320_LUT_N ? gen[i] : 0;
		if (!ref) {
			c->err = -EINVAL;
			goto out;
		}
		scale = tgt * 10000 / ref;
		if (scale < 1000 || scale >= 50001)
			scale = 1;
		for (i = 0; i < UX3320_LUT_N; i++)
			v[i] = ((gen[i] * scale + 5000) / 10000) & 0xffff;
		ux3320_pack10(v, packed);
		ux3320_cal_sel(c, 4);
		ux3320_cal_wtab(c, packed, UX3320_LUT_LEN);
	}
out:
	kfree_sensitive(packed);
	kfree_sensitive(v);
}

static void ux3320_cal_sequence(struct ux3320_cal_ctx *c, const u8 *bosa, bool s0)
{
	const u8 *p = bosa, *lut = bosa + UX3320_BOSA_LUT;
	static const u8 v83[] = { 0x40, 0x00, 0x60 };
	u16 a;
	s16 v;
	s32 q;
	int i;

	for (i = 0; i < ARRAY_SIZE(ux3320_t_ddm); i++)
		ux3320_cal_w(c, i, i == UX3320_STATUS ? UX3320_CTRL_TX_OFF : ux3320_t_ddm[i]);
	ux3320_cal_sel(c, 0);
	ux3320_cal_wtab(c, ux3320_t_user, sizeof(ux3320_t_user));
	ux3320_cal_sel(c, 4);
	ux3320_cal_wtab(c, ux3320_t_bias, sizeof(ux3320_t_bias));
	ux3320_cal_sel(c, 5);
	ux3320_cal_wtab(c, ux3320_t_mod, sizeof(ux3320_t_mod));
	if (p[42] == 2) {
		ux3320_cal_sel(c, 6);
		for (i = 0; i < sizeof(ux3320_t_apd); i++)
			ux3320_cal_w(c, 0x80 + i, 0);
	} else if (p[42] == 1) {
		ux3320_cal_sel(c, 6);
		ux3320_cal_wtab(c, ux3320_t_apd, sizeof(ux3320_t_apd));
	}
	ux3320_cal_sel(c, 3);
	ux3320_cal_wtab(c, s0 ? ux3320_t_dev_s0 : ux3320_t_dev, 128);
	if (p[42] == 2)
		ux3320_cal_w(c, 0x98, 9);

	if (p[87] == 0) {
		ux3320_cal_single_loop(c, p, lut);
	} else if (p[87] == 1) {
		ux3320_cal_sel(c, 3);
		ux3320_cal_w(c, 0x89, 0xe0);
		ux3320_cal_w(c, 0x91, 0xcc);
		ux3320_cal_w(c, 0x8c, p[50]);
		ux3320_cal_rmw(c, 0x8f, 0x07, p[44] << 3);
	}
	/* stock writes this one into whichever bank is selected */
	if (p[90] < ARRAY_SIZE(v83))
		ux3320_cal_w(c, 0x83, v83[p[90]]);

	ux3320_cal_sel(c, 3);
	ux3320_cal_w(c, 0xc0, p[68]);
	ux3320_cal_w(c, 0xc1, p[67]);
	ux3320_cal_w(c, 0xc4, p[68]);
	ux3320_cal_w(c, 0xc5, p[67]);
	ux3320_cal_w(c, 0xc2, p[70]);
	ux3320_cal_w(c, 0xc3, p[69]);
	ux3320_cal_w(c, 0xc6, p[70]);
	ux3320_cal_w(c, 0xc7, p[69]);
	a = p[68] << 8 | p[67];
	v = (s16)(p[70] << 8 | p[69]);
	if (a) {
		q = ((-(s32)v) * 256 + 8095) / (s32)a;
		ux3320_cal_w(c, 0xce, q >> 8);
		ux3320_cal_w(c, 0xcf, q);
	}
	/* 3162 - 100 * v is never zero for a 16-bit v */
	q = (3162 * (s32)a) / (3162 - 100 * (s32)v);
	ux3320_cal_w(c, 0xc8, q >> 8);
	ux3320_cal_w(c, 0xc9, q);
	ux3320_cal_w(c, 0xca, 0);
	ux3320_cal_w(c, 0xcb, 0);
	ux3320_cal_w(c, 0xbc, p[62]);
	ux3320_cal_w(c, 0xbd, p[61]);
	ux3320_cal_w(c, 0xbe, p[64]);
	ux3320_cal_w(c, 0xbf, p[63]);
	for (i = 0; i < 12; i += 4) {
		ux3320_cal_w(c, 0xaa + i, p[77]);
		ux3320_cal_w(c, 0xab + i, p[76]);
	}
	for (i = 0; i < 12; i += 4) {
		ux3320_cal_w(c, 0xa8 + i, p[75]);
		ux3320_cal_w(c, 0xa9 + i, p[74]);
	}
	ux3320_cal_w(c, 0xb6, p[91]);
	ux3320_cal_w(c, 0xb7, p[92]);
	if (p[94])
		ux3320_cal_w(c, 0x95, p[93]);
	if (p[94] >= 2 && s0)
		ux3320_cal_w(c, 0x83, p[95]);
	ux3320_cal_w(c, 0x9d, p[71]);
}

/* bytes the chip updates by itself (DDM, flags, status, IDs) are not compared */
static bool ux3320_cal_live(int slot, int off)
{
	return (slot == 0 && off >= 0x60) || (slot == 2 && off >= 0xde - 0x80);
}

static int ux3320_cal_verify(struct ux3320_cal_ctx *c, u32 *bad)
{
	static const u8 banks[] = { 0, 3, 4, 5, 6 };
	u8 rb[128];
	int slot, i, ret = 0;

	*bad = 0;
	for (slot = 0; !ret && slot < 6; slot++) {
		if (!slot) {
			for (i = 0; !ret && i < 0x60; i += 16)
				ret = ux3320_onu_read(c->u, i, rb + i, 16);
		} else {
			ret = ux3320_onu_read_bank(c->u, banks[slot - 1], rb, 128);
		}
		for (i = 0; !ret && i < 128; i++)
			if (c->set[slot][i] && !ux3320_cal_live(slot, i) &&
			    rb[i] != c->img[slot][i])
				(*bad)++;
	}
	memzero_explicit(rb, sizeof(rb));
	return ret;
}

static int ux3320_tx_cal_load(struct g2425g_ux3320 *u)
{
	struct device *dev = &u->client->dev;
	struct ux3320_cal_ctx *c;
	u8 *bosa, st = 0;
	u32 bad = 0;
	int ret, tries;

	bosa = kzalloc(UX3320_BOSA_LEN, GFP_KERNEL);
	c = kzalloc(sizeof(*c), GFP_KERNEL);
	if (!bosa || !c) {
		ret = -ENOMEM;
		goto out;
	}
	ret = ux3320_read_bosa(bosa);
	if (ret) {
		dev_err(dev, "TX calibration: no valid bosa partition (%d); not loading\n", ret);
		goto out;
	}
	c->u = u;
	c->bank = -1;

	mutex_lock(&u->lock);
	for (tries = 0; tries < 200; tries++) {
		ret = ux3320_onu_read(u, UX3320_STATUS, &st, 1);
		if (ret || !(st & UX3320_DATA_NOT_READY))
			break;
		usleep_range(5000, 10000);
	}
	if (!ret && (st & UX3320_DATA_NOT_READY))
		ret = -ETIMEDOUT;
	if (!ret) {
		ux3320_cal_sequence(c, bosa, !memcmp(u->chip_id, "UX3320S0", 8));
		ret = c->err;
	}
	if (!ret)
		ret = ux3320_cal_verify(c, &bad);
	if (ux3320_onu_write(u, UX3320_PAGE_SELECT, u->bank_at_probe) && !ret)
		ret = -EIO;
	if (!ret && !bad) {
		ret = ux3320_onu_read(u, UX3320_STATUS, &st, 1);
		if (!ret && !(st & UX3320_SOFT_TX_DISABLE))
			ret = -EIO;
	}
	mutex_unlock(&u->lock);

	if (ret)
		dev_err(dev, "TX calibration load failed after %u writes (%d)\n", c->writes, ret);
	else if (bad)
		dev_err(dev, "TX calibration load: %u bytes did not read back\n", bad);
	else
		dev_info(dev, "TX calibration loaded from the bosa partition (%u writes, readback OK, soft TX disable on)\n",
			 c->writes);
	if (!ret && bad)
		ret = -EIO;
out:
	kfree_sensitive(c);
	kfree_sensitive(bosa);
	return ret;
}

static void *ux3320_optics_get(struct device_node *np, struct device **devp)
{
	struct i2c_client *client = of_find_i2c_device_by_node(np);
	struct g2425g_ux3320 *u;

	if (!client)
		return ERR_PTR(-EPROBE_DEFER);
	device_lock(&client->dev);
	if (client->dev.driver != &ux3320_onu_driver.driver) {
		device_unlock(&client->dev);
		put_device(&client->dev);
		return ERR_PTR(-EPROBE_DEFER);
	}
	u = i2c_get_clientdata(client);
	device_unlock(&client->dev);
	*devp = &client->dev;
	return u;
}

static void ux3320_optics_put(void *chip)
{
	struct g2425g_ux3320 *u = chip;

	put_device(&u->client->dev);
}

static int ux3320_optics_soft_tx_disable(void *chip, bool disable)
{
	return g2425g_ux3320_soft_tx_disable(chip, disable);
}

static int ux3320_optics_read_ddm(void *chip, struct onu_optics_ddm *d)
{
	return g2425g_ux3320_read_ddm(chip, d);
}

static int ux3320_optics_tx_ready(void *chip)
{
	struct g2425g_ux3320_cal cal;

	return g2425g_ux3320_tx_calibrated(chip, &cal);
}

const struct onu_optics_ops g2425g_ux3320_optics = {
	.get = ux3320_optics_get,
	.put = ux3320_optics_put,
	.soft_tx_disable = ux3320_optics_soft_tx_disable,
	.read_ddm = ux3320_optics_read_ddm,
	.tx_ready = ux3320_optics_tx_ready,
};
EXPORT_SYMBOL_GPL(g2425g_ux3320_optics);

static ssize_t status_show(struct device *dev, struct device_attribute *attr,
			   char *buf)
{
	struct g2425g_ux3320 *u = i2c_get_clientdata(to_i2c_client(dev));
	struct onu_optics_ddm d;
	int ret = g2425g_ux3320_read_ddm(u, &d);

	if (ret)
		return ret;
	return sysfs_emit(buf,
		"driver=ux3320-onu " G2425G_ONU_VERSION "\n"
		"build=" G2425G_ONU_BUILD "\n"
		"chip_id=%s\n"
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
		"tx_ctrl_writes=%u\n",
		u->chip_id, d.temperature_mc, d.voltage_uv, d.bias_ua,
		d.tx_power_uw, d.rx_power_nw, d.status, d.data_not_ready,
		d.tx_fault, d.soft_tx_disable, d.tx_disable_pin,
		!(d.soft_tx_disable || d.tx_disable_pin), u->tx_ctrl_writes);
}
static DEVICE_ATTR_RO(status);

/*
 * Read-only calibration presence check (counts only), plus what the stock
 * load branches on: the bosa mode bytes (APD mode p[42], loop mode p[87],
 * 0x83 selector p[90]) and the live bank 3 loop-control registers they set
 * (0x82 0x83 0x89 0x8c 0x8f 0x91). None of these identify a unit; they
 * show which branch a B1 unit takes and let a cold load be compared with
 * the state stock left behind (issue #89). -1 means the bosa read failed.
 */
static ssize_t tx_calibration_show(struct device *dev,
				   struct device_attribute *attr, char *buf)
{
	static const u8 loop_regs[] = { 0x82, 0x83, 0x89, 0x8c, 0x8f, 0x91 };
	struct g2425g_ux3320 *u = i2c_get_clientdata(to_i2c_client(dev));
	struct g2425g_ux3320_cal cal;
	int ret = g2425g_ux3320_tx_calibrated(u, &cal);
	int apd = -1, loop = -1, sel83 = -1, i, len;
	u8 *b3, *bosa;

	if (ret && ret != -ENODEV)
		return ret;
	b3 = kzalloc(128, GFP_KERNEL);
	bosa = kzalloc(UX3320_BOSA_LEN, GFP_KERNEL);
	if (!b3 || !bosa) {
		ret = -ENOMEM;
		goto out;
	}
	if (!ux3320_read_bosa(bosa)) {
		apd = bosa[42];
		loop = bosa[87];
		sel83 = bosa[90];
	}
	mutex_lock(&u->lock);
	ret = ux3320_onu_read_bank(u, 3, b3, 128);
	mutex_unlock(&u->lock);
	if (ret)
		goto out;
	len = sysfs_emit(buf,
		"calibrated=%u\nbank0_nonzero=%u\nbank3_cal_nonzero=%u/33\n"
		"bank4_bias_lut_nonzero=%u/%u\nbank5_mod_lut_nonzero=%u/%u\n"
		"bosa_apd_mode=%d\nbosa_loop_mode=%d\nbosa_r83_sel=%d\n",
		cal.ok, cal.bank0_nz, cal.bank3_cal_nz, cal.bank4_nz,
		UX3320_LUT_LEN, cal.bank5_nz, UX3320_LUT_LEN, apd, loop, sel83);
	for (i = 0; i < ARRAY_SIZE(loop_regs); i++)
		len += sysfs_emit_at(buf, len, "bank3_%02x=0x%02x\n",
				     loop_regs[i], b3[loop_regs[i] - 0x80]);
	ret = len;
out:
	kfree_sensitive(bosa);
	kfree(b3);
	return ret;
}
static DEVICE_ATTR_RO(tx_calibration);

static struct attribute *ux3320_onu_attrs[] = {
	&dev_attr_status.attr,
	&dev_attr_tx_calibration.attr,
	NULL,
};
ATTRIBUTE_GROUPS(ux3320_onu);

static int ux3320_onu_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct g2425g_ux3320 *u;
	u8 id[UX3320_CHIP_ID_SIZE];
	int i, ret;

	if (!i2c_check_functionality(client->adapter, I2C_FUNC_I2C))
		return -EOPNOTSUPP;
	u = devm_kzalloc(dev, sizeof(*u), GFP_KERNEL);
	if (!u)
		return -ENOMEM;
	u->client = client;
	mutex_init(&u->lock);
	i2c_set_clientdata(client, u);

	ret = ux3320_onu_read(u, UX3320_PAGE_SELECT, &u->bank_at_probe, 1);
	if (ret)
		return dev_err_probe(dev, ret, "no answer at 0x%02x\n", client->addr);

	mutex_lock(&u->lock);
	ret = ux3320_onu_write(u, UX3320_PAGE_SELECT, UX3320_ID_BANK);
	if (!ret)
		ret = ux3320_onu_read(u, UX3320_CHIP_ID, id, sizeof(id));
	if (ux3320_onu_write(u, UX3320_PAGE_SELECT, u->bank_at_probe) && !ret)
		ret = -EIO;
	mutex_unlock(&u->lock);
	if (ret)
		return dev_err_probe(dev, ret, "chip ID read failed\n");
	for (i = 0; i < UX3320_CHIP_ID_SIZE; i++)
		u->chip_id[i] = (id[i] >= 0x20 && id[i] < 0x7f) ? id[i] : '.';
	/*
	 * Some units read the ID bytes as all 0xFF, both from cold and after
	 * stock's init (seen on a G-2425G with the YJC BOSA). Their stock
	 * driver never reads the ID and always loads the UX3320B1 device
	 * settings, so a blank ID is taken as that: the TX calibration load
	 * then uses the B1 table (not "UX3320S0"), and g2425g-fibre does not
	 * use the built-in UX3320S0 receive init. Any other ID is refused.
	 */
	if (!memchr_inv(id, 0xff, sizeof(id))) {
		strscpy(u->chip_id, "blank", sizeof(u->chip_id));
		dev_warn(dev, "chip ID not programmed (all 0xff): handled as UX3320B1, as its stock driver does\n");
	} else if (memcmp(id, "UX3320", 6)) {
		return dev_err_probe(dev, -ENODEV, "unexpected chip ID \"%s\"\n", u->chip_id);
	}

	/* laser-off at bind: soft TX disable on (GPIO21 is the hog/gpon-onu) */
	ret = g2425g_ux3320_soft_tx_disable(u, true);
	if (ret)
		return dev_err_probe(dev, ret, "cannot set the soft TX disable\n");

	dev_info(dev, "%s, " G2425G_ONU_BUILD " build; soft TX disable on\n", u->chip_id);

	if (tx_cal_restore) {
		struct g2425g_ux3320_cal cal;

		ret = g2425g_ux3320_tx_calibrated(u, &cal);
		if (ret == -ENODEV || tx_cal_restore == 2) {
			dev_info(dev, "TX calibration %s: loading it\n",
				 ret ? "missing (power cut?)" : "present, reload forced");
			if (!ux3320_tx_cal_load(u))
				ret = g2425g_ux3320_tx_calibrated(u, &cal);
			dev_info(dev, "TX calibration check after load: %s\n",
				 ret ? "still not calibrated" : "calibrated");
		}
	}
	return 0;
}

static void ux3320_onu_remove(struct i2c_client *client)
{
	struct g2425g_ux3320 *u = i2c_get_clientdata(client);

	/* leave the chip-side gate closed */
	if (g2425g_ux3320_soft_tx_disable(u, true))
		dev_crit(&client->dev, "could not set the soft TX disable at unbind\n");
}

static const struct of_device_id ux3320_onu_of_match[] = {
	{ .compatible = "ux,ux3320b1" },
	{ }
};
MODULE_DEVICE_TABLE(of, ux3320_onu_of_match);

static struct i2c_driver ux3320_onu_driver = {
	.driver = {
		.name = "ux3320-onu",
		.of_match_table = ux3320_onu_of_match,
		.dev_groups = ux3320_onu_groups,
		/* unbinding under gpon-onu would pull the optics away mid-burst */
		.suppress_bind_attrs = true,
	},
	.probe = ux3320_onu_probe,
	.remove = ux3320_onu_remove,
};
module_i2c_driver(ux3320_onu_driver);

MODULE_DESCRIPTION("Xiamen UX UX3320 optics, G-2425G GPON ONU variant");
MODULE_VERSION(G2425G_ONU_VERSION);
MODULE_LICENSE("GPL");
