#!/usr/bin/env python3
"""Recover an OpenWrt kernel log from RAM after the G-2425G fell back to stock.

A watchdog/panic reset keeps DRAM contents. The stock firmware exposes
/dev/mem, so the printk ring of the OpenWrt kernel that just ran can be read
back as long as stock has not reused those pages (they sit far above stock's
kernel image). Read-only: only reads /dev/mem and writes to /tmp on the box.

usage: owrt-ramlog.py <System.map of the image that ran> <out.txt>
env:   NOKIA_HOST (default 192.168.1.254), NOKIA_USER, NOKIA_PASS
"""
import os, struct, sys
from nokia import connect

PAGE = 4096
INFO_SZ, DESC_SZ = 88, 12  # struct printk_info / prb_desc on 32-bit, 6.18

def syms(path):
    s = {}
    for line in open(path):
        a, _, n = line.split()
        s[n] = int(a, 16)
    return s

def read_phys(t, phys, size):
    first = phys // PAGE
    count = (phys + size - first * PAGE + PAGE - 1) // PAGE
    ch = t.open_session()
    ch.exec_command(f"dd if=/dev/mem bs={PAGE} skip={first} count={count} 2>/dev/null")
    data = ch.makefile("rb").read()
    off = phys - first * PAGE
    if len(data) < off + size:
        raise SystemExit(f"short read at 0x{phys:x}: {len(data)} bytes")
    return data[off:off + size]

def main():
    s = syms(sys.argv[1])
    kseg0 = lambda v: v - 0x80000000
    nr = 4096       # 2^(LOG_BUF_SHIFT 17 - PRB_AVGBITS 5)
    lb_size = 1 << 17
    t = connect()
    infos = read_phys(t, kseg0(s["_printk_rb_static_infos"]), nr * INFO_SZ)
    descs = read_phys(t, kseg0(s["_printk_rb_static_descs"]), nr * DESC_SZ)
    logbuf = read_phys(t, kseg0(s["__log_buf"]), lb_size)
    jiff = struct.unpack("<Q", read_phys(t, kseg0(s["jiffies_64"]), 8))[0]
    t.close()
    recs = []
    for i in range(nr):
        seq, ts, tl = struct.unpack_from("<QQH", infos, i * INFO_SZ)
        _, beg, _ = struct.unpack_from("<III", descs, i * DESC_SZ)
        if not tl or tl > 1024 or (seq & (nr - 1)) != i:
            continue
        o = beg % lb_size
        txt = logbuf[o + 4:o + 4 + tl].decode(errors="replace")
        recs.append((seq, ts, txt))
    recs.sort()
    with open(sys.argv[2], "w") as f:
        for seq, ts, txt in recs:
            f.write("[%10.6f] %s\n" % (ts / 1e9, txt))
        # jiffies is hot in the write-back cache: a lower bound only.
        f.write("# jiffies_64 in RAM: 0x%x (>= %.2f s uptime, HZ=100)\n"
                % (jiff, ((jiff - 0xffff8ad0) & 0xffffffff) / 100))
    print(f"{len(recs)} records -> {sys.argv[2]}")
    for seq, ts, txt in recs[-15:]:
        print("[%10.6f] %s" % (ts / 1e9, txt))

if __name__ == "__main__":
    main()
