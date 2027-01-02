/* As much of Linux as the counting code needs, for a program on a PC. */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uint8_t u8; typedef uint16_t u16; typedef uint32_t u32; typedef uint64_t u64;
typedef u64 u64_stats_t;
#define HZ 250
static unsigned long jiffies = 1000;
#define time_before(a, b) ((long)((a) - (b)) < 0)
#define ETH_HLEN 14
#define VLAN_HLEN 4
#define PPPOE_SES_HLEN 8
#define ARPHRD_ETHER 1
#define ARPHRD_PPP 512
#define EXPORT_SYMBOL_GPL(x)
#define container_of(p, t, m) ((t *)((char *)(p) - offsetof(t, m)))

struct list_head { struct list_head *next, *prev; };
#define INIT_LIST_HEAD(l) ((l)->next = (l)->prev = (l))
static inline bool list_empty(const struct list_head *l) { return l->next == l; }
static inline void list_add_tail(struct list_head *n, struct list_head *h)
{ n->prev = h->prev; n->next = h; h->prev->next = n; h->prev = n; }
static inline void list_del(struct list_head *n) { n->prev->next = n->next; n->next->prev = n->prev; }
static inline void list_del_init(struct list_head *n) { list_del(n); INIT_LIST_HEAD(n); }
#define list_entry(p, t, m) container_of(p, t, m)
#define list_first_entry_or_null(h, t, m) (list_empty(h) ? NULL : list_entry((h)->next, t, m))
#define list_for_each_entry(p, h, m) \
	for (p = list_entry((h)->next, typeof(*p), m); &p->m != (h); p = list_entry(p->m.next, typeof(*p), m))
#define list_for_each_entry_safe(p, n, h, m) \
	for (p = list_entry((h)->next, typeof(*p), m), n = list_entry(p->m.next, typeof(*p), m); \
	     &p->m != (h); p = n, n = list_entry(n->m.next, typeof(*n), m))
#define kfree free

enum net_device_path_type { DEV_PATH_ETHERNET, DEV_PATH_VLAN, DEV_PATH_BRIDGE, DEV_PATH_PPPOE, DEV_PATH_DSA };
enum { NETDEV_PCPU_STAT_NONE, NETDEV_PCPU_STAT_TSTATS };
struct vlan_pcpu_stats { u64_stats_t rx_packets, rx_bytes, tx_packets, tx_bytes; int syncp; };
struct pcpu_sw_netstats { u64_stats_t rx_packets, rx_bytes, tx_packets, tx_bytes; int syncp; };
struct net { int unused; };
struct net_device {
	const char *name; u32 ifindex; u16 type; bool vlan; int pcpu_stat_type;
	struct vlan_pcpu_stats *vlan_pcpu_stats; struct pcpu_sw_netstats *tstats;
	struct net_device *down;	/* of the test: the next one towards the port */
};
struct sk_buff { unsigned int len; };
struct net_device *dev_get_by_index_rcu(struct net *net, u32 ifindex);
#define is_vlan_dev(d) ((d)->vlan)
#define vlan_dev_priv(d) (d)
#define this_cpu_ptr(p) (p)
#define u64_stats_update_begin(s) ((void)(s))
#define u64_stats_update_end(s) ((void)(s))
static inline void u64_stats_add(u64_stats_t *p, u64 v) { *p += v; }
enum flow_offload_tuple_dir { FLOW_OFFLOAD_DIR_ORIGINAL, FLOW_OFFLOAD_DIR_REPLY, FLOW_OFFLOAD_DIR_MAX };
