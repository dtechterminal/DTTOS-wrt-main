// pt-pd.uc on packet bytes: ucode pd-unit.uc <ucode with its -L options> <pt-pd.uc> <scratch dir>
// Each case is a list of input lines for its -x mode and what must come out.
'use strict';

import * as fs from 'fs';

const [ UC, PD, DIR ] = ARGV;
const P1 = '20010db8000100020000000000000000', P2 = '20010db8000100030000000000000000';
const K1 = '2001:db8:1:2::/64', K2 = '2001:db8:1:3::/64';
const LL = 'fe80::2', LL2 = 'fe80::3';
const SID = '00030001020000000001', C1 = '000300010200000000aa', C2 = '000300010200000000bb';
let fails = 0, count = 0;

function ok(c, name) {
	count++;
	if (!c) {
		fails++;
		print(`FAIL ${name}\n`);
	}
}

const h16 = (n) => sprintf('%04x', n), h32 = (n) => sprintf('%08x', n);
const o = (code, data) => h16(code) + h16(length(data) / 2) + data;
const msg = (t, ...opts) => sprintf('%02x', t) + 'abcdef' + join('', opts);
const pfx = (p, pref, valid, len) => o(26, h32(pref ?? 0) + h32(valid ?? 0) + sprintf('%02x', len ?? 64) + p);
const pd = (iaid, ...sub) => o(25, h32(iaid) + h32(0) + h32(0) + join('', sub));
const na = (iaid, ...sub) => o(3, h32(iaid) + h32(0) + h32(0) + join('', sub));
const cid = (c) => o(1, c ?? C1), srv = (s) => o(2, s ?? SID);
const pkt = (hex, ll) => `pkt ${ll ?? LL} ${hex}`;
const st = (s) => sprintf('%J', { up: true, prefix: K1, preferred: 3000, valid: 6000, at: 100, old: [], dns: [ '192.0.2.53' ], ...(s ?? {}) });

/* lines: strings, or { state: json } to replace state.json (needs a run of its own: see runs) */
function run(state, lines, keep) {
	if (!keep)
		fs.unlink(`${DIR}/pd.json`);
	fs.writefile(`${DIR}/state.json`, state);
	fs.writefile(`${DIR}/in`, join('\n', lines) + '\n');

	let p = fs.popen(`${UC} ${PD} -x -i lan1.4051 -t 6051 -m 02:00:00:00:00:01 -s ${DIR}/state.json < ${DIR}/in 2>&1`);
	let out = p.read('all');

	if (p.close() != 0)
		ok(false, `exit status: ${out}`);

	let all = split(trim(out), '\n');

	return { pkts: filter(all, (l) => match(l, /^(none|[0-9a-f]+)$/)), ip: filter(all, (l) => match(l, /^ip /)), all };
}

/* an answer: { type, xid, opts: { code: [ hex ] } }; sub-options with subs() */
function subs(hex_, from) {
	let r = {};

	for (let i = from; i < length(hex_);) {
		let c = hex(substr(hex_, i, 4)), n = hex(substr(hex_, i + 4, 4)) * 2;

		ok(i + 8 + n <= length(hex_), 'answer: option length');
		r[c] = r[c] ?? [];
		push(r[c], substr(hex_, i + 8, n));
		i += 8 + n;
	}

	return r;
}
const dec = (x) => x == null || x == 'none' ? null : { type: hex(substr(x, 0, 2)), xid: substr(x, 2, 6), opts: subs(x, 8) };
/* the prefixes of the first IA_PD: "hex pref valid" */
const pfxs = (a) => map(subs(a?.opts?.['25']?.[0] ?? '', 24)['26'] ?? [], (x) => `${substr(x, 18)}/${hex(substr(x, 16, 2))} ${hex(substr(x, 0, 8))} ${hex(substr(x, 8, 8))}`);
const stat = (a, c) => hex(substr(subs(a?.opts?.[c ?? '25']?.[0] ?? '', 24)['13']?.[0] ?? 'ffff', 0, 4));
const js = () => json(fs.readfile(`${DIR}/pd.json`));
const eq = (a, b, name) => ok(sprintf('%J', a) == sprintf('%J', b), `${name}: ${sprintf('%J', a)}, not ${sprintf('%J', b)}`);

/* SOLICIT, REQUEST, RENEW, REBIND */
let r = run(st(), [ 'time 100', pkt(msg(1, cid(), pd(1))), pkt(msg(3, cid(), srv(), pd(1))), 'time 160',
	pkt(msg(5, cid(), srv(), pd(1, pfx(P1)))), pkt(msg(6, cid(), pd(1, pfx(P1)))) ]);
let a = map(r.pkts, dec);

eq([ a[0].type, a[0].xid, a[0].opts['1'], a[0].opts['2'], a[0].opts['7'], a[0].opts['82'] ], [ 2, 'abcdef', [ C1 ], [ SID ], [ 'ff' ], [ '0000003c' ] ], 'advertise');
eq(pfxs(a[0]), [ `${P1}/64 900 1800` ], 'advertise: the whole prefix');
eq(substr(a[0].opts['25'][0], 0, 24), h32(1) + h32(60) + h32(90), 'IAID, T1, T2');
ok(!('23' in a[0].opts), 'IPv4 DNS servers are not sent');
eq([ a[1].type, pfxs(a[1]) ], [ 7, [ `${P1}/64 900 1800` ] ], 'request');
eq([ a[2].type, pfxs(a[2]), a[3].type, pfxs(a[3]) ], [ 7, [ `${P1}/64 900 1800` ], 7, [ `${P1}/64 900 1800` ] ], 'renew, rebind');
eq(r.ip[0], `ip -6 route replace ${K1} via ${LL} dev lan1.4051 table 6051`, 'route');
ok(index(join('\n', r.all), 'ip ') > index(join('\n', r.all), r.pkts[0]), 'a solicit alone sets no route');
eq(js(), { prefix: K1, ll: LL, duid: C1, iaid: '00000001', renewed: 160 }, 'pd.json');

/* a restarted server: the lease from pd.json; release only with its own IAID */
r = run(st(), [ 'time 170', pkt(msg(1, cid(C2), pd(1)), LL2), pkt(msg(8, cid(), srv(), pd(9))), pkt(msg(8, cid(), srv(), pd(1))) ], true);
a = map(r.pkts, dec);
eq([ stat(a[0]), stat(a[1]), a[2].type, a[2].opts['13'] ], [ 6, 3, 7, [ '0000' ] ], 'restart: another client waits; release');
eq([ r.ip[-1], js().prefix ], [ `ip -6 route del ${K1} dev lan1.4051 table 6051`, null ], 'release: route and lease gone');

/* rapid commit; one client at a time; silence frees it; the new link-local counts */
r = run(st(), [ 'time 100', pkt(msg(1, cid(), o(14, ''), pd(1))), pkt(msg(3, cid(C2), srv(), pd(1)), LL2), 'time 279',
	pkt(msg(6, cid(C2), pd(1, pfx(P1))), LL2), 'time 280', pkt(msg(3, cid(C2), srv(), pd(1)), LL2), pkt(msg(5, cid(), srv(), pd(1, pfx(P1)))) ]);
a = map(r.pkts, dec);
eq([ a[0].type, a[0].opts['14'], pfxs(a[0]) ], [ 7, [ '' ], [ `${P1}/64 900 1800` ] ], 'rapid commit');
eq([ stat(a[1]), pfxs(a[2]) ], [ 6, [ `${P1}/64 0 0` ] ], 'a second client: no prefix');
eq([ pfxs(a[3]), pfxs(a[4]) ], [ [ `${P1}/64 900 1800` ], [ `${P1}/64 0 0` ] ], 'after 180 s of silence it moves');
eq(r.ip[-1], `ip -6 route replace ${K1} via ${LL2} dev lan1.4051 table 6051`, 'and the route with it');

/* lifetimes: what is left upstream; the last seconds; over */
r = run(st({ preferred: 100, valid: 200, at: 100 }), [ 'time 150', pkt(msg(3, cid(), srv(), pd(1))), 'time 290', pkt(msg(5, cid(), srv(), pd(1, pfx(P1)))),
	'time 300', pkt(msg(1, cid(), pd(1))) ]);
a = map(r.pkts, dec);
eq([ pfxs(a[0]), pfxs(a[1]), stat(a[2]) ], [ [ `${P1}/64 50 150` ], [ `${P1}/64 0 10` ], 6 ], 'lifetimes from upstream');
eq(substr(a[1].opts['25'][0], 8, 16), h32(5) + h32(8), 'T1 and T2 before the end');
eq(r.ip[-1], `ip -6 route del ${K1} dev lan1.4051 table 6051`, 'expiry: route gone');

/* the prefix changed: the old one ends */
run(st(), [ 'time 100', pkt(msg(3, cid(), srv(), pd(1))) ]);
r = run(st({ prefix: K2, old: [ K1 ] }), [ 'time 130', 'tick', 'time 160', pkt(msg(5, cid(), srv(), pd(1, pfx(P1)))) ], true);
a = map(r.pkts, dec);
eq(pfxs(a[0]), [ `${P2}/64 900 1800`, `${P1}/64 0 0` ], 'new prefix, old one with lifetime 0');
eq(r.ip, [ `ip -6 route del ${K1} dev lan1.4051 table 6051`, `ip -6 route replace ${K2} via ${LL} dev lan1.4051 table 6051` ], 'routes at a change');

run(st(), [ 'time 100', pkt(msg(3, cid(), srv(), pd(1))) ]);
r = run(st({ prefix: K2, old: [ K1 ] }), [ 'time 160', pkt(msg(5, cid(), srv(), pd(1))), 'time 220', pkt(msg(5, cid(), srv(), pd(1, pfx(P2)))) ], true);
eq(map(r.pkts, (x) => pfxs(dec(x))), [ [ `${P2}/64 900 1800`, `${P1}/64 0 0` ], [ `${P2}/64 900 1800` ] ], 'an old prefix the client did not list: named once');

run(st(), [ 'time 100', pkt(msg(3, cid(), srv(), pd(1))) ]);
r = run(st({ prefix: K2, old: [ K1 ] }), [ 'time 160', ...map([ 1, 2, 3, 4 ], () => pkt(msg(5, cid(), srv(), pd(1, pfx(P2), pfx(P1))))) ], true);
eq(map(r.pkts, (x) => length(pfxs(dec(x)))), [ 2, 2, 2, 1 ], 'an ended prefix the client keeps listing: named three times');

/* no session: a new client gets NoPrefixAvail, the old one the rest of its grant */
for (let s in [ { prefix: null }, { up: false } ]) {
	run(st(), [ 'time 100', pkt(msg(3, cid(), srv(), pd(1))) ]);
	r = run(st(s), [ 'time 400', pkt(msg(5, cid(), srv(), pd(1, pfx(P1)))), pkt(msg(1, cid(C2), pd(1)), LL2) ], true);
	a = map(r.pkts, dec);
	eq([ pfxs(a[0]), stat(a[1]) ], [ [ `${P1}/64 600 1500` ], 6 ], 'session down');
	eq(r.ip, [ `ip -6 route del ${K1} dev lan1.4051 table 6051` ], 'session down: no route');
	r = run(st(), [ 'time 420', 'tick' ], true);
	eq(r.ip, [ `ip -6 route replace ${K1} via ${LL} dev lan1.4051 table 6051` ], 'session back: route without waiting for the client');
}
r = run(st({ prefix: null }), [ 'time 100', pkt(msg(5, cid(), srv(), pd(1))) ]);
eq(stat(dec(r.pkts[0])), 3, 'renew of nothing: NoBinding');

/* IA_NA next to IA_PD; a second IA_PD; other delegation sizes; DNS; Information-request; Confirm */
r = run(st({ dns: [ '192.0.2.53', '2001:db8::53' ] }), [ 'time 100', pkt(msg(1, cid(), na(7), pd(1), pd(2))), pkt(msg(11)),
	pkt(msg(4, cid(), na(1, o(5, P1 + h32(0) + h32(0))))), pkt(msg(4, cid(), na(1))), pkt(msg(9, cid(), srv(), na(1))) ]);
a = map(r.pkts, dec);
eq([ stat(a[0], '3'), substr(a[0].opts['3'][0], 0, 8), pfxs(a[0]) ], [ 2, '00000007', [ `${P1}/64 900 1800` ] ], 'IA_NA: NoAddrsAvail, IA_PD as usual');
eq(hex(substr(subs(a[0].opts['25'][1], 24)['13'][0], 0, 4)), 6, 'a second IA_PD');
eq([ a[0].opts['23'], a[1].type, a[1].opts['23'], a[1].opts['1'] ], [ [ '20010db8000000000000000000000053' ], 7, [ '20010db8000000000000000000000053' ], null ], 'DNS; Information-request');
eq([ a[2].type, a[2].opts['13'], a[3], a[4].type ], [ 7, [ '0004' ], null, 7 ], 'Confirm, Decline');
r = run(st({ prefix: '2001:db8:1:2ff::/56' }), [ 'time 100', pkt(msg(1, cid(), pd(1, pfx(P2, 0, 0, 60)))) ]);
eq(pfxs(dec(r.pkts[0])), [ '20010db8000102000000000000000000/56 900 1800' ], 'a /56 whole, host bits cleared, the hint ignored');

/* bad state files: no prefix, no crash */
for (let s in [ '', '{', '[]', 'null', st({ prefix: '2001:db8::1;reboot/64' }), st({ prefix: [ K1 ] }), st({ prefix: '192.0.2.0/24' }), st({ prefix: '2001:db8::/200' }), st({ prefix: '::/0' }) ])
	eq(stat(dec(run(s, [ 'time 100', pkt(msg(1, cid(), pd(1))) ]).pkts[0])), 6, `state.json ${s}`);

/* hostile: dropped whole, no answer, no route, no lease */
let good = msg(3, cid(), srv(), pd(1, pfx(P1)));
let long = '';

for (let i = 0; i < 131; i++)
	long += 'aa';

let many = [], bad = [
	'', '01', '03abcd', msg(3), msg(2, cid(), pd(1)), msg(7, cid(), srv(), pd(1)), msg(12, cid(), pd(1)), msg(255, cid(), pd(1)), msg(0, cid()),
	msg(3, cid(), pd(1)), msg(3, cid(), srv('00030001020000000002'), pd(1)), msg(1, cid(), srv(), pd(1)), msg(6, cid(), srv(), pd(1)),
	msg(3, o(1, ''), srv(), pd(1)), msg(3, o(1, 'aaaa'), srv(), pd(1)), msg(3, o(1, long), srv(), pd(1)),
	msg(3, cid(), srv(), o(25, '')), msg(3, cid(), srv(), o(25, '0000000100000000')), msg(3, cid(), srv(), '0019ffff00000001'),
	msg(3, cid(), srv(), pd(1, '001a')), msg(3, cid(), srv(), pd(1, o(26, '00'))), msg(3, cid(), srv(), pd(1, '001affff')),
	msg(3, cid(), srv(), pd(1, pfx(P1, 0, 0, 129))), msg(3, cid(), srv(), pd(1), pd(2, o(26, ''))), msg(3, cid(), srv(), o(3, '00')), msg(11, pd(1))
];

for (let i = 0; i < 65; i++)
	push(many, o(6, '0017'));
push(bad, msg(3, cid(), srv(), pd(1), ...many));
push(bad, msg(3, cid(), srv(), ...map([ 1, 2, 3, 4, 5, 6, 7, 8, 9 ], (i) => pd(i))));
r = run(st(), [ 'time 100', ...map(bad, (b) => pkt(b)), pkt(good, '2001:db8::9'), pkt(good, '::'), pkt(good, 'fe80::1;id') ]);
eq([ length(r.pkts), length(filter(r.pkts, (x) => x != 'none')), r.ip ], [ length(bad) + 3, 0, [] ], 'hostile packets');
ok(!fs.stat(`${DIR}/pd.json`), 'hostile packets: no lease');

/* a good message cut at every byte: an answer only where an option ends */
let cuts = [], sound = {};

for (let i = 0; i < length(good); i += 2)
	push(cuts, pkt(substr(good, 0, i)));
sound[length(msg(3, cid(), srv())) / 2] = true;
r = run(st(), [ 'time 100', ...cuts ]);
for (let i, x in r.pkts)
	ok((x != 'none') == !!sound[i], `cut to ${i} bytes: ${x}`);
eq(r.ip, [], 'cut packets: no route');

/* one byte changed at a time (three values each): never a crash, answers stay well-formed */
let flips = [];

for (let i = 0; i < length(good); i += 2)
	for (let v in [ '00', '7f', 'ff' ])
		push(flips, pkt(substr(good, 0, i) + v + substr(good, i + 2)));
r = run(st(), [ 'time 100', ...flips ]);
eq(length(r.pkts), length(flips), 'changed bytes: one result each');
for (let x in r.pkts)
	dec(x);
for (let x in r.ip)
	ok(match(x, /^ip -6 route (replace 2001:db8:1:2::\/64 via fe80::2|del 2001:db8:1:2::\/64) dev lan1\.4051 table 6051$/), `changed bytes: ${x}`);

/* a renewal with many foreign prefixes: capped */
let l = [];

for (let i = 0; i < 40; i++)
	push(l, pfx(sprintf('20010db8%04x00000000000000000000', i)));
r = run(st(), [ 'time 100', pkt(msg(5, cid(), srv(), pd(1, ...l))) ]);
eq(length(pfxs(dec(r.pkts[0]))), 9, 'at most 8 old prefixes');

print(fails ? `pd-unit: ${fails} of ${count} checks failed\n` : `pd-unit: ${count} checks OK\n`);
exit(fails ? 1 : 0);
