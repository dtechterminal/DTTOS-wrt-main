// SPDX-License-Identifier: GPL-2.0-only
/*
 * Unit tests for the omcid core. Linked with
 *   -Wl,--wrap=open,--wrap=openat,--wrap=creat,--wrap=fopen,--wrap=freopen,
 *   --wrap=execv,--wrap=execve,--wrap=execvp,--wrap=system,--wrap=popen,--wrap=fork
 * so every file the core opens for writing, and every program it would
 * start, is recorded. The software-download tests then prove that a full
 * download, activation and commit opens nothing for writing and starts
 * nothing. The provisioning test builds the OLT's service from decoded
 * fields (no trace needed) and checks the datapath description.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/vfs.h>
#include <unistd.h>
#include "../src/omci.h"

/* ------------------------------------------------------------ wrappers */

static char writes[64][256];
static unsigned nwrites, nexec;

static void note_write(const char *p, int flags)
{
	if ((flags & (O_WRONLY | O_RDWR | O_CREAT | O_TRUNC | O_APPEND)) && nwrites < 64)
		snprintf(writes[nwrites++], sizeof(writes[0]), "%s", p);
}

int __real_open(const char *p, int flags, ...);
int __wrap_open(const char *p, int flags, ...)
{
	va_list ap;
	mode_t m;

	va_start(ap, flags);
	m = (mode_t)va_arg(ap, int);
	va_end(ap);
	note_write(p, flags);
	return __real_open(p, flags, m);
}

int __real_openat(int d, const char *p, int flags, ...);
int __wrap_openat(int d, const char *p, int flags, ...)
{
	va_list ap;
	mode_t m;

	va_start(ap, flags);
	m = (mode_t)va_arg(ap, int);
	va_end(ap);
	note_write(p, flags);
	return __real_openat(d, p, flags, m);
}

int __real_creat(const char *p, mode_t m);
int __wrap_creat(const char *p, mode_t m)
{
	note_write(p, O_CREAT);
	return __real_creat(p, m);
}

FILE *__real_fopen(const char *p, const char *mode);
FILE *__wrap_fopen(const char *p, const char *mode)
{
	if (strpbrk(mode, "wa+"))
		note_write(p, O_WRONLY);
	return __real_fopen(p, mode);
}

FILE *__real_freopen(const char *p, const char *mode, FILE *f);
FILE *__wrap_freopen(const char *p, const char *mode, FILE *f)
{
	if (strpbrk(mode, "wa+"))
		note_write(p ? p : "?", O_WRONLY);
	return __real_freopen(p, mode, f);
}

int __wrap_execv(const char *p, char *const a[]) { (void)p; (void)a; nexec++; errno = EPERM; return -1; }
int __wrap_execve(const char *p, char *const a[], char *const e[]) { (void)p; (void)a; (void)e; nexec++; errno = EPERM; return -1; }
int __wrap_execvp(const char *p, char *const a[]) { (void)p; (void)a; nexec++; errno = EPERM; return -1; }
int __wrap_system(const char *c) { (void)c; nexec++; return -1; }
FILE *__wrap_popen(const char *c, const char *m) { (void)c; (void)m; nexec++; return NULL; }
pid_t __wrap_fork(void) { nexec++; errno = EPERM; return -1; }

/* ------------------------------------------------------------ harness */

int __real_system_helper(const char *c);
static int passed, failed;
#define OK(c, ...) do { if (c) passed++; else { failed++; fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
	fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

static uint8_t outq[4096][OMCI_FRAME_LEN];
static unsigned nout;
static char logbuf[1 << 16];
static size_t loglen;

static void out(struct omci_ctx *ctx, const uint8_t *f, size_t len)
{
	(void)ctx;
	if (nout < 4096 && len == OMCI_FRAME_LEN)
		memcpy(outq[nout++], f, OMCI_FRAME_LEN);
}

static void log_hook(int prio, const char *msg)
{
	(void)prio;
	size_t n = strlen(msg);

	if (loglen + n + 2 < sizeof(logbuf)) {
		memcpy(logbuf + loglen, msg, n);
		loglen += n;
		logbuf[loglen++] = '\n';
		logbuf[loglen] = 0;
	}
}

static uint16_t tci = 0x1000;

/* send one request; returns the response (or NULL) */
static uint8_t *req(struct omci_ctx *ctx, unsigned mt, bool ar, uint16_t cls, uint16_t inst, const void *c, size_t n)
{
	uint8_t f[OMCI_MSG_LEN] = { 0 };
	unsigned before = nout;

	put16(f, tci++);
	f[2] = (uint8_t)(mt | (ar ? MT_AR : 0));
	f[3] = OMCI_DEVID_BASELINE;
	put16(f + 4, cls);
	put16(f + 6, inst);
	if (c)
		memcpy(f + 8, c, n > 32 ? 32 : n);
	omci_handle(ctx, f, sizeof(f));
	for (unsigned i = before; i < nout; i++)
		if (be16(outq[i]) == be16(f) && (outq[i][2] & MT_AK))
			return outq[i];
	return NULL;
}

static void setup(struct omci_ctx *ctx, int policy)
{
	omci_free(ctx);
	memset(ctx, 0, sizeof(*ctx));
	snprintf(ctx->cfg.root, sizeof(ctx->cfg.root), "/nonexistent-omci-test-root");
	config_load(ctx);
	ctx->cfg.state_dir[0] = 0;
	ctx->cfg.apply = 0;
	ctx->cfg.download_policy = policy;
	snprintf(ctx->id.vendor, sizeof(ctx->id.vendor), "ALCL");
	memcpy(ctx->id.vssn, "\x0b\xad\xf0\x0d", 4);
	ctx->id.have_serial = true;
	ctx->out = out;
	omci_init(ctx);
	nout = 0;
}

/* ---------------------------------------------------- software download */

static void make_image(uint8_t *img, size_t n, const char *version)
{
	for (size_t i = 0; i < n; i++)
		img[i] = (uint8_t)(i * 7 + 3);
	memset(img, 0, 0x118);
	memcpy(img, "HDR2", 4);
	memcpy(img + 0x10, version, strlen(version));
}

/* push img to image inst; drop_section >= 0: lose that section once */
static int download(struct omci_ctx *ctx, uint16_t inst, const uint8_t *img, uint32_t n, unsigned window,
		    int drop_section, bool bad_crc, uint8_t *end_rc, unsigned *retries)
{
	uint8_t c[32] = { 0 }, *r;
	unsigned sections = (n + 30) / 31, sec = 0;

	c[0] = (uint8_t)(window - 1);
	put32(c + 1, n);
	c[5] = 1;
	put16(c + 6, inst);
	r = req(ctx, MT_START_SWDL, true, 7, inst, c, 8);
	if (!r || r[8] != RC_OK)
		return r ? r[8] : -1;
	while (sec < sections) {
		unsigned w = sections - sec < window ? sections - sec : window;

		for (unsigned k = 0; k < w; k++) {
			uint8_t s[32] = { 0 };
			size_t off = (size_t)(sec + k) * 31;

			s[0] = (uint8_t)k;
			memcpy(s + 1, img + off, n - off < 31 ? n - off : 31);
			if ((int)(sec + k) == drop_section) {
				drop_section = -1;
				continue;
			}
			r = req(ctx, MT_DOWNLOAD_SECTION, k == w - 1, 7, inst, s, 32);
		}
		if (r && r[8] == RC_OK) {
			sec += w;
		} else {
			(*retries)++;
			if (*retries > 5)
				return -2;
		}
	}
	memset(c, 0, sizeof(c));
	put32(c, bad_crc ? 0xdeadbeef : ~crc32_be(0xffffffffu, img, n));
	put32(c + 4, n);
	c[8] = 1;
	put16(c + 9, inst);
	r = req(ctx, MT_END_SWDL, true, 7, inst, c, 11);
	*end_rc = r ? r[8] : 0xff;
	return 0;
}

static void test_swdl(struct omci_ctx *ctx)
{
	static uint8_t img[100000];
	uint8_t end_rc, *r;
	unsigned retries = 0, w0 = nwrites, e0 = nexec;

	make_image(img, sizeof(img), "TESTIMAGE00001");
	setup(ctx, 1);
	ram_write_opens = 0;
	/* image 0 is active: refuse; image 1 is the inactive bank */
	uint8_t c[8] = { 31, 0, 0, 0x10, 0, 1, 0, 0 };

	r = req(ctx, MT_START_SWDL, true, 7, 0, c, 8);
	OK(r && r[8] == RC_PARAM_ERR, "start on the active image refused (%d)", r ? r[8] : -1);
	OK(download(ctx, 1, img, sizeof(img), 32, 40, false, &end_rc, &retries) == 0, "download ran");
	OK(retries == 1, "lost section -> one window retransmission (%u)", retries);
	OK(end_rc == RC_OK, "end software download ok (%u)", end_rc);
	struct me *im = me_find(ctx, 7, 1);

	OK(im && !memcmp(me_attr(im, 0), "TESTIMAGE00001", 14) && me_uint(im, 3) == 1 && me_uint(im, 2) == 0,
	   "image 1 reports the pushed version, valid, inactive");
	r = req(ctx, MT_ACTIVATE_IMAGE, true, 7, 1, NULL, 0);
	OK(r && r[8] == RC_OK, "activate image 1 answered ok");
	OK(ctx->reboot_pending && ctx->stats_reboots == 1, "activation emulates a reboot (MIB reset + PON restart)");
	im = me_find(ctx, 7, 1);
	OK(im && me_uint(im, 2) == 1 && me_uint(me_find(ctx, 7, 0), 2) == 0, "image 1 active after the emulated reboot");
	r = req(ctx, MT_COMMIT_IMAGE, true, 7, 1, NULL, 0);
	OK(r && r[8] == RC_OK && me_uint(me_find(ctx, 7, 1), 1) == 1 && me_uint(me_find(ctx, 7, 0), 1) == 0,
	   "commit image 1 reported");
	OK(nwrites == w0, "download/activate/commit opened %u files for writing", nwrites - w0);
	OK(nexec == e0, "download/activate/commit started %u programs", nexec - e0);
	OK(ram_write_opens == 0, "ram_open_write not used without capture/state");

	/* a bad CRC leaves the bank invalid */
	setup(ctx, 1);
	retries = 0;
	download(ctx, 1, img, 5000, 16, -1, true, &end_rc, &retries);
	OK(end_rc == RC_PROC_ERR, "bad CRC -> end result 1 (%u)", end_rc);
	OK(me_uint(me_find(ctx, 7, 1), 3) == 0, "bank stays invalid after a bad image");
	r = req(ctx, MT_ACTIVATE_IMAGE, true, 7, 1, NULL, 0);
	OK(r && r[8] == RC_PARAM_ERR, "activating an invalid bank refused");

	/* little-endian (reflected) CRC is accepted too: some OLTs use it */
	setup(ctx, 1);
	retries = 0;
	{
		uint8_t s[32] = { 0 }, e[16] = { 0 };

		c[0] = 0;
		put32(c + 1, 31);
		req(ctx, MT_START_SWDL, true, 7, 1, c, 8);
		memcpy(s + 1, img, 31);
		req(ctx, MT_DOWNLOAD_SECTION, true, 7, 1, s, 32);
		put32(e, ~crc32_le(0xffffffffu, img, 31));
		put32(e + 4, 31);
		r = req(ctx, MT_END_SWDL, true, 7, 1, e, 8);
		OK(r && r[8] == RC_OK, "reflected CRC-32 accepted");
	}

	/* refuse policy */
	setup(ctx, 0);
	c[0] = 31;
	put32(c + 1, 1000);
	r = req(ctx, MT_START_SWDL, true, 7, 1, c, 8);
	OK(r && r[8] == RC_NOT_SUPP, "policy refuse: start -> not supported");
	r = req(ctx, MT_ACTIVATE_IMAGE, true, 7, 1, NULL, 0);
	OK(r && r[8] == RC_NOT_SUPP && !ctx->reboot_pending, "policy refuse: activate -> not supported, no reboot");
	OK(nwrites == w0 && nexec == e0, "refuse policy: nothing written or started");
}

/* a Nokia-style push: dl data bytes per section in a baseline-id frame
 * ending in a 4-byte MIC (junk: non-zero, or zero) */
static int download_long(struct omci_ctx *ctx, uint16_t inst, const uint8_t *img, uint32_t n, unsigned window,
			 unsigned dl, bool len_field, bool bad_crc, uint8_t *end_rc)
{
	uint8_t c[32] = { 0 }, *r = NULL;
	unsigned sections = (n + dl - 1) / dl, sec = 0;

	c[0] = (uint8_t)(window - 1);
	put32(c + 1, n);
	c[5] = 1;
	put16(c + 6, inst);
	r = req(ctx, MT_START_SWDL, true, 7, inst, c, 8);
	if (!r || r[8] != RC_OK)
		return r ? r[8] : -1;
	while (sec < sections) {
		unsigned w = sections - sec < window ? sections - sec : window;

		for (unsigned k = 0; k < w; k++) {
			static uint8_t f[8 + 1 + SWDL_SEC_MAX + 8];
			size_t off = (size_t)(sec + k) * dl, len = 8 + 1 + dl + 4;
			unsigned before = nout;
			uint16_t t = tci++;

			memset(f, 0, sizeof(f));
			put16(f, t);
			f[2] = (uint8_t)(MT_DOWNLOAD_SECTION | (k == w - 1 ? MT_AR : 0));
			f[3] = OMCI_DEVID_BASELINE;
			put16(f + 4, 7);
			put16(f + 6, inst);
			f[8] = (uint8_t)k;
			memcpy(f + 9, img + off, n - off < dl ? n - off : dl);
			if (len_field)
				put32(f + len - 4, 0xa5c3e1f7u);
			omci_handle(ctx, f, len);
			r = NULL;
			for (unsigned i = before; i < nout; i++)
				if (be16(outq[i]) == t && (outq[i][2] & MT_AK))
					r = outq[i];
		}
		if (!r || r[8] != RC_OK)
			return -2;
		sec += w;
	}
	memset(c, 0, sizeof(c));
	put32(c, bad_crc ? 0xdeadbeef : ~crc32_be(0xffffffffu, img, n));
	put32(c + 4, n);
	c[8] = 1;
	put16(c + 9, inst);
	r = req(ctx, MT_END_SWDL, true, 7, inst, c, 11);
	*end_rc = r ? r[8] : 0xff;
	return 0;
}

static bool file_is(const char *path, const uint8_t *d, size_t n)
{
	static uint8_t b[8192];
	FILE *f = fopen(path, "rb");
	size_t got;

	if (!f)
		return false;
	got = fread(b, 1, sizeof(b), f);
	fclose(f);
	return got == n && !memcmp(b, d, n);
}

static void test_cfgimg(struct omci_ctx *ctx, const char *tmp)
{
	static uint8_t img[3512], fw[2000];
	char path[300], st[100];
	uint8_t end_rc;
	struct me *im;

	/* a configuration file as an OLT sends it: one ustar member */
	for (size_t i = 0; i < sizeof(img); i++)
		img[i] = (uint8_t)("<x>config</x>\n"[i % 14]);
	memset(img, 0, 512);
	memcpy(img, "PRETEST001", 10);
	memcpy(img + 257, "ustar", 5);
	snprintf(st, sizeof(st), "%s/omci-cfgimg", tmp);
	mkdir(st, 0700);
	snprintf(path, sizeof(path), "%s/config-images/image4", st);

	setup(ctx, 1);
	snprintf(ctx->cfg.state_dir, sizeof(ctx->cfg.state_dir), "%s", st);
	unlink(path);
	OK(download_long(ctx, 4, img, sizeof(img), 8, 256, true, false, &end_rc) == 0 && end_rc == RC_OK,
	   "256-byte sections + MIC: download ok (%u)", end_rc);
	OK(ctx->sw.windows_bad == 0, "256-byte sections: no window refused");
	im = me_find(ctx, 7, 4);
	OK(im && !memcmp(me_attr(im, 0), "PRETEST001\0\0\0\0", 14) && me_uint(im, 3) == 1,
	   "configuration image: version = the tar member name, valid");
	OK(file_is(path, img, sizeof(img)), "configuration image stored whole in the state dir");
	OK(ctx->cfgimg_new, "configuration image: apply run requested");
	{
		unsigned rb = ctx->stats_reboots;
		uint8_t *ra = req(ctx, MT_ACTIVATE_IMAGE, true, 7, 4, NULL, 0);

		OK(ra && ra[8] == RC_OK && ctx->stats_reboots == rb + 1 && ctx->reboot_pending,
		   "activating a configuration bank emulates the reboot the OLT waits for");
		im = me_find(ctx, 7, 4);
		OK(im && me_uint(im, 2) == 1 && me_uint(im, 3) == 1 && !memcmp(me_attr(im, 0), "PRETEST001", 10),
		   "configuration bank active and valid after the emulated reboot");
	}

	setup(ctx, 1);
	snprintf(ctx->cfg.state_dir, sizeof(ctx->cfg.state_dir), "%s", st);
	unlink(path);
	OK(download_long(ctx, 4, img, sizeof(img), 4, 256, false, false, &end_rc) == 0 && end_rc == RC_OK &&
	   file_is(path, img, sizeof(img)), "256-byte sections, zero MIC, window 4: stored (%u)", end_rc);

	setup(ctx, 1);
	snprintf(ctx->cfg.state_dir, sizeof(ctx->cfg.state_dir), "%s", st);
	unlink(path);
	download_long(ctx, 4, img, sizeof(img), 8, 256, true, true, &end_rc);
	OK(end_rc == RC_PROC_ERR && access(path, F_OK) && !ctx->cfgimg_new, "bad CRC: nothing stored, no apply run");

	setup(ctx, 1);
	snprintf(ctx->cfg.state_dir, sizeof(ctx->cfg.state_dir), "%s", st);
	ctx->cfg.config_images = 0;
	download_long(ctx, 4, img, sizeof(img), 8, 256, true, false, &end_rc);
	OK(end_rc == RC_OK && access(path, F_OK) && !ctx->cfgimg_new, "config_images 0: answered, not kept");

	/* firmware banks are never kept, whatever the section size */
	make_image(fw, sizeof(fw), "TESTIMAGE00002");
	setup(ctx, 1);
	snprintf(ctx->cfg.state_dir, sizeof(ctx->cfg.state_dir), "%s", st);
	download_long(ctx, 1, fw, sizeof(fw), 8, 256, true, false, &end_rc);
	snprintf(path, sizeof(path), "%s/config-images/image1", st);
	im = me_find(ctx, 7, 1);
	OK(end_rc == RC_OK && access(path, F_OK) && !ctx->cfgimg_new && im && !memcmp(me_attr(im, 0), "TESTIMAGE00002", 14),
	   "firmware image with 256-byte sections: version from HDR2, not kept");

	/* a section longer than the first one is refused */
	setup(ctx, 1);
	{
		uint8_t c[32] = { 0 }, f[300] = { 0 };

		c[0] = 7;
		put32(c + 1, 4096);
		req(ctx, MT_START_SWDL, true, 7, 4, c, 8);
		put16(f, tci++); f[2] = MT_DOWNLOAD_SECTION; f[3] = OMCI_DEVID_BASELINE; put16(f + 4, 7); put16(f + 6, 4);
		omci_handle(ctx, f, 8 + 1 + 128 + 8);
		put16(f, tci++); f[2] = MT_DOWNLOAD_SECTION | MT_AR; f[8] = 1;
		omci_handle(ctx, f, 8 + 1 + 256 + 8);
		OK(nout && outq[nout - 1][8] == RC_PARAM_ERR, "a longer section than the first: refused");
	}
	snprintf(path, sizeof(path), "%s/config-images/image4", st);
	unlink(path);
	snprintf(path, sizeof(path), "%s/config-images", st);
	rmdir(path);
	rmdir(st);
	setup(ctx, 1);
}

static bool tmpfs_dir(const char *d)
{
	struct statfs s;

	return !statfs(d, &s) && (s.f_type == 0x01021994 || s.f_type == (long)0x858458f6);
}

static void test_ram_open_write(const char *tmp, const char *nontmp)
{
	char p[300];
	int fd;

	OK(ram_open_write("/dev/mtd0") < 0, "refuses /dev/mtd0");
	OK(ram_open_write("/dev/mtdblock3") < 0, "refuses /dev/mtdblock3");
	OK(ram_open_write("/dev/ubi0_0") < 0, "refuses /dev/ubi0_0");
	OK(ram_open_write("/sys/class/mtd/mtd0/x") < 0, "refuses /sys");
	OK(ram_open_write("/proc/mtd") < 0, "refuses /proc");
	OK(ram_open_write("relative/file") < 0, "refuses a relative path");
	OK(ram_open_write("/dev/shm/../../dev/mtd0") < 0, "refuses .. traversal");
	snprintf(p, sizeof(p), "%s/omci-unit-should-not-exist", nontmp);
	if (!tmpfs_dir(nontmp)) {
		OK(ram_open_write(p) < 0 && access(p, F_OK) != 0, "refuses a file outside tmpfs (%s)", nontmp);
	}
	OK(ram_open_write("/dev/shm/omci-unit-x") < 0, "refuses /dev even on tmpfs");
	if (tmpfs_dir(tmp)) {
		char link[300];

		snprintf(p, sizeof(p), "%s/omci-unit-%d", tmp, (int)getpid());
		fd = ram_open_write(p);
		OK(fd >= 0, "accepts a file on tmpfs");
		if (fd >= 0)
			close(fd);
		unlink(p);
		snprintf(link, sizeof(link), "%s/omci-unit-link-%d", tmp, (int)getpid());
		if (!symlink("/dev/null", link)) {
			OK(ram_open_write(link) < 0, "refuses a symlink");
			unlink(link);
		}
	} else {
		printf("note: %s is not tmpfs, tmpfs acceptance not tested\n", tmp);
	}
}

static void ev_rule(uint8_t *o, unsigned fo_p, unsigned fo_v, unsigned fi_p, unsigned fi_v, unsigned rm,
		    unsigned to_p, unsigned to_v, unsigned ti_p, unsigned ti_v, unsigned ti_tpid);

/* ---------------------------------------------------------- protocol */

static void test_protocol(struct omci_ctx *ctx)
{
	uint8_t c[32] = { 0 }, *r, f[OMCI_MSG_LEN] = { 0 };
	unsigned n0;

	setup(ctx, 1);
	/* retransmission: same TCI and content -> same answer, executed once */
	put16(f, 0x2222);
	f[2] = MT_CREATE | MT_AR;
	f[3] = OMCI_DEVID_BASELINE;
	put16(f + 4, 272);
	put16(f + 6, 1);
	f[9] = 3;
	omci_handle(ctx, f, sizeof(f));
	n0 = nout;
	omci_handle(ctx, f, sizeof(f));
	OK(nout == n0 + 1 && !memcmp(outq[n0], outq[n0 - 1], OMCI_FRAME_LEN) && outq[n0][8] == RC_OK,
	   "duplicate create answered from the cache (result %u)", outq[n0][8]);
	OK(ctx->stats_dup == 1, "duplicate counted");
	f[0] = 0x22;
	f[1] = 0x23;
	omci_handle(ctx, f, sizeof(f));
	OK(outq[nout - 1][8] == RC_EXISTS, "new TCI, same create -> instance exists");
	/* high-priority TCI keeps its own cache */
	OK(ctx->mib_sync == 1, "MIB data sync bumped once (%u)", ctx->mib_sync);

	/* trailer: length 40 and a valid CRC */
	OK(be16(outq[0] + 42) == 40 && be32(outq[0] + 44) == ~crc32_be(0xffffffffu, outq[0], 44), "baseline trailer");

	r = req(ctx, MT_GET, true, 268, 0x0999, (uint8_t[]){ 0x80, 0 }, 2);
	OK(r && r[8] == RC_UNKNOWN_INST, "get of an absent instance -> 5");
	r = req(ctx, MT_SET, true, 256, 0, (uint8_t[]){ 0x80, 0, 'X', 'X', 'X', 'X' }, 6);
	OK(r && r[8] == RC_ATTR_FAILED && be16(r + 11) == 0x8000, "set of a read-only attribute -> 9, failed mask");
	/* software image: no product code or hash; the stock Nokia answers a Get
	 * of the product code with result 1 and no masks (#129) */
	r = req(ctx, MT_GET, true, 7, 2, (uint8_t[]){ 0x08, 0 }, 2);
	OK(r && r[8] == RC_PROC_ERR && be16(r + 9) == 0 && be16(r + 36) == 0 && be16(r + 38) == 0,
	   "get of the image product code -> 1, no masks");
	ctx->cfg.mib = MIB_RH821GWV;
	r = req(ctx, MT_GET, true, 7, 1, (uint8_t[]){ 0x08, 0 }, 2);
	OK(r && r[8] == RC_ATTR_FAILED && be16(r + 9) == 0 && be16(r + 36) == 0x0800 && be16(r + 38) == 0,
	   "the same get with another router's MIB -> 9, unsupported mask");
	ctx->cfg.mib = MIB_G2425G;
	r = req(ctx, MT_GET, true, 7, 0, (uint8_t[]){ 0xf0, 0 }, 2);
	OK(r && r[8] == RC_OK && be16(r + 9) == 0xf000, "get of the image version and flags still answered");
	r = req(ctx, MT_TEST, true, 263, 0x8001, NULL, 0);
	OK(r && r[8] == RC_NOT_SUPP, "test -> not supported");
	f[3] = OMCI_DEVID_EXTENDED;
	n0 = nout;
	omci_handle(ctx, f, sizeof(f));
	OK(nout == n0 && ctx->stats_ext == 1, "extended message set ignored (OMCC version 0xA0)");

	/* unknown class: stored and echoed */
	memset(c, 0, sizeof(c));
	c[0] = 0x40;
	c[2] = 0x12;
	c[3] = 0x34;
	r = req(ctx, MT_SET, true, 0xff99, 7, c, 4);
	OK(r && r[8] == RC_OK, "set on an unknown vendor class accepted");
	r = req(ctx, MT_GET, true, 0xff99, 7, (uint8_t[]){ 0x40, 0 }, 2);
	OK(r && r[8] == RC_OK && r[11] == 0x12 && r[12] == 0x34, "unknown vendor class echoed by get");

	/* extended VLAN table: replace and delete by filter key */
	r = req(ctx, MT_CREATE, true, 171, 0x0101, (uint8_t[]){ 2, 1, 1 }, 3);
	struct me *ev = me_find(ctx, 171, 0x0101);

	OK(ev && ev->t[5].n == 3, "extended VLAN starts with the 3 default rules");
	uint8_t rule[2 + 16] = { 0x04, 0x00 };

	/* single tag VID 4051 -> replace with 2513, PCP copied */
	ev_rule(rule + 2, 15, 4096, 8, 4051, 1, 15, 0, 8, 2513, 2);

	req(ctx, MT_SET, true, 171, 0x0101, rule, sizeof(rule));
	OK(ev->t[5].n == 4, "rule added");
	rule[17] ^= 0x01;	/* other treatment TPID, same filter */
	req(ctx, MT_SET, true, 171, 0x0101, rule, sizeof(rule));
	OK(ev->t[5].n == 4, "same filter replaces");
	memset(rule + 10, 0xff, 8);
	req(ctx, MT_SET, true, 171, 0x0101, rule, sizeof(rule));
	OK(ev->t[5].n == 3, "treatment all 0xff deletes");
	r = req(ctx, MT_GET, true, 171, 0x0101, (uint8_t[]){ 0x04, 0 }, 2);
	OK(r && be32(r + 11) == 48, "get of the table returns its size (%u)", r ? be32(r + 11) : 0);
	r = req(ctx, MT_GET_NEXT, true, 171, 0x0101, (uint8_t[]){ 0x04, 0, 0, 1 }, 4);
	OK(r && r[8] == RC_OK && r[11] == ev->t[5].d[29], "get next returns the second chunk");

	/* delete only what the OLT created */
	r = req(ctx, MT_DELETE, true, 263, 0x8001, NULL, 0);
	OK(r && r[8] == RC_PARAM_ERR && me_find(ctx, 263, 0x8001), "ONU-created ME not deletable");
	r = req(ctx, MT_DELETE, true, 171, 0x0101, NULL, 0);
	OK(r && r[8] == RC_OK && !me_find(ctx, 171, 0x0101), "OLT-created ME deleted");

	/* MIB reset: back to the default MIB, sync 0 */
	r = req(ctx, MT_MIB_RESET, true, 2, 0, NULL, 0);
	OK(r && r[8] == RC_OK && ctx->mib_sync == 0 && !me_find(ctx, 272, 1), "MIB reset");
	r = req(ctx, MT_MIB_UPLOAD, true, 2, 0, NULL, 0);
	OK(r && be16(r + 8) == 854, "MIB upload: 854 messages, as the stock unit (%u)", r ? be16(r + 8) : 0);
	r = req(ctx, MT_MIB_UPLOAD_NEXT, true, 2, 0, (uint8_t[]){ 0x03, 0x56 }, 2);
	OK(r && be16(r + 8) == 0, "upload next past the end is empty");
	r = req(ctx, MT_REBOOT, true, 256, 0, NULL, 0);
	OK(r && r[8] == RC_OK && ctx->reboot_pending, "reboot answered and emulated");
}

static void test_alarms(struct omci_ctx *ctx)
{
	uint8_t *r;
	unsigned n0;

	setup(ctx, 1);
	uni_link_set(ctx, 0, false, 0, true, true);
	OK(nout == 0, "no LAN-LOS while the UNI is locked");
	n0 = nout;
	req(ctx, MT_SET, true, 11, 0x0101, (uint8_t[]){ 0x08, 0, 0 }, 3);	/* admin unlock */
	OK(nout == n0 + 2 && outq[n0 + 1][2] == MT_ALARM && outq[n0 + 1][8] == 0x80 && outq[n0 + 1][39] == 1,
	   "unlocking a UNI without link raises LAN-LOS, seq 1");
	r = req(ctx, MT_GET_ALL_ALARMS, true, 2, 0, NULL, 0);
	OK(r && be16(r + 8) == 1, "get all alarms: one ME (%u)", r ? be16(r + 8) : 0);
	r = req(ctx, MT_GET_ALL_ALARMS_NEXT, true, 2, 0, (uint8_t[]){ 0, 0 }, 2);
	OK(r && be16(r + 8) == 11 && be16(r + 10) == 0x0101 && r[12] == 0x80, "get all alarms next: PPTP 0x0101");
	n0 = nout;
	uni_link_set(ctx, 0, true, 1000, true, true);
	OK(nout == n0 + 1 && outq[n0][8] == 0 && outq[n0][39] == 1, "link up clears it, seq restarted at 1");
	OK(me_uint(me_find(ctx, 11, 0x0101), 6) == 0x03, "configuration indication 1000BASE-T full");
	n0 = nout;
	ctx->wan_down = true;
	wan_alarm_update(ctx);
	ctx->wan_auth_fail = true;
	wan_alarm_update(ctx);
	OK(nout == n0 + 2 && be16(outq[n0] + 4) == 0xff2c && outq[n0][8] == 0x80 && outq[n0 + 1][8] == 0xa0,
	   "WAN down then PPPoE auth failure: vendor 0xFF2C bits 0 and 2");
}

/* ------------------------------------------- identity and its logging */

static void test_identity(struct omci_ctx *ctx, const char *tmp)
{
	uint8_t ri[0x100];
	struct identity id;
	char p[400];
	FILE *f;

	memset(ri, 0xff, sizeof(ri));
	memcpy(ri + 2, "ALCL", 4);
	memcpy(ri + 0x58, "\x0b\xad\xf0\x0d", 4);
	memcpy(ri + 0x3e, "\x02\x10\x20\x30\x40\x50", 6);
	memcpy(ri + 0x08, "RIHW00000001", 12);
	unsigned sum = 0;

	for (int i = 0; i < 0x7c; i++)
		sum += ri[i];
	ri[0x7c] = (uint8_t)(-sum);
	ri[0x7d] = (uint8_t)((-sum) >> 8);
	memset(&id, 0, sizeof(id));
	OK(ri_parse(ri, sizeof(ri), &id, true) == 0 && id.have_serial && !memcmp(id.vendor, "ALCL", 4) &&
	   id.have_mac && !strcmp(id.source, "ri"), "ri record parsed");
	ri[0x58] ^= 1;
	memset(&id, 0, sizeof(id));
	OK(ri_parse(ri, sizeof(ri), &id, true) < 0 && !id.have_serial, "ri checksum mismatch rejected");
	ri[0x58] ^= 1;

	/* uci override wins over ri */
	snprintf(p, sizeof(p), "mkdir -p %s/etc/config %s/proc %s/sys/bus/nvmem/devices/mtd7", tmp, tmp, tmp);
	OK(!__real_system_helper(p), "mkdir");
	snprintf(p, sizeof(p), "%s/etc/config/g2425g-gpon", tmp);
	f = __real_fopen(p, "w");
	fputs("config identity 'identity'\n\toption serial 'TEST12345678'\n\toption loid \"lo id\"\n", f);
	fclose(f);
	snprintf(p, sizeof(p), "%s/proc/mtd", tmp);
	f = __real_fopen(p, "w");
	fputs("mtd7: 00040000 00020000 \"ri\"\n", f);
	fclose(f);
	snprintf(p, sizeof(p), "%s/sys/bus/nvmem/devices/mtd7/nvmem", tmp);
	f = __real_fopen(p, "w");
	fwrite(ri, 1, sizeof(ri), f);
	fclose(f);
	memset(ctx, 0, sizeof(*ctx));
	snprintf(ctx->cfg.root, sizeof(ctx->cfg.root), "%s", tmp);
	identity_load(ctx);
	OK(!strcmp(ctx->id.source, "uci") && !memcmp(ctx->id.vendor, "TEST", 4) && ctx->id.vssn[0] == 0x12 &&
	   !strcmp(ctx->id.loid, "lo id") && ctx->id.have_mac, "uci serial first, MAC still from ri");
	OK(!strcmp(ctx->id.hw_version, "RIHW00000001"), "hardware version from ri without an override");

	/* the hardware version override (identity hw_version) wins over ri;
	 * a malformed one is ignored */
	static const struct { const char *v, *want; } hw[] = {
		{ "TESTHW-01.a_b", "TESTHW-01.a_b" },
		{ "bad value", "RIHW00000001" },
		{ "TOOLONGHWVERSION", "RIHW00000001" },
	};
	for (unsigned i = 0; i < sizeof(hw) / sizeof(hw[0]); i++) {
		snprintf(p, sizeof(p), "%s/etc/config/g2425g-gpon", tmp);
		f = __real_fopen(p, "w");
		fprintf(f, "config identity 'identity'\n\toption serial 'TEST12345678'\n\toption loid \"lo id\"\n"
			"\toption hw_version '%s'\n", hw[i].v);
		fclose(f);
		identity_load(ctx);
		OK(!strcmp(ctx->id.hw_version, hw[i].want) && !strcmp(ctx->id.source, "uci"),
		   "hw_version override '%s' -> '%s'", hw[i].v, ctx->id.hw_version);
	}

	/* nothing of it in the log, even with debug on and identity MEs read */
	loglen = 0;
	logbuf[0] = 0;
	omcid_log_hook = log_hook;
	omcid_debug = 1;
	ctx->cfg.debug = 1;
	ctx->out = out;
	omci_init(ctx);
	req(ctx, MT_MIB_UPLOAD, true, 2, 0, NULL, 0);
	for (unsigned s = 0; s < 854; s++)
		req(ctx, MT_MIB_UPLOAD_NEXT, true, 2, 0, (uint8_t[]){ (uint8_t)(s >> 8), (uint8_t)s }, 2);
	req(ctx, MT_GET, true, 256, 0, (uint8_t[]){ 0xe0, 0 }, 2);
	req(ctx, MT_GET, true, 134, 0, (uint8_t[]){ 0x40, 0 }, 2);
	/* 65530 LOID authentication: answered from the identity (#129) */
	uint8_t *r = req(ctx, MT_GET, true, 0xfffa, 0, (uint8_t[]){ 0x80, 0 }, 2);
	OK(r && r[8] == RC_OK && be16(r + 9) == 0x8000 && !memcmp(r + 11, "CTC ", 4), "65530 operator ID");
	r = req(ctx, MT_GET, true, 0xfffa, 0, (uint8_t[]){ 0x40, 0 }, 2);
	OK(r && r[8] == RC_OK && be16(r + 9) == 0x4000 && !memcmp(r + 11, "lo id", 6) && r[11 + 23] == 0,
	   "65530 LOID");
	r = req(ctx, MT_GET, true, 0xfffa, 0, (uint8_t[]){ 0x20, 0 }, 2);
	OK(r && r[8] == RC_OK && be16(r + 9) == 0x2000 && r[11] == 0, "65530 LOID password (empty)");
	r = req(ctx, MT_SET, true, 0xfffa, 0, (uint8_t[]){ 0x10, 0, 1 }, 3);
	OK(r && r[8] == RC_OK, "65530 authentication status set by the OLT");
	omcid_debug = 0;
	omcid_log_hook = NULL;
	OK(loglen > 1000, "debug log captured (%zu bytes)", loglen);
	OK(!strstr(logbuf, "12 34 56 78") && !strstr(logbuf, "54 45 53 54 12") && !strstr(logbuf, "12345678") &&
	   !strstr(logbuf, "02 10 20 30 40 50") && !strstr(logbuf, "lo id"), "no identity bytes in the debug log");
	omci_free(ctx);
}

/* ------------------------------------------ provisioning from fields */

/* G.988 9.3.13 rule, built from decoded fields */
static void ev_rule(uint8_t *o, unsigned fo_p, unsigned fo_v, unsigned fi_p, unsigned fi_v, unsigned rm,
		    unsigned to_p, unsigned to_v, unsigned ti_p, unsigned ti_v, unsigned ti_tpid)
{
	put32(o, fo_p << 28 | fo_v << 15 | (fo_p == 15 ? 0 : 5u) << 12);
	put32(o + 4, fi_p << 28 | fi_v << 15 | (fi_p == 15 ? 0 : 5u) << 12);
	put32(o + 8, rm << 30 | to_p << 16 | to_v << 3);
	put32(o + 12, ti_p << 16 | ti_v << 3 | ti_tpid);
}

static void set_rule(struct omci_ctx *ctx, const uint8_t *rule)
{
	uint8_t c[18] = { 0x04, 0x00 };

	memcpy(c + 2, rule, 16);
	req(ctx, MT_SET, true, 171, 0x0101, c, sizeof(c));
}

static void test_provisioning(struct omci_ctx *ctx, const char *tmp)
{
	uint8_t c[32], rule[16];
	char path[400], *json = NULL;
	size_t jlen = 0;
	FILE *f;

	setup(ctx, 1);
	ctx->cfg.wan2_vlan = 4052;
	/* T-CONT 0x8001 alloc 267; multicast GEM 2047; unicast GEM 267 */
	req(ctx, MT_SET, true, 262, 0x8001, (uint8_t[]){ 0x80, 0, 0x01, 0x0b }, 4);
	req(ctx, MT_CREATE, true, 268, 0x07ff, (uint8_t[]){ 0x07, 0xff, 0, 0, 2 }, 5);
	req(ctx, MT_CREATE, true, 281, 1, (uint8_t[]){ 0x07, 0xff }, 2);
	memset(c, 0, sizeof(c));
	c[0] = 0x00; c[1] = 0x80;			/* attribute 9: address table */
	put16(c + 2, 2047);
	put32(c + 6, 0xe0000000);
	put32(c + 10, 0xefffffff);
	req(ctx, MT_SET, true, 281, 1, c, 14);
	/* bridge on PPTP 0x0101, mapper 0x1102 -> GEM IW 0x010b */
	req(ctx, MT_CREATE, true, 45, 0x0101, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
	req(ctx, MT_CREATE, true, 47, 0x0101, (uint8_t[]){ 1, 1, 1, 1, 1, 1, 0, 0, 0, 1, 0, 0, 0, 4 }, 14);
	req(ctx, MT_CREATE, true, 171, 0x0101, (uint8_t[]){ 2, 1, 1 }, 3);
	memset(c, 0xff, 18);
	req(ctx, MT_CREATE, true, 130, 0x1102, c, 18);
	req(ctx, MT_CREATE, true, 47, 0x1102, (uint8_t[]){ 1, 1, 2, 3, 0x11, 2, 0, 0, 0, 1 }, 10);
	memset(c, 0, sizeof(c));
	put16(c, 2513);
	c[24] = 0x10;
	c[25] = 1;
	req(ctx, MT_CREATE, true, 84, 0x1102, c, 26);
	req(ctx, MT_CREATE, true, 268, 0x010b, (uint8_t[]){ 0x01, 0x0b, 0x80, 0x01, 3, 0x80, 0x01 }, 7);
	req(ctx, MT_CREATE, true, 266, 0x010b, (uint8_t[]){ 0x01, 0x0b, 5, 0x11, 2, 0, 0, 0, 1 }, 9);
	memset(c, 0, sizeof(c));
	c[0] = 0x7f; c[1] = 0x80;
	for (int i = 0; i < 8; i++)
		put16(c + 2 + 2 * i, 0x010b);
	req(ctx, MT_SET, true, 130, 0x1102, c, 18);
	/* the four service rules: single 4051 -> 2513, untagged -> 2513 p0,
	 * priority-tagged -> 2513, other single tags dropped */
	ev_rule(rule, 15, 4096, 14, 4096, 3, 15, 0, 15, 0, 0);
	set_rule(ctx, rule);
	ev_rule(rule, 15, 0, 8, 4051, 1, 15, 0, 8, 2513, 2);
	set_rule(ctx, rule);
	ev_rule(rule, 15, 0, 15, 4051, 0, 15, 0, 0, 2513, 2);
	set_rule(ctx, rule);
	ev_rule(rule, 15, 0, 8, 0, 1, 15, 0, 8, 2513, 2);
	set_rule(ctx, rule);
	/* multicast: IGMPv3 profile, subscriber config on the bridge port */
	memset(c, 0, sizeof(c));
	c[0] = 3; c[2] = 1; put32(c + 6, 16); c[10] = 2; put32(c + 15, 125); put32(c + 19, 100);
	req(ctx, MT_CREATE, true, 309, 0x0101, c, 26);
	req(ctx, MT_SET, true, 309, 0x0101, (uint8_t[]){ 0x00, 0x02, 1 }, 3);
	req(ctx, MT_CREATE, true, 310, 0x0101, (uint8_t[]){ 0, 1, 1, 0, 0, 0, 0x2d, 0xc6, 0xc0, 1 }, 10);
	req(ctx, MT_SET, true, 0xff19, 0x0101, (uint8_t[]){ 0xc0, 0, 1, 0, 0x81, 0x0f, 0xd3 }, 7);

	struct dp *dp = dp_build(ctx);
	FILE *m = open_memstream(&json, &jlen);

	dp_json(dp, m);
	fclose(m);
	dp_free(dp);
	OK(strstr(json, "\"provisioned\":true") != NULL, "provisioned");
	OK(strstr(json, "{\"router_vid\":4051,\"double_tagged\":false,\"action\":\"translate\",\"network_vid\":2513,"
		      "\"pcp\":\"copy\",\"gem_by_pcp\":[267,267,267,267,267,267,267,267]}") != NULL, "4051 -> 2513 via GEM 267");
	OK(strstr(json, "{\"router_vid\":\"untagged\",\"double_tagged\":false,\"action\":\"push\",\"network_vid\":2513,"
		      "\"pcp\":0") != NULL, "untagged -> push 2513 PCP 0");
	OK(strstr(json, "\"single_tagged\":\"drop\"") != NULL, "other single tags dropped");
	OK(strstr(json, "{\"name\":\"internet\",\"vid\":4051,\"device\":\"pon0.4051\",\"proto\":\"pppoe\",\"omci\":true,"
		      "\"network_vid\":2513}") != NULL, "internet WAN on pon0.4051");
	OK(strstr(json, "{\"name\":\"wan2\",\"vid\":4052,\"device\":\"pon0.4052\",\"proto\":\"dhcp\",\"service\":\"VOIP\","
		      "\"omci\":false") != NULL, "second WAN 4052 listed, not passed by the OLT");
	OK(strstr(json, "\"multicast\":[{\"gem_port\":2047,\"from\":\"224.0.0.0\",\"to\":\"239.255.255.255\"}]") != NULL,
	   "multicast flow");
	OK(strstr(json, "\"multicast_router_vid\":4051") != NULL, "multicast on router VLAN 4051");
	OK(strstr(json, "\"version\":3") && strstr(json, "\"unauthorized_join\":\"forward\""), "IGMPv3 profile");
	snprintf(path, sizeof(path), "%s/datapath-synthetic.json", tmp);
	f = __real_fopen(path, "w");
	if (f) {
		fputs(json, f);
		fclose(f);
	}
	free(json);
}

static void set_rule_on(struct omci_ctx *ctx, uint16_t inst, const uint8_t *rule)
{
	uint8_t c[18] = { 0x04, 0x00 };

	memcpy(c + 2, rule, 16);
	req(ctx, MT_SET, true, 171, inst, c, sizeof(c));
}

/* default drop rules for untagged, single- and double-tagged frames */
static void default_drops(struct omci_ctx *ctx, uint16_t inst)
{
	uint8_t rule[16];

	ev_rule(rule, 15, 4096, 14, 4096, 3, 15, 0, 15, 0, 0);
	set_rule_on(ctx, inst, rule);
	ev_rule(rule, 14, 4096, 14, 4096, 3, 15, 0, 15, 0, 0);
	set_rule_on(ctx, inst, rule);
	ev_rule(rule, 15, 4096, 15, 4096, 3, 15, 0, 15, 0, 0);
	set_rule_on(ctx, inst, rule);
}

/*
 * An OLT that builds a bridge on every LAN port's PPTP (no GEM port, only
 * default drop rules) and the service bridge on the VEIP: the router's
 * WAN is the VEIP one, although the configured router UNI (PPTP 1) has a
 * bridge port too.
 */
static void test_veip_service(struct omci_ctx *ctx)
{
	uint8_t c[32], rule[16];
	char *json = NULL;
	size_t jlen = 0;

	setup(ctx, 1);
	/* T-CONT 0x8001 alloc 300, unicast GEM 300 */
	req(ctx, MT_SET, true, 262, 0x8001, (uint8_t[]){ 0x80, 0, 0x01, 0x2c }, 4);
	req(ctx, MT_CREATE, true, 268, 0x012c, (uint8_t[]){ 0x01, 0x2c, 0x80, 0x01, 3, 0x80, 0x01 }, 7);
	/* LAN 1's bridge: PPTP port only, default drops */
	req(ctx, MT_CREATE, true, 45, 0x0101, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
	req(ctx, MT_CREATE, true, 47, 0x0101, (uint8_t[]){ 1, 1, 1, 1, 1, 1, 0, 0, 0, 1 }, 10);
	req(ctx, MT_CREATE, true, 171, 0x0101, (uint8_t[]){ 2, 1, 1 }, 3);
	default_drops(ctx, 0x0101);
	/* the service bridge on the VEIP: mapper 0x0001 -> GEM IW 0x012c, VLAN 100 */
	req(ctx, MT_CREATE, true, 45, 0x0e01, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
	req(ctx, MT_CREATE, true, 47, 0x0e01, (uint8_t[]){ 0x0e, 0x01, 1, 11, 0x0e, 0x01, 0, 0, 0, 1 }, 10);
	req(ctx, MT_CREATE, true, 171, 0x0e01, (uint8_t[]){ 10, 0x0e, 0x01 }, 3);
	default_drops(ctx, 0x0e01);
	memset(c, 0xff, 18);
	req(ctx, MT_CREATE, true, 130, 0x0001, c, 18);
	req(ctx, MT_CREATE, true, 47, 0x0001, (uint8_t[]){ 0x0e, 0x01, 0x81, 3, 0, 1, 0, 0, 0, 1 }, 10);
	memset(c, 0, sizeof(c));
	put16(c, 100);
	c[24] = 0x10;
	c[25] = 1;
	req(ctx, MT_CREATE, true, 84, 0x0001, c, 26);
	req(ctx, MT_CREATE, true, 266, 0x012c, (uint8_t[]){ 0x01, 0x2c, 5, 0, 1, 0, 0, 0, 1 }, 9);
	memset(c, 0, sizeof(c));
	c[0] = 0x7f; c[1] = 0x80;
	for (int i = 0; i < 8; i++)
		put16(c + 2 + 2 * i, 0x012c);
	req(ctx, MT_SET, true, 130, 0x0001, c, 18);
	/* single-tagged 100 passes as 100 */
	ev_rule(rule, 15, 0, 8, 100, 1, 15, 0, 8, 100, 2);
	set_rule_on(ctx, 0x0e01, rule);

	struct dp *dp = dp_build(ctx);
	FILE *m = open_memstream(&json, &jlen);

	dp_json(dp, m);
	fclose(m);
	dp_free(dp);
	OK(strstr(json, "\"uni\":3585,\"bridge\":3585,") != NULL, "VEIP service bridge, not LAN 1's GEM-less bridge");
	OK(strstr(json, "\"router_vid\":\"any\",\"double_tagged\":false,\"action\":\"drop\"") != NULL &&
	   strstr(json, "\"action\":\"transparent\"") == NULL, "default rules the OLT set to drop stay drop");
	OK(strstr(json, "{\"router_vid\":100,\"double_tagged\":false,\"action\":\"translate\",\"network_vid\":100,"
		      "\"pcp\":\"copy\",\"gem_by_pcp\":[300,300,300,300,300,300,300,300]}") != NULL, "VLAN 100 via GEM 300");
	OK(strstr(json, "{\"name\":\"internet\",\"vid\":100,\"device\":\"pon0.100\",\"proto\":\"pppoe\",\"omci\":true,")
	   != NULL, "internet WAN on pon0.100, passed by the OLT");
	OK(!strstr(json, "filter_vid"), "no hint when a rule names the VLAN");
	free(json);

	/*
	 * Issue #75 (BSNL): a transparent service. The OLT names only
	 * untagged frames and leaves the single-tagged default rule as the
	 * ONU creates it (G.988: pass); the router tags its own VLAN (PPPoE
	 * on 977), which the ANI side's VLAN filter lists. Frames tagged 977
	 * must get the service GEM port; the second time the OLT writes the
	 * default rule as "pass" itself.
	 */
	for (int pass_written = 0; pass_written < 2; pass_written++) {
		setup(ctx, 1);
		req(ctx, MT_SET, true, 262, 0x8001, (uint8_t[]){ 0x80, 0, 0x00, 0x9e }, 4);
		req(ctx, MT_CREATE, true, 268, 0x009e, (uint8_t[]){ 0x00, 0x9e, 0x80, 0x01, 3, 0x80, 0x01 }, 7);
		req(ctx, MT_CREATE, true, 45, 0x0e01, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
		req(ctx, MT_CREATE, true, 47, 0x0e01, (uint8_t[]){ 0x0e, 0x01, 1, 11, 0x0e, 0x01, 0, 0, 0, 1 }, 10);
		req(ctx, MT_CREATE, true, 171, 0x0e01, (uint8_t[]){ 10, 0x0e, 0x01 }, 3);
		memset(c, 0xff, 18);
		req(ctx, MT_CREATE, true, 130, 0x0001, c, 18);
		req(ctx, MT_CREATE, true, 47, 0x0001, (uint8_t[]){ 0x0e, 0x01, 0x81, 3, 0, 1, 0, 0, 0, 1 }, 10);
		memset(c, 0, sizeof(c));
		put16(c, 977);
		c[24] = 0x10;
		c[25] = 1;
		req(ctx, MT_CREATE, true, 84, 0x0001, c, 26);
		req(ctx, MT_CREATE, true, 266, 0x009e, (uint8_t[]){ 0x00, 0x9e, 5, 0, 1, 0, 0, 0, 1 }, 9);
		memset(c, 0, sizeof(c));
		c[0] = 0x7f; c[1] = 0x80;
		for (int i = 0; i < 8; i++)
			put16(c + 2 + 2 * i, 0x009e);
		req(ctx, MT_SET, true, 130, 0x0001, c, 18);
		/* untagged: do not filter, do not tag */
		ev_rule(rule, 15, 4096, 15, 4096, 0, 15, 0, 15, 0, 0);
		set_rule_on(ctx, 0x0e01, rule);
		if (pass_written) {
			ev_rule(rule, 15, 4096, 14, 4096, 0, 15, 0, 15, 0, 0);
			set_rule_on(ctx, 0x0e01, rule);
		}
		dp = dp_build(ctx);
		json = NULL;
		m = open_memstream(&json, &jlen);
		dp_json(dp, m);
		fclose(m);
		dp_free(dp);
		OK(strstr(json, "{\"router_vid\":\"any\",\"double_tagged\":false,\"action\":\"transparent\",\"network_vid\":4096,"
			      "\"pcp\":\"copy\",\"gem_by_pcp\":[158,158,158,158,158,158,158,158]}") != NULL,
		   "#75: tags the OLT names nowhere pass on GEM 158 (default rule %s)", pass_written ? "written as pass" : "left alone");
		OK(strstr(json, "{\"router_vid\":\"untagged\",\"double_tagged\":false,\"action\":\"transparent\",\"network_vid\":null,"
			      "\"pcp\":\"copy\",\"gem_by_pcp\":[158,158,158,158,158,158,158,158]}") != NULL, "#75: untagged passes on GEM 158");
		OK(strstr(json, "{\"name\":\"internet\",\"vid\":null,\"device\":\"pon0\",\"proto\":\"pppoe\",\"omci\":true,") != NULL,
		   "#75: no Internet VLAN learned (the router's own VLAN is kept)");
		OK(strstr(json, "\"filter_vid\":977}") != NULL, "#75: the VLAN the OLT filters for, as a hint");
		free(json);
	}

	/* no bridge has a GEM port yet: the configured router UNI, as before */
	setup(ctx, 1);
	req(ctx, MT_CREATE, true, 45, 0x0101, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
	req(ctx, MT_CREATE, true, 47, 0x0101, (uint8_t[]){ 1, 1, 1, 1, 1, 1, 0, 0, 0, 1 }, 10);
	req(ctx, MT_CREATE, true, 45, 0x0e01, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
	req(ctx, MT_CREATE, true, 47, 0x0e01, (uint8_t[]){ 0x0e, 0x01, 1, 11, 0x0e, 0x01, 0, 0, 0, 1 }, 10);
	dp = dp_build(ctx);
	json = NULL;
	m = open_memstream(&json, &jlen);
	dp_json(dp, m);
	fclose(m);
	dp_free(dp);
	OK(strstr(json, "\"uni\":257,\"bridge\":257,") != NULL, "no GEM port anywhere: the configured router UNI");
	free(json);

	/*
	 * Per-PCP identity rules on one VLAN (e.g. JioFiber VLAN 1015 with
	 * PCP 0,4,5,6,7 mapped to separate GEMs/T-CONTs): must stay pcp:"copy"
	 * rather than collapsing into fixed pcp:7 from the last rule.
	 */
	setup(ctx, 1);
	for (int i = 0; i < 5; i++) {
		uint16_t id = (uint16_t)(366 + i), tc = (uint16_t)(0x8001 + i);

		req(ctx, MT_SET, true, 262, tc, (uint8_t[]){ 0x80, 0, id >> 8, id & 0xff }, 4);
		req(ctx, MT_CREATE, true, 268, id,
		    (uint8_t[]){ id >> 8, id & 0xff, tc >> 8, tc & 0xff, 3, tc >> 8, tc & 0xff }, 7);
	}
	req(ctx, MT_CREATE, true, 45, 0x0401, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
	req(ctx, MT_CREATE, true, 47, 0x0e01, (uint8_t[]){ 0x04, 0x01, 1, 11, 0x0e, 0x01, 0, 0, 0, 1 }, 10);
	req(ctx, MT_CREATE, true, 171, 0x0e01, (uint8_t[]){ 10, 0x0e, 0x01 }, 3);
	default_drops(ctx, 0x0e01);
	memset(c, 0xff, 18);
	req(ctx, MT_CREATE, true, 130, 0x0001, c, 18);
	req(ctx, MT_CREATE, true, 47, 0x0001, (uint8_t[]){ 0x04, 0x01, 0x81, 3, 0, 1, 0, 0, 0, 1 }, 10);
	memset(c, 0, sizeof(c));
	put16(c, 1015);
	c[24] = 0x10;
	c[25] = 1;
	req(ctx, MT_CREATE, true, 84, 0x0001, c, 26);
	for (int i = 0; i < 5; i++) {
		uint16_t id = (uint16_t)(366 + i);

		req(ctx, MT_CREATE, true, 266, id, (uint8_t[]){ id >> 8, id & 0xff, 5, 0, 1, 0, 0, 0, 1 }, 9);
	}
	memset(c, 0xff, 18);
	c[0] = 0x7f; c[1] = 0x80;
	put16(c + 2 + 2 * 0, 366);
	put16(c + 2 + 2 * 4, 367);
	put16(c + 2 + 2 * 5, 368);
	put16(c + 2 + 2 * 6, 369);
	put16(c + 2 + 2 * 7, 370);
	req(ctx, MT_SET, true, 130, 0x0001, c, 18);
	const int pcps[5] = { 0, 4, 5, 6, 7 };
	for (int i = 0; i < 5; i++) {
		ev_rule(rule, 15, 0, pcps[i], 1015, 1, 15, 0, pcps[i], 1015, 2);
		set_rule_on(ctx, 0x0e01, rule);
	}
	dp = dp_build(ctx);
	json = NULL;
	m = open_memstream(&json, &jlen);
	dp_json(dp, m);
	fclose(m);
	dp_free(dp);
	OK(strstr(json, "{\"router_vid\":1015,\"double_tagged\":false,\"action\":\"translate\",\"network_vid\":1015,"
		      "\"pcp\":\"copy\",\"gem_by_pcp\":[366,0,0,0,367,368,369,370]}") != NULL,
	   "per-PCP identity rules keep pcp:\"copy\" instead of forcing pcp:7");
	free(json);
}

/* one ANI bridge port on BRIDGE: mapper ID -> GEM GEM, its VLAN filter lists VID
 * with forward operation OP */
static void ani_port(struct omci_ctx *ctx, uint8_t bridge, uint8_t id, uint16_t gem, uint16_t vid, uint8_t op)
{
	uint8_t c[32];

	req(ctx, MT_CREATE, true, 268, id, (uint8_t[]){ gem >> 8, gem & 0xff, 0x80, 0x01, 3, 0x80, 0x01 }, 7);
	req(ctx, MT_CREATE, true, 266, id, (uint8_t[]){ 0, id, 5, 0, id, 0, 0, 0, 1 }, 9);
	memset(c, 0xff, 18);
	req(ctx, MT_CREATE, true, 130, id, c, 18);
	memset(c, 0, sizeof(c));
	c[0] = 0x7f; c[1] = 0x80;
	for (int i = 0; i < 8; i++)
		put16(c + 2 + 2 * i, id);
	req(ctx, MT_SET, true, 130, id, c, 18);
	req(ctx, MT_CREATE, true, 47, id, (uint8_t[]){ 0, bridge, id, 3, 0, id, 0, 0, 0, 1 }, 10);
	memset(c, 0, sizeof(c));
	put16(c, vid);
	c[24] = op;
	c[25] = 1;
	req(ctx, MT_CREATE, true, 84, id, c, 26);
}

static char *dp_text(struct omci_ctx *ctx)
{
	char *json = NULL;
	size_t len = 0;
	struct dp *dp = dp_build(ctx);
	FILE *m = open_memstream(&json, &len);

	dp_json(dp, m);
	fclose(m);
	dp_free(dp);
	return json;
}

/*
 * g2425g-openwrt#191 (Airtel): VLAN 100 has a rule on the UNI, the voice VLAN
 * 660 only a GEM port with a VLAN filter. Numbers as in the report.
 */
static void test_ani_only_vlan(struct omci_ctx *ctx)
{
	static const char v660[] = "{\"router_vid\":660,\"double_tagged\":false,\"action\":\"transparent\",\"network_vid\":660,"
		"\"pcp\":\"copy\",\"gem_by_pcp\":[3983,3983,3983,3983,3983,3983,3983,3983]}";
	uint8_t rule[16];
	char *json;

	for (int k = 0; k < 6; k++) {
		/* 0: as reported, 1: voice port on a bridge of its own, 2: another
		 * forward operation, 3: a rule drops 660, 4: a rule translates to
		 * 660, 5: the default rule passes tagged frames */
		setup(ctx, 1);
		ctx->cfg.wan2_vlan = 4052;
		req(ctx, MT_SET, true, 262, 0x8001, (uint8_t[]){ 0x80, 0, 0x02, 0x06 }, 4);
		req(ctx, MT_CREATE, true, 45, 1, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
		req(ctx, MT_CREATE, true, 45, 2, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
		req(ctx, MT_CREATE, true, 47, 0x0101, (uint8_t[]){ 0, 1, 1, 1, 1, 1, 0, 0, 0, 1 }, 10);
		req(ctx, MT_CREATE, true, 171, 0x0101, (uint8_t[]){ 2, 1, 1 }, 3);
		default_drops(ctx, 0x0101);
		/* the voice port first: the order must not matter */
		ani_port(ctx, k == 1 ? 2 : 1, 3, 3983, 660, k == 2 ? 0x05 : 0x10);
		ani_port(ctx, 1, 2, 3984, 100, 0x10);
		if (k == 4)
			ev_rule(rule, 15, 0, 8, 100, 1, 15, 0, 8, 660, 2);
		else
			ev_rule(rule, 15, 0, 8, 100, 1, 15, 0, 8, 100, 2);
		set_rule_on(ctx, 0x0101, rule);
		if (k == 3) {
			ev_rule(rule, 15, 0, 8, 660, 3, 15, 0, 15, 0, 0);
			set_rule_on(ctx, 0x0101, rule);
		}
		if (k == 5) {
			ev_rule(rule, 15, 4096, 14, 4096, 0, 15, 0, 15, 0, 0);
			set_rule_on(ctx, 0x0101, rule);
		}
		json = dp_text(ctx);
		OK((strstr(json, v660) != NULL) == (k < 2), "#191: VLAN 660 %s (case %d)", k < 2 ? "goes out on its own GEM port" : "is left as the OLT's rules have it", k);
		OK(strstr(json, "{\"name\":\"internet\",\"vid\":100,\"device\":\"pon0.100\"") != NULL, "#191: the Internet stays on VLAN 100 (case %d)", k);
		if (k < 2)
			OK(strstr(json, "{\"router_vid\":100,\"double_tagged\":false,\"action\":\"translate\",\"network_vid\":100,"
				"\"pcp\":\"copy\",\"gem_by_pcp\":[3984,3984,3984,3984,3984,3984,3984,3984]}") != NULL &&
			   strstr(json, "\"router_vid\":\"any\",\"double_tagged\":false,\"action\":\"drop\"") != NULL,
			   "#191: VLAN 100 and the default drop are as before (case %d)", k);
		OK(strstr(json, "\"vid\":4052,\"device\":\"pon0.4052\",\"proto\":\"dhcp\",\"service\":\"VOIP\",\"omci\":false") != NULL || k == 5,
		   "#191: no other VLAN is let through (case %d)", k);
		free(json);
	}
}

/*
 * g2425g-openwrt#191, a second Airtel line: no rule names a VLAN, the default
 * rules pass everything, and VLANs 100 and 660 each have a GEM port whose VLAN
 * filter lists them. The default rule has the first port; the other VLAN needs
 * a rule for its own.
 */
static void test_ani_vlan_transparent(struct omci_ctx *ctx)
{
	static const char r100[] = "{\"router_vid\":100,\"double_tagged\":false,\"action\":\"transparent\",\"network_vid\":100,"
		"\"pcp\":\"copy\",\"gem_by_pcp\":[185,185,185,185,185,185,185,185]}";
	static const char r660[] = "{\"router_vid\":660,\"double_tagged\":false,\"action\":\"transparent\",\"network_vid\":660,"
		"\"pcp\":\"copy\",\"gem_by_pcp\":[186,186,186,186,186,186,186,186]}";
	static const char any[] = "{\"router_vid\":\"any\",\"double_tagged\":false,\"action\":\"transparent\",\"network_vid\":4096,"
		"\"pcp\":\"copy\",\"gem_by_pcp\":[%d,%d,%d,%d,%d,%d,%d,%d]}";
	uint8_t rule[16];
	char want[256], *json;

	for (int k = 0; k < 4; k++) {
		/* 0: as reported, 1: the voice port first, 2: another forward
		 * operation on it, 3: voice port on a bridge of its own */
		int g = k == 1 ? 186 : 185;

		setup(ctx, 1);
		req(ctx, MT_SET, true, 262, 0x8001, (uint8_t[]){ 0x80, 0, 0x02, 0x06 }, 4);
		req(ctx, MT_CREATE, true, 45, 1, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
		req(ctx, MT_CREATE, true, 45, 2, (uint8_t[]){ 0, 0, 0, 0x80, 0, 0x14, 0, 2, 0, 0x0f }, 10);
		req(ctx, MT_CREATE, true, 47, 0x0101, (uint8_t[]){ 0, 1, 1, 1, 1, 1, 0, 0, 0, 1 }, 10);
		req(ctx, MT_CREATE, true, 171, 0x0101, (uint8_t[]){ 2, 1, 1 }, 3);
		ev_rule(rule, 15, 4096, 15, 4096, 0, 15, 0, 15, 0, 0);
		set_rule_on(ctx, 0x0101, rule);
		ev_rule(rule, 15, 4096, 14, 4096, 0, 15, 0, 15, 0, 0);
		set_rule_on(ctx, 0x0101, rule);
		if (k == 1)
			ani_port(ctx, 1, 3, 186, 660, 0x10);
		ani_port(ctx, 1, 2, 185, 100, 0x10);
		if (k != 1)
			ani_port(ctx, k == 3 ? 2 : 1, 3, 186, 660, k == 2 ? 0x05 : 0x10);
		json = dp_text(ctx);
		snprintf(want, sizeof(want), any, g, g, g, g, g, g, g, g);
		OK(strstr(json, want) != NULL, "#191: the default rule keeps the first GEM port (case %d)", k);
		OK((strstr(json, r660) != NULL) == (k == 0 || k == 3), "#191: VLAN 660 past a default pass rule (case %d)", k);
		OK((strstr(json, r100) != NULL) == (k == 1), "#191: VLAN 100 past a default pass rule (case %d)", k);
		OK(strstr(json, "{\"name\":\"internet\",\"vid\":null,\"device\":\"pon0\"") != NULL,
		   "#191: these VLANs don't decide the Internet connection (case %d)", k);
		free(json);
	}
}

/* system() is wrapped; the identity test needs a real mkdir -p */
int __real_system(const char *c);
int __real_system_helper(const char *c)
{
	return __real_system(c);
}

/* load ROOT/etc/config/g2425g-omci (written from TEXT) into *cfg */
static void load_text(struct omci_ctx *c, const char *root, const char *text)
{
	char d[300], path[350];
	FILE *f;

	snprintf(d, sizeof(d), "%.150s/etc", root);
	mkdir(root, 0700);
	mkdir(d, 0700);
	snprintf(d, sizeof(d), "%.150s/etc/config", root);
	mkdir(d, 0700);
	snprintf(path, sizeof(path), "%s/g2425g-omci", d);
	f = fopen(path, "w");
	if (f) {
		fputs(text, f);
		fclose(f);
	}
	memset(c, 0, sizeof(*c));
	snprintf(c->cfg.root, sizeof(c->cfg.root), "%.150s", root);
	config_load(c);
}

/* option mib: the board's name, its name of before, and anything else */
static void test_mib_names(const char *tmp)
{
	static const struct { const char *v; int want; } t[] = {
		{ "rh821gwv", MIB_RH821GWV }, { "rh802w", MIB_RH821GWV }, { "g2425g", MIB_G2425G },
	};
	static struct omci_ctx c;
	char root[160], text[100];

	snprintf(root, sizeof(root), "%.140s/mibname", tmp);
	for (size_t i = 0; i < sizeof(t) / sizeof(t[0]); i++) {
		snprintf(text, sizeof(text), "config profile 'profile'\n\toption mib '%s'\n", t[i].v);
		load_text(&c, root, text);
		OK(c.cfg.mib == t[i].want, "option mib '%s'", t[i].v);
	}
}

/* The C defaults (config_defaults()) are the source; the shipped
 * files/g2425g-omci.config only shows them. Loaded as shipped, and with
 * every documented default ("\t#option", "\t#list") switched on, it must
 * give exactly config_defaults(); and those are the values the OLT and the
 * router have always seen. */
static void test_shipped_config(const char *tmp, const char *here)
{
	static struct omci_ctx c;
	static char text[16384], on[16384];
	struct config want;
	char path[400], root[160];
	size_t n = 0, m = 0;
	FILE *f;

	snprintf(path, sizeof(path), "%s/../files/g2425g-omci.config", here);
	f = fopen(path, "r");
	OK(f != NULL, "read %s", path);
	if (!f)
		return;
	n = fread(text, 1, sizeof(text) - 1, f);
	fclose(f);
	text[n] = 0;
	/* switch the documented defaults on: "\t#option" -> "\toption" */
	for (size_t i = 0; i < n; i++) {
		if ((i == 0 || text[i - 1] == '\n') && text[i] == '\t' && text[i + 1] == '#' &&
		    (!strncmp(text + i + 2, "option ", 7) || !strncmp(text + i + 2, "list ", 5))) {
			on[m++] = '\t';
			i++;
			continue;
		}
		on[m++] = text[i];
	}
	on[m] = 0;
	OK(m < n, "the shipped config documents its defaults as #option lines");

	config_defaults(&want);
	/* (the second VLAN's number: the documented config below pins it) */
	OK(want.wan2_vlan > 0 && !strcmp(want.wan2_proto, "dhcp") && !strcmp(want.wan2_service, "VOIP") &&
	   want.internet_vlan == -1 && !strcmp(want.internet_proto, "pppoe"), "WAN defaults");
	OK(!strcmp(want.lan_ifname[0], "lan1") && !strcmp(want.lan_ifname[NLAN - 1], "lan4"), "LAN ports lan1..lan4");
	OK(!strcmp(want.model, "G-2425G-A") && want.nrouter_uni == 1 && want.router_uni[0] == 0x0101 &&
	   want.alarm_wan_down_bit == 0 && want.alarm_auth_fail_bit == 2 && want.capture_max == 64u << 20,
	   "profile defaults");
	OK(!strcmp(want.sw[0].version, "3FE49362IJJK17") && want.sw[0].committed && want.sw[0].active &&
	   want.sw[0].valid && !strcmp(want.sw[1].version, "3FE49362IJJK06") && !want.sw[1].active &&
	   want.sw[1].valid && !want.sw[2].valid && !want.sw[5].valid, "software image defaults");
	OK(!strcmp(want.state_dir, OMCI_STATE_DIR) && want.apply && want.reboot_action && want.omci_me_quirk &&
	   want.unknown_accept && want.download_policy && want.config_images, "policy defaults");

	for (int pass = 0; pass < 2; pass++) {
		snprintf(root, sizeof(root), "%.140s/cfgroot%d", tmp, pass);
		load_text(&c, root, pass ? on : text);
		/* the test root moves these two; everything else must match */
		memcpy(c.cfg.root, want.root, sizeof(want.root));
		memcpy(c.cfg.state_dir, want.state_dir, sizeof(want.state_dir));
		OK(!memcmp(&c.cfg, &want, sizeof(want)), "%s config = config_defaults()",
		   pass ? "documented" : "shipped");
	}
}

/* the RH821GWV-DG's MIB: counts and values from its stock firmware's log */
static void test_rh821gwv_mib(void)
{
	static struct omci_ctx c;
	unsigned n[4] = { 0 };
	struct me *m;

	memset(&c, 0, sizeof(c));
	config_defaults(&c.cfg);
	c.cfg.mib = MIB_RH821GWV;
	c.cfg.product_code = 0x1f5c;
	snprintf(c.cfg.onu_vendor, sizeof(c.cfg.onu_vendor), "ABCD");
	mib_build_default(&c);
	for (m = c.head; m; m = m->next) {
		n[0] += m->cls == 11;
		n[1] += m->cls == 262;
		n[2] += m->cls == 277;
		n[3] += m->cls >= 0xff00 && !(m->c && m->c->flags & C_NOUPLOAD);
	}
	OK(n[0] == 2 && n[1] == 15 && n[2] == 136, "rh821gwv: 2 Ethernet UNIs, 15 T-CONTs, 136 queues");
	OK(!n[3], "rh821gwv: no Nokia vendor ME in the upload");
	OK(me_find(&c, 262, 0x8000) && !me_find(&c, 262, 0x800f), "rh821gwv: T-CONTs from 0x8000");
	m = me_find(&c, 277, 0x8077);
	OK(m && me_uint(m, 5) == 0x800e0000u && me_uint(m, 2) == 4, "rh821gwv: last upstream queue");
	m = me_find(&c, 257, 0);
	OK(m && me_uint(m, 2) == 0x1f5c && me_uint(m, 1) == 0xa0, "rh821gwv: product code, OMCC version");
	m = me_find(&c, 256, 0);
	OK(m && !memcmp(me_attr(m, 0), "ABCD", 4), "rh821gwv: ONU-G vendor ID of its own");
	OK(!me_find(&c, 7, 2), "rh821gwv: two software images");
	omci_free(&c);
}

int main(int argc, char **argv)
{
	static struct omci_ctx ctx;
	const char *tmp = argc > 1 ? argv[1] : "/tmp";
	const char *nontmp = argc > 2 ? argv[2] : ".";

	test_ram_open_write(tmp, nontmp);
	test_swdl(&ctx);
	if (tmpfs_dir(argc > 3 ? argv[3] : tmp))
		test_cfgimg(&ctx, argc > 3 ? argv[3] : tmp);
	else
		printf("note: no tmpfs directory, configuration-image storage not tested\n");
	test_protocol(&ctx);
	test_alarms(&ctx);
	test_provisioning(&ctx, tmp);
	test_veip_service(&ctx);
	test_ani_only_vlan(&ctx);
	test_ani_vlan_transparent(&ctx);
	omci_free(&ctx);
	test_rh821gwv_mib();
	test_identity(&ctx, tmp);
	test_mib_names(tmp);
	test_shipped_config(tmp, nontmp);
	printf("unit: %d passed, %d failed (write-opens recorded: %u, all by the ram_open_write tests; exec attempts: %u)\n", passed, failed, nwrites,
	       nexec);
	return failed ? 1 : 0;
}
