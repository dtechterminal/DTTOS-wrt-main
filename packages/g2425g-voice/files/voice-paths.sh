# SPDX-License-Identifier: GPL-2.0-only
#
# /usr/share/g2425g-voice/paths.sh: the paths and limits of the phone
# service that its shell scripts share (the init script, the run wrapper,
# calllog and the add-on installer source it with "."). Plain assignments
# and two small functions, no ucode: the run wrapper is on the boot path.
# Every value is the g2425g.voice export of the same name (files/voice.uc);
# ci/ssot.d/voice.sh and tests/run.sh check that they agree.

# runtime state (tmpfs): state.json for cortex.voice, the generator's
# summary, the add-on installer's progress and lock, the call log's mark
STATE_DIR=/var/run/g2425g-voice
STATE_FILE=$STATE_DIR/state.json
RENDER_FILE=$STATE_DIR/render.json
ADDON_STATE=$STATE_DIR/addon.json
ADDON_LOCK=$STATE_DIR/addon.lock
CALLS_SEEN=$STATE_DIR/calls.seen
# the generated Asterisk configuration (tmpfs)
ETC_DIR=/var/etc/g2425g-voice/asterisk

# Asterisk
ASTERISK_BIN=/usr/sbin/asterisk
ASTERISK_CTL=/var/run/asterisk/asterisk.ctl
MODULE_DIR=/usr/lib/asterisk/modules

# the phone port: line N is ${FXS_DEVICE}N
FXS_DEVICE=/dev/en75xx-fxs
# its DXS firmware: the names g2425g-fxs lists, else these
DXS_FW_DIR=/lib/firmware/airoha-voice
DXS_FW_LIST=/usr/share/g2425g-fxs/firmware.list
DXS_FW_FALLBACK="DXS_FW.bin DXS_BBD_IBB12.bin"

# the call log (tmpfs, a copy on flash), the calls cortex.voice returns,
# and the call trace (rotated at CALL_TRACE_MAX bytes)
CALL_LOG=/var/log/g2425g-voice/calls.csv
CALL_LOG_KEEP=/etc/g2425g-voice/calls.csv
CALL_LOG_MAX=200
CALL_TRACE=/var/log/asterisk/calltrace.log
CALL_TRACE_MAX=196608
CALL_TRACE_METHODS="INVITE ACK CANCEL BYE UPDATE PRACK REFER INFO"

# the CA bundle (ca-bundle) that HTTPS downloads and SIP over TLS check
# servers against
CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt

# the free space (KB) the voice add-on install needs in /usr
# (voice-addon.sh space_check); ci/build.sh keeps the tar
# under it. It was 8000 with libopenssl3 and libatomic1 in the add-on (a
# 5940 KB tar, about 7 MB installed); both are in the image now, and their
# tar entries are 1860 KB, so 6140. The tar is about 4080 KB (estimated
# from the apks; the release build prints the real size and fails at
# ADDON_KB or more). The installed size is not measured yet.
ADDON_KB=6140

# the uci path of the one country the user picks at setup (ISO 3166-1
# alpha-2): every country-derived setting follows it (the radios'
# wireless.*.country, the phone tone region). uci-defaults/94-g2425g-country
# has it too: that also runs on routers without this package.
COUNTRY_UCI=cortex.setup.country

# write_state FILE STATE DETAIL: {"state","detail","time"}, atomically
write_state() {
	mkdir -p "${1%/*}"
	printf '{"state":"%s","detail":"%s","time":%s}\n' "$2" "$3" "$(date +%s)" > "$1.tmp" &&
		mv "$1.tmp" "$1"
}

# set_state STATE DETAIL: the service's state.json, which cortex.voice reports
set_state() {
	write_state "$STATE_FILE" "$1" "$2"
}
