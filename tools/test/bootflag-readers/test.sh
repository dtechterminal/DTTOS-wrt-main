#!/usr/bin/env bash
# Host tests for the readers of the boot-slot flag record:
#   configs/files/lib/g2425g/bootflag.sh       (deadman, bootcount, fxs-test)
#   packages/g2425g-voice/files/g2425g-voice.run  flag_committed_clean
#   configs/files/usr/share/rpcd/ucode/g2425g-slot.uc  record()/status()
#
#   tools/test/bootflag-readers/test.sh [UCODE]
#
# Each reader runs against the host build of tools/flash/bootflag on fake
# partitions (tools/flash/mkfixture.py devset), through a wrapper that is
# either the current tool ("new") or one from before "bootflag state"
# ("old": usage and exit 2 for state, like every bootflag released before
# it), and against a bootflag that cannot read the record ("broken").
# The voice check also runs without /lib/g2425g/bootflag.sh (older image).
# UCODE defaults to the OpenWrt tree's host ucode; without it the rpcd
# cases are skipped.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
UCODE=${1:-$TOP/openwrt/staging_dir/hostpkg/bin/ucode}
export ASAN_OPTIONS=detect_leaks=0

make -C "$TOP/tools/flash" host >/dev/null || { echo "build failed"; exit 1; }
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-bfreaders.XXXXXX")
trap 'rm -rf "$T"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2' want '$3')"; fi; }

python3 -I "$TOP/tools/flash/mkfixture.py" devset "$T/dev" || { echo "fixture failed"; exit 1; }
setw() {	# setw WORD VALUE: both flag and flagback
	for m in mtd10 mtd11; do
		python3 -I -c "import struct,sys; f=open(sys.argv[1],'r+b'); f.seek(4*int(sys.argv[2])); f.write(struct.pack('<I',int(sys.argv[3])))" "$T/dev/$m" "$1" "$2"
	done
}

BIN=$TOP/tools/flash/build/host/bootflag
cat > "$T/bf-new" <<EOF
#!/bin/sh
exec "$BIN" "\$@" --proc-mtd "$T/dev/proc_mtd" --dev-dir "$T/dev"
EOF
cat > "$T/bf-old" <<EOF
#!/bin/sh
[ "\$1" = state ] && { echo "usage: bootflag show" >&2; exit 2; }
exec "$BIN" "\$@" --proc-mtd "$T/dev/proc_mtd" --dev-dir "$T/dev"
EOF
printf '#!/bin/sh\necho "refuse: block 0 of flag is bad or unreadable" >&2\nexit 1\n' > "$T/bf-broken"
chmod 755 "$T/bf-new" "$T/bf-old" "$T/bf-broken"

# ---- /lib/g2425g/bootflag.sh -------------------------------------------
HELPER=$TOP/configs/files/lib/g2425g/bootflag.sh
helper_words() {	# helper_words BF: all seven words, or "unreadable"
	G2425G_BF=$1 sh -c '. "$0"; g2425g_bf_load || { echo unreadable; exit; }
		for w in commit next_active image0_is_valid image1_is_valid boot_fail_num active records_match; do
			printf "%s " "$(g2425g_bf_get $w)"; done; echo' "$HELPER"
}
setw 0 1; setw 1 1; setw 4 3; setw 5 1
for v in new old; do
	eq "bootflag.sh ($v bootflag) reads the flag record" "$(helper_words $T/bf-$v)" "1 1 1 1 3 1 1 "
done
eq "bootflag.sh (broken bootflag) says unreadable" "$(helper_words $T/bf-broken)" unreadable
# issue #67 units hold w2/w3 as 0x01000000: the helper reads it as 1;
# other values pass through as they are
setw 2 16777216; setw 3 16777216
for v in new old; do
	eq "bootflag.sh ($v bootflag): #67 validity words read as 1" "$(helper_words $T/bf-$v)" "1 1 1 1 3 1 1 "
done
setw 2 0; setw 3 16777216
eq "bootflag.sh: #67 w2 clear, w3 valid" "$(helper_words $T/bf-new)" "1 1 0 1 3 1 1 "
setw 2 7; setw 3 33554432
eq "bootflag.sh: unknown validity values pass through" "$(helper_words $T/bf-new)" "1 1 7 33554432 3 1 1 "
setw 2 1; setw 3 1
cp "$T/dev/mtd11" "$T/mtd11.save"
python3 -I -c "import struct,sys; f=open(sys.argv[1],'r+b'); f.seek(16); f.write(struct.pack('<I',7))" "$T/dev/mtd11"
for v in new old; do
	eq "bootflag.sh ($v bootflag): flag copy wins, records_match=0" "$(helper_words $T/bf-$v)" "1 1 1 1 3 1 0 "
done
cp "$T/mtd11.save" "$T/dev/mtd11"

# ---- g2425g-voice: flag_committed_clean ----------------------------------
# the function as shipped, with the helper and bootflag paths pointed here
sed -n '/^flag_committed_clean() {/,/^}/p' "$TOP/packages/g2425g-voice/files/g2425g-voice.run" > "$T/voice.fn"
grep -q '^}' "$T/voice.fn" || { echo "flag_committed_clean not found in g2425g-voice.run"; exit 1; }
voice() {	# voice BF HELPER|none -> healthy | not-healthy
	sed -e "s|/lib/g2425g/bootflag.sh|$2|g" -e "s|/usr/sbin/g2425g-bootflag|$1|g" "$T/voice.fn" > "$T/voice.sh"
	G2425G_BF=$1 sh -c '. "$0"; flag_committed_clean && echo healthy || echo not-healthy' "$T/voice.sh"
}
for h in "$HELPER" "$T/no-such-helper"; do
	hn=helper; [ "$h" = "$HELPER" ] || hn=no-helper
	setw 0 1; setw 4 0
	for v in new old; do
		eq "voice ($hn, $v bootflag): commit=1 fail=0 is healthy" "$(voice $T/bf-$v $h)" healthy
	done
	setw 2 16777216; setw 3 16777216
	eq "voice ($hn): #67 validity words, commit=1 fail=0 is healthy" "$(voice $T/bf-new $h)" healthy
	setw 2 1; setw 3 1
	setw 4 2
	eq "voice ($hn): boot_fail_num=2 is not healthy" "$(voice $T/bf-old $h)" not-healthy
	setw 0 0; setw 4 0
	eq "voice ($hn): commit=0 is not healthy" "$(voice $T/bf-old $h)" not-healthy
	setw 0 1
	eq "voice ($hn): unreadable record is not healthy" "$(voice $T/bf-broken $h)" not-healthy
	# flagback says committed and clean, the flag copy (the bootloader's) does not
	setw 4 0; cp "$T/dev/mtd10" "$T/mtd10.save"
	python3 -I -c "import struct,sys; f=open(sys.argv[1],'r+b'); f.write(struct.pack('<I',0))" "$T/dev/mtd10"
	eq "voice ($hn): flag copy commit=0, flagback 1 is not healthy" "$(voice $T/bf-old $h)" not-healthy
	cp "$T/mtd10.save" "$T/dev/mtd10"
done

# ---- rpcd g2425g.slot: record() through status() -------------------------
if [ -x "$UCODE" ]; then
	LIB=$(dirname "$(dirname "$UCODE")")/lib/ucode
	slot() {	# slot BF -> status() as JSON
		sed -e "s|^const BF = '/usr/sbin/g2425g-bootflag';|const BF = '$1';|" \
		    -e "s|^return { 'g2425g.slot': methods };|print(sprintf('%J\\\\n', status()));|" \
		    "$TOP/configs/files/usr/share/rpcd/ucode/g2425g-slot.uc" > "$T/slot.uc"
		"$UCODE" -L "$LIB" "$T/slot.uc" 2>&1
	}
	field() { python3 -I -c "import json,sys; d=json.loads(sys.argv[1]); print(eval(sys.argv[2], {'d': d}))" "$1" "$2" 2>/dev/null || echo "bad json: $1"; }
	setw 0 0; setw 1 0; setw 4 1; setw 5 1
	for v in new old; do
		j=$(slot $T/bf-$v)
		eq "rpcd ($v bootflag): trial record" \
			"$(field "$j" "(d['available'], d['state'], d['record'])")" \
			"(True, 'trial', {'commit': 0, 'next_active': 0, 'image0_is_valid': 1, 'image1_is_valid': 1, 'boot_fail_num': 1, 'active': 1, 'records_match': True})"
		eq "rpcd ($v bootflag): trial: next and default start stock, limit 9" \
			"$(field "$j" "(d['max_fail'], d['next_slot'], d['default_slot'])")" "(9, 'A', 'A')"
	done
	setw 0 1; setw 1 1
	cp "$T/dev/mtd11" "$T/mtd11.save"
	python3 -I -c "import struct,sys; f=open(sys.argv[1],'r+b'); f.write(struct.pack('<I',0))" "$T/dev/mtd11"
	for v in new old; do
		j=$(slot $T/bf-$v)
		eq "rpcd ($v bootflag): committed from the flag copy, records differ" \
			"$(field "$j" "(d['state'], d['record']['commit'], d['record']['records_match'])")" "('committed', 1, False)"
		eq "rpcd ($v bootflag): committed: next and default start OpenWrt" \
			"$(field "$j" "(d['next_slot'], d['default_slot'])")" "('B', 'B')"
	done
	cp "$T/mtd11.save" "$T/dev/mtd11"
	# issue #67: w2/w3 0x01000000 reach the web UI as 1
	setw 2 16777216; setw 3 16777216
	for v in new old; do
		j=$(slot $T/bf-$v)
		eq "rpcd ($v bootflag): #67 validity words read as 1" \
			"$(field "$j" "(d['state'], d['record']['image0_is_valid'], d['record']['image1_is_valid'])")" "('committed', 1, 1)"
	done
	setw 2 0
	j=$(slot $T/bf-new)
	eq "rpcd: #67 w2 clear stays 0" "$(field "$j" "(d['record']['image0_is_valid'], d['record']['image1_is_valid'])")" "(0, 1)"
	setw 2 1; setw 3 1
	j=$(slot $T/bf-broken)
	eq "rpcd (broken bootflag): unavailable, state unknown" "$(field "$j" "(d['available'], d['state'], d['next_slot'], d['default_slot'])")" "(False, 'unknown', None, None)"
else
	echo "SKIP rpcd cases: no host ucode at $UCODE"
fi

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
