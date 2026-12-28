// SPDX-License-Identifier: GPL-2.0-only
/*
 * EN7528/EN7523 GPON MAC, RECEIVE-ONLY monitor for the Nokia G-2425G and GX
 * Group MT41P bring-up.
 *
 * This is not a GPON MAC driver. It takes the downstream half of the GPON
 * MAC out of its boot state, holds the activation state machine at O2 and
 * reports what the downstream carries: PHY sync, frame and superframe
 * counters, and the types and counts of the downstream PLOAM messages.
 *
 * Register offsets and the init/reset ordering follow airoha_xpon.c and
 * airoha_xpon.h in github.com/Sirherobrine23/airoha_kernel branch
 * airoha_all, commit 83fc64e197ba81758c38054245335d4d81ea7816
 * (GPL-2.0-only, Matheus Sampaio Queiroga), cross-checked with the
 * register names in gpon/include/en7528-pon-regs.h. The upstream half of
 * that driver (PLOAMu FIFO writes, serial number and ONU-ID registers,
 * ranging/EqD, T-CONTs, burst overhead, OMCI, QDMA datapath) is NOT
 * included: see g2425g_rx_only.h and notes/research/gpon.md "TX-path
 * audit".
 *
 * Interlocks, checked before start and on every poll (halt = activation
 * state back to O1, MBI/MPI stopped, PHY powered off, no restart until the
 * module is reloaded):
 *  - the board's TX_DISABLE pin (1 = laser off; GPIO21 on the Nokia) must be
 *    an output driven high, and on the EN7523 (the MT41P) neither the pin group
 *    "pon" nor the PWM may have it, so that it is still a GPIO;
 *  - the optics controller must report TX disabled (UX3320 A2 0x6e);
 *  - the MAC activation register must stay at O1 or O2;
 *  - the MBI RX/TX and MPI TX stop bits must stay set (only MPI RX, the
 *    downstream path into the MAC, is released);
 *  - the MAC and PHY upstream burst/GEM/frame counters must not move, and
 *    the MAC must not raise its "PLOAMu sent" / "Serial_Number_ONU sent"
 *    interrupt status bits. With mac=0 the PHY's two counters are watched on
 *    the EN7523 only.
 * The MAC block is only touched after the PHY driver has selected GPON in
 * SCU WAN_CONF: with any other WAN mode a MAC register access hangs the
 * bus (seen on the G-2425G, 2026-12-01).
 *
 * On the EN7523 a PHY that does not lock is reset again from here, and only while
 * the optics chip sees light, see rxmon_retry().
 */
#include <linux/debugfs.h>
#include <linux/delay.h>
#include <linux/io.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/optical_frontend.h>
#include <linux/phy/phy-airoha-xpon.h>
#include <linux/phy/phy.h>
#include <linux/platform_device.h>
#include <linux/property.h>
#include <linux/reset.h>
#include <linux/seq_file.h>
#include <linux/unaligned.h>
#include <linux/workqueue.h>

#include "g2425g_rx_only.h"

/* GPON MAC registers, relative to 0x1fb64000 (airoha_xpon.h names). */
#define GPON_ONU_ID			0x000
#define GPON_GBL_CFG			0x004
#define  GBL_CFG_US_FEC_EN		BIT(16)
#define GPON_INT_STATUS			0x008
#define GPON_INT_ENABLE			0x00c
#define  INT_PLOAMD_RECV		BIT(0)
#define  INT_PLOAMU_SEND		BIT(1)
#define  INT_SN_REQ_RECV		BIT(2)
#define  INT_SN_ONU_SEND_O3		BIT(3)
#define  INT_RANGING_REQ_RECV		BIT(4)
#define  INT_SN_ONU_SEND_O4		BIT(5)
#define  INT_UPSTREAM_MASK		(INT_PLOAMU_SEND | INT_SN_ONU_SEND_O3 | \
					 INT_SN_ONU_SEND_O4)
#define GPON_PLOAMd_FIFO_STS		0x058
#define  PLOAMd_FIFO_USED_MASK		0xff
#define GPON_PLOAMd_RDATA		0x05c
#define GPON_PRE_ASSIGNED_DLY		0x0a4
#define GPON_EQD			0x0a8
#define GPON_VENDOR_ID			0x0b0
#define GPON_VS_SN			0x0b4
#define GPON_ACTIVATION_ST		0x0bc
#define  ACTIVATION_MASK		0x7u
#define GPON_MBI_MPI_STOP		0x160
#define  MBI_RX_STOP			BIT(0)
#define  MBI_TX_STOP			BIT(8)
#define  MPI_RX_STOP			BIT(16)
#define  MPI_TX_STOP			BIT(24)
#define  MBI_MPI_STOP_ALL		(MBI_RX_STOP | MBI_TX_STOP | MPI_RX_STOP | MPI_TX_STOP)
/* held set while running: no GEM traffic to/from the frame engine, no upstream */
#define  MBI_MPI_STOP_HELD		(MBI_RX_STOP | MBI_TX_STOP | MPI_TX_STOP)
#define GPON_DBG_RX_GEM_CNT		0x300
#define GPON_DBG_RX_GTC_CNT		0x308
#define GPON_DBG_TX_GEM_CNT		0x30c
#define GPON_DBG_TX_BST_CNT		0x310
#define GPON_DS_SPF_CNT			0x358	/* stock gponDevDumpCsr name, [I] superframe */

#define GPON_ONU_UNASSIGNED		0xff
#define GPON_PLOAM_WORDS		3
#define GPON_PLOAM_BCAST		0xff
#define PLOAM_UPSTREAM_OVERHEAD		0x01
#define PLOAM_PON_ID			0x15
#define PLOAM_EXT_BURST_LENGTH		0x14

/* SCU (0x1fb00000) and GPIO controller (0x1fbf0200), read only here. */
#define SCU_WAN_CONF			0x070
#define  SCU_WAN_MODE_GPON		0
#define GPIO_DATA			0x004
#define GPIO_OE				0x014
#define GPIO_CTRL1			0x020	/* 2 bits per pin, pins 16..31 */
#define  GPIO_CTRL_MASK			3u
#define  GPIO_CTRL_OUTPUT		1u
#define GPIO_PWM			0x068	/* 1 bit per pin, pins 16..31 */
/* EN7523 pin groups (0x1fa20218) */
#define PINMUX_PON			BIT(0)

struct rxmon_board {
	unsigned int txdis_pin;		/* 16..31, 1 = laser off */
	u32 wan_mode_mask;		/* of SCU_WAN_CONF */
	/*
	 * The pin group "pon" holds the pin: needs the "pinmux" reg entry. All
	 * that can take the pin is looked at, and bursts are counted with mac=0.
	 * The PHY's LOS says nothing with that group off: ask the optics chip.
	 */
	bool en7523;
};

#define RXMON_POLL_MS			20

/* mac=0: PHY + optics only, the MAC block is not touched at all. */
static bool mac = true;
module_param(mac, bool, 0444);
MODULE_PARM_DESC(mac, "also start the downstream half of the GPON MAC (held at O2)");
#define RXMON_SLOW_MS			1000
#define RXMON_RETRY_MS			5000	/* as stock */

/*
 * For one test and nothing else: does the router stand the reset of the PHY's receiver?
 * Normally that comes with light only, so with a fibre in the socket, and a freeze then
 * would end in the stock firmware, which can switch the laser on. With this it comes in
 * the dark, and with light never. Not faster than the look for light.
 */
static unsigned int test_dark_pulse_ms;
module_param(test_dark_pulse_ms, uint, 0444);
MODULE_PARM_DESC(test_dark_pulse_ms, "TEST ONLY, EN7523, never with a fibre: reset the PHY's receiver every so many ms (1000 or more) while there is no light; 0 = off (default)");

enum rxmon_onu_state { ONU_O1 = 1, ONU_O2 = 2, ONU_O3 = 3 };

struct rxmon {
	struct device *dev;
	const struct rxmon_board *board;
	void __iomem *mac;
	void __iomem *scu;
	void __iomem *gpio;
	void __iomem *pinmux;		/* EN7523 only */
	struct reset_control *mac_reset;
	struct phy *phy;
	struct optical_frontend *fe;
	struct delayed_work poll;
	struct dentry *debugfs;
	struct mutex lock;		/* everything below */

	bool phy_on, mac_on, halted;
	char halt_reason[96];
	unsigned long next_slow;
	unsigned long next_retry;

	/* downstream */
	bool phy_ready, phy_los, synced, fe_los;
	bool light, dark;		/* the optics chip is sure that there is some; or none */
	enum rxmon_onu_state state;
	bool uo_seen;			/* Upstream_Overhead since last sync */
	unsigned long sync_since;
	u32 sync_gains, sync_losses;
	u32 spf_first, spf_last, gtc_first, gtc_last;
	bool spf_valid;
	u64 frames;
	u32 lof, fec_on;

	/* downstream PLOAM: types and counts only */
	u64 ploam_total, ploam_bcast, ploam_other;
	u32 ploam_type[256];
	bool pon_id_seen;
	u8 pon_id[10];			/* type, 7-byte PON identifier, TX level */
	/* OLT burst parameters (broadcast, not identity): octets 3..12 */
	bool uo_valid, ebl_valid;
	u8 uo[10], ebl[2];

	/* upstream must-stay-zero baselines */
	u32 base_mac_tx_bst, base_mac_tx_gem, base_phy_tx_frames, base_phy_tx_bursts;
	u32 mac_tx_bst, mac_tx_gem, phy_tx_frames, phy_tx_bursts;
	u32 int_seen;

	u32 test_pulses;		/* see test_dark_pulse_ms */
};

static const char *const ploam_names[] = {
	[0x01] = "upstream_overhead",	[0x03] = "assign_onu_id",
	[0x04] = "ranging_time",	[0x05] = "deactivate_onu_id",
	[0x06] = "disable_serial_number", [0x08] = "encrypted_port_id",
	[0x09] = "request_password",	[0x0a] = "assign_alloc_id",
	[0x0b] = "no_message",		[0x0c] = "popup",
	[0x0d] = "request_key",		[0x0e] = "configure_port_id",
	[0x0f] = "pee",			[0x10] = "change_power_level",
	[0x11] = "pst",			[0x12] = "ber_interval",
	[0x13] = "key_switching_time",	[0x14] = "extended_burst_length",
	[0x15] = "pon_id",		[0x16] = "swift_popup",
	[0x17] = "ranging_adjustment",	[0x18] = "sleep_allow",
};

static inline u32 mac_rd(struct rxmon *rx, u32 reg)
{
	return readl(rx->mac + reg);
}

static inline void mac_wr(struct rxmon *rx, u32 reg, u32 val)
{
	writel(val, rx->mac + reg);
}

/* what a read gives that nothing answered, see xpon.h, is not written back */
static void mac_rmw(struct rxmon *rx, u32 reg, u32 clear, u32 set)
{
	u32 val = mac_rd(rx, reg);

	if (val == 0xdeadbeef)
		dev_err_ratelimited(rx->dev, "MAC register %#x does not answer: not written\n", reg);
	else
		mac_wr(rx, reg, (val & ~clear) | set);
}

/*
 * The only way this module changes the activation state. RX-only: O1 and
 * O2 are the only states it can ever write; O3 (Serial_Number state, in
 * which the hardware answers serial-number requests by itself) and beyond
 * are refused.
 */
static int rxmon_set_activation(struct rxmon *rx, u32 state)
{
	if (state != ONU_O1 && state != ONU_O2)
		return g2425g_tx_refused(rx->dev, "GPON activation state beyond O2");
	mac_wr(rx, GPON_ACTIVATION_ST, state);
	return 0;
}

/* Is the TX_DISABLE pin in the hands of the PON block instead of the GPIOs? */
static bool rxmon_pon_group_on(struct rxmon *rx)
{
	return rx->pinmux && (readl(rx->pinmux) & PINMUX_PON);
}

/* Laser-off interlock on the board TX_DISABLE line: output, driven high. */
static bool rxmon_txdis_asserted(struct rxmon *rx)
{
	unsigned int pin = rx->board->txdis_pin;
	u32 ctrl = (readl(rx->gpio + GPIO_CTRL1) >> (2 * (pin - 16))) & GPIO_CTRL_MASK;
	u32 oe = readl(rx->gpio + GPIO_OE);
	u32 data = readl(rx->gpio + GPIO_DATA);

	if (rx->board->en7523 &&
	    (rxmon_pon_group_on(rx) || ctrl != GPIO_CTRL_OUTPUT ||
	     (readl(rx->gpio + GPIO_PWM) & BIT(pin - 16))))
		return false;
	return (ctrl & GPIO_CTRL_OUTPUT) && (oe & BIT(pin)) && (data & BIT(pin));
}

static int rxmon_fe_check(struct rxmon *rx)
{
	struct optical_frontend_state st = {};
	int ret;

	ret = optical_frontend_get_state(rx->fe, &st);
	if (ret)
		return ret;
	if (!(st.valid & OPTICAL_FRONTEND_STATE_F_TX_ENABLED) || st.tx_enabled)
		return -EIO;
	rx->fe_los = st.rx_los;
	/* the EN7571 cannot tell before its receiver is on */
	rx->light = (st.valid & OPTICAL_FRONTEND_STATE_F_RX_LOS) && !st.rx_los;
	rx->dark = (st.valid & OPTICAL_FRONTEND_STATE_F_RX_LOS) && st.rx_los;
	return 0;
}

static void rxmon_read_tx_counters(struct rxmon *rx)
{
	if (rx->mac_on) {
		rx->mac_tx_bst = mac_rd(rx, GPON_DBG_TX_BST_CNT);
		rx->mac_tx_gem = mac_rd(rx, GPON_DBG_TX_GEM_CNT);
	}
	if (airoha_xpon_phy_get_gpon_tx_counters(rx->phy, &rx->phy_tx_frames,
						 &rx->phy_tx_bursts)) {
		rx->phy_tx_frames = rx->base_phy_tx_frames;
		rx->phy_tx_bursts = rx->base_phy_tx_bursts;
	}
}

/* From here on the PHY's counters must not move. This also switches them on. */
static void rxmon_base_phy_tx(struct rxmon *rx)
{
	if (airoha_xpon_phy_get_gpon_tx_counters(rx->phy, &rx->base_phy_tx_frames,
						 &rx->base_phy_tx_bursts))
		rx->base_phy_tx_frames = rx->base_phy_tx_bursts = 0;
}

/* Caller holds rx->lock. Stops everything; never restarts. */
static void rxmon_halt(struct rxmon *rx, const char *why)
{
	if (rx->halted)
		return;
	rx->halted = true;
	strscpy(rx->halt_reason, why, sizeof(rx->halt_reason));
	dev_crit(rx->dev, "RX-only interlock: %s; MAC back to O1, PHY off\n", why);
	if (rx->mac_on) {
		rxmon_set_activation(rx, ONU_O1);
		mac_rmw(rx, GPON_MBI_MPI_STOP, 0, MBI_MPI_STOP_ALL);
		mac_wr(rx, GPON_INT_ENABLE, 0);
		rx->mac_on = false;
	}
	if (rx->phy_on) {
		phy_power_off(rx->phy);
		rx->phy_on = false;
	}
	rx->state = ONU_O1;
	rx->synced = false;
}

/* Caller holds rx->lock. Returns false after a halt. */
static bool rxmon_interlocks(struct rxmon *rx, bool slow)
{
	u32 act, st;

	if (!rxmon_txdis_asserted(rx)) {
		char why[sizeof(rx->halt_reason)];

		snprintf(why, sizeof(why), "GPIO%u TX_DISABLE is not an output driven high%s",
			 rx->board->txdis_pin,
			 rxmon_pon_group_on(rx) ? " (pin group \"pon\" is on)" : "");
		rxmon_halt(rx, why);
		return false;
	}
	if (slow && rx->fe) {
		int ret = rxmon_fe_check(rx);

		if (ret) {
			rxmon_halt(rx, ret == -EIO ? "optics report TX enabled" :
				   "optics state unreadable");
			return false;
		}
	}
	if (!rx->mac_on && !rx->board->en7523)
		return true;

	if (rx->mac_on) {
		if ((mac_rd(rx, GPON_MBI_MPI_STOP) & MBI_MPI_STOP_HELD) != MBI_MPI_STOP_HELD) {
			rxmon_halt(rx, "an MBI or MPI TX stop bit was cleared");
			return false;
		}
		act = mac_rd(rx, GPON_ACTIVATION_ST) & ACTIVATION_MASK;
		if (act != ONU_O1 && act != ONU_O2) {
			rxmon_halt(rx, "MAC activation state left O1/O2");
			return false;
		}
		st = mac_rd(rx, GPON_INT_STATUS);
		rx->int_seen |= st;
		if (st & INT_UPSTREAM_MASK) {
			rxmon_halt(rx, "MAC raised an upstream-sent status bit");
			return false;
		}
	}
	rxmon_read_tx_counters(rx);
	if (rx->mac_tx_bst != rx->base_mac_tx_bst ||
	    rx->mac_tx_gem != rx->base_mac_tx_gem ||
	    rx->phy_tx_frames != rx->base_phy_tx_frames ||
	    rx->phy_tx_bursts != rx->base_phy_tx_bursts) {
		rxmon_halt(rx, "an upstream burst/frame counter moved");
		return false;
	}
	return true;
}

static void rxmon_ploam(struct rxmon *rx, const u32 w[GPON_PLOAM_WORDS])
{
	u8 onu = w[0] >> 24, type = (w[0] >> 16) & 0xff;

	rx->ploam_total++;
	rx->ploam_type[type]++;
	if (onu == GPON_PLOAM_BCAST)
		rx->ploam_bcast++;
	else
		rx->ploam_other++;

	if (onu != GPON_PLOAM_BCAST)
		return;
	if (type == PLOAM_UPSTREAM_OVERHEAD && rx->synced && !rx->uo_seen) {
		rx->uo_seen = true;
		dev_info(rx->dev,
			 "Upstream_Overhead received: a normal ONU would enter O3 now; held at O2 (RX-only)\n");
	}
	/* G.984.3 9.2.3.1: guard, preamble type 1/2 bits, type 3 pattern,
	   delimiter, options, pre-assigned delay */
	if (type == PLOAM_UPSTREAM_OVERHEAD) {
		rx->uo[0] = w[0] >> 8;
		rx->uo[1] = w[0];
		put_unaligned_be32(w[1], rx->uo + 2);
		put_unaligned_be32(w[2], rx->uo + 6);
		rx->uo_valid = true;
	}
	/* 9.2.3.20: type 3 preamble bytes, pre-ranged and ranged */
	if (type == PLOAM_EXT_BURST_LENGTH) {
		rx->ebl[0] = w[0] >> 8;
		rx->ebl[1] = w[0];
		rx->ebl_valid = true;
	}
	if (type == PLOAM_PON_ID) {
		/* bytes 2..11 of the message: PON-ID type, identifier, TX level */
		rx->pon_id[0] = w[0] >> 8;
		rx->pon_id[1] = w[0];
		put_unaligned_be32(w[1], rx->pon_id + 2);
		put_unaligned_be32(w[2], rx->pon_id + 6);
		rx->pon_id_seen = true;
	}
}

static void rxmon_drain_ploam(struct rxmon *rx)
{
	int budget = 64;

	if (!rx->mac_on)
		return;
	while (budget--) {
		u32 w[GPON_PLOAM_WORDS];

		if ((mac_rd(rx, GPON_PLOAMd_FIFO_STS) & PLOAMd_FIFO_USED_MASK) <
		    GPON_PLOAM_WORDS)
			break;
		w[0] = mac_rd(rx, GPON_PLOAMd_RDATA);
		w[1] = mac_rd(rx, GPON_PLOAMd_RDATA);
		w[2] = mac_rd(rx, GPON_PLOAMd_RDATA);
		rxmon_ploam(rx, w);
	}
}

static void rxmon_update_link(struct rxmon *rx, bool slow)
{
	bool ready = false, los = true, was = rx->synced;
	struct airoha_xpon_phy_gpon_rx_counters c;

	if (airoha_xpon_phy_get_link_state(rx->phy, &ready, &los))
		ready = false;
	rx->phy_ready = ready;
	rx->phy_los = los;
	rx->synced = ready && !los;

	if (rx->synced && !was) {
		rx->sync_gains++;
		rx->sync_since = jiffies;
		rx->uo_seen = false;
		dev_info(rx->dev, "downstream sync acquired (O1 -> O2)\n");
	} else if (!rx->synced && was) {
		rx->sync_losses++;
		rx->uo_seen = false;
		dev_info(rx->dev, "downstream sync lost (-> O1)\n");
	}
	rx->state = !rx->synced ? ONU_O1 : rx->uo_seen ? ONU_O3 : ONU_O2;

	if (slow && rx->mac_on) {
		u32 spf = mac_rd(rx, GPON_DS_SPF_CNT);

		if (!rx->spf_valid) {
			rx->spf_first = spf;
			rx->gtc_first = mac_rd(rx, GPON_DBG_RX_GTC_CNT);
			rx->spf_valid = true;
		}
		rx->spf_last = spf;
		rx->gtc_last = mac_rd(rx, GPON_DBG_RX_GTC_CNT);
	}
	if (slow && (rx->light || !rx->board->en7523) &&
	    !airoha_xpon_phy_get_gpon_rx_counters(rx->phy, &c)) {
		rx->frames = c.frames;
		rx->lof = c.lof;
	}
}

/*
 * EN7523: light, and the PHY does not get ready: reset its receiver again every 5 s,
 * as stock does. Without light nothing is done to the PHY. When a fibre comes, the
 * next slow poll sees its light, and the PHY has 5 s to lock by itself first.
 *
 * It is done here, and not in the PHY's own work, because rx->lock also keeps the
 * MAC's registers from being read during the reset. Whether the MAC needs the PHY's
 * clock for that is not known.
 *
 * With test_dark_pulse_ms the same, but in the dark only.
 */
static void rxmon_retry(struct rxmon *rx)
{
	if (!rx->board->en7523)
		return;
	if ((test_dark_pulse_ms ? rx->dark : rx->light) && !rx->phy_ready) {
		if (!time_after_eq(jiffies, rx->next_retry))
			return;
		if (airoha_xpon_phy_retry_rx(rx->phy) > 0)
			rx->test_pulses++;
	}
	rx->next_retry = jiffies + msecs_to_jiffies(test_dark_pulse_ms ?: RXMON_RETRY_MS);
}

static void rxmon_poll(struct work_struct *work)
{
	struct rxmon *rx = container_of(to_delayed_work(work), struct rxmon, poll);
	bool slow;

	mutex_lock(&rx->lock);
	slow = time_after_eq(jiffies, rx->next_slow);
	if (slow)
		rx->next_slow = jiffies + msecs_to_jiffies(RXMON_SLOW_MS);
	if (!rx->halted && rxmon_interlocks(rx, slow)) {
		rxmon_update_link(rx, slow);
		rxmon_drain_ploam(rx);
		rxmon_retry(rx);
	}
	mutex_unlock(&rx->lock);

	if (!rx->halted)
		schedule_delayed_work(&rx->poll, msecs_to_jiffies(RXMON_POLL_MS));
}

/* Downstream-only MAC setup. Caller holds rx->lock. */
static int rxmon_mac_start(struct rxmon *rx)
{
	u32 wan = readl(rx->scu + SCU_WAN_CONF);
	u32 i;
	int ret;

	if ((wan & rx->board->wan_mode_mask) != SCU_WAN_MODE_GPON) {
		dev_err(rx->dev, "WAN_CONF %#x is not GPON: MAC left alone (access would hang)\n",
			wan);
		return -EIO;
	}

	/* EN7523: nothing else has reset the block since power-on. 1 us, as stock. */
	if (rx->mac_reset) {
		ret = reset_control_assert(rx->mac_reset);
		udelay(1);
		ret = reset_control_deassert(rx->mac_reset) ?: ret;
		if (ret)
			return ret;
	}

	/* No GEM traffic towards the frame engine in either direction. */
	mac_rmw(rx, GPON_MBI_MPI_STOP, 0, MBI_MPI_STOP_ALL);
	mac_wr(rx, GPON_INT_ENABLE, 0);
	rx->int_seen = mac_rd(rx, GPON_INT_STATUS);
	mac_wr(rx, GPON_INT_STATUS, ~0U);	/* W1C */

	/* Activation context as after a reset; no identity at all. */
	mac_rmw(rx, GPON_GBL_CFG, GBL_CFG_US_FEC_EN, 0);
	mac_wr(rx, GPON_ONU_ID, GPON_ONU_UNASSIGNED);
	mac_wr(rx, GPON_VENDOR_ID, 0);
	mac_wr(rx, GPON_VS_SN, 0);
	mac_wr(rx, GPON_PRE_ASSIGNED_DLY, 0);
	mac_wr(rx, GPON_EQD, 0);
	rxmon_set_activation(rx, ONU_O1);

	/* PHY formatter disabled, as the vendor O2 transition does. */
	airoha_xpon_phy_set_gpon_oper_state(rx->phy, AIROHA_XPON_PHY_GPON_OPER_DISABLED);

	rx->base_mac_tx_bst = mac_rd(rx, GPON_DBG_TX_BST_CNT);
	rx->base_mac_tx_gem = mac_rd(rx, GPON_DBG_TX_GEM_CNT);
	rxmon_base_phy_tx(rx);

	/* Drop whatever the FIFO collected before we looked. */
	for (i = 0; i < 256 && (mac_rd(rx, GPON_PLOAMd_FIFO_STS) & PLOAMd_FIFO_USED_MASK); i++)
		mac_rd(rx, GPON_PLOAMd_RDATA);

	/*
	 * Release MPI RX only: on the EN7528 it gates the PHY -> MAC downstream
	 * path, and with it stopped the MAC counts frames but decodes nothing
	 * (no PLOAMd, superframe counter frozen; seen 2026-12-05). MBI RX/TX
	 * and MPI TX stay stopped (interlock above).
	 */
	mac_rmw(rx, GPON_MBI_MPI_STOP, MPI_RX_STOP, MBI_MPI_STOP_HELD);

	rxmon_set_activation(rx, ONU_O2);
	rx->mac_on = true;
	dev_info(rx->dev,
		 "MAC downstream started, held at O2: mbi/mpi=%#x activation=%u int_status_at_start=%#x tx_bst=%u tx_gem=%u phy_tx_bursts=%u\n",
		 mac_rd(rx, GPON_MBI_MPI_STOP),
		 mac_rd(rx, GPON_ACTIVATION_ST) & ACTIVATION_MASK, rx->int_seen,
		 rx->base_mac_tx_bst, rx->base_mac_tx_gem, rx->base_phy_tx_bursts);
	return 0;
}

static const char *const state_names[] = { "?", "O1", "O2", "O3" };

static ssize_t status_show(struct device *dev, struct device_attribute *attr,
			   char *buf)
{
	struct rxmon *rx = dev_get_drvdata(dev);
	int len, t;

	mutex_lock(&rx->lock);
	len = sysfs_emit(buf,
		"driver=gpon-rxmon " G2425G_GPON_VERSION "\n"
		"build=" G2425G_GPON_BUILD "\n"
		"laser=off (RX-only build)\n"
		"tx_disable_gpio=%s\n"
		"halted=%u\n"
		"halt_reason=%s\n"
		"phy_powered=%u\n"
		"phy_ready=%u\n"
		"phy_los=%u\n"
		"optics_rx_los=%u\n"
		"sync=%u\n"
		"sync_seconds=%lu\n"
		"sync_gains=%u\n"
		"sync_losses=%u\n"
		"onu_state=%s\n"
		"mac_state=%s\n"
		"upstream_overhead_seen=%u\n"
		"ds_frames=%llu\n"
		"ds_lof=%u\n"
		"ds_superframe=%u\n"
		"ds_superframe_delta=%u\n"
		"ds_gtc_delta=%u\n"
		"ploam_total=%llu\n"
		"ploam_broadcast=%llu\n"
		"ploam_other_onu=%llu\n"
		"pon_id_seen=%u\n"
		"us_mac_bursts=%u\n"
		"us_mac_gem=%u\n"
		"us_phy_frames=%u\n"
		"us_phy_bursts=%u\n"
		"mac_int_seen=0x%08x\n",
		rxmon_txdis_asserted(rx) ? "asserted" : "NOT-ASSERTED",
		rx->halted, rx->halted ? rx->halt_reason : "",
		rx->phy_on, rx->phy_ready, rx->phy_los, rx->fe_los, rx->synced,
		rx->synced ? (jiffies - rx->sync_since) / HZ : 0,
		rx->sync_gains, rx->sync_losses,
		state_names[rx->state],
		rx->mac_on ? state_names[mac_rd(rx, GPON_ACTIVATION_ST) & 3] : "off",
		rx->uo_seen, rx->frames, rx->lof,
		rx->spf_last, rx->spf_last - rx->spf_first,
		rx->gtc_last - rx->gtc_first,
		rx->ploam_total, rx->ploam_bcast, rx->ploam_other, rx->pon_id_seen,
		rx->mac_tx_bst - rx->base_mac_tx_bst,
		rx->mac_tx_gem - rx->base_mac_tx_gem,
		rx->phy_tx_frames - rx->base_phy_tx_frames,
		rx->phy_tx_bursts - rx->base_phy_tx_bursts,
		rx->int_seen);
	if (test_dark_pulse_ms)
		len += sysfs_emit_at(buf, len, "test_dark_pulses=%u\n", rx->test_pulses);
	/* OLT burst parameters, G.984.3 9.2.3.1 / 9.2.3.20 (not identity) */
	if (rx->uo_valid)
		len += sysfs_emit_at(buf, len,
			"uo_guard_bits=%u\nuo_preamble_t1_bits=%u\nuo_preamble_t2_bits=%u\n"
			"uo_preamble_t3_pattern=0x%02x\nuo_delimiter=0x%02x%02x%02x\n"
			"uo_options=0x%02x\nuo_pre_eqd_mode=%u\nuo_sn_mask=%u\nuo_extra_sn=%u\nuo_power_level=%u\n"
			"uo_pre_assigned_delay=%u\n",
			rx->uo[0], rx->uo[1], rx->uo[2], rx->uo[3], rx->uo[4], rx->uo[5], rx->uo[6],
			rx->uo[7], !!(rx->uo[7] & BIT(5)), !!(rx->uo[7] & BIT(4)), (rx->uo[7] >> 2) & 0x3, rx->uo[7] & 0x3,
			get_unaligned_be16(rx->uo + 8));
	if (rx->ebl_valid)
		len += sysfs_emit_at(buf, len, "ebl_t3_preranged_bytes=%u\nebl_t3_ranged_bytes=%u\n",
				     rx->ebl[0], rx->ebl[1]);
	for (t = 0; t < 256; t++) {
		if (!rx->ploam_type[t])
			continue;
		if (t < ARRAY_SIZE(ploam_names) && ploam_names[t])
			len += sysfs_emit_at(buf, len, "ploam_%s=%u\n",
					     ploam_names[t], rx->ploam_type[t]);
		else
			len += sysfs_emit_at(buf, len, "ploam_type_0x%02x=%u\n",
					     t, rx->ploam_type[t]);
	}
	mutex_unlock(&rx->lock);
	return len;
}
static DEVICE_ATTR_RO(status);

static struct attribute *rxmon_attrs[] = {
	&dev_attr_status.attr,
	NULL,
};
ATTRIBUTE_GROUPS(rxmon);

/* Root-only: the PON-ID broadcast identifies the OLT port. Not for git. */
static int rxmon_pon_id_show(struct seq_file *s, void *unused)
{
	struct rxmon *rx = s->private;

	mutex_lock(&rx->lock);
	if (rx->pon_id_seen)
		seq_printf(s, "type=0x%02x id=%7phN tx_level=0x%02x%02x\n",
			   rx->pon_id[0], rx->pon_id + 1, rx->pon_id[8],
			   rx->pon_id[9]);
	else
		seq_puts(s, "none\n");
	mutex_unlock(&rx->lock);
	return 0;
}
DEFINE_SHOW_ATTRIBUTE(rxmon_pon_id);

/*
 * Root-only, read-only: the named MAC registers (stock gponDevDumpCsr list),
 * for finding out how the downstream PLOAM path reports. FIFO data ports
 * (PLOAMd read data, sniffer info FIFO) and the MIB/table access windows
 * are left out: reading those consumes data or has side effects. The
 * identity registers (vendor ID, serial number) are not printed.
 */
static const u16 rxmon_dump_regs[] = {
	0x000, 0x004, 0x008, 0x00c, 0x048, 0x050, 0x058, 0x060, 0x090, 0x094,
	0x098, 0x09c, 0x0a0, 0x0a4, 0x0a8, 0x0ac, 0x0b8, 0x0bc, 0x160, 0x200,
	0x204, 0x208, 0x20c, 0x220, 0x224, 0x228, 0x22c, 0x230, 0x234, 0x250,
	0x260, 0x264, 0x300, 0x304, 0x308, 0x30c, 0x310, 0x330, 0x334, 0x338,
	0x350, 0x354, 0x358, 0x35c, 0x360, 0x364, 0x368, 0x3a0, 0x3c0, 0x3c4,
};

static int rxmon_regs_show(struct seq_file *s, void *unused)
{
	struct rxmon *rx = s->private;
	int i;

	mutex_lock(&rx->lock);
	if (!rx->mac_on || rx->halted)
		seq_puts(s, "MAC not running\n");
	else
		for (i = 0; i < ARRAY_SIZE(rxmon_dump_regs); i++)
			seq_printf(s, "0x%03x=0x%08x\n", rxmon_dump_regs[i],
				   mac_rd(rx, rxmon_dump_regs[i]));
	mutex_unlock(&rx->lock);
	return 0;
}
DEFINE_SHOW_ATTRIBUTE(rxmon_regs);

/*
 * Root-only bring-up probe: pop one 3-word message from the PLOAMd FIFO and
 * report the FIFO status before and after, and the message's ONU-ID and
 * type. The payload is not printed (Assign_ONU-ID carries other ONUs'
 * serial numbers). Reading consumes the message; the poll loop does not
 * see it.
 */
static int rxmon_ploam_probe_show(struct seq_file *s, void *unused)
{
	struct rxmon *rx = s->private;
	u32 st0, st1, w0;

	mutex_lock(&rx->lock);
	if (!rx->mac_on || rx->halted) {
		seq_puts(s, "MAC not running\n");
	} else {
		st0 = mac_rd(rx, GPON_PLOAMd_FIFO_STS);
		w0 = mac_rd(rx, GPON_PLOAMd_RDATA);
		mac_rd(rx, GPON_PLOAMd_RDATA);
		mac_rd(rx, GPON_PLOAMd_RDATA);
		st1 = mac_rd(rx, GPON_PLOAMd_FIFO_STS);
		seq_printf(s, "sts_before=0x%08x sts_after=0x%08x onu=0x%02x type=0x%02x int=0x%08x\n",
			   st0, st1, w0 >> 24, (w0 >> 16) & 0xff, mac_rd(rx, GPON_INT_STATUS));
	}
	mutex_unlock(&rx->lock);
	return 0;
}
DEFINE_SHOW_ATTRIBUTE(rxmon_ploam_probe);

static void rxmon_stop(void *data)
{
	struct rxmon *rx = data;

	cancel_delayed_work_sync(&rx->poll);
	mutex_lock(&rx->lock);
	debugfs_remove_recursive(rx->debugfs);
	if (rx->mac_on) {
		rxmon_set_activation(rx, ONU_O1);
		mac_rmw(rx, GPON_MBI_MPI_STOP, 0, MBI_MPI_STOP_ALL);
		rx->mac_on = false;
	}
	if (rx->phy_on) {
		phy_power_off(rx->phy);
		rx->phy_on = false;
	}
	phy_exit(rx->phy);
	mutex_unlock(&rx->lock);
}

static void __iomem *rxmon_map(struct platform_device *pdev, const char *name)
{
	struct resource *res = platform_get_resource_byname(pdev, IORESOURCE_MEM, name);

	if (!res)
		return IOMEM_ERR_PTR(-EINVAL);
	/* SCU and GPIO pages belong to other drivers: map, do not claim. */
	if (strcmp(name, "mac"))
		return devm_ioremap(&pdev->dev, res->start, resource_size(res)) ?:
		       IOMEM_ERR_PTR(-ENOMEM);
	return devm_ioremap_resource(&pdev->dev, res);
}

static int rxmon_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct rxmon *rx;
	int ret;

	rx = devm_kzalloc(dev, sizeof(*rx), GFP_KERNEL);
	if (!rx)
		return -ENOMEM;
	rx->dev = dev;
	rx->board = device_get_match_data(dev);
	if (!rx->board)
		return -ENODEV;
	if (test_dark_pulse_ms && (!rx->board->en7523 || test_dark_pulse_ms < RXMON_SLOW_MS))
		return dev_err_probe(dev, -EINVAL, "test_dark_pulse_ms: refusing, EN7523 only and %u or more\n",
				     RXMON_SLOW_MS);
	rx->state = ONU_O1;
	mutex_init(&rx->lock);
	INIT_DELAYED_WORK(&rx->poll, rxmon_poll);
	platform_set_drvdata(pdev, rx);

	rx->mac = rxmon_map(pdev, "mac");
	if (IS_ERR(rx->mac))
		return dev_err_probe(dev, PTR_ERR(rx->mac), "mac\n");
	rx->scu = rxmon_map(pdev, "scu");
	if (IS_ERR(rx->scu))
		return dev_err_probe(dev, PTR_ERR(rx->scu), "scu\n");
	rx->gpio = rxmon_map(pdev, "gpio");
	if (IS_ERR(rx->gpio))
		return dev_err_probe(dev, PTR_ERR(rx->gpio), "gpio\n");
	if (rx->board->en7523) {
		rx->pinmux = rxmon_map(pdev, "pinmux");
		if (IS_ERR(rx->pinmux))
			return dev_err_probe(dev, PTR_ERR(rx->pinmux), "pinmux\n");
	}
	rx->mac_reset = devm_reset_control_get_optional_exclusive(dev, "mac");
	if (IS_ERR(rx->mac_reset))
		return dev_err_probe(dev, PTR_ERR(rx->mac_reset), "mac reset\n");

	rx->phy = devm_phy_get(dev, "xpon");
	if (IS_ERR(rx->phy))
		return dev_err_probe(dev, PTR_ERR(rx->phy), "no xPON PHY\n");

	if (of_property_present(dev->of_node, "optical-frontends")) {
		rx->fe = devm_optical_frontend_get_optional(dev, NULL);
		if (IS_ERR_OR_NULL(rx->fe))
			return dev_err_probe(dev, rx->fe ? PTR_ERR(rx->fe) : -EPROBE_DEFER,
					     "optics frontend not available\n");
	}

	/* Interlocks before anything is switched on. */
	if (!rxmon_txdis_asserted(rx))
		return dev_err_probe(dev, -EPERM,
				     "GPIO%u TX_DISABLE is not driven high%s: refusing to start\n",
				     rx->board->txdis_pin,
				     rxmon_pon_group_on(rx) ? " (pin group \"pon\" is on)" : "");
	if (rx->fe) {
		ret = rxmon_fe_check(rx);
		if (ret)
			return dev_err_probe(dev, -EPERM,
					     "optics do not report TX disabled (%d): refusing to start\n",
					     ret);
	}

	ret = phy_init(rx->phy);
	if (ret)
		return dev_err_probe(dev, ret, "PHY init\n");
	ret = devm_add_action_or_reset(dev, rxmon_stop, rx);
	if (ret)
		return ret;
	ret = phy_set_mode_ext(rx->phy, PHY_MODE_ETHERNET, AIROHA_XPON_PHY_SUBMODE_GPON);
	if (ret)
		return dev_err_probe(dev, ret, "PHY GPON mode\n");

	mutex_lock(&rx->lock);
	ret = phy_power_on(rx->phy);
	if (!ret) {
		rx->phy_on = true;
		if (mac)
			ret = rxmon_mac_start(rx);
		else if (rx->board->en7523)
			rxmon_base_phy_tx(rx);
	}
	mutex_unlock(&rx->lock);
	if (ret)
		return dev_err_probe(dev, ret, "start\n");

	rx->debugfs = debugfs_create_dir("gpon-rxmon", NULL);
	debugfs_create_file("pon_id", 0400, rx->debugfs, rx, &rxmon_pon_id_fops);
	debugfs_create_file("regs", 0400, rx->debugfs, rx, &rxmon_regs_fops);
	debugfs_create_file("ploam_probe", 0400, rx->debugfs, rx, &rxmon_ploam_probe_fops);

	rx->next_slow = jiffies;
	rx->next_retry = jiffies + msecs_to_jiffies(test_dark_pulse_ms ?: RXMON_RETRY_MS);
	if (test_dark_pulse_ms)
		dev_warn(dev, "TEST, never with a fibre: the PHY's receiver is reset every %u ms in the dark\n",
			 test_dark_pulse_ms);
	schedule_delayed_work(&rx->poll, 0);
	dev_info(dev, G2425G_GPON_BUILD " GPON monitor running (%s); laser held off by GPIO%u%s\n",
		 mac ? "PHY + MAC" : "PHY only", rx->board->txdis_pin,
		 rx->fe ? ", optics confirm TX disabled" : "");
	return 0;
}

static const struct rxmon_board rxmon_g2425g = {
	.txdis_pin = 21,
	.wan_mode_mask = GENMASK(2, 0),
};

static const struct rxmon_board rxmon_mt41p = {
	.txdis_pin = 16,
	.wan_mode_mask = GENMASK(7, 0),
	.en7523 = true,
};

static const struct of_device_id rxmon_of_match[] = {
	{ .compatible = "nokia,g2425g-gpon-rxmon", .data = &rxmon_g2425g },
	{ .compatible = "gxgroup,mt41p-gpon-rxmon", .data = &rxmon_mt41p },
	{ }
};
MODULE_DEVICE_TABLE(of, rxmon_of_match);

static struct platform_driver rxmon_driver = {
	.probe = rxmon_probe,
	.driver = {
		.name = "gpon-rxmon",
		.of_match_table = rxmon_of_match,
		.dev_groups = rxmon_groups,
	},
};
module_platform_driver(rxmon_driver);

MODULE_DESCRIPTION("EN7528 GPON MAC receive-only monitor (Nokia G-2425G bring-up)");
MODULE_VERSION(G2425G_GPON_VERSION);
MODULE_LICENSE("GPL");
