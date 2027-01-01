#!/bin/sh
# Host test of ci/build.sh for a router with another chip: its device.sh names
# the OpenWrt target, the image files and its own image check, and its
# diffconfig wins over the shared one. The other routers get what they always
# got. Uses the real functions on made-up files; no build, no network.
. "$(dirname "$0")/../apart.sh"
set -eu
export LC_ALL=C
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fails=0
is() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: '$2', want '$3'"; fails=$((fails + 1)); fi; }

sed -n '/^seed_config() {$/,/^}$/p; /^stage_bundle_device() {$/,/^}$/p' "$TOP/ci/build.sh" > "$W/fn.sh"
# the lines that take device.sh in, up to the last default
sed -n '/^NOKIA=/,/^IMAGES=/p' "$TOP/ci/build.sh" > "$W/facts.sh"
is "both functions are found" "$(grep -c '^[a-z_]*() {' "$W/fn.sh")" 2

mkdir -p "$W/p/configs" "$W/arm/files" "$W/mips/files"
cat > "$W/p/configs/g2425g-test.diffconfig" <<'E'
CONFIG_TARGET_econet=y
CONFIG_TARGET_econet_en7528=y
CONFIG_TARGET_econet_en7528_DEVICE_nokia_g-2425g=y
CONFIG_TARGET_PREINIT_IP="192.0.2.1"
CONFIG_KERNEL_DEVMEM=y
CONFIG_KERNEL_DEVMEM_X=y
# CONFIG_PACKAGE_c is not set
CONFIG_PACKAGE_a=y
CONFIG_PACKAGE_b=y
CONFIG_PACKAGE_laser=y
E
cat > "$W/arm/device.sh" <<'E'
DEVICE=some_arm
TARGET=airoha/en7523
PROFILES="some_arm"
IMAGES="boot.itb sysupgrade.bin"
DROP_PACKAGES='laser'
device_check_images() { echo "checked $2" >> "$CHECKED"; [ "$(cat "$1-boot.itb")" = good ]; }
E
cat > "$W/arm/diffconfig" <<'E'
CONFIG_TARGET_airoha_en7523_DEVICE_some_arm=y
CONFIG_TARGET_PREINIT_IP="192.0.2.2"
# CONFIG_KERNEL_DEVMEM is not set
# CONFIG_PACKAGE_b is not set
CONFIG_PACKAGE_c=y
E
cat > "$W/mips/device.sh" <<'E'
DEVICE=some_mips
DROP_PACKAGES='laser'
TRX_UBI_AT=1
TRX_MAX=2
E
echo 'CONFIG_TARGET_econet_en7528_DEVICE_some_mips=y' > "$W/mips/diffconfig"

# run DEVICE_DIR COMMAND: with the facts of that device
run() {
	TOP=$W/p DEVICE_DIR=$1 CHECKED=$W/checked OPENWRT_DIR=$W/owrt DIST=$W/dist RELEASE=t SUMS_ASSET=SUMS \
		bash -c 'set -euo pipefail; log() { :; }; die() { echo "refused: $*"; exit 1; }
			. "$1"; . "$2"
			check_trx() { echo "trx $3" >> "$CHECKED"; }; check_rootfs() { :; }; check_openssl_pq() { :; }
			name_release() { echo installer; }
			eval "$3"' - "$W/facts.sh" "$W/fn.sh" "$2" 2>&1
}
seed() { run "$1" seed_config; }
seed "$W/arm" > "$W/seed"
is "arm: its target" "$(grep -c '^CONFIG_TARGET_airoha\(_en7523\)\{0,1\}=y$' "$W/seed")" 2
is "arm: no line of the shared target" "$(grep -c econet "$W/seed" || :)" 0
is "arm: its own address only" "$(grep PREINIT_IP "$W/seed")" 'CONFIG_TARGET_PREINIT_IP="192.0.2.2"'
is "arm: what it switches off is off" "$(grep 'DEVMEM\|_b' "$W/seed" | tr '\n' ' ')" \
	"CONFIG_KERNEL_DEVMEM_X=y # CONFIG_KERNEL_DEVMEM is not set # CONFIG_PACKAGE_b is not set "
is "arm: what it switches on is on" "$(grep '_c\b' "$W/seed")" CONFIG_PACKAGE_c=y
is "arm: dropped and kept packages" "$(grep 'PACKAGE_\(a\|laser\)' "$W/seed")" CONFIG_PACKAGE_a=y
seed "$W/mips" > "$W/seed"
is "mips: the target is the shared one" "$(grep TARGET_econet "$W/seed" | sort | tr '\n' ' ')" \
	"CONFIG_TARGET_econet=y CONFIG_TARGET_econet_en7528=y CONFIG_TARGET_econet_en7528_DEVICE_some_mips=y "
is "mips: everything else stays" "$(grep -c 'DEVMEM\|PACKAGE_[abc]' "$W/seed")" 5
seed '' > "$W/seed"
grep -v '_DEVICE_' "$W/p/configs/g2425g-test.diffconfig" > "$W/rest"
is "no device: both of the G-2425G's images, one root filesystem" "$(grep -E '_DEVICE_|MULTI|PER_DEVICE' "$W/seed" | tr '\n' ' ')" \
	"CONFIG_TARGET_MULTI_PROFILE=y # CONFIG_TARGET_PER_DEVICE_ROOTFS is not set CONFIG_TARGET_DEVICE_econet_en7528_DEVICE_nokia_g-2425g=y CONFIG_TARGET_DEVICE_econet_en7528_DEVICE_nokia_g-2425g-415m=y "
is "no device: the rest of the shared config as it is" "$(grep -vE '_DEVICE_|MULTI|PER_DEVICE' "$W/seed" | cmp - "$W/rest" && echo same)" same

# images TARGET PROFILE FILE...: what a build leaves behind
images() {
	rm -rf "$W/owrt" "$W/dist" "$W/checked"; mkdir -p "$W/owrt/bin/targets/$1" "$W/owrt/staging_dir/host/bin"
	printf '#!/bin/sh\ncat "$4"\n' > "$W/owrt/staging_dir/host/bin/fwtool"; chmod +x "$W/owrt/staging_dir/host/bin/fwtool"
	b=$W/owrt/bin/targets/$1/openwrt-$(echo "$1" | tr / -)-$2-squashfs; shift 2
	for f; do echo good > "$b-$f"; done
	echo "\"$(echo "$board" | tr _ ,)\"" > "$b-sysupgrade.bin"
}
bundle() { run "$1" stage_bundle_device | grep -o 'refused: .*' || (cd "$W/dist" && echo $(ls)); }
# the files the sums name, when each is right
sums() { (cd "$W/dist" && sha256sum --quiet -c SUMS && echo $(cut -d' ' -f3 SUMS)); }
board=some_arm
images airoha/en7523 some_arm boot.itb rootfs.squashfs
is "arm: the bundle has its images" "$(bundle "$W/arm")" \
	"SUMS install.sh openwrt-airoha-en7523-some_arm-squashfs-boot.itb openwrt-airoha-en7523-some_arm-squashfs-sysupgrade.bin release-notes.md"
is "arm: its own check ran, not the .trx one" "$(cat "$W/checked")" "checked some_arm"
is "arm: the sums are of the images and install.sh" "$(sums)" \
	"install.sh openwrt-airoha-en7523-some_arm-squashfs-boot.itb openwrt-airoha-en7523-some_arm-squashfs-sysupgrade.bin"
# a router that adds files to its release
mkdir "$W/more"; cp "$W/arm/device.sh" "$W/arm/diffconfig" "$W/more/"
echo 'device_bundle() { [ -f "$1/install.sh" ] && echo GPL > "$1/LICENSE.x" && echo CONFIG_X=y > "$1/kernel.config"; }' >> "$W/more/device.sh"
is "more: its files are in the bundle" "$(bundle "$W/more")" \
	"LICENSE.x SUMS install.sh kernel.config openwrt-airoha-en7523-some_arm-squashfs-boot.itb openwrt-airoha-en7523-some_arm-squashfs-sysupgrade.bin release-notes.md"
is "more: and in the sums" "$(sums)" \
	"LICENSE.x install.sh kernel.config openwrt-airoha-en7523-some_arm-squashfs-boot.itb openwrt-airoha-en7523-some_arm-squashfs-sysupgrade.bin"
echo 'device_bundle() { mkdir "$1/x"; }' >> "$W/more/device.sh"
is "more: a folder is refused" "$(bundle "$W/more" | grep -c 'only files')" 1
echo 'device_bundle() { false; }' >> "$W/more/device.sh"
is "more: a file it cannot get" "$(bundle "$W/more" | grep -c 'device_bundle')" 1
echo bad > "$b-boot.itb"
is "arm: an image its check refuses" "$(bundle "$W/arm" | grep -c 'image checks')" 1
rm "$b-boot.itb"
is "arm: a missing image" "$(bundle "$W/arm" | grep -c 'no boot.itb')" 1
board=other_arm; images airoha/en7523 some_arm boot.itb
is "arm: the image of another board" "$(bundle "$W/arm" | grep -c 'does not name this board')" 1
board=some_mips; images econet/en7528 some_mips tclinux.trx
is "mips: the bundle has the .trx" "$(bundle "$W/mips")" \
	"SUMS install.sh openwrt-econet-en7528-some_mips-squashfs-sysupgrade.bin openwrt-econet-en7528-some_mips-squashfs-tclinux.trx release-notes.md"
is "mips: the sums are of the images and install.sh" "$(sums)" \
	"install.sh openwrt-econet-en7528-some_mips-squashfs-sysupgrade.bin openwrt-econet-en7528-some_mips-squashfs-tclinux.trx"
is "mips: the .trx check ran" "$(cat "$W/checked")" "trx some_mips"
[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "other-target: all passed"
