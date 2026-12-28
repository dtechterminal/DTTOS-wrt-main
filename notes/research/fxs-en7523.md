# The phone socket on Airoha EN7523 routers

2026-12-28, read from the stock firmware of a GX Group MT41P and tried in emulators
on a PC. **Nothing of this has run on an EN7523 router.** The Nokia G-2425G
(EN7528, `fxs.md`), where the same drivers work, is what it is compared with. What
belongs to the MT41P only is in its own repository, `notes/phone.md`.

- **Confirmed**: read from stock's machine code, files or log, or seen in an
  emulator that runs stock's own modules.
- **Guess**: fits, nothing here proves it.

## What is the same, what is not

| | Nokia G-2425G (EN7528) | MT41P (EN7523) | |
|---|---|---|---|
| Line chip | MaxLinear PEF32001 | PEF31001: same family, same silicon revision, one line | Confirmed |
| Way to the chip | "CSI" at 0x1fbd1000 | the same | Confirmed |
| Sound | PCM1 at 0x1fbd0000 | the same place, a newer block ("v2") | Confirmed |
| Interrupt of the chip | none, stock asks | the same | Confirmed |
| Reset of the chip | GPIO 2 | the pad of GPIO 14, by the wrapper's reset | Confirmed in stock's code, that the pad does it is a guess |
| Converter for the line voltage | IBB12 | **IB12** | Confirmed |
| Firmware of the chip | the file `708f929d…` | another file, `779afa02…`, version 2.1.3 | Confirmed |
| Settings of the converter | `6d4573c8…` | `a3d4abef…` | Confirmed |

**Never use another router's settings file** (`DXS_BBD_…`), not even one with the
right converter in its name: the Nokia's `DXS_BBD_IB12.bin` differs from the MT41P's.
A wrong one can destroy the converter. How to find the right one: U-Boot's
`slic_type`, stock's log ("DC/DC"), and in the settings file itself the high half of
byte 1 of the block DCDC_CFG (0 is IBB, 2 is IB). `en75xx-voip` builds a driver for
one converter only, and since r10 the bridge refuses a device tree that names
another one, before the chip gets anything.

## The pin that holds a laser off

The most important difference on a router with fibre.

- **Confirmed** (Linux's `pinctrl-en7523.c`): two pin groups of the PCM block take
  GPIO 16: `pcm2` (0x1fa20214 bit 13, GPIO 16 to 19) and `pcm_spi` (bit 16, GPIO 16 to
  19 and 24 to 27). On the MT41P GPIO 16 **high** holds the laser off.
- **Confirmed**: airoha_voip's device tree for the EN7523 selects `pcm_spi`. On such a
  router it must not be used. The transport driver sets what is needed by itself:
  bit 12 (`pcm1`, GPIO 24 to 27) and bit 8 (the reset pad, GPIO 14).
- One line chip needs neither group. A second one would need `pcm2`. Patch 010 makes
  the build fail if somebody adds bit 13 or 16 to the EN7523's routes.
- **Confirmed**: stock's `spi.ko` can pulse a GPIO as the chip's reset, by default
  GPIO 16. It does so on another chip only (its `GET_HIR()` is 10, the EN7523's is 12).

Whoever brings up another EN7523 board looks first which pin its laser has.

## What had to change in en75xx-voip (r10)

The drivers knew the EN7523 already, from the start of airoha_voip: byte order, the
12-byte descriptors, DMA addresses with bit 31. So nothing of MIPS was in the way.
Changed were:

- the packages: they asked for `TARGET_econet`; and one build for each converter;
- patch 009: the bridge took only `IBB12` and `CIBB12`, and says the part's name now.
  Bit 5 of the ID tells a PEF3100x from a PEF3200x (from the table in stock's
  `spi.ko`). `identify` asks the chip's ROM. That is new on the Nokia, too;
- patch 010: see above;
- patch 011: the PCM block's reset is pulsed at the start, as stock does. The driver
  relied on the boot loader. Only for the newer block.

Compared in an emulator (`tests/phone-stock.py` of the MT41P's repository): stock's
modules and ours end up with the same values in every register that both write, and
both get the made-up chip's answer.

## Not known

- **Sound on an EN7523 has not been heard anywhere**, as far as we know. airoha_voip
  says itself that it needs a test on hardware. The first test is `test_loop=1` with
  `en75xx-looptest`, without a phone: it says which order of bytes and which time slots
  are right (`fxs.md` section 9.5).
- Stock writes 0x1fbd00a8 = 0xa0 (part of the DMA). Our driver does not. If no sound
  comes, look there first. (Guess)
- The interface word: stock 0x00051306, airoha_voip's default 0xf5071306. The MT41P's
  device tree has stock's.
- airoha_voip reports a failed calibration on an EN7523 board of MitraStar. The wrong
  converter in the settings would do that. (Guess)
- `asterisk-chan-en75xx` still asks for `TARGET_econet`, and `g2425g-fxs` and
  `g2425g-voice` are the Nokia's. They come after the sound works.
- The Nokia's build with r10 was made, but not started on the Nokia.
