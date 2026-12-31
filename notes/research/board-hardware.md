# Nokia G-2425G-A board hardware map (for an EN7528 device tree)

Date: 2026-12-01. Unit: G-2425G-A, ri hardware code 3FE48299DDAC, hcfg board code 3FE48300ECAA.
Sources:
- the stock rootfs, unsquashed from backups/mtd-2026-12-01 mtd3 (stock kernel 3.18.21, Nokia/ALU modules)
- the decompressed stock kernel (mtd2 offset 0x118, LZMA, loads at 0x80002000)
- READ-ONLY live queries of 192.168.1.254 (cat/ls of /proc and /sys, `cfgcli -g`)
- the community port (scratchpad/community, commit 711f93c1)
- upstream OpenWrt `target/linux/econet` at commit cbfbf7c3ccf713453f148cf1090d937d73a8d46a (kernel 6.18)
- OpenWrt PR 24577 (econet-xpon)

Legend: **[V]** verified (live read, or decoded directly from a stock binary/table). **[I]** inferred. **[O]** open.
No MAC, serial or password values appear in this file. Only offsets are given.

## 1. SoC, RAM, clocks, UART
| Item | Value | Status / source |
|---|---|---|
| SoC | EcoNet EN7528, MIPS 1004Kc, little-endian | [V] /proc/cpuinfo, hcfg |
| RAM | 256 MiB DDR3. Linux sees System RAM 0x2000–0x0effffff (stock MemTotal 231960 kB). Top ~16 MiB is reserved by stock/bootloader. | [V] /proc/iomem; the community RAM boot used memory 0x10000000 with usable <0x20000 0x0efe0000> |
| UART | TC3162-style UART at 0x1fbf0000, GIC IRQ 5, 115200 8N1. 3-pad header J431. | [V] irq list; clock 7372800 per en7528.dtsi; baud and header per the community |
| Stock IRQs | UART 5, xhci 10, qdma_lan 25–28, qdma_wan 29–32, PCM1 37, dying_gasp 41, watchdog 51, timer 52 | [V] /proc/interrupts |

## 2. NAND
| Item | Value | Status |
|---|---|---|
| Type | SPI-NAND, 256 MiB, page 2048, OOB 64, erase block 128 KiB | [V] sysfs mtd, /proc/driver/spi_nand_debug "flash size=[268435456]" |
| ECC | On-die ECC (stock calls SPI_NAND_Flash_Enable_OnDie_ECC; no SoC BCH). In OpenWrt, airoha,en7581-snand with on-die ECC. | [V] vmlinux strings |
| Chip ID | **Unknown on this unit.** Stock prints "spi_nand_probe: mfr_id=0x%x, dev_id=0x%x" only at boot, and that log line was overwritten in the live dmesg. The community unit had a Micron MT29F2G01, and so does the unit of issue #67 (ID `2c:24`, read from the stock kernel's RAM; see below). The stock ID table includes GD5F, F50L, W25N, MX35LF, EM73, TC58CV, MT29F1G/2G/4G01 and HYF. | [O] needs a UART boot log |
| BMT | The stock kernel uses an EcoNet BMT. The logical space ends 0xdcc0000 for partitions, and the community bootram `mtd` shows reservearea 0xddc0000–0xe000000. Upstream: `en75_bmt`, compatible econet,bmt, econet,bbt-table-size=250. | [V] layout; [I] pool size |

### Partition table (stock, BMT-logical offsets; vmlinux table at file offset 0x97b888)
| name | offset | size | notes |
|---|---|---|---|
| bootloader | 0x0 | 0x40000 | read-only |
| romfile | 0x40000 | 0x40000 | all 0xFF on this unit [V] |
| linux (image0 kernel) | 0x80000 | 0x2200000 | |
| image1 | 0x2280000 | 0x2200000 | |
| image_oflt | 0x4480000 | 0xf00000 | |
| config | 0x5380000 | 0x800000 | UBI: /configs (Wi-Fi EEPROM files, bosa cfg) |
| log | 0x5b80000 | 0xc00000 | UBI |
| extfs | 0x6780000 | 0x600000 | Nokia item store; raw Wi-Fi EEPROM copies |
| bosa | 0x6d80000 | 0x40000 | 0xAA55 header plus BOSA calibration. Data in first 0x1000. It also contains identity strings, so treat it as secret. |
| flag | 0x6dc0000 | 0x40000 | 0x7c bytes of boot flags |
| flagback | 0x6e00000 | 0x40000 | copy of flag |
| ri | 0x6e40000 | 0x40000 | Nokia RI: MAC, serial, model. Data in first 0x1000. |
| riback | 0x6e80000 | 0x40000 | byte-identical copy of ri [V] |
| data | 0x6ec0000 | 0x6e00000 | UBI (ends 0xdcc0000) |

### The 41.5 MiB-slot layout (issue #72, read-only support)
Reported on a G-2425G-A with hardware version 3TN00562DBAA and bootbase
`Bootbase1.1-Nov-17-2023`. Same SoC, the same two WiFi chips (PCI 14c3:7603 and
14c3:7663) and the same 124-byte flag record (w0..w5, two version strings at
0x18/0x28, bootbase stamp at 0x3c) as the units above. `/proc/mtd` has 14
entries: no `image_oflt`, and its 15 MiB went to the two slots. The offsets
below assume the partitions are contiguous from 0, as they are in the stock
table above. [I] Nothing on such a unit has confirmed them yet.

| name | offset | size | same offset as the 15-partition layout? |
|---|---|---|---|
| bootloader | 0x0 | 0x40000 | yes |
| romfile | 0x40000 | 0x40000 | yes |
| slot A (`linux`, or `image0` while stock runs from B) | 0x80000 | 0x2980000 | start yes, size no |
| slot B (`image1`, or `linux` while stock runs from B) | 0x2a00000 | 0x2980000 | **no** (0x2280000 above) |
| config | 0x5380000 | 0x800000 | yes |
| log | 0x5b80000 | 0xc00000 | yes |
| extfs | 0x6780000 | 0x600000 | yes |
| bosa | 0x6d80000 | 0x40000 | yes |
| flag | 0x6dc0000 | 0x40000 | yes |
| flagback | 0x6e00000 | 0x40000 | yes |
| ri | 0x6e40000 | 0x40000 | yes |
| riback | 0x6e80000 | 0x40000 | yes |
| data | 0x6ec0000 | 0x6e00000 | yes (ends 0xdcc0000) |

- 2 x 0x2980000 = 2 x 0x2200000 + 0xf00000 = 0x5300000, so everything from
  config on is where it is on the 15-partition layout, and the partitions end
  at 0xdcc0000 on both. That fits a 256 MiB NAND with the same 163-block BMT
  reserve (0xeba0000-0x10000000) and the same 15 MiB left unused below it.
  The flag addresses the Aug-2023 bootbase hard-codes (0x6dc0000, 0x6e00000)
  are this layout's flag and flagback too. [I]
- Only the slot sizes and the slot-B start differ. The Aug-2023 bootbase
  hard-codes slot B at 0x2280000 (bootloader-slot-logic.md); this unit's
  bootbase must use 0x2a00000, since stock runs from slot B on the reporting
  unit. [I: its bootbase has not been read]
- The `mtd` numbers after the slots are one lower than on the 15-partition
  layout: flag mtd9, flagback mtd10, ri mtd11.
- An OpenWrt image for it would need its own device tree: slot B at
  0x2a00000/0x2980000, UBI at slot B + 7 MiB (0x3100000, up to 0x2280000
  long), `wifi-cal` at slot B + 0x6e0000 (0x30e0000), no `image_oflt`. The
  15-partition image must never boot on it: its UBI (0x2980000) and
  `wifi-cal` (0x2960000) lie in this unit's slot A.
- Not known for this unit: the NAND chip, the BMT/BBT reserve contents and
  table format, and the bootbase's slot-B address and fail logic.

### The 14-partition layout (issue #67, install behind --allow-67)
Reported on a G-2425G-A whose stock ran from slot B. Everything below comes
from the reporter's read-only checks on the live stock system (RAM reads of
the stock kernel, a read-only module calling the stock `spi_nand_read_page`,
and the backed-up bootbase). [R] = reported, not seen on our units.

| Item | Value | Status |
|---|---|---|
| `/proc/mtd` | `mtd0`-`mtd13` exactly as the 15-partition layout (same names and sizes, so the same offsets); no `mtd14 "data"`. Stock names the slots `image0`/`linux` while it runs from slot B | [R] |
| NAND | Micron MT29F2G01ABAGD, ID `2c:24`, 256 MiB, 2 KiB pages, 128 KiB blocks (2048), OOB 64 in sysfs (128 in the driver's buffer) | [R] |
| BMT reserve | 163 blocks from block 1885 (`0x0eba0000`), as `REQUIRED_GOOD_BLOCKS` computes for 2048 blocks | [R] |
| Block 1885 | `RAWB`, checksum 1, version 1, 0 bad blocks; 500 zero bytes (250 entries, `econet,bbt-table-size = <250>`), then `0xff` | [R] |
| Block 2047 | `BMT`, version 1, 0 mapped, checksum 1; 652 zero bytes (163 entries), then `0xff` | [R] |
| Blocks 1886-2046 | page 0 all `0xff`; the driver's OOB buffer bytes `0x00`-`0x23` all `0xff` on every reserve block | [R] |
| Bootbase | build `Sun Jun 28 19:52:01 CST 2020`, version 1.1. Reads 24 bytes from `0x6dc0000`, retries at `0x6e00000`; writes 24 bytes to both. Slot choice from commit, next_active and the fail count (switch on the 9th uncleared boot); does not read w2/w3 to choose, writes them as plain 0/1 at that threshold. RI `OperatorID` `9999` takes the slot-2 branch, as on our units | [R] disassembly |
| Flag record | w0 commit, w1 next_active, w4 boot_fail_num, w5 active: plain 0/1 and a count (`1 1 . . 0 1` with stock in slot B). w2/w3 at `0x08`/`0x0c`: bytes `00 00 00 01` (`0x01000000` little-endian), kept through stock's own B → A → B switches. Bytes `0x18`-`0x7b` erased; flag and flagback identical | [R] |
| extfs | all `0xff`; the WiFi EEPROMs are in the config UBI (`RT30xxEEPROM.bin`, `bin_ac`), which `/lib/g2425g/wifi-cal.sh` falls back to (read-only attach) | [R] |

What the port does on it:
- Installer: `--allow-67` (or `G2425G_ALLOW_67=1`) runs the normal install;
  without it, read-only diagnostics. It writes only `mtd4 "image1"` (slot B,
  `0x2280000`, by name and size through `slotwrite`) and the flag blocks
  (`mtd10`/`mtd11`), and reads RI from `mtd12`. The UBI (`0x2980000`, slot B +
  7 MiB) and `wifi-cal` (`0x2960000`, slot B + `0x6e0000`) are inside slot B.
  Stock in slot B goes through `bootflag commit-slot0` and a restart into slot
  A first, as on 15-partition units.
- `bootflag`: reads `0x01000000` as "valid", writes w2/w3 back in the
  encoding the record uses (a word it sets takes the other one's), never
  writes a record that mixes 1 and `0x01000000`, and copies the whole 128 KiB
  block, so bytes `0x18`-`0x7b` stay erased. `/lib/g2425g/bootflag.sh` and the
  `g2425g.slot` rpcd object report the value as 1.
- Image: the same image and device tree. Its `data` partition
  (`0x6ec0000`-`0xdcc0000`) is `read-only`, and UBI auto-attach takes `ubi`
  and never `data`; nothing in the image or the web UI opens `data`. So
  OpenWrt never writes the range this unit's stock leaves unallocated.
- `en75_bmt` on first probe (OpenWrt tree,
  `target/linux/econet/files/drivers/mtd/nand/en75_bmt.c`): `r_scan_reserve()`
  (lines 1001-1071) reads page 0 and 4 OOB bytes of each block from 2047 down
  and stops at 163 good blocks (1061-1062), so the reserve starts at 1885.
  Block 2047: OOB `ff ff`, not bad or mapped (`fdm_is_bad()` 831-840,
  `fdm_is_mapped()` 842-847), not `RAWB`, and `try_parse_bmt()` (971-999)
  accepts it: checksum 1 = version 1 + size 0 (`bmt_checksum()` 309-323) →
  `BS_BMT`. Blocks 2046-1886: erased page and OOB → `BS_AVAILABLE`
  (`block_is_erased()` 938-947). Block 1885: `try_parse_bbt()` (949-970)
  accepts it: checksum 1 = version 1 + size 0 + 500 zero bytes
  (`bbt_checksum()` 298-307) → `BS_BBT`. No block is `BS_NEED_ERASE`.
  `w_init()` logs "BBT & BMT found" (1296-1302) and marks nothing dirty;
  `pub_init()` (1363-1371) then calls `w_sync_tables()` (560-632), whose
  `w_erase_pending()` (486-512) erases only `BS_NEED_ERASE` blocks and which
  writes a table only when `bmt_dirty`/`bbt_dirty` is set. So the first probe
  writes and erases nothing. Later: no `econet,enable-remap` in the device
  tree, so `pub_remap_block()` returns before any write (1394-1400), and
  `unmap_block` is reached only from debugfs (`mtk_bmt.c`
  `mtk_bmt_debug_repair`/`mark_good`). [I: from the reported page 0 and the
  stock driver's OOB buffer; OpenWrt's own OOB read of those bytes has not
  run on this unit]
- Not tested on such a unit: any write (flags or slot B), the first OpenWrt
  boot, en75_bmt's probe there, and the bootbase's handling of the
  `0x01000000` words after OpenWrt changes commit/next_active.

The vmlinux table at 0x97b6c8 is an alternate layout used when booted from the other image slot (image0/linux order swapped). Offsets were verified against /proc/mtd in backups/mtd-2026-12-01/proc_mtd.txt.

## 3. Ethernet switch / LAN
| Front label | Linux stock | MT7530-class switch port | PHY addr (upstream en7528.dtsi) | Status |
|---|---|---|---|---|
| LAN1 | eth0 (eth0.0) | port 1 | 9 | [V] live carrier=1 on eth0 matched cfgcli LANEthernetInterfaceConfig.1 (Name eth0.0, Status Up) and gsw port1 link up |
| LAN2 | eth1 | port 2 | 10 | [V] mapping table; [I] label |
| LAN3 | eth2 | port 3 | 11 | [V] mapping table; [I] label |
| LAN4 | eth3 | port 4 | 12 | [V] mapping table; the community physically verified lan4 |

Sources: /proc/tc3162/eth_portmap (lan_port_map 0→1, 1→2, 2→3, 3→4), hcfg ENET.n.PHY = n, and the CPU port is 6 at 1G [V]. The stock web/TR-069 LANEthernetInterfaceConfig.N maps to ethN-1.0. All four are GE. There is no external PHY: the WAN is PON only. DTS: `&gsw_port1..4 { label = "lan1".."lan4"; }`.

### LAN LEDs (hardware PHY LED pins) [V from code]
For G2425GA, led_drv.ko `sw2hw` calls gpio_set_function_pin(31/33/35/37, 1), which sets REG_PON_I2C_MODE (0x1fa2015c) bits 5/7/9/11. In the upstream EN7528 pinctrl these pads are LAN0..3_LED1:
- GPIO31 → phy1_led1 (LAN1)
- GPIO33 → phy2_led1 (LAN2)
- GPIO35 → phy3_led1 (LAN3)
- GPIO37 → phy4_led1 (LAN4)

This is the same shape as en7528_dasan_h660gm-a. The LED-map registers 0x1b0/0x1b4 were not read, so the identity mapping is [I]. There is only one LED per port (led1 pads), and GPIO30/32/34 (the LED0 pads) are used as buttons.

## 4. GPIO map
The Nokia gpio_mgr.ko maps logical pins to SoC GPIOs per board. G2425GA shares its branch with G0425GA/GB at init_module+0x4878 [V]. The top byte of an encoding is 0 for SoC GPIO. Unmapped logical pins = 0xff.

### LEDs (led_drv.ko table led_g2425ga, .init.data 0x466c)
| LED | SoC GPIO | led id (logical pin) | Status |
|---|---|---|---|
| Power green | 8 | 1 (109) | [V] table; meaning high-confidence |
| Power red / alarm | 28 | 56 (82) | [V] SAL_AC_RedLedOn, selftest alternates 1/56 |
| PON | 6 | 51 (99) | [V] SAL_Pon_* |
| LOS (red) | 7 | 54 (37) | [V] table; [I] meaning (optical alarm) |
| Internet | 10 | 55 (105) | [V] table; [I] exact colour |
| Phone/VoIP | 3 | 11 (75) | [V] SAL_VOIP_LEDOn |
| USB | 4 | 15 (port1) / 67 (port2) (102) | [V] led_usb_callback |
| WPS green | 23 | 48 (2.4G) / 92 (5G) (90) | [V] wlan libs |
| WPS red/fail | 5 | 60 (107) | [V] wlan libs |
| WLAN 2.4G? | 1 | 9 (77) | [I] meaning not proven |
| WLAN 5G? | 22 | 10 (78) | [I] meaning not proven |

- Polarity: active-low is [I], following the EcoNet convention and the DASAN DTS. Confirm on hardware.
- The WLAN libs drive led id 14 for radio on/off, but id 14 is not in the G2425GA table. liboflt also issues `iwpriv ra0/rai0 led_setting`, so the WLAN LEDs may instead hang off the MT7603/MT7663 LED pins [O].
- led_init sets logical 26 to mode 1 (unmapped on G2425GA).

### Front panel, verified on hardware (2026-12-04)
Each LED was lit alone while a camera watched the panel. Panel order: POWER LINK AUTH LAN1-4 WPS
WLAN2.4G WLAN5G TEL1 TEL2 VOIP INTERNET USB. All SoC GPIO LEDs are active-low. [V]

| Panel | Driven by | Linux LED | Note |
|---|---|---|---|
| POWER green / red | GPIO8 / GPIO28 | green:power / red:power | as the stock table |
| LINK | GPIO6 | green:pon | |
| AUTH (green) | GPIO7 | green:auth | the stock table's "LOS"; there is no red LOS LED |
| LAN1-4 | GPHY LED1 pads 31/33/35/37 | mt7530-0:09..0c:green:lan-N | per-port in hardware (netdev offload) mode; forcing one on by hand lights all four (shared LED1 control block) |
| WPS green / red | GPIO23 / GPIO5 | green:wps / red:wps | |
| WLAN2.4G | MT7603 LED pin 0, active-low | mt76-phy0 | needs `led-active-low` in the wifi node |
| WLAN5G | MT7663 LED 1, active-low, set by firmware command (ext cmd 0x17, as stock `led_setting`) | mt76-phy1 | the MT7663 ignores the host LED registers; mt76 patch 107 |
| TEL1 | GPIO1 | green:tel-1 | the stock table's "WLAN 2.4G?" |
| TEL2 | GPIO22, probably | | stock pairs GPIO1 (TEL1) with GPIO22; GPIO22 lights nothing at either level, so the LED is not fitted on this one-line unit. No other free GPIO lights it |
| VOIP | GPIO3 | green:voip | |
| INTERNET | GPIO10 | green:wan-online | |
| USB | GPIO4 | green:usb | |

GPIO22 (the stock table's "WLAN 5G?", most likely TEL2) lights nothing visible and is no longer declared.
LINK, AUTH, INTERNET, VOIP and TEL1 are driven by the g2425g-leds service.

### Buttons (button_driver.ko g2425ga_btntbl; polled; flag low byte 1 = active-low [I])
| Button | SoC GPIO | Linux key | Status |
|---|---|---|---|
| Reset | 0 | KEY_RESTART | [I] type 9 is on every board including ONT-only ones; DASAN reset is also GPIO0 active-low. Not pressed. |
| WPS | 34 | KEY_WPS_BUTTON | [V] table; community physically verified |
| WLAN on/off | 30 | KEY_RFKILL | [V] table |
| LED on/off | 32 | KEY_LIGHTS_TOGGLE | [V] table |

All four are polled (patch 0087). What a press does: `rc.button/reset` (under 5 s restart, 5 s or more
factory reset), `rc.wps/40-wps_ap`, `rc.button/rfkill`, `rc.button/lights_toggle`. No press has been
checked on a router yet.

### Other GPIOs
| GPIO | Use | Status |
|---|---|---|
| 11 | USB VBUS enable, active-high (SAL_USB_PowerOn writes 1 to logical 14) | [V] code; [I] polarity confirmed only by reading the code |
| 18 | BOSA input read by bosa_ux3320 (logical 10): SD/LOS or TX-fault | [V] call; [I] function |
| 2 | logical 254, written by dying_gasp.ko power_off_fun. Live /proc/spi/csiResetGpio also reports "CSI_reset_gpio:2" (SLIC CSI reset). | [V] both; [O] which is right / possible numbering clash |
| 21, 38 | logical 73 / 12, unknown | [O] |
| 32 | also logical 94 (alias of LED button pad) | [V] |
| 88 (logical) | lantiq_slic_reset, unmapped (0xff) on G2425GA | [V] |

## 5. USB
- xHCI (MediaTek u3h/ippc) at 0x1fb90000, IRQ 10. Live root hubs are usb1 (HS) and usb2 (SS). [V]
- hcfg: USB.NUMS 1, USB2.0 [V]. There is one physical port. The community enumerated a device on 1-2 [V].
- VBUS is on GPIO11 → `regulator-fixed` with `gpio = <&gpio 11 GPIO_ACTIVE_HIGH>; enable-active-high;` [I polarity]

## 6. PCIe / Wi-Fi
| Radio | PCI | Chip | Root port | Status |
|---|---|---|---|---|
| 2.4 GHz | 0000:01:00.0, 14c3:7603 | MT7603E (hcfg "MTK7592") | pcie0 0x1fb81000, gen1 | [V] lspci/sysfs |
| 5 GHz | 0000:02:00.0, 14c3:7663 | MT7663 (hcfg "MTK7613") | pcie1 0x1fb83000, gen2 | [V] |

### Wi-Fi EEPROM / calibration [V]
| Radio | Stock file | Raw NAND copy (extfs item) | Absolute BMT-logical | Payload | DT cell size required by mt76 |
|---|---|---|---|---|---|
| MT7603 | /configs/RT30xxEEPROM.bin (512 B, ID 0x7592) | extfs + 0xa0044 (item id 2), mirror + 0x3a0044 | 0x6820044 | 0x200 | 0x400 (MT7603_EEPROM_SIZE) |
| MT7663 | /configs/bin_ac/RT30xxEEPROM.bin (1536 B, ID 0x7663) | extfs + 0xe0044 (item id 6), mirror + 0x3e0044 | 0x6860044 | 0x600 | 0x4da8 (MT7615_EEPROM_FULL_SIZE) |

- The extfs format: magic "extfs" at 0. Each item sits on an erase-block boundary: 2-byte id, then the md5 hex of the data, then metadata, then data at +0x44. The mirror copy is at +0x300000.
- The bytes after each payload are 0xFF, so the oversized cells read 0xFF padding. mt76 tolerates this [I]. MT7603 accepts the 0x7592 ID per upstream eeprom.c.
- The config-UBI files (mtd6) and /logs/configs_key_data_bak are byte-identical copies.
- Alternative: copy both blobs into a dedicated OpenWrt-owned location at first boot.

## 7. MAC addresses (offsets only)
- Base MAC: ri + 0x3e (6 bytes); riback + 0x3e is identical [V]. DT: nvmem `mac-base` cell `macaddr@3e` in partition ri@6e40000.
- Live derivation relative to the base [V, compared on the device; values not recorded]:
  - br0 and eth = base + 0
  - nas10 = base + 1
  - ra0 (2.4G) = base + 9
  - rai0 (5G) = base + 13
  - eth0..eth3: the per-port stock MACs are base + 1..4 with the locally-administered bit set. They are not needed in OpenWrt; use gmac0 = base + 0 with DSA.
  - gpon0/pon/omci/veip0/voip0/wan0 share one unrelated MAC, not derived from base [O source; irrelevant for OpenWrt].
- Suggested DT: gmac0 `nvmem-cells = <&macaddr 0>`, MT7603 `<&macaddr 9>`, MT7663 `<&macaddr 13>`.
- Other ri field offsets (secret values, not reproduced):
  - ri+0x2: vendor id "ALCL" and serial
  - ri+0x8: hardware code
  - ri+0x30: model "G-2425G-A"
  - ri+0x64: hcfg board code 3FE48300ECAA
  - a second block starts at ri+0x258

## 8. PON / BOSA / SerDes
- hcfg 3FE48300ECAA.cfg: GPON, PON.0.SOLUTION BOB, BOB UX3320, BOB.0.CALC GENERIC [V].
- **UX3320 I2C:** bosa_ux3320.ko calls `i2c_init(0x51)` and then reads and writes through soc.ko SMT_Read/SMT_Write → sif.ko SIF_X_Read/Write [V disasm]. soc.ko .data defaults: clkDiv 0x00c7, addrNum 2, devAddr 0x51 [V]. The driver uses register 0x7F as a page select (SFF-8472 A2h-style). So the device address is **0x51 (7-bit)** on the SoC SIF/I2C master.
- I2C controller: PR 24577 `phy/inc/i2c.h` has CONFIG_I2C_BASE_ADDR 0x1FBF0300 [V source]. The stock sif.ko also touches SCU 0xbfb00284 and 0xbfbf0110 [V]. Upstream econet 6.18 has **no EN7528 I2C driver** [V grep], so the BOSA must be driven from the xPON package (PR 24577's own phy_I2C_read/write) [I].
- Live dmesg spam: "phy_I2C_read/write" errors [V].
- PON PHY/SerDes registers: 0x1faf0000 (PHYSTA1 0xBFAF0130, XPON_STA 0x...05E0, PHYRX_STATUS 0x...021C). GPON MAC at 0x1fb64000. SCU WAN conf at 0x1fb00070 [V /proc/pon_phy/info]. Live state: fibre unplugged, mode GPON.
- BOSA calibration: /configs/bosa/cfg.bob (128 B) and modlut.bob (256 B) in config UBI, plus the raw bosa partition @0x6d80000 (0xAA55 header) [V]. bosa_ux3320.ko reads params from mtd (bosa_read_params_from_mtd) [V].

## 9. Voice (FXS)
- One FXS port. hcfg 3FE48300ECAA: POTS.0.SOLUTION PEF32001, LANTIQ.DCDC IBB12 [V].
- Live /tmp/SLIC_status = PEF32001, /proc/fxs/fxsNum = 1, and drv_fxs/spi version TVB1.0.15.300 [V]. This confirms hcfg is selected by ri+0x64.
- Interface: Lantiq/MaxLinear DXS (PEF32001) on SPI with PCM1 (IRQ 37). Stock modules: drv_dxs, drv_tapi, ovdsp, fxs3, pcm1, spi.ko.
- No upstream driver: voice is out of scope for the first port [I].

## 10. DTS checklist (derived)
- `compatible = "nokia,g2425g-a", "econet,en7528"`. memory 256M, reserve the top region like the community.
- snand: partitions as §2 under the `econet,bmt` wrapper. ri/riback/flag/bosa/bootloader read-only. nvmem cells: macaddr@3e in ri, eeprom cells in extfs (§6).
- gsw ports 1–4 = lan1–4. pinctrl: phy1..4_led1 on GPIO31/33/35/37.
- gpio-keys(-polled): 0 reset, 34 wps, 30 rfkill, 32 lights_toggle (all GPIO_ACTIVE_LOW [I]).
- gpio-leds: 8 power:green, 28 power:red, 6 pon (LINK), 7 auth, 10 internet, 3 voip, 4 usb, 23 wps:green, 5 wps:red, 1 tel-1 (all GPIO_ACTIVE_LOW [V], see "Front panel").
- USB: enable xhci, VBUS regulator GPIO11 active-high.
- PCIe0 → mt7603 (eeprom cell 0x400, mac +9); PCIe1 → mt7663 (eeprom cell 0x4da8, mac +13).

## 11. Open items
1. NAND chip ID and ECC status: needs a UART boot log (or a RAM-boot of OpenWrt and its snand probe line).
2. ~~Physical label check for LEDs~~ done 2026-12-04 (see "Front panel"). LAN2/LAN3 socket order not yet checked.
3. Reset button = GPIO0: confirm by pressing during a RAM-boot (gpio debugfs).
4. GPIO2 usage: dying-gasp power-off vs CSI reset; GPIO21/38 unknown.
5. ~~Whether WLAN LEDs are driven by the radios' own LED pins~~ yes (2026-12-04): MT7603 LED 0 and MT7663 LED 1, both active-low.
6. BOSA control in mainline: no I2C driver for the EN7528 SIF. The xPON package must own it.

## Stock LED control: where to look (2026-12-01, read-only, from the stock rootfs backup)

- `/userfs/led.conf*` (EcoNet `led_def` table): every LED unused except 42-45. Nokia does not drive the
  front-panel LEDs through it.
- `/lib/driver/led_drv.ko` (Nokia): `led_sw2hw()` compares the board model string. G2425GA shares its
  branch (0x1aa0) with G2425GB/G2426GA/G1425GA/G0425GA-C and calls `gpio_set_function_pin()` on pins
  31, 33, 35 and 37 (function 1); these are probably the GPHY LAN LED functions.
  `led_g2425ga` points at a 24-byte-per-entry event -> pattern table (just below it in `.init.data`),
  not at pins. `led_define_hwlan_gpio` (`.data`+0x84) holds 10 entries `{idx, 0x0005FFPP, flag}`
  (function FF on pin PP). Its first four entries match the G240WEA/G240EA branch, not this board.
- Wi-Fi LEDs: the stock Wi-Fi libraries (`libwldrv_mtk11bgn/11ac.so`, `wlcli`) call `hgu_led_set` in
  `libledapi.so`, which goes to `led_drv`. The profile has `TCSUPPORT_WLAN_GPIO=y` and
  `TCSUPPORT_WLAN_LED_BY_SW` unset. The MT7603 stock driver also has chip-LED code
  (`Set_MT7603LED_Proc`, `AndesLedOP`).
- Not yet settled: whether the 2.4G/5G LEDs are SoC GPIO 1/22 (current DTS) or the chips' own LED pins
  (mt76-phy0/1). The OpenWrt image sets up both, and a look at the front panel settles it.
