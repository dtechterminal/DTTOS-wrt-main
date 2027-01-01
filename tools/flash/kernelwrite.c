/*
 * kernelwrite - sysupgrade helper, run on OpenWrt itself:
 * write a new OpenWrt kernel into the kernel region of a G-2425G slot,
 * leaving the UBI behind it alone.
 *
 *   kernelwrite <openwrt-hdr2-kernel> [--write] [--slot A|B]
 *   kernelwrite --can-write A|B
 *   kernelwrite --time-erase
 *   kernelwrite --check-priority
 *               [--proc-mtd FILE --dev-dir DIR --sys-mtd DIR]  (test/file mode)
 *               [--test-inject-corrupt]           (file mode only)
 *               [--fake-bad-block OFFSET]...      (file mode only)
 *               [--test-cut N]                    (file mode only)
 *
 * Without --slot: into slot B ("image1"), the slot that runs.
 *
 * --slot: into the slot that does NOT run, so that the running one stays the
 * way back. Refused unless the boot record and the place of this kernel's
 * "ubi" agree on the slot that runs, and the bootloader would start it again.
 * Into slot A only an image that finds its own slot (common.h MARK_AB).
 *
 * The bootloader takes the load address of BOTH slots from the first page of
 * slot A. While that page is missing nothing starts, and only a serial cable
 * helps. So the first erase block comes last, when all the others have been
 * read back: it is erased and its first page written at once, at real-time
 * priority, and the time in between is printed. If that fails it is tried
 * again. Exit 4 means that the page is still missing: do not restart.
 * --can-write only looks whether --slot would be refused for that slot
 * whatever the image: the slot runs, the boot record, a bad block.
 * --time-erase measures the same two steps on the block of "wifi-cal", which
 * the next start fills again, without touching a header.
 * --check-priority takes the real-time priority, gives it back and says whether
 * it was granted. It opens no flash.
 *
 * The slot is laid out as  HDR2 header | LZMA kernel | stock bootram trailer,
 * 0xFF up to 7 MiB, then OpenWrt's UBI.  The bootbase reads only the first
 * total_len bytes; the bootram trailer is Nokia code, so it is not shipped in
 * the OpenWrt image but copied here from slot A ("linux"), or with --slot from
 * the running slot, exactly as tools/add-bootram.py does on the PC.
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
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

/* the HDR2 constants: common.h */
#define HL          HDR2_LEN
#define LOAD_ADDR   HDR2_LOAD_ADDR
#define BOOTRAM     HDR2_BOOTRAM

#define EX_HEADER   4	/* slot A's first page is missing: nothing starts */
#define HEAD_TRIES  5
#define FLAG_SIZE   0x40000u
#define TIME_RUNS   20
#define RT_PRIORITY 50

static int no_kmsg;	/* file mode: a test, not this machine's log */

static void usage(void)
{
	fprintf(stderr,
		"usage: kernelwrite <openwrt-hdr2-kernel> [--write] [--slot A|B]\n"
		"       kernelwrite --can-write A|B\n"
		"       kernelwrite --time-erase\n"
		"       kernelwrite --check-priority\n"
		"  test/file mode: --proc-mtd FILE --dev-dir DIR [--sys-mtd DIR]\n"
		"                  [--test-inject-corrupt] [--test-cut N]\n"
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

/* Read an HDR2 image (slot), prove its CRC and return its bootram trailer. */
static uint8_t *slot_trailer(struct part *a, const char *slot, uint32_t *tlen_out)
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
		fprintf(stderr, "refuse: %s (%s) has no usable HDR2 header\n",
			slot, a->name);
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
		fprintf(stderr, "refuse: %s CRC mismatch; not taking its bootram\n", slot);
		goto bad;
	}
	if (tr[0] != 0x5d) {
		fprintf(stderr, "refuse: %s trailer is not LZMA\n", slot);
		goto bad;
	}
	printf("%s: HDR2 version ", slot);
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

static int open_named(const struct procmtd *pm, const char *dev_dir, int file_mode,
		      const char *name, uint32_t size, int writable, struct part *p)
{
	const struct procmtd_ent *e;
	char path[300];

	if (find(pm, name, size, &e) < 0)
		return -1;
	snprintf(path, sizeof(path), "%s/mtd%d", dev_dir ? dev_dir : "/dev", e->idx);
	return part_open(p, path, e, file_mode, writable);
}

/*
 * Would the bootloader start slot `run` again now, and did it start this
 * kernel from there? Both copies of the record say so, or nothing is written:
 * the other slot may be the only one that is known to work.
 */
static int record_ok(const struct procmtd *pm, const char *dev_dir, int file_mode, int run)
{
	static const char *const name[2] = { "flag", "flagback" };

	for (int i = 0; i < 2; i++) {
		struct part p = { .fd = -1 };
		uint8_t r[0x18];
		int bad;

		if (open_named(pm, dev_dir, file_mode, name[i], FLAG_SIZE, 0, &p) < 0)
			return 0;
		bad = part_read(&p, 0, r, sizeof(r)) < 0;
		part_close(&p);
		if (bad)
			return 0;
		if (le32(r) != run || le32(r + 4) != run || le32(r + 0x14) != run ||
		    le32(r + 0x10) >= BOOT_FAIL_MAX) {
			fprintf(stderr, "refuse: slot %c runs, but the boot record (%s) says "
				"commit %u, next_active %u, active %u, boot_fail_num %u\n",
				'A' + run, name[i], le32(r), le32(r + 4),
				le32(r + 0x14), le32(r + 0x10));
			return 0;
		}
	}
	return 1;
}

/* the bootloader reads the kernel region linearly: no bad block in it */
static int blocks_ok(struct part *p, const char *name)
{
	for (uint32_t off = 0; off < UBI_OFF; off += ERASE_BLK) {
		int r = part_is_bad(p, off);

		if (r) {
			fprintf(stderr, "refuse: %s at %s+0x%x; the loader reads "
				"linearly\n", r > 0 ? "bad block" : "bad-block query failed",
				name, off);
			return 0;
		}
	}
	return 1;
}

static long us_since(const struct timespec *t)
{
	struct timespec n;

	clock_gettime(CLOCK_MONOTONIC, &n);
	return (n.tv_sec - t->tv_sec) * 1000000L + (n.tv_nsec - t->tv_nsec) / 1000;
}

/* Erase a block and write its first page with nothing in between, then the
 * rest. *us: how long the page was missing. 0 done, -1 the page is missing,
 * 1 the page is there and the rest is not. */
static int head_first(struct part *p, uint32_t off, const uint8_t *b, size_t n, long *us)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	if (part_erase(p, off) < 0 || part_write(p, off, b, p->writesize) < 0)
		return -1;
	*us = us_since(&t);
	return part_write(p, off + p->writesize, b + p->writesize, n - p->writesize) < 0;
}

/* To the output, and to the kernel log: a sysupgrade writes after syslog has
 * ended, and only the kernel's log is still there after the restart. */
static void note(const char *what, int err)
{
	char m[160];
	int fd, n = snprintf(m, sizeof(m), "kernelwrite: %s: %s\n", what, strerror(err));

	fprintf(stderr, "%s", m);
	fd = no_kmsg ? -1 : open("/dev/kmsg", O_WRONLY | O_CLOEXEC);
	if (fd >= 0) {
		if (write(fd, m, n) != n)
			fprintf(stderr, "kernelwrite: not in the kernel log\n");
		close(fd);
	}
}

/* Real-time priority on or off; 0 when it was granted. musl has
 * sched_setscheduler() only as a stub that fails with ENOSYS, so this asks the
 * kernel itself. Without it the write goes on: it only may take longer. */
static int real_time(int on)
{
	struct sched_param sp = { .sched_priority = on ? RT_PRIORITY : 0 };
	int policy = on ? SCHED_FIFO : SCHED_OTHER;

	if (on && mlockall(MCL_CURRENT | MCL_FUTURE) < 0)
		note("memory not locked", errno);
	if (syscall(SYS_sched_setscheduler, 0, policy, &sp) < 0) {
		note(on ? "no real-time priority" : "real-time priority not given back", errno);
		return -1;
	}
	return 0;
}

/* harmless: no flash is opened */
static int check_priority(void)
{
	struct sched_param sp = { 0 };
	int got = real_time(1), policy = syscall(SYS_sched_getscheduler, 0), back;

	if (syscall(SYS_sched_getparam, 0, &sp) < 0)
		sp.sched_priority = -1;
	back = real_time(0);
	printf("real-time priority: %s (policy %d, priority %d), then policy %ld again\n",
	       !got && policy == SCHED_FIFO ? "granted" : "NOT granted", policy, sp.sched_priority,
	       syscall(SYS_sched_getscheduler, 0));
	return !got && !back && policy == SCHED_FIFO && sp.sched_priority == RT_PRIORITY ? EX_OK : EX_REFUSE;
}

/* The first block: see the top of this file. `old` is what was there. */
static int write_first(struct part *p, int slot, const uint8_t *want, const uint8_t *old, uint8_t *rb)
{
	const char c = 'A' + slot;
	int r = -1;
	long us = 0;

	real_time(1);
	for (int i = 0; i < HEAD_TRIES; i++) {
		r = head_first(p, 0, want, ERASE_BLK, &us);
		if (r == 0 && part_read(p, 0, rb, ERASE_BLK) == 0 && !memcmp(rb, want, ERASE_BLK)) {
			real_time(0);
			printf("slot %c: first page missing for %ld us\n", c, us);
			return EX_OK;
		}
		fprintf(stderr, "writing the first block of slot %c failed, try %d of %d\n",
			c, i + 1, HEAD_TRIES);
	}
	/* the old block again: the slot does not start, but the page is back.
	 * Whatever that says, what the flash holds now decides. */
	head_first(p, 0, old, ERASE_BLK, &us);
	real_time(0);
	r = part_read(p, 0, rb, p->writesize) == 0 && !memcmp(rb, "HDR2", 4) &&
	    le32(rb + 0x7c) == LOAD_ADDR ? 1 : -1;
	if (slot == 0 && r < 0) {
		fprintf(stderr, "THE FIRST PAGE OF SLOT A IS MISSING. Do not restart or unplug "
			"the router: nothing would start.\n");
		return EX_HEADER;
	}
	fprintf(stderr, "slot %c has a first page, but no whole image\n", c);
	return EX_FLASH;
}

/* how long a first page is missing, measured where it does no harm */
static int time_erase(const struct procmtd *pm, const char *dev_dir, int file_mode)
{
	struct part p = { .fd = -1 };
	uint8_t *old = malloc(ERASE_BLK), *b = malloc(ERASE_BLK);
	long us, lo = 0, hi = 0, sum = 0;
	int rc = EX_FLASH;

	if (!old || !b || open_named(pm, dev_dir, file_mode, "wifi-cal", ERASE_BLK, 1, &p) < 0 ||
	    part_is_bad(&p, 0) || part_read(&p, 0, old, ERASE_BLK) < 0) {
		rc = EX_REFUSE;
		goto out;
	}
	for (int i = 0; i < ERASE_BLK; i++)
		b[i] = i * 7 + 1;
	real_time(1);
	for (int i = 0; i < TIME_RUNS; i++) {
		if (head_first(&p, 0, b, p.writesize, &us) < 0)
			goto back;
		sum += us;
		lo = !i || us < lo ? us : lo;
		hi = us > hi ? us : hi;
	}
	rc = EX_OK;
back:
	if (head_first(&p, 0, old, ERASE_BLK, &us) || part_read(&p, 0, b, ERASE_BLK) < 0 ||
	    memcmp(b, old, ERASE_BLK)) {
		fprintf(stderr, "wifi-cal was not put back; the next start fills it again\n");
		rc = EX_FLASH;
	}
	real_time(0);
	if (rc == EX_OK)
		printf("erase and first page, %d times: %ld us on average, %ld at least, %ld at most\n",
		       TIME_RUNS, sum / TIME_RUNS, lo, hi);
out:
	if (p.fd >= 0)
		part_close(&p);
	free(old); free(b);
	return rc;
}

int main(int argc, char **argv)
{
	const char *kpath = NULL, *proc_mtd = NULL, *dev_dir = NULL, *sys_mtd = NULL;
	const char *to = NULL, *tname = "image1", *tslot = "slot A";
	int do_write = 0, inject = 0, nfake = 0, file_mode, rc = EX_REFUSE;
	int other = 0, slot_to = 1, do_time = 0, only_ask = 0;
	uint64_t cut = 0;
	uint64_t fake_bad[MAX_FAKE_BAD];
	struct procmtd pm;
	const struct procmtd_ent *ea, *eb, *eu;
	struct part pa = { .fd = -1 }, pb = { .fd = -1 };
	uint8_t *k = NULL, *tr = NULL, *img = NULL, *rb = NULL, *old = NULL;
	uint32_t tlen = 0, total, ws, slot;
	int m415;
	char path[300], hx[65];
	struct stat st;
	int fd;

	setvbuf(stdout, NULL, _IOLBF, 0);
	if (argc == 2 && !strcmp(argv[1], "--check-priority"))
		return check_priority();
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "--write"))
			do_write = 1;
		else if (!strcmp(argv[i], "--proc-mtd") && i + 1 < argc)
			proc_mtd = argv[++i];
		else if (!strcmp(argv[i], "--dev-dir") && i + 1 < argc)
			dev_dir = argv[++i];
		else if (!strcmp(argv[i], "--sys-mtd") && i + 1 < argc)
			sys_mtd = argv[++i];
		else if (!strcmp(argv[i], "--slot") && i + 1 < argc)
			to = argv[++i];
		else if (!strcmp(argv[i], "--can-write") && i + 1 < argc) {
			to = argv[++i];
			only_ask = 1;
		}
		else if (!strcmp(argv[i], "--time-erase"))
			do_time = 1;
		else if (!strcmp(argv[i], "--test-cut") && i + 1 < argc) {
			if (parse_u64(argv[++i], &cut)) {
				usage();
				return EX_USAGE;
			}
		}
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
	if (do_time ? kpath || to || do_write :
	    (kpath == NULL) != (only_ask != 0) || (only_ask && do_write) ||
	    (to && strcmp(to, "A") && strcmp(to, "B"))) {
		usage();
		return EX_USAGE;
	}
	if (!!proc_mtd != !!dev_dir || (sys_mtd && !proc_mtd)) {
		usage();
		return EX_USAGE;
	}
	file_mode = no_kmsg = proc_mtd != NULL;
	if ((inject || nfake || cut) && !file_mode) {
		fprintf(stderr, "refuse: test hooks require file mode\n");
		return EX_USAGE;
	}
	part_cut = cut;
	if (!sys_mtd)
		sys_mtd = "/sys/class/mtd";
	if (do_time)
		return procmtd_load(proc_mtd ? proc_mtd : "/proc/mtd", &pm) < 0 ? EX_REFUSE :
		       time_erase(&pm, dev_dir, file_mode);

	/* 1. the new kernel */
	if (only_ask)
		goto parts;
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
parts:
	if (procmtd_load(proc_mtd ? proc_mtd : "/proc/mtd", &pm) < 0)
		goto out;
	m415 = procmtd_openwrt_415m(&pm);	/* issue #72 */
	slot = m415 ? SLOT_SIZE_415M : SLOT_SIZE;
	if (find(&pm, "linux", slot, &ea) < 0 ||
	    find(&pm, "image1", slot, &eb) < 0 ||
	    find(&pm, "ubi", slot - UBI_OFF, &eu) < 0 ||
	    (!only_ask && mark_check(k + 0x10, m415) < 0))
		goto out;
	if (to) {
		int run = running_slot(&pm, sys_mtd);

		other = 1;
		slot_to = *to - 'A';
		if (run < 0 || run == slot_to) {
			fprintf(stderr, "refuse: %s\n", run < 0 ? "cannot tell which slot runs" :
				"that is the slot that runs");
			goto out;
		}
		if (!record_ok(&pm, dev_dir, file_mode, run))
			goto out;
		if (!only_ask && slot_to == 0 && !mark_ab(k + 0x10)) {
			fprintf(stderr, "refuse: this image looks for its root filesystem in "
				"slot B; it cannot run from slot A\n");
			goto out;
		}
		if (slot_to == 0) {	/* the trailer comes from B, the image goes to A */
			const struct procmtd_ent *e = ea;

			ea = eb;
			eb = e;
			tname = "linux";
			tslot = "slot B";
		}
	}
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

	if (only_ask) {
		rc = blocks_ok(&pb, tname) ? EX_OK : EX_REFUSE;
		goto out;
	}

	/* 3. compose: new header + kernel + stock trailer */
	tr = slot_trailer(&pa, tslot, &tlen);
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
	old = malloc(ERASE_BLK);
	if (!img || !rb || !old)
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
	/* the other slot gets its UBI first: before that it may hold anything */
	if (memcmp(rb, "UBI#", 4) && (!other || do_write)) {
		fprintf(stderr, "refuse: %s has no UBI at 0x%x; this slot is not "
			"in the OpenWrt layout (write it with slotwrite --ubi-at)\n",
			tname, UBI_OFF);
		goto out;
	}
	if (!blocks_ok(&pb, tname))
		goto out;
	printf("plan: erase and write %s [0x0, 0x%x) (%u blocks), leave the "
	       "UBI at 0x%x untouched, read back and verify\n", tname, UBI_OFF,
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
	if (part_read(&pb, 0, old, ERASE_BLK) < 0)
		goto out;
	for (uint32_t off = other ? ERASE_BLK : 0; off < UBI_OFF; off += ERASE_BLK) {
		uint32_t n = off < total ? (total - off < ERASE_BLK ? total - off : ERASE_BLK) : 0;
		if (part_erase(&pb, off) < 0)
			goto out;
		n = (n + ws - 1) / ws * ws;
		if (n && part_write(&pb, off, img + off, n) < 0)
			goto out;
	}
	for (uint32_t off = other ? ERASE_BLK : 0; off < UBI_OFF; off += ERASE_BLK) {
		if (part_read(&pb, off, rb, ERASE_BLK) < 0)
			goto out;
		if (memcmp(rb, img + off, ERASE_BLK)) {
			uint32_t i = 0;
			while (rb[i] == img[off + i])
				i++;
			fprintf(stderr, "VERIFY FAILED at %s+0x%x\n", tname, off + i);
			goto out;
		}
	}
	if (part_read(&pb, UBI_OFF, rb, 4) < 0 || memcmp(rb, "UBI#", 4)) {
		fprintf(stderr, "VERIFY FAILED: UBI header at 0x%x changed\n", UBI_OFF);
		goto out;
	}
	rc = EX_OK;
	if (other)
		rc = write_first(&pb, slot_to, img, old, rb);
	if (rc == EX_OK)
		printf("DONE: kernel region written and verified\n");
	if (cut)
		printf("flash operations: %lu\n", part_ops);
out:
	if (pa.fd >= 0)
		part_close(&pa);
	if (pb.fd >= 0)
		part_close(&pb);
	free(k); free(tr); free(img); free(rb); free(old);
	return rc;
}
