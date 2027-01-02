# The USB port: one use at a time

A router has one USB port, and one device in it has one use. Only with a USB
hub and several devices do uses run side by side, each device with its own.
The rule is kept by the router: luci-cortex `packages/cortex-usb`, module
`cortex.usb`. The page (Settings > USB) only shows what it says.

## What the images can do

All four routers (Nokia G-2425G, H660GM-A, MT41P, RH821GWV-DG) have one USB
port and the same two uses, from the shared package list:

| Use | Drivers | Settings |
|---|---|---|
| Internet: a phone with USB tethering, an iPhone with Personal Hotspot, a modem or pocket router that looks like a network card | `rndis_host`, `cdc_ether`, `cdc_ncm`, `huawei_cdc_ncm`, `ipheth` with usbmuxd | Settings > Internet |
| Storage: drives, sticks, card readers (ext4, exFAT, FAT, NTFS) | `usb-storage`, `uas` | Settings > USB |

The router offers a use only when one of its drivers is in the running kernel.

Not there, and not offered:

- printers and serial adapters;
- modems that need QMI or MBIM (most bare LTE and 5G modules): no driver;
- modem sticks that first show up as a CD with Windows software: no
  usb_modeswitch. The router sees a drive;
- dial-up with AT commands;
- the files on a phone. Phones offer them over MTP, which the router can't read.

Tethering has to be switched on in the phone. The router can't do that.

## How a use is chosen

- The kind of device decides. Where a device offers both, the Internet goes
  first: nobody switches tethering on for the files.
- A person can choose the other use. The router remembers that for this device
  (`/etc/config/cortex-usb`, the last 16).
- A phone with several functions, or a modem with a card reader and a hub
  inside, is one device. So is a single device on a hub.
- A device of another kind in the same port gets its own use. What was set for
  the one before stays, and is there again when that one comes back.
- What a device offers besides its use is switched off in the kernel
  (`authorized` of its interfaces). Before that, its files are closed: shares
  stop, drives are unmounted, encrypted drives are locked. When something is
  still in use, or the router keeps its own apps on that drive, nothing changes
  and the page says why. Nothing is ever formatted or erased by this.
- Of two devices for the Internet, the first is used (`usbwan`). The second
  takes over when the first is unplugged.

After an update: a modem whose card reader was in use becomes Internet only.
Its card is closed first. A person can choose Storage instead.

## To test on a router

None of this has run on a router. The tests on the PC use made-up devices.

1. Nothing plugged in: Settings > USB shows the port and what it takes.
2. A stick: Storage, Ready. Settings > Internet has no USB connection.
3. Pull it, plug in a phone with tethering on: the open page changes by itself,
   the storage settings go, `ip link show usbwan` is there, the phone gives Internet.
4. An iPhone: the page says to tap Trust, then Connected.
5. A modem with a card in its reader: Internet. `/proc/mounts` has no card.
   Change to Storage: the card opens and the Internet through it stops. Change back.
6. The same while a PC copies a file from the card: the change is refused, and
   the copy goes on.
7. An encrypted card: it is locked by the change, and opens with its password later.
8. A hub with one stick looks like the stick alone. Add a phone: both are listed,
   both work at once.
9. Two phones with tethering on a hub: one is used. Pull it: the other takes over.
10. Restart with a modem plugged in: the chosen use is back.
11. On the RH821GWV-DG first look whether the port gives power at all.
