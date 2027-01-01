#!/usr/bin/ucode -S
// SPDX-License-Identifier: GPL-2.0-only
//
// /usr/libexec/g2425g-voice/generate [--check]
//
// Renders the Asterisk configuration for the G-2425G phone port from
// /etc/config/g2425g-voice into ETCDIR (tmpfs):
//   pjsip.conf extensions.conf en75xx.conf rtp.conf modules.conf http.conf
//   cdr.conf cdr_custom.conf                     (generated; the call log)
//   indications.conf                             (stock file, one line changed)
//   asterisk.conf     (our [directories], the stock file's other sections)
//   every other /etc/asterisk/*.conf              (symlink to the stock file)
// /etc/init.d/g2425g-voice runs Asterisk with "-C ETCDIR/asterisk.conf".
// /etc/asterisk itself is never written.
//
// SIP binds to the address of g2425g-voice.main.lan_interface (accounts:
// main.wan_interface when it has one), read from netifd at each run.
// Accounts whose server is IPv6 (ip_version, or auto: an IPv6 literal or a
// name with only AAAA records) bind to the global IPv6 address of
// main.wan_interface, of its DHCPv6 child <wan>_6, or of <wan>6; when the
// provider only delegates a prefix (PPPoE often does), to the address that
// prefix gives main.lan_interface; else ::.
// Enabling lan_softphone or webphone without a password generates one
// (UCI, 0600); it is never printed or logged.
// The web phone (section webphone) gets Asterisk's HTTPS server for its
// secure websocket, with the web interface's certificate (uhttpd.main.cert
// and .key, DER or PEM) copied as PEM to ETCDIR/webrtc.crt and webrtc.key.
//
// Generated files are 0600, owned by the asterisk user when it exists.
// Prints one JSON object (state, accounts, changed files, warnings); it
// never prints file contents or field values.
//
// --check validates and prints the summary without writing anything.
//
// IMS (package g2425g-ims, optional): with g2425g-ims.main.mode != off and
// a provisioned sip.env (voice.SIP_ENV), the Jio profile from
// cortex.ims (loaded at run time, not a package dependency) takes the
// place of account handoff.voice_account and serves handoff.line. With
// IMS off the output is the same as without g2425g-ims.
'use strict';

import * as fs from 'fs';
import { cursor } from 'uci';
import * as ubusmod from 'ubus';
import * as voice from 'g2425g.voice';

const ETCDIR = voice.ETC_DIR;
const STOCK = '/etc/asterisk';
const GENERATED = voice.GENERATED;
const SRTP_MODULE = `${voice.MODULE_DIR}/${voice.SRTP_MODULE}`;
const CONF = 'g2425g-voice';
const DELTA = voice.UCI_DELTA;

function load() {
	let c = cursor();
	let cfg = { country: c.get(...split(voice.COUNTRY_UCI, '.')), main: {}, lines: {}, accounts: {}, softphone: null, webphone: null };

	c.load('g2425g-voice');
	c.foreach('g2425g-voice', null, function(s) {
		let o = {};

		for (let k, v in s)
			if (substr(k, 0, 1) != '.')
				o[k] = v;

		if (s['.type'] == 'voice' && s['.name'] == 'main')
			cfg.main = o;
		else if (s['.type'] == 'line')
			cfg.lines[s['.name']] = o;
		else if (s['.type'] == 'account')
			cfg.accounts[s['.name']] = o;
		else if (s['.type'] == 'softphone' && s['.name'] == 'lan_softphone')
			cfg.softphone = o;
		else if (s['.type'] == 'webphone' && s['.name'] == 'webphone')
			cfg.webphone = o;
	});

	return cfg;
}

/* opts.ims for voice.render(), or null; pushes warnings (no values) */
/* voice.codecs_installed(); null without any codec module (no Asterisk
 * yet: nothing to filter) */
function codecs_installed() {
	let c = voice.codecs_installed();

	return length(filter(values(c), (v) => v)) ? c : null;
}

/* [ { asn, name } ] for codec "auto": the ISP lookup's answers (cortex.isp,
 * tmpfs) for the voice interface's device, then for the uplink */
function isps(conn, iface) {
	let out = [];
	let dev = (iface && iface != 'wan') ? conn?.call(`network.interface.${iface}`, 'status')?.l3_device : null;

	for (let f in voice.isp_cache_files(dev)) {
		if (!match(f, /^[A-Za-z0-9_.\/-]+$/)) continue;

		let j = null;

		try { j = json(fs.readfile(f) ?? 'null'); } catch (e) {}
		if (type(j) == 'object' && (j.asn != null || j.name != null))
			push(out, { asn: j.asn, name: j.name });
	}

	/* nothing known yet: start the lookup (cortex.isp runs it in the
	 * background, at most once per 10 minutes, and only when the ISP
	 * lookup is on); the next reload sees the answer */
	if (!length(out))
		conn?.call('cortex.isp', 'status');

	return out;
}

function ims_opts(warnings) {
	let c = cursor();

	if (!c.load('g2425g-ims'))
		return null;

	let mode = c.get('g2425g-ims', 'main', 'mode') ?? 'off';

	if (mode == 'off')
		return null;

	let env = fs.readfile(voice.SIP_ENV);

	if (env == null)
		return null;

	let fn = null;

	try {
		fn = loadstring("import { jio_pjsip_fragment } from 'cortex.ims'; return jio_pjsip_fragment;", { raw_mode: true })();
	}
	catch (e) {
		push(warnings, 'ims: module cortex.ims not available, IMS profile not rendered');
		return null;
	}

	/* the IMS offer: Jio's codecs (voice.PROVIDERS.jio), minus codecs
	 * whose module is missing (an older add-on has no amr-wb format) */
	let jio = fn;
	let ok = codecs_installed();
	let offer = filter(voice.PROVIDERS.jio.codecs, (c) => ok?.[c] !== false);

	fn = (p) => jio({ ...p, codecs: map(offer, (c) => voice.ASTERISK_CODEC[c] ?? c) });

	let r = voice.ims_handoff(mode, env, fn, {
		account: c.get('g2425g-ims', 'handoff', 'voice_account'),
		line: c.get('g2425g-ims', 'handoff', 'line')
	});

	if (r?.warning) {
		push(warnings, r.warning);
		return null;
	}

	return r;
}

function asterisk_ids() {
	for (let l in split(fs.readfile('/etc/passwd') ?? '', '\n')) {
		let f = split(l, ':');

		if (f[0] == 'asterisk')
			return [ +f[2], +f[3] ];
	}

	return null;
}

/* { ip, cidr } of a netifd interface, or null */
function iface_addr(conn, name) {
	let st = conn?.call(`network.interface.${name}`, 'status');
	let a = st?.up ? st['ipv4-address']?.[0] : null;

	if (!a?.address) return null;

	let o = map(split(a.address, '.'), (x) => +x);
	let bits = +a.mask;
	let net = [];

	for (let i = 0; i < 4; i++) {
		let b = bits - i * 8;
		let m = b >= 8 ? 255 : (b <= 0 ? 0 : (0xff << (8 - b)) & 0xff);

		push(net, o[i] & m);
	}

	return { ip: a.address, cidr: `${join('.', net)}/${bits}` };
}

function global6(a) {
	return match(a ?? '', /^[23][0-9a-fA-F]{0,3}:/) != null;
}

/* { ip }: a global IPv6 address of the WAN (wan, wan_6, wan6), else the
 * router's address in a delegated prefix (on the LAN), else null */
function iface_addr6(conn, wan, lan) {
	for (let n in [ wan, `${wan}_6`, `${wan}6` ]) {
		let st = conn?.call(`network.interface.${n}`, 'status');

		if (!st?.up) continue;
		for (let a in st['ipv6-address'] ?? [])
			if (global6(a?.address))
				return { ip: a.address };
	}

	let st = conn?.call(`network.interface.${lan}`, 'status');

	if (st?.up)
		for (let a in st['ipv6-prefix-assignment'] ?? [])
			if (global6(a?.['local-address']?.address))
				return { ip: a['local-address'].address };

	return null;
}

/* the SIP Interface for voice.voice_dns(): { name, ip, ip6, dns } or null.
 * A voice VLAN keeps its DNS servers out of the router's resolver
 * (peerdns 0): netifd lists them under "inactive". */
function iface_dns(conn, name, a4, a6) {
	let st = conn?.call(`network.interface.${name}`, 'status');

	if (!st?.up) return null;

	return { name, ip: a4?.ip, ip6: a6?.ip,
		dns: uniq([ ...(st['dns-server'] ?? []), ...(st.inactive?.['dns-server'] ?? []) ]) };
}

/* the SIP Interface for voice.voice_firewall(): { name, device } or null */
function iface_dev(conn, name) {
	let st = conn?.call(`network.interface.${name}`, 'status');

	return (st?.up && st.l3_device) ? { name, device: st.l3_device } : null;
}

/*
 * Keep voice_firewall()'s rules in the fw4 include (voice.VOICE_FW_INCLUDE),
 * like g2425g-cwmp's connection-request rule: written or removed only when
 * it changed, then fw4 reloads (atomic: a bad file leaves the old ruleset).
 * fw4 reads the include on every reload after that (an interface coming up).
 */
function voice_fw_apply(text) {
	let path = voice.VOICE_FW_INCLUDE;

	if (text == '') {
		if (!fs.unlink(path)) return;
	}
	else {
		if (fs.readfile(path) == text) return;
		let dir = '';

		for (let part in split(fs.dirname(path), '/')) {
			if (part == '') continue;
			dir += '/' + part;
			fs.mkdir(dir);
		}
		fs.writefile(`${path}.new`, text);
		fs.rename(`${path}.new`, path);
	}
	system('fw4 -q reload >/dev/null 2>&1 || /etc/init.d/firewall reload >/dev/null 2>&1');
}

/*
 * Keep voice_dns()'s rules in every dnsmasq instance's conf-dir
 * (/tmp/dnsmasq.<instance>.d). On a change dnsmasq restarts ("reload"
 * does not: procd only restarts it when its uci configuration changed),
 * and that takes a while with a large block list, so wait (at most 45 s
 * by the clock) until one of the names answers: they are looked up right
 * after this. The old instance can still answer for a moment, so the wait
 * is on a voice name, not on dnsmasq. Not every name resolves (a SIP
 * domain often has no address), and the voice network's DNS may not
 * answer for it at all: each lookup gets 2 s.
 */
const DNS_CONF = 'g2425g-voice.conf';

function voice_dns_apply(text) {
	let changed = false;

	for (let d in fs.glob('/tmp/dnsmasq.*.d') ?? []) {
		let path = `${d}/${DNS_CONF}`;

		if (text == '') {
			if (fs.unlink(path)) changed = true;
		}
		else if (fs.readfile(path) != text) {
			fs.writefile(`${path}.new`, text);
			fs.rename(`${path}.new`, path);
			changed = true;
		}
	}

	if (!changed) return;
	system('/etc/init.d/dnsmasq restart >/dev/null 2>&1');

	let names = uniq(map(match(text, /server=\/[a-z0-9.-]+\//g) ?? [], (m) => substr(m[0], 8, -1)));
	let end = time() + 45;

	while (length(names) && time() < end) {
		let up = false;

		for (let n in names) {
			let p = fs.popen(`timeout 2 nslookup '${n}' 127.0.0.1 2>/dev/null`, 'r');

			up = match(p?.read('all') ?? '', /\nName:/) != null;
			p?.close();
			if (up || time() >= end) break;
		}
		if (up) break;
		sleep(1000);
	}
}

/* DNS answer for host: { v4, v6 } (busybox nslookup through the local
 * resolver), null when the name does not resolve. host is a valid_host()
 * name: letters, digits, '-' and '.' only. */
let dns_cache = {};

function resolve(host) {
	if (exists(dns_cache, host)) return dns_cache[host];
	if (!match(host, /^[A-Za-z0-9.-]+$/)) return null;

	let r = { v4: false, v6: false };

	/* twice: the first lookup after boot can time out (cold cache) */
	for (let i = 0; i < 2 && !r.v4 && !r.v6; i++) {
		let p = fs.popen(`timeout 3 nslookup '${host}' 2>/dev/null`, 'r');
		let named = false;

		for (let l in split(p?.read('all') ?? '', '\n')) {
			if (match(l, /^Name:/)) { named = true; continue; }
			let m = named ? match(l, /^Address( [0-9]+)?:[ \t]*([0-9A-Fa-f:.]+)/) : null;

			if (!m) continue;
			if (index(m[2], ':') >= 0) r.v6 = true;
			else r.v4 = true;
		}
		p?.close();
	}

	return (dns_cache[host] = (r.v4 || r.v6) ? r : null);
}

/* 20 characters from /dev/urandom, no look-alikes */
function random_password() {
	const A = 'abcdefghijkmnpqrstuvwxyzACDEFGHJKLMNPQRTUVWXYZ2346789';
	let f = fs.open('/dev/urandom', 'r');
	let b = f.read(20);
	let s = '';

	f.close();
	for (let i = 0; i < length(b); i++)
		s += substr(A, ord(b, i) % length(A), 1);

	return s;
}

function rm_tree(dir) {
	for (let n in fs.lsdir(dir) ?? [])
		fs.unlink(`${dir}/${n}`);

	fs.rmdir(dir);
}

/* PEM text of a DER or PEM certificate / private key, or null */
function pem(data, what) {
	if (data == null || length(data) < 16) return null;
	if (index(data, '-----BEGIN ') >= 0) return data;
	if (ord(data, 0) != 0x30) return null;

	let label = 'CERTIFICATE';

	if (what == 'key') {
		/* SEQUENCE { INTEGER version, ... }: SEC1 EC (version 1, then an
		 * OCTET STRING), PKCS#8 (version 0, then a SEQUENCE) or PKCS#1
		 * RSA (version 0, then an INTEGER) */
		let l = ord(data, 1);
		let o = (l < 0x80) ? 2 : 2 + (l & 0x7f);

		if (ord(data, o) != 0x02 || ord(data, o + 1) != 0x01) return null;
		let ver = ord(data, o + 2), next = ord(data, o + 3);

		label = (ver == 1 && next == 0x04) ? 'EC PRIVATE KEY' : (next == 0x30 ? 'PRIVATE KEY' : 'RSA PRIVATE KEY');
	}

	let b = b64enc(data), lines = [];

	for (let i = 0; i < length(b); i += 64)
		push(lines, substr(b, i, 64));
	return `-----BEGIN ${label}-----\n${join('\n', lines)}\n-----END ${label}-----\n`;
}

function write_secret(path, text, ids) {
	let tmp = `${path}.tmp`;

	fs.unlink(tmp);

	let f = fs.open(tmp, 'wx', 0600);

	if (!f) return false;

	fs.chmod(tmp, 0600);
	if (ids) fs.chown(tmp, ids[0], ids[1]);
	f.write(text);
	f.close();

	return fs.rename(tmp, path);
}

let check = (ARGV[0] == '--check');
let cfg = load();
let main = voice.validate_main(cfg.main, cfg.country);
let out = { state: null, etcdir: ETCDIR, accounts: [], softphone: false, changed: [], warnings: [] };

if (main.value.enabled != '1' || main.value.config_source == 'raw') {
	out.state = (main.value.enabled != '1') ? 'disabled' : 'raw';

	if (!check && fs.access(ETCDIR)) {
		rm_tree(ETCDIR);
		out.changed = [ 'removed' ];
	}
	/* no phone service: no calls to let in (raw keeps whatever it has) */
	if (!check && main.value.enabled != '1')
		voice_fw_apply('');

	print(out, '\n');
	exit(0);
}

/* first enable of the LAN softphone or the web phone: generate its password */
for (let ph in [ [ 'softphone', 'lan_softphone', 'LAN softphone' ], [ 'webphone', 'webphone', 'web phone' ] ]) {
	let sec = cfg[ph[0]];

	if (check || !sec || !voice.bool(sec.enabled) || (sec.password ?? '') != '')
		continue;

	fs.mkdir(voice.STATE_DIR, voice.STATE_DIR_MODE);
	fs.mkdir(DELTA, 0700);

	let c = cursor(null, DELTA);
	let pw = random_password();

	c.load(CONF);
	c.set(CONF, ph[1], 'password', pw);
	c.commit(CONF);
	fs.chmod(`/etc/config/${CONF}`, 0600);
	sec.password = pw;
	system([ 'logger', '-t', 'g2425g-voice', `generated the ${ph[2]} password (uci get g2425g-voice.${ph[1]}.password)` ]);
}

/* the web phone's TLS certificate: the web interface's, as PEM */
let webrtc = null, webrtc_files = null;

if (cfg.webphone && voice.bool(cfg.webphone.enabled)) {
	let u = cursor();

	u.load('uhttpd');

	let crt = pem(fs.readfile(u.get('uhttpd', 'main', 'cert') ?? '/etc/uhttpd.crt'), 'cert');
	let key = pem(fs.readfile(u.get('uhttpd', 'main', 'key') ?? '/etc/uhttpd.key'), 'key');

	webrtc = { srtp: fs.access(SRTP_MODULE) ? true : false };
	if (crt && key) {
		webrtc.cert = `${ETCDIR}/webrtc.crt`;
		webrtc.key = `${ETCDIR}/webrtc.key`;
		webrtc_files = { 'webrtc.crt': crt, 'webrtc.key': key };
	}
}

let conn = ubusmod.connect();
let lan = iface_addr(conn, main.value.lan_interface);
let wan = iface_addr(conn, main.value.wan_interface);
let wan6 = iface_addr6(conn, main.value.wan_interface, main.value.lan_interface);
let dns_text = voice.voice_dns(cfg, iface_dns(conn, main.value.wan_interface, wan, wan6));
let fw_text = voice.voice_firewall(cfg, iface_dev(conn, main.value.wan_interface));
let isp_list = isps(conn, main.value.wan_interface);

conn?.disconnect();

if (!check) {
	voice_dns_apply(dns_text);
	voice_fw_apply(fw_text);
}

let ims_warnings = [];
let ims = ims_opts(ims_warnings);
let r = voice.render(cfg, {
	lan, wan, wan6, resolve,
	stock_indications: fs.readfile(`${STOCK}/indications.conf`),
	stock_asterisk: fs.readfile(`${STOCK}/asterisk.conf`),
	etcdir: ETCDIR,
	ims,
	webrtc,
	/* which codecs this Asterisk can transcode (the add-on's modules) */
	codecs: codecs_installed(),
	isps: isp_list
});

if (r.webphone)
	r.files = { ...r.files, ...webrtc_files };

out.state = 'generated';
out.accounts = r.accounts;
out.softphone = r.softphone;
out.webphone = r.webphone;
out.lan_ip = lan?.ip;
out.wan_ip = wan?.ip;
out.wan_ip6 = wan6?.ip;
out.warnings = [ ...r.warnings, ...ims_warnings ];
out.ims = r.ims;
out.codecs = r.codecs;

if (check) {
	print(out, '\n');
	exit(0);
}

let ids = asterisk_ids();

fs.mkdir('/var/etc', 0755);
fs.mkdir(voice.ETC_DIR_ROOT, 0750);
fs.mkdir(ETCDIR, 0750);
fs.chmod(ETCDIR, 0750);
if (ids) {
	fs.chown(voice.ETC_DIR_ROOT, 0, ids[1]);
	fs.chown(ETCDIR, 0, ids[1]);
}

for (let name, text in r.files) {
	let path = `${ETCDIR}/${name}`;
	let st = fs.lstat(path);

	/* same text, owner and mode: keep. A file written before the voice
	 * add-on made the asterisk user is root's (0600) and Asterisk, which
	 * runs as that user, could not read it: write it again */
	if (st?.type == 'file' && (st.mode & 0777) == 0600 && (!ids || (st.uid == ids[0] && st.gid == ids[1])) &&
	    fs.readfile(path) == text)
		continue;

	fs.unlink(path);
	if (!write_secret(path, text, ids)) {
		push(out.warnings, `cannot write ${name}`);
		continue;
	}
	push(out.changed, name);
}

/* every stock file we do not generate: symlink */
let stock = fs.lsdir(STOCK) ?? [];

stock = filter(stock, (n) => match(n, /\.conf$/));

for (let n in stock) {
	if (n in GENERATED || !(r.files[n] == null)) continue;

	let path = `${ETCDIR}/${n}`;

	if (fs.readlink(path) == `${STOCK}/${n}`) continue;
	fs.unlink(path);
	fs.symlink(`${STOCK}/${n}`, path);
}

/* drop stale entries */
for (let n in fs.lsdir(ETCDIR) ?? []) {
	if (r.files[n] != null) continue;
	if (n in stock && !(n in GENERATED)) continue;
	fs.unlink(`${ETCDIR}/${n}`);
	push(out.changed, `-${n}`);
}

print(out, '\n');
