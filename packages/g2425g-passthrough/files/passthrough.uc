// SPDX-License-Identifier: GPL-2.0-only
//
// g2425g.passthrough: PPPoE passthrough of the WAN. This router dials PPPoE on
// the fibre VLAN and hands the ISP's address X to the router behind LAN port
// VLAN <downstream> by DHCP, and the delegated IPv6 prefix by DHCPv6. No NAT,
// no filtering: the router behind is the firewall.
//
// Pure functions and constants (the uci functions take a cursor); the root
// command /usr/sbin/g2425g-passthrough does the work. The protocol name and
// "is the WAN in passthrough" are g2425g.voice's (WAN_PASSTHROUGH_PROTO,
// wan_passthrough()). Everything else about it has its one home here:
//
//   TABLE, PREF..PREF+PREF_SPAN-1   routing table and rule priorities, apart
//        from the voice VLANs' tables (g2425g.cwmp voip_table(): 1000 + VLAN)
//        and multi-WAN's tables and rules (201.., 2000..)
//   STATE_DIR    state.json (what is set up), pd.json (the prefix server's),
//        leases.<X>, trial (the deadline), lock
//   gateway(x)   the stand-in gateway and prefix length offered with X
//   next_state() what the state becomes, from netifd's answers
//   plan()       the ip commands and /proc values for a state
//   stage(), unstage()   the UCI changes, and their undo list
'use strict';

import { WAN_PASSTHROUGH_PROTO, wan_passthrough, wan_bridge } from 'g2425g.voice';

export const TABLE = 6051;
export const PREF = 1500;
export const PREF_SPAN = 10;
export const STATE_DIR = '/var/run/g2425g-passthrough';

/* the netifd interfaces: the WAN, its DHCPv6 half (made by netifd's ppp6-up)
 * and the port to the router behind */
export const WAN = 'wan';
export const WAN6 = `${WAN}_6`;
export const LAN = 'ptlan';
/* the firewall zones: WAN's and LAN's */
export const ZONE_WAN = 'ptwan';
export const ZONE_LAN = LAN;

/* seconds an address or a prefix is kept for the router behind after the
 * session dropped. The prefix comes back later than the address */
export const GRACE = 15;
export const GRACE6 = 30;
/* dnsmasq's shortest lease: how fast the router behind sees a new address */
export const LEASE = '2m';
export const MTU = 1492;
/* keeps an IPv4 address on the PPP interface once X is taken off it: without
 * one the kernel drops the interface's routes. Link scope, never routed */
export const PLACEHOLDER = '169.254.40.51';
/* the routes that catch what has no better one: worse than any other */
const LAST = '4000';
const DEFAULT6 = '1025';
const OLD_MAX = 4;
const FOREVER = 0xffffffff;
/* the undo list's option: the web UI's (cortex/set.js SAVED_OPT) */
export const SAVED = 'cortex_saved';

export function valid_dev(d) {
	return type(d) == 'string' && match(d, /^[A-Za-z0-9][A-Za-z0-9._-]{0,14}$/) != null;
};

export function valid_ip4(a) {
	return type(a) == 'string' && match(a, /^[0-9]{1,3}(\.[0-9]{1,3}){3}$/) != null && length(iptoarr(a) ?? []) == 4;
};

function valid_pfx6(a, len) {
	return type(a) == 'string' && index(a, ':') >= 0 && length(iptoarr(a) ?? []) == 16 && len >= 16 && len <= 64;
}

const num = (b) => b[0] * 16777216 + b[1] * 65536 + b[2] * 256 + b[3];
const ip4 = (n) => join('.', map([ 16777216, 65536, 256, 1 ], (d) => (n / d) % 256));

/*
 * The subnet to offer X in: a /24, or the longest shorter prefix in which X is
 * a host address (ISPs do give out .0 and .255). The gateway is the first
 * host in it, the second when X is the first.
 * -> { gw, len, mask } or null
 */
export function gateway(x) {
	if (!valid_ip4(x))
		return null;

	let n = num(iptoarr(x));

	for (let len = 24; len >= 8; len--) {
		let size = 1 << (32 - len);
		let net = n - n % size;

		if (n == net || n == net + size - 1)
			continue;

		return { gw: ip4(net + (n == net + 1 ? 2 : 1)), len, mask: ip4(4294967296 - size) };
	}

	return null;
};

/*
 * The state after netifd's answers. prev: the last state or null; cfg:
 * wan_passthrough()'s answer; wan, wan6: "network.interface.<name> status" or
 * null; now: uptime in seconds.
 * -> { state, flush, again }
 * state (state.json): { up, x, gw, len, mask, dns, ppp, downstream, session,
 *   since, lost4, lost6, prefix, preferred, valid, at, old }. up stays true
 *   for GRACE seconds after a drop. The root command adds mtu (the session's)
 *   and port_mtu (the port's before). since, at and lost* are uptimes; preferred
 *   and valid are the seconds left at "at"; old: prefixes to take back.
 * flush: addresses whose connections must go, "all" for every one. A new
 *   session has a new PPPoE session ID, and flows in the hardware keep using
 *   the old one until their connection is gone (no masquerading here, which
 *   would do that by itself). IPv6 needs "all": the kernel's flush takes one
 *   address, not a prefix.
 * again: look again in so many seconds, or null
 */
export function next_state(prev, cfg, wan, wan6, now) {
	let s = { up: false, x: null, prefix: null, old: [], ...(prev ?? {}) };
	let flush = {}, again = [];
	let x = wan?.data?.pt_x;
	let g = wan?.up && valid_dev(wan.l3_device) ? gateway(x) : null;

	s.downstream = cfg.downstream;
	if (g) {
		let session = wan.data.pt_session ?? '';

		if (s.x != x || s.session != session) {
			if (s.x) flush[s.x] = true;
			flush[x] = true;
			if (s.prefix) flush.all = true;
			s.since = now;
		}
		s = { ...s, ...g, up: true, x, session, ppp: wan.l3_device, lost4: null,
			dns: uniq(filter([ wan.data.pt_dns1, wan.data.pt_dns2 ], valid_ip4)) };
	}
	else if (s.up) {
		if (s.lost4 == null) {
			s.lost4 = now;
			/* flows in the hardware outlive the session otherwise. There is
			 * no way to name a prefix's: all of them */
			flush[s.x] = true;
			if (s.prefix) flush.all = true;
		}
		if (now - s.lost4 >= GRACE)
			s.up = false;
		else
			push(again, s.lost4 + GRACE - now);
	}

	let p = g && wan6?.up ? filter(wan6['ipv6-prefix'] ?? [], (e) => valid_pfx6(e?.address, +e?.mask))[0] : null;
	let pfx = p ? `${p.address}/${p.mask}` : null;
	let retire = () => {
		s.old = slice(uniq([ s.prefix, ...s.old ]), 0, OLD_MAX);
		flush.all = true;
	};

	if (pfx) {
		if (s.prefix && s.prefix != pfx)
			retire();
		s = { ...s, prefix: pfx, preferred: p.preferred ?? FOREVER, valid: p.valid ?? FOREVER, at: now, lost6: null,
			old: filter(s.old, (o) => o != pfx) };
	}
	else if (s.prefix) {
		s.lost6 ??= now;
		if (now - s.lost6 >= GRACE6) {
			retire();
			s = { ...s, prefix: null, preferred: 0, valid: 0, at: now, lost6: null };
		}
		else {
			push(again, s.lost6 + GRACE6 - now);
		}
	}

	return { state: s, flush: flush.all ? [ 'all' ] : keys(flush), again: length(again) ? min(...again) : null };
};

/*
 * What sets up state s, prev being the state before it (or null).
 * -> { rules, cmds, proc }, to be done so: rules that are not wanted go, cmds,
 * proc, the missing rules come
 * rules: the whole wanted list, [ family, pref, selector... ]
 * cmds: { cmd: [ 'ip', ... ], may_fail } in order
 * proc: [ path under /proc/sys/net, value ]
 *
 * Rules by interface serve forwarded packets. The kernel's reverse lookup for
 * flow offload and the packets this router sends itself (DHCP answers, "too
 * big") have no such interface: those need the ones by address.
 */
export function plan(s, prev) {
	let t = '' + TABLE, ds = s.downstream;
	let rules = [], cmds = [];
	let v = (f, may_fail, ...a) => push(cmds, { cmd: [ 'ip', `-${f}`, ...a ], may_fail });
	/* silent while the session may come back, "unreachable" once it is gone */
	let last = s.up ? 'blackhole' : 'unreachable';
	/* the PPP interface is there */
	let live = s.up && s.lost4 == null;

	if (s.x) {
		/* what was the address's or the port's goes before the new comes:
		 * an ISP may give another address and prefix at every session */
		if (prev?.x && (prev.x != s.x || prev.downstream != ds)) {
			v(4, true, 'route', 'flush', 'table', t);
			v(4, true, 'addr', 'del', `${prev.gw}/32`, 'dev', prev.downstream);
			if (prev.port_mtu && prev.downstream != ds)
				v(4, true, 'link', 'set', 'dev', prev.downstream, 'mtu', '' + prev.port_mtu);
		}
		/* with the prefix server's route */
		if (prev?.prefix && prev.prefix != s.prefix)
			v(6, true, 'route', 'flush', 'table', t, 'exact', prev.prefix);
		if (live) {
			v(4, false, 'addr', 'replace', `${PLACEHOLDER}/32`, 'dev', s.ppp, 'scope', 'link');
			v(4, false, 'addr', 'flush', 'dev', s.ppp, 'scope', 'global');
		}
		/* the session's MTU on the port as well: fw4's MSS clamping looks the
		 * way back up without the address, so for packets from the ISP it
		 * would find this router's own way out and its 1500 */
		v(4, false, 'link', 'set', 'dev', ds, 'mtu', '' + (s.mtu ?? MTU), 'up');
		v(4, false, 'addr', 'replace', `${s.gw}/32`, 'dev', ds);
		v(4, false, 'route', 'replace', `${s.x}/32`, 'dev', ds, 'table', t);
		if (live)
			v(4, false, 'route', 'replace', 'default', 'dev', s.ppp, 'table', t);
		v(4, false, 'route', 'replace', last, 'default', 'metric', LAST, 'table', t);

		push(rules, [ 4, PREF, 'iif', s.ppp ], [ 4, PREF + 1, 'iif', ds ], [ 4, PREF + 2, 'to', `${s.x}/32` ],
			[ 4, PREF + 3, 'from', `${s.gw}/32` ], [ 4, PREF + 4, 'from', `${s.x}/32` ]);
	}

	if (s.prefix) {
		/* the prefix server adds the real route; until then nothing may go
		 * back to the ISP by the default route */
		v(6, false, 'route', 'replace', 'unreachable', s.prefix, 'metric', LAST, 'table', t);
		if (live)
			v(6, false, 'route', 'replace', 'default', 'dev', s.ppp, 'metric', DEFAULT6, 'table', t);
		push(rules, [ 6, PREF + 2, 'to', s.prefix ], [ 6, PREF + 4, 'from', s.prefix ]);
	}
	if (s.x) {
		v(6, true, 'route', 'del', 'default', 'metric', LAST, 'table', t);
		v(6, true, 'route', 'add', last, 'default', 'metric', LAST, 'table', t);
		push(rules, [ 6, PREF, 'iif', s.ppp ], [ 6, PREF + 1, 'iif', ds ]);
	}

	return { rules, cmds, proc: s.x ? [
		/* answers ARP for the other hosts of X's borrowed subnet, at once */
		[ `ipv4/conf/${ds}/proxy_arp`, '1' ],
		[ `ipv4/neigh/${ds}/proxy_delay`, '0' ],
		[ `ipv4/conf/${ds}/send_redirects`, '0' ],
		[ `ipv4/conf/${ds}/rp_filter`, '0' ],
		...(live ? [ [ `ipv4/conf/${s.ppp}/rp_filter`, '0' ] ] : [])
	] : [] };
};

/* what takes state s away again (the rules: all of PREF..): as plan() */
export function unplan(s) {
	let t = '' + TABLE, ds = s?.downstream;
	let cmds = [ { cmd: [ 'ip', '-4', 'route', 'flush', 'table', t ], may_fail: true },
		{ cmd: [ 'ip', '-6', 'route', 'flush', 'table', t ], may_fail: true } ];

	if (s?.gw)
		push(cmds, { cmd: [ 'ip', '-4', 'addr', 'del', `${s.gw}/32`, 'dev', ds ], may_fail: true });

	/* bridge mode needs the port's full size again */
	if (s?.port_mtu)
		push(cmds, { cmd: [ 'ip', '-4', 'link', 'set', 'dev', ds, 'mtu', '' + s.port_mtu ], may_fail: true });

	return { rules: [], cmds, proc: ds ? [ [ `ipv4/conf/${ds}/proxy_arp`, '0' ] ] : [] };
};

export const lease_file = (s) => `${STATE_DIR}/leases.${s.x}`;

/* the private DHCP server of state s: one address, one lease */
export function dhcp_cmd(s, mtu) {
	return [ '/usr/sbin/dnsmasq', '--keep-in-foreground', '--conf-file=/dev/null', '--port=0',
		`--interface=${s.downstream}`, '--bind-interfaces', '--except-interface=lo',
		`--pid-file=${STATE_DIR}/dnsmasq.pid`, `--dhcp-leasefile=${lease_file(s)}`,
		'--dhcp-authoritative', '--no-ping', '--dhcp-ignore-clid', '--dhcp-lease-max=1',
		`--dhcp-range=${s.x},${s.x},${s.mask},${LEASE}`, `--dhcp-option=3,${s.gw}`,
		...(length(s.dns) ? [ `--dhcp-option=6,${join(',', s.dns)}` ] : []),
		`--dhcp-option=26,${mtu ?? MTU}` ];
};

/* --- UCI -------------------------------------------------------------- */

const list = (v) => type(v) == 'array' ? v : filter(split(v ?? '', /[ \t]+/), (x) => x != '');
const base = (d) => split(d ?? '', '.')[0];

function sections(c, conf, stype) {
	let l = [];

	c.foreach(conf, stype, (s) => { push(l, s); });

	return l;
}

/* the sections stage() makes: removed again by unstage() */
function made(ds, v6) {
	/* no connection helpers: they belong to the firewall behind, and keep a
	 * connection out of the hardware */
	let drop = { input: 'DROP', output: 'ACCEPT', forward: 'DROP', mtu_fix: '1', auto_helper: '0' };
	let rule = (name, src, o) => ({ '.type': 'rule', name, src, target: 'ACCEPT', ...o });

	return {
		network: {
			[LAN]: { '.type': 'interface', proto: 'none', device: ds }
		},
		dhcp: {
			/* announces this router as the IPv6 gateway, no addresses: the
			 * router behind has the whole prefix */
			[LAN]: { '.type': 'dhcp', interface: LAN, dhcpv4: 'disabled', dhcpv6: 'disabled', ra: v6 ? 'server' : 'disabled',
				ra_default: '2', ra_slaac: '0', ra_dns: '0', ra_mtu: '' + MTU, ra_flags: [ 'managed-config', 'other-config' ] }
		},
		firewall: {
			pt_zone_wan: { '.type': 'zone', name: ZONE_WAN, network: [ WAN ], masq: '0', ...drop },
			pt_zone_lan: { '.type': 'zone', name: ZONE_LAN, network: [ LAN ], ...drop },
			/* both ways and unfiltered: the router behind is the firewall */
			pt_out: { '.type': 'forwarding', src: ZONE_LAN, dest: ZONE_WAN },
			pt_in: { '.type': 'forwarding', src: ZONE_WAN, dest: ZONE_LAN },
			pt_dhcp: rule('Passthrough-DHCP', ZONE_LAN, { proto: 'udp', dest_port: '67', family: 'ipv4' }),
			/* ICMP and ICMPv6: ping, neighbours, router advertisements */
			pt_icmp: rule('Passthrough-ICMP', ZONE_LAN, { proto: 'icmp', limit: '1000/sec' }),
			pt_dhcp6: rule('Passthrough-DHCPv6', ZONE_LAN, { proto: 'udp', dest_port: '547', family: 'ipv6' }),
			pt_wan_dhcp6: rule('Passthrough-WAN-DHCPv6', ZONE_WAN, { proto: 'udp', dest_port: '546', family: 'ipv6' }),
			pt_wan_icmp: rule('Passthrough-WAN-ICMP', ZONE_WAN, { proto: 'icmp', limit: '1000/sec' })
		}
	};
}

/* is it on in the config? -> { cfg: wan_passthrough(), trial } or null */
export function configured(c) {
	let w = c.get_all('network', WAN);
	let cfg = w ? wan_passthrough(w) : null;

	return cfg && valid_dev(cfg.device) && valid_dev(cfg.downstream) ?
		{ cfg, trial: c.get('network', LAN, 'trial') == '1', v6: w.ipv6 != '0', mtu: w.mtu } : null;
};

/* the VLAN IDs of this router's own LAN: those of its bridge and of the
 * networks on it (the web UI's rule, cortex/vlan.js model()) */
function lan_vlans(c) {
	let devs = sections(c, 'network', 'device');
	let vdev = (n) => filter(devs, (d) => d.name == n && d.type == '8021q')[0];
	let bridge = (n) => filter(devs, (d) => d.name == n && d.type == 'bridge')[0];
	let dev = c.get('network', 'lan', 'device') ?? '';
	let br = bridge(vdev(dev)?.ifname ?? replace(dev, /\.[0-9]+$/, '')) ?? bridge('br-lan');

	if (!br)
		return [];

	let vids = map(filter(sections(c, 'network', 'bridge-vlan'), (v) => v.device == br.name), (v) => +v.vlan);

	for (let i in sections(c, 'network', 'interface')) {
		let vd = vdev(i.device), m = match(i.device ?? '', /^(.+)\.([0-9]+)$/);

		if (vd ? vd.ifname == br.name : m?.[1] == br.name)
			push(vids, +(vd?.vid ?? m[2]));
		/* on the bridge itself: VLAN 1 while there are no bridge VLANs */
		else if (i.device == br.name && !length(vids) && br.vlan_filtering != '1')
			push(vids, 1);
	}

	return vids;
}

/*
 * The ports passthrough would use: those of bridge mode when the WAN is
 * bridged, else the WAN's own port with no downstream. The caller can name
 * them: o.downstream, a LAN port or a VLAN of one (lan2.100), and o.vlan,
 * its VLAN (default: the WAN port's). When bridge mode passes every VLAN the
 * fibre's is not known, so the caller's VLAN is the one to dial on.
 * -> { device, downstream, bridge } or { error }, the words of the web UI's
 * cortex/bridge.js check() where it has the case:
 *   'nowan'    no PPPoE on the fibre        'noport'   not a LAN port
 *   'badvlan'  not a VLAN ID                'novlan'   bridge mode passes
 *   every VLAN: which one to dial on is not said
 *   'shared'   another connection uses the fibre VLAN
 *   'lanvlan'  this router's LAN has a VLAN with this ID
 *   'used'     something else uses that VLAN of the port
 *   'lanport'  something else uses the port as a whole
 */
export function ports(c, o) {
	let w = c.get_all('network', WAN);
	let devs = sections(c, 'network', 'device'), ifs = sections(c, 'network', 'interface');
	let br = w ? wan_bridge(w, devs) : null;
	let is_lan = (p) => match(base(p), /^lan[0-9]+$/) != null;
	let device = br ? filter(br.ports, (p) => !is_lan(p))[0] : w?.device;

	if (!valid_dev(device) || (!br && w.proto != 'pppoe'))
		return { error: 'nowan' };

	let m = match(o?.downstream || (br ? filter(br.ports, is_lan)[0] : null) || '', /^(lan[0-9]+)(\.([0-9]+))?$/);

	if (!m)
		return { error: 'noport' };

	let vid = '' + (m[3] ?? o?.vlan ?? split(device, '.')[1] ?? '');

	if (vid != '' && (!match(vid, /^[0-9]{1,4}$/) || +vid < 1 || +vid > 4094))
		return { error: 'badvlan' };

	let picked = br && index(device, '.') < 0;

	if (picked && vid == '')
		return { error: 'novlan' };
	if (picked)
		device = `${device}.${+vid}`;

	let downstream = vid == '' ? m[1] : `${m[1]}.${+vid}`;

	if (!valid_dev(device) || !valid_dev(downstream))
		return { error: 'noport' };

	/* a session with a MAC of its own (a macvlan) on the fibre VLAN. What is
	 * on the WAN's own VLAN directly goes with it (stage()), but on one that
	 * was only picked now it is a connection of its own */
	for (let i in ifs) {
		let mv = filter(devs, (d) => d.type == 'macvlan' && d.name == i.device)[0];

		if (i['.name'] != WAN && (mv ? mv.ifname == device : picked && i.device == device))
			return { error: 'shared' };
	}
	if (vid != '' && +vid in lan_vlans(c))
		return { error: 'lanvlan' };

	/* bridge mode's own bridge goes away; ours is what stage() finds */
	let used = length(filter(ifs, (i) => i['.name'] != LAN && i.device == downstream)) ||
		length(filter(devs, (d) => d.name != br?.device && (d.ifname == downstream || downstream in list(d.ports))));

	if (used && vid != '')
		return { error: 'used' };
	if (used)
		return { error: 'lanport' };

	return { device, downstream, bridge: br?.device ?? null };
};

/* a section by the name the undo list uses: its own, "@type:<its name
 * option>" or "@type:<number>" (libuci renames unnamed sections when they
 * change) */
function resolve(c, conf, ref) {
	let m = match(ref, /^@([^:]+):(.*)$/);

	if (!m)
		return ref;

	let l = sections(c, conf, m[1]);

	return (match(m[2], /^[0-9]+$/) ? l[+m[2]] : filter(l, (s) => s.name == m[2])[0])?.['.name'];
}

/*
 * Stage passthrough on o.device and o.downstream (ports()' answer): only sets
 * UCI values, the caller commits CONFIGS. The undo list goes to
 * network.LAN.SAVED, in the format of the web UI's bridge mode
 * (cortex/bridge.js): "o:<conf>/<section>/<option>=<JSON>" (no "=": it was
 * unset), "s:<conf>/<section>/<type>" (a section it removed), and here also
 * "n:<conf>/<section>" (one it made).
 * The bridge of bridge mode is removed with its own undo list saved, so
 * bridge mode can still be undone after unstage().
 * -> null, or an error word
 */
export function stage(c, o, trial) {
	let w = c.get_all('network', WAN);
	let saved = [];
	let rec = (conf, ref, opt) => {
		let v = c.get(conf, resolve(c, conf, ref), opt);

		push(saved, v == null ? `o:${conf}/${ref}/${opt}` : `o:${conf}/${ref}/${opt}=${sprintf('%J', v)}`);
	};
	let put = (conf, ref, opt, v) => { rec(conf, ref, opt); c.set(conf, resolve(c, conf, ref), opt, v); };
	let remove = (conf, sid) => {
		let s = c.get_all(conf, sid);

		push(saved, `s:${conf}/${sid}/${s['.type']}`);
		for (let k in sort(keys(s)))
			if (substr(k, 0, 1) != '.') rec(conf, sid, k);
		c.delete(conf, sid);
	};
	let v6 = w?.ipv6 != '0';
	let m = made(o.downstream, v6);

	if (!w?.username || !w?.password)
		return 'nologin';
	for (let conf, secs in m)
		for (let sid in keys(secs))
			if (c.get(conf, sid)) return 'exists';
	let zone = filter(sections(c, 'firewall', 'zone'), (z) => WAN in list(z.network))[0];
	if (!zone?.name)
		return 'nozone';

	/* the interfaces on the WAN or its port go quiet */
	for (let i in sections(c, 'network', 'interface'))
		if (i['.name'] != WAN && i.disabled != '1' && (i.device == `@${WAN}` || i.device == o.device))
			put('network', i['.name'], 'disabled', '1');
	if (o.bridge)
		for (let d in sections(c, 'network', 'device'))
			if (d.type == 'bridge' && d.name == o.bridge) remove('network', d['.name']);
	put('network', WAN, 'proto', WAN_PASSTHROUGH_PROTO);
	put('network', WAN, 'device', o.device);
	put('network', WAN, 'downstream', o.downstream);
	if (c.get('cortex-multiwan', WAN))
		remove('cortex-multiwan', WAN);

	put('firewall', `@zone:${zone.name}`, 'network', filter(list(zone.network), (n) => n != WAN));
	if (c.get('dhcp', resolve(c, 'dhcp', '@dnsmasq:0'))) {
		/* else it cannot start next to the private one: both want port 67 */
		if (c.get('dhcp', resolve(c, 'dhcp', '@dnsmasq:0'), 'nonwildcard') == '0')
			put('dhcp', '@dnsmasq:0', 'nonwildcard', '1');
		put('dhcp', '@dnsmasq:0', 'notinterface',
			uniq([ ...list(c.get('dhcp', resolve(c, 'dhcp', '@dnsmasq:0'), 'notinterface')), LAN ]));
	}

	for (let conf, secs in m)
		for (let sid, s in secs) {
			push(saved, `n:${conf}/${sid}`);
			c.set(conf, sid, s['.type']);
			for (let k, v in s)
				if (k != '.type') c.set(conf, sid, k, v);
		}
	if (trial)
		c.set('network', LAN, 'trial', '1');
	c.set('network', LAN, SAVED, saved);

	return null;
};

export const CONFIGS = [ 'network', 'firewall', 'dhcp', 'cortex-multiwan' ];

/* Undo stage(). -> null, or an error word */
export function unstage(c) {
	let saved = c.get('network', LAN, SAVED);

	if (type(saved) != 'array')
		return 'notours';

	let back = [];

	for (let e in saved) {
		let m = match(e, /^([ns]):([^\/]+)\/([^\/]+)(\/([^\/]+))?$/);

		if (m?.[1] == 'n')
			c.delete(m[2], m[3]);
		else if (m?.[1] == 's' && !c.get(m[2], m[3]))
			c.set(m[2], m[3], m[5]);
		else if ((m = match(e, /^o:([^\/]+)\/([^\/]+)\/([^\/=]+)(=(.*))?$/)) != null)
			push(back, m);
	}
	for (let m in back) {
		let sid = resolve(c, m[1], m[2]);

		if (!sid || !c.get(m[1], sid))
			continue;
		if (m[4] == null)
			c.delete(m[1], sid, m[3]);
		else
			c.set(m[1], sid, m[3], json(m[5]));
	}

	return null;
};

/* --- status ------------------------------------------------------------ */

/* dnsmasq's lease file -> { mac, address, expires } or null */
export function parse_lease(text) {
	let m = match(text ?? '', /^([0-9]+) ([0-9a-f:]{17}) ([0-9.]+) /);

	return m ? { mac: m[2], address: m[3], expires: +m[1] } : null;
};

/* the start of the addresses in prefix p as /proc/net/nf_conntrack writes
 * them, whole groups only */
export function long_prefix(p) {
	let [ a, len ] = split(p ?? '', '/');
	let b = iptoarr(a ?? '');

	if (length(b ?? []) != 16)
		return null;

	let g = [];
	for (let i = 0; i < +len / 16; i++)
		push(g, sprintf('%02x%02x', b[2 * i], b[2 * i + 1]));

	return join(':', g) + ':';
};
