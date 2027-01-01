// SPDX-License-Identifier: GPL-2.0-only
//
// g2425g.cwmp: the TR-069 data model and the RPC policy ("mode guard")
// of the G-2425G port. Pure code: every UCI read/write and runtime fact
// goes through the `store` and `sys` objects passed in, so the host tests
// drive it with an in-memory store.
//
// Roots (one per device, g2425g-cwmp.main.datamodel):
//   igd    InternetGatewayDevice. (TR-098 + TR-104 v1 VoiceProfile/Line),
//          what Nokia/ALCL ISP ACSs commonly expect
//   device Device. (TR-181 + TR-104 v2 SIP.Client/SIP.Network)
//
// Only DeviceInfo, ManagementServer and the voice service are modelled;
// anything else is "9005 Invalid parameter name" -- except in the
// "provision" mode, where every parameter the ACS sets is classified
// (provision_set below): VoIP, the WAN connection and IPTV are taken,
// everything else is recorded and answered as accepted.
'use strict';

import * as voice from 'g2425g.voice';
import { log, pow } from 'math';

/* provision: take only what this router needs from the ISP (VoIP, the
 * WAN connection, IPTV), keep the ACS's own access (ManagementServer)
 * and run its diagnostics (ping, traceroute); every other pushed setting
 * is recorded and not applied (unless main.apply_all). Reboot,
 * FactoryReset and firmware Download are answered as if done, and not
 * done: the ACS sees success, the router keeps running unchanged */
export const MODES = voice.CWMP_MODES;
/* main.mode: unset or unknown is MODE_DEFAULT (off); every mode but off
 * runs the client */
export const MODE_DEFAULT = voice.CWMP_MODE_DEFAULT;
export const mode_of = voice.cwmp_mode;
export const running = voice.cwmp_running;

/* ---------------------------------------------------------------- policy */

export const FIRMWARE = '1 Firmware Upgrade Image';
/* config restore (sysupgrade -r: the ACS may replace any overlay file,
 * i.e. root) and config backup (sysupgrade -b: shadow, dropbear keys,
 * Wi-Fi PSKs, SIP passwords): full mode with allow_config_transfer=1 only */
export const CONFIG_DOWNLOAD = '3 Vendor Configuration File';
export const CONFIG_UPLOAD = '1 Vendor Configuration File';
export const DOWNLOAD_TYPES = [ FIRMWARE, CONFIG_DOWNLOAD ];
export const LOG_UPLOAD = '2 Vendor Log File';
export const UPLOAD_TYPES = [ CONFIG_UPLOAD, LOG_UPLOAD ];
export const VOICE_ONLY_MIN_SCHEDULE = voice.CWMP_VOICE_ONLY_MIN;
/* PeriodicInformInterval bounds (defined in g2425g.voice, which
 * cortex.voice shares; see there) */
export const PERIODIC_MIN = voice.CWMP_PERIODIC_MIN;
export const PERIODIC_MAX = voice.CWMP_PERIODIC_MAX;
export const PERIODIC_DEFAULT = voice.CWMP_INFORM.default;
/* the connection-request port (connreq.port): { default, min, max } */
export const CONNREQ_PORT = voice.CWMP_CONNREQ_PORT;

/* connreq.port as the listener, the firewall rule and
 * ConnectionRequestURL use it: a port number, else the default (a
 * string) */
export function cr_port(v) {
	let p = CONNREQ_PORT;

	return (match('' + (v ?? ''), /^[0-9]+$/) && +v >= p.min && +v <= p.max) ? '' + v : '' + p.default;
}

/* the periodic inform while the router waits for the customer's PPPoE
 * login (main.auto_mode 'provision', switched on by the ISP's
 * pre-configuration): the ISP's backend hands the login to the next
 * session once its installer or support asks for it, and the
 * pre-configuration's own interval is hours (Tata Play: 4 h) */
export const WAIT_INTERVAL = voice.CWMP_WAIT_INTERVAL;

/* the interval easycwmpd gets: the configured one, at most WAIT_INTERVAL
 * while waiting for the login; anything invalid is PERIODIC_DEFAULT */
export function inform_interval(interval, mode, auto_mode) {
	let i = match('' + (interval ?? ''), /^[0-9]+$/) && +interval >= PERIODIC_MIN ? +interval : PERIODIC_DEFAULT;

	if (voice.cwmp_waiting(mode, auto_mode) && i > WAIT_INTERVAL)
		i = WAIT_INTERVAL;

	return '' + i;
}

/* lowest PeriodicInformInterval the ACS may set in this mode */
export function periodic_min(mode) {
	return voice.cwmp_periodic_min(mode);
}

export function root_of(dm) {
	return dm == 'device' ? 'Device.' : 'InternetGatewayDevice.';
}

export function voice_prefix(dm) {
	return `${root_of(dm)}Services.VoiceService.`;
}

/* ManagementServer parameters an ACS may set in voice-only mode when
 * g2425g-cwmp.main.voice_only_mgmt=1 (never URL/Username/Password). */
export const MGMT_SOFT = [
	'PeriodicInformEnable', 'PeriodicInformInterval', 'PeriodicInformTime',
	'ConnectionRequestUsername', 'ConnectionRequestPassword'
];

function in_voice(name, dm) {
	let p = voice_prefix(dm);

	return substr(name, 0, length(p)) == p;
}

function soft_mgmt(name, dm) {
	for (let m in MGMT_SOFT)
		if (name == `${root_of(dm)}ManagementServer.${m}`)
			return true;

	return false;
}

/* voice-only mode: a SetParameterValues parameter the router honours (the
 * voice service, or the soft ManagementServer params when the owner opts in
 * with voice_only_mgmt=1). Everything else the ACS writes is accepted but
 * not applied -- see the data model (never a 9001/9008 fault to the ACS). */
export function voice_write_allowed(name, dm, voice_only_mgmt) {
	return in_voice(name, dm) || (voice_only_mgmt && soft_mgmt(name, dm));
}

/*
 * guard(req, ctx) -> { allow: bool, fault: '9001'|..., faults: [[name, code]], reason }
 *   req: { method, parameters: [names], file_type, delay }
 *   ctx: { mode, datamodel, allow_firmware_download, allow_config_transfer,
 *          voice_only_mgmt, capture_firmware }
 */
export function guard(req, ctx) {
	let mode = ctx?.mode;
	let dm = ctx?.datamodel ?? voice.CWMP_DEFAULTS.datamodel;
	let m = req?.method;
	let names = req?.parameters ?? [];
	let deny = (fault, reason, faults) => ({ allow: false, fault, reason, faults: faults ?? [] });
	let allow = { allow: true, faults: [] };
	/* provision: the data model takes what it needs and records the rest,
	 * so the writes themselves are not refused here */
	let prov = (mode == 'provision');

	if (!running(mode))
		return deny('9001', 'cwmp mode is off');

	switch (m) {
	case 'GetRPCMethods':
	case 'GetParameterValues':
	case 'GetParameterNames':
	case 'GetParameterAttributes':
		/* reads: the data model only holds device info, management
		 * server and voice; passwords read back empty */
		return allow;

	case 'SetParameterValues':
		/* every running mode accepts the write; the data model decides what
		 * is honoured and what is accepted-but-not-applied. voice-only
		 * applies only the voice service (and the soft ManagementServer
		 * params with voice_only_mgmt), provision what the router needs; the
		 * rest is recorded/ignored, never faulted back to the ACS. */
		return allow;

	case 'SetParameterAttributes':
	case 'AddObject':
	case 'DeleteObject': {
		if (mode == 'full' || prov) return allow;

		for (let n in names)
			if (!in_voice(n, dm))
				return deny('9001', `${m} outside the voice service`);

		return allow;
	}

	case 'Download':
		/* firmware-capture mode (ctx.capture_firmware): accept a firmware
		 * Download we would otherwise refuse, in any mode, so the image the
		 * ACS offers can be kept for analysis. The data-model side fetches
		 * it and never flashes it; see capture_firmware_image in cwmp-dm.uc. */
		if (req?.file_type == FIRMWARE && ctx?.capture_firmware)
			return allow;
		/* provision: every Download is accepted so the ACS's RPC succeeds;
		 * firmware (and any other file type) is never fetched, the client
		 * restarts as after a flash and reports a successful
		 * TransferComplete; a vendor configuration file is fetched into
		 * tmpfs and only its wanted parameters are applied (cwmp-dm.uc,
		 * cases 'download' and 'apply download') */
		if (prov)
			return allow;
		if (mode != 'full')
			return deny('9001', 'Download refused in voice-only mode');
		if (req?.file_type == FIRMWARE && !ctx?.allow_firmware_download)
			return deny('9001', 'firmware Download refused (allow_firmware_download=0)');
		if (req?.file_type == CONFIG_DOWNLOAD && !ctx?.allow_config_transfer)
			return deny('9001', 'configuration Download refused (allow_config_transfer=0)');
		if (!(req?.file_type in DOWNLOAD_TYPES))
			return deny('9003', 'unsupported Download FileType');
		return allow;

	case 'Upload':
		/* nothing of this router (configuration, logs) goes to the ACS */
		if (prov)
			return deny('9001', 'Upload refused in provision mode');
		if (mode != 'full')
			return deny('9001', 'Upload refused in voice-only mode');
		if (req?.file_type == CONFIG_UPLOAD && !ctx?.allow_config_transfer)
			return deny('9001', 'configuration Upload refused (allow_config_transfer=0)');
		if (!(req?.file_type in UPLOAD_TYPES))
			return deny('9003', 'unsupported Upload FileType');
		return allow;

	case 'Reboot':
		/* provision: answered, then emulated (the client restarts with
		 * "1 BOOT" + "M Reboot"); the router itself does not reboot */
		if (prov) return allow;
		return mode == 'full' ? allow : deny('9001', `${m} refused in voice-only mode`);

	case 'FactoryReset':
		/* provision: answered, then emulated like Reboot (plus a
		 * BOOTSTRAP); nothing of the router's settings is reset */
		if (prov) return allow;
		return mode == 'full' ? allow : deny('9001', `${m} refused in ${mode} mode`);

	case 'ScheduleInform': {
		let d = +(req?.delay ?? 0);

		if (!match(req?.delay ?? '', /^[0-9]+$/) || d < 1)
			return deny('9003', 'ScheduleInform needs DelaySeconds > 0');
		if (mode != 'full' && d < VOICE_ONLY_MIN_SCHEDULE)
			return deny('9001', `ScheduleInform below ${VOICE_ONLY_MIN_SCHEDULE} s refused in ${mode} mode`);
		return allow;
	}
	}

	/* anything else (vendor or future RPCs): refuse unless full */
	return mode == 'full' ? allow : deny('9001', `${m} refused in ${mode} mode`);
}

/* ------------------------------------------------------------ data model */

const T_STR = 'xsd:string';
const T_BOOL = 'xsd:boolean';
const T_UINT = 'xsd:unsignedInt';
const T_DATE = 'xsd:dateTime';
const T_INT = 'xsd:int';

function parse_bool(v) {
	let l = lc(v ?? '');

	if (l in [ '1', 'true' ]) return '1';
	if (l in [ '0', 'false' ]) return '0';
	return null;
}

function parse_uint(v, min, max) {
	if (!match(v ?? '', /^[0-9]{1,10}$/)) return null;

	let n = +v;

	return (n >= (min ?? 0) && n <= (max ?? 4294967295)) ? n : null;
}

const TRANSPORT_TR = { udp: 'UDP', tcp: 'TCP', tls: 'TLS' };
/* an account's defaults (g2425g.voice ACCOUNT_SPEC): what a field that is
 * not set reads as, and what AddObject starts a new account with */
const ACC_DEFAULT = voice.validate_account({}).value;
const DTMF_V1 = { rfc4733: 'RFC2833', inband: 'InBand', info: 'SIPInfo', auto: 'RFC2833' };
const DTMF_V2 = { rfc4733: 'RFC4733', inband: 'InBand', info: 'SIPInfo', auto: 'RFC4733' };

function dtmf_from_tr(v) {
	switch (v) {
	case 'RFC2833': case 'RFC4733': return 'rfc4733';
	case 'InBand': return 'inband';
	case 'SIPInfo': return 'info';
	}
	return null;
}

function codecs_to_tr(list) {
	return join(',', map(list ?? [], (c) => voice.CODECS[c] ?? c));
}

function codecs_from_tr(v) {
	let out = [];

	for (let n in split(v ?? '', /[ ,]+/)) {
		if (n == '') continue;

		let found = null;

		for (let k, tr in voice.CODECS)
			if (lc(tr) == lc(n) || k == lc(n)) found = k;

		if (!found) return null;
		push(out, found);
	}

	return length(out) ? out : null;
}

/*
 * Account field accessor: get/set one field, checked with g2425g.voice.
 * set() returns a fault code or null.
 */
function acc_field(store, name, field, opts) {
	return {
		get: () => store.account(name)?.[field] ?? '',
		set: function(v) {
			let acc = store.account(name);

			if (acc == null) return '9005';
			if (voice.field_source(acc, field) == 'manual') return '9008';

			let probe = {};
			probe[field] = v;

			let r = voice.validate_account(probe);

			if (r.errors[field]) return '9007';

			store.set_account(name, field, r.value[field]);
			return null;
		}
	};
}

function port_param(store, name, field) {
	let f = acc_field(store, name, field);

	return {
		type: T_UINT,
		get: () => f.get() == '' ? '0' : f.get(),
		set: function(v) {
			let n = parse_uint(v, 0, 65535);

			if (n == null) return '9007';
			return f.set(n == 0 ? '' : '' + n);
		}
	};
}

function transport_param(store, name) {
	let f = acc_field(store, name, 'transport');

	return {
		type: T_STR,
		get: () => TRANSPORT_TR[f.get() || ACC_DEFAULT.transport],
		set: (v) => (lc(v) in voice.TRANSPORTS) ? f.set(lc(v)) : '9007'
	};
}

function enable_param(store, name, v1) {
	let f = acc_field(store, name, 'enabled');

	if (v1)
		return {
			type: T_STR,
			get: () => f.get() == '1' ? 'Enabled' : 'Disabled',
			set: function(v) {
				if (v == 'Enabled') return f.set('1');
				if (v in [ 'Disabled', 'Quiescent' ]) return f.set('0');
				return '9007';
			}
		};

	return {
		type: T_BOOL,
		get: () => f.get() == '1' ? '1' : '0',
		set: (v) => parse_bool(v) != null ? f.set(parse_bool(v)) : '9007'
	};
}

function str_param(store, name, field) {
	let f = acc_field(store, name, field);

	return { type: T_STR, get: f.get, set: f.set };
}

function secret_param(store, name, field) {
	let f = acc_field(store, name, field);

	/* GetParameterValues on a password returns an empty string (TR-098/181) */
	return { type: T_STR, secret: true, get: () => '', set: f.set };
}

function expiry_param(store, name) {
	let f = acc_field(store, name, 'expiry');

	return {
		type: T_UINT,
		get: () => f.get() || ACC_DEFAULT.expiry,
		set: (v) => voice.validate_account({ expiry: v }).errors.expiry ? '9007' : f.set('' + +v)
	};
}

function codecs_param(store, name) {
	let f = acc_field(store, name, 'codec');

	return {
		type: T_STR,
		get: () => codecs_to_tr(store.account(name)?.codec),
		set: function(v) {
			let c = codecs_from_tr(v);

			return c ? f.set(c) : '9007';
		}
	};
}

function dtmf_param(store, name, table) {
	let f = acc_field(store, name, 'dtmf_mode');

	return {
		type: T_STR,
		get: () => table[f.get() || ACC_DEFAULT.dtmf_mode],
		set: (v) => dtmf_from_tr(v) ? f.set(dtmf_from_tr(v)) : '9007'
	};
}

/* SIP URI "sip:user@domain" or a bare user; sets user (and domain) */
function uri_param(store, name, with_scheme) {
	let fu = acc_field(store, name, 'user');
	let fd = acc_field(store, name, 'domain');

	return {
		type: T_STR,
		get: function() {
			let a = store.account(name) ?? {};

			if (!with_scheme) return a.user ?? '';
			if ((a.user ?? '') == '') return '';
			return `sip:${a.user}@${voice.uri_host((a.domain ?? '') != '' ? a.domain : (a.registrar ?? ''))}`;
		},
		set: function(v) {
			let m = match(v, /^(sips?:)?([^@:;]+)(@([^;:>]+))?$/);

			if (v == '') return fu.set('');
			if (!m) return '9007';

			let e = fu.set(m[2]);

			if (e == null && m[4] != null) e = fd.set(m[4]);
			return e;
		}
	};
}

function line_ref_param(store, name, v1) {
	let f = acc_field(store, name, 'line');

	return {
		type: T_STR,
		get: function() {
			let l = f.get();

			if (l == '') return '';
			return v1 ? '' + (+substr(l, 4) + 1) : l;
		},
		set: function(v) {
			if (v == '') return f.set('');
			if (v1) {
				let n = parse_uint(v, 1, 10);

				return n == null ? '9007' : f.set(`line${n - 1}`);
			}
			return voice.valid_line(v) ? f.set(v) : '9007';
		}
	};
}

function reg_status(sys, name, v1) {
	return {
		type: T_STR,
		get: function() {
			let acc = sys.store.account(name) ?? {};
			let st = sys.registration?.(name);

			if (acc.enabled != '1' || sys.store.voice_main()?.enabled != '1') return 'Disabled';
			if (st == 'registered') return 'Up';
			/* unreachable: registered, but the server stopped answering
			 * (voice.registrations) */
			if (st in [ 'rejected', 'unregistered', 'unreachable' ]) return 'Error';
			/* nothing to register with */
			if (sys.asterisk_running?.() === false) return 'Error';
			return 'Registering';
		}
	};
}

function ro(type, value) {
	return { type, get: () => '' + (value ?? '') };
}

function ro_fn(type, fn) {
	return { type, get: () => '' + (fn() ?? '') };
}

function mgmt_params(R, sys) {
	let s = sys.store;
	let cw = (sec, opt) => s.cwmp(sec, opt) ?? '';
	let w = (sec, opt, check) => function(v) {
		let r = check ? check(v) : v;

		if (r == null) return '9007';
		s.set_cwmp(sec, opt, r);
		return null;
	};
	/* g2425g.voice CWMP_FIELD_CHECK; allow_empty: '' clears the value */
	let field_ok = (name, allow_empty) => (v) => voice.cwmp_field_ok(name, v, allow_empty) ? v : null;
	let P = `${R}ManagementServer.`;
	let o = {};

	o[`${P}URL`] = { type: T_STR, get: () => sys.acs_url(), set: w('acs', 'url', field_ok('acs_url', false)), mgmt: true };
	o[`${P}Username`] = { type: T_STR, get: () => cw('acs', 'username'), set: w('acs', 'username', field_ok('acs_username', true)), mgmt: true };
	o[`${P}Password`] = { type: T_STR, secret: true, get: () => '', set: w('acs', 'password', field_ok('acs_password', true)), mgmt: true };
	o[`${P}PeriodicInformEnable`] = {
		type: T_BOOL, get: () => voice.cwmp_settings(null, { periodic_enable: cw('acs', 'periodic_enable') }).periodic_enable ? '1' : '0',
		set: w('acs', 'periodic_enable', parse_bool), mgmt: true
	};
	o[`${P}PeriodicInformInterval`] = {
		type: T_UINT, get: () => cw('acs', 'periodic_interval') || '' + PERIODIC_DEFAULT,
		set: w('acs', 'periodic_interval', (v) => {
			/* voice-only: no tight loops */
			return parse_uint(v, periodic_min(sys.mode), PERIODIC_MAX) != null ? '' + +v : null;
		}),
		mgmt: true
	};
	o[`${P}PeriodicInformTime`] = {
		type: T_DATE, get: () => cw('acs', 'periodic_time') || '0001-01-01T00:00:00Z',
		set: w('acs', 'periodic_time', (v) => match(v, /^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[+-][0-9]{2}:?[0-9]{2})?$/) ? v : null),
		mgmt: true
	};
	o[`${P}ParameterKey`] = ro_fn(T_STR, () => cw('acs', 'parameter_key'));
	o[`${P}ConnectionRequestURL`] = ro_fn(T_STR, () => sys.cr_url());
	o[`${P}ConnectionRequestUsername`] = { type: T_STR, get: () => cw('connreq', 'username'), set: w('connreq', 'username', field_ok('cr_username', false)), mgmt: true };
	o[`${P}ConnectionRequestPassword`] = { type: T_STR, secret: true, get: () => '', set: w('connreq', 'password', field_ok('cr_password', false)), mgmt: true };
	o[`${P}UpgradesManaged`] = ro(T_BOOL, '0');

	/* the voice-only soft parameters: MGMT_SOFT is their one list */
	for (let m in MGMT_SOFT) {
		if (!o[`${P}${m}`]) die(`MGMT_SOFT: no ManagementServer.${m}`);
		o[`${P}${m}`].soft = true;
	}

	return o;
}

/*
 * The Internet WAN connection as a stock ONT reports it (TR-098), read
 * from network.wan and its status (sys.wan()): an ISP's ACS reads it to
 * see which login the router is on (a bootstrap one) before it sends the
 * customer's. Read-only here; in provision mode the ACS's writes to it
 * go through provision_set (isp_parse: the same names). IGD root only.
 *   sys.wan() -> { proto, username, up, ipaddr, dns: [], uptime, vlan,
 *                  mac, services } or null
 */
function wan_params(R, sys) {
	let w = sys.wan?.();

	if (R != 'InternetGatewayDevice.' || !w)
		return {};

	let ppp = (w.proto == 'pppoe');
	let D = `${R}WANDevice.1.`;
	let CD = `${D}WANConnectionDevice.1.`;
	let C = `${CD}${ppp ? 'WANPPPConnection' : 'WANIPConnection'}.1.`;
	let o = {};

	o[`${R}WANDeviceNumberOfEntries`] = ro(T_UINT, 1);
	o[`${D}WANConnectionNumberOfEntries`] = ro(T_UINT, 1);
	o[`${CD}WANPPPConnectionNumberOfEntries`] = ro(T_UINT, ppp ? 1 : 0);
	o[`${CD}WANIPConnectionNumberOfEntries`] = ro(T_UINT, ppp ? 0 : 1);
	if (w.vlan != null) {
		o[`${CD}X_CT-COM_WANGponLinkConfig.Mode`] = ro(T_UINT, 2);
		o[`${CD}X_CT-COM_WANGponLinkConfig.VLANIDMark`] = ro(T_UINT, w.vlan);
	}
	o[`${C}Enable`] = ro(T_BOOL, '1');
	o[`${C}ConnectionStatus`] = ro(T_STR, w.up ? 'Connected' : 'Connecting');
	o[`${C}ConnectionType`] = ro(T_STR, 'IP_Routed');
	o[`${C}Name`] = ro(T_STR, 'wan');
	o[`${C}Uptime`] = ro(T_UINT, w.uptime ?? 0);
	o[`${C}NATEnabled`] = ro(T_BOOL, '1');
	o[`${C}ExternalIPAddress`] = ro(T_STR, w.ipaddr ?? '');
	o[`${C}DNSServers`] = ro(T_STR, join(',', w.dns ?? []));
	o[`${C}MACAddress`] = ro(T_STR, w.mac ?? '');
	o[`${C}X_CT-COM_ServiceList`] = ro(T_STR, w.services ?? 'INTERNET,TR069');
	if (ppp) {
		o[`${C}Username`] = ro(T_STR, w.username ?? '');
		o[`${C}Password`] = { ...ro(T_STR, ''), secret: true };
		o[`${C}TransportType`] = ro(T_STR, 'PPPoE');
	}
	else
		o[`${C}AddressingType`] = ro(T_STR, w.proto == 'static' ? 'Static' : 'DHCP');

	return o;
}

function devinfo_params(R, sys, v1) {
	let d = sys.deviceinfo();
	let P = `${R}DeviceInfo.`;
	let o = {};

	o[`${P}Manufacturer`] = ro(T_STR, d.manufacturer);
	o[`${P}ManufacturerOUI`] = ro(T_STR, d.oui);
	o[`${P}ModelName`] = ro(T_STR, d.model_name);
	o[`${P}Description`] = ro(T_STR, d.description);
	o[`${P}ProductClass`] = ro(T_STR, d.product_class);
	o[`${P}SerialNumber`] = ro(T_STR, d.serial_number);
	o[`${P}HardwareVersion`] = ro(T_STR, d.hardware_version);
	o[`${P}SoftwareVersion`] = ro(T_STR, d.software_version);
	if (v1)
		o[`${P}SpecVersion`] = ro(T_STR, '1.0');
	o[`${P}ProvisioningCode`] = {
		type: T_STR,
		get: () => sys.store.cwmp('acs', 'provisioning_code') ?? '',
		set: function(v) {
			if (!voice.cwmp_field_ok('provisioning_code', v, true)) return '9007';
			sys.store.set_cwmp('acs', 'provisioning_code', v);
			return null;
		},
		mgmt: true
	};
	o[`${P}UpTime`] = ro_fn(T_UINT, () => sys.uptime());

	return o;
}

function region_param(sys) {
	return {
		type: T_STR,
		get: () => voice.region_to_iso(voice.tone_region(sys.store.voice_main()?.region, sys.store.country?.())),
		set: function(v) {
			let r = voice.region_from_iso(v);

			if (!r) return '9007';
			sys.store.set_voice_main('region', r);
			/* picked, not the country's: cortex.voice set_voice */
			sys.store.set_voice_main('region_own', '1');
			return null;
		}
	};
}

/* what a pushed Wi-Fi name and passphrase may be (IEEE 802.11: an SSID
 * of 1-32 bytes, a WPA passphrase of 8-63 printable ASCII characters or
 * 64 hex digits), and the encryptions without a key: a passphrase pushed
 * to one of those turns on WPA2 (psk2). The web UI checks its own forms
 * (luci-cortex cortex/set.js). */
export const SSID_MAX = 32;
export const PSK_MIN = 8;
export const PSK_MAX = 63;
export const OPEN_ENC = [ 'none', 'owe', '' ];

/* "Apply all ISP-pushed settings" (provision mode, main.apply_all=1):
 * the other ISP settings that map onto OpenWrt -- the Wi-Fi network
 * names, passphrases and on/off (wifi-iface sections in order) and the
 * NTP servers. Only in the model while apply_all is on, so the ACS does
 * not even read them otherwise. */
function wifi_ssid(sys, sec) {
	return {
		type: T_STR,
		get: () => sys.store.wifi_get(sec, 'ssid') ?? '',
		set: function(v) {
			if (!match(v, /^[^\x01-\x1f\x7f]+$/) || length(v) > SSID_MAX) return '9007';
			sys.store.set_wifi(sec, 'ssid', v);
			return null;
		}
	};
}

function wifi_key(sys, sec, hex) {
	return {
		type: T_STR, secret: true,
		get: () => '',
		set: function(v) {
			let okv = hex ? match(v, /^[0-9A-Fa-f]{64}$/) : (length(v) >= PSK_MIN && length(v) <= PSK_MAX && match(v, /^[\x20-\x7e]+$/));

			if (!okv) return '9007';
			if ((sys.store.wifi_get(sec, 'encryption') ?? 'none') in OPEN_ENC)
				sys.store.set_wifi(sec, 'encryption', 'psk2');
			sys.store.set_wifi(sec, 'key', v);
			return null;
		}
	};
}

function wifi_enable(sys, sec) {
	return {
		type: T_BOOL,
		get: () => sys.store.wifi_get(sec, 'disabled') == '1' ? '0' : '1',
		set: function(v) {
			let b = parse_bool(v);

			if (b == null) return '9007';
			sys.store.set_wifi(sec, 'disabled', b == '1' ? null : '1');
			return null;
		}
	};
}

function wifi_params(R, sys, v1) {
	let o = {};
	let ifs = sys.store.wifi_ifaces?.() ?? [];

	for (let i = 0; i < length(ifs); i++) {
		let sec = ifs[i];
		let P = v1 ? `${R}LANDevice.1.WLANConfiguration.${i + 1}.` : `${R}WiFi.SSID.${i + 1}.`;
		let A = v1 ? P : `${R}WiFi.AccessPoint.${i + 1}.Security.`;

		o[`${P}SSID`] = wifi_ssid(sys, sec);
		o[`${P}Enable`] = wifi_enable(sys, sec);
		o[`${A}KeyPassphrase`] = wifi_key(sys, sec, false);
		if (v1) {
			o[`${P}PreSharedKey.1.KeyPassphrase`] = wifi_key(sys, sec, false);
			o[`${P}PreSharedKey.1.PreSharedKey`] = wifi_key(sys, sec, true);
		}
	}

	return o;
}

function ntp_server(sys, i) {
	return {
		type: T_STR,
		get: () => sys.store.ntp_servers?.()?.[i] ?? '',
		set: function(v) {
			if (v != '' && (length(v) > 253 || !match(v, /^[A-Za-z0-9.:-]+$/))) return '9007';
			sys.store.set_ntp_server(i, v);
			return null;
		}
	};
}

function time_params(R, sys) {
	let o = {};

	if (!sys.store.ntp_servers) return o;

	for (let i = 0; i < 5; i++)
		o[`${R}Time.NTPServer${i + 1}`] = ntp_server(sys, i);

	return o;
}

/* accounts ordered by their TR instance number */
/* ----------------------------------------------------------- diagnostics
 *
 * IPPing and TraceRoute, run for real when the ACS sets DiagnosticsState
 * to "Requested" (TR-098 InternetGatewayDevice.IPPingDiagnostics. /
 * .TraceRouteDiagnostics., TR-181 Device.IP.Diagnostics.IPPing. /
 * .TraceRoute.). The data model only stores the request; cwmp-dm.uc
 * starts /usr/libexec/g2425g-cwmp/diag after the SetParameterValues,
 * which runs busybox ping/traceroute, stores the results and asks the
 * client for an Inform with "8 DIAGNOSTICS COMPLETE".
 *
 * sys.store.diag(kind) / set_diag(kind, obj): the stored state;
 * sys.diag_requested: { kind: true } for this session.
 */
export const DIAG_KINDS = [ 'ping', 'trace' ];

const DIAG_DEFAULTS = {
	ping: { state: 'None', iface: '', host: '', reps: 4, timeout: 5000, size: 56, dscp: 0, proto: 'Any' },
	trace: { state: 'None', iface: '', host: '', tries: 3, timeout: 5000, size: 0, dscp: 0, hops: 30, proto: 'Any' }
};

export function diag_get(sys, kind) {
	return { ...DIAG_DEFAULTS[kind], ...(sys.store.diag?.(kind) ?? {}) };
}

function clamp(v, lo, hi) {
	v = +v;
	return (v != v || v < lo) ? lo : (v > hi ? hi : v);
}

function rnd(x) {
	return x < 0 ? -int(-x + 0.5) : int(x + 0.5);
}

function diag_host_ok(v) {
	return (v == '' || (length(v) <= 256 && match(v, /^[A-Za-z0-9][A-Za-z0-9.:_-]*$/))) ? v : null;
}

/* a writable input: any change but DiagnosticsState=Requested in the same
 * SetParameterValues cancels a result (state back to None) */
function diag_in(sys, kind, field, type, check) {
	return {
		type,
		get: () => '' + diag_get(sys, kind)[field],
		set: function(v) {
			let r = check(v);

			if (r == null) return '9007';

			let d = diag_get(sys, kind);

			d[field] = r;
			if (!sys.diag_requested?.[kind]) {
				d.state = 'None';
				delete d.result;
			}
			sys.store.set_diag(kind, d);
			return null;
		}
	};
}

function diag_state_param(sys, kind) {
	return {
		type: T_STR,
		get: () => diag_get(sys, kind).state,
		set: function(v) {
			if (v != 'Requested') return '9007';

			let d = diag_get(sys, kind);

			d.state = 'Requested';
			delete d.result;
			sys.store.set_diag(kind, d);
			if (!sys.diag_requested) sys.diag_requested = {};
			sys.diag_requested[kind] = true;
			return null;
		}
	};
}

function diag_out(sys, kind, type, fn) {
	return { type, get: () => '' + (fn(diag_get(sys, kind).result ?? {}) ?? '') };
}

function diag_params(R, sys, v1) {
	let o = {};
	let u = (lo, hi) => (v) => parse_uint(v, lo, hi);
	let txt = (v) => (length(v) <= 256 && match(v, /^[\x20-\x7e]*$/)) ? v : null;
	let proto = (v) => (v in [ 'Any', 'IPv4', 'IPv6' ]) ? v : null;
	let P = v1 ? `${R}IPPingDiagnostics.` : `${R}IP.Diagnostics.IPPing.`;
	let T = v1 ? `${R}TraceRouteDiagnostics.` : `${R}IP.Diagnostics.TraceRoute.`;

	o[`${P}DiagnosticsState`] = diag_state_param(sys, 'ping');
	o[`${P}Interface`] = diag_in(sys, 'ping', 'iface', T_STR, txt);
	o[`${P}Host`] = diag_in(sys, 'ping', 'host', T_STR, diag_host_ok);
	o[`${P}NumberOfRepetitions`] = diag_in(sys, 'ping', 'reps', T_UINT, u(1, 4294967295));
	o[`${P}Timeout`] = diag_in(sys, 'ping', 'timeout', T_UINT, u(1, 4294967295));
	o[`${P}DataBlockSize`] = diag_in(sys, 'ping', 'size', T_UINT, u(1, 65535));
	o[`${P}DSCP`] = diag_in(sys, 'ping', 'dscp', T_UINT, u(0, 63));
	o[`${P}SuccessCount`] = diag_out(sys, 'ping', T_UINT, (r) => r.success ?? 0);
	o[`${P}FailureCount`] = diag_out(sys, 'ping', T_UINT, (r) => r.failure ?? 0);
	o[`${P}AverageResponseTime`] = diag_out(sys, 'ping', T_UINT, (r) => r.avg ?? 0);
	o[`${P}MinimumResponseTime`] = diag_out(sys, 'ping', T_UINT, (r) => r.min ?? 0);
	o[`${P}MaximumResponseTime`] = diag_out(sys, 'ping', T_UINT, (r) => r.max ?? 0);
	/* microseconds: TR-181 names, and the stock firmware's X_ASB_COM_ ones */
	let det = v1 ? 'X_ASB_COM_' : '';

	o[`${P}${det}AverageResponseTimeDetailed`] = diag_out(sys, 'ping', T_UINT, (r) => r.avg_us ?? 0);
	o[`${P}${det}MinimumResponseTimeDetailed`] = diag_out(sys, 'ping', T_UINT, (r) => r.min_us ?? 0);
	o[`${P}${det}MaximumResponseTimeDetailed`] = diag_out(sys, 'ping', T_UINT, (r) => r.max_us ?? 0);
	if (!v1)
		o[`${P}ProtocolVersion`] = diag_in(sys, 'ping', 'proto', T_STR, proto);

	o[`${T}DiagnosticsState`] = diag_state_param(sys, 'trace');
	o[`${T}Interface`] = diag_in(sys, 'trace', 'iface', T_STR, txt);
	o[`${T}Host`] = diag_in(sys, 'trace', 'host', T_STR, diag_host_ok);
	o[`${T}NumberOfTries`] = diag_in(sys, 'trace', 'tries', T_UINT, u(1, 3));
	o[`${T}Timeout`] = diag_in(sys, 'trace', 'timeout', T_UINT, u(1, 4294967295));
	o[`${T}DataBlockSize`] = diag_in(sys, 'trace', 'size', T_UINT, u(1, 65535));
	o[`${T}DSCP`] = diag_in(sys, 'trace', 'dscp', T_UINT, u(0, 63));
	o[`${T}MaxHopCount`] = diag_in(sys, 'trace', 'hops', T_UINT, u(1, 64));
	o[`${T}ResponseTime`] = diag_out(sys, 'trace', T_UINT, (r) => r.response ?? 0);
	if (!v1)
		o[`${T}ProtocolVersion`] = diag_in(sys, 'trace', 'proto', T_STR, proto);

	let hops = diag_get(sys, 'trace').result?.hops ?? [];
	let H = v1 ? [ 'HopHost', 'HopHostAddress', 'HopErrorCode', 'HopRTTimes' ] : [ 'Host', 'HostAddress', 'ErrorCode', 'RTTimes' ];

	o[`${T}RouteHopsNumberOfEntries`] = ro(T_UINT, length(hops));
	for (let i = 0; i < length(hops); i++) {
		let h = hops[i], B = `${T}RouteHops.${i + 1}.`;

		o[`${B}${H[0]}`] = ro(T_STR, h.host ?? '');
		o[`${B}${H[1]}`] = ro(T_STR, h.address ?? '');
		o[`${B}${H[2]}`] = ro(T_UINT, h.error ?? 0);
		o[`${B}${H[3]}`] = ro(T_STR, join(',', h.times ?? []));
	}

	return o;
}

/* busybox ping: -W waits for each reply (s), -w ends the run (s); no
 * DSCP option, so DSCP is stored and reported but not applied */
export function ping_argv(d) {
	let reps = clamp(d.reps, 1, 100);
	let w = clamp(int((+d.timeout + 999) / 1000), 1, 30);
	let a = [ 'ping' ];

	if (d.proto == 'IPv4') push(a, '-4');
	else if (d.proto == 'IPv6') push(a, '-6');
	push(a, '-q', '-c', '' + reps, '-W', '' + w, '-w', '' + (reps * w + 5), '-s', '' + clamp(d.size, 1, 65500), '--', d.host);
	return a;
}

/* busybox or iputils ping output -> result { state, success, failure,
 * avg, min, max (ms), avg_us, min_us, max_us } */
export function parse_ping(t) {
	if (match(t ?? '', /bad address|unknown host|Name does not resolve|Name or service not known|cannot resolve/i))
		return { state: 'Error_CannotResolveHostName' };

	let m = match(t ?? '', /([0-9]+) packets transmitted, ([0-9]+) (packets )?received/);

	if (!m) return { state: 'Error_Other' };

	let r = { state: 'Complete', success: +m[2], failure: +m[1] - +m[2], avg: 0, min: 0, max: 0, avg_us: 0, min_us: 0, max_us: 0 };
	let rt = match(t, /min\/avg\/max[^=]*= *([0-9.]+)\/([0-9.]+)\/([0-9.]+)/);

	if (rt && r.success > 0) {
		r.min_us = rnd(+rt[1] * 1000); r.avg_us = rnd(+rt[2] * 1000); r.max_us = rnd(+rt[3] * 1000);
		r.min = rnd(+rt[1]); r.avg = rnd(+rt[2]); r.max = rnd(+rt[3]);
	}

	return r;
}

/* busybox traceroute, numeric; DSCP goes into the TOS byte */
export function trace_argv(d) {
	let a = [ 'traceroute' ];

	if (d.proto == 'IPv4') push(a, '-4');
	else if (d.proto == 'IPv6') push(a, '-6');
	push(a, '-n', '-q', '' + clamp(d.tries, 1, 3), '-w', '' + clamp(int((+d.timeout + 999) / 1000), 1, 10),
		'-m', '' + clamp(d.hops, 1, 64));
	if (+d.dscp > 0) push(a, '-t', '' + (clamp(d.dscp, 0, 63) * 4));
	push(a, d.host);
	if (+d.size >= 40 && +d.size <= 1500) push(a, '' + d.size);
	return a;
}

/* ICMP unreachable codes busybox prints after a time */
const TRACE_ERR = { '!N': 0, '!H': 1, '!P': 2, '!F': 4, '!S': 5, '!X': 13, '!V': 14, '!C': 15 };

/* traceroute -n output -> result { state, response (ms), hops: [ { host,
 * address, error, times: [ms] } ] } */
export function parse_trace(t) {
	if (match(t ?? '', /bad address|unknown host|Name does not resolve|Name or service not known|cannot resolve/i))
		return { state: 'Error_CannotResolveHostName' };

	let hdr = match(t ?? '', /traceroute6? to [^ ]+ \(([^)]+)\)/);

	if (!hdr) return { state: 'Error_Other' };

	let hops = [], reached = false;

	for (let l in split(t, '\n')) {
		let m = match(l, /^ *([0-9]+) +(.*)$/);

		if (!m) continue;

		let tok = split(trim(m[2]), /[ \t]+/);
		let h = { host: '', address: '', error: 0, times: [], raw: [] };

		for (let i = 0; i < length(tok); i++) {
			let x = tok[i];

			if (x == '*' || x == 'ms') continue;
			if (tok[i + 1] == 'ms') { push(h.times, rnd(+x)); push(h.raw, +x); continue; }
			if (substr(x, 0, 1) == '!') { h.error = TRACE_ERR[x] ?? 0; continue; }
			if (h.address == '' && (match(x, /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) || index(x, ':') >= 0))
				h.address = h.host = x;
		}

		push(hops, h);
		if (h.address != '' && h.address == hdr[1]) reached = true;
	}

	/* the last hop's average, from the unrounded times (as a double:
	 * ucode divides integers as integers) */
	let last = hops[-1]?.raw ?? [];
	let sum = 0.0;

	for (let x in last) sum += x;
	for (let h in hops) delete h.raw;

	return {
		state: reached ? 'Complete' : 'Error_MaxHopCountExceeded',
		response: length(last) ? rnd(sum / length(last)) : 0,
		hops
	};
}

/* ------------------------------------------------------------ fibre health
 *
 * sys.optical(): cortex.gpon status (package g2425g-gpon), or null when
 * the router has no GPON stack; then nothing is modelled. Reported under
 * the names the stock firmware has (its datamodel.xml):
 *   InternetGatewayDevice.X_ALU_OntOpticalParam.*     strings, Nokia's own
 *     (here dBm, degrees C, V and mA with two decimals)
 *   InternetGatewayDevice.WANDevice.1.X_CT-COM_GponInterfaceConfig.*
 *     integers in the China Telecom/SFF-8472 units: power 0.1 uW,
 *     temperature 1/256 C, supply 100 uV, bias 2 uA
 * and TR-181 Device.Optical.Interface.1.* (levels in 0.001 dBm).
 */
function dbm_of_uw(uw) {
	/* 1000.0: ucode divides two integers as integers (1742 / 1000 == 1) */
	return (uw != null && uw > 0) ? 10 * log(uw / 1000.0) / log(10) : null;
}

export function optical_values(o) {
	if (!o) return null;

	let tx_uw = o.onu?.tx_power_uw;
	let st = o.onu_state;

	return {
		up: st == 'O5',
		los: o.los == true || o.phy?.los == true,
		running: o.sync != 'not-running' || o.onu != null,
		/* cortex.gpon's rx_power_uw is a whole number (4 for 4.49 uW); the
		 * dBm value keeps the precision */
		rx_dbm: o.rx_power_dbm, rx_uw: o.rx_power_dbm != null ? 1000 * pow(10, o.rx_power_dbm / 10.0) : o.rx_power_uw,
		tx_dbm: dbm_of_uw(tx_uw), tx_uw,
		temp_c: o.temperature_c, volt_v: o.voltage_v,
		bias_ua: o.onu?.bias_ua
	};
}

function fmt2(x) {
	return x == null ? '' : sprintf('%.2f', x);
}

function optical_params(R, sys, v1) {
	let o = {};
	let cache = null;
	let V = () => (cache ??= (optical_values(sys.optical?.()) ?? {}));

	if (!sys.optical?.()) return o;

	if (v1) {
		let A = `${R}X_ALU_OntOpticalParam.`;
		let C = `${R}WANDevice.1.X_CT-COM_GponInterfaceConfig.`;
		let ct = () => { let v = V(); return !v.running ? 'Disabled' : v.up ? 'Up' : v.los ? 'NoSignal' : 'Initializing'; };
		let ri = (x, k) => x == null ? '0' : '' + rnd(x * k);

		o[`${A}Enable`] = ro(T_BOOL, '1');
		o[`${A}Status`] = ro_fn(T_STR, () => V().up ? 'Up' : 'Down');
		o[`${A}TXPower`] = ro_fn(T_STR, () => fmt2(V().tx_dbm));
		o[`${A}RXPower`] = ro_fn(T_STR, () => fmt2(V().rx_dbm));
		o[`${A}TransceiverTemperature`] = ro_fn(T_STR, () => fmt2(V().temp_c));
		o[`${A}SupplyVottage`] = ro_fn(T_STR, () => fmt2(V().volt_v));
		o[`${A}BiasCurrent`] = ro_fn(T_STR, () => fmt2(V().bias_ua == null ? null : V().bias_ua / 1000.0));
		o[`${A}RXPowerLower`] = ro(T_STR, '-27.00');
		o[`${A}RXPowerUpper`] = ro(T_STR, '-8.00');
		o[`${A}LowerTransmitPowerThreshold`] = ro(T_STR, '0.50');
		o[`${A}UpperTransmitPowerThreshold`] = ro(T_STR, '5.00');

		o[`${C}Enable`] = ro(T_BOOL, '1');
		o[`${C}Status`] = ro_fn(T_STR, ct);
		o[`${C}TXPower`] = ro_fn(T_INT, () => ri(V().tx_uw, 10));
		o[`${C}RXPower`] = ro_fn(T_INT, () => ri(V().rx_uw, 10));
		o[`${C}TransceiverTemperature`] = ro_fn(T_INT, () => ri(V().temp_c, 256));
		o[`${C}SupplyVottage`] = ro_fn(T_INT, () => ri(V().volt_v, 10000));
		o[`${C}BiasCurrent`] = ro_fn(T_INT, () => ri(V().bias_ua, 0.5));
		o[`${C}RXPowerLower`] = ro(T_INT, '-25');
		o[`${C}RXPowerUpper`] = ro(T_INT, '-5');
	}
	else {
		let I = `${R}Optical.Interface.1.`;
		/* 0.001 dBm, in steps of 0.002 (int16 x 2) */
		let lvl = (x) => x == null ? '0' : '' + (rnd(x * 500) * 2);

		o[`${R}Optical.InterfaceNumberOfEntries`] = ro(T_UINT, 1);
		o[`${I}Enable`] = ro(T_BOOL, '1');
		o[`${I}Status`] = ro_fn(T_STR, () => !V().running ? 'Down' : V().up ? 'Up' : 'LowerLayerDown');
		o[`${I}Name`] = ro(T_STR, 'gpon0');
		o[`${I}Upstream`] = ro(T_BOOL, '1');
		o[`${I}OpticalSignalLevel`] = ro_fn(T_INT, () => lvl(V().rx_dbm));
		o[`${I}TransmitOpticalLevel`] = ro_fn(T_INT, () => lvl(V().tx_dbm));
		o[`${I}LowerOpticalThreshold`] = ro(T_INT, '-27000');
		o[`${I}UpperOpticalThreshold`] = ro(T_INT, '-8000');
		o[`${I}LowerTransmitPowerThreshold`] = ro(T_INT, '500');
		o[`${I}UpperTransmitPowerThreshold`] = ro(T_INT, '5000');
	}

	return o;
}

function instances(store) {
	let out = [];

	for (let name, a in store.accounts())
		push(out, [ +(a.instance ?? 0), name ]);

	return sort(filter(out, (x) => x[0] > 0), (a, b) => a[0] - b[0]);
}

/*
 * model(sys) -> { params: { name: desc }, tables: { prefix: desc }, objects: [names] }
 *   desc: { type, get(), set(v)?, secret?, mgmt?, soft? }
 *   tables: multi-instance tables AddObject/DeleteObject may use
 */
export function model(sys) {
	let dm = sys.datamodel ?? voice.CWMP_DEFAULTS.datamodel;
	let v1 = (dm != 'device');
	let R = root_of(dm);
	let V = `${R}Services.VoiceService.1.`;
	let st = sys.store;
	let p = {};
	let tables = {};
	let inst = instances(st);
	let caps = `${V}Capabilities.`;

	if (v1)
		p[`${R}DeviceSummary`] = ro(T_STR, 'InternetGatewayDevice:1.4[](Baseline:2), VoiceService:1.0[1](Endpoint:1, SIPEndpoint:1)');
	else
		p[`${R}RootDataModelVersion`] = ro(T_STR, '2.12');

	p = { ...p, ...devinfo_params(R, sys, v1), ...mgmt_params(R, sys), ...wan_params(R, sys) };

	p[`${R}Services.VoiceServiceNumberOfEntries`] = ro(T_UINT, 1);
	p[`${caps}MaxLineCount`] = ro(T_UINT, voice.MAX_ACCOUNTS);
	p[`${caps}SignalingProtocols`] = ro(T_STR, 'SIP');
	p[`${caps}Regions`] = ro(T_STR, join(',', map(filter(voice.REGIONS, (r) => !exists(voice.REGION_ALIASES, r)), voice.region_to_iso)));
	p[`${caps}X_G2425G_Codecs`] = ro(T_STR, codecs_to_tr(keys(voice.CODECS)));

	if (v1) {
		p[`${caps}MaxProfileCount`] = ro(T_UINT, voice.MAX_ACCOUNTS);
		p[`${caps}DTMFMethods`] = ro(T_STR, 'InBand,RFC2833,SIPInfo');
		p[`${V}VoiceProfileNumberOfEntries`] = ro(T_UINT, length(inst));
		tables[`${V}VoiceProfile.`] = { kind: 'account' };

		for (let x in inst) {
			let n = x[1];
			let VP = `${V}VoiceProfile.${x[0]}.`;
			let L = `${VP}Line.1.`;

			p[`${VP}Enable`] = enable_param(st, n, true);
			p[`${VP}Region`] = region_param(sys);
			p[`${VP}DTMFMethod`] = dtmf_param(st, n, DTMF_V1);
			p[`${VP}NumberOfLines`] = ro(T_UINT, 1);
			p[`${VP}X_G2425G_Codecs`] = codecs_param(st, n);
			p[`${VP}SIP.ProxyServer`] = str_param(st, n, 'proxy');
			p[`${VP}SIP.ProxyServerPort`] = port_param(st, n, 'proxy_port');
			p[`${VP}SIP.ProxyServerTransport`] = transport_param(st, n);
			p[`${VP}SIP.RegistrarServer`] = str_param(st, n, 'registrar');
			p[`${VP}SIP.RegistrarServerPort`] = port_param(st, n, 'registrar_port');
			p[`${VP}SIP.RegistrarServerTransport`] = transport_param(st, n);
			p[`${VP}SIP.UserAgentDomain`] = str_param(st, n, 'domain');
			p[`${VP}SIP.OutboundProxy`] = str_param(st, n, 'outbound_proxy');
			p[`${VP}SIP.OutboundProxyPort`] = port_param(st, n, 'outbound_proxy_port');
			p[`${VP}SIP.RegisterExpires`] = expiry_param(st, n);
			p[`${L}Enable`] = enable_param(st, n, true);
			p[`${L}DirectoryNumber`] = uri_param(st, n, false);
			p[`${L}Status`] = reg_status(sys, n, true);
			p[`${L}PhyReferenceList`] = line_ref_param(st, n, true);
			p[`${L}SIP.AuthUserName`] = str_param(st, n, 'auth_user');
			p[`${L}SIP.AuthPassword`] = secret_param(st, n, 'password');
			p[`${L}SIP.URI`] = uri_param(st, n, false);
			p[`${L}CallingFeatures.CallerIDName`] = str_param(st, n, 'display_name');
		}
	}
	else {
		let S = `${V}SIP.`;

		p[`${caps}DTMFMethods`] = ro(T_STR, 'InBand,RFC4733,SIPInfo');
		p[`${V}POTS.Region`] = region_param(sys);
		p[`${V}POTS.FXSNumberOfEntries`] = ro(T_UINT, 1);
		p[`${V}POTS.FXS.1.Name`] = ro(T_STR, voice.DEFAULT_LINE);
		p[`${S}ClientNumberOfEntries`] = ro(T_UINT, length(inst));
		p[`${S}NetworkNumberOfEntries`] = ro(T_UINT, length(inst));
		p[`${V}VoIPProfileNumberOfEntries`] = ro(T_UINT, length(inst));
		p[`${V}CallControl.LineNumberOfEntries`] = ro(T_UINT, length(inst));
		tables[`${S}Client.`] = { kind: 'account' };

		for (let x in inst) {
			let n = x[1], i = x[0];
			let N = `${S}Network.${i}.`, C = `${S}Client.${i}.`;
			let VP = `${V}VoIPProfile.${i}.`, CL = `${V}CallControl.Line.${i}.`;

			p[`${N}Enable`] = enable_param(st, n, false);
			p[`${N}ProxyServer`] = str_param(st, n, 'proxy');
			p[`${N}ProxyServerPort`] = port_param(st, n, 'proxy_port');
			p[`${N}ProxyServerTransport`] = transport_param(st, n);
			p[`${N}RegistrarServer`] = str_param(st, n, 'registrar');
			p[`${N}RegistrarServerPort`] = port_param(st, n, 'registrar_port');
			p[`${N}RegistrarServerTransport`] = transport_param(st, n);
			p[`${N}UserAgentDomain`] = str_param(st, n, 'domain');
			p[`${N}OutboundProxy`] = str_param(st, n, 'outbound_proxy');
			p[`${N}OutboundProxyPort`] = port_param(st, n, 'outbound_proxy_port');
			p[`${N}RegisterExpires`] = expiry_param(st, n);
			p[`${N}VoIPProfile`] = ro(T_STR, `${VP}`);
			p[`${N}X_G2425G_Codecs`] = codecs_param(st, n);
			p[`${C}Enable`] = enable_param(st, n, false);
			p[`${C}Status`] = reg_status(sys, n, false);
			p[`${C}AuthUserName`] = str_param(st, n, 'auth_user');
			p[`${C}AuthPassword`] = secret_param(st, n, 'password');
			p[`${C}RegisterURI`] = uri_param(st, n, true);
			p[`${C}Network`] = ro(T_STR, `${N}`);
			p[`${C}X_G2425G_DisplayName`] = str_param(st, n, 'display_name');
			p[`${C}X_G2425G_Line`] = line_ref_param(st, n, false);
			p[`${VP}DTMFMethod`] = dtmf_param(st, n, DTMF_V2);
			p[`${CL}Enable`] = enable_param(st, n, false);
			p[`${CL}DirectoryNumber`] = uri_param(st, n, false);
			p[`${CL}Provider`] = ro(T_STR, `${C}`);
			p[`${CL}Status`] = reg_status(sys, n, false);
		}
	}

	/* diagnostics the ACS may run (any mode that lets it write them) and
	 * the fibre's health, read-only */
	p = { ...p, ...diag_params(R, sys, v1), ...optical_params(R, sys, v1) };

	/* provision: the OpenWrt settings "Apply all ISP-pushed settings"
	 * opens, then what the ACS pushed and was not applied (read back as
	 * it was set, passwords empty), so its read-after-write checks pass */
	if (sys.mode == 'provision') {
		if (sys.apply_all)
			p = { ...p, ...wifi_params(R, sys, v1), ...time_params(R, sys) };

		for (let n, val in sys.shadow?.() ?? {})
			if (!p[n]) p[n] = { ...ro(T_STR, val), shadow: true };
	}

	/* object paths (every prefix of every parameter) */
	let objs = {};

	for (let name in keys(p)) {
		let parts = split(name, '.');

		for (let i = 1; i < length(parts); i++)
			objs[join('.', slice(parts, 0, i)) + '.'] = true;
	}

	for (let t in keys(tables))
		objs[t] = true;

	return { params: p, tables, objects: objs, root: R };
}

/* ----------------------------------------------------------- operations */

function writable(desc, sys) {
	if (!desc.set) return false;
	if (!desc.mgmt) return true;
	/* provision honours the ACS's own access (ManagementServer.*) */
	if (sys.mode in [ 'full', 'provision' ]) return true;
	return (desc.soft && sys.voice_only_mgmt) ? true : false;
}

/* GetParameterValues: [ [name, value, type] ] or fault. o.unknown_empty
 * (provision mode, main.unknown_empty: a preset's ACS, set_acs_preset):
 * a name under the root we do not model reads as an empty string and an
 * unknown object as empty, as the box the router stands in for answers */
export function get_values(m, path, o) {
	let out = [];
	let lenient = !!o?.unknown_empty && substr(path, 0, length(m.root)) == m.root;

	if (path == '' || substr(path, -1) == '.') {
		if (path != '' && !m.objects[path]) return lenient ? { values: [] } : { fault: '9005' };

		for (let n in sort(keys(m.params)))
			if (path == '' || substr(n, 0, length(path)) == path)
				push(out, [ n, m.params[n].get(), m.params[n].type ]);

		return { values: out };
	}

	let d = m.params[path];

	if (!d && lenient) return { values: [ [ path, '', T_STR ] ] };

	return d ? { values: [ [ path, d.get(), d.type ] ] } : { fault: '9005' };
}

/* account behind a table instance path "<table>.<i>.", or null */
function instance_account(m, path, sys) {
	for (let t in keys(m.tables)) {
		if (substr(path, 0, length(t)) != t) continue;

		let mm = match(substr(path, length(t)), /^([0-9]+)\.$/);

		if (!mm) continue;

		for (let x in instances(sys.store))
			if (x[0] == +mm[1]) return x[1];
	}

	return null;
}

/* GetParameterNames: an instance is writable when the ACS may delete it */
function deletable(m, path, sys) {
	let name = instance_account(m, path, sys);

	return name != null && (sys.store.account(name)?.source ?? 'manual') != 'manual';
}

/* GetParameterNames: [ [name, writable] ] or fault */
export function get_names(m, path, next_level, sys) {
	let out = [];
	let nl = (next_level in [ '1', 'true', true ]);

	if (path == '') path = '';
	else if (substr(path, -1) != '.') {
		let d = m.params[path];

		if (!d) return { fault: '9005' };
		if (nl) return { fault: '9003' };
		return { names: [ [ path, writable(d, sys) ? '1' : '0' ] ] };
	}
	else if (!m.objects[path])
		return { fault: '9005' };

	let depth = length(split(path, '.'));
	let seen = {};

	if (path == '') {
		push(out, [ m.root, '0' ]);
		if (nl) return { names: out };
	}

	for (let o in sort(keys(m.objects))) {
		if (o == path || substr(o, 0, length(path)) != path) continue;
		if (nl && length(split(o, '.')) != depth + 1) continue;
		if (!seen[o]) {
			seen[o] = true;
			push(out, [ o, (m.tables[o] || deletable(m, o, sys)) ? '1' : '0' ]);
		}
	}

	for (let n in sort(keys(m.params))) {
		if (substr(n, 0, length(path)) != path) continue;
		if (nl && length(split(n, '.')) != depth) continue;
		push(out, [ n, writable(m.params[n], sys) ? '1' : '0' ]);
	}

	return { names: out };
}

/* SetParameterValues (one parameter): fault code or null */
export function set_value(m, name, value, sys) {
	let d = m.params[name];

	if (!d) return '9005';
	if (!writable(d, sys)) return '9008';

	return d.set(value);
}

/* AddObject on a voice table: { instance } or { fault } */
export function add_object(m, path, sys) {
	let t = m.tables[path];

	if (!t) return { fault: m.objects[path] ? '9005' : '9005' };

	let accs = sys.store.accounts();

	if (length(keys(accs)) >= voice.MAX_ACCOUNT_SECTIONS)
		return { fault: '9004' };

	let max = 0, name = null;

	for (let n, a in accs)
		if (+(a.instance ?? 0) > max) max = +a.instance;

	for (let i = 0; i < 10 && !name; i++)
		if (!accs[`sip${i}`]) name = `sip${i}`;

	if (!name) return { fault: '9004' };

	/* the account defaults, written out (the web UI shows what the ACS
	 * created); disabled until the ACS enables it, on the phone port */
	let d = ACC_DEFAULT;

	sys.store.add_account(name, {
		enabled: '0', instance: '' + (max + 1), source: 'tr069',
		transport: d.transport, expiry: d.expiry, codec: [ ...d.codec ],
		dtmf_mode: d.dtmf_mode, line: voice.DEFAULT_LINE
	});

	return { instance: '' + (max + 1), account: name };
}

/* DeleteObject "<table>.<i>.": null or fault */
export function delete_object(m, path, sys) {
	for (let t in keys(m.tables)) {
		let mm = match(path, regexp('^' + replace(t, /\./g, '\\.') + '([0-9]+)\\.$'));

		if (!mm) continue;

		for (let x in instances(sys.store)) {
			if (x[0] != +mm[1]) continue;

			let acc = sys.store.account(x[1]);

			/* an account the user created by hand is not the ACS's to delete */
			if ((acc.source ?? 'manual') == 'manual') return '9001';

			sys.store.del_account(x[1]);
			return null;
		}

		return '9005';
	}

	return '9005';
}

/* Inform ParameterList */
export function inform_params(m) {
	let R = m.root;
	let list = [
		`${R}DeviceInfo.HardwareVersion`, `${R}DeviceInfo.SoftwareVersion`,
		`${R}DeviceInfo.ProvisioningCode`, `${R}ManagementServer.ConnectionRequestURL`,
		`${R}ManagementServer.ParameterKey`
	];

	unshift(list, R == 'Device.' ? 'Device.RootDataModelVersion' : 'InternetGatewayDevice.DeviceSummary');
	if (R != 'Device.') push(list, `${R}DeviceInfo.SpecVersion`);
	/* TR-098: the default connection's external address is a forced
	 * Inform parameter */
	for (let k in [ 'WANPPPConnection', 'WANIPConnection' ])
		push(list, `${R}WANDevice.1.WANConnectionDevice.1.${k}.1.ExternalIPAddress`);

	return map(filter(list, (n) => m.params[n]), (n) => [ n, m.params[n].get(), m.params[n].type ]);
}

/* the voice account sections a list of parameter names touches */
export function accounts_touched(m, names, sys) {
	let out = {};

	for (let x in instances(sys.store))
		for (let n in names)
			if (match(n, regexp(`\\.(VoiceProfile|Client|Network|VoIPProfile|Line)\\.${x[0]}\\.`)))
				out[x[1]] = true;

	return keys(out);
}

/* ------------------------------------------------- provisioning filter */

/*
 * The "provision" mode: from everything the ISP's ACS pushes, this router
 * takes only
 *   voice  Services.VoiceService. (the SIP accounts, g2425g-voice)
 *   wan    the WAN connection: PPPoE user/password or DHCP/static IPoE,
 *          VLAN ID and 802.1p priority (WANDevice. on IGD; PPP.Interface,
 *          Ethernet.VLANTermination, IP.Interface.IPv4Address on Device)
 *   iptv   the IPTV/multicast VLAN, IGMP proxy and snooping
 *   diagnostics  IPPing / TraceRoute: run for real, results reported
 * Every other parameter is recorded (cwmp-dm.uc keeps a log and a summary)
 * and answered as accepted, but not applied. This includes
 *   mgmt   ManagementServer.* (ACS URL and login, periodic inform,
 *          connection request login): the ACS is told the write succeeded,
 *          but the router keeps its own ACS URL, inform schedule and
 *          connection-request credentials -- the ISP cannot re-credential
 *          or redirect it (accept but don't apply).
 * and Wi-Fi, the web UI and user passwords, firewall, LAN...
 * main.keep_wan=1 (a provider preset) records the WAN parameters instead.
 * main.apply_all=1 also applies the other parameters that map onto OpenWrt
 * (ManagementServer, ProvisioningCode, Wi-Fi, NTP); the rest stays recorded
 * even then.
 */
export const WANTED = [ 'voice', 'wan', 'iptv', 'diagnostics' ];

/* provision: the ACS's own way back in is applied too, the credentials of
 * its connection requests. An ISP's backend sends a new customer's login
 * through a connection request to the serial number's ONT (Tata Play:
 * the ACS sets these at the first session, then asks with them). The rest
 * of ManagementServer stays recorded. */
export function provision_mgmt(name) {
	return match(name, /^(InternetGatewayDevice|Device)\.ManagementServer\.ConnectionRequest(Username|Password)$/) != null;
}

/* [ category, pattern ], first match wins. Wi-Fi comes before IPTV
 * (WLAN multicast rates are no IPTV setting), firewall and remote access
 * before WAN (port mappings and WAN access live under the WAN tree). */
const CAT_RULES = [
	[ 'wifi', /\.WLANConfiguration\.|^Device\.WiFi\./ ],
	[ 'iptv', /IGMP|Igmp|igmp|MLD|Mld|[Mm]ulticast|[Mm][Cc]ast|IPTV|Iptv|\.Layer2Bridging\.|^Device\.Bridging\./ ],
	[ 'firewall', /PortMapping|PortTrigger|WanAccessCfg|Firewall|DMZ|IPFilter|MACFilter|URLFilter|_ACL\./ ],
	[ 'ddns', /DDNS/ ],
	[ 'wan', /^InternetGatewayDevice\.WANDevice\.|^Device\.(PPP|Ethernet\.VLANTermination|Ethernet\.Link|IP\.Interface|DHCPv4\.Client|DHCPv6\.Client|Optical|NAT\.InterfaceSetting)\./ ],
	[ 'mgmt', /\.ManagementServer\./ ],
	[ 'security', /LANConfigSecurity|UserInterface|WebAccount|\.Users\.|_Telnet|_SSH/ ],
	[ 'lan', /\.LANDevice\.|^Device\.(DHCPv4\.Server|DHCPv6\.Server|Hosts|Ethernet\.Interface|DNS)\./ ],
	[ 'routing', /\.Layer3Forwarding\.|^Device\.Routing\./ ],
	[ 'qos', /\.QueueManagement\.|^Device\.QoS\./ ],
	[ 'time', /\.Time\./ ],
	[ 'diagnostics', /Diagnostics/ ],
	[ 'device', /\.DeviceInfo\./ ]
];

/* dm: the device's root; the voice service is recognised under either */
export function classify(name, dm) {
	for (let d in voice.CWMP_DATAMODELS)
		if (in_voice(name, d))
			return 'voice';

	for (let r in CAT_RULES)
		if (match(name, r[1]))
			return r[0];

	return 'other';
}

/* never shown or logged with a value */
export function is_secret(name) {
	return match(name, /(Password|Passphrase|PreSharedKey|WEPKey|WPAKey|Secret|PSK)/i) != null ||
		match(name, /\.(Key|PIN|X_[^.]*_Key)$/) != null;
}

const CONN_FIELDS = [
	[ 'enable', /^Enable$/ ],
	[ 'conn_type', /^ConnectionType$/ ],
	[ 'username', /^Username$/ ],
	[ 'password', /^Password$/ ],
	[ 'addressing', /^AddressingType$/ ],
	[ 'ipaddr', /^(ExternalIPAddress|IPAddress)$/ ],
	[ 'netmask', /^SubnetMask$/ ],
	[ 'gateway', /^DefaultGateway$/ ],
	[ 'dns', /^DNSServers$/ ],
	[ 'mtu', /^Max(MRU|MTU)Size$/ ],
	[ 'nat', /^NATEnabled$/ ],
	[ 'name', /^Name$/ ],
	[ 'vlan', /^X_.+_(VlanMuxID|VLANID|VlanID|VLANIDMark|VLAN|Vlan)$/ ],
	[ 'prio', /^X_.+_(VlanMux8021p|8021p|802_1p|802-1pMark|802_1pMark|8021pMark|Priority|VLANPriority|Mark802_1p)$/ ],
	[ 'services', /^X_.+_(ServiceList|ConnectionService|ServiceType)$/ ],
	[ 'mvlan', /^X_.+_(MulticastVlan|McastVlan|MulticastVLAN|MulticastVLANID)$/ ],
	[ 'igmp', /^X_.+_(IGMPEnabled|IGMPEnable|IGMPProxyEnable|IGMPProxy)$/ ]
];

const CDEV_FIELDS = [
	[ 'vlan', /^(X_.+_)?(VLANIDMark|VLANID|VlanID|VLAN)$/ ],
	[ 'prio', /^(X_.+_|P_)?(802-1pMark|802_1pMark|8021pMark|Mark802_1p|802_1p|8021p)$/ ]
];

function field_of(table, leaf) {
	for (let f in table)
		if (match(leaf, f[1]))
			return f[0];

	return null;
}

/* IPTV settings outside a WAN connection object */
function iptv_field(name) {
	let leaf = match(name, /([^.]+)$/)?.[1] ?? '';

	if (match(name, /MLD|Mld/)) return null;
	if (match(name, /Snooping/) && match(leaf, /(Enable|Mode)$/)) return 'snooping';
	if (match(leaf, /(IgmpMcVlan|MulticastVlan|McastVlan|MulticastVLAN|MulticastVLANID|MulticastVlanEnable)$/))
		return match(leaf, /Enable$/) ? null : 'mvlan';
	if (match(leaf, /^(X_.+_)?(IGMPEnable|IGMPEnabled|IgmpMulticastSwitch|ProxyEnable|IGMPProxyEnable|Enable)$/) && match(name, /IGMP|Igmp|IPTV/))
		return 'igmp';
	return null;
}

/*
 * isp_parse(name) -> where a WAN/IPTV parameter is kept, or null (no
 * OpenWrt mapping):
 *   { scope: 'conn', key, kind: 'ppp'|'ip', cdev, path, field }  one ISP
 *     WAN connection (IGD WANPPPConnection/WANIPConnection, Device
 *     PPP.Interface / IP.Interface)
 *   { scope: 'cdev', key, field }  a WANConnectionDevice link config or a
 *     Device VLANTermination: the VLAN/priority of its connections
 *   { scope: 'iptv', key: 'isp_iptv', field }
 * Device root: VLANTermination.i is taken as the VLAN of PPP.Interface.i
 * and IP.Interface.i (LowerLayers is not followed).
 */
export function isp_parse(name) {
	let m = match(name, /^InternetGatewayDevice\.WANDevice\.([0-9]+)\.WANConnectionDevice\.([0-9]+)\.(WANPPPConnection|WANIPConnection)\.([0-9]+)\.([^.]+)$/);

	if (m) {
		let kind = m[3] == 'WANPPPConnection' ? 'ppp' : 'ip';
		let f = field_of(CONN_FIELDS, m[5]);

		if (f == 'username' && kind != 'ppp') f = null;

		return f ? {
			scope: 'conn', key: `igd_${m[1]}_${m[2]}_${kind}_${m[4]}`, kind, cdev: `igd_${m[1]}_${m[2]}`,
			path: `InternetGatewayDevice.WANDevice.${m[1]}.WANConnectionDevice.${m[2]}.${m[3]}.${m[4]}.`, field: f
		} : null;
	}

	m = match(name, /^InternetGatewayDevice\.WANDevice\.([0-9]+)\.WANConnectionDevice\.([0-9]+)\.([A-Za-z0-9_-]*LinkConfig)\.([^.]+)$/);
	if (m) {
		let f = field_of(CDEV_FIELDS, m[4]);

		return f ? { scope: 'cdev', key: `igd_${m[1]}_${m[2]}`, field: f } : null;
	}

	m = match(name, /^Device\.PPP\.Interface\.([0-9]+)\.(Enable|Username|Password)$/);
	if (m)
		return { scope: 'conn', key: `dev_${m[1]}_ppp`, kind: 'ppp', cdev: `dev_${m[1]}`, path: `Device.PPP.Interface.${m[1]}.`, field: lc(m[2]) };

	m = match(name, /^Device\.IP\.Interface\.([0-9]+)\.IPv4Address\.[0-9]+\.(AddressingType|IPAddress|SubnetMask)$/);
	if (m)
		return { scope: 'conn', key: `dev_${m[1]}_ip`, kind: 'ip', cdev: `dev_${m[1]}`, path: `Device.IP.Interface.${m[1]}.`, field: field_of(CONN_FIELDS, m[2]) };

	m = match(name, /^Device\.IP\.Interface\.([0-9]+)\.([^.]+)$/);
	if (m && field_of(CONN_FIELDS, m[2]) == 'services')
		return { scope: 'conn', key: `dev_${m[1]}_ip`, kind: 'ip', cdev: `dev_${m[1]}`, path: `Device.IP.Interface.${m[1]}.`, field: 'services' };

	m = match(name, /^Device\.Ethernet\.VLANTermination\.([0-9]+)\.([^.]+)$/);
	if (m) {
		let f = field_of(CDEV_FIELDS, m[2]);

		return f ? { scope: 'cdev', key: `dev_${m[1]}`, field: f } : null;
	}

	let f = iptv_field(name);

	return f ? { scope: 'iptv', key: 'isp_iptv', field: f } : null;
}

function v4(v) {
	let m = match(v ?? '', /^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$/);

	return m && +m[1] < 256 && +m[2] < 256 && +m[3] < 256 && +m[4] < 256;
}

/* the VLAN IDs a pushed WAN/IPTV VLAN may have (IEEE 802.1Q) and the
 * WAN MTU bounds (IPv4 minimum, jumbo maximum) */
export const VLAN_ID = { min: 1, max: 4094 };
export const WAN_MTU = { min: 576, max: 9000 };

/* a pushed WAN/IPTV value, normalised for UCI ('' clears), or null */
export function isp_value(field, v) {
	v = trim('' + (v ?? ''));

	switch (field) {
	case 'enable': case 'nat': case 'igmp': case 'snooping':
		if (field == 'snooping' && match(v, /^[A-Za-z]+$/) && !(lc(v) in [ 'true', 'false' ]))
			return lc(v) in [ 'disabled', 'disable', 'off' ] ? '0' : '1';
		return parse_bool(v);
	case 'conn_type':
		return match(v, /^[A-Za-z_]{0,32}$/) ? v : null;
	case 'username': case 'password': case 'name':
		return (length(v) <= 128 && match(v, /^[\x20-\x7e]*$/)) ? v : null;
	case 'addressing':
		if (lc(v) == 'dhcp') return 'dhcp';
		if (lc(v) == 'static') return 'static';
		return null;
	case 'ipaddr': case 'netmask': case 'gateway':
		return (v == '' || v4(v)) ? v : null;
	case 'dns': {
		let l = filter(split(v, /[ ,]+/), (x) => x != '');

		return (length(l) <= 4 && length(filter(l, (x) => !v4(x))) == 0) ? join(' ', l) : null;
	}
	case 'mtu': {
		/* 0 clears it; the web UI's WAN editor has the same bounds
		 * (luci-cortex cortex/set.js) */
		let n = parse_uint(v, 0, WAN_MTU.max);

		return n == null ? null : (n == 0 ? '' : (n >= WAN_MTU.min ? '' + n : null));
	}
	case 'vlan': case 'mvlan': {
		if (!match(v, /^-?[0-9]{1,5}$/)) return null;

		let n = +v;

		/* -1, 0 (priority tagged) and 4095 mean untagged */
		return (n >= VLAN_ID.min && n <= VLAN_ID.max) ? '' + n : ((n >= -1 && n <= VLAN_ID.max + 1) ? '' : null);
	}
	case 'prio': {
		if (!match(v, /^-?[0-9]{1,2}$/)) return null;

		let n = +v;

		return (n >= 0 && n <= 7) ? '' + n : (n == -1 ? '' : null);
	}
	case 'services':
		return match(v, /^[A-Za-z0-9_, -]{0,96}$/) ? uc(v) : null;
	}

	return null;
}

/*
 * provision_set(m, name, value, sys) -> { name, cat, secret, action, reason }
 *   action: applied   taken (WAN/IPTV: stored, applied at the end of the session)
 *           recorded  not one of the wanted categories: nothing changed
 *           ignored   wanted, but nothing in OpenWrt to map it onto
 *           kept      a voice field the user set by hand keeps its value
 *           invalid   the value is not valid: nothing changed
 * Never a fault: the ACS always gets a success response.
 */
export function provision_set(m, name, value, sys) {
	let cat = classify(name, sys.datamodel ?? voice.CWMP_DEFAULTS.datamodel);
	let r = { name, cat, secret: is_secret(name) };

	if (!(cat in WANTED) && !sys.apply_all && !provision_mgmt(name))
		return { ...r, action: 'recorded' };
	/* main.keep_wan (a preset's ACS: the WAN was set up for this router,
	 * the ACS's WAN is the replaced box's): recorded, never applied */
	if (cat == 'wan' && sys.keep_wan)
		return { ...r, action: 'recorded', reason: 'the WAN is kept as set on this router' };

	if (cat in [ 'wan', 'iptv' ]) {
		let p = isp_parse(name);

		if (!p) return { ...r, action: 'ignored', reason: 'no OpenWrt setting for this parameter' };

		let v = isp_value(p.field, value);

		if (v == null) return { ...r, action: 'invalid', reason: 'value not valid' };

		sys.store.isp_set(p, v);
		return { ...r, action: 'applied', field: p.field };
	}

	let d = m.params[name];

	if (!d || !d.set) return { ...r, action: 'ignored', reason: d && !d.shadow ? 'read-only' : 'no OpenWrt setting for this parameter' };
	if (!writable(d, sys)) return { ...r, action: 'ignored', reason: 'not writable' };

	let f = d.set(value);

	if (f == '9008') return { ...r, action: 'kept', reason: 'set by hand on this router' };
	if (f) return { ...r, action: 'invalid', reason: `fault ${f}` };

	return { ...r, action: 'applied' };
}

/* the next instance number of table path for an AddObject we only record:
 * one above every instance seen under it (names) and the last one handed out */
export function next_instance(path, names, last) {
	let max = +(last ?? 0);
	let re = regexp('^' + replace(path, /([.\[\]()*+?^$|\\])/g, '\\$1') + '([0-9]+)\\.');

	for (let n in names ?? []) {
		let mm = match(n, re);

		if (mm && +mm[1] > max) max = +mm[1];
	}

	return max + 1;
}

/* the WAN tables an ACS adds connections to (instance recorded, the
 * connection itself appears with its first SetParameterValues) */
export function is_wan_table(path) {
	return match(path, /^InternetGatewayDevice\.WANDevice\.[0-9]+\.WANConnectionDevice\.([0-9]+\.(WANPPPConnection|WANIPConnection)\.)?$/) != null ||
		match(path, /^Device\.(PPP\.Interface|IP\.Interface|Ethernet\.VLANTermination)\.$/) != null;
}

/* the stored ISP sections a DeleteObject of path removes */
export function isp_delete_keys(path, keys) {
	let m = match(path, /^InternetGatewayDevice\.WANDevice\.([0-9]+)\.WANConnectionDevice\.([0-9]+)\.((WANPPPConnection|WANIPConnection)\.([0-9]+)\.)?$/);

	if (m && m[3])
		return filter(keys, (k) => k == `igd_${m[1]}_${m[2]}_${m[4] == 'WANPPPConnection' ? 'ppp' : 'ip'}_${m[5]}`);
	if (m)
		return filter(keys, (k) => k == `igd_${m[1]}_${m[2]}` || substr(k, 0, length(`igd_${m[1]}_${m[2]}_`)) == `igd_${m[1]}_${m[2]}_`);

	m = match(path, /^Device\.(PPP|IP)\.Interface\.([0-9]+)\.$/);
	if (m)
		return filter(keys, (k) => k == `dev_${m[2]}_${lc(m[1]) == 'ppp' ? 'ppp' : 'ip'}`);

	m = match(path, /^Device\.Ethernet\.VLANTermination\.([0-9]+)\.$/);
	if (m)
		return filter(keys, (k) => k == `dev_${m[1]}`);

	return [];
}

function svc_list(c) {
	return filter(split(uc(c?.services ?? ''), /[^A-Z0-9]+/), (x) => x != '');
}

function bridged(c) {
	return match(c?.conn_type ?? '', /Bridged/) != null;
}

/* The router's network as the ISP's settings are applied to it (the
 * ucode readers: this module, the data model and g2425g-omci's
 * omci-apply; shell scripts and C keep their own copy, the names being
 * fixed by the kernel driver and OpenWrt):
 *   PON         the fibre port's netdev (gpon-onu's alloc_netdev)
 *   WAN_ZONE    the firewall zone of the Internet connection (fw4's)
 *   LAN_BRIDGE  the LAN bridge a default OpenWrt config has
 *   OLT_IMAGE_DIR  where omcid keeps the configuration images the OLT
 *               sent (OLT_IMAGE_RE: image<n>, RAM: an ISP's
 *               pre-configuration file); g2425g-cwmp's init looks there
 *               before preconfig_dir() (files/cwmp-paths.sh) */
export const PON = 'pon0';
export const WAN_ZONE = 'wan';
export const LAN_BRIDGE = 'br-lan';
export const OLT_IMAGE_DIR = '/var/run/g2425g-omci/config-images';
export const OLT_IMAGE_RE = '^image[0-9]$';

/* network.wan's own record of the device the ISP's settings (TR-069, the
 * pre-configuration file, OMCI: plan_isp) last put there. A WAN VLAN that
 * differs from it was chosen by the owner (Settings > Internet, the setup
 * wizard) and is kept: the ISP's settings fill a VLAN in only while the
 * WAN has none, or change one they set themselves (issue #75: a VLAN set
 * by hand went back to none at every boot). netifd ignores the option. */
export const WAN_ISP_DEVICE = 'g2425g_isp_device';

/* the persistent pre-configuration files: the copy kept of the OLT's
 * (from-olt) and any the owner placed (root: a test sandbox, else '') */
export function preconfig_dir(root) {
	return `${voice.cwmp_paths(root).etc}/preconfig`;
}

/* the base port of network.wan (w: its section): eth0, pon0, ... (its
 * VLAN device's base), or null for none or an alias (@...) */
export function wan_port(w) {
	return (w?.device && !match(w.device, /^@/)) ? split(w.device, '.')[0] : null;
}

/*
 * The port the ISP's settings (TR-069, the pre-configuration file, OMCI)
 * work on, for network.wan w and the network device sections devs:
 * -> { port, bridge }. port: wan_port(w); for a WAN in bridge mode
 * (voice.wan_bridge()) PON when the bridge has a port on the fibre, else
 * null. Passthrough (voice.wan_passthrough()) counts the same way: its
 * device is the port on the fibre. bridge: the answer of the one that
 * applies (plan_isp leaves network.wan alone then; wan_mode_text() names
 * the mode), or null.
 */
export function isp_port(w, devs) {
	let br = voice.wan_bridge(w, devs) ?? voice.wan_passthrough(w);

	if (!br)
		return { port: wan_port(w), bridge: null };

	return { port: length(filter(br.ports, (p) => split(p, '.')[0] == PON)) ? PON : null, bridge: br };
}

/* the mode of isp_port()'s bridge br in words, for notes and the log:
 * "bridge mode (br-wan)", "passthrough mode (lan1.100)" */
export function wan_mode_text(br) {
	return ('downstream' in br) ? `passthrough mode (${br.downstream ?? 'no LAN port set'})` : `bridge mode (${br.device})`;
}

/* z: a firewall zone section; whether it is the WAN zone */
export function wan_zone(z) {
	return z?.name == WAN_ZONE;
}

/* the bridge of network.lan's device (dev: br-lan, or a VLAN of it such
 * as br-lan.1), LAN_BRIDGE when it names none */
export function lan_bridge(dev) {
	return (type(dev) == 'string' && dev != '') ? split(dev, '.')[0] : LAN_BRIDGE;
}

/*
 * plan_isp(st, ctx) -> what the stored ISP WAN/IPTV settings mean for
 * OpenWrt. Pure; cwmp-dm.uc applies it, writing only what differs.
 *   st:  { conns: { key: section }, cdevs: { key: section }, iptv: section }
 *   ctx: { port: base device of network.wan (eth0, pon0, ...) or null,
 *          wan: network.wan as it is now or null,
 *          used: { device: interface } the devices other interfaces of
 *                network already use (optional),
 *          bridge: isp_port()'s bridge: network.wan is in bridge or
 *                passthrough mode (optional) }
 * -> { network: { sid: { '.type', opt: value|null } }, zone_join: [ iface ],
 *      fw_rules: { sid: {...} }, igmpproxy: { upstream } | null,
 *      snooping: '0'|'1'|null, wan: bool, notes: [ text ] }
 * Roles by ServiceList: the INTERNET connection (or the only unlabelled
 * one) becomes "wan" on the WAN port (VLAN-tagged when it has one; a
 * VLAN the owner set on network.wan is kept, see WAN_ISP_DEVICE), a
 * routed IPTV connection or the multicast VLAN becomes "iptv" (with the
 * IGMP proxy and its firewall rules), a VOIP-only connection on its own
 * VLAN becomes "voip". TR069-only connections are left alone: the router
 * keeps the management link it has.
 * Bridge mode (ctx.bridge, voice.wan_bridge()): a router behind this one
 * dials the Internet connection, so network.wan is never written and
 * multicast on the Internet VLAN is left to that router (it passes the
 * bridge); the voice and IPTV VLANs are still set up here. The bridge's
 * ports count as used by "wan". Passthrough (voice.wan_passthrough()) is
 * the same: this router dials with the owner's login and the router behind
 * it holds the address.
 */
/*
 * A routed IPTV VLAN never takes the default route or the router's DNS:
 * its DHCP server hands out a gateway and DNS servers that only reach the
 * ISP's IPTV network, and with the default metric 0 that route won over
 * the Internet connection (seen live on Tata Play, 2026-12-08).
 */
function side_vlan(device) {
	return { '.type': 'interface', proto: 'dhcp', device, defaultroute: '0', peerdns: '0' };
}

/*
 * The voice VLAN's routing table (netifd ip4table/ip6table): its DHCP
 * routes, the default included, go there, and netifd adds "from <its
 * address> lookup <table>", so SIP and RTP bound to the voice address
 * leave through the voice gateway while everything else keeps the
 * Internet connection's routes. 1000 + VLAN id: never one of the kernel's
 * own tables (253..255).
 */
export function voip_table(vid) {
	return `${1000 + +vid}`;
}

/*
 * The owner's ONU identity override (/etc/config/g2425g-gpon, section
 * identity) as the fibre link uses it, for the Inform's DeviceInfo: an ACS
 * keys the subscriber on the serial the OLT knows. Same rules as omcid
 * (identity.c) and the ONU driver (onu-identity.c): a serial is a 4
 * letter/digit vendor ID + 8 hex digits, a hardware version 1..14
 * letters, digits, '.', '_' or '-'. Anything else is ignored there, so
 * it is ignored here too ('' = none). The OUI (6 hex digits, the
 * replaced unit's base MAC prefix) is TR-069 only: the ACS's device ID is
 * OUI + product class + serial, so a replacement needs all three.
 */
export function onu_override(gid) {
	let s = uc(gid?.serial ?? ''), h = gid?.hw_version ?? '', o = uc(gid?.oui ?? '');

	return {
		serial: match(s, /^[A-Z0-9]{4}[0-9A-F]{8}$/) ? s : '',
		hw_version: match(h, /^[A-Za-z0-9._-]{1,14}$/) ? h : '',
		oui: match(o, /^[0-9A-F]{6}$/) ? o : ''
	};
}

export function plan_isp(st, ctx) {
	let out = { network: {}, zone_join: [], fw_rules: {}, igmpproxy: null, snooping: null, wan: false, notes: [] };
	let note = (t) => push(out.notes, t);
	let conns = st?.conns ?? {};
	let cdevs = st?.cdevs ?? {};
	let iptv = st?.iptv ?? {};
	let port = ctx?.port;
	let label = (k) => conns[k]?.path ?? k;
	let vlan_of = (c) => (c.vlan ?? '') != '' ? c.vlan : (cdevs[c.cdev]?.vlan ?? '');
	let prio_of = (c) => (c.prio ?? '') != '' ? c.prio : (cdevs[c.cdev]?.prio ?? '');
	let dev = (vid) => vid != '' ? `${port}.${vid}` : port;
	let roles = { internet: null, iptv: null, voip: null };
	let plain = [];
	/* a second interface on a device another one already uses (e.g. an
	 * "iptv" the OLT's service made on the voice VLAN) would run two
	 * clients on one link: keep the existing one */
	let br = ctx?.bridge;
	let taken = (sid, d) => {
		let o = (br && d in br.ports) ? 'wan' : ctx?.used?.[d];

		if (o == null || o == sid) return false;
		note(`${d} is already used by interface "${o}": "${sid}" not set up`);
		return true;
	};

	if (iptv.snooping != null)
		out.snooping = iptv.snooping;

	for (let k in sort(keys(conns))) {
		let c = conns[k];
		let sv = svc_list(c);

		if (c.enable == '0') {
			note(`${label(k)}: disabled by the ISP, not applied`);
			continue;
		}

		if ('INTERNET' in sv) {
			if (!roles.internet) roles.internet = k;
			else note(`${label(k)}: a second INTERNET connection, not applied`);
		}
		else if ('IPTV' in sv || ('OTHER' in sv && (c.igmp == '1' || (c.mvlan ?? '') != ''))) {
			if (!roles.iptv) roles.iptv = k;
		}
		else if ('VOIP' in sv) {
			if (!roles.voip) roles.voip = k;
		}
		else if (length(sv))
			note(`${label(k)}: ${join('_', sv)} only, not applied (the router keeps its current management link)`);
		else
			push(plain, k);
	}

	if (!roles.internet && length(plain) == 1)
		roles.internet = plain[0];
	else if (length(plain) > 1)
		note(`${length(plain)} WAN connections without a service list: none applied`);

	if (!port) {
		if (roles.internet || roles.iptv || roles.voip || (iptv.mvlan ?? '') != '')
			note('no WAN port is configured (network.wan): WAN, IPTV and voice VLAN settings recorded, not applied');
		return out;
	}

	/* the Internet connection -> network.wan */
	let ivlan = null;

	if (roles.internet && br) {
		/* bridge mode, passthrough: the VLAN of the port on the fibre is
		 * the Internet one */
		let bp = filter(br.ports, (p) => split(p, '.')[0] == port)[0];
		let bm = match(bp ?? '', /\.([0-9]+)$/);

		ivlan = bm ? bm[1] : vlan_of(conns[roles.internet]);
		note(`${label(roles.internet)}: network.wan is in ${wan_mode_text(br)}: the Internet connection ${'downstream' in br ? 'is passed to' : 'is left to'} the router behind it, not changed`);
	}
	else if (roles.internet) {
		let c = conns[roles.internet];
		let vid = vlan_of(c);
		let cur = ctx?.wan?.device;
		let hand = (wan_port(ctx?.wan) == port && cur != port && cur != dev(vid) && cur != ctx?.wan?.[WAN_ISP_DEVICE])
			? match(cur, /\.([0-9]+)$/) : null;

		/* the owner's VLAN (see WAN_ISP_DEVICE) stays */
		if (hand) {
			note(`${label(roles.internet)}: network.wan keeps VLAN ${hand[1]}, set by hand (the ISP's settings ${vid != '' ? `say VLAN ${vid}` : 'name no VLAN'})`);
			vid = hand[1];
		}

		let w = { '.type': 'interface', device: dev(vid) };

		if (!hand && dev(vid) != cur)
			w[WAN_ISP_DEVICE] = dev(vid);
		let ppp = (c.kind == 'ppp');
		let was = ctx?.wan?.proto;
		let ok = true;

		ivlan = vid;

		if (ppp) {
			if ((c.username ?? '') == '' && !(was == 'pppoe' && (ctx?.wan?.username ?? '') != '')) {
				note(`${label(roles.internet)}: no PPPoE user name pushed yet, WAN not changed`);
				ok = false;
			}
			w.proto = 'pppoe';
			if ((c.username ?? '') != '') w.username = c.username;
			if ((c.password ?? '') != '') w.password = c.password;
			if (was == 'static') { w.ipaddr = null; w.netmask = null; w.gateway = null; }
			if (bridged(c)) note(`${label(roles.internet)}: ${c.conn_type} taken as PPPoE on this router`);
		}
		else if (c.addressing == 'static') {
			if ((c.ipaddr ?? '') == '' || (c.netmask ?? '') == '') {
				note(`${label(roles.internet)}: static addressing without address and mask, WAN not changed`);
				ok = false;
			}
			w.proto = 'static';
			w.ipaddr = c.ipaddr;
			w.netmask = c.netmask;
			if ((c.gateway ?? '') != '') w.gateway = c.gateway;
			if ((c.dns ?? '') != '') w.dns = split(c.dns, ' ');
			if (was == 'pppoe') { w.username = null; w.password = null; }
		}
		else {
			w.proto = 'dhcp';
			if (was == 'pppoe') { w.username = null; w.password = null; }
			if (was == 'static') { w.ipaddr = null; w.netmask = null; w.gateway = null; }
			if (bridged(c)) note(`${label(roles.internet)}: ${c.conn_type} taken as DHCP on this router`);
		}

		if ((c.mtu ?? '') != '') w.mtu = c.mtu;
		if (c.nat == '0') note(`${label(roles.internet)}: NAT off requested, the firewall is left as it is`);

		if (ok) {
			out.network.wan = w;
			out.wan = true;

			let p = prio_of(c);

			if (!hand && vid != '' && p != '' && +p > 0)
				out.network[`isp_vlan_${vid}`] = { '.type': 'device', type: '8021q', ifname: port, vid, name: `${port}.${vid}`, egress_qos_mapping: [ `0:${p}` ] };
		}
	}

	/* IPTV: its own routed connection, else the multicast VLAN, else
	 * multicast on the Internet connection */
	let up = null;
	let mvlan = iptv.mvlan ?? '';

	for (let k in sort(keys(conns)))
		if (mvlan == '' && (conns[k].mvlan ?? '') != '')
			mvlan = conns[k].mvlan;

	if (roles.iptv) {
		let c = conns[roles.iptv];
		let vid = vlan_of(c);

		if (bridged(c))
			note(`${label(roles.iptv)}: bridged IPTV is not applied automatically (it needs a LAN port for the set-top box): recorded`);
		else if (vid == '' || vid == ivlan)
			up = 'wan';
		else if (!taken('iptv', dev(vid))) {
			out.network.iptv = side_vlan(dev(vid));
			up = 'iptv';
		}
	}

	if (!up && mvlan != '') {
		if (mvlan == ivlan || (roles.internet == null && ctx?.wan?.device == dev(mvlan)))
			up = 'wan';
		else if (!taken('iptv', dev(mvlan))) {
			out.network.iptv = side_vlan(dev(mvlan));
			up = 'iptv';
		}
	}

	if (!up && roles.internet && ('IPTV' in svc_list(conns[roles.internet]) || conns[roles.internet].igmp == '1'))
		up = 'wan';

	if (!up && iptv.igmp == '1' && ctx?.wan)
		up = 'wan';

	if (up == 'wan' && br) {
		note('downstream' in br ? 'IPTV multicast on the Internet connection is not forwarded in passthrough mode: no IGMP proxy here'
			: 'IPTV multicast on the Internet connection passes the bridge to the router behind it: no IGMP proxy here');
		up = null;
	}

	if (up == 'iptv')
		push(out.zone_join, 'iptv');

	if (up && iptv.igmp == '0')
		note('IGMP proxy turned off by the ISP: multicast not forwarded');
	else if (up) {
		out.igmpproxy = { upstream: up };
		out.fw_rules.isp_iptv_igmp = { '.type': 'rule', name: 'ISP-IPTV-IGMP', src: WAN_ZONE, proto: 'igmp', family: 'ipv4', target: 'ACCEPT' };
		out.fw_rules.isp_iptv_mcast = { '.type': 'rule', name: 'ISP-IPTV-Multicast', src: WAN_ZONE, dest: 'lan', proto: 'udp', dest_ip: '224.0.0.0/4', family: 'ipv4', target: 'ACCEPT' };
	}

	/* a VOIP-only connection on its own VLAN */
	if (roles.voip) {
		let c = conns[roles.voip];
		let vid = vlan_of(c);

		if (vid == '' || vid == ivlan)
			note(`${label(roles.voip)}: voice shares the WAN connection`);
		else if (!taken('voip', dev(vid))) {
			let v = { '.type': 'interface', proto: (c.kind != 'ppp' && c.addressing == 'static') ? 'static' : 'dhcp', device: dev(vid),
				ip4table: voip_table(vid), ip6table: voip_table(vid), peerdns: '0', defaultroute: null };

			if (v.proto == 'static') {
				v.ipaddr = c.ipaddr;
				v.netmask = c.netmask;
				if ((c.gateway ?? '') != '') v.gateway = c.gateway;
			}
			out.network.voip = v;
			push(out.zone_join, 'voip');
			note(`${label(roles.voip)}: voice VLAN ${vid} set up as interface "voip" (its own routing table: only traffic from its address uses it); the phone service keeps its own binding`);
		}
	}

	return out;
}

function xml_unescape(v) {
	return replace(replace(replace(replace(replace(v, /&lt;/g, '<'), /&gt;/g, '>'), /&quot;/g, '"'), /&apos;/g, "'"), /&amp;/g, '&');
}

/*
 * parse_config(text) -> [ [name, value] ] from a vendor configuration
 * file, when it is one of the plain forms: TR-069 ParameterValueStruct
 * XML (<Name>..</Name><Value>..</Value>) or "Path = Value" lines. Anything
 * else (binary, encrypted, vendor XML) gives [] and is only recorded.
 */
export function parse_config(text) {
	let out = [];

	if (type(text) != 'string' || index(substr(text, 0, 4096), '\x00') >= 0)
		return out;

	for (let mm in match(text, /<([A-Za-z]+:)?Name>[ \t\r\n]*((InternetGatewayDevice|Device)\.[^<]*)<\/([A-Za-z]+:)?Name>[ \t\r\n]*<([A-Za-z]+:)?Value[^>]*>([^<]*)<\/([A-Za-z]+:)?Value>/g) ?? []) {
		if (length(out) >= 2000) break;
		push(out, [ trim(mm[2]), xml_unescape(mm[6]) ]);
	}

	if (length(out))
		return out;

	for (let l in split(text, /\r?\n/)) {
		let mm = match(l, /^[ \t]*((InternetGatewayDevice|Device)\.[A-Za-z0-9_.-]+[A-Za-z0-9_-])[ \t]*=[ \t]*(.*)$/);

		if (!mm) continue;
		if (length(out) >= 2000) break;

		let v = trim(mm[3]);
		let q = match(v, /^"(.*)"$/);

		push(out, [ mm[1], q ? q[1] : v ]);
	}

	return out;
}

/* ------------------------------------------------- ISP pre-configuration */

/*
 * Nokia/ALCL ONTs get an operator "pre-configuration" file from the OLT
 * (OMCI software download into a configuration image, e.g. Tata Play's
 * PRETSKY005): the WAN connections, the ACS and a bootstrap PPPoE login
 * that gets a factory-fresh ONT online so the ACS can push the
 * customer's own login (keyed by the serial number). Elements look like
 *   <PPPUsername t="string" v="..." dburi="WANPPPConnection.%d.Username">
 * inside sections such as
 *   <WAN_1. n="WAN_1" a="dynamic" dburi="InternetGatewayDevice.WANDevice.1.WANConnectionDevice.%d." dtype="PPP">
 * Secrets carry ealgo="ab": base64 of AES-256-CBC (PKCS#7) under one
 * fixed key and IV for every unit (the same scheme as the stock web
 * UI's configuration export; published, so not a secret of this unit).
 */
const AB_KEY = '3DA373D7DC822E2A470DEC37896E80D72C49B31629DDC997354B840391779EA4';
const AB_IV = 'D0E6DCCDA74A00DF760FC08511CB05EA';

let aes_t = null;

function xtime(a) {
	return ((a << 1) ^ ((a & 0x80) ? 0x1b : 0)) & 0xff;
}

/* GF(2^8) log/antilog (generator 3), S-box and inverse S-box, computed
 * once (FIPS-197 5.1.1) */
function aes_tables() {
	if (aes_t) return aes_t;

	let exp = [], lg = [], sbox = [], inv = [];

	for (let i = 0, x = 1; i < 255; i++) {
		exp[i] = x;
		lg[x] = i;
		x ^= xtime(x);
	}
	for (let i = 0; i < 256; i++) {
		let x = i ? exp[(255 - lg[i]) % 255] : 0;
		let s = x;

		for (let k = 1; k <= 4; k++)
			s ^= ((x << k) | (x >> (8 - k))) & 0xff;
		sbox[i] = s ^ 0x63;
	}
	for (let i = 0; i < 256; i++)
		inv[sbox[i]] = i;

	return (aes_t = { exp, lg, sbox, inv });
}

function gmul(a, b) {
	let t = aes_tables();

	return (a && b) ? t.exp[(t.lg[a] + t.lg[b]) % 255] : 0;
}

function hex_bytes(h) {
	let o = [];

	for (let i = 0; i < length(h); i += 2)
		push(o, hex(substr(h, i, 2)));
	return o;
}

/* AES-256 key schedule: 60 words of 4 bytes */
function aes_expand(key) {
	let sb = aes_tables().sbox;
	let w = [], rcon = 1;

	for (let i = 0; i < 8; i++)
		push(w, slice(key, 4 * i, 4 * i + 4));
	for (let i = 8; i < 60; i++) {
		let t = [ ...w[i - 1] ];

		if (i % 8 == 0) {
			t = [ sb[t[1]] ^ rcon, sb[t[2]], sb[t[3]], sb[t[0]] ];
			rcon = xtime(rcon);
		}
		else if (i % 8 == 4)
			t = map(t, (b) => sb[b]);
		push(w, map(t, (b, j) => b ^ w[i - 8][j]));
	}
	return w;
}

function aes_decrypt_block(w, c) {
	let inv = aes_tables().inv;
	let s = [ ...c ];
	let add = (r) => { for (let i = 0; i < 16; i++) s[i] ^= w[r * 4 + (i >> 2)][i & 3]; };
	let unshift_unsub = () => {
		let o = [];

		for (let c2 = 0; c2 < 4; c2++)
			for (let r = 0; r < 4; r++)
				o[r + 4 * c2] = inv[s[r + 4 * ((c2 - r + 4) % 4)]];
		s = o;
	};

	add(14);
	for (let round = 13; round >= 1; round--) {
		unshift_unsub();
		add(round);
		for (let c2 = 0; c2 < 4; c2++) {
			let a = slice(s, 4 * c2, 4 * c2 + 4);

			s[4 * c2] = gmul(a[0], 14) ^ gmul(a[1], 11) ^ gmul(a[2], 13) ^ gmul(a[3], 9);
			s[4 * c2 + 1] = gmul(a[0], 9) ^ gmul(a[1], 14) ^ gmul(a[2], 11) ^ gmul(a[3], 13);
			s[4 * c2 + 2] = gmul(a[0], 13) ^ gmul(a[1], 9) ^ gmul(a[2], 14) ^ gmul(a[3], 11);
			s[4 * c2 + 3] = gmul(a[0], 11) ^ gmul(a[1], 13) ^ gmul(a[2], 9) ^ gmul(a[3], 14);
		}
	}
	unshift_unsub();
	add(0);
	return s;
}

/*
 * ab_decrypt(text) -> the plain value of an ealgo="ab" field, or null
 * (not base64, not a whole number of blocks, bad padding, or not
 * printable text: never a guess)
 */
export function ab_decrypt(text) {
	text = trim('' + (text ?? ''));
	if (text == '' || length(text) > 1024 || !match(text, /^[A-Za-z0-9+\/]+=*$/))
		return null;

	let raw = b64dec(text);

	if (raw == null || length(raw) == 0 || length(raw) % 16)
		return null;

	let t = aes_tables();
	let w = (t.ab_w ??= aes_expand(hex_bytes(AB_KEY)));
	let prev = hex_bytes(AB_IV);
	let out = [];

	for (let i = 0; i < length(raw); i += 16) {
		let c = map(split(substr(raw, i, 16), ''), (ch) => ord(ch));
		let p = aes_decrypt_block(w, c);

		for (let j = 0; j < 16; j++)
			push(out, p[j] ^ prev[j]);
		prev = c;
	}

	let n = out[length(out) - 1];

	if (n < 1 || n > 16)
		return null;
	for (let j = length(out) - n; j < length(out); j++)
		if (out[j] != n)
			return null;

	let v = join('', map(slice(out, 0, length(out) - n), (b) => chr(b)));

	return match(v, /^[\x20-\x7e]*$/) ? v : null;
}

function attr(attrs, name) {
	let m = match(attrs, regexp(`[ \t\r\n]${name}="([^"]*)"`));

	return m ? xml_unescape(m[1]) : null;
}

/*
 * parse_preconfig(text) -> [ [name, value] ] with full TR-098 names, or
 * null when the text is not a Nokia pre-configuration file. Only what
 * this router can use is returned: ManagementServer.*, the provisioning
 * code and the WAN connections (each WANConnectionDevice.%d. section
 * gets the next instance number, its connection is instance 1). An
 * "ab" value that does not decrypt is left out.
 */
export function parse_preconfig(text) {
	if (type(text) != 'string' || length(text) > 1048576 || index(substr(text, 0, 4096), '\x00') >= 0 ||
	    !match(substr(text, 0, 4096), /<PreConfiguration[A-Za-z]*\./))
		return null;

	let out = [];
	let stack = [];
	let wan_n = 0;

	for (let t in match(text, /<(\/?)([A-Za-z][A-Za-z0-9_.-]*)([^>]*)>/g) ?? []) {
		if (length(out) >= 500) break;

		let closing = t[1] == '/', tag = t[2], attrs = t[3];

		if (substr(tag, -1) == '.') {
			if (closing) pop(stack);
			else {
				let base = attr(attrs, 'dburi');

				if (base != null && match(base, /^InternetGatewayDevice\.WANDevice\.[0-9]+\.WANConnectionDevice\.%d\.$/))
					base = replace(base, '%d', '' + (++wan_n));
				else
					base = null;	/* Wi-Fi etc.: not taken from here */
				push(stack, { base, dynamic: attr(attrs, 'a') == 'dynamic' });
			}
			continue;
		}
		if (closing) continue;

		let uri = attr(attrs, 'dburi'), v = attr(attrs, 'v');

		if (uri == null || v == null) continue;

		let sec = stack[length(stack) - 1];
		let name = null;

		if (match(uri, /^InternetGatewayDevice\.(ManagementServer\.[A-Za-z]+|DeviceInfo\.ProvisioningCode)$/))
			name = uri;
		else if (sec?.dynamic && sec.base && !match(uri, /^InternetGatewayDevice\./))
			name = sec.base + replace(uri, /%d/g, '1');

		if (!name || !match(name, /^[A-Za-z0-9_.-]+$/)) continue;

		if (attr(attrs, 'ealgo') != null) {
			if (attr(attrs, 'ealgo') != 'ab') continue;
			v = (v == '') ? '' : ab_decrypt(v);
			if (v == null) continue;
		}
		push(out, [ name, v ]);
	}

	return out;
}

/*
 * preconfig_plan(pairs, cur) -> what an ISP pre-configuration file
 * (parse_preconfig) should change on this router. Pure.
 *   cur: { wan_username, wan_up, mode, auto_provision, auto_mode,
 *          acs: { url, username, password, provisioning_code },
 *          connreq: { username, password } }
 * -> { wan: [ [name, value] ]  WAN parameters for provision_set (the
 *         PPPoE login only when the router has none: the bootstrap login
 *         never replaces one the owner or the ACS set),
 *      cwmp: [ [section, option, value] ]  only empty settings are filled,
 *      auto_mode: new main.auto_mode ('' clears) or null (unchanged),
 *      mode: new main.mode or null, bootstrap_user, notes: [ text ] }
 * TR-069 runs in provision mode while the router waits for the
 * customer's own PPPoE login (none, or the bootstrap one) and goes back
 * to off once the WAN is up with another login. main.auto_mode: ''
 * never switched, 'provision' switched on by this code, 'done' finished
 * or taken over by the owner (a mode changed by hand), never again. An
 * owner's mode is never changed; main.auto_provision=0 turns the switch
 * off.
 */
export function preconfig_plan(pairs, cur) {
	let r = { wan: [], cwmp: [], mode: null, auto_mode: null, bootstrap_user: '', notes: [] };
	let get = (n) => { for (let p in pairs) if (p[0] == n) return p[1]; return null; };
	let ms = (leaf) => get(`InternetGatewayDevice.ManagementServer.${leaf}`) ?? '';
	let acs = cur?.acs ?? {}, cr = cur?.connreq ?? {};
	let have_user = (cur?.wan_username ?? '') != '';
	let ppp_user = null;

	for (let p in pairs) {
		let ip = isp_parse(p[0]);

		if (!ip) continue;
		if (ip.scope == 'conn' && ip.kind == 'ppp' && ip.field == 'username' && ppp_user == null)
			ppp_user = p[1];
		if (ip.field in [ 'username', 'password' ] && have_user) continue;
		push(r.wan, p);
	}
	r.bootstrap_user = ppp_user ?? '';
	if (have_user && ppp_user != null && cur.wan_username != ppp_user)
		push(r.notes, 'the router has its own PPPoE login: the pre-configuration\'s login is not used');

	/* the ACS URL the client accepts (voice.valid_acs_url), and from an
	 * untrusted file also at most 256 characters, without a login in it */
	let url = ms('URL');
	let url_ok = voice.valid_acs_url(url) && length(url) <= 256 && match(url, /^https?:\/\/[^\/ "<>@]+(\/[^ "<>]*)?$/) != null;

	if ((acs.url ?? '') == '' && url_ok) {
		push(r.cwmp, [ 'acs', 'url', url ]);

		let pi = parse_uint(ms('PeriodicInformInterval'), PERIODIC_MIN, PERIODIC_MAX);

		if (pi != null) push(r.cwmp, [ 'acs', 'periodic_interval', '' + pi ]);
	}
	if ((acs.username ?? '') == '' && (acs.password ?? '') == '' && ms('Username') != '') {
		push(r.cwmp, [ 'acs', 'username', ms('Username') ]);
		push(r.cwmp, [ 'acs', 'password', ms('Password') ]);
	}
	if ((cr.username ?? '') == '' && (cr.password ?? '') == '' && ms('ConnectionRequestUsername') != '') {
		push(r.cwmp, [ 'connreq', 'username', ms('ConnectionRequestUsername') ]);
		push(r.cwmp, [ 'connreq', 'password', ms('ConnectionRequestPassword') ]);
	}

	let pc = get('InternetGatewayDevice.DeviceInfo.ProvisioningCode') ?? '';

	if ((acs.provisioning_code ?? '') == '' && voice.cwmp_field_ok('provisioning_code', pc, false))
		push(r.cwmp, [ 'acs', 'provisioning_code', pc ]);

	/* the TR-069 switch */
	let mode = cur?.mode ?? MODE_DEFAULT, auto = cur?.auto_mode ?? '';
	let A = voice.CWMP_AUTO;
	let user = have_user ? cur.wan_username : r.bootstrap_user;
	let waiting = (user == '' || (r.bootstrap_user != '' && user == r.bootstrap_user));
	let can_acs = (acs.url ?? '') != '' || url_ok;

	if (auto == A.provision && mode != 'provision') {
		r.auto_mode = A.done;	/* the owner changed the mode: theirs from now on */
	}
	else if (auto == A.provision) {
		if (!waiting && cur?.wan_up) {
			r.mode = MODE_DEFAULT;
			r.auto_mode = A.done;
			push(r.notes, 'the WAN is up with the customer\'s own PPPoE login: TR-069 back to off');
		}
	}
	else if (auto == '' && mode == MODE_DEFAULT && waiting && can_acs && cur?.auto_provision != '0') {
		r.mode = 'provision';
		r.auto_mode = A.provision;
		push(r.notes, 'no PPPoE login of the customer yet: TR-069 provision mode until the ISP sends it');
	}

	return r;
}

/*
 * preconfig_text(raw) -> the file inside an OMCI configuration image:
 * the OLT sends it as one ustar member (name at 0, "ustar" at 257, the
 * size in octal at 124, data from 512); anything else is returned as is
 */
export function preconfig_text(raw) {
	if (type(raw) != 'string' || length(raw) < 512 || substr(raw, 257, 5) != 'ustar')
		return raw;

	let m = match(substr(raw, 124, 12), /^[ ]*([0-7]{1,11})/);
	let n = m ? int(m[1], 8) : -1;

	return (n >= 0 && 512 + n <= length(raw)) ? substr(raw, 512, n) : null;
}
