// End-to-end host test of the provision mode: the real data-model script
// (files/cwmp-dm.uc) under a scratch root, fed easycwmpd's JSON lines,
// with stub uci/ubus modules (tests/stubs). Run through ./run.sh.
//   G2425G_DM_LIBARGS="-L ..." ucode test-dm.uc <ucode> <ld path> <cwmp-dm.uc> <scratch>
'use strict';

import * as fs from 'fs';

const UCODE = ARGV[0], LD = ARGV[1], DM = ARGV[2], ROOT = ARGV[3];
const LIBARGS = getenv('G2425G_DM_LIBARGS') ?? '';

let failed = 0, passed = 0;

function ok(cond, what) {
	if (cond) { passed++; return; }
	failed++;
	warn(`FAIL: ${what}\n`);
}

const IGD = 'InternetGatewayDevice.';
const VP = `${IGD}Services.VoiceService.1.VoiceProfile.1.`;
const C1 = `${IGD}WANDevice.1.WANConnectionDevice.1.WANPPPConnection.1.`;
const C2 = `${IGD}WANDevice.1.WANConnectionDevice.2.WANIPConnection.1.`;
const SSID = `${IGD}LANDevice.1.WLANConfiguration.1.SSID`;
/* fake values only; the test checks that the secrets never reach a log */
const PPP_PW = 'ppp-secret-fake-1';
const WIFI_PW = 'wifi-secret-fake-2';
const UI_PW = 'ui-secret-fake-3';

const FIXTURE = {
	'g2425g-voice': {
		main: { '.type': 'voice', '.index': 1, enabled: '1', region: 'us' },
		sip0: { '.type': 'account', '.index': 2, enabled: '0', instance: '1', source: 'tr069', transport: 'udp', codec: [ 'alaw' ], line: 'line0' },
		man0: { '.type': 'account', '.index': 3, enabled: '1', instance: '2', source: 'manual', registrar: 'manual.example.invalid', user: '7000', line: '' }
	},
	'g2425g-cwmp': {
		main: { '.type': 'cwmp', '.index': 1, mode: 'provision', apply_all: '0', datamodel: 'igd', interface: 'wan' },
		acs: { '.type': 'acs', '.index': 2, url: 'http://192.0.2.1:7547/acs', periodic_interval: '3600' },
		connreq: { '.type': 'connreq', '.index': 3, port: '7547', username: 'cr', password: 'cr-fake' },
		identity: { '.type': 'identity', '.index': 4, source: 'openwrt' }
	},
	network: {
		lan: { '.type': 'interface', '.index': 1, proto: 'static', device: 'br-lan', ipaddr: '192.168.1.1', netmask: '255.255.255.0' },
		brlan: { '.type': 'device', '.index': 2, name: 'br-lan', type: 'bridge', ports: [ 'lan1', 'lan2' ] },
		wan: { '.type': 'interface', '.index': 3, proto: 'dhcp', device: 'eth0', custom_option: 'keep-me' }
	},
	firewall: {
		zlan: { '.type': 'zone', '.index': 1, name: 'lan', network: [ 'lan' ] },
		zwan: { '.type': 'zone', '.index': 2, name: 'wan', network: [ 'wan', 'wan6' ], masq: '1' }
	},
	wireless: {
		default_radio0: { '.type': 'wifi-iface', '.index': 1, device: 'radio0', ssid: 'OldNet', encryption: 'psk2', key: 'old-wifi-fake' }
	},
	system: {
		ntp: { '.type': 'timeserver', '.index': 1, enabled: '1', server: [ '0.openwrt.pool.ntp.org' ] }
	},
	igmpproxy: {
		g: { '.type': 'igmpproxy', '.index': 1, quickleave: '1' },
		up: { '.type': 'phyint', '.index': 2, network: 'wan', zone: 'wan', direction: 'upstream' },
		down: { '.type': 'phyint', '.index': 3, network: 'lan', zone: 'lan', direction: 'downstream' }
	}
};

function wan_up(up) {
	fs.writefile(`${ROOT}/ubus.json`, sprintf('%J', { 'network.interface.wan': { up, 'ipv4-address': [ { address: '192.0.2.10' } ] } }));
}

function reset(apply_all) {
	system(`rm -rf '${ROOT}'`);
	for (let d in [ '', '/var/run', '/tmp', '/etc/config', '/etc/g2425g-cwmp' ])
		system(`mkdir -p '${ROOT}${d}'`);
	let fx = json(sprintf('%J', FIXTURE));
	fx['g2425g-cwmp'].main.apply_all = apply_all ? '1' : '0';
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
	fs.writefile(`${ROOT}/etc/config/igmpproxy`, '');
	wan_up(true);
}

/* feed JSON commands, return the replies (prompt lines dropped) */
function dm(cmds, args) {
	let inp = join('', map(cmds, (c) => sprintf('%J\n', c)));

	fs.writefile(`${ROOT}/in.json`, inp);
	system(`G2425G_CWMP_TEST_ROOT='${ROOT}' LD_LIBRARY_PATH='${LD}' '${UCODE}' ${LIBARGS} '${DM}' ${args ?? '--json-input'} < '${ROOT}/in.json' > '${ROOT}/out.json' 2>'${ROOT}/err.txt'`);

	let err = trim(fs.readfile(`${ROOT}/err.txt`) ?? '');

	ok(err == '', `data model ran without errors (${err})`);

	let o = [];

	for (let l in split(fs.readfile(`${ROOT}/out.json`) ?? '', '\n'))
		if (l != '' && l != 'easycwmp>') {
			try { push(o, json(l)); } catch (e) { push(o, { raw: l }); }
		}

	return o;
}

function uci() {
	return json(fs.readfile(`${ROOT}/uci.json`));
}

function log() {
	return map(filter(split(fs.readfile(`${ROOT}/var/run/g2425g-cwmp/pushed.log`) ?? '', '\n'), (l) => l != ''), (l) => json(l));
}

function entry(name) {
	return filter(log(), (e) => e.name == name)[0];
}

function text(f) {
	return fs.readfile(f) ?? '';
}

const set = (p, v) => ({ command: 'set', class: 'value', parameter: p, argument: v });
const MIXED = [
	set(`${VP}SIP.RegistrarServer`, 'sip.isp.example.invalid'),
	set(`${VP}Line.1.SIP.AuthUserName`, '0123456789'),
	set(`${C1}Username`, 'user@isp.example.invalid'),
	set(`${C1}Password`, PPP_PW),
	set(`${C1}X_ASB_COM_VlanMuxID`, '100'),
	set(`${C1}X_ASB_COM_VlanMux8021p`, '1'),
	set(`${C1}X_CT-COM_ServiceList`, 'TR069_VOIP_INTERNET'),
	set(`${C2}AddressingType`, 'DHCP'),
	set(`${C2}X_ASB_COM_VlanMuxID`, '200'),
	set(`${C2}X_CT-COM_ServiceList`, 'IPTV'),
	set(`${IGD}X_ASB_COM_IGMPCfg.IgmpMulticastSwitch`, 'true'),
	set(SSID, 'ISP-Pushed-Net'),
	set(`${IGD}LANDevice.1.WLANConfiguration.1.PreSharedKey.1.KeyPassphrase`, WIFI_PW),
	set(`${IGD}LANConfigSecurity.ConfigPassword`, UI_PW),
	set(`${IGD}ManagementServer.PeriodicInformInterval`, '600'),
	set(`${IGD}Time.NTPServer1`, 'ntp.isp.example.invalid'),
	set(`${C1}PortMapping.1.ExternalPort`, '8080'),
	{ command: 'apply', class: 'value', argument: 'key-1' }
];
const FW = { command: 'download', url: 'http://192.0.2.1/fw/image.bin', file_type: '1 Firmware Upgrade Image', file_size: '28000000', user_name: 'dl', password: 'dl-secret-fake' };

/* ------------------------------------------- apply_all off (default) */

reset(false);

let r = dm(MIXED);
let u = uci();

ok(length(r) == 1 && r[0].status == '1', `SPV answered with status 1 only (${sprintf('%J', r)})`);
ok(length(filter(r, (x) => x.fault_code)) == 0, 'SPV: no fault');
ok(u['g2425g-voice'].sip0.registrar == 'sip.isp.example.invalid', 'voice: registrar applied');
ok(u['g2425g-cwmp'].igd_1_1_ppp_1?.username == 'user@isp.example.invalid' && u['g2425g-cwmp'].igd_1_1_ppp_1?.vlan == '100', 'wan: PPPoE connection stored');
ok(u.wireless.default_radio0.ssid == 'OldNet' && u.wireless.default_radio0.key == 'old-wifi-fake', 'wifi: not applied with apply_all off');
ok(u['g2425g-cwmp'].acs.periodic_interval != '600', 'mgmt: PeriodicInformInterval accepted but not applied (the ACS cannot re-credential/redirect the router)');
ok(entry(`${IGD}ManagementServer.PeriodicInformInterval`)?.action == 'recorded' && entry(`${IGD}ManagementServer.PeriodicInformInterval`)?.cat == 'mgmt', 'log: ManagementServer param recorded, not applied');
ok(r[0]?.config_load != '1', 'mgmt not applied: no client config reload');
ok(u.system.ntp.server?.[0] == '0.openwrt.pool.ntp.org' && length(u.system.ntp.server) == 1, 'ntp: not applied');
ok(u['g2425g-cwmp'].acs.parameter_key == 'key-1', 'ParameterKey stored');
ok(u.network.wan.proto == 'dhcp', 'network untouched until the end of the session');

ok(entry(SSID)?.action == 'recorded' && entry(SSID)?.value == 'ISP-Pushed-Net' && entry(SSID)?.cat == 'wifi', 'log: SSID recorded with its value');
ok(entry(`${IGD}LANConfigSecurity.ConfigPassword`)?.action == 'recorded' && entry(`${IGD}LANConfigSecurity.ConfigPassword`)?.value == null, 'log: password recorded without value');
ok(entry(`${C1}Password`)?.action == 'applied' && entry(`${C1}Password`)?.value == null, 'log: PPPoE password applied, no value');
ok(entry(`${C1}PortMapping.1.ExternalPort`)?.cat == 'firewall' && entry(`${C1}PortMapping.1.ExternalPort`)?.action == 'recorded', 'log: port mapping under the WAN tree is firewall, recorded');
ok(entry(`${C2}X_ASB_COM_VlanMuxID`)?.cat == 'wan' && entry(`${C2}X_ASB_COM_VlanMuxID`)?.action == 'applied', 'log: IPTV connection VLAN taken');

/* read back (a later session): recorded values as pushed, secrets empty */
r = dm([ { command: 'get', class: 'value', parameter: SSID }, { command: 'get', class: 'value', parameter: `${IGD}LANConfigSecurity.ConfigPassword` } ]);
ok(r[0]?.value == 'ISP-Pushed-Net' && r[1]?.value == '', `GPV reads back the recorded SSID, a secret empty (${sprintf('%J', r)})`);

/* end of session (same easycwmpd session as the SPV): the network plan */
reset(false);
r = dm([ ...MIXED, { command: 'apply', class: 'service' } ]);
u = uci();
ok(u.network.wan.proto == 'pppoe' && u.network.wan.device == 'eth0.100' && u.network.wan.username == 'user@isp.example.invalid' && u.network.wan.password == PPP_PW, `network.wan: PPPoE on eth0.100 (${sprintf('%J', u.network.wan)})`);
ok(u.network.wan.custom_option == 'keep-me', 'network.wan: unknown option kept');
ok(u.network.isp_vlan_100?.type == '8021q' && u.network.isp_vlan_100?.egress_qos_mapping?.[0] == '0:1', 'network: 802.1p priority 1 on eth0.100');
ok(u.network.iptv?.proto == 'dhcp' && u.network.iptv?.device == 'eth0.200', 'network.iptv: DHCP on eth0.200');
ok('iptv' in u.firewall.zwan.network, 'firewall: iptv in the wan zone');
ok(u.firewall.isp_iptv_igmp?.proto == 'igmp' && u.firewall.isp_iptv_mcast?.dest_ip == '224.0.0.0/4', 'firewall: IGMP and multicast rules');
ok(u.igmpproxy.up.network == 'iptv', 'igmpproxy: upstream is iptv');
let cmds = text(`${ROOT}/commands.log`);
ok(index(cmds, '/etc/init.d/network reload') >= 0 && index(cmds, 'igmpproxy restart') >= 0 && index(cmds, '--wan-watch') >= 0, 'services: network reload, igmpproxy restart, WAN watch');
ok(index(cmds, 'g2425g-voice reload') >= 0, 'services: voice reload');
ok(fs.access(`${ROOT}/var/run/g2425g-cwmp/isp-undo.json`), 'WAN undo kept for the watch');

/* firmware Download: never fetched, reported as fetched, then as
 * installed after an emulated boot (TransferComplete without a fault) */
fs.writefile(`${ROOT}/commands.log`, '');
r = dm([ FW ]);
ok(length(r) == 1 && r[0].status == '1', `firmware Download -> success (${sprintf('%J', r)})`);
ok(!fs.access(`${ROOT}/tmp/g2425g-cwmp-dl`), 'firmware Download: nothing fetched');
let fwe = filter(log(), (e) => e.rpc == 'Download')[0];
ok(fwe?.action == 'faked' && fwe?.host == '192.0.2.1' && fwe?.file_type == '1 Firmware Upgrade Image', 'firmware Download recorded as faked (host only)');
r = dm([ { command: 'apply', class: 'download', argument: '1 Firmware Upgrade Image' } ]);
cmds = text(`${ROOT}/commands.log`);
ok(length(r) == 1 && r[0].status == '1', `apply firmware -> success (${sprintf('%J', r)})`);
ok(index(cmds, 'g2425g-cwmp reload') >= 0 && index(cmds, 'sysupgrade') < 0 && index(cmds, 'reboot') < 0 && index(cmds, '.backup.xml') < 0,
	'apply firmware: client restart only, no sysupgrade, no reboot, client state kept (the TransferComplete)');
/* the same push again right after the emulated boot: refused, no loop */
r = dm([ FW ]);
ok(length(r) == 1 && r[0].fault_code == '9001' && filter(log(), (e) => e.rpc == 'Download')[-1]?.action == 'refused', `firmware Download repeated within 6 h -> 9001 (${sprintf('%J', r)})`);
/* six hours later: answered as installed again */
fs.writefile(`${ROOT}/var/run/g2425g-cwmp/firmware-faked`, `${time() - 6 * 3600 - 1}\n`);
r = dm([ FW ]);
ok(length(r) == 1 && r[0].status == '1', 'firmware Download after 6 h -> success again');

/* Reboot: emulated */
fs.writefile(`${ROOT}/commands.log`, '');
r = dm([ { command: 'reboot' } ]);
cmds = text(`${ROOT}/commands.log`);
ok(index(cmds, 'g2425g-cwmp reload') >= 0 && index(cmds, 'sync; reboot') < 0 && index(cmds, '.backup.xml') < 0, 'Reboot emulated by a client restart, no reboot');

/* FactoryReset: emulated, BOOTSTRAP + BOOT, nothing reset */
fs.writefile(`${ROOT}/commands.log`, '');
let before = text(`${ROOT}/uci.json`);
r = dm([ { command: 'factory_reset' } ]);
cmds = text(`${ROOT}/commands.log`);
ok(index(cmds, 'g2425g-cwmp reload') >= 0 && index(cmds, '/etc/easycwmp/.backup.xml') >= 0 && index(cmds, 'firstboot') < 0 && index(cmds, 'reboot;') < 0,
	`FactoryReset emulated: client state dropped (BOOTSTRAP), no firstboot (${cmds})`);
ok(text(`${ROOT}/uci.json`) == before, 'FactoryReset: no setting changed');
ok(filter(log(), (e) => e.rpc == 'FactoryReset')[0]?.action == 'faked', 'FactoryReset recorded as faked');

/* diagnostics: requested in an SPV, run in the background, results read */
const DIAG = replace(DM, /cwmp-dm\.uc$/, 'cwmp-diag.uc');
const PING = `${IGD}IPPingDiagnostics.`;
const TR = `${IGD}TraceRouteDiagnostics.`;
fs.writefile(`${ROOT}/commands.log`, '');
r = dm([ set(`${PING}DiagnosticsState`, 'Requested'), set(`${PING}Host`, '192.0.2.1'), set(`${PING}NumberOfRepetitions`, '3'),
	set(`${TR}Host`, '198.51.100.7'), set(`${TR}DiagnosticsState`, 'Requested'), { command: 'apply', class: 'value', argument: 'key-d' } ]);
cmds = text(`${ROOT}/commands.log`);
ok(r[0]?.status == '1' && index(cmds, '/usr/libexec/g2425g-cwmp/diag -- ping') >= 0 && index(cmds, '/usr/libexec/g2425g-cwmp/diag -- trace') >= 0, `diagnostics started (${cmds})`);
ok(json(text(`${ROOT}/var/run/g2425g-cwmp/diag-ping.json`))?.state == 'Requested', 'ping request stored');
fs.writefile(`${ROOT}/diag-ping.out`, 'PING 192.0.2.1 (192.0.2.1): 56 data bytes\n\n--- 192.0.2.1 ping statistics ---\n3 packets transmitted, 3 packets received, 0% packet loss\nround-trip min/avg/max = 1.000/2.000/3.000 ms\n');
fs.writefile(`${ROOT}/diag-trace.out`, 'traceroute to 198.51.100.7 (198.51.100.7), 30 hops max, 46 byte packets\n 1  192.0.2.254  0.5 ms\n 2  198.51.100.7  4.0 ms\n');
for (let k in [ 'ping', 'trace' ])
	system(`G2425G_CWMP_TEST_ROOT='${ROOT}' LD_LIBRARY_PATH='${LD}' '${UCODE}' ${LIBARGS} '${DIAG}' ${k} 2>>'${ROOT}/err.txt'`);
cmds = text(`${ROOT}/commands.log`);
ok(length(split(cmds, '8 DIAGNOSTICS COMPLETE')) == 3, 'diag: an Inform with 8 DIAGNOSTICS COMPLETE per run');
let derr = trim(text(ROOT + '/err.txt'));
ok(derr == '', `diag ran without errors (${derr})`);
r = dm([ { command: 'get', class: 'value', parameter: PING }, { command: 'get', class: 'value', parameter: TR } ]);
let gv = {};
for (let x in r) gv[x.parameter] = x.value;
ok(gv[`${PING}DiagnosticsState`] == 'Complete' && gv[`${PING}SuccessCount`] == '3' && gv[`${PING}AverageResponseTime`] == '2', `ping results read back (${sprintf('%J', gv)})`);
ok(gv[`${TR}DiagnosticsState`] == 'Complete' && gv[`${TR}RouteHopsNumberOfEntries`] == '2' && gv[`${TR}RouteHops.2.HopHostAddress`] == '198.51.100.7', 'traceroute results read back');
/* a request the ACS changed meanwhile is not overwritten by a stale run */
r = dm([ set(`${PING}DiagnosticsState`, 'Requested'), set(`${PING}Host`, '192.0.2.1'), { command: 'apply', class: 'value' } ]);
r = dm([ set(`${PING}Host`, '192.0.2.2'), { command: 'apply', class: 'value' } ]);
system(`G2425G_CWMP_TEST_ROOT='${ROOT}' LD_LIBRARY_PATH='${LD}' '${UCODE}' ${LIBARGS} '${DIAG}' ping`);
ok(json(text(`${ROOT}/var/run/g2425g-cwmp/diag-ping.json`))?.state == 'None', 'diag: a cancelled request stays cancelled');

/* AddObject on a WAN table: an instance, recorded */
r = dm([ { command: 'add', parameter: `${IGD}WANDevice.1.WANConnectionDevice.1.WANPPPConnection.` }, { command: 'apply', class: 'object', argument: 'key-2' } ]);
ok(r[0]?.status == '1' && r[0]?.instance == '2', `AddObject on the WAN table -> instance 2 (${sprintf('%J', r)})`);

/* secrets: nowhere in syslog, the persistent summary, shadow, log */
for (let f in [ `${ROOT}/syslog.log`, `${ROOT}/etc/g2425g-cwmp/pushed-summary.json`, `${ROOT}/var/run/g2425g-cwmp/pushed.log`, `${ROOT}/var/run/g2425g-cwmp/shadow.json` ])
	for (let s in [ PPP_PW, WIFI_PW, UI_PW, 'dl-secret-fake' ])
		ok(index(text(f), s) < 0, `no secret in ${substr(f, length(ROOT))}`);
ok(index(text(`${ROOT}/etc/g2425g-cwmp/pushed-summary.json`), 'ISP-Pushed-Net') < 0, 'summary holds no values');
let sm = json(text(`${ROOT}/etc/g2425g-cwmp/pushed-summary.json`));
ok(sm.counts?.wifi?.recorded >= 2 && sm.counts?.voice?.applied >= 1 && length(sm.firmware) == 3, 'summary counts and firmware list (faked, refused repeat, faked)');

/* the WAN watch: WAN down -> previous settings back */
wan_up(false);
dm([], '--wan-watch');
u = uci();
ok(u.network.wan.proto == 'dhcp' && u.network.wan.device == 'eth0' && u.network.wan.username == null && u.network.isp_vlan_100 == null, `WAN watch rolled the WAN back (${sprintf('%J', u.network.wan)})`);
ok(u.network.wan.custom_option == 'keep-me', 'WAN watch: unknown option kept');

/* issue #75: the owner set the WAN by hand after the ISP's change: the
 * watch leaves network.wan alone */
reset(false);
wan_up(true);
dm([ ...MIXED, { command: 'apply', class: 'service' } ]);
u = uci();
ok(u.network.wan.device == 'eth0.100' && u.network.wan.g2425g_isp_device == 'eth0.100', 'network.wan: the ISP\'s VLAN recorded as its own');
u.network.wan.device = 'eth0.977';
fs.writefile(`${ROOT}/uci.json`, sprintf('%J', u));
wan_up(false);
dm([], '--wan-watch');
u = uci();
ok(u.network.wan.device == 'eth0.977' && u.network.wan.proto == 'pppoe', `WAN watch: a WAN changed by hand since is kept (${sprintf('%J', u.network.wan)})`);
ok(u.network.iptv == null, 'WAN watch: the rest of the ISP change still rolled back');

/* bridge mode (voice.wan_bridge): the ISP's PPPoE login and VLAN are
 * stored, network.wan is not touched, the IPTV VLAN is still set up */
reset(false);
{
	let fx = uci();

	fx.network.wan = { '.type': 'interface', '.index': 3, proto: 'none', device: 'br-wan', username: 'own@example.net', password: 'own-fake' };
	fx.network.brwan = { '.type': 'device', '.index': 4, name: 'br-wan', type: 'bridge', ports: [ 'lan4', 'pon0.100' ] };
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
}
r = dm([ ...MIXED, { command: 'apply', class: 'service' } ]);
u = uci();
ok(u.network.wan.proto == 'none' && u.network.wan.device == 'br-wan' && u.network.wan.username == 'own@example.net' && u.network.wan.password == 'own-fake' &&
	u.network.isp_vlan_100 == null, `bridge mode: network.wan untouched (${sprintf('%J', u.network.wan)})`);
ok(u['g2425g-cwmp'].igd_1_1_ppp_1?.username == 'user@isp.example.invalid', 'bridge mode: the ISP\'s login is still stored');
ok(u.network.iptv?.device == 'pon0.200' && u.igmpproxy.up.network == 'iptv', 'bridge mode: the IPTV VLAN on the fibre');
ok(index(text(`${ROOT}/commands.log`), '--wan-watch') < 0, 'bridge mode: no WAN watch (the WAN did not change)');

/* passthrough (voice.wan_passthrough): the same */
reset(false);
{
	let fx = uci();

	fx.network.wan = { '.type': 'interface', '.index': 3, proto: 'pppoept', device: 'pon0.100', downstream: 'lan1.100', username: 'own@example.net', password: 'own-fake' };
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));

	let was = sprintf('%J', uci().network.wan);

	r = dm([ ...MIXED, { command: 'apply', class: 'service' } ]);
	u = uci();
	ok(sprintf('%J', u.network.wan) == was && u.network.isp_vlan_100 == null, `passthrough: network.wan untouched (${sprintf('%J', u.network.wan)})`);
}
ok(u['g2425g-cwmp'].igd_1_1_ppp_1?.username == 'user@isp.example.invalid', 'passthrough: the ISP\'s login is still stored');
ok(u.network.iptv?.device == 'pon0.200', 'passthrough: the IPTV VLAN on the fibre');
ok(index(text(`${ROOT}/commands.log`), '--wan-watch') < 0, 'passthrough: no WAN watch (the WAN did not change)');

/* a vendor configuration file: only the wanted parameters */
reset(false);
system(`mkdir -p '${ROOT}/tmp/g2425g-cwmp-dl'`);
fs.writefile(`${ROOT}/tmp/g2425g-cwmp-dl/file`,
	`${C1}Username = cfg-user@isp.example.invalid\n${SSID} = "Cfg-Net"\n${VP}SIP.ProxyServer = proxy.isp.example.invalid\n`);
r = dm([ { command: 'apply', class: 'download', argument: '3 Vendor Configuration File' } ]);
u = uci();
ok(r[0]?.status == '1', 'config file: success');
ok(u['g2425g-cwmp'].igd_1_1_ppp_1?.username == 'cfg-user@isp.example.invalid' && u['g2425g-voice'].sip0.proxy == 'proxy.isp.example.invalid', 'config file: WAN and voice taken');
ok(u.wireless.default_radio0.ssid == 'OldNet', 'config file: Wi-Fi recorded only');
ok(!fs.access(`${ROOT}/tmp/g2425g-cwmp-dl/file`), 'config file deleted after use');

/* --------------------------------------------------- apply_all on */

reset(true);
r = dm([ ...MIXED, { command: 'apply', class: 'service' } ]);
u = uci();
ok(length(r) == 1 && r[0].status == '1', 'apply_all: SPV status 1');
ok(u.wireless.default_radio0.ssid == 'ISP-Pushed-Net' && u.wireless.default_radio0.key == WIFI_PW, 'apply_all: Wi-Fi applied');
ok(u['g2425g-cwmp'].acs.periodic_interval == '600', 'apply_all: PeriodicInformInterval applied');
ok(u.system.ntp.server?.[0] == 'ntp.isp.example.invalid', 'apply_all: NTP applied');
ok(entry(`${IGD}LANConfigSecurity.ConfigPassword`)?.action == 'ignored', 'apply_all: no OpenWrt mapping -> ignored');
ok(entry(`${C1}PortMapping.1.ExternalPort`)?.action == 'ignored', 'apply_all: port mapping not mapped -> ignored');
r = dm([ FW ]);
ok(length(r) == 1 && (r[0].status == '1' || r[0].fault_code == '9001') && !fs.access(`${ROOT}/tmp/g2425g-cwmp-dl`), 'apply_all: firmware Download still never fetched');
ok(index(text(`${ROOT}/commands.log`), 'wifi reload') >= 0, 'apply_all: wifi reload');

/* ----------------------------------- voice-only: accept, apply only voice */
/* The ACS's SetParameterValues is never faulted (no 9001): the voice service
 * is applied, everything else is accepted but not applied -- the ISP cannot
 * reconfigure Wi-Fi or re-credential/redirect the management channel. */
reset(false);
{
	let fx = uci();
	fx['g2425g-cwmp'].main.mode = 'voice-only';
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
}
r = dm([
	set(`${VP}SIP.RegistrarServer`, 'sip.vo.example.invalid'),
	set(SSID, 'ACS-WiFi'),
	set(`${IGD}ManagementServer.URL`, 'http://attacker.example.invalid/acs'),
	set(`${IGD}ManagementServer.ConnectionRequestPassword`, 'acs-set-fake'),
	{ command: 'apply', class: 'value', argument: 'vo-key' }
]);
u = uci();
ok(length(r) == 1 && r[0].status == '1' && !r[0].fault_code, `voice-only SPV accepted with status 1, no fault (${sprintf('%J', r)})`);
ok(u['g2425g-voice'].sip0.registrar == 'sip.vo.example.invalid', 'voice-only: voice param applied');
ok(u.wireless.default_radio0.ssid == 'OldNet', 'voice-only: out-of-scope Wi-Fi accepted but not applied');
ok(u['g2425g-cwmp'].acs.url == 'http://192.0.2.1:7547/acs', 'voice-only: ACS URL not applied (no redirect)');
ok(u['g2425g-cwmp'].connreq.password == 'cr-fake', 'voice-only: connection-request password not applied (no re-credential)');

/* provision: the ACS's connection-request login is applied, the rest of
 * ManagementServer recorded */
reset(false);
r = dm([
	set(`${IGD}ManagementServer.ConnectionRequestUsername`, 'acs-cr-user'),
	set(`${IGD}ManagementServer.ConnectionRequestPassword`, 'acs-cr-fake'),
	set(`${IGD}ManagementServer.URL`, 'http://elsewhere.example.invalid/acs'),
	set(`${IGD}ManagementServer.Password`, 'acs-pw-fake'),
	{ command: 'apply', class: 'value', argument: 'cr-key' }
]);
u = uci();
ok(r[0]?.status == '1', 'provision CR login: SPV status 1');
ok(u['g2425g-cwmp'].connreq.username == 'acs-cr-user' && u['g2425g-cwmp'].connreq.password == 'acs-cr-fake', 'provision: connection-request login applied');
ok(u['g2425g-cwmp'].acs.url == 'http://192.0.2.1:7547/acs' && u['g2425g-cwmp'].acs.password == null, 'provision: ACS URL and password still only recorded');
ok(index(text(`${ROOT}/commands.log`) ?? '', 'g2425g-cwmp render') >= 0, 'provision: client config re-rendered for the new login');
for (let f in [ `${ROOT}/syslog.log`, `${ROOT}/var/run/g2425g-cwmp/pushed.log` ])
	ok(index(text(f) ?? '', 'acs-cr-fake') < 0, `CR password not in ${substr(f, length(ROOT))}`);

/* ------------------------------- the ISP's pre-configuration file */
{
	const PCF = sourcepath(0, true) + '/fixtures/preconfig-sample.xml';
	let pc_setup = function(wan, cw) {
		reset(false);

		let fx = uci();

		fx['g2425g-cwmp'].main.mode = 'off';
		fx['g2425g-cwmp'].acs = { '.type': 'acs', '.index': 2, url: '', username: '', password: '', periodic_interval: '3600' };
		fx['g2425g-cwmp'].connreq = { '.type': 'connreq', '.index': 3, port: '7547', username: '', password: '' };
		for (let k, v in cw ?? {}) fx['g2425g-cwmp'][k] = { ...fx['g2425g-cwmp'][k], ...v };
		fx.network.wan = { '.type': 'interface', '.index': 3, ...wan };
		fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
	};
	let cmds = () => text(`${ROOT}/commands.log`) ?? '';
	let count = (hay, needle) => length(split(hay, needle)) - 1;

	/* a fresh fibre router: WAN on pon0, no login, not up */
	pc_setup({ proto: 'dhcp', device: 'pon0' });
	wan_up(false);
	dm([], `--preconfig /nonexistent '${PCF}'`);
	u = uci();
	let c = u['g2425g-cwmp'];
	ok(u.network.wan.proto == 'pppoe' && u.network.wan.device == 'pon0.100' && u.network.wan.username == 'bootstrap' &&
		u.network.wan.password == 'boot-pass', `preconfig: fresh router: bootstrap PPPoE on pon0.100 (${u.network.wan.device})`);
	ok(u.network.voip?.device == 'pon0.200' && 'voip' in u.firewall.zwan.network, 'preconfig: voice VLAN interface');
	ok(c.acs.url == 'http://acs.example.invalid:8080/cwmp' && c.acs.username == 'acs-user' && c.acs.password == 'acs-pass' &&
		c.acs.periodic_interval == '14400' && c.acs.provisioning_code == 'EXMP' && c.connreq.username == 'cr&user' && c.connreq.password == 'cr-pass',
		'preconfig: ACS and connection request filled');
	ok(c.main.mode == 'provision' && c.main.auto_mode == 'provision', 'preconfig: TR-069 provision mode switched on');
	ok(index(cmds(), '/etc/init.d/network reload') >= 0 && index(cmds(), 'g2425g-cwmp reload') >= 0 && index(cmds(), '--wan-watch') < 0,
		'preconfig: network and client reloaded (no WAN watch: the WAN was down)');
	for (let f in [ `${ROOT}/syslog.log`, `${ROOT}/var/run/g2425g-cwmp/pushed.log`, `${ROOT}/etc/g2425g-cwmp/pushed-summary.json` ])
		for (let sec in [ 'boot-pass', 'acs-pass', 'cr-pass' ])
			ok(index(text(f) ?? '', sec) < 0, `preconfig: no secret in ${substr(f, length(ROOT))}`);

	ok(index(text(`${ROOT}/etc/g2425g-cwmp/preconfig/from-olt`) ?? '', '<PreConfigurationRemote.') >= 0, 'preconfig: a copy kept for the next boots');

	/* again (every client start): nothing changes, nothing reloads */
	let before = sprintf('%J', uci()), n = count(cmds(), 'network reload');
	dm([], `--preconfig --no-reload '${PCF}'`);
	ok(sprintf('%J', uci()) == before && count(cmds(), 'network reload') == n, 'preconfig: idempotent');

	/* the ACS sent the customer's login and the WAN came up with it */
	let fx = uci();
	fx.network.wan.username = 'customer@isp.example.invalid';
	fx.network.wan.password = 'customer-fake';
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
	wan_up(true);
	n = count(cmds(), 'g2425g-cwmp reload');
	dm([], `--preconfig --no-reload '${PCF}'`);
	u = uci();
	ok(u['g2425g-cwmp'].main.mode == 'off' && u['g2425g-cwmp'].main.auto_mode == 'done', 'preconfig: customer login up: TR-069 back to off');
	ok(u.network.wan.username == 'customer@isp.example.invalid' && u.network.wan.password == 'customer-fake', 'preconfig: the customer login stays');
	ok(count(cmds(), 'g2425g-cwmp reload') == n, 'preconfig: --no-reload leaves the client to the caller');
	dm([], `--preconfig '${PCF}'`);
	ok(uci()['g2425g-cwmp'].main.mode == 'off', 'preconfig: done: not switched on again');

	/* the next boot: no RAM copy, the kept one is used */
	before = sprintf('%J', uci());
	ok(dm([], `--preconfig '${ROOT}/etc/g2425g-cwmp/preconfig/from-olt'`) != null && sprintf('%J', uci()) == before,
		'preconfig: the kept copy reads as the same file (nothing changes)');

	/* a router the owner set up: own login, an iptv interface on the voice VLAN, own ACS */
	pc_setup({ proto: 'pppoe', device: 'pon0.100', username: 'owner@isp.example.invalid', password: 'owner-fake' },
		{ acs: { url: 'http://own.example.invalid/acs', username: 'own', password: 'own-fake' } });
	fx = uci();
	fx.network.iptv = { '.type': 'interface', '.index': 9, proto: 'dhcp', device: 'pon0.200' };
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
	dm([], `--preconfig '${PCF}'`);
	u = uci();
	c = u['g2425g-cwmp'];
	ok(u.network.wan.username == 'owner@isp.example.invalid' && u.network.wan.password == 'owner-fake' && u.network.wan.device == 'pon0.100',
		'preconfig: owner router: login kept');
	ok(u.network.voip == null && u.network.iptv.device == 'pon0.200', 'preconfig: owner router: no second interface on pon0.200');
	ok(c.acs.url == 'http://own.example.invalid/acs' && c.acs.username == 'own' && c.acs.password == 'own-fake' && c.main.mode == 'off' &&
		c.main.auto_mode == null, 'preconfig: owner router: own ACS and mode kept');

	/* a router whose WAN is not the fibre: the file is not used */
	pc_setup({ proto: 'dhcp', device: 'eth0' });
	before = sprintf('%J', uci());
	dm([], `--preconfig '${PCF}'`);
	ok(sprintf('%J', uci()) == before, 'preconfig: WAN on eth0: nothing changed');

	/* passthrough is on the fibre, but its login is the owner's */
	pc_setup({ proto: 'pppoept', device: 'pon0.100', downstream: 'lan1.100', username: 'owner@isp.example.invalid', password: 'owner-fake' });
	before = sprintf('%J', uci());
	dm([], `--preconfig '${PCF}'`);
	ok(sprintf('%J', uci()) == before, 'preconfig: passthrough: nothing changed');

	/* not a pre-configuration file; the switch off */
	pc_setup({ proto: 'dhcp', device: 'pon0' });
	fs.writefile(`${ROOT}/other.xml`, '<?xml version="1.0"?><VoIP/>');
	before = sprintf('%J', uci());
	dm([], `--preconfig '${ROOT}/other.xml'`);
	ok(sprintf('%J', uci()) == before, 'preconfig: another file: nothing changed');
	fx = uci();
	fx['g2425g-cwmp'].main.preconfig = '0';
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
	before = sprintf('%J', uci());
	dm([], `--preconfig '${PCF}'`);
	ok(sprintf('%J', uci()) == before, 'preconfig: main.preconfig 0: nothing changed');
}

/* identity: a hand-set SoftwareVersion is what the ACS sees (it was
 * ignored, so a "stock identity" still reported the OpenWrt revision) */
{
	const SV = `${IGD}DeviceInfo.SoftwareVersion`;

	reset(false);
	let r = dm([ { command: 'get', class: 'value', parameter: SV } ]);
	let rev = r[0]?.value;

	let fx = uci();
	fx['g2425g-cwmp'].identity.software_version = 'EXAMPLE-SW-1';
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
	r = dm([ { command: 'get', class: 'value', parameter: SV } ]);
	ok(r[0]?.value == 'EXAMPLE-SW-1' && rev != 'EXAMPLE-SW-1', `identity: manual SoftwareVersion reported (${sprintf('%J', r)})`);
}

/* identity from the factory record (ri) with a cloned ONU identity in
 * g2425g-gpon (a unit that replaces another ONT): the ACS's device ID
 * (OUI, serial) and HardwareVersion are the replaced unit's; a hand-set
 * g2425g-cwmp identity.oui still wins. Documentation values only. */
{
	const DI = `${IGD}DeviceInfo.`;
	const get = (p) => dm([ { command: 'get', class: 'value', parameter: DI + p } ])[0]?.value;
	const devid = () => dm([ { command: 'inform', class: 'device_id' } ])[0];

	reset(false);
	system(`mkdir -p '${ROOT}/proc' '${ROOT}/dev'`);
	fs.writefile(`${ROOT}/proc/mtd`, 'dev:    size   erasesize  name\nmtd12: 00040000 00020000 "ri"\n');
	let ri = [];
	for (let i = 0; i < 0x100; i++) push(ri, 0);
	let put = (off, s) => { for (let i = 0; i < length(s); i++) ri[off + i] = ord(s, i); };
	put(0x02, 'TEST');
	put(0x08, 'RIHW00000001');
	put(0x30, 'G-2425G-');
	put(0x4a, 'A');
	for (let i, b in [ 0x00, 0x00, 0x5e, 0x00, 0x53, 0x01 ]) ri[0x3e + i] = b;
	for (let i, b in [ 0x00, 0x00, 0x00, 0x01 ]) ri[0x58 + i] = b;
	fs.writefile(`${ROOT}/dev/mtd12`, join('', map(ri, (b) => chr(b))));

	let fx = uci();
	fx['g2425g-cwmp'].identity.source = 'ri';
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
	let d = devid();
	ok(d?.oui == '00005E' && d?.serial_number == 'TEST00000001' && get('HardwareVersion') == 'RIHW00000001',
		`identity ri: the unit's own OUI, serial and hardware version (${sprintf('%J', d)})`);

	fx['g2425g-gpon'] = { identity: { '.type': 'identity', '.index': 1, serial: 'test0a1b2c3d', hw_version: 'DOC-HW_1.0', oui: '00005f' } };
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
	d = devid();
	ok(d?.oui == '00005F' && d?.serial_number == 'TEST0A1B2C3D' && get('HardwareVersion') == 'DOC-HW_1.0' && get('ManufacturerOUI') == '00005F',
		`identity ri + cloned ONU identity: the replaced unit's OUI, serial, hardware version (${sprintf('%J', d)})`);

	fx['g2425g-gpon'].identity.oui = '00-00-5F';
	fx['g2425g-cwmp'].identity.oui = 'ABCDEF';
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
	ok(devid()?.oui == 'ABCDEF', 'identity ri: a hand-set g2425g-cwmp OUI wins; a malformed cloned OUI is ignored');
	fx['g2425g-cwmp'].identity.oui = '';
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));
	ok(devid()?.oui == '00005E', 'identity ri: malformed cloned OUI falls back to the unit\'s own');
}

/* ConnectionRequestURL: the port the listener and the firewall rule use
 * (cwmp.cr_port: 1-65535, else 7547), on main.interface (unset: wan) */
{
	const CR = `${IGD}ManagementServer.ConnectionRequestURL`;

	for (let t in [ [ 'abc', '7547' ], [ '70000', '7547' ], [ null, '7547' ], [ '8080', '8080' ] ]) {
		reset(false);
		let fx = uci();

		if (t[0] == null) delete fx['g2425g-cwmp'].connreq.port;
		else fx['g2425g-cwmp'].connreq.port = t[0];
		fx['g2425g-cwmp'].main.interface = '';
		fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));

		let r = dm([ { command: 'get', class: 'value', parameter: CR } ]);

		ok(r[0]?.value == `http://192.0.2.10:${t[1]}/`, `ConnectionRequestURL with connreq.port '${t[0]}' (${r[0]?.value})`);
	}
}

/* Upload: only the FileTypes cwmp.UPLOAD_TYPES names, matched exactly */
{
	reset(false);
	let fx = uci();

	fx['g2425g-cwmp'].main.mode = 'full';
	fs.writefile(`${ROOT}/uci.json`, sprintf('%J', fx));

	let r = dm([ { command: 'upload', url: 'http://192.0.2.1/up', file_type: '3 Vendor Configuration File' } ]);

	ok(r[0]?.fault_code == '9003', `Upload of a FileType not in the list: 9003 (${sprintf('%J', r)})`);
	r = dm([ { command: 'upload', url: 'http://192.0.2.1/up', file_type: 'X 2 Vendor Log File' } ]);
	ok(r[0]?.fault_code == '9003', `Upload of a FileType that only contains a listed one: 9003 (${sprintf('%J', r)})`);
}

system(`rm -rf '${ROOT}'`);
print(`g2425g-cwmp data model: ${passed} passed, ${failed} failed\n`);
exit(failed ? 1 : 0);
