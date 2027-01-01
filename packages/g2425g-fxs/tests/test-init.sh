#!/bin/sh
# Host test for /etc/init.d/g2425g-fxs: who may load the FXS stack at
# boot ("start"). Sources the init script with rc.common, UCI and the
# loader stubbed out; nothing touches the host's modules or /etc.
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
passed=0 failed=0

# rc.common / functions.sh stubs
config_load() { :; }
config_get_bool() { eval "$1=\${FXS_ENABLED:-0}"; }
config_get() { eval "$1=\${FXS_MODE:-$4}"; }
uci() { [ "$3" = g2425g-voice.main.enabled ] && echo "$VOICE_ENABLED"; }
logger() { shift 3; echo "$*" >> "$tmp/log"; }

FXS_ENV=$here/../files/fxs.env
. "$here/../files/g2425g-fxs.init"

BOOT_HEALTHY=$tmp/boot-healthy
COMMIT_PENDING=$tmp/commit-pending
BOOTCOUNT=$tmp/g2425g-bootcount
UPTIME=$tmp/uptime
do_load() { echo "load $1" >> "$tmp/loads"; }

# $1 label, $2 expected (load MODE | none); env: FXS_ENABLED VOICE_ENABLED
# healthy=0|1 pending=0|1, bootcount=0|1 (default 1), uptime (default 60)
check() {
	rm -f "$tmp/loads" "$BOOT_HEALTHY" "$COMMIT_PENDING" "$BOOTCOUNT"
	[ "$healthy" = 1 ] && touch "$BOOT_HEALTHY"
	[ "$pending" = 1 ] && touch "$COMMIT_PENDING"
	[ "${bootcount:-1}" = 1 ] && { echo '#!/bin/sh' > "$BOOTCOUNT"; chmod +x "$BOOTCOUNT"; }
	echo "${uptime:-60}.42 1.00" > "$UPTIME"
	start >/dev/null 2>&1
	got=$(cat "$tmp/loads" 2>/dev/null)
	[ -n "$got" ] || got=none
	if [ "$got" = "$2" ]; then
		passed=$((passed + 1))
	else
		failed=$((failed + 1))
		echo "FAIL: $1: got '$got', want '$2'" >&2
	fi
}

FXS_ENABLED=0 VOICE_ENABLED=0 healthy=1 pending=0 check "fxs disabled" none
FXS_ENABLED=1 VOICE_ENABLED=0 healthy=1 pending=0 check "healthy boot" "load identify"
FXS_ENABLED=1 FXS_MODE=voice VOICE_ENABLED=0 healthy=1 pending=0 check "healthy boot, mode voice" "load voice"
FXS_ENABLED=1 VOICE_ENABLED=1 healthy=1 pending=0 check "g2425g-voice owns the stack" none
FXS_ENABLED=1 VOICE_ENABLED=0 healthy=0 pending=0 check "boot not marked healthy" none
FXS_ENABLED=1 VOICE_ENABLED=0 healthy=1 pending=1 check "trial boot (commit pending)" none
FXS_ENABLED=1 VOICE_ENABLED=0 healthy=0 pending=0 uptime=4000 check "bootcount installed: uptime alone is not enough" none
FXS_ENABLED=1 VOICE_ENABLED=0 healthy=0 pending=0 bootcount=0 uptime=60 check "no bootcount, 1 minute up" none
FXS_ENABLED=1 VOICE_ENABLED=0 healthy=0 pending=0 bootcount=0 uptime=300 check "no bootcount, 5 minutes up" "load identify"
FXS_ENABLED=1 VOICE_ENABLED=0 healthy=0 pending=1 bootcount=0 uptime=4000 check "no bootcount, trial boot" none

# the message names the init script, not /etc/rc.common ($0)
rm -f "$tmp/log"
FXS_ENABLED=1 VOICE_ENABLED=0 healthy=0 pending=0 check "message check" none
if grep -q "Run '/etc/init.d/g2425g-fxs start'" "$tmp/log" && ! grep -q "rc.common" "$tmp/log"; then
	passed=$((passed + 1))
else
	failed=$((failed + 1))
	echo "FAIL: unhealthy-boot message must name /etc/init.d/g2425g-fxs: $(cat "$tmp/log")" >&2
fi

# the manual verb stays ungated (g2425g-voice's run wrapper calls it)
rm -f "$tmp/loads" "$BOOT_HEALTHY"
touch "$COMMIT_PENDING"
VOICE_ENABLED=1 load voice >/dev/null 2>&1
if [ "$(cat "$tmp/loads" 2>/dev/null)" = "load voice" ]; then
	passed=$((passed + 1))
else
	failed=$((failed + 1))
	echo "FAIL: 'load voice' must not be gated" >&2
fi

ok() { passed=$((passed + 1)); }
bad() { failed=$((failed + 1)); echo "FAIL: $*" >&2; }

# firmware list: the shipped file; nothing when it is missing
FW_LIST=$here/../files/firmware.list
want="DXS_FW.bin DXS_BBD_IBB12.bin"
[ "$(echo $(fw_files))" = "$want" ] && ok || bad "fw_files from firmware.list"
[ "$(fw_file 1)" = DXS_FW.bin ] && [ "$(fw_file 2)" = DXS_BBD_IBB12.bin ] && ok || bad "fw_file 1/2"
FW_LIST=$tmp/no-such-list
[ -z "$(fw_files)" ] && [ -z "$(fw_file 1)" ] && ok || bad "fw_files without a list"
FW_LIST=$here/../files/firmware.list

# the facts the init takes from fxs.env
[ "$FW_DIR" = /lib/firmware/airoha-voice ] && [ "$STATE_FILE" = /var/run/g2425g-fxs.state ] &&
	[ "$LINE_DEV" = /dev/en75xx-fxs ] && ok || bad "fxs.env paths: $FW_DIR $STATE_FILE $LINE_DEV"

# do_load (the real one, sourced again) against a fake device tree,
# firmware directory and driver: what it loads, in which order, with
# which options, and which blob each mode needs
. "$here/../files/g2425g-fxs.init"
DT=$tmp/dt DT_PCM=$tmp/dt/pcm DT_CSI=$tmp/dt/csi DT_DXS=$tmp/dt/dxs DT_SLIC=$tmp/dt/csi/slic
mkdir -p "$DT_PCM" "$DT_CSI" "$DT_DXS" "$tmp/drv"
FW_DIR=$tmp/fw STATE_FILE=$tmp/state DRV_DXS=$tmp/drv FW_LIST=$here/../files/firmware.list
insmod() { echo "insmod $*" >> "$tmp/mods"; }
rmmod() { echo "rmmod $*" >> "$tmp/mods"; }
dmesg() { printf '%s\n' "[ 0.9] DXS 0: starting basic access test" "[ 1.0] en75xx-dxs-fxs: DXS ROM: HW 0x1, FW 0x2, x"; }
module_loaded() { [ -n "$LOADED" ]; }
fxs_users() { :; }

# $1 label, $2 mode, $3 expected return code; blobs in $tmp/fw: $FWS
load_check() {
	rm -rf "$FW_DIR" "$tmp/mods" "$tmp/log" "$STATE_FILE"
	mkdir -p "$FW_DIR"
	for f in $FWS; do echo x > "$FW_DIR/$f"; done
	LOADED= do_load "$2" >/dev/null 2>&1
	rc=$?
	[ "$rc" = "$3" ] && ok || bad "$1: do_load $2 returned $rc, want $3 ($(cat "$tmp/log" 2>/dev/null))"
}

touch "$DRV_DXS/dxs-fxs"
FWS="DXS_FW.bin DXS_BBD_IBB12.bin" load_check "both blobs, voice" voice 0
cat > "$tmp/want" <<'X'
insmod en75xx-lec
insmod en75xx-pcm rx_byteswap=1
insmod en75xx-voice
insmod en75xx-isi-spi
insmod drv_tapi_dxs
insmod en75xx-slic-dxs bringup_mode=voice
X
cmp -s "$tmp/mods" "$tmp/want" && ok || bad "load order/options: $(cat "$tmp/mods")"
# the state file holds exactly STATE_KEYS, in that order
[ "$(echo $(sed 's/=.*//' "$STATE_FILE"))" = "$STATE_KEYS" ] && ok || bad "state keys: $(cat "$STATE_FILE")"
grep -qx 'result=passed' "$STATE_FILE" && grep -qx 'rom=HW 0x1' "$STATE_FILE" && ok || bad "state values: $(cat "$STATE_FILE")"

FWS= load_check "no blobs, identify" identify 0
FWS= load_check "no blobs, firmware" firmware 1
grep -q "needs $FW_DIR/DXS_FW.bin\. Get it back" "$tmp/log" && [ ! -s "$tmp/mods" ] && ok || bad "firmware message: $(cat "$tmp/log")"
FWS=DXS_FW.bin load_check "firmware only, start" start 0
FWS=DXS_FW.bin load_check "firmware only, bbd" bbd 1
grep -q "needs $FW_DIR/DXS_BBD_IBB12.bin (README" "$tmp/log" && ok || bad "BBD message: $(cat "$tmp/log")"
FWS=DXS_FW.bin load_check "firmware only, voice" voice 1
FW_LIST=$tmp/no-such-list
FWS="DXS_FW.bin DXS_BBD_IBB12.bin" load_check "no list, firmware" firmware 1
FW_LIST=$here/../files/firmware.list
rm -f "$DRV_DXS/dxs-fxs"
FWS="DXS_FW.bin DXS_BBD_IBB12.bin" load_check "driver did not bind" calibrate 1
grep -qx 'result=failed' "$STATE_FILE" && ok || bad "failed state: $(cat "$STATE_FILE")"

# unload: every module, in reverse order, and the state file goes
rm -f "$tmp/mods"; echo x > "$STATE_FILE"
LOADED=1 stop >/dev/null 2>&1
printf 'rmmod %s\n' en75xx-slic-dxs drv_tapi_dxs en75xx-isi-spi en75xx-voice en75xx-pcm en75xx-lec > "$tmp/want"
cmp -s "$tmp/mods" "$tmp/want" && [ ! -e "$STATE_FILE" ] && ok || bad "unload order: $(cat "$tmp/mods")"

echo "g2425g-fxs: $passed passed, $failed failed"
[ "$failed" = 0 ]
