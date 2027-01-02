#!/bin/sh
# ci/kernel-asks.sh on a small OpenWrt and a small kernel made here: an option
# that a package opens is found, also one that a patch of ours brings, and an
# answered one is not. The small kernel has a Makefile in place of Kconfig.
# With OPENWRT=<a tree after prepare> also on that one: it must ask nothing.
. "$(dirname "$0")/../apart.sh"
set -eu
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; sed 's/^/     /' "$W/out"; fail=1; }
# is WANT what it says, and RC how it ends?
t() { rc=0; "$TOP/ci/kernel-asks.sh" "$O" >"$W/out" 2>&1 || rc=$?; if [ "$rc" = "$2" ] && grep -qxF -- "$3" "$W/out" || [ "$rc$2$3" = 00 ]; then ok "$1"; else echo "(exit $rc)" >>"$W/out"; bad "$1"; fi; }

O=$W/o; L=$O/target/linux
mkdir -p "$O/dl" "$O/tmp" "$O/scripts" "$L/box/patches" "$L/generic/files/drivers"
echo 'CONFIG_TARGET_BOARD="box"' >"$O/.config"; : >"$O/tmp/.packageinfo"
echo '# CONFIG_MD is not set' >"$L/generic/config"
cat >"$L/box/Makefile" <<'M'
LINUX_VERSION=9.9.9
KERNEL_PATCHVER=9.9
LINUX_KARCH=mips
LINUX_CONF_CMD=cat $(TOPDIR)/target/linux/generic/config
GENERIC_FILES_DIR=$(TOPDIR)/target/linux/generic/files
PATCH_DIR=$(TOPDIR)/target/linux/box/patches
val.%: ; @echo '$($*)'
M
# what the packages answer, and the two configurations as one
printf '#!/bin/sh\ncat "%s/answers"\n' "$W" >"$O/scripts/package-metadata.pl"
printf '#!/bin/sh\ncat "$3" "$5"\n' >"$O/scripts/kconfig.pl"; chmod +x "$O"/scripts/*

K=$W/linux-9.9.9; mkdir -p "$K/scripts" "$K/init" "$K/arch/mips" "$K/drivers"
echo 'source drivers' >"$K/Kconfig"; echo x >"$K/init/Kconfig"; : >"$K/arch/mips/Makefile"; echo x >"$K/scripts/x"
printf 'MD\n' >"$K/drivers/Kconfig"; echo 'not needed' >"$K/drivers/big.c"
# asks for what is in drivers/Kconfig* and has no line in .config
printf 'listnewconfig:\n\t@[ ! -e drivers/big.c ]\n\t@for s in $$(cat drivers/Kconfig*); do grep -q "CONFIG_$$s[ =]" .config || echo "CONFIG_$$s=n"; done\n' >"$K/Makefile"
(cd "$W" && tar c linux-9.9.9 | xz -0 >"$O/dl/linux-9.9.9.tar.xz")

: >"$W/answers"
t 'nothing open' 0 ''
echo DM_SNAPSHOT >"$L/generic/files/drivers/Kconfig.dm"
t 'an option without an answer is named' 1 'CONFIG_DM_SNAPSHOT=n'
echo '# CONFIG_DM_SNAPSHOT is not set' >"$W/answers"
t 'answered by a package' 0 ''
cat >"$L/box/patches/1.patch" <<'P'
diff --git a/drivers/Kconfig b/drivers/Kconfig
--- a/drivers/Kconfig
+++ b/drivers/Kconfig
@@ -1 +1,2 @@
 MD
+OURS
diff --git a/drivers/big.c b/drivers/big.c
--- a/drivers/big.c
+++ b/drivers/big.c
@@ -1 +1 @@
-not needed
+changed
P
t 'an option of our own patch is named' 1 'CONFIG_OURS=n'
rm "$O/dl/linux-9.9.9.tar.xz"
t 'no kernel archive: it says so, and does not pass' 2 "ci/kernel-asks.sh: no $O/dl/linux-9.9.9.tar.xz: download it first"

if [ -n "${OPENWRT:-}" ]; then O=$OPENWRT; t "nothing open in $O" 0 ''; else echo "SKIP a real kernel (set OPENWRT=<a tree after prepare>)"; fi
exit $fail
