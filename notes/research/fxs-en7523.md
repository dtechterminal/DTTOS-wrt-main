# The phone socket on Airoha EN7523 routers

2026-12-29, read from the stock firmware of a GX Group MT41P and tried in emulators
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
- **Confirmed**: stock's `spi.ko` can pulse a GPIO as the line chip's reset. Its
  variable `CSI_reset_gpio` says which. It is **2** in the module's data, the MT41P's
  stock log prints 2, and with 2 no GPIO is pulsed. Only when somebody sets it to 16, and
  only on the SoC whose `GET_HIR()` is 10, GPIO 16 is pulsed (emulator, 2026-12-29).
- **Guess**: the EN7523's `GET_HIR()` is 12. airoha_voip's documents say so ("HIR 0x0c",
  `airoha_econet_pinctrl_voip_fxs_analysis`). Stock's kernel reads it from the upper half
  of 0x1fb00064 (confirmed), but nobody has read that on an EN7523 router here.

Whoever brings up another EN7523 board looks first which pin its laser has.

## What had to change in en75xx-voip (r10 and r11)

The drivers knew the EN7523 already, from the start of airoha_voip: byte order, the
12-byte descriptors, DMA addresses with bit 31. So nothing of MIPS was in the way.
Changed were:

- the packages: they asked for `TARGET_econet`; and one build for each converter;
- patch 009: the bridge took only `IBB12` and `CIBB12`, and says the part's name now.
  Bit 5 of the ID tells a PEF3100x from a PEF3200x (from the table in stock's
  `spi.ko`). `identify` asks the chip's ROM. That is new on the Nokia, too, and was only
  built for it, never started there;
- patch 010: see above;
- patch 011: the PCM block's reset is pulsed at the start, as stock does. The driver
  relied on the boot loader. Only for the newer block;
- patch 012 (r11): the driver says whether the line is off, see below. That is new on the
  Nokia, too, and was never started there.

Compared in an emulator (`tests/phone-stock.py` of the MT41P's repository, 2026-12-29):
both get the made-up chip's answer. Up to there stock's modules and ours both write 18
registers. An earlier version of this page said that all of them end up the same. That
was **wrong**:

- the same: eight, 0x1fa201d0, 0x1fa20214, 0x1fa20264, 0x1fa202d0, 0x1fb00094,
  0x1fb00834, 0x1fbd0000 and 0x1fbd1010. Two of them only in the bits that count, when
  something was in them before;
- the time slots differ, 0x1fbd0004 to 0x1fbd0020. Stock has channel 0 at bit 0 of the
  frame, ours is at bit 32, slot 4/4 in the chip. That worked on the Nokia (`fxs.md`
  section 9.5). The PCM block and the chip get it from one table, so it should work here,
  too: a **guess** until sound has been heard on an EN7523;
- 0x1fbd0028 (interrupts) and 0x1fbd0040 (DMA) differ: ours go on when the sound starts,
  stock's at once.

## Is the line off?

An order to a chip that no longer answers looks like one that was taken: nothing comes
back on the wire but ones or zeros, and the driver's own state says "off". Up to r10 the
driver did not notice. Since r11 (patch 012), on the way down of `en75xx-slic-dxs`:

- the line is ordered off, and the driver waits up to about two seconds for the chip's own
  report that it is (its event "operating mode changed"). Then it asks the firmware's
  version once more: the chip reads its orders one after the other, so an answer means it
  got there;
- its last word in the kernel's log is `DXS line: off, the chip has confirmed it` or
  `DXS line: THERE MAY BE VOLTAGE ON IT, the chip has not confirmed that it is off`.
  Nothing is said when no voltage was switched on (`identify`, `firmware`, `start`);
- `FIO_DXS_DEV_RESET` is no way out: it only clears the driver's own state and sends the
  chip nothing (confirmed in the source).

That no module is loaded any more says nothing about the voltage. A script or a person has
to look for the first of the two sentences.

**Guess**: that a real chip reports it in time. It is how the maker's driver works, and
only a made-up chip has shown it. If one does not, the driver warns without need.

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
- The Nokia's build with r10 was made, but not started on the Nokia. Two things behave
  otherwise there: `identify` asks the chip's ROM (patch 009), and the way down waits for
  the chip and says how it ended (patch 012, r11, which was not built for the Nokia).
