/* A power cut for the cortex-install test, preloaded into every program: counts
   the changes to the flash (files made, renamed, removed) and at the one
   /tmp/fake/cut names kills everything. Not counted: /tmp, /proc, /dev. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static void step(int dir, const char *path)
{
	char at[4096] = "", fd[64];
	static int *n;
	int f;

	if (path[0] != '/') {
		if (dir == AT_FDCWD) {
			if (!getcwd(at, sizeof at)) return;
		} else {
			snprintf(fd, sizeof fd, "/proc/self/fd/%d", dir);
			ssize_t l = readlink(fd, at, sizeof at - 1);
			if (l < 0) return;
			at[l] = 0;
		}
		path = at;
	}
	if (!strncmp(path, "/tmp", 4) || !strncmp(path, "/proc", 5) || !strncmp(path, "/dev", 4) || !strncmp(path, "/var", 4))
		return;
	if (!n) {
		f = open("/tmp/fake/steps", O_RDWR | O_CLOEXEC);
		if (f < 0) return;
		n = mmap(0, 8, PROT_READ | PROT_WRITE, MAP_SHARED, f, 0);
		close(f);
		if (n == MAP_FAILED) { n = 0; return; }
	}
	/* n[0]: steps so far, n[1]: the one to stop at, before it is done */
	if (__sync_add_and_fetch(&n[0], 1) == n[1]) { kill(-1, SIGKILL); _exit(137); }
}
#define REAL(name) static __typeof__(&name) real; if (!real) real = dlsym(RTLD_NEXT, #name)
#define MAKES(fl) ((fl) & (O_CREAT | O_TRUNC | O_WRONLY | O_RDWR))

int rename(const char *a, const char *b) { REAL(rename); step(AT_FDCWD, b); return real(a, b); }
int renameat(int d, const char *a, int e, const char *b) { REAL(renameat); step(e, b); return real(d, a, e, b); }
int renameat2(int d, const char *a, int e, const char *b, unsigned f) { REAL(renameat2); step(e, b); return real(d, a, e, b, f); }
int unlink(const char *a) { REAL(unlink); step(AT_FDCWD, a); return real(a); }
int unlinkat(int d, const char *a, int f) { REAL(unlinkat); step(d, a); return real(d, a, f); }
int rmdir(const char *a) { REAL(rmdir); step(AT_FDCWD, a); return real(a); }
int mkdir(const char *a, mode_t m) { REAL(mkdir); step(AT_FDCWD, a); return real(a, m); }
int symlink(const char *a, const char *b) { REAL(symlink); step(AT_FDCWD, b); return real(a, b); }
int symlinkat(const char *a, int d, const char *b) { REAL(symlinkat); step(d, b); return real(a, d, b); }
FILE *fopen(const char *a, const char *m) { REAL(fopen); if (m[0] != 'r') step(AT_FDCWD, a); return real(a, m); }
FILE *fopen64(const char *a, const char *m) { REAL(fopen64); if (m[0] != 'r') step(AT_FDCWD, a); return real(a, m); }
#define OPEN(name) int name(const char *a, int f, ...) { REAL(name); va_list v; va_start(v, f); mode_t m = (f & O_CREAT) ? va_arg(v, mode_t) : 0; va_end(v); if (MAKES(f)) step(AT_FDCWD, a); return real(a, f, m); }
#define OPENAT(name) int name(int d, const char *a, int f, ...) { REAL(name); va_list v; va_start(v, f); mode_t m = (f & O_CREAT) ? va_arg(v, mode_t) : 0; va_end(v); if (MAKES(f)) step(d, a); return real(d, a, f, m); }
OPEN(open)
OPEN(open64)
OPENAT(openat)
OPENAT(openat64)
