#!/bin/sh
# Host test of the factory reset: configs/files/usr/sbin/g2425g-reset, the
# /sbin/firstboot in front of it, its rpcd plugin and what it checks at the
# next start. A made-up root folder and stand-ins for the programs of a router,
# never a router or the settings of this computer.
#   tools/test/factory-reset/test.sh
# The plugin needs UCODE_HOST (OpenWrt's staging_dir/hostpkg) or UCODE.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
F=$TOP/configs/files
T=$(mktemp -d "${TMPDIR:-/tmp}/factory-reset.XXXXXX")
trap 'rm -rf "$T"' EXIT
R=$T/r CALLS=$T/calls
export T R CALLS RESET_ROOT="$R" RESET_REBOOT="$T/bin/reboot" RESET_STEP=1 RESET_WAIT_MAX=3 RESET_DHCP_MAX=1 RESET_LEASE_WAIT=0
mkdir -p "$T/bin"
PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "PASS $1"; else FAIL=$((FAIL + 1)); echo "FAIL $1 (got '$2', want '$3')"; fi; }
bin() { cat >"$T/bin/$1"; chmod +x "$T/bin/$1"; }

for c in logger sync reboot sleep; do echo "echo \"$c \$*\" >>\"\$CALLS\"" | bin $c; done
echo ': >"$T/rebooted"; echo "reboot $*" >>"$CALLS"' | bin reboot
# what fstools does: leaves folders with a dot in front, and always says 0
bin factoryreset <<'E'
echo "factoryreset $*" >>"$CALLS"
[ -e "$T/stuck" ] || for f in "$R"/overlay/upper/*; do rm -rf "$f"; done
exit 0
E
# a flash that refuses: nothing below upper can be deleted
bin rm <<'E'
case "$*" in *overlay/upper*) [ ! -e "$T/stuck" ] || exit 1 ;; esac
exec /bin/rm "$@"
E
bin ubus <<'E'
case "$*" in
*g2425g.slot*) [ ! -e "$T/slot" ] || cat "$T/slot" ;;
*interface.lan*) echo '{"up":true}' ;;
esac
[ ! -e "$T/good-after" ] || { n=$(cat "$T/good-after"); [ "$n" -gt 0 ] && echo $((n - 1)) >"$T/good-after" || sed -i 's/"active":0/"active":1/' "$T/slot"; }
[ -e "$T/slot" ] || case "$*" in *slot*) exit 4 ;; esac
E
# only the two forms that are used
bin jsonfilter <<'E'
i=$(cat ${2:+$([ "$1" != -i ] || echo "$2")} 2>/dev/null)
case "$*" in
*available*) echo "$i" | sed -n 's/.*"available":\([a-z]*\).*/\1/p' ;;
*record.active*) echo "$i" | sed -n 's/.*"active":\([0-9]*\).*/\1/p' ;;
*next_slot*) echo "$i" | sed -n 's/.*"next_slot":"\([AB]\)".*/\1/p' ;;
*ssids*key*) echo "$i" | sed -n 's/.*"key":"\([^"]*\)".*/\1/p' ;;
*@.up*) echo true ;;
esac
E
echo 'cat "$T/ignore" 2>/dev/null' | bin uci
echo '[ -e "$T/dnsmasq" ]' | bin pidof
bin ip <<'E'
case "$*" in *neigh*) cat "$T/neigh" 2>/dev/null ;; *) echo "ip $*" >>"$CALLS" ;; esac
E
PATH=$T/bin:$PATH; export PATH
# all of them are shell
for f in "$T/bin/"*; do sed -i '1i #!/bin/sh' "$f"; done

fresh() {
	/bin/rm -rf "$R" "$T/slot" "$T/stuck" "$T/good-after" "$T/ignore" "$T/dnsmasq" "$T/neigh" "$T/rebooted"
	mkdir -p "$R/dev" "$R/tmp" "$R/proc/net" "$R/etc/init.d" "$R/lib/preinit" "$R/lib/g2425g" "$R/rom/etc" "$R/sys/fs/pstore" \
		"$R/var/etc" "$R/var/run/dnsmasq.dhcp-probe" "$R/overlay/upper/etc/config" "$R/overlay/upper/root/.ssh" "$R/overlay/upper/.own"
	echo 1 >"$R/overlay/upper/etc/config/network"; echo 1 >"$R/overlay/upper/root/.ssh/id"; echo 1 >"$R/overlay/upper/.own/x"
	echo '/dev/ubi0_3 /overlay ubifs rw,noatime 0 0' >"$R/proc/mounts"
	echo 'pi_ip=192.168.1.254' >"$R/lib/preinit/00_preinit.conf"
	echo '{}' >"$R/etc/board.json"
	: >"$R/dev/kmsg"; : >"$CALLS"
	for p in lan1 lan2; do mkdir -p "$R/sys/class/net/$p" "$R/sys/class/net/br-lan/brif/$p"; echo 0 >"$R/sys/class/net/$p/carrier"; done
	mkdir -p "$R/sys/class/net/wl0/phy80211" "$R/sys/class/net/br-lan/brif/wl0"; echo 1 >"$R/sys/class/net/wl0/carrier"
	echo 1 >"$R/sys/class/net/lan2/carrier"
	echo '  sl  local_address' >"$R/proc/net/udp"
	printf '#!/bin/sh\necho "dnsmasq $*" >>"$CALLS"\n[ ! -e "$T/heals" ] || serve\n' >"$R/etc/init.d/dnsmasq"; chmod +x "$R/etc/init.d/dnsmasq"
}
bin serve <<'E'
#!/bin/sh
echo 'dhcp-range=set:lan,192.168.1.100,192.168.1.249,255.255.255.0,12h' >"$R/var/etc/dnsmasq.conf.cfg01"
echo '  99: 00000000:0043 00000000:0000 07' >>"$R/proc/net/udp"
E
reset() { sh "$F/usr/sbin/g2425g-reset" "$@"; }
get() { reset status | sed -n "s/^$1=//p"; }
left() { find "$R/overlay/upper" ! -type d 2>/dev/null | wc -l | tr -d ' '; }
# what it did to the router, in order
did() { grep -v '^logger\|^sleep\|^sync' "$CALLS" | tr '\n' ,; }
said() { grep -c "$1" "$CALLS"; }

# status
fresh
eq "status" "$(reset status | tr '\n' ' ')" "possible=1 wait=0 address=192.168.1.254 dhcp=1 wifi=0 "
echo 'pi_ip=10.0.0.1' >"$R/lib/preinit/00_preinit.conf"; eq "the address is the image's" "$(get address)" 10.0.0.1
echo '{"wlan":{"defaults":{"ssids":{"all":{"key":"x"}}}}}' >"$R/etc/board.json"; eq "WiFi with the image's password" "$(get wifi)" 1
echo '/dev/ubi0_3 /overlay ubifs ro,noatime 0 0' >"$R/proc/mounts"; eq "flash cannot be written: not possible" "$(get possible)" 0
echo 'x / squashfs ro 0 0' >"$R/proc/mounts"; eq "no settings on flash: not possible" "$(get possible)" 0
slot() { echo "{\"available\":true,\"record\":{\"active\":$1},\"next_slot\":\"$2\"}" >"$T/slot"; }
slot 0 B; eq "firmware being checked, in slot B" "$(get wait)" 1
slot 1 A; eq "firmware being checked, in slot A" "$(get wait)" 1
slot 1 B; eq "kept" "$(get wait)" 0
slot 0 A; eq "kept, in slot A" "$(get wait)" 0
echo '{"available":false}' >"$T/slot"; eq "no second firmware" "$(get wait)" 0
# the image with a key: no DHCP, no WiFi, on purpose
fresh; mkdir -p "$R/rom/etc/uci-defaults"; cp "$F/etc/uci-defaults/99-g2425g-slotb-test" "$R/rom/etc/uci-defaults/"
echo 'g2425g_flavour() { echo dev; }' >"$R/lib/g2425g/flavour.sh"; echo 'wifi_label_serial() { echo ALCL0123ABCD; }' >"$R/lib/g2425g/wifi.sh"
eq "image with a key" "$(get dhcp)-$(get wifi)" 0-0
echo 'g2425g_flavour() { echo release; }' >"$R/lib/g2425g/flavour.sh"; eq "same router, release image" "$(get dhcp)-$(get wifi)" 1-1
/bin/rm "$R/rom/etc/uci-defaults/"*; echo '# no wifi_apply_defaults here' >"$R/rom/etc/uci-defaults/99-other"
eq "another router whose WiFi starts off" "$(get dhcp)-$(get wifi)" 1-0
echo '	wifi_apply_defaults' >"$R/rom/etc/uci-defaults/99-other"; eq "another router whose WiFi starts on" "$(get dhcp)-$(get wifi)" 1-1

# erase and run
fresh; reset erase test; eq "erase" "$?-$(left)-$(did)" "0-0-factoryreset -y,"
eq "said in both logs" "$(said 'all settings erased')-$(grep -c 'g2425g-reset: all settings erased' "$R/dev/kmsg")" 1-1
fresh; reset run test; eq "run: erase, then a clean restart first" "$?-$(left)-$(did)" "0-0-factoryreset -y,reboot ,reboot -f,"
fresh; : >"$T/stuck"; reset run test; eq "could not be erased: no restart" "$?-$(did)" "1-factoryreset -y,"
eq "and says why" "$(get failed)" "3 files could not be deleted"
/bin/rm "$T/stuck"; reset erase test; eq "the next try clears that" "$(get failed)" ""
fresh; echo 'x /overlay ubifs ro 0 0' >"$R/proc/mounts"; reset run test
eq "read-only flash: nothing touched, no restart" "$?-$(left)-$(did)" 1-3-

# the button waits for the end of the check, but not for ever
fresh; reset button; eq "button" "$(left)-$(said '^sleep 1$')-$(did)" "0-0-factoryreset -y,reboot ,reboot -f,"
fresh; slot 0 B; echo 2 >"$T/good-after"; reset button; eq "button during the check: after it" "$(left)-$([ "$(said '^sleep 1$')" -ge 1 ] && echo waited)" 0-waited
fresh; slot 0 B; reset button; eq "button, and the check never ends" "$(left)-$(said '^sleep 1$')" 0-3

# firstboot: LuCI's page and TR-069
sed "s|/usr/sbin/g2425g-reset|g2425g-reset|; s|/sbin/factoryreset|factoryreset|" "$F/sbin/firstboot" >"$T/firstboot"
echo 'echo "g2425g-reset $1" >>"$CALLS"' | bin g2425g-reset; sed -i '1i #!/bin/sh' "$T/bin/g2425g-reset"
fb() { : >"$CALLS"; sh "$T/firstboot" "$@" </dev/null; did; }
eq "firstboot -r -y (LuCI)" "$(fb -r -y)" "g2425g-reset run,"
eq "firstboot -y -r" "$(fb -y -r)" "g2425g-reset run,"
eq "firstboot -y (TR-069)" "$(fb -y)" "g2425g-reset erase,"
eq "firstboot asks, as before" "$(fb)" "factoryreset ,"
eq "firstboot -k, as before" "$(fb -y -k)" "factoryreset -y -k,"

# the next start
sed "s|/tmp/|$R/tmp/|" "$F/etc/uci-defaults/00-g2425g-new-settings" >"$T/new"
fresh; sh "$T/new"; eq "new settings are marked" "$([ -e "$R/tmp/g2425g-new-settings" ] && echo yes)" yes
fresh; echo 1 >"$T/ignore"; sh "$T/new"; eq "an update is not" "$([ -e "$R/tmp/g2425g-new-settings" ] && echo yes)" ""
asked() { printf '\001\000<5>g2425g-reset: all settings erased\n' >"$R/sys/fs/pstore/dmesg-ramoops-0"; }
new() { fresh; : >"$R/tmp/g2425g-new-settings"; : >"$T/dnsmasq"; }
fresh; reset check; eq "a usual start: nothing to say" "$(cat "$CALLS")" ""
fresh; asked; reset check; eq "old settings after a reset" "$(said 'ERROR: the old settings are still there')-$(did)" 1-
new; asked; serve; reset check; eq "new settings, DHCP runs" "$(said 'settings are new')-$(said 'DHCP runs on')-$(said ERROR)" 1-1-0
eq "the computer on LAN 2 gets its link anew, WiFi not" "$(did)" "ip link set lan2 down,ip link set lan2 up,"
new; serve; echo lease >"$R/tmp/dhcp.leases"; reset check; eq "not when somebody has an address" "$(did)" ""
new; serve; echo '192.168.1.7 lladdr 02:00:5e:00:53:01 REACHABLE' >"$T/neigh"; reset check; eq "nor with one set by hand" "$(did)" ""
new; echo 1 >"$T/ignore"; reset check; eq "DHCP off on purpose stays off" "$(did)-$(said 'off in this image')-$(said ERROR)" -1-0
new; echo 1 >"$R/var/run/dnsmasq.dhcp-probe/br-lan.dhcp"; reset check; eq "never a second DHCP server" "$(did)-$(said 'another DHCP server')-$(said ERROR)" -1-0
new; : >"$T/heals"; reset check; /bin/rm "$T/heals"; eq "no DHCP: started again, once" "$(did)-$(said 'no address range')-$(said 'DHCP runs on')" "dnsmasq restart,ip link set lan2 down,ip link set lan2 up,-1-1"
new; /bin/rm "$T/dnsmasq"; reset check; eq "still none: the log says so" "$(did)-$(said 'still no DHCP on the LAN: dnsmasq does not run')" "dnsmasq restart,-1"

# the web UI's plugin
UCODE=${UCODE:-${UCODE_HOST:-$TOP/openwrt/staging_dir/hostpkg}/bin/ucode}
if [ -x "$UCODE" ]; then
	LIB=$(dirname "$(dirname "$UCODE")")/lib/ucode
	export ASAN_OPTIONS=detect_leaks=0
	printf '#!/bin/sh\nexec sh "%s" "$@"\n' "$F/usr/sbin/g2425g-reset" | bin g2425g-reset
	sed "s|/usr/sbin/g2425g-reset|$T/bin/g2425g-reset|; s|/tmp/g2425g-reset|$R/tmp/g2425g-reset|g" "$F/usr/share/rpcd/ucode/g2425g-reset.uc" >"$T/plugin.uc"
	# the program gets only the environment it is given, as with the real uloop
	mkdir "$T/lib"
	cat >"$T/lib/uloop.uc" <<'E'
export function process(cmd, args, env, done) {
	const q = (s) => "'" + join("'\\''", split(s, "'")) + "'";
	const e = [];

	for (let k, v in env)
		if (match(k, /^[A-Za-z_]+$/))
			push(e, q(k + '=' + v));
	done(system(`env -i ${join(' ', e)} ${cmd} ${join(' ', map(args, (a) => q(a)))}`));
	return true;
};
E
	cat >"$T/call.uc" <<'E'
const o = loadfile(ARGV[0], { raw_mode: true })()['g2425g.reset'];
const later = {};
let answer;
const r = o[ARGV[1]].call({ args: ARGV[2] ? json(ARGV[2]) : {}, reply: (a) => { answer = a; }, defer: () => later });
printf('%J\n', r === later ? answer : r);
E
	rpc() { "$UCODE" -L "$T/lib/*.uc" -L "$LIB/*.so" "$T/call.uc" "$T/plugin.uc" "$@"; }
	done_() { i=0; while [ ! -e "$T/rebooted" ] && [ $i -lt 40 ]; do /bin/sleep 0.05; i=$((i + 1)); done; }
	fresh; eq "rpc status" "$(rpc status | tr -d ' ')" '{"possible":true,"wait":false,"address":"192.168.1.254","dhcp":true,"wifi":false,"failed":null}'
	eq "rpc run without the tick" "$(rpc run | tr -d ' ')-$(left)" '{"ok":false,"message":"notconfirmed"}-3'
	eq "rpc run" "$(rpc run '{"confirm":true}' | tr -d ' ')" '{"ok":true,"address":"192.168.1.254"}'
	done_; eq "  erased and restarted" "$(left)-$(grep -c '^reboot $' "$CALLS")" 0-1
	fresh; slot 0 B; eq "rpc run during the check" "$(rpc run '{"confirm":true}' | grep -c 'still checking')-$(left)" 1-3
	fresh; echo 'x /overlay ubifs ro 0 0' >"$R/proc/mounts"; eq "rpc run on a read-only flash" "$(rpc run '{"confirm":true}' | grep -c 'no settings on the flash')-$(left)" 1-3
else
	echo "SKIP: no host ucode at $UCODE"
fi

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
