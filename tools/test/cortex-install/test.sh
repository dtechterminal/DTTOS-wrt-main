#!/bin/sh
# Cortex updates (web UI and services without a restart) with the real apk on a
# router's root file system, on this PC: update, failing updates and the way
# back, a power cut at every step, no space, wrong keys, old firmware,
# downgrade, later firmware. Linux namespaces, no root and no router needed.
#
# Skipped unless these are set (CI has no image to test on):
#   ROOTFS       an unpacked root file system of a mipsel_24kc router
#   CORTEX_FEED  luci-cortex
#   APK_A        cortex-update as the image has it (an apk)
#   BUNDLE       cortex-mipsel_24kc.tar (ci/cortex.sh bundle): every package
#                with a higher number than in ROOTFS, and the program of some
#                services changed, not of all
#   APK, BUSYBOX, UCODE_HOST  the PC's own: OpenWrt's staging_dir/host/bin/apk,
#                busybox with the router's config, staging_dir/hostpkg
#   WORK         a folder for the prepared image, kept between runs
#   CUTS=60      how many power cuts; CASES="update ..." only these
. "$(dirname "$0")/../apart.sh"
set -eu
here=$(cd "$(dirname "$0")" && pwd)
for v in ROOTFS CORTEX_FEED APK_A BUNDLE APK BUSYBOX UCODE_HOST; do
	eval "[ -n \"\${$v:-}\" ]" || { echo "skip cortex-install: no $v (see $0)"; exit 0; }
done
W=${WORK:-$(mktemp -d)}; T=$(mktemp -d)
trap 'rm -rf "$T"; [ -n "${WORK:-}" ] || rm -rf "$W"' EXIT
[ -e "$W/done" ] || sh "$here/prep.sh" "$W"
python3 "$here/sign.py" "$W"
all=$(python3 -c 'import re,sys; s=open(sys.argv[1]).read(); print(*[n.replace("_","-") for n in re.findall(r"^@case\ndef (\w+)", s, re.M)], *[f"power-cut-{i+1}" for i in range(8)])' "$here/cases.py")
for c in ${CASES:-$all}; do
	mkdir "$T/$c"
	CASE_DIR=$T/$c unshare -Urm python3 "$here/run.py" "$W" "$c" > "$T/$c.log" 2>&1 &
done
wait
cat "$T"/*.log
! grep -q '^FAIL\|Traceback' "$T"/*.log && [ "$(cat "$T"/*.log | grep -c '^ok')" = "$(echo ${CASES:-$all} | wc -w)" ]
