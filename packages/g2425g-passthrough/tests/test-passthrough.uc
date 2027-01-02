// Host tests of g2425g.passthrough: the gateway choice, the state machine, the
// commands of a state, staging and its undo.
'use strict';

import { cursor } from 'uci';
import * as pt from 'g2425g.passthrough';
import * as voice from 'g2425g.voice';
import * as cwmp from 'g2425g.cwmp';

let passed = 0, failed = 0;

function eq(a, b, what) {
	let x = sprintf('%J', a), y = sprintf('%J', b);

	if (x == y) passed++;
	else { failed++; warn(`FAIL: ${what}\n   got ${x}\n  want ${y}\n`); }
}

const ok = (c, what) => eq(!!c, true, what);

/* --- constants against their neighbours --- */
ok(pt.TABLE > +cwmp.voip_table(4094), 'the table is above every voice VLAN\'s');
ok(pt.PREF + pt.PREF_SPAN <= 2000, 'the rules are before multi-WAN\'s (2000)');
ok(pt.GRACE6 >= pt.GRACE, 'the prefix is kept at least as long as the address');

/* --- gateway() --- */
let g = (x) => { let r = pt.gateway(x); return r ? `${r.gw}/${r.len} ${r.mask}` : null; };
eq(g('192.0.2.77'), '192.0.2.1/24 255.255.255.0', 'gateway: .1 of the /24');
eq(g('192.0.2.1'), '192.0.2.2/24 255.255.255.0', 'gateway: .2 for the .1 itself');
for (let x in [ '203.0.113.0', '203.0.113.255', '198.51.100.0', '198.51.100.255', '192.0.2.0', '192.0.2.1', '192.0.2.254' ]) {
	let r = pt.gateway(x), n = (a) => { let b = iptoarr(a); return ((b[0] * 256 + b[1]) * 256 + b[2]) * 256 + b[3]; };
	let size = 1 << (32 - r.len), net = n(x) - n(x) % size;

	ok(n(x) > net && n(x) < net + size - 1, `${x}/${r.len}: a host address`);
	ok(n(r.gw) > net && n(r.gw) < net + size - 1 && r.gw != x, `${x}/${r.len}: gateway ${r.gw} is another host in it`);
	eq(n(r.mask), 4294967296 - size, `${x}: mask`);
}
eq([ g(null), g(''), g('1.2.3'), g('300.1.1.1'), g('192.0.2.5; reboot'), g('2001:db8::1') ], [ null, null, null, null, null, null ], 'gateway: only an IPv4 address');

/* --- next_state() --- */
const CFG = { device: 'pon0.100', downstream: 'lan1.100' };
const P1 = '2001:db8:1:2::', P2 = '2001:db8:9:9::';
let wan = (x, session) => ({ up: true, l3_device: 'pppoept-wan', data: { pt_x: x, pt_dns1: '198.51.100.53', pt_dns2: '198.51.100.53', pt_session: session } });
let wan6 = (p) => ({ up: true, 'ipv6-prefix': [ { address: p, mask: 64, preferred: 3600, valid: 7200 } ] });
const DOWN = { up: false };

let n = pt.next_state(null, CFG, DOWN, null, 5);
eq([ n.state.up, n.state.x, n.flush, n.again ], [ false, null, [], null ], 'before the first session: nothing');
n = pt.next_state(null, CFG, wan('192.0.2.77', '10'), null, 10);
let s = n.state;
eq([ s.up, s.x, s.gw, s.len, s.dns, s.ppp, s.downstream, s.since, s.prefix, s.old ],
	[ true, '192.0.2.77', '192.0.2.1', 24, [ '198.51.100.53' ], 'pppoept-wan', 'lan1.100', 10, null, [] ], 'session up');
eq([ n.flush, n.again ], [ [ '192.0.2.77' ], null ], 'a new session flushes its address');
n = pt.next_state(s, CFG, wan('192.0.2.77', '10'), wan6(P1), 12); s = n.state;
eq([ s.prefix, s.preferred, s.valid, s.at, s.since, n.flush, n.again ], [ `${P1}/64`, 3600, 7200, 12, 10, [], null ], 'the prefix arrives: nothing is flushed');
eq(pt.next_state(s, CFG, wan('192.0.2.77', '10'), wan6(P1), 60).flush, [], 'the same again: nothing is flushed');

/* what luci-cortex's cortex/flows.uc (ucode) reads: change it there too */
eq([ pt.STATE_DIR, pt.lease_file(s), s.x, s.prefix, s.ppp, s.downstream, pt.parse_lease('40000 02:00:5e:00:4e:12 192.0.2.77 gateway *\n')?.mac ],
	[ '/var/run/g2425g-passthrough', '/var/run/g2425g-passthrough/leases.192.0.2.77', '192.0.2.77', `${P1}/64`, 'pppoept-wan', 'lan1.100', '02:00:5e:00:4e:12' ],
	'the files that cortex.flows reads');

/* a short drop, the same address back */
n = pt.next_state(s, CFG, DOWN, null, 100);
eq([ n.state.up, n.state.lost4, n.state.prefix, n.flush, n.again ], [ true, 100, `${P1}/64`, [ 'all' ], pt.GRACE ], 'dropped: kept for the grace time, flows ended');
eq(pt.next_state({ ...s, prefix: null }, CFG, DOWN, null, 100).flush, [ '192.0.2.77' ], 'dropped, no IPv6: the address\'s flows end at once');
eq(pt.next_state(n.state, CFG, DOWN, null, 110).again, 5, 'the grace time runs from the drop');
n = pt.next_state(n.state, CFG, wan('192.0.2.77', '108'), null, 108);
eq([ n.state.up, n.state.lost4, n.state.since, n.state.prefix, n.flush, n.again ], [ true, null, 108, `${P1}/64`, [ 'all' ], pt.GRACE6 - 8 ],
	'back with the same address: a new session flushes everything, the prefix is waited for');
n = pt.next_state(n.state, CFG, wan('192.0.2.77', '108'), wan6(P1), 111);
eq([ n.state.prefix, n.state.lost6, n.state.old, n.again ], [ `${P1}/64`, null, [], null ], 'the same prefix back: nothing to take back');

/* a long drop */
let d = pt.next_state(s, CFG, DOWN, null, 100).state;
n = pt.next_state(d, CFG, DOWN, null, 115);
eq([ n.state.up, n.state.x, n.state.prefix, n.again ], [ false, '192.0.2.77', `${P1}/64`, pt.GRACE6 - 15 ], 'gone: no address any more, the prefix a little longer');
n = pt.next_state(n.state, CFG, DOWN, null, 130);
eq([ n.state.up, n.state.prefix, n.state.valid, n.state.old, n.flush, n.again ], [ false, null, 0, [ `${P1}/64` ], [ 'all' ], null ], 'then the prefix is taken back too');
eq(pt.next_state(n.state, CFG, DOWN, null, 500).flush, [], 'and then all is quiet');

/* a new address and prefix */
n = pt.next_state(d, CFG, wan('203.0.113.9', '105'), wan6(P2), 105);
eq([ n.state.x, n.state.gw, n.state.prefix, n.state.old, n.flush ], [ '203.0.113.9', '203.0.113.1', `${P2}/64`, [ `${P1}/64` ], [ 'all' ] ], 'a new address and prefix');
eq(pt.next_state(n.state, CFG, wan('203.0.113.9', '105'), wan6(P1), 106).state.old, [ `${P2}/64` ], 'an old prefix that comes back is no old one');
eq(sort(pt.next_state({ ...s, prefix: null }, CFG, wan('203.0.113.9', '105'), null, 105).flush), [ '192.0.2.77', '203.0.113.9' ], 'IPv4 only: both addresses are flushed');
/* what netifd says is checked */
eq(pt.next_state(null, CFG, { ...wan('192.0.2.77', '1'), l3_device: 'a;b' }, null, 1).state.x, null, 'a bad device name is no session');
eq(pt.next_state(null, CFG, wan('192.0.2.77', '1'), wan6('fe80::1;x'), 1).state.prefix, null, 'a bad prefix is none');

/* --- plan() --- */
let text = (p) => map(p.cmds, (e) => join(' ', e.cmd));
let p = pt.plan(s, null);
let t = text(p);
ok(index(t, 'ip -4 addr replace 169.254.40.51/32 dev pppoept-wan scope link') < index(t, 'ip -4 addr flush dev pppoept-wan scope global'),
	'the placeholder goes on before the address comes off');
ok('ip -4 route replace 192.0.2.77/32 dev lan1.100 table 6051' in t && 'ip -4 route replace default dev pppoept-wan table 6051' in t, 'routes');
ok('ip -4 link set dev lan1.100 mtu 1492 up' in t, 'the port has the session\'s MTU');
ok('ip -4 link set dev lan1.100 mtu 1500' in text(pt.unplan({ ...s, port_mtu: 1500 })), 'and its own back');
ok('ip -4 link set dev lan2 mtu 1500' in text(pt.plan(s, { ...s, downstream: 'lan2', port_mtu: 1500 })), 'another port: the old one gets its own back');
ok('ip -4 route replace blackhole default metric 4000 table 6051' in t, 'silent while it may come back');
eq(filter(p.rules, (r) => r[0] == 4), [ [ 4, 1500, 'iif', 'pppoept-wan' ], [ 4, 1501, 'iif', 'lan1.100' ], [ 4, 1502, 'to', '192.0.2.77/32' ],
	[ 4, 1503, 'from', '192.0.2.1/32' ], [ 4, 1504, 'from', '192.0.2.77/32' ] ], 'IPv4 rules, "from X" too');
ok(!length(filter(p.rules, (r) => r[1] < pt.PREF || r[1] >= pt.PREF + pt.PREF_SPAN)), 'only our own rule priorities');
t = text(pt.plan(d, s));
ok(!length(filter(t, (x) => index(x, 'pppoept-wan') >= 0)), 'dropped: nothing touches the interface that is gone');
t = text(pt.plan({ ...d, up: false }, d));
ok('ip -4 route replace unreachable default metric 4000 table 6051' in t && 'ip -6 route add unreachable default metric 4000 table 6051' in t, 'gone: refused, not silent');
t = text(pt.plan(n.state, d));
eq(slice(t, 0, 3), [ 'ip -4 route flush table 6051', 'ip -4 addr del 192.0.2.1/32 dev lan1.100', `ip -6 route flush table 6051 exact ${P1}/64` ],
	'a new address: the old gateway, routes and prefix go before the new come');

/* --- the DHCP server --- */
let cmd = pt.dhcp_cmd(s, null);
ok('--dhcp-range=192.0.2.77,192.0.2.77,255.255.255.0,2m' in cmd && '--dhcp-option=3,192.0.2.1' in cmd && '--dhcp-option=6,198.51.100.53' in cmd &&
	'--dhcp-option=26,1492' in cmd && '--port=0' in cmd, 'dnsmasq: one address, gateway, DNS, MTU, no DNS service');
ok(!length(filter(cmd, (a) => match(a, /[ \t]/))), 'no blanks in it: the init script splits at them');
eq(filter(pt.dhcp_cmd({ ...s, dns: [] }, 1480), (a) => index(a, 'option=6') >= 0 || index(a, 'option=26') >= 0), [ '--dhcp-option=26,1480' ], 'no DNS from the ISP, another MTU');

/* --- staging --- */
let c = cursor();
let before = sprintf('%J', c._dump());
let sorted = (o) => { let r = {}; for (let conf in sort(keys(o))) { r[conf] = {}; for (let k in sort(keys(o[conf]))) { r[conf][k] = {}; for (let q in sort(keys(o[conf][k]))) r[conf][k][q] = o[conf][k][q]; } } return sprintf('%J', r); };
let orig = sorted(json(before));

eq(pt.configured(c), null, 'bridge mode is no passthrough');
let po = pt.ports(c);
eq(po, { device: 'pon0.100', downstream: 'lan1.100', bridge: 'br-wan' }, 'the ports of bridge mode');
eq(pt.stage(c, po, true), null, 'stage');
let st = c._dump();
eq([ st.network.wan.proto, st.network.wan.device, st.network.wan.downstream, st.network.wan.username ], [ voice.WAN_PASSTHROUGH_PROTO, 'pon0.100', 'lan1.100', 'user@example.net' ], 'network.wan');
eq([ st.network.br_wan, st.network.wan6.disabled, st.network.voip.disabled, st.network.ptlan.device ], [ null, '1', null, 'lan1.100' ], 'no bridge, wan6 off, VoIP as it was');
eq([ st.firewall.cfg03.network, st.firewall.pt_zone_wan.network, st.firewall.pt_zone_wan.masq ], [ [ 'wan6', 'voip' ], [ 'wan' ], '0' ], 'the WAN leaves the zone with NAT');
eq([ st.dhcp.cfg05.notinterface, st.dhcp.ptlan.dhcpv6, st.dhcp.ptlan.ra ], [ [ 'ptlan' ], 'disabled', 'server' ], 'the main dnsmasq keeps off the port, odhcpd announces');
eq(st['cortex-multiwan'].wan, null, 'the WAN leaves WAN Mode');
ok(index(sprintf('%J', st.network.ptlan), 'doc-only-pass') < 0, 'the login is not copied to the undo list');
eq(pt.configured(c), { cfg: { device: 'pon0.100', downstream: 'lan1.100', ports: [ 'lan1.100', 'pon0.100' ] }, trial: true, v6: true, mtu: '1492' }, 'configured, on trial');
eq(pt.stage(c, po, false), 'exists', 'not twice');
/* libuci names unnamed sections anew when they change */
let fw = {};
for (let k, v in st.firewall) fw[k == 'cfg03' ? 'cfg99' : k] = v;
st.firewall = fw;
eq(pt.unstage(c), null, 'unstage');
let back = {};
for (let k, v in st.firewall) back[k == 'cfg99' ? 'cfg03' : k] = v;
st.firewall = back;
eq(sorted(st), orig, 'everything as it was, bridge mode\'s own undo list too');
eq(pt.unstage(c), 'notours', 'nothing left to undo');

/* from router mode, a LAN port named */
c.set('network', 'wan', 'proto', 'pppoe');
c.set('network', 'wan', 'device', 'pon0.100');
c.delete('network', 'br_wan');
eq([ pt.ports(c).error, pt.ports(c, { downstream: 'lan2' }), pt.ports(c, { downstream: 'lan2', vlan: 0 }).error, pt.ports(c, { downstream: 'lan2', vlan: 5000 }).error,
	pt.ports(c, { downstream: 'eth1' }).error, pt.ports(c, { downstream: 'lan2;x' }).error ],
	[ 'noport', { device: 'pon0.100', downstream: 'lan2.100', bridge: null }, 'badvlan', 'badvlan', 'noport', 'noport' ], 'ports: from router mode');
c.set('network', 'wan', 'device', 'pon0');
eq(pt.ports(c, { downstream: 'lan2' }).error, 'lanport', 'a whole port of the LAN bridge is refused');
c.delete('network', 'wan', 'password');
eq(pt.stage(c, { device: 'pon0.100', downstream: 'lan2.100' }, false), 'nologin', 'no login, no passthrough');
c.set('network', 'wan', 'proto', 'dhcp');
eq(pt.ports(c, { downstream: 'lan2' }).error, 'nowan', 'only a PPPoE WAN');

/* what the VLAN would collide with, in the words of the web page */
let world = (set) => { let k = cursor(); for (let sid, v in set) { if (v['.type']) k.set('network', sid, v['.type']); for (let o, x in v) if (o != '.type') k.set('network', sid, o, x); } return k; };
let err = (set, o) => { let r = pt.ports(world(set), o); return r.error ?? `${r.device} ${r.downstream}`; };
let ROUTER = { wan: { proto: 'pppoe', device: 'pon0.100' }, br_wan: { ports: [] } };
let EVERY = { br_wan: { ports: [ 'lan1', 'pon0' ] }, cfg01: { ports: [ 'lan2', 'lan3', 'lan4' ] } };

/* bridge mode with every VLAN of the fibre: which one is not known */
eq([ err(EVERY), err(EVERY, { downstream: 'lan1' }), err(EVERY, { downstream: 'lan1', vlan: 0 }) ], [ 'novlan', 'novlan', 'badvlan' ], 'every VLAN bridged: no dialling without a VLAN');
eq([ err(EVERY, { downstream: 'lan1', vlan: 100 }), err(EVERY, { downstream: 'lan1.100' }), err(EVERY, { vlan: '100' }) ],
	[ 'pon0.100 lan1.100', 'pon0.100 lan1.100', 'pon0.100 lan1.100' ], 'every VLAN bridged: the one that is said, on both sides');
eq(err(EVERY, { downstream: 'lan1', vlan: 200 }), 'shared', 'every VLAN bridged: not the one of VoIP');
let k = world(EVERY);
eq(pt.stage(k, pt.ports(k, { downstream: 'lan1', vlan: 100 }), false), null, 'staged');
eq([ k.get('network', 'wan', 'device'), k.get('network', 'wan', 'downstream'), k.get('network', 'br_wan') ], [ 'pon0.100', 'lan1.100', null ], 'it dials on that VLAN');

let MV = { mv: { '.type': 'device', type: 'macvlan', name: 'mv-wan2', ifname: 'pon0.100' }, wan2: { '.type': 'interface', proto: 'pppoe', device: 'mv-wan2' } };
eq([ err({ ...ROUTER, ...MV }, { downstream: 'lan2' }), err(MV) ], [ 'shared', 'shared' ], 'another session on the fibre VLAN');
let IOT = { iot: { '.type': 'interface', proto: 'static', device: 'br-lan.30' }, other: { '.type': 'interface', proto: 'dhcp', device: 'lan3.100' } };
eq(map([ [ 'lan2', 100 ], [ 'lan2', 30 ], [ 'lan2.30' ], [ 'lan2', '030' ], [ 'lan2', 1 ], [ 'lan3', 100 ], [ 'lan3', 101 ] ], (x) => err({ ...ROUTER, ...IOT }, { downstream: x[0], vlan: x[1] })),
	[ 'pon0.100 lan2.100', 'lanvlan', 'lanvlan', 'lanvlan', 'lanvlan', 'used', 'pon0.100 lan3.101' ], 'a VLAN of the LAN, or one something else uses on the port');
let BV = { lan: { device: 'br-lan.1' }, bv1: { '.type': 'bridge-vlan', device: 'br-lan', vlan: '1' }, bv20: { '.type': 'bridge-vlan', device: 'br-lan', vlan: '20', ports: [ 'lan4:t' ] },
	vd: { '.type': 'device', type: '8021q', name: 'guest', ifname: 'br-lan', vid: '40' }, guest: { '.type': 'interface', proto: 'static', device: 'guest' } };
eq(map([ 1, 20, 40, 100 ], (v) => err({ ...ROUTER, ...BV }, { downstream: 'lan2', vlan: v })), [ 'lanvlan', 'lanvlan', 'lanvlan', 'pon0.100 lan2.100' ], 'bridge VLANs and named VLAN devices');
eq(err({ cfg01: { ports: [ 'lan1', 'lan2.100' ] }, br_wan: { ports: [ 'lan2.100', 'pon0.100' ] } }), 'used', 'a VLAN of the port in another bridge');
eq(err({ iot: { '.type': 'interface', proto: 'static', device: 'br-lan.100' } }), 'lanvlan', 'bridge mode\'s ports are checked too');
eq(err({}), 'pon0.100 lan1.100', 'bridge mode\'s own bridge and VLAN device are no collision');

/* a main dnsmasq that takes port 67 for itself could not start any more */
let c2 = cursor();
c2.set('dhcp', 'cfg05', 'nonwildcard', '0');
pt.stage(c2, pt.ports(c2), false);
eq(c2.get('dhcp', 'cfg05', 'nonwildcard'), '1', 'the main dnsmasq shares port 67');
/* fw4 reloads by itself: all that must come in is in its config */
let rules = filter(values(c2._dump().firewall), (r) => index(r.name ?? '', 'Passthrough-') == 0);
eq(sort(map(rules, (r) => `${r.src} ${r.proto} ${r.dest_port ?? '-'} ${r.family ?? 'any'}`)),
	[ 'ptlan icmp - any', 'ptlan udp 547 ipv6', 'ptlan udp 67 ipv4', 'ptwan icmp - any', 'ptwan udp 546 ipv6' ], 'what may come in to this router');
c2.delete('network', 'wan', 'downstream');
eq(pt.configured(c2), null, 'no port named: nothing is set up');
pt.unstage(c2);
eq(c2.get('dhcp', 'cfg05', 'nonwildcard'), '0', 'and as it was');

/* --- status helpers --- */
eq(pt.parse_lease('1700000000 02:00:00:00:00:05 192.0.2.77 gw 01:02\n'), { mac: '02:00:00:00:00:05', address: '192.0.2.77', expires: 1700000000 }, 'lease file');
eq([ pt.parse_lease(''), pt.parse_lease(null) ], [ null, null ], 'no lease');
eq([ pt.long_prefix(`${P1}/64`), pt.long_prefix('2001:db8::/48'), pt.long_prefix(null) ], [ '2001:0db8:0001:0002:', '2001:0db8:0000:', null ], 'prefix as conntrack writes it');

print(`g2425g.passthrough: ${passed} passed, ${failed} failed\n`);
exit(failed ? 1 : 0);
