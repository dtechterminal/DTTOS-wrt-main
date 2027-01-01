#!/bin/sh
# Host test for ci/sqlite.sh: a made-up sqlite.org and package feed as files.
# What the daily look says, what it pins, and that nothing wrong is taken.
#   tools/test/sqlite-pin/test.sh
. "$(dirname "$0")/../apart.sh"
set -u
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/sqlite-pin.XXXXXX")
trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL+1)); printf 'FAIL %s\n' "$1"; }
REV=0123456789012345678901234567890123456789
export SQLITE_ORG="file://$T/org" FEED_RAW="file://$T/raw" SQLITE_PIN="$T/pin" FEEDS_CONF="$T/feeds.conf"
echo "src-git packages https://example.net/packages.git^$REV" > "$FEEDS_CONF"

# org VERSION NUMBER: what sqlite.org has
org() {
	mkdir -p "$T/org/2027"; rm -f "$T"/org/2027/*
	echo "source of $1" > "$T/org/2027/sqlite-autoconf-$2.tar.gz"
	sum=$(python3 -c 'import hashlib,sys;print(hashlib.sha3_256(open(sys.argv[1],"rb").read()).hexdigest())' "$T/org/2027/sqlite-autoconf-$2.tar.gz")
	printf '<pre>\nPRODUCT,VERSION,RELATIVE-URL,SIZE-IN-BYTES,SHA3-HASH\nPRODUCT,%s,2027/sqlite-src-%s.zip,1,%s\nPRODUCT,%s,2027/sqlite-autoconf-%s.tar.gz,99,%s\n</pre>\n' \
		"$1" "$2" "$sum" "$1" "$2" "$sum" > "$T/org/download.html"
}
# feed WHERE VERSION NUMBER
feed() {
	mkdir -p "$T/raw/$1/libs/sqlite3"
	printf 'PKG_NAME:=sqlite\nPKG_VERSION:=%s\nPKG_SRC_VERSION:=%s\nPKG_RELEASE:=4\n\nPKG_SOURCE:=$(PKG_NAME)-autoconf-$(PKG_SRC_VERSION).tar.gz\nPKG_SOURCE_URL:=https://www.sqlite.org/2026/\nPKG_HASH:=old\n' "$2" "$3" > "$T/raw/$1/libs/sqlite3/Makefile"
}
# says WHAT RC ARGS...: the output and the exit code
says() {
	want=$1 rc=$2; shift 2
	got=$("$TOP/ci/sqlite.sh" "$@" 2>"$T/err"); r=$?
	[ "$got" = "$want" ] && [ "$r" = "$rc" ]
}

org 3.90.0 3900000; feed $REV 3.90.0 3900000; feed HEAD 3.90.0 3900000
if says '' 0 watch; then ok "the feed is current: nothing to do"; else bad "the feed is current: $got $(cat "$T/err")"; fi
org 3.90.1 3900100
if says 'pin 3.90.1' 0 watch; then ok "a newer one is out"; else bad "a newer one is out: $got"; fi
feed HEAD 3.90.1 3900100
if says 'feed 3.90.1' 0 watch; then ok "the feed has it already: its pin moves, no pin of our own"; else bad "the feed has it: $got"; fi
feed HEAD 3.90.0 3900000
if says '3.90.1' 0 pin && grep -qx "SHA256=$(sha256sum "$T/org/2027/sqlite-autoconf-3900100.tar.gz" | cut -d' ' -f1)" "$T/pin" &&
	says 'SQLite 3.90.1: the pin fits' 0 verify && says '' 0 watch; then ok "pinned, and then there is nothing to do"; else bad "pin: $got $(cat "$T/pin" "$T/err")"; fi
feed $REV 3.90.1 3900100
if says 'drop 3.90.1' 0 watch; then ok "the feed caught up: the pin goes"; else bad "the feed caught up: $got"; fi
org 3.100.0 3100000; feed HEAD 3.90.1 3900100
says '' 0 watch; case $got in *'pin 3.100.0'*) bad "3.100.0 has no number like the others, so it is not taken blindly" ;; *) [ $r = 3 ] && ok "a version that does not fit its file: cannot look" || bad "odd version: $got $r" ;; esac

# into the feed and out again
git init -q "$T/f"; mkdir -p "$T/f/libs/sqlite3"
org 3.90.1 3900100; feed $REV 3.90.0 3900000; cp "$T/raw/$REV/libs/sqlite3/Makefile" "$T/f/libs/sqlite3/"
git -C "$T/f" add -A; git -C "$T/f" -c user.name=t -c user.email=t@example.net commit -qm t
M=$T/f/libs/sqlite3/Makefile
"$TOP/ci/sqlite.sh" apply "$T/f" >/dev/null && "$TOP/ci/sqlite.sh" apply "$T/f" >/dev/null
if grep -qx 'PKG_VERSION:=3.90.1' "$M" && grep -qx 'PKG_SRC_VERSION:=3900100' "$M" && grep -qx 'PKG_SOURCE_URL:=https://www.sqlite.org/2027/' "$M" &&
	grep -qx "PKG_HASH:=$(sed -n 's/^SHA256=//p' "$T/pin")" "$M"; then ok "applied, twice is the same"; else bad "apply: $(cat "$M")"; fi
"$TOP/ci/sqlite.sh" undo "$T/f"
if git -C "$T/f" diff --quiet; then ok "undone"; else bad "undo"; fi
sed -i 's/3.90.0/3.91.0/; s/3900000/3910000/' "$M"; git -C "$T/f" -c user.name=t -c user.email=t@example.net commit -qam t
"$TOP/ci/sqlite.sh" apply "$T/f" >/dev/null
if grep -qx 'PKG_VERSION:=3.91.0' "$M"; then ok "never older than the feed"; else bad "never older than the feed"; fi

# nothing wrong is taken, and not being able to look is said
echo "another file" > "$T/org/2027/sqlite-autoconf-3900100.tar.gz"
if says '' 1 pin && says '' 1 verify; then ok "a file that does not fit its checksum"; else bad "a file that does not fit: $got $r"; fi
org 3.90.1 3900100; sed -i 's/^SHA256=.*/SHA256='"$(printf '%064d' 0)"'/' "$T/pin"
if says '' 1 verify; then ok "a wrong checksum in the pin"; else bad "a wrong checksum in the pin: $got"; fi
rm "$T/pin"
for w in "rm $T/org/download.html" "echo maintenance > $T/org/download.html" "rm -r $T/raw/HEAD" "rm -r $T/raw/$REV" "printf 'PKG_VERSION:=3.x;id\n' > $T/raw/$REV/libs/sqlite3/Makefile"; do
	org 3.90.1 3900100; feed $REV 3.90.0 3900000; feed HEAD 3.90.0 3900000
	eval "$w"
	if says '' 3 watch && grep -q 'cannot look' "$T/err"; then ok "cannot look: ${w%% *}"; else bad "cannot look ($w): $got $r"; fi
done

# another program with SQLite inside
mkdir -p "$T/root/usr/lib"; printf 'x\0SQLite format 3\0' | tee "$T/root/usr/lib/libsqlite3.so.0" > "$T/root/usr/lib/other"
if says "$T/root/usr/lib/other" 0 scan "$T/root"; then ok "a program with a copy of its own"; else bad "scan: $got"; fi
rm "$T/root/usr/lib/other"
if says '' 0 scan "$T/root"; then ok "none"; else bad "scan, none: $got"; fi

echo "$PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
