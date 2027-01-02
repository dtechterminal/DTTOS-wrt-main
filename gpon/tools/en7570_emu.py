#!/usr/bin/env python3
"""Does our driver set an EN7570 up and read it as the stock firmware does?

Runs the EN7570 functions of a stock phy.ko (MIPS: RH821GWV-DG, H660GM-A) in
the small MIPS interpreter of ux3320_emu.py (a program on the PC, no router and
no machine emulator) against a made-up chip and made-up calibrations, and
compares the receive registers and the readings with those of our driver
(packages/g2425g-optics-en7571/tests/test_en7571.c --en7570). The stock module
is read as data; neither it nor anything of it belongs in the repository.

  en7570_emu.py phy.ko test-en7571-rx [calibrations]     compare
  en7570_emu.py phy.ko --trace                           stock's transfers
"""
import os
import random
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ux3320_emu as emu  # noqa: E402

UNSET = 0xffffffff
PHYPRIV = 0x0d000000
CAL_BYTES = 0xe1
# what the receive side leaves behind: gain, LOS detector, photodiode bias
SAME = [0x014, 0x015, 0x016, *range(0x024, 0x028), *range(0x030, 0x033), *range(0x11c, 0x122)]


def f2b(x):
    try:
        return struct.unpack('<I', struct.pack('<f', x))[0]
    except OverflowError:
        return 0x7f800000


def b2f(b):
    return struct.unpack('<f', struct.pack('<I', b & UNSET))[0]


class EN7570:
    """A flat register file; a latch (0x159 bit 4) samples the chosen input."""

    def __init__(self, env):
        self.r = bytearray([0xa1]) * 0x400
        for a, v in ((0x170, 3), (0x15c, 1), (0x014, 0xa1), (0x015, 0xa1), (0x024, 0xa1), (0x025, 0xa1)):
            self.r[a] = v
        self.env, self.log = env, []

    def sample(self):
        e, mux = self.env, self.r[0x24] & 0x1e
        if self.r[0x25] & 0x4c == 0x4c:
            v = e['bg0v875']
        elif mux == 6:
            v = e['bg1v76']
        elif mux == 8:
            v = e['temp']
        elif mux == 2:
            if self.r[0x15] & 0x10:
                v = e['vref'] + (0 if self.r[0x15] & 0x40 else 20)
            else:
                f = (1, 4, 16, 64, 128, 256)[min(self.r[0x16] & 7, 5)]
                v = max(e['vref'] - e['light'] // f, 0)
        else:
            v = e['vcc'] if self.r[0x14] & 0x10 else 0
        struct.pack_into('<H', self.r, 0x154, v)

    def write(self, reg, data):
        self.log.append(('w', reg, bytes(data)))
        self.r[reg:reg + len(data)] = data
        if reg <= 0x159 < reg + len(data) and self.r[0x159] & 0x10:
            self.sample()

    def read(self, reg, n):
        self.log.append(('r', reg, n))
        return bytes(self.r[reg:reg + n])


class Stock:
    def __init__(self, ko, cal, env):
        mem = self.mem = emu.Memory()
        mem.add(emu.STACK_TOP - emu.STACK_SIZE, emu.STACK_SIZE)
        mem.add(emu.RET_MAGIC, 16)
        mem.add(emu.THREAD_INFO, 0x2000)
        mem.add(PHYPRIV, 0x1000)
        self.named, stubs = emu.load_module(ko, mem)
        self.chip = EN7570(env)
        self.cpu = emu.CPU(mem, stubs, self.hooks())
        mem.w32(self.named['gpPhyPriv'], PHYPRIV)
        # the H660GM-A's module keeps the bus address in a table of its own
        mem.w32(PHYPRIV + 344, PHYPRIV + 0x800)
        mem.write(PHYPRIV + 0x800 + 8, bytes([0x60, 0, 0x70, 0, 2]))
        mem.write(self.named['flash_matrix'], cal.ljust(400, b'\0'))

    def call(self, name, *args):
        return self.cpu.call(self.named[name], list(args))

    def f(self, name):
        return b2f(self.mem.r32(self.named[name]))

    def hooks(self):
        def wr64(c, v):
            c.r[3] = v >> 32 & UNSET
            return v & UNSET

        def d(c, i):
            return struct.unpack('<d', struct.pack('<II', c.arg(i), c.arg(i + 1)))[0]

        def rd(c, x):
            return wr64(c, struct.unpack('<Q', struct.pack('<d', x))[0])

        def s2(op):
            return lambda c: f2b(op(b2f(c.arg(0)), b2f(c.arg(1))))

        def d2(op):
            return lambda c: rd(c, op(d(c, 0), d(c, 2)))

        def cmp(c):
            a, b = b2f(c.arg(0)), b2f(c.arg(1))
            return (a > b) - (a < b)

        def div(a, b):
            return a / b if b else float('inf')

        # SIF_X_Read/Write(bus, clock, device, address bytes, register, buffer, length)
        def i2c(c):
            assert (c.arg(2), c.arg(3)) == (0x70, 2), 'another device'
            return c.arg(4), c.arg(5), c.arg(6)

        def i2c_read(c):
            reg, buf, n = i2c(c)
            c.m.write(buf, self.chip.read(reg, n))
            return 0

        def i2c_write(c):
            reg, buf, n = i2c(c)
            self.chip.write(reg, c.m.read(buf, n))
            return 0

        h = {
            'SIF_X_Read': i2c_read, 'SIF_X_Write': i2c_write,
            'SIF_X_Read_int': i2c_read, 'SIF_X_Write_int': i2c_write, 'printk': lambda c: 0,
            '__udelay': lambda c: 0, 'msleep': lambda c: 0, 'strrchr': lambda c: c.arg(0),
            '__floatsisf': lambda c: f2b(float(emu.s32(c.arg(0)))),
            '__floatunsisf': lambda c: f2b(float(c.arg(0))),
            '__floatsidf': lambda c: rd(c, float(emu.s32(c.arg(0)))),
            '__fixsfsi': lambda c: int(b2f(c.arg(0))), '__fixunssfsi': lambda c: int(b2f(c.arg(0))),
            '__fixdfsi': lambda c: int(d(c, 0)), '__fixunsdfsi': lambda c: int(d(c, 0)),
            '__extendsfdf2': lambda c: rd(c, b2f(c.arg(0))), '__truncdfsf2': lambda c: f2b(d(c, 0)),
            '__addsf3': s2(lambda a, b: a + b), '__subsf3': s2(lambda a, b: a - b),
            '__mulsf3': s2(lambda a, b: a * b), '__divsf3': s2(div),
            '__adddf3': d2(lambda a, b: a + b), '__subdf3': d2(lambda a, b: a - b),
            '__muldf3': d2(lambda a, b: a * b), '__divdf3': d2(div),
        }
        for n in ('eq', 'ne', 'lt', 'le', 'gt', 'ge'):
            h['__%ssf2' % n] = cmp
        return h


def environment(rnd):
    """ADC codes: a line of 2.6 to 5.5 mV a code through zero, give or take."""
    step = rnd.uniform(2.6, 5.5)
    vref = rnd.randrange(250, 400)
    return dict(bg1v76=round(1760 / step), bg0v875=round(875 / step), temp=round(rnd.uniform(1260, 1500) / step),
                vcc=round(rnd.uniform(1600, 1700) / step), vref=vref, light=rnd.choice([0, 30, 300, 3000, rnd.randrange(60000)]))


def calibration(rnd):
    """Numbers a unit can have, and for some words "not set"."""
    w = [UNSET] * 57
    maybe = lambda v: rnd.choice([v, v, UNSET])  # noqa: E731
    w[0x10 // 4], w[0x14 // 4] = maybe(rnd.randrange(3, 15)), maybe(rnd.randrange(3, 15))
    w[0x18 // 4] = maybe(rnd.randrange(3200, 4200))
    w[0x20 // 4], w[0x24 // 4] = maybe(rnd.randrange(0x80)), maybe(rnd.randrange(0x80))
    kind = rnd.randrange(3)
    if kind == 0:       # four points, V x10
        p = [rnd.randrange(290, 305)]
        for _ in range(3):
            p.append(p[-1] + rnd.randrange(45, 75))
        w[0x30 // 4], w[0x34 // 4] = p[0] << 16 | p[1], p[2] << 16 | p[3]
    elif kind == 1:     # one slope: V/code x1000, V x100 at code 0
        w[0x30 // 4], w[0x34 // 4] = maybe(rnd.randrange(80, 110)), maybe(rnd.randrange(2900, 3100))
    r = sorted(rnd.sample(range(100, 60000), 3))
    p = sorted(rnd.sample(range(1, 60000), 3))
    for off, i in ((0x50, 2), (0x54, 1), (0x58, 0)):
        w[off // 4] = p[i] << 16 | r[i]
    w[0x5c // 4] = rnd.choice([UNSET, 0, 1])
    w[0x80 // 4] = rnd.choice([UNSET, 0xffff0000 | rnd.randrange(4900, 5000), rnd.randrange(3250, 3300) << 16 | rnd.randrange(4900, 5000)])
    w[0x84 // 4] = rnd.choice([UNSET, rnd.randrange(150) << 16 | rnd.randrange(12)])
    w[0x94 // 4] = 0x07050700
    return struct.pack('<57I', *w)[:CAL_BYTES]


def parabola(cal, rssi):
    """The three points' curve without rounding, in 0.1 uW."""
    w = struct.unpack_from('<4I', cal, 0x50)
    (r0, p0), (r1, p1), (r2, p2) = ((x & 0xffff, x >> 16) for x in w[:3])
    return (p0 * (rssi - r1) * (rssi - r2) / ((r0 - r1) * (r0 - r2)) + p1 * (rssi - r0) * (rssi - r2) / ((r1 - r0) * (r1 - r2))
            + p2 * (rssi - r0) * (rssi - r1) / ((r2 - r0) * (r2 - r1))) / 10


RECEIVE = ('mt7570_ADC_calibration', 'mt7570_RSSI_calibration', 'mt7570_RSSI_gain_init',
           'mt7570_LOS_level_set', 'mt7570_APD_initialization')


def stock(ko, cal, env):
    s = Stock(ko, cal, env)
    for f in RECEIVE:
        s.call(f)
    s.call('mt7570_temperature_get')
    s.call('mt7570_APD_control')
    return s


def main():
    ko, tool = sys.argv[1:3]
    n = int(sys.argv[3]) if len(sys.argv) > 3 else 40
    rnd, bad, off_by_one, refused, wrapped = random.Random(7), 0, 0, 0, 0
    if tool == '--trace':
        s = Stock(ko, calibration(rnd), environment(rnd))
        for f in RECEIVE + ('mt7570_temperature_get', 'mt7570_APD_control', 'mt7570_RxPower_get_8472', 'mt7570_supply_voltage_get_8472'):
            s.chip.log = []
            s.call(f)
            print(f)
            for op, reg, x in s.chip.log:
                print('  %s %03x %s' % (op, reg, x.hex() if op == 'w' else x))
        print('externals not modelled: %s' % sorted(s.cpu.unknown_stubs))
        return 0
    for i in range(n):
        cal, env = calibration(rnd), environment(rnd)
        s = stock(ko, cal, env)
        regs = bytes(s.chip.r)
        theirs = dict(temp=s.f('IC_temperature') * 1000, mv=s.f('APD_voltage') * 1000,
                      rx=(s.call('mt7570_RxPower_get_8472') & 0xffff) * 100,
                      vcc=(s.call('mt7570_supply_voltage_get_8472') & 0xffff) * 100)
        with tempfile.NamedTemporaryFile() as f:
            f.write(cal)
            f.flush()
            p = subprocess.run([tool, '--en7570', f.name] + [str(env[k]) for k in
                               ('bg1v76', 'bg0v875', 'temp', 'vcc', 'vref', 'light')], capture_output=True, text=True)
        out = p.stdout.split()
        if p.returncode:
            # our upper end is the last point stock's own maths knows (code 0xc0)
            refused += 1
            if 0x08 <= regs[0x30] < 0xc0:
                bad += 1
                print('calibration %d: our driver refused it (%s), stock %.0f mV, code %#x' % (i, p.stdout.strip(), theirs['mv'], regs[0x30]))
            continue
        ours, (temp, mv, rx, vcc) = bytes.fromhex(out[0]), map(int, out[1:])
        # stock's 16-bit reading starts again at 0 above 6.5535 mW, ours stays at the top
        if rx == 6553500 and cal[0x5c] & 0xf == 1:
            exact = parabola(cal, s.mem.r32(s.named['global_RSSI_current']))
            if exact > 65535 and abs(exact % 65536 - theirs['rx'] / 100) < 3 + exact / 10000:  # its floats are short
                wrapped, theirs['rx'] = wrapped + 1, rx
        diff = ['%03x: stock %02x ours %02x' % (r, regs[r], ours[r]) for r in SAME
                if regs[r] != ours[r] and not (r == 0x30 and abs(regs[r] - ours[r]) == 1)]
        off_by_one += regs[0x30] != ours[0x30]
        for name, a, b, lim in (('temperature', theirs['temp'], temp, 20), ('APD mV', theirs['mv'], mv, 20),
                                ('supply', theirs['vcc'], vcc, 300),
                                ('received nW', theirs['rx'], min(rx, 6553500), 200 + theirs['rx'] / 500)):
            if abs(a - b) > lim:
                diff.append('%s: stock %.0f ours %d' % (name, a, b))
        if diff:
            bad += 1
            print('calibration %d: %s' % (i, '; '.join(diff[:8])))
    print('%d calibrations, %d differ; photodiode code one step off in %d; %d refused above the last known point; '
          'stock\'s light reading wrapped in %d' % (n, bad, off_by_one, refused, wrapped))
    return bad != 0


if __name__ == '__main__':
    sys.exit(main())
