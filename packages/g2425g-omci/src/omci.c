// SPDX-License-Identifier: GPL-2.0-only
/*
 * OMCI message handling, ONU side (ITU-T G.988 clause 11 and annex A,
 * baseline message set). One request in, at most one response out, plus
 * autonomous Alarm/AVC messages. Software download is in swdl.c.
 */
#include <stdlib.h>
#include <string.h>
#include "omci.h"

static const char *const mt_names[32] = {
	[MT_CREATE] = "Create", [MT_DELETE] = "Delete", [MT_SET] = "Set", [MT_GET] = "Get",
	[MT_GET_ALL_ALARMS] = "GetAllAlarms", [MT_GET_ALL_ALARMS_NEXT] = "GetAllAlarmsNext",
	[MT_MIB_UPLOAD] = "MibUpload", [MT_MIB_UPLOAD_NEXT] = "MibUploadNext",
	[MT_MIB_RESET] = "MibReset", [MT_ALARM] = "Alarm", [MT_AVC] = "AVC", [MT_TEST] = "Test",
	[MT_START_SWDL] = "StartSwDownload", [MT_DOWNLOAD_SECTION] = "DownloadSection",
	[MT_END_SWDL] = "EndSwDownload", [MT_ACTIVATE_IMAGE] = "ActivateImage",
	[MT_COMMIT_IMAGE] = "CommitImage", [MT_SYNC_TIME] = "SynchronizeTime",
	[MT_REBOOT] = "Reboot", [MT_GET_NEXT] = "GetNext", [MT_TEST_RESULT] = "TestResult",
	[MT_GET_CURRENT_DATA] = "GetCurrentData", [MT_SET_TABLE] = "SetTable",
};

const char *mt_name(unsigned mt)
{
	const char *n = mt_names[mt & MT_MASK];

	return n ? n : "type?";
}

/* ---------------------------------------------------------------- CRC */

uint32_t crc32_be(uint32_t crc, const uint8_t *p, size_t n)
{
	while (n--) {
		crc ^= (uint32_t)*p++ << 24;
		for (int i = 0; i < 8; i++)
			crc = (crc & 0x80000000u) ? (crc << 1) ^ 0x04c11db7u : crc << 1;
	}
	return crc;
}

uint32_t crc32_le(uint32_t crc, const uint8_t *p, size_t n)
{
	while (n--) {
		crc ^= *p++;
		for (int i = 0; i < 8; i++)
			crc = (crc & 1) ? (crc >> 1) ^ 0xedb88320u : crc >> 1;
	}
	return crc;
}

/* baseline trailer: CPCS-UU 0, CPI 0, length 0x0028, CRC-32 (I.363.5) */
void omci_trailer(uint8_t *f)
{
	f[40] = 0;
	f[41] = 0;
	put16(f + 42, OMCI_MSG_LEN);
	put32(f + 44, ~crc32_be(0xffffffffu, f, 44));
}

/* ---------------------------------------------------------------- log */

bool class_sensitive(uint16_t cls)
{
	const struct me_class *c = me_class_find(cls);

	return c && (c->flags & C_IDENTITY);
}

/* debug trace of a frame; identity-bearing contents are never printed */
void omci_log_frame(struct omci_ctx *ctx, const char *dir, const uint8_t *f)
{
	char hex[3 * OMCI_CONTENT + 1];
	uint16_t cls = be16(f + 4);
	unsigned mt = f[2] & MT_MASK;
	bool secret = class_sensitive(cls);

	if (!ctx->cfg.debug && !omcid_debug)
		return;
	if (mt == MT_MIB_UPLOAD_NEXT && (f[2] & MT_AK) && class_sensitive(be16(f + 8)))
		secret = true;
	if (secret) {
		logmsg(7, "%s tci %04x %s%s%s class %u inst 0x%04x <content redacted>", dir,
		       be16(f), mt_name(mt), (f[2] & MT_AR) ? " AR" : "", (f[2] & MT_AK) ? " AK" : "",
		       cls, be16(f + 6));
		return;
	}
	for (int i = 0; i < OMCI_CONTENT; i++)
		snprintf(hex + 3 * i, 4, "%02x ", f[8 + i]);
	hex[3 * OMCI_CONTENT - 1] = 0;
	logmsg(7, "%s tci %04x %s%s%s class %u inst 0x%04x %s", dir, be16(f), mt_name(mt),
	       (f[2] & MT_AR) ? " AR" : "", (f[2] & MT_AK) ? " AK" : "", cls, be16(f + 6), hex);
}

/* ------------------------------------------------------------- output */

static void send_frame(struct omci_ctx *ctx, uint8_t *f)
{
	omci_trailer(f);
	if (ctx->in_request && !(f[2] & MT_AK) && ctx->ndeferred < 8) {
		memcpy(ctx->deferred[ctx->ndeferred++], f, OMCI_FRAME_LEN);
		return;
	}
	omci_log_frame(ctx, "tx", f);
	ctx->stats_tx++;
	if (ctx->out)
		ctx->out(ctx, f, OMCI_FRAME_LEN);
}

static void resp_init(uint8_t *r, const uint8_t *req)
{
	memset(r, 0, OMCI_FRAME_LEN);
	memcpy(r, req, 8);
	r[2] = (req[2] & MT_MASK) | MT_AK;
}

static uint8_t next_alarm_seq(struct omci_ctx *ctx)
{
	ctx->alarm_seq = ctx->alarm_seq == 255 ? 1 : ctx->alarm_seq + 1;
	return ctx->alarm_seq;
}

/* autonomous alarm: set/clear one bit of an ME's alarm bitmap; a message
 * goes out only when the bitmap changes */
int omci_alarm(struct omci_ctx *ctx, uint16_t cls, uint16_t id, unsigned bit, bool on)
{
	struct me *m = me_find(ctx, cls, id);
	uint8_t f[OMCI_FRAME_LEN] = { 0 };
	uint8_t was;

	if (!m || bit >= 224)
		return -1;
	was = m->alarm[bit / 8];
	if (on)
		m->alarm[bit / 8] |= 0x80 >> (bit % 8);
	else
		m->alarm[bit / 8] &= ~(0x80 >> (bit % 8));
	if (was == m->alarm[bit / 8])
		return 0;
	f[2] = MT_ALARM;
	f[3] = OMCI_DEVID_BASELINE;
	put16(f + 4, cls);
	put16(f + 6, id);
	memcpy(f + 8, m->alarm, 28);
	f[8 + 31] = next_alarm_seq(ctx);
	send_frame(ctx, f);
	return 1;
}

void omci_avc(struct omci_ctx *ctx, struct me *me, uint16_t mask)
{
	uint8_t f[OMCI_FRAME_LEN] = { 0 };
	unsigned n = 0;

	f[2] = MT_AVC;
	f[3] = OMCI_DEVID_BASELINE;
	put16(f + 4, me->cls);
	put16(f + 6, me->id);
	for (unsigned i = 0; me->c && i < me->c->nattr; i++) {
		unsigned sz = me_attr_size(me, i);

		if (!(mask & (0x8000 >> i)) || me_attr_is_table(me, i) || n + sz > SET_SPACE)
			continue;
		memcpy(f + 10 + n, me_attr(me, i), sz);
		n += sz;
		put16(f + 8, be16(f + 8) | (0x8000 >> i));
	}
	if (be16(f + 8))
		send_frame(ctx, f);
}

/* ------------------------------------------------------------ helpers */

static void mib_sync_bump(struct omci_ctx *ctx)
{
	ctx->mib_sync = ctx->mib_sync == 255 ? 1 : ctx->mib_sync + 1;

	struct me *d = me_find(ctx, 2, 0);

	if (d)
		me_set_u8(d, 0, ctx->mib_sync);
}

static bool dp_class(uint16_t cls)
{
	switch (cls) {
	case 45: case 47: case 84: case 130: case 171: case 262: case 266: case 268:
	case 277: case 281: case 309: case 310: case 0xff19: case 11: case 329:
		return true;
	}
	return false;
}

/* attribute override from the config (owner-supplied stock values) */
static void apply_overrides(struct omci_ctx *ctx, struct me *m)
{
	for (unsigned i = 0; i < ctx->cfg.nov; i++) {
		struct override *o = &ctx->cfg.ov[i];

		if (o->cls == m->cls && o->inst == m->id && o->attr >= 1)
			me_set(m, o->attr - 1, o->v, o->len);
	}
}

void omci_mib_reset(struct omci_ctx *ctx)
{
	mib_clear(ctx);
	free(ctx->upl);
	ctx->upl = NULL;
	ctx->nupl = 0;
	free(ctx->alm);
	ctx->alm = NULL;
	ctx->nalm = 0;
	free(ctx->gn);
	ctx->gn = NULL;
	ctx->gn_len = 0;
	ctx->mib_sync = 0;
	ctx->alarm_seq = 0;
	mib_build_default(ctx);
	for (struct me *m = ctx->head; m; m = m->next)
		apply_overrides(ctx, m);
	ctx->dp_dirty = true;
}

void omci_init(struct omci_ctx *ctx)
{
	ctx->sw.cap_fd = -1;
	sw_state_init(ctx);
	omci_mib_reset(ctx);
}

void omci_free(struct omci_ctx *ctx)
{
	swdl_reset(ctx);
	mib_clear(ctx);
	free(ctx->upl);
	free(ctx->alm);
	free(ctx->gn);
	ctx->upl = NULL;
	ctx->alm = NULL;
	ctx->gn = NULL;
}

/* -------------------------------------------------------------- create */

static void do_create(struct omci_ctx *ctx, const uint8_t *q, uint8_t *r)
{
	uint16_t cls = be16(q + 4), id = be16(q + 6);
	const struct me_class *c = me_class_find(cls);
	const uint8_t *in = q + 8;
	unsigned n = 0;
	struct me *m;

	if (me_find(ctx, cls, id)) {
		r[8] = RC_EXISTS;
		return;
	}
	if (!c) {
		if (!ctx->cfg.unknown_accept) {
			r[8] = RC_UNKNOWN_ME;
			return;
		}
		/* unknown class: keep the create payload, echo it on Get */
		m = me_new(ctx, cls, id);
		m->olt = true;
		struct blob *b = me_blob(m, 0, true);

		if (b)
			memcpy(b->d, in, OMCI_CONTENT);
		logmsg(5, "create of unknown class %u inst 0x%04x accepted and stored", cls, id);
		mib_sync_bump(ctx);
		return;
	}
	if (!(c->flags & C_CREATE)) {
		r[8] = RC_PARAM_ERR;
		return;
	}
	m = me_new(ctx, cls, id);
	m->olt = true;
	for (unsigned i = 0; i < c->nattr; i++) {
		unsigned sz = c->a[i].size;

		if (!(c->a[i].flags & A_SBC))
			continue;
		if (n + sz > OMCI_CONTENT)
			break;
		if (c->a[i].flags & A_TABLE)
			me_table_set(m, i, in + n);
		else
			memcpy(me_attr(m, i), in + n, sz);
		n += sz;
	}
	me_after_create(ctx, m);
	mib_sync_bump(ctx);
	if (dp_class(cls))
		ctx->dp_dirty = true;
}

static void do_delete(struct omci_ctx *ctx, const uint8_t *q, uint8_t *r)
{
	struct me *m = me_find(ctx, be16(q + 4), be16(q + 6));

	if (!m) {
		r[8] = me_class_find(be16(q + 4)) || ctx->cfg.unknown_accept ? RC_UNKNOWN_INST : RC_UNKNOWN_ME;
		return;
	}
	if (!m->olt) {
		r[8] = RC_PARAM_ERR;
		return;
	}
	if (dp_class(m->cls))
		ctx->dp_dirty = true;
	me_delete(ctx, m);
	mib_sync_bump(ctx);
}

/* ----------------------------------------------------------------- set */

static void do_set(struct omci_ctx *ctx, const uint8_t *q, uint8_t *r)
{
	uint16_t cls = be16(q + 4), id = be16(q + 6), mask = be16(q + 8);
	const uint8_t *in = q + 10;
	struct me *m = me_find(ctx, cls, id);
	uint16_t unsupported = 0, failed = 0, done = 0;
	unsigned n = 0;

	if (!m) {
		if (me_class_find(cls)) {
			r[8] = RC_UNKNOWN_INST;
			return;
		}
		if (!ctx->cfg.unknown_accept) {
			r[8] = RC_UNKNOWN_ME;
			return;
		}
		/* unknown class, no create seen (an ONU-created vendor ME on
		 * stock that this MIB does not model): keep the values */
		m = me_new(ctx, cls, id);
		logmsg(5, "set on unknown class %u inst 0x%04x stored", cls, id);
	}
	if (!m->c) {
		struct blob *b = me_blob(m, mask, true);

		if (b)
			memcpy(b->d, in, SET_SPACE);
		mib_sync_bump(ctx);
		return;
	}
	for (unsigned i = 0; i < OMCI_MAX_ATTR; i++) {
		uint16_t bit = 0x8000 >> i;
		unsigned sz;

		if (!(mask & bit))
			continue;
		if (i >= m->c->nattr) {
			unsupported |= bit;
			continue;
		}
		sz = m->c->a[i].size;
		if (n + sz > SET_SPACE) {
			failed |= bit;
			continue;
		}
		if (!(m->c->a[i].flags & A_W)) {
			failed |= bit;
			n += sz;
			continue;
		}
		if (m->c->a[i].flags & A_TABLE)
			me_table_set(m, i, in + n);
		else
			memcpy(me_attr(m, i), in + n, sz);
		n += sz;
		done |= bit;
	}
	if (done) {
		/* vendor MEs: also keep the raw payload, so a Get of the same
		 * mask echoes exactly what the OLT wrote even if a size guess
		 * in me_defs.c is wrong */
		if (m->c->flags & C_VENDOR) {
			struct blob *b = me_blob(m, mask, true);

			if (b)
				memcpy(b->d, in, SET_SPACE);
		}
		me_after_set(ctx, m, done);
		mib_sync_bump(ctx);
		if (dp_class(cls))
			ctx->dp_dirty = true;
	}
	if (unsupported || failed) {
		r[8] = RC_ATTR_FAILED;
		put16(r + 9, unsupported);
		put16(r + 11, failed);
	}
}

/* ----------------------------------------------------------------- get */

static void table_snapshot(struct omci_ctx *ctx, struct me *m, unsigned idx)
{
	uint8_t *d;
	size_t len;

	free(ctx->gn);
	ctx->gn = NULL;
	len = me_table_bytes(m, idx, &d);
	if (len) {
		ctx->gn = malloc(len);
		if (ctx->gn)
			memcpy(ctx->gn, d, len);
	}
	ctx->gn_len = ctx->gn ? len : 0;
	ctx->gn_cls = m->cls;
	ctx->gn_id = m->id;
	ctx->gn_mask = 0x8000 >> idx;
}

/* OMCI ME (287) table, used when the stock quirk is off */
static void omci_me_tables(struct omci_ctx *ctx, struct me *m)
{
	static const uint8_t mts[] = { 4, 6, 8, 9, 11, 12, 13, 14, 15, 16, 17, 19, 20, 21,
				       22, 23, 24, 25, 26, 28, 29 };
	uint8_t e[2];

	free(m->t[0].d);
	m->t[0].d = NULL;
	m->t[0].n = 0;
	for (unsigned i = 0; i < me_class_count(); i++) {
		const struct me_class *c = me_class_at(i);

		put16(e, c->id);
		me_table_append(m, 0, e);
	}
	free(m->t[1].d);
	m->t[1].d = NULL;
	m->t[1].n = 0;
	for (unsigned i = 0; i < sizeof(mts); i++)
		me_table_append(m, 1, &mts[i]);
	(void)ctx;
}

static void do_get(struct omci_ctx *ctx, const uint8_t *q, uint8_t *r)
{
	uint16_t cls = be16(q + 4), id = be16(q + 6), mask = be16(q + 8);
	struct me *m = me_find(ctx, cls, id);
	uint16_t unsupported = 0, failed = 0, done = 0;
	unsigned n = 0;
	uint8_t *out = r + 11;

	if (!m) {
		r[8] = me_class_find(cls) || ctx->cfg.unknown_accept ? RC_UNKNOWN_INST : RC_UNKNOWN_ME;
		return;
	}
	me_before_get(ctx, m);
	if (cls == 287) {
		if (ctx->cfg.omci_me_quirk) {
			/* what the stock ONU answers (reference trace): a size
			 * field of 00 02 00 00, then Get next fails */
			put16(r + 9, mask & 0x8000 ? 0x8000 : 0);
			if (mask & 0x8000)
				out[1] = 0x02;
			if (mask & 0x4000)
				put16(r + 9, be16(r + 9) | 0x4000);
			return;
		}
		omci_me_tables(ctx, m);
	}
	if (!m->c) {
		struct blob *b = me_blob(m, mask, false);

		put16(r + 9, mask);
		if (b)
			memcpy(out, b->d, GET_SPACE);
		return;
	}
	if (m->c->flags & C_VENDOR) {
		struct blob *b = me_blob(m, mask, false);

		/* exact echo of a vendor Set with this mask */
		if (b) {
			unsigned len = 0;

			for (unsigned i = 0; i < m->c->nattr; i++)
				if (mask & (0x8000 >> i))
					len += m->c->a[i].size;
			if (len <= GET_SPACE && !(mask & ~(0xffff << (16 - m->c->nattr)))) {
				put16(r + 9, mask);
				memcpy(out, b->d, len);
				return;
			}
		}
	}
	for (unsigned i = 0; i < OMCI_MAX_ATTR; i++) {
		uint16_t bit = 0x8000 >> i;
		unsigned sz;

		if (!(mask & bit))
			continue;
		if (i >= m->c->nattr) {
			unsupported |= bit;
			continue;
		}
		if (!(m->c->a[i].flags & A_R)) {
			failed |= bit;
			continue;
		}
		if (m->c->a[i].flags & A_TABLE) {
			if (n + 4 > GET_SPACE) {
				failed |= bit;
				continue;
			}
			table_snapshot(ctx, m, i);
			put32(out + n, (uint32_t)ctx->gn_len);
			n += 4;
			done |= bit;
			continue;
		}
		sz = m->c->a[i].size;
		if (n + sz > GET_SPACE) {
			failed |= bit;
			continue;
		}
		memcpy(out + n, me_attr(m, i), sz);
		n += sz;
		done |= bit;
	}
	put16(r + 9, done);
	if (cls == 7 && unsupported && !done && ctx->cfg.mib == MIB_G2425G) {
		/* the stock Nokia's answer to a Get of the image product code:
		 * result 1 and no masks (capture in #129) */
		r[8] = RC_PROC_ERR;
	} else if (unsupported || failed) {
		r[8] = RC_ATTR_FAILED;
		put16(r + 8 + 28, unsupported);
		put16(r + 8 + 30, failed);
	}
}

static void do_get_next(struct omci_ctx *ctx, const uint8_t *q, uint8_t *r)
{
	uint16_t cls = be16(q + 4), id = be16(q + 6), mask = be16(q + 8), seq = be16(q + 10);
	size_t off = (size_t)seq * GETNEXT_SPACE;

	if (!me_find(ctx, cls, id)) {
		r[8] = RC_UNKNOWN_INST;
		return;
	}
	if ((cls == 287 && ctx->cfg.omci_me_quirk) || !ctx->gn_mask || ctx->gn_cls != cls ||
	    ctx->gn_id != id || ctx->gn_mask != mask || off >= ctx->gn_len) {
		r[8] = RC_PARAM_ERR;
		return;
	}
	put16(r + 9, mask);
	memcpy(r + 11, ctx->gn + off,
	       ctx->gn_len - off < GETNEXT_SPACE ? ctx->gn_len - off : GETNEXT_SPACE);
}

/* ------------------------------------------------------ MIB and alarms */

static void do_mib_upload(struct omci_ctx *ctx, uint8_t *r)
{
	put16(r + 8, (uint16_t)mib_upload_build(ctx));
}

static void do_mib_upload_next(struct omci_ctx *ctx, const uint8_t *q, uint8_t *r)
{
	unsigned seq = be16(q + 8);

	if (seq >= ctx->nupl)
		return;		/* all zero: past the end */
	struct upload_entry *u = &ctx->upl[seq];

	put16(r + 8, u->cls);
	put16(r + 10, u->id);
	put16(r + 12, u->mask);
	memcpy(r + 14, u->v, UPLOAD_SPACE);
}

static void do_get_all_alarms(struct omci_ctx *ctx, const uint8_t *q, uint8_t *r)
{
	unsigned cap = 0;

	(void)q;	/* retrieval mode: ARC is not implemented, both modes alike */
	free(ctx->alm);
	ctx->alm = NULL;
	ctx->nalm = 0;
	for (struct me *m = ctx->head; m; m = m->next) {
		bool any = false;

		for (int i = 0; i < 28; i++)
			any |= m->alarm[i] != 0;
		if (!any)
			continue;
		if (ctx->nalm == cap) {
			cap = cap ? cap * 2 : 16;
			ctx->alm = realloc(ctx->alm, cap * sizeof(*ctx->alm));
			if (!ctx->alm)
				abort();
		}
		ctx->alm[ctx->nalm].cls = m->cls;
		ctx->alm[ctx->nalm].id = m->id;
		memcpy(ctx->alm[ctx->nalm].bm, m->alarm, 28);
		ctx->nalm++;
	}
	ctx->alarm_seq = 0;
	put16(r + 8, (uint16_t)ctx->nalm);
}

static void do_get_all_alarms_next(struct omci_ctx *ctx, const uint8_t *q, uint8_t *r)
{
	unsigned seq = be16(q + 8);

	if (seq >= ctx->nalm)
		return;
	put16(r + 8, ctx->alm[seq].cls);
	put16(r + 10, ctx->alm[seq].id);
	memcpy(r + 12, ctx->alm[seq].bm, 28);
}

/* ------------------------------------------------------------- dispatch */

static void reboot_emulated(struct omci_ctx *ctx)
{
	ctx->stats_reboots++;
	logmsg(5, "OLT reboot request: %s", ctx->cfg.reboot_action ? "emulated (MIB reset, PON restart)" : "ignored");
	if (!ctx->cfg.reboot_action)
		return;
	swdl_reset(ctx);
	omci_mib_reset(ctx);
	ctx->reboot_pending = true;	/* main loop asks the MAC to restart activation */
}

void omci_handle(struct omci_ctx *ctx, const uint8_t *f, size_t len)
{
	uint8_t r[OMCI_FRAME_LEN];
	unsigned mt, prio;
	uint16_t tci;

	if (len < OMCI_MSG_LEN) {
		ctx->stats_bad++;
		return;
	}
	ctx->stats_rx++;
	if (f[3] != OMCI_DEVID_BASELINE) {
		/* ONU2-G says OMCC version 0xA0 (baseline only) */
		ctx->stats_ext++;
		return;
	}
	omci_log_frame(ctx, "rx", f);
	tci = be16(f);
	mt = f[2] & MT_MASK;
	prio = tci >> 15;

	/* a retransmission (same TCI and content as the last request of
	 * this priority) gets the previous answer, not a second execution */
	if (ctx->last_valid[prio] && !memcmp(ctx->last_req[prio], f, OMCI_MSG_LEN)) {
		ctx->stats_dup++;
		if (ctx->out)
			ctx->out(ctx, ctx->last_resp[prio], OMCI_FRAME_LEN);
		return;
	}

	resp_init(r, f);
	ctx->in_request = true;
	ctx->ndeferred = 0;
	switch (mt) {
	case MT_CREATE:
		do_create(ctx, f, r);
		break;
	case MT_DELETE:
		do_delete(ctx, f, r);
		break;
	case MT_SET:
	case MT_SET_TABLE:
		do_set(ctx, f, r);
		break;
	case MT_GET:
	case MT_GET_CURRENT_DATA:
		do_get(ctx, f, r);
		break;
	case MT_GET_NEXT:
		do_get_next(ctx, f, r);
		break;
	case MT_MIB_RESET:
		swdl_reset(ctx);
		omci_mib_reset(ctx);
		break;
	case MT_MIB_UPLOAD:
		do_mib_upload(ctx, r);
		break;
	case MT_MIB_UPLOAD_NEXT:
		do_mib_upload_next(ctx, f, r);
		break;
	case MT_GET_ALL_ALARMS:
		do_get_all_alarms(ctx, f, r);
		break;
	case MT_GET_ALL_ALARMS_NEXT:
		do_get_all_alarms_next(ctx, f, r);
		break;
	case MT_SYNC_TIME:
		memcpy(ctx->tod, f + 8, sizeof(ctx->tod));
		break;
	case MT_REBOOT:
		if (be16(f + 4) != 256 || be16(f + 6) != 0) {
			r[8] = RC_PARAM_ERR;
			break;
		}
		break;
	case MT_TEST:
		r[8] = RC_NOT_SUPP;
		break;
	case MT_START_SWDL:
		swdl_start(ctx, be16(f + 6), f + 8, r + 8);
		break;
	case MT_DOWNLOAD_SECTION:
		if (be16(f + 4) != 7) {
			r[8] = RC_PARAM_ERR;
			break;
		}
		r[8] = (uint8_t)swdl_section(ctx, f + 8, swdl_content_len(f, len), f[2] & MT_AR);
		r[9] = f[8];
		break;		/* no response inside a window (AR clear) */
	case MT_END_SWDL:
		swdl_end(ctx, be16(f + 6), f + 8, r + 8);
		break;
	case MT_ACTIVATE_IMAGE:
		r[8] = (uint8_t)swdl_activate(ctx, be16(f + 6));
		break;
	case MT_COMMIT_IMAGE:
		r[8] = (uint8_t)swdl_commit(ctx, be16(f + 6));
		break;
	default:
		r[8] = RC_NOT_SUPP;
		break;
	}
	ctx->in_request = false;
	if (f[2] & MT_AR) {
		send_frame(ctx, r);
		memcpy(ctx->last_req[prio], f, OMCI_MSG_LEN);
		memcpy(ctx->last_resp[prio], r, OMCI_FRAME_LEN);
		ctx->last_valid[prio] = true;
	}
	for (unsigned i = 0; i < ctx->ndeferred; i++)
		send_frame(ctx, ctx->deferred[i]);
	ctx->ndeferred = 0;
	if (!(f[2] & MT_AR))
		return;

	if (mt == MT_REBOOT && r[8] == RC_OK)
		reboot_emulated(ctx);
	/* Activate image means "reboot into it" (G.988 A.2.29), for the
	 * configuration banks too: a Nokia OLT that activated a pushed
	 * configuration file waits for the ONU to come back and holds the
	 * service until then (live: no service 2 min after an activation
	 * answered without one). The image states survive. */
	if (mt == MT_ACTIVATE_IMAGE && r[8] == RC_OK && ctx->cfg.download_policy)
		reboot_emulated(ctx);
}

/* ------------------------------------------------- WAN alarm (0xFF2C) */

void wan_alarm_update(struct omci_ctx *ctx)
{
	if (ctx->cfg.alarm_wan_down_bit >= 0)
		omci_alarm(ctx, 0xff2c, 0, (unsigned)ctx->cfg.alarm_wan_down_bit, ctx->wan_down);
	if (ctx->cfg.alarm_auth_fail_bit >= 0)
		omci_alarm(ctx, 0xff2c, 0, (unsigned)ctx->cfg.alarm_auth_fail_bit, ctx->wan_auth_fail);
}
