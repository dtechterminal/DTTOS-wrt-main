// Host tests for g2425g.cwmp: the RPC policy matrix (mode guard) and the
// data model against an in-memory store. Run through ./run.sh.
'use strict';

import * as cwmp from 'g2425g.cwmp';
import * as fs from 'fs';

let failed = 0, passed = 0;
let matrix = [];

function ok(cond, what) {
	if (cond) { passed++; return; }
	failed++;
	warn(`FAIL: ${what}\n`);
}

/* ------------------------------------------------------- guard matrix */

/* onu_override: the ONU identity override as the fibre link takes it */
{
	let o = cwmp.onu_override({ serial: 'test0a1b2c3d', hw_version: 'DOC-HW_1.0', oui: '00005e' });
	ok(o.serial == 'TEST0A1B2C3D' && o.hw_version == 'DOC-HW_1.0' && o.oui == '00005E', `onu_override: valid values (${sprintf('%J', o)})`);
	o = cwmp.onu_override({ serial: 'TEST0A1B2C3', hw_version: 'has space', oui: '00005' });
	ok(o.serial == '' && o.hw_version == '' && o.oui == '', `onu_override: malformed values ignored (${sprintf('%J', o)})`);
	o = cwmp.onu_override({ serial: 'TEST0A1B2C3G', hw_version: 'FIFTEENCHARSXXX', oui: '00-00-5E' });
	ok(o.serial == '' && o.hw_version == '' && o.oui == '', `onu_override: non-hex serial, 15-char version, OUI with dashes ignored`);
	o = cwmp.onu_override(null);
	ok(o.serial == '' && o.hw_version == '' && o.oui == '', 'onu_override: no identity section');
}

const IGD = 'InternetGatewayDevice.';
const DEV = 'Device.';
const VIGD = `${IGD}Services.VoiceService.1.VoiceProfile.1.Line.1.SIP.AuthPassword`;
const VDEV = `${DEV}Services.VoiceService.1.SIP.Client.1.AuthPassword`;

/* [ label, request, expected per mode {voice-only, full, full+fw} ] */
const R = [
	[ 'GetRPCMethods', { method: 'GetRPCMethods' }, [ 'allow', 'allow', 'allow' ] ],
	[ 'GetParameterValues root', { method: 'GetParameterValues', parameters: [ IGD ] }, [ 'allow', 'allow', 'allow' ] ],
	[ 'GetParameterNames', { method: 'GetParameterNames', parameters: [ '' ] }, [ 'allow', 'allow', 'allow' ] ],
	[ 'SPV voice', { method: 'SetParameterValues', parameters: [ VIGD ] }, [ 'allow', 'allow', 'allow' ] ],
	/* SPV is accepted in every running mode (voice-only no longer faults on
	 * out-of-scope writes; the data model applies only the voice service and
	 * accepts-but-ignores the rest -- see test-dm.uc) */
	[ 'SPV ManagementServer.URL', { method: 'SetParameterValues', parameters: [ `${IGD}ManagementServer.URL` ] }, [ 'allow', 'allow', 'allow' ] ],
	[ 'SPV mixed voice + LAN', { method: 'SetParameterValues', parameters: [ VIGD, `${IGD}LANDevice.1.WLANConfiguration.1.SSID` ] }, [ 'allow', 'allow', 'allow' ] ],
	[ 'SPV prefix trick', { method: 'SetParameterValues', parameters: [ `${IGD}Services.VoiceServiceX.1.Foo` ] }, [ 'allow', 'allow', 'allow' ] ],
	[ 'SPV Device root in igd', { method: 'SetParameterValues', parameters: [ VDEV ] }, [ 'allow', 'allow', 'allow' ] ],
	[ 'SPV PeriodicInformInterval', { method: 'SetParameterValues', parameters: [ `${IGD}ManagementServer.PeriodicInformInterval` ] }, [ 'allow', 'allow', 'allow' ] ],
	[ 'SPA voice', { method: 'SetParameterAttributes', parameters: [ VIGD ] }, [ 'allow', 'allow', 'allow' ] ],
	[ 'SPA DeviceInfo', { method: 'SetParameterAttributes', parameters: [ `${IGD}DeviceInfo.SoftwareVersion` ] }, [ '9001', 'allow', 'allow' ] ],
	[ 'AddObject voice profile', { method: 'AddObject', parameters: [ `${IGD}Services.VoiceService.1.VoiceProfile.` ] }, [ 'allow', 'allow', 'allow' ] ],
	[ 'AddObject WAN', { method: 'AddObject', parameters: [ `${IGD}WANDevice.1.WANConnectionDevice.` ] }, [ '9001', 'allow', 'allow' ] ],
	[ 'DeleteObject voice', { method: 'DeleteObject', parameters: [ `${IGD}Services.VoiceService.1.VoiceProfile.2.` ] }, [ 'allow', 'allow', 'allow' ] ],
	[ 'DeleteObject other', { method: 'DeleteObject', parameters: [ `${IGD}Layer3Forwarding.Forwarding.1.` ] }, [ '9001', 'allow', 'allow' ] ],
	[ 'Download firmware', { method: 'Download', file_type: '1 Firmware Upgrade Image' }, [ '9001', '9001', 'allow' ] ],
	[ 'Download config', { method: 'Download', file_type: '3 Vendor Configuration File' }, [ '9001', '9001', '9001' ] ],
	[ 'Download tone file', { method: 'Download', file_type: '4 Tone File' }, [ '9001', '9003', '9003' ] ],
	[ 'Upload config', { method: 'Upload', file_type: '1 Vendor Configuration File' }, [ '9001', '9001', '9001' ] ],
	[ 'Upload log', { method: 'Upload', file_type: '2 Vendor Log File' }, [ '9001', 'allow', 'allow' ] ],
	[ 'Reboot', { method: 'Reboot' }, [ '9001', 'allow', 'allow' ] ],
	[ 'FactoryReset', { method: 'FactoryReset' }, [ '9001', 'allow', 'allow' ] ],
	[ 'ScheduleInform 0 s', { method: 'ScheduleInform', delay: '0' }, [ '9003', '9003', '9003' ] ],
	[ 'ScheduleInform 5 s', { method: 'ScheduleInform', delay: '5' }, [ '9001', 'allow', 'allow' ] ],
	[ 'ScheduleInform 600 s', { method: 'ScheduleInform', delay: '600' }, [ 'allow', 'allow', 'allow' ] ],
	[ 'ScheduleInform no delay', { method: 'ScheduleInform' }, [ '9003', '9003', '9003' ] ],
	[ 'unknown vendor RPC', { method: 'X_Vendor_Exec' }, [ '9001', 'allow', 'allow' ] ]
];

const CTX = [
	{ mode: 'voice-only', datamodel: 'igd' },
	{ mode: 'full', datamodel: 'igd' },
	{ mode: 'full', datamodel: 'igd', allow_firmware_download: true }
];

for (let r in R) {
	let row = [ r[0] ];

	for (let i = 0; i < 3; i++) {
		let v = cwmp.guard(r[1], CTX[i]);
		let got = v.allow ? 'allow' : v.fault;

		push(row, got);
		ok(got == r[2][i], `guard ${r[0]} in ${CTX[i].mode}${CTX[i].allow_firmware_download ? '+fw' : ''}: ${got}, want ${r[2][i]}`);
	}

	push(matrix, row);
}

/* off denies everything, including reads */
for (let r in R)
	ok(!cwmp.guard(r[1], { mode: 'off' }).allow, `off allows ${r[0]}`);
ok(!cwmp.guard({ method: 'GetRPCMethods' }, {}).allow, 'missing mode allows');

/* voice-only SPV never faults at the guard, whatever the parameters: the
 * data model applies the voice service and accepts-but-ignores the rest
 * (which the ACS sees as Status 1). */
ok(cwmp.guard({ method: 'SetParameterValues', parameters: [ VIGD, `${IGD}ManagementServer.URL`, `${IGD}X.Y` ] }, CTX[0]).allow, 'voice-only SPV accepted (no 9001)');

/* voice_write_allowed: which SPV parameters voice-only actually applies.
 * voice_only_mgmt opens the soft ManagementServer parameters, never URL/
 * Username/Password. */
ok(cwmp.voice_write_allowed(VIGD, 'igd', false), 'voice param applied in voice-only');
ok(!cwmp.voice_write_allowed(`${IGD}ManagementServer.ConnectionRequestPassword`, 'igd', false), 'soft mgmt not applied without voice_only_mgmt');
ok(cwmp.voice_write_allowed(`${IGD}ManagementServer.ConnectionRequestPassword`, 'igd', true), 'voice_only_mgmt soft applied');
ok(!cwmp.voice_write_allowed(`${IGD}ManagementServer.URL`, 'igd', true), 'voice_only_mgmt URL never applied');
ok(!cwmp.voice_write_allowed(`${IGD}ManagementServer.Password`, 'igd', true), 'voice_only_mgmt ACS password never applied');

/* PeriodicInformInterval bounds, shared with cortex.voice through g2425g.voice */
ok(cwmp.PERIODIC_MIN == 30 && cwmp.PERIODIC_MAX == 604800 && cwmp.VOICE_ONLY_MIN_SCHEDULE == 300, 'periodic bounds');
ok(cwmp.periodic_min('full') == cwmp.PERIODIC_MIN && cwmp.periodic_min('voice-only') == cwmp.VOICE_ONLY_MIN_SCHEDULE && cwmp.periodic_min(null) == cwmp.VOICE_ONLY_MIN_SCHEDULE, 'periodic_min per mode');

/* configuration transfers: full mode with allow_config_transfer only */
let xfer = { mode: 'full', datamodel: 'igd', allow_config_transfer: true };
ok(cwmp.guard({ method: 'Download', file_type: cwmp.CONFIG_DOWNLOAD }, xfer).allow, 'allow_config_transfer: config Download allowed');
ok(cwmp.guard({ method: 'Upload', file_type: cwmp.CONFIG_UPLOAD }, xfer).allow, 'allow_config_transfer: config Upload allowed');
ok(cwmp.guard({ method: 'Download', file_type: cwmp.FIRMWARE }, xfer).fault == '9001', 'allow_config_transfer does not open firmware Download');
ok(cwmp.guard({ method: 'Download', file_type: cwmp.CONFIG_DOWNLOAD }, { ...xfer, mode: 'voice-only' }).fault == '9001', 'allow_config_transfer ignored in voice-only');
ok(cwmp.guard({ method: 'Upload', file_type: cwmp.CONFIG_UPLOAD }, { ...xfer, mode: 'voice-only' }).fault == '9001', 'allow_config_transfer Upload ignored in voice-only');
ok(cwmp.guard({ method: 'Upload', file_type: '2 Vendor Log File' }, CTX[1]).allow, 'log Upload needs no allow_config_transfer');

/* firmware-capture: a firmware Download is accepted in any mode (fetched but
 * never flashed by cwmp-dm.uc); it does not open any other transfer */
let cap = { mode: 'voice-only', datamodel: 'igd', capture_firmware: true };
ok(cwmp.guard({ method: 'Download', file_type: cwmp.FIRMWARE }, cap).allow, 'capture_firmware: firmware Download allowed in voice-only');
ok(cwmp.guard({ method: 'Download', file_type: cwmp.FIRMWARE }, { ...cap, mode: 'full' }).allow, 'capture_firmware: firmware Download allowed in full');
ok(cwmp.guard({ method: 'Download', file_type: cwmp.CONFIG_DOWNLOAD }, cap).fault == '9001', 'capture_firmware does not open config Download');
ok(cwmp.guard({ method: 'Upload', file_type: cwmp.CONFIG_UPLOAD }, cap).fault == '9001', 'capture_firmware does not open Upload');
ok(cwmp.guard({ method: 'Download', file_type: cwmp.FIRMWARE }, { mode: 'voice-only', datamodel: 'igd' }).fault == '9001', 'without capture_firmware, voice-only firmware Download refused');

/* Device root */
let dctx = { mode: 'voice-only', datamodel: 'device' };
ok(cwmp.guard({ method: 'SetParameterValues', parameters: [ VDEV ] }, dctx).allow, 'device root voice allowed');
ok(cwmp.voice_write_allowed(VDEV, 'device', false), 'device root voice applied');
/* an igd voice name under the device root is accepted (no fault) but not
 * applied -- it is not the active root's voice service */
ok(!cwmp.voice_write_allowed(VIGD, 'device', false), 'igd name under device root not applied');

/* ------------------------------------------------------ data model */

function mkstore(init) {
	let db = json(sprintf('%J', init));

	return {
		db,
		accounts: () => db.accounts,
		account: (n) => db.accounts[n],
		set_account: function(n, f, val) { if (val == '' || val == null) delete db.accounts[n][f]; else db.accounts[n][f] = val; },
		add_account: function(n, vals) { db.accounts[n] = { ...vals }; },
		del_account: function(n) { delete db.accounts[n]; },
		voice_main: () => db.main,
		set_voice_main: function(f, val) { db.main[f] = val; },
		cwmp: (s, o) => db.cwmp[s]?.[o],
		set_cwmp: function(s, o, val) { db.cwmp[s] ??= {}; db.cwmp[s][o] = val; }
	};
}

function mksys(store, dm, mode) {
	return {
		store, datamodel: dm, mode: mode ?? 'voice-only', voice_only_mgmt: false,
		deviceinfo: () => ({ manufacturer: 'TESTVENDOR', oui: 'TEST', product_class: 'TEST-PC', model_name: 'TEST-MODEL', serial_number: 'TEST00000000', hardware_version: 'HW', software_version: 'SW', description: 'D' }),
		uptime: () => 42,
		acs_url: () => 'http://192.0.2.1:7547/acs',
		cr_url: () => 'http://192.0.2.2:7547/',
		registration: (n) => n == 'sip0' ? 'registered' : null
	};
}

const INIT = {
	main: { enabled: '1', region: 'us' },
	accounts: {
		sip0: { enabled: '0', instance: '1', source: 'tr069', transport: 'udp', codec: [ 'alaw', 'ulaw' ], line: 'line0', password: 'old-fake' },
		man0: { enabled: '1', instance: '2', source: 'manual', registrar: 'manual.example.invalid', user: '7000', password: 'manual-fake', line: '' }
	},
	cwmp: { acs: { url: 'http://192.0.2.1:7547/acs', password: 'acs-fake' }, connreq: { username: 'cr', password: 'cr-fake' } }
};

for (let dm in [ 'igd', 'device' ]) {
	let st = mkstore(INIT);
	let sys = mksys(st, dm);
	let m = cwmp.model(sys);
	let R0 = cwmp.root_of(dm);
	let V = `${R0}Services.VoiceService.1.`;
	let P = (dm == 'igd') ? {
		reg: `${V}VoiceProfile.1.SIP.RegistrarServer`,
		port: `${V}VoiceProfile.1.SIP.RegistrarServerPort`,
		tr: `${V}VoiceProfile.1.SIP.RegistrarServerTransport`,
		auth: `${V}VoiceProfile.1.Line.1.SIP.AuthUserName`,
		pw: `${V}VoiceProfile.1.Line.1.SIP.AuthPassword`,
		uri: `${V}VoiceProfile.1.Line.1.SIP.URI`,
		en: `${V}VoiceProfile.1.Enable`, enval: 'Enabled',
		dom: `${V}VoiceProfile.1.SIP.UserAgentDomain`,
		obp: `${V}VoiceProfile.1.SIP.OutboundProxy`,
		dtmf: `${V}VoiceProfile.1.DTMFMethod`, dtmfval: 'RFC2833',
		codec: `${V}VoiceProfile.1.X_G2425G_Codecs`,
		manreg: `${V}VoiceProfile.2.SIP.RegistrarServer`,
		manpw: `${V}VoiceProfile.2.Line.1.SIP.AuthPassword`,
		region: `${V}VoiceProfile.1.Region`,
		status: `${V}VoiceProfile.1.Line.1.Status`,
		table: `${V}VoiceProfile.`
	} : {
		reg: `${V}SIP.Network.1.RegistrarServer`,
		port: `${V}SIP.Network.1.RegistrarServerPort`,
		tr: `${V}SIP.Network.1.RegistrarServerTransport`,
		auth: `${V}SIP.Client.1.AuthUserName`,
		pw: `${V}SIP.Client.1.AuthPassword`,
		uri: `${V}SIP.Client.1.RegisterURI`,
		en: `${V}SIP.Client.1.Enable`, enval: 'true',
		dom: `${V}SIP.Network.1.UserAgentDomain`,
		obp: `${V}SIP.Network.1.OutboundProxy`,
		dtmf: `${V}VoIPProfile.1.DTMFMethod`, dtmfval: 'RFC4733',
		codec: `${V}SIP.Network.1.X_G2425G_Codecs`,
		manreg: `${V}SIP.Network.2.RegistrarServer`,
		manpw: `${V}SIP.Client.2.AuthPassword`,
		region: `${V}POTS.Region`,
		status: `${V}SIP.Client.1.Status`,
		table: `${V}SIP.Client.`
	};
	let set = (n, val) => cwmp.set_value(cwmp.model(sys), n, val, sys);
	let get = (n) => cwmp.get_values(cwmp.model(sys), n);

	ok(set(P.reg, 'sip.example.invalid') == null, `${dm}: set registrar`);
	ok(st.db.accounts.sip0.registrar == 'sip.example.invalid', `${dm}: registrar stored`);
	ok(set(P.port, '5070') == null && st.db.accounts.sip0.registrar_port == '5070', `${dm}: port`);
	ok(set(P.port, '0') == null && st.db.accounts.sip0.registrar_port == null, `${dm}: port 0 = default`);
	ok(set(P.port, '70000') == '9007', `${dm}: bad port`);
	ok(set(P.tr, 'TCP') == null && st.db.accounts.sip0.transport == 'tcp', `${dm}: transport`);
	ok(set(P.tr, 'SCTP') == '9007', `${dm}: SCTP refused`);
	ok(set(P.auth, '1000') == null, `${dm}: auth user`);
	ok(set(P.pw, 'new-fake-pass') == null && st.db.accounts.sip0.password == 'new-fake-pass', `${dm}: password`);
	ok(get(P.pw).values[0][1] == '', `${dm}: password reads back empty`);
	ok(set(P.pw, 'bad\npass') == '9007', `${dm}: password with newline refused`);
	ok(set(P.uri, dm == 'igd' ? '1000' : 'sip:1000@voice.example.invalid') == null, `${dm}: uri`);
	ok(st.db.accounts.sip0.user == '1000', `${dm}: user from uri`);
	if (dm == 'device') {
		ok(st.db.accounts.sip0.domain == 'voice.example.invalid', 'device: domain from RegisterURI');
		ok(get(P.uri).values[0][1] == 'sip:1000@voice.example.invalid', 'device: RegisterURI reads back');
	}
	ok(set(P.uri, '10;00') == '9007', `${dm}: uri injection refused`);
	ok(set(P.en, P.enval) == null && st.db.accounts.sip0.enabled == '1', `${dm}: enable`);
	ok(set(P.en, 'maybe') == '9007', `${dm}: bad enable`);
	ok(set(P.obp, 'bad host!') == '9007', `${dm}: bad outbound proxy`);
	ok(set(P.dtmf, P.dtmfval) == null && st.db.accounts.sip0.dtmf_mode == 'rfc4733', `${dm}: dtmf`);
	ok(set(P.dtmf, 'Whistle') == '9007', `${dm}: bad dtmf`);
	ok(set(P.codec, 'G.722,G.711ALaw') == null && join(',', st.db.accounts.sip0.codec) == 'g722,alaw', `${dm}: codecs`);
	ok(set(P.codec, 'G.723') == '9007', `${dm}: unknown codec`);
	ok(set(P.region, 'GB') == null && st.db.main.region == 'uk', `${dm}: region`);
	ok(st.db.main.region_own == '1', `${dm}: a region the provider sets does not follow the country`);
	ok(set(P.region, 'XX') == '9007', `${dm}: bad region`);
	ok(get(P.status).values[0][1] == 'Up', `${dm}: status from registration`);

	/* manual-owned account: ACS writes are 9008, reads still work */
	ok(set(P.manreg, 'evil.example.invalid') == '9008', `${dm}: manual account protected`);
	ok(set(P.manpw, 'x') == '9008', `${dm}: manual password protected`);
	ok(st.db.accounts.man0.registrar == 'manual.example.invalid', `${dm}: manual registrar unchanged`);
	ok(get(P.manreg).values[0][1] == 'manual.example.invalid', `${dm}: manual registrar readable`);

	/* per-field override: user marked one field manual */
	st.db.accounts.sip0.src_auth_user = 'manual';
	ok(set(P.auth, '2000') == '9008', `${dm}: src_auth_user=manual protected`);
	delete st.db.accounts.sip0.src_auth_user;

	/* management server: read-only in voice-only, writable in full */
	ok(set(`${R0}ManagementServer.URL`, 'http://evil.example.invalid/') == '9008', `${dm}: URL read-only in voice-only`);
	ok(get(`${R0}ManagementServer.Password`).values[0][1] == '', `${dm}: ACS password reads empty`);
	ok(get(`${R0}ManagementServer.ConnectionRequestPassword`).values[0][1] == '', `${dm}: CR password reads empty`);
	sys.mode = 'full';
	ok(set(`${R0}ManagementServer.PeriodicInformInterval`, '120') == null && st.db.cwmp.acs.periodic_interval == '120', `${dm}: interval in full`);
	ok(set(`${R0}ManagementServer.PeriodicInformInterval`, `${cwmp.PERIODIC_MIN}`) == null, `${dm}: interval floor in full`);
	ok(set(`${R0}ManagementServer.PeriodicInformInterval`, `${cwmp.PERIODIC_MIN - 1}`) == '9007', `${dm}: below the floor in full`);
	ok(set(`${R0}ManagementServer.PeriodicInformInterval`, `${cwmp.PERIODIC_MAX + 1}`) == '9007', `${dm}: above the maximum`);
	ok(set(`${R0}ManagementServer.URL`, 'ftp://x') == '9007', `${dm}: bad URL`);
	sys.mode = 'voice-only';
	sys.voice_only_mgmt = true;
	ok(set(`${R0}ManagementServer.PeriodicInformInterval`, '120') == '9007', `${dm}: interval floor in voice-only`);
	ok(set(`${R0}ManagementServer.PeriodicInformInterval`, '900') == null, `${dm}: interval with voice_only_mgmt`);
	ok(set(`${R0}ManagementServer.Username`, 'x') == '9008', `${dm}: ACS username stays read-only`);
	sys.voice_only_mgmt = false;

	/* unknown and read-only names */
	ok(set(`${R0}LANDevice.1.Foo`, 'x') == '9005', `${dm}: unknown name`);
	ok(set(`${R0}DeviceInfo.SerialNumber`, 'x') == '9008', `${dm}: read-only`);

	/* GetParameterValues on objects and partial paths */
	let all = get(`${V}`).values;
	ok(length(all) > 20, `${dm}: voice subtree values`);
	ok(get(`${R0}Nope.`).fault == '9005', `${dm}: unknown object`);
	ok(length(filter(get('').values, (x) => x[1] == 'new-fake-pass' || x[1] == 'manual-fake' || x[1] == 'acs-fake' || x[1] == 'cr-fake')) == 0, `${dm}: no secret in a full dump`);

	/* GetParameterNames */
	let gn = cwmp.get_names(cwmp.model(sys), '', '1', sys);
	ok(length(gn.names) == 1 && gn.names[0][0] == R0, `${dm}: GPN root next level`);
	gn = cwmp.get_names(cwmp.model(sys), R0, '1', sys);
	ok(length(filter(gn.names, (x) => x[0] == `${R0}DeviceInfo.`)) == 1, `${dm}: GPN children`);
	ok(length(filter(gn.names, (x) => index(substr(x[0], length(R0)), '.') >= 0 && substr(x[0], -1) != '.')) == 0, `${dm}: GPN next level only`);
	gn = cwmp.get_names(cwmp.model(sys), P.table, '1', sys);
	ok(length(gn.names) == 2, `${dm}: GPN table instances`);
	ok(gn.names[0][1] == '1' && gn.names[1][1] == '0', `${dm}: ACS-owned instance writable, manual one not`);
	st.db.main.enabled = '0';
	ok(get(P.status).values[0][1] == 'Disabled', `${dm}: status Disabled when voice is off`);
	st.db.main.enabled = '1';
	sys.asterisk_running = () => false;
	sys.registration = () => null;
	ok(get(P.status).values[0][1] == 'Error', `${dm}: status Error without Asterisk`);
	delete sys.asterisk_running;
	sys.registration = (n) => n == 'sip0' ? 'registered' : null;
	let parent = replace(P.table, /[A-Za-z]+\.$/, '');
	ok(filter(cwmp.get_names(cwmp.model(sys), parent, '1', sys).names, (x) => x[0] == P.table)[0]?.[1] == '1', `${dm}: table writable`);
	ok(filter(cwmp.get_names(cwmp.model(sys), P.reg, '0', sys).names, (x) => x[0] == P.reg)[0]?.[1] == '1', `${dm}: param writable flag`);

	/* AddObject / DeleteObject */
	let a = cwmp.add_object(cwmp.model(sys), P.table, sys);
	ok(a.instance == '3' && st.db.accounts[a.account]?.source == 'tr069', `${dm}: AddObject -> instance 3`);
	ok(cwmp.add_object(cwmp.model(sys), `${R0}DeviceInfo.`, sys).fault == '9005', `${dm}: AddObject on non-table`);
	ok(cwmp.delete_object(cwmp.model(sys), `${P.table}3.`, sys) == null && st.db.accounts[a.account] == null, `${dm}: DeleteObject`);
	ok(cwmp.delete_object(cwmp.model(sys), `${P.table}2.`, sys) == '9001', `${dm}: DeleteObject of a manual account refused`);
	ok(cwmp.delete_object(cwmp.model(sys), `${P.table}9.`, sys) == '9005', `${dm}: DeleteObject unknown`);

	/* Inform */
	let inf = cwmp.inform_params(cwmp.model(sys));
	ok(length(filter(inf, (x) => x[0] == `${R0}ManagementServer.ConnectionRequestURL` && x[1] == 'http://192.0.2.2:7547/')) == 1, `${dm}: inform CR URL`);
	ok(cwmp.accounts_touched(cwmp.model(sys), [ P.reg ], sys)[0] == 'sip0', `${dm}: accounts_touched`);
}

/* ------------------------------------------- provision mode (filter) */

let pctx = { mode: 'provision', datamodel: 'igd' };
const G = (req, c) => { let v = cwmp.guard(req, c ?? pctx); return v.allow ? 'allow' : v.fault; };

ok(G({ method: 'SetParameterValues', parameters: [ VIGD, `${IGD}LANDevice.1.WLANConfiguration.1.SSID`, `${IGD}ManagementServer.URL` ] }) == 'allow', 'provision: mixed SPV reaches the data model');
ok(G({ method: 'AddObject', parameters: [ `${IGD}WANDevice.1.WANConnectionDevice.` ] }) == 'allow', 'provision: AddObject anywhere');
ok(G({ method: 'DeleteObject', parameters: [ `${IGD}Layer3Forwarding.Forwarding.1.` ] }) == 'allow', 'provision: DeleteObject anywhere');
ok(G({ method: 'SetParameterAttributes', parameters: [ `${IGD}DeviceInfo.SoftwareVersion` ] }) == 'allow', 'provision: SPA anywhere');
ok(G({ method: 'Download', file_type: cwmp.FIRMWARE }) == 'allow', 'provision: firmware Download answered (never fetched by the data model)');
ok(G({ method: 'Download', file_type: cwmp.FIRMWARE }, { ...pctx, apply_all: true }) == 'allow', 'provision+apply_all: firmware Download answered the same way');
ok(G({ method: 'Download', file_type: cwmp.CONFIG_DOWNLOAD }) == 'allow', 'provision: config Download answered');
ok(G({ method: 'Download', file_type: '4 Tone File' }) == 'allow', 'provision: other Download answered');
ok(G({ method: 'Upload', file_type: '2 Vendor Log File' }) == '9001', 'provision: Upload refused');
ok(G({ method: 'Upload', file_type: cwmp.CONFIG_UPLOAD }, { ...pctx, apply_all: true, allow_config_transfer: true }) == '9001', 'provision: config Upload refused whatever the options');
ok(G({ method: 'Reboot' }) == 'allow', 'provision: Reboot answered (emulated)');
ok(G({ method: 'FactoryReset' }) == 'allow', 'provision: FactoryReset answered (emulated)');
ok(G({ method: 'FactoryReset' }, { ...pctx, apply_all: true }) == 'allow', 'provision+apply_all: FactoryReset answered (emulated)');
ok(G({ method: 'ScheduleInform', delay: '5' }) == '9001' && G({ method: 'ScheduleInform', delay: '600' }) == 'allow', 'provision: ScheduleInform minimum');
ok(G({ method: 'X_Vendor_Exec' }) == '9001', 'provision: vendor RPC refused');
ok('provision' in cwmp.MODES && cwmp.periodic_min('provision') == cwmp.VOICE_ONLY_MIN_SCHEDULE, 'provision mode listed, voice-only inform minimum');

/* classification: the ISP parameter paths taken as VoIP / WAN / IPTV */
const CL = [
	[ VIGD, 'voice' ], [ VDEV, 'voice' ],
	[ `${IGD}WANDevice.1.WANConnectionDevice.1.WANPPPConnection.1.Username`, 'wan' ],
	[ `${IGD}WANDevice.1.WANConnectionDevice.1.WANIPConnection.1.AddressingType`, 'wan' ],
	[ `${IGD}WANDevice.1.WANConnectionDevice.1.WANPPPConnection.1.X_ASB_COM_VlanMuxID`, 'wan' ],
	[ `${IGD}WANDevice.1.WANConnectionDevice.1.WANEthernetLinkConfig.X_ALU-COM_VLANIDMark`, 'wan' ],
	[ `${IGD}WANDevice.1.WANConnectionDevice.1.WANIPConnection.1.X_CT-COM_MulticastVlan`, 'iptv' ],
	[ `${IGD}WANDevice.1.WANConnectionDevice.1.WANIPConnection.1.X_ASB_COM_IGMPEnabled`, 'iptv' ],
	[ `${IGD}X_ASB_COM_IGMPCfg.IgmpMcVlan`, 'iptv' ],
	[ `${IGD}LANDevice.1.X_ASB_COM_IgmpSnoopingConfig.Enable`, 'iptv' ],
	[ `${IGD}Services.X_CT-COM_IPTV.ProxyEnable`, 'iptv' ],
	[ `${IGD}Layer2Bridging.Bridge.1.VLANID`, 'iptv' ],
	[ 'Device.PPP.Interface.1.Username', 'wan' ],
	[ 'Device.Ethernet.VLANTermination.1.VLANID', 'wan' ],
	[ `${IGD}LANDevice.1.WLANConfiguration.1.SSID`, 'wifi' ],
	[ `${IGD}LANDevice.1.WLANConfiguration.1.X_ASB_COM_BaseCfg_MCastRate`, 'wifi' ],
	[ `${IGD}WANDevice.1.WANConnectionDevice.1.WANPPPConnection.1.PortMapping.1.ExternalPort`, 'firewall' ],
	[ `${IGD}WANDevice.1.WANConnectionDevice.1.WANIPConnection.1.X_ALU-COM_WanAccessCfg.SshDisabled`, 'firewall' ],
	[ `${IGD}ManagementServer.URL`, 'mgmt' ],
	[ `${IGD}LANConfigSecurity.ConfigPassword`, 'security' ],
	[ `${IGD}LANDevice.1.LANHostConfigManagement.DHCPServerEnable`, 'lan' ],
	[ `${IGD}Time.NTPServer1`, 'time' ],
	[ `${IGD}DeviceInfo.ProvisioningCode`, 'device' ],
	[ `${IGD}X_Vendor_Thing.Foo`, 'other' ]
];

for (let c in CL)
	ok(cwmp.classify(c[0], 'igd') == c[1], `classify ${c[0]}: ${cwmp.classify(c[0], 'igd')}, want ${c[1]}`);

ok(cwmp.is_secret(`${IGD}LANDevice.1.WLANConfiguration.1.PreSharedKey.1.KeyPassphrase`) && cwmp.is_secret(`${IGD}WANDevice.1.WANConnectionDevice.1.WANPPPConnection.1.Password`) &&
	!cwmp.is_secret(`${IGD}LANDevice.1.WLANConfiguration.1.SSID`), 'is_secret');

/* values */
ok(cwmp.isp_value('vlan', '-1') == '' && cwmp.isp_value('vlan', '0') == '' && cwmp.isp_value('vlan', '100') == '100' && cwmp.isp_value('vlan', '5000') == null, 'isp_value vlan');
ok(cwmp.isp_value('prio', '7') == '7' && cwmp.isp_value('prio', '8') == null && cwmp.isp_value('addressing', 'DHCP') == 'dhcp', 'isp_value prio/addressing');
ok(cwmp.isp_value('dns', '192.0.2.53,198.51.100.53') == '192.0.2.53 198.51.100.53' && cwmp.isp_value('dns', 'x') == null, 'isp_value dns');
ok(cwmp.isp_value('services', 'tr069_voip_internet') == 'TR069_VOIP_INTERNET' && cwmp.isp_value('igmp', 'true') == '1', 'isp_value services/bool');
ok(cwmp.isp_parse(`${IGD}WANDevice.1.WANConnectionDevice.1.WANIPConnection.1.Username`) == null, 'isp_parse: no Username on an IP connection');

/* an in-memory store with the provision extras */
function mkpstore(init) {
	let st = mkstore(init);
	let db = st.db;

	db.isp ??= {};
	db.wifi ??= { wl0: { ssid: 'OldNet', encryption: 'psk2', key: 'old-fake' } };
	db.ntp ??= [ 'pool.example.invalid' ];
	return {
		...st,
		isp_set: function(p, v) { db.isp[p.key] ??= { scope: p.scope }; if (p.kind) db.isp[p.key].kind = p.kind; if (p.cdev) db.isp[p.key].cdev = p.cdev; db.isp[p.key][p.field] = v; },
		isp_del: function(k) { delete db.isp[k]; },
		wifi_ifaces: () => keys(db.wifi),
		wifi_get: (s, o) => db.wifi[s]?.[o],
		set_wifi: function(s, o, v) { if (v == null) delete db.wifi[s][o]; else db.wifi[s][o] = v; },
		ntp_servers: () => [ ...db.ntp ],
		set_ntp_server: function(i, v) { db.ntp[i] = v; }
	};
}

const MIX = [
	[ `${IGD}Services.VoiceService.1.VoiceProfile.1.SIP.RegistrarServer`, 'sip.isp.example.invalid', 'voice' ],
	[ `${IGD}WANDevice.1.WANConnectionDevice.1.WANPPPConnection.1.Username`, 'user@isp.example.invalid', 'wan' ],
	[ `${IGD}WANDevice.1.WANConnectionDevice.1.WANPPPConnection.1.X_ASB_COM_VlanMuxID`, '100', 'wan' ],
	[ `${IGD}X_ASB_COM_IGMPCfg.IgmpMcVlan`, '300', 'iptv' ],
	[ `${IGD}LANDevice.1.WLANConfiguration.1.SSID`, 'ISP-Net', 'wifi' ],
	[ `${IGD}ManagementServer.PeriodicInformInterval`, '900', 'mgmt' ],
	[ `${IGD}Time.NTPServer1`, 'ntp.isp.example.invalid', 'time' ],
	[ `${IGD}LANConfigSecurity.ConfigPassword`, 'fake-secret', 'security' ],
	[ `${IGD}Layer3Forwarding.Forwarding.1.DestIPAddress`, '198.51.100.0', 'routing' ],
	[ `${IGD}Services.VoiceService.1.VoiceProfile.2.SIP.RegistrarServer`, 'isp-override.example.invalid', 'voice' ]
];

for (let all in [ false, true ]) {
	let st = mkpstore(INIT);
	let sys = { ...mksys(st, 'igd', 'provision'), apply_all: all, shadow: () => ({}) };
	let res = {};

	for (let x in MIX) {
		let r = cwmp.provision_set(cwmp.model(sys), x[0], x[1], sys);

		res[x[0]] = r;
		ok(r.cat == x[2], `apply_all=${all}: ${x[0]} is ${x[2]}`);
	}

	let act = (i) => res[MIX[i][0]].action;
	let tag = `apply_all=${all}`;

	ok(act(0) == 'applied' && st.db.accounts.sip0.registrar == 'sip.isp.example.invalid', `${tag}: voice applied`);
	ok(act(1) == 'applied' && act(2) == 'applied' && st.db.isp.igd_1_1_ppp_1?.username == 'user@isp.example.invalid' && st.db.isp.igd_1_1_ppp_1?.vlan == '100', `${tag}: WAN taken`);
	ok(act(3) == 'applied' && st.db.isp.isp_iptv?.mvlan == '300', `${tag}: IPTV multicast VLAN taken`);
	ok(act(9) == 'kept' && st.db.accounts.man0.registrar == 'manual.example.invalid', `${tag}: hand-made voice account kept`);

	if (!all) {
		ok(act(4) == 'recorded' && st.db.wifi.wl0.ssid == 'OldNet', `${tag}: Wi-Fi recorded, not applied`);
		ok(act(5) == 'recorded' && st.db.cwmp.acs.periodic_interval != '900', `${tag}: management accepted but not applied`);
		ok(act(6) == 'recorded' && st.db.ntp[0] == 'pool.example.invalid', `${tag}: NTP recorded, not applied`);
		ok(act(7) == 'recorded' && act(8) == 'recorded', `${tag}: password and routing recorded`);
	}
	else {
		ok(act(4) == 'applied' && st.db.wifi.wl0.ssid == 'ISP-Net', `${tag}: Wi-Fi applied`);
		ok(act(5) == 'applied' && st.db.cwmp.acs.periodic_interval == '900', `${tag}: management applied`);
		ok(act(6) == 'applied' && st.db.ntp[0] == 'ntp.isp.example.invalid', `${tag}: NTP applied`);
		ok(act(7) == 'ignored' && act(8) == 'ignored', `${tag}: no OpenWrt mapping -> ignored`);
		ok(cwmp.provision_set(cwmp.model(sys), `${IGD}LANDevice.1.WLANConfiguration.1.PreSharedKey.1.KeyPassphrase`, 'short', sys).action == 'invalid', `${tag}: short passphrase invalid`);
	}

	/* never a fault code, whatever was pushed */
	for (let k, r in res)
		ok(r.action in [ 'applied', 'recorded', 'ignored', 'kept', 'invalid' ], `${tag}: ${k} has a verdict`);
}

/* keep_wan (a preset's ACS): the WAN is recorded, voice still taken */
{
	let st = mkpstore(INIT);
	let sys = { ...mksys(st, 'igd', 'provision'), keep_wan: true, shadow: () => ({}) };
	let w = cwmp.provision_set(cwmp.model(sys), MIX[1][0], MIX[1][1], sys);
	let v = cwmp.provision_set(cwmp.model(sys), MIX[0][0], MIX[0][1], sys);

	ok(w.cat == 'wan' && w.action == 'recorded' && st.db.isp.igd_1_1_ppp_1?.username == null, `keep_wan: WAN recorded, not applied (${w.action})`);
	ok(v.action == 'applied', 'keep_wan: voice still applied');
	ok(cwmp.provision_set(cwmp.model({ ...sys, apply_all: true }), MIX[2][0], MIX[2][1], { ...sys, apply_all: true }).action == 'recorded', 'keep_wan wins over apply_all');
}

/* unknown_empty (a preset's ACS): unknown names under the root read as empty */
{
	let m = cwmp.model(mksys(mkpstore(INIT), 'device', 'provision'));
	let o = { unknown_empty: true };
	let g = cwmp.get_values(m, `${DEV}X_RJIL_FixedVoice.FLN`, o);

	ok(g.values?.[0]?.[0] == `${DEV}X_RJIL_FixedVoice.FLN` && g.values?.[0]?.[1] == '' && g.values?.[0]?.[2] == 'xsd:string', `unknown leaf reads as '' (${sprintf('%J', g)})`);
	ok(length(cwmp.get_values(m, `${DEV}X_RJIL_FixedVoice.`, o).values ?? [ 1 ]) == 0, 'unknown object reads as empty');
	ok(cwmp.get_values(m, `${DEV}X_RJIL_FixedVoice.FLN`).fault == '9005', 'without unknown_empty: fault 9005');
	ok(cwmp.get_values(m, `${IGD}X.Y`, o).fault == '9005', 'unknown_empty: a name outside the root still faults');
	ok(cwmp.get_values(m, `${DEV}DeviceInfo.Manufacturer`, o).values?.[0]?.[1] != '', 'unknown_empty: known names keep their value');
}

/* shadow values read back, a recorded instance number */
{
	let sys = { ...mksys(mkpstore(INIT), 'igd', 'provision'), apply_all: false, shadow: () => ({ [`${IGD}LANDevice.1.WLANConfiguration.1.SSID`]: 'ISP-Net' }) };
	let g = cwmp.get_values(cwmp.model(sys), `${IGD}LANDevice.1.WLANConfiguration.1.SSID`);

	ok(g.values?.[0]?.[1] == 'ISP-Net', 'provision: recorded value reads back');
	ok(cwmp.get_values(cwmp.model({ ...sys, mode: 'voice-only' }), `${IGD}LANDevice.1.WLANConfiguration.1.SSID`).fault == '9005', 'voice-only: no shadow');
	ok(cwmp.next_instance(`${IGD}WANDevice.1.WANConnectionDevice.`, [ `${IGD}WANDevice.1.WANConnectionDevice.3.WANIPConnection.1.Enable` ], 1) == 4, 'next_instance');
	ok(cwmp.is_wan_table(`${IGD}WANDevice.1.WANConnectionDevice.2.WANPPPConnection.`) && !cwmp.is_wan_table(`${IGD}Layer3Forwarding.Forwarding.`), 'is_wan_table');
	ok(join(',', cwmp.isp_delete_keys(`${IGD}WANDevice.1.WANConnectionDevice.1.`, [ 'igd_1_1', 'igd_1_1_ppp_1', 'igd_1_10_ip_1' ])) == 'igd_1_1,igd_1_1_ppp_1', 'isp_delete_keys');
}

/* the network plan */
{
	let wan = { proto: 'dhcp', device: 'eth0' };
	let P = (st, c) => cwmp.plan_isp(st, c ?? { port: 'eth0', wan });
	let ppp = { kind: 'ppp', cdev: 'igd_1_1', username: 'u@isp.example.invalid', password: 'fake', services: 'TR069_VOIP_INTERNET' };
	let p = P({ conns: { igd_1_1_ppp_1: ppp }, cdevs: { igd_1_1: { vlan: '100', prio: '3' } } });

	ok(p.network.wan?.proto == 'pppoe' && p.network.wan?.device == 'eth0.100' && p.wan, 'plan: PPPoE on the link VLAN');
	ok(p.network.isp_vlan_100?.egress_qos_mapping?.[0] == '0:3', 'plan: 802.1p from the link config');

	p = P({ conns: { igd_1_1_ppp_1: { ...ppp, username: null } } });
	ok(p.network.wan == null && length(p.notes) == 1, 'plan: PPPoE without a user name leaves the WAN alone');

	p = P({ conns: { igd_1_1_ip_1: { kind: 'ip', addressing: 'static', ipaddr: '192.0.2.10', netmask: '255.255.255.0', gateway: '192.0.2.1', dns: '192.0.2.53', vlan: '10' } } });
	ok(p.network.wan?.proto == 'static' && p.network.wan?.ipaddr == '192.0.2.10' && p.network.wan?.device == 'eth0.10' && p.network.wan?.dns?.[0] == '192.0.2.53', 'plan: unlabelled static IPoE');

	p = P({ conns: { igd_1_1_ip_1: { kind: 'ip', services: 'TR069' } } });
	ok(p.network.wan == null && length(p.notes) == 1, 'plan: TR069-only connection not applied');

	p = P({ conns: { igd_1_1_ppp_1: ppp, igd_1_2_ip_1: { kind: 'ip', services: 'IPTV', vlan: '200', conn_type: 'IP_Bridged' } } });
	ok(p.network.iptv == null && p.igmpproxy == null && length(filter(p.notes, (n) => index(n, 'bridged IPTV') >= 0)) == 1, 'plan: bridged IPTV recorded only');

	p = P({ conns: { igd_1_1_ppp_1: { ...ppp, vlan: '100' } }, iptv: { mvlan: '300', igmp: '1' } });
	ok(p.network.iptv?.device == 'eth0.300' && p.igmpproxy?.upstream == 'iptv' && p.zone_join[0] == 'iptv' && p.fw_rules.isp_iptv_mcast, 'plan: multicast VLAN -> iptv + IGMP proxy');
	ok(p.network.iptv.defaultroute == '0' && p.network.iptv.peerdns == '0', 'plan: the IPTV VLAN takes neither the default route nor the DNS');

	p = P({ conns: { igd_1_1_ppp_1: { ...ppp, vlan: '100', services: 'INTERNET_IPTV' } } });
	ok(p.network.iptv == null && p.igmpproxy?.upstream == 'wan', 'plan: IPTV on the Internet connection -> proxy on wan');

	p = P({ conns: { igd_1_1_ppp_1: { ...ppp, vlan: '100' } }, iptv: { mvlan: '300', igmp: '0' } });
	ok(p.igmpproxy == null, 'plan: IGMP proxy off by the ISP');

	p = P({ conns: { igd_1_1_ppp_1: ppp, igd_1_3_ip_1: { kind: 'ip', services: 'VOIP', vlan: '500' } } });
	ok(p.network.voip?.device == 'eth0.500' && 'voip' in p.zone_join, 'plan: voice VLAN interface');
	ok(p.network.voip.ip4table == '1500' && p.network.voip.ip6table == '1500' && p.network.voip.peerdns == '0' &&
	   'defaultroute' in p.network.voip && p.network.voip.defaultroute == null,
	   'plan: the voice VLAN routes through its own table, no DNS for the router');
	ok(cwmp.voip_table('4052') == '5052' && cwmp.voip_table(1) == '1001', 'voip_table: 1000 + VLAN, never a kernel table');

	p = P({ conns: { igd_1_1_ppp_1: ppp, igd_1_3_ip_1: { kind: 'ip', services: 'VOIP', vlan: '500', addressing: 'static',
		ipaddr: '192.0.2.10', netmask: '255.255.255.0', gateway: '192.0.2.1' } } });
	ok(p.network.voip.proto == 'static' && p.network.voip.gateway == '192.0.2.1' && p.network.voip.ip4table == '1500',
	   'plan: a static voice VLAN keeps its gateway, in its own table');

	p = P({ conns: { igd_1_1_ppp_1: ppp } }, { port: null, wan: null });
	ok(!length(keys(p.network)) && length(p.notes) == 1, 'plan: no WAN port -> nothing applied');

	p = P({ conns: { igd_1_1_ppp_1: { ...ppp, enable: '0' } } });
	ok(p.network.wan == null, 'plan: disabled connection not applied');

	p = P({ conns: { igd_1_1_ppp_1: ppp } }, { port: 'pon0', wan: { proto: 'pppoe', device: 'pon0' } });
	ok(p.network.wan?.device == 'pon0', 'plan: the PON port as WAN port');

	/* issue #75: a WAN VLAN the owner set is kept (cwmp.WAN_ISP_DEVICE) */
	let M = cwmp.WAN_ISP_DEVICE;
	let cd = { igd_1_1: { vlan: '100', prio: '3' } };
	let pw = (dev, mark) => ({ port: 'pon0', wan: { proto: 'pppoe', username: 'u', device: dev, [M]: mark } });

	p = P({ cdevs: cd, conns: { igd_1_1_ppp_1: ppp } }, pw('pon0', null));
	ok(p.network.wan?.device == 'pon0.100' && p.network.wan[M] == 'pon0.100' && p.network.isp_vlan_100,
	   'plan: a VLAN filled in on a WAN without one, recorded as the ISP\'s');
	p = P({ cdevs: cd, conns: { igd_1_1_ppp_1: { ...ppp, cdev: null } } }, pw('pon0.977', null));
	ok(p.network.wan?.device == 'pon0.977' && !(M in p.network.wan) && length(filter(p.notes, (n) => index(n, 'VLAN 977, set by hand') >= 0)) == 1,
	   'plan: no VLAN from the ISP does not undo the owner\'s VLAN');
	p = P({ cdevs: cd, conns: { igd_1_1_ppp_1: ppp } }, pw('pon0.977', null));
	ok(p.network.wan?.device == 'pon0.977' && !(M in p.network.wan) && p.network.isp_vlan_100 == null && p.network.isp_vlan_977 == null,
	   'plan: another VLAN from the ISP does not replace the owner\'s');
	p = P({ cdevs: cd, conns: { igd_1_1_ppp_1: ppp } }, pw('pon0.977', 'pon0.100'));
	ok(p.network.wan?.device == 'pon0.977', 'plan: a VLAN changed by hand after the ISP set one is kept');
	p = P({ cdevs: cd, conns: { igd_1_1_ppp_1: ppp } }, pw('pon0.200', 'pon0.200'));
	ok(p.network.wan?.device == 'pon0.100' && p.network.wan[M] == 'pon0.100', 'plan: the ISP may change a VLAN it set itself');
	p = P({ cdevs: cd, conns: { igd_1_1_ppp_1: ppp } }, pw('pon0.100', null));
	ok(p.network.wan?.device == 'pon0.100' && !(M in p.network.wan), 'plan: the same VLAN: nothing to record');
	p = P({ cdevs: cd, conns: { igd_1_1_ppp_1: ppp, igd_1_3_ip_1: { kind: 'ip', services: 'VOIP', vlan: '977' } } }, pw('pon0.977', null));
	ok(p.network.voip == null && length(filter(p.notes, (n) => index(n, 'shares the WAN') >= 0)) == 1,
	   'plan: the owner\'s VLAN counts as the Internet VLAN for the voice VLAN');

	/* bridge mode (voice.wan_bridge): network.wan is never written */
	let bw = { proto: 'none', device: 'br-wan', username: 'u', password: 'p' };
	let bdev = (ports) => [ { '.type': 'device', type: 'bridge', name: 'br-wan', ports } ];
	let ip = cwmp.isp_port(bw, bdev([ 'lan4', 'pon0.100' ]));

	ok(ip.port == 'pon0' && ip.bridge?.device == 'br-wan', 'isp_port: a bridge with a port on the fibre is on the fibre');
	ok(cwmp.isp_port(bw, bdev([ 'lan4', 'pon0' ])).port == 'pon0', 'isp_port: the untagged fibre port too');
	ip = cwmp.isp_port(bw, bdev([ 'lan1.100', 'pon0.100' ]));
	ok(ip.port == 'pon0' && ip.bridge?.device == 'br-wan', 'isp_port: only a VLAN of the LAN port bridged');
	ip = cwmp.isp_port(bw, bdev([ 'lan4', 'eth1' ]));
	ok(ip.port == null && ip.bridge != null, 'isp_port: a bridge without the fibre: no port');
	ip = cwmp.isp_port({ proto: 'pppoe', device: 'pon0.100' }, []);
	ok(ip.port == 'pon0' && ip.bridge == null, 'isp_port: no bridge: wan_port()');

	let B = (st, ports) => {
		let i = cwmp.isp_port(bw, bdev(ports ?? [ 'lan4', 'pon0.100' ]));

		return P(st, { port: i.port, wan: bw, bridge: i.bridge });
	};

	p = B({ cdevs: cd, conns: { igd_1_1_ppp_1: ppp } });
	ok(p.network.wan == null && !p.wan && p.network.isp_vlan_100 == null && length(filter(p.notes, (n) => index(n, 'bridge mode') >= 0)) == 1,
	   'plan: bridge mode: the WAN, its login and VLAN stay as they are');
	p = B({ conns: { igd_1_1_ip_1: { kind: 'ip', addressing: 'static', ipaddr: '192.0.2.10', netmask: '255.255.255.0', services: 'INTERNET' } } });
	ok(p.network.wan == null, 'plan: bridge mode: a static Internet connection is not applied either');
	p = B({ cdevs: cd, conns: { igd_1_1_ppp_1: ppp, igd_1_3_ip_1: { kind: 'ip', services: 'VOIP', vlan: '500' } } });
	ok(p.network.wan == null && p.network.voip?.device == 'pon0.500' && 'voip' in p.zone_join, 'plan: bridge mode: the voice VLAN is still set up');
	p = B({ cdevs: cd, conns: { igd_1_1_ppp_1: ppp, igd_1_3_ip_1: { kind: 'ip', services: 'VOIP', vlan: '500' } } }, [ 'lan1.100', 'pon0.100' ]);
	ok(p.network.wan == null && !p.wan && p.network.isp_vlan_100 == null && p.network.voip?.device == 'pon0.500',
	   'plan: bridge mode on a VLAN of the LAN port: the WAN stays, the voice VLAN is set up');
	p = B({ conns: { igd_1_1_ppp_1: ppp, igd_1_3_ip_1: { kind: 'ip', services: 'VOIP', vlan: '100' } } });
	ok(p.network.voip == null && length(filter(p.notes, (n) => index(n, 'shares the WAN') >= 0)) == 1,
	   'plan: bridge mode: the bridged VLAN counts as the Internet VLAN');
	p = B({ conns: { igd_1_1_ppp_1: ppp, igd_1_3_ip_1: { kind: 'ip', services: 'VOIP', vlan: '100' } } }, [ 'lan4', 'pon0' ]);
	ok(p.network.voip?.device == 'pon0.100', 'plan: bridge mode on the untagged fibre: the ISP\'s VLAN is the Internet one');
	p = B({ cdevs: cd, conns: { igd_1_1_ppp_1: { ...ppp, services: 'INTERNET_IPTV' } } });
	ok(p.igmpproxy == null && length(filter(p.notes, (n) => index(n, 'passes the bridge') >= 0)) == 1,
	   'plan: bridge mode: multicast on the Internet VLAN is left to the router behind');
	p = B({ conns: { igd_1_1_ppp_1: ppp }, iptv: { mvlan: '300', igmp: '1' } });
	ok(p.network.iptv?.device == 'pon0.300' && p.igmpproxy?.upstream == 'iptv', 'plan: bridge mode: a multicast VLAN of its own still goes to the LAN');
	p = B({ conns: { igd_1_2_ip_1: { kind: 'ip', services: 'IPTV', vlan: '100' } } });
	ok(p.network.iptv == null && p.network.wan == null, 'plan: bridge mode: no interface on a bridge port');
	p = P({ conns: { igd_1_3_ip_1: { kind: 'ip', services: 'IPTV', vlan: '100' } } }, { port: 'pon0', wan: bw, bridge: cwmp.isp_port(bw, bdev([ 'lan4', 'pon0.100' ])).bridge });
	ok(p.network.iptv == null && length(filter(p.notes, (n) => index(n, '"wan"') >= 0)) == 1, 'plan: bridge mode: the bridge\'s ports are in use by "wan"');

	/* passthrough (voice.wan_passthrough): the same, with its own words */
	let pt = { proto: 'pppoept', device: 'pon0.100', downstream: 'lan1.100', username: 'u', password: 'p' };
	let has = (p, t) => length(filter(p.notes, (n) => index(n, t) >= 0));

	ip = cwmp.isp_port(pt, []);
	ok(ip.port == 'pon0' && ip.bridge?.downstream == 'lan1.100', 'isp_port: passthrough is on the fibre and the owner\'s');
	ok(cwmp.wan_mode_text(ip.bridge) == 'passthrough mode (lan1.100)' && cwmp.wan_mode_text({ device: 'br-wan', ports: [] }) == 'bridge mode (br-wan)', 'wan_mode_text');
	ok(cwmp.isp_port({ ...pt, device: 'eth0.100' }, []).port == null, 'isp_port: passthrough on another port is not on the fibre');
	ok(cwmp.isp_port({ ...pt, downstream: null }, []).bridge != null, 'isp_port: passthrough without a LAN port is still protected');

	let T = (st) => P(st, { port: ip.port, wan: pt, bridge: ip.bridge });

	p = T({ cdevs: cd, conns: { igd_1_1_ppp_1: ppp, igd_1_3_ip_1: { kind: 'ip', services: 'VOIP', vlan: '500' } } });
	ok(p.network.wan == null && !p.wan && p.network.isp_vlan_100 == null && p.network.voip?.device == 'pon0.500' && 'voip' in p.zone_join,
	   'plan: passthrough: the WAN stays as it is, the voice VLAN is set up');
	ok(has(p, 'passthrough mode (lan1.100)') == 1 && has(p, 'bridge') == 0, `plan: passthrough: the note names the mode (${sprintf('%J', p.notes)})`);
	p = T({ conns: { igd_1_1_ppp_1: { ...ppp, vlan: '200' } } });
	ok(p.network.wan == null, 'plan: passthrough: another Internet VLAN from the ISP is not applied');
	p = T({ conns: { igd_1_1_ppp_1: ppp, igd_1_3_ip_1: { kind: 'ip', services: 'VOIP', vlan: '100' } } });
	ok(p.network.voip == null && has(p, 'shares the WAN') == 1, 'plan: passthrough: its VLAN counts as the Internet VLAN');
	p = T({ conns: { igd_1_2_ip_1: { kind: 'ip', services: 'IPTV', vlan: '100' } } });
	ok(p.network.iptv == null && p.network.wan == null, 'plan: passthrough: no second interface on its fibre VLAN');
	p = T({ cdevs: cd, conns: { igd_1_1_ppp_1: { ...ppp, services: 'INTERNET_IPTV' } } });
	ok(p.igmpproxy == null && has(p, 'not forwarded in passthrough') == 1, 'plan: passthrough: no IGMP proxy on the Internet VLAN');
}

/* vendor configuration files */
ok(length(cwmp.parse_config('<ParameterValueStruct><Name>InternetGatewayDevice.Time.NTPServer1</Name><Value xsi:type="xsd:string">a&amp;b</Value></ParameterValueStruct>')) == 1 &&
	cwmp.parse_config('<Name>InternetGatewayDevice.Time.NTPServer1</Name><Value>a&amp;b</Value>')[0][1] == 'a&b', 'parse_config: TR-069 XML');
ok(cwmp.parse_config('InternetGatewayDevice.Time.NTPServer1 = "ntp.example.invalid"\n# comment\n')[0][1] == 'ntp.example.invalid', 'parse_config: Path = Value');
ok(length(cwmp.parse_config('\x00\x01binary')) == 0 && length(cwmp.parse_config('<config><a/></config>')) == 0, 'parse_config: unknown formats give nothing');

/* ------------------------------------------------------ diagnostics */

function mkdstore(init) {
	let st = mkstore(init);
	let d = {};

	st.diag = (k) => d[k];
	st.set_diag = function(k, o) { d[k] = json(sprintf('%J', o)); };
	st.dstate = d;
	return st;
}

for (let dm in [ 'igd', 'device' ]) {
	for (let mode in [ 'provision', 'full' ]) {
		let st = mkdstore(INIT);
		let sys = { ...mksys(st, dm, mode), apply_all: false, shadow: () => ({}) };
		let R0 = cwmp.root_of(dm);
		let P = dm == 'igd' ? `${R0}IPPingDiagnostics.` : `${R0}IP.Diagnostics.IPPing.`;
		let T = dm == 'igd' ? `${R0}TraceRouteDiagnostics.` : `${R0}IP.Diagnostics.TraceRoute.`;
		let tag = `${dm}/${mode}`;
		let set = (n, v) => mode == 'provision' ? cwmp.provision_set(cwmp.model(sys), n, v, sys).action : (cwmp.set_value(cwmp.model(sys), n, v, sys) ?? 'applied');
		let get = (n) => cwmp.get_values(cwmp.model(sys), n).values?.[0]?.[1];

		ok(cwmp.classify(`${P}Host`, dm) == 'diagnostics' && cwmp.classify(`${T}MaxHopCount`, dm) == 'diagnostics', `${tag}: diagnostics classified`);
		ok(get(`${P}DiagnosticsState`) == 'None', `${tag}: ping state None at first`);
		/* the ACS's usual order: state first, then the inputs, one SPV */
		ok(set(`${P}DiagnosticsState`, 'Requested') == 'applied', `${tag}: Requested accepted`);
		ok(set(`${P}Host`, '192.0.2.1') == 'applied' && set(`${P}NumberOfRepetitions`, '3') == 'applied', `${tag}: inputs accepted`);
		ok(get(`${P}DiagnosticsState`) == 'Requested' && sys.diag_requested?.ping, `${tag}: inputs in the same SPV keep Requested`);
		ok(set(`${P}Host`, 'a;reboot') == (mode == 'provision' ? 'invalid' : '9007'), `${tag}: a host with shell characters refused`);
		ok(set(`${P}DiagnosticsState`, 'Complete') == (mode == 'provision' ? 'invalid' : '9007'), `${tag}: only Requested may be set`);
		ok(get(`${P}Host`) == '192.0.2.1' && get(`${P}NumberOfRepetitions`) == '3', `${tag}: inputs read back`);

		/* a finished run */
		st.dstate.ping = { ...st.dstate.ping, state: 'Complete', result: { success: 3, failure: 0, avg: 12, min: 10, max: 15, avg_us: 12345 } };
		ok(get(`${P}SuccessCount`) == '3' && get(`${P}AverageResponseTime`) == '12' && get(`${P}${dm == 'igd' ? 'X_ASB_COM_' : ''}AverageResponseTimeDetailed`) == '12345', `${tag}: ping results`);
		/* a new session changes an input: the result is gone */
		sys.diag_requested = {};
		ok(set(`${P}Timeout`, '2000') == 'applied' && get(`${P}DiagnosticsState`) == 'None' && get(`${P}SuccessCount`) == '0', `${tag}: changing an input cancels the result`);

		st.dstate.trace = { state: 'Complete', host: '192.0.2.9', result: { response: 7, hops: [ { host: '192.0.2.254', address: '192.0.2.254', error: 0, times: [ 1, 2 ] }, { host: '', address: '', error: 0, times: [] } ] } };
		let H = dm == 'igd' ? 'HopHostAddress' : 'HostAddress';
		ok(get(`${T}RouteHopsNumberOfEntries`) == '2' && get(`${T}RouteHops.1.${H}`) == '192.0.2.254' && get(`${T}RouteHops.1.${dm == 'igd' ? 'HopRTTimes' : 'RTTimes'}`) == '1,2' && get(`${T}ResponseTime`) == '7', `${tag}: traceroute hops`);
		ok(set(`${T}MaxHopCount`, '65') == (mode == 'provision' ? 'invalid' : '9007'), `${tag}: MaxHopCount above 64 refused`);
	}
}

/* argv: numbers clamped, host last, no shell */
{
	let a = cwmp.ping_argv({ reps: 1000, timeout: 1500, size: 70000, proto: 'IPv6', host: '2001:db8::1' });

	ok(join(' ', a) == 'ping -6 -q -c 100 -W 2 -w 205 -s 65500 -- 2001:db8::1', `ping_argv clamps (${join(' ', a)})`);
	a = cwmp.trace_argv({ tries: 9, timeout: 60000, hops: 200, dscp: 46, size: 60, proto: 'Any', host: '192.0.2.1' });
	ok(join(' ', a) == 'traceroute -n -q 3 -w 10 -m 64 -t 184 192.0.2.1 60', `trace_argv clamps (${join(' ', a)})`);
}

/* parsers: busybox output */
{
	let r = cwmp.parse_ping('PING 192.0.2.1 (192.0.2.1): 56 data bytes

--- 192.0.2.1 ping statistics ---
4 packets transmitted, 3 packets received, 25% packet loss
round-trip min/avg/max = 9.512/12.250/15.901 ms
');
	ok(r.state == 'Complete' && r.success == 3 && r.failure == 1 && r.avg == 12 && r.min == 10 && r.max == 16 && r.avg_us == 12250, `parse_ping (${sprintf('%J', r)})`);
	r = cwmp.parse_ping('PING 192.0.2.1 (192.0.2.1): 56 data bytes

--- 192.0.2.1 ping statistics ---
3 packets transmitted, 0 packets received, 100% packet loss
');
	ok(r.state == 'Complete' && r.success == 0 && r.failure == 3 && r.avg == 0, 'parse_ping: all lost');
	ok(cwmp.parse_ping("ping: bad address 'nowhere.invalid'
").state == 'Error_CannotResolveHostName', 'parse_ping: unresolvable');
	ok(cwmp.parse_ping('').state == 'Error_Other', 'parse_ping: no output');

	r = cwmp.parse_trace('traceroute to 198.51.100.7 (198.51.100.7), 30 hops max, 46 byte packets
 1  192.0.2.254  0.512 ms  0.400 ms  0.390 ms
 2  *  *  *
 3  198.51.100.1  10.1 ms !H  *  11.0 ms
 4  198.51.100.7  12.4 ms  13.6 ms  12.0 ms
');
	ok(r.state == 'Complete' && length(r.hops) == 4 && r.hops[0].address == '192.0.2.254' && join(',', r.hops[0].times) == '1,0,0' &&
		r.hops[1].address == '' && length(r.hops[1].times) == 0 && r.hops[2].error == 1 && join(',', r.hops[2].times) == '10,11' && r.response == 13, `parse_trace (${sprintf('%J', r)})`);
	r = cwmp.parse_trace('traceroute to 198.51.100.7 (198.51.100.7), 2 hops max, 46 byte packets
 1  192.0.2.254  0.5 ms
 2  *  *  *
');
	ok(r.state == 'Error_MaxHopCountExceeded' && length(r.hops) == 2, 'parse_trace: not reached');
	r = cwmp.parse_trace('traceroute6 to 2001:db8::7 (2001:db8::7), 30 hops max, 80 byte packets
 1  2001:db8::1  1.0 ms
 2  2001:db8::7  2.0 ms
');
	ok(r.state == 'Complete' && r.hops[1].address == '2001:db8::7', 'parse_trace: IPv6');
	ok(cwmp.parse_trace("traceroute: bad address 'x.invalid'
").state == 'Error_CannotResolveHostName', 'parse_trace: unresolvable');
}

/* fibre health */
{
	const GPON = { onu_state: 'O5', sync: 'locked', los: false, rx_power_dbm: -18.52, rx_power_uw: 14.06, temperature_c: 45.5, voltage_v: 3.3,
		onu: { state: 'O5', tx_power_uw: 1995.26, bias_ua: 12000 } };

	for (let dm in [ 'igd', 'device' ]) {
		let sys = { ...mksys(mkstore(INIT), dm, 'provision'), optical: () => GPON };
		let get = (n) => cwmp.get_values(cwmp.model(sys), n).values?.[0]?.[1];

		if (dm == 'igd') {
			ok(get(`${IGD}X_ALU_OntOpticalParam.RXPower`) == '-18.52' && get(`${IGD}X_ALU_OntOpticalParam.TXPower`) == '3.00' &&
				get(`${IGD}X_ALU_OntOpticalParam.TransceiverTemperature`) == '45.50' && get(`${IGD}X_ALU_OntOpticalParam.BiasCurrent`) == '12.00' &&
				get(`${IGD}X_ALU_OntOpticalParam.Status`) == 'Up', 'igd: X_ALU_OntOpticalParam');
			let C = `${IGD}WANDevice.1.X_CT-COM_GponInterfaceConfig.`;
			let isys = { ...sys, optical: () => ({ ...GPON, onu: { state: 'O5', tx_power_uw: 1742, bias_ua: 12240 } }) };
			let ig = (n) => cwmp.get_values(cwmp.model(isys), n).values?.[0]?.[1];
			ok(ig(`${IGD}X_ALU_OntOpticalParam.TXPower`) == '2.41' && ig(`${IGD}X_ALU_OntOpticalParam.BiasCurrent`) == '12.24', `igd: integer TX power and bias (${ig(`${IGD}X_ALU_OntOpticalParam.TXPower`)}, ${ig(`${IGD}X_ALU_OntOpticalParam.BiasCurrent`)})`);
			ok(get(`${C}RXPower`) == '141' && get(`${C}TXPower`) == '19953' && get(`${C}TransceiverTemperature`) == '11648' &&
				get(`${C}SupplyVottage`) == '33000' && get(`${C}BiasCurrent`) == '6000' && get(`${C}Status`) == 'Up', 'igd: X_CT-COM_GponInterfaceConfig');
			ok(cwmp.get_values(cwmp.model({ ...sys, optical: () => null }), `${IGD}X_ALU_OntOpticalParam.`).fault == '9005', 'igd: no GPON stack, no optical object');
			ok(get(`${IGD}X_ALU_OntOpticalParam.Status`) == 'Up' && cwmp.get_values(cwmp.model({ ...sys, optical: () => ({ ...GPON, onu_state: 'O1', los: true, onu: null }) }), `${C}Status`).values[0][1] == 'NoSignal', 'igd: NoSignal on LOS');
		}
		else {
			let I = 'Device.Optical.Interface.1.';
			/* integers as the driver reports them: no integer division */
			let isys = { ...sys, optical: () => ({ ...GPON, onu: { state: 'O5', tx_power_uw: 1742, bias_ua: 12240 } }) };
			let ig = (n) => cwmp.get_values(cwmp.model(isys), n).values?.[0]?.[1];
			ok(ig(`${I}TransmitOpticalLevel`) == '2410', `device: integer TX power (${ig(`${I}TransmitOpticalLevel`)})`);
			ok(get(`${I}OpticalSignalLevel`) == '-18520' && get(`${I}TransmitOpticalLevel`) == '3000' && get(`${I}Status`) == 'Up', 'device: Optical.Interface.1');
		}
	}
}

/* ------------------------------------------- ISP pre-configuration */
{
	const PC = fs.readfile(sourcepath(0, true) + '/fixtures/preconfig-sample.xml');
	const W1 = `${IGD}WANDevice.1.WANConnectionDevice.1.`;
	const W2 = `${IGD}WANDevice.1.WANConnectionDevice.2.`;
	let pairs = cwmp.parse_preconfig(PC);
	let pv = (n) => { for (let p in pairs ?? []) if (p[0] == n) return p[1]; return null; };
	let has = (re) => length(filter(pairs ?? [], (p) => match(p[0], re))) > 0;

	ok(type(PC) == 'string' && type(pairs) == 'array', 'preconfig: fixture parses');
	ok(cwmp.ab_decrypt('') == null && cwmp.ab_decrypt('x y') == null && cwmp.ab_decrypt('bm90LWFlcw==') == null &&
		cwmp.ab_decrypt('AAAAAAAAAAAAAAAAAAAAAA==') == null, 'ab: empty, not base64, short and bad padding give null');
	ok(pv(`${IGD}ManagementServer.Password`) == 'acs-pass' && pv(`${IGD}ManagementServer.ConnectionRequestPassword`) == 'cr-pass',
		'preconfig: "ab" secrets decrypted');
	ok(pv(`${IGD}ManagementServer.ConnectionRequestUsername`) == 'cr&user', 'preconfig: XML entities in values');
	ok(pv(`${IGD}ManagementServer.URL`) == 'http://acs.example.invalid:8080/cwmp' && pv(`${IGD}ManagementServer.PeriodicInformInterval`) == '14400' &&
		pv(`${IGD}DeviceInfo.ProvisioningCode`) == 'EXMP', 'preconfig: ACS URL, inform interval, provisioning code');
	ok(pv(`${W1}WANPPPConnection.1.Username`) == 'bootstrap' && pv(`${W1}WANPPPConnection.1.Password`) == 'boot-pass' &&
		pv(`${W1}X_CT-COM_WANGponLinkConfig.VLANIDMark`) == '100' && pv(`${W1}X_CT-COM_WANGponLinkConfig.P_802-1pMark`) == '0',
		'preconfig: WAN_1 = WANConnectionDevice.1, PPP login and VLAN');
	ok(pv(`${W2}WANIPConnection.1.X_CT-COM_ServiceList`) == 'VOIP' && pv(`${W2}X_CT-COM_WANGponLinkConfig.VLANIDMark`) == '200',
		'preconfig: WAN_2 = WANConnectionDevice.2');
	ok(!has(/WLANConfiguration|X_Authentication|PreSharedKey|X_ASB_COM_PreConfig|DEL/) && pv(`${W2}WANIPConnection.1.Username`) == null &&
		!has(/^WANPPPConnection/), 'preconfig: no Wi-Fi, web account, vendor globals, undecryptable or unanchored entries');
	ok(cwmp.isp_parse(`${W1}X_CT-COM_WANGponLinkConfig.P_802-1pMark`)?.field == 'prio', 'isp_parse: Nokia P_802-1pMark is the VLAN priority');
	ok(cwmp.parse_preconfig('<?xml version="1.0"?><x/>') == null && cwmp.parse_preconfig(null) == null &&
		cwmp.parse_preconfig('<PreConfigurationRemote.\x00') == null, 'preconfig: other files are not pre-configurations');

	/* the OLT sends the file as a ustar member */
	let pad = (str, n) => str + join('', map(split(sprintf(`%${n - length(str)}s`, ''), ''), () => '\x00'));
	let tarred = (body, size) => pad(pad(pad('PRETEST001', 124) + sprintf('%011o', size ?? length(body)), 257) + 'ustar', 512) + body + '\x00\x00\x00';
	ok(cwmp.preconfig_text(tarred(PC)) == PC, 'preconfig_text: ustar member unwrapped');
	ok(cwmp.preconfig_text(PC) == PC, 'preconfig_text: a plain file as it is');
	ok(cwmp.preconfig_text(tarred(PC, length(PC) + 4096)) == null, 'preconfig_text: a truncated member gives null');

	let P = (cur) => cwmp.preconfig_plan(pairs, { mode: 'off', acs: {}, connreq: {}, ...(cur ?? {}) });
	let cw = (r, s2, o) => { for (let x in r.cwmp) if (x[0] == s2 && x[1] == o) return x[2]; return null; };
	let wan_has = (r, leaf) => length(filter(r.wan, (p) => substr(p[0], -length(leaf)) == leaf)) > 0;

	let r = P();
	ok(wan_has(r, '.Username') && wan_has(r, '.Password') && wan_has(r, '.VLANIDMark') && r.bootstrap_user == 'bootstrap',
		'plan: a fresh router takes the WAN and the bootstrap login');
	ok(cw(r, 'acs', 'url') == 'http://acs.example.invalid:8080/cwmp' && cw(r, 'acs', 'periodic_interval') == '14400' &&
		cw(r, 'acs', 'username') == 'acs-user' && cw(r, 'acs', 'password') == 'acs-pass' &&
		cw(r, 'connreq', 'username') == 'cr&user' && cw(r, 'connreq', 'password') == 'cr-pass' && cw(r, 'acs', 'provisioning_code') == 'EXMP',
		'plan: empty ACS settings filled');
	ok(r.mode == 'provision' && r.auto_mode == 'provision', 'plan: no customer login yet: provision mode on');

	r = P({ wan_username: 'customer' });
	ok(!wan_has(r, '.Username') && !wan_has(r, '.Password') && wan_has(r, '.VLANIDMark') && r.mode == null && r.auto_mode == null &&
		length(r.notes) == 1, 'plan: an existing PPPoE login is never replaced, no mode switch');

	r = P({ acs: { url: 'https://own.example.invalid/', username: 'me', password: '' }, connreq: { username: '', password: 'x' }, wan_username: 'customer' });
	ok(cw(r, 'acs', 'url') == null && cw(r, 'acs', 'periodic_interval') == null && cw(r, 'acs', 'username') == null &&
		cw(r, 'connreq', 'username') == null, 'plan: ACS settings that are set stay');

	ok(P({ wan_username: 'bootstrap', mode: 'provision', auto_mode: 'provision', wan_up: true }).mode == null,
		'plan: still on the bootstrap login: provision stays');
	ok(P({ wan_username: 'customer', mode: 'provision', auto_mode: 'provision', wan_up: false }).mode == null,
		'plan: customer login not up yet: provision stays');
	r = P({ wan_username: 'customer', mode: 'provision', auto_mode: 'provision', wan_up: true });
	ok(r.mode == 'off' && r.auto_mode == 'done', 'plan: up with the customer login: back to off, done');
	r = P({ mode: 'off', auto_mode: 'provision' });
	ok(r.mode == null && r.auto_mode == 'done', 'plan: the owner turned the switch off: done, never again');
	r = P({ mode: 'full', auto_mode: 'provision', wan_username: 'customer', wan_up: true });
	ok(r.mode == null && r.auto_mode == 'done', 'plan: an owner-chosen mode is never turned off');
	ok(P({ auto_mode: 'done' }).mode == null, 'plan: done: no new switch');
	ok(P({ auto_provision: '0' }).mode == null, 'plan: auto_provision 0: no switch');
	ok(P({ mode: 'voice-only' }).mode == null, 'plan: an owner mode stays');
	ok(cwmp.preconfig_plan(filter(pairs, (p) => p[0] != `${IGD}ManagementServer.URL`), { mode: 'off', acs: {}, connreq: {} }).mode == null,
		'plan: no ACS address anywhere: no switch');
	ok(cwmp.preconfig_plan(map(pairs, (p) => p[0] == `${IGD}ManagementServer.URL` ? [ p[0], 'javascript:alert(1)' ] : p),
		{ mode: 'off', acs: {}, connreq: {} }).mode == null, 'plan: a URL that is not http(s): not taken');

	/* through the WAN planner, as cwmp-dm.uc does */
	let st = { conns: {}, cdevs: {}, iptv: {} };

	for (let p in P().wan) {
		let ip = cwmp.isp_parse(p[0]);
		let v = cwmp.isp_value(ip.field, p[1]);

		if (v == null) continue;

		let o = ip.scope == 'conn' ? (st.conns[ip.key] ??= { kind: ip.kind, cdev: ip.cdev, path: ip.path }) : (st.cdevs[ip.key] ??= {});

		o[ip.field] = v;
	}

	let pl = cwmp.plan_isp(st, { port: 'pon0', wan: { proto: 'pppoe', device: 'pon0' } });
	ok(pl.network.wan?.device == 'pon0.100' && pl.network.wan?.proto == 'pppoe' && pl.network.wan?.username == 'bootstrap' &&
		pl.network.wan?.password == 'boot-pass' && pl.network.voip?.device == 'pon0.200', 'plan_isp: pre-configuration WAN and voice VLAN');
	pl = cwmp.plan_isp(st, { port: 'pon0', wan: { proto: 'pppoe', device: 'pon0' }, used: { 'pon0.200': 'iptv' } });
	ok(pl.network.voip == null && !('voip' in pl.zone_join) && length(filter(pl.notes, (n) => index(n, 'already used by interface "iptv"') >= 0)) == 1,
		'plan_isp: no second interface on a device in use');
	pl = cwmp.plan_isp(st, { port: 'pon0', wan: { proto: 'pppoe', device: 'pon0' }, used: { 'pon0.200': 'voip' } });
	ok(pl.network.voip?.device == 'pon0.200', 'plan_isp: its own interface is not "in use"');
}

/* ---------------------------------------- the WAN connection (TR-098) */
{
	let base = { store: { cwmp: () => null, voice_main: () => ({}), accounts: () => ({}) } };
	let W = `${IGD}WANDevice.1.WANConnectionDevice.1.`;
	let wsys = (w) => ({
		datamodel: 'igd', mode: 'provision',
		store: { cwmp: () => null, set_cwmp: () => null, voice_main: () => ({}), accounts: () => ({}), account: () => null },
		deviceinfo: () => ({}), uptime: () => 1, acs_url: () => '', cr_url: () => '', registration: () => null,
		asterisk_running: () => true, optical: () => null, wan: () => w
	});
	let m = cwmp.model(wsys({ proto: 'pppoe', username: 'boot-user', up: true, ipaddr: '192.0.2.7', dns: [ '192.0.2.53' ], uptime: 42, vlan: 100, mac: '02:00:00:00:00:01' }));
	let g = (n) => m.params[n]?.get();

	ok(g(`${W}WANPPPConnection.1.Username`) == 'boot-user' && g(`${W}WANPPPConnection.1.ConnectionStatus`) == 'Connected' &&
		g(`${W}WANPPPConnection.1.ExternalIPAddress`) == '192.0.2.7' && g(`${W}X_CT-COM_WANGponLinkConfig.VLANIDMark`) == '100',
		'wan: PPPoE connection modelled (user, status, address, VLAN)');
	ok(m.params[`${W}WANPPPConnection.1.Password`]?.secret && g(`${W}WANPPPConnection.1.Password`) == '', 'wan: password never read back');
	ok(!m.params[`${W}WANPPPConnection.1.Username`].set, 'wan: read-only in the model (writes go through provision_set)');
	let inf = cwmp.inform_params(m);
	ok(length(filter(inf, (x) => x[0] == `${W}WANPPPConnection.1.ExternalIPAddress` && x[1] == '192.0.2.7')) == 1,
		'wan: ExternalIPAddress in the Inform');
	m = cwmp.model(wsys({ proto: 'dhcp', up: false, ipaddr: '', vlan: null }));
	ok(m.params[`${W}WANIPConnection.1.AddressingType`]?.get() == 'DHCP' && m.params[`${W}WANIPConnection.1.ConnectionStatus`]?.get() == 'Connecting' &&
		!m.params[`${W}WANPPPConnection.1.Username`] && !m.params[`${W}X_CT-COM_WANGponLinkConfig.VLANIDMark`], 'wan: DHCP connection, down, untagged');
	m = cwmp.model({ ...wsys(null) });
	ok(!m.params[`${IGD}WANDeviceNumberOfEntries`], 'wan: no network.wan, no WANDevice');
}

/* print the matrix for the notes */
printf('%-28s %-10s %-10s %-10s\n', 'RPC', 'voice-only', 'full', 'full+fw');
for (let r in matrix)
	printf('%-28s %-10s %-10s %-10s\n', r[0], r[1], r[2], r[3]);

/* the inform interval while waiting for the customer's PPPoE login */
ok(cwmp.inform_interval('14400', 'provision', 'provision') == '300' && cwmp.inform_interval('120', 'provision', 'provision') == '120',
	'inform_interval: at most 5 min while waiting for the login');
ok(cwmp.inform_interval('14400', 'provision', 'done') == '14400' && cwmp.inform_interval('14400', 'provision', '') == '14400' &&
   cwmp.inform_interval('14400', 'voice-only', 'provision') == '14400', 'inform_interval: the configured one otherwise');
ok(cwmp.inform_interval('abc', 'off', '') == '3600' && cwmp.inform_interval(null, 'off', '') == '3600' && cwmp.inform_interval('1', 'off', '') == '3600',
	'inform_interval: invalid or too short -> 3600');

/* --------------------------------- shared facts (g2425g.voice, network) */

ok(cwmp.mode_of(null) == 'off' && cwmp.mode_of('') == 'off' && cwmp.mode_of('bogus') == 'off' && cwmp.mode_of('full') == 'full',
	'mode_of: unset or unknown main.mode is off');
ok(!cwmp.running(null) && !cwmp.running('off') && !cwmp.running('bogus') && cwmp.running('voice-only') && cwmp.running('provision') &&
   cwmp.running('full'), 'running: every mode but off');
ok(!cwmp.guard({ method: 'GetRPCMethods' }, { datamodel: 'igd' }).allow, 'guard: an unset mode is off');
ok(cwmp.cr_port('7547') == '7547' && cwmp.cr_port('1') == '1' && cwmp.cr_port('65535') == '65535' && cwmp.cr_port('0') == '7547' &&
   cwmp.cr_port('65536') == '7547' && cwmp.cr_port('abc') == '7547' && cwmp.cr_port(null) == '7547' && cwmp.cr_port('') == '7547',
	'cr_port: 1-65535, else 7547');
ok(cwmp.PERIODIC_DEFAULT == 3600 && cwmp.inform_interval(null, 'full', '') == '' + cwmp.PERIODIC_DEFAULT, 'PeriodicInformInterval default');
ok(cwmp.PON == 'pon0' && cwmp.WAN_ZONE == 'wan' && cwmp.LAN_BRIDGE == 'br-lan', 'network names');
ok(cwmp.wan_port({ device: 'pon0.100' }) == cwmp.PON && cwmp.wan_port({ device: 'eth0' }) == 'eth0' && cwmp.wan_port({ device: '@wan' }) == null &&
   cwmp.wan_port({}) == null && cwmp.wan_port(null) == null, 'wan_port: the base device of network.wan');
ok(cwmp.wan_zone({ name: 'wan' }) && !cwmp.wan_zone({ name: 'lan' }) && !cwmp.wan_zone(null), 'wan_zone');
ok(cwmp.lan_bridge('br-lan') == 'br-lan' && cwmp.lan_bridge('br-lan.1') == 'br-lan' && cwmp.lan_bridge(null) == cwmp.LAN_BRIDGE &&
   cwmp.lan_bridge('') == cwmp.LAN_BRIDGE && cwmp.lan_bridge('br-home') == 'br-home', 'lan_bridge: network.lan\'s bridge, br-lan by default');
ok(cwmp.OLT_IMAGE_DIR == '/var/run/g2425g-omci/config-images' && cwmp.preconfig_dir() == '/etc/g2425g-cwmp/preconfig' &&
   cwmp.preconfig_dir('/x') == '/x/etc/g2425g-cwmp/preconfig', 'pre-configuration directories');
ok(cwmp.LOG_UPLOAD in cwmp.UPLOAD_TYPES && cwmp.CONFIG_UPLOAD in cwmp.UPLOAD_TYPES && length(cwmp.UPLOAD_TYPES) == 2, 'Upload FileTypes');
ok(cwmp.isp_value('mtu', '9000') == '9000' && cwmp.isp_value('mtu', '9001') == null && cwmp.isp_value('mtu', '576') == '576' &&
   cwmp.isp_value('mtu', '575') == null && cwmp.isp_value('mtu', '0') == '', 'WAN MTU 576-9000, 0 clears');
ok(cwmp.isp_value('vlan', '1') == '1' && cwmp.isp_value('vlan', '4094') == '4094' && cwmp.isp_value('vlan', '4095') == '' &&
   cwmp.isp_value('vlan', '0') == '' && cwmp.isp_value('vlan', '-1') == '' && cwmp.isp_value('vlan', '4096') == null, 'VLAN 1-4094, -1/0/4095 untagged');

/* the voice parameters: expiry range, defaults, AddObject, unreachable */
{
	let st = mkstore(INIT);
	let sys = mksys(st, 'igd');
	let V = `${IGD}Services.VoiceService.1.VoiceProfile.1.`;
	let set = (n, val) => cwmp.set_value(cwmp.model(sys), n, val, sys);
	let get = (n) => cwmp.get_values(cwmp.model(sys), n).values?.[0]?.[1];

	ok(get(`${V}SIP.RegisterExpires`) == '3600', 'RegisterExpires: unset reads as 3600');
	ok(set(`${V}SIP.RegisterExpires`, '59') == '9007' && set(`${V}SIP.RegisterExpires`, '86401') == '9007' &&
	   set(`${V}SIP.RegisterExpires`, '') == '9007' && set(`${V}SIP.RegisterExpires`, 'x') == '9007', 'RegisterExpires: out of 60-86400 is 9007');
	ok(set(`${V}SIP.RegisterExpires`, '60') == null && st.db.accounts.sip0.expiry == '60' &&
	   set(`${V}SIP.RegisterExpires`, '086400') == null && st.db.accounts.sip0.expiry == '86400', 'RegisterExpires: 60 and 86400 taken');
	ok(get(`${V}SIP.RegistrarServerTransport`) == 'UDP' && get(`${V}DTMFMethod`) == 'RFC2833', 'transport and DTMF defaults');
	ok(get(`${V}Line.1.PhyReferenceList`) == '1', 'line0 is FXS 1');

	let a = cwmp.add_object(cwmp.model(sys), `${IGD}Services.VoiceService.1.VoiceProfile.`, sys);
	let n = st.db.accounts[a.account];

	ok(sprintf('%J', n) == sprintf('%J', { enabled: '0', instance: '3', source: 'tr069', transport: 'udp', expiry: '3600', codec: [ 'auto' ],
		dtmf_mode: 'rfc4733', line: 'line0' }), `AddObject: the account defaults (${sprintf('%J', n)})`);

	sys.registration = (x) => x == 'sip0' ? 'unreachable' : null;
	st.db.accounts.sip0.enabled = '1';
	ok(get(`${V}Line.1.Status`) == 'Error', 'a registered line whose server stopped answering is Error');

	let d = cwmp.model(mksys(mkstore(INIT), 'device'));

	ok(d.params[`${DEV}Services.VoiceService.1.POTS.FXS.1.Name`].get() == 'line0', 'device: FXS 1 is line0');
	ok(index(cwmp.model(sys).params[`${IGD}Services.VoiceService.1.Capabilities.Regions`].get(), 'US') >= 0 &&
	   length(split(cwmp.model(sys).params[`${IGD}Services.VoiceService.1.Capabilities.Regions`].get(), ',')) ==
	   length(filter(split(cwmp.model(sys).params[`${IGD}Services.VoiceService.1.Capabilities.Regions`].get(), ','), (r) => r != '')),
	   'Regions: no empty entries');
}

/* voice-only with voice_only_mgmt: exactly MGMT_SOFT is writable under
 * ManagementServer */
{
	let sys = { ...mksys(mkstore(INIT), 'igd'), voice_only_mgmt: true };
	let m = cwmp.model(sys);
	let P = `${IGD}ManagementServer.`;
	let w = map(filter(cwmp.get_names(m, P, '1', sys).names, (x) => x[1] == '1'), (x) => substr(x[0], length(P)));

	ok(sprintf('%J', sort(w)) == sprintf('%J', sort([ ...cwmp.MGMT_SOFT ])), `voice-only soft ManagementServer parameters (${join(' ', w)})`);
	sys.voice_only_mgmt = false;
	ok(length(filter(cwmp.get_names(m, P, '1', sys).names, (x) => x[1] == '1')) == 0, 'voice-only without voice_only_mgmt: none writable');
}

/* the pre-configuration: the ACS URL the client accepts, the
 * provisioning code as the ACS may set it */
{
	let pc = (url, code) => cwmp.preconfig_plan([ [ `${IGD}ManagementServer.URL`, url ], [ `${IGD}DeviceInfo.ProvisioningCode`, code ?? '' ] ],
		{ mode: 'off', acs: {}, connreq: {} });
	let has = (r, o) => length(filter(r.cwmp, (x) => x[1] == o)) > 0;

	ok(has(pc('http://acs.example.net/cwmp'), 'url'), 'preconfig: an http URL taken');
	ok(!has(pc('http://acs.example.net/cw\tmp'), 'url'), 'preconfig: a URL with a tab refused (render would refuse it)');
	ok(!has(pc('http://user@acs.example.net/'), 'url'), 'preconfig: no login in the URL');
	ok(!has(pc('http://acs.example.net/' + substr(sprintf('%0300d', 0), 0, 240)), 'url'), 'preconfig: at most 256 characters');
	ok(has(pc('http://acs.example.net/', 'EXMP,TWO'), 'provisioning_code') && !has(pc('http://acs.example.net/', 'a b'), 'provisioning_code'),
		'preconfig: the provisioning code by the ACS\'s rule (a comma list)');
	let r = pc('http://acs.example.net/');
	ok(r.mode == 'provision' && r.auto_mode == 'provision', 'preconfig: mode unset is off: switched to provision');
	r = cwmp.preconfig_plan([], { acs: { url: 'http://acs.example.net/' }, connreq: {} });
	ok(r.mode == 'provision', 'preconfig: an unset mode is off');
}

print(`g2425g-cwmp: ${passed} passed, ${failed} failed\n`);
exit(failed ? 1 : 0);
