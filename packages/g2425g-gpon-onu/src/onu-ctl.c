// SPDX-License-Identifier: GPL-2.0-only
/*
 * Nokia G-2425G GPON ONU: activation controller and laser safety gates.
 * See onu-ctl.h for the rules. New code for this port; the hardware split
 * (what happens on O2/O3/O4/O5/O7 entry, TO1, BER/REI timer, EqD, OMCC)
 * follows gpon_cb_*() and the timers in drivers/net/ethernet/airoha/
 * airoha_xpon.c of github.com/Sirherobrine23/airoha_kernel, branch
 * airoha_all, commit 83fc64e197ba81758c38054245335d4d81ea7816
 * (GPL-2.0-only, Matheus Sampaio Queiroga), with the laser policy made
 * stricter: no O6/POPUP recovery, no automatic restart after a
 * deactivation, and a person has to arm the transmitter.
 */
#include "onu-ctl.h"

/* the DDM is refreshed about once a second; give it time after laser off */
#define ONU_OPTICS_SETTLE_MS		2500
/* fast returns after a Deactivate in a row, and what counts as a good link */
#define ONU_STANDBY_MAX			3
#define ONU_STANDBY_GOOD_MS		60000
#define ONU_LOG_HOLD_O5_MS		3000
#define ONU_HURRY_O3_MS			200

#define ctl_eventf(c, crit, ...) do {						\
	onu_snprintf((c)->last_event, sizeof((c)->last_event), __VA_ARGS__);	\
	(c)->hw->event((c)->hw_priv, (crit), (c)->last_event);			\
} while (0)

/*
 * OLTs with this Upstream_Overhead delimiter left the O5 preamble in O3
 * unanswered (g2425g-openwrt#75, #77, #129; notes/research/gpon.md 13.9).
 */
static const u8 o3_preranged_delimiter[3] = { 0xab, 0x59, 0x83 };

static const char *const id_src_names[] = {
	[ONU_ID_SRC_NONE] = "none",
	[ONU_ID_SRC_RI] = "ri",
	[ONU_ID_SRC_UCI] = "uci",
	[ONU_ID_SRC_MIXED] = "uci+ri",
};

const char *onu_identity_source_name(enum onu_identity_source s)
{
	return (unsigned int)s < ARRAY_SIZE(id_src_names) ? id_src_names[s] : "?";
}

static void ctl_halt(struct onu_ctl *c, const char *why);

/*
 * The one laser-off path. Always commands the hardware (also when the
 * controller already believes the laser is off), so every abnormal event
 * re-asserts the TX_DISABLE pin and the soft TX disable.
 */
static void ctl_laser_off(struct onu_ctl *c, const char *why)
{
	int ret = c->hw->laser(c->hw_priv, false);

	c->standby = false;
	if (c->laser_on) {
		c->laser_on = false;
		c->laser_off_at = c->now;
		c->laser_on_total_ms += c->now - c->laser_on_at;
		c->off_baseline_valid = false;
		ctl_eventf(c, false, "laser off: %s", why);
	}
	c->prev_valid = false;
	c->frame_excess_polls = 0;
	c->on_base_valid = false;
	c->sent_off_polls = 0;
	if (ret && !c->halted)
		ctl_halt(c, "laser-off readback failed (TX_DISABLE pin or optics)");
}

static void ctl_halt(struct onu_ctl *c, const char *why)
{
	if (c->halted) {
		c->hw->laser(c->hw_priv, false);
		return;
	}
	c->halted = true;
	c->armed = false;
	onu_snprintf(c->halt_reason, sizeof(c->halt_reason), "%s", why);
	ctl_laser_off(c, why);
	c->hw->mpi_tx(c->hw_priv, false);
	c->hw->set_serial(c->hw_priv, NULL);
	c->hw->set_onu_id(c->hw_priv, ONU_ID_UNASSIGNED);
	c->hw->us_fec(c->hw_priv, false);
	c->hw->set_activation(c->hw_priv, ONU_O1);
	c->onu_id_hw = ONU_ID_UNASSIGNED;
	c->omci_gem_valid = false;
	c->ber_interval_ms = 0;
	/* O7 stays visible as the state; everything else reads O1 */
	if (c->pp.state != ONU_O7)
		c->pp.state = ONU_O1;
	c->pp.onu_id = ONU_ID_UNASSIGNED;
	ctl_eventf(c, true, "HALT: %s; laser off, reload the module to clear", why);
}

void onu_ctl_halt(struct onu_ctl *c, const char *why)
{
	ctl_halt(c, why);
}

/* Laser off, engine back to O1, then O2 again if the downstream is up. */
static void ctl_deactivate(struct onu_ctl *c, const char *why, bool disarm)
{
	if (disarm && c->armed) {
		c->armed = false;
		ctl_eventf(c, false, "disarmed: %s", why);
	}
	ctl_laser_off(c, why);
	if (c->halted)
		return;
	onu_ploam_reset(&c->pp);
	if (c->synced && !c->halted)
		onu_ploam_start(&c->pp);
}

/* ------------------------------------------------------------------
 * Engine callbacks
 * ---------------------------------------------------------------- */

static void cb_send(void *priv, const u32 w[ONU_PLOAM_WORDS], int times)
{
	struct onu_ctl *c = priv;
	enum onu_state s = c->pp.state;

	/* Never queue upstream PLOAM unless the laser is on in O3..O5. */
	if (!c->laser_on || c->halted || s < ONU_O3 || s > ONU_O5) {
		c->ploam_tx_dropped++;
		return;
	}
	if (c->hw->ploam_tx(c->hw_priv, w, times)) {
		c->ploam_tx_dropped++;
		return;
	}
	c->ploam_tx += times;
}

static void cb_set_onu_id(void *priv, u8 onu_id)
{
	struct onu_ctl *c = priv;

	c->onu_id_hw = onu_id;
	c->hw->set_onu_id(c->hw_priv, onu_id);
	ctl_eventf(c, false, "assigned ONU-ID %u", onu_id);
}

static int cb_set_eqd_o4(void *priv, u32 eqd)
{
	struct onu_ctl *c = priv;

	if (eqd > c->p.eqd_max) {
		ctl_halt(c, "Ranging_Time EqD outside the G.984 range");
		return -ERANGE;
	}
	c->eqd_hw = eqd;
	c->hw->set_eqd(c->hw_priv, eqd);
	/* no log line here: cb_state_changed() writes it once the MAC is in O5 */
	return 0;
}

static int cb_adjust_eqd_o5(void *priv, u32 cur_eqd, u32 new_eqd)
{
	struct onu_ctl *c = priv;

	if (new_eqd > c->p.eqd_max) {
		ctl_halt(c, "EqD adjustment outside the G.984 range");
		return -ERANGE;
	}
	c->hw->adjust_eqd(c->hw_priv, cur_eqd, new_eqd);
	c->eqd_hw = new_eqd;
	return 0;
}

static void cb_enable_us_fec(void *priv)
{
	struct onu_ctl *c = priv;

	c->hw->us_fec(c->hw_priv, true);
}

static const char *ctl_gate(struct onu_ctl *c)
{
	if (c->halted)
		return "halted";
	if (c->o7)
		return "disabled by the OLT (O7)";
	if (!c->armed)
		return "not armed";
	if (!c->synced)
		return "no downstream sync";
	if (!c->uo_valid)
		return "no valid Upstream_Overhead since sync";
	if (!c->identity_loaded)
		return "no identity loaded";
	if (c->p.require_dark_test && !c->dark_tested)
		return "no dark test passed since load";
	if (c->p.tx_max_ms && c->tx_window_valid &&
	    c->now - c->tx_window_start >= c->p.tx_max_ms)
		return "TX watchdog expired: re-arm";
	if (c->pp.state != ONU_O2)
		return "not in O2";
	return NULL;
}

static void ctl_gate_note(struct onu_ctl *c, const char *why)
{
	if (!strncmp(c->gate, why, sizeof(c->gate) - 1))
		return;
	onu_snprintf(c->gate, sizeof(c->gate), "%s", why);
	ctl_eventf(c, false, "Upstream_Overhead: staying in O2 (%s)", why);
}

/*
 * O2 -> O3: the only place the laser is switched on. Returning non-zero
 * keeps the engine in O2, where the MAC does not answer serial number
 * requests.
 */
static int cb_set_overhead(void *priv, const struct onu_burst_overhead *uo)
{
	struct onu_ctl *c = priv;
	const char *why = ctl_gate(c);
	int ret;

	if (!why && c->hw->optics_ready(c->hw_priv))
		why = "optics: no calibrated transmitter setup";
	if (why) {
		if (c->standby)
			ctl_deactivate(c, why, true);
		ctl_gate_note(c, why);
		return -EAGAIN;
	}
	c->gate[0] = '\0';

	/* a choice learned from a TO1 stays */
	if (c->p.o3_preamble == ONU_O3_PRE_AUTO && !c->o3_preamble_switches &&
	    !c->o3_preranged && !memcmp(uo->delimiter, o3_preranged_delimiter, 3)) {
		c->o3_preranged = true;
		ctl_eventf(c, false, "OLT delimiter ab5983: O3 starts with the O3/O4 preamble");
	}
	c->hw->set_o3_preamble(c->hw_priv, c->o3_preranged);
	ret = c->hw->set_burst(c->hw_priv, uo);
	if (ret) {
		ctl_halt(c, "burst overhead programming failed");
		return ret;
	}
	if (c->ebl_valid)
		c->hw->set_t3(c->hw_priv, c->ebl[0], c->ebl[1]);

	if (c->standby) {
		/* released, dark-checked, and watched ever since */
		c->standby = false;
		c->prev_valid = false;
		c->frame_excess_polls = 0;
		c->hw->set_serial(c->hw_priv, c->sn);
		c->hw->mpi_tx(c->hw_priv, true);
		ctl_eventf(c, false, "from standby: O2 -> O3");
		return 0;
	}

	ret = c->hw->laser(c->hw_priv, true);
	c->laser_on = true;
	c->laser_on_at = c->now;
	c->laser_on_count++;
	c->prev_valid = false;
	c->frame_excess_polls = 0;
	if (!c->tx_window_valid) {
		c->tx_window_valid = true;
		c->tx_window_start = c->now;
	}
	if (ret) {
		ctl_halt(c, "laser enable readback failed");
		return -EIO;
	}

	/* MAC still O2 and MPI TX stopped: nothing may be emitted now. */
	c->dark_ret = c->hw->dark_check(c->hw_priv, c->p.dark_live_ms, &c->dark);
	if (c->dark_ret) {
		ctl_halt(c, "dark check failed: light or bursts with no grant (burst enable polarity or stuck laser?)");
		return -EIO;
	}

	/*
	 * The burst baseline: the dark check saw both counters stand still,
	 * and nothing can move them before MPI TX runs.
	 */
	c->on_base_mac_bursts = c->dark.mac_tx_bursts;
	c->on_base_phy_bursts = c->dark.phy_tx_bursts;
	c->on_base_valid = true;
	c->burst_excess = 0;
	c->burst_excess_polls = 0;
	c->late_start_logged = false;
	c->grant_mismatch_logged = false;

	/*
	 * What arrived during the dark check was sent to an ONU in O2, which
	 * ignores it. Without this an Assign_ONU-ID of seconds ago took the
	 * ONU to O4 after the OLT's ranging requests had gone by.
	 */
	c->stale_rx = c->hw->ploam_pending(c->hw_priv);

	c->hw->set_serial(c->hw_priv, c->sn);
	c->hw->mpi_tx(c->hw_priv, true);
	ctl_eventf(c, false, "laser on (dark check passed): O2 -> O3");
	return 0;
}

static void cb_set_t3_preamble(void *priv, u8 o3_t3, u8 o5_t3)
{
	struct onu_ctl *c = priv;

	c->hw->set_t3(c->hw_priv, o3_t3, o5_t3);
}

static void cb_set_key_switch_time(void *priv, u32 superframe)
{
	struct onu_ctl *c = priv;

	c->hw->aes_switch(c->hw_priv, superframe);
}

static int cb_new_key(void *priv, u8 key[ONU_AES_KEY_LEN])
{
	struct onu_ctl *c = priv;

	return c->hw->aes_new_key(c->hw_priv, key);
}

static void cb_set_ber_interval(void *priv, u32 interval_ms)
{
	struct onu_ctl *c = priv;

	c->ber_interval_ms = interval_ms;
	c->ber_next = c->now + interval_ms;
}

static int cb_set_omci_gem(void *priv, u16 port_id, bool valid)
{
	struct onu_ctl *c = priv;
	int ret = c->hw->omci_gem(c->hw_priv, port_id, valid, c->pp.onu_id);

	if (!ret) {
		c->omci_gem = port_id;
		c->omci_gem_valid = valid;
		ctl_eventf(c, false, "OMCI GEM port %u %s", port_id,
			   valid ? "configured" : "removed");
	}
	return ret;
}

static void cb_set_gem_encryption(void *priv, u16 port_id, u8 mode)
{
	struct onu_ctl *c = priv;

	/* G.984.3: encrypt field 0b11 = encrypted, else not */
	c->hw->gem_encrypt(c->hw_priv, port_id, mode == 3);
	ctl_eventf(c, false, "GEM %u AES %s", port_id, mode == 3 ? "on" : "off");
}

static void cb_set_alloc_id(void *priv, u16 alloc_id, bool allocate)
{
	struct onu_ctl *c = priv;

	int slot = c->hw->alloc_id(c->hw_priv, alloc_id, allocate);

	if (allocate && slot > 0)
		c->alloc_ids++;
	else if (!allocate && slot > 0 && c->alloc_ids)
		c->alloc_ids--;
	ctl_eventf(c, slot < 0, "Alloc-ID %u %s (T-CONT slot %d)", alloc_id,
		   allocate ? "assigned" : "removed", slot);
}

static void cb_state_changed(void *priv, enum onu_state old, enum onu_state now)
{
	struct onu_ctl *c = priv;

	/* the MAC is never put in O7: O1 is its known-quiet state */
	c->hw->set_activation(c->hw_priv, now == ONU_O7 ? ONU_O1 : now);
	/*
	 * After the MAC is in O5: a log line takes 5-10 ms on the serial console,
	 * and until then the MAC leaves the OLT's O5 grants unanswered.
	 */
	if (now == ONU_O5)
		ctl_eventf(c, false, "ranged: EqD %u bits", c->eqd_hw);
	ctl_eventf(c, false, "state %s -> %s", onu_state_name(old), onu_state_name(now));

	switch (now) {
	case ONU_O1:
	case ONU_O2:
		if (!c->standby)
			ctl_laser_off(c, now == ONU_O1 ? "state O1" : "state O2");
		c->hw->mpi_tx(c->hw_priv, false);
		c->hw->set_onu_id(c->hw_priv, ONU_ID_UNASSIGNED);
		c->hw->us_fec(c->hw_priv, false);
		c->onu_id_hw = ONU_ID_UNASSIGNED;
		c->ber_interval_ms = 0;
		c->omci_gem_valid = false;
		c->alloc_ids = 0;
		c->stale_rx = 0;
		break;
	case ONU_O3:
		if (!c->laser_on || c->halted) {
			ctl_halt(c, "O3 entered without the laser gate");
			return;
		}
		c->to1_start = c->now;
		c->o3_sn_base = c->sn_responses;
		break;
	case ONU_O4:
		c->to1_start = c->now;
		break;
	case ONU_O5:
		c->o5_at = c->now;
		c->to1_count = 0;
		break;
	case ONU_O6:
		/* LOS is handled before the engine could enter O6 */
		ctl_deactivate(c, "unexpected O6", true);
		break;
	case ONU_O7:
		c->o7 = true;
		ctl_halt(c, "OLT sent Disable_Serial_Number: emergency stop (O7)");
		break;
	}
}

/* Deactivate_ONU-ID: stop sending; may the laser path stay ready (onu-ctl.h)? */
static bool ctl_stand_by(struct onu_ctl *c)
{
	if (!c->p.standby_ms || c->pp.state != ONU_O5 || !c->armed || !c->laser_on ||
	    c->halted || !c->on_base_valid)
		return false;
	if (c->p.standby_early_ms && c->now - c->o5_at > c->p.standby_early_ms)
		return false;
	if (c->now - c->o5_at >= ONU_STANDBY_GOOD_MS)
		c->standby_count = 0;
	if (c->standby_count >= ONU_STANDBY_MAX)
		return false;
	c->standby_count++;
	c->hw->mpi_tx(c->hw_priv, false);
	c->standby = true;
	c->standby_base = false;
	c->standby_at = c->now;
	ctl_eventf(c, false, "OLT sent Deactivate_ONU-ID: sending stopped, back to O2 at once (%u of %u)",
		   c->standby_count, ONU_STANDBY_MAX);
	onu_ploam_reset(&c->pp);
	if (c->synced && !c->halted)
		onu_ploam_start(&c->pp);
	return true;
}

/* Every poll in standby: nothing may leave the box. False after a stop. */
static bool ctl_check_standby(struct onu_ctl *c, const struct onu_readings *r)
{
	u64 t = c->now - c->standby_at;
	u32 mac = r->mac_tx_bursts + r->mac_tx_gem;
	u32 phy = r->phy_tx_bursts + r->phy_tx_frames;

	if (r->mac_valid) {
		if (!r->mpi_tx_stopped) {
			ctl_halt(c, "MPI TX running in standby");
			return false;
		}
		if (!c->standby_base) {
			/* a burst in flight at the Deactivate may still count */
			if (t >= c->p.settle_ms) {
				c->sb_mac = mac;
				c->sb_phy = phy;
				c->standby_base = true;
			}
		} else if (mac != c->sb_mac || phy != c->sb_phy) {
			ctl_halt(c, "upstream burst counters moved in standby");
			return false;
		}
	}
	if (r->optics_valid && t >= ONU_OPTICS_SETTLE_MS && r->tx_power_uw > c->p.dark_tx_uw) {
		ctl_halt(c, "optical TX power measured in standby");
		return false;
	}
	if (t >= c->p.standby_ms) {
		ctl_deactivate(c, "no Upstream_Overhead in standby", true);
		return false;
	}
	return true;
}

static void cb_deactivate(void *priv)
{
	struct onu_ctl *c = priv;

	c->deactivations++;
	if (ctl_stand_by(c))
		return;
	ctl_deactivate(c, "OLT sent Deactivate_ONU-ID", true);
}

static const struct onu_ploam_ops ctl_ploam_ops = {
	.send = cb_send,
	.set_onu_id = cb_set_onu_id,
	.set_eqd_o4 = cb_set_eqd_o4,
	.adjust_eqd_o5 = cb_adjust_eqd_o5,
	.enable_us_fec = cb_enable_us_fec,
	.set_overhead = cb_set_overhead,
	.set_t3_preamble = cb_set_t3_preamble,
	.set_key_switch_time = cb_set_key_switch_time,
	.new_key = cb_new_key,
	.set_ber_interval = cb_set_ber_interval,
	.set_omci_gem = cb_set_omci_gem,
	.set_gem_encryption = cb_set_gem_encryption,
	.set_alloc_id = cb_set_alloc_id,
	.state_changed = cb_state_changed,
	.deactivate = cb_deactivate,
};

/* ------------------------------------------------------------------
 * Public API
 * ---------------------------------------------------------------- */

void onu_ctl_init(struct onu_ctl *c, const struct onu_hw_ops *hw, void *hw_priv,
		  const struct onu_params *p)
{
	memset(c, 0, sizeof(*c));
	c->hw = hw;
	c->hw_priv = hw_priv;
	c->p = *p;
	c->dark_ret = 1;
	c->onu_id_hw = ONU_ID_UNASSIGNED;
	c->o3_preranged = p->o3_preamble == ONU_O3_PRE_PRERANGED ||
			  (p->o3_preamble == ONU_O3_PRE_AUTO && p->o3_auto_preranged);
	onu_ploam_init(&c->pp, &ctl_ploam_ops, c);
}

/*
 * TO1 in O3: the OLT got serial number responses (or could have) and sent
 * no Assign_ONU-ID. In auto mode the next O3 tries the other preamble
 * length (enum onu_o3_preamble). A window with no response sent (no SN
 * grant) proves nothing about the preamble and swaps nothing.
 */
static void ctl_o3_no_onu_id(struct onu_ctl *c)
{
	u32 sent = c->sn_responses - c->o3_sn_base;

	if (c->p.o3_preamble != ONU_O3_PRE_AUTO || !sent)
		return;
	c->o3_preranged = !c->o3_preranged;
	c->o3_preamble_switches++;
	ctl_eventf(c, false, "no ONU-ID after %u SN responses: next O3 sends the %s preamble",
		   sent, c->o3_preranged ? "O3/O4" : "O5");
}

int onu_ctl_set_identity(struct onu_ctl *c, const u8 sn[ONU_SN_LEN],
			 const u8 passwd[ONU_PASSWD_LEN],
			 enum onu_identity_source src)
{
	if (c->armed || c->laser_on)
		return -EBUSY;
	memcpy(c->sn, sn, ONU_SN_LEN);
	memcpy(c->passwd, passwd, ONU_PASSWD_LEN);
	onu_ploam_set_identity(&c->pp, sn, passwd);
	c->id_src = src;
	c->identity_loaded = true;
	return 0;
}

int onu_ctl_arm(struct onu_ctl *c, u64 now_ms, const char **why)
{
	c->now = now_ms;
	if (c->halted) {
		*why = "halted: reload the module";
		return -EPERM;
	}
	if (c->o7) {
		*why = "disabled by the OLT (O7)";
		return -EPERM;
	}
	if (!c->identity_loaded) {
		*why = "no identity loaded";
		return -ENOKEY;
	}
	if (!c->synced) {
		*why = "no downstream sync";
		return -ENOLINK;
	}
	if (c->p.require_dark_test && !c->dark_tested) {
		*why = "run the dark test first (fibre unplugged)";
		return -EPERM;
	}
	if (c->hw->optics_ready(c->hw_priv)) {
		*why = "optics do not hold a calibrated transmitter setup";
		return -ENODEV;
	}
	if (c->armed) {
		/* re-arm: a new watchdog window from now */
		c->tx_window_valid = c->laser_on;
		c->tx_window_start = now_ms;
		ctl_eventf(c, false, "re-armed: TX watchdog restarted");
		*why = NULL;
		return 0;
	}
	c->armed = true;
	c->armed_at = now_ms;
	c->standby_count = 0;
	c->tx_window_valid = false;
	c->to1_count = 0;
	c->gate[0] = '\0';
	ctl_eventf(c, false, "armed: the laser may go on at the next Upstream_Overhead");
	*why = NULL;
	return 0;
}

int onu_ctl_dark_test(struct onu_ctl *c, u64 now_ms, const char **why)
{
	int ret;

	c->now = now_ms;
	*why = NULL;
	if (c->halted) {
		*why = "halted: reload the module";
		return -EPERM;
	}
	if (c->armed || c->laser_on) {
		*why = "disarm first";
		return -EBUSY;
	}
	if (c->synced) {
		*why = "downstream is synchronised: unplug the fibre for the dark test";
		return -EBUSY;
	}
	if (c->hw->optics_ready(c->hw_priv)) {
		*why = "optics do not hold a calibrated transmitter setup";
		return -ENODEV;
	}
	c->dark_tests++;
	c->dark_tested = false;
	ret = c->hw->laser(c->hw_priv, true);
	c->laser_on = true;
	c->laser_on_at = c->now;
	c->laser_on_count++;
	c->prev_valid = false;
	c->frame_excess_polls = 0;
	c->dark_ret = ret ? ret : c->hw->dark_check(c->hw_priv, c->p.dark_test_ms, &c->dark);
	ctl_laser_off(c, "dark test done");
	if (ret) {
		*why = "laser enable readback failed";
		ctl_halt(c, "dark test: laser enable readback failed");
		return -EIO;
	}
	if (c->dark_ret) {
		*why = "light or bursts with the laser released and no grant";
		ctl_halt(c, "dark test failed: light or bursts with no grant (burst enable polarity or stuck laser?)");
		return -EIO;
	}
	if (c->halted) {
		*why = "laser-off readback failed after the dark test";
		return -EIO;
	}
	c->dark_tested = true;
	ctl_eventf(c, false, "dark test passed: %u samples, TX power max %u uW, bias max %u uA, bursts %u",
		   c->dark.samples, c->dark.tx_power_uw_max, c->dark.bias_ua_max, c->dark.bursts);
	return 0;
}

void onu_ctl_disarm(struct onu_ctl *c, const char *why)
{
	ctl_deactivate(c, why, true);
	c->armed = false;
}

void onu_ctl_rx(struct onu_ctl *c, const u32 w[ONU_PLOAM_WORDS])
{
	u8 content[ONU_PLOAM_CONTENT_LEN];
	struct onu_burst_overhead uo;
	u8 onu_id, type;

	if (c->halted || !c->synced)
		return;
	c->ploam_rx++;
	onu_ploam_unpack(w, &onu_id, &type, content);
	if (c->stale_rx) {
		c->stale_rx--;
		/* the burst length follows its Upstream_Overhead: still wanted */
		if (onu_id != ONU_ID_BCAST || type != PLOAMD_EXT_BURST_LENGTH) {
			onu_memzero(content, sizeof(content));
			return;
		}
	}
	if (onu_id == ONU_ID_BCAST && type == PLOAMD_UPSTREAM_OVERHEAD) {
		const char *bad = NULL;

		onu_ploam_decode_uo(content, &uo);
		c->uo_seen++;
		if (!uo.guard_bits || uo.guard_bits > 64)
			bad = "Upstream_Overhead guard bits out of range";
		else if ((!uo.delimiter[0] && !uo.delimiter[1] && !uo.delimiter[2]) ||
			 (uo.delimiter[0] == 0xff && uo.delimiter[1] == 0xff &&
			  uo.delimiter[2] == 0xff))
			bad = "Upstream_Overhead delimiter invalid";
		else if (uo.t1_bits + uo.t2_bits > 128)
			bad = "Upstream_Overhead preamble too long";
		else if (uo.sn_mask)
			bad = "Upstream_Overhead asks for SN masking (not supported)";
		if (bad) {
			c->uo_valid = false;
			ctl_gate_note(c, bad);
		} else {
			/*
			 * A non-zero power level mode (options bits 1:0) is
			 * accepted, and TX stays at its normal level: the stock
			 * firmware does the same on such OLTs (#151, stock TX
			 * 2.5 dBm with a non-zero mode). Note the mode once.
			 */
			if (uo.power_level && (!c->uo_valid ||
					       c->uo.power_level != uo.power_level))
				ctl_eventf(c, false,
					   "Upstream_Overhead power level mode %u: TX stays at the normal level",
					   uo.power_level);
			c->uo = uo;
			c->uo_valid = true;
		}
	} else if (onu_id == ONU_ID_BCAST && type == PLOAMD_EXT_BURST_LENGTH) {
		c->ebl[0] = content[0];
		c->ebl[1] = content[1];
		c->ebl_valid = true;
	}
	onu_memzero(content, sizeof(content));
	onu_ploam_rx(&c->pp, w);
}

/*
 * Laser on: did the PHY send bursts the MAC did not schedule? Compares the
 * two counters' growth since the laser went on (onu_ctl.on_base_*), not
 * one poll's deltas, so a slow trickle of extra bursts adds up too. The
 * glue reads the PHY counter before the MAC counter and the MAC schedules
 * a burst before the PHY sends it, so a burst that falls between the two
 * reads (an interrupt or softirq can sit there for a millisecond or more
 * under traffic) only makes the MAC look ahead: a read can understate the
 * excess, never overstate it. burst_slack covers bursts on the wire at the
 * read, and the excess must last burst_polls polls in a row. A PHY that
 * really sends unscheduled bursts only adds to the excess, so it is cut
 * off burst_polls - 1 polls after the excess first passes burst_slack.
 * Returns false after a halt.
 */
static bool ctl_check_bursts(struct onu_ctl *c, const struct onu_readings *r)
{
	u32 d_mac, d_phy;
	s32 excess;

	if (!c->on_base_valid) {
		/* not reached (the laser-on dark check sets it): start from here */
		c->on_base_mac_bursts = r->mac_tx_bursts;
		c->on_base_phy_bursts = r->phy_tx_bursts;
		c->on_base_valid = true;
		c->burst_excess_polls = 0;
	}
	d_mac = r->mac_tx_bursts - c->on_base_mac_bursts;
	d_phy = r->phy_tx_bursts - c->on_base_phy_bursts;
	excess = (s32)(d_phy - d_mac);
	c->burst_excess = excess;
	if (excess > c->burst_excess_max)
		c->burst_excess_max = excess;
	if (excess <= (s32)c->p.burst_slack) {
		c->burst_excess_polls = 0;
		return true;
	}
	if (++c->burst_excess_polls < c->p.burst_polls)
		return true;
	ctl_eventf(c, false, "burst check: PHY +%u, MAC +%u bursts since laser on, %u polls over %u",
		   d_phy, d_mac, c->burst_excess_polls, c->p.burst_slack);
	ctl_halt(c, "PHY sent more bursts than the MAC scheduled");
	return false;
}

static void ctl_check_mac(struct onu_ctl *c, const struct onu_readings *r)
{
	enum onu_state s = c->pp.state;
	u8 expect = s == ONU_O7 ? ONU_O1 : (u8)s;
	u32 d_mac, d_phy, d_frames, limit;

	c->int_seen |= r->int_status;
	if (r->int_status & ONU_INT_SN_ONU_SEND_O3)
		c->sn_responses++;
	if (r->int_status & ONU_INT_SN_ONU_SEND_O4)
		c->ranging_responses++;

	if (r->act != expect) {
		if (r->act > expect) {
			ctl_halt(c, "MAC activation state ahead of the controller");
		} else {
			ctl_deactivate(c, "MAC activation state fell back", true);
		}
		return;
	}

	if (!c->laser_on) {
		/* a burst in flight when the laser went off may still count */
		bool settled = !c->laser_on_count ||
			       c->now - c->laser_off_at >= c->p.settle_ms;

		if (!r->mpi_tx_stopped) {
			ctl_halt(c, "MPI TX running while the laser is off");
			return;
		}
		/*
		 * An upstream-sent status bit alone, with the burst counters
		 * standing still, is not light: the TX_DISABLE pin, the soft TX disable
		 * and MPI TX are checked on their own. One such read just
		 * after the settle time halted an ONU that had just been
		 * disarmed (issue #77). Halt when the MAC raises it on
		 * burst_polls polls in a row (the bits are cleared at every
		 * read); a burst that really leaves moves the counters and
		 * halts below at once.
		 */
		if (settled && (r->int_status & ONU_INT_UPSTREAM_SENT)) {
			if (!c->sent_off_polls++)
				ctl_eventf(c, false, "upstream-sent status 0x%x while the laser is off: watching",
					   r->int_status & ONU_INT_UPSTREAM_SENT);
			if (c->sent_off_polls >= c->p.burst_polls) {
				ctl_halt(c, "upstream-sent status while the laser is off");
				return;
			}
		} else {
			c->sent_off_polls = 0;
		}
		if (!c->off_baseline_valid) {
			if (settled) {
				c->base_mac_bursts = r->mac_tx_bursts;
				c->base_mac_gem = r->mac_tx_gem;
				c->base_phy_bursts = r->phy_tx_bursts;
				c->base_phy_frames = r->phy_tx_frames;
				c->off_baseline_valid = true;
			}
		} else if (r->mac_tx_bursts != c->base_mac_bursts ||
			   r->mac_tx_gem != c->base_mac_gem ||
			   r->phy_tx_bursts != c->base_phy_bursts ||
			   r->phy_tx_frames != c->base_phy_frames) {
			ctl_halt(c, "upstream burst counters moved while the laser is off");
		}
		return;
	}

	/* laser on; bits 18 and 19: stock only prints them, see onu-ctl.h */
	if (r->int_status & ONU_INT_TX_LATE_START) {
		c->late_starts++;
		if (!c->late_start_logged) {
			c->late_start_logged = true;
			ctl_eventf(c, false, "MAC reports a late upstream burst start in %s (logged only, as stock)",
				   onu_state_name(s));
		}
	}
	if (r->int_status & ONU_INT_BST_SGL_DIFF) {
		c->grant_mismatches++;
		if (!c->grant_mismatch_logged) {
			c->grant_mismatch_logged = true;
			ctl_eventf(c, false, "MAC reports a burst and grant buffer mismatch in %s (logged only, as stock)",
				   onu_state_name(s));
		}
	}
	if (!ctl_check_bursts(c, r))
		return;
	if (c->prev_valid) {
		d_mac = r->mac_tx_bursts - c->prev_mac_bursts;
		d_phy = r->phy_tx_bursts - c->prev_phy_bursts;
		d_frames = (u32)(r->ds_frames - c->prev_ds_frames);
		/*
		 * One downstream frame's bandwidth map can grant this ONU
		 * one burst per T-CONT when the OLT places its allocations
		 * apart (the OMCC one plus each data Alloc-ID): a BSNL OLT
		 * did so under a speed test, two bursts per frame, and this
		 * check halted a healthy ONU (issue #75). Allow that many,
		 * and halt only when the excess lasts burst_polls polls in a
		 * row (a late counter read only lasts one). PHY bursts the
		 * MAC did not schedule are caught by ctl_check_bursts().
		 */
		limit = d_frames * (1 + c->alloc_ids) + c->p.burst_slack;
		if (d_mac > limit || d_phy > limit) {
			if (++c->frame_excess_polls >= c->p.burst_polls) {
				ctl_eventf(c, false, "burst check: MAC +%u, PHY +%u bursts in %u frames with %u data Alloc-IDs, %u polls in a row",
					   d_mac, d_phy, d_frames, c->alloc_ids, c->frame_excess_polls);
				ctl_halt(c, "more upstream bursts than downstream frames");
				return;
			}
		} else {
			c->frame_excess_polls = 0;
		}
	}
	c->prev_mac_bursts = r->mac_tx_bursts;
	c->prev_phy_bursts = r->phy_tx_bursts;
	c->prev_ds_frames = r->ds_frames;
	c->prev_valid = true;
}

static void ctl_check_optics(struct onu_ctl *c, const struct onu_readings *r)
{
	if (r->tx_fault) {
		ctl_halt(c, "optics report TX fault");
		return;
	}
	if (!c->laser_on) {
		if (!r->soft_tx_disable) {
			ctl_halt(c, "optics soft TX disable off while the laser is off");
			return;
		}
		if (r->tx_power_uw > c->p.dark_tx_uw &&
		    (!c->laser_on_count || c->now - c->laser_off_at >= ONU_OPTICS_SETTLE_MS))
			ctl_halt(c, "optical TX power measured while the laser is off");
		return;
	}
	if (r->soft_tx_disable) {
		ctl_halt(c, "optics soft TX disable came back on while the laser is on");
		return;
	}
	if (r->tx_power_uw > c->p.tx_power_max_uw)
		ctl_halt(c, "optical TX power above tx_power_max_uw");
}

void onu_ctl_tick(struct onu_ctl *c, const struct onu_readings *r)
{
	enum onu_state s, s0 = c->pp.state;
	bool laser0 = c->laser_on;

	c->now = r->now_ms;
	if (c->halted) {
		/* keep asserting the laser-off state */
		if (r->gpio_valid && !r->txdis_high)
			c->hw->laser(c->hw_priv, false);
		return;
	}

	/* 1. downstream sync */
	if (!r->synced) {
		if (c->synced) {
			c->synced = false;
			c->uo_valid = false;
			c->ebl_valid = false;
			c->sync_losses++;
			ctl_deactivate(c, "downstream sync lost", true);
			onu_ploam_reset(&c->pp);
		}
	} else if (!c->synced) {
		c->synced = true;
		c->uo_valid = false;
		c->ebl_valid = false;
		c->prev_valid = false;
	c->frame_excess_polls = 0;
		ctl_eventf(c, false, "downstream sync acquired");
		onu_ploam_start(&c->pp);
		if (c->halted)
			return;
	}
	/*
	 * The readings were taken before the sync handling above. If it just
	 * changed the state or the laser, they describe the previous state:
	 * check the hardware again at the next poll.
	 */
	if (c->pp.state != s0 || c->laser_on != laser0)
		return;

	/* 2. the hardware must be in the commanded state */
	if (r->gpio_valid) {
		if (!c->laser_on && !r->txdis_high) {
			ctl_halt(c, "TX_DISABLE pin not driven high while the laser is off");
			return;
		}
		if (c->laser_on && r->txdis_high) {
			ctl_halt(c, "TX_DISABLE pin high while the laser should be on");
			return;
		}
	}
	if (r->mac_valid) {
		ctl_check_mac(c, r);
		if (c->halted)
			return;
	}
	if (r->optics_valid) {
		ctl_check_optics(c, r);
		if (c->halted)
			return;
	}

	if (c->standby && !ctl_check_standby(c, r))
		return;

	/* 3. timers */
	/* tx_max_ms 0: no laser time limit */
	if (c->p.tx_max_ms && c->laser_on && c->tx_window_valid &&
	    c->now - c->tx_window_start >= c->p.tx_max_ms) {
		c->watchdog_expiries++;
		ctl_deactivate(c, "TX watchdog expired (tx_max_seconds)", true);
		return;
	}
	s = c->pp.state;
	if ((s == ONU_O3 || s == ONU_O4) && c->now - c->to1_start >= c->p.to1_ms) {
		bool disarm = ++c->to1_count >= c->p.max_to1;

		if (s == ONU_O3)
			ctl_o3_no_onu_id(c);
		ctl_deactivate(c, disarm ? "TO1 expired too often" : "TO1 expired, back to O2",
			       disarm);
		return;
	}
	if (s == ONU_O5 && c->ber_interval_ms && c->now >= c->ber_next) {
		u32 bip = 0;
		int ret = c->hw->read_bip(c->hw_priv, &bip);

		if (!ret || ret == -EOPNOTSUPP)
			onu_ploam_notify_ber(&c->pp, ret ? 0 : bip);
		c->ber_next = c->now + c->ber_interval_ms;
	}
}

/* The OLT's next message takes the ONU a step further: do not keep it waiting. */
bool onu_ctl_hurry(const struct onu_ctl *c)
{
	if (c->halted)
		return false;
	if (c->pp.state == ONU_O3)	/* the OLT knows us only after standby */
		return c->now - c->to1_start < ONU_HURRY_O3_MS;
	return c->standby || c->pp.state == ONU_O4;
}

/*
 * May the log wait? From the O2 -> O3 step until the OLT has kept the ONU for
 * a while every message needs its answer in time, and so does the
 * Upstream_Overhead that ends standby.
 */
bool onu_ctl_log_hold(const struct onu_ctl *c)
{
	if (c->halted)
		return false;
	if (c->standby || c->pp.state == ONU_O3 || c->pp.state == ONU_O4)
		return true;
	return c->pp.state == ONU_O5 && c->now - c->o5_at < ONU_LOG_HOLD_O5_MS;
}

void onu_ctl_shutdown(struct onu_ctl *c)
{
	c->armed = false;
	ctl_laser_off(c, "shutdown");
	c->hw->mpi_tx(c->hw_priv, false);
	c->hw->set_serial(c->hw_priv, NULL);
	c->hw->set_onu_id(c->hw_priv, ONU_ID_UNASSIGNED);
	c->hw->set_activation(c->hw_priv, ONU_O1);
	if (c->pp.state != ONU_O7)
		c->pp.state = ONU_O1;
	onu_memzero(c->sn, sizeof(c->sn));
	onu_memzero(c->passwd, sizeof(c->passwd));
	onu_ploam_clear_identity(&c->pp);
	c->identity_loaded = false;
}
