# Sourced: the stock firmware's own UBI partitions that we use too, as they
# are. Used by /usr/sbin/g2425g-logs ("log") and /usr/sbin/g2425g-apps ("data").
#
# stock_volume <partition> <volume>: prints the UBI device (ubiN) with stock's
# volume on it, attached if it wasn't. Fails, and prints the reason, when the
# unit has no such partition or something else is on it. Never formats: only on
# blank flash the volume is made, with stock's name, as stock does.
#
# Tests set STOCK_PROC_MTD and STOCK_SYS.

ubi_of() {
	local d

	for d in "${STOCK_SYS:-/sys/class}"/ubi/ubi*; do
		[ "$(cat "$d/mtd_num" 2>/dev/null)" = "$1" ] && { echo "${d##*/}"; return 0; }
	done
	return 1
}

stock_volume() {
	local sys=${STOCK_SYS:-/sys/class} mtd dev v

	mtd=$(sed -n "s/^mtd\([0-9]*\): .* \"$1\"\$/\1/p" "${STOCK_PROC_MTD:-/proc/mtd}" | head -n 1)
	[ -n "$mtd" ] || { echo "no $1 partition"; return 1; }
	# MTD_WRITEABLE
	[ $(($(cat "$sys/mtd/mtd$mtd/flags" 2>/dev/null || echo 0) & 0x400)) -ne 0 ] ||
		{ echo "the $1 partition is read-only"; return 1; }
	dev=$(ubi_of "$mtd") || {
		ubiattach -m "$mtd" >/dev/null 2>&1
		dev=$(ubi_of "$mtd") || { echo "the $1 partition can't be attached"; return 1; }
	}
	for v in "$sys"/ubi/"${dev}"_*; do
		[ "$(cat "$v/name" 2>/dev/null)" = "$2" ] && { echo "$dev"; return 0; }
	done
	# blank flash only: with any other volume there, it isn't ours to change
	[ "$(cat "$sys/ubi/$dev/volumes_count" 2>/dev/null)" = 0 ] &&
		ubimkvol "/dev/$dev" -N "$2" -m >/dev/null 2>&1 && { echo "$dev"; return 0; }
	echo "no volume $2 on the $1 partition"
	return 1
}
