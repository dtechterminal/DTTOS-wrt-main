// SPDX-License-Identifier: GPL-2.0-only
/*
 * Host test of the optics drivers, ux3320.c and bosa-rx, against made-up chips
 * with pages behind register 0x7f. What counts most: whatever is in the
 * calibration record, whatever fails on the way, no write reaches a chip that
 * could make its laser shine. No value here is from a real unit.
 *
 *   test-optics                    run
 *   test-optics --writes CHIP ADDR CODE   every write to a MACOM chip that wants
 *                                  the access code CODE
 *   test-optics --image CHIP FILE  the chip's pages after the set-up with the
 *                                  record in FILE, as hex (gpon/tools/optics_emu.py)
 */
#include <stdarg.h>
#include "kstub.h"
#include <linux/optical_frontend.h>
#include "../src/bosa-rx-core.c"
#include "../src/bosa-rx-macom.c"

struct i2c_driver *ux3320_driver_get(void);

/* --- the chip --------------------------------------------------------------- */
static u8 lower[128], bank[256][128];
static bool paged;			/* 0x7f works */
static bool stuck_soft, keep_key, no_answer;
static int fail_at, n_write, n_xfer;	/* the n-th transfer fails */
static int sick_bias;			/* bias reading, 2 uA units */
static struct { u8 bank, reg, val; } log_[8192];
/* a MACOM chip: its address, what it refuses without its code (made up here) */
static u16 chip_at;
static bool lock_banks, lock_soft;
static u8 chip_code[4], code_in[4];
int warned;
static char last_log[512], all_log[16384];
static int passed, failed;

/* what of the chip drives the laser: bank 2 registers by model */
enum model { GN25L98, GN28L95, GN28L96, UX3320, UX3361, M02180, M02181C, OTHER };
static enum model model;

static void ok(bool c, const char *fmt, ...)
{
	va_list ap;

	if (c) {
		passed++;
		return;
	}
	failed++;
	fprintf(stderr, "FAIL: ");
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fprintf(stderr, "\n");
}

static u8 *reg_at(u8 reg)
{
	return reg < 0x80 ? &lower[reg] : &bank[paged ? lower[0x7f] : 0][reg - 0x80];
}

static bool is_macom(void) { return model == M02180 || model == M02181C; }
static bool locked(bool what) { return what && memcmp(code_in, chip_code, sizeof(code_in)); }

static void chip_write(u8 reg, u8 val)
{
	if (n_write < (int)ARRAY_SIZE(log_)) {
		log_[n_write].bank = lower[0x7f];
		log_[n_write].reg = reg;
		log_[n_write].val = val;
	}
	n_write++;
	if (reg == 0x7f && !paged)
		return;
	if (is_macom() && reg >= 0x7b && reg <= 0x7e) {
		code_in[reg - 0x7b] = val;
		return;
	}
	if (is_macom() && (reg == 0x6e ? locked(lock_soft) : reg >= 0x80 && locked(lock_banks)))
		return;
	if (reg == 0x6e) {	/* bits 6 is the switch, the others are states */
		if (!stuck_soft)
			lower[0x6e] = (lower[0x6e] & ~0x40) | (val & 0x40);
		return;
	}
	if (model == GN25L98 && lower[0x7f] == 2 && (reg == 0xc0 || reg == 0xd1))
		return;
	if (model == GN25L98 && lower[0x7f] == 2 && reg == 0x98 && keep_key)
		return;
	*reg_at(reg) = val;
}

static u8 chip_read(u8 reg)
{
	if (reg == 0x64)
		return sick_bias >> 8;
	if (reg == 0x65)
		return sick_bias;
	if (is_macom() && reg >= 0x80 && locked(lock_banks))
		return 0;
	return *reg_at(reg);
}

int i2c_master_send(struct i2c_client *c, const u8 *buf, int len)
{
	int i;

	if (no_answer || ++n_xfer == fail_at)
		return -EIO;
	if (c->addr != chip_at)
		return -ENXIO;
	for (i = 1; i < len; i++)
		chip_write(buf[0] + i - 1, buf[i]);
	return len;
}

int i2c_transfer(struct i2c_adapter *a, struct i2c_msg *m, int n)
{
	int i;

	if (no_answer || ++n_xfer == fail_at)
		return -EIO;
	if (m[0].addr != chip_at)
		return -ENXIO;
	if (n == 1) {
		for (i = 1; i < m[0].len; i++)
			chip_write(m[0].buf[0] + i - 1, m[0].buf[i]);
		return n;
	}
	for (i = 0; i < m[1].len; i++)
		m[1].buf[i] = chip_read(m[0].buf[0] + i);
	return n;
}

/* --- flash, log, frontends --------------------------------------------------- */
static u8 flash[8192];
static bool has_flash, flash_bad;
static struct mtd_info mtd = { sizeof(flash) };

struct mtd_info *get_mtd_device_nm(const char *name)
{
	return has_flash && !strcmp(name, "bosa") ? &mtd : ERR_PTR(-ENODEV);
}

int mtd_read(struct mtd_info *m, long long at, size_t len, size_t *got, u8 *buf)
{
	if (flash_bad)
		return -EIO;
	if (at + len > sizeof(flash))
		abort();
	memcpy(buf, flash + at, len);
	*got = len;
	return 0;
}

void delay_us(unsigned int us) { (void)us; }

void take(int *lock)
{
	if ((*lock)++)
		abort();
}

void release(int *lock)
{
	if (--*lock)
		abort();
}

void klog(const char *fmt, ...)
{
	va_list ap;

	va_start(ap, fmt);
	vsnprintf(last_log, sizeof(last_log), fmt, ap);
	va_end(ap);
	strncat(all_log, last_log, sizeof(all_log) - strlen(all_log) - 1);
}

void *devm_alloc(size_t n) { return calloc(1, n); }

int devm_add_action_or_reset(struct device *dev, void (*fn)(void *), void *data) { return 0; }

struct dentry *debugfs_create_file(const char *name, int mode, struct dentry *dir, void *data,
				   const struct file_operations *fops) { return NULL; }

static const struct optical_frontend_ops *fe_ops;
static void *fe_data;

struct optical_frontend *devm_optical_frontend_register(struct device *dev,
	const struct optical_frontend_desc *desc, const struct optical_frontend_ops *ops, void *data)
{
	fe_ops = ops;
	fe_data = data;
	return (struct optical_frontend *)8;
}

void *optical_frontend_get_drvdata(struct optical_frontend *f) { return fe_data; }
int devm_optical_frontend_hwmon_register(struct optical_frontend *f) { return 0; }

/* --- set-up ----------------------------------------------------------------- */
static struct i2c_adapter adap;
static struct i2c_client client;

static void fresh(enum model m, bool warm)
{
	memset(lower, 0, sizeof(lower));
	memset(bank, 0, sizeof(bank));
	memset(flash, 0xff, sizeof(flash));
	memset(&client, 0, sizeof(client));
	has_flash = true;
	flash_bad = stuck_soft = keep_key = no_answer = false;
	paged = true;
	fail_at = n_xfer = n_write = warned = sick_bias = 0;
	fe_ops = NULL;
	chip = NULL;
	code = NULL;
	chip_at = 0x51;
	lock_banks = lock_soft = false;
	memset(code_in, 0, sizeof(code_in));
	memcpy(chip_code, "\xa1\xb2\xc3\xd4", sizeof(chip_code));
	startup_key = false;
	all_log[0] = 0;
	model = m;
	client.addr = 0x51;
	client.adapter = &adap;
	lower[0x60] = 30;		/* 30 degrees */
	put_unaligned_be16(33000, lower + 0x62);
	put_unaligned_be16(100, lower + 0x68);	/* 10 uW */
	lower[0x6e] = 0x80;		/* the pin */
	switch (m) {
	case GN25L98:
		bank[2][0x51] = 0xc2;
		bank[2][0x40] = 0x02;
		if (warm) {		/* stock has run: everything loaded, laser allowed */
			bank[2][0x51] = 0xb0;
			bank[2][0x18] = 0x6a;
			bank[2][0x28] = 0x55;
			memset(bank[4], 0x66, 128);
			memset(bank[5], 0x77, 128);
		}
		break;
	case GN28L95:
		bank[0xff][0] = 0xa1;
		if (warm) {
			bank[2][0x08] = 0x6a;
			bank[2][0x15] = 0x55;
			memset(bank[4], 0x66, 128);
			memset(bank[5], 0x77, 128);
		}
		break;
	case GN28L96:
		memcpy(bank[0xff], "GN28L96 ", 8);
		break;
	case UX3320:
		memcpy(bank[3] + 0x75, "UX3320S0", 8);
		break;
	case UX3361:
		memcpy(bank[3] + 0x75, "UX3361B0", 8);
		break;
	case M02180:
	case M02181C:
		/* settings, and a laser that the chip's EEPROM has set up */
		memset(bank[2], 0x5a, 128);
		memset(bank[0x80], 0x5a, 128);
		memset(bank[4], 0x66, 128);
		bank[0x82][0x29] = m == M02180 ? 0x93 : 0x12;
		bank[m == M02180 ? 2 : 0x80][0x40] = m == M02180 ? 0x28 : 0xe8;
		bank[m == M02180 ? 2 : 0x80][0x17] = 0x14;
		if (warm)
			lower[0x6e] = 0x04;
		break;
	case OTHER:
		break;
	}
}

static void le16(unsigned int at, u16 v) { flash[at] = v; flash[at + 1] = v >> 8; }

static void seal(const struct bosa_rx_chip *c)
{
	le16(0, BOSA_RECORD_HEAD);
	le16(c->rec_crc_at, g2425g_bosa_crc16(flash, c->rec_crc_over));
}

/* a plausible record with round numbers */
static void record(const struct bosa_rx_chip *c)
{
	memset(flash, 0, c->rec_len);
	le16(29, 4000);			/* 40 V */
	flash[31] = 4;
	flash[35] = 5;
	le16(39, 13747 + 0x1234);
	le16(116, 22000);
	le16(118, 390);
	le16(41, 0x0102); le16(43, 0x0304);
	le16(45, 0x0506); le16(47, 0x0708); le16(49, 0x090a);
	flash[27] = 0xee; flash[28] = 0xdd; flash[53] = 0xcc;	/* the laser's own */
	flash[51] = 0x9a; flash[54] = 0x11; flash[55] = 0x22;
	seal(c);
}

static int probe(void)
{
	int ret = bosa_rx_driver.probe(&client);

	n_xfer = 0;
	return ret;
}

static char *stat(const char *name)
{
	static char page[4096], val[300];
	char key[64], *p;

	memset(page, 0, sizeof(page));
	status_show(&client.dev, NULL, page + 1);
	page[0] = '\n';
	ok(strlen(page) < 3500, "status fits a page");
	snprintf(key, sizeof(key), "\n%s=", name);
	p = strstr(page, key);
	if (!p)
		return "(none)";
	snprintf(val, sizeof(val), "%.*s", (int)strcspn(p + strlen(key), "\n"), p + strlen(key));
	return val;
}

static void is(const char *what, const char *name, const char *want)
{
	const char *got = stat(name);

	ok(!strcmp(got, want), "%s: %s=%s, want %s", what, name, got, want);
}

/*
 * The whole point: no write that could help the laser. Written down here on
 * its own, not taken from the driver's list.
 */
static void no_light(const char *what, bool key_allowed)
{
	u8 key = model == GN28L95 ? 0x88 : 0x98, apc = model == GN28L95 ? 0x95 : 0xa8;
	int i;

	ok(!warned, "%s: the driver's own list stopped a write", what);
	for (i = 0; i < n_write; i++) {
		u8 b = log_[i].bank, r = log_[i].reg, v = log_[i].val;
		bool bad;

		if (r == 0x7f)
			continue;
		if (is_macom())		/* nothing above 0x7f: bank 4 and 0x82 take commands */
			bad = !(r == 0x6e && v == 0x40) &&
			      !(key_allowed && r >= 0x7b && r <= 0x7e && v == chip_code[r - 0x7b]);
		else if (r < 0x80)
			bad = r != 0x6e || v != 0x40;
		else if (b == 4 || b == 5)
			bad = v != 0;
		else if (b == 6)
			bad = r < 0xc0;
		else if (b != 2)
			bad = true;
		else if (r == key)
			bad = v && !(key_allowed && v == 0x6a);
		else if (r == apc)
			bad = v != 0;
		else if (model == GN28L95)	/* laser loop, limits, live DAC words */
			bad = (r >= 0x80 && r < 0xab) || (r > 0xb2 && r < 0xd2);
		else
			bad = (r > 0x9d && r < 0xbb) || (r > 0xbc && r < 0xc7) || (r > 0xc7 && r < 0xd2);
		if (bad)
			ok(false, "%s: write %d: bank %u reg %#x = %#x", what, i, b, r, v);
	}
	passed++;
}

static void test_ux3320(void)
{
	struct i2c_driver *ux = ux3320_driver_get();
	static char page[4096];
	int i;

	/* the UX3320 stays with its own driver */
	fresh(UX3320, false);
	ok(ux->probe(&client) == 0, "ux3320 takes a UX3320");
	ok(fe_ops != NULL, "ux3320 registers");
	for (i = 0; i < n_write; i++)
		ok(log_[i].reg == 0x7f, "ux3320 probe writes the page only");
	fresh(UX3320, false);
	ok(probe() == -ENODEV, "bosa-rx leaves a UX3320 alone");
	for (i = 0; i < n_write; i++)
		ok(log_[i].reg == 0x7f, "and writes the page only");
	fresh(UX3320, false);
	memset(bank[3] + 0x75, 0xff, 8);
	ok(ux->probe(&client) == 0, "ux3320 takes a blank UX3320");
	fresh(UX3320, false);
	memset(bank[3] + 0x75, 0xff, 8);
	ok(probe() == -ENODEV, "bosa-rx leaves a blank one alone");
	for (i = GN25L98; i <= OTHER; i++) {
		if (i == UX3320)
			continue;
		fresh(i, false);
		ok(ux->probe(&client) == -ENODEV, "ux3320 refuses model %d", i);
	}
	(void)page;
}

static void test_gn25(enum model m, const struct bosa_rx_chip *c)
{
	const struct gn_regs { u8 key, apc, los; } r = m == GN28L95 ?
		(struct gn_regs){ 0x88, 0x95, 0xac } : (struct gn_regs){ 0x98, 0xa8, 0xbc };
	struct optical_frontend_state st;
	struct optical_frontend_telemetry t;
	int warm, total, i;
	u8 *b2 = bank[2];

	for (warm = 0; warm < 2; warm++) {
		fresh(m, warm);
		record(c);
		ok(probe() == 0, "%s (warm %d) probes: %s", c->name, warm, all_log);
		no_light(c->name, false);
		is(c->name, "chip", c->name);
		is(c->name, "identified_by", "chip");
		is(c->name, "tested", "0");
		is(c->name, "level", "receive");
		is(c->name, "record", "valid");
		is(c->name, "apd_set", "1");
		is(c->name, "soft_tx_disable", "1");
		is(c->name, "tx_enabled", "0");
		is(c->name, "rx_power_nw", "10000");
		is(c->name, "startup_key", "0");
		ok(b2[r.key - 0x80] == 0 && b2[r.apc - 0x80] == 0, "%s: safe mode, no power target", c->name);
		ok(!memchr_inv(bank[4], 0, 128) && !memchr_inv(bank[5], 0, 128), "%s: laser tables 0", c->name);
		ok(b2[r.los - 0x80] == (m == GN28L95 ? 0x9a : 0x1a), "%s: LOS level", c->name);
		ok(b2[0x52] == 0x22 && b2[0x53] == 0x11 && b2[0x54] == 0x12 && b2[0x55] == 0x34, "%s: temperature", c->name);
		ok(!memcmp(b2 + 0x5e, "\1\2\3\4\5\6\7\10\11\12", 10), "%s: power scales", c->name);
		ok(lower[0x7f] == 0, "%s: page put back", c->name);
		/* 25 degrees: 40 V less 3 V over 22000/390 in 1.261 V / 511 steps */
		ok(get_unaligned_be16(bank[6] + 0x40 + 26) == 261 << 7, "%s: APD at 25 degrees: %u", c->name,
		   get_unaligned_be16(bank[6] + 0x40 + 26) >> 7);
		ok(!strstr(all_log, "4000"), "no record value in the log");
	}

	/* the state the monitor reads; a soft TX disable that went away comes back */
	ok(!fe_ops->get_state(NULL, &st) && !st.tx_enabled && !st.ready && !st.rx_los, "state");
	lower[0x6e] &= ~0x40;
	ok(!fe_ops->get_state(NULL, &st) && !st.tx_enabled && lower[0x6e] & 0x40, "soft TX disable put back");
	stuck_soft = true;
	lower[0x6e] &= ~0x40;
	ok(!fe_ops->get_state(NULL, &st) && st.tx_enabled, "and reported when it does not hold");
	stuck_soft = false;
	sick_bias = 3000;
	ok(!fe_ops->get_state(NULL, &st) && st.tx_enabled, "laser current is reported as on");
	sick_bias = 0;
	ok(fe_ops->tx_enable(NULL, true) == -EPERM && fe_ops->tx_rearm(NULL) == -EPERM, "no TX");
	ok(!fe_ops->get_telemetry(NULL, &t) && t.temperature_mc == 30000 && t.voltage_uv == 3300000, "telemetry");

	/* no record, a broken one, one no APD can have: the APD stays alone */
	for (i = 0; i < 5; i++) {
		static const char *const want[] = { "missing", "bad-checksum", "missing", "implausible", "unreadable" };

		fresh(m, false);
		if (i)
			record(c);
		if (i == 1)
			flash[60] ^= 1;
		if (i == 2)
			has_flash = false;
		if (i == 3) {
			le16(29, 60000);
			seal(c);
		}
		flash_bad = i == 4;
		ok(probe() == 0, "%s without a record (%d)", c->name, i);
		no_light("no record", false);
		is(c->name, "record", want[i]);
		is(c->name, "apd_set", "0");
		ok(!memchr_inv(bank[6], 0, 128), "%s: no APD table (%d)", c->name, i);
	}

	/* the startup key: only when asked, only after the tables read back 0 */
	fresh(m, true);
	record(c);
	startup_key = true;
	ok(probe() == 0, "%s with the key", c->name);
	no_light("key", true);
	is(c->name, "startup_key", "1");
	ok(b2[r.key - 0x80] == 0x6a && !memchr_inv(bank[5], 0, 128), "%s: key set, tables 0", c->name);

	/* laser current although held off: everything back, no driver */
	fresh(m, true);
	record(c);
	startup_key = true;
	sick_bias = 3000;
	ok(probe() == -EPERM && b2[r.key - 0x80] == 0, "%s: current stops it", c->name);
	no_light("current", true);
	fresh(m, true);
	stuck_soft = true;
	ok(probe() != 0, "%s: soft TX disable that does not hold stops it", c->name);
	no_light("stuck", false);

	/* an EEPROM keeps what is written: nothing but the soft TX disable */
	fresh(m, true);
	record(c);
	bank[2][m == GN28L95 ? 0x47 : 0x40] |= 1;
	ok(probe() == 0, "%s with an EEPROM", c->name);
	for (i = 0; i < n_write; i++)
		ok(log_[i].reg == 0x7f || log_[i].reg == 0x6e, "EEPROM: write to %#x", log_[i].reg);

	/* every transfer may fail: an error, never light */
	fresh(m, true);
	record(c);
	startup_key = true;
	bosa_rx_driver.probe(&client);
	total = n_xfer;
	ok(total > 300, "%d transfers", total);
	for (i = 1; i <= total; i++) {
		fresh(m, true);
		record(c);
		startup_key = true;
		fail_at = i;
		ok(bosa_rx_driver.probe(&client) != 0, "%s: transfer %d fails, probe does not", c->name, i);
		no_light("failure", true);
		if (fe_ops)
			ok(false, "a frontend after a failure");
	}

	/* any record at all */
	srand(1);
	for (i = 0; i < 20000; i++) {
		unsigned int k;

		fresh(m, i & 1);
		if (i & 2)
			record(c);
		for (k = 0; k < (i & 2 ? 6u : c->rec_len); k++)
			flash[i & 2 ? rand() % c->rec_len : k] = rand();
		seal(c);
		ok(probe() == 0, "%s: record %d", c->name, i);
		no_light("any record", false);
		ok(!memchr_inv(bank[4], 0, 128) && !memchr_inv(bank[5], 0, 128) &&
		   !b2[r.key - 0x80] && !b2[r.apc - 0x80], "%s: record %d leaves the laser at 0", c->name, i);
		free(client.dev.drvdata);
	}
}

static void test_others(void)
{
	int i;

	/* an ID we do not know, but Nokia's mark in the partition, on any border */
	for (i = 900; i < 1100; i += 1) {
		fresh(GN25L98, false);
		bank[2][0x51] = 0x33;
		record(&bosa_rx_gn25l98);
		memcpy(flash + i, "bosa_gn25l98", 12);
		ok(probe() == 0 && !strcmp(stat("chip"), "GN25L98"), "mark at %d", i);
		is("mark", "identified_by", "factory-mark");
		no_light("mark", false);
	}
	/* the option, and neither */
	fresh(GN25L98, false);
	bank[2][0x51] = 0x33;
	chip = "gn25l98";
	ok(probe() == 0, "option");
	is("option", "identified_by", "option");
	fresh(GN25L98, false);
	bank[2][0x51] = 0x33;
	ok(probe() == 0, "unknown binds, to be named");
	is("unknown", "chip", "unknown");
	is("unknown", "level", "none");
	is("unknown", "soft_tx_disable", "(none)");
	ok(strstr(stat("id_raw"), "b2d1:33") != NULL, "raw ID in the status");
	ok(!fe_ops, "no frontend for an unknown chip");
	for (i = 0; i < n_write; i++)
		ok(log_[i].reg == 0x7f, "unknown: page only");

	/* pages that do not exist: no mark and no option turns it into a chip */
	fresh(OTHER, false);
	paged = false;
	chip = "gn25l98";
	memcpy(flash + 300, "bosa_gn25l98", 12);
	ok(probe() == 0, "no pages");
	is("no pages", "chip", "unknown");
	for (i = 0; i < n_write; i++)
		ok(log_[i].reg == 0x7f, "no pages: page only");

	fresh(UX3361, false);
	ok(probe() == 0, "UX3361");
	is("UX3361", "chip", "UX3361");
	is("UX3361", "level", "none");

	/* 10G: laser held off, readings, no frontend */
	fresh(GN28L96, false);
	memset(bank[2] + 0x50, 0x12, 16);
	ok(probe() == 0, "GN28L96");
	is("GN28L96", "chip", "GN28L96");
	is("GN28L96", "level", "readings");
	is("GN28L96", "soft_tx_disable", "1");
	is("GN28L96", "temperature_mc", "30000");
	ok(!fe_ops, "GN28L96: no frontend");
	no_light("GN28L96", false);

	fresh(OTHER, false);
	no_answer = true;
	ok(probe() != 0, "nothing answers");
}

static bool pages_only(void)
{
	int i;

	for (i = 0; i < n_write; i++)
		if (log_[i].reg != 0x7f)
			return false;
	return true;
}

static void test_macom(enum model m, const char *name, const char *mark)
{
	static u8 before[256][128];
	struct optical_frontend_telemetry t;
	struct optical_frontend_state st;
	u8 settings = m == M02180 ? 2 : 0x80;
	int i, k, total;

	/* open: named, held off and read; the code stays out even when it is given */
	for (i = 0; i < 4; i++) {
		fresh(m, i & 1);
		code = i & 2 ? "a1b2c3d4" : NULL;
		memcpy(before, bank, sizeof(bank));
		ok(probe() == 0, "%s probes: %s", name, all_log);
		no_light(name, false);
		ok(!memcmp(before, bank, sizeof(bank)), "%s: not one setting changed", name);
		ok(lower[0x7f] == 0, "%s: page put back", name);
		is(name, "chip", name);
		is(name, "identified_by", "chip");
		is(name, "level", "receive");
		is(name, "tested", "0");
		is(name, "address", "0x51");
		is(name, "code_sent", "0");
		is(name, "soft_tx_disable", "1");
		is(name, "tx_enabled", "0");
		is(name, "temperature_mc", "30000");
		is(name, "voltage_uv", "3300000");
		is(name, "rx_power_nw", "10000");
		is(name, "record", "in-chip");
		is(name, "apd_set", "1");
		is(name, "differs", "");
	}
	ok(!fe_ops->get_telemetry(NULL, &t) && t.rx_power_nw == 10000, "%s: telemetry", name);
	lower[0x6e] = 0x02;
	ok(!fe_ops->get_state(NULL, &st) && st.rx_los && !st.tx_enabled && lower[0x6e] & 0x40,
	   "%s: loss of signal, soft TX disable put back", name);
	ok(fe_ops->tx_enable(NULL, true) == -EPERM && fe_ops->tx_rearm(NULL) == -EPERM, "%s: no TX", name);
	bank[settings][0x17] = 0x04;
	ok(probe() == 0, "%s: APD voltage fixed", name);
	is(name, "apd_set", "0");
	is(name, "differs", "97:04");

	/* the other address: the EEPROM was not loaded, so readings only */
	fresh(m, false);
	chip_at = 0x4f;
	bank[settings][0x40] = m == M02180 ? 0x27 : 0xe7;
	ok(probe() == 0, "%s at 0x4f: %s", name, all_log);
	no_light("0x4f", false);
	is("0x4f", "chip", name);
	is("0x4f", "address", "0x4f");
	is("0x4f", "level", "readings");
	is("0x4f", "apd_set", "0");
	is("0x4f", "soft_tx_disable", "1");
	ok(!fe_ops, "%s at 0x4f: no frontend", name);

	/* the address register says something else: not taken */
	fresh(m, false);
	bank[settings][0x40] = 0x27;
	code = "a1b2c3d4";
	ok(probe() == 0 && !strcmp(stat("chip"), "unknown") && pages_only(), "%s: one sign is not enough", name);

	/* settings locked: nothing tells that it is ours, so no code */
	fresh(m, false);
	lock_banks = true;
	code = "a1b2c3d4";
	ok(probe() == 0 && !strcmp(stat("chip"), "unknown") && pages_only(), "%s locked, no hint", name);
	for (i = 0; i < 16; i++) {	/* hint: mark or option; code: none, right, wrong; 0x4f */
		bool by_mark = i & 1, right = i & 2, at4f = i & 4, soft = i & 8;

		fresh(m, false);
		lock_banks = true;
		lock_soft = soft;
		if (at4f) {
			chip_at = 0x4f;
			bank[settings][0x40]--;
		}
		if (by_mark)
			memcpy(flash + sizeof(flash) - strlen(mark), mark, strlen(mark));
		else
			chip = (char *)name;
		code = right ? "a1b2c3d4" : NULL;
		ok(probe() == 0, "%s locked (%d): %s", name, i, all_log);
		no_light("locked", right);
		is("locked", "chip", name);
		is("locked", "identified_by", by_mark ? "factory-mark" : "option");
		is("locked", "code_sent", right ? "1" : "0");
		is("locked", "level", !right ? "none" : at4f ? "readings" : "receive");
		ok(!!fe_ops == (right && !at4f), "%s locked (%d): frontend", name, i);
		ok(!strstr(all_log, "a1b2"), "the code is not in the log");
	}
	/* named, but without the code it takes no soft TX disable */
	for (i = 0; i < 2; i++) {
		fresh(m, true);
		lock_soft = true;
		code = i ? "a1b2c3d4" : NULL;
		ok(probe() == 0, "%s: soft TX disable locked", name);
		no_light("soft locked", i);
		is("soft locked", "chip", name);
		is("soft locked", "level", i ? "receive" : "none");
		is("soft locked", "code_sent", i ? "1" : "0");
	}
	/* another code: still held by the board's line, no driver beyond the name */
	fresh(m, true);
	lock_soft = true;
	memcpy(chip_code, "\1\2\3\4", 4);
	code = "a1b2c3d4";
	ok(probe() == 0 && !strcmp(stat("level"), "none"), "%s: wrong code", name);
	for (i = 0; i < 3; i++) {
		static const char *const bad[] = { "", "a1b2c3", "a1b2c3dg" };

		fresh(m, true);
		lock_soft = true;
		code = (char *)bad[i];
		ok(probe() == -EINVAL, "%s: no code: '%s'", name, bad[i]);
		no_light("no code", false);
	}

	/* laser current although held off, a switch that does not hold */
	fresh(m, true);
	sick_bias = 3000;
	ok(probe() == -EPERM && !fe_ops, "%s: current stops it", name);
	no_light("current", false);
	fresh(m, true);
	stuck_soft = true;
	ok(probe() == 0 && !strcmp(stat("level"), "none"), "%s: a switch that does not hold", name);

	/* a GN25L98 by its ID register too: neither, unless the factory's mark says */
	for (i = 0; i < 3; i++) {
		fresh(m, false);
		bank[2][0x51] = 0xc2;
		code = "a1b2c3d4";
		if (i == 1)
			memcpy(flash + 700, mark, strlen(mark));
		if (i == 2)
			memcpy(flash + 700, "bosa_gn28l95", 12);
		ok(probe() == 0, "%s: two claims", name);
		is("two claims", "chip", i == 1 ? name : "unknown");
		ok(i == 1 || pages_only(), "two claims: page only");
		no_light("two claims", false);
	}

	/* every transfer may fail: an error, never more than the three writes */
	for (k = 0; k < 2; k++) {
		for (i = 0, total = 0; i <= total; i++) {
			fresh(m, true);
			lock_banks = lock_soft = k;
			chip = (char *)name;
			code = "a1b2c3d4";
			fail_at = i;
			ok(!i == !bosa_rx_driver.probe(&client), "%s: transfer %d fails, probe does not", name, i);
			no_light("failure", k);
			if (!i)
				total = n_xfer;
			else
				ok(!fe_ops, "a frontend after a failure");
		}
		ok(total > 20, "%d transfers", total);
	}

	/* any settings at all in the chip */
	srand(2);
	for (i = 0; i < 20000; i++) {
		fresh(m, i & 1);
		for (k = 0; k < 128; k++)
			bank[2][k] = bank[4][k] = bank[0x80][k] = bank[0x81][k] = bank[0x82][k] = rand() >> 4;
		bank[0x82][0x29] = m == M02180 ? 0x80 | (rand() >> 4 & 0x1f) : 0x10 | (rand() >> 4 & 0xf);
		bank[settings][0x40] = (rand() >> 4 & 0xc0) | 0x28;
		memcpy(before, bank, sizeof(bank));
		ok(probe() == 0, "%s: settings %d", name, i);
		no_light("any settings", false);
		ok(!memcmp(before, bank, sizeof(bank)), "%s: settings %d changed", name, i);
		free(client.dev.drvdata);
	}

	/* the gate itself, every register and value of every page, after the code */
	fresh(m, false);
	lock_soft = true;
	code = "a1b2c3d4";
	ok(probe() == 0, "%s for the gate", name);
	for (i = 0; i < 256 * 256 * 6; i++) {
		static const u8 pages[] = { 0, 2, 4, 0x80, 0x81, 0x82 };
		struct bosa_rx *b = client.dev.drvdata;
		u8 reg = i, val = i >> 8;
		bool may = (reg == 0x6e && val == 0x40) ||
			   (reg >= 0x7b && reg <= 0x7e && val == chip_code[reg - 0x7b]);

		if (reg == 0x7f)
			continue;
		b->bank = pages[i >> 16];
		if ((bosa_rx_write(b, reg, val) == 0) != may)
			ok(false, "%s: gate, page %#x reg %#x = %#x", name, b->bank, reg, val);
	}
	warned = 0;
}

static int writes(const char *name, const char *addr, const char *with)
{
	int i;

	fresh(!strcmp(name, "m02180") ? M02180 : M02181C, false);
	chip_at = strtoul(addr, NULL, 0);
	bank[model == M02180 ? 2 : 0x80][0x40] = chip_at >> 1;
	lock_banks = lock_soft = true;
	if (hex2bin(chip_code, with, sizeof(chip_code)))
		return 1;
	chip = (char *)name;
	code = (char *)with;
	if (probe() || !strcmp(stat("level"), "none"))
		return 1;
	for (i = 0; i < n_write; i++)
		printf("%02x %02x %02x\n", log_[i].bank, log_[i].reg, log_[i].val);
	return 0;
}

static int image(const char *name, const char *file)
{
	const struct bosa_rx_chip *c = !strcmp(name, "gn28l95") ? &bosa_rx_gn28l95 : &bosa_rx_gn25l98;
	FILE *f = fopen(file, "rb");
	int i, k;

	fresh(c == &bosa_rx_gn28l95 ? GN28L95 : GN25L98, false);
	if (!f || fread(flash, 1, c->rec_len, f) != c->rec_len || probe())
		return 1;
	fclose(f);
	if (strcmp(stat("record"), "valid"))
		return 2;
	for (i = 2; i <= 6; i += 4)
		for (k = 0; k < 128; k++)
			printf("%02x%s", bank[i][k], k == 127 ? "\n" : "");
	return 0;
}

int main(int argc, char **argv)
{
	if (argc == 4 && !strcmp(argv[1], "--image"))
		return image(argv[2], argv[3]);
	if (argc == 5 && !strcmp(argv[1], "--writes"))
		return writes(argv[2], argv[3], argv[4]);
	test_ux3320();
	test_gn25(GN25L98, &bosa_rx_gn25l98);
	test_gn25(GN28L95, &bosa_rx_gn28l95);
	test_macom(M02180, "M02180", "bosa_m02180");
	test_macom(M02181C, "M02181C", "bosa_m02181c");
	test_others();
	printf("optics drivers: %d passed, %d failed\n", passed, failed);
	return failed != 0;
}
