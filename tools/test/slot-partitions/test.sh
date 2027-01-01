#!/bin/sh
# Host test of the kernel's choice of slot on a G-2425G (openwrt-patches/0090,
# ofpart_nokia_g2425g.c): "ubi" and "wifi-cal" have to lie in the slot that the
# bootloader started, whatever the boot record looks like. The real file, taken
# out of the patch, with stand-ins for the few kernel functions it calls.
#
#   tools/test/slot-partitions/test.sh
. "$(dirname "$0")/../apart.sh"
set -eu
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-slotparts.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/linux/mtd"
# the patch in the patch: each line has one "+" of 0090 and one of 905
for f in c h; do
	sed -n "/^++++ b\/drivers\/mtd\/parsers\/ofpart_nokia_g2425g\.$f\$/,/^+--- /p" "$TOP"/openwrt-patches/0090-*.patch |
		sed -n 's/^++//p' | grep -v '^++ b/' > "$T/ofpart_nokia_g2425g.$f"
done
[ -s "$T/ofpart_nokia_g2425g.c" ] && [ -s "$T/ofpart_nokia_g2425g.h" ]
for h in mtd/mtd mtd/partitions string unaligned; do echo '#include "shim.h"' > "$T/linux/$h.h"; done
cat > "$T/shim.h" <<'C'
#ifndef SHIM_H
#define SHIM_H
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
typedef uint8_t u8;
typedef uint32_t u32;
#define EUCLEAN_ 117
struct mtd_info { const char *name; };
struct mtd_partition { const char *name; uint64_t offset, size; };
int mtd_read(struct mtd_info *, uint64_t, size_t, size_t *, u8 *);
static inline int mtd_is_bitflip(int e) { return e == -EUCLEAN_; }
static inline u32 get_unaligned_le32(const u8 *p) { return p[0] | p[1] << 8 | p[2] << 16 | (u32)p[3] << 24; }
#define swap(a, b) do { __typeof__(a) t_ = a; a = b; b = t_; } while (0)
#define pr_info(...) do { } while (0)
#endif
C
cat > "$T/main.c" <<'C'
#define CONFIG_MTD_OF_PARTS_NOKIA_G2425G 1
#include "ofpart_nokia_g2425g.c"
static int pass, fail;
static uint64_t SIZE;
static u8 rec[2][24], hdr[2][48];
static int err[2];	/* what reading flag, flagback gives */
#define A 0x80000ull
#define B (A + SIZE)
#define FLAG 0xa000000ull
int mtd_read(struct mtd_info *m, uint64_t off, size_t len, size_t *got, u8 *buf)
{
	int b = off == FLAG + 0x40000;
	*got = 0;
	if (off == FLAG || b) {
		if (err[b] && err[b] != -EUCLEAN_)
			return err[b];
		memcpy(buf, rec[b], len), *got = len;
		return err[b];
	}
	if (off != A && off != B)
		return -EIO;
	memcpy(buf, hdr[off == B], len), *got = len;
	return 0;
}
static void word(int copy, u32 v) { memset(rec[copy], 0xff, 24); memcpy(rec[copy] + 20, &v, 4); }
static void image(int slot, const char *v) { memset(hdr[slot], 0, 48); memcpy(hdr[slot], "HDR2", 4); memcpy(hdr[slot] + 16, v, strlen(v)); }
static void t(const char *what, int want)
{
	struct mtd_info m = { "spi0.0" };
	struct mtd_partition p[] = {
		{ "linux", A, SIZE }, { "image1", B, SIZE }, { "ubi", B + 0x700000, SIZE - 0x700000 },
		{ "flag", FLAG, 0x40000 }, { "flagback", FLAG + 0x40000, 0x40000 }, { NULL, 1, 1 },
		{ "wifi-cal", B + 0x6e0000, 0x20000 }, { "ubi-other", A + 0x700000, SIZE - 0x700000 } };
	uint64_t run = want ? B : A, other = want ? A : B;
	int r = nokia_g2425g_partitions_post_parse(&m, p, 8);
	int ok = !r && p[0].offset == A && p[1].offset == B && p[2].offset == run + 0x700000 &&
		 p[6].offset == run + 0x6e0000 && p[7].offset == other + 0x700000 &&
		 p[2].size == SIZE - 0x700000 && p[7].size == SIZE - 0x700000;
	printf("%s %s: slot %c\n", ok ? "PASS" : "FAIL", what, want ? 'B' : 'A');
	ok ? pass++ : fail++;
}
int main(void)
{
	const char *ab[] = { "OpenWrt-AB-r33000+89-dbc8ddaee2", "OpenWrt-415M-AB-r33000+89-dbc8d" };
	for (int big = 0; big < 2; big++) {
		SIZE = big ? 0x2980000 : 0x2200000;
		err[0] = err[1] = 0;
		image(0, "3FE49362IJJK17"); image(1, ab[big]);
		word(0, 1); word(1, 1); t("stock in A, B started", 1);
		word(0, 0xffffffff); word(1, 1); t("stock in A, an erased record", 1);
		word(0, 0); t("stock in A, a record that says A", 1);
		image(0, ab[big]);
		word(0, 1); word(1, 0); t("both, B started; the first copy counts", 1);
		word(0, 0); word(1, 1); t("both, A started; the first copy counts", 0);
		word(0, 0xffffffff); t("both, an erased record", 0);
		word(0, 7); t("both, rubbish", 0);
		word(0, 1); err[0] = -EUCLEAN_; t("both, B started, a corrected bit", 1);
		err[0] = -EIO; word(1, 1); t("both, the first copy unreadable, the second says B", 1);
		word(1, 0); t("both, the first copy unreadable, the second says A", 0);
		err[1] = -EIO; t("both, neither copy can be read", 0);
		err[0] = err[1] = 0; word(0, 0);
		image(0, "OpenWrt-r32000"); t("an older OpenWrt in A cannot have started this", 1);
		image(0, big ? "OpenWrt-415M-r32000" : "OpenWrt-415M-AC-r1"); t("an older or foreign image in A", 1);
		memset(hdr[0], 0xff, 48); t("nothing in A", 1);
	}
	{
		struct mtd_info m = { "x" };
		struct mtd_partition p[] = { { "linux", A, 1 }, { "ubi", B, 1 } };
		int ok = nokia_g2425g_partitions_post_parse(&m, p, 2) < 0 && p[1].offset == B;
		printf("%s partitions missing: an error, nothing moved\n", ok ? "PASS" : "FAIL");
		ok ? pass++ : fail++;
	}
	printf("slot-partitions: %d passed, %d failed\n", pass, fail);
	return !!fail;
}
C
${HOSTCC:-cc} -std=gnu11 -Wall -Wextra -Wno-unused-parameter -fsanitize=address,undefined -I"$T" -o "$T/t" "$T/main.c"
ASAN_OPTIONS=detect_leaks=0 "$T/t"
