#!/usr/bin/ucode -S
// SPDX-License-Identifier: GPL-2.0-only
//
// /usr/libexec/g2425g-omci/apply: the OLT's service (omcid's
// /var/run/g2425g-omci/datapath.json) -> /etc/config/network, firewall,
// igmpproxy. Started by omcid after each provisioning burst and when it
// kept a configuration image the OLT pushed (handed to g2425g-cwmp).
//
// It uses the TR-069 planner of g2425g-cwmp (g2425g.cwmp plan_isp) and
// writes the same sections it does (network.wan, network.iptv,
// firewall isp_iptv_*, igmpproxy isp_*), so OMCI and TR-069 never keep
// two parallel copies of the WAN. Rules:
//   - nothing happens unless network.wan is already on pon0 (the owner
//     chose the fibre port in Settings > Internet), or in bridge mode with
//     a bridge port on pon0 (g2425g.voice wan_bridge), or in passthrough
//     mode on pon0 (wan_passthrough): then network.wan itself is never
//     written, only the voice and IPTV VLANs;
//   - nothing happens while the ACS provisions the WAN (g2425g-cwmp in
//     provision/full mode with isp_conn sections): TR-069 wins;
//   - the PPPoE user name and password are never touched (OMCI does not
//     carry them); without one, plan_isp leaves network.wan as it is;
//   - a WAN VLAN the owner set by hand is kept (cwmp.WAN_ISP_DEVICE);
//   - the built-in second WAN (omcid's wan2_vlan default, Tata Play's
//     voice VLAN) is set up only when the OLT's rules name its VLAN or the
//     OLT pushed a known provider's pre-configuration file; one set in
//     /etc/config/g2425g-omci always is;
//   - only what differs is written; reloads only when something changed.
// The notes are written to /var/run/g2425g-omci/apply.json.
'use strict';

import * as fs from 'fs';
import { cursor } from 'uci';
import * as cwmp from 'g2425g.cwmp';
import * as voice from 'g2425g.voice';

/* omcid's state directory, the parent of the configuration images it
 * keeps (g2425g.cwmp OLT_IMAGE_DIR, omcid's OMCI_STATE_DIR); tests move it
 * with G2425G_OMCI_STATE */
const IMAGES = cwmp.OLT_IMAGE_DIR;
const STATE = getenv('G2425G_OMCI_STATE') ?? substr(IMAGES, 0, rindex(IMAGES, '/'));
const IMAGE_DIR = `${STATE}/${substr(IMAGES, rindex(IMAGES, '/') + 1)}`;
const TEST = getenv('G2425G_OMCI_TEST') == '1';

/* a service command in the background; a failed wait (an inherited
 * ignored SIGCHLD) must not end the script */
function run(cmd) {
	try { system(cmd); } catch (e) { warn(`omci-apply: ${cmd}: ${e.message}\n`); }
}

let notes = [];
let note = (t) => push(notes, t);

function finish(changed) {
	let f = fs.open(`${STATE}/apply.json.new`, 'w');

	if (f) {
		f.write(sprintf('%J\n', { notes, changed: changed ?? {} }));
		f.close();
		fs.rename(`${STATE}/apply.json.new`, `${STATE}/apply.json`);
	}
	for (let n in notes)
		warn(`omci-apply: ${n}\n`);
	exit(0);
}

/* omcid asks for a PON restart (an emulated ONU reboot the driver cannot
 * do itself): restart the fibre link in the background, detached, so
 * this script's end does not wait for it */
if (fs.access(`${STATE}/pon-restart`)) {
	fs.unlink(`${STATE}/pon-restart`);
	note('PON restart requested by omcid: restarting the fibre link');
	if (!TEST)
		run('start-stop-daemon -S -b -x /usr/libexec/g2425g-omci/pon-restart');
}

/* configuration images omcid kept from the OLT (an ISP's
 * pre-configuration file): the TR-069 client reads them at its start
 * (g2425g-cwmp: WAN, ACS); a new or changed one restarts it. Before the
 * service checks below: an image can come before the service. */
{
	let dir = IMAGE_DIR, seen = `${IMAGE_DIR}.seen`;
	let list = [];

	for (let f in sort(fs.lsdir(dir) ?? [])) {
		let st = match(f, regexp(cwmp.OLT_IMAGE_RE)) ? fs.lstat(`${dir}/${f}`) : null;

		if (st?.type == 'file')
			push(list, `${f}:${st.size}:${st.mtime}`);
	}

	let now = join(' ', list);

	if (now != '' && now != trim(fs.readfile(seen) ?? '')) {
		fs.writefile(seen, `${now}\n`);
		note('a configuration image from the OLT: handed to the TR-069 client');
		if (!TEST && fs.access('/etc/init.d/g2425g-cwmp'))
			run('/etc/init.d/g2425g-cwmp reload >/dev/null 2>&1 &');
	}
}

/* a configuration image the OLT committed is remembered: its version
 * goes into /etc/config/g2425g-omci (bank 2..5, its pair partner
 * inactive), so the next boot reports it and the OLT does not push it
 * again. Written only when it differs: once per new version. */
{
	let sw = json(fs.readfile(`${STATE}/software.json`) ?? 'null');
	let oc = cursor();
	let dirty = false;

	if (type(sw?.images) == 'array' && oc.load('g2425g-omci')) {
		let sec_of = function(i) {
			let found = null;

			oc.foreach('g2425g-omci', 'image', (s) => {
				if (found == null && s.instance == '' + i) found = s['.name'];
			});
			return found;
		};
		let put = function(sec, opt, v) {
			if (oc.get('g2425g-omci', sec, opt) == v) return;
			oc.set('g2425g-omci', sec, opt, v);
			dirty = true;
		};

		for (let im in sw.images) {
			let i = im?.instance;

			if (type(i) != 'int' || i < 2 || i > 5 || !im.committed || !im.valid ||
			    !match(im.version ?? '', /^[\x21-\x7e]{1,14}$/))
				continue;

			let sec = sec_of(i);

			if (sec == null) {
				sec = `image${i}`;
				oc.set('g2425g-omci', sec, 'image');
				oc.set('g2425g-omci', sec, 'instance', '' + i);
				dirty = true;
			}

			let was = oc.get('g2425g-omci', sec, 'version') ?? '';

			put(sec, 'version', im.version);
			for (let o in [ 'valid', 'active', 'committed' ]) put(sec, o, '1');

			let ps = sec_of(i ^ 1);

			if (ps != null)
				for (let o in [ 'active', 'committed' ]) put(ps, o, '0');
			if (was != im.version)
				note(`configuration image ${i} (${im.version}) committed by the OLT: remembered for the next boot`);
		}
		if (dirty) oc.commit('g2425g-omci');
	}
}

let dp = json(fs.readfile(`${STATE}/datapath.json`) ?? 'null');

if (!dp?.provisioned) {
	note('the OLT has not provisioned a service yet');
	finish();
}

let c = cursor();

c.load('network');

let w = c.get_all('network', 'wan');
let devs = [];

c.foreach('network', 'device', (d) => { push(devs, d); });

/* a WAN in bridge mode (g2425g.voice wan_bridge) counts as on the fibre
 * when the bridge has a port on it, one in passthrough (wan_passthrough)
 * when it dials there; plan_isp then leaves network.wan alone */
let ip = cwmp.isp_port(w, devs);

if (ip.port != cwmp.PON) {
	note(ip.bridge ? `network.wan is in ${cwmp.wan_mode_text(ip.bridge)} without a port on the fibre (${cwmp.PON}): OMCI service recorded, not applied`
		: `network.wan is not on the fibre port (${cwmp.PON}): OMCI service recorded, not applied`);
	finish();
}

if (c.load('g2425g-cwmp')) {
	let acs = false;

	c.foreach('g2425g-cwmp', 'isp_conn', () => { acs = true; });
	if (acs && (c.get('g2425g-cwmp', 'main', 'mode') in [ 'provision', 'full' ])) {
		note('the TR-069 ACS provisions the WAN (g2425g-cwmp): OMCI service not applied');
		finish();
	}
}

/* the datapath as the planner's "ISP connections" */
let wan = {};

for (let x in dp.wan ?? [])
	wan[x.name] = x;

let conns = {};
let inet = wan.internet;
let mvid = dp.multicast_router_vid;

if (inet) {
	if (!inet.omci)
		note('no OLT rule passes the Internet VLAN yet');
	conns.omci_1_internet = {
		kind: inet.proto == 'pppoe' ? 'ppp' : 'ip',
		addressing: inet.proto == 'static' ? 'static' : 'dhcp',
		services: 'INTERNET',
		vlan: inet.vid != null ? `${inet.vid}` : '',
		path: 'OMCI Internet'
	};
}

let w2 = wan.wan2;

/* the second WAN as omcid's built-in default (no wan2_vlan in
 * /etc/config/g2425g-omci) is Tata Play's voice VLAN: on another
 * network (issue #75: BSNL) it only adds an interface nobody asked for.
 * It is set up when the OLT's own rules name the VLAN, or when the OLT
 * pushed the pre-configuration file of a provider voice.PROVIDERS knows
 * (the versions of images 2..5, as omcid reports them and as remembered
 * in /etc/config/g2425g-omci). */
c.load('g2425g-omci');
if (w2 && w2.vid && c.get('g2425g-omci', 'wan', 'wan2_vlan') == null) {
	let named = length(filter(dp.vlans ?? [], (v) => v?.router_vid == w2.vid && !v.double_tagged && v.action != 'drop')) > 0;
	let names = [];
	let sw = json(fs.readfile(`${STATE}/software.json`) ?? 'null');

	for (let im in (type(sw?.images) == 'array' ? sw.images : []))
		if (type(im?.instance) == 'int' && im.instance >= 2 && im.valid) push(names, im.version);
	c.foreach('g2425g-omci', 'image', (s) => {
		if (+(s.instance ?? 0) >= 2 && (s.version ?? '') != '') push(names, s.version);
	});

	if (!named && voice.preconfig_provider(names) == null) {
		note(`VLAN ${w2.vid}: the built-in second WAN, not set up (no OLT rule names it and no provider's pre-configuration came from the OLT)`);
		w2 = null;
	}
}

if (w2 && w2.vid) {
	if (!w2.omci)
		note(`VLAN ${w2.vid}: no OLT rule passes it (local setting, set up anyway)`);
	conns.omci_2_wan2 = {
		kind: 'ip',
		addressing: w2.proto == 'static' ? 'static' : 'dhcp',
		services: w2.service,
		vlan: `${w2.vid}`,
		path: `OMCI VLAN ${w2.vid}`
	};
}

/* devices other interfaces already use (e.g. "voip" from the ISP's
 * pre-configuration on the VLAN the OLT also offers as a second WAN) */
let used = {};

c.foreach('network', 'interface', (s) => {
	if (type(s.device) == 'string' && s['.name'] != 'wan') used[s.device] = s['.name'];
});

let plan = cwmp.plan_isp({ conns, cdevs: {}, iptv: { igmp: dp.igmp ? '1' : '0' } }, { port: cwmp.PON, wan: w, used, bridge: ip.bridge });

/* multicast arrives where the OLT's rules put it, which need not be the
 * IPTV connection's VLAN (on the reference OLT it is the Internet VLAN) */
if (plan.igmpproxy && mvid != null) {
	if (inet && mvid == inet.vid)
		plan.igmpproxy.upstream = 'wan';
	else if (w2 && mvid == w2.vid && plan.network.iptv)
		plan.igmpproxy.upstream = 'iptv';
}

for (let n in plan.notes)
	note(n);

/* ------------------------------------------------------------ write */

let changed = { network: false, firewall: false, igmpproxy: false };

function same(a, b) {
	if (type(a) == 'string' && type(b) == 'array' && length(b) == 1)
		return a == b[0];
	return sprintf('%J', a) == sprintf('%J', b);
}

function put(conf, sid, opts) {
	if (c.get(conf, sid) == null) {
		c.set(conf, sid, opts['.type']);
		changed[conf] = true;
	}
	for (let k, v in opts) {
		if (substr(k, 0, 1) == '.')
			continue;

		let cur = c.get(conf, sid, k);

		if (v == null) {
			if (cur == null)
				continue;
			c.delete(conf, sid, k);
		}
		else if (same(cur, v))
			continue;
		else
			c.set(conf, sid, k, v);
		changed[conf] = true;
	}
}

c.load('firewall');

for (let sid, o in plan.network)
	put('network', sid, o);
for (let sid, o in plan.fw_rules)
	put('firewall', sid, o);
for (let iface in plan.zone_join) {
	c.foreach('firewall', 'zone', function(z) {
		if (!cwmp.wan_zone(z))
			return;

		let l = type(z.network) == 'array' ? z.network : (z.network ? split(z.network, ' ') : []);

		if (iface in l)
			return;
		c.set('firewall', z['.name'], 'network', [ ...l, iface ]);
		changed.firewall = true;
	});
}

if (plan.igmpproxy) {
	if (!c.load('igmpproxy'))
		note('igmpproxy is not installed: IPTV multicast is not forwarded to the LAN');
	else {
		let up = null, down = false;

		c.foreach('igmpproxy', 'phyint', function(s) {
			if (s.direction == 'upstream' && !up) up = s['.name'];
			if (s.direction == 'downstream' && s.network == 'lan') down = true;
		});
		put('igmpproxy', up ?? 'isp_upstream', { '.type': 'phyint', direction: 'upstream',
			network: plan.igmpproxy.upstream, zone: cwmp.WAN_ZONE });
		if (!up)
			put('igmpproxy', 'isp_upstream', { '.type': 'phyint', altnet: [ '0.0.0.0/0' ] });
		if (!down)
			put('igmpproxy', 'isp_downstream', { '.type': 'phyint', direction: 'downstream',
				network: 'lan', zone: 'lan' });
	}
}

for (let conf in [ 'network', 'firewall', 'igmpproxy' ])
	if (changed[conf])
		c.commit(conf);

if (!TEST) {
	let cmds = [];

	if (changed.network) push(cmds, '/etc/init.d/network reload');
	if (changed.firewall) push(cmds, '/etc/init.d/firewall reload');
	if (changed.igmpproxy) push(cmds, '/etc/init.d/igmpproxy enable', '/etc/init.d/igmpproxy restart');
	if (length(cmds))
		run(`( ${join('; ', cmds)} ) >/dev/null 2>&1 &`);
}

finish(changed);
