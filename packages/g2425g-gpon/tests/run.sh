#!/bin/sh
# Host tests for g2425g-gpon: the shell tools' traces, the PON PHY and monitor
# drivers' own C against a fake chip (test_en7523.c), and the cortex.gpon
# rpcd plugin against fake driver files (host ucode of the OpenWrt tree,
# openwrt/staging_dir/hostpkg; skipped without it).
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
U=${UCODE_HOST:-$root/openwrt/staging_dir/hostpkg}
sh "$here/test-scripts.sh"

# every kernel header but the package's own is kstub.h
src=$here/../src
find "$src" -name '*.[ch]' -exec sed -n 's/^#include <\(linux\/.*\)>$/\1/p' {} + | sort -u |
	grep -vE '^linux/(errno|optical_frontend|phy/phy-airoha-xpon)\.h$' | while read -r h; do
	mkdir -p "$tmp/inc/${h%/*}"
	echo '#include "kstub.h"' > "$tmp/inc/$h"
done
${CC:-cc} -std=gnu11 -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter -Wno-unused-variable \
	-Wno-sign-compare -Wno-missing-field-initializers \
	-fsanitize=address,undefined -fno-sanitize-recover=undefined -pthread \
	-I"$tmp/inc" -I"$here" -I"$src/include" -o "$tmp/test-en7523" "$here/test_en7523.c"
"$tmp/test-en7523" "$here"
# the optics drivers against made-up chips
for f in "$here/test_optics.c" "$src/bosa-rx-semtech.c" "$src/ux3320.c"; do
	${CC:-cc} -std=gnu11 -O1 -g -Wall -Wextra -Werror -Wno-unused-parameter -Wno-unused-variable \
		-Wno-sign-compare -Wno-missing-field-initializers -Wno-format -Wno-pointer-sign \
		-fsanitize=address,undefined -fno-sanitize-recover=undefined \
		-I"$tmp/inc" -I"$here" -I"$src" -I"$src/include" -c -o "$tmp/$(basename "$f" .c).o" "$f"
done
${CC:-cc} -fsanitize=address,undefined -o "$tmp/test-optics" "$tmp/test_optics.o" "$tmp/bosa-rx-semtech.o" "$tmp/ux3320.o"
ASAN_OPTIONS=detect_leaks=0 "$tmp/test-optics"
# recorded with the sources from before the EN7523 came, with the MAC and without
for t in rx phy; do
	a=--en7528
	[ $t = rx ] || a=--en7528-phy
	"$tmp/test-en7523" $a > "$tmp/en7528-$t.trace"
	if cmp -s "$tmp/en7528-$t.trace" "$here/expected/en7528-$t.trace"; then
		echo "en7528-$t: the same register writes as before"
	else
		echo "FAIL en7528: other register writes than expected/en7528-$t.trace"
		diff -u "$here/expected/en7528-$t.trace" "$tmp/en7528-$t.trace" || exit 1
	fi
done

if [ -x "$U/bin/ucode" ]; then
	mkdir "$tmp/real" "$tmp/root"
	ln -s "$U/lib/ucode/fs.so" "$tmp/real/realfs.so"
	GPON_TEST_ROOT=$tmp/root LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$here/stubs/*.uc" \
		-L "$tmp/real/*.so" -L "$U/lib/ucode/*.so" "$here/test-status.uc" \
		"$here/../files/cortex-gpon.uc" "$here/../files/gpon.sh"
else
	echo "cortex.gpon status: SKIPPED (no host ucode in $U)"
fi
