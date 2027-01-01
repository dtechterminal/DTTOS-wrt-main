// Host test of the cortex.voice rpcd plugin's status (files/cortex-voice.uc)
// with stub uci, ubus and fs modules (stubs/): a router whose phone service
// runs, with one SIP account. Checks what the UI reads from it and records
// the commands one status call runs.
//   ucode -L stubs -L <mods> test-status.uc <plugin> <fake root>
'use strict';

import * as fs from 'fs';

const plugin = ARGV[0];
const root = ARGV[1];
let failed = 0, passed = 0;

function ok(cond, what) {
	if (cond) { passed++; return; }
	failed++;
	warn(`FAIL: ${what}\n`);
}

/* the files of a running phone service (fs.writefile: under the fake root) */
for (let d in [ '/usr/sbin', '/etc/init.d', '/var/run/asterisk', '/var/run/g2425g-voice',
		'/usr/lib/asterisk/modules', '/var/etc/g2425g-voice/asterisk', '/dev',
		'/proc/1', '/proc/1234', '/proc/self' ]) {
	let p = '';

	for (let c in split(substr(d, 1), '/'))
		fs.mkdir(p = `${p}/${c}`, 0755);
}
for (let f in [ '/usr/sbin/asterisk', '/etc/init.d/g2425g-voice', '/var/run/asterisk/asterisk.ctl',
		'/var/etc/g2425g-voice/asterisk/pjsip.conf', '/dev/en75xx-fxs0' ])
	fs.writefile(f, '');
for (let m in [ 'codec_ulaw.so', 'codec_alaw.so', 'codec_amr.so', 'codec_amrwb.so', 'res_srtp.so', 'cdr_custom.so' ])
	fs.writefile(`/usr/lib/asterisk/modules/${m}`, 'x');
fs.writefile('/var/run/g2425g-voice/render.json', sprintf('%J', {
	state: 'generated', lan_ip: '192.0.2.1', webphone: true,
	codecs: { sip0: { codecs: [ 'amrwb', 'amr', 'alaw', 'ulaw' ], auto: true, provider: 'jio' } }
}));
/* the processes: init and Asterisk (no easycwmpd) */
fs.writefile('/proc/1/comm', 'procd\n');
fs.writefile('/proc/1234/comm', 'asterisk\n');
fs.writefile('/proc/self/comm', 'ucode\n');
fs.writefile('/var/run/g2425g-voice/state.json', sprintf('%J', { state: 'running', time: 1 }));

global.UCI = {
	'g2425g-voice': {
		main: { '.type': 'main', enabled: '1', region: 'in' },
		webphone: { '.type': 'webphone', enabled: '1' },
		sip0: { '.type': 'account', enabled: '1', registrar: 'sip.example.net', user: '5550100', password: 'x' },
		line0: { '.type': 'line' }
	}
};
global.UBUS = {
	'network.interface dump': { interface: [ { interface: 'wan', proto: 'pppoe', up: true, 'ipv4-address': [ { address: '203.0.113.5' } ] } ] },
	'service list': { 'g2425g-voice': { instances: { asterisk: { running: true, pid: 1234 } } } }
};
global.POPEN = {
	'/usr/sbin/asterisk -rx "pjsip show registrations" 2>/dev/null':
		' sip0/sip:sip.example.net:5060                        sip0                        Registered        (exp. 3500s)\n',
	'/usr/sbin/asterisk -rx "http show status" 2>/dev/null': '/ws => Asterisk HTTP WebSocket\n'
};
global.system = function(cmd) { push(global.SPAWNS, cmd); return 0; };

const methods = loadfile(plugin)()['cortex.voice'];
const st = methods.status.call({ args: {} });

/* the UI's lists come from the router */
let cat = st.catalog;

ok(type(cat?.codecs) == 'array' && length(cat.codecs) == 11, 'status.catalog.codecs: every codec');
ok(cat?.codecs?.[0]?.id == 'evs' && cat.codecs[0].installed === false, 'status.catalog: EVS not installed');
ok(cat?.codecs?.[1]?.id == 'amrwb' && cat.codecs[1].installed === true, 'status.catalog: AMR-WB installed');
ok(length(cat?.providers ?? []) == 3 && length(cat?.regions ?? []) > 30, 'status.catalog: providers and regions');
ok(st.phone_port === false && st.service?.installed === false, 'status: no FXS stack, no phone port: no phone service');
ok(st.codecs?.ulaw === true && st.codecs?.evs === false, 'status.codecs: the installed map (older UIs read it)');
ok(st.accounts?.[0]?.offer?.provider_label == 'Jio', 'status: offer with the provider label');
ok(st.accounts?.[0]?.registration?.state == 'registered', 'status: registration from Asterisk');
ok(st.webphone?.websocket === true && st.webphone?.srtp === true, 'status: web phone websocket and SRTP');
ok(st.voice?.asterisk?.running === true && st.service?.running === true, 'status: Asterisk running');
ok(st.voice?.interfaces?.[0]?.name == 'wan', 'status: SIP interfaces');
ok(st.cwmp?.running === false, 'status: CWMP client not running');

const n = length(global.SPAWNS);

/* the tone region: set, or following the router's country */
ok(st.voice?.region == 'in' && st.voice?.region_set == 'in', 'status: a tone region that is set');
{
	delete global.UCI['g2425g-voice'].main.region;
	global.UCI.cortex = { setup: { '.type': 'setup', country: 'DE' } };
	let s = methods.status.call({ args: {} });
	ok(s.voice?.region == 'de' && s.voice?.region_set === '', 'status: an unset tone region follows the country');
	global.UCI['g2425g-voice'].main.region = 'in';
	s = methods.status.call({ args: {} });
	ok(s.voice?.region == 'in', 'status: a region of its own stays');
	delete global.UCI.cortex;
	splice(global.SPAWNS, n);
}

/* Asterisk's own answers need its CLI (4); the process checks do not */
ok(length(filter(global.SPAWNS, (c) => match(c, /^pidof /))) == 0, 'status: no pidof (processes from /proc)');
ok(n <= 4, `status: at most 4 commands (${n})`);

/* the rules and defaults Settings > Phone reads (the voice-ui contract) */
ok(cat?.webphone?.defaults?.port == '8089' && join(',', cat?.webphone?.port_reserved ?? []) == '80,443,8088', 'status.catalog.webphone');
ok(cat?.webphone?.user == 'webphone' && cat?.webphone?.ws_path == '/ws' && length(cat?.webphone?.test_extensions ?? []) == 2, 'status.catalog.webphone user, ws path, tests');
ok(cat?.number_re == '^[0-9+*#]{1,32}$' && cat?.callerid_re == cat?.number_re && cat?.line_re == '^line[0-9]$', 'status.catalog: number and line regexes');
ok(cat?.sip_port?.udp == '5060' && cat?.sip_port?.tls == '5061' && cat?.expiry?.min == 60 && cat?.expiry?.default == '3600', 'status.catalog: SIP port, expiry');
ok(cat?.call_log_max == 200 && cat?.default_line == 'line0' && cat?.tone_default == 'us' && cat?.tataplay_user_re == '^50([0-9]{10})$',
	'status.catalog: call log, line, tones, Tata Play user');
ok('registrar' in (cat?.account_fields ?? []) && !('qualify' in (cat?.account_fields ?? [])), 'status.catalog.account_fields');
ok(st.lines?.[0]?.device == 'EN75XX/0' && st.service?.line_device === true, 'status: line channel and device');
ok(st.softphone?.port == 5060, 'status: softphone port, the main.sip_port default');
ok(st.cwmp?.modes == null, 'status: no TR-069 rules without g2425g-cwmp');
ok('wan_bridge' in st.cwmp && st.cwmp.wan_bridge === null, 'status.cwmp.wan_bridge: sent, null without bridge mode');
ok('wan_passthrough' in st.cwmp && st.cwmp.wan_passthrough === null, 'status.cwmp.wan_passthrough: sent, null without passthrough');

print(`status: ${n} commands: ${join(' | ', global.SPAWNS)}\n`);
print(`status: ${length(global.UBUS_CALLS)} ubus calls: ${join(', ', global.UBUS_CALLS)}\n`);
/* with g2425g-cwmp: its rules and choices, and the settings it runs with */
/* passthrough: network.wan dials on the fibre VLAN, LAN 1 gets the address */
global.UCI.network = {
	wan: { '.type': 'interface', proto: 'pppoept', device: 'pon0.100', downstream: 'lan1.100', username: 'u@example.net', password: 'pt-secret' }
};
{
	const s = methods.status.call({ args: {} });
	const p = s.cwmp?.wan_passthrough;

	ok(p?.device == 'pon0.100' && p?.downstream == 'lan1.100' && join(',', p?.ports ?? []) == 'lan1.100,pon0.100' && s.cwmp.wan_bridge === null,
		`status.cwmp.wan_passthrough: the ports (${sprintf('%J', p)})`);
	ok(index(sprintf('%J', s), 'pt-secret') < 0, 'status: no PPPoE password in passthrough');
}

/* bridge mode: network.wan with proto none on a bridge of LAN 4 and the fibre */
global.UCI.network = {
	wan: { '.type': 'interface', proto: 'none', device: 'br-wan', username: 'u@example.net', password: 'x' },
	cfg0a: { '.type': 'device', type: 'bridge', name: 'br-wan', ports: [ 'lan4', 'pon0.100' ] }
};
{
	const b = methods.status.call({ args: {} }).cwmp?.wan_bridge;

	ok(b?.device == 'br-wan' && join(',', b?.ports ?? []) == 'lan4,pon0.100', `status.cwmp.wan_bridge: the bridge (${sprintf('%J', b)})`);
}
delete global.UCI.network;

global.UCI['g2425g-cwmp'] = {
	main: { '.type': 'cwmp', mode: 'provision', auto_mode: 'provision', datamodel: 'bogus' },
	acs: { '.type': 'acs', url: 'https://acs.example.net/x', periodic_enable: '1', verify_tls: '0' },
	identity: { '.type': 'identity' }
};
{
	const s2 = methods.status.call({ args: {} });
	const cw = s2.cwmp;

	ok(join(',', cw?.modes ?? []) == 'off,voice-only,provision,full', 'status.cwmp.modes');
	ok(cw?.inform?.min == 30 && cw?.inform?.voice_only_min == 300 && cw?.inform?.max == 604800 && cw?.inform?.default == 3600, 'status.cwmp.inform');
	ok(cw?.connreq_port?.default == 7547 && cw?.connreq_port?.max == 65535, 'status.cwmp.connreq_port');
	ok(type(cw?.acs_url_re) == 'string' && match('https://acs.example.net/x', regexp(cw.acs_url_re)) != null, 'status.cwmp.acs_url_re');
	ok(join(',', cw?.identity_sources ?? []) == 'ri,manual,openwrt' && cw?.identity_default == 'ri' && cw?.identity?.source == 'ri', 'status.cwmp identity');
	ok(cw?.push_window_h == 6 && cw?.provision_wait == 300, 'status.cwmp: push window, provisioning wait');
	ok(cw?.mode == 'provision' && cw?.provisioning?.waiting === true && cw?.provisioning?.done === false, 'status.cwmp: waiting for the login');
	ok(cw?.datamodel == 'igd' && cw?.interface == 'wan' && cw?.acs?.discovery == 'manual', 'status.cwmp: settings normalised as the client runs them');
	ok(cw?.acs?.verify_tls === false && cw?.acs?.periodic_enable === true && cw?.acs?.host == 'acs.example.net', 'status.cwmp.acs');
}

/* set_acs_preset: the JioFiber preset, staged through rpcd's uci calls */
{
	const cw = methods.status.call({ args: {} }).cwmp;

	ok(join(',', cw?.presets ?? []) == 'jio,hathway' && cw?.preset_info?.hathway?.login == 'user' && cw?.preset_info?.hathway?.stock === false && cw?.preset == null && type(cw?.serial_re) == 'string', `status.cwmp presets (${sprintf('%J', cw?.presets)})`);

	let calls = [], reply = null;
	global.UBUS_DEFER = (o, m, a, cb) => { push(calls, [ o, m, a ]); return cb(0); };

	let bad = methods.set_acs_preset.call({ args: { preset: 'jio', serial: 'a b', password: 'x' }, reply: (r) => (reply = r) });

	ok(bad?.ok === false && bad?.error == 'invalid preset' && !length(calls), 'set_acs_preset: a bad serial is refused, nothing staged');
	methods.set_acs_preset.call({ args: { preset: 'jio', serial: 'TEST0001', password: 'pw-example', commit: true }, reply: (r) => (reply = r) });
	let set = {};

	for (let c in calls)
		if (c[1] == 'set') set[c[2].section] = c[2].values;
	ok(reply?.ok === true && set.main?.mode == 'provision' && set.main?.unknown_empty == '1' && set.main?.preset == 'jio' &&
		set.acs?.username == 'TEST0001' && set.acs?.address != null && set.identity?.source == 'manual' && set.identity?.serial_number == 'TEST0001' &&
		calls[length(calls) - 1]?.[1] == 'commit', `set_acs_preset: main, acs and identity staged, then committed (${length(calls)} calls)`);

	/* Hathway: the login typed in, or the one of this unit's stock firmware */
	let preset = (args) => {
		calls = []; set = {};
		let r = methods.set_acs_preset.call({ args: { preset: 'hathway', ...args }, reply: (x) => (reply = x) });

		for (let c in calls)
			if (c[1] == 'set') set[c[2].section] = c[2].values;
		return r;
	};
	ok(preset({})?.error == 'invalid preset' && !length(calls), 'set_acs_preset hathway: no login and no stock one is refused');
	preset({ username: 'user-example', password: 'pw-example' });
	ok(set.acs?.username == 'user-example' && set.main?.preset == 'hathway', 'set_acs_preset hathway: a typed login');

	let dir = '';
	for (let c in [ 'usr', 'libexec', 'g2425g-cwmp', 'stock' ])
		fs.mkdir(dir = `${dir}/${c}`, 0755);
	fs.open(`${dir}/hathway`, 'w', 0755)?.close();
	global.POPEN[`${dir}/hathway 2>/dev/null`] = '{ "username": "stock-user", "password": "stock-pw", "identity": { "product_class": "BOX" } }\n';
	let st = methods.status.call({ args: {} });

	ok(st.cwmp?.preset_info?.hathway?.stock === true && index(sprintf('%J', st), 'stock-pw') < 0 && index(sprintf('%J', st), 'stock-user') < 0,
		'status.cwmp: a stock login is there, never shown');
	preset({});
	ok(set.acs?.username == 'stock-user' && set.acs?.password == 'stock-pw' && set.identity?.product_class == 'BOX', 'set_acs_preset hathway: the stock login');
	preset({ username: 'mine', password: 'pw-example' });
	ok(set.acs?.username == 'mine' && set.identity?.product_class == null, 'set_acs_preset hathway: a typed login goes first');

	/* another ACS: the preset's address and rules go */
	global.UCI['g2425g-cwmp'].main.preset = 'jio';
	global.UCI['g2425g-cwmp'].main.keep_wan = '1';
	global.UCI['g2425g-cwmp'].acs.address = '192.0.2.9';
	calls = [];
	methods.set_acs.call({ args: { url: 'https://acs.example.net/' }, reply: (r) => (reply = r) });
	let del = {};

	for (let c in calls)
		if (c[1] == 'delete') del[c[2].section] = c[2].options;
	ok('address' in (del.acs ?? []) && 'preset' in (del.main ?? []) && 'keep_wan' in (del.main ?? []), `set_acs: another URL ends the preset (${sprintf('%J', del)})`);
}

print(`g2425g-voice status: ${passed} passed, ${failed} failed\n`);
exit(failed ? 1 : 0);
