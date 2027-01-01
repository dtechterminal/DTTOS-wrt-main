/*
 * Shared helpers for slotwrite / bootflag (Nokia G-2425G, EcoNet EN7528).
 *
 * A "part" is either a real MTD char device (/dev/mtdN, major 90, minor 2N)
 * or, in file mode (unit tests on a PC), a regular file standing in for the
 * partition.  File mode is enabled only when the caller passes an explicit
 * /proc/mtd override, and is refused for char devices, so the test hooks can
 * never be used against real flash.
 */
#ifndef FLASH_COMMON_H
#define FLASH_COMMON_H

#include <stdint.h>
#include <stddef.h>

/* exit codes */
#define EX_OK      0
#define EX_REFUSE  1   /* validation / precondition failed, flash untouched */
#define EX_USAGE   2
#define EX_FLASH   3   /* I/O error or read-back mismatch: flash MAY be modified */

#define MTD_CHAR_MAJOR 90
#define PROCMTD_MAX    64
#define FILE_MODE_WRITESIZE 2048u
#define MAX_FAKE_BAD   16

struct procmtd_ent {
	int idx;
	uint32_t size;
	uint32_t erasesize;
	char name[64];
};

struct procmtd {
	int n;
	struct procmtd_ent e[PROCMTD_MAX];
};

int procmtd_load(const char *path, struct procmtd *pm);
const struct procmtd_ent *procmtd_by_idx(const struct procmtd *pm, int idx);
/* returns entry if exactly one has this name; *count = number of matches */
const struct procmtd_ent *procmtd_by_name(const struct procmtd *pm,
					  const char *name, int *count);

/* parse "mtdN" basename of path; returns N or -1 */
int mtd_index_from_path(const char *path);

struct part {
	char path[256];
	char name[64];
	int fd;
	int idx;
	int file_mode;
	int writable;
	uint64_t size;
	uint32_t erasesize;
	uint32_t writesize;
	uint32_t mtd_type;
	/* file-mode-only test hooks */
	uint64_t fake_bad[MAX_FAKE_BAD];
	int nfake_bad;
	int inject_corrupt;   /* flip a byte after each part_write() */
};

/* file mode only: the power goes during or after one of the erases and page
 * writes, which part_ops counts over all partitions. part_cut 2n-1: number n
 * is half done; 2n: it is done; 0: never. The program ends with EX_CUT. */
#define EX_CUT 99
extern unsigned long part_cut, part_ops;

int  part_open(struct part *p, const char *path, const struct procmtd_ent *e,
	       int file_mode, int writable);
void part_close(struct part *p);
int  part_is_bad(struct part *p, uint64_t off);        /* 1 bad, 0 good, -1 err */
int  part_erase(struct part *p, uint64_t off);         /* one erase block */
int  part_write(struct part *p, uint64_t off, const uint8_t *buf, size_t len);
int  part_read(struct part *p, uint64_t off, uint8_t *buf, size_t len);
/* stock-kernel partition write lock: 0 done, 1 not present / file mode, -1 error */
int  part_nsb_unlock(struct part *p);
int  part_nsb_lock(struct part *p);

int  read_full_fd(int fd, uint64_t off, uint8_t *buf, size_t len);
int  write_full_fd(int fd, uint64_t off, const uint8_t *buf, size_t len);

/* SHA-256 */
struct sha256 {
	uint32_t h[8];
	uint64_t len;
	uint8_t buf[64];
	size_t blen;
};
void sha256_init(struct sha256 *s);
void sha256_update(struct sha256 *s, const void *data, size_t len);
void sha256_final(struct sha256 *s, uint8_t out[32]);
void sha256_hex(const uint8_t d[32], char out[65]);
void sha256_buf_hex(const void *data, size_t len, char out[65]);

/* CRC-32 (zlib polynomial); crc32_update(0, ...) == zlib.crc32() */
uint32_t crc32_update(uint32_t crc, const uint8_t *buf, size_t len);

static inline uint32_t le32(const uint8_t *p)
{
	return (uint32_t)p[0] | (uint32_t)p[1] << 8 |
	       (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}
static inline void put_le32(uint8_t *p, uint32_t v)
{
	p[0] = v; p[1] = v >> 8; p[2] = v >> 16; p[3] = v >> 24;
}

int all_ff(const uint8_t *b, size_t n);
void print_cstr(const uint8_t *b, size_t max);   /* quoted, escaped */
int parse_u64(const char *s, uint64_t *out);

/* The stock loader's HDR2 image: a 0x118-byte header (it hard-codes the
 * length; a 256-byte tclinux header does not boot), the kernel loaded at
 * HDR2_LOAD_ADDR, and the decompressor (bootram, from tools/add-bootram.py)
 * at HDR2_BOOTRAM. tools/add-bootram.py and openwrt-patches 0002/0003 keep
 * literal copies; ci/ssot.d/release.sh checks them against these. */
#define HDR2_LEN        0x118u
#define HDR2_LOAD_ADDR  0x80002000u
#define HDR2_BOOTRAM    0x81f00000u

/* The second-stage loader falls back to slot A once boot_fail_num reaches
 * this (slti 9); bootflag refuses a change at or above it.
 * configs/files/usr/share/rpcd/ucode/g2425g-slot.uc sends it to the web UI
 * as max_fail (ci/ssot.d/release.sh checks the two). */
#define BOOT_FAIL_MAX   9u

/* Stock bootram copies the kernel to 0x80002000 + 4*len before decoding,
 * len = (kernel_len + 0x10118) & ~0xffff; above this it overwrites itself
 * (it lives at 0x81f00000). 0x5f0000 leaves room for its LZMA tables. */
#define HDR2_MAX_KERNEL 0x5f0000u

/* G-2425G slot geometry: slot A (mtd2: "linux" while stock runs from it,
 * else "image0") and slot B ("image1", or "linux" while stock runs from it)
 * are SLOT_SIZE each, erase block ERASE_BLK. In an OpenWrt slot the
 * HDR2 kernel region ends at UBI_OFF and OpenWrt's UBI runs from there to the
 * end of the slot. installer/install.sh reads these from
 * "slotcompose --print-layout" (with a literal fallback). */
#define SLOT_SIZE  0x2200000u
#define UBI_OFF    0x700000u
#define ERASE_BLK  0x20000u

/* Issue #72: a G-2425G-A (hardware 3TN00562DBAA, bootbase Nov-17-2023)
 * whose flash has no image_oflt; its 15 MiB went to the two slots, which
 * are SLOT_SIZE_415M (41.5 MiB) each: slot A at 0x80000, slot B at
 * 0x2a00000. config and everything after it sit at the same offsets as on
 * the 15-partition layout. procmtd_layout_415m() recognises its exact
 * /proc/mtd. It has an image of its own (device nokia_g-2425g-415m), whose
 * HDR2 version starts with MARK_415M; the 34 MiB image must never run on it,
 * as its UBI lies in this layout's slot A. On the stock table bootflag,
 * slotwrite and slotcompose write only with --415m, which the installer
 * passes when it carries that image; under OpenWrt
 * (procmtd_openwrt_415m()) bootflag and kernelwrite know it by themselves.
 * mark_check() keeps each image on its own layout.
 * installer/install.sh and tools/flash/mkfixture.py hold literal copies
 * (ci/ssot.d/release.sh checks them). */
#define SLOT_SIZE_415M 0x2980000u
#define SLOT_B_415M    0x2a00000u
#define MARK_415M      "OpenWrt-415M"

/* An image whose kernel finds its own slot (openwrt-patches 0090,
 * ofpart_nokia_g2425g.c) has this in its HDR2 version, behind "OpenWrt-" or
 * MARK_415M "-". Any other image looks for its root filesystem in slot B, so
 * only a marked one may be written to slot A. */
#define MARK_AB        "AB-"

/* 1 if pm is exactly the issue #72 table, in either naming (stock running
 * from slot A: mtd2 "linux", mtd3 "rootfs", mtd4 "image1"; from slot B:
 * mtd2 "image0", mtd3 "linux", mtd4 "rootfs"), else 0 */
int procmtd_layout_415m(const struct procmtd *pm);

/* 1 if pm is the issue #72 layout as OpenWrt's device tree names it: "linux"
 * and "image1" of SLOT_SIZE_415M, "ubi" from UBI_OFF to the slot's end */
int procmtd_openwrt_415m(const struct procmtd *pm);

/* 0 if the HDR2 version field (32 bytes) belongs on this layout, else -1
 * with a message: MARK_415M exactly on the 41.5 MiB slots */
int mark_check(const uint8_t *version, int is_415m);

/* 1 if the HDR2 version field is that of an OpenWrt for both slots */
int mark_ab(const uint8_t *version);

/* The slot this OpenWrt runs from, as its kernel sees it: 0 (A) or 1 (B), by
 * the place of "ubi" (sysfs offsets below sys_mtd); -1 if it can't be told */
int running_slot(const struct procmtd *pm, const char *sys_mtd);

#endif
