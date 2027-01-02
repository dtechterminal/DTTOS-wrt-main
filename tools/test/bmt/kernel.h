/* What en75_bmt.c needs of Linux, on a PC. The flash is in test.c. */
#include <errno.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint8_t u8;
typedef int8_t s8;
typedef uint16_t u16;
typedef uint32_t u32;
typedef uint64_t u64;
typedef uint32_t __be32;
typedef long long loff_t_;
/* as in the kernel: with one argument, which C has only since C23 */
#undef static_assert
#define static_assert(expr, ...) _Static_assert(expr, #expr)
#define loff_t loff_t_

#define GFP_KERNEL 0
#define krealloc(p, n, f) realloc(p, n)
#define min(a, b) ((a) < (b) ? (a) : (b))
#define sort(b, n, s, c, x) qsort(b, n, s, c)
#define be32_to_cpup(p) __builtin_bswap32(*(p))

#define ERR_PTR(e) ((void *)(intptr_t)(e))
#define PTR_ERR(p) ((int)(intptr_t)(p))
#define IS_ERR(p) ((uintptr_t)(p) >= (uintptr_t)-4095)

/* a warning of the kernel is a fault here */
static inline int warned(const char *what)
{
	printf("FAIL the driver warns: %s\n", what);
	exit(1);
}
#define WARN_ON(c) ((c) ? warned(#c) : 0)
#define WARN_ON_ONCE(c) WARN_ON(c)
#define WARN_ONCE(...) warned("WARN_ONCE")

static inline void quiet(const char *fmt, ...) { (void)fmt; }
#define pr_err quiet
#define pr_warn quiet
#define pr_info quiet
#define pr_debug quiet

/* the device tree: one node with some properties, one partition */
struct device_node {
	const char *const *props;
	u32 table_size;
	__be32 reg[2];
	struct device_node *parts;
};
static inline bool of_property_read_bool(const struct device_node *np, const char *name)
{
	for (const char *const *p = np ? np->props : NULL; p && *p; p++)
		if (!strcmp(*p, name))
			return true;
	return false;
}
#define of_property_read_u32(np, name, out) \
	(!strcmp(name, "econet,bbt-table-size") ? (*(out) = (np)->table_size, 0) : -EINVAL)
#define of_property_read_variable_u32_array(np, name, out, lo, hi) ((void)(out), -EINVAL)
#define of_get_child_by_name(np, name) ((np)->parts)
#define of_get_property(np, name, len) ((np)->reg)
#define for_each_child_of_node_scoped(parent, child) \
	for (struct device_node *child = (parent); child; child = NULL)
#define of_node_put(np) ((void)(np))

enum { MTD_OPS_PLACE_OOB };
struct mtd_info { u64 size; };
struct mtd_oob_ops {
	int mode;
	u32 ooboffs, ooblen, len;
	u8 *oobbuf, *datbuf;
};
struct bmt_desc {
	struct mtd_info *mtd;
	unsigned char *data_buf;
	int (*_write_oob)(struct mtd_info *mtd, loff_t to, struct mtd_oob_ops *ops);
	u32 pg_size, blk_size;
	u16 pg_shift, blk_shift, total_blks;
};
extern struct bmt_desc bmtd;
struct mtk_bmt_ops {
	int (*init)(struct device_node *np);
	bool (*remap_block)(u16 block, u16 mapped_block, int copy_len);
	void (*unmap_block)(u16 block);
	int (*get_mapping_block)(int block);
	int (*debug)(void *data, u64 val);
};
u32 blk_pg(u16 block);
int bbt_nand_read(u32 page, unsigned char *dat, int dat_len, unsigned char *fdm, int fdm_len);
int bbt_nand_erase(u16 block);
int bbt_nand_copy(u16 dest_blk, u16 src_blk, loff_t max_offset);
