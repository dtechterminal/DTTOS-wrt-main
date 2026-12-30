// Host-test stub of the ucode ubus module: answers come from the JSON file
// $PT_TEST_UBUS ({ "<object> <method>": reply }), read at every call.
'use strict';

import { readfile } from 'fs';

export function connect() {
	return {
		call: (obj, method) => json(readfile(getenv('PT_TEST_UBUS')) ?? '{}')[`${obj} ${method}`],
		disconnect: () => null
	};
}
