#!/bin/sh
# Host tests for the EN7571 optics driver: the driver's own C against a fake
# chip (test_en7571.c), once as it is built for a router and once with the
# transmitter code, and a check that the normal build has no such code.
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -e
here=$(cd "$(dirname "$0")" && pwd)
src=$here/../src
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# stand-ins for the kernel headers (the C library needs the real errno.h)
mkdir -p "$tmp/inc/linux/gpio"
cat "$src"/*.[ch] "$here/../../g2425g-gpon/src/include/linux/optical_frontend.h" |
	sed -n 's/^#include <\(linux\/.*\)>$/\1/p' | grep -vE '^linux/(optical_frontend|errno).h$' |
	sort -u | while read -r h; do echo '#include "kstub.h"' >"$tmp/inc/$h"; done
cp "$here/../../g2425g-gpon/src/include/linux/optical_frontend.h" "$tmp/inc/linux/"

build() {
	out=$1; shift
	${CC:-cc} -std=gnu11 -O1 -g -Wall -Wextra -Werror -Wno-unused -Wno-unused-parameter \
		-Wno-missing-field-initializers -Wno-sign-compare \
		-fsanitize=address,undefined -fno-sanitize-recover=undefined \
		-I"$tmp/inc" -I"$here" -I"$here/../../g2425g-gpon-onu/src" "$@" -o "$tmp/$out" "$here/test_en7571.c"
}
# the two builds side by side
{ build rx && "$tmp/rx"; } &
rx=$!
{ build tx -DEN7571_ALLOW_LASER_TRANSMIT && "$tmp/tx"; } &
tx=$!
wait $rx
wait $tx

bad=0
no() { echo "FAIL $*"; bad=1; }
# an EN7571 gets the same transfers in the same order as before the EN7570
for b in rx tx; do
	"$tmp/$b" --trace >"$tmp/$b.trace" || no "$b: the trace run failed"
	diff "$here/expected/en7571-$b.trace" "$tmp/$b.trace" | head -20 | grep . && no "$b: the EN7571's transfers changed"
done
# the build option is off unless make is given it, and the package says "n"
grep -q 'KERNEL_MAKE.*EN7571_ALLOW_LASER_TRANSMIT=n modules' "$here/../Makefile" ||
	no "the package Makefile does not pass EN7571_ALLOW_LASER_TRANSMIT=n"
[ "$(sed -n '/^ifeq/,/^else/p' "$src/Kbuild" | grep -c en7571-tx)" = "$(grep -c '^[^#]*en7571-tx' "$src/Kbuild")" ] ||
	no "Kbuild names en7571-tx outside the option"
grep -q 'en7571-laser' "$here/../Makefile" && no "the package ships the laser module"
# the device tree proposal reads as many calibration bytes as the driver
n=$(sed -n 's/^#define EN7571_CAL_BYTES[[:space:]]*\(0x[0-9a-f]*\).*/\1/p' "$src/en7571-hw.h")
grep -q "reg = <0x[0-9a-f]* $n>;" "$here/../dts/rh821gwv-pon-rx.dtsi" || no "calibration size: dts and en7571-hw.h differ"
grep -vE '^( \*|/\*)' "$here/../dts/rh821gwv-pon-rx.dtsi" | grep -qE 'gpio|disable' && no "the device tree proposal names a pin"
# the receive-only source without the transmitter's parts
${CC:-cc} -E -P -I"$tmp/inc" -I"$here" "$src/en7571-main.c" |
	sed -n '/^enum en757x_chip\|^enum en7571_chip/,$p' >"$tmp/main.i"
grep -nE 'gpiod?_|readl|en7571_tx_(probe|reset|program|go|off|clear)' "$tmp/main.i" && no "transmitter code in the receive-only build"
[ "$(grep -o 'i2c_master_send(' "$tmp/main.i" | wc -l)" = 1 ] || no "more than one place writes to the chip"
[ $bad = 0 ] && echo "en7571: the normal build has no transmitter code and one gated write"
exit $bad
