// SPDX-License-Identifier: GPL-2.0
/*
 * Requests of a megabyte and more, as the network share sends them: the engine
 * encrypts, software decrypts, and every byte must be back (openwrt-patches/0092).
 * The same for gcm(aes) and cmac(aes) of the driver, when it has them (0093).
 * Needs up to 4 MiB of memory in single pages, one test at a time. insmod ends
 * with an error on purpose: nothing stays loaded. Read the RESULT line.
 */
#include <linux/module.h>
#include <linux/scatterlist.h>
#include <linux/random.h>
#include <linux/sizes.h>
#include <crypto/aead.h>
#include <crypto/hash.h>
#include <crypto/internal/skcipher.h>

static struct page **pages;
static struct sg_table table;

/* byte @at of the test data: different in every page, so that swapped pages show */
static u8 pattern(size_t at)
{
	return (at * 7 + (at >> 12) * 13 + (at >> 20) * 31 + 5) & 0xff;
}

static int crypt(const char *name, u32 type, u32 mask, const u8 *key, const u8 *iv0, size_t len, bool enc)
{
	struct crypto_skcipher *t = crypto_alloc_skcipher(name, type, mask);
	struct skcipher_request *r;
	DECLARE_CRYPTO_WAIT(wait);
	u8 iv[16];
	int err;

	if (IS_ERR(t))
		return PTR_ERR(t);
	memcpy(iv, iv0, 16);
	err = crypto_skcipher_setkey(t, key, 16);
	r = err ? NULL : skcipher_request_alloc(t, GFP_KERNEL);
	if (!err && !r)
		err = -ENOMEM;
	if (!err) {
		skcipher_request_set_callback(r, CRYPTO_TFM_REQ_MAY_SLEEP | CRYPTO_TFM_REQ_MAY_BACKLOG,
					      crypto_req_done, &wait);
		skcipher_request_set_crypt(r, table.sgl, table.sgl, len, iv);
		err = crypto_wait_req(enc ? crypto_skcipher_encrypt(r) : crypto_skcipher_decrypt(r), &wait);
	}
	skcipher_request_free(r);
	crypto_free_skcipher(t);
	return err;
}

/* returns the number of wrong bytes, or an error */
static long one(const char *hw, const char *sw, size_t len, unsigned int off)
{
	unsigned int n = DIV_ROUND_UP(len + off, PAGE_SIZE), i;
	u8 key[16], iv[16];
	long bad = 0;
	size_t at;
	int err;

	get_random_bytes(key, 16);
	get_random_bytes(iv, 16);
	err = sg_alloc_table_from_pages(&table, pages, n, off, len, GFP_KERNEL);
	if (err)
		return err;
	for (at = 0; at < len; at++)
		((u8 *)page_address(pages[(at + off) >> PAGE_SHIFT]))[(at + off) & ~PAGE_MASK] = pattern(at);
	err = crypt(hw, CRYPTO_ALG_INTERNAL, CRYPTO_ALG_INTERNAL, key, iv, len, true);
	if (err == -ENOENT || err == -EINVAL)	/* not an internal one */
		err = crypt(hw, 0, 0, key, iv, len, true);
	if (!err)
		err = crypt(sw, 0, CRYPTO_ALG_ASYNC, key, iv, len, false);
	for (i = 0, at = 0; !err && at < len; at++)
		bad += ((u8 *)page_address(pages[(at + off) >> PAGE_SHIFT]))[(at + off) & ~PAGE_MASK] != pattern(at);
	sg_free_table(&table);
	return err ? err : bad;
}

static int crypt_gcm(const char *name, u32 mask, const u8 *key, u8 *iv, size_t len, bool enc)
{
	struct crypto_aead *t = crypto_alloc_aead(name, 0, mask);
	struct aead_request *r = NULL;
	DECLARE_CRYPTO_WAIT(wait);
	int err;

	if (IS_ERR(t))
		return PTR_ERR(t);
	err = crypto_aead_setkey(t, key, 16) ?: crypto_aead_setauthsize(t, 16);
	if (!err) {
		r = aead_request_alloc(t, GFP_KERNEL);
		err = r ? 0 : -ENOMEM;
	}
	if (!err) {
		aead_request_set_callback(r, CRYPTO_TFM_REQ_MAY_SLEEP | CRYPTO_TFM_REQ_MAY_BACKLOG,
					  crypto_req_done, &wait);
		aead_request_set_ad(r, 32);
		aead_request_set_crypt(r, table.sgl, table.sgl, enc ? len : len + 16, iv);
		err = crypto_wait_req(enc ? crypto_aead_encrypt(r) : crypto_aead_decrypt(r), &wait);
	}
	aead_request_free(r);
	crypto_free_aead(t);
	return err;
}

static int mac(const char *name, u32 mask, const u8 *key, size_t len, u8 *out)
{
	struct crypto_ahash *t = crypto_alloc_ahash(name, 0, mask);
	struct ahash_request *r = NULL;
	DECLARE_CRYPTO_WAIT(wait);
	int err;

	if (IS_ERR(t))
		return PTR_ERR(t);
	err = crypto_ahash_setkey(t, key, 16);
	if (!err) {
		r = ahash_request_alloc(t, GFP_KERNEL);
		err = r ? 0 : -ENOMEM;
	}
	if (!err) {
		ahash_request_set_callback(r, CRYPTO_TFM_REQ_MAY_SLEEP | CRYPTO_TFM_REQ_MAY_BACKLOG,
					   crypto_req_done, &wait);
		ahash_request_set_crypt(r, table.sgl, out, len);
		err = crypto_wait_req(crypto_ahash_digest(r), &wait);
	}
	ahash_request_free(r);
	crypto_free_ahash(t);
	return err;
}

static u8 *at_byte(size_t at, unsigned int off)
{
	return (u8 *)page_address(pages[(at + off) >> PAGE_SHIFT]) + ((at + off) & ~PAGE_MASK);
}

/* what: 0 seal by the engine, open by software, 1 the other way, 2 a wrong bit for the engine, 3 cmac */
static long one_mode(int what, size_t len, unsigned int off)
{
	size_t total = 32 + len + 16, at;
	u8 key[16], iv[16], a[16], b[16];
	long bad = 0;
	int err;

	get_random_bytes(key, 16);
	get_random_bytes(iv, 16);
	err = sg_alloc_table_from_pages(&table, pages, DIV_ROUND_UP(total + off, PAGE_SIZE), off, total, GFP_KERNEL);
	if (err)
		return err;
	for (at = 0; at < total; at++)
		*at_byte(at, off) = pattern(at);
	if (what == 3) {
		err = mac("cmac(aes-eip93)", 0, key, len, a) ?: mac("cmac(aes)", CRYPTO_ALG_ASYNC, key, len, b);
		bad = err ? 0 : memcmp(a, b, 16) != 0;
	} else {
		err = crypt_gcm(what ? "gcm(aes)" : "gcm(aes-eip93)", what ? CRYPTO_ALG_ASYNC : 0, key, iv, len, true);
		if (!err && what == 2)
			*at_byte(32 + len / 3, off) ^= 4;
		if (!err)
			err = crypt_gcm(what ? "gcm(aes-eip93)" : "gcm(aes)", what ? 0 : CRYPTO_ALG_ASYNC, key, iv, len, false);
		if (what == 2) {
			/* refused, and no plain text: by chance one byte in 256 is as it was */
			for (at = 32; at < 32 + len; at++)
				bad += *at_byte(at, off) == pattern(at);
			bad = err != -EBADMSG ? (err ?: 1) : bad > len / 64 ? bad : 0;
			err = 0;
		}
		for (at = 0; !err && what < 2 && at < 32 + len; at++)
			bad += *at_byte(at, off) != pattern(at);
	}
	sg_free_table(&table);
	return err ? err : bad;
}

static int __init eip93big_init(void)
{
	static const char * const algs[][2] = {
		{ "ctr(aes-eip93)", "ctr(aes)" }, { "cbc(aes-eip93)", "cbc(aes)" }, { "ecb(aes-eip93)", "ecb(aes)" },
	};
	static const size_t lens[] = { SZ_1M - 128, SZ_1M, SZ_1M + 80, 2 * SZ_1M + 4096, SZ_4M + 80 };
	static const unsigned int offs[] = { 0, 20 };	/* 20: needs a bounce buffer */
	unsigned int max = DIV_ROUND_UP(SZ_4M + 80 + 20 + 48, PAGE_SIZE), i, j, k, runs = 0, failed = 0;

	pages = kvcalloc(max, sizeof(*pages), GFP_KERNEL);
	if (!pages)
		return -ENOMEM;
	for (i = 0; i < max; i++) {
		pages[i] = alloc_page(GFP_KERNEL);
		if (!pages[i]) {
			pr_info("eip93big: RESULT no memory, nothing tested\n");
			goto out;
		}
	}
	for (i = 0; i < ARRAY_SIZE(algs); i++)
		for (j = 0; j < ARRAY_SIZE(lens); j++)
			for (k = 0; k < ARRAY_SIZE(offs); k++) {
				long bad = one(algs[i][0], algs[i][1], lens[j], offs[k]);

				runs++;
				if (!bad)
					continue;
				failed++;
				pr_info("eip93big: FAIL %s, %zu bytes at +%u: %ld %s\n", algs[i][0], lens[j],
					offs[k], bad, bad < 0 ? "(error)" : "bytes are wrong");
			}
	for (i = 0; i < 4; i++) {
		if (i == 3 ? !crypto_has_ahash("cmac(aes-eip93)", 0, 0) : !crypto_has_aead("gcm(aes-eip93)", 0, 0))
			continue;
		for (j = 0; j < ARRAY_SIZE(lens) + 3; j++)
			for (k = 0; k < ARRAY_SIZE(offs); k++) {
				static const char * const what[] = { "gcm sealed", "gcm opened", "gcm refused", "cmac" };
				size_t len = j < ARRAY_SIZE(lens) ? lens[j] : SZ_16K + (j - ARRAY_SIZE(lens)) * 1001;
				long bad = one_mode(i, len, offs[k]);

				runs++;
				if (!bad)
					continue;
				failed++;
				pr_info("eip93big: FAIL %s, %zu bytes at +%u: %ld\n", what[i], len, offs[k], bad);
			}
	}
	pr_info("eip93big: RESULT %u runs, %u failed\n", runs, failed);
out:
	for (i = 0; i < max && pages[i]; i++)
		__free_page(pages[i]);
	kvfree(pages);
	return -EAGAIN;
}
module_init(eip93big_init);
MODULE_DESCRIPTION("EIP-93 test with large requests");
MODULE_LICENSE("GPL");
