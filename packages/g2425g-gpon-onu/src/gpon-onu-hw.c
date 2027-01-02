// SPDX-License-Identifier: GPL-2.0-only
/*
 * EN7528 GPON MAC, TRANSMIT-CAPABLE ONU for the Nokia G-2425G (gpon-onu.ko).
 *
 * Hardware glue for the G.984.3 engine (onu-ploam.c) and the laser safety
 * controller (onu-ctl.c). The register layout, the MAC preparation for
 * EN7528, the Serial_Number_ONU registers, the PLOAMu FIFO, burst overhead,
 * type 3 preamble, EqD (byte part in the MAC, bit part in the PHY), the O5
 * EqD adjustment, OMCC T-CONT/GEM/OMCI-ID programming and the AES shadow
 * key load follow drivers/net/ethernet/airoha/airoha_xpon.{c,h} in
 * github.com/Sirherobrine23/airoha_kernel branch airoha_all, commit
 * 83fc64e197ba81758c38054245335d4d81ea7816 (GPL-2.0-only, Matheus Sampaio
 * Queiroga). The downstream bring-up (WAN_CONF check, MPI RX release) is
 * that of gpon-rxmon.c in package g2425g-gpon.
 *
 * Differences from the reference driver, all on the safety side:
 *  - no IRQ: the MAC interrupt reaches the CPU only through QDMA_WAN on the
 *    EN7528; this module polls every jiffy (10 ms);
 *  - the laser (the board's transmit-disable pin, GPIO21 on the G-2425G,
 *    and the optics chip's own gate) is switched only through
 *    onu-ctl.c's gates (arm, sync, Upstream_Overhead, identity, calibrated
 *    optics, dark test/check), never by the PHY;
 *  - GPIO21: the board DT hogs it high ("pon-tx-disable"). At probe this
 *    module checks the hog is there and the line is driven high, releases
 *    the hog and requests the line itself, driven high (the level never
 *    changes: the pin keeps its output latch, and the pinctrl driver
 *    latches the level before enabling the output, kernel patch 103). At
 *    unload the line is driven high and requested again as
 *    "pon-tx-disable" and left requested, so nothing else can take it;
 *  - MBI (MAC <-> frame engine) stays stopped until O5, MPI TX only while
 *    the laser is on.
 *
 * Datapath in O5 (econet-eth patch 112, PON client API): QDMA1 carries the
 * GEM frames. The OMCC GEM port goes to kmod-g2425g-omci (omcid); the data
 * GEM ports and VLAN rules omcid commits are applied on "pon0", the router
 * side of the provider's service. Data Alloc-IDs take MAC T-CONT slots
 * 1..15 (the slot is the QDMA upstream channel); Encrypted_Port-ID sets the
 * per-GEM AES flag.
 *
 * The serial number and PLOAM password are never printed, logged or
 * exposed; sysfs shows only identity_source and identity_loaded.
 */
#include <linux/bitfield.h>
#include <linux/ctype.h>
#include <linux/delay.h>
#include <linux/gpio/consumer.h>
#include <linux/gpio/driver.h>
#include <linux/gpio/machine.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/jiffies.h>
#include <linux/module.h>
#include <linux/mtd/mtd.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/phy/phy-airoha-xpon.h>
#include <linux/phy/phy.h>
#include <linux/platform_device.h>
#include <linux/random.h>
#include <linux/etherdevice.h>
#include <linux/if_vlan.h>
#include <linux/netdevice.h>
#include <linux/rcupdate.h>
#include <linux/sched/clock.h>
#include <linux/skbuff.h>
#include <linux/slab.h>
#include <linux/workqueue.h>

#include "g2425g_omci_uapi.h"
#include "g2425g_onu.h"
#include "onu-ctl.h"
#include "onu-identity.h"
#include "onu-phy-extra.h"
#include "onu-timing.h"
#include "onu-vlan.h"
#include "onu-optics.h"

/* GPON MAC registers, relative to 0x1fb64000 (airoha_xpon.h names) */
#define GPON_ONU_ID			0x000
#define  ONU_ID_VLD			BIT(15)
#define  ONU_ID_MASK			0xff
#define GPON_GBL_CFG			0x004
#define  GBL_CFG_US_FEC_EN		BIT(16)
#define GPON_INT_STATUS			0x008
#define GPON_INT_ENABLE			0x00c
#define GPON_TCONT_ID_0_1		0x020
#define  TCONT_ID_MASK			0x0fff
#define  TCONT0_VALID			BIT(15)
#define GPON_GEM_PORT_CFG		0x040
#define  GEM_CMD_WRITE			BIT(31)
#define  GEM_VALID			BIT(16)
#define  GEM_ENCRYPT			BIT(17)
#define GPON_GEM_PORT_STS		0x044
#define  GEM_CMD_DONE			BIT(31)
#define  GEM_STS_VALID			BIT(0)
#define GPON_OMCI_ID			0x048
#define  OMCI_PORT_VLD			BIT(16)
#define  OMCI_GPID_MASK			0xfff
#define GPON_PLOAMu_FIFO_STS		0x050
#define  PLOAMu_FIFO_AVAIL_MASK		0xff
#define GPON_PLOAMu_WDATA		0x054
#define GPON_PLOAMd_FIFO_STS		0x058
#define  PLOAMd_FIFO_USED_MASK		0xff
#define GPON_PLOAMd_RDATA		0x05c
#define GPON_AES_CFG			0x060
#define  AES_KEY_SWITCH_CNT_MASK	0x3fffffff
#define GPON_AES_SHADOW_KEY0		0x074
#define GPON_PLOu_GUARD_BIT		0x094
#define GPON_PLOu_PRMBL_TYPE1_2		0x098
#define GPON_PLOu_PRMBL_TYPE3		0x09c
#define GPON_PRE_ASSIGNED_DLY		0x0a4
#define  PRE_DLY_EN			BIT(31)
#define  PRE_DLY_MASK			0xffff
#define GPON_EQD			0x0a8
#define GPON_RSP_TIME			0x0ac
#define  GPON_RSP_TIME_RESET		0x058b
#define  GPON_RSP_TIME_ACT_EN7528	0x0577
#define GPON_VENDOR_ID			0x0b0
#define GPON_VS_SN			0x0b4
#define GPON_SN_MSG_CFG			0x0b8
#define  SN_MSG_CFG_SN_REQ_THR_MASK	GENMASK(31, 24)
#define  SN_MSG_CFG_TX_POWER_MODE_MASK	GENMASK(17, 16)
#define  SN_MSG_CFG_RANDOM_DELAY_MASK	GENMASK(11, 0)
#define  GPON_SN_REQ_THRESHOLD		10
#define  GPON_SN_TX_POWER_MODE_LEGACY	2
#define GPON_ACTIVATION_ST		0x0bc
#define  ACTIVATION_MASK		0x7
#define GPON_MBI_MPI_STOP		0x160
#define  MBI_RX_STOP			BIT(0)
#define  MBI_TX_STOP			BIT(8)
#define  MPI_RX_STOP			BIT(16)
#define  MPI_TX_STOP			BIT(24)
#define  MBI_MPI_STOP_ALL		(MBI_RX_STOP | MBI_TX_STOP | MPI_RX_STOP | MPI_TX_STOP)
#define GPON_DBG_DLY			0x208
#define  DBG_DLY_FINE_INT_MASK		GENMASK(15, 8)
#define  DBG_DLY_RESET_DEFAULT		0x80800f00
#define  GPON_FINE_DELAY_EN7528		0x1c
#define GPON_DBG_IDLE_GEM_THLD		0x20c
#define  GPON_DBG_DLY_STOCK_O1		0x001c1440
#define  GPON_IDLE_GEM_THLD_STOCK	0x0200
#define  DBG_DLY_INT_DELAY_EN		BIT(31)
#define  DBG_DLY_INT_DELAY_MASK		GENMASK(27, 16)
#define GPON_DBG_PROBE_CTRL		0x240
#define GPON_DBG_PROBE_HIGH32		0x244
#define  PROBE_RX_DELAY_MASK		GENMASK(23, 12)
#define  GPON_IDLE_GEM_THLD_DEFAULT	0x00a0
#define GPON_DBG_GRP_0			0x228
#define GPON_DBG_GRP_1			0x22c
#define GPON_DBG_TX_GEM_CNT		0x30c
#define GPON_DBG_TX_BST_CNT		0x310
#define GPON_DBG_TX_SYNC_OFFSET		0x35c
#define  DBG_TX_SYNC_OFFSET_MASK	GENMASK(1, 0)

#define GPON_PHY_GUARD_BIT_NUM		20	/* reference fallback guard */
#define GPON_CMD_TIMEOUT_US		10000
#define GPON_PLOAM_TX_TIMEOUT_US	1000
#define GPON_MAX_GEM_ID			4096

/* SCU (0x1fb00000) and GPIO controller (0x1fbf0200), read only here */
#define SCU_WAN_CONF			0x070
#define  SCU_WAN_MODE_MASK		GENMASK(2, 0)
#define  SCU_WAN_MODE_GPON		0
#define GPIO_DATA			0x004
#define GPIO_OE				0x014
#define GPIO_CTRL1			0x020	/* 2 bits per pin, pins 16..31 */
/*
 * The board's transmit-disable pin, high = laser off (16..31):
 *  - Nokia G-2425G: GPIO21;
 *  - Richerlink RH821GWV-DG: GPIO16, its only one. Stock drives it low while it is
 *    registered and high to switch the transmitter off (phy_tx_ctl()).
 */
#define TXDIS_PIN_G2425G		21
#define TXDIS_PIN_RH821GWV		16
#define TXDIS_HOG_LABEL			"pon-tx-disable"
#define TXDIS_ONU_LABEL			"pon-tx-disable-onu"
/*
 * GPIO16 on the G-2425G: stock /userfs/led.conf.G2425GA LED_PHY_TX_POWER_DISABLE (42) ->
 * GPIO 16 (the generic led.conf says 27; it is not this board's file).
 * Stock keeps GPIO16 an output driven low (CTRL1 0x01005401, data bit 16
 * clear) at all times; under OpenWrt it is an unclaimed input reading high.
 * phy_trans_power_switch(1) -> phy_tx_ctl(1) -> ledTurnOff(42) enables the
 * supply, ledTurnOn(42) disables it. Driven high (off) from probe, low only
 * inside the laser-on window.
 */
#define TXPWR_PIN			16
#define TXPWR_LABEL			"pon-tx-power-disable"

#define ONU_SLOW_MS			1000
#define ONU_OPTICS_FAIL_MAX		3
/* standby_ms unless given, and how soon after O5 an OLT that identifies first deactivates */
#define ONU_STANDBY_MS			7000
#define ONU_STANDBY_EARLY_MS		10000

/* --- module parameters (read-only at runtime) --- */
static bool arm_at_load;
module_param_named(arm, arm_at_load, bool, 0444);
MODULE_PARM_DESC(arm, "arm the transmitter once identity and downstream sync are there (default 0: a person writes 1 to sysfs 'arm')");
static uint tx_max_seconds;
module_param(tx_max_seconds, uint, 0444);
MODULE_PARM_DESC(tx_max_seconds, "laser-on time per arm, then laser off and back to O2 until re-armed (10..3600; default 0: no time limit)");
static bool require_dark_test;
module_param(require_dark_test, bool, 0444);
MODULE_PARM_DESC(require_dark_test, "arm only after a passed dark test with the fibre unplugged (default 0)");
static uint dark_test_ms = 5000;
module_param(dark_test_ms, uint, 0444);
MODULE_PARM_DESC(dark_test_ms, "dark test duration, fibre unplugged (default 5000)");
static uint dark_live_ms = 1500;
module_param(dark_live_ms, uint, 0444);
MODULE_PARM_DESC(dark_live_ms, "dark check before every O2 -> O3 on the PON (default 1500, minimum 1100)");
static uint dark_tx_uw = 50;
module_param(dark_tx_uw, uint, 0444);
MODULE_PARM_DESC(dark_tx_uw, "TX power (uW) above which the laser counts as emitting while it must be dark (default 50)");
static int standby_ms = -1;
module_param(standby_ms, int, 0444);
MODULE_PARM_DESC(standby_ms, "after a Deactivate_ONU-ID in O5 keep the laser path ready (nothing sent) this long for a fast return, 0..10000 ms; 0 = laser off and disarm (default: 7000, on the G-2425G only for a Deactivate within 10 s of O5)");
static uint tx_power_max_uw = 5000;
module_param(tx_power_max_uw, uint, 0444);
MODULE_PARM_DESC(tx_power_max_uw, "TX power (uW) above which the ONU halts (default 5000, about +7 dBm)");
static uint to1_ms = 60000;
module_param(to1_ms, uint, 0444);
MODULE_PARM_DESC(to1_ms, "O3/O4 timeout TO1 in ms (G.984.3: 10000; 1000..60000, default 60000)");
static uint max_to1 = 1;
module_param(max_to1, uint, 0444);
MODULE_PARM_DESC(max_to1, "TO1 (O3/O4 timeout) expiries per arm before disarming (default 1: disarm at the first, userspace re-arms)");
static bool identity_ri = true;
module_param(identity_ri, bool, 0444);
MODULE_PARM_DESC(identity_ri, "read the serial number and PLOAM password from the 'ri' partition (default 1)");
static bool mbi_tx_release;
module_param(mbi_tx_release, bool, 0444);
static bool tx_power_gpio = true;
module_param(tx_power_gpio, bool, 0444);
MODULE_PARM_DESC(tx_power_gpio, "G-2425G: drive GPIO16 (stock LED_PHY_TX_POWER_DISABLE) low while the laser is on (default 1)");
static uint int_enable;
module_param(int_enable, uint, 0444);
MODULE_PARM_DESC(int_enable, "GPON MAC INT_ENABLE mask (status bits may latch only when enabled; stock 0x77ff0bfd; default 0)");
static bool mbi_rx_release;
module_param(mbi_rx_release, bool, 0444);
MODULE_PARM_DESC(mbi_rx_release, "also release MBI RX (MAC <-> frame engine) while the laser is on, as stock at O3/O5 (default 0)");
static uint o4_phy_oper = 2;
module_param(o4_phy_oper, uint, 0444);
MODULE_PARM_DESC(o4_phy_oper, "PHY GPON operational state in O4 (2 = ranging: the O3/O4 extended preamble the OLT ranges with; 3 = operation; default 2)");
static uint o3_phy_oper;
module_param(o3_phy_oper, uint, 0444);
MODULE_PARM_DESC(o3_phy_oper, "PHY GPON operational state in O3, i.e. which extended preamble Serial_Number_ONU bursts carry (2 = ranging: the O3/O4 length, as stock; 3 = operation: the O5 length, the driver before r11; 0 = auto: 3 (RH821GWV-DG: 2), then the other one after an O3 window ends at TO1 with no ONU-ID; default 0)");
static bool o3_int_clear = true;
module_param(o3_int_clear, bool, 0644);
MODULE_PARM_DESC(o3_int_clear, "clear all MAC INT_STATUS bits right before O3 (default 1)");
static uint sn_tx_power_mode;
module_param(sn_tx_power_mode, uint, 0444);
MODULE_PARM_DESC(sn_tx_power_mode, "SN_MSG_CFG tx power mode (stock O5: 0; reference: 2)");
static bool stock_o5_cfg = true;
module_param(stock_o5_cfg, bool, 0444);
MODULE_PARM_DESC(stock_o5_cfg, "apply stock's O5 MAC config: 0x200 bit 26, 0x20c=0x1a, 0x264 bit 8 clear, 0x0e4=10 (default 1)");
static uint guard_bits = 20;
module_param(guard_bits, uint, 0444);
MODULE_PARM_DESC(guard_bits, "upstream guard bits (default 20 as stock xpon.ko, which ignores the OLT value; 0 = use the OLT value)");

/*
 * Upstream timing trials (issue #89). Each one only changes when bursts go
 * out (MAC internal delay, fine tune, how an O5 EqD change is written); none
 * touches the laser path or a safety check. Defaults keep the stock values.
 */
static int int_delay_adj;
module_param(int_delay_adj, int, 0444);
MODULE_PARM_DESC(int_delay_adj, "trial: added to the probed MAC internal delay (DBG_DLY[27:16]) at every O3 entry, -256..256 (default 0)");

static int fine_delay = -1;
module_param(fine_delay, int, 0444);
MODULE_PARM_DESC(fine_delay, "trial: MAC internal delay fine tune (DBG_DLY[15:8]) written at every O3 entry, 0..255; -1 = leave it (default)");

static bool psync_track;
module_param(psync_track, bool, 0444);
MODULE_PARM_DESC(psync_track, "trial: as stock gpon_detect_phy_ready(), at every O3 entry after the first O5 set the fine tune to its first-O5 value + half the change of the PHY psync-to-SOF delay, when that moved by less than 16 (default 0; fine_delay wins)");

/* 1 by default since #89: the stock arithmetic moved the burst away from
 * where the OLT asked (a -6 bit request moved it +10, and the OLT asked
 * for -16 next); written as in O4 the next request matched to +-1 bit and
 * the box stayed in O5 about three times longer. Units whose OLT never
 * sends a Ranging_Time in O5 never take this path. */
static uint o5_eqd_mode = 1;
module_param(o5_eqd_mode, uint, 0444);
MODULE_PARM_DESC(o5_eqd_mode, "how a Ranging_Time in O5 is written: 1 = like the O4 EqD (byte part to G_EQD, bit part to the PHY; default), 0 = stock ploam_eqd_adjustment() arithmetic with the TX sync offset");
static uint laser_hw = 7;
module_param(laser_hw, uint, 0444);
MODULE_PARM_DESC(laser_hw, "laser-on steps actually done (test): bit0 GPIO16 supply, bit1 the optics chip's TX enable, bit2 TX_DISABLE pin low; 0 = dry run, optics stay dark (default 7)");
static int mac_3cc = -1;
module_param(mac_3cc, int, 0444);
MODULE_PARM_DESC(mac_3cc, "value for MAC 0x3cc at start (stock O5 reads 1; gpon_dev_init writes 0 under a flag); -1 = leave (test, default -1)");
static bool stock_reset = true;
module_param(stock_reset, bool, 0444);
MODULE_PARM_DESC(stock_reset, "before O1 do what stock gponDevResetCtrl/gponDevResetAllocId do: pulse the MAC software reset (0x3a0 bit 0) and set all TCONT slots to 0x00ff00ff (default 1)");
static uint stock_pre_o3 = 3;
module_param(stock_pre_o3, uint, 0444);
MODULE_PARM_DESC(stock_pre_o3, "stock gpon_init/gpon_init_qdma_tx_buff writes outside the MAC: bit0 chip SCU 0x1fa200e4|=0x100 and 0x1fa200ec|=0x2, bit1 QDMA1 buf_usage_cfg=0x800400e0, bit2 QDMA1 TX/RX DMA enable; restored at unload (default 3)");
static bool qdma_txbuf_tcont = true;
module_param(qdma_txbuf_tcont, bool, 0444);
MODULE_PARM_DESC(qdma_txbuf_tcont, "on every T-CONT add and remove set QDMA1 buf_usage_cfg as stock xpon_reset_qdma_tx_buf does: enable, bit 29, min(128 / T-CONTs, 32) << 16, 0xe0 (needs stock_pre_o3 bit 1; default 1)");
MODULE_PARM_DESC(mbi_tx_release, "also release MBI TX while the laser is on (default 0; MBI RX is never released)");

/*
 * kmod-g2425g-omci provider API (packages/g2425g-omci/kmod/g2425g_omci_kapi.h),
 * taken with symbol_get() so this module loads without it.
 */
void g2425g_omci_set_link(u8 onu_state, u8 onu_id, u16 omcc_port, bool omcc_valid);
int g2425g_omci_rx(u16 gem_port, const void *frame, size_t len);
void g2425g_omci_set_xmit(int (*xmit)(void *arg, u16 omcc_port,
				      const void *frame, size_t len), void *arg);
void g2425g_omci_set_dp(void (*commit)(void *arg,
				       const struct g2425g_omci_gem *gem, unsigned int ngem,
				       const struct g2425g_omci_vlan *vl, unsigned int nvl),
			void *arg);

/*
 * econet-eth PON client API (package/kernel/econet-eth patch 112), taken
 * with symbol_get(): QDMA1 carries the GEM frames between the MAC and the CPU.
 */
int en75_pon_attach(void (*rx)(void *arg, struct sk_buff *skb, const u32 *msg),
		    void *arg);
void en75_pon_detach(void);
int en75_pon_xmit(struct sk_buff *skb, const u32 *msg);

/*
 * econet-eth's count of everything that crosses the fibre port, hardware NAT
 * included (patch 127), optional.
 */
int en75_pon_get_stats64(struct rtnl_link_stats64 *s);

/*
 * econet-eth hardware NAT towards pon0 (patch 113), optional: flows the
 * router sends out through pon0 are bound in the PPE and leave through the
 * WAN QDMA with the GEM port, channel and queue onu_flow_egress() gives,
 * as onu_ndev_xmit() would pick them. Same layout as econet_ppe.h.
 */
struct en75_pon_egress {
	u16 tci;	/* VLAN tag on the wire: priority and VID */
	u16 gem;
	u8 chan;
	u8 queue;
	u8 rsv[2];
};
int en75_pon_flow_set(struct net_device *dev,
		      int (*egress)(void *arg, u16 vid, struct en75_pon_egress *e),
		      void *arg);
void en75_pon_flow_flush(void);

static bool hw_nat = true;
module_param(hw_nat, bool, 0444);
MODULE_PARM_DESC(hw_nat, "let econet-eth's PPE forward flows out through pon0 in hardware (default 1)");

static bool pon_netdev = true;
module_param(pon_netdev, bool, 0444);
MODULE_PARM_DESC(pon_netdev, "create pon0, the router side of the OLT-provisioned GEM ports (default 1)");

static bool rx_inject;
module_param(rx_inject, bool, 0644);
MODULE_PARM_DESC(rx_inject, "test: allow root to feed downstream GEM frames through sysfs rx_inject, as if QDMA1 received them (firewall tests; default 0)");

static bool omci_path = true;
module_param(omci_path, bool, 0444);
MODULE_PARM_DESC(omci_path, "in O5, release MBI and carry OMCI between the OMCC GEM port and kmod-g2425g-omci through QDMA1 (default 1)");

/* omcid's committed datapath (kmod-g2425g-omci), read under RCU */
#define ONU_DP_MAX		64
struct onu_dp_tbl {
	struct rcu_head rcu;
	unsigned int ngem, nvl;
	struct g2425g_omci_gem gem[ONU_DP_MAX];
	struct g2425g_omci_vlan vl[ONU_DP_MAX];
};

/* QDMA1 hands GEM Ethernet frames up without the FCS (a 55-byte PADO
 * arrives as exactly 14 + 4 + 6 + 55 bytes) */
static bool rx_strip_fcs;
module_param(rx_strip_fcs, bool, 0644);
MODULE_PARM_DESC(rx_strip_fcs, "strip 4 trailing bytes from downstream GEM Ethernet frames (default 0: QDMA1 already removed the FCS)");

/*
 * The log queue. A kernel log line takes 5-10 ms on the serial console, and
 * onu_poll() answers no PLOAM message meanwhile: a few lines between an
 * Upstream_Overhead and the OLT's ranging requests make the ONU late (issue
 * #129). So lines are queued with their own time, and onu_poll() prints them
 * when onu_ctl_log_hold() says the OLT is not waiting for anything.
 */
#define ONU_LOGQ_LINES			96
#define ONU_LOGQ_LEN			144
#define ONU_LOGQ_LATE_NS		(20 * NSEC_PER_MSEC)

struct onu_logq {
	spinlock_t lock;
	unsigned int head, count, dropped;
	struct {
		u64 at;			/* local_clock(), as dmesg prints it */
		bool crit;
		char msg[ONU_LOGQ_LEN];
	} line[ONU_LOGQ_LINES];
};

struct gpon_onu {
	struct onu_logq logq;
	struct device *dev;
	void __iomem *mac;
	void __iomem *scu;
	void __iomem *gpio;
	struct phy *phy;
	const struct onu_optics_ops *opt;	/* the optics chip's module */
	bool opt_en7571;
	void *ux;				/* and its chip */
	struct device *ux_dev;
	unsigned int txdis_pin;
	struct gpio_device *gdev;
	struct gpio_desc *txdis;
	struct gpio_desc *txpwr;
	u32 int_delay;
	u32 int_delay_probed;
	u32 psync_first, fine_first;	/* at the first O5 since load */
	bool psync_first_valid;
	u64 bip_errors;			/* downstream BIP errors at O5; reading clears the chip's count */
	bool bip_valid;			/* the count has been read */
	u32 o5_eqd_changes;
	bool o3_preranged;	/* O3: PHY oper state 2 (O3/O4 preamble), else 3 */
	struct delayed_work poll;
	struct mutex lock;		/* everything below, and the controller */

	struct onu_ctl ctl;

	bool phy_inited, phy_on, mac_on, stopping;
	bool arm_pending;
	unsigned long next_slow;
	u32 optics_fail;
	struct onu_optics_ddm ddm;
	bool ddm_valid;

	u32 byte_delay, bit_delay;
	bool t3_valid;
	u8 t3[2];

	/* GEM datapath (QDMA1 through econet-eth), up in O5 */
	typeof(&en75_pon_attach) pon_attach;
	typeof(&en75_pon_detach) pon_detach;
	typeof(&en75_pon_xmit) pon_xmit;
	typeof(&en75_pon_get_stats64) pon_stats;
	typeof(&g2425g_omci_rx) omci_rx;
	typeof(&g2425g_omci_set_xmit) omci_set_xmit;
	bool dp_up;
	bool xmit_hooked;	/* g2425g_omci_set_xmit(onu_omci_xmit) done */
	bool xmit_pending;	/* provider found after probe: hook it from onu_poll */
	int omcc_rx_port;		/* -1: none; read in softirq */
	unsigned long gem_encrypt[BITS_TO_LONGS(GPON_MAX_GEM_ID)];
	unsigned long gem_valid[BITS_TO_LONGS(GPON_MAX_GEM_ID)];
	u32 dp_rx, dp_rx_omci, dp_rx_other, dp_rx_bad, dp_tx, dp_tx_err;
	u16 dp_last_gem;

	/* data GEM ports and VLAN rules from omcid, pon0 */
	typeof(&g2425g_omci_set_dp) omci_set_dp;
	struct onu_dp_tbl __rcu *tbl;
	u16 tcont_alloc[16];		/* Alloc-ID per T-CONT slot, 0xffff free */
	u32 qdma_txbuf_force;		/* QDMA1 buf_usage_cfg override (test), 0 = stock rule */
	unsigned long gem_data[BITS_TO_LONGS(GPON_MAX_GEM_ID)];	/* valid in the MAC */
	struct net_device *ndev;
	u32 dp_rx_data, dp_rx_vlan_miss, dp_tx_data, dp_tx_drop, dp_commits;
	u8 rx_dump;

	/* econet-eth hardware NAT through pon0 */
	typeof(&en75_pon_flow_set) flow_set;
	typeof(&en75_pon_flow_flush) flow_flush;
	struct work_struct flow_flush_work;
	bool flow_on;			/* pon0 registered with the PPE */
	u32 flow_ok, flow_miss, flow_flushes;

	/* OMCI provider */
	typeof(&g2425g_omci_set_link) omci_set_link;
	bool omci_reported;
	u8 omci_state, omci_onu_id;
	u16 omci_port;
	bool omci_valid;
};

static inline u32 mac_rd(struct gpon_onu *o, u32 reg)
{
	return readl(o->mac + reg);
}

static inline void mac_wr(struct gpon_onu *o, u32 reg, u32 val)
{
	writel(val, o->mac + reg);
}

static inline void mac_rmw(struct gpon_onu *o, u32 reg, u32 mask, u32 val)
{
	mac_wr(o, reg, (mac_rd(o, reg) & ~mask) | (val & mask));
}

static __printf(3, 4) void onu_log(struct gpon_onu *o, bool crit, const char *fmt, ...)
{
	struct onu_logq *q = &o->logq;
	unsigned long flags;
	unsigned int n;
	va_list ap;

	spin_lock_irqsave(&q->lock, flags);
	if (q->count == ONU_LOGQ_LINES) {
		/* keep the newest: they tell why */
		q->head = (q->head + 1) % ONU_LOGQ_LINES;
		q->count--;
		q->dropped++;
	}
	n = (q->head + q->count++) % ONU_LOGQ_LINES;
	q->line[n].at = local_clock();
	q->line[n].crit = crit;
	va_start(ap, fmt);
	vsnprintf(q->line[n].msg, ONU_LOGQ_LEN, fmt, ap);
	va_end(ap);
	spin_unlock_irqrestore(&q->lock, flags);
}

/* Print the oldest queued line; false when there is none. Not under o->lock. */
static bool onu_log_print_one(struct gpon_onu *o)
{
	struct onu_logq *q = &o->logq;
	char msg[ONU_LOGQ_LEN], when[32] = "";
	unsigned int dropped;
	unsigned long flags;
	bool crit;
	u64 at;
	u32 ns;

	spin_lock_irqsave(&q->lock, flags);
	if (!q->count) {
		spin_unlock_irqrestore(&q->lock, flags);
		return false;
	}
	memcpy(msg, q->line[q->head].msg, sizeof(msg));
	at = q->line[q->head].at;
	crit = q->line[q->head].crit;
	q->head = (q->head + 1) % ONU_LOGQ_LINES;
	q->count--;
	dropped = q->dropped;
	q->dropped = 0;
	spin_unlock_irqrestore(&q->lock, flags);

	if (dropped)
		dev_warn(o->dev, "%u older log lines dropped\n", dropped);
	if (local_clock() - at > ONU_LOGQ_LATE_NS) {
		ns = do_div(at, NSEC_PER_SEC);
		snprintf(when, sizeof(when), " [at %llu.%06u]", at, ns / 1000);
	}
	if (crit)
		dev_crit(o->dev, "%s%s\n", msg, when);
	else
		dev_info(o->dev, "%s%s\n", msg, when);
	return true;
}

static u64 onu_now_ms(void)
{
	return jiffies64_to_msecs(get_jiffies_64());
}

/* the TX_DISABLE pin: output enabled, driver enabled, level as asked */
static bool txdis_pin_is(struct gpon_onu *o, bool high)
{
	u32 ctrl1 = readl(o->gpio + GPIO_CTRL1);
	u32 oe = readl(o->gpio + GPIO_OE);
	u32 data = readl(o->gpio + GPIO_DATA);

	return (ctrl1 & BIT(2 * (o->txdis_pin - 16))) && (oe & BIT(o->txdis_pin)) &&
	       !!(data & BIT(o->txdis_pin)) == high;
}

/* TX power-disable pin data bit */
static bool txpwr_pin_high(struct gpon_onu *o)
{
	return !!(readl(o->gpio + GPIO_DATA) & BIT(TXPWR_PIN));
}

/* ------------------------------------------------------------------
 * TX_DISABLE pin: take the line over from the board hog, give it back
 * ---------------------------------------------------------------- */

static int onu_gpio_take(struct gpon_onu *o)
{
	struct device_node *np;
	struct gpio_chip *gc;
	struct gpio_desc *desc;
	char *label;
	int ret = 0;

	np = of_find_compatible_node(NULL, NULL, "econet,en7528-pinctrl");
	if (!np)
		return dev_err_probe(o->dev, -ENODEV, "no GPIO controller node\n");
	o->gdev = gpio_device_find_by_fwnode(of_fwnode_handle(np));
	of_node_put(np);
	if (!o->gdev)
		return -EPROBE_DEFER;
	gc = gpio_device_get_chip(o->gdev);
	if (!gc)
		return -ENODEV;

	label = gpiochip_dup_line_label(gc, o->txdis_pin);
	if (IS_ERR(label))
		return PTR_ERR(label);
	if (!label || strcmp(label, TXDIS_HOG_LABEL))
		ret = -EBUSY;
	kfree(label);
	if (ret)
		return dev_err_probe(o->dev, ret,
				     "GPIO%u is not held by the \"" TXDIS_HOG_LABEL "\" hog: refusing\n", o->txdis_pin);
	if (!txdis_pin_is(o, true))
		return dev_err_probe(o->dev, -EPERM,
				     "GPIO%u TX_DISABLE is not driven high: refusing\n", o->txdis_pin);

	desc = gpio_device_get_desc(o->gdev, o->txdis_pin);
	if (IS_ERR(desc))
		return PTR_ERR(desc);
	gpiochip_free_own_desc(desc);
	o->txdis = gpiochip_request_own_desc(gc, o->txdis_pin, TXDIS_ONU_LABEL,
					     GPIO_ACTIVE_HIGH, GPIOD_OUT_HIGH);
	if (IS_ERR(o->txdis)) {
		ret = PTR_ERR(o->txdis);
		o->txdis = NULL;
		/* put the hog's claim back: output high */
		desc = gpiochip_request_own_desc(gc, o->txdis_pin, TXDIS_HOG_LABEL,
						 GPIO_ACTIVE_HIGH, GPIOD_OUT_HIGH);
		if (IS_ERR(desc))
			dev_crit(o->dev, "GPIO%u could not be re-claimed (%ld)\n",
				 o->txdis_pin, PTR_ERR(desc));
		return dev_err_probe(o->dev, ret, "cannot request GPIO%u\n", o->txdis_pin);
	}
	if (!txdis_pin_is(o, true))
		return dev_err_probe(o->dev, -EIO, "GPIO%u not high after the takeover\n",
				     o->txdis_pin);
	if (tx_power_gpio && o->txdis_pin != TXPWR_PIN) {
		o->txpwr = gpiochip_request_own_desc(gc, TXPWR_PIN, TXPWR_LABEL,
						     GPIO_ACTIVE_HIGH, GPIOD_OUT_HIGH);
		if (IS_ERR(o->txpwr)) {
			ret = PTR_ERR(o->txpwr);
			o->txpwr = NULL;
			return dev_err_probe(o->dev, ret, "cannot request GPIO16 (TX power disable)\n");
		}
	}
	return 0;
}

static void onu_gpio_give_back(struct gpon_onu *o)
{
	struct gpio_chip *gc;
	struct gpio_desc *desc;

	if (o->txpwr) {
		/* stays an output, high: the supply-off level */
		gpiod_set_raw_value_cansleep(o->txpwr, 1);
		gpiochip_free_own_desc(o->txpwr);
		o->txpwr = NULL;
	}
	if (o->txdis) {
		gpiod_set_raw_value_cansleep(o->txdis, 1);
		gpiochip_free_own_desc(o->txdis);
		o->txdis = NULL;
		gc = gpio_device_get_chip(o->gdev);
		desc = gc ? gpiochip_request_own_desc(gc, o->txdis_pin, TXDIS_HOG_LABEL,
						      GPIO_ACTIVE_HIGH, GPIOD_OUT_HIGH) :
			    ERR_PTR(-ENODEV);
		/* left requested on purpose, as the hog had it */
		if (IS_ERR(desc))
			dev_crit(o->dev, "GPIO%u could not be re-claimed (%ld); the pin stays high\n",
				 o->txdis_pin, PTR_ERR(desc));
		if (!txdis_pin_is(o, true))
			dev_crit(o->dev, "GPIO%u is not high after release\n", o->txdis_pin);
	}
	if (o->gdev) {
		gpio_device_put(o->gdev);
		o->gdev = NULL;
	}
}

/* ------------------------------------------------------------------
 * Hardware ops for onu-ctl.c (called with o->lock held)
 * ---------------------------------------------------------------- */

static void hw_mpi_tx(void *hw, bool run);

static int hw_laser(void *hw, bool on)
{
	struct gpon_onu *o = hw;
	int ret, ret2;

	if (on) {
		if (o->txpwr && (laser_hw & BIT(0))) {
			ret = gpiod_set_raw_value_cansleep(o->txpwr, 0);
			if (ret)
				return ret;
			msleep(20);
		}
		if (laser_hw & BIT(1)) {
			ret = o->opt->soft_tx_disable(o->ux, false);
			if (ret)
				return ret;
		}
		if (!(laser_hw & BIT(2)))
			return 0;
		ret = gpiod_set_raw_value_cansleep(o->txdis, 0);
		if (!ret && !txdis_pin_is(o, false))
			ret = -EIO;
		if (!ret && o->opt->released)
			ret = o->opt->released(o->ux);
		return ret;
	}

	/* off: everything, in this order, whatever fails on the way */
	ret = gpiod_set_raw_value_cansleep(o->txdis, 1);
	ret2 = o->opt->soft_tx_disable(o->ux, true);
	hw_mpi_tx(o, false);
	if (o->phy_on)
		airoha_xpon_phy_set_gpon_oper_state(o->phy, AIROHA_XPON_PHY_GPON_OPER_DISABLED);
	if (o->txpwr)
		gpiod_set_raw_value_cansleep(o->txpwr, 1);
	if (!txdis_pin_is(o, true))
		ret = ret ?: -EIO;
	return ret ?: ret2;
}

/*
 * The PHY counters first, then the MAC's (as in onu_read): *mac and *phy
 * are burst + GEM and burst + frame sums, *mac_bst and *phy_bst the burst
 * counters alone.
 */
static int hw_burst_counts(struct gpon_onu *o, u32 *mac, u32 *phy, u32 *mac_bst, u32 *phy_bst)
{
	u32 frames = 0, bursts = 0;
	int ret = airoha_xpon_phy_get_gpon_tx_counters(o->phy, &frames, &bursts);

	*mac_bst = mac_rd(o, GPON_DBG_TX_BST_CNT);
	*mac = *mac_bst + mac_rd(o, GPON_DBG_TX_GEM_CNT);
	*phy_bst = bursts;
	*phy = frames + bursts;
	return ret;
}

static int hw_dark_check(void *hw, u32 ms, struct onu_dark_result *res)
{
	struct gpon_onu *o = hw;
	struct onu_optics_ddm d;
	u32 mac0, phy0, mac1, phy1, waited;
	u8 act;
	int ret;

	memset(res, 0, sizeof(*res));
	ret = hw_burst_counts(o, &mac0, &phy0, &res->mac_tx_bursts, &res->phy_tx_bursts);
	if (ret)
		return ret;
	for (waited = 0; waited < ms; waited += 100) {
		msleep(100);
		act = mac_rd(o, GPON_ACTIVATION_ST) & ACTIVATION_MASK;
		if ((act != ONU_O1 && act != ONU_O2) ||
		    !(mac_rd(o, GPON_MBI_MPI_STOP) & MPI_TX_STOP) ||
		    ((laser_hw & BIT(2)) && !txdis_pin_is(o, false)))
			return -EIO;
		ret = o->opt->read_ddm(o->ux, &d);
		if (ret)
			return ret;
		ret = hw_burst_counts(o, &mac1, &phy1, &res->mac_tx_bursts, &res->phy_tx_bursts);
		if (ret)
			return ret;
		res->samples++;
		res->tx_power_uw_max = max(res->tx_power_uw_max, d.tx_power_uw);
		res->bias_ua_max = max(res->bias_ua_max, d.bias_ua);
		res->bursts = (mac1 - mac0) + (phy1 - phy0);
		if (d.tx_fault || d.tx_power_uw > dark_tx_uw || res->bursts)
			return -EIO;
	}
	return res->samples ? 0 : -EIO;
}

static int hw_optics_ready(void *hw)
{
	struct gpon_onu *o = hw;

	return o->opt->tx_ready(o->ux) ? -ENODEV : 0;
}

static void hw_mpi_tx(void *hw, bool run)
{
	struct gpon_onu *o = hw;
	u32 bits = MPI_TX_STOP | (mbi_tx_release ? MBI_TX_STOP : 0) |
		   (mbi_rx_release ? MBI_RX_STOP : 0);

	if (!o->mac_on)
		return;
	if (run)
		mac_rmw(o, GPON_MBI_MPI_STOP, bits, 0);
	else
		mac_rmw(o, GPON_MBI_MPI_STOP, MPI_TX_STOP | MBI_TX_STOP | MBI_RX_STOP,
			MPI_TX_STOP | MBI_TX_STOP | MBI_RX_STOP);
}

/*
 * Stock modify_mac_internal_delay(), run on Upstream_Overhead before O3:
 * probe select 0xF, rx_delay = PROBE_HIGH32[23:12], then DBG_DLY bit 31 and
 * [27:16] = rx_delay / 2 (+ 4 * (RSP - 1399) when RSP > 1399; RSP is 1399).
 */
static int onu_psync(struct gpon_onu *o, u32 *val)
{
	return g2425g_onu_phy_get_gpon_psync_sof(o->phy, val);
}

static void onu_set_internal_delay(struct gpon_onu *o)
{
	u32 rx_delay, v, fine, psync;
	int rsp = (mac_rd(o, GPON_RSP_TIME) & 0xffff) - 1399;

	mac_wr(o, GPON_DBG_PROBE_CTRL, 0xf);
	rx_delay = FIELD_GET(PROBE_RX_DELAY_MASK, mac_rd(o, GPON_DBG_PROBE_HIGH32)) >> 1;
	if (rsp > 0)
		rx_delay += 4 * rsp;
	o->int_delay_probed = rx_delay;
	rx_delay = onu_int_delay_trial(rx_delay, int_delay_adj);
	v = mac_rd(o, GPON_DBG_DLY);
	v &= ~DBG_DLY_INT_DELAY_MASK;
	v |= DBG_DLY_INT_DELAY_EN | FIELD_PREP(DBG_DLY_INT_DELAY_MASK, rx_delay);
	if (fine_delay >= 0) {
		v &= ~DBG_DLY_FINE_INT_MASK;
		v |= FIELD_PREP(DBG_DLY_FINE_INT_MASK, fine_delay);
	} else if (psync_track && o->psync_first_valid && !onu_psync(o, &psync)) {
		if (onu_psync_fine(o->fine_first, o->psync_first, psync, &fine)) {
			v &= ~DBG_DLY_FINE_INT_MASK;
			v |= FIELD_PREP(DBG_DLY_FINE_INT_MASK, fine);
			onu_log(o, false, "psync-to-SOF %u (first O5 %u): fine tune %u",
				 psync, o->psync_first, fine);
		} else {
			onu_log(o, false, "psync-to-SOF %u (first O5 %u): moved 16 or more, fine tune kept",
				 psync, o->psync_first);
		}
	}
	mac_wr(o, GPON_DBG_DLY, v);
	o->int_delay = rx_delay;
}

/* O5 entry: note the timing state, once per activation (issue #89) */
static void onu_note_o5_timing(struct gpon_onu *o)
{
	u32 psync = 0, fine = FIELD_GET(DBG_DLY_FINE_INT_MASK, mac_rd(o, GPON_DBG_DLY));
	bool ok = !onu_psync(o, &psync);

	if (ok && !o->psync_first_valid) {
		o->psync_first = psync;
		o->fine_first = fine;
		o->psync_first_valid = true;
	}
	if (ok)
		onu_log(o, false, "O5 timing: psync-to-SOF %u, fine tune %u, internal delay %u (probed %u)",
			 psync, fine, o->int_delay, o->int_delay_probed);
	else
		onu_log(o, false, "O5 timing: fine tune %u, internal delay %u (probed %u)",
			 fine, o->int_delay, o->int_delay_probed);
}

/* ------------------------------------------------------------------
 * GEM datapath in O5: MBI released, QDMA1 attached through econet-eth.
 * RX message word 0 (stock PWAN_FERxMsg_T, EN7528): [0] crcer, [1] runtf,
 * [2] longf, [10:3] channel, [11] oam, [23:12] GEM port.
 * TX message word 0: [2:0] queue, [10:3] channel, [11] oam, [23:12] GEM;
 * word 1: [21:19] fport (2 = GDM2/GPON MAC).
 * ---------------------------------------------------------------- */
#define PON_RXMSG_ERR		GENMASK(2, 0)
#define PON_MSG_GEM		GENMASK(23, 12)
#define PON_MSG_OAM		BIT(11)
#define PON_TXMSG_QUEUE		GENMASK(2, 0)
#define PON_TXMSG_CHAN		GENMASK(10, 3)
#define PON_TXMSG_FPORT		GENMASK(21, 19)
#define PON_TXMSG_FPORT_GDM2	2
#define OMCI_BASELINE_LEN	48
#define OMCI_TRAILER_CRC	4

/* ------------------------------------------------------------------
 * pon0: the router side of the GEM ports omcid reports. The OLT's
 * Extended VLAN rules on the router UNI are applied here, as the UNI of
 * an SFU would: upstream the router's VLAN is translated to the network
 * VLAN and the frame goes on the rule's GEM port, in the queue of its
 * T-CONT (QDMA channel = MAC T-CONT slot); downstream the inverse.
 * ---------------------------------------------------------------- */
struct onu_ndev {
	struct gpon_onu *o;
};

static int hw_gem_port(struct gpon_onu *o, u16 port, bool valid);

static const struct g2425g_omci_gem *dp_gem(const struct onu_dp_tbl *t, u16 port)
{
	unsigned int i;

	for (i = 0; i < t->ngem; i++)
		if (t->gem[i].port_id == port)
			return &t->gem[i];
	return NULL;
}

static const struct g2425g_omci_vlan *dp_vlan_us(const struct onu_dp_tbl *t, bool tagged, u16 vid)
{
	return onu_vlan_us(t->vl, t->nvl, tagged, vid);
}

static const struct g2425g_omci_vlan *dp_vlan_ds(const struct onu_dp_tbl *t, bool tagged, u16 vid)
{
	return onu_vlan_ds(t->vl, t->nvl, tagged, vid);
}

static bool onu_vlan_parse(struct sk_buff *skb, u16 *tci)
{
	struct vlan_ethhdr *veth = (struct vlan_ethhdr *)skb->data;

	if (skb->len < VLAN_ETH_HLEN || veth->h_vlan_proto != htons(ETH_P_8021Q))
		return false;
	*tci = ntohs(veth->h_vlan_TCI);
	return true;
}

static int onu_vlan_set(struct sk_buff *skb, u16 tci)
{
	if (skb_ensure_writable(skb, VLAN_ETH_HLEN))
		return -ENOMEM;
	((struct vlan_ethhdr *)skb->data)->h_vlan_TCI = htons(tci);
	return 0;
}

static int onu_vlan_pop(struct sk_buff *skb)
{
	if (skb_ensure_writable(skb, VLAN_ETH_HLEN))
		return -ENOMEM;
	memmove(skb->data + VLAN_HLEN, skb->data, 2 * ETH_ALEN);
	__skb_pull(skb, VLAN_HLEN);
	return 0;
}

static struct sk_buff *onu_vlan_push(struct sk_buff *skb, u16 tci)
{
	if (skb_cow_head(skb, VLAN_HLEN)) {
		kfree_skb(skb);
		return NULL;
	}
	skb_push(skb, VLAN_HLEN);
	memmove(skb->data, skb->data + VLAN_HLEN, 2 * ETH_ALEN);
	((struct vlan_ethhdr *)skb->data)->h_vlan_proto = htons(ETH_P_8021Q);
	((struct vlan_ethhdr *)skb->data)->h_vlan_TCI = htons(tci);
	return skb;
}

/* the T-CONT slot (QDMA channel) of an Alloc-ID, -1 when not assigned */
static int onu_tcont_chan(struct gpon_onu *o, u16 alloc_id)
{
	int n;

	if (alloc_id == READ_ONCE(o->ctl.pp.onu_id))
		return 0;
	for (n = 1; n < ARRAY_SIZE(o->tcont_alloc); n++)
		if (READ_ONCE(o->tcont_alloc[n]) == alloc_id)
			return n;
	return -1;
}

static void onu_rx_dump(struct gpon_onu *o, const char *what, u16 gem, struct sk_buff *skb)
{
	/* headers only (MACs, tags, ethertype, PPPoE header): never payload */
	if (o->rx_dump >= 6)
		return;
	o->rx_dump++;
	dev_info(o->dev, "%s GEM %u len %u: %*phN .. %*phN\n", what, gem, skb->len,
		 (int)min(skb->len, 26U), skb->data,
		 skb->len >= 34 ? 4 : 0, skb->data + skb->len - 4);
}

/* softirq (QDMA1 RX poll): true when the skb was consumed */
static bool onu_rx_data(struct gpon_onu *o, u16 gem, struct sk_buff *skb)
{
	struct net_device *nd = READ_ONCE(o->ndev);
	const struct g2425g_omci_vlan *v;
	const struct onu_dp_tbl *t;
	bool tagged;
	u16 tci = 0;

	if (!nd || !(nd->flags & IFF_UP))
		return false;
	rcu_read_lock();
	t = rcu_dereference(o->tbl);
	if (!t || !dp_gem(t, gem)) {
		rcu_read_unlock();
		return false;
	}
	onu_rx_dump(o, "rx", gem, skb);
	if (rx_strip_fcs && skb->len > ETH_HLEN + ETH_FCS_LEN)
		skb_trim(skb, skb->len - ETH_FCS_LEN);
	if (skb->len < ETH_HLEN) {
		rcu_read_unlock();
		DEV_STATS_INC(nd, rx_length_errors);
		dev_kfree_skb_any(skb);
		return true;
	}
	tagged = onu_vlan_parse(skb, &tci);
	v = dp_vlan_ds(t, tagged, tci & VLAN_VID_MASK);
	if (!v) {
		o->dp_rx_vlan_miss++;	/* passed on unchanged */
	} else if (v->action == G2425G_VLAN_TRANSLATE && tagged && v->net_vid != 0xffff) {
		if (v->uni_vid >= 1 && v->uni_vid <= 4094 &&
		    onu_vlan_set(skb, (tci & ~VLAN_VID_MASK) | v->uni_vid))
			goto drop;
	} else if (v->action == G2425G_VLAN_TRANSLATE && !tagged) {
		/* the tag was removed upstream: put the router's back */
		if (v->uni_vid >= 1 && v->uni_vid <= 4094) {
			skb = onu_vlan_push(skb, v->uni_vid);
			if (!skb) {
				rcu_read_unlock();
				DEV_STATS_INC(nd, rx_dropped);
				return true;
			}
		}
	} else if (v->action == G2425G_VLAN_PUSH && tagged) {
		if (onu_vlan_pop(skb))
			goto drop;
	}
	rcu_read_unlock();
	o->dp_rx_data++;
	DEV_STATS_INC(nd, rx_packets);
	DEV_STATS_ADD(nd, rx_bytes, skb->len);
	skb->protocol = eth_type_trans(skb, nd);
	netif_receive_skb(skb);
	return true;
drop:
	rcu_read_unlock();
	DEV_STATS_INC(nd, rx_dropped);
	dev_kfree_skb_any(skb);
	return true;
}

static netdev_tx_t onu_ndev_xmit(struct sk_buff *skb, struct net_device *nd)
{
	struct gpon_onu *o = ((struct onu_ndev *)netdev_priv(nd))->o;
	const struct g2425g_omci_gem *g;
	const struct g2425g_omci_vlan *v;
	const struct onu_dp_tbl *t;
	typeof(&en75_pon_xmit) xmit = READ_ONCE(o->pon_xmit);
	u32 msg[4] = { 0 };
	unsigned int i, len;
	u16 tci = 0, gem = 0;
	bool tagged;
	int chan, pcp, queue;

	if (!READ_ONCE(o->dp_up) || !xmit || READ_ONCE(o->ctl.pp.state) != ONU_O5)
		goto drop;
	if (skb_put_padto(skb, ETH_ZLEN)) {
		DEV_STATS_INC(nd, tx_dropped);
		o->dp_tx_drop++;
		return NETDEV_TX_OK;
	}
	rcu_read_lock();
	t = rcu_dereference(o->tbl);
	if (!t)
		goto drop_unlock;
	tagged = onu_vlan_parse(skb, &tci);
	v = dp_vlan_us(t, tagged, tci & VLAN_VID_MASK);
	if (!v || v->action == G2425G_VLAN_DROP)
		goto drop_unlock;
	pcp = tagged ? tci >> VLAN_PRIO_SHIFT : 0;
	if (v->pcp_mode == G2425G_PCP_FIXED)
		pcp = v->pcp & 7;
	switch (v->action) {
	case G2425G_VLAN_TRANSLATE:
		if (!tagged)
			break;
		if (v->net_vid == 0xffff) {
			if (onu_vlan_pop(skb))
				goto drop_unlock;
		} else if (onu_vlan_set(skb, (pcp << VLAN_PRIO_SHIFT) |
					(tci & VLAN_CFI_MASK) | v->net_vid)) {
			goto drop_unlock;
		}
		break;
	case G2425G_VLAN_PUSH:
		if (tagged || v->net_vid > 4094)
			break;
		skb = onu_vlan_push(skb, (pcp << VLAN_PRIO_SHIFT) | v->net_vid);
		if (!skb) {
			rcu_read_unlock();
			DEV_STATS_INC(nd, tx_dropped);
			o->dp_tx_drop++;
			return NETDEV_TX_OK;
		}
		break;
	}
	gem = v->gem_by_pcp[pcp];
	for (i = 0; !gem && i < 8; i++)
		gem = v->gem_by_pcp[i];
	g = gem ? dp_gem(t, gem) : NULL;
	if (!g || g->direction == G2425G_GEM_DS)
		goto drop_unlock;
	chan = onu_tcont_chan(o, g->alloc_id);
	queue = g->us_priority_queue <= 7 ? g->us_priority_queue : 0;
	rcu_read_unlock();
	if (chan < 0)
		goto drop;

	msg[0] = FIELD_PREP(PON_MSG_GEM, gem) | FIELD_PREP(PON_TXMSG_CHAN, chan) |
		 FIELD_PREP(PON_TXMSG_QUEUE, queue);
	msg[1] = FIELD_PREP(PON_TXMSG_FPORT, PON_TXMSG_FPORT_GDM2);
	len = skb->len;
	if (xmit(skb, msg))
		goto drop;
	o->dp_tx_data++;
	DEV_STATS_INC(nd, tx_packets);
	DEV_STATS_ADD(nd, tx_bytes, len);
	return NETDEV_TX_OK;

drop_unlock:
	rcu_read_unlock();
drop:
	o->dp_tx_drop++;
	DEV_STATS_INC(nd, tx_dropped);
	dev_kfree_skb_any(skb);
	return NETDEV_TX_OK;
}

/*
 * econet-eth (process context, under its offload mutex): where a flow the
 * router sends on pon0 with VLAN @vid goes, picked as onu_ndev_xmit() picks
 * it for every frame. RCU and READ_ONCE only: never o->lock.
 */
static int onu_flow_egress(void *arg, u16 vid, struct en75_pon_egress *e)
{
	struct gpon_onu *o = arg;
	const struct g2425g_omci_gem *g;
	const struct g2425g_omci_vlan *v;
	const struct onu_dp_tbl *t;
	u16 gem = 0, net_vid;
	int chan, pcp = 0, ret = -ENOENT;
	unsigned int i;

	if (!READ_ONCE(o->dp_up) || READ_ONCE(o->ctl.pp.state) != ONU_O5)
		goto out;
	rcu_read_lock();
	t = rcu_dereference(o->tbl);
	v = t ? dp_vlan_us(t, true, vid) : NULL;
	if (!v)
		goto unlock;
	if (v->pcp_mode == G2425G_PCP_FIXED)
		pcp = v->pcp & 7;
	switch (v->action) {
	case G2425G_VLAN_TRANSLATE:
		net_vid = v->net_vid;
		break;
	case G2425G_VLAN_TRANSPARENT:
		net_vid = vid;
		break;
	default:	/* drop, or a push onto an already tagged frame */
		goto unlock;
	}
	if (net_vid < 1 || net_vid > 4094)
		goto unlock;	/* untagged on the wire: not encoded */
	gem = v->gem_by_pcp[pcp];
	for (i = 0; !gem && i < 8; i++)
		gem = v->gem_by_pcp[i];
	g = gem ? dp_gem(t, gem) : NULL;
	if (!g || g->direction == G2425G_GEM_DS)
		goto unlock;
	chan = onu_tcont_chan(o, g->alloc_id);
	if (chan <= 0 || chan > 31)	/* 0 is the OMCC's */
		goto unlock;
	e->tci = (pcp << VLAN_PRIO_SHIFT) | net_vid;
	e->gem = gem;
	e->chan = chan;
	e->queue = g->us_priority_queue <= 7 ? g->us_priority_queue : 0;
	ret = 0;
unlock:
	rcu_read_unlock();
out:
	if (ret)
		o->flow_miss++;
	else
		o->flow_ok++;
	return ret;
}

/* the GEM ports, T-CONTs or VLAN rules changed, or the data path went
 * down: unbind the flows (any context; the flush itself sleeps) */
static void onu_flow_flush_work(struct work_struct *w)
{
	struct gpon_onu *o = container_of(w, struct gpon_onu, flow_flush_work);

	if (READ_ONCE(o->flow_on) && o->flow_flush) {
		o->flow_flush();
		o->flow_flushes++;
	}
}

static void onu_flow_changed(struct gpon_onu *o)
{
	if (READ_ONCE(o->flow_on))
		schedule_work(&o->flow_flush_work);
}

/* after pon0 is registered, outside o->lock */
static void onu_flow_start(struct gpon_onu *o)
{
	int ret;

	if (!hw_nat || !o->ndev)
		return;
	o->flow_set = symbol_get(en75_pon_flow_set);
	o->flow_flush = symbol_get(en75_pon_flow_flush);
	if (!o->flow_set || !o->flow_flush)
		goto put;
	ret = o->flow_set(o->ndev, onu_flow_egress, o);
	if (!ret) {
		WRITE_ONCE(o->flow_on, true);
		dev_info(o->dev, "pon0: hardware NAT through the PPE\n");
		return;
	}
	dev_info(o->dev, "pon0: no hardware NAT (%d)\n", ret);
put:
	if (o->flow_set)
		symbol_put(en75_pon_flow_set);
	if (o->flow_flush)
		symbol_put(en75_pon_flow_flush);
	o->flow_set = NULL;
	o->flow_flush = NULL;
}

/* before pon0 goes away, outside o->lock */
static void onu_flow_stop(struct gpon_onu *o)
{
	if (READ_ONCE(o->flow_on)) {
		o->flow_set(NULL, NULL, NULL);	/* unbinds its flows */
		WRITE_ONCE(o->flow_on, false);
	}
	cancel_work_sync(&o->flow_flush_work);
	if (o->flow_set) {
		symbol_put(en75_pon_flow_set);
		symbol_put(en75_pon_flow_flush);
		o->flow_set = NULL;
		o->flow_flush = NULL;
	}
}

static int onu_ndev_open(struct net_device *nd)
{
	netif_start_queue(nd);
	return 0;
}

static int onu_ndev_stop(struct net_device *nd)
{
	netif_stop_queue(nd);
	return 0;
}

/*
 * rx and tx from the fibre port's own counters: the hardware NAT forwards
 * most frames without this driver. They hold the frames of the functions
 * above too, so they replace what those counted. Drops stay ours.
 */
static void onu_ndev_get_stats64(struct net_device *nd, struct rtnl_link_stats64 *s)
{
	struct gpon_onu *o = ((struct onu_ndev *)netdev_priv(nd))->o;

	netdev_stats_to_stats64(s, &nd->stats);
	if (o->pon_stats)
		o->pon_stats(s);
}

static const struct net_device_ops onu_ndev_ops = {
	.ndo_open = onu_ndev_open,
	.ndo_stop = onu_ndev_stop,
	.ndo_start_xmit = onu_ndev_xmit,
	.ndo_set_mac_address = eth_mac_addr,
	.ndo_validate_addr = eth_validate_addr,
	.ndo_get_stats64 = onu_ndev_get_stats64,
};

/* after pon0 is gone */
static void onu_ndev_put_stats(struct gpon_onu *o)
{
	if (o->pon_stats)
		symbol_put(en75_pon_get_stats64);
	o->pon_stats = NULL;
}

static int onu_ndev_create(struct gpon_onu *o)
{
	struct net_device *nd, *base;
	u8 addr[ETH_ALEN];
	int ret;

	nd = alloc_netdev(sizeof(struct onu_ndev), G2425G_PON_NETDEV, NET_NAME_PREDICTABLE, ether_setup);
	if (!nd)
		return -ENOMEM;
	((struct onu_ndev *)netdev_priv(nd))->o = o;
	nd->netdev_ops = &onu_ndev_ops;
	nd->max_mtu = 1980;
	nd->priv_flags |= IFF_LIVE_ADDR_CHANGE;
	/* the router's base MAC (eth0) + 1, as a WAN port's */
	base = dev_get_by_name(&init_net, "eth0");
	if (base && is_valid_ether_addr(base->dev_addr)) {
		ether_addr_copy(addr, base->dev_addr);
		eth_addr_inc(addr);
		eth_hw_addr_set(nd, addr);
	} else {
		eth_hw_addr_random(nd);
	}
	if (base)
		dev_put(base);
	SET_NETDEV_DEV(nd, o->dev);
	netif_carrier_off(nd);
	o->pon_stats = symbol_get(en75_pon_get_stats64);
	ret = register_netdev(nd);
	if (ret) {
		onu_ndev_put_stats(o);
		free_netdev(nd);
		return ret;
	}
	WRITE_ONCE(o->ndev, nd);
	return 0;
}

/* data GEM ports valid in the MAC = the committed table (o->lock held) */
static void onu_gem_sync(struct gpon_onu *o, bool o5)
{
	const struct onu_dp_tbl *t = rcu_dereference_protected(o->tbl, lockdep_is_held(&o->lock));
	DECLARE_BITMAP(want, GPON_MAX_GEM_ID);
	int omcc = READ_ONCE(o->omcc_rx_port);
	unsigned int i, port;

	bitmap_zero(want, GPON_MAX_GEM_ID);
	if (t && o->mac_on && o5 && o->dp_up)
		for (i = 0; i < t->ngem; i++)
			if (t->gem[i].port_id != omcc && t->gem[i].port_id < GPON_MAX_GEM_ID)
				set_bit(t->gem[i].port_id, want);
	for_each_set_bit(port, o->gem_data, GPON_MAX_GEM_ID)
		if (!test_bit(port, want)) {
			if (o->mac_on)
				hw_gem_port(o, port, false);
			clear_bit(port, o->gem_data);
			clear_bit(port, o->gem_valid);
		}
	for_each_set_bit(port, want, GPON_MAX_GEM_ID)
		if (!test_bit(port, o->gem_data)) {
			int ret = hw_gem_port(o, port, true);

			if (ret) {
				dev_warn(o->dev, "GEM %u: MAC write failed (%d)\n", port, ret);
				continue;
			}
			set_bit(port, o->gem_data);
			set_bit(port, o->gem_valid);
			onu_log(o, false, "GEM %u valid (data%s)", port,
				 test_bit(port, o->gem_encrypt) ? ", AES" : "");
		}
}

/* kmod-g2425g-omci: omcid committed a datapath (process context) */
static void onu_dp_commit(void *arg, const struct g2425g_omci_gem *gem, unsigned int ngem,
			  const struct g2425g_omci_vlan *vl, unsigned int nvl)
{
	struct gpon_onu *o = arg;
	struct onu_dp_tbl *t = kzalloc(sizeof(*t), GFP_KERNEL), *old;

	if (!t)
		return;
	t->ngem = min(ngem, (unsigned int)ONU_DP_MAX);
	t->nvl = min(nvl, (unsigned int)ONU_DP_MAX);
	memcpy(t->gem, gem, t->ngem * sizeof(*gem));
	memcpy(t->vl, vl, t->nvl * sizeof(*vl));
	mutex_lock(&o->lock);
	old = rcu_dereference_protected(o->tbl, lockdep_is_held(&o->lock));
	rcu_assign_pointer(o->tbl, t);
	o->dp_commits++;
	onu_gem_sync(o, o->ctl.pp.state == ONU_O5);
	mutex_unlock(&o->lock);
	onu_log(o, false, "datapath from omcid: %u GEM ports, %u VLAN rules", t->ngem, t->nvl);
	onu_flow_changed(o);
	if (old)
		kfree_rcu(old, rcu);
}

static void onu_pon_rx(void *arg, struct sk_buff *skb, const u32 *msg)
{
	struct gpon_onu *o = arg;
	u16 gem = FIELD_GET(PON_MSG_GEM, msg[0]);
	int omcc = READ_ONCE(o->omcc_rx_port);
	typeof(&g2425g_omci_rx) rx = READ_ONCE(o->omci_rx);

	o->dp_rx++;
	o->dp_last_gem = gem;
	if (msg[0] & PON_RXMSG_ERR) {
		o->dp_rx_bad++;
	} else if (omcc >= 0 && gem == omcc && rx) {
		o->dp_rx_omci++;
		rx(gem, skb->data, skb->len);
	} else if (onu_rx_data(o, gem, skb)) {
		return;		/* handed to pon0 */
	} else {
		o->dp_rx_other++;
	}
	dev_kfree_skb_any(skb);
}

/* kmod-g2425g-omci write(): one frame from omcid, trailer included */
static int onu_omci_xmit(void *arg, u16 port, const void *frame, size_t len)
{
	struct gpon_onu *o = arg;
	u32 msg[4] = { 0 };
	struct sk_buff *skb;
	int ret;

	/* stock remove_omci_crc_if_exist(): the MAC appends the CRC itself */
	if (len == OMCI_BASELINE_LEN)
		len -= OMCI_TRAILER_CRC;
	skb = alloc_skb(len + NET_IP_ALIGN + 64, GFP_KERNEL);
	if (!skb)
		return -ENOMEM;
	skb_reserve(skb, NET_IP_ALIGN);
	skb_put_data(skb, frame, len);

	mutex_lock(&o->lock);
	if (!o->dp_up || READ_ONCE(o->omcc_rx_port) != port || !o->ctl.laser_on ||
	    o->ctl.pp.state != ONU_O5) {
		mutex_unlock(&o->lock);
		kfree_skb(skb);
		return -ENOLINK;
	}
	/* stock gwan_prepare_tx_message() for the OMCI interface */
	msg[0] = FIELD_PREP(PON_MSG_GEM, port) | PON_MSG_OAM |
		 FIELD_PREP(PON_TXMSG_QUEUE, 7);
	msg[1] = FIELD_PREP(PON_TXMSG_FPORT, PON_TXMSG_FPORT_GDM2);
	ret = o->pon_xmit(skb, msg);
	if (ret) {
		o->dp_tx_err++;
		kfree_skb(skb);
	} else {
		o->dp_tx++;
	}
	mutex_unlock(&o->lock);
	return ret;
}

static void onu_dp_get_syms(struct gpon_onu *o)
{
	if (!o->pon_attach) {
		o->pon_attach = symbol_get(en75_pon_attach);
		o->pon_detach = symbol_get(en75_pon_detach);
		o->pon_xmit = symbol_get(en75_pon_xmit);
		if (!o->pon_attach || !o->pon_detach || !o->pon_xmit) {
			if (o->pon_attach)
				symbol_put(en75_pon_attach);
			if (o->pon_detach)
				symbol_put(en75_pon_detach);
			if (o->pon_xmit)
				symbol_put(en75_pon_xmit);
			o->pon_attach = NULL;
			o->pon_detach = NULL;
			o->pon_xmit = NULL;
		}
	}
	if (!o->omci_rx) {
		o->omci_rx = symbol_get(g2425g_omci_rx);
		o->omci_set_xmit = symbol_get(g2425g_omci_set_xmit);
		if (!o->omci_rx || !o->omci_set_xmit) {
			if (o->omci_rx)
				symbol_put(g2425g_omci_rx);
			if (o->omci_set_xmit)
				symbol_put(g2425g_omci_set_xmit);
			o->omci_rx = NULL;
			o->omci_set_xmit = NULL;
		}
	}
}

static void onu_dp_put_syms(struct gpon_onu *o)
{
	if (o->omci_rx) {
		symbol_put(g2425g_omci_rx);
		symbol_put(g2425g_omci_set_xmit);
		o->omci_rx = NULL;
		o->omci_set_xmit = NULL;
	}
	if (o->pon_attach) {
		symbol_put(en75_pon_attach);
		symbol_put(en75_pon_detach);
		symbol_put(en75_pon_xmit);
		o->pon_attach = NULL;
		o->pon_detach = NULL;
		o->pon_xmit = NULL;
	}
}

/* O5 entry: called with o->lock held */
static void onu_dp_up(struct gpon_onu *o)
{
	int ret;

	if (!omci_path || o->dp_up || !o->mac_on)
		return;
	onu_dp_get_syms(o);
	if (!o->pon_attach) {
		dev_warn(o->dev, "O5: econet-eth has no PON client API, no GEM datapath\n");
		return;
	}
	ret = o->pon_attach(onu_pon_rx, o);
	if (ret) {
		dev_warn(o->dev, "O5: QDMA1 attach failed (%d), no GEM datapath\n", ret);
		return;
	}
	o->dp_up = true;
	/* kmod-g2425g-omci loaded after the probe: the transmit hook takes
	 * the OMCI tx_lock, which ranks above o->lock (onu_omci_xmit), so
	 * onu_poll installs it once o->lock is dropped */
	if (o->omci_set_xmit && !o->xmit_hooked)
		o->xmit_pending = true;
	/* stock O4 -> O5: gponDevMbiStop(XPON_DISABLE), MAC <-> frame engine */
	mac_rmw(o, GPON_MBI_MPI_STOP, MBI_TX_STOP | MBI_RX_STOP, 0);
	onu_log(o, false, "O5: GEM datapath up (mbi/mpi=%#x), OMCI %s",
		 mac_rd(o, GPON_MBI_MPI_STOP), o->omci_rx ? "to omcid" : "provider absent");
}

/* leaving O5, laser off or teardown: called with o->lock held */
static void onu_dp_down(struct gpon_onu *o)
{
	WRITE_ONCE(o->omcc_rx_port, -1);
	if (!o->dp_up)
		return;
	if (o->mac_on)
		mac_rmw(o, GPON_MBI_MPI_STOP, MBI_TX_STOP | MBI_RX_STOP,
			MBI_TX_STOP | MBI_RX_STOP);
	o->pon_detach();
	o->dp_up = false;
	onu_flow_changed(o);
	onu_log(o, false, "GEM datapath down (rx %u, omci %u, tx %u)",
		 o->dp_rx, o->dp_rx_omci, o->dp_tx);
}

static void hw_tcont_slot(struct gpon_onu *o, int n, u16 alloc_id, bool valid);
static void onu_qdma_txbuf(struct gpon_onu *o);
#define GPON_TCONT_SLOTS		16

/*
 * PHY oper state 3 (the O5 preamble length) rather than 2 (the O3/O4 one)
 * in O3 or O4. O3 follows the controller (enum onu_o3_preamble), O4 the
 * o4_phy_oper parameter.
 */
static bool onu_o3o4_operation(const struct gpon_onu *o, enum onu_state state)
{
	return state == ONU_O3 ? !o->o3_preranged : o4_phy_oper == 3;
}

static void hw_set_o3_preamble(void *hw, bool preranged)
{
	struct gpon_onu *o = hw;

	o->o3_preranged = preranged;
}

static void hw_set_activation(void *hw, enum onu_state state)
{
	struct gpon_onu *o = hw;
	int i;

	if (!o->mac_on)
		return;
	/* reference order: the PHY formatter first, then the MAC state */
	switch (state) {
	case ONU_O3:
	case ONU_O4:
		if (state == ONU_O3)
			onu_set_internal_delay(o);
		if (o->t3_valid)
			airoha_xpon_phy_set_gpon_extended_preamble(o->phy, o->t3[0], o->t3[1]);
		airoha_xpon_phy_set_gpon_oper_state(o->phy, onu_o3o4_operation(o, state) ?
			AIROHA_XPON_PHY_GPON_OPER_OPERATION : AIROHA_XPON_PHY_GPON_OPER_RANGING);
		break;
	case ONU_O5:
		airoha_xpon_phy_set_gpon_oper_state(o->phy, AIROHA_XPON_PHY_GPON_OPER_OPERATION);
		break;
	default:
		airoha_xpon_phy_set_gpon_oper_state(o->phy, AIROHA_XPON_PHY_GPON_OPER_DISABLED);
		break;
	}
	if (state == ONU_O3 && o3_int_clear)
		mac_wr(o, GPON_INT_STATUS, ~0U);
	mac_wr(o, GPON_ACTIVATION_ST, state & ACTIVATION_MASK);
	if (state == ONU_O5) {
		onu_dp_up(o);
		onu_gem_sync(o, true);
		if (o->ndev && o->dp_up)
			netif_carrier_on(o->ndev);
		/* logs, so last: nothing may print before the MAC is in O5 */
		onu_note_o5_timing(o);
	} else {
		if (o->ndev)
			netif_carrier_off(o->ndev);
		onu_gem_sync(o, false);
		onu_dp_down(o);
		if (state <= ONU_O2) {
			bitmap_zero(o->gem_encrypt, GPON_MAX_GEM_ID);
			bitmap_zero(o->gem_valid, GPON_MAX_GEM_ID);
			for (i = 1; i < GPON_TCONT_SLOTS; i++) {
				hw_tcont_slot(o, i, 0, false);
				WRITE_ONCE(o->tcont_alloc[i], 0xffff);
			}
			onu_qdma_txbuf(o);
			onu_flow_changed(o);
		}
	}
	if (state == ONU_O2) {
		mac_wr(o, GPON_RSP_TIME, GPON_RSP_TIME_ACT_EN7528);
		o->byte_delay = o->bit_delay = 0;
		mac_wr(o, GPON_EQD, 0);
		airoha_xpon_phy_set_gpon_bit_delay(o->phy, 0);
	}
}

static void hw_set_serial(void *hw, const u8 *sn)
{
	struct gpon_onu *o = hw;

	if (!o->mac_on)
		return;
	/* gponDevSetSerialNumber(): sn[0] in bits 31:24, sn[7] in bits 7:0 */
	mac_wr(o, GPON_VENDOR_ID, sn ? get_unaligned_be32(sn) : 0);
	mac_wr(o, GPON_VS_SN, sn ? get_unaligned_be32(sn + 4) : 0);
}

static int hw_set_burst(void *hw, const struct onu_burst_overhead *uo)
{
	struct gpon_onu *o = hw;
	u8 guard = guard_bits ? guard_bits : (uo->guard_bits ?: GPON_PHY_GUARD_BIT_NUM);
	int ret;

	/* EN7528 has no guard override in the reference match data */
	ret = airoha_xpon_phy_set_gpon_overhead(o->phy, guard, uo->t1_bits, uo->t2_bits,
						uo->t3_pattern, uo->delimiter);
	if (ret)
		return ret;
	mac_wr(o, GPON_PLOu_GUARD_BIT, guard);
	mac_wr(o, GPON_PLOu_PRMBL_TYPE1_2, (u32)uo->t1_bits << 16 | uo->t2_bits);
	mac_wr(o, GPON_PRE_ASSIGNED_DLY, (uo->pre_eqd ? PRE_DLY_EN : 0) |
	       (uo->pre_delay & PRE_DLY_MASK));
	return 0;
}

static void hw_set_t3(void *hw, u8 o3_t3, u8 o5_t3)
{
	struct gpon_onu *o = hw;
	u32 v = BIT(24) | (u32)o5_t3 << 8 | o3_t3;
	u8 act;

	o->t3[0] = o3_t3;
	o->t3[1] = o5_t3;
	o->t3_valid = true;
	if (!o->mac_on)
		return;
	act = mac_rd(o, GPON_ACTIVATION_ST) & ACTIVATION_MASK;
	/*
	 * The OLT repeats Extended_Burst_Length every discovery cycle, and the
	 * engine sees it again in O3. Rewriting G_PLOu_PRMBL_TYPE3 while the
	 * MAC is in O3 (even with the same value) stops it decoding the
	 * downstream for the rest of the O3 window: no PLOAM, no SN grant
	 * (bisected 2026-12-05). Stock writes it at O2 only.
	 * So in O3/O4 touch nothing unless the value really changes.
	 */
	if (act >= ONU_O3 && act <= ONU_O4) {
		if (mac_rd(o, GPON_PLOu_PRMBL_TYPE3) == v)
			return;
		onu_log(o, false, "EBL changed in O%u: PRMBL_TYPE3 %#x -> %#x",
			 act, mac_rd(o, GPON_PLOu_PRMBL_TYPE3), v);
	}
	/* G_PLOu_PRMBL_TYPE3: bit 24 EBL enable, 15:8 O5, 7:0 O3/O4 */
	mac_wr(o, GPON_PLOu_PRMBL_TYPE3, v);
	/*
	 * The PHY call also selects the ranging formatter: only from O3 on.
	 * In O2 it is applied on the O3 transition (hw_set_activation).
	 */
	if (act >= ONU_O3 && act <= ONU_O4) {
		airoha_xpon_phy_set_gpon_extended_preamble(o->phy, o3_t3, o5_t3);
		/* the PHY helper selects state 2 (stock's choice in O3/O4) */
		if (onu_o3o4_operation(o, act))
			airoha_xpon_phy_set_gpon_oper_state(o->phy, AIROHA_XPON_PHY_GPON_OPER_OPERATION);
	}
}

static void hw_tcont0(struct gpon_onu *o, u16 alloc_id, bool valid);

static void hw_set_onu_id(void *hw, u8 onu_id)
{
	struct gpon_onu *o = hw;

	if (!o->mac_on)
		return;
	mac_wr(o, GPON_ONU_ID, onu_id == ONU_ID_UNASSIGNED ? ONU_ID_UNASSIGNED :
	       ONU_ID_VLD | (onu_id & ONU_ID_MASK));
	/*
	 * Stock writes T-CONT 0 = default Alloc-ID (= ONU-ID) | valid together
	 * with the ONU-ID. Without it the MAC ignores the OLT's O5 grants to
	 * the default Alloc-ID (PLOAMu, Encryption_Key) until Configure_Port-ID,
	 * and the OLT deactivates the ONU tens of ms after ranging.
	 */
	hw_tcont0(o, onu_id, onu_id != ONU_ID_UNASSIGNED);
}

static void hw_set_bit_delay(struct gpon_onu *o, u32 bit_delay)
{
	int ret = airoha_xpon_phy_set_gpon_bit_delay(o->phy, bit_delay & 7);

	if (ret)
		dev_warn(o->dev, "PHY bit delay %u: %d\n", bit_delay & 7, ret);
}

static void hw_set_eqd(void *hw, u32 eqd)
{
	struct gpon_onu *o = hw;

	onu_eqd_split(eqd, &o->byte_delay, &o->bit_delay);
	mac_wr(o, GPON_EQD, o->byte_delay);
	hw_set_bit_delay(o, o->bit_delay);
}

/*
 * gpon_cb_adjust_eqd_o5() of the reference: stock ploam_eqd_adjustment()
 * arithmetic (onu-timing.h) with o5_eqd_mode=0; by default (1) it is
 * written as in O4.
 */
static void hw_adjust_eqd(void *hw, u32 cur_eqd, u32 new_eqd)
{
	struct gpon_onu *o = hw;
	int delta = (int)new_eqd - (int)cur_eqd;
	u32 sync, psync = 0;
	bool ps;

	if (!delta)
		return;
	sync = mac_rd(o, GPON_DBG_TX_SYNC_OFFSET) & DBG_TX_SYNC_OFFSET_MASK;
	if (o5_eqd_mode == 1)
		onu_eqd_split(new_eqd, &o->byte_delay, &o->bit_delay);
	else
		onu_eqd_o5_stock(&o->byte_delay, &o->bit_delay, sync, delta);
	mac_wr(o, GPON_EQD, o->byte_delay);
	hw_set_bit_delay(o, o->bit_delay);
	o->o5_eqd_changes++;
	ps = !onu_psync(o, &psync);
	onu_log(o, false, "O5 EqD %u -> %u: byte_delay=%u bit_delay=%u sync=%u%s psync=%d",
		 cur_eqd, new_eqd, o->byte_delay, o->bit_delay, sync,
		 o5_eqd_mode == 1 ? " (as O4)" : "", ps ? (int)psync : -1);
}

static void hw_us_fec(void *hw, bool on)
{
	struct gpon_onu *o = hw;

	if (o->mac_on)
		mac_rmw(o, GPON_GBL_CFG, GBL_CFG_US_FEC_EN, on ? GBL_CFG_US_FEC_EN : 0);
}

static int hw_ploam_tx(void *hw, const u32 w[ONU_PLOAM_WORDS], int times)
{
	struct gpon_onu *o = hw;
	bool ready = false, los = true;
	u32 sts;
	int t, ret;

	if (!o->mac_on || airoha_xpon_phy_get_link_state(o->phy, &ready, &los) ||
	    !ready || los)
		return -ENOLINK;
	for (t = 0; t < times; t++) {
		ret = readl_poll_timeout_atomic(o->mac + GPON_PLOAMu_FIFO_STS, sts,
						(sts & PLOAMu_FIFO_AVAIL_MASK) >= ONU_PLOAM_WORDS,
						1, GPON_PLOAM_TX_TIMEOUT_US);
		if (ret)
			return ret;
		mac_wr(o, GPON_PLOAMu_WDATA, w[0]);
		mac_wr(o, GPON_PLOAMu_WDATA, w[1]);
		mac_wr(o, GPON_PLOAMu_WDATA, w[2]);
	}
	return 0;
}

static int hw_gem_port(struct gpon_onu *o, u16 port, bool valid)
{
	u32 sts;
	int retry, ret = -EIO;

	if (port >= GPON_MAX_GEM_ID)
		return -EINVAL;
	for (retry = 0; retry < 3; retry++) {
		/* gponDevSetGemInfo(): valid, and AES per Encrypted_Port-ID */
		mac_wr(o, GPON_GEM_PORT_CFG, GEM_CMD_WRITE | port | (valid ? GEM_VALID : 0) |
		       (valid && test_bit(port, o->gem_encrypt) ? GEM_ENCRYPT : 0));
		udelay(1);
		ret = readl_poll_timeout_atomic(o->mac + GPON_GEM_PORT_STS, sts,
						sts & GEM_CMD_DONE, 1, GPON_CMD_TIMEOUT_US);
		if (ret)
			continue;
		mac_wr(o, GPON_GEM_PORT_CFG, port);
		udelay(1);
		ret = readl_poll_timeout_atomic(o->mac + GPON_GEM_PORT_STS, sts,
						sts & GEM_CMD_DONE, 1, GPON_CMD_TIMEOUT_US);
		if (!ret && !!(sts & GEM_STS_VALID) == valid)
			return 0;
		ret = ret ?: -EIO;
		usleep_range(10, 20);
	}
	return ret;
}

static void hw_tcont0(struct gpon_onu *o, u16 alloc_id, bool valid)
{
	mac_rmw(o, GPON_TCONT_ID_0_1, TCONT_ID_MASK | TCONT0_VALID,
		valid ? (alloc_id & TCONT_ID_MASK) | TCONT0_VALID : 0);
}

/*
 * T-CONT slot n (0..15): G_TCONT_ID_<2k>_<2k+1> at 0x020 + 4 * (n / 2),
 * the even slot in bits 15:0 (11:0 Alloc-ID, 15 valid), the odd one in
 * 31:16. Slot 0 is the default Alloc-ID (= ONU-ID). The slot number is the
 * QDMA/GDM2 upstream channel. An invalid slot reads 0x00ff (stock
 * gponDevResetAllocId).
 */

static void hw_tcont_slot(struct gpon_onu *o, int n, u16 alloc_id, bool valid)
{
	u32 reg = GPON_TCONT_ID_0_1 + 4 * (n / 2), sh = (n & 1) ? 16 : 0;

	mac_rmw(o, reg, 0xffffU << sh,
		(valid ? (alloc_id & TCONT_ID_MASK) | TCONT0_VALID : 0x00ff) << sh);
}

static u32 hw_tcont_slot_rd(struct gpon_onu *o, int n)
{
	return (mac_rd(o, GPON_TCONT_ID_0_1 + 4 * (n / 2)) >> ((n & 1) ? 16 : 0)) & 0xffff;
}

/*
 * Assign_Alloc-ID (type 1 = GEM): put the Alloc-ID in a free slot so the
 * MAC answers its grants (idle GEM frames until a queue has data); type 255
 * removes it. Returns the slot, or a negative error.
 */
static int hw_alloc_id(void *hw, u16 alloc_id, bool allocate)
{
	struct gpon_onu *o = hw;
	int n, free_n = -1;

	if (!o->mac_on)
		return -ENODEV;
	for (n = 1; n < GPON_TCONT_SLOTS; n++) {
		u32 v = hw_tcont_slot_rd(o, n);

		if ((v & TCONT0_VALID) && (v & TCONT_ID_MASK) == alloc_id) {
			if (!allocate) {
				hw_tcont_slot(o, n, 0, false);
				WRITE_ONCE(o->tcont_alloc[n], 0xffff);
				onu_qdma_txbuf(o);
				onu_flow_changed(o);
			} else {
				WRITE_ONCE(o->tcont_alloc[n], alloc_id);
			}
			return n;
		}
		if (!(v & TCONT0_VALID) && free_n < 0)
			free_n = n;
	}
	if (!allocate)
		return 0;
	if (free_n < 0)
		return -ENOSPC;
	hw_tcont_slot(o, free_n, alloc_id, true);
	WRITE_ONCE(o->tcont_alloc[free_n], alloc_id);
	onu_qdma_txbuf(o);
	onu_flow_changed(o);
	return free_n;
}

static int hw_omci_gem(void *hw, u16 port, bool valid, u8 onu_id)
{
	struct gpon_onu *o = hw;
	u32 reg;
	int ret;

	if (!o->mac_on)
		return -ENODEV;
	if (!valid) {
		WRITE_ONCE(o->omcc_rx_port, -1);
		mac_wr(o, GPON_OMCI_ID, 0);
		clear_bit(port, o->gem_valid);
		return hw_gem_port(o, port, false);
	}
	if (onu_id == ONU_ID_UNASSIGNED)
		return -EINVAL;
	/* reference: OMCC T-CONT 0 = default Alloc-ID (= ONU-ID), GEM, OMCI_ID */
	hw_tcont0(o, onu_id, true);
	ret = hw_gem_port(o, port, true);
	if (ret)
		return ret;
	reg = OMCI_PORT_VLD | (port & OMCI_GPID_MASK);
	mac_wr(o, GPON_OMCI_ID, reg);
	if ((mac_rd(o, GPON_OMCI_ID) & (OMCI_PORT_VLD | OMCI_GPID_MASK)) != reg) {
		hw_gem_port(o, port, false);
		return -EIO;
	}
	WRITE_ONCE(o->omcc_rx_port, port);
	set_bit(port, o->gem_valid);
	return 0;
}

/*
 * Encrypted_Port-ID: stock records the AES flag per GEM port and, when the
 * port already exists, rewrites it (gwan_config_gemport ENCRYPTION).
 */
static void hw_gem_encrypt(void *hw, u16 port, bool on)
{
	struct gpon_onu *o = hw;

	if (port >= GPON_MAX_GEM_ID)
		return;
	if (on)
		set_bit(port, o->gem_encrypt);
	else
		clear_bit(port, o->gem_encrypt);
	if (o->mac_on && test_bit(port, o->gem_valid) && hw_gem_port(o, port, true))
		dev_warn(o->dev, "GEM %u: AES %s not applied\n", port, on ? "on" : "off");
}

static int hw_aes_new_key(void *hw, u8 key[ONU_AES_KEY_LEN])
{
	struct gpon_onu *o = hw;
	int i;

	get_random_bytes(key, ONU_AES_KEY_LEN);
	/* shadow key registers hold the least significant word first */
	for (i = 0; i < 4; i++)
		mac_wr(o, GPON_AES_SHADOW_KEY0 + i * 4, get_unaligned_be32(key + (3 - i) * 4));
	mac_wr(o, GPON_AES_CFG, 0);
	return 0;
}

static void hw_aes_switch(void *hw, u32 superframe)
{
	struct gpon_onu *o = hw;

	mac_wr(o, GPON_AES_CFG, superframe & AES_KEY_SWITCH_CNT_MASK);
}

static int hw_read_bip(void *hw, u32 *count)
{
	struct gpon_onu *o = hw;

	int ret = airoha_xpon_phy_take_gpon_bip(o->phy, count);

	if (!ret) {
		o->bip_errors += *count;
		o->bip_valid = true;
	}
	return ret;
}

static void hw_event(void *hw, bool crit, const char *msg)
{
	struct gpon_onu *o = hw;

	onu_log(o, crit, "%s", msg);
}

static u32 hw_ploam_pending(void *hw)
{
	return (mac_rd(hw, GPON_PLOAMd_FIFO_STS) & PLOAMd_FIFO_USED_MASK) / ONU_PLOAM_WORDS;
}

static const struct onu_hw_ops onu_hw_ops = {
	.ploam_pending = hw_ploam_pending,
	.laser = hw_laser,
	.dark_check = hw_dark_check,
	.optics_ready = hw_optics_ready,
	.mpi_tx = hw_mpi_tx,
	.set_activation = hw_set_activation,
	.set_serial = hw_set_serial,
	.set_burst = hw_set_burst,
	.set_t3 = hw_set_t3,
	.set_o3_preamble = hw_set_o3_preamble,
	.set_onu_id = hw_set_onu_id,
	.set_eqd = hw_set_eqd,
	.adjust_eqd = hw_adjust_eqd,
	.us_fec = hw_us_fec,
	.ploam_tx = hw_ploam_tx,
	.omci_gem = hw_omci_gem,
	.aes_new_key = hw_aes_new_key,
	.aes_switch = hw_aes_switch,
	.gem_encrypt = hw_gem_encrypt,
	.alloc_id = hw_alloc_id,
	.read_bip = hw_read_bip,
	.event = hw_event,
};

/* ------------------------------------------------------------------
 * Identity
 * ---------------------------------------------------------------- */

static int onu_read_ri(u8 sn[8], u8 passwd[10])
{
	static const char *const parts[] = { "ri", "riback" };
	struct mtd_info *mtd;
	size_t got = 0;
	u8 *buf;
	int i, ret = -ENODEV;

	buf = kzalloc(ONU_RI_RECORD_LEN, GFP_KERNEL);
	if (!buf)
		return -ENOMEM;
	for (i = 0; i < ARRAY_SIZE(parts); i++) {
		mtd = get_mtd_device_nm(parts[i]);
		if (IS_ERR(mtd)) {
			ret = PTR_ERR(mtd);
			continue;
		}
		/* read only; -EUCLEAN = corrected bit flips, data good */
		ret = mtd_read(mtd, 0, ONU_RI_RECORD_LEN, &got, buf);
		put_mtd_device(mtd);
		if (ret == -EUCLEAN)
			ret = 0;
		if (!ret && got != ONU_RI_RECORD_LEN)
			ret = -EIO;
		if (!ret)
			ret = onu_parse_ri(buf, ONU_RI_RECORD_LEN, sn, passwd);
		if (!ret)
			break;
	}
	kfree_sensitive(buf);
	return ret;
}

/* Caller holds o->lock. @ovr may be NULL (ri only). */
static int onu_load_identity(struct gpon_onu *o, const struct onu_identity_text *ovr)
{
	u8 sn[8], pw[10], ri_sn[8], ri_pw[10];
	bool have_ri = false;
	enum onu_identity_source src;
	int ret;

	if (identity_ri && (!ovr || !ovr->has_serial || !ovr->has_password))
		have_ri = !onu_read_ri(ri_sn, ri_pw);
	if (ovr && ovr->has_serial)
		memcpy(sn, ovr->sn, 8);
	else if (have_ri)
		memcpy(sn, ri_sn, 8);
	else
		goto none;
	if (ovr && ovr->has_password)
		memcpy(pw, ovr->passwd, 10);
	else if (have_ri)
		memcpy(pw, ri_pw, 10);
	else
		goto none;

	if (ovr && ovr->has_serial && ovr->has_password)
		src = ONU_ID_SRC_UCI;
	else if (ovr && (ovr->has_serial || ovr->has_password))
		src = ONU_ID_SRC_MIXED;
	else
		src = ONU_ID_SRC_RI;
	ret = onu_ctl_set_identity(&o->ctl, sn, pw, src);
	memzero_explicit(sn, sizeof(sn));
	memzero_explicit(pw, sizeof(pw));
	memzero_explicit(ri_sn, sizeof(ri_sn));
	memzero_explicit(ri_pw, sizeof(ri_pw));
	if (!ret)
		dev_info(o->dev, "identity loaded (source %s)\n", onu_identity_source_name(src));
	return ret;
none:
	memzero_explicit(sn, sizeof(sn));
	memzero_explicit(ri_sn, sizeof(ri_sn));
	memzero_explicit(ri_pw, sizeof(ri_pw));
	return -ENODATA;
}

/* ------------------------------------------------------------------
 * MAC start/stop, poll
 * ---------------------------------------------------------------- */

/*
 * Writes stock xpon.ko does outside the GPON MAC before activation, behind
 * a module parameter while it is unknown which of them the burst path
 * needs. Addresses are the EN7528 ones (chip SCU, QDMA1 = WAN QDMA); both
 * blocks belong to other drivers, so only read-modify-write of the bits
 * stock sets, and only on request.
 */
#define EN7528_CHIP_SCU_E4	0x1fa200e4
#define EN7528_CHIP_SCU_EC	0x1fa200ec
#define EN7528_QDMA1_CFG	0x1fb55004
#define EN7528_QDMA1_BUF_USAGE	0x1fb55090
#define QDMA_BUF_USAGE_STOCK	(BIT(31) | (4 << 16) | 0xe0)
#define QDMA_CFG_DMA_EN		(BIT(2) | BIT(0))	/* RX_DMA_EN | TX_DMA_EN */

static struct {
	phys_addr_t pa;
	u32 old;
	bool saved;
} pre_o3_saved[4];

static void onu_rmw_phys(struct gpon_onu *o, int slot, phys_addr_t pa, u32 mask, u32 val)
{
	void __iomem *va = ioremap(pa, 4);
	u32 old;

	if (!va)
		return;
	old = readl(va);
	if (!pre_o3_saved[slot].saved) {
		pre_o3_saved[slot].pa = pa;
		pre_o3_saved[slot].old = old;
		pre_o3_saved[slot].saved = true;
	}
	writel((old & ~mask) | val, va);
	dev_info(o->dev, "stock_pre_o3: %pa %#x -> %#x\n", &pa, old, readl(va));
	iounmap(va);
}

/* put back what onu_stock_pre_o3() changed (teardown) */
static void onu_stock_pre_o3_restore(struct gpon_onu *o)
{
	int i;

	for (i = ARRAY_SIZE(pre_o3_saved) - 1; i >= 0; i--) {
		void __iomem *va;

		if (!pre_o3_saved[i].saved)
			continue;
		va = ioremap(pre_o3_saved[i].pa, 4);
		if (va) {
			writel(pre_o3_saved[i].old, va);
			dev_info(o->dev, "stock_pre_o3: %pa restored to %#x\n",
				 &pre_o3_saved[i].pa, readl(va));
			iounmap(va);
		}
		pre_o3_saved[i].saved = false;
	}
}

static void onu_stock_pre_o3(struct gpon_onu *o)
{
	if (stock_pre_o3 & BIT(0)) {
		onu_rmw_phys(o, 0, EN7528_CHIP_SCU_E4, BIT(8), BIT(8));
		onu_rmw_phys(o, 1, EN7528_CHIP_SCU_EC, BIT(1), BIT(1));
	}
	if (stock_pre_o3 & BIT(1))
		onu_rmw_phys(o, 2, EN7528_QDMA1_BUF_USAGE, ~0U, QDMA_BUF_USAGE_STOCK);
	if (stock_pre_o3 & BIT(2))
		onu_rmw_phys(o, 3, EN7528_QDMA1_CFG, QDMA_CFG_DMA_EN, QDMA_CFG_DMA_EN);
}

/*
 * Stock xpon_reset_qdma_tx_buf (from xmcs_create/remove_tcont_info): the
 * per-channel field of QDMA1 buf_usage_cfg (23:16) becomes
 * min(128 / active T-CONTs, 32), the count kept at least 1; bit 29 is what
 * stock's QDMA init adds. The activation value (4) stays only until the
 * first T-CONT. o->qdma_txbuf_force, when set, is written instead (test).
 */
static void onu_qdma_txbuf(struct gpon_onu *o)
{
	unsigned int i, n = 0;
	u32 v = o->qdma_txbuf_force;

	if (!(stock_pre_o3 & BIT(1)))
		return;
	if (!v) {
		if (!qdma_txbuf_tcont)
			return;
		for (i = 1; i < GPON_TCONT_SLOTS; i++)
			if (READ_ONCE(o->tcont_alloc[i]) != 0xffff)
				n++;
		v = BIT(31) | BIT(29) | (min(128U / max(n, 1U), 32U) << 16) | 0xe0;
	}
	onu_rmw_phys(o, 2, EN7528_QDMA1_BUF_USAGE, ~0U, v);
}

static int onu_mac_start(struct gpon_onu *o)
{
	u32 wan = readl(o->scu + SCU_WAN_CONF), v, i;

	if (FIELD_GET(SCU_WAN_MODE_MASK, wan) != SCU_WAN_MODE_GPON) {
		dev_err(o->dev, "WAN_CONF %#x is not GPON: MAC left alone (access would hang)\n", wan);
		return -EIO;
	}
	mac_wr(o, GPON_MBI_MPI_STOP, mac_rd(o, GPON_MBI_MPI_STOP) | MBI_MPI_STOP_ALL);
	mac_wr(o, GPON_INT_ENABLE, 0);
	mac_wr(o, GPON_INT_STATUS, ~0U);

	if (stock_reset) {
		u32 set = mac_rd(o, 0x3a0);

		mac_wr(o, 0x3a0, set & ~BIT(0));
		udelay(1);
		mac_wr(o, 0x3a0, set | BIT(0));
		for (i = 0; i < 8; i++)
			mac_wr(o, GPON_TCONT_ID_0_1 + 4 * i, 0x00ff00ff);
		dev_info(o->dev, "stock reset: MAC_SET %#x, TCONT slots unassigned\n",
			 mac_rd(o, 0x3a0));
	}

	/* gpon_prepare_hardware() for EN7528 (not the MBI release) */
	mac_wr(o, GPON_DBG_GRP_0, ~0U);
	mac_wr(o, GPON_DBG_GRP_1, ~0U);
	/* stock xpon.ko values at O1 (the reference's EN7523 image differs) */
	mac_wr(o, GPON_DBG_DLY, GPON_DBG_DLY_STOCK_O1);
	mac_rmw(o, GPON_DBG_IDLE_GEM_THLD, GENMASK(15, 0), GPON_IDLE_GEM_THLD_STOCK);

	/* gpon_reset_activation_context() */
	mac_rmw(o, GPON_GBL_CFG, GBL_CFG_US_FEC_EN, 0);
	mac_wr(o, GPON_ONU_ID, ONU_ID_UNASSIGNED);
	mac_wr(o, GPON_ACTIVATION_ST, ONU_O1);
	mac_wr(o, GPON_PRE_ASSIGNED_DLY, 0);
	mac_wr(o, GPON_EQD, 0);
	mac_wr(o, GPON_RSP_TIME, GPON_RSP_TIME_RESET);
	v = mac_rd(o, GPON_SN_MSG_CFG);
	v &= ~(SN_MSG_CFG_SN_REQ_THR_MASK | SN_MSG_CFG_RANDOM_DELAY_MASK |
	       SN_MSG_CFG_TX_POWER_MODE_MASK);
	v |= FIELD_PREP(SN_MSG_CFG_SN_REQ_THR_MASK, GPON_SN_REQ_THRESHOLD) |
	     FIELD_PREP(SN_MSG_CFG_TX_POWER_MODE_MASK, sn_tx_power_mode & 3);
	mac_wr(o, GPON_SN_MSG_CFG, v);
	if (stock_o5_cfg) {
		/* stock gpon_dev_init(), values read back from stock at O5 */
		mac_rmw(o, 0x200, BIT(26), BIT(26));
		mac_rmw(o, GPON_DBG_IDLE_GEM_THLD, GENMASK(15, 0), 0x1a);
		mac_rmw(o, 0x264, BIT(8), 0);
		mac_rmw(o, 0x0e4, GENMASK(7, 0), 10);
		/* gponDevSetDBABlockSize(48): bit-reversed code in GBL_CFG[7:0] */
		mac_rmw(o, GPON_GBL_CFG, GENMASK(7, 0), 0xd4);
	}
	mac_wr(o, GPON_VENDOR_ID, 0);
	mac_wr(o, GPON_VS_SN, 0);
	mac_wr(o, GPON_OMCI_ID, 0);
	airoha_xpon_phy_set_gpon_oper_state(o->phy, AIROHA_XPON_PHY_GPON_OPER_DISABLED);

	for (i = 0; i < 256 && (mac_rd(o, GPON_PLOAMd_FIFO_STS) & PLOAMd_FIFO_USED_MASK); i++)
		mac_rd(o, GPON_PLOAMd_RDATA);

	if (mac_3cc >= 0) {
		u32 old = mac_rd(o, 0x3cc);

		mac_wr(o, 0x3cc, mac_3cc);
		dev_info(o->dev, "MAC 0x3cc %#x -> %#x\n", old, mac_rd(o, 0x3cc));
	}
	mac_wr(o, GPON_INT_STATUS, ~0U);
	mac_wr(o, GPON_INT_ENABLE, int_enable);
	onu_stock_pre_o3(o);

	/* MPI RX gates PHY -> MAC on the EN7528 (gpon.md 12.11) */
	mac_rmw(o, GPON_MBI_MPI_STOP, MPI_RX_STOP, 0);
	o->mac_on = true;
	dev_info(o->dev, "MAC started at O1: mbi/mpi=%#x\n", mac_rd(o, GPON_MBI_MPI_STOP));
	return 0;
}

static void onu_mac_stop(struct gpon_onu *o)
{
	if (!o->mac_on)
		return;
	mac_wr(o, GPON_ACTIVATION_ST, ONU_O1);
	mac_wr(o, GPON_MBI_MPI_STOP, mac_rd(o, GPON_MBI_MPI_STOP) | MBI_MPI_STOP_ALL);
	mac_wr(o, GPON_OMCI_ID, 0);
	mac_wr(o, GPON_VENDOR_ID, 0);
	mac_wr(o, GPON_VS_SN, 0);
	mac_wr(o, GPON_ONU_ID, ONU_ID_UNASSIGNED);
	mac_rmw(o, GPON_GBL_CFG, GBL_CFG_US_FEC_EN, 0);
	mac_wr(o, GPON_INT_ENABLE, 0);
	o->mac_on = false;
}

static void onu_omci_report(struct gpon_onu *o, bool force)
{
	struct onu_ctl *c = &o->ctl;
	u8 state = c->halted && c->pp.state != ONU_O7 ? ONU_O1 : c->pp.state;
	bool valid = c->omci_gem_valid;

	if (!o->omci_set_link)
		return;
	if (!force && o->omci_reported && o->omci_state == state &&
	    o->omci_onu_id == c->pp.onu_id && o->omci_port == c->omci_gem &&
	    o->omci_valid == valid)
		return;
	o->omci_state = state;
	o->omci_onu_id = c->pp.onu_id;
	o->omci_port = c->omci_gem;
	o->omci_valid = valid;
	o->omci_reported = true;
	o->omci_set_link(state, c->pp.onu_id, c->omci_gem, valid);
}

static void onu_read(struct gpon_onu *o, struct onu_readings *r, bool slow)
{
	struct airoha_xpon_phy_gpon_rx_counters rc;
	bool ready = false, los = true;
	u32 frames = 0, bursts = 0;

	memset(r, 0, sizeof(*r));
	r->now_ms = onu_now_ms();

	if (!airoha_xpon_phy_get_link_state(o->phy, &ready, &los))
		r->synced = ready && !los;

	if (o->mac_on) {
		r->mac_valid = true;
		r->act = mac_rd(o, GPON_ACTIVATION_ST) & ACTIVATION_MASK;
		r->int_status = mac_rd(o, GPON_INT_STATUS);
		if (r->int_status)
			mac_wr(o, GPON_INT_STATUS, r->int_status);	/* W1C */
		r->mpi_tx_stopped = mac_rd(o, GPON_MBI_MPI_STOP) & MPI_TX_STOP;
		/*
		 * The PHY's TX counters before the MAC's: the MAC schedules a
		 * burst before the PHY sends it, so one that falls between
		 * the reads makes the MAC look ahead, never the PHY
		 * (onu-ctl.c ctl_check_bursts). The other way round, an
		 * interrupt between the reads under traffic made the PHY look
		 * ahead and halted a healthy ONU (issue #73).
		 */
		if (!airoha_xpon_phy_get_gpon_tx_counters(o->phy, &frames, &bursts)) {
			r->phy_tx_frames = frames;
			r->phy_tx_bursts = bursts;
		}
		r->mac_tx_bursts = mac_rd(o, GPON_DBG_TX_BST_CNT);
		r->mac_tx_gem = mac_rd(o, GPON_DBG_TX_GEM_CNT);
		if (!airoha_xpon_phy_get_gpon_rx_counters(o->phy, &rc))
			r->ds_frames = rc.frames;
	}

	r->gpio_valid = true;
	r->txdis_high = txdis_pin_is(o, true);
	/* dry run (laser_hw without the pin): the pin stays high, by design */
	if (!(laser_hw & BIT(2)) && o->ctl.laser_on && r->txdis_high)
		r->txdis_high = false;

	if (slow) {
		struct onu_optics_ddm d;

		if (o->opt->track && o->ctl.laser_on)
			o->opt->track(o->ux, onu_ctl_state(&o->ctl) == ONU_O5);

		if (!o->opt->read_ddm(o->ux, &d) && !d.data_not_ready) {
			o->optics_fail = 0;
			o->ddm = d;
			o->ddm_valid = true;
			r->optics_valid = true;
			r->soft_tx_disable = d.soft_tx_disable;
			/* dry run without the optics step: the bit stays set, by design */
			if (!(laser_hw & BIT(1)) && o->ctl.laser_on)
				r->soft_tx_disable = false;
			r->tx_fault = d.tx_fault;
			r->tx_power_uw = d.tx_power_uw;
			r->bias_ua = d.bias_ua;
		} else {
			o->optics_fail++;
		}
	}
}

static void onu_drain_ploam(struct gpon_onu *o)
{
	int budget = 64;
	u32 w[ONU_PLOAM_WORDS];

	while (o->mac_on && budget--) {
		if ((mac_rd(o, GPON_PLOAMd_FIFO_STS) & PLOAMd_FIFO_USED_MASK) < ONU_PLOAM_WORDS)
			break;
		w[0] = mac_rd(o, GPON_PLOAMd_RDATA);
		w[1] = mac_rd(o, GPON_PLOAMd_RDATA);
		w[2] = mac_rd(o, GPON_PLOAMd_RDATA);
		onu_ctl_rx(&o->ctl, w);
	}
	memzero_explicit(w, sizeof(w));
}

/*
 * A jiffy is 10 ms. In standby and right after it, and in O4, the OLT's next
 * message needs its answer sooner (issue #129), so read the FIFO about every 1 ms until the next
 * poll. Only the messages: the checks in onu_ctl_tick() count polls.
 */
static void onu_drain_fast(struct gpon_onu *o)
{
	unsigned long end = jiffies + 1;
	bool go = true;

	while (go && time_before_eq(jiffies, end)) {
		usleep_range(800, 1200);
		mutex_lock(&o->lock);
		go = !o->stopping && onu_ctl_hurry(&o->ctl);
		if (go)
			onu_drain_ploam(o);
		mutex_unlock(&o->lock);
	}
}

static void onu_try_pending_arm(struct gpon_onu *o)
{
	const char *why = NULL;
	int ret;

	if (!o->arm_pending || !o->ctl.synced || !o->ctl.identity_loaded)
		return;
	ret = onu_ctl_arm(&o->ctl, onu_now_ms(), &why);
	if (ret == -ENOLINK)
		return;
	o->arm_pending = false;
	if (ret)
		dev_warn(o->dev, "arm=1 at load refused: %s\n", why);
}

static void onu_poll(struct work_struct *work)
{
	struct gpon_onu *o = container_of(to_delayed_work(work), struct gpon_onu, poll);
	struct onu_readings r;
	bool slow, hook, halted, hold, hurry;

	mutex_lock(&o->lock);
	if (o->stopping) {
		mutex_unlock(&o->lock);
		return;
	}
	slow = time_after_eq(jiffies, o->next_slow);
	if (slow)
		o->next_slow = jiffies + msecs_to_jiffies(ONU_SLOW_MS);
	onu_read(o, &r, slow);
	if (o->optics_fail >= ONU_OPTICS_FAIL_MAX)
		onu_ctl_halt(&o->ctl, "optics unreadable");
	halted = o->ctl.halted;
	onu_ctl_tick(&o->ctl, &r);
	/*
	 * The sample this halt was decided on: the next read replaces it in
	 * status. A raw TX power of 0xffff is the register's end stop, not a
	 * measured level (issue #178).
	 */
	if (!halted && o->ctl.halted && r.optics_valid)
		dev_warn(o->dev, "optics at the halt: TX power raw 0x%04x, bias %u uA, %d mC, %u uV, status 0x%04x\n",
			 o->ddm.tx_power_raw, o->ddm.bias_ua, o->ddm.temperature_mc,
			 o->ddm.voltage_uv, o->ddm.status);
	onu_drain_ploam(o);
	onu_try_pending_arm(o);
	if (slow && !o->omci_set_link)
		o->omci_set_link = symbol_get(g2425g_omci_set_link);
	onu_omci_report(o, false);
	hook = o->xmit_pending && o->omci_set_xmit && o->pon_xmit;
	if (hook) {
		o->xmit_pending = false;
		o->xmit_hooked = true;
	}
	hold = onu_ctl_log_hold(&o->ctl);
	hurry = onu_ctl_hurry(&o->ctl);
	mutex_unlock(&o->lock);

	/* outside o->lock (see onu_dp_up); teardown sets o->stopping and
	 * cancels this work before its own set_xmit(NULL) */
	if (hook) {
		o->omci_set_xmit(onu_omci_xmit, o);
		dev_info(o->dev, "OMCI transmit hooked up (provider loaded after probe)\n");
	}

	/* one line per poll: the next message waits for one line at most */
	if (!hold)
		onu_log_print_one(o);
	if (hurry)
		onu_drain_fast(o);

	schedule_delayed_work(&o->poll, hurry ? 0 : 1);
}

/* ------------------------------------------------------------------
 * sysfs
 * ---------------------------------------------------------------- */

static ssize_t status_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct gpon_onu *o = dev_get_drvdata(dev);
	struct onu_ctl *c = &o->ctl;
	struct airoha_xpon_phy_gpon_rx_counters rc;
	u64 now = onu_now_ms();
	bool fec_ds, fec_us;
	u32 remain = 0;
	int len;

	mutex_lock(&o->lock);
	if (c->p.tx_max_ms && c->laser_on && c->tx_window_valid &&
	    now - c->tx_window_start < c->p.tx_max_ms)
		remain = (u32)(c->p.tx_max_ms - (now - c->tx_window_start)) / 1000;
	len = sysfs_emit(buf,
		"driver=gpon-onu " G2425G_ONU_VERSION "\n"
		"build=" G2425G_ONU_BUILD "\n"
		"state=%s\nonu_id=%u\neqd=%u\nomci_gem_port=%u\nomci_gem_valid=%u\n"
		"armed=%u\narm_pending=%u\nlaser=%s\nhalted=%u\nhalt_reason=%s\ngate=%s\nlast_event=%s\n"
		"synced=%u\nsync_losses=%u\nidentity_loaded=%u\nidentity_source=%s\n"
		"require_dark_test=%u\ndark_tested=%u\ndark_tests=%u\ndark_ret=%d\n"
		"dark_samples=%u\ndark_tx_power_uw_max=%u\ndark_bias_ua_max=%u\ndark_bursts=%u\n"
		"tx_max_seconds=%u\ntx_window_remaining_s=%u\nlaser_on_count=%u\nlaser_on_total_ms=%llu\n"
		"to1_count=%u\ndeactivations=%u\nwatchdog_expiries=%u\n"
		"ploam_rx=%u\nploam_tx=%u\nploam_tx_dropped=%u\nsn_responses=%u\nranging_responses=%u\n"
		"alloc_ids=%u\nmac_int_seen=0x%08x\nupstream_overhead_seen=%u\nupstream_overhead_valid=%u\n"
		"ebl_valid=%u\nomci_provider=%u\ndp_up=%u\ndp_rx=%u\ndp_rx_omci=%u\ndp_rx_other=%u\ndp_rx_bad=%u\ndp_last_gem=%u\ndp_tx=%u\ndp_tx_err=%u\n"
		"dp_commits=%u\ndp_rx_data=%u\ndp_rx_vlan_miss=%u\ndp_tx_data=%u\ndp_tx_drop=%u\n"
		"hw_nat=%u\nhw_nat_flows=%u\nhw_nat_misses=%u\nhw_nat_flushes=%u\n"
		"optics_valid=%u\ntx_power_uw=%u\nbias_ua=%u\nrx_power_nw=%u\nsoft_tx_disable=%u\n"
		"tx_disable_gpio=%s\ntx_power_gpio=%s\nint_delay=%u\nguard_bits=%u\n"
		"cnt_on_mac_bursts=%u\ncnt_on_phy_bursts=%u\ncnt_off_mac_bursts=%u\ncnt_off_phy_bursts=%u\ncnt_off_phy_frames=%u\n"
		"cnt_on_base_valid=%u\ncnt_on_base_mac_bursts=%u\ncnt_on_base_phy_bursts=%u\n"
		"burst_excess=%d\nburst_excess_max=%d\nburst_excess_polls=%u\nburst_slack=%u\nburst_polls=%u\n",
		onu_state_name(c->pp.state), c->pp.onu_id, c->pp.eqd, c->omci_gem, c->omci_gem_valid,
		c->armed, o->arm_pending, c->laser_on ? "on" : "off", c->halted, c->halt_reason,
		c->gate, c->last_event,
		c->synced, c->sync_losses, c->identity_loaded, onu_identity_source_name(c->id_src),
		c->p.require_dark_test, c->dark_tested, c->dark_tests, c->dark_ret,
		c->dark.samples, c->dark.tx_power_uw_max, c->dark.bias_ua_max, c->dark.bursts,
		c->p.tx_max_ms / 1000, remain, c->laser_on_count,
		c->laser_on_total_ms + (c->laser_on ? now - c->laser_on_at : 0),
		c->to1_count, c->deactivations, c->watchdog_expiries,
		c->ploam_rx, c->ploam_tx, c->ploam_tx_dropped, c->sn_responses, c->ranging_responses,
		c->alloc_ids, c->int_seen, c->uo_seen, c->uo_valid,
		c->ebl_valid, !!o->omci_set_link, o->dp_up, o->dp_rx, o->dp_rx_omci,
		o->dp_rx_other, o->dp_rx_bad, o->dp_last_gem, o->dp_tx, o->dp_tx_err,
		o->dp_commits, o->dp_rx_data, o->dp_rx_vlan_miss, o->dp_tx_data, o->dp_tx_drop,
		READ_ONCE(o->flow_on), o->flow_ok, o->flow_miss, o->flow_flushes,
		o->ddm_valid, o->ddm.tx_power_uw, o->ddm.bias_ua, o->ddm.rx_power_nw,
		o->ddm.soft_tx_disable,
		txdis_pin_is(o, true) ? "high (laser off)" : "low (laser released)",
		!o->txpwr ? "unused" : txpwr_pin_high(o) ? "high (supply off)" : "low (supply on)",
		o->int_delay, guard_bits,
		c->prev_mac_bursts, c->prev_phy_bursts, c->base_mac_bursts, c->base_phy_bursts,
		c->base_phy_frames,
		c->on_base_valid, c->on_base_mac_bursts, c->on_base_phy_bursts,
		c->burst_excess, c->burst_excess_max, c->burst_excess_polls,
		c->p.burst_slack, c->p.burst_polls);
	if (c->uo_valid)
		len += sysfs_emit_at(buf, len,
			"uo_guard_bits=%u\nuo_preamble_t1_bits=%u\nuo_preamble_t2_bits=%u\n"
			"uo_preamble_t3_pattern=0x%02x\nuo_delimiter=0x%02x%02x%02x\nuo_options=0x%02x\n"
			"uo_pre_assigned_delay=%u\n",
			c->uo.guard_bits, c->uo.t1_bits, c->uo.t2_bits, c->uo.t3_pattern,
			c->uo.delimiter[0], c->uo.delimiter[1], c->uo.delimiter[2], c->uo.options,
			c->uo.pre_delay);
	if (c->ebl_valid)
		len += sysfs_emit_at(buf, len, "ebl_t3_preranged_bytes=%u\nebl_t3_ranged_bytes=%u\n",
				     c->ebl[0], c->ebl[1]);
	len += sysfs_emit_at(buf, len,
			     "o3_preamble=%s\no3_preamble_switches=%u\nlate_starts=%u\ngrant_mismatches=%u\n",
			     c->o3_preranged ? "preranged" : "ranged", c->o3_preamble_switches,
			     c->late_starts, c->grant_mismatches);
	if (o->mac_on) {
		u32 psync;

		len += sysfs_emit_at(buf, len, "fine_delay=%lu\n",
				     FIELD_GET(DBG_DLY_FINE_INT_MASK, mac_rd(o, GPON_DBG_DLY)));
		if (!onu_psync(o, &psync))
			len += sysfs_emit_at(buf, len, "psync_sof=%u\n", psync);
	}
	if (o->psync_first_valid)
		len += sysfs_emit_at(buf, len, "psync_sof_first_o5=%u\nfine_delay_first_o5=%u\n",
				     o->psync_first, o->fine_first);
	len += sysfs_emit_at(buf, len,
			     "int_delay_probed=%u\nint_delay_adj=%d\no5_eqd_mode=%u\no5_eqd_changes=%u\n",
			     o->int_delay_probed, int_delay_adj, o5_eqd_mode, o->o5_eqd_changes);
	/* downstream errors since the PHY was set up; the FEC ones wrap at 32 bits */
	if (!airoha_xpon_phy_get_gpon_fec_status(o->phy, &fec_ds, &fec_us))
		len += sysfs_emit_at(buf, len, "fec_ds=%u\nfec_us=%u\n", fec_ds, fec_us);
	if (!airoha_xpon_phy_get_gpon_rx_counters(o->phy, &rc))
		len += sysfs_emit_at(buf, len,
				     "fec_codewords=%u\nfec_corrected=%u\nfec_uncorrectable=%u\nds_lof=%u\n",
				     rc.fec_codewords, rc.fec_corrected_codewords,
				     rc.fec_uncorrectable_codewords, rc.lof);
	if (o->bip_valid)
		len += sysfs_emit_at(buf, len, "bip_errors=%llu\n", o->bip_errors);
	mutex_unlock(&o->lock);
	return len;
}
static DEVICE_ATTR_RO(status);

/* echo 1 > arm (a person); echo 0 > arm (disarm) */
static ssize_t arm_store(struct device *dev, struct device_attribute *attr,
			 const char *buf, size_t count)
{
	struct gpon_onu *o = dev_get_drvdata(dev);
	const char *why = NULL;
	bool on;
	int ret;

	ret = kstrtobool(buf, &on);
	if (ret)
		return ret;
	mutex_lock(&o->lock);
	if (!on) {
		o->arm_pending = false;
		onu_ctl_disarm(&o->ctl, "disarmed through sysfs");
	} else if (!o->ctl.laser_on && !txdis_pin_is(o, true)) {
		why = "the TX_DISABLE pin is not driven high";
		ret = -EPERM;
	} else {
		ret = onu_ctl_arm(&o->ctl, onu_now_ms(), &why);
	}
	mutex_unlock(&o->lock);
	if (ret)
		dev_warn(dev, "arm refused: %s\n", why ?: "?");
	return ret ?: count;
}
static DEVICE_ATTR_WO(arm);

/* echo 1 > dark_test (fibre unplugged) */
static ssize_t dark_test_store(struct device *dev, struct device_attribute *attr,
			       const char *buf, size_t count)
{
	struct gpon_onu *o = dev_get_drvdata(dev);
	const char *why = NULL;
	bool on;
	int ret;

	ret = kstrtobool(buf, &on);
	if (ret || !on)
		return ret ?: -EINVAL;
	mutex_lock(&o->lock);
	if (!txdis_pin_is(o, true)) {
		why = "the TX_DISABLE pin is not driven high";
		ret = -EPERM;
	} else {
		ret = onu_ctl_dark_test(&o->ctl, onu_now_ms(), &why);
	}
	mutex_unlock(&o->lock);
	if (ret)
		dev_warn(dev, "dark test: %s\n", why ?: "?");
	return ret ?: count;
}
static DEVICE_ATTR_WO(dark_test);

/* echo 1 > halt: sticky emergency stop */
static ssize_t halt_store(struct device *dev, struct device_attribute *attr,
			  const char *buf, size_t count)
{
	struct gpon_onu *o = dev_get_drvdata(dev);

	mutex_lock(&o->lock);
	onu_ctl_halt(&o->ctl, "halted through sysfs");
	mutex_unlock(&o->lock);
	return count;
}
static DEVICE_ATTR_WO(halt);

/*
 * echo "<gem> <hex frame>" > rx_inject: one downstream Ethernet frame on
 * a data GEM port, handed to the same receive path as a QDMA1 frame
 * (GEM -> VLAN rule -> pon0). Test only: off unless rx_inject=1; it never
 * transmits and touches no register.
 */
static ssize_t rx_inject_store(struct device *dev, struct device_attribute *attr,
			       const char *buf, size_t count)
{
	struct gpon_onu *o = dev_get_drvdata(dev);
	const char *p = buf;
	struct sk_buff *skb;
	unsigned int gem;
	size_t n = 0;
	int used;
	bool done;

	if (!rx_inject)
		return -EPERM;
	if (sscanf(p, "%u %n", &gem, &used) != 1 || gem >= GPON_MAX_GEM_ID)
		return -EINVAL;
	p += used;
	skb = netdev_alloc_skb_ip_align(NULL, 2048);
	if (!skb)
		return -ENOMEM;
	while (p < buf + count && n < 2000) {
		int hi, lo;

		if (isspace(*p)) {
			p++;
			continue;
		}
		if (p + 1 >= buf + count)
			break;
		hi = hex_to_bin(p[0]);
		lo = hex_to_bin(p[1]);
		if (hi < 0 || lo < 0) {
			kfree_skb(skb);
			return -EINVAL;
		}
		skb_put_u8(skb, hi << 4 | lo);
		p += 2;
		n++;
	}
	if (n < ETH_HLEN) {
		kfree_skb(skb);
		return -EINVAL;
	}
	local_bh_disable();
	done = onu_rx_data(o, gem, skb);
	local_bh_enable();
	if (!done) {
		kfree_skb(skb);
		return -ENOLINK;	/* not a data GEM port, or pon0 down */
	}
	return count;
}
static DEVICE_ATTR_WO(rx_inject);

/*
 * "serial=...\npassword=...\n" from /etc/config/g2425g-gpon (helper);
 * missing or empty values come from `ri`. Never echoed or logged.
 */
static ssize_t identity_store(struct device *dev, struct device_attribute *attr,
			      const char *buf, size_t count)
{
	struct gpon_onu *o = dev_get_drvdata(dev);
	struct onu_identity_text *it;
	int ret;

	it = kzalloc(sizeof(*it), GFP_KERNEL);
	if (!it)
		return -ENOMEM;
	ret = onu_parse_identity_text(buf, count, it);
	if (!ret) {
		mutex_lock(&o->lock);
		ret = onu_load_identity(o, it);
		mutex_unlock(&o->lock);
	}
	kfree_sensitive(it);
	return ret ?: count;
}
static DEVICE_ATTR_WO(identity);

/*
 * Read-only MAC register view (root only). The offsets are those stock's
 * own dump reads safely; the identity (0x0b0/0x0b4), FIFO data ports
 * (0x054/0x05c) and AES keys (0x064..0x080) are left out on purpose.
 */
static const u16 onu_regs_list[] = {
	0x000, 0x004, 0x008, 0x00c, 0x020, 0x024, 0x028, 0x02c, 0x030, 0x034,
	0x038, 0x03c, 0x048, 0x04c, 0x050, 0x058, 0x060, 0x084, 0x090, 0x094,
	0x098, 0x09c, 0x0a0, 0x0a4, 0x0a8, 0x0ac, 0x0b8, 0x0bc, 0x0d0, 0x0d4,
	0x0d8, 0x0dc, 0x0e0, 0x0e4, 0x100, 0x120, 0x124, 0x128, 0x12c, 0x130,
	0x134, 0x140, 0x144, 0x148, 0x160, 0x200, 0x204, 0x208, 0x20c, 0x21c,
	0x220, 0x224, 0x228, 0x22c, 0x230, 0x234, 0x250, 0x260, 0x264, 0x300,
	0x304, 0x308, 0x30c, 0x310, 0x330, 0x334, 0x338, 0x340, 0x344, 0x348,
	0x34c, 0x350, 0x354, 0x358, 0x35c, 0x360, 0x364, 0x368, 0x36c, 0x370,
	0x374, 0x378, 0x37c, 0x380, 0x384, 0x388, 0x38c, 0x390, 0x394, 0x398,
	0x39c, 0x3a0, 0x3a4, 0x3a8, 0x3c0, 0x3c4, 0x3c8, 0x3cc,
};

static ssize_t regs_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct gpon_onu *o = dev_get_drvdata(dev);
	ssize_t n = 0;
	unsigned int i;

	mutex_lock(&o->lock);
	if (!o->mac_on) {
		mutex_unlock(&o->lock);
		return sysfs_emit(buf, "mac off\n");
	}
	for (i = 0; i < ARRAY_SIZE(onu_regs_list); i++)
		n += sysfs_emit_at(buf, n, "mac %03x 0x%08x\n", onu_regs_list[i],
				   mac_rd(o, onu_regs_list[i]));
	mutex_unlock(&o->lock);
	return n;
}
static DEVICE_ATTR_ADMIN_RO(regs);

/* QDMA1 buf_usage_cfg: read it; write a value to force it, 0 = stock rule */
static ssize_t qdma_txbuf_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	void __iomem *va = ioremap(EN7528_QDMA1_BUF_USAGE, 4);
	u32 v;

	if (!va)
		return -ENOMEM;
	v = readl(va);
	iounmap(va);
	return sysfs_emit(buf, "0x%08x\n", v);
}

static ssize_t qdma_txbuf_store(struct device *dev, struct device_attribute *attr,
				const char *buf, size_t count)
{
	struct gpon_onu *o = dev_get_drvdata(dev);
	u32 v;
	int ret = kstrtou32(buf, 0, &v);

	if (ret)
		return ret;
	if (v && !(v & BIT(31)))
		return -EINVAL;
	mutex_lock(&o->lock);
	o->qdma_txbuf_force = v;
	onu_qdma_txbuf(o);
	mutex_unlock(&o->lock);
	return count;
}
static DEVICE_ATTR_ADMIN_RW(qdma_txbuf);

static struct attribute *onu_attrs[] = {
	&dev_attr_status.attr,
	&dev_attr_regs.attr,
	&dev_attr_qdma_txbuf.attr,
	&dev_attr_arm.attr,
	&dev_attr_dark_test.attr,
	&dev_attr_halt.attr,
	&dev_attr_identity.attr,
	&dev_attr_rx_inject.attr,
	NULL,
};
ATTRIBUTE_GROUPS(onu);

/* ------------------------------------------------------------------
 * probe / teardown
 * ---------------------------------------------------------------- */

/* the ops of the chip in front of this board's PHY, by its compatible */
static int onu_optics_get_ops(struct gpon_onu *o, struct device_node *fe)
{
	o->opt_en7571 = of_device_is_compatible(fe, "airoha,en7571");
	if (o->opt_en7571)
		o->opt = symbol_get(g2425g_en7571_optics);
	else
		o->opt = symbol_get(g2425g_ux3320_optics);
	return o->opt ? 0 : -EPROBE_DEFER;
}

static void onu_optics_put_ops(struct gpon_onu *o)
{
	if (o->opt && o->opt_en7571)
		symbol_put(g2425g_en7571_optics);
	else if (o->opt)
		symbol_put(g2425g_ux3320_optics);
	o->opt = NULL;
}

static void onu_teardown(void *data)
{
	struct gpon_onu *o = data;

	mutex_lock(&o->lock);
	o->stopping = true;
	mutex_unlock(&o->lock);
	cancel_delayed_work_sync(&o->poll);
	/* outside o->lock: set_xmit waits for a write() inside onu_omci_xmit */
	if (o->omci_set_xmit)
		o->omci_set_xmit(NULL, NULL);
	if (o->omci_set_dp) {
		o->omci_set_dp(NULL, NULL);
		symbol_put(g2425g_omci_set_dp);
		o->omci_set_dp = NULL;
	}
	onu_flow_stop(o);
	if (o->ndev) {
		struct net_device *nd = o->ndev;

		WRITE_ONCE(o->ndev, NULL);
		synchronize_net();	/* no RX poll still holds it */
		unregister_netdev(nd);
		onu_ndev_put_stats(o);
		free_netdev(nd);
	}

	mutex_lock(&o->lock);
	if (o->ux && o->txdis)
		onu_ctl_shutdown(&o->ctl);
	else if (o->txdis)
		gpiod_set_raw_value_cansleep(o->txdis, 1);
	if (o->txpwr)
		gpiod_set_raw_value_cansleep(o->txpwr, 1);
	onu_omci_report(o, true);
	onu_dp_down(o);
	onu_mac_stop(o);
	onu_stock_pre_o3_restore(o);
	if (o->phy_on) {
		phy_power_off(o->phy);
		o->phy_on = false;
	}
	if (o->phy_inited) {
		phy_exit(o->phy);
		o->phy_inited = false;
	}
	onu_gpio_give_back(o);
	if (o->ux) {
		o->opt->put(o->ux);
		o->ux = NULL;
	}
	onu_optics_put_ops(o);
	if (o->omci_set_link) {
		symbol_put(g2425g_omci_set_link);
		o->omci_set_link = NULL;
	}
	onu_dp_put_syms(o);
	kfree(rcu_dereference_protected(o->tbl, lockdep_is_held(&o->lock)));
	RCU_INIT_POINTER(o->tbl, NULL);
	mutex_unlock(&o->lock);

	while (onu_log_print_one(o))
		;
}

static void __iomem *onu_map(struct platform_device *pdev, const char *name)
{
	struct resource *res = platform_get_resource_byname(pdev, IORESOURCE_MEM, name);

	if (!res)
		return IOMEM_ERR_PTR(-EINVAL);
	if (strcmp(name, "mac"))	/* SCU, GPIO: other owners, map only */
		return devm_ioremap(&pdev->dev, res->start, resource_size(res)) ?:
		       IOMEM_ERR_PTR(-ENOMEM);
	return devm_ioremap_resource(&pdev->dev, res);
}

static int onu_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct onu_params p = {
		.to1_ms = clamp(to1_ms, 1000U, 60000U),
		.settle_ms = 100,
		.eqd_max = 0x60000,
		.burst_slack = 2,
		.burst_polls = 3,
	};
	struct device_node *fe;
	struct gpon_onu *o;
	int ret;

	if ((tx_max_seconds && (tx_max_seconds < 10 || tx_max_seconds > 3600)) ||
	    dark_live_ms < 1100 ||
	    dark_test_ms < dark_live_ms || !max_to1 || tx_power_max_uw > 10000 ||
	    (o3_phy_oper && o3_phy_oper != 2 && o3_phy_oper != 3) ||
	    int_delay_adj < -256 || int_delay_adj > 256 ||
	    standby_ms < -1 || standby_ms > 10000 || fine_delay < -1 || fine_delay > 255 || o5_eqd_mode > 1)
		return dev_err_probe(dev, -EINVAL, "module parameter out of range\n");
	p.tx_max_ms = tx_max_seconds * 1000;	/* 0: no laser time limit */
	p.max_to1 = max_to1;
	p.dark_tx_uw = dark_tx_uw;
	p.tx_power_max_uw = tx_power_max_uw;
	p.dark_test_ms = dark_test_ms;
	p.dark_live_ms = dark_live_ms;
	p.require_dark_test = require_dark_test;
	p.o3_preamble = o3_phy_oper == 2 ? ONU_O3_PRE_PRERANGED :
			o3_phy_oper == 3 ? ONU_O3_PRE_RANGED : ONU_O3_PRE_AUTO;

	o = devm_kzalloc(dev, sizeof(*o), GFP_KERNEL);
	if (!o)
		return -ENOMEM;
	o->dev = dev;
	spin_lock_init(&o->logq.lock);
	o->txdis_pin = (uintptr_t)device_get_match_data(dev);
	/* measured there: the OLT answers the long preamble only */
	p.o3_auto_preranged = o->txdis_pin == TXDIS_PIN_RH821GWV;
	/*
	 * The same OLT provisions only an ONU that is back in 2 s. The Nokia
	 * meets OLTs that drop it the same way (g2425g-openwrt#129); there only a
	 * Deactivate right after O5 counts, so other lines keep the laser off.
	 */
	p.standby_ms = standby_ms >= 0 ? standby_ms : ONU_STANDBY_MS;
	if (standby_ms < 0 && o->txdis_pin != TXDIS_PIN_RH821GWV)
		p.standby_early_ms = ONU_STANDBY_EARLY_MS;
	mutex_init(&o->lock);
	INIT_DELAYED_WORK(&o->poll, onu_poll);
	INIT_WORK(&o->flow_flush_work, onu_flow_flush_work);
	onu_ctl_init(&o->ctl, &onu_hw_ops, o, &p);
	platform_set_drvdata(pdev, o);

	o->mac = onu_map(pdev, "mac");
	if (IS_ERR(o->mac))
		return dev_err_probe(dev, PTR_ERR(o->mac), "mac (is gpon-rxmon loaded?)\n");
	o->scu = onu_map(pdev, "scu");
	if (IS_ERR(o->scu))
		return dev_err_probe(dev, PTR_ERR(o->scu), "scu\n");
	o->gpio = onu_map(pdev, "gpio");
	if (IS_ERR(o->gpio))
		return dev_err_probe(dev, PTR_ERR(o->gpio), "gpio\n");

	o->phy = devm_phy_get(dev, "xpon");
	if (IS_ERR(o->phy))
		return dev_err_probe(dev, PTR_ERR(o->phy), "no xPON PHY\n");
	if (!o->phy->dev.parent || !o->phy->dev.parent->driver ||
	    strcmp(o->phy->dev.parent->driver->name, G2425G_ONU_PHY_DRIVER))
		return dev_err_probe(dev, -EPERM,
				     "the PHY is not bound to " G2425G_ONU_PHY_DRIVER " (RX-only PHY loaded?)\n");

	ret = devm_add_action_or_reset(dev, onu_teardown, o);
	if (ret)
		return ret;

	fe = of_parse_phandle(dev->of_node, "optical-frontends", 0);
	if (!fe)
		return dev_err_probe(dev, -ENODEV, "no optical-frontends phandle\n");
	ret = onu_optics_get_ops(o, fe);
	if (!ret)
		o->ux = o->opt->get(fe, &o->ux_dev);
	of_node_put(fe);
	if (ret)
		return dev_err_probe(dev, ret, "the optics chip's transmit-capable module is not loaded\n");
	if (IS_ERR(o->ux)) {
		ret = PTR_ERR(o->ux);
		o->ux = NULL;
		return dev_err_probe(dev, ret, "the optics chip is not bound to its transmit-capable driver\n");
	}

	ret = onu_gpio_take(o);
	if (ret)
		return ret;

	mutex_lock(&o->lock);
	/* known laser-off state before anything else */
	ret = hw_laser(o, false);
	mutex_unlock(&o->lock);
	if (ret)
		return dev_err_probe(dev, ret, "laser-off state could not be set\n");

	ret = phy_init(o->phy);
	if (ret)
		return dev_err_probe(dev, ret, "PHY init\n");
	o->phy_inited = true;
	ret = phy_set_mode_ext(o->phy, PHY_MODE_ETHERNET, AIROHA_XPON_PHY_SUBMODE_GPON);
	if (ret)
		return dev_err_probe(dev, ret, "PHY GPON mode\n");

	mutex_lock(&o->lock);
	ret = phy_power_on(o->phy);
	if (!ret) {
		o->phy_on = true;
		ret = onu_mac_start(o);
	}
	if (!ret && identity_ri)
		onu_load_identity(o, NULL);
	o->arm_pending = arm_at_load;
	o->omci_set_link = symbol_get(g2425g_omci_set_link);
	o->omcc_rx_port = -1;
	memset(o->tcont_alloc, 0xff, sizeof(o->tcont_alloc));
	if (omci_path)
		onu_dp_get_syms(o);
	o->xmit_hooked = !ret && o->omci_set_xmit && o->pon_xmit;
	o->next_slow = jiffies;
	mutex_unlock(&o->lock);
	if (ret)
		return dev_err_probe(dev, ret, "start\n");
	/* before onu_poll runs, so it never races the late hookup there */
	if (o->xmit_hooked)
		o->omci_set_xmit(onu_omci_xmit, o);
	if (omci_path && pon_netdev && o->pon_xmit) {
		ret = onu_ndev_create(o);
		if (ret)
			dev_warn(dev, "pon0: %d, no data path\n", ret);
		o->omci_set_dp = symbol_get(g2425g_omci_set_dp);
		if (o->omci_set_dp)
			o->omci_set_dp(onu_dp_commit, o);
		onu_flow_start(o);
		ret = 0;
	}

	schedule_delayed_work(&o->poll, 0);
	dev_info(dev, G2425G_ONU_BUILD " GPON ONU running, laser off, %s; identity %s; OMCI provider %s\n",
		 arm_at_load ? "arm requested at load" : "disarmed",
		 o->ctl.identity_loaded ? onu_identity_source_name(o->ctl.id_src) : "not loaded",
		 o->omci_set_link ? "connected" : "absent");
	return 0;
}

static const struct of_device_id onu_of_match[] = {
	{ .compatible = "nokia,g2425g-gpon-onu", .data = (void *)TXDIS_PIN_G2425G },
	{ .compatible = "richerlink,rh821gwv-dg-gpon-onu", .data = (void *)TXDIS_PIN_RH821GWV },
	/* the node of the default DT (gpon-rxmon and gpon-onu are exclusive) */
	{ .compatible = "nokia,g2425g-gpon-rxmon", .data = (void *)TXDIS_PIN_G2425G },
	{ }
};
MODULE_DEVICE_TABLE(of, onu_of_match);

static struct platform_driver onu_driver = {
	.probe = onu_probe,
	.driver = {
		.name = "gpon-onu",
		.of_match_table = onu_of_match,
		.dev_groups = onu_groups,
		.suppress_bind_attrs = true,
	},
};
module_platform_driver(onu_driver);

MODULE_DESCRIPTION("EN7528 GPON ONU with gated transmitter (Nokia G-2425G)");
MODULE_VERSION(G2425G_ONU_VERSION);
MODULE_LICENSE("GPL");
