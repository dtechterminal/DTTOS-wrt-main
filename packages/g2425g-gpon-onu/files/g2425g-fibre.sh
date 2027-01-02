#!/bin/sh
# g2425g-fibre: keeps the GPON link up (Nokia G-2425G). Run by procd from
# /etc/init.d/g2425g-fibre; never by hand while that service runs.
#
#   on a board with GPON_RXINIT=1 (/lib/g2425g/gpon.sh; the RH821GWV-DG's EN7571
#   needs none of it) loads the optics (I2C + UX3320), writes the receive-side init batches
#   (RXINIT_DIR if present, else the built-in constants when the optics
#   chip and the bosa loop mode match them), loads the ONU driver, starts omcid and
#   arms the transmitter. While the ONU is registered (O5) it watches; when
#   it falls back (TO1, deactivation, lost sync) it re-arms, backing off
#   after repeated failures. A driver halt (TX fault, over-power) stops the
#   loop: the laser stays off until the service is restarted (the init
#   script's stop unloads a halted driver, and the start loads it again).
#
# The laser goes on only through the driver's standard G.984 activation, on
# the OLT's grants, with the unit's own identity.

RXINIT_DIR=${RXINIT_DIR:-/root/gpon-rxinit}
# defaults shipped in the package: the receive-side constants for loop
# mode 2 (bosa params byte 42), one set per device-settings table:
# UX3320S0 (chip ID "UX3320S0"), and UX3320B1 for optics whose chip ID
# reads blank (their stock driver loads the B1 table; ux3320-onu.c)
RXINIT_DEF=/usr/share/g2425g-fibre/rxinit
RXINIT_DEF_B1=/usr/share/g2425g-fibre/rxinit-b1
STATE=/var/run/g2425g-fibre
ONU=/usr/sbin/g2425g-gpon-onu
GPON=/usr/sbin/g2425g-gpon
# the drivers' paths, module names, the TX_DISABLE GPIO and
# txdis_gpio_ok(): package g2425g-gpon's include
GPON_SH=/lib/g2425g/gpon.sh
[ -r "$GPON_SH" ] || { echo "g2425g-fibre: $GPON_SH is missing (package g2425g-gpon): nothing done" >&2; logger -t g2425g-fibre "$GPON_SH is missing: fibre not started"; exit 1; }
. "$GPON_SH"


log() { logger -t g2425g-fibre "$*"; echo "$*" > "$STATE/last"; }
onu_dir() { ls -d "$GPON_ONU"/*/ 2>/dev/null | grep -v module | head -1; }
field() { sed -n "s/^$1=//p" "$(onu_dir)status" 2>/dev/null; }

mkdir -p "$STATE"
echo starting > "$STATE/phase"

# bosa_loop_mode: byte 42 of the factory "bosa" params block (read-only),
# only if the block's CRC-16/MODBUS (bytes 126-127, LE) is valid; else empty
bosa_loop_mode() {
	local mtd
	mtd=$(sed -n 's/^\(mtd[0-9]*\):.*"bosa"$/\1/p' /proc/mtd)
	[ -n "$mtd" ] || return
	dd if=/dev/$mtd bs=128 count=1 2>/dev/null | ucode -l fs -e '
		let d = fs.stdin.read(128), c = 0xffff;
		if (length(d) != 128) exit(0);
		for (let i = 0; i < 126; i++) {
			c ^= ord(d, i);
			for (let k = 0; k < 8; k++) c = (c & 1) ? ((c >> 1) ^ 0xa001) : (c >> 1);
		}
		if (c == (ord(d, 126) | (ord(d, 127) << 8))) print(ord(d, 42));'
}
chip_id() { sed -n 's/^chip_id=//p' "$GPON_UX_ONU"/*/status "$GPON_UX_RX"/*/status 2>/dev/null | head -1; }
waitfor() { log "$2"; echo "$1" > "$STATE/phase"; exec sleep 2147483647; }

# /root/gpon-rxinit (owner-supplied) wins; else the defaults, after the
# optics are up and only for the hardware they were taken from
src=
if [ -r "$RXINIT_DIR/bank6.txt" ] && [ -r "$RXINIT_DIR/bank3.txt" ]; then
	src=$RXINIT_DIR
fi

if [ -z "$(onu_dir)" ]; then
	if [ "$GPON_RXINIT" = 1 ]; then
		$GPON load optics >/dev/null 2>&1 || { log "optics load failed"; exit 1; }
		# another optics chip (bosa-rx): watch the light, never transmit
		other=$(sed -n 's/^chip=//p' "$GPON_BOSA_RX"/*/status 2>/dev/null)
		if [ -n "$other" ]; then
			$GPON load mac >/dev/null 2>&1 ||
				waitfor rx-only "optics chip $other: this firmware has no fibre driver for it; the laser is held off. Please send us the line id_raw of 'g2425g-gpon status'"
			waitfor rx-only "optics chip $other: receive-only and untested, the laser is held off. The fibre link can't work yet"
		fi
		if [ -z "$src" ]; then
			id=$(chip_id); lm=$(bosa_loop_mode)
			case "$id" in
			UX3320S0) src=$RXINIT_DEF ;;
			blank) src=$RXINIT_DEF_B1 ;;
			esac
			[ -n "$src" ] && [ "$lm" = 2 ] ||
				waitfor no-rxinit "optics ${id:-unknown}, loop mode ${lm:-unreadable}: the built-in receive init is for UX3320S0 or a blank chip ID, in loop mode 2; put this unit's bank6.txt and bank3.txt in $RXINIT_DIR"
		fi
		log "optics receive init from $src"
		$GPON rxinit "$src/bank6.txt" "$src/bank3.txt" >/dev/null 2>&1 || { log "optics receive init failed"; exit 1; }
	fi
	# the OMCI channel first: gpon-onu hooks up the OMCI transmit path
	# when it probes, so a provider loaded later (by omcid) leaves the
	# ONU receive-only and the OLT never provisions a service
	[ -c /dev/g2425g-omci ] || modprobe g2425g-omci 2>/dev/null ||
		log "OMCI channel module did not load"
	ONU_OPTS="$ONU_OPTS" $ONU load >/dev/null 2>&1 || { log "ONU driver load failed"; exit 1; }
fi
D=$(onu_dir)
[ -n "$D" ] || { log "ONU driver did not bind"; exit 1; }

# The identity (the owner's override in g2425g-gpon, else the unit's own).
# A restart finds the driver already loaded, so write it on every start;
# the driver takes it only while disarmed. The init script compares the
# checksum to restart the link when the override changes.
$ONU disarm >/dev/null 2>&1
if $ONU identity >/dev/null 2>&1; then
	log "ONU identity: $(field identity_source)"
else
	log "ONU identity not applied (see dmesg)"
fi
{ uci -q get g2425g-gpon.identity.serial; uci -q get g2425g-gpon.identity.ploam_password; uci -q get g2425g-gpon.identity.hw_version; } |
	sha256sum | cut -d' ' -f1 > "$STATE/identity.sum"

ip link set "$GPON_NETDEV" up 2>/dev/null
/etc/init.d/g2425g-omci running 2>/dev/null || /etc/init.d/g2425g-omci start

# the phase while the re-arm waits: the ONU can register, lose the light or
# drop back meanwhile (issue #136: "re-arming" shown for minutes at O5)
note_phase() {
	local now=registering
	if [ "$(field state)" = O5 ]; then
		[ "$(cat "$STATE/phase")" = up ] || log "registered (O5, ONU-ID $(field onu_id))"
		now=up
	elif [ "$(field armed)" != 1 ] && [ "$(field synced)" != 1 ]; then
		now=no-signal
	fi
	echo $now > "$STATE/phase"
}

# wait SECONDS before the next re-arm, keeping the phase current. Only a halt
# ends the wait early (the loop then stops for good); anything else waits it
# out, so the back-off stays as long as it was.
backoff() {
	local left=$1 step
	while [ "$left" -gt 0 ]; do
		step=$((left < 5 ? left : 5))
		sleep $step
		left=$((left - step))
		[ "$(field halted)" = 1 ] && return
		note_phase
	done
}

fails=0
while :; do
	if [ "$(field halted)" = 1 ]; then
		log "ONU halted: $(field halt_reason); laser off until the fibre service is restarted (/etc/init.d/g2425g-fibre restart)"
		echo halted > "$STATE/phase"
		exec sleep 2147483647
	fi
	st=$(field state)
	if [ "$st" = O5 ]; then
		note_phase
		fails=0
		sleep 5
		continue
	fi
	if [ "$(field armed)" = 1 ]; then
		echo registering > "$STATE/phase"
		sleep 2
		continue
	fi
	if [ "$(field synced)" != 1 ]; then
		echo no-signal > "$STATE/phase"
		sleep 5
		continue
	fi
	# disarmed and not registered: arm, backing off after repeated failures
	[ "$fails" -gt 0 ] && log "not registered ($st), re-arming (attempt $((fails + 1)))"
	if echo 1 > "${D}arm" 2>/dev/null; then
		echo registering > "$STATE/phase"
	else
		why=$(dmesg | sed -n 's/.*arm refused: //p' | tail -1)
		log "arm refused: ${why:-see dmesg}"
	fi
	fails=$((fails + 1))
	delay=$((fails < 3 ? 2 : fails < 10 ? 30 : 300))
	backoff $delay
done
