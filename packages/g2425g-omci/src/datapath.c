// SPDX-License-Identifier: GPL-2.0-only
/*
 * OMCI MIB -> OpenWrt datapath description.
 *
 * The OLT provisions a G.988 bridge between the ANI (GEM ports behind an
 * 802.1p mapper) and a UNI. On the G-2425G in router (HGU) mode, stock
 * uses PPTP Ethernet UNI 0x0101 as the router's WAN side (the reference
 * trace builds the bridge there, not on the VEIP). Here that UNI is
 * "pon0" on the router side: its Extended VLAN rules become the VLAN
 * translation between pon0 / pon0.<vid> and the VLANs in the GEM frames,
 * the 802.1p mapper gives the upstream GEM port per priority, and the
 * multicast GEM interworking TP + multicast operations profile give the
 * IPTV flow. Output: datapath.json (for the UCI apply script) and the
 * G2425G_OMCI_IOC_* calls (kernel side, include/g2425g_omci_uapi.h).
 */
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <unistd.h>
#include "omci.h"
#include "include/g2425g_omci_uapi.h"

#define DP_MAX 64

struct dp_rule_info {
	int cls;		/* 0 untagged, 1 single, 2 double */
	bool deflt;
	int fprio;		/* single: inner priority filter; double: outer; 8 any */
	int fvid;		/* single: inner VID filter; double: outer; 4096 any */
	int remove;		/* 3 = drop */
	int add;		/* tags added */
	int tvid, tprio;	/* the (inner treatment) tag added */
};

struct dp {
	struct g2425g_omci_tcont tc[DP_MAX];
	unsigned ntc;
	struct g2425g_omci_gem gem[DP_MAX];
	uint16_t gem_me[DP_MAX];
	unsigned ngem;
	struct g2425g_omci_vlan vl[DP_MAX];
	unsigned nvl;
	struct g2425g_omci_mcast mc[16];
	unsigned nmc;
	uint16_t uni, bridge;
	int ds_egress_vid;
	const char *def_untagged, *def_single, *def_double;
	/* multicast operations profile */
	bool have_mop;
	uint16_t mop_me;
	unsigned igmp_version, igmp_function, immediate_leave, robustness, unauth_join;
	unsigned us_tag_ctrl, us_tci, us_rate, query_interval, query_max_resp, dyn_acl;
	uint8_t ds_tci[3];
	uint32_t max_bw;
	/* router-side WAN */
	int inet_vid;		/* -1 untagged */
	int inet_net;		/* network VID, -1 none */
	int inet_filter;	/* the one VID the OLT filters for when no rule names one, else -1 */
	bool inet_omci;
	int wan2_vid;
	bool wan2_omci;
	const char *inet_proto, *wan2_proto, *wan2_service;
	int mcast_vid;		/* router-side VLAN multicast arrives on, -1 untagged/none */
	uint8_t mib_sync;
};

unsigned dp_spawns;

static void rule_decode(const uint8_t *r, struct dp_rule_info *o)
{
	uint32_t w1 = be32(r), w2 = be32(r + 4), w3 = be32(r + 8), w4 = be32(r + 12);
	unsigned fo_prio = w1 >> 28, fi_prio = w2 >> 28;
	unsigned to_prio = (w3 >> 16) & 0xf, ti_prio = (w4 >> 16) & 0xf;

	memset(o, 0, sizeof(*o));
	if (fo_prio == 15 && fi_prio == 15) {
		o->cls = 0;
		o->deflt = true;	/* the one no-tag class */
		o->fprio = 15;
	} else if (fo_prio == 15) {
		o->cls = 1;
		o->deflt = fi_prio == 14;
		o->fprio = (int)fi_prio;
		o->fvid = (int)((w2 >> 15) & 0x1fff);
	} else {
		o->cls = 2;
		o->deflt = fo_prio == 14;
		o->fprio = (int)fo_prio;
		o->fvid = (int)((w1 >> 15) & 0x1fff);
	}
	o->remove = (int)(w3 >> 30);
	o->add = (ti_prio != 15) + (to_prio != 15);
	o->tvid = (int)((w4 >> 3) & 0x1fff);
	o->tprio = (int)ti_prio;
}

static const char *rule_action(const struct dp_rule_info *ri)
{
	if (ri->remove == 3)
		return "drop";
	if (!ri->remove && !ri->add)
		return "pass";
	return "modify";
}

/* a bridge with an ANI-side port (802.1p mapper or GEM interworking TP):
 * only such a bridge carries the router's traffic to the fibre */
static bool bridge_has_ani(struct omci_ctx *ctx, uint16_t bridge)
{
	for (struct me *m = ctx->head; m; m = m->next)
		if (m->cls == 47 && me_uint(m, 0) == bridge && (me_uint(m, 2) == 3 || me_uint(m, 2) == 5))
			return true;
	return false;
}

/* the UNI-side bridge port (PPTP Ethernet UNI or VEIP) of UNI, or with
 * uni < 0 of any UNI; with need_ani, only one whose bridge has an ANI port */
static struct me *bridge_port_of(struct omci_ctx *ctx, int uni, bool need_ani)
{
	for (struct me *m = ctx->head; m; m = m->next)
		if (m->cls == 47 && (me_uint(m, 2) == 1 || me_uint(m, 2) == 11) &&
		    (uni < 0 || me_uint(m, 3) == (unsigned)uni) &&
		    (!need_ani || bridge_has_ani(ctx, (uint16_t)me_uint(m, 0))))
			return m;
	return NULL;
}

static uint16_t gem_port_of_iwtp(struct omci_ctx *ctx, uint16_t iw)
{
	struct me *w = me_find(ctx, 266, iw), *c;

	if (!w)
		return 0;
	c = me_find(ctx, 268, (uint16_t)me_uint(w, 0));
	return c ? (uint16_t)me_uint(c, 0) : 0;
}

/* upstream GEM port per PCP for the ANI ports of a bridge; with several,
 * the one whose VLAN filter lists net_vid */
static void gem_by_pcp(struct omci_ctx *ctx, uint16_t bridge, uint16_t self, int net_vid, uint16_t out[8])
{
	struct me *pick = NULL;

	memset(out, 0, 8 * sizeof(out[0]));
	for (struct me *m = ctx->head; m; m = m->next) {
		if (m->cls != 47 || me_uint(m, 0) != bridge || m->id == self)
			continue;
		unsigned type = (unsigned)me_uint(m, 2);

		if (type != 3 && type != 5)
			continue;
		struct me *f = me_find(ctx, 84, m->id);

		if (f && net_vid >= 0) {
			uint8_t *list = me_attr(f, 0);
			unsigned n = (unsigned)me_uint(f, 2);
			bool hit = false;

			for (unsigned i = 0; i < n && i < 12; i++)
				hit |= (be16(list + 2 * i) & 0x0fff) == (unsigned)net_vid;
			if (!hit)
				continue;
		}
		if (type == 5) {
			struct me *w = me_find(ctx, 266, (uint16_t)me_uint(m, 3));

			if (w && me_uint(w, 1) == 6)
				continue;	/* downstream broadcast port */
		}
		pick = m;
		break;
	}
	if (!pick)
		return;
	if (me_uint(pick, 2) == 5) {
		uint16_t g = gem_port_of_iwtp(ctx, (uint16_t)me_uint(pick, 3));

		for (int i = 0; i < 8; i++)
			out[i] = g;
		return;
	}
	struct me *mp = me_find(ctx, 130, (uint16_t)me_uint(pick, 3));

	if (!mp)
		return;
	for (int i = 0; i < 8; i++) {
		uint16_t iw = (uint16_t)me_uint(mp, (unsigned)(1 + i));

		out[i] = iw == 0xffff ? 0 : gem_port_of_iwtp(ctx, iw);
	}
}

static void add_vlan(struct dp *dp, uint16_t uni_vid, uint16_t net_vid, uint8_t action, uint8_t pcp_mode,
		     uint8_t pcp, uint8_t dbl, const uint16_t g[8])
{
	if (dp->nvl >= DP_MAX)
		return;
	for (unsigned i = 0; i < dp->nvl; i++)
		if (dp->vl[i].uni_vid == uni_vid && dp->vl[i].double_tagged == dbl) {
			dp->nvl--;
			memmove(&dp->vl[i], &dp->vl[i + 1], (dp->nvl - i) * sizeof(dp->vl[0]));
			break;
		}
	struct g2425g_omci_vlan *v = &dp->vl[dp->nvl++];

	memset(v, 0, sizeof(*v));
	v->uni_vid = uni_vid;
	v->net_vid = net_vid;
	v->action = action;
	v->pcp_mode = pcp_mode;
	v->pcp = pcp;
	v->double_tagged = dbl;
	if (g)
		memcpy(v->gem_by_pcp, g, sizeof(v->gem_by_pcp));
}

static void build_vlans(struct omci_ctx *ctx, struct dp *dp, struct me *bp)
{
	struct me *ev = NULL;

	for (struct me *m = ctx->head; m; m = m->next) {
		if (m->cls != 171)
			continue;
		unsigned at = (unsigned)me_uint(m, 0);
		uint16_t ptr = (uint16_t)me_uint(m, 6);

		if (((at == 2 || at == 10) && ptr == dp->uni) || (at == 0 && bp && ptr == bp->id))
			ev = m;
	}
	dp->def_untagged = dp->def_single = dp->def_double = "pass";
	if (!ev) {
		uint16_t g[8];

		gem_by_pcp(ctx, dp->bridge, bp ? bp->id : 0, -1, g);
		add_vlan(dp, G2425G_VID_ANY, 0xffff, G2425G_VLAN_TRANSPARENT, G2425G_PCP_COPY, 0, 0, g);
		add_vlan(dp, G2425G_VID_UNTAGGED, 0xffff, G2425G_VLAN_TRANSPARENT, G2425G_PCP_COPY, 0, 0, g);
		return;
	}
	uint8_t *d;
	size_t n = me_table_bytes(ev, 5, &d) / 16;

	for (size_t i = 0; i < n; i++) {
		struct dp_rule_info ri;
		uint16_t g[8], uni_vid;
		uint8_t action, pcp_mode = G2425G_PCP_COPY, pcp = 0;
		uint16_t net = 0xffff;

		rule_decode(d + 16 * i, &ri);
		if (ri.deflt && ri.cls == 0)
			dp->def_untagged = rule_action(&ri);
		if (ri.deflt && ri.cls == 1)
			dp->def_single = rule_action(&ri);
		if (ri.deflt && ri.cls == 2)
			dp->def_double = rule_action(&ri);

		if (ri.cls == 0)
			uni_vid = G2425G_VID_UNTAGGED;
		else if (ri.deflt || ri.fvid == 4096)
			uni_vid = G2425G_VID_ANY;
		else
			uni_vid = (uint16_t)ri.fvid;

		if (ri.remove == 3) {
			action = G2425G_VLAN_DROP;
		} else if (ri.add) {
			net = (uint16_t)ri.tvid;
			action = ri.cls == 0 ? G2425G_VLAN_PUSH : G2425G_VLAN_TRANSLATE;
			if (ri.tprio <= 7 && !(ri.fprio <= 7 && ri.tprio == ri.fprio)) {
				pcp_mode = G2425G_PCP_FIXED;
				pcp = (uint8_t)ri.tprio;
			}
		} else if (ri.remove) {
			action = G2425G_VLAN_TRANSLATE;	/* tag removed: untagged on the network side */
		} else {
			action = G2425G_VLAN_TRANSPARENT;
			net = ri.cls == 0 ? 0xffff : uni_vid;
		}
		/* a rule for any VID (e.g. the single-tagged default rule
		 * left as "pass", G.988 9.3.13) has no one network VID to
		 * pick the GEM port by: the frame keeps its own VID. Matched
		 * against the ANI side's VLAN filter as VID 4096, it got no
		 * GEM port, and the driver dropped every frame the router
		 * tagged itself (issue #75: BSNL, PPPoE on VLAN 977 through
		 * a transparent service: no PADO). */
		gem_by_pcp(ctx, dp->bridge, bp ? bp->id : 0, net == 0xffff || net > 4095 ? -1 : net, g);
		add_vlan(dp, uni_vid, net, action, pcp_mode, pcp, ri.cls == 2, action == G2425G_VLAN_DROP ? NULL : g);
	}
}

static const struct g2425g_omci_vlan *vlan_for(const struct dp *dp, uint16_t uni_vid)
{
	for (unsigned i = 0; i < dp->nvl; i++)
		if (dp->vl[i].uni_vid == uni_vid && !dp->vl[i].double_tagged)
			return &dp->vl[i];
	return NULL;
}

static bool vid_passes(const struct dp *dp, uint16_t vid)
{
	const struct g2425g_omci_vlan *v = vlan_for(dp, vid);

	if (!v)
		v = vlan_for(dp, G2425G_VID_ANY);
	return v && v->action != G2425G_VLAN_DROP;
}

/*
 * A transparent service: the OLT gives no rule with a VLAN, the router has to
 * send its frames tagged, and only the VLAN filter on the ANI side of the
 * bridge says with which one. That VID, or -1 when the filters name none or
 * several, or when untagged frames get their tag here.
 */
static int filter_vid(struct omci_ctx *ctx, const struct dp *dp)
{
	const struct g2425g_omci_vlan *u = vlan_for(dp, G2425G_VID_UNTAGGED);
	int vid = -1;

	if (u && u->action == G2425G_VLAN_PUSH)
		return -1;
	for (struct me *m = ctx->head; m; m = m->next) {
		if (m->cls != 47 || me_uint(m, 0) != dp->bridge || (me_uint(m, 2) != 3 && me_uint(m, 2) != 5))
			continue;
		struct me *f = me_find(ctx, 84, m->id);
		unsigned n = f ? (unsigned)me_uint(f, 2) : 0;

		for (unsigned i = 0; i < n && i < 12; i++) {
			int v = be16(me_attr(f, 0) + 2 * i) & 0x0fff;

			if (v < 1 || v > 4094 || (vid >= 0 && v != vid))
				return -1;
			vid = v;
		}
	}
	return vid >= 0 && vid_passes(dp, (uint16_t)vid) ? vid : -1;
}

static bool gem_any(const uint16_t g[8])
{
	for (int i = 0; i < 8; i++)
		if (g[i])
			return true;
	return false;
}

/*
 * VLANs the OLT names only on the ANI side. The Extended VLAN rules are the
 * UNI's: what a device on the LAN port may send. A service that starts in the
 * ONU itself (the phone, on its own VLAN) needs no rule there; the OLT only
 * lists its VLAN in the VLAN filter of a GEM port's bridge port. The router
 * sends that service through pon0 as well, so without this the UNI's default
 * drop rule took every frame of it (g2425g-openwrt#191: Airtel, voice on VLAN
 * 660 with a GEM port of its own).
 *
 * A default rule that passes tagged frames unchanged is no path for such a VLAN
 * either: it has one GEM port for every VID, the first ANI port's, and the OLT
 * only takes the VID on the port that lists it (same issue, a second line:
 * frames on 660 went out on the Internet's GEM port). There, only a VID whose
 * own GEM port differs gets a rule; the service's bridge comes first.
 *
 * Only VIDs nothing else decides about: not one a rule names, and not one a
 * rule translates to (the reverse direction would then find two). Only forward
 * operation 0x10, the one seen on real lines: tagged frames pass when their VID
 * is listed.
 */
static void add_ani_vlans(struct omci_ctx *ctx, struct dp *dp)
{
	for (struct me *m = ctx->head; m; m = m->next) {
		if (m->cls != 47 || (me_uint(m, 2) != 3 && me_uint(m, 2) != 5))
			continue;
		struct me *f = me_find(ctx, 84, m->id);

		if (!f || me_uint(f, 1) != 0x10)
			continue;
		unsigned n = (unsigned)me_uint(f, 2);

		for (unsigned i = 0; i < n && i < 12; i++) {
			uint16_t vid = be16(me_attr(f, 0) + 2 * i) & 0x0fff, g[8] = { 0 };
			const struct g2425g_omci_vlan *def = vlan_for(dp, G2425G_VID_ANY);
			bool pass = def && def->action == G2425G_VLAN_TRANSPARENT;
			bool taken = vid < 1 || vid > 4094 || vlan_for(dp, vid) || (!pass && vid_passes(dp, vid));

			for (unsigned k = 0; k < dp->nvl; k++)
				taken |= dp->vl[k].action != G2425G_VLAN_DROP && dp->vl[k].net_vid == vid;
			if (taken)
				continue;
			if (pass)
				gem_by_pcp(ctx, dp->bridge, 0, vid, g);
			if (!gem_any(g))
				gem_by_pcp(ctx, (uint16_t)me_uint(m, 0), 0, vid, g);
			if (!gem_any(g) || (pass && !memcmp(g, def->gem_by_pcp, sizeof(g))))
				continue;
			add_vlan(dp, vid, vid, G2425G_VLAN_TRANSPARENT, G2425G_PCP_COPY, 0, 0, g);
		}
	}
}

static void build_mcast(struct omci_ctx *ctx, struct dp *dp, struct me *bp)
{
	for (struct me *m = ctx->head; m; m = m->next) {
		if (m->cls != 281)
			continue;
		struct me *ctp = me_find(ctx, 268, (uint16_t)me_uint(m, 0));
		uint16_t port = ctp ? (uint16_t)me_uint(ctp, 0) : 0;
		uint8_t *d;
		size_t n = me_table_bytes(m, 8, &d) / 12;

		for (size_t i = 0; i < n && dp->nmc < 16; i++) {
			struct g2425g_omci_mcast *x = &dp->mc[dp->nmc++];

			x->gem_port = be16(d + 12 * i) ? be16(d + 12 * i) : port;
			x->ip_start = be32(d + 12 * i + 4);
			x->ip_end = be32(d + 12 * i + 8);
		}
	}
	if (!bp)
		return;
	struct me *sc = me_find(ctx, 310, bp->id);

	if (!sc)
		return;
	struct me *mop = me_find(ctx, 309, (uint16_t)me_uint(sc, 1));

	if (!mop)
		return;
	dp->have_mop = true;
	dp->mop_me = mop->id;
	dp->igmp_version = (unsigned)me_uint(mop, 0);
	dp->igmp_function = (unsigned)me_uint(mop, 1);
	dp->immediate_leave = (unsigned)me_uint(mop, 2);
	dp->us_tci = (unsigned)me_uint(mop, 3);
	dp->us_tag_ctrl = (unsigned)me_uint(mop, 4);
	dp->us_rate = (unsigned)me_uint(mop, 5);
	dp->dyn_acl = (unsigned)mop->t[6].n;
	dp->robustness = (unsigned)me_uint(mop, 9);
	dp->query_interval = (unsigned)me_uint(mop, 11);
	dp->query_max_resp = (unsigned)me_uint(mop, 12);
	dp->unauth_join = (unsigned)me_uint(mop, 14);
	memcpy(dp->ds_tci, me_attr(mop, 15), 3);
	dp->max_bw = (uint32_t)me_uint(sc, 3);
}

struct dp *dp_build(struct omci_ctx *ctx)
{
	struct dp *dp = calloc(1, sizeof(*dp));
	struct me *bp = NULL;

	if (!dp)
		return NULL;
	dp->mib_sync = ctx->mib_sync;
	dp->ds_egress_vid = -1;
	for (struct me *m = ctx->head; m; m = m->next) {
		if (m->cls == 262 && dp->ntc < DP_MAX) {
			uint16_t a = (uint16_t)me_uint(m, 0);

			if (a != 0x00ff && a != 0xffff) {
				dp->tc[dp->ntc].me_id = m->id;
				dp->tc[dp->ntc++].alloc_id = a;
			}
		}
		if (m->cls == 268 && dp->ngem < DP_MAX) {
			struct g2425g_omci_gem *g = &dp->gem[dp->ngem];
			struct me *t = me_find(ctx, 262, (uint16_t)me_uint(m, 1));
			struct me *q = me_find(ctx, 277, (uint16_t)me_uint(m, 3));
			unsigned dir = (unsigned)me_uint(m, 2);

			memset(g, 0, sizeof(*g));
			g->port_id = (uint16_t)me_uint(m, 0);
			g->alloc_id = t ? (uint16_t)me_uint(t, 0) : 0xffff;
			g->direction = dir == 1 ? G2425G_GEM_US : dir == 2 ? G2425G_GEM_DS : G2425G_GEM_BIDIR;
			g->role = G2425G_GEM_UNICAST;
			g->us_priority_queue = q ? (uint8_t)(me_uint(q, 5) & 0x7) : 0xff;
			g->encrypted = (uint8_t)me_uint(m, 7);
			dp->gem_me[dp->ngem++] = m->id;
		}
	}
	/* roles from the interworking TPs */
	for (unsigned i = 0; i < dp->ngem; i++) {
		for (struct me *m = ctx->head; m; m = m->next) {
			if (m->cls == 281 && me_uint(m, 0) == dp->gem_me[i])
				dp->gem[i].role = G2425G_GEM_MULTICAST;
			if (m->cls == 266 && me_uint(m, 0) == dp->gem_me[i] && me_uint(m, 1) == 6)
				dp->gem[i].role = G2425G_GEM_BROADCAST;
		}
	}
	/*
	 * The router UNI: the first configured one whose bridge also has an
	 * ANI port (the GEM ports), else any UNI whose bridge has one (an OLT
	 * that puts the router behind the VEIP, e.g. 0x0e01, instead of the
	 * configured PPTP). Some OLTs also build a bridge on every LAN port's
	 * PPTP, with no GEM port and only default drop rules, next to the
	 * service bridge on the VEIP: such a bridge is never the WAN. Only
	 * when no bridge has an ANI port yet (provisioning half done), the
	 * first configured UNI with a bridge port, else any.
	 */
	dp->uni = ctx->cfg.nrouter_uni ? ctx->cfg.router_uni[0] : OMCI_ROUTER_UNI_DEFAULT;
	for (int need_ani = 1; need_ani >= 0 && !bp; need_ani--) {
		for (unsigned i = 0; i < ctx->cfg.nrouter_uni && !bp; i++)
			bp = bridge_port_of(ctx, ctx->cfg.router_uni[i], need_ani);
		if (!bp)
			bp = bridge_port_of(ctx, -1, need_ani);
	}
	if (bp)
		dp->uni = (uint16_t)me_uint(bp, 3);
	dp->bridge = bp ? (uint16_t)me_uint(bp, 0) : 0;
	if (bp)
		build_vlans(ctx, dp, bp);
	build_mcast(ctx, dp, bp);

	struct me *eg = me_find(ctx, 0xff19, dp->uni);

	if (eg && eg->t[1].n)
		dp->ds_egress_vid = be16(eg->t[1].d + 2) & 0x0fff;

	/* the router's WAN VLANs */
	dp->inet_proto = ctx->cfg.internet_proto;
	dp->wan2_proto = ctx->cfg.wan2_proto;
	dp->wan2_service = ctx->cfg.wan2_service;
	dp->inet_net = -1;
	dp->inet_filter = -1;
	if (ctx->cfg.internet_vlan >= 0)
		dp->inet_vid = ctx->cfg.internet_vlan ? ctx->cfg.internet_vlan : -1;
	else if (dp->ds_egress_vid > 0)
		dp->inet_vid = dp->ds_egress_vid;
	else {
		dp->inet_vid = -1;
		for (unsigned i = 0; i < dp->nvl; i++)
			if (dp->vl[i].uni_vid >= 1 && dp->vl[i].uni_vid <= 4094 && !dp->vl[i].double_tagged &&
			    dp->vl[i].action != G2425G_VLAN_DROP) {
				dp->inet_vid = dp->vl[i].uni_vid;
				break;
			}
	}
	{
		const struct g2425g_omci_vlan *v = vlan_for(dp, dp->inet_vid < 0 ? G2425G_VID_UNTAGGED
							    : (uint16_t)dp->inet_vid);

		dp->inet_omci = v && v->action != G2425G_VLAN_DROP;
		if (dp->inet_omci && v->net_vid != 0xffff)
			dp->inet_net = v->net_vid;
	}
	if (dp->inet_vid < 0 && ctx->cfg.internet_vlan < 0 && bp) {
		/* a hint for the setup page only: the WAN stays as the owner set it */
		dp->inet_filter = filter_vid(ctx, dp);
	}
	/* after the Internet VLAN is known: these never decide which one it is */
	if (bp)
		add_ani_vlans(ctx, dp);
	dp->wan2_vid = ctx->cfg.wan2_vlan;
	dp->wan2_omci = dp->wan2_vid > 0 && vid_passes(dp, (uint16_t)dp->wan2_vid);
	/* downstream multicast: the multicast operations profile's downstream
	 * TCI control (0 = leave the tag), then the vendor DS egress tag of the
	 * UNI (0xFF19) decide the VLAN the router sees it on */
	dp->mcast_vid = -1;
	if (dp->nmc) {
		if (dp->have_mop && dp->ds_tci[0] >= 1 && dp->ds_tci[0] <= 6 && (be16(dp->ds_tci + 1) & 0x0fff))
			dp->mcast_vid = be16(dp->ds_tci + 1) & 0x0fff;
		else if (dp->ds_egress_vid > 0)
			dp->mcast_vid = dp->ds_egress_vid;
		else
			dp->mcast_vid = dp->inet_vid;
	}
	return dp;
}

void dp_free(struct dp *dp)
{
	free(dp);
}

/* ---------------------------------------------------------------- JSON */

static void ip(FILE *f, uint32_t a)
{
	fprintf(f, "\"%u.%u.%u.%u\"", a >> 24, (a >> 16) & 0xff, (a >> 8) & 0xff, a & 0xff);
}

static void vid_json(FILE *f, uint16_t v)
{
	if (v == G2425G_VID_UNTAGGED)
		fputs("\"untagged\"", f);
	else if (v == G2425G_VID_ANY)
		fputs("\"any\"", f);
	else
		fprintf(f, "%u", v);
}

void dp_json(const struct dp *dp, FILE *f)
{
	static const char *const act[] = { "?", "translate", "push", "transparent", "drop" };
	static const char *const dir[] = { "?", "upstream", "downstream", "bidirectional" };
	static const char *const role[] = { "unicast", "broadcast", "multicast" };

	fprintf(f, "{\"version\":1,\"device\":\"" G2425G_PON_NETDEV "\",\"provisioned\":%s,\"mib_data_sync\":%u,"
		"\"uni\":%u,\"bridge\":%u,", dp->bridge && dp->ngem ? "true" : "false", dp->mib_sync, dp->uni,
		dp->bridge);
	fputs("\"tconts\":[", f);
	for (unsigned i = 0; i < dp->ntc; i++)
		fprintf(f, "%s{\"me\":%u,\"alloc_id\":%u}", i ? "," : "", dp->tc[i].me_id, dp->tc[i].alloc_id);
	fputs("],\"gem_ports\":[", f);
	for (unsigned i = 0; i < dp->ngem; i++) {
		const struct g2425g_omci_gem *g = &dp->gem[i];

		fprintf(f, "%s{\"me\":%u,\"port\":%u,\"direction\":\"%s\",\"role\":\"%s\"", i ? "," : "",
			dp->gem_me[i], g->port_id, dir[g->direction & 3], role[g->role % 3]);
		if (g->alloc_id != 0xffff)
			fprintf(f, ",\"alloc_id\":%u", g->alloc_id);
		if (g->us_priority_queue != 0xff)
			fprintf(f, ",\"priority\":%u", g->us_priority_queue);
		fputc('}', f);
	}
	fprintf(f, "],\"defaults\":{\"untagged\":\"%s\",\"single_tagged\":\"%s\",\"double_tagged\":\"%s\"},",
		dp->def_untagged ? dp->def_untagged : "pass", dp->def_single ? dp->def_single : "pass",
		dp->def_double ? dp->def_double : "pass");
	fputs("\"vlans\":[", f);
	for (unsigned i = 0; i < dp->nvl; i++) {
		const struct g2425g_omci_vlan *v = &dp->vl[i];

		fprintf(f, "%s{\"router_vid\":", i ? "," : "");
		vid_json(f, v->uni_vid);
		fprintf(f, ",\"double_tagged\":%s,\"action\":\"%s\"", v->double_tagged ? "true" : "false",
			act[v->action <= 4 ? v->action : 0]);
		if (v->action != G2425G_VLAN_DROP) {
			fputs(",\"network_vid\":", f);
			if (v->net_vid == 0xffff)
				fputs("null", f);
			else
				fprintf(f, "%u", v->net_vid);
			if (v->pcp_mode == G2425G_PCP_FIXED)
				fprintf(f, ",\"pcp\":%u", v->pcp);
			else
				fputs(",\"pcp\":\"copy\"", f);
			fputs(",\"gem_by_pcp\":[", f);
			for (int k = 0; k < 8; k++)
				fprintf(f, "%s%u", k ? "," : "", v->gem_by_pcp[k]);
			fputc(']', f);
		}
		fputc('}', f);
	}
	fputs("],\"ds_egress_vid\":", f);
	if (dp->ds_egress_vid >= 0)
		fprintf(f, "%d", dp->ds_egress_vid);
	else
		fputs("null", f);
	fputs(",\"wan\":[{\"name\":\"internet\",\"vid\":", f);
	if (dp->inet_vid >= 0)
		fprintf(f, "%d", dp->inet_vid);
	else
		fputs("null", f);
	fprintf(f, ",\"device\":\"" G2425G_PON_NETDEV "%s", dp->inet_vid >= 0 ? "." : "");
	if (dp->inet_vid >= 0)
		fprintf(f, "%d", dp->inet_vid);
	fprintf(f, "\",\"proto\":\"%s\",\"omci\":%s,\"network_vid\":", dp->inet_proto,
		dp->inet_omci ? "true" : "false");
	if (dp->inet_net >= 0)
		fprintf(f, "%d", dp->inet_net);
	else
		fputs("null", f);
	if (dp->inet_filter > 0)
		fprintf(f, ",\"filter_vid\":%d", dp->inet_filter);
	fputc('}', f);
	if (dp->wan2_vid > 0)
		fprintf(f, ",{\"name\":\"wan2\",\"vid\":%d,\"device\":\"" G2425G_PON_NETDEV ".%d\",\"proto\":\"%s\","
			"\"service\":\"%s\",\"omci\":%s%s}",
			dp->wan2_vid, dp->wan2_vid, dp->wan2_proto, dp->wan2_service, dp->wan2_omci ? "true" : "false",
			dp->wan2_omci ? "" : ",\"note\":\"no OLT rule passes this VLAN (local setting)\"");
	fputs("],\"multicast\":[", f);
	for (unsigned i = 0; i < dp->nmc; i++) {
		fprintf(f, "%s{\"gem_port\":%u,\"from\":", i ? "," : "", dp->mc[i].gem_port);
		ip(f, dp->mc[i].ip_start);
		fputs(",\"to\":", f);
		ip(f, dp->mc[i].ip_end);
		fputc('}', f);
	}
	fputs("],\"multicast_router_vid\":", f);
	if (dp->nmc && dp->mcast_vid > 0)
		fprintf(f, "%d", dp->mcast_vid);
	else
		fputs("null", f);
	fputs(",\"igmp\":", f);
	if (dp->have_mop)
		fprintf(f, "{\"profile\":%u,\"version\":%u,\"function\":%u,\"immediate_leave\":%u,"
			"\"upstream_tag_control\":%u,\"upstream_tci\":%u,\"upstream_rate\":%u,"
			"\"robustness\":%u,\"query_interval\":%u,\"query_max_response\":%u,"
			"\"unauthorized_join\":\"%s\",\"dynamic_acl_entries\":%u,"
			"\"downstream_tci\":[%u,%u,%u],\"max_bandwidth\":%u}",
			dp->mop_me, dp->igmp_version, dp->igmp_function, dp->immediate_leave, dp->us_tag_ctrl,
			dp->us_tci, dp->us_rate, dp->robustness, dp->query_interval, dp->query_max_resp,
			dp->unauth_join ? "forward" : "discard", dp->dyn_acl, dp->ds_tci[0], dp->ds_tci[1],
			dp->ds_tci[2], dp->max_bw);
	else
		fputs("null", f);
	fputs("}\n", f);
}

int dp_write(struct omci_ctx *ctx, const struct dp *dp)
{
	char tmp[200], path[200];
	FILE *f;
	int fd;

	snprintf(tmp, sizeof(tmp), "%s/datapath.json.new", ctx->cfg.state_dir);
	snprintf(path, sizeof(path), "%s/datapath.json", ctx->cfg.state_dir);
	fd = ram_open_write(tmp);
	if (fd < 0)
		return -1;
	f = fdopen(fd, "w");
	if (!f) {
		close(fd);
		return -1;
	}
	dp_json(dp, f);
	if (fclose(f))
		return -1;
	return rename(tmp, path);
}

/* the kernel side: one FLUSH .. COMMIT session */
int dp_push(const struct dp *dp, int fd)
{
	if (fd < 0)
		return -1;
	if (ioctl(fd, G2425G_OMCI_IOC_FLUSH) < 0)
		return -1;
	for (unsigned i = 0; i < dp->ntc; i++)
		if (ioctl(fd, G2425G_OMCI_IOC_TCONT, &dp->tc[i]) < 0)
			return -1;
	for (unsigned i = 0; i < dp->ngem; i++)
		if (ioctl(fd, G2425G_OMCI_IOC_GEM, &dp->gem[i]) < 0)
			return -1;
	for (unsigned i = 0; i < dp->nvl; i++)
		if (ioctl(fd, G2425G_OMCI_IOC_VLAN, &dp->vl[i]) < 0)
			return -1;
	for (unsigned i = 0; i < dp->nmc; i++)
		if (ioctl(fd, G2425G_OMCI_IOC_MCAST, &dp->mc[i]) < 0)
			return -1;
	return ioctl(fd, G2425G_OMCI_IOC_COMMIT);
}

/* the UCI side: a fixed script, run in the background (tests: counted only) */
#define APPLY_SCRIPT "/usr/libexec/g2425g-omci/apply"

int dp_run_apply(struct omci_ctx *ctx)
{
	pid_t pid;

	if (!ctx->cfg.apply)
		return 0;
	dp_spawns++;
	if (ctx->cfg.root[0])
		return 0;
	pid = fork();
	if (pid < 0)
		return -1;
	if (pid == 0) {
		char *const argv[] = { (char *)APPLY_SCRIPT, NULL };

		/* omcid ignores SIGCHLD; an ignored SIGCHLD survives exec and
		 * would make every wait in the script fail (ECHILD) */
		signal(SIGCHLD, SIG_DFL);
		execv(APPLY_SCRIPT, argv);
		_exit(127);
	}
	return 0;
}
