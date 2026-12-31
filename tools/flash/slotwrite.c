/*
 * slotwrite - write an HDR2 (tclinux) image into the G-2425G *image1* slot.
 *
 *   slotwrite <mtd-dev> <expected-mtd-name> <image.trx> [--write]
 *             [--ubi-at OFFSET]              (HDR2 part, 0xFF, UBI at OFFSET)
 *             [--proc-mtd FILE]              (test/file mode only)
 *             [--fake-bad-block OFFSET]...   (file mode only)
 *             [--test-inject-corrupt]        (file mode only)
 *
 * Default is a dry run: everything is validated and the plan printed, flash
 * is only touched with --write.  Only the partition named exactly "image1"
 * can ever be written.
 *
 * --ubi-at: the file is the HDR2 image (total_len bytes, which is all the
 * bootloader reads), 0xFF up to OFFSET, then a UBI image ("UBI#") to the end
 * of the file.  The whole slot is erased so UBI finds no stale stock data.
 */
#define _GNU_SOURCE
#include "common.h"

#include <dirent.h>
#include <signal.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <unistd.h>

#define ALLOWED_NAME      "image1"
#define BOOTED_NAME       "linux"    /* slot A's /proc/mtd name while stock boots it */
/* the issue #72 layout, with --415m on its exact table */
static int lay415;
#define EXPECT_PART_SIZE  (lay415 ? SLOT_SIZE_415M : SLOT_SIZE)
#define EXPECT_ERASESIZE  ERASE_BLK
#define EXPECT_PART_OFFSET (lay415 ? (unsigned long long)SLOT_B_415M : 0x2280000ull)   /* checked if sysfs exposes it */

/* HDR2_LEN, HDR2_LOAD_ADDR: common.h */

static void usage(void)
{
	fprintf(stderr,
		"usage: slotwrite <mtd-dev> image1 <image.trx> [--write] "
		"[--ubi-at OFFSET]\n"
		"  [--running-slot NAME]  (the slot the boot flags say is running)\n"
		"  [--415m]  (the G-2425G-A with 41.5 MiB slots, issue #72)\n"
		"  test/file mode: --proc-mtd FILE [--fake-bad-block OFF]... "
		"[--test-inject-corrupt]\n");
}

/* Header fields we understand; every other header byte must be zero. */
static int hdr_byte_is_field(unsigned o)
{
	return o < 0x30 ||                    /* magic,hdr_len,total,crc,version */
	       (o >= 0x50 && o < 0x58) ||     /* kernel_len, rootfs_len */
	       (o >= 0x7c && o < 0x80) ||     /* load_addr */
	       (o >= 0x9c && o < 0xa0);       /* trailer_len */
}

struct img {
	uint64_t fsize, ubi_off;	/* ubi_off 0: plain HDR2 image */
	uint32_t total, crc, klen, rlen, tlen, load;
	char version[33];
	uint8_t sha[32];
};

/* returns 0 ok, -1 refused */
static int validate_image(int fd, uint64_t part_size, struct img *im)
{
	uint8_t h[HDR2_LEN];
	struct stat st;
	uint64_t sum;
	uint32_t crc = 0;
	struct sha256 s;
	uint8_t *buf;
	const size_t CH = 1 << 16;
	int bad = 0;

	if (fstat(fd, &st) < 0 || !S_ISREG(st.st_mode)) {
		fprintf(stderr, "refuse: image is not a regular file\n");
		return -1;
	}
	im->fsize = st.st_size;
	if (im->fsize < HDR2_LEN + 13) {
		fprintf(stderr, "refuse: image too small (%llu bytes)\n",
			(unsigned long long)im->fsize);
		return -1;
	}
	if (read_full_fd(fd, 0, h, HDR2_LEN) < 0) {
		perror("read image header");
		return -1;
	}
	if (memcmp(h, "HDR2", 4) != 0) {
		fprintf(stderr, "refuse: bad magic (not HDR2)\n");
		return -1;
	}
	if (le32(h + 4) != HDR2_LEN) {
		fprintf(stderr, "refuse: header_len 0x%x != 0x118 (the loader "
			"hard-codes 0x118; a 256-byte tclinux header will not boot)\n",
			le32(h + 4));
		return -1;
	}
	im->total = le32(h + 8);
	im->crc   = le32(h + 0xc);
	im->klen  = le32(h + 0x50);
	im->rlen  = le32(h + 0x54);
	im->load  = le32(h + 0x7c);
	im->tlen  = le32(h + 0x9c);
	memcpy(im->version, h + 0x10, 32);
	im->version[32] = 0;

	if (!im->ubi_off && im->total != im->fsize) {
		fprintf(stderr, "refuse: total_len 0x%x != file size 0x%llx "
			"(exact match required)\n", im->total,
			(unsigned long long)im->fsize);
		bad = 1;
	}
	if (im->ubi_off && (im->ubi_off % EXPECT_ERASESIZE ||
			    im->total > im->ubi_off ||
			    im->fsize <= im->ubi_off + 64)) {
		fprintf(stderr, "refuse: --ubi-at 0x%llx: must be erase-block "
			"aligned, >= total_len 0x%x and < file size 0x%llx\n",
			(unsigned long long)im->ubi_off, im->total,
			(unsigned long long)im->fsize);
		bad = 1;
	}
	sum = (uint64_t)HDR2_LEN + im->klen + im->rlen + im->tlen;
	if (sum != im->total) {
		fprintf(stderr, "refuse: 0x118+kernel+rootfs+trailer = 0x%llx != "
			"total_len 0x%x\n", (unsigned long long)sum, im->total);
		bad = 1;
	}
	if (im->klen == 0) {
		fprintf(stderr, "refuse: kernel_len is 0\n");
		bad = 1;
	}
	if (im->klen > HDR2_MAX_KERNEL) {
		fprintf(stderr, "refuse: kernel_len 0x%x > 0x%x (the stock bootram "
			"would overwrite itself while loading it)\n", im->klen,
			HDR2_MAX_KERNEL);
		bad = 1;
	}
	/* The bootbase LZMA-unpacks the slot's trailer (the stock "bootram") to
	 * 0x81f00000 and jumps into it unchecked; without it the board hangs. */
	if (im->tlen < 0x1000 || im->tlen > 0x100000) {
		fprintf(stderr, "refuse: trailer_len 0x%x (need the stock bootram "
			"trailer, 4 KiB..1 MiB)\n", im->tlen);
		bad = 1;
	} else if (sum == im->total && im->total <= im->fsize) {
		uint8_t t0 = 0;
		if (read_full_fd(fd, HDR2_LEN + (uint64_t)im->klen + im->rlen,
				 &t0, 1) < 0 || t0 != 0x5d) {
			fprintf(stderr, "refuse: trailer does not start with LZMA "
				"props 0x5d\n");
			bad = 1;
		}
	}
	if (im->load != HDR2_LOAD_ADDR) {
		fprintf(stderr, "refuse: load_addr 0x%08x != 0x%08x\n",
			im->load, HDR2_LOAD_ADDR);
		bad = 1;
	}
	if (memchr(h + 0x10, 0, 32) == NULL) {
		fprintf(stderr, "refuse: version string not NUL-terminated\n");
		bad = 1;
	} else {
		size_t vl = strlen((char *)h + 0x10);
		for (size_t i = 0; i < vl; i++)
			if (h[0x10 + i] < 0x20 || h[0x10 + i] >= 0x7f) {
				fprintf(stderr, "refuse: non-printable version string\n");
				bad = 1;
				break;
			}
		for (size_t i = vl; i < 32; i++)
			if (h[0x10 + i]) {
				fprintf(stderr, "refuse: junk after version NUL\n");
				bad = 1;
				break;
			}
	}
	for (unsigned o = 0; o < HDR2_LEN; o++)
		if (!hdr_byte_is_field(o) && h[o]) {
			fprintf(stderr, "refuse: unknown header byte 0x%x = 0x%02x "
				"(stock headers are zero there)\n", o, h[o]);
			bad = 1;
			break;
		}
	if (im->fsize > part_size) {
		fprintf(stderr, "refuse: image 0x%llx bytes > partition 0x%llx\n",
			(unsigned long long)im->fsize,
			(unsigned long long)part_size);
		bad = 1;
	}
	if (bad)
		return -1;

	/* CRC (JAMCRC over [0x118, total)) + sha256 of the whole file */
	buf = malloc(CH);
	if (!buf)
		return -1;
	sha256_init(&s);
	for (uint64_t off = 0; off < im->fsize; ) {
		/* chunks break at total_len and at the UBI offset */
		uint64_t lim = off < im->total ? im->total :
			       off < im->ubi_off ? im->ubi_off : im->fsize;
		size_t n = lim - off < CH ? lim - off : CH;
		if (read_full_fd(fd, off, buf, n) < 0) {
			perror("read image");
			free(buf);
			return -1;
		}
		sha256_update(&s, buf, n);
		if (off < im->total && off + n > HDR2_LEN) {
			size_t skip = off < HDR2_LEN ? HDR2_LEN - off : 0;
			crc = crc32_update(crc, buf + skip, n - skip);
		}
		if (off >= im->total && off < im->ubi_off)
			for (size_t i = 0; i < n && off + i < im->ubi_off; i++)
				if (buf[i] != 0xff) {
					fprintf(stderr, "refuse: byte 0x%llx between the "
						"HDR2 image and UBI is not 0xFF\n",
						(unsigned long long)(off + i));
					free(buf);
					return -1;
				}
		if (im->ubi_off && off == im->ubi_off && memcmp(buf, "UBI#", 4)) {
			fprintf(stderr, "refuse: no UBI EC header at 0x%llx\n",
				(unsigned long long)im->ubi_off);
			free(buf);
			return -1;
		}
		off += n;
	}
	sha256_final(&s, im->sha);
	crc = ~crc;   /* JAMCRC */
	if (crc != im->crc) {
		fprintf(stderr, "refuse: CRC mismatch: header 0x%08x, computed "
			"0x%08x\n", im->crc, crc);
		free(buf);
		return -1;
	}

	/* LZMA props sanity (informational) */
	if (read_full_fd(fd, HDR2_LEN, buf, 13) == 0) {
		if (buf[0] >= 9 * 5 * 5)
			fprintf(stderr, "warning: byte at 0x118 (0x%02x) is not a valid "
				"LZMA props byte\n", buf[0]);
		else
			printf("kernel LZMA props=0x%02x dict=0x%x\n", buf[0], le32(buf + 1));
	}
	free(buf);
	return 0;
}

/* Refuse if the target looks in use by the running system (device mode). */
static int check_not_in_use(int idx)
{
	char pat[32], line[1024];
	FILE *f;
	int busy = 0;

	snprintf(pat, sizeof(pat), "mtdblock%d", idx);
	const char *files[] = { "/proc/mounts", "/proc/cmdline" };
	for (unsigned k = 0; k < 2; k++) {
		f = fopen(files[k], "r");
		if (!f)
			continue;
		while (fgets(line, sizeof(line), f)) {
			char *p = line;
			while ((p = strstr(p, pat))) {
				char nx = p[strlen(pat)];
				if (nx < '0' || nx > '9') {
					fprintf(stderr, "refuse: %s references %s\n",
						files[k], pat);
					busy = 1;
				}
				p += strlen(pat);
			}
		}
		fclose(f);
	}
	DIR *d = opendir("/sys/class/ubi");
	if (d) {
		struct dirent *de;
		while ((de = readdir(d))) {
			char path[300];
			int n = -1;
			if (strncmp(de->d_name, "ubi", 3) || strchr(de->d_name, '_'))
				continue;
			snprintf(path, sizeof(path), "/sys/class/ubi/%s/mtd_num", de->d_name);
			f = fopen(path, "r");
			if (!f)
				continue;
			if (fscanf(f, "%d", &n) == 1 && n == idx) {
				fprintf(stderr, "refuse: mtd%d is attached as %s\n",
					idx, de->d_name);
				busy = 1;
			}
			fclose(f);
		}
		closedir(d);
	}
	snprintf(line, sizeof(line), "/sys/class/mtd/mtd%d/offset", idx);
	f = fopen(line, "r");
	if (f) {
		unsigned long long off = 0;
		if (fscanf(f, "%llu", &off) == 1) {
			if (off != EXPECT_PART_OFFSET) {
				fprintf(stderr, "refuse: mtd%d offset 0x%llx != 0x%llx\n",
					idx, off, EXPECT_PART_OFFSET);
				busy = 1;
			} else {
				printf("sysfs offset 0x%llx OK\n", off);
			}
		}
		fclose(f);
	} else {
		printf("note: kernel does not expose mtd offset in sysfs; relying on "
			"name+size\n");
	}
	return busy ? -1 : 0;
}

/*
 * Open a partition read-only for a content check.  Device mode: must be the
 * mtd char node for e->idx.  File mode: must be a regular file of e->size.
 */
static int open_ro_checked(const char *dir, const struct procmtd_ent *e,
			   int file_mode)
{
	char path[300];
	struct stat st;
	int fd;

	snprintf(path, sizeof(path), "%s/mtd%d", dir, e->idx);
	fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0) {
		fprintf(stderr, "error: open %s: %s\n", path, strerror(errno));
		return -1;
	}
	if (fstat(fd, &st) < 0 ||
	    (file_mode ? (!S_ISREG(st.st_mode) || (uint64_t)st.st_size != e->size)
		       : (!S_ISCHR(st.st_mode) ||
			  major(st.st_rdev) != MTD_CHAR_MAJOR ||
			  minor(st.st_rdev) != (unsigned)(2 * e->idx)))) {
		fprintf(stderr, "refuse: %s is not mtd%d \"%s\"\n", path, e->idx,
			e->name);
		close(fd);
		return -1;
	}
	return fd;
}

/*
 * The stock kernel nests "rootfs" in the booted slot at slot_size - rootfs_size
 * (= 0x118 + kernel_len of that slot's header).  /proc/mounts shows the root
 * as /dev/root and 3.18 has no sysfs offsets, so check by content that the
 * running rootfs is in "linux" and NOT in the target slot.
 *
 * A factory/ISP box can carry byte-identical firmware in both slots, so the
 * running rootfs matches the target too and content alone cannot tell the
 * slots apart.  Then the only authority is the bootloader's "active" bit,
 * which the caller reads from the flag partition and passes as running_slot
 * (NULL if it did not).  When it names the booted slot (BOOTED_NAME, not the
 * target), the match in the target is a coincidence of the clone and the
 * write is safe.
 */
static int check_rootfs_not_in_target(const struct procmtd *pm,
				      const char *dir, int file_mode,
				      struct part *tgt, const char *running_slot)
{
	const struct procmtd_ent *er, *el;
	int cr, cl, fr = -1, fl = -1, rc = -1;
	uint8_t *a = NULL, *b = NULL, *c = NULL;
	uint64_t off;
	size_t n;

	er = procmtd_by_name(pm, "rootfs", &cr);
	el = procmtd_by_name(pm, BOOTED_NAME, &cl);
	if (!er || !el) {
		fprintf(stderr, "refuse: need exactly one \"rootfs\" and one "
			"\"linux\" partition (found %d/%d) to prove the running "
			"system is not in the target slot\n", cr, cl);
		return -1;
	}
	if (el->size != tgt->size || er->size == 0 || er->size >= el->size) {
		fprintf(stderr, "refuse: unexpected rootfs/linux sizes 0x%x/0x%x\n",
			er->size, el->size);
		return -1;
	}
	off = el->size - er->size;
	n = er->size < (1u << 16) ? er->size : (1u << 16);
	a = malloc(n); b = malloc(n); c = malloc(n);
	if (!a || !b || !c)
		goto out;
	fr = open_ro_checked(dir, er, file_mode);
	fl = open_ro_checked(dir, el, file_mode);
	if (fr < 0 || fl < 0)
		goto out;
	if (read_full_fd(fr, 0, a, n) < 0 || read_full_fd(fl, off, b, n) < 0 ||
	    part_read(tgt, off, c, n) < 0) {
		fprintf(stderr, "error: reading rootfs/linux/target for the "
			"in-use check: %s\n", strerror(errno));
		goto out;
	}
	if (memcmp(a, b, n) != 0) {
		fprintf(stderr, "refuse: running rootfs (mtd%d) is not at linux "
			"(mtd%d) +0x%llx; cannot prove the system runs from slot A\n",
			er->idx, el->idx, (unsigned long long)off);
		goto out;
	}
	if (memcmp(a, c, n) == 0) {
		if (running_slot && !strcmp(running_slot, el->name)) {
			printf("in-use check: linux mtd%d and target %s are "
			       "byte-identical, but the boot flags say the "
			       "running slot is \"%s\" (not the target); the "
			       "target is a clone, proceeding\n",
			       el->idx, tgt->name, running_slot);
			rc = 0;
			goto out;
		}
		fprintf(stderr, "refuse: running rootfs (mtd%d) content is also at "
			"%s +0x%llx; the target slot may be the running one%s\n",
			er->idx, tgt->name, (unsigned long long)off,
			running_slot ? "" : " (if the boot flags prove slot A is "
			"running, pass --running-slot " BOOTED_NAME ")");
		goto out;
	}
	printf("in-use check: rootfs mtd%d is in linux mtd%d @+0x%llx, not in %s\n",
	       er->idx, el->idx, (unsigned long long)off, tgt->name);
	rc = 0;
out:
	if (fr >= 0)
		close(fr);
	if (fl >= 0)
		close(fl);
	free(a); free(b); free(c);
	return rc;
}

int main(int argc, char **argv)
{
	const char *pos[3] = { 0 }, *proc_mtd = NULL, *running_slot = NULL;
	int npos = 0, do_write = 0, inject = 0, nsb = 1;
	uint64_t fake_bad[MAX_FAKE_BAD], ubi_at = 0;
	int nfake = 0;
	struct procmtd pm;
	const struct procmtd_ent *e;
	struct part p;
	struct img im;
	int ifd, idx, file_mode, cnt, rc = EX_FLASH;

	setvbuf(stdout, NULL, _IOLBF, 0);
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--write")) {
			do_write = 1;
		} else if (!strcmp(argv[i], "--proc-mtd") && i + 1 < argc) {
			proc_mtd = argv[++i];
		} else if (!strcmp(argv[i], "--fake-bad-block") && i + 1 < argc) {
			if (nfake >= MAX_FAKE_BAD || parse_u64(argv[++i], &fake_bad[nfake])) {
				usage();
				return EX_USAGE;
			}
			nfake++;
		} else if (!strcmp(argv[i], "--ubi-at") && i + 1 < argc) {
			if (parse_u64(argv[++i], &ubi_at) || !ubi_at) {
				usage();
				return EX_USAGE;
			}
		} else if (!strcmp(argv[i], "--415m")) {
			lay415 = 1;
		} else if (!strcmp(argv[i], "--running-slot") && i + 1 < argc) {
			running_slot = argv[++i];
			if (strcmp(running_slot, BOOTED_NAME) &&
			    strcmp(running_slot, ALLOWED_NAME)) {
				fprintf(stderr, "refuse: --running-slot \"%s\" is not "
					"a slot name (\"" BOOTED_NAME "\" or \""
					ALLOWED_NAME "\")\n", running_slot);
				return EX_USAGE;
			}
		} else if (!strcmp(argv[i], "--test-inject-corrupt")) {
			inject = 1;
		} else if (argv[i][0] == '-' && argv[i][1] == '-') {
			usage();
			return EX_USAGE;
		} else if (npos < 3) {
			pos[npos++] = argv[i];
		} else {
			usage();
			return EX_USAGE;
		}
	}
	if (npos != 3) {
		usage();
		return EX_USAGE;
	}
	file_mode = proc_mtd != NULL;
	if (!file_mode && (nfake || inject)) {
		fprintf(stderr, "refuse: test hooks require file mode (--proc-mtd)\n");
		return EX_USAGE;
	}

	/* 1. the only partition this tool may ever write */
	if (strcmp(pos[1], ALLOWED_NAME) != 0) {
		fprintf(stderr, "refuse: expected-mtd-name \"%s\" is not allowed; "
			"only \"" ALLOWED_NAME "\" may be written\n", pos[1]);
		return EX_REFUSE;
	}
	idx = mtd_index_from_path(pos[0]);
	if (idx < 0) {
		fprintf(stderr, "refuse: cannot get mtd index from \"%s\" "
			"(want .../mtdN)\n", pos[0]);
		return EX_REFUSE;
	}
	if (procmtd_load(proc_mtd ? proc_mtd : "/proc/mtd", &pm) < 0)
		return EX_REFUSE;
	if (lay415 && !procmtd_layout_415m(&pm)) {
		fprintf(stderr, "refuse: --415m is only for the stock flash layout "
			"with 41.5 MiB slots (issue #72)\n");
		return EX_REFUSE;
	}
	e = procmtd_by_idx(&pm, idx);
	if (!e) {
		fprintf(stderr, "refuse: mtd%d not in /proc/mtd\n", idx);
		return EX_REFUSE;
	}
	if (strcmp(e->name, pos[1]) != 0) {
		fprintf(stderr, "refuse: mtd%d is named \"%s\", not \"%s\"\n",
			idx, e->name, pos[1]);
		return EX_REFUSE;
	}
	procmtd_by_name(&pm, ALLOWED_NAME, &cnt);
	if (cnt != 1) {
		fprintf(stderr, "refuse: %d partitions named \"" ALLOWED_NAME "\"\n", cnt);
		return EX_REFUSE;
	}
	if (e->size != EXPECT_PART_SIZE || e->erasesize != EXPECT_ERASESIZE) {
		fprintf(stderr, "refuse: mtd%d size/erasesize 0x%x/0x%x, expected "
			"0x%x/0x%x for G-2425G image1\n", idx, e->size, e->erasesize,
			EXPECT_PART_SIZE, EXPECT_ERASESIZE);
		return EX_REFUSE;
	}
	printf("target: %s = mtd%d \"%s\" size 0x%x erasesize 0x%x%s\n", pos[0],
	       idx, e->name, e->size, e->erasesize, file_mode ? " [FILE MODE]" : "");

	/* 2. image */
	ifd = open(pos[2], O_RDONLY | O_CLOEXEC);
	if (ifd < 0) {
		fprintf(stderr, "error: open %s: %s\n", pos[2], strerror(errno));
		return EX_REFUSE;
	}
	memset(&im, 0, sizeof(im));
	im.ubi_off = ubi_at;
	if (validate_image(ifd, e->size, &im) < 0 ||
	    mark_check((const uint8_t *)im.version, lay415) < 0)
		return EX_REFUSE;
	{
		char hx[65];
		sha256_hex(im.sha, hx);
		printf("image: %s\n  version \"%s\" total 0x%x kernel 0x%x rootfs 0x%x "
		       "trailer 0x%x crc 0x%08x OK\n  sha256 %s\n", pos[2], im.version,
		       im.total, im.klen, im.rlen, im.tlen, im.crc, hx);
		if (im.ubi_off)
			printf("  UBI at 0x%llx, file 0x%llx bytes\n",
			       (unsigned long long)im.ubi_off,
			       (unsigned long long)im.fsize);
	}

	/* 3. partition */
	if (!file_mode && check_not_in_use(idx) < 0)
		return EX_REFUSE;
	if (part_open(&p, pos[0], e, file_mode, do_write) < 0)
		return EX_REFUSE;
	memcpy(p.fake_bad, fake_bad, sizeof(fake_bad));
	p.nfake_bad = nfake;
	p.inject_corrupt = inject;

	{
		char dir[256];
		const char *sl = strrchr(pos[0], '/');

		if (!sl)
			snprintf(dir, sizeof(dir), ".");
		else if (sl == pos[0])
			snprintf(dir, sizeof(dir), "/");
		else
			snprintf(dir, sizeof(dir), "%.*s", (int)(sl - pos[0]), pos[0]);
		if (check_rootfs_not_in_target(&pm, dir, file_mode, &p,
					       running_slot) < 0) {
			part_close(&p);
			return EX_REFUSE;
		}
	}

	uint32_t es = p.erasesize, ws = p.writesize;
	uint64_t wlen = im.fsize;	/* == total_len unless --ubi-at */
	uint64_t img_blocks = (wlen + es - 1) / es;
	uint64_t nblocks = img_blocks + 1;
	if (nblocks * es > p.size || im.ubi_off)
		nblocks = p.size / es;	/* UBI: no stale stock data anywhere */
	uint64_t range = nblocks * es;

	for (uint64_t b = 0; b < nblocks; b++) {
		int r = part_is_bad(&p, b * es);
		if (r != 0) {
			fprintf(stderr, "refuse: %s at 0x%llx (block %llu); the loader "
				"reads linearly, cannot skip\n",
				r > 0 ? "BAD BLOCK" : "bad-block query failed",
				(unsigned long long)(b * es), (unsigned long long)b);
			part_close(&p);
			return EX_REFUSE;
		}
	}
	printf("geometry: erasesize 0x%x writesize 0x%x; no bad blocks in "
	       "[0, 0x%llx)\n", es, ws, (unsigned long long)range);

	uint8_t *fb = malloc(es), *rb = malloc(es);
	if (!fb || !rb) {
		free(fb);
		free(rb);
		part_close(&p);
		return EX_FLASH;
	}

	if (part_read(&p, 0, rb, HDR2_LEN) == 0) {
		if (!memcmp(rb, "HDR2", 4)) {
			printf("current slot: HDR2 version ");
			print_cstr(rb + 0x10, 32);
			printf(" total 0x%x\n", le32(rb + 8));
		} else {
			printf("current slot: no HDR2 header\n");
		}
	}
	printf("plan: erase %llu blocks [0x0, 0x%llx) (image %llu blocks + %s), "
	       "write 0x%llx bytes in 0x%x pages (0xFF padded, all-0xFF pages "
	       "left erased), read back and verify [0x0, 0x%llx)\n",
	       (unsigned long long)nblocks, (unsigned long long)range,
	       (unsigned long long)img_blocks,
	       im.ubi_off ? "rest of the slot" : "1 stale-clear block",
	       (unsigned long long)wlen, ws, (unsigned long long)range);

	if (!do_write) {
		printf("DRY RUN: nothing written. Re-run with --write to flash.\n");
		free(fb);
		free(rb);
		part_close(&p);
		return EX_OK;
	}

	/*
	 * Don't let an SSH drop or ^C kill us half-way with the stock
	 * partition lock open; finish, verify and re-lock instead.
	 */
	signal(SIGHUP, SIG_IGN);
	signal(SIGINT, SIG_IGN);
	signal(SIGTERM, SIG_IGN);
	signal(SIGPIPE, SIG_IGN);

	/* 3b. open the stock kernel's partition write lock (see common.c) */
	nsb = part_nsb_unlock(&p);
	if (nsb < 0) {
		fprintf(stderr, "error: stock partition unlock ioctl: %s\n",
			strerror(errno));
		nsb = 1;
		goto out;
	}
	printf("stock partition lock: %s\n",
	       nsb == 0 ? "unlocked for this write" : "not present");

	/* 4. erase */
	for (uint64_t b = 0; b < nblocks; b++)
		if (part_erase(&p, b * es) < 0)
			goto out;
	printf("erased %llu blocks\n", (unsigned long long)nblocks);

	/* 5. write, block by block, from the image file */
	for (uint64_t off = 0; off < wlen; off += es) {
		size_t n = wlen - off < es ? wlen - off : es;
		size_t wl = (n + ws - 1) / ws * ws;
		memset(fb, 0xff, es);
		if (read_full_fd(ifd, off, fb, n) < 0) {
			perror("read image");
			goto out;
		}
		if (part_write(&p, off, fb, wl) < 0)
			goto out;
	}
	printf("wrote 0x%llx bytes\n", (unsigned long long)wlen);

	/* 6. read back everything erased, compare, CRC + sha256 */
	{
		struct sha256 s;
		uint8_t d[32];
		char hx[65], hx2[65];
		uint32_t crc = 0;
		uint64_t mism = 0, first = 0;

		sha256_init(&s);
		for (uint64_t off = 0; off < range; off += es) {
			memset(fb, 0xff, es);
			if (off < wlen) {
				size_t n = wlen - off < es ? wlen - off : es;
				if (read_full_fd(ifd, off, fb, n) < 0) {
					perror("read image");
					goto out;
				}
			}
			if (part_read(&p, off, rb, es) < 0)
				goto out;
			for (uint32_t i = 0; i < es; i++)
				if (fb[i] != rb[i]) {
					if (!mism)
						first = off + i;
					mism++;
				}
			if (off < wlen) {
				size_t n = wlen - off < es ? wlen - off : es;
				sha256_update(&s, rb, n);
				if (off < im.total && off + n > HDR2_LEN) {
					if (off + n > im.total)
						n = im.total - off;
					size_t skip = off < HDR2_LEN ? HDR2_LEN - off : 0;
					crc = crc32_update(crc, rb + skip, n - skip);
				}
			}
		}
		sha256_final(&s, d);
		sha256_hex(d, hx);
		sha256_hex(im.sha, hx2);
		crc = ~crc;
		printf("readback [0x0,0x%llx) sha256 %s\n", (unsigned long long)wlen, hx);
		printf("readback HDR2 CRC 0x%08x (header 0x%08x)\n", crc, im.crc);
		if (mism) {
			fprintf(stderr, "VERIFY FAILED: %llu mismatching bytes, first at "
				"0x%llx\n", (unsigned long long)mism,
				(unsigned long long)first);
			goto out;
		}
		if (strcmp(hx, hx2) || crc != im.crc) {
			fprintf(stderr, "VERIFY FAILED: readback sha/crc differs from "
				"validated image (image file changed?)\n");
			goto out;
		}
		printf("VERIFY OK: [0x0,0x%llx) matches image + 0xFF padding\n",
		       (unsigned long long)range);
		rc = EX_OK;
	}
out:
	if (nsb == 0) {
		if (part_nsb_lock(&p) == 0) {
			printf("stock partition lock: re-locked\n");
		} else {
			fprintf(stderr, "WARNING: stock partition re-lock failed (%s); "
				"partitions stay writable until reboot\n",
				strerror(errno));
			if (rc == EX_OK)
				rc = EX_FLASH;
		}
	}
	part_close(&p);
	close(ifd);
	free(fb);
	free(rb);
	if (rc != EX_OK)
		fprintf(stderr, "FAILED: image1 slot may be partially written; "
			"do NOT switch boot flags to slot 1\n");
	return rc;
}
