#!/usr/bin/env python3
"""Recover OpenWrt's ramoops (pstore) region from RAM after the G-2425G fell
back to stock.

The test DTS puts ramoops in uncached RAM at 0x0ff00000 (1 MiB). That is
above stock's System RAM and stock never writes it, so the console log of
the OpenWrt boot that just died is still there, including everything the
write-back cache would otherwise have lost on the watchdog reset.

Stock's /dev/mem read() stops at the end of System RAM, so a small static
helper (tools/test/memdump, mmap based, read-only) is uploaded to /tmp.

usage: owrt-ramoops.py <out-dir>
       writes <out-dir>/ramoops.bin and <out-dir>/ramoops-console.txt
env:   NOKIA_HOST (default 192.168.1.254), NOKIA_USER, NOKIA_PASS
"""
import os, struct, sys
from nokia import connect

BASE, SIZE = 0x0ff00000, 0x100000
SIG = 0x43474244  # "DBGC", struct persistent_ram_buffer
HERE = os.path.dirname(os.path.abspath(__file__))

def run(t, cmd, data=None):
    ch = t.open_session()
    ch.exec_command(cmd)
    if data is not None:
        ch.sendall(data)
        ch.shutdown_write()
    out = ch.makefile("rb").read()
    ch.recv_exit_status()
    return out

def zones(img):
    """Yield (offset, payload) for every persistent_ram_buffer found."""
    for off in range(0, len(img) - 12, 4096):
        sig, start, size = struct.unpack_from("<III", img, off)
        if sig != SIG:
            continue
        nxt = off + 4096
        while nxt < len(img) and struct.unpack_from("<I", img, nxt)[0] != SIG:
            nxt += 4096
        cap = nxt - off - 12
        data = img[off + 12:off + 12 + cap]
        if size > cap or start > cap:
            continue
        # A full ring has size == cap; oldest byte is at start.
        yield off, (data[start:size] + data[:start]) if size == cap else data[:size]

def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    t = connect()
    # stock dropbear has no sftp subsystem: stream the helper through cat
    run(t, "cat > /tmp/memdump && chmod 755 /tmp/memdump",
        open(os.path.join(HERE, "memdump"), "rb").read())
    img = run(t, f"/tmp/memdump {BASE:#x} {SIZE:#x}")
    t.close()
    if len(img) != SIZE:
        raise SystemExit(f"short read: {len(img)} bytes")
    open(os.path.join(out, "ramoops.bin"), "wb").write(img)
    best = None
    for off, payload in zones(img):
        print(f"zone +{off:#07x}: {len(payload)} bytes")
        if best is None or len(payload) > len(best):
            best = payload
    if not best:
        raise SystemExit("no ramoops zone with data (region not initialised?)")
    path = os.path.join(out, "ramoops-console.txt")
    open(path, "wb").write(best)
    print(f"largest zone -> {path}")

if __name__ == "__main__":
    main()
