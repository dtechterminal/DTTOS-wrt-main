// SPDX-License-Identifier: GPL-2.0-only
/*
 * bosa-rx.ko, the part every optics chip shares: which chip answers at 0x51,
 * its laser held off, the SFF-8472 readings, and the optical_frontend the PON
 * PHY and MAC drivers read them through. RECEIVE-ONLY (g2425g_rx_only.h).
 *
 * g2425g-gpon loads it only after ux3320.ko found no UX3320 in the same
 * device-tree node; it never takes a UX3320 itself. bosa_rx_write() is the one
 * write path: the page register, "soft TX disable on", a MACOM chip's access
 * code, and what the chip's own write_ok() lists. A chip nobody here knows gets
 * only page selects.
 */
#include <linux/delay.h>
#include <linux/i2c.h>
#include <linux/module.h>
#include <linux/mtd/mtd.h>
#include <linux/mutex.h>
#include <linux/optical_frontend.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/unaligned.h>

#include "g2425g_rx_only.h"
#include "bosa-rx.h"
#include "g2425g_gn25.h"

static char *chip;
module_param(chip, charp, 0444);
MODULE_PARM_DESC(chip, "treat the chip as this one (gn25l98, gn28l95, m02180, m02181c) when its ID is not known");

static bool startup_key;
module_param(startup_key, bool, 0444);
MODULE_PARM_DESC(startup_key, "also take the chip out of its safe mode; the laser stays held off");

static const struct bosa_rx_chip ux3361 = {
	.name = "UX3361", .vendor = "Xiamen UX", .level = BOSA_LEVEL_NONE,
};

static const struct bosa_rx_chip unknown = {
	.name = "unknown", .vendor = "unknown", .level = BOSA_LEVEL_NONE,
};

/* the chips the factory's mark or the chip= option can name */
static const struct { const char *mark; const struct bosa_rx_chip *chip; } bosa_rx_known[] = {
	{ "bosa_gn25l98", &bosa_rx_gn25l98 },
	{ "bosa_gn28l95", &bosa_rx_gn28l95 },
	{ "bosa_m02181c", bosa_rx_m02181c },
	{ "bosa_m02180", bosa_rx_m02180 },
};

static bool bosa_rx_page_ok(u8 page)
{
	switch (page) {
	case 0: case 2 ... 6: case 0x80 ... 0x82: case 0xff:
		return true;
	}
	return false;
}

int bosa_rx_write(struct bosa_rx *b, u8 reg, u8 val)
{
	u8 buf[] = { reg, val };
	struct i2c_msg msg = { .addr = b->addr, .len = sizeof(buf), .buf = buf };
	bool ok;
	int ret;

	if (reg == BOSA_PAGE_SELECT)
		ok = bosa_rx_page_ok(val) || val == b->bank_at_probe;
	else if (reg == BOSA_STATUS)
		ok = val == BOSA_ST_SOFT_TX_DISABLE && b->chip && b->chip->level > BOSA_LEVEL_NONE;
	else if (reg >= BOSA_CODE && reg < BOSA_CODE + BOSA_CODE_LEN)
		ok = b->code && val == b->code[reg - BOSA_CODE];
	else
		ok = reg >= BOSA_UPPER && b->chip && b->chip->write_ok &&
		     b->chip->write_ok(b, reg, val);
	if (WARN_ON_ONCE(!ok))
		return -EPERM;

	ret = i2c_transfer(b->client->adapter, &msg, 1);
	ret = ret == 1 ? 0 : ret < 0 ? ret : -EIO;
	if (reg == BOSA_PAGE_SELECT)
		b->bank = ret ? -1 : val;
	else
		b->writes++;
	return ret;
}

int bosa_rx_read(struct bosa_rx *b, u8 reg, void *data, u16 len)
{
	struct i2c_msg msgs[] = {
		{ .addr = b->addr, .len = 1, .buf = &reg },
		{ .addr = b->addr, .flags = I2C_M_RD, .len = len, .buf = data },
	};
	int ret = i2c_transfer(b->client->adapter, msgs, ARRAY_SIZE(msgs));

	return ret == ARRAY_SIZE(msgs) ? 0 : ret < 0 ? ret : -EIO;
}

int bosa_rx_bank(struct bosa_rx *b, u8 bank)
{
	return b->bank == bank ? 0 : bosa_rx_write(b, BOSA_PAGE_SELECT, bank);
}

struct bosa_ddm {
	int temperature_mc;
	u32 voltage_uv, bias_ua, tx_nw, rx_nw;
	u8 status;
};

/*
 * The readings; the lower page needs no page select. A soft TX disable that is
 * gone (the chip restarted) is put back first, so what is returned is the
 * state after that.
 */
static int bosa_rx_ddm(struct bosa_rx *b, struct bosa_ddm *d)
{
	u8 r[BOSA_DDM_LEN];
	int ret = bosa_rx_read(b, BOSA_DDM, r, sizeof(r));

	if (!ret && b->chip->level > BOSA_LEVEL_NONE &&
	    !(r[BOSA_STATUS - BOSA_DDM] & BOSA_ST_SOFT_TX_DISABLE)) {
		dev_warn_ratelimited(&b->client->dev, "soft TX disable was off: switched on again\n");
		ret = bosa_rx_write(b, BOSA_STATUS, BOSA_ST_SOFT_TX_DISABLE);
		if (!ret)
			ret = bosa_rx_read(b, BOSA_DDM, r, sizeof(r));
	}
	if (ret)
		return ret;
	d->temperature_mc = (s16)get_unaligned_be16(r) * 1000 / 256;
	d->voltage_uv = get_unaligned_be16(r + 2) * 100;
	d->bias_ua = get_unaligned_be16(r + 4) * 2;
	d->tx_nw = get_unaligned_be16(r + 6) * 100;
	d->rx_nw = get_unaligned_be16(r + 8) * 100;
	d->status = r[BOSA_STATUS - BOSA_DDM];
	return 0;
}

/* held off by the chip and, where the readings count, no current and no light */
static bool bosa_rx_dark(const struct bosa_ddm *d)
{
	if (!(d->status & BOSA_ST_SOFT_TX_DISABLE))
		return false;
	return d->status & BOSA_ST_NOT_READY ||
	       (d->bias_ua <= BOSA_DARK_BIAS_UA && d->tx_nw <= BOSA_DARK_TX_NW);
}

static int bosa_rx_flash_read(struct mtd_info *mtd, loff_t at, size_t len, void *buf)
{
	size_t got = 0;
	int ret = mtd_read(mtd, at, len, &got, buf);

	if (mtd_is_bitflip(ret))
		ret = 0;
	return ret ?: got == len ? 0 : -EIO;
}

/* this unit's own record for its chip, from the "bosa" partition; never logged */
static void bosa_rx_read_record(struct bosa_rx *b)
{
	const struct bosa_rx_chip *c = b->chip;
	struct mtd_info *mtd;

	b->record = "none";
	if (!c->rec_len)
		return;
	b->record = "missing";
	mtd = get_mtd_device_nm("bosa");
	if (IS_ERR(mtd))
		return;
	if (bosa_rx_flash_read(mtd, 0, c->rec_len, b->rec))
		b->record = "unreadable";
	else if (get_unaligned_le16(b->rec) != BOSA_RECORD_HEAD)
		b->record = "missing";
	else if (get_unaligned_le16(b->rec + c->rec_crc_at) != g2425g_bosa_crc16(b->rec, c->rec_crc_over))
		b->record = "bad-checksum";
	else
		b->record = "valid";
	put_mtd_device(mtd);
	b->rec_ok = !strcmp(b->record, "valid");
	if (!b->rec_ok)
		memset(b->rec, 0, sizeof(b->rec));
}

/* the chip whose driver Nokia names somewhere in the "bosa" partition, if any */
static const struct bosa_rx_chip *bosa_rx_factory_mark(void)
{
	const struct bosa_rx_chip *found = NULL;
	struct mtd_info *mtd = get_mtd_device_nm("bosa");
	const size_t step = 1024, longest = 12;
	size_t at, len, end, n;
	unsigned int i, k;
	u8 *buf;

	if (IS_ERR(mtd))
		return NULL;
	buf = kzalloc(step + longest, GFP_KERNEL);
	end = min_t(u64, mtd->size, 128 * 1024);
	for (at = 0; buf && !found && at < end; at += step) {
		len = min_t(size_t, step + longest, end - at);
		if (bosa_rx_flash_read(mtd, at, len, buf))
			break;
		for (i = 0; !found && i < len; i++)
			for (k = 0; buf[i] == 'b' && k < ARRAY_SIZE(bosa_rx_known); k++) {
				n = strlen(bosa_rx_known[k].mark);
				if (i + n <= len && !memcmp(buf + i, bosa_rx_known[k].mark, n))
					found = bosa_rx_known[k].chip;
			}
	}
	kfree_sensitive(buf);
	put_mtd_device(mtd);
	return found;
}

/* the registers in which one chip or another has its name; reads only */
static int bosa_rx_read_ids(struct bosa_rx *b)
{
	struct bosa_rx_ids *id = &b->ids;
	u8 page, two[16], zero[16], first[sizeof(id->name)];
	int ret = bosa_rx_bank(b, 3);

	if (!ret)
		ret = bosa_rx_read(b, 0xf5, id->ux, sizeof(id->ux));
	if (!ret)
		ret = bosa_rx_bank(b, 0xff);
	if (!ret)
		ret = bosa_rx_read(b, 0x80, id->name, sizeof(id->name));
	if (!ret)
		ret = bosa_rx_bank(b, 0x82);
	if (!ret)
		ret = bosa_rx_read(b, 0xa9, &id->macom, 1);
	if (!ret)
		ret = bosa_rx_bank(b, 0);
	if (!ret)
		ret = bosa_rx_read(b, 0xd0, zero, sizeof(zero));
	if (!ret)
		ret = bosa_rx_read(b, 0x80, first, sizeof(first));
	if (!ret)
		ret = bosa_rx_bank(b, 2);
	if (!ret)
		ret = bosa_rx_read(b, BOSA_PAGE_SELECT, &page, 1);
	if (!ret)
		ret = bosa_rx_read(b, 0xd0, two, sizeof(two));
	if (!ret)
		ret = bosa_rx_read(b, 0x98, &id->gn25l98_key, 1);
	if (ret)
		return ret;
	id->gn25 = two[1];
	id->banked = page == 2 && (memcmp(zero, two, sizeof(two)) ||
				    memcmp(first, id->name, sizeof(first)));
	return 0;
}

static bool bosa_rx_is_macom(const struct bosa_rx_chip *c)
{
	return c == bosa_rx_m02180 || c == bosa_rx_m02181c;
}

static int bosa_rx_identify(struct bosa_rx *b)
{
	const struct bosa_rx_chip *factory, *macom, *found = NULL;
	bool away, claimed_twice;
	const u8 *ux = b->ids.ux;
	unsigned int i;
	int ret = bosa_rx_read_ids(b);

	if (ret)
		return ret;
	/* the UX3320, named or blank, has its own driver: never touched here */
	if (!memcmp(ux, "UX3320", 6) || !memchr_inv(ux, 0xff, sizeof(b->ids.ux)))
		return -ENODEV;

	/* only a MACOM chip is ever at the other address */
	away = b->addr != b->client->addr;
	factory = bosa_rx_factory_mark();
	b->identified_by = "chip";
	if (!memcmp(ux, "UX336", 5))
		found = &ux3361;
	else if (!away)
		found = bosa_rx_semtech_identify(b);
	macom = bosa_rx_macom_named(b);
	if (IS_ERR(macom))
		return PTR_ERR(macom);
	/* bank 4 is a laser table in one family, commands in the other: no guess */
	claimed_twice = found && macom;
	if (claimed_twice) {
		found = factory == found || factory == macom ? factory : NULL;
		b->identified_by = "factory-mark";
	} else if (macom) {
		found = macom;
	}
	if (!found && !claimed_twice && factory &&
	    (bosa_rx_is_macom(factory) || (b->ids.banked && !away))) {
		found = factory;
		b->identified_by = "factory-mark";
	}
	for (i = 0; !found && !claimed_twice && chip && i < ARRAY_SIZE(bosa_rx_known); i++) {
		const struct bosa_rx_chip *c = bosa_rx_known[i].chip;

		if (!strcasecmp(chip, c->name) && (bosa_rx_is_macom(c) || (b->ids.banked && !away))) {
			found = c;
			b->identified_by = "option";
		}
	}
	if (bosa_rx_is_macom(found) || (!found && away)) {
		found = bosa_rx_macom_open(b, found);
		if (IS_ERR(found))
			return PTR_ERR(found);
	}
	b->chip = found;
	if (!b->chip) {
		b->chip = &unknown;
		b->identified_by = "none";
	}
	bosa_rx_read_record(b);
	return 0;
}

static int bosa_rx_set_mode(struct optical_frontend *frontend,
			    const struct optical_frontend_mode *mode)
{
	if (mode->protocol != OPTICAL_FRONTEND_PROTO_GPON ||
	    mode->tx_rate != 1244160000ULL || mode->rx_rate != 2488320000ULL ||
	    mode->flags != OPTICAL_FRONTEND_MODE_BURST_TX)
		return -EOPNOTSUPP;
	return 0;
}

static int bosa_rx_tx_enable(struct optical_frontend *frontend, bool enable)
{
	struct bosa_rx *b = optical_frontend_get_drvdata(frontend);

	return enable ? g2425g_tx_refused(&b->client->dev, "TX enable") : 0;
}

static int bosa_rx_tx_rearm(struct optical_frontend *frontend)
{
	struct bosa_rx *b = optical_frontend_get_drvdata(frontend);

	return g2425g_tx_refused(&b->client->dev, "TX rearm");
}

static int bosa_rx_get_state(struct optical_frontend *frontend,
			     struct optical_frontend_state *state)
{
	struct bosa_rx *b = optical_frontend_get_drvdata(frontend);
	struct bosa_ddm d;
	int ret;

	mutex_lock(&b->lock);
	ret = bosa_rx_ddm(b, &d);
	mutex_unlock(&b->lock);
	if (ret)
		return ret;
	state->valid = OPTICAL_FRONTEND_STATE_F_PRESENT | OPTICAL_FRONTEND_STATE_F_READY |
		       OPTICAL_FRONTEND_STATE_F_RX_LOS | OPTICAL_FRONTEND_STATE_F_TX_FAULT |
		       OPTICAL_FRONTEND_STATE_F_TX_ENABLED;
	state->present = true;
	state->ready = false;	/* never: nothing here can transmit */
	state->rx_los = !!(d.status & BOSA_ST_RX_LOS);
	state->tx_fault = !!(d.status & BOSA_ST_TX_FAULT);
	/* the monitor stops at once when this says true */
	state->tx_enabled = !bosa_rx_dark(&d);
	return 0;
}

static int bosa_rx_get_telemetry(struct optical_frontend *frontend,
				 struct optical_frontend_telemetry *t)
{
	struct bosa_rx *b = optical_frontend_get_drvdata(frontend);
	struct bosa_ddm d;
	int ret;

	mutex_lock(&b->lock);
	ret = bosa_rx_ddm(b, &d);
	mutex_unlock(&b->lock);
	if (ret)
		return ret;
	if (d.status & BOSA_ST_NOT_READY)
		return -EAGAIN;
	t->valid = OPTICAL_FRONTEND_TELEMETRY_F_TEMPERATURE | OPTICAL_FRONTEND_TELEMETRY_F_VOLTAGE |
		   OPTICAL_FRONTEND_TELEMETRY_F_BIAS | OPTICAL_FRONTEND_TELEMETRY_F_TX_POWER |
		   OPTICAL_FRONTEND_TELEMETRY_F_RX_POWER;
	t->temperature_mc = d.temperature_mc;
	t->voltage_uv = d.voltage_uv;
	t->bias_ua = d.bias_ua;
	t->tx_power_nw = d.tx_nw;
	t->rx_power_nw = d.rx_nw;
	return 0;
}

static const struct optical_frontend_desc bosa_rx_desc = {
	.name = "bosa-rx",
	.type = "lddla",
	.vendor_name = "see status",
	.part_number = "see status",
	.protocols = OPTICAL_FRONTEND_PROTO_GPON,
	.capabilities = OPTICAL_FRONTEND_CAP_TEMPERATURE | OPTICAL_FRONTEND_CAP_VOLTAGE |
		OPTICAL_FRONTEND_CAP_BIAS | OPTICAL_FRONTEND_CAP_TX_POWER |
		OPTICAL_FRONTEND_CAP_RX_POWER | OPTICAL_FRONTEND_CAP_TX_FAULT |
		OPTICAL_FRONTEND_CAP_RX_LOS | OPTICAL_FRONTEND_CAP_BURST_TX,
	.telemetry_cache_ms = 1000,
};

static const struct optical_frontend_ops bosa_rx_ops = {
	.set_mode = bosa_rx_set_mode,
	.tx_enable = bosa_rx_tx_enable,
	.tx_rearm = bosa_rx_tx_rearm,
	.get_state = bosa_rx_get_state,
	.get_telemetry = bosa_rx_get_telemetry,
};

static const char *const bosa_rx_levels[] = {
	[BOSA_LEVEL_NONE] = "none",
	[BOSA_LEVEL_READINGS] = "readings",
	[BOSA_LEVEL_RECEIVE] = "receive",
};

/*
 * The names the UX3320's status has, and what tells us about a chip we have
 * never met. No calibration value: this may be pasted into an issue.
 */
static ssize_t status_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct bosa_rx *b = i2c_get_clientdata(to_i2c_client(dev));
	const struct bosa_rx_ids *id = &b->ids;
	struct bosa_ddm d;
	int n, ret;

	n = sysfs_emit(buf,
		"driver=bosa-rx " G2425G_GPON_VERSION "\n"
		"build=" G2425G_GPON_BUILD "\n"
		"chip=%s\n"
		"chip_id=%s\n"
		"vendor=%s\n"
		"tested=%u\n"
		"level=%s\n"
		"identified_by=%s\n"
		"address=0x%02x\n"
		"code_sent=%u\n"
		"id_raw=b3f5:%8phN bff80:%8phN b2d1:%02x b82a9:%02x c0:%02x banked:%u\n",
		b->chip->name, b->chip->name, b->chip->vendor, b->chip->tested,
		bosa_rx_levels[b->chip->level], b->identified_by, b->addr, !!b->code,
		id->ux, id->name, id->gn25, id->macom, id->macom_addr, id->banked);
	if (b->chip->level == BOSA_LEVEL_NONE)
		return n;

	mutex_lock(&b->lock);
	ret = bosa_rx_ddm(b, &d);
	mutex_unlock(&b->lock);
	if (ret)
		return ret;
	return n + sysfs_emit_at(buf, n,
		"temperature_mc=%d\n"
		"voltage_uv=%u\n"
		"bias_ua=%u\n"
		"tx_power_nw=%u\n"
		"rx_power_nw=%u\n"
		"status=0x%02x\n"
		"data_not_ready=%u\n"
		"rx_los=%u\n"
		"tx_fault=%u\n"
		"soft_tx_disable=%u\n"
		"tx_disable_pin=%u\n"
		"tx_enabled=%u\n"
		"calibration_loaded=%u\n"
		"record=%s\n"
		"apd_set=%u\n"
		"eeprom=%u\n"
		"ready=%d\n"
		"startup_key=%u\n"
		"writes=%u\n"
		"differs=%s\n",
		d.temperature_mc, d.voltage_uv, d.bias_ua, d.tx_nw, d.rx_nw, d.status,
		!!(d.status & BOSA_ST_NOT_READY), !!(d.status & BOSA_ST_RX_LOS),
		!!(d.status & BOSA_ST_TX_FAULT), !!(d.status & BOSA_ST_SOFT_TX_DISABLE),
		!!(d.status & BOSA_ST_TX_DISABLE_PIN), !bosa_rx_dark(&d),
		b->apd_set, b->record, b->apd_set, b->eeprom, b->ready, b->key_set,
		b->writes, b->differs);
}
static DEVICE_ATTR_RO(status);

static struct attribute *bosa_rx_attrs[] = {
	&dev_attr_status.attr,
	NULL,
};
ATTRIBUTE_GROUPS(bosa_rx);

/* soft TX disable on, then the chip's own set-up, then look that it is dark */
static int bosa_rx_start(struct bosa_rx *b)
{
	struct device *dev = &b->client->dev;
	struct bosa_ddm d;
	int ret, ret2, tries;

	ret = bosa_rx_write(b, BOSA_STATUS, BOSA_ST_SOFT_TX_DISABLE);
	if (ret)
		return dev_err_probe(dev, ret, "%s: soft TX disable not written\n", b->chip->name);
	msleep(10);
	ret = bosa_rx_ddm(b, &d);
	if (!ret && !(d.status & BOSA_ST_SOFT_TX_DISABLE))
		ret = -EIO;
	if (!ret && b->chip->setup)
		ret = b->chip->setup(b);
	for (tries = 0; !ret && tries < 20; tries++) {
		ret = bosa_rx_ddm(b, &d);
		if (ret || !(d.status & BOSA_ST_NOT_READY))
			break;
		msleep(50);
	}
	if (!ret && !bosa_rx_dark(&d)) {
		dev_crit(dev, "%s: laser current or light with the laser held off (bias %u uA, %u nW)\n",
			 b->chip->name, d.bias_ua, d.tx_nw);
		ret = -EPERM;
	}
	if (ret) {
		ret2 = bosa_rx_write(b, BOSA_STATUS, BOSA_ST_SOFT_TX_DISABLE);
		if (b->chip->safe && !ret2)
			ret2 = b->chip->safe(b);
		return dev_err_probe(dev, ret, "%s: set-up stopped, chip %s\n", b->chip->name,
				     ret2 ? "NOT back in safe mode" : "back in safe mode");
	}
	return 0;
}

static int bosa_rx_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	struct bosa_rx *b;
	int ret;

	if (!i2c_check_functionality(client->adapter, I2C_FUNC_I2C))
		return -EOPNOTSUPP;
	b = devm_kzalloc(dev, sizeof(*b), GFP_KERNEL);
	if (!b)
		return -ENOMEM;
	b->client = client;
	b->addr = client->addr;
	b->bank = -1;
	b->want_key = startup_key;
	b->record = "none";
	mutex_init(&b->lock);
	i2c_set_clientdata(client, b);

	mutex_lock(&b->lock);
	ret = bosa_rx_read(b, BOSA_PAGE_SELECT, &b->bank_at_probe, 1);
	if (ret && client->addr == BOSA_ADDR) {	/* nothing there: the other address */
		b->addr = BOSA_ADDR_BLANK;
		ret = bosa_rx_read(b, BOSA_PAGE_SELECT, &b->bank_at_probe, 1);
	}
	if (!ret)
		ret = bosa_rx_identify(b);
	if (!ret && b->chip->level > BOSA_LEVEL_NONE)
		ret = bosa_rx_start(b);
	if (b->bank != -1 && bosa_rx_bank(b, b->bank_at_probe) && !ret)
		ret = -EIO;
	memzero_explicit(b->rec, sizeof(b->rec));
	mutex_unlock(&b->lock);
	if (ret)
		return dev_err_probe(dev, ret, "no optics chip for this driver\n");

	if (b->chip->level == BOSA_LEVEL_RECEIVE) {
		b->frontend = devm_optical_frontend_register(dev, &bosa_rx_desc, &bosa_rx_ops, b);
		if (IS_ERR(b->frontend))
			return PTR_ERR(b->frontend);
		ret = devm_optical_frontend_hwmon_register(b->frontend);
		if (ret)
			return ret;
	}
	dev_info(dev, "%s (%s, by %s) at 0x%02x: %s, UNTESTED on a real unit; record %s, laser held off\n",
		 b->chip->name, b->chip->vendor, b->identified_by, b->addr,
		 bosa_rx_levels[b->chip->level], b->record);
	return 0;
}

/* the node of the board's optics names a UX3320 whatever is soldered in */
static const struct of_device_id bosa_rx_of_match[] = {
	{ .compatible = "ux,ux3320b1" },
	{ }
};

static struct i2c_driver bosa_rx_driver = {
	.driver = {
		.name = "bosa-rx",
		.of_match_table = bosa_rx_of_match,
		.dev_groups = bosa_rx_groups,
	},
	.probe = bosa_rx_probe,
};
module_i2c_driver(bosa_rx_driver);

MODULE_DESCRIPTION("Optics chips other than the UX3320, receive-only, untested");
MODULE_VERSION(G2425G_GPON_VERSION);
MODULE_LICENSE("GPL");
