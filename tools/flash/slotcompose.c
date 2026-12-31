/*
 * slotcompose - build the G-2425G slot-B image on the box itself.
 *
 *   slotcompose <factory.bin> <stock-slot> <out.bin> [--proc-mtd FILE]
 *   slotcompose --check-stock <stock-slot> [--proc-mtd FILE]
 *   slotcompose --print-layout
 *
 * Does exactly what tools/compose-slot.py + tools/add-bootram.py do on a PC,
 * with the same checks, so a release never has to ship Nokia code: the stock
 * "bootram" trailer is copied from the user's own slot A.
 *
 *   factory.bin = HDR2 header + LZMA kernel, 0x00/0xFF up to 7 MiB, UBI.
 *   out.bin     = HDR2 header + LZMA kernel + stock bootram trailer (header
 *                 total_len/trailer_len/CRC updated), 0xFF up to 7 MiB, UBI.
 *
 * <stock-slot> is a regular file (a dump of slot A) or the mtd char device
 * of slot A per /proc/mtd: the partition named exactly "linux" while stock
 * runs from slot A, or "image0" while stock runs from slot B (stock names
 * the running slot "linux" and the other one "image0" or "image1"). It is
 * only ever opened read-only. Output is written to <out>.tmp and renamed.
 *
 * --check-stock only validates slot A (HDR2, CRC, LZMA bootram trailer).
 * --415m: for the G-2425G-A with 41.5 MiB slots (issue #72). The factory
 * image must be the one for that layout, and slot A's bootram must load slot
 * B from SLOT_B_415M: it holds that address in its code, and another one
 * would start whatever lies there.
 * --print-layout prints the slot geometry from common.h as shell assignments
 * ("UBI_AT=0x700000 SLOT_SIZE=0x2200000 KERNEL_MAX=0x5f0000") for
 * installer/install.sh, and touches nothing.
 *
 * Exit: 0 ok, 1 refused (input fails a check; nothing written), 2 usage,
 * 3 I/O error.
 */
#define _GNU_SOURCE
#include "common.h"
#include "lzmadec.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>

/* the HDR2 constants: common.h */
#define HL		HDR2_LEN
#define LOAD_ADDR	HDR2_LOAD_ADDR
#define BOOTRAM_ADDR	HDR2_BOOTRAM
#define TRAILER_MAX	0x100000u	/* slotwrite's limit for the trailer */
#define BOOTRAM_MAX	(16u << 20)	/* unpacked bootram sanity bound */
#define CH		(1u << 16)

static void usage(void)
{
	fprintf(stderr,
		"usage: slotcompose <factory.bin> <stock-slot> <out.bin> [--proc-mtd FILE]\n"
		"       slotcompose --check-stock <stock-slot> [--proc-mtd FILE]\n"
		"       slotcompose --print-layout\n"
		"  --415m: for the G-2425G-A with 41.5 MiB slots (issue #72)\n"
		"  <stock-slot>: a dump of mtd2 \"linux\", or the mtd char device of\n"
		"  the partition named \"linux\" (opened read-only)\n");
}

static uint32_t jam_update(uint32_t crc, const uint8_t *b, size_t n)
{
	return crc32_update(crc, b, n);	/* finish with ~ for JAMCRC */
}

/* ------------------------------------------------------------------ */
/* stock slot A                                                       */

struct stock {
	int fd;
	uint64_t size;		/* file size, or partition size for a device */
	uint8_t h[HL];
	uint32_t total;
	uint8_t *trailer;
	uint32_t t_off, t_len;
	uint64_t boot_len;	/* unpacked bootram */
	uint8_t boot_sha[32];
};

static void sink_sha(void *ctx, const uint8_t *b, size_t n)
{
	sha256_update(ctx, b, n);
}

/* the unpacked bootram: its hash, and how often its code loads the upper
 * half of slot B's address ("lui reg, ADDR >> 16") in each layout */
struct boot_scan {
	struct sha256 sh;
	uint32_t w, n34, n415;
	unsigned nb;
};

static void sink_scan(void *ctx, const uint8_t *b, size_t n)
{
	struct boot_scan *s = ctx;

	sha256_update(&s->sh, b, n);
	for (size_t i = 0; i < n; i++) {
		s->w = s->w >> 8 | (uint32_t)b[i] << 24;
		if (++s->nb % 4 || (s->w & 0xffe00000u) != 0x3c000000u)
			continue;
		s->n34 += (s->w & 0xffff) == 0x2280000u >> 16;
		s->n415 += (s->w & 0xffff) == SLOT_B_415M >> 16;
	}
}

static int lay415;	/* --415m */

/* Open <path> read-only; a char device must be slot A per /proc/mtd:
 * "linux" (stock running from slot A, so there is an "image1"), or "image0"
 * (stock running from slot B, which is then "linux"; no "image1"). */
static int open_stock(const char *path, const char *proc_mtd, struct stock *s)
{
	struct stat st;

	s->fd = open(path, O_RDONLY | O_CLOEXEC);
	if (s->fd < 0) {
		fprintf(stderr, "error: open %s: %s\n", path, strerror(errno));
		return -1;
	}
	if (fstat(s->fd, &st) < 0) {
		perror("fstat stock");
		return -1;
	}
	if (S_ISREG(st.st_mode)) {
		s->size = st.st_size;
		return 0;
	}
	if (S_ISCHR(st.st_mode)) {
		struct procmtd pm;
		const struct procmtd_ent *e;
		int idx = mtd_index_from_path(path), cnt;

		if (major(st.st_rdev) != MTD_CHAR_MAJOR || idx < 0 ||
		    minor(st.st_rdev) != (unsigned)(2 * idx)) {
			fprintf(stderr, "refuse: %s is not an mtd char device "
				"(/dev/mtdN)\n", path);
			return -1;
		}
		if (procmtd_load(proc_mtd ? proc_mtd : "/proc/mtd", &pm) < 0)
			return -1;
		e = procmtd_by_name(&pm, "linux", &cnt);
		if (e && e->idx == idx && !procmtd_by_name(&pm, "image0", NULL))
			; /* slot A, running */
		else if ((e = procmtd_by_name(&pm, "image0", &cnt)) && e->idx == idx &&
			 !procmtd_by_name(&pm, "image1", NULL) &&
			 procmtd_by_name(&pm, "linux", NULL))
			; /* slot A while stock runs from slot B ("linux") */
		else {
			fprintf(stderr, "refuse: %s is not stock slot A (the partition "
				"named \"linux\" next to \"image1\", or \"image0\" "
				"next to \"linux\")\n", path);
			return -1;
		}
		s->size = e->size;
		return 0;
	}
	fprintf(stderr, "refuse: %s is neither a regular file nor an mtd "
		"device\n", path);
	return -1;
}

/* add-bootram.py: check(s, "stock") + trailer must be LZMA and unpack. */
static int check_stock(struct stock *s)
{
	uint8_t *buf;
	uint32_t crc = 0;
	uint64_t len;
	struct boot_scan bs = { 0 };
	const char *err = NULL;

	if (s->size < HL || read_full_fd(s->fd, 0, s->h, HL) < 0) {
		fprintf(stderr, "refuse: stock: cannot read the 0x118-byte header\n");
		return -1;
	}
	if (memcmp(s->h, "HDR2", 4) || le32(s->h + 4) != HL) {
		fprintf(stderr, "refuse: stock: not a 0x118 HDR2 image\n");
		return -1;
	}
	s->total = le32(s->h + 8);
	if (s->total > s->size || s->total < HL) {
		fprintf(stderr, "refuse: stock: total_len beyond file\n");
		return -1;
	}
	buf = malloc(CH);
	if (!buf)
		return -1;
	for (uint64_t off = HL; off < s->total; ) {
		size_t n = s->total - off < CH ? s->total - off : CH;
		if (read_full_fd(s->fd, off, buf, n) < 0) {
			fprintf(stderr, "error: reading stock slot at 0x%llx: %s\n",
				(unsigned long long)off, strerror(errno));
			free(buf);
			return -2;
		}
		crc = jam_update(crc, buf, n);
		off += n;
	}
	free(buf);
	if (~crc != le32(s->h + 0xc)) {
		fprintf(stderr, "refuse: stock: CRC mismatch (header 0x%08x, "
			"computed 0x%08x): slot A is not a valid stock image\n",
			le32(s->h + 0xc), ~crc);
		return -1;
	}
	if (le32(s->h + 0x7c) != LOAD_ADDR) {
		fprintf(stderr, "refuse: load address mismatch (stock 0x%08x)\n",
			le32(s->h + 0x7c));
		return -1;
	}
	s->t_off = HL + le32(s->h + 0x50) + le32(s->h + 0x54);
	s->t_len = le32(s->h + 0x9c);
	if (s->t_len == 0 || s->t_len > TRAILER_MAX ||
	    (uint64_t)s->t_off + s->t_len > s->size ||
	    (uint64_t)HL + le32(s->h + 0x50) + le32(s->h + 0x54) > 0xffffffffu) {
		fprintf(stderr, "refuse: stock trailer not LZMA (offset 0x%x len "
			"0x%x)\n", s->t_off, s->t_len);
		return -1;
	}
	s->trailer = malloc(s->t_len);
	if (!s->trailer)
		return -1;
	if (read_full_fd(s->fd, s->t_off, s->trailer, s->t_len) < 0) {
		fprintf(stderr, "error: reading the stock trailer: %s\n",
			strerror(errno));
		return -2;
	}
	if (s->trailer[0] != 0x5d) {
		fprintf(stderr, "refuse: stock trailer not LZMA (first byte "
			"0x%02x)\n", s->trailer[0]);
		return -1;
	}
	sha256_init(&bs.sh);
	if (lzma_decode(s->trailer, s->t_len, BOOTRAM_MAX, sink_scan, &bs, &len,
			&err) < 0) {
		fprintf(stderr, "refuse: stock trailer does not unpack: %s\n", err);
		return -1;
	}
	sha256_final(&bs.sh, s->boot_sha);
	if (lay415 && (!bs.n415 || bs.n34)) {
		fprintf(stderr, "refuse: the stock bootram does not load slot B "
			"from 0x%x (%u and %u address matches)\n", SLOT_B_415M,
			bs.n415, bs.n34);
		return -1;
	}
	if (lay415)
		printf("stock bootram loads slot B from 0x%x (%u places)\n",
		       SLOT_B_415M, bs.n415);
	s->boot_len = len;
	printf("stock trailer @0x%x len 0x%x -> bootram %llu bytes\n",
	       s->t_off, s->t_len, (unsigned long long)len);
	return 0;
}

/* ------------------------------------------------------------------ */

static int refuse(const char *msg)
{
	fprintf(stderr, "refuse: %s\n", msg);
	return EX_REFUSE;
}

int main(int argc, char **argv)
{
	const char *pos[3] = { 0 }, *proc_mtd = NULL;
	int npos = 0, check_only = 0, print_layout = 0, rc = EX_FLASH, ffd = -1, ofd = -1, r;
	struct stock s = { .fd = -1 };
	struct stat st;
	uint8_t *k = NULL, *buf = NULL, *hdr = NULL;
	uint64_t fsize;
	uint32_t tl, klen, blen, props, lc, lp, crc, slot;
	char tmp[4096], hx[65];

	setvbuf(stdout, NULL, _IOLBF, 0);
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--check-stock"))
			check_only = 1;
		else if (!strcmp(argv[i], "--415m"))
			lay415 = 1;
		else if (!strcmp(argv[i], "--print-layout"))
			print_layout = 1;
		else if (!strcmp(argv[i], "--proc-mtd") && i + 1 < argc)
			proc_mtd = argv[++i];
		else if (argv[i][0] == '-' && argv[i][1] == '-') {
			usage();
			return EX_USAGE;
		} else if (npos < 3)
			pos[npos++] = argv[i];
		else {
			usage();
			return EX_USAGE;
		}
	}
	if (print_layout) {
		if (npos || check_only || proc_mtd) {
			usage();
			return EX_USAGE;
		}
		printf("UBI_AT=0x%x SLOT_SIZE=0x%x KERNEL_MAX=0x%x\n",
		       UBI_OFF, SLOT_SIZE, HDR2_MAX_KERNEL);
		return EX_OK;
	}
	slot = lay415 ? SLOT_SIZE_415M : SLOT_SIZE;
	if (npos != (check_only ? 1 : 3)) {
		usage();
		return EX_USAGE;
	}

	if (check_only) {
		if (open_stock(pos[0], proc_mtd, &s) < 0)
			return EX_REFUSE;
		r = check_stock(&s);
		if (r == 0) {
			printf("slot A: HDR2 version ");
			print_cstr(s.h + 0x10, 32);
			printf(" total 0x%x crc 0x%08x OK, bootram trailer OK\n",
			       s.total, le32(s.h + 0xc));
		}
		close(s.fd);
		free(s.trailer);
		return r == 0 ? EX_OK : r == -2 ? EX_FLASH : EX_REFUSE;
	}

	if (snprintf(tmp, sizeof(tmp), "%s.tmp", pos[2]) >= (int)sizeof(tmp))
		return refuse("output path too long");

	/* compose-slot.py: the factory image */
	ffd = open(pos[0], O_RDONLY | O_CLOEXEC);
	if (ffd < 0 || fstat(ffd, &st) < 0 || !S_ISREG(st.st_mode)) {
		fprintf(stderr, "error: %s: not a readable regular file\n", pos[0]);
		rc = EX_REFUSE;
		goto out;
	}
	fsize = st.st_size;
	buf = malloc(CH);
	hdr = malloc(HL);
	if (!buf || !hdr)
		goto out;
	if (fsize < 12 || read_full_fd(ffd, 0, buf, 12) < 0 || memcmp(buf, "HDR2", 4)) {
		rc = refuse("factory.bin does not start with HDR2");
		goto out;
	}
	tl = le32(buf + 8);
	if (tl > UBI_OFF) {
		fprintf(stderr, "refuse: HDR2 part 0x%x reaches into UBI at 0x%x\n",
			tl, UBI_OFF);
		rc = EX_REFUSE;
		goto out;
	}
	/* pad-to fills with 0x00; the gap is rebuilt as 0xff below */
	for (uint64_t off = tl; off < UBI_OFF && off < fsize; ) {
		uint64_t end = fsize < UBI_OFF ? fsize : UBI_OFF;
		size_t n = end - off < CH ? end - off : CH;
		if (read_full_fd(ffd, off, buf, n) < 0) {
			perror("read factory");
			goto out;
		}
		for (size_t i = 0; i < n; i++)
			if (buf[i] != 0x00 && buf[i] != 0xff) {
				rc = refuse("unexpected data between kernel and UBI");
				goto out;
			}
		off += n;
	}
	if (fsize < UBI_OFF + 4 || read_full_fd(ffd, UBI_OFF, buf, 4) < 0 ||
	    memcmp(buf, "UBI#", 4)) {
		rc = refuse("no UBI EC header at 7 MiB");
		goto out;
	}

	/* add-bootram.py */
	if (open_stock(pos[1], proc_mtd, &s) < 0) {
		rc = EX_REFUSE;
		goto out;
	}
	r = check_stock(&s);
	if (r < 0) {
		rc = r == -2 ? EX_FLASH : EX_REFUSE;
		goto out;
	}
	if (tl < HL + 13) {
		rc = refuse("openwrt: not a 0x118 HDR2 image");
		goto out;
	}
	k = malloc(tl);
	if (!k)
		goto out;
	if (read_full_fd(ffd, 0, k, tl) < 0) {
		perror("read factory kernel");
		goto out;
	}
	if (mark_check(k + 0x10, lay415) < 0) {
		rc = EX_REFUSE;
		goto out;
	}
	if (le32(k + 4) != HL) {
		rc = refuse("openwrt: not a 0x118 HDR2 image");
		goto out;
	}
	if (~jam_update(0, k + HL, tl - HL) != le32(k + 0xc)) {
		rc = refuse("openwrt: CRC mismatch");
		goto out;
	}
	if (le32(k + 0x54) != 0 || le32(k + 0x9c) != 0) {
		rc = refuse("openwrt image already has rootfs/trailer");
		goto out;
	}
	if (le32(k + 0x7c) != LOAD_ADDR) {
		rc = refuse("load address mismatch");
		goto out;
	}
	klen = le32(k + 0x50);
	if ((uint64_t)HL + klen != tl) {
		fprintf(stderr, "refuse: openwrt: total_len 0x%x != 0x118 + "
			"kernel_len 0x%x\n", tl, klen);
		rc = EX_REFUSE;
		goto out;
	}

	/*
	 * Stock bootram rules (bootloader-slot-logic.md, reviewed): it copies
	 * the kernel to 0x80002000 + 4*len, len = (kernel_len + 0x10118) &
	 * ~0xffff, then decodes to 0x80002000 with its LZMA tables at
	 * 0x80002000 + 5*len. All of that must stay below the bootram itself.
	 */
	blen = (klen + 0x10118u) & ~0xffffu;
	if (klen > HDR2_MAX_KERNEL) {
		fprintf(stderr, "refuse: kernel_len 0x%x > 0x%x: bootram would "
			"overwrite itself\n", klen, HDR2_MAX_KERNEL);
		rc = EX_REFUSE;
		goto out;
	}
	if ((uint64_t)LOAD_ADDR + 5ull * blen + 0x10000 > BOOTRAM_ADDR) {
		rc = refuse("kernel copy would reach the bootram");
		goto out;
	}
	{
		struct lzma_hdr lh;
		uint64_t got;
		const char *err = NULL;

		props = k[HL];
		lc = props % 9;
		lp = (props / 9) % 5;
		if (props >= 225 || lc + lp > 3) {
			fprintf(stderr, "refuse: LZMA props 0x%x: bootram needs "
				"lc+lp <= 3\n", props);
			rc = EX_REFUSE;
			goto out;
		}
		lzma_parse_hdr(k + HL, klen, &lh);
		if (lh.usize > 5ull * blen - 276) {
			/* also catches "unknown size" (all ones) */
			fprintf(stderr, "refuse: LZMA header size 0x%llx: unpacked "
				"kernel too big for the bootram check\n",
				(unsigned long long)lh.usize);
			rc = EX_REFUSE;
			goto out;
		}
		if (lzma_decode(k + HL, klen, lh.usize, NULL, NULL, &got, &err) < 0 ||
		    got != lh.usize) {
			fprintf(stderr, "refuse: LZMA header size 0x%llx != real "
				"(%s)\n", (unsigned long long)lh.usize,
				err ? err : "size differs");
			rc = EX_REFUSE;
			goto out;
		}
		printf("bootram rules OK: kernel_len 0x%x (max 0x%x), copy ends "
		       "0x%llx < 0x81f00000, lc=%u lp=%u, unpacked 0x%llx\n",
		       klen, HDR2_MAX_KERNEL,
		       (unsigned long long)(LOAD_ADDR + 5ull * blen), lc, lp,
		       (unsigned long long)lh.usize);
	}

	/* new header: total_len, trailer_len, CRC over kernel + trailer */
	uint32_t total = HL + klen + s.t_len;
	if (total > UBI_OFF) {
		fprintf(stderr, "refuse: kernel+bootram 0x%x reaches into UBI\n",
			total);
		rc = EX_REFUSE;
		goto out;
	}
	if (fsize > slot) {
		fprintf(stderr, "refuse: image 0x%llx larger than the slot 0x%x\n",
			(unsigned long long)fsize, slot);
		rc = EX_REFUSE;
		goto out;
	}
	memcpy(hdr, k, HL);
	crc = jam_update(0, k + HL, klen);
	crc = jam_update(crc, s.trailer, s.t_len);
	put_le32(hdr + 0x8, total);
	put_le32(hdr + 0x9c, s.t_len);
	put_le32(hdr + 0xc, ~crc);

	/* write: header, kernel, trailer, 0xff to 7 MiB, factory[7 MiB:] */
	ofd = open(tmp, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
	if (ofd < 0) {
		fprintf(stderr, "error: create %s: %s\n", tmp, strerror(errno));
		goto out;
	}
	if (write_full_fd(ofd, 0, hdr, HL) < 0 ||
	    write_full_fd(ofd, HL, k + HL, klen) < 0 ||
	    write_full_fd(ofd, HL + klen, s.trailer, s.t_len) < 0)
		goto werr;
	memset(buf, 0xff, CH);
	for (uint64_t off = total; off < UBI_OFF; ) {
		size_t n = UBI_OFF - off < CH ? UBI_OFF - off : CH;
		if (write_full_fd(ofd, off, buf, n) < 0)
			goto werr;
		off += n;
	}
	for (uint64_t off = UBI_OFF; off < fsize; ) {
		size_t n = fsize - off < CH ? fsize - off : CH;
		if (read_full_fd(ffd, off, buf, n) < 0) {
			perror("read factory UBI");
			goto out;
		}
		if (write_full_fd(ofd, off, buf, n) < 0)
			goto werr;
		off += n;
	}
	if (fsync(ofd) < 0)
		goto werr;

	/* add-bootram.py: check(img, "output") and re-locate the trailer the
	 * way the bootbase does; it must unpack to the same bootram */
	{
		uint8_t h2[HL];
		uint32_t c2 = 0;
		struct sha256 sh;
		uint8_t d[32], *t2 = NULL;
		uint64_t blen2;
		const char *err = NULL;
		uint32_t to2, tl2;

		if (read_full_fd(ofd, 0, h2, HL) < 0)
			goto werr;
		for (uint64_t off = HL; off < le32(h2 + 8); ) {
			size_t n = le32(h2 + 8) - off < CH ? le32(h2 + 8) - off : CH;
			if (read_full_fd(ofd, off, buf, n) < 0)
				goto werr;
			c2 = jam_update(c2, buf, n);
			off += n;
		}
		to2 = HL + le32(h2 + 0x50) + le32(h2 + 0x54);
		tl2 = le32(h2 + 0x9c);
		if (memcmp(h2, "HDR2", 4) || le32(h2 + 4) != HL || ~c2 != le32(h2 + 0xc) ||
		    tl2 != s.t_len || !(t2 = malloc(tl2)) ||
		    read_full_fd(ofd, to2, t2, tl2) < 0) {
			free(t2);
			fprintf(stderr, "error: output: CRC mismatch on re-read\n");
			goto out;
		}
		sha256_init(&sh);
		if (lzma_decode(t2, tl2, BOOTRAM_MAX, sink_sha, &sh, &blen2, &err) < 0) {
			free(t2);
			fprintf(stderr, "error: output trailer: %s\n", err);
			goto out;
		}
		free(t2);
		sha256_final(&sh, d);
		if (blen2 != s.boot_len || memcmp(d, s.boot_sha, 32)) {
			fprintf(stderr, "error: output trailer unpacks differently\n");
			goto out;
		}
	}
	close(ofd);
	ofd = -1;
	if (rename(tmp, pos[2]) < 0) {
		fprintf(stderr, "error: rename %s -> %s: %s\n", tmp, pos[2],
			strerror(errno));
		goto out;
	}
	printf("wrote %s: total_len 0x%x kernel_len 0x%x trailer_len 0x%x "
	       "crc 0x%08x\n", pos[2], total, klen, s.t_len, ~crc);
	{
		struct sha256 sh;
		uint8_t d[32];
		int fd = open(pos[2], O_RDONLY | O_CLOEXEC);

		sha256_init(&sh);
		for (uint64_t off = 0; fd >= 0 && off < fsize; ) {
			size_t n = fsize - off < CH ? fsize - off : CH;
			if (read_full_fd(fd, off, buf, n) < 0)
				break;
			sha256_update(&sh, buf, n);
			off += n;
		}
		if (fd >= 0)
			close(fd);
		sha256_final(&sh, d);
		sha256_hex(d, hx);
	}
	printf("wrote %s: kernel+bootram 0x%x, UBI 0x%llx at 0x%x, total "
	       "0x%llx of 0x%x\n  sha256 %s\n", pos[2], total,
	       (unsigned long long)(fsize - UBI_OFF), UBI_OFF,
	       (unsigned long long)fsize, slot, hx);
	rc = EX_OK;
	goto out;
werr:
	fprintf(stderr, "error: writing %s: %s\n", tmp, strerror(errno));
out:
	if (ofd >= 0)
		close(ofd);
	if (rc != EX_OK)
		unlink(tmp);
	if (ffd >= 0)
		close(ffd);
	if (s.fd >= 0)
		close(s.fd);
	free(s.trailer);
	free(k);
	free(buf);
	free(hdr);
	return rc;
}
