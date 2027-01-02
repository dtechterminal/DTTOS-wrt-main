#!/bin/sh
# Nokia G-2425G GPON, transmit-capable ONU helper. Nothing here runs at boot.
#
#   g2425g-gpon-onu load       swap the RX-only MAC/PHY/optics drivers for the
#                              ONU ones (laser off, disarmed) and load the
#                              identity (uci g2425g-gpon.identity, else `ri`)
#   g2425g-gpon-onu darktest   fibre UNPLUGGED: laser path on for a few seconds,
#                              checks that no light and no burst leave the box
#   g2425g-gpon-onu arm        fibre plugged, downstream in sync: allow O3..O5
#   g2425g-gpon-onu disarm     laser off, back to O2 (stays loaded)
#   g2425g-gpon-onu halt       sticky emergency stop (until unload)
#   g2425g-gpon-onu clear-halt if the ONU is halted: unload (the next load
#                              starts afresh); else nothing
#   g2425g-gpon-onu status     ONU and optics status
#   g2425g-gpon-onu unload     laser off, remove the ONU modules
#
# Run 'g2425g-gpon load optics' and 'g2425g-gpon rxinit ...' (package
# g2425g-gpon) first: the receive-side optics init needs the RX-only ux3320.
# Extra options for gpon-onu: ONU_OPTS="tx_max_seconds=120" g2425g-gpon-onu load
# 'arm' refuses unless the TX_DISABLE GPIO is driven high and the ONU reports
# sync. The board's optics, GPIO and modules: /lib/g2425g/gpon.sh. On the
# RH821GWV-DG (EN7571) 'load' needs nothing first.
# The serial number and password are never printed by this script.

MODDIR=${MODDIR:-/lib/modules/$(uname -r)}
# the drivers' paths, module names, the TX_DISABLE GPIO and
# txdis_gpio_ok(): package g2425g-gpon's include
GPON_SH=/lib/g2425g/gpon.sh
[ -r "$GPON_SH" ] || { echo "g2425g-gpon-onu: $GPON_SH is missing (package g2425g-gpon): nothing done" >&2; exit 1; }
. "$GPON_SH"
ONU=$GPON_ONU
UX=$GPON_UX_ONU

die() { echo "g2425g-gpon-onu: $*" >&2; mark "failed: $*"; exit 1; }
mark() { echo "gpon-onu-step: $*" > /dev/kmsg 2>/dev/null; }
loaded() { grep -q "^$1 " /proc/modules; }

onu_dir() {
	local d
	for d in "$ONU"/*/; do [ -r "$d/status" ] && { echo "${d%/}"; return 0; }; done
	return 1
}
onu_status() { local d; d=$(onu_dir) && cat "$d/status"; }
onu_field() { onu_status | sed -n "s/^$1=//p"; }
ux_status() {
	local f
	for f in "$UX"/*/status; do [ -r "$f" ] && { cat "$f"; return 0; }; done
	return 1
}

ins() {
	local m=$1; shift
	loaded "$(echo "$m" | tr - _)" && return 0
	mark "insmod $m $*"
	insmod "$MODDIR/$m.ko" "$@" || die "insmod $m failed (see dmesg)"
}

rm_mod() {
	loaded "$1" || return 0
	mark "rmmod $1"
	rmmod "$1" || die "rmmod $1 failed"
}

identity() {
	local d serial pw
	d=$(onu_dir) || die "gpon-onu not bound"
	serial=$(uci -q get g2425g-gpon.identity.serial)
	pw=$(uci -q get g2425g-gpon.identity.ploam_password)
	# empty values: the driver takes them from `ri`. One write(): every
	# write to the file loads an identity, and printf flushes line by line,
	# so the password line would load `ri` over the serial. echo writes once.
	local t ovr= ret=0
	[ -n "$serial$pw" ] && ovr=1
	t=$(printf 'serial=%s\npassword=%s' "$serial" "$pw")
	unset serial pw
	echo -n "$t" > "$d/identity" 2>/dev/null || ret=1
	unset t
	onu_status | grep -E '^identity_(loaded|source)='
	[ "$ret" = 0 ] || { echo "g2425g-gpon-onu: the driver refused the identity (see dmesg)" >&2; return 1; }
	[ -n "$ovr" ] && [ "$(onu_field identity_source)" = ri ] &&
		{ echo "g2425g-gpon-onu: the identity override was not applied" >&2; return 1; }
	return 0
}

load() {
	txdis_gpio_ok || die "GPIO$GPON_TXDIS_GPIO is not driven high: refusing to load anything"
	# another chip than the UX3320 answered: no transmitter for it
	loaded bosa_rx && die "the optics chip is not a UX3320: receive-only, no transmit-capable driver for it"
	if [ "$GPON_RXINIT" = 1 ]; then
		loaded i2c_en7528_sif || die "load the I2C master first: g2425g-gpon load optics (and rxinit)"
	else
		ins i2c-en7528-sif
		ins optical_frontend
	fi
	rm_mod gpon_rxmon
	rm_mod phy_airoha_xpon_en7528
	rm_mod phy_airoha_xpon
	rm_mod ux3320
	txdis_gpio_ok || die "GPIO$GPON_TXDIS_GPIO not high after removing the RX-only drivers"
	ins "$GPON_ONU_OPTICS" $GPON_ONU_OPTICS_OPTS
	sleep 1
	ux_status | grep -qx "$GPON_ONU_OPTICS_READY" || die "$GPON_ONU_OPTICS did not bind or does not hold the laser off"
	ins phy-airoha-xpon-onu pon_pinmux=1
	ins phy-airoha-xpon-en7528-onu
	txdis_gpio_ok || die "GPIO$GPON_TXDIS_GPIO not high after loading the PHY"
	ins gpon-onu $ONU_OPTS
	sleep 1
	onu_dir >/dev/null || die "gpon-onu did not bind (see dmesg)"
	txdis_gpio_ok || die "GPIO$GPON_TXDIS_GPIO not high after loading gpon-onu"
	identity
	onu_status | grep -E '^(state|laser|armed|synced|tx_disable_gpio)='
}

darktest() {
	local d
	d=$(onu_dir) || die "gpon-onu not loaded"
	txdis_gpio_ok || die "GPIO$GPON_TXDIS_GPIO is not driven high"
	[ "$(onu_field synced)" = 0 ] || die "downstream is in sync: unplug the fibre for the dark test"
	mark "dark test"
	echo 1 > "$d/dark_test" || { onu_status | grep -E '^(dark_|halt)'; die "dark test failed or refused (see dmesg)"; }
	txdis_gpio_ok || die "GPIO$GPON_TXDIS_GPIO not high after the dark test"
	onu_status | grep -E '^(dark_|laser=|halted=)'
}

arm() {
	local d
	d=$(onu_dir) || die "gpon-onu not loaded"
	txdis_gpio_ok || die "GPIO$GPON_TXDIS_GPIO is not driven high before arming: refusing"
	[ "$(onu_field synced)" = 1 ] || die "downstream is not in sync: refusing"
	[ "$(onu_field identity_loaded)" = 1 ] || die "no identity loaded: refusing"
	[ "$(onu_field halted)" = 0 ] || die "ONU halted ($(onu_field halt_reason)): restart the fibre service (or unload and load)"
	[ "$(onu_field laser)" = off ] || die "laser reported on while disarmed: refusing"
	mark "arm"
	echo 1 > "$d/arm" || die "arm refused (see dmesg)"
	onu_status | grep -E '^(state|armed|gate|tx_max_seconds)='
}

disarm() {
	local d
	d=$(onu_dir) || return 0
	mark "disarm"
	echo 0 > "$d/arm"
	sleep 1
	onu_status | grep -E '^(state|armed|laser)='
	txdis_gpio_ok || die "GPIO$GPON_TXDIS_GPIO NOT high after disarm"
	[ "$(onu_field laser)" = off ] || die "laser NOT reported off after disarm"
}

halt() {
	local d
	d=$(onu_dir) || die "gpon-onu not loaded"
	mark "halt"
	echo 1 > "$d/halt"
	onu_status | grep -E '^(halted|halt_reason|laser)='
}

# A halt is sticky until the driver is reloaded (onu-ctl.h): unload a
# halted ONU, so that the next load (the fibre service's start) runs it
# from the beginning with every gate and the dark check, as at boot. The
# one line it prints says what it did; nothing when the ONU is not halted.
clear_halt() {
	local why
	[ "$(onu_field halted)" = 1 ] || return 0
	why=$(onu_field halt_reason)
	mark "clear halt"
	unload >/dev/null
	echo "halt cleared (${why:-no reason given}): ONU driver unloaded, the next start loads it afresh"
}

unload() {
	local m
	disarm
	for m in $(gpon_unload_order $GPON_ONU_MODULES); do
		rm_mod "$m"
	done
	if txdis_gpio_ok; then
		echo "GPIO$GPON_TXDIS_GPIO TX_DISABLE: driven high (laser off)"
	else
		die "GPIO$GPON_TXDIS_GPIO TX_DISABLE NOT driven high after unload"
	fi
}

status() {
	echo "== GPIO$GPON_TXDIS_GPIO"
	txdis_gpio_ok && echo "driven high (laser off)" || echo "NOT driven high"
	echo "== optics"; ux_status || echo "($GPON_ONU_OPTICS not loaded)"
	echo "== gpon-onu"; onu_status || echo "(gpon-onu not loaded)"
}

case "$1" in
	load) load ;;
	identity) identity ;;
	darktest) darktest ;;
	arm) arm ;;
	disarm) disarm ;;
	halt) halt ;;
	clear-halt) clear_halt ;;
	unload) unload ;;
	status|"") status ;;
	*) sed -n '2,22p' "$0"; exit 1 ;;
esac
