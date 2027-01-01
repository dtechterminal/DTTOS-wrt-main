#!/bin/sh
# Host test of what the web UI is told about a G-2425G that runs as a trial
# (configs/files/usr/share/rpcd/ucode/g2425g-slot.uc "state", "check_failed"):
# a person has to keep a first installation, an update keeps itself, and only
# an update whose check is over without that needs a person again.
#
#   tools/test/slot-state/test.sh
#
# Runs the real plugin and the real script of /etc/init.d/g2425g-bootcount, with
# the real bootflag on fake partitions (tools/flash/mkfixture.py). Stand-ins: the
# paths, procd, "ip", "pidof" and the waiting times. UCODE_HOST is OpenWrt's
# staging_dir/hostpkg (or UCODE the program); without it the test is skipped.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
UCODE=${UCODE:-${UCODE_HOST:-$TOP/openwrt/staging_dir/hostpkg}/bin/ucode}
[ -x "$UCODE" ] || { echo "SKIP: no host ucode at $UCODE"; exit 0; }
LIB=$(dirname "$(dirname "$UCODE")")/lib/ucode
export ASAN_OPTIONS=detect_leaks=0

make -C "$TOP/tools/flash" host >/dev/null || { echo "build failed"; exit 1; }
CHECK=
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-slotstate.XXXXXX")
trap '[ -z "$CHECK" ] || kill "$CHECK" 2>/dev/null; rm -rf "$T"' EXIT

PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "PASS $1"; else FAIL=$((FAIL + 1)); echo "FAIL $1 (got '$2', want '$3')"; fi; }

D=$T/dev R=$T/r
python3 -I "$TOP/tools/flash/mkfixture.py" devset "$D" >/dev/null &&
	python3 -I "$TOP/tools/flash/mkfixture.py" factory "$T/b.bin" >/dev/null || { echo "fixture failed"; exit 1; }
# slot B as installed: with the bootram part of the stock firmware in slot A
"$TOP/tools/flash/build/host/slotcompose" "$T/b.bin" "$D/mtd2" "$T/slotb.bin" >/dev/null || { echo "fixture failed"; exit 1; }
dd if="$T/slotb.bin" of="$D/mtd4" conv=notrunc bs=64k 2>/dev/null
mkdir -p "$R/usr/sbin" "$R/etc" "$R/tmp" "$R/root" "$R/proc" "$T/bin"
cat > "$R/usr/sbin/g2425g-bootflag" <<END
#!/bin/sh
# a flash that cannot be written: only the commit fails
[ ! -e "$T/broken" ] || case "\$*" in commit-slot1*--write*) echo "error: erase failed" >&2; exit 2 ;; esac
exec "$TOP/tools/flash/build/host/bootflag" "\$@" --proc-mtd "$D/proc_mtd" --dev-dir "$D"
END
printf '#!/bin/sh\n[ -e "%s/up" ]\n' "$T" > "$T/bin/pidof"
printf '#!/bin/sh\n[ -e "%s/up" ] && echo "inet 192.0.2.1/24"\n' "$T" > "$T/bin/ip"
printf '#!/bin/sh\n:\n' > "$T/bin/logger"
chmod 755 "$R/usr/sbin/g2425g-bootflag" "$T"/bin/*
export PATH="$T/bin:$PATH" G2425G_BF="$R/usr/sbin/g2425g-bootflag"

# /proc is the PC's but for the uptime
paths() { sed -e "s#/proc/uptime#@R@&#g" -e "s#/usr/sbin/g2425g-bootflag#@R@&#g" -e "s#/etc/g2425g-commit-pending#@R@&#g" \
	-e "s#/tmp/#@R@&#g" -e "s#/root/#@R@&#g" -e "s#\[ -r /lib/g2425g/bootflag.sh \]#true#" \
	-e "s#/lib/g2425g/bootflag.sh#@TOP@/configs/files&#g" -e "s#@R@#$R#g" -e "s#@TOP@#$TOP#g" "$1"; }
paths "$TOP/configs/files/usr/share/rpcd/ucode/g2425g-slot.uc" |
	sed "s|^return { 'g2425g.slot': methods };|const a = methods[ARGV[0]].call({ args: { dry_run: false } }); print(join(' ', map(slice(ARGV, 1), (k) => a[k] ?? 'null')), '\\\\n');|" > "$T/slot.uc"
paths "$TOP/configs/files/etc/init.d/g2425g-bootcount" | sed -e '1d' -e 's/sleep 10/sleep 0.05/' > "$T/bootcount"
cat > "$T/run.sh" <<END
procd_open_instance() { :; }
procd_close_instance() { :; }
procd_set_param() { [ "\$1" != command ] || { shift; exec "\$@"; }; }
. "$T/bootcount"
start_service
END

says() { "$UCODE" -L "$LIB" "$T/slot.uc" status state check_failed next_slot 2>&1; }
up() { echo "$1.00 0" > "$R/proc/uptime"; }
rec() { python3 -I - "$D" "$@" <<'END'
import struct, sys
for m in ("mtd10", "mtd11"):
    with open(sys.argv[1] + "/" + m, "r+b") as f:
        f.write(struct.pack("<6I", *map(int, sys.argv[2:])))
END
}
commit() { od -An -tu4 -N4 "$D/mtd10" | tr -d ' '; }
end() { [ -z "$CHECK" ] || { kill "$CHECK"; wait "$CHECK"; } 2>/dev/null; CHECK=; }
# boot [pending]: the bootloader has started slot B once, /tmp is empty
boot() {
	end
	rm -rf "$R/tmp" "$R/etc/g2425g-commit-pending" "$T/up" "$T/broken"; mkdir "$R/tmp"
	rec 0 0 1 1 1 1; up 40
	[ -z "${1:-}" ] || : > "$R/etc/g2425g-commit-pending"
}
# check SETTLE: the last service starts
check() { BOOTCOUNT_SETTLE=$1 sh "$T/run.sh" >/dev/null 2>&1 & CHECK=$!; n=0; until [ -s "$R/tmp/g2425g-bootcount.pid" ] || [ $n = 100 ]; do sleep 0.05; n=$((n + 1)); done; }
over() { wait "$CHECK"; CHECK=; }

boot
eq "first installation, before the check: a person keeps it" "$(says)" "trial false A"
: > "$T/up"; check 0; over
eq "first installation, healthy: still a person" "$(says) $(commit)" "trial false A 0"
up 900
eq "first installation, later: the same" "$(says)" "trial false A"
"$UCODE" -L "$LIB" "$T/slot.uc" keep ok >/dev/null
eq "first installation, kept" "$(says)" "committed false B"

boot pending
eq "update, the check has not started yet" "$(says)" "checking false A"
check 2
eq "update, while it is checked" "$(says)" "checking false A"
: > "$T/up"; over
eq "update, found good: kept without anybody" "$(says) $(commit)" "committed false B 1"
eq "update, found good: the mark is gone" "$(ls "$R/etc")" ""
rec 1 1 1 1 1 1
eq "the start after that" "$(says)" "committed false B"

boot pending; check 0; over
eq "update, never healthy" "$(says)" "trial true A"
: > "$T/up"; check 1
eq "its check started again by hand" "$(says)" "checking false A"
over
eq "and passed" "$(says)" "committed false B"

boot pending; : > "$T/up"; : > "$T/broken"; check 0; over
eq "update, healthy, but the commit fails" "$(says) $(commit)" "trial true A 0"
eq "use it anyway, which fails as well" "$("$UCODE" -L "$LIB" "$T/slot.uc" keep ok) $(says)" "false trial true A"
rm "$T/broken"; rm -rf "$R/root"; mkdir "$R/root"	# two in one second would share a folder
eq "use it anyway" "$("$UCODE" -L "$LIB" "$T/slot.uc" keep ok) $(says) $(ls "$R/etc")" "true committed false B "

boot pending; check 30; kill "$CHECK"; wait "$CHECK" 2>/dev/null; CHECK=
eq "update, the check was ended from outside" "$(says)" "trial true A"
boot pending; echo $$ > "$R/tmp/g2425g-bootcount.pid"
eq "its number belongs to another program now" "$(says)" "trial true A"
boot pending; up 300
eq "the check never starts: not for ever" "$(says)" "trial true A"

# a restart during the check starts stock. When somebody then starts slot B once
# more, /tmp is empty and the mark is still there
boot pending; check 30; end; rm -rf "$R/tmp"; mkdir "$R/tmp"; rec 0 0 1 1 1 1; up 40
eq "restarted during the check, slot B once more: checked again" "$(says)" "checking false A"
: > "$T/up"; check 0; over
eq "and kept" "$(says)" "committed false B"

boot pending; rec 1 1 1 1 1 1
eq "the mark alone, on a kept slot: nothing is checked" "$(says)" "committed false B"
boot pending; rec 0 0 1 1 1 0
eq "slot A runs: unknown as before" "$(says)" "unknown false A"

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
