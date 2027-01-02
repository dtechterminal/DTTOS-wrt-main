#!/bin/sh
# Host test for the status lamps (packages/g2425g-leds): what each router's
# lamps show for the states of the fibre, the internet and the phone. The
# script runs one round over made-up lamps, never on a router.
#   tools/test/leds/test.sh
. "$(dirname "$0")/../apart.sh"
set -u
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-leds.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

sed "s#/usr/share/libubox/jshn.sh#$T/jshn.sh#; s#/sys/class/leds#$T/leds#; s#/var/run/leds-off#$T/off#; s#/usr/libexec/g2425g-voice/phone-state#$T/phone-state#" \
	"$TOP/packages/g2425g-leds/files/g2425g-leds.sh" > "$T/leds.sh"
# the answer of cortex.gpon is "key=value" lines here; one round, then the end
cat > "$T/jshn.sh" <<EOF
json_init() { :; }
json_load() { [ -s "$T/gpon" ]; }
json_get_var() { eval "\$1=\$(sed -n "s/^\$2=//p" "$T/gpon")"; }
sleep() { exit 0; }
EOF
for c in ubus uci; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"; done
printf '#!/bin/sh\n[ "$1" = -4 ] && cat "%s/route"\nexit 0\n' "$T" > "$T/bin/ip"
printf '#!/bin/sh\n[ -s "%s/phone" ]\n' "$T" > "$T/bin/pidof"
printf '#!/bin/sh\ncat "%s/phone"\n' "$T" > "$T/phone-state"
chmod +x "$T/bin/"* "$T/phone-state"
PATH=$T/bin:$PATH; export PATH

PASS=0; FAIL=0
# board <lamp>...: the lamps the router has, untouched so far
board() {
	rm -rf "$T/leds" "$T/off"
	for l in "$@"; do mkdir -p "$T/leds/$l"; echo "?" > "$T/leds/$l/trigger"; done
	: > "$T/gpon"; : > "$T/route"; : > "$T/phone"
}
# fibre <sync> <onu state> <1: no light>; phone [<registered> <hook> <line>]
fibre() { printf 'sync=%s\nonu_state=%s\nlos=%s\n' "$1" "$2" "$3" > "$T/gpon"; }
phone() { [ $# = 0 ] && : > "$T/phone" || printf 'registered=%s\nhook=%s\nline=%s\n' "$@" > "$T/phone"; }
lamp() {
	case $(cat "$T/leds/$1/trigger") in
	none) [ "$(cat "$T/leds/$1/brightness")" = 1 ] && echo on || echo off ;;
	timer) [ "$(cat "$T/leds/$1/delay_on")" = 1000 ] && echo slow || echo fast ;;
	*) echo untouched ;;
	esac
}
# shows <when> <lamp>=<state>...
shows() {
	w=$1; shift
	sh "$T/leds.sh" ${RUN:-} > /dev/null 2> "$T/err" || cat "$T/err"
	for p in "$@"; do
		g=$(lamp "${p%=*}")
		if [ "$g" = "${p#*=}" ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL $w: ${p%=*} is $g, not ${p#*=}"; fi
	done
}

# DASAN H660GM-A: PON green and red, AUTH red only, Internet, one phone lamp
board green:pon red:pon red:auth green:wan green:tel green:wps
shows 'H660, no fibre package' green:pon=off red:pon=off red:auth=off green:wan=off green:tel=off green:wps=untouched
fibre searching O1 1; shows 'H660, no light' green:pon=off red:pon=on red:auth=on
fibre searching O1 0; shows 'H660, light, no lock' green:pon=slow red:pon=off red:auth=on
fibre locked O3 0; shows 'H660, connecting' green:pon=slow red:pon=off red:auth=on
fibre locked O5 0; echo default > "$T/route"; shows 'H660, up' green:pon=on red:pon=off red:auth=off green:wan=on
phone 1 on idle; shows 'H660, phone registered' green:tel=on
phone 1 off idle; shows 'H660, off the hook' green:tel=slow
phone 1 on ringing; shows 'H660, ringing' green:tel=fast
phone 0 on idle; shows 'H660, not registered' green:tel=off
phone; shows 'H660, no phone service' green:tel=off
RUN=off; shows 'H660, stopped' green:pon=off red:pon=off red:auth=off green:wan=off green:tel=off green:wps=untouched; RUN=

# Nokia G-2425G
board green:pon green:auth red:los green:wan-online green:voip green:tel-1
fibre searching O1 1; phone 0 on idle; shows 'Nokia, no light' green:pon=off green:auth=off red:los=slow green:voip=off green:tel-1=on
fibre searching O1 0; shows 'Nokia, light' green:pon=slow green:auth=off red:los=off
fibre locked O3 0; shows 'Nokia, connecting' green:pon=on green:auth=slow red:los=off
fibre locked O5 0; phone 1 on idle; shows 'Nokia, up' green:pon=on green:auth=on red:los=off green:voip=on green:tel-1=on
board green:pon green:auth; : > "$T/off"; fibre locked O5 0; shows 'Nokia, lamps switched off' green:pon=untouched green:auth=untouched

# Richerlink RH821GWV-DG: PON and LOS, no AUTH, no phone
board green:pon red:los green:wan-online
fibre searching O1 1; shows 'RH821, no light' green:pon=off red:los=slow
fibre locked O3 0; shows 'RH821, connecting' green:pon=slow red:los=off
fibre locked O5 0; shows 'RH821, up' green:pon=on red:los=off

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
