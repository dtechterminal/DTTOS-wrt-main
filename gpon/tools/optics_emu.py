#!/usr/bin/env python3
"""Does bosa-rx.ko set an optics chip up as Nokia's own driver does?

Runs the start-up code of a stock bosa_gn25l98.ko, bosa_gn28l95.ko,
bosa_m02180.ko or bosa_m02181c.ko in the small MIPS interpreter of
ux3320_emu.py (a program on the PC, no router and no machine emulator), against
a made-up chip and made-up calibration records, and
compares what it leaves in the chip with what our driver leaves there
(packages/g2425g-gpon/tests/test_optics.c --image). The stock module is read
as data; neither it nor anything of it belongs in the repository.

  optics_emu.py gn25l98 bosa_gn25l98.ko test-optics [records]
  optics_emu.py m02180 bosa_m02180.ko test-optics
  optics_emu.py m02181c bosa_m02181c.ko test-optics

The MACOM chips have no record: what counts there is that neither driver writes
a setting. Their access code is taken from the stock module's own writes, given
to our driver as its option, and never printed.
"""
import os
import random
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ux3320_emu as emu  # noqa: E402

# per chip: record length, bytes under the checksum, its place; the registers of
# bank 2 we write like stock (key and power target are ours: 0)
CHIPS = {
    'gn25l98': dict(rec=(128, 126, 126), key=0x98, apc=0xa8,
                    same=[*range(0x99, 0x9e), 0xbb, 0xbc, 0xc7, *range(0xd2, 0xe8)]),
    'gn28l95': dict(rec=(394, 254, 392), key=0x88, apc=0x95,
                    same=[*range(0xad, 0xb3), 0xab, 0xac, *range(0xd2, 0xe8)]),
}


def crc16(d):
    c = 0xffff
    for b in d:
        c ^= b
        for _ in range(8):
            c = (c >> 1) ^ 0xa001 if c & 1 else c >> 1
    return c


def record(chip, rnd):
    """A record with numbers an APD can have and noise everywhere else."""
    size, over, at = CHIPS[chip]['rec']
    r = bytearray(rnd.randrange(256) for _ in range(size))
    struct.pack_into('<H', r, 0, 0x55aa)
    struct.pack_into('<H', r, 29, rnd.randrange(3000, 5500))
    struct.pack_into('<ii', r, 31, rnd.randrange(0, 12), rnd.randrange(0, 12))
    r[52] = rnd.choice([0, 0x10, 0x11, 0x11])
    r[56] = rnd.choice([0, rnd.randrange(1, 256)])
    struct.pack_into('<HH', r, 116, rnd.choice([22000, 24000]), rnd.choice([390, 430]))
    struct.pack_into('<HH', r, 120, rnd.randrange(1000, 5000), rnd.choice([0, 200, 300, 500, 501]))
    struct.pack_into('<H', r, at, crc16(r[:over]))
    return bytes(r)


class Chip(emu.UX3320Model):
    def read(self, reg):
        v = super().read(reg)
        return v | 2 if self.bank == 2 and reg & 0xff == 0xc0 else v


def stock(ko, rec):
    mem = emu.Memory()
    mem.add(emu.STACK_TOP - emu.STACK_SIZE, emu.STACK_SIZE)
    mem.add(emu.RET_MAGIC, 16)
    mem.add(emu.THREAD_INFO, 0x2000)
    named, stubs = emu.load_module(ko, mem)
    chip = Chip(b'')
    log = []
    hooks = emu.make_hooks(chip, rec, log)

    def i2c_writes(c):
        chip.write(c.arg(1), c.arg(2))
        return 0

    def i2c_reads(c):
        c.m.w8(c.arg(2), chip.read(c.arg(1)))
        return 0

    # the GN28L95's driver takes the record from a file only
    def vfs_stat(c):
        c.m.w16(c.arg(1) + 12, 0x8000)
        return 0

    def vfs_read(c):
        c.m.write(c.arg(1), rec[:c.arg(2)])
        return c.arg(2)

    if 'i2c_writes' in stubs.values():
        hooks.update(vfs_stat=vfs_stat, vfs_read=vfs_read, filp_open=lambda c: emu.STACK_TOP - emu.STACK_SIZE)
    hooks.update(i2c_writes=i2c_writes, i2c_reads=i2c_reads, msleep=lambda c: 0,
                 nand_read_skip_bad_by_name=hooks['nand_read_skip_bad'])
    cpu = emu.CPU(mem, stubs, hooks)
    cpu.call(named['bosa_chip_init'], [])
    return chip, cpu, log


HEAP = 0x0c000000
CODE = range(0x7b, 0x7f)


def macom_run(ko, at, func, args=(), id_reg=0):
    """One function of a stock MACOM driver; the chip's writes, the result."""
    mem = emu.Memory()
    mem.add(emu.STACK_TOP - emu.STACK_SIZE, emu.STACK_SIZE)
    mem.add(emu.RET_MAGIC, 16)
    mem.add(emu.THREAD_INFO, 0x2000)
    mem.add(HEAP, 0x1000)
    named, stubs = emu.load_module(ko, mem)
    mem.add(emu.STUB_BASE, 0x2000)      # kernel variables it reads
    chip, where = emu.UX3320Model(b''), [at]

    def write(addr, reg, val):
        if addr != where[0]:
            return -6
        chip.write(reg, val)
        if chip.bank in (2, 0x80) and reg == 0xc0:      # the chip moves
            where[0] = (val & 0x3f) << 1 | 1
        return 0

    def read(c, addr, reg, buf, n):
        if addr != where[0]:
            return -6
        for i in range(n):
            named_ = chip.bank == 0x82 and reg + i == 0xa9
            c.m.w8(buf + i, id_reg if named_ else chip.read(reg + i))
        return 0

    def i2c_transfer(c):
        msgs, n = c.arg(1), c.arg(2)
        addr, buf = c.m.r16(msgs), c.m.r32(msgs + 8)
        if n == 1:
            bad = write(addr, c.m.r8(buf), c.m.r8(buf + 1))
        else:
            bad = read(c, addr, c.m.r8(buf), c.m.r32(msgs + 20), c.m.r16(msgs + 16))
        return bad or n

    hooks = emu.make_hooks(chip, b'', [])
    hooks.update(
        i2c_transfer=i2c_transfer, msleep=lambda c: 0, kmem_cache_alloc=lambda c: HEAP,
        i2c_writes=lambda c: write(c.m.r32(c.arg(0) + 12), c.arg(1), c.m.r8(c.arg(2))),
        i2c_reads=lambda c: read(c, c.m.r32(c.arg(0) + 12), c.arg(1), c.arg(2), c.arg(3)))
    ret = emu.CPU(mem, stubs, hooks).call(named[func], list(args))
    return chip.writes, where[0], ret


def macom(name, ko, tool):
    def show(writes):
        return ', '.join('%02x:%02x=%s' % (b, r, '(code)' if r in CODE else '%02x' % v) for b, r, v in writes) or 'nothing'

    code, bad = None, 0
    for at in (0x51, 0x4f):
        writes, to, _ = macom_run(ko, at, 'init_module')
        print('stock starts at %#x, ends at %#x, writes %s' % (at, to, show(writes)))
        code = bytes(v for b, r, v in writes if r in CODE) or code
        bad += any(r >= 0x80 and (b, r) != (2, 0xc0) for b, r, v in writes)
    if name == 'm02181c':
        writes, _, _ = macom_run(ko, 0x51, 'device_identify', [0x51])
        print('stock asks for the name with %s' % show(writes))
        code = bytes(v for b, r, v in writes if r in CODE)
        names = {i: macom_run(ko, 0x51, 'device_identify', [0x51], i << 4)[2] for i in range(16)}
        print('stock names: M02181C %s, M02180 %s' % (
            [i for i in names if names[i] == 1], [i for i in names if names[i] == 2]))
        bad += names != {i: {1: 1, 8: 2, 9: 2}.get(i, 0) for i in range(16)}
    for at in ('0x51', '0x4f'):
        p = subprocess.run([tool, '--writes', name, at, code.hex()], capture_output=True, text=True)
        ours = [tuple(int(x, 16) for x in line.split()) for line in p.stdout.splitlines()]
        print('ours at %s, a locked chip: %s' % (at, show([w for w in ours if w[1] != 0x7f])))
        bad += p.returncode != 0 or bytes(v for b, r, v in ours if r in CODE) != code
        bad += any(r not in CODE and r != 0x7f and (r, v) != (0x6e, 0x40) for b, r, v in ours)
    print('%s: %s' % (name, 'DIFFERENT' if bad else 'neither driver writes a setting'))
    return bad != 0


def main():
    name, ko, tool = sys.argv[1:4]
    if name.startswith('m0'):
        return macom(name, ko, tool)
    n = int(sys.argv[4]) if len(sys.argv) > 4 else 40
    spec, rnd, bad = CHIPS[name], random.Random(7), 0
    for i in range(n):
        rec = record(name, rnd)
        chip, cpu, log = stock(ko, rec)
        if not i:
            print('stock: %d writes, externals not modelled: %s' % (len(chip.writes), sorted(cpu.unknown_stubs)))
            print('stock says: %s' % [x for x in log if x][:6])
            print('stock: key %#x, power target %#x, 0x6e %#x' % (
                chip.bankbuf(2)[spec['key'] - 0x80], chip.bankbuf(2)[spec['apc'] - 0x80], chip.lower[0x6e]))
        with tempfile.NamedTemporaryFile() as f:
            f.write(rec)
            f.flush()
            p = subprocess.run([tool, '--image', name, f.name], capture_output=True, text=True)
        if p.returncode:
            print('record %d: our driver refused it (%d)' % (i, p.returncode))
            bad += 1
            continue
        b2, b6 = map(bytes.fromhex, p.stdout.split())
        diff = ['%02x: stock %02x ours %02x' % (r, chip.bankbuf(2)[r - 0x80], b2[r - 0x80])
                for r in spec['same'] if chip.bankbuf(2)[r - 0x80] != b2[r - 0x80]]
        diff += ['APD %02x: stock %02x ours %02x' % (r, chip.bankbuf(6)[r - 0x80], b6[r - 0x80])
                 for r in range(0xc0, 0x100) if chip.bankbuf(6)[r - 0x80] != b6[r - 0x80]]
        if diff:
            bad += 1
            print('record %d: %s' % (i, '; '.join(diff[:8])))
    print('%s: %d records, %d differ' % (name, n, bad))
    return bad != 0


if __name__ == '__main__':
    sys.exit(main())
