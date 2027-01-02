#!/bin/sh
# Host test of shared_kernel and check_shared_kernel in ci/build.sh: routers with
# one chip get one kernel configuration, and the modules that only another router
# needs are built and not put into the image. Uses the real functions; OpenWrt's
# defconfig and its kernel options are small stand-ins. No build, no network.
. "$(dirname "$0")/../apart.sh"
set -eu
export LC_ALL=C
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fails=0
is() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: '$2', want '$3'"; fails=$((fails + 1)); fi; }

for f in seed_config kernel_options shared_kernel check_shared_kernel; do sed -n "/^$f() {\$/,/^}\$/p" "$TOP/ci/build.sh"; done > "$W/fn.sh"
sed -n '/^NOKIA=/,/^KERNEL_LIST=/p' "$TOP/ci/build.sh" > "$W/facts.sh"
is "the functions are found" "$(grep -c '^[a-z_]*() {' "$W/fn.sh")" 4

o=$W/o; K=$o/build_dir/target-x/linux-econet_en7528/linux-6
mkdir -p "$W/p/configs/kernel" "$W/board" "$o/scripts" "$o/target/linux/econet" "$K"
git init -q "$o"; git -C "$o" -c user.name=t -c user.email=t@example.net -c commit.gpgsign=false commit -q --allow-empty -m x
echo 'KERNEL_PATCHVER:=6.18' > "$o/target/linux/econet/Makefile"
# the kernel options of the packages in a .config: one each, =m and =y alike
printf '#!/bin/sh\n[ "$4" = 6.18 ] || exit 1\nsed -n "s/^CONFIG_PACKAGE_kmod-\\([^=]*\\)=[ym]$/CONFIG_M_\\1=m/p" "$3" | sort\n' > "$o/scripts/package-metadata.pl"
chmod +x "$o/scripts/package-metadata.pl"
# defconfig: forgets a package it does not know, and a board brings its own
cat > "$o/defconfig" <<'E2'
if grep -q DEVICE_nokia .config; then echo CONFIG_PACKAGE_kmod-ramoops=y; fi >> .config
if grep -q DEVICE_some_board=y .config; then echo CONFIG_PACKAGE_kmod-usb2=y; fi >> .config
grep -v kmod-unknown .config | sort -u > .new
awk 'NR == FNR { if (sub(/=y$/, "")) y[$0]; next } { n = $0 } sub(/=m$/, "", n) && n in y { next } { print }' .new .new > .config
E2
printf 'defconfig:\n\t@sh ./defconfig\n.PHONY: defconfig\n' > "$o/Makefile"
cat > "$W/p/configs/g2425g-test.diffconfig" <<'E2'
CONFIG_TARGET_econet_en7528_DEVICE_nokia_g-2425g=y
CONFIG_KERNEL_DEVMEM=y
CONFIG_PACKAGE_a=y
CONFIG_PACKAGE_kmod-tun=y
CONFIG_PACKAGE_kmod-laser=y
CONFIG_PACKAGE_kmod-only-to-test=m
E2
printf '# a list\n\nkmod-usb2\nkmod-other-laser\n' > "$W/p/configs/kernel/econet-en7528.packages"
echo 'DEVICE=some_board DROP_PACKAGES=kmod-laser' > "$W/board/device.sh"
echo 'CONFIG_TARGET_econet_en7528_DEVICE_some_board=y' > "$W/board/diffconfig"

run() {	# DEVICE_DIR COMMAND
	TOP=$W/p DEVICE_DIR=$1 OPENWRT_DIR=$o FLAVOUR=release bash -c 'set -euo pipefail; log() { :; }; die() { echo "refused: $*"; exit 1; }
		owmake() { make -s -C "$OPENWRT_DIR" "$@"; }
		. "$1"; . "$2"; eval "$3"' - "$W/facts.sh" "$W/fn.sh" "$2" 2>&1
}
# the .config of a router as prepare_config leaves it: no modules (=m)
config() { run "$1" 'seed_config | grep -v "=m$" > "$OPENWRT_DIR/.config"; owmake defconfig; shared_kernel'; }
sets() { sed -n "s/^CONFIG_PACKAGE_\\(.*\\)=$1\$/\\1/p" "$o/.config" | sort | tr '\n' ' '; }

is "the Nokia" "$(config '')" ""
is "the Nokia: in the image" "$(sets y)" "a kmod-laser kmod-ramoops kmod-tun "
is "the Nokia: only built" "$(sets m)" "kmod-other-laser kmod-usb2 "
run '' 'kernel_options "$OPENWRT_DIR/.config"' > "$W/k1"
is "another board" "$(config "$W/board")" ""
is "another board: in the image" "$(sets y)" "a kmod-tun kmod-usb2 "
is "another board: only built, with the laser it must not have" "$(sets m)" "kmod-laser kmod-other-laser kmod-ramoops "
run "$W/board" 'kernel_options "$OPENWRT_DIR/.config"' > "$W/k2"
is "both have one kernel" "$(cmp "$W/k1" "$W/k2" && wc -l < "$W/k1" | tr -d ' ')" 6

echo 'CONFIG_PACKAGE_kmod-new=y' >> "$W/board/diffconfig"
is "a module that is in no list" "$(config "$W/board" | grep -o 'refused: some_board would get a kernel of its own\|^> .*\|configs/kernel/.*packages' | tr '\n' ' ')" \
	"refused: some_board would get a kernel of its own > CONFIG_M_new=m configs/kernel/econet-en7528.packages "
sed -i '$d' "$W/board/diffconfig"; echo '# CONFIG_KERNEL_DEVMEM is not set' >> "$W/board/diffconfig"
is "a kernel option of its own" "$(config "$W/board" | grep '^[<>]' | tr '\n' ' ')" "< CONFIG_KERNEL_DEVMEM=y > # CONFIG_KERNEL_DEVMEM is not set "
sed -i '$d' "$W/board/diffconfig"
echo kmod-unknown >> "$W/p/configs/kernel/econet-en7528.packages"
is "a module OpenWrt does not know" "$(config "$W/board" | grep -c 'does not know kmod-unknown')" 1
sed -i '$d' "$W/p/configs/kernel/econet-en7528.packages"

# what was built
built() { run "$1" check_shared_kernel; }
config '' ; rm -f "$K/vmlinux"
is "no kernel" "$(built '')" "refused: no kernel in build_dir"
echo kernel > "$K/vmlinux"; echo options > "$K/.config"
is "the first image" "$(built '')" ""
config "$W/board"
is "the next router, the same kernel" "$(built "$W/board")" ""
echo other > "$K/vmlinux"
is "the next router, another kernel" "$(built "$W/board")" "refused: the kernel of some_board is not the one of the image before it from the same sources"
echo kernel > "$K/vmlinux"; echo more >> "$K/.config"
is "the next router, other options" "$(built "$W/board" | grep -c refused)" 1
echo CONFIG_KERNEL_NEW=y >> "$o/.config"
is "new sources or options: a new kernel is fine" "$(built "$W/board")" ""

# a chip without a list keeps its own ways
rm "$W/p/configs/kernel/econet-en7528.packages"
run "$W/board" 'seed_config > "$OPENWRT_DIR/.config"'; cp "$o/.config" "$W/before"
is "no list: nothing happens" "$(run "$W/board" 'shared_kernel; check_shared_kernel'; cmp "$o/.config" "$W/before" && echo same)" same
[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "shared-kernel: all passed"
