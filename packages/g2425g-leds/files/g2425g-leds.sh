#!/bin/sh
# G-2425G status LEDs, polled every 5 s:
#   LINK     (green:pon)        on: GPON downstream locked   blink: searching
#   AUTH     (green:auth)       on: ONU in O5                blink: O2-O4
#   LOS      (red:los)          blink: the fibre is in use and has no light
#   INTERNET (green:wan-online) on: a default route exists
#   VOIP     (green:voip)       on: a SIP account is registered
#   TEL1     (green:tel-1)      on: line ready  blink: off-hook or in a call
# Writes only on change. While /var/run/leds-off exists (LED button) nothing
# is touched, and everything is redrawn when it goes away. LEDs that a uci
# "led" section in /etc/config/system configures are left to /etc/init.d/led.
# Other boards: an LED the board does not have is skipped, and the INTERNET
# and phone LEDs fall back to the names the DASAN H660GM-A's device tree
# gives them (green:wan, green:tel). Without an AUTH LED the PON one tells the
# registration (on: O5, blink: light but not registered), and with a LOS LED it
# stays off while there is no light. Two more that the H660GM-A has:
#   PON red  (red:pon)          on: the fibre is in use and has no light (the
#                               other colour of green:pon, off meanwhile)
#   AUTH red (red:auth)         on: the fibre is in use and the ONU is not in O5
# Its phone has one LED: without a VOIP one, TEL is on only while a SIP account
# is registered, and blinks as always.
# "g2425g-leds off" turns the LEDs below off once and exits (the init
# script's stop).

. /usr/share/libubox/jshn.sh

D=/sys/class/leds
FLAG=/var/run/leds-off
# the LEDs this poller drives, the one list of them
NET=green:wan-online
TEL=green:tel-1
[ -d "$D/$NET" ] || NET=green:wan
[ -d "$D/$TEL" ] || TEL=green:tel
LEDS="green:pon red:pon green:auth red:auth red:los $NET green:voip $TEL"
# the phone's state, by the phone service's own rules (g2425g-voice)
# VOIP/TEL1 follow the phone service's own rules (g2425g-voice 1.0-r20 and
# later ship phone-state); without it both stay off
PHONE_STATE=/usr/libexec/g2425g-voice/phone-state
CLAIMED=" $(uci -q show system | sed -n "s/.*\.sysfs='\(.*\)'$/\1/p" | tr '\n' ' ') "

led() { # led <name> off|on|slow|fast
	local l=$D/$1 k d
	[ -d "$l" ] || return 0
	case "$CLAIMED" in *" $1 "*) return 0 ;; esac
	k=$(echo "$1" | tr -c 'a-z0-9\n' '_')
	eval "[ \"\$S_$k\" = \"$2\" ]" && return 0
	eval "S_$k=$2"
	case $2 in
	off|on)
		echo none > "$l/trigger"
		[ "$2" = on ] && echo 1 > "$l/brightness" || echo 0 > "$l/brightness"
		;;
	slow|fast)
		[ "$2" = slow ] && d=1000 || d=250
		echo timer > "$l/trigger"
		echo $d > "$l/delay_on"
		echo $d > "$l/delay_off"
		;;
	esac
}

forget() {
	local l k
	for l in $LEDS; do
		k=$(echo "$l" | tr -c 'a-z0-9\n' '_')
		eval "S_$k="
	done
}

gpon() {
	local sync onu nolight link=off auth=off los=off dark=off refused=off
	[ -d "$D/green:pon" ] || return 0
	json_init
	json_load "$(ubus -t 2 call cortex.gpon status 2>/dev/null)" 2>/dev/null && {
		json_get_var sync sync
		json_get_var onu onu_state
		json_get_var nolight los
	}
	case "$sync" in
	locked) link=on ;;
	searching) link=slow ;;
	esac
	case "$onu" in
	O5) auth=on ;;
	O2|O3|O4) auth=slow ;;
	esac
	# no sync at all: the fibre is not in use. jshn gives a JSON true as 1
	[ -n "$sync" ] && [ "$nolight" = 1 ] && los=slow dark=on
	[ -n "$sync" ] && [ "$onu" != O5 ] && refused=on
	if [ ! -d "$D/green:auth" ] && [ "$sync" = locked ]; then
		[ "$onu" = O5 ] || link=slow
	fi
	if [ -d "$D/red:los" ] || [ -d "$D/red:pon" ]; then
		[ "$los" = off ] || link=off
	fi
	led green:pon $link
	led red:pon $dark
	led green:auth $auth
	led red:auth $refused
	led red:los $los
}

internet() {
	if [ -n "$(ip -4 route show default 2>/dev/null)$(ip -6 route show default 2>/dev/null)" ]; then
		led $NET on
	else
		led $NET off
	fi
}

# VOIP: a SIP account is registered and its server still answers, TEL1:
# line 0's hook and state, both from $PHONE_STATE (g2425g.voice: Asterisk
# keeps a registration "Registered" until the next refresh after the link
# to the server is gone; reachable() there decides when that counts)
phone() {
	local k v registered hook state voip=off tel=off
	if pidof asterisk >/dev/null && [ -x "$PHONE_STATE" ]; then
		while IFS='=' read -r k v; do
			case "$k" in
			registered) registered=$v ;;
			hook) hook=$v ;;
			line) state=$v ;;
			esac
		done <<EOF
$("$PHONE_STATE" 2>/dev/null)
EOF
		if [ -n "$hook" ]; then
			if [ "$hook" = off ]; then
				tel=slow
			elif [ "$state" = idle ]; then
				tel=on
			else
				tel=fast
			fi
		fi
		[ "$registered" = 1 ] && voip=on
		[ ! -d "$D/green:voip" ] && [ "$tel" = on ] && tel=$voip
	fi
	led green:voip $voip
	led $TEL $tel
}

if [ "$1" = off ]; then
	for l in $LEDS; do
		led "$l" off
	done
	exit 0
fi

n=0
while :; do
	if [ -e "$FLAG" ]; then
		forget
	else
		internet
		phone
		[ $((n % 2)) -eq 0 ] && gpon
	fi
	n=$((n + 1))
	sleep 5
done
