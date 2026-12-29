// SPDX-License-Identifier: GPL-2.0-only
/*
 * ME class table: attribute sizes and access from ITU-T G.988 for the
 * standard classes; for the vendor classes (Nokia/ALCL range 0xFF00+ and
 * the vendor-reserved 160/247/253) the sizes are inferred from the stock
 * ONU's MIB upload and the OLT's Set/Create payloads in the reference
 * trace (notes/research/omci.md, "Vendor MEs"). Where the trace does not
 * fix a size, the choice below keeps every observed payload consistent
 * and is marked "guess".
 *
 * up[]: the exact MIB upload layout of the stock ONU (one upload-next
 * message per mask, in this order). Classes without up[] are packed
 * first-fit (G.988 does not prescribe a split).
 */
#include <stddef.h>
#include "omci.h"

#define R	{0, A_R}
#define S(n, f)	{(n), (f)}
#define RO	A_R
#define RW	(A_R | A_W)
#define RWC	(A_R | A_W | A_SBC)
#define RT	(A_R | A_TABLE)
#define RWT	(A_R | A_W | A_TABLE)
#define NU	A_NOUP

static const struct me_class classes[] = {
	{ 2, "ONU data", 0, 1, { S(1, RW) }, 1, { 0x8000 } },
	{ 5, "Cardholder", 0, 9,
	  { S(1, RO), S(1, RW), S(1, RW), S(20, RW), S(20, RO), S(1, RW), S(1, RW), S(1, RW), S(1, RW) },
	  2, { 0xf000, 0x0f80 } },
	{ 6, "Circuit pack", 0, 14,
	  { S(1, RO), S(1, RO), S(8, RO), S(14, RO), S(4, RO), S(1, RW), S(1, RO), S(1, RW),
	    S(20, RO), S(1, RW), S(1, RO), S(1, RO), S(1, RO), S(4, RW) },
	  4, { 0xf000, 0x0f00, 0x00f8, 0x0004 } },
	/* the optional attributes 5 (product code) and 6 (image hash) are not in
	 * the stock upload: a Get of them is refused (do_get() has the result
	 * code), not answered with an empty product code (#129) */
	{ 7, "Software image", 0, 4, { S(14, RO), S(1, RO), S(1, RO), S(1, RO) }, 1, { 0xf000 } },
	{ 11, "PPTP Ethernet UNI", 0, 15,
	  { S(1, RW), S(1, RO), S(1, RW), S(1, RW), S(1, RW), S(1, RO), S(1, RO), S(2, RW),
	    S(1, RW), S(2, RW), S(1, RW), S(1, RW), S(1, RW), S(1, RW), S(1, RW) },
	  1, { 0xfff0 } },	/* stock uploads attributes 1-12 only */
	{ 45, "MAC bridge service profile", C_CREATE, 10,
	  { S(1, RWC), S(1, RWC), S(1, RWC), S(2, RWC), S(2, RWC), S(2, RWC), S(2, RWC),
	    S(1, RWC), S(1, RWC), S(4, RWC) } },
	{ 47, "MAC bridge port configuration data", C_CREATE, 13,
	  { S(2, RWC), S(1, RWC), S(1, RWC), S(2, RWC), S(2, RWC), S(2, RWC), S(1, RWC),
	    S(1, RWC), S(1, RWC), S(6, RO), S(2, RW), S(2, RW), S(1, RWC) } },
	{ 84, "VLAN tagging filter data", C_CREATE, 3,
	  { S(24, RWC), S(1, RWC), S(1, RWC) } },
	{ 130, "IEEE 802.1p mapper service profile", C_CREATE, 13,
	  { S(2, RWC), S(2, RWC), S(2, RWC), S(2, RWC), S(2, RWC), S(2, RWC), S(2, RWC),
	    S(2, RWC), S(2, RWC), S(1, RWC), S(24, RW), S(1, RWC), S(1, RWC) } },
	{ 131, "OLT-G", C_IDENTITY, 4, { S(4, RW), S(20, RW), S(14, RW), S(14, RW) },
	  3, { 0xc000, 0x2000, 0x1000 } },
	{ 133, "ONU power shedding", 0, 11,
	  { S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(2, RW),
	    S(2, RW), S(2, RW), S(2, RO) } },
	{ 134, "IP host config data", C_IDENTITY, 16,
	  { S(1, RW), S(6, RO), S(25, RW), S(4, RW), S(4, RW), S(4, RW), S(4, RW), S(4, RW),
	    S(4, RO), S(4, RO), S(4, RO), S(4, RO), S(4, RO), S(25, RO), S(25, RO), S(2, RW) },
	  2, { 0xde00, 0x2000 } },
	{ 138, "VoIP config data", 0, 8,
	  { S(1, RO), S(1, RW), S(4, RO), S(1, RW), S(2, RW), S(1, RO), S(1, RW), S(25, RO) },
	  1, { 0xfe00 } },
	{ 160, "Equipment extension package", 0, 2, { S(2, RW), S(2, RW) }, 1, { 0xc000 } },
	{ 171, "Extended VLAN tagging operation config data", C_CREATE, 8,
	  { S(1, RWC), S(2, RO), S(2, RW), S(2, RW), S(1, RW), S(16, RWT), S(2, RWC), S(24, RW) } },
	/* vendor-reserved range: attribute 3 = model name (\"G-2425G-A\") */
	{ 247, "vendor 247 (model)", C_VENDOR, 3,
	  { S(1, RW | NU), S(1, RW | NU), S(20, RO) }, 1, { 0x2000 } },
	{ 253, "vendor 253 (per UNI)", C_VENDOR, 2, { S(1, RW | NU), S(1, RW) }, 1, { 0x4000 } },
	{ 256, "ONU-G", C_IDENTITY, 13,
	  { S(4, RO), S(14, RO), S(8, RO), S(1, RO), S(1, RO), S(1, RW), S(1, RW), S(1, RO),
	    S(1, RO), S(24, RO), S(12, RO), S(1, RW), S(2, RW) },
	  4, { 0xe000, 0x1f80, 0x0040, 0x0038 } },
	{ 257, "ONU2-G", 0, 14,
	  { S(20, RO), S(1, RO), S(2, RO), S(1, RO), S(1, RW), S(2, RO), S(1, RO), S(1, RO),
	    S(2, RO), S(4, RO), S(2, RO), S(1, RW), S(2, RO), S(2, RO) },
	  2, { 0xf800, 0x07fc } },
	{ 262, "T-CONT", 0, 3, { S(2, RW), S(1, RO), S(1, RW) } },
	{ 263, "ANI-G", 0, 16,
	  { S(1, RO), S(2, RO), S(2, RW), S(1, RO), S(1, RO), S(1, RW), S(1, RW), S(1, RW),
	    S(1, RW), S(2, RO), S(1, RW), S(1, RW), S(2, RO), S(2, RO), S(1, RW), S(1, RW) },
	  1, { 0xffff } },
	{ 264, "UNI-G", 0, 5, { S(2, RW), S(1, RW), S(1, RO), S(2, RW), S(2, RW) } },
	{ 266, "GEM interworking TP", C_CREATE, 8,
	  { S(2, RWC), S(1, RWC), S(2, RWC), S(2, RWC), S(1, RO), S(1, RO), S(2, RWC), S(1, RW) } },
	{ 268, "GEM port network CTP", C_CREATE, 10,
	  { S(2, RWC), S(2, RWC), S(1, RWC), S(2, RWC), S(2, RWC), S(1, RO), S(2, RWC), S(1, RO),
	    S(2, RWC), S(1, RWC) } },
	{ 272, "GAL Ethernet profile", C_CREATE, 1, { S(2, RWC) } },
	{ 273, "Threshold data 1", C_CREATE, 7,
	  { S(4, RWC), S(4, RWC), S(4, RWC), S(4, RWC), S(4, RWC), S(4, RWC), S(4, RWC) } },
	{ 274, "Threshold data 2", C_CREATE, 7,
	  { S(4, RWC), S(4, RWC), S(4, RWC), S(4, RWC), S(4, RWC), S(4, RWC), S(4, RWC) } },
	{ 277, "Priority queue", 0, 16,
	  { S(1, RO), S(2, RO), S(2, RW), S(2, RW), S(2, RW), S(4, RW), S(2, RW), S(1, RW),
	    S(2, RW), S(4, RW), S(2, RW), S(2, RW), S(8, RW), S(2, RW), S(1, RW), S(1, RW) },
	  2, { 0xfff0, 0x000f } },
	{ 278, "Traffic scheduler", 0, 4, { S(2, RO), S(2, RO), S(1, RO), S(1, RW) } },
	{ 281, "Multicast GEM interworking TP", C_CREATE, 10,
	  { S(2, RWC), S(1, RWC), S(2, RWC), S(2, RWC), S(1, RO), S(1, RO), S(2, RWC), S(1, RWC),
	    S(12, RWT), S(24, RWT) } },
	{ 287, "OMCI", C_NOUPLOAD, 2, { S(2, RT), S(1, RT) } },
	{ 309, "Multicast operations profile", C_CREATE, 16,
	  { S(1, RWC), S(1, RWC), S(1, RWC), S(2, RWC), S(1, RWC), S(4, RWC), S(24, RWT), S(24, RWT),
	    S(10, RT), S(1, RWC), S(4, RWC), S(4, RWC), S(4, RWC), S(4, RW), S(1, RW), S(3, RWC) } },
	{ 310, "Multicast subscriber config info", C_CREATE, 7,
	  { S(1, RWC), S(2, RWC), S(2, RWC), S(4, RWC), S(1, RWC), S(20, RWT), S(22, RWT) } },
	{ 311, "Multicast subscriber monitor", C_CREATE, 5,
	  { S(1, RWC), S(4, RO), S(4, RO), S(4, RO), S(24, RT) } },
	{ 329, "Virtual Ethernet interface point", 0, 5,
	  { S(1, RW), S(1, RO), S(25, RW), S(2, RW), S(2, RO) }, 1, { 0x1000 } },
	{ 340, "BBF TR-069 management server", 0, 3, { S(1, RW), S(2, RW), S(2, RW) },
	  1, { 0xe000 } },
	/* 0xFF01: created by the OLT with attribute 2 = 0xffff (a pointer,
	 * null), then polled with Get (all zero on stock): counters? sizes
	 * of 1 and 3..12 are guesses */
	{ 0xff01, "vendor 0xFF01", C_CREATE | C_VENDOR, 12,
	  { S(1, RO), S(2, RWC), S(2, RO), S(2, RO), S(2, RO), S(2, RO), S(2, RO), S(2, RO),
	    S(2, RO), S(2, RO), S(2, RO), S(2, RO) } },
	/* 0xFF10 "ONT generic v2": values redacted in the trace; only the
	 * masks are known (upload ff40/0020/0010, OLT Set d880). Sizes guess. */
	{ 0xff10, "vendor 0xFF10 (ONT generic v2)", C_IDENTITY | C_VENDOR, 12,
	  { S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(2, RW),
	    S(16, RW | NU), S(2, RW), S(20, RW), S(20, RW) },
	  3, { 0xff40, 0x0020, 0x0010 } },
	/* 0xFF11 "UNI supplemental 1 v2": 12 bytes, sizes fixed by the
	 * upload and four Sets except which of 2..7 is 16-bit (guess: 2) */
	{ 0xff11, "vendor 0xFF11 (UNI supplemental 1 v2)", C_VENDOR, 11,
	  { S(1, RW), S(2, RW), S(1, RW), S(1, RW), S(1, RW), S(1, RW), S(1, RW), S(1, RW),
	    S(1, RW), S(1, RW), S(1, RW) },
	  1, { 0xffe0 } },
	/* 0xFF15 (65301), per UNI and VEIP: all 0xff on stock (unset filters?) */
	{ 0xff15, "vendor 0xFF15", C_VENDOR, 13,
	  { S(1, RW), S(4, RW), S(4, RW), S(4, RW), S(4, RW), S(4, RW), S(4, RW), S(5, RW),
	    S(5, RW), S(5, RW), S(5, RW), S(6, RW), S(6, RW) },
	  3, { 0xfe00, 0x01e0, 0x0018 } },
	/* 0xFF18: OLT time. 9 = UTC seconds (Set, then SetTable every few
	 * minutes), 10 = offset minutes (330 = UTC+5:30); 1..7 sizes guess */
	{ 0xff18, "vendor 0xFF18 (OLT time)", C_VENDOR, 10,
	  { S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(4, RW), S(1, RW), S(16, RW | NU),
	    S(4, RW), S(2, RW) },
	  1, { 0xfec0 } },
	/* 0xFF19 "DS VLAN egress": 1 = mode, 2 = table (00 81 <VID>) */
	{ 0xff19, "vendor 0xFF19 (DS VLAN egress)", C_VENDOR, 2, { S(1, RW), S(4, RWT) },
	  1, { 0x8000 } },
	/* 0xFF1F (65311), per UNI: 1500-byte MTU/MRU-like values */
	{ 0xff1f, "vendor 0xFF1F", C_VENDOR, 13,
	  { S(1, RW), S(1, RW), S(25, RW), S(2, RW), S(2, RW), S(2, RW), S(2, RW), S(1, RW),
	    S(1, RW), S(4, RW), S(4, RW), S(2, RW), S(8, RW) },
	  4, { 0xc000, 0x2000, 0x1ff0, 0x0008 } },
	/* 0xFF20 (65312), ANI side 0x8001: four (byte, byte, word) groups */
	{ 0xff20, "vendor 0xFF20", C_VENDOR, 16,
	  { S(1, RW), S(1, RW), S(4, RW), S(1, RW), S(1, RW), S(4, RW), S(1, RW), S(1, RW),
	    S(4, RW), S(1, RW), S(1, RW), S(4, RW), S(1, RW), S(2, RW), S(1, RW), S(2, RW) },
	  2, { 0xfff8, 0x0007 } },
	{ 0xff26, "vendor 0xFF26", C_VENDOR, 1, { S(1, RW) }, 1, { 0x8000 } },
	/* 0xFF2C "ONT customized alarm": no attributes, alarms only */
	{ 0xff2c, "vendor 0xFF2C (ONT customized alarm)", C_VENDOR, 0, { R }, 1, { 0x0000 } },
	/* 0xFF37 "ONU lock key data": written by the OLT at the end of
	 * provisioning; not seen in the upload tail. Sizes guess. */
	{ 0xff37, "vendor 0xFF37 (ONU lock key data)", C_IDENTITY | C_VENDOR | C_NOUPLOAD, 2,
	  { S(4, RW), S(24, RW) } },
	/* 0xFFF8/0xFFF9: start with the ONU serial number (vendor + VSSN) */
	{ 0xfff8, "vendor 0xFFF8", C_IDENTITY | C_VENDOR, 4,
	  { S(8, RO), S(1, RO), S(2, RO), S(1, RO) }, 1, { 0xf000 } },
	{ 0xfff9, "vendor 0xFFF9", C_IDENTITY | C_VENDOR, 4,
	  { S(8, RO), S(1, RO), S(1, RO), S(1, RO) }, 1, { 0xf000 } },
	/* 0xFFFA (65530) "LOID authentication" (China Telecom CTC OMCI): operator
	 * ID, LOID, LOID password, authentication status (the OLT Sets it).
	 * OLTs that register by LOID Get attributes 2 and 3 right after
	 * ranging and deactivate an ONU that has no such ME (#129). Not on the
	 * stock unit's upload, so it stays out of ours. */
	{ 0xfffa, "LOID authentication", C_IDENTITY | C_VENDOR | C_NOUPLOAD, 4,
	  { S(4, RO), S(24, RO), S(12, RO), S(1, RW) } },
};

const struct me_class *me_class_find(uint16_t cls)
{
	for (size_t i = 0; i < sizeof(classes) / sizeof(classes[0]); i++)
		if (classes[i].id == cls)
			return &classes[i];
	return NULL;
}

const char *me_class_name(uint16_t cls)
{
	const struct me_class *c = me_class_find(cls);

	return c ? c->name : "unknown";
}

bool class_is_vendor_range(uint16_t cls)
{
	return (cls >= 240 && cls <= 255) || cls >= 0xff00;
}

unsigned me_class_count(void)
{
	return sizeof(classes) / sizeof(classes[0]);
}

const struct me_class *me_class_at(unsigned i)
{
	return i < me_class_count() ? &classes[i] : NULL;
}
