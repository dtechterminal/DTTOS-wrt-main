// Host tests for g2425g.voice: fixtures/*.json -> expected/<name>/<file>.
// Run through ./run.sh (UPDATE=1 rewrites the expected files).
'use strict';

import * as fs from 'fs';
import * as voice from 'g2425g.voice';

const dir = ARGV[0];
const update = ARGV[1] == 'update';
let failed = 0, passed = 0;

function ok(cond, what) {
	if (cond) { passed++; return; }
	failed++;
	warn(`FAIL: ${what}\n`);
}

const stock = {
	stock_indications: fs.readfile(`${dir}/fixtures/stock-indications.conf`),
	stock_asterisk: fs.readfile(`${dir}/fixtures/stock-asterisk.conf`),
	etcdir: '/var/etc/g2425g-voice/asterisk'
};

/* _opts from the fixture; _resolve: host -> { v4, v6 }, the DNS answers */
function fopts(cfg) {
	let o = { ...stock, ...(cfg._opts ?? {}) };

	if (cfg._resolve)
		o.resolve = (h) => cfg._resolve[h];
	return o;
}

for (let f in sort(fs.lsdir(`${dir}/fixtures`))) {
	let m = match(f, /^(.*)\.json$/);
	if (!m) continue;

	let name = m[1];
	let cfg = json(fs.readfile(`${dir}/fixtures/${f}`));
	let r = voice.render(cfg, fopts(cfg));
	let out = { ...r.files, 'summary.json': sprintf('%.J\n', { accounts: r.accounts, lines: r.lines, warnings: r.warnings }) };
	let edir = `${dir}/expected/${name}`;

	if (update) {
		fs.mkdir(edir);
		for (let old in fs.lsdir(edir) ?? []) fs.unlink(`${edir}/${old}`);
		for (let fn, t in out) fs.writefile(`${edir}/${fn}`, t);
		print(`updated ${name}\n`);
		continue;
	}

	let want = fs.lsdir(edir) ?? [];

	ok(length(want) == length(out), `${name}: file set (${join(',', sort(keys(out)))} vs ${join(',', sort(want))})`);
	for (let fn, t in out)
		ok(fs.readfile(`${edir}/${fn}`) == t, `${name}/${fn} differs from expected`);
}

/* the summary never carries a field value, only names */
let inv = voice.render(json(fs.readfile(`${dir}/fixtures/invalid.json`)), stock);
ok(!match(join('\n', inv.warnings), /fake|leading|bad host/), 'warnings leak a value');
ok(length(inv.accounts) == 1 && inv.accounts[0] == 'sip3', 'only the valid enabled account is rendered');

/* identify: an IMS domain that does not resolve must not take the outbound
 * proxy's match with it (Asterisk drops a whole identify on one bad name) */
let ims_cfg = { main: { enabled: '1', wan_interface: 'voip6' }, lines: { line0: { enabled: '1' } },
	accounts: { sip0: { enabled: '1', registrar: 'ims.example.invalid', outbound_proxy: '2001:db8:5::3', ip_version: '6',
		user: '+910000000001', auth_user: '+910000000001@ims.example.invalid', password: 'fake-pw', line: 'line0' } } };
let imr = voice.render(ims_cfg, { ...stock, wan6: { ip: '2001:db8:7::10' }, resolve: () => null });
let imp = imr.files['pjsip.conf'];
ok(index(imp, 'type=identify\nendpoint=sip0\nmatch=2001:db8:5::3\n') >= 0 && index(imp, 'match=ims.example.invalid') < 0,
	`identify keeps the proxy address only: ${substr(imp, index(imp, 'type=identify'), 80)}`);
ok(length(filter(imr.warnings, (w) => match(w, /ims\.example\.invalid does not resolve: incoming calls are matched by 2001:db8:5::3 only/))) == 1, 'unresolved IMS domain: a warning');
let imr2 = voice.render(ims_cfg, { ...stock, wan6: { ip: '2001:db8:7::10' }, resolve: () => ({ v4: false, v6: true }) });
ok(index(imr2.files['pjsip.conf'], 'match=ims.example.invalid\nmatch=2001:db8:5::3\n') >= 0, 'resolvable names stay in identify');

/* the web phone: skipped (with a warning) unless everything it needs is there */
let wpf = json(fs.readfile(`${dir}/fixtures/webphone.json`));
let wpo = fopts(wpf);
let wp_warn = (cfg, o) => join('\n', voice.render(cfg, o).warnings);
ok(match(wp_warn(wpf, { ...wpo, webrtc: { ...wpo.webrtc, srtp: false } }), /webphone: Asterisk has no SRTP/), 'web phone: no SRTP, skipped');
ok(match(wp_warn(wpf, { ...wpo, webrtc: null }), /webphone: no TLS certificate/), 'web phone: no certificate, skipped');
ok(match(wp_warn({ ...wpf, webphone: { enabled: '1' } }, wpo), /webphone: no password yet/), 'web phone: no password, skipped');
ok(match(wp_warn({ ...wpf, webphone: { ...wpf.webphone, extension: '600' } }, wpo), /webphone: invalid \(extension\)/), 'web phone: test extension refused');
ok(match(wp_warn({ ...wpf, webphone: { ...wpf.webphone, port: '443' } }, wpo), /webphone: invalid \(port\)/), 'web phone: web UI port refused');
ok(match(wp_warn(wpf, { ...wpo, lan: null }), /webphone: no LAN address/), 'web phone: no LAN address, skipped');
ok(!match(voice.render(wpf, wpo).files['http.conf'], /tls(cipher|disablev|clientmethod|servercipherorder)|sslcipher/),
	'web phone: no TLS cipher or version override (OpenSSL defaults, X25519MLKEM768)');
let wp_off = voice.render({ ...wpf, webphone: { ...wpf.webphone, enabled: '0' } }, wpo);
let wp_none = voice.render({ ...wpf, webphone: null }, wpo);
ok(wp_off.files['pjsip.conf'] == wp_none.files['pjsip.conf'] && wp_off.files['extensions.conf'] == wp_none.files['extensions.conf'] &&
	wp_off.files['http.conf'] == wp_none.files['http.conf'] && index(wp_off.files['http.conf'], 'enabled=no') >= 0 &&
	index(wp_off.files['modules.conf'], 'noload=res_http_websocket.so') >= 0, 'web phone off: output as without it');
let wp_on = voice.render(wpf, wpo);
ok(wp_on.webphone && index(wp_on.files['modules.conf'], 'websocket') < 0, 'web phone on: websocket modules load');
ok(index(wp_on.files['extensions.conf'], 'fake-web-pw') < 0, 'web phone password not in the dialplan');

/* passwords: ';' escaped, nothing else changed */
let b = voice.render(json(fs.readfile(`${dir}/fixtures/basic.json`)), stock).files['pjsip.conf'];
ok(index(b, 'password=fake\\;pass\\word\n') >= 0, 'password escaping');
ok(index(voice.render(json(fs.readfile(`${dir}/fixtures/basic.json`)), stock).files['extensions.conf'], 'fake') < 0, 'password in dialplan');

/* FXS line, binding, softphone (fixtures with _opts) */
function fx(name) {
	let cfg = json(fs.readfile(`${dir}/fixtures/${name}.json`));

	return voice.render(cfg, fopts(cfg));
}

let sp = fx('softphone-only');
ok(index(sp.files['en75xx.conf'], 'device=/dev/en75xx-fxs0\ncontext=line0-out\n') >= 0, 'en75xx: device and context');
ok(index(sp.files['en75xx.conf'], 'hardware_tones=no\n') >= 0 && index(sp.files['en75xx.conf'], 'immediate=no\nextension=s\n') >= 0, 'en75xx: proven options');
ok(index(sp.files['pjsip.conf'], '[transport-lan]\ntype=transport\nprotocol=udp\nbind=192.168.1.254:5060\n') >= 0, 'softphone-only: SIP bound to the LAN address');
ok(index(sp.files['pjsip.conf'], 'permit=192.168.1.0/24') >= 0, 'softphone-only: LAN ACL');
ok(index(sp.files['pjsip.conf'], 'type=registration') < 0, 'softphone-only: no registration');
let ac = voice.render(json(fs.readfile(`${dir}/fixtures/basic.json`)), { ...stock, etcdir: "/var/etc/g2425g-voice/asterisk" }).files["asterisk.conf"];
ok(match(ac, /\n\[directories\]\n/) && !match(ac, /\(!\)/), "asterisk.conf: [directories] is a real section, not a template");
ok(index(ac, "astetcdir => /var/etc/g2425g-voice/asterisk\n") >= 0 && index(ac, "astetcdir => /etc/asterisk") < 0, "asterisk.conf: astetcdir points at the generated dir");
/* issue #78: one active [directories] (the stock template and its preamble
 * gone), every path from g2425g.voice, the other stock sections kept */
function dirs_ok(text, what) {
	let lines = split(text, '\n');
	let secs = filter(map(lines, (l) => match(l, /^[ \t]*\[[^\]]*\].*/)), (m) => m != null);
	let d = filter(secs, (m) => match(m[0], /directories/));

	ok(length(d) == 1 && d[0][0] == '[directories]', `${what}: exactly one active [directories] section`);
	ok(!match(text, /\(!\)/), `${what}: no template marker left`);
	ok(length(filter(lines, (l) => match(l, /^astetcdir[ \t]*=>/))) == 1 &&
		index(text, `\nastetcdir => ${voice.ETC_DIR}\n`) >= 0, `${what}: astetcdir is voice.ETC_DIR`);
	ok(index(text, `\nastmoddir => ${voice.MODULE_DIR}\n`) >= 0, `${what}: astmoddir is voice.MODULE_DIR`);
	ok(index(text, `\nastrundir => ${replace(voice.ASTERISK_CTL, /\/[^\/]*$/, '')}\n`) >= 0, `${what}: astrundir holds voice.ASTERISK_CTL`);
	ok(!match(text, /(^|\n)ast(cache|varlib|db|key|data|agi|spool|log|sbin)dir/), `${what}: the other directories stay at the package defaults`);
	/* the [directories] lines come before the next section */
	let body = split(text, '[directories]\n')[1] ?? '';
	ok(index(split(body, '\n[')[0], `astetcdir => ${voice.ETC_DIR}`) >= 0, `${what}: astetcdir is inside [directories]`);
}
let ar = voice.render(json(fs.readfile(`${dir}/fixtures/basic.json`)), { ...stock, etcdir: null });
dirs_ok(ar.files['asterisk.conf'], 'asterisk.conf from the Asterisk 23 stock file');
ok(index(ar.files['asterisk.conf'], '\n[options]\n') >= 0 && match(ar.files['asterisk.conf'], /\ndocumentation_language = en_US/), 'asterisk.conf: the stock [options] kept');
let an = voice.render(json(fs.readfile(`${dir}/fixtures/basic.json`)), { ...stock, stock_asterisk: null }).files['asterisk.conf'];
dirs_ok(an ?? '', 'asterisk.conf without a stock file');
let au = voice.render(json(fs.readfile(`${dir}/fixtures/basic.json`)),
	{ ...stock, stock_asterisk: '[directories]\nastetcdir => /var/etc/g2425g-voice/asterisk\n\n[options]\nverbose = 3\n' }).files['asterisk.conf'];
dirs_ok(au, 'asterisk.conf from a stock file already edited by hand');
ok(index(au, '[options]\nverbose = 3\n') >= 0, 'asterisk.conf: a hand-edited [options] kept');
ok(index(sp.files['modules.conf'], 'noload=res_pjsip_outbound_registration.so') >= 0, 'softphone-only: outbound registration not loaded');
ok(index(sp.files['extensions.conf'], 'exten => 200,1,Dial(EN75XX/0,30)') >= 0, 'softphone dials 200 to ring the handset');
ok(index(sp.files['extensions.conf'], 'exten => 100,1,Dial(PJSIP/softphone,30)') >= 0, 'handset dials 100 to ring the softphone');
ok(index(sp.files['extensions.conf'], 'exten => 600,1') >= 0 && index(sp.files['extensions.conf'], 'PlayTones(1004)') >= 0, 'echo and tone test extensions');
ok(index(sp.files['extensions.conf'], 'fake-soft-pw') < 0 && index(sp.files['en75xx.conf'], 'fake') < 0, 'softphone password only in pjsip.conf');
ok(sp.softphone == true, 'softphone rendered');

let adv = fx('advanced');
ok(index(adv.files['pjsip.conf'], 'bind=198.51.100.2:5060') < 0 && index(adv.files['pjsip.conf'], '[transport-wan-tcp]\ntype=transport\nprotocol=tcp\nbind=198.51.100.2:5070\n') >= 0, 'accounts bind to the WAN address');
ok(index(adv.files['pjsip.conf'], 'media_address=198.51.100.2\nbind_rtp_to_media_address=yes') >= 0, 'account RTP on the WAN address');
ok(index(adv.files['pjsip.conf'], 'type=acl') < 0, 'no LAN ACL when accounts exist');
ok(index(adv.files['pjsip.conf'], 'bind=0.0.0.0') < 0, 'nothing binds to 0.0.0.0 with bind=lan');
ok(index(adv.files['pjsip.conf'], `[transport-wan-tls]\ntype=transport\nprotocol=tls\nbind=198.51.100.2:5071\n` +
	`method=${voice.SIP_TLS_METHOD}\nverify_server=yes\nca_list_file=${voice.CA_BUNDLE}\n`) >= 0 &&
	voice.SIP_TLS_METHOD == 'sslv23' && !match(adv.files['pjsip.conf'], /ca_list_path|method=tlsv|cipher=|curves=/),
	'TLS transport: TLS 1.2 and 1.3 (sslv23), CA bundle file, OpenSSL default groups');
ok(index(adv.files['extensions.conf'], 'exten => 201,1,Dial(EN75XX/0,30)') >= 0 && index(adv.files['extensions.conf'], 'exten => 101,1,Dial(PJSIP/softphone,30)') >= 0, 'softphone extensions configurable');

let bas = fx('basic');
ok(index(bas.files['pjsip.conf'], 'transport-wan') < 0 && length(filter(bas.warnings, (w) => match(w, /no IPv4 address on interface wan/))) == 1, 'no WAN: accounts on the LAN transport, with a warning');
ok(index(bas.files['extensions.conf'], '[from-sip0]\nexten => _[0-9a-zA-Z*#+].,1,Dial(EN75XX/0,60)') >= 0, 'inbound rings EN75XX/0');

/* codecs: AMR-WB is amr-wb to Asterisk; the default "auto" follows the
 * provider (documentation values for names and an example ASN) */
{
	let cfg = json(fs.readfile(`${dir}/fixtures/basic.json`));
	let acc = cfg.accounts[keys(cfg.accounts)[0]];
	let L = { ...stock, lan: { ip: '192.168.1.254', cidr: '192.168.1.0/24' } };
	let allow = (r) => match(r.files['pjsip.conf'], /\nallow=([^\n]*)\noutgoing_call_offer_pref=local_merge\nincoming_call_offer_pref=local\n/)?.[1];

	delete acc.codec;
	let d = voice.render(cfg, L);
	ok(allow(d) == 'amr-wb,amr,alaw,ulaw' && d.codecs[keys(cfg.accounts)[0]].auto === true,
		'auto, provider unknown: amr-wb, amr, alaw, ulaw');
	ok(allow(voice.render(cfg, { ...L, isps: [ { asn: 64496, name: 'Example Net' }, { asn: 55836, name: null } ] })) == 'evs,amr-wb,amr,alaw,ulaw',
		'auto, Jio by the ISP AS number: evs, amr-wb, amr, alaw, ulaw');
	ok(allow(voice.render(cfg, { ...L, isps: [ { asn: null, name: 'Bharti Airtel Ltd' } ] })) == 'evs,amr-wb,amr,alaw,ulaw',
		'auto, Airtel by the ISP name');
	let tp = voice.render(cfg, { ...L, isps: [ { asn: null, name: 'Tata Play Fiber' } ] });
	ok(allow(tp) == 'ulaw,alaw' && tp.codecs[keys(cfg.accounts)[0]].provider == 'tataplay', 'auto, Tata Play Fiber: G.711 only');
	ok(voice.provider({ registrar: 'IMS.Example.Jio.com' }, [ { name: 'Tata Play Fiber' } ]) == 'jio' &&
	   voice.provider({ outbound_proxy: 'sbc.example.airtel.in' }, null) == 'airtel' &&
	   voice.provider({ registrar: 'notjio.com.example' }, []) == null &&
	   voice.provider({ registrar: 'sip.example.net' }, [ 'junk', { asn: '134674' } ]) == 'tataplay',
		'provider: server names first, then the ISP');
	ok(allow(voice.render(cfg, { ...L, isps: [ { asn: 55836 } ], codecs: { ulaw: true, alaw: true, amr: true, amrwb: true, evs: false } })) == 'amr-wb,amr,alaw,ulaw' &&
	   !length(filter(voice.render(cfg, { ...L, isps: [ { asn: 55836 } ], codecs: { ulaw: true, alaw: true, amr: true, amrwb: true, evs: false } }).warnings, (w) => match(w, /left out/))),
		'auto: a codec without its module (EVS) is left out quietly');
	ok(voice.validate_account({ codec: 'auto' }).value.codec[0] == 'auto' && voice.validate_account({}).value.codec[0] == 'auto' &&
	   length(voice.validate_account({ codec: 'auto alaw' }).errors) == 1, 'codec auto: alone only, and the default');

	acc.codec = [ 'evs', 'amrwb', 'amr', 'alaw', 'ulaw' ];
	let f = voice.render(cfg, { ...L, codecs: { ulaw: true, alaw: true, amr: true, amrwb: false, evs: false } });
	ok(index(f.files['pjsip.conf'], 'allow=amr,alaw,ulaw\n') >= 0 &&
		length(filter(f.warnings, (w) => match(w, /evs, amrwb left out: their codec modules are not installed/))) == 1,
		'a chosen list: codecs without a module are left out, with a warning');

	acc.codec = [ 'evs' ];
	let g = voice.render(cfg, { ...stock, lan: { ip: '192.168.1.254', cidr: '192.168.1.0/24' }, codecs: { evs: false, ulaw: true, alaw: true } });
	ok(index(g.files['pjsip.conf'], 'allow=alaw,ulaw\n') >= 0 && length(filter(g.warnings, (w) => match(w, /no codec left, using G.711/))) == 1,
		'no codec left: G.711');

	acc.codec = 'amrwb alaw';
	ok(index(voice.render(cfg, { ...stock, lan: { ip: '192.168.1.254', cidr: '192.168.1.0/24' } }).files['pjsip.conf'], 'allow=amr-wb,alaw\n') >= 0,
		'amrwb maps to the amr-wb format');
}

/* the provider of the configuration file the fibre network pushed */
ok(voice.preconfig_provider([ 'EXAMPLE01', 'PRETSKY005' ]) == 'tataplay' && voice.preconfig_provider([ 'PRETSKY' ]) == null &&
   voice.preconfig_provider([]) == null && voice.preconfig_provider(null) == null && voice.preconfig_provider([ 1, null ]) == null,
	'preconfig_provider: by the pushed file name');

/* the call trace: on by default; the SIP logger only, never the dialplan */
{
	ok(index(bas.files['logger.conf'], 'calltrace.log => verbose\n') >= 0 &&
		index(bas.files['cli.conf'], '[startup_commands]\npjsip set logger method INVITE = fully-booted\npjsip set logger methodadd ACK = fully-booted\n') >= 0 &&
		index(bas.files['cli.conf'], 'REGISTER') < 0 && index(bas.files['cli.conf'], 'OPTIONS') < 0,
		'call trace: SIP logger for call requests only');

	let cfg = json(fs.readfile(`${dir}/fixtures/basic.json`));
	cfg.main.call_trace = '0';
	let o = voice.render(cfg, { ...stock, lan: { ip: '192.168.1.254', cidr: '192.168.1.0/24' } });
	ok(index(o.files['logger.conf'], 'calltrace') < 0 && index(o.files['cli.conf'], 'startup_commands') < 0 &&
		o.files['extensions.conf'] == bas.files['extensions.conf'],
		'call_trace=0: no trace, and the same dialplan as with it');
}

let anyr = fx('bind-any');
ok(index(anyr.files['pjsip.conf'], 'bind=0.0.0.0:5060') >= 0 && index(anyr.files['pjsip.conf'], 'media_address') < 0, 'bind=any');
ok(index(anyr.files['extensions.conf'], 'exten => 600,') < 0, 'test extensions can be turned off');
ok(index(anyr.files['en75xx.conf'], 'immediate=yes\n') >= 0 && index(anyr.files['extensions.conf'], 'exten => s,1,NoOp(hotline)\n same => n,Goto(600,1)') >= 0, 'hot line');

let nolan = voice.render({ main: { enabled: '1' }, lines: { line0: { enabled: '1' } } }, stock);
ok(index(nolan.files['pjsip.conf'], 'bind=127.0.0.1:5060') >= 0, 'no LAN address: loopback only');

ok(length(voice.validate_softphone({ extension: '600' }).errors) == 1, 'softphone extension cannot be 600');
ok(length(voice.validate_softphone({ extension: '100', line_extension: '100' }).errors) == 1, 'softphone extensions must differ');

/* field checks */
const cases = [
	[ { enabled: '1', registrar: 'a.example.invalid', user: '1000' }, [] ],
	[ { enabled: '1', registrar: '', user: '1000' }, [ 'registrar' ] ],
	[ { enabled: '0', registrar: '', user: '' }, [] ],
	[ { registrar: 'x..y' }, [ 'registrar' ] ],
	[ { registrar: '300.1.1.1' }, [ 'registrar' ] ],
	[ { registrar: '[2001:db8::1]' }, [] ],
	[ { user: '1000;x' }, [ 'user' ] ],
	[ { user: '1000\n' }, [ 'user' ] ],
	[ { auth_user: 'a@b.c' }, [] ],
	[ { password: 'a\nb' }, [ 'password' ] ],
	[ { password: 'trailing ' }, [ 'password' ] ],
	[ { password: 'p;a"s$s{w}o#rd' }, [] ],
	[ { display_name: 'A "B"' }, [ 'display_name' ] ],
	[ { display_name: 'Röhm Haus' }, [] ],
	[ { transport: 'SCTP' }, [ 'transport' ] ],
	[ { transport: 'TLS' }, [] ],
	[ { expiry: '30' }, [ 'expiry' ] ],
	[ { codec: 'alaw,ulaw' }, [] ],
	[ { codec: 'evs,amr,ulaw' }, [] ],
	[ { codec: 'alaw speex' }, [ 'codec' ] ],
	[ { dtmf_mode: 'rfc2833' }, [ 'dtmf_mode' ] ],
	[ { registrar_port: '70000' }, [ 'registrar_port' ] ],
	[ { src_password: 'tr069', src_bogus: 'manual' }, [ 'src_bogus' ] ],
	[ { src_user: 'isp' }, [ 'src_user' ] ]
];

for (let c in cases) {
	let e = sort(keys(voice.validate_account(c[0]).errors));
	ok(join(',', e) == join(',', c[1]), `validate_account(${c[0]}) -> ${e}, want ${c[1]}`);
}

ok(voice.validate_account({ transport: 'TLS' }).value.transport == 'tls', 'transport normalised');
ok(join(',', voice.validate_account({ codec: 'ULAW, alaw ulaw' }).value.codec) == 'ulaw,alaw', 'codec normalised');
ok(voice.region_from_iso('GB') == 'uk' && voice.region_from_iso('IN') == 'in' && voice.region_from_iso('ZZ') == null, 'region from ISO');
ok(voice.region_to_iso('uk') == 'GB', 'region to ISO');
ok(voice.field_source({ source: 'tr069', src_password: 'manual' }, 'password') == 'manual', 'field source override');
ok(voice.field_source({ source: 'tr069' }, 'user') == 'tr069', 'field source default');
ok(voice.field_source({}, 'user') == 'manual', 'field source fallback');
ok(length(voice.validate_main({ rtp_start: '20000', rtp_end: '10000' }).errors) == 1, 'rtp range');
ok(voice.validate_line({ callerid_number: '12a' }).errors.callerid_number != null, 'line callerid number');

/* "pjsip show registrations" (Asterisk 23 layout, fake hosts) */
const REGS = ' <Registration/ServerURI..............................>  <Auth....................>  <Status.......>\n' +
	'==========================================================================================\n' +
	'\n' +
	' sip0/sip:sip.example.invalid:5060                       sip0-auth                   Registered        (exp. 3540s)\n' +
	' ims-jio/sips:ims.example.invalid                        ims-jio-auth                Rejected\n' +
	' Sip_2/sip:[2001:db8::1]:5060                            Sip_2-auth                  Unregistered\n' +
	'\n' +
	'Objects found: 3\n';
let regs = voice.parse_registrations(REGS);
ok(join(',', sort(keys(regs))) == 'Sip_2,ims-jio,sip0', `parse_registrations ids: ${keys(regs)}`);
ok(regs.sip0?.state == 'registered' && regs.sip0?.expires == 3540 && regs.sip0?.server_uri == 'sip:sip.example.invalid:5060', 'parse_registrations: registered line');
ok(regs['ims-jio']?.state == 'rejected' && regs['ims-jio']?.expires == null && regs['ims-jio']?.server_uri == 'sips:ims.example.invalid', 'parse_registrations: hyphenated id, no expiry');
ok(regs.Sip_2?.state == 'unregistered', 'parse_registrations: IPv6 server');
ok(length(voice.parse_registrations('No objects found.\n')) == 0 && length(voice.parse_registrations(null)) == 0, 'parse_registrations: empty');

/* contacts (qualify) and reachable(): a registered account whose server
 * stopped answering OPTIONS is reported unreachable */
const CONTACTS = '\n' +
	'  Contact:  <Aor/ContactUri..............................> <Hash....> <Status> <RTT(ms)..>\n' +
	'==========================================================================================\n\n' +
	'  Contact:  sip0/sip:sip.example.invalid:5060                  8f1e2c3d4a Unavail          nan\n' +
	'  Contact:  Sip_2/sip:[2001:db8::1]:5060                       0a1b2c3d4e Avail         12.345\n' +
	'  Contact:  multi/sip:a.example.invalid:5060                   1111111111 Unavail          nan\n' +
	'  Contact:  multi/sip:b.example.invalid:5060                   2222222222 Avail          9.000\n' +
	'\nObjects found: 4\n';
let cts = voice.parse_contacts(CONTACTS);
ok(cts.sip0 == 'unavail' && cts.Sip_2 == 'avail' && cts.multi == 'avail' && length(cts) == 3, `parse_contacts: ${cts}`);
ok(length(voice.parse_contacts(null)) == 0 && length(voice.parse_contacts('No objects found.\n')) == 0, 'parse_contacts: empty');
let rr = voice.reachable(regs, cts);
ok(rr.sip0.state == 'unreachable' && rr.sip0.expires == 3540 && regs.sip0.state == 'registered', 'reachable: registered + unavail -> unreachable (input untouched)');
ok(rr['ims-jio'].state == 'rejected' && rr.Sip_2.state == 'unregistered', 'reachable: other states unchanged');
ok(voice.reachable(regs, {}).sip0.state == 'registered' && voice.reachable(regs, null).sip0.state == 'registered', 'reachable: no qualify data keeps registered');
ok(voice.reachable(null, cts) == null, 'reachable: Asterisk not running');
ok(voice.reachable(regs, cts, {}).sip0.state == 'registered', 'reachable: a server never seen answering OPTIONS stays registered');
ok(voice.reachable(regs, cts, { sip0: true }).sip0.state == 'unreachable', 'reachable: a server that answered before and stopped is unreachable');
{
	const REG = { sip0: { state: 'registered' }, sip1: { state: 'registered' } };
	const UP = { sip0: 'avail', sip1: 'unavail' }, DOWN = { sip0: 'unavail', sip1: 'unavail' };
	const T = 100, LATER = T + voice.ANSWERED_AFTER;
	let a1 = voice.answered_update(null, UP, REG, T);
	ok(a1?.sip0 === T && !('sip1' in a1), 'answered_update: registered and avail, the time starts');
	ok(voice.reachable(REG, DOWN, a1).sip0.state == 'registered', 'reachable: one answer does not prove that a server answers OPTIONS');
	ok(voice.answered_update(a1, UP, REG, LATER - 1) == null, 'answered_update: too early, no write');
	let a2 = voice.answered_update(a1, UP, REG, LATER);
	ok(a2?.sip0 === true && a1.sip0 === T, 'answered_update: still avail later, it joins (input untouched)');
	ok(voice.answered_update(a2, DOWN, REG, LATER + 1) == null, 'answered_update: nothing new, no write');
	ok(voice.reachable(REG, DOWN, a2).sip0.state == 'unreachable', 'reachable: a server that kept answering and stopped is unreachable');

	/* Airtel (g2425g-openwrt#233): answers before the registration, never after it */
	ok(voice.answered_update({}, UP, { sip0: { state: 'unregistered' } }, T) == null, 'answered_update: an answer before the registration does not count');
	let a3 = voice.answered_update(a1, DOWN, REG, T + voice.QUALIFY_FREQUENCY);
	ok(a3 != null && !('sip0' in a3), 'answered_update: silent once registered, the time is dropped');
	ok(voice.reachable(REG, DOWN, a3).sip0.state == 'registered', 'reachable: and the account stays registered');
	ok(voice.answered_update(a3, UP, REG, LATER)?.sip0 === LATER, 'answered_update: the next time starts over');
}

/* IMS handoff (g2425g-ims sip.env -> cortex.ims fragment); fake data only */
const ENV = 'SIP_AUTH_USER=fakeuser\nSIP_PASSWORD=fake-ims-pw\nSIP_REALM=ims.example.invalid\n' +
	'PUBLIC_ID=fakeuser@ims.example.invalid\nREGISTRAR_HOST=ims.example.invalid\n' +
	'PROXY_HOST=pcscf.example.invalid:5068\nDEVICE_MSISDN=\nDEVICE_TOKEN=<urn:uuid:00000000-0000-0000-0000-000000000000>\n';
let ims_mod = null;
try { ims_mod = loadstring("import * as m from 'cortex.ims'; return m;", { raw_mode: true })(); } catch (e) {}
ok(ims_mod != null, 'cortex.ims loads (run.sh links packages/g2425g-ims/files/ims.uc)');
let frag = ims_mod?.jio_pjsip_fragment;

/* IMS off: render() output is byte-identical to a render without the option */
for (let n in [ 'basic', 'advanced', 'softphone-only', 'bind-any' ]) {
	let cfg = json(fs.readfile(`${dir}/fixtures/${n}.json`));
	let o = { ...stock, ...(cfg._opts ?? {}) };
	let plain = voice.render(cfg, o);
	let off = voice.render(cfg, { ...o, ims: voice.ims_handoff('off', ENV, frag, null) });

	ok(sprintf('%J', plain.files) == sprintf('%J', off.files) && sprintf('%J', plain.warnings) == sprintf('%J', off.warnings), `${n}: IMS off leaves the output unchanged`);
}
ok(voice.ims_handoff('off', ENV, frag) == null, 'ims_handoff: mode off');
ok(voice.ims_handoff('auto', null, frag) == null, 'ims_handoff: no sip.env');
ok(voice.ims_handoff('manual', ENV, null) == null, 'ims_handoff: no fragment builder');
ok(voice.parse_sip_env(ENV).SIP_REALM == 'ims.example.invalid' && voice.parse_sip_env(ENV).DEVICE_MSISDN == '', 'parse_sip_env');

let bad = voice.ims_handoff('auto', replace(ENV, 'SIP_PASSWORD=fake-ims-pw', 'SIP_PASSWORD=fake;pw'), frag);
ok(bad?.warning != null && index(bad.warning, 'fake') < 0, 'ims_handoff: unsafe value refused, no value in the warning');
/* identities and hosts also reach extensions.conf, where Asterisk expands
 * ${...} and FILE() at call time: allowlist, per field */
for (let inj in [ 'PUBLIC_ID=x@y>${FILE(/etc/passwd)}<', 'PUBLIC_ID=fakeuser@ims.example.invalid${FILE(/etc/passwd)}',
                  'PUBLIC_ID=a,b@ims.example.invalid', 'PUBLIC_ID="a"@ims.example.invalid' ]) {
	let r = voice.ims_handoff('auto', replace(ENV, 'PUBLIC_ID=fakeuser@ims.example.invalid', inj), frag);

	ok(r?.warning != null && r?.fragment == null && index(r.warning, 'PUBLIC_ID') >= 0 && index(r.warning, 'FILE') < 0 && index(r.warning, 'passwd') < 0,
		`ims_handoff: dialplan metacharacters in PUBLIC_ID refused (${inj})`);
}
for (let k in [ 'SIP_AUTH_USER', 'SIP_REALM', 'REGISTRAR_HOST', 'PROXY_HOST', 'DEVICE_MSISDN', 'DEVICE_SERIAL' ])
	ok(!voice.ims_env_value_ok(k, '${FILE(/etc/passwd)}') && !voice.ims_env_value_ok(k, 'a b') && !voice.ims_env_value_ok(k, 'a;b'),
		`ims_env_value_ok: ${k} allowlist`);
ok(voice.ims_env_value_ok('PUBLIC_ID', '+919876543210@ims.mnc000.mcc000.3gppnetwork.example') && voice.ims_env_value_ok('PROXY_HOST', 'pcscf.example.invalid:5068'),
	'ims_env_value_ok: real-looking identities and host:port pass');
ok(voice.ims_env_value_ok('DEVICE_TOKEN', '<urn:uuid:00000000-0000-0000-0000-000000000000>') && voice.ims_env_value_ok('SIP_PASSWORD', 'p@ss${x}(y)'),
	'ims_env_value_ok: secrets (pjsip.conf only) keep the printable rule');
ok(!voice.ims_env_value_ok('SIP_PASSWORD', 'a;b') && !voice.ims_env_value_ok('SIP_PASSWORD', 'a b') && !voice.ims_env_value_ok('DEVICE_TOKEN', '[x]'),
	'ims_env_value_ok: secrets without space, ; or brackets');
ok(voice.ims_env_value_ok('SIP_PASSWORD', sprintf('%256s', 'x')) == false && voice.ims_env_value_ok('SIP_PASSWORD', replace(sprintf('%256s', ''), / /g, 'x')) && !voice.ims_env_value_ok('SIP_PASSWORD', replace(sprintf('%257s', ''), / /g, 'x')),
	'ims_env_value_ok: secrets up to 256 characters');
ok(voice.ims_env_value_ok('PUBLIC_ID', replace(sprintf('%128s', ''), / /g, 'a')) && !voice.ims_env_value_ok('PUBLIC_ID', replace(sprintf('%129s', ''), / /g, 'a')),
	'ims_env_value_ok: identities up to 128 characters');
let missing = voice.ims_handoff('auto', replace(ENV, 'REGISTRAR_HOST=ims.example.invalid\n', ''), frag);
ok(missing?.warning != null && index(missing.warning, 'registrar') >= 0, 'ims_handoff: missing field named');
ok(voice.ims_handoff('auto', ENV, frag, { account: 'Bad-Name', line: 'line0' })?.warning != null, 'ims_handoff: invalid handoff section');

let h = voice.ims_handoff('manual', ENV, frag, { account: 'sip0', line: 'line0' });
ok(h?.fragment != null && h.account == 'sip0' && h.line == 'line0', 'ims_handoff: fragment');
if (h?.fragment) {
	let ir = voice.render(json(fs.readfile(`${dir}/fixtures/basic.json`)), { ...stock, lan: { ip: '192.168.1.254', cidr: '192.168.1.0/24' }, ims: h });
	let pj = ir.files['pjsip.conf'], ex = ir.files['extensions.conf'];

	ok(ir.ims == true && length(ir.accounts) == 0, 'IMS replaces account sip0');
	ok(index(pj, '[ims-jio]\ntype=registration\n') >= 0 && index(pj, '[transport-ims-tls]') >= 0, 'IMS: pjsip registration and transport');
	ok(index(pj, 'password=fake-ims-pw\n') >= 0 && index(ex, 'fake-ims-pw') < 0, 'IMS: password only in pjsip.conf');
	ok(index(pj, '[sip0]') < 0 && index(pj, 'fake;pass') < 0, 'IMS: the replaced account is not rendered');
	ok(index(ex, '[ims-in]\nexten => _[0-9a-zA-Z*#+].,1,Dial(EN75XX/0,60)') >= 0, 'IMS: inbound rings the line');
	ok(index(ex, '[line0-out]') >= 0 && index(ex, 'Goto(ims-out,${NUM},1)') >= 0 && index(ex, '[ims-out]') >= 0, 'IMS: line dials out through ims-out');
	ok(index(ex, 'Set(NUM=${FILTER(0-9+,${EXTEN})})') >= 0 && index(ex, 'FILTER(0-9,${EXTEN})') < 0, 'IMS: dial-out keeps the + of +91 numbers');
	ok(index(ex, 'exten => _[*#].,1,Hangup(28)') >= 0 && index(ex, 'n(bad),Hangup(28)') >= 0, 'IMS: star/hash-only and unroutable input hang up');
	ok(index(ex, ']?${NUM:3}:${NUM})})') >= 0 && index(ex, ']?${NUM:2}:${NUM})})') >= 0, 'IMS: +91 and 91 + 10 digits become the 10 digits ims-out rewrites');
	ok(index(ir.files['modules.conf'], 'noload=res_pjsip_outbound_registration.so') < 0, 'IMS: outbound registration loaded');
	ok(index(join('\n', ir.warnings), 'fake') < 0 && length(filter(ir.warnings, (w) => match(w, /replaced by the IMS profile/))) == 1, 'IMS: warning names the account only');
}

/* IPv6 accounts */
let v6 = fx('ipv6'), v6p = v6.files['pjsip.conf'];
let v6cfg = json(fs.readfile(`${dir}/fixtures/ipv6.json`));
let section = (txt, name, typ) => {
	let i = index(txt, `[${name}]\ntype=${typ}\n`);
	if (i < 0) return '';
	let rest = substr(txt, i + 1);
	let j = index(rest, '\n[');
	return j < 0 ? rest : substr(rest, 0, j);
};

ok(index(v6p, '[transport-ipv6-udp]\ntype=transport\nprotocol=udp\nbind=[2001:db8:1::2]:5060\n') >= 0, 'ipv6: UDP transport on the WAN IPv6 address');
ok(index(v6p, '[transport-ipv6-tls]\ntype=transport\nprotocol=tls\nbind=[2001:db8:1::2]:5061\n') >= 0, 'ipv6: TLS transport on the WAN IPv6 address');
ok(index(v6p, '[transport-wan]\ntype=transport\nprotocol=udp\nbind=198.51.100.2:5060\n') >= 0, 'ipv6: the IPv4 account keeps its WAN transport');
ok(index(section(v6p, 'sip0', 'registration'), 'transport=transport-ipv6-udp\n') >= 0, 'ipv6: literal registrar uses the IPv6 transport');
ok(index(section(v6p, 'sip0', 'registration'), 'server_uri=sip:[2001:db8::10]:5060\n') >= 0, 'ipv6: literal in brackets');
ok(index(section(v6p, 'sip1', 'registration'), 'transport=transport-ipv6-udp\n') >= 0, 'ipv6: AAAA-only name uses the IPv6 transport');
ok(index(section(v6p, 'sip2', 'registration'), 'transport=transport-wan\n') >= 0, 'ipv6: dual-stack name stays on IPv4 while the WAN has IPv4');
ok(index(section(v6p, 'sip3', 'registration'), 'transport=transport-ipv6-tls\n') >= 0, 'ipv6: ip_version 6 forces IPv6');
for (let n in [ 'sip0', 'sip1', 'sip3' ]) {
	let e = section(v6p, n, 'endpoint');
	ok(index(e, 'rtp_ipv6=yes\n') >= 0 && index(e, 'media_address=2001:db8:1::2\n') >= 0 && index(e, '198.51.100.2') < 0, `ipv6: ${n} RTP over IPv6 from the WAN address`);
}
ok(index(section(v6p, 'sip2', 'endpoint'), 'rtp_ipv6') < 0 && index(section(v6p, 'sip2', 'endpoint'), 'media_address=198.51.100.2\n') >= 0, 'ipv6: IPv4 account RTP unchanged');
ok(index(section(v6p, 'sip0', 'identify'), 'match=2001:db8::10\n') >= 0, 'ipv6: identify matches the bare address');
ok(length(v6.warnings) == 0, 'ipv6: no warnings with a WAN IPv6 address');

/* no WAN IPv6 address yet: bind ::, no media_address, a warning */
let nw = voice.render(v6cfg, { ...fopts(v6cfg), wan6: null }), nwp = nw.files['pjsip.conf'];
ok(index(nwp, '[transport-ipv6-udp]\ntype=transport\nprotocol=udp\nbind=[::]:5060\n') >= 0, 'ipv6: :: without a WAN IPv6 address');
ok(index(section(nwp, 'sip0', 'endpoint'), 'media_address') < 0 && index(section(nwp, 'sip0', 'endpoint'), 'rtp_ipv6=yes\n') >= 0, 'ipv6: no media_address without a WAN IPv6 address');
ok(length(filter(nw.warnings, (w) => match(w, /no IPv6 address on interface wan/))) == 1, 'ipv6: warning without a WAN IPv6 address');

/* IPv6-only WAN: dual-stack names go IPv6, no IPv4 transport for accounts */
let n4 = voice.render(v6cfg, { ...fopts(v6cfg), wan: null });
ok(index(section(n4.files['pjsip.conf'], 'sip2', 'registration'), 'transport=transport-ipv6-udp\n') >= 0, 'ipv6: dual-stack name goes IPv6 when the WAN has no IPv4');
ok(length(filter(n4.warnings, (w) => match(w, /no IPv4 address on interface/))) == 0, 'ipv6: no IPv4 warning when every account is IPv6');

/* bind any: IPv6 transports on :: */
v6cfg.main.bind = 'any';
let bap = voice.render(v6cfg, fopts(v6cfg)).files['pjsip.conf'];
ok(index(bap, 'bind=[::]:5060\n') >= 0 && index(bap, 'bind=0.0.0.0:5060\n') >= 0, 'ipv6: bind any listens on :: and 0.0.0.0');
ok(index(section(bap, 'sip0', 'endpoint'), 'media_address') < 0, 'ipv6: bind any sets no media address');

/* account_family */
ok(voice.account_family({ ip_version: 'auto', outbound_proxy: '[2001:db8::7]', registrar: '192.0.2.1' }, {}) == '6', 'family: the outbound proxy decides');
ok(voice.account_family({ ip_version: '4', outbound_proxy: '', registrar: '2001:db8::1' }, {}) == '4', 'family: ip_version 4 wins');
ok(voice.account_family({ ip_version: 'auto', outbound_proxy: '', registrar: 'x.example.invalid' }, { resolve: () => null }) == '4', 'family: unresolved name stays IPv4');
ok(voice.validate_account({ ip_version: '5' }).errors.ip_version != null && voice.validate_account({}).value.ip_version == 'auto', 'ip_version: validation and default');

/* call log: rendering */
let cl_cfg = json(fs.readfile(`${dir}/fixtures/basic.json`));
let cl_on = voice.render(cl_cfg, fopts(cl_cfg)).files;
let cl_off = voice.render({ ...cl_cfg, main: { ...cl_cfg.main, call_log: '0' } }, fopts(cl_cfg)).files;
ok(index(cl_on['cdr_custom.conf'], `${voice.CALL_LOG} => 1,\${CDR(start,u)},`) >= 0, 'call log: cdr_custom mapping to CALL_LOG');
ok(index(cl_on['cdr_custom.conf'], '${CSV_QUOTE(${CDR(linkedid)})},${CDR(sequence)}\n') >= 0, 'call log: linkedid and sequence last');
ok(index(voice.CALL_LOG_FORMAT, ';') < 0, 'call log: no ";" in the mapping (a comment to Asterisk)');
ok(index(cl_on['cdr.conf'], 'enable=yes\nunanswered=yes\n') >= 0 && index(cl_on['modules.conf'], 'noload=cdr_custom.so') < 0, 'call log on: CDRs on');
ok(index(cl_off['cdr.conf'], 'enable=no\n') >= 0 && index(cl_off['cdr_custom.conf'], '=>') < 0 && index(cl_off['modules.conf'], 'noload=cdr_custom.so\n') >= 0,
	'call log off: no CDRs, no mapping, module not loaded');
ok(voice.validate_main({ call_log: 'x' }).errors.call_log != null && voice.validate_main({}).value.call_log == '1' &&
	voice.validate_main({}).value.call_log_keep == '1', 'call_log: validation and defaults');

/* call log: CSV */
ok(join('|', voice.csv_fields('1,"a ""q"", b",,"",x')) == '1|a "q", b|||x', 'csv: quotes, commas, empty fields');
ok(voice.csv_fields('"open') == null, 'csv: unterminated quote');

/* call log: records -> calls */
let recs = voice.parse_call_log(fs.readfile(`${dir}/fixtures/calls.csv`));
ok(length(recs) == 10, `call log: 10 format-1 records parsed (${length(recs)})`);
let calls = voice.call_list(recs);
let byn = {};
for (let c in calls) byn[c.id] = c;
ok(length(calls) == 7, `call log: 7 calls (handset lifted without dialling dropped) (${length(calls)})`);
ok(calls[0].time >= calls[1].time && calls[0].id == '1733650000.14', 'call log: newest first');
let c1 = byn['1733650000.1'];
ok(c1?.direction == 'in' && c1.answered && c1.status == 'answered' && c1.device == 'line0' && c1.account == 'sip0' && c1.duration == 42 &&
	c1.number == '5550100' && c1.name == '', 'call log: incoming, rang two phones, the phone port answered');
let c2 = byn['1733650000.4'];
ok(c2?.direction == 'in' && !c2.answered && c2.status == 'missed' && c2.name == 'Jane Doe' && c2.number == '5550111' && c2.device == null,
	'call log: missed incoming call with a caller name');
let c3 = byn['1733650000.6'];
ok(c3?.direction == 'out' && c3.answered && c3.number == '5550122' && c3.device == 'line0' && c3.account == 'sip0' && c3.duration == 65,
	'call log: outgoing from the phone port');
ok(byn['1733650000.8'] == null, 'call log: lifting the handset is not a call');
let c5 = byn['1733650000.9'];
ok(c5?.direction == 'internal' && c5.answered && c5.number == '600' && c5.device == 'webphone', 'call log: echo test is internal');
let c6 = byn['1733650000.10'];
ok(c6?.direction == 'out' && c6.status == 'busy' && c6.device == 'webphone' && c6.account == 'sip0', 'call log: busy outgoing from the web phone');
let c7 = byn['1733650000.12'];
ok(c7?.direction == 'in' && c7.account == 'ims-test' && c7.name == 'Bob "B" Smith, Esq' && c7.number == '+15550144', 'call log: IMS endpoint, quoted name');
let c8 = byn['1733650000.14'];
ok(c8?.direction == 'internal' && c8.device == 'line0' && c8.account == null, 'call log: phone port rings the web phone (internal)');
ok(voice.call_party('PJSIP/ims-test-0000000c')?.id == 'ims-test' && voice.call_party('EN75XX/1-00000001')?.id == 'line1' &&
	voice.call_party('') == null, 'call_party: endpoint names with "-", lines');
ok(length(voice.call_list(voice.parse_call_log(''))) == 0 && length(voice.parse_call_log(null)) == 0, 'call log: empty');

/* every dialplan application and function the generator emits must be one
 * the voice add-on installs: an unknown application fails the call itself
 * ("No application 'Gosub'" dropped a real incoming call on 2026-12-08).
 * The lists are the add-on's modules (app_dial, app_echo, app_playtones,
 * app_playback, app_cdr, pbx_config, func_callerid, func_cdr, func_logic,
 * func_strings, func_pjsip_*, chan_pjsip) as `core show applications` and
 * `core show functions` print them on a G-2425G. Not there: app_stack
 * (Gosub, hangup handlers), app_exec (ExecIf), func_channel (CHANNEL). */
{
	const APPS = [ 'Answer', 'Dial', 'Echo', 'Goto', 'GotoIf', 'Hangup', 'NoOp', 'PlayTones', 'StopPlayTones', 'Playback',
		'Set', 'MSet', 'Wait', 'Ringing', 'Progress', 'Busy', 'Congestion', 'PJSIPHangup' ];
	const FUNCS = [ 'CALLERID', 'CDR', 'FILTER', 'IF', 'LEN', 'PJSIP_DIAL_CONTACTS', 'PJSIP_HEADER', 'PJSIP_ENDPOINT', 'PJSIP_AOR',
		'PJSIP_CONTACT', 'REGEX', 'REPLACE', 'STRREPLACE', 'TOLOWER', 'TOUPPER', 'TRIM', 'ISNULL', 'EXISTS', 'SET', 'QUOTE' ];
	let plans = {};

	for (let n in fs.lsdir(`${dir}/expected`) ?? [])
		plans[n] = fs.readfile(`${dir}/expected/${n}/extensions.conf`) ?? '';
	if (frag) {
		let h = voice.ims_handoff('auto', ENV, frag, { account: 'sip0', line: 'line0' });
		if (h?.fragment)
			plans.ims = voice.render(json(fs.readfile(`${dir}/fixtures/basic.json`)),
				{ ...stock, lan: { ip: '192.168.1.254', cidr: '192.168.1.0/24' }, ims: h }).files['extensions.conf'];
	}

	let bad = [];
	for (let n, t in plans) {
		for (let l in split(t, '\n')) {
			if (match(l, /^[ \t]*;/)) continue;
			let a = match(l, /^(exten => [^,]+,[^,]+|[ \t]*same => [^,]+),([A-Za-z]+)\(/);
			if (a && !(a[2] in APPS)) push(bad, `${n}: application ${a[2]}`);
			for (let f in match(l, /\$\{([A-Z_]+)\(/g) ?? [])
				if (!(f[1] in FUNCS)) push(bad, `${n}: function ${f[1]}`);
		}
	}
	ok(length(plans) >= 7 && !length(bad), `dialplan uses only the add-on's applications and functions: ${join('; ', uniq(bad))}`);
}

/* voice_dns: SIP names through the voice VLAN's DNS (documentation values) */
{
	let acc = { enabled: '1', registrar: 'sip.example.net', outbound_proxy: 'Proxy.Example.net', proxy: '192.0.2.5',
		domain: '', user: '5551234', auth_user: '5551234', password: 'x', transport: 'udp' };
	let cfg = { main: { wan_interface: 'voip' }, accounts: { sip0: acc, sip1: { ...acc, enabled: '0', registrar: 'off.example.org' } } };
	let ifc = { name: 'voip', ip: '198.51.100.7', ip6: null, dns: [ '203.0.113.53', '2001:db8::53' ] };
	let t = voice.voice_dns(cfg, ifc);

	ok(index(t, 'server=/sip.example.net/203.0.113.53@198.51.100.7\n') >= 0 &&
	   index(t, 'server=/proxy.example.net/203.0.113.53@198.51.100.7\n') >= 0, 'voice_dns: names to the voice DNS, from the voice address');
	ok(index(t, 'rebind-domain-ok=/sip.example.net/\n') >= 0, 'voice_dns: private answers allowed for those names');
	ok(index(t, '192.0.2.5') < 0 && index(t, 'off.example.org') < 0 && index(t, '2001:db8::53') < 0,
	   'voice_dns: no addresses, no disabled accounts, no IPv6 server without an IPv6 address');
	ok(voice.voice_dns({ ...cfg, main: { wan_interface: 'wan' } }, { ...ifc, name: 'wan' }) == '', 'voice_dns: nothing for the Internet connection');
	ok(voice.voice_dns(cfg, { ...ifc, dns: [] }) == '' && voice.voice_dns(cfg, null) == '', 'voice_dns: nothing without DNS servers or interface');
	ok(voice.voice_dns(cfg, { ...ifc, dns: [ '203.0.113.53; rm -rf /' ] }) == '', 'voice_dns: a server that is not an address is dropped');
}

/* voice_firewall: calls from a voice VLAN get in (documentation values) */
{
	let acc = { enabled: '1', registrar: 'sip.example.net', user: '5551234', auth_user: '5551234', password: 'x', transport: 'udp' };
	let cfg = { main: { enabled: '1', wan_interface: 'voip' },
		accounts: { sip0: acc, sip1: { ...acc, enabled: '0', transport: 'tcp' } } };
	let ifc = { name: 'voip', device: 'eth9.100' };
	let t = voice.voice_firewall(cfg, ifc);

	ok(index(t, 'iifname "eth9.100" udp dport 5060 counter accept') >= 0, 'voice_firewall: SIP on the voice device');
	ok(index(t, 'iifname "eth9.100" udp dport 10000-10200 counter accept') >= 0, 'voice_firewall: RTP range on the voice device');
	ok(index(t, 'tcp dport') < 0, 'voice_firewall: a disabled account opens nothing');
	ok(index(voice.voice_firewall({ ...cfg, accounts: { sip0: { ...acc, transport: 'tls' } } }, ifc), 'tcp dport 5061 ') >= 0,
	   'voice_firewall: TLS is the SIP port + 1');
	ok(voice.voice_firewall({ ...cfg, main: { enabled: '1', wan_interface: 'wan' } }, { ...ifc, name: 'wan' }) == '',
	   'voice_firewall: nothing for the Internet connection');
	ok(voice.voice_firewall({ ...cfg, main: { wan_interface: 'voip' } }, ifc) == '', 'voice_firewall: nothing with the phone service off');
	ok(voice.voice_firewall({ ...cfg, accounts: {} }, ifc) == '' && voice.voice_firewall(cfg, null) == '',
	   'voice_firewall: nothing without accounts or interface');
	ok(voice.voice_firewall(cfg, { ...ifc, device: 'x"; flush ruleset' }) == '', 'voice_firewall: a device that is not a name is dropped');
	ok(index(voice.VOICE_FW_INCLUDE, '/usr/share/nftables.d/chain-pre/input_wan/') == 0, 'voice_firewall: include in the WAN input chain');
}

/* the LAN softphone (a phone app's calling account): dials out like the
 * handset and rings with the line on incoming calls */
{
	let acc = { enabled: '1', registrar: 'sip.example.net', user: '5551234', auth_user: '5551234', password: 'x',
		transport: 'udp', line: 'line0' };
	let base = { main: { enabled: '1' }, lines: { line0: { enabled: '1' } }, accounts: { sip0: acc },
		softphone: { enabled: '1', password: 'fake-soft-pw', extension: '100', line_extension: '200', line: 'line0' } };
	let ex = voice.render(base, { lan: { ip: '192.0.2.1', cidr: '192.0.2.0/24' } }).files['extensions.conf'];
	let ctx = (name) => { let i = index(ex, `\n[${name}]\n`); let e = index(substr(ex, i + 2), '\n['); return substr(ex, i, e < 0 ? length(ex) : e + 2); };

	ok(index(ctx('softphone'), 'include => line0-out\n') >= 0, 'softphone: dials out through the line\'s rules');
	ok(index(ctx('from-sip0'), 'Set(T=&EN75XX/0)') >= 0 && index(ctx('from-sip0'), 'PJSIP_DIAL_CONTACTS(softphone)') >= 0 &&
	   index(ctx('from-sip0'), 'Dial(${T:1},60)') >= 0, 'softphone: incoming calls ring it with the line');
	ok(index(ctx('from-sip0'), 'n(none),Hangup(21)') >= 0, 'softphone: nothing signed in and no line: busy');
	let noline = voice.render({ ...base, lines: {} }, { lan: { ip: '192.0.2.1', cidr: '192.0.2.0/24' } }).files['extensions.conf'];
	ok(index(noline, 'include => line0-out') < 0, 'softphone: no line, no outgoing rules (tests only)');
}

/* qualify: off for a server that never answers OPTIONS */
{
	let acc = { enabled: '1', registrar: 'sip.example.net', user: '5551234', auth_user: '5551234', password: 'x', transport: 'udp' };
	let on = voice.render({ main: {}, lines: {}, accounts: { sip0: acc } }, {}).files['pjsip.conf'];
	let off = voice.render({ main: {}, lines: {}, accounts: { sip0: { ...acc, qualify: '0' } } }, {}).files['pjsip.conf'];

	ok(match(on, /contact=sip:sip\.example\.net[^\n]*\nqualify_frequency=30\n/) != null, 'qualify: on by default (30 s)');
	ok(match(off, /contact=sip:sip\.example\.net[^\n]*\nqualify_frequency=0\n/) != null, 'qualify: 0 turns the OPTIONS off');
	ok(length(voice.validate_account({ ...acc, qualify: 'maybe' }).errors) == 1, 'qualify: must be 0 or 1');

	/* never answered: calls go to the server's address (the proxy when the
	 * account has one), not to the account's contact, which Asterisk refuses */
	let ex = voice.render({ main: {}, lines: { line0: { enabled: '1' } },
		accounts: { sip0: { ...acc, proxy: '192.0.2.67', outbound_proxy: '192.0.2.53', line: 'line0' } } }, {}).files['extensions.conf'];

	ok(index(ex, ' same => n,Set(C=${PJSIP_DIAL_CONTACTS(sip0)})\n same => n,GotoIf($["${C}" = ""]?direct)\n same => n,Dial(PJSIP/${NUM}@sip0,120)\n') >= 0 &&
	   index(ex, ' same => n(direct),Dial(PJSIP/sip0/sip:${STRREPLACE(NUM,#,%23)}@192.0.2.67:5060,120)\n') >= 0,
		'outgoing call: the server\'s address when it answers no OPTIONS');
}

/* catalog(): the one codec list, as cortex.voice status sends it to the UI */
{
	let cat = voice.catalog({ evs: false, amrwb: true });
	let ids = map(cat.codecs, (c) => c.id);

	ok(join(' ', ids) == 'evs amrwb amr alaw ulaw g722 g729 g726 gsm ilbc opus',
		`catalog: defaults first, then the rest in CODECS order (${join(' ', ids)})`);
	ok(length(ids) == length(keys(voice.CODECS)), 'catalog: every codec once');
	ok(join(' ', slice(ids, 0, length(voice.DEFAULT_CODECS))) == join(' ', voice.DEFAULT_CODECS), 'catalog: DEFAULT_CODECS lead');
	ok(cat.codecs[0].label == 'EVS (HD+)' && cat.codecs[0].installed === false, 'catalog: EVS label, not installed');
	ok(cat.codecs[1].installed === true && cat.codecs[2].installed === null, 'catalog: installed from the map, null when unknown');
	ok(cat.codecs[3].name == 'G.711' && cat.codecs[3].label == 'G.711 A-law', 'catalog: alaw name and label');
	ok(cat.codecs[8].label == 'GSM' && cat.codecs[8].name == 'GSM', 'catalog: label defaults to the name');
	ok(length(filter(cat.codecs, (c) => type(c.name) != 'string' || type(c.label) != 'string')) == 0, 'catalog: every codec named');
	ok(join(' ', map(cat.providers, (p) => p.id)) == join(' ', keys(voice.PROVIDERS)), 'catalog: every provider');
	ok(cat.providers[2].label == 'Tata Play Fiber' && join(' ', cat.providers[2].codecs) == 'ulaw alaw', 'catalog: provider codecs');
	ok(join(' ', cat.auto) == join(' ', voice.AUTO_CODECS) && join(' ', cat.default) == join(' ', voice.DEFAULT_CODECS), 'catalog: auto and default');
	ok(length(cat.regions) == length(voice.REGIONS) && cat.regions[0].id == 'at' && cat.regions[0].iso == 'AT', 'catalog: regions with ISO codes');
	ok(length(filter(cat.regions, (r) => r.id == 'uk' && r.iso == 'GB')) == 1, 'catalog: uk is GB');
	ok(voice.MAX_ACCOUNT_SECTIONS == 8, 'account sections: 8 (the web UI and TR-069 alike)');
	ok(cat.max_accounts == voice.MAX_ACCOUNTS && cat.dtmf_modes == voice.DTMF_MODES && cat.transports == voice.TRANSPORTS, 'catalog: account options');
	ok(json(sprintf('%J', cat)) != null, 'catalog: plain JSON (no regex or functions)');
}

/* the codec tables all come from one list */
{
	ok(join(' ', keys(voice.CODECS)) == join(' ', keys(voice.CODEC_MODULES)), 'CODEC_MODULES: one per codec');
	ok(voice.CODEC_MODULES.amrwb == 'codec_amrwb.so' && voice.CODECS.ulaw == 'G.711MuLaw' && voice.CODECS.gsm == 'GSM-FR', 'codec tables: names');
	ok(join(' ', keys(voice.ASTERISK_CODEC)) == 'amrwb' && voice.ASTERISK_CODEC.amrwb == 'amr-wb', 'ASTERISK_CODEC: only where the name differs');
	ok(voice.validate_account({ transport: 'sctp' }).errors.transport == 'must be udp, tcp or tls', 'transport message from TRANSPORTS');
	ok(voice.validate_account({ dtmf_mode: 'x' }).errors.dtmf_mode == 'must be rfc4733, inband, info or auto', 'dtmf message from DTMF_MODES');
}

/* the single sources the other packages and the web UI read */
{
	/* India's numbers */
	ok(voice.in_national('+910000012345') == '0000012345', 'in_national: +91 and 10 digits');
	ok(voice.in_national('910000012345') == '0000012345', 'in_national: 91 and 10 digits');
	ok(voice.in_national('0000012345') == '0000012345', 'in_national: 10 digits stay');
	ok(voice.in_national('+10000012345') == '+10000012345' && voice.in_national('91987') == '91987', 'in_national: others stay');
	ok(voice.display_number('tataplay', '500000012345') == '+91-0000012345', 'display_number: Tata Play user');
	ok(voice.display_number('tataplay', '0000012345') == null && voice.display_number('jio', '500000012345') == null, 'display_number: only the Tata Play format');

	/* SIP ports, expiry, lines, FXS names */
	ok(voice.remote_port('udp') == '5060' && voice.remote_port('tcp') == '5060' && voice.remote_port('tls') == '5061' && voice.remote_port('x') == '5060',
		'remote_port: by transport');
	ok(voice.validate_account({}).value.expiry == voice.EXPIRY.default, 'ACCOUNT_SPEC expiry default from EXPIRY');
	ok(voice.validate_account({ expiry: '59' }).errors.expiry == 'must be 60-86400 seconds' && !voice.validate_account({ expiry: '86400' }).errors.expiry,
		'expiry range from EXPIRY');
	ok(voice.valid_line('line0') && voice.valid_line('line9') && !voice.valid_line('line10') && !voice.valid_line('x'), 'valid_line');
	ok(voice.account_line('') == 'line0' && voice.account_line(null) == 'line0' && voice.account_line('line3') == 'line3', 'account_line');
	ok(voice.fxs_channel('line0') == 'EN75XX/0' && voice.fxs_channel(1) == 'EN75XX/1', 'fxs_channel');
	ok(voice.fxs_dev('line0') == '/dev/en75xx-fxs0' && voice.fxs_dev(2) == '/dev/en75xx-fxs2', 'fxs_dev');
	ok(voice.call_party('EN75XX/1-00000001')?.id == 'line1', 'call_party: line channel from LINE_TECH');
	ok(voice.validate_main({}).value.region == voice.TONE_DEFAULT, 'region default from TONE_DEFAULT');
	ok(voice.validate_main({}, 'IN').value.region == 'in' && voice.validate_main({ region: '' }, 'GB').value.region == 'uk', 'an unset region follows the router country');
	ok(voice.validate_main({ region: 'de' }, 'IN').value.region == 'de', 'a region that is set stays when the country is another one');
	ok(voice.validate_main({}, 'LK').value.region == voice.TONE_DEFAULT && voice.validate_main({}, '00').value.region == voice.TONE_DEFAULT, 'a country without tones: the default');
	ok(voice.region_to_iso('us-old') == 'US' && voice.region_to_iso('uk') == 'GB', 'region_to_iso: aliases');
	ok(voice.validate_webphone({ port: '8088' }).errors.port != null && voice.validate_webphone({ port: '8443' }).errors.port == null,
		'web phone: reserved ports');
	ok(voice.validate_softphone({ extension: '601' }).errors.extension == '601 is the test tone', 'softphone: test extension message');

	/* the account field list and the rpcd argument template */
	let args = voice.account_args();

	ok(join(' ', sort(keys(args))) == join(' ', sort(voice.ACCOUNT_FIELDS)), 'account_args: every account field');
	ok(args.enabled === false && args.registrar_port === 0 && args.expiry === 0 && type(args.codec) == 'array' && type(args.user) == 'string',
		'account_args: types (bool, int, array, string)');
	ok(!('qualify' in voice.ACCOUNT_FIELDS) && !('source' in voice.ACCOUNT_FIELDS) && ('ip_version' in voice.ACCOUNT_FIELDS),
		'ACCOUNT_FIELDS: provisionable fields only');

	/* the generated file list covers everything render() writes */
	let all = voice.render(json(fs.readfile(`${dir}/fixtures/webphone.json`)), stock);

	ok(length(filter(keys(all.files), (n) => !(n in voice.GENERATED))) == 0, 'GENERATED: every file render() writes');

	/* DXS firmware list */
	ok(join(' ', voice.dxs_firmware('A.bin\nB.bin\n')) == 'A.bin B.bin', 'dxs_firmware: the list');
	ok(join(' ', voice.dxs_firmware('/lib/x/A.bin')) == 'A.bin', 'dxs_firmware: names of full paths');
	ok(voice.dxs_firmware(null) == voice.DXS_FW_FALLBACK && voice.dxs_firmware(' \n') == voice.DXS_FW_FALLBACK, 'dxs_firmware: fallback');

	/* ISP cache files */
	ok(join(' ', voice.isp_cache_files('wan.100')) == '/tmp/cortex/isp-wan.100.json /tmp/cortex/isp.json', 'isp_cache_files: device, then uplink');
	ok(join(' ', voice.isp_cache_files(null)) == '/tmp/cortex/isp.json', 'isp_cache_files: uplink only');

	/* IMS */
	ok(voice.ims_interval(null) == 3600 && voice.ims_interval('300') == 300 && voice.ims_interval('299') == 3600 &&
		voice.ims_interval('86401') == 3600 && voice.ims_interval('0600') == 3600, 'ims_interval: the re-provision rule');
	ok(length(voice.SIP_ENV_KEYS) == 9 && 'SIP_PASSWORD' in voice.SIP_ENV_KEYS && voice.SIP_ENV == '/var/run/g2425g-ims/sip.env', 'SIP_ENV and its keys');

	/* the en75xx show lines parser */
	let fl = voice.parse_fxs_lines('0  /dev/en75xx-fxs0  dxs  off  dialing  line0-out\n1 /dev/en75xx-fxs1 dxs on idle line1-out\njunk\n');

	ok(fl['0']?.hook == 'off-hook' && fl['0']?.state == 'dialing' && fl['1']?.hook == 'on-hook' && length(fl) == 2, 'parse_fxs_lines');

	/* TR-069 facts */
	ok(voice.cwmp_running(null) === false && voice.cwmp_running('off') === false && voice.cwmp_running('bogus') === false &&
		voice.cwmp_running('voice-only') === true && voice.cwmp_running('full') === true, 'cwmp_running: unset is off');
	ok(voice.cwmp_mode(null) == 'off' && voice.cwmp_mode('provision') == 'provision' && voice.cwmp_mode('x') == 'off', 'cwmp_mode');
	let cp = voice.cwmp_paths('/r');

	ok(cp.state == '/r/var/run/g2425g-cwmp' && cp.status == '/r/var/run/g2425g-cwmp/status.json' && cp.summary == '/r/etc/g2425g-cwmp/pushed-summary.json',
		'cwmp_paths: under the root');
	ok(voice.cwmp_paths().dhcp_acs_url == '/var/run/g2425g-cwmp/dhcp_acs_url' && voice.cwmp_paths().fw_wan == voice.CWMP_FW_INCLUDES[0], 'cwmp_paths: no root');
	ok(voice.valid_acs_url('https://acs.example.net:7547/x') && !voice.valid_acs_url('ftp://acs.example.net') && !voice.valid_acs_url('http://a b') &&
		!voice.valid_acs_url('http://' + sprintf('%0600d', 0)), 'valid_acs_url');
	ok(voice.url_host('https://u:p@acs.example.net:7547/x') == 'acs.example.net' && voice.url_host('http://[2001:db8::1]/') == '[2001:db8::1]' &&
		voice.url_host('nope') == null, 'url_host');
	ok(voice.url_host('http://acs.example.net?x=a@evil.example.net') == 'acs.example.net' &&
		voice.url_host('http://h.example.net#f@x.example.net') == 'h.example.net' &&
		voice.url_host('http://u@h.example.net?q=1') == 'h.example.net', 'url_host: an @ after ? or # is not user info');
	ok(voice.cwmp_field_ok('acs_username', 'a b', true) && !voice.cwmp_field_ok('acs_username', 'a\x01', true) &&
		voice.cwmp_field_ok('cr_username', '', true) && !voice.cwmp_field_ok('cr_username', '', false) && !voice.cwmp_field_ok('cr_username', 'a b', false) &&
		voice.cwmp_field_ok('provisioning_code', 'A.1,b_c-d', false) && !voice.cwmp_field_ok('provisioning_code', 'a b', false), 'cwmp_field_ok');
	{
		let p = voice.cwmp_preset('jio', { serial: 'RTKG0000TEST', password: 'pw-example' });

		ok(p?.main?.mode == 'provision' && p.main.datamodel == 'device' && p.main.interface == 'wan' && p.main.unknown_empty == '1' && p.main.keep_wan == '1' && p.main.preset == 'jio' &&
			p.acs.url == voice.jio_acs_url() && p.acs.address == voice.JIO_ACS.address && p.acs.username == 'RTKG0000TEST' && p.acs.password == 'pw-example' &&
			p.acs.discovery == 'manual' && p.acs.verify_tls == '1' &&
			p.identity.source == 'manual' && p.identity.oui == voice.JIO_ONT.oui && p.identity.product_class == voice.JIO_ONT.product_class &&
			p.identity.serial_number == 'RTKG0000TEST', `cwmp_preset jio (${sprintf('%J', p?.main)})`);
		ok(voice.cwmp_preset('jio', { serial: 'S1', password: 'x', interface: 'wan_jio' })?.main?.interface == 'wan_jio', 'cwmp_preset: interface');
		ok(voice.cwmp_preset('nope', { serial: 'S1', password: 'x' }) == null && voice.cwmp_preset('jio', { serial: 'a b', password: 'x' }) == null &&
			voice.cwmp_preset('jio', { serial: 'S1', password: '' }) == null && voice.cwmp_preset('jio', { serial: '', password: 'x' }) == null &&
			voice.cwmp_preset('jio', { serial: 'S1', password: 'x', interface: 'wan;x' }) == null && voice.cwmp_preset('jio', null) == null,
			'cwmp_preset: a bad preset, serial, password or interface is refused');
		ok('jio' in voice.CWMP_PRESETS && voice.cwmp_mode('provision') == 'provision', 'cwmp presets: jio');

		let h = voice.cwmp_preset('hathway', { username: 'user-example', password: 'pw-example' });

		ok(h?.main?.mode == 'provision' && h.main.datamodel == 'igd' && h.main.interface == 'wan' && h.main.keep_wan == '1' && h.main.preset == 'hathway' &&
			h.acs.url == voice.hathway_acs_url() && voice.valid_acs_url(h.acs.url) && voice.url_host(h.acs.url) == voice.HATHWAY_ACS.host &&
			h.acs.address == '' && h.acs.username == 'user-example' && h.acs.password == 'pw-example' &&
			+h.acs.periodic_interval >= voice.cwmp_periodic_min('provision') && +h.acs.periodic_interval <= voice.CWMP_PERIODIC_MAX &&
			h.identity.source == '' && h.identity.serial_number == '', `cwmp_preset hathway: typed login, the router's own identity (${sprintf('%J', h?.main)})`);
		h = voice.cwmp_preset('hathway', { username: 'u', password: 'x', identity: { product_class: 'BOX' } });
		ok(h?.identity?.source == 'manual' && h.identity.product_class == 'BOX' && h.identity.serial_number == '', 'cwmp_preset hathway: the stock identity');
		ok(voice.cwmp_preset('hathway', { username: '', password: 'x' }) == null && voice.cwmp_preset('hathway', { username: 'u' }) == null &&
			voice.cwmp_preset('hathway', { serial: 'S1', password: 'x' }) == null, 'cwmp_preset hathway: no user name or password is refused');
	}
	ok(voice.cidr4_ok('') && voice.cidr4_ok('192.0.2.0/24') && voice.cidr4_ok('192.0.2.1') && !voice.cidr4_ok('x'), 'cidr4_ok');
	let cs = voice.cwmp_settings({ datamodel: 'bogus' }, { discovery: 'dhcp', verify_tls: '0' });

	ok(cs.datamodel == 'igd' && cs.interface == 'wan' && cs.discovery == 'dhcp' && cs.periodic_enable === true && cs.verify_tls === false,
		'cwmp_settings: defaults and normalising');
	ok(voice.cwmp_waiting('provision', 'provision') && !voice.cwmp_waiting('full', 'provision') && !voice.cwmp_waiting('provision', 'done'), 'cwmp_waiting');
	ok(voice.one_of([ 'a', 'b', 'c' ]) == 'a, b or c', 'one_of');

	/* bridge mode: network.wan with proto none on a bridge device */
	let bw = { '.type': 'interface', proto: voice.WAN_BRIDGE_PROTO, device: 'br-wan', username: 'u@example.net' };
	let bd = { '.type': 'device', type: 'bridge', name: 'br-wan', ports: [ 'lan4', 'pon0.100' ] };
	let wb = voice.wan_bridge(bw, [ { '.type': 'device', type: 'bridge', name: 'br-lan', ports: [ 'lan1' ] }, bd ]);

	ok(voice.WAN_BRIDGE_PROTO == 'none' && wb?.device == 'br-wan' && join(',', wb.ports) == 'lan4,pon0.100', `wan_bridge: the bridge and its ports (${sprintf('%J', wb)})`);
	ok(join(',', voice.wan_bridge(bw, { cfg0a: { ...bd, ports: 'pon0 lan4' } })?.ports ?? []) == 'pon0,lan4', 'wan_bridge: devices by name, ports as a string');
	ok(join(',', voice.wan_bridge(bw, [ { '.type': 'device', type: '8021q', name: 'lan1.100', ifname: 'lan1', vid: '100' }, { ...bd, ports: [ 'lan1.100', 'pon0.100' ] } ])?.ports ?? []) == 'lan1.100,pon0.100',
		'wan_bridge: only a VLAN of the LAN port bridged');
	ok(voice.wan_bridge({ ...bw, proto: 'pppoe' }, [ bd ]) == null, 'wan_bridge: PPPoE on the bridge is no bridge mode');
	ok(voice.wan_bridge(bw, [ { ...bd, type: '8021q' } ]) == null && voice.wan_bridge(bw, [ { ...bd, name: 'br-x' } ]) == null,
		'wan_bridge: the device must be a bridge of that name');
	ok(voice.wan_bridge({ ...bw, device: 'pon0.100' }, [ bd ]) == null && voice.wan_bridge(null, [ bd ]) == null && voice.wan_bridge(bw, null) == null,
		'wan_bridge: proto none on a port, no WAN, no devices');
	ok(voice.wan_bridge(bw, [ { ...bd, '.type': 'interface' } ]) == null, 'wan_bridge: only device sections');

	/* passthrough: this router dials, the router behind holds the address */
	let pt = { '.type': 'interface', proto: voice.WAN_PASSTHROUGH_PROTO, device: 'pon0.100', downstream: 'lan1.100', username: 'u@example.net' };
	let wp = voice.wan_passthrough(pt);

	ok(voice.WAN_PASSTHROUGH_PROTO == 'pppoept' && wp?.device == 'pon0.100' && wp.downstream == 'lan1.100' && join(',', wp.ports) == 'lan1.100,pon0.100',
		`wan_passthrough: the fibre VLAN and the LAN port (${sprintf('%J', wp)})`);
	ok(voice.wan_passthrough({ ...pt, proto: 'pppoe' }) == null && voice.wan_passthrough(bw) == null && voice.wan_passthrough(null) == null &&
		voice.wan_passthrough({ ...pt, device: '' }) == null, 'wan_passthrough: PPPoE, bridge mode, no WAN, no device');
	wp = voice.wan_passthrough({ ...pt, downstream: null });
	ok(wp?.device == 'pon0.100' && wp.downstream === null && join(',', wp.ports) == 'pon0.100', 'wan_passthrough: without a LAN port the WAN is still the owner\'s');
	ok(voice.wan_bridge(pt, [ bd ]) == null, 'wan_bridge: passthrough is no bridge mode');

	/* the catalog keys the web UI reads */
	let c = voice.catalog(null);

	ok(c.webphone?.defaults?.port == '8089' && c.webphone.defaults.extension == '101' && c.webphone.defaults.line_extension == '200', 'catalog.webphone.defaults');
	ok(join(' ', c.webphone.port_reserved) == '80 443 8088' && c.webphone.user == 'webphone' && c.webphone.ws_path == '/ws', 'catalog.webphone rules');
	ok(c.number_re == '^[0-9+*#]{1,32}$' && c.callerid_re == c.number_re && c.line_re == '^line[0-9]$' && c.tataplay_user_re == '^50([0-9]{10})$',
		'catalog: regex sources');
	ok(c.sip_port?.tls == '5061' && c.expiry?.max == 86400 && c.call_log_max == 200 && c.default_line == 'line0' && c.tone_default == 'us',
		'catalog: ports, expiry, call log, line, tones');
	ok(length(filter(c.regions, (r) => r.alias != null)) == 1, 'catalog.regions: the one alias');
	ok(json(sprintf('%J', c)) != null, 'catalog: plain JSON with the new keys');
}

/* the shipped config sets nothing but the spec defaults (instance, source
 * and an account's line, '' meaning DEFAULT_LINE, aside) */
{
	let sec = null, conf = {}, types = {};

	for (let l in split(fs.readfile(`${dir}/../files/g2425g-voice.config`), '\n')) {
		let m = match(l, /^config ([a-z_]+) '([a-z0-9_]+)'/);

		if (m) { sec = m[2]; types[sec] = m[1]; conf[sec] = {}; continue; }
		m = match(l, /^[ \t]+(option|list) ([a-z_]+) '([^']*)'/);
		if (m && sec) conf[sec][m[2]] = (m[1] == 'list') ? [ ...(conf[sec][m[2]] ?? []), m[3] ] : m[3];
	}

	let spec = { voice: voice.validate_main, line: voice.validate_line, account: voice.validate_account, softphone: voice.validate_softphone };

	for (let s, o in conf) {
		let d = spec[types[s]]?.({}).value;

		ok(d != null, `config: section ${s} has a spec`);
		for (let k, v in o) {
			if ((types[s] == 'account' && k in [ 'instance', 'source', 'line' ]))
				continue;
			ok(sprintf('%J', v) == sprintf('%J', d?.[k]), `config: ${s}.${k} '${v}' is not the spec default '${d?.[k]}'`);
		}
	}
}

if (!update)
	print(`g2425g-voice: ${passed} passed, ${failed} failed\n`);
exit(failed ? 1 : 0);
