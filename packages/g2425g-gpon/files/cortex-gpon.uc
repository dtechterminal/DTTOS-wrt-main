// rpcd ucode plugin: object "cortex.gpon", read-only GPON status for the
// Cortex UI (Settings > Internet > Fibre). Package g2425g-gpon.
//
//   status -> {
//     build:        "rx-only",
//     laser:        "off (RX-only build)",
//     tx_disable:   { gpio21: "asserted" | "not-asserted" | "unknown",
//                     // gpio21: the board's TX_DISABLE GPIO (RH821GWV-DG: 16)
//                     optics_pin: true | false | null,     // UX3320 A2 0x6e bit 7 (pin sense;
//                                                          //  reads 0 while the chip is unconfigured)
//                     optics_soft: true | false | null,    // A2 0x6e bit 6, soft TX disable
//                     optics_tx_enabled: true | false | null }, // neither bit set
//     optics:       { chip, tested, level, id_raw } | null,  // an optics chip other than the
//                   // UX3320 (bosa-rx): level none | readings | receive, never transmit
//     loaded:       { i2c, optics, phy, mac },              // booleans
//     drivers:      { ux3320: "0.1-rx" | null (none, or other optics),
//                     "gpon-rxmon": "0.1-rx" | null },
//     rx_power_dbm: number | null,  rx_power_uw: number | null,
//     tx_power_dbm: number | null,  // the laser's output, with gpon-onu bound
//     temperature_c: number | null, voltage_v: number | null,
//     ddm_calibrated: false,        // DDM values are raw until the optics
//                                   // calibration is loaded (never, in RX-only)
//     los:          true | false | null,                    // optics RX LOS
//     phy:          { powered, ready, los } | null,
//     sync:         "locked" | "searching" | "no-signal" | "not-running",
//     sync_seconds: number,
//     onu_state:    "O1" | "O2" | "O3" | null,   // logical G.984.3 state
//     mac_state:    "O1" | "O2" | "off" | null,  // hardware, never beyond O2
//     upstream_overhead_seen: bool,
//     ds_frames, ds_superframe_delta: number | null,
//     ploam:        { total, broadcast, types: { name: count } } | null,
//     upstream:     { mac_bursts, mac_gem, phy_frames, phy_bursts } | null, // must stay 0
//     halted:       bool, halt_reason: string | null,
//     onu:          {  // the transmit-capable ONU driver (gpon-onu), when bound
//       state, onu_id, armed, laser, tx_power_uw, bias_ua,
//       omci: { rx, tx }, data: { rx, tx, tx_drop }, alloc_ids,
//       laser_on_total_ms, tx_window_remaining_s, deactivations,
//       errors: {  // downstream, since the driver set up the PHY; each field is
//                  // null when the driver does not send it, errors when none is sent
//         fec_down, fec_up,       // bool: forward error correction is active
//         fec_codewords, fec_corrected, fec_uncorrectable, // codewords, wrap at 2^32
//         lof,                    // losses of frame
//         bip } | null            // BIP errors while registered, once the
//                                 // provider has asked for error reports
//     } | null,
//     provider_wan: { provisioned, vid, proto, omci } | null, // omcid's Internet service
//     netdev:       string | null,   // the router side of the fibre (gpon.sh)
//     modules:      { name: loaded },  // every GPON kernel module, load order
//     fibre_service: bool,           // the g2425g-fibre service is installed
//     service:      { phase, last } | null  // g2425g-fibre: phase is one of
//                   // starting | registering | up | no-signal | no-rxinit |
//                   // rx-only (another optics chip than the UX3320) |
//                   // halted (written by g2425g-fibre.sh), last its message
//   }
// With gpon-onu bound, build is "onu-tx", laser and onu_state come from it
// (O1..O7) and "upstream" is null: upstream bursts are expected there.
//
// Only reads files: the status files of the optics and gpon-rxmon drivers,
// /proc/modules and /sys/kernel/debug/gpio. No register, I2C or GPIO
// access, and no per-unit identity (serial, password, calibration, PON-ID).
// The driver paths, module names, TX_DISABLE GPIO and netdev come from the
// shell include the GPON tools source (files/gpon.sh).
'use strict';

import { readfile, glob, access } from 'fs';
import { log } from 'math';

const GPON_SH = '/lib/g2425g/gpon.sh';
const GPON_RH821GWV_SH = '/lib/g2425g/gpon-rh821gwv.sh';
/* 802.1Q VLAN IDs a provider service can use */
const VID_MIN = 1, VID_MAX = 4094;

function round(x) {
	return x < 0 ? -int(-x + 0.5) : int(x + 0.5);
}

/* optical power in nW -> dBm (10 log10 mW), to 0.01 dB; null for none */
function dbm(nw) {
	return nw > 0 ? round(100 * 10 * log(nw / 1e6) / log(10)) / 100.0 : null;
}

/* the include's NAME=value lines (GPON_*); lists split on spaces */
function facts() {
	const o = {};
	let text = readfile(GPON_SH) ?? '';

	/* the include sources the board's own values the same way */
	if (trim(readfile('/tmp/sysinfo/board_name') ?? '') == 'richerlink,rh821gwv-dg')
		text += '\n' + (readfile(GPON_RH821GWV_SH) ?? '');
	for (let l in split(text, '\n')) {
		const m = match(l, /^(GPON_[A-Z0-9_]+)=(.*)$/);

		if (m)
			o[m[1]] = replace(m[2], /^"(.*)"$/, '$1');
	}

	return o;
}

function words(v) {
	return filter(split(v ?? '', ' '), (w) => w != '');
}

function kv(path_glob) {
	for (let p in glob(path_glob) ?? []) {
		const s = readfile(p);

		if (s == null)
			continue;

		const o = {};

		for (let l in split(s, '\n')) {
			const i = index(l, '=');

			if (i > 0)
				o[substr(l, 0, i)] = substr(l, i + 1);
		}

		return o;
	}

	return null;
}

function num(v) {
	if (v == null || v == '')
		return null;

	const n = +v;

	return (n == n) ? n : null;
}

function bool(v) {
	return v == null ? null : v == '1';
}

/* the ONU driver's downstream error counters; null from a driver without them */
function link_errors(onu) {
	const e = {
		fec_down: bool(onu.fec_ds), fec_up: bool(onu.fec_us),
		fec_codewords: num(onu.fec_codewords), fec_corrected: num(onu.fec_corrected),
		fec_uncorrectable: num(onu.fec_uncorrectable),
		lof: num(onu.ds_lof), bip: num(onu.bip_errors)
	};

	return length(filter(values(e), (v) => v != null)) ? e : null;
}

function loaded(mods, name) {
	return !!match(mods, regexp(`(^|\n)${name} `));
}

/* the TX_DISABLE line (n: its GPIO) as the GPIO debug file shows it */
function txdis(n) {
	const s = readfile('/sys/kernel/debug/gpio');

	if (s == null || !match(n ?? '', /^[0-9]+$/))
		return 'unknown';

	for (let l in split(s, '\n'))
		if (match(l, regexp(`^ *gpio-${n} `)))
			return match(l, / out hi/) ? 'asserted' : 'not-asserted';

	return 'not-asserted';
}

const methods = {
	status: {
		call: function() {
			const g = facts();
			const st = (dir) => dir ? kv(`${dir}/*/status`) : null;
			const mods = readfile('/proc/modules') ?? '';
			const other = st(g.GPON_BOSA_RX);
			const ux = st(g.GPON_UX_RX) ?? other ?? st(g.GPON_UX_ONU);
			const rx = st(g.GPON_RXMON);
			const onu = st(g.GPON_ONU);
			const modules = {};

			for (let m in [ ...words(g.GPON_RX_MODULES), ...words(g.GPON_ONU_MODULES) ])
				modules[replace(m, /-/g, '_')] = loaded(mods, replace(m, /-/g, '_'));

			const out = {
				build: 'rx-only',
				laser: 'off (RX-only build)',
				netdev: g.GPON_NETDEV ?? null,
				modules,
				tx_disable: {
					gpio21: txdis(g.GPON_TXDIS_GPIO),
					optics_pin: ux ? bool(ux.tx_disable_pin) : null,
					optics_soft: ux ? bool(ux.soft_tx_disable) : null,
					optics_tx_enabled: ux ? bool(ux.tx_enabled) : null
				},
				optics: other ? { chip: other.chip, tested: other.tested == '1', level: other.level, id_raw: other.id_raw } : null,
				loaded: {
					i2c: loaded(mods, 'i2c_en7528_sif'),
					optics: loaded(mods, 'ux3320') || loaded(mods, 'bosa_rx') || loaded(mods, replace(g.GPON_ONU_OPTICS ?? 'ux3320_onu', /-/g, '_')),
					phy: loaded(mods, 'phy_airoha_xpon_en7528') || loaded(mods, 'phy_airoha_xpon_en7528_onu'),
					mac: !!(rx && rx.mac_state != 'off')
				},
				drivers: {
					ux3320: ux && match(ux.driver ?? '', /^ux3320 /) ? replace(ux.driver, /^ux3320 /, '') : null,
					'gpon-rxmon': rx ? replace(rx.driver ?? '', /^gpon-rxmon /, '') : null
				},
				rx_power_dbm: null, rx_power_uw: null, tx_power_dbm: null,
				temperature_c: null, voltage_v: null,
				ddm_calibrated: false,
				los: ux ? bool(ux.rx_los) : null,
				phy: null,
				sync: 'not-running', sync_seconds: 0,
				onu_state: null, mac_state: null,
				upstream_overhead_seen: false,
				ds_frames: null, ds_superframe_delta: null,
				ploam: null, upstream: null,
				halted: false, halt_reason: null
			};

			if (ux) {
				const nw = num(ux.rx_power_nw), mc = num(ux.temperature_mc), uv = num(ux.voltage_uv);

				if (nw != null) {
					out.rx_power_uw = nw / 1000;	/* whole microwatts (g2425g.cwmp) */
					out.rx_power_dbm = dbm(nw);
				}
				out.temperature_c = mc != null ? mc / 1000 : null;
				out.voltage_v = uv != null ? uv / 1e6 : null;
				out.ddm_calibrated = (ux.calibration_loaded ?? ux.calibration) == '1';
			}

			if (rx) {
				out.phy = { powered: bool(rx.phy_powered), ready: bool(rx.phy_ready), los: bool(rx.phy_los) };
				out.sync = rx.phy_powered != '1' ? 'not-running' :
					rx.sync == '1' ? 'locked' : rx.phy_los == '1' ? 'no-signal' : 'searching';
				out.sync_seconds = num(rx.sync_seconds) ?? 0;
				out.onu_state = rx.onu_state;
				out.mac_state = rx.mac_state;
				out.upstream_overhead_seen = rx.upstream_overhead_seen == '1';
				out.ds_frames = num(rx.ds_frames);
				out.ds_superframe_delta = num(rx.ds_superframe_delta);
				out.halted = rx.halted == '1';
				out.halt_reason = out.halted ? rx.halt_reason : null;
				out.upstream = {
					mac_bursts: num(rx.us_mac_bursts), mac_gem: num(rx.us_mac_gem),
					phy_frames: num(rx.us_phy_frames), phy_bursts: num(rx.us_phy_bursts)
				};

				const types = {};

				for (let k, v in rx)
					if (match(k, /^ploam_/) && !(k in [ 'ploam_total', 'ploam_broadcast', 'ploam_other_onu' ]))
						types[substr(k, 6)] = num(v);

				out.ploam = { total: num(rx.ploam_total), broadcast: num(rx.ploam_broadcast), types };
			}

			// g2425g-fibre service (fibre at boot): phase and its last message
			const ph = trim(readfile('/var/run/g2425g-fibre/phase') ?? '');
			// the fibre service is installed: the link starts once a WAN is on pon0
			out.fibre_service = access('/etc/init.d/g2425g-fibre') == true;
			out.service = ph != '' ? { phase: ph, last: trim(readfile('/var/run/g2425g-fibre/last') ?? '') || null } : null;

			out.onu = null;
			if (onu) {
				const os = onu.state;

				out.build = 'onu-tx';
				out.laser = onu.laser == 'on' ? 'on' : 'off';
				out.loaded.mac = true;
				out.drivers['gpon-onu'] = replace(onu.driver ?? '', /^gpon-onu /, '');
				out.onu_state = os;
				out.mac_state = os;
				out.sync = onu.synced == '1' ? 'locked' : 'searching';
				out.upstream = null;
				out.halted = onu.halted == '1';
				out.halt_reason = out.halted ? onu.halt_reason : null;
				out.onu = {
					state: os, onu_id: os == 'O5' || os == 'O4' ? num(onu.onu_id) : null,
					armed: onu.armed == '1', laser: onu.laser == 'on',
					tx_power_uw: ux ? num(ux.tx_power_uw ?? onu.tx_power_uw) : null, bias_ua: ux ? num(ux.bias_ua) : null,
					omci: { rx: num(onu.dp_rx_omci), tx: num(onu.dp_tx) },
					data: { rx: num(onu.dp_rx_data), tx: num(onu.dp_tx_data), tx_drop: num(onu.dp_tx_drop) },
					alloc_ids: num(onu.alloc_ids),
					laser_on_total_ms: num(onu.laser_on_total_ms),
					tx_window_remaining_s: num(onu.tx_window_remaining_s),
					deactivations: num(onu.deactivations),
					errors: link_errors(onu),
					// ri, uci (the owner's override), mixed or none
					identity_source: onu.identity_source ?? null
				};
				out.tx_power_dbm = out.onu.tx_power_uw != null ? dbm(out.onu.tx_power_uw * 1000) : null;
			}

			// the Internet service the provider set up over OMCI (omcid's
			// datapath.json): VLAN and connection type, for the setup wizard
			out.provider_wan = null;
			const dp = json(readfile('/var/run/g2425g-omci/datapath.json') ?? 'null');
			const w = type(dp?.wan) == 'array' ? dp.wan[0] : null;
			// no rule names the VLAN: the one the OLT filters for
			const vid = w?.vid ?? w?.filter_vid;

			if (w)
				out.provider_wan = {
					provisioned: dp.provisioned === true,
					vid: type(vid) == 'int' && vid >= VID_MIN && vid <= VID_MAX ? vid : null,
					proto: w.proto in [ 'pppoe', 'dhcp', 'static' ] ? w.proto : null,
					omci: w.omci === true
				};

			return out;
		}
	}
};

// nothing here has to outlive a call: rpcd may free this plugin while idle
global.rpcd_idle_unload = true;

return { 'cortex.gpon': methods };
