/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Just enough of the kernel to compile the PON PHY and monitor drivers as a
 * host program: run.sh makes every <linux/...> header include this file. A
 * mapped register is its physical address, and readl/writel go to the fake
 * chip in test_en7523.c.
 */
#ifndef KSTUB_H
#define KSTUB_H
#include <errno.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

typedef uint8_t u8; typedef uint16_t u16; typedef uint32_t u32;
typedef int8_t s8; typedef int16_t s16; typedef int32_t s32; typedef unsigned long long u64; typedef long long s64;
typedef uintptr_t resource_size_t;

#define BIT(n)			(1U << (n))
#define GENMASK(h, l)		((~0U >> (31 - (h))) & (~0U << (l)))
#define FIELD_GET(m, v)		(((v) & (m)) >> __builtin_ctz(m))
#define FIELD_PREP(m, v)	(((u32)(v) << __builtin_ctz(m)) & (m))
#define field_prep		FIELD_PREP
#define ARRAY_SIZE(a)		(sizeof(a) / sizeof((a)[0]))
#define SZ_4K			0x1000
#define HZ			100
#define __iomem
#define __maybe_unused		__attribute__((unused))
#define THIS_MODULE		NULL
#define EPROBE_DEFER		517
#define READ_ONCE(x)		(x)
#define WRITE_ONCE(x, v)	((x) = (v))
#define container_of(p, t, m)	((t *)((char *)(p) - offsetof(t, m)))
#define ERR_PTR(e)		((void *)(intptr_t)(e))
#define IOMEM_ERR_PTR		ERR_PTR
#define PTR_ERR(p)		((int)(intptr_t)(p))
#define IS_ERR(p)		((uintptr_t)(p) >= (uintptr_t)-4095)
#define IS_ERR_OR_NULL(p)	(!(p) || IS_ERR(p))
#define IS_REACHABLE(x)		1

/* time */
void delay_us(unsigned int us);
#define udelay(n)		delay_us(n)
#define mdelay(n)		delay_us((n) * 1000)
#define fsleep(n)		delay_us(n)
extern unsigned long jiffies;
#define msecs_to_jiffies(ms)	((ms) * HZ / 1000)
#define time_after_eq(a, b)	((long)((a) - (b)) >= 0)

/* log */
void klog(const char *fmt, ...);
#define dev_info(d, ...)	((void)(d), klog(__VA_ARGS__))
#define dev_dbg			dev_info
#define dev_warn		dev_info
#define dev_err			dev_info
#define dev_crit		dev_info
#define dev_warn_ratelimited	dev_info
#define dev_err_ratelimited	dev_info
#define dev_err_probe(d, e, ...) (dev_info(d, __VA_ARGS__), (e))

/* locks and work; the locks hold off the test's second core */
void take(int *lock);
void release(int *lock);
struct mutex { int held; };
#define mutex_lock(m)		take(&(m)->held)
#define mutex_unlock(m)		release(&(m)->held)
#define mutex_init(m)		((m)->held = 0)
typedef int spinlock_t;
#define spin_lock_init(l)	(*(l) = 0)
#define spin_lock_irqsave(l, f)	((f) = 0, take(l))
#define spin_unlock_irqrestore(l, f) ((void)(f), release(l))
struct work_struct { int pending; };
struct delayed_work { struct work_struct work; void (*fn)(struct work_struct *); };
#define to_delayed_work(w)	container_of(w, struct delayed_work, work)
#define INIT_DELAYED_WORK(w, f)	((w)->fn = (f))
#define schedule_delayed_work(w, t) ((void)(t), (w)->work.pending = 1)
#define mod_delayed_work(q, w, t) schedule_delayed_work(w, t)
#define cancel_delayed_work_sync(w) ((w)->work.pending = 0)

struct device;

/* registers */
u32 readl(const void *addr);
void writel(u32 v, void *addr);

struct regmap_config { const char *name; int reg_bits, val_bits, reg_stride, max_register; };
struct regmap;
#define devm_regmap_init_mmio(d, base, c) ((void)(d), (void)(c), (struct regmap *)(base))
static inline int regmap_read(struct regmap *m, u32 reg, u32 *v)
{
	*v = readl((char *)m + reg);
	return 0;
}
static inline int regmap_write(struct regmap *m, u32 reg, u32 v)
{
	writel(v, (char *)m + reg);
	return 0;
}
/* the kernel leaves out a write that changes nothing; here it stays visible */
static inline int regmap_update_bits(struct regmap *m, u32 reg, u32 mask, u32 v)
{
	return regmap_write(m, reg, (readl((char *)m + reg) & ~mask) | (v & mask));
}
#define regmap_clear_bits(m, reg, bits) regmap_update_bits(m, reg, bits, 0)

struct reset_control;
int reset_control_assert(struct reset_control *r);
int reset_control_deassert(struct reset_control *r);
struct reset_control *devm_reset_control_get_optional_exclusive(struct device *dev, const char *id);

/* devices */
struct module;
struct attribute { const char *name; };
struct attribute_group { struct attribute **attrs; };
struct device_node { const char *const *props; };
struct of_device_id { const char *compatible; const void *data; };
struct device_driver {
	const char *name;
	const struct of_device_id *of_match_table;
	const struct attribute_group **dev_groups;
	struct module *owner;
	bool suppress_bind_attrs;
};
struct device {
	void *drvdata;
	const void *match_data;
	struct device_node *of_node;
	struct device_driver *driver;
};
struct resource { const char *name; resource_size_t start, size; };
struct platform_device { struct device dev; struct resource *res; int nres; };
struct platform_driver {
	int (*probe)(struct platform_device *pdev);
	void (*shutdown)(struct platform_device *pdev);
	struct device_driver driver;
};
#define IORESOURCE_MEM		0
#define resource_size(r)	((r)->size)
#define device_get_match_data(d) ((d)->match_data)
#define dev_get_drvdata(d)	((d)->drvdata)
#define platform_get_drvdata(p)	((p)->dev.drvdata)
#define platform_set_drvdata(p, v) ((p)->dev.drvdata = (v))
#define to_platform_device(d)	container_of(d, struct platform_device, dev)
struct resource *platform_get_resource(struct platform_device *p, int type, int n);
struct resource *platform_get_resource_byname(struct platform_device *p, int type, const char *name);
#define devm_ioremap(d, a, n)	((void)(d), (void)(n), (void *)(a))
#define devm_ioremap_resource(d, r) ((void)(d), (void *)(r)->start)
bool of_property_present(const struct device_node *np, const char *name);
#define device_property_read_bool(d, n) of_property_present((d)->of_node, n)

#define GFP_KERNEL		0
#define devm_kzalloc(d, n, f)	((void)(d), devm_alloc(n))
void *devm_alloc(size_t n);
int devm_add_action_or_reset(struct device *dev, void (*fn)(void *), void *data);

/* pins: this board's PHY node names none, and the test insists on that */
struct gpio_desc;
struct pinctrl;
struct pinctrl_state;
#define GPIOD_OUT_HIGH		1
struct gpio_desc *devm_gpiod_get_optional(struct device *dev, const char *id, int flags);
void gpiod_set_value_cansleep(struct gpio_desc *g, int v);
struct pinctrl *devm_pinctrl_get(struct device *dev);
struct pinctrl_state *pinctrl_lookup_state(struct pinctrl *p, const char *name);
int pinctrl_select_state(struct pinctrl *p, struct pinctrl_state *s);

/* phy */
enum phy_mode { PHY_MODE_INVALID, PHY_MODE_ETHERNET };
struct phy;
struct phy_ops {
	int (*init)(struct phy *phy);
	int (*exit)(struct phy *phy);
	int (*power_on)(struct phy *phy);
	int (*power_off)(struct phy *phy);
	int (*set_mode)(struct phy *phy, enum phy_mode mode, int submode);
	int (*reset)(struct phy *phy);
	struct module *owner;
};
struct phy { struct device dev; const struct phy_ops *ops; };
struct phy_provider;
#define phy_get_drvdata(p)	((p)->dev.drvdata)
#define phy_set_drvdata(p, v)	((p)->dev.drvdata = (v))
#define phy_init(p)		((p)->ops->init(p))
#define phy_exit(p)		((p)->ops->exit(p))
#define phy_power_on(p)		((p)->ops->power_on(p))
#define phy_power_off(p)	((p)->ops->power_off(p))
#define phy_set_mode_ext(p, m, s) ((p)->ops->set_mode(p, m, s))
struct phy *devm_phy_create(struct device *dev, void *np, const struct phy_ops *ops);
struct phy *devm_phy_get(struct device *dev, const char *name);
#define devm_of_phy_provider_register(d, x) ((void)(d), (struct phy_provider *)8)

/* files */
#define DEVICE_ATTR_RO(n) struct device_attribute dev_attr_##n = { { #n } }; \
	static void *use_##n __maybe_unused = (void *)n##_show
struct device_attribute { struct attribute attr; };
#define ATTRIBUTE_GROUPS(n) static const struct attribute_group n##_group = { n##_attrs }; \
	static const struct attribute_group *n##_groups[] = { &n##_group, NULL }
#define sysfs_emit(b, ...)	sprintf(b, __VA_ARGS__)
#define sysfs_emit_at(b, n, ...) sprintf((b) + (n), __VA_ARGS__)
#define strscpy(d, s, n)	snprintf(d, n, "%s", s)
struct dentry;
struct seq_file { void *private; };
struct file_operations { void *show, *owner, *open, *read, *llseek; };
#define seq_printf(s, ...)	((void)(s), klog(__VA_ARGS__))
#define seq_puts(s, t)		((void)(s), klog(t))
#define DEFINE_SHOW_ATTRIBUTE(n) static const struct file_operations n##_fops = { (void *)n##_show }
#define debugfs_create_dir(n, p) ((struct dentry *)NULL)
struct dentry *debugfs_create_file(const char *name, int mode, struct dentry *dir, void *data,
				   const struct file_operations *fops);
void debugfs_remove(struct dentry *file);
#define debugfs_remove_recursive(d) ((void)(d))
static inline u16 get_unaligned_be16(const u8 *p) { return p[0] << 8 | p[1]; }
static inline u16 get_unaligned_le16(const u8 *p) { return p[1] << 8 | p[0]; }
static inline u32 get_unaligned_le32(const u8 *p) { return (u32)get_unaligned_le16(p + 2) << 16 | get_unaligned_le16(p); }
static inline void put_unaligned_be16(u16 v, u8 *p) { p[0] = v >> 8; p[1] = v; }
static inline void put_unaligned_be32(u32 v, u8 *p)
{
	p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v;
}

/* I2C, flash: the optics drivers (test_optics.c has the chips behind them) */
struct i2c_adapter { int nr; };
struct i2c_client { struct device dev; u16 addr; struct i2c_adapter *adapter; };
struct i2c_msg { u16 addr, flags, len; u8 *buf; };
struct i2c_device_id { const char *name; };
struct i2c_driver {
	struct device_driver driver;
	int (*probe)(struct i2c_client *client);
	void (*remove)(struct i2c_client *client);
	const struct i2c_device_id *id_table;
};
#define I2C_M_RD		1
#define I2C_FUNC_I2C		1
#define i2c_check_functionality(a, f) ((void)(a), 1)
#define i2c_set_clientdata(c, v) ((c)->dev.drvdata = (v))
#define i2c_get_clientdata(c)	((c)->dev.drvdata)
#define to_i2c_client(d)	container_of(d, struct i2c_client, dev)
#define device_lock(d)		((void)(d))
#define device_unlock(d)	((void)(d))
#define put_device(d)		((void)(d))
struct i2c_client *of_find_i2c_device_by_node(struct device_node *np);
int i2c_master_send(struct i2c_client *c, const u8 *buf, int len);
int i2c_transfer(struct i2c_adapter *a, struct i2c_msg *msgs, int n);
#define module_i2c_driver(d)	struct i2c_driver *d##_get(void) { return &(d); } \
	extern int unused_param
struct mtd_info { u64 size; };
struct mtd_info *get_mtd_device_nm(const char *name);
#define put_mtd_device(m)	((void)(m))
int mtd_read(struct mtd_info *m, long long at, size_t len, size_t *got, u8 *buf);
#define mtd_is_bitflip(r)	((r) == -EUCLEAN)
extern int warned;
#define WARN_ON_ONCE(c)		({ bool w_ = (c); warned += w_; w_; })
#define msleep(n)		delay_us((n) * 1000)
#define min_t(t, a, b)		((t)(a) < (t)(b) ? (t)(a) : (t)(b))
#define clamp_t(t, v, l, h)	((t)(v) < (t)(l) ? (t)(l) : (t)(v) > (t)(h) ? (t)(h) : (t)(v))
#define div_s64(a, b)		((s64)(a) / (b))
#define scnprintf		snprintf
#define kzalloc(n, f)		calloc(1, n)
#define kcalloc(k, n, f)	calloc(k, n)
#define kfree(p)		free((void *)(p))
#define kfree_sensitive(p)	free(p)
#define memzero_explicit(p, n)	memset(p, 0, n)
static inline void *memchr_inv(const void *p, int c, size_t n)
{
	const u8 *b = p;

	for (; n; n--, b++)
		if (*b != (u8)c)
			return (void *)b;
	return NULL;
}
static inline int kstrtobool(const char *s, bool *v)
{
	*v = *s == '1';
	return *s == '0' || *s == '1' ? 0 : -EINVAL;
}
#define DEVICE_ATTR_WO(n) struct device_attribute dev_attr_##n = { { #n } }; \
	static void *use_##n __maybe_unused = (void *)n##_store
struct file { void *private_data; };
#define __user
#define simple_open		NULL
#define default_llseek		NULL
#define simple_read_from_buffer(u, n, pos, from, len) ((void)(u), (void)(pos), (void)(from), (ssize_t)(len))
#define dev_name(d)		((void)(d), "test")

#define EXPORT_SYMBOL_GPL(x)	extern int unused_param
#define module_param(n, t, m)	extern int unused_param
#define MODULE_PARM_DESC(a, b)	extern int unused_param
#define MODULE_DEVICE_TABLE(a, b) extern int unused_param
#define MODULE_DESCRIPTION(x)	extern int unused_param
#define MODULE_VERSION(x)	extern int unused_param
#define MODULE_AUTHOR(x)	extern int unused_param
#define MODULE_LICENSE(x)	extern int unused_param
#define module_platform_driver(d) extern int unused_param

#endif
