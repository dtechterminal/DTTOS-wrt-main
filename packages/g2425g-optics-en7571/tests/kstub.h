/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Just enough of the kernel to compile ../src/en7571-*.c as a host program:
 * run.sh makes every <linux/...> header include this file. The I2C calls go
 * to the fake chip in test_en7571.c.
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

typedef uint8_t u8; typedef uint16_t u16; typedef uint32_t u32; typedef uint64_t u64;
typedef int32_t s32; typedef int64_t s64;

#define BIT(n)		(1U << (n))
#define ARRAY_SIZE(a)	(sizeof(a) / sizeof((a)[0]))
#define HZ		100
#define THIS_MODULE	NULL
#define EPROBE_DEFER	517
#define ENOTSUPP	524
#define IS_REACHABLE(x)	1
#define container_of(p, t, m) ((t *)((char *)(p) - offsetof(t, m)))
#define clamp(v, lo, hi) ((v) < (lo) ? (lo) : (v) > (hi) ? (hi) : (v))
#define kfree_sensitive free
void trace_sleep(int ms);
#define usleep_range(a, b) trace_sleep((a) / 1000)
#define msleep(ms)	trace_sleep(ms)
#define lockdep_assert_held(l) ((void)0)
#define ERR_PTR(e)	((void *)(intptr_t)(e))
#define ERR_CAST(p)	((void *)(p))
#define PTR_ERR(p)	((int)(intptr_t)(p))
#define IS_ERR(p)	((uintptr_t)(p) >= (uintptr_t)-4095)

static inline s64 div_s64(s64 a, s32 b) { return a / b; }

#undef abs
extern int warned;
#define WARN_ON_ONCE(c)	({ bool c_ = (c); warned += c_; c_; })

struct attribute { const char *name; };
struct attribute_group { struct attribute **attrs; };
struct device_driver { const char *name; };
struct device { void *drvdata; void *driver; };
#define device_lock(d)	((void)(d))
#define device_unlock(d) ((void)(d))
#define put_device(d)	((void)(d))
struct device_node;
#define EXPORT_SYMBOL_GPL(x) extern int unused_param
struct device_attribute { struct attribute attr; };
#define DEVICE_ATTR_RO(n) struct device_attribute dev_attr_##n = { { #n } }; \
	static void *use_##n = (void *)n##_show
#define DEVICE_ATTR_WO(n) struct device_attribute dev_attr_##n = { { #n } }; \
	static void *use_##n = (void *)n##_store
#define ATTRIBUTE_GROUPS(n) static const struct attribute_group n##_group = { n##_attrs }; \
	static const struct attribute_group *n##_groups[] = { &n##_group, NULL }

#define dev_info(d, ...)	((void)(d), klog(__VA_ARGS__))
#define dev_warn		dev_info
#define dev_err			dev_info
#define dev_warn_ratelimited	dev_info
#define dev_err_probe(d, e, ...) (dev_info(d, __VA_ARGS__), (e))
void klog(const char *fmt, ...);

#define sysfs_emit(b, ...)	sprintf(b, __VA_ARGS__)
#define sysfs_emit_at(b, n, ...) sprintf((b) + (n), __VA_ARGS__)
static inline int kstrtobool(const char *s, bool *v)
{
	if (*s != '0' && *s != '1')
		return -EINVAL;
	*v = *s == '1';
	return 0;
}

struct mutex { int held; };
static inline void mutex_lock(struct mutex *m) { if (m->held++) abort(); }
static inline void mutex_unlock(struct mutex *m) { if (--m->held) abort(); }
#define devm_mutex_init(d, m)	((void)(d), (m)->held = 0)

struct work_struct { int pending; };
struct delayed_work { struct work_struct work; void (*fn)(struct work_struct *); };
#define to_delayed_work(w)	container_of(w, struct delayed_work, work)
#define INIT_DELAYED_WORK(w, f)	((w)->fn = (f))
#define schedule_delayed_work(w, t) ((void)(t), (w)->work.pending = 1)
#define cancel_delayed_work_sync(w) ((w)->work.pending = 0)

#define GFP_KERNEL		0
#define devm_kzalloc(d, n, f)	((void)(d), devm_alloc(n))
void *devm_alloc(size_t n);
int devm_add_action_or_reset(struct device *dev, void (*fn)(void *), void *data);

struct nvmem_cell { int x; };
struct nvmem_cell *devm_nvmem_cell_get(struct device *dev, const char *name);
void *nvmem_cell_read(struct nvmem_cell *cell, size_t *len);

struct dentry { int x; };
struct seq_file { void *private; };
struct file_operations { int x; };
#define seq_printf(s, ...)	((void)(s), klog(__VA_ARGS__))
#define DEFINE_SHOW_ATTRIBUTE(n) static const struct file_operations n##_fops = { sizeof(n##_show) }
#define debugfs_create_dir(n, p) ((struct dentry *)NULL)
#define debugfs_create_file(n, m, d, p, f) ((void)(d), (void)(p), (void)(f))
#define debugfs_remove_recursive(d) ((void)(d))
#define dev_name(d)		((void)(d), "fake")

/* the GPIO block: only ever read, see test_en7571.c */
#define __iomem
#define devm_ioremap(d, a, n)	((void)(d), (void)(n), (void *)(uintptr_t)(a))
u32 readl(const void *addr);
bool of_machine_is_compatible(const char *c);
static inline s64 div64_s64(s64 a, s64 b) { return a / b; }
#define abs(x)		((x) < 0 ? -(x) : (x))
#define min(a, b)	((a) < (b) ? (a) : (b))

struct i2c_adapter { int x; };
struct i2c_client { struct device dev; struct i2c_adapter *adapter; u16 addr; };
struct i2c_msg { u16 addr, flags, len; u8 *buf; };
#define I2C_M_RD		1
#define I2C_FUNC_I2C		1
#define i2c_check_functionality(a, f) 1
#define i2c_set_clientdata(c, p) ((c)->dev.drvdata = (p))
#define i2c_get_clientdata(c)	((c)->dev.drvdata)
#define to_i2c_client(d)	container_of(d, struct i2c_client, dev)
struct i2c_client *of_find_i2c_device_by_node(struct device_node *np);
int i2c_transfer(struct i2c_adapter *a, struct i2c_msg *m, int n);
int i2c_master_send(const struct i2c_client *c, const u8 *buf, int len);

struct of_device_id { const char *compatible; };
struct i2c_device_id { const char *name; };
struct i2c_driver {
	struct {
		const char *name;
		const struct of_device_id *of_match_table;
		const struct attribute_group **dev_groups;
		bool suppress_bind_attrs;
	} driver;
	int (*probe)(struct i2c_client *c);
	void (*shutdown)(struct i2c_client *c);
	const struct i2c_device_id *id_table;
};
#define module_i2c_driver(d)	static void *use_drv = &d
#define module_param(n, t, m)	extern int unused_param
#define MODULE_PARM_DESC(a, b)	extern int unused_param
#define MODULE_DESCRIPTION(x)	extern int unused_param
#define MODULE_VERSION(x)	extern int unused_param
#define MODULE_LICENSE(x)	extern int unused_param

#endif
