#!/bin/sh
# The router's half of the test of the encrypted USB drive (notes/encrypted-usb-drives.md)
# and the USB port (notes/usb-port.md), for a drive that may be erased: copied to /tmp.
# It calls what the page calls, and waits for the end of each job.
#
#   usb.sh state                          the port, the drives and the last job, as the page gets them
#   usb.sh plain                          what is on the ordinary drive, before it is erased
#   usb.sh encrypt NAME ERASE             ERASES the only drive that is plugged in; the word ERASE is meant
#   usb.sh unlock | lock | auto-on | auto-off   the one encrypted drive
#   usb.sh change                         another password: the file PW.new, which takes the place of PW after it
#   usb.sh use internet|storage           another use of the port's one device (refused when it has none)
#   usb.sh speed [MB]                     write and read a file on the mounted drive, with its checksum
#   usb.sh leaks                          is the password in the log, in a process or in a file?
# The password is the content of the file PW (default /tmp/usb-pw), one for the test only. It
# stands on ubus' command line here; with the page it does not.
PW=${PW:-/tmp/usb-pw}
. /usr/share/libubox/jshn.sh
die() { echo "$*" >&2; exit 1; }
get() { ubus call cortex.crypt status | jsonfilter -e "$1"; }
free_kb() { sed -n 's/^MemAvailable: *\([0-9]*\).*/\1/p' /proc/meminfo; }
only() { [ "$(echo "$1" | grep -c .)" = 1 ] || die "not exactly one $2: '$1'"; }
add() { json_add_string "$1" "$2"; }
call() {	# call OBJECT METHOD: the arguments are in jshn; waits for the job
	local low now t state n=0 r
	r=$(ubus call "$1" "$2" "$(json_dump)"); echo "$r" | grep -q '"ok": true' || die "refused: $r"
	t=$(date +%s); low=$(free_kb); sleep 1
	while :; do
		state=$(ubus call "$1" status | jsonfilter -e '@.job.state'); now=$(free_kb); [ "$now" -ge "$low" ] || low=$now
		[ "$state" = done ] || [ "$state" = failed ] && break
		n=$((n + 1)); [ $n -lt 300 ] || die "no end after 5 minutes"; sleep 1
	done
	echo "$2: $state after $(($(date +%s) - t)) s, lowest free memory $low kB, $(ubus call "$1" status | jsonfilter -e '@.job.error')"
	[ "$state" = done ]
}
one() { U=$(get '@.drives[*].uuid'); only "$U" "encrypted drive"; json_init; add uuid "$U"; }
at() { M=$(get '@.drives[*].mount' | grep /); [ -n "$M" ] || M=$(sed -n 's|^/dev/sd[a-z0-9]* \(/mnt/[^ ]*\) .*|\1|p' /proc/mounts | head -n1); [ -n "$M" ] || die "no drive is mounted"; }
case $1 in
state) ubus call cortex.usb status; ubus call cortex.crypt status; grep /mnt /proc/mounts; lsmod | grep -E '^(dm_|crypto_hw)'; free | sed -n 2p ;;
plain) block info | grep /dev/sd; at; df -h "$M" | tail -n1; ls -la "$M" | head -n 20 ;;
encrypt)
	[ -n "$2" ] && [ "$3" = ERASE ] || die "encrypt NAME ERASE"
	D=$(get '@.disks[*].device'); only "$D" "drive that could be erased"; Z=$(get '@.disks[0].size')
	echo "erasing /dev/$D, $Z bytes"
	json_init; add device "$D"; json_add_double size "$Z"; add name "$2"; add password "$(cat "$PW")"; json_add_boolean auto 0
	call cortex.crypt encrypt && cryptdrive info "/dev/$D" ;;
unlock) one; add password "$(cat "$PW")"; json_add_boolean auto 0; call cortex.crypt unlock ;;
lock) one; call cortex.crypt lock; ls /dev/mapper 2>/dev/null ;;
auto-on) one; json_add_boolean on 1; add password "$(cat "$PW")"; call cortex.crypt auto; ls -la /etc/cortex-crypt ;;
auto-off) one; json_add_boolean on 0; call cortex.crypt auto; ls -la /etc/cortex-crypt 2>/dev/null ;;
change) one; add password "$(cat "$PW")"; add new "$(cat "$PW.new")"; call cortex.crypt password && mv "$PW.new" "$PW" ;;
use) I=$(ubus call cortex.usb status | jsonfilter -e '@.devices[*].id'); only "$I" device; json_init; add id "$I"; add use "$2"; call cortex.usb use ;;
speed)
	at; n=${2:-256}; f=$M/speed-test
	[ "$(df -m "$M" | awk 'END { print $4 }')" -gt $((n + 16)) ] || die "too little room"
	# 16 MB that do not compress, over and over: the router makes them once
	head -c 16777216 /dev/urandom > /tmp/speed-part
	s() { cut -d' ' -f1 /proc/uptime | tr -d .; }
	say() { echo "$1: $((n * 100 / ($3 - $2))) MB/s"; }
	a=$(s); i=0; while [ $i -lt $n ]; do cat /tmp/speed-part; i=$((i + 16)); done > "$f"; sync; say write "$a" "$(s)"
	sync; echo 3 > /proc/sys/vm/drop_caches; a=$(s); cat "$f" > /dev/null; say read "$a" "$(s)"
	echo 3 > /proc/sys/vm/drop_caches
	x=$(sha256sum < "$f"); y=$(i=0; while [ $i -lt $n ]; do cat /tmp/speed-part; i=$((i + 16)); done | sha256sum)
	rm -f "$f" /tmp/speed-part; [ "$x" = "$y" ] && echo "every byte is right" || die "WRONG DATA" ;;
leaks)
	p=$(cat "$PW"); for f in /proc/[0-9]*/cmdline; do grep -qF -- "$p" "$f" 2>/dev/null && echo "in $f"; done
	logread | grep -F -- "$p" && echo "in the log"
	grep -rlF -- "$p" /etc /var/run /tmp 2>/dev/null | grep -vx -e "$PW" -e "$0"; echo "nothing above but this: clean" ;;
*) die "see the head of this file" ;;
esac
