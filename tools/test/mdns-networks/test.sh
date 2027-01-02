#!/bin/sh
# Host test for mDNS between networks: the start script that our feed patch puts
# into mdns-repeater, with made-up networks and a made-up procd. With
# MDNS_REPEATER=<the program, built for this PC> also the program itself: three
# networks in namespaces, two of them picked.
#   tools/test/mdns-networks/test.sh
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
PATCH=$TOP/configs/feed-patches/packages/120-mdns-repeater-networks.patch
T=$(mktemp -d "${TMPDIR:-/tmp}/mdns-networks.XXXXXX")
trap 'rm -rf "$T"' EXIT
FAIL=0
eq() { if [ "$2" = "$3" ]; then echo "ok   $1"; else FAIL=1; printf 'FAIL %s\n  got:  %s\n  want: %s\n' "$1" "$2" "$3"; fi; }

# the patch holds each file whole (git diff -U99): its lines after the change
after() { awk -v f="+++ b/net/mdns-repeater/files/$1" '/^diff /{on=0} on && /^[ +]/{print substr($0,2)} $0==f{getline; on=1}' "$PATCH"; }
after mdns-repeater.init | sed "s,\. /lib/functions/network.sh,:," >"$T/init"
eq 'the script is read whole' "$(head -1 "$T/init")" '#!/bin/sh /etc/rc.common'
sh -n "$T/init" || FAIL=1
eq 'off as it comes' "$(after mdns_repeater.conf | grep enabled | tr -d '\t')" "option enabled '0'"

# what OpenWrt's functions would say; the settings are the variables below
cat >"$T/run" <<'EOF'
config_load() { LOADED=$1; }
config_get_bool() { eval "$1=$ENABLED"; }
config_get() {
	case "$LOADED.$2.$3" in
	mdns_repeater.main.network) eval "$1=\$NETWORKS" ;;
	firewall.z*.name) eval "$1=\${2#z_}" ;;
	firewall.z_lan.network) eval "$1='lan office'" ;;
	firewall.z_net_20.network) eval "$1=iot" ;;
	firewall.z_wan.network) eval "$1='wan wan6'" ;;
	*) eval "$1=" ;;
	esac
}
config_foreach() { for z in z_lan z_net_20 z_wan; do "$1" "$z" "$3"; done; }
config_list_foreach() { for n in $NETWORKS; do "$3" "$n"; done; }
network_flush_cache() { :; }
network_get_device() {
	case $2 in
	lan|twin) eval "$1=br-lan" ;; iot) eval "$1=br-lan.20" ;; wan) eval "$1=pppoe-wan" ;;
	office|noaddr|m*) eval "$1=br-$2" ;; *) return 1 ;;
	esac
}
network_get_ipaddr() { case $2 in lan) eval "$1=192.0.2.1" ;; noaddr) return 1 ;; *) eval "$1=${ADDR:-198.51.100.1}" ;; esac; }
logger() { shift 4; echo "log $*"; }
procd_open_instance() { echo open; }
procd_close_instance() { :; }
procd_set_param() { echo "$*"; }
procd_set_config_changed() { echo "changed $1"; }
procd_add_reload_trigger() { echo "trigger $*"; }
procd_add_reload_interface_trigger() { echo "interface $1"; }
json_add_array() { :; }; json_close_array() { :; }
json_add_object() { R=; }; json_add_string() { R="$R $1=$2"; }; json_close_object() { echo "rule$R"; }
. "$1"
"$2"; [ "$2" != start_service ] || service_data
EOF
run() { ENABLED=$1 NETWORKS=$2 ADDR=${4:-} sh "$T/run" "$T/init" "${3:-start_service}"; }
pick() { grep -E "^($1)" | tr '\n' ';'; }
rule() { echo "rule type=rule src=$1 family=ipv4 proto=udp dest_ip=224.0.0.251 dest_port=5353 target=ACCEPT;"; }

eq 'off: no process, no rule' "$(run 0 'lan iot')" ''
eq 'two networks' "$(run 1 'lan iot' | pick 'command|user|netdev|env')" 'command /usr/sbin/mdns-repeater -f br-lan br-lan.20;env ADDRESSES=192.0.2.1 198.51.100.1;netdev br-lan br-lan.20;user nobody;'
eq 'a rule for each zone' "$(run 1 'lan iot' | pick rule)" "$(rule lan)$(rule net_20)"
eq 'one rule for two networks of a zone' "$(run 1 'lan office' | pick rule)" "$(rule lan)"
eq 'one network: nothing to pass on' "$(run 1 lan)" ''
eq 'none' "$(run 1 '')" ''
eq 'one that is down is left out' "$(run 1 'lan gone')" ''
eq 'and one without an address' "$(run 1 'lan noaddr')" ''
eq 'two names of one device count once' "$(run 1 'lan twin')" ''
eq 'never to the Internet' "$(run 1 'lan iot wan' | pick 'command|log|rule')" "log wan belongs to the Internet: left out;command /usr/sbin/mdns-repeater -f br-lan br-lan.20;$(rule lan)$(rule net_20)"
eq 'a network without a zone has no rule' "$(run 1 'lan m1' | pick 'command|rule')" "command /usr/sbin/mdns-repeater -f br-lan br-m1;$(rule lan)"
eq 'not more than the program can hold' "$(run 1 'm1 m2 m3 m4 m5 m6 m7 m8 m9 m10 m11 m12 m13 m14 m15 m16 m17' | grep -c 'm17 is left out')" 1
eq 'a new address starts it again' "$(run 1 'lan iot' start_service 198.51.100.9 | pick env)" 'env ADDRESSES=192.0.2.1 198.51.100.9;'
eq 'on: it hears of networks and zones' "$(run 1 'lan iot' service_triggers | tr '\n' ';')" 'trigger mdns_repeater;trigger firewall;interface lan;interface iot;'
eq 'off: of its switch only' "$(run 0 'lan iot' service_triggers)" 'trigger mdns_repeater'
eq 'stopped by hand: the rule goes too' "$(run 1 '' service_stopped)" 'changed firewall'

if [ -n "${MDNS_REPEATER:-}" ]; then
	unshare -Urn python3 "$HERE/real.py" "$MDNS_REPEATER" || FAIL=1
else
	echo 'SKIP the program itself (set MDNS_REPEATER=<built for this PC>)'
fi
exit $FAIL
