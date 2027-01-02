# G-2425G factory WiFi EEPROMs (issue #28). Sourced by
# /lib/preinit/82_g2425g_wifi_cal; host test: tools/test/wifi-cal/test.sh.
#
# Both radios read their EEPROM from the "wifi-cal" partition (nvmem cells in
# the device tree, openwrt-patches 0052). wifical_apply fills it from preinit,
# before the radio drivers load, taking each radio's EEPROM from:
#   1. its extfs item (2 = MT7603, 2.4 GHz; 6 = MT7663, 5 GHz) when the item's
#      size, md5 and chip ID check out;
#   2. else the stock config UBI's file of the same data, attached and mounted
#      read-only (size and chip ID checked). Some stock builds (Airtel) leave
#      extfs empty; without an EEPROM the 5 GHz radio sends at 3 dBm.
# extfs and config are only read. "wifi-cal" is the last erase block of the
# running slot's kernel region (openwrt-patches/0090 puts it there): a sysupgrade erases it (g2425g-kernelwrite rewrites the
# whole region and refuses a kernel that reaches it) and the next boot writes
# it again. The block is written only when its content would change.
#
# Block layout: a text header at 0 (WIFICAL_MAGIC, "md5 <md5 of the rest>",
# then "<band> <source>" per radio), padded with 0xff to WIFICAL_DATA; each
# EEPROM at its cell offset, padded with 0xff to the cell size; 0xff after.
#
# Test hooks (host only): WIFICAL_DEV names a directory of regular files that
# stand in for /dev/mtdN, WIFICAL_PROC_MTD and WIFICAL_SYS a fake /proc/mtd and
# /sys/class/mtd, WIFICAL_CONFIG_DIR the mounted config volume. With
# WIFICAL_DEV set nothing is attached, mounted or written to flash.

# The facts. The device tree (openwrt-patches 0052) and tools/flash/common.h
# must agree with them: ci/ssot.d/hw-wifi.sh compares.
WIFICAL_PART=wifi-cal
WIFICAL_SIZE=0x20000        # the partition: one erase block
WIFICAL_SLOT_OFF=0x6e0000   # its offset in the slot: UBI_OFF - ERASE_BLK
WIFICAL_DATA=0x1000         # the header ends, the EEPROM cells begin
WIFICAL_MAGIC='G2425G-WIFICAL 1'
# band, nvmem cell offset and size, extfs item header, file in the config
# volume, file size, chip ID (the first two bytes). An extfs item is a
# little-endian size, the file's md5 in hex, and the file at +0x44.
WIFICAL_ITEMS='
2g 0x1000 0x400 0xa0000 RT30xxEEPROM.bin 512 9275
5g 0x2000 0x4da8 0xe0000 bin_ac/RT30xxEEPROM.bin 1536 6376
'
WIFICAL_EXTFS_DATA=0x44

wifical_log() {
	echo "wifi-cal: $*" >&2
	[ -n "${WIFICAL_DEV:-}" ] || echo "wifi-cal: $*" >/dev/kmsg 2>/dev/null
	return 0
}

# the index N of the one mtdN called NAME
wifical_mtd() {
	local n
	n=$(sed -n "s/^mtd\([0-9][0-9]*\): [0-9a-f]* [0-9a-f]* \"$1\"\$/\1/p" \
		"${WIFICAL_PROC_MTD:-/proc/mtd}")
	case $n in ''|*[!0-9]*) return 1 ;; esac
	echo "$n"
}

# a /proc/mtd column (2 size, 3 erasesize) of mtdN, as a number
wifical_mtd_col() {
	local v
	v=$(awk -v d="mtd$1:" -v c="$2" '$1 == d { print $c }' \
		"${WIFICAL_PROC_MTD:-/proc/mtd}")
	[ -n "$v" ] && echo $((0x$v))
}

wifical_dev() { echo "${WIFICAL_DEV:-/dev}/mtd$1"; }

# N bytes of 0xff
wifical_ff() {
	[ "$1" -gt 0 ] || return 0
	tr '\000' '\377' </dev/zero | head -c "$1"
}

# hex of N bytes of FILE from OFFSET, in file order
wifical_hex() {
	hexdump -v -s "$2" -n "$3" -e '1/1 "%02x"' "$1"
}

wifical_size() { wc -c <"$1" | tr -d ' '; }

wifical_md5() { md5sum "$1" | cut -d ' ' -f 1; }

# 4 bytes in file order (hex) as a little-endian number
wifical_le32() {
	local b
	b=$(echo "$1" | sed -n 's/^\(..\)\(..\)\(..\)\(..\)$/\4\3\2\1/p')
	[ -n "$b" ] && echo $((0x$b))
}

# wifical_from_extfs HDR FSIZE CHIP OUT: extfs item at HDR into OUT
wifical_from_extfs() {
	local x=$W/item size md5
	dd if="$EXTFS" bs=4096 skip=$(($1 / 4096)) count=$(( (WIFICAL_EXTFS_DATA + $2 + 4095) / 4096 )) \
		2>/dev/null >"$x" || return 1
	size=$(wifical_le32 "$(wifical_hex "$x" 0 4)") || return 1
	[ "$size" = "$2" ] || return 1
	md5=$(tail -c +5 "$x" | head -c 32)
	tail -c +$((WIFICAL_EXTFS_DATA + 1)) "$x" | head -c "$2" >"$4"
	[ "$(wifical_size "$4")" = "$2" ] &&
		[ "$(wifical_md5 "$4")" = "$md5" ] &&
		[ "$(wifical_hex "$4" 0 2)" = "$3" ]
}

# wifical_from_config FILE FSIZE CHIP OUT
wifical_from_config() {
	local f=$CFG/$1
	[ -n "$CFG" ] && [ -f "$f" ] || return 1
	[ "$(wifical_size "$f")" = "$2" ] || return 1
	[ "$(wifical_hex "$f" 0 2)" = "$3" ] || return 1
	cat "$f" >"$4"
}

# mount the stock config volume read-only at $W/cfg; sets CFG
wifical_config_open() {
	local idx out
	CFG=
	if [ -n "${WIFICAL_DEV:-}" ]; then
		[ -n "${WIFICAL_CONFIG_DIR:-}" ] && CFG=$WIFICAL_CONFIG_DIR
		return 0
	fi
	idx=$(wifical_mtd config) || return 1
	out=$(ubiattach -m "$idx" 2>&1) || { wifical_log "config UBI: $out"; return 1; }
	UBINUM=$(echo "$out" | sed -n 's/^UBI device number \([0-9][0-9]*\),.*/\1/p')
	[ -n "$UBINUM" ] || return 1
	mkdir -p "$W/cfg"
	if mount -t ubifs -o ro "ubi${UBINUM}_0" "$W/cfg" 2>/dev/null; then
		CFG=$W/cfg
	else
		wifical_log "config UBI: cannot mount volume 0"
	fi
}

wifical_config_close() {
	[ -n "${WIFICAL_DEV:-}" ] && return 0
	[ -n "$CFG" ] && umount "$CFG" 2>/dev/null
	[ -n "${UBINUM:-}" ] && ubidetach -d "$UBINUM" >/dev/null 2>&1
	CFG= UBINUM=
	return 0
}

# the block as it should be, into $W/new; the sources go to $W/src
wifical_compose() {
	local band cell csize hdr file fsize chip pos=$((WIFICAL_DATA))
	local body=$W/body
	: >"$body"
	: >"$W/src"
	# extfs first; the config volume only if a radio still has nothing
	echo "$WIFICAL_ITEMS" | while read -r band cell csize hdr file fsize chip; do
		[ -n "$band" ] || continue
		wifical_from_extfs "$hdr" "$fsize" "$chip" "$W/$band" && echo "$band extfs" >>"$W/src"
	done
	echo "$WIFICAL_ITEMS" | while read -r band cell csize hdr file fsize chip; do
		[ -n "$band" ] || continue
		grep -q "^$band " "$W/src" || : >"$W/need-cfg"
	done
	if [ -e "$W/need-cfg" ]; then
		wifical_config_open
		echo "$WIFICAL_ITEMS" | while read -r band cell csize hdr file fsize chip; do
			[ -n "$band" ] || continue
			grep -q "^$band " "$W/src" && continue
			if wifical_from_config "$file" "$fsize" "$chip" "$W/$band"; then
				echo "$band config" >>"$W/src"
			else
				rm -f "$W/$band"
				echo "$band none" >>"$W/src"
			fi
		done
		wifical_config_close
	fi
	echo "$WIFICAL_ITEMS" | while read -r band cell csize hdr file fsize chip; do
		[ -n "$band" ] || continue
		wifical_ff $((cell - pos))
		if [ -s "$W/$band" ]; then
			cat "$W/$band"
			wifical_ff $((csize - fsize))
		else
			wifical_ff $((csize))
		fi
		pos=$((cell + csize))
		echo "$pos" >"$W/pos"
	done >"$body"
	pos=$(cat "$W/pos")
	wifical_ff $((WIFICAL_SIZE - pos)) >>"$body"
	{
		echo "$WIFICAL_MAGIC"
		echo "md5 $(wifical_md5 "$body")"
		echo "$WIFICAL_ITEMS" | while read -r band _; do
			[ -n "$band" ] || continue
			grep "^$band " "$W/src"
		done
	} >"$W/head"
	wifical_ff $((WIFICAL_DATA - $(wifical_size "$W/head"))) >>"$W/head"
	cat "$W/head" "$body" >"$W/new"
}

# the block on flash holds a full set: magic, md5 of the data, no radio
# without an EEPROM (a missing source is looked for again on every boot)
wifical_current_ok() {
	local cur=$1 md5
	[ "$(head -n 1 "$cur")" = "$WIFICAL_MAGIC" ] || return 1
	md5=$(tail -c +$((WIFICAL_DATA + 1)) "$cur" | md5sum | cut -d ' ' -f 1)
	[ "$(sed -n 2p "$cur")" = "md5 $md5" ] || return 1
	! head -c $((WIFICAL_DATA)) "$cur" | tr -d '\377' | grep -q ' none$'
}

# where the EEPROM of BAND (2g, 5g) in the block came from: extfs, config or none.
# Fails where there is no such block (another router, or not written yet)
wifical_source() {
	local part head
	part=$(wifical_mtd "$WIFICAL_PART") || return 1
	head=$(head -c $((WIFICAL_DATA)) "$(wifical_dev "$part")" | tr -d '\377')
	[ "$(echo "$head" | head -n 1)" = "$WIFICAL_MAGIC" ] || return 1
	echo "$head" | sed -n "s/^$1 //p" | grep .
}

# the slot (A: "linux", B: "image1") that wifi-cal lies in
wifical_slot() {
	local p n part sys=${WIFICAL_SYS:-/sys/class/mtd}
	part=$(cat "$sys/mtd$1/offset" 2>/dev/null) || return 1
	for p in image1 linux; do
		n=$(wifical_mtd $p) || return 1
		[ $((part - $(cat "$sys/mtd$n/offset" 2>/dev/null || echo 0))) = $((WIFICAL_SLOT_OFF)) ] &&
			{ echo "$n"; return 0; }
	done
	wifical_log "partition $WIFICAL_PART is not at a slot + $WIFICAL_SLOT_OFF"
	return 1
}

# the slot still holds a kernel that ends before wifi-cal, and wifi-cal is where
# and what this file expects
wifical_layout_ok() {
	local img=$1 part=$2 h total
	[ "$(wifical_mtd_col "$part" 2)" = $((WIFICAL_SIZE)) ] &&
		[ "$(wifical_mtd_col "$part" 3)" = $((WIFICAL_SIZE)) ] || {
		wifical_log "partition $WIFICAL_PART is not one erase block"
		return 1
	}
	h=$(wifical_hex "$(wifical_dev "$img")" 0 12)
	[ "${h%????????????????}" = 48445232 ] || {
		wifical_log "the slot holds no HDR2 kernel"
		return 1
	}
	total=$(wifical_le32 "${h#????????????????}") &&
		[ "$total" -le $((WIFICAL_SLOT_OFF)) ] || {
		wifical_log "the kernel ($total bytes) reaches $WIFICAL_PART"
		return 1
	}
}

wifical_write() {
	local part=$1 dev
	dev=$(wifical_dev "$part")
	if [ -n "${WIFICAL_DEV:-}" ]; then
		cat "$W/new" >"$dev"
	else
		mtd -q write "$W/new" "$WIFICAL_PART" 2>/dev/null
	fi
	dd if="$dev" bs=$((WIFICAL_SIZE)) count=1 2>/dev/null | cmp -s - "$W/new"
}

# fill wifi-cal if needed. 0: it holds what it should (or nothing to do)
wifical_apply() {
	local img part ext rc=0
	part=$(wifical_mtd "$WIFICAL_PART") && ext=$(wifical_mtd extfs) || {
		wifical_log "no $WIFICAL_PART or extfs partition"
		return 1
	}
	img=$(wifical_slot "$part") || return 1
	wifical_layout_ok "$img" "$part" || return 1
	W=$(mktemp -d "${TMPDIR:-/tmp}/wifi-cal.XXXXXX") || return 1
	EXTFS=$(wifical_dev "$ext") CFG= UBINUM=
	dd if="$(wifical_dev "$part")" bs=$((WIFICAL_SIZE)) count=1 2>/dev/null >"$W/cur"
	if wifical_current_ok "$W/cur"; then
		rm -rf "$W"
		return 0
	fi
	wifical_compose
	if ! grep -q ' extfs$\| config$' "$W/src"; then
		wifical_log "no factory EEPROM in extfs or config; the radios use their defaults"
		rc=1
	elif cmp -s "$W/new" "$W/cur"; then
		:
	elif wifical_write "$part"; then
		wifical_log "written: $(sed -n '3,$p' "$W/head" | tr -d '\377' | tr '\n' ' ')"
	else
		wifical_log "write to $WIFICAL_PART failed"
		rc=1
	fi
	rm -rf "$W"
	return $rc
}
