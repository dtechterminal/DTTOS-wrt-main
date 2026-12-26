#!/bin/sh
# Host tests for g2425g-gpon: the shell tools' traces, the PON PHY and monitor
# drivers' own C against a fake chip (test_en7523.c), and the cortex.gpon
# rpcd plugin against fake driver files (host ucode of the OpenWrt tree,
# openwrt/staging_dir/hostpkg; skipped without it).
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
	-fsanitize=address,undefined -fno-sanitize-recover=undefined \
	-I"$tmp/inc" -I"$here" -I"$src/include" -o "$tmp/test-en7523" "$here/test_en7523.c"
"$tmp/test-en7523" "$here"
"$tmp/test-en7523" --en7528 > "$tmp/en7528-rx.trace"
if cmp -s "$tmp/en7528-rx.trace" "$here/expected/en7528-rx.trace"; then
	echo "en7528: the same register writes as before"
else
	echo "FAIL en7528: other register writes than expected/en7528-rx.trace"
	diff -u "$here/expected/en7528-rx.trace" "$tmp/en7528-rx.trace" || exit 1
fi

if [ -x "$U/bin/ucode" ]; then
	mkdir "$tmp/real" "$tmp/root"
	ln -s "$U/lib/ucode/fs.so" "$tmp/real/realfs.so"
	GPON_TEST_ROOT=$tmp/root LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$here/stubs/*.uc" \
		-L "$tmp/real/*.so" -L "$U/lib/ucode/*.so" "$here/test-status.uc" \
		"$here/../files/cortex-gpon.uc" "$here/../files/gpon.sh"
else
	echo "cortex.gpon status: SKIPPED (no host ucode in $U)"
fi
