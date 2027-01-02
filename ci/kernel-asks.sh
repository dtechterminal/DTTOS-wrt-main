#!/usr/bin/env bash
# ci/kernel-asks.sh OPENWRT - would the kernel's configuration stop and ask?
#
# A kernel option that neither OpenWrt's kernel configuration nor the KCONFIG of
# a kernel package answers is a question, and without a keyboard the build ends
# there, after the toolchain. This asks the kernel's own Kconfig before that: it
# needs the tree after "ci/build.sh prepare" and the kernel's archive in dl/, and
# neither OpenWrt's tools nor its toolchain. It reads the tree and writes
# only into a folder of its own. Prints the open options; exit 1 when there are any.
set -euo pipefail
die() { echo "ci/kernel-asks.sh: $*" >&2; exit 2; }
O=$(cd "${1:?usage: ci/kernel-asks.sh OPENWRT}" && pwd)
[ -f "$O/.config" ] && [ -f "$O/tmp/.packageinfo" ] || die "run the prepare stage first"
board=$(sed -n 's/^CONFIG_TARGET_BOARD="\(.*\)"$/\1/p' "$O/.config")
[ -n "$board" ] && [ -d "$O/target/linux/$board" ] || die "no target in $O/.config"

# OpenWrt's own answer, so that no path or file name is written down here
val() { make --no-print-directory -s -C "$O/target/linux/$board" TOPDIR="$O" INCLUDE_DIR="$O/include" TARGET_BUILD=1 "val.$1" 2>/dev/null; }
version=$(val LINUX_VERSION); patchver=$(val KERNEL_PATCHVER); arch=$(val LINUX_KARCH); conf=$(val LINUX_CONF_CMD)
[ -n "$version" ] && [ -n "$patchver" ] && [ -n "$arch" ] && [ -n "$conf" ] || die "OpenWrt does not name its kernel"
src=$O/dl/linux-$version.tar.xz
[ -f "$src" ] || die "no $src: download it first"

W=$(mktemp -d); trap 'rm -rf -- "$W"' EXIT
K=$W/linux-$version
# only what the configuration reads
xz -dc -T0 "$src" | tar x -C "$W" --wildcards "linux-$version/Makefile" "linux-$version/scripts" \
	"linux-$version/arch/$arch/Makefile" "linux-$version/arch/$arch/*/Platform" "linux-$version/arch/$arch/Kbuild*" \
	"linux-$version/*Kconfig*" "linux-$version/init" 2>"$W/tar.log" || [ -f "$K/Kconfig" ] || { cat "$W/tar.log" >&2; die "cannot unpack $src"; }
# OpenWrt's files and patches, as far as they are about options
for d in $(val GENERIC_FILES_DIR) $(val FILES_DIR); do
	[ ! -d "$d" ] || (cd "$d" && find . -name '*Kconfig*' -exec cp --parents {} "$K/" \;)
done
for d in GENERIC_BACKPORT_DIR GENERIC_PATCH_DIR GENERIC_HACK_DIR PATCH_DIR; do
	d=$(val $d)
	for p in "$d"/*.patch; do
		[ ! -f "$p" ] || ! grep -q '^+++ .*Kconfig' "$p" ||
			(cd "$K" && GIT_CEILING_DIRECTORIES=$W git apply --include='*Kconfig*' "$p") || die "$p: its Kconfig part does not apply"
	done
done

# the configuration, put together as in OpenWrt's include/kernel-defaults.mk
cd "$K"
$conf > .target
awk '/^(#[[:space:]]+)?CONFIG_KERNEL/{sub("CONFIG_KERNEL_","CONFIG_");print}' "$O/.config" >> .target
echo "# CONFIG_KALLSYMS_ALL is not set" >> .target
"$O/scripts/package-metadata.pl" kconfig "$O/tmp/.packageinfo" "$O/.config" "$patchver" > .override
"$O/scripts/kconfig.pl" 'm+' '+' .target /dev/null .override > .config

make -s ARCH="$arch" listnewconfig > asks 2> log || { cat log >&2; die "the kernel's configuration does not run"; }
grep '^CONFIG_' asks || exit 0
exit 1
