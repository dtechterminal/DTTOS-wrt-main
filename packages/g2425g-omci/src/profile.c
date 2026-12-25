// SPDX-License-Identifier: GPL-2.0-only
/*
 * The MIB as the stock ONU builds it after a MIB reset: the Nokia
 * G-2425G's, and the Richerlink RH821GWV-DG's (option profile.mib 'rh821gwv').
 *
 * G-2425G:
 * The reference trace starts at upload-next sequence 0x1d8 (472), inside
 * the upstream priority queues, and ends at 0x355: 854 upload messages.
 * Everything from upstream queue 0x8098 on is reproduced from the trace,
 * class by class and in the same order. The first 472 messages are not
 * in the trace; they are built here from G.988 defaults so that the
 * upload has the same length and the trace part lands on the same
 * sequence numbers:
 *   ONU-G 4, ONU2-G 2, OLT-G 3, ONU power shedding 1, cardholders 3x2,
 *   circuit packs 3x4, ANI-G 1, UNI-G 13, T-CONT 32, traffic schedulers
 *   32, downstream priority queues 32x2       = 170
 *   upstream priority queues 0x8001..0x8097    = 151x2 = 302
 * (notes/research/omci.md, "MIB").
 */
#include <string.h>
#include "omci.h"

#define NPPTP		12	/* stock reports 12 Ethernet UNIs on slot 1 */
#define NTCONT		32
#define VEIP_ID		0x0e01
#define ANI_ID		0x8001

static struct me *mk(struct omci_ctx *ctx, uint16_t cls, uint16_t id)
{
	return me_new(ctx, cls, id);
}

static void serial_bytes(struct omci_ctx *ctx, uint8_t out[8])
{
	memset(out, 0, 8);
	if (!ctx->id.have_serial)
		return;
	memcpy(out, ctx->id.vendor, 4);
	memcpy(out + 4, ctx->id.vssn, 4);
}

/* the owner's override (g2425g-gpon identity) or the unit's own (ri) */
static const char *hw_version(struct omci_ctx *ctx)
{
	return ctx->id.hw_version;
}

static const char *equipment_id(struct omci_ctx *ctx)
{
	if (ctx->cfg.equipment_id[0])
		return ctx->cfg.equipment_id;
	return ctx->id.model[0] ? ctx->id.model : ctx->cfg.model;
}

void sw_images_apply(struct omci_ctx *ctx)
{
	for (unsigned i = 0; i < SW_IMAGES; i++) {
		struct me *m = me_find(ctx, 7, (uint16_t)i);

		if (!m)
			continue;
		me_fill(m, 0, 0);
		me_set_str(m, 0, ctx->img[i].version);
		me_set_u8(m, 1, ctx->img[i].committed);
		me_set_u8(m, 2, ctx->img[i].active);
		me_set_u8(m, 3, ctx->img[i].valid);
	}
}

static void pptp_link(struct omci_ctx *ctx, struct me *m, unsigned idx)
{
	struct uni_link *l = idx < NLAN ? &ctx->link[idx] : NULL;
	uint8_t ci = 0;

	if (l && l->known && l->up) {
		ci = l->speed >= 1000 ? 0x03 : l->speed >= 100 ? 0x02 : 0x01;
		if (!l->full)
			ci |= 0x10;
	}
	me_set_u8(m, 5, (l && l->known && l->up) ? 0 : 1);	/* operational state */
	me_set_u8(m, 6, ci);					/* configuration ind */
}

/* LAN-LOS (alarm 0) is reported only while the UNI is unlocked */
static void pptp_alarm(struct omci_ctx *ctx, struct me *m, unsigned idx)
{
	struct uni_link *l = idx < NLAN ? &ctx->link[idx] : NULL;
	bool unlocked = me_uint(m, 4) == 0;

	if (!l || !l->known)
		return;
	omci_alarm(ctx, 11, m->id, 0, unlocked && !l->up);
}

void uni_link_set(struct omci_ctx *ctx, unsigned idx, bool up, unsigned speed, bool full, bool notify)
{
	struct me *m;

	if (idx >= NLAN)
		return;
	ctx->link[idx].known = true;
	ctx->link[idx].up = up;
	ctx->link[idx].speed = speed;
	ctx->link[idx].full = full;
	m = me_find(ctx, 11, (uint16_t)(0x0101 + idx));
	if (!m)
		return;
	pptp_link(ctx, m, idx);
	if (notify)
		pptp_alarm(ctx, m, idx);
}

static void priority_queue(struct omci_ctx *ctx, uint16_t id, uint16_t port, uint16_t prio,
			   uint16_t sched, bool upstream)
{
	struct me *m = mk(ctx, 277, id);

	me_set_u8(m, 0, upstream ? 1 : 0);	/* queue configuration option */
	me_set_u16(m, 1, 0x0400);		/* maximum queue size */
	me_set_u16(m, 2, 0x0080);		/* allocated queue size */
	me_set_u32(m, 5, (uint32_t)port << 16 | prio);
	me_set_u16(m, 6, sched);
	me_set_u8(m, 7, 1);			/* weight */
	me_set_u8(m, 14, 9);			/* queue drop w_q */
}

/*
 * The Richerlink RH821GWV-DG (EcoNet EN7528), as its stock firmware builds the
 * MIB after a MIB reset: read from the stock OMCI program's own log of a
 * registration (every instance and its bytes; 2026-12-24). Two Ethernet
 * UNIs, two radios with four networks each, 15 T-CONTs (instances from
 * 0x8000, not 0x8001) with 8 queues each. Left out: the ME and attribute
 * description tables (288, 289), and the classes that are all zero there
 * and that no service needs (91, 137, 148, 157, 158, 318, 440 and the
 * vendor's 0xFF02..0xFF83).
 */
#define RH_NPPTP	2
#define RH_NTCONT	15
#define RH_TCONT0	0x8000

static void rh821gwv_queue(struct omci_ctx *ctx, uint16_t id, uint16_t port, uint16_t prio)
{
	struct me *m = mk(ctx, 277, id);

	me_set_u8(m, 0, 1);
	me_set_u16(m, 1, 0xffff);		/* maximum queue size */
	me_set_u16(m, 2, 0x0004);		/* allocated queue size */
	me_set_u32(m, 5, (uint32_t)port << 16 | prio);
	me_set_u8(m, 7, 1);			/* weight */
	me_set_u16(m, 10, 0xffff);		/* back pressure occur threshold */
}

static void mib_build_rh821gwv(struct omci_ctx *ctx)
{
	static const struct { uint16_t id; uint8_t type, ports; } slots[] = {
		{ 0x0180, 248, 1 },	/* GPON 2488/1244 */
		{ 0x0101, 47, RH_NPPTP },	/* 10/100/1000BASE-T */
		{ 0x010e, 48, 1 },	/* VEIP */
		{ 0x0107, 40, 4 },	/* radio, four networks */
		{ 0x0108, 40, 4 },
	};
	const unsigned nslots = sizeof(slots) / sizeof(slots[0]);
	uint8_t sn[8];
	struct me *m;

	serial_bytes(ctx, sn);

	m = mk(ctx, 256, 0);					/* ONU-G */
	/* stock answers another vendor ID here than in its serial number */
	if (ctx->cfg.onu_vendor[0])
		me_set_str(m, 0, ctx->cfg.onu_vendor);
	else if (ctx->id.have_serial)
		me_set(m, 0, ctx->id.vendor, 4);
	me_set_str(m, 1, hw_version(ctx));
	me_set(m, 2, sn, 8);
	me_set_u8(m, 3, 2);		/* traffic management: rate and priority */
	me_set_u8(m, 8, 10);		/* ONU survival time */
	me_set_str(m, 9, ctx->id.loid);
	me_set_str(m, 10, ctx->id.loid_pw);
	me_set_u16(m, 12, 3);

	m = mk(ctx, 257, 0);					/* ONU2-G */
	me_set_str(m, 0, equipment_id(ctx));
	me_set_u8(m, 1, 0xa0);		/* OMCC version: baseline */
	me_set_u16(m, 2, ctx->cfg.product_code);
	me_set_u8(m, 3, 1);
	me_set_u8(m, 4, 1);
	me_set_u16(m, 5, 0x0098);	/* as stock says, not what it creates */
	me_set_u8(m, 6, RH_NTCONT);
	me_set_u8(m, 7, 1);
	me_set_u16(m, 8, 256);
	me_set_u16(m, 10, 0x007f);

	mk(ctx, 2, 0);						/* ONU data */

	for (unsigned i = 0; i < nslots; i++) {			/* cardholders */
		m = mk(ctx, 5, slots[i].id);
		me_set_u8(m, 0, slots[i].type);
		me_set_u8(m, 1, slots[i].type);
		me_set_u8(m, 2, slots[i].ports);
		me_set_str(m, 3, equipment_id(ctx));
		me_set_str(m, 4, equipment_id(ctx));
	}
	for (unsigned i = 0; i < nslots; i++) {			/* circuit packs */
		m = mk(ctx, 6, slots[i].id);
		me_set_u8(m, 0, slots[i].type);
		me_set_u8(m, 1, slots[i].ports);
		me_set(m, 2, sn, 8);
		me_set_str(m, 3, hw_version(ctx));
		me_set_str(m, 8, equipment_id(ctx));
		if (slots[i].type == 248) {
			me_set_u8(m, 10, RH_NTCONT);
			me_set_u8(m, 11, RH_NTCONT * 8);
			me_set_u8(m, 12, RH_NTCONT);
		}
	}

	mk(ctx, 133, 0);					/* ONU power shedding */

	m = mk(ctx, 263, ANI_ID);				/* ANI-G */
	me_set_u8(m, 0, 1);
	me_set_u16(m, 1, RH_NTCONT);
	me_set_u16(m, 2, 48);
	me_set_u8(m, 5, 5);
	me_set_u8(m, 6, 9);
	me_set_u8(m, 10, 0xff);
	me_set_u8(m, 11, 0xff);
	me_set_u16(m, 12, 0x8c1f);	/* ONU response time, as stock */
	me_set_u8(m, 14, 0x81);
	me_set_u8(m, 15, 0x81);

	for (unsigned i = 0; i < RH_NTCONT; i++) {		/* T-CONT */
		m = mk(ctx, 262, (uint16_t)(RH_TCONT0 + i));
		me_set_u16(m, 0, 0x00ff);
		me_set_u8(m, 1, 1);
		me_set_u8(m, 2, 1);
	}
	mk(ctx, 131, 0);					/* OLT-G */

	for (unsigned i = 0; i < 2; i++)			/* software images */
		mk(ctx, 7, (uint16_t)i);
	sw_images_apply(ctx);

	m = mk(ctx, 138, 0);					/* VoIP config data */
	me_set_u8(m, 0, 3);
	me_set_u32(m, 2, 5);
	me_set_u16(m, 4, 0xffff);

	for (unsigned i = 0; i < RH_NPPTP; i++) {		/* UNI-G */
		m = mk(ctx, 264, (uint16_t)(0x0101 + i));
		me_set_u8(m, 2, 2);	/* managed by OMCI and by the ONU itself */
	}
	for (unsigned i = 0; i < RH_NPPTP; i++) {		/* PPTP Ethernet UNI */
		m = mk(ctx, 11, (uint16_t)(0x0101 + i));
		me_set_u8(m, 0, 0x2f);
		me_set_u8(m, 1, 0x2f);
		me_set_u16(m, 7, 1518);		/* max frame size */
		pptp_link(ctx, m, i);
	}

	m = mk(ctx, 329, VEIP_ID);				/* VEIP */
	me_set_u16(m, 4, 0xffff);
	m = mk(ctx, 340, VEIP_ID);				/* TR-069 management server */
	me_set_u16(m, 1, 0xffff);
	me_set_u16(m, 2, 0xffff);

	for (unsigned i = 0; i < 2; i++)			/* IP host config data */
		mk(ctx, 134, (uint16_t)i);

	for (unsigned t = 0; t < RH_NTCONT; t++)		/* upstream queues */
		for (unsigned p = 0; p < 8; p++)
			rh821gwv_queue(ctx, (uint16_t)(RH_TCONT0 + t * 8 + p), (uint16_t)(RH_TCONT0 + t),
				     (uint16_t)(7 - p));
	for (unsigned u = 0; u < RH_NPPTP; u++)			/* downstream queues */
		for (unsigned p = 0; p < 8; p++)
			rh821gwv_queue(ctx, (uint16_t)(u * 8 + p), (uint16_t)(0x0101 + u), (uint16_t)p);

	for (unsigned i = 0; i < RH_NTCONT; i++) {		/* traffic schedulers */
		m = mk(ctx, 278, (uint16_t)(RH_TCONT0 + i));
		me_set_u16(m, 0, (uint16_t)(RH_TCONT0 + i));
		me_set_u8(m, 2, 1);
	}

	m = mk(ctx, 247, 0);					/* model */
	me_set_str(m, 2, equipment_id(ctx));

	/* exist on stock, not part of our upload */
	mk(ctx, 287, 0);					/* OMCI */
	m = mk(ctx, 0xfffa, 0);					/* LOID authentication */
	me_set(m, 0, "CTC", 4);
	me_set_str(m, 1, ctx->id.loid);
	me_set_str(m, 2, ctx->id.loid_pw);
}

static void mib_build_g2425g(struct omci_ctx *ctx)
{
	struct config *cfg = &ctx->cfg;
	uint8_t sn[8];
	struct me *m;

	serial_bytes(ctx, sn);

	/* ---- not in the trace: G.988 defaults (170 upload messages) ---- */
	m = mk(ctx, 256, 0);					/* ONU-G */
	if (ctx->id.have_serial)
		me_set(m, 0, ctx->id.vendor, 4);
	me_set_str(m, 1, hw_version(ctx));
	me_set(m, 2, sn, 8);
	me_set_str(m, 9, ctx->id.loid);
	me_set_str(m, 10, ctx->id.loid_pw);

	m = mk(ctx, 257, 0);					/* ONU2-G */
	me_set_str(m, 0, equipment_id(ctx));
	me_set_u8(m, 1, 0xa0);		/* OMCC version: baseline, as stock */
	me_set_u8(m, 3, 1);		/* security capability: AES */
	me_set_u8(m, 4, 1);		/* security mode: AES */
	me_set_u16(m, 5, 256 + 4 * 8);	/* priority queues */
	me_set_u8(m, 6, NTCONT);	/* traffic schedulers */
	me_set_u8(m, 7, 1);		/* deprecated, = 1 */
	me_set_u16(m, 8, 256);		/* GEM ports */
	me_set_u16(m, 10, 0x007f);	/* connectivity capability */
	me_set_u16(m, 12, 0x0030);	/* QoS configuration flexibility */
	me_set_u16(m, 13, 1);		/* priority queue scale factor */

	mk(ctx, 131, 0);					/* OLT-G */
	mk(ctx, 133, 0);					/* ONU power shedding */

	static const struct { uint16_t id; uint8_t type, ports; } slots[] = {
		{ 0x0101, 47, NPPTP },	/* 10/100/1000BASE-T */
		{ 0x0180, 248, 1 },	/* GPON 2488/1244 */
		{ 0x010e, 48, 1 },	/* VEIP (stock: VEIP_CARD,14,1) */
	};
	for (unsigned i = 0; i < 3; i++) {
		m = mk(ctx, 5, slots[i].id);
		me_set_u8(m, 0, slots[i].type);
		me_set_u8(m, 1, slots[i].type);
		me_set_u8(m, 2, slots[i].ports);
	}
	for (unsigned i = 0; i < 3; i++) {
		m = mk(ctx, 6, slots[i].id);
		me_set_u8(m, 0, slots[i].type);
		me_set_u8(m, 1, slots[i].ports);
		me_set_str(m, 3, hw_version(ctx));
		if (ctx->id.have_serial)
			me_set(m, 4, ctx->id.vendor, 4);
		me_set_str(m, 8, equipment_id(ctx));
		if (slots[i].type == 248) {
			me_set_u8(m, 10, NTCONT);
			me_set_u8(m, 11, 0xff);
			me_set_u8(m, 12, NTCONT);
		}
	}

	m = mk(ctx, 263, ANI_ID);				/* ANI-G */
	me_set_u8(m, 0, 1);		/* SR indication */
	me_set_u16(m, 1, NTCONT);
	me_set_u16(m, 2, 48);		/* GEM block length */
	me_set_u8(m, 5, 5);		/* SF threshold */
	me_set_u8(m, 6, 9);		/* SD threshold */
	me_set_u8(m, 10, 0xff);		/* optical thresholds: ONU policy */
	me_set_u8(m, 11, 0xff);
	me_set_u8(m, 14, 0x81);
	me_set_u8(m, 15, 0x81);

	for (unsigned i = 0; i < NPPTP; i++)			/* UNI-G */
		mk(ctx, 264, (uint16_t)(0x0101 + i));
	mk(ctx, 264, VEIP_ID);

	for (unsigned i = 0; i < NTCONT; i++) {			/* T-CONT */
		m = mk(ctx, 262, (uint16_t)(0x8001 + i));
		me_set_u16(m, 0, 0x00ff);	/* alloc-ID: unassigned (G-PON) */
		me_set_u8(m, 1, 1);
		me_set_u8(m, 2, 1);		/* strict priority */
	}
	for (unsigned i = 0; i < NTCONT; i++) {			/* traffic schedulers */
		m = mk(ctx, 278, (uint16_t)(0x8001 + i));
		me_set_u16(m, 0, (uint16_t)(0x8001 + i));
		me_set_u8(m, 2, 1);
	}
	for (unsigned u = 0; u < NLAN; u++)			/* downstream queues */
		for (unsigned p = 0; p < 8; p++)
			priority_queue(ctx, (uint16_t)(1 + u * 8 + p), (uint16_t)(0x0101 + u),
				       (uint16_t)(7 - p), 0, false);

	/* ---- the trace from here on ---- */
	for (unsigned t = 0; t < NTCONT; t++)			/* upstream queues */
		for (unsigned p = 0; p < 8; p++)
			priority_queue(ctx, (uint16_t)(0x8001 + t * 8 + p), (uint16_t)(0x8001 + t),
				       (uint16_t)(7 - p), (uint16_t)(0x8001 + t), true);

	for (unsigned i = 0; i < NPPTP; i++) {			/* PPTP Ethernet UNI */
		m = mk(ctx, 11, (uint16_t)(0x0101 + i));
		me_set_u8(m, 0, 0x2f);
		me_set_u8(m, 1, 0x2f);
		me_set_u8(m, 4, 1);		/* locked until the OLT unlocks it */
		me_set_u16(m, 7, 2000);		/* max frame size */
		pptp_link(ctx, m, i);
	}

	m = mk(ctx, 340, VEIP_ID);				/* TR-069 management server */
	me_set_u8(m, 0, 1);
	me_set_u16(m, 1, 0xffff);
	me_set_u16(m, 2, 0xffff);

	mk(ctx, 329, VEIP_ID);					/* VEIP */

	m = mk(ctx, 134, 0);					/* IP host config data */
	if (ctx->id.have_mac) {
		uint8_t mac[6];
		unsigned carry = (unsigned)cfg->iphost_mac_offset;

		memcpy(mac, ctx->id.mac, 6);
		for (int i = 5; i >= 3 && carry; i--) {
			carry += mac[i];
			mac[i] = (uint8_t)carry;
			carry >>= 8;
		}
		me_set(m, 1, mac, 6);
	}

	m = mk(ctx, 138, 0);					/* VoIP config data */
	me_set_u8(m, 0, 1);		/* SIP */
	me_set_u32(m, 2, 1);		/* configured by OMCI */
	me_set_u16(m, 4, 0xffff);

	for (unsigned i = 0; i < SW_IMAGES; i++)		/* software images */
		mk(ctx, 7, (uint16_t)i);
	sw_images_apply(ctx);

	m = mk(ctx, 160, 0);					/* equipment extension package */
	me_set_u16(m, 0, 0x5400);

	mk(ctx, 2, 0);						/* ONU data */

	for (unsigned i = 0; i <= NPPTP; i++) {			/* 0xFF19 */
		m = mk(ctx, 0xff19, i < NPPTP ? (uint16_t)(0x0101 + i) : VEIP_ID);
		me_set_u8(m, 0, 2);
	}
	for (unsigned i = 0; i <= NPPTP; i++) {			/* 0xFF15 */
		m = mk(ctx, 0xff15, i < NPPTP ? (uint16_t)(0x0101 + i) : VEIP_ID);
		for (unsigned a = 1; a < 13; a++)
			me_fill(m, a, 0xff);
	}
	m = mk(ctx, 0xff20, ANI_ID);				/* 0xFF20 */
	for (unsigned g = 0; g < 4; g++) {
		me_set_u8(m, g * 3 + 1, 0x80);
		me_fill(m, g * 3 + 2, 0xff);
	}
	me_set_u8(m, 12, 0xff);
	me_set_u16(m, 13, 0x8100);
	me_set_u8(m, 14, 0xff);
	me_set_u16(m, 15, 0x0081);

	m = mk(ctx, 0xfff8, 0);					/* 0xFFF8 */
	me_set(m, 0, sn, 8);
	me_set_u8(m, 1, 0xd0);
	me_set_u16(m, 2, 0x002c);

	mk(ctx, 0xff10, 0);					/* 0xFF10 */

	for (unsigned i = 0; i <= NPPTP; i++) {			/* 0xFF11 */
		m = mk(ctx, 0xff11, i < NPPTP ? (uint16_t)(0x0101 + i) : VEIP_ID);
		me_set_u8(m, 0, 2);
		me_set_u16(m, 1, 0x0010);
		me_set_u8(m, 3, 8);
		me_set_u8(m, 7, 0x0a);
		me_set_u8(m, 8, 0x0a);
		me_set_u8(m, 10, 2);
	}

	m = mk(ctx, 0xff18, 0);					/* 0xFF18 */
	me_set_u16(m, 0, 1);
	me_set_u8(m, 6, 1);

	mk(ctx, 0xff2c, 0);					/* 0xFF2C */

	for (unsigned i = 0; i < NPPTP; i++) {			/* 0xFF1F */
		m = mk(ctx, 0xff1f, (uint16_t)(0x0101 + i));
		me_set_u8(m, 0, 1);
		me_set_u16(m, 3, 0xffff);
		me_set_u8(m, 7, 2);
		me_set_u8(m, 8, 1);
		me_set_u32(m, 9, 0x05dc0000);
		me_set_u32(m, 10, 0x05dc0000);
		me_set_u16(m, 11, 0xffff);
	}
	for (unsigned i = 0; i < NPPTP; i++) {			/* 0xFF26 */
		m = mk(ctx, 0xff26, (uint16_t)(0x0101 + i));
		me_set_u8(m, 0, 2);
	}

	m = mk(ctx, 0xfff9, 0);					/* 0xFFF9 */
	me_set(m, 0, sn, 8);

	m = mk(ctx, 247, 0);					/* model */
	me_set_str(m, 2, cfg->model);

	for (unsigned i = 0; i < NPPTP; i++)			/* 253 */
		mk(ctx, 253, (uint16_t)(0x0101 + i));

	/* ---- exist on stock, not part of the upload ---- */
	mk(ctx, 287, 0);					/* OMCI */
	mk(ctx, 0xff37, 1);					/* ONU lock key data */
	m = mk(ctx, 0xfffa, 0);					/* LOID authentication */
	me_set(m, 0, "CTC ", 4);
	me_set_str(m, 1, ctx->id.loid);
	me_set_str(m, 2, ctx->id.loid_pw);
}

void mib_build_default(struct omci_ctx *ctx)
{
	if (ctx->cfg.mib == MIB_RH821GWV)
		mib_build_rh821gwv(ctx);
	else
		mib_build_g2425g(ctx);
}

/* ------------------------------------------------------------- hooks */

void me_after_create(struct omci_ctx *ctx, struct me *m)
{
	(void)ctx;
	switch (m->cls) {
	case 171:
		me_set_u16(m, 1, 64);		/* table max size */
		me_set_u16(m, 2, 0x8100);
		me_set_u16(m, 3, 0x8100);
		me_ext_vlan_defaults(m);
		break;
	}
}

void me_after_set(struct omci_ctx *ctx, struct me *m, uint16_t mask)
{
	switch (m->cls) {
	case 11:
		if (mask & 0x0800) {		/* administrative state */
			unsigned idx = m->id - 0x0101u;

			if (idx < NLAN && ctx->link[idx].known)
				pptp_alarm(ctx, m, idx);
			else if (me_uint(m, 4))
				omci_alarm(ctx, 11, m->id, 0, false);
		}
		break;
	case 0xff18:
		if (mask & 0x0040) {
			int16_t tz = (int16_t)me_uint(m, 9);

			ctx->olt_tz_minutes = tz;
		}
		break;
	}
}

void me_before_get(struct omci_ctx *ctx, struct me *m)
{
	(void)ctx;
	(void)m;
}
