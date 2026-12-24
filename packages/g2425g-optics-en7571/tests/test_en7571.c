// SPDX-License-Identifier: GPL-2.0-only
/*
 * Host test for the EN7571 driver. It compiles the driver's own source
 * against a fake chip that keeps every byte written, and checks above all
 * that the receive-only build never writes to a transmitter register. With
 * -DEN7571_ALLOW_LASER_TRANSMIT it tests the locks on the transmitter code
 * instead. All calibration values in here are made up.
 */
#include <stdarg.h>
#include "kstub.h"
#include "../src/en7571-main.c"
#ifdef EN7571_ALLOW_LASER_TRANSMIT
#include "../src/en7571-tx.c"
#endif

static int checks, failures;
static const char *cur = "";
#define CHECK(c) do { checks++; if (!(c)) { failures++; \
	printf("  FAIL %s:%d [%s] %s\n", __FILE__, __LINE__, cur, #c); } } while (0)

int warned;
void klog(const char *fmt, ...) { (void)fmt; }

/* --- fake chip ---------------------------------------------------------- */
static struct {
	u8 reg[0x400];
	int hits[0x400];	/* times written */
	u8 changed[0x400];	/* bits that ever changed */
	int writes, fail_after;	/* fail_after: I2C dies after n transfers */
	u32 vref, light;	/* RSSI zero, and what the light takes off it */
	bool stuck_adc;
	int gpio_asked, gpio_sets, write_seq, pin_low_at, loop_on_at;
	bool dark_when_written;
} chip;
static struct i2c_adapter adap;
static struct i2c_client client;
static struct gpio_desc pin;
static bool have_pin, have_cal;
static u8 blob[EN7571_CAL_BYTES];
static struct { void (*fn)(void *); void *data; } acts[8];
static int nacts;
static void *mem[8];
static int nmem;

void *devm_alloc(size_t n) { return mem[nmem++] = calloc(1, n); }

static void sample(void)
{
	u8 mux = chip.reg[0x24] & 0x1e;
	u32 v;

	if (chip.stuck_adc)
		v = 0x3ff;
	else if ((chip.reg[0x25] & 0x4c) == 0x4c)
		v = 160;		/* 0.875 V */
	else if (mux == 6)
		v = 322;		/* 1.76 V */
	else if (mux == 8)
		v = 254;		/* about 1.39 V: 35 degC or so */
	else if (mux == 2)
		v = (chip.reg[0x15] & 0x40) ? chip.vref : chip.vref + 20;
	else
		v = chip.reg[0x14] & 0x10 ? 302 : 0;	/* 3.3 V / 2 */
	chip.reg[0x154] = v;
	chip.reg[0x155] = v >> 8;
}

static void put(u16 reg, u8 v)
{
	CHECK(reg < sizeof(chip.reg));
	chip.changed[reg] |= chip.reg[reg] ^ v;
	chip.reg[reg] = v;
	chip.hits[reg]++;
	chip.writes++;
	chip.write_seq++;
	if (reg == 0x159 && (v & 0x10))
		sample();
	if (reg == 0x229 && (v & 1)) {
		CHECK(chip.hits[0x24c] && chip.hits[0x25c]);	/* set points first */
		if (!chip.loop_on_at)
			chip.loop_on_at = chip.write_seq;
	}
	if (have_pin && !pin.asserted && reg >= 0x220 && reg < 0x2b8)
		chip.dark_when_written = false;
	if (reg == 0x203 && (v & 0x80)) {
		static const u32 f[] = { 1, 4, 16, 64, 128, 256 };
		u32 off = chip.light / f[chip.reg[0x16] & 7];
		u32 avg = off < chip.vref ? chip.vref - off : 0, sum = avg * 1024;

		chip.reg[0x200] = sum;
		chip.reg[0x201] = sum >> 8;
		chip.reg[0x202] = 0x80 | (sum >> 16 & 0xf);
		chip.reg[0x203] &= 0x7f;
	}
	if (reg == 0x20b && (v & 0x80)) {
		chip.reg[0x20a] = 0x10;
		chip.reg[0x209] = 0x40;
	}
}

static bool bus_dead(void)
{
	if (!chip.fail_after)
		return false;
	return --chip.fail_after == 0 ? (chip.fail_after = 1) : 0;
}

int i2c_transfer(struct i2c_adapter *a, struct i2c_msg *m, int n)
{
	u16 reg = m[0].buf[0] << 8 | m[0].buf[1];

	(void)a;
	/* the only transfer the driver builds itself is a register read */
	CHECK(n == 2 && m[0].len == 2 && !m[0].flags && m[1].flags == I2C_M_RD);
	CHECK(m[0].addr == EN7571_I2C_ADDR && reg + m[1].len <= (int)sizeof(chip.reg));
	if (bus_dead())
		return -EIO;
	memcpy(m[1].buf, chip.reg + reg, m[1].len);
	return n;
}

int i2c_master_send(const struct i2c_client *c, const u8 *buf, int len)
{
	int i;

	(void)c;
	if (bus_dead())
		return -EIO;
	for (i = 2; i < len; i++)
		put((buf[0] << 8 | buf[1]) + i - 2, buf[i]);
	return len;
}

struct gpio_desc *devm_gpiod_get_optional(struct device *dev, const char *name, int flags)
{
	(void)dev;
	CHECK(!strcmp(name, "tx-disable") && flags == GPIOD_OUT_HIGH);
	chip.gpio_asked++;
	pin.asserted = 1;
	return have_pin ? &pin : NULL;
}

void gpiod_set_value_cansleep(struct gpio_desc *g, int v)
{
	g->asserted = v;
	chip.gpio_sets++;
	if (!v)
		chip.pin_low_at = ++chip.write_seq;
}

struct nvmem_cell *devm_nvmem_cell_get(struct device *dev, const char *name)
{
	static struct nvmem_cell cell;

	(void)dev;
	CHECK(!strcmp(name, "calibration"));
	return have_cal ? &cell : ERR_PTR(-ENOENT);
}

void *nvmem_cell_read(struct nvmem_cell *cell, size_t *len)
{
	void *p = malloc(sizeof(blob));

	(void)cell;
	*len = sizeof(blob);
	return memcpy(p, blob, sizeof(blob));
}

int devm_add_action_or_reset(struct device *dev, void (*fn)(void *), void *data)
{
	(void)dev;
	acts[nacts].fn = fn;
	acts[nacts++].data = data;
	return 0;
}

struct optical_frontend { const struct optical_frontend_ops *ops; void *priv; };
static struct optical_frontend fe;
struct optical_frontend *devm_optical_frontend_register(struct device *dev,
	const struct optical_frontend_desc *desc, const struct optical_frontend_ops *ops, void *p)
{
	(void)dev;
	CHECK(!(desc->capabilities & (OPTICAL_FRONTEND_CAP_TX_POWER | OPTICAL_FRONTEND_CAP_TX_REARM)));
	fe.ops = ops;
	fe.priv = p;
	return &fe;
}
void *optical_frontend_get_drvdata(struct optical_frontend *f) { return f->priv; }
void optical_frontend_invalidate_telemetry(struct optical_frontend *f) { (void)f; }
int devm_optical_frontend_hwmon_register(struct optical_frontend *f) { (void)f; return 0; }

/* --- helpers -------------------------------------------------------------- */
static void word(unsigned int off, u32 v)
{
	unsigned int i;

	for (i = 0; i < 4; i++)
		blob[off + i] = v >> (8 * i);
}

static void fresh(const char *name)
{
	unsigned int i;

	cur = name;
	memset(&chip, 0, sizeof(chip));
	/* a pattern in every register, so that a lost bit shows */
	for (i = 0; i < sizeof(chip.reg); i++)
		chip.reg[i] = 0xa1;
	chip.reg[0x24] &= ~0x1e;
	chip.reg[0x25] &= ~0x4c;
	chip.reg[0x15] &= ~0x50;
	chip.reg[0x44] = 10;		/* 3 degC */
	chip.reg[0x170] = 3;
	chip.reg[0x15c] = 3;
	memset(chip.reg + 0x13c, 0, 4);
	memset(chip.reg + 0x14c, 0, 4);
	chip.reg[0x169] = 0;
	chip.reg[0x229] = 0xa0;
	chip.vref = 300;
	chip.dark_when_written = true;
	warned = 0;
	nacts = 0;
	while (nmem)
		free(mem[--nmem]);
	have_cal = true;
	have_pin = false;
	memset(blob, 0xff, sizeof(blob));
	word(0x00, 0x01230234);
	word(0x04, 0x02340123);
	word(0x0c, 0x22330000);
	word(0x20, 0x00280018);
	word(0x50, 40000U << 16 | 20000);
	word(0x54, 10000U << 16 | 5000);
	word(0x58, 1000U << 16 | 600);
	word(0x94, EN7571_MAGIC_XPON);
	client = (struct i2c_client){ .adapter = &adap, .addr = EN7571_I2C_ADDR };
}

static int probe(void) { return en7571_probe(&client); }
static struct en7571 *drv(void) { return i2c_get_clientdata(&client); }
static int say(ssize_t (*f)(struct device *, struct device_attribute *, const char *, size_t),
	       const char *s)
{
	ssize_t n = f(&client.dev, NULL, s, strlen(s));

	return n < 0 ? (int)n : 0;
}
static void remove_drv(void)
{
	while (nacts--)
		acts[nacts].fn(acts[nacts].data);
}

/* the transmitter's and the reset registers, listed apart from the driver */
static bool tx_register(unsigned int r)
{
	return r <= 0x013 || (r >= 0x038 && r <= 0x03b) ||
	       (r >= 0x100 && r <= 0x103) || (r >= 0x134 && r <= 0x153) ||
	       (r >= 0x15c && r <= 0x15f) || (r >= 0x168 && r <= 0x16f) ||
	       (r >= 0x204 && r <= 0x3ff);
}

static void no_tx_writes(void)
{
	unsigned int r;
	int bad = 0;

	for (r = 0; r < sizeof(chip.reg); r++) {
		u8 mask = 0;
		unsigned int i;

		for (i = 0; i < ARRAY_SIZE(en7571_rx_fields); i++)
			if (en7571_rx_fields[i].reg == r)
				mask = en7571_rx_fields[i].mask;
		if ((chip.hits[r] && (tx_register(r) || !mask)) || (r != 0x203 && chip.changed[r] & ~mask))
			bad++;
	}
	CHECK(!bad);
	CHECK(!warned);
	CHECK(!chip.gpio_asked && !chip.gpio_sets);
}

/* --- tests ------------------------------------------------------------------ */
static void test_list(void)
{
	unsigned int r, m, g, tx = 0, bits = 0, i, j;

	cur = "write list";
	for (r = 0; r <= 0xffff; r++)
		for (m = 0; m < 256; m++) {
			if (!en7571_rx_write_ok(r, m, 0xff))
				continue;
			bits += !(m & (m - 1));	/* single bits */
			if (tx_register(r) || !m)
				tx++;
		}
	/* a bit more in the list is a decision: check it, then count it here */
	CHECK(bits == 63 && !tx);
	for (i = 0; i < ARRAY_SIZE(en7571_rx_fields); i++) {
		const struct en7571_field *f = &en7571_rx_fields[i];

		CHECK(!en7571_rx_write_ok(f->reg, f->mask, 0));
		for (g = 1; g <= EN7571_GRP_APD; g <<= 1)
			CHECK(en7571_rx_write_ok(f->reg, f->mask, g) == (g == f->group));
		CHECK(f->mask == 0xff || !en7571_rx_write_ok(f->reg, 0xff, 0xff));
		for (j = 0; j < i; j++)
			CHECK(en7571_rx_fields[j].reg != f->reg);
	}
}

static void test_maths(void)
{
	struct en7571_adc adc;
	u32 cal[EN7571_CAL_WORDS], nw = 0;
	s32 mv;
	u8 los, sd;

	cur = "maths";
	CHECK(en7571_identify(3, 3) == EN757X_EN7571 && en7571_identify(3, 1) == EN757X_EN7570);
	CHECK(en7571_identify(0, 3) == EN757X_UNKNOWN && en7571_identify(0xff, 0xff) == EN757X_UNKNOWN);
	CHECK(en7571_adc_line(&adc, 322, 160));
	CHECK(abs(en7571_adc_uv(&adc, 322) - 1760000) < 10 && abs(en7571_adc_uv(&adc, 160) - 875000) < 100);
	CHECK(en7571_adc_line(&adc, 0x28e, 0x144) && abs(adc.offset_uv) < 10000);
	CHECK(!en7571_adc_line(&adc, 0x28e, 0x1a4));	/* far from zero */
	CHECK(!en7571_adc_line(&adc, 160, 322) && !en7571_adc_line(&adc, 5, 5));
	CHECK(!en7571_adc_line(&adc, 1023, 0) && !en7571_adc_line(&adc, 20, 10));
	CHECK(en7571_efuse_mc(10) == 3000 && en7571_efuse_mc(0xf6) == -3000);
	/* 495.8 - 327.5 * 1.4 - 3 - 3.44 = 30.86 */
	CHECK(en7571_chip_mc(1400000, 3000) == 30860);
	CHECK(en7571_supply_uv(1650000) == 3300000 && en7571_bias_ua(500) == 12210);
	CHECK(en7571_rssi(300, 100, 0) == 200 && en7571_rssi(300, 299, 5) == 256);
	CHECK(en7571_rssi(300, 301, 5) == 0 && en7571_rssi(300, 0, 6) == 0);
	CHECK(en7571_rssi_enough(300, 249) && !en7571_rssi_enough(300, 250));

	fresh("maths: calibration");
	en7571_cal_parse(cal, blob, sizeof(blob));
	CHECK(en7571_cal_ok(cal) && en7571_cal(cal, 0x94) == EN7571_MAGIC_XPON);
	CHECK(cal[EN7571_CAL_WORDS - 1] == 0);
	CHECK(en7571_bosa_mc(cal, 30000) == 25000);
	/* the three points themselves, half way, and below the lowest */
	CHECK(en7571_rx_power_nw(cal, 600, &nw) && nw == 10000);
	CHECK(en7571_rx_power_nw(cal, 5000, &nw) && nw == 100000);
	CHECK(en7571_rx_power_nw(cal, 20000, &nw) && nw == 400000);
	CHECK(en7571_rx_power_nw(cal, 2800, &nw) && nw == 55000);
	CHECK(en7571_rx_power_nw(cal, 300, &nw) && nw == 5000);
	CHECK(en7571_rx_power_nw(cal, 0, &nw) && nw == 0);
	en7571_los_thresholds(cal, &los, &sd);
	CHECK(los == 0x18 && sd == 0x28);
	cal[0x20 / 4] = EN7571_CAL_UNSET;
	en7571_los_thresholds(cal, &los, &sd);
	CHECK(los == 0x20 && sd == 0x30);
	/* photodiode: 35 V at 25 degC, 36 V at 35, 33.6 V at 5 */
	CHECK(en7571_apd_code(cal, 25000, &mv) == 53 && mv == 35000);
	CHECK(en7571_apd_code(cal, 35000, &mv) == 0x40 && mv == 36000);
	CHECK(en7571_apd_code(cal, 5000, &mv) == 38 && mv == 33600);
	CHECK(en7571_apd_code(cal, 200000, &mv) == -EINVAL);
	cal[0x18 / 4] = 4600;		/* 46 V: above the last point */
	CHECK(en7571_apd_code(cal, 25000, &mv) == -ERANGE);
	cal[0x18 / 4] = 100000;
	CHECK(en7571_apd_code(cal, 25000, &mv) == -EINVAL);
	cal[0x18 / 4] = 3500;
	cal[0x30 / 4] = 360U << 16 | 300;	/* points in the wrong order */
	cal[0x34 / 4] = 420U << 16 | 456;
	CHECK(en7571_apd_code(cal, 25000, &mv) < 0);
	cal[0x58 / 4] = EN7571_CAL_UNSET;
	CHECK(!en7571_rx_power_nw(cal, 600, &nw));
	cal[0x94 / 4] = 0x07050700;		/* an EN7570's */
	CHECK(!en7571_cal_ok(cal));
}

static void test_other_chips(void)
{
	fresh("EN7570");
	chip.reg[0x15c] = 1;
	CHECK(probe() == -ENODEV && !chip.writes);
	fresh("no chip");
	chip.reg[0x170] = 0xff;
	CHECK(probe() == -ENODEV && !chip.writes);
	fresh("dead bus");
	chip.fail_after = 1;
	CHECK(probe() < 0 && !chip.writes);
}

static void test_rx(void)
{
	struct optical_frontend_telemetry t = {};
	struct optical_frontend_state s = {};
	static char buf[4096];
	int w;

	fresh("receive");
	CHECK(!probe());
	CHECK(!chip.writes);
	CHECK(!fe.ops->get_state(&fe, &s) && s.present && !s.ready && !s.tx_enabled);
	CHECK(!(s.valid & OPTICAL_FRONTEND_STATE_F_RX_LOS));
	CHECK(!fe.ops->get_telemetry(&fe, &t) && t.valid == OPTICAL_FRONTEND_TELEMETRY_F_BIAS);
	CHECK(status_show(&client.dev, NULL, buf) > 0 && !strstr(buf, "rx_power"));
	CHECK(!chip.writes);		/* so far it only read */

	CHECK(say(rx_start_store, "1") == -EAGAIN && !chip.writes);
	CHECK(!say(ddm_start_store, "1"));
	CHECK(!chip.hits[0x30] && !chip.hits[0x31] && !chip.hits[0x11f]);
	memset(&t, 0, sizeof(t));
	CHECK(!fe.ops->get_telemetry(&fe, &t));
	CHECK(t.voltage_uv > 3200000 && t.voltage_uv < 3400000);
	CHECK(t.temperature_mc > 20000 && t.temperature_mc < 50000);
	CHECK(!(t.valid & OPTICAL_FRONTEND_TELEMETRY_F_RX_POWER));
	no_tx_writes();

	CHECK(!say(rx_start_store, "1"));
	CHECK((chip.reg[0x31] & 1) && (chip.reg[0x32] & 0x20) && chip.reg[0x30] > 0x20 && chip.reg[0x30] < 0x60);
	CHECK((chip.reg[0x11f] & 0x7f) == 0x18 && (chip.reg[0x11e] & 0x7f) == 0x28);
	CHECK(drv()->apd_work.work.pending);
	chip.light = 5000;
	memset(&t, 0, sizeof(t));
	CHECK(!fe.ops->get_telemetry(&fe, &t) && (t.valid & OPTICAL_FRONTEND_TELEMETRY_F_RX_POWER));
	CHECK(t.rx_power_nw > 95000 && t.rx_power_nw < 105000);
	CHECK(!(t.valid & OPTICAL_FRONTEND_TELEMETRY_F_TX_POWER));
	CHECK(!fe.ops->get_state(&fe, &s) && s.ready && s.rx_los);
	chip.reg[0x133] &= ~1;
	CHECK(!fe.ops->get_state(&fe, &s) && !s.rx_los);
	CHECK(status_show(&client.dev, NULL, buf) > 0 && strstr(buf, "rx_power_nw=") && strstr(buf, "build=rx-only"));
	CHECK((chip.reg[0x24] & 0x1e) == 0 && (chip.reg[0x25] & 0x4c) == 0 && (chip.reg[0x15] & 0x50) == 0);

	/* the laser stays refused, and asking writes nothing */
	w = chip.writes;
	CHECK(fe.ops->tx_enable(&fe, true) == -EPERM && fe.ops->tx_rearm(&fe) == -EPERM);
	CHECK(!fe.ops->tx_enable(&fe, false));
	CHECK(chip.writes == w);

	drv()->apd_work.work.pending = 0;
	drv()->apd_work.fn(&drv()->apd_work.work);
	CHECK(drv()->rx_on && drv()->apd_work.work.pending);
	remove_drv();
	CHECK(!(chip.reg[0x31] & 1) && !chip.reg[0x30]);
	no_tx_writes();
}

static void test_refusals(void)
{
	fresh("transmitter not idle");
	chip.reg[0x13e] = 0x80;		/* bias left over from stock */
	CHECK(!probe());
	CHECK(say(ddm_start_store, "1") == -EBUSY && !chip.writes);
	remove_drv();

	fresh("loop runs");
	chip.reg[0x229] |= 1;
	CHECK(!probe());
	CHECK(say(ddm_start_store, "1") == -EBUSY && !chip.writes);
	remove_drv();

	fresh("no calibration");
	have_cal = false;
	CHECK(!probe());
	CHECK(!say(ddm_start_store, "1") && say(rx_start_store, "1") == -ENODATA);
	CHECK(!chip.hits[0x31]);
	remove_drv();

	fresh("bad ADC");
	chip.stuck_adc = true;
	CHECK(!probe());
	CHECK(say(ddm_start_store, "1") == -ERANGE && say(rx_start_store, "1") == -EAGAIN);
	CHECK(!chip.hits[0x31]);
	remove_drv();

	fresh("temperature lost while running");
	CHECK(!probe() && !say(ddm_start_store, "1") && !say(rx_start_store, "1"));
	chip.stuck_adc = true;
	drv()->apd_work.work.pending = 0;
	drv()->apd_work.fn(&drv()->apd_work.work);
	CHECK(!drv()->rx_on && !(chip.reg[0x31] & 1) && !drv()->apd_work.work.pending);
	remove_drv();

	fresh("current appears while running");
	CHECK(!probe() && !say(ddm_start_store, "1") && !say(rx_start_store, "1"));
	chip.reg[0x14e] = 1;
	drv()->apd_work.fn(&drv()->apd_work.work);
	CHECK(!drv()->rx_on && !(chip.reg[0x31] & 1));
	remove_drv();

	/* a write outside the list does not reach the bus */
	fresh("gate");
	CHECK(!probe());
	drv()->open = 0xff;
	CHECK(en7571_update(drv(), 0x229, 1, 1) == -EPERM && en7571_update(drv(), 0x15d, 1, 1) == -EPERM);
	CHECK(en7571_update(drv(), 0x24, 0x02, 0x04) == -EPERM);
	CHECK(!chip.writes && warned == 3);
	warned = 0;
	remove_drv();
}

static void test_bus_errors(void)
{
	int n;

	/* the bus dies after n transfers, for every n of the whole start */
	for (n = 1; n < 400; n++) {
		fresh("bus dies");
		if (probe()) {
					continue;
		}
		chip.fail_after = n;
		if (!say(ddm_start_store, "1"))
			say(rx_start_store, "1");
		chip.fail_after = 0;
		if (!drv()->rx_on)
			CHECK(!(chip.reg[0x31] & 1) || (drv()->open & EN7571_GRP_APD) == 0);
		remove_drv();
		no_tx_writes();
	}
}

#ifdef EN7571_ALLOW_LASER_TRANSMIT
static void test_tx_locks(void)
{
	fresh("laser locked");
	have_pin = true;
	laser_unlock = false;
	CHECK(!probe());
	CHECK(fe.ops->tx_enable(&fe, true) == -EPERM && fe.ops->tx_rearm(&fe) == -EPERM);
	CHECK(!chip.writes && !chip.gpio_asked && !chip.gpio_sets);
	remove_drv();

	fresh("unlocked, no pin");
	laser_unlock = true;
	CHECK(!probe());
	CHECK(fe.ops->tx_enable(&fe, true) == -EPERM && !chip.writes);
	remove_drv();

	fresh("unlocked, no laser calibration");
	have_pin = true;
	word(0x00, EN7571_CAL_UNSET);
	CHECK(!probe());
	CHECK(pin.asserted);
	CHECK(fe.ops->tx_enable(&fe, true) == -ENODATA);
	CHECK(pin.asserted && !chip.pin_low_at && !(chip.reg[0x229] & 1));
	remove_drv();

	fresh("unlocked");
	have_pin = true;
	CHECK(!probe());
	CHECK(!fe.ops->tx_enable(&fe, true));
	CHECK(!pin.asserted && (chip.reg[0x229] & 1));
	CHECK(chip.loop_on_at && chip.loop_on_at < chip.pin_low_at && chip.dark_when_written);
	CHECK(chip.reg[0x24c] == 0x23 && chip.reg[0x24d] == 0x01 && chip.reg[0x24e] == 0x34 && chip.reg[0x24f] == 0x02);
	CHECK(chip.reg[0x25c] == 0x34 && chip.reg[0x25d] == 0x02 && chip.reg[0x25e] == 0x23 && chip.reg[0x25f] == 0x01);
	CHECK(!fe.ops->tx_enable(&fe, false));
	CHECK(pin.asserted && !(chip.reg[0x229] & 1));
	CHECK(!fe.ops->tx_enable(&fe, true) && !pin.asserted);
	remove_drv();
	CHECK(pin.asserted && !(chip.reg[0x229] & 1));
	laser_unlock = false;
}

static void test_tx_bus_errors(void)
{
	int n, ret;

	laser_unlock = true;
	for (n = 1; n < 900; n++) {
		fresh("bus dies, laser build");
		have_pin = true;
		CHECK(!probe());
		chip.fail_after = n;
		ret = fe.ops->tx_enable(&fe, true);
		CHECK(ret ? pin.asserted : !pin.asserted);
		chip.fail_after = 0;
		remove_drv();
		CHECK(pin.asserted);
	}
	laser_unlock = false;
}
#endif

int main(void)
{
#ifndef EN7571_ALLOW_LASER_TRANSMIT
	test_list();
	test_maths();
	test_other_chips();
	test_rx();
	test_refusals();
	test_bus_errors();
#else
	test_tx_locks();
	test_tx_bus_errors();
#endif
	fresh("");		/* frees the last one */
	printf("en7571 (" EN7571_BUILD " build): %d checks, %d failed\n", checks, failures);
	return failures != 0;
}
