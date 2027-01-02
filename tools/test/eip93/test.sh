#!/bin/sh
# Host test of the driver of the EIP-93 crypto engine, with all our patches,
# against a made-up engine (pc/): right results, and the engine touches only
# memory the driver gave it. That was not so until 2027-01: the results of
# hash requests went to address 0 (openwrt-patches/0091).
# The driver is the one the firmware gets: Linux at the version of the
# OpenWrt base, OpenWrt's patches, ours. They come from the network; with
#   EIP93_SRC=<linux>/drivers/crypto/inside-secure/eip93   (patched already)
# the test takes those files. The tests on a router are build.sh and box/.
. "$(dirname "$0")/../apart.sh"
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
D=drivers/crypto/inside-secure/eip93

if [ -n "${EIP93_SRC:-}" ]; then
	mkdir -p "$W/linux/$D"
	cp "$EIP93_SRC"/*.[ch] "$W/linux/$D/"
else
	base=$(RELEASE=test "$TOP/ci/build.sh" base)
	# only the folders with kernel patches, of this one commit
	git init -q "$W/openwrt"
	cd "$W/openwrt"
	git remote add origin https://github.com/openwrt/openwrt.git
	git config remote.origin.promisor true
	git config remote.origin.partialclonefilter blob:none
	git sparse-checkout set --no-cone '/target/linux/generic/*-6.18' '/target/linux/econet/patches-6.18'
	git fetch -q --depth 1 --filter=blob:none origin "$base"
	git checkout -q FETCH_HEAD
	for p in "$TOP"/openwrt-patches/*.patch; do
		grep -q '^diff --git a/target/linux/econet/patches-6.18/.*eip93' "$p" || continue
		git apply --whitespace=nowarn --include='target/linux/econet/patches-6.18/*eip93*' "$p"
	done
	v=6.18$(sed -n 's/^LINUX_VERSION-6.18 *= *//p' target/linux/generic/kernel-6.18)

	mkdir -p "$W/linux/$D"
	cd "$W/linux"
	raw=https://raw.githubusercontent.com/gregkh/linux/v$v/$D
	get() { [ -s "$D/$1" ] || curl -fsSL --retry 3 -o "$D/$1" "$raw/$1"; }
	get Makefile; get Kconfig
	for c in $(grep -o 'eip93-[a-z]*\.o' "$D/Makefile" | sed 's/o$/c/'); do get "$c"; done
	for h in $(sed -n 's/^#include "\(.*\)"/\1/p' "$D"/*.c | sort -u); do get "$h"; done
	n=0
	# in the order of OpenWrt's build: backport, pending, hack, then the target
	for d in generic/backport generic/pending generic/hack econet/patches; do
		for p in "$W/openwrt/target/linux/$d-6.18"/*.patch; do
			grep -q "^+++ b/$D/" "$p" || continue
			git apply --whitespace=nowarn --include="$D/*" "$p" || { echo "FAIL $p does not apply"; exit 1; }
			n=$((n + 1))
		done
	done
	echo "     Linux $v with $n patches for the driver"
fi

# <linux/...> and <crypto/...> are empty files: everything is in pc/kernel.h
sed -n 's/^#include <\(.*\)>.*/\1/p' "$W/linux/$D"/*.[ch] | sort -u | while read -r h; do
	mkdir -p "$W/inc/$(dirname "$h")"; : > "$W/inc/$h"
done
"${CC:-cc}" -g -O1 -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3 -fstack-protector-strong -Wall -Werror -Wno-unused -Wno-address-of-packed-member \
	-I"$W/linux/$D" -I"$W/inc" -include "$HERE/pc/kernel.h" \
	-o "$W/pc" "$HERE/pc/pc.c" "$W/linux/$D"/eip93-*.c -lcrypto
"$W/pc"
echo "eip93: all passed"
