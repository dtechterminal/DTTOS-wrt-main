#!/bin/sh
# Host test for WiFi on by default and the WLAN, WPS and RESET buttons:
# configs/files/lib/g2425g/wifi.sh and the scripts that use it. A fake "uci"
# over a flat file and a made-up factory record, never a router.
#   tools/test/wifi-buttons/test.sh
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
F=$TOP/configs/files
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-wifi.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/root/proc" "$T/root/dev"
DB=$T/db; LOG=$T/log; CALLS=$T/calls
export DB LOG CALLS

cat >"$T/bin/uci" <<'EOF'
#!/bin/sh
while [ "$1" = -q ]; do shift; done
c=$1; shift
case $c in
get) grep -F "$1=" "$DB" | grep -q "^" || exit 1
	awk -v k="$1=" 'index($0, k) == 1 { print substr($0, length(k) + 1); f = 1 } END { exit !f }' "$DB" ;;
show) grep "^$1\." "$DB" ;;
set) k=${1%%=*}; awk -v k="$k=" 'index($0, k) != 1' "$DB" >"$DB.n"; mv "$DB.n" "$DB"; echo "$1" >>"$DB" ;;
delete) awk -v k="$1=" 'index($0, k) != 1' "$DB" >"$DB.n"; mv "$DB.n" "$DB" ;;
commit) echo "uci commit $1" >>"$CALLS" ;;
esac
EOF
echo '#!/bin/sh
echo "$*" >>"$LOG"' >"$T/bin/logger"
for c in wifi reboot g2425g-reset sync; do
	printf '#!/bin/sh\necho "%s $*" >>"$CALLS"\n' $c >"$T/bin/$c"
done
cat >"$T/bin/ubus" <<'EOF'
#!/bin/sh
case "$*" in
*list*) echo hostapd.phy0-ap0 ;;
*wps_start*) grep -q "wps_pushbutton=1" "$DB" && echo "wps_start" >>"$CALLS" ;;
*wps_status*) echo '{"pbc_status":"Disabled"}' ;;
esac
EOF
printf '#!/bin/sh\nexit 0\n' >"$T/bin/sleep"
chmod +x "$T/bin/"*
PATH=$T/bin:$PATH; export PATH

PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); echo "PASS $1"; else FAIL=$((FAIL+1)); echo "FAIL $1 (got '$2' want '$3')"; fi; }
val() { uci -q get "wireless.$1.$2"; }
has() { grep -c "$1" "$2" 2>/dev/null; }

# ri: vendor at 0x02, LAN MAC at 0x3e, serial at 0x58 (documentation values)
ri() { # vendor(4 chars) serial(octal escapes)
	{ printf '\0\0'; printf "$1"; head -c 56 /dev/zero; printf '\002\000\136\000\253\315'; head -c 20 /dev/zero; printf "$2"; head -c 164 /dev/zero; } >"$T/root/dev/mtd12"
}
echo 'mtd12: 00040000 00020000 "ri"' >"$T/root/proc/mtd"
WIFI_ROOT=$T/root; export WIFI_ROOT

fresh() { cat >"$DB" <<'EOF'
wireless.radio0=wifi-device
wireless.radio0.band=2g
wireless.default_radio0=wifi-iface
wireless.default_radio0.device=radio0
wireless.default_radio0.network=lan
wireless.default_radio0.mode=ap
wireless.default_radio0.ssid=OpenWrt
wireless.default_radio0.encryption=none
wireless.default_radio0.disabled=1
wireless.radio1=wifi-device
wireless.radio1.band=5g
wireless.default_radio1=wifi-iface
wireless.default_radio1.device=radio1
wireless.default_radio1.network=lan
wireless.default_radio1.mode=ap
wireless.default_radio1.ssid=OpenWrt
wireless.default_radio1.encryption=none
wireless.default_radio1.disabled=1
EOF
: >"$CALLS"; : >"$LOG"; }
sed "s|/lib/g2425g/wifi.sh|$F/lib/g2425g/wifi.sh|" "$F/etc/rc.button/rfkill" >"$T/rfkill"
sed "s|/lib/g2425g/wifi.sh|$F/lib/g2425g/wifi.sh|" "$F/etc/rc.wps/40-wps_ap" >"$T/wps"
wlan() { ACTION=released sh "$T/rfkill"; }
. "$F/lib/g2425g/wifi.sh"

ri ALCL '\001\043\253\315'
eq "serial as on the label" "$(wifi_label_serial)" ALCL0123ABCD
eq "name from the LAN MAC" "$(wifi_default_name)" DTTOS-ABCD

fresh; wifi_apply_defaults; eq "defaults applied" $? 0
for i in 0 1; do
	eq "radio$i name" "$(val default_radio$i ssid)" DTTOS-ABCD
	eq "radio$i WPA2" "$(val default_radio$i encryption)" psk2
	eq "radio$i password" "$(val default_radio$i key)" ALCL0123ABCD
	eq "radio$i on" "$(val default_radio$i disabled)" ""
	eq "radio$i WPS" "$(val default_radio$i wps_pushbutton)" 1
done
eq "password not logged" "$(has ALCL0123ABCD "$LOG")" 0
wifi_apply_defaults; eq "second run changes nothing" $? 1

# never open: no readable serial leaves WiFi off
for bad in 'ALCL:\377\377\377\377' 'ALCL:\0\0\0\0' '\377\377\377\377:\001\043\253\315'; do
	ri "${bad%%:*}" "${bad#*:}"; fresh; wifi_apply_defaults
	eq "bad record $bad: nothing changed" "$?-$(val default_radio0 disabled)-$(val default_radio0 ssid)" 1-1-OpenWrt
done
mv "$T/root/dev/mtd12" "$T/x"; echo > "$T/root/proc/mtd"; fresh; wifi_apply_defaults
eq "no factory record: WiFi stays off" "$?-$(val default_radio1 disabled)" 1-1
wlan; eq "button never opens an open network" "$(val default_radio0 disabled)-$(val default_radio0 encryption)" 1-none
mv "$T/x" "$T/root/dev/mtd12"; echo 'mtd12: 00040000 00020000 "ri"' >"$T/root/proc/mtd"
ri ALCL '\001\043\253\315'

# another router: its label.sh names the place (here the MAC base at 10, the
# LAN 7 above it, and the serial as text at 80)
other() { # serial text
	{ head -c 10 /dev/zero; printf '\002\000\136\000\253\377'; head -c 64 /dev/zero; printf "$1"; head -c 164 /dev/zero; } >"$T/root/dev/mtd1"
}
mkdir -p "$T/root/lib/g2425g"; echo 'mtd1: 00040000 00020000 "dzs"' >>"$T/root/proc/mtd"
printf "%s\n" WIFI_RI_PART=dzs "WIFI_RI_VENDOR='80 4'" "WIFI_RI_SERIAL='84 8'" "WIFI_RI_MAC='10 6'" WIFI_RI_MAC_ADD=7 >"$T/root/lib/g2425g/label.sh"
at() { (. "$F/lib/g2425g/wifi.sh"; "$@"); }
other ABCD0123CDEF
eq "label.sh: serial" "$(at wifi_label_serial)" ABCD0123CDEF
eq "label.sh: name, with a carry" "$(at wifi_default_name)" DTTOS-AC06
for bad in 'ABCD0123CDE\377' 'ABCD0123 DEF' 'ABCD\0\0\0\0\0\0\0\0' '\377\377\377\3770123CDEF'; do
	other "$bad"; fresh; at wifi_apply_defaults
	eq "label.sh: bad serial $bad: WiFi stays off" "$?-$(val default_radio0 disabled)" 1-1
done
rm -r "$T/root/lib"

# the owner's networks are left alone
fresh; uci set wireless.default_radio0.ssid=Home; uci set wireless.default_radio0.encryption=psk2; uci set wireless.default_radio0.key=ownersecret
wifi_apply_defaults
eq "own network untouched" "$(val default_radio0 ssid)-$(val default_radio0 key)-$(val default_radio0 disabled)" Home-ownersecret-1

# WLAN button
fresh; wlan
eq "button on an untouched router: on, with a password" "$(val default_radio0 disabled)-$(val default_radio0 encryption)" -psk2
wlan; eq "second press: radios off" "$(val radio0 disabled)-$(val radio1 disabled)" 1-1
eq "networks keep their own setting" "$(val default_radio0 disabled)" ""
wlan; eq "third press: on again" "$(val radio0 disabled)-$(val radio1 disabled)" -
eq "WiFi told each time" "$(has '^wifi up' "$CALLS")" 3
eq "committed each time" "$(has 'uci commit wireless' "$CALLS")" 3
: >"$CALLS"; ACTION=pressed sh "$T/rfkill"; eq "nothing on the way down" "$(cat "$CALLS")" ""
# both the radio and the network off, as releases until v2026.12.68 left them
fresh; for i in 0 1; do uci set wireless.radio$i.disabled=1; done
wlan; eq "old first-boot settings: on" "$(val radio0 disabled)-$(val default_radio0 disabled)-$(val default_radio0 key)" --ALCL0123ABCD
# one network off by choice stays off
fresh; wifi_apply_defaults; uci set wireless.default_radio1.disabled=1; wlan; wlan
eq "a network off by choice stays off" "$(val default_radio0 disabled)-$(val default_radio1 disabled)" -1

# WPS button
wps() { SEEN=$1 ACTION=released sh "$T/wps"; r=$?; i=0; while [ $i -lt 100 ] && ! [ -s "$LOG" ]; do i=$((i+1)); /bin/sleep 0.05; done; return $r; }
fresh; wifi_apply_defaults; : >"$LOG"; wps 0; /bin/sleep 0.2
eq "WPS starts" "$(has wps_start "$CALLS")" 1
eq "WPS: no reload where it is allowed" "$(has 'wifi reload' "$CALLS")" 0
fresh; wifi_apply_defaults; uci delete wireless.default_radio0.wps_pushbutton; uci delete wireless.default_radio1.wps_pushbutton; : >"$LOG"; wps 1; /bin/sleep 0.2
eq "WPS allowed on the press" "$(val default_radio0 wps_pushbutton)-$(has 'wifi reload' "$CALLS")-$(has wps_start "$CALLS")" 1-1-1
fresh; : >"$LOG"; wps 0; eq "WPS with WiFi off does nothing" "$(cat "$CALLS")" ""
wps 3; eq "long press is left to the client script" $? 1
for e in none sae owe; do
	fresh; wifi_apply_defaults; for i in 0 1; do uci delete wireless.default_radio$i.wps_pushbutton; uci set wireless.default_radio$i.encryption=$e; done
	wifi_allow_wps; eq "no WPS for $e" $? 1
done
fresh; wifi_apply_defaults; for i in 0 1; do uci delete wireless.default_radio$i.wps_pushbutton; uci set wireless.default_radio$i.network=guest; done
wifi_allow_wps; eq "no WPS for guests" $? 1

# RESET button
printf 'x /overlay ubifs\n' >"$T/mounts"; mkdir -p "$T/lib"; : >"$T/lib/functions.sh"; echo 'set_state() { echo "led $1" >>"$CALLS"; }' >"$T/diag.sh"
sed "s|/proc/mounts|$T/mounts|; s|/lib/functions.sh|$T/lib/functions.sh|; s|/etc/diag.sh|$T/diag.sh|; s|/dev/kmsg|$T/kmsg|; s|/usr/sbin/g2425g-reset|g2425g-reset|" "$F/etc/rc.button/reset" >"$T/reset"
rst() { : >"$CALLS"; ACTION=$1 SEEN=${2:-} sh "$T/reset"; r=$?; /bin/sleep 0.2; return $r; }
rst pressed; eq "reset: asks for the 5 second mark" $? 5
rst timeout 5; eq "reset: LED at 5 seconds" "$(cat "$CALLS")" "led failsafe"
for n in 0 1 4; do rst released $n; eq "reset after $n s: restart only" "$(has '^reboot' "$CALLS")-$(has g2425g-reset "$CALLS")" 1-0; done
eq "  and the log says how long it was held" "$(cat "$T/kmsg")" "reset button: held for 4 s, restarting only (5 s erase the settings)"
rst released 5; eq "reset after 5 s: the factory reset (tools/test/factory-reset)" "$(tr '\n' ,  <"$CALLS")" "g2425g-reset button,"
: >"$T/mounts"; rst released 9; eq "reset without an overlay erases nothing" "$(cat "$CALLS")" ""

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
