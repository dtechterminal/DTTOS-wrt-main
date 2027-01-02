#!/bin/sh
# On the router itself: are the counters of a VLAN true while the hardware
# forwards? One short cable from LAN 3 to LAN 4, no PC at it. lan4.77 (plays the
# Internet) and lan4.78 (plays a home) live in name spaces of their own. lan3.77
# and lan3.78 belong to the router, which does NAT between them:
#
#   t78 lan4.78 ==cable==> lan3.78 -- router, NAT, hardware -- lan3.77 ==cable==> lan4.77 t77
#
#   sh one-cable.sh check    only reads: is this the right router, is all there
#   sh one-cable.sh start    takes LAN 3 and LAN 4 out of the LAN. THEN plug in the cable
#   sh one-cable.sh run      waits for the cable and measures, about 2 minutes
#   sh one-cable.sh back     puts all back. THEN pull the cable
#   sh one-cable.sh state
#
# Order matters: with the cable in while both sockets are in the LAN, every
# broadcast goes round for ever and the LAN and its WiFi stand still. So the
# sockets go back only when the cable is out, and a guard looks every second.
# "back" comes by itself 30 minutes after "start". IF THE ROUTER RESTARTS
# WITH THE CABLE IN, PULL THE CABLE: after a start the sockets are in the LAN.
#
# Writes to RAM only: /tmp/one-cable, devices, rules of the running firewall. Do
# not save settings or reload the network or firewall meanwhile.
#
# What it shows: that the counters are right, that the hardware forwards, in both
# directions, with one and with 100 connections. What not: the full speed and the
# load of forwarding alone (the router also makes and takes the traffic), a
# fibre, WiFi devices, PPPoE.
set -u
WAIT=${ONE_CABLE_WAIT:-1800}
SECS=${ONE_CABLE_SECS:-15}
ROOT=${ONE_CABLE_ROOT:-}	# of the host test
FCS=${ONE_CABLE_FCS:-4}		# the switch counts the checksum, too
FLOW=${ONE_CABLE_FLOW:-yes}
D=/tmp/one-cable
A=lan3 B=lan4
ME=$(readlink -f "$0")

die() { echo "STOP: $*"; exit 1; }
up() { [ "$(cat /sys/class/net/$1/carrier 2>/dev/null)" = 1 ]; }
master() { [ -e /sys/class/net/$1/master ] && basename "$(readlink /sys/class/net/$1/master)"; }
log() { echo "$(date +%T) $*" >> $D/log; }
in77() { ip netns exec oc77 "$@"; }
in78() { ip netns exec oc78 "$@"; }

look() {
	b=$(cat "$ROOT/tmp/sysinfo/board_name" 2>/dev/null)
	case $b in
	dasan,h660gm-a-*) ;;
	*) die "this is '$b', not the H660GM-A. Nothing was done" ;;
	esac
	[ "$(cat "$ROOT/sys/module/econet_eth/parameters/en75_ppe" 2>/dev/null)" = Y ] || die "hardware NAT is off"
	[ -e "$ROOT/sys/module/econet_eth/parameters/uncounted" ] || die "this firmware does not have the new counters"
	for c in ip nft curl uhttpd setsid; do command -v $c >/dev/null || die "no $c"; done
	nft list flowtable inet fw4 ft 2>/dev/null | grep -q "flags offload" || [ -n "$ROOT" ] || die "the firewall's flow table is not for the hardware"
	nft list chain inet fw4 srcnat > /dev/null 2>&1 || die "the firewall has no chain srcnat"
	nft list flowtable inet fw4 ft | grep -qw $A || die "$A is not in the firewall's flow table"
	[ "$(cat /sys/class/net/br-lan/bridge/vlan_filtering)" = 0 ] || die "the LAN has VLANs in its bridge: not for this script"
	! ip route | grep -qE '^(192\.0\.2|198\.51\.100)\.' || die "the test's addresses are in use here"
}

guard() {	# lives until all is back
	trap '' HUP
	out=0 torn=
	while sleep 1; do
		if [ -n "$(master $A)" ] && [ -n "$(master $B)" ] && up $A && up $B; then
			ip link set $B down; ip link set $B nomaster; ip link set $A nomaster; ip link set $B up
			log "somebody had put the sockets back into the LAN: out again"
		fi
		[ -e $D/back ] || [ "$(cut -d. -f1 /proc/uptime)" -ge "$(cat $D/until)" ] || continue
		[ -n "$torn" ] || { torn=1; tear; log "the test's devices and rules are gone, waiting for the cable to be pulled"; }
		if up $A || up $B; then out=0; else out=$((out + 1)); fi
		[ $out -ge 4 ] || continue
		for p in $A $B; do cat $D/v6.$p > /proc/sys/net/ipv6/conf/$p/disable_ipv6; ip link set $p master br-lan; ip link set $p up; done
		log "$A and $B are in the LAN again"
		mv $D/log /tmp/one-cable.log; rm -rf $D
		exit 0
	done
}

tear() {
	[ ! -s $D/pids ] || kill $(cat $D/pids) 2>/dev/null
	for c in forward srcnat; do
		nft -a list chain inet fw4 $c | sed -n 's/.*comment "one-cable".*# handle \([0-9]*\)$/\1/p' |
			while read -r h; do nft delete rule inet fw4 $c handle "$h"; done
	done
	nft delete table inet one_cable 2>/dev/null
	ip link del $A.77 2>/dev/null; ip link del $A.78 2>/dev/null
	in77 ip link del $B.77 2>/dev/null; in78 ip link del $B.78 2>/dev/null
	ip link del $B.77 2>/dev/null; ip link del $B.78 2>/dev/null
	ip netns del oc77 2>/dev/null; ip netns del oc78 2>/dev/null
	rm -rf $D/www
}

build() {
	set -e
	for v in 77 78; do
		ip netns add oc$v
		ip link add link $A name $A.$v type vlan id $v
		ip link add link $B name $B.$v type vlan id $v
		ip link set $B.$v address 02:00:5e:00:53:$v
		ip link set $B.$v netns oc$v
		echo 1 > /proc/sys/net/ipv6/conf/$A.$v/disable_ipv6
		ip netns exec oc$v sh -c "echo 1 > /proc/sys/net/ipv6/conf/$B.$v/disable_ipv6; ip link set lo up"
	done
	ip addr add 192.0.2.1/24 dev $A.77; ip addr add 198.51.100.1/24 dev $A.78
	ip link set $A.77 up; ip link set $A.78 up
	in77 ip addr add 192.0.2.2/24 dev $B.77; in77 ip link set $B.77 up
	in78 ip addr add 198.51.100.2/24 dev $B.78; in78 ip link set $B.78 up
	in78 ip route add default via 198.51.100.1
	# what the processor sees of the cable, before the flow table
	nft -f - <<-R
		table inet one_cable {
			counter seen { }
			chain in {
				type filter hook ingress device "$A" priority -400; policy accept;
				counter name seen
			}
		}
	R
	nft insert rule inet fw4 forward iifname "$A.7*" oifname "$A.7*" counter accept comment '"one-cable"'
	[ "$FLOW" != yes ] || nft insert rule inet fw4 forward iifname "$A.7*" oifname "$A.7*" meta l4proto tcp flow add @ft comment '"one-cable"'
	nft insert rule inet fw4 srcnat oifname "$A.77" masquerade comment '"one-cable"'
	mkdir -p $D/www/cgi-bin
	dd if=/dev/zero of=$D/www/big bs=1M count=0 seek=2000 2>/dev/null	# holes, no RAM
	dd if=/dev/zero of=$D/www/small bs=1M count=0 seek=3 2>/dev/null
	printf '#!/bin/sh\ncat > /dev/null\nprintf "Status: 200 OK\\r\\n\\r\\n"\n' > $D/www/cgi-bin/sink; chmod 755 $D/www/cgi-bin/sink
	ip netns exec oc77 uhttpd -f -N 200 -T 60 -t 120 -x /cgi-bin -h $D/www -p 192.0.2.2:8077 > /dev/null 2>&1 &
	echo $! >> $D/pids
	set +e
	sleep 2
}

# rx_packets rx_bytes tx_packets tx_bytes
stat() { for f in rx_packets rx_bytes tx_packets tx_bytes; do cat /sys/class/net/$1/statistics/$f; done; }
cpu() { nft list counter inet one_cable seen | sed -n 's/.*packets \([0-9]*\) bytes \([0-9]*\).*/\2/p'; }
snap() { sleep 3; stat $A > $D/$1.p; stat $A.77 > $D/$1.77; stat $A.78 > $D/$1.78; cpu > $D/$1.cpu; }
d() { echo $(($(sed -n "$2p" $D/b.$1) - $(sed -n "$2p" $D/a.$1))); }
bad=0
ok() { if [ "$1" = 1 ]; then echo "  PASS $2"; else echo "  FAIL $2"; bad=$((bad + 1)); fi; }
# $1 and $2 within 1/200 and $3
near() { x=$(($1 - $2)); [ $x -ge 0 ] || x=$((-x)); [ $x -le $(($2 / 200 + $3)) ] && echo 1 || echo 0; }
idle() { awk '/^cpu /{ print $5, $2+$3+$4+$5+$6+$7+$8 }' /proc/stat; }

compare() {	# <dir: down|up> <bytes of the files>: a.* and b.* against each other
	p77r=$(d 77 1) b77r=$(d 77 2) p77t=$(d 77 3) b77t=$(d 77 4)
	p78r=$(d 78 1) b78r=$(d 78 2) p78t=$(d 78 3) b78t=$(d 78 4)
	pr=$(d p 1) br=$(d p 2) pt=$(d p 3) bt=$(d p 4)
	c=$(($(cat $D/b.cpu) - $(cat $D/a.cpu)))
	echo "  $A.77 rx $p77r/$b77r tx $p77t/$b77t, $A.78 rx $p78r/$b78r tx $p78t/$b78t (packets/bytes)"
	echo "  $A    rx $pr/$br tx $pt/$bt, the processor saw $c bytes of rx; files $2 bytes"
	# a VLAN's rx is the IP packet, its tx has the 14 bytes of Ethernet
	ok "$(near $((p77r + p78r)) $pr 50)" "received: as many packets as the socket counted"
	ok "$(near $((b77r + b78r + (p77r + p78r) * (18 + FCS))) $br 50000)" "received: as many bytes"
	ok "$(near $((p77t + p78t)) $pt 50)" "sent: as many packets as the socket counted"
	ok "$(near $((b77t + b78t + (p77t + p78t) * (4 + FCS))) $bt 50000)" "sent: as many bytes"
	if [ "$1" = down ]; then x=$b77r y=$((b78t - 14 * p78t)); else x=$b78r y=$((b77t - 14 * p77t)); fi
	ok "$(near $x $y 50000)" "what came in on one VLAN went out on the other"
	ok "$([ $x -ge "$2" ] && [ $x -le $(($2 + $2 / 10 + 500000)) ] && echo 1 || echo 0)" "it is the size of the files and their headers"
	ok "$([ "$2" -gt 1000000 ] && [ $c -lt $((br / 5)) ] && echo 1 || echo 0)" "the hardware forwarded: the processor saw $((c * 100 / (br + 1))) % of the bytes"
}
uncounted() { ! grep -q "^$A\.7" "$ROOT/sys/module/econet_eth/parameters/uncounted"; }

measure() {
	in78 ping -c 2 -W 2 192.0.2.2 > /dev/null 2>&1; in78 ping -c 2 -W 2 192.0.2.2 > /dev/null || die "no way through: is the cable in LAN 3 and LAN 4?"
	w="-s -o /dev/null --connect-timeout 5"
	echo "1. a download, $SECS s"
	snap a; i0=$(idle)
	in78 curl $w --max-time $SECS -w '%{size_download}' http://192.0.2.2:8077/big > $D/size & q=$!
	n=0 still=0 last=$(cat /sys/class/net/$A.77/statistics/rx_bytes)
	sleep 2
	while [ $n -lt $((SECS - 4)) ]; do
		sleep 1; n=$((n + 1)); x=$(cat /sys/class/net/$A.77/statistics/rx_bytes)
		[ "$x" -gt "$last" ] || still=$((still + 1)); last=$x
	done
	h=$(grep -c 'HW_OFFLOAD.*' /proc/net/nf_conntrack 2>/dev/null)
	wait $q; i1=$(idle); snap b
	set -- $i0 $i1
	echo "  $(($(cat $D/size) * 8 / SECS / 1000000)) Mbit/s, processor idle $((($3 - $1) * 100 / ($4 - $2 + 1))) % (it also makes the traffic), connections in the hardware: ${h:-?}"
	ok "$([ $still = 0 ] && echo 1 || echo 0)" "the counter moved in each of $n seconds"
	compare down "$(cat $D/size)"
	echo "2. an upload, $SECS s"
	snap a
	in78 curl $w --max-time $SECS -H 'Expect:' -X POST -T $D/www/big -w '%{size_upload}' http://192.0.2.2:8077/cgi-bin/sink > $D/size
	snap b; compare up "$(cat $D/size)"
	echo "3. 100 downloads at once, more than the hardware has counters for"
	snap a
	in78 curl $w -Z --parallel-max 100 --parallel-immediate -w '%{size_download}\n' 'http://192.0.2.2:8077/small?[1-100]' 2>/dev/null > $D/sizes
	ok "$(uncounted && echo 1 || echo 0)" "no VLAN is named as not counted"
	snap b; compare down "$(awk '{ s += $1 } END { printf "%d", s }' $D/sizes)"
	[ $bad = 0 ] && echo "ALL PASSED" || echo "$bad FAILED"
}

case ${1:-} in
check) look; echo "the right router, all is there. $A: $(up $A && echo cable || echo free), $B: $(up $B && echo cable || echo free)" ;;
start)
	look
	[ ! -d $D ] || die "it runs already, see: sh $0 state"
	! up $A && ! up $B || die "something is plugged into LAN 3 or LAN 4: pull it first"
	[ "$(master $A)" = br-lan ] && [ "$(master $B)" = br-lan ] || die "$A and $B are not both in the LAN"
	mkdir $D; : > $D/pids
	echo $(($(cut -d. -f1 /proc/uptime) + WAIT)) > $D/until
	# the bridge keeps its address when two of its sockets go
	ip link set br-lan address "$(cat /sys/class/net/br-lan/address)"
	setsid sh "$ME" guard < /dev/null > /dev/null 2>&1 &
	for p in $A $B; do ip link set $p nomaster; cat /proc/sys/net/ipv6/conf/$p/disable_ipv6 > $D/v6.$p; echo 1 > /proc/sys/net/ipv6/conf/$p/disable_ipv6; ip link set $p up; done
	[ -z "$(master $A)$(master $B)" ] || die "the sockets are still in the LAN. Do NOT plug in the cable"
	log "out of the LAN"
	echo "LAN 3 and LAN 4 are out of the LAN. Now plug in the cable. All goes back by itself in $((WAIT / 60)) minutes." ;;
guard) guard ;;
build) build ;;
run)
	[ -d $D ] && [ ! -e $D/back ] || die "first: sh $0 start"
	[ -z "$(master $A)$(master $B)" ] || die "the sockets are in the LAN"
	[ $(($(cat $D/until) - $(cut -d. -f1 /proc/uptime))) -gt $((SECS * 2 + 120)) ] || die "too late, it goes back soon"
	n=0; until up $A && up $B; do n=$((n + 1)); [ $n -le 120 ] || die "no cable seen in 2 minutes"; sleep 1; done
	tear; : > $D/pids
	sh "$ME" build > $D/build 2>&1 || { cat $D/build; die "could not build the test, see above"; }
	measure 2>&1 | tee $D/result
	grep -q "^ALL PASSED" $D/result ;;
back)
	[ -d $D ] || die "nothing to put back"
	: > $D/back; sleep 3
	echo "The test is taken down. Now pull the cable: the sockets go back into the LAN 4 seconds later (sh $0 state)." ;;
state)
	if [ -d $D ]; then cat $D/log; echo "$(($(cat $D/until) - $(cut -d. -f1 /proc/uptime))) s until it goes back by itself. $A: $(up $A && echo cable || echo free), LAN: $(master $A || echo no). $B: $(up $B && echo cable || echo free), LAN: $(master $B || echo no)"
	else echo "not running"; cat /tmp/one-cable.log 2>/dev/null; fi ;;
*) sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 2 ;;
esac
