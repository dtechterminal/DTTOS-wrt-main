#!/bin/sh
# Host test of configs/files/etc/hotplug.d/iface/24-g2425g-lan-first: the
# Internet comes from a router with the same network as the LAN. Real routes of
# the kernel in network namespaces of its own (no root): nothing of this
# computer's network is touched. Skipped where namespaces are not allowed.
#   tools/test/lan-first/test.sh
# jsonfilter is a stand-in (python3) for the few forms the script uses.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
if [ "${1:-}" != inside ]; then
	unshare -Urnmpf --mount-proc true 2>/dev/null || { echo "SKIP: no namespaces here"; exit 0; }
	T=$(mktemp -d "${TMPDIR:-/tmp}/lan-first.XXXXXX"); trap 'rm -rf "$T"' EXIT
	unshare -Urnmpf --mount-proc sh "$HERE/test.sh" inside "$T"
	exit $?
fi
T=$2; export T
mkdir "$T/bin"
cat >"$T/bin/jsonfilter" <<'E'
#!/usr/bin/python3 -I
import json, re, sys
cur = [json.load(sys.stdin)]
for m in re.finditer(r"""\.([a-z0-9_]+)|\[@\.([a-z]+)=("[^"]*"|true)\]|\[["']([^"']+)["']\]|\[(\*|\d+)\]""", sys.argv[2][1:]):
    key, k, v, q, n = m.groups(); out = []
    for c in cur:
        if key or q: out += [c[key or q]] if isinstance(c, dict) and (key or q) in c else []
        elif k: out += [e for e in c if e.get(k) == json.loads(v)]
        elif n == '*': out += c
        else: out += c[int(n):int(n) + 1]
    cur = out
for c in cur: print(c)
sys.exit(not cur)
E
printf '#!/bin/sh\necho "$*" >>"$T/log"\n' >"$T/bin/logger"; chmod +x "$T/bin/"*
PATH=$T/bin:$PATH; export PATH LAN_FIRST_DUMP="$T/dump"
PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "PASS $1"; else FAIL=$((FAIL + 1)); echo "FAIL $1 (got '$2', want '$3')"; fi; }

# pc(192.168.1.10) -- br-lan ROUTER wan0 -- the other router (and DNS, and 192.0.2.1 behind it)
unshare -n sleep 100 & PC=$!; unshare -n sleep 100 & UP=$!; sleep 0.3
trap 'kill $PC $UP' EXIT
in_() { p=$1; shift; nsenter -n -t "$p" "$@"; }
ip link set lo up
ip link add br-lan type veth peer name pc0; ip link set pc0 netns $PC
ip link add wan0 type veth peer name up0; ip link set up0 netns $UP
in_ $PC ip addr add 192.168.1.10/24 dev pc0; in_ $PC ip link set pc0 up
in_ $UP ip link set lo up; in_ $UP ip link set up0 up; in_ $UP ip addr add 192.0.2.1/32 dev lo
ip link set br-lan up; ip link set wan0 up

# start OTHER-ROUTER WAN-ADDRESS DNS first|last METRIC: the routes as netifd leaves them, the LAN's first or last
start() {
	ip addr flush dev br-lan; ip addr flush dev wan0; ip route flush table main; : >"$T/log"
	in_ $UP ip addr flush dev up0; in_ $UP ip addr add "$1/24" dev up0; in_ $UP ip addr add "$3/24" dev up0 2>/dev/null
	[ "$4" = last ] || ip addr add 192.168.1.254/24 dev br-lan
	ip addr add "$2/24" dev wan0 $([ -z "${5:-}" ] || echo noprefixroute)
	[ -z "${5:-}" ] || ip route add "${2%.*}.0/24" dev wan0 src "$2" metric "$5"
	[ "$4" = first ] || ip addr add 192.168.1.254/24 dev br-lan
	ip route add default via "$1" dev wan0 ${5:+metric $5}
	cat >"$T/dump" <<-E
	{"interface":[{"interface":"lan","up":true,"l3_device":"br-lan","ipv4-address":[{"address":"192.168.1.254","mask":24}]},
	{"interface":"loopback","up":true,"l3_device":"lo","ipv4-address":[{"address":"127.0.0.1","mask":8}]},
	{"interface":"wan6","up":true,"l3_device":"wan0","ipv4-address":[],"dns-server":["2001:db8::1"]},
	{"interface":"wan","up":true,"l3_device":"wan0","ipv4-address":[{"address":"$2","mask":24}],"route":[{"target":"0.0.0.0","mask":0,"nexthop":"$1"}],"dns-server":["$3","198.51.100.1"]}]}
	E
}
run() { ACTION=${1:-ifup} sh "$TOP/configs/files/etc/hotplug.d/iface/24-g2425g-lan-first"; }
ok() { ping -c 1 -W 1 "$@" >/dev/null 2>&1 && echo yes || echo no; }
# the PC reaches the router; the router reaches the Internet and the DNS server
state() { ip neigh flush all 2>/dev/null; echo "$(in_ $PC ping -c 1 -W 1 192.168.1.254 >/dev/null 2>&1 && echo yes || echo no)-$(ok 192.0.2.1)-$(ok "$1")"; }

start 192.168.1.1 192.168.1.50 192.168.1.2 last
eq "without it: the WAN's route wins, the LAN is cut off" "$(state 192.168.1.2)" no-yes-yes
run; eq "with it: LAN, Internet and DNS" "$(state 192.168.1.2)" yes-yes-yes
eq "says so once" "$(wc -l <"$T/log" | tr -d ' ')" 1
r=$(ip route | sort); run ifupdate; eq "again: nothing changes" "$(ip route | sort | cksum)-$(wc -l <"$T/log" | tr -d ' ')" "$(echo "$r" | cksum)-1"
start 192.168.1.1 192.168.1.50 192.168.1.2 first
eq "without it, LAN first: no DNS" "$(state 192.168.1.2)" yes-yes-no
run; eq "with it" "$(state 192.168.1.2)" yes-yes-yes
# the LAN comes up anew behind it (a setting changed)
ip addr del 192.168.1.254/24 dev br-lan; ip addr add 192.168.1.254/24 dev br-lan; run
eq "after a reload of the LAN" "$(state 192.168.1.2)" yes-yes-yes
ip addr del 192.168.1.50/24 dev wan0; eq "a new WAN address leaves no routes behind" "$(ip route | grep -c wan0)" 0
start 192.168.1.1 192.168.1.50 192.168.1.1 last 20
run; eq "a WAN with a metric of its own (several WANs)" "$(state 192.168.1.1)-$(ip route | grep -c 'wan0.* metric 4096')-$(ip route | grep -c '/24.*metric 20')" yes-yes-yes-1-0
start 192.168.1.254 192.168.1.50 192.168.1.254 last
run; eq "the other router has our address: reachable, no Internet, and the log says it" "$(in_ $PC ping -c 1 -W 1 192.168.1.254 >/dev/null 2>&1 && echo yes)-$(grep -c 'no Internet until' "$T/log")" yes-2
start 192.168.77.1 192.168.77.50 192.168.77.1 last
r=$(ip route | sort); run; eq "another network: untouched" "$(ip route | sort)" "$r"
start 192.168.1.1 192.168.1.50 192.168.1.1 last; r=$(ip route | sort); run ifdown; eq "not on ifdown" "$(ip route | sort)" "$r"

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
