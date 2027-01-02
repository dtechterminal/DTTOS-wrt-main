// SPDX-License-Identifier: GPL-2.0-only
/*
 * What the test of the VPNs on a router needs besides strongSwan. One file, for the
 * PC and (built static) for /tmp of the router. Nobody needs to be root on the PC.
 *
 *   hold ROUTER PAIRS COMMAND...   open sockets to the router's ports 500 and 4500,
 *                                  then run COMMAND, which may be a namespace of its
 *                                  own. Pair n is fd 20+2n (500) and 21+2n (4500)
 *   relay PAIR LISTEN CONTROL      in the namespace: LISTEN:500 and :4500 are the
 *                                  router. CONTROL is a file that "spoil" writes
 *   spoil CONTROL WHAT [EVERY]     each EVERYth ESP packet to the router: none, tag,
 *                                  data, iv, seq, short, twice; or "gone": nothing passes
 *   serve PORT                     the router's side of "tcp"
 *   tcp HOST PORT up|down SECONDS [STREAMS]   Mbit/s as seen on this side
 *   sas                            root: the kernel's ESP states, what they counted
 *                                  and what they refused
 *   aead NAME DRIVER-PART          exit 0 when NAME's best driver has DRIVER-PART in its
 *                                  name (/proc/crypto)
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <linux/xfrm.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

enum { FD = 20, BATCH = 64, ROOM = 2048, CHUNK = 65536 };
static const int PORTS[2] = { 500, 4500 };
static const char *const WHAT[] = { "none", "tag", "data", "iv", "seq", "short", "twice", "gone" };
enum { NONE, TAG, DATA, IV, SEQ, SHORT, TWICE, GONE, WHATS };
struct control { volatile uint32_t what, every, seen, done; };

static void die(const char *s)
{
	perror(s);
	exit(1);
}

static double now(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

static struct sockaddr_in at(const char *host, int port)
{
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(port) };

	if (inet_pton(AF_INET, host, &a.sin_addr) != 1) {
		fprintf(stderr, "%s is no IPv4 address\n", host);
		exit(1);
	}
	return a;
}

static void room(int s)
{
	int n = 4 << 20;

	setsockopt(s, SOL_SOCKET, SO_RCVBUF, &n, sizeof(n));
	setsockopt(s, SOL_SOCKET, SO_SNDBUF, &n, sizeof(n));
}

static int hold(char **v)
{
	for (int i = 0; i < 2 * atoi(v[1]); i++) {
		struct sockaddr_in a = at(v[0], PORTS[i % 2]);
		int s = socket(AF_INET, SOCK_DGRAM, 0);

		if (s < 0 || connect(s, (void *)&a, sizeof(a)))
			die("socket");
		room(s);
		if (s != FD + i && (dup2(s, FD + i) < 0 || close(s)))
			die("dup2");
	}
	execvp(v[2], v + 2);
	die(v[2]);
	return 1;
}

static struct control *control(const char *file)
{
	int f = open(file, O_RDWR | O_CREAT, 0600);
	struct control *c;

	if (f < 0 || ftruncate(f, sizeof(*c)))
		die(file);
	c = mmap(NULL, sizeof(*c), PROT_READ | PROT_WRITE, MAP_SHARED, f, 0);
	if (c == MAP_FAILED)
		die(file);
	return c;
}

/* change one packet; true when it goes out twice. Behind SPI and number (8 bytes) is the IV */
static int change(struct control *c, uint8_t *p, struct iovec *v)
{
	uint32_t z, what = c->what;
	size_t n = v->iov_len;

	memcpy(&z, p, 4);
	if (!what || what == GONE || n < 60 || !z || ++c->seen % (c->every ?: 1))
		return 0;
	c->done++;
	switch (what) {
	case TAG: p[n - 1 - c->done % 8] ^= 1 << c->done % 8; break;
	case DATA: p[24 + c->done % (n - 48)] ^= 1 << c->done % 8; break;
	case IV: p[8 + c->done % 8] ^= 1; break;
	case SEQ: p[6]++; break;	/* 256 numbers on: not behind the window */
	case SHORT: v->iov_len = n - 16; break;
	case TWICE: return 1;
	}
	return 0;
}

static _Noreturn int relay(char **v)
{
	static uint8_t buf[BATCH][ROOM];
	struct mmsghdr m[BATCH];
	struct iovec io[BATCH];
	struct sockaddr_in from[2] = { { 0 } }, src;
	struct control *c = control(v[2]);
	struct pollfd p[4];
	int i, n, pair = atoi(v[0]);

	for (i = 0; i < 2; i++) {
		struct sockaddr_in a = at(v[1], PORTS[i]);
		int s = socket(AF_INET, SOCK_DGRAM, 0);

		if (s < 0 || bind(s, (void *)&a, sizeof(a)))
			die("bind");
		room(s);
		p[i] = (struct pollfd){ .fd = s, .events = POLLIN };
		p[2 + i] = (struct pollfd){ .fd = FD + 2 * pair + i, .events = POLLIN };
	}
	for (;;) {
		if (poll(p, 4, -1) < 0 && errno != EINTR)
			die("poll");
		for (i = 0; i < 4; i++) {
			int in = i < 2, k, sent;

			if (!(p[i].revents & (POLLIN | POLLERR)))
				continue;
			memset(m, 0, sizeof(m));
			for (k = 0; k < BATCH; k++) {
				io[k] = (struct iovec){ buf[k], ROOM };
				m[k].msg_hdr.msg_iov = &io[k];
				m[k].msg_hdr.msg_iovlen = 1;
			}
			if (in) {
				m[0].msg_hdr.msg_name = &src;
				m[0].msg_hdr.msg_namelen = sizeof(src);
			}
			n = recvmmsg(p[i].fd, m, BATCH, MSG_DONTWAIT, NULL);
			if (n <= 0 || c->what == GONE)
				continue;
			if (in)
				from[i] = src;
			for (k = 0; k < n; k++) {
				struct msghdr *h = &m[k].msg_hdr;

				io[k].iov_len = m[k].msg_len;
				h->msg_name = in ? NULL : &from[i - 2];
				h->msg_namelen = in ? 0 : sizeof(src);
				h->msg_flags = 0;
				if (i == 1 && change(c, buf[k], &io[k]))
					send(p[3].fd, buf[k], io[k].iov_len, 0);
			}
			if (!in && !from[i - 2].sin_port)
				continue;
			for (k = 0; k < n; k += sent) {
				sent = sendmmsg(p[i ^ 2].fd, m + k, n - k, 0);
				if (sent <= 0)
					sent = 1;	/* a closed port says so once: go on */
			}
		}
	}
}

static int spoil(int n, char **v)
{
	struct control *c = control(v[0]);

	for (int i = 0; i < WHATS; i++) {
		if (strcmp(WHAT[i], v[1]))
			continue;
		printf("%u changed of %u\n", c->done, c->seen);
		c->what = NONE;
		c->seen = c->done = 0;
		c->every = n > 2 ? atoi(v[2]) : 1;
		c->what = i;
		return 0;
	}
	fprintf(stderr, "what is %s?\n", v[1]);
	return 1;
}

static int serve(char **v)
{
	static uint8_t b[CHUNK];
	struct sockaddr_in a = { .sin_family = AF_INET, .sin_port = htons(atoi(v[0])) };
	int one = 1, s = socket(AF_INET, SOCK_STREAM, 0), c;

	signal(SIGCHLD, SIG_IGN);
	setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
	if (s < 0 || bind(s, (void *)&a, sizeof(a)) || listen(s, 16))
		die("listen");
	while ((c = accept(s, NULL, NULL)) >= 0 || errno == EINTR) {
		if (c >= 0 && !fork()) {
			signal(SIGPIPE, SIG_DFL);
			if (read(c, b, 1) == 1 && *b == 'd')
				while (write(c, b, CHUNK) > 0)
					;
			else
				while (read(c, b, CHUNK) > 0)
					;
			_exit(0);
		}
		if (c >= 0)
			close(c);
	}
	return 1;
}

static int tcp(int n, char **v)
{
	static uint8_t b[CHUNK];
	struct sockaddr_in a = at(v[0], atoi(v[1]));
	int i, k = n > 4 ? atoi(v[4]) : 1, down = *v[2] == 'd';
	struct pollfd p[16];
	double t, end;
	uint64_t sum = 0;

	signal(SIGPIPE, SIG_IGN);
	if (k < 1 || k > 16)
		k = 1;
	for (i = 0; i < k; i++) {
		int s = socket(AF_INET, SOCK_STREAM, 0);
		struct timeval w = { .tv_sec = 5 };

		setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &w, sizeof(w));
		if (s < 0 || connect(s, (void *)&a, sizeof(a)) || write(s, down ? "d" : "u", 1) != 1)
			die("connect");
		fcntl(s, F_SETFL, O_NONBLOCK);
		p[i] = (struct pollfd){ .fd = s, .events = down ? POLLIN : POLLOUT };
	}
	/* the first second is for the connection to grow */
	for (t = now() + 1, end = t + atof(v[3]); now() < end;) {
		if (poll(p, k, 200) <= 0)
			continue;
		for (i = 0; i < k; i++) {
			ssize_t r;

			if (!p[i].revents)
				continue;
			r = down ? read(p[i].fd, b, CHUNK) : write(p[i].fd, b, CHUNK);
			if (r == 0 || (r < 0 && errno != EAGAIN))
				die("the connection ended");
			if (r > 0 && now() >= t)
				sum += r;
		}
	}
	printf("%.0f Mbit/s\n", sum * 8 / atof(v[3]) / 1e6);
	return 0;
}

static int sas(void)
{
	static char b[CHUNK] __attribute__((aligned(8)));
	struct { struct nlmsghdr h; struct xfrm_usersa_id id; } q = {
		.h = { sizeof(q.h), XFRM_MSG_GETSA, NLM_F_REQUEST | NLM_F_DUMP, 1, 0 } };
	int s = socket(AF_NETLINK, SOCK_RAW, NETLINK_XFRM), n;

	if (s < 0 || send(s, &q, q.h.nlmsg_len, 0) < 0)
		die("XFRM");
	while ((n = recv(s, b, sizeof(b), 0)) > 0)
		for (struct nlmsghdr *h = (void *)b; NLMSG_OK(h, n); h = NLMSG_NEXT(h, n)) {
			struct xfrm_usersa_info *x = NLMSG_DATA(h);
			int left = h->nlmsg_len - NLMSG_LENGTH(sizeof(*x));
			char from[INET6_ADDRSTRLEN], to[INET6_ADDRSTRLEN];
			struct rtattr *a = (void *)((char *)x + NLMSG_ALIGN(sizeof(*x)));

			if (h->nlmsg_type == NLMSG_DONE)
				return 0;
			if (h->nlmsg_type == NLMSG_ERROR) {
				fprintf(stderr, "refused: root only\n");
				return 1;
			}
			inet_ntop(x->family, &x->saddr, from, sizeof(from));
			inet_ntop(x->family, &x->id.daddr, to, sizeof(to));
			printf("%08x %s > %s", ntohl(x->id.spi), from, to);
			for (; RTA_OK(a, left); a = RTA_NEXT(a, left)) {
				if (a->rta_type == XFRMA_ALG_CRYPT || a->rta_type == XFRMA_ALG_AUTH_TRUNC || a->rta_type == XFRMA_ALG_AEAD) {
					/* the three begin with the name; the key's length follows it */
					unsigned int bits;

					memcpy(&bits, (char *)RTA_DATA(a) + 64, sizeof(bits));
					printf(" %.64s/%u", (char *)RTA_DATA(a), bits);
				}
				if (a->rta_type == XFRMA_IF_ID)
					printf(" if_id %u", *(uint32_t *)RTA_DATA(a));
			}
			printf(" bytes %llu packets %llu refused: changed %u, seen before %u, outside the window %u\n",
			       (unsigned long long)x->curlft.bytes, (unsigned long long)x->curlft.packets,
			       x->stats.integrity_failed, x->stats.replay, x->stats.replay_window);
		}
	return 1;
}

static int aead(char **v)
{
	char l[256], name[128] = "", drv[128] = "", best[128] = "";
	int prio, top = -1;
	FILE *f = fopen("/proc/crypto", "r");

	while (f && fgets(l, sizeof(l), f)) {
		sscanf(l, "name : %127[^\n]", name);
		sscanf(l, "driver : %127[^\n]", drv);
		if (sscanf(l, "priority : %d", &prio) == 1 && !strcmp(name, v[0]) && prio > top) {
			top = prio;
			strcpy(best, drv);
		}
	}
	printf("%s: %s\n", v[0], *best ? best : "nobody has asked for it yet");
	return !strstr(best, v[1]);
}

int main(int n, char **v)
{
	char *c = n > 1 ? v[1] : "";

	n -= 2;
	v += 2;
	setvbuf(stdout, NULL, _IOLBF, 0);
	if (!strcmp(c, "hold") && n > 2)
		return hold(v);
	if (!strcmp(c, "relay") && n == 3)
		relay(v);
	if (!strcmp(c, "spoil") && n > 1)
		return spoil(n, v);
	if (!strcmp(c, "serve") && n == 1)
		return serve(v);
	if (!strcmp(c, "tcp") && n > 3)
		return tcp(n, v);
	if (!strcmp(c, "sas"))
		return sas();
	if (!strcmp(c, "aead") && n == 2)
		return aead(v);
	fprintf(stderr, "see the head of vpntest.c\n");
	return 2;
}
