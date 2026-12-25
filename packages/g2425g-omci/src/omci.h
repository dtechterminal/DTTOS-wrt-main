/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * omcid: ITU-T G.988 OMCI, ONU side, for the Nokia G-2425G OpenWrt port.
 * Baseline message set (ONU2-G reports OMCC version 0xA0, as the stock
 * unit does). Design and ME table: notes/research/omci.md.
 *
 * Nothing in this program can write flash. Files are opened for writing
 * in exactly two places: the OMCI character device (constant path
 * G2425G_OMCI_DEV, main.c) and ram_open_write() (swdl.c), which refuses
 * anything that is not a regular file on tmpfs/ramfs. The software
 * download path keeps image sections in RAM and never starts a program.
 */
#ifndef OMCID_H
#define OMCID_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#define OMCI_DEVID_BASELINE	0x0a
#define OMCI_DEVID_EXTENDED	0x0b
#define OMCI_MSG_LEN		40	/* baseline message without trailer */
#define OMCI_FRAME_LEN		48	/* with the 8-byte trailer */
#define OMCI_CONTENT		32
#define OMCI_MAX_ATTR		16
#define UPLOAD_SPACE		26	/* attribute bytes in a MIB upload next response */
#define GET_SPACE		25	/* attribute bytes in a get response */
#define SET_SPACE		30	/* attribute bytes in a set request / AVC */
#define GETNEXT_SPACE		29

enum omci_mt {
	MT_CREATE = 4, MT_DELETE = 6, MT_SET = 8, MT_GET = 9,
	MT_GET_ALL_ALARMS = 11, MT_GET_ALL_ALARMS_NEXT = 12,
	MT_MIB_UPLOAD = 13, MT_MIB_UPLOAD_NEXT = 14, MT_MIB_RESET = 15,
	MT_ALARM = 16, MT_AVC = 17, MT_TEST = 18,
	MT_START_SWDL = 19, MT_DOWNLOAD_SECTION = 20, MT_END_SWDL = 21,
	MT_ACTIVATE_IMAGE = 22, MT_COMMIT_IMAGE = 23,
	MT_SYNC_TIME = 24, MT_REBOOT = 25, MT_GET_NEXT = 26,
	MT_TEST_RESULT = 27, MT_GET_CURRENT_DATA = 28, MT_SET_TABLE = 29,
};
#define MT_DB	0x80
#define MT_AR	0x40
#define MT_AK	0x20
#define MT_MASK	0x1f

enum omci_result {
	RC_OK = 0, RC_PROC_ERR = 1, RC_NOT_SUPP = 2, RC_PARAM_ERR = 3,
	RC_UNKNOWN_ME = 4, RC_UNKNOWN_INST = 5, RC_BUSY = 6, RC_EXISTS = 7,
	RC_ATTR_FAILED = 9,
};

/* attribute flags */
#define A_R	0x01
#define A_W	0x02
#define A_SBC	0x04	/* set-by-create */
#define A_TABLE	0x08	/* size = one table entry */
#define A_NOUP	0x10	/* never in a MIB upload */

/* class flags */
#define C_CREATE	0x01	/* the OLT creates and deletes it */
#define C_IDENTITY	0x02	/* values are per-unit secrets: never logged */
#define C_VENDOR	0x04	/* vendor ME, attribute sizes inferred (omci.md) */
#define C_NOUPLOAD	0x08	/* not part of the MIB upload */

struct attr_def {
	uint8_t size;
	uint8_t flags;
};

struct me_class {
	uint16_t id;
	const char *name;
	uint8_t flags;
	uint8_t nattr;
	struct attr_def a[OMCI_MAX_ATTR];	/* a[0] = attribute 1 */
	/* MIB upload layout as the stock ONU sends it: one upload message per
	 * mask. nup == 0: first-fit packing of the uploadable attributes. */
	uint8_t nup;
	uint16_t up[4];
};

struct me_table {
	uint8_t *d;
	size_t n;			/* entries of a[idx].size bytes */
};

/* MEs of unknown classes, and exact Set payloads of vendor MEs: kept per
 * mask and echoed by Get */
struct blob {
	uint16_t mask;
	uint8_t d[OMCI_CONTENT];
};

struct me {
	struct me *next;
	const struct me_class *c;	/* NULL: unknown class (blobs only) */
	uint16_t cls, id;
	bool olt;			/* created by the OLT */
	uint8_t *v;			/* attribute values, concatenated */
	struct me_table t[OMCI_MAX_ATTR];
	uint8_t alarm[28];
	struct blob *blob;
	unsigned nblob;
};

struct identity {
	char source[8];			/* where the serial came from: uci, ri, none */
	char vendor[5];			/* GPON vendor ID, 4 chars */
	uint8_t vssn[4];
	bool have_serial;
	uint8_t mac[6];
	bool have_mac;
	char loid[25];
	char loid_pw[13];
	char hw_version[15];
	char model[21];
};

#define SW_IMAGES 6
struct sw_image {
	char version[15];
	uint8_t committed, active, valid;
};

struct override {
	uint16_t cls, inst;
	uint8_t attr, len;
	uint8_t v[32];
};

#define MAX_ROUTER_UNI	4
#define MAX_OVERRIDE	32
#define NLAN		4
/* the defaults config_defaults() starts from (config.c): omcid's state
 * directory, where it keeps the configuration images the OLT pushed
 * (g2425g.cwmp OLT_IMAGE_DIR = OMCI_STATE_DIR "/" OMCI_CONFIG_IMAGES), and
 * the UNI the OLT builds the router's service on (stock: PPTP 0x0101) */
#define OMCI_STATE_DIR		"/var/run/g2425g-omci"
#define OMCI_CONFIG_IMAGES	"config-images"
#define OMCI_ROUTER_UNI_DEFAULT	0x0101

/* the stock firmware whose MIB is reproduced (option profile.mib) */
enum omci_mib { MIB_G2425G = 0, MIB_RH821GWV };

struct config {
	char root[200];			/* path prefix for tests ("" on the box) */
	char state_dir[128];
	int debug;
	int apply;			/* run the UCI apply script on changes */
	int reboot_action;		/* 0 ignore, 1 emulate (MIB reset + PON restart) */
	int omci_me_quirk;		/* answer the OMCI ME (287) table like stock */
	int unknown_accept;		/* store and echo MEs of unknown classes */
	int download_policy;		/* 0 refuse, 1 emulate (RAM only, see swdl.c) */
	int config_images;		/* keep pushed configuration images (2..5) in RAM */
	int capture;			/* keep downloaded images in capture_dir (tmpfs) */
	char capture_dir[128];
	uint32_t capture_max;		/* bytes */
	int alarm_wan_down_bit, alarm_auth_fail_bit;	/* vendor ME 0xFF2C, -1 off */
	int iphost_mac_offset;
	int mib;			/* enum omci_mib: whose stock MIB to report */
	uint32_t product_code;		/* ONU2-G vendor product code, 0 none */
	char onu_vendor[5];		/* ONU-G vendor ID, "" = the serial number's */
	char equipment_id[21];
	char model[21];			/* vendor ME 247 attribute 3 */
	uint16_t router_uni[MAX_ROUTER_UNI];	/* UNI MEs that stand for the router */
	unsigned nrouter_uni;
	int internet_vlan;		/* router-side VLAN, -1 = from OMCI */
	char internet_proto[8];
	int wan2_vlan;			/* router-side VLAN of a second WAN, 0 none */
	char wan2_proto[8];
	char wan2_service[12];		/* its role for the cwmp planner: IPTV, VOIP, OTHER */
	char lan_ifname[NLAN][16];	/* PPTP Ethernet UNI 0x0101.. */
	struct sw_image sw[SW_IMAGES];
	struct override ov[MAX_OVERRIDE];
	unsigned nov;
};

#define SWDL_WINDOW_MAX	256
#define SWDL_HEAD	0x118
#define SWDL_MAX_SIZE	(64u << 20)
/* data bytes of one Download section: 31 in a baseline message; some
 * OLTs (Nokia) send longer sections under the baseline device id */
#define SWDL_SEC_MAX	1965
/* a configuration image (instances 2..5) up to this size is kept */
#define SWDL_CFG_MAX	(1u << 20)
struct swdl {
	bool active;
	uint16_t inst;
	uint32_t size;
	unsigned window;		/* sections per window */
	uint32_t received;
	uint32_t crc_be, crc_le;	/* I.363.5 (AAL5) and reflected CRC-32, running */
	uint8_t head[SWDL_HEAD];	/* image header, kept for version parsing only */
	char version[15];		/* parsed from the header, "" unknown */
	unsigned sec_len;		/* data bytes per section (first section) */
	uint8_t *win;			/* window x sec_len */
	uint8_t have[SWDL_WINDOW_MAX];
	uint8_t *img;			/* a configuration image being kept, or NULL */
	int cap_fd;
	uint32_t windows_ok, windows_bad;
};

struct upload_entry {
	uint16_t cls, id, mask;
	uint8_t v[UPLOAD_SPACE];
};

struct alarm_entry {
	uint16_t cls, id;
	uint8_t bm[28];
};

struct uni_link {
	bool known, up, full;
	unsigned speed;
};

struct omci_ctx;
typedef void (*omci_out_fn)(struct omci_ctx *, const uint8_t *frame, size_t len);

struct omci_ctx {
	struct me *head, *tail;
	uint8_t mib_sync;
	uint8_t alarm_seq;
	struct upload_entry *upl;
	unsigned nupl;
	struct alarm_entry *alm;
	unsigned nalm;
	/* get / get next snapshot of one table attribute */
	uint16_t gn_cls, gn_id, gn_mask;
	uint8_t *gn;
	size_t gn_len;
	/* last request and response per TCI priority (retransmissions) */
	uint8_t last_req[2][OMCI_MSG_LEN];
	uint8_t last_resp[2][OMCI_FRAME_LEN];
	bool last_valid[2];
	struct identity id;
	struct config cfg;
	struct sw_image img[SW_IMAGES];	/* runtime image state (RAM) */
	struct swdl sw;
	struct uni_link link[NLAN];
	bool wan_down, wan_auth_fail;
	omci_out_fn out;
	void *priv;
	bool dp_dirty;
	bool cfgimg_new;		/* a configuration image was stored: run apply */
	bool reboot_pending;
	/* alarms/AVCs raised while a request is handled go out after its answer */
	bool in_request;
	uint8_t deferred[8][OMCI_FRAME_LEN];
	unsigned ndeferred;
	uint8_t tod[7];			/* last synchronize time */
	int olt_tz_minutes;		/* vendor ME 0xFF18 attribute 10 */
	uint32_t stats_rx, stats_tx, stats_dup, stats_bad, stats_ext, stats_reboots;
};

/* omci.c */
void omci_init(struct omci_ctx *ctx);
void omci_free(struct omci_ctx *ctx);
void omci_handle(struct omci_ctx *ctx, const uint8_t *frame, size_t len);
void omci_mib_reset(struct omci_ctx *ctx);
int omci_alarm(struct omci_ctx *ctx, uint16_t cls, uint16_t id, unsigned bit, bool on);
void omci_avc(struct omci_ctx *ctx, struct me *me, uint16_t mask);
void omci_trailer(uint8_t *frame);
uint32_t crc32_be(uint32_t crc, const uint8_t *p, size_t n);
uint32_t crc32_le(uint32_t crc, const uint8_t *p, size_t n);
const char *mt_name(unsigned mt);
bool class_sensitive(uint16_t cls);
void omci_log_frame(struct omci_ctx *ctx, const char *dir, const uint8_t *f);
void wan_alarm_update(struct omci_ctx *ctx);
static inline uint16_t be16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static inline uint32_t be32(const uint8_t *p)
{
	return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}
static inline void put16(uint8_t *p, uint16_t v) { p[0] = v >> 8; p[1] = v; }
static inline void put32(uint8_t *p, uint32_t v)
{
	p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v;
}

/* me_defs.c */
const struct me_class *me_class_find(uint16_t cls);
const char *me_class_name(uint16_t cls);
bool class_is_vendor_range(uint16_t cls);
unsigned me_class_count(void);
const struct me_class *me_class_at(unsigned i);

/* mib.c */
struct me *me_find(struct omci_ctx *ctx, uint16_t cls, uint16_t id);
struct me *me_new(struct omci_ctx *ctx, uint16_t cls, uint16_t id);
void me_delete(struct omci_ctx *ctx, struct me *me);
void mib_clear(struct omci_ctx *ctx);
unsigned attr_off(const struct me_class *c, unsigned idx);
uint8_t *me_attr(struct me *me, unsigned idx);
unsigned me_attr_size(const struct me *me, unsigned idx);
bool me_attr_is_table(const struct me *me, unsigned idx);
void me_set(struct me *me, unsigned idx, const void *src, size_t len);
void me_set_uint(struct me *me, unsigned idx, uint64_t v);
#define me_set_u8(m, i, v)	me_set_uint((m), (i), (v))
#define me_set_u16(m, i, v)	me_set_uint((m), (i), (v))
#define me_set_u32(m, i, v)	me_set_uint((m), (i), (v))
void me_set_str(struct me *me, unsigned idx, const char *s);
void me_fill(struct me *me, unsigned idx, uint8_t byte);
uint64_t me_uint(struct me *me, unsigned idx);
struct blob *me_blob(struct me *me, uint16_t mask, bool create);
int me_table_set(struct me *me, unsigned idx, const uint8_t *entry);
size_t me_table_bytes(struct me *me, unsigned idx, uint8_t **out);
void me_table_append(struct me *me, unsigned idx, const uint8_t *entry);
void me_ext_vlan_defaults(struct me *me);
bool ext_vlan_is_default(const uint8_t *rule);
unsigned mib_upload_build(struct omci_ctx *ctx);

/* profile.c */
void mib_build_default(struct omci_ctx *ctx);
void sw_images_apply(struct omci_ctx *ctx);
void uni_link_set(struct omci_ctx *ctx, unsigned idx, bool up, unsigned speed, bool full, bool notify);
void me_after_create(struct omci_ctx *ctx, struct me *me);
void me_after_set(struct omci_ctx *ctx, struct me *me, uint16_t mask);
void me_before_get(struct omci_ctx *ctx, struct me *me);

/* swdl.c */
extern unsigned ram_write_opens;
int ram_open_write(const char *path);
void swdl_reset(struct omci_ctx *ctx);
void swdl_start(struct omci_ctx *ctx, uint16_t inst, const uint8_t *c, uint8_t *r);
size_t swdl_content_len(const uint8_t *f, size_t len);
int swdl_section(struct omci_ctx *ctx, const uint8_t *c, size_t clen, bool last_in_window);
void swdl_end(struct omci_ctx *ctx, uint16_t inst, const uint8_t *c, uint8_t *r);
int swdl_activate(struct omci_ctx *ctx, uint16_t inst);
int swdl_commit(struct omci_ctx *ctx, uint16_t inst);
void sw_state_init(struct omci_ctx *ctx);
void sw_state_save(struct omci_ctx *ctx);
bool swdl_header_version(const uint8_t *head, size_t len, char out[15]);

/* identity.c */
void identity_load(struct omci_ctx *ctx);
int ri_parse(const uint8_t *buf, size_t len, struct identity *id, bool want_serial);

/* config.c */
void config_defaults(struct config *cfg);
void config_load(struct omci_ctx *ctx);
typedef void (*uci_cb)(void *arg, const char *stype, const char *sname,
		       const char *opt, const char *val);
int uci_lite_read(const char *path, uci_cb cb, void *arg);
int hex_decode(const char *s, uint8_t *out, size_t max);
void path_join(char *out, size_t n, const char *root, const char *path);

/* datapath.c */
struct dp;
struct dp *dp_build(struct omci_ctx *ctx);
void dp_free(struct dp *dp);
void dp_json(const struct dp *dp, FILE *f);
int dp_write(struct omci_ctx *ctx, const struct dp *dp);
int dp_push(const struct dp *dp, int fd);
int dp_run_apply(struct omci_ctx *ctx);
extern unsigned dp_spawns;

/* log.c */
extern int omcid_use_syslog;
extern int omcid_debug;
extern void (*omcid_log_hook)(int prio, const char *msg);
void logmsg(int prio, const char *fmt, ...) __attribute__((format(printf, 2, 3)));

#endif
