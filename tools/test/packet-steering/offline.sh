#!/bin/sh
# offline.sh: run the G-2425G packet-steering hook on the host with stub
# uci, ethtool and sysfs, and check the RX interrupt moderation override.
#
#   sh tools/test/packet-steering/offline.sh
#
# The driver default (econet_eth rx_coal_usecs=180 / rx_coal_frames=64) is
# set at the preinit insmod, so the hook runs ethtool only when
# network.@globals[0].rx_coal_usecs or rx_coal_frames is set; 0 usecs turns
# moderation off with rx-frames 1.
. "$(dirname "$0")/../apart.sh"
here=$(cd "$(dirname "$0")" && pwd)
HOOK=${1:-$here/../../../configs/files/usr/libexec/platform/packet-steering.sh}
T=$(mktemp -d) || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/sys"

# Stubs: uci answers from $T/uci (key=value lines), ethtool logs its
# arguments, packet-steering.uc and taskset do nothing.
cat > "$T/bin/uci" <<'STUB'
#!/bin/sh
[ "$1" = -q ] && shift
[ "$1" = get ] || exit 1
v=$(awk -v k="$2=" 'index($0, k) == 1 { print substr($0, length(k) + 1) }' "$UCI_DB")
[ -n "$v" ] || exit 1
echo "$v"
STUB
cat > "$T/bin/ethtool" <<'STUB'
#!/bin/sh
echo "$*" >> "$ETHTOOL_LOG"
STUB
printf '#!/bin/sh\nexit 0\n' > "$T/bin/packet-steering.uc"
chmod +x "$T/bin/uci" "$T/bin/ethtool" "$T/bin/packet-steering.uc"

sed -e "s|/usr/libexec/network/packet-steering.uc|$T/bin/packet-steering.uc|" \
    -e "s|/sys/module/econet_eth/parameters/rx_coal_usecs|$T/sys/rx_coal_usecs|" \
    -e "s|/sys/bus/cpu/devices/cpu3|$T/sys/no-cpu3|" \
    "$HOOK" > "$T/hook.sh"

fail=0
t() {	# NAME SYSFS(0/1) UCI-LINES EXPECTED-ETHTOOL-ARGS
	printf "$3" > "$T/uci"
	: > "$T/ethtool.log"
	if [ "$2" = 1 ]; then : > "$T/sys/rx_coal_usecs"; else rm -f "$T/sys/rx_coal_usecs"; fi
	PATH="$T/bin:$PATH" UCI_DB="$T/uci" ETHTOOL_LOG="$T/ethtool.log" \
		sh "$T/hook.sh" 1; rc=$?
	got=$(cat "$T/ethtool.log")
	if [ "$rc" = 0 ] && [ "$got" = "$4" ]; then r=PASS; else r=FAIL; fail=1; fi
	echo "$r $1: rc=$rc ethtool='$got' (want '$4')"
}

t no-override        1 ""                                                           ""
t usecs-and-frames   1 "network.@globals[0].rx_coal_usecs=100\nnetwork.@globals[0].rx_coal_frames=32\n" "-C eth0 rx-usecs 100 rx-frames 32"
t usecs-only         1 "network.@globals[0].rx_coal_usecs=100\n"                     "-C eth0 rx-usecs 100"
t frames-only        1 "network.@globals[0].rx_coal_frames=16\n"                     "-C eth0 rx-frames 16"
t off                1 "network.@globals[0].rx_coal_usecs=0\n"                       "-C eth0 rx-usecs 0 rx-frames 1"
t off-ignores-frames 1 "network.@globals[0].rx_coal_usecs=0\nnetwork.@globals[0].rx_coal_frames=64\n" "-C eth0 rx-usecs 0 rx-frames 1"
t not-a-number       1 "network.@globals[0].rx_coal_usecs=1;reboot\n"                ""
t driver-not-loaded  0 "network.@globals[0].rx_coal_usecs=100\n"                     ""
exit $fail
