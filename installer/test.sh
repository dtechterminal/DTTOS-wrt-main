#!/usr/bin/env bash
# Host tests for install.sh, install-from-pc.sh and install-from-pc.ps1
# (the last with pwsh, in test-from-pc.py).
#
#   BUSYBOX=/path/to/busybox installer/test.sh
#
# install.sh runs under "$BUSYBOX sh" with PATH limited to that busybox's
# applets plus stubs (curl, reboot), against file-backed fake partitions
# (tools/flash/mkfixture.py devset) and the host builds of the flash tools.
# Use a busybox 1.16 build to mimic the stock firmware exactly; without
# BUSYBOX, "busybox" from PATH is used, else /bin/sh (with a warning).
. "$(dirname "$0")/../tools/test/apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/.." && pwd)
T=${INSTALLTEST_DIR:-${TMPDIR:-/tmp}/g2425g-installtest}
FX="python3 -I $TOP/tools/flash/mkfixture.py"
export ASAN_OPTIONS=detect_leaks=0

BB=${BUSYBOX:-$(command -v busybox || true)}
make -C "$TOP/tools/flash" host >/dev/null || { echo "build failed"; exit 1; }

if [ -e "$T" ]; then
	[ -f "$T/.installtest" ] || { echo "$T exists and is not an installtest dir"; exit 1; }
	rm -rf "$T"
fi
mkdir -p "$T/log" "$T/bin" "$T/stub" "$T/remote" "$T/root"
touch "$T/.installtest"

PASS=0; FAIL=0; N=0
ok()   { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
word() { od -An -tu4 -j $(( $2 * 4 )) -N4 "$1" | tr -d ' '; }

# ---- the shell and applets of the "box" ---------------------------------
if [ -n "$BB" ]; then
	"$BB" 2>&1 | head -n 1
	applets=$("$BB" --list 2>/dev/null || "$BB" 2>&1 | sed -n '/Currently defined functions/,$p' | tail -n +2 | tr -d ' \t' | tr ',' '\n')
	for a in $applets; do [ -n "$a" ] && ln -sf "$BB" "$T/bin/$a"; done
	BOXSH="$BB sh"
else
	echo "WARNING: no busybox; running install.sh with /bin/sh and host tools"
	for a in sh cat cp mv rm mkdir chmod ls grep sed tr cut wc df id head tail dd od \
	         sha256sum gzip gunzip mktemp printf test echo expr sleep sync tee sort stat \
	         cmp touch date basename dirname true false which uuencode base64 seq; do
		p=$(command -v $a) && ln -sf "$p" "$T/bin/$a"
	done
	BOXSH=/bin/sh
fi
[ -e "$T/bin/sha256sum" ] || { echo "the box shell has no sha256sum"; exit 1; }

# curl stub: serves $T/remote/<basename of URL>, logs every call
cat > "$T/stub/curl" <<EOF
#!/bin/sh
out= url=
while [ \$# -gt 0 ]; do
	case "\$1" in
	-o) out=\$2; shift ;;
	-*) ;;
	*) url=\$1 ;;
	esac
	shift
done
echo "curl \$url" >> "$T/curl.log"
f=$T/remote/\${url##*/}
[ -f "\$f" ] || exit 22
cat "\$f" > "\$out"
EOF
printf '#!/bin/sh\necho reboot >> %s/reboot.log\n' "$T" > "$T/stub/reboot"
chmod 755 "$T/stub/curl" "$T/stub/reboot"

# ---- a release made from synthetic parts ---------------------------------
D=$T/dist
FACT=openwrt-econet-en7528-nokia_g-2425g-squashfs-factory.bin
F415=openwrt-econet-en7528-nokia_g-2425g-415m-squashfs-factory.bin
mkdir -p "$D"
# the release tools (ci/build.sh TOOLS)
TOOLS="slotcompose slotwrite bootflag"
for t in $TOOLS; do cp "$TOP/tools/flash/build/host/$t" "$D/"; done
$FX factory "$D/$FACT" --ubi-size 0x400000
# the image for 41.5 MiB slots (issue #72), in the same release
$FX factory "$D/$F415" --lclppb 3,0,2 --version OpenWrt-415M-FIXT
BASE=https://example.invalid/releases/download/vTEST
ISHA=$(python3 -I "$TOP/ci/stamp.py" "$D" vTEST "$BASE" "$FACT" "$F415" $TOOLS) || { echo "stamp failed"; exit 1; }
cp "$D"/* "$T/remote/"
$FX devset "$T/devmaster"
python3 -I "$TOP/tools/compose-slot.py" "$D/$FACT" "$T/devmaster/mtd2" "$T/expected-slotb.bin" >/dev/null ||
	{ echo "reference compose failed"; exit 1; }
printf 'MemTotal: 231960 kB\nMemFree: 27488 kB\nMemAvailable: 120000 kB\n' > "$T/meminfo"
MASTER_FLAG=$(sha "$T/devmaster/mtd10")
MASTER_MTD4=$(sha "$T/devmaster/mtd4")

fresh() {	# new fake box + work dir
	rm -rf "${T:?}/dev" "$T/work" "$T/root" "$T/curl.log" "$T/reboot.log"
	cp -r --reflink=auto "$T/devmaster" "$T/dev"
	mkdir -p "$T/root"
	cp "$D"/* "$T/remote/"
}
# box ENV... -- ARGS... ; stdin from $IN (default /dev/null)
box() {
	local desc=$1 want=$2; shift 2
	local envs=() log
	while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
	shift
	N=$((N+1)); log=$(printf '%s/log/%02d.log' "$T" "$N")
	env -i PATH="$T/stub:$T/bin" HOME="$T" \
		G2425G_TEST=1 G2425G_PROC_MTD="$T/dev/proc_mtd" G2425G_DEV="$T/dev" \
		G2425G_CPUINFO="$T/dev/cpuinfo" G2425G_REBOOT="$T/stub/reboot" \
		G2425G_ROOT="$T/root" G2425G_MEMINFO="$T/meminfo" G2425G_CURL=curl \
		ASAN_OPTIONS=detect_leaks=0 "${envs[@]}" \
		$BOXSH "${SCRIPT:-$D/install.sh}" --work "$T/work" "$@" <"${IN:-/dev/null}" >"$log" 2>&1
	local rc=$?
	OUT=$log
	if [ "$rc" = "$want" ]; then ok "[$N] $desc (rc=$rc)"; else bad "[$N] $desc (rc=$rc want $want) see $log"; fi
}
untouched() {	# flash and reboot state after a refusal
	check "  slot B, flags untouched, no reboot" \
		'[ "$(sha $T/dev/mtd4)" = "$MASTER_MTD4" ] && [ "$(sha $T/dev/mtd10)" = "$MASTER_FLAG" ] && [ "$(sha $T/dev/mtd11)" = "$MASTER_FLAG" ] && [ ! -e $T/reboot.log ]'
	grep -q "Nothing was written to flash" $OUT && ok "  says nothing was written" || bad "  says nothing was written"
}
says() { grep -q -- "$1" "$OUT" && ok "  message: $1" || bad "  message: $1 (see $OUT)"; }

echo "=== one-line command: busybox sha256sum -c"
mkdir -p "$T/ol" && cp "$D/install.sh" "$T/ol/i.sh"
( cd "$T/ol" && echo "$ISHA  i.sh" > i.sum && PATH=$T/bin sha256sum -c i.sum ) >"$T/log/ol1.log" 2>&1 &&
	ok "hash-pinned one-liner accepts the release install.sh" || bad "one-liner accepts install.sh"
printf '\n# tampered\n' >> "$T/ol/i.sh"
( cd "$T/ol" && echo "$ISHA  i.sh" > i.sum && PATH=$T/bin sha256sum -c i.sum && echo RAN ) >"$T/log/ol2.log" 2>&1
check "one-liner stops on a tampered install.sh" '! grep -q RAN $T/log/ol2.log'
cp "$D/install.sh" "$T/ol/i.sh"
# busybox 1.16 (stock) needs two spaces; newer ones accept one as well
( cd "$T/ol" && echo "$ISHA i.sh" > s1.sum && PATH=$T/bin sha256sum -c s1.sum ) >/dev/null 2>&1 &&
	echo "INFO this sha256sum also accepts a single space (stock busybox 1.16 does not)" ||
	echo "INFO this sha256sum needs two spaces, like stock busybox 1.16"
( cd "$T/ol" && echo "$ISHA  $T/ol/i.sh" > abs.sum && PATH=$T/bin sha256sum -c abs.sum ) >/dev/null 2>&1 &&
	ok "absolute path in the sum line (offline one-liner form)" || bad "absolute path in the sum line"

echo "=== install.sh: happy path"
fresh
box "install with -y" 0 -- -y
check "  slot B == compose-slot.py output of the same inputs" "cmp -n $(stat -c %s $T/expected-slotb.bin) $T/dev/mtd4 $T/expected-slotb.bin"
check "  rest of slot B erased" "[ \$(tail -c +$(( $(stat -c %s $T/expected-slotb.bin) + 1 )) $T/dev/mtd4 | tr -d '\377' | wc -c) = 0 ]"
check "  flag: commit=0 next_active=1 img0=1 img1=1 fail=0" '[ "$(word $T/dev/mtd10 0)$(word $T/dev/mtd10 1)$(word $T/dev/mtd10 2)$(word $T/dev/mtd10 3)$(word $T/dev/mtd10 4)" = 01110 ]'
check "  flagback == flag" "cmp -s $T/dev/mtd10 $T/dev/mtd11"
check "  slot A untouched" "cmp -s $T/dev/mtd2 $T/devmaster/mtd2"
SAVE=$(ls -d $T/work/flag-save-* 2>/dev/null | head -n 1)
check "  saved flag block == original block 0" "[ -n '$SAVE' ] && cmp -s $SAVE/flag.blk0.bin <(head -c 131072 $T/devmaster/mtd10)"
python3 -I - "$OUT" "$T/decoded.bin" <<'EOF'
import base64, gzip, sys
lines = open(sys.argv[1]).read().splitlines()
i = next(n for n, l in enumerate(lines) if l.startswith("begin-base64 "))
j = next(n for n in range(i, len(lines)) if lines[n] == "====")
open(sys.argv[2], "wb").write(gzip.decompress(base64.b64decode("".join(lines[i + 1:j]))))
EOF
check "  printed base64 block decodes to the saved flag block" "cmp -s $T/decoded.bin $SAVE/flag.blk0.bin"
check "  printed sha256 matches" "grep -q \"sha256 of flag.blk0.bin: $(sha $SAVE/flag.blk0.bin)\" $OUT"
check "  rebooted once" '[ "$(cat $T/reboot.log)" = reboot ]'
check "  downloads used -k over https from the release URL" "grep -c '^curl $BASE/' $T/curl.log | grep -qx 4"
check "  factory image deleted from /tmp after composing" "[ ! -e $T/work/$FACT ]"
says "SHA-256 OK"
says "VERIFY OK"
says "DONE: flag and flagback updated and verified"
says "Keep OpenWrt"

echo "=== install.sh: slot B is a byte-identical factory clone of slot A"
# An ISP update can leave the same firmware in both slots; with active=0 the
# box still runs slot A, so slot B is a safe target (issue #20).
fresh; cp "$T/dev/mtd2" "$T/dev/mtd4"
box "install with -y (clone slot B)" 0 -- -y
says "target is a clone, proceeding"
check "  slot B == compose-slot.py output of the same inputs" "cmp -n $(stat -c %s $T/expected-slotb.bin) $T/dev/mtd4 $T/expected-slotb.bin"
check "  slot A untouched" "cmp -s $T/dev/mtd2 $T/devmaster/mtd2"
check "  armed and rebooted once" '[ "$(word $T/dev/mtd10 1)" = 1 ] && [ "$(cat $T/reboot.log)" = reboot ]'

echo "=== install.sh: slot A valid bit clear (as some units ship)"
setw() { python3 -I -c "import struct,sys; f=open(sys.argv[1],'r+b'); f.seek(4*int(sys.argv[2])); f.write(struct.pack('<I',int(sys.argv[3])))" "$1" "$2" "$3"; }
fresh; setw $T/dev/mtd10 2 0; setw $T/dev/mtd11 2 0; head -c 131072 $T/dev/mtd10 > $T/flag0.blk0
box "install with -y, image0_is_valid=0" 0 -- -y
says "Slot A is not marked valid"
says "mark slot A valid in the boot flags"
check "  flag: commit=0 next_active=1 img0=1 img1=1 fail=0" '[ "$(word $T/dev/mtd10 0)$(word $T/dev/mtd10 1)$(word $T/dev/mtd10 2)$(word $T/dev/mtd10 3)$(word $T/dev/mtd10 4)" = 01110 ]'
check "  flagback == flag" "cmp -s $T/dev/mtd10 $T/dev/mtd11"
check "  slot A untouched" "cmp -s $T/dev/mtd2 $T/devmaster/mtd2"
SAVE=$(ls -d $T/work/flag-save-* 2>/dev/null | head -n 1)
check "  original block (valid bit clear) saved in orig/" "[ -n '$SAVE' ] && cmp -s $SAVE/orig/flag.blk0.bin $T/flag0.blk0"
check "  the report prints the original block" "grep -q \"sha256 of flag.blk0.bin: \$(sha $T/flag0.blk0)\" $OUT"
check "  rebooted once" '[ "$(cat $T/reboot.log)" = reboot ]'
fresh; setw $T/dev/mtd10 2 0; setw $T/dev/mtd11 2 0; MASTER_FLAG_SAVE=$MASTER_FLAG; MASTER_FLAG=$(sha $T/dev/mtd10)
printf '\377' | dd of=$T/dev/mtd2 bs=1 seek=8192 conv=notrunc status=none
box "image0_is_valid=0 and a bad slot A: refused" 1 -- -y; untouched; says "slot A does not hold a valid stock image"
fresh; setw $T/dev/mtd10 2 0; setw $T/dev/mtd11 2 0; MASTER_FLAG=$(sha $T/dev/mtd10)
printf 'n\n' > $T/ans; IN=$T/ans box "image0_is_valid=0, answer no" 1 --
untouched
MASTER_FLAG=$MASTER_FLAG_SAVE
fresh; setw $T/dev/mtd10 2 7; setw $T/dev/mtd11 2 7; MASTER_FLAG_SAVE=$MASTER_FLAG; MASTER_FLAG=$(sha $T/dev/mtd10)
box "image0_is_valid=7 refused" 1 -- -y; untouched; says "expected 0 or 1, or 16777216"
MASTER_FLAG=$MASTER_FLAG_SAVE

echo "=== install.sh: questions"
fresh
printf 'n\n' > $T/ans; IN=$T/ans box "answer no to writing" 1 --
untouched
says "stopped at your request"
fresh
printf '\n\r\ny\r\nn\n' > $T/ans; IN=$T/ans box "stray empty lines (pasted CR LF) ask again" 0 --
check "  armed, not rebooted" '[ "$(word $T/dev/mtd10 1)" = 1 ] && [ ! -e $T/reboot.log ]'
fresh
printf '\n' > $T/ans; IN=$T/ans box "empty line then end of input is no" 1 --
untouched
fresh
printf 'y\nn\n' > $T/ans; IN=$T/ans box "write yes, reboot no" 0 --
check "  armed, not rebooted" '[ "$(word $T/dev/mtd10 1)" = 1 ] && [ ! -e $T/reboot.log ]'
says "Not rebooting"
fresh
printf 'y\ny\n' > $T/ans; IN=$T/ans box "write yes, reboot yes" 0 --
check "  rebooted" '[ -e $T/reboot.log ]'

echo "=== install.sh: refusals"
fresh; sed -i 's/^mtd4: 02200000/mtd4: 02000000/' $T/dev/proc_mtd
box "wrong /proc/mtd layout (image1 size)" 1 -- -y; untouched; says "not the stock G-2425G-A layout"
check "  nothing downloaded" "[ ! -e $T/curl.log ]"
fresh; echo 'mtd15: 00100000 00020000 "extra"' >> $T/dev/proc_mtd
box "wrong /proc/mtd layout (extra partition)" 1 -- -y; untouched
fresh; sed -i 's/"image1"/"image2"/' $T/dev/proc_mtd
box "wrong /proc/mtd layout (renamed)" 1 -- -y; untouched
fresh; printf 'x' | dd of=$T/remote/$FACT bs=1 seek=4096 conv=notrunc status=none
box "factory image hash mismatch" 1 -- -y; untouched; says "SHA-256 mismatch"
check "  bad file removed" "[ ! -e $T/work/$FACT ]"
fresh; printf 'x' >> $T/remote/slotwrite
box "tool hash mismatch (slotwrite)" 1 -- -y; untouched; says "slotwrite: SHA-256 mismatch"
fresh; printf '\377' | dd of=$T/dev/mtd2 bs=1 seek=8192 conv=notrunc status=none
box "bad slot A (CRC)" 1 -- -y; untouched; says "slot A does not hold a valid stock image"
fresh
box "not enough free space in /tmp" 1 G2425G_FREE_KB=9000 -- -y; untouched; says "not enough free space"
check "  nothing downloaded" "[ ! -e $T/curl.log ]"
fresh; printf 'MemAvailable: 30000 kB\n' > $T/meminfo.small
box "not enough RAM" 1 G2425G_MEMINFO=$T/meminfo.small -- -y; untouched; says "not enough free RAM"
fresh; mkdir -p $T/root/etc && touch $T/root/etc/openwrt_release
box "already running OpenWrt (openwrt_release)" 1 -- -y; untouched; says "already runs OpenWrt"
fresh; sed -i 's/^mtd4: 02200000 00020000 "image1"/mtd3: 02200000 00020000 "image1"\nmtd4: 01b00000 00020000 "ubi"/' $T/dev/proc_mtd
box "already running OpenWrt (ubi in /proc/mtd)" 1 -- -y; untouched; says "already runs OpenWrt"
fresh; printf 'system type : MediaTek MT7621\n' > $T/dev/cpuinfo
box "not an EN7528" 1 -- -y; untouched; says "not an EcoNet EN7528"
fresh; printf 'X-1234X-' | dd of=$T/dev/mtd12 bs=1 seek=48 conv=notrunc status=none
box "RI model is not G-2425G" 1 -- -y; untouched; says "not a G-2425G"
setw() { python3 -I -c "import struct,sys; f=open(sys.argv[1],'r+b'); f.seek(4*int(sys.argv[2])); f.write(struct.pack('<I',int(sys.argv[3])))" "$1" "$2" "$3"; }
fresh; setw $T/dev/mtd10 1 1; setw $T/dev/mtd11 1 1; MASTER_FLAG_SAVE=$MASTER_FLAG; MASTER_FLAG=$(sha $T/dev/mtd10)
box "trial boot already armed" 1 -- -y; untouched; says "already armed"
fresh; setw $T/dev/mtd10 0 1; setw $T/dev/mtd11 0 1; MASTER_FLAG=$(sha $T/dev/mtd10)
box "slot B already committed" 1 -- -y; untouched; says "already the default"
fresh; setw $T/dev/mtd10 5 1; setw $T/dev/mtd11 5 1; MASTER_FLAG=$(sha $T/dev/mtd10)
box "running from slot B" 1 -- -y; untouched; says "slot B is running"
MASTER_FLAG=$MASTER_FLAG_SAVE
fresh; setw $T/dev/mtd11 4 3
box "flag and flagback differ" 1 -- -y
check "  slot B untouched, no reboot" '[ "$(sha $T/dev/mtd4)" = "$MASTER_MTD4" ] && [ "$(sha $T/dev/mtd10)" = "$MASTER_FLAG" ] && [ ! -e $T/reboot.log ]'
says "records differ"
fresh; rm $T/remote/bootflag
box "download fails" 1 -- -y; untouched; says "download of"
fresh
SCRIPT=$TOP/installer/install.sh box "the unstamped template refuses" 1 -- -y; untouched; says "unreleased template"

echo "=== install.sh: stock running from slot B (switch to slot A first)"
# /proc/mtd as stock shows it from slot B: mtd2 "image0", mtd3 "linux", the
# rootfs after it; the bootloader's flags: slot B committed and running
slotb_stock() {
	python3 -I - "$T/dev/proc_mtd" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
root = re.search(r'^mtd3: ([0-9a-f]{8}) 00020000 "rootfs"$', s, re.M).group(1)
s = s.replace('mtd2: 02200000 00020000 "linux"', 'mtd2: 02200000 00020000 "image0"')
s = s.replace('mtd3: %s 00020000 "rootfs"' % root, 'mtd3: 02200000 00020000 "linux"')
s = s.replace('mtd4: 02200000 00020000 "image1"', 'mtd4: %s 00020000 "rootfs"' % root)
open(p, 'w').write(s)
PY
	for w in 0 1 3 5; do setw $T/dev/mtd10 $w 1; setw $T/dev/mtd11 $w 1; done
	SLOTS=$(cat $T/dev/mtd2 $T/dev/mtd3 $T/dev/mtd4 | sha256sum | cut -d' ' -f1)
	FLAGB=$(sha $T/dev/mtd10)
	head -c 131072 $T/dev/mtd10 > $T/flagb.blk0
}
slots_same() { [ "$(cat $T/dev/mtd2 $T/dev/mtd3 $T/dev/mtd4 | sha256sum | cut -d' ' -f1)" = "$SLOTS" ]; }
flags_same() { [ "$(sha $T/dev/mtd10)" = "$FLAGB" ] && [ "$(sha $T/dev/mtd11)" = "$FLAGB" ]; }
fresh; slotb_stock
box "switch to slot A with -y" 0 -- -y
check "  flag: commit=0 next_active=0 img0=1 img1=1 fail=0 active=1" '[ "$(word $T/dev/mtd10 0)$(word $T/dev/mtd10 1)$(word $T/dev/mtd10 2)$(word $T/dev/mtd10 3)$(word $T/dev/mtd10 4)$(word $T/dev/mtd10 5)" = 001101 ]'
check "  flagback == flag" "cmp -s $T/dev/mtd10 $T/dev/mtd11"
check "  slots untouched" slots_same
check "  rebooted" '[ -e $T/reboot.log ]'
check "  only the tools downloaded" "[ \$(wc -l < $T/curl.log) = 3 ] && ! grep -q $FACT $T/curl.log"
SAVE=$(ls -d $T/work/flag-save-* 2>/dev/null | head -n 1)
check "  saved flag block == the block before" "[ -n '$SAVE' ] && cmp -s $SAVE/flag.blk0.bin $T/flagb.blk0"
says "runs from slot B"
says "run the same install command"
says "Unplug the fibre cable"
says "Your original boot flag blocks"
fresh; slotb_stock
printf 'n\n' > $T/ans; IN=$T/ans box "switch: answer no" 1 --
check "  flags and slots untouched, no reboot" 'flags_same && slots_same && [ ! -e $T/reboot.log ]'
says "stopped at your request"
fresh; slotb_stock
printf 'y\nn\n' > $T/ans; IN=$T/ans box "switch yes, restart no" 0 --
check "  slot A the default, not rebooted" '[ "$(word $T/dev/mtd10 0)$(word $T/dev/mtd10 1)" = 00 ] && [ ! -e $T/reboot.log ]'
says "Restart the box yourself"
fresh; slotb_stock; setw $T/dev/mtd10 2 0; setw $T/dev/mtd11 2 0; FLAGB=$(sha $T/dev/mtd10); head -c 131072 $T/dev/mtd10 > $T/flagb.blk0
box "switch with slot A valid bit clear: marks it, then switches" 0 -- -y
check "  flag: commit=0 next_active=0 img0=1 img1=1 fail=0 active=1" '[ "$(word $T/dev/mtd10 0)$(word $T/dev/mtd10 1)$(word $T/dev/mtd10 2)$(word $T/dev/mtd10 3)$(word $T/dev/mtd10 4)$(word $T/dev/mtd10 5)" = 001101 ]'
check "  slots untouched, rebooted" 'slots_same && [ -e $T/reboot.log ]'
SAVE=$(ls -d $T/work/flag-save-* 2>/dev/null | head -n 1)
check "  original block saved in orig/" "[ -n '$SAVE' ] && cmp -s $SAVE/orig/flag.blk0.bin $T/flagb.blk0"
says "Slot A is not marked valid"
says "mark slot A valid (bootflag mark-slot0-valid)"
fresh; slotb_stock; setw $T/dev/mtd10 2 0; setw $T/dev/mtd11 2 0; FLAGB=$(sha $T/dev/mtd10)
printf '\377' | dd of=$T/dev/mtd2 bs=1 seek=8192 conv=notrunc status=none; SLOTS=$(cat $T/dev/mtd2 $T/dev/mtd3 $T/dev/mtd4 | sha256sum | cut -d' ' -f1)
box "switch refused: valid bit clear and a bad slot A" 1 -- -y
check "  flags and slots untouched, no reboot" 'flags_same && slots_same && [ ! -e $T/reboot.log ]'
says "slot A does not hold a valid stock image"
fresh; slotb_stock; setw $T/dev/mtd10 5 0; setw $T/dev/mtd11 5 0; FLAGB=$(sha $T/dev/mtd10)
box "switch refused: flags say slot A runs" 1 -- -y
check "  flags and slots untouched, no reboot" 'flags_same && slots_same && [ ! -e $T/reboot.log ]'
says "the boot flags say slot A is running"
fresh; slotb_stock; printf '\377' | dd of=$T/dev/mtd2 bs=1 seek=8192 conv=notrunc status=none; SLOTS=$(cat $T/dev/mtd2 $T/dev/mtd3 $T/dev/mtd4 | sha256sum | cut -d' ' -f1)
box "switch refused: bad slot A (CRC)" 1 -- -y
check "  flags and slots untouched, no reboot" 'flags_same && slots_same && [ ! -e $T/reboot.log ]'
says "slot A does not hold a valid stock image"
fresh; slotb_stock; sed -i 's/^mtd3: 02200000 00020000 "linux"/mtd3: 02000000 00020000 "linux"/' $T/dev/proc_mtd
box "slot-B layout with a wrong size" 1 -- -y; says "not the stock G-2425G-A layout"
check "  flags and slots untouched, no reboot" 'flags_same && slots_same && [ ! -e $T/reboot.log ]'

echo "=== install.sh: 14 partitions and 24-byte flags (issue #67): diagnostics without --allow-67"
# /proc/mtd without mtd14 "data"; the flag record as such a unit has it:
# w2/w3 0x01000000, bytes 0x18-0x7b erased
nand14() {	# nand14 A|B W0 W1 W5
	sed -i '/^mtd14: /d' $T/dev/proc_mtd
	rm -f $T/dev/mtd14
	cp $T/dev/proc_mtd $T/proc_mtd.a	# the same flash as stock in slot A names it
	[ "$1" = B ] && slotb_stock
	python3 -I - $T/dev/mtd10 $T/dev/mtd11 "$2" "$3" "$4" <<'PY'
import struct, sys
for p in sys.argv[1:3]:
    b = bytearray(open(p, "rb").read())
    b[0:24] = struct.pack("<6I", int(sys.argv[3]), int(sys.argv[4]), 0x01000000, 0x01000000, 0, int(sys.argv[5]))
    b[0x18:0x7c] = b"\xff" * (0x7c - 0x18)
    open(p, "wb").write(b)
PY
	SLOTS=$(cat $T/dev/mtd2 $T/dev/mtd3 $T/dev/mtd4 | sha256sum | cut -d' ' -f1)
	FLAGB=$(sha $T/dev/mtd10)
	head -c 131072 $T/dev/mtd10 > $T/flag67.blk0
}
# rec67 W0..W5: the flag words, flagback == flag, and nothing past w5
# changed since nand14 (so bytes 0x18-0x7b are still erased)
rec67() {
	python3 -I - $T/dev/mtd10 $T/dev/mtd11 $T/flag67.blk0 "$@" <<'PY'
import struct, sys
f, fb, before = (open(p, "rb").read() for p in sys.argv[1:4])
want = [int(x, 0) for x in sys.argv[4:10]]
sys.exit(0 if (list(struct.unpack("<6I", f[:24])) == want and f == fb and
               f[24:0x20000] == before[24:] and f[0x18:0x7c] == b"\xff" * 0x64) else 1)
PY
}
nand14_says() {
	check "  flags and slots untouched, no reboot" 'flags_same && slots_same && [ ! -e $T/reboot.log ]'
	check "  no flag blocks saved" "[ -z \"\$(ls -d $T/work/flag-save-* 2>/dev/null)\" ]"
	check "  only slotcompose and bootflag downloaded" "[ \"\$(cat $T/curl.log)\" = \"\$(printf 'curl $BASE/slotcompose\ncurl $BASE/bootflag')\" ]"
	says "Nothing was written to flash"
	says "14 flash partitions"
	says "installing on it is untested (issue #67"
	says "run the installer again with --allow-67"
	says "^--- bootflag show"
	says "^format: w2/w3 hold 0x01000000"
	says "^format: bytes 0x18-0x7b: flag erased, flagback erased"
	says "^--- slotcompose --check-stock"
	says "^slot A: HDR2 version"
	says "^With --allow-67 the installer would"
	says "keep     the boot flags' 0x01000000 encoding"
	check "  no question asked" "! grep -q '\\[y/n\\]' $OUT"
}
fresh; cp $T/dev/mtd2 $T/dev/mtd4; nand14 A 0 0 0	# slot B: the other stock image
box "14 partitions, stock in slot A: diagnostics, refused" 1 -- -y
nand14_says
says "running from slot A"
says "^--- bootflag oneshot-slot1 (dry run)"
says "w3 image1_is_valid 16777216->16777216"
says "^DRY RUN: flash not modified"
says "arm ONE trial boot of slot B (bootflag oneshot-slot1)"
fresh; nand14 B 1 1 1
box "14 partitions, stock in slot B: diagnostics, refused" 1 -- -y
nand14_says
says "running from slot B"
says "^--- bootflag commit-slot0 (dry run)"
says "change: w0 commit 1->0, w1 next_active 1->0"
says "^DRY RUN: flash not modified"
says "slot A becomes the default (bootflag commit-slot0)"
fresh; nand14 A 0 0 0
printf 'y\ny\n' > $T/ans; IN=$T/ans box "14 partitions: no question is asked, still refused" 1 --
check "  flags and slots untouched, no reboot" 'flags_same && slots_same && [ ! -e $T/reboot.log ]'
check "  no question asked" "! grep -q '\\[y/n\\]' $OUT"
fresh; nand14 A 0 0 0
box "14 partitions, G2425G_ALLOW_67=0: still refused" 1 G2425G_ALLOW_67=0 -- -y
check "  flags and slots untouched, no reboot" 'flags_same && slots_same && [ ! -e $T/reboot.log ]'
fresh; sed -i '/^mtd14: /d' $T/dev/proc_mtd
box "14 partitions with ordinary 0/1 flags: still refused" 1 -- -y
untouched; says "installing on it is untested (issue #67"
fresh; sed -i -e '/^mtd14: /d' -e 's/^mtd13: 00040000/mtd13: 00080000/' $T/dev/proc_mtd
box "14 partitions with a wrong size: unknown layout" 1 -- -y --allow-67; untouched; says "not the stock G-2425G-A layout"
check "  nothing downloaded" "[ ! -e $T/curl.log ]"
fresh; sed -i -e '/^mtd13: /d' $T/dev/proc_mtd
box "14 partitions without riback: unknown layout" 1 -- -y --allow-67; untouched; says "not the stock G-2425G-A layout"

echo "=== install.sh: issue #67 with --allow-67: stock in slot B, then slot A"
fresh; nand14 B 1 1 1
box "--allow-67, stock in slot B: slot A becomes the default" 0 -- -y --allow-67
says "--allow-67: installing on this G-2425G-A is untested (issue #67)"
says "flag format: w2/w3 hold 0x01000000"
says "runs from slot B"
says "DONE: flag and flagback updated and verified"
check "  flags 0 0 BE BE 0 1, bytes 0x18-0x7b still erased" "rec67 0 0 0x01000000 0x01000000 0 1"
check "  slots untouched, rebooted" 'slots_same && [ "$(cat $T/reboot.log)" = reboot ]'
check "  only the tools downloaded" "[ \$(wc -l < $T/curl.log) = 3 ] && ! grep -q $FACT $T/curl.log"
SAVE=$(ls -d $T/work/flag-save-* 2>/dev/null | head -n 1)
check "  saved flag block == the block before" "[ -n '$SAVE' ] && cmp -s $SAVE/flag.blk0.bin $T/flag67.blk0"
# the restart: the bootloader boots slot A (active 0, one boot counted) and
# stock names the slots as from slot A again
cp $T/proc_mtd.a $T/dev/proc_mtd
for m in mtd10 mtd11; do setw $T/dev/$m 4 1; setw $T/dev/$m 5 0; done
rm -rf "$T/work" "$T/curl.log" "$T/reboot.log"
box "--allow-67, stock in slot A (after the restart): install" 0 -- -y --allow-67
check "  slot B == compose-slot.py output of the same inputs" "cmp -n $(stat -c %s $T/expected-slotb.bin) $T/dev/mtd4 $T/expected-slotb.bin"
check "  flags 0 1 BE BE 0 0, bytes 0x18-0x7b still erased" "rec67 0 1 0x01000000 0x01000000 0 0"
check "  slot A untouched" "cmp -s $T/dev/mtd2 $T/devmaster/mtd2"
check "  rebooted once" '[ "$(cat $T/reboot.log)" = reboot ]'
check "  RI read from mtd12" "grep -q 'model: Nokia G-2425G (RI)' $OUT"
says "VERIFY OK"
says "w3 image1_is_valid 16777216->16777216"
says "Your original boot flag blocks"

echo "=== install.sh: issue #67 with --allow-67: stock in slot A"
fresh; nand14 A 0 0 0
box "--allow-67, stock in slot A: install" 0 -- -y --allow-67
check "  slot B == compose-slot.py output of the same inputs" "cmp -n $(stat -c %s $T/expected-slotb.bin) $T/dev/mtd4 $T/expected-slotb.bin"
check "  flags 0 1 BE BE 0 0, bytes 0x18-0x7b still erased" "rec67 0 1 0x01000000 0x01000000 0 0"
check "  slot A untouched, rebooted" "cmp -s $T/dev/mtd2 $T/devmaster/mtd2 && [ -e $T/reboot.log ]"
check "  printed block == the original" "grep -q \"sha256 of flag.blk0.bin: \$(sha $T/flag67.blk0)\" $OUT"
fresh; nand14 A 0 0 0
box "G2425G_ALLOW_67=1 works like --allow-67" 0 G2425G_ALLOW_67=1 -- -y
check "  flags 0 1 BE BE 0 0" "rec67 0 1 0x01000000 0x01000000 0 0"
fresh; nand14 A 0 0 0
printf 'n\n' > $T/ans; IN=$T/ans box "--allow-67, answer no to writing" 1 -- --allow-67
check "  flags and slots untouched, no reboot" 'flags_same && slots_same && [ ! -e $T/reboot.log ]'
says "stopped at your request"
fresh; nand14 A 0 0 0
for m in mtd10 mtd11; do setw $T/dev/$m 3 1; done; FLAGB=$(sha $T/dev/mtd10)
box "--allow-67, w2 0x01000000 and w3 1 (mixed): bootflag refuses" 1 -- -y --allow-67
check "  flags untouched, no reboot" 'flags_same && [ ! -e $T/reboot.log ]'
says "set in different encodings"
fresh; nand14 A 0 0 0
for m in mtd10 mtd11; do setw $T/dev/$m 2 0; done; head -c 131072 $T/dev/mtd10 > $T/flag67.blk0
box "--allow-67, w2 clear: marked valid in w3's encoding" 0 -- -y --allow-67
says "Slot A is not marked valid"
check "  flags 0 1 BE BE 0 0" "python3 -I -c \"import struct,sys; sys.exit(0 if struct.unpack('<6I', open('$T/dev/mtd10','rb').read(24)) == (0,1,0x01000000,0x01000000,0,0) else 1)\""

echo "=== install.sh: 15 partitions with 0x01000000 flags (needs --allow-67)"
setbe15() { for m in mtd10 mtd11; do setw $T/dev/$m 2 16777216; setw $T/dev/$m 3 16777216; done; }
fresh; setbe15; MASTER_FLAG_SAVE=$MASTER_FLAG; MASTER_FLAG=$(sha $T/dev/mtd10)
box "15 partitions, 0x01000000 flags, no --allow-67: refused" 1 -- -y; untouched
says "0x01000000 encoding of issue #67"
MASTER_FLAG=$MASTER_FLAG_SAVE
fresh; setbe15
box "15 partitions, 0x01000000 flags, --allow-67: install" 0 -- -y --allow-67
check "  flag words 0 1 BE BE 0" '[ "$(word $T/dev/mtd10 0) $(word $T/dev/mtd10 1) $(word $T/dev/mtd10 2) $(word $T/dev/mtd10 3) $(word $T/dev/mtd10 4)" = "0 1 16777216 16777216 0" ]'
check "  flagback == flag, rebooted" "cmp -s $T/dev/mtd10 $T/dev/mtd11 && [ -e $T/reboot.log ]"
fresh
box "15 partitions, 0/1 flags, --allow-67 changes nothing" 0 -- -y --allow-67
check "  flag: commit=0 next_active=1 img0=1 img1=1 fail=0" '[ "$(word $T/dev/mtd10 0)$(word $T/dev/mtd10 1)$(word $T/dev/mtd10 2)$(word $T/dev/mtd10 3)$(word $T/dev/mtd10 4)" = 01110 ]'
check "  no #67 lines" "! grep -q 'issue #67' $OUT"

echo "=== install.sh: 41.5 MiB slots, no image_oflt (issue #72): its own image"
# mkfixture devset --layout 415m: 14 partitions, slots of 0x2980000,
# flag/flagback/ri at mtd9/10/11; --running B as the unit in #72 reported
# it (mtd2 "image0", mtd3 "linux", flags {1,1,0,1,0,1})
$FX devset "$T/dev72a" --layout 415m
$FX devset "$T/dev72b" --layout 415m --running B
fresh72() {	# fresh72 a|b
	fresh
	rm -rf "${T:?}/dev"
	cp -r --reflink=auto "$T/dev72$1" "$T/dev"
	ALL72=$(cat $T/dev/mtd* | sha256sum | cut -d' ' -f1)
}
same72() { [ "$(cat $T/dev/mtd* | sha256sum | cut -d' ' -f1)" = "$ALL72" ]; }
fresh72 a; SLOTA=$(sha $T/dev/mtd2)
box "#72 layout, no terminal and no -y: stops after the dry run" 1 --
check "  every partition untouched, no reboot" 'same72 && [ ! -e $T/reboot.log ]'
says "41.5 MiB slots and no image_oflt (14 partitions), running from slot A"
says "NO FIBRE INTERNET"; says "^DRY RUN"; says "Nothing was written to flash"
fresh72 a
box "#72 layout, stock in slot A: installs" 0 -- -y
check "  its own image downloaded, not the other" "grep -q '/$F415\$' $T/curl.log && ! grep -q '/$FACT\$' $T/curl.log"
says "stock bootram loads slot B from 0x2a00000"
check "  slot B holds the image and its UBI at 7 MiB" "[ \"\$(dd if=$T/dev/mtd4 bs=1 skip=16 count=12 2>/dev/null)\" = OpenWrt-415M ] && [ \"\$(dd if=$T/dev/mtd4 bs=1 skip=$((0x700000)) count=4 2>/dev/null)\" = 'UBI#' ]"
check "  slot A untouched" '[ "$(sha $T/dev/mtd2)" = "$SLOTA" ]'
check "  one trial start: next B, default A" '[ "$(word $T/dev/mtd9 0) $(word $T/dev/mtd9 1) $(word $T/dev/mtd9 2)" = "0 1 1" ] && cmp -s $T/dev/mtd9 $T/dev/mtd10'
check "  rebooted" "[ -e $T/reboot.log ]"
fresh72 b; SLOTA=$(sha $T/dev/mtd2); SLOTB=$(sha $T/dev/mtd3)
box "#72 layout, stock in slot B: slot A becomes the default first" 0 -- -y
check "  default A, neither slot written" '[ "$(word $T/dev/mtd9 0) $(word $T/dev/mtd9 1) $(word $T/dev/mtd9 2)" = "0 0 1" ] && [ "$(sha $T/dev/mtd2)$(sha $T/dev/mtd3)" = "$SLOTA$SLOTB" ]'
fresh72 a; printf '\377' | dd of=$T/dev/mtd2 bs=1 seek=8192 conv=notrunc status=none; ALL72=$(cat $T/dev/mtd* | sha256sum | cut -d' ' -f1)
box "#72 layout, bad slot A: refused" 1 -- -y
check "  every partition untouched" same72
says "CRC mismatch"
fresh; box "34 MiB layout: takes the normal image" 0 -- -y
check "  the 41.5 MiB image is not downloaded" "! grep -q '/$F415\$' $T/curl.log"
check "  no word about the 41.5 MiB layout" "! grep -q '41.5 MiB' $OUT"
# a release whose two images got mixed up: the tools refuse either way
DX=$T/distx; rm -rf $DX; mkdir -p $DX; cp $D/slotcompose $D/slotwrite $D/bootflag $DX/
cp $D/$FACT $DX/$F415; cp $D/$F415 $DX/$FACT
python3 -I "$TOP/ci/stamp.py" $DX vTEST http://test.invalid/rel $FACT $F415 slotcompose slotwrite bootflag >/dev/null
SCRIPT=$DX/install.sh
fresh72 a; box "#72 layout, given the normal image: refused" 1 -- -y --bundle $DX
check "  every partition untouched" same72
fresh; box "34 MiB layout, given the 41.5 MiB image: refused" 1 -- -y --bundle $DX; untouched
SCRIPT=$D/install.sh

fresh72 a; sed -i 's/^mtd4: 02980000 00020000 "image1"/mtd4: 02200000 00020000 "image1"/' $T/dev/proc_mtd
box "#72 layout with one 34 MiB slot: unknown layout" 1 -- -y; says "not the stock G-2425G-A layout"
check "  nothing downloaded" "[ ! -e $T/curl.log ]"
fresh72 a; sed -i '/^mtd13: /d' $T/dev/proc_mtd
box "#72 layout without data: unknown layout" 1 -- -y; says "not the stock G-2425G-A layout"
fresh72 a; sed -i 's/^mtd5: 00800000 00020000 "config"/mtd5: 00f00000 00020000 "image_oflt"\nmtd6: 00800000 00020000 "config"/' $T/dev/proc_mtd
box "#72 slots with image_oflt: unknown layout" 1 -- -y; says "not the stock G-2425G-A layout"
fresh72 a; sed -i 's/^mtd3: [0-9a-f]\{8\} 00020000 "rootfs"/mtd3: 02980000 00020000 "rootfs"/' $T/dev/proc_mtd
box "#72 layout, rootfs as big as the slot" 1 -- -y; says "unexpected stock rootfs size"
fresh72 a; printf 'X-1234X-' | dd of=$T/dev/mtd11 bs=1 seek=48 conv=notrunc status=none
box "#72 layout: RI read from mtd11 (ri), not mtd12" 1 -- -y; says "not a G-2425G"

echo "=== install.sh: local bundle and resume"
fresh; mkdir -p $T/bundle && cp $D/slotcompose $D/slotwrite $D/bootflag $D/$FACT $T/bundle/
box "--bundle DIR (no download)" 0 -- -y --bundle $T/bundle
check "  no curl calls" "[ ! -e $T/curl.log ]"
check "  bundle files left in place" "[ -f $T/bundle/$FACT ]"
check "  slot B written" "cmp -s -n $(stat -c %s $T/expected-slotb.bin) $T/dev/mtd4 $T/expected-slotb.bin"
fresh; mkdir -p $T/work && cp $D/slotcompose $D/slotwrite $T/work/
box "resume: files already in the work dir are not fetched again" 0 -- -y
check "  only bootflag and the factory image downloaded" "[ \$(wc -l < $T/curl.log) = 2 ]"
fresh; mkdir -p $T/work && cp $D/slotcompose $T/work/ && printf 'x' >> $T/work/slotcompose
box "resume: a corrupt leftover is downloaded again" 0 -- -y
check "  slotcompose fetched again" "grep -q 'slotcompose\$' $T/curl.log"

echo "=== install.sh: UBI offset from slotcompose --print-layout"
# A release stamped with wrapper tools: slotcompose answers --print-layout as
# MODE says and runs the real binary otherwise; slotwrite logs its arguments
# to $T/sw.log, then runs the real one (or only logs and refuses, SWMODE=log).
#   old        every slotcompose released so far: usage on stderr, exit 2
#   malformed  exit 0 with a line the installer must not trust
#   other      a valid line with an offset that differs from the literal
mkdir -p "$T/real"
cp "$D/slotcompose" "$D/slotwrite" "$T/real/"
layout_release() {	# layout_release DIR MODE SWMODE
	local d=$1
	rm -rf "$d"; mkdir -p "$d"
	cp "$D/bootflag" "$D/$FACT" "$D/$F415" "$d/"
	cat > "$d/slotcompose" <<EOF
#!/bin/sh
case " \$* " in
*" --print-layout "*)
	case "$2" in
	old) echo "usage: slotcompose <factory.bin> <stock-slot> <out.bin>" >&2; exit 2 ;;
	malformed) echo "UBI_AT=junk SLOT_SIZE=0x2200000 KERNEL_MAX=0x5f0000"; exit 0 ;;
	other) echo "UBI_AT=0x720000 SLOT_SIZE=0x2200000 KERNEL_MAX=0x5f0000"; exit 0 ;;
	esac ;;
esac
exec "$T/real/slotcompose" "\$@"
EOF
	cat > "$d/slotwrite" <<EOF
#!/bin/sh
echo "slotwrite \$*" >> "$T/sw.log"
[ "$3" = log ] && exit 1
exec "$T/real/slotwrite" "\$@"
EOF
	chmod 755 "$d/slotcompose" "$d/slotwrite"
	python3 -I "$TOP/ci/stamp.py" "$d" vTEST "$BASE" "$FACT" "$F415" $TOOLS >/dev/null || { echo "stamp failed ($2)"; exit 1; }
}
for mode in old malformed; do
	layout_release "$T/lay-$mode" $mode run
	fresh; rm -f $T/sw.log
	SCRIPT=$T/lay-$mode/install.sh box "slotcompose --print-layout $mode: installs with the literal" 0 -- -y --bundle $T/lay-$mode
	check "  slotwrite dry run and write both got --ubi-at 0x700000" \
		"[ \$(grep -c -- '--ubi-at 0x700000' $T/sw.log) = 2 ] && [ \$(wc -l < $T/sw.log) = 2 ]"
	check "  slot B == compose-slot.py output" "cmp -s -n $(stat -c %s $T/expected-slotb.bin) $T/dev/mtd4 $T/expected-slotb.bin"
done
layout_release "$T/lay-other" other log
fresh; rm -f $T/sw.log
SCRIPT=$T/lay-other/install.sh box "slotcompose --print-layout wins over the literal" 1 -- -y --bundle $T/lay-other
untouched
check "  slotwrite got --ubi-at 0x720000 from --print-layout" "grep -q -- '--ubi-at 0x720000' $T/sw.log && ! grep -q -- '--ubi-at 0x700000' $T/sw.log"
rm -f $T/sw.log

echo "=== install-from-pc.sh: offline install over the LAN"
REALCURL=$(command -v curl)
if [ -n "$REALCURL" ] && command -v python3 >/dev/null; then
	mkdir -p $T/gh $T/pcbin
	cp $D/* $T/gh/
	# a stand-in for GitHub's release download URL
	python3 -I -u -m http.server 0 --bind 127.0.0.1 --directory $T/gh > $T/gh.log 2>&1 &
	GH=$!
	for i in $(seq 50); do grep -q 'port' $T/gh.log && break; sleep 0.1; done
	GHPORT=$(sed -n 's/.*port \([0-9]*\).*/\1/p' $T/gh.log | head -n 1)
	sh $D/install-from-pc.sh --base-url http://127.0.0.1:$GHPORT --ip 127.0.0.1 --serve-only > $T/pc.log 2>&1 &
	PC=$!
	for i in $(seq 100); do grep -q '^curl -fsSo /tmp/i.sh' $T/pc.log && break; sleep 0.1; done
	LINE=$(grep '^curl -fsSo /tmp/i.sh' $T/pc.log)
	check "PC helper verified the files and printed the paste line" "[ -n \"\$LINE\" ] && [ \$(grep -c 'SHA-256 OK' $T/pc.log) = 6 ]"
	check "  the line pins install.sh's SHA-256" "echo \"\$LINE\" | grep -q '$ISHA  /tmp/i.sh'"
	fresh; mkdir -p $T/boxtmp
	ln -sf "$REALCURL" $T/pcbin/curl
	N=$((N+1)); OUT=$(printf '%s/log/%02d.log' "$T" "$N")
	env -i PATH="$T/pcbin:$T/stub:$T/bin" HOME="$T" \
		G2425G_TEST=1 G2425G_PROC_MTD="$T/dev/proc_mtd" G2425G_DEV="$T/dev" \
		G2425G_CPUINFO="$T/dev/cpuinfo" G2425G_REBOOT="$T/stub/reboot" \
		G2425G_ROOT="$T/root" G2425G_MEMINFO="$T/meminfo" ASAN_OPTIONS=detect_leaks=0 \
		$BOXSH -c "$(echo "$LINE" | sed "s|/tmp/|$T/boxtmp/|g") -y --work $T/work" </dev/null >$OUT 2>&1
	rc=$?
	[ $rc = 0 ] && ok "[$N] the pasted line installs from the PC over HTTP (rc=0)" || bad "[$N] pasted line rc=$rc see $OUT"
	check "  slot B written" "cmp -s -n $(stat -c %s $T/expected-slotb.bin) $T/dev/mtd4 $T/expected-slotb.bin"
	check "  the PC served the files" "[ \$(grep -c 'GET /' $T/pc.log) -ge 5 ]"
	kill $PC; wait $PC 2>/dev/null
	check "  PC helper stops serving and cleans up" "! kill -0 $PC 2>/dev/null && [ -z \"\$(ls -d ${TMPDIR:-/tmp}/g2425g-vTEST.* 2>/dev/null)\" ]"
	printf 'x' >> $T/gh/$FACT
	sh $D/install-from-pc.sh --base-url http://127.0.0.1:$GHPORT --ip 127.0.0.1 --serve-only > $T/pc2.log 2>&1 &
	PC=$!; sleep 3; kill $PC 2>/dev/null; wait $PC; rc=$?
	check "PC helper refuses a tampered download" "grep -q 'SHA-256 mismatch' $T/pc2.log && ! grep -q '^curl -fsSo' $T/pc2.log"
	kill $GH 2>/dev/null; wait $GH 2>/dev/null
	# Finding the box, in a throwaway network namespace so that no probe can
	# reach a real router: loopback gets the stock addresses, and a fake
	# stock telnet banner answers on one of them.
	if command -v unshare >/dev/null && command -v ip >/dev/null && unshare -rn true 2>/dev/null; then
		cat > $T/boxns.sh <<'NSEOF'
# $1 helper, $2 bundle, $3 log, $4 address for the fake box ('' none), $5.. helper options
h=$1 b=$2 log=$3 box=$4; shift 4
ip link set lo up
for a in 192.168.1.254 192.168.1.1; do ip addr add $a/32 dev lo; done
if [ -n "$box" ]; then
	python3 -I -c '
import socket, sys
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind((sys.argv[1], 23)); s.listen(8)
while True:
    c, _ = s.accept(); c.sendall(b"\r\nG-2425G-A AONT\r\nlogin: "); c.close()
' "$box" &
	FAKE=$!
	sleep 0.5
fi
sh "$h" --bundle "$b" "$@" > "$log" 2>&1 &
P=$!
for i in $(seq 150); do
	grep -q -e '^curl -fsSo /tmp/i.sh' -e 'ERROR' "$log" && break
	kill -0 $P 2>/dev/null || break
	sleep 0.1
done
kill $P 2>/dev/null; wait $P 2>/dev/null
[ -n "${FAKE:-}" ] && kill $FAKE 2>/dev/null
exit 0
NSEOF
		unshare -rn sh $T/boxns.sh $D/install-from-pc.sh $D $T/pc4.log 192.168.1.1 --serve-only
		check "PC helper finds a box on 192.168.1.1 (Airtel builds) by itself" "grep -q 'the box is at 192.168.1.1' $T/pc4.log && grep -q '^curl -fsSo /tmp/i.sh http://192.168.1.1:' $T/pc4.log"
		unshare -rn sh $T/boxns.sh $D/install-from-pc.sh $D $T/pc5.log '' --serve-only
		check "PC helper stops when no box answers and nobody can be asked" "grep -q 'could not find the box. Pass --box' $T/pc5.log && ! grep -q '^curl -fsSo' $T/pc5.log"
		unshare -rn sh $T/boxns.sh $D/install-from-pc.sh $D $T/pc6.log '' --box 192.168.1.1 --serve-only
		check "PC helper takes --box without searching" "! grep -q 'Looking for the box' $T/pc6.log && grep -q '^curl -fsSo /tmp/i.sh http://192.168.1.1:' $T/pc6.log"
		unshare -rn sh $T/boxns.sh $D/install-from-pc.sh $D $T/pc7.log '' --box '192.168.1.1;x' --serve-only
		check "PC helper refuses a --box that is not an IPv4 address" "grep -q 'not an IPv4 address' $T/pc7.log && ! grep -q '^curl -fsSo' $T/pc7.log"
		# How the helpers end when the installer on the box ends; all at once
		cases='refuse download ok'
		helpers=sh
		if command -v pwsh >/dev/null; then helpers='sh ps1'; else echo "SKIP install-from-pc.ps1: no pwsh"; fi
		pids=
		for h in $helpers; do for c in $cases; do
			( unshare -rn python3 -I "$HERE/test-from-pc.py" "$HERE/install-from-pc.$h" $c > $T/end-$h-$c.log 2>&1
			  echo $? > $T/end-$h-$c.rc ) &
			pids="$pids $!"
		done; done
		wait $pids
		for h in $helpers; do for c in $cases; do
			check "install-from-pc.$h ends by itself and says why ($c)" "[ \"\$(cat $T/end-$h-$c.rc)\" = 0 ]"
		done; done
	else
		echo "SKIP finding the box: no unprivileged network namespace (unshare -rn)"
	fi
	sh "$TOP/installer/install-from-pc.sh" --serve-only > $T/pc3.log 2>&1
	check "PC helper template refuses to run" "grep -q 'unreleased template' $T/pc3.log"
else
	echo "SKIP install-from-pc.sh: no curl or python3"
fi

echo
echo "RESULT: $PASS passed, $FAIL failed  (logs: $T/log)"
[ "$FAIL" = 0 ]
