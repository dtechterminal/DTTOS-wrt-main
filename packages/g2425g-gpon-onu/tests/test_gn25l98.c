// SPDX-License-Identifier: GPL-2.0-only
/*
 * Host test of the GN25L98's transmit part (gn25l98-onu.c, in no image)
 * against a made-up chip that knows when its laser would shine: it has its
 * startup key and soft TX disable is off (and the board's pin and a burst,
 * which are not this driver's). What counts: it can shine only between
 * soft_tx_disable(false) and (true), only with a complete image from a checked
 * record, and never after a fault. No value here is from a real unit.
 *
 *   test-gn25l98                run
 *   test-gn25l98 --image FILE   the chip's pages with the record in FILE, as
 *                               hex (gpon/tools/optics_emu.py)
 */
#include <stdarg.h>
#include "kstub.h"
#include "../src/gn25l98-onu.c"

static u8 lower[128], bank[256][128];
static bool dead_soft_on, dead_soft_off, drop_bias;	/* the chip does not obey */
static bool may_shine;		/* the test's own view */
static bool starting;		/* until the driver first holds it off */
static int fail_at, n_xfer, n_write, shone;
static int bias_raw, tx_raw, lit_bias = 10000, lit_tx = 15000;
static u8 flash[REC_LEN];
static bool has_flash;
static char all_log[8192];
int warned;
static int passed, failed;

static void ok(bool c, const char *fmt, ...)
{
	va_list ap;

	if (c) {
		passed++;
		return;
	}
	if (++failed > 30)
		exit(1);
	fprintf(stderr, "FAIL: ");
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fprintf(stderr, "\n");
}

static bool live(void) { return bank[2][0x18] == 0x6a && !(lower[0x6e] & 0x40); }

static void look(void)
{
	if (live() && !may_shine)
		shone++;
}

static void chip_write(u8 reg, u8 val)
{
	u8 b = lower[0x7f];

	n_write++;
	if (reg == 0x6e) {
		if (!(val & 0x40 ? dead_soft_on : dead_soft_off))
			lower[0x6e] = (lower[0x6e] & ~0x40) | (val & 0x40);
		if (starting && lower[0x6e] & 0x40)
			starting = may_shine = false;
	} else if (reg < 0x80) {
		lower[reg] = val;
	} else if (b == 2 && (reg == 0xc0 || reg == 0xd1)) {
		;	/* states */
	} else if (b == 5 && reg == 0x90 && drop_bias) {
		;
	} else {
		bank[b][reg - 0x80] = val;
	}
	look();
}

static u8 chip_read(u8 reg)
{
	int bias = live() && may_shine && !starting ? lit_bias : bias_raw, tx = live() && may_shine && !starting ? lit_tx : tx_raw;

	switch (reg) {
	case 0x64: return bias >> 8;
	case 0x65: return bias;
	case 0x66: return tx >> 8;
	case 0x67: return tx;
	}
	return reg < 0x80 ? lower[reg] : bank[lower[0x7f]][reg - 0x80];
}

int i2c_master_send(struct i2c_client *c, const u8 *buf, int len)
{
	if (++n_xfer == fail_at)
		return -EIO;
	chip_write(buf[0], buf[1]);
	return len;
}

int i2c_transfer(struct i2c_adapter *a, struct i2c_msg *m, int n)
{
	int i;

	if (++n_xfer == fail_at)
		return -EIO;
	for (i = 0; i < m[1].len; i++)
		m[1].buf[i] = chip_read(m[0].buf[0] + i);
	return n;
}

static struct mtd_info mtd = { sizeof(flash) };

struct mtd_info *get_mtd_device_nm(const char *name)
{
	return has_flash && !strcmp(name, "bosa") ? &mtd : ERR_PTR(-ENODEV);
}

int mtd_read(struct mtd_info *m, long long at, size_t len, size_t *got, u8 *buf)
{
	memcpy(buf, flash + at, len);
	*got = len;
	return 0;
}

void delay_us(unsigned int us) { (void)us; }
void take(int *lock) { if ((*lock)++) abort(); }
void release(int *lock) { if (--*lock) abort(); }

void klog(const char *fmt, ...)
{
	char line[512];
	va_list ap;

	va_start(ap, fmt);
	vsnprintf(line, sizeof(line), fmt, ap);
	va_end(ap);
	strncat(all_log, line, sizeof(all_log) - strlen(all_log) - 1);
}

static char mem[sizeof(struct g2425g_gn25l98)];
void *devm_alloc(size_t n)
{
	if (n > sizeof(mem))
		abort();
	return memset(mem, 0, n);
}

static struct i2c_adapter adap;
static struct i2c_client client;
struct i2c_client *of_find_i2c_device_by_node(struct device_node *np) { return &client; }

static void le16(unsigned int at, u16 v) { flash[at] = v; flash[at + 1] = v >> 8; }
static void seal(void) { le16(0, 0x55aa); le16(126, g2425g_bosa_crc16(flash, 126)); }

/* after stock: everything in it, its laser allowed. @cold: nothing in it */
static void fresh(bool cold)
{
	memset(lower, 0, sizeof(lower));
	memset(bank, 0, sizeof(bank));
	memset(&client, 0, sizeof(client));
	dead_soft_on = dead_soft_off = drop_bias = false;
	bias_raw = tx_raw = fail_at = n_xfer = n_write = warned = shone = 0;
	lit_bias = 10000;	/* 20 mA */
	lit_tx = 15000;		/* 1.5 mW */
	all_log[0] = 0;
	client.addr = 0x51;
	client.adapter = &adap;
	client.dev.driver = &gn25l98_onu_driver.driver;
	lower[0x60] = 30;
	bank[2][0x40] = 2;
	bank[2][0x51] = cold ? 0xc2 : 0xb0;
	lower[0x6e] = 0x40;
	may_shine = false;
	if (!cold) {
		bank[2][0x18] = 0x6a;
		bank[2][0x28] = 0x55;
		memset(bank[4], 0x66, 128);
		memset(bank[5], 0x77, 128);
		lower[0x6e] = 0;	/* stock ends like this, the pin holds it */
	}
	memset(flash, 0, sizeof(flash));
	flash[27] = 0x42; flash[28] = 5;
	le16(29, 4000); flash[31] = 4; flash[35] = 5;
	le16(39, REC_TEMP_OFFSET_BASE + 0x1234);
	le16(41, 0x0102);
	flash[53] = 0xfe;		/* -2 */
	le16(54, 0x0160);
	le16(116, 22000); le16(118, 390);
	seal();
	has_flash = true;
}

static const struct onu_optics_ops *ops = &g2425g_gn25l98_optics;
static void *chip;

static int probe(void)
{
	struct device *dev;
	int ret;

	/* what stock left on is the pin's business until the driver has spoken */
	starting = may_shine = live();
	ret = gn25l98_onu_driver.probe(&client);
	if (!ret)
		starting = may_shine = false;
	look();
	chip = ret ? NULL : ops->get(NULL, &dev);
	return ret;
}

static void dark(const char *what)
{
	ok(!shone && !live(), "%s: the laser could shine", what);
	ok(!warned, "%s: the driver's own list stopped a write", what);
}

static void refused(const char *what)
{
	ok(ops->tx_ready(chip) != 0, "%s: tx_ready says yes", what);
	ok(ops->soft_tx_disable(chip, false) != 0, "%s: laser released", what);
	ok(bank[2][0x18] != 0x6a && !bank[2][0x28], "%s: chip not in its safe mode", what);
	dark(what);
}

static void test_good(void)
{
	struct onu_optics_ddm d;
	char page[4096];
	int cold;

	for (cold = 0; cold < 2; cold++) {
		fresh(cold);
		ok(probe() == 0 && !ops->tx_ready(chip), "a good record: %s", all_log);
		dark("good");
		ok(bank[2][0x28] == 0x42 && bank[2][0x25] == 0x53 && bank[2][0x30] == 0x3e, "the unit's laser values");
		ok(bank[2][0x52] == 1 && bank[2][0x53] == 0x60 && bank[2][0x54] == 0x12 && bank[2][0x55] == 0x34, "temperature");
		ok(bank[2][0x5e] == 1 && bank[2][0x5f] == 2, "light scale");
		ok(get_unaligned_be16(bank[5]) == gn25l98_t_bias[0] && get_unaligned_be16(bank[5] + 126) == gn25l98_t_bias[63] &&
		   get_unaligned_be16(bank[4] + 126) == gn25l98_t_mod[63], "tables");
		may_shine = true;
		ok(!ops->soft_tx_disable(chip, false) && live(), "released");
		ok(!ops->read_ddm(chip, &d) && d.bias_ua == 20000 && d.tx_power_uw == 1500 && !d.soft_tx_disable, "readings");
		ops->track(chip, true);
		ok(live(), "stays on within the limits");
		status_show(&client.dev, NULL, page);
		ok(strstr(page, "tested=0\n") && strstr(page, "calibrated=1\n"), "status");
		ok(!ops->soft_tx_disable(chip, true) && !live(), "and off");
		may_shine = false;
		ok(!ops->tx_ready(chip), "ready again");
		gn25l98_onu_driver.remove(&client);
		ok(bank[2][0x18] == 0, "safe mode at unbind");
		dark("unbind");
	}
}

static void test_records(void)
{
	static const struct { const char *what; int at, val; } bad[] = {
		{ "power target 0", 27, 0 }, { "power target ff", 27, 0xff }, { "range", 28, 16 },
		{ "trim", 53, 32 }, { "trim low", 53, 0xdf }, { "temperature scale", 55, 9 },
		{ "no temperature scale", 55, 0 }, { "divider", 117, 0 }, { "breakdown", 30, 60 },
	};
	int i, k, took = 0;

	for (i = 0; i < ARRAY_SIZE(bad); i++) {
		fresh(i & 1);
		flash[bad[i].at] = bad[i].val;
		seal();
		ok(probe() == 0, "%s", bad[i].what);
		refused(bad[i].what);
	}
	fresh(false);
	le16(41, 0);
	seal();
	probe();
	refused("no light scale");
	fresh(false);
	has_flash = false;
	probe();
	refused("no partition");
	fresh(false);
	memset(flash, 0xff, sizeof(flash));
	probe();
	refused("empty partition");
	for (i = 0; i < 1024; i++) {	/* any one bit */
		fresh(i & 1);
		flash[i / 8] ^= 1 << (i % 8);
		probe();
		refused("one bit wrong");
	}
	srand(3);
	for (i = 0; i < 6000; i++) {	/* any record at all with a good checksum */
		fresh(i & 1);
		for (k = 2; k < 126; k++)
			if (i % 3 == 0 || rand() % 40 == 0)
				flash[k] = rand();
		seal();
		ok(probe() == 0, "record %d", i);
		dark("any record");
		if (ops->tx_ready(chip)) {
			refused("any record");
			continue;
		}
		took++;
		ok(bank[2][0x28] && bank[2][0x28] != 0xff && flash[28] < 16, "record %d taken: target", i);
		ok(!memcmp(bank[5], ((struct g2425g_gn25l98 *)chip)->img.bias, 128), "record %d: bias table", i);
	}
	ok(took > 100, "records taken: %d", took);
}

static void test_faults(void)
{
	static const struct { const char *what; int bias, tx, temp; } over[] = {
		{ "current", 50001, 15000, 30 }, { "light", 10000, 31621, 30 }, { "heat", 10000, 15000, 91 },
	};
	int i, total, lost;

	/* each transfer of the set-up fails once */
	fresh(false);
	gn25l98_onu_driver.probe(&client);
	total = n_xfer;
	ok(total > 500, "%d transfers", total);
	for (i = 1; i <= total; i++) {
		fresh(false);
		fail_at = i;
		if (probe())
			continue;	/* no driver, so nothing releases the pin */
		ok(ops->tx_ready(chip) != 0, "transfer %d failed and it is ready", i);
		ok(ops->soft_tx_disable(chip, false) != 0 && !live(), "transfer %d failed and it is released", i);
		ok(!shone && !warned, "transfer %d failed: the laser could shine", i);
	}
	/* each transfer of a release */
	for (i = 1; i < 60; i++) {
		fresh(true);
		probe();
		n_xfer = 0;
		fail_at = i;
		may_shine = true;
		lost = ops->soft_tx_disable(chip, false);
		ok(live() == !lost, "release, transfer %d: %d but the laser is %s", i, lost, live() ? "on" : "off");
	}
	/* a switch that does not obey */
	fresh(false);
	dead_soft_on = true;
	ok(probe() != 0, "no driver when soft TX disable does not hold");
	fresh(true);
	probe();
	may_shine = true;
	ops->soft_tx_disable(chip, false);
	dead_soft_on = true;
	ok(ops->soft_tx_disable(chip, true) != 0 && bank[2][0x18] == 0, "then the key goes");
	ok(!live() && ops->tx_ready(chip), "and it is not ready again");
	fresh(true);
	dead_soft_off = true;
	probe();
	ok(ops->soft_tx_disable(chip, false) != 0, "soft TX disable that stays on is an error");
	/* a table that does not take what is written; one that changed later */
	fresh(true);
	drop_bias = true;
	probe();
	refused("bias table not kept");
	fresh(true);
	probe();
	bank[5][40] ^= 4;
	ok(ops->tx_ready(chip) && ops->soft_tx_disable(chip, false) && !live(), "a changed table is not released");
	/* current or light although held off */
	fresh(true);
	bias_raw = 600;
	probe();
	refused("current while dark");
	fresh(true);
	tx_raw = 600;
	probe();
	refused("light while dark");
	/* over a limit while released: off, and it stays off */
	for (i = 0; i < ARRAY_SIZE(over); i++) {
		fresh(true);
		probe();
		may_shine = true;
		ok(!ops->soft_tx_disable(chip, false), "released");
		lit_bias = over[i].bias;
		lit_tx = over[i].tx;
		lower[0x60] = over[i].temp;
		ops->track(chip, true);
		may_shine = false;
		ok(lower[0x6e] & 0x40, "%s: soft TX disable on, so gpon-onu halts", over[i].what);
		lit_bias = lit_tx = 0;
		lower[0x60] = 30;
		refused(over[i].what);
	}
	fresh(true);
	probe();
	may_shine = true;
	ops->soft_tx_disable(chip, false);
	n_xfer = 0;
	fail_at = 1;
	ops->track(chip, true);
	ok(!live() && ops->tx_ready(chip), "no readings: off");
	/* an EEPROM, a chip that never gets ready, another chip */
	fresh(false);
	bank[2][0x40] |= 1;
	probe();
	ok(ops->tx_ready(chip) && ops->soft_tx_disable(chip, false) && n_write < 6 && !live(), "EEPROM: %d writes", n_write);
	fresh(false);
	bank[2][0x40] = 0;
	probe();
	ok(ops->tx_ready(chip) && ops->soft_tx_disable(chip, false) && !live(), "never ready");
	fresh(true);
	memcpy(bank[3] + 0x75, "UX3320S0", 8);
	bank[2][0x51] = 0;
	ok(probe() == -ENODEV && n_write == 1, "a UX3320 is left alone: %d writes", n_write);
}

static int image(const char *file)
{
	FILE *f = fopen(file, "rb");
	int i, k;

	fresh(true);
	if (!f || fread(flash, 1, REC_LEN, f) != REC_LEN || probe())
		return 1;
	fclose(f);
	if (ops->tx_ready(chip))
		return 2;
	for (k = 0; k < 128; k++)
		printf("%02x", lower[k]);
	for (i = 0; i <= 6; i++)
		for (printf("\n"), k = 0; k < 128; k++)
			printf("%02x", bank[i][k]);
	printf("\n");
	return 0;
}

int main(int argc, char **argv)
{
	if (argc == 3 && !strcmp(argv[1], "--image"))
		return image(argv[2]);
	test_good();
	test_records();
	test_faults();
	printf("gn25l98 transmit part: %d passed, %d failed\n", passed, failed);
	return failed != 0;
}
