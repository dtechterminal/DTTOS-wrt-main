// SPDX-License-Identifier: GPL-2.0
/*
 * Requests of a megabyte and more, as the network share sends them: the engine
 * encrypts, software decrypts, and every byte must be back (openwrt-patches/0092).
 * Needs up to 4 MiB of memory in single pages, one test at a time. insmod ends
 * with an error on purpose: nothing stays loaded. Read the RESULT line.
 */
#include <linux/module.h>
#include <linux/scatterlist.h>
#include <linux/random.h>
#include <linux/sizes.h>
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

static int __init eip93big_init(void)
{
	static const char * const algs[][2] = {
		{ "ctr(aes-eip93)", "ctr(aes)" }, { "cbc(aes-eip93)", "cbc(aes)" }, { "ecb(aes-eip93)", "ecb(aes)" },
	};
	static const size_t lens[] = { SZ_1M - 128, SZ_1M, SZ_1M + 80, 2 * SZ_1M + 4096, SZ_4M + 80 };
	static const unsigned int offs[] = { 0, 20 };	/* 20: needs a bounce buffer */
	unsigned int max = DIV_ROUND_UP(SZ_4M + 80 + 20, PAGE_SIZE), i, j, k, runs = 0, failed = 0;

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
