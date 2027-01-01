#define _GNU_SOURCE
#include "common.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <unistd.h>
#include <mtd/mtd-user.h>

/* ------------------------------------------------------------------ */
/* /proc/mtd                                                          */

int procmtd_load(const char *path, struct procmtd *pm)
{
	FILE *f = fopen(path, "r");
	char line[512];

	memset(pm, 0, sizeof(*pm));
	if (!f) {
		fprintf(stderr, "error: cannot open %s: %s\n", path, strerror(errno));
		return -1;
	}
	while (fgets(line, sizeof(line), f)) {
		unsigned idx;
		unsigned long size, es;
		char name[64];
		int end = -1;

		if (strncmp(line, "mtd", 3) != 0)
			continue;   /* header line "dev: size erasesize name" */
		if (sscanf(line, "mtd%u: %lx %lx \"%63[^\"]\"%n",
			   &idx, &size, &es, name, &end) != 4 || end < 0) {
			fprintf(stderr, "error: unparsable %s line: %s", path, line);
			fclose(f);
			return -1;
		}
		if (pm->n >= PROCMTD_MAX || idx > 1000 || size > 0xffffffffUL ||
		    es > 0xffffffffUL) {
			fprintf(stderr, "error: bad %s entry: %s", path, line);
			fclose(f);
			return -1;
		}
		if (procmtd_by_idx(pm, idx)) {
			fprintf(stderr, "error: duplicate mtd%u in %s\n", idx, path);
			fclose(f);
			return -1;
		}
		pm->e[pm->n].idx = idx;
		pm->e[pm->n].size = size;
		pm->e[pm->n].erasesize = es;
		snprintf(pm->e[pm->n].name, sizeof(pm->e[pm->n].name), "%s", name);
		pm->n++;
	}
	fclose(f);
	if (pm->n == 0) {
		fprintf(stderr, "error: no mtd entries in %s\n", path);
		return -1;
	}
	return 0;
}

const struct procmtd_ent *procmtd_by_idx(const struct procmtd *pm, int idx)
{
	for (int i = 0; i < pm->n; i++)
		if (pm->e[i].idx == idx)
			return &pm->e[i];
	return NULL;
}

const struct procmtd_ent *procmtd_by_name(const struct procmtd *pm,
					  const char *name, int *count)
{
	const struct procmtd_ent *r = NULL;
	int c = 0;

	for (int i = 0; i < pm->n; i++)
		if (strcmp(pm->e[i].name, name) == 0) {
			r = &pm->e[i];
			c++;
		}
	if (count)
		*count = c;
	return c == 1 ? r : NULL;
}

/* Issue #72 (common.h): 14 entries; a size of 0 is the nested "rootfs",
 * whose size depends on the stock firmware (above 0, below the slot) */
static const struct { const char *name; uint32_t size; } lay415[2][14] = {
	{ { "bootloader", 0x40000 }, { "romfile", 0x40000 },
	  { "linux", SLOT_SIZE_415M }, { "rootfs", 0 }, { "image1", SLOT_SIZE_415M },
	  { "config", 0x800000 }, { "log", 0xc00000 }, { "extfs", 0x600000 },
	  { "bosa", 0x40000 }, { "flag", 0x40000 }, { "flagback", 0x40000 },
	  { "ri", 0x40000 }, { "riback", 0x40000 }, { "data", 0x6e00000 } },
	{ { "bootloader", 0x40000 }, { "romfile", 0x40000 },
	  { "image0", SLOT_SIZE_415M }, { "linux", SLOT_SIZE_415M }, { "rootfs", 0 },
	  { "config", 0x800000 }, { "log", 0xc00000 }, { "extfs", 0x600000 },
	  { "bosa", 0x40000 }, { "flag", 0x40000 }, { "flagback", 0x40000 },
	  { "ri", 0x40000 }, { "riback", 0x40000 }, { "data", 0x6e00000 } },
};

int procmtd_layout_415m(const struct procmtd *pm)
{
	for (int v = 0; v < 2; v++) {
		int ok = pm->n == 14;

		for (int i = 0; ok && i < 14; i++) {
			const struct procmtd_ent *e = procmtd_by_idx(pm, i);
			uint32_t want = lay415[v][i].size;

			ok = e && !strcmp(e->name, lay415[v][i].name) &&
			     e->erasesize == ERASE_BLK &&
			     (want ? e->size == want :
			      e->size > 0 && e->size < SLOT_SIZE_415M);
		}
		if (ok)
			return 1;
	}
	return 0;
}

int procmtd_openwrt_415m(const struct procmtd *pm)
{
	const struct procmtd_ent *a = procmtd_by_name(pm, "linux", NULL);
	const struct procmtd_ent *b = procmtd_by_name(pm, "image1", NULL);
	const struct procmtd_ent *u = procmtd_by_name(pm, "ubi", NULL);
	int n = 0;

	procmtd_by_name(pm, "image_oflt", &n);
	return a && b && u && n == 0 && a->size == SLOT_SIZE_415M &&
	       b->size == SLOT_SIZE_415M && u->size == SLOT_SIZE_415M - UBI_OFF;
}

int mark_check(const uint8_t *version, int is_415m)
{
	int has = !memcmp(version, MARK_415M, strlen(MARK_415M));

	if (has == !!is_415m)
		return 0;
	fprintf(stderr, has ?
		"refuse: this image is for the G-2425G-A with 41.5 MiB slots "
		"(issue #72), and this flash has 34 MiB slots\n" :
		"refuse: this image is for 34 MiB slots; on this G-2425G-A with "
		"41.5 MiB slots (issue #72) it would overwrite the stock "
		"firmware\n");
	return -1;
}

int mark_ab(const uint8_t *version)
{
	static const char own[] = "OpenWrt-", big[] = MARK_415M "-";
	size_t n = !memcmp(version, big, sizeof(big) - 1) ? sizeof(big) - 1 :
		   sizeof(own) - 1;

	return !memcmp(version, own, sizeof(own) - 1) &&
	       !memcmp(version + n, MARK_AB, sizeof(MARK_AB) - 1);
}

static int sys_offset(const struct procmtd *pm, const char *sys_mtd,
		      const char *name, uint64_t *out)
{
	const struct procmtd_ent *e = procmtd_by_name(pm, name, NULL);
	unsigned long long v;
	char path[300];
	FILE *f;
	int ok;

	if (!e)
		return -1;
	snprintf(path, sizeof(path), "%s/mtd%d/offset", sys_mtd, e->idx);
	f = fopen(path, "r");
	if (!f)
		return -1;
	ok = fscanf(f, "%llu", &v) == 1;
	fclose(f);
	*out = v;
	return ok ? 0 : -1;
}

int running_slot(const struct procmtd *pm, const char *sys_mtd)
{
	uint64_t a, b, u;

	if (sys_offset(pm, sys_mtd, "linux", &a) < 0 ||
	    sys_offset(pm, sys_mtd, "image1", &b) < 0 ||
	    sys_offset(pm, sys_mtd, "ubi", &u) < 0)
		return -1;
	return u == a + UBI_OFF ? 0 : u == b + UBI_OFF ? 1 : -1;
}

int mtd_index_from_path(const char *path)
{
	const char *b = strrchr(path, '/');
	long v = 0;

	b = b ? b + 1 : path;
	if (strncmp(b, "mtd", 3) != 0)
		return -1;
	b += 3;
	if (!*b || (b[0] == '0' && b[1]))      /* empty or leading zero */
		return -1;
	for (; *b; b++) {
		if (*b < '0' || *b > '9')
			return -1;  /* rejects mtd4ro, mtdblock4, ... */
		v = v * 10 + (*b - '0');
		if (v > 1000)
			return -1;
	}
	return (int)v;
}

/* ------------------------------------------------------------------ */
/* raw fd helpers                                                     */

int read_full_fd(int fd, uint64_t off, uint8_t *buf, size_t len)
{
	while (len) {
		ssize_t r = pread(fd, buf, len, (off_t)off);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (r == 0) {
			errno = EIO;
			return -1;
		}
		buf += r; off += r; len -= r;
	}
	return 0;
}

int write_full_fd(int fd, uint64_t off, const uint8_t *buf, size_t len)
{
	while (len) {
		ssize_t r = pwrite(fd, buf, len, (off_t)off);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (r == 0) {
			errno = EIO;
			return -1;
		}
		buf += r; off += r; len -= r;
	}
	return 0;
}

/* ------------------------------------------------------------------ */
/* partitions                                                         */

int part_open(struct part *p, const char *path, const struct procmtd_ent *e,
	      int file_mode, int writable)
{
	struct stat st;

	memset(p, 0, sizeof(*p));
	p->fd = -1;
	snprintf(p->path, sizeof(p->path), "%s", path);
	snprintf(p->name, sizeof(p->name), "%s", e->name);
	p->idx = e->idx;
	p->file_mode = file_mode;
	p->writable = writable;

	p->fd = open(path, (writable ? O_RDWR : O_RDONLY) | O_CLOEXEC);
	if (p->fd < 0) {
		fprintf(stderr, "error: open %s: %s\n", path, strerror(errno));
		return -1;
	}
	if (fstat(p->fd, &st) < 0) {
		fprintf(stderr, "error: fstat %s: %s\n", path, strerror(errno));
		goto fail;
	}

	if (file_mode) {
		if (!S_ISREG(st.st_mode)) {
			fprintf(stderr, "refuse: %s is not a regular file; test "
				"overrides (--proc-mtd/--dev-dir) only work on files\n", path);
			goto fail;
		}
		if ((uint64_t)st.st_size != e->size) {
			fprintf(stderr, "refuse: %s size 0x%llx != /proc/mtd size 0x%x\n",
				path, (unsigned long long)st.st_size, e->size);
			goto fail;
		}
		p->size = st.st_size;
		p->erasesize = e->erasesize;
		p->writesize = FILE_MODE_WRITESIZE;
		p->mtd_type = 0;
	} else {
		struct mtd_info_user mi;

		if (!S_ISCHR(st.st_mode)) {
			fprintf(stderr, "refuse: %s is not a character device\n", path);
			goto fail;
		}
		if (major(st.st_rdev) != MTD_CHAR_MAJOR ||
		    minor(st.st_rdev) != (unsigned)(2 * e->idx)) {
			fprintf(stderr, "refuse: %s is char %u:%u, expected mtd%d = %u:%u "
				"(read-write node)\n", path, major(st.st_rdev),
				minor(st.st_rdev), e->idx, MTD_CHAR_MAJOR, 2 * e->idx);
			goto fail;
		}
		if (ioctl(p->fd, MEMGETINFO, &mi) < 0) {
			fprintf(stderr, "error: MEMGETINFO %s: %s\n", path, strerror(errno));
			goto fail;
		}
		if (mi.size != e->size || mi.erasesize != e->erasesize) {
			fprintf(stderr, "refuse: MEMGETINFO size/erasesize 0x%x/0x%x != "
				"/proc/mtd 0x%x/0x%x\n", mi.size, mi.erasesize,
				e->size, e->erasesize);
			goto fail;
		}
		if (writable && !(mi.flags & MTD_WRITEABLE)) {
			fprintf(stderr, "refuse: %s is not writeable (flags 0x%x)\n",
				path, mi.flags);
			goto fail;
		}
		if (mi.type != MTD_NANDFLASH && mi.type != MTD_MLCNANDFLASH)
			fprintf(stderr, "warning: %s mtd type %u is not NAND; bad-block "
				"info may be unavailable\n", path, mi.type);
		p->size = mi.size;
		p->erasesize = mi.erasesize;
		p->writesize = mi.writesize;
		p->mtd_type = mi.type;
	}

	if (!p->erasesize || !p->writesize || p->erasesize % p->writesize ||
	    p->size % p->erasesize || p->erasesize > (1u << 20)) {
		fprintf(stderr, "refuse: %s odd geometry size=0x%llx erase=0x%x "
			"write=0x%x\n", path, (unsigned long long)p->size,
			p->erasesize, p->writesize);
		goto fail;
	}
	return 0;
fail:
	close(p->fd);
	p->fd = -1;
	return -1;
}

void part_close(struct part *p)
{
	if (p->fd >= 0) {
		if (p->file_mode && p->writable)
			fsync(p->fd);
		close(p->fd);
	}
	p->fd = -1;
}

int part_is_bad(struct part *p, uint64_t off)
{
	if (p->file_mode) {
		for (int i = 0; i < p->nfake_bad; i++)
			if (p->fake_bad[i] / p->erasesize == off / p->erasesize)
				return 1;
		return 0;
	} else {
		loff_t o = (loff_t)off;
		int r = ioctl(p->fd, MEMGETBADBLOCK, &o);
		if (r < 0) {
			fprintf(stderr, "error: MEMGETBADBLOCK %s @0x%llx: %s\n",
				p->path, (unsigned long long)off, strerror(errno));
			return -1;
		}
		return r ? 1 : 0;
	}
}

unsigned long part_cut, part_ops;

/* 1: this is the last operation, and it gets only half done */
static int cut_here(void)
{
	return ++part_ops * 2 - 1 == part_cut;
}

static void cut_after(struct part *p)
{
	if (part_cut && part_ops * 2 >= part_cut) {
		fsync(p->fd);
		_exit(EX_CUT);
	}
}

int part_erase(struct part *p, uint64_t off)
{
	if (off % p->erasesize || off + p->erasesize > p->size) {
		fprintf(stderr, "internal: bad erase offset 0x%llx\n",
			(unsigned long long)off);
		return -1;
	}
	if (p->file_mode) {
		uint8_t *ff = malloc(p->erasesize);
		int r;

		if (!ff)
			return -1;
		memset(ff, 0xff, p->erasesize);
		r = write_full_fd(p->fd, off, ff, p->erasesize / (1 + cut_here()));
		free(ff);
		cut_after(p);
		if (r < 0 || fsync(p->fd) < 0) {
			fprintf(stderr, "error: emulated erase %s @0x%llx: %s\n",
				p->path, (unsigned long long)off, strerror(errno));
			return -1;
		}
		return 0;
	} else {
		struct erase_info_user ei;

		ei.start = (uint32_t)off;
		ei.length = p->erasesize;
		if (ioctl(p->fd, MEMERASE, &ei) < 0) {
			fprintf(stderr, "error: MEMERASE %s @0x%llx: %s\n",
				p->path, (unsigned long long)off, strerror(errno));
			return -1;
		}
		return 0;
	}
}

/*
 * Write len bytes (multiple of writesize, page aligned) into freshly erased
 * flash. Pages that are entirely 0xFF are skipped (left erased, like
 * nandwrite --skip-all-ffs); they read back as 0xFF either way.
 */
int part_write(struct part *p, uint64_t off, const uint8_t *buf, size_t len)
{
	if (off % p->writesize || len % p->writesize || off + len > p->size) {
		fprintf(stderr, "internal: bad write 0x%llx+0x%zx\n",
			(unsigned long long)off, len);
		return -1;
	}
	for (size_t i = 0; i < len; i += p->writesize) {
		if (all_ff(buf + i, p->writesize))
			continue;
		if (write_full_fd(p->fd, off + i, buf + i, p->writesize /
				  (1 + (p->file_mode && cut_here()))) < 0) {
			fprintf(stderr, "error: write %s @0x%llx: %s\n", p->path,
				(unsigned long long)(off + i), strerror(errno));
			return -1;
		}
		if (p->file_mode)
			cut_after(p);
	}
	if (p->file_mode) {
		if (p->inject_corrupt) {
			uint8_t b = buf[len / 2] ^ 0x01;
			write_full_fd(p->fd, off + len / 2, &b, 1);
			fprintf(stderr, "TEST: injected corruption into %s @0x%llx\n",
				p->path, (unsigned long long)(off + len / 2));
		}
		if (fsync(p->fd) < 0)
			return -1;
	}
	return 0;
}

int part_read(struct part *p, uint64_t off, uint8_t *buf, size_t len)
{
	if (off + len > p->size)
		return -1;
	if (read_full_fd(p->fd, off, buf, len) < 0) {
		fprintf(stderr, "error: read %s @0x%llx: %s\n", p->path,
			(unsigned long long)off, strerror(errno));
		return -1;
	}
	return 0;
}

/* ------------------------------------------------------------------ */
/* misc                                                               */

int all_ff(const uint8_t *b, size_t n)
{
	for (size_t i = 0; i < n; i++)
		if (b[i] != 0xff)
			return 0;
	return 1;
}

void print_cstr(const uint8_t *b, size_t max)
{
	putchar('"');
	for (size_t i = 0; i < max && b[i]; i++) {
		if (b[i] >= 0x20 && b[i] < 0x7f && b[i] != '"' && b[i] != '\\')
			putchar(b[i]);
		else
			printf("\\x%02x", b[i]);
	}
	putchar('"');
}

int parse_u64(const char *s, uint64_t *out)
{
	char *end;
	unsigned long long v;

	errno = 0;
	v = strtoull(s, &end, 0);
	if (errno || end == s || *end)
		return -1;
	*out = v;
	return 0;
}

/* ------------------------------------------------------------------ */
/* CRC-32                                                             */

uint32_t crc32_update(uint32_t crc, const uint8_t *buf, size_t len)
{
	static uint32_t tab[256];
	static int init;

	if (!init) {
		for (uint32_t i = 0; i < 256; i++) {
			uint32_t c = i;
			for (int k = 0; k < 8; k++)
				c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
			tab[i] = c;
		}
		init = 1;
	}
	crc = ~crc;
	while (len--)
		crc = tab[(crc ^ *buf++) & 0xff] ^ (crc >> 8);
	return ~crc;
}

/* ------------------------------------------------------------------ */
/* SHA-256 (FIPS 180-4)                                               */

static const uint32_t K256[64] = {
	0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
	0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
	0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
	0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
	0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
	0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
	0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
	0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,
};

#define ROR(x, n) (((x) >> (n)) | ((x) << (32 - (n))))

static void sha256_block(struct sha256 *s, const uint8_t *p)
{
	uint32_t w[64], a, b, c, d, e, f, g, h;

	for (int i = 0; i < 16; i++)
		w[i] = (uint32_t)p[4*i] << 24 | (uint32_t)p[4*i+1] << 16 |
		       (uint32_t)p[4*i+2] << 8 | p[4*i+3];
	for (int i = 16; i < 64; i++) {
		uint32_t s0 = ROR(w[i-15], 7) ^ ROR(w[i-15], 18) ^ (w[i-15] >> 3);
		uint32_t s1 = ROR(w[i-2], 17) ^ ROR(w[i-2], 19) ^ (w[i-2] >> 10);
		w[i] = w[i-16] + s0 + w[i-7] + s1;
	}
	a = s->h[0]; b = s->h[1]; c = s->h[2]; d = s->h[3];
	e = s->h[4]; f = s->h[5]; g = s->h[6]; h = s->h[7];
	for (int i = 0; i < 64; i++) {
		uint32_t S1 = ROR(e, 6) ^ ROR(e, 11) ^ ROR(e, 25);
		uint32_t ch = (e & f) ^ (~e & g);
		uint32_t t1 = h + S1 + ch + K256[i] + w[i];
		uint32_t S0 = ROR(a, 2) ^ ROR(a, 13) ^ ROR(a, 22);
		uint32_t mj = (a & b) ^ (a & c) ^ (b & c);
		uint32_t t2 = S0 + mj;
		h = g; g = f; f = e; e = d + t1;
		d = c; c = b; b = a; a = t1 + t2;
	}
	s->h[0] += a; s->h[1] += b; s->h[2] += c; s->h[3] += d;
	s->h[4] += e; s->h[5] += f; s->h[6] += g; s->h[7] += h;
}

void sha256_init(struct sha256 *s)
{
	static const uint32_t iv[8] = {
		0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,
		0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19,
	};
	memcpy(s->h, iv, sizeof(iv));
	s->len = 0;
	s->blen = 0;
}

void sha256_update(struct sha256 *s, const void *data, size_t len)
{
	const uint8_t *p = data;

	s->len += len;
	if (s->blen) {
		size_t n = 64 - s->blen < len ? 64 - s->blen : len;
		memcpy(s->buf + s->blen, p, n);
		s->blen += n; p += n; len -= n;
		if (s->blen == 64) {
			sha256_block(s, s->buf);
			s->blen = 0;
		}
	}
	while (len >= 64) {
		sha256_block(s, p);
		p += 64; len -= 64;
	}
	if (len) {
		memcpy(s->buf, p, len);
		s->blen = len;
	}
}

void sha256_final(struct sha256 *s, uint8_t out[32])
{
	uint64_t bits = s->len * 8;
	uint8_t pad = 0x80, z = 0, lb[8];

	sha256_update(s, &pad, 1);
	while (s->blen != 56)
		sha256_update(s, &z, 1);
	for (int i = 0; i < 8; i++)
		lb[i] = bits >> (56 - 8 * i);
	sha256_update(s, lb, 8);
	for (int i = 0; i < 8; i++) {
		out[4*i]   = s->h[i] >> 24;
		out[4*i+1] = s->h[i] >> 16;
		out[4*i+2] = s->h[i] >> 8;
		out[4*i+3] = s->h[i];
	}
}

void sha256_hex(const uint8_t d[32], char out[65])
{
	for (int i = 0; i < 32; i++)
		sprintf(out + 2 * i, "%02x", d[i]);
	out[64] = 0;
}

void sha256_buf_hex(const void *data, size_t len, char out[65])
{
	struct sha256 s;
	uint8_t d[32];

	sha256_init(&s);
	sha256_update(&s, data, len);
	sha256_final(&s, d);
	sha256_hex(d, out);
}

/*
 * Stock Nokia/EcoNet 3.18 kernel ("nsb" patch): mtd_erase()/mtd_write() fail
 * with EINVAL for partitions named bootloader, kernel, linux, rootfs,
 * kernel_slave, rootfs_slave, image0, image1, ri, riback while a global lock
 * flag is set (bootloader is refused even when unlocked). Two private mtdchar
 * ioctls toggle the flag; each copies 8 bytes from the argument and ignores
 * them. Stock libupgradeimpl.so mtd_write() brackets its writes with exactly
 * these. The flag is global, so re-lock as soon as the write is done.
 * Other kernels answer ENOTTY; that is reported as "not present" (1).
 */
#define NSB_MTD_LOCK   0x80084d7dul
#define NSB_MTD_UNLOCK 0x80084d7eul

static int nsb_ioctl(struct part *p, unsigned long cmd)
{
	uint64_t dummy = 0;

	if (p->file_mode)
		return 1;
	if (ioctl(p->fd, cmd, &dummy) < 0) {
		if (errno == ENOTTY)
			return 1;
		return -1;
	}
	return 0;
}

int part_nsb_unlock(struct part *p)
{
	return nsb_ioctl(p, NSB_MTD_UNLOCK);
}

int part_nsb_lock(struct part *p)
{
	return nsb_ioctl(p, NSB_MTD_LOCK);
}
