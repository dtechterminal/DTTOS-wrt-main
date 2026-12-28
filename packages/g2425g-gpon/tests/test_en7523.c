// SPDX-License-Identifier: GPL-2.0-only
/*
 * Host test for the PON PHY and the receive monitor on the EN7523 (GX Group
 * MT41P). It compiles the drivers' own sources against a fake chip and checks
 *  - that the EN7523 set-up writes what the stock phy.ko writes, in its order
 *    (expected/en7523-phy.trace), but for the omissions listed below;
 *  - that no transmitter register is written, nothing touches the pins, and no
 *    register is used that stock does not use or that hangs the bus;
 *  - that the monitor does not start, or stops, when the pin that holds the
 *    laser off is not held, each condition on its own, or a burst is counted;
 *  - that it reads the state, the signal and the messages right, and when the
 *    PHY gets another try: on the EN7523 only with light, and with the test's switch
 *    (test_dark_pulse_ms) only without;
 *  - that no register is touched while a reset is on, whatever a second core does;
 *  - that the EN7528 writes are what they were (expected/en7528-*.trace).
 * usage: test-en7523 DIR | test-en7523 --en7528 | --en7528-phy (print those
 * traces, with and without the MAC)
 */
#include <pthread.h>
#include <sched.h>
#include <stdarg.h>
#include "kstub.h"
#include "../src/phy-xpon-core.c"
#include "../src/phy-xpon-en7528.c"
#include "../src/phy-xpon-en7523.c"
#include "../src/gpon-rxmon.c"

#define SCU		0x1fb00000u
#define CHIP_SCU	0x1fa20000u
#define PHY		0x1faf0000u
#define GMAC		0x1fb64000u
#define GPIO		0x1fbf0200u
#define PINMUX		(CHIP_SCU + 0x218)
#define PHY_RST		(SCU + 0x830)		/* bit 0 */
#define MAC_RST		(SCU + 0x834)		/* bit 31 */

static int checks, failures;
static const char *cur = "";
#define CHECK(c) do { checks++; if (!(c)) { failures++; \
	printf("  FAIL %s:%d [%s] %s\n", __FILE__, __LINE__, cur, #c); } } while (0)

/* --- the fake chip -------------------------------------------------------- */
struct ev { char kind; u32 a, v; };	/* W address value, D microseconds */
static struct ev ev[4000];
static int nev;
static struct { u32 a, v; } reg[1000];
static int nreg, state;
static bool en7523, fe_tx, verbose;
static bool fe_light, fe_sure;		/* the optics chip sees light; and can tell */
static bool pulse;			/* the PHY's reset pulse is on */
static u32 dying;			/* this register gives nonsense after so many reads */
static u32 waking;			/* and this one only at its first read */
static int reads_left;
static bool no_answer;			/* the last read gave 0xdeadbeef */
static u32 fifo[12];			/* the MAC's downstream messages */
static int fifo_at, fifo_n;
static u32 stock_off[200];
static int nstock;
static char last_log[400];
unsigned long jiffies;

static struct ev *add(char kind, u32 a, u32 v)
{
	if (nev == ARRAY_SIZE(ev))
		abort();
	ev[nev] = (struct ev){ kind, a, v };
	return &ev[nev++];
}

/* the same as start_value() in the MT41P repository's tests/fibre-stock.py */
static u32 start_value(u32 a)
{
	u32 v = state == 0 ? 0 : state == 1 ? ~0U : (a * 0x9e3779b1u) ^ (a >> 3);

	if (a == CHIP_SCU + 0x254)
		v |= BIT(19);
	if (en7523 && v == ~0U && (a == SCU + 0x860 || a == SCU + 0x92c))
		v >>= 1;	/* all ones there is a failed read */
	return v;
}

static u32 *cell(u32 a)
{
	int i;

	for (i = 0; i < nreg; i++)
		if (reg[i].a == a)
			return &reg[i].v;
	if (nreg == ARRAY_SIZE(reg))
		abort();
	reg[nreg].a = a;
	reg[nreg].v = start_value(a);
	return &reg[nreg++].v;
}

/* what hangs the bus on the router must not happen here */
static void bus(u32 a)
{
	int i;

	if (a >= PHY && a < PHY + 0x5000)
		CHECK(!pulse);				/* and nothing but its end while it is on */
	if (!en7523)
		return;
	if (a >= PHY && a < PHY + 0x5000) {
		for (i = 0; i < nstock && stock_off[i] != a - PHY; i++)
			;
		CHECK(i < nstock);			/* an offset stock uses */
		CHECK(!(*cell(PHY_RST) & BIT(0)));	/* out of reset */
	}
	if (a >= GMAC && a < GMAC + 0x1000) {
		CHECK(!pulse);				/* its clock may come from the PHY */
		CHECK(!(*cell(SCU + 0x70) & 0xff));	/* GPON is selected */
		CHECK(!(*cell(MAC_RST) & BIT(31)));
	}
}

u32 readl(const void *p)
{
	u32 a = (uintptr_t)p;

	bus(a);
	no_answer = a == dying && reads_left-- <= 0;
	if (no_answer)
		return 0xdeadbeef;
	if (a == waking) {			/* 0xdeadbeef once */
		waking = 0;
		return 0xdeadbeef;
	}
	if (fifo_at < fifo_n && a == GMAC + 0x058)
		return fifo_n - fifo_at;
	if (fifo_at < fifo_n && a == GMAC + 0x05c)
		return fifo[fifo_at++];
	return *cell(a);
}

static void put(u32 a, u32 v)
{
	add('W', a, v);
	/* what no register gave is not written, however many bits are changed */
	if (no_answer && a == dying)
		CHECK(v == ~0U || __builtin_popcount(v ^ 0xdeadbeef) > 8);
	/* 0x860 is GPIO_SSR, a register of the pins: stock's bit and no other */
	if (en7523 && (a == SCU + 0x860 || a == SCU + 0x92c))
		CHECK(!((*cell(a) ^ v) & ~(a == SCU + 0x860 ? BIT(10) : BIT(2))));
	if (a == GMAC + 0x008)			/* interrupt status: write 1 to clear */
		*cell(a) &= ~v;
	else
		*cell(a) = v;
}

void writel(u32 v, void *p)
{
	const u32 rst = BIT(31) | BIT(27), a = (uintptr_t)p;

	/* a pulse sets both bits of 0x108 and takes them back */
	if (a == PHY + 0x108 && pulse)
		pulse = false;
	else if (a == PHY + 0x108 && (v & rst) == rst && (*cell(a) & rst) != rst) {
		bus(a);
		pulse = true;
		put(a, v);
		return;
	}
	bus(a);
	put(a, v);
}

/* --- the second core -------------------------------------------------------- */
/*
 * While a pulse is on, a second thread does what "second" says. The test goes on
 * once that has ended, or waits for a lock. Whatever it waits for, it gets when the
 * lock is released, before anything else happens: no two things at once in the chip.
 */
static void (*second)(void);
static pthread_t second_thread;
static bool second_runs, second_done;
static int *second_waits, second_waited, second_ran;
static __thread bool on_second;

/* what is in a lock: 0 free, 1 this side has it, 2 the second core */
void take(int *lock)
{
	int nobody = 0;

	while (!__atomic_compare_exchange_n(lock, &nobody, on_second ? 2 : 1, false,
					    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
		nobody = 0;
		if (!on_second)
			abort();		/* nobody would ever release it */
		second_waited = 1;
		__atomic_store_n(&second_waits, lock, __ATOMIC_RELEASE);
		sched_yield();
	}
	if (on_second)
		__atomic_store_n(&second_waits, NULL, __ATOMIC_RELEASE);
}

/* until it has ended, or waits for a lock that this side has */
static void let_second_run(void)
{
	for (;;) {
		int *lock = __atomic_load_n(&second_waits, __ATOMIC_ACQUIRE);

		if (__atomic_load_n(&second_done, __ATOMIC_ACQUIRE)) {
			pthread_join(second_thread, NULL);
			second_runs = false;
			return;
		}
		if (lock && __atomic_load_n(lock, __ATOMIC_ACQUIRE) == 1)
			return;
		sched_yield();
	}
}

void release(int *lock)
{
	if (__atomic_load_n(lock, __ATOMIC_ACQUIRE) != (on_second ? 2 : 1))
		abort();
	__atomic_store_n(lock, 0, __ATOMIC_RELEASE);
	if (!on_second && second_runs)
		let_second_run();
}

static void *run_second(void *unused)
{
	on_second = true;
	second();
	__atomic_store_n(&second_done, true, __ATOMIC_RELEASE);
	return unused;
}

void delay_us(unsigned int us)
{
	add('D', 0, us);
	if (!pulse || !second || second_runs || on_second)
		return;
	second_done = false;
	second_waits = NULL;
	second_runs = true;
	second_ran++;
	if (pthread_create(&second_thread, NULL, run_second, NULL))
		abort();
	let_second_run();
}

void klog(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	vsnprintf(last_log, sizeof(last_log), fmt, ap);
	va_end(ap);
	if (verbose)
		printf("L %s", last_log);
}

/* --- the reset controller, the optics, the PHY framework -------------------- */
struct reset_control { u32 a, bit; };
static struct reset_control phy_rst = { PHY_RST, BIT(0) }, mac_rst = { MAC_RST, BIT(31) };

int reset_control_assert(struct reset_control *r)
{
	if (r)
		put(r->a, *cell(r->a) | r->bit);
	return 0;
}

int reset_control_deassert(struct reset_control *r)
{
	if (r)
		put(r->a, *cell(r->a) & ~r->bit);
	return 0;
}

struct reset_control *devm_reset_control_get_optional_exclusive(struct device *dev, const char *id)
{
	(void)dev;
	return !en7523 ? NULL : !strcmp(id, "phy") ? &phy_rst : !strcmp(id, "mac") ? &mac_rst : NULL;
}

struct optical_frontend { int x; };
static struct optical_frontend fe;

struct optical_frontend *devm_optical_frontend_get_optional(struct device *dev, const char *name)
{
	(void)dev, (void)name;
	return &fe;
}

int optical_frontend_get_state(struct optical_frontend *f, struct optical_frontend_state *st)
{
	(void)f;
	st->valid = OPTICAL_FRONTEND_STATE_F_TX_ENABLED | (fe_sure ? OPTICAL_FRONTEND_STATE_F_RX_LOS : 0);
	st->tx_enabled = fe_tx;
	st->rx_los = !fe_light;
	return 0;
}

static struct phy the_phy;

struct phy *devm_phy_create(struct device *dev, void *np, const struct phy_ops *ops)
{
	(void)dev, (void)np;
	the_phy = (struct phy){ .ops = ops };
	return &the_phy;
}

struct phy *devm_phy_get(struct device *dev, const char *name)
{
	(void)dev, (void)name;
	return &the_phy;
}

/* no pin may be asked for: the laser's belongs to the board's gpio-hog */
struct gpio_desc *devm_gpiod_get_optional(struct device *dev, const char *id, int flags)
{
	(void)dev, (void)id, (void)flags;
	return NULL;
}

void gpiod_set_value_cansleep(struct gpio_desc *g, int v) { (void)g, (void)v; CHECK(!"a pin was set"); }

struct pinctrl *devm_pinctrl_get(struct device *dev)
{
	(void)dev;
	CHECK(!"pinctrl was asked for");
	return ERR_PTR(-ENODEV);
}

struct pinctrl_state *pinctrl_lookup_state(struct pinctrl *p, const char *name)
{
	(void)p, (void)name;
	return ERR_PTR(-ENODEV);
}

int pinctrl_select_state(struct pinctrl *p, struct pinctrl_state *s)
{
	(void)p, (void)s;
	return -ENODEV;
}

/* --- devices ---------------------------------------------------------------- */
static struct { void (*fn)(void *); void *data; } acts[2][8];
static int nacts[2];
static void *mem[8];
static int nmem;

void *devm_alloc(size_t n) { return mem[nmem++] = calloc(1, n); }

static struct platform_device phy_dev, mon_dev;

int devm_add_action_or_reset(struct device *dev, void (*fn)(void *), void *data)
{
	int d = dev == &mon_dev.dev;

	acts[d][nacts[d]].fn = fn;
	acts[d][nacts[d]++].data = data;
	return 0;
}

/* one file is looked at: the PHY's. It has to go before the data it reads. */
static void *phy_file_data;

struct dentry *debugfs_create_file(const char *name, int mode, struct dentry *dir, void *data,
				   const struct file_operations *fops)
{
	(void)mode, (void)dir, (void)fops;
	if (strcmp(name, "en7523-xpon-phy"))
		return NULL;
	CHECK(!phy_file_data);		/* the one before is gone */
	phy_file_data = data;
	return data;
}

void debugfs_remove(struct dentry *file)
{
	CHECK(file && (void *)file == phy_file_data);
	phy_file_data = NULL;
}

static void unbind(int d)
{
	while (nacts[d]) {
		nacts[d]--;
		acts[d][nacts[d]].fn(acts[d][nacts[d]].data);
	}
}

struct resource *platform_get_resource(struct platform_device *p, int type, int n)
{
	(void)type;
	return n < p->nres ? &p->res[n] : NULL;
}

struct resource *platform_get_resource_byname(struct platform_device *p, int type, const char *name)
{
	int i;

	(void)type;
	for (i = 0; i < p->nres; i++)
		if (!strcmp(p->res[i].name, name))
			return &p->res[i];
	return NULL;
}

bool of_property_present(const struct device_node *np, const char *name)
{
	const char *const *p;

	for (p = np->props; *p; p++)
		if (!strcmp(*p, name))
			return true;
	return false;
}

static const void *match(const struct of_device_id *id, const char *compatible)
{
	while (id->compatible && strcmp(id->compatible, compatible))
		id++;
	return id->data;
}

/* the nodes of the two routers (mt41p: that repository's fibre patch) */
static struct resource mt41p_phy_res[] = {
	{ "pcs", PHY, 0x5000 }, { "scu", SCU, 0x1000 }, { "chip-scu", CHIP_SCU, 0x400 },
};
static struct resource mon_res[] = {
	{ "mac", GMAC, 0x1000 }, { "scu", SCU, 0x1000 }, { "gpio", GPIO, 0x80 }, { "pinmux", PINMUX, 4 },
};
static struct resource nokia_phy_res[] = { { "pcs", PHY, 0x600 }, { "scu", SCU, 0x1000 } };
static const char *const mt41p_phy_props[] = { "airoha,rx-sd-inverted", NULL };
static const char *const nokia_phy_props[] = { NULL };
static const char *const mon_props[] = { "optical-frontends", NULL };

static void pin(int n, bool out, bool high)
{
	*cell(GPIO + 0x20) = out ? BIT(2 * (n - 16)) : 0;
	*cell(GPIO + 0x14) = BIT(n);
	*cell(GPIO + 0x04) = high ? BIT(n) : 0;
}

static void boot(const char *name, bool airoha, int start)
{
	static struct device_node phy_np, mon_np;
	static struct device_driver drv;

	cur = name;
	unbind(1);
	unbind(0);
	while (nmem)
		free(mem[--nmem]);
	nreg = nev = fifo_at = fifo_n = 0;
	dying = waking = 0;
	state = start;
	en7523 = airoha;
	fe_tx = fe_light = pulse = false;
	fe_sure = true;
	jiffies = 1000;
	mac = true;
	test_dark_pulse_ms = 0;
	rx_sd_inv = -1;
	last_log[0] = 0;
	phy_np.props = airoha ? mt41p_phy_props : nokia_phy_props;
	mon_np.props = mon_props;
	phy_dev = (struct platform_device){
		.dev = { .of_node = &phy_np, .driver = &drv,
			 .match_data = airoha ? match(en7523_xpon_phy_of_match, "airoha,en7523-xpon-phy") :
						match(en7528_xpon_phy_of_match, "airoha,en7528-xpon-phy") },
		.res = airoha ? mt41p_phy_res : nokia_phy_res,
		.nres = airoha ? ARRAY_SIZE(mt41p_phy_res) : ARRAY_SIZE(nokia_phy_res),
	};
	mon_dev = (struct platform_device){
		.dev = { .of_node = &mon_np, .driver = &drv,
			 .match_data = match(rxmon_of_match, airoha ? "gxgroup,mt41p-gpon-rxmon" :
								      "nokia,g2425g-gpon-rxmon") },
		.res = mon_res, .nres = airoha ? 4 : 3,
	};
	pin(airoha ? 16 : 21, true, true);
	if (airoha)
		*cell(PINMUX) = *cell(GPIO + 0x68) = 0;
}

static void poll(int n)
{
	struct rxmon *rx = platform_get_drvdata(&mon_dev);

	while (n--) {
		jiffies += 60;		/* over half a second: every other one is a slow one */
		if (rx->poll.work.pending) {
			rx->poll.work.pending = 0;
			rx->poll.fn(&rx->poll.work);
		}
	}
}

static const char *status(const char *key)
{
	static char buf[8192], val[100];
	char *p;

	status_show(&mon_dev.dev, NULL, buf);
	for (p = buf; p; p = strchr(p, '\n')) {
		p += *p == '\n';
		if (!strncmp(p, key, strlen(key)) && p[strlen(key)] == '=')
			return sscanf(p + strlen(key) + 1, "%99[^\n]", val) == 1 ? val : "";
	}
	return "(none)";
}

/* --- what must never happen, whatever ran ------------------------------------ */
/* the transmitter's PHY registers; 0x408 and 0x424 are checked by value */
static const u16 tx_regs[] = { 0x400, 0x404, 0x42c, 0x430, 0x4a0, 0x4a4, 0x510, 0x520, 0x4110, 0x4150, 0x4244, 0x433c };

static void no_transmit(void)
{
	static const u32 scu_ok[] = { SCU + 0x70, SCU + 0x830, SCU + 0x834, SCU + 0x860, SCU + 0x92c };
	unsigned int i, k;

	for (i = 0; i < (unsigned int)nev; i++) {
		u32 a = ev[i].a, v = ev[i].v;

		if (ev[i].kind != 'W')
			continue;
		for (k = 0; k < ARRAY_SIZE(tx_regs); k++)
			CHECK(a != PHY + tx_regs[k]);
		if (a == PHY + 0x408)
			CHECK(!(v & GENMASK(18, 0)));
		if (a == PHY + 0x138)
			CHECK(!(v & XPON_SETTING_BURST_EN_INV));
		if (a >= GMAC && a < GMAC + 0x1000) {
			CHECK(a != GMAC + 0x0bc || v == 1 || v == 2);	/* never beyond O2 */
			CHECK(a != GMAC + 0x160 || (v & 0x01000101) == 0x01000101);
			CHECK(a != GMAC + 0x0b0 || !v);			/* no identity */
			CHECK(a != GMAC + 0x0b4 || !v);
			CHECK(a != GMAC + 0x048 && a != GMAC + 0x04c && a != GMAC + 0x050);
		} else if (a < PHY || a >= PHY + 0x5000) {
			/*
			 * No pin's level or direction, no pin group, no PWM. The one
			 * register of the pins is 0x860, see put().
			 */
			for (k = 0; k < ARRAY_SIZE(scu_ok) && scu_ok[k] != a; k++)
				;
			CHECK(k < ARRAY_SIZE(scu_ok));
		}
	}
}

static int writes(u32 from, u32 to)
{
	int i, n = 0;

	for (i = 0; i < nev; i++)
		n += ev[i].kind == 'W' && ev[i].a >= from && ev[i].a < to;
	return n;
}

/* --- the comparison with stock ------------------------------------------------ */
static struct { char kind; u32 a, v[3]; } want[300];
static int nwant;

static void read_stock(const char *dir)
{
	char path[300], line[200];
	FILE *f;

	snprintf(path, sizeof(path), "%s/expected/en7523-phy.trace", dir);
	f = fopen(path, "r");
	if (!f) {
		perror(path);
		exit(1);
	}
	while (fgets(line, sizeof(line), f)) {
		if (*line == 'O') {
			char *p = line + 1, *e;
			u32 v;

			while (v = strtoul(p, &e, 16), e != p) {
				stock_off[nstock++] = v;
				p = e;
			}
		} else if (*line == 'W') {
			want[nwant].kind = 'W';
			if (sscanf(line + 1, "%x %x %x %x", &want[nwant].a, &want[nwant].v[0],
				   &want[nwant].v[1], &want[nwant].v[2]) != 4)
				exit(1);
			nwant++;
		} else if (*line == 'D') {
			want[nwant].kind = 'D';
			want[nwant++].a = strtoul(line + 1, NULL, 10);
		}
	}
	fclose(f);
}

static bool skipped(u32 a, u32 v)
{
	return a == PINMUX ||		/* the pin group with the laser's pin */
	       a == PHY + 0x404 ||	/* the burst delimiter */
	       /* "ready" is taken back before or after the reset */
	       (a == PHY + 0x104 && !(v & 1));
}

/* stock's interrupts stay off */
static u32 as_ours(u32 a, u32 v)
{
	return a == PHY + 0x5f0 ? v & ~0x63u : v;
}

static void compare(void)
{
	unsigned int have, need;
	int i = 0, k = 0;

	for (;;) {
		for (have = 0; i < nev && (ev[i].kind == 'D' || skipped(ev[i].a, ev[i].v)); i++)
			have += ev[i].kind == 'D' ? ev[i].v : 0;
		for (need = 0; k < nwant && (want[k].kind == 'D' || skipped(want[k].a, want[k].v[state])); k++)
			need += want[k].kind == 'D' ? want[k].a : 0;
		CHECK(have >= need);		/* never shorter than stock */
		if (i == nev || k == nwant)
			break;
		if (ev[i].a != want[k].a || ev[i].v != as_ours(want[k].a, want[k].v[state])) {
			printf("  start %d, write %d: %08x = %08x, stock %08x = %08x\n", state, k,
			       ev[i].a, ev[i].v, want[k].a, want[k].v[state]);
			CHECK(!"same as stock");
			return;
		}
		i++;
		k++;
	}
	CHECK(i == nev && k == nwant);
}

/* the PHY's file in debugfs, its last line */
static const char *phy_file(void)
{
	struct seq_file s = { phy_file_data };

	if (!phy_file_data)
		return "(none)";
	last_log[0] = 0;
	CHECK(!en7523_regs_show(&s, NULL));
	return last_log;
}

static void phy_only(int start)
{
	int from;

	boot("phy = stock", true, start);
	/* a router starts with the block in reset or not; the driver reaches both */
	CHECK(!airoha_xpon_phy_probe(&phy_dev));
	CHECK(!nev);						/* the probe writes nothing */
	CHECK(!phy_init(&the_phy));
	CHECK(!phy_set_mode_ext(&the_phy, PHY_MODE_ETHERNET, AIROHA_XPON_PHY_SUBMODE_GPON));
	CHECK(!phy_power_on(&the_phy));
	compare();
	no_transmit();
	from = nev;
	CHECK(!phy_power_off(&the_phy));
	CHECK(*cell(SCU + 0x70) == start_value(SCU + 0x70));	/* WAN mode as it was */
	CHECK(!(*cell(PHY + 0x104) & 1) && nev > from);
	CHECK(!strcmp(phy_file(), "off\n"));
	CHECK(!phy_exit(&the_phy));
	CHECK(*cell(PHY_RST) & 1);				/* and held in reset */
	/* nobody gets at it any more; bus() watches */
	from = nev;
	CHECK(!airoha_xpon_phy_read(phy_get_drvdata(&the_phy), 0x130));
	airoha_xpon_phy_write(phy_get_drvdata(&the_phy), 0x234, 1);
	airoha_xpon_phy_rmw(phy_get_drvdata(&the_phy), 0x424, 8, 8);
	airoha_xpon_phy_pulse_rx(phy_get_drvdata(&the_phy));
	CHECK(nev == from && !strcmp(phy_file(), "off\n"));
}

/* --- the monitor -------------------------------------------------------------- */
static int start_monitor(void)
{
	CHECK(!airoha_xpon_phy_probe(&phy_dev));
	return rxmon_probe(&mon_dev);
}

static void monitor(void)
{
	/* one thing is wrong, all bits beside it are set */
	static const struct { const char *name; u32 a, v; bool fe_tx; } bad[] = {
		{ "the pin is an input", GPIO + 0x20, ~3U },
		{ "the pin's direction is 2", GPIO + 0x20, ~1U },
		{ "the pin's direction is 3", GPIO + 0x20, ~0U },
		{ "the pin's output is off", GPIO + 0x14, ~BIT(16) },
		{ "the pin is low", GPIO + 0x04, ~BIT(16) },
		{ "the pin group is on", PINMUX, BIT(0) },
		{ "the PWM has the pin", GPIO + 0x68, BIT(0) },
		{ "the optics transmit", 0, 0, true },
	};
	static const struct { u32 a, v; const char *why; } sign[] = {
		{ PHY + 0x434, 1, "an upstream burst/frame counter moved" },
		{ PHY + 0x438, 1, "an upstream burst/frame counter moved" },
		{ GMAC + 0x30c, 1, "an upstream burst/frame counter moved" },
		{ GMAC + 0x310, 1, "an upstream burst/frame counter moved" },
		{ GMAC + 0x008, BIT(1), "MAC raised an upstream-sent status bit" },
		{ GMAC + 0x008, BIT(3), "MAC raised an upstream-sent status bit" },
		{ GMAC + 0x008, BIT(5), "MAC raised an upstream-sent status bit" },
		{ GMAC + 0x0bc, 3, "MAC activation state left O1/O2" },
		{ GMAC + 0x160, 0x00000101, "an MBI or MPI TX stop bit was cleared" },
		{ GMAC + 0x160, 0x01000001, "an MBI or MPI TX stop bit was cleared" },
		{ GMAC + 0x160, 0x01000100, "an MBI or MPI TX stop bit was cleared" },
	};
	unsigned int i;
	int n;

	boot("monitor, PHY only", true, 0);
	mac = false;
	*cell(MAC_RST) = BIT(31);
	*cell(PHY + 0x434) = 7;			/* not from now: that is no burst */
	*cell(PHY + 0x438) = 9;
	CHECK(!start_monitor());
	CHECK(*cell(PHY + 0x424) & BIT(3));	/* the PHY counts what is sent */
	poll(4);
	CHECK(!writes(GMAC, GMAC + 0x1000) && !writes(MAC_RST, MAC_RST + 4));
	CHECK(!strcmp(status("tx_disable_gpio"), "asserted") && !strcmp(status("mac_state"), "off"));
	CHECK(!strcmp(status("halted"), "0") && !strcmp(status("us_phy_bursts"), "0"));
	no_transmit();

	/* a burst is noticed without the MAC, too */
	for (i = 0; i < 2; i++) {
		boot("monitor, PHY only, a burst", true, 0);
		mac = false;
		*cell(MAC_RST) = BIT(31);
		CHECK(!start_monitor());
		poll(2);
		++*cell(PHY + 0x434 + 4 * i);
		poll(1);
		CHECK(!strcmp(status("halt_reason"), sign[i].why));
		CHECK(!strcmp(status(i ? "us_phy_bursts" : "us_phy_frames"), "1"));
		CHECK(!(*cell(PHY + 0x104) & 1) && !writes(GMAC, GMAC + 0x1000));
	}

	/* what other pins do is not our business */
	boot("other pins", true, 0);
	*cell(GPIO + 0x20) = ~2U;
	*cell(GPIO + 0x14) = *cell(GPIO + 0x04) = ~0U;
	*cell(GPIO + 0x68) = *cell(PINMUX) = ~1U;
	CHECK(!start_monitor());
	poll(2);
	CHECK(!strcmp(status("halted"), "0"));

	boot("monitor with MAC", true, 0);
	*cell(MAC_RST) = BIT(31);		/* as after power-on */
	*cell(GMAC + 0x160) = 0;
	CHECK(!start_monitor());
	poll(4);
	CHECK(!strcmp(status("mac_state"), "O2") && !strcmp(status("halted"), "0"));
	CHECK(!strcmp(status("us_mac_bursts"), "0") && !strcmp(status("us_phy_bursts"), "0"));
	CHECK(*cell(GMAC + 0x160) == 0x01000101);
	no_transmit();
	unbind(1);
	CHECK(*cell(GMAC + 0x0bc) == 1 && *cell(GMAC + 0x160) == 0x01010101);
	CHECK(*cell(PHY_RST) & 1);
	no_transmit();

	for (i = 0; i < ARRAY_SIZE(bad); i++) {
		/* before the start: nothing at all is written */
		boot(bad[i].name, true, 0);
		if (bad[i].a)
			*cell(bad[i].a) = bad[i].v;
		fe_tx = bad[i].fe_tx;
		CHECK(start_monitor() == -EPERM && !nev);

		/* while it runs: MAC back to O1, PHY off, and it stays so */
		boot(bad[i].name, true, 0);
		CHECK(!start_monitor());
		poll(2);
		if (bad[i].a)
			*cell(bad[i].a) = bad[i].v;
		fe_tx = bad[i].fe_tx;
		poll(2);
		CHECK(!strcmp(status("halted"), "1") && !strcmp(status("mac_state"), "off"));
		CHECK(strstr(status("halt_reason"), bad[i].fe_tx ? "optics report TX" :
			     bad[i].a == PINMUX ? "GPIO16 TX_DISABLE is not an output driven high (pin group" :
					    "GPIO16 TX_DISABLE is not an output driven high"));
		CHECK(*cell(GMAC + 0x0bc) == 1 && !(*cell(PHY + 0x104) & 1));
		n = nev;
		pin(16, true, true);
		*cell(PINMUX) = *cell(GPIO + 0x68) = 0;
		fe_tx = false;
		poll(4);
		CHECK(nev == n);
		no_transmit();
	}

	/* a sign of sending, or of something else at the MAC */
	for (i = 0; i < ARRAY_SIZE(sign); i++) {
		boot(sign[i].why, true, 0);
		CHECK(!start_monitor());
		poll(1);
		*cell(sign[i].a) = sign[i].v;
		poll(2);
		CHECK(!strcmp(status("halt_reason"), sign[i].why));
		CHECK(*cell(GMAC + 0x0bc) == 1 && *cell(GMAC + 0x160) == 0x01010101);
	}

	/* WAN mode: 8 bits here, 3 on the EN7528; something else changes it back */
	boot("WAN mode", true, 0);
	CHECK(!start_monitor());
	n = writes(GMAC, GMAC + 0x1000);
	*cell(SCU + 0x70) = 0x08;
	CHECK(rxmon_mac_start(platform_get_drvdata(&mon_dev)) == -EIO);
	CHECK(writes(GMAC, GMAC + 0x1000) == n);
	*cell(SCU + 0x70) = 0;

	boot("activation state", true, 0);
	CHECK(!start_monitor());
	nev = 0;
	CHECK(rxmon_set_activation(platform_get_drvdata(&mon_dev), ONU_O3) == -EPERM && !nev);
	CHECK(!rxmon_set_activation(platform_get_drvdata(&mon_dev), ONU_O2) && nev == 1);
}

/* the PHY's state (0x130 bits 20:18) and its LOS (0x5e0 bit 0); the bits beside
 * them are noise */
static void phy_says(u32 phy_state, bool los, u32 noise)
{
	*cell(PHY + 0x130) = phy_state << 18 | (noise & ~GENMASK(20, 18));
	*cell(PHY + 0x5e0) = los | (noise & ~BIT(0));
}

static void receiving(void)
{
	struct airoha_xpon_phy *priv;
	int noise, los, light, n;
	bool again;
	u32 s;

	boot("state and signal", true, 0);
	CHECK(!start_monitor());
	for (noise = 0; noise >= -1; noise--)
		for (los = 0; los < 2; los++)
			for (s = 0; s < 8; s++) {
				phy_says(s, los, noise);
				poll(1);
				CHECK(!strcmp(status("phy_ready"), s == 6 ? "1" : "0"));
				CHECK(!strcmp(status("phy_los"), los ? "1" : "0"));
				CHECK(!strcmp(status("sync"), s == 6 && !los ? "1" : "0"));
			}

	/* made-up messages: the ONU's number is the top byte, then the type */
	boot("messages", true, 0);
	CHECK(!start_monitor());
	phy_says(6, false, 0);
	poll(1);
	memcpy(fifo, (const u32[]){ 0x2a0b1122, 0x33445566, 0x778899aa,
				    0xff012003, 0x04aaab59, 0x83201234 }, sizeof(u32) * 6);
	fifo_n = 6;
	poll(1);
	CHECK(fifo_at == 6);
	CHECK(!strcmp(status("ploam_total"), "2") && !strcmp(status("ploam_broadcast"), "1"));
	CHECK(!strcmp(status("ploam_other_onu"), "1") && !strcmp(status("ploam_no_message"), "1"));
	CHECK(!strcmp(status("ploam_upstream_overhead"), "1") && !strcmp(status("uo_guard_bits"), "32"));
	CHECK(!strcmp(status("uo_delimiter"), "0xab5983") && !strcmp(status("uo_pre_assigned_delay"), "4660"));
	/* a real ONU would answer now */
	poll(2);
	CHECK(!strcmp(status("onu_state"), "O3") && !strcmp(status("mac_state"), "O2"));
	no_transmit();

	/* another try for a PHY that is not ready: the EN7528 by itself, in state 2 */
	boot("retry, EN7528", false, 0);
	CHECK(!start_monitor());
	priv = phy_get_drvdata(&the_phy);
	for (los = 0; los < 2; los++)
		for (s = 0; s < 8; s++) {
			phy_says(s, los, 0);
			*cell(PHY + 0x108) = 0x1234;
			nev = 0;
			priv->ready_work.fn(&priv->ready_work.work);
			again = !los && s == 2;
			n = writes(PHY + 0x108, PHY + 0x10c);
			CHECK(n == (again ? 2 : 0) && writes(0, ~0U) == n);
			CHECK(*cell(PHY + 0x108) == 0x1234);
			CHECK(!again || ev[0].v == (0x1234 | BIT(31) | BIT(27)));
		}

	/*
	 * The EN7523 only on the monitor's word, every 5 seconds and only with light:
	 * 1 = dark, 2 = the optics chip cannot tell, 3 = light
	 */
	boot("retry", true, 0);
	CHECK(!start_monitor());
	priv = phy_get_drvdata(&the_phy);
	for (light = 1; light < 4; light++)
		for (los = 0; los < 2; los++)
			for (s = 0; s < 8; s++) {
				fe_light = false;
				poll(2);
				fe_light = light > 1;
				fe_sure = light != 2;
				phy_says(s, los, 0);
				*cell(PHY + 0x108) = 0x1234;
				nev = 0;
				priv->ready_work.fn(&priv->ready_work.work);
				CHECK(!nev);
				poll(8);			/* it may lock by itself first */
				CHECK(!writes(PHY + 0x108, PHY + 0x10c));
				poll(12);			/* 12 seconds in all */
				again = light == 3 && !los && s != 6;
				CHECK(writes(PHY + 0x108, PHY + 0x10c) == (again ? 4 : 0));
				CHECK(*cell(PHY + 0x108) == 0x1234);
				/* else the counters for what is sent are read, and that is all */
				n = writes(PHY + 0x424, PHY + 0x428);
				CHECK(n == 20 && (light == 3 || writes(0, ~0U) == n));
			}
	no_transmit();
}

/* All that may touch a register of the PHY or the MAC, each on the second core */
static struct airoha_xpon_phy *priv2(void) { return phy_get_drvdata(&the_phy); }
static void link_state(void) { bool a, b; airoha_xpon_phy_get_link_state(&the_phy, &a, &b); }
static void tx_counters(void) { u32 a, b; airoha_xpon_phy_get_gpon_tx_counters(&the_phy, &a, &b); }
static void rx_counters(void)
{
	struct airoha_xpon_phy_gpon_rx_counters c;

	airoha_xpon_phy_get_gpon_rx_counters(&the_phy, &c);
}
static void fec_status(void) { bool a, b; airoha_xpon_phy_get_gpon_fec_status(&the_phy, &a, &b); }
static void one_read(void) { airoha_xpon_phy_read(priv2(), 0x130); }
static void one_write(void) { airoha_xpon_phy_write(priv2(), 0x234, 1); }
static void one_rmw(void) { airoha_xpon_phy_rmw(priv2(), 0x424, 8, 8); }
static void own_work(void) { priv2()->ready_work.fn(&priv2()->ready_work.work); }
static void its_file(void) { phy_file(); }
static void mon_status(void) { status("sync"); }
static void mon_regs(void) { rxmon_regs_show(&(struct seq_file){ platform_get_drvdata(&mon_dev) }, NULL); }

/*
 * The test's switch: the reset comes in the dark, as often as it says, from the same
 * place as always, and never with light. 1 = dark, 2 and 3 = the optics chip cannot tell, 4 = light
 */
static void dark_pulses(void)
{
	static const unsigned int every[] = { 1000, 5000 };
	int with_mac, light, los, i, k, n, want;
	u32 s;

	for (i = 0; i < 2; i++)
		for (with_mac = 0; with_mac < 2; with_mac++) {
			boot("pulses in the dark", true, 0);
			test_dark_pulse_ms = every[i];
			mac = with_mac;
			CHECK(!start_monitor());
			CHECK(!strcmp(status("test_dark_pulses"), "0"));
			want = 0;
			for (light = 1; light < 5; light++)
				for (los = 0; los < 2; los++)
					for (s = 0; s < 8; s++) {
						fe_light = true;
						fe_sure = true;
						poll(2);
						fe_light = light > 2;
						fe_sure = light == 1 || light == 4;
						phy_says(s, los, 0);
						*cell(PHY + 0x108) = 0x1234;
						nev = 0;
						poll(20);		/* 12 seconds */
						/* a poll is every 0.6 s, so 1 s is two of them */
						n = light != 1 || los || s == 6 ? 0 : every[i] == 1000 ? 10 : 2;
						CHECK(writes(PHY + 0x108, PHY + 0x10c) == 2 * n);
						CHECK(*cell(PHY + 0x108) == 0x1234);
						want += n;
						CHECK(atoi(status("test_dark_pulses")) == want);
						/* what is sent was counted right before each */
						for (k = 0; k < nev; k++)
							CHECK(ev[k].kind != 'W' || ev[k].a != PHY + 0x108 ||
							      ev[k].v == 0x1234 || (k && ev[k - 1].a == PHY + 0x424));
					}
			CHECK(!strcmp(status("halted"), "0"));
			no_transmit();
		}

	/* it stops with the monitor, and that stops as always */
	for (i = 0; i < 2; i++) {
		boot(i ? "pulses in the dark, a burst" : "pulses in the dark, the pin goes low", true, 0);
		test_dark_pulse_ms = 1000;
		CHECK(!start_monitor());
		phy_says(2, false, 0);
		poll(10);
		CHECK(atoi(status("test_dark_pulses")) > 2);
		if (i)
			++*cell(PHY + 0x438);
		else
			pin(16, true, false);
		nev = 0;
		poll(10);
		CHECK(!strcmp(status("halted"), "1") && !writes(PHY + 0x108, PHY + 0x10c));
	}

	/* a register that does not answer: no reset, and none is counted */
	boot("pulses in the dark, 0x108 is dead", true, 0);
	test_dark_pulse_ms = 1000;
	CHECK(!start_monitor());
	phy_says(2, false, 0);
	dying = PHY + 0x108;
	reads_left = 0;
	nev = 0;
	poll(10);
	CHECK(!writes(PHY + 0x108, PHY + 0x10c) && !strcmp(status("test_dark_pulses"), "0"));

	/* too fast, or not for this chip: it does not start */
	for (i = 0; i < 2; i++) {
		boot("pulses in the dark, refused", i, 0);
		test_dark_pulse_ms = i ? 999 : 5000;
		CHECK(start_monitor() == -EINVAL && !nev && strstr(last_log, "refusing"));
	}

	/* and off, as it is without the parameter: not a word of it */
	boot("no pulses in the dark", true, 0);
	CHECK(!start_monitor());
	CHECK(!strcmp(status("test_dark_pulses"), "(none)"));
}

/*
 * The likely cause of the MT41P's freeze on 2026-12-28: one core reads while the
 * other one has the PHY in reset. bus() complains about it.
 */
static void two_cores(void)
{
	/* the last three are the EN7523's; it alone keeps the MAC out of the pulse, too */
	static void (*const looks[])(void) = {
		link_state, tx_counters, rx_counters, fec_status, one_read, one_write, one_rmw, own_work,
		its_file, mon_status, mon_regs,
	};
	/* the third time with the test's switch, and no light */
	static const char *const names[] = { "a pulse and the other core, EN7528", "a pulse and the other core",
					     "a pulse in the dark and the other core" };
	int chip, i;

	for (chip = 0; chip < 3; chip++)
		for (i = 0; i < (chip ? 11 : 8); i++) {
			boot(names[chip], chip, 0);
			test_dark_pulse_ms = chip == 2 ? 5000 : 0;
			CHECK(!start_monitor());
			phy_says(2, false, 0);
			fe_light = chip != 2;
			second_ran = second_waited = 0;
			second = looks[i];
			if (chip)
				poll(12);
			else
				own_work();
			second = NULL;
			/* it wanted to look, had to wait, and got its turn */
			CHECK(second_ran == 1 && second_waited && !second_runs);
			CHECK(!strcmp(status("halted"), "0"));
		}
}

/* what it says when it runs, and that it goes through the lock */
static void file(void)
{
	boot("the PHY's file", true, 0);
	CHECK(!airoha_xpon_phy_probe(&phy_dev) && !strcmp(phy_file(), "off\n"));
	CHECK(!phy_init(&the_phy) && !strcmp(phy_file(), "off\n"));
	CHECK(!phy_power_on(&the_phy));
	*cell(PHY + 0x4244) = 0x12345678;
	CHECK(!strcmp(phy_file(), "0x1faf4244=0x12345678\n"));
	unbind(0);
	CHECK(!strcmp(phy_file(), "(none)"));
}

/*
 * With the EN7523's bus timeout on, a read that nothing answers gives 0xdeadbeef. Each
 * register of the PHY and the MAC does so in turn, from its first, second, ... read
 * on: put() looks that it is not written back.
 */
static void nothing_answers(void)
{
	static u32 all[ARRAY_SIZE(reg)];
	int i, k, n = 0;

	for (i = -1; i < n; i++)
		for (k = 0; k < 6; k++) {
			boot("nothing answers", true, 0);
			dying = i < 0 ? 0 : all[i];
			reads_left = k;
			if (!start_monitor()) {
				phy_says(2, false, 0);
				fe_light = true;
				poll(30);
			}
			if (i < 0)		/* the first time: which are there? */
				for (n = k = 0; k < nreg; k++)
					if ((reg[k].a >= PHY && reg[k].a < PHY + 0x5000) ||
					    (reg[k].a >= GMAC && reg[k].a < GMAC + 0x1000))
						all[n++] = reg[k].a;
			unbind(1);
			unbind(0);
			no_transmit();
		}
	CHECK(n > 40);
}

/* rx_sd_inv=0 turns the wire "there is light" round and nothing else */
static void signal_wire(void)
{
	static struct { u32 a, v; } before[ARRAY_SIZE(reg)];
	int i, n, seen = 0;

	boot("signal wire, as the board says", true, 0);
	CHECK(!start_monitor());
	memcpy(before, reg, sizeof(before));
	n = nreg;
	boot("signal wire, turned round", true, 0);
	rx_sd_inv = 0;
	CHECK(!start_monitor());
	CHECK(nreg == n);
	for (i = 0; i < n; i++) {
		u32 want = before[i].a == PHY + 0x138 ? BIT(6) : before[i].a == PHY + 0x4100 ? BIT(29) : 0;

		CHECK(reg[i].a == before[i].a && (reg[i].v ^ before[i].v) == want);
		seen += !!want;
	}
	CHECK(seen == 2);
	no_transmit();
}

static void refusals(void)
{
	static const u32 scu[] = { SCU + 0x860, SCU + 0x92c }, dead[] = { 0xdeadbeef, ~0U };
	int i;

	/* what a dead register gives is never written back */
	for (i = 1; i < 4; i++) {
		boot("a dead SCU register", true, 0);
		*cell(scu[i / 2]) = dead[i % 2];
		CHECK(!airoha_xpon_phy_probe(&phy_dev) && !phy_init(&the_phy));
		nev = 0;
		CHECK(phy_power_on(&the_phy) == -EIO && !nev);
		unbind(0);
		CHECK(start_monitor() == -EIO && !writes(GMAC, GMAC + 0x1000));
	}
	boot("an SCU register that dies on the way", true, 0);
	dying = scu[1];
	reads_left = 1;
	CHECK(start_monitor() == -EIO && !writes(scu[1], scu[1] + 4));

	/* 0x860 is not there on the MT41P: left alone, from the start, later or only at first */
	for (i = 0; i < 3; i++) {
		boot("0x860 is not there", true, 0);
		if (i == 1)
			dying = scu[0], reads_left = 1;
		else if (i == 2)
			waking = scu[0];
		else
			*cell(scu[0]) = 0xdeadbeef;
		CHECK(!start_monitor() && !writes(scu[0], scu[0] + 4) && writes(scu[1], scu[1] + 4) == 1);
		no_transmit();
	}

	boot("40 MHz crystal", true, 0);
	*cell(CHIP_SCU + 0x254) = 0;
	CHECK(airoha_xpon_phy_probe(&phy_dev) == -EOPNOTSUPP && !nev);

	boot("no chip-scu entry", true, 0);
	phy_dev.nres = 2;
	CHECK(airoha_xpon_phy_probe(&phy_dev) == -EINVAL && !nev);

	boot("EPON", true, 0);
	CHECK(!airoha_xpon_phy_probe(&phy_dev) && !phy_init(&the_phy));
	CHECK(!phy_set_mode_ext(&the_phy, PHY_MODE_ETHERNET, AIROHA_XPON_PHY_SUBMODE_EPON));
	nev = 0;
	CHECK(phy_power_on(&the_phy) == -EOPNOTSUPP && !nev);

	/* the transmitter's entry points of the core */
	boot("transmit calls", true, 0);
	CHECK(!airoha_xpon_phy_probe(&phy_dev) && !phy_init(&the_phy));
	CHECK(!phy_power_on(&the_phy));
	nev = 0;
	CHECK(airoha_xpon_phy_set_tx_enable(&the_phy, true) == -EPERM);
	CHECK(airoha_xpon_phy_set_tx_calibration_mode(&the_phy, true) == -EPERM);
	CHECK(airoha_xpon_phy_set_gpon_overhead(&the_phy, 1, 2, 3, 4, (const u8 *)"abc") == -EPERM);
	CHECK(airoha_xpon_phy_set_gpon_extended_preamble(&the_phy, 1, 2) == -EPERM);
	CHECK(airoha_xpon_phy_set_gpon_bit_delay(&the_phy, 1) == -EPERM);
	CHECK(airoha_xpon_phy_set_gpon_oper_state(&the_phy, AIROHA_XPON_PHY_GPON_OPER_RANGING) == -EPERM);
	CHECK(airoha_xpon_phy_set_gpon_oper_state(&the_phy, AIROHA_XPON_PHY_GPON_OPER_OPERATION) == -EPERM);
	CHECK(!nev);
	/* the lists: read-only and unknown offsets are not written */
	airoha_xpon_phy_write(phy_get_drvdata(&the_phy), 0x4244, 0x30000000);
	airoha_xpon_phy_write(phy_get_drvdata(&the_phy), 0x404, 0);
	airoha_xpon_phy_write(phy_get_drvdata(&the_phy), 0x433c, 0);
	airoha_xpon_phy_write(phy_get_drvdata(&the_phy), 0x000, 0);
	CHECK(!airoha_xpon_phy_read(phy_get_drvdata(&the_phy), 0x000));
	CHECK(!nev);
}

static void lists(void)
{
	unsigned int i, k;

	cur = "register lists";
	CHECK(nstock == 107);
	for (i = 0; i < ARRAY_SIZE(en7523_phy_regs) + ARRAY_SIZE(en7523_phy_ro_regs); i++) {
		bool rw = i < ARRAY_SIZE(en7523_phy_regs);
		u16 r = rw ? en7523_phy_regs[i] : en7523_phy_ro_regs[i - ARRAY_SIZE(en7523_phy_regs)];

		for (k = 0; k < (unsigned int)nstock && stock_off[k] != r; k++)
			;
		CHECK(k < (unsigned int)nstock);
		for (k = 0; rw && k < ARRAY_SIZE(tx_regs); k++)
			CHECK(r != tx_regs[k]);
	}
}

/* --- the EN7528, as before ------------------------------------------------------ */
/* the Nokia's module, with a stop because GPIO 21 went low */
static void print_en7528(bool with_mac)
{
	int start, i;

	for (start = 0; start < 3; start++) {
		printf("== start %d\n", start);
		boot("EN7528", false, start);
		mac = with_mac;
		i = start_monitor();
		if (!i) {
			poll(4);
			pin(21, true, false);
			poll(2);
		}
		unbind(1);
		unbind(0);
		printf("returned %d\n", i);
		for (i = 0; i < nev; i++)
			if (ev[i].kind == 'W')
				printf("W %08x %08x\n", ev[i].a, ev[i].v);
			else
				printf("D %u\n", ev[i].v);
	}
}

int main(int argc, char **argv)
{
	int start;

	if (argc > 1 && !strncmp(argv[1], "--en7528", 8)) {
		verbose = argc > 2;
		print_en7528(strcmp(argv[1], "--en7528-phy"));
		return failures != 0;
	}
	CHECK(!test_dark_pulse_ms);		/* off by itself */
	read_stock(argc > 1 ? argv[1] : ".");
	lists();
	for (start = 0; start < 3; start++)
		phy_only(start);
	monitor();
	receiving();
	dark_pulses();
	two_cores();
	file();
	nothing_answers();
	signal_wire();
	refusals();
	boot("", true, 0);
	if (failures)
		printf("FAIL en7523: %d of %d checks\n", failures, checks);
	else
		printf("en7523: the PHY set-up is stock's, nothing transmits (%d checks)\n", checks);
	return failures != 0;
}
