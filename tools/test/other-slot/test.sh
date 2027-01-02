#!/bin/sh
# Host test of updates into the slot that does not run (/usr/sbin/g2425g-slots,
# openwrt-patches/0007 and 0090 platform.sh, g2425g-bootcount, bootflag,
# kernelwrite): the life of a router in files, all refusals, and a power cut at
# every step in both directions. See router.py for what is real.
#
#   tools/test/other-slot/test.sh [case...]
#
# base-nand.sh is OpenWrt's package/base-files/files/lib/upgrade/nand.sh
# (GPL-2.0-only), base-platform.sh of ../upgrade-on-trial its platform.sh.
# BUSYBOX=/path/to/busybox runs the scripts with the router's kind of shell and
# tools, else bash. About a minute on 8 cores; the cases run side by side.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
FILE=target/linux/econet/base-files/lib/upgrade/platform.sh
export ASAN_OPTIONS=detect_leaks=0

make -C "$TOP/tools/flash" host >/dev/null || { echo "build failed"; exit 1; }
# the tools sync after every block: in memory where possible
T=
[ ! -w /dev/shm ] || T=$(mktemp -d /dev/shm/g2425g-otherslot.XXXXXX)
[ -n "$T" ] || T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-otherslot.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/pack/busybox" "$T/tree/${FILE%/*}"
git init -q "$T/tree"
cp "$HERE/../upgrade-on-trial/base-platform.sh" "$T/tree/$FILE"
for p in $(grep -l "^+++ b/$FILE\$" "$TOP"/openwrt-patches/*.patch); do
	git -C "$T/tree" apply --include="$FILE" "$p" || { echo "$p does not apply"; exit 1; }
done
cp "$T/tree/$FILE" "$T/pack/platform.sh"
BUSYBOX=${BUSYBOX:-$(command -v busybox || true)}; export BUSYBOX
# Ubuntu's runs its own mount and umount, whatever PATH says: no stand-ins then.
# The router's does not
if [ -n "$BUSYBOX" ]; then
	mkdir "$T/probe"; printf '#!/bin/sh\necho stand-in\n' > "$T/probe/mount"; chmod +x "$T/probe/mount"
	[ "$(PATH="$T/probe:$PATH" "$BUSYBOX" sh -c mount)" = stand-in ] || { echo "note: $BUSYBOX prefers its own commands"; BUSYBOX=; }
fi
if [ -n "$BUSYBOX" ]; then
	# the router's has no --list
	for a in sh ash sed head tail tar gzip tr awk cut sha256sum cat grep wc find sort basename cp mv rm rmdir mkdir touch dd hexdump ls cmp sleep; do
		"$BUSYBOX" $a --help </dev/null 2>&1 | grep -q 'applet not found' || ln -s "$BUSYBOX" "$T/pack/busybox/$a"
	done
	[ -e "$T/pack/busybox/sh" ] || { echo "$BUSYBOX has no shell"; exit 1; }
else
	echo "note: no busybox, using bash"
fi
python3 -I "$HERE/router.py" pack "$T/pack" || { echo "fixture failed"; exit 1; }

[ $# -gt 0 ] || set -- lifecycle choice switch big rec24 in_place count refused failed store "cut:into A" "cut:into B" "cut:into A again" "cut:previous"
n=0
for c; do
	n=$((n + 1))
	{ python3 -I "$HERE/router.py" run "$T/w$n" "$T/pack" "$c" > "$T/$n.log" 2>&1 || echo "FAIL case $c (see above)" >> "$T/$n.log"; rm -rf "$T/w$n"; } &
done
wait
cat "$T"/[0-9]*.log
p=$(cat "$T"/[0-9]*.log | grep -c '^PASS'); f=$(cat "$T"/[0-9]*.log | grep -c '^FAIL')
echo "other-slot: $p passed, $f failed"
[ "$f" = 0 ]
