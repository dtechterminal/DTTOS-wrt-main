#!/bin/sh
# Host test for ci/regdb.sh: a made-up kernel.org, signer and OpenWrt as files.
# What the daily look says, what it pins, and that nothing wrong is taken.
#   tools/test/regdb-pin/test.sh
. "$(dirname "$0")/../apart.sh"
set -u
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
command -v gpg >/dev/null || { echo "gpg is missing: not run" >&2; exit 1; }
T=$(mktemp -d "${TMPDIR:-/tmp}/regdb-pin.XXXXXX")
trap 'gpgconf --homedir "$T/g" --kill all 2>/dev/null; gpgconf --homedir "$T/g2" --kill all 2>/dev/null; rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
REV=$(sed -n 's/^OPENWRT_BASE=//p' "$TOP/ci/build.sh")
PKG=package/firmware/wireless-regdb

# signer HOME: a key with a subkey that signs, as the real one -> its fingerprint
signer() {
	mkdir -m 700 "$1"
	gpg --homedir "$1" --batch -q --passphrase '' --quick-gen-key "Signer <signer@example.net>" ed25519 cert never 2>/dev/null
	f=$(gpg --homedir "$1" --batch --with-colons -k 2>/dev/null | sed -n 's/^fpr:*\([0-9A-F]*\):$/\1/p' | head -n 1)
	gpg --homedir "$1" --batch -q --passphrase '' --quick-add-key "$f" ed25519 sign never 2>/dev/null
	echo "$f"
}
SIGN=$(signer "$T/g"); signer "$T/g2" >/dev/null
gpg --homedir "$T/g" --batch --export > "$T/key"
export REGDB_ORG="file://$T/org" REGDB_KEY="file://$T/key" OPENWRT_RAW="file://$T/raw" REGDB_PIN="$T/pin" REGDB_SIGNER="$SIGN"

# org VERSION [SIGNER'S HOME]: a release, next to the ones before
org() {
	mkdir -p "$T/org"; n=wireless-regdb-$1.tar
	echo "rules of $1" > "$T/org/$n"
	rm -f "$T/org/$n.sign"
	gpg --homedir "${2:-$T/g}" --batch -q --detach-sign -o "$T/org/$n.sign" "$T/org/$n" 2>/dev/null
	xz -f "$T/org/$n"
	sums
}
sums() { { echo '-----BEGIN PGP SIGNED MESSAGE-----'; (cd "$T/org" && sha256sum -- *.tar.xz); } > "$T/sums"; mv "$T/sums" "$T/org/sha256sums.asc"; }
makefile() {
	printf 'PKG_NAME:=wireless-regdb\nPKG_VERSION:=%s\nPKG_RELEASE:=3\n\nPKG_SOURCE:=$(PKG_NAME)-$(PKG_VERSION).tar.xz\nPKG_SOURCE_URL:=@KERNEL/software/network/wireless-regdb/\nPKG_HASH:=old\n' "$1"
}
# base VERSION: what our OpenWrt has
base() { mkdir -p "$T/raw/$REV/$PKG"; makefile "$1" > "$T/raw/$REV/$PKG/Makefile"; }
# says WHAT RC ARGS...: the output and the exit code
says() {
	want=$1 rc=$2; shift 2
	got=$("$TOP/ci/regdb.sh" "$@" 2>"$T/err"); r=$?
	[ "$got" = "$want" ] && [ "$r" = "$rc" ]
}
# is TEXT, after a says
is() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2: $got ($r) $(cat "$T/err")"; fi; }

org 2030.09.03; base 2030.09.03
says '' 0 watch; is $? "OpenWrt is current: nothing to do"
org 2030.12.31
says 'pin 2030.12.31' 0 watch; is $? "a newer release is out"
says '2030.12.31' 0 pin && grep -qx "SHA256=$(sha256sum "$T/org/wireless-regdb-2030.12.31.tar.xz" | cut -d' ' -f1)" "$T/pin" && grep -qx "SIGNED_BY=$SIGN" "$T/pin"
is $? "pinned with its checksum and signer"
says "wireless-regdb 2030.12.31: the pin fits, signed by $SIGN" 0 verify && says '' 0 watch; is $? "and then there is nothing to do"
org 2031.02.01
says 'pin 2031.02.01' 0 watch && says "wireless-regdb 2030.12.31: the pin fits, signed by $SIGN" 0 verify; is $? "one more: the pin is old, and still right"
rm "$T"/org/*2031*; sums
base 2030.12.31; says 'drop 2030.12.31' 0 watch; is $? "OpenWrt has caught up: the pin goes"

# into the tree and out again
git init -q "$T/o"; mkdir -p "$T/o/$PKG"; M=$T/o/$PKG/Makefile
commit() { git -C "$T/o" add -A; git -C "$T/o" -c user.name=t -c user.email=t@example.net commit -qm t; }
makefile 2030.09.03 > "$M"; commit
says 'WiFi rules 2030.12.31 (configs/regdb.pin)' 0 apply "$T/o" && says 'WiFi rules 2030.12.31 (configs/regdb.pin)' 0 apply "$T/o" &&
	grep -qx 'PKG_VERSION:=2030.12.31' "$M" && grep -qx 'PKG_RELEASE:=1' "$M" && grep -qx "PKG_HASH:=$(sed -n 's/^SHA256=//p' "$T/pin")" "$M"
is $? "applied, twice is the same"
"$TOP/ci/regdb.sh" undo "$T/o"; git -C "$T/o" diff --quiet; is $? "undone"
for v in 2030.12.31 2031.01.15; do
	makefile $v > "$M"; commit
	says "WiFi rules $v (OpenWrt's; configs/regdb.pin has 2030.12.31 and can go)" 0 apply "$T/o" && git -C "$T/o" diff --quiet
	is $? "OpenWrt has $v: ours stays out by itself"
done
mv "$T/pin" "$T/pin.ok"; says "WiFi rules 2031.01.15 (OpenWrt's)" 0 apply "$T/o"; is $? "without a pin"
mv "$T/pin.ok" "$T/pin"; makefile 2030.09.03 | grep -v HASH > "$M"; commit
says '' 1 apply "$T/o"; is $? "a package that looks different stops the build"

# nothing wrong is taken, and not being able to look is said
cp "$T/pin" "$T/pin.ok"
org 2030.12.31 "$T/g2"; sed -i "s/^SHA256=.*/SHA256=$(sha256sum "$T/org/wireless-regdb-2030.12.31.tar.xz" | cut -d' ' -f1)/" "$T/pin"
says '' 1 verify && says '' 1 pin && grep -q 'no good signature' "$T/err"; is $? "signed by somebody else"
cat "$T/g2/pubring.kbx" > /dev/null; gpg --homedir "$T/g2" --batch --export > "$T/key2"
REGDB_KEY="file://$T/key2" says '' 1 verify; is $? "also when the key that comes is that other one"
cp "$T/pin.ok" "$T/pin"; org 2030.12.31; echo more | xz >> "$T/org/wireless-regdb-2030.12.31.tar.xz"
says '' 1 verify && says '' 1 pin; is $? "a file that does not fit its checksum"
sums; sed -i "s/^SHA256=.*/SHA256=$(sha256sum "$T/org/wireless-regdb-2030.12.31.tar.xz" | cut -d' ' -f1)/" "$T/pin"
says '' 1 verify && grep -q 'no good signature' "$T/err"; is $? "a changed file with a fitting checksum"
org 2030.12.31; cp "$T/pin.ok" "$T/pin"; sed -i 's/^SIGNED_BY=.*/SIGNED_BY=0000/' "$T/pin"
says '' 1 verify; is $? "a pin that names another signer"
rm "$T/pin"
for w in "rm $T/org/sha256sums.asc" "echo maintenance > $T/org/sha256sums.asc" "rm -r $T/raw/$REV" "printf 'PKG_VERSION:=\$(shell id)\n' > $T/raw/$REV/$PKG/Makefile"; do
	org 2030.12.31; base 2030.09.03
	eval "$w"
	says '' 3 watch && grep -q 'cannot look' "$T/err"; is $? "cannot look: ${w%% *}"
done

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
