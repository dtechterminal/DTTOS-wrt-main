// SPDX-License-Identifier: GPL-2.0-only
/*
 * bosa-rx.ko: Semtech's GN25L98 and GN28L95 (2.5G GPON laser driver, limiting
 * amplifier and APD controller), and the names of their relatives.
 *
 * Register meanings: the GPL-2.0-only driver drivers/net/bob/semtech/gn25l95.c
 * of github.com/Sirherobrine23/airoha_kernel (d38d836bd783), OpenONU's
 * rtl9617c bosa.c (identification), and what Nokia's own firmware writes at
 * every start, read from its disassembly. Nothing here has met the chip yet.
 *
 * What reaches the chip (gn25_write_ok() is the whole list):
 *  - zeros into the laser's bias and modulation tables (banks 5 and 4);
 *  - bank 6 from 0xc0: the APD voltage by temperature;
 *  - bank 2: the APD controller, loss of signal, and how measurements are
 *    scaled; 0 as the laser's power target; 0 as the startup key, or with the
 *    option startup_key=1 the key itself, after the tables were read back 0.
 * No register that sets a laser current is ever written with anything else
 * than 0, so the calibration record cannot matter to the laser.
 */
#include <linux/delay.h>
#include <linux/kernel.h>
#include <linux/math64.h>
#include <linux/string.h>
#include <linux/unaligned.h>

#include "g2425g_rx_only.h"
#include "bosa-rx.h"

#define GN25_BANK_CTRL		2
#define GN25_BANK_MOD		4
#define GN25_BANK_BIAS		5
#define GN25_BANK_APD		6
#define GN25_APD_LUT		0xc0
#define GN25_APD_LUT_N		32
#define GN25_APD_DAC_MAX	511
#define GN25_KEY		0x6a

/* measurement scaling, at the same place in both chips */
#define GN25_TEMP_SLOPE		0xd2
#define GN25_TEMP_OFFSET	0xd4
#define GN25_TX_SLOPE		0xde
#define GN25_RX_QUAD		0xe2
#define GN25_SCALE_LAST		0xe7

/* fields of Nokia's factory record, the same in both chips' */
#define REC_VBR			29	/* le16, 10 mV: APD breakdown voltage */
#define REC_VBR_SLOPE_COLD	31	/* le32, 10 mV per degree */
#define REC_VBR_SLOPE_HOT	35
#define REC_TEMP_OFFSET		39	/* le16 */
#define REC_TX_SCALE		41	/* le16 slope, offset */
#define REC_RX_SCALE		45	/* le16 square, slope, offset */
#define REC_LOS_LEVEL		51
#define REC_VERSION		52
#define REC_TEMP_SLOPE_LO	54
#define REC_TEMP_SLOPE_HI	55
#define REC_APD_CTRL		56
#define REC_R1			116	/* le16, the APD divider on the board */
#define REC_R2			118
#define REC_VBR_TEMP		120	/* le16, 0.01 degree */
#define REC_VBR_MARGIN		122	/* le16, 10 mV below breakdown */
#define REC_VERSION_VBR_TEMP	0x11	/* Vbr was measured at REC_VBR_TEMP */

struct gn25_map {
	u8 key;			/* bank 2: startup key, 0 = safe mode */
	u8 power_target;	/* bank 2: the laser's power target */
	u8 apd_first, apd_last;	/* bank 2: the APD controller */
	u8 los_ctrl, los_level;	/* next to each other */
	u8 los_flip;		/* the record's level has these bits the other way */
	u8 state;		/* bank 2: bit 0 has an EEPROM, bit 1 ready */
	bool has_ready;
	u8 ee_ctrl, ee_off;	/* bank 2: value that stops EEPROM updates */
	const struct bosa_rx_reg *set;		/* stock's constants written */
	unsigned int n_set;
	const struct bosa_rx_reg *other;	/* only compared, for the report */
	unsigned int n_other;
};

static const struct bosa_rx_reg gn25l98_set[] = {
	{ 0xc7, 0x03 },		/* no EEPROM updates: first */
	{ 0x99, 0xce }, { 0x9a, 0x2d }, { 0x9b, 0x60 }, { 0x9c, 0x52 }, { 0x9d, 0x10 },
	{ 0xbb, 0x19 }, { 0xbc, 0x1a },
	{ 0xd2, 0x01 }, { 0xd3, 0x56 }, { 0xd4, 0xc3 }, { 0xd5, 0xb7 },
	{ 0xd6, 0x00 }, { 0xd7, 0x9c }, { 0xd8, 0x00 }, { 0xd9, 0x00 },
	{ 0xda, 0x01 }, { 0xdb, 0x90 }, { 0xdc, 0x00 }, { 0xdd, 0x00 },
};

/* settings of stock whose meaning we do not know: left alone, and the ones
 * that differ on a unit are named in the status (no per-unit value) */
static const struct bosa_rx_reg gn25l98_other[] = {
	{ 0x9e, 0x00 }, { 0x9f, 0x00 }, { 0xa0, 0x0c }, { 0xa1, 0x00 }, { 0xa2, 0x1a },
	{ 0xa3, 0x40 }, { 0xa4, 0xc5 }, { 0xa6, 0x61 }, { 0xa7, 0x45 }, { 0xad, 0xf9 },
	{ 0xae, 0xfe }, { 0xaf, 0xc6 }, { 0xb1, 0x4e }, { 0xb2, 0x04 }, { 0xb3, 0x00 },
	{ 0xb4, 0x00 }, { 0xb5, 0x00 }, { 0xb6, 0x00 }, { 0xb8, 0x00 }, { 0xb9, 0x00 },
	{ 0xba, 0x0b }, { 0xbd, 0x00 }, { 0xbe, 0x9a }, { 0xbf, 0x00 }, { 0xc1, 0x02 },
	{ 0xc2, 0x00 }, { 0xc3, 0xa0 }, { 0xd0, 0xff },
};

static const struct gn25_map gn25l98_map = {
	.key = 0x98, .power_target = 0xa8,
	.apd_first = 0x99, .apd_last = 0x9d,
	.los_ctrl = 0xbb, .los_level = 0xbc, .los_flip = 0x80,
	.state = 0xc0, .has_ready = true,
	.ee_ctrl = 0xc7, .ee_off = 0x03,
	.set = gn25l98_set, .n_set = ARRAY_SIZE(gn25l98_set),
	.other = gn25l98_other, .n_other = ARRAY_SIZE(gn25l98_other),
};

static const struct bosa_rx_reg gn28l95_set[] = {
	{ 0xad, 0x8a }, { 0xae, 0x1f }, { 0xaf, 0x3f }, { 0xb0, 0x60 }, { 0xb1, 0x57 },
	{ 0xb2, 0x12 },
	{ 0xab, 0x01 }, { 0xac, 0x1c },
	{ 0xd2, 0x01 }, { 0xd3, 0x71 }, { 0xd4, 0xbd }, { 0xd5, 0x91 },
	{ 0xd6, 0x00 }, { 0xd7, 0x9c }, { 0xd8, 0x00 }, { 0xd9, 0x00 },
	{ 0xda, 0x01 }, { 0xdb, 0x90 }, { 0xdc, 0x00 }, { 0xdd, 0x00 },
};

static const struct gn25_map gn28l95_map = {
	.key = 0x88, .power_target = 0x95,
	.apd_first = 0xad, .apd_last = 0xb2,
	.los_ctrl = 0xab, .los_level = 0xac,
	.state = 0xc7,
	.set = gn28l95_set, .n_set = ARRAY_SIZE(gn28l95_set),
};

static bool gn25_write_ok(const struct bosa_rx *b, u8 reg, u8 val)
{
	const struct gn25_map *m = b->chip->map;

	switch (b->bank) {
	case GN25_BANK_MOD:
	case GN25_BANK_BIAS:
		return val == 0;
	case GN25_BANK_APD:
		return reg >= GN25_APD_LUT;
	case GN25_BANK_CTRL:
		if (reg == m->key)
			return val == 0 || (val == GN25_KEY && b->want_key);
		if (reg == m->power_target)
			return val == 0;
		if (m->ee_ctrl && reg == m->ee_ctrl)
			return val == m->ee_off;
		return (reg >= m->apd_first && reg <= m->apd_last) ||
		       reg == m->los_ctrl || reg == m->los_level ||
		       (reg >= GN25_TEMP_SLOPE && reg <= GN25_SCALE_LAST);
	default:
		return false;
	}
}

static s32 rec16(const struct bosa_rx *b, unsigned int at)
{
	return get_unaligned_le16(b->rec + at);
}

static s32 rec32(const struct bosa_rx *b, unsigned int at)
{
	return (s32)get_unaligned_le32(b->rec + at);
}

/*
 * The APD's voltage for 32 temperatures, 5 degrees apart from -40, as stock
 * works it out: the breakdown voltage at that temperature less a margin, over
 * the board's divider, in steps of the 9-bit DAC. A record whose numbers no
 * APD can have gives no table: then the APD is left as the chip has it.
 */
static int gn25_apd_lut(const struct bosa_rx *b, u8 lut[2 * GN25_APD_LUT_N])
{
	s32 vbr = rec16(b, REC_VBR), cold = rec32(b, REC_VBR_SLOPE_COLD);
	s32 hot = rec32(b, REC_VBR_SLOPE_HOT), r1 = rec16(b, REC_R1), r2 = rec16(b, REC_R2);
	s32 margin = rec16(b, REC_VBR_MARGIN);
	int i;

	if (margin < 1 || margin > 500)
		margin = 300;
	if (cold < 0 || cold > 50 || hot < 0 || hot > 50 || vbr < 2000 || vbr > 6500 ||
	    r1 < 5000 || r1 > 60000 || r2 < 100 || r2 > 2000)
		return -ERANGE;
	if (b->rec[REC_VERSION] == REC_VERSION_VBR_TEMP) {
		s32 t = rec16(b, REC_VBR_TEMP);

		if (t > 8500)
			return -ERANGE;
		vbr += (t < 2500 ? hot : cold) * (25 - t / 100);
		if (vbr < 2000 || vbr > 6500)
			return -ERANGE;
	}
	for (i = 0; i < GN25_APD_LUT_N; i++) {
		s32 t = 5 * i - 65;	/* from 25 degrees */
		s32 v = t * (i < 13 ? cold : hot) + vbr - margin;
		s64 dac = div_s64((s64)v * GN25_APD_DAC_MAX * r2, 1261);

		dac = div_s64(div_s64(dac * 1000, r1 + r2), 100);
		dac = clamp_t(s64, dac, 0, GN25_APD_DAC_MAX);
		put_unaligned_be16((u16)dac << 7, lut + 2 * i);
	}
	return 0;
}

static int gn25_fill(struct bosa_rx *b, u8 bank, u8 first, const u8 *data, u16 len)
{
	u8 back[16];
	u16 i, n;
	int ret = bosa_rx_bank(b, bank);

	for (i = 0; !ret && i < len; i++)
		ret = bosa_rx_write(b, first + i, data ? data[i] : 0);
	for (i = 0; !ret && i < len; i += n) {
		n = min_t(u16, sizeof(back), len - i);
		ret = bosa_rx_read(b, first + i, back, n);
		if (!ret && (data ? memcmp(back, data + i, n) : !!memchr_inv(back, 0, n)))
			ret = -EIO;
	}
	return ret;
}

/* safe mode: the chip's startup key gone, no power target */
static int gn25_safe(struct bosa_rx *b)
{
	const struct gn25_map *m = b->chip->map;
	u8 key;
	int ret = bosa_rx_bank(b, GN25_BANK_CTRL);

	if (!ret)
		ret = bosa_rx_read(b, m->state, &key, 1);
	if (!ret && key & BIT(0))	/* an EEPROM: change nothing it could keep */
		return 0;
	if (!ret)
		ret = bosa_rx_write(b, m->key, 0);
	if (!ret)
		ret = bosa_rx_write(b, m->power_target, 0);
	if (!ret)
		ret = bosa_rx_read(b, m->key, &key, 1);
	if (!ret && key == GN25_KEY)
		ret = -EIO;
	if (!ret)
		b->key_set = false;
	return ret;
}

static int gn25_set(struct bosa_rx *b, u8 reg, u8 val)
{
	u8 back;
	int ret = bosa_rx_write(b, reg, val);

	if (!ret)
		ret = bosa_rx_read(b, reg, &back, 1);
	return ret ?: back == val ? 0 : -EIO;
}

/* this unit's own receive and measurement values over stock's constants */
static int gn25_unit_values(struct bosa_rx *b)
{
	const struct gn25_map *m = b->chip->map;
	u16 temp = rec16(b, REC_TEMP_OFFSET) - 13747;
	int i, ret;

	ret = gn25_set(b, m->los_level, b->rec[REC_LOS_LEVEL] ^ m->los_flip);
	if (!ret)
		ret = gn25_set(b, GN25_TEMP_SLOPE, b->rec[REC_TEMP_SLOPE_HI]);
	if (!ret)
		ret = gn25_set(b, GN25_TEMP_SLOPE + 1, b->rec[REC_TEMP_SLOPE_LO]);
	if (!ret)
		ret = gn25_set(b, GN25_TEMP_OFFSET, temp >> 8);
	if (!ret)
		ret = gn25_set(b, GN25_TEMP_OFFSET + 1, temp & 0xff);
	/* le16 in the record, be16 in the chip */
	for (i = 0; !ret && i < 4; i++)
		ret = gn25_set(b, GN25_TX_SLOPE + i, b->rec[REC_TX_SCALE + (i ^ 1)]);
	for (i = 0; !ret && i < 6; i++)
		ret = gn25_set(b, GN25_RX_QUAD + i, b->rec[REC_RX_SCALE + (i ^ 1)]);
	return ret;
}

static int gn25_setup(struct bosa_rx *b)
{
	const struct gn25_map *m = b->chip->map;
	u8 st = 0, v, lut[2 * GN25_APD_LUT_N];
	unsigned int i, at = 0;
	int ret, tries;

	ret = bosa_rx_bank(b, GN25_BANK_CTRL);
	for (tries = 0; !ret && tries < 50; tries++) {
		ret = bosa_rx_read(b, m->state, &st, 1);
		if (ret || !m->has_ready || st & BIT(1))
			break;
		msleep(20);
	}
	if (ret)
		return ret;
	b->ready = m->has_ready ? !!(st & BIT(1)) : -1;
	b->eeprom = st & BIT(0);
	if (m->has_ready && !b->ready)
		return -ETIMEDOUT;
	/* a chip with its own EEPROM has set itself up, and could keep what we write */
	if (b->eeprom)
		return 0;

	ret = gn25_safe(b);
	if (!ret)
		ret = gn25_fill(b, GN25_BANK_BIAS, BOSA_UPPER, NULL, BOSA_BANK_LEN);
	if (!ret)
		ret = gn25_fill(b, GN25_BANK_MOD, BOSA_UPPER, NULL, BOSA_BANK_LEN);
	if (ret)
		return ret;

	if (b->rec_ok && gn25_apd_lut(b, lut)) {
		b->rec_ok = false;
		b->record = "implausible";
	}
	if (b->rec_ok)
		ret = gn25_fill(b, GN25_BANK_APD, GN25_APD_LUT, lut, sizeof(lut));
	if (!ret)
		ret = bosa_rx_bank(b, GN25_BANK_CTRL);
	for (i = 0; !ret && i < m->n_set; i++) {
		u8 reg = m->set[i].reg;

		/* without this unit's voltages the APD controller stays as it is */
		if (reg >= m->apd_first && reg <= m->apd_last && !b->rec_ok)
			continue;
		v = m->set[i].val;
		if (reg == m->apd_first && b->rec[REC_APD_CTRL])
			v = b->rec[REC_APD_CTRL];
		ret = gn25_set(b, reg, v);
	}
	if (!ret && b->rec_ok) {
		b->apd_set = true;
		ret = gn25_unit_values(b);
	}
	for (i = 0; !ret && i < m->n_other; i++) {
		ret = bosa_rx_read(b, m->other[i].reg, &v, 1);
		if (!ret && v != m->other[i].val)
			at += scnprintf(b->differs + at, sizeof(b->differs) - at, "%s%02x:%02x",
					at ? " " : "", m->other[i].reg, v);
	}
	msleep(25);
	if (!ret && b->want_key) {
		ret = bosa_rx_write(b, m->key, GN25_KEY);
		b->key_set = !ret;
		msleep(50);
	}
	return ret;
}

const struct bosa_rx_chip bosa_rx_gn25l98 = {
	.name = "GN25L98", .vendor = "Semtech", .level = BOSA_LEVEL_RECEIVE,
	.write_ok = gn25_write_ok, .setup = gn25_setup, .safe = gn25_safe, .map = &gn25l98_map,
	.rec_len = 128, .rec_crc_over = 126, .rec_crc_at = 126,
};

const struct bosa_rx_chip bosa_rx_gn28l95 = {
	.name = "GN28L95", .vendor = "Semtech", .level = BOSA_LEVEL_RECEIVE,
	.write_ok = gn25_write_ok, .setup = gn25_setup, .safe = gn25_safe, .map = &gn28l95_map,
	.rec_len = 394, .rec_crc_over = 254, .rec_crc_at = 392,
};

/* 10G chips (XG-PON, XGS-PON): no receiver set-up for a 2.5G router */
static const struct bosa_rx_chip gn28l96 = {
	.name = "GN28L96", .vendor = "Semtech", .level = BOSA_LEVEL_READINGS,
};

static const struct bosa_rx_chip gn28l97 = {
	.name = "GN28L97", .vendor = "Semtech", .level = BOSA_LEVEL_READINGS,
};

static const struct bosa_rx_chip gn28l98 = {
	.name = "GN28L98", .vendor = "Semtech", .level = BOSA_LEVEL_NONE,
};

static const struct bosa_rx_chip gn25l95 = {
	.name = "GN25L95", .vendor = "Semtech", .level = BOSA_LEVEL_NONE,
};

const struct bosa_rx_chip *bosa_rx_semtech_identify(struct bosa_rx *b)
{
	const u8 *n = b->ids.name;

	if (!b->ids.banked)
		return NULL;
	if (n[0] == 'G' && n[5] == '9') {
		switch (n[6]) {
		case '6': return &gn28l96;
		case '7': return &gn28l97;
		case '8': return &gn28l98;
		}
	}
	if (n[0] == 0xa1 && !n[5] && !n[6])
		return &bosa_rx_gn28l95;
	switch (b->ids.gn25 & 0xf0) {
	case 0xa0: return &gn25l95;
	case 0xc0: return &bosa_rx_gn25l98;
	}
	/* stock writes 0xb0 over this register: a restart without a power cut */
	if (b->ids.gn25 == 0xb0 && b->ids.gn25l98_key == GN25_KEY)
		return &bosa_rx_gn25l98;
	return NULL;
}
