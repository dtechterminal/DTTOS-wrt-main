// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * cryptdrive: encrypted USB drives (LUKS2) for the web UI (luci-cortex
 * cortex-crypt). The few things that it needs of libcryptsetup, in one program.
 *
 *   info DEV            what the header says, as JSON
 *   format DEV LABEL    erase the drive's ends and make a LUKS2 header. Password on stdin
 *   open DEV NAME       /dev/mapper/NAME. Password or key on stdin
 *   close NAME          also when the drive is gone
 *   passwd DEV          old password, NUL, new password on stdin
 *   add DEV             password, NUL, a further key on stdin: the router's own
 *   drop DEV            a key on stdin: it opens the drive no more
 *
 * A password is never an argument: everybody can read those. Exit codes: 0, 2 wrong
 * password, 3 the drive asks for more memory than there is, 4 no LUKS, 5 in use,
 * 6 the kernel has no dm-crypt, 1 anything else. What went wrong is on stderr.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <libcryptsetup.h>
#include <linux/fs.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <unistd.h>

enum { OK, FAIL, WRONG, MEMORY, NO_LUKS, BUSY, KERNEL };

/* what the crypto engine (EIP-93) does fastest: AES-128 in XTS (two keys),
   4,096 bytes at a time. On 512 it loses most of it */
#define CIPHER "aes"
#define MODE "xts-plain64"
#define KEY_BYTES 32
#define SECTOR 4096
/* Argon2 makes guessing expensive with memory. The routers have 256 MB and up */
#define KDF_KB (32 * 1024)
#define KDF_MS 2000
/* the router's own key is random, 64 bytes: nothing to guess, so no time is spent on it */
#define OWN_ITERATIONS 1000

#define INPUT_MAX 1024
#define END (1024 * 1024)

static char in[INPUT_MAX + 1];
static size_t in_len;

static void note(int level, const char *msg, void *p)
{
	(void)p;
	if (level == CRYPT_LOG_ERROR)
		fprintf(stderr, "%s", msg);
}

static int say(int code, const char *what)
{
	fprintf(stderr, "%s\n", what);
	return code;
}

static int result(int r)
{
	if (r >= 0)
		return OK;
	if (r == -EPERM)
		return WRONG;
	if (r == -ENOMEM)
		return MEMORY;
	if (r == -EBUSY)
		return BUSY;
	if (r == -ENOTSUP || r == -ENODEV)
		return KERNEL;
	return FAIL;
}

static int input(void)
{
	ssize_t n;

	while (in_len < INPUT_MAX && (n = read(0, in + in_len, INPUT_MAX - in_len)) != 0) {
		if (n < 0 && errno == EINTR)
			continue;
		if (n < 0)
			return -1;
		in_len += n;
	}
	return in_len && in_len < INPUT_MAX ? 0 : -1;
}

/* the second part of the input, after a NUL */
static char *second(size_t *n)
{
	char *p = memchr(in, 0, in_len);

	if (!p || p == in || p + 1 == in + in_len)
		return NULL;
	*n = in + in_len - p - 1;
	in_len = p - in;
	return p + 1;
}

static int load(struct crypt_device **cd, const char *dev)
{
	int r = crypt_init(cd, dev);

	if (r < 0)
		return say(result(r), "the drive cannot be read");
	crypt_set_log_callback(*cd, note, NULL);
	/* no dependency on the kernel's key service */
	crypt_volume_key_keyring(*cd, 0);
	r = crypt_load(*cd, CRYPT_LUKS, NULL);
	return r < 0 ? NO_LUKS : OK;
}

/* two thirds of what is free: the router goes on working meanwhile */
static unsigned long memory_kb(void)
{
	unsigned long kb = 0;
	char line[128];
	FILE *f = fopen("/proc/meminfo", "r");

	while (f && fgets(line, sizeof(line), f))
		if (sscanf(line, "MemAvailable: %lu", &kb) == 1)
			break;
	if (f)
		fclose(f);
	return kb / 3 * 2;
}

static int slots(struct crypt_device *cd)
{
	return crypt_keyslot_max(crypt_get_type(cd));
}

static int used(struct crypt_device *cd, int slot)
{
	crypt_keyslot_info i = crypt_keyslot_status(cd, slot);

	return i == CRYPT_SLOT_ACTIVE || i == CRYPT_SLOT_ACTIVE_LAST;
}

static unsigned long needs_kb(struct crypt_device *cd, int slot)
{
	struct crypt_pbkdf_type k = { 0 };

	return crypt_keyslot_get_pbkdf(cd, slot, &k) < 0 ? 0 : k.max_memory_kb;
}

/* The slot that a password opens; NAME: and open the drive. One slot after the
   other, never one that takes more memory than there is: a PC may ask for 1 GB */
static int unlock(struct crypt_device *cd, const char *name, const char *key, size_t len, int *slot)
{
	unsigned long have = memory_kb();
	int big = 0, r;

	for (int i = 0; i < slots(cd); i++) {
		if (!used(cd, i))
			continue;
		if (needs_kb(cd, i) > have) {
			big = 1;
			continue;
		}
		r = crypt_activate_by_passphrase(cd, name, i, key, len, 0);
		if (r >= 0) {
			*slot = r;
			return OK;
		}
		if (r != -EPERM && r != -ENOENT)
			return result(r);
	}
	return big ? MEMORY : WRONG;
}

static void text(const char *s)
{
	for (putchar('"'); s && *s; s++)
		if (*s == '"' || *s == '\\' || (unsigned char)*s < 0x20)
			printf("\\u%04x", (unsigned char)*s);
		else
			putchar(*s);
	putchar('"');
}

static int info(struct crypt_device *cd)
{
	unsigned long least = 0, kb;
	int n = 0;

	for (int i = 0; i < slots(cd); i++)
		if (used(cd, i)) {
			kb = needs_kb(cd, i);
			if (!n++ || kb < least)
				least = kb;
		}
	printf("{ \"type\": "); text(crypt_get_type(cd));
	printf(", \"uuid\": "); text(crypt_get_uuid(cd));
	printf(", \"label\": "); text(crypt_get_label(cd));
	printf(", \"cipher\": \"%s-%s\", \"key_bits\": %d, \"sector\": %d, \"slots\": %d, \"memory_kb\": %lu, \"free_kb\": %lu }\n",
		crypt_get_cipher(cd), crypt_get_cipher_mode(cd), crypt_get_volume_key_size(cd) * 8, crypt_get_sector_size(cd), n, least, memory_kb());
	return OK;
}

static int kdf(struct crypt_device *cd, int own)
{
	struct crypt_pbkdf_type slow = { .type = CRYPT_KDF_ARGON2ID, .hash = "sha256", .time_ms = KDF_MS, .max_memory_kb = KDF_KB, .parallel_threads = 1 };
	struct crypt_pbkdf_type quick = { .type = CRYPT_KDF_PBKDF2, .hash = "sha256", .iterations = OWN_ITERATIONS, .flags = CRYPT_PBKDF_NO_BENCHMARK };

	return crypt_set_pbkdf_type(cd, own ? &quick : &slow);
}

/* the old partition tables and filesystems go: one at the start, GPT's copy at the end */
static int wipe(const char *dev, unsigned long long *size)
{
	struct stat st;
	char *zero;
	int fd, r = OK;

	/* a drive that is mounted cannot be opened like this */
	fd = open(dev, O_RDWR | O_EXCL | O_CLOEXEC);
	if (fd < 0)
		return say(errno == EBUSY ? BUSY : FAIL, strerror(errno));
	if (fstat(fd, &st) || (S_ISBLK(st.st_mode) ? ioctl(fd, BLKGETSIZE64, size) : (*size = st.st_size, 0))) {
		close(fd);
		return say(FAIL, "the size of the drive cannot be read");
	}
	zero = calloc(1, END);
	if (!zero || *size < 64ULL * END)
		r = say(FAIL, "the drive is too small");
	else if (pwrite(fd, zero, END, 0) != END || pwrite(fd, zero, END, *size - END) != END || fsync(fd))
		r = say(FAIL, "the drive cannot be written");
	else if (S_ISBLK(st.st_mode))
		ioctl(fd, BLKRRPART);
	free(zero);
	close(fd);
	return r;
}

static int format(const char *dev, const char *label)
{
	struct crypt_params_luks2 p = { .sector_size = SECTOR, .label = label };
	struct crypt_device *cd = NULL;
	unsigned long long size;
	int r = wipe(dev, &size);

	if (r)
		return r;
	if (size % SECTOR)
		p.sector_size = 512;
	r = crypt_init(&cd, dev);
	if (r >= 0) {
		crypt_set_log_callback(cd, note, NULL);
		crypt_volume_key_keyring(cd, 0);
		r = kdf(cd, 0);
	}
	if (r >= 0)
		r = crypt_format(cd, CRYPT_LUKS2, CIPHER, MODE, NULL, NULL, KEY_BYTES, &p);
	if (r >= 0)
		r = crypt_keyslot_add_by_volume_key(cd, CRYPT_ANY_SLOT, NULL, 0, in, in_len);
	crypt_free(cd);
	return result(r);
}

static int close_it(const char *name)
{
	struct crypt_device *cd = NULL;
	int r = crypt_init_by_name(&cd, name);

	if (r < 0)
		return r == -ENODEV ? OK : result(r);
	crypt_set_log_callback(cd, note, NULL);
	r = crypt_deactivate(cd, name);
	crypt_free(cd);
	/* gone with the drive: what still waits to be written can go nowhere */
	if (r < 0) {
		r = crypt_deactivate_by_name(NULL, name, CRYPT_DEACTIVATE_DEFERRED);
	}
	return result(r);
}

static int keys(struct crypt_device *cd, const char *what)
{
	size_t n = 0;
	char *more = strcmp(what, "drop") ? second(&n) : NULL;
	int slot = -1, r;

	if (strcmp(what, "drop") && !more)
		return say(FAIL, "two keys are needed");
	r = unlock(cd, NULL, in, in_len, &slot);
	if (r)
		return r;
	if (!strcmp(what, "drop"))
		return crypt_keyslot_status(cd, slot) == CRYPT_SLOT_ACTIVE_LAST ? say(FAIL, "this is the only key") : result(crypt_keyslot_destroy(cd, slot));
	r = kdf(cd, !strcmp(what, "add"));
	if (r >= 0 && !strcmp(what, "add"))
		r = crypt_keyslot_add_by_passphrase(cd, CRYPT_ANY_SLOT, in, in_len, more, n);
	else if (r >= 0)
		r = crypt_keyslot_change_by_passphrase(cd, slot, CRYPT_ANY_SLOT, in, in_len, more, n);
	return result(r);
}

int main(int argc, char **argv)
{
	struct crypt_device *cd = NULL;
	const char *what = argc > 1 ? argv[1] : "", *dev = argc > 2 ? argv[2] : NULL;
	int r, slot;

	crypt_set_log_callback(NULL, note, NULL);
	if (!strcmp(what, "close") && argc == 3)
		return close_it(dev);
	if (!((!strcmp(what, "format") || !strcmp(what, "open")) && argc == 4) &&
	    !((!strcmp(what, "info") || !strcmp(what, "passwd") || !strcmp(what, "add") || !strcmp(what, "drop")) && argc == 3))
		return say(FAIL, "usage: cryptdrive info|format|open|close|passwd|add|drop DEVICE [NAME]");
	if (strcmp(what, "info") && input())
		return say(FAIL, "no password");
	if (!strcmp(what, "format")) {
		r = format(dev, argv[3]);
	}
	else {
		r = load(&cd, dev);
		if (!r)
			r = !strcmp(what, "info") ? info(cd) : !strcmp(what, "open") ? unlock(cd, argv[3], in, in_len, &slot) : keys(cd, what);
		crypt_free(cd);
	}
	crypt_safe_memzero(in, sizeof(in));
	return r;
}
