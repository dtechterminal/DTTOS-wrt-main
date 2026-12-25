// SPDX-License-Identifier: GPL-2.0-only
/*
 * /etc/config/g2425g-omci (and the identity in /etc/config/g2425g-gpon,
 * identity.c), read with a small UCI file parser so the daemon needs no
 * libuci and the host tests can run it unchanged. Read-only.
 */
#include <ctype.h>
#include <stdlib.h>
#include <string.h>
#include "omci.h"

void path_join(char *out, size_t n, const char *root, const char *path)
{
	snprintf(out, n, "%s%s", root ? root : "", path);
}

int hex_decode(const char *s, uint8_t *out, size_t max)
{
	size_t n = 0;
	int hi = -1;

	if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X'))
		s += 2;
	for (; *s; s++) {
		int v;

		if (*s == ' ' || *s == ':' || *s == '-')
			continue;
		if (!isxdigit((unsigned char)*s) || n >= max)
			return -1;
		v = isdigit((unsigned char)*s) ? *s - '0' : (tolower((unsigned char)*s) - 'a' + 10);
		if (hi < 0) {
			hi = v;
		} else {
			out[n++] = (uint8_t)(hi << 4 | v);
			hi = -1;
		}
	}
	return hi < 0 ? (int)n : -1;
}

/* next word of a UCI line: bare, 'single' or "double" quoted */
static char *word(char **p)
{
	char *s = *p, *o, q;

	while (*s == ' ' || *s == '\t')
		s++;
	if (!*s || *s == '#')
		return NULL;
	if (*s == '\'' || *s == '"') {
		char *start;

		q = *s++;
		start = o = s;
		while (*s && *s != q) {
			if (q == '"' && *s == '\\' && s[1])
				s++;
			*o++ = *s++;
		}
		if (*s)
			s++;
		*o = 0;
		*p = s;
		return start;
	}
	o = s;
	while (*s && *s != ' ' && *s != '\t')
		s++;
	if (*s)
		*s++ = 0;
	*p = s;
	return o;
}

int uci_lite_read(const char *path, uci_cb cb, void *arg)
{
	char line[512], stype[64] = "", sname[64] = "";
	FILE *f = fopen(path, "r");
	unsigned anon = 0;

	if (!f)
		return -1;
	while (fgets(line, sizeof(line), f)) {
		char *p = line, *kw, *a, *b;

		line[strcspn(line, "\r\n")] = 0;
		kw = word(&p);
		if (!kw)
			continue;
		if (!strcmp(kw, "config")) {
			a = word(&p);
			b = word(&p);
			snprintf(stype, sizeof(stype), "%s", a ? a : "");
			if (b && *b)
				snprintf(sname, sizeof(sname), "%s", b);
			else
				snprintf(sname, sizeof(sname), "@%.40s[%u]", stype, anon++);
			cb(arg, stype, sname, NULL, NULL);
			continue;
		}
		if (strcmp(kw, "option") && strcmp(kw, "list"))
			continue;
		a = word(&p);
		if (!a)
			continue;
		b = word(&p);
		cb(arg, stype, sname, a, b ? b : "");
	}
	fclose(f);
	return 0;
}

void config_defaults(struct config *cfg)
{
	static const struct sw_image stock[SW_IMAGES] = {
		{ "3FE49362IJJK17", 1, 1, 1 },
		{ "3FE49362IJJK06", 0, 0, 1 },
		{ "", 0, 0, 0 },
		{ "", 0, 0, 0 },
		{ "", 0, 0, 0 },
		{ "", 0, 0, 0 },
	};

	memset(cfg, 0, sizeof(*cfg));
	snprintf(cfg->state_dir, sizeof(cfg->state_dir), "%s", OMCI_STATE_DIR);
	cfg->apply = 1;
	cfg->reboot_action = 1;
	cfg->omci_me_quirk = 1;
	cfg->unknown_accept = 1;
	cfg->download_policy = 1;
	cfg->config_images = 1;
	snprintf(cfg->capture_dir, sizeof(cfg->capture_dir), "/tmp/g2425g-omci-captured");
	cfg->capture_max = 64u << 20;
	cfg->alarm_wan_down_bit = 0;
	cfg->alarm_auth_fail_bit = 2;
	snprintf(cfg->model, sizeof(cfg->model), "G-2425G-A");
	cfg->router_uni[0] = OMCI_ROUTER_UNI_DEFAULT;
	cfg->nrouter_uni = 1;
	cfg->internet_vlan = -1;
	snprintf(cfg->internet_proto, sizeof(cfg->internet_proto), "pppoe");
	cfg->wan2_vlan = 4052;
	snprintf(cfg->wan2_proto, sizeof(cfg->wan2_proto), "dhcp");
	snprintf(cfg->wan2_service, sizeof(cfg->wan2_service), "VOIP");
	for (unsigned i = 0; i < NLAN; i++)
		snprintf(cfg->lan_ifname[i], sizeof(cfg->lan_ifname[i]), "lan%u", i + 1);
	memcpy(cfg->sw, stock, sizeof(stock));
}

struct cfg_state {
	struct config *cfg;
	int img;			/* current image section's instance */
	struct override ov;		/* current override section */
	bool in_ov;
	bool router_uni_seen;
};

static bool truthy(const char *v)
{
	return !strcmp(v, "1") || !strcmp(v, "on") || !strcmp(v, "yes") || !strcmp(v, "true");
}

static void str(char *dst, size_t n, const char *v)
{
	snprintf(dst, n, "%s", v);
}

static void flush_override(struct cfg_state *st)
{
	if (st->in_ov && st->ov.attr && st->cfg->nov < MAX_OVERRIDE)
		st->cfg->ov[st->cfg->nov++] = st->ov;
	st->in_ov = false;
	memset(&st->ov, 0, sizeof(st->ov));
}

static void cfg_cb(void *arg, const char *stype, const char *sname, const char *opt, const char *v)
{
	struct cfg_state *st = arg;
	struct config *c = st->cfg;

	(void)sname;
	if (!opt) {
		flush_override(st);
		st->img = -1;
		if (!strcmp(stype, "override"))
			st->in_ov = true;
		return;
	}
	if (!strcmp(stype, "omci")) {
		if (!strcmp(opt, "debug"))
			c->debug = atoi(v);
		else if (!strcmp(opt, "apply"))
			c->apply = truthy(v);
		else if (!strcmp(opt, "reboot"))
			c->reboot_action = strcmp(v, "ignore") != 0;
		else if (!strcmp(opt, "omci_me_quirk"))
			c->omci_me_quirk = truthy(v);
		else if (!strcmp(opt, "unknown_me"))
			c->unknown_accept = strcmp(v, "reject") != 0;
		else if (!strcmp(opt, "download"))
			c->download_policy = strcmp(v, "refuse") != 0;
		else if (!strcmp(opt, "capture"))
			c->capture = truthy(v);
		else if (!strcmp(opt, "config_images"))
			c->config_images = truthy(v);
		else if (!strcmp(opt, "capture_dir"))
			str(c->capture_dir, sizeof(c->capture_dir), v);
		else if (!strcmp(opt, "capture_max"))
			c->capture_max = (uint32_t)strtoul(v, NULL, 0);
	} else if (!strcmp(stype, "profile")) {
		if (!strcmp(opt, "equipment_id"))
			str(c->equipment_id, sizeof(c->equipment_id), v);
		else if (!strcmp(opt, "mib"))
			/* rh802w: its name until 2026-12-25, in settings saved before */
			c->mib = !strcmp(v, "rh821gwv") || !strcmp(v, "rh802w") ?
				 MIB_RH821GWV : MIB_G2425G;
		else if (!strcmp(opt, "vendor_id"))
			str(c->onu_vendor, sizeof(c->onu_vendor), v);
		else if (!strcmp(opt, "product_code"))
			c->product_code = (uint16_t)strtoul(v, NULL, 0);
		else if (!strcmp(opt, "model"))
			str(c->model, sizeof(c->model), v);
		else if (!strcmp(opt, "iphost_mac_offset"))
			c->iphost_mac_offset = atoi(v);
		else if (!strcmp(opt, "alarm_wan_down_bit"))
			c->alarm_wan_down_bit = *v ? atoi(v) : -1;
		else if (!strcmp(opt, "alarm_auth_fail_bit"))
			c->alarm_auth_fail_bit = *v ? atoi(v) : -1;
		else if (!strcmp(opt, "router_uni")) {
			if (!st->router_uni_seen) {
				c->nrouter_uni = 0;
				st->router_uni_seen = true;
			}
			if (c->nrouter_uni < MAX_ROUTER_UNI)
				c->router_uni[c->nrouter_uni++] = (uint16_t)strtoul(v, NULL, 0);
		}
	} else if (!strcmp(stype, "image")) {
		if (!strcmp(opt, "instance")) {
			st->img = atoi(v);
			if (st->img >= 0 && st->img < SW_IMAGES)
				memset(&c->sw[st->img], 0, sizeof(c->sw[st->img]));
			else
				st->img = -1;
			return;
		}
		if (st->img < 0)
			return;
		if (!strcmp(opt, "version"))
			str(c->sw[st->img].version, sizeof(c->sw[st->img].version), v);
		else if (!strcmp(opt, "committed"))
			c->sw[st->img].committed = truthy(v);
		else if (!strcmp(opt, "active"))
			c->sw[st->img].active = truthy(v);
		else if (!strcmp(opt, "valid"))
			c->sw[st->img].valid = truthy(v);
	} else if (!strcmp(stype, "wan")) {
		if (!strcmp(opt, "internet_vlan"))
			c->internet_vlan = *v ? atoi(v) : -1;
		else if (!strcmp(opt, "internet_proto"))
			str(c->internet_proto, sizeof(c->internet_proto), v);
		else if (!strcmp(opt, "wan2_vlan"))
			c->wan2_vlan = *v ? atoi(v) : 0;
		else if (!strcmp(opt, "wan2_proto"))
			str(c->wan2_proto, sizeof(c->wan2_proto), v);
		else if (!strcmp(opt, "wan2_service"))
			str(c->wan2_service, sizeof(c->wan2_service), v);
		else if (!strcmp(opt, "lan_ifnames")) {
			char buf[128], *save = NULL, *t;
			unsigned i = 0;

			str(buf, sizeof(buf), v);
			for (t = strtok_r(buf, " ", &save); t && i < NLAN; t = strtok_r(NULL, " ", &save))
				str(c->lan_ifname[i++], sizeof(c->lan_ifname[0]), t);
		}
	} else if (!strcmp(stype, "override") && st->in_ov) {
		if (!strcmp(opt, "class"))
			st->ov.cls = (uint16_t)strtoul(v, NULL, 0);
		else if (!strcmp(opt, "instance"))
			st->ov.inst = (uint16_t)strtoul(v, NULL, 0);
		else if (!strcmp(opt, "attribute"))
			st->ov.attr = (uint8_t)strtoul(v, NULL, 0);
		else if (!strcmp(opt, "value")) {
			int n = hex_decode(v, st->ov.v, sizeof(st->ov.v));

			st->ov.len = n > 0 ? (uint8_t)n : 0;
		}
	}
}

void config_load(struct omci_ctx *ctx)
{
	char root[sizeof(ctx->cfg.root)], path[300];
	struct cfg_state st = { .img = -1 };

	snprintf(root, sizeof(root), "%s", ctx->cfg.root);
	config_defaults(&ctx->cfg);
	snprintf(ctx->cfg.root, sizeof(ctx->cfg.root), "%s", root);
	st.cfg = &ctx->cfg;
	path_join(path, sizeof(path), root, "/etc/config/g2425g-omci");
	uci_lite_read(path, cfg_cb, &st);
	flush_override(&st);
	if (root[0]) {
		/* tests: keep state under the test root */
		char s[sizeof(ctx->cfg.state_dir)];

		snprintf(s, sizeof(s), "%.120s/run", root);
		memcpy(ctx->cfg.state_dir, s, sizeof(s));
	}
}
