#!/bin/sh
# Host test of openwrt-patches/0102: when "Auto" may pick a WiFi channel with
# radar detection. The function is taken out of the patch and run.
#   tools/test/acs-radar/test.sh
. "$(dirname "$0")/../apart.sh"
set -u
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
UCODE=${UCODE:-${UCODE_HOST:-$TOP/openwrt/staging_dir/hostpkg}/bin/ucode}
[ -x "$UCODE" ] || { echo "no host ucode: set UCODE_HOST" >&2; exit 1; }
LD_LIBRARY_PATH=${UCODE%/bin/ucode}/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}; export LD_LIBRARY_PATH
T=$(mktemp -d "${TMPDIR:-/tmp}/acs-radar.XXXXXX"); trap 'rm -rf "$T"' EXIT
{
	echo 'function set_default(d, k, v) { if (d[k] == null) d[k] = v; }'
	sed -n '/^+function device_acs_dfs(/,/^+}$/s/^+//p' "$TOP"/openwrt-patches/0102-*.patch
	cat <<'U'
let bad = 0;
/* band, htmode, radar detection, what /etc/config/wireless says -> left out? */
for (let t in [
	[ '5g', 'VHT80', false, null, false, 'no radar detection (MT7663): as before' ],
	[ '5g', 'VHT160', false, null, false, 'the same, whatever the width' ],
	[ '5g', 'HE80', true, null, true, 'radar detection, 80 MHz: no radar channel' ],
	[ '5g', 'HE40', true, null, true, '40 MHz' ],
	[ '5g', null, true, null, true, 'no width set' ],
	[ '5g', 'HE160', true, null, false, '160 MHz was chosen: its blocks need them' ],
	[ '5g', 'EHT160', true, null, false, 'also as WiFi 7' ],
	[ '5g', 'HE80', true, false, false, 'somebody allowed them' ],
	[ '5g', 'HE160', true, true, true, 'somebody left them out' ],
	[ '2g', 'HE40', true, null, false, '2.4 GHz has none: as before' ]
]) {
	const c = { band: t[0], htmode: t[1], acs_exclude_dfs: t[3] };
	device_acs_dfs(c, t[2]);
	const ok = c.acs_exclude_dfs === t[4];
	if (!ok) bad++;
	print(`${ok ? 'PASS' : 'FAIL'} ${t[5]}\n`);
}
exit(bad ? 1 : 0);
U
} > "$T/t.uc"
"$UCODE" "$T/t.uc"
