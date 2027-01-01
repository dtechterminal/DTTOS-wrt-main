/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Nokia G-2425G GPON ONU: activation controller and laser safety gates.
 *
 * Sits between the G.984.3 engine (onu-ploam.c) and the hardware
 * (gpon-onu.c, or the fake in ../test). It owns the decision to turn the
 * laser on, and every path that turns it off. Hardware-free, so the host
 * unit tests drive exactly the code that runs in the kernel.
 *
 * Laser on only when ALL hold (checked at the O2 -> O3 transition, the only
 * place it is switched on):
 *   - armed by a person (sysfs "arm" or the "arm" module parameter), and
 *     the arm is not older than tx_max_ms of laser time (watchdog; 0 = no
 *     limit);
 *   - downstream synchronised, and a sane Upstream_Overhead received since
 *     the last sync gain;
 *   - ONU identity loaded;
 *   - the optics report a calibrated transmitter (fresh read-only check);
 *   - not halted (halt is sticky until the module is reloaded; the fibre
 *     service's stop and restart do that) and the OLT
 *     has not disabled this ONU (O7, also sticky);
 *   - with require_dark_test, a dark test passed since load (fibre
 *     unplugged, onu_ctl_dark_test());
 *   - the dark check passes at this O2 -> O3: with the laser released but
 *     no upstream grant possible (MAC still O2, MPI TX stopped), the optics
 *     must see no light and no burst counter may move. This catches an
 *     inverted or stuck burst enable.
 *
 * Standby (standby_ms): some OLTs deactivate an ONU they
 * have just identified and provision it only if it is back within about two
 * seconds, as stock is, which leaves the laser path released all the time.
 * With standby_early_ms (the Nokia) only a Deactivate that soon after O5
 * counts as one of those; any later one ends in laser off and disarm.
 * So a Deactivate_ONU-ID from O5 may keep the path released in O2 for that
 * long: upstream sending stops at once (MAC O2, MPI TX stopped, PHY
 * formatter off), and the next Upstream_Overhead goes straight to O3. The
 * path passed the dark check when it was released; in standby any burst,
 * light or fault halts, and it ends in the normal laser off and disarm
 * after standby_ms, or at the fourth Deactivate without a minute in O5.
 *
 * Laser off at once (and disarm) on: loss of downstream sync, O2/O1 entry,
 * TO1 expiry, Deactivate_ONU-ID, watchdog expiry, disarm, module unload.
 * Laser off and HALT (sticky) on: O7, rogue indications (upstream counters
 * moving while the laser is off, or upstream-sent status then on
 * burst_polls polls in a row, more PHY bursts
 * than MAC bursts since the laser went on (by more than burst_slack, for
 * burst_polls polls in a row), more bursts than downstream frames,
 * MAC activation state not the one written), optics TX fault or TX power
 * out of range, GPIO21/optics not in the commanded state, an EqD outside
 * the G.984 range, or any hardware error on a laser path.
 */
#ifndef G2425G_ONU_CTL_H
#define G2425G_ONU_CTL_H

#include "onu-ploam.h"

/* GPON MAC G_INT_STATUS bits (airoha_xpon.h names) used by the checks */
#define ONU_INT_PLOAMU_SEND		(1u << 1)
#define ONU_INT_SN_REQ_RECV		(1u << 2)
#define ONU_INT_SN_ONU_SEND_O3		(1u << 3)
#define ONU_INT_RANGING_REQ_RECV	(1u << 4)
#define ONU_INT_SN_ONU_SEND_O4		(1u << 5)
#define ONU_INT_BST_SGL_DIFF		(1u << 18)
#define ONU_INT_TX_LATE_START		(1u << 19)
#define ONU_INT_UPSTREAM_SENT		(ONU_INT_PLOAMU_SEND | ONU_INT_SN_ONU_SEND_O3 | \
					 ONU_INT_SN_ONU_SEND_O4)
/*
 * Bits 18 ("burst and single grant buffer mismatch") and 19 ("Tx local time
 * late"): stock gpon_isr() only prints them (with its debug log on) and
 * never turns the laser off on them. They describe the MAC's own grant
 * timing, not light, and halting on them left a box on #89 needing a
 * module reload after every attempt. They are counted and logged once
 * per laser-on; the burst counter checks are the rogue guard.
 */

/*
 * Which extended (type 3) preamble the PHY sends in O3 (Serial_Number_ONU
 * bursts). Extended_Burst_Length gives two lengths: one for the
 * serial-number and ranging states, one for operation. PHY 0x408[18:17]
 * picks one: 2 (ranging) the O3/O4 length, 3 (operation) the O5 length.
 * Stock gpon_act_change_gpon_state() selects 2 on O3 and O4 entry, as
 * G.984.3 asks. Until r11 this driver sent the O5 length in O3: 55 bytes
 * on the OLTs that register (enough there), 18 bytes on the OLT type of
 * issues #75 and #77, which asks for 41 before ranging and never answers.
 */
enum onu_o3_preamble {
	/*
	 * Start with the O5 length (unchanged on the OLTs that register;
	 * the O3/O4 length for the OLT type that does not answer it, known
	 * by its delimiter), and swap after an O3 window that ends at TO1 with serial number
	 * responses sent but no ONU-ID. The choice that last got an ONU-ID
	 * stays (it is never swapped away from by a success).
	 */
	ONU_O3_PRE_AUTO = 0,
	ONU_O3_PRE_RANGED,	/* always the O5 length (driver before r11) */
	ONU_O3_PRE_PRERANGED,	/* always the O3/O4 length (stock, G.984.3) */
};

enum onu_identity_source {
	ONU_ID_SRC_NONE = 0,
	ONU_ID_SRC_RI,
	ONU_ID_SRC_UCI,
	ONU_ID_SRC_MIXED,	/* serial from one, password from the other */
};

struct onu_params {
	u32 tx_max_ms;		/* laser-on watchdog per arm, 0: none */
	u32 to1_ms;		/* G.984.3 TO1, O3/O4 timeout (10 s) */
	u32 max_to1;		/* TO1 expiries per arm before disarming */
	u32 settle_ms;		/* after laser off: counters settle, then frozen */
	u32 eqd_max;		/* largest acceptable EqD, bits */
	u32 dark_tx_uw;		/* dark check / laser-off TX power limit */
	u32 tx_power_max_uw;	/* laser-on TX power limit */
	u32 burst_slack;	/* PHY bursts over MAC bursts since laser on, allowed */
	u32 burst_polls;	/* polls in a row a burst sign must last before a
				 * halt: burst excess over burst_slack, or
				 * upstream-sent status with the laser off */
	u32 dark_test_ms;	/* dark test (fibre unplugged) duration */
	u32 dark_live_ms;	/* dark check at every O2 -> O3 on the PON */
	bool require_dark_test;	/* arm only after a passed dark test */
	enum onu_o3_preamble o3_preamble;
	bool o3_auto_preranged;	/* ONU_O3_PRE_AUTO starts with the O3/O4 length */
	u32 standby_ms;		/* fast return after a Deactivate in O5, 0: none */
	u32 standby_early_ms;	/* only for one this soon after O5, 0: for any */
};

/* One poll's worth of hardware state, filled by the glue. */
struct onu_readings {
	u64 now_ms;
	bool synced;		/* PHY ready and no LOS */

	bool mac_valid;		/* the fields below were read this tick */
	u8 act;			/* MAC activation register, 1..7 */
	u32 int_status;		/* G_INT_STATUS snapshot (W1C, cleared after) */
	bool mpi_tx_stopped;
	u32 mac_tx_bursts, mac_tx_gem, phy_tx_bursts, phy_tx_frames;
	u64 ds_frames;		/* PHY downstream frame counter */

	bool gpio_valid;
	bool txdis_high;	/* GPIO21 output, driven high (laser off) */

	bool optics_valid;	/* slow: once a second */
	bool soft_tx_disable;
	bool tx_fault;
	u32 tx_power_uw;
	u32 bias_ua;
};

struct onu_dark_result {
	u32 tx_power_uw_max;
	u32 bias_ua_max;
	u32 bursts;		/* PHY + MAC burst counter movement */
	u32 samples;
	/* the burst counters at the last sample (they did not move) */
	u32 mac_tx_bursts, phy_tx_bursts;
};

/* Hardware, implemented by gpon-onu.c (and by the fake in ../test). */
struct onu_hw_ops {
	/*
	 * on:  optics soft TX disable off, then GPIO21 low (laser released);
	 * off: GPIO21 high, then optics soft TX disable on, MPI TX stopped,
	 *      PHY burst formatter disabled. Must verify what it set and
	 *      return an error if the readback disagrees. "off" is always
	 *      attempted in full even after an error.
	 */
	int (*laser)(void *hw, bool on);
	/*
	 * laser released, MAC O1/O2, MPI TX stopped, PHY formatter disabled:
	 * sample for up to @ms (stop at the first bad sample); 0 if dark
	 */
	int (*dark_check)(void *hw, u32 ms, struct onu_dark_result *res);
	/* read-only: 0 if the optics hold a calibrated TX setup */
	int (*optics_ready)(void *hw);
	void (*mpi_tx)(void *hw, bool run);
	/* MAC activation register (and PHY burst formatter state) */
	void (*set_activation)(void *hw, enum onu_state state);
	/* NULL clears the Serial_Number_ONU registers */
	void (*set_serial)(void *hw, const u8 *sn);
	int (*set_burst)(void *hw, const struct onu_burst_overhead *uo);
	void (*set_t3)(void *hw, u8 o3_t3, u8 o5_t3);
	/*
	 * the preamble the next O3 uses (enum onu_o3_preamble): true, the
	 * O3/O4 (pre-ranged) length; false, the O5 (ranged) length. Called
	 * before set_burst/set_t3 at every O2 -> O3.
	 */
	void (*set_o3_preamble)(void *hw, bool preranged);
	void (*set_onu_id)(void *hw, u8 onu_id);
	void (*set_eqd)(void *hw, u32 eqd);
	void (*adjust_eqd)(void *hw, u32 cur_eqd, u32 new_eqd);
	void (*us_fec)(void *hw, bool on);
	int (*ploam_tx)(void *hw, const u32 w[ONU_PLOAM_WORDS], int times);
	int (*omci_gem)(void *hw, u16 port_id, bool valid, u8 onu_id);
	int (*aes_new_key)(void *hw, u8 key[ONU_AES_KEY_LEN]);
	void (*aes_switch)(void *hw, u32 superframe);
	/* per-GEM AES flag (Encrypted_Port-ID) */
	void (*gem_encrypt)(void *hw, u16 port_id, bool on);
	/* data T-CONT: >= 0 slot (upstream channel) or negative error */
	int (*alloc_id)(void *hw, u16 alloc_id, bool allocate);
	int (*read_bip)(void *hw, u32 *count);
	/* received PLOAM messages the controller has not been given yet */
	u32 (*ploam_pending)(void *hw);
	/* human-readable event for the log; never carries identity */
	void (*event)(void *hw, bool crit, const char *msg);
};

#define ONU_REASON_LEN			96

struct onu_ctl {
	struct onu_ploam pp;
	const struct onu_hw_ops *hw;
	void *hw_priv;
	struct onu_params p;
	u64 now;

	/* identity (never exposed) */
	u8 sn[ONU_SN_LEN];
	u8 passwd[ONU_PASSWD_LEN];
	enum onu_identity_source id_src;
	bool identity_loaded;

	/* gate inputs */
	bool armed;
	u64 armed_at;
	bool synced;
	bool uo_valid, ebl_valid;
	struct onu_burst_overhead uo;
	u8 ebl[2];
	u32 uo_seen;		/* Upstream_Overhead messages since load */

	/* laser */
	bool laser_on;
	bool standby;		/* laser path released, nothing sent, O2 */
	bool standby_base;	/* sb_* hold the counters at rest */
	u64 standby_at;
	u32 standby_count;	/* in a row, without a minute in O5 */
	u32 sb_mac, sb_phy;
	u64 o5_at;
	bool tx_window_valid;
	u64 tx_window_start;	/* first laser-on of this arm */
	u64 laser_on_at, laser_off_at;
	u64 laser_on_total_ms;
	u32 laser_on_count;
	bool off_baseline_valid;
	u32 base_mac_bursts, base_mac_gem, base_phy_bursts, base_phy_frames;
	struct onu_dark_result dark;
	int dark_ret;		/* last dark check: 0, -EIO, or 1 = not run */
	bool dark_tested;	/* a dark test passed since load */
	u32 dark_tests;

	/* previous tick, for deltas while the laser is on */
	bool prev_valid;
	u32 prev_mac_bursts, prev_phy_bursts;
	u64 prev_ds_frames;

	/*
	 * PHY bursts over MAC bursts since the laser went on, against both
	 * counters as they stood (still) at the laser-on dark check: the MAC
	 * counter survives a module reload, the PHY one restarts at 0
	 */
	bool on_base_valid;
	u32 on_base_mac_bursts, on_base_phy_bursts;
	s32 burst_excess, burst_excess_max;
	u32 burst_excess_polls;	/* polls in a row over burst_slack */
	u32 sent_off_polls;	/* polls in a row with upstream-sent status, laser off */
	u32 late_starts;	/* polls with TX late start status, laser on */
	bool late_start_logged;	/* logged once per laser-on */
	u32 grant_mismatches;	/* polls with burst/grant mismatch status, laser on */
	bool grant_mismatch_logged;

	/* sticky stop */
	bool halted;
	bool o7;
	char halt_reason[ONU_REASON_LEN];
	char gate[ONU_REASON_LEN];	/* why the last O3 attempt was held */
	char last_event[ONU_REASON_LEN];

	/* activation bookkeeping */
	u64 to1_start;
	u32 to1_count;
	u32 ber_interval_ms;
	u64 ber_next;
	u16 omci_gem;
	bool omci_gem_valid;
	u32 alloc_ids;
	u32 frame_excess_polls;	/* polls in a row over the bursts-per-frame limit */
	u8 onu_id_hw;
	u32 eqd_hw;
	bool in_set_overhead;
	bool o3_preranged;	/* the next/current O3 sends the O3/O4 preamble */
	u32 o3_sn_base;		/* sn_responses at O3 entry */
	u32 stale_rx;		/* messages received before the current O3 */
	u32 o3_preamble_switches;

	/* counters (no payloads) */
	u32 ploam_tx, ploam_tx_dropped, ploam_rx;
	u32 sn_responses, ranging_responses;
	u32 int_seen;
	u32 deactivations, sync_losses, watchdog_expiries;
};

void onu_ctl_init(struct onu_ctl *c, const struct onu_hw_ops *hw, void *hw_priv,
		  const struct onu_params *p);
/* Identity: refused (-EBUSY) while armed. Copies; caller wipes its buffer. */
int onu_ctl_set_identity(struct onu_ctl *c, const u8 sn[ONU_SN_LEN],
			 const u8 passwd[ONU_PASSWD_LEN],
			 enum onu_identity_source src);
/*
 * Arm (a person asked for it). Returns 0, or an error with *why set. While
 * armed, a second call restarts the watchdog window.
 */
int onu_ctl_arm(struct onu_ctl *c, u64 now_ms, const char **why);
/*
 * Dark test, with the fibre unplugged (refused while the downstream is
 * synchronised): release the laser with no grant possible and check that
 * the optics stay dark. Proves the burst-enable polarity before the laser
 * is ever released on the PON. Halts on failure.
 */
int onu_ctl_dark_test(struct onu_ctl *c, u64 now_ms, const char **why);
/* Disarm: laser off, back to O2 (receive only). */
void onu_ctl_disarm(struct onu_ctl *c, const char *why);
/* Sticky stop: laser off, MAC O1, no restart until reload. */
void onu_ctl_halt(struct onu_ctl *c, const char *why);
/* Once per poll, before the downstream PLOAM FIFO is drained. */
void onu_ctl_tick(struct onu_ctl *c, const struct onu_readings *r);
/* One downstream PLOAM message (only acted on while synced and running). */
void onu_ctl_rx(struct onu_ctl *c, const u32 w[ONU_PLOAM_WORDS]);
/* Unload: laser off, MAC O1, identity wiped. */
void onu_ctl_shutdown(struct onu_ctl *c);
bool onu_ctl_hurry(const struct onu_ctl *c);
bool onu_ctl_log_hold(const struct onu_ctl *c);

static inline enum onu_state onu_ctl_state(const struct onu_ctl *c)
{
	return c->pp.state;
}

const char *onu_identity_source_name(enum onu_identity_source s);

#endif /* G2425G_ONU_CTL_H */
