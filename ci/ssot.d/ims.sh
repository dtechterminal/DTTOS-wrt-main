#!/bin/sh
# ci/ssot.d/ims.sh: the literals g2425g-ims must keep outside ucode agree
# with their homes. No ucode needed (packages/g2425g-ims/tests/run.sh checks
# the init block with the host ucode as well):
# - g2425g-ims.init's block of shell values: the run dir and the re-provision
#   default (g2425g-voice voice.uc IMS_RUN_DIR, IMS_INTERVAL), mode off and
#   the WAN default (cortex.ims ims.uc MODE_OFF, MAIN_DEFAULTS);
# - the shipped config: its values are the defaults, the commented ones are
#   what unset means (ims.uc DEFAULT_PROFILE, voice.uc IMS_INTERVAL,
#   IMS_HANDOFF, DEFAULT_LINE);
# - the Makefile's repository default is ci/build.sh's REPO default.
set -e
I=packages/g2425g-ims
V=packages/g2425g-voice/files/voice.uc
bad=0

# same NAME A B: report when they differ (or either is empty)
same() {
	if [ -z "$2" ] || [ "$2" != "$3" ]; then
		echo "$1: '$2' != '$3'"
		bad=1
	fi
}

# one-line string constant NAME of a ucode file: export const NAME = '...';
uc_str() {
	sed -n "s/^export const $2 = '\\([^']*\\)';.*/\\1/p" "$1"
}

# shell assignment NAME=value of the init script's block
init_val() {
	sed -n "s/^$1=//p" "$I/files/g2425g-ims.init"
}

# config value: [#]option NAME 'value' (first match)
conf_val() {
	sed -n "s/^	#*option $1 '\\([^']*\\)'.*/\\1/p" "$I/files/g2425g-ims.config" | head -n 1
}

ims_default() {
	sed -n "/^export const MAIN_DEFAULTS = {/,/^};/p" "$I/files/ims.uc" |
		sed -n "s/.*[ {,]$1: '\\([^']*\\)'.*/\\1/p"
}

interval=$(sed -n 's/^export const IMS_INTERVAL = { default: \([0-9]*\),.*/\1/p' "$V")
handoff_acc=$(sed -n "s/^export const IMS_HANDOFF = { account: '\\([^']*\\)'.*/\\1/p" "$V")

same "init RUN_DIR / voice.uc IMS_RUN_DIR" "$(init_val RUN_DIR)" "$(uc_str "$V" IMS_RUN_DIR)"
same "init IMS_INTERVAL_DEFAULT / voice.uc IMS_INTERVAL.default" "$(init_val IMS_INTERVAL_DEFAULT)" "$interval"
same "init IMS_MODE_OFF / ims.uc MODE_OFF" "$(init_val IMS_MODE_OFF)" "$(uc_str "$I/files/ims.uc" MODE_OFF)"
same "init IMS_MODE_DEFAULT" "$(init_val IMS_MODE_DEFAULT)" '$IMS_MODE_OFF'
grep -q '^export const DEFAULT_MODE = MODE_OFF;' "$I/files/ims.uc" ||
	{ echo "ims.uc DEFAULT_MODE is not MODE_OFF (init IMS_MODE_DEFAULT says so)"; bad=1; }
same "init IMS_WAN_DEFAULT / ims.uc MAIN_DEFAULTS.wan_interface" "$(init_val IMS_WAN_DEFAULT)" "$(ims_default wan_interface)"

same "config mode / ims.uc MODE_OFF" "$(conf_val mode)" "$(uc_str "$I/files/ims.uc" MODE_OFF)"
same "config profile / ims.uc DEFAULT_PROFILE" "$(conf_val profile)" "$(uc_str "$I/files/ims.uc" DEFAULT_PROFILE)"
same "config asn_source / ims.uc MAIN_DEFAULTS" "$(conf_val asn_source)" "$(ims_default asn_source)"
same "config wan_interface / ims.uc MAIN_DEFAULTS" "$(conf_val wan_interface)" "$(ims_default wan_interface)"
same "config #interval / voice.uc IMS_INTERVAL.default" "$(conf_val interval)" "$interval"
same "config #voice_account / voice.uc IMS_HANDOFF.account" "$(conf_val voice_account)" "$handoff_acc"
same "config #line / voice.uc DEFAULT_LINE" "$(conf_val line)" "$(uc_str "$V" DEFAULT_LINE)"

same "Makefile G2425G_REPO default / ci/build.sh REPO default" \
	"$(sed -n 's/^G2425G_REPO:=$(or $(GITHUB_REPOSITORY),\([^)]*\))$/\1/p' "$I/Makefile")" \
	"$(sed -n 's/^[[:space:]]*REPO=${REPO:-${GITHUB_REPOSITORY:-\([^}][^}]*\)}}$/\1/p' ci/build.sh)"

# owners hold a fact once: the rules in ims.tsv let an owner file keep its
# copy, so a second copy inside the owner is caught here
# once FILE PATTERN WHAT: the fixed string occurs on exactly one line
once() {
	n=$(grep -cF -- "$2" "$1" || true)
	[ "$n" = 1 ] || { echo "$1: $3 ('$2') on $n lines, want 1"; bad=1; }
}
once "$I/files/g2425g-ims.init" /var/run/g2425g-ims "the run dir (RUN_DIR)"
once "$I/files/g2425g-ims.init" "=$interval" "the re-provision default (IMS_INTERVAL_DEFAULT)"
if grep -nE '(^|[^0-9])(300|86400)([^0-9]|$)' "$I/files/g2425g-ims.init"; then
	echo "g2425g-ims.init: an interval range literal (voice.uc IMS_INTERVAL min/max; the init takes them from ucode)"
	bad=1
fi
once "$I/files/ims.uc" "'jio'" "the Jio profile id (JIO_PROFILE)"
once "$I/files/ims.uc" "'standard'" "the standard profile id (DEFAULT_PROFILE)"
once "$I/files/ims.uc" "transport-ims-tls" "the IMS transport (IMS_TRANSPORT)"
if grep -n '/var/run/g2425g-ims' "$I/files/ims.uc"; then
	echo "ims.uc: the run dir literal (voice.uc IMS_RUN_DIR)"
	bad=1
fi

[ "$bad" = 0 ] || exit 1
echo "g2425g-ims: init values, config defaults and the repository agree with their homes"
