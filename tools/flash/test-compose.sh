#!/usr/bin/env bash
# Host tests for slotcompose (on-device slot-B composer), synthetic inputs only.
#
#   ./test-compose.sh                 standalone (CI: no backups needed)
#   sourced from test.sh              shares its counters and helpers
#
# Every refusal case is also run through tools/compose-slot.py to prove both
# implementations refuse the same inputs, and every accepted input must give
# byte-identical output from both.
if [ -z "${FLASHTEST_SOURCED:-}" ]; then
	. "$(dirname "$0")/../test/apart.sh"
	set -u
	HERE=$(cd "$(dirname "$0")" && pwd)
	TOP=$(cd "$HERE/../.." && pwd)
	T=${FLASHTEST_DIR:-${TMPDIR:-/tmp}/g2425g-composetest}
	export ASAN_OPTIONS=detect_leaks=0
	make -C "$HERE" host >/dev/null || { echo "build failed"; exit 1; }
	if [ -e "$T" ]; then
		[ -f "$T/.flashtest" ] || { echo "$T exists and is not a flashtest dir"; exit 1; }
		rm -rf "$T"
	fi
	mkdir -p "$T/log"
	touch "$T/.flashtest"
	PASS=0; FAIL=0; N=0
	ok()   { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
	bad()  { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
	check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
	run() {
		local desc=$1 want=$2; shift 2
		N=$((N+1)); local log; log=$(printf '%s/log/%02d.log' "$T" "$N")
		"$@" >"$log" 2>&1; local rc=$?
		OUT=$log
		if [ "$rc" = "$want" ]; then ok "[$N] $desc (rc=$rc)"; else bad "[$N] $desc (rc=$rc want $want) see $log"; fi
	}
	sha() { sha256sum "$1" | cut -d' ' -f1; }
	word() { od -An -tu4 -j $(( $2 * 4 )) -N4 "$1" | tr -d ' '; }
fi

SC=$HERE/build/host/slotcompose
SWC=$HERE/build/host/slotwrite
BFC=$HERE/build/host/bootflag
FX="python3 -I $HERE/mkfixture.py"
PYC="python3 -I $TOP/tools/compose-slot.py"
C=$T/compose
mkdir -p "$C"

echo "=== slotcompose: fixtures"
$FX stock $C/stock.bin
$FX stock $C/stock-exact.bin --exact --seed 9
$FX stock $C/stock-badcrc.bin --bad-crc
$FX stock $C/stock-notlzma.bin --trailer-byte 0x00
$FX stock $C/stock-corrupt.bin --corrupt-trailer
$FX stock $C/stock-trunc.bin --truncate-trailer 64
$FX stock $C/stock-load.bin --load-addr 0x80020000
printf 'HDR3' | cat - <(tail -c +5 $C/stock.bin) > $C/stock-magic.bin
$FX factory $C/f.bin
$FX factory $C/f-302.bin --lclppb 3,0,2 --seed 2
$FX factory $C/f-000.bin --lclppb 0,0,0 --kernel-size 0x30000 --seed 3
$FX factory $C/f-ffgap.bin --gap-byte 0xff --seed 4
$FX factory $C/f-bigubi.bin --ubi-size 0x1a00000 --seed 5
$FX factory $C/f-big-kernel.bin --kernel-size 0x400000 --seed 6
$FX factory $C/f-badmagic.bin --bad-magic
$FX factory $C/f-badcrc.bin --bad-crc
$FX factory $C/f-gap.bin --gap-byte 0x42
$FX factory $C/f-noubi.bin --no-ubi
$FX factory $C/f-total.bin --total 0x700001
$FX factory $C/f-rootfs.bin --rootfs-len 0x100
$FX factory $C/f-load.bin --load-addr 0x80020000
$FX factory $C/f-props.bin --lclppb 3,1,2
$FX factory $C/f-usize.bin --usize-delta 1
$FX factory $C/f-unknown.bin --unknown-size
$FX factory $C/f-klen.bin --random-kernel 0x5f0001
$FX factory $C/f-slot.bin --ubi-size 0x1b00001

echo "=== slotcompose: accepted inputs, byte-identical to compose-slot.py"
for case in "f stock" "f-302 stock" "f-000 stock" "f-ffgap stock" "f-bigubi stock" \
            "f-big-kernel stock" "f stock-exact"; do
	set -- $case
	run "compose $1 + $2" 0 $SC $C/$1.bin $C/$2.bin $C/$1-$2.c
	$PYC $C/$1.bin $C/$2.bin $C/$1-$2.py >/dev/null 2>&1
	check "  == compose-slot.py output ($1 + $2)" "[ -s $C/$1-$2.py ] && cmp -s $C/$1-$2.c $C/$1-$2.py"
done
check "  no .tmp left behind" '[ -z "$(ls $C/*.tmp 2>/dev/null)" ]'
run "--check-stock accepts slot A" 0 $SC --check-stock $C/stock.bin
grep -q "slot A: HDR2 version \"3FE49362FIXT01\".*OK" $OUT && ok "  says slot A OK" || bad "  says slot A OK"
run "compose over an existing output" 0 $SC $C/f.bin $C/stock.bin $C/f-stock.c
check "  still identical" "cmp -s $C/f-stock.c $C/f-stock.py"
check "  prints the output sha256" "grep -q \"^  sha256 $(sha $C/f-stock.py)\$\" $OUT"

echo "=== slotcompose: refusals (compose-slot.py must refuse the same inputs)"
refuse() {	# refuse DESC FACTORY STOCK GREP
	local desc=$1 f=$2 s=$3 msg=$4 o=$C/out-$N
	rm -f $o $o.py
	run "refuse: $desc" 1 $SC $C/$f.bin $C/$s.bin $o
	if [ -n "$msg" ]; then grep -q -- "$msg" $OUT && ok "  message: $msg" || bad "  message: $msg"; fi
	check "  no output, no .tmp" "[ ! -e $o ] && [ ! -e $o.tmp ]"
	if $PYC $C/$f.bin $C/$s.bin $o.py >/dev/null 2>&1; then
		bad "  compose-slot.py accepted it"
	else
		ok "  compose-slot.py refuses too"
	fi
}
refuse "factory not HDR2"              f-badmagic stock "does not start with HDR2"
refuse "kernel reaches into UBI"       f-total stock "reaches into UBI"
refuse "junk between kernel and UBI"   f-gap stock "between kernel and UBI"
refuse "no UBI at 7 MiB"               f-noubi stock "no UBI EC header"
refuse "openwrt CRC"                   f-badcrc stock "openwrt: CRC mismatch"
refuse "openwrt has rootfs_len"        f-rootfs stock "already has rootfs/trailer"
refuse "openwrt load address"          f-load stock "load address mismatch"
refuse "kernel_len > 0x5f0000"         f-klen stock "bootram would overwrite itself"
refuse "LZMA lc+lp > 3"                f-props stock "lc+lp <= 3"
refuse "LZMA size field != real size"  f-usize stock "LZMA header size"
refuse "LZMA size unknown"             f-unknown stock "LZMA header size"
refuse "image larger than the slot"    f-slot stock "larger than the slot"
refuse "stock not HDR2"                f stock-magic "stock: not a 0x118 HDR2"
refuse "stock CRC (bad slot A)"        f stock-badcrc "stock: CRC mismatch"
refuse "stock load address"            f stock-load "load address mismatch"
refuse "stock trailer not LZMA"        f stock-notlzma "stock trailer not LZMA"
refuse "stock trailer corrupt"         f stock-corrupt "does not unpack"
# Stricter than add-bootram.py on purpose: Python's lzma returns a truncated
# stream's partial output without an error; slotcompose refuses it.
run "refuse: stock trailer truncated (stricter than Python)" 1 $SC $C/f.bin $C/stock-trunc.bin $C/out-trunc
grep -q "does not unpack" $OUT && ok "  message: does not unpack" || bad "  message: does not unpack"
run "--check-stock refuses a bad slot A CRC" 1 $SC --check-stock $C/stock-badcrc.bin
run "--check-stock refuses a corrupt trailer" 1 $SC --check-stock $C/stock-corrupt.bin
run "stock is a char device that is not mtd" 1 $SC $C/f.bin /dev/null $C/out-null
grep -q "not an mtd char device" $OUT && ok "  message: not mtd" || bad "  message: not mtd"
run "stock is a directory" 1 $SC $C/f.bin $C $C/out-dir
run "missing factory" 1 $SC $C/nonexistent.bin $C/stock.bin $C/out-nf
run "unwritable output dir -> I/O error" 3 $SC $C/f.bin $C/stock.bin $C/no/such/dir/out
check "  nothing created" "[ ! -e $C/no ]"
run "usage: missing args" 2 $SC $C/f.bin $C/stock.bin
run "usage: --check-stock with 2 args" 2 $SC --check-stock $C/stock.bin $C/f.bin
run "usage: unknown option" 2 $SC --write $C/f.bin $C/stock.bin $C/x
run "--print-layout" 0 $SC --print-layout
check "  layout line (installer evals it)" "[ \"\$(cat $OUT)\" = 'UBI_AT=0x700000 SLOT_SIZE=0x2200000 KERNEL_MAX=0x5f0000' ]"
check "  matches mkfixture.py's UBI_OFF/SLOT" "python3 -I -c 'import sys; sys.path.insert(0, \"$HERE\"); import mkfixture as m; sys.exit(not (m.UBI_OFF == 0x700000 and m.SLOT == 0x2200000))'"
run "usage: --print-layout with args" 2 $SC --print-layout $C/f.bin
check "stock fixture never modified" "cmp -s $C/stock.bin <($FX stock /dev/stdout)"

echo "=== slotcompose -> slotwrite -> bootflag (file mode, fake partitions)"
$FX devset $C/dev --stock $C/stock.bin
CP="--proc-mtd $C/dev/proc_mtd"
run "slotcompose reads slot A from the fake mtd2" 0 $SC $C/f.bin $C/dev/mtd2 $C/slotb.bin
check "  == compose with the stock file" "cmp -s $C/slotb.bin $C/f-stock.c"
run "slotwrite dry run accepts the composed image" 0 $SWC $C/dev/mtd4 image1 $C/slotb.bin --ubi-at 0x700000 $CP
run "slotwrite --write" 0 $SWC $C/dev/mtd4 image1 $C/slotb.bin --ubi-at 0x700000 $CP --write
grep -q "VERIFY OK" $OUT && ok "  VERIFY OK" || bad "  VERIFY OK"
run "bootflag's slot B check accepts it (oneshot dry run)" 0 $BFC oneshot-slot1 $CP --dev-dir $C/dev
grep -q "slot B check: .* OK" $OUT && ok "  slot B check OK" || bad "  slot B check OK"
check "  flags untouched by the dry run" '[ "$(word $C/dev/mtd10 1)" = 0 ]'

echo "=== bootflag state (key=value for /lib/g2425g/bootflag.sh) and show format"
run "state on the stock fixture" 0 $BFC state $CP --dev-dir $C/dev
check "  exact kv output" "[ \"\$(cat $OUT)\" = \"\$(printf 'commit=0\nnext_active=0\nimage0_is_valid=1\nimage1_is_valid=1\nboot_fail_num=0\nactive=0\nrecords_match=1')\" ]"
run "state --write refused" 2 $BFC state --write $CP --dev-dir $C/dev
run "state with an extra argument refused" 2 $BFC state x $CP --dev-dir $C/dev
run "show on the stock fixture" 0 $BFC show $CP --dev-dir $C/dev
# old images and older install.sh scrape these lines; keep them stable
check "  show w-lines (pinned format)" "grep -qx '  w0 commit           = 0 (0x00000000)' $OUT && grep -qx '  w4 boot_fail_num    = 0 (0x00000000)' $OUT && grep -qx '  w5 active           = 0 (0x00000000)' $OUT"
check "  show records line" "grep -qx 'records (0x00-0x7b): MATCH; full block 0: MATCH' $OUT"
cp $C/dev/mtd11 $C/mtd11.orig
printf '\002\000\000\000' | dd of=$C/dev/mtd11 bs=1 seek=16 conv=notrunc 2>/dev/null
run "state with mismatched copies" 0 $BFC state $CP --dev-dir $C/dev
check "  values from flag, records_match=0" "grep -qx boot_fail_num=0 $OUT && grep -qx records_match=0 $OUT"
run "a write command still refuses mismatched copies" 1 $BFC clear-fail-count $CP --dev-dir $C/dev
cp $C/mtd11.orig $C/dev/mtd11

echo "=== /lib/g2425g/bootflag.sh (shell helper over state, show fallback)"
BFSH=$TOP/configs/files/lib/g2425g/bootflag.sh
printf '#!/bin/sh\nexec %s "$@" %s --dev-dir %s\n' "$BFC" "$CP" "$C/dev" > $C/bf-new
printf '#!/bin/sh\n[ "$1" = state ] && exit 2\nexec %s "$@" %s --dev-dir %s\n' "$BFC" "$CP" "$C/dev" > $C/bf-old
chmod 755 $C/bf-new $C/bf-old
bfsh() {	# bfsh BOOTFLAG -> "load-rc k=v ..." for every word
	G2425G_BF=$1 ${BOXSH:-sh} -uc '. "$0"; g2425g_bf_load; r=$?
		for k in commit next_active image0_is_valid image1_is_valid boot_fail_num active records_match bogus; do
			v=$(g2425g_bf_get $k) || v=-; r="$r $k=$v"; done; echo "$r"' "$BFSH"
}
WANT="0 commit=0 next_active=0 image0_is_valid=1 image1_is_valid=1 boot_fail_num=0 active=0 records_match=1 bogus=-"
check "helper over state" "[ \"\$(bfsh $C/bf-new)\" = \"$WANT\" ]"
check "helper falls back to show (older bootflag)" "[ \"\$(bfsh $C/bf-old)\" = \"$WANT\" ]"
check "helper: no bootflag -> every word unknown" "[ \"\$(bfsh $C/nonexistent)\" = '1 commit=- next_active=- image0_is_valid=- image1_is_valid=- boot_fail_num=- active=- records_match=- bogus=-' ]"
printf '\002\000\000\000' | dd of=$C/dev/mtd11 bs=1 seek=16 conv=notrunc 2>/dev/null
check "helper: mismatched copies -> records_match=0 (state)" "bfsh $C/bf-new | grep -q ' records_match=0 '"
check "helper: mismatched copies -> records_match=0 (show)" "bfsh $C/bf-old | grep -q ' records_match=0 '"
cp $C/mtd11.orig $C/dev/mtd11

echo "=== bootflag: the 24-byte flag record of issue #67 (w2/w3 0x01000000)"
# written like any record: w2/w3 keep their encoding, a word that has to be
# set takes the other one's, bytes 0x18-0x7b stay erased, every other byte
# of the block stays as it was; a record that mixes 1 and 0x01000000 is
# never written
cp "$C/dev/mtd2" "$C/dev/mtd4"	# slot B holds a complete image
B6=$C/dev
setrec() {	# setrec W0 W1 W2 W3 W4 W5 [flag|flagback]: 24-byte record
	for m in mtd10 mtd11; do
		[ -n "${7:-}" ] && [ "$7" != "$([ $m = mtd10 ] && echo flag || echo flagback)" ] && continue
		python3 -I -c "import struct,sys; b=bytearray(open(sys.argv[1],'rb').read()); b[0:24]=struct.pack('<6I',*[int(x,0) for x in sys.argv[2:8]]); b[0x18:0x7c]=b'\xff'*0x64; open(sys.argv[1],'wb').write(b)" "$B6/$m" "$@"
	done
	F10=$(sha $B6/mtd10) F11=$(sha $B6/mtd11)
	head -c 131072 $B6/mtd10 > $C/before67.blk
}
flags_kept() { [ "$(sha $B6/mtd10)" = "$F10" ] && [ "$(sha $B6/mtd11)" = "$F11" ]; }
# words W0..W5 now in flag; flagback identical; nothing but words 0-5
# differs from the block before the command (so 0x18-0x7b stay erased)
rec_is() {
	python3 -I - "$B6/mtd10" "$B6/mtd11" "$C/before67.blk" "$@" <<'PY'
import struct, sys
f, fb, before = (open(p, "rb").read() for p in sys.argv[1:4])
want = [int(x, 0) for x in sys.argv[4:10]]
ok = (list(struct.unpack("<6I", f[:24])) == want and f == fb and
      f[24:0x20000] == before[24:] and f[0x18:0x7c] == b"\xff" * 0x64)
sys.exit(0 if ok else 1)
PY
}
BE=0x01000000
rm -rf $C/save67; mkdir -p $C/save67
setrec 0 0 $BE $BE 0 0
run "#67 show" 0 $BFC show $CP --dev-dir $B6
check "  w-lines unchanged (raw values)" "grep -qx '  w2 image0_is_valid  = 16777216 (0x01000000)' $OUT && grep -qx '  w3 image1_is_valid  = 16777216 (0x01000000)' $OUT"
check "  records MATCH" "grep -qx 'records (0x00-0x7b): MATCH; full block 0: MATCH' $OUT"
check "  format lines" "grep -qx 'format: w2/w3 hold 0x01000000 (bytes 00 00 00 01), read as valid: the G-2425G-A flag format of issue #67. bootflag writes it back in the same encoding.' $OUT && grep -qx 'format: bytes 0x18-0x7b: flag erased, flagback erased' $OUT && [ \$(grep -c '^format:' $OUT) = 2 ]"
run "#67 state" 0 $BFC state $CP --dev-dir $B6
check "  exact kv output (raw values)" "[ \"\$(cat $OUT)\" = \"\$(printf 'commit=0\nnext_active=0\nimage0_is_valid=16777216\nimage1_is_valid=16777216\nboot_fail_num=0\nactive=0\nrecords_match=1')\" ]"
run "#67 oneshot-slot1 dry run" 0 $BFC oneshot-slot1 $CP --dev-dir $B6
check "  preview keeps w3 as read, DRY RUN, flags untouched" "grep -q 'w3 image1_is_valid 16777216->16777216' $OUT && grep -A4 '^new record:' $OUT | grep -qx '  w3 image1_is_valid  = 16777216 (0x01000000)' && grep -q '^DRY RUN' $OUT && flags_kept"
run "#67 oneshot-slot1 dry run with --save-dir: blocks saved, flags untouched" 0 $BFC oneshot-slot1 --save-dir $C/save67 $CP --dev-dir $B6
check "  saved == the block, flags untouched" "cmp -s $C/save67/flag.blk0.bin $C/before67.blk && flags_kept"
rm -rf $C/save67; mkdir -p $C/save67
# stock in slot A: the install's trial boot of slot B
run "#67 oneshot-slot1 --write (stock in slot A)" 0 $BFC oneshot-slot1 --write --save-dir $C/save67 $CP --dev-dir $B6
check "  record 0 1 BE BE 0 0, rest of the block unchanged" "rec_is 0 1 $BE $BE 0 0"
check "  saved block == the block before" "cmp -s $C/save67/flag.blk0.bin $C/before67.blk && cmp -s $C/save67/flagback.blk0.bin $C/before67.blk"
# the bootloader boots slot B (active 1, one boot counted): OpenWrt's Keep
setrec 0 1 $BE $BE 1 1; rm -rf $C/save67; mkdir -p $C/save67
run "#67 commit-slot1 --write (Keep OpenWrt)" 0 $BFC commit-slot1 --write --save-dir $C/save67 $CP --dev-dir $B6
check "  record 1 1 BE BE 0 1" "rec_is 1 1 $BE $BE 0 1"
setrec 1 1 $BE $BE 3 1
run "#67 clear-fail-count --write (boot marked healthy)" 0 $BFC clear-fail-count --write $CP --dev-dir $B6
check "  record 1 1 BE BE 0 1" "rec_is 1 1 $BE $BE 0 1"
setrec 1 1 $BE $BE 0 1
run "#67 clear-fail-count, already 0: nothing to do" 0 $BFC clear-fail-count --write $CP --dev-dir $B6
check "  flags untouched" flags_kept
rm -rf $C/save67; mkdir -p $C/save67
run "#67 trial-slot1 --write (sysupgrade)" 0 $BFC trial-slot1 --write --save-dir $C/save67 $CP --dev-dir $B6
check "  record 0 1 BE BE 0 1" "rec_is 0 1 $BE $BE 0 1"
# stock in slot B (the record as the unit of #67 has it): back to slot A
setrec 1 1 $BE $BE 0 1; rm -rf $C/save67; mkdir -p $C/save67
run "#67 commit-slot0 --write (stock in slot B, or Return to stock)" 0 $BFC commit-slot0 --write --save-dir $C/save67 $CP --dev-dir $B6
check "  record 0 0 BE BE 0 1" "rec_is 0 0 $BE $BE 0 1"
check "  preview line" "grep -q 'change: w0 commit 1->0, w1 next_active 1->0, w4 boot_fail_num 0->0;' $OUT"
# a clear word is set in the other one's encoding
setrec 0 0 $BE 0 0 0; rm -rf $C/save67; mkdir -p $C/save67
run "#67 oneshot-slot1, w3 clear: set in w2's encoding" 0 $BFC oneshot-slot1 --write --save-dir $C/save67 $CP --dev-dir $B6
check "  w3 0->16777216, record 0 1 BE BE 0 0" "grep -q 'w3 image1_is_valid 0->16777216' $OUT && rec_is 0 1 $BE $BE 0 0"
setrec 0 0 0 $BE 0 0; rm -rf $C/save67; mkdir -p $C/save67
run "#67 mark-slot0-valid, w2 clear: set in w3's encoding" 0 $BFC mark-slot0-valid --write --save-dir $C/save67 $CP --dev-dir $B6
check "  w2 0->16777216, record 0 0 BE BE 0 0" "grep -q 'w2 image0_is_valid 0->16777216' $OUT && rec_is 0 0 $BE $BE 0 0"
setrec 0 1 $BE 0 0 1; rm -rf $C/save67; mkdir -p $C/save67
run "#67 commit-slot1, w3 clear: set in w2's encoding" 0 $BFC commit-slot1 --write --save-dir $C/save67 $CP --dev-dir $B6
check "  w3 ->16777216, record 1 1 BE BE 0 1" "grep -q 'w3 image1_is_valid ->16777216' $OUT && rec_is 1 1 $BE $BE 0 1"
setrec 0 0 $BE $BE 0 0; rm -rf $C/save67; mkdir -p $C/save67
run "#67 mark-slot0-valid, already valid: nothing to do" 0 $BFC mark-slot0-valid --write --save-dir $C/save67 $CP --dev-dir $B6
check "  says already valid, flags untouched" "grep -q 'already valid (0x01000000)' $OUT && flags_kept && [ -z \"\$(ls $C/save67)\" ]"
# the two encodings mixed: shown, never written
for mx in "1 $BE" "$BE 1"; do
	setrec 1 1 $mx 3 1; rm -rf $C/save67; mkdir -p $C/save67
	run "#67 mixed record ($mx): show says so" 0 $BFC show $CP --dev-dir $B6
	check "  mixed format line" "grep -q '^format: w2 and w3 are set in different encodings' $OUT"
	for c in commit-slot0 trial-slot1; do
		run "#67 mixed record ($mx): $c --write refused" 1 $BFC $c --write --save-dir $C/save67 $CP --dev-dir $B6
		check "  refusal, flags untouched, nothing saved" "grep -q 'set in different encodings' $OUT && flags_kept && [ -z \"\$(ls $C/save67)\" ]"
	done
	run "#67 mixed record ($mx): clear-fail-count --write refused" 1 $BFC clear-fail-count --write $CP --dev-dir $B6
	check "  flags untouched" flags_kept
done
setrec 0 0 1 0 0 0
run "#67 w2 1, w3 clear: oneshot sets w3 to 1 (not mixed)" 0 $BFC oneshot-slot1 $CP --dev-dir $B6
check "  w3 0->1" "grep -q 'w3 image1_is_valid 0->1,' $OUT"
setrec 0 0 0x02000000 $BE 0 0
run "#67 an unknown w2 (0x02000000) is still refused" 1 $BFC commit-slot0 $CP --dev-dir $B6
check "  expect 0/1" "grep -q 'w2 image0_is_valid = 33554432 (expect 0/1)' $OUT"
# restore puts the saved block back whatever its encoding, never a mixed one
setrec 0 0 $BE $BE 0 0; head -c 131072 $B6/mtd10 > $C/be.blk
setrec 0 0 1 1 0 0
run "#67 restore of a 0x01000000 block" 0 $BFC restore $C/be.blk --write $CP --dev-dir $B6
check "  flag and flagback hold it" "cmp -s <(head -c 131072 $B6/mtd10) $C/be.blk && cmp -s <(head -c 131072 $B6/mtd11) $C/be.blk"
setrec 0 0 1 1 0 0; head -c 131072 $B6/mtd10 > $C/plain.blk
setrec 0 0 $BE $BE 0 0
run "#67 restore of a 0/1 block over a 0x01000000 record" 0 $BFC restore $C/plain.blk --write $CP --dev-dir $B6
check "  flag holds it" "cmp -s <(head -c 131072 $B6/mtd10) $C/plain.blk"
setrec 0 0 1 $BE 0 0; head -c 131072 $B6/mtd10 > $C/mixed.blk
setrec 0 0 1 1 0 0
run "#67 restore of a mixed block refused" 1 $BFC restore $C/mixed.blk --write $CP --dev-dir $B6
check "  flags untouched" flags_kept
setrec 0 0 1 1 0 0; setrec 0 0 $BE $BE 0 0 flagback
run "#67 show: only flagback in the #67 format" 0 $BFC show $CP --dev-dir $B6
check "  DIFFER and the format lines" "grep -q '^records (0x00-0x7b): DIFFER' $OUT && grep -qx 'format: bytes 0x18-0x7b: flag erased, flagback erased' $OUT"
run "#67 records differ: write refused" 1 $BFC commit-slot0 --write --save-dir $C/save67 $CP --dev-dir $B6
check "  flags untouched" flags_kept
rm -rf $C/save67 $C/be.blk $C/plain.blk $C/mixed.blk $C/before67.blk

echo "=== the flash layout of issue #72 (41.5 MiB slots, no image_oflt): read, never written"
# mkfixture devset --layout 415m: flag/flagback are mtd9/mtd10 there
for v in a b; do
	$FX devset $C/d72$v --layout 415m $([ $v = b ] && echo --running B)
done
P72A="--proc-mtd $C/d72a/proc_mtd --dev-dir $C/d72a"
P72B="--proc-mtd $C/d72b/proc_mtd --dev-dir $C/d72b"
all72() { cat $C/d72a/mtd* $C/d72b/mtd* | sha256sum | cut -d' ' -f1; }
A72=$(all72)
kept72() { [ "$(all72)" = "$A72" ] && [ -z "$(ls $C/save72)" ]; }
rm -rf $C/save72; mkdir -p $C/save72
run "#72 show (stock in A)" 0 $BFC show $P72A
check "  flag is mtd9, layout line" "grep -q '^flag (mtd9 ' $OUT && grep -qx 'layout: slots of 0x2980000 (41.5 MiB), no image_oflt: the G-2425G-A flash layout of issue #72. bootflag does not write on it yet.' $OUT"
check "  no #67 format lines" "! grep -q '^format:' $OUT"
run "#72 state: unchanged kv output" 0 $BFC state $P72B
check "  exact kv output" "[ \"\$(cat $OUT)\" = \"\$(printf 'commit=1\nnext_active=1\nimage0_is_valid=0\nimage1_is_valid=1\nboot_fail_num=0\nactive=1\nrecords_match=1')\" ]"
run "#72 oneshot-slot1 dry run: slot B checked at 0x2980000, previewed, refused" 1 $BFC oneshot-slot1 $P72A
check "  slot B check OK, preview, refusal" "grep -q '^slot B check: image1 mtd4 HDR2' $OUT && grep -q '^change: w1 next_active 0->1' $OUT && grep -q 'which bootflag does not write on yet. Nothing changed.' $OUT && ! grep -q 'DRY RUN' $OUT"
run "#72 oneshot-slot1 --write refused" 1 $BFC oneshot-slot1 --write --save-dir $C/save72 $P72A
check "  every partition untouched, nothing saved" kept72
run "#72 oneshot-slot1 dry run with --save-dir: nothing saved" 1 $BFC oneshot-slot1 --save-dir $C/save72 $P72A
check "  nothing saved" kept72
run "#72 mark-slot0-valid (stock in B, w2 0): slot A checked, refused" 1 $BFC mark-slot0-valid --write --save-dir $C/save72 $P72B
check "  slot A check OK, preview, untouched" "grep -q '^slot A check: image0 mtd2 HDR2' $OUT && grep -q 'change: w2 image0_is_valid 0->1' $OUT && kept72"
run "#72 commit-slot0 (w2 0): precondition" 1 $BFC commit-slot0 --write --save-dir $C/save72 $P72B
check "  precondition, untouched" "grep -q 'precondition: w2 image0_is_valid = 0' $OUT && kept72"
# w2 set: the commands get past their preconditions and stop at the layout
setw72() { python3 -I -c "import struct,sys; f=open(sys.argv[1],'r+b'); f.seek(4*int(sys.argv[2])); f.write(struct.pack('<I',int(sys.argv[3])))" "$@"; }
for m in mtd9 mtd10; do setw72 $C/d72b/$m 2 1; done; A72=$(all72)
for c in commit-slot0 trial-slot1; do
	run "#72 $c --write (stock in B, w2 1): previewed, refused" 1 $BFC $c --write --save-dir $C/save72 $P72B
	check "  preview, layout refusal, untouched" "grep -q '^change: ' $OUT && grep -q 'which bootflag does not write on yet. Nothing changed.' $OUT && kept72"
done
# commit-slot1 checks "image1", which stock names "linux" while it runs from B
run "#72 commit-slot1 --write (stock in B): no image1, refused" 1 $BFC commit-slot1 --write --save-dir $C/save72 $P72B
check "  untouched" kept72
run "#72 clear-fail-count, already 0: nothing to do" 0 $BFC clear-fail-count --write $P72A
check "  untouched" kept72
cp $C/d72a/mtd9 $C/mtd9.72; head -c 131072 $C/d72a/mtd9 > $C/blk72
python3 -I -c "import struct,sys; f=open(sys.argv[1],'r+b'); f.seek(16); f.write(struct.pack('<I',3))" $C/d72a/mtd9
cp $C/d72a/mtd9 $C/d72a/mtd10; A72=$(all72)
run "#72 clear-fail-count --write refused" 1 $BFC clear-fail-count --write $P72A
check "  untouched" kept72
run "#72 restore --write refused" 1 $BFC restore $C/blk72 --write $P72A
check "  untouched" kept72
cp $C/mtd9.72 $C/d72a/mtd9; cp $C/mtd9.72 $C/d72a/mtd10; A72=$(all72)
# an OpenWrt HDR2 kernel as kernelwrite takes it: the HDR2 part of a factory image
head -c $(( $(od -An -tu4 -j8 -N4 $C/f-302.bin) )) $C/f-302.bin > $C/k72.hdr2
run "#72 kernelwrite refuses the 41.5 MiB slots" 1 $HERE/build/host/kernelwrite $C/k72.hdr2 --write --proc-mtd $C/d72a/proc_mtd --dev-dir $C/d72a
check "  slot size refusal, untouched" "grep -q 'need exactly one \"linux\" of size 0x2200000' $OUT && kept72"
run "#72 slotwrite refuses the 41.5 MiB image1" 1 $SWC $C/d72a/mtd4 image1 $C/slotb.bin --ubi-at 0x700000 --proc-mtd $C/d72a/proc_mtd --write
check "  slot size refusal, untouched" "grep -q 'size/erasesize 0x2980000/0x20000, expected 0x2200000' $OUT && kept72"
run "#72 slotcompose --check-stock reads slot A" 0 $SC --check-stock $C/d72b/mtd2
python3 -I -c "
import re, sys
out = []
for l in open(sys.argv[1]):
    m = re.match(r'mtd([0-9]+): (.*)', l)
    if m and int(m.group(1)) >= 5:
        if int(m.group(1)) == 5:
            out.append('mtd5: 00f00000 00020000 \"image_oflt\"\n')
        l = 'mtd%d: %s\n' % (int(m.group(1)) + 1, m.group(2))
    out.append(l)
open(sys.argv[2], 'w').write(''.join(out))" $C/d72a/proc_mtd $C/pm72x
mkdir -p $C/d72x; cp $C/d72a/mtd2 $C/d72a/mtd3 $C/d72a/mtd4 $C/d72x/
cp $C/d72a/mtd9 $C/d72x/mtd10; cp $C/d72a/mtd10 $C/d72x/mtd11
run "#72 slots next to an image_oflt: not the #72 layout, slot check at 34 MiB" 1 $BFC oneshot-slot1 --proc-mtd $C/pm72x --dev-dir $C/d72x
check "  no layout line, slot size refusal" "grep -q 'need exactly one \"image1\" of size 0x2200000' $OUT && ! grep -q 'issue #72' $OUT"

echo "=== issue #72 with --415m: the image for that layout, and only there"
KW=$HERE/build/host/kernelwrite
mkdir -p $C/save72b $C/save72c $C/save72d
$FX factory $C/f415.bin --lclppb 3,0,2 --version OpenWrt-415M-FIXT
$FX factory $C/f34.bin --lclppb 3,0,2 --version OpenWrt-r0-FIXT
$FX devset $C/d34
P34="--proc-mtd $C/d34/proc_mtd --dev-dir $C/d34"
run "compose the 41.5 MiB image, slot A's bootram loads 0x2a00000" 0 $SC $C/f415.bin $C/d72a/mtd2 $C/s415.bin --415m
check "  the check ran, slot size 0x2980000" "grep -q '^stock bootram loads slot B from 0x2a00000 (1 places)' $OUT && grep -q 'of 0x2980000' $OUT"
run "compose the 34 MiB image with --415m: refused" 1 $SC $C/f34.bin $C/d72a/mtd2 $C/x.bin --415m
check "  says why, no output" "grep -q 'this image is for 34 MiB slots' $OUT && [ ! -e $C/x.bin ]"
run "compose the 41.5 MiB image without --415m: refused" 1 $SC $C/f415.bin $C/d34/mtd2 $C/x.bin
check "  says why, no output" "grep -q 'this flash has 34 MiB slots' $OUT && [ ! -e $C/x.bin ]"
run "--415m, a bootram without slot B's address: refused" 1 $SC --check-stock $C/d34/mtd2 --415m
check "  says why" "grep -q 'does not load slot B from 0x2a00000' $OUT"
$FX stock $C/st34.bin --slot-b 0x2280000
run "--415m, a bootram with the 34 MiB address: refused" 1 $SC --check-stock $C/st34.bin --415m
run "compose the 34 MiB image as before" 0 $SC $C/f34.bin $C/d34/mtd2 $C/s34.bin
W72="--ubi-at 0x700000 --running-slot linux --write"
run "slotwrite --415m, the 34 MiB image: refused" 1 $SWC $C/d72a/mtd4 image1 $C/s34.bin $W72 --proc-mtd $C/d72a/proc_mtd --415m
check "  untouched" kept72
run "slotwrite --415m on slot A: refused" 1 $SWC $C/d72a/mtd2 image1 $C/s415.bin $W72 --proc-mtd $C/d72a/proc_mtd --415m
check "  untouched" kept72
run "slotwrite the 41.5 MiB image on 34 MiB slots: refused" 1 $SWC $C/d34/mtd4 image1 $C/s415.bin $W72 --proc-mtd $C/d34/proc_mtd
check "  slot B still erased" "[ -z \"\$(tr -d '\\377' < $C/d34/mtd4 | head -c 1)\" ]"
run "slotwrite --415m on 34 MiB slots: refused" 1 $SWC $C/d34/mtd4 image1 $C/s415.bin $W72 --proc-mtd $C/d34/proc_mtd --415m
run "bootflag --415m on 34 MiB slots: refused" 1 $BFC oneshot-slot1 --415m $P34
A2=$(sha256sum < $C/d72a/mtd2)
run "slotwrite --415m writes slot B" 0 $SWC $C/d72a/mtd4 image1 $C/s415.bin $W72 --proc-mtd $C/d72a/proc_mtd --415m
check "  the image, then erased to the end of 41.5 MiB" "cmp -s -n $(stat -c %s $C/s415.bin) $C/d72a/mtd4 $C/s415.bin && [ -z \"\$(tail -c +$(( $(stat -c %s $C/s415.bin) + 1 )) $C/d72a/mtd4 | tr -d '\\377' | head -c 1)\" ]"
check "  slot A untouched" "[ \"\$(sha256sum < $C/d72a/mtd2)\" = \"$A2\" ]"
run "bootflag --415m arms the one-time trial" 0 $BFC oneshot-slot1 --415m --write --save-dir $C/save72 $P72A
check "  next start B, default stays A (0 1 1 1 0 0), both records" "[ \"\$(od -An -tu4 -N24 $C/d72a/mtd9 | tr -s ' \n' ' ')\" = ' 0 1 1 1 0 0 ' ] && cmp -s $C/d72a/mtd9 $C/d72a/mtd10"
run "bootflag --415m: stock in B goes back to slot A" 0 $BFC commit-slot0 --415m --write --save-dir $C/save72b $P72B
# the same flash as OpenWrt's device tree names it
sed -e '/"rootfs"/d' -e 's/"image1"/"image1"\nmtd3: 02280000 00020000 "ubi"/' $C/d72a/proc_mtd > $C/pmow
cp $C/d72a/mtd4 $C/ubi72; tail -c +$((0x700001)) $C/ubi72 > $C/d72a/mtd3; rm $C/ubi72
POW="--proc-mtd $C/pmow --dev-dir $C/d72a"
for b in 415 34; do head -c $(( $(od -An -tu4 -j8 -N4 $C/f$b.bin) )) $C/f$b.bin > $C/k$b; done
run "kernelwrite under OpenWrt takes the 41.5 MiB kernel" 0 $KW $C/k415 --write $POW
check "  same slot B as slotwrite's" "cmp -s -n $(stat -c %s $C/s415.bin) $C/d72a/mtd4 $C/s415.bin"
run "kernelwrite refuses the 34 MiB kernel there" 1 $KW $C/k34 --write $POW
check "  says why" "grep -q 'this image is for 34 MiB slots' $OUT"
for m in mtd9 mtd10; do setw72 $C/d72a/$m 1 0; setw72 $C/d72a/$m 5 1; done	# what the bootbase leaves on the trial start
run "bootflag under OpenWrt needs no option: Keep OpenWrt" 0 $BFC commit-slot1 --write --save-dir $C/save72c $POW
check "  default B (1 1 1 1 0 1)" "[ \"\$(od -An -tu4 -N24 $C/d72a/mtd9 | tr -s ' \n' ' ')\" = ' 1 1 1 1 0 1 ' ]"
run "bootflag under OpenWrt: back to stock" 0 $BFC commit-slot0 --write --save-dir $C/save72d $POW
check "  slot A untouched by all of this" "[ \"\$(sha256sum < $C/d72a/mtd2)\" = \"$A2\" ]"
rm -rf $C/d72a $C/d72b $C/d72x $C/d34 $C/save72* $C/mtd9.72 $C/blk72 $C/pm72x $C/k72.hdr2 $C/pmow $C/k415 $C/k34 $C/s415.bin $C/s34.bin $C/st34.bin $C/f415.bin $C/f34.bin

echo "=== kernelwrite: real-time priority for the block the bootloader needs (rtshim.c: musl, and the kernel's answer)"
R=$C/rt; mkdir -p $R/sys
$FX devset $R/dev --stock $C/stock.bin
# OpenWrt's names, running from slot A, a whole slot B to write over
sed -e '/"rootfs"/d' -e 's/"image1"/"image1"\nmtd3: 01b00000 00020000 "ubi"/' $R/dev/proc_mtd > $R/proc_mtd
mkdir $R/sys/mtd2 $R/sys/mtd3 $R/sys/mtd4
echo $((0x80000)) > $R/sys/mtd2/offset; echo $((0x780000)) > $R/sys/mtd3/offset; echo $((0x2280000)) > $R/sys/mtd4/offset
cp $C/slotb.bin $R/dev/mtd4; truncate -s $((0x2200000)) $R/dev/mtd4
head -c $(( $(od -An -tu4 -j8 -N4 $C/f.bin) )) $C/f.bin > $R/k
printf 'dev: size erasesize name\nmtd0: 00020000 00020000 "wifi-cal"\n' > $R/pmcal
mkdir -p $R/cal; head -c 131072 /dev/urandom > $R/cal/mtd0; cp $R/cal/mtd0 $R/cal.orig
rt() {	# rt [RT_REFUSE=1] PROGRAM ARGS... with an empty log
	rm -f $R/log $R/kmsg
	env ASAN_OPTIONS=detect_leaks=0:verify_asan_link_order=0 LD_PRELOAD=$HERE/build/host/rtshim.so RT_LOG=$R/log RT_KMSG=$R/kmsg "$@"
}
# the calls with the writes in between as "W0" (the first block) and "W" (another)
calls() { sed -E -e 's/^write 0x(.{1,4}|1.{4})$/W0/; t' -e 's/^write .*/W/' $R/log | uniq | tr '\n' ' '; }
WRITE="$KW $R/k --slot B --write --proc-mtd $R/proc_mtd --dev-dir $R/dev --sys-mtd $R/sys"
run "--check-priority, granted" 0 rt $KW --check-priority
check "  says so" "grep -qx 'real-time priority: granted (policy 1, priority 50), then policy 0 again' $OUT"
check "  asks the kernel, not the C library, and gives it back" "[ \"\$(calls)\" = 'lock 3 set 0 1 50 set 0 0 0 ' ]"
check "  nothing in the kernel log" "[ ! -e $R/kmsg ]"
run "--check-priority, refused by the kernel" 1 rt RT_REFUSE=1 $KW --check-priority
check "  says so, with the reason" "grep -q 'NOT granted (policy 0' $OUT && grep -qx 'kernelwrite: no real-time priority: Operation not permitted' $OUT"
check "  and in the kernel log, which is there after the restart" "[ \"\$(cat $R/kmsg)\" = 'kernelwrite: no real-time priority: Operation not permitted' ]"
run "--check-priority takes nothing else" 2 $KW --check-priority $R/k
run "slot B is written" 0 rt $WRITE
check "  priority from before the first block to after it, not for the others" "[ \"\$(calls)\" = 'W lock 3 set 0 1 50 W0 set 0 0 0 ' ]"
check "  no complaint" "! grep -q 'priority' $OUT && grep -q '^slot B: first page missing for' $OUT"
cp $R/dev/mtd4 $R/b
run "slot B is written without the priority too" 0 rt RT_REFUSE=1 $WRITE
check "  the same bytes" "cmp -s $R/b $R/dev/mtd4"
check "  and says that it had none" "grep -qx 'kernelwrite: no real-time priority: Operation not permitted' $OUT"
check "  a test leaves this machine's kernel log alone" "[ ! -e $R/kmsg ]"
run "--time-erase" 0 rt $KW --time-erase --proc-mtd $R/pmcal --dev-dir $R/cal
check "  measured with the priority, given back at the end" "[ \"\$(calls)\" = 'lock 3 set 0 1 50 W0 set 0 0 0 ' ]"
check "  the block is as it was" "cmp -s $R/cal/mtd0 $R/cal.orig"
rm -rf "$R"

echo "=== slotcompose: real images (local only, never committed)"
REALF=$TOP/openwrt/bin/targets/econet/en7528/openwrt-econet-en7528-nokia_g-2425g-squashfs-factory.bin
REALS=${BK:-$TOP/backups/mtd-2026-12-01}/mtd2_linux.bin
if [ -f "$REALF" ] && [ -f "$REALS" ]; then
	run "compose the real factory.bin with the real slot A dump" 0 $SC $REALF $REALS $C/real.c
	$PYC $REALF $REALS $C/real.py >/dev/null 2>&1
	check "  == compose-slot.py (no end marker in OpenWrt's LZMA)" "[ -s $C/real.py ] && cmp -s $C/real.c $C/real.py"
	rm -f $C/real.c $C/real.py
else
	echo "SKIP real images: no built factory.bin or no slot A backup"
fi
rm -rf "${C:?}/dev"

if [ -z "${FLASHTEST_SOURCED:-}" ]; then
	echo
	echo "RESULT: $PASS passed, $FAIL failed  (logs: $T/log)"
	[ "$FAIL" = 0 ]
fi
