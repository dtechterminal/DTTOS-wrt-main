/* See test.sh. Every frame is sent through one of three ways, as in the router:
 * the normal one (each device counts it), the flowtable (the processor sends it
 * from port to port) and the chip. In the end each device must show what was sent
 * through it, whatever the way.
 */
#include <net/flow_path.h>
#include "flow_path.c"

struct flow_offload { struct flow_path path[FLOW_OFFLOAD_DIR_MAX]; };
#include "path_count.h"
#include "add32.h"

/* ---- econet_ppe.h and econet_ppe_offload.c, as far as the accounting uses them */
#define EN75_PPE_ACNT_GROUPS 64
#define EN75_PPE_ACNT_NONE 0
#define EN75_FOE_STATE_BIND 2
enum { EN75_DIAG_ACNT_ROTATE, EN75_DIAG_COUNT };
enum { EN75_FLOW_PENDING = 1, EN75_FLOW_COMMITTED };
struct en75_foe_entry { u32 ib1, ib2; };
struct en75_acct_path;
struct en75_flow_entry {
	struct en75_foe_entry foe; u32 hash; int state; u8 acnt;
	struct list_head acnt_node; u64 acnt_bytes, acnt_packets; u16 acnt_l2_len;
	struct en75_acct_path *path;
};
struct en75_ppe {
	struct en75_flow_entry *acnt_owner[EN75_PPE_ACNT_GROUPS];
	struct list_head acnt_wait; unsigned int acnt_groups;
	struct list_head acct_paths; struct en75_acct_path *acnt_path[EN75_PPE_ACNT_GROUPS];
	u32 diag[EN75_DIAG_COUNT];
};
/* the chip: one table word and one group counter each */
static u32 foe_ib2[4096];
static struct { u64 bytes, packets; } group[EN75_PPE_ACNT_GROUPS];
static void en75_ppe_acnt_read(struct en75_ppe *ppe, unsigned int g, u64 *b, u64 *p)
{ *b = group[g].bytes; *p = group[g].packets; group[g].bytes = group[g].packets = 0; }
static void en75_foe_entry_set_acnt(struct en75_foe_entry *e, u8 g) { e->ib2 = g; }
static u32 *en75_foe_entry_ib2(struct en75_foe_entry *e) { return &e->ib2; }
static bool en75_ppe_slot_matches(struct en75_ppe *ppe, u32 h, const struct en75_foe_entry *e, u32 s) { return true; }
static void __en75_ppe_foe_write_word(struct en75_ppe *ppe, u32 h, unsigned int w, u32 v) { foe_ib2[h] = v; }
#include "econet_ppe_acct.h"

/* ---- the devices */
static struct net net;
static struct net_device *devs[32];
static struct { u64 rx, tx, rxp, txp; } want[32];
static u32 ndev;
struct net_device *dev_get_by_index_rcu(struct net *n, u32 i) { return i < 32 ? devs[i] : NULL; }
enum kind { PORT, VLAN, BRIDGE, PPP };
static struct net_device *dev(const char *name, enum kind k, struct net_device *down)
{
	struct net_device *d = calloc(1, sizeof(*d));

	d->name = name; d->ifindex = ++ndev; d->down = down; devs[ndev] = d;
	d->type = k == PPP ? ARPHRD_PPP : ARPHRD_ETHER;
	d->vlan = k == VLAN;
	if (k == VLAN)
		d->vlan_pcpu_stats = calloc(1, sizeof(*d->vlan_pcpu_stats));
	else if (k != PORT) {
		d->pcpu_stat_type = NETDEV_PCPU_STAT_TSTATS;
		d->tstats = calloc(1, sizeof(*d->tstats));
	}
	return d;
}
static enum kind kind(const struct net_device *d)
{ return d->vlan ? VLAN : d->type == ARPHRD_PPP ? PPP : d->tstats ? BRIDGE : PORT; }
static void stat(const struct net_device *d, u64 *v)
{
	if (d->vlan) { struct vlan_pcpu_stats *s = d->vlan_pcpu_stats; v[0] = s->rx_bytes; v[1] = s->tx_bytes; v[2] = s->rx_packets; v[3] = s->tx_packets; }
	else { struct pcpu_sw_netstats *s = d->tstats; v[0] = s->rx_bytes; v[1] = s->tx_bytes; v[2] = s->rx_packets; v[3] = s->tx_packets; }
}

/* as nft_dev_path_info() walks down from the routed device */
static struct flow_path walk(struct net_device *top)
{
	struct flow_path p = {};
	bool out = false;

	for (; kind(top) != PORT; top = top->down) {
		bool br = kind(top) == BRIDGE;

		flow_path_push(&p, br ? DEV_PATH_BRIDGE : kind(top) == PPP ? DEV_PATH_PPPOE : DEV_PATH_VLAN, top, br && !out);
		out |= !br;
	}
	return p;
}

/* What the stack itself counts on the way (vlan_core.c, ppp_generic.c, br_input.c,
 * br_device.c): @from: the devices above and with this one are passed. */
static void stack(struct net_device *top, unsigned int ip, bool tx, bool count, struct net_device *from)
{
	struct net_device *d;
	unsigned int l2 = 0;
	bool on = !from;

	for (d = top; kind(d) != PORT; d = d->down) {
		unsigned int len = ip + l2 + (tx && kind(d) != PPP ? ETH_HLEN : 0);

		on |= d == from;
		if (kind(d) == PPP)
			l2 += PPPOE_SES_HLEN;
		if (!count) {
			if (tx) { want[d->ifindex].tx += len; want[d->ifindex].txp++; }
			else { want[d->ifindex].rx += len; want[d->ifindex].rxp++; }
		} else if (on) {
			flow_path_dev_add(&net, d->ifindex, tx, 1, len);
		}
	}
}

/* ---- flows */
struct way { struct flow_offload f; struct net_device *in, *out; struct en75_flow_entry *e; };
static struct en75_ppe ppe;
static u32 slots;
static void way(struct way *w, struct net_device *in, struct net_device *out)
{
	memset(w, 0, sizeof(*w));
	w->in = in; w->out = out;
	w->f.path[0] = walk(out);	/* this direction goes out there */
	w->f.path[1] = walk(in);
}
static void normal(struct way *w, unsigned int ip)
{
	stack(w->in, ip, false, false, NULL); stack(w->out, ip, true, false, NULL);
	stack(w->in, ip, false, true, NULL); stack(w->out, ip, true, true, NULL);
}
static void flowtable(struct way *w, unsigned int ip)
{
	struct sk_buff skb = { ip };
	struct net_device *d = w->out;

	stack(w->in, ip, false, false, NULL); stack(w->out, ip, true, false, NULL);
	nf_flow_path_count(&net, &w->f, 0, &skb);
	/* dev_queue_xmit() on the first VLAN or PPPoE device, else on the port */
	while (kind(d) == BRIDGE)
		d = d->down;
	if (kind(d) != PORT)
		stack(d, ip, true, true, NULL);
}
static void bind(struct way *w)
{
	struct en75_acct_path *new = calloc(1, sizeof(*new));
	struct net_device *d;

	w->e = calloc(1, sizeof(*w->e));
	w->e->hash = slots++ % 4096;
	w->e->state = EN75_FLOW_PENDING;
	INIT_LIST_HEAD(&w->e->acnt_node);
	w->e->acnt_l2_len = ETH_HLEN;
	for (d = w->out; kind(d) != PORT; d = d->down)
		w->e->acnt_l2_len += kind(d) == VLAN ? VLAN_HLEN : kind(d) == PPP ? PPPOE_SES_HLEN : 4;
	new->in = w->f.path[1]; new->out = w->f.path[0]; new->l2_len = w->e->acnt_l2_len;
	w->e->path = en75_acct_path_get(&ppe, new);
	if (w->e->path != new)
		free(new);
	/* en75_ppe_offload_rx_commit() */
	en75_acnt_bound(&ppe, w->e);
	foe_ib2[w->e->hash] = en75_acnt_live(w->e);
	w->e->state = EN75_FLOW_COMMITTED;
}
static void chip(struct way *w, unsigned int ip)
{
	u32 g = foe_ib2[w->e->hash];

	stack(w->in, ip, false, false, NULL); stack(w->out, ip, true, false, NULL);
	group[g].bytes += ip + w->e->acnt_l2_len;
	group[g].packets++;
}
static void unbind(struct way *w)
{
	w->e->state = EN75_FLOW_PENDING;
	en75_acnt_release(&ppe, w->e);
	en75_acct_path_put(w->e->path);
	free(w->e);
	w->e = NULL;
}
static void tick(void)		/* en75_acct_work() */
{
	struct en75_acct_path got;
	unsigned int g;

	for (g = 1; g < EN75_PPE_ACNT_GROUPS; g++)
		en75_acct_collect(&ppe, g);
	while (en75_acct_next(&ppe, &got)) {
		flow_path_rx(&net, &got.in, got.packets, got.bytes);
		flow_path_tx(&net, &got.out, got.out.num, got.packets, got.bytes);
	}
}

/* ---- */
static int bad, good;
static void ok(bool v, const char *what) { printf("%s %s\n", v ? "PASS" : "FAIL", what); if (v) good++; else bad++; }
static bool all_true(void)
{
	bool r = true;
	u32 i;

	for (i = 1; i <= ndev; i++) {
		u64 v[4];

		if (kind(devs[i]) == PORT)
			continue;
		stat(devs[i], v);
		if (v[0] != want[i].rx || v[1] != want[i].tx || v[2] != want[i].rxp || v[3] != want[i].txp) {
			printf("     %s: rx %llu of %llu, tx %llu of %llu\n", devs[i]->name, (unsigned long long)v[0],
			       (unsigned long long)want[i].rx, (unsigned long long)v[1], (unsigned long long)want[i].tx);
			r = false;
		}
	}
	return r;
}
static unsigned int incomplete(void)
{
	struct en75_acct_path *p;
	unsigned int n = 0;

	list_for_each_entry(p, &ppe.acct_paths, node)
		n += en75_acct_incomplete(p);
	return n;
}
static unsigned int rnd(unsigned int n) { static u32 x = 1; x = x * 69069 + 1; return (x >> 16) % n; }

/* N connections each to LAN and WiFi devices over @wan; LAN ones are bound */
static void household(struct net_device *wan, struct net_device *lan, struct net_device *wifi, int n)
{
	struct way *d = calloc(n, sizeof(*d)), *u = calloc(n, sizeof(*u)), wd, wu;
	int i, k;

	for (i = 0; i < n; i++) {
		way(&d[i], wan, lan); way(&u[i], lan, wan);
		normal(&u[i], 60); normal(&d[i], 60);		/* the first packets */
		flowtable(&u[i], 52); flowtable(&d[i], 1500);	/* until it is bound */
		bind(&d[i]); bind(&u[i]);
	}
	way(&wd, wan, wifi); way(&wu, wifi, wan);
	for (k = 0; k < 20000; k++) {
		i = rnd(n);
		chip(&d[i], 1500 - rnd(900));
		if (k % 2) chip(&u[i], 52 + rnd(200));
		flowtable(&wd, 1500); if (k % 2) flowtable(&wu, 52);	/* WiFi: never in the chip */
		if (k % 97 == 0) { u64 b, p; en75_acnt_stats(&ppe, d[rnd(n)].e, &b, &p); }	/* conntrack asks */
		if (k % 500 == 0) tick();
		if (k % 701 == 0) { unbind(&d[i]); flowtable(&d[i], 1400); bind(&d[i]); }	/* aged out, bound again */
	}
	/* the fibre drops or its map changes: every flow is unbound at once */
	for (i = 0; i < n; i++) { chip(&d[i], 1000); unbind(&d[i]); unbind(&u[i]); normal(&d[i], 700); }
	tick();
	free(d); free(u);
}

int main(int argc, char **argv)
{
	struct net_device *pon0 = dev("pon0", PORT, NULL), *lan1 = dev("lan1", PORT, NULL), *wl = dev("phy0-ap0", PORT, NULL), *lan4 = dev("lan4", PORT, NULL);
	struct net_device *line = dev("pon0.3501", VLAN, pon0);
	struct net_device *br = dev("br-lan", BRIDGE, lan1), *brw = br;
	struct net_device wifi = *br;		/* the same bridge, seen from the WiFi */
	struct net_device *pvlan, *ppp, *svlan, *wanbr;
	unsigned long long r[8];
	u64 sum[4] = {}, soft;
	u32 last[4] = {}, off[4], first[8], i;
	char l[256];
	FILE *f;
	int rows = 0;

	(void)brw; (void)argc;
	wifi.down = wl;
	INIT_LIST_HEAD(&ppe.acnt_wait);
	INIT_LIST_HEAD(&ppe.acct_paths);
	ppe.acnt_groups = EN75_PPE_ACNT_GROUPS - 1;

	household(line, br, &wifi, 8);
	ok(want[line->ifindex].rx > 40000000 && all_true(), "fibre, VLAN 3501, DHCP, NAT: LAN and WiFi, both directions, every byte once");
	household(line, br, &wifi, 400);
	ok(all_true(), "the same with 800 flows for 63 groups");
	ok(list_empty(&ppe.acct_paths) && list_empty(&ppe.acnt_wait), "nothing is left when the connections are over");
	for (i = 1; i < EN75_PPE_ACNT_GROUPS && !ppe.acnt_owner[i] && !ppe.acnt_path[i]; i++) ;
	ok(i == EN75_PPE_ACNT_GROUPS, "and every group is free again");

	pvlan = dev("pon0.3502", VLAN, pon0); ppp = dev("pppoe-wan", PPP, pvlan);
	household(ppp, br, &wifi, 100);
	ok(all_true(), "PPPoE in a VLAN on the fibre, next to the other line");
	svlan = dev("lan4.7", VLAN, lan4);
	household(svlan, br, &wifi, 100);
	ok(all_true(), "a VLAN on a LAN socket");
	wanbr = dev("br-wan", BRIDGE, dev("pon0.3503", VLAN, pon0));
	household(wanbr, br, &wifi, 20);
	ok(all_true(), "a line behind a bridge on a VLAN");

	{	/* more ways than shared groups: said, not guessed */
		static struct way w[40], more;
		static struct net_device *v[40];

		for (i = 0; i < 20; i++) { v[i] = calloc(1, sizeof(*v[i])); *v[i] = *line; v[i]->ifindex = 100 + i; }
		for (i = 0; i < 40; i++) { way(&w[i], i < 20 ? v[i] : br, i < 20 ? br : v[i - 20]); bind(&w[i]); }
		ok(incomplete() == 40 - EN75_ACCT_SHARED, "a way without a shared group is reported as not counted");
		for (i = 0; i < 20; i++) unbind(&w[i]);
		tick();
		jiffies += 61 * HZ; tick();
		ok(incomplete() > 0, "a minute later it still is, for who asks once a minute");
		jiffies += 100 * HZ; tick();
		ok(incomplete() == 0, "and then no longer, as a group is free again");
		way(&more, line, br); bind(&more); chip(&more, 1000); unbind(&more);
		for (i = 20; i < 40; i++) unbind(&w[i]);
		tick(); tick();
		ok(list_empty(&ppe.acct_paths), "all gone");
		ok(all_true(), "the counters are still true");
	}

	/* the recorded port, moved to just below the end of 32 bits */
	f = fopen(argv[1], "r");
	while (f && fgets(l, sizeof(l), f)) {
		if (l[0] == '#' || sscanf(l, "%llu %llu %llu %llu %llu %llu %llu %llu", r, r+1, r+2, r+3, r+4, r+5, r+6, r+7) != 8)
			continue;
		if (!rows++)
			for (i = 0; i < 8; i++) { first[i] = r[i]; if (i < 4) { off[i] = 0xffffffffu - r[i] - (i % 2 ? 900 : 5); last[i] = r[i] + off[i]; } }
		for (i = 0; i < 4; i++)
			en75_acct_add32(&sum[i], &last[i], (u32)r[i] + off[i]);
	}
	ok(rows > 8 && sum[0] == r[0] - first[0] && sum[1] == r[1] - first[1] && sum[2] == r[2] - first[2] && sum[3] == r[3] - first[3],
	   "recorded fibre port: right across the end of 32 bits");
	soft = r[5] - first[5];
	ok(sum[1] > soft && sum[0] >= r[4] - first[4], "and it has more than the processor saw");
	sum[1] = 0; last[1] = 0;
	for (i = 1; i <= 30; i++)
		en75_acct_add32(&sum[1], &last[1], (u32)(i * 625000000ull));
	ok(sum[1] == 30 * 625000000ull, "a minute at 2.5 Gbit/s, read every two seconds");

	printf("%d passed, %d failed\n", good, bad);
	return bad ? 1 : 0;
}
