// Host test of the cortex.gpon status method (files/cortex-gpon.uc) against
// fake driver files under $GPON_TEST_ROOT (tests/stubs/fs.uc maps the
// plugin's absolute paths there). ARGV: the plugin, the shipped gpon.sh.
'use strict';

import * as fs from 'realfs';

let plugin = ARGV[0], include = ARGV[1];
let root = getenv('GPON_TEST_ROOT');
if (length(root ?? '') < 8 || substr(root, 0, 1) != '/') die('GPON_TEST_ROOT: a fresh directory, please\n');
let passed = 0, failed = 0;

function ok(c, what) {
	if (c) passed++;
	else { failed++; warn(`FAIL: ${what}\n`); }
}

function eq(a, b, what) {
	ok(sprintf('%J', a) == sprintf('%J', b), `${what}: got ${sprintf('%J', a)}, want ${sprintf('%J', b)}`);
}

function mkdirs(d) {
	let p = '';

	for (let c in split(d, '/')) {
		if (c == '') continue;
		p += '/' + c;
		fs.mkdir(p);
	}
}

function put(path, text) {
	mkdirs(root + substr(path, 0, rindex(path, '/')));
	fs.writefile(root + path, text);
}

function clean() {
	system(`rm -rf '${root}'`);
	fs.mkdir(root);
}

function status() {
	return loadfile(plugin, { raw_mode: true })()['cortex.gpon'].status.call();
}

const RX = '/sys/bus/i2c/drivers/ux3320b1/0-0050/status';
const ONU = '/sys/bus/platform/drivers/gpon-onu/1fb64000.pon/status';
const MODS = 'i2c_en7528_sif 1 0 - Live 0x0\noptical_frontend 1 0 - Live 0x0\nux3320 1 0 - Live 0x0\n';

/* the receive-only optics, TX_DISABLE driven high */
clean();
put('/lib/g2425g/gpon.sh', fs.readfile(include));
put('/proc/modules', MODS);
put('/sys/kernel/debug/gpio', ' gpio-21  (   |tx-disable   ) out hi\n gpio-2  (  |x ) in lo\n');
put(RX, 'driver=ux3320 0.1-rx\nrx_power_nw=1234\nrx_los=0\ntx_disable_pin=1\nsoft_tx_disable=1\ntx_enabled=0\n');
let s = status();
eq(s.netdev, 'pon0', 'netdev from gpon.sh');
eq(s.modules, { i2c_en7528_sif: true, optical_frontend: true, ux3320: true, bosa_rx: false, phy_airoha_xpon: false,
	phy_airoha_xpon_en7528: false, gpon_rxmon: false, ux3320_onu: false, phy_airoha_xpon_onu: false,
	phy_airoha_xpon_en7528_onu: false, gpon_onu: false }, 'modules, load order');
eq(s.loaded, { i2c: true, optics: true, phy: false, mac: false }, 'loaded');
eq(s.tx_disable, { gpio21: 'asserted', optics_pin: true, optics_soft: true, optics_tx_enabled: false }, 'tx_disable');
eq(s.drivers, { ux3320: '0.1-rx', 'gpon-rxmon': null }, 'drivers');
eq(s.rx_power_uw, 1, 'rx_power_uw in whole microwatts');
eq(s.rx_power_dbm, -29.09, 'rx_power_dbm');
eq(s.tx_power_dbm, null, 'no tx power without the ONU driver');
eq([ s.build, s.onu, s.service, s.provider_wan ], [ 'rx-only', null, null, null ], 'rx-only build');

eq(s.optics, null, 'a UX3320 is not another chip');

/* another optics chip: named, untested, its readings in the same places */
clean();
put('/lib/g2425g/gpon.sh', fs.readfile(include));
put('/proc/modules', 'bosa_rx 1 0 - Live 0x0\n');
put('/sys/bus/i2c/drivers/bosa-rx/0-0051/status', 'driver=bosa-rx 0.1-rx\nchip=GN25L98\ntested=0\nlevel=receive\nid_raw=x\nrx_power_nw=10000\nrx_los=0\nsoft_tx_disable=1\ntx_enabled=0\ncalibration_loaded=1\n');
put('/var/run/g2425g-fibre/phase', 'rx-only\n');
s = status();
eq(s.optics, { chip: 'GN25L98', tested: false, level: 'receive', id_raw: 'x' }, 'another chip');
eq([ s.rx_power_dbm, s.ddm_calibrated, s.loaded.optics, s.drivers.ux3320, s.build, s.tx_disable.optics_tx_enabled, s.service.phase ],
	[ -20.0, true, true, null, 'rx-only', false, 'rx-only' ], 'another chip: readings');

/* the Richerlink RH821GWV-DG: its own GPIO and optics over the same include */
clean();
put('/lib/g2425g/gpon.sh', fs.readfile(include));
put('/lib/g2425g/gpon-rh821gwv.sh', fs.readfile(replace(include, /gpon\.sh$/, 'gpon-rh821gwv.sh')));
put('/tmp/sysinfo/board_name', 'richerlink,rh821gwv-dg\n');
put('/proc/modules', 'i2c_en7528_sif 1 0 - Live 0x0\nen7571_laser 1 0 - Live 0x0\ngpon_onu 1 0 - Live 0x0\n');
put('/sys/kernel/debug/gpio', ' gpio-16  (   |tx-disable   ) out hi\n gpio-21  (  |x ) in lo\n');
put('/sys/bus/i2c/drivers/en7571-laser/0-0070/status', 'driver=en7571 0.1\ncalibration=1\nrx_power_nw=10000\nrx_los=0\ntx_enabled=0\nbias_ua=0\n');
put(ONU, 'driver=gpon-onu 0.1-onu\nstate=O5\nlaser=on\nsynced=1\ntx_power_uw=1585\n');
s = status();
eq(s.tx_disable.gpio21, 'asserted', 'RH821GWV-DG: GPIO 16');
eq([ s.loaded.optics, s.modules.en7571_laser, s.modules.ux3320_onu ], [ true, true, null ], 'RH821GWV-DG: modules');
eq([ s.rx_power_dbm, s.tx_power_dbm, s.ddm_calibrated, s.drivers.ux3320, s.onu_state ], [ -20.0, 2.0, true, null, 'O5' ], 'RH821GWV-DG: readings');

/* TX_DISABLE not driven high; no optics reading */
clean();
put('/lib/g2425g/gpon.sh', fs.readfile(include));
put('/sys/kernel/debug/gpio', ' gpio-21  (   |tx-disable   ) out lo\n');
put(RX, 'driver=ux3320 0.1-rx\nrx_power_nw=0\n');
s = status();
eq(s.tx_disable.gpio21, 'not-asserted', 'gpio low');
eq([ s.rx_power_uw, s.rx_power_dbm ], [ 0, null ], 'no light');

/* the ONU driver bound: tx power in dBm, the fibre service's phase */
clean();
put('/lib/g2425g/gpon.sh', fs.readfile(include));
put('/proc/modules', 'i2c_en7528_sif 1 0 - Live 0x0\nux3320_onu 1 0 - Live 0x0\nphy_airoha_xpon_en7528_onu 1 0 - Live 0x0\ngpon_onu 1 0 - Live 0x0\n');
put('/sys/bus/i2c/drivers/ux3320-onu/0-0050/status', 'driver=ux3320 0.2-onu\nrx_power_nw=20000\ntx_power_uw=1742\nbias_ua=9000\n');
put(ONU, 'driver=gpon-onu 0.3\nstate=O5\nonu_id=7\nlaser=on\narmed=1\nsynced=1\nhalted=0\n');
put('/var/run/g2425g-fibre/phase', 'up\n');
put('/var/run/g2425g-fibre/last', 'registered (O5, ONU-ID 7)\n');
put('/var/run/g2425g-omci/datapath.json', '{"provisioned":true,"wan":[{"vid":4094,"proto":"pppoe","omci":true}]}');
s = status();
eq([ s.build, s.laser, s.onu_state, s.sync ], [ 'onu-tx', 'on', 'O5', 'locked' ], 'onu-tx build');
eq(s.loaded, { i2c: true, optics: true, phy: true, mac: true }, 'loaded (ONU modules)');
eq(s.onu.tx_power_uw, 1742, 'onu.tx_power_uw');
eq(s.tx_power_dbm, 2.41, 'tx_power_dbm');
eq(s.rx_power_dbm, -16.99, 'rx_power_dbm');
eq(s.onu.onu_id, 7, 'onu_id');
eq(s.onu.errors, null, 'no error counters from an older driver');
eq(s.service, { phase: 'up', last: 'registered (O5, ONU-ID 7)' }, 'service passthrough');
eq(s.provider_wan, { provisioned: true, vid: 4094, proto: 'pppoe', omci: true }, 'provider_wan, top VLAN');
put('/var/run/g2425g-omci/datapath.json', '{"provisioned":true,"wan":[{"vid":null,"proto":"pppoe","omci":true,"filter_vid":977}]}');
eq(status().provider_wan.vid, 977, 'provider_wan: the VLAN the OLT filters for');

put('/sys/bus/i2c/drivers/ux3320-onu/0-0050/status', 'driver=ux3320 0.2-onu\ntx_power_uw=0\n');
for (let v in [ 0, 4095 ]) {
	put('/var/run/g2425g-omci/datapath.json', `{"provisioned":false,"wan":[{"vid":${v},"proto":"x"}]}`);
	s = status();
	eq([ s.provider_wan.vid, s.provider_wan.proto ], [ null, null ], `provider_wan vid ${v}`);
}
eq(s.tx_power_dbm, null, 'tx power 0: no dBm');

/* the ONU driver's downstream error counters; BIP only once it was read */
put(ONU, 'driver=gpon-onu 0.3\nstate=O5\nlaser=on\nfec_ds=1\nfec_us=0\nfec_codewords=123456789\nfec_corrected=12\nfec_uncorrectable=0\nds_lof=2\n');
eq(status().onu.errors, { fec_down: true, fec_up: false, fec_codewords: 123456789, fec_corrected: 12,
	fec_uncorrectable: 0, lof: 2, bip: null }, 'error counters');
put(ONU, 'driver=gpon-onu 0.3\nstate=O5\nlaser=on\nbip_errors=0\n');
eq(status().onu.errors.bip, 0, 'bip read, no errors');

/* no include (a broken install): nothing read, nothing guessed */
clean();
put('/proc/modules', MODS);
put('/sys/kernel/debug/gpio', ' gpio-21  (   |tx-disable   ) out hi\n');
s = status();
eq([ s.netdev, s.modules, s.tx_disable.gpio21, s.loaded.i2c ], [ null, {}, 'unknown', true ], 'without gpon.sh');

system(`rm -rf '${root}'`);
print(`cortex.gpon status: ${passed} passed, ${failed} failed\n`);
exit(failed ? 1 : 0);
