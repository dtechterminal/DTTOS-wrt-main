#!/bin/sh
# Host test for configs/files/etc/uci-defaults/93-g2425g-apk-feeds: the
# target feed line of the image's apk feed list is commented out, the
# package feeds stay, and a second run changes nothing. The script runs
# against a scratch root (IPKG_INSTROOT), never a router.
#   tools/test/apk-feeds/test.sh
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
S=$TOP/configs/files/etc/uci-defaults/93-g2425g-apk-feeds
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-apkfeeds.XXXXXX")
trap 'rm -rf "$T"' EXIT
L=$T/etc/apk/repositories.d/distfeeds.list
U=https://downloads.example.net/snapshots

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
run() { IPKG_INSTROOT=$T sh "$S"; }

# the list as base-files writes it (include/feeds.mk FeedSourcesAppendAPK)
mkdir -p "$T/etc/apk/repositories.d"
{
	echo '# This file is auto-generated and build-specific, any changes will be intentionally lost in sysupgrade.'
	echo '# Add your custom feeds to /etc/apk/repositories.d/customfeeds.list'
	echo "$U/targets/econet/en7528/packages/packages.adb"
	for f in base luci packages routing telephony video; do
		echo "$U/packages/mipsel_24kc/$f/packages.adb"
	done
} >"$L"
want=$(sed "s|^$U/targets/|# $U/targets/|" "$L")

if run; then ok "exits 0"; else bad "exit status $?"; fi
[ "$(cat "$L")" = "$want" ] && ok "target feed commented out, the rest unchanged" ||
	{ bad "list after one run"; diff "$L" - <<W
$want
W
}
grep -c "^$U/packages/mipsel_24kc/[a-z]*/packages.adb\$" "$L" | grep -qx 6 &&
	ok "the six package feeds stay" || bad "package feeds"

run; [ "$(cat "$L")" = "$want" ] && ok "a second run changes nothing" || bad "second run"

rm -f "$L"
if run && [ ! -e "$L" ]; then ok "no list: exits 0, creates nothing"; else bad "no list"; fi

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
