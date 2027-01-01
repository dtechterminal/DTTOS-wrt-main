// rpcd ucode plugin: the factory reset of the web UI (Settings > Management).
// Everything is done by /usr/sbin/g2425g-reset, which the RESET button runs too.
//
//   status          -> { possible, wait, address, dhcp, wifi, failed }: what
//                      a reset does on this router, see "g2425g-reset status".
//                      failed: why the last try erased nothing, or null
//   run { confirm } -> { ok, address, message }: erases and restarts, one
//                      second after this answer. Only with confirm true.
//
// The command asks g2425g.slot, which is in this same rpcd: waiting for it here
// would stop both. So it runs on the side, and the answer goes out when it ends.
'use strict';

import { readfile, unlink } from 'fs';
import * as uloop from 'uloop';

const RESET = '/usr/sbin/g2425g-reset';
const FAILED = '/tmp/g2425g-reset.failed';
const ANSWER = '/tmp/g2425g-reset.answer';

let asked = 0;
const running = {};

/* then(status object) when the command has ended */
function status(then) {
	const n = ++asked, file = `${ANSWER}.${n}`;

	running[n] = uloop.process('/bin/sh', [ '-c', `exec ${RESET} status >${file} 2>/dev/null` ], getenv(), () => {
		const s = {};

		for (let line in split(readfile(file) ?? '', '\n')) {
			const m = match(line, /^([a-z]+)=(.*)$/);

			if (m)
				s[m[1]] = m[2];
		}
		unlink(file);
		delete running[n];

		then({
			possible: s.possible == '1',
			wait: s.wait == '1',
			address: s.address || null,
			dhcp: s.dhcp == '1',
			wifi: s.wifi == '1',
			failed: s.failed ?? null
		});
	});
}

const methods = {
	status: {
		call: function(req) {
			status((s) => req.reply(s));

			return req.defer();
		}
	},

	run: {
		args: { confirm: true },
		call: function(req) {
			if (req.args?.confirm !== true)
				return { ok: false, message: 'not confirmed' };

			status((s) => {
				if (!s.possible)
					return req.reply({ ok: false, message: 'There are no settings on the flash that could be erased.' });
				if (s.wait)
					return req.reply({ ok: false, message: 'The router is still checking its firmware. Try again in about two minutes.' });

				/* so that the page does not read an old one */
				unlink(FAILED);
				/* on its own: rpcd is stopped by the restart */
				system(`(sleep 1; exec ${RESET} run "the web UI") </dev/null >/dev/null 2>&1 &`);
				req.reply({ ok: true, address: s.address });
			});

			return req.defer();
		}
	}
};

return { 'g2425g.reset': methods };
