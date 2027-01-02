#!/bin/sh
# The other side of both VPNs on a PC, for the test of a router: an office with a
# site-to-site tunnel and a phone with IKEv2. All of it is in namespaces of its own:
# nobody is root, and the PC's network settings and firewall stay as they are. The
# packets leave by ordinary UDP sockets (vpntest.c), so the router sees somebody behind
# a NAT, and only the PC can begin.
#
#   pc.sh up WORK ROUTER          start and stay (in the background: "&"); ends with "down"
#   pc.sh in WORK site|phone CMD  run CMD there
#   pc.sh ctl WORK site|phone ... swanctl there
#   pc.sh cipher WORK site|phone ESP   connect again with this one (strongSwan's names)
#   pc.sh spoil WORK site|phone WHAT [EVERY]   change packets to the router (vpntest.c)
#   pc.sh forge WORK site|phone ADDRESS        every kind of changed packet: none may pass
#   pc.sh down WORK
#
# WORK/vpntest     from build.sh
# WORK/site.conf   the site: KEY_FILE (the pre-shared key), LOCAL_ID, REMOTE_ID, LOCAL_IP,
#                  LOCAL_NET, REMOTE_NET, and perhaps IKE and ESP (strongSwan's names)
# WORK/phone.json  the phone, if there is one: the answer of "cortex.ikev2 take" for a
#                  device of the type "other"; ROUTER_ID and PHONE_ESP in phone.conf
# STRONGSWAN       where strongSwan 6 is (charon, swanctl)
# ROUTER_SH        how to run a command on the router, e.g. "ssh root@192.0.2.1"; "forge"
#                  reads the kernel's counts with it, from /tmp/vpntest
here=$(cd "$(dirname "$0")" && pwd)
do=$1 W=$(cd "${2:?WORK}" && pwd) || exit 1; shift 2
T=$W/vpntest SEEN=198.51.100.1	# the router, as charon sees it
die() { echo "$*" >&2; exit 1; }
prog() { find "$STRONGSWAN" -name "$1" -type f -perm -u+x | head -n1; }
inside() {	# inside PLACE COMMAND...
	local n=$1; shift
	nsenter -t "$(cat "$W/pid")" -U --preserve-credentials -m -n ip netns exec "$n" "$@"
}
ctl() { local n=$1; shift; inside "$n" env STRONGSWAN_CONF="$W/$n/strongswan.conf" SWANCTL_DIR="$W/$n" "$(prog swanctl)" "$@"; }

place() {	# place NAME PAIR LAST-NUMBER-OF-ITS-ADDRESS: a namespace whose Internet is the relay
	ip netns add "$1"; ip netns add "$1-net"
	ip link add e0 netns "$1" type veth peer name e0 netns "$1-net"
	for n in "$1" "$1-net"; do ip -n $n link set lo up; ip -n $n link set e0 up; done
	ip -n "$1" addr add 192.0.2.$(($3 + 1))/30 dev e0; ip -n "$1" route add default via 192.0.2.$3
	ip -n "$1-net" addr add 192.0.2.$3/30 dev e0; ip -n "$1-net" addr add $SEEN/32 dev lo
	mkdir -p "$W/$1/private" "$W/$1/x509" "$W/$1/x509ca"
	ip netns exec "$1-net" "$T" relay "$2" $SEEN "$W/$1/control" &
	cat > "$W/$1/strongswan.conf" <<C
charon {
	install_virtual_ip = yes
	filelog {
		log {
			path = $W/$1/log
			default = 1
		}
	}
	plugins {
		vici {
			socket = unix://$W/$1/vici
		}
	}
}
swanctl {
	socket = unix://$W/$1/vici
}
C
}
charon() {
	# strongSwan has one place for its pid file: each gets its own
	ip netns exec "$1" sh -c 'mount -t tmpfs none "$0/run"; exec env STRONGSWAN_CONF="$1" "$2"' "$STRONGSWAN" "$W/$1/strongswan.conf" "$(prog charon)" > /dev/null 2>&1 &
	n=50; until [ -S "$W/$1/vici" ]; do n=$((n - 1)); [ $n -gt 0 ] || die "$1: strongSwan does not start, see $W/$1/log"; sleep 0.1; done
	STRONGSWAN_CONF="$W/$1/strongswan.conf" SWANCTL_DIR="$W/$1" ip netns exec "$1" "$(prog swanctl)" --load-all > "$W/$1/load" 2>&1 || cat "$W/$1/load"
}

site() {
	. "$W/site.conf"
	place site 0 1
	ip -n site addr add "$LOCAL_IP/32" dev lo
	umask 077
	cat > "$W/site/swanctl.conf" <<C
connections {
	site {
		version = 2
		remote_addrs = $SEEN
		proposals = ${IKE:-aes128-sha256-modp2048}
		keyingtries = 0
		dpd_delay = 10s
		local {
			auth = psk
			id = $LOCAL_ID
		}
		remote {
			auth = psk
			id = $REMOTE_ID
		}
		children {
			site {
				local_ts = $LOCAL_NET
				remote_ts = $REMOTE_NET
				esp_proposals = ${ESP:-aes128-sha256-modp2048}
				start_action = trap
				dpd_action = restart
			}
		}
	}
}
secrets {
	ike-site {
		id = $REMOTE_ID
		secret = 0x$(od -An -v -tx1 < "$KEY_FILE" | tr -d ' \n')
	}
}
C
	charon site
}
phone() {
	. "$W/phone.conf"
	place phone 1 5
	umask 077
	# the profile holds the key once, the password never gets onto a command line
	python3 -I - "$W" <<'P' || die "phone.json cannot be read"
import base64, json, subprocess, sys
w = sys.argv[1]; p = json.load(open(w + '/phone.json')); d = base64.b64decode(p['data'])
for name, want in (('private/k.pem', ['-nodes', '-nocerts']), ('x509/c.pem', ['-nokeys', '-clcerts']), ('x509ca/ca.pem', ['-nokeys', '-cacerts'])):
    open(w + '/phone/p12', 'wb').write(d)
    r = subprocess.run(['openssl', 'pkcs12', '-in', w + '/phone/p12', '-passin', 'stdin', *want], input=p['password'].encode() + b'\n', stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if r.returncode: sys.exit(r.stderr.decode())
    open(w + '/phone/' + name, 'wb').write(r.stdout)
P
	rm -f "$W/phone/p12"
	cat > "$W/phone/swanctl.conf" <<C
connections {
	phone {
		version = 2
		remote_addrs = $SEEN
		vips = 0.0.0.0
		proposals = aes256-sha256-ecp256
		local {
			auth = pubkey
			certs = c.pem
		}
		remote {
			auth = pubkey
			id = $ROUTER_ID
		}
		children {
			phone {
				remote_ts = 0.0.0.0/0
				esp_proposals = ${PHONE_ESP:-aes128-sha256-ecp256}
			}
		}
	}
}
C
	charon phone
}

# forge PLACE ADDRESS: pings through the tunnel while each is changed on the way
# (the router's mark of the devices' VPN is 4500, a site has another)
count() { ${ROUTER_SH:-false} /tmp/vpntest sas 2>/dev/null | grep $([ "$1" = phone ] || echo -v) 'if_id 4500 ' | sed -n 's/.*changed \([0-9]*\), seen before \([0-9]*\), outside the window \([0-9]*\)/\1 \2 \3/p' | awk '{ a += $1; b += $2 + $3 } END { print a + 0, b + 0 }'; }
pings() { inside "$1" ping -q -c10 -i0.02 -W0.5 -s "$3" "$2" | sed -n 's/.* \([0-9]*\) received.*/\1/p'; }
forge() {
	local bad=0 what size got a b said
	for what in none tag data iv seq short twice none; do
		for size in 56 1200; do
			set -- "$1" "$2" $(count "$1")
			inside "$1-net" "$T" spoil "$W/$1/control" $what > /dev/null
			got=$(pings "$1" "$2" $size); inside "$1-net" "$T" spoil "$W/$1/control" none > "$W/$1/said"
			said=$(count "$1"); a=$((${said% *} - $3)) b=$((${said#* } - $4))
			case $what in
				none) [ "$got" = 10 ] ;;
				twice) [ "$got" = 10 ] && { [ -z "$ROUTER_SH" ] || [ $b -ge 10 ]; } ;;
				*) [ "$got" = 0 ] && { [ -z "$ROUTER_SH" ] || [ $a -ge 10 ]; } ;;
			esac && r=ok || { r=FAIL; bad=1; }
			echo "$r	$1, $size bytes, $what: $got of 10 answered; $(cat "$W/$1/said"); the kernel refused $a as changed, $b as seen before"
		done
	done
	return $bad
}

case $do in
up)
	[ -n "$STRONGSWAN" ] && [ -x "$(prog charon)" ] || die "STRONGSWAN is not set"
	[ ! -e "$W/pid" ] || die "$W is up, or was not taken down: pc.sh down $W"
	echo $$ > "$W/pid"	# the same process to the end
	exec "$T" hold "${1:?ROUTER}" 2 unshare -Urnmpf --kill-child=KILL --mount-proc sh "$0" run "$W" ;;
run)
	mkdir -p "$STRONGSWAN/run"; mount -t tmpfs none /run; mkdir -p /run/netns
	rm -rf "$W/site" "$W/phone"
	[ ! -e "$W/site.conf" ] || site
	[ ! -e "$W/phone.json" ] || phone
	echo up; while :; do sleep 3600; done ;;
in) inside "$@" ;;
ctl) ctl "$@" ;;
cipher)
	sed -i "s/esp_proposals = .*/esp_proposals = $2/" "$W/$1/swanctl.conf"
	ctl "$1" --load-conns > /dev/null && ctl "$1" --terminate --ike "$1" > /dev/null 2>&1
	ctl "$1" --initiate --child "$1" --timeout 15 | tail -n1; ctl "$1" --list-sas | grep ESP ;;
spoil) n=$1; shift; inside "$n-net" "$T" spoil "$W/$n/control" "$@" ;;
forge) forge "$@" ;;
down) kill -KILL "$(cat "$W/pid")" 2>/dev/null; rm -f "$W/pid" ;;
*) die "see the head of pc.sh" ;;
esac
