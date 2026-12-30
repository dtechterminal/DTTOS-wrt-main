#!/bin/sh
# The netifd protocol handler and pppd's ip-up script against small stand-ins
# of netifd's shell library and ppp.sh.
set -e
here=$(cd "$(dirname "$0")" && pwd)
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
mkdir -p "$t/lib/functions" "$t/lib/netifd/proto" "$t/bin"
bad=0
ok() { if eval "$1"; then n=$((${n:-0} + 1)); else echo "FAIL: $2" >&2; bad=1; fi; }

: > "$t/lib/functions.sh"; : > "$t/lib/functions/network.sh"
# json values are shell variables J_<name>, options go to $CONF
cat > "$t/lib/netifd/netifd-proto.sh" <<'X'
json_add_string() { eval "J_$1=\$2"; echo "$1=$2"; }
json_add_boolean() { json_add_string "$@"; }
json_get_var() { eval "$1=\$J_$2"; }
proto_config_add_string() { echo "opt $1"; }
proto_init_update() { echo "update $*"; }
proto_set_keep() { echo "keep $1"; }
proto_add_data() { echo "data{"; }
proto_close_data() { echo "}"; }
proto_send_update() { echo "send $1"; }
proto_add_ipv4_address() { echo "ADDRESS $*"; }
proto_notify_error() { echo "error $*"; }
proto_block_restart() { echo "block $1"; }
init_proto() { P=$1 C=$2 I=$3; J_pppd_options=$OPTS; }
add_protocol() { if [ "$C" = dump ]; then "proto_$1_init_config"; else "proto_$1_$C" "$I" pon0.100; fi; echo "added $1"; }
X
cat > "$t/lib/netifd/proto/ppp.sh" <<'X'
[ -n "$INCLUDE_ONLY" ] || { echo "ppp.sh ran as itself"; exit 1; }
proto_pppoe_init_config() { echo "opt username"; }
proto_pppoe_setup() { json_get_var o pppd_options; echo "setup $1 $2 options:$o"; }
proto_pppoe_teardown() { echo "teardown $1"; }
[ -n "$INCLUDE_ONLY" ] || add_protocol pppoe
X
printf '#!/bin/sh\necho 6051\n' > "$t/bin/ucode"; chmod 755 "$t/bin/ucode"
for f in pppoept.sh pppoept-up; do
	d=$t/lib/netifd; [ $f = pppoept-up ] || d=$d/proto
	sed "s|\. /lib/|. $t/lib/|; s|/usr/sbin/pppd|/bin/sh|" "$here/../files/$f" > "$d/$f"
done
cd "$t/lib/netifd/proto"
run() { PATH=$t/bin:$PATH OPTS=$1 sh ./pppoept.sh pppoept "$2" wan; }

out=$(run '' dump)
ok '[ "$out" = "opt username
opt downstream
added pppoept" ]' "options: those of PPPoE and downstream, one protocol only"
out=$(run 'debug' setup)
ok 'echo "$out" | grep -qx "setup wan pon0.100 options:debug ip-up-script /lib/netifd/pppoept-up"' "the owner's pppd options kept, our ip-up script last"
for w in ip6table=6051 delegate=0 peerdns=0 sourcefilter=0; do
	ok 'echo "$out" | grep -qx "$w"' "setup: $w"
done
ok 'run "" teardown | grep -qx "teardown wan"' "teardown"
printf '#!/bin/sh\nexit 1\n' > "$t/bin/ucode"
out=$(run '' setup || :)
ok 'echo "$out" | grep -q "^block wan" && ! echo "$out" | grep -q "^setup"' "without the module: no session with the wrong table"

out=$(IFNAME=pppoept-wan IPLOCAL=192.0.2.77 IPREMOTE=198.51.100.1 DNS1=198.51.100.53 DNS2='' sh "$t/lib/netifd/pppoept-up" a b c d e wan)
ok '! echo "$out" | grep -q ADDRESS' "ip-up: no address for netifd"
ok 'echo "$out" | grep -qx "pt_x=192.0.2.77" && echo "$out" | grep -qx "pt_dns1=198.51.100.53" && echo "$out" | grep -q "^pt_session=[0-9]"' "ip-up: the address as data"
ok 'echo "$out" | grep -qx "update pppoept-wan 1 1" && echo "$out" | grep -qx "keep 1" && echo "$out" | grep -qx "send wan"' "ip-up: up, kept, sent for wan"
[ $bad = 0 ] && echo "netifd protocol: ${n:-0} passed"
exit $bad
