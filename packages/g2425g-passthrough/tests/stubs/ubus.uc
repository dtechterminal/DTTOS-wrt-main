// Host-test stub of the ucode ubus module: answers come from the JSON file
// $PT_TEST_UBUS ({ "<object> <method>": reply }), read at every call. Events for
// procd go to $PT_TEST_EVENTS, one package per line.
'use strict';

import { readfile, open } from 'fs';

export function connect() {
	return {
		call: (obj, method, args) => {
			if (obj == 'service' && method == 'event' && getenv('PT_TEST_EVENTS')) {
				let f = open(getenv('PT_TEST_EVENTS'), 'a');

				f.write(`${args.type} ${args.data.package}\n`);
				f.close();
			}

			return json(readfile(getenv('PT_TEST_UBUS')) ?? '{}')[`${obj} ${method}`];
		},
		disconnect: () => null
	};
}
