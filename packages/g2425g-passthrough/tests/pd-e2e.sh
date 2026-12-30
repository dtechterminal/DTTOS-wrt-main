#!/bin/sh
# pt-pd.uc against the real odhcp6c, in network namespaces of its own
# (unshare -Urn: no root, and nothing reaches the host's network).
#   pd-e2e.sh <ucode home (UCODE_HOST)> <pt-pd.uc>
# odhcp6c: $ODHCP6C, or built here from the OpenWrt tree of UCODE_HOST.
# Skipped, with a message, when neither or no user namespaces are there.
# The timers are 3 and 5 s instead of 60 and 90.
U=$1 PD=$2
D=${PD_E2E_DIR:-}

if [ -z "$D" ]; then
	D=$(mktemp -d)
	trap 'rm -rf "$D"' EXIT
	unshare -Urn true 2>/dev/null || { echo "pd-e2e: SKIPPED (no user namespaces)"; exit 0; }
	if [ -z "$ODHCP6C" ]; then
		B=$U/../../build_dir
		src=$(ls -d "$B"/target-*/odhcp6c-*/src 2>/dev/null | head -n 1)
		ubox=$(ls -d "$B"/hostpkg/libubox-* 2>/dev/null | head -n 1)
		[ -n "$src" ] && [ -n "$ubox" ] && command -v gcc >/dev/null ||
			{ echo "pd-e2e: SKIPPED (set ODHCP6C, or UCODE_HOST in a tree with odhcp6c built)"; exit 0; }
		mkdir "$D/inc" && ln -s "$ubox" "$D/inc/libubox"
		gcc -std=gnu11 -D_GNU_SOURCE -O1 -I"$D/inc" "$src/config.c" "$src/dhcpv6.c" "$src/odhcp6c.c" "$src/ra.c" \
			"$src/script.c" "$ubox/md5.c" -o "$D/odhcp6c" -lresolv 2>"$D/gcc.log" || { cat "$D/gcc.log"; exit 1; }
		ODHCP6C=$D/odhcp6c
	fi
	export PD_E2E_DIR="$D" ODHCP6C
	unshare -Urnpf --mount-proc sh "$0" "$U" "$PD"
	exit $?
fi

# ---- inside the namespaces ----
P1=2001:db8:1:2::/64 P2=2001:db8:1:3::/64 T=6051
fail=0
# the devices of this network namespace, not of the host
mount -t sysfs sys /sys || { echo "pd-e2e: SKIPPED (no sysfs mount)"; exit 0; }
export LD_LIBRARY_PATH="$U/lib"
ok() { echo "  ok   $*"; }
bad() { echo "  FAIL $*"; fail=1; }
# within SECONDS NAME COMMAND...: the command succeeds in time
within() {
	local n=$(($1 * 5)) name=$2 i=0
	shift 2
	while [ "$i" -lt "$n" ]; do
		"$@" >/dev/null 2>&1 && { ok "$name ($((i / 5)) s)"; return 0; }
		i=$((i + 1))
		sleep 0.2
	done
	bad "$name"
	return 1
}
state() {	# state PREFIX-JSON OLD-JSON [UP]
	printf '{"up":%s,"prefix":%s,"preferred":3000,"valid":6000,"at":%s,"old":%s,"dns":["2001:db8::53"]}\n' \
		"${3:-true}" "$1" "$(cut -d. -f1 /proc/uptime)" "$2" >"$D/state.new"
	mv "$D/state.new" "$D/state.json"
}
route_is() { ip -6 route show table $T 2>/dev/null | grep -q "^$1 via fe80::[0-9a-f:]* dev srv"; }
no_route() { ! ip -6 route show table $T 2>/dev/null | grep -q via; }
# the last prefixes the client was given, without the ended ones (lifetime 0)
client_has() { [ "$(tail -n 1 "$D/client.log" 2>/dev/null | cut -d' ' -f2- | tr ' ' '\n' | grep -v ',0,0,' | cut -d, -f1 | grep . | sort -u | tr '\n' ' ')" = "$1 " ]; }
renewed_after() { [ "$(sed -n 's/.*"renewed": \([0-9]*\).*/\1/p' "$D/pd.json")" -gt "$1" ]; }
free_again() { grep -q '"prefix": null' "$D/pd.json"; }
up() { cut -d. -f1 /proc/uptime; }
# started directly, not through a function: $! must be the program itself
serve() { "$U/bin/ucode" -L "$U/lib/ucode" "$PD" -i srv -s "$D/state.json" -t $T -1 3 -2 5 2>>"$D/server.log" & server=$!; }
inclient() { nsenter -t "$cns" -n "$@"; }
veth() {
	ip link add srv type veth peer name cli
	ip link set cli netns "$cns"
	sysctl -qw net.ipv6.conf.srv.accept_dad=0
	inclient sysctl -qw net.ipv6.conf.cli.accept_dad=0
	ip link set srv up
	inclient ip link set cli up
}
client() { nsenter -t "$cns" -n "$ODHCP6C" -e -s "$D/script" -N try -P 64 -t 2 "$@" cli 2>>"$D/client.err" & client=$!; }

cat >"$D/script" <<'EOS'
#!/bin/sh
echo "$2 $PREFIXES" >>"${0%/*}/client.log"
EOS
chmod +x "$D/script"
: >"$D/client.log"
unshare -n sleep 300 &
cns=$!
sleep 0.3
ip link set lo up
inclient ip link set lo up
inclient sysctl -qw net.ipv6.conf.all.forwarding=1
veth
state "\"$P1\"" '[]'
serve
client
within 12 'first lease' client_has "$P1"
within 2 'route to the client' route_is "$P1"
# the route works: an address of the prefix behind the client answers
ip -6 rule add to 2001:db8:1::/48 lookup $T
ip -6 addr add 2001:db8:ffff::1/128 dev lo
inclient ip -6 addr add 2001:db8:1:2::1/128 dev lo
inclient ip -6 route add default via "$(ip -6 addr show dev srv scope link | sed -n 's/.*inet6 \([^/]*\).*/\1/p')" dev cli
within 3 'traffic to the prefix' ping -6 -c 1 -W 1 -I 2001:db8:ffff::1 2001:db8:1:2::1
n=$(up)
within 6 'renewal' renewed_after "$n"

# garbage at the port, from the client's side
cat >"$D/junk.uc" <<'EOS'
import * as s from 'socket';
let k = s.create(s.AF_INET6, s.SOCK_DGRAM);
for (let i = 0; i < 400; i++) {
	let b = chr(i % 14);
	for (let j = 0; j < i; j++) b += chr((i * 7 + j * j * 31) & 255);
	k.send(b, 0, { family: s.AF_INET6, address: 'ff02::1:2', port: 547, interface: 'cli' });
}
EOS
inclient env LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" "$D/junk.uc"
n=$(up)
within 8 'renewal after 400 junk packets' renewed_after "$n"

state "\"$P2\"" "[\"$P1\"]"
within 8 'new prefix at the client, the old one gone' client_has "$P2"
within 2 'route to the new prefix' route_is "$P2"
client_forgot() { ! tail -n 1 "$D/client.log" | grep -q "$1"; }
within 15 'the old prefix is not mentioned any more' client_forgot "$P1"
route_is "$P1" && bad 'the old route is still there' || ok 'old route gone'

kill -9 $server; wait $server 2>/dev/null
kill -0 $server 2>/dev/null && bad 'the server is still running'
n=$(up)
sleep 1
serve
within 8 'renewal after a server restart' renewed_after "$n"
client_has "$P2" && route_is "$P2" && ok 'same prefix and route after it' || bad 'prefix or route lost by the restart'

state null '[]' false
within 3 'session down: no route' no_route
sleep 6
client_has "$P2" && ok 'session down: the client keeps its prefix' || bad 'session down: the client lost its prefix'
state "\"$P2\"" '[]'
within 3 'session back: route' route_is "$P2"

kill -TERM $client; wait $client 2>/dev/null
within 5 'release' free_again
within 2 'release: no route' no_route

# the device goes and comes back
ip link del srv
sleep 1.5
veth
n=$(up)
client
within 15 'a new device: lease' renewed_after "$n"
within 2 'a new device: route' route_is "$P2"
kill -0 $server 2>/dev/null && ok 'the server is still the same one' || bad 'the server died'
kill $client $server $cns 2>/dev/null
[ "$fail" = 0 ] || { echo '--- server'; tail -n 20 "$D/server.log"; echo '--- client'; tail -n 20 "$D/client.log" "$D/client.err"; }
exit $fail
