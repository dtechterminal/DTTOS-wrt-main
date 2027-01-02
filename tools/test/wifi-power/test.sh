#!/bin/sh
# Host test for configs/files/etc/uci-defaults/95-g2425g-wifi-power: a 5 GHz power
# of 3 or 0 that was saved while a G-2425G's calibration was missing goes back to
# Auto, once, and only on a unit of that kind; every other number stays. Runs on a
# fake "uci" and a file standing in for the wifi-cal block, never on a router.
#   tools/test/wifi-power/test.sh
. "$(dirname "$0")/../apart.sh"
set -u
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
S=$TOP/configs/files/etc/uci-defaults/95-g2425g-wifi-power
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-wifi-power.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir "$T/bin" "$T/dev"

# a minimal "uci" over $T/db (lines key=value); commits go to $T/commits
cat >"$T/bin/uci" <<EOF
#!/bin/sh
[ "\$1" = -q ] && shift
case \$1 in
get) awk -v k="\$2=" 'index(\$0, k) == 1 { print substr(\$0, length(k) + 1); f = 1 } END { exit !f }' '$T/db' ;;
show) grep "^\$2\." '$T/db' ;;
set) echo "\$2" >>'$T/db' ;;
delete) awk -v k="\$2=" 'index(\$0, k) != 1' '$T/db' >'$T/db.new'; mv '$T/db.new' '$T/db' ;;
commit) echo "\$2" >>'$T/commits' ;;
esac
EOF
printf '#!/bin/sh\necho "$*" >>"%s"\n' "$T/log" >"$T/bin/logger"
chmod +x "$T/bin/uci" "$T/bin/logger"

. "$TOP/configs/files/lib/g2425g/wifi-cal.sh"
export WIFICAL_DEV="$T/dev" WIFICAL_PROC_MTD="$T/mtd"

# the block with this source of the 5 GHz EEPROM ('' : another router)
block() {
	: >"$T/mtd"
	[ -n "$1" ] || return 0
	echo "mtd7: 00020000 00020000 \"$WIFICAL_PART\"" >"$T/mtd"
	{ printf '%s\nmd5 x\n2g extfs\n5g %s\n' "$WIFICAL_MAGIC" "$1"; wifical_ff 8192; } >"$T/dev/mtd7"
}
# radio0 at 2.4 GHz with power $1, radio1 at 5 GHz with power $2 ('' none)
seed() {
	printf '%s\n' wireless.radio0=wifi-device wireless.radio0.band=2g wireless.radio1=wifi-device "${3:-wireless.radio1.band=5g}" >"$T/db"
	[ -z "$1" ] || echo "wireless.radio0.txpower=$1" >>"$T/db"
	[ -z "$2" ] || echo "wireless.radio1.txpower=$2" >>"$T/db"
}
run() {
	: >"$T/commits"; : >"$T/log"
	sed "s|/lib/g2425g/|$TOP/configs/files&|g" "$S" | PATH="$T/bin:$PATH" sh || echo "exit $?"
}
power() { sed -n 's/^wireless\.\(radio[01]\)\.txpower=/\1 /p' "$T/db" | tr '\n' ';'; }

PASS=0; FAIL=0
eq() { if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); echo "PASS $1"; else FAIL=$((FAIL + 1)); echo "FAIL $1 (got '$2' want '$3')"; fi; }

block config
for n in 3 0; do
	seed 3 $n; run
	eq "a stuck $n goes, the 2.4 GHz radio stays" "$(power)" "radio0 3;"
	eq "and it says so" "$(wc -l <"$T/log" | tr -d ' ')" 1
done
echo wireless.radio1.txpower=3 >>"$T/db"; run
eq "a 3 picked later stays" "$(power)" "radio0 3;radio1 3;"
eq "a second run commits nothing" "$(cat "$T/commits")" ""
seed '' 3 wireless.radio1.hwmode=11a; run
eq "an old config names the band as hwmode" "$(power)" ""
for n in 1 2 20 27 30; do seed '' $n; run; eq "$n is somebody's number" "$(power)" "radio1 $n;"; done
seed '' ''; run
eq "Auto: only the mark" "$(power)/$(tr '\n' ' ' <"$T/commits")" "/system "

# the other kinds of unit: nothing at all
for src in extfs none ''; do
	block "$src"; seed '' 3; run
	eq "source '$src': 3 stays" "$(power)/$(cat "$T/commits")" "radio1 3;/"
done

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
