#!/bin/sh
# ci/ssot.d/voice.sh: the shell scripts of g2425g-voice take their paths and
# limits from files/voice-paths.sh; each value there must be the voice.uc
# (g2425g.voice) export of the same name. No ucode needed: voice.uc's
# one-line constants ('string', `template ${NAME}`, number, [ 'a', 'b' ])
# are read with awk. packages/g2425g-voice/tests/run.sh checks the same with
# the host ucode.
set -e
F=packages/g2425g-voice/files
NAMES="STATE_DIR STATE_FILE RENDER_FILE ADDON_STATE ADDON_LOCK CALLS_SEEN ETC_DIR ASTERISK_BIN ASTERISK_CTL
MODULE_DIR FXS_DEVICE DXS_FW_DIR DXS_FW_LIST DXS_FW_FALLBACK CALL_LOG CALL_LOG_KEEP CALL_LOG_MAX CALL_TRACE
CALL_TRACE_MAX CALL_TRACE_METHODS COUNTRY_UCI CA_BUNDLE"

# NAME=value of voice-paths.sh, as the shell sees it
sh_vals() {
	# shellcheck disable=SC2016
	sh -c '. "$1"; shift; for n in "$@"; do eval "v=\$$n"; printf "%s=%s\n" "$n" "$v"; done' _ "$F/voice-paths.sh" $NAMES
}

# NAME=value of voice.uc's constants
uc_vals() {
	awk -v names="$NAMES" '
	BEGIN { n = split(names, want, /[ \n]+/) }
	/^(export )?const [A-Z_][A-Z0-9_]* = .*;$/ {
		line = $0
		sub(/^(export )?const /, "", line)
		name = line; sub(/ = .*/, "", name)
		expr = line; sub(/^[A-Z0-9_]+ = /, "", expr); sub(/;$/, "", expr)
		if (expr ~ /^'\''[^'\'']*'\''$/) val[name] = substr(expr, 2, length(expr) - 2)
		else if (expr ~ /^[0-9]+$/) val[name] = expr
		else if (expr ~ /^`[^`]*`$/) {
			s = substr(expr, 2, length(expr) - 2)
			while (match(s, /\$\{[A-Z_][A-Z0-9_]*\}/)) {
				ref = substr(s, RSTART + 2, RLENGTH - 3)
				if (!(ref in val)) { s = ""; break }
				s = substr(s, 1, RSTART - 1) val[ref] substr(s, RSTART + RLENGTH)
			}
			if (s != "") val[name] = s
		}
		else if (expr ~ /^\[( *'\''[^'\'']*'\'',?)* *\]$/) {
			s = expr; gsub(/[][,'\'']/, " ", s); gsub(/ +/, " ", s); sub(/^ /, "", s); sub(/ $/, "", s)
			val[name] = s
		}
	}
	END { for (i = 1; i <= n; i++) if (want[i] != "") printf "%s=%s\n", want[i], (want[i] in val) ? val[want[i]] : "(not a one-line constant in voice.uc)" }
	' "$F/voice.uc"
}

a=$(sh_vals)
b=$(uc_vals)
if [ "$a" != "$b" ]; then
	echo "voice-paths.sh and voice.uc disagree (< voice-paths.sh, > voice.uc):"
	printf '%s\n' "$a" > "${TMPDIR:-/tmp}/voice-ssot.$$.a"
	printf '%s\n' "$b" > "${TMPDIR:-/tmp}/voice-ssot.$$.b"
	diff "${TMPDIR:-/tmp}/voice-ssot.$$.a" "${TMPDIR:-/tmp}/voice-ssot.$$.b" || true
	rm -f "${TMPDIR:-/tmp}/voice-ssot.$$.a" "${TMPDIR:-/tmp}/voice-ssot.$$.b"
	exit 1
fi
echo "voice-paths.sh: $(printf '%s\n' "$a" | wc -l) values match voice.uc"

# the start script that also runs on routers without this package
home=$(sed -n 's/^home=//p' configs/files/etc/uci-defaults/94-g2425g-country)
if [ "$home" != "$(printf '%s\n' "$b" | sed -n 's/^COUNTRY_UCI=//p')" ]; then
	echo "94-g2425g-country: home=$home is not voice.uc COUNTRY_UCI"
	exit 1
fi
