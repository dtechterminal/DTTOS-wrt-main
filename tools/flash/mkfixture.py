#!/usr/bin/env python3
"""Synthetic G-2425G images and fake partitions for host tests.

Nothing here is real firmware: kernels, rootfs and the "bootram" trailer are
pseudo-random data from a fixed seed, LZMA-compressed where the tools need
real LZMA streams.

  mkfixture.py factory OUT [opts]   OpenWrt-style factory.bin: HDR2 + LZMA
                                    kernel, pad to 7 MiB, "UBI#" + data
     --kernel-size N  unpacked kernel bytes (default 0x80000)
     --lclppb A,B,C   LZMA lc,lp,pb (default 1,2,2 like OpenWrt)
     --unknown-size   leave the LZMA size field all ones
     --usize-delta N  add N to the LZMA size field
     --random-kernel N  kernel_len N of random bytes (not LZMA)
     --gap-byte B     pad byte between kernel and 7 MiB (default 0x00)
     --ubi-size N     bytes from 7 MiB on (default 0x180000)
     --no-ubi         no "UBI#" magic at 7 MiB
     --total N        force HDR2 total_len (CRC left as computed)
     --rootfs-len N / --trailer-len N / --load-addr N   header fields
     --bad-crc / --bad-magic / --seed N

  mkfixture.py stock OUT [opts]     stock-style slot A dump: HDR2 + kernel +
                                    rootfs + LZMA trailer (props 0x5d), 0xFF
                                    to the 0x2200000 slot size
     --kernel-len N --rootfs-len N --bootram-size N
     --trailer-byte B --corrupt-trailer --truncate-trailer N
     --bad-crc --load-addr N --exact (no 0xFF padding) --seed N
     --slot-size N    pad to N instead (0x2980000 for the issue #72 layout)

  mkfixture.py devset DIR [--stock FILE]   fake /proc/mtd + /dev/mtdN files
                                    of a stock G-2425G (slot A = FILE or a
                                    fresh stock fixture, image1 erased, flag
                                    records {0,0,1,1,0,0}, RI "G-2425G-")
     --layout 415m    the 14-partition G-2425G-A of issue #72 instead: no
                      image_oflt, slots of 0x2980000, flag/flagback/ri at
                      mtd9/10/11; slot B holds a second stock image
     --running B      (with --layout 415m) stock runs from slot B: mtd2
                      "image0", mtd3 "linux", mtd4 "rootfs", flag records
                      {1,1,0,1,0,1} as the unit in issue #72 reported them
"""
import lzma, os, random, struct, sys, zlib

HL = 0x118
UBI_OFF = 7 << 20
SLOT = 0x2200000
SLOT_415M = 0x2980000   # issue #72 (tools/flash/common.h SLOT_SIZE_415M)
LOAD = 0x80002000

def jam(b):
    return (~zlib.crc32(b)) & 0xffffffff

def opts(a, spec):
    """spec: name -> (default, conv) ; flags have conv None"""
    out = {k: v[0] for k, v in spec.items()}
    i = 0
    while i < len(a):
        k = a[i]
        if k not in spec:
            sys.exit(f"unknown option {k}")
        if spec[k][1] is None:
            out[k] = True
        else:
            i += 1
            out[k] = spec[k][1](a[i])
        i += 1
    return out

num = lambda x: int(x, 0)

def text_like(r, n):
    """compressible pseudo-random data (a kernel-ish byte mix)"""
    words = [r.randbytes(r.randint(2, 12)) for _ in range(512)]
    out = bytearray()
    while len(out) < n:
        out += r.choice(words)
        if r.random() < 0.05:
            out += r.randbytes(r.randint(1, 64))
    return bytes(out[:n])

def lzma_alone(data, lc, lp, pb, dict_size=1 << 20):
    """.lzma stream with the real size in its header. liblzma always ends the
    stream with an end marker; OpenWrt's own lzma tool does not, so the real
    factory image covers the other decoder path (see test-compose.sh)."""
    filt = [{"id": lzma.FILTER_LZMA1, "lc": lc, "lp": lp, "pb": pb,
             "dict_size": dict_size}]
    s = bytearray(lzma.compress(data, format=lzma.FORMAT_ALONE, filters=filt))
    struct.pack_into("<Q", s, 5, len(data))
    return bytes(s)

def hdr2(payload, klen, rlen, tlen, version, load=LOAD, total=None):
    h = bytearray(HL)
    struct.pack_into("<4sII", h, 0, b"HDR2", HL, HL + len(payload) if total is None else total)
    h[0x10:0x10 + len(version)] = version.encode()
    struct.pack_into("<II", h, 0x50, klen, rlen)
    struct.pack_into("<I", h, 0x7C, load)
    struct.pack_into("<I", h, 0x9C, tlen)
    struct.pack_into("<I", h, 0x0C, jam(payload))
    return h

def factory(out, a):
    o = opts(a, {"--kernel-size": (0x80000, num), "--lclppb": ("1,2,2", str),
                 "--unknown-size": (False, None),
                 "--usize-delta": (0, num), "--random-kernel": (0, num),
                 "--gap-byte": (0, num), "--ubi-size": (0x180000, num),
                 "--no-ubi": (False, None), "--total": (None, num),
                 "--rootfs-len": (0, num), "--trailer-len": (0, num),
                 "--load-addr": (LOAD, num), "--bad-crc": (False, None),
                 "--version": ("OPENWRT-FIXTURE", str), "--bad-magic": (False, None), "--seed": (1, num)})
    r = random.Random(o["--seed"])
    if o["--random-kernel"]:
        kern = bytes([0x6d]) + struct.pack("<IQ", 1 << 20, 3 * o["--random-kernel"]) + \
            r.randbytes(o["--random-kernel"] - 13)
    else:
        lc, lp, pb = (int(x) for x in o["--lclppb"].split(","))
        kern = bytearray(lzma_alone(text_like(r, o["--kernel-size"]), lc, lp, pb))
        usize = struct.unpack_from("<Q", kern, 5)[0]
        if o["--unknown-size"]:
            struct.pack_into("<Q", kern, 5, 0xffffffffffffffff)
        elif o["--usize-delta"]:
            struct.pack_into("<Q", kern, 5, usize + o["--usize-delta"])
        kern = bytes(kern)
    payload = kern
    h = hdr2(payload, len(kern), o["--rootfs-len"], o["--trailer-len"],
             o["--version"], o["--load-addr"], o["--total"])
    if o["--bad-crc"]:
        h[0x0C] ^= 1
    if o["--bad-magic"]:
        h[0:4] = b"HDR3"
    img = bytes(h) + payload
    pad = max(0, UBI_OFF - len(img))
    ubi = b"" if o["--ubi-size"] == 0 else \
        (b"XXXX" if o["--no-ubi"] else b"UBI#") + r.randbytes(o["--ubi-size"] - 4)
    with open(out, "wb") as f:
        f.write(img + bytes([o["--gap-byte"]]) * pad + ubi)

def stock_image(a):
    o = opts(a, {"--kernel-len": (0x200000, num), "--rootfs-len": (0x600000, num),
                 "--bootram-size": (0x10000, num), "--trailer-byte": (None, num),
                 "--corrupt-trailer": (False, None), "--truncate-trailer": (0, num),
                 "--bad-crc": (False, None), "--load-addr": (LOAD, num),
                 "--exact": (False, None), "--seed": (7, num),
                 "--slot-size": (SLOT, num), "--slot-b": (0, num)})
    r = random.Random(o["--seed"])
    boot = text_like(r, o["--bootram-size"])
    if o["--slot-b"]:           # the bootram's "lui a0, slot B >> 16"
        boot = struct.pack("<I", 0x3c040000 | o["--slot-b"] >> 16) + boot[4:]
    trl = bytearray(lzma_alone(boot, 3, 0, 2, 1 << 16))   # props 0x5d like stock
    assert trl[0] == 0x5d
    if o["--trailer-byte"] is not None:
        trl[0] = o["--trailer-byte"]
    if o["--corrupt-trailer"]:
        trl[13] = 0x80          # first range-coder byte must be 0
    if o["--truncate-trailer"]:
        trl = trl[:-o["--truncate-trailer"]]
    trl = bytes(trl)
    payload = r.randbytes(o["--kernel-len"]) + r.randbytes(o["--rootfs-len"]) + trl
    h = hdr2(payload, o["--kernel-len"], o["--rootfs-len"], len(trl),
             "3FE49362FIXT01", o["--load-addr"])
    if o["--bad-crc"]:
        h[0x0C] ^= 1
    img = bytes(h) + payload
    if not o["--exact"]:
        img += b"\xff" * (o["--slot-size"] - len(img))
    return img, o["--kernel-len"]

def stock(out, a):
    img, _ = stock_image(a)
    with open(out, "wb") as f:
        f.write(img)

LAYOUT = [  # idx, size, name (stock G-2425G-A); rootfs size is computed
    (0, 0x40000, "bootloader"), (1, 0x40000, "romfile"), (2, SLOT, "linux"),
    (3, None, "rootfs"), (4, SLOT, "image1"), (5, 0xf00000, "image_oflt"),
    (6, 0x800000, "config"), (7, 0xc00000, "log"), (8, 0x600000, "extfs"),
    (9, 0x40000, "bosa"), (10, 0x40000, "flag"), (11, 0x40000, "flagback"),
    (12, 0x40000, "ri"), (13, 0x40000, "riback"), (14, 0x6e00000, "data"),
]

# issue #72: no image_oflt, 41.5 MiB slots; names for stock in slot A
LAYOUT_415M = [
    (0, 0x40000, "bootloader"), (1, 0x40000, "romfile"), (2, SLOT_415M, "linux"),
    (3, None, "rootfs"), (4, SLOT_415M, "image1"), (5, 0x800000, "config"),
    (6, 0xc00000, "log"), (7, 0x600000, "extfs"), (8, 0x40000, "bosa"),
    (9, 0x40000, "flag"), (10, 0x40000, "flagback"), (11, 0x40000, "ri"),
    (12, 0x40000, "riback"), (13, 0x6e00000, "data"),
]

def flag_block(w):
    rec = struct.pack("<6I", *w) + b"3FE49362FIXT01".ljust(16, b"\0") + \
        b"3FE49362FIXT00".ljust(16, b"\0") + b"\xff\xff\xff\xff" + \
        b"Bootbase-fixture".ljust(0x7c - 0x3c, b"\0")
    return rec + b"\xff" * (0x40000 - len(rec))

def ri_block():
    ri = bytearray(b"\xff" * 0x40000)
    ri[0:0x40] = b"\0" * 0x40
    ri[0x02:0x06] = b"FIXT"
    ri[0x30:0x38] = b"G-2425G-"
    return bytes(ri)

def devset_415m(d, o):
    """Issue #72. Only the partitions the tools open get a file: both
    slots, the nested rootfs, flag, flagback, ri and riback."""
    own = ["--slot-size", str(SLOT_415M), "--slot-b", o["--slot-b"]]
    slot_b, _ = stock_image(["--seed", "11"] + own)
    if o["--stock"]:
        s = open(o["--stock"], "rb").read()
        s += b"\xff" * (SLOT_415M - len(s))
    else:
        s, _ = stock_image(own)
    run_b = o["--running"] == "B"
    klen = struct.unpack_from("<I", slot_b if run_b else s, 0x50)[0]
    rsize = SLOT_415M - (HL + klen)
    names = {2: "image0", 3: "linux", 4: "rootfs"} if run_b else {}
    with open(os.path.join(d, "proc_mtd"), "w") as f:
        f.write("dev:    size   erasesize  name\n")
        for i, size, name in LAYOUT_415M:
            name = names.get(i, name)
            if name == "rootfs":
                size = rsize
            elif name in ("linux", "image0", "image1"):
                size = SLOT_415M
            f.write(f'mtd{i}: {size:08x} 00020000 "{name}"\n')
    def put(i, data):
        with open(os.path.join(d, f"mtd{i}"), "wb") as f:
            f.write(data)
    put(2, s)
    if run_b:
        put(3, slot_b)
        put(4, slot_b[SLOT_415M - rsize:])
    else:
        put(3, s[SLOT_415M - rsize:])
        put(4, slot_b)
    blk = flag_block((1, 1, 0, 1, 0, 1) if run_b else (0, 0, 1, 1, 0, 0))
    put(9, blk)
    put(10, blk)
    put(11, ri_block())
    put(12, ri_block())
    with open(os.path.join(d, "cpuinfo"), "w") as f:
        f.write("system type\t\t: EcoNet EN7528 SOC\nmachine\t\t\t: econet,en751221\n")

def devset(d, a):
    o = opts(a, {"--stock": (None, str), "--layout": (None, str),
                 "--running": ("A", str), "--slot-b": ("0x2a00000", str)})
    os.makedirs(d, exist_ok=True)
    if o["--layout"] == "415m":
        return devset_415m(d, o)
    if o["--layout"] is not None or o["--running"] != "A":
        sys.exit("devset: --layout takes 415m; --running B needs it")
    if o["--stock"]:
        s = open(o["--stock"], "rb").read()
        s += b"\xff" * (SLOT - len(s))
    else:
        s, _ = stock_image([])
    klen = struct.unpack_from("<I", s, 0x50)[0]
    rsize = SLOT - (HL + klen)
    with open(os.path.join(d, "proc_mtd"), "w") as f:
        f.write("dev:    size   erasesize  name\n")
        for i, size, name in LAYOUT:
            f.write(f'mtd{i}: {size if size else rsize:08x} 00020000 "{name}"\n')
    def put(i, data):
        with open(os.path.join(d, f"mtd{i}"), "wb") as f:
            f.write(data)
    put(2, s)
    put(3, s[SLOT - rsize:])
    put(4, b"\xff" * SLOT)
    blk = flag_block((0, 0, 1, 1, 0, 0))
    put(10, blk)
    put(11, blk)
    put(12, ri_block())
    with open(os.path.join(d, "cpuinfo"), "w") as f:
        f.write("system type\t\t: EcoNet EN7528 SOC\nmachine\t\t\t: econet,en751221\n")

if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    cmd, out, rest = sys.argv[1], sys.argv[2], sys.argv[3:]
    {"factory": factory, "stock": stock, "devset": devset}[cmd](out, rest)
