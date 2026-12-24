/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * EN7571 transmitter. Never part of the normal build: see en7571-tx.c.
 * The caller holds the driver's lock for every call.
 */
#ifndef EN7571_TX_H
#define EN7571_TX_H

#ifndef EN7571_ALLOW_LASER_TRANSMIT
#error "the EN7571 transmitter code is only for EN7571_ALLOW_LASER_TRANSMIT=y"
#endif

struct en7571_tx;
struct i2c_client;

struct en7571_tx_info {
	bool programmed, on;
	u16 ibias, imod, power_target;
	u32 iav_percent;		/* of the unit's calibrated current */
};

struct en7571_tx *en7571_tx_probe(struct i2c_client *client);
int en7571_tx_reset(struct en7571_tx *tx);
int en7571_tx_program(struct en7571_tx *tx, const u32 *cal);
int en7571_tx_go(struct en7571_tx *tx);
int en7571_tx_clear_latches(struct en7571_tx *tx);
int en7571_tx_off(struct en7571_tx *tx);
int en7571_tx_track(struct en7571_tx *tx);
int en7571_tx_power(struct en7571_tx *tx, const u32 *cal, u32 *uw);
bool en7571_tx_is_on(const struct en7571_tx *tx);
bool en7571_tx_programmed(const struct en7571_tx *tx);
bool en7571_tx_held_off(struct en7571_tx *tx);
void en7571_tx_show(const struct en7571_tx *tx, struct en7571_tx_info *i);

#endif /* EN7571_TX_H */
