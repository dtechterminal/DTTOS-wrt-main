#!/bin/sh
# Host test for configs/files/etc/uci-defaults/94-g2425g-country: the router's
# one country (cortex.setup.country) goes to every radio; a country that all
# radios agree on and that is not the image's own is a newer choice and
# becomes the one country; nothing chosen is a no-op; a second run commits
# nothing. Runs against a fake "uci" over a flat file, never a router.
#   tools/test/country-apply/test.sh
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
S=$TOP/configs/files/etc/uci-defaults/94-g2425g-country
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-country.XXXXXX")
trap 'rm -rf "$T"' EXIT

# a minimal "uci" over $DB (lines key=value); commits bump $COMMITS
DB=$T/uci.db
COMMITS=$T/commits
mkdir -p "$T/bin"
cat >"$T/bin/uci" <<EOF
#!/bin/sh
DB='$DB'; COMMITS='$COMMITS'
while [ "\$1" = -q ]; do shift; done
cmd=\$1; shift
case \$cmd in
get) v=\$(sed -n "s|^\$1=||p" "\$DB" 2>/dev/null); [ -n "\$v" ] && { printf '%s\n' "\$v"; exit 0; }; exit 1 ;;
show) grep "^\$1\." "\$DB" 2>/dev/null; exit 0 ;;
set) k=\${1%%=*}; v=\${1#*=}; sed -i "\|^\$k=|d" "\$DB"; printf '%s=%s\n' "\$k" "\$v" >>"\$DB"; exit 0 ;;
commit) echo "\$1" >>"\$COMMITS"; exit 0 ;;
esac
exit 0
EOF
chmod +x "$T/bin/uci"

# what the image itself brings (/etc/board.json), '' without one
IMAGE=
printf '#!/bin/sh\n[ ! -s "%s" ] || cat "%s"\n' "$T/image" "$T/image" >"$T/bin/jsonfilter"
chmod +x "$T/bin/jsonfilter"

run() {
	: >"$COMMITS"
	printf '%s' "$IMAGE" >"$T/image"
	sed "s|/etc/config/cortex|$T/cortex|g" "$S" | PATH="$T/bin:$PATH" sh
}
home() { sed -n 's|^cortex.setup.country=||p' "$DB"; }
countryOf() { sed -n "s|^wireless.$1.country=||p" "$DB"; }
seed() { printf '%s\n' "$@" >"$DB"; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2' want '$3')"; fi; }

# two radios, no country yet; cortex.setup.country=IN
seed 'cortex.setup.country=IN' 'wireless.radio0=wifi-device' 'wireless.radio1=wifi-device'
run; r=$?
eq "exit 0" "$r" 0
eq "radio0 gets IN" "$(countryOf radio0)" IN
eq "radio1 gets IN" "$(countryOf radio1)" IN
eq "wireless committed once" "$(cat "$COMMITS")" wireless

# lower case is upper-cased
seed 'cortex.setup.country=de' 'wireless.radio0=wifi-device'
run >/dev/null; eq "lowercase de -> DE" "$(countryOf radio0)" DE

# already applied: a second run changes nothing and commits nothing
seed 'cortex.setup.country=IN' 'wireless.radio0=wifi-device' 'wireless.radio0.country=IN'
run >/dev/null; eq "idempotent: no commit" "$(cat "$COMMITS")" ""
eq "idempotent: still IN" "$(countryOf radio0)" IN

# one stale radio, one unset: both end at the SSOT value
seed 'cortex.setup.country=IN' 'wireless.radio0=wifi-device' 'wireless.radio0.country=DE' 'wireless.radio1=wifi-device'
run >/dev/null
eq "stale radio0 corrected" "$(countryOf radio0)" IN
eq "unset radio1 set" "$(countryOf radio1)" IN

# country unset: no-op, no commit
seed 'wireless.radio0=wifi-device'
run; eq "unset country exits 0" "$?" 0
eq "unset country: no radio country" "$(countryOf radio0)" ""
eq "unset country: no commit" "$(cat "$COMMITS")" ""

# the radios agree on another country than the home: the newer choice (LuCI's
# page, or Settings > System before it wrote the home) is not put back
seed 'cortex.setup=setup' 'cortex.setup.country=IN' 'wireless.radio0=wifi-device' 'wireless.radio0.country=DE' 'wireless.radio1=wifi-device' 'wireless.radio1.country=DE'
run; eq "newer choice on the radios: the home follows" "$(home)" DE
eq "newer choice: radio kept" "$(countryOf radio0)" DE
eq "newer choice: only cortex committed" "$(cat "$COMMITS")" cortex
run; eq "newer choice: a second run commits nothing" "$(cat "$COMMITS")" ""

# a choice made on the radios only, no home yet
seed 'wireless.radio0=wifi-device' 'wireless.radio0.country=FR'
run; eq "no home: the radios' country becomes it" "$(home)" FR
eq "no home: the section is made" "$(sed -n 's|^cortex.setup=||p' "$DB")" setup

# an upgrade made new radios: the image's country, or the world domain
IMAGE=IN
seed 'cortex.setup.country=DE' 'wireless.radio0=wifi-device' 'wireless.radio0.country=IN' 'wireless.radio1=wifi-device' 'wireless.radio1.country=IN'
run; eq "image's country is no choice: DE back" "$(countryOf radio0)/$(countryOf radio1)/$(home)" DE/DE/DE
seed 'wireless.radio0=wifi-device' 'wireless.radio0.country=IN'
run; eq "image's country is not saved as a choice" "$(home)/$(cat "$COMMITS")" /
IMAGE=
seed 'cortex.setup.country=DE' 'wireless.radio0=wifi-device' 'wireless.radio0.country=00' 'wireless.radio1=wifi-device' 'wireless.radio1.country=00'
run; eq "world domain is no choice" "$(countryOf radio0)/$(countryOf radio1)/$(home)" DE/DE/DE
seed 'wireless.radio0=wifi-device' 'wireless.radio0.country=00'
run; eq "world domain, no home: nothing" "$(home)/$(cat "$COMMITS")" /

# radios that disagree without a home: nothing to choose
seed 'wireless.radio0=wifi-device' 'wireless.radio0.country=FR' 'wireless.radio1=wifi-device' 'wireless.radio1.country=DE'
run; eq "radios disagree, no home: nothing" "$(home)/$(cat "$COMMITS")" /

# malformed country (not two letters): no-op
seed 'cortex.setup.country=INDIA' 'wireless.radio0=wifi-device'
run; eq "malformed exits 0" "$?" 0
eq "malformed: no radio country" "$(countryOf radio0)" ""

# no radios at all (early boot): no-op, no commit
seed 'cortex.setup.country=IN'
run; eq "no radios exits 0" "$?" 0
eq "no radios: no commit" "$(cat "$COMMITS")" ""

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
