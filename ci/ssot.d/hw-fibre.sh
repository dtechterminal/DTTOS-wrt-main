#!/bin/sh
# ci/ssot.d/hw-fibre.sh: the FXS, GPON/OMCI and LED facts that have to stay
# literal in more than one place (C, Makefiles, kernel patches, first-boot
# shell) must agree with their one source:
#   packages/g2425g-fxs/files/fxs.env and firmware.list (the FXS stack),
#   packages/g2425g-gpon/files/gpon.sh (the GPON drivers, GPIO, pon0),
#   packages/g2425g-omci/src/omci.h and config.c (omcid's defaults),
#   openwrt-patches 0002/0046 (board name, LAN ports, WLAN LEDs).
# Runs from the top of the tree; plain sh/sed, no ucode.
set -e
FXS=packages/g2425g-fxs/files
GPON=packages/g2425g-gpon
ONU=packages/g2425g-gpon-onu
OMCI=packages/g2425g-omci
VOICE=packages/g2425g-voice/files/voice.uc
CWMP=packages/g2425g-cwmp/files/cwmp.uc
P0002=$(ls openwrt-patches/0002-*.patch)
P0046=$(ls openwrt-patches/0046-*.patch)
bad=0

# same WHAT GOT WANT
same() {
	if [ "$2" = "$3" ]; then :; else echo "$1: '$2', want '$3'"; bad=1; fi
}

# NAME's value in a NAME=value file (quotes dropped), as the shell sees it
val() {
	# shellcheck disable=SC2016
	sh -c '. "$1"; eval "printf %s \"\$$2\""' _ "$1" "$2"
}

# a ucode `export const NAME = 'value';`
uc_const() {
	sed -n "s/^export const $2 = '\([^']*\)';$/\1/p" "$1"
}

# --- FXS ---------------------------------------------------------------
fw_dir=$(val "$FXS/fxs.env" FW_DIR)
names=$(echo $(cat "$FXS/firmware.list"))
same "firmware.list: two blobs (the DXS firmware, the BBD coefficients)" "$(grep -c . "$FXS/firmware.list")" 2
same "g2425g-voice FXS_DEVICE = fxs.env LINE_DEV" "$(uc_const "$VOICE" FXS_DEVICE)" "$(val "$FXS/fxs.env" LINE_DEV)"
same "g2425g-voice LINE_TECH = fxs.env LINE_TECH" "$(uc_const "$VOICE" LINE_TECH)" "$(val "$FXS/fxs.env" LINE_TECH)"
# g2425g-voice keeps its own copies (it must start without ucode tricks
# and works with a g2425g-fxs from before fxs.env): they must agree
VP=packages/g2425g-voice/files/voice-paths.sh
same "g2425g-voice voice.uc DXS_FW_DIR = fxs.env FW_DIR" "$(uc_const "$VOICE" DXS_FW_DIR)" "$fw_dir"
same "g2425g-voice voice.uc DXS_FW_LIST = fxs.env FW_LIST" "$(uc_const "$VOICE" DXS_FW_LIST)" "$(val "$FXS/fxs.env" FW_LIST)"
same "g2425g-voice voice.uc DXS_FW_FALLBACK = firmware.list" \
	"$(echo $(sed -n "s/^export const DXS_FW_FALLBACK = \[\(.*\)\];$/\1/p" "$VOICE" | tr -d "',"))" "$names"
for n in DXS_FW_DIR:FW_DIR DXS_FW_LIST:FW_LIST FXS_DEVICE:LINE_DEV; do
	same "g2425g-voice voice-paths.sh ${n%%:*} = fxs.env ${n#*:}" "$(val "$VP" "${n%%:*}")" "$(val "$FXS/fxs.env" "${n#*:}")"
done
same "g2425g-voice voice-paths.sh DXS_FW_FALLBACK = firmware.list" "$(val "$VP" DXS_FW_FALLBACK)" "$names"
# luci-cortex's cortex.hw (cortex-hw.uc ASTERISK_BIN) keeps this path
# literal: the feed ships separately and the phone service need not be
# installed, so cortex.hw cannot import the g2425g.voice ES module
same "g2425g-voice voice.uc ASTERISK_BIN = luci-cortex cortex-hw.uc ASTERISK_BIN" "$(uc_const "$VOICE" ASTERISK_BIN)" /usr/sbin/asterisk
same "g2425g-fxs.keep keeps FW_DIR" "$(cat "$FXS/g2425g-fxs.keep")" "$fw_dir/"
C=packages/g2425g-dxs-extract/src/dxs-extract.c
same "dxs-extract.c DEFAULT_OUT = FW_DIR" "$(sed -n 's/^#define DEFAULT_OUT[[:space:]]*"\([^"]*\)"$/\1/p' "$C")" "$fw_dir"
# WANT[]: { "<stock path>", "<name>", then the SHA-256 on the next line
same "dxs-extract.c WANT names = firmware.list" \
	"$(echo $(sed -n 's/^[[:space:]]*{ "[^"]*", "\([^"]*\)",$/\1/p' "$C"))" "$names"
M=packages/g2425g-dxs-firmware/Makefile
same "SHA-256 pins: dxs-extract.c = g2425g-dxs-firmware" \
	"$(echo $(sed -n 's/^[[:space:]]*"\([0-9a-f]\{64\}\)" },$/\1/p' "$C"))" \
	"$(echo $(sed -n 's/^DXS_FW_SHA256:=//p; s/^DXS_BBD_SHA256:=//p' "$M"))"

# --- GPON --------------------------------------------------------------
G=$GPON/files/gpon.sh
kbuild() { echo $(sed -n 's/^obj-m += \(.*\)\.o$/\1/p' "$1"); }
same "gpon.sh GPON_RX_MODULES = g2425g-gpon src/Kbuild" "$(val "$G" GPON_RX_MODULES)" "$(kbuild $GPON/src/Kbuild)"
# the Richerlink RH821GWV-DG's values, over gpon.sh's as its last lines do
GR=$GPON/files/gpon-rh821gwv.sh
RH=$(mktemp)
trap 'rm -f "$RH"' EXIT
cat "$G" "$GR" > "$RH"
same "gpon.sh sources gpon-rh821gwv.sh" "$(grep -c '^richerlink,rh821gwv-dg) \. /lib/g2425g/gpon-rh821gwv\.sh ;;$' "$G")" 1
# the ONU package builds every board's optics; the other modules are shared
sorted() { echo $(for m in "$@"; do echo "$m"; done | sort -u); }
# shellcheck disable=SC2046
same "GPON_ONU_MODULES of every board = g2425g-gpon-onu src/Kbuild" \
	"$(sorted $(val "$G" GPON_ONU_MODULES) $(val "$RH" GPON_ONU_MODULES))" "$(sorted $(kbuild $ONU/src/Kbuild))"
# the load sequences keep one call per module (the laser checks sit
# between them): their order is the list's
ins_order() { echo $(sed -n 's/^[[:space:]]*ins \([^ $"]*\).*$/\1/p' "$1" | uniq); }
same "g2425g-gpon load order = GPON_RX_MODULES" "$(ins_order $GPON/files/g2425g-gpon.sh)" "$(val "$G" GPON_RX_MODULES)"
# g2425g-gpon-onu: the optics by name (GPON_ONU_OPTICS), and before them the
# two modules it loads itself where nothing receive-only goes first
for f in "$G" "$RH"; do
	optics=$(val "$f" GPON_ONU_OPTICS)
	same "g2425g-gpon-onu load order = GPON_ONU_MODULES ($optics)" \
		"$(sed "s/^\([[:space:]]*ins \)\"\$GPON_ONU_OPTICS\"/\1$optics/" $ONU/files/g2425g-gpon-onu.sh |
			ins_order /dev/stdin)" "i2c-en7528-sif optical_frontend $(val "$f" GPON_ONU_MODULES)"
done
all=" $(echo "$(val "$G" GPON_RX_MODULES) $(val "$G" GPON_ONU_MODULES)" | tr - _) "
for m in $(sed -n 's/^[[:space:]]*rm_mod \([a-z0-9_]*\)$/\1/p' $ONU/files/g2425g-gpon-onu.sh) \
	$(grep -o "loaded(mods, '[a-z0-9_]*')" $GPON/files/cortex-gpon.uc | sed "s/.*'\(.*\)')/\1/"); do
	case $all in *" $m "*) ;; *) echo "module $m (g2425g-gpon-onu.sh rm_mod / cortex-gpon.uc loaded) is not in gpon.sh"; bad=1 ;; esac
done
# txdis_gpio_ok(): DATA/OE bit = the GPIO, CTRL1 (pins 16..31) bit 2 * (GPIO - 16)
txdis() { # file, CTRL1, OE, DATA -> yes or no
	sh -c '. "$1"; c=$2 o=$3 d=$4
		devmem() { case $1 in 0x1fbf0220) echo "$c" ;; 0x1fbf0214) echo "$o" ;; *) echo "$d" ;; esac; }
		if txdis_gpio_ok; then echo yes; else echo no; fi' _ "$@"
}
for t in "$G 0x400 0x200000" "$RH 0x1 0x10000"; do
	# shellcheck disable=SC2086
	set -- $t
	same "txdis_gpio_ok ($1): output, driven high" "$(txdis "$1" "$2" "$3" "$3")" yes
	same "txdis_gpio_ok ($1): each bit counts" "$(txdis "$1" 0 "$3" "$3") $(txdis "$1" "$2" 0 "$3") $(txdis "$1" "$2" "$3" 0)" "no no no"
done

# pon0: gpon.sh, the C header, g2425g.cwmp and the first-boot shell steps
pon=$(val "$G" GPON_NETDEV)
same "g2425g_omci_uapi.h G2425G_PON_NETDEV = gpon.sh GPON_NETDEV" \
	"$(sed -n 's/^#define G2425G_PON_NETDEV[[:space:]]*"\([^"]*\)"$/\1/p' $OMCI/src/include/g2425g_omci_uapi.h)" "$pon"
same "g2425g.cwmp PON = gpon.sh GPON_NETDEV" "$(uc_const "$CWMP" PON)" "$pon"
same "89-g2425g-fibre-wan device" "$(sed -n 's/^uci set network.wan.device=//p' $OMCI/files/g2425g-omci.fibre-default)" "$pon"
same "90-g2425g-omci-voip device" \
	"$(sed -n 's/^\[ "$(uci -q get network.iptv.device)" = "\([a-z0-9]*\)\.$vid" \].*$/\1/p' $OMCI/files/g2425g-omci.uci-defaults)" "$pon"

# optical power in dBm: cortex-gpon.uc's dbm() is the one conversion (rx
# and tx); the UI has one fallback for firmware without tx_power_dbm
same "cortex-gpon.uc: one nW -> dBm conversion (dbm())" "$(grep -c 'log(10)' $GPON/files/cortex-gpon.uc)" 1

# --- OMCI --------------------------------------------------------------
h() { sed -n "s/^#define $1[[:space:]]*\"\([^\"]*\)\"\$/\1/p" $OMCI/src/omci.h; }
same "omci.h OMCI_STATE_DIR/OMCI_CONFIG_IMAGES = g2425g.cwmp OLT_IMAGE_DIR" \
	"$(h OMCI_STATE_DIR)/$(h OMCI_CONFIG_IMAGES)" "$(uc_const "$CWMP" OLT_IMAGE_DIR)"
# the LAN ports omcid reports (lan1..lanNLAN, config.c) are the board's (patch 0002)
nlan=$(sed -n 's/^#define NLAN[[:space:]]*\([0-9]*\)$/\1/p' $OMCI/src/omci.h)
grep -q '"lan%u", i + 1' $OMCI/src/config.c || { echo "config.c no longer names the LAN ports lan1..lanN"; bad=1; }
lans=$(i=1; while [ "$i" -le "$nlan" ]; do printf 'lan%s ' "$i"; i=$((i + 1)); done)
same "omcid LAN ports = patch 0002 02_network" "$(echo $lans)" \
	"$(sed -n '/nokia,g-2425g)$/,/;;/s/^.*ucidef_set_interface_lan "\([^"]*\)".*$/\1/p' "$P0002" | head -1)"
same "g2425g-omci.config lan_ifnames example" \
	"$(sed -n "s/^[[:space:]]*#option lan_ifnames '\([^']*\)'$/\1/p" $OMCI/files/g2425g-omci.config)" "$(echo $lans)"

# --- LEDs --------------------------------------------------------------
L=packages/g2425g-leds/files/g2425g-leds.defaults
board=$(sed -n 's/^+[[:space:]]*compatible = "\([^"]*\)", "econet,en7528";$/\1/p' "$P0002" | head -1)
same "g2425g-leds.defaults board = the DTS compatible (patch 0002)" \
	"$(sed -n 's|^\[ "$(cat /tmp/sysinfo/board_name 2>/dev/null)" = "\([^"]*\)" \] .*$|\1|p' "$L")" "$board"
# the radios' own LEDs board.d gives the WLAN panel LEDs (patch 0046)
for b in 2g:2ghz 5g:5ghz; do
	want=$(sed -n "s/^+[[:space:]]*ucidef_set_led_wlan \"wlan${b%%:*}\" \"[^\"]*\" \"\([^\"]*\)\".*$/\1/p" "$P0046")
	same "g2425g-leds.defaults wlan-${b#*:} target = patch 0046 wlan${b%%:*}" \
		"$(sed -n "s/^[[:space:]]*green:wlan-${b#*:}) uci set \"system.\$1.sysfs=\([^\"]*\)\" ;;$/\1/p" "$L")" "$want"
done

[ "$bad" = 0 ] && echo "hw-fibre: FXS, GPON, OMCI and LED copies agree"
exit $bad
