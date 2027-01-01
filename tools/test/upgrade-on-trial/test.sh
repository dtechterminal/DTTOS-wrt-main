#!/bin/sh
# Host test of the sysupgrade check on a G-2425G whose slot B is not committed
# (openwrt-patches/0007, platform.sh g2425g_check_slot): an upgrade during a
# trial must be refused by the image check, before sysupgrade stops anything,
# and never in stage 2, where the refusal ends in the stock firmware.
#
#   tools/test/upgrade-on-trial/test.sh
#   PATCH=/path/to/0007-other.patch tools/test/upgrade-on-trial/test.sh
#
# Runs the real platform.sh (OpenWrt's file, base-platform.sh here, with our
# patch on it) with the real bootflag and kernelwrite on fake partitions
# (tools/flash/mkfixture.py). Only the paths, board_name and OpenWrt's nand_*
# functions are stand-ins. base-platform.sh is OpenWrt's (GPL-2.0-only); the
# test checks it against the blob the patch was made for, so after a base
# move that changes it, copy the new one.
# BUSYBOX=/path/to/busybox (or busybox in PATH) runs platform.sh with the
# router's kind of shell, else bash.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
FILE=target/linux/econet/base-files/lib/upgrade/platform.sh
PATCH=${PATCH:-$(grep -l "^+++ b/$FILE\$" "$TOP"/openwrt-patches/*.patch)}
export ASAN_OPTIONS=detect_leaks=0

BB=${BUSYBOX:-$(command -v busybox || true)}
if [ -n "$BB" ]; then SH="$BB sh"; else SH=bash; echo "note: no busybox, using bash"; fi

make -C "$TOP/tools/flash" host >/dev/null || { echo "build failed"; exit 1; }
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-uptrial.XXXXXX")
trap 'rm -rf "$T"' EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (got '$2', want '$3')"; fi; }
has() { case "$OUT" in *"$2"*) ok "$1" ;; *) bad "$1 (got '$OUT')" ;; esac; }

# ---- platform.sh as built, with its paths under $T/r ----------------------
mkdir -p "$T/tree/${FILE%/*}" "$T/r/usr/sbin" "$T/r/lib/g2425g" "$T/r/etc" "$T/r/tmp"
git init -q "$T/tree"
cp "$HERE/base-platform.sh" "$T/tree/$FILE"
for p in $PATCH; do
	want=$(sed -n "\|^diff --git a/$FILE |,/^---/s/^index \([0-9a-f]*\)\.\..*/\1/p" "$p")
	case "$(git hash-object "$T/tree/$FILE")" in
	"$want"*) ok "platform.sh is the one ${p##*/} was made for" ;;
	*) bad "platform.sh is not the one ${p##*/} was made for ($want)" ;;
	esac
	git -C "$T/tree" apply --include="$FILE" "$p" || { echo "$p does not apply"; exit 1; }
done
sed -e 's|/usr/sbin/g2425g-|@R@&|g' -e 's|/lib/g2425g/|@R@&|g' -e 's|/tmp/|@R@&|g' \
	-e 's| -e /etc/| -e @R@/etc/|g' -e "s|@R@|$T/r|g" "$T/tree/$FILE" > "$T/platform.sh"
cp "$TOP/configs/files/lib/g2425g/bootflag.sh" "$T/r/lib/g2425g/"
PENDING=$T/r/etc/g2425g-commit-pending	# left by sysupgrade for bootcount
GAVEUP=$T/r/tmp/g2425g-bootcount-gave-up	# written by bootcount

cat > "$T/run.sh" <<END
board_name() { echo nokia,g-2425g; }
nand_do_platform_check() { tar tf "\$2" | grep -qx "sysupgrade-\$1/CONTROL"; }
nand_do_upgrade() { echo "UBI written"; }
. "$T/platform.sh"
"\$@"
END

# ---- the router: slot A stock, slot B OpenWrt, and the new image -----------
MK="python3 -I $TOP/tools/flash/mkfixture.py"
D=$T/dev
$MK devset "$D" >/dev/null && $MK factory "$T/b.bin" >/dev/null && $MK factory "$T/new.bin" --seed 2 >/dev/null ||
	{ echo "fixture failed"; exit 1; }
echo 'mtd15: 01b00000 00020000 "ubi"' >> "$D/proc_mtd"
python3 -I - "$T" <<'END' || { echo "fixture failed"; exit 1; }
import io, struct, sys, tarfile
t = sys.argv[1]
b = open(t + "/b.bin", "rb").read()
open(t + "/dev/mtd4", "wb").write(b.ljust(0x2200000, b"\xff"))
new = open(t + "/new.bin", "rb").read()
kernel = new[:struct.unpack_from("<I", new, 8)[0]]
for name, k in (("image.bin", kernel), ("no-hdr2.bin", b"HDR3" + kernel[4:])):
    with tarfile.open(t + "/" + name, "w") as f:
        d = tarfile.TarInfo("sysupgrade-nokia_g-2425g/"); d.type = tarfile.DIRTYPE; f.addfile(d)
        for n, data in (("CONTROL", b"BOARD=nokia_g-2425g\n"), ("kernel", k), ("root", b"hsqs")):
            i = tarfile.TarInfo("sysupgrade-nokia_g-2425g/" + n); i.size = len(data); f.addfile(i, io.BytesIO(data))
END
for t in bootflag kernelwrite; do
	cat > "$T/r/usr/sbin/g2425g-$t" <<END
#!/bin/sh
exec "$TOP/tools/flash/build/host/$t" "\$@" --proc-mtd "$D/proc_mtd" --dev-dir "$D"
END
	chmod 755 "$T/r/usr/sbin/g2425g-$t"
done
BF=$T/r/usr/sbin/g2425g-bootflag

# rec W0 .. W5 [W0 .. W5]: the flag record, and flagback's when it differs
rec() {
	python3 -I - "$D" "$@" <<'END'
import struct, sys
d, w = sys.argv[1], [int(x, 0) for x in sys.argv[2:]]
for m, r in (("mtd10", w[:6]), ("mtd11", w[-6:])):
    with open(d + "/" + m, "r+b") as f:
        f.write(struct.pack("<6I", *r))
END
}
words() { od -An -v -tu4 -N24 "$D/mtd10" | tr -s ' \n' ' ' | sed 's/^ //; s/ $//'; }
flash() { cat "$D/mtd2" "$D/mtd4" "$D/mtd10" "$D/mtd11" | sha256sum; }
sys() { OUT=$(PATH="$T/r/usr/sbin:$PATH" G2425G_BF=$BF $SH "$T/run.sh" "$@" 2>&1); RC=$?; }
check() { sys platform_check_image "$T/image.bin"; }

accepted() {	# accepted DESC
	check; eq "$1: accepted" "$RC $OUT" "0 "
}
# refused DESC TEXT: exit 74 (sysupgrade -F does not get past it), nothing
# written, and one text that the web UI's updater can show whole: it keeps
# the last 300 characters, "Image check failed." included
refused() {
	before=$(flash); check
	eq "$1: refused" "$RC" 74
	has "$1: says why" "$2"
	has "$1: says that nothing was changed" "Nothing was changed."
	eq "$1: one line, under 270 characters" "$(echo "$OUT" | wc -l) $([ ${#OUT} -lt 270 ] && echo short || echo ${#OUT})" "1 short"
	eq "$1: nothing written" "$(flash)" "$before"
}

# ---- one upgrade after the other -------------------------------------------
rec 1 1 1 1 1 1
accepted "healthy router"
before=$(flash); check; eq "healthy router: the check writes nothing" "$(flash)" "$before"
sys platform_do_upgrade "$T/image.bin"
eq "healthy router: the upgrade runs" "$RC $(echo "$OUT" | tail -n 1)" "0 UBI written"
eq "the new system gets one trial" "$(words)" "0 1 1 1 0 1"
eq "and is told to commit itself" "$(tar tzf "$T/r/tmp/sysupgrade.tgz" | grep -c etc/g2425g-commit-pending)" 1

# the bootloader starts it: next_active back to 0, one more start counted
rec 0 0 1 1 1 1; touch "$PENDING"
refused "trial after an upgrade" "Wait about two minutes and try again"
before=$(flash); sys platform_do_upgrade "$T/image.bin"
eq "trial after an upgrade: stage 2 would have failed" "$RC" 1
eq "trial after an upgrade: with nothing written" "$(flash)" "$before"

touch "$GAVEUP"
refused "trial that never got healthy" "/etc/init.d/g2425g-bootcount restart"
rm "$GAVEUP"

# what g2425g-bootcount does with a healthy system
mkdir "$T/save"
"$BF" commit-slot1 --write --save-dir "$T/save" >/dev/null 2>&1 || bad "commit-slot1"
rm "$PENDING"
accepted "trial over, slot B committed"

# ---- first install, "Keep OpenWrt" not clicked yet ---------------------------
rec 0 0 1 1 1 1
refused "first install, not kept yet" "Click Keep OpenWrt"
rec 0 0 1 1 0 1
refused "first install, starts already cleared" "Click Keep OpenWrt"

# ---- records an upgrade cannot work with -------------------------------------
rec 1 1 1 1 1 1  1 1 1 1 0 1
refused "flagback differs" "flag and flagback records differ"
rec 0 0 1 1 1 1  1 1 1 1 1 1
touch "$PENDING"
refused "trial, flagback differs" "flag and flagback records differ"
rm "$PENDING"
rec 0xffffffff 0xffffffff 0xffffffff 0xffffffff 0xffffffff 0xffffffff
refused "erased record" "w0 commit = 4294967295"
rec 1 1 1 1 1 0
refused "not started from slot B (recovery system)" "w5 active = 0"
rec 1 1 0 1 1 1
refused "stock not valid" "w2 image0_is_valid = 0"
rec 1 1 1 1 9 1
refused "too many failed starts" "w4 boot_fail_num = 9"
rec 1 1 1 1 1 1
cp "$D/proc_mtd" "$T/proc_mtd"; grep -v '"flagback"' "$T/proc_mtd" > "$D/proc_mtd"
refused "no flagback partition" 'partitions named "flagback"'
cp "$T/proc_mtd" "$D/proc_mtd"
mv "$BF" "$BF.away"
refused "no g2425g-bootflag" "no answer from g2425g-bootflag"
mv "$BF.away" "$BF"
rec 0 0 1 1 1 1; mv "$T/r/lib/g2425g/bootflag.sh" "$T/bootflag.sh"
refused "trial, no bootflag.sh" "w0 commit = 0"
mv "$T/bootflag.sh" "$T/r/lib/g2425g/bootflag.sh"

# ---- healthy routers that must not be refused ----------------------------------
rec 1 1 1 1 0 1; accepted "healthy, starts cleared"
rec 1 1 1 1 8 1; accepted "eight failed starts before this one"
rec 1 1 0x01000000 0x01000000 1 1; accepted "the flag format of issue #67"
rec 1 1 1 1 1 1; touch "$GAVEUP"; accepted "committed, but SSH or the LAN never came up"; rm "$GAVEUP"
# the slots are not read, so the answer takes no time
mkdir "$T/slots"; mv "$D/mtd2" "$D/mtd4" "$T/slots/"
accepted "without looking into the slots"
mv "$T/slots/mtd2" "$T/slots/mtd4" "$D/"

# ---- a wrong image is still what it was: exit 1 -----------------------------------
sys platform_check_image "$T/no-hdr2.bin"
eq "image without an HDR2 kernel" "$RC $OUT" "1 no HDR2 kernel in the sysupgrade image"

# ---- the check and stage 2 always agree -------------------------------------------
n=0; differ=0
V=0x01000000
for a in "0 0" "0 1" "1 0" "1 1"; do for v in "1 1" "0 1" "1 0" "$V $V" "1 $V" "2 1"; do for r in "0 1" "8 1" "9 1" "1 0"; do
	rec $a $v $r; check; c=$RC
	rm -rf "$T/save"; mkdir "$T/save"
	"$BF" trial-slot1 --write --save-dir "$T/save" >/dev/null 2>&1; w=$?
	n=$((n + 1))
	case "$c $w" in "0 0"|"74 1") ;; *) differ=$((differ + 1)); [ $differ -gt 3 ] || echo "     $a $v $r: check $c, stage 2 $w" ;; esac
done; done; done
eq "$n records: the check refuses exactly what stage 2 refuses" "$differ different" "0 different"

echo "upgrade-on-trial: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
