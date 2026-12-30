// Host-test stub of the ucode uci module: the configs are one JSON file
// ($PT_TEST_UCI: { config: { section: { '.type', option: value } } }), in
// section order. commit() writes that config back.
'use strict';

import { readfile, writefile } from 'fs';

const FILE = getenv('PT_TEST_UCI');
const load_all = () => json(readfile(FILE));

export function cursor() {
	let st = load_all();
	let sec = (conf, s) => st[conf]?.[s];

	return {
		get: function(conf, s, o) {
			if (s == null) return null;
			return o == null ? sec(conf, s)?.['.type'] : sec(conf, s)?.[o];
		},
		get_all: (conf, s) => sec(conf, s) ? { ...sec(conf, s), '.name': s } : null,
		set: function(conf, s, o, v) {
			if (v == null) { st[conf] ??= {}; st[conf][s] ??= {}; st[conf][s]['.type'] = o; }
			else if (!sec(conf, s)) die(`set on missing section ${conf}.${s}\n`);
			/* libuci has no empty lists */
			else if (type(v) == 'array' && !length(v)) delete st[conf][s][o];
			else st[conf][s][o] = v;
			return true;
		},
		delete: function(conf, s, o) {
			if (o == null) delete st[conf]?.[s];
			else delete st[conf]?.[s]?.[o];
			return true;
		},
		foreach: function(conf, t, cb) {
			for (let n, s in st[conf] ?? {})
				if (t == null || s['.type'] == t) cb({ ...s, '.name': n });
		},
		commit: function(conf) {
			let all = load_all();

			if (st[conf] == null) return null;
			all[conf] = st[conf];
			writefile(FILE, sprintf('%.J\n', all));
			return true;
		},
		_dump: () => st
	};
}
