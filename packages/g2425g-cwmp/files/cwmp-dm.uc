#!/usr/bin/ucode -S
// SPDX-License-Identifier: GPL-2.0-only
//
// /usr/sbin/easycwmp: the data model side of easycwmpd for the G-2425G.
// easycwmpd starts it once per CWMP session as "easycwmp --json-input"
// and talks JSON lines over stdin/stdout; "easycwmp>" ends each reply.
//
// The data model and the RPC policy live in g2425g.cwmp (pure, host
// tested); this file binds them to UCI, the ri partition, ubus and
// Asterisk, applies changes, and keeps the status files the web UI reads
// (paths: g2425g.voice cwmp_paths(); $STATE is its state dir, tmpfs):
//   $STATE/provisioning.json   last accepted change
//   $STATE/rejected(.json)     refused RPC counter and last
// Provision mode (main.mode=provision) also keeps the record of what the
// ISP pushed and what became of it:
//   $STATE/pushed.log          one JSON line per pushed item (values only
//                              of non-secret parameters)
//   $STATE/shadow.json         recorded values, read back to the ACS
//                              (secrets empty)
//   summary (in /etc)          small persistent summary: counts and
//                              names, no values
// Values never go to syslog; parameter names and RPC names do.
'use strict';

import * as fs from 'fs';
import { cursor } from 'uci';
import * as ubusmod from 'ubus';
import * as voice from 'g2425g.voice';
import * as cwmp from 'g2425g.cwmp';

const VCONF = 'g2425g-voice';
const CCONF = 'g2425g-cwmp';
/* host tests (tests/test-dm.sh) run this file under a scratch root:
 * every path below moves into it and commands are logged, not run */
const ROOT = getenv('G2425G_CWMP_TEST_ROOT') ?? '';
/* the files other processes read too (init, render, cortex.voice) */
const PATHS = voice.cwmp_paths(ROOT);
const STATE = PATHS.state;
const DELTA = `${STATE}/uci-delta`;
const DLDIR = `${ROOT}/tmp/g2425g-cwmp-dl`;
const ETCDIR = PATHS.etc;
const ATTR_FILE = `${ETCDIR}/attributes.json`;
const VALUES_FILE = `${STATE}/notify-values.json`;
const PUSHED_LOG = PATHS.pushed_log;
const SHADOW_FILE = `${STATE}/shadow.json`;
const SUMMARY_FILE = PATHS.summary;
const UNDO_FILE = `${STATE}/isp-undo.json`;
/* the pre-configuration file kept from the OLT's (RAM) copy, so the next
 * boot still has it (the OLT pushes it only once) */
const PRECONFIG_DIR = cwmp.preconfig_dir(ROOT);
const PRECONFIG_KEPT = `${PRECONFIG_DIR}/from-olt`;
const PROMPT = 'easycwmp>';
/* runs a requested IPPing/TraceRoute (cwmp.diag_params) in the background */
const DIAG_BIN = '/usr/libexec/g2425g-cwmp/diag';
const EASYCWMP_BACKUP = `${ROOT}/etc/easycwmp/.backup.xml`;
/* provision: when a firmware Download was last answered as installed */
const FW_FAKED = `${STATE}/firmware-faked`;
/* a repeat inside this window gets the definitive refusal (9001): the
 * version did not change, so a version-driven upgrade policy would
 * otherwise push again after every emulated boot, without end */
const FW_FAKE_HOURS = voice.CWMP_PUSH_WINDOW_H;
const FW_FAKE_WINDOW = FW_FAKE_HOURS * 3600;
/* capture_firmware's directory when main.capture_dir is empty (RAM) */
const CAPTURE_DIR = '/tmp/g2425g-cwmp-captured';

fs.mkdir(STATE, 0700);
fs.mkdir(DELTA, 0700);

let uci = cursor(null, DELTA);

uci.load(VCONF);
uci.load(CCONF);

function out(obj) {
	fs.stdout.write(sprintf('%J\n', obj));
}

function prompt() {
	fs.stdout.write(`${PROMPT}\n`);
	fs.stdout.flush();
}

function logmsg(msg) {
	if (ROOT != '') {
		let f = fs.open(`${ROOT}/syslog.log`, 'a');

		f?.write(`${msg}\n`);
		f?.close();
		return;
	}
	system([ 'logger', '-t', 'g2425g-cwmp', msg ]);
}

/* a service command (reloads, restarts): logged instead of run in tests */
function service(cmd) {
	if (ROOT != '') {
		let f = fs.open(`${ROOT}/commands.log`, 'a');

		f?.write(`${cmd}\n`);
		f?.close();
		return 0;
	}
	return system(cmd);
}

function now() {
	return time();
}

function write_json(path, obj) {
	fs.writefile(`${path}.tmp`, sprintf('%J\n', obj));
	fs.rename(`${path}.tmp`, path);
}

/* ------------------------------------------------------------- the store */

function sect(conf, name) {
	let s = uci.get_all(conf, name);

	if (!s) return null;

	let o = {};

	for (let k, v in s)
		if (substr(k, 0, 1) != '.') o[k] = v;

	return o;
}

let dirty = { voice: false, cwmp: false, mgmt: false, isp: false, wifi: false, ntp: false };

let loaded = {};

function need(conf) {
	if (!loaded[conf]) {
		uci.load(conf);
		loaded[conf] = true;
	}
}

const ISP_TYPE = { conn: 'isp_conn', cdev: 'isp_cdev', iptv: 'isp_iptv' };

/* diagnostics requests (cwmp.diag_params): staged here, written to
 * $STATE/diag-<kind>.json by commit_all */
let diag_stage = {};

function diag_file(kind) {
	return `${STATE}/diag-${kind}.json`;
}

const store = {
	diag: function(kind) {
		if (diag_stage[kind]) return diag_stage[kind];
		try { return json(fs.readfile(diag_file(kind)) ?? 'null'); } catch (e) { return null; }
	},
	set_diag: function(kind, obj) {
		diag_stage[kind] = obj;
	},
	accounts: function() {
		let o = {};

		uci.foreach(VCONF, 'account', (s) => { o[s['.name']] = sect(VCONF, s['.name']); });
		return o;
	},
	account: (name) => (uci.get(VCONF, name) == 'account') ? sect(VCONF, name) : null,
	set_account: function(name, field, value) {
		if (value == '' || value == null)
			uci.delete(VCONF, name, field);
		else
			uci.set(VCONF, name, field, value);
		dirty.voice = true;
	},
	add_account: function(name, values) {
		uci.set(VCONF, name, 'account');
		for (let k, v in values)
			uci.set(VCONF, name, k, v);
		dirty.voice = true;
	},
	del_account: function(name) {
		uci.delete(VCONF, name);
		dirty.voice = true;
	},
	voice_main: () => sect(VCONF, 'main') ?? {},
	country: () => uci.get(...split(voice.COUNTRY_UCI, '.')),
	set_voice_main: function(field, value) {
		if (uci.get(VCONF, 'main') == null)
			uci.set(VCONF, 'main', 'voice');
		uci.set(VCONF, 'main', field, value);
		dirty.voice = true;
	},
	cwmp: (sec, opt) => uci.get(CCONF, sec, opt),
	set_cwmp: function(sec, opt, value) {
		if (uci.get(CCONF, sec) == null)
			uci.set(CCONF, sec, sec == 'main' ? 'cwmp' : sec);
		uci.set(CCONF, sec, opt, value);
		dirty.cwmp = true;
		if (sec in [ 'acs', 'connreq' ] && opt != 'parameter_key' && opt != 'provisioning_code')
			dirty.mgmt = true;
	},

	/* provision mode: the ISP's WAN/IPTV settings (isp_conn, isp_cdev,
	 * isp_iptv sections of g2425g-cwmp), turned into network config at
	 * the end of the session */
	isp_all: function(stype) {
		let o = {};

		uci.foreach(CCONF, stype, (s) => { o[s['.name']] = sect(CCONF, s['.name']); });
		return o;
	},
	isp_set: function(p, v) {
		if (uci.get(CCONF, p.key) == null)
			uci.set(CCONF, p.key, ISP_TYPE[p.scope]);
		if (p.kind) uci.set(CCONF, p.key, 'kind', p.kind);
		if (p.cdev) uci.set(CCONF, p.key, 'cdev', p.cdev);
		if (p.path) uci.set(CCONF, p.key, 'path', p.path);
		if (v == '') uci.delete(CCONF, p.key, p.field);
		else uci.set(CCONF, p.key, p.field, v);
		dirty.cwmp = true;
		dirty.isp = true;
	},
	isp_del: function(key) {
		if (uci.get(CCONF, key) == null) return;
		uci.delete(CCONF, key);
		dirty.cwmp = true;
		dirty.isp = true;
	},

	/* "Apply all ISP-pushed settings": Wi-Fi and NTP */
	wifi_ifaces: function() {
		let o = [];

		need('wireless');
		uci.foreach('wireless', 'wifi-iface', (s) => { push(o, s['.name']); });
		return o;
	},
	wifi_get: function(sec, opt) {
		need('wireless');
		return uci.get('wireless', sec, opt);
	},
	set_wifi: function(sec, opt, v) {
		need('wireless');
		if (v == null || v == '') uci.delete('wireless', sec, opt);
		else uci.set('wireless', sec, opt, v);
		dirty.wifi = true;
	},
	ntp_servers: function() {
		need('system');

		let l = uci.get('system', 'ntp', 'server');

		return type(l) == 'array' ? l : (l ? [ l ] : []);
	},
	set_ntp_server: function(i, v) {
		need('system');

		let l = this.ntp_servers();

		while (length(l) <= i) push(l, '');
		l[i] = v;
		l = filter(l, (x) => x != '');
		if (uci.get('system', 'ntp') == null) uci.set('system', 'ntp', 'timeserver');
		if (length(l)) uci.set('system', 'ntp', 'server', l);
		else uci.delete('system', 'ntp', 'server');
		dirty.ntp = true;
	}
};

/* ------------------------------------------------------- runtime facts */

/* the ri partition: per-unit identity written at the factory.
 * Layout: gpon/tools/ri_parse.py and notes/research/gpon.md §4 */
function read_ri() {
	let dev = null;

	for (let l in split(fs.readfile(`${ROOT}/proc/mtd`) ?? '', '\n')) {
		let m = match(l, /^(mtd[0-9]+): [0-9a-f]+ [0-9a-f]+ "ri"/);

		if (m) dev = m[1];
	}

	if (!dev) return null;

	let f = fs.open(`${ROOT}/dev/${dev}`, 'r');
	let b = f ? f.read(0x100) : null;

	f?.close();

	if (!b || length(b) != 0x100) return null;

	let ascii = function(off, len) {
		let s = '';

		for (let i = off; i < off + len; i++) {
			let c = ord(b, i);

			if (c == 0 || c == 0xff) break;
			if (c >= 0x20 && c < 0x7f) s += chr(c);
		}

		return trim(s);
	};

	let hex = '';

	for (let i = 0x58; i < 0x5c; i++)
		hex += sprintf('%02X', ord(b, i));

	/* the base MAC (ri+0x3e): its first three bytes are the OUI the stock
	 * firmware reports (Nokia's), not the "ALCL" vendor id */
	let oui = '';

	for (let i = 0x3e; i < 0x41; i++)
		oui += sprintf('%02X', ord(b, i));

	return {
		oui: (oui == '000000' || oui == 'FFFFFF') ? '' : oui,
		vendor: ascii(0x02, 4),
		hardware: ascii(0x08, 12),
		model: ascii(0x30, 8) + ascii(0x4a, 4),
		serial: (hex == '00000000' || hex == 'FFFFFFFF') ? '' : ascii(0x02, 4) + hex
	};
}

function openwrt_release() {
	let o = {};

	for (let l in split(fs.readfile('/etc/openwrt_release') ?? '', '\n')) {
		let m = match(l, /^([A-Z_]+)='?([^']*)'?$/);

		if (m) o[m[1]] = m[2];
	}

	return o;
}

/* the stock firmware version of the active bank, as the ONU reports it to
 * the OLT (g2425g-omci image 0/1), or null */
function stock_version() {
	let c = cursor();
	let v = null;

	c.foreach('g2425g-omci', 'image', (s) => {
		if (+(s.instance ?? -1) <= 1 && s.active == '1' && match(s.version ?? '', /^[A-Za-z0-9._-]{1,32}$/))
			v = s.version;
	});

	return v;
}

function lan_mac() {
	return uc(replace(trim(fs.readfile(`/sys/class/net/${cwmp.LAN_BRIDGE}/address`) ?? fs.readfile('/sys/class/net/eth0/address') ?? ''), /:/g, ''));
}

let devinfo_cache = null;

function deviceinfo() {
	if (devinfo_cache) return devinfo_cache;

	let id = sect(CCONF, 'identity') ?? {};
	let src = id.source ?? voice.CWMP_IDENTITY_DEFAULT;
	let rel = openwrt_release();
	let ri = (src == 'ri') ? read_ri() : null;
	let pick = (manual, auto) => (manual ?? '') != '' ? manual : (auto ?? '');
	/* the board: the G-2425G, else what this router calls itself */
	let nokia = match(trim(fs.readfile(ROOT + '/tmp/sysinfo/board_name') ?? 'nokia,g-2425g'), /^nokia,/);
	let model = nokia ? 'G-2425G' : (trim(fs.readfile(ROOT + '/tmp/sysinfo/model') ?? '') || 'OpenWrt router');
	let d = {
		description: `${nokia ? 'Nokia ' : ''}${model} running OpenWrt`,
		software_version: rel.DISTRIB_REVISION ?? 'unknown'
	};

	/* "Factory record": what the stock firmware reports, so the ISP's ACS
	 * knows the unit (Tata Play's keys its subscriber on these): OUI from
	 * the base MAC, ProductClass HGU_EPON, the stock bank's version */
	if (src == 'ri' && ri) {
		/* a cloned ONU identity (Settings > Internet > Fibre) is what
		 * the OLT and the ACS know, so the ACS gets it */
		let ovr = cwmp.onu_override(cursor().get_all('g2425g-gpon', 'identity'));

		d.manufacturer = pick(id.manufacturer, ri.vendor);
		d.oui = pick(id.oui, ovr.oui != '' ? ovr.oui : ri.oui != '' ? ri.oui : ri.vendor);
		d.product_class = pick(id.product_class, 'HGU_EPON');
		d.software_version = pick(id.software_version, stock_version() ?? d.software_version);
		d.model_name = pick(id.model_name, ri.model);
		d.serial_number = pick(id.serial_number, ovr.serial != '' ? ovr.serial : ri.serial);
		d.hardware_version = pick(ovr.hw_version, ri.hardware);
	}
	else {
		d.manufacturer = pick(id.manufacturer, 'OpenWrt');
		d.oui = pick(id.oui, substr(lan_mac(), 0, 6));
		d.product_class = pick(id.product_class, model);
		d.model_name = pick(id.model_name, model);
		d.serial_number = pick(id.serial_number, lan_mac());
		d.hardware_version = pick(id.hardware_version, model);
		d.software_version = pick(id.software_version, d.software_version);
	}

	return (devinfo_cache = d);
}

function uptime() {
	return int(+split(fs.readfile('/proc/uptime') ?? '0', ' ')[0]);
}

function acs_url() {
	let a = sect(CCONF, 'acs') ?? {};

	if (a.discovery == 'dhcp') {
		let d = trim(fs.readfile(PATHS.dhcp_acs_url) ?? '');

		if (d != '') return d;
	}

	return a.url ?? '';
}

/* network.wan for the WAN connection of the data model (cwmp.wan_params);
 * read once per run of this script (one CWMP session) */
let wan_cache = null;

function wan_info() {
	if (wan_cache) return wan_cache.v;

	need('network');

	let w = sect('network', 'wan');
	let v = null;

	if (w) {
		let conn = ubusmod.connect();
		let st = conn?.call('network.interface.wan', 'status');
		let dev = conn?.call('network.device', 'status', { name: w.device ?? '' });
		let vm = match(w.device ?? '', /\.([0-9]+)$/);

		conn?.disconnect();

		/* passthrough dials PPPoE too: the ACS sees a PPPoE connection */
		let proto = voice.wan_passthrough(w) ? 'pppoe' : (w.proto ?? '');

		v = {
			proto,
			username: (proto == 'pppoe') ? (w.username ?? '') : '',
			up: st?.up == true,
			ipaddr: st?.['ipv4-address']?.[0]?.address ?? '',
			dns: st?.['dns-server'] ?? [],
			uptime: st?.uptime ?? 0,
			vlan: vm ? +vm[1] : null,
			mac: dev?.macaddr ?? ''
		};
	}
	wan_cache = { v };
	return v;
}

function cr_url() {
	let iface = voice.cwmp_settings(sect(CCONF, 'main'), null).interface;
	let port = cwmp.cr_port(uci.get(CCONF, 'connreq', 'port'));
	let ip = null;
	let conn = ubusmod.connect();
	let st = conn?.call(`network.interface.${iface}`, 'status');

	ip = st?.['ipv4-address']?.[0]?.address;
	conn?.disconnect();

	return ip ? `http://${ip}:${port}/` : '';
}

let reg_cache = null;

function registration(name) {
	if (reg_cache == null) {
		reg_cache = {};

		/* once per session: a GetParameterValues over every line asks
		 * Asterisk once */
		for (let id, r in voice.registrations() ?? {})
			reg_cache[id] = r.state;
	}

	return reg_cache[name];
}

function context() {
	let m = sect(CCONF, 'main') ?? {};

	return {
		mode: cwmp.mode_of(m.mode),
		datamodel: voice.cwmp_settings(m, null).datamodel,
		allow_firmware_download: m.allow_firmware_download == '1',
		allow_config_transfer: m.allow_config_transfer == '1',
		voice_only_mgmt: m.voice_only_mgmt == '1',
		apply_all: m.apply_all == '1',
		keep_wan: m.keep_wan == '1',
		/* a preset's ACS (set_acs_preset): unknown names read as empty */
		unknown_empty: cwmp.mode_of(m.mode) == 'provision' && m.unknown_empty == '1',
		capture_firmware: m.capture_firmware == '1',
		capture_dir: (m.capture_dir ?? '') != '' ? m.capture_dir : CAPTURE_DIR
	};
}

/* the guard's Download/Upload policy, checked again at transfer time
 * (the mode may have changed since): anything that is not firmware is
 * restored with sysupgrade -r, so it needs allow_config_transfer */
function download_allowed(c2, file_type) {
	if (c2.mode != 'full')
		return false;

	return (file_type == cwmp.FIRMWARE) ? c2.allow_firmware_download : c2.allow_config_transfer;
}

/* ------------------------------------------- provision: the record */

let shadow_cache = null;

function shadow_load() {
	if (shadow_cache == null) {
		try { shadow_cache = json(fs.readfile(SHADOW_FILE) ?? '{}'); } catch (e) { shadow_cache = {}; }
		if (type(shadow_cache) != 'object') shadow_cache = {};
		shadow_cache.values ??= {};
		shadow_cache.tables ??= {};
	}

	return shadow_cache;
}

function shadow_save() {
	if (shadow_cache != null)
		write_json(SHADOW_FILE, shadow_cache);
}

function shadow_purge(path) {
	let sh = shadow_load();

	for (let n in keys(sh.values))
		if (substr(n, 0, length(path)) == path)
			delete sh.values[n];
}

/* a pushed value as it may appear in the tmpfs log: never a secret,
 * at most 64 characters */
function shown(r, value) {
	if (r.secret || value == null) return null;

	let v = '' + value;

	return length(v) > 64 ? substr(v, 0, 61) + '...' : v;
}

/* entries: [ { rpc, name, cat, action, reason, value, note } ] */
function record_pushed(rpc, entries) {
	if (!length(entries)) return;

	let t = now();
	let lines = '';

	for (let e in entries) {
		let o = { t, rpc };

		for (let k in [ 'name', 'cat', 'action', 'reason', 'note', 'file_type', 'size', 'host' ])
			if (e[k] != null) o[k] = e[k];
		if (e.value != null) o.value = e.value;
		lines += sprintf('%J\n', o);
	}

	let f = fs.open(PUSHED_LOG, 'a', 0600);

	f?.write(lines);
	f?.close();

	/* keep the last 500 lines */
	let all = split(trim(fs.readfile(PUSHED_LOG) ?? ''), '\n');

	if (length(all) > 600) {
		fs.writefile(`${PUSHED_LOG}.tmp`, join('\n', slice(all, -500)) + '\n');
		fs.rename(`${PUSHED_LOG}.tmp`, PUSHED_LOG);
	}

	/* the persistent summary: counts per category and action, the last
	 * 30 names and the last 5 firmware pushes, no values */
	let sm = {};

	try { sm = json(fs.readfile(SUMMARY_FILE) ?? '{}'); } catch (e) {}
	if (type(sm) != 'object') sm = {};

	sm.updated = t;
	sm.counts ??= {};
	sm.last ??= [];
	sm.firmware ??= [];
	sm.sessions = +(sm.sessions ?? 0) + 1;

	for (let e in entries) {
		let cat = e.cat ?? 'other';

		sm.counts[cat] ??= {};
		sm.counts[cat][e.action] = +(sm.counts[cat][e.action] ?? 0) + 1;

		let x = { t, rpc, cat, action: e.action };

		if (e.name != null) x.name = e.name;
		if (e.note != null) x.note = e.note;
		push(sm.last, x);

		if (e.file_type != null && rpc == 'Download')
			push(sm.firmware, { t, file_type: e.file_type, size: e.size, host: e.host, action: e.action });
	}

	sm.last = slice(sm.last, -30);
	sm.firmware = slice(sm.firmware, -5);

	fs.mkdir(ETCDIR, 0700);
	write_json(SUMMARY_FILE, sm);
	fs.chmod(SUMMARY_FILE, 0600);
}

/* the host of a transfer URL for the record ('' for none) */
function url_host(u) {
	return voice.url_host(u) ?? '';
}

/* the fibre's health for the ACS (cwmp.optical_params): cortex.gpon
 * status, once per run; null without the GPON stack */
let optical_cache = null, optical_read = false;

function optical() {
	if (!optical_read) {
		let conn = ubusmod.connect();

		optical_read = true;
		optical_cache = conn?.call('cortex.gpon', 'status') ?? null;
		conn?.disconnect();
	}
	return optical_cache;
}

let ctx = context();
let sys = {
	store, deviceinfo, uptime, acs_url, cr_url, registration, asterisk_running: voice.asterisk_running, optical, wan: wan_info,
	diag_requested: {},
	mode: ctx.mode, datamodel: ctx.datamodel, voice_only_mgmt: ctx.voice_only_mgmt,
	apply_all: ctx.apply_all, keep_wan: ctx.keep_wan,
	shadow: () => shadow_load().values
};

function M() {
	return cwmp.model(sys);
}

/* ------------------------------------------------------- session state */

let set_names = [];
let set_faults = [];
/* voice-only: out-of-scope SPV parameters accepted but not applied */
let set_ignored = [];
/* provision mode: the verdict on each parameter of this RPC */
let prov = [];
let notif_set = [];
let obj_events = [];

function record_provisioning(event, names) {
	let m = M();

	write_json(PATHS.provisioning, {
		time: now(),
		event,
		parameters: slice(names, 0, 20),
		count: length(names),
		accounts: cwmp.accounts_touched(m, names, sys)
	});
}

function record_rejected(req, verdict) {
	let n = +(trim(fs.readfile(PATHS.rejected) ?? '0')) || 0;
	let names = slice(req.parameters ?? [], 0, 5);

	fs.writefile(PATHS.rejected, `${n + 1}\n`);
	write_json(PATHS.rejected_json, {
		time: now(), method: req.method, fault: verdict.fault, reason: verdict.reason,
		parameters: names, count: length(req.parameters ?? [])
	});
	logmsg(`rejected ${req.method} from the ACS (fault ${verdict.fault}: ${verdict.reason})` +
		(length(names) ? `: ${join(' ', names)}${length(req.parameters) > 5 ? ' ...' : ''}` : ''));
}

function revert_all() {
	uci.revert(VCONF);
	uci.revert(CCONF);
	uci.load(VCONF);
	uci.load(CCONF);
	for (let conf in [ 'wireless', 'system' ])
		if (loaded[conf]) {
			uci.revert(conf);
			uci.load(conf);
		}
	dirty = { voice: false, cwmp: false, mgmt: false, isp: false, wifi: false, ntp: false };
	diag_stage = {};
	sys.diag_requested = {};
}

let pending_services = { voice: false, cwmp_render: false, isp: false, wifi: false, ntp: false };

function commit_all(param_key) {
	if (param_key != null)
		store.set_cwmp('acs', 'parameter_key', param_key);

	let mgmt = dirty.mgmt;

	if (dirty.voice) {
		uci.commit(VCONF);
		fs.chmod(`${ROOT}/etc/config/${VCONF}`, 0600);
		pending_services.voice = true;
	}

	if (dirty.cwmp) {
		uci.commit(CCONF);
		fs.chmod(`${ROOT}/etc/config/${CCONF}`, 0600);
	}

	if (dirty.isp)
		pending_services.isp = true;

	if (dirty.wifi) {
		uci.commit('wireless');
		pending_services.wifi = true;
	}

	if (dirty.ntp) {
		uci.commit('system');
		pending_services.ntp = true;
	}

	if (length(diag_stage)) {
		fs.mkdir(STATE, 0700);
		for (let k, d in diag_stage)
			write_json(diag_file(k), d);
		diag_stage = {};
	}

	if (mgmt) {
		/* re-render the client config now; the client reloads it at
		 * the end of the session (config_load) */
		service('/etc/init.d/g2425g-cwmp render >/dev/null 2>&1');
	}

	dirty = { voice: false, cwmp: false, mgmt: false, isp: false, wifi: false, ntp: false };

	return mgmt;
}

/* ----------------------------------------------------- value changes */

function read_attrs() {
	let t = fs.readfile(ATTR_FILE);

	try { return t ? json(t) : {}; } catch (e) { return {}; }
}

function notify_snapshot(m, attrs) {
	let o = {};

	for (let n, a in attrs)
		if (m.params[n] && !m.params[n].secret)
			o[n] = m.params[n].get();

	return o;
}

/* --------------------------------------------------------- transfers */

function curl_args(url, user, pass) {
	let a = [ 'curl', '-fsS', '--max-time', '600', '--connect-timeout', '30', '--proto', '=http,https' ];
	let ca = uci.get(CCONF, 'acs', 'ca_bundle');

	if (!voice.cwmp_settings(null, sect(CCONF, 'acs')).verify_tls) push(a, '-k');
	else if (ca && fs.access(ca)) push(a, '--cacert', ca);

	if ((user ?? '') != '' || (pass ?? '') != '') {
		/* credentials via a 0600 config file, never on the command line */
		let cfg = `${STATE}/curl.cfg`;
		let f = fs.open(cfg, 'w', 0600);

		f.write(sprintf('user = %J\n', `${user ?? ''}:${pass ?? ''}`));
		f.close();
		push(a, '--anyauth', '-K', cfg);
	}

	push(a, url);
	return a;
}

function run(argv) {
	let rc = system(argv);

	fs.unlink(`${STATE}/curl.cfg`);
	return rc;
}

/* ------------------------------- provision: ISP settings -> OpenWrt */

/* firmware-capture mode (main.capture_firmware=1): download the image the
 * ACS offers into capture_dir and write a manifest beside it, then leave it
 * there without ever flashing it. This deliberately records the transfer URL
 * and credentials, which are otherwise never logged -- its whole purpose is
 * to recover an ISP's own firmware for a device its owner controls. The image
 * is ~28 MB; capture_dir defaults to /tmp (RAM), so copy it off the box before
 * a reboot. Off by default. */
function capture_firmware_image(c2, cmd) {
	let dir = c2.capture_dir;

	system(`mkdir -p ${dir} && chmod 700 ${dir}`);

	let base = `${dir}/fw-${now()}`;
	let bin = `${base}.bin`;
	let rc = run([ ...slice(curl_args(cmd.url, cmd.user_name, cmd.password), 0, -1), '-o', bin, cmd.url ]);

	let sha = '';
	if (rc == 0) {
		let p = fs.popen(`sha256sum ${bin} 2>/dev/null`);
		sha = trim(split(p?.read('all') ?? '', ' ')?.[0] ?? '');
		p?.close();
	}

	write_json(`${base}.json`, {
		time: now(),
		fetched: rc == 0,
		file: rc == 0 ? bin : null,
		url: cmd.url,
		file_type: cmd.file_type,
		target_file_name: cmd.target_file_name,
		user_name: cmd.user_name,
		password: cmd.password,
		file_size: cmd.file_size,
		sha256: sha
	});

	logmsg(rc == 0
		? `firmware-capture: saved ${bin} (sha256 ${sha}) from ${cmd.url}`
		: `firmware-capture: download failed from ${cmd.url}`);
}

/* the network "device" sections (network must be loaded) */
function uci_devices() {
	let l = [];

	uci.foreach('network', 'device', (d) => { push(l, d); });
	return l;
}

function same_val(a, b) {
	return sprintf('%J', a) == sprintf('%J', b);
}

function wan_is_up() {
	let conn = ubusmod.connect();
	let st = conn?.call('network.interface.wan', 'status');

	conn?.disconnect();
	return st?.up == true;
}

/* apply plan_isp()'s result; only what differs is written. Returns the
 * notes, the configs changed and the undo list (for the WAN watch). */
function apply_isp() {
	need('network');
	need('firewall');

	let w = sect('network', 'wan');
	/* bridge mode and passthrough (g2425g.voice wan_bridge,
	 * wan_passthrough): plan_isp leaves network.wan alone */
	let ip = cwmp.isp_port(w, uci_devices());
	let used = {};

	uci.foreach('network', 'interface', (s) => {
		if (type(s.device) == 'string' && s['.name'] != 'wan') used[s.device] = s['.name'];
	});

	let plan = cwmp.plan_isp({
		conns: store.isp_all('isp_conn'),
		cdevs: store.isp_all('isp_cdev'),
		iptv: sect(CCONF, 'isp_iptv') ?? {}
	}, { port: ip.port, wan: w, used, bridge: ip.bridge });
	let undo = [];
	let changed = { network: false, firewall: false };
	let wan_changed = false;

	let put = function(conf, sid, opts) {
		if (uci.get(conf, sid) == null) {
			uci.set(conf, sid, opts['.type']);
			push(undo, [ 'delsec', conf, sid ]);
			changed[conf] = true;
		}

		for (let k, v in opts) {
			if (substr(k, 0, 1) == '.') continue;

			let cur = uci.get(conf, sid, k);

			if (v == null) {
				if (cur == null) continue;
				uci.delete(conf, sid, k);
			}
			else if (same_val(cur, v) || (type(cur) == 'string' && type(v) == 'array' && length(v) == 1 && cur == v[0]))
				continue;
			else
				uci.set(conf, sid, k, v);

			/* the value written too: the watch leaves a section the
			 * owner changed afterwards alone */
			push(undo, [ 'set', conf, sid, k, cur, v ]);
			changed[conf] = true;
			if (conf == 'network' && sid == 'wan') wan_changed = true;
		}
	};

	for (let sid, o in plan.network)
		put('network', sid, o);

	for (let sid, o in plan.fw_rules)
		put('firewall', sid, o);

	for (let iface in plan.zone_join) {
		uci.foreach('firewall', 'zone', function(z) {
			if (!cwmp.wan_zone(z)) return;

			let l = type(z.network) == 'array' ? z.network : (z.network ? split(z.network, ' ') : []);

			if (iface in l) return;
			push(undo, [ 'set', 'firewall', z['.name'], 'network', z.network ]);
			uci.set('firewall', z['.name'], 'network', [ ...l, iface ]);
			changed.firewall = true;
		});
	}

	if (plan.snooping != null) {
		let done = false;
		let br = cwmp.lan_bridge(uci.get('network', 'lan', 'device'));

		uci.foreach('network', 'device', function(d) {
			if (d.name != br || done) return;
			done = true;
			if (d.igmp_snooping == plan.snooping) return;
			push(undo, [ 'set', 'network', d['.name'], 'igmp_snooping', d.igmp_snooping ]);
			uci.set('network', d['.name'], 'igmp_snooping', plan.snooping);
			changed.network = true;
		});
		if (!done) push(plan.notes, `IGMP snooping: no ${br} device section, not applied`);
	}

	let igmp = false;

	if (plan.igmpproxy) {
		if (!fs.access(`${ROOT}/etc/config/igmpproxy`))
			push(plan.notes, 'igmpproxy is not installed: IPTV multicast is not forwarded to the LAN');
		else {
			need('igmpproxy');

			let upsec = null, down = false;

			uci.foreach('igmpproxy', 'phyint', function(s) {
				if (s.direction == 'upstream' && !upsec) upsec = s['.name'];
				if (s.direction == 'downstream' && s.network == 'lan') down = true;
			});

			if (!upsec) {
				upsec = 'isp_upstream';
				uci.set('igmpproxy', upsec, 'phyint');
				uci.set('igmpproxy', upsec, 'direction', 'upstream');
				uci.set('igmpproxy', upsec, 'altnet', [ '0.0.0.0/0' ]);
				igmp = true;
			}
			for (let kv in [ [ 'network', plan.igmpproxy.upstream ], [ 'zone', cwmp.WAN_ZONE ] ])
				if (uci.get('igmpproxy', upsec, kv[0]) != kv[1]) {
					uci.set('igmpproxy', upsec, kv[0], kv[1]);
					igmp = true;
				}
			if (!down) {
				uci.set('igmpproxy', 'isp_downstream', 'phyint');
				uci.set('igmpproxy', 'isp_downstream', 'network', 'lan');
				uci.set('igmpproxy', 'isp_downstream', 'zone', 'lan');
				uci.set('igmpproxy', 'isp_downstream', 'direction', 'downstream');
				igmp = true;
			}
			if (igmp) uci.commit('igmpproxy');
		}
	}

	if (changed.network) uci.commit('network');
	if (changed.firewall) uci.commit('firewall');

	return { notes: plan.notes, changed, igmp, undo, wan_changed };
}

/* end of a session (or of a configuration-file Download): reload what
 * the ACS changed. The network reload runs in the background; when the
 * WAN was up and its settings changed, a watch rolls them back if the
 * WAN is not up again within 3 minutes. */
function apply_services(rpc) {
	if (pending_services.voice && (ROOT != '' || fs.access('/etc/init.d/g2425g-voice')))
		service('/etc/init.d/g2425g-voice reload >/dev/null 2>&1');
	pending_services.voice = false;

	if (pending_services.isp) {
		pending_services.isp = false;

		let up = wan_is_up();
		let r = apply_isp();
		let entries = map(r.notes, (n) => ({ cat: 'wan', action: 'note', note: n }));
		let cmds = [];

		if (r.changed.network) push(cmds, '/etc/init.d/network reload');
		if (r.changed.firewall) push(cmds, '/etc/init.d/firewall reload');
		if (r.igmp) push(cmds, '/etc/init.d/igmpproxy enable', '/etc/init.d/igmpproxy restart');

		if (r.changed.network || r.changed.firewall)
			push(entries, { cat: 'wan', action: 'applied', note: `network settings from the ISP written (${join(', ', filter([ 'network', 'firewall' ], (c) => r.changed[c]))})` });

		if (r.wan_changed && up) {
			write_json(UNDO_FILE, r.undo);
			push(cmds, '/usr/sbin/easycwmp --wan-watch');
		}

		record_pushed(rpc ?? 'Session', entries);
		for (let n in r.notes) logmsg(`ISP settings: ${n}`);

		if (length(cmds))
			service(`( ${join('; ', cmds)} ) >/dev/null 2>&1 &`);
	}

	if (pending_services.wifi) {
		pending_services.wifi = false;
		service('(sleep 2; wifi reload) >/dev/null 2>&1 &');
	}

	if (pending_services.ntp) {
		pending_services.ntp = false;
		service('/etc/init.d/sysntpd restart >/dev/null 2>&1 &');
	}
}

/* --wan-watch: put the previous WAN settings back if the WAN does not
 * come up within 3 minutes of an ACS-made change. A section in which an
 * option no longer holds what the ISP's change wrote was changed since
 * (the owner in Settings > Internet, issue #75): it stays as it is. */
function wan_watch() {
	for (let i = 0; i < (ROOT != '' ? 1 : 36); i++) {
		sleep(ROOT != '' ? 10 : 5000);
		if (wan_is_up()) {
			fs.unlink(UNDO_FILE);
			return 0;
		}
	}

	let undo = null;

	try { undo = json(fs.readfile(UNDO_FILE) ?? 'null'); } catch (e) {}
	if (type(undo) != 'array') return 1;

	let confs = {}, since = {};

	for (let u in undo)
		if (u[0] == 'set' && length(u) > 5) {
			need(u[1]);
			if (!same_val(uci.get(u[1], u[2], u[3]), u[5]))
				since[`${u[1]}.${u[2]}`] = true;
		}

	for (let i = length(undo) - 1; i >= 0; i--) {
		let u = undo[i];

		if (since[`${u[1]}.${u[2]}`]) continue;
		need(u[1]);
		confs[u[1]] = true;
		if (u[0] == 'delsec')
			uci.delete(u[1], u[2]);
		else if (u[4] == null)
			uci.delete(u[1], u[2], u[3]);
		else
			uci.set(u[1], u[2], u[3], u[4]);
	}

	for (let c in keys(confs))
		uci.commit(c);

	fs.unlink(UNDO_FILE);
	if (length(since))
		logmsg(`WAN watch: ${join(', ', sort(keys(since)))} changed since the ISP change: left as it is`);
	record_pushed('WAN watch', [ { cat: 'wan', action: 'rolled back', note: 'the WAN did not come up within 3 minutes of the ISP change: previous WAN settings restored' } ]);
	logmsg('WAN not up 3 minutes after the ACS change: previous WAN settings restored');
	service('/etc/init.d/network reload >/dev/null 2>&1; /etc/init.d/firewall reload >/dev/null 2>&1');
	return 0;
}

/* a configuration file the ACS sent (provision mode): only its wanted
 * parameters are applied, like a SetParameterValues */
function apply_config_file(file) {
	let text = fs.readfile(file, 1048576);
	let pairs = cwmp.parse_config(text);
	let m = M();
	let entries = [];
	let sh = shadow_load();

	fs.unlink(file);

	for (let x in pairs) {
		let r = cwmp.provision_set(m, x[0], x[1], sys);

		r.value = shown(r, x[1]);
		push(entries, r);
		sh.values[x[0]] = r.secret ? '' : x[1];
	}

	if (!length(pairs))
		push(entries, { cat: 'other', action: 'recorded', note: 'vendor configuration file in a format this router does not read: nothing applied' });

	commit_all(null);
	shadow_save();
	record_pushed('Download', entries);
	logmsg(`configuration file from the ACS: ${length(pairs)} parameter(s), ${length(filter(entries, (e) => e.action == 'applied'))} applied`);
	apply_services('Download');
}

/* --preconfig FILE...: the ISP's pre-configuration file (Nokia OLTs
 * push it over OMCI; see cwmp.parse_preconfig). The first FILE that is
 * one is used. The WAN goes through the provision path (only what
 * differs is written; the WAN watch rolls a change back that does not
 * come up); empty ACS settings are filled; TR-069 provision mode is
 * switched on while the customer's own PPPoE login is missing
 * (cwmp.preconfig_plan). --no-reload: the caller (the init script)
 * reloads the client itself. Exit 0 also when nothing changed, 2 when no
 * FILE is a pre-configuration file. */
function preconfig(files, reload) {
	if ((uci.get(CCONF, 'main', 'preconfig') ?? '1') == '0')
		return 0;

	let pairs = null, file = null, text = null;

	for (let f in files) {
		text = cwmp.preconfig_text(fs.readfile(f, 1048576));
		pairs = cwmp.parse_preconfig(text);
		if (pairs) { file = f; break; }
	}
	if (!pairs) return 2;

	need('network');

	/* the file describes the fibre service: only for a router whose WAN
	 * is on the fibre port (as for omci-apply and g2425g-fibre) */
	let w = sect('network', 'wan') ?? {};

	/* bridge mode and passthrough (g2425g.voice wan_bridge,
	 * wan_passthrough) too: the file's WAN login and its wait for the
	 * customer's are for a router whose WAN the ISP may set up */
	let br = cwmp.isp_port(w, uci_devices()).bridge;

	if (br || cwmp.wan_port(w) != cwmp.PON) {
		logmsg(br ? `ISP pre-configuration: network.wan is in ${cwmp.wan_mode_text(br)}: not used`
			: `ISP pre-configuration: network.wan is not on the fibre port (${cwmp.PON}): not used`);
		return 0;
	}

	/* a file from the OLT (RAM): keep a copy (written only when it
	 * differs, i.e. once per version) */
	if (substr(file, 0, length(PRECONFIG_DIR) + 1) != `${PRECONFIG_DIR}/` && fs.readfile(PRECONFIG_KEPT) != text) {
		fs.mkdir(ETCDIR, 0700);
		fs.mkdir(PRECONFIG_DIR, 0700);
		if (fs.writefile(`${PRECONFIG_KEPT}.tmp`, text) != null) {
			fs.chmod(`${PRECONFIG_KEPT}.tmp`, 0600);
			fs.rename(`${PRECONFIG_KEPT}.tmp`, PRECONFIG_KEPT);
			logmsg('ISP pre-configuration: a copy kept for the next boots');
		}
	}

	let up = wan_is_up();
	let r = cwmp.preconfig_plan(pairs, {
		wan_username: (w.proto == 'pppoe') ? (w.username ?? '') : '',
		wan_up: up,
		mode: uci.get(CCONF, 'main', 'mode') ?? cwmp.MODE_DEFAULT,
		auto_provision: uci.get(CCONF, 'main', 'auto_provision') ?? '1',
		auto_mode: uci.get(CCONF, 'main', 'auto_mode') ?? '',
		acs: sect(CCONF, 'acs') ?? {},
		connreq: sect(CCONF, 'connreq') ?? {}
	});
	let m = M();
	let entries = [];
	let mode_was = uci.get(CCONF, 'main', 'mode') ?? cwmp.MODE_DEFAULT;

	for (let x in r.wan) {
		let p = cwmp.isp_parse(x[0]);
		let v = p ? cwmp.isp_value(p.field, x[1]) : null;

		if (v == null || (uci.get(CCONF, p.key, p.field) ?? '') == v)
			continue;

		let e = cwmp.provision_set(m, x[0], x[1], sys);

		e.value = shown(e, x[1]);
		push(entries, e);
	}

	for (let x in r.cwmp)
		if ((uci.get(CCONF, x[0], x[1]) ?? '') != x[2]) {
			store.set_cwmp(x[0], x[1], x[2]);
			push(entries, { name: `${x[0]}.${x[1]}`, cat: 'mgmt', action: 'applied', value: x[1] == 'password' ? null : x[2] });
		}

	if (r.auto_mode != null && (uci.get(CCONF, 'main', 'auto_mode') ?? '') != r.auto_mode)
		store.set_cwmp('main', 'auto_mode', r.auto_mode);
	if (r.mode != null && r.mode != mode_was)
		store.set_cwmp('main', 'mode', r.mode);

	let changed = dirty.cwmp || dirty.isp;

	commit_all(null);
	if (changed) {
		/* the notes too only when something changed: this runs at
		 * every start of the client */
		for (let n in r.notes) {
			push(entries, { cat: 'mgmt', action: 'note', note: n });
			logmsg(`ISP pre-configuration: ${n}`);
		}
		record_pushed('Pre-configuration', entries);
		logmsg(`ISP pre-configuration ${replace(file, /^.*\//, '')}: ${length(entries)} setting(s) taken`);
	}
	apply_services('Pre-configuration');

	if (reload && r.mode != null && r.mode != mode_was)
		service('/etc/init.d/g2425g-cwmp reload >/dev/null 2>&1 &');

	return 0;
}

/* -------------------------------------------------------- dispatcher */

/* start the diagnostics the ACS asked for in this SetParameterValues */
function launch_diags() {
	for (let k in keys(sys.diag_requested ?? {}))
		if (k in cwmp.DIAG_KINDS) {
			logmsg(`${k == 'ping' ? 'IPPing' : 'TraceRoute'} diagnostics requested by the ACS: running`);
			service(`start-stop-daemon -S -b -x ${DIAG_BIN} -- ${k}`);
		}
	sys.diag_requested = {};
}

/* provision: what follows a Reboot, FactoryReset or firmware Download on
 * a real CPE, without it: the client restarts and reports "1 BOOT" (and
 * the pending TransferComplete / "M Reboot"); bootstrap also drops the
 * client's state so it reports "0 BOOTSTRAP", as after a reset. The
 * router keeps running and keeps its settings. */
function emulate_boot(bootstrap) {
	/* easycwmpd keeps no state on exit, so its backup (the last ACS URL:
	 * none means BOOTSTRAP) can go before the restart */
	service(`(sleep 3; ${bootstrap ? `rm -f ${EASYCWMP_BACKUP}; ` : ''}` +
		`rm -f ${STATE}/booted; /etc/init.d/g2425g-cwmp reload) >/dev/null 2>&1 &`);
}

function handle(cmd) {
	let c = cmd.command;
	let cls = cmd.class;
	let m;

	switch (c) {
	case 'guard': {
		let v = cwmp.guard(cmd, ctx);

		if (v.allow) {
			out({ status: 'allow' });
			return;
		}

		for (let f in v.faults)
			out({ parameter: f[0], fault_code: f[1] });

		out({ status: 'deny', fault_code: v.fault });
		record_rejected(cmd, v);
		if (ctx.mode == 'provision')
			record_pushed(cmd.method, [ { cat: cmd.method == 'Upload' ? 'other' : 'device', action: 'refused', note: `fault ${v.fault}: ${v.reason}` } ]);
		return;
	}

	case 'get':
		m = M();

		if (cls == 'value' || cls == null) {
			let r = cwmp.get_values(m, cmd.parameter ?? '', { unknown_empty: ctx.unknown_empty });

			if (r.fault) out({ parameter: cmd.parameter, fault_code: r.fault });
			else for (let v in r.values) out({ parameter: v[0], value: v[1], type: v[2] });
		}
		else if (cls == 'name') {
			let r = cwmp.get_names(m, cmd.parameter ?? '', cmd.argument, sys);

			if (r.fault) out({ parameter: cmd.parameter, fault_code: r.fault });
			else for (let v in r.names) out({ parameter: v[0], writable: v[1] });
		}
		else if (cls == 'notification') {
			let attrs = read_attrs();
			let r = cwmp.get_values(m, cmd.parameter ?? '');

			if (r.fault) out({ parameter: cmd.parameter, fault_code: r.fault });
			else for (let v in r.values) out({ parameter: v[0], notification: attrs[v[0]] ?? '0' });
		}
		return;

	case 'set':
		m = M();

		if ((cls == 'value' || cls == null) && ctx.mode == 'provision') {
			/* never a fault: taken, recorded or ignored (cwmp.provision_set) */
			let r;

			try { r = cwmp.provision_set(m, cmd.parameter, cmd.argument ?? '', sys); }
			catch (e) {
				r = { name: cmd.parameter, cat: cwmp.classify(cmd.parameter, ctx.datamodel), secret: cwmp.is_secret(cmd.parameter), action: 'invalid', reason: 'internal error' };
				logmsg(`data model error on ${cmd.parameter}: ${e.message}`);
			}

			r.raw = r.secret ? '' : (cmd.argument ?? '');
			r.value = shown(r, cmd.argument ?? '');
			push(prov, r);
		}
		else if (cls == 'value' || cls == null) {
			/* voice-only: a parameter outside the voice service (and the
			 * soft ManagementServer params when voice_only_mgmt) is accepted
			 * but not applied -- never a fault back to the ACS */
			if (ctx.mode == 'voice-only' &&
			    !cwmp.voice_write_allowed(cmd.parameter, ctx.datamodel, ctx.voice_only_mgmt)) {
				push(set_ignored, cmd.parameter);
				return;
			}

			let f = cwmp.set_value(m, cmd.parameter, cmd.argument ?? '', sys);

			push(set_names, cmd.parameter);
			if (f) push(set_faults, [ cmd.parameter, f ]);
		}
		else if (cls == 'notification') {
			let d = m.params[cmd.parameter];
			let n = cmd.argument ?? '0';

			/* provision: an attribute on a parameter we do not model is
			 * accepted and recorded only */
			if ((!d || d.shadow) && ctx.mode == 'provision')
				push(prov, { name: cmd.parameter, cat: cwmp.classify(cmd.parameter, ctx.datamodel), action: 'recorded', note: `notification ${n}` });
			else if (!d) push(set_faults, [ cmd.parameter, '9005' ]);
			else if (!(n in [ '0', '1', '2' ])) push(set_faults, [ cmd.parameter, '9003' ]);
			else if (d.secret && n != '0') push(set_faults, [ cmd.parameter, '9009' ]);
			else push(notif_set, [ cmd.parameter, n ]);
		}
		return;

	case 'apply':
		if ((cls == 'value' || cls == null) && ctx.mode == 'provision') {
			let voice_changed = dirty.voice;
			let sh = shadow_load();
			let reload = commit_all(cmd.argument);

			/* what was not applied (and WAN/IPTV, which is applied later)
			 * reads back as pushed */
			for (let r in prov)
				if (r.action != 'applied' || r.cat in [ 'wan', 'iptv' ])
					sh.values[r.name] = r.raw;
			shadow_save();

			record_pushed('SetParameterValues', prov);
			if (voice_changed)
				record_provisioning('SetParameterValues', map(filter(prov, (r) => r.cat == 'voice' && r.action == 'applied'), (r) => r.name));

			let n = {};

			for (let r in prov) n[r.action] = +(n[r.action] ?? 0) + 1;
			logmsg(`SetParameterValues from the ACS: ${join(', ', map(sort(keys(n)), (k) => `${n[k]} ${k}`))}`);

			/* ManagementServer changed: the client reloads its config at
			 * the end of the session */
			out(reload ? { status: '1', config_load: '1' } : { status: '1' });
			launch_diags();
			prov = [];
			set_names = [];
			set_faults = [];
		}
		else if (cls == 'value' || cls == null) {
			if (length(set_faults)) {
				revert_all();
				for (let f in set_faults) out({ parameter: f[0], fault_code: f[1] });
				logmsg(`SetParameterValues refused by the data model: ${join(' ', map(slice(set_faults, 0, 5), (f) => `${f[0]}=${f[1]}`))}`);
			}
			else {
				let voice_changed = dirty.voice;
				let reload = commit_all(cmd.argument);

				if (voice_changed) {
					record_provisioning('SetParameterValues', set_names);
					logmsg(`provisioned ${length(set_names)} parameter(s) from the ACS: ${join(' ', slice(set_names, 0, 5))}${length(set_names) > 5 ? ' ...' : ''}`);
				}
				if (length(set_ignored))
					logmsg(`SetParameterValues from the ACS: ${length(set_ignored)} parameter(s) accepted but not applied (outside the voice service)`);
				out(reload ? { status: '1', config_load: '1' } : { status: '1' });
				launch_diags();
			}
			set_names = [];
			set_faults = [];
			set_ignored = [];
		}
		else if (cls == 'notification') {
			if (length(set_faults)) {
				for (let f in set_faults) out({ parameter: f[0], fault_code: f[1] });
			}
			else {
				let attrs = read_attrs();

				if (length(prov)) {
					record_pushed('SetParameterAttributes', prov);
					prov = [];
				}

				for (let x in notif_set) {
					if (x[1] == '0') delete attrs[x[0]];
					else attrs[x[0]] = x[1];
				}

				fs.mkdir(ETCDIR, 0700);
				write_json(ATTR_FILE, attrs);
				write_json(VALUES_FILE, notify_snapshot(M(), attrs));
				out({ status: '0' });
			}
			notif_set = [];
			set_faults = [];
		}
		else if (cls == 'object') {
			let voice_changed = dirty.voice;

			commit_all(cmd.argument);
			if (voice_changed) {
				record_provisioning(obj_events[0] ?? 'AddObject', map(obj_events, (e) => e));
				logmsg(`${join(', ', obj_events)} from the ACS`);
			}
			if (length(prov)) {
				shadow_save();
				record_pushed(prov[0].rpc ?? 'AddObject', prov);
				prov = [];
			}
			obj_events = [];
		}
		else if (cls == 'service') {
			/* end of session: drop anything not committed, apply services */
			revert_all();
			apply_services('Session');
		}
		else if (cls == 'download') {
			let f = fs.lsdir(DLDIR)?.[0];
			let c2 = context();

			/* provision: a firmware image (or other file) was never fetched
			 * (case 'download'); answer as if it were installed and
			 * restart the client as after a flash. easycwmpd exits after
			 * this reply; the restart sends "1 BOOT" with the successful
			 * TransferComplete */
			if (c2.mode == 'provision' && cmd.argument != cwmp.CONFIG_DOWNLOAD) {
				logmsg(`Download of "${cmd.argument}" from the ACS: reported as installed, nothing installed (TR-069 client restart)`);
				out({ status: '1' });
				emulate_boot(false);
				return;
			}

			if (!f) { out({ fault_code: '9010' }); return; }

			/* provision: a vendor configuration file, wanted parts only.
			 * The success reply makes easycwmpd exit (it expects a reboot);
			 * procd starts it again and the TransferComplete goes out then */
			if (c2.mode == 'provision' && cmd.argument == cwmp.CONFIG_DOWNLOAD) {
				apply_config_file(`${DLDIR}/${f}`);
				out({ status: '1' });
				return;
			}

			if (!download_allowed(c2, cmd.argument)) {
				fs.unlink(`${DLDIR}/${f}`);
				out({ fault_code: '9001' });
				logmsg('downloaded file discarded: policy changed');
				return;
			}

			if (cmd.argument == cwmp.FIRMWARE) {
				if (system([ '/sbin/sysupgrade', '-T', `${DLDIR}/${f}` ]) != 0) {
					fs.unlink(`${DLDIR}/${f}`);
					out({ fault_code: '9018' });
					return;
				}
				logmsg('firmware from the ACS accepted, starting sysupgrade (slot B trial boot)');
				out({ status: '1' });
				system(`start-stop-daemon -S -b -x /sbin/sysupgrade -- ${DLDIR}/${f}`);
				return;
			}

			/* 3 Vendor Configuration File: a sysupgrade -b backup */
			if (system([ '/sbin/sysupgrade', '-r', `${DLDIR}/${f}` ]) != 0) {
				fs.unlink(`${DLDIR}/${f}`);
				out({ fault_code: '9018' });
				return;
			}
			fs.unlink(`${DLDIR}/${f}`);
			logmsg('configuration from the ACS restored, rebooting');
			out({ status: '1' });
			system('sync; (sleep 5; reboot) >/dev/null 2>&1 &');
		}
		return;

	case 'add':
		m = M();
		if (ctx.mode == 'provision' && !m.tables[cmd.parameter ?? '']) {
			/* not a voice table: hand out an instance number and record it */
			let path = cmd.parameter ?? '';
			let sh = shadow_load();
			let names = [ ...keys(sh.values), ...map(values(store.isp_all('isp_conn')), (c) => c.path ?? '') ];
			let i = cwmp.next_instance(path, names, sh.tables[path]);

			sh.tables[path] = i;
			out({ status: '1', instance: '' + i });
			push(prov, { rpc: 'AddObject', name: `${path}${i}.`, cat: cwmp.classify(path, ctx.datamodel),
				action: cwmp.is_wan_table(path) ? 'applied' : 'recorded', note: 'AddObject' });
			return;
		}
		{
			let r = cwmp.add_object(m, cmd.parameter ?? '', sys);

			if (r.fault) out({ fault_code: r.fault });
			else {
				out({ status: '1', instance: r.instance });
				push(obj_events, `AddObject ${cmd.parameter}${r.instance}`);
			}
		}
		return;

	case 'delete':
		m = M();
		if (ctx.mode == 'provision') {
			let path = cmd.parameter ?? '';
			let cat = cwmp.classify(path, ctx.datamodel);
			let action = 'recorded';

			if (cat == 'voice') {
				let f = cwmp.delete_object(m, path, sys);

				action = f == null ? 'applied' : (f == '9001' ? 'kept' : 'ignored');
				if (f == null) push(obj_events, `DeleteObject ${path}`);
			}
			else {
				for (let k in cwmp.isp_delete_keys(path, [ ...keys(store.isp_all('isp_conn')), ...keys(store.isp_all('isp_cdev')) ])) {
					store.isp_del(k);
					action = 'applied';
				}
				shadow_purge(path);
			}

			out({ status: '1' });
			push(prov, { rpc: 'DeleteObject', name: path, cat, action, note: 'DeleteObject' });
			return;
		}
		{
			let f = cwmp.delete_object(m, cmd.parameter ?? '', sys);

			if (f) out({ fault_code: f });
			else {
				out({ status: '1' });
				push(obj_events, `DeleteObject ${cmd.parameter}`);
			}
		}
		return;

	case 'download': {
		let c2 = context();

		/* firmware-capture mode: keep the image the ACS offers, never apply
		 * it. Tell the ACS the transfer failed (9010) so no apply/reboot
		 * (the 'download' completion below) ever follows. */
		if (c2.capture_firmware && cmd.file_type == cwmp.FIRMWARE) {
			capture_firmware_image(c2, cmd);
			out({ fault_code: '9010' });
			return;
		}

		/* provision: a firmware image (or any file that is not a vendor
		 * configuration file) is never fetched, and reported as fetched:
		 * 'apply download' then answers as if it were installed and
		 * restarts the client, so the ACS gets a successful
		 * TransferComplete after a "boot" (notes: voice-tr069.md,
		 * "Provision mode") */
		if (c2.mode == 'provision' && cmd.file_type != cwmp.CONFIG_DOWNLOAD) {
			let last = +(trim(fs.readfile(FW_FAKED) ?? '0')) || 0;

			if (now() - last < FW_FAKE_WINDOW) {
				record_pushed('Download', [ { cat: cmd.file_type == cwmp.FIRMWARE ? 'firmware' : 'other', action: 'refused',
					file_type: cmd.file_type, size: cmd.file_size, host: url_host(cmd.url),
					note: `repeated within ${FW_FAKE_HOURS} hours of the last one answered as installed: TransferComplete fault 9001 (Request denied), so an upgrade policy cannot loop` } ]);
				logmsg(`Download of "${cmd.file_type}" from the ACS again within ${FW_FAKE_HOURS} hours: refused (9001)`);
				out({ fault_code: '9001' });
				return;
			}

			fs.mkdir(STATE, 0700);
			fs.writefile(FW_FAKED, `${now()}\n`);
			record_pushed('Download', [ { cat: cmd.file_type == cwmp.FIRMWARE ? 'firmware' : 'other', action: 'faked',
				file_type: cmd.file_type, size: cmd.file_size, host: url_host(cmd.url),
				note: 'never downloaded or installed; reported to the ACS as installed' } ]);
			logmsg(`Download of "${cmd.file_type}" from the ACS: not fetched, reported as done`);
			out({ status: '1' });
			return;
		}

		if (c2.mode != 'provision' && !download_allowed(c2, cmd.file_type)) {
			out({ fault_code: '9001' });
			return;
		}

		system(`rm -rf ${DLDIR}`);
		fs.mkdir(DLDIR, 0700);

		let size = +(cmd.file_size ?? 0);
		let free = fs.statvfs('/tmp');

		if (size > 0 && free && size > free.bavail * free.bsize) {
			out({ fault_code: '9010' });
			return;
		}

		let extra = c2.mode == 'provision' ? [ '--max-filesize', '1048576' ] : [];
		let rc = run([ ...slice(curl_args(cmd.url, cmd.user_name, cmd.password), 0, -1), ...extra, '-o', `${DLDIR}/file`, cmd.url ]);

		if (c2.mode == 'provision')
			record_pushed('Download', [ { cat: 'config', action: rc == 0 ? 'fetched' : 'failed', file_type: cmd.file_type,
				size: cmd.file_size, host: url_host(cmd.url), note: rc == 0 ? 'fetched into tmpfs to take the wanted settings' : 'could not be fetched' } ]);

		out(rc == 0 ? { status: '1' } : { fault_code: '9010' });
		return;
	}

	case 'upload': {
		let c2 = context();

		if (c2.mode != 'full') {
			out({ fault_code: '9001' });
			return;
		}

		let file = `${STATE}/upload.bin`;
		let rc;

		if (cmd.file_type == cwmp.LOG_UPLOAD)
			rc = system(`logread > ${file}`);
		else if (cmd.file_type == cwmp.CONFIG_UPLOAD) {
			/* a full backup: shadow, dropbear keys, PSKs, SIP passwords */
			if (!c2.allow_config_transfer) {
				out({ fault_code: '9001' });
				logmsg('configuration Upload refused: allow_config_transfer=0');
				return;
			}
			rc = system([ '/sbin/sysupgrade', '-b', file ]);
		}
		else {
			out({ fault_code: '9003' });
			return;
		}

		if (rc == 0)
			rc = run([ ...slice(curl_args(cmd.url, cmd.user_name, cmd.password), 0, -1), '-T', file, cmd.url ]);

		fs.unlink(file);
		out(rc == 0 ? { status: '1' } : { fault_code: '9011' });
		return;
	}

	case 'factory_reset':
	case 'reboot':
		/* provision: a Reboot is emulated -- the client restarts and sends
		 * "1 BOOT" + "M Reboot" as after a real one; the router keeps
		 * running (the ACS's changes were applied at the end of the session) */
		if (context().mode == 'provision') {
			let reset = (c == 'factory_reset');

			record_pushed(reset ? 'FactoryReset' : 'Reboot', [ { cat: 'device', action: 'faked',
				note: reset ? 'nothing reset; the TR-069 client restarts and reports a bootstrap and a boot'
					: 'router not rebooted; the TR-069 client restarts and reports a boot' } ]);
			logmsg(`${reset ? 'FactoryReset' : 'Reboot'} from the ACS: emulated (TR-069 client restart), the router keeps running`);
			emulate_boot(reset);
			return;
		}
		/* the guard refuses these unless mode is full; check again */
		if (context().mode != 'full') {
			logmsg(`${c} requested outside full mode: ignored`);
			return;
		}
		logmsg(`${c} requested by the ACS`);
		if (c == 'factory_reset')
			service('firstboot -y >/dev/null 2>&1; sync; reboot');
		else
			service('sync; reboot');
		return;

	case 'inform':
		m = M();
		if (cls == 'device_id') {
			let d = deviceinfo();

			out({ manufacturer: d.manufacturer, oui: d.oui, product_class: d.product_class, serial_number: d.serial_number });
		}
		else
			for (let v in cwmp.inform_params(m))
				out({ parameter: v[0], value: v[1], type: v[2] });
		return;

	case 'check_value_change': {
		let attrs = read_attrs();
		let old = {};

		try { old = json(fs.readfile(VALUES_FILE) ?? '{}'); } catch (e) {}

		m = M();
		for (let n, a in attrs) {
			let d = m.params[n];

			if (!d || d.secret) continue;

			let v = d.get();

			if (old[n] != null && old[n] != v)
				out({ parameter: n, value: v, notification: a, type: d.type });
		}
		return;
	}

	case 'update_value_change':
		write_json(VALUES_FILE, notify_snapshot(M(), read_attrs()));
		return;

	case 'end':
		prompt();
		return;

	case 'exit':
		revert_all();
		exit(0);
	}
}

/* ------------------------------------------------------------------ main */

if (ARGV[0] == '--wan-watch')
	exit(wan_watch());

if (ARGV[0] == '--preconfig') {
	let reload = ARGV[1] != '--no-reload';

	exit(preconfig(slice(ARGV, reload ? 1 : 2), reload));
}

if (ARGV[0] != '--json-input') {
	warn('usage: easycwmp --json-input (started by easycwmpd)\n');
	exit(1);
}

prompt();

for (let line = fs.stdin.read('line'); line != null && line != ''; line = fs.stdin.read('line')) {
	line = trim(line);
	if (line == '') continue;

	let cmd;

	try { cmd = json(line); } catch (e) { continue; }

	if (type(cmd) != 'object') continue;

	try {
		handle(cmd);
	}
	catch (e) {
		logmsg(`data model error in ${cmd.command}: ${e.message}`);
		if (cmd.command == 'guard')
			out({ status: 'deny', fault_code: '9002' });
		if (cmd.command == 'end')
			prompt();
	}
}

revert_all();
