// SPDX-License-Identifier: GPL-2.0-only
/*
 * bosa-rx.ko: M02180 and M02181C (Mindspeed, now MACOM; GPON laser driver,
 * limiting amplifier and APD controller).
 *
 * These chips have an EEPROM of their own and load every setting from it, the
 * receiver's too. Nokia's drivers write none of them when they start, so this
 * part has no write_ok(): what reaches the chip is the page register, "soft TX
 * disable on" and, only if the chip wants it, its access code. The facts are
 * read from the disassembly of those drivers; nothing here has met the chip yet.
 */
#include <linux/err.h>
#include <linux/hex.h>
#include <linux/i2c.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/string.h>

#include "g2425g_rx_only.h"
#include "bosa-rx.h"

#define MACOM_BANK_ID		0x82
#define MACOM_ID		0xa9	/* high half: the model */
#define MACOM_ADDR		0xc0	/* settings bank, low six bits: I2C address / 2 */
#define MACOM_APD_MODE		0x97	/* settings bank */
#define MACOM_APD_BY_TABLE	0x14	/* voltage by temperature, from the EEPROM */

static char *code;
module_param(code, charp, 0400);
MODULE_PARM_DESC(code, "access code of a MACOM chip, 8 hex digits; used only if it wants one");

static int macom_setup(struct bosa_rx *b);

/*
 * none: the chip could not be read, or takes no soft TX disable.
 * readings: it answers at the address it has without its EEPROM's contents, so
 * nothing has set its receiver up.
 */
#define MACOM_LEVELS(_name) {						\
	[BOSA_LEVEL_NONE] = {						\
		.name = _name, .vendor = "MACOM", .level = BOSA_LEVEL_NONE }, \
	[BOSA_LEVEL_READINGS] = {					\
		.name = _name, .vendor = "MACOM", .level = BOSA_LEVEL_READINGS, \
		.setup = macom_setup },					\
	[BOSA_LEVEL_RECEIVE] = {					\
		.name = _name, .vendor = "MACOM", .level = BOSA_LEVEL_RECEIVE, \
		.setup = macom_setup },					\
}

const struct bosa_rx_chip bosa_rx_m02180[] = MACOM_LEVELS("M02180");
const struct bosa_rx_chip bosa_rx_m02181c[] = MACOM_LEVELS("M02181C");

static u8 macom_settings_bank(const char *name)
{
	return strcmp(name, bosa_rx_m02180->name) ? 0x80 : 2;
}

/* the one place the access code comes from; no code: nothing is sent */
static int macom_send_code(struct bosa_rx *b)
{
	static u8 bytes[BOSA_CODE_LEN];
	int i, ret;

	if (!code)
		return 0;
	if (strlen(code) != 2 * sizeof(bytes) || hex2bin(bytes, code, sizeof(bytes)))
		return -EINVAL;
	b->code = bytes;
	ret = bosa_rx_bank(b, 0);
	for (i = 0; !ret && i < BOSA_CODE_LEN; i++)
		ret = bosa_rx_write(b, BOSA_CODE + i, bytes[i]);
	return ret;
}

/* two signs: the name, and the register with the address the chip answers at */
static const struct bosa_rx_chip *macom_signs(struct bosa_rx *b)
{
	const struct bosa_rx_chip *chip;
	int ret = bosa_rx_bank(b, MACOM_BANK_ID);

	if (!ret)
		ret = bosa_rx_read(b, MACOM_ID, &b->ids.macom, 1);
	if (ret)
		return ERR_PTR(ret);
	switch (b->ids.macom >> 4) {
	case 0x1:
		chip = bosa_rx_m02181c;
		break;
	case 0x8:
	case 0x9:
		chip = bosa_rx_m02180;
		break;
	default:
		return NULL;
	}
	ret = bosa_rx_bank(b, macom_settings_bank(chip->name));
	if (!ret)
		ret = bosa_rx_read(b, MACOM_ADDR, &b->ids.macom_addr, 1);
	if (ret)
		return ERR_PTR(ret);
	return (b->ids.macom_addr & 0x3f) == b->addr >> 1 ? chip : NULL;
}

/* does the chip say itself that it is one of ours? Page selects only */
const struct bosa_rx_chip *bosa_rx_macom_named(struct bosa_rx *b)
{
	return b->ids.banked ? macom_signs(b) : NULL;
}

static int macom_soft_off(struct bosa_rx *b, const struct bosa_rx_chip *chip, bool *held)
{
	u8 st = 0;
	int ret;

	b->chip = &chip[BOSA_LEVEL_READINGS];
	ret = bosa_rx_write(b, BOSA_STATUS, BOSA_ST_SOFT_TX_DISABLE);
	if (!ret)
		ret = bosa_rx_read(b, BOSA_STATUS, &st, 1);
	*held = st & BOSA_ST_SOFT_TX_DISABLE;
	return ret;
}

/*
 * @chip: the model as the chip, the factory's mark or the option names it; NULL
 * for one that is at the address only these chips use. Finds out whether it can
 * be read and held off, with its access code if it must be, and so how much we
 * can do with it.
 */
const struct bosa_rx_chip *bosa_rx_macom_open(struct bosa_rx *b, const struct bosa_rx_chip *chip)
{
	const struct bosa_rx_chip *seen = bosa_rx_macom_named(b);
	bool held = false;
	int ret = 0;

	if (!seen) {
		ret = macom_send_code(b);
		if (ret)
			return ERR_PTR(ret);
		seen = b->code ? macom_signs(b) : NULL;
	}
	if (IS_ERR(seen))
		return seen;
	if (!seen) {
		dev_warn(&b->client->dev, "%s: its name can't be read (locked? option code=)\n",
			 chip ? chip->name : "chip at 0x4f");
		return chip;
	}
	ret = macom_soft_off(b, seen, &held);
	if (!ret && !held && !b->code) {
		ret = macom_send_code(b);
		if (!ret && b->code)
			ret = macom_soft_off(b, seen, &held);
	}
	b->chip = NULL;
	if (ret)
		return ERR_PTR(ret);
	if (!held) {
		dev_warn(&b->client->dev, "%s takes no soft TX disable (locked? option code=)\n",
			 seen->name);
		return &seen[BOSA_LEVEL_NONE];
	}
	return &seen[b->addr == BOSA_ADDR ? BOSA_LEVEL_RECEIVE : BOSA_LEVEL_READINGS];
}

/* nothing to write: what the chip's own settings say, for the status */
static int macom_setup(struct bosa_rx *b)
{
	u8 mode;
	int ret = bosa_rx_bank(b, macom_settings_bank(b->chip->name));

	if (!ret)
		ret = bosa_rx_read(b, MACOM_APD_MODE, &mode, 1);
	if (ret)
		return ret;
	b->eeprom = true;
	b->ready = -1;
	b->record = b->addr == BOSA_ADDR ? "in-chip" : "missing";
	b->apd_set = b->addr == BOSA_ADDR && mode == MACOM_APD_BY_TABLE;
	if (mode != MACOM_APD_BY_TABLE)
		scnprintf(b->differs, sizeof(b->differs), "%02x:%02x", MACOM_APD_MODE, mode);
	return 0;
}
