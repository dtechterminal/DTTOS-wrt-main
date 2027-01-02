#!/bin/sh
# pc.sh and vpntest.c themselves, on this computer: a strongSwan set up by hand is the
# router. The VPNs' own tests are in luci-cortex packages/cortex-ikev2/tests.
. "$(dirname "$0")/../apart.sh"
here=$(cd "$(dirname "$0")" && pwd)
S=${STRONGSWAN:-}
CHARON=$(find "${S:-/nowhere}" -name charon -type f -perm -u+x 2>/dev/null | head -n1); CTL=$(find "${S:-/nowhere}" -name swanctl -type f -perm -u+x 2>/dev/null | head -n1)
[ -x "$CHARON" ] && [ -x "$CTL" ] || { echo "skip the PC's side of the VPN test (no STRONGSWAN)"; exit 0; }
unshare -Urn ip link add x type xfrm if_id 1 2>/dev/null || { echo "skip the PC's side of the VPN test (this kernel has no xfrm interface)"; exit 0; }
[ "${VPN_ROOT:-}" = 1 ] || VPN_ROOT=1 exec unshare -Urnm sh "$0" "$@"	# root of its own namespaces
fail=0
t() { local what=$1; shift; if out=$("$@" 2>&1); then echo "ok   $what"; else echo "FAIL $what"; echo "$out" | tail -n 15; fail=1; fi; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
sh "$here/build.sh" "$W/pc" || exit 1
mount -t tmpfs none /run; mkdir -p /run/netns "$S/run"
ip netns add r; ip link add pc type veth peer name e0 netns r; ip link set lo up; ip link set pc up; ip addr add 192.0.2.100/24 dev pc
ip -n r link set lo up; ip -n r link set e0 up; ip -n r addr add 192.0.2.101/24 dev e0; ip -n r addr add 192.168.10.1/32 dev lo
ip -n r link add v type xfrm if_id 4501; ip -n r link set v up; ip -n r route add 192.168.20.0/24 dev v src 192.168.10.1
R=$W/r; mkdir -p "$R"
cat > "$R/strongswan.conf" <<C
charon { install_routes = no
 plugins { vici { socket = unix://$R/vici } } }
swanctl { socket = unix://$R/vici }
C
printf 'a key $ with "signs"' > "$W/key"
cat > "$R/swanctl.conf" <<C
connections { s { version = 2
 proposals = aes128-sha256-modp2048
 local { auth = psk
  id = office-a }
 remote { auth = psk
  id = office-b }
 children { s { local_ts = 192.168.10.0/24
  remote_ts = 192.168.20.0/24
  esp_proposals = aes128-sha256-modp2048,aes256gcm16-modp2048
  if_id_in = 4501
  if_id_out = 4501 } } } }
connections { p { version = 2
 proposals = aes256-sha256-ecp256
 pools = p
 local { auth = pubkey
  certs = r.crt
  id = vpn.internal }
 remote { auth = pubkey
  cacerts = ca.crt }
 children { p { local_ts = 0.0.0.0/0
  esp_proposals = aes128-sha256-ecp256
  if_id_in = 4500
  if_id_out = 4500 } } } }
pools { p { addrs = 192.168.8.2 } }
secrets { ike-s { secret = 0x$(od -An -v -tx1 < "$W/key" | tr -d ' \n') } }
C
# keys as the router makes them, and a phone's profile
mkdir -p "$R/private" "$R/x509" "$R/x509ca"; ip -n r link add p type xfrm if_id 4500; ip -n r link set p up; ip -n r route add 192.168.8.0/24 dev p src 192.168.10.1
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$W/ca.key" -out "$R/x509ca/ca.crt" -subj "/CN=Router VPN" -days 2 2>/dev/null
for n in r:vpn.internal ph:phone.vpn.internal; do
	openssl req -newkey rsa:2048 -nodes -keyout "$W/${n%:*}.key" -subj "/CN=${n#*:}" 2>/dev/null |
		openssl x509 -req -CA "$R/x509ca/ca.crt" -CAkey "$W/ca.key" -days 2 -extfile /dev/fd/3 -out "$W/${n%:*}.crt" 2>/dev/null 3<<X
subjectAltName=DNS:${n#*:}
X
done
cp "$W/r.key" "$R/private/"; cp "$W/r.crt" "$R/x509/"
openssl pkcs12 -export -inkey "$W/ph.key" -in "$W/ph.crt" -certfile "$R/x509ca/ca.crt" -passout pass:secret-of-it -out "$W/p12"
printf '{ "type": "other", "password": "secret-of-it", "data": "%s" }' "$(openssl base64 -A -in "$W/p12")" > "$W/phone.json"
router() { STRONGSWAN_CONF=$R/strongswan.conf SWANCTL_DIR=$R ip netns exec r sh -c 'mount -t tmpfs none "$0"; exec "$@"' "$S/run" "$@"; }
router "$CHARON" > /dev/null 2>&1 &
n=50; until [ -S "$R/vici" ]; do n=$((n - 1)); [ $n -gt 0 ] || exit 1; sleep 0.1; done
router "$CTL" --load-all > "$R/load" 2>&1 || cat "$R/load"
cat > "$W/pc/site.conf" <<C
KEY_FILE=$W/key LOCAL_ID=office-b REMOTE_ID=office-a LOCAL_IP=192.168.20.1 LOCAL_NET=192.168.20.0/24 REMOTE_NET=192.168.10.0/24
C
mv "$W/phone.json" "$W/pc/"; echo ROUTER_ID=vpn.internal > "$W/pc/phone.conf"
# the router's counts, without a login
cp "$W/pc/vpntest" "$W/vpntest"; printf '#!/bin/sh\nshift; ip netns exec r "%s" "$@"\n' "$W/vpntest" > "$W/sh"; chmod +x "$W/sh"
pc() { sh "$here/pc.sh" "$@"; }
pc up "$W/pc" 192.0.2.101 > "$W/up" 2>&1 &
n=100; until grep -q '^up' "$W/up"; do n=$((n - 1)); [ $n -gt 0 ] || { cat "$W/up"; break; }; sleep 0.1; done
t "the tunnel comes up by itself" pc in "$W/pc" site ping -c3 -i0.5 -W2 192.168.10.1
t "the router sees somebody behind a NAT" sh -c "ip netns exec r '$W/vpntest' sas | grep -q 'if_id 4501'; ip -n r xfrm state | grep -q 'type espinudp'"
t "the phone connects" pc ctl "$W/pc" phone --initiate --child phone --timeout 10
t "the phone reaches the router" pc in "$W/pc" phone ping -c1 -W2 192.168.10.1
# both at once: the router's counts are apart
for p in site phone; do ROUTER_SH=$W/sh sh "$here/pc.sh" forge "$W/pc" $p 192.168.10.1 > "$W/forge-$p" 2>&1 & eval "$p=\$!"; done
for p in site phone; do
	wait "$(eval "echo \$$p")"; r=$?; cat "$W/forge-$p"
	[ $r = 0 ] && [ "$(grep -c '^ok' "$W/forge-$p")" = 16 ] || { echo "FAIL changed packets: $p"; fail=1; }
done
# and both ways at speed
ip netns exec r "$W/vpntest" serve 5001 &
sleep 0.2
for d in up down; do t "TCP $d: $(pc in "$W/pc" site "$W/pc/vpntest" tcp 192.168.10.1 5001 $d 2 2 2>&1)" pc in "$W/pc" site ping -c1 -W2 192.168.10.1; done
t "another cipher" sh -c "sh '$here/pc.sh' cipher '$W/pc' site aes256gcm16-modp2048 | grep AES_GCM_16-256"
t "the tunnel works with it" pc in "$W/pc" site ping -c1 -W2 192.168.10.1
pc spoil "$W/pc" site gone > /dev/null
t "gone: nothing passes" sh -c "! sh '$here/pc.sh' in '$W/pc' site ping -c2 -W1 192.168.10.1"
pc spoil "$W/pc" site none > /dev/null
t "and is back" pc in "$W/pc" site ping -c1 -W2 192.168.10.1
pc down "$W/pc"; t "down leaves nothing" sh -c "sleep 0.5; ! pgrep -f '$W/pc/vpntest [r]elay'"
exit $fail
