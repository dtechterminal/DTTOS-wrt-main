#!/usr/bin/env ucode
// g2425g-passthrough: the small DHCPv6 server that hands the ISP's whole
// delegated prefix to the router behind this one.
//
//   ucode pt-pd.uc -i <downstream device> -s <state.json> -t <routing table>
//
// Why it exists: some ISPs delegate a single /64. odhcpd keeps the first /64
// of a delegation for this router, so it cannot pass a lone one on, and its
// relay mode adds no route back. This one answers IA_PD with exactly the
// prefix in state.json and routes it to the client.
//
// state.json (written by the package's root script, replaced by rename; read
// again when it changes): prefix ("addr/len", or null), preferred and valid
// (seconds left at uptime "at"; null: no limit), old (prefixes that ended),
// dns (its IPv6 entries are passed on).
// pd.json (written here, in the same directory): { prefix, ll, duid, iaid,
// renewed }: who has the prefix, and the uptime of the last renewal; all null
// without a client. A restarted server takes its lease from it again.
//
// Who gets the prefix: one client, known by its DUID. Another one is told
// NoPrefixAvail until the first released it, or was silent for HOLD
// (2 x T2, so it missed its renewal and its rebind). The same DUID may come
// back with another IAID or link-local address: the last one counts.
//
// The lifetimes are longer than HOLD, so a short outage does not renumber
// the network behind; T1 is short, so a new prefix is picked up in about a
// minute. The prefixes it had before are then sent with lifetime 0.
// While the ISP session is down (prefix null) a renewal is answered with
// what is left of the last grant, never more: the client keeps asking every
// T1 instead of backing off for minutes.
//
// Everything received is untrusted: each option is bounds-checked, a
// malformed message is dropped whole, and only addresses that were parsed
// and written again reach a command line.
//
// Tests: -x reads "time N", "tick" and "pkt <source> <hex>" lines from stdin
// and prints the answers and routes instead of using a socket and ip;
// -m MAC, -1 T1, -2 T2 replace the device's address and the timers.

'use strict';

import * as fs from 'fs';

const T1 = 60, T2 = 90, PREFERRED = 900, VALID = 1800;
const CLIENT_GROUP = 'ff02::1:2', SERVER_PORT = 547;
const SOL_MAX_RT = 60;		/* the least a client accepts (RFC 8415 21.24) */
const MAX_OPTS = 64, MAX_IAS = 8, MAX_PREFIXES = 8, MAX_DUID = 130;
/* how often an ended prefix is named: odhcp6c lists it in its next renewal
   because it was named in the last answer, and would keep it for good */
const TELL = 3;
const FOREVER = 0xffffffff;

const SOLICIT = 1, ADVERTISE = 2, REQUEST = 3, CONFIRM = 4, RENEW = 5, REBIND = 6,
	REPLY = 7, RELEASE = 8, DECLINE = 9, INFORMATION = 11;
const O_CLIENTID = 1, O_SERVERID = 2, O_IA_NA = 3, O_IA_TA = 4, O_IAADDR = 5, O_PREFERENCE = 7,
	O_STATUS = 13, O_RAPID = 14, O_DNS = 23, O_IA_PD = 25, O_IAPREFIX = 26, O_SOL_MAX_RT = 82;
const NO_ADDRS = 2, NO_BINDING = 3, NOT_ON_LINK = 4, NO_PREFIX = 6;

let opt = {};

for (let i = 0; i < length(ARGV); i++) {
	let m = match(ARGV[i], /^-([istm12x])$/);

	if (!m || (m[1] != 'x' && i + 1 >= length(ARGV))) {
		warn('usage: pt-pd.uc -i device -s state.json -t table\n');
		exit(1);
	}
	opt[m[1]] = m[1] == 'x' ? true : ARGV[++i];
}

if (!match(opt.i ?? '', /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$/) || !match(opt.t ?? '', /^[0-9]{1,10}$/) || !length(opt.s)) {
	warn('usage: pt-pd.uc -i device -s state.json -t table\n');
	exit(1);
}

const dev = opt.i, table = opt.t, test = !!opt.x;
const t1 = +(opt['1'] ?? T1), t2 = +(opt['2'] ?? T2), hold = 2 * t2;
const pdfile = (fs.dirname(opt.s) ?? '.') + '/pd.json';

const log = (s) => test ? null : warn(`pt-pd: ${s}\n`);

let clock = 0;		/* tests only */

function now() {
	return test ? clock : int(split(fs.readfile('/proc/uptime') ?? '0', '.')[0]);
}

/* ---- bytes ---- */

const u16 = (n) => chr((n >> 8) & 255, n & 255);
const u32 = (n) => chr((n >> 24) & 255, (n >> 16) & 255, (n >> 8) & 255, n & 255);
const r16 = (b, o) => (ord(b, o) << 8) | ord(b, o + 1);
const option = (code, data) => u16(code) + u16(length(data)) + data;
const status = (code, text) => option(O_STATUS, u16(code) + text);

function tohex(b) {
	let s = '';

	for (let i = 0; i < length(b); i++)
		s += sprintf('%02x', ord(b, i));

	return s;
}

function unhex(s) {
	if (type(s) != 'string' || length(s) % 2 || !match(s, /^[0-9a-f]*$/))
		return null;

	let b = [];

	for (let i = 0; i < length(s); i += 2)
		push(b, chr(hex(substr(s, i, 2))));

	return join('', b);
}

/* the options in b[from..to) -> [ { code, from, to } ], null when malformed */
function options(b, from, to) {
	let l = [];

	while (from < to) {
		if (to - from < 4 || length(l) >= MAX_OPTS)
			return null;

		let n = r16(b, from + 2);

		if (n > to - from - 4)
			return null;
		push(l, { code: r16(b, from), from: from + 4, to: from + 4 + n });
		from += 4 + n;
	}

	return l;
}

const first = (l, code) => filter(l, (o) => o.code == code)[0];

/* 16 address bytes and a length -> { key: "addr/len" without host bits, bytes } */
function mkprefix(a, len) {
	let b = map(a, (x, i) => {
		let n = len - i * 8;

		return n >= 8 ? x : n <= 0 ? 0 : x & (0xff << (8 - n)) & 0xff;
	});

	return { key: `${arrtoip(b)}/${len}`, bytes: chr(len) + chr(...b) };
}

function parse_prefix(s) {
	let m = type(s) == 'string' ? match(s, /^([0-9a-fA-F:.]+)\/([0-9]{1,3})$/) : null;
	let a = m ? iptoarr(m[1]) : null;

	return a && length(a) == 16 && +m[2] >= 1 && +m[2] <= 128 ? mkprefix(a, +m[2]) : null;
}

/* ---- the upstream side: state.json ---- */

let up = { prefix: null, old: [], dns: '' };
let seen = null;

function load_state() {
	let s = fs.stat(opt.s);
	let id = s ? `${s.inode}.${s.mtime}.${s.size}` : '';

	/* a rename within the same second and of the same size has another inode */
	if (id == seen)
		return false;
	seen = id;

	let j = null;

	try { j = s ? json(fs.readfile(opt.s)) : null; } catch (e) { log(`${opt.s}: not readable`); }
	if (type(j) != 'object')
		j = {};

	let at = +(j.at ?? now());
	let end = (v) => v == null || +v >= FOREVER ? null : at + int(+v);

	up = {
		prefix: j.up === false ? null : parse_prefix(j.prefix),
		preferred: end(j.preferred), valid: end(j.valid),
		old: filter(map(type(j.old) == 'array' ? j.old : [], parse_prefix), (p) => p != null),
		dns: join('', map(filter(map(type(j.dns) == 'array' ? j.dns : [], (a) => type(a) == 'string' ? iptoarr(a) : null),
			(a) => a && length(a) == 16), (a) => chr(...a)))
	};

	return true;
}

/* what may be promised now, [ preferred, valid ]; null without a prefix */
function lifetimes(t) {
	if (!up.prefix)
		return null;

	let v = up.valid == null ? VALID : min(VALID, up.valid - t);
	let p = min(v, up.preferred == null ? PREFERRED : min(PREFERRED, up.preferred - t));

	return v > 0 ? [ max(p, 0), v ] : null;
}

/* ---- the lease and its route ---- */

let lease = null;	/* { duid, iaid (hex), ll, prefix, renewed, preferred, valid (uptimes) } */
let told = {};		/* ended prefix -> how often it was named */
let route = null;	/* { key, ll } as installed */

function ip(...args) {
	if (test) {
		print(`ip ${join(' ', args)}\n`);
		return 0;
	}

	return system([ '/bin/sh', '-c', 'exec ip "$@" 2>/dev/null', 'sh', ...args ]);
}

function save() {
	let l = lease ?? {};

	fs.writefile(`${pdfile}.new`, sprintf('%J\n', { prefix: l.prefix ?? null, ll: l.ll ?? null, duid: l.duid ?? null, iaid: l.iaid ?? null, renewed: l.renewed ?? null }));
	fs.rename(`${pdfile}.new`, pdfile);
}

/* the route as the lease wants it; force: put it back even if it was there
   (the root script may have cleared the table) */
function sync_route(t, force) {
	let want = lease && lifetimes(t) && lease.prefix == up.prefix.key ? { key: lease.prefix, ll: lease.ll } : null;

	if (route && route.key != want?.key) {
		ip('-6', 'route', 'del', route.key, 'dev', dev, 'table', table);
		route = null;
	}
	if (want && (force || route?.ll != want.ll)) {
		if (ip('-6', 'route', 'replace', want.key, 'via', want.ll, 'dev', dev, 'table', table) == 0)
			route = want;
		else
			log(`the route to ${want.key} could not be set`);
	}
}

function drop(why) {
	log(`${lease.prefix} is free again (${why})`);
	lease = null;
	save();
}

/* a restarted server: the lease it had, and the route that is still there */
function restore() {
	let j = null;

	try { j = json(fs.readfile(pdfile)); } catch (e) {}

	let p = parse_prefix(j?.prefix), t = now();

	if (!p || !match(j.ll ?? '', /^fe[89ab][0-9a-f]:[0-9a-f:]+$/) || !length(unhex(j.duid)) || length(unhex(j.iaid)) != 4 ||
	    type(j.renewed) != 'int' || j.renewed > t || j.renewed + VALID <= t)
		return;
	lease = { duid: j.duid, iaid: j.iaid, ll: j.ll, prefix: p.key, renewed: j.renewed, preferred: j.renewed + PREFERRED, valid: j.renewed + VALID };
	route = { key: p.key, ll: j.ll };
}

function tick(force) {
	let changed = load_state(), t = now();

	if (lease && t >= lease.valid)
		drop('expired');
	sync_route(t, changed || force);
}

/* ---- the answers ---- */

/* may this DUID have the prefix? */
const allowed = (duid, t) => !lease || lease.duid == duid || t - lease.renewed >= hold;

const iaprefix = (p, pref, valid) => option(O_IAPREFIX, u32(pref) + u32(valid) + p.bytes);

/* a non-temporary or temporary address: this router has none to give */
function ia_na(b, o) {
	return option(o.code, substr(b, o.from, 4) + (o.code == O_IA_NA ? u32(0) + u32(0) : '') + status(NO_ADDRS, 'only a prefix'));
}

/*
 * One IA_PD. m: { type, duid, ll, commit }; taken: the prefix already went
 * into another IA_PD of this message. -> { data: the option, given }, or
 * null when the option is malformed
 */
function ia_pd(b, o, m, t, taken) {
	let sub = options(b, o.from + 12, o.to);

	if (!sub)
		return null;

	let head = substr(b, o.from, 4), iaid = tohex(head);
	let renewal = m.type == RENEW || m.type == REBIND;
	let mine = lease && lease.duid == m.duid;
	let has = {}, body = '', n = 0, left = 0, moved = false;

	for (let s in sub) {
		if (s.code != O_IAPREFIX)
			continue;
		if (s.to - s.from < 25 || ord(b, s.from + 8) > 128)
			return null;

		let a = [];

		for (let i = 0; i < 16; i++)
			push(a, ord(b, s.from + 9 + i));

		let p = mkprefix(a, ord(b, s.from + 8));

		has[p.key] = p;
	}

	let life = lifetimes(t);

	if (life && !taken && allowed(m.duid, t)) {
		body = iaprefix(up.prefix, ...life);
		left = life[1];
		delete has[up.prefix.key];

		if (m.commit) {
			let was = lease;

			moved = was != null && was.prefix != up.prefix.key;
			if (moved || was?.duid != m.duid)
				told = {};
			lease = { duid: m.duid, iaid, ll: m.ll, prefix: up.prefix.key, renewed: t, preferred: t + life[0], valid: t + life[1] };
			if (was?.duid != lease.duid || was?.prefix != lease.prefix || was?.ll != lease.ll)
				log(`${lease.prefix} goes to ${lease.ll}`);
			save();
			sync_route(t, true);
		}
	}
	else if (renewal && !life && mine && lease.iaid == iaid && has[lease.prefix] && lease.valid > t &&
	         !length(filter(up.old, (p) => p.key == lease.prefix))) {
		/* no session right now: what is left of the last grant */
		body = iaprefix(has[lease.prefix], max(lease.preferred - t, 0), lease.valid - t);
		left = lease.valid - t;
		delete has[lease.prefix];
	}

	let given = length(body) > 0;

	if (renewal) {
		/* a prefix that ended is named once more even if the client did not
		   list it; after that only when it does */
		if (moved)
			for (let p in up.old)
				if (p.key != up.prefix?.key)
					has[p.key] = p;
		for (let k, p in has) {
			if (n >= MAX_PREFIXES)
				break;
			if (mine && (told[k] ?? 0) >= TELL)
				continue;
			if (length(told) >= MAX_OPTS)
				told = {};
			told[k] = (told[k] ?? 0) + 1;
			body += iaprefix(p, 0, 0);
			n++;
		}
	}

	if (!length(body))
		body = status(renewal ? NO_BINDING : NO_PREFIX, 'no prefix');

	let a = t1, c = t2;

	/* the last seconds of a delegation: ask again before they are over */
	if (left && left < 2 * t2) {
		a = min(t1, max(left / 2, 1));
		c = min(t2, max(left * 4 / 5, a));
	}

	return { data: option(O_IA_PD, head + u32(a) + u32(c) + body), given };
}

/* message b from the link-local address ll -> the answer, or null */
function answer(b, ll, sid) {
	if (length(b) < 4 || !match(ll ?? '', /^fe[89ab][0-9a-f]:[0-9a-f:]+$/))
		return null;

	let mt = ord(b, 0);

	if (!(mt in [ SOLICIT, REQUEST, CONFIRM, RENEW, REBIND, RELEASE, DECLINE, INFORMATION ]))
		return null;

	let l = options(b, 4, length(b));

	if (!l)
		return null;

	let cid = first(l, O_CLIENTID), srv = first(l, O_SERVERID);
	let ias = filter(l, (o) => o.code in [ O_IA_NA, O_IA_TA, O_IA_PD ]);

	if (cid ? cid.to - cid.from < 3 || cid.to - cid.from > MAX_DUID : mt != INFORMATION)
		return null;
	if (srv ? substr(b, srv.from, srv.to - srv.from) != sid || mt in [ SOLICIT, CONFIRM, REBIND ]
	        : mt in [ REQUEST, RENEW, RELEASE, DECLINE ])
		return null;
	if (length(ias) > MAX_IAS || (length(ias) && mt == INFORMATION) ||
	    length(filter(ias, (o) => o.to - o.from < (o.code == O_IA_TA ? 4 : 12))))
		return null;

	let t = now();
	let duid = cid ? substr(b, cid.from, cid.to - cid.from) : '';
	let out = option(O_SERVERID, sid) + (cid ? option(O_CLIENTID, duid) : '');
	let rapid = mt == SOLICIT && first(l, O_RAPID) != null;
	let m = { type: mt, duid: tohex(duid), ll, commit: mt != SOLICIT || rapid };

	if (mt == CONFIRM) {
		/* addresses only (a client with a prefix sends REBIND), and none is from here */
		for (let o in ias) {
			if (o.code == O_IA_PD)
				continue;

			let sub = options(b, o.from + (o.code == O_IA_TA ? 4 : 12), o.to);

			if (!sub)
				return null;
			if (first(sub, O_IAADDR))
				return chr(REPLY) + substr(b, 1, 3) + out + status(NOT_ON_LINK, '');
		}
		return null;
	}

	if (mt == RELEASE || mt == DECLINE) {
		for (let o in ias) {
			if (o.code == O_IA_PD && lease?.duid == m.duid && lease.iaid == tohex(substr(b, o.from, 4))) {
				if (mt == RELEASE) {
					drop('released');
					sync_route(t);
				}
			}
			else
				out += option(o.code, substr(b, o.from, 4) + (o.code == O_IA_TA ? '' : u32(0) + u32(0)) + status(NO_BINDING, ''));
		}

		return chr(REPLY) + substr(b, 1, 3) + out + status(0, '');
	}

	/* all of the message must be sound before anything is granted */
	for (let o in ias) {
		if (o.code != O_IA_PD)
			continue;

		let sub = options(b, o.from + 12, o.to);

		if (!sub || length(filter(sub, (s) => s.code == O_IAPREFIX && (s.to - s.from < 25 || ord(b, s.from + 8) > 128))))
			return null;
	}

	let taken = false;

	for (let o in ias) {
		if (o.code != O_IA_PD) {
			out += ia_na(b, o);
			continue;
		}

		let r = ia_pd(b, o, m, t, taken);

		if (!r)
			return null;
		out += r.data;
		taken = taken || r.given;
	}

	if (rapid)
		out += option(O_RAPID, '');
	if (mt == SOLICIT && !rapid)
		out += option(O_PREFERENCE, chr(255));
	if (length(up.dns))
		out += option(O_DNS, up.dns);
	out += option(O_SOL_MAX_RT, u32(SOL_MAX_RT));

	return chr(mt == SOLICIT && !rapid ? ADVERTISE : REPLY) + substr(b, 1, 3) + out;
}

/* DUID-LL (RFC 8415 11.4) from the device's MAC address, or null */
function server_id() {
	let m = unhex(replace(lc(trim(opt.m ?? fs.readfile(`/sys/class/net/${dev}/address`) ?? '')), /:/g, ''));

	return length(m) == 6 ? u16(3) + u16(1) + m : null;
}

/* ---- main ---- */

if (test) {
	let sid = server_id(), started = false;

	for (let line = fs.stdin.read('line'); length(line); line = fs.stdin.read('line')) {
		let w = split(trim(line), ' ');

		if (w[0] == 'time')
			clock = +w[1];
		if (!started) {
			started = true;
			restore();
		}
		tick();
		if (w[0] == 'pkt') {
			let r = answer(unhex(w[2] ?? '') ?? '', w[1], sid);

			print(r ? tohex(r) : 'none', '\n');
		}
	}
	exit(0);
}

const socket = require('socket');

let sock = null, sockif = null, sid = null;

/* the socket follows the device: netifd may remove and create it again */
function follow() {
	let idx = trim(fs.readfile(`/sys/class/net/${dev}/ifindex`) ?? '');

	if (idx == sockif)
		return false;
	sock?.close();
	sock = null;
	sockif = null;
	if (idx == '' || !(sid = server_id()))
		return false;

	let s = socket.create(socket.AF_INET6, socket.SOCK_DGRAM | socket.SOCK_NONBLOCK);

	if (s?.setopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, dev) &&
	    s.setopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, true) &&
	    s.setopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, true) &&
	    s.bind({ family: socket.AF_INET6, address: '::', port: SERVER_PORT }) &&
	    s.setopt(socket.IPPROTO_IPV6, socket.IPV6_ADD_MEMBERSHIP, { multiaddr: CLIENT_GROUP, interface: dev })) {
		sock = s;
		sockif = idx;
		log(`answering on ${dev}`);
		return true;
	}

	log(`${dev}: ${socket.error()}`);
	s?.close();

	return false;
}

restore();

while (true) {
	/* a device that is new has lost its routes */
	tick(follow());

	if (!sock) {
		sleep(1000);
		continue;
	}

	let ev = socket.poll(1000, [ sock, socket.POLLIN ]);

	if (!ev?.[0]?.[1])
		continue;

	let from = {}, b = sock.recv(2048, 0, from);

	if (b == null) {
		/* the device is going away: don't spin on the error */
		sleep(200);
		continue;
	}
	tick();

	let r = answer(b, from.address, sid);

	if (r)
		sock.send(r, 0, from);
}
