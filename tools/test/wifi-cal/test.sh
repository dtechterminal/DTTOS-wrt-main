#!/bin/sh
# Host test for configs/files/lib/g2425g/wifi-cal.sh (issue #28): the factory
# WiFi EEPROMs go into the "wifi-cal" block from extfs when its items check
# out, else from the stock config volume; the block is written only when it
# would change, and never when the layout is not the expected one.
# Runs on regular files standing in for the MTD partitions (synthetic
# EEPROMs, no real calibration data), never on a router.
#   tools/test/wifi-cal/test.sh
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
LIB=$TOP/configs/files/lib/g2425g/wifi-cal.sh
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-wifi-cal.XXXXXX")
[ -n "${KEEP:-}" ] || trap 'rm -rf "$T"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

ff() { [ "$1" -gt 0 ] && tr '\000' '\377' </dev/zero | head -c "$1"; return 0; }
md5() { md5sum "$1" | cut -d ' ' -f 1; }
# bytes LEN at OFF of FILE
cut_at() { tail -c +$(($2 + 1)) "$1" | head -c $(($3)); }

# synthetic EEPROMs: the chip ID, then random bytes
mkeep() { # OUT CHIP(4 hex) SIZE
	printf "\\$(printf %03o $((0x${2%??})))\\$(printf %03o $((0x${2#??})))" >"$1"
	head -c $(($3 - 2)) /dev/urandom >>"$1"
}
mkeep "$T/e2g" 9275 512
mkeep "$T/e5g" 6376 1536
mkeep "$T/bad5g" 1234 1536

IMG1=36175872             # image1 offset (any value; only the difference counts)
PART=$((IMG1 + 0x6e0000))

# a fresh set of fake partitions: linux (mtd2, slot A), image1 (mtd3) with a kernel of TOTAL bytes,
# extfs (mtd8) blank, wifi-cal (mtd15) blank
reset() {
	total=${1:-0x400000}
	rm -rf "$T/dev" "$T/sys" "$T/cfg"
	mkdir -p "$T/dev" "$T/sys/mtd2" "$T/sys/mtd3" "$T/sys/mtd15" "$T/cfg/bin_ac"
	cat >"$T/proc_mtd" <<-'EOF'
	dev:    size   erasesize  name
	mtd2: 02200000 00020000 "linux"
	mtd3: 02200000 00020000 "image1"
	mtd4: 01b00000 00020000 "ubi"
	mtd6: 00800000 00020000 "config"
	mtd8: 00600000 00020000 "extfs"
	mtd15: 00020000 00020000 "wifi-cal"
	EOF
	t=$(printf %08x $((total)))
	{ printf 'HDR2\030\001\000\000'
	  printf "\\$(printf %03o 0x${t#??????})\\$(printf %03o 0x$(echo $t | cut -c5-6))\\$(printf %03o 0x$(echo $t | cut -c3-4))\\$(printf %03o 0x${t%??????})"
	  ff 4084; } >"$T/dev/mtd3"
	ff $((0x100000)) >"$T/dev/mtd8"
	ff $((0x20000)) >"$T/dev/mtd15"
	echo $((IMG1 - 0x2200000)) >"$T/sys/mtd2/offset"
	echo "$IMG1" >"$T/sys/mtd3/offset"
	echo "$PART" >"$T/sys/mtd15/offset"
}

# put FILE into extfs as an item at HDR (size, md5, file at +0x44)
extfs_item() { # HDR FILE [MD5]
	s=$(printf %08x "$(wc -c <"$2")")
	m=${3:-$(md5 "$2")}
	{ printf "\\$(printf %03o 0x${s#??????})\\$(printf %03o 0x$(echo $s | cut -c5-6))\\000\\000"
	  printf '%s' "$m"; printf '\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000'
	  cat "$2"; } >"$T/item"
	dd if="$T/item" of="$T/dev/mtd8" bs=1 seek=$(($1)) conv=notrunc 2>/dev/null
}

run() {
	( WIFICAL_DEV=$T/dev WIFICAL_PROC_MTD=$T/proc_mtd WIFICAL_SYS=$T/sys \
	  WIFICAL_CONFIG_DIR=${CONFIG_DIR-$T/cfg} TMPDIR=$T
	  export WIFICAL_DEV WIFICAL_PROC_MTD WIFICAL_SYS WIFICAL_CONFIG_DIR TMPDIR
	  . "$LIB"; wifical_apply ) 2>"$T/log"
}
B=$T/dev/mtd15
blank() { [ "$(md5 "$B")" = "$(ff $((0x20000)) | md5sum | cut -d ' ' -f 1)" ]; }
hdr() { head -c 4096 "$B" | tr -d '\377'; }
cell_is() { # OFF SIZE FILE: the cell holds FILE, then 0xff
	[ "$(cut_at "$B" $(($1)) "$(wc -c <"$3")" | md5sum | cut -d ' ' -f 1)" = "$(md5 "$3")" ] &&
		[ "$(cut_at "$B" $(($1 + $(wc -c <"$3"))) $(($2 - $(wc -c <"$3"))) | md5sum | cut -d ' ' -f 1)" = \
		  "$(ff $(($2 - $(wc -c <"$3"))) | md5sum | cut -d ' ' -f 1)" ]
}
md5_ok() {
	[ "$(hdr | sed -n 2p)" = "md5 $(tail -c +4097 "$B" | md5sum | cut -d ' ' -f 1)" ]
}

# 1. extfs holds both items (most units)
reset; extfs_item 0xa0000 "$T/e2g"; extfs_item 0xe0000 "$T/e5g"
run; rc=$?
check "extfs: exit 0" '[ $rc = 0 ]'
check "extfs: header" '[ "$(hdr | sed -n 1p)" = "G2425G-WIFICAL 1" ] && [ "$(hdr | sed -n 3,4p | tr "\n" " ")" = "2g extfs 5g extfs " ]'
check "extfs: md5 of the data" 'md5_ok'
check "extfs: 2.4 GHz cell at 0x1000" 'cell_is 0x1000 0x400 "$T/e2g"'
check "extfs: 5 GHz cell at 0x2000" 'cell_is 0x2000 0x4da8 "$T/e5g"'
check "extfs: 0xff between and after" '[ "$(cut_at "$B" 0x1400 0xc00 | tr -d "\377" | wc -c)" = 0 ] && [ "$(cut_at "$B" $((0x2000 + 0x4da8)) $((0x20000 - 0x2000 - 0x4da8)) | tr -d "\377" | wc -c)" = 0 ]'
check "extfs: block is 128 KiB" '[ "$(wc -c <"$B")" = 131072 ]'
check "extfs: logged" 'grep -q "written: 2g extfs 5g extfs" "$T/log"'
sum=$(md5 "$B")
run; rc=$?
check "second boot: nothing written" '[ $rc = 0 ] && [ "$(md5 "$B")" = "$sum" ] && ! grep -q written "$T/log"'

# 2. extfs empty (Airtel stock): the config volume
reset; cp "$T/e2g" "$T/cfg/RT30xxEEPROM.bin"; cp "$T/e5g" "$T/cfg/bin_ac/RT30xxEEPROM.bin"
run; rc=$?
check "config: exit 0" '[ $rc = 0 ]'
check "config: sources" '[ "$(hdr | sed -n 3,4p | tr "\n" " ")" = "2g config 5g config " ]'
check "config: cells" 'cell_is 0x1000 0x400 "$T/e2g" && cell_is 0x2000 0x4da8 "$T/e5g" && md5_ok'
csum=$(tail -c +4097 "$B" | md5sum)

# 3. same EEPROMs from either source: the same block bytes for the cells
reset; extfs_item 0xa0000 "$T/e2g"; extfs_item 0xe0000 "$T/e5g"; run
check "extfs and config give the same data" '[ "$(tail -c +4097 "$B" | md5sum)" = "$csum" ]'

# 4. an extfs item with a wrong md5 is not used; the config copy is
reset; extfs_item 0xa0000 "$T/e2g"; extfs_item 0xe0000 "$T/e5g" 00000000000000000000000000000000
cp "$T/e5g" "$T/cfg/bin_ac/RT30xxEEPROM.bin"
run
check "bad md5: 2.4 from extfs, 5 from config" '[ "$(hdr | sed -n 3,4p | tr "\n" " ")" = "2g extfs 5g config " ] && cell_is 0x2000 0x4da8 "$T/e5g"'

# 5. a file with the wrong chip ID or size is not used
reset; extfs_item 0xa0000 "$T/e2g"; cp "$T/bad5g" "$T/cfg/bin_ac/RT30xxEEPROM.bin"
run; rc=$?
check "wrong chip ID: 5 GHz none, 2.4 written" '[ $rc = 0 ] && [ "$(hdr | sed -n 3,4p | tr "\n" " ")" = "2g extfs 5g none " ] && cell_is 0x1000 0x400 "$T/e2g"'
check "wrong chip ID: 5 GHz cell blank" '[ "$(cut_at "$B" 0x2000 0x4da8 | tr -d "\377" | wc -c)" = 0 ]'
head -c 1000 "$T/e5g" >"$T/cfg/bin_ac/RT30xxEEPROM.bin"
sum=$(md5 "$B"); run
check "short file: not used, block unchanged" '[ "$(md5 "$B")" = "$sum" ] && ! grep -q written "$T/log"'
# the missing radio is looked for again: a good file later is picked up
cp "$T/e5g" "$T/cfg/bin_ac/RT30xxEEPROM.bin"; run
check "retry: 5 GHz found on a later boot" '[ "$(hdr | sed -n 4p)" = "5g config" ] && cell_is 0x2000 0x4da8 "$T/e5g"'

# 6. nothing anywhere: exit 1, block untouched
reset; run; rc=$?
check "no source: exit 1, block blank" '[ $rc = 1 ] && blank && grep -q "no factory EEPROM" "$T/log"'
reset; CONFIG_DIR= run; rc=$?
check "config volume unreadable: exit 1, block blank" '[ $rc = 1 ] && blank'

# 7. a damaged block is written again
reset; extfs_item 0xa0000 "$T/e2g"; extfs_item 0xe0000 "$T/e5g"; run; good=$(md5 "$B")
# flip the byte (the fixture is random: writing a fixed value is a no-op
# once in 256 runs, and then nothing is rewritten)
v=$(dd if="$B" bs=1 skip=$((0x2100)) count=1 2>/dev/null | od -An -tu1 | tr -d ' ')
printf "\\$(printf %o $((255 - v)))" | dd of="$B" bs=1 seek=$((0x2100)) conv=notrunc 2>/dev/null
run
check "damaged data: rewritten" '[ "$(md5 "$B")" = "$good" ] && grep -q written "$T/log"'
printf 'X' | dd of="$B" bs=1 seek=0 conv=notrunc 2>/dev/null
run
check "damaged header: rewritten" '[ "$(md5 "$B")" = "$good" ]'

# 8. layout guards: nothing is written
reset 0x6e0001; extfs_item 0xa0000 "$T/e2g"; extfs_item 0xe0000 "$T/e5g"
run; rc=$?
check "kernel reaches the block: refused" '[ $rc = 1 ] && blank && grep -q "reaches wifi-cal" "$T/log"'
reset 0x6e0000; extfs_item 0xa0000 "$T/e2g"; extfs_item 0xe0000 "$T/e5g"
run; rc=$?
check "kernel ends at the block: allowed" '[ $rc = 0 ] && ! blank'
reset; extfs_item 0xa0000 "$T/e2g"; echo $((PART - 0x20000)) >"$T/sys/mtd15/offset"
run; rc=$?
check "partition elsewhere: refused" '[ $rc = 1 ] && blank && grep -q "not at a slot" "$T/log"'
reset; extfs_item 0xa0000 "$T/e2g"; sed -i 's/^mtd15: 00020000/mtd15: 00040000/' "$T/proc_mtd"
run; rc=$?
check "partition size: refused" '[ $rc = 1 ] && blank'
reset; extfs_item 0xa0000 "$T/e2g"; printf 'XXXX' | dd of="$T/dev/mtd3" conv=notrunc 2>/dev/null
run; rc=$?
check "no HDR2 kernel: refused" '[ $rc = 1 ] && blank'
# a start from slot A: wifi-cal lies in "linux"
reset; extfs_item 0xa0000 "$T/e2g"; extfs_item 0xe0000 "$T/e5g"
mv "$T/dev/mtd3" "$T/dev/mtd2"; printf 'XXXX' >"$T/dev/mtd3"; echo $((PART - 0x2200000)) >"$T/sys/mtd15/offset"
run; rc=$?
check "slot A runs: its own kernel is looked at" '[ $rc = 0 ] && ! blank'
reset; sed -i '/"wifi-cal"/d' "$T/proc_mtd"
run; rc=$?
check "older device tree (no wifi-cal): exit 1, quiet" '[ $rc = 1 ] && grep -q "no wifi-cal or extfs" "$T/log"'

# 9. the preinit hook never fails the boot
check "preinit hook: returns 0 without the library" '(
	boot_hook_add() { :; }
	. "$TOP/configs/files/lib/preinit/82_g2425g_wifi_cal"
	sed "s|/lib/g2425g/wifi-cal.sh|$T/none.sh|g" "$TOP/configs/files/lib/preinit/82_g2425g_wifi_cal" >"$T/hook"
	. "$T/hook"; g2425g_wifi_cal )'

echo "wifi-cal: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
