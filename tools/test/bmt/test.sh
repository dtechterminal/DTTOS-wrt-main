#!/bin/sh
# Host test of the property econet,bmt-no-init-write (the patch that adds it is
# in openwrt-patches). The driver is the router's own, from the OpenWrt base,
# without and with our patch, on a made-up flash (test.c):
#   - without the property both do the same: every write and erase, every
#     answer and the whole flash afterwards
#   - with it nothing is written or erased at the start, and the blocks are
#     found in the same places
# and the same for the few lines in spinand_probe() (kernel patch 903).
# The driver comes from the network; BMT_SRC=<en75_bmt.c of the base> is taken
# in its place.
. "$(dirname "$0")/../apart.sh"
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fail() { echo "FAIL $*"; exit 1; }
F=target/linux/econet/files/drivers/mtd/nand/en75_bmt.c
P=$(grep -l '^+.*"econet,bmt-no-init-write"' "$TOP"/openwrt-patches/*.patch) || fail "no patch has the property"
[ "$(printf '%s\n' "$P" | wc -l)" = 1 ] || fail "more than one patch has the property: $P"

mkdir -p "$W/old/$(dirname $F)" "$W/inc/linux"
if [ -n "${BMT_SRC:-}" ]; then cp "$BMT_SRC" "$W/old/$F"
else
	curl -fsSL --retry 3 -o "$W/old/$F" \
		"https://raw.githubusercontent.com/openwrt/openwrt/$(RELEASE=test "$TOP/ci/build.sh" base)/$F"
fi
cp -r "$W/old" "$W/new"
apply() { (cd "$1" && GIT_CEILING_DIRECTORIES=$W git apply --include="$F" "$2") || fail "$2 does not apply"; }
for p in "$TOP"/openwrt-patches/*.patch; do
	grep -q "^+++ b/$F" "$p" || continue
	[ "$p" = "$P" ] || apply "$W/old" "$p"
	apply "$W/new" "$p"
done
! cmp -s "$W/old/$F" "$W/new/$F" || fail "the patch does not change the driver"

# <linux/...> and mtk_bmt.h are empty files: everything is in kernel.h
for h in $(sed -n 's/^#include [<"]\(.*\)[>"].*/\1/p' "$W/new/$F"); do : > "$W/inc/$h"; done
for v in old new; do
	"${CC:-cc}" -g -O1 -Wall -Werror -Wno-unused -Wno-sign-compare -fsanitize=address,undefined -fno-sanitize-recover=all \
		-DDRIVER="\"$W/$v/$F\"" -I"$W/inc" -include "$HERE/kernel.h" -o "$W/$v/test" "$HERE/test.c"
done
export ASAN_OPTIONS=detect_leaks=0

NO=econet,bmt-no-init-write
for c in clean rest no-bmt no-bbt remap no-bmt-remap; do
	"$W/old/test" $c > "$W/old/out"
	"$W/new/test" $c > "$W/new/out"
	cmp "$W/old/out" "$W/new/out" || fail "$c: without the property the driver does something else than before"
	"$W/new/test" $c $NO > "$W/with"
	# up to the answer of the start
	sed '/^init /q' "$W/with" > "$W/start"
	! grep -qE '^(write|erase|copy)' "$W/start" || fail "$c: with the property something is written at the start"
	[ "$(grep -E '^(init|size)' "$W/old/out")" = "$(grep -E '^(init|size)' "$W/with")" ] ||
		fail "$c: with the property blocks are found in other places"
	cp "$W/old/out" "$W/$c.without"; cp "$W/with" "$W/$c.with"
	echo "ok   $c: the same as before without the property, nothing written at the start with it"
done
# the cases are what they say: the driver does write and erase where it should
grep -q '^erase 245' "$W/rest.without" || fail "rest: nothing was erased without the property"
grep -q '^write .* data 1' "$W/no-bmt.without" || fail "no-bmt: no table was written without the property"
grep -q '^init 0' "$W/no-bmt.with" || fail "no-bmt: the start failed"
grep -q '^init -' "$W/no-bbt.with" || fail "no-bbt: the start did not fail"
for c in remap no-bmt-remap; do
	grep -q '^remap 1' "$W/$c.with" && sed -n '/^init/,$p' "$W/$c.with" | grep -q '^write .* data 1' ||
		fail "$c: a block that wears out later is not remapped or its table not written"
done
echo "ok   a later remap writes the tables, with the property too"

# spinand_probe(): the lines that kernel patch 903 takes out (-) and puts in (+)
lines() {
	sed -n '/^+--- a\/drivers\/mtd\/nand\/spi\/core.c/,/^-- $/s/^+//p' "$P" | sed '1,/^@@/d' |
		awk -v drop="$1" '/^ \tmtk_bmt|^[-+]/ { on = 1 } on && substr($0, 1, 1) != drop { print substr($0, 2) }'
}
probe() {
	echo "static int probe_$1(void) { int ret = 0;"
	lines "$2"
	echo "return 0; err_spinand_cleanup: return ret ? ret : 1; }"
}
{ probe old +; probe new -; } > "$W/probe.h"
grep -c 'mtk_bmt_attach(mtd)' "$W/probe.h" | grep -qx 2 || fail "the lines of spinand_probe() are not in $P"
cat > "$W/probe.c" <<'EOF'
static struct device_node node;
static struct { struct { struct device_node *of_node; } dev; } spi = { { &node } };
static struct { __typeof__(spi) *spi; } memory = { &spi }, *mem = &memory;
static int tables, registered;
#define mtk_bmt_attach(m) tables
#define mtd_device_register(m, a, b) (registered++, 0)
#define dev_err(d, ...) quiet(__VA_ARGS__)
#include "probe.h"
int main(void)
{
	const char *const with[] = { "econet,bmt-no-init-write", NULL };
	for (int i = 0; i < 4; i++) {
		int ret, was;
		tables = i & 1 ? -EIO : 0;
		node.props = i & 2 ? with : NULL;
		registered = 0; ret = probe_old(); was = registered;
		if (ret || was != 1) { puts("FAIL the old lines did not register the flash"); return 1; }
		registered = 0; ret = probe_new();
		if (i == 3 ? ret != -EIO || registered : ret || registered != 1) {
			printf("FAIL case %d: %d, registered %d\n", i, ret, registered); return 1;
		}
	}
	return 0;
}
EOF
"${CC:-cc}" -Wall -Werror -Wno-unused -I"$W" -include "$HERE/kernel.h" -o "$W/probe" "$W/probe.c"
"$W/probe"
echo "ok   the flash is left out only with the property and without tables"
echo "bmt: all passed"
