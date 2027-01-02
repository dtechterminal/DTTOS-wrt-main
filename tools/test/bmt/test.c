/*
 * The router's driver of the bad block tables (en75_bmt.c, included below)
 * on a made-up flash of 256 blocks. One case per run, as the driver has one
 * state: test CASE [property...]. Prints every write and erase, what the
 * driver answers, and a sum over the whole flash.
 */
#include DRIVER

#define BLOCKS 256
#define PAGE 2048
#define PAGES 2
#define TABLE 250
#define RESERVE 20	/* 8 % of the blocks */

static struct { u8 data[PAGE * PAGES]; u8 oob[4]; } flash[BLOCKS];

u32 blk_pg(u16 block) { return block * PAGES; }
int bbt_nand_read(u32 page, unsigned char *dat, int len, unsigned char *fdm, int fdm_len)
{
	memcpy(dat, flash[page / PAGES].data + page % PAGES * PAGE, len);
	memcpy(fdm, flash[page / PAGES].oob, fdm_len);
	return 0;
}
int bbt_nand_erase(u16 block)
{
	printf("erase %d\n", block);
	memset(&flash[block], 0xff, sizeof(flash[block]));
	return 0;
}
int bbt_nand_copy(u16 to, u16 from, loff_t len)
{
	(void)len;
	printf("copy %d to %d\n", from, to);
	memcpy(flash[to].data, flash[from].data, sizeof(flash[to].data));
	return 0;
}
static int flash_write(struct mtd_info *mtd, loff_t to, struct mtd_oob_ops *ops)
{
	int block = to / (PAGE * PAGES);

	(void)mtd;
	printf("write %d data %u mark %u\n", block, ops->len, ops->ooblen);
	for (u32 i = 0; i < ops->len; i++)
		flash[block].data[i] &= ops->datbuf[i];
	for (u32 i = 0; i < ops->ooblen; i++)
		flash[block].oob[i] &= ops->oobbuf[i];
	return 0;
}

static struct mtd_info mtd;
static u8 page[PAGE];
struct bmt_desc bmtd = {
	.mtd = &mtd, .data_buf = page, ._write_oob = flash_write,
	.pg_size = PAGE, .blk_size = PAGE * PAGES, .pg_shift = 11, .blk_shift = 12,
	.total_blks = BLOCKS,
};

static void put_bbt(int block, int bad)
{
	struct bbt_table t = { .header = { .signature = "RAWB", .version = 1, .size = 1 }, .table = { bad } };

	t.header.checksum = bbt_checksum(&t, TABLE);
	memcpy(flash[block].data, &t, sizeof(t.header) + TABLE * 2);
}
static void put_bmt(int block, int from, int to)
{
	struct bmt_table t = { .header = { .signature = "BMT", .version = 1, .size = 1 }, .table = { { from, to } } };

	t.header.checksum = bmt_checksum(&t, 1);
	memcpy(flash[block].data, &t, sizeof(t));
}

int main(int argc, char **argv)
{
	const char *name = argc > 1 ? argv[1] : "", *remap[] = { "econet,enable-remap", NULL };
	struct device_node part = { .props = remap };
	struct device_node np = { .props = (const char *const *)argv + 2, .table_size = TABLE, .parts = &part };
	int ret, first = BLOCKS - RESERVE;
	u32 sum = 0;

	/* blocks 16 to 47 may be remapped, as a kernel's partition on a router */
	part.reg[0] = __builtin_bswap32(16 * PAGE * PAGES);
	part.reg[1] = __builtin_bswap32(32 * PAGE * PAGES);

	memset(flash, 0xff, sizeof(flash));
	for (int i = 0; i < 64; i++)
		memset(flash[i].data, i, PAGE * PAGES);
	/* stock's tables: block 100 bad from the factory, 30 worn and now in 240 */
	flash[100].oob[0] = 0;
	flash[30].oob[0] = 0;
	memset(flash[240].data, 30, PAGE * PAGES);
	flash[240].oob[2] = 30;
	flash[240].oob[3] = 0;
	if (strcmp(name, "no-bbt"))
		put_bbt(first, 100);
	if (strcmp(name, "no-bmt") && strcmp(name, "no-bmt-remap"))
		put_bmt(BLOCKS - 1, 30, 240);
	if (!strcmp(name, "rest"))	/* half of a table, from a power cut */
		memset(flash[245].data, 0, 100);

	ret = en75_bmt_ops.init(&np);
	printf("init %d\n", ret);
	if (!ret) {
		printf("size %llu, block 30 in %d, 99 in %d, 100 in %d\n", (unsigned long long)mtd.size,
		       en75_bmt_ops.get_mapping_block(30), en75_bmt_ops.get_mapping_block(99), en75_bmt_ops.get_mapping_block(100));
		if (strstr(name, "remap"))
			printf("remap %d, block 20 in %d\n", en75_bmt_ops.remap_block(20, 20, PAGE),
			       en75_bmt_ops.get_mapping_block(20));
	}
	for (size_t i = 0; i < sizeof(flash); i++)
		sum = sum * 31 + ((u8 *)flash)[i];
	printf("flash %08x\n", sum);
	return 0;
}
