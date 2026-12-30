// SPDX-License-Identifier: GPL-2.0-only
//
// rpcd object cortex.passthrough: PPPoE passthrough for the web UI. Every
// method runs /usr/sbin/g2425g-passthrough and returns its JSON:
//   status {}                       see there
//   enable { downstream?, vlan? }   -> { ok } or { error }
//   trial { minutes, downstream?, vlan? }
//   confirm {}, revert {}
// The PPPoE login is in none of the answers.
'use strict';

import { popen } from 'fs';

const PROG = '/usr/sbin/g2425g-passthrough';

function run(...args) {
	/* nothing but these characters reaches the shell */
	for (let a in args)
		if (!match(a, /^[A-Za-z0-9._-]*$/)) return { error: 'badargument' };

	let p = popen(join(' ', [ PROG, ...map(args, (a) => `'${a}'`) ]) + ' 2>/dev/null', 'r');
	let out = p?.read('all');

	p?.close();
	try { return json(out); }
	catch (e) { return { error: 'failed' }; }
}

/* LANPORT and VLAN of enable and trial, both optional */
function port_args(a) {
	return a.downstream ? [ a.downstream, ...(a.vlan ? [ '' + a.vlan ] : []) ] : [];
}

return {
	'cortex.passthrough': {
		status: { call: () => run('status') },
		enable: { args: { downstream: '', vlan: 0 }, call: (req) => run('enable', ...port_args(req.args)) },
		trial: { args: { minutes: 0, downstream: '', vlan: 0 }, call: (req) => run('trial', '' + (req.args.minutes ?? ''), ...port_args(req.args)) },
		confirm: { call: () => run('confirm') },
		revert: { call: () => run('revert') }
	}
};
