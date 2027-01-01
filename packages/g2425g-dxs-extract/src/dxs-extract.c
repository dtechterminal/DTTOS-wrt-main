// SPDX-License-Identifier: GPL-2.0-only
/*
 * g2425g-dxs-extract: copy the MaxLinear DXS (PEF32001) PRAM firmware and
 * the IBB12 BBD coefficient file out of the router's own stock firmware.
 *
 * The stock Nokia G-2425G-A root filesystem is squashfs 4.0 with the legacy
 * LZMA compressor (compression id 2: every block is an "lzma alone" stream,
 * 5 property bytes + 8-byte little-endian uncompressed size, then the range
 * coder data). OpenWrt's kernel only has XZ for squashfs, so this reads the
 * image in userspace: it finds the superblock inside the slot image (HDR2
 * header, else a scan), walks the directory tables to the two files, and
 * decodes only the blocks it needs with the LZMA SDK decoder (LzmaDec.c,
 * public domain). The image is opened read-only and never written.
 *
 * A file is written only when both files decode and both SHA-256 sums
 * match the stock G-2425G-A copies (the same pins as
 * fxs/tools/extract-dxs-firmware.sh and package g2425g-dxs-firmware), each
 * as a temporary file in the output directory, fsync()ed, then rename()d.
 *
 * Usage: g2425g-dxs-extract [-n] [-o OUTDIR] [IMAGE...]
 *        g2425g-dxs-extract -s DIR [-n] [-o OUTDIR]
 *   IMAGE   a dump or device holding the stock squashfs: /dev/mtdXro of
 *           slot "linux" (HDR2 image) or the squashfs slice itself. Several
 *           are tried in order. Default: the read-only devices of the mtd
 *           partitions "linux" and "image1".
 *   -o DIR  output directory (default /lib/firmware/airoha-voice)
 *   -n      check only: find and verify both files, write nothing
 *   -s DIR  take the two files from DIR, where an earlier run put them, with
 *           the same check of their SHA-256 (/usr/sbin/g2425g-slots keeps a
 *           copy for the time when slot A no longer holds the stock firmware)
 *
 * Exit status: 0 written (or already present), 1 usage or I/O error,
 * 2 no LZMA squashfs or the files are not in it, 3 SHA-256 mismatch.
 */
#define _GNU_SOURCE
#define _FILE_OFFSET_BITS 64

#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "LzmaDec.h"

/* DEFAULT_OUT and the WANT[] names are g2425g-fxs's FW_DIR (files/fxs.env)
 * and firmware.list; C cannot read those at build time, so
 * ci/ssot.d/hw-fibre.sh checks they match (and the SHA-256 pins against the
 * g2425g-dxs-firmware Makefile). */
#define DEFAULT_OUT	"/lib/firmware/airoha-voice"
#define MAX_FILE	(4u << 20)	/* both files are well under 1 MB */
#define META_SIZE	8192u
#define FRAG_NONE	0xffffffffu
#define SQ_LZMA		2

static const struct want {
	const char *path;	/* inside the stock rootfs */
	const char *name;	/* name in the output directory */
	const char *sha256;
} WANT[] = {
	/* stock G-2425G-A rootfs, /lib/modules/lantiq (2023-08-11 build) */
	{ "lib/modules/lantiq/DXS_FW.bin", "DXS_FW.bin",
	  "708f929decc967544c03295dbc7601ec6eda24c7197166d1d757afcabf3dd882" },
	{ "lib/modules/lantiq/DXS_BBD_IBB12.bin", "DXS_BBD_IBB12.bin",
	  "6d4573c8aaf20c4e1e912ed638d8952ba21c7808fc3653ccf52ce652193a2be2" },
};
#define NWANT (sizeof(WANT) / sizeof(WANT[0]))

enum { E_OK = 0, E_IO = 1, E_NOTFOUND = 2, E_HASH = 3 };

/* ------------------------------------------------------------------ */
/* SHA-256 (FIPS 180-4)                                                */

struct sha256 {
	uint32_t h[8];
	uint64_t len;
	uint8_t buf[64];
	size_t n;
};

static const uint32_t K256[64] = {
	0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
	0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
	0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
	0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
	0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
	0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
	0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
	0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
};

#define ROR(x, n) (((x) >> (n)) | ((x) << (32 - (n))))

static void sha256_block(struct sha256 *s, const uint8_t *p)
{
	uint32_t w[64], a, b, c, d, e, f, g, h, t1, t2;
	int i;

	for (i = 0; i < 16; i++)
		w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 |
		       (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
	for (; i < 64; i++)
		w[i] = w[i - 16] + (ROR(w[i - 15], 7) ^ ROR(w[i - 15], 18) ^ (w[i - 15] >> 3)) +
		       w[i - 7] + (ROR(w[i - 2], 17) ^ ROR(w[i - 2], 19) ^ (w[i - 2] >> 10));

	a = s->h[0]; b = s->h[1]; c = s->h[2]; d = s->h[3];
	e = s->h[4]; f = s->h[5]; g = s->h[6]; h = s->h[7];
	for (i = 0; i < 64; i++) {
		t1 = h + (ROR(e, 6) ^ ROR(e, 11) ^ ROR(e, 25)) + ((e & f) ^ (~e & g)) + K256[i] + w[i];
		t2 = (ROR(a, 2) ^ ROR(a, 13) ^ ROR(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
		h = g; g = f; f = e; e = d + t1;
		d = c; c = b; b = a; a = t1 + t2;
	}
	s->h[0] += a; s->h[1] += b; s->h[2] += c; s->h[3] += d;
	s->h[4] += e; s->h[5] += f; s->h[6] += g; s->h[7] += h;
}

static void sha256_hex(const uint8_t *p, size_t len, char out[65])
{
	static const uint32_t H0[8] = {
		0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
		0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
	};
	struct sha256 s;
	uint64_t bits = (uint64_t)len * 8;
	int i;

	memcpy(s.h, H0, sizeof(H0));
	for (; len >= 64; p += 64, len -= 64)
		sha256_block(&s, p);
	memset(s.buf, 0, sizeof(s.buf));
	memcpy(s.buf, p, len);
	s.buf[len] = 0x80;
	if (len >= 56) {
		sha256_block(&s, s.buf);
		memset(s.buf, 0, sizeof(s.buf));
	}
	for (i = 0; i < 8; i++)
		s.buf[63 - i] = (uint8_t)(bits >> (8 * i));
	sha256_block(&s, s.buf);
	for (i = 0; i < 32; i++)
		sprintf(out + 2 * i, "%02x", (s.h[i / 4] >> (24 - 8 * (i % 4))) & 0xff);
}

/* ------------------------------------------------------------------ */
/* helpers                                                             */

static const char *cur_image = "";

static void msg(const char *fmt, ...)
{
	va_list ap;

	fprintf(stderr, "g2425g-dxs-extract: ");
	va_start(ap, fmt);
	vfprintf(stderr, fmt, ap);
	va_end(ap);
	fputc('\n', stderr);
}

static uint16_t le16(const uint8_t *p) { return (uint16_t)(p[0] | p[1] << 8); }
static uint32_t le32(const uint8_t *p) { return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24; }
static uint64_t le64(const uint8_t *p) { return le32(p) | (uint64_t)le32(p + 4) << 32; }

static void *sz_alloc(void *p, size_t size) { (void)p; return size ? malloc(size) : NULL; }
static void sz_free(void *p, void *a) { (void)p; free(a); }
static ISzAlloc lzma_alloc = { sz_alloc, sz_free };

/*
 * One squashfs-lzma block: 13-byte lzma-alone header, then the stream.
 * The size field is the uncompressed length, or all ones when the writer
 * left it unset (the stream then ends with an end marker). Returns the
 * decoded length, or -1.
 */
static long unlzma(const uint8_t *src, size_t srclen, uint8_t *dst, size_t dstmax)
{
	uint64_t size;
	SizeT dlen, slen;
	ELzmaStatus st;
	SRes r;

	if (srclen < LZMA_PROPS_SIZE + 8)
		return -1;
	size = le64(src + LZMA_PROPS_SIZE);
	if (size != UINT64_MAX && size > dstmax)
		return -1;
	dlen = size == UINT64_MAX ? dstmax : (SizeT)size;
	slen = srclen - LZMA_PROPS_SIZE - 8;
	r = LzmaDecode(dst, &dlen, src + LZMA_PROPS_SIZE + 8, &slen, src, LZMA_PROPS_SIZE,
		       LZMA_FINISH_ANY, &st, &lzma_alloc);
	if (r != SZ_OK)
		return -1;
	if (size != UINT64_MAX)
		return dlen == size ? (long)dlen : -1;
	/* unknown size: the end marker, or exactly a full buffer */
	if (st == LZMA_STATUS_FINISHED_WITH_MARK || st == LZMA_STATUS_MAYBE_FINISHED_WITHOUT_MARK ||
	    dlen == dstmax)
		return (long)dlen;
	return -1;
}

/* ------------------------------------------------------------------ */
/* squashfs 4.0                                                        */

struct sqfs {
	int fd;
	uint64_t base;		/* superblock offset in the image */
	uint64_t used;		/* bytes_used */
	uint32_t block_size;
	uint32_t frag_count;
	uint16_t flags;
	uint64_t root, inode_table, dir_table, frag_table;
	/* one decoded metadata block */
	uint64_t mpos, mnext;
	uint32_t mlen;
	int mvalid;
	uint8_t meta[META_SIZE];
	uint8_t *blk;		/* block_size bytes: compressed input */
	uint8_t *frag;		/* block_size bytes: decoded fragment block */
};

struct inode {
	int type;		/* 1 dir, 2 file (basic and extended merged) */
	/* directory */
	uint32_t dir_start, dir_size;
	uint16_t dir_off;
	/* regular file */
	uint64_t blocks_start, size;
	uint32_t frag, frag_off;
	/* where the block size list starts */
	uint64_t lpos;
	uint32_t loff;
};

static int pread_full(int fd, void *buf, size_t len, uint64_t off)
{
	uint8_t *p = buf;

	while (len) {
		ssize_t n = pread(fd, p, len, (off_t)off);

		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			return -1;
		p += n;
		len -= (size_t)n;
		off += (uint64_t)n;
	}
	return 0;
}

/* read inside the filesystem, bounded by bytes_used */
static int fs_read(struct sqfs *fs, uint64_t off, void *buf, size_t len)
{
	if (off > fs->used || len > fs->used - off) {
		msg("%s: squashfs read beyond its end (corrupt)", cur_image);
		return -1;
	}
	if (pread_full(fs->fd, buf, len, fs->base + off)) {
		msg("%s: read error at %#llx: %s", cur_image,
		    (unsigned long long)(fs->base + off), strerror(errno ? errno : EIO));
		return -1;
	}
	return 0;
}

static int meta_load(struct sqfs *fs, uint64_t pos)
{
	uint8_t hdr[2], raw[META_SIZE];
	uint32_t len;
	long n;

	if (fs->mvalid && fs->mpos == pos)
		return 0;
	fs->mvalid = 0;
	if (fs_read(fs, pos, hdr, 2))
		return -1;
	len = le16(hdr) & 0x7fff;
	if (!len || len > META_SIZE) {
		msg("%s: bad metadata block at %#llx", cur_image, (unsigned long long)pos);
		return -1;
	}
	if (fs_read(fs, pos + 2, raw, len))
		return -1;
	if (le16(hdr) & 0x8000) {
		memcpy(fs->meta, raw, len);
		n = len;
	} else if ((n = unlzma(raw, len, fs->meta, META_SIZE)) < 0) {
		msg("%s: metadata block at %#llx does not decode as LZMA", cur_image, (unsigned long long)pos);
		return -1;
	}
	fs->mpos = pos;
	fs->mnext = pos + 2 + len;
	fs->mlen = (uint32_t)n;
	fs->mvalid = 1;
	return 0;
}

/* read len bytes of the metadata stream at (*pos, *off) and advance */
static int meta_read(struct sqfs *fs, uint64_t *pos, uint32_t *off, void *buf, size_t len)
{
	uint8_t *p = buf;

	while (len) {
		size_t n;

		if (meta_load(fs, *pos))
			return -1;
		if (*off >= fs->mlen) {
			if (*off > fs->mlen) {
				msg("%s: metadata offset out of range (corrupt)", cur_image);
				return -1;
			}
			*pos = fs->mnext;
			*off = 0;
			continue;
		}
		n = fs->mlen - *off;
		if (n > len)
			n = len;
		memcpy(p, fs->meta + *off, n);
		p += n;
		len -= n;
		*off += (uint32_t)n;
	}
	return 0;
}

static int read_inode(struct sqfs *fs, uint64_t ref, struct inode *ino)
{
	uint64_t pos = fs->inode_table + (ref >> 16);
	uint32_t off = (uint32_t)(ref & 0xffff);
	uint8_t b[40];
	int t;

	memset(ino, 0, sizeof(*ino));
	if (meta_read(fs, &pos, &off, b, 16))
		return -1;
	t = le16(b);
	switch (t) {
	case 1:		/* basic directory */
		if (meta_read(fs, &pos, &off, b, 16))
			return -1;
		ino->type = 1;
		ino->dir_start = le32(b);
		ino->dir_size = le16(b + 8);
		ino->dir_off = le16(b + 10);
		break;
	case 8:		/* extended directory */
		if (meta_read(fs, &pos, &off, b, 24))
			return -1;
		ino->type = 1;
		ino->dir_size = le32(b + 4);
		ino->dir_start = le32(b + 8);
		ino->dir_off = le16(b + 18);
		break;
	case 2:		/* basic file */
		if (meta_read(fs, &pos, &off, b, 16))
			return -1;
		ino->type = 2;
		ino->blocks_start = le32(b);
		ino->frag = le32(b + 4);
		ino->frag_off = le32(b + 8);
		ino->size = le32(b + 12);
		break;
	case 9:		/* extended file */
		if (meta_read(fs, &pos, &off, b, 40))
			return -1;
		ino->type = 2;
		ino->blocks_start = le64(b);
		ino->size = le64(b + 8);
		ino->frag = le32(b + 28);
		ino->frag_off = le32(b + 32);
		break;
	default:
		ino->type = -t;	/* symlink, device, ...: not followed */
		return 0;
	}
	ino->lpos = pos;
	ino->loff = off;
	return 0;
}

/* name in directory dir -> inode reference; 1 found, 0 absent, -1 error */
static int dir_lookup(struct sqfs *fs, const struct inode *dir, const char *name, size_t nlen, uint64_t *ref)
{
	uint64_t pos = fs->dir_table + dir->dir_start;
	uint32_t off = dir->dir_off;
	int64_t left = (int64_t)dir->dir_size - 3;	/* size counts "." and ".." */
	uint8_t h[12], e[8];
	char ename[257];

	while (left >= 12) {
		uint32_t count, start, i;

		if (meta_read(fs, &pos, &off, h, 12))
			return -1;
		left -= 12;
		count = le32(h) + 1;
		start = le32(h + 4);
		if (count > 256) {
			msg("%s: bad directory header (corrupt)", cur_image);
			return -1;
		}
		for (i = 0; i < count; i++) {
			uint32_t n;

			if (meta_read(fs, &pos, &off, e, 8))
				return -1;
			n = le16(e + 6) + 1u;
			if (n > 256 || meta_read(fs, &pos, &off, ename, n))
				return -1;
			left -= 8 + n;
			if (n == nlen && !memcmp(ename, name, n)) {
				*ref = (uint64_t)start << 16 | le16(e);
				return 1;
			}
		}
	}
	return 0;
}

static int lookup(struct sqfs *fs, const char *path, struct inode *ino)
{
	const char *p = path;

	if (read_inode(fs, fs->root, ino))
		return -1;
	while (*p) {
		const char *s = strchr(p, '/');
		size_t n = s ? (size_t)(s - p) : strlen(p);
		uint64_t ref;
		int r;

		if (ino->type != 1)
			return 0;
		r = dir_lookup(fs, ino, p, n, &ref);
		if (r <= 0)
			return r;
		if (read_inode(fs, ref, ino))
			return -1;
		p += n + (s ? 1 : 0);
	}
	return 1;
}

/* one data or fragment block (size word: bit 24 = stored) into dst */
static long data_block(struct sqfs *fs, uint64_t pos, uint32_t word, uint8_t *dst, size_t dstmax)
{
	uint32_t len = word & 0xffffff;
	long n;

	if (len > fs->block_size) {
		msg("%s: data block larger than the block size (corrupt)", cur_image);
		return -1;
	}
	if (fs_read(fs, pos, fs->blk, len))
		return -1;
	if (word & (1u << 24)) {
		if (len > dstmax)
			return -1;
		memcpy(dst, fs->blk, len);
		return len;
	}
	n = unlzma(fs->blk, len, dst, dstmax);
	if (n < 0)
		msg("%s: data block at %#llx does not decode as LZMA", cur_image, (unsigned long long)pos);
	return n;
}

static uint8_t *read_file(struct sqfs *fs, struct inode *ino)
{
	uint64_t pos = ino->lpos, dpos = ino->blocks_start, done = 0;
	uint32_t off = ino->loff, bs = fs->block_size, nblocks, i;
	uint8_t *out;

	if (ino->size == 0 || ino->size > MAX_FILE) {
		msg("%s: unexpected file size %llu", cur_image, (unsigned long long)ino->size);
		return NULL;
	}
	out = malloc((size_t)ino->size);
	if (!out)
		return NULL;
	nblocks = (uint32_t)(ino->frag == FRAG_NONE ? (ino->size + bs - 1) / bs : ino->size / bs);

	for (i = 0; i < nblocks; i++) {
		uint8_t w[4];
		uint32_t want = (uint32_t)(ino->size - done < bs ? ino->size - done : bs);
		long n;

		if (meta_read(fs, &pos, &off, w, 4))
			goto fail;
		if ((le32(w) & 0xffffff) == 0) {	/* sparse */
			memset(out + done, 0, want);
		} else {
			n = data_block(fs, dpos, le32(w), out + done, want);
			if (n != (long)want) {
				if (n >= 0)
					msg("%s: data block decodes to %ld bytes, expected %u", cur_image, n, want);
				goto fail;
			}
			dpos += le32(w) & 0xffffff;
		}
		done += want;
	}

	if (done < ino->size) {
		uint8_t e[16], ip[8];
		uint64_t epos;
		uint32_t eoff, tail = (uint32_t)(ino->size - done);
		long n;

		if (ino->frag == FRAG_NONE || ino->frag >= fs->frag_count) {
			msg("%s: bad fragment index (corrupt)", cur_image);
			goto fail;
		}
		if (fs_read(fs, fs->frag_table + 8ull * (ino->frag / 512), ip, 8))
			goto fail;
		epos = le64(ip);
		eoff = (ino->frag % 512) * 16;
		if (meta_read(fs, &epos, &eoff, e, 16))
			goto fail;
		n = data_block(fs, le64(e), le32(e + 8), fs->frag, bs);
		if (n < 0)
			goto fail;
		if ((uint64_t)ino->frag_off + tail > (uint64_t)n) {
			msg("%s: fragment shorter than the file tail (corrupt)", cur_image);
			goto fail;
		}
		memcpy(out + done, fs->frag + ino->frag_off, tail);
	}
	return out;
fail:
	free(out);
	return NULL;
}

/* a squashfs 4.0 LZMA superblock at off? 1 yes, 0 no */
static int try_super(struct sqfs *fs, uint64_t off, uint64_t devsize, int verbose)
{
	uint8_t sb[96];
	uint64_t used;
	uint32_t bs;
	int log;

	if (off + sizeof(sb) > devsize || pread_full(fs->fd, sb, sizeof(sb), off))
		return 0;
	if (memcmp(sb, "hsqs", 4) || le16(sb + 28) != 4 || le16(sb + 30) != 0)
		return 0;
	bs = le32(sb + 12);
	log = le16(sb + 22);
	used = le64(sb + 40);
	if (log < 12 || log > 20 || bs != 1u << log || used < sizeof(sb) || used > devsize - off)
		return 0;
	if (le16(sb + 20) != SQ_LZMA) {
		if (verbose)
			msg("%s: squashfs at %#llx uses compression id %u, not LZMA (not the stock firmware)",
			    cur_image, (unsigned long long)off, le16(sb + 20));
		return 0;
	}
	fs->base = off;
	fs->used = used;
	fs->block_size = bs;
	fs->frag_count = le32(sb + 16);
	fs->flags = le16(sb + 24);
	fs->root = le64(sb + 32);
	fs->inode_table = le64(sb + 64);
	fs->dir_table = le64(sb + 72);
	fs->frag_table = le64(sb + 80);
	if (fs->inode_table >= used || fs->dir_table >= used ||
	    (fs->frag_count && fs->frag_table >= used))
		return 0;
	return 1;
}

/* the HDR2 slot header (kernel length at 0x50), then a scan */
static int find_super(struct sqfs *fs, uint64_t devsize)
{
	static uint8_t chunk[65536 + 3];
	uint8_t hdr[0x54];
	uint64_t off;

	if (devsize >= sizeof(hdr) && !pread_full(fs->fd, hdr, sizeof(hdr), 0) && !memcmp(hdr, "HDR2", 4)) {
		off = (uint64_t)le32(hdr + 4) + le32(hdr + 0x50);
		if (try_super(fs, off, devsize, 1))
			return 1;
	}
	for (off = 0; off < devsize; off += 65536) {
		size_t len = devsize - off < sizeof(chunk) ? (size_t)(devsize - off) : sizeof(chunk);
		size_t i;

		if (pread_full(fs->fd, chunk, len, off)) {
			msg("%s: read error at %#llx: %s", cur_image, (unsigned long long)off,
			    strerror(errno ? errno : EIO));
			return -1;
		}
		for (i = 0; i + 4 <= len && i < 65536; i++)
			if (chunk[i] == 'h' && !memcmp(chunk + i, "hsqs", 4) && try_super(fs, off + i, devsize, 1))
				return 1;
	}
	return 0;
}

/* ------------------------------------------------------------------ */
/* output                                                              */

static int mkdirs(const char *dir)
{
	char p[4096];
	size_t i, n = strlen(dir);

	if (n == 0 || n >= sizeof(p))
		return -1;
	memcpy(p, dir, n + 1);
	for (i = 1; i <= n; i++) {
		if (p[i] != '/' && p[i] != '\0')
			continue;
		p[i] = '\0';
		if (mkdir(p, 0755) && errno != EEXIST)
			return -1;
		p[i] = i == n ? '\0' : '/';
	}
	return 0;
}

static int write_atomic(const char *dir, const char *name, const uint8_t *data, size_t len)
{
	char tmp[4200], dst[4200];
	size_t done = 0;
	int fd;

	snprintf(dst, sizeof(dst), "%s/%s", dir, name);
	snprintf(tmp, sizeof(tmp), "%s/.%s.XXXXXX", dir, name);
	fd = mkstemp(tmp);
	if (fd < 0) {
		msg("%s: %s", tmp, strerror(errno));
		return -1;
	}
	while (done < len) {
		ssize_t n = write(fd, data + done, len - done);

		if (n < 0 && errno == EINTR)
			continue;
		if (n <= 0)
			goto fail;
		done += (size_t)n;
	}
	if (fchmod(fd, 0644) || fsync(fd))
		goto fail;
	if (close(fd)) {
		fd = -1;
		goto fail;
	}
	fd = -1;
	if (rename(tmp, dst))
		goto fail;
	return 0;
fail:
	msg("writing %s: %s", dst, strerror(errno ? errno : EIO));
	if (fd >= 0)
		close(fd);
	unlink(tmp);
	return -1;
}

/* the file already there with the right content? */
static int present(const char *dir, const char *name, const char *sha)
{
	char p[4200], got[65];
	struct stat st;
	uint8_t *b;
	int fd, ok = 0;

	snprintf(p, sizeof(p), "%s/%s", dir, name);
	fd = open(p, O_RDONLY);
	if (fd < 0)
		return 0;
	if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_size > 0 && st.st_size <= MAX_FILE &&
	    (b = malloc((size_t)st.st_size))) {
		if (!pread_full(fd, b, (size_t)st.st_size, 0)) {
			sha256_hex(b, (size_t)st.st_size, got);
			ok = !strcmp(got, sha);
		}
		free(b);
	}
	close(fd);
	return ok;
}

/* ------------------------------------------------------------------ */

/* /dev/mtdNro of the mtd partition called name, or NULL */
static char *mtd_ro(const char *name)
{
	char line[256], q[80];
	FILE *f = fopen("/proc/mtd", "r");
	char *r = NULL;
	int n;

	if (!f)
		return NULL;
	snprintf(q, sizeof(q), "\"%s\"", name);
	while (!r && fgets(line, sizeof(line), f)) {
		line[strcspn(line, "\n")] = '\0';
		if (sscanf(line, "mtd%d:", &n) == 1 && strlen(line) >= strlen(q) &&
		    !strcmp(line + strlen(line) - strlen(q), q) && asprintf(&r, "/dev/mtd%dro", n) < 0)
			r = NULL;
	}
	fclose(f);
	return r;
}

/* 0 both found and verified (data[] filled), else an exit status */
static int extract(const char *image, uint8_t *data[NWANT], size_t len[NWANT])
{
	struct sqfs fs;
	struct inode ino;
	uint64_t devsize;
	off_t end;
	size_t i;
	int r, ret = E_NOTFOUND;

	cur_image = image;
	memset(&fs, 0, sizeof(fs));
	fs.fd = open(image, O_RDONLY | O_CLOEXEC);
	if (fs.fd < 0) {
		msg("%s: %s", image, strerror(errno));
		return E_IO;
	}
	end = lseek(fs.fd, 0, SEEK_END);
	if (end <= 0) {
		msg("%s: cannot get its size", image);
		close(fs.fd);
		return E_IO;
	}
	devsize = (uint64_t)end;

	r = find_super(&fs, devsize);
	if (r <= 0) {
		if (r == 0)
			msg("%s: no squashfs with LZMA compression (the stock firmware) in it", image);
		close(fs.fd);
		return r < 0 ? E_IO : E_NOTFOUND;
	}
	printf("%s: stock squashfs at %#llx, %llu bytes, block size %u\n", image,
	       (unsigned long long)fs.base, (unsigned long long)fs.used, fs.block_size);

	fs.blk = malloc(fs.block_size);
	fs.frag = malloc(fs.block_size);
	if (!fs.blk || !fs.frag) {
		msg("out of memory");
		ret = E_IO;
		goto out;
	}

	for (i = 0; i < NWANT; i++) {
		char got[65];

		r = lookup(&fs, WANT[i].path, &ino);
		if (r < 0) {
			ret = E_IO;
			goto out;
		}
		if (r == 0 || ino.type != 2) {
			msg("%s: /%s is not in this firmware", image, WANT[i].path);
			ret = E_NOTFOUND;
			goto out;
		}
		data[i] = read_file(&fs, &ino);
		if (!data[i]) {
			ret = E_IO;
			goto out;
		}
		len[i] = (size_t)ino.size;
		sha256_hex(data[i], len[i], got);
		if (strcmp(got, WANT[i].sha256)) {
			msg("%s: /%s has SHA-256 %s, expected %s (a different stock version)",
			    image, WANT[i].path, got, WANT[i].sha256);
			ret = E_HASH;
			goto out;
		}
		printf("%s: /%s, %zu bytes, SHA-256 matches\n", image, WANT[i].path, len[i]);
	}
	ret = E_OK;
out:
	if (ret != E_OK)
		for (i = 0; i < NWANT; i++) {
			free(data[i]);
			data[i] = NULL;
		}
	free(fs.blk);
	free(fs.frag);
	close(fs.fd);
	return ret;
}

/* the same from a directory with both files */
static int from_dir(const char *dir, uint8_t *data[NWANT], size_t len[NWANT])
{
	size_t i;

	for (i = 0; i < NWANT; i++) {
		char p[4200];
		struct stat st;
		int fd, ok;

		if (!present(dir, WANT[i].name, WANT[i].sha256)) {
			msg("%s: no %s with the expected SHA-256", dir, WANT[i].name);
			return E_NOTFOUND;
		}
		snprintf(p, sizeof(p), "%s/%s", dir, WANT[i].name);
		fd = open(p, O_RDONLY | O_CLOEXEC);
		ok = fd >= 0 && !fstat(fd, &st) && (data[i] = malloc((size_t)st.st_size)) &&
		     !pread_full(fd, data[i], (size_t)st.st_size, 0);
		if (fd >= 0)
			close(fd);
		if (!ok) {
			msg("%s: %s", p, strerror(errno));
			return E_IO;
		}
		len[i] = (size_t)st.st_size;
	}
	return E_OK;
}

static void usage(void)
{
	fprintf(stderr,
		"Usage: g2425g-dxs-extract [-n] [-o OUTDIR] [-s DIR | IMAGE...]\n"
		"Copies DXS_FW.bin and DXS_BBD_IBB12.bin out of the stock firmware's\n"
		"squashfs (read-only) into OUTDIR (default " DEFAULT_OUT "),\n"
		"only if their SHA-256 matches the stock G-2425G-A copies.\n"
		"IMAGE defaults to the mtd partitions \"linux\" and \"image1\".\n"
		"  -n  check only, write nothing\n"
		"  -s  take the files from DIR, with the same check\n");
}

int main(int argc, char **argv)
{
	const char *out = DEFAULT_OUT, *src = NULL;
	char *def[2];
	char **images;
	uint8_t *data[NWANT] = { NULL };
	size_t len[NWANT] = { 0 }, i;
	int nimages, check = 0, c, ret = E_NOTFOUND, k;

	while ((c = getopt(argc, argv, "no:s:h")) != -1) {
		switch (c) {
		case 'n': check = 1; break;
		case 'o': out = optarg; break;
		case 's': src = optarg; break;
		default: usage(); return c == 'h' ? 0 : E_IO;
		}
	}

	if (src) {
		if (optind < argc) {
			usage();
			return E_IO;
		}
		ret = from_dir(src, data, len);
		if (ret != E_OK)
			return ret;
		goto found;
	}
	if (optind < argc) {
		images = argv + optind;
		nimages = argc - optind;
	} else {
		nimages = 0;
		if ((def[nimages] = mtd_ro("linux")))
			nimages++;
		if ((def[nimages] = mtd_ro("image1")))
			nimages++;
		images = def;
		if (!nimages) {
			msg("no mtd partition \"linux\" or \"image1\" in /proc/mtd; name the image");
			return E_NOTFOUND;
		}
	}

	/* the first image that has both files wins; otherwise report the
	 * most telling failure (a hash mismatch or I/O error over "not
	 * found" in a later, non-stock image) */
	for (k = 0; k < nimages; k++) {
		int r = extract(images[k], data, len);

		if (r == E_OK) {
			ret = E_OK;
			break;
		}
		if (k == 0 || ret == E_NOTFOUND)
			ret = r;
	}
	if (ret != E_OK)
		return ret;

found:
	if (check) {
		printf("check only: nothing written\n");
		goto done;
	}
	if (mkdirs(out)) {
		msg("%s: %s", out, strerror(errno));
		ret = E_IO;
		goto done;
	}
	for (i = 0; i < NWANT; i++) {
		if (present(out, WANT[i].name, WANT[i].sha256)) {
			printf("%s/%s: already present\n", out, WANT[i].name);
			continue;
		}
		if (write_atomic(out, WANT[i].name, data[i], len[i])) {
			ret = E_IO;
			goto done;
		}
		printf("%s/%s: written\n", out, WANT[i].name);
	}
	/* the renames themselves */
	if ((c = open(out, O_RDONLY | O_DIRECTORY)) >= 0) {
		fsync(c);
		close(c);
	}
done:
	for (i = 0; i < NWANT; i++)
		free(data[i]);
	return ret;
}
