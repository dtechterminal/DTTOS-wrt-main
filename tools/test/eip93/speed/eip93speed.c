// SPDX-License-Identifier: GPL-2.0
/*
 * How fast is one way to do AES? box/modes.sh runs it for each and looks at
 * the load of the processor meanwhile.
 *   insmod eip93speed.ko alg="gcm(aes-eip93)" kind=aead size=1424 jobs=8
 * kind: skcipher, aead, hash. soft=1: the version of the processor. jobs: how
 * many requests wait at the same time. klen: of the key. Ends with an error
 * on purpose: nothing stays loaded.
 */
#include <linux/module.h>
#include <linux/ktime.h>
#include <linux/random.h>
#include <linux/rtnetlink.h>
#include <linux/scatterlist.h>
#include <linux/semaphore.h>
#include <crypto/aead.h>
#include <crypto/authenc.h>
#include <crypto/hash.h>
#include <crypto/skcipher.h>

static char *alg = "gcm(aes-eip93)", *kind = "aead";
static int soft, size = 1424, jobs = 1, klen = 16, ms = 1000;
module_param(alg, charp, 0444);
module_param(kind, charp, 0444);
module_param(soft, int, 0444);
module_param(size, int, 0444);
module_param(jobs, int, 0444);
module_param(klen, int, 0444);
module_param(ms, int, 0444);

#define AAD	16
#define TAG	16

struct job {
	struct page **pages;
	struct sg_table sgt;
	void *req;
	u8 iv[16], tag[64];
	struct semaphore *free;
	int *err;
	unsigned long *busy;
	int nr;
};

static void done(void *data, int err)
{
	struct job *j = data;

	if (err == -EINPROGRESS)
		return;
	if (err)
		*j->err = err;
	clear_bit(j->nr, j->busy);
	up(j->free);
}

static int job_init(struct job *j, void *tfm, int what)
{
	unsigned int len = size + AAD + TAG, n = DIV_ROUND_UP(len, PAGE_SIZE), i;
	u32 flags = CRYPTO_TFM_REQ_MAY_SLEEP | CRYPTO_TFM_REQ_MAY_BACKLOG;

	j->pages = kcalloc(n, sizeof(*j->pages), GFP_KERNEL);
	if (!j->pages)
		return -ENOMEM;
	for (i = 0; i < n; i++) {
		j->pages[i] = alloc_page(GFP_KERNEL | __GFP_ZERO);
		if (!j->pages[i])
			return -ENOMEM;
	}
	if (sg_alloc_table_from_pages(&j->sgt, j->pages, n, 0, len, GFP_KERNEL))
		return -ENOMEM;

	if (what == 0) {
		struct skcipher_request *r = skcipher_request_alloc(tfm, GFP_KERNEL);

		if (!r)
			return -ENOMEM;
		skcipher_request_set_callback(r, flags, done, j);
		skcipher_request_set_crypt(r, j->sgt.sgl, j->sgt.sgl, size, j->iv);
		j->req = r;
	} else if (what == 1) {
		struct aead_request *r = aead_request_alloc(tfm, GFP_KERNEL);

		if (!r)
			return -ENOMEM;
		aead_request_set_callback(r, flags, done, j);
		aead_request_set_ad(r, AAD);
		aead_request_set_crypt(r, j->sgt.sgl, j->sgt.sgl, size, j->iv);
		j->req = r;
	} else {
		struct ahash_request *r = ahash_request_alloc(tfm, GFP_KERNEL);

		if (!r)
			return -ENOMEM;
		ahash_request_set_callback(r, flags, done, j);
		ahash_request_set_crypt(r, j->sgt.sgl, j->tag, size);
		j->req = r;
	}
	return 0;
}

static void job_exit(struct job *j)
{
	unsigned int n = DIV_ROUND_UP(size + AAD + TAG, PAGE_SIZE), i;

	kfree(j->req);
	sg_free_table(&j->sgt);
	for (i = 0; j->pages && i < n && j->pages[i]; i++)
		__free_page(j->pages[i]);
	kfree(j->pages);
}

static int set_key(void *tfm, int what)
{
	struct {
		struct rtattr rta;
		struct crypto_authenc_key_param param;
		u8 key[64];
	} a = {};
	u8 key[64];

	get_random_bytes(key, sizeof(key));
	if (what == 0)
		return crypto_skcipher_setkey(tfm, key, klen);
	if (what == 2)
		return crypto_ahash_setkey(tfm, key, klen);
	if (!strncmp(alg, "authenc", 7)) {
		a.rta.rta_len = RTA_LENGTH(sizeof(a.param));
		a.rta.rta_type = CRYPTO_AUTHENC_KEYA_PARAM;
		a.param.enckeylen = cpu_to_be32(klen);
		memcpy(a.key, key, 32 + klen);
		return crypto_aead_setkey(tfm, (u8 *)&a, offsetof(typeof(a), key) + 32 + klen);
	}
	return crypto_aead_setkey(tfm, key, klen);
}

static int __init eip93speed_init(void)
{
	int what = !strcmp(kind, "skcipher") ? 0 : !strcmp(kind, "aead") ? 1 : 2, err = 0, late = 0, i;
	u32 mask = soft ? CRYPTO_ALG_ASYNC : 0;
	unsigned long busy = 0;
	struct semaphore sem;
	struct job *job;
	const char *used;
	ktime_t t0, end;
	u64 n = 0, us;
	void *tfm;

	if (jobs < 1 || jobs > 32 || size < 1 || size > SZ_4M || klen < 16 || klen > (what ? 32 : 64))
		return -EINVAL;
	tfm = what == 0 ? (void *)crypto_alloc_skcipher(alg, 0, mask) :
	      what == 1 ? (void *)crypto_alloc_aead(alg, 0, mask) :
			  (void *)crypto_alloc_ahash(alg, 0, mask);
	if (IS_ERR(tfm)) {
		pr_info("eip93speed: RESULT %s: not there (%ld)\n", alg, PTR_ERR(tfm));
		return -EAGAIN;
	}
	used = what == 0 ? crypto_skcipher_driver_name(tfm) :
	       what == 1 ? crypto_tfm_alg_driver_name(crypto_aead_tfm(tfm)) :
			   crypto_ahash_driver_name(tfm);
	job = kcalloc(jobs, sizeof(*job), GFP_KERNEL);
	if (!job) {
		err = -ENOMEM;
		goto out;
	}
	err = set_key(tfm, what);
	if (!err && what == 1)
		err = crypto_aead_setauthsize(tfm, TAG);
	sema_init(&sem, jobs);
	for (i = 0; i < jobs && !err; i++) {
		job[i].free = &sem;
		job[i].err = &late;
		job[i].busy = &busy;
		job[i].nr = i;
		err = job_init(&job[i], tfm, what);
	}
	if (err)
		goto out;

	t0 = ktime_get();
	end = ktime_add_ms(t0, ms);
	while (!err && !late && ktime_before(ktime_get(), end)) {
		down(&sem);
		i = ffz(busy);
		set_bit(i, &busy);
		err = what == 0 ? crypto_skcipher_encrypt(job[i].req) :
		      what == 1 ? crypto_aead_encrypt(job[i].req) :
				  crypto_ahash_digest(job[i].req);
		n++;
		if (err == -EINPROGRESS || err == -EBUSY) {
			err = 0;
		} else {
			clear_bit(i, &busy);
			up(&sem);
			cond_resched();
		}
	}
	/* those the engine still has */
	for (i = 0; i < jobs; i++)
		down(&sem);
	us = ktime_us_delta(ktime_get(), t0);
	err = err ?: late;
	if (!err)
		pr_info("eip93speed: RESULT %s %d bytes, %d at once: %llu kB/s, %llu us each\n", used, size, jobs,
			div64_u64(n * size * 1000, us), div64_u64(us * jobs, n));
out:
	if (err)
		pr_info("eip93speed: RESULT %s: error %d\n", alg, err);
	for (i = 0; job && i < jobs; i++)
		job_exit(&job[i]);
	kfree(job);
	what == 0 ? crypto_free_skcipher(tfm) : what == 1 ? crypto_free_aead(tfm) : crypto_free_ahash(tfm);
	return -EAGAIN;
}
module_init(eip93speed_init);
MODULE_DESCRIPTION("Speed of the ways to do AES with and without the EIP-93");
MODULE_LICENSE("GPL");
