#!/bin/sh
# Host test of cryptdrive: makes encrypted drives in files and changes their keys,
# and the PC's own cryptsetup reads what it made and the other way round. Opening
# one needs root and the device mapper, so that is a router test
# (notes/encrypted-usb-drives.md). Skipped without libcryptsetup's headers.
. "$(dirname "$0")/../../../tools/test/apart.sh"
here=$(cd "$(dirname "$0")" && pwd)
pkg-config --exists libcryptsetup devmapper 2>/dev/null || { echo "skip cryptdrive (no libcryptsetup headers)"; exit 0; }
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# shellcheck disable=SC2046
${CC:-cc} -O2 -Wall -Wextra -Werror -o "$tmp/cd" "$here/../src/cryptdrive.c" $(pkg-config --cflags --libs libcryptsetup devmapper) || exit 1
fail=0
# code, what: runs cryptdrive with what comes on standard input
want() { w=$1 t=$2; shift 2; "$tmp/cd" "$@" > "$tmp/out" 2> "$tmp/err"; r=$?; if [ "$r" = "$w" ]; then echo "ok   $t"; else echo "FAIL $t: $r, not $w ($(head -n 1 "$tmp/err"))"; fail=1; fi; }
two() { printf '%s\0%s' "$1" "$2"; }
D=$tmp/drive PW='correct horse' NEW='battery staple' KEY=0123456789abcdef
truncate -s 80M "$D"

want 4 "an empty file is no encrypted drive" info "$D"
printf %s "$PW" | want 0 "make one" format "$D" "My Drive"
want 0 "read its header" info "$D"
for w in '"cipher": "aes-xts-plain64"' '"key_bits": 256' '"sector": 4096' '"memory_kb": 32768' '"slots": 1'; do
	grep -qF "$w" "$tmp/out" && echo "ok   $w" || { echo "FAIL $w: $(cat "$tmp/out")"; fail=1; }
done
two 'wrong horse' "$NEW" | want 2 "a wrong password changes nothing" passwd "$D"
two "$PW" "$KEY" | want 0 "the router's own key" add "$D"
two "$PW" "$NEW" | want 0 "a new password" passwd "$D"
two "$PW" x | want 2 "the old one is over" passwd "$D"
printf %s "$KEY" | want 0 "the router's key goes" drop "$D"
printf %s "$KEY" | want 2 "and opens nothing" drop "$D"
want 0 "one key is left" info "$D"; grep -qF '"slots": 1' "$tmp/out" || { echo "FAIL $(cat "$tmp/out")"; fail=1; }
! grep -qF -e horse -e staple -e "$KEY" "$tmp/out" "$tmp/err" || { echo "FAIL a password is in the output"; fail=1; }

if command -v cryptsetup > /dev/null; then
	printf %s "$NEW" | cryptsetup open --test-passphrase --key-file - "$D" && echo "ok   the PC's cryptsetup opens it" || { echo "FAIL the PC's cryptsetup"; fail=1; }
	truncate -s 40M "$tmp/pc"
	printf %s "$PW" | cryptsetup luksFormat -q --type luks2 --pbkdf-memory 65536 --pbkdf-force-iterations 4 --key-file - "$tmp/pc" 2> /dev/null
	two "$PW" "$NEW" | want 0 "a drive that the PC made" passwd "$tmp/pc"
else echo "skip the PC's side (no cryptsetup)"; fi
exit $fail
