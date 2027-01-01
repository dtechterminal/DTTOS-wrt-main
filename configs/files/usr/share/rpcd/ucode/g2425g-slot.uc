// rpcd ucode plugin: object "g2425g.slot" (Nokia G-2425G boot slots).
//
//   status                     -> { available, state, check_failed, record{...},
//                                   deadman{...}, max_fail, next_slot, default_slot,
//                                   slots{...} }
//   keep      { dry_run }      -> { ok, output, save_dir }   commits the slot
//                                 that runs
//   revert    { dry_run }      -> { ok, output, save_dir, rebooting }
//                                 commit-slot0, then reboot into stock; when
//                                 there is no stock firmware any more, only on
//                                 a trial: a reboot starts the version before
//   previous  { dry_run }      -> { ok, output, rebooting }  start the version
//                                 before, in the other slot
//   keep_stock { on }          -> { ok }   the person has chosen: keep the stock
//                                 firmware, or (on: false) let updates have its place
//   keepalive                  -> { ok, deadman{...} }       touch /tmp/keepalive
//
// state: "trial"     the next boot is the other slot unless this one is kept
//        "checking"  the same after an update, while g2425g-bootcount still
//                    checks the new version: it commits the slot by itself,
//                    so there is nothing to keep
//        "committed" the slot that runs is the default
//        "unknown"   anything else
// slots: what /usr/sbin/g2425g-slots found (its $CACHE): running and other
// ('A'|'B'), kind of the other slot ('stock', 'openwrt', or 'broken' after an
// update that did not get through), release in it, failed (the release that
// did not), count of confirmed updates and count_min of them before the stock
// firmware may be replaced, ready / why when that is not possible here.
// stock_name: whose firmware that is. keep_stock: what the person has chosen (uci
// system.@system[0].keep_stock, 1 or 0), null before that. An update asks then;
// g2425g-slots takes the choice out once the stock firmware is gone.
// check_failed: a trial after an update whose check is over without a commit
// (not healthy in time, the commit failed, or the check itself was ended):
// nobody commits it any more, so a person has to choose.
// max_fail: failed starts before the bootloader returns to slot A;
// next_slot / default_slot: 'A', 'B' or null, the slot the next boot and
// the boots after it start (the bootloader boots next_active once, then
// commit), so the web UI need not decode the record words.
//
// Every change goes through /usr/sbin/g2425g-bootflag, which checks its own
// preconditions (slot B valid, stock still valid, records consistent) and
// saves the old flag blocks first. dry_run runs it without --write: it
// prints the planned change, touches no flash and never reboots.
'use strict';

import { popen, readfile, writefile, access, unlink, mkdir } from 'fs';

const BF = '/usr/sbin/g2425g-bootflag';
const SAVE = '/root/g2425g-flag-save';
const SLOTS = '/usr/sbin/g2425g-slots';
const STOCK_NAME = 'Nokia';
const SLOTS_CACHE = '/tmp/g2425g-slots';	/* its CACHE: no process for every poll */
/* tools/flash/common.h BOOT_FAIL_MAX (ci/ssot.d/release.sh checks it) */
const BOOT_FAIL_MAX = 9;
/* an update's mark: bootcount, or keep below, commits and removes it */
const PENDING = '/etc/g2425g-commit-pending';
/* bootcount's process; the last service to start, so none yet for a while */
const CHECK_PID = '/tmp/g2425g-bootcount.pid';
const CHECK_STARTS = 300;	/* s of uptime until it must be there */
const WORDS = [ 'commit', 'next_active', 'image0_is_valid', 'image1_is_valid',
		'boot_fail_num', 'active' ];
/* tools/flash/bootflag.c VALID_BE: "valid" in w2/w3 as G-2425G-A units of
 * issue #67 store it (bytes 00 00 00 01); read as 1, so record.image0_is_valid
 * and image1_is_valid stay 0/1 for the web UI (ci/ssot.d/release.sh checks
 * the copy) */
const VALID_BE = 16777216;

function run(cmd) {
	const p = popen(cmd + ' 2>&1', 'r');

	if (!p)
		return { rc: -1, out: 'cannot run ' + cmd };

	const out = p.read('all');
	const rc = p.close();

	return { rc, out: trim(out ?? '') };
}

// "bootflag state": key=value lines from the flag copy (the one the
// bootloader reads) plus records_match=0|1. ci/build.sh images always ship
// the bootflag built with this file; a hand-built image may carry an older
// one without "state" (usage, non-zero exit): then parse the first (flag)
// record of "show", like /lib/g2425g/bootflag.sh does.
function record_state() {
	const r = run(BF + ' state');
	const w = {};

	if (r.rc != 0)
		return null;

	for (let line in split(r.out, '\n')) {
		const m = match(line, /^([a-z0-9_]+)=(\d+)$/);

		if (m && (m[1] in WORDS || m[1] == 'records_match'))
			w[m[1]] = +m[2];
	}

	if (w.records_match != null)
		w.records_match = (w.records_match == 1);

	return length(w) == 7 ? w : null;
}

function record_show() {
	const r = run(BF + ' show');
	const w = {};

	if (r.rc != 0)
		return null;

	// the flag partition is printed first, flagback second
	for (let line in split(r.out, '\n')) {
		const m = match(line, /^  w([0-5]) +[a-z0-9_]+ += (\d+) \(/);

		if (m && w[WORDS[+m[1]]] == null)
			w[WORDS[+m[1]]] = +m[2];
	}

	w.records_match = !!match(r.out, /records \(0x00-0x7b\): MATCH/);

	return length(w) == 7 ? w : null;
}

function record() {
	const w = record_state() ?? record_show();

	for (let k in [ 'image0_is_valid', 'image1_is_valid' ])
		if (w?.[k] == VALID_BE)
			w[k] = 1;

	return w;
}

/* not an import: a host test has no uci */
function keep_stock(on) {
	const sys = '@system[0]';

	try {
		const c = require('uci').cursor();

		if (on == null)
			return { '1': true, '0': false }[c.get('system', sys, 'keep_stock') ?? ''];
		c.set('system', sys, 'keep_stock', on ? '1' : '0');
		return c.commit('system') == true;
	}
	catch (e) { return on == null ? null : false; }
}

const uptime = () => +split(readfile('/proc/uptime') ?? '', /[ .]/)[0];

function deadman() {
	const pid = +trim(readfile('/tmp/deadman.pid') ?? '');
	const st = split(trim(readfile('/tmp/deadman.state') ?? ''), ' ');
	const armed = pid > 0 && !!access('/proc/' + pid + '/cmdline');
	const now = time();
	const limit = +st[1];
	/* the uptime of the last keepalive (third field) when the dead-man
	   writes it: the clock can jump (NTP) after preinit armed it; else the
	   epoch time, as older images wrote it */
	const up = uptime();
	const by_up = length(st) > 2 && st[2] != '' && up > 0;
	const last = by_up ? +st[2] : +st[0], cur = by_up ? up : now;

	return {
		armed,
		now,
		window: limit || null,
		remaining: (armed && (last || by_up) && limit) ? max(0, last + limit - cur) : null
	};
}

/* is the version of the last update still being checked? */
function checking() {
	const pid = +trim(readfile(CHECK_PID) ?? '');

	return pid > 0 ?
		index(readfile(`/proc/${pid}/cmdline`) ?? '', 'g2425g-bootcount') >= 0 :
		uptime() < CHECK_STARTS;
}

function slots() {
	const s = {};

	for (let line in split((access(SLOTS_CACHE) ? readfile(SLOTS_CACHE) : run(SLOTS + ' status').out) ?? '', '\n')) {
		const m = match(line, /^([a-z_]+)=([A-Za-z0-9 ._+-]*)$/);

		if (m)
			s[m[1]] = m[2];
	}

	return {
		running: s.running == 'A' ? 'A' : 'B',
		other: s.running == 'A' ? 'B' : 'A',
		kind: s.kind || 'stock',
		release: s.release || null,
		failed: s.failed || null,
		count: +s.count || 0,
		count_min: +s.count_min || 0,
		ready: s.ready == '1',
		why: s.why || null,
		stock_name: STOCK_NAME,
		keep_stock: keep_stock()
	};
}

function state(w, sl) {
	const here = sl.running == 'A' ? 0 : 1;

	if (!w || w.active != here)
		return 'unknown';
	if (w.commit == here && w.next_active == here)
		return 'committed';
	if (w.commit == 1 - here)
		return access(PENDING) && checking() ? 'checking' : 'trial';
	return 'unknown';
}

/* boot-flag slot index -> 'A' (0) | 'B' (1) | null */
function slot_name(i) {
	return i == 0 ? 'A' : i == 1 ? 'B' : null;
}

function status() {
	if (!access(BF, 'x'))
		return { available: false };

	const w = record();
	const sl = slots();
	const st = state(w, sl);

	return {
		available: !!w,
		state: st,
		check_failed: st == 'trial' && !!access(PENDING),
		record: w,
		deadman: deadman(),
		max_fail: BOOT_FAIL_MAX,
		next_slot: w ? slot_name(w.next_active) : null,
		default_slot: w ? slot_name(w.commit) : null,
		slots: sl
	};
}

function save_dir(what) {
	const d = trim(run('date +%Y%m%d-%H%M%S').out);

	mkdir(SAVE, 0700);
	return SAVE + '/' + d + '-' + what;
}

function stop_deadman() {
	const pid = +trim(readfile('/tmp/deadman.pid') ?? '');

	if (pid > 0)
		system('kill ' + pid + ' 2>/dev/null');
	unlink('/tmp/deadman.pid');
	unlink('/tmp/deadman.state');
}

function change(cmd, what, dry) {
	if (dry) {
		const r = run(BF + ' ' + cmd);
		return { ok: r.rc == 0, dry_run: true, output: r.out };
	}

	const dir = save_dir(what);

	if (!mkdir(dir, 0700))
		return { ok: false, output: 'cannot create ' + dir };

	const r = run(BF + ' ' + cmd + ' --write --save-dir ' + dir);

	system('logger -t g2425g-slot "' + cmd + ': ' + (r.rc == 0 ? 'done' : 'FAILED rc ' + r.rc) + '"');

	return { ok: r.rc == 0, dry_run: false, output: r.out, save_dir: dir };
}

/* in 3 seconds, so that this answer gets out. Not "-x /bin/sh":
   start-stop-daemon starts nothing when the program already runs, and shell
   services do (g2425g-leds) */
function reboot() {
	system('start-stop-daemon -S -b -x /sbin/reboot -- -d 3');
	return true;
}

const methods = {
	status: {
		call: function() {
			return status();
		}
	},

	keep: {
		args: { dry_run: true },
		call: function(req) {
			const mark = match(readfile(PENDING) ?? '', /^[a-z0-9 -]*/)?.[0] ?? '';
			const res = change(slots().running == 'A' ? 'commit-slot0' : 'commit-slot1', 'keep', req.args?.dry_run !== false);

			if (res.ok && !res.dry_run) {
				// OpenWrt is now the default: the trial's dead-man is done,
				// and bootcount has nothing left to commit
				stop_deadman();
				unlink(PENDING);
				system(`${SLOTS} started '${mark}' >/dev/null 2>&1 &`);
			}

			res.status = status();
			return res;
		}
	},

	revert: {
		args: { dry_run: true },
		call: function(req) {
			const dry = req.args?.dry_run !== false;
			const sl = slots();
			let res;

			if (sl.kind == 'stock')
				res = change('commit-slot0', 'revert', dry);
			else if (state(record(), sl) == 'trial')
				res = { ok: true, dry_run: dry, output: 'restart; the boot flags already name the other slot' };
			else
				res = { ok: false, dry_run: dry, output: 'refuse: the stock firmware is no longer on this router' };

			res.rebooting = res.ok && !dry && reboot();
			return res;
		}
	},

	previous: {
		args: { dry_run: true },
		call: function(req) {
			const dry = req.args?.dry_run !== false;
			const r = run(SLOTS + ' previous' + (dry ? '' : ' --write'));

			return { ok: r.rc == 0, dry_run: dry, output: r.out, rebooting: r.rc == 0 && !dry && reboot() };
		}
	},

	keep_stock: {
		args: { on: true },
		call: function(req) {
			/* without a clear answer nothing is chosen */
			return { ok: type(req.args?.on) == 'bool' && keep_stock(req.args.on) };
		}
	},

	keepalive: {
		call: function() {
			const d = deadman();

			if (d.armed)
				writefile('/tmp/keepalive', '');

			return { ok: d.armed, deadman: d };
		}
	}
};

// nothing here has to outlive a call: rpcd may free this plugin while idle
global.rpcd_idle_unload = true;

return { 'g2425g.slot': methods };
