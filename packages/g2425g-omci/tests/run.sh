#!/bin/sh
# Host tests for g2425g-omci (build PC only, nothing touches a router).
#   1. source guard: no flash, sysupgrade or transmit path in the code
#   2. unit tests (sanitizers on), incl. the software-download "nothing
#      is written, nothing is started" proof
#   3. replay of the decoded stock OLT<->ONU trace, when it is available
#      (OMCI_TRACE_DIR, default /tmp/omci-ref/out; the trace is not in the
#      repository: it comes from the owner's own unit)
#   4. the UCI apply script against the g2425g-cwmp planner, and the
#      voice-VLAN uci-defaults against a fake uci (host ucode of the
#      OpenWrt tree, openwrt/staging_dir/hostpkg)
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -e
here=$(cd "$(dirname "$0")" && pwd)
pkg=$(cd "$here/.." && pwd)
root=$(cd "$here/../../.." && pwd)
CC=${HOSTCC:-cc}
TRACE=${OMCI_TRACE_DIR:-/tmp/omci-ref/out}
U=${UCODE_HOST:-$root/openwrt/staging_dir/hostpkg}
tmp=$(mktemp -d)
# a tmpfs scratch dir (omcid writes only to tmpfs/ramfs): the runtime dir
rt=$(mktemp -d -p "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" 2>/dev/null || true)
trap 'rm -rf "$tmp" ${rt:+"$rt"}' EXIT

# ---- 1. source guard ------------------------------------------------
fail=0
guard() { # pattern, files, message
	if grep -nE "$1" $2; then echo "GUARD: $3" >&2; fail=1; fi
}
S="$pkg/src/*.c $pkg/src/*.h $pkg/files/*"
guard '/dev/(mtd|ubi)|mtdblock|sysupgrade|nandwrite|flash_erase|flashcp|ubiupdatevol|ubimkvol|fw_setenv|g2425g-bootflag|slotwrite|en75_chboot|MEMERASE|MEMWRITE' \
	"$S" "flash device or flash tool referenced"
# the only exec is the fixed apply script, the only system() the reload
[ "$(cat $pkg/src/*.c | grep -cE '\bexec[lv]p?e?\(')" = 1 ] || { echo "GUARD: exactly one exec in omcid (the apply script)" >&2; fail=1; }
guard '\bsystem\(|\bpopen\(' "$pkg/src/*.c" "omcid must not run shell commands"
# files are opened for writing only through ram_open_write() (swdl.c)
guard 'O_WRONLY|O_RDWR|O_CREAT|fopen\([^)]*"[wa]' "$pkg/src/[!sm]*.c $pkg/src/mib.c" "write-open outside swdl.c/main.c"
[ "$(grep -c 'O_RDWR' $pkg/src/main.c)" = 1 ] || { echo "GUARD: main.c opens only the OMCI device read-write" >&2; fail=1; }
# the channel module: frames go only to the provider's hook (the ONU MAC
# driver); no netdev transmit, no laser, no register or GPIO access of its own
guard 'dev_queue_xmit|laser|tx_enable|TX_DISABLE|gpio|ioremap|readl|writel|regmap' \
	"$pkg/kmod/*.c" "hardware access in kmod-g2425g-omci"
grep -q 'ret = -EPERM;' "$pkg/kmod/g2425g-omci.c" || { echo "GUARD: write() must refuse with -EPERM without a provider" >&2; fail=1; }
[ $fail = 0 ] && echo "guard: no flash, exec or transmit path found"
[ $fail = 0 ] || exit 1

# ---- 2. unit tests --------------------------------------------------
CORE="omci me_defs mib profile swdl config identity datapath log"
SRCS=$(for f in $CORE; do printf '%s ' "$pkg/src/$f.c"; done)
FLAGS="-std=gnu11 -Wall -Wextra -Werror -Wno-unused-parameter -Wno-missing-field-initializers -O1 -g"
WRAP=-Wl,--wrap=open,--wrap=openat,--wrap=creat,--wrap=fopen,--wrap=freopen,--wrap=execv,--wrap=execve,--wrap=execvp,--wrap=system,--wrap=popen,--wrap=fork
SAN=-fsanitize=address,undefined
echo 'int main(void){return 0;}' > "$tmp/san.c"
$CC $SAN -o "$tmp/san" "$tmp/san.c" 2>/dev/null || SAN=
# the daemon itself must build warning-free too
make -s -C "$pkg/src" CC="$CC" CFLAGS="-O2 -Werror" omcid >/dev/null
rm -f "$pkg/src"/*.o "$pkg/src/omcid"
$CC $FLAGS $SAN -U_FORTIFY_SOURCE $WRAP -o "$tmp/unit" "$here/unit.c" $SRCS
mkdir -p "$tmp/u"
"$tmp/unit" "$tmp/u" "$here" "${rt:-$tmp/u}" 2>"$tmp/unit.log" || { cat "$tmp/unit.log"; exit 1; }

# ---- 3. trace replay -------------------------------------------------
$CC $FLAGS $SAN -o "$tmp/sim" "$here/omci-sim.c" $SRCS
if [ -f "$TRACE/olt-trace-a.txt" ]; then
	OMCI_DATAPATH_OUT="$tmp/datapath.json" python3 -I "$here/test_replay.py" "$tmp/sim" "$TRACE"
	DP="$tmp/datapath.json"
else
	echo "replay: SKIPPED (no trace in $TRACE)"
	DP="$tmp/u/datapath-synthetic.json"
fi

# ---- 4. apply script -------------------------------------------------
if [ -x "$U/bin/ucode" ]; then
	sh "$here/test-apply.sh" "$U" "$DP"
	sh "$here/test-uci-defaults.sh" "$U"
else
	echo "apply: SKIPPED (no host ucode in $U)"
fi

# ---- 5. the first-boot fibre default (one-shot provisioning) ---------
sh "$here/test-fibre-default.sh"
