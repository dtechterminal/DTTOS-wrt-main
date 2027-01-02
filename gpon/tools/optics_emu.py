#!/usr/bin/env python3
"""Does bosa-rx.ko set a GN25L98 or GN28L95 up as Nokia's own driver does?

Runs the start-up code of a stock bosa_gn25l98.ko or bosa_gn28l95.ko in the
small MIPS interpreter of ux3320_emu.py (a program on the PC, no router and no
machine emulator), against a made-up chip and made-up calibration records, and
compares what it leaves in the chip with what our driver leaves there
(packages/g2425g-gpon/tests/test_optics.c --image). The stock module is read
as data; neither it nor anything of it belongs in the repository.

  optics_emu.py gn25l98 bosa_gn25l98.ko test-optics [records]
  optics_emu.py gn25l98-tx bosa_gn25l98.ko test-gn25l98 [records]

The second compares the GN25L98's transmit part, which is in no image
(packages/g2425g-gpon-onu/tests/test_gn25l98.c): every register of every bank.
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


# not compared: the lower page's readings, flags, timers and password, which our
# transmit part leaves alone, and two state registers of bank 2 (0xc0, 0xd1) that
# both write and only one of the two made-up chips takes
TX_SKIP = {(-1, r) for r in range(0x60, 0x80)} | {(2, 0x40), (2, 0x51)}


def tx_image(tool, path, chip):
    p = subprocess.run([tool, '--image', path], capture_output=True, text=True)
    if p.returncode:
        return ['our driver refused it (%d)' % p.returncode]
    pages = [bytes.fromhex(x) for x in p.stdout.split()]
    diff = []
    for bank in range(-1, 7):
        ours = pages[bank + 1]
        theirs = bytes(chip.lower[:128]) if bank < 0 else bytes(chip.bankbuf(bank))
        diff += ['bank %d %02x: stock %02x ours %02x' % (bank, r + (bank >= 0) * 128, theirs[r], ours[r])
                 for r in range(128) if theirs[r] != ours[r] and (bank, r) not in TX_SKIP]
    return diff


def main():
    name, ko, tool = sys.argv[1:4]
    tx = name.endswith('-tx')
    name = name.removesuffix('-tx')
    n = int(sys.argv[4]) if len(sys.argv) > 4 else 40
    spec, rnd, bad = CHIPS[name], random.Random(7), 0
    for i in range(n):
        rec = record(name, rnd)
        if tx:
            # numbers our transmit part takes: see gn25_make_image()
            r = bytearray(rec)
            r[27], r[28], r[53] = rnd.randrange(1, 255), rnd.randrange(16), rnd.randrange(-32, 32) & 0xff
            struct.pack_into('<H', r, 54, rnd.randrange(0xab, 0x2ad))
            r[41] |= 1
            r[42] &= 0x7f
            struct.pack_into('<H', r, 126, crc16(r[:126]))
            rec = bytes(r)
        chip, cpu, log = stock(ko, rec)
        if not i:
            print('stock: %d writes, externals not modelled: %s' % (len(chip.writes), sorted(cpu.unknown_stubs)))
            print('stock says: %s' % [x for x in log if x][:6])
            print('stock: key %#x, power target %#x, 0x6e %#x' % (
                chip.bankbuf(2)[spec['key'] - 0x80], chip.bankbuf(2)[spec['apc'] - 0x80], chip.lower[0x6e]))
        with tempfile.NamedTemporaryFile() as f:
            f.write(rec)
            f.flush()
            if tx:
                diff = tx_image(tool, f.name, chip)
                if diff:
                    bad += 1
                    print('record %d: %d: %s' % (i, len(diff), '; '.join(diff[:12])))
                continue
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
