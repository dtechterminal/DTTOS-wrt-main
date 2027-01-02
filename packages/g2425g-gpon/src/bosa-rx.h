/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * bosa-rx.ko: the optics chips that are not a UX3320, RECEIVE-ONLY.
 *
 * bosa-rx-core.c finds out which chip answers, keeps its laser off, reads the
 * light level, temperature and supply and publishes them; each chip family
 * adds one small part (bosa-rx-semtech.c, bosa-rx-macom.c). Facts and their sources, what is
 * proven and what is not: notes/research/optics-chips.md.
 *
 * Every chip here is UNTESTED until a real unit has run it: "tested" below.
 */
#ifndef G2425G_BOSA_RX_H
#define G2425G_BOSA_RX_H

#include <linux/i2c.h>
#include <linux/mutex.h>
#include <linux/types.h>

#define BOSA_ADDR		0x51
#define BOSA_ADDR_BLANK		0x4f	/* a MACOM chip whose EEPROM was not loaded */

#define BOSA_CODE		0x7b	/* access code, a MACOM chip's only */
#define BOSA_CODE_LEN		4
#define BOSA_PAGE_SELECT	0x7f
#define BOSA_UPPER		0x80	/* first register of a bank */
#define BOSA_BANK_LEN		0x80

/* the SFF-8472 part all these chips share, in the lower page */
#define BOSA_DDM		0x60
#define BOSA_DDM_LEN		16
#define BOSA_STATUS		0x6e
#define BOSA_ST_NOT_READY	BIT(0)
#define BOSA_ST_RX_LOS		BIT(1)
#define BOSA_ST_TX_FAULT	BIT(2)
#define BOSA_ST_SOFT_TX_DISABLE	BIT(6)
#define BOSA_ST_TX_DISABLE_PIN	BIT(7)

/* the factory record at the start of the "bosa" flash partition: every chip's
 * has the same first word and a CRC-16/MODBUS, but its own length */
#define BOSA_RECORD_MAX		512
#define BOSA_RECORD_HEAD	0x55aa

/* more than this with the laser held off is a fault */
#define BOSA_DARK_BIAS_UA	1000
#define BOSA_DARK_TX_NW		50000

enum bosa_rx_level {
	BOSA_LEVEL_NONE,	/* named only: nothing but the page is written */
	BOSA_LEVEL_READINGS,	/* laser held off, readings; receiver not set up */
	BOSA_LEVEL_RECEIVE,	/* and the receiver set up */
};

struct bosa_rx;

struct bosa_rx_reg {
	u8 reg, val;
};

struct bosa_rx_chip {
	const char *name;
	const char *vendor;
	enum bosa_rx_level level;
	bool tested;
	/* may @val go to @reg (0x80..0xff) of the selected bank? */
	bool (*write_ok)(const struct bosa_rx *b, u8 reg, u8 val);
	/* level RECEIVE: set the receiver up, the laser already held off */
	int (*setup)(struct bosa_rx *b);
	/* back to the state in which the chip does not drive its laser */
	int (*safe)(struct bosa_rx *b);
	const void *map;	/* the family's own register map */
	/* the factory record: bytes, how many the CRC covers, where it is */
	u16 rec_len, rec_crc_over, rec_crc_at;
};

struct bosa_rx_ids {
	u8 ux[8];		/* bank 3, 0xf5: Xiamen UX name */
	u8 name[8];		/* bank 0xff, 0x80: Semtech GN28L9x */
	u8 gn25;		/* bank 2, 0xd1 */
	u8 gn25l98_key;		/* bank 2, 0x98 */
	u8 macom;		/* bank 0x82, 0xa9 */
	u8 macom_addr;		/* settings bank, 0xc0: read only after a MACOM name */
	bool banked;		/* 0x7f takes a page and the pages differ */
};

struct bosa_rx {
	struct i2c_client *client;
	u16 addr;		/* where the chip answered */
	struct optical_frontend *frontend;
	struct mutex lock;	/* the chip and its page register */
	const struct bosa_rx_chip *chip;
	const char *identified_by;
	struct bosa_rx_ids ids;
	u8 bank_at_probe;
	int bank;		/* last page written, -1 unknown */
	unsigned int writes;
	bool want_key;		/* the startup_key option */
	const u8 *code;		/* the access code, once the chip was given it */

	/* what the chip's part found, for the status */
	bool eeprom;
	bool key_set;
	bool apd_set;
	bool rec_ok;		/* this unit's record is there, whole and plausible */
	const char *record;	/* the same in a word, for the status */
	int ready;		/* -1: this chip has no known ready bit */
	u8 rec[BOSA_RECORD_MAX];
	char differs[256];	/* settings left alone that are not stock's */
};

/* for the chip parts; the caller holds b->lock */
int bosa_rx_write(struct bosa_rx *b, u8 reg, u8 val);
int bosa_rx_read(struct bosa_rx *b, u8 reg, void *data, u16 len);
int bosa_rx_bank(struct bosa_rx *b, u8 bank);

extern const struct bosa_rx_chip bosa_rx_gn25l98, bosa_rx_gn28l95;
const struct bosa_rx_chip *bosa_rx_semtech_identify(struct bosa_rx *b);

/* by level; the first one only names the chip */
extern const struct bosa_rx_chip bosa_rx_m02180[], bosa_rx_m02181c[];
const struct bosa_rx_chip *bosa_rx_macom_named(struct bosa_rx *b);
const struct bosa_rx_chip *bosa_rx_macom_open(struct bosa_rx *b, const struct bosa_rx_chip *chip);

#endif /* G2425G_BOSA_RX_H */
