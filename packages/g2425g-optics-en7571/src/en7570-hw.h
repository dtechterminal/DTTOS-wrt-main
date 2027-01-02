/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * EcoNet/Airoha EN7570, the older sister of the EN7571 (en7571-hw.h): what is
 * different on it. Bus, chip ID, ADC inputs, loss-of-signal detector and
 * photodiode bias are at the same places. The unit's calibration has other
 * words, there is no factory temperature trim, the received power has no
 * hardware average, and the laser's power loops are switched in other registers.
 *
 * RECEIVE-ONLY and UNTESTED: no router with this chip has run it.
 *
 * Sources: the mt7570_* functions of the stock phy.ko of the Richerlink
 * RH821GWV-DG, ZTE H660GM-A and GX Group MT41P, and the GPL-2.0 driver
 * drivers/net/bob/airoha/en7570* of github.com/Sirherobrine23/airoha_kernel,
 * commit d38d836bd78345bd42f6c6d05b80987b2db58849 (Matheus Sampaio Queiroga).
 * Details: notes/research/en7570.md, section 11.
 */
#ifndef EN7570_HW_H
#define EN7570_HW_H

#include "en7571-hw.h"

#define EN7570_MAGIC_GPON	0x07050700U	/* the only GPON mark stock takes */

/* --- the laser: held at no current -------------------------------------- */
#define EN7570_REG_IBIAS	0x138	/* two bytes: bias current in open loop */
#define EN7570_REG_IBIAS_MODE	0x13c	/* [1:0] */
#define EN7570_REG_IMOD		0x148	/* the same for the modulation */
#define EN7570_REG_IMOD_MODE	0x14c
#define EN7570_MODE_MASK	0x03
#define EN7570_MODE_OPEN	0x02	/* the current set above; bit 0: a loop sets it */

struct en7570_off_step {
	u16 reg;
	u8 mask, val;
};

/*
 * The only writes to the transmitter, each with its one value: both currents to
 * 0, then the loops out, so that nothing but that 0 sets them.
 */
static const struct en7570_off_step en7570_off_steps[] = {
	{ EN7570_REG_IBIAS,	 0xff, 0 },
	{ EN7570_REG_IBIAS + 1,	 0xff, 0 },
	{ EN7570_REG_IMOD,	 0xff, 0 },
	{ EN7570_REG_IMOD + 1,	 0xff, 0 },
	{ EN7570_REG_IBIAS_MODE, EN7570_MODE_MASK, EN7570_MODE_OPEN },
	{ EN7570_REG_IMOD_MODE,	 EN7570_MODE_MASK, EN7570_MODE_OPEN },
};

static inline bool en7570_off_write_ok(u16 reg, u8 mask, u8 val)
{
	unsigned int i;

	for (i = 0; i < ARRAY_SIZE(en7570_off_steps); i++)
		if (en7570_off_steps[i].reg == reg)
			return en7570_off_steps[i].mask == mask && en7570_off_steps[i].val == val;
	return false;
}

/* --- the unit's calibration ---------------------------------------------- */
#define EN7570_CAL_SD		0x20	/* signal threshold, 7 bits */
#define EN7570_CAL_LOS		0x24	/* loss-of-signal threshold, 7 bits */
#define EN7570_CAL_APD_STEP	0x30	/* without four points: V x1000 a code */
#define EN7570_CAL_APD_ZERO	0x34	/* and V x100 at code 0 */
#define EN7570_CAL_TEMP_LINE	0x80	/* [31:16] degC x10 a volt, [15:0] degC x10 at 0 V */
#define EN7570_CAL_TEMP		0x84	/* [15:0] chip minus BOSA, degC */

static inline bool en7570_cal_ok(const u32 *cal)
{
	return en7571_cal(cal, EN7571_CAL_MAGIC) == EN7570_MAGIC_GPON;
}

/* Stock takes the defaults for both as soon as one is not set. */
static inline void en7570_los_thresholds(const u32 *cal, u8 *los, u8 *sd)
{
	u32 s = en7571_cal(cal, EN7570_CAL_SD), l = en7571_cal(cal, EN7570_CAL_LOS);
	bool unset = s == EN7571_CAL_UNSET || l == EN7571_CAL_UNSET;

	*los = unset ? 0x20 : l & 0x7f;
	*sd = unset ? 0x30 : s & 0x7f;
}

/* --- temperature ---------------------------------------------------------- */
#define EN7570_TEMP_SAMPLES	8

/* 495.8 - 327.5 * V, or the unit's own line (stock mt7570_temperature_get()) */
static inline s32 en7570_chip_mc(const u32 *cal, s32 sensor_uv)
{
	u32 w = en7571_cal(cal, EN7570_CAL_TEMP_LINE);
	u32 slope = w >> 16, zero = w & 0xffff;

	if (slope == 0xffff)
		slope = 3275;
	if (zero == 0xffff)
		zero = 4958;
	return (s32)zero * 100 - (s32)div_s64((s64)sensor_uv * slope, 10000);
}

static inline s32 en7570_bosa_mc(const u32 *cal, s32 chip_mc)
{
	u32 off = en7571_cal(cal, EN7570_CAL_TEMP) & 0xffff;

	return chip_mc - (off == 0xffff ? 5000 : (s32)off * 1000);
}

/* --- received power -------------------------------------------------------- */
#define EN7570_RSSI_SAMPLES	4	/* at each gain */

/*
 * The EN7571's three points, or with the low digit of the fit word 1 the
 * parabola through them (stock mt7570_RxPower_get_8472()).
 */
static inline bool en7570_rx_power_nw(const u32 *cal, u32 rssi, u32 *nw)
{
	s64 r[3], p[3], sum = 0;
	int i;

	if (!en7571_rx_lines_nw(cal, rssi, nw))
		return false;
	if ((en7571_cal(cal, EN7571_CAL_RX_FIT) & 0xf) != 1)
		return true;
	for (i = 0; i < 3; i++) {
		u32 w = en7571_cal(cal, EN7571_CAL_RX_P1 + 4 * i);

		r[i] = w & 0xffff;
		p[i] = w >> 16;
	}
	for (i = 0; i < 3; i++) {
		s64 a = r[(i + 1) % 3], b = r[(i + 2) % 3];

		/* uW x100 -> nW is x10 */
		sum += div64_s64(p[i] * 10 * (rssi - a) * (rssi - b), (r[i] - a) * (r[i] - b));
	}
	if (sum < 0)
		sum = 0;
	if (sum > 6553500)	/* the top of an SFF-8472 reading, as stock */
		sum = 6553500;
	*nw = (u32)sum;
	return true;
}

/* --- photodiode bias (APD) -------------------------------------------------- */
/*
 * The DAC code for a BOSA temperature (stock mt7570_APD_control()). With four
 * points in the calibration it is the EN7571's. Without them it is one line: 30 V
 * at code 0 and 0.09375 V a code, or the unit's two numbers. Stock sends any code;
 * this stops at 0xc0, as with the four points.
 */
static inline int en7570_apd_code(const u32 *cal, s32 bosa_mc, s32 *mv)
{
	u32 step = en7571_cal(cal, EN7570_CAL_APD_STEP);
	u32 zero = en7571_cal(cal, EN7570_CAL_APD_ZERO);
	s64 code;

	if ((s32)step >= 0x10000 && (s32)zero >= 0x10000)
		return en7571_apd_code(cal, bosa_mc, mv);
	if (!en7571_apd_mv(cal, bosa_mc, mv))
		return -EINVAL;
	if (step != EN7571_CAL_UNSET && (!step || step > 1000))
		return -EINVAL;
	if (zero != EN7571_CAL_UNSET && zero > 6000)
		return -EINVAL;
	/* uV */
	step = step == EN7571_CAL_UNSET ? 93750 : step * 1000;
	zero = zero == EN7571_CAL_UNSET ? 30000000 : zero * 10000;
	code = (s64)*mv * 1000 - zero;
	if (code < 0)
		return -ERANGE;
	code = div_s64(code, step);
	return code < 0xc0 ? (int)code : -ERANGE;
}

#endif /* EN7570_HW_H */
