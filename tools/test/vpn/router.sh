#!/bin/sh
# The router's half of the test of both VPNs (notes/vpn-router-test.md): copied to /tmp
# with vpntest (build.sh's vpntest.router). Makes the same settings as the two pages.
#
#   router.sh save                        keep network and firewall as they are now
#   router.sh site PC LAN-NET[,NET] [OPTION=VALUE...]   the tunnel to the PC (pc.sh); PC: its address,
#                                         e.g. cortex_manual=1 cortex_esp_enc=aes256
#   router.sh key FILE                    the pre-shared key, the same file as on the PC
#   router.sh phone                       the VPN of devices, with one device of type "other"
#   router.sh profile                     its profile (phone.json for the PC), and how long the keys took
#                                         (both VPNs are on: the PC's cipher decides, the router takes all)
#   router.sh vpn on|off                  the VPN of devices as a whole, as the switch on the page
#   router.sh device on|off|gone|again    its one device: switched, removed, and one of the same name added
#   router.sh source                      the router's own address in the tunnel's route (one line with "src")
#   router.sh state                       what the page gets, the kernel's ESP states, the memory
#   router.sh chip [on|off]               which code AES-CBC with SHA-256 is done by now; on, off: the
#                                         engine's driver in or out, and the VPN's service again
#   router.sh load SECONDS                each core's load, the engine's interrupts
#   router.sh off                         everything back to "save"
NET=10.99.0.0/24 TAG=00112233445566aa S=/tmp/vpn-test
die() { echo "$*" >&2; exit 1; }
cmd=$1; shift
mkdir -p $S; chmod 700 $S
[ "$cmd" = save ] || [ -f $S/network ] || die "router.sh save comes first"
allow() { uci set firewall."$1"=forwarding; uci set firewall."$1".src="$2"; uci set firewall."$1".dest="$3"; }
apply() { uci commit network; uci commit firewall; /etc/init.d/network reload; /etc/init.d/firewall reload; }
device() { uci set network.ikev2_test=ikev2_ikev2; for o in description=Test type=other address=192.168.8.2 cortex_v6_id=1; do uci set network.ikev2_test."$o"; done; }
cpu() { grep '^cpu[0-9]' /proc/stat; grep -h eip93 /proc/interrupts | awk '{ for (i = 2; i <= NF && $i ~ /^[0-9]+$/; i++) n += $i } END { print "engine", n + 0 }'; }

case $cmd in
save)
	[ ! -f $S/network ] || die "already saved in $S"
	[ ! -d /etc/ikev2 ] || touch $S/had-keys
	cp /etc/config/network /etc/config/firewall $S/ && ls -l $S ;;
site)
	pc=$1 lan=$2; shift 2
	uci -q delete network.ipsec1
	uci set network.ipsec1=interface
	for o in proto=ipsec cortex_name=Test cortex_remote="$pc" cortex_start=0 cortex_local_id=test-router cortex_remote_id=test-pc cortex_key=$TAG "$@"; do uci set network.ipsec1."$o"; done
	for o in $(echo "$lan" | tr , " "); do uci add_list network.ipsec1.local_nets="$o"; done; uci add_list network.ipsec1.remote_nets=$NET
	uci set firewall.vt=zone
	for o in name=ipsec1 input=ACCEPT output=ACCEPT forward=REJECT mtu_fix=1; do uci set firewall.vt."$o"; done
	uci -q delete firewall.vt.network; uci add_list firewall.vt.network=ipsec1
	allow vt_out lan ipsec1; allow vt_in ipsec1 lan
	apply ;;
key)
	. /usr/share/libubox/jshn.sh
	json_init; json_add_string tag $TAG; json_add_string key "$(cat "$1")"; ubus call cortex.ikev2 key "$(json_dump)"
	/etc/init.d/ikev2 reload ;;
phone)
	uci set network.ikev2=interface; uci set network.ikev2.proto=ikev2; uci set network.ikev2.cortex_all=1; uci set network.ikev2.cortex_endpoint=vpn.example.net
	uci -q delete network.ikev2.addresses; uci add_list network.ikev2.addresses=192.168.8.1/24
	device
	z=$(uci show firewall | sed -n "s/^firewall\.\(.*\)\.name='lan'$/\1/p" | head -n1)
	uci -q del_list firewall."$z".network=ikev2; uci add_list firewall."$z".network=ikev2
	apply ;;
profile)
	t=$(date +%s); until [ -s /etc/ikev2/server.crt ]; do sleep 1; [ $(($(date +%s) - t)) -lt 300 ] || die "no keys after 5 minutes"; done
	echo "the router's own keys: there after $(($(date +%s) - t)) s from this command" >&2
	t=$(date +%s); ubus call cortex.ikev2 make '{"sid":"ikev2_test","type":"other"}' >&2
	until ubus call cortex.ikev2 status | jsonfilter -e '@.devices.ikev2_test.made' | grep -q true; do sleep 1; [ $(($(date +%s) - t)) -lt 300 ] || die "no profile after 5 minutes"; done
	echo "the device's keys: $(($(date +%s) - t)) s" >&2
	ubus call cortex.ikev2 take '{"sid":"ikev2_test"}' | jsonfilter -e '@.profile' ;;
vpn)
	case $1 in on) uci -q delete network.ikev2.disabled ;; off) uci set network.ikev2.disabled=1 ;; *) die "vpn on|off" ;; esac
	apply; /etc/init.d/ikev2 reload ;;
device)
	case $1 in
	on) uci -q delete network.ikev2_test.disabled ;;
	off) uci set network.ikev2_test.disabled=1 ;;
	gone) uci delete network.ikev2_test ;;
	again) device ;;
	*) die "device on|off|gone|again" ;;
	esac
	uci commit network; /etc/init.d/ikev2 reload; sleep 3; ls /etc/ikev2/devices 2>/dev/null; true ;;
source) ip -4 route show dev ipsec1 ;;
state)
	ubus call cortex.ikev2 status | jsonfilter -e '@.running' -e '@.error' -e '@.shared' -e '@.sites' -e '@.devices'
	/tmp/vpntest sas; grep -E '^(MemFree|MemAvailable|Slab)' /proc/meminfo; grep VmRSS /proc/"$(pidof charon)"/status; uptime ;;
chip)
	case ${1:-} in
	on) modprobe crypto-hw-eip93 ;;
	off) /etc/init.d/ikev2 stop; sleep 2; rmmod crypto_hw_eip93 || die "the driver is in use: who has it? (/proc/crypto, refcnt)" ;;
	esac
	[ -z "${1:-}" ] || { /etc/init.d/ikev2 restart; sleep 5; }
	lsmod | grep '^crypto_hw_eip93 ' || echo "the engine's driver is not loaded"
	/tmp/vpntest aead 'authenc(hmac(sha256),cbc(aes))' eip93; /tmp/vpntest aead 'echainiv(authenc(hmac(sha256),cbc(aes)))' eip93; true ;;
load)
	cpu > $S/a; sleep "$1"; cpu > $S/b
	awk 'NR == FNR { for (i = 2; i <= NF; i++) a[$1, i] = $i; next } $1 == "engine" { print "engine: " $2 - a[$1, 2] " interrupts"; next }
		{ t = 0; for (i = 2; i <= 9; i++) t += $i - a[$1, i]; if (t) printf "%s: %d %% busy, %d %% of it in network code\n", $1, 100 - 100 * ($5 - a[$1, 5] + $6 - a[$1, 6]) / t, 100 * ($8 - a[$1, 8]) / t }' $S/a $S/b ;;
off)
	/etc/init.d/ikev2 stop; [ -f $S/had-keys ] || rm -rf /etc/ikev2
	cp $S/network $S/firewall /etc/config/ && /etc/init.d/network reload; /etc/init.d/firewall reload; /etc/init.d/ikev2 restart; sleep 3
	rm -f $S/network $S/firewall
	pidof charon && echo "charon still runs"; ls /etc/ikev2 /var/run/ikev2 2>/dev/null; lsmod | grep -E '^(esp|xfrm)'; netstat -lun | grep -E ':(500|4500) '; echo "nothing above: clean" ;;
*) die "see the head of router.sh" ;;
esac
