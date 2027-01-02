#!/bin/sh
# Host test for the GPON shell tools (g2425g-gpon, g2425g-gpon-onu and the
# g2425g-fibre service): each scenario runs the shipped script against a
# fake /sys, /proc/modules and devmem, and its trace (every devmem read,
# insmod, rmmod and kernel-log mark, its output and exit code) must equal
# tests/expected/<scenario>.trace, recorded from the scripts as they were
# before their paths, module names and GPIO check moved into
# files/gpon.sh. Nothing touches the host's modules, GPIOs or /dev/mem.
#
#   sh test-scripts.sh            check
#   sh test-scripts.sh --record   rewrite tests/expected (review the diff)
here=$(cd "$(dirname "$0")" && pwd)
pkg=$(cd "$here/.." && pwd)
onu=$(cd "$pkg/../g2425g-gpon-onu" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
F=$tmp/fake
B=$tmp/bin
record=
[ "$1" = --record ] && record=1
passed=0 failed=0

# the scripts with every absolute path moved under $F (and $B for the
# tools they call); the kernel-log marks go to the trace
fake() {
	sed -e "s#> /dev/kmsg#>> $F/trace#g" \
		-e "s#/sys/#$F/sys/#g" -e "s#/proc/modules#$F/modules#g" -e "s#/proc/mtd#$F/mtd#g" \
		-e "s#/lib/g2425g/#$B/lib/#g" -e "s#/usr/sbin/#$B/#g" -e "s#/etc/init.d/#$B/#g" \
		-e "s#/tmp/sysinfo/#$F/sysinfo/#g" \
		-e "s#/var/run/#$F/run/#g" -e "s#exec sleep 2147483647#exit 0#g" "$1" > "$2"
}

mkdir -p "$B/lib"
fake "$pkg/files/g2425g-gpon.sh" "$B/g2425g-gpon"
fake "$onu/files/g2425g-gpon-onu.sh" "$B/g2425g-gpon-onu"
fake "$onu/files/g2425g-fibre.sh" "$B/g2425g-fibre"
fake "$onu/files/g2425g-fibre.init" "$tmp/fibre.init"
[ -f "$pkg/files/gpon.sh" ] && fake "$pkg/files/gpon.sh" "$B/lib/gpon.sh"
fake "$pkg/files/gpon-rh821gwv.sh" "$B/lib/gpon-rh821gwv.sh"
printf '#!/bin/sh\necho "omci $*" >> %s/trace\n' "$F" > "$B/g2425g-omci"

# stubs every script gets (sourced before it)
cat > "$B/stubs" <<EOF
F=$F
MODDIR=/MOD
EOF
cat >> "$B/stubs" <<'EOF'
devmem() {
	echo "devmem $*" >> "$F/trace"
	case $1 in
	0x1fbf0220) echo "${GPIO_CTRL1:-0x400}" ;;
	*) echo "${GPIO_BITS:-0x200000}" ;;
	esac
}
status_file() { # dir, lines...
	local d=$1; shift
	mkdir -p "$d"
	printf '%s\n' "$@" > "$d/status"
}
insmod() {
	local m=${1##*/}; shift
	m=${m%.ko}
	echo "insmod $m $*" >> "$F/trace"
	m=$(echo "$m" | tr - _)
	echo "$m 1 0 - Live 0x0" >> "$F/modules"
	case $m in
	ux3320) [ -z "$OTHER_CHIP" ] || return 0
		status_file "$F/sys/bus/i2c/drivers/ux3320b1/0-0050" driver='ux3320 0.1-rx' \
		chip_id=UX3320S0 soft_tx_disable=1 tx_disable_pin=1 tx_enabled=0 bias_ua=0 tx_power_nw=0
		: > "$F/sys/bus/i2c/drivers/ux3320b1/0-0050/rx_init"
		: > "$F/sys/bus/i2c/drivers/ux3320b1/0-0050/rx_ctrl" ;;
	bosa_rx) [ "$OTHER_CHIP" != nothing ] || return 0
		status_file "$F/sys/bus/i2c/drivers/bosa-rx/0-0051" driver='bosa-rx 0.1-rx' \
		chip="${OTHER_CHIP%:*}" tested=0 level="${OTHER_CHIP#*:}"
		[ "${OTHER_CHIP#*:}" = none ] || printf '%s\n' soft_tx_disable="${SOFT:-1}" tx_disable_pin=1 tx_enabled=0 \
			bias_ua=0 tx_power_nw=0 >> "$F/sys/bus/i2c/drivers/bosa-rx/0-0051/status" ;;
	ux3320_onu) status_file "$F/sys/bus/i2c/drivers/ux3320-onu/0-0050" driver='ux3320 0.2-onu' \
		chip_id=UX3320S0 soft_tx_disable=1 tx_enabled=0 ;;
	en7571_laser) status_file "$F/sys/bus/i2c/drivers/en7571-laser/0-0070" driver='en7571 0.1' \
		tx_enabled=0 laser_programmed=0 laser_released=0 laser_held_off="${LASER_HELD:-1}" ;;
	gpon_rxmon) status_file "$F/sys/bus/platform/drivers/gpon-rxmon/1fb64000.pon" driver='gpon-rxmon 0.1-rx' sync=0 ;;
	gpon_onu) mkdir -p "$F/sys/bus/platform/drivers/gpon-onu/module"
		status_file "$F/sys/bus/platform/drivers/gpon-onu/1fb64000.pon" state=O2 laser=off \
			armed=0 synced="${ONU_SYNCED:-1}" identity_loaded=1 identity_source=ri halted="${ONU_HALTED:-0}" \
			halt_reason=test onu_id=1
		: > "$F/sys/bus/platform/drivers/gpon-onu/1fb64000.pon/arm" ;;
	esac
}
rmmod() {
	echo "rmmod $*" >> "$F/trace"
	[ "$1" = "$RMMOD_FAIL" ] && return 1
	grep -v "^$(echo "$1" | tr - _) " "$F/modules" > "$F/modules.new"; mv "$F/modules.new" "$F/modules"
	case $(echo "$1" | tr - _) in
	ux3320) rm -rf "$F/sys/bus/i2c/drivers/ux3320b1" ;;
	ux3320_onu) rm -rf "$F/sys/bus/i2c/drivers/ux3320-onu" ;;
	bosa_rx) rm -rf "$F/sys/bus/i2c/drivers/bosa-rx" ;;
	en7571_laser) rm -rf "$F/sys/bus/i2c/drivers/en7571-laser" ;;
	gpon_rxmon) rm -rf "$F/sys/bus/platform/drivers/gpon-rxmon" ;;
	gpon_onu) rm -rf "$F/sys/bus/platform/drivers/gpon-onu" ;;
	esac
}
modprobe() { echo "modprobe $*" >> "$F/trace"; }
ip() { echo "ip $*" >> "$F/trace"; }
logger() { echo "logger $*" >> "$F/trace"; }
uci() { :; }
uname() { echo 0.0.0; }
sleep() {
	SLEEPS=$((${SLEEPS:-0} + 1))
	[ "$SLEEPS" -gt "${MAX_SLEEPS:-1000}" ] && { echo "(stopped after $SLEEPS sleeps)" >> "$F/trace"; exit 0; }
	[ -z "$ON_SLEEP" ] || . "$ON_SLEEP"
}
EOF
# a tool another script calls runs with the same stubs
for t in g2425g-gpon g2425g-gpon-onu; do
	mv "$B/$t" "$B/$t.sh"
	printf '#!/bin/sh\n. %s/stubs\n. %s/%s.sh\n' "$B" "$B" "$t" > "$B/$t"
	chmod +x "$B/$t"
done
chmod +x "$B/g2425g-omci"
# g2425g-fibre.init stop_service, run as a tool of its own
{ sed -n '/^stop_service() {/,/^}/p' "$tmp/fibre.init"; echo stop_service; } > "$B/fibre-stop.sh"

# run NAME TOOL ARGS...: a fresh fake root unless KEEP=1
run() {
	local name=$1 tool=$2 rc
	shift 2
	if [ -z "$KEEP" ]; then
		rm -rf "$F"
		mkdir -p "$F/sys/kernel/debug" "$F/run"
		: > "$F/modules"
		[ -z "$BOARD" ] || { mkdir -p "$F/sysinfo"; echo "$BOARD" > "$F/sysinfo/board_name"; }
		printf ' gpio-21  (                    |tx-disable          ) out hi\n' > "$F/sys/kernel/debug/gpio"
	fi
	: > "$F/trace"
	(
		cd "$tmp" || exit 1
		if [ "$tool" = g2425g-fibre ]; then
			# shellcheck disable=SC1090
			sh -c 's=$1 t=$2; shift 2; . "$s"; . "$t"' sh "$B/stubs" "$B/g2425g-fibre" > "$F/out" 2>&1
		else
			# dash's "." takes no arguments, so the tool's arguments
			# are set as the positional parameters before it is sourced
			sh -c 's=$1 t=$2; shift 2; . "$s"; . "$t"' sh "$B/stubs" "$B/$tool.sh" "$@" > "$F/out" 2>&1
		fi
	)
	rc=$?
	{ echo "== trace"; cat "$F/trace"; echo "== output"; cat "$F/out"; echo "== exit $rc"; } |
		sed "s#$F#@#g; s#$B#@bin#g; s#$tmp#@tmp#g" > "$tmp/got"
	if [ -n "$record" ]; then
		mkdir -p "$here/expected"
		cp "$tmp/got" "$here/expected/$name.trace"
		echo "recorded $name"
	elif cmp -s "$tmp/got" "$here/expected/$name.trace"; then
		passed=$((passed + 1))
	else
		failed=$((failed + 1))
		echo "FAIL: $name" >&2
		diff -u "$here/expected/$name.trace" "$tmp/got" >&2
	fi
}

# g2425g-gpon (receive-only tools)
run gpon-laser g2425g-gpon laser
run gpon-load-optics g2425g-gpon load optics
run gpon-load-phy g2425g-gpon load phy
run gpon-load-mac g2425g-gpon load mac
KEEP=1 run gpon-unload g2425g-gpon unload
GPIO_BITS=0 run gpon-load-gpio-low g2425g-gpon load mac
run gpon-status-empty g2425g-gpon status
printf '6 00 01\n' > "$tmp/bank6.txt"
KEEP= run gpon-load-optics-2 g2425g-gpon load optics
KEEP=1 run gpon-rxinit g2425g-gpon rxinit "$tmp/bank6.txt"
KEEP=1 run gpon-status g2425g-gpon status

# g2425g-gpon-onu (transmit-capable driver), from the optics loaded
run onu-load-no-i2c g2425g-gpon-onu load
run onu-prep g2425g-gpon load mac
KEEP=1 run onu-load g2425g-gpon-onu load
KEEP=1 run onu-arm g2425g-gpon-onu arm
KEEP=1 run onu-disarm g2425g-gpon-onu disarm
KEEP=1 run onu-status g2425g-gpon-onu status
KEEP=1 run onu-halt g2425g-gpon-onu halt
KEEP=1 run fibre-stop-running fibre-stop
KEEP=1 run onu-unload g2425g-gpon-onu unload

# a halt is sticky until the driver is reloaded: the fibre service's stop
# (and so its restart) unloads a halted ONU, and does nothing once unloaded
KEEP=1 ONU_HALTED=1 run onu-load-halted g2425g-gpon-onu load
KEEP=1 run fibre-stop-halted fibre-stop
KEEP=1 run fibre-stop-unloaded fibre-stop
KEEP=1 ONU_HALTED=1 run onu-load-halted g2425g-gpon-onu load
KEEP=1 RMMOD_FAIL=gpon_onu run fibre-stop-rmmod-fails fibre-stop

# g2425g-fibre: a cold start up to the watch loop, and a halted ONU
# (26 sleeps: two 2 s waits, then four 30 s ones in 5 s steps)
mkdir -p "$tmp/rxinit"
printf '6 00 01\n' > "$tmp/rxinit/bank6.txt"
printf '3 00 01\n' > "$tmp/rxinit/bank3.txt"
RXINIT_DIR=$tmp/rxinit MAX_SLEEPS=26 run fibre-cold g2425g-fibre
RXINIT_DIR=$tmp/rxinit ONU_HALTED=1 run fibre-halted g2425g-fibre
RXINIT_DIR=$tmp/rxinit ONU_SYNCED=0 MAX_SLEEPS=6 run fibre-no-signal g2425g-fibre
# the back-off before a re-arm (issue #136): the phase follows the driver
# while it waits, the wait stays 30 s, and a halt ends it. ON_SLEEP runs at
# every sleep: it changes the driver's state and traces time, phase, message.
cat > "$tmp/backoff" <<'EOS'
T=$((${T:-0} + $1))
echo "sleep $1 (t=$T) phase=$(cat "$F/run/g2425g-fibre/phase") last=$(cat "$F/run/g2425g-fibre/last")" >> "$F/trace"
set_status() { sed -i "$1" "$F"/sys/bus/platform/drivers/gpon-onu/1fb64000.pon/status; }
case "$BACKOFF $T" in
"o5 14") set_status 's/^state=.*/state=O5/' ;;
"o5 24") set_status 's/^state=.*/state=O2/; s/^synced=.*/synced=0/' ;;
"o5 29") set_status 's/^synced=.*/synced=1/' ;;
"halt 14") set_status 's/^halted=.*/halted=1/' ;;
esac
EOS
ON_SLEEP=$tmp/backoff BACKOFF=o5 RXINIT_DIR=$tmp/rxinit MAX_SLEEPS=12 run fibre-backoff-o5 g2425g-fibre
ON_SLEEP=$tmp/backoff BACKOFF=halt RXINIT_DIR=$tmp/rxinit MAX_SLEEPS=12 run fibre-backoff-halt g2425g-fibre

# another optics chip than the UX3320: bosa-rx in its place, never the ONU driver
OTHER_CHIP=GN25L98:receive run other-load-mac g2425g-gpon load mac
KEEP=1 OTHER_CHIP=GN25L98:receive run other-load-again g2425g-gpon load mac
KEEP=1 run other-onu-refused g2425g-gpon-onu load
KEEP=1 run other-unload g2425g-gpon unload
OTHER_CHIP=GN25L98:receive OPTICS_OPTS=startup_key=1 run other-load-key g2425g-gpon load optics
OTHER_CHIP=M02181C:receive OPTICS_OPTS="chip=m02181c code=a1b2c3d4" run other-load-code g2425g-gpon load optics
OTHER_CHIP=GN25L98:receive SOFT=0 run other-not-held-off g2425g-gpon load mac
OTHER_CHIP=unknown:none run other-unknown g2425g-gpon load mac
OTHER_CHIP=nothing run other-nothing g2425g-gpon load mac
OTHER_CHIP=GN28L96:readings run other-readings g2425g-gpon load mac
OTHER_CHIP=GN25L98:receive RXINIT_DIR=$tmp/rxinit run other-fibre g2425g-fibre
OTHER_CHIP=unknown:none RXINIT_DIR=$tmp/rxinit run other-fibre-unknown g2425g-fibre

# the Richerlink RH821GWV-DG: GPIO 16 and the EN7571, with no receive init; the
# fibre service loads everything from nothing
export BOARD=richerlink,rh821gwv-dg GPIO_CTRL1=0x1 GPIO_BITS=0x10000
run rh821gwv-onu-load g2425g-gpon-onu load
KEEP=1 run rh821gwv-onu-arm g2425g-gpon-onu arm
KEEP=1 run rh821gwv-onu-unload g2425g-gpon-onu unload
GPIO_BITS=0x200000 run rh821gwv-gpio-low g2425g-gpon-onu load
LASER_HELD=0 run rh821gwv-not-held-off g2425g-gpon-onu load
MAX_SLEEPS=26 run rh821gwv-fibre-cold g2425g-fibre
unset BOARD GPIO_CTRL1 GPIO_BITS

# without the include every tool stops before it touches anything
if [ -f "$B/lib/gpon.sh" ]; then
	mv "$B/lib/gpon.sh" "$B/lib/gpon.sh.away"
	run no-include-gpon g2425g-gpon load mac
	run no-include-onu g2425g-gpon-onu load
	RXINIT_DIR=$tmp/rxinit run no-include-fibre g2425g-fibre
	mv "$B/lib/gpon.sh.away" "$B/lib/gpon.sh"
fi

# g2425g-fibre.init wan_on_pon: an interface on gpon.sh's GPON_NETDEV
# (pon0) or a VLAN on it, or a bridge port on one, against a fake "uci
# show network"
sed -n '/^wan_on_pon() {/,/^}/p' "$onu/files/g2425g-fibre.init" > "$tmp/wan_on_pon"
wop() { # name, want (0 on the fibre, 1 not), uci show lines...
	local name=$1 want=$2 got
	shift 2
	printf '%s\n' "$@" > "$tmp/uci-network"
	got=$(uci() { cat "$tmp/uci-network"; }; . "$pkg/files/gpon.sh"; . "$tmp/wan_on_pon"; wan_on_pon; echo $?)
	if [ "$got" = "$want" ]; then
		passed=$((passed + 1))
	else
		echo "FAIL wan_on_pon $name: $got, want $want"
		failed=$((failed + 1))
	fi
}
if [ -z "$record" ]; then
	wop pon0 0 "network.wan=interface" "network.wan.device='pon0'"
	wop vlan 0 "network.lan.device='br-lan'" "network.internet.device='pon0.100'"
	wop eth 1 "network.wan.device='eth0'" "network.wan6.device='@wan'"
	wop other-vlan 1 "network.wan.device='eth0.100'" "network.x.device='pon00'"
	# bridge mode (g2425g.voice wan_bridge): a bridge port on the fibre
	wop bridge-vlan 0 "network.wan.device='br-wan'" "network.cfg0a.ports='lan4' 'pon0.100'"
	wop bridge-shared-port 0 "network.wan.device='br-wan'" "network.cfg09.name='lan1.100'" "network.cfg0a.ports='lan1.100' 'pon0.100'"
	wop bridge-pon 0 "network.wan.device='br-wan'" "network.cfg0a.ports='pon0' 'lan4'"
	# passthrough (g2425g.voice wan_passthrough): dials on the fibre VLAN
	wop passthrough 0 "network.wan=interface" "network.wan.proto='pppoept'" "network.wan.device='pon0.100'" "network.wan.downstream='lan1.100'"
	wop bridge-lan 1 "network.cfg01.ports='lan1' 'lan2'" "network.wan.device='br-wan'" "network.cfg0a.ports='lan4' 'pon00'"
fi

[ -n "$record" ] && exit 0
echo "g2425g-gpon scripts: $passed passed, $failed failed"
[ "$failed" = 0 ]
