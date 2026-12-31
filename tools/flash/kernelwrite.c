/*
 * kernelwrite - sysupgrade helper, run on OpenWrt itself (slot B):
 * write a new OpenWrt kernel into the kernel region of the G-2425G "image1"
 * slot, leaving the UBI behind it alone.
 *
 *   kernelwrite <openwrt-hdr2-kernel> [--write]
 *               [--proc-mtd FILE --dev-dir DIR]   (test/file mode only)
 *               [--test-inject-corrupt]           (file mode only)
 *               [--fake-bad-block OFFSET]...      (file mode only)
 *
 * The slot is laid out as  HDR2 header | LZMA kernel | stock bootram trailer,
 * 0xFF up to 7 MiB, then OpenWrt's UBI.  The bootbase reads only the first
 * total_len bytes; the bootram trailer is Nokia code, so it is not shipped in
 * the OpenWrt image but copied here from stock slot A ("linux", never
 * written), exactly as tools/add-bootram.py does on the PC.
 *
 * Validates the new kernel (HDR2, CRC, the stock bootram's size and LZMA
 * rules) and slot A (HDR2, CRC, LZMA trailer), checks that image1 still holds
 * UBI at 7 MiB and has no bad block in [0, 7 MiB), then erases and writes
 * only that range and reads all of it back.  Default is a dry run.
 */
#define _GNU_SOURCE
#include "common.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

/* the HDR2 constants: common.h */
#define HL          HDR2_LEN
#define LOAD_ADDR   HDR2_LOAD_ADDR
#define BOOTRAM     HDR2_BOOTRAM

static void usage(void)
{
	fprintf(stderr,
		"usage: kernelwrite <openwrt-hdr2-kernel> [--write]\n"
		"  test/file mode: --proc-mtd FILE --dev-dir DIR [--test-inject-corrupt]\n"
		"                  [--fake-bad-block OFFSET]...\n");
}

static uint32_t jamcrc(const uint8_t *b, size_t n)
{
	return ~crc32_update(0, b, n);
}

static int find(const struct procmtd *pm, const char *name, uint32_t size,
		const struct procmtd_ent **out)
{
	int cnt;
	const struct procmtd_ent *e = procmtd_by_name(pm, name, &cnt);

	if (!e || e->size != size || e->erasesize != ERASE_BLK) {
		fprintf(stderr, "refuse: need exactly one \"%s\" of size 0x%x / "
			"erasesize 0x%x (found %d%s)\n", name, size, ERASE_BLK, cnt,
			e ? ", wrong geometry" : "");
		return -1;
	}
	*out = e;
	return 0;
}

/* New OpenWrt kernel as built by the tclinux-hdr2 recipe: no rootfs, no trailer. */
static int check_new(const uint8_t *k, size_t n)
{
	uint32_t total, klen, blen, props;
	uint64_t usize;

	if (n < HL + 13 || memcmp(k, "HDR2", 4) || le32(k + 4) != HL) {
		fprintf(stderr, "refuse: kernel is not a 0x118-byte-header HDR2 image\n");
		return -1;
	}
	total = le32(k + 8); klen = le32(k + 0x50);
	if (total != n || klen != total - HL) {
		fprintf(stderr, "refuse: kernel total_len 0x%x / kernel_len 0x%x do "
			"not match the file (0x%zx)\n", total, klen, n);
		return -1;
	}
	if (le32(k + 0x54) || le32(k + 0x9c)) {
		fprintf(stderr, "refuse: kernel already has rootfs/trailer lengths "
			"(0x%x/0x%x)\n", le32(k + 0x54), le32(k + 0x9c));
		return -1;
	}
	if (le32(k + 0x7c) != LOAD_ADDR) {
		fprintf(stderr, "refuse: load address 0x%x != 0x%x\n", le32(k + 0x7c),
			LOAD_ADDR);
		return -1;
	}
	if (jamcrc(k + HL, klen) != le32(k + 0xc)) {
		fprintf(stderr, "refuse: kernel CRC mismatch (file damaged?)\n");
		return -1;
	}
	if (klen > HDR2_MAX_KERNEL) {
		fprintf(stderr, "refuse: kernel_len 0x%x > 0x%x; the stock bootram "
			"would overwrite itself\n", klen, HDR2_MAX_KERNEL);
		return -1;
	}
	blen = (klen + 0x10118) & ~0xffffu;
	props = k[HL];
	usize = 0;
	for (int i = 7; i >= 0; i--)
		usize = usize << 8 | k[HL + 5 + i];
	if (props >= 225 || props % 9 + (props / 9) % 5 > 3) {
		fprintf(stderr, "refuse: LZMA props 0x%x; the bootram needs lc+lp <= 3\n",
			props);
		return -1;
	}
	if ((uint64_t)LOAD_ADDR + 5ull * blen + 0x10000 > BOOTRAM ||
	    usize > 5ull * blen - 276) {
		fprintf(stderr, "refuse: unpacked size 0x%llx does not fit the stock "
			"bootram's limits\n", (unsigned long long)usize);
		return -1;
	}
	return 0;
}

/* Read slot A's HDR2 image, prove its CRC and return its bootram trailer. */
static uint8_t *stock_trailer(struct part *a, uint32_t *tlen_out)
{
	uint8_t h[HL], *buf = NULL, *tr = NULL;
	uint32_t total, klen, rlen, tlen, toff, crc = 0;

	if (part_read(a, 0, h, HL) < 0)
		return NULL;
	total = le32(h + 8); klen = le32(h + 0x50);
	rlen = le32(h + 0x54); tlen = le32(h + 0x9c);
	toff = HL + klen + rlen;
	if (memcmp(h, "HDR2", 4) || le32(h + 4) != HL || le32(h + 0x7c) != LOAD_ADDR ||
	    total > a->size || (uint64_t)HL + klen + rlen + tlen != total ||
	    tlen < 0x1000 || tlen > 0x100000) {
		fprintf(stderr, "refuse: slot A (%s) has no usable HDR2 header\n",
			a->name);
		return NULL;
	}
	buf = malloc(ERASE_BLK);
	tr = malloc(tlen);
	if (!buf || !tr)
		goto bad;
	for (uint32_t off = HL; off < total; ) {
		uint32_t n = total - off < ERASE_BLK ? total - off : ERASE_BLK;
		if (part_read(a, off, buf, n) < 0)
			goto bad;
		crc = crc32_update(crc, buf, n);
		/* collect the trailer while streaming */
		for (uint32_t i = 0; i < n; i++)
			if (off + i >= toff)
				tr[off + i - toff] = buf[i];
		off += n;
	}
	if (~crc != le32(h + 0xc)) {
		fprintf(stderr, "refuse: slot A CRC mismatch; not taking its bootram\n");
		goto bad;
	}
	if (tr[0] != 0x5d) {
		fprintf(stderr, "refuse: slot A trailer is not LZMA\n");
		goto bad;
	}
	printf("slot A: HDR2 version ");
	print_cstr(h + 0x10, 32);
	printf(" CRC OK, bootram trailer 0x%x bytes @0x%x\n", tlen, toff);
	free(buf);
	*tlen_out = tlen;
	return tr;
bad:
	free(buf);
	free(tr);
	return NULL;
}

int main(int argc, char **argv)
{
	const char *kpath = NULL, *proc_mtd = NULL, *dev_dir = NULL;
	int do_write = 0, inject = 0, nfake = 0, file_mode, rc = EX_REFUSE;
	uint64_t fake_bad[MAX_FAKE_BAD];
	struct procmtd pm;
	const struct procmtd_ent *ea, *eb, *eu;
	struct part pa = { .fd = -1 }, pb = { .fd = -1 };
	uint8_t *k = NULL, *tr = NULL, *img = NULL, *rb = NULL;
	uint32_t tlen = 0, total, ws, slot;
	int m415;
	char path[300], hx[65];
	struct stat st;
	int fd;

	setvbuf(stdout, NULL, _IOLBF, 0);
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--write"))
			do_write = 1;
		else if (!strcmp(argv[i], "--proc-mtd") && i + 1 < argc)
			proc_mtd = argv[++i];
		else if (!strcmp(argv[i], "--dev-dir") && i + 1 < argc)
			dev_dir = argv[++i];
		else if (!strcmp(argv[i], "--test-inject-corrupt"))
			inject = 1;
		else if (!strcmp(argv[i], "--fake-bad-block") && i + 1 < argc) {
			if (nfake >= MAX_FAKE_BAD || parse_u64(argv[++i], &fake_bad[nfake])) {
				usage();
				return EX_USAGE;
			}
			nfake++;
		}
		else if (argv[i][0] == '-' || kpath) {
			usage();
			return EX_USAGE;
		} else
			kpath = argv[i];
	}
	if (!kpath || !!proc_mtd != !!dev_dir) {
		usage();
		return EX_USAGE;
	}
	file_mode = proc_mtd != NULL;
	if ((inject || nfake) && !file_mode) {
		fprintf(stderr, "refuse: test hooks require file mode\n");
		return EX_USAGE;
	}

	/* 1. the new kernel */
	fd = open(kpath, O_RDONLY | O_CLOEXEC);
	if (fd < 0 || fstat(fd, &st) < 0 || !S_ISREG(st.st_mode) ||
	    st.st_size > HL + HDR2_MAX_KERNEL + 1 || st.st_size < HL) {
		fprintf(stderr, "refuse: %s is not a regular file of plausible size\n",
			kpath);
		if (fd >= 0)
			close(fd);
		return EX_REFUSE;
	}
	k = malloc(st.st_size);
	if (!k || read_full_fd(fd, 0, k, st.st_size) < 0) {
		close(fd);
		goto out;
	}
	close(fd);
	if (check_new(k, st.st_size) < 0)
		goto out;
	printf("new kernel: version ");
	print_cstr(k + 0x10, 32);
	printf(" kernel_len 0x%x CRC OK\n", le32(k + 0x50));

	/* 2. partitions */
	if (procmtd_load(proc_mtd ? proc_mtd : "/proc/mtd", &pm) < 0)
		goto out;
	m415 = procmtd_openwrt_415m(&pm);	/* issue #72 */
	slot = m415 ? SLOT_SIZE_415M : SLOT_SIZE;
	if (find(&pm, "linux", slot, &ea) < 0 ||
	    find(&pm, "image1", slot, &eb) < 0 ||
	    find(&pm, "ubi", slot - UBI_OFF, &eu) < 0 ||
	    mark_check(k + 0x10, m415) < 0)
		goto out;
	snprintf(path, sizeof(path), "%s/mtd%d", dev_dir ? dev_dir : "/dev", ea->idx);
	if (part_open(&pa, path, ea, file_mode, 0) < 0)
		goto out;
	snprintf(path, sizeof(path), "%s/mtd%d", dev_dir ? dev_dir : "/dev", eb->idx);
	if (part_open(&pb, path, eb, file_mode, do_write) < 0)
		goto out;
	pb.inject_corrupt = inject;
	memcpy(pb.fake_bad, fake_bad, sizeof(fake_bad));
	pb.nfake_bad = nfake;
	ws = pb.writesize;

	/* 3. compose: new header + kernel + stock trailer */
	tr = stock_trailer(&pa, &tlen);
	if (!tr)
		goto out;
	total = st.st_size + tlen;
	if (total > UBI_OFF - ERASE_BLK) {
		fprintf(stderr, "refuse: composed kernel 0x%x does not fit below the "
			"UBI at 0x%x\n", total, UBI_OFF);
		goto out;
	}
	img = malloc(UBI_OFF);
	rb = malloc(ERASE_BLK);
	if (!img || !rb)
		goto out;
	memset(img, 0xff, UBI_OFF);
	memcpy(img, k, st.st_size);
	memcpy(img + st.st_size, tr, tlen);
	put_le32(img + 8, total);
	put_le32(img + 0x9c, tlen);
	put_le32(img + 0xc, jamcrc(img + HL, total - HL));
	sha256_buf_hex(img, total, hx);
	printf("composed: total_len 0x%x trailer_len 0x%x crc 0x%08x sha256 %s\n",
	       total, tlen, le32(img + 0xc), hx);

	/* 4. target: our layout (UBI at 7 MiB), no bad block in the kernel region */
	if (part_read(&pb, UBI_OFF, rb, 4) < 0)
		goto out;
	if (memcmp(rb, "UBI#", 4)) {
		fprintf(stderr, "refuse: image1 has no UBI at 0x%x; this slot is not "
			"in the OpenWrt layout (write it with slotwrite --ubi-at)\n",
			UBI_OFF);
		goto out;
	}
	for (uint32_t off = 0; off < UBI_OFF; off += ERASE_BLK) {
		int r = part_is_bad(&pb, off);
		if (r) {
			fprintf(stderr, "refuse: %s at image1+0x%x; the loader reads "
				"linearly\n", r > 0 ? "bad block" : "bad-block query failed",
				off);
			goto out;
		}
	}
	printf("plan: erase and write image1 [0x0, 0x%x) (%u blocks), leave the "
	       "UBI at 0x%x untouched, read back and verify\n", UBI_OFF,
	       UBI_OFF / ERASE_BLK, UBI_OFF);
	if (!do_write) {
		printf("DRY RUN: flash not modified. Re-run with --write.\n");
		rc = EX_OK;
		goto out;
	}

	/* 5. write: from here on a failure means the kernel region is damaged */
	signal(SIGHUP, SIG_IGN);
	signal(SIGINT, SIG_IGN);
	signal(SIGTERM, SIG_IGN);
	signal(SIGPIPE, SIG_IGN);
	rc = EX_FLASH;
	for (uint32_t off = 0; off < UBI_OFF; off += ERASE_BLK) {
		uint32_t n = off < total ? (total - off < ERASE_BLK ? total - off : ERASE_BLK) : 0;
		if (part_erase(&pb, off) < 0)
			goto out;
		n = (n + ws - 1) / ws * ws;
		if (n && part_write(&pb, off, img + off, n) < 0)
			goto out;
	}
	for (uint32_t off = 0; off < UBI_OFF; off += ERASE_BLK) {
		if (part_read(&pb, off, rb, ERASE_BLK) < 0)
			goto out;
		if (memcmp(rb, img + off, ERASE_BLK)) {
			uint32_t i = 0;
			while (rb[i] == img[off + i])
				i++;
			fprintf(stderr, "VERIFY FAILED at image1+0x%x\n", off + i);
			goto out;
		}
	}
	if (part_read(&pb, UBI_OFF, rb, 4) < 0 || memcmp(rb, "UBI#", 4)) {
		fprintf(stderr, "VERIFY FAILED: UBI header at 0x%x changed\n", UBI_OFF);
		goto out;
	}
	printf("DONE: kernel region written and verified\n");
	rc = EX_OK;
out:
	if (pa.fd >= 0)
		part_close(&pa);
	if (pb.fd >= 0)
		part_close(&pb);
	free(k); free(tr); free(img); free(rb);
	return rc;
}
