#!/bin/sh
# Host tests for g2425g-gpon-onu: the activation engine, the laser safety
# controller and the identity parsers (../test, the same C files that go
# into gpon-onu.ko). The shell tools' traces are tested in package
# g2425g-gpon (tests/test-scripts.sh).
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -e
here=$(cd "$(dirname "$0")" && pwd)
make -s -C "$here/../test"
# the GN25L98's transmit part, which is in no image, against a made-up chip
gpon=$here/../../g2425g-gpon
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
sed -n 's/^#include <\(linux\/.*\)>$/\1/p' "$here/../src/gn25l98-onu.c" "$here/../src/onu-optics.h" \
	"$gpon/src/include/g2425g_gn25.h" | sort -u | while read -r h; do
	mkdir -p "$tmp/inc/${h%/*}"
	echo '#include "kstub.h"' > "$tmp/inc/$h"
done
${CC:-cc} -std=gnu11 -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter -Wno-unused-variable \
	-Wno-sign-compare -Wno-missing-field-initializers -Wno-format -Wno-pointer-sign \
	-fsanitize=address,undefined -fno-sanitize-recover=undefined -DG2425G_GN25L98_TX \
	-I"$tmp/inc" -I"$gpon/tests" -I"$gpon/src/include" -o "$tmp/test-gn25l98" "$here/test_gn25l98.c"
"$tmp/test-gn25l98"
