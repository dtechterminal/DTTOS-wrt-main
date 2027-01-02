// SPDX-License-Identifier: GPL-2.0
/*
 * The EIP-93 driver with a made-up engine, for ../test.sh. The engine follows
 * the descriptors, security associations and state records the driver gives
 * it, as the EIP-93 does, and looks at every address first: it may only read
 * and write what the driver mapped for it. Results are compared with OpenSSL.
 * What the chip does on its own (wrong bytes, cache lines) is not in here:
 * that is for the kernel's self-tests on a router (../tm).
 */
#define OPENSSL_SUPPRESS_DEPRECATED
#include <signal.h>
#include <stdarg.h>
#include <unistd.h>
#include <openssl/aes.h>
#include <openssl/cmac.h>
#include <openssl/des.h>
#include <openssl/evp.h>
#include <openssl/hmac.h>
#include <openssl/md5.h>
#include <openssl/sha.h>

#include "kernel.h"
#include "eip93-main.h"
#include "eip93-regs.h"

/* ---- what went wrong ---- */

static int failed, wrongs;
void wrong(const char *fmt, ...)
{
	va_list ap;

	if (wrongs++ < 4) {
		va_start(ap, fmt);
		printf("     ");
		vprintf(fmt, ap);
		printf("\n");
		va_end(ap);
	}
}

static void verdict(const char *what)
{
	printf("%s %s\n", wrongs ? "FAIL" : "ok  ", what);
	failed += !!wrongs;
	wrongs = 0;
}

static u32 seed = 1;
static u32 rnd(u32 n)
{
	seed = seed * 1103515245 + 12345;
	return n ? (seed >> 8) % n : 0;
}
static void fill(u8 *p, size_t n) { while (n--) *p++ = rnd(256); }

/* ---- memory: ram[0] is the DMA address 0 ---- */

#define PAGES		16384
#define POISON		0x6b
#define TAIL		0xa5
static u8 ram[PAGES * PAGE_SIZE] __aligned(PAGE_SIZE);
static struct { size_t size; int pages; bool kept; } block[PAGES];
static bool used[PAGES];
/* what the driver did, for costs() */
static struct { u64 copied, flushed, taken, maps, reads, writes, irqs, locks, numbers; } did;
static int blocks, no_pages;	/* bounce buffers can't be had: 1 none, 2 only the first */

static bool in_ram(const void *p) { return (const u8 *)p >= ram && (const u8 *)p < ram + sizeof(ram); }
static dma_addr_t phys(const void *p)
{
	if (!in_ram(p)) {
		wrong("%p is no memory of the router", p);
		return 64;
	}
	return (const u8 *)p - ram;
}

static void *get_pages(size_t size, bool kept, int at)
{
	static int next = 1;
	int n = DIV_ROUND_UP(size ? size : 1, PAGE_SIZE), i, tries;

	for (tries = 0; tries < 2 * PAGES; tries++) {
		int first = at >= 0 ? at : next;

		if (first + n > PAGES) {
			next = 1;
			continue;
		}
		for (i = 0; i < n && !used[first + i]; i++)
			;
		if (i < n) {
			next = first + i + 1;
			continue;
		}
		for (i = 0; i < n * (int)PAGE_SIZE; i++)
			if (ram[first * PAGE_SIZE + i] != POISON) {
				wrong("memory at 0x%lx was written after it was given back", first * PAGE_SIZE + i);
				break;
			}
		for (i = 0; i < n; i++)
			used[first + i] = true;
		block[first].size = size;
		block[first].pages = n;
		block[first].kept = kept;
		blocks += !kept;
		did.taken += !kept;
		next = first + n;
		memset(ram + first * PAGE_SIZE + size, TAIL, n * PAGE_SIZE - size);
		return ram + first * PAGE_SIZE;
	}
	printf("the made-up router is out of memory\n");
	exit(1);
}

/* what may not be in memory the driver gives back: a piece of the plain text */
static const u8 *secret;

void kfree(const void *p)
{
	int first, i;

	if (!p)
		return;
	first = phys(p) / PAGE_SIZE;
	if (!used[first] || !block[first].pages) {
		wrong("memory at 0x%x given back twice", phys(p));
		return;
	}
	for (i = block[first].size; i < block[first].pages * (int)PAGE_SIZE; i++)
		if (ram[first * PAGE_SIZE + i] != TAIL) {
			wrong("written behind the end of %zu bytes", block[first].size);
			break;
		}
	if (secret && memmem(p, block[first].size, secret, 16))
		wrong("memory is given back with plain text in it");
	for (i = 0; i < block[first].pages; i++)
		used[first + i] = false;
	memset(ram + first * PAGE_SIZE, POISON, block[first].pages * PAGE_SIZE);
	block[first].pages = 0;
	blocks--;
}

void *kzalloc(size_t size, gfp_t gfp) { void *p = get_pages(size, false, -1); (void)gfp; return memset(p, 0, size); }
void *devm_kzalloc(struct device *d, size_t size, gfp_t gfp) { (void)d; (void)gfp; return memset(get_pages(size, true, -1), 0, size); }
int get_order(unsigned long size) { int o = 0; while ((PAGE_SIZE << o) < size) o++; return o; }
unsigned long __get_free_pages(gfp_t gfp, int order)
{
	(void)gfp;
	/* 4 MiB is the most the kernel has in one piece */
	if (no_pages == 1 || order > 10)
		return 0;
	if (no_pages)
		no_pages--;
	/* what was there before stays there, as in the kernel */
	return (unsigned long)memset(get_pages(PAGE_SIZE << order, false, -1), POISON, PAGE_SIZE << order);
}
void free_pages(unsigned long p, int order)
{
	if (p && block[phys((void *)p) / PAGE_SIZE].size != PAGE_SIZE << order)
		wrong("pages given back with another size");
	kfree((void *)p);
}

/* ---- what the engine may touch ---- */

/* seen: what was in memory when the driver last gave it to the engine */
static struct { dma_addr_t a; size_t len; bool live, kept; u8 seen[256]; } map[70000];
static int maps, tfm_maps, map_top;

static dma_addr_t add_map(dma_addr_t a, size_t len, bool kept)
{
	int i;

	for (i = 0; i < map_top && map[i].live; i++)
		;
	if (i == map_top)
		map_top++;
	map[i].a = a; map[i].len = len; map[i].live = true; map[i].kept = kept;
	if (len <= sizeof(map[i].seen))
		memcpy(map[i].seen, ram + a, len);
	maps += !kept;
	did.maps += !kept;
	did.flushed += kept ? 0 : len;
	return a;
}
static void del_map(dma_addr_t a, size_t len)
{
	int i;

	for (i = 0; i < map_top; i++)
		if (map[i].live && !map[i].kept && map[i].a == a && map[i].len == len) {
			map[i].live = false;
			maps--;
			return;
		}
	wrong("unmapped what was not mapped: 0x%x, %zu bytes", a, len);
}
dma_addr_t dma_map_single(struct device *d, void *p, size_t len, enum dma_data_direction dir)
{ (void)d; (void)dir; return add_map(phys(p), len, false); }
void dma_unmap_single(struct device *d, dma_addr_t a, size_t len, enum dma_data_direction dir)
{ (void)d; (void)dir; del_map(a, len); }
void dma_sync_single_for_device(struct device *d, dma_addr_t a, size_t len, enum dma_data_direction dir)
{
	int i;

	(void)d; (void)dir;
	for (i = 0; i < map_top; i++)
		if (map[i].live && map[i].a == a && map[i].len == len) {
			memcpy(map[i].seen, ram + a, min(len, sizeof(map[i].seen)));
			return;
		}
	wrong("synced what is not mapped: 0x%x, %zu bytes", a, len);
}
/* keys: changed by the driver, and the engine still sees the old ones in memory? */
static void fresh(dma_addr_t a, size_t len)
{
	int i;

	for (i = 0; i < map_top; i++)
		if (map[i].live && !map[i].kept && a >= map[i].a && a + len <= map[i].a + map[i].len &&
		    map[i].len <= sizeof(map[i].seen) && !memcmp(map[i].seen + (a - map[i].a), ram + a, len))
			return;
	wrong("a security association changed and was not written back");
}
int dma_mapping_error(struct device *d, dma_addr_t a) { (void)d; (void)a; return 0; }
void *dmam_alloc_coherent(struct device *d, size_t size, dma_addr_t *a, gfp_t gfp)
{ void *p = devm_kzalloc(d, size, gfp); *a = add_map(phys(p), size, true); return p; }

static u8 *engine_ptr(dma_addr_t a, size_t len, const char *what)
{
	static u8 nowhere[2 * SZ_1M];
	int i;

	for (i = 0; i < map_top; i++)
		if (map[i].live && a >= map[i].a && a + len <= map[i].a + map[i].len)
			return ram + a;
	wrong("the engine %s %zu bytes at address 0x%x, which nobody gave it", what, len, a);
	return a + len <= sizeof(ram) ? ram + a : nowhere;
}

/* ---- scatterlists ---- */

void sg_init_table(struct scatterlist *sg, unsigned int n) { memset(sg, 0, n * sizeof(*sg)); sg[n - 1].last = true; }
void sg_set_buf(struct scatterlist *sg, const void *buf, unsigned int len)
{ sg->addr = (void *)buf; sg->offset = (uintptr_t)buf % PAGE_SIZE; sg->length = len; }
struct scatterlist *sg_next(struct scatterlist *sg) { return sg->last ? NULL : sg + 1; }
int sg_nents(struct scatterlist *sg) { int n = 0; for (; sg; sg = sg_next(sg)) n++; return n; }
int sg_nents_for_len(struct scatterlist *sg, u64 len)
{
	u64 have = 0;
	int n = 0;

	if (!len)
		return 0;
	for (; sg; sg = sg_next(sg)) {
		n++;
		have += sg->length;
		if (have >= len)
			return n;
	}
	return -EINVAL;
}
size_t sg_pcopy(struct scatterlist *sg, void *buf, size_t len, size_t skip, bool to_sg)
{
	size_t done = 0;

	for (; sg && done < len; sg = sg_next(sg)) {
		size_t n;

		if (skip >= sg->length) {
			skip -= sg->length;
			continue;
		}
		n = min(len - done, sg->length - skip);
		if (to_sg)
			memcpy((u8 *)sg->addr + skip, (u8 *)buf + done, n);
		else
			memcpy((u8 *)buf + done, (u8 *)sg->addr + skip, n);
		done += n;
		did.copied += n;
		skip = 0;
	}
	return done;
}
size_t sg_zero_buffer(struct scatterlist *sg, unsigned int n, size_t len, size_t skip)
{
	void *zero = calloc(1, len);
	size_t done = sg_pcopy(sg, zero, len, skip, true);

	(void)n;
	free(zero);
	return done;
}
dma_addr_t sg_phys(struct scatterlist *sg) { return phys(sg->addr); }
int dma_map_sg(struct device *d, struct scatterlist *sg, int n, enum dma_data_direction dir)
{
	int i;

	for (i = 0; i < n; i++, sg = sg_next(sg))
		sg->dma_address = dma_map_single(d, sg->addr, sg->length, dir);
	return n;
}
void dma_unmap_sg(struct device *d, struct scatterlist *sg, int n, enum dma_data_direction dir)
{ int i; for (i = 0; i < n; i++, sg = sg_next(sg)) dma_unmap_single(d, sg->dma_address, sg->length, dir); }

/* ---- the made-up engine ---- */

static struct {
	dma_addr_t cdr, rdr;
	u32 size, next, waiting, results, irq_on;
	irq_handler_t irq;
	void *irq_data;
	bool at_once;		/* works while the driver is still in writel() */
	bool busy;
	int fail;		/* this many descriptors from now one fails */
	/* what it stores as digest: the right one, nothing, the inner hash */
	enum { DIGEST_RIGHT, DIGEST_NONE, DIGEST_INNER } digest;
} eng;
static u8 regs[0x1000] __aligned(16);

struct hash { int kind, words; u32 h[8]; };
static void hash_block(struct hash *s, const u8 *p)
{
	if (s->kind == EIP93_SA_CMD_HASH_MD5) {
		MD5_CTX c = { .A = s->h[0], .B = s->h[1], .C = s->h[2], .D = s->h[3] };
		MD5_Transform(&c, p);
		s->h[0] = c.A; s->h[1] = c.B; s->h[2] = c.C; s->h[3] = c.D;
	} else if (s->kind == EIP93_SA_CMD_HASH_SHA1) {
		SHA_CTX c = { .h0 = s->h[0], .h1 = s->h[1], .h2 = s->h[2], .h3 = s->h[3], .h4 = s->h[4] };
		SHA1_Transform(&c, p);
		s->h[0] = c.h0; s->h[1] = c.h1; s->h[2] = c.h2; s->h[3] = c.h3; s->h[4] = c.h4;
	} else {
		SHA256_CTX c = { .md_len = 32 };
		memcpy(c.h, s->h, 32);
		SHA256_Transform(&c, p);
		memcpy(s->h, c.h, 32);
	}
}
static void hash_start(struct hash *s, u32 cmd0, const u8 *from)
{
	s->kind = cmd0 & EIP93_SA_CMD_HASH;
	s->words = s->kind == EIP93_SA_CMD_HASH_MD5 ? 4 : s->kind == EIP93_SA_CMD_HASH_SHA1 ? 5 :
		   s->kind == EIP93_SA_CMD_HASH_SHA224 ? 7 : 8;
	memcpy(s->h, from, 32);
}
/* before: the bytes hashed until now, whole blocks */
static void hash_data(struct hash *s, const u8 *p, size_t n, u64 before, bool final)
{
	bool md5 = s->kind == EIP93_SA_CMD_HASH_MD5;
	u64 bits = (before + n) * 8;
	u8 last[128] = { 0 };
	size_t i, m;

	for (; n >= 64; n -= 64, p += 64)
		hash_block(s, p);
	if (!final) {
		if (n)
			wrong("the engine was given %zu bytes of a block that goes on", n);
		return;
	}
	memcpy(last, p, n);
	last[n] = 0x80;
	m = n < 56 ? 64 : 128;
	for (i = 0; i < 8; i++)
		last[m - 1 - i] = bits >> (md5 ? 56 - 8 * i : 8 * i);
	hash_block(s, last);
	if (m == 128)
		hash_block(s, last + 64);
}
static void hash_bytes(struct hash *s, u8 *out)
{
	int i;

	for (i = 0; i < 8; i++) {
		u32 w = s->kind == EIP93_SA_CMD_HASH_MD5 ? s->h[i] : htobe32(s->h[i]);
		memcpy(out + 4 * i, &w, 4);
	}
}
static void hash_outer(struct hash *s, u32 cmd0, const u8 *o_digest)
{
	struct hash o;
	u8 inner[32];

	hash_bytes(s, inner);
	hash_start(&o, cmd0, o_digest);
	hash_data(&o, inner, s->words * 4, 64, true);
	*s = o;
}

static void do_cipher(const struct sa_record *sa, u8 *iv, const u8 *in, u8 *out, size_t n)
{
	u32 cipher = sa->sa_cmd0_word & EIP93_SA_CMD_CIPHER, mode = sa->sa_cmd1_word & EIP93_SA_CMD_CHIPER_MODE;
	bool dec = sa->sa_cmd0_word & EIP93_SA_CMD_DIRECTION_IN, ctr = mode == EIP93_SA_CMD_CHIPER_MODE_CTR;
	int bs = cipher == EIP93_SA_CMD_CIPHER_AES ? 16 : 8, i;
	DES_key_schedule ks[3];
	AES_KEY key;
	const u8 *k = (const u8 *)sa->sa_key;

	if (bs == 16) {
		int bits = FIELD_GET(EIP93_SA_CMD_AES_KEY_LENGTH, sa->sa_cmd1_word) * 64;
		if (dec && !ctr)
			AES_set_decrypt_key(k, bits, &key);
		else
			AES_set_encrypt_key(k, bits, &key);
	} else {
		for (i = 0; i < 3; i++)
			DES_set_key_unchecked((const_DES_cblock *)(k + (cipher == EIP93_SA_CMD_CIPHER_3DES ? 8 * i : 0)), &ks[i]);
	}
	for (; n; in += bs, out += bs) {
		u8 b[16], o[16];
		int m = min((size_t)bs, n);

		memset(b, 0, 16);
		memcpy(b, in, m);
		if (m < bs && !ctr)
			wrong("the engine was given %d bytes of a cipher block", m);
		if (ctr) {
			u32 c;
			AES_encrypt(iv, o, &key);
			for (i = 0; i < 16; i++)
				o[i] ^= b[i];
			memcpy(&c, iv + 12, 4);
			c = htobe32(be32toh(c) + 1);	/* 32 bits only, like the chip */
			memcpy(iv + 12, &c, 4);
		} else {
			if (!dec && mode == EIP93_SA_CMD_CHIPER_MODE_CBC)
				for (i = 0; i < bs; i++)
					b[i] ^= iv[i];
			if (bs == 16)
				(dec ? AES_decrypt : AES_encrypt)(b, o, &key);
			else
				DES_ecb3_encrypt((const_DES_cblock *)b, (DES_cblock *)o, &ks[0], &ks[1], &ks[2],
						 dec ? DES_DECRYPT : DES_ENCRYPT);
			if (mode == EIP93_SA_CMD_CHIPER_MODE_CBC) {
				if (dec)
					for (i = 0; i < bs; i++)
						o[i] ^= iv[i];
				memcpy(iv, dec ? b : o, bs);
			}
		}
		memcpy(out, o, m);
		n -= m;
	}
}

static u32 engine_work(const struct eip93_descriptor *c)
{
	const struct sa_record *sa = (void *)engine_ptr(c->sa_addr, sizeof(*sa), "reads");
	u32 cmd0 = sa->sa_cmd0_word, cmd1 = sa->sa_cmd1_word;
	u32 len = FIELD_GET(EIP93_PE_LENGTH_LENGTH, c->pe_length_word), op = cmd0 & EIP93_SA_CMD_OPCODE, auth;
	struct sa_state *state = (void *)engine_ptr(c->state_addr, sizeof(*state), "reads"), st = *state;
	u8 *src, *dst, *in, *out;
	struct hash h, inner;
	u32 err = 0;

	fresh(c->sa_addr, sizeof(*sa));
	if (!len)
		return EIP93_PE_CTRL_PE_EXT_ERR |
		       FIELD_PREP(EIP93_PE_CTRL_PE_EXT_ERR_CODE, EIP93_PE_CTRL_PE_EXT_ERR_ZERO_LENGTH);
	src = engine_ptr(c->src_addr, len, "reads");
	in = malloc(len + 32);
	out = malloc(len + 32);
	memcpy(in, src, len);
	auth = FIELD_GET(EIP93_SA_CMD_DIGEST_LENGTH, cmd0) * 4;
	auth = auth ? auth : 12;

	if (op == EIP93_SA_CMD_OPCODE_BASIC_OUT_HASH) {
		u64 before = st.state_byte_cnt[0] | (u64)st.state_byte_cnt[1] << 32;
		bool final = c->pe_ctrl_stat_word & EIP93_PE_CTRL_PE_HASH_FINAL;

		hash_start(&h, cmd0, st.state_i_digest);
		hash_data(&h, in, len, before, final);
		if (final && (cmd1 & EIP93_SA_CMD_HMAC))
			hash_outer(&h, cmd0, sa->sa_o_digest);
		before += len;
		st.state_byte_cnt[0] = before;
		st.state_byte_cnt[1] = before >> 32;
		memcpy(st.state_i_digest, h.h, 32);
		if (cmd1 & EIP93_SA_CMD_COPY_DIGEST)
			memcpy(engine_ptr(c->dst_addr, auth, "writes"), h.h, auth);
	} else if (op == EIP93_SA_CMD_OPCODE_BASIC_OUT_ENC_HASH) {
		u32 skip = FIELD_GET(EIP93_SA_CMD_HASH_CRYPT_OFFSET, cmd1) * 4;
		bool dec = cmd0 & EIP93_SA_CMD_DIRECTION_IN, tag = cmd1 & EIP93_SA_CMD_COPY_DIGEST;

		dst = engine_ptr(c->dst_addr, len + (tag ? auth : 0), "writes");
		memcpy(out, in, skip);
		do_cipher(sa, (u8 *)st.state_iv, in + skip, out + skip, len - skip);
		hash_start(&h, cmd0, sa->sa_i_digest);
		hash_data(&h, dec ? in : out, len, 64, true);
		inner = h;
		hash_outer(&h, cmd0, sa->sa_o_digest);
		/*
		 * The engine does not compare the tag, the driver has to (seen
		 * on the EN7528, 2027-01-02). Until then this place did it, so
		 * the test could not see that the driver did not.
		 */
		if ((cmd0 & EIP93_SA_CMD_SAVE_HASH) && eng.digest == DIGEST_RIGHT)
			memcpy(st.state_i_digest, h.h, 32);
		if ((cmd0 & EIP93_SA_CMD_SAVE_HASH) && eng.digest == DIGEST_INNER)
			memcpy(st.state_i_digest, inner.h, 32);
		memcpy(dst, out, len);
		if (tag)
			memcpy(dst + len, h.h, auth);
	} else {
		do_cipher(sa, (u8 *)st.state_iv, in, out, len);
		memcpy(engine_ptr(c->dst_addr, len, "writes"), out, len);
	}
	if (cmd0 & (EIP93_SA_CMD_SAVE_IV | EIP93_SA_CMD_SAVE_HASH))
		*state = st;
	free(in);
	free(out);
	if (eng.fail && !--eng.fail)
		err = EIP93_PE_CTRL_PE_EXT_ERR;	/* bus error */
	return err;
}

static struct tasklet_struct *tasklet(void) { return &((struct eip93_device *)eng.irq_data)->ring->done_task; }
static int locks;
/* not while a lock is held: these locks keep softirqs away */
static void run_tasklet(void)
{
	static bool running;

	if (!eng.irq_data || locks || running)
		return;
	running = true;
	while (tasklet()->scheduled) {
		tasklet()->scheduled = false;
		tasklet()->fn(tasklet()->data);
	}
	running = false;
}
/* more results than the driver wants to wait for; there is no timer here that helps */
static bool irq_due(void)
{
	return eng.irq_on && eng.results > FIELD_GET(EIPR93_PE_RDR_THRESH, *(u32 *)(regs + EIP93_REG_PE_RING_THRESH));
}
static void engine_jobs(u32 most)
{
	if (eng.busy)
		return;
	eng.busy = true;
	while (eng.waiting && most--) {
		struct eip93_descriptor *c = (void *)(ram + eng.cdr), *r = (void *)(ram + eng.rdr);
		struct eip93_descriptor d;
		u32 err;

		d = c[eng.next];
		if (FIELD_GET(EIP93_PE_CTRL_PE_READY_DES_TRING_OWN, d.pe_ctrl_stat_word) != EIP93_PE_CTRL_HOST_READY)
			wrong("the engine was told of a descriptor that is not ready");
		err = engine_work(&d);
		d.pe_ctrl_stat_word = EIP93_PE_CTRL_PE_READY | err;
		d.pe_length_word = FIELD_PREP(EIP93_PE_LENGTH_HOST_PE_READY, EIP93_PE_LENGTH_PE_READY);
		r[eng.next] = d;
		eng.next = (eng.next + 1) % eng.size;
		eng.waiting--;
		eng.results++;
		if (irq_due()) {
			eng.irq(1, eng.irq_data);
			did.irqs++;
			run_tasklet();
		}
	}
	eng.busy = false;
}
static void engine_run(void) { engine_jobs(~0U); }
static void engine_step(void) { engine_jobs(1); }

u32 readl(const void *reg)
{
	u32 r = (const u8 *)reg - regs;

	did.reads++;
	switch (r) {
	case EIP93_REG_PE_OPTION_1:	return 0x000fe007;	/* as read on EN7528 */
	case EIP93_REG_PE_REVISION:	return 0x0301a25d;
	case EIP93_REG_PE_RD_COUNT:	return eng.results;
	case EIP93_REG_INT_MASK_STAT:	return irq_due() ? EIP93_INT_RDR_THRESH : 0;
	}
	return *(const u32 *)reg;
}
void writel(u32 v, void *reg)
{
	u32 r = (u8 *)reg - regs;

	did.writes++;
	switch (r) {
	case EIP93_REG_PE_CDR_BASE:	eng.cdr = v; break;
	case EIP93_REG_PE_RDR_BASE:	eng.rdr = v; break;
	case EIP93_REG_PE_RING_CONFIG:	eng.size = FIELD_GET(EIP93_PE_RING_SIZE, v) + 1; break;
	case EIP93_REG_MASK_ENABLE:	eng.irq_on |= v; break;
	case EIP93_REG_MASK_DISABLE:	eng.irq_on &= ~v; break;
	case EIP93_REG_PE_RD_COUNT:	eng.results -= v; break;
	case EIP93_REG_PE_CD_COUNT:
		eng.waiting += v;
		if (eng.at_once)
			engine_run();
		break;
	default:			*(u32 *)reg = v;
	}
}
void *devm_platform_ioremap_resource(struct platform_device *p, int n) { (void)p; (void)n; return regs; }
int devm_request_threaded_irq(struct device *d, int irq, irq_handler_t fn, irq_handler_t th,
			      unsigned long f, const char *n, void *data)
{ (void)d; (void)irq; (void)th; (void)f; (void)n; eng.irq = fn; eng.irq_data = data; return 0; }

static bool no_sleep;
void lock(spinlock_t *l) { if (l->held) wrong("a lock is taken twice"); l->held = 1; locks++; did.locks++; }
void unlock(spinlock_t *l) { l->held = 0; locks--; run_tasklet(); }
void usleep_range(unsigned long lo, unsigned long hi)
{
	(void)lo; (void)hi;
	if (no_sleep)
		wrong("slept in a request that must not");
	if (locks)
		wrong("slept with a lock");
	engine_run();
}
int idr_alloc(struct idr *idr, void *p, int start, int end, gfp_t gfp)
{
	(void)gfp;
	did.numbers++;
	for (; start < end; start++)
		if (!idr->slot[start]) {
			idr->slot[start] = p;
			return start;
		}
	return -ENOSPC;
}

/* ---- the crypto API ---- */

u8 md5_zero_message_hash[16], sha1_zero_message_hash[20], sha224_zero_message_hash[28], sha256_zero_message_hash[32];
static struct crypto_alg *algs[64];
static int nalgs;
static struct aead_alg *aeads[32];
static int naeads;

int crypto_register_ahash(struct ahash_alg *a)
{
	algs[nalgs++] = &a->halg.base;
	a->halg.base.hash = true;
	a->halg.base.init = (void *)a->init_tfm;
	a->halg.base.exit = (void *)a->exit_tfm;
	return 0;
}
int crypto_register_skcipher(struct skcipher_alg *a) { algs[nalgs++] = &a->base; return 0; }
int crypto_register_aead(struct aead_alg *a)
{
	if (!strncmp(a->base.cra_name, "authenc", 7))
		aeads[naeads++] = a;
	algs[nalgs++] = &a->base;
	a->base.init = (void *)a->init;
	a->base.exit = (void *)a->exit;
	return 0;
}

static struct ahash_alg soft_cmac;
static bool cmac_made;
struct crypto_shash *crypto_alloc_shash(const char *n, u32 t, u32 m)
{ (void)t; (void)m; cmac_made |= !strcmp(n, "cmac(aes)"); return NULL; }
static void *alloc_tfm(struct crypto_alg *a)
{
	struct crypto_tfm *t = kzalloc(sizeof(*t) + a->cra_ctxsize, GFP_KERNEL);
	int before = maps;

	t->__crt_alg = a;
	if (a->hash)
		t->statesize = container_of(a, struct ahash_alg, halg.base)->halg.statesize;
	/* the crypto API gives a hash its fallback */
	if (!strcmp(a->cra_driver_name, "cmac(aes-eip93)") && !cmac_made)
		wrong("cmac: no software behind it: -EINVAL");
	if (!strcmp(a->cra_driver_name, "cmac(aes-eip93)"))
		t->fb = alloc_tfm(&soft_cmac.halg.base);
	if ((a->cra_init && a->cra_init(t)) || (a->init && a->init(t)))
		wrong("%s: no transform", a->cra_driver_name);
	t->maps = maps - before;
	tfm_maps += t->maps;
	return t;
}
void free_tfm(struct crypto_tfm *t)
{
	tfm_maps -= t->maps;
	if (t->__crt_alg->cra_exit)
		t->__crt_alg->cra_exit(t);
	if (t->__crt_alg->exit)
		t->__crt_alg->exit(t);
	if (t->fb)
		free_tfm(t->fb);
	kfree(t);
}
static bool has(const char *name)
{
	int i;

	for (i = 0; i < nalgs && strcmp(algs[i]->cra_driver_name, name); i++)
		;
	return i < nalgs;
}
static struct crypto_alg *find(const char *name)
{
	int i;

	for (i = 0; i < nalgs; i++)
		if (!strcmp(algs[i]->cra_driver_name, name))
			return algs[i];
	printf("the driver has no %s\n", name);
	exit(1);
}

/* the software AES the driver falls back to */
struct soft { u8 key[32]; int len; };
static int soft_setkey(struct crypto_skcipher *t, const u8 *key, unsigned int len)
{ struct soft *s = crypto_tfm_ctx(&t->base); memcpy(s->key, key, len); s->len = len; return 0; }
static void openssl_crypt(const char *mode, const u8 *key, int klen, const u8 *iv, const u8 *in, u8 *out, int n, bool enc);
static int soft_used;
static int soft_crypt(struct skcipher_request *r, bool enc)
{
	struct crypto_skcipher *t = crypto_skcipher_reqtfm(r);
	struct soft *s = crypto_tfm_ctx(&t->base);
	const char *name = t->base.__crt_alg->cra_name;
	u8 *b = malloc(r->cryptlen), *o = malloc(r->cryptlen + 16);

	soft_used++;
	sg_copy_to_buffer(r->src, 0, b, r->cryptlen);
	openssl_crypt(name, s->key, s->len, r->iv, b, o, r->cryptlen, enc);
	sg_copy_from_buffer(r->dst, 0, o, r->cryptlen);
	/* the IV for the next piece */
	if (!strncmp(name, "cbc", 3))
		memcpy(r->iv, (enc ? o : b) + r->cryptlen - 16, 16);
	if (!strncmp(name, "ctr", 3)) {
		u32 i;
		for (i = 0; i < DIV_ROUND_UP(r->cryptlen, 16); i++)
			crypto_inc(r->iv, 16);
	}
	free(b);
	free(o);
	return 0;
}
static int soft_enc(struct skcipher_request *r) { return soft_crypt(r, true); }
static int soft_dec(struct skcipher_request *r) { return soft_crypt(r, false); }
#define SOFT(n) { .setkey = soft_setkey, .encrypt = soft_enc, .decrypt = soft_dec, .ivsize = 16, \
	.base = { .cra_name = n, .cra_driver_name = "soft-" n, .cra_blocksize = 16, .cra_ctxsize = sizeof(struct soft) } }
static struct skcipher_alg soft[] = { SOFT("ecb(aes)"), SOFT("cbc(aes)"), SOFT("ctr(aes)") };

/* software GCM */
static int openssl_gcm(const u8 *key, int klen, const u8 *iv, const u8 *aad, int al,
		       const u8 *in, u8 *out, int n, u8 *tag, int auth, bool enc);
static int soft_gcm_setkey(struct crypto_aead *t, const u8 *key, unsigned int len)
{ struct soft *s = crypto_tfm_ctx(&t->base); memcpy(s->key, key, len); s->len = len; return 0; }
static int soft_gcm(struct aead_request *r, bool enc)
{
	struct crypto_aead *t = crypto_aead_reqtfm(r);
	struct soft *s = crypto_tfm_ctx(&t->base);
	int auth = t->base.authsize, al = r->assoclen, n = enc ? r->cryptlen : r->cryptlen - auth, err;
	u8 *b = malloc(al + n + 16), *o = malloc(n + 16);

	soft_used++;
	sg_copy_to_buffer(r->src, 0, b, al + r->cryptlen);
	err = openssl_gcm(s->key, s->len, r->iv, b, al, b + al, o, n, enc ? o + n : b + al + n, auth, enc);
	if (!err)
		sg_pcopy(r->dst, o, enc ? n + auth : n, al, true);
	free(b);
	free(o);
	return err;
}
static int soft_gcm_enc(struct aead_request *r) { return soft_gcm(r, true); }
static int soft_gcm_dec(struct aead_request *r) { return soft_gcm(r, false); }
static struct aead_alg soft_gcm_alg = {
	.setkey = soft_gcm_setkey, .encrypt = soft_gcm_enc, .decrypt = soft_gcm_dec, .ivsize = 12, .maxauthsize = 16,
	.base = { .cra_name = "gcm(aes)", .cra_driver_name = "soft-gcm", .cra_ctxsize = sizeof(struct soft) },
};

/* software authenc(). no_soft: a system that has none for it */
static const EVP_MD *md_of(const char *name);
struct soft_authenc { u8 key[200]; };
static bool no_soft;
static int soft_authenc_setkey(struct crypto_aead *t, const u8 *key, unsigned int len)
{ struct soft_authenc *s = crypto_tfm_ctx(&t->base); memcpy(s->key, key, len); return 0; }
static int soft_authenc(struct aead_request *r, bool enc)
{
	struct crypto_aead *t = crypto_aead_reqtfm(r);
	struct soft_authenc *s = crypto_tfm_ctx(&t->base);
	const char *name = t->base.__crt_alg->cra_name;
	int auth = t->base.authsize, al = r->assoclen, n = enc ? r->cryptlen : r->cryptlen - auth, err = 0;
	u8 *b = malloc(al + n + 64), *o = malloc(al + n + 64), mac[32];
	const u8 *ekey = s->key + 2 + s->key[0];
	unsigned int l;

	soft_used++;
	sg_copy_to_buffer(r->src, 0, b, al + r->cryptlen);
	memcpy(o, b, al);
	if (enc)
		openssl_crypt(strchr(name, ','), ekey, s->key[1], r->iv, b + al, o + al, n, true);
	HMAC(md_of(name), s->key + 2, s->key[0], enc ? o : b, al + n, mac, &l);
	if (!enc && memcmp(mac, b + al + n, auth))
		err = -EBADMSG;
	else if (n % t->base.__crt_alg->cra_blocksize)
		err = -EINVAL;
	else if (enc)
		memcpy(o + al + n, mac, auth);
	else
		openssl_crypt(strchr(name, ','), ekey, s->key[1], r->iv, b + al, o + al, n, false);
	if (!err)
		sg_copy_from_buffer(r->dst, 0, o, al + n + (enc ? auth : 0));
	free(b);
	free(o);
	return err;
}
static int soft_authenc_enc(struct aead_request *r) { return soft_authenc(r, true); }
static int soft_authenc_dec(struct aead_request *r) { return soft_authenc(r, false); }
static struct crypto_alg *soft_aead(const char *name, u32 mask)
{
	static struct aead_alg made[32];
	int i;

	if (!strcmp(name, "gcm(aes)"))
		return &soft_gcm_alg.base;
	if (!(mask & CRYPTO_ALG_ASYNC))
		wrong("%s: the software could be another engine", name);
	for (i = 0; i < naeads && strcmp(aeads[i]->base.cra_name, name); i++)
		;
	if (no_soft || i == naeads)
		return NULL;
	made[i] = (struct aead_alg){
		.setkey = soft_authenc_setkey, .encrypt = soft_authenc_enc, .decrypt = soft_authenc_dec,
		.ivsize = aeads[i]->ivsize, .maxauthsize = aeads[i]->maxauthsize,
		.base = { .cra_driver_name = "soft-authenc", .cra_blocksize = aeads[i]->base.cra_blocksize, .cra_ctxsize = sizeof(struct soft_authenc) },
	};
	strcpy(made[i].base.cra_name, name);
	return &made[i].base;
}
int crypto_aead_setauthsize(struct crypto_aead *t, unsigned int n)
{
	int err = !n || n > crypto_aead_maxauthsize(t) ? -EINVAL : aead_alg_of(t)->setauthsize ? aead_alg_of(t)->setauthsize(t, n) : 0;

	if (!err)
		t->base.authsize = n;
	return err;
}

/* software CMAC: the last block and what was before it */
struct soft_mac { u8 prev[16], last[16], n; };
static int soft_mac_setkey(struct crypto_ahash *t, const u8 *key, unsigned int len)
{ struct soft *s = crypto_tfm_ctx(&t->base); memcpy(s->key, key, len); s->len = len; return 0; }
static int soft_mac_init(struct ahash_request *r) { memset(r->ctx, 0, sizeof(struct soft_mac)); return 0; }
static void soft_mac_block(struct ahash_request *r)
{
	struct soft *s = crypto_tfm_ctx(r->base.tfm);
	struct soft_mac *m = (void *)r->ctx;
	AES_KEY k;

	AES_set_encrypt_key(s->key, s->len * 8, &k);
	crypto_xor(m->prev, m->last, 16);
	AES_encrypt(m->prev, m->prev, &k);
}
static int soft_mac_update(struct ahash_request *r)
{
	struct soft_mac *m = (void *)r->ctx;
	u8 *b = malloc(r->nbytes + 1);
	unsigned int i;

	sg_copy_to_buffer(r->src, 0, b, r->nbytes);
	for (i = 0; i < r->nbytes; i++) {
		if (m->n == 16) {
			soft_mac_block(r);
			m->n = 0;
		}
		m->last[m->n++] = b[i];
	}
	free(b);
	return 0;
}
static int soft_mac_final(struct ahash_request *r)
{
	struct soft *s = crypto_tfm_ctx(r->base.tfm);
	struct soft_mac *m = (void *)r->ctx;
	u8 k[16] = { 0 };
	AES_KEY key;
	int i, j;

	soft_used++;
	AES_set_encrypt_key(s->key, s->len * 8, &key);
	AES_encrypt(k, k, &key);
	for (j = 0; j < (m->n == 16 ? 1 : 2); j++) {
		u8 c = k[0] >> 7 ? 0x87 : 0;

		for (i = 0; i < 16; i++)
			k[i] = k[i] << 1 | (i < 15 ? k[i + 1] >> 7 : 0);
		k[15] ^= c;
	}
	if (m->n < 16) {
		memset(m->last + m->n, 0, 16 - m->n);
		m->last[m->n] = 0x80;
	}
	crypto_xor(m->last, k, 16);
	soft_mac_block(r);
	memcpy(r->result, m->prev, 16);
	return 0;
}
static int soft_mac_finup(struct ahash_request *r) { return soft_mac_update(r) ?: soft_mac_final(r); }
static int soft_mac_digest(struct ahash_request *r) { return soft_mac_init(r) ?: soft_mac_finup(r); }
static int soft_mac_export(struct ahash_request *r, void *o) { memcpy(o, r->ctx, sizeof(struct soft_mac)); return 0; }
static int soft_mac_import(struct ahash_request *r, const void *i) { memcpy(r->ctx, i, sizeof(struct soft_mac)); return 0; }
static int soft_mac_tfm(struct crypto_tfm *t) { t->reqsize = sizeof(struct soft_mac); return 0; }
static struct ahash_alg soft_cmac = {
	.init = soft_mac_init, .update = soft_mac_update, .final = soft_mac_final, .finup = soft_mac_finup,
	.digest = soft_mac_digest, .export = soft_mac_export, .import = soft_mac_import, .setkey = soft_mac_setkey,
	.halg = { .digestsize = 16, .statesize = sizeof(struct soft_mac), .base = { .cra_name = "cmac(aes)",
		.cra_driver_name = "soft-cmac", .hash = true, .cra_init = soft_mac_tfm, .cra_ctxsize = sizeof(struct soft) } },
};
int crypto_ahash_setkey(struct crypto_ahash *t, const u8 *key, unsigned int len)
{
	int err = ahash_alg_of(t)->setkey(t, key, len);

	return err || !t->base.fb ? err : crypto_ahash_setkey(crypto_ahash_fb(t), key, len);
}

struct crypto_ahash *crypto_alloc_ahash(const char *n, u32 t, u32 m) { (void)t; (void)m; return alloc_tfm(find(n)); }
struct crypto_aead *crypto_alloc_aead(const char *n, u32 t, u32 m)
{
	struct crypto_alg *a = m & CRYPTO_ALG_NEED_FALLBACK ? soft_aead(n, m) : find(n);

	struct crypto_aead *tfm;

	(void)t;
	if (!a)
		return ERR_PTR(-ENOENT);
	tfm = alloc_tfm(a);
	/* like the crypto API: the whole tag, until somebody says otherwise */
	tfm->base.authsize = crypto_aead_maxauthsize(tfm);
	return tfm;
}
struct crypto_skcipher *crypto_alloc_skcipher(const char *n, u32 t, u32 m)
{
	unsigned int i;

	(void)t;
	for (i = 0; (m & CRYPTO_ALG_NEED_FALLBACK) && i < ARRAY_SIZE(soft); i++)
		if (!strcmp(soft[i].base.cra_name, n))
			return alloc_tfm(&soft[i].base);
	return alloc_tfm(find(n));
}
#define ALLOC_REQ(type, tfm_t) \
struct type *type##_alloc(struct tfm_t *t, gfp_t gfp) \
{ struct type *r = kzalloc(sizeof(*r) + t->base.reqsize, gfp); \
  memset(r->ctx, 0xff, t->base.reqsize); r->base.tfm = &t->base; return r; }
ALLOC_REQ(ahash_request, crypto_ahash)
ALLOC_REQ(skcipher_request, crypto_skcipher)
ALLOC_REQ(aead_request, crypto_aead)

void crypto_req_done(void *data, int err)
{
	struct crypto_wait *w = data;

	if (err == -EINPROGRESS)
		return;
	w->err = err;
	w->done++;
}
int crypto_wait_req(int err, struct crypto_wait *w)
{
	int i;

	if (err == -EINPROGRESS || err == -EBUSY) {
		for (i = 0; i < 3 && !w->done; i++)
			engine_run();
		if (!w->done) {
			wrong("a request never ends");
			return -ETIMEDOUT;
		}
		err = w->err;
		w->done--;
	}
	if (w->done)
		wrong("a request ended twice");
	w->done = 0;
	return err;
}
int aes_expandkey(struct crypto_aes_ctx *c, const u8 *k, unsigned int n)
{
	if (n != 16 && n != 24 && n != 32)
		return -EINVAL;
	memcpy(c->key, k, n);
	c->len = n;
	return 0;
}
void aes_encrypt(const struct crypto_aes_ctx *c, u8 *out, const u8 *in)
{ AES_KEY k; AES_set_encrypt_key(c->key, c->len * 8, &k); AES_encrypt(in, out, &k); }
struct gf128mul_4k *gf128mul_init_4k_lle(const be128 *h)
{ struct gf128mul_4k *t = kzalloc(sizeof(*t), GFP_KERNEL); t->h = *h; return t; }
/* bit by bit, as in the standard (SP 800-38D) */
void gf128mul_4k_lle(be128 *a, const struct gf128mul_4k *key)
{
	u64 xh = be64toh(a->a), xl = be64toh(a->b), vh = be64toh(key->h.a), vl = be64toh(key->h.b), zh = 0, zl = 0;
	int i;

	for (i = 0; i < 128; i++) {
		u64 bit = -((i < 64 ? xh >> (63 - i) : xl >> (127 - i)) & 1), low = -(vl & 1);

		zh ^= vh & bit;
		zl ^= vl & bit;
		vl = vl >> 1 | vh << 63;
		vh = vh >> 1 ^ (low & 0xe1ULL << 56);
	}
	a->a = htobe64(zh);
	a->b = htobe64(zl);
}
void crypto_inc(u8 *a, unsigned int n) { while (n-- && !++a[n]) ; }
int crypto_authenc_extractkeys(struct crypto_authenc_keys *k, const u8 *key, unsigned int len)
{
	k->authkeylen = key[0]; k->enckeylen = key[1];
	k->authkey = key + 2; k->enckey = key + 2 + key[0];
	return len == 2U + key[0] + key[1] ? 0 : -EINVAL;
}

/* ---- the right answers ---- */

static const EVP_MD *md_of(const char *name)
{
	return strstr(name, "md5") ? EVP_md5() : strstr(name, "sha1") ? EVP_sha1() :
	       strstr(name, "sha224") ? EVP_sha224() : EVP_sha256();
}
static void openssl_crypt(const char *mode, const u8 *key, int klen, const u8 *iv, const u8 *in, u8 *out, int n, bool enc)
{
	const char *m = strstr(mode, "cbc(") ? "CBC" : strstr(mode, "ecb(") ? "ECB" : "CTR";
	EVP_CIPHER_CTX *c = EVP_CIPHER_CTX_new();
	u8 k[36], riv[16] = { 0 };
	char name[32];
	int l;

	memcpy(k, key, klen);
	if (strstr(mode, "rfc3686")) {
		klen -= 4;
		memcpy(riv, key + klen, 4);
		memcpy(riv + 4, iv, 8);
		riv[15] = 1;
		iv = riv;
	}
	if (strstr(mode, "des")) {
		if (klen == 8) {	/* DES is 3DES with one key three times */
			memcpy(k + 8, k, 8);
			memcpy(k + 16, k, 8);
		}
		snprintf(name, sizeof(name), "DES-EDE3-%s", m);
	} else {
		snprintf(name, sizeof(name), "AES-%d-%s", klen * 8, m);
	}
	if (!EVP_CipherInit_ex(c, EVP_get_cipherbyname(name), NULL, k, iv, enc)) {
		printf("OpenSSL has no %s\n", name);
		exit(1);
	}
	EVP_CIPHER_CTX_set_padding(c, 0);
	EVP_CipherUpdate(c, out, &l, in, n);
	EVP_CIPHER_CTX_free(c);
}

static int openssl_gcm(const u8 *key, int klen, const u8 *iv, const u8 *aad, int al,
		       const u8 *in, u8 *out, int n, u8 *tag, int auth, bool enc)
{
	const EVP_CIPHER *m = klen == 16 ? EVP_aes_128_gcm() : klen == 24 ? EVP_aes_192_gcm() : EVP_aes_256_gcm();
	EVP_CIPHER_CTX *c = EVP_CIPHER_CTX_new();
	int l, ok;

	EVP_CipherInit_ex(c, m, NULL, key, iv, enc);
	EVP_CipherUpdate(c, NULL, &l, aad, al);
	EVP_CipherUpdate(c, out, &l, in, n);
	if (!enc)
		EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_SET_TAG, auth, tag);
	ok = EVP_CipherFinal_ex(c, out + l, &l);
	if (enc)
		EVP_CIPHER_CTX_ctrl(c, EVP_CTRL_GCM_GET_TAG, auth, tag);
	EVP_CIPHER_CTX_free(c);
	return ok ? 0 : -EBADMSG;
}

/* ---- tests ---- */

/* buf in up to @parts pieces; what 0: pages of their own at any place, 1: 32-bit aligned, 2: whole pages */
static struct scatterlist *make_sg(const u8 *buf, size_t n, int parts, int what)
{
	struct scatterlist *sg = kzalloc(sizeof(*sg) * parts, 0);
	size_t at = 0;
	int i;

	sg_init_table(sg, parts);
	for (i = 0; i < parts; i++) {
		size_t len = i == parts - 1 ? n - at : rnd((n - at) / 2 + 1) & (what ? ~15U : ~0U);
		int off = what == 0 ? rnd(64) : what == 1 ? 4 * rnd(16) : 0;
		u8 *p = kzalloc(off + len, 0);

		if (buf)
			memcpy(p + off, buf + at, len);
		sg_set_buf(&sg[i], p + off, len);
		at += len;
	}
	return sg;
}
static void free_sg(struct scatterlist *sg)
{
	struct scatterlist *s;

	for (s = sg; s; s = sg_next(s))
		kfree((u8 *)s->addr - s->offset % PAGE_SIZE);
	kfree(sg);
}
static void same(const u8 *a, const u8 *b, size_t n, const char *fmt, const char *name, size_t len)
{
	size_t i;

	for (i = 0; i < n; i++)
		if (a[i] != b[i]) {
			char t[200];
			snprintf(t, sizeof(t), fmt, name, len);
			wrong("%s: byte %zu is wrong", t, i);
			return;
		}
}
static void nothing_left(void)
{
	if (maps != tfm_maps)
		wrong("%d mappings for the engine are left", maps - tfm_maps);
	maps = tfm_maps;
}

static void hash_one(const char *name, size_t n, int how)
{
	struct crypto_ahash *t = crypto_alloc_ahash(name, 0, 0);
	u8 *data = malloc(n + 1), want[32], key[100];
	u8 *out = kzalloc(32, 0), *saved = kzalloc(crypto_ahash_statesize(t), 0);
	unsigned int l = 0, klen = 1 + rnd(99), ds = crypto_ahash_digestsize(t);
	struct ahash_request *r = ahash_request_alloc(t, 0);
	struct scatterlist *sg;
	DECLARE_CRYPTO_WAIT(w);
	int err = 0;

	fill(data, n);
	fill(key, klen);
	if (strstr(name, "hmac")) {
		if (crypto_ahash_setkey(t, key, klen))
			wrong("%s: setkey", name);
		HMAC(md_of(name), key, klen, data, n, want, &l);
	} else if (strstr(name, "cmac")) {
		CMAC_CTX *c = CMAC_CTX_new();
		size_t cl;

		fill(key, 16);
		if (crypto_ahash_setkey(t, key, 16))
			wrong("%s: setkey", name);
		CMAC_Init(c, key, 16, EVP_aes_128_cbc(), NULL);
		CMAC_Update(c, data, n);
		CMAC_Final(c, want, &cl);
		CMAC_CTX_free(c);
	} else {
		EVP_Digest(data, n, want, &l, md_of(name), NULL);
	}
	ahash_request_set_callback(r, CRYPTO_TFM_REQ_MAY_SLEEP, crypto_req_done, &w);
	if (how == 0) {
		sg = make_sg(data, n, 1 + rnd(4), 0);
		ahash_request_set_crypt(r, sg, out, n);
		err = crypto_wait_req(crypto_ahash_digest(r), &w);
		free_sg(sg);
	} else {	/* in pieces, and put aside in between */
		size_t at = 0, m;

		err = crypto_ahash_init(r);
		while (!err && at < n) {
			m = 1 + rnd(n - at);
			sg = make_sg(data + at, m, 1 + rnd(3), 0);
			ahash_request_set_crypt(r, sg, out, m);
			err = crypto_wait_req(crypto_ahash_update(r), &w);
			at += m;
			nothing_left();
			free_sg(sg);
			if (!err && rnd(2)) {
				err = ahash_alg_of(t)->export(r, saved);
				if (!err)
					err = ahash_alg_of(t)->import(r, saved);
			}
		}
		if (!err)
			err = crypto_wait_req(crypto_ahash_final(r), &w);
	}
	if (err)
		wrong("%s, %zu bytes: error %d", name, n, err);
	same(out, want, ds, "%s, %zu bytes", name, n);
	nothing_left();
	ahash_request_free(r);
	kfree(out);
	kfree(saved);
	crypto_free_ahash(t);
	free(data);
}

static const char *ciphers[] = {
	"ecb(aes-eip93)", "cbc(aes-eip93)", "ctr(aes-eip93)", "rfc3686(ctr(aes-eip93))",
	"ecb(des-eip93)", "cbc(des-eip93)", "ecb(des3_ede-eip93)", "cbc(des3_ede-eip93)",
};
static void next_iv(const char *name, const u8 *first, const u8 *ct, size_t n, int bs, u8 *iv)
{
	memcpy(iv, first, 16);
	if (strstr(name, "cbc"))
		memcpy(iv, ct + n - bs, bs);
	else if (!strncmp(name, "ctr", 3))
		for (n = DIV_ROUND_UP(n, 16); n; n--)
			crypto_inc(iv, 16);
}
/* where: a page for the destination, -1 for any */
static int cipher_one(const char *name, size_t n, int parts, int what, bool in_place, int where)
{
	struct crypto_skcipher *t = crypto_alloc_skcipher(name, 0, 0);
	bool des = strstr(name, "des"), des1 = des && !strstr(name, "des3"), rfc = strstr(name, "rfc3686");
	int klen = des1 ? 8 : des ? 24 : 16 + 8 * rnd(3) + (rfc ? 4 : 0), bs = des ? 8 : 16, err, back;
	u8 key[40], iv[16], *civ = kzalloc(16, 0), want_iv[16];
	u8 *pt = malloc(n), *ct = malloc(n), *got = malloc(n);
	struct skcipher_request *r = skcipher_request_alloc(t, 0);
	struct scatterlist *src, *dst;
	DECLARE_CRYPTO_WAIT(w);

	fill(key, sizeof(key));
	fill(iv, 16);
	if (!strncmp(name, "ctr", 3) && rnd(2))
		memset(iv + 11, 0xff, 5), iv[15] = rnd(256);	/* the counter overflows */
	fill(pt, n);
	openssl_crypt(name, key, klen, iv, pt, ct, n, true);
	err = crypto_skcipher_setkey(t, key, klen);
	skcipher_request_set_callback(r, CRYPTO_TFM_REQ_MAY_SLEEP, crypto_req_done, &w);
	for (back = 1; back >= 0 && !err; back--) {	/* decrypt first, then encrypt with the same key */
		src = make_sg(back ? ct : pt, n, parts, what);
		if (in_place) {
			dst = src;
		} else if (where >= 0) {
			u8 *p = get_pages(n, false, where);

			dst = kzalloc(sizeof(*dst), 0);
			sg_init_one(dst, p, n);
		} else {
			dst = make_sg(NULL, n, 1 + rnd(parts), what);
		}
		memcpy(civ, iv, 16);
		skcipher_request_set_crypt(r, src, dst, n, civ);
		err = crypto_wait_req(back ? crypto_skcipher_decrypt(r) : crypto_skcipher_encrypt(r), &w);
		sg_pcopy(dst, got, n, 0, false);
		if (!err) {
			same(got, back ? pt : ct, n, back ? "%s, %zu bytes decrypted" : "%s, %zu bytes encrypted", name, n);
			next_iv(name, iv, ct, n, bs, want_iv);
			if (!strstr(name, "ecb"))
				same(civ, want_iv, rfc ? 8 : bs, "%s, %zu bytes, the next IV", name, n);
		}
		nothing_left();
		if (src != dst)
			free_sg(dst);
		free_sg(src);
	}
	kfree(r);
	kfree(civ);
	crypto_free_skcipher(t);
	free(pt); free(ct); free(got);
	return err;
}

static int aead_one(struct aead_alg *a, size_t n, int parts, bool in_place, bool spoil, int auth, int akey)
{
	const char *name = a->base.cra_name;
	struct crypto_aead *t = alloc_tfm(&a->base);
	bool des = strstr(name, "des"), des1 = des && !strstr(name, "des3"), rfc = strstr(name, "rfc3686");
	int ekey = des1 ? 8 : des ? 24 : 16 + 8 * rnd(3) + (rfc ? 4 : 0), al = 8 + 4 * rnd(5), err, back;
	size_t total = al + n + auth;
	u8 key[200], *iv = kzalloc(16, 0), first[16], mac[32];
	u8 *clear = malloc(total), *sealed = malloc(total), *got = malloc(total);
	struct aead_request *r = aead_request_alloc(t, 0);
	struct scatterlist *src, *dst;
	DECLARE_CRYPTO_WAIT(w);
	unsigned int l;

	key[0] = akey; key[1] = ekey;
	fill(key + 2, akey + ekey);
	fill(first, 16);
	fill(clear, total);
	memcpy(sealed, clear, al);
	openssl_crypt(strchr(name, ','), key + 2 + akey, ekey, first, clear + al, sealed + al, n, true);
	HMAC(md_of(name), key + 2, akey, sealed, al + n, mac, &l);
	memcpy(sealed + al + n, mac, auth);
	if (spoil)
		sealed[al + rnd(n + auth)] ^= 1;
	crypto_aead_setauthsize(t, auth);
	err = a->setkey(t, key, 2 + akey + ekey);
	aead_request_set_callback(r, CRYPTO_TFM_REQ_MAY_SLEEP, crypto_req_done, &w);
	for (back = 1; back >= spoil && !err; back--) {
		src = make_sg(back ? sealed : clear, total, parts, 1);
		dst = in_place ? src : make_sg(NULL, total, 1 + rnd(parts), 1);
		memcpy(iv, first, 16);
		r->src = src; r->dst = dst; r->assoclen = al; r->iv = iv;
		r->cryptlen = back ? n + auth : n;
		err = crypto_wait_req(back ? a->decrypt(r) : a->encrypt(r), &w);
		sg_pcopy(dst, got, total, 0, false);
		if (!err)
			same(got + al, (back ? clear : sealed) + al, back ? n : n + auth,
			     back ? "%s, %zu bytes opened" : "%s, %zu bytes sealed", name, n);
		nothing_left();
		if (src != dst)
			free_sg(dst);
		free_sg(src);
	}
	kfree(r);
	kfree(iv);
	crypto_free_aead(t);
	free(clear); free(sealed); free(got);
	return err;
}

/*
 * Changed messages, in the header, the IV, the data, the tag or the length,
 * among good ones, in the ring at once. Every changed one must be refused,
 * every good one taken.
 * @broken: an engine whose digest is of no use: then nothing may be taken.
 */
enum change { GOOD, HEADER, IV, DATA, TAG, TAG_LAST, NO_TAG, CUT, CHANGES };
struct msg { struct aead_request *r; struct scatterlist *src, *dst; u8 *iv, *clear; enum change f; int ended, err; size_t n; };
static void msg_done(void *data, int err) { struct msg *m = data; m->ended++; m->err = err; }
static void changed(struct aead_alg *a, int auth, int ekey, bool in_place, int parts, bool quiet, bool broken)
{
	static const char *what[] = { "a good message", "a changed header", "a changed IV", "changed data", "a changed tag",
		"a changed last bit of the tag", "a tag of zeros", "a message cut by a block" };
	const char *name = a->base.cra_name;
	struct crypto_aead *t = alloc_tfm(&a->base);
	struct msg m[2 * CHANGES];
	u8 key[2 + 32 + 40] = { 32, ekey };
	int i, al = 24, ivs = min_t(int, a->ivsize, 16);
	unsigned int l;

	fill(key + 2, 72);
	if (crypto_aead_setauthsize(t, auth) || a->setkey(t, key, 2 + 32 + ekey))
		wrong("%s: setkey", name);
	for (i = 0; i < 2 * CHANGES; i++) {
		size_t n = 32 * (1 + rnd(i % 3 ? 46 : 2)), total = al + n + auth;
		u8 *sealed = malloc(total), mac[32];

		m[i] = (struct msg){ .r = aead_request_alloc(t, 0), .iv = kzalloc(16, 0), .clear = malloc(total), .n = n,
				     .f = i % 2 ? i / 2 : GOOD };
		fill(m[i].iv, ivs);
		fill(m[i].clear, total);
		memcpy(sealed, m[i].clear, al);
		/* IPsec: the IV is part of what is hashed, before the data */
		memcpy(sealed + al - ivs, m[i].iv, ivs);
		openssl_crypt(strchr(name, ','), key + 34, ekey, m[i].iv, m[i].clear + al, sealed + al, n, true);
		HMAC(md_of(name), key + 2, 32, sealed, al + n, mac, &l);
		memcpy(sealed + al + n, mac, auth);
		switch (m[i].f) {
		case HEADER: sealed[rnd(al - ivs)] ^= 1 << rnd(8); break;
		case IV: sealed[al - 1 - rnd(ivs)] ^= 1 << rnd(8); break;
		case DATA: sealed[al + rnd(n)] ^= 1 << rnd(8); break;
		case TAG: sealed[al + n + rnd(auth)] ^= 1 << rnd(8); break;
		case TAG_LAST: sealed[total - 1] ^= 1; break;
		case NO_TAG: memset(sealed + al + n, 0, auth); break;
		case CUT: memmove(sealed + al + n - 16, sealed + al + n, auth); total -= 16; break;
		default: break;
		}
		m[i].src = make_sg(sealed, total, parts, 1);
		m[i].dst = in_place ? m[i].src : make_sg(NULL, total - auth, 1, 1);
		aead_request_set_callback(m[i].r, quiet ? CRYPTO_TFM_REQ_DMA_QUIET : 0, msg_done, &m[i]);
		aead_request_set_crypt(m[i].r, m[i].src, m[i].dst, total - al, m[i].iv);
		aead_request_set_ad(m[i].r, al);
		free(sealed);
		l = a->decrypt(m[i].r);
		/* the processor has done it when the call comes back */
		if (auth % 4)
			msg_done(&m[i], l);
		else if ((int)l != -EINPROGRESS)
			wrong("%s: %s: error %d", name, what[m[i].f], (int)l);
	}
	engine_run();
	for (i = 0; i < 2 * CHANGES; i++) {
		int want = m[i].f || broken ? -EBADMSG : 0;
		u8 *got = malloc(m[i].n + al);

		if (m[i].ended != 1)
			wrong("%s: %s ended %d times", name, what[m[i].f], m[i].ended);
		else if (m[i].err != want)
			wrong("%s, tag of %d bytes: %s: error %d, want %d", name, auth, what[m[i].f], m[i].err, want);
		if (!m[i].err) {
			sg_pcopy(m[i].dst, got, m[i].n, al, false);
			same(got, m[i].clear + al, m[i].n, "%s, %zu bytes opened", name, m[i].n);
		}
		free(got);
		if (m[i].dst != m[i].src)
			free_sg(m[i].dst);
		free_sg(m[i].src);
		kfree(m[i].iv); kfree(m[i].r); free(m[i].clear);
	}
	nothing_left();
	crypto_free_aead(t);
}

/*
 * One key, and messages of every length: @auth bytes of tag (0: nobody says how
 * many, then it is the whole digest), headers and texts that are no words, no
 * header, no text. The engine does what it can, the processor the rest, and
 * nobody gets a wrong answer. Without software that rest is refused.
 */
static void lengths(struct aead_alg *a, int auth, int rounds)
{
	static const int headers[] = { 0, 1, 8, 12, 13, 24, 1016, 1020, 1021, 1024, 1028, 1500 };
	const char *name = a->base.cra_name;
	struct crypto_aead *t = alloc_tfm(&a->base);
	bool des = strstr(name, "des"), des1 = des && !strstr(name, "des3");
	int ekey = des1 ? 8 : des ? 24 : 16 + 8 * rnd(3) + (strstr(name, "rfc3686") ? 4 : 0), fixed = -1, i, err, want;
	int bs = a->base.cra_blocksize;
	u8 key[200] = { 20, ekey }, *iv = kzalloc(16, 0), first[16], mac[32];
	struct aead_request *r = aead_request_alloc(t, 0);
	DECLARE_CRYPTO_WAIT(w);
	unsigned int l;

	fill(key + 2, 20 + ekey);
	if (auth && crypto_aead_setauthsize(t, auth)) {
		if (!no_soft || !(auth % 4))
			wrong("%s: a tag of %d bytes is refused", name, auth);
		goto out;
	}
	if (no_soft && auth % 4)
		wrong("%s: takes a tag of %d bytes, and nobody can make it", name, auth);
	auth = auth ?: (int)a->maxauthsize;
	if (a->setkey(t, key, 2 + 20 + ekey))
		wrong("%s: setkey", name);
	for (i = 0; i < rounds; i++) {
		int al = rnd(3) ? headers[rnd(ARRAY_SIZE(headers))] : fixed > 0 ? fixed : (int)rnd(40), soft = soft_used;
		size_t n = (rnd(5) ? 1 + rnd(1500) : rnd(3)) / bs * bs, total;
		bool back = rnd(2), spoil = back && !rnd(4), in_place = rnd(2), can;
		u8 *clear, *sealed, *got;
		struct scatterlist *src, *dst;

		if (!rnd(200))
			n = EIP93_MAX_LEN - 16 + bs * rnd(64 / bs);
		total = al + n + auth;
		clear = malloc(total); sealed = malloc(total); got = malloc(total);
		can = !(auth % 4) && !(al % 4) && !(n % 4) && n && al <= 1020 && al + n <= EIP93_MAX_LEN;
		if (can && fixed < 0)
			fixed = al;
		can = can && al == fixed;
		fill(first, 16);
		fill(clear, total);
		memcpy(sealed, clear, al);
		openssl_crypt(strchr(name, ','), key + 22, ekey, first, clear + al, sealed + al, n, true);
		HMAC(md_of(name), key + 2, 20, sealed, al + n, mac, &l);
		memcpy(sealed + al + n, mac, auth);
		/* in the tag: then any length of it finds the change */
		if (spoil)
			sealed[al + n + rnd(auth)] ^= 1 << rnd(8);
		src = make_sg(back ? sealed : clear, total, 1 + rnd(3), rnd(3));
		dst = in_place ? src : make_sg(NULL, total, 1 + rnd(3), rnd(3));
		memcpy(iv, first, 16);
		aead_request_set_callback(r, CRYPTO_TFM_REQ_MAY_SLEEP, crypto_req_done, &w);
		aead_request_set_crypt(r, src, dst, back ? n + auth : n, iv);
		aead_request_set_ad(r, al);
		err = crypto_wait_req(back ? crypto_aead_decrypt(r) : crypto_aead_encrypt(r), &w);
		want = !can && no_soft ? -EINVAL : spoil ? -EBADMSG : 0;
		/* there is no bounce buffer of a megabyte */
		if (err != want && !(err == -ENOMEM && n > SZ_1M / 2))
			wrong("%s, header %d, text %zu, tag %d, %s: error %d, want %d", name, al, n, auth,
			      back ? "opened" : "sealed", err, want);
		if (soft_used - soft != (!can && !no_soft))
			wrong("%s, header %d, text %zu, tag %d: done by the %s", name, al, n, auth, can ? "processor" : "engine");
		sg_pcopy(dst, got, total, 0, false);
		if (!err)
			same(got + al, (back ? clear : sealed) + al, back ? n : n + auth,
			     back ? "%s, %zu bytes opened" : "%s, %zu bytes sealed", name, n);
		nothing_left();
		if (src != dst)
			free_sg(dst);
		free_sg(src);
		free(clear); free(sealed); free(got);
	}
out:
	kfree(r);
	kfree(iv);
	crypto_free_aead(t);
}

/* AES-GCM. spoil: a bit of the sealed message is wrong. Returns how the processor was used. */
static int gcm_one(size_t n, int al, int auth, int parts, int what, bool in_place, bool spoil, u32 flags)
{
	struct crypto_aead *t = crypto_alloc_aead("gcm(aes-eip93)", 0, 0);
	int klen = 16 + 8 * rnd(3), err, back, soft = soft_used;
	size_t total = al + n + auth, i;
	u8 key[32], *iv = kzalloc(12, 0), first[12];
	u8 *clear = malloc(total), *sealed = malloc(total), *got = malloc(total);
	struct aead_request *r;
	struct scatterlist *src, *dst;
	DECLARE_CRYPTO_WAIT(w);

	fill(key, klen);
	fill(first, 12);
	fill(clear, total);
	memcpy(sealed, clear, al);
	openssl_gcm(key, klen, first, clear, al, clear + al, sealed + al, n, sealed + al + n, auth, true);
	if (spoil)
		sealed[rnd(total)] ^= 1 << rnd(8);
	/* a second key must replace the first */
	if (crypto_aead_setkey(t, key + 4, 16) || crypto_aead_setkey(t, key, klen) || crypto_aead_setauthsize(t, auth))
		wrong("gcm: setkey");
	r = aead_request_alloc(t, 0);
	aead_request_set_callback(r, flags, crypto_req_done, &w);
	for (back = 1; back >= spoil; back--) {
		src = make_sg(back ? sealed : clear, total, parts, what);
		dst = in_place ? src : make_sg(NULL, total, 1 + rnd(parts), what);
		memcpy(iv, first, 12);
		aead_request_set_crypt(r, src, dst, back ? n + auth : n, iv);
		aead_request_set_ad(r, al);
		if (n >= 16)
			secret = clear + al + (n - 16) / 32 * 16;
		err = crypto_wait_req(back ? crypto_aead_decrypt(r) : crypto_aead_encrypt(r), &w);
		secret = NULL;
		sg_pcopy(dst, got, total, 0, false);
		if (err != (spoil ? -EBADMSG : 0))
			wrong("gcm, %zu bytes, %s: error %d", n, back ? "opened" : "sealed", err);
		if (!err)
			same(got + al, (back ? clear : sealed) + al, back ? n : n + auth,
			     back ? "%s, %zu bytes opened" : "%s, %zu bytes sealed", "gcm", n);
		for (i = al; spoil && i + 16 <= al + n; i += 16)
			if (!memcmp(got + i, clear + i, 16)) {
				wrong("gcm, %zu bytes: plain text of a message that is not authentic", n);
				break;
			}
		if (memcmp(iv, first, 12))
			wrong("gcm: the IV of the caller was changed");
		nothing_left();
		if (src != dst)
			free_sg(dst);
		free_sg(src);
	}
	kfree(r);
	kfree(iv);
	crypto_free_aead(t);
	free(clear); free(sealed); free(got);
	return soft_used - soft;
}

/* AES-CMAC in one call */
static int cmac_one(size_t n, int parts, int what, u32 flags)
{
	struct crypto_ahash *t = crypto_alloc_ahash("cmac(aes-eip93)", 0, 0);
	int klen = 16 + 8 * rnd(3), err, soft = soft_used;
	u8 key[32], want[16], *out = kzalloc(16, 0), *data = malloc(n + 1);
	CMAC_CTX *c = CMAC_CTX_new();
	struct ahash_request *r;
	struct scatterlist *sg;
	DECLARE_CRYPTO_WAIT(w);
	size_t l;

	fill(key, klen);
	fill(data, n);
	CMAC_Init(c, key, klen, klen == 16 ? EVP_aes_128_cbc() : klen == 24 ? EVP_aes_192_cbc() : EVP_aes_256_cbc(), NULL);
	CMAC_Update(c, data, n);
	CMAC_Final(c, want, &l);
	CMAC_CTX_free(c);
	if (crypto_ahash_setkey(t, key, klen))
		wrong("cmac: setkey");
	r = ahash_request_alloc(t, 0);
	sg = make_sg(data, n, parts, what);
	ahash_request_set_callback(r, flags, crypto_req_done, &w);
	ahash_request_set_crypt(r, sg, out, n);
	if (n >= 16)
		secret = data + (n - 16) / 32 * 16;
	err = crypto_wait_req(crypto_ahash_digest(r), &w);
	secret = NULL;
	if (err)
		wrong("cmac, %zu bytes: error %d", n, err);
	same(out, want, 16, "%s, %zu bytes", "cmac", n);
	nothing_left();
	free_sg(sg);
	ahash_request_free(r);
	kfree(out);
	crypto_free_ahash(t);
	free(data);
	return soft_used - soft;
}

/* many requests before the engine does the first */
struct one { struct skcipher_request *r; int ended; u8 iv[16]; };
static void one_done(void *data, int err)
{
	struct one *o = data;

	o->ended++;
	if (err)
		wrong("error %d", err);
}
static void many(int n, int parts, u32 flags)
{
	struct crypto_skcipher *t = crypto_alloc_skcipher("cbc(aes-eip93)", 0, 0);
	struct one *o = kzalloc(n * sizeof(*o), 0);
	u8 key[16], *pt = malloc(1024), *ct = malloc(1024);
	struct scatterlist *sg[2000];
	int i, err, refused = 0;

	fill(key, 16);
	fill(pt, 1024);
	crypto_skcipher_setkey(t, key, 16);
	for (i = 0; i < n; i++) {
		sg[i] = make_sg(pt, 1024, parts, 2);
		fill(o[i].iv, 16);
		o[i].r = skcipher_request_alloc(t, 0);
		skcipher_request_set_callback(o[i].r, flags, one_done, &o[i]);
		openssl_crypt("cbc(aes)", key, 16, o[i].iv, pt, ct, 1024, true);
		skcipher_request_set_crypt(o[i].r, sg[i], sg[i], 1024, o[i].iv);
		no_sleep = !flags;
		err = crypto_skcipher_encrypt(o[i].r);
		no_sleep = false;
		if (err != -EINPROGRESS) {
			if (err)
				wrong("request %d: error %d", i, err);
			refused++;
			o[i].ended++;
		}
	}
	engine_run();
	engine_run();
	for (i = 0; i < n; i++) {
		if (o[i].ended != 1)
			wrong("request %d of %d ended %d times", i, n, o[i].ended);
		kfree(o[i].r);
		free_sg(sg[i]);
	}
	if (refused > n - EIP93_RING_NUM / 2 / parts)
		wrong("%d of %d requests refused", refused, n);
	nothing_left();
	kfree(o);
	crypto_free_skcipher(t);
	free(pt); free(ct);
}

/* the caller frees its request as soon as it has the result */
/* packets of a VPN: the network's code must not sleep. What does not fit the
   ring is refused at once, before anything of it is queued */
struct packet { struct aead_request *r; struct scatterlist *sg; u8 iv[16]; bool sent; int ended; };
static void packet_done(void *data, int err)
{
	struct packet *p = data;

	p->ended++;
	if (err)
		wrong("packet: error %d", err);
}
static void packets(struct aead_alg *a, int n, bool fast)
{
	struct crypto_aead *t = alloc_tfm(&a->base);
	struct packet *p = kzalloc(n * sizeof(*p), 0);
	u8 key[2 + 32 + 16] = { 32, 16 }, clear[16 + 1408 + 16];
	int i, err, sent = 0;

	fill(key + 2, 48);
	fill(clear, sizeof(clear));
	a->setauthsize(t, 16);
	if (a->setkey(t, key, sizeof(key)))
		wrong("setkey");
	no_sleep = true;
	for (i = 0; i < n; i++) {
		p[i].sg = make_sg(clear, sizeof(clear), 1 + i % 3, 1);
		fill(p[i].iv, 16);
		p[i].r = aead_request_alloc(t, 0);
		aead_request_set_callback(p[i].r, 0, packet_done, &p[i]);
		p[i].r->src = p[i].r->dst = p[i].sg;
		p[i].r->assoclen = 16; p[i].r->cryptlen = 1408; p[i].r->iv = p[i].iv;
		err = a->encrypt(p[i].r);
		p[i].sent = err == -EINPROGRESS;
		sent += p[i].sent;
		if (!p[i].sent && err != -ENOSPC)
			wrong("packet %d: error %d", i, err);
		if (fast && i % 100 == 99)
			engine_run();
	}
	no_sleep = false;
	engine_run();
	engine_run();
	for (i = 0; i < n; i++) {
		if (p[i].ended != p[i].sent)
			wrong("packet %d of %d ended %d times", i, n, p[i].ended);
		kfree(p[i].r);
		free_sg(p[i].sg);
	}
	if (fast ? sent != n : sent < EIP93_RING_NUM / 8 || sent >= EIP93_RING_NUM)
		wrong("%d of %d packets were taken", sent, n);
	nothing_left();
	kfree(p);
	crypto_free_aead(t);
}

/*
 * A packet as IPsec has it, in the middle of a page with other things before
 * and behind it: sealed or opened in place, @quiet or not. Returns what was
 * copied for it.
 */
static u64 vpn_one(struct aead_alg *a, size_t n, int off, int auth, bool back, bool quiet, bool spoil)
{
	struct crypto_aead *t = alloc_tfm(&a->base);
	int al = back ? 24 : 8, err;
	size_t total = al + n + auth, i;
	u8 key[2 + 32 + 32] = { 32, 32 }, *iv = kzalloc(16, 0), first[16], mac[32], *page = kzalloc(PAGE_SIZE, 0), before[PAGE_SIZE];
	u8 *clear = malloc(total), *sealed = malloc(total);
	struct aead_request *r = aead_request_alloc(t, 0);
	struct scatterlist sg;
	DECLARE_CRYPTO_WAIT(w);
	unsigned int l;
	u64 copied;

	fill(key + 2, 64); fill(first, 16); fill(clear, total); fill(page, PAGE_SIZE);
	memcpy(sealed, clear, al);
	openssl_crypt("cbc(aes)", key + 34, 32, first, clear + al, sealed + al, n, true);
	HMAC(md_of(a->base.cra_name), key + 2, 32, sealed, al + n, mac, &l);
	memcpy(sealed + al + n, mac, auth);
	if (spoil)
		sealed[rnd(total)] ^= 1;
	memcpy(page + off, back ? sealed : clear, total);
	memcpy(before, page, PAGE_SIZE);
	a->setkey(t, key, sizeof(key));
	crypto_aead_setauthsize(t, auth);
	sg_init_one(&sg, page + off, total);
	aead_request_set_callback(r, quiet ? CRYPTO_TFM_REQ_DMA_QUIET : 0, crypto_req_done, &w);
	memcpy(iv, first, 16);
	aead_request_set_crypt(r, &sg, &sg, back ? n + auth : n, iv);
	aead_request_set_ad(r, al);
	copied = did.copied;
	no_sleep = true;
	err = crypto_wait_req(back ? a->decrypt(r) : a->encrypt(r), &w);
	no_sleep = false;
	copied = did.copied - copied;
	if (err != (spoil ? -EBADMSG : 0))
		wrong("%s: a packet of %zu bytes: error %d", a->base.cra_name, n, err);
	if (!spoil)
		same(page + off, back ? clear : sealed, back ? al + n : total, back ? "%s, %zu bytes opened" : "%s, %zu bytes sealed",
		     a->base.cra_name, n);
	for (i = 0; i < PAGE_SIZE; i++)
		if ((i < (size_t)off || i >= off + total) && page[i] != before[i]) {
			wrong("byte %zd beside the packet was changed", (ssize_t)i - off);
			break;
		}
	nothing_left();
	kfree(page); kfree(iv); kfree(r);
	crypto_free_aead(t);
	free(clear); free(sealed);
	return copied;
}

/* what one packet of 1,400 bytes costs the processor, with @deep of them in the ring all the time */
static void costs(struct aead_alg *a, int deep, int rounds)
{
	struct crypto_aead *t = alloc_tfm(&a->base);
	struct packet *p = kzalloc(deep * sizeof(*p), 0);
	struct scatterlist *sg = kzalloc(deep * sizeof(*sg), 0);
	u8 key[2 + 32 + 16] = { 32, 16 }, *buf = kzalloc(deep * PAGE_SIZE, 0);
	int i, n = deep * rounds;

	a->setkey(t, key, sizeof(key));
	crypto_aead_setauthsize(t, 16);
	for (i = 0; i < deep; i++) {
		sg_init_one(&sg[i], buf + i * PAGE_SIZE + 60, 8 + 1424 + 16);
		p[i].r = aead_request_alloc(t, 0);
		aead_request_set_callback(p[i].r, CRYPTO_TFM_REQ_DMA_QUIET, packet_done, &p[i]);
		aead_request_set_crypt(p[i].r, &sg[i], &sg[i], 1424, p[i].iv);
		aead_request_set_ad(p[i].r, 8);
	}
	memset(&did, 0, sizeof(did));
	for (i = 0; i < n; i++) {
		if (a->encrypt(p[i % deep].r) != -EINPROGRESS)
			wrong("packet %d was not taken", i);
		/* half a ring of them ahead, then one comes for each that goes */
		if (i >= deep / 2)
			engine_step();
	}
	engine_run();
	for (i = 0; i < deep; i++) {
		if (p[i].ended != rounds)
			wrong("packet %d ended %d times of %d", i, p[i].ended, rounds);
		kfree(p[i].r);
	}
	printf("     one packet, %2d waiting: %.0f bytes copied, %.1f allocations, %.1f numbers given, %.1f buffers of %.0f bytes flushed,\n"
	       "     %.2f registers read, %.2f written, %.2f interrupts, %.1f locks\n", deep / 2,
	       1. * did.copied / n, 1. * did.taken / n, 1. * did.numbers / n, 1. * did.maps / n, 1. * did.flushed / n,
	       1. * did.reads / n, 1. * did.writes / n, 1. * did.irqs / n, 1. * did.locks / n);
	nothing_left();
	kfree(p); kfree(sg); kfree(buf);
	crypto_free_aead(t);
}

static void freed(void *data, int err) { (void)err; kfree(*(void **)data); *(void **)data = NULL; }
static void free_at_once(const char *name, size_t n, bool update)
{
	struct crypto_ahash *t = crypto_alloc_ahash(name, 0, 0);
	struct ahash_request *r;
	u8 *out = kzalloc(32, 0), key[20], *data = malloc(n);
	struct scatterlist *sg;

	fill(key, 20);
	fill(data, n);
	if (strstr(name, "hmac"))
		crypto_ahash_setkey(t, key, 20);
	r = ahash_request_alloc(t, 0);
	sg = make_sg(data, n, 1, 0);
	ahash_request_set_callback(r, CRYPTO_TFM_REQ_MAY_SLEEP, freed, &r);
	ahash_request_set_crypt(r, sg, out, n);
	if (update) {
		crypto_ahash_init(r);
		crypto_ahash_update(r);
	} else {
		crypto_ahash_digest(r);
	}
	engine_run();
	if (r)
		wrong("%s never ends", name);
	nothing_left();
	free_sg(sg);
	kfree(out);
	crypto_free_ahash(t);
	free(data);
}

static void crashed(int sig)
{
	static const char t[] = "FAIL the driver crashed\n";

	(void)sig;
	_exit(write(1, t, sizeof(t) - 1) < 0 ? 2 : 1);
}

/* of a long message: is the last piece so short that the driver's cipher gives it to the processor? */
static int short_end(size_t n) { size_t m = n % SZ_16K; return n > SZ_16K && m && m <= 512; }

extern struct platform_driver *the_driver;
int main(void)
{
	static const char *hashes[] = { "md5-eip93", "sha1-eip93", "sha224-eip93", "sha256-eip93",
		"hmac(md5-eip93)", "hmac(sha1-eip93)", "hmac(sha224-eip93)", "hmac(sha256-eip93)" };
	static const int edges[] = { 1, 55, 56, 63, 64, 65, 127, 128, 129, 1000, 4096, 20000 };
	struct platform_device pdev = { 0 };
	unsigned int i, j, k;
	bool gcm, cmac;
	int start, err;

	signal(SIGSEGV, crashed);
	signal(SIGBUS, crashed);
	setvbuf(stdout, NULL, _IOLBF, 0);
	memset(ram, POISON, sizeof(ram));
	EVP_Digest("", 0, md5_zero_message_hash, NULL, EVP_md5(), NULL);
	EVP_Digest("", 0, sha1_zero_message_hash, NULL, EVP_sha1(), NULL);
	EVP_Digest("", 0, sha224_zero_message_hash, NULL, EVP_sha224(), NULL);
	EVP_Digest("", 0, sha256_zero_message_hash, NULL, EVP_sha256(), NULL);

	err = the_driver->probe(&pdev);
	if (err || nalgs < 32)
		wrong("probe: error %d, %d algorithms", err, nalgs);
	verdict("the driver starts and offers its algorithms");
	start = blocks;

	/* page 0 belongs to somebody: what is there must stay */
	memset(ram, 0x11, PAGE_SIZE);
	used[0] = true;

	for (i = 0; i < ARRAY_SIZE(hashes); i++) {
		for (j = 0; j < ARRAY_SIZE(edges); j++)
			for (k = 0; k < 3; k++)
				hash_one(hashes[i], edges[j], k);
		for (j = 0; j < 60; j++)
			hash_one(hashes[i], 1 + rnd(3000), j % 2);
		hash_one(hashes[i], 0, 0);
	}
	verdict("hashes and HMAC: every length, in pieces, put aside and taken up again");

	for (i = 0; i < ARRAY_SIZE(ciphers); i++)
		for (j = 0; j < 200; j++) {
			size_t n = 1 + rnd(j < 100 ? 3000 : 40000);

			if (!strstr(ciphers[i], "ctr"))
				n = ALIGN(n, 16);
			err = cipher_one(ciphers[i], n, 1 + rnd(6), rnd(3), rnd(2), -1);
			if (err)
				wrong("%s, %zu bytes: error %d", ciphers[i], n, err);
		}
	verdict("ciphers: both directions, in place or not, scattered, at any address");

	for (i = 0; i < (unsigned int)naeads; i++)
		for (j = 0; j < 60; j++) {
			bool spoil = j % 6 == 5;
			int auth = 4 * (3 + rnd(aeads[i]->maxauthsize / 4 - 2));

			err = aead_one(aeads[i], 16 * (1 + rnd(200)), 1 + rnd(3), rnd(2), spoil, auth, 1 + rnd(64));
			if (err != (spoil ? -EBADMSG : 0))
				wrong("%s: error %d%s", aeads[i]->base.cra_name, err, spoil ? ", want -EBADMSG" : "");
		}
	verdict("authenc (IPsec): sealed, opened, and refused when a bit is wrong");

	for (k = DIGEST_RIGHT; k <= DIGEST_INNER; k++) {
		eng.digest = k;
		for (i = 0; i < (unsigned int)naeads; i++) {
			static const int tags[] = { 12, 16, 20, 24, 28, 32 };
			const char *name = aeads[i]->base.cra_name;
			int rfc = strstr(name, "rfc3686") ? 4 : 0;

			for (j = 0; j < 6 * 3 * 8; j++) {
				int auth = tags[j % 6], ekey = 16 + 8 * (j / 6 % 3) + rfc;

				if (auth > (int)aeads[i]->maxauthsize)
					continue;
				if (strstr(name, "des"))
					ekey = strstr(name, "des3") ? 24 : 8;
				changed(aeads[i], auth, ekey, j / 18 & 1, j / 18 & 2 ? 3 : 1, j / 18 & 4, k);
			}
		}
		verdict(k == DIGEST_RIGHT ? "changed messages are refused: header, IV, data, tag; every tag and key length, among good ones" :
			k == DIGEST_NONE ? "an engine that stores no digest: nothing is taken, no tag of zeros either" :
			"an engine that stores another digest: nothing is taken");
	}
	eng.digest = DIGEST_RIGHT;

	for (i = 0; i < (unsigned int)naeads; i++) {
		struct crypto_aead *t = alloc_tfm(&aeads[i]->base);
		struct aead_request *r = aead_request_alloc(t, 0);
		u8 key[2 + 20 + 24] = { 20, strstr(aeads[i]->base.cra_name, "des3") ? 24 : strstr(aeads[i]->base.cra_name, "des") ? 8 : 24 };
		u8 iv[16] = { 0 };
		struct scatterlist *sg = make_sg(NULL, 64, 1, 1);

		if (strstr(aeads[i]->base.cra_name, "rfc"))
			key[1] = 20;
		crypto_aead_setauthsize(t, 12);
		aeads[i]->setkey(t, key, 2 + 20 + key[1]);
		for (j = 0; j < 12; j++) {
			aead_request_set_callback(r, 0, msg_done, NULL);
			aead_request_set_crypt(r, sg, sg, j, iv);
			aead_request_set_ad(r, 8);
			err = aeads[i]->decrypt(r);
			if (err != -EINVAL && err != -EBADMSG)
				wrong("%s: a message of %u bytes with a tag of 12: error %d", aeads[i]->base.cra_name, j, err);
		}
		kfree(r);
		free_sg(sg);
		crypto_free_aead(t);
		nothing_left();
	}
	verdict("a message shorter than its tag is refused");

	for (i = 0; i < (unsigned int)naeads; i++) {
		static const int tags[] = { 5, 7, 11, 13, 15, 18, 27, 31 };
		const char *name = aeads[i]->base.cra_name;
		int ekey = strstr(name, "des3") ? 24 : strstr(name, "des") ? 8 : strstr(name, "rfc3686") ? 20 : 16;

		for (j = 0; j < 8 * 8; j++)
			if (tags[j % 8] <= (int)aeads[i]->maxauthsize)
				changed(aeads[i], tags[j % 8], ekey, j / 8 & 1, j / 8 & 2 ? 3 : 1, j / 8 & 4, false);
	}
	verdict("changed messages are refused with tags that are no words too");

	for (k = 0; k < 2; k++) {
		no_soft = k;
		for (i = 0; i < (unsigned int)naeads; i++)
			for (j = 0; j <= aeads[i]->maxauthsize; j++)
				lengths(aeads[i], j, j % 4 ? 12 : 60);
		verdict(k ? "authenc without software: what the engine cannot do is refused, never wrong" :
			"authenc: every length of tag, header and text, many with one key");
	}
	no_soft = false;

	for (j = 1; j <= 8; j++) {
		eng.fail = j;
		err = cipher_one("cbc(aes-eip93)", 6 * PAGE_SIZE, 6, 2, true, -1);
		if (!eng.fail && err != -EIO)	/* some are in two pieces only */
			wrong("piece %u failed, and the request ended with %d", j, err);
		eng.fail = 0;
	}
	verdict("an error in any piece of a request is the request's error");

	gcm = has("gcm(aes-eip93)");
	cmac = has("cmac(aes-eip93)");
	for (i = 0; gcm && i < 400; i++) {
		static const int auths[] = { 4, 8, 12, 13, 14, 15, 16 };
		static const int near[] = { 0, 1, 16, 512, 513, SZ_16K - 1, SZ_16K, SZ_16K + 1, 2 * SZ_16K, 2 * SZ_16K + 1 };
		size_t n = i < 100 ? near[i % 10] : i < 300 ? 1 + rnd(3000) : rnd(150000);
		int al = i % 3 ? 8 + 4 * rnd(7) : rnd(70), want;
		bool sleep = rnd(4);

		want = n > 512 && (n <= SZ_16K || sleep) ? short_end(n) : 1;
		k = gcm_one(n, al, auths[rnd(7)], 1 + rnd(6), rnd(3), rnd(2), i % 5 == 4,
			    sleep ? CRYPTO_TFM_REQ_MAY_SLEEP : 0);
		/* a wrong tag is seen before the last piece is decrypted */
		if (i % 5 == 4 ? k > 1 : k != want * 2U)
			wrong("gcm, %zu bytes: the processor did %u", n, k);
	}
	if (gcm) {
		gcm_one(3000, 1025, 16, 3, 0, true, false, CRYPTO_TFM_REQ_MAY_SLEEP);
		gcm_one(4 * SZ_1M + 80, 32, 16, 3, 0, true, false, CRYPTO_TFM_REQ_MAY_SLEEP);
		gcm_one(SZ_1M + 80, 32, 16, 3, 0, false, true, CRYPTO_TFM_REQ_MAY_SLEEP);
		verdict("gcm: any length, sealed, opened, refused when a bit is wrong, no plain text then");
	}

	for (i = 0; cmac && i < 400; i++) {
		static const int near[] = { 0, 1, 15, 16, 17, 1024, 1025, 1040, SZ_16K - 1, SZ_16K, SZ_16K + 1, SZ_16K + 16,
			2 * SZ_16K - 15, 2 * SZ_16K, 2 * SZ_16K + 1 };
		size_t n = i < 150 ? near[i % 15] : i < 300 ? 1 + rnd(4000) : rnd(150000);
		bool sleep = rnd(4);

		k = cmac_one(n, 1 + rnd(6), rnd(3), sleep ? CRYPTO_TFM_REQ_MAY_SLEEP : 0);
		if (k != (n > 1024 && (n <= SZ_16K || sleep) ? short_end(n) : 1U))
			wrong("cmac, %zu bytes: the processor did %u", n, k);
		hash_one("cmac(aes-eip93)", 1 + rnd(3000), 1);
	}
	if (cmac) {
		cmac_one(4 * SZ_1M + 77, 3, 0, CRYPTO_TFM_REQ_MAY_SLEEP);
		verdict("cmac: any length, in one call and in pieces");
	}

	eng.at_once = true;
	for (k = 0; k <= 2; k++) {	/* 1: no memory, 2: only for one buffer */
		for (j = 1400; j < 120000; j += 50000)
			for (i = 0; i < 3; i++) {
				no_pages = k;
				if (i < 2 && gcm)
					gcm_one(j, 32, 16, 3, 0, !i, i, CRYPTO_TFM_REQ_MAY_SLEEP);
				if (i == 2 && cmac)
					cmac_one(j, 3, 0, CRYPTO_TFM_REQ_MAY_SLEEP);
			}
		eng.at_once = false;
	}
	no_pages = 0;
	if (gcm || cmac)
		verdict("gcm and cmac: an engine that is done at once, and no memory for it");

	for (i = 0; i < PAGE_SIZE; i++)
		if (ram[i] != 0x11) {
			wrong("byte %u at address 0 was overwritten", i);
			break;
		}
	verdict("nobody wrote to address 0");
	memset(ram, POISON, PAGE_SIZE);
	used[0] = false;

	for (i = 0; i < ARRAY_SIZE(ciphers); i++) {
		err = cipher_one(ciphers[i], 4096, 1, 2, false, 0);
		if (err)
			wrong("%s: error %d", ciphers[i], err);
	}
	verdict("a buffer that really is at address 0 works");

	for (i = 0; i < (unsigned int)naeads; i++) {
		err = aead_one(aeads[i], 64, 1, true, false, 12, 100);
		if (err)
			wrong("%s: error %d", aeads[i]->base.cra_name, err);
	}
	verdict("authenc with an authentication key of more than 64 bytes");

	eng.at_once = true;
	for (i = 0; i < ARRAY_SIZE(hashes); i++) {
		free_at_once(hashes[i], 20, false);
		free_at_once(hashes[i], 1000, false);
		free_at_once(hashes[i], 1000, true);
	}
	eng.at_once = false;
	verdict("the driver leaves a request alone once the engine has it");

	for (i = 0; i < 4; i++) {
		struct aead_alg *a = aeads[i];

		if (a->base.cra_blocksize > 1 && aead_one(a, 60 + i, 1, true, false, 12, 20) != -EINVAL)
			wrong("%s took a length that is no block", a->base.cra_name);
		nothing_left();
	}
	verdict("a refused request ends once, and nothing stays behind");

	many(300, 1, CRYPTO_TFM_REQ_MAY_SLEEP);
	many(1300, 1, CRYPTO_TFM_REQ_MAY_SLEEP);
	many(1300, 4, CRYPTO_TFM_REQ_MAY_SLEEP);
	verdict("more requests at once than the ring has places");

	for (i = 0; i < (unsigned int)naeads; i++)
		if (strstr(aeads[i]->base.cra_name, "sha256") && strstr(aeads[i]->base.cra_name, "cbc(aes")) {
			packets(aeads[i], 1300, false);
			packets(aeads[i], 1300, true);
			k = 0xface;
		}
	if (k != 0xface)
		wrong("no authenc(hmac(sha256),cbc(aes))");
	many(1300, 1, 0);
	many(1300, 4, 0);
	verdict("packets of a VPN never wait for the engine, a full ring refuses them");

	for (i = 0; i < (unsigned int)naeads; i++) {
		const char *name = aeads[i]->base.cra_name;

		if (!strstr(name, "cbc(aes"))
			continue;
		for (j = 0; j < 200; j++) {
			bool quiet = j % 4, back = rnd(2);
			/* room for other things on both sides, in the same cache lines */
			int off = j % 5 ? 4 * (1 + rnd(200)) : 1 + rnd(800), auth = rnd(2) ? 12 : 16;
			u64 copied = vpn_one(aeads[i], 16 * (1 + rnd(180)), off, auth, back, quiet, back && j % 7 == 6);

			/* only the tag to compare with */
			if (quiet && !(off % 4) && copied > (back ? auth : 0))
				wrong("%s: %llu bytes of a packet were copied", name, (unsigned long long)copied);
			if (!quiet && !copied && off % ARCH_DMA_MINALIGN)
				wrong("%s: the engine wrote beside other people's data", name);
		}
		if (strstr(name, "sha256")) {
			costs(aeads[i], 8, 200);
			costs(aeads[i], 64, 50);
		}
	}
	verdict("packets of a VPN are not copied, and what lies beside them stays");

	for (i = 0; i < ARRAY_SIZE(ciphers); i++)
		for (j = 0; j < 4; j++) {
			/* like SMB: a megabyte and a header; then whole pages; then more than one buffer can hold */
			static const size_t big[] = { SZ_1M + 80, SZ_1M, 2 * SZ_1M + 4096, 4 * SZ_1M + 80 };
			bool must = j == 1 || j == 2;	/* no bounce buffer needed */

			err = cipher_one(ciphers[i], big[j], must ? 1 : 3, must ? 2 : 0, j != 3, -1);
			if (err && err != -ENOMEM)
				wrong("%s, %zu bytes: error %d", ciphers[i], big[j], err);
			if (err && (must || (i < 3 && strstr(ciphers[i], "aes"))))
				wrong("%s, %zu bytes: error %d", ciphers[i], big[j], err);
		}
	verdict("requests of a megabyte and more");

	for (k = 1; k <= 2; k++) {
		for (i = 0; i < ARRAY_SIZE(ciphers); i++) {
			no_pages = k;
			err = cipher_one(ciphers[i], 2000, 3, 0, false, -1);
			if (err && (err != -ENOMEM || i < 3))
				wrong("%s: error %d", ciphers[i], err);
		}
		for (i = 0; i < (unsigned int)naeads; i++) {
			no_pages = k;
			err = aead_one(aeads[i], 64, 3, true, false, 12, 20);
			if (err && err != -ENOMEM)
				wrong("%s: error %d", aeads[i]->base.cra_name, err);
		}
	}
	no_pages = 0;
	verdict("no memory for a bounce buffer: software, or a clean error");

	if (blocks != start)
		wrong("%d pieces of memory are left", blocks - start);
	verdict("all memory was given back");

	if (failed)
		printf("%d failed\n", failed);
	return !!failed;
}
