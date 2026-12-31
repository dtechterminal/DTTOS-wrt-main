# G-2425G slot-B test image: build record (2026-12-01)

Offline build only. Nothing here touched the device (192.168.1.254). Nothing was flashed.
Legend: **[V]** verified offline (code read, byte check or build output). **[I]** inferred. **[O]** open.

## 1. Output

| item | value |
|---|---|
| Image | `./images/g2425g-slotb-test.trx` (copy of `openwrt/bin/targets/econet/en7528/openwrt-econet-en7528-nokia_g-2425g-initramfs-kernel.bin`) |
| sha256 | `57d3aad44fb482351774dc342520fdf8301d5c42eab6a7d678cfe1ef80ef0fc6` (also in `images/g2425g-slotb-test.trx.sha256`) |
| File size | 7,327,392 B (0x6fcea0). Slot B (image1) is 0x2200000 = 34 MiB. |
| kernel_len | 0x6fcd88 (7,327,112 B, the LZMA stream) |
| Decompressed payload | 7,366,801 B = 122,880 B jump stub + 7,231,680 B vmlinuz.bin-initramfs + 12,241 B DTB. The limit of 7480k (7,659,520 B) leaves 292,719 B headroom. **[V]** |
| Build log | `./build-g2425g.log` (final, rc=0). `build-g2425g-attempt1.log` is the first run, which failed the size check (see §5). |
| Config | `./configs/g2425g-test.diffconfig` |

## 2. Files changed

On branch `nokia-g2425g` in `openwrt/` (base `cbfbf7c3cc`). **The changes are staged but not committed.** No git
user.name/user.email is configured on this PC, and git refuses to guess one (`ankur@dtechterminal.(none)`).
To commit, set the identity and run `git commit -F .git/g2425g-commit-msg.txt`. The message file already ends with the Co-Authored-By line.

- `target/linux/econet/dts/en7528_nokia_g-2425g.dts`: new.
- `target/linux/econet/image/tclinux-hdr2.py`: new. Builds the HDR2 header with Python 3 stdlib only.
- `target/linux/econet/image/Makefile`: adds `Build/tclinux-hdr2` and `HDR2_VERSION` to DEVICE_VARS and Device/Default.
- `target/linux/econet/image/en7528.mk`: adds `Device/nokia_g-2425g`.
- `target/linux/econet/base-files/etc/board.d/02_network`: adds `nokia,g-2425g` to the lan1-4 DSA case.
- `target/linux/econet/base-files/etc/board.d/01_leds`: adds lan1-4 netdev triggers for `mt7530-0:0{9,a,b,c}:green:lan-N`.
- `platform.sh` is unchanged on purpose. `platform_check_image` returns 1 for this board, so `sysupgrade` refuses to flash from the test image.

Outside the OpenWrt tree (test settings, not in the branch):
- `configs/files/` is the rootfs overlay. `openwrt/files` is a symlink to `../configs/files`, and `/files` is gitignored upstream.
  - `etc/uci-defaults/99-g2425g-slotb-test` sets:
    - LAN static 192.168.1.254/24 with no gateway, DNS or ip6assign.
    - `dhcp.lan.ignore=1`, with dhcpv6/ra/ndp disabled. odhcpd is disabled.
    - Dropbear `RootLogin=on`, `PasswordAuth=off`, `RootPasswordAuth=off`. Only key login works; the root password is empty, so the UART console is the fallback.
    - dev images: it runs `wifi config`, then sets `disabled=1` on every wifi-device and wifi-iface; no SSID is broadcast. Release images: the default network is on, `DTTOS-<last 4 of the LAN MAC>`, WPA2, password = the serial number on the label (`lib/g2425g/wifi.sh`).
    - It appends "G-2425G slot-B test boot — reboot returns to stock" to /etc/banner and copies it to /etc/motd.
  - `etc/dropbear/authorized_keys` is a copy of `~/.ssh/id_ed25519.pub` (public key only, mode 0600, dir 0700). It is byte-identical in the built rootfs **[V]**.
- In failsafe mode OpenWrt still uses 192.168.1.1, which is the UDM's address. Don't trigger failsafe while the box is on the home LAN.

## 3. DTS summary

- `compatible = "nokia,g-2425g", "econet,en7528"`, memory 256 MiB. The usable range is `<0x20000 0x0efe0000>`, which keeps the top 16 MiB out as on stock and the community port.
- chosen: `stdout-path = "/serial@1fbf0000:115200"`, `bootargs = "console=ttyS0,115200 panic=5 ubi.mtd=g2425g-test-no-ubi"`. The kernel uses the DTB cmdline (`MIPS_CMDLINE_FROM_DTB=y`).
- LAN: gsw_port1..4 are lan1..lan4. The phyN_led1 pinmux uses gpio31/33/35/37 (valid groups per the pinctrl patch 045-03), and gsw_phyN_led1 are green, active-low **[I colour/polarity]**.
- gpio-keys: reset GPIO0. gpio-keys-polled: wps GPIO34, wlan/rfkill GPIO30, lights GPIO32. All are active-low **[I]**.
- gpio-leds, all active-low **[I]**:
  - power green GPIO8 (led-boot/running) and power red GPIO28 (led-failsafe/upgrade)
  - pon 6, los 7, internet 10, phone 3, usb 4, wps green 23, wps red 5
  - wlan2g 1 and wlan5g 22 **[I meaning]**
- USB VBUS: regulator-fixed on GPIO11, active-high.
- PCIe: slot0 (pcie0, gen1) MT7603 gets `macaddr_ri 9` + extfs cell @0xa0044 len 0x400. slot1 (pcie1, gen2) MT7663 gets `macaddr_ri 13` + extfs cell @0xe0044 len 0x4da8. gmac0 gets `macaddr_ri 0`.
  - Backup check **[V]**: extfs+0xa0044 starts with ID 0x7592, and the bytes after its 0x200 payload are 0xFF. extfs+0xe0044 starts with ID 0x7663, and the bytes after its 0x600 payload are 0xFF. ri+0x3e is a valid unicast MAC.
  - mt76 `mt76_get_of_data_from_nvmem` only needs `retlen >= len`, so these cell sizes are accepted **[V mt76 2026.10.28]**.
- NAND: the 14 stock partitions (mtd3 `rootfs` is left out, see §4) with exact names, offsets and sizes. Every one is `read-only`. The compiled DTB was checked: 14 partition nodes, 14 `read-only`, no `econet,bmt`, `mtd-concat`, `linux,ubi` or `nand-on-flash-bbt` **[V]**.
- The offsets are the stock BMT-logical ones. Without BMT, Linux reads physical blocks. These match unless the stock BMT has remapped a block. The backup reported no bad blocks **[I for the physical chip]**. A remapped block would make the read-only data look wrong (MAC/EEPROM); it cannot cause a write.

## 4. DTS safety audit (kernel 6.18.64 as patched in build_dir, plus econet patches 901/902)

**Conclusion:** with this DTS, nothing in the kernel issues a NAND program, erase or bad-block mark at probe or boot. Every partition MTD lacks `MTD_WRITEABLE`, so any later write attempt through a partition fails with -EROFS in the MTD core. One boot-time consumer could have touched flash (UBI auto-attach of `data`), and it is disabled via bootargs.

1. **BMT/BBT (en75_bmt, mtk_bmt):** patch 902 calls `mtk_bmt_attach(mtd)` from `spinand_probe()`. `mtk_bmt_attach()` (drivers/mtd/nand/mtk_bmt.c) returns 0 immediately unless the nand node has `mediatek,bmt-v2`, `mediatek,nmbm`, `mediatek,bbt` or `econet,bmt`. None is present, so no ops are replaced, `en75_bmt` `init()` never runs and no table is written. **[V]**
2. **spinand core** (`spinand_probe` → `spinand_init` → `spinand_init_flash`, `nanddev_init`):
   - The only flash commands are ID read, cfg/feature register reads and writes, and the manufacturer init. The register writes are OTP-enable off, ECC enable and `spinand_lock_block(BL_ALL_UNLOCKED)`. These are volatile status/feature registers, not array program or erase.
   - `nanddev_bbt_init()` only allocates an in-RAM bitmap. SPI-NAND has no on-flash BBT.
   - Program (`spinand_write_page` → `PROG_EXEC 0x10`) and erase (`spinand_erase` → `0xD8`) are reached only through `mtd->_write_oob`, `_erase` and `_block_markbad` (`spinand_markbad`).
   - The Winbond W35N VCR write is a volatile config register and is used only for octal parts.
   - **[V]** No code path calls those at init.
3. **SPI controller** (`spi-airoha-snfi`, `airoha,en7581-snand`): `airoha_snand_probe()` only maps registers, enables the clock and runs `airoha_snand_nfi_init()` (controller registers). It sends flash opcodes only on behalf of spi-mem ops. **[V]**
4. **MTD core:**
   - `ofpart` sets `mask_flags |= MTD_WRITEABLE` for `read-only` (ofpart_core.c:168).
   - `mtd_erase`, `mtd_write_oob` (so also `mtd_write`), `mtd_writev`, `mtd_panic_write` and `mtd_block_markbad` all return -EROFS without `MTD_WRITEABLE` (mtdcore.c:1475/1835/2505/1643/2428).
   - `CONFIG_MTD_PARTITIONED_MASTER` is not set, so no writable whole-chip MTD is exposed.
   - `MTD_OOPS` and `PSTORE` are off. `MTD_VIRT_CONCAT` needs an `mtd-concat` node, and there is none. `MTD_SPLIT_SQUASHFS_ROOT` / `MTD_ROOTFS_ROOT_DEV` act only on a partition named `rootfs`, which this DTS doesn't define.
   - **[V]**
5. **UBI (the one real risk):**
   - OpenWrt pending patch 490 auto-attaches the MTD named `ubi` or `data` at late_initcall when `CONFIG_MTD_ROOTFS_ROOT_DEV=y` (it is). Stock `data` holds a UBI image, so it would be attached. It would attach read-only (build.c:754, "write-protected, attach in read-only mode"), so it still couldn't write.
   - Even so, the test image passes `ubi.mtd=g2425g-test-no-ubi`. `ubi_init_attach()` then logs "cannot open mtd g2425g-test-no-ubi" and continues (built-in UBI), and auto-attach is skipped because `mtd_devs != 0`.
   - So there is no UBI device, no ubiblock, and `ubihealthd` finds nothing to scrub. **[V code]** Confirm "UBI error: cannot open mtd" and the absence of "auto-attach" in the first boot log **[O]**.
   - The mtd3 `rootfs` partition is left out on purpose. On stock its size is dynamic and unaligned (0x1e69def). Naming an MTD `rootfs` also triggers OpenWrt's root-dev and squashfs-split logic.
6. **Userspace in the initramfs:**
   - No mount_root (INITRAMFS=1).
   - No block-mount/fstab, uboot-envtools or mtd write calls in any boot script. The econet `09_mount_factory_data` is limited to huawei.
   - `en75_chboot` exists in /sbin, but only runs if invoked by hand.
   - `sysupgrade` is refused by `platform_check_image`. ubi-utils are installed (DEFAULT_PACKAGES) but run only if invoked by hand.
   - These are still writes a person could make by hand. They would also fail with -EROFS because every partition is read-only. **[V]**

## 5. Image layout and how it was proven

Recipe: `kernel-bin | append-dtb | tclinux-free-bootbase-jump | check-size 7480k | lzma-no-dict -lc3 -lp0 -pb2 | tclinux-hdr2`
- The LZMA props are 0x5d with an 8 MiB dictionary, the same as the stock kernels. The OpenWrt default `lzma` gives 0x6d, which was changed to remove one variable.
- The jump stub word is `00 80 00 08` (`j 0x80020000`), followed by zeros up to 0x1e000. The payload equals stub + `vmlinuz.bin-initramfs` + DTB byte-for-byte **[V]**.

Header (0x118 bytes, LE; all bytes not listed are 0 **[V]**):
```
00000000: 4844 5232 1801 0000 a0ce 6f00 041f ac7f  HDR2  hdr_len=0x118  total=0x6fcea0  crc=0x7fac1f04
00000010: 4f70 656e 5772 742d 6732 3432 3567 2d74  "OpenWrt-g2425g-t
00000020: 6573 7400 0000 0000 ...                    est"
00000050: 88cd 6f00 0000 0000                      kernel_len=0x6fcd88  rootfs_len=0
0000007c: 0020 0080                                load_addr=0x80002000
0000009c: 0000 0000                                trailer_len=0
```
`tools/hdr2.py` `parse()`/`crc_calc()` on the built image gives:
- magic HDR2, hdr_len 0x118
- total_len equal to the file size and to 0x118+kernel_len
- CRC PASS
- LZMA stream ends exactly at total_len, and the decoded size matches the declared size **[V]**

Proof of the header builder against stock (`tclinux-hdr2.py` imported as a module, python3 -I):
- Slot A (`mtd2_linux.bin`) was rebuilt from its own kernel, rootfs and trailer segments with its version and load address. The 0x118 header and the whole image `[0:total_len]` are **byte-identical** to the backup **[V]**.
- The kernel-only rebuild of slot A (rootfs_len=trailer_len=0) parses with `tools/hdr2.py`:
  - magic, hdr_len, version, kernel_len (0x3960f9) and load_addr equal stock
  - total_len = 0x118+kernel_len = file size
  - CRC valid
  - kernel bytes at 0x118 identical **[V]**

Loader cross-check (mtd0 bootram, LZMA @0x20000, base 0x83fb0000, disassembled with the toolchain objdump):
- The slot-B path reads u32 @0x2280000+0x50, adds 0x10000 and masks to 64 KiB, reads that length from 0x2280000+0x118 and LZMA-decompresses it. The image_oflt path at 0x4480000 does the same.
- That path does not reference the trailer. This matches the task's description of the loader **[V code]**.
- Whether stage 1 always runs the mtd0 bootram, rather than a slot-tail copy, is **[I]**. Stage-1 strings (`bootram.img`, `lzma decompress boot.img error, overlap bootram image`) point to mtd0.

Size notes:
- The first build, with kmod-usb3 and wpad-basic-mbedtls, made a 7,783,729 B payload, which is over 7,659,520 B. The fix was to drop `kmod-usb3` and the default `wpad-basic-mbedtls` (`-wpad-basic-mbedtls` in DEVICE_PACKAGES).
- `kmod-mt7603`, `kmod-mt7615e`, `kmod-mt7663-firmware-ap` and `iw` are kept, so the radios still probe. They can't run an AP without wpad, which doesn't matter because they are disabled.
- USB has no driver in this image. The usb LED's `usbport` trigger is just absent.
- The stock kernel's LZMA header declares 10,819,584 B unpacked, so this bootloader's real buffer is larger than 7480k **[V size field; I limit]**. The 7480k check is conservative.

## 6. Rebuild
```
cd ./openwrt
git checkout nokia-g2425g
ln -sfn ../configs/files files            # test overlay (static .254, no DHCP, key-only SSH, Wi-Fi off)
cp ../configs/g2425g-test.diffconfig .config && make defconfig
make -j$(nproc) download && make -j$(nproc) > ../build-g2425g.log 2>&1
cp bin/targets/econet/en7528/openwrt-econet-en7528-nokia_g-2425g-initramfs-kernel.bin ../images/g2425g-slotb-test.trx
```
A `.config` edited in place keeps old `=y` selections. Regenerate it from the diffconfig as shown.

## 7. Not verified / open (relevant to "fails to boot → other slot")
- **Slot fallback is not provided by this image.**
  - Recovery relies on the stock bootloader's flag logic (boot_fail_num, threshold 9 per the G-140W-C PR **[I]**, field order **[I]**). It has not been read from code for this unit.
  - The image never writes flag/flagback, and nothing clears boot_fail_num.
  - Whether the bootloader counts a boot as failed, and switches back to image0, depends on how the flags are set when slot B is selected. That is the flashing step.
  - The banner line "reboot returns to stock" holds only if slot B is selected for one boot and not committed.
- **No watchdog driver** (`WATCHDOG_CORE` off; upstream has no EN7528 WDT).
  - `panic=5` reboots on a kernel panic.
  - A hang before or after the kernel starts (bad LZMA, wrong RAM range, driver lockup) needs a power cycle. It is unknown whether the bootloader leaves a hardware watchdog armed.
- The HDR2 `version` string "OpenWrt-g2425g-test" doesn't match the flag's stored image1 version (`3FE49362IJJK06`). It is unknown whether the bootloader compares them (PORT_PLAN M0 item (i)).
- Not RAM-boot tested. The owner's rule is that a RAM boot comes before any flash write. This image's `vmlinuz.bin-initramfs` + DTB, the payload after the 0x1e000 stub, is the same kernel that `xmdm 80020000` + `jump 80020000` would load.
- NAND chip ID and ECC behaviour on this unit: unknown until the first boot log.
- Physical checks still to do: LED polarity and colours, GPIO1/22 WLAN meaning, reset GPIO0, LAN2/LAN3 labels.
- The PCIe RC0 Gen1 retrain hang (#26737) was not checked for MT7603 on RC0. The community unit RAM-booted with the same layout.

## Update 2026-12-01 (main session)

### Stock bootram trailer is required
The bootbase in mtd0 does not load the kernel itself. It picks the slot, LZMA-unpacks that slot's trailer to
0x81f00000 without any checks, and jumps there. The trailer is the stock "bootram"; it sits at
0x118+kernel_len+rootfs_len and its length is hdr[0x9c]. The bootram then loads the kernel (see
bootloader-slot-logic.md). A slot image without a trailer hangs.
`tools/add-bootram.py` appends the stock trailer, taken from the owner's slot-A backup (IJJK17), and rewrites
total_len, trailer_len and the CRC. The output is `images/g2425g-slotb-test-bootram.trx`. That file contains
Nokia code, so it stays local (images/ is gitignored).
`slotwrite` and `bootflag oneshot-slot1` now refuse images without an LZMA trailer. There are 110 host tests.

### Early SSH, an owner requirement for every image
- `configs/files/lib/preinit/15_early_ssh` starts key-only dropbear on :22 in preinit, right after preinit_ip,
  so before the failsafe wait, init and netifd. It is not managed by procd and runs for the whole boot.
- Preinit IP is 192.168.1.254, so failsafe no longer uses the UDM's .1. In preinit only **LAN1** has the address.
- The procd dropbear runs on :2222. `/etc/rc.local` restarts :22 if it has died.
- There is a gap of a few seconds while netifd moves .254 onto br-lan.

### Built from upstream main 1887aaf819
Image sha256 (with bootram): see images/g2425g-slotb-test-bootram.trx.sha256.
