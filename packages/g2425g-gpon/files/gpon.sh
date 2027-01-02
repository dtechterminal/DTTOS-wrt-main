# Nokia G-2425G GPON: the drivers' fixed facts and the laser-off GPIO
# check, one place. Installed as /lib/g2425g/gpon.sh by g2425g-gpon and
# sourced by g2425g-gpon, g2425g-gpon-onu and the g2425g-fibre service
# (g2425g-gpon-onu depends on g2425g-gpon). The cortex.gpon rpcd plugin
# (and luci-cortex's cortex.hw) read its NAME=value lines, so keep those
# plain: one per line, no comment after the value, double quotes around
# a value with spaces. ci/ssot.d/hw-fibre.sh checks them against the
# kernel sources.

# where the drivers publish their status (<dir>/<device>/status): the
# receive-only optics driver for the UX3320 and the one for other chips
# (bosa-rx, untested on real units), the transmit-capable optics driver, the
# receive-only GPON MAC monitor and the ONU driver
GPON_UX_RX=/sys/bus/i2c/drivers/ux3320b1
GPON_BOSA_RX=/sys/bus/i2c/drivers/bosa-rx
GPON_UX_ONU=/sys/bus/i2c/drivers/ux3320-onu
GPON_RXMON=/sys/bus/platform/drivers/gpon-rxmon
GPON_ONU=/sys/bus/platform/drivers/gpon-onu

# the laser's TX_DISABLE line: a GPIO driven high holds the laser off
# (txdis_gpio_ok below has its register bits)
GPON_TXDIS_GPIO=21

# the router side of the fibre: the ONU driver's netdev
GPON_NETDEV=pon0

# the kernel modules, as src/Kbuild names them, in load order; unloaded
# in reverse. The receive-only stack, then the transmit-capable one that
# replaces all of it but the I2C master and the optical frontend. bosa-rx is
# loaded in place of ux3320, and only where that one found another chip.
GPON_RX_MODULES="i2c-en7528-sif optical_frontend ux3320 bosa-rx phy-airoha-xpon phy-airoha-xpon-en7528 gpon-rxmon"
GPON_ONU_MODULES="ux3320-onu phy-airoha-xpon-onu phy-airoha-xpon-en7528-onu gpon-onu"

# the transmit-capable optics: the module, its options, and the line of its
# status that says the laser is held off. GPON_RXINIT: 1 = the receive-only
# stack goes first and writes the optics' receive init
GPON_ONU_OPTICS=ux3320-onu
GPON_ONU_OPTICS_OPTS=
GPON_ONU_OPTICS_READY="soft_tx_disable=1"
GPON_RXINIT=1

# a board with other optics: its own values over the ones above
case "$(cat /tmp/sysinfo/board_name 2>/dev/null)" in
richerlink,rh821gwv-dg) . /lib/g2425g/gpon-rh821gwv.sh ;;
esac

# The TX_DISABLE GPIO must be an output driven high: in CTRL1 (pins 16 to 31)
# bit 2 * (GPIO - 16), in OE and DATA bit GPIO.
txdis_gpio_ok() {
	local ctrl1 oe data dir=$((1 << (2 * (GPON_TXDIS_GPIO - 16)))) bit=$((1 << GPON_TXDIS_GPIO))
	ctrl1=$(devmem 0x1fbf0220 32) && oe=$(devmem 0x1fbf0214 32) && data=$(devmem 0x1fbf0204 32) || return 1
	[ $(( ctrl1 & dir )) -ne 0 ] && [ $(( oe & bit )) -ne 0 ] && [ $(( data & bit )) -ne 0 ]
}

# gpon_unload_order MODULES...: their /proc/modules names, last first
gpon_unload_order() {
	local m r=
	for m in "$@"; do r="$(echo "$m" | tr - _) $r"; done
	echo $r
}
