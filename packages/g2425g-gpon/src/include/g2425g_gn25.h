/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * The factory record of Nokia units with a Semtech GN25L98 or GN28L95 optics
 * chip, and the APD voltages worked out from it. Shared by the receive-only
 * driver (bosa-rx-semtech.c) and the GN25L98's transmit part, which is not in
 * any image (package g2425g-gpon-onu, gn25l98-onu.c). Sources of the facts:
 * notes/research/optics-chips.md.
 */
#ifndef G2425G_GN25_H
#define G2425G_GN25_H

#include <linux/kernel.h>
#include <linux/math64.h>
#include <linux/unaligned.h>

#define GN25_BANK_CTRL		2
#define GN25_BANK_MOD		4
#define GN25_BANK_BIAS		5
#define GN25_BANK_APD		6
#define GN25_APD_LUT		0xc0
#define GN25_APD_LUT_N		32
#define GN25_APD_DAC_MAX	511
#define GN25_KEY		0x6a

/* fields of the record, the same in both chips' */
#define REC_POWER_TARGET	27	/* the laser's, with its range in the next */
#define REC_POWER_RANGE		28
#define REC_VBR			29	/* le16, 10 mV: APD breakdown voltage */
#define REC_VBR_SLOPE_COLD	31	/* le32, 10 mV per degree */
#define REC_VBR_SLOPE_HOT	35
#define REC_TEMP_OFFSET		39	/* le16 */
#define REC_TX_SCALE		41	/* le16 slope, offset */
#define REC_RX_SCALE		45	/* le16 square, slope, offset */
#define REC_LOS_LEVEL		51
#define REC_VERSION		52
#define REC_LASER_TRIM		53	/* signed, 6 bits in the chip */
#define REC_TEMP_SLOPE_LO	54
#define REC_TEMP_SLOPE_HI	55
#define REC_APD_CTRL		56
#define REC_R1			116	/* le16, the APD divider on the board */
#define REC_R2			118
#define REC_VBR_TEMP		120	/* le16, 0.01 degree */
#define REC_VBR_MARGIN		122	/* le16, 10 mV below breakdown */
#define REC_VERSION_VBR_TEMP	0x11	/* Vbr was measured at REC_VBR_TEMP */
#define REC_TEMP_OFFSET_BASE	13747	/* taken off REC_TEMP_OFFSET for the chip */

static inline u16 g2425g_bosa_crc16(const u8 *d, int n)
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

/*
 * The APD's voltage for 32 temperatures, 5 degrees apart from -40, as stock
 * works it out: the breakdown voltage at that temperature less a margin, over
 * the board's divider, in steps of the 9-bit DAC. A record whose numbers no
 * APD can have gives no table: then the APD is left as the chip has it.
 */
static inline int gn25_apd_lut(const u8 *rec, u8 lut[2 * GN25_APD_LUT_N])
{
	s32 vbr = get_unaligned_le16(rec + REC_VBR);
	s32 cold = (s32)get_unaligned_le32(rec + REC_VBR_SLOPE_COLD);
	s32 hot = (s32)get_unaligned_le32(rec + REC_VBR_SLOPE_HOT);
	s32 r1 = get_unaligned_le16(rec + REC_R1), r2 = get_unaligned_le16(rec + REC_R2);
	s32 margin = get_unaligned_le16(rec + REC_VBR_MARGIN);
	int i;

	if (margin < 1 || margin > 500)
		margin = 300;
	if (cold < 0 || cold > 50 || hot < 0 || hot > 50 || vbr < 2000 || vbr > 6500 ||
	    r1 < 5000 || r1 > 60000 || r2 < 100 || r2 > 2000)
		return -ERANGE;
	if (rec[REC_VERSION] == REC_VERSION_VBR_TEMP) {
		s32 t = get_unaligned_le16(rec + REC_VBR_TEMP);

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

#endif /* G2425G_GN25_H */
