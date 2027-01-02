# Optics chips: what our routers can have, and what our drivers do with them

The chip between the fibre port and the SoC drives the laser, amplifies what
comes in and measures the light. This note says which chips there are, where
each fact comes from, and what has been proven. No value of a real unit is in
it, in the code or in the tests.

Words used: *read* = read in a stock driver's disassembly. *Run* = the stock
driver's own start-up code run on a PC in the small interpreter of
`gpon/tools/ux3320_emu.py` against a made-up chip. *Open* = from an open driver.
*Real unit* = seen on a router. **A driver that has not met its chip is called
untested, here and in the status.**

## Per router

| Router | Chips its stock firmware knows | What we have |
|---|---|---|
| Nokia G-2425G | Drivers for gn25l98, gn28l95/96/97/98, hlc10p6, m02180, m02181c, ux3320, ux3361 lie in one folder for many Nokia models (file list in g2425g-openwrt issue 224 and older images). Its start script takes only UX3320 and GN25L98 (2020/22), and GN28L96 too (February 2025) | UX3320: works. Others: this note |
| RH821GWV-DG | EN7570, EN7571; the unit has an EN7571 | works (`en7570.md`) |
| H660GM-A | EN7570, EN7571; the board has an EN7571 | the chip's driver; the fibre packages are not in its image |
| MT41P | EN7570, EN7571; the board has an EN7571 | the chip's driver; its PON PHY has received nothing yet |
| JCOW407/414 | EN7571 in its stock log (notes of another project) | the chip's driver; no router image yet |

### Which of them a G-2425G can have

Speeds from the makers' own product pages and selection guide (January 2027). The
G-2425G's SoC receives 2.5G and sends 1.25G.

| Chip | Maker | Receives / sends | On a G-2425G |
|---|---|---|---|
| UX3320 | Xiamen UX | GPON | yes, most units |
| GN25L98 | Semtech | up to 3.1G / 3.1G, for GPON | yes, one unit seen (issue 224) |
| M02180, M02181C | Mindspeed | GPON | maybe: the unit in issue 224 has a start script for Mindspeed chips |
| GN28L95, GN28L97 | Semtech | 10G / 2.5G | not to be expected |
| GN28L96, GN28L98 | Semtech | 10G / 10G | not to be expected |
| UX3361 | Xiamen UX | 10G / 2.5G (press reports, no data sheet) | not to be expected |
| HLC10P6 | HiLight | 10G / 10G | not to be expected |

## bosa-rx: one receive-only driver for the chips that are not a UX3320

`g2425g-gpon load` loads `ux3320.ko` first, as always. Only when that finds no
UX3320 is it taken out and `bosa-rx.ko` loaded for the same device-tree node.
On a UX3320 unit nothing is different (the traces in
`packages/g2425g-gpon/tests/expected` from before are unchanged).

- `bosa-rx-core.c`: reads the registers in which the chips have their names, sets
  the chip's "soft TX disable", reads light level, temperature and supply
  (SFF-8472 places, the same in all of them), reads and checks the factory
  record, and offers the chip to the PON PHY and monitor.
- One small part per chip family (`bosa-rx-semtech.c`): a `struct bosa_rx_chip`
  with its name, its level (`none`: only named, `readings`, `receive`), the
  record's length and checksum place, and for `receive` three functions:
  `write_ok()` (the complete list of what may be written), `setup()`, `safe()`.

A new chip is a new part, or a new register map in an existing one, its name in
`bosa_rx_identify()`, a made-up chip in `tests/test_optics.c`, and a section here.

### Why it can't switch the laser on

1. The board's transmit-disable line (GPIO21) is driven high by the device tree
   and checked before anything is loaded.
2. The chip's own soft TX disable is set first and read back. It is put back if
   it ever reads off, and the monitor stops if it does not hold.
3. Registers that set a laser current are only ever written with 0. The bias and
   modulation tables are filled with 0 and read back, so the calibration record
   can hold anything.
4. The chip's startup key is taken away, which puts it in its safe mode. Only the
   option `startup_key=1` gives it back, after 1 to 3.
5. Bias over 1 mA or more than 50 uW of light after the set-up: everything is
   taken back and the driver does not start.
6. A chip that says it has its own EEPROM gets only the soft TX disable: it could
   keep what we write.

`test_optics.c` tries every chip after a power cut and after a stock firmware,
with each single transfer failing, and with 20,000 records of noise each. It has
its own list of forbidden writes, apart from the driver's.

The fibre service then shows the phase `rx-only` with the chip's name. The
transmit-capable drivers refuse to load.

## GN25L98 (Semtech)

- I2C 0x51, page register 0x7f. Bank 2 settings, 4 modulation table, 5 bias
  table, 6 (from 0xc0) APD voltage table. *Read, open.*
- Recognised by the high half of bank 2 register 0xd1: 0xc. *Open, one source
  only (OpenONU).* Stock writes 0xb0 over that register, so after a restart without
  a power cut 0xb0 with the key in 0x98 counts too. If the ID is another one, the
  name `bosa_gn25l98` in the `bosa` partition counts (issue 224 reports it there),
  then the option `chip=gn25l98`.
- Startup key 0x6a in bank 2 register 0x98. *Read, open.*
- Stock waits for bit 1 of bank 2 register 0xc0. Bit 0 says there is an EEPROM.
- Record: 128 bytes at the start of `bosa`, first word 0x55aa, CRC-16/MODBUS over
  126 bytes, stored in the last two.
- The receive values we write are those stock writes. *Run* with 40 made-up
  records, with the 2022 and the 2025 stock driver: no difference in the APD
  table, loss-of-signal and measurement registers.

Not known until a unit has run it: whether the ID is right, whether the receiver
works in the safe mode (else `startup_key=1`), which way round the loss-of-signal
pin goes into the PHY, what about two dozen other settings of stock do. Those are
left alone, and the status line `differs` names the ones the unit has other than
stock.

### Transmit: written, in no image

`packages/g2425g-gpon-onu/src/gn25l98-onu.c` is the chip's part for `gpon-onu.ko`.
It is built only with `G2425G_GN25L98_TX=m`, which nothing of ours sets
(`ci/ssot.d/hw-fibre.tsv` checks that, and `ci/build.sh` refuses an image with the
module).
It stays out until `bosa-rx` has worked on a real unit.

- It sets the chip up as stock does. *Run* with 40 made-up records, 2022 and 2025
  stock driver: every register of every bank the same. Left alone, unlike stock:
  the lower page from 0x60 on (readings, flags, two timers, password).
- Bias and modulation by temperature are stock's constants, the same on every
  unit. The unit's own record gives the power target (0xa8), its range (0xa5), a
  6-bit trim (0xb0), the APD table and the measurement scales.
- The record is checked before the first write: head, checksum, and the ranges of
  everything that decides over the laser. The ranges are ours. If one is wrong or
  the record is missing, the laser stays off. Stock goes on with what it has.
- Everything is written with soft TX disable on and without the startup key, read
  back, then started and looked at: current or light now means no.
- Before each release the tables and settings are read again.
- While released: once a second current, light and temperature against stock's own
  alarm limits (100 mA, 3.2 mW, 90 degrees). Over one: off until the driver is
  loaded again, and `gpon-onu` halts. The checks against light outside our time
  slots are `gpon-onu`'s, the same for every chip.

Not known: whether bit 5 of bank 2 register 0xa2 has to be set for light. The open
driver sets it to transmit; stock never does, and we follow stock. That driver also
adds two record fields (75, 77) to the tables; neither Nokia driver we read does.
Whether the alarm limits are where the chip looks for them is stock's claim. The
time the laser takes to switch on and off in a burst has never been measured.

## GN28L95 (Semtech)

The same pages and the same fields; the settings are at other places, the key is
in 0x88, and the loss-of-signal level is taken from the record unchanged. Name:
bank 0xff registers 0x80, 0x85, 0x86 = a1 00 00 (*open*, OpenONU). Record: 394
bytes, CRC over the first 254, stored at 392. Stock reads it from a configuration
file, not from `bosa`, so on a real unit it may be missing there: then the APD is
left alone. *Run* with 40 made-up records: no difference.

Its receiver is made for 10G and its transmitter for 2.5G. Nokia's driver sets it
up in one way only. No start script we have seen accepts it on a G-2425G, so this
part is here in case, and least likely to be used.

## GN28L96, GN28L97, GN28L98 (Semtech): 10G chips

Nokia's GN28L96 driver has set-ups for XG-PON and XGS-PON only (*read*), and the
open driver, written from the data sheet, offers only 10G modes. A G-2425G has a
2.5G receiver, so no such unit is to be expected. GN28L96 and GN28L97 are named
(bank 0xff from 0x80 reads `GN28L96 `), held off and read. GN28L98 is only named.

## Named only so far, the laser held off by the board's line

| Chip | Known | Missing |
|---|---|---|
| UX3361 (Xiamen UX) | name in bank 3 register 0xf5, like the UX3320 (*open*, a ZTE tool in coolsnowwolf/lede) | stock driver |
| M02180, M02181C (Mindspeed, now MACOM) | M02181C: bank 0x82 register 0xa9 high half 1, 8 or 9 (*read*); the record is 512 bytes, CRC in the last two | being worked on |
| HLC10P6 (HiLight) | a 10G/10G laser driver and amplifier with APD control (maker's guide) | how to recognise it, its registers, stock driver |
| GN25L95 | bank 2 register 0xd1 high half 0xa (*open*) | no Nokia driver for it seen |
| EN7570 (Airoha) | see `en7570.md` | being worked on |

## What a person with another chip can send

The output of `g2425g-gpon status`. It has no calibration value and no identity.
From the stock firmware: the chip's driver file `/lib/driver/bosa_*.ko` that
`lsmod` shows as loaded. Never the `bosa` or `ri` partition.
