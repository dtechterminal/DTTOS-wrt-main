#!/bin/sh
# Host test for configs/files/etc/uci-defaults/93-g2425g-https-redirect
# (plain HTTP on :80 redirects to HTTPS), against the fake uci of the omci
# tests (packages/g2425g-omci/tests/fake/uci: the configs are one JSON file).
# Nothing here touches a router.
#
#   tools/test/https-redirect/test.sh
#
# Also checks the reason the redirect is safe for slot-B trial boots: none
# of the files that decide or read "boot healthy" fetches the web interface,
# so a 307 on :80 cannot make a good boot look bad.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
SCRIPT=$TOP/configs/files/etc/uci-defaults/93-g2425g-https-redirect
FAKE=$TOP/packages/g2425g-omci/tests/fake/uci
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-https-redirect.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
ln -s "$FAKE" "$T/bin/uci"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2' want '$3')"; fi; }

# the marker option, from the script itself (its one home)
MARK=$(sed -n 's/^uci set uhttpd\.main\.\([a-z0-9_]*\)=.1.$/\1/p' "$SCRIPT" | grep -v '^redirect_https$')
[ -n "$MARK" ] || { echo "FAIL no marker option in $SCRIPT"; exit 1; }

# conf JSON-OPTIONS-OF-main: a uhttpd config with a main section and stock's
# certificate defaults section
conf() {
	printf '{ "uhttpd": [ [ "main", "uhttpd", { "listen_http": [ "0.0.0.0:80", "[::]:80" ], "listen_https": [ "0.0.0.0:443", "[::]:443" ]%s } ], [ "defaults", "cert", { "key_type": "ec" } ] ] }\n' "$1" >"$T/uci.json"
}
# run the script the way /etc/init.d/boot does: sourced in a subshell from
# /etc/uci-defaults; it is deleted only when it exits 0
run() { (cd "$T" && FAKE_UCI="$T/uci.json" PATH="$T/bin:$PATH" sh -c '. "$1"' sh "$SCRIPT"); }
get() { FAKE_UCI="$T/uci.json" "$FAKE" -q get "$1" || true; }

# stock config on a fresh install, or the first image with this script on a
# kept config: stock writes '0' itself -> on, marker set
conf ', "redirect_https": "0"'
run; eq "stock '0': exit status" "$?" 0
eq "stock '0': redirect on" "$(get uhttpd.main.redirect_https)" 1
eq "stock '0': marker set" "$(get "uhttpd.main.$MARK")" 1
eq "stock '0': listeners untouched" "$(get uhttpd.main.listen_http)" "0.0.0.0:80 [::]:80"

# option missing (deleted by hand) and no marker -> on
conf ''
run; eq "unset: exit status" "$?" 0
eq "unset: redirect on" "$(get uhttpd.main.redirect_https)" 1
eq "unset: marker set" "$(get "uhttpd.main.$MARK")" 1

# the owner turned it off after the first run (marker kept over sysupgrade)
conf ", \"redirect_https\": \"0\", \"$MARK\": \"1\""
cp "$T/uci.json" "$T/before.json"
run; eq "owner off: exit status" "$?" 0
cmp -s "$T/uci.json" "$T/before.json" && ok "owner off: config unchanged" || bad "owner off: config changed"
eq "owner off: still off" "$(get uhttpd.main.redirect_https)" 0

# already on with the marker -> nothing written
conf ", \"redirect_https\": \"1\", \"$MARK\": \"1\""
cp "$T/uci.json" "$T/before.json"
run; eq "already on: exit status" "$?" 0
cmp -s "$T/uci.json" "$T/before.json" && ok "already on: config unchanged" || bad "already on: config changed"

# no uhttpd config (uhttpd not installed) -> nothing written, exit 0
printf '{ "network": [ [ "lan", "interface", { "proto": "static" } ] ] }\n' >"$T/uci.json"
cp "$T/uci.json" "$T/before.json"
run; eq "no uhttpd: exit status" "$?" 0
cmp -s "$T/uci.json" "$T/before.json" && ok "no uhttpd: config unchanged" || bad "no uhttpd: config changed"

# a main section of another type is not uhttpd's -> left alone
printf '{ "uhttpd": [ [ "main", "cert", { "key_type": "ec" } ] ] }\n' >"$T/uci.json"
cp "$T/uci.json" "$T/before.json"
run; eq "main not a uhttpd section: exit status" "$?" 0
cmp -s "$T/uci.json" "$T/before.json" && ok "main not a uhttpd section: unchanged" || bad "main not a uhttpd section: changed"

# The boot-healthy test and the trial machinery must never fetch the web
# interface (a 307 on :80 would then read as "unhealthy" and roll back).
# These are the runtime copies AGENTS.md lists, plus the dead-man and its
# respawn; ci/build.sh only holds the names.
H=
for f in configs/files/etc/init.d/g2425g-bootcount configs/files/usr/share/rpcd/ucode/g2425g-slot.uc \
         packages/g2425g-fxs/files/g2425g-fxs.init packages/g2425g-voice/files/g2425g-voice.run \
         configs/files/sbin/g2425g-deadman configs/files/etc/rc.local; do
	[ -f "$TOP/$f" ] || { bad "boot-healthy file missing: $f"; continue; }
	h=$(grep -nE 'https?://|wget|curl|uclient-fetch|:80([^0-9]|$)' "$TOP/$f") && H="$H
$f: $h"
done
[ -z "$H" ] && ok "boot-healthy files fetch nothing over HTTP" || bad "boot-healthy files use HTTP:$H"

# Why :80 keeps serving when there is no certificate: uhttpd's init passes
# -q (redirect) whenever HTTPS is configured, even without a certificate,
# but it adds the -s TLS listeners only inside the certificate block. Without
# a TLS listener uh_first_tls_port() (listen.c) finds none and uhttpd does
# not redirect. Checked only when an OpenWrt tree is present (OPENWRT_DIR,
# default <top>/openwrt).
INIT=${OPENWRT_DIR:-$TOP/openwrt}/package/network/services/uhttpd/files/uhttpd.init
if [ -f "$INIT" ]; then
	b=$(awk '
		/libustream-ssl\.so.*-n "\$https"/ { o = 1 }
		o && /-f "\$UHTTPD_CERT" -a -f "\$UHTTPD_KEY" \] && \{/ { c = 1 }
		c && /procd_append_param command -s / { s = 1 }
		o && /redirect_https "-q"/ { q = 1 }
		c && /^\t\t}$/ { c = 0 }
		o && /^\t}$/ { o = 0 }
		END { print (s ? "s" : "-") (q ? "q" : "-") }' "$INIT")
	eq "uhttpd.init: -q only when HTTPS is configured, TLS listeners only with a certificate" "$b" sq
else
	echo "SKIP uhttpd.init check: no $INIT"
fi

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
