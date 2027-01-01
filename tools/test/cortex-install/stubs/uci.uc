// uci for the cortex-install test: read-only, the config files as they are.
import * as fs from 'fs';

const unquote = (s) => replace(replace(s, /^['"]/, ''), /['"]$/, '');

return {
	cursor: () => ({
		get_all: (conf, section) => {
			let on = false, out = null;

			for (let l in split(fs.readfile(`/etc/config/${conf}`) ?? '', '\n')) {
				const m = match(l, /^[ \t]*(config|option)[ \t]+([^ \t]+)([ \t]+(.*))?$/);

				if (!m) continue;
				if (m[1] == 'config') {
					on = unquote(m[4] ?? '') == section;
					if (on) out = {};
				}
				else if (on)
					out[m[2]] = unquote(m[4] ?? '');
			}

			return out;
		}
	})
};
