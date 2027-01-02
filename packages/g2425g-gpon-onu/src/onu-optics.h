/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * What gpon-onu.ko needs from the optics chip, whichever it is. The chip's
 * driver (ux3320-onu.ko, en7571-laser.ko) exports one of the ops tables
 * below; gpon-onu.ko takes the one that fits the device tree with
 * symbol_get(), so neither chip's module is needed on the other's board.
 *
 * The board's transmit-disable pin belongs to gpon-onu.ko, not to the chip.
 */
#ifndef G2425G_ONU_OPTICS_H
#define G2425G_ONU_OPTICS_H

#include <linux/types.h>

struct device;
struct device_node;

struct onu_optics_ddm {
	u16 status;		/* the chip's own status bits, for the log */
	bool data_not_ready, rx_los, tx_fault, soft_tx_disable, tx_disable_pin;
	int temperature_mc;
	u32 voltage_uv;
	u32 bias_ua;
	u16 tx_power_raw;	/* 0.1 uW units */
	u32 tx_power_uw;
	u32 rx_power_nw;
};

struct onu_optics_ops {
	/* the chip behind @np, if bound to this driver (else ERR_PTR) */
	void *(*get)(struct device_node *np, struct device **devp);
	void (*put)(void *chip);
	/* the chip-side gate; "false" is called with the pin still at "off" */
	int (*soft_tx_disable)(void *chip, bool disable);
	int (*read_ddm)(void *chip, struct onu_optics_ddm *d);
	/* 0 if a calibrated transmitter setup is loaded */
	int (*tx_ready)(void *chip);
	/* optional: the pin was just released */
	int (*released)(void *chip);
	/* optional, once a second while the laser is released */
	void (*track)(void *chip, bool operation);
};

extern const struct onu_optics_ops g2425g_ux3320_optics;	/* ux3320-onu.ko */
extern const struct onu_optics_ops g2425g_en7571_optics;	/* en7571-laser.ko */
extern const struct onu_optics_ops g2425g_gn25l98_optics;	/* gn25l98-onu.ko, in no image */

#endif /* G2425G_ONU_OPTICS_H */
