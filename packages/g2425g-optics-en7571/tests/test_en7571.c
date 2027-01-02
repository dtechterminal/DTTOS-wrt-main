// SPDX-License-Identifier: GPL-2.0-only
/*
 * Host test for the EN7571 driver. It compiles the driver's own source
 * against a fake chip that keeps every byte written, and checks above all
 * that the receive-only build never writes to a transmitter register. With
 * -DEN7571_ALLOW_LASER_TRANSMIT it tests the locks on the transmitter code
 * instead. An EN7570 is tested too, in the receive-only build.
 * All calibration values in here are made up.
 */
#include <stdarg.h>
#include "kstub.h"
#include "../src/en7571-main.c"
#ifdef EN7571_ALLOW_LASER_TRANSMIT
#include "../src/en7571-tx.c"
#endif

#define max(a, b) ((a) > (b) ? (a) : (b))
static int checks, failures;
static const char *cur = "";
#define CHECK(c) do { checks++; if (!(c)) { failures++; \
	printf("  FAIL %s:%d [%s] %s\n", __FILE__, __LINE__, cur, #c); } } while (0)

int warned;
void klog(const char *fmt, ...) { (void)fmt; }

/* --trace: every transfer and every wait, for tests/expected */
static bool tracing;
#define TRACE(...) do { if (tracing) printf(__VA_ARGS__); } while (0)
void trace_sleep(int ms) { TRACE("wait %d\n", ms); }

/* --- fake chip ---------------------------------------------------------- */
static struct {
	u8 reg[0x400];
	int hits[0x400];	/* times written */
	u8 changed[0x400];	/* bits that ever changed */
	int writes, fail_after;	/* fail_after: I2C dies after n transfers */
	u32 vref, light;	/* RSSI zero, and what the light takes off it */
	bool stuck_adc;
	int write_seq, loop_on_at;
	bool bright;		/* a write that must be dark, with the pin low */
	bool overshoot;		/* a DAC above both its old and its new value */
	int max_dac;
	bool is70;		/* an EN7570 */
	u32 loop_current;	/* what its power loops drive, when they do */
	bool stuck_current;	/* a laser current nothing takes away */
	int forbidden;		/* writes an EN7570 must never see */
	struct { u32 bg1v76, bg0v875, temp, vcc; } adc;
} chip;
static struct i2c_adapter adap;
static struct i2c_client client;
static bool pin_off, rh821gwv, have_cal;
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
		v = chip.adc.bg0v875;	/* 0.875 V */
	else if (mux == 6)
		v = chip.adc.bg1v76;	/* 1.76 V */
	else if (mux == 8)
		v = chip.adc.temp;	/* about 1.39 V: 35 degC or so */
	else if (mux == 2 && !(chip.reg[0x15] & 0x10)) {
		static const u32 f[] = { 1, 4, 16, 64, 128, 256, 256, 256 };
		u32 off = chip.light / f[chip.reg[0x16] & 7];

		v = off < chip.vref ? chip.vref - off : 0;
	} else if (mux == 2)
		v = (chip.reg[0x15] & 0x40) ? chip.vref : chip.vref + 20;
	else
		v = chip.reg[0x14] & 0x10 ? chip.adc.vcc : 0;	/* 3.3 V / 2 */
	chip.reg[0x154] = v;
	chip.reg[0x155] = v >> 8;
}

/* the monitor diode shows 97 uW: this many samples, -1 for good */
static int mon_high;

/*
 * What a write to an EN7570's transmitter may be, listed apart from the driver:
 * a current of 0, or "the current set by hand". Anything else there counts.
 */
static bool tx_register(unsigned int r);
static void put70(u16 reg, u8 old, u8 v)
{
	int i;

	if (reg == 0x138 || reg == 0x139 || reg == 0x148 || reg == 0x149)
		chip.forbidden += v != 0;
	else if (reg == 0x13c || reg == 0x14c)
		chip.forbidden += (v & 3) != 2 || ((v ^ old) & ~3);
	else if (tx_register(reg))
		chip.forbidden++;
	for (i = 0; i < 2; i++) {	/* bias, modulation */
		u16 at = i ? 0x148 : 0x138;
		u32 now = (chip.reg[at + 4] & 3) == 2 ? chip.reg[at] | chip.reg[at + 1] << 8 :
			  chip.reg[at + 4] & 1 ? chip.loop_current : 0;

		if (chip.stuck_current)
			now = 0x55;
		chip.reg[at + 6] = now;
		chip.reg[at + 7] = (chip.reg[at + 7] & 0xf0) | (now >> 8 & 0xf);
	}
}

static void put(u16 reg, u8 v)
{
	u8 old;

	CHECK(reg < sizeof(chip.reg));
	old = chip.reg[reg];
	chip.changed[reg] |= chip.reg[reg] ^ v;
	chip.reg[reg] = v;
	chip.hits[reg]++;
	chip.writes++;
	chip.write_seq++;
	if (chip.is70)
		put70(reg, old, v);
	if (reg == 0x159 && (v & 0x10))
		sample();
	if (reg == 0x229 && (v & 1)) {
		CHECK(chip.hits[0x24c] && chip.hits[0x25c]);	/* set points first */
		if (!chip.loop_on_at)
			chip.loop_on_at = chip.write_seq;
	}
	/* resets, set points, limits, loop on: never while light can get out */
	if (!pin_off && !((reg == 0x229 && !(v & 1)) || reg < 0x138 || (reg >= 0x138 && reg < 0x150) ||
			  reg == 0x159 || reg == 0x169 || (reg >= 0x200 && reg < 0x210)))
		chip.bright = true;
	if (reg == 0x138 || reg == 0x139)
		chip.max_dac = max(chip.max_dac, (chip.reg[0x139] & 0xf) << 8 | chip.reg[0x138]);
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
		chip.reg[0x209] = mon_high ? 0x80 : 0x40;
		if (mon_high > 0)
			mon_high--;
		chip.reg[0x20b] &= 0x7f;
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
	TRACE("r %03x %d\n", reg, m[1].len);
	return n;
}

int i2c_master_send(const struct i2c_client *c, const u8 *buf, int len)
{
	int i;

	(void)c;
	if (bus_dead())
		return -EIO;
	TRACE("w %03x", buf[0] << 8 | buf[1]);
	for (i = 2; i < len; i++)
		TRACE(" %02x", buf[i]);
	TRACE("\n");
	for (i = 2; i < len; i++)
		put((buf[0] << 8 | buf[1]) + i - 2, buf[i]);
	return len;
}

/* pin 16 as an output, high or low, or an input when the board is unknown */
u32 readl(const void *addr)
{
	switch ((uintptr_t)addr) {
	case 0x1fbf0220: return 1;
	case 0x1fbf0214: return BIT(16);
	case 0x1fbf0204: return pin_off ? BIT(16) : 0;
	}
	CHECK(!"a GPIO register nobody knows");
	return 0;
}
bool of_machine_is_compatible(const char *c) { return rh821gwv && !strcmp(c, "richerlink,rh821gwv-dg"); }
struct i2c_client *of_find_i2c_device_by_node(struct device_node *np) { (void)np; return &client; }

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
	chip.adc.bg1v76 = 322;
	chip.adc.bg0v875 = 160;
	chip.adc.temp = 254;
	chip.adc.vcc = 302;
	warned = 0;
	nacts = 0;
	while (nmem)
		free(mem[--nmem]);
	have_cal = true;
	pin_off = true;
	rh821gwv = true;
	memset(blob, 0xff, sizeof(blob));
	word(0x00, 0x04500580);
	word(0x04, 0x02340123);
	word(0x0c, 0x22330000);
	word(0x20, 0x00280018);
	word(0x40, 180U << 16 | 20000);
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
#ifdef EN7571_ALLOW_LASER_TRANSMIT
	/* the build that can send never touches one, whatever it is given */
	laser_unlock = true;
	fresh("EN7570");
	chip.reg[0x15c] = 1;
	word(0x94, 0x07050700);
	CHECK(probe() == -ENODEV && !chip.writes);
	laser_unlock = false;
#endif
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

#ifndef EN7571_ALLOW_LASER_TRANSMIT
/* --- EN7570 ------------------------------------------------------------------- */
/* as the stock firmware leaves it: currents set, both power loops running */
static void fresh70(const char *name)
{
	fresh(name);
	chip.is70 = true;
	chip.loop_current = 0x3ff;
	chip.reg[0x15c] = 1;
	chip.reg[0x138] = 0x68; chip.reg[0x139] = 0x01; chip.reg[0x13c] = 0x05;
	chip.reg[0x148] = 0x80; chip.reg[0x149] = 0x04; chip.reg[0x14c] = 0x05;
	chip.reg[0x13e] = 0xff; chip.reg[0x13f] = 0x03;
	chip.reg[0x14e] = 0xff; chip.reg[0x14f] = 0x03;
	memset(blob, 0xff, sizeof(blob));
	word(0x20, 0x28);
	word(0x24, 0x18);
	word(0x50, 40000U << 16 | 20000);
	word(0x54, 10000U << 16 | 5000);
	word(0x58, 1000U << 16 | 600);
	word(0x94, EN7570_MAGIC_GPON);
}

static bool dark70(void)
{
	return !chip.reg[0x138] && !chip.reg[0x139] && !chip.reg[0x148] && !chip.reg[0x149] &&
	       (chip.reg[0x13c] & 3) == 2 && (chip.reg[0x14c] & 3) == 2 &&
	       !chip.reg[0x13e] && !(chip.reg[0x13f] & 0xf) && !chip.reg[0x14e] && !(chip.reg[0x14f] & 0xf);
}

/* only bits the lists name were changed, and the transmitter only to "off" */
static void clean70(void)
{
	unsigned int r, i;

	CHECK(!chip.forbidden && !warned);
	for (r = 0; r < sizeof(chip.reg); r++) {
		u8 mask = 0;

		if (tx_register(r) || !chip.hits[r])
			continue;
		for (i = 0; i < ARRAY_SIZE(en7571_rx_fields); i++)
			if (en7571_rx_fields[i].reg == r)
				mask = en7571_rx_fields[i].mask;
		CHECK(mask && !(chip.changed[r] & ~mask));
	}
}

static void test_en7570_maths(void)
{
	u32 cal[EN7571_CAL_WORDS], nw, r, v;
	s32 mv;
	u8 los, sd;
	int m, n = 0;

	fresh70("EN7570: maths");
	/* every value in the chip's registers; above them the two that are ever let through */
	for (r = 0; r <= 0xffff; r++)
		for (m = 0; m < 256; m++)
			for (v = 0; v < (r < sizeof(chip.reg) ? 256 : 3); v++)
				n += en7570_off_write_ok(r, m, v);
	CHECK(n == 6);			/* a seventh is a decision */
	en7571_cal_parse(cal, blob, sizeof(blob));
	CHECK(en7570_cal_ok(cal) && !en7571_cal_ok(cal));
	cal[0x94 / 4] = EN7571_MAGIC_GPON;
	CHECK(!en7570_cal_ok(cal));
	cal[0x94 / 4] = 0xa7050700;	/* stock gives up on it too */
	CHECK(!en7570_cal_ok(cal));
	/* 495.8 - 327.5 * 1.4 = 37.3, and 5 less */
	CHECK(en7570_chip_mc(cal, 1400000) == 37300 && en7570_bosa_mc(cal, 37300) == 32300);
	cal[0x80 / 4] = 3300U << 16 | 4970;
	cal[0x84 / 4] = 100U << 16 | 8;
	CHECK(en7570_chip_mc(cal, 1400000) == 35000 && en7570_bosa_mc(cal, 35000) == 27000);
	en7570_los_thresholds(cal, &los, &sd);
	CHECK(los == 0x18 && sd == 0x28);
	cal[0x24 / 4] = EN7571_CAL_UNSET;
	en7570_los_thresholds(cal, &los, &sd);
	CHECK(los == 0x20 && sd == 0x30);
	/* lines, then the parabola: both go through the three points */
	CHECK(en7570_rx_power_nw(cal, 2800, &nw) && nw == 55000);
	cal[0x5c / 4] = 1;
	CHECK(!en7571_rx_power_nw(cal, 2800, &nw));
	CHECK(en7570_rx_power_nw(cal, 600, &nw) && nw == 10000);
	CHECK(en7570_rx_power_nw(cal, 5000, &nw) && nw == 100000);
	CHECK(en7570_rx_power_nw(cal, 20000, &nw) && nw == 400000);
	CHECK(en7570_rx_power_nw(cal, 256 * 1023, &nw) && nw <= 6553500);
	/* photodiode: 35 V at 25 degC on 30 V + 0.09375 V a code */
	CHECK(en7570_apd_code(cal, 25000, &mv) == 53 && mv == 35000);
	cal[0x30 / 4] = 100;
	cal[0x34 / 4] = 2900;
	CHECK(en7570_apd_code(cal, 25000, &mv) == 60);
	cal[0x34 / 4] = 3600;		/* code 0 is above what is wanted */
	CHECK(en7570_apd_code(cal, 25000, &mv) == -ERANGE);
	cal[0x34 / 4] = 1000;		/* too far up */
	CHECK(en7570_apd_code(cal, 25000, &mv) == -ERANGE);
	cal[0x30 / 4] = 0;
	CHECK(en7570_apd_code(cal, 25000, &mv) == -EINVAL);
	cal[0x30 / 4] = 300U << 16 | 360;
	cal[0x34 / 4] = 420U << 16 | 456;
	CHECK(en7570_apd_code(cal, 35000, &mv) == en7571_apd_code(cal, 35000, &mv) && mv == 36000);
}

static void test_en7570(void)
{
	struct optical_frontend_telemetry t = {};
	struct optical_frontend_state s = {};
	static char buf[4096];
	int w;

	fresh70("EN7570: after the stock firmware");
	CHECK(!probe());
	CHECK(dark70() && chip.writes == 6);
	CHECK(!fe.ops->get_state(&fe, &s) && s.present && !s.ready && !s.tx_enabled);
	CHECK(status_show(&client.dev, NULL, buf) > 0 && strstr(buf, "chip=EN7570\ntested=0\n") &&
	      !strstr(buf, "tx_light"));
	CHECK(say(rx_start_store, "1") == -EAGAIN);
	CHECK(!say(ddm_start_store, "1") && !say(rx_start_store, "1"));
	CHECK((chip.reg[0x31] & 1) && (chip.reg[0x32] & 0x20) && (chip.reg[0x16] & 7) == 5);
	CHECK((chip.reg[0x11f] & 0x7f) == 0x18 && (chip.reg[0x11e] & 0x7f) == 0x28);
	CHECK(!chip.hits[0x46] && !chip.hits[0x203]);	/* not on this chip */
	chip.light = 5000;
	CHECK(!fe.ops->get_telemetry(&fe, &t) && (t.valid & OPTICAL_FRONTEND_TELEMETRY_F_RX_POWER));
	CHECK(t.rx_power_nw > 95000 && t.rx_power_nw < 105000);
	CHECK(t.voltage_uv > 3200000 && t.voltage_uv < 3400000 && !t.bias_ua);
	CHECK(t.temperature_mc > 20000 && t.temperature_mc < 50000);
	CHECK(!(t.valid & OPTICAL_FRONTEND_TELEMETRY_F_TX_POWER));
	w = chip.writes;
	CHECK(fe.ops->tx_enable(&fe, true) == -EPERM && fe.ops->tx_rearm(&fe) == -EPERM && chip.writes == w);
	drv()->apd_work.fn(&drv()->apd_work.work);
	CHECK(drv()->rx_on && dark70());

	cur = "EN7570: the chip restarted by itself";
	chip.reg[0x13c] = chip.reg[0x14c] = 0x05;
	chip.reg[0x13e] = chip.reg[0x14e] = 0xff;
	drv()->apd_work.fn(&drv()->apd_work.work);
	CHECK(!drv()->rx_on && !(chip.reg[0x31] & 1) && dark70());
	CHECK(!say(ddm_start_store, "1") && !say(rx_start_store, "1"));
	remove_drv();
	CHECK(!(chip.reg[0x31] & 1) && !chip.reg[0x30] && dark70());
	clean70();

	fresh70("EN7570: after a power cut");
	memset(chip.reg + 0x138, 0, 0x18);
	CHECK(!probe() && dark70() && !say(ddm_start_store, "1") && !say(rx_start_store, "1"));
	remove_drv();
	clean70();

	fresh70("EN7570: a current that stays");
	chip.stuck_current = true;
	CHECK(probe() == -EBUSY && chip.writes == 6);
	clean70();

	fresh70("EN7570: an EN7571's calibration");
	word(0x94, EN7571_MAGIC_XPON);
	CHECK(!probe() && !say(ddm_start_store, "1") && say(rx_start_store, "1") == -ENODATA);
	CHECK(!chip.hits[0x31] && dark70());
	remove_drv();
	clean70();

	/* nothing but "off" passes the gate, and none of it on an EN7571 */
	fresh70("EN7570: gate");
	CHECK(!probe());
	w = chip.writes;
	drv()->open = 0xff;
	CHECK(en7571_update(drv(), 0x138, 0xff, 1) == -EPERM && en7571_update(drv(), 0x13c, 0x03, 0x01) == -EPERM);
	CHECK(en7571_update(drv(), 0x13c, 0x01, 0x01) == -EPERM && en7571_update(drv(), 0x300, 0x07, 0x01) == -EPERM);
	CHECK(warned == 4 && chip.writes == w);
	remove_drv();
	fresh("EN7571: gate");
	CHECK(!probe());
	CHECK(en7571_update(drv(), 0x138, 0xff, 0) == -EPERM && en7571_update(drv(), 0x13c, 0x03, 0x02) == -EPERM);
	CHECK(!chip.writes);
	remove_drv();
	warned = 0;
}

static void test_en7570_noise(void)
{
	unsigned int i, n, started = 0;
	u32 x = 7;

	/* the bus dies for good after n transfers */
	for (n = 1; n < 500; n++) {
		fresh70("EN7570: bus dies");
		chip.fail_after = n;
		if (!probe()) {
			if (!say(ddm_start_store, "1"))
				say(rx_start_store, "1");
			chip.fail_after = 0;
			remove_drv();
			CHECK(dark70());
		}
		clean70();
	}
	/* whatever the calibration holds, as long as its mark is right */
	for (n = 0; n < 20000; n++) {
		fresh70("EN7570: noise for a calibration");
		for (i = 0; i < sizeof(blob); i++)
			blob[i] = (x = x * 1103515245 + 12345) >> 16;
		if (n & 1) {		/* and one that gets further */
			word(0x10, x >> 8 & 15);
			word(0x14, x >> 12 & 15);
			word(0x18, 3000 + (x >> 4 & 0x3ff));
			word(0x30, EN7571_CAL_UNSET);
			word(0x34, EN7571_CAL_UNSET);
			word(0x80, EN7571_CAL_UNSET);
			word(0x84, EN7571_CAL_UNSET);
		}
		word(0x94, EN7570_MAGIC_GPON);
		chip.light = x >> 16;
		CHECK(!probe());
		if (!say(ddm_start_store, "1") && !say(rx_start_store, "1")) {
			struct optical_frontend_telemetry t = {};

			started++;
			CHECK(chip.reg[0x30] < 0xc0);
			CHECK(!fe.ops->get_telemetry(&fe, &t));
		} else {
			CHECK(!chip.hits[0x31] || !(chip.reg[0x31] & 1));
		}
		CHECK(dark70());
		remove_drv();
		clean70();
	}
	CHECK(started > 5000);
}

/* For gpon/tools/en7570_emu.py: the registers and the readings we end up with. */
static int show_en7570(char **a)
{
	struct optical_frontend_telemetry t = {};
	FILE *f = fopen(a[0], "rb");
	unsigned int i;
	int ret;

	fresh70("");
	if (!f || fread(blob, 1, sizeof(blob), f) != sizeof(blob))
		return 2;
	fclose(f);
	chip.adc.bg1v76 = atoi(a[1]);
	chip.adc.bg0v875 = atoi(a[2]);
	chip.adc.temp = atoi(a[3]);
	chip.adc.vcc = atoi(a[4]);
	chip.vref = atoi(a[5]);
	chip.light = atoi(a[6]);
	ret = probe() ?: say(ddm_start_store, "1") ?: say(rx_start_store, "1");
	if (ret) {
		printf("%d\n", ret);
		return 1;
	}
	fe.ops->get_telemetry(&fe, &t);
	for (i = 0; i < sizeof(chip.reg); i++)
		printf("%02x", chip.reg[i]);
	printf(" %d %d %u %u\n", t.temperature_mc, drv()->apd_mv, t.rx_power_nw, t.voltage_uv);
	return 0;
}
#endif

#ifdef EN7571_ALLOW_LASER_TRANSMIT
static const struct onu_optics_ops *ops = &g2425g_en7571_optics;

static bool tx_written(void)
{
	return chip.hits[0x24c] || chip.hits[0x229] || chip.hits[0x300] || chip.hits[0x15d] ||
	       chip.hits[0x138] || chip.hits[0x148] || chip.hits[0x228];
}

static u32 ibias(void) { return (chip.reg[0x139] & 0xf) << 8 | chip.reg[0x138]; }
static u32 imod(void) { return (chip.reg[0x149] & 0xf) << 8 | chip.reg[0x148]; }
static void pav(u32 v) { chip.reg[0x2a4] = v; chip.reg[0x2a5] = v >> 8; }

static void refused(const char *name, int err)
{
	struct onu_optics_ddm d;

	CHECK(!probe());
	CHECK(drv()->setup && ops->tx_ready(drv()) == -ENODEV);
	CHECK(ops->soft_tx_disable(drv(), false) == err);
	CHECK(!(chip.reg[0x229] & 1) && !chip.loop_on_at);
	CHECK(!ops->read_ddm(drv(), &d) && d.soft_tx_disable);
	CHECK(fe.ops->tx_enable(&fe, true) == -EPERM && fe.ops->tx_rearm(&fe) == -EPERM);
	remove_drv();
	(void)name;
}

static void test_tx_locks(void)
{
	fresh("laser locked");
	laser_unlock = false;
	refused(cur, -EPERM);
	CHECK(!tx_written());

	laser_unlock = true;
	fresh("unlocked, unknown board");
	rh821gwv = false;
	refused(cur, -EPERM);
	CHECK(!tx_written());

	fresh("unlocked, the pin does not hold it off");
	pin_off = false;
	refused(cur, -EPERM);
	CHECK(!tx_written());

	fresh("unlocked, no laser calibration");
	word(0x00, EN7571_CAL_UNSET);
	refused(cur, -ENODATA);

	fresh("unlocked, another loop mode");
	word(0x90, 1);
	refused(cur, -EOPNOTSUPP);
	laser_unlock = false;
}

static void test_tx_run(void)
{
	struct onu_optics_ddm d;
	struct device *dev = NULL;
	u32 start, prev;
	int i;

	laser_unlock = true;
	fresh("laser on and off");
	chip.reg[0x101] = 0;
	CHECK(!probe());
	client.dev.driver = &en7571_driver.driver;
	CHECK(ops->get(NULL, &dev) == drv() && dev == &client.dev);
	CHECK(!ops->tx_ready(drv()) && !chip.loop_on_at);
	CHECK(chip.reg[0x24c] == 0x50 && chip.reg[0x24d] == 0x04 && chip.reg[0x24e] == 0x80 && chip.reg[0x24f] == 0x05);
	CHECK(chip.reg[0x25c] == 0x34 && chip.reg[0x25d] == 0x02 && chip.reg[0x25e] == 0x23 && chip.reg[0x25f] == 0x01);
	CHECK(chip.reg[0x009] == 0x22 && chip.reg[0x00a] == 0x33 && chip.reg[0x008] == 0x70);

	CHECK(!ops->soft_tx_disable(drv(), false));
	CHECK((chip.reg[0x229] & 1) && (chip.reg[0x13c] & 3) == 2 && (chip.reg[0x14c] & 3) == 2);
	/* (2 * 1104 - 1408) * 0.02198 / 2 / 0.02442 */
	CHECK(ibias() == 360 && imod() == 0x580);
	pin_off = false;
	CHECK(!ops->released(drv()));
	CHECK(!ops->read_ddm(drv(), &d) && !d.soft_tx_disable && !d.tx_disable_pin && !d.tx_fault);
	/* diode at 0x400 like in the dark: no light */
	CHECK(d.tx_power_uw == 0);

	cur = "power loop";
	start = ibias();
	pav(0x100);			/* too little light, but not in O5 */
	for (i = 0; i < 5; i++)
		ops->track(drv(), false);
	CHECK(ibias() == start);
	chip.max_dac = 0;
	for (i = 0; i < 400; i++) {
		prev = ibias();
		ops->track(drv(), true);
		CHECK(ibias() <= prev + 5);
	}
	/* 1.6 x 1104 = 1766 average at most, modulation at most 1.25 x */
	CHECK(ibias() > start && ibias() * 2442 / 2198 + imod() / 2 <= 1770 && imod() <= 0x580 * 5 / 4);
	CHECK(chip.max_dac <= (int)ibias() + 40);
	pav(0x500);			/* too much */
	for (i = 0; i < 600; i++)
		ops->track(drv(), true);
	CHECK(ibias() >= 0x80 && ibias() <= 0x85);
	pav(0);				/* no reading at all: hands off */
	prev = ibias();
	for (i = 0; i < 20; i++)
		ops->track(drv(), true);
	CHECK(ibias() == prev);
	/* a plant: power follows the current */
	for (i = 0; i < 600; i++) {
		pav(ibias() * 3 / 2);
		ops->track(drv(), true);
	}
	CHECK(abs((int)(ibias() * 3 / 2) - 0x234) <= 0x12);
	CHECK(!chip.bright);

	cur = "laser off";
	pin_off = true;
	CHECK(!ops->soft_tx_disable(drv(), true));
	CHECK(!(chip.reg[0x229] & 1) && !(chip.reg[0x13c] & 3) && !(chip.reg[0x14c] & 3));
	CHECK(!ops->read_ddm(drv(), &d) && d.soft_tx_disable && d.tx_disable_pin);
	cur = "light while the pin holds the laser off";
	mon_high = 1;		/* one bad sample is asked again */
	CHECK(!ops->read_ddm(drv(), &d) && d.tx_power_uw == 0 && !mon_high);
	mon_high = -1;		/* light that stays is reported */
	CHECK(!ops->read_ddm(drv(), &d) && d.tx_power_uw > 50);
	mon_high = 0;
	/* and again: starts from the unit's own current, not from the last one */
	CHECK(!ops->soft_tx_disable(drv(), false) && ibias() == start);
	pin_off = false;
	mon_high = 1;		/* with the pin let go one sample counts */
	CHECK(!ops->read_ddm(drv(), &d) && d.tx_power_uw > 50 && !mon_high);
	CHECK(ops->soft_tx_disable(drv(), false) == -EPERM);
	pin_off = true;
	remove_drv();
	CHECK(!(chip.reg[0x229] & 1));
	laser_unlock = false;
}

static void test_tx_bus_errors(void)
{
	struct onu_optics_ddm d;
	int n, i, ret;

	laser_unlock = true;
	for (n = 1; n < 1500; n++) {
		fresh("bus dies, laser build");
		CHECK(!probe());
		chip.fail_after = n % 60 + 1;
		ret = ops->soft_tx_disable(drv(), false);
		CHECK(!ret == en7571_tx_is_on(drv()->tx));
		for (i = 0; i < n / 60; i++) {
			ops->track(drv(), true);
			ops->read_ddm(drv(), &d);
		}
		chip.fail_after = 0;
		remove_drv();
		CHECK(!(chip.reg[0x229] & 1));
	}
	for (n = 1; n < 900; n++) {
		fresh("bus dies at the set-up");
		chip.fail_after = n;
		if (probe())
			continue;
		CHECK(drv()->setup ? ops->soft_tx_disable(drv(), false) : 1);
		chip.fail_after = 0;
		remove_drv();
	}
	laser_unlock = false;
}
#endif

/*
 * What an EN7571 gets, transfer by transfer. tests/expected holds the output
 * of the driver of 2026-12-25, the one that runs on a live line: a
 * change for another chip must not change a byte of it.
 */
#define STEP(name) do { cur = name; printf("# %s\n", name); } while (0)

static void trace_readings(void)
{
	struct optical_frontend_telemetry t = {};
	struct optical_frontend_state s = {};
	static char buf[4096];

	fe.ops->get_state(&fe, &s);
	printf("state valid=%x ready=%d los=%d fault=%d on=%d\n", (unsigned)s.valid, s.ready, s.rx_los, s.tx_fault, s.tx_enabled);
	fe.ops->get_telemetry(&fe, &t);
	printf("telemetry valid=%x %d mdegC %u uV %u uA %u nW\n", (unsigned)t.valid, t.temperature_mc,
	       t.voltage_uv, t.bias_ua, t.rx_power_nw);
	status_show(&client.dev, NULL, buf);
	printf("%s", buf);
}

static void trace(void)
{
#ifdef EN7571_ALLOW_LASER_TRANSMIT
	const struct onu_optics_ops *o = &g2425g_en7571_optics;
	struct onu_optics_ddm d;
	int i, k;

	laser_unlock = true;
#endif
	fresh("");
	tracing = true;
	STEP("load");
	chip.light = 5000;
	printf("= %d\n", probe());
	trace_readings();
#ifndef EN7571_ALLOW_LASER_TRANSMIT
	STEP("ddm_start");
	printf("= %d\n", say(ddm_start_store, "1"));
	trace_readings();
	STEP("rx_start");
	printf("= %d\n", say(rx_start_store, "1"));
	trace_readings();
	STEP("once a minute");
	drv()->apd_work.fn(&drv()->apd_work.work);
	STEP("rx_start off and on");
	printf("= %d %d\n", say(rx_start_store, "0"), say(rx_start_store, "1"));
#else
	for (k = 0; k < 2; k++) {
		STEP("laser on");
		printf("= %d\n", o->soft_tx_disable(drv(), false));
		pin_off = false;
		printf("= %d\n", o->released(drv()));
		STEP("32 seconds in O5");
		for (i = 0; i < 32; i++) {
			chip.reg[0x2a4] = ibias() * 3 / 2;
			chip.reg[0x2a5] = ibias() * 3 / 2 >> 8;
			o->track(drv(), true);
			o->read_ddm(drv(), &d);
			printf("ddm %d mdegC %u uV %u uA tx %u uW rx %u nW fault=%d los=%d\n", d.temperature_mc,
			       d.voltage_uv, d.bias_ua, d.tx_power_uw, d.rx_power_nw, d.tx_fault, d.rx_los);
		}
		STEP("laser off");
		pin_off = true;
		printf("= %d\n", o->soft_tx_disable(drv(), true));
	}
	STEP("once a minute");
	drv()->apd_work.fn(&drv()->apd_work.work);
#endif
	STEP("unload");
	remove_drv();
	STEP("after a start of the stock firmware");
	tracing = false;
	fresh(cur);
	tracing = true;
	chip.reg[0x13e] = 0x80;
	printf("= %d\n", probe());
#ifndef EN7571_ALLOW_LASER_TRANSMIT
	printf("= %d %d\n", say(ddm_start_store, "1"), say(rx_start_store, "1"));
#endif
	remove_drv();
	tracing = false;
}

int main(int argc, char **argv)
{
	if (argc > 1 && !strcmp(argv[1], "--trace")) {
		trace();
		return failures != 0;
	}
#ifndef EN7571_ALLOW_LASER_TRANSMIT
	if (argc == 9 && !strcmp(argv[1], "--en7570"))
		return show_en7570(argv + 2);
#endif
	test_other_chips();
#ifndef EN7571_ALLOW_LASER_TRANSMIT
	test_list();
	test_maths();
	test_en7570_maths();
	test_en7570();
	test_en7570_noise();
	test_rx();
	test_refusals();
	test_bus_errors();
#else
	test_tx_locks();
	test_tx_run();
	test_tx_bus_errors();
#endif
	fresh("");		/* frees the last one */
	printf("en7571 (" EN7571_BUILD " build): %d checks, %d failed\n", checks, failures);
	return failures != 0;
}
