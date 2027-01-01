/*
 * LD_PRELOAD for the host test of kernelwrite's real-time priority
 * (test-compose.sh): a C library like musl, whose sched_setscheduler() and
 * sched_getscheduler() are stubs, and a kernel that grants the priority or,
 * with RT_REFUSE, does not. Calls and writes go to the file RT_LOG, what is
 * written to /dev/kmsg to RT_KMSG.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

static int policy, prio;

static void rec(const char *fmt, ...)
{
	FILE *f = fopen(getenv("RT_LOG"), "a");
	va_list a;

	va_start(a, fmt);
	vfprintf(f, fmt, a);
	va_end(a);
	fclose(f);
}

int sched_setscheduler(pid_t p, int pol, const struct sched_param *sp)
{
	(void)p; (void)pol; (void)sp;
	rec("libc stub\n");
	errno = ENOSYS;
	return -1;
}

int sched_getscheduler(pid_t p)
{
	return sched_setscheduler(p, 0, NULL);
}

int mlockall(int flags)
{
	rec("lock %d\n", flags);
	return 0;
}

long syscall(long nr, ...)
{
	static long (*real)(long, ...);
	long a[6];
	va_list v;

	va_start(v, nr);
	for (int i = 0; i < 6; i++)
		a[i] = va_arg(v, long);
	va_end(v);
	if (nr == SYS_sched_setscheduler) {
		struct sched_param *sp = (void *)a[2];

		rec("set %d %d %d\n", (int)a[0], (int)a[1], sp->sched_priority);
		if (getenv("RT_REFUSE") && a[1] != SCHED_OTHER) {
			errno = EPERM;
			return -1;
		}
		policy = a[1];
		prio = sp->sched_priority;
		return 0;
	}
	if (nr == SYS_sched_getscheduler)
		return policy;
	if (nr == SYS_sched_getparam) {
		((struct sched_param *)a[1])->sched_priority = prio;
		return 0;
	}
	if (!real)
		real = (long (*)(long, ...))dlsym(RTLD_NEXT, "syscall");
	return real(nr, a[0], a[1], a[2], a[3], a[4], a[5]);
}

int open64(const char *path, int flags, ...)
{
	static int (*real)(const char *, int, ...);
	va_list v;
	int mode;

	va_start(v, flags);
	mode = va_arg(v, int);
	va_end(v);
	if (!real)
		real = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, "open64");
	if (!strcmp(path, "/dev/kmsg"))
		return real(getenv("RT_KMSG"), flags | O_CREAT | O_APPEND, 0600);
	return real(path, flags, mode);
}

ssize_t pwrite64(int fd, const void *b, size_t n, off64_t off)
{
	static ssize_t (*real)(int, const void *, size_t, off64_t);

	if (!real)
		real = (ssize_t (*)(int, const void *, size_t, off64_t))dlsym(RTLD_NEXT, "pwrite64");
	rec("write 0x%llx\n", (long long)off);
	return real(fd, b, n, off);
}
