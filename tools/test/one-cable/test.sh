#!/bin/sh
# Host test of tools/test/true-counters/one-cable.sh: does it refuse the wrong
# router, take the sockets out of the LAN before the cable is in, measure right,
# and put all back by itself, but never with the cable in? The sockets and the cable
# are devices of a network of its own. This PC has no hardware NAT: that line of
# the result has to fail here, and does not count.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
S=$HERE/../true-counters/one-cable.sh
W=$(mktemp -d "${TMPDIR:-/tmp}/one-cable.XXXXXX")
[ -e /tmp/one-cable ] && { echo "FAIL /tmp/one-cable is there"; exit 1; }
if [ "${OC_IN:-}" != 1 ]; then
	unshare -Urnm true 2> /dev/null || { rm -rf "$W"; echo "SKIP: no namespaces here"; exit 0; }
	OC_IN=1; export OC_IN
	rm -rf "$W"
	exec unshare -Urnm sh "$0"
fi
trap 'rm -rf "$W"' EXIT
mount -t tmpfs none /tmp 2>/dev/null; mount -t tmpfs none /run; mount -t sysfs none /sys 2>/dev/null
W=/tmp/w; mkdir -p $W/bin $W/r/tmp/sysinfo $W/r/sys/module/econet_eth/parameters
bad=0
ok() { if [ "$1" = 0 ]; then echo "PASS $2"; else echo "FAIL $2"; bad=1; fi; }
has() { echo "$out" | grep -q -- "$1"; ok $? "$2"; }

# the server of the router: as much of uhttpd as the test uses
cat > $W/bin/uhttpd <<'P'
#!/usr/bin/env python3
import http.server, os, sys
a = sys.argv; root = a[a.index('-h') + 1]; ip, port = a[a.index('-p') + 1].split(':')
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *x): pass
    def do_GET(self):
        n = os.path.getsize(root + self.path.split('?')[0]); self.send_response(200); self.send_header('Content-Length', str(n)); self.end_headers()
        try:
            while n > 0: n -= self.wfile.write(bytes(min(n, 65536)))
        except OSError: pass
    def do_POST(self):
        while self.rfile.read(65536): pass
http.server.ThreadingHTTPServer.request_queue_size = 200
http.server.ThreadingHTTPServer((ip, int(port)), H).serve_forever()
P
chmod 755 $W/bin/uhttpd; PATH=$W/bin:$PATH
ONE_CABLE_ROOT=$W/r ONE_CABLE_FCS=0 ONE_CABLE_SECS=5 ONE_CABLE_FLOW=no; export PATH ONE_CABLE_ROOT ONE_CABLE_FCS ONE_CABLE_SECS ONE_CABLE_FLOW
one() { sh "$S" "$@" 2>&1; }

ip link add br-lan type bridge && ip link set br-lan up && echo 1 > /proc/sys/net/ipv4/ip_forward || { echo "skip: no network of its own here"; exit 0; }
ip link add cable type bridge; ip link set cable up
for p in lan3 lan4; do ip link add $p type veth peer name c$p; ip link set c$p master cable; ip link set $p master br-lan; ip link set $p up; done
# no offloads: packets on the wire as they are on a cable
for p in lan3 lan4 clan3 clan4; do ethtool -K $p tso off gso off gro off > /dev/null 2>&1; done
plug() { ip link set clan3 "$1"; ip link set clan4 "$1"; }
nft -f - <<'N' || { echo "skip: no nftables here"; exit 0; }
table inet fw4 {
	flowtable ft { hook ingress priority 0; devices = { lan3, lan4 }; }
	chain forward { type filter hook forward priority 0; policy drop; }
	chain srcnat { type nat hook postrouting priority 100; policy accept; }
}
N
before=$(nft list ruleset)
in_lan() { [ "$(basename "$(readlink /sys/class/net/lan3/master)")$(basename "$(readlink /sys/class/net/lan4/master)")" = br-lanbr-lan ]; }

echo nokia,g-2425g > $W/r/tmp/sysinfo/board_name; echo Y > $W/r/sys/module/econet_eth/parameters/en75_ppe
out=$(one start); has "not the H660GM-A" "another router: nothing is done"; in_lan; ok $? "and its sockets stay"
echo dasan,h660gm-a-airtel > $W/r/tmp/sysinfo/board_name
out=$(one start); has "does not have the new counters" "a firmware without the counters"
: > $W/r/sys/module/econet_eth/parameters/uncounted
plug up; sleep 1; out=$(one start); has "pull it first" "a cable that is in already"; in_lan; ok $? "nothing was touched"
plug down; sleep 1

out=$(one start); has "Now plug in the cable" "out of the LAN, then the cable"
! in_lan; ok $? "the sockets are out"
plug up; sleep 1
ip link set lan3 master br-lan; ip link set lan4 master br-lan; sleep 3
[ ! -e /sys/class/net/lan3/master ] && [ ! -e /sys/class/net/lan4/master ]; ok $? "somebody puts both back with the cable in: out again at once"
out=$(one run); echo "$out" | sed 's/^/     /'
[ "$(echo "$out" | grep -c '^  PASS')" = 20 ] && [ "$(echo "$out" | grep '^  FAIL' | grep -vc 'the hardware forwarded')" = 0 ]; ok $? "the counters of Linux itself are right, all but the hardware"
has "^3 FAILED" "and a PC has no hardware NAT: that is seen"
echo lan3.77 > $W/r/sys/module/econet_eth/parameters/uncounted
# a kernel without patch 0097: its flow table goes past the VLANs' counters
ONE_CABLE_FLOW=yes ONE_CABLE_SECS=4
out=$(one run); rc=$?; has "FAIL no VLAN is named" "a VLAN that the router cannot count is a failure"
has "FAIL received: as many packets" "counters that miss what the flow table forwards are a failure"
[ $rc != 0 ]; ok $? "and the script ends with one"

out=$(one back); has "Now pull the cable" "the way back"
sleep 6; ! in_lan; ok $? "with the cable in the sockets stay out"
[ "$(nft list ruleset)" = "$before" ] && [ ! -e /sys/class/net/lan3.77 ] && [ -z "$(ip netns list)" ]; ok $? "the rules, devices and name spaces are gone"
plug down; sleep 7; in_lan; ok $? "without it they go back"
[ ! -d /tmp/one-cable ]; ok $? "nothing is left"

ONE_CABLE_WAIT=5; export ONE_CABLE_WAIT
one start > /dev/null; sleep 13; in_lan; ok $? "nobody says back: it goes back by itself"
[ $bad = 0 ] && echo "one-cable: all passed"
exit $bad
