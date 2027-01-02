# WiFi on by default, and what the WLAN and WPS buttons do. Sourced by
# uci-defaults/99-g2425g-slotb-test, hotplug.d/ieee80211/20-g2425g-wifi,
# rc.button/rfkill and rc.wps/40-wps_ap. Host test: tools/test/wifi-buttons.
#
# A new router (or one after a factory reset) sends WiFi right away: name
# DTTOS-<last 4 digits of the LAN MAC>, WPA2, and as password the serial
# number on the label, as the "ri" factory record holds it (vendor ID and 8
# hex digits, e.g. ALCL0123ABCD). Never an open network: root has no password
# until one is set. A router whose serial cannot be read keeps WiFi off.
#
# Only OpenWrt's own untouched default network is ever renamed: disabled, open
# and called "OpenWrt". The owner's networks are not touched.
#
# Another router keeps these in another place: its /lib/g2425g/label.sh (from
# the child repository's device/files) sets the WIFI_RI_* below.
#
# Test hook (host only): WIFI_ROOT is put before /proc, /dev and /lib.

# "ri" fields: offset and length (also in cwmp-dm.uc and ims-identity.uc)
WIFI_RI_PART=ri
WIFI_RI_VENDOR='2 4'
# 4 bytes, or the 8 hex digits as text
WIFI_RI_SERIAL='88 4'
WIFI_RI_MAC='62 6'
# the LAN MAC is this much above the one in the record
WIFI_RI_MAC_ADD=0
[ ! -r "${WIFI_ROOT:-}/lib/g2425g/label.sh" ] || . "${WIFI_ROOT:-}/lib/g2425g/label.sh"
# set in /etc/config/system on routers that started with WiFi on by default
WIFI_NEW='system.@system[0].g2425g_wifi'

wifi_log() { logger -t wifi "$*"; }

# the factory record's device
wifi_ri_dev() {
	local n
	n=$(sed -n 's/^mtd\([0-9]*\): [0-9a-f]* [0-9a-f]* "'"$WIFI_RI_PART"'"$/\1/p' "${WIFI_ROOT:-}/proc/mtd" 2>/dev/null)
	case $n in ''|*[!0-9]*) return 1 ;; esac
	echo "${WIFI_ROOT:-}/dev/mtd$n"
}

# wifi_ri SKIP COUNT: bytes of the factory record as hex
wifi_ri() {
	local dev
	dev=$(wifi_ri_dev) || return 1
	hexdump -v -s "$1" -n "$2" -e '1/1 "%02X"' "$dev"
}

# the serial number on the label, or nothing and 1
wifi_label_serial() {
	local vendor serial
	vendor=$(wifi_ri $WIFI_RI_VENDOR) || return 1
	serial=$(wifi_ri $WIFI_RI_SERIAL) || return 1
	case $WIFI_RI_SERIAL in
	*' 8')
		echo "$serial" | grep -Eqx '(3[0-9]|4[1-6]){8}' || return 1
		serial=$(dd if="$(wifi_ri_dev)" bs=1 skip="${WIFI_RI_SERIAL% *}" count=8 2>/dev/null) ;;
	esac
	case $serial in ????????) ;; *) return 1 ;; esac
	case $serial in 00000000|FFFFFFFF) return 1 ;; esac
	# four letters or digits
	echo "$vendor" | grep -Eqx '(3[0-9]|4[1-9A-F]|5[0-9A]){4}' || return 1
	echo "$(dd if="$(wifi_ri_dev)" bs=1 skip="${WIFI_RI_VENDOR% *}" count="${WIFI_RI_VENDOR#* }" 2>/dev/null)$serial"
}

wifi_default_name() {
	local mac
	mac=$(wifi_ri $WIFI_RI_MAC)
	case $mac in
	????????????) printf 'DTTOS-%04X\n' $(((0x${mac#????????} + WIFI_RI_MAC_ADD) & 0xffff)) ;;
	*) echo DTTOS ;;
	esac
}

wifi_sections() { # $1: wifi-device or wifi-iface
	uci -q show wireless | sed -n "s/^wireless\.\([^.=]*\)=$1\$/\1/p"
}

wifi_get() { uci -q get "wireless.$1.$2"; }

wifi_is_ap() { [ "$(wifi_get "$1" mode)" = ap ]; }

# OpenWrt's default network, as "wifi config" wrote it
wifi_untouched() {
	[ "$(wifi_get "$1" ssid)" = OpenWrt ] && [ "$(wifi_get "$1" disabled)" = 1 ] &&
		wifi_is_ap "$1" && [ -z "$(wifi_get "$1" key)" ] || return 1
	case $(wifi_get "$1" encryption) in ''|none) return 0 ;; esac
	return 1
}

# Give the untouched default networks a name and password and switch them on.
# 0 if anything changed; the caller commits.
wifi_apply_defaults() {
	local s key= name= changed=1
	for s in $(wifi_sections wifi-iface); do
		wifi_untouched "$s" || continue
		[ -n "$key" ] || key=$(wifi_label_serial) || {
			wifi_log "no serial number in the factory data: WiFi stays off until you set it up"
			return 1
		}
		[ -n "$name" ] || name=$(wifi_default_name)
		uci set wireless."$s".ssid="$name"
		uci set wireless."$s".encryption=psk2
		uci set wireless."$s".key="$key"
		uci set wireless."$s".wps_pushbutton=1
		uci -q delete wireless."$s".disabled
		uci -q delete wireless."$(wifi_get "$s" device)".disabled
		changed=0
	done
	return $changed
}

# 0 if a network is on, in the mode $1 or in any: its radio and itself
wifi_on() {
	local s
	for s in $(wifi_sections wifi-iface); do
		[ -z "${1:-}" ] || [ "$(wifi_get "$s" mode)" = "$1" ] || continue
		[ "$(wifi_get "$s" disabled)" != 1 ] &&
			[ "$(wifi_get "$(wifi_get "$s" device)" disabled)" != 1 ] && return 0
	done
	return 1
}

# The WLAN button: WiFi off or on. Off switches the radios off and leaves each
# network as it is, so on brings back what was there. Where every network is
# off by itself, on switches them all on, except open ones.
wifi_toggle() {
	local s
	if wifi_on; then
		for s in $(wifi_sections wifi-device); do
			uci set wireless."$s".disabled=1
		done
		wifi_log "WLAN button: off"
	else
		wifi_apply_defaults
		for s in $(wifi_sections wifi-device); do
			uci -q delete wireless."$s".disabled
		done
		if ! wifi_on; then
			for s in $(wifi_sections wifi-iface); do
				wifi_is_ap "$s" || continue
				case $(wifi_get "$s" encryption) in ''|none) continue ;; esac
				uci -q delete wireless."$s".disabled
			done
		fi
		if wifi_on; then
			wifi_log "WLAN button: on"
		else
			wifi_log "WLAN button: no network with a password to switch on, set up WiFi first"
		fi
	fi
	uci commit wireless
}

# Allow the WPS button on the home networks that have a WPA2 password. WPA3
# only, open and guest networks have no WPS. 0 if anything changed.
wifi_allow_wps() {
	local s changed=1
	for s in $(wifi_sections wifi-iface); do
		wifi_is_ap "$s" && [ "$(wifi_get "$s" disabled)" != 1 ] &&
			[ "$(wifi_get "$s" network)" = lan ] &&
			[ "$(wifi_get "$s" hidden)" != 1 ] &&
			[ "$(wifi_get "$s" wps_pushbutton)" != 1 ] || continue
		case $(wifi_get "$s" encryption) in
		psk2*|psk-mixed*|sae-mixed*) ;;
		*) continue ;;
		esac
		uci set wireless."$s".wps_pushbutton=1
		changed=0
	done
	return $changed
}
