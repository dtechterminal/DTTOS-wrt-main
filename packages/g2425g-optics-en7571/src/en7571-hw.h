/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * EcoNet/Airoha EN7571 laser driver and receiver chip: what the
 * RECEIVE-ONLY driver knows about it. Identification, the registers it
 * reads, the closed list of register bits it may write, and the maths.
 *
 * No kernel calls in here: the host test (../tests/test_en7571.c) compiles
 * this same file. The transmitter's registers are named only where the
 * driver reads them; what could switch it on lives in en7571-tx.c, which the
 * normal build does not compile.
 *
 * The chip has a flat file of 32-bit little-endian registers at 16-bit byte
 * addresses. Every address here is that of one byte.
 *
 * The EN7570 has most of these registers too; what differs is in en7570-hw.h.
 *
 * Sources: the stock phy.ko of the Richerlink RH821GWV-DG (functions en7571_*),
 * and the GPL-2.0 driver drivers/net/optical/airoha/en7571* of
 * github.com/Sirherobrine23/airoha_kernel, commit
 * 83fc64e197ba81758c38054245335d4d81ea7816 (Matheus Sampaio Queiroga).
 * Details: notes/research/en7570.md.
 */
#ifndef EN7571_HW_H
#define EN7571_HW_H

#define EN7571_I2C_ADDR		0x70	/* the only address the chips use */

/* --- identification --------------------------------------------------- */
#define EN7571_REG_ID		0x170	/* 3 on the EN7570 and the EN7571 */
#define EN7571_ID		0x03
#define EN7571_REG_REV		0x15c	/* EN7571: 3 or more. EN7570: less */
#define EN7571_REV_MIN		0x03

enum en7571_chip {
	EN757X_UNKNOWN,
	EN757X_EN7570,
	EN757X_EN7571,
};

/* The decision of stock pon_phy_init() (phy.ko). */
static inline enum en7571_chip en7571_identify(u8 id, u8 rev)
{
	if (id != EN7571_ID)
		return EN757X_UNKNOWN;
	return rev >= EN7571_REV_MIN ? EN757X_EN7571 : EN757X_EN7570;
}

/* --- registers that are only read ------------------------------------- */
#define EN7571_REG_SAFE		0x101	/* bit 7: transmitter fault latch */
#define EN7571_SAFE_TX_FAULT	0x80
#define EN7571_REG_LOS		0x133	/* bit 0: no light received */
#define EN7571_LOS		0x01
#define EN7571_REG_IBIAS_NOW	0x13e	/* 12 bits: laser bias DAC now */
#define EN7571_REG_IMOD_NOW	0x14e	/* 12 bits: laser modulation DAC now */
#define EN7571_REG_ADC_SAMPLE	0x154	/* 16 bits */
#define EN7571_REG_TX_STAT	0x169	/* bit 2: rogue ONU, bit 3: light sent */
#define EN7571_TX_ROGUE		0x04
#define EN7571_TX_ROGUE		0x04	/* the chip saw light outside its bursts, latched */
#define EN7571_TX_SD		0x08
#define EN7571_REG_LOOP		0x229	/* bit 0: laser power loop runs */
#define EN7571_LOOP_RUN		0x01
#define EN7571_REG_RSSI_SUM	0x200	/* 20-bit sum, valid = 0x202 bit 7 */
#define EN7571_RSSI_VALID	0x80	/* in byte 2 */

/* --- registers the receive side writes -------------------------------- */
#define EN7571_REG_LA_VCC	0x014	/* bit 4: supply on the ADC */
#define EN7571_REG_RSSI_MODE	0x015	/* bit 4: calibrate, bit 6: Vref */
#define EN7571_REG_RSSI_GAIN	0x016	/* [2:0] */
#define EN7571_REG_ADC_MUX	0x024	/* [4:1] */
#define EN7571_REG_ADC_BG	0x025	/* 0x4c: the 0.875 V reference */
#define EN7571_REG_LOS_ADC1	0x026	/* bit 6 */
#define EN7571_REG_LOS_ADC2	0x027	/* bit 2 */
#define EN7571_REG_APD_DAC	0x030
#define EN7571_REG_APD_EN	0x031	/* bit 0 */
#define EN7571_REG_APD_SOFT	0x032	/* bit 5: soft start */
#define EN7571_REG_EFUSE	0x044	/* read: temperature trim */
#define EN7571_REG_EFUSE_TRIG	0x046	/* bit 0 */
#define EN7571_REG_LOS_CAL	0x11c	/* bit 0 */
#define EN7571_REG_LOS_STABLE	0x11d	/* [4:0] */
#define EN7571_REG_SD_THR	0x11e	/* [6:0] */
#define EN7571_REG_LOS_THR	0x11f	/* [6:0] */
#define EN7571_REG_LOS_COUNT	0x120	/* [6:0] */
#define EN7571_REG_LOS_CONF	0x121	/* [4:0] */
#define EN7571_REG_ADC_LATCH	0x159	/* bit 4 */
#define EN7571_REG_RSSI_CTRL	0x203	/* [6:4] samples, bit 7 start */

#define EN7571_MUX_MASK		0x1e
#define EN7571_MUX_VCC		0x00
#define EN7571_MUX_RSSI		0x02
#define EN7571_MUX_BG1V76	0x06
#define EN7571_MUX_TEMP		0x08
#define EN7571_BG0V875		0x4c
#define EN7571_RSSI_1024	0x70
#define EN7571_RSSI_START	0x80
#define EN7571_RSSI_GAIN_MAX	5

/* What a write belongs to. The driver opens a group when it needs it. */
#define EN7571_GRP_ADC		0x01	/* ADC multiplexer and triggers */
#define EN7571_GRP_LOS		0x02	/* loss-of-signal detector */
#define EN7571_GRP_APD		0x04	/* bias of the receiving photodiode */

struct en7571_field {
	u16 reg;
	u8 mask;
	u8 group;
};

/*
 * Everything the receive-only driver may write, bit by bit. Whatever is not
 * in here does not reach the bus. Left out on purpose, because it belongs to
 * the transmitter or resets it into an unknown state: 0x000..0x013 (monitor
 * diode path, burst timing), 0x038, 0x100 (safety latch), 0x134..0x153
 * (bias and modulation DACs), 0x15d (reset, burst control), 0x168..0x16f,
 * 0x204..0x2ff (power loops and their set points) and 0x300 (reset).
 */
static const struct en7571_field en7571_rx_fields[] = {
	{ EN7571_REG_LA_VCC,	 0x10, EN7571_GRP_ADC },
	{ EN7571_REG_RSSI_MODE,	 0x50, EN7571_GRP_ADC },
	{ EN7571_REG_RSSI_GAIN,	 0x07, EN7571_GRP_ADC },
	{ EN7571_REG_ADC_MUX,	 EN7571_MUX_MASK, EN7571_GRP_ADC },
	{ EN7571_REG_ADC_BG,	 EN7571_BG0V875, EN7571_GRP_ADC },
	{ EN7571_REG_EFUSE_TRIG, 0x01, EN7571_GRP_ADC },
	{ EN7571_REG_ADC_LATCH,	 0x10, EN7571_GRP_ADC },
	{ EN7571_REG_RSSI_CTRL,	 0xf0, EN7571_GRP_ADC },
	{ EN7571_REG_LOS_ADC1,	 0x40, EN7571_GRP_LOS },
	{ EN7571_REG_LOS_ADC2,	 0x04, EN7571_GRP_LOS },
	{ EN7571_REG_LOS_CAL,	 0x01, EN7571_GRP_LOS },
	{ EN7571_REG_LOS_STABLE, 0x1f, EN7571_GRP_LOS },
	{ EN7571_REG_SD_THR,	 0x7f, EN7571_GRP_LOS },
	{ EN7571_REG_LOS_THR,	 0x7f, EN7571_GRP_LOS },
	{ EN7571_REG_LOS_COUNT,	 0x7f, EN7571_GRP_LOS },
	{ EN7571_REG_LOS_CONF,	 0x1f, EN7571_GRP_LOS },
	{ EN7571_REG_APD_DAC,	 0xff, EN7571_GRP_APD },
	{ EN7571_REG_APD_EN,	 0x01, EN7571_GRP_APD },
	{ EN7571_REG_APD_SOFT,	 0x20, EN7571_GRP_APD },
};

/* May the bits @mask of byte @reg change while the groups @open are open? */
static inline bool en7571_rx_write_ok(u16 reg, u8 mask, u8 open)
{
	unsigned int i;

	for (i = 0; i < ARRAY_SIZE(en7571_rx_fields); i++)
		if (en7571_rx_fields[i].reg == reg)
			return (en7571_rx_fields[i].group & open) &&
			       mask && !(mask & ~en7571_rx_fields[i].mask);
	return false;
}

/* --- the unit's calibration (stock /tmp/7570_bob.conf) ---------------- */
#define EN7571_CAL_BYTES	0xe1	/* what stock copies from flash */
#define EN7571_CAL_WORDS	0x40	/* 32-bit little-endian, rest is 0 */
#define EN7571_CAL_UNSET	0xffffffffU

#define EN7571_CAL_IAV_IMOD	0x00	/* the transmitter's words, only for */
#define EN7571_CAL_PAV_P1	0x04	/* en7571-tx.c */
#define EN7571_CAL_T0C_T1C	0x0c
#define EN7571_CAL_LOOP		0x90
#define EN7571_CAL_APD_UP	0x10	/* V/degC x100 above 25 degC */
#define EN7571_CAL_APD_DOWN	0x14	/* the same below */
#define EN7571_CAL_APD_25C	0x18	/* V x100 */
#define EN7571_CAL_LOS		0x20	/* [6:0] LOS, [22:16] SD threshold */
#define EN7571_CAL_TEMP		0x24	/* [15:0] chip minus BOSA, degC */
#define EN7571_CAL_APD_V1	0x30	/* V x10 at DAC 0x00 and 0x40 */
#define EN7571_CAL_APD_V2	0x34	/* V x10 at DAC 0x80 and 0xc0 */
#define EN7571_CAL_TX_POINT	0x40	/* [31:16] mW x100, [15:0] monitor diode */
#define EN7571_CAL_RX_P1	0x50	/* [31:16] uW x100, [15:0] RSSI */
#define EN7571_CAL_RX_P2	0x54
#define EN7571_CAL_RX_P3	0x58
#define EN7571_CAL_RX_FIT	0x5c	/* [3:0] = 1: a curve, not handled */
#define EN7571_CAL_MAGIC	0x94

#define EN7571_MAGIC_GPON	0x07050701U
#define EN7571_MAGIC_XPON	0xa7050701U

static inline u32 en7571_cal(const u32 *cal, unsigned int off)
{
	return cal[off / 4];
}

static inline void en7571_cal_parse(u32 *cal, const u8 *raw, size_t len)
{
	size_t i;

	for (i = 0; i < EN7571_CAL_WORDS; i++)
		cal[i] = 0;
	for (i = 0; i < len && i < EN7571_CAL_WORDS * 4; i++)
		cal[i / 4] |= (u32)raw[i] << (8 * (i % 4));
}

/* The marks stock en7571_init() takes for GPON on an EN7571. */
static inline bool en7571_cal_ok(const u32 *cal)
{
	u32 magic = en7571_cal(cal, EN7571_CAL_MAGIC);

	return magic == EN7571_MAGIC_GPON || magic == EN7571_MAGIC_XPON;
}

/* --- ADC, temperature and supply --------------------------------------- */
struct en7571_adc {
	s32 slope_nv;		/* per code */
	s32 offset_uv;		/* at code 0 */
};

/*
 * Two on-chip references, 1.76 V and 0.875 V, give the line (stock
 * en7571_ADC_calibration(), which takes any step). An RH821GWV-DG gave 0x28e and
 * 0x144: 2.68 mV a code. The line has to pass near zero, or the samples were
 * rubbish.
 */
#define EN7571_ADC_SLOPE_MIN	2000000
#define EN7571_ADC_SLOPE_MAX	7500000
#define EN7571_ADC_OFFSET_MAX	100000	/* uV */

static inline bool en7571_adc_line(struct en7571_adc *adc, u32 bg1v76, u32 bg0v875)
{
	s32 slope, offset;

	if (bg1v76 <= bg0v875 || bg1v76 > 0xffff)
		return false;
	slope = 885000000 / (s32)(bg1v76 - bg0v875);
	if (slope < EN7571_ADC_SLOPE_MIN || slope > EN7571_ADC_SLOPE_MAX)
		return false;
	offset = 1760000 - (s32)div_s64((s64)slope * bg1v76, 1000);
	if (offset < -EN7571_ADC_OFFSET_MAX || offset > EN7571_ADC_OFFSET_MAX)
		return false;
	adc->slope_nv = slope;
	adc->offset_uv = offset;
	return true;
}

static inline s32 en7571_adc_uv(const struct en7571_adc *adc, u32 code)
{
	return (s32)div_s64((s64)adc->slope_nv * code, 1000) + adc->offset_uv;
}

static inline s32 en7571_efuse_mc(u8 v)
{
	return (v < 0x7f ? v : (s32)v - 0x100) * 300;
}

/* 495.8 - 327.5 * V - trim - 3.44 degC (stock en7571_temperature_get()) */
static inline s32 en7571_chip_mc(s32 sensor_uv, s32 efuse_mc)
{
	return 495800 - (s32)div_s64((s64)sensor_uv * 3275, 10000) - efuse_mc - 3440;
}

static inline s32 en7571_bosa_mc(const u32 *cal, s32 chip_mc)
{
	u32 off = en7571_cal(cal, EN7571_CAL_TEMP) & 0xffff;

	return chip_mc - (off == 0xffff ? 5000 : (s32)off * 1000);
}

/* Outside of this the sensor, not the room, is wrong. */
static inline bool en7571_temp_sane(s32 mc)
{
	return mc > -40000 && mc < 110000;
}

static inline u32 en7571_supply_uv(s32 adc_uv)
{
	return adc_uv > 0 ? 2 * (u32)adc_uv : 0;
}

/* 0.02442 mA per code */
static inline u32 en7571_bias_ua(u32 code)
{
	return code * 2442 / 100;
}

/* --- received power ---------------------------------------------------- */
/* Gain factor of 0x016 [2:0]. */
static inline u32 en7571_rssi_factor(unsigned int gain)
{
	static const u16 f[EN7571_RSSI_GAIN_MAX + 1] = { 1, 4, 16, 64, 128, 256 };

	return gain <= EN7571_RSSI_GAIN_MAX ? f[gain] : 0;
}

/* The sweep stops at the first gain whose sample is this far below Vref. */
static inline bool en7571_rssi_enough(u32 vref, u32 avg)
{
	return avg + 0x32 < vref;
}

static inline u32 en7571_rssi(u32 vref, u32 avg, unsigned int gain)
{
	return avg < vref ? (vref - avg) * en7571_rssi_factor(gain) : 0;
}

/*
 * Three factory points, straight lines between them, through zero below the
 * lowest (stock en7571_RxPower_get_8472()). False: the points are not usable.
 */
static inline bool en7571_rx_lines_nw(const u32 *cal, u32 rssi, u32 *nw)
{
	u32 w1 = en7571_cal(cal, EN7571_CAL_RX_P1);
	u32 w2 = en7571_cal(cal, EN7571_CAL_RX_P2);
	u32 w3 = en7571_cal(cal, EN7571_CAL_RX_P3);
	s64 r1 = w1 & 0xffff, p1 = w1 >> 16, r2 = w2 & 0xffff, p2 = w2 >> 16;
	s64 r3 = w3 & 0xffff, p3 = w3 >> 16, p;

	if (w1 == EN7571_CAL_UNSET || w2 == EN7571_CAL_UNSET || w3 == EN7571_CAL_UNSET ||
	    !r3 || r2 <= r3 || r1 <= r2 || p2 < p3 || p1 < p2)
		return false;

	/* uW x100 -> nW is x10 */
	if (rssi <= r3)
		p = div_s64(p3 * 10 * rssi, (s32)r3);
	else if (rssi < r2)
		p = p3 * 10 + div_s64((p2 - p3) * 10 * (rssi - r3), (s32)(r2 - r3));
	else
		p = p2 * 10 + div_s64((p1 - p2) * 10 * (rssi - r2), (s32)(r1 - r2));
	*nw = (u32)p;
	return true;
}

static inline bool en7571_rx_power_nw(const u32 *cal, u32 rssi, u32 *nw)
{
	return (en7571_cal(cal, EN7571_CAL_RX_FIT) & 0xf) != 1 &&
	       en7571_rx_lines_nw(cal, rssi, nw);
}

/* --- photodiode bias (APD) --------------------------------------------- */
/* The voltage for a BOSA temperature. False: the numbers make no sense. */
static inline bool en7571_apd_mv(const u32 *cal, s32 bosa_mc, s32 *mv)
{
	u32 up = en7571_cal(cal, EN7571_CAL_APD_UP);
	u32 down = en7571_cal(cal, EN7571_CAL_APD_DOWN);
	u32 v25 = en7571_cal(cal, EN7571_CAL_APD_25C);

	if (!en7571_temp_sane(bosa_mc))
		return false;
	if (up == EN7571_CAL_UNSET)
		up = 10;
	if (down == EN7571_CAL_UNSET)
		down = 7;
	if (v25 == EN7571_CAL_UNSET)
		v25 = 3500;
	if (up > 100 || down > 100 || v25 > 6000)
		return false;
	*mv = v25 * 10 + (bosa_mc - 25000) / 100 * (s32)(bosa_mc > 25000 ? up : down);
	return true;
}

/*
 * That voltage and its DAC code (stock
 * en7571_APD_control()). Negative: do not switch the bias on. Stock has no
 * upper limit; this stops at the DAC's 0xc0 point (45.6 V by default).
 */
static inline int en7571_apd_code(const u32 *cal, s32 bosa_mc, s32 *mv)
{
	u32 w1 = en7571_cal(cal, EN7571_CAL_APD_V1);
	u32 w2 = en7571_cal(cal, EN7571_CAL_APD_V2);
	s32 pt[4] = { 30000, 36000, 42000, 45600 }, v;
	int i;

	if (!en7571_apd_mv(cal, bosa_mc, &v))
		return -EINVAL;
	*mv = v;
	if ((w1 | w2) != EN7571_CAL_UNSET) {
		pt[0] = (w1 >> 16) * 100;
		pt[1] = (w1 & 0xffff) * 100;
		pt[2] = (w2 >> 16) * 100;
		pt[3] = (w2 & 0xffff) * 100;
	}
	if (v < pt[0] || v >= pt[3])
		return -ERANGE;
	for (i = 0; i < 3; i++) {
		if (pt[i + 1] <= pt[i])
			return -EINVAL;
		if (v < pt[i + 1])
			return i * 0x40 + (v - pt[i]) * 64 / (pt[i + 1] - pt[i]);
	}
	return -ERANGE;
}

/* Thresholds of the loss-of-signal detector; factory defaults 0x20, 0x30. */
static inline void en7571_los_thresholds(const u32 *cal, u8 *los, u8 *sd)
{
	u32 w = en7571_cal(cal, EN7571_CAL_LOS);

	*los = w == EN7571_CAL_UNSET ? 0x20 : w & 0x7f;
	*sd = w == EN7571_CAL_UNSET ? 0x30 : (w >> 16) & 0x7f;
}

#endif /* EN7571_HW_H */
