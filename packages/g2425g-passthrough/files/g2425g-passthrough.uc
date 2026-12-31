#!/usr/bin/ucode -S
// SPDX-License-Identifier: GPL-2.0-only
//
// g2425g-passthrough: sets up and takes down PPPoE passthrough (the design and
// every constant are in g2425g.passthrough).
//
//   apply                 set up what netifd's state asks for; safe to repeat
//   down                  take everything it set up away (the config stays)
//   enable [LANPORT [VLAN]]    turn it on; no port: those of bridge mode
//   trial MINUTES [LANPORT [VLAN]]   the same, undone after MINUTES or by a
//                         restart unless "confirm" comes first. Also restarts
//                         the clock of a running trial
//   confirm               keep it
//   revert                the settings from before
//   status                JSON (also cortex.passthrough status)
// For the scripts of this package: hotplug ACTION INTERFACE, boot, services,
// trial-wait.
//
// Prints { "ok": true } or { "error": "<word>" }; never the PPPoE login.
'use strict';

import * as fs from 'fs';
import { cursor } from 'uci';
import { connect } from 'ubus';
import * as pt from 'g2425g.passthrough';

const STATE = `${pt.STATE_DIR}/state.json`;
const TRIAL = `${pt.STATE_DIR}/trial`;
const SELF = '/usr/sbin/g2425g-passthrough';
const INIT = '/etc/init.d/g2425g-passthrough';
/* tests: another /proc */
const PROC = getenv('PT_TEST_PROC') ?? '/proc';
const TRIAL_MAX = 24 * 60;

const c = cursor();

function log(msg) {
	system([ 'logger', '-t', 'g2425g-passthrough', msg ]);
}

function uptime() {
	return int(split(fs.readfile('/proc/uptime') ?? '0', '.')[0]);
}

function read_json(path) {
	try { return json(fs.readfile(path) ?? 'null'); }
	catch (e) { return null; }
}

function write_file(path, text) {
	return fs.writefile(`${path}.new`, text) != null && fs.rename(`${path}.new`, path);
}

function put_proc(path, v) {
	let f = fs.open(`${PROC}/${path}`, 'w');

	if (!f)
		return false;

	let ok = f.write(v + '\n') != null;

	return f.close() && ok;
}

/* one instance at a time; closed on exec, so nothing started here keeps it */
function lock() {
	fs.mkdir(pt.STATE_DIR);

	let f = fs.open(`${pt.STATE_DIR}/lock`, 'we');

	f?.lock('x');

	return f;
}

function detach(cmd) {
	system(`(${cmd}) </dev/null >/dev/null 2>&1 &`);
}

function service_reload() {
	system([ INIT, 'reload' ]);
}

/* a failing ip command says why on stderr: kept for the log */
function ip(cmd, may_fail) {
	let q = join(' ', map(cmd, (a) => `'${a}'`));
	let p = fs.popen(`${q} 2>&1`, 'r');
	let out = trim(p?.read('all') ?? '');
	let rc = p?.close();

	if (rc == 0 || may_fail)
		return true;
	log(`failed (${rc}): ${join(' ', cmd)}: ${out}`);

	return false;
}

/* the rules at our priorities that are not in want go -> those of want that
 * are missing */
function drop_rules(want) {
	let missing = [];

	for (let f in [ 4, 6 ]) {
		let have = {};
		let p = fs.popen(`ip -${f} rule show`, 'r');

		for (let l = p?.read('line'); length(l); l = p.read('line')) {
			let m = match(l, /^([0-9]+):[ \t]+from ([^ \t]+)( to ([^ \t]+))?( iif ([^ \t]+))?/);

			if (m && +m[1] >= pt.PREF && +m[1] < pt.PREF + pt.PREF_SPAN)
				have[m[1]] = [ ...(have[m[1]] ?? []), m[6] ? `iif ${m[6]}` : m[4] ? `to ${m[4]}` : `from ${m[2]}` ];
		}
		p?.close();

		/* "from 192.0.2.1/32" is shown without the /32 */
		let mine = filter(want, (r) => r[0] == f);
		let keep = {};

		for (let r in mine)
			keep[r[1]] = `${r[2]} ${replace(r[3], /\/32$/, '')}`;
		for (let pref, l in have)
			for (let i, h in l)
				if (i > 0 || h != keep[pref]) {
					/* all of this priority, the right one comes back below */
					for (let n in l) ip([ 'ip', `-${f}`, 'rule', 'del', 'pref', pref ], true);
					delete have[pref];
					break;
				}
		for (let r in mine)
			if (!have['' + r[1]]) push(missing, r);
	}

	return missing;
}

function carry_out(p) {
	let missing = drop_rules(p.rules);

	for (let e in p.cmds)
		if (!ip(e.cmd, e.may_fail)) return false;
	for (let e in p.proc)
		put_proc(`sys/net/${e[0]}`, e[1]);

	for (let r in missing)
		if (!ip([ 'ip', `-${r[0]}`, 'rule', 'add', 'pref', '' + r[1], r[2], r[3], 'lookup', '' + pt.TABLE ]))
			return false;

	return true;
}

/* a port that was in a bridge can have IPv6 off and no link-local address.
 * Down and up brings that back; it loses the port's routes, so this comes
 * before plan(), and once only: netifd answers with another event */
function wake_ipv6(s) {
	let knob = `sys/net/ipv6/conf/${s.downstream}/disable_ipv6`;
	let read = (path) => trim(fs.readfile(path) ?? '');

	if (read(`${PROC}/${knob}`) == '1')
		put_proc(knob, '0');
	/* without a link the kernel makes the address when the link comes */
	if (s.woken || read(`/sys/class/net/${s.downstream}/carrier`) != '1')
		return;

	let p = fs.popen(`ip -6 -o addr show dev '${s.downstream}' scope link`, 'r');
	let has = length(trim(p?.read('all') ?? '')) > 0;

	p?.close();
	if (has)
		return;
	s.woken = true;
	ip([ 'ip', 'link', 'set', 'dev', s.downstream, 'down' ], true);
	ip([ 'ip', 'link', 'set', 'dev', s.downstream, 'up' ], true);
}

/* the connections of these addresses end, and with them their flows in the
 * hardware. A write without an address ends all of them */
function flush_conntrack(l) {
	for (let a in l)
		put_proc('net/nf_conntrack', a == 'all' ? 'f' : a);
}

function drop_leases(keep) {
	for (let n in fs.lsdir(pt.STATE_DIR) ?? [])
		if (substr(n, 0, 7) == 'leases.' && `${pt.STATE_DIR}/${n}` != keep)
			fs.unlink(`${pt.STATE_DIR}/${n}`);
}

/* next: the state that could not be set up, on top of the one on record */
function teardown(next) {
	for (let s in uniq([ read_json(STATE), next ])) {
		carry_out(pt.unplan(s));
		if (s?.x)
			flush_conntrack([ s.prefix ? 'all' : s.x ]);
	}
	fs.unlink(STATE);
	drop_leases(null);
}

/* -> seconds to the next look, or null */
function reconcile() {
	let on = pt.configured(c);
	let prev = read_json(STATE);

	if (!on) {
		if (prev) {
			teardown();
			service_reload();
		}
		return null;
	}

	let bus = connect();
	let ifstat = (n) => bus?.call(`network.interface.${n}`, 'status');
	let n = pt.next_state(prev, on.cfg, ifstat(pt.WAN), ifstat(pt.WAN6), uptime());
	let s = n.state;

	bus?.disconnect();
	if (!s.x)
		return n.again;
	s.mtu = on.mtu ?? pt.MTU;
	if (prev?.downstream != s.downstream)
		s.port_mtu = s.woken = null;
	s.port_mtu ??= int(trim(fs.readfile(`/sys/class/net/${s.downstream}/mtu`) ?? '')) || null;

	if (on.v6)
		wake_ipv6(s);

	/* a step that fails: everything goes away again, no half-made path */
	if (!carry_out(pt.plan(s, prev))) {
		log('could not set up the passthrough: taking it down again');
		teardown(s);
		service_reload();
		return null;
	}
	if (!write_file(STATE, sprintf('%J\n', s))) {
		log(`cannot write ${STATE}: taking the passthrough down`);
		teardown(s);
		service_reload();
		return null;
	}
	/* last: a flow set up before the new routes would be a wrong one */
	flush_conntrack(n.flush);
	if (prev?.x != s.x)
		drop_leases(pt.lease_file(s));
	if (prev?.up != s.up || prev?.x != s.x)
		log(s.up ? 'the router behind gets the ISP\'s address' : 'no session: DHCP stopped, traffic refused');
	service_reload();

	return n.again;
}

/* reconcile() under the lock, and again when a grace time ends */
function apply() {
	let l = lock();
	let again = reconcile();

	l?.close();
	if (again != null)
		detach(`sleep ${again + 1}; exec ${SELF} apply`);
}

function commit() {
	for (let conf in pt.CONFIGS)
		c.commit(conf);
}

/*
 * procd's triggers reload network, firewall, dnsmasq and odhcpd. The events
 * are sent here because reload_config only sends them for files that differ
 * from its record, and that record can be of these very settings: the start
 * script makes it before boot() below undoes a trial, so the next trial would
 * look like no change. procd joins events that come within a second.
 */
function reload_config() {
	let bus = connect();

	for (let conf in pt.CONFIGS)
		bus?.call('service', 'event', { type: 'config.change', data: { package: conf } });
	bus?.disconnect();
	system([ '/sbin/reload_config' ]);
}

function set_trial(min) {
	let m = int(min);

	if (!(m >= 1 && m <= TRIAL_MAX))
		return 'badminutes';

	return write_file(TRIAL, `${uptime() + m * 60}\n`) ? null : 'nostate';
}

function enable(downstream, vlan, minutes) {
	let l = lock();
	let on = pt.configured(c);
	let e;

	if (on) {
		if (minutes == null || !on.trial) return 'already';
		e = set_trial(minutes);
		if (!e) service_reload();
		return e;
	}

	let p = pt.ports(c, { downstream, vlan });

	if (p.error)
		return p.error;
	if (minutes != null && (e = set_trial(minutes)) != null)
		return e;
	e = pt.stage(c, p, minutes != null);
	if (e) {
		fs.unlink(TRIAL);
		return e;
	}
	commit();
	log(`on: ${p.device} for the router behind ${p.downstream}${minutes != null ? `, a trial of ${int(minutes)} min` : ''}`);
	reload_config();
	service_reload();
	l?.close();

	return null;
}

function confirm() {
	if (!pt.configured(c)?.trial)
		return 'notrial';
	c.delete('network', pt.LAN, 'trial');
	c.commit('network');
	fs.unlink(TRIAL);
	log('confirmed');
	service_reload();

	return null;
}

function revert(boot) {
	let l = lock();
	let e = pt.unstage(c);

	if (e)
		return e;
	commit();
	log(boot ? 'the router restarted during a trial: settings from before' : 'off: settings from before');
	fs.unlink(TRIAL);
	if (!boot) {
		teardown();
		reload_config();
		service_reload();
	}
	l?.close();

	return null;
}

/* the settings of a trial do not outlive a restart, whatever caused it. Runs
 * before the network and the firewall start */
function boot() {
	return pt.configured(c)?.trial && !fs.access(TRIAL) ? revert(true) : null;
}

/* what procd runs: "<name> <command line>" per line */
function services() {
	let on = pt.configured(c);
	let s = read_json(STATE);

	if (!on)
		return;
	if (s?.up && s.x)
		print('dhcp ', join(' ', pt.dhcp_cmd(s, on.mtu)), '\n');
	if (on.v6)
		print(`pd /usr/bin/ucode /usr/share/g2425g-passthrough/pt-pd.uc -i ${on.cfg.downstream} -s ${STATE} -t ${pt.TABLE}\n`);
	if (on.trial)
		print(`trial ${SELF} trial-wait\n`);
}

function trial_wait() {
	while (true) {
		let left = int(fs.readfile(TRIAL) ?? '0') - uptime();

		if (left <= 0) break;
		sleep(min(left, 5) * 1000);
	}
	/* detached: undoing it stops this process */
	detach(`exec ${SELF} revert`);
}

function status() {
	let on = pt.configured(c);
	let s = read_json(STATE);
	let now = uptime();
	let o = { configured: on != null, up: false };

	if (!on) {
		let p = pt.ports(c);

		return p.error ? o : { ...o, candidate: { device: p.device, downstream: p.downstream } };
	}

	let bus = connect();
	let w = bus?.call(`network.interface.${pt.WAN}`, 'status');

	bus?.disconnect();
	o = { ...o, device: on.cfg.device, downstream: on.cfg.downstream, ipv6: on.v6, session: w?.up ? 'up' : 'down',
		trial_left: on.trial ? max(0, int(fs.readfile(TRIAL) ?? '0') - now) : null,
		error: w?.up ? null : w?.errors?.[0]?.code };
	if (!s?.x)
		return o;

	let lease = pt.parse_lease(fs.readfile(pt.lease_file(s)));
	let flows = { v4: 0, v6: 0 };
	let f = fs.open(`${PROC}/net/nf_conntrack`, 'r');
	let six = pt.long_prefix(s.prefix);

	for (let l = f?.read('line'); length(l); l = f.read('line'))
		if (index(l, 'HW_OFFLOAD') >= 0) {
			if (index(l, `=${s.x} `) >= 0) flows.v4++;
			else if (six && index(l, `=${six}`) >= 0) flows.v6++;
		}
	f?.close();

	return { ...o, up: s.up, address: s.x, gateway: s.gw, dns: s.dns, uptime: s.up && s.lost4 == null ? now - s.since : null,
		lease: lease ? { ...lease, expires: max(0, lease.expires - time()) } : null,
		prefix: s.prefix, prefix_valid: s.prefix ? max(0, s.valid - (now - s.at)) : null,
		prefix_client: s.prefix ? read_json(`${pt.STATE_DIR}/pd.json`) : null, offloaded: flows };
}

let [ cmd, a1, a2, a3 ] = ARGV;
let err = null;

switch (cmd) {
case 'apply': apply(); exit(0);
case 'down': {
	let l = lock();
	teardown();
	service_reload();
	l?.close();
	break;
}
case 'enable': err = enable(a1, a2, null); break;
case 'trial': err = enable(a2, a3, a1 ?? ''); break;
case 'confirm': err = confirm(); break;
case 'revert': err = revert(false); break;
case 'status': printf('%J\n', status()); exit(0);
case 'hotplug':
	/* every interface event comes here: leave at once when it is not ours */
	if (a2 in [ pt.WAN, pt.WAN6, pt.LAN ] && a1 in [ 'ifup', 'ifupdate', 'ifdown' ] && (pt.configured(c) || fs.access(STATE)))
		apply();
	exit(0);
case 'boot': err = boot(); break;
case 'services': services(); exit(0);
case 'trial-wait': trial_wait(); exit(0);
default:
	warn('usage: g2425g-passthrough apply|down|enable [LANPORT [VLAN]]|trial MINUTES [LANPORT [VLAN]]|confirm|revert|status\n');
	exit(2);
}
printf('%J\n', err ? { error: err } : { ok: true });
exit(err ? 1 : 0);
