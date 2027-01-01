// SPDX-License-Identifier: GPL-2.0-only
/*
 * Host unit tests for the G-2425G GPON ONU protocol engine (onu-ploam.c),
 * the laser safety controller (onu-ctl.c) and the identity parsers
 * (onu-identity.c). The same source files are compiled into gpon-onu.ko;
 * here a fake hardware layer records what the controller commands and an
 * invariant check runs after every step:
 *   - the (fake) laser is on only while the controller is armed, synced,
 *     not halted and in O3..O5;
 *   - with the laser off, GPIO21 is high, the soft TX disable is on and
 *     MPI TX is stopped;
 *   - an upstream PLOAM reaches the (fake) FIFO only with the laser on and
 *     the MAC in O3..O5.
 * All identities here are synthetic.
 *
 *   make -C packages/g2425g-gpon-onu/test        (builds and runs)
 */
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

#include "../src/onu-ctl.h"
#include "../src/onu-identity.h"
#include "../src/onu-timing.h"
#include "../src/onu-vlan.h"

static int verbose;
static int failures, checks;
static const char *cur_test;

#define CHECK(cond) do {							\
	checks++;								\
	if (!(cond)) {								\
		failures++;							\
		printf("  FAIL %s:%d [%s] %s\n", __FILE__, __LINE__, cur_test, #cond); \
	}									\
} while (0)

/* ------------------------------------------------------------------ */
/* Fake hardware                                                       */

#define MAX_TX 64

struct fake {
	bool laser;		/* GPIO21 low and soft TX disable off */
	bool soft_dis;
	bool mpi_tx;
	u8 act;
	u8 onu_id;
	u32 eqd;
	bool ranged;		/* EqD written, MAC not in O5 yet */
	bool fec;
	u8 serial[8];
	bool serial_set;
	u8 t3[2];
	bool o3_preranged;	/* last set_o3_preamble */
	int o3_preamble_calls;
	bool burst_set;
	struct onu_burst_overhead uo;
	u16 omci_port;
	bool omci_valid;
	u32 aes_sf;

	/* knobs */
	int dark_ret;
	int optics_ret;
	int laser_on_ret;
	int omci_ret;

	/* recorded */
	u32 tx[MAX_TX][3];
	int tx_times[MAX_TX];
	int ntx;
	int laser_on_cmds, laser_off_cmds, dark_checks;
	int crit_events;

	/* counters seen by the controller */
	u32 mac_bursts, phy_bursts, mac_gem, phy_frames;
	/*
	 * next poll only: this many of the MAC's bursts land between the
	 * PHY read and the MAC read, so the PHY looks that far ahead
	 */
	u32 mac_read_lag;
	u64 ds_frames;
	u32 int_status;
	u32 tx_power_uw;	/* 0 = derived from the laser state */
	bool force_gpio_low;
	u32 pending;		/* PLOAM messages waiting during the dark check */
	bool tx_fault;
};

static struct fake F;
static struct onu_ctl C;

static int f_laser(void *hw, bool on)
{
	(void)hw;
	if (on) {
		F.laser_on_cmds++;
		if (F.laser_on_ret)
			return F.laser_on_ret;
		F.soft_dis = false;
		F.laser = true;
	} else {
		F.laser_off_cmds++;
		F.laser = false;
		F.soft_dis = true;
		F.mpi_tx = false;
	}
	return 0;
}

static u32 f_ploam_pending(void *hw)
{
	return F.pending;
}

static u32 last_dark_ms;

static int f_dark_check(void *hw, u32 ms, struct onu_dark_result *res)
{
	(void)hw;
	F.dark_checks++;
	last_dark_ms = ms;
	/* the controller must call this with the laser on, MAC O1/O2, MPI TX stopped */
	CHECK(F.laser && (F.act == ONU_O1 || F.act == ONU_O2) && !F.mpi_tx);
	memset(res, 0, sizeof(*res));
	res->samples = 6;
	res->mac_tx_bursts = F.mac_bursts;
	res->phy_tx_bursts = F.phy_bursts;
	if (F.dark_ret)
		res->tx_power_uw_max = 1700;
	return F.dark_ret;
}

static int f_optics_ready(void *hw)
{
	(void)hw;
	return F.optics_ret;
}

static void f_mpi_tx(void *hw, bool run)
{
	(void)hw;
	F.mpi_tx = run;
}

static void f_set_activation(void *hw, enum onu_state s)
{
	(void)hw;
	F.act = (u8)s;
	F.ranged = false;
}

static void f_set_serial(void *hw, const u8 *sn)
{
	(void)hw;
	if (sn) {
		memcpy(F.serial, sn, 8);
		F.serial_set = true;
	} else {
		memset(F.serial, 0, 8);
		F.serial_set = false;
	}
}

static int f_set_burst(void *hw, const struct onu_burst_overhead *uo)
{
	(void)hw;
	F.uo = *uo;
	F.burst_set = true;
	return 0;
}

static void f_set_t3(void *hw, u8 o3, u8 o5)
{
	(void)hw;
	F.t3[0] = o3;
	F.t3[1] = o5;
}

static void f_set_o3_preamble(void *hw, bool preranged)
{
	(void)hw;
	/* chosen before the burst setup, while the MAC is still in O2 */
	CHECK(F.act == ONU_O2 && (!F.laser || (C.standby && !F.mpi_tx)));
	F.o3_preranged = preranged;
	F.o3_preamble_calls++;
}

static void f_set_onu_id(void *hw, u8 id)
{
	(void)hw;
	F.onu_id = id;
}

static void f_set_eqd(void *hw, u32 eqd)
{
	(void)hw;
	F.eqd = eqd;
	F.ranged = true;
}

static void f_adjust_eqd(void *hw, u32 cur, u32 eqd)
{
	(void)hw;
	(void)cur;
	F.eqd = eqd;
}

static void f_us_fec(void *hw, bool on)
{
	(void)hw;
	F.fec = on;
}

static int f_ploam_tx(void *hw, const u32 w[3], int times)
{
	(void)hw;
	/* invariant: upstream PLOAM only with the laser on, MAC in O3..O5 */
	CHECK(F.laser && F.act >= ONU_O3 && F.act <= ONU_O5);
	if (F.ntx < MAX_TX) {
		memcpy(F.tx[F.ntx], w, sizeof(F.tx[0]));
		F.tx_times[F.ntx] = times;
		F.ntx++;
	}
	return 0;
}

static int f_omci_gem(void *hw, u16 port, bool valid, u8 onu_id)
{
	(void)hw;
	(void)onu_id;
	if (F.omci_ret)
		return F.omci_ret;
	F.omci_port = port;
	F.omci_valid = valid;
	return 0;
}

static int f_aes_new_key(void *hw, u8 key[16])
{
	int i;

	(void)hw;
	for (i = 0; i < 16; i++)
		key[i] = (u8)(0xa0 + i);
	return 0;
}

static void f_aes_switch(void *hw, u32 sf)
{
	(void)hw;
	F.aes_sf = sf;
}

static int f_read_bip(void *hw, u32 *count)
{
	(void)hw;
	(void)count;
	return -EOPNOTSUPP;
}

static void f_event(void *hw, bool crit, const char *msg)
{
	(void)hw;
	/* a log line is slow (serial console): none between the EqD and O5 */
	CHECK(!F.ranged);
	if (crit)
		F.crit_events++;
	if (verbose)
		printf("    %s%s\n", crit ? "CRIT " : "", msg);
}

/* data T-CONT slots and per-GEM AES: recorded only */
static int f_alloc_id(void *hw, u16 alloc_id, bool allocate)
{
	(void)hw; (void)alloc_id;
	return allocate ? 1 : 0;
}

static void f_gem_encrypt(void *hw, u16 port_id, bool on)
{
	(void)hw; (void)port_id; (void)on;
}

static const struct onu_hw_ops fake_ops = {
	.alloc_id = f_alloc_id,
	.gem_encrypt = f_gem_encrypt,
	.laser = f_laser,
	.dark_check = f_dark_check,
	.ploam_pending = f_ploam_pending,
	.optics_ready = f_optics_ready,
	.mpi_tx = f_mpi_tx,
	.set_activation = f_set_activation,
	.set_serial = f_set_serial,
	.set_burst = f_set_burst,
	.set_t3 = f_set_t3,
	.set_o3_preamble = f_set_o3_preamble,
	.set_onu_id = f_set_onu_id,
	.set_eqd = f_set_eqd,
	.adjust_eqd = f_adjust_eqd,
	.us_fec = f_us_fec,
	.ploam_tx = f_ploam_tx,
	.omci_gem = f_omci_gem,
	.aes_new_key = f_aes_new_key,
	.aes_switch = f_aes_switch,
	.read_bip = f_read_bip,
	.event = f_event,
};

/* ------------------------------------------------------------------ */
/* Helpers                                                             */

/* synthetic identity: vendor "ZTST", VSSN 0x0000beef, password "testpass" */
static const u8 SN[8] = { 'Z', 'T', 'S', 'T', 0x00, 0x00, 0xbe, 0xef };
static const u8 OTHER_SN[8] = { 'Z', 'T', 'S', 'T', 0x00, 0x00, 0xbe, 0xee };
static const u8 PW[10] = { 't', 'e', 's', 't', 'p', 'a', 's', 's', 0, 0 };
#define ONU_ID		5

static u64 now_ms;
static bool dark_test_in_setup = true;

static void invariants(void)
{
	if (F.laser) {
		CHECK(C.laser_on);
		CHECK(C.armed);
		CHECK(C.synced);
		CHECK(!C.halted);
		if (C.standby)
			CHECK(!F.mpi_tx && F.act <= ONU_O2 && C.pp.state <= ONU_O2);
		else
			CHECK(C.pp.state >= ONU_O3 && C.pp.state <= ONU_O5);
	}
	if (!C.laser_on) {
		CHECK(!F.laser);
		CHECK(F.soft_dis);
		CHECK(!F.mpi_tx);
	}
	if (C.halted)
		CHECK(!F.laser && F.act == ONU_O1);
}

static void tick(bool synced)
{
	struct onu_readings r = { 0 };

	r.now_ms = now_ms;
	r.synced = synced;
	r.mac_valid = true;
	r.act = F.act;
	r.int_status = F.int_status;
	F.int_status = 0;
	r.mpi_tx_stopped = !F.mpi_tx;
	r.mac_tx_bursts = F.mac_bursts - F.mac_read_lag;
	F.mac_read_lag = 0;
	r.mac_tx_gem = F.mac_gem;
	r.phy_tx_bursts = F.phy_bursts;
	r.phy_tx_frames = F.phy_frames;
	r.ds_frames = F.ds_frames;
	r.gpio_valid = true;
	r.txdis_high = !F.laser && !F.force_gpio_low;
	r.optics_valid = true;
	r.soft_tx_disable = F.soft_dis;
	r.tx_fault = F.tx_fault;
	r.tx_power_uw = F.tx_power_uw ? F.tx_power_uw : (F.laser ? 1700 : 0);
	r.bias_ua = F.laser ? 12000 : 0;
	onu_ctl_tick(&C, &r);
	invariants();
}

/* advance time by @ms in 20 ms polls; downstream frames run at 8000/s */
static void run(u32 ms, bool synced, u32 bursts_per_tick)
{
	u32 t;

	for (t = 0; t < ms; t += 20) {
		now_ms += 20;
		if (synced)
			F.ds_frames += 160;
		if (F.laser && F.mpi_tx) {
			F.mac_bursts += bursts_per_tick;
			F.phy_bursts += bursts_per_tick;
			F.phy_frames += bursts_per_tick;
		}
		tick(synced);
	}
}

static void rx(u8 onu, u8 type, const u8 *c10)
{
	u32 w[3];
	u8 c[10] = { 0 };

	if (c10)
		memcpy(c, c10, 10);
	onu_ploam_pack(w, onu, type, c);
	onu_ctl_rx(&C, w);
	invariants();
}

static void rx_uo(void)
{
	/* this OLT: guard 32, T1/T2 0, T3 0xAA, delimiter AB 60 73, options 0 */
	const u8 c[10] = { 32, 0, 0, 0xaa, 0xab, 0x60, 0x73, 0, 0, 0 };

	rx(ONU_ID_BCAST, PLOAMD_UPSTREAM_OVERHEAD, c);
}

static void rx_ebl(void)
{
	const u8 c[10] = { 121, 55 };

	rx(ONU_ID_BCAST, PLOAMD_EXT_BURST_LENGTH, c);
}

static void rx_assign(u8 id, const u8 sn[8])
{
	u8 c[10] = { id };

	memcpy(c + 1, sn, 8);
	rx(ONU_ID_BCAST, PLOAMD_ASSIGN_ONU_ID, c);
}

static void rx_ranging(u8 onu, u32 eqd)
{
	u8 c[10] = { 0 };

	put_unaligned_be32(eqd, c + 1);
	rx(onu, PLOAMD_RANGING_TIME, c);
}

static void rx_disable_sn(u8 mode, const u8 sn[8])
{
	u8 c[10] = { mode };

	memcpy(c + 1, sn, 8);
	rx(ONU_ID_BCAST, PLOAMD_DISABLE_SN, c);
}

static struct onu_params params(void)
{
	struct onu_params p = {
		.tx_max_ms = 300000,
		.to1_ms = 10000,
		.max_to1 = 3,
		.settle_ms = 100,
		.eqd_max = 0x60000,
		.dark_tx_uw = 50,
		.tx_power_max_uw = 5000,
		.burst_slack = 2,
		.burst_polls = 3,
		.dark_test_ms = 5000,
		.dark_live_ms = 1500,
		.require_dark_test = true,
	};
	return p;
}

static enum onu_o3_preamble setup_o3_preamble = ONU_O3_PRE_AUTO;
static u32 setup_standby, setup_standby_early;

static void setup(const char *name, bool identity)
{
	struct onu_params p = params();

	p.o3_preamble = setup_o3_preamble;
	p.standby_ms = setup_standby;
	p.standby_early_ms = setup_standby_early;

	cur_test = name;
	printf("%s\n", name);
	memset(&F, 0, sizeof(F));
	now_ms = 1000;
	onu_ctl_init(&C, &fake_ops, &F, &p);
	f_laser(NULL, false);		/* what gpon-onu.c does at probe */
	F.laser_off_cmds = 0;
	F.act = ONU_O1;
	if (identity)
		CHECK(onu_ctl_set_identity(&C, SN, PW, ONU_ID_SRC_RI) == 0);
	if (dark_test_in_setup) {
		const char *why = NULL;

		/* fibre unplugged: the dark test */
		CHECK(onu_ctl_dark_test(&C, now_ms, &why) == 0);
		CHECK(C.dark_tested && last_dark_ms == 5000 && !F.laser && !C.laser_on);
		invariants();
		F.laser_on_cmds = F.laser_off_cmds = F.dark_checks = 0;
	}
	run(100, true, 0);		/* sync -> O2 */
	CHECK(C.pp.state == ONU_O2 && F.act == ONU_O2);
}

static int arm(void)
{
	const char *why = NULL;
	int ret = onu_ctl_arm(&C, now_ms, &why);

	if (verbose && ret)
		printf("    arm refused: %s\n", why);
	invariants();
	return ret;
}

static bool sent(int idx, u8 onu, u8 type, int times)
{
	u8 o, t, c[10];

	if (idx >= F.ntx)
		return false;
	onu_ploam_unpack(F.tx[idx], &o, &t, c);
	return o == onu && t == type && F.tx_times[idx] == times;
}

/* arm, then Upstream_Overhead + EBL -> O3 with the laser on */
static void to_o3(void)
{
	CHECK(arm() == 0);
	rx_uo();
	rx_ebl();
	CHECK(C.pp.state == ONU_O3);
	CHECK(F.laser && F.mpi_tx && F.serial_set);
	CHECK(!memcmp(F.serial, SN, 8));
	CHECK(F.act == ONU_O3);
	/* the MAC answers a serial number grant by itself */
	F.int_status |= ONU_INT_SN_REQ_RECV | ONU_INT_SN_ONU_SEND_O3;
	run(20, true, 1);
	CHECK(C.sn_responses == 1);
}

static void to_o5(void)
{
	to_o3();
	rx_assign(ONU_ID, SN);
	CHECK(C.pp.state == ONU_O4 && F.act == ONU_O4 && F.onu_id == ONU_ID);
	F.int_status |= ONU_INT_RANGING_REQ_RECV | ONU_INT_SN_ONU_SEND_O4;
	run(20, true, 1);
	rx_ranging(ONU_ID, 12345);
	CHECK(C.pp.state == ONU_O5 && F.act == ONU_O5);
	CHECK(F.eqd == 12345 && F.fec);
	run(1000, true, 1);
	CHECK(!C.halted);
}

/* ------------------------------------------------------------------ */
/* Tests                                                               */

static void t_normal_activation(void)
{
	u8 c[10], o, t;
	int base;

	setup("normal activation O1 -> O5", true);
	CHECK(!F.laser && F.laser_on_cmds == 0);
	CHECK(arm() == 0);
	CHECK(!F.laser);			/* arming alone does not switch on */
	rx_uo();
	CHECK(C.pp.state == ONU_O3 && F.laser);
	CHECK(F.dark_checks == 1);
	CHECK(F.burst_set && F.uo.guard_bits == 32 && F.uo.t3_pattern == 0xaa);
	CHECK(F.uo.delimiter[0] == 0xab && F.uo.delimiter[1] == 0x60 &&
	      F.uo.delimiter[2] == 0x73);
	rx_ebl();
	CHECK(F.t3[0] == 121 && F.t3[1] == 55);
	F.int_status |= ONU_INT_SN_REQ_RECV | ONU_INT_SN_ONU_SEND_O3;
	run(200, true, 1);
	CHECK(C.sn_responses == 1 && C.pp.state == ONU_O3);

	rx_assign(9, OTHER_SN);			/* someone else's */
	CHECK(C.pp.state == ONU_O3 && F.onu_id != 9);
	rx_assign(ONU_ID, SN);
	CHECK(C.pp.state == ONU_O4 && F.onu_id == ONU_ID && F.act == ONU_O4);
	run(100, true, 1);
	rx_ranging(ONU_ID, 12345);
	CHECK(C.pp.state == ONU_O5 && F.eqd == 12345 && F.fec && F.act == ONU_O5);

	base = F.ntx;
	rx(ONU_ID, PLOAMD_REQUEST_PASSWORD, NULL);
	CHECK(F.ntx == base + 1 && sent(base, ONU_ID, PLOAMU_PASSWORD, 3));
	onu_ploam_unpack(F.tx[base], &o, &t, c);
	CHECK(!memcmp(c, PW, 10));

	memset(c, 0, sizeof(c));
	c[0] = 0x10; c[1] = 0x00; c[2] = 0x01;	/* Alloc-ID 256, allocate */
	base = F.ntx;
	rx(ONU_ID, PLOAMD_ASSIGN_ALLOC_ID, c);
	CHECK(sent(base, ONU_ID, PLOAMU_ACK, 3) && C.alloc_ids == 1);

	memset(c, 0, sizeof(c));
	c[0] = 1; c[1] = 0x4d; c[2] = 0x20;	/* activate GEM 0x4d2 = 1234 */
	base = F.ntx;
	rx(ONU_ID, PLOAMD_CONFIGURE_PORT_ID, c);
	CHECK(sent(base, ONU_ID, PLOAMU_ACK, 3));
	CHECK(C.omci_gem_valid && C.omci_gem == 1234 && F.omci_port == 1234);
	onu_ploam_unpack(F.tx[base], &o, &t, c);
	CHECK(c[0] == PLOAMD_CONFIGURE_PORT_ID && c[1] == ONU_ID &&
	      c[2] == PLOAMD_CONFIGURE_PORT_ID && c[3] == 1 && c[4] == 0x4d);

	memset(c, 0, sizeof(c));
	put_unaligned_be32(8000, c);		/* BER interval 8000 frames = 1 s */
	base = F.ntx;
	rx(ONU_ID, PLOAMD_BER_INTERVAL, c);
	CHECK(sent(base, ONU_ID, PLOAMU_ACK, 3) && C.ber_interval_ms == 1000);
	run(1100, true, 2);
	CHECK(F.ntx > base + 1 && sent(base + 1, ONU_ID, PLOAMU_REI, 1));

	base = F.ntx;
	rx(ONU_ID, PLOAMD_REQUEST_KEY, NULL);
	CHECK(F.ntx == base + 2 && sent(base, ONU_ID, PLOAMU_ENCRYPTION_KEY, 3) &&
	      sent(base + 1, ONU_ID, PLOAMU_ENCRYPTION_KEY, 3));

	run(60000, true, 3);
	CHECK(C.pp.state == ONU_O5 && F.laser && !C.halted);
	CHECK(F.crit_events == 0);

	onu_ctl_disarm(&C, "test: operator disarm");
	invariants();
	CHECK(!F.laser && !C.armed && C.pp.state == ONU_O2 && F.act == ONU_O2);
	CHECK(F.onu_id == ONU_ID_UNASSIGNED && !F.fec);
	run(5000, true, 0);
	CHECK(!C.halted);
}

static void t_sn_request_without_arm(void)
{
	const u8 ber[10] = { 0, 0, 0x1f, 0x40 };
	int i;

	setup("SN request without arm stays silent", true);
	for (i = 0; i < 5; i++) {
		rx_uo();
		rx_ebl();
		F.int_status |= ONU_INT_SN_REQ_RECV;	/* OLT asks for serials */
		run(3500, true, 0);
	}
	rx(ONU_ID_BCAST, PLOAMD_BER_INTERVAL, ber);	/* would be acknowledged */
	CHECK(C.pp.state == ONU_O2 && F.act == ONU_O2);
	CHECK(F.laser_on_cmds == 0 && !F.laser && F.ntx == 0);
	CHECK(C.ploam_tx_dropped >= 1);
	CHECK(!strcmp(C.gate, "not armed"));
	CHECK(!C.halted);

	setup("arm refused without identity", false);
	CHECK(arm() == -ENOKEY);
	rx_uo();
	CHECK(C.pp.state == ONU_O2 && !F.laser && F.laser_on_cmds == 0);

	setup("arm refused without sync", true);
	run(100, false, 0);
	CHECK(C.pp.state == ONU_O1);
	CHECK(arm() == -ENOLINK);
}

static void t_disable_sn(void)
{
	setup("Disable_Serial_Number (our SN) in O5 -> O7, laser off, sticky", true);
	to_o5();
	rx_disable_sn(DISABLE_SN_DENIED, OTHER_SN);
	CHECK(C.pp.state == ONU_O5 && F.laser);
	rx_disable_sn(DISABLE_SN_DENIED, SN);
	CHECK(C.pp.state == ONU_O7 && C.o7 && C.halted);
	CHECK(!F.laser && F.soft_dis && !F.mpi_tx && F.act == ONU_O1);
	CHECK(!F.serial_set && F.onu_id == ONU_ID_UNASSIGNED);
	rx_disable_sn(DISABLE_SN_PARTICIPATE_ALL, SN);	/* ignored: halted */
	rx_uo();
	run(20000, true, 0);
	CHECK(!F.laser && C.pp.state == ONU_O7 && C.halted);
	CHECK(arm() == -EPERM);
	CHECK(F.crit_events >= 1);

	setup("Disable_Serial_Number (all ONUs) in O3", true);
	to_o3();
	rx_disable_sn(DISABLE_SN_DENIED_ALL, OTHER_SN);
	CHECK(C.pp.state == ONU_O7 && !F.laser && C.halted);
}

static void t_sync_loss_o4(void)
{
	setup("sync loss mid-O4: laser off at once, disarmed", true);
	to_o3();
	rx_assign(ONU_ID, SN);
	CHECK(C.pp.state == ONU_O4 && F.laser);
	now_ms += 20;
	tick(false);			/* one poll without sync */
	CHECK(!F.laser && !C.armed && C.pp.state == ONU_O1 && F.act == ONU_O1);
	CHECK(C.sync_losses == 1 && !C.halted);
	run(1000, false, 0);
	run(100, true, 0);		/* sync back */
	CHECK(C.pp.state == ONU_O2);
	rx_uo();
	rx_ebl();
	CHECK(C.pp.state == ONU_O2 && !F.laser);
	CHECK(!strcmp(C.gate, "not armed"));
	CHECK(arm() == 0);		/* a person can arm again */
	rx_uo();
	CHECK(C.pp.state == ONU_O3 && F.laser);
}

static void t_watchdog(void)
{
	setup("TX watchdog expiry", true);
	to_o5();			/* laser on at t ~= 1.1 s */
	run(298000, true, 2);
	CHECK(F.laser && C.pp.state == ONU_O5);
	run(2000, true, 2);
	CHECK(!F.laser && !C.armed && C.pp.state == ONU_O2);
	CHECK(C.watchdog_expiries == 1 && !C.halted);
	rx_uo();
	CHECK(!F.laser && C.pp.state == ONU_O2);

	setup("TX watchdog: re-arm extends the window", true);
	to_o5();
	run(200000, true, 2);
	CHECK(arm() == 0);		/* re-arm while on */
	run(200000, true, 2);
	CHECK(F.laser && C.pp.state == ONU_O5);
	run(101000, true, 2);
	CHECK(!F.laser && C.watchdog_expiries == 1);
}

static void t_deactivate(void)
{
	setup("Deactivate_ONU-ID (unicast) in O5", true);
	to_o5();
	rx(ONU_ID + 1, PLOAMD_DEACTIVATE_ONU_ID, NULL);	/* not ours */
	CHECK(C.pp.state == ONU_O5 && F.laser);
	rx(ONU_ID, PLOAMD_DEACTIVATE_ONU_ID, NULL);
	CHECK(!F.laser && !C.armed && C.pp.state == ONU_O2 && F.act == ONU_O2);
	CHECK(C.deactivations == 1 && !C.halted);
	rx_uo();
	run(5000, true, 0);
	CHECK(!F.laser && C.pp.state == ONU_O2);

	setup("Deactivate_ONU-ID (broadcast) in O4", true);
	to_o3();
	rx_assign(ONU_ID, SN);
	rx(ONU_ID_BCAST, PLOAMD_DEACTIVATE_ONU_ID, NULL);
	CHECK(!F.laser && C.pp.state == ONU_O2 && !C.armed);

	setup("Deactivate_ONU-ID (broadcast) in O3", true);
	to_o3();
	rx(ONU_ID_BCAST, PLOAMD_DEACTIVATE_ONU_ID, NULL);
	CHECK(!F.laser && C.pp.state == ONU_O2 && !C.armed);
}

static void t_password(void)
{
	u8 c[10], o, t, pw[10];

	setup("Request_Password only in O5 and only for our ONU-ID", true);
	to_o3();
	rx_assign(ONU_ID, SN);
	F.ntx = 0;
	rx(ONU_ID, PLOAMD_REQUEST_PASSWORD, NULL);	/* O4: reference ignores */
	CHECK(F.ntx == 0);
	rx_ranging(ONU_ID, 4000);
	rx(ONU_ID + 1, PLOAMD_REQUEST_PASSWORD, NULL);
	CHECK(F.ntx == 0);
	rx(ONU_ID, PLOAMD_REQUEST_PASSWORD, NULL);
	CHECK(F.ntx == 1 && sent(0, ONU_ID, PLOAMU_PASSWORD, 3));
	onu_ploam_unpack(F.tx[0], &o, &t, c);
	CHECK(!memcmp(c, PW, 10));

	setup("Request_Password with a hex password", true);
	CHECK(onu_parse_password("0x00112233445566778899", 22, pw) == 0);
	onu_ctl_set_identity(&C, SN, pw, ONU_ID_SRC_UCI);
	to_o5();
	F.ntx = 0;
	rx(ONU_ID, PLOAMD_REQUEST_PASSWORD, NULL);
	onu_ploam_unpack(F.tx[0], &o, &t, c);
	CHECK(t == PLOAMU_PASSWORD && c[0] == 0x00 && c[1] == 0x11 && c[9] == 0x99);
	CHECK(onu_ctl_set_identity(&C, SN, PW, ONU_ID_SRC_UCI) == -EBUSY);
}

static void t_rogue(void)
{
	int n;

	setup("rogue: burst counter moves while the laser is off", true);
	run(500, true, 0);
	F.mac_bursts++;
	run(20, true, 0);
	CHECK(C.halted && !F.laser && F.act == ONU_O1);

	setup("rogue: PHY TX frames move while the laser is off", true);
	run(500, true, 0);
	F.phy_frames += 3;
	run(20, true, 0);
	CHECK(C.halted);

	setup("rogue: upstream-sent status while the laser is off", true);
	for (n = 0; n < 2; n++) {
		F.int_status |= ONU_INT_SN_ONU_SEND_O3;
		run(20, true, 0);
	}
	CHECK(!C.halted && C.sent_off_polls == 2);
	F.int_status |= ONU_INT_SN_ONU_SEND_O3;
	run(20, true, 0);		/* the third poll in a row */
	CHECK(C.halted && !F.laser);

	/* issue #77: one stale status read just after the settle time */
	setup("laser off: one upstream-sent status read with still counters does not halt", true);
	to_o3();
	onu_ctl_disarm(&C, "TO1 expired too often");
	CHECK(!F.laser);
	run(120, true, 0);		/* past settle_ms */
	F.int_status |= ONU_INT_SN_ONU_SEND_O3;
	run(20, true, 0);
	CHECK(!C.halted && C.sent_off_polls == 1);
	run(1000, true, 0);
	CHECK(!C.halted && C.sent_off_polls == 0);
	F.int_status |= ONU_INT_PLOAMU_SEND;
	run(20, true, 0);
	F.int_status |= ONU_INT_PLOAMU_SEND;
	run(20, true, 0);
	run(20, true, 0);		/* two, then none: still running */
	CHECK(!C.halted);

	setup("rogue: upstream-sent status with moving counters while the laser is off", true);
	to_o3();
	onu_ctl_disarm(&C, "TO1 expired too often");
	run(500, true, 0);
	F.int_status |= ONU_INT_SN_ONU_SEND_O3;
	F.mac_bursts++;
	run(20, true, 0);		/* the counters halt it at once */
	CHECK(C.halted && !F.laser);
	CHECK(!strcmp(C.halt_reason, "upstream burst counters moved while the laser is off"));

	setup("rogue: more bursts than downstream frames", true);
	to_o5();
	run(40, true, 400);		/* 400 bursts in 160 frames, two polls */
	CHECK(!C.halted && F.laser && C.frame_excess_polls == 2);
	run(20, true, 400);		/* the third poll in a row */
	CHECK(C.halted && !F.laser);
	CHECK(!strcmp(C.halt_reason, "more upstream bursts than downstream frames"));

	/* issue #75: OMCC and a data T-CONT granted apart, two bursts a frame */
	setup("burst check: one burst per T-CONT per frame is allowed", true);
	to_o5();
	{
		u8 a[10] = { 0x10, 0x00, 0x01 };	/* Alloc-ID 256, allocate */

		rx(ONU_ID, PLOAMD_ASSIGN_ALLOC_ID, a);
	}
	CHECK(C.alloc_ids == 1);
	run(5000, true, 320);		/* 320 bursts in 160 frames, every poll */
	CHECK(!C.halted && F.laser && C.frame_excess_polls == 0);
	run(60, true, 500);		/* more than two a frame, three polls: halt */
	CHECK(C.halted && !F.laser);

	setup("burst check: one poll over the frame limit does not halt", true);
	to_o5();
	run(20, true, 400);
	CHECK(!C.halted && C.frame_excess_polls == 1);
	run(20, true, 1);
	CHECK(!C.halted && C.frame_excess_polls == 0);
	run(1000, true, 1);
	CHECK(!C.halted && F.laser);

	setup("rogue: PHY bursts the MAC did not schedule", true);
	to_o5();
	F.phy_bursts += 50;
	run(40, true, 1);		/* two polls over the slack: not yet */
	CHECK(!C.halted && F.laser && C.burst_excess == 50 && C.burst_excess_polls == 2);
	run(20, true, 1);		/* the third: cut off */
	CHECK(C.halted && !F.laser);
	CHECK(!strcmp(C.halt_reason, "PHY sent more bursts than the MAC scheduled"));

	/* the old per-poll check allowed slack + 1/16 of the MAC's bursts */
	setup("rogue: a trickle of unscheduled PHY bursts adds up", true);
	to_o5();
	for (n = 0; n < 6 && !C.halted; n++) {
		F.phy_bursts++;
		run(20, true, 20);
	}
	CHECK(C.halted && !F.laser && n == 5);	/* excess 3, 4, 5: halt */

	/* issue #73: the PHY read late under traffic, the counters agree */
	setup("burst check: a read that sees the PHY ahead once does not halt", true);
	to_o5();
	for (n = 0; n < 50; n++) {
		F.mac_read_lag = n % 2 ? 0 : 15;
		run(20, true, 20);
	}
	CHECK(!C.halted && F.laser && C.burst_excess == 0 && C.burst_excess_max == 15);
	F.mac_read_lag = 15;
	run(20, true, 20);
	F.mac_read_lag = 15;
	run(20, true, 20);
	CHECK(C.burst_excess_polls == 2);
	run(20, true, 20);		/* two in a row, then none: still running */
	CHECK(!C.halted && F.laser && C.burst_excess_polls == 0);

	setup("burst check: an excess at the slack never halts", true);
	to_o5();
	F.phy_bursts += 2;
	run(5000, true, 20);
	CHECK(!C.halted && F.laser && C.burst_excess == 2);

	/* issue #73: the MAC counter survives a module reload, the PHY one restarts */
	setup("burst check: counters that differ before laser on", true);
	F.mac_bursts = 892458;
	F.phy_bursts = 0;
	to_o5();
	run(5000, true, 20);
	CHECK(!C.halted && F.laser && C.burst_excess == 0);
	CHECK(C.on_base_valid && C.on_base_mac_bursts == 892458 && C.on_base_phy_bursts == 0);

	/* a new laser-on takes a new baseline: an old excess does not carry over */
	setup("burst check: each laser-on takes its own baseline", true);
	to_o5();
	F.phy_bursts += 2;
	run(100, true, 20);
	CHECK(!C.halted && C.burst_excess == 2);
	onu_ctl_disarm(&C, "test");
	run(500, true, 0);
	CHECK(!C.halted && !F.laser && !C.on_base_valid);
	CHECK(arm() == 0);
	rx_uo();
	CHECK(F.laser && C.on_base_valid);
	F.phy_bursts++;			/* 3 over the first laser-on's baseline */
	run(1000, true, 20);
	CHECK(!C.halted && F.laser && C.burst_excess == 1);

	/*
	 * issue #89 (v2026.12.41): burst and grant buffer mismatch (bit 18)
	 * with bursts out, as stock: counted and logged, no halt.
	 */
	setup("grant buffer mismatch with bursts out: logged and counted, no halt", true);
	to_o3();
	rx_assign(ONU_ID, SN);
	CHECK(C.pp.state == ONU_O4);
	{
		int i;

		for (i = 0; i < 5; i++) {
			F.int_status |= ONU_INT_BST_SGL_DIFF | ONU_INT_TX_LATE_START;
			run(20, true, 1);
		}
	}
	CHECK(!C.halted && F.laser && C.pp.state == ONU_O4);
	CHECK(C.grant_mismatches == 5 && C.grant_mismatch_logged && C.late_starts == 5);
	rx_ranging(ONU_ID, 289701);
	CHECK(C.pp.state == ONU_O5);
	F.int_status |= ONU_INT_BST_SGL_DIFF;
	run(1000, true, 2);
	CHECK(!C.halted && F.laser && C.grant_mismatches == 6 && F.crit_events == 0);
	/* the OLT throws it out: back to O2, armed again by the service, retries */
	rx(ONU_ID, PLOAMD_DEACTIVATE_ONU_ID, NULL);
	CHECK(!C.halted && !F.laser && C.pp.state == ONU_O2);
	CHECK(arm() == 0);
	rx_uo();
	CHECK(F.laser && C.pp.state == ONU_O3 && !C.grant_mismatch_logged);
	/* a PHY burst the MAC did not send still halts */
	F.int_status |= ONU_INT_BST_SGL_DIFF;
	F.phy_bursts += 3;
	run(100, true, 1);
	CHECK(C.halted && !F.laser);

	setup("grant buffer mismatch with no burst sent: no halt", true);
	CHECK(arm() == 0);
	rx_uo();
	rx_ebl();
	CHECK(F.laser && C.pp.state == ONU_O3);
	{
		int i;

		for (i = 0; i < 10; i++) {
			F.int_status |= ONU_INT_BST_SGL_DIFF;
			run(20, true, 0);
		}
	}
	CHECK(!C.halted && F.laser && C.grant_mismatches == 10);

	/* bits 18/19 with the laser off are not counted here; the off checks rule */
	setup("grant buffer mismatch with the laser off: not counted", true);
	F.int_status |= ONU_INT_BST_SGL_DIFF;
	run(20, true, 0);
	CHECK(!C.halted && C.grant_mismatches == 0);

	/*
	 * issue #89 (follow-up): TX late start (bit 19) with bursts flowing,
	 * in O4 and O5, on every poll. Stock only prints it: no halt, counted.
	 */
	setup("late start with bursts flowing: logged and counted, no halt", true);
	to_o3();
	rx_assign(ONU_ID, SN);
	CHECK(C.pp.state == ONU_O4);
	F.int_status |= ONU_INT_TX_LATE_START | ONU_INT_RANGING_REQ_RECV |
			ONU_INT_SN_ONU_SEND_O4;
	run(20, true, 1);
	CHECK(!C.halted && F.laser && C.late_starts == 1 && C.late_start_logged);
	rx_ranging(ONU_ID, 289317);
	CHECK(C.pp.state == ONU_O5 && F.eqd == 289317);
	{
		int i;

		for (i = 0; i < 50; i++) {
			F.int_status |= ONU_INT_TX_LATE_START;
			run(20, true, 3);
		}
	}
	CHECK(!C.halted && F.laser && C.pp.state == ONU_O5 && C.late_starts == 51);
	CHECK(F.crit_events == 0);
	/* the burst counter checks still guard: a PHY burst the MAC did not send */
	F.phy_bursts += 3;
	run(100, true, 1);
	CHECK(C.halted && !F.laser);

	setup("late start with no burst sent: no halt either", true);
	CHECK(arm() == 0);
	rx_uo();
	rx_ebl();
	CHECK(F.laser && C.pp.state == ONU_O3);
	{
		int i;

		for (i = 0; i < 10; i++) {
			F.int_status |= ONU_INT_TX_LATE_START;
			run(20, true, 0);
		}
	}
	CHECK(!C.halted && F.laser && C.late_starts == 10);
	onu_ctl_disarm(&C, "test");
	CHECK(!F.laser && C.late_starts == 10);
	CHECK(arm() == 0);
	rx_uo();
	CHECK(F.laser && !C.late_start_logged);	/* logged again per laser-on */
	run(20, true, 0);

	setup("rogue: MAC activation state ahead of the controller", true);
	F.act = ONU_O3;			/* nobody wrote O3 */
	run(20, true, 0);
	CHECK(C.halted && !F.laser && F.act == ONU_O1);

	setup("rogue: GPIO21 not high while off", true);
	F.force_gpio_low = true;
	run(20, true, 0);
	CHECK(C.halted);

	setup("rogue: optical power while off", true);
	F.tx_power_uw = 900;
	run(3000, true, 0);
	CHECK(C.halted);

	setup("rogue: optical power above the limit while on", true);
	to_o5();
	F.tx_power_uw = 8000;
	run(1000, true, 1);
	CHECK(C.halted && !F.laser);

	setup("rogue: optics TX fault", true);
	to_o5();
	F.tx_fault = true;
	run(20, true, 1);
	CHECK(C.halted && !F.laser);

	setup("rogue: EqD out of range", true);
	to_o3();
	rx_assign(ONU_ID, SN);
	rx_ranging(ONU_ID, 0x7fffff);
	CHECK(C.halted && !F.laser && C.pp.state == ONU_O1);
}

static void deactivated_o5(const char *name)
{
	setup(name, true);
	to_o5();
	F.tx_power_uw = 1;		/* dark from here on */
	rx(ONU_ID, PLOAMD_DEACTIVATE_ONU_ID, NULL);
}

static void t_standby(void)
{
	int i;

	setup_standby = 7000;
	deactivated_o5("standby: back to O3 without a second dark check");
	CHECK(F.laser && C.standby && C.armed && C.pp.state == ONU_O2 && !F.mpi_tx);
	i = F.dark_checks;
	run(1000, true, 1);
	CHECK(C.standby && !C.halted);
	rx_uo();
	CHECK(C.pp.state == ONU_O3 && F.laser && F.mpi_tx && !C.standby && F.dark_checks == i);
	rx_assign(ONU_ID, SN);
	rx_ranging(ONU_ID, 12345);
	CHECK(C.pp.state == ONU_O5);
	run(1000, true, 1);
	CHECK(!C.halted);

	deactivated_o5("standby: ends in laser off and disarm");
	run(6900, true, 0);
	CHECK(C.standby);
	run(200, true, 0);
	CHECK(!F.laser && !C.armed && !C.halted && C.pp.state == ONU_O2);

	deactivated_o5("standby: a burst halts");
	run(300, true, 0);
	F.phy_bursts++;
	run(20, true, 0);
	CHECK(C.halted && !F.laser);

	deactivated_o5("standby: light halts");
	run(2400, true, 0);
	F.tx_power_uw = 900;		/* the held level of the last burst */
	CHECK(!C.halted);
	run(200, true, 0);
	CHECK(C.halted && !F.laser);

	deactivated_o5("standby: optics fault halts");
	F.tx_fault = true;
	run(20, true, 0);
	CHECK(C.halted && !F.laser);

	deactivated_o5("standby: sync loss switches off");
	run(20, false, 0);
	CHECK(!F.laser && !C.standby && !C.armed);

	deactivated_o5("standby: disarm switches off");
	onu_ctl_disarm(&C, "test");
	CHECK(!F.laser && !C.standby && !C.armed);

	deactivated_o5("standby: not for ever");
	for (i = 2; i <= 4; i++) {
		CHECK(C.standby);
		rx_uo();
		rx_assign(ONU_ID, SN);
		rx_ranging(ONU_ID, 12345);
		run(500, true, 1);
		CHECK(C.pp.state == ONU_O5);
		rx(ONU_ID, PLOAMD_DEACTIVATE_ONU_ID, NULL);
	}
	CHECK(!C.standby && !F.laser && !C.armed && C.pp.state == ONU_O2);

	/* the Nokia: only for a Deactivate right after O5 */
	setup_standby_early = 3000;
	setup("standby, early only: soon after O5", true);
	to_o5();
	run(800, true, 1);
	F.tx_power_uw = 1;
	rx(ONU_ID, PLOAMD_DEACTIVATE_ONU_ID, NULL);
	CHECK(F.laser && C.standby && C.armed && C.pp.state == ONU_O2 && !F.mpi_tx);
	run(2000, true, 0);
	rx_uo();
	CHECK(C.pp.state == ONU_O3 && F.laser && F.mpi_tx && !C.standby && !C.halted);

	setup("standby, early only: later on laser off and disarm", true);
	to_o5();
	run(3500, true, 1);
	CHECK(C.pp.state == ONU_O5 && !C.halted);
	F.tx_power_uw = 1;
	rx(ONU_ID, PLOAMD_DEACTIVATE_ONU_ID, NULL);
	CHECK(!F.laser && !C.standby && !C.armed && !C.halted && C.pp.state == ONU_O2);
	setup_standby_early = 0;
	setup_standby = 0;
}

/* log lines wait while the OLT is timing us, and always come out afterwards */
static void t_log_hold(void)
{
	setup_standby = 7000;
	setup_standby_early = 3000;
	setup("log hold: O3 to early O5 and standby", true);
	CHECK(!onu_ctl_log_hold(&C) && !onu_ctl_hurry(&C));
	to_o5();
	CHECK(onu_ctl_log_hold(&C) && !onu_ctl_hurry(&C));
	run(800, true, 1);
	CHECK(onu_ctl_log_hold(&C));
	F.tx_power_uw = 1;
	rx(ONU_ID, PLOAMD_DEACTIVATE_ONU_ID, NULL);
	CHECK(C.standby && onu_ctl_log_hold(&C) && onu_ctl_hurry(&C));
	run(2000, true, 0);
	rx_uo();
	CHECK(C.pp.state == ONU_O3 && onu_ctl_log_hold(&C) && onu_ctl_hurry(&C));
	run(300, true, 0);
	CHECK(C.pp.state == ONU_O3 && onu_ctl_log_hold(&C) && !onu_ctl_hurry(&C));
	rx_assign(ONU_ID, SN);
	CHECK(C.pp.state == ONU_O4 && onu_ctl_log_hold(&C) && onu_ctl_hurry(&C));
	rx_ranging(ONU_ID, 12345);
	CHECK(C.pp.state == ONU_O5 && onu_ctl_log_hold(&C));
	run(3100, true, 1);
	CHECK(C.pp.state == ONU_O5 && !onu_ctl_log_hold(&C));
	onu_ctl_halt(&C, "test");
	CHECK(!onu_ctl_log_hold(&C) && !onu_ctl_hurry(&C));
	setup_standby_early = 0;
	setup_standby = 0;
}

/* messages that waited during the dark check were sent to an ONU in O2 */
static void t_stale_messages(void)
{
	setup("stale Assign_ONU-ID after the dark check", true);
	CHECK(arm() == 0);
	F.pending = 3;
	rx_uo();
	F.pending = 0;
	CHECK(C.pp.state == ONU_O3);
	rx_uo();
	rx_ebl();				/* used although it waited */
	CHECK(F.t3[0] == 121 && F.t3[1] == 55);
	rx_assign(ONU_ID, SN);			/* the third: too old */
	CHECK(C.pp.state == ONU_O3 && F.onu_id != ONU_ID);
	rx_assign(ONU_ID, SN);			/* a new one */
	CHECK(C.pp.state == ONU_O4 && F.onu_id == ONU_ID);
}

static void t_gates(void)
{
	/* options 0x01: power level mode 1; 0x10: SN masking */
	const u8 plm_uo[10] = { 32, 0, 0, 0xaa, 0xab, 0x60, 0x73, 0x01, 0, 0 };
	const u8 bad_uo[10] = { 32, 0, 0, 0xaa, 0xab, 0x60, 0x73, 0x10, 0, 0 };

	setup("dark check fails: never O3, halted", true);
	F.dark_ret = -EIO;
	CHECK(arm() == 0);
	rx_uo();
	CHECK(F.dark_checks == 1 && F.laser_on_cmds == 1);
	CHECK(!F.laser && C.halted && C.pp.state == ONU_O1 && F.act == ONU_O1);
	CHECK(!F.serial_set);
	rx_uo();
	CHECK(F.laser_on_cmds == 1);

	setup("optics not calibrated: arm refused", true);
	F.optics_ret = -ENODEV;
	CHECK(arm() == -ENODEV);
	rx_uo();
	CHECK(!F.laser && F.laser_on_cmds == 0);

	setup("optics lose calibration after arm: O3 refused", true);
	CHECK(arm() == 0);
	F.optics_ret = -ENODEV;
	rx_uo();
	CHECK(!F.laser && F.laser_on_cmds == 0 && C.pp.state == ONU_O2);

	setup("Upstream_Overhead with a power level mode: accepted, O3 (#151)", true);
	CHECK(arm() == 0);
	rx(ONU_ID_BCAST, PLOAMD_UPSTREAM_OVERHEAD, plm_uo);
	CHECK(F.laser && C.pp.state == ONU_O3 && C.uo_valid && C.uo.power_level == 1);

	setup("Upstream_Overhead asking for SN masking: refused", true);
	CHECK(arm() == 0);
	rx(ONU_ID_BCAST, PLOAMD_UPSTREAM_OVERHEAD, bad_uo);
	CHECK(!F.laser && C.pp.state == ONU_O2 && !C.uo_valid);

	setup("laser enable readback fails: halted", true);
	F.laser_on_ret = -EIO;
	CHECK(arm() == 0);
	rx_uo();
	CHECK(!F.laser && C.halted);

	setup("TO1: back to O2, then disarm after max_to1", true);
	to_o3();
	run(10000, true, 0);
	CHECK(!F.laser && C.pp.state == ONU_O2 && C.armed && C.to1_count == 1);
	rx_uo();
	CHECK(F.laser && C.pp.state == ONU_O3);
	run(10000, true, 0);
	rx_uo();
	CHECK(F.laser && C.to1_count == 2);
	run(10000, true, 0);
	CHECK(!F.laser && !C.armed && C.to1_count == 3);
	rx_uo();
	CHECK(!F.laser && C.pp.state == ONU_O2);

	setup("TO1 restarts on O4 entry", true);
	to_o3();
	run(9000, true, 0);
	rx_assign(ONU_ID, SN);
	run(9000, true, 1);
	CHECK(F.laser && C.pp.state == ONU_O4);
	run(1100, true, 1);
	CHECK(!F.laser && C.pp.state == ONU_O2);

	setup("shutdown in O5: laser off, identity wiped", true);
	to_o5();
	onu_ctl_shutdown(&C);
	invariants();
	CHECK(!F.laser && F.act == ONU_O1 && !F.serial_set);
	CHECK(!C.identity_loaded);
	{
		u8 zero[10] = { 0 };

		CHECK(!memcmp(C.sn, zero, 8) && !memcmp(C.passwd, zero, 10));
		CHECK(!memcmp(C.pp.sn, zero, 8) && !memcmp(C.pp.passwd, zero, 10));
	}

	setup("O2 duplicate filter passes the 1st and 4th copy", true);
	CHECK(arm() == 0);
	F.dark_ret = 0;
	rx_uo();			/* 1st: O3 */
	CHECK(C.pp.state == ONU_O3);
	rx_assign(ONU_ID, SN);		/* O4 */
	rx_ranging(ONU_ID, 100);	/* O5 */
	F.ntx = 0;
	rx(ONU_ID, PLOAMD_REQUEST_PASSWORD, NULL);
	rx(ONU_ID, PLOAMD_REQUEST_PASSWORD, NULL);
	rx(ONU_ID, PLOAMD_REQUEST_PASSWORD, NULL);
	CHECK(F.ntx == 1);
	rx(ONU_ID, PLOAMD_REQUEST_PASSWORD, NULL);
	CHECK(F.ntx == 2);
}

static void t_dark_test(void)
{
	const char *why;

	dark_test_in_setup = false;
	setup("arm refused before a dark test", true);
	CHECK(arm() == -EPERM);
	rx_uo();
	CHECK(!F.laser && F.laser_on_cmds == 0 && C.pp.state == ONU_O2);

	setup("dark test refused while the downstream is synced", true);
	CHECK(onu_ctl_dark_test(&C, now_ms, &why) == -EBUSY);
	CHECK(F.laser_on_cmds == 0 && !C.dark_tested);

	setup("dark test refused without calibrated optics", true);
	run(100, false, 0);
	F.optics_ret = -ENODEV;
	CHECK(onu_ctl_dark_test(&C, now_ms, &why) == -ENODEV);
	CHECK(F.laser_on_cmds == 0);

	setup("dark test fails (light with no grant): halted", true);
	run(100, false, 0);
	F.dark_ret = -EIO;
	CHECK(onu_ctl_dark_test(&C, now_ms, &why) == -EIO);
	invariants();
	CHECK(C.halted && !F.laser && F.soft_dis && F.act == ONU_O1 && !C.dark_tested);
	run(100, true, 0);
	CHECK(arm() == -EPERM);
	rx_uo();
	CHECK(!F.laser && F.laser_on_cmds == 1);

	setup("dark test passes unplugged, then arm works after re-plug", true);
	run(100, false, 0);
	CHECK(onu_ctl_dark_test(&C, now_ms, &why) == 0 && C.dark_tested);
	CHECK(!F.laser && F.laser_off_cmds >= 1);
	run(100, true, 0);
	CHECK(arm() == 0);
	rx_uo();
	CHECK(C.pp.state == ONU_O3 && F.laser && last_dark_ms == 1500);

	setup("dark test refused while armed", true);
	run(100, false, 0);
	C.armed = true;
	CHECK(onu_ctl_dark_test(&C, now_ms, &why) == -EBUSY);
	C.armed = false;
	dark_test_in_setup = true;
}

static void put_le16(u8 *p, u16 v)
{
	p[0] = (u8)v;
	p[1] = (u8)(v >> 8);
}

static u16 csum(const u8 *p, int n)
{
	u32 s = 0;
	int i;

	for (i = 0; i < n; i++)
		s += p[i];
	return (u16)(-(s & 0xffff));
}

static void t_identity(void)
{
	struct onu_identity_text it;
	u8 sn[8], pw[10], rec[ONU_RI_RECORD_LEN];
	const char *txt = "serial=ZTST0000BEEF\npassword=testpass\n";
	int i;

	cur_test = "identity parsers";
	printf("%s\n", cur_test);
	CHECK(onu_parse_serial("ZTST0000BEEF", 12, sn) == 0 && !memcmp(sn, SN, 8));
	CHECK(onu_parse_serial("ZTST0000BEE", 11, sn) == -EINVAL);
	CHECK(onu_parse_serial("ZT-T0000BEEF", 12, sn) == -EINVAL);
	CHECK(onu_parse_serial("ZTST0000BEEG", 12, sn) == -EINVAL);
	CHECK(onu_parse_password("testpass", 8, pw) == 0 && !memcmp(pw, PW, 10));
	CHECK(onu_parse_password("00112233445566778899", 20, pw) == 0 &&
	      pw[0] == 0x00 && pw[9] == 0x99);
	CHECK(onu_parse_password("abcdefghijk", 11, pw) == -EINVAL);
	CHECK(onu_parse_password("", 0, pw) == -EINVAL);
	CHECK(onu_parse_password("tab\there", 8, pw) == -EINVAL);
	CHECK(onu_parse_identity_text(txt, strlen(txt), &it) == 0);
	CHECK(it.has_serial && it.has_password && !memcmp(it.sn, SN, 8) &&
	      !memcmp(it.passwd, PW, 10));
	CHECK(onu_parse_identity_text("serial=\npassword=x\n", 19, &it) == 0 &&
	      !it.has_serial && it.has_password);
	CHECK(onu_parse_identity_text("loid=abc\n", 9, &it) == -EINVAL);
	CHECK(onu_parse_identity_text("serial=bad\n", 11, &it) == -EINVAL && !it.has_serial);

	/* synthetic `ri` record */
	for (i = 0; i < ONU_RI_RECORD_LEN; i++)
		rec[i] = (u8)(i * 7 + 3);
	memcpy(rec + 0x02, "ZTST", 4);
	memcpy(rec + 0x58, SN + 4, 4);
	memcpy(rec + 0x4e, PW, 10);
	put_le16(rec + 0x7c, csum(rec, 0x7c));
	put_le16(rec + 0xfc, csum(rec + 0x80, 0x7c));
	memset(sn, 0, 8);
	CHECK(onu_parse_ri(rec, sizeof(rec), sn, pw) == 0);
	CHECK(!memcmp(sn, SN, 8) && !memcmp(pw, PW, 10));
	rec[0x10] ^= 1;
	CHECK(onu_parse_ri(rec, sizeof(rec), sn, pw) == -EBADMSG);
	rec[0x10] ^= 1;
	rec[0xa0] ^= 1;
	CHECK(onu_parse_ri(rec, sizeof(rec), sn, pw) == -EBADMSG);
	rec[0xa0] ^= 1;
	memset(rec + 0x58, 0xff, 4);
	put_le16(rec + 0x7c, csum(rec, 0x7c));
	CHECK(onu_parse_ri(rec, sizeof(rec), sn, pw) == -ENODATA);
	CHECK(onu_parse_ri(rec, 0x80, sn, pw) == -EINVAL);
}

/* O3 window that ends at TO1; @answer: the MAC sent SN responses */
static void o3_no_onu_id(bool answer)
{
	if (!C.armed)
		CHECK(arm() == 0);
	rx_uo();
	CHECK(C.pp.state == ONU_O3 && F.laser);
	if (answer)
		F.int_status |= ONU_INT_SN_REQ_RECV | ONU_INT_SN_ONU_SEND_O3;
	run(10000, true, answer ? 1 : 0);
	CHECK(C.pp.state == ONU_O2 && !F.laser);
}

static void t_o3_preamble(void)
{
	const u8 uo_75[10] = { 32, 0, 0, 0xaa, 0xab, 0x59, 0x83, 0x20, 0, 0 };
	const u8 ebl_75[10] = { 41, 18 };

	/* the OLTs that register today: O5 length in O3, nothing changes */
	setup("O3 preamble auto: first O3 sends the O5 length, kept on success", true);
	to_o5();
	CHECK(F.o3_preamble_calls == 1 && !F.o3_preranged && !C.o3_preranged);
	CHECK(C.o3_preamble_switches == 0);
	rx(ONU_ID, PLOAMD_DEACTIVATE_ONU_ID, NULL);
	CHECK(C.pp.state == ONU_O2 && !F.laser);
	o3_no_onu_id(false);		/* no SN grant at all: proves nothing */
	CHECK(F.o3_preamble_calls == 2 && !F.o3_preranged);
	CHECK(C.o3_preamble_switches == 0);

	/* issues #75/#77/#129: known by the delimiter, the O3/O4 length at once */
	setup("O3 preamble auto: the ab5983 OLT gets O3/O4 first", true);
	CHECK(arm() == 0);
	rx(ONU_ID_BCAST, PLOAMD_UPSTREAM_OVERHEAD, uo_75);
	rx(ONU_ID_BCAST, PLOAMD_EXT_BURST_LENGTH, ebl_75);
	CHECK(C.pp.state == ONU_O3 && F.o3_preranged && !C.o3_preamble_switches);
	CHECK(F.t3[0] == 41 && F.t3[1] == 18);
	rx_assign(ONU_ID, SN);
	CHECK(C.pp.state == ONU_O4);
	F.int_status |= ONU_INT_RANGING_REQ_RECV | ONU_INT_SN_ONU_SEND_O4;
	run(20, true, 1);
	rx_ranging(ONU_ID, 12345);
	CHECK(C.pp.state == ONU_O5 && !C.halted);
	/* what got the ONU-ID stays for the next registration */
	rx(ONU_ID, PLOAMD_DEACTIVATE_ONU_ID, NULL);
	CHECK(arm() == 0);
	rx(ONU_ID_BCAST, PLOAMD_UPSTREAM_OVERHEAD, uo_75);
	CHECK(C.pp.state == ONU_O3 && F.o3_preranged && !C.o3_preamble_switches);
	/* no ONU-ID there either: the other one next, and the delimiter does not undo it */
	F.int_status |= ONU_INT_SN_REQ_RECV | ONU_INT_SN_ONU_SEND_O3;
	run(10000, true, 1);
	CHECK(C.pp.state == ONU_O2 && C.o3_preamble_switches == 1 && !C.o3_preranged);
	rx(ONU_ID_BCAST, PLOAMD_UPSTREAM_OVERHEAD, uo_75);
	CHECK(C.pp.state == ONU_O3 && !F.o3_preranged);

	setup("O3 preamble auto: no ONU-ID after SN responses swaps to O3/O4", true);
	o3_no_onu_id(true);
	CHECK(C.o3_preranged && C.o3_preamble_switches == 1);
	rx_uo();
	CHECK(C.pp.state == ONU_O3 && F.o3_preranged && F.o3_preamble_calls == 2);
	rx_assign(ONU_ID, SN);
	CHECK(C.pp.state == ONU_O4);

	setup("O3 preamble auto: alternates while neither works, across arms", true);
	o3_no_onu_id(true);
	CHECK(C.o3_preranged && C.o3_preamble_switches == 1);
	o3_no_onu_id(true);
	CHECK(!C.o3_preranged && C.o3_preamble_switches == 2);
	o3_no_onu_id(true);		/* 3rd TO1 disarms (max_to1 3) */
	CHECK(!C.armed && C.o3_preranged && C.o3_preamble_switches == 3);
	o3_no_onu_id(true);		/* re-armed by the service */
	CHECK(F.o3_preamble_calls == 4 && F.o3_preranged);	/* sent this time */
	CHECK(!C.o3_preranged && C.o3_preamble_switches == 4);	/* next time */
	CHECK(F.crit_events == 0 && !C.halted);

	setup("O3 preamble auto: TO1 in O4 swaps nothing", true);
	to_o3();
	rx_assign(ONU_ID, SN);
	CHECK(C.pp.state == ONU_O4);
	run(10000, true, 0);
	CHECK(C.pp.state == ONU_O2 && C.o3_preamble_switches == 0 && !C.o3_preranged);

	setup_o3_preamble = ONU_O3_PRE_PRERANGED;
	setup("O3 preamble fixed pre-ranged (o3_phy_oper=2)", true);
	o3_no_onu_id(true);
	CHECK(F.o3_preranged && C.o3_preranged && C.o3_preamble_switches == 0);
	rx_uo();
	CHECK(F.o3_preranged);

	setup_o3_preamble = ONU_O3_PRE_RANGED;
	setup("O3 preamble fixed ranged (o3_phy_oper=3)", true);
	o3_no_onu_id(true);
	CHECK(!F.o3_preranged && !C.o3_preranged && C.o3_preamble_switches == 0);
	rx(ONU_ID_BCAST, PLOAMD_UPSTREAM_OVERHEAD, uo_75);
	CHECK(!F.o3_preranged && F.o3_preamble_calls == 2);
	setup_o3_preamble = ONU_O3_PRE_AUTO;
}

/* ------------------------------------------------------------------ */
/* Upstream timing arithmetic (onu-timing.h, issue #89 trials)         */

static void t_timing(void)
{
	u32 byte, bit, fine;

	cur_test = "timing: O4 split";
	onu_eqd_split(289311, &byte, &bit);
	CHECK(byte == 289304 && bit == 7);

	/* stock ploam_eqd_adjustment(); the first three are from a router log */
	cur_test = "timing: stock O5 arithmetic";
	byte = 289320; bit = 0;
	onu_eqd_o5_stock(&byte, &bit, 2, -9);
	CHECK(byte == 289336 && bit == 7);
	byte = 289312; bit = 4;
	onu_eqd_o5_stock(&byte, &bit, 1, -6);
	CHECK(byte == 289320 && bit == 6);
	byte = 289304; bit = 7;
	onu_eqd_o5_stock(&byte, &bit, 3, 7);
	CHECK(byte == 289360 && bit == 6);
	/* the TX sync offset picks the word: same changes with offset 0 */
	byte = 289320; bit = 0;
	onu_eqd_o5_stock(&byte, &bit, 0, -9);
	CHECK(byte == 289272 && bit == 7);
	byte = 289304; bit = 7;
	onu_eqd_o5_stock(&byte, &bit, 0, 7);
	CHECK(byte == 289296 && bit == 6);
	/* within the same byte: bit part only */
	byte = 289304; bit = 2;
	onu_eqd_o5_stock(&byte, &bit, 0, 3);
	CHECK(byte == 289304 && bit == 5);
	/* no change, no write */
	byte = 289304; bit = 2;
	onu_eqd_o5_stock(&byte, &bit, 3, 0);
	CHECK(byte == 289304 && bit == 2);

	cur_test = "timing: psync fine tune (stock gpon_detect_phy_ready)";
	fine = 99;
	CHECK(onu_psync_fine(20, 100, 100, &fine) && fine == 20);
	CHECK(onu_psync_fine(20, 100, 106, &fine) && fine == 23);
	CHECK(onu_psync_fine(20, 100, 95, &fine) && fine == 18);	/* -5/2 = -2 */
	CHECK(onu_psync_fine(20, 100, 85, &fine) && fine == 13);
	CHECK(onu_psync_fine(20, 100, 115, &fine) && fine == 27);
	fine = 99;
	CHECK(!onu_psync_fine(20, 100, 116, &fine) && fine == 99);
	CHECK(!onu_psync_fine(20, 100, 84, &fine) && fine == 99);
	CHECK(onu_psync_fine(3, 100, 85, &fine) && fine == 0);		/* clamped */
	CHECK(onu_psync_fine(250, 100, 115, &fine) && fine == 255);

	cur_test = "timing: internal delay trial offset";
	CHECK(onu_int_delay_trial(144, 0) == 144);
	CHECK(onu_int_delay_trial(144, -16) == 128);
	CHECK(onu_int_delay_trial(144, 32) == 176);
	CHECK(onu_int_delay_trial(10, -20) == 0);
	CHECK(onu_int_delay_trial(4090, 10) == ONU_INT_DELAY_MAX);
}

/* Extended VLAN rule choice: the rule set an Airtel OLT sent (#77), in its
 * order. VLAN 100 <-> 2958 (Internet) and 660 <-> 1005 come after the
 * transparent "any VID" rules; exact VIDs must still win both ways. */
static void t_vlan(void)
{
	const struct g2425g_omci_vlan vl[] = {
		{ .uni_vid = G2425G_VID_UNTAGGED, .net_vid = 0xffff, .action = G2425G_VLAN_TRANSPARENT },
		{ .uni_vid = G2425G_VID_ANY, .net_vid = G2425G_VID_ANY, .action = G2425G_VLAN_TRANSPARENT },
		{ .uni_vid = G2425G_VID_ANY, .net_vid = G2425G_VID_ANY, .action = G2425G_VLAN_TRANSPARENT,
		  .double_tagged = 1 },
		{ .uni_vid = 100, .net_vid = 2958, .action = G2425G_VLAN_TRANSLATE },
		{ .uni_vid = 660, .net_vid = 1005, .action = G2425G_VLAN_TRANSLATE },
	};
	const struct g2425g_omci_vlan drop_first[] = {
		{ .uni_vid = 100, .net_vid = 2958, .action = G2425G_VLAN_DROP },
		{ .uni_vid = 101, .net_vid = 2958, .action = G2425G_VLAN_TRANSLATE },
		{ .uni_vid = 7, .net_vid = 0xffff, .action = G2425G_VLAN_TRANSLATE },
	};
	const unsigned int n = ARRAY_SIZE(vl);

	cur_test = "vlan: downstream exact VID beats a transparent any";
	CHECK(onu_vlan_ds(vl, n, true, 2958) == &vl[3]);
	CHECK(onu_vlan_ds(vl, n, true, 1005) == &vl[4]);
	cur_test = "vlan: downstream other VIDs pass transparently";
	CHECK(onu_vlan_ds(vl, n, true, 42) == &vl[1]);
	CHECK(onu_vlan_ds(vl, n, false, 0) == &vl[0]);
	cur_test = "vlan: upstream exact VID beats any";
	CHECK(onu_vlan_us(vl, n, true, 100) == &vl[3]);
	CHECK(onu_vlan_us(vl, n, true, 660) == &vl[4]);
	CHECK(onu_vlan_us(vl, n, true, 42) == &vl[1]);
	CHECK(onu_vlan_us(vl, n, false, 0) == &vl[0]);
	cur_test = "vlan: no rule";
	CHECK(onu_vlan_ds(vl + 3, 2, true, 42) == NULL);
	CHECK(onu_vlan_us(vl + 3, 2, false, 0) == NULL);
	cur_test = "vlan: drop rules are skipped downstream; untagged translate";
	CHECK(onu_vlan_ds(drop_first, 3, true, 2958) == &drop_first[1]);
	CHECK(onu_vlan_ds(drop_first, 3, false, 0) == &drop_first[2]);
}

int main(int argc, char **argv)
{
	if (argc > 1 && !strcmp(argv[1], "-v"))
		verbose = 1;

	t_normal_activation();
	t_sn_request_without_arm();
	t_disable_sn();
	t_sync_loss_o4();
	t_watchdog();
	t_deactivate();
	t_password();
	t_rogue();
	t_standby();
	t_log_hold();
	t_stale_messages();
	t_gates();
	t_dark_test();
	t_identity();
	t_o3_preamble();
	t_timing();
	t_vlan();

	printf("\n%d checks, %d failures\n", checks, failures);
	return failures ? 1 : 0;
}
