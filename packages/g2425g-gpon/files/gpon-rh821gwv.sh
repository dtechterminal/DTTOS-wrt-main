# Richerlink RH821GWV-DG: what differs from files/gpon.sh, which sources this file
# on that board (and says what each name means). cortex.gpon reads the
# NAME=value lines too: the same plain format. The laser chip is an EN7571
# (kmod-g2425g-onu-optics-en7571), which sets its receiver up from the
# unit's own calibration, so there is no receive init to write first.
# ci/ssot.d/hw-fibre.sh checks this file as well.
GPON_UX_ONU=/sys/bus/i2c/drivers/en7571-laser
GPON_TXDIS_GPIO=16
GPON_ONU_OPTICS=en7571-laser
GPON_ONU_OPTICS_OPTS="laser_unlock=1"
GPON_ONU_OPTICS_READY="laser_held_off=1"
GPON_RXINIT=0
GPON_ONU_MODULES="en7571-laser phy-airoha-xpon-onu phy-airoha-xpon-en7528-onu gpon-onu"
