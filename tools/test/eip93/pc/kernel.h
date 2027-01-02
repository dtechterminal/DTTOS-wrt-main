/* SPDX-License-Identifier: GPL-2.0 */
/*
 * As much of the kernel as the EIP-93 driver needs to run as a program on a
 * PC, for ../test.sh. Every <linux/...> and <crypto/...> include of the
 * driver ends here. The memory of the "router" is ram[], its first byte has
 * the DMA address 0, as on EcoNet EN7528. Each allocation has pages of its
 * own, so a write behind its end, after kfree() or by the engine to memory
 * that nobody gave it is found (pc.c).
 */
#ifndef EIP93_PC_KERNEL_H
#define EIP93_PC_KERNEL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <endian.h>

typedef uint8_t u8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef uint32_t __be32;
typedef uint64_t __be64;
typedef struct { __be64 a, b; } be128;
typedef unsigned int gfp_t;
/* 32 bits like on the router: the driver puts addresses into u32 */
typedef u32 dma_addr_t;

#define __iomem
#define __force
#define __init
#define __packed			__attribute__((packed))
#define __aligned(x)			__attribute__((aligned(x)))
#define likely(x)			(x)
#define unlikely(x)			(x)
#define READ_ONCE(x)			(*(const volatile __typeof__(x) *)&(x))
#define ARRAY_SIZE(a)			(sizeof(a) / sizeof((a)[0]))
#define BIT(n)				(1U << (n))
#define GENMASK(h, l)			((~0U >> (31 - (h))) & (~0U << (l)))
#define FIELD_PREP(m, v)		((((u32)(v)) << __builtin_ctz(m)) & (m))
#define FIELD_MAX(m)			((m) >> __builtin_ctz(m))
#define FIELD_GET(m, v)			(((v) & (m)) >> __builtin_ctz(m))
#define ALIGN(x, a)			(((x) + (a) - 1) & ~((__typeof__(x))(a) - 1))
#define PTR_ALIGN(p, a)			((void *)ALIGN((uintptr_t)(p), (uintptr_t)(a)))
#define IS_ALIGNED(x, a)		(((x) & ((__typeof__(x))(a) - 1)) == 0)
#define DIV_ROUND_UP(n, d)		(((n) + (d) - 1) / (d))
#define min(a, b)			((a) < (b) ? (a) : (b))
#define max(a, b)			((a) > (b) ? (a) : (b))
#define swap(a, b)			do { __typeof__(a) t_ = (a); (a) = (b); (b) = t_; } while (0)
#define SZ_16K				0x4000
#define cpu_to_be64(x)			htobe64(x)
#define cond_resched()			do { } while (0)
#define clamp(v, a, b)			max(a, min(v, b))
#define cpu_relax()			do { } while (0)
#define smp_load_acquire(p)		READ_ONCE(*(p))
#define smp_store_release(p, v)		(*(p) = (v))
#define min3(a, b, c)			min(min(a, b), c)
#define min_t(t, a, b)			min((t)(a), (t)(b))
#define max_t(t, a, b)			max((t)(a), (t)(b))
#define round_down(x, a)		((x) & ~((__typeof__(x))(a) - 1))
#define container_of(p, t, m)		((t *)((char *)(p) - offsetof(t, m)))
#define PAGE_SIZE			4096UL
#define SZ_1M				0x100000

#define cpu_to_be32(x)			htobe32(x)
#define be32_to_cpu(x)			be32toh(x)

#define MAX_ERRNO			4095
#define IS_ERR(p)			((uintptr_t)(p) >= (uintptr_t)-MAX_ERRNO)
#define PTR_ERR(p)			((long)(intptr_t)(p))
#define ERR_PTR(e)			((void *)(intptr_t)(e))

/* what the test found wrong; prints and counts */
void wrong(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
#define WARN_ON_ONCE(c)			({ bool c_ = (c); if (c_) wrong("WARN_ON_ONCE(%s)", #c); c_; })

/* lists */
struct list_head { struct list_head *next, *prev; };
#define INIT_LIST_HEAD(l)		do { (l)->next = (l); (l)->prev = (l); } while (0)
#define list_empty(l)			((l)->next == (l))
#define list_is_first(n, l)		((l)->next == (n))
static inline void list_add(struct list_head *n, struct list_head *l)
{
	n->next = l->next; n->prev = l; l->next->prev = n; l->next = n;
}
#define list_entry(p, t, m)		container_of(p, t, m)
#define list_for_each_entry_safe(p, n, l, m) \
	for (p = list_entry((l)->next, __typeof__(*p), m), n = list_entry(p->m.next, __typeof__(*p), m); \
	     &p->m != (l); p = n, n = list_entry(n->m.next, __typeof__(*n), m))
#define list_for_each_entry_reverse(p, l, m) \
	for (p = list_entry((l)->prev, __typeof__(*p), m); &p->m != (l); p = list_entry(p->m.prev, __typeof__(*p), m))

/* locks: one thread here, but taking one twice or sleeping with one is wrong */
typedef struct { int held; } spinlock_t;
void lock(spinlock_t *l);
void unlock(spinlock_t *l);
static inline spinlock_t *guard_enter(spinlock_t *l) { lock(l); return l; }
static inline void guard_exit(spinlock_t **l) { unlock(*l); }
#define spin_lock_init(l)		((l)->held = 0)
#define spin_lock_bh(l)			lock(l)
#define spin_unlock_bh(l)		unlock(l)
#define spin_lock_irqsave(l, f)		((f) = 1, lock(l))
#define spin_unlock_irqrestore(l, f)	((void)(f), unlock(l))
#define scoped_guard(kind, l) \
	for (spinlock_t *g_ __attribute__((cleanup(guard_exit))) = guard_enter(l), *once_ = g_; once_; once_ = NULL)
void usleep_range(unsigned long lo, unsigned long hi);

/* memory */
#define GFP_KERNEL			1U
#define gfpflags_allow_blocking(f)	((f) == GFP_KERNEL)
#define GFP_ATOMIC			2U
#define GFP_DMA				4U
#define __GFP_NOWARN			8U
#define __GFP_NORETRY			16U
#define PAGE_ALLOC_COSTLY_ORDER		3
#define ARCH_DMA_MINALIGN		128
#define CRYPTO_DMA_ALIGN		ARCH_DMA_MINALIGN
#define dma_get_cache_alignment()	ARCH_DMA_MINALIGN
void *kzalloc(size_t size, gfp_t gfp);
#define kmalloc(s, g)			kzalloc(s, g)
#define kcalloc(n, s, g)		kzalloc((size_t)(n) * (s), g)
void kfree(const void *p);
#define kfree_sensitive(p)		kfree(p)
#define memzero_explicit(p, n)		explicit_bzero(p, n)
int get_order(unsigned long size);
unsigned long __get_free_pages(gfp_t gfp, int order);
void free_pages(unsigned long addr, int order);

/* DMA */
struct device { int unused; };
enum dma_data_direction { DMA_BIDIRECTIONAL, DMA_TO_DEVICE, DMA_FROM_DEVICE };
dma_addr_t dma_map_single(struct device *dev, void *p, size_t len, enum dma_data_direction dir);
void dma_unmap_single(struct device *dev, dma_addr_t a, size_t len, enum dma_data_direction dir);
void dma_sync_single_for_device(struct device *dev, dma_addr_t a, size_t len, enum dma_data_direction dir);
int dma_mapping_error(struct device *dev, dma_addr_t a);
void *dmam_alloc_coherent(struct device *dev, size_t size, dma_addr_t *a, gfp_t gfp);
#define dev_is_dma_coherent(d)		false
#define dma_rmb()			do { } while (0)

struct scatterlist { void *addr; unsigned int offset, length; dma_addr_t dma_address; bool last; struct scatterlist *chain; };
void sg_init_table(struct scatterlist *sg, unsigned int n);
void sg_set_buf(struct scatterlist *sg, const void *buf, unsigned int len);
#define sg_init_one(s, b, l)		do { sg_init_table(s, 1); sg_set_buf(s, b, l); } while (0)
struct scatterlist *sg_next(struct scatterlist *sg);
int sg_nents(struct scatterlist *sg);
int sg_nents_for_len(struct scatterlist *sg, u64 len);
size_t sg_pcopy(struct scatterlist *sg, void *buf, size_t len, size_t skip, bool to_sg);
size_t sg_zero_buffer(struct scatterlist *sg, unsigned int n, size_t len, size_t skip);
#define memcpy_from_sglist(b, s, k, l)	sg_pcopy(s, b, l, k, false)
#define memcpy_to_sglist(s, k, b, l)	sg_pcopy(s, (void *)(b), l, k, true)
#define sg_virt(s)			((s)->addr)
dma_addr_t sg_phys(struct scatterlist *sg);
#define sg_page(s)			((s)->addr)
#define PageHighMem(p)			((void)(p), false)
#define sg_dma_address(s)		((s)->dma_address)
#define sg_dma_len(s)			((s)->length)
#define for_each_sg(l, s, n, i)		for (i = 0, s = (l); i < (n); i++, s = sg_next(s))
#define sg_copy_to_buffer(s, n, b, l)	((void)(n), sg_pcopy(s, b, l, 0, false))
#define sg_copy_from_buffer(s, n, b, l)	((void)(n), sg_pcopy(s, b, l, 0, true))
#define sg_pcopy_to_buffer(s, n, b, l, k) ((void)(n), sg_pcopy(s, b, l, k, false))
int dma_map_sg(struct device *dev, struct scatterlist *sg, int n, enum dma_data_direction dir);
void dma_unmap_sg(struct device *dev, struct scatterlist *sg, int n, enum dma_data_direction dir);

/* numbers for requests */
struct idr { void *slot[65536]; };
#define idr_init(i)			memset(i, 0, sizeof(*(i)))
#define idr_destroy(i)			((void)(i))
int idr_alloc(struct idr *idr, void *p, int start, int end, gfp_t gfp);
#define idr_find(i, n)			((i)->slot[n])
#define idr_remove(i, n)		((i)->slot[n] = NULL)

/* the device */
struct clk;
struct module;
#define THIS_MODULE			NULL
struct tasklet_struct { void (*fn)(unsigned long); unsigned long data; bool scheduled; };
#define tasklet_init(t, f, d)		do { (t)->fn = (f); (t)->data = (d); (t)->scheduled = false; } while (0)
#define tasklet_schedule(t)		((t)->scheduled = true)
#define tasklet_kill(t)			((t)->scheduled = false)
typedef int irqreturn_t;
typedef irqreturn_t (*irq_handler_t)(int, void *);
#define IRQ_HANDLED			1
#define IRQ_NONE			0
#define IRQF_ONESHOT			0
int devm_request_threaded_irq(struct device *dev, int irq, irq_handler_t fn, irq_handler_t thread,
			      unsigned long flags, const char *name, void *data);
u32 readl(const void *reg);
void writel(u32 v, void *reg);
#define __raw_writel(v, r)		writel(v, r)
#define dev_name(d)			"eip93"
#define dev_err(d, ...)			wrong(__VA_ARGS__)
#define dev_info(d, ...)		((void)(d))
void *devm_kzalloc(struct device *dev, size_t size, gfp_t gfp);
#define devm_kcalloc(d, n, s, g)	devm_kzalloc(d, (size_t)(n) * (s), g)
struct of_device_id { const char *compatible; };
struct platform_device { struct device dev; void *data; };
struct platform_driver {
	int (*probe)(struct platform_device *pdev);
	void (*remove)(struct platform_device *pdev);
	struct { const char *name; const struct of_device_id *of_match_table; } driver;
};
#define platform_set_drvdata(p, d)	((p)->data = (d))
#define platform_get_drvdata(p)		((p)->data)
#define platform_get_irq(p, n)		1
void *devm_platform_ioremap_resource(struct platform_device *pdev, int n);
#define MODULE_DEVICE_TABLE(a, b)
#define MODULE_AUTHOR(a)
#define MODULE_DESCRIPTION(a)
#define MODULE_LICENSE(a)
#define module_platform_driver(d)	struct platform_driver *the_driver = &d

/* the crypto API */
#define CRYPTO_MAX_ALG_NAME		128
#define CRYPTO_TFM_REQ_MASK		0x000fff00
#define CRYPTO_ALG_ASYNC		0x80
#define CRYPTO_ALG_NEED_FALLBACK	0x100
#define CRYPTO_ALG_KERN_DRIVER_ONLY	0x1000
#define CRYPTO_ALG_INTERNAL		0x2000
#define CRYPTO_ALG_ALLOCATES_MEMORY	0x10000
#define CRYPTO_TFM_REQ_MAY_SLEEP	0x200
#define CRYPTO_TFM_REQ_MAY_BACKLOG	0x400
#define CRYPTO_TFM_REQ_DMA_QUIET	0x1000
#define AES_BLOCK_SIZE			16
#define AES_KEYSIZE_128			16
#define AES_KEYSIZE_192			24
#define AES_KEYSIZE_256			32
#define AES_MIN_KEY_SIZE		16
#define AES_MAX_KEY_SIZE		32
#define CTR_RFC3686_NONCE_SIZE		4
#define CTR_RFC3686_IV_SIZE		8
#define DES_BLOCK_SIZE			8
#define DES_KEY_SIZE			8
#define DES3_EDE_BLOCK_SIZE		8
#define DES3_EDE_KEY_SIZE		24
#define HMAC_IPAD_VALUE			0x36
#define HMAC_OPAD_VALUE			0x5c
#define MD5_DIGEST_SIZE			16
#define MD5_HMAC_BLOCK_SIZE		64
#define SHA1_DIGEST_SIZE		20
#define SHA1_BLOCK_SIZE			64
#define SHA224_DIGEST_SIZE		28
#define SHA224_BLOCK_SIZE		64
#define SHA256_DIGEST_SIZE		32
#define SHA256_BLOCK_SIZE		64
#define MD5_H0	0x67452301U
#define MD5_H1	0xefcdab89U
#define MD5_H2	0x98badcfeU
#define MD5_H3	0x10325476U
#define SHA1_H0	0x67452301U
#define SHA1_H1	0xefcdab89U
#define SHA1_H2	0x98badcfeU
#define SHA1_H3	0x10325476U
#define SHA1_H4	0xc3d2e1f0U
#define SHA224_H0 0xc1059ed8U
#define SHA224_H1 0x367cd507U
#define SHA224_H2 0x3070dd17U
#define SHA224_H3 0xf70e5939U
#define SHA224_H4 0xffc00b31U
#define SHA224_H5 0x68581511U
#define SHA224_H6 0x64f98fa7U
#define SHA224_H7 0xbefa4fa4U
#define SHA256_H0 0x6a09e667U
#define SHA256_H1 0xbb67ae85U
#define SHA256_H2 0x3c6ef372U
#define SHA256_H3 0xa54ff53aU
#define SHA256_H4 0x510e527fU
#define SHA256_H5 0x9b05688cU
#define SHA256_H6 0x1f83d9abU
#define SHA256_H7 0x5be0cd19U
extern u8 md5_zero_message_hash[], sha1_zero_message_hash[], sha224_zero_message_hash[], sha256_zero_message_hash[];

struct crypto_tfm;
struct crypto_alg {
	char cra_name[CRYPTO_MAX_ALG_NAME], cra_driver_name[CRYPTO_MAX_ALG_NAME];
	int cra_priority;
	u32 cra_flags;
	unsigned int cra_blocksize, cra_ctxsize, cra_alignmask;
	int (*cra_init)(struct crypto_tfm *tfm);
	void (*cra_exit)(struct crypto_tfm *tfm);
	struct module *cra_module;
	/* init_tfm() and exit_tfm() of the type */
	int (*init)(void *tfm);
	void (*exit)(void *tfm);
	bool hash;
};
struct crypto_tfm { unsigned int reqsize, authsize, statesize; int maps; struct crypto_tfm *fb; struct crypto_alg *__crt_alg; u8 ctx[] __aligned(16); };
struct crypto_ahash { struct crypto_tfm base; };
struct crypto_skcipher { struct crypto_tfm base; };
struct crypto_aead { struct crypto_tfm base; };

typedef void (*crypto_completion_t)(void *data, int err);
struct crypto_async_request { crypto_completion_t complete; void *data; struct crypto_tfm *tfm; u32 flags; };
struct ahash_request {
	struct crypto_async_request base;
	unsigned int nbytes; struct scatterlist *src; u8 *result;
	u8 ctx[] __aligned(16);
};
struct skcipher_request {
	unsigned int cryptlen; u8 *iv; struct scatterlist *src, *dst;
	struct crypto_async_request base;
	u8 ctx[] __aligned(16);
};
struct aead_request {
	struct crypto_async_request base;
	unsigned int assoclen, cryptlen; u8 *iv; struct scatterlist *src, *dst;
	u8 ctx[] __aligned(16);
};
struct ahash_alg {
	int (*init)(struct ahash_request *req);
	int (*update)(struct ahash_request *req);
	int (*final)(struct ahash_request *req);
	int (*finup)(struct ahash_request *req);
	int (*digest)(struct ahash_request *req);
	int (*export)(struct ahash_request *req, void *out);
	int (*import)(struct ahash_request *req, const void *in);
	int (*setkey)(struct crypto_ahash *tfm, const u8 *key, unsigned int len);
	int (*init_tfm)(struct crypto_ahash *tfm);
	void (*exit_tfm)(struct crypto_ahash *tfm);
	struct { unsigned int digestsize, statesize; struct crypto_alg base; } halg;
};
struct skcipher_alg {
	int (*setkey)(struct crypto_skcipher *tfm, const u8 *key, unsigned int len);
	int (*encrypt)(struct skcipher_request *req);
	int (*decrypt)(struct skcipher_request *req);
	unsigned int min_keysize, max_keysize, ivsize;
	struct crypto_alg base;
};
struct aead_alg {
	int (*setkey)(struct crypto_aead *tfm, const u8 *key, unsigned int len);
	int (*setauthsize)(struct crypto_aead *tfm, unsigned int n);
	int (*encrypt)(struct aead_request *req);
	int (*decrypt)(struct aead_request *req);
	int (*init)(struct crypto_aead *tfm);
	void (*exit)(struct crypto_aead *tfm);
	unsigned int ivsize, maxauthsize, chunksize;
	struct crypto_alg base;
};
#define alg_of(tfm_, t, m)		container_of((tfm_)->base.__crt_alg, t, m)
#define ahash_alg_of(t)			alg_of(t, struct ahash_alg, halg.base)
#define skcipher_alg_of(t)		alg_of(t, struct skcipher_alg, base)
#define aead_alg_of(t)			alg_of(t, struct aead_alg, base)

#define crypto_tfm_ctx(t)		((void *)(t)->ctx)
#define crypto_tfm_alg_name(t)		((t)->__crt_alg->cra_name)
#define crypto_ahash_ctx(t)		crypto_tfm_ctx(&(t)->base)
#define crypto_ahash_tfm(t)		(&(t)->base)
#define crypto_skcipher_tfm(t)		(&(t)->base)
#define crypto_aead_tfm(t)		(&(t)->base)
#define __crypto_ahash_cast(t)		container_of(t, struct crypto_ahash, base)
#define __crypto_skcipher_cast(t)	container_of(t, struct crypto_skcipher, base)
#define __crypto_aead_cast(t)		container_of(t, struct crypto_aead, base)
#define crypto_ahash_digestsize(t)	(ahash_alg_of(t)->halg.digestsize)
#define crypto_ahash_set_reqsize_dma(t, n) ((t)->base.reqsize = (n) + CRYPTO_DMA_ALIGN)
#define crypto_skcipher_set_reqsize(t, n) ((t)->base.reqsize = (n))
#define crypto_aead_set_reqsize(t, n)	((t)->base.reqsize = (n))
#define crypto_skcipher_reqsize(t)	((t)->base.reqsize)
#define crypto_skcipher_ivsize(t)	(skcipher_alg_of(t)->ivsize)
#define crypto_skcipher_blocksize(t)	((t)->base.__crt_alg->cra_blocksize)
#define crypto_aead_ivsize(t)		(aead_alg_of(t)->ivsize)
#define crypto_aead_blocksize(t)	((t)->base.__crt_alg->cra_blocksize)

#define ahash_request_cast(a)		container_of(a, struct ahash_request, base)
#define skcipher_request_cast(a)	container_of(a, struct skcipher_request, base)
#define aead_request_cast(a)		container_of(a, struct aead_request, base)
#define ahash_request_ctx_dma(r)	PTR_ALIGN((r)->ctx, CRYPTO_DMA_ALIGN)
#define skcipher_request_ctx(r)		((void *)(r)->ctx)
#define aead_request_ctx(r)		((void *)(r)->ctx)
#define crypto_ahash_reqtfm(r)		__crypto_ahash_cast((r)->base.tfm)
#define crypto_skcipher_reqtfm(r)	__crypto_skcipher_cast((r)->base.tfm)
#define crypto_aead_reqtfm(r)		__crypto_aead_cast((r)->base.tfm)
#define ahash_request_complete(r, e)	(r)->base.complete((r)->base.data, e)
#define skcipher_request_complete(r, e)	(r)->base.complete((r)->base.data, e)
#define aead_request_complete(r, e)	(r)->base.complete((r)->base.data, e)
#define skcipher_request_set_tfm(r, t)	((r)->base.tfm = &(t)->base)
#define set_callback(r, f, c, d) \
	do { (r)->base.flags = (f); (r)->base.complete = (c); (r)->base.data = (d); } while (0)
#define ahash_request_set_callback	set_callback
#define skcipher_request_set_callback	set_callback
#define aead_request_set_callback	set_callback
#define ahash_request_set_crypt(r, s, o, n) do { (r)->src = (s); (r)->result = (o); (r)->nbytes = (n); } while (0)
#define skcipher_request_set_crypt(r, s, d, n, i) \
	do { (r)->src = (s); (r)->dst = (d); (r)->cryptlen = (n); (r)->iv = (i); } while (0)

int crypto_register_ahash(struct ahash_alg *alg);
int crypto_register_skcipher(struct skcipher_alg *alg);
int crypto_register_aead(struct aead_alg *alg);
#define crypto_unregister_ahash(a)	((void)(a))
#define crypto_unregister_skcipher(a)	((void)(a))
#define crypto_unregister_aead(a)	((void)(a))
struct crypto_ahash *crypto_alloc_ahash(const char *name, u32 type, u32 mask);
/* by its driver name: the driver's. With CRYPTO_ALG_NEED_FALLBACK: software */
struct crypto_skcipher *crypto_alloc_skcipher(const char *name, u32 type, u32 mask);
struct crypto_aead *crypto_alloc_aead(const char *name, u32 type, u32 mask);
void free_tfm(struct crypto_tfm *tfm);
#define crypto_free_ahash(t)		free_tfm(&(t)->base)
#define crypto_free_skcipher(t)		do { if (t) free_tfm(&(t)->base); } while (0)
#define crypto_free_aead(t)		free_tfm(&(t)->base)
struct ahash_request *ahash_request_alloc(struct crypto_ahash *tfm, gfp_t gfp);
struct skcipher_request *skcipher_request_alloc(struct crypto_skcipher *tfm, gfp_t gfp);
struct aead_request *aead_request_alloc(struct crypto_aead *tfm, gfp_t gfp);
#define ahash_request_free(r)		kfree(r)
#define crypto_ahash_init(r)		(ahash_alg_of(crypto_ahash_reqtfm(r))->init(r))
#define crypto_ahash_update(r)		(ahash_alg_of(crypto_ahash_reqtfm(r))->update(r))
#define crypto_ahash_final(r)		(ahash_alg_of(crypto_ahash_reqtfm(r))->final(r))
#define crypto_ahash_finup(r)		(ahash_alg_of(crypto_ahash_reqtfm(r))->finup(r))
#define crypto_ahash_digest(r)		(ahash_alg_of(crypto_ahash_reqtfm(r))->digest(r))
int crypto_ahash_setkey(struct crypto_ahash *tfm, const u8 *key, unsigned int len);
#define crypto_ahash_export(r, o)	(ahash_alg_of(crypto_ahash_reqtfm(r))->export(r, o))
#define crypto_ahash_import(r, i)	(ahash_alg_of(crypto_ahash_reqtfm(r))->import(r, i))
#define crypto_ahash_fb(t)		__crypto_ahash_cast((t)->base.fb)
#define crypto_ahash_reqsize(t)		((t)->base.reqsize)
#define crypto_ahash_set_reqsize(t, n)	((t)->base.reqsize = (n))
#define crypto_ahash_statesize(t)	((t)->base.statesize)
#define crypto_ahash_set_statesize(t, n) ((t)->base.statesize = (n))
#define ahash_request_ctx(r)		((void *)(r)->ctx)
#define ahash_request_flags(r)		((r)->base.flags)
#define ahash_request_set_tfm(r, t)	((r)->base.tfm = &(t)->base)
#define crypto_aead_ctx(t)		crypto_tfm_ctx(&(t)->base)
#define crypto_aead_maxauthsize(t)	(aead_alg_of(t)->maxauthsize)
#define crypto_aead_get_flags(t)	0
#define crypto_aead_set_flags(t, f)	((void)(t))
#define crypto_aead_clear_flags(t, f)	((void)(t))
#define crypto_aead_reqsize(t)		((t)->base.reqsize)
#define crypto_aead_authsize(t)		((t)->base.authsize)
int crypto_aead_setauthsize(struct crypto_aead *tfm, unsigned int n);
#define crypto_aead_setkey(t, k, n)	(aead_alg_of(t)->setkey(t, k, n))
#define crypto_aead_encrypt(r)		(aead_alg_of(crypto_aead_reqtfm(r))->encrypt(r))
#define crypto_aead_decrypt(r)		(aead_alg_of(crypto_aead_reqtfm(r))->decrypt(r))
#define aead_request_flags(r)		((r)->base.flags)
#define aead_request_set_tfm(r, t)	((r)->base.tfm = &(t)->base)
#define aead_request_set_ad(r, n)	((r)->assoclen = (n))
#define aead_request_set_crypt(r, s, d, n, i) \
	do { (r)->src = (s); (r)->dst = (d); (r)->cryptlen = (n); (r)->iv = (i); } while (0)
#define crypto_skcipher_setkey(t, k, n)	(skcipher_alg_of(t)->setkey(t, k, n))
#define crypto_skcipher_encrypt(r)	(skcipher_alg_of(crypto_skcipher_reqtfm(r))->encrypt(r))
#define crypto_skcipher_decrypt(r)	(skcipher_alg_of(crypto_skcipher_reqtfm(r))->decrypt(r))

struct crypto_wait { int done, err; };
#define crypto_init_wait(w)		((w)->done = 0)
#define DECLARE_CRYPTO_WAIT(w)		struct crypto_wait w = { 0, 0 }
void crypto_req_done(void *data, int err);
int crypto_wait_req(int err, struct crypto_wait *wait);

struct crypto_aes_ctx { u8 key[32]; unsigned int len; };
void aes_encrypt(const struct crypto_aes_ctx *ctx, u8 *out, const u8 *in);
int aes_expandkey(struct crypto_aes_ctx *ctx, const u8 *key, unsigned int len);
void crypto_inc(u8 *a, unsigned int size);
#define GCM_AES_IV_SIZE			12
struct gf128mul_4k { be128 h; };
struct gf128mul_4k *gf128mul_init_4k_lle(const be128 *h);
void gf128mul_4k_lle(be128 *a, const struct gf128mul_4k *key);
#define gf128mul_free_4k(t)		kfree(t)
static inline void crypto_xor(u8 *d, const u8 *s, unsigned int n) { while (n--) *d++ ^= *s++; }
#define scatterwalk_map_and_copy(buf, sg, at, n, out)	sg_pcopy(sg, buf, n, at, out)
struct crypto_shash;
/* the software behind a hash: only there when it was asked for like this */
struct crypto_shash *crypto_alloc_shash(const char *name, u32 type, u32 mask);
#define crypto_free_shash(t)		((void)(t))
#define crypto_memneq(a, b, n)		(memcmp(a, b, n) != 0)
static inline void put_unaligned_be32(u32 v, void *p) { v = htobe32(v); memcpy(p, &v, 4); }
#define verify_skcipher_des_key(t, k)	0
#define verify_skcipher_des3_key(t, k)	0
#define verify_aead_des_key(t, k, n)	((n) == DES_KEY_SIZE ? 0 : -EINVAL)
#define verify_aead_des3_key(t, k, n)	((n) == DES3_EDE_KEY_SIZE ? 0 : -EINVAL)
struct crypto_authenc_keys { const u8 *authkey, *enckey; unsigned int authkeylen, enckeylen; };
/* here: the lengths of both keys in a byte each, then the keys */
int crypto_authenc_extractkeys(struct crypto_authenc_keys *keys, const u8 *key, unsigned int len);

#define CONFIG_CRYPTO_DEV_EIP93_GENERIC_SW_MAX_LEN	256
#define CONFIG_CRYPTO_DEV_EIP93_AES_128_SW_MAX_LEN	512

#endif
