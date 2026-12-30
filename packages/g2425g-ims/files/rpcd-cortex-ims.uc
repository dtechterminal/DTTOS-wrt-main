// SPDX-License-Identifier: GPL-2.0-only
//
// rpcd ucode plugin: object "cortex.ims" (read-only status for the UI).
//
//   status -> { mode, profile, is_jio, detection, asn_masked, isp,
//               identity: { serial_masked, token_present, acs_password,
//                           ri_readable, source },
//               provisioning: idle|waiting|failed|stale|staged|ok,
//               registration: registered|unregistered|unknown,
//               codec, blocked, note }
//
// provisioning (ims.provisioning_state): 'ok' only when sip.env is newer than
// the last failure, younger than 2x the re-provision interval AND the voice
// generator has rendered the IMS account (ims.IMS_ID) from it; fresh
// credentials that no voice account consumes yet are 'staged'.
// registration: the IMS account's registration only (the one ims.uc emits),
// never "some SIP account is registered".
// isp and codec: g2425g-voice's provider name and Jio codec offer.
//
// Everything is MASKED: never the serial, token, ACS/SIP password or MSISDN.
// Read-only; it shells to the detect/identity helpers and reads state markers.
'use strict';

import { popen, readfile, stat } from 'fs';
import { cursor } from 'uci';
import * as ims from 'cortex.ims';
// g2425g-voice's g2425g.voice module (a package dependency): the running
// Asterisk's registrations (registrations(): null when it is not running
// or cannot be asked => 'unknown') and the provider names. cortex.ims
// above imports named exports of g2425g.voice, so this plugin needs the
// g2425g-voice of the same firmware release: an older one makes the
// cortex.ims import fail. Upgrade the two packages together; the checks
// below only cover a missing value, not an older module.
import * as voice from 'g2425g.voice';

function sh_json(cmd) {
	let p = popen(cmd); let out = p ? p.read('all') : ''; p?.close();
	try { return json(out); } catch (e) { return {}; }
}

function mtime(path) {
	return stat(path)?.mtime;
}

function registrations() {
	return type(voice.registrations) == 'function' ? voice.registrations() : null;
}

const methods = {
	status: {
		call: function() {
			let s = ims.settings(cursor().get_all('g2425g-ims', 'main'));
			let mode = s.mode;
			let det = sh_json('/usr/libexec/g2425g-ims/detect 2>/dev/null');
			let id = sh_json('/usr/libexec/g2425g-ims/identity 2>/dev/null');
			let prof = det.profile ?? ims.DEFAULT_PROFILE;
			let is_jio = prof == ims.JIO_PROFILE;
			// did the voice generator render the IMS account from sip.env?
			let ims_on = ims.renders_account(readfile(ims.VOICE_PJSIP), ims.IMS_ID);
			return {
				mode,
				profile: prof,
				is_jio,
				detection: det.detection ?? 'manual',
				asn_masked: det.asn_masked ?? '(n/a)',
				isp: (is_jio ? voice.PROVIDERS?.[prof]?.label : null) ?? 'standard/other',
				identity: id,
				provisioning: ims.provisioning_state({
					mode, now: time(), interval: s.interval, consumed: ims_on,
					env: mtime(ims.RUN.env), ok: mtime(ims.RUN.ok),
					err: mtime(ims.RUN.error),
				}),
				registration: mode == ims.MODE_OFF ? 'unregistered' : ims.registration_state(registrations(), ims.IMS_ID),
				codec: ims.codec_summary(prof),
				blocked: 'GPON dark (no WAN): live IMS registration not yet possible',
				note: ims_on ? null : 'provisioning only, no registration: g2425g-voice does not render the IMS account yet',
			};
		}
	}
};

// nothing here has to outlive a call: rpcd may free this plugin while idle
global.rpcd_idle_unload = true;

return { 'cortex.ims': methods };
