#!/bin/sh
# ci/ssot.d/release.sh: the release, flash-tool and package-pin literals that
# must stay literal in several files agree with their homes:
# - the HDR2 header length, load and bootram addresses and the kernel cap:
#   tools/flash/common.h; copies in tools/add-bootram.py and openwrt-patches
#   0002/0003 (a patch and a host script cannot include the header);
# - the issue #72 slot size: common.h SLOT_SIZE_415M; copies in
#   installer/install.sh and tools/flash/mkfixture.py;
# - the bootloader's failed-start limit: common.h BOOT_FAIL_MAX, sent by
#   g2425g-slot.uc as max_fail;
# - the issue #67 "valid" encoding of w2/w3: tools/flash/bootflag.c VALID_BE;
#   copies in installer/install.sh, /lib/g2425g/bootflag.sh and
#   g2425g-slot.uc (the boot-flag parsers, AGENTS.md section 1);
# - the release LAN address: 99-g2425g-slotb-test (the box's only writer,
#   not touched here) against the installers and ci/build.sh's release notes
#   (the Nokia's README and install guide: ci/build.sh lint_nokia_pages);
# - the airoha_voip source pin: only in packages/en75xx-voip/airoha-voip.mk,
#   which asterisk-chan-en75xx and en75xx-voip include;
# - the Asterisk version of the codec modules against the telephony feed's
#   asterisk (when $OPENWRT_DIR/feeds/telephony is checked out).
set -e
bad=0
no() { echo "release: $*"; bad=1; }

# ---- HDR2 constants -------------------------------------------------------
h=tools/flash/common.h
def() { sed -n "s/^#define $1[[:space:]]*\(0x[0-9a-fA-F]*\)u.*/\1/p" "$h" | tr 'A-F' 'a-f'; }
HL=$(def HDR2_LEN) LOAD=$(def HDR2_LOAD_ADDR) BOOTRAM=$(def HDR2_BOOTRAM) KMAX=$(def HDR2_MAX_KERNEL)
FAILMAX=$(sed -n 's/^#define BOOT_FAIL_MAX[[:space:]]*\([0-9]*\)u.*/\1/p' "$h")
for v in HL LOAD BOOTRAM KMAX FAILMAX; do
	eval "[ -n \"\$$v\" ]" || no "$h: no value for $v"
done
has() { grep -qiE -- "$2" "$1" || no "$1 does not have $3 ($2; $h)"; }
has tools/add-bootram.py "^HL = $HL\$" "HDR2_LEN"
has tools/add-bootram.py "== $LOAD," "HDR2_LOAD_ADDR"
has tools/add-bootram.py "<= $BOOTRAM\$" "HDR2_BOOTRAM"
p2=$(ls openwrt-patches/0002-*.patch) p3=$(ls openwrt-patches/0003-*.patch)
has "$p2" "^\+HDR_LEN = $HL\$" "HDR2_LEN"
has "$p2" "^\+LOAD = $LOAD\$" "HDR2_LOAD_ADDR"
has "$p2" "^\+  TRX_LOADADDR := $LOAD\$" "HDR2_LOAD_ADDR"
has "$p3" "^\+  HDR2_MAX_KERNEL := $KMAX\$" "HDR2_MAX_KERNEL"
for f in tools/flash/bootflag.c tools/flash/kernelwrite.c tools/flash/slotcompose.c tools/flash/slotwrite.c; do
	grep -qE "^#define[[:space:]]+[A-Z_0-9]+[[:space:]]+(0x118u|0x80002000u|0x81f00000u)" "$f" &&
		no "$f defines an HDR2 constant again (use $h)"
done

# ---- issue #72 slot size ----------------------------------------------------
# common.h SLOT_SIZE_415M; installer/install.sh (its /proc/mtd tables and
# the rootfs bound) and tools/flash/mkfixture.py (the fixture) keep copies
S415=$(def SLOT_SIZE_415M)
if [ -z "$S415" ]; then
	no "$h: no value for SLOT_SIZE_415M"
else
	S415P=$(printf '%08x' "$S415")
	i=installer/install.sh
	[ "$(grep -c "^mtd[234]: $S415P 00020000 \"\(linux\|image0\|image1\)\"" "$i")" = 2 ] ||
		no "$i: EXPECT72 does not have two slots of $S415P (SLOT_SIZE_415M, $h)"
	[ "$(grep -c "$S415P" "$i")" = 5 ] ||
		no "$i: want $S415P on five lines (EXPECT72 and its slot-B sed), found $(grep -c "$S415P" "$i")"
	grep -q "VARIANT=72 SLOT=$S415 " "$i" || no "$i: the #72 rootfs bound is not SLOT=$S415 ($h)"
	has tools/flash/mkfixture.py "^SLOT_415M = $S415 " "SLOT_SIZE_415M"
	# the device tree and image of that layout (patch 0086): slot B, the UBI
	# from UBI_OFF to the slot's end, wifi-cal in the last block below it
	p86=$(ls openwrt-patches/0086-*.patch)
	B415=$(def SLOT_B_415M)
	hx() { printf '0x%x' $(($1)); }
	has "$p86" "^\+			reg = <0x80000 $S415>;" "slot A of the 41.5 MiB layout"
	has "$p86" "^\+			reg = <$B415 $S415>;" "SLOT_B_415M"
	has "$p86" "^\+			reg = <$(hx "$B415 + $(def UBI_OFF)") $(hx "$S415 - $(def UBI_OFF)")>;" "the UBI of the 41.5 MiB layout"
	has "$p86" "^\+			reg = <$(hx "$B415 + $(def UBI_OFF) - $(def ERASE_BLK)") $(def ERASE_BLK)>;" "wifi-cal of the 41.5 MiB layout"
	has "$p86" "^\+  HDR2_VERSION := $(sed -n 's/^#define MARK_415M *"\(.*\)"$/\1/p' "$h")-" "MARK_415M"
fi

# ---- one image for both slots -----------------------------------------------
# common.h MARK_AB marks an image whose kernel finds its own slot; the kernel
# (patch 0090), the image recipe there and the shell say it again. "ubi-other"
# is the UBI of the slot that does not run: in the device tree slot A's
p90=$(ls openwrt-patches/0090-*.patch)
AB=$(sed -n 's/^#define MARK_AB *"\(.*\)"$/\1/p' "$h") M415=$(sed -n 's/^#define MARK_415M *"\(.*\)"$/\1/p' "$h")
[ -n "$AB" ] && [ -n "$M415" ] || no "$h: no value for MARK_AB or MARK_415M"
for v in "OpenWrt-$AB" "$M415-$AB"; do
	has "$p90" "^\+  HDR2_VERSION := $v" "MARK_AB in the image recipe"
	has "$p90" "strncmp\(version, \"$v\", ${#v}\)" "MARK_AB in the kernel"
	grep -q "[|[:blank:]]$v\*[|)]" configs/files/lib/g2425g/bootflag.sh || no "bootflag.sh g2425g_both_slots does not know $v ($h)"
done
[ "$(grep -c 'label = "ubi-other";' "$p90")" = 1 ] || no "$p90: want one ubi-other partition"
other=$(printf '0x%x' $((0x80000 + $(def UBI_OFF))))
for v in SLOT_SIZE SLOT_SIZE_415M; do
	has "$p90" "^\+[[:space:]]*reg = <$other $(printf '0x%x' $(($(def $v) - $(def UBI_OFF))))>;" "ubi-other for $v"
done
grep -qF -- "-eq \$(($(def UBI_OFF)))" configs/files/lib/g2425g/bootflag.sh || no "bootflag.sh g2425g_running does not have UBI_OFF ($h)"

# ---- failed-start limit ---------------------------------------------------
s=configs/files/usr/share/rpcd/ucode/g2425g-slot.uc
grep -q "boot_fail_num)\" -lt $FAILMAX \]" configs/files/usr/sbin/g2425g-slots || no "g2425g-slots settled() does not stop at $FAILMAX failed starts ($h)"
grep -qx "const BOOT_FAIL_MAX = $FAILMAX;" "$s" || no "$s BOOT_FAIL_MAX is not $FAILMAX ($h)"

# ---- issue #67 validity encoding -------------------------------------------
b=tools/flash/bootflag.c
vbe=$(sed -n 's/^#define VALID_BE[[:space:]]*\(0x[0-9a-fA-F]*\)u.*/\1/p' "$b")
if [ -z "$vbe" ]; then
	no "$b: no value for VALID_BE"
else
	vbe=$(printf '%d' "$vbe")
	grep -qx "VALID_BE=$vbe" installer/install.sh || no "installer/install.sh VALID_BE is not $vbe ($b)"
	grep -qx "G2425G_BF_VALID_BE=$vbe" configs/files/lib/g2425g/bootflag.sh ||
		no "configs/files/lib/g2425g/bootflag.sh G2425G_BF_VALID_BE is not $vbe ($b)"
	grep -qx "const VALID_BE = $vbe;" "$s" || no "$s VALID_BE is not $vbe ($b)"
fi

# ---- release LAN address --------------------------------------------------
d=configs/files/etc/uci-defaults/99-g2425g-slotb-test
ips=$(sed -n "s/^set network\.lan\.ipaddr='\([0-9.]*\)'.*/\1/p" "$d" | sort -u)
[ "$(printf '%s\n' "$ips" | grep -c .)" = 1 ] || no "$d: want one network.lan.ipaddr, found: $ips"
ip=$(printf '%s' "$ips" | head -n 1)
re=$(printf '%s' "$ip" | sed 's/\./\\./g')
for f in installer/install.sh ci/build.sh; do
	grep -q "https://$re/" "$f" || no "$f does not open https://$ip/ (LAN address in $d)"
done
grep -q "^[[:space:]]*\$OpenWrtIP = '$re'" installer/install-from-pc.ps1 ||
	no "installer/install-from-pc.ps1 \$OpenWrtIP is not '$ip' ($d)"

# ---- slotwrite --running-slot ---------------------------------------------
# install.sh tells slotwrite which slot the boot flags say is running so a
# byte-identical factory clone of slot B is not mistaken for the live slot;
# the option and the booted-slot name must agree on both sides.
grep -q -- '"--running-slot"' tools/flash/slotwrite.c ||
	no "tools/flash/slotwrite.c no longer parses --running-slot"
grep -q '#define BOOTED_NAME[[:space:]]*"linux"' tools/flash/slotwrite.c ||
	no "tools/flash/slotwrite.c BOOTED_NAME is not \"linux\""
n=$(grep -c -- '--running-slot linux' installer/install.sh)
[ "$n" = 2 ] ||
	no "installer/install.sh must pass --running-slot linux on both slotwrite calls (found $n)"

# ---- airoha_voip source pin -----------------------------------------------
# set once in packages/en75xx-voip/airoha-voip.mk; both packages include it
# and set no pin of their own; the channel names the same dl/ tarball
mk=packages/en75xx-voip/airoha-voip.mk
for v in URL DATE VERSION; do
	grep -q "^PKG_SOURCE_$v:=." "$mk" || no "$mk has no PKG_SOURCE_$v"
done
grep -q '^PKG_MIRROR_HASH:=[0-9a-f]\{64\}$' "$mk" || no "$mk has no PKG_MIRROR_HASH"
grep -q '^AIROHA_VOIP_SUBDIR:=' "$mk" || no "$mk has no AIROHA_VOIP_SUBDIR"
for f in packages/en75xx-voip/Makefile packages/asterisk-chan-en75xx/Makefile; do
	grep -Eq '^include \$\(CURDIR\)/(\.\./en75xx-voip/)?airoha-voip\.mk$' "$f" || no "$f does not include airoha-voip.mk"
	! grep -Eq '^PKG_(SOURCE_(PROTO|URL|DATE|VERSION)|MIRROR_HASH)[[:space:]]*[:?]?=' "$f" ||
		no "$f sets its own airoha_voip pin (it lives in $mk)"
done
grep -q '^PKG_SOURCE_SUBDIR:=$(AIROHA_VOIP_SUBDIR)$' packages/asterisk-chan-en75xx/Makefile ||
	no "packages/asterisk-chan-en75xx/Makefile does not take PKG_SOURCE_SUBDIR from AIROHA_VOIP_SUBDIR ($mk)"

# ---- Asterisk version -----------------------------------------------------
vers=$(sed -n 's/^PKG_VERSION:=//p' packages/asterisk-codec-amr/Makefile packages/asterisk-codec-amrwb/Makefile \
	packages/asterisk-codec-evs/Makefile | sort -u)
[ "$(printf '%s\n' "$vers" | grep -c .)" = 1 ] || no "the codec Makefiles disagree on the Asterisk version: $vers"
ast=${OPENWRT_DIR:-openwrt}/feeds/telephony/net/asterisk/Makefile
if [ -f "$ast" ]; then
	av=$(sed -n 's/^PKG_VERSION:=//p' "$ast")
	[ "$av" = "$vers" ] || no "codec modules are for Asterisk $vers, the telephony feed (configs/feeds.conf) has $av"
fi

exit $bad
