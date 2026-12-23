# DTTOS-wrt-main

The shared source of DTTOS, the firmware with the Cortex web UI for routers
with the EcoNet EN7528 chip. The OpenWrt base and patches, the packages, the
web UI version ([luci-cortex](https://github.com/dtechterminal/luci-cortex)
pin) and the build live here. Each router has a small repository of its own
with only what is different on it.

| Router | Repository | State |
|---|---|---|
| Nokia G-2425G | [g2425g-openwrt](https://github.com/dtechterminal/g2425g-openwrt) | released; still builds from its own copy, moves here last |
| DASAN H660GM-A | dttos-h660gm-a | builds from here; not tested on a router |
| Richerlink RH802W | dttos-rh802w | first build in progress; not tested on a router |

**No firmware is published here.** Get it from your router's repository.

How a change reaches the routers:

1. A change lands on `main` here and its tests pass.
2. Every router in `ci/children.tsv` marked `yes` is told, builds with the new
   parent, checks its image and publishes a pre-release.
3. A router's own change builds only that router.
4. Routers in use are offered a release only after it is signed and promoted.

A failed build publishes nothing, and that router stays on its last good
parent (`parent.lock` in its repository).

DTTOS is based on OpenWrt. OpenWrt is a registered trademark of Software
Freedom Conservancy. DTTOS is not affiliated with or endorsed by OpenWrt or
Software Freedom Conservancy.

> Everything below is still the Nokia G-2425G's page. It moves out with the
> Nokia. Its install commands are for that router only.

---

# OpenWrt for the Nokia G-2425G

[![Latest release](https://img.shields.io/github/v/release/dtechterminal/g2425g-openwrt?include_prereleases&sort=semver)](https://github.com/dtechterminal/g2425g-openwrt/releases/latest)
[![release build](https://github.com/dtechterminal/g2425g-openwrt/actions/workflows/release.yml/badge.svg)](https://github.com/dtechterminal/g2425g-openwrt/actions/workflows/release.yml)

OpenWrt (Linux 6.18) for the Nokia G-2425G-A, with Cortex, a UniFi-style web UI. It installs into
the box's second firmware slot. Stock stays in slot A, and the box goes back to it by itself if
OpenWrt fails to boot.

> **Experimental.** It works as a router or access point, and since v2026.12.9 it can run the
> Internet over GPON fibre itself, without the ONT. Fibre works on Tata Play Fiber (Nokia OLT, PPPoE),
> tested by us, and on Airtel and JioFiber (IPoE, VLAN 1015), reported by users. Since v2026.12.19 fibre traffic runs through the
> hardware NAT engine in both directions ([details](notes/research/gpon.md#133-o5-omci-data-path-and-pppoe-gpon-works-end-to-end-2026-12-05-1900-2230)).

## Why this firmware

| | Stock Nokia | Other OpenWrt ports | This firmware |
|---|---|---|---|
| Install | — | ❌ UART RAM boot only, no partition map | ✅ from the stock shell, no UART; slot B, stock kept |
| Bad boot | — | — | ✅ one-shot trial, falls back to stock |
| Images and updates | ISP-managed | ❌ not in OpenWrt; no flash image | ✅ releases, sysupgrade, in-UI notices |
| Linux | 3.18.21 | EN7528 on snapshots only | ✅ 6.18 LTS, OpenWrt main |
| Root, open source | ❌ needs config-file tricks | root; the repo has no licence | ✅ GPL-2.0, TR-069 optional (off) |
| Web UI | ✅ Nokia UI | ❌ none | ✅ Cortex, UniFi-style |
| SQM/cake, WireGuard, adblock | ❌ | ❌ | ✅ |
| Wi-Fi | ✅ | 🧪 WPA2, 2.4 GHz uncalibrated | ✅ WPA3, mainline mt76 |
| Board LEDs and buttons | ✅ | ❌ LEDs unmapped | ✅ |
| Offload | ✅ hardware NAT, QoS | ❌ | ✅ hardware NAT (turns itself off if it gets stuck), flow offload, crypto engine |
| Phone port (FXS) | ✅ ISP-provisioned | ❌ | 🧪 SIP (IPv4 and IPv6); voice firmware copied from your own stock slot, Asterisk as a one-click add-on |
| GPON fibre | ✅ | ❌ | 🧪 PPPoE (Tata Play Fiber, Airtel) and IPoE (JioFiber) over GPON; hardware NAT both ways; laser calibration restored after a power cut |

Details: [the community port](notes/research/community-port.md), [upstream OpenWrt](notes/research/upstream-openwrt.md).

## Screenshots

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dashboard-dark.png"><img src="docs/screenshots/dashboard-light.png" alt="Dashboard" width="720"></picture>

*Dashboard: throughput, internet latency and speed test.*

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/client-drawer-dark.png"><img src="docs/screenshots/client-drawer-light.png" alt="Clients with an open client drawer" width="720"></picture>

*Clients, with the client drawer.*

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/icon-picker-dark.png"><img src="docs/screenshots/icon-picker-light.png" alt="Device icon chooser" width="720"></picture>

*Device icon chooser.*

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/topology-dark.png"><img src="docs/screenshots/topology-light.png" alt="Topology" width="720"></picture>

*Topology.*

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/ports-dark.png"><img src="docs/screenshots/ports-light.png" alt="Ports" width="720"></picture>

*Ports.*

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/insights-dark.png"><img src="docs/screenshots/insights-light.png" alt="Insights" width="720"></picture>

*Insights: traffic by application.*

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/wifi-dark.png"><img src="docs/screenshots/wifi-light.png" alt="WiFi settings" width="720"></picture>

*WiFi settings and channel plan.*

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/zones-dark.png"><img src="docs/screenshots/zones-light.png" alt="Firewall zones and policies" width="720"></picture>

*Firewall zones and policies.*

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/phone-dark.png"><img src="docs/screenshots/phone-light.png" alt="Phone port settings" width="720"></picture>

*Phone port (FXS) and SIP account.*

<picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/update-popup-dark.png"><img src="docs/screenshots/update-popup-light.png" alt="Update Available popup" width="720"></picture>

*Firmware update with its changelog.*

<p><picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/dashboard-phone-dark.png"><img src="docs/screenshots/dashboard-phone-light.png" alt="Dashboard on a phone" width="240"></picture> <picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/client-drawer-phone-dark.png"><img src="docs/screenshots/client-drawer-phone-light.png" alt="Client drawer on a phone" width="240"></picture> <picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/update-popup-phone-dark.png"><img src="docs/screenshots/update-popup-phone-light.png" alt="Update popup on a phone" width="240"></picture></p>

*On a phone.*

Demo data. [How these are made](https://github.com/dtechterminal/luci-cortex/blob/main/tools/ui/screenshots.py).

## Hardware

| | |
|---|---|
| SoC | EcoNet EN7528, MIPS 1004Kc, 2 cores / 4 threads, about 900 MHz |
| RAM | 256 MiB DDR3 |
| Flash | 256 MiB SPI NAND, two firmware slots |
| Ports | 4× Gigabit LAN, GPON fibre, 1 phone port (FXS), 1 USB |
| WiFi | 2.4 GHz MediaTek MT7603E (802.11n), 5 GHz MediaTek MT7663 (802.11ac, up to 80 MHz) |

More in [notes/research/board-hardware.md](notes/research/board-hardware.md).

## What works

| | |
|---|---|
| 4× Gigabit LAN, Wi-Fi 2.4 + 5 GHz (WPA3) | ✅ |
| Safe install to slot B, automatic fallback to stock, sysupgrade | ✅ |
| Cortex UI, speed test, latency monitor, update notifications | ✅ |
| SQM, WireGuard, adblock-fast, UPnP, DDNS, bandwidth monitor | ✅ |
| Phone port (FXS) and SIP | 🧪 two buttons in Settings › Phone, then your SIP account, see [Phone port](#phone-port-fxs) |
| GPON / fibre | 🧪 Internet over fibre (PPPoE), starts at boot, hardware NAT, [notes](notes/research/gpon.md) |

## Install

You need a root shell on the stock firmware, but no UART
([how to get one](notes/install-guide.md#1-get-a-root-shell-on-the-stock-firmware)).

1. **Back up** every flash partition to your PC ([commands](notes/install-guide.md#2-back-up-everything-first)).
   They hold your box's serials and calibration data. Don't share them.
2. **Run the installer** on the stock shell. It checks the box and refuses anything unexpected. It writes
   slot B only and asks before writing and before rebooting. The PC helpers log in to the stock
   firmware for you (telnet first, then SSH): have the stock login (usually `ONTUSER`) and its
   password ready.

   **Stock running from slot B?** After an ISP firmware update, stock can run from slot B
   (`/proc/mtd` then shows `mtd2 "image0"` and `mtd3 "linux"`). The installer recognises
   this, checks that slot A still holds a valid stock image, and offers to make slot A the
   default again and restart. Run the installer (or the PC helper) again after that restart.
   Unplug the fibre first, so the provider can't push its firmware back into slot B.

<!-- one-liner:begin (ci/build.sh readme) -->
Release **v2026.12.54**. On the stock firmware's root shell, with internet:

```
cd /tmp && curl -kfsSLo i.sh https://github.com/dtechterminal/g2425g-openwrt/releases/download/v2026.12.54/install.sh && echo "1793ab726bf30e53fb611cedb283bca6c3e12d689afba5811378f3ec33d397ab  i.sh" > i.sum && sha256sum -c i.sum && sh i.sh
```

Without internet on the stock firmware, on a Linux or macOS PC on the box's LAN:

```
curl -fsSL https://github.com/dtechterminal/g2425g-openwrt/releases/latest/download/install-from-pc.sh | sh
```

On a Windows PC on the box's LAN, in PowerShell (the PC needs internet, the box doesn't).
One run does everything and always installs the latest release:

```
irm https://github.com/dtechterminal/g2425g-openwrt/releases/latest/download/install-from-pc.ps1 | iex
```
<!-- one-liner:end -->

3. **Keep it.** Open `https://192.168.1.254/`, log in as `root` (no password), set a password and
   click **Keep OpenWrt** within 15 minutes. Otherwise the box returns to stock by itself.

**Safety:** slot A (stock), the bootloader and the per-unit partitions are never written. The first
boot is a one-shot trial, and after 9 failed boots in a row the box returns to stock.

Updates come through Settings › System › Firmware. **Return to stock** is on the same page.
New releases also carry `SHA256SUMS.sig`: the owner's signature of `SHA256SUMS`, made off GitHub
with two keys, Ed25519 and the post-quantum ML-DSA-65 ([release pipeline](notes/release-pipeline.md)).

**On fibre, unplug it before you go back to stock.** While the stock firmware runs with the fibre
connected, your provider can push its own firmware into slot B and wipe OpenWrt. Plug it back in
once you are on OpenWrt again.

## More

- [Install guide](notes/install-guide.md): manual install, updating, going back to stock, building
  from source, recovery, repository layout.
- [Notes](notes/): bootloader, hardware, GPON, FXS.
- The Cortex web UI and its services live in [dtechterminal/luci-cortex](https://github.com/dtechterminal/luci-cortex), an OpenWrt feed
  pinned in `configs/feeds.conf`; UI changes go there, then bump the pin.
- Something not working? Settings › Management › **Report an issue** makes a report of the router's
  status and logs (fibre, internet, Wi-Fi, SSH, phone, hardware NAT, TR-069, system and kernel logs),
  hides addresses, phone numbers, user names, passwords and Wi-Fi names on the router, and opens a
  [GitHub issue](https://github.com/dtechterminal/g2425g-openwrt/issues) for it. Attach the
  downloaded file, after reading it.

### Fibre (GPON)

The box can replace your provider's ONT: plug the fibre into the box's fibre port, then in
Settings › Internet put the WAN on the fibre port and enter your provider's PPPoE login. The
fibre comes up at boot and registers again whenever the link
drops.

- Works on Tata Play Fiber (Nokia OLT, PPPoE on VLAN 4051), Airtel (PPPoE), and JioFiber
  (IPoE on VLAN 1015, dual-stack IPv4 + IPv6 PD); other providers may need work. IPv4 and IPv6
  run through the hardware NAT engine.
- The box uses its own GPON serial and password. Settings › Internet › Advanced can override
  them if your provider registered a different ONT.
- After a power cut the router reloads the optics' laser calibration from the box's own
  factory data; nothing is written to flash.
- It works with the box's usual optics: UX3320S0, and UX3320B1 (optics whose chip ID reads
  blank). With other optics Settings › Internet says so and the laser stays off.

#### JioFiber (IPoE on VLAN 1015)

JioFiber authenticates by the stock ONT's GPON serial, WAN MAC, and DHCPv4 options rather than
PPPoE. The setup wizard does it for you: in **Internet**, pick **Fibre (GPON)**, turn on
**Replacing a fibre box** and **It is a JioFiber box**, and enter the MAC address from the old
Sercomm box's label (e.g. `JCOW414`). The router works out everything below from it.

Optionally, the same step also takes the old box's serial number and its TR-069 password
(on the old box in `/tmp/acs_passwd`). With them the router reports to Jio's TR-069 server
(ACS) as the old box, so Jio can set up the phone line; it never applies the ACS's Internet
settings or firmware. This part is untested (since v2026.12.49): please report how it goes.

The same by hand, for a sticker MAC `AA:BB:CC:DD:EE:FF`:

```sh
# 1. Clone GPON identity (SCOM + last 8 hex digits of sticker MAC, OUI = first 6)
uci set g2425g-gpon.identity.serial='SCOMCCDDEEFF'
uci set g2425g-gpon.identity.oui='AABBCC'
uci set g2425g-gpon.identity.hw_version='0001'
uci commit g2425g-gpon

# 2. Match WAN MAC on pon0 / pon0.1015 and set Jio BRAS DHCPv4 options (60, 61, suppress 12)
uci set network.pon0_dev=device
uci set network.pon0_dev.name='pon0'
uci set network.pon0_dev.macaddr='aa:bb:cc:dd:ee:ff'

uci set network.pon0_1015=device
uci set network.pon0_1015.type='8021q'
uci set network.pon0_1015.ifname='pon0'
uci set network.pon0_1015.vid='1015'
uci set network.pon0_1015.name='pon0.1015'
uci set network.pon0_1015.macaddr='aa:bb:cc:dd:ee:ff'

uci set network.wan.device='pon0.1015'
uci set network.wan.proto='dhcp'
uci set network.wan.hostname='*'
uci set network.wan.vendorid='AA:BB:CC:DD:EE:FF'
uci set network.wan.clientid='01aabbccddeeff'

# Use @wan so DHCPv6 starts after DHCPv4 comes up on boot
uci set network.wan6=interface
uci set network.wan6.device='@wan'
uci set network.wan6.proto='dhcpv6'
uci set network.wan6.reqaddress='try'
uci set network.wan6.reqprefix='auto'
uci commit network
```

If DHCPv4 receives `DHCP NAK` or stops replying right after swapping from the stock ONT (or after
trying without Option 60/61), keep the GPON laser off for ~5 minutes so Jio's BNG clears the old
session, then start `g2425g-fibre` again.

[GPON notes](notes/research/gpon.md).

### Phone port (FXS)

Settings › Phone, in this order:

1. **Copy the phone firmware from this router's stock firmware.** The voice chip's firmware
   isn't shipped; the router reads it from the stock firmware still in slot A, read-only.
2. **Install voice add-on (about 7 MB).** Asterisk is downloaded from this release, checked
   and installed. A firmware update removes it; with the phone service on, the router
   installs the new release's add-on by itself once it is back online.
3. **SIP Accounts › Add Account** with your provider's registrar, user and password, then
   turn on the phone service. IPv6-only registrars (Airtel, for one) work: IP Version is
   automatic.

   If your provider runs voice on its own connection (a separate VoIP VLAN next to the
   internet one), add that VLAN as an interface and pick it under Phone service controls ›
   **SIP Interface**: accounts then register from that interface's address.
4. **Web phone (optional).** Turn on Settings › Phone › **Web Phone** to use a browser on
   your network as an extension of the phone service. A dial pad then appears at **Web Phone**
   in the menu and makes and answers calls with the browser's microphone and speaker; incoming
   calls ring the phone port and every open Web Phone tab at once. It needs the voice add-on of
   this release (for secure media), and the first time you must accept the router's certificate
   on its secure port.

**Codecs** are chosen by provider unless you pick them yourself (Settings > Phone > account >
Codecs): Jio and Airtel get AMR-WB, then AMR-NB, then G.711 (EVS first when it is installed);
Tata Play Fiber gets G.711 only; any other provider AMR-WB, AMR-NB, G.711.

> **Codec licensing.** The voice add-on includes AMR-NB and AMR-WB for IMS voice. AMR-WB
> uses the OpenCORE decoder and VisualOn's encoder (both Apache-2.0). EVS is not in the add-on
> (only Jio offers it so far, and it needs 4 MB of flash); packages/evs-fx builds it from
> 3GPP's published fixed-point reference code, which carries no licence text of its own.
> Patent-pooled audio codecs (such as AMR, AMR-WB and EVS) may require a licence in some countries; you
> are responsible for any codec licensing that applies to your use.

Details and the shell equivalents: [Phone port guide](notes/install-guide.md#phone-port-fxs).

## Credits

- The OpenWrt `econet` target and its maintainers (EN751221/EN7528 support).
- [bhvym-sudo/openwrt-port-dev-nokia-G-2425G-a-](https://github.com/bhvym-sudo/openwrt-port-dev-nokia-G-2425G-a-): the first G-2425G RAM-boot port and its hardware notes.
- [rajkosto's nokia-router-cfg-tool](https://gist.github.com/rajkosto/e2b2455d457cc2be82dbb5c85e22d708) (based on [0x41.cf's work](https://0x41.cf/reversing/2019/10/08/unlocking-nokia-g240wa.html)): Nokia config backup decryption.
- [Sirherobrine23/airoha_voip](https://github.com/Sirherobrine23/airoha_voip) and [airoha_kernel](https://github.com/Sirherobrine23/airoha_kernel): the FXS/voice and GPON driver bases.
- Google Sans font (OFL; "Google Sans" is a trademark of Google LLC), Lucide icons (ISC).

The Cortex UI is inspired by the layout and interaction style of UniFi Network. It
contains no Ubiquiti code. Device pictures are product photos that your browser loads
from Ubiquiti's public device catalog (static.ui.com), as UniFi does, and can be turned
off in Settings; none are bundled in the firmware. This project is not affiliated with
Ubiquiti or Nokia.

## Notice

Nokia and the Nokia logo are trademarks of Nokia Corporation. This project is not
affiliated with or endorsed by Nokia; the logo is used only to identify the hardware it
runs on. The file is
[`luci-theme-cortex/htdocs/luci-static/cortex/brand-logo.svg`](https://github.com/dtechterminal/luci-cortex/blob/main/packages/luci-theme-cortex/htdocs/luci-static/cortex/brand-logo.svg) in luci-cortex, the 2023 wordmark
from Wikimedia Commons: <https://commons.wikimedia.org/wiki/File:Nokia_2023.svg> (listed
there as public-domain text, but trademarked). A logo uploaded under Settings › System ›
Appearance replaces it on that router.

OpenWrt logo © OpenWrt project, CC BY-SA 4.0, source:
<https://commons.wikimedia.org/wiki/File:OpenWrt_Logo.svg>. The login page shows it
([`luci-theme-cortex/htdocs/luci-static/cortex/openwrt-logo.svg`](https://github.com/dtechterminal/luci-cortex/blob/main/packages/luci-theme-cortex/htdocs/luci-static/cortex/openwrt-logo.svg), Inkscape metadata
removed) in the "White & Blue" colourway of OpenWrt's
[logo usage guidelines](https://openwrt.org/_media/docs/guide-graphic-designer/openwrt-logo-usage-guidelines.pdf).

## License

GPL-2.0-only, the same as OpenWrt, unless a file or package says otherwise. Packages that
ship third-party data or assets carry their own licence files. No vendor firmware or blobs
are included: the FXS firmware is copied from your own box's stock firmware ([Phone port](#phone-port-fxs)).
