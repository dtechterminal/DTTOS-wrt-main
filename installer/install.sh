#!/bin/sh
# install.sh - install OpenWrt on a Nokia G-2425G from its STOCK firmware.
#
# Run it as root on the stock firmware's shell (busybox 1.16 ash):
#
#   sh install.sh [-y] [--base-url URL] [--bundle DIR] [--work DIR] [--allow-67]
#
#   -y              do not ask before writing slot B and before rebooting
#   --allow-67      install on a G-2425G-A of issue #67 (untested; see below)
#   --base-url URL  download the release files from URL (e.g. the PC that
#                   runs install-from-pc.sh) instead of GitHub
#   --bundle DIR    take the release files from DIR, no download
#   --work DIR      scratch directory (default /tmp/g2425g)
#
# What it does:
#   1. checks that this is a stock G-2425G-A running from slot A: the exact
#      /proc/mtd layout, the SoC, the model in the RI partition, the boot
#      flags, and enough free RAM for /tmp;
#   2. downloads the release files and checks each one against the SHA-256
#      pinned in this script (this script itself is pinned by the one-line
#      command that downloads it);
#   3. checks slot A (stock) and builds the slot-B image in /tmp with
#      slotcompose. The stock "bootram" loader that slot B needs is copied
#      from YOUR slot A; it is Nokia code and is never shipped;
#   4. writes slot B (mtd4 "image1") with slotwrite, a dry run first, then
#      for real, verified by reading it back;
#   5. arms ONE trial boot of slot B (bootflag oneshot-slot1), after saving
#      the old boot flag blocks, and prints them so you can keep a copy;
#   6. reboots into OpenWrt.
#
# Stock running from slot B (after an ISP firmware update /proc/mtd shows
# mtd2 "image0" and mtd3 "linux"): OpenWrt goes into slot B, so the box must
# first run the stock firmware in slot A. After checking that slot A holds a
# valid stock image, the installer offers to make slot A the default again
# (bootflag commit-slot0, the old flag blocks saved and printed) and restart;
# run it again after the restart.
#
# G-2425G-A units with 14 flash partitions (no mtd14 "data") and 24-byte
# boot flags whose valid words read 0x01000000 (issue #67) get the normal
# install above only with --allow-67 (or G2425G_ALLOW_67=1 in the
# environment), while that path is untested on such a unit: the flash
# partitions up to mtd13 are the same, so the same partitions are written,
# and bootflag writes the valid words back in the box's own encoding.
# Without it the installer downloads only slotcompose and bootflag, prints
# read-only diagnostics (/proc/mtd, "bootflag show", the slot A check and
# the dry run of the flag change it would make), says what --allow-67
# would do, and stops. Nothing is written. A box with the 15-partition
# layout whose boot flags use the 0x01000000 encoding needs --allow-67 too.
#
# G-2425G-A units with 41.5 MiB firmware slots and no image_oflt (issue #72,
# hardware 3TN00562DBAA) get an OpenWrt image of their own (FACTORY_415M),
# picked by the flash layout. The tools take that image only on that layout,
# and no other image there. The steps are the same.
#
# Slot A (stock), the bootloader and the calibration partitions (ri, bosa,
# romfile) are never written. Until you choose "Keep OpenWrt" in the web UI,
# any restart, or 15 minutes without that, brings the stock firmware back.
#
# Test mode (host tests only, never on a box): G2425G_TEST=1 plus
# G2425G_PROC_MTD, G2425G_DEV, G2425G_CPUINFO, G2425G_REBOOT and optional
# G2425G_ROOT, G2425G_MEMINFO, G2425G_CURL, G2425G_FREE_KB; the tools then
# work on regular files standing in for the partitions.

set -u
umask 022

# ---- pinned by ci/build.sh when a release is made ----------------------
RELEASE='@RELEASE@'
# the Cortex (web UI) version in it, read by the updater on the router
CORTEX='@CORTEX@'
BASE_URL='@BASE_URL@'
FACTORY='@FACTORY@'
SIZE_factory='@SIZE_factory@'
PIN_slotcompose='@SHA256_slotcompose@'
PIN_slotwrite='@SHA256_slotwrite@'
PIN_bootflag='@SHA256_bootflag@'
PIN_factory='@SHA256_factory@'
# the image for 41.5 MiB slots (issue #72)
FACTORY_415M='@FACTORY_415M@'
SIZE_factory_415m='@SIZE_factory_415m@'
PIN_factory_415m='@SHA256_factory_415m@'
# ------------------------------------------------------------------------

UBI_AT=0x700000	# fallback; the release's slotcompose --print-layout wins
# "valid" in w2/w3 as G-2425G-A units of issue #67 store it (bytes 00 00 00
# 01); tools/flash/bootflag.c VALID_BE, checked by ci/ssot.d/release.sh
VALID_BE=16777216
YES=0
ALLOW67=0
[ "${G2425G_ALLOW_67:-}" = 1 ] && ALLOW67=1
BUNDLE=
WORK=/tmp/g2425g
WROTE=0

say()  { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die() {
	printf '\nERROR: %s\n' "$*" >&2
	if [ "$WROTE" = 0 ]; then
		printf 'Nothing was written to flash. The stock firmware is unchanged.\n' >&2
	else
		printf 'Slot B may be partly written, but the boot flags were NOT changed:\n' >&2
		printf 'the box keeps starting the stock firmware. It is safe to run the installer again.\n' >&2
	fi
	exit 1
}

usage() {
	sed -n '4,13p' "$0" 2>/dev/null | sed 's/^# \{0,1\}//'
	exit 2
}

while [ $# -gt 0 ]; do
	case "$1" in
	-y|--yes) YES=1 ;;
	--allow-67) ALLOW67=1 ;;
	--base-url) [ $# -ge 2 ] || usage; BASE_URL=$2; shift ;;
	--bundle) [ $# -ge 2 ] || usage; BUNDLE=$2; shift ;;
	--work) [ $# -ge 2 ] || usage; WORK=$2; shift ;;
	-h|--help) usage ;;
	*) say "unknown option: $1"; usage ;;
	esac
	shift
done

if [ "${G2425G_TEST:-}" = 1 ]; then
	TEST=1
	PROC_MTD=${G2425G_PROC_MTD:?}
	DEV=${G2425G_DEV:?}
	CPUINFO=${G2425G_CPUINFO:?}
	REBOOT=${G2425G_REBOOT:?}
	ROOT=${G2425G_ROOT:-/nonexistent}
	MEMINFO=${G2425G_MEMINFO:-/proc/meminfo}
	CURL=${G2425G_CURL:-curl}
	FREE_KB=${G2425G_FREE_KB:-}
	TFLAGS="--proc-mtd $PROC_MTD"
	BFLAGS="--proc-mtd $PROC_MTD --dev-dir $DEV"
else
	TEST=0
	PROC_MTD=/proc/mtd DEV=/dev CPUINFO=/proc/cpuinfo REBOOT=reboot ROOT=
	MEMINFO=/proc/meminfo CURL=curl FREE_KB='' TFLAGS='' BFLAGS=''
fi

case "$RELEASE$FACTORY$SIZE_factory$PIN_slotcompose$PIN_slotwrite$PIN_bootflag$PIN_factory$FACTORY_415M$SIZE_factory_415m$PIN_factory_415m" in
*@*) die "this is the unreleased template of install.sh. Download install.sh from a release (see README)." ;;
esac

ask() {	# ask QUESTION -> 0 for yes, 1 for no (or end of input)
	local a
	[ "$YES" = 1 ] && return 0
	# An empty line asks again: a line pasted from a Windows clipboard ends in
	# CR LF, the terminal turns that into two line breaks, and the spare one
	# would otherwise answer the first question before anyone sees it.
	while :; do
		printf '\n%s [y/n] ' "$1"
		read -r a || return 1
		a=$(printf '%s' "$a" | tr -d '\r ')
		case "$a" in
		y|Y|yes|YES|Yes) return 0 ;;
		n|N|no|NO|No) return 1 ;;
		'') ;;
		*) printf 'Please answer y or n.' ;;
		esac
	done
}

sha256_of() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1; }

pin_of() {
	case "$1" in
	slotcompose) say "$PIN_slotcompose" ;;
	slotwrite) say "$PIN_slotwrite" ;;
	bootflag) say "$PIN_bootflag" ;;
	"$FACTORY") say "$PIN_factory" ;;
	*) say none ;;
	esac
}

say "OpenWrt installer for the Nokia G-2425G, release $RELEASE"
[ "$TEST" = 1 ] && say "*** TEST MODE: fake partitions, no real flash ***"

# ---- 1. preflight --------------------------------------------------------
step "Checking this box"

uid=$(id -u 2>/dev/null)
if [ "$TEST" = 0 ] && [ -n "$uid" ] && [ "$uid" != 0 ]; then
	die "run this as root (you are uid $uid)."
fi

if [ -e "$ROOT/etc/openwrt_release" ] || grep -q '"ubi"$' "$PROC_MTD" 2>/dev/null; then
	die "this box already runs OpenWrt. Update it with sysupgrade or the web UI (README: Updating); this installer only runs on the stock firmware."
fi

grep -q 'EN7528' "$CPUINFO" 2>/dev/null ||
	die "this is not an EcoNet EN7528 board ($CPUINFO has no EN7528)."

# exact stock G-2425G-A layout; only the nested rootfs size depends on the
# stock firmware version. Stock names the slot it runs from "linux" (with
# its "rootfs" right after it) and the other one "image1" or "image0".
EXPECT='mtd0: 00040000 00020000 "bootloader"
mtd1: 00040000 00020000 "romfile"
mtd2: 02200000 00020000 "linux"
mtd3: ROOTFS 00020000 "rootfs"
mtd4: 02200000 00020000 "image1"
mtd5: 00f00000 00020000 "image_oflt"
mtd6: 00800000 00020000 "config"
mtd7: 00c00000 00020000 "log"
mtd8: 00600000 00020000 "extfs"
mtd9: 00040000 00020000 "bosa"
mtd10: 00040000 00020000 "flag"
mtd11: 00040000 00020000 "flagback"
mtd12: 00040000 00020000 "ri"
mtd13: 00040000 00020000 "riback"
mtd14: 06e00000 00020000 "data"'
# the same flash while stock runs from slot B
EXPECT_B=$(printf '%s\n' "$EXPECT" | sed \
	-e 's/^mtd2: 02200000 00020000 "linux"$/mtd2: 02200000 00020000 "image0"/' \
	-e 's/^mtd3: ROOTFS 00020000 "rootfs"$/mtd3: 02200000 00020000 "linux"/' \
	-e 's/^mtd4: 02200000 00020000 "image1"$/mtd4: ROOTFS 00020000 "rootfs"/')
# The same flash without mtd14 "data" (issue #67): recognised, not supported yet
EXPECT14=$(printf '%s\n' "$EXPECT" | sed '/^mtd14: /d')
EXPECT14_B=$(printf '%s\n' "$EXPECT_B" | sed '/^mtd14: /d')
# Issue #72: no image_oflt, its 15 MiB split between the two slots
# (tools/flash/common.h SLOT_SIZE_415M); config and everything after it at
# the same flash offsets as above. Recognised, not supported yet.
EXPECT72='mtd0: 00040000 00020000 "bootloader"
mtd1: 00040000 00020000 "romfile"
mtd2: 02980000 00020000 "linux"
mtd3: ROOTFS 00020000 "rootfs"
mtd4: 02980000 00020000 "image1"
mtd5: 00800000 00020000 "config"
mtd6: 00c00000 00020000 "log"
mtd7: 00600000 00020000 "extfs"
mtd8: 00040000 00020000 "bosa"
mtd9: 00040000 00020000 "flag"
mtd10: 00040000 00020000 "flagback"
mtd11: 00040000 00020000 "ri"
mtd12: 00040000 00020000 "riback"
mtd13: 06e00000 00020000 "data"'
EXPECT72_B=$(printf '%s\n' "$EXPECT72" | sed \
	-e 's/^mtd2: 02980000 00020000 "linux"$/mtd2: 02980000 00020000 "image0"/' \
	-e 's/^mtd3: ROOTFS 00020000 "rootfs"$/mtd3: 02980000 00020000 "linux"/' \
	-e 's/^mtd4: 02980000 00020000 "image1"$/mtd4: ROOTFS 00020000 "rootfs"/')
# VARIANT: empty for the 15-partition layout, else the issue number of
# another recognised layout. READONLY=1: read-only diagnostics, then stop
# (issue #72 always; issue #67 without --allow-67).
VARIANT=
SLOT=0x2200000 FLAG_N=10 RI_N=12
[ -r "$PROC_MTD" ] || die "cannot read $PROC_MTD."
have=$(grep '^mtd' "$PROC_MTD" | sed 's/^\(mtd[34]: \)[0-9a-f]\{8\}\( 00020000 "rootfs"\)$/\1ROOTFS\2/')
if [ "$have" = "$EXPECT" ]; then
	RUNNING=A
	rootfs=$(sed -n 's/^mtd3: \([0-9a-f]\{8\}\) 00020000 "rootfs"$/\1/p' "$PROC_MTD")
elif [ "$have" = "$EXPECT_B" ]; then
	RUNNING=B
	rootfs=$(sed -n 's/^mtd4: \([0-9a-f]\{8\}\) 00020000 "rootfs"$/\1/p' "$PROC_MTD")
elif [ "$have" = "$EXPECT14" ]; then
	RUNNING=A VARIANT=67
	rootfs=$(sed -n 's/^mtd3: \([0-9a-f]\{8\}\) 00020000 "rootfs"$/\1/p' "$PROC_MTD")
elif [ "$have" = "$EXPECT14_B" ]; then
	RUNNING=B VARIANT=67
	rootfs=$(sed -n 's/^mtd4: \([0-9a-f]\{8\}\) 00020000 "rootfs"$/\1/p' "$PROC_MTD")
elif [ "$have" = "$EXPECT72" ]; then
	RUNNING=A VARIANT=72 SLOT=0x2980000 FLAG_N=9 RI_N=11
	rootfs=$(sed -n 's/^mtd3: \([0-9a-f]\{8\}\) 00020000 "rootfs"$/\1/p' "$PROC_MTD")
elif [ "$have" = "$EXPECT72_B" ]; then
	RUNNING=B VARIANT=72 SLOT=0x2980000 FLAG_N=9 RI_N=11
	rootfs=$(sed -n 's/^mtd4: \([0-9a-f]\{8\}\) 00020000 "rootfs"$/\1/p' "$PROC_MTD")
else
	say "This box's $PROC_MTD:"
	cat "$PROC_MTD"
	die "the flash layout is not the stock G-2425G-A layout this installer knows. Refusing to touch it."
fi
[ -n "$rootfs" ] || die "cannot read the stock rootfs size from $PROC_MTD."
rootfs_dec=$(printf '%d' "0x$rootfs")
if [ "$rootfs_dec" -le 0 ] || [ "$rootfs_dec" -ge $((SLOT)) ]; then
	die "unexpected stock rootfs size 0x$rootfs."
fi
READONLY=0
if [ "$VARIANT" = 72 ]; then
	FACTORY=$FACTORY_415M SIZE_factory=$SIZE_factory_415m PIN_factory=$PIN_factory_415m
	# lets the tools write on that layout, with that image only
	TFLAGS="$TFLAGS --415m" BFLAGS="$BFLAGS --415m"
fi
[ "$VARIANT" = 67 ] && [ "$ALLOW67" != 1 ] && READONLY=1
if [ "$VARIANT" = 67 ]; then
	say "flash layout: G-2425G-A with 14 partitions (no mtd14 \"data\"), running from slot $RUNNING"
	if [ "$ALLOW67" = 1 ]; then
		say "--allow-67: installing on this G-2425G-A is untested (issue #67). The steps"
		say "below are the normal install; mtd0-mtd13 are where they are on the"
		say "15-partition layout, and nothing beyond them is written."
	fi
elif [ "$VARIANT" = 72 ]; then
	say "flash layout: G-2425G-A with 41.5 MiB slots and no image_oflt (14 partitions), running from slot $RUNNING"
	say "NOTE: OpenWrt has run on one router with this layout (issue #72), and it"
	say "had NO FIBRE INTERNET there: its optics chip is not supported yet. The stock"
	say "firmware in slot A is not touched. To stay with it, do not click Keep"
	say "OpenWrt: the box goes back by itself."
elif [ "$RUNNING" = A ]; then
	say "flash layout: stock G-2425G-A (15 partitions, slot A = mtd2 \"linux\", slot B = mtd4 \"image1\")"
else
	say "flash layout: stock G-2425G-A running from slot B (slot A = mtd2 \"image0\", slot B = mtd3 \"linux\")"
fi

# Something mounted over a flash node, such as /dev/null bound over
# /dev/mtd4 to keep the ISP from rewriting slot B while stock runs, would
# swallow or block the write (slotwrite refuses it). Undo it first.
if [ "$TEST" != 1 ] && [ "$READONLY" = 0 ]; then
	for _ in 1 2 3; do
		for m in $(sed -n 's|^[^ ]* \(/dev/mtd[a-z]*[0-9]*\) .*|\1|p' /proc/mounts); do
			umount "$m" 2>/dev/null && say "removed a mount over $m"
		done
	done
	grep -q ' /dev/mtd' /proc/mounts && die "something is still mounted over /dev/mtd*; unmount it, then run this again."
fi

for n in 2 3 4 $FLAG_N $((FLAG_N + 1)) $RI_N; do
	if [ "$TEST" = 1 ]; then
		[ -f "$DEV/mtd$n" ] || die "$DEV/mtd$n missing."
	else
		[ -c "$DEV/mtd$n" ] || die "$DEV/mtd$n is not a character device."
	fi
done

model=$(dd if="$DEV/mtd$RI_N" bs=1 skip=48 count=8 2>/dev/null)
[ "$model" = "G-2425G-" ] ||
	die "the RI partition says this is not a G-2425G (model field \"$model\")."
say "model: Nokia G-2425G (RI), SoC EN7528"

mkdir -p "$WORK" || die "cannot create $WORK."
cd "$WORK" || die "cannot enter $WORK."

# free space for the factory image and the slot-B image, in RAM-backed /tmp
need_kb=$(( (SIZE_factory / 1024) * 2 + 6144 ))
if [ -z "$BUNDLE" ] && [ -f "$WORK/$FACTORY" ]; then
	need_kb=$(( need_kb - SIZE_factory / 1024 ))
fi
[ -n "$BUNDLE" ] && need_kb=$(( need_kb - SIZE_factory / 1024 ))
[ "$RUNNING" = B ] && need_kb=2048	# the tools only: no image is written
[ "$READONLY" = 1 ] && need_kb=2048	# diagnostics: two tools
if [ -n "$FREE_KB" ]; then
	free_kb=$FREE_KB
else
	# shellcheck disable=SC2046
	set -- $(df -k "$WORK" 2>/dev/null | tail -n +2)
	free_kb=${4:-0}
fi
case "$free_kb" in ''|*[!0-9]*) free_kb=0 ;; esac
avail_kb=$(sed -n 's/^MemAvailable: *\([0-9]*\) kB$/\1/p' "$MEMINFO" 2>/dev/null)
if [ -z "$avail_kb" ]; then
	mf=$(sed -n 's/^MemFree: *\([0-9]*\) kB$/\1/p' "$MEMINFO" 2>/dev/null)
	mc=$(sed -n 's/^Cached: *\([0-9]*\) kB$/\1/p' "$MEMINFO" 2>/dev/null)
	avail_kb=$(( ${mf:-0} + ${mc:-0} ))
fi
say "space: $free_kb KiB free in $WORK, $avail_kb KiB RAM available, need $need_kb KiB"
[ "$free_kb" -ge "$need_kb" ] ||
	die "not enough free space in $WORK ($free_kb KiB, need $need_kb KiB). Reboot the box to clear /tmp, or pass --work DIR."
[ "$avail_kb" -ge $(( need_kb + 16384 )) ] ||
	die "not enough free RAM ($avail_kb KiB, need $(( need_kb + 16384 )) KiB). Reboot the box and run the installer straight away."

# ---- 2. release files ------------------------------------------------------
step "Getting the release files"

fetch() {	# fetch NAME -> $WORK/NAME, verified
	local name=$1 pin got url
	pin=$(pin_of "$name")
	if [ -n "$BUNDLE" ]; then
		[ -f "$BUNDLE/$name" ] || die "$BUNDLE/$name is missing."
		if [ "$BUNDLE/$name" != "$WORK/$name" ]; then
			{ cp "$BUNDLE/$name" "$WORK/$name.part" && mv "$WORK/$name.part" "$WORK/$name"; } ||
				die "cannot copy $name into $WORK."
		fi
	elif [ -f "$WORK/$name" ] && [ "$(sha256_of "$WORK/$name")" = "$pin" ]; then
		say "$name: already here"
		return 0
	else
		url="${BASE_URL%/}/$name"
		say "$name: downloading $url"
		rm -f "$WORK/$name" "$WORK/$name.part"
		# The stock curl has no CA certificates (-k); the pinned SHA-256
		# below is what makes the download trustworthy.
		if ! $CURL -kfsSL --retry 3 --connect-timeout 20 -o "$WORK/$name.part" "$url"; then
			case "$url" in
			http://*) wget -q -O "$WORK/$name.part" "$url" ||
				die "download of $url failed." ;;
			*) die "download of $url failed. No internet on the stock firmware? Use the offline method: run install-from-pc.sh on a PC (README)." ;;
			esac
		fi
		mv "$WORK/$name.part" "$WORK/$name"
	fi
	got=$(sha256_of "$WORK/$name")
	if [ "$got" != "$pin" ]; then
		rm -f "$WORK/$name"
		die "$name: SHA-256 mismatch (got $got, expected $pin). The file is corrupt or not from this release."
	fi
	say "$name: SHA-256 OK"
}

files='slotcompose slotwrite bootflag'
[ "$RUNNING" = A ] && files="$files $FACTORY"
[ "$READONLY" = 1 ] && files='slotcompose bootflag'
for f in $files; do
	fetch "$f"
done

# ---- issue #67: a recognised layout, read-only diagnostics, stop ---
if [ "$READONLY" = 1 ]; then
	chmod 755 "$WORK/bootflag" "$WORK/slotcompose"
	BF=$WORK/bootflag
	step "Read-only diagnostics for this G-2425G-A variant"
	say "Nothing below writes to flash: bootflag show reads the boot flags and"
	say "the bootflag command without --write is a dry run. Do not run bootflag"
	say "with --write yourself: the installer saves and prints the flag blocks first."
	say ""
	say "--- $PROC_MTD"
	cat "$PROC_MTD"
	say ""
	say "--- bootflag show"
	"$BF" show $BFLAGS 2>&1
	say "(exit code $?)"
	say ""
	say "--- slotcompose --check-stock $DEV/mtd2 (slot A, read-only)"
	"$WORK/slotcompose" --check-stock "$DEV/mtd2" $TFLAGS 2>&1
	say "(exit code $?)"
	if [ "$RUNNING" = B ]; then
		dry=commit-slot0
	else
		dry=oneshot-slot1
	fi
	say ""
	say "--- bootflag $dry (dry run)"
	"$BF" $dry $BFLAGS 2>&1
	say "(exit code $?)"
	say ""
	say "With --allow-67 the installer would run the normal install, which is"
	say "untested on this G-2425G-A:"
	if [ "$RUNNING" = B ]; then
		say "  change   the boot flags: slot A becomes the default (bootflag commit-slot0)"
		say "  then     restart into the stock firmware in slot A"
		say "  then     (you run it again from slot A) write OpenWrt to slot B"
		say "           (mtd4 \"image1\"), verified by read-back, and arm ONE trial boot"
		say "           of slot B (bootflag oneshot-slot1)"
	else
		say "  write    OpenWrt to slot B (mtd4 \"image1\"), verified by read-back"
		say "  then     arm ONE trial boot of slot B (bootflag oneshot-slot1)"
	fi
	say "  keep     the boot flags' 0x01000000 encoding, and their erased bytes 0x18-0x7b"
	say "  never    slot A (stock), the bootloader, ri/bosa/romfile, or flash past mtd13"
	die "this G-2425G-A has 14 flash partitions (no mtd14 \"data\"), and installing on it is untested (issue #67 on the project's GitHub page). To install anyway, run the installer again with --allow-67 (see the install guide)."
fi
chmod 755 "$WORK/slotcompose" "$WORK/slotwrite" "$WORK/bootflag"
SC=$WORK/slotcompose SW=$WORK/slotwrite BF=$WORK/bootflag

# slot geometry from the verified slotcompose (tools/flash/common.h); an
# older binary without --print-layout keeps the literal above
ubi=$("$SC" --print-layout 2>/dev/null | sed -n 's/^UBI_AT=\(0x[0-9a-f]\{1,8\}\) .*/\1/p')
[ -n "$ubi" ] && UBI_AT=$ubi

flag_report() {	# flag_report SAVEDIR: print the saved flag blocks
	step "Your original boot flag blocks"
	say "They were saved to $1 (RAM: gone after the reboot)."
	say "Keep this text somewhere safe. It is the exact flag block from before the"
	say "install, gzip-compressed and base64-encoded (uuencode -m format):"
	emit() {	# emit FILE.bin -> uuencoded gzip
		local f=$1 n
		n=$(basename "$f").gz
		gzip -c "$f" > "$f.gz" || return 1
		say ""
		say "sha256 of $(basename "$f"): $(sha256_of "$f")"
		if which uuencode >/dev/null 2>&1; then
			uuencode -m "$f.gz" "$n"
		else
			say "begin-base64 644 $n"
			base64 "$f.gz"
			say "===="
		fi
	}
	emit "$1/flag.blk0.bin"
	if [ "$(sha256_of "$1/flag.blk0.bin")" = "$(sha256_of "$1/flagback.blk0.bin")" ]; then
		say "(flagback.blk0.bin is identical)"
	else
		emit "$1/flagback.blk0.bin"
	fi
	say ""
	say "To get the block back: paste the lines from begin-base64 to ==== into"
	say "'uudecode' (stock firmware, macOS) or into: sed '1d;\$d' | base64 -d > flag.blk0.bin.gz"
	say "(Linux), then gunzip it. 'bootflag restore flag.blk0.bin --write' puts it back."
}

# ---- boot flags: stock, from slot A, nothing armed -----------------------
step "Checking the boot flags"
flags=$("$BF" show $BFLAGS 2>&1) || { say "$flags"; die "cannot read the boot flags."; }
wv() { say "$flags" | sed -n "s/^  w$1 [a-z0-9_]* *= *\([0-9]*\) (.*/\1/p" | head -n 1; }
w0=$(wv 0) w1=$(wv 1) w2=$(wv 2) w3=$(wv 3) w5=$(wv 5)
# Slot A's valid bit (w2). Some units come with it clear although slot A
# holds a working stock image: the bootloader does not read the bit, but
# bootflag keeps slot A as the fallback only while it is set. Such a unit
# gets the bit set (bootflag mark-slot0-valid, which first proves slot A
# holds a complete image), the original flag block saved first.
FIX_A=0
valid_a_or_die() {
	[ "$w2" = 1 ] || [ "$w2" = "$VALID_BE" ] && return 0
	[ "$w2" = 0 ] || die "slot A's valid flag reads $w2 (expected 0 or 1, or $VALID_BE on issue #67 units). Refusing."
	FIX_A=1
	say "Slot A is not marked valid in the boot flags (image0_is_valid=0)."
	say "Some units come like that although slot A holds working stock firmware;"
	say "the installer checks slot A and then marks it valid (only that flag)."
}
# mark_a_valid SAVEDIR: set the bit if needed; prints the directory that
# holds the ORIGINAL flag blocks (SAVEDIR/orig after a change, else SAVEDIR)
mark_a_valid() {
	if [ "$FIX_A" != 1 ]; then
		echo "$1"
		return 0
	fi
	mkdir -p "$1/orig" || { say "cannot create $1/orig." >&2; return 1; }
	if ! "$BF" mark-slot0-valid --write --save-dir "$1/orig" $BFLAGS >&2; then
		flag_fail "$1/orig"
	fi
	echo "$1/orig"
}
# flag_fail ORIGDIR: a flag write failed
flag_fail() {
	printf '\nERROR: writing the boot flags failed (see above).\n' >&2
	printf 'The original flag blocks are in %s. Restore them with:\n' "$1" >&2
	printf '  %s restore %s/flag.blk0.bin --write%s\n' "$BF" "$1" "$([ "$VARIANT" = 72 ] && echo ' --415m')" >&2
	exit 1
}
say "flag record: commit=$w0 next_active=$w1 image0_is_valid=$w2 active=$w5"
say "$flags" | grep -q 'records (0x00-0x7b): MATCH' ||
	die "the flag and flagback records differ. Fix that first (README: Recovery)."
if [ "$w2" = "$VALID_BE" ] || [ "$w3" = "$VALID_BE" ]; then
	say "flag format: w2/w3 hold 0x01000000 (issue #67); bootflag writes them back that way"
	[ "$ALLOW67" = 1 ] ||
		die "this box's boot flags use the 0x01000000 encoding of issue #67, and installing on such a box is untested. Post the output above in issue #67 on the project's GitHub page, or run the installer again with --allow-67 to install anyway."
fi
if [ "$RUNNING" = B ]; then
	[ "$w5" = 1 ] || die "/proc/mtd says stock runs from slot B, but the boot flags say slot A is running (active=$w5). Refusing."
	valid_a_or_die
	step "Checking slot A (the stock firmware the box would switch to)"
	"$SC" --check-stock "$DEV/mtd2" $TFLAGS ||
		die "slot A does not hold a valid stock image (see above), so the box cannot switch to it."
	if [ "$FIX_A" = 1 ]; then
		"$BF" mark-slot0-valid $BFLAGS >/dev/null 2>&1 || {
			"$BF" mark-slot0-valid $BFLAGS
			die "bootflag refuses to mark slot A valid (see above)."
		}
	else
		"$BF" commit-slot0 $BFLAGS >/dev/null 2>&1 || {
			"$BF" commit-slot0 $BFLAGS
			die "bootflag refuses to make slot A the default (see above)."
		}
	fi
	say ""
	say "The stock firmware runs from slot B (an ISP firmware update put it there)."
	say "OpenWrt installs into slot B, so the box must first run the stock firmware"
	say "in slot A, which may be an older version. The installer can:"
	[ "$FIX_A" = 1 ] &&
		say "  change   the boot flags: mark slot A valid (bootflag mark-slot0-valid)"
	say "  change   the boot flags: slot A becomes the default (bootflag commit-slot0)"
	say "  then     restart into the stock firmware in slot A"
	say "  never    write either slot, the bootloader or ri/bosa/romfile"
	say "After the restart, run the same install command again."
	say ""
	say "Unplug the fibre cable first and leave it out until OpenWrt runs: on a live"
	say "fibre the ISP can write its firmware into slot B again and switch to it."
	if [ "$YES" = 0 ] && [ ! -t 0 ] && [ "$TEST" = 0 ]; then
		die "no terminal to ask on. Run it from an interactive shell or pass -y."
	fi
	ask "Make slot A the default and restart?" || die "stopped at your request."
	trap '' INT HUP TERM
	SAVE=$WORK/flag-save-$(date +%Y%m%d-%H%M%S 2>/dev/null || echo now)
	mkdir -p "$SAVE" || die "cannot create $SAVE."
	ORIG=$(mark_a_valid "$SAVE") || exit 1
	if ! "$BF" commit-slot0 --write --save-dir "$SAVE" $BFLAGS; then
		flag_fail "$ORIG"
	fi
	trap - INT HUP TERM
	flag_report "$ORIG"
	step "Slot A is the default"
	say "After the restart (about 2 minutes) the stock firmware in slot A runs."
	say "Log in to its root shell again and run the same install command."
	if ask "Restart now?"; then
		sync
		say "Restarting..."
		$REBOOT
	else
		say "Restart the box yourself (reboot), then run the installer again."
	fi
	exit 0
fi
[ "$w5" = 0 ] || die "the bootloader says slot B is running (active=$w5), but /proc/mtd names slot A \"linux\". Refusing."
[ "$w0" = 0 ] || die "slot B is already the default (commit=$w0). Is OpenWrt installed? Use sysupgrade instead."
[ "$w1" = 0 ] || die "a trial boot of slot B is already armed (next_active=$w1). Reboot to try it, or restore the saved flag block (README)."
valid_a_or_die

# ---- 3. slot A and the slot-B image --------------------------------------
step "Checking slot A (the stock firmware) and building the slot-B image"
"$SC" --check-stock "$DEV/mtd2" $TFLAGS ||
	die "slot A does not hold a valid stock image (see above)."
if [ "$FIX_A" = 1 ]; then
	"$BF" mark-slot0-valid $BFLAGS >/dev/null 2>&1 || {
		"$BF" mark-slot0-valid $BFLAGS
		die "bootflag refuses to mark slot A valid (see above)."
	}
fi
rm -f "$WORK/slotb.bin"
"$SC" "$WORK/$FACTORY" "$DEV/mtd2" "$WORK/slotb.bin" $TFLAGS ||
	die "slotcompose could not build the slot-B image (see above)."
[ -n "$BUNDLE" ] || rm -f "$WORK/$FACTORY"	# frees RAM; the slot-B image has it all

# ---- 4. slot B -------------------------------------------------------------
step "Slot B: dry run"
# active=0 here (checked above): the box booted slot A ("linux"), so a slot B
# that is a byte-identical factory/ISP clone is still a safe target.
"$SW" "$DEV/mtd4" image1 "$WORK/slotb.bin" --ubi-at $UBI_AT --running-slot linux $TFLAGS ||
	die "slotwrite refused the slot-B image or the partition (see above)."

say ""
say "Ready to install OpenWrt $RELEASE:"
say "  write    $WORK/slotb.bin -> $DEV/mtd4 \"image1\" (slot B), verified by read-back"
[ "$FIX_A" = 1 ] &&
	say "  then     mark slot A valid in the boot flags (bootflag mark-slot0-valid)"
say "  then     arm ONE trial boot of slot B (bootflag oneshot-slot1)"
say "  never    slot A (stock), the bootloader, ri/bosa/romfile"
if [ "$YES" = 0 ] && [ ! -t 0 ] && [ "$TEST" = 0 ]; then
	die "no terminal to ask on. Run it from an interactive shell or pass -y."
fi
ask "Write OpenWrt to slot B now?" || die "stopped at your request."

# from here on, ^C or a dropped SSH session must not cut a write short
trap '' INT HUP TERM
step "Slot B: writing (about a minute)"
WROTE=1
"$SW" "$DEV/mtd4" image1 "$WORK/slotb.bin" --ubi-at $UBI_AT --running-slot linux --write $TFLAGS ||
	die "slotwrite failed (see above)."

# ---- 5. boot flags -----------------------------------------------------------
step "Boot flags: arming one trial boot of slot B"
SAVE=$WORK/flag-save-$(date +%Y%m%d-%H%M%S 2>/dev/null || echo now)
mkdir -p "$SAVE" || die "cannot create $SAVE."
ORIG=$(mark_a_valid "$SAVE") || exit 1
"$BF" oneshot-slot1 $BFLAGS >/dev/null 2>&1 || {
	"$BF" oneshot-slot1 $BFLAGS
	die "bootflag refused the change (see above)."
}
if ! "$BF" oneshot-slot1 --write --save-dir "$SAVE" $BFLAGS; then
	flag_fail "$ORIG"
fi
trap - INT HUP TERM

flag_report "$ORIG"

# ---- 6. reboot -----------------------------------------------------------
step "Done"
say "Slot B holds OpenWrt $RELEASE and ONE trial boot of it is armed."
say ""
say "After the reboot (about 2 minutes):"
say "  - open https://192.168.1.254/ (self-signed certificate) and log in as"
say "    root with an empty password, then set a password;"
say "  - or use WiFi: the name starts with DTTOS-, the password is the serial"
say "    number on the label (4 letters and 8 digits or A-F, in capitals,"
say "    no spaces);"
say "  - click \"Keep OpenWrt\" on the dashboard (or Settings > Management >"
say "    Backup and Restart) to make OpenWrt the default;"
say "  - if you do nothing for 15 minutes, or the box restarts, it goes back"
say "    to the stock firmware by itself. Stock in slot A is unchanged."
say "  - until you set that password, ANY device on the LAN can log in as"
say "    root without one, over SSH (ssh root@192.168.1.254) and HTTPS"
say "    alike: set it right after the reboot."
if ask "Reboot into OpenWrt now?"; then
	sync
	say "Rebooting..."
	$REBOOT
else
	say "Not rebooting. The trial boot stays armed for the next restart; run 'reboot' when ready."
fi
exit 0
