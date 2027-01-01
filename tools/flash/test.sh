#!/usr/bin/env bash
# Host tests for slotwrite / bootflag / kernelwrite using file-backed fake
# partitions, plus slotcompose (test-compose.sh, synthetic inputs only).
#
#   FLASHTEST_DIR=/path/to/scratch ./test.sh
#
# Backup partitions are COPIED into $FLASHTEST_DIR/dev/; backups/ is only read.
. "$(dirname "$0")/../test/apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../.." && pwd)
BK=${BACKUP_DIR:-$TOP/backups/mtd-2026-12-01}
T=${FLASHTEST_DIR:-${TMPDIR:-/tmp}/g2425g-flashtest}
SW=$HERE/build/host/slotwrite
BF=$HERE/build/host/bootflag
MK="python3 -I $HERE/mkhdr2.py"
export ASAN_OPTIONS=detect_leaks=0

make -C "$HERE" host >/dev/null || { echo "build failed"; exit 1; }

case "$T" in "$TOP"/backups*) echo "refusing to use backups/ as test dir"; exit 1;; esac
if [ -e "$T" ]; then
	[ -f "$T/.flashtest" ] || { echo "$T exists and is not a flashtest dir"; exit 1; }
	rm -rf "$T"
fi
mkdir -p "$T/dev" "$T/img" "$T/log"
touch "$T/.flashtest"
D=$T/dev
PM=$T/proc_mtd

sum_of() { awk -v f="$1" '$2==f || $2=="*"f {print $1}' "$BK/SHA256SUMS"; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
SHA_FLAG=$(sum_of mtd10_flag.bin)
SHA_FLAGBACK=$(sum_of mtd11_flagback.bin)
SHA_IMAGE1=$(sum_of mtd4_image1.bin)
[ -n "$SHA_FLAG" ] && [ -n "$SHA_FLAGBACK" ] && [ -n "$SHA_IMAGE1" ] || { echo "no SHA256SUMS"; exit 1; }

PASS=0; FAIL=0; N=0
ok()   { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
# run DESC EXPECTED_RC cmd... ; output in $T/log/NN.log, kept in $OUT
run() {
	local desc=$1 want=$2; shift 2
	N=$((N+1)); local log; log=$(printf '%s/log/%02d.log' "$T" "$N")
	"$@" >"$log" 2>&1; local rc=$?
	OUT=$log
	if [ "$rc" = "$want" ]; then ok "[$N] $desc (rc=$rc)"; else bad "[$N] $desc (rc=$rc want $want) see $log"; fi
}
# word N (0-based) of the flag record
word() { od -An -tu4 -j $(( $2 * 4 )) -N4 "$1" | tr -d ' '; }

reset_flags() {
	install -m 644 "$BK/mtd10_flag.bin" "$D/mtd10"
	install -m 644 "$BK/mtd11_flagback.bin" "$D/mtd11"
}
reset_flags
install -m 644 "$BK/mtd4_image1.bin" "$D/mtd4"
install -m 444 "$BK/mtd2_linux.bin" "$D/mtd2"
install -m 444 "$BK/mtd3_rootfs.bin" "$D/mtd3"
cp "$BK/proc_mtd.txt" "$PM"
check "copies match backup" '[ "$(sha $D/mtd10)" = "$SHA_FLAG" ] && [ "$(sha $D/mtd4)" = "$SHA_IMAGE1" ]'

# fake /proc/mtd variants
sed 's/"image1"/"imageX"/' "$PM" > "$T/pm_renamed"
printf 'mtd15: 02200000 00020000 "image1"\n' | cat "$PM" - > "$T/pm_dupimage1"
sed 's/^mtd10: 00040000/mtd10: 00080000/' "$PM" > "$T/pm_flagsize"
sed '/"flagback"/d' "$PM" > "$T/pm_noflagback"
sed 's/^mtd11: \(.*\)"flagback"/mtd11: \1"flag"/' "$PM" > "$T/pm_dupflag"
sed '/"rootfs"/d' "$PM" > "$T/pm_norootfs"
# "booted from slot B" layouts: rootfs (mtd3) nested in image1 instead of linux
RS=$((0x$(awk '$4=="\"rootfs\"" {print $2}' "$PM")))
mkdir -p "$T/devB" "$T/devC"
install -m 644 "$BK/mtd4_image1.bin" "$T/devB/mtd4"
install -m 444 "$BK/mtd2_linux.bin" "$T/devB/mtd2"
tail -c "$RS" "$BK/mtd4_image1.bin" > "$T/devB/mtd3"
install -m 644 "$BK/mtd4_image1.bin" "$T/devC/mtd4"
install -m 444 "$BK/mtd4_image1.bin" "$T/devC/mtd2"   # both slots identical
cp "$T/devB/mtd3" "$T/devC/mtd3"

echo "=== slotwrite: images"
I=$T/img
$MK $I/good.trx 0x2c0000 0x9a0000 0x14000 --version OPENWRT-G2425G-T1
$MK $I/badcrc.trx 0x2c0000 0x9a0000 0x14000 --bad-crc
$MK $I/badmagic.trx 0x1000 0x1000 0x100 --bad-magic
$MK $I/hdr256.trx 0x1000 0x1000 0x100 --hdr-len 0x100
$MK $I/loadaddr.trx 0x1000 0x1000 0x100 --load-addr 0x80020000
$MK $I/totaldelta.trx 0x1000 0x1000 0x100 --total-delta 16
$MK $I/junkhdr.trx 0x1000 0x1000 0x100 --junk-hdr
$MK $I/nokernel.trx 0 0x2000 0x100
$MK $I/notrailer.trx 0x2c0000 0x9a0000 0
$MK $I/bigkernel.trx 0x5f0001 0x1000 0x14000
$MK $I/maxkernel.trx 0x5f0000 0x1000 0x14000
$MK $I/badtrailer.trx 0x2c0000 0x9a0000 0x14000 --trailer-byte 0x00
$MK $I/oversize.trx 0x100000 0x2200000 0x100
$MK $I/full.trx 0x300000 $((0x2200000 - 0x118 - 0x300000 - 0x1000)) 0x1000
cp $I/good.trx $I/padded.trx; head -c 4096 /dev/zero | tr '\0' '\377' >> $I/padded.trx
python3 -I -c "import sys; sys.path.insert(0,'$TOP/tools'); import hdr2; h=hdr2.parse(open('$I/good.trx','rb').read()); print('good.trx', h)"

echo "=== slotwrite: refusals"
run "name linux refused"           1 $SW $D/mtd2 linux $I/good.trx --proc-mtd $PM --write
run "name bootloader refused"      1 $SW $D/mtd0 bootloader $I/good.trx --proc-mtd $PM --write
run "name flag refused"            1 $SW $D/mtd10 flag $I/good.trx --proc-mtd $PM --write
run "mtd2 claimed as image1"       1 $SW $D/mtd2 image1 $I/good.trx --proc-mtd $PM --write
run "mtd4 not named image1"        1 $SW $D/mtd4 image1 $I/good.trx --proc-mtd $T/pm_renamed --write
run "duplicate image1 entries"     1 $SW $D/mtd4 image1 $I/good.trx --proc-mtd $T/pm_dupimage1 --write
run "path mtd4ro refused"          1 $SW $D/mtd4ro image1 $I/good.trx --proc-mtd $PM --write
run "path mtdblock4 refused"       1 $SW $D/mtdblock4 image1 $I/good.trx --proc-mtd $PM --write
run "bad CRC"                      1 $SW $D/mtd4 image1 $I/badcrc.trx --proc-mtd $PM --write
grep -q "CRC mismatch" $OUT && ok "  message: CRC mismatch" || bad "  message: CRC mismatch"
run "bad magic"                    1 $SW $D/mtd4 image1 $I/badmagic.trx --proc-mtd $PM --write
run "256-byte header"              1 $SW $D/mtd4 image1 $I/hdr256.trx --proc-mtd $PM --write
run "wrong load_addr"              1 $SW $D/mtd4 image1 $I/loadaddr.trx --proc-mtd $PM --write
run "total_len != file size"       1 $SW $D/mtd4 image1 $I/totaldelta.trx --proc-mtd $PM --write
run "trailing padding refused"     1 $SW $D/mtd4 image1 $I/padded.trx --proc-mtd $PM --write
run "nonzero reserved hdr byte"    1 $SW $D/mtd4 image1 $I/junkhdr.trx --proc-mtd $PM --write
run "kernel_len 0"                 1 $SW $D/mtd4 image1 $I/nokernel.trx --proc-mtd $PM --write
run "no bootram trailer refused"    1 $SW $D/mtd4 image1 $I/notrailer.trx --proc-mtd $PM --write
grep -q "need the stock bootram" $OUT && ok "  message: trailer_len" || bad "  message: trailer_len"
run "non-LZMA trailer refused"      1 $SW $D/mtd4 image1 $I/badtrailer.trx --proc-mtd $PM --write
grep -q "LZMA props 0x5d" $OUT && ok "  message: trailer props" || bad "  message: trailer props"
run "kernel_len > 0x5f0000 refused"  1 $SW $D/mtd4 image1 $I/bigkernel.trx --proc-mtd $PM --write
grep -q "overwrite itself" $OUT && ok "  message: bootram limit" || bad "  message: bootram limit"
run "kernel_len == 0x5f0000 dry-run ok" 0 $SW $D/mtd4 image1 $I/maxkernel.trx --proc-mtd $PM
run "oversize image"               1 $SW $D/mtd4 image1 $I/oversize.trx --proc-mtd $PM --write
grep -q "> partition" $OUT && ok "  message: oversize" || bad "  message: oversize"
run "bad block inside range"       1 $SW $D/mtd4 image1 $I/good.trx --proc-mtd $PM --fake-bad-block 0x600000 --write
run "bad block in stale-clear blk" 1 $SW $D/mtd4 image1 $I/good.trx --proc-mtd $PM --fake-bad-block 0xc80000 --write
run "test hook w/o file mode"      2 $SW $D/mtd4 image1 $I/good.trx --fake-bad-block 0
ln -sf /dev/null $T/mtd4
run "char dev + --proc-mtd"        1 $SW $T/mtd4 image1 $I/good.trx --proc-mtd $PM
run "missing args"                 2 $SW $D/mtd4 image1
run "no rootfs entry in /proc/mtd"  1 $SW $D/mtd4 image1 $I/good.trx --proc-mtd $T/pm_norootfs --write
run "rootfs lives in image1 (booted B)" 1 $SW $T/devB/mtd4 image1 $I/good.trx --proc-mtd $PM --write
grep -q "cannot prove the system runs from slot A" $OUT && ok "  message: not in linux" || bad "  message: not in linux"
run "rootfs in both slots (ambiguous)" 1 $SW $T/devC/mtd4 image1 $I/good.trx --proc-mtd $PM --write
grep -q "target slot may be the running one" $OUT && ok "  message: may be running" || bad "  message: may be running"
grep -q -- "--running-slot linux" $OUT && ok "  message: suggests --running-slot" || bad "  message: suggests --running-slot"
run "clone + --running-slot image1 still refused" 1 $SW $T/devC/mtd4 image1 $I/good.trx --proc-mtd $PM --running-slot image1 --write
grep -q "target slot may be the running one" $OUT && ok "  message: still refuses target" || bad "  message: still refuses target"
run "--running-slot bogus is a usage error" 2 $SW $T/devC/mtd4 image1 $I/good.trx --proc-mtd $PM --running-slot bogus --write
check "devB/devC image1 untouched" '[ "$(sha $T/devB/mtd4)" = "$SHA_IMAGE1" ] && [ "$(sha $T/devC/mtd4)" = "$SHA_IMAGE1" ]'
check "mtd4 untouched after refusals" '[ "$(sha $D/mtd4)" = "$SHA_IMAGE1" ]'

echo "=== slotwrite: success"
run "dry run, bad block beyond range ok" 0 $SW $D/mtd4 image1 $I/good.trx --proc-mtd $PM --fake-bad-block 0x1000000
grep -q "DRY RUN" $OUT && ok "  says DRY RUN" || bad "  says DRY RUN"
check "dry run left mtd4 untouched" '[ "$(sha $D/mtd4)" = "$SHA_IMAGE1" ]'
run "write good image" 0 $SW $D/mtd4 image1 $I/good.trx --proc-mtd $PM --write
TOTAL=$(stat -c %s $I/good.trx); ES=$((0x20000))
RANGE=$(( ( (TOTAL + ES - 1) / ES + 1) * ES ))
check "  readback sha256 printed = image sha256" "grep -q \"readback.*sha256 $(sha $I/good.trx)\" $OUT"
check "  slot [0,total) == image" "cmp -n $TOTAL $I/good.trx $D/mtd4"
check "  [total,range) all 0xFF" "[ \$(tail -c +$((TOTAL+1)) $D/mtd4 | head -c $((RANGE-TOTAL)) | tr -d '\377' | wc -c) = 0 ]"
check "  beyond range unchanged" "cmp -s -i $RANGE:$RANGE $D/mtd4 $BK/mtd4_image1.bin"
check "  tools/hdr2.py parses slot" "python3 -I -c \"import sys; sys.path.insert(0,'$TOP/tools'); import hdr2; b=open('$D/mtd4','rb').read(); h=hdr2.parse(b); assert hdr2.crc_calc(b[0x118:h['total_len']])==h['crc']\""
run "write over stale old image (clears stale block)" 0 $SW $D/mtd4 image1 $I/full.trx --proc-mtd $PM --write
check "  full-size image == partition" "cmp $I/full.trx $D/mtd4"
install -m 644 "$BK/mtd4_image1.bin" "$D/mtd4"
run "injected flash corruption detected" 3 $SW $D/mtd4 image1 $I/good.trx --proc-mtd $PM --write --test-inject-corrupt
grep -q "VERIFY FAILED" $OUT && ok "  message: VERIFY FAILED" || bad "  message: VERIFY FAILED"
# clone slots: --running-slot linux (the boot flags disambiguate) lets it write
run "clone + --running-slot linux dry run" 0 $SW $T/devC/mtd4 image1 $I/good.trx --proc-mtd $PM --running-slot linux
grep -q "target is a clone, proceeding" $OUT && ok "  message: clone proceeding" || bad "  message: clone proceeding"
check "  clone dry run left devC/mtd4 untouched" '[ "$(sha $T/devC/mtd4)" = "$SHA_IMAGE1" ]'
run "clone + --running-slot linux write" 0 $SW $T/devC/mtd4 image1 $I/good.trx --proc-mtd $PM --running-slot linux --write
check "  clone write: slot [0,total) == image" "cmp -n $(stat -c %s $I/good.trx) $I/good.trx $T/devC/mtd4"
install -m 644 "$BK/mtd4_image1.bin" "$T/devC/mtd4"

echo "=== slotwrite: --ubi-at (HDR2 kernel + UBI behind it)"
UO=$((0x700000))
$MK $I/k.trx 0x300000 0 0x14000 --version OPENWRT-G2425G-UBI
ff() { head -c "$1" /dev/zero | tr '\0' '\377'; }
mkubi() {	# mkubi OUT HDR2 [GAPBYTE]
	{ cat "$2"; ff $((UO - $(stat -c %s "$2"))); printf 'UBI#'; head -c $((0x180000)) /dev/urandom; } > "$1"
}
mkubi $I/ubi.bin $I/k.trx
{ cat $I/k.trx; ff $((UO - $(stat -c %s $I/k.trx) - 1)); printf 'X'; printf 'UBI#'; head -c 4096 /dev/urandom; } > $I/ubigap.bin
{ cat $I/k.trx; ff $((UO - $(stat -c %s $I/k.trx))); printf 'ubi#'; head -c 4096 /dev/urandom; } > $I/ubimagic.bin
install -m 644 "$BK/mtd4_image1.bin" "$D/mtd4"
run "kernel+UBI without --ubi-at refused" 1 $SW $D/mtd4 image1 $I/ubi.bin --proc-mtd $PM --write
run "--ubi-at unaligned refused"      1 $SW $D/mtd4 image1 $I/ubi.bin --proc-mtd $PM --ubi-at 0x700100 --write
run "--ubi-at inside HDR2 refused"    1 $SW $D/mtd4 image1 $I/ubi.bin --proc-mtd $PM --ubi-at 0x200000 --write
run "non-0xFF gap refused"            1 $SW $D/mtd4 image1 $I/ubigap.bin --proc-mtd $PM --ubi-at $UO --write
grep -q "between the HDR2 image and UBI" $OUT && ok "  message: gap" || bad "  message: gap"
run "missing UBI magic refused"       1 $SW $D/mtd4 image1 $I/ubimagic.bin --proc-mtd $PM --ubi-at $UO --write
grep -q "no UBI EC header" $OUT && ok "  message: UBI magic" || bad "  message: UBI magic"
run "--ubi-at 0 is a usage error"     2 $SW $D/mtd4 image1 $I/ubi.bin --proc-mtd $PM --ubi-at 0
check "mtd4 untouched after --ubi-at refusals" '[ "$(sha $D/mtd4)" = "$SHA_IMAGE1" ]'
run "bad block in the UBI tail refused" 1 $SW $D/mtd4 image1 $I/ubi.bin --proc-mtd $PM --ubi-at $UO --fake-bad-block 0x2000000 --write
run "write kernel+UBI" 0 $SW $D/mtd4 image1 $I/ubi.bin --proc-mtd $PM --ubi-at $UO --write
UL=$(stat -c %s $I/ubi.bin)
check "  slot [0,file) == image" "cmp -n $UL $I/ubi.bin $D/mtd4"
check "  rest of the slot erased (0xFF)" "[ \$(tail -c +$((UL+1)) $D/mtd4 | tr -d '\377' | wc -c) = 0 ]"
check "  readback sha256 = image sha256" "grep -q \"readback.*sha256 $(sha $I/ubi.bin)\" $OUT"
check "  HDR2 CRC still valid" "grep -q 'VERIFY OK' $OUT"
# leave slot B corrupt again, as the bootflag tests below expect
install -m 644 "$BK/mtd4_image1.bin" "$D/mtd4"
$SW $D/mtd4 image1 $I/good.trx --proc-mtd $PM --write --test-inject-corrupt >/dev/null 2>&1

echo "=== bootflag: slot B must hold a valid image"
run "oneshot refuses corrupt slot B (CRC)" 1 $BF oneshot-slot1 --proc-mtd $PM --dev-dir $D --write --save-dir $T/save_y
grep -q "slot B is incomplete or corrupt" $OUT && ok "  message: CRC" || bad "  message: CRC"
check "  no save dir, flags untouched" '[ ! -e $T/save_y ] && [ "$(sha $D/mtd10)" = "$SHA_FLAG" ] && [ "$(sha $D/mtd11)" = "$SHA_FLAGBACK" ]'
head -c 4096 /dev/zero | tr '\0' '\377' | dd of=$D/mtd4 bs=4096 count=1 conv=notrunc status=none
run "oneshot refuses erased slot B header" 1 $BF oneshot-slot1 --proc-mtd $PM --dev-dir $D --write --save-dir $T/save_y
grep -q "no valid HDR2 header" $OUT && ok "  message: no HDR2" || bad "  message: no HDR2"
dd if=$I/bigkernel.trx of=$D/mtd4 conv=notrunc status=none
run "oneshot refuses slot B with oversize kernel" 1 $BF oneshot-slot1 --proc-mtd $PM --dev-dir $D --write --save-dir $T/save_y
grep -q "overwrite itself" $OUT && ok "  message: bootram limit" || bad "  message: bootram limit"
check "  no save dir, flags untouched" '[ ! -e $T/save_y ] && [ "$(sha $D/mtd10)" = "$SHA_FLAG" ] && [ "$(sha $D/mtd11)" = "$SHA_FLAGBACK" ]'
install -m 644 "$BK/mtd4_image1.bin" "$D/mtd4"
dd if=$I/notrailer.trx of=$D/mtd4 conv=notrunc status=none
run "oneshot refuses slot B without bootram trailer" 1 $BF oneshot-slot1 --proc-mtd $PM --dev-dir $D --write --save-dir $T/save_y
grep -q "no LZMA bootram trailer" $OUT && ok "  message: no trailer" || bad "  message: no trailer"
check "  no save dir, flags untouched" '[ ! -e $T/save_y ] && [ "$(sha $D/mtd10)" = "$SHA_FLAG" ] && [ "$(sha $D/mtd11)" = "$SHA_FLAGBACK" ]'
install -m 644 "$BK/mtd4_image1.bin" "$D/mtd4"
run "rewrite good image into slot B" 0 $SW $D/mtd4 image1 $I/good.trx --proc-mtd $PM --write

echo "=== bootflag: refusals"
FL="--proc-mtd $PM --dev-dir $D"
run "show" 0 $BF show $FL
grep -q "records (0x00-0x7b): MATCH" $OUT && ok "  records MATCH" || bad "  records MATCH"
run "flag size wrong"        1 $BF show --proc-mtd $T/pm_flagsize --dev-dir $D
run "flagback missing"       1 $BF show --proc-mtd $T/pm_noflagback --dev-dir $D
run "two 'flag' entries"     1 $BF show --proc-mtd $T/pm_dupflag --dev-dir $D
run "--proc-mtd w/o --dev-dir" 2 $BF show --proc-mtd $PM
run "oneshot --write w/o --save-dir" 2 $BF oneshot-slot1 $FL --write
run "oneshot dry run" 0 $BF oneshot-slot1 $FL
check "  dry run left flags untouched" '[ "$(sha $D/mtd10)" = "$SHA_FLAG" ] && [ "$(sha $D/mtd11)" = "$SHA_FLAGBACK" ]'

# mismatched copies
printf '\001' | dd of=$D/mtd11 bs=1 seek=16 conv=notrunc status=none
run "show reports mismatch" 0 $BF show $FL
grep -q "DIFFER" $OUT && ok "  says DIFFER" || bad "  says DIFFER"
run "oneshot refuses mismatched copies" 1 $BF oneshot-slot1 $FL --write --save-dir $T/save_x
check "  no save dir created on refusal" '[ ! -e $T/save_x ]'
reset_flags
for spec in "0:1:w0 commit" "4:1:w1 next_active" "8:0:w2 image0_is_valid"; do
	off=${spec%%:*}; rest=${spec#*:}; val=${rest%%:*}; what=${rest#*:}
	for f in $D/mtd10 $D/mtd11; do printf "\\$(printf %03o $val)" | dd of=$f bs=1 seek=$off conv=notrunc status=none; done
	run "oneshot refuses $what=$val" 1 $BF oneshot-slot1 $FL --write --save-dir $T/save_x
	grep -q "precondition: .*$what" $OUT && ok "  explains $what" || bad "  explains $what"
	reset_flags
done

echo "=== bootflag: oneshot-slot1 success"
mkdir -p $T/save1
run "oneshot-slot1 --write" 0 $BF oneshot-slot1 $FL --write --save-dir $T/save1
BLK=$((0x20000))
check "  saved flag block == backup block 0"     "cmp -n $BLK $T/save1/flag.blk0.bin $BK/mtd10_flag.bin && [ \$(stat -c %s $T/save1/flag.blk0.bin) = $BLK ]"
check "  saved flagback block == backup block 0" "cmp -n $BLK $T/save1/flagback.blk0.bin $BK/mtd11_flagback.bin"
check "  sha256 of saves printed" "grep -q \"saved .*flag.blk0.bin sha256 \$(sha $T/save1/flag.blk0.bin)\" $OUT"
run "show after oneshot" 0 $BF show $FL
sed -n '1,40p' $OUT | sed 's/^/    | /' | grep -E 'w[0-5] |records'
check "  w0=0 w1=1 w2=1 w3=1 w4=0 (flag)" '[ "$(word $D/mtd10 0)$(word $D/mtd10 1)$(word $D/mtd10 2)$(word $D/mtd10 3)$(word $D/mtd10 4)" = 01110 ]'
check "  w0=0 w1=1 w2=1 w3=1 w4=0 (flagback)" '[ "$(word $D/mtd11 0)$(word $D/mtd11 1)$(word $D/mtd11 2)$(word $D/mtd11 3)$(word $D/mtd11 4)" = 01110 ]'
DIFF=$(cmp -l $D/mtd10 $BK/mtd10_flag.bin | awk '{print $1-1}' | tr '\n' ' ')
check "  only byte 0x4 differs from backup (got: $DIFF)" '[ "$DIFF" = "4 " ]'
check "  flagback differs only at byte 0x4" '[ "$(cmp -l $D/mtd11 $BK/mtd11_flagback.bin | awk "{print \$1-1}" | tr "\n" " ")" = "4 " ]'
grep -q "records (0x00-0x7b): MATCH" $OUT && ok "  copies still MATCH" || bad "  copies still MATCH"
run "second oneshot refused (already next_active=1)" 1 $BF oneshot-slot1 $FL --write --save-dir $T/save2

echo "=== bootflag: restore"
head -c 1000 $T/save1/flag.blk0.bin > $T/short.bin
head -c $BLK /dev/zero | tr '\0' '\377' > $T/allff.bin
run "restore wrong size refused" 1 $BF restore $T/short.bin $FL --write
run "restore all-FF block refused" 1 $BF restore $T/allff.bin $FL --write
cp $D/mtd10 $T/slot1rec.bin; truncate -s $BLK $T/slot1rec.bin   # current record: next_active=1
cp $D/mtd4 $T/mtd4.keep
head -c 4096 /dev/zero | dd of=$D/mtd4 bs=4096 count=1 conv=notrunc status=none
run "restore of slot-1 record refused when slot B invalid" 1 $BF restore $T/slot1rec.bin $FL --write
check "  flags unchanged by refused restore" '[ "$(word $D/mtd10 1)" = 1 ] && cmp -s $D/mtd10 $D/mtd11'
cp $T/mtd4.keep $D/mtd4; rm -f $T/mtd4.keep
run "restore dry run" 0 $BF restore $T/save1/flag.blk0.bin $FL
check "  dry run left flags modified-state" '[ "$(word $D/mtd10 1)" = 1 ]'
run "restore --write" 0 $BF restore $T/save1/flag.blk0.bin $FL --write
check "  flag sha256 == backup"     '[ "$(sha $D/mtd10)" = "$SHA_FLAG" ]'
check "  flagback sha256 == backup" '[ "$(sha $D/mtd11)" = "$SHA_FLAGBACK" ]'
run "restore again is a no-op" 0 $BF restore $T/save1/flag.blk0.bin $FL --write
grep -q "already holds" $OUT && ok "  says already holds" || bad "  says already holds"
run "oneshot refuses to overwrite existing saves" 1 $BF oneshot-slot1 $FL --write --save-dir $T/save1
check "  flags untouched" '[ "$(sha $D/mtd10)" = "$SHA_FLAG" ] && [ "$(sha $D/mtd11)" = "$SHA_FLAGBACK" ]'

echo "=== bootflag: verify failure handling"
mkdir -p $T/save3
run "flag verify fails -> flagback untouched" 3 $BF oneshot-slot1 $FL --write --save-dir $T/save3 --test-inject-corrupt flag
check "  flagback sha256 == backup" '[ "$(sha $D/mtd11)" = "$SHA_FLAGBACK" ]'
check "  flag was modified (corrupt)" '[ "$(sha $D/mtd10)" != "$SHA_FLAG" ]'
run "restore after failure" 0 $BF restore $T/save3/flag.blk0.bin $FL --write
check "  both back to backup" '[ "$(sha $D/mtd10)" = "$SHA_FLAG" ] && [ "$(sha $D/mtd11)" = "$SHA_FLAGBACK" ]'
mkdir -p $T/save4
run "flagback verify fails -> rc 3" 3 $BF oneshot-slot1 $FL --write --save-dir $T/save4 --test-inject-corrupt flagback
run "restore after flagback failure" 0 $BF restore $T/save4/flagback.blk0.bin $FL --write
check "  both back to backup" '[ "$(sha $D/mtd10)" = "$SHA_FLAG" ] && [ "$(sha $D/mtd11)" = "$SHA_FLAGBACK" ]'
echo "=== bootflag: commit / clear-fail-count"
# setw FILE WORD VALUE: poke one little-endian record word in a fake flag partition
setw() { python3 -I -c "import struct,sys; f=open(sys.argv[1],'r+b'); f.seek(4*int(sys.argv[2])); f.write(struct.pack('<I',int(sys.argv[3])))" "$1" "$2" "$3"; }
getw() { word "$1" "$2"; }
booted_b() {	# record as the bootloader leaves it after a one-shot boot of slot B
	reset_flags
	for f in $D/mtd10 $D/mtd11; do setw $f 0 0; setw $f 1 0; setw $f 3 1; setw $f 4 1; setw $f 5 1; done
}
$SW $D/mtd4 image1 $I/good.trx --proc-mtd $PM --write >/dev/null 2>&1
reset_flags
run "commit-slot1 refused while running slot A (w5=0)" 1 $BF commit-slot1 $FL --write --save-dir $T/sc0
grep -q "must run from a booted slot B" $OUT && ok "  message: w5" || bad "  message: w5"
booted_b
run "commit-slot1 --write w/o --save-dir" 2 $BF commit-slot1 $FL --write
setw $D/mtd11 4 3
run "commit-slot1 refused, records differ" 1 $BF commit-slot1 $FL --write --save-dir $T/sc1
booted_b
for f in $D/mtd10 $D/mtd11; do setw $f 2 0; done
run "commit-slot1 refused, stock A not valid" 1 $BF commit-slot1 $FL --write --save-dir $T/sc2
booted_b
cp $D/mtd4 $T/mtd4.good; head -c 4096 /dev/zero | tr '\0' '\377' | dd of=$D/mtd4 bs=4096 seek=1 count=1 conv=notrunc status=none
run "commit-slot1 refused, slot B corrupt" 1 $BF commit-slot1 $FL --write --save-dir $T/sc3
cp $T/mtd4.good $D/mtd4
run "commit-slot1 dry run" 0 $BF commit-slot1 $FL
check "  dry run: w0 still 0" '[ "$(getw $D/mtd10 0)" = 0 ]'
mkdir -p $T/sc4
run "commit-slot1 from booted B" 0 $BF commit-slot1 $FL --write --save-dir $T/sc4
check "  flag: commit=1 next=1 img1valid=1 fail=0 active=1" '[ "$(getw $D/mtd10 0)$(getw $D/mtd10 1)$(getw $D/mtd10 3)$(getw $D/mtd10 4)$(getw $D/mtd10 5)" = 11101 ]'
check "  flagback block == flag block" "cmp -n 131072 $D/mtd10 $D/mtd11 || cmp -n 124 $D/mtd10 $D/mtd11"
check "  bytes after the record unchanged" "cmp -s -i 124:124 -n $((131072 - 124)) $D/mtd10 $T/sc4/flag.blk0.bin"
for f in $D/mtd10 $D/mtd11; do setw $f 4 5; done
run "clear-fail-count dry run" 0 $BF clear-fail-count $FL
check "  dry run: w4 still 5" '[ "$(getw $D/mtd10 4)" = 5 ]'
run "clear-fail-count --save-dir refused" 2 $BF clear-fail-count $FL --write --save-dir $T/x
run "clear-fail-count" 0 $BF clear-fail-count $FL --write
check "  w4 0 in both, commit untouched" '[ "$(getw $D/mtd10 4)$(getw $D/mtd11 4)$(getw $D/mtd10 0)$(getw $D/mtd11 0)" = 0011 ]'
run "clear-fail-count when already 0" 0 $BF clear-fail-count $FL --write
grep -q "already 0" $OUT && ok "  message: already 0" || bad "  message: already 0"
for f in $D/mtd10 $D/mtd11; do setw $f 4 9; done
run "clear-fail-count refuses w4 > 8" 1 $BF clear-fail-count $FL --write
for f in $D/mtd10 $D/mtd11; do setw $f 4 2; done
mkdir -p $T/sc5
run "commit-slot0 (back to stock)" 0 $BF commit-slot0 $FL --write --save-dir $T/sc5
check "  commit=0 next=0 fail=0, image1 still valid" '[ "$(getw $D/mtd10 0)$(getw $D/mtd10 1)$(getw $D/mtd10 4)$(getw $D/mtd10 3)" = 0001 ]'
booted_b; mkdir -p $T/sc6 $T/sc7 $T/sc8
run "trial-slot1 refused when not committed" 1 $BF trial-slot1 $FL --write --save-dir $T/sc6
$BF commit-slot1 $FL --write --save-dir $T/sc6 >/dev/null 2>&1
for f in $D/mtd10 $D/mtd11; do setw $f 4 3; done
run "trial-slot1 --write w/o --save-dir" 2 $BF trial-slot1 $FL --write
run "trial-slot1 from committed B" 0 $BF trial-slot1 $FL --write --save-dir $T/sc7
check "  commit=0 next=1 img0=1 img1=1 fail=0 active=1 (both)" '[ "$(getw $D/mtd10 0)$(getw $D/mtd10 1)$(getw $D/mtd10 2)$(getw $D/mtd10 3)$(getw $D/mtd10 4)$(getw $D/mtd10 5)" = 011101 ] && cmp -s -n 124 $D/mtd10 $D/mtd11'
run "trial-slot1 refused twice" 1 $BF trial-slot1 $FL --write --save-dir $T/sc8
run "commit-slot1 re-commits after a trial" 0 $BF commit-slot1 $FL --write --save-dir $T/sc8
check "  commit=1 next=1" '[ "$(getw $D/mtd10 0)$(getw $D/mtd10 1)" = 11 ]'
reset_flags

echo "=== bootflag: mark-slot0-valid (slot A valid bit clear, as some units ship)"
invalid_a() { reset_flags; for f in $D/mtd10 $D/mtd11; do setw $f 2 0; done; }
invalid_a
cp $D/mtd10 $T/v0.before
run "mark-slot0-valid --write w/o --save-dir" 2 $BF mark-slot0-valid $FL --write
run "mark-slot0-valid dry run" 0 $BF mark-slot0-valid $FL
grep -q "slot A check: linux mtd2 HDR2 .* OK" $OUT && ok "  checks slot A (linux) first" || bad "  checks slot A (linux) first"
check "  dry run: w2 still 0" '[ "$(getw $D/mtd10 2)$(getw $D/mtd11 2)" = 00 ]'
cp $D/mtd2 $T/mtd2.keep; chmod 644 $D/mtd2
printf 'X' | dd of=$D/mtd2 bs=1 seek=$((0x100000)) conv=notrunc status=none
run "refused: slot A corrupt (CRC)" 1 $BF mark-slot0-valid $FL --write --save-dir $T/v0x
grep -q "slot A is incomplete or corrupt" $OUT && ok "  message: slot A CRC" || bad "  message: slot A CRC"
check "  no save dir, w2 still 0" '[ ! -e $T/v0x ] && [ "$(getw $D/mtd10 2)$(getw $D/mtd11 2)" = 00 ]'
cp $T/mtd2.keep $D/mtd2; chmod 444 $D/mtd2; rm -f $T/mtd2.keep
setw $D/mtd11 4 3
run "refused: records differ" 1 $BF mark-slot0-valid $FL --write --save-dir $T/v0x
invalid_a
mkdir -p $T/v0a
run "mark-slot0-valid --write" 0 $BF mark-slot0-valid $FL --write --save-dir $T/v0a
check "  w2 = 1 in both copies" '[ "$(getw $D/mtd10 2)$(getw $D/mtd11 2)" = 11 ]'
check "  saved block == the block before" "cmp -s $T/v0a/flag.blk0.bin <(head -c 131072 $T/v0.before)"
check "  only byte 0x8 changed (flag)" '[ "$(cmp -l $D/mtd10 $T/v0.before | awk "{print \$1-1}" | tr "\n" " ")" = "8 " ]'
check "  flagback record == flag record" 'cmp -s -n 124 $D/mtd10 $D/mtd11'
run "mark-slot0-valid when already 1" 0 $BF mark-slot0-valid $FL --write --save-dir $T/v0b
grep -q "already 1" $OUT && ok "  message: already 1" || bad "  message: already 1"
check "  no save on a no-op" '[ ! -e $T/v0b ]'
# stock running from slot B names slot A "image0" (and slot B "linux")
sed -e 's/"linux"$/"image0"/' -e 's/"rootfs"$/"linux"/' "$PM" > $T/pm_stock_b
invalid_a
run "slot A found as image0 (stock in slot B)" 0 $BF mark-slot0-valid --proc-mtd $T/pm_stock_b --dev-dir $D
grep -q "slot A check: image0 mtd2" $OUT && ok "  checks image0" || bad "  checks image0"
reset_flags

echo "=== kernelwrite (sysupgrade kernel region)"
KW=$HERE/build/host/kernelwrite
SU=$TOP/openwrt/bin/targets/econet/en7528/openwrt-econet-en7528-nokia_g-2425g-squashfs-sysupgrade.bin
REF=$TOP/images/g2425g-slotb-test-bootram.trx	# compose-slot.py output of the same build
FAC=${SU%-sysupgrade.bin}-factory.bin
# prefer composing the reference from the factory.bin of the same build
# (its HDR2 part is the sysupgrade kernel), so a stale images/ copy cannot
# make the comparison fail
if [ -f "$SU" ] && [ -f "$FAC" ] && \
   tar xOf "$SU" sysupgrade-nokia_g-2425g/kernel 2>/dev/null | cmp -s - <(head -c "$(tar xOf "$SU" sysupgrade-nokia_g-2425g/kernel | wc -c)" "$FAC") && \
   python3 -I "$TOP/tools/compose-slot.py" "$FAC" "$BK/mtd2_linux.bin" "$T/img/ref-slotb.trx" >/dev/null 2>&1; then
	REF=$T/img/ref-slotb.trx
fi
if [ -f "$SU" ] && [ -f "$REF" ]; then
	KD=$T/devK; mkdir -p $KD
	{ cat "$PM"; printf 'mtd15: 01b00000 00020000 "ubi"\n'; } > $T/pm_owrt
	KF="--proc-mtd $T/pm_owrt --dev-dir $KD"
	tar xOf "$SU" sysupgrade-nokia_g-2425g/kernel > $I/owrt-kernel.hdr2
	install -m 444 "$BK/mtd2_linux.bin" $KD/mtd2
	# image1 as it is now on the box: old kernel + UBI at 7 MiB, rest erased
	newslot() { python3 -I -c "
import sys; r=open(sys.argv[1],'rb').read(); r=r+b'\xff'*(0x2200000-len(r))
r=b'OLD!'*(0x400000//4)+r[0x400000:]; open(sys.argv[2],'wb').write(r)" "$REF" $KD/mtd4; }
	newslot
	run "kernelwrite dry run" 0 $KW $I/owrt-kernel.hdr2 $KF
	check "  dry run left image1 untouched" '[ "$(head -c 4 $KD/mtd4)" = "OLD!" ]'
	run "kernelwrite" 0 $KW $I/owrt-kernel.hdr2 $KF --write
	check "  kernel region == compose-slot.py output" "cmp -n $((0x700000)) $KD/mtd4 $REF"
	check "  UBI and everything after 7 MiB unchanged" "cmp -s -i $((0x700000)):$((0x700000)) $KD/mtd4 <(python3 -I -c \"
import sys; r=open(sys.argv[1],'rb').read(); sys.stdout.buffer.write(r+b'\xff'*(0x2200000-len(r)))\" $REF)"
	cp $D/mtd10 $D/mtd11 $KD/
	run "bootflag's slot-B check accepts the result" 0 $BF oneshot-slot1 $KF
	grep -q "slot B check: .* OK" $OUT && ok "  slot B check OK" || bad "  slot B check OK"
	newslot; run "--write with injected corruption -> VERIFY FAILED" 3 $KW $I/owrt-kernel.hdr2 $KF --write --test-inject-corrupt
	grep -q "VERIFY FAILED" $OUT && ok "  message: VERIFY FAILED" || bad "  message: VERIFY FAILED"
	newslot; python3 -I -c "import sys; f=open(sys.argv[1],'r+b'); f.seek(0x700000); f.write(b'\xff'*4)" $KD/mtd4
	run "refuse: no UBI at 7 MiB" 1 $KW $I/owrt-kernel.hdr2 $KF --write
	check "  refused write left image1 untouched" '[ "$(head -c 4 $KD/mtd4)" = "OLD!" ]'
	newslot
	run "refuse: fake bad block" 1 $KW $I/owrt-kernel.hdr2 $KF --write --fake-bad-block 0x60000
	cp $I/owrt-kernel.hdr2 $I/k-badcrc; printf 'X' | dd of=$I/k-badcrc bs=1 seek=$((0x2000)) conv=notrunc status=none
	run "refuse: kernel CRC" 1 $KW $I/k-badcrc $KF --write
	head -c $(( $(stat -c %s $I/owrt-kernel.hdr2) - 100 )) $I/owrt-kernel.hdr2 > $I/k-short
	run "refuse: truncated kernel" 1 $KW $I/k-short $KF --write
	run "refuse: composed slot image as input (has trailer)" 1 $KW $REF $KF --write
	cp $KD/mtd2 $T/mtd2.k; chmod 644 $T/mtd2.k; printf 'X' | dd of=$T/mtd2.k bs=1 seek=$((0x100000)) conv=notrunc status=none
	mkdir -p $T/devK2; cp $T/mtd2.k $T/devK2/mtd2; cp $KD/mtd4 $T/devK2/mtd4
	run "refuse: slot A CRC bad" 1 $KW $I/owrt-kernel.hdr2 --proc-mtd $T/pm_owrt --dev-dir $T/devK2 --write
	sed '/"ubi"/d' $T/pm_owrt > $T/pm_noubi
	run "refuse: no ubi partition" 1 $KW $I/owrt-kernel.hdr2 --proc-mtd $T/pm_noubi --dev-dir $KD --write
	run "test hook without file mode" 2 $KW $I/owrt-kernel.hdr2 --test-inject-corrupt
else
	echo "SKIP kernelwrite: no built sysupgrade.bin / composed reference image"
fi

# slotcompose (synthetic fixtures; also runs standalone in CI)
FLASHTEST_SOURCED=1
. "$HERE/test-compose.sh"

check "backups/ unchanged (SHA256SUMS)" "(cd $BK && sha256sum --quiet -c SHA256SUMS)"

echo
echo "RESULT: $PASS passed, $FAIL failed  (logs: $T/log)"
[ "$FAIL" = 0 ]
