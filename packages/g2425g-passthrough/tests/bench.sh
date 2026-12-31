#!/bin/sh
# The real g2425g-passthrough command, dnsmasq and kernel in network
# namespaces, without root:
#
#   isp ---- (GRE as the PPP link) ---- this router ---- lan1.100 ---- behind
#
# There is no PPPoE server: netifd's answers are written by hand, and a GRE
# tunnel stands in for the PPP interface (point to point, no ARP). Not covered
# here: pppd, netifd, flow offload, the conntrack flush (an OpenWrt kernel
# patch; what would be written is checked), procd (a small stand-in).
# Needs: UCODE, MODS, HOSTLIB (tests/run.sh sets them).
unset LD_LIBRARY_PATH
if [ -z "$PT_BENCH_INSIDE" ]; then
	for c in unshare ip dnsmasq python3 ping nft; do
		command -v $c >/dev/null || { echo "bench: SKIPPED (no $c)"; exit 0; }
	done
	unshare -Urnmpf --mount-proc sh -c 'mount -t tmpfs none /run && ip link add name probe0 type gre local 127.0.0.1 remote 127.0.0.2' 2>/dev/null ||
		{ echo "bench: SKIPPED (no unprivileged namespaces with GRE here)"; exit 0; }
	PT_BENCH_INSIDE=1 PT_BENCH_DIR=$(cd "$(dirname "$0")" && pwd) exec unshare -Urnmpf --mount-proc sh "$0"
fi
here=$PT_BENCH_DIR
set -e
mount -t tmpfs none /run
# this namespace's interfaces, not the host's
mount -t sysfs none /sys
mkdir -p /run/w /run/root /run/netns /run/proc/net
[ -e /var/run/w ] || mount --bind /run /var/run
# the command, its init script and the tools it calls, over the host's
mkdir -p /run/o/bu /run/o/bw /run/o/eu/init.d /run/o/ew
sbin=$(readlink -f /usr/sbin)
cat > /run/o/bu/g2425g-passthrough <<X
#!/bin/sh
LD_LIBRARY_PATH=$HOSTLIB exec $UCODE -L $HOSTLIB/ucode -L $MODS $here/../files/g2425g-passthrough.uc "\$@"
X
printf '#!/bin/sh\nshift 2; echo "$*" >> /run/w/log\n' > /run/o/bu/logger
printf '#!/bin/sh\necho reload_config >> /run/w/log\n' > /run/o/bu/reload_config
# procd's part: an instance starts, stops or restarts when its line changes
# (--no-daemon: a one-user namespace cannot change to dnsmasq's user)
cat > /run/o/eu/init.d/g2425g-passthrough <<'X'
#!/bin/sh
g2425g-passthrough services > /run/w/want
for n in dhcp; do
	new=$(sed -n "s/^$n //p" /run/w/want)
	[ "$new" = "$(cat /run/w/$n.cmd 2>/dev/null)" ] && continue
	[ ! -s /run/w/$n.pid ] || { kill "$(cat /run/w/$n.pid)" 2>/dev/null; sleep 0.2; }
	echo "$new" > /run/w/$n.cmd
	: > /run/w/$n.pid
	[ -z "$new" ] || { $new --no-daemon </dev/null >>/run/w/$n.log 2>&1 & echo $! > /run/w/$n.pid; }
done
exit 0
X
chmod 755 /run/o/bu/* /run/o/eu/init.d/*
mount -t overlay overlay -o lowerdir="$sbin",upperdir=/run/o/bu,workdir=/run/o/bw,userxattr "$sbin"
mount -t overlay overlay -o lowerdir=/etc,upperdir=/run/o/eu,workdir=/run/o/ew,userxattr /etc
export PT_TEST_UCI=/run/w/uci.json PT_TEST_UBUS=/run/w/ubus.json PT_TEST_EVENTS=/run/w/events
cp "$here/fixture-uci.json" $PT_TEST_UCI; chmod 644 $PT_TEST_UCI

n=0 bad=0
ok() { if eval "$1" >/dev/null 2>&1; then n=$((n + 1)); else echo "FAIL: $2" >&2; bad=$((bad + 1)); fi; }
P=g2425g-passthrough
X1=192.0.2.77 X2=203.0.113.9 HOST=198.51.100.80 P1=2001:db8:1:2 P2=2001:db8:9:9 HOST6=2001:db8:ffff::80

# --- the three machines
ip link set lo up
ip netns add isp; ip netns add behind
ip link add wire0 mtu 1600 type veth peer name wire1 mtu 1600; ip link set wire1 netns isp
ip link add lan1 type veth peer name eth6; ip link set eth6 netns behind
ip addr add 10.9.9.1/30 dev wire0; ip link set wire0 up; ip link set lan1 up
ip link add link lan1 name lan1.100 type vlan id 100
isp() { ip netns exec isp "$@"; }
behind() { ip netns exec behind "$@"; }
isp ip addr add 10.9.9.2/30 dev wire1; isp ip link set wire1 up; isp ip link set lo up
isp ip link add ppp type gre local 10.9.9.2 remote 10.9.9.1; isp ip link set ppp mtu 1492 up
isp ip addr add $HOST/32 dev lo; isp ip addr add 192.0.2.200/32 dev lo; isp ip -6 addr add $HOST6/128 dev lo nodad
isp sysctl -qw net.ipv4.ip_forward=1
behind ip link set lo up; behind ip link set eth6 up
behind ip link add link eth6 name eth6.100 type vlan id 100; behind ip link set eth6.100 up
sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1
# this router's own way out, which the passthrough must never use
ip link add br-lan type dummy; ip link set br-lan up; ip addr add 192.168.1.1/24 dev br-lan; ip route add default via 192.168.1.254

ppp_up() { # X: as pppd does it, address on the interface
	ip link add pppoept-wan type gre local 10.9.9.1 remote 10.9.9.2
	ip link set pppoept-wan mtu 1492 up
	ip addr add "$1" peer 198.51.100.1 dev pppoept-wan
	isp ip route replace "$1"/32 dev ppp
}
ppp_down() { ip link del pppoept-wan; }
state() { # X SESSION PREFIX ("" for none)
	python3 -I - "$@" > $PT_TEST_UBUS.new <<'X'
import json, sys
x, ses, p = sys.argv[1:4]
r = {"network.interface.wan status": {"up": bool(x), "l3_device": "pppoept-wan", "data": {"pt_x": x, "pt_dns1": "198.51.100.53", "pt_session": ses}} if x else {"up": False}}
if p:
    r["network.interface.wan_6 status"] = {"up": True, "ipv6-prefix": [{"address": p + "::", "mask": 64, "preferred": 3600, "valid": 7200}]}
print(json.dumps(r))
X
	mv $PT_TEST_UBUS.new $PT_TEST_UBUS
}
# DHCP client of the router behind: prints address mask gateway mtu dns, or
# "nak" / "none"; and an ARP probe, as such routers do before they use one
cat > /run/w/client.py <<'X'
import os, random, socket, struct, sys, time
what, dev = sys.argv[1:3]
s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0003)); s.bind((dev, 0))
mac = open(f'/sys/class/net/{dev}/address').read().strip() if False else None
mac = s.getsockname()[4]
def wait(f, t):
    end = time.time() + t
    while time.time() < end:
        s.settimeout(max(0.01, end - time.time()))
        try: r = f(s.recv(2000))
        except TimeoutError: break
        if r is not None: return r
if what == 'arp':        # who answers for an address, asked from 0.0.0.0
    ip = socket.inet_aton(sys.argv[3])
    s.send(b'\xff' * 6 + mac + b'\x08\x06' + struct.pack('!HHBBH', 1, 0x800, 6, 4, 1) + mac + b'\0' * 4 + b'\0' * 6 + ip)
    r = wait(lambda p: p[22:28].hex(':') if p[12:14] == b'\x08\x06' and p[20:22] == b'\0\2' and p[28:32] == ip else None, 1.5)
    print(r or 'none'); sys.exit()
xid = random.randbytes(4)
def send(t, opts, ciaddr='0.0.0.0'):
    b = struct.pack('!BBBB4sHH4s4s4s4s16s64s128s', 1, 1, 6, 0, xid, 0, 0x8000, socket.inet_aton(ciaddr), b'', b'', b'', mac, b'', b'')
    b += b'\x63\x82\x53\x63' + bytes([53, 1, t]) + opts + bytes([55, 5, 1, 3, 6, 26, 51, 255])
    u = struct.pack('!HHHH', 68, 67, 8 + len(b), 0) + b
    h = struct.pack('!BBHHHBBH4s4s', 0x45, 0, 20 + len(u), 0, 0, 64, 17, 0, b'\0' * 4, b'\xff' * 4)
    c = sum(struct.unpack('!10H', h)); c = ~((c & 0xffff) + (c >> 16)) & 0xffff
    s.send(b'\xff' * 6 + mac + b'\x08\0' + h[:10] + struct.pack('!H', c) + h[12:] + u)
def got(p):
    if p[12:14] != b'\x08\0' or p[23] != 17 or p[36:38] != b'\0\x44' or p[46:50] != xid: return
    o, i = {}, 42 + 240
    while i < len(p) and p[i] != 255:
        if p[i] == 0: i += 1; continue
        o[p[i]] = p[i + 2:i + 2 + p[i + 1]]; i += 2 + p[i + 1]
    return o[53][0], socket.inet_ntoa(p[58:62]), o
ip4 = socket.inet_ntoa
if what == 'dhcp':
    send(1, b''); r = wait(got, 4)
    if not r: print('none'); sys.exit()
    send(3, b'\x32\4' + socket.inet_aton(r[1]) + b'\x36\4' + r[2][54])
else:                    # renew an address held before
    send(3, b'\x32\4' + socket.inet_aton(sys.argv[3]))
r = wait(got, 4)
if not r: print('none')
elif r[0] == 6: print('nak')
else: print(r[1], ip4(r[2][1]), ip4(r[2][3]), struct.unpack('!H', r[2][26])[0], ip4(r[2][6][:4]), struct.unpack('!I', r[2][51])[0])
X
client() { behind python3 -I /run/w/client.py "$@"; }
take() { # X G: use the lease
	behind ip -4 addr flush dev eth6.100; behind ip addr add "$1/24" dev eth6.100; behind ip route replace default via "$2"
}
rules() { ip -4 rule show | grep -c 'lookup 6051' || :; }
pings() { behind ping -c1 -W1 "$@"; }

# another dnsmasq, as this router's own is started (its default,
# bind-dynamic). It comes and goes: the private one must not care
main_dhcp() {
	[ -z "$mainpid" ] || { kill $mainpid; wait $mainpid 2>/dev/null || :; }
	dnsmasq --no-daemon --conf-file=/dev/null --bind-dynamic --except-interface=lan1.100 --no-resolv --no-hosts --pid-file= \
		--dhcp-leasefile=/run/w/main.leases --dhcp-range=192.168.1.100,192.168.1.150,12h </dev/null >>/run/w/main.log 2>&1 &
	mainpid=$!
	sleep 0.3
}
main_dhcp

# --- on, before the session
# the port comes out of a bridge
ip link set lan1.100 up; sysctl -qw net.ipv6.conf.lan1/100.disable_ipv6=1
ok '[ "$($P trial 5)" = "{ \"ok\": true }" ]' "trial: on, with bridge mode's ports"
ok 'grep -q reload_config /run/w/log && [ -s /run/g2425g-passthrough/trial ]' "trial: settings loaded, the clock runs"
events='config.change cortex-multiwan config.change dhcp config.change firewall config.change network '
ok '[ "$(sort -u /run/w/events | tr "\n" " ")" = "$events" ]' "trial: network, firewall and dhcp are told to reload"
state "" "" ""
$P hotplug ifup ptlan
ok '[ "$(rules)" = 0 ] && [ ! -s /run/w/dhcp.pid ]' "no session: nothing is set up"

# --- the session comes up
ppp_up $X1; state $X1 10 ""
$P hotplug ifup wan
sleep 0.3
ok '[ "$(rules)" = 5 ]' "five IPv4 rules"
ok '! ip -4 -o addr show | grep -q "$X1"' "this router has the address on no interface"
ok 'ip -4 -o addr show dev lan1.100 | grep -q "192.0.2.1/32"' "the gateway, as a /32"
lease=$(client dhcp eth6.100)
ok '[ "$lease" = "$X1 255.255.255.0 192.0.2.1 1492 198.51.100.53 120" ]' "dnsmasq serves the range with the gateway as a /32 (got: $lease)"
ok 'ip -6 -o addr show dev lan1.100 scope link | grep -q fe80' "IPv6 is on again on the port"
main_dhcp; main_dhcp
ok 'kill -0 $mainpid && [ "$(client dhcp eth6.100)" = "$lease" ]' "this router's own dnsmasq restarts next to it: the lease is still given"
ok '[ "$(client arp eth6.100 $X1)" = none ]' "nobody answers ARP for the address itself"
{ $P status; g2425g-passthrough services; ip -4 addr; ps ax | grep "[d]nsmasq" || :; } > /run/w/debug 2>&1
take $X1 192.0.2.1
ok 'pings $HOST' "the router behind reaches the Internet"
ok 'pings 192.0.2.200' "and a host in the borrowed subnet (proxy ARP)"
ok 'pings 192.0.2.1' "and the gateway"
ok 'isp ping -c1 -W1 -I $HOST $X1' "the Internet reaches the router behind"
ok 'pings -M do -s 1464 $HOST' "1492 bytes pass"
ok 'pings -M do -s 1472 $HOST 2>&1 | grep -qi "mtu *= *1492"' "1500 bytes: too big, said by this router"
ok 'pings -n -M do -s 1472 192.0.2.200 2>&1 | grep -q "From 192.0.2.1 "' "with the gateway's address"
ok 'ip route get $X1 from 192.0.2.1 | grep -q "dev lan1.100"' "this router's own answers go to the port"

# fw4's MSS rules (mtu_fix on both zones), a server that announces 1460
nft -f - <<'X'
table inet t { chain f { type filter hook forward priority mangle;
	iifname { "pppoept-wan", "lan1.100" } tcp flags syn / syn,fin,rst tcp option maxseg size set rt mtu
	oifname { "pppoept-wan", "lan1.100" } tcp flags syn / syn,fin,rst tcp option maxseg size set rt mtu
}
}
X
isp ip route replace $X1/32 dev ppp advmss 1460
cat > /run/w/mss.py <<'X'
import socket, sys
s = socket.socket()
if sys.argv[1] == 'serve':
    s.bind((sys.argv[2], 5001)); s.listen(1); c, _ = s.accept(); c.recv(1)
else:
    s.settimeout(3); s.connect((sys.argv[2], 5001)); print(s.getsockopt(6, 2)); s.send(b'x')
X
isp python3 -I /run/w/mss.py serve $HOST & sleep 0.3
# the big ping above left the path's MTU here, which would hide the answer
behind ip route flush cache
mss=$(behind python3 -I /run/w/mss.py ask $HOST || :)
ok '[ "${mss:-9999}" -le 1440 ] && [ "$mss" -ge 1400 ]' "MSS clamped for what the router behind sends, too (got: $mss, timestamps take 12)"

# --- IPv6
ip -6 addr flush dev lan1.100
$P hotplug ifup ptlan
ok 'ip -6 -o addr show dev lan1.100 scope link | grep -q fe80 && [ "$(rules)" = 5 ] && pings $HOST' "a port without a link-local address gets one, IPv4 stays"
state $X1 10 $P1
$P hotplug ifup wan_6
ll=$(behind ip -6 -o addr show dev eth6.100 scope link | sed -n 's/.*inet6 \([^/]*\).*/\1/p')
ok 'ip -6 route show table 6051 | grep -q "^unreachable $P1::/64"' "the prefix is refused until the prefix server routes it"
isp ip -6 route replace $P1::/64 dev ppp
ip -6 route replace $P1::/64 via "$ll" dev lan1.100 table 6051 # the prefix server's part
behind ip -6 addr add $P1::5/64 dev lo nodad
gll=$(ip -6 -o addr show dev lan1.100 scope link | sed -n 's/.*inet6 \([^/]*\).*/\1/p')
behind ip -6 route add default via "$gll" dev eth6.100
i=0; until behind ping -6 -c1 -W1 -I $P1::5 $HOST6 >/dev/null 2>&1 || [ $i = 5 ]; do i=$((i + 1)); done
ok 'behind ping -6 -c1 -W1 -I $P1::5 $HOST6' "IPv6 out"
ok 'isp ping -6 -c1 -W1 -I $HOST6 $P1::5' "IPv6 in"
cp /run/g2425g-passthrough/state.json /run/w/before
pid=$(cat /run/w/dhcp.pid)
$P hotplug ifupdate wan_6
ok '[ "$pid" = "$(cat /run/w/dhcp.pid)" ] && [ "$(rules)" = 5 ] && pings $HOST' "the same again changes nothing"
ok '[ "$($P status | python3 -I -c "import json,sys; d=json.load(sys.stdin); print(d[\"address\"], d[\"up\"], d[\"lease\"][\"address\"], d[\"prefix\"], d[\"trial_left\"] > 200)")" = "$X1 True $X1 $P1::/64 True" ]' "status"

# --- dropped, and back with a new address and prefix within the grace time
ln -s /proc/sys /run/proc/sys; : > /run/proc/net/nf_conntrack
ppp_down; state "" "" ""
PT_TEST_PROC=/run/proc $P hotplug ifdown wan
ok '[ "$(cat /run/proc/net/nf_conntrack)" = f ]' "dropped: all connections are ended at once"
ok '[ -s /run/w/dhcp.pid ] && kill -0 "$(cat /run/w/dhcp.pid)" && ! pings $HOST' "dropped: the lease stays, traffic waits"
ok '! ip route get $HOST from $X1 iif lan1.100 | grep -q br-lan' "dropped: never by this router's own way out"
ppp_up $X2; state $X2 20 $P2
$P hotplug ifup wan
sleep 0.3
ok '[ "$(rules)" = 5 ] && ! ip -4 -o addr show | grep -q "192.0.2.1/32"' "new address: no rule twice, the old gateway gone"
ok '! { ip -4 rule show; ip -6 rule show; ip -4 route show table 6051; ip -6 route show table 6051; } | grep -qE "$X1|$P1|192.0.2.1 "' "nothing of the old address and prefix is left, the prefix server's route neither"
ok '[ "$(client renew eth6.100 $X1)" = nak ]' "the old lease is refused"
lease=$(client dhcp eth6.100)
ok '[ "${lease%% *}" = $X2 ]' "the new one is given at once (got: $lease)"
take $X2 203.0.113.1
ok 'pings $HOST' "and works"
ok 'grep -q "\"old\": \[ \"$P1::/64\" \]" /run/g2425g-passthrough/state.json && ! ip -6 route show table 6051 | grep -q "unreachable $P1"' "the old prefix is taken back"

# --- gone for good: 15 s, not waited for but moved back
ppp_down; state "" "" ""
$P hotplug ifdown wan
sed -i 's/"lost4": [0-9]*/"lost4": 0/; s/"lost6": [0-9]*/"lost6": 0/' /run/g2425g-passthrough/state.json
$P apply; sleep 0.3
ok '[ ! -s /run/w/dhcp.pid ] && [ "$(client dhcp eth6.100)" = none ]' "gone: DHCP has stopped"
ok 'pings $HOST 2>&1 | grep -qi "unreachable"' "gone: traffic is refused, not swallowed"

# --- a step that fails halfway
ppp_up $X1; state $X1 30 ""
ip link del lan1.100
$P hotplug ifup wan
ok '[ "$(rules)" = 0 ] && [ ! -e /run/g2425g-passthrough/state.json ] && [ -z "$(ip -4 route show table 6051)" ] && grep -q "taking it down" /run/w/log' "a failing step takes everything back"
ip link add link lan1 name lan1.100 type vlan id 100
$P hotplug ifup wan; sleep 0.3
ok '[ "$(rules)" = 5 ]' "and the next event sets it up again"

# --- the conntrack flush
sysctl -qn net.ipv4.ip_forward >/dev/null
: > /run/proc/net/nf_conntrack
state $X1 31 ""
PT_TEST_PROC=/run/proc $P hotplug ifupdate wan
ok '[ "$(cat /run/proc/net/nf_conntrack)" = $X1 ]' "another session with the same address: its connections are ended"

# --- the end of a trial: a restart, then by hand
cp $PT_TEST_UCI /run/w/on.json
rm /run/g2425g-passthrough/trial
$P boot >/dev/null
same() { python3 -I -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])) != json.load(open(sys.argv[2])))' "$here/fixture-uci.json" $PT_TEST_UCI; }
ok 'same' "a restart in a trial: the settings from before"
cp /run/w/on.json $PT_TEST_UCI
echo 999999999 > /run/g2425g-passthrough/trial
ok '[ "$($P confirm)" = "{ \"ok\": true }" ] && [ "$($P boot)" = "{ \"ok\": true }" ] && ! same' "confirmed: a restart keeps it"
ok '[ "$($P trial 5)" = "{ \"error\": \"already\" }" ]' "no trial on top of it"
: > /run/w/events
ok '[ "$($P revert)" = "{ \"ok\": true }" ] && same' "revert: the settings from before"
# reload_config alone says nothing when its record is of these settings already
# (a trial, a restart, the same trial again)
ok '[ "$(sort -u /run/w/events | tr "\n" " ")" = "$events" ]' "revert: network, firewall and dhcp are told to reload"
ok '[ "$(rules)" = 0 ] && [ -z "$(ip -6 rule show | grep 6051)" ] && [ -z "$(ip -4 route show table 6051)" ] && ! ip -4 -o addr show dev lan1.100 | grep -q inet && [ "$(cat /sys/class/net/lan1.100/mtu)" = 1500 ] && [ ! -s /run/w/dhcp.pid ]' "revert: nothing is left in the kernel"
# a trial that runs out
$P trial 1 >/dev/null; echo 1 > /run/g2425g-passthrough/trial
$P trial-wait
i=0; until same || [ $i = 20 ]; do sleep 0.2; i=$((i + 1)); done
ok 'same' "a trial that runs out is undone"
ok '! grep -qE "doc-only-pass|user@example" /run/w/log' "no login in the log"

[ -z "$PT_BENCH_DEBUG" ] || cat /run/w/log /run/w/dhcp.log /run/w/debug 2>/dev/null
echo "bench: $n passed, $bad failed"
[ $bad = 0 ]
