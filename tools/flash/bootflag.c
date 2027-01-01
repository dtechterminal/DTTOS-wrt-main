/*
 * bootflag - inspect / change the G-2425G boot-slot flag record.
 *
 *   bootflag show
 *   bootflag state                                   (key=value, for scripts)
 *   bootflag oneshot-slot1 [--write --save-dir DIR]
 *   bootflag restore <saved-block-file> [--write]
 *   bootflag commit-slot1 [--write --save-dir DIR]   (from a running slot B)
 *   bootflag commit-slot0 [--write --save-dir DIR]   (back to stock, slot A)
 *   bootflag clear-fail-count [--write]              (after a healthy boot)
 *   bootflag trial-slot1 [--write --save-dir DIR]    (committed B -> boot B once,
 *                                                     then stock unless re-committed)
 *   bootflag trial-other [--write --save-dir DIR]    (the running slot is the
 *                                                     default -> boot the other
 *                                                     slot once, then this one
 *                                                     again unless committed)
 *   bootflag repair-slot0 [--write --save-dir DIR]   (an erased record -> slot A)
 *   bootflag mark-slot0-valid [--write --save-dir DIR] (w2 image0_is_valid 0 -> 1,
 *                                                     after proving slot A holds a
 *                                                     complete image)
 *
 *   test/file mode: --proc-mtd FILE --dev-dir DIR [--test-inject-corrupt NAME]
 *                   [--test-cut N]
 *
 * trial-other is the update into the other slot: the default stays the slot
 * that runs, and only next_active changes. The other slot has to hold a whole
 * image, and in slot A one that finds its own slot (common.h MARK_AB).
 *
 * repair-slot0: a power cut in the middle of a write can leave the record
 * erased. The bootloader takes that for slot A and writes its words back as
 * 0xffffffff with a count of starts, so no command above accepts it. Slot A
 * therefore runs, and becomes the default. Slot A has to hold an OpenWrt for
 * both slots: the stock firmware repairs its own record.
 *
 * "state" prints the flag record as stable key=value lines, one per line:
 *   commit= next_active= image0_is_valid= image1_is_valid= boot_fail_num=
 *   active= (decimal, from the "flag" copy, which the bootloader reads) and
 *   records_match=1|0 (flagback's 0x00-0x7b equal to flag's).
 * Mismatched copies are not an error for state/show (exit 0, values from
 * "flag", records_match=0); every write command refuses them instead.
 * Scripts read it through /lib/g2425g/bootflag.sh. "show" is for humans and
 * its format is not an interface.
 *
 * Operates only on the partitions named exactly "flag" and "flagback".
 * Default is a dry run; flash is only modified with --write.
 *
 * Record (first 0x7c bytes of each partition, little-endian):
 *   0x00 w0 commit        0x04 w1 next_active   0x08 w2 image0_is_valid
 *   0x0c w3 image1_is_valid 0x10 w4 boot_fail_num 0x14 w5 active
 *   0x18 ver0[16]  0x28 ver1[16]  0x38 word  0x3c bootbase stamp .. 0x7b
 *
 * Issue #67: some G-2425G-A units (14 flash partitions, no "data") have a
 * bootbase that reads and writes only the first 24 bytes (0x18-0x7b stay
 * erased) and hold w2/w3 as VALID_BE (0x01000000, bytes 00 00 00 01), which
 * this tool reads as "valid" (0 is "not valid" in both encodings). w0, w1,
 * w4 and w5 are plain 0/1 and counts on those units too. show adds two
 * "format:" lines for such a record (only then: for every other record the
 * output is unchanged). The write commands work on it as on any record:
 * each validity word is kept exactly as read, and a word a command has to
 * set takes the encoding the other one uses, so the record never mixes the
 * two. A record whose w2 and w3 are both set but in different encodings
 * (1 and VALID_BE) is not written by any command (exit 1, after the
 * preview): no known bootbase writes one.
 *
 * Issue #72: on the G-2425G-A flash layout with 41.5 MiB slots and no
 * image_oflt (procmtd_layout_415m(), common.h) the slot checks expect
 * slots of SLOT_SIZE_415M, show adds one "layout:" line, and every write
 * command checks its preconditions and prints the record it would write,
 * then refuses, dry run included (exit 1), unless --415m is given: the
 * installer passes it when it carries the image for that layout. OpenWrt's
 * own table on it (procmtd_openwrt_415m()) needs no option. On every other
 * layout nothing changes, and --415m is refused.
 */
#define _GNU_SOURCE
#include "common.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define PART_SIZE  0x40000u
#define BLK        0x20000u
#define REC        0x7cu
#define REC24      0x18u          /* what the #67 bootbase reads and writes */
#define VALID_BE   0x01000000u    /* "valid" as #67 units store w2/w3 */

/* the issue #72 layout (set once in main): slots of SLOT_SIZE_415M */
static int lay415;
static int may415;	/* and writing on it is allowed */

static const char *wname[6] = {
	"commit", "next_active", "image0_is_valid", "image1_is_valid",
	"boot_fail_num", "active",
};

/* w2/w3: 0 (not valid), 1 or VALID_BE (valid); anything else is unknown */
static int vset(uint32_t v)
{
	return v == 1 || v == VALID_BE;
}

static int vknown(uint32_t v)
{
	return v <= 1 || v == VALID_BE;
}

/* the value that sets a clear validity word: the other word's encoding */
static uint32_t vset_like(uint32_t other)
{
	return other == VALID_BE ? VALID_BE : 1;
}

/* a record in the #67 format (either validity word holds VALID_BE) */
static int rec_be(const uint8_t *r)
{
	return le32(r + 0x08) == VALID_BE || le32(r + 0x0c) == VALID_BE;
}

/* both validity words set, in different encodings (1 and VALID_BE) */
static int rec_mixed(const uint8_t *r)
{
	uint32_t w2 = le32(r + 0x08), w3 = le32(r + 0x0c);

	return vset(w2) && vset(w3) && w2 != w3;
}

/* w0..w3 range check of the write commands: w0/w1 0 or 1, w2/w3 vknown() */
static int word_known(int i, uint32_t v)
{
	return i < 2 ? v <= 1 : vknown(v);
}

static void usage(void)
{
	fprintf(stderr,
		"usage: bootflag show|state\n"
		"       bootflag oneshot-slot1 [--write --save-dir DIR]\n"
		"       bootflag restore <saved-block-file> [--write]\n"
		"       bootflag commit-slot1|commit-slot0 [--write --save-dir DIR]\n"
		"       bootflag clear-fail-count [--write]\n"
		"       bootflag trial-slot1 [--write --save-dir DIR]\n"
		"       bootflag mark-slot0-valid [--write --save-dir DIR]\n"
		"       bootflag trial-other|repair-slot0 [--write --save-dir DIR]\n"
		"  test/file mode: --proc-mtd FILE --dev-dir DIR "
		"[--test-inject-corrupt flag|flagback] [--test-cut N]\n");
}

static void print_record(const char *label, const struct part *p,
			 const uint8_t *r)
{
	char hx[65];

	if (p)
		printf("%s (mtd%d %s):\n", label, p->idx, p->path);
	else
		printf("%s:\n", label);
	for (int i = 0; i < 6; i++)
		printf("  w%d %-16s = %u (0x%08x)\n", i, wname[i], le32(r + 4 * i),
		       le32(r + 4 * i));
	printf("  ver0  @0x18          = "); print_cstr(r + 0x18, 16); putchar('\n');
	printf("  ver1  @0x28          = "); print_cstr(r + 0x28, 16); putchar('\n');
	printf("  word  @0x38          = 0x%08x\n", le32(r + 0x38));
	printf("  stamp @0x3c          = "); print_cstr(r + 0x3c, REC - 0x3c);
	putchar('\n');
	sha256_buf_hex(r, REC, hx);
	printf("  record sha256        = %s\n", hx);
}

static int lookup(const struct procmtd *pm, const char *name,
		  const struct procmtd_ent **out)
{
	int cnt;
	const struct procmtd_ent *e = procmtd_by_name(pm, name, &cnt);

	if (!e) {
		fprintf(stderr, "refuse: %d partitions named \"%s\" (need exactly 1)\n",
			cnt, name);
		return -1;
	}
	if (e->size != PART_SIZE || e->erasesize != BLK) {
		fprintf(stderr, "refuse: \"%s\" (mtd%d) size/erasesize 0x%x/0x%x, "
			"expected 0x%x/0x%x\n", name, e->idx, e->size, e->erasesize,
			PART_SIZE, BLK);
		return -1;
	}
	*out = e;
	return 0;
}

/*
 * Before pointing the loader at a slot (or marking it valid), prove the
 * partition holds a complete HDR2 image: magic, 0x118 header, sane lengths,
 * load address, JAMCRC over [0x118, total_len), the bootram kernel limit
 * and the LZMA bootram trailer.  Read-only.
 */
/* HDR2_LEN, HDR2_LOAD_ADDR: common.h */
static int found_ab;	/* the image last checked is one for both slots */

static int check_slot_image(const struct procmtd *pm, const char *dev_dir,
			    int file_mode, const char *name, const char *slot)
{
	const struct procmtd_ent *e;
	struct part p;
	char path[300];
	uint8_t h[HDR2_LEN], *buf = NULL;
	uint32_t total, klen, rlen, tlen, crc = 0;
	uint32_t ssize = lay415 ? SLOT_SIZE_415M : SLOT_SIZE;
	int cnt, rc = -1;

	e = procmtd_by_name(pm, name, &cnt);
	if (!e || e->size != ssize) {
		fprintf(stderr, "refuse: need exactly one \"%s\" of size 0x%x "
			"(found %d)\n", name, ssize, cnt);
		return -1;
	}
	snprintf(path, sizeof(path), "%s/mtd%d", dev_dir ? dev_dir : "/dev", e->idx);
	if (part_open(&p, path, e, file_mode, 0) < 0)
		return -1;
	if (part_read(&p, 0, h, HDR2_LEN) < 0)
		goto out;
	total = le32(h + 8); klen = le32(h + 0x50);
	rlen = le32(h + 0x54); tlen = le32(h + 0x9c);
	if (memcmp(h, "HDR2", 4) || le32(h + 4) != HDR2_LEN ||
	    le32(h + 0x7c) != HDR2_LOAD_ADDR || klen == 0 ||
	    total > p.size || total <= HDR2_LEN ||
	    (uint64_t)HDR2_LEN + klen + rlen + tlen != total) {
		fprintf(stderr, "refuse: %s (mtd%d) has no valid HDR2 header; %s\n",
			name, e->idx, !strcmp(slot, "slot B") ?
			"write slot B with slotwrite first" : "it holds no complete image");
		goto out;
	}
	buf = malloc(1u << 16);
	if (!buf)
		goto out;
	for (uint32_t off = HDR2_LEN; off < total; ) {
		uint32_t n = total - off < (1u << 16) ? total - off : (1u << 16);
		if (part_read(&p, off, buf, n) < 0)
			goto out;
		crc = crc32_update(crc, buf, n);
		off += n;
	}
	crc = ~crc;   /* JAMCRC */
	if (crc != le32(h + 0xc)) {
		fprintf(stderr, "refuse: %s (mtd%d) CRC 0x%08x != header 0x%08x; "
			"%s is incomplete or corrupt\n", name, e->idx, crc, le32(h + 0xc), slot);
		goto out;
	}
	if (klen > HDR2_MAX_KERNEL) {
		fprintf(stderr, "refuse: %s (mtd%d) kernel_len 0x%x > 0x%x; the "
			"stock bootram would overwrite itself loading it\n",
			name, e->idx, klen, HDR2_MAX_KERNEL);
		goto out;
	}
	if (tlen < 0x1000 || tlen > 0x100000 ||
	    part_read(&p, HDR2_LEN + klen + rlen, buf, 1) < 0 || buf[0] != 0x5d) {
		fprintf(stderr, "refuse: %s (mtd%d) has no LZMA bootram trailer "
			"(trailer_len 0x%x); the bootbase would jump into garbage\n",
			name, e->idx, tlen);
		goto out;
	}
	printf("%s check: %s mtd%d HDR2 version ", slot, name, e->idx);
	print_cstr(h + 0x10, 32);
	printf(" total 0x%x crc 0x%08x OK\n", total, crc);
	found_ab = mark_ab(h + 0x10);
	rc = 0;
out:
	free(buf);
	part_close(&p);
	return rc;
}

static int check_slot1_image(const struct procmtd *pm, const char *dev_dir,
			     int file_mode)
{
	return check_slot_image(pm, dev_dir, file_mode, "image1", "slot B");
}

/*
 * Slot A is "linux" (mtd2) while the box runs from slot A or OpenWrt runs,
 * and "image0" while stock runs from slot B (stock then names slot B
 * "linux"): "image0" wins when present.
 */
static int check_slot0_image(const struct procmtd *pm, const char *dev_dir,
			     int file_mode)
{
	int cnt;

	return check_slot_image(pm, dev_dir, file_mode,
				procmtd_by_name(pm, "image0", &cnt) ? "image0" : "linux",
				"slot A");
}

/* Save one block to DIR/NAME.blk0.bin with O_EXCL; fsync file and dir. */
static int save_block(const char *dir, const char *name, const uint8_t *b)
{
	char path[512], hx[65];
	uint8_t *chk;
	int fd, dfd;

	snprintf(path, sizeof(path), "%s/%s.blk0.bin", dir, name);
	fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0400);
	if (fd < 0) {
		fprintf(stderr, "refuse: cannot create %s: %s (existing saves are "
			"never overwritten)\n", path, strerror(errno));
		return -1;
	}
	if (write_full_fd(fd, 0, b, BLK) < 0 || fsync(fd) < 0) {
		fprintf(stderr, "error: writing %s: %s\n", path, strerror(errno));
		close(fd);
		return -1;
	}
	close(fd);
	dfd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	if (dfd >= 0) {
		fsync(dfd);
		close(dfd);
	}
	/* read it back */
	chk = malloc(BLK);
	fd = open(path, O_RDONLY | O_CLOEXEC);
	if (!chk || fd < 0 || read_full_fd(fd, 0, chk, BLK) < 0 ||
	    memcmp(chk, b, BLK)) {
		fprintf(stderr, "error: saved copy %s does not read back\n", path);
		if (fd >= 0)
			close(fd);
		free(chk);
		return -1;
	}
	close(fd);
	free(chk);
	sha256_buf_hex(b, BLK, hx);
	printf("saved %s sha256 %s\n", path, hx);
	return 0;
}

/*
 * Erase block 0 of p and program `want` into it, then read back and compare.
 * `orig` is what block 0 held when we started; it is re-read first to make
 * sure nothing changed underneath us.
 */
static int rewrite_block0(struct part *p, const uint8_t *orig,
			  const uint8_t *want)
{
	uint8_t *rb = malloc(BLK);
	char hx[65];
	int rc = -1;

	if (!rb)
		return -1;
	if (part_read(p, 0, rb, BLK) < 0)
		goto out;
	if (memcmp(rb, orig, BLK)) {
		fprintf(stderr, "refuse: %s block 0 changed since it was read\n",
			p->name);
		goto out;
	}
	if (!memcmp(orig, want, BLK)) {
		printf("%s: already holds the intended block, not rewriting\n",
		       p->name);
		rc = 0;
		goto out;
	}
	if (part_erase(p, 0) < 0 || part_write(p, 0, want, BLK) < 0)
		goto out;
	if (part_read(p, 0, rb, BLK) < 0)
		goto out;
	if (memcmp(rb, want, BLK)) {
		size_t i = 0;
		while (rb[i] == want[i])
			i++;
		fprintf(stderr, "VERIFY FAILED on %s: first mismatch at 0x%zx\n",
			p->name, i);
		goto out;
	}
	sha256_buf_hex(rb, BLK, hx);
	printf("%s: block 0 written and verified, sha256 %s\n", p->name, hx);
	rc = 0;
out:
	free(rb);
	return rc;
}

int main(int argc, char **argv)
{
	const char *pos[2] = { 0 }, *proc_mtd = NULL, *dev_dir = NULL;
	const char *save_dir = NULL, *inject = NULL;
	uint64_t cut = 0;
	int npos = 0, do_write = 0, file_mode, rc = EX_FLASH;
	struct procmtd pm;
	const struct procmtd_ent *ef, *eb;
	struct part pf, pb;
	char path[300];
	uint8_t *bf = NULL, *bb = NULL, *nf = NULL, *nb = NULL;

	setvbuf(stdout, NULL, _IOLBF, 0);
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--write"))
			do_write = 1;
		else if (!strcmp(argv[i], "--proc-mtd") && i + 1 < argc)
			proc_mtd = argv[++i];
		else if (!strcmp(argv[i], "--dev-dir") && i + 1 < argc)
			dev_dir = argv[++i];
		else if (!strcmp(argv[i], "--415m"))
			may415 = 1;
		else if (!strcmp(argv[i], "--save-dir") && i + 1 < argc)
			save_dir = argv[++i];
		else if (!strcmp(argv[i], "--test-inject-corrupt") && i + 1 < argc)
			inject = argv[++i];
		else if (!strcmp(argv[i], "--test-cut") && i + 1 < argc &&
			 !parse_u64(argv[i + 1], &cut) && cut)
			i++;
		else if (argv[i][0] == '-' && argv[i][1] == '-') {
			usage();
			return EX_USAGE;
		} else if (npos < 2)
			pos[npos++] = argv[i];
		else {
			usage();
			return EX_USAGE;
		}
	}
	if (npos < 1) {
		usage();
		return EX_USAGE;
	}
	int cmd_show = !strcmp(pos[0], "show");
	int cmd_state = !strcmp(pos[0], "state");
	int cmd_one = !strcmp(pos[0], "oneshot-slot1");
	int cmd_rest = !strcmp(pos[0], "restore");
	int cmd_c1 = !strcmp(pos[0], "commit-slot1");
	int cmd_c0 = !strcmp(pos[0], "commit-slot0");
	int cmd_clr = !strcmp(pos[0], "clear-fail-count");
	int cmd_tr = !strcmp(pos[0], "trial-slot1");
	int cmd_v0 = !strcmp(pos[0], "mark-slot0-valid");
	int cmd_to = !strcmp(pos[0], "trial-other");
	int cmd_fix = !strcmp(pos[0], "repair-slot0");
	int needs_save = cmd_one || cmd_c1 || cmd_c0 || cmd_tr || cmd_v0 || cmd_to || cmd_fix;
	if ((!cmd_show && !cmd_state && !cmd_one && !cmd_rest && !cmd_c1 && !cmd_c0 && !cmd_clr &&
	     !cmd_tr && !cmd_v0 && !cmd_to && !cmd_fix) ||
	    (cmd_rest ? npos != 2 : npos != 1)) {
		usage();
		return EX_USAGE;
	}
	if (!!proc_mtd != !!dev_dir) {
		fprintf(stderr, "refuse: --proc-mtd and --dev-dir go together\n");
		return EX_USAGE;
	}
	file_mode = proc_mtd != NULL;
	part_cut = cut;
	if ((inject || cut) && !file_mode) {
		fprintf(stderr, "refuse: test hooks require file mode\n");
		return EX_USAGE;
	}
	if ((cmd_show || cmd_state) && do_write) {
		fprintf(stderr, "refuse: %s never writes\n", pos[0]);
		return EX_USAGE;
	}
	if (needs_save && do_write && !save_dir) {
		fprintf(stderr, "refuse: %s --write requires --save-dir\n", pos[0]);
		return EX_USAGE;
	}
	if (!needs_save && save_dir) {
		fprintf(stderr, "refuse: --save-dir is only for oneshot-slot1, "
			"trial-slot1, trial-other, commit-slot0/1, repair-slot0 and "
			"mark-slot0-valid\n");
		return EX_USAGE;
	}

	if (procmtd_load(proc_mtd ? proc_mtd : "/proc/mtd", &pm) < 0)
		return EX_REFUSE;
	if (lookup(&pm, "flag", &ef) < 0 || lookup(&pm, "flagback", &eb) < 0)
		return EX_REFUSE;
	lay415 = procmtd_layout_415m(&pm);
	if (may415 && !lay415) {
		fprintf(stderr, "refuse: --415m is only for the stock flash layout "
			"with 41.5 MiB slots (issue #72)\n");
		return EX_REFUSE;
	}
	if (procmtd_openwrt_415m(&pm))
		lay415 = may415 = 1;

	snprintf(path, sizeof(path), "%s/mtd%d", dev_dir ? dev_dir : "/dev", ef->idx);
	if (part_open(&pf, path, ef, file_mode, do_write) < 0)
		return EX_REFUSE;
	snprintf(path, sizeof(path), "%s/mtd%d", dev_dir ? dev_dir : "/dev", eb->idx);
	if (part_open(&pb, path, eb, file_mode, do_write) < 0) {
		part_close(&pf);
		return EX_REFUSE;
	}
	if (inject) {
		if (!strcmp(inject, "flag"))
			pf.inject_corrupt = 1;
		else if (!strcmp(inject, "flagback"))
			pb.inject_corrupt = 1;
		else {
			usage();
			rc = EX_USAGE;
			goto out;
		}
	}
	if (pf.erasesize != BLK || pb.erasesize != BLK) {
		fprintf(stderr, "refuse: erasesize != 0x%x\n", BLK);
		rc = EX_REFUSE;
		goto out;
	}
	{
		int r1 = part_is_bad(&pf, 0), r2 = part_is_bad(&pb, 0);
		if (r1 || r2) {
			fprintf(stderr, "refuse: block 0 of %s is bad or unreadable\n",
				r1 ? "flag" : "flagback");
			rc = EX_REFUSE;
			goto out;
		}
	}

	bf = malloc(BLK); bb = malloc(BLK); nf = malloc(BLK); nb = malloc(BLK);
	if (!bf || !bb || !nf || !nb)
		goto out;
	if (part_read(&pf, 0, bf, BLK) < 0 || part_read(&pb, 0, bb, BLK) < 0) {
		rc = EX_REFUSE;
		goto out;
	}

	int rec_same = !memcmp(bf, bb, REC);
	int blk_same = !memcmp(bf, bb, BLK);

	if (cmd_show) {
		print_record("flag", &pf, bf);
		print_record("flagback", &pb, bb);
		printf("records (0x00-0x7b): %s; full block 0: %s\n",
		       rec_same ? "MATCH" : "DIFFER", blk_same ? "MATCH" : "DIFFER");
		if (rec_be(bf) || rec_be(bb)) {
			printf("format: w2/w3 hold 0x%08x (bytes 00 00 00 01), read as "
			       "valid: the G-2425G-A flag format of issue #67. bootflag "
			       "writes it back in the same encoding.\n", VALID_BE);
			if (rec_mixed(bf) || rec_mixed(bb))
				printf("format: w2 and w3 are set in different encodings "
				       "(1 and 0x%08x); bootflag does not write such a "
				       "record.\n", VALID_BE);
			printf("format: bytes 0x%02x-0x%02x: flag %s, flagback %s\n",
			       REC24, REC - 1,
			       all_ff(bf + REC24, REC - REC24) ? "erased" : "in use",
			       all_ff(bb + REC24, REC - REC24) ? "erased" : "in use");
		}
		if (lay415)
			printf("layout: slots of 0x%x (41.5 MiB), no image_oflt: the "
			       "G-2425G-A flash layout of issue #72.%s\n",
			       SLOT_SIZE_415M, may415 ? "" :
			       " bootflag does not write on it yet.");
		rc = EX_OK;
		goto out;
	}
	if (cmd_state) {
		for (int i = 0; i < 6; i++)
			printf("%s=%u\n", wname[i], le32(bf + 4 * i));
		printf("records_match=%d\n", rec_same);
		rc = EX_OK;
		goto out;
	}

	if (cmd_one) {
		uint32_t w0 = le32(bf), w1 = le32(bf + 4), w2 = le32(bf + 8);
		uint32_t w3 = le32(bf + 0x0c), w3n = vset(w3) ? w3 : vset_like(w2);
		int ok = 1;

		print_record("flag (current)", &pf, bf);
		if (!rec_same) {
			fprintf(stderr, "precondition: flag and flagback records differ\n");
			ok = 0;
		}
		if (w0 != 0) {
			fprintf(stderr, "precondition: w0 commit = %u, need 0\n", w0);
			ok = 0;
		}
		if (w1 != 0) {
			fprintf(stderr, "precondition: w1 next_active = %u, need 0\n", w1);
			ok = 0;
		}
		if (!vset(w2)) {
			fprintf(stderr, "precondition: w2 image0_is_valid = %u, need 1\n", w2);
			ok = 0;
		}
		if (!ok) {
			fprintf(stderr, "refuse: preconditions not met, nothing changed\n");
			rc = EX_REFUSE;
			goto out;
		}
		if (check_slot1_image(&pm, dev_dir, file_mode) < 0) {
			fprintf(stderr, "refuse: slot B check failed, nothing changed\n");
			rc = EX_REFUSE;
			goto out;
		}
		memcpy(nf, bf, BLK);
		memcpy(nb, bb, BLK);
		put_le32(nf + 0x04, 1); put_le32(nf + 0x0c, w3n); put_le32(nf + 0x10, 0);
		put_le32(nb + 0x04, 1); put_le32(nb + 0x0c, w3n); put_le32(nb + 0x10, 0);
		printf("change: w1 next_active %u->1, w3 image1_is_valid %u->%u, "
		       "w4 boot_fail_num %u->0; all other bytes unchanged\n",
		       w1, w3, w3n, le32(bf + 0x10));
		print_record("new record", NULL, nf);
	} else if (cmd_tr) {
		/* Before sysupgrade rewrites slot B: the next boot tries B once
		 * and falls back to stock unless the new system commits itself. */
		int ok = 1;
		static const uint32_t want[6] = { 1, 1, 1, 1, ~0u, 1 };

		print_record("flag (current)", &pf, bf);
		if (!rec_same) {
			fprintf(stderr, "precondition: flag and flagback records differ\n");
			ok = 0;
		}
		for (int i = 0; i < 6; i++)
			if (want[i] != ~0u && (i == 2 || i == 3 ?
			    !vset(le32(bf + 4 * i)) : le32(bf + 4 * i) != want[i])) {
				fprintf(stderr, "precondition: w%d %s = %u, need %u (slot B "
					"committed and running, stock valid)\n", i, wname[i],
					le32(bf + 4 * i), want[i]);
				ok = 0;
			}
		if (le32(bf + 0x10) >= BOOT_FAIL_MAX) {
			fprintf(stderr, "precondition: w4 boot_fail_num = %u > 8\n",
				le32(bf + 0x10));
			ok = 0;
		}
		if (!ok) {
			fprintf(stderr, "refuse: preconditions not met, nothing changed\n");
			rc = EX_REFUSE;
			goto out;
		}
		memcpy(nf, bf, BLK);
		memcpy(nb, bb, BLK);
		put_le32(nf, 0); put_le32(nf + 0x10, 0);
		put_le32(nb, 0); put_le32(nb + 0x10, 0);
		printf("change: w0 commit 1->0, w4 boot_fail_num %u->0 (next_active "
		       "stays 1); all other bytes unchanged\n", le32(bf + 0x10));
		print_record("new record", NULL, nf);
	} else if (cmd_to) {
		uint32_t w[6], o;
		int ok = 1;

		for (int i = 0; i < 6; i++)
			w[i] = le32(bf + 4 * i);
		print_record("flag (current)", &pf, bf);
		if (!rec_same) {
			fprintf(stderr, "precondition: flag and flagback records differ\n");
			ok = 0;
		}
		for (int i = 0; i < 4; i++)
			if (!word_known(i, w[i])) {
				fprintf(stderr, "precondition: w%d %s = %u (expect 0/1)\n",
					i, wname[i], w[i]);
				ok = 0;
			}
		if (w[5] > 1 || w[0] != w[5] || w[1] != w[5]) {
			fprintf(stderr, "precondition: w0 commit = %u, w1 next_active = %u, "
				"w5 active = %u (the running slot has to be the default)\n",
				w[0], w[1], w[5]);
			ok = 0;
		}
		if (w[4] >= BOOT_FAIL_MAX) {
			fprintf(stderr, "precondition: w4 boot_fail_num = %u > 8\n", w[4]);
			ok = 0;
		}
		o = !w[5];
		if (ok && (o ? check_slot1_image(&pm, dev_dir, file_mode) :
			       check_slot0_image(&pm, dev_dir, file_mode)) < 0)
			ok = 0;
		if (ok && !o && !found_ab) {
			fprintf(stderr, "precondition: the image in slot A cannot run from "
				"there\n");
			ok = 0;
		}
		if (!ok) {
			fprintf(stderr, "refuse: preconditions not met, nothing changed\n");
			rc = EX_REFUSE;
			goto out;
		}
		memcpy(nf, bf, BLK);
		memcpy(nb, bb, BLK);
		{
			uint32_t v = vset(w[2 + o]) ? w[2 + o] : vset_like(w[3 - o]);
			uint8_t *b[2] = { nf, nb };

			for (int i = 0; i < 2; i++) {
				put_le32(b[i] + 0x04, o);
				put_le32(b[i] + 0x08 + 4 * o, v);
				put_le32(b[i] + 0x10, 0);
			}
			printf("change: w1 next_active %u->%u, w%u %s %u->%u, w4 "
			       "boot_fail_num %u->0 (commit stays %u); all other bytes "
			       "unchanged\n", w[1], o, 2 + o, wname[2 + o], w[2 + o], v,
			       w[4], w[0]);
		}
		print_record("new record", NULL, nf);
	} else if (cmd_fix) {
		uint32_t v, v1 = 0;
		int ok = 1, cnt;

		print_record("flag (current)", &pf, bf);
		for (int i = 0; i < 6; i++)
			if (i != 4 && le32(bf + 4 * i) != ~0u) {
				fprintf(stderr, "precondition: w%d %s = %u, the record is "
					"not an erased one\n", i, wname[i], le32(bf + 4 * i));
				ok = 0;
			}
		if (ok && check_slot0_image(&pm, dev_dir, file_mode) < 0)
			ok = 0;
		if (ok && !found_ab) {
			fprintf(stderr, "precondition: slot A holds no OpenWrt for both "
				"slots\n");
			ok = 0;
		}
		if (!ok) {
			fprintf(stderr, "refuse: preconditions not met, nothing changed\n");
			rc = EX_REFUSE;
			goto out;
		}
		/* units without "data" hold the other encoding (issue #67) */
		procmtd_by_name(&pm, "data", &cnt);
		v = cnt ? 1 : VALID_BE;
		if (check_slot1_image(&pm, dev_dir, file_mode) == 0)
			v1 = v;
		memset(nf, 0xff, BLK);
		put_le32(nf, 0); put_le32(nf + 4, 0);
		put_le32(nf + 8, v); put_le32(nf + 0xc, v1);
		put_le32(nf + 0x10, 0); put_le32(nf + 0x14, 0);
		memcpy(nb, nf, BLK);
		printf("change: a new record, slot A is the default and runs\n");
		print_record("new record", NULL, nf);
	} else if (cmd_v0) {
		/*
		 * Some units leave the factory (or an ISP update) with slot A's
		 * valid bit clear although slot A holds a working image. The
		 * bootloader does not read the bit when it picks a slot, but the
		 * other commands keep slot A as the fallback only while it is
		 * set. Set it, and nothing else, once slot A is proven complete.
		 */
		uint32_t w[6];
		int ok = 1;

		for (int i = 0; i < 6; i++)
			w[i] = le32(bf + 4 * i);
		print_record("flag (current)", &pf, bf);
		if (!rec_same) {
			fprintf(stderr, "precondition: flag and flagback records differ\n");
			ok = 0;
		}
		for (int i = 0; i < 4; i++)
			if (!word_known(i, w[i])) {
				fprintf(stderr, "precondition: w%d %s = %u (expect 0/1)\n",
					i, wname[i], w[i]);
				ok = 0;
			}
		if (w[4] >= BOOT_FAIL_MAX) {
			fprintf(stderr, "precondition: w4 boot_fail_num = %u > 8\n", w[4]);
			ok = 0;
		}
		if (ok && vset(w[2])) {
			if (w[2] == 1)
				printf("image0_is_valid already 1, nothing to do\n");
			else
				printf("image0_is_valid already valid (0x%08x), nothing "
				       "to do\n", w[2]);
			rc = EX_OK;
			goto out;
		}
		if (ok && check_slot0_image(&pm, dev_dir, file_mode) < 0)
			ok = 0;
		if (!ok) {
			fprintf(stderr, "refuse: preconditions not met, nothing changed\n");
			rc = EX_REFUSE;
			goto out;
		}
		memcpy(nf, bf, BLK);
		memcpy(nb, bb, BLK);
		put_le32(nf + 0x08, vset_like(w[3]));
		put_le32(nb + 0x08, vset_like(w[3]));
		printf("change: w2 image0_is_valid 0->%u; all other bytes unchanged\n",
		       vset_like(w[3]));
		print_record("new record", NULL, nf);
	} else if (cmd_c1 || cmd_c0 || cmd_clr) {
		uint32_t w[6];
		int ok = 1;

		for (int i = 0; i < 6; i++)
			w[i] = le32(bf + 4 * i);
		if (!rec_same) {
			fprintf(stderr, "precondition: flag and flagback records differ\n");
			ok = 0;
		}
		for (int i = 0; i < 4; i++)
			if (!word_known(i, w[i])) {
				fprintf(stderr, "precondition: w%d %s = %u (expect 0/1)\n",
					i, wname[i], w[i]);
				ok = 0;
			}
		if (w[4] >= BOOT_FAIL_MAX) {
			fprintf(stderr, "precondition: w4 boot_fail_num = %u > 8\n", w[4]);
			ok = 0;
		}
		if (cmd_c1) {
			/* Only commit the slot the bootloader actually booted, and only
			 * while stock A is still marked valid as the fallback. */
			if (w[5] != 1) {
				fprintf(stderr, "precondition: w5 active = %u; commit-slot1 "
					"must run from a booted slot B\n", w[5]);
				ok = 0;
			}
			if (!vset(w[2])) {
				fprintf(stderr, "precondition: w2 image0_is_valid = %u; stock "
					"slot A must stay valid as the fallback\n", w[2]);
				ok = 0;
			}
			if (ok && check_slot1_image(&pm, dev_dir, file_mode) < 0)
				ok = 0;
		}
		if (cmd_c0 && !vset(w[2])) {
			fprintf(stderr, "precondition: w2 image0_is_valid = %u\n", w[2]);
			ok = 0;
		}
		if (!ok) {
			fprintf(stderr, "refuse: preconditions not met, nothing changed\n");
			rc = EX_REFUSE;
			goto out;
		}
		memcpy(nf, bf, BLK);
		memcpy(nb, bb, BLK);
		if (cmd_c1 || cmd_c0) {
			uint32_t s = cmd_c1 ? 1 : 0;
			uint32_t w3n = vset(w[3]) ? w[3] : vset_like(w[2]);
			uint8_t *b[2] = { nf, nb };
			char w3msg[40] = "";
			for (int k = 0; k < 2; k++) {
				put_le32(b[k] + 0x00, s);
				put_le32(b[k] + 0x04, s);
				if (cmd_c1)
					put_le32(b[k] + 0x0c, w3n);
				put_le32(b[k] + 0x10, 0);
			}
			if (cmd_c1)
				snprintf(w3msg, sizeof(w3msg), ", w3 image1_is_valid ->%u", w3n);
			printf("change: w0 commit %u->%u, w1 next_active %u->%u, w4 "
			       "boot_fail_num %u->0%s; all other bytes unchanged\n",
			       w[0], s, w[1], s, w[4], w3msg);
		} else {
			if (w[4] == 0) {
				printf("boot_fail_num already 0, nothing to do\n");
				rc = EX_OK;
				goto out;
			}
			put_le32(nf + 0x10, 0);
			put_le32(nb + 0x10, 0);
			printf("change: w4 boot_fail_num %u->0; all other bytes "
			       "unchanged\n", w[4]);
		}
		print_record("new record", NULL, nf);
	} else {
		/* restore */
		int fd = open(pos[1], O_RDONLY | O_CLOEXEC);
		struct stat st;
		int ok = 1;

		if (fd < 0 || fstat(fd, &st) < 0 || !S_ISREG(st.st_mode)) {
			fprintf(stderr, "refuse: cannot open regular file %s\n", pos[1]);
			if (fd >= 0)
				close(fd);
			rc = EX_REFUSE;
			goto out;
		}
		if (st.st_size != BLK) {
			fprintf(stderr, "refuse: %s is %lld bytes, need exactly 0x%x\n",
				pos[1], (long long)st.st_size, BLK);
			close(fd);
			rc = EX_REFUSE;
			goto out;
		}
		if (read_full_fd(fd, 0, nf, BLK) < 0) {
			perror("read saved block");
			close(fd);
			rc = EX_REFUSE;
			goto out;
		}
		close(fd);
		for (int i = 0; i < 4; i++)
			if (!word_known(i, le32(nf + 4 * i))) {
				fprintf(stderr, "refuse: saved w%d %s = %u (expect 0/1)\n",
					i, wname[i], le32(nf + 4 * i));
				ok = 0;
			}
		if (!vset(le32(nf + 8)) && !vset(le32(nf + 0xc))) {
			fprintf(stderr, "refuse: saved record marks no image valid\n");
			ok = 0;
		}
		if (ok && (le32(nf) == 1 || le32(nf + 4) == 1) &&
		    check_slot1_image(&pm, dev_dir, file_mode) < 0) {
			fprintf(stderr, "refuse: saved record selects slot 1 but slot B "
				"check failed\n");
			ok = 0;
		}
		if (!ok) {
			rc = EX_REFUSE;
			goto out;
		}
		memcpy(nb, nf, BLK);
		{
			char hx[65];
			sha256_buf_hex(nf, BLK, hx);
			printf("restore source %s sha256 %s\n", pos[1], hx);
		}
		print_record("flag (current)", &pf, bf);
		print_record("flagback (current)", &pb, bb);
		print_record("to restore", NULL, nf);
	}

	/* #67 format: never write (or keep) a record whose validity words mix
	 * the two encodings; preconditions checked and the new record printed
	 * above, nothing saved or written (dry run included) */
	if (rec_mixed(bf) || rec_mixed(bb) || rec_mixed(nf)) {
		fprintf(stderr, "refuse: w2/w3 are set in different encodings (1 and "
			"0x%08x, issue #67); bootflag writes only records that use "
			"one. Nothing changed.\n", VALID_BE);
		rc = EX_REFUSE;
		goto out;
	}
	/* #72 layout: the same, for any record */
	if (lay415 && !may415) {
		fprintf(stderr, "refuse: this flash has 41.5 MiB slots and no "
			"image_oflt (the G-2425G-A layout of issue #72), which "
			"bootflag does not write on yet. Nothing changed.\n");
		rc = EX_REFUSE;
		goto out;
	}
	if (!do_write) {
		if (needs_save && save_dir) {
			if (save_block(save_dir, "flag", bf) < 0 ||
			    save_block(save_dir, "flagback", bb) < 0) {
				rc = EX_REFUSE;
				goto out;
			}
		}
		printf("DRY RUN: flash not modified. Re-run with --write%s.\n",
		       needs_save ? " --save-dir DIR" : "");
		rc = EX_OK;
		goto out;
	}

	if (needs_save) {
		if (save_block(save_dir, "flag", bf) < 0 ||
		    save_block(save_dir, "flagback", bb) < 0) {
			rc = EX_REFUSE;
			goto out;
		}
	}
	if (rewrite_block0(&pf, bf, nf) < 0) {
		fprintf(stderr, "FAILED on flag; flagback NOT touched (still holds "
			"the old record). Use 'restore' with the saved block.\n");
		goto out;
	}
	if (rewrite_block0(&pb, bb, nb) < 0) {
		fprintf(stderr, "FAILED on flagback (flag already updated). Use "
			"'restore' with the saved block.\n");
		goto out;
	}
	printf("DONE: flag and flagback updated and verified\n");
	if (cut)
		printf("flash operations: %lu\n", part_ops);
	rc = EX_OK;
out:
	part_close(&pf);
	part_close(&pb);
	free(bf); free(bb); free(nf); free(nb);
	return rc;
}
