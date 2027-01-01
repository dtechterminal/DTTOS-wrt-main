#!/bin/sh
# Host test of g2425g-dxs-extract -s (files that an earlier run put away), with
# made-up files and their SHA-256 in place of the real ones, which are not ours
# to ship. Reading the stock firmware itself needs that firmware: not here.
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-dxs.XXXXXX")
trap 'rm -rf "$T"' EXIT
P=0; F=0
eq() { if [ "$2" = "$3" ]; then P=$((P + 1)); else F=$((F + 1)); echo "FAIL $1 (got '$2', want '$3')"; fi; }

mkdir "$T/src" "$T/kept"
cp "$HERE"/../src/*.[ch] "$T/src/"
names=$(sed -n 's/^.*{ "lib.*, "\(DXS_[A-Z0-9_]*\.bin\)",$/\1/p' "$T/src/dxs-extract.c")
for n in $names; do
	head -c 5000 /dev/urandom > "$T/kept/$n"
	old=$(grep -A2 "\"$n\"" "$T/src/dxs-extract.c" | grep -o '[0-9a-f]\{64\}' | head -n 1)
	sed -i "s/$old/$(sha256sum < "$T/kept/$n" | cut -d ' ' -f 1)/" "$T/src/dxs-extract.c"
done
eq "two files" "$(echo $names | wc -w)" 2
${HOSTCC:-cc} -std=gnu11 -Wall -Wextra -Wno-unused-parameter -fsanitize=address,undefined -o "$T/x" "$T/src/dxs-extract.c" "$T/src/LzmaDec.c" || exit 1
x() { ASAN_OPTIONS=detect_leaks=0 "$T/x" "$@" >/dev/null 2>&1; echo $?; }
same() { for n in $names; do cmp -s "$T/kept/$n" "$1/$n" || return 1; done; echo same; }

eq "check" "$(x -n -s "$T/kept")" 0
eq "copy" "$(x -s "$T/kept" -o "$T/out") $(same "$T/out")" "0 same"
eq "copy again" "$(x -s "$T/kept" -o "$T/out") $(same "$T/out")" "0 same"
eq "check writes nothing" "$(x -n -s "$T/kept" -o "$T/none") $(ls "$T/none" 2>/dev/null)" "0 "
eq "with an image as well: usage" "$(x -s "$T/kept" /dev/null)" "$(x -s "$T/kept" x)"
[ "$(x -s "$T/kept" /dev/null)" != 0 ] && P=$((P + 1)) || { F=$((F + 1)); echo "FAIL -s with an image is accepted"; }
n=$(echo $names | cut -d ' ' -f 2)
cp "$T/kept/$n" "$T/good"
printf x | dd of="$T/kept/$n" bs=1 seek=99 conv=notrunc 2>/dev/null
rm -rf "$T/out"
eq "one byte changed: no, and nothing is copied" "$(x -s "$T/kept" -o "$T/out") $(x -n -s "$T/kept") $(ls "$T/out" 2>/dev/null)" "2 2 "
rm "$T/kept/$n"
eq "one file missing" "$(x -s "$T/kept" -o "$T/out")" 2
head -c 4999 "$T/good" > "$T/kept/$n"
eq "one file short" "$(x -n -s "$T/kept")" 2
eq "no directory" "$(x -n -s "$T/nowhere")" 2

echo "g2425g-dxs-extract: $P passed, $F failed"
[ "$F" = 0 ]
