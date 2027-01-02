#!/bin/sh
# Host test for configs/files/usr/sbin/g2425g-logs (the system log on stock's
# "log" partition) and its uci-defaults script. mount, ubiattach, ubimkvol,
# logread, logger and uci are stand-ins; nothing here touches a router.
#
#   tools/test/kept-logs/test.sh
#
# With BUSYBOX=/path/to/busybox the script runs in its ash with its applets.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
SCRIPT=$TOP/configs/files/usr/sbin/g2425g-logs
DEFAULTS=$TOP/configs/files/etc/uci-defaults/97-g2425g-logs
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-kept-logs.XXXXXX")
trap 'rm -rf "$T"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2' want '$3')"; fi; }
yes() { w=$1; shift; if "$@"; then ok "$w"; else bad "$w"; fi; }
no()  { w=$1; shift; if "$@"; then bad "$w"; else ok "$w"; fi; }

mkdir -p "$T/bin"
if [ -n "${BUSYBOX:-}" ]; then
	SH="$BUSYBOX sh"
	for a in $("$BUSYBOX" --list); do ln -s "$BUSYBOX" "$T/bin/$a"; done
	rm -f "$T/bin/mount" "$T/bin/umount" "$T/bin/logger" "$T/bin/logread" "$T/bin/uci" "$T/bin/ubiattach" "$T/bin/ubimkvol" "$T/bin/sync"
else
	SH=sh
fi
stub() { printf '#!/bin/sh\n%s\n' "$2" > "$T/bin/$1"; chmod 755 "$T/bin/$1"; }
stub logger 'shift 2; echo "$*" >> "$R/logger"'
stub uci '[ -e "$R/uci-off" ] && echo 0; exit 0'
stub mount '[ -e "$R/nomount" ] && exit 1; echo "$5 $(readlink -f "$6") ubifs rw,noatime 0 0" >> "$R/mounts"; echo "$5" > "$R/mounted"'
stub umount ': > "$R/mounts"; echo 1 >> "$R/umounts"'
stub ubiattach '[ -e "$R/noattach" ] && exit 1; echo 1 >> "$R/attaches"; mkdir -p "$R/sys/ubi/ubi1"; echo "$2" > "$R/sys/ubi/ubi1/mtd_num"
if [ -e "$R/vol" ]; then echo 1 > "$R/sys/ubi/ubi1/volumes_count"; mkdir -p "$R/sys/ubi/ubi1_0"; cat "$R/vol" > "$R/sys/ubi/ubi1_0/name"; else echo 0 > "$R/sys/ubi/ubi1/volumes_count"; fi'
# the real one waits for every disk of the PC, seconds on a busy one
stub sync ':'
stub ubimkvol 'echo "$*" >> "$R/mkvol"'
stub logread 'echo "$*" >> "$R/logread"; cat "$R/log" 2>/dev/null; trap "exit 0" TERM; while :; do sleep 0.1; done'

# a router: fresh <name>
fresh() {
	R=$T/$1; export R
	mkdir -p "$R/m" "$R/tmp" "$R/pstore" "$R/sys/mtd/mtd7" "$R/sys/ubi/ubi0"
	printf 'dev:    size   erasesize  name\nmtd3: 02200000 00020000 "image1"\nmtd7: 00c00000 00020000 "log"\n' > "$R/mtd"
	echo 0x400 > "$R/sys/mtd/mtd7/flags"; echo 3 > "$R/sys/ubi/ubi0/mtd_num"
	echo logs > "$R/vol"; : > "$R/mounts"; : > "$R/logger"
	: > "$R/tmp/g2425g-boot-healthy"
	echo 'Thu Dec 31 10:00:00 2026 daemon.info x: one' > "$R/log"
	export LOGS_MNT=$R/m STOCK_PROC_MTD=$R/mtd LOGS_LIB=$TOP/configs/files/lib/g2425g STOCK_SYS=$R/sys LOGS_PSTORE=$R/pstore LOGS_TMP=$R/tmp LOGS_CLEAR=$R/clear LOGS_MOUNTS=$R/mounts LOGS_EVERY=0.2 LOGS_FILE_MAX=2000 LOGS_KEEP_MAX=600
}
stock() { # stock's files on the volume
	mkdir -p "$R/m/configs_key_data_bak/bosa" "$R/m/kmsg"
	echo cal > "$R/m/configs_key_data_bak/bosa/cal"; echo a > "$R/m/messages"; echo b > "$R/m/.default.log"; echo c > "$R/m/kmsg/x"
}
g() { PATH="$T/bin:$PATH" $SH "$SCRIPT" "$@"; }
start() { PATH="$T/bin:$PATH" $SH "$SCRIPT" run & P=$!; }
until_() { n=0; while ! "$@"; do n=$((n+1)); [ $n -lt 100 ] || return 1; sleep 0.05; done; }
stop() { kill "$P" 2>/dev/null; wait "$P" 2>/dev/null; }
has() { grep -q "$1" "$2" 2>/dev/null; }

# ---- the first start: stock's logs go, its backup stays
fresh first; stock
head -c 5000 /dev/zero | tr '\0' k > "$R/pstore/dmesg-ramoops-0"; echo con > "$R/pstore/console-ramoops-0"
start; yes "the log is written" until_ has ': one' "$R/m/openwrt/messages"
no "stock's log is deleted" [ -e "$R/m/messages" ]
no "a hidden one too" [ -e "$R/m/.default.log" ]
no "a folder too" [ -e "$R/m/kmsg" ]
eq "stock's config backup is untouched" "$(cat "$R/m/configs_key_data_bak/bosa/cal")" cal
eq "the whole log since the start" "$(cat "$R/logread")" '-l 100000 -f'
yes "the start is marked" has 'user.notice g2425g-logs: the router started [0-9]* s ago' "$R/m/openwrt/messages"
eq "the crash record is kept" "$(gzip -dc "$R"/m/openwrt/crash-*.gz | wc -c | tr -d ' ')" 5000
eq "the kernel's last words too" "$(gzip -dc "$R"/m/openwrt/console-*.gz)" con
yes "the record stays in pstore" [ -s "$R/pstore/dmesg-ramoops-0" ]
stop; eq "and unmounts" "$(cat "$R/umounts")" 1
eq "only stock's volume is used" "$(cat "$R/mounted")" ubi1:logs
no "nothing is created" [ -e "$R/mkvol" ]

# ---- the next start: ours stay, the same crash record isn't kept twice
rm "$R/tmp/g2425g-logs-boot"; echo 'Thu Dec 31 12:00:00 2026 daemon.info x: two' > "$R/log"
start; until_ has ': two' "$R/m/openwrt/messages"
yes "the older log is still there" has ': one' "$R/m/openwrt/messages"
eq "one copy of a crash record" "$(ls "$R"/m/openwrt/crash-*.gz | wc -l | tr -d ' ')" 1
eq "before: the last lines before the start" "$(g before | tail -n 1)" 'Thu Dec 31 10:00:00 2026 daemon.info x: one'
no "before: nothing of this start" sh -c 'printf "%s" "$1" | grep -q two' x "$(g before)"
third() { [ "$(wc -l < "$R/logread")" = 3 ]; }
# the service alone starts again: nothing twice
stop; start; until_ third
eq "a restarted service takes only what is new" "$(tail -n 1 "$R/logread")" -f

# ---- the file turns over; nothing is lost, the oldest go
i=0; while [ $i -lt 60 ]; do echo "Thu Dec 31 12:00:00 2026 daemon.info x: line $i $(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"; i=$((i+1)); done > "$R/lines"; cat "$R/lines" >> "$R/m/openwrt/messages"
yes "a full file is packed" until_ [ -e "$R/m/openwrt/messages.000001.gz" ]
until_ [ ! -s "$R/m/openwrt/messages" ]
eq "no line is lost" "$(g read 1 | grep -c ': line')" 60
LOGS_KEEP_MAX=5000
stop; start
for r in 2 3 4; do
	i=0; while [ $i -lt 60 ]; do echo "Thu Dec 31 12:00:00 2026 daemon.info x: r$r $i $(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"; i=$((i+1)); done > "$R/lines"; cat "$R/lines" >> "$R/m/openwrt/messages"
	until_ [ -e "$R/m/openwrt/messages.00000$r.gz" ]
	until_ [ ! -s "$R/m/openwrt/messages" ]
done
until_ [ ! -e "$R/m/openwrt/messages.000001.gz" ]
no "the oldest goes over the limit" [ -e "$R/m/openwrt/messages.000001.gz" ]
yes "the newest stays" [ -e "$R/m/openwrt/messages.000004.gz" ]
eq "read: in order" "$(g read 1 | grep -o ': r[0-9]' | uniq | tr -d ':\n ')" "$(ls "$R"/m/openwrt/messages.*.gz | sed 's/.*messages.00000\(.\).gz/r\1/' | tr -d '\n')"
eq "list: kinds" "$(g list | cut -f1 | sort -u | tr '\n' ' ')" 'console crash messages '
eq "show: a file of the list" "$(g show "$(g list | awk '$1 == "console" { print $2 }')")" con
no "show: no other path" g show ../configs_key_data_bak/bosa/cal
no "show: no other name" g show nothing
no "read: a number of days only" g read 'x;y'
stop

# ---- after a factory reset ours go too, stock's backup doesn't
rm "$R/tmp/g2425g-logs-boot"; : > "$R/clear"; echo 'Thu Dec 31 13:00:00 2026 daemon.info x: three' > "$R/log"
start; until_ has ': three' "$R/m/openwrt/messages"
eq "a reset empties the store" "$(g read 1 | grep -c ': r4\|: one')" 0
until_ [ ! -e "$R/clear" ]
no "and is done once" [ -e "$R/clear" ]
eq "stock's config backup is still untouched" "$(cat "$R/m/configs_key_data_bak/bosa/cal")" cal
stop

# ---- cases where the partition is left alone
none() { # name
	start; wait "$P"; r=$?
	eq "$1: ends well" $r 0
	eq "$1: nothing is mounted" "$(cat "$R/mounted" 2>/dev/null)" ''
	no "$1: nothing is created" [ -e "$R/mkvol" ]
}
fresh part; sed -i '/"log"/d' "$R/mtd"; none "no log partition"
fresh ro; echo 0x0 > "$R/sys/mtd/mtd7/flags"; none "read-only"; no "read-only: not attached" [ -e "$R/attaches" ]
fresh bad; : > "$R/noattach"; none "not UBI"
fresh other; echo data > "$R/vol"; none "another volume"
fresh off; : > "$R/uci-off"; none "turned off"
fresh mnt; stock; : > "$R/nomount"; none "can't be mounted"; yes "can't be mounted: nothing is deleted" [ -e "$R/m/messages" ]

# a blank partition gets stock's volume
fresh blank; rm "$R/vol"; start; until_ has ': one' "$R/m/openwrt/messages"; stop
eq "blank: stock's volume is made" "$(cat "$R/mkvol")" '/dev/ubi1 -N logs -m'

# the default folder is a real path: /proc/mounts never names one through /var, a link
no "the folder isn't under a link" grep -q '^MNT=.*:-/var/' "$SCRIPT"

# ---- not before the boot is healthy, or given up
fresh wait; stock; rm "$R/tmp/g2425g-boot-healthy"; start; sleep 0.5
yes "not healthy yet: stock's logs stay" [ -e "$R/m/messages" ]
no "not healthy yet: not attached" [ -e "$R/attaches" ]
kill -9 "$P" 2>/dev/null; wait "$P" 2>/dev/null
rm "$R/tmp/g2425g-boot-healthy" 2>/dev/null; : > "$R/tmp/g2425g-bootcount-gave-up"
start; yes "given up: the log is kept" until_ has ': one' "$R/m/openwrt/messages"; stop

# ---- uci-defaults: once per set of settings
D=$T/d; mkdir -p "$D/bin"
printf '#!/bin/sh\n[ "$1" = -q ] && { cat "$D/mark" 2>/dev/null; exit 0; }\n[ "$1" = set ] && echo 1 > "$D/mark"\nexit 0\n' > "$D/bin/uci"; chmod 755 "$D/bin/uci"; export D
sed "s#/etc/g2425g-logs-clear#$D/clear#" "$DEFAULTS" > "$D/s"
PATH="$D/bin:$PATH" sh "$D/s"; yes "new settings: the store is emptied" [ -e "$D/clear" ]
rm -f "$D/clear"; PATH="$D/bin:$PATH" sh "$D/s"; no "kept settings: it stays" [ -e "$D/clear" ]

echo "kept-logs: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
