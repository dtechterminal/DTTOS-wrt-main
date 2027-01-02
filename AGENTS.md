# Working on DTTOS-wrt-main

Instructions for anyone, human or AI agent, who changes this repository.
This repo is what every DTTOS router shares: the image overlay
(`configs/files`), the packages (`packages/`), the OpenWrt patches, and the
Nokia G-2425G's installer and flash tools. The web UI and the `cortex-*` services
live in a separate repo, [luci-cortex](https://github.com/dtechterminal/luci-cortex),
pinned by commit in `configs/feeds.conf`. Its `AGENTS.md` has the UI rules.

## 0. This is the parent repository

DTTOS-wrt-main holds what every router shares. Each router has a child
repository (`ci/children.tsv`) with its `device/` directory and `parent.lock`.

- A change here that touches the firmware makes every `yes` child build and
  publish a pre-release. Think about every router, not only the Nokia.
- Anything true of one router only goes into that child's `device/`: packages
  to leave out (`DROP_PACKAGES`), files to drop, its own files and settings,
  and its board (`openwrt-patches/`, on top of ours) when OpenWrt has none.
  A router with another chip names its OpenWrt target, its image files and its
  own image check in `device.sh` (`TARGET`, `IMAGES`, `device_check_images`).
  More files for its release come from `device_bundle` there.
- Routers with the same chip have one kernel, one set of modules and one set of
  packages (`configs/kernel/<target>.packages`; now: the Nokia, the H660GM-A and
  the RH821GWV-DG). They are built once, then each router's image is put together in the
  same OpenWrt tree: `ci/all-routers.sh <child>...` on a PC, `image.yml` on GitHub.
  So a child's `openwrt-patches/` may change only its board (`dts`, `image`,
  `base-files`), and nothing in a package may ask which router it is for. The build stops
  when a router would get a kernel of its own, or has a package of another one.
- `.github/workflows/build-child.yml` (with `build-image.yml`) is the one release workflow. Children
  call it at `main`, so a mistake in it stops every router's releases.
  A child whose parent a person moves passes `parent: lock`: then it builds the
  commit in its `parent.lock`, not the newest.
- `gh workflow run image.yml --ref <branch>` builds the images of these three from a
  branch and publishes nothing. Do it before merging a kernel or OpenWrt bump.
- Cortex (luci-cortex without its kernel module) has releases of its own,
  which install without a restart: `.github/workflows/build-cortex.yml`, notes
  in `notes/release-pipeline.md`. A new pin or patch of it alone builds no
  firmware. A change that gives Cortex something new to use (a ucode module, an
  rpcd object, a package) raises `LEVEL` in `configs/files/lib/cortex/base`.
- `ci/children.sh affects` decides what counts as a firmware change. A new
  top-level directory that is not firmware must be added to its skip list.
- Nothing is released from this repository, and it gets no `v*` tags. The
  ones here are the Nokia's, from before the split.
- The shared config and files are the Nokia G-2425G's, the first router. Its
  child (g2425g-openwrt) has only its name, its README, install guide and
  release notes. Never rename that repository: installed routers refuse
  downloads from any other address.
- Section 2 is about the Nokia, the only router with a unit to test on.

## 1. Single source of truth

Every fact lives in one place: a list, a default, a limit, a path, a port,
a name, a table number, a regex or a helper. Everything else reads it from
there. Do not type it out a second time.

### Where facts live

| Kind of fact | Its one home | How other code reaches it |
|---|---|---|
| Voice: codecs, providers, regions, SIP/RTP/web phone ports and rules, expiry, call log, line and FXS names, Asterisk paths | `packages/g2425g-voice/files/voice.uc` (module `g2425g.voice`) | ucode: `import * as voice from 'g2425g.voice'`. Shell: `voice-paths.sh` (installed as `/usr/share/g2425g-voice/paths.sh`), which `ci/ssot.d/voice.sh` checks against `voice.uc`. Web UI: `cortex.voice status` (`catalog`, `cwmp`) |
| The router's country: `cortex.setup.country`. Every country field of the web UI starts with it, each radio has a copy, the tone region follows it until one is picked | `voice.uc` `COUNTRY_UCI`, `tone_region()`; `configs/files/etc/uci-defaults/94-g2425g-country` (all routers); in the web UI `cortex/country.js` | `ci/ssot.d/voice.sh` compares the first two. Test: `tools/test/country-apply` |
| TR-069: modes, inform interval bounds and default, connection-request port, ACS URL rule, identity sources, state paths, provider presets (the JioFiber ACS and the box it replaces) | `voice.uc` (`CWMP_*`, `cwmp_paths()`, `JIO_ACS`, `JIO_ONT`, `cwmp_preset()`) | `cwmp.uc`, `cwmp-dm.uc`, `cwmp-render.uc` and the init import or source them. The web UI gets them in `cortex.voice status` |
| Voice VLAN routing table | `g2425g-cwmp` `cwmp.uc` `voip_table()` | omci uci-defaults call it with `ucode -e` |
| IMS: profiles, hand-off file, contexts, Jio hosts and ASNs | `voice.uc` (`PROVIDERS`, `IMS_*`) and `g2425g-ims/files/ims-profiles.json` | `g2425g-ims` imports `g2425g.voice` |
| Fibre: netdev `pon0`, driver and sysfs paths, kernel modules, dBm conversion | `packages/g2425g-gpon/files/gpon.sh` and `cortex.gpon` status | scripts source `gpon.sh`. The UI reads `cortex.gpon status` (e.g. `tx_power_dbm`) |
| Optics chips: which there are, how each is recognised, which registers our drivers may write, what is proven | `packages/g2425g-gpon/src/bosa-rx*.c` (every chip but the UX3320 and EN7571), explained in `notes/research/optics-chips.md` | `cortex.gpon status` (`optics`), `g2425g-gpon status`. Tests: `packages/g2425g-gpon/tests/test_optics.c`; against Nokia's own driver: `gpon/tools/optics_emu.py` |
| How much went through a line: `/sys/class/net/<dev>/statistics`, right also for what the hardware and the flowtable forward; devices that are not complete are in the driver's parameter `uncounted` | the kernel: `openwrt-patches/0097` (generic 710, econet-eth 127) and `gpon-onu-hw.c` | read the device's own counter, never add a second one to it. `notes/true-counters.md`. Test: `tools/test/true-counters` |
| WiFi factory EEPROMs: the `wifi-cal` block (offset, layout, cells) and where the EEPROMs come from (extfs, stock config UBI) | `configs/files/lib/g2425g/wifi-cal.sh` | `/lib/preinit/82_g2425g_wifi_cal` sources it. The device tree (patch 0052) and the flash tools are checked by `ci/ssot.d/hw-wifi.sh` |
| A 5 GHz power saved while the calibration was missing (3 or 0), back to Auto once; where the calibration in use came from (`wifical_source`) | `configs/files/etc/uci-defaults/95-g2425g-wifi-power`, `configs/files/lib/g2425g/wifi-cal.sh` | The power choices themselves are luci-cortex's (`cortex.wifipower`). Test: `tools/test/wifi-power` |
| System log on the flash: the folder, file names and limits on stock's `log` partition, and what is left alone there (stock's config backup) | `configs/files/usr/sbin/g2425g-logs` | `g2425g-logs list`, `show`, `read`, `before` (the web UI's Logs page and the issue report). Guard: `ci/ssot.d/kept-logs.tsv` |
| Room for apps on the flash: stock's `data` partition, the folders that go there, the list of apps to put back | `configs/files/usr/sbin/g2425g-apps` | `g2425g-apps status`, `list`; sysupgrade's hook `lib/upgrade/g2425g-apps.sh`. Guard: `ci/ssot.d/apps-storage.tsv` |
| Attaching stock's own UBI volumes (`log`, `data`) without formatting them | `configs/files/lib/g2425g/stock-volume.sh` | `g2425g-logs`, `g2425g-apps` and `g2425g-slots` source it |
| Updates into the slot that does not run: what each slot holds, the count of updates and its minimum, whether slot A is used at all (uci `slot_a`, off in releases), the person's yes, the kept copy of the phone port's two files (all on stock's `log` partition, folder `g2425g`) | `configs/files/usr/sbin/g2425g-slots` | `g2425g-slots status`; `g2425g.slot` status (`slots`); sysupgrade's `platform.sh` (patch 0090) calls `check`, `begin`, `write`. cortex-update writes its `ORDER` file. What a person chose beforehand (uci `keep_stock`) is `g2425g-slot.uc`'s. Guard: `ci/ssot.d/slots.tsv`. Test: `tools/test/other-slot` |
| The mark of an image that runs from both slots (`MARK_AB`) | `tools/flash/common.h` | shell: `g2425g_both_slots` in `lib/g2425g/bootflag.sh`. `ci/ssot.d/release.sh` checks the copies in patch 0090 (image, kernel) |
| WiFi default network (name, password from the label's serial) and what the WLAN and WPS buttons do | `configs/files/lib/g2425g/wifi.sh` | uci-defaults 99, hotplug `20-g2425g-wifi`, `rc.button/rfkill` and `rc.wps/40-wps_ap` source it. Test: `tools/test/wifi-buttons` |
| Status lights: what each one means, for every router. The wiring and the names are the router's device tree | `packages/g2425g-leds/files/g2425g-leds.sh` | A light that a router does not have is skipped. Guard: `ci/ssot.d/voice.tsv`. Test: `tools/test/leds` |
| Whose logo and photo the web UI shows | `maker.json` beside the pictures: the Nokia's in luci-theme-cortex, another router's in its `device/files/www/luci-static/cortex` | `header.ut` alone reads it (`configs/feed-patches/cortex/210-makers-look.patch`); pages ask `<html data-maker data-logo data-photo>`. Guard: luci-cortex `tests/ssot`. Test: `tests/brand` there |
| mDNS between networks (devices find each other across VLANs): off at first, which networks, the firewall rule of each zone, which goes with the switch | `/etc/config/mdns_repeater` and the start script of `mdns-repeater`, both from `configs/feed-patches/packages/120-mdns-repeater-networks.patch` | The web UI (Settings > Networks) writes `enabled` and `network` only, and hides the setting where the file has no `enabled`. The rules are not in the firewall's settings: fw4 reads them from the service. Guard: `ci/ssot.d/mdns.tsv`. Test: `tools/test/mdns-networks` |
| Factory reset: what is erased, when it must wait, the address, DHCP and WiFi afterwards, and the check at the next start | `configs/files/usr/sbin/g2425g-reset` (the address itself: `CONFIG_TARGET_PREINIT_IP`) | `rc.button/reset`, `/sbin/firstboot` (LuCI's page, TR-069) and ubus `g2425g.reset` run it. The web UI asks `g2425g.reset status`. Test: `tools/test/factory-reset`. Guard: `ci/ssot.d/factory-reset.tsv` |
| The kernel of a chip, shared by its routers: its options are the shared config's (`configs/g2425g-test.diffconfig`), its modules those and `configs/kernel/<target>.packages`, which has what another router needs on top | `ci/build.sh` `shared_kernel` | every build compares its own kernel options with these. The built tree on GitHub: `ci/shared-tree.sh`. Guard: `ci/ssot.d/shared-build.tsv`. Tests: `tools/test/shared-kernel`, `shared-tree`, `board-patches` |
| Release: repo slug, tag format, asset names, notes heading, tools list | `ci/build.sh` and `voice-addon.sh` (on the router: `cortex-update.settings.repo`) | checked by `ci/ssot.d/release.*` and `ci/build.sh lint` |
| SSH key exchange the image's dropbear must offer (post-quantum ML-KEM768 and sntrup761 hybrids, Curve25519 and DH group14 fallbacks) | `ci/build.sh` `SSH_KEX` | `configs/g2425g-test.diffconfig` selects each `CONFIG_DROPBEAR_*` symbol. `ci/build.sh` checks it in lint (diffconfig), prepare (`.config` after defconfig) and the image check (strings of the built `/usr/sbin/dropbear`). Guard: `ci/ssot.d/ssh.tsv` |
| Crypto engine (EIP-93): what its driver must do because the engine does not (compare the tag of every IPsec packet), ring and batch sizes, the promise `CRYPTO_TFM_REQ_DMA_QUIET` | the kernel patches in `openwrt-patches/0091` to `0096`, explained in `notes/research/hw-accel.md` §7 | IPsec and the network share use it through the kernel's crypto API. Test: `tools/test/eip93` (`test.sh` on a PC, `box/` on a router) |
| The IKEv2 VPN's firmware part: strongSwan's version is OpenWrt's package feed's; what of it is built, what of IPsec is in the kernel | `packages/ikev2-charon/Makefile`; `KernelPackage/ikev2` in `openwrt-patches/0098` | Settings, keys and page: luci-cortex `packages/cortex-ikev2`. Nothing runs or is loaded until somebody sets it up. Guard: `ci/ssot.d/ikev2.tsv`. Site-to-site tunnels use the same two packages. Notes: `notes/ikev2-vpn.md`, `notes/ipsec-site-to-site.md` |
| Encrypted USB drives, the firmware part: cipher, sectors, key derivation (`cryptdrive.c`), what is built of cryptsetup, the kernel's dm-crypt | `packages/cryptdrive` (libcryptsetup's version is OpenWrt's package feed's); `KernelPackage/cryptdrive` in `openwrt-patches/0099` | luci-cortex `packages/cortex-crypt` runs `/usr/libexec/cryptdrive` and has the rest: settings, the router's own keys, the page. Guard: `ci/ssot.d/usb-drives.tsv`. Notes: `notes/encrypted-usb-drives.md` |
| The USB port: which uses it has and their drivers, which use a plugged-in device gets, and how the others are switched off | luci-cortex `packages/cortex-usb` (`cortex.usb`) | The firmware only has the kernel modules (`configs/g2425g-test.diffconfig`). Notes: `notes/usb-port.md` |
| SQLite: its version is OpenWrt's package feed's, or `configs/sqlite.pin` (version, file, checksums) while sqlite.org has a newer one; build options `CONFIG_SQLITE3_*` in the diffconfig. One copy for everything, and only `cortex.store` (luci-cortex `packages/cortex-store`) opens a database | `ci/sqlite.sh` | `ci/build.sh prepare` puts the pin into the feed's package, and the image check looks for a second copy. Guard: `ci/ssot.d/sqlite.*`. Test: `tools/test/sqlite-pin` |
| Where a router keeps data: settings in uci, what is measured over time in `cortex.store`. A file of its own only for what must be read when little works (kept logs, slots, the way back, the apps list), what another program writes (the call log, Asterisk's), and keys | luci-cortex `packages/cortex-store/src/store.c` (`DEFS`); the files: the rows of this table that write them | luci-cortex `AGENTS.md` (Where data is kept), rule `kept-data` there |
| Host tools of the tests (ucode, fwtool, OpenSSL versions) | OpenWrt's own Makefiles at `ci/build.sh` `OPENWRT_BASE` | `.github/actions/host-tools` reads and builds them, for the CI here and in luci-cortex |
| Cortex updates (web UI and services, no restart): version, which packages, bundle and manifest, first firmware that has what they need | `ci/cortex.sh`. What the firmware offers: `LEVEL` in `configs/files/lib/cortex/base`; what Cortex uses: luci-cortex `packages/cortex-update/needs.tsv` | On the router: `cortex.bundle` (luci-cortex), `/lib/cortex/*`. Guard: `ci/ssot.d/cortex.tsv` |
| The way back of a Cortex update that failed or lost power | `configs/files/lib/cortex/undo` | `cortex-update` calls it; `/etc/init.d/cortex-recover` at every start. Test: `tools/test/cortex-install` |
| Release signature: format v1 header, size limit, algorithms (Ed25519 + ML-DSA-65), owner key directory, the luci-cortex keys path, the OpenSSL 3.5 container | `tools/release/lib.sh` (asset name `SIG_ASSET` in `ci/build.sh`) | `tools/release/*.sh` source it; `ci/build.sh lint` checks it against luci-cortex `update.uc` and `cortex-sigverify.c`; guarded by `ci/ssot.d/release.*` |

The guard rules are the complete index: `ci/ssot.d/*.tsv`.
Column 2 of each rule says where its fact lives. Read them before adding a
constant.

### How to add or change a fact

1. Look for the fact first: `grep -rn` its value across `packages/`,
   `configs/files`, `installer/`, `tools/` and `ci/`, and in luci-cortex too.
2. Put it in its home module and export it. If shell needs it, add it to
   that package's shell include (`voice-paths.sh`, `gpon.sh`) with an
   equality check in `ci/ssot.d/<topic>.sh`.
3. Values the web UI needs go out over RPC (the package's rpcd `status`).
   The UI ships separately, so it keeps a fallback for older firmware, and a
   host test checks that fallback against the router's value.
4. Add a guard rule so the copy cannot come back (next section).

### The guard: `ci/ssot.sh`

- `ci/ssot.d/<topic>.tsv` holds one rule per line, separated by TABs:
  1. the pattern (ERE)
  2. where the fact lives
  3. the files allowed to hold it (path suffixes, `|` or `,`)
  4. an optional scope (path globs, `,` or `|`)
  5. an optional sample copy

  An empty column followed by a filled one is written `-`.
- `ci/ssot.d/<topic>.plant` holds planted copies, one per line. Each must be
  caught (this is the self-test).
- `ci/ssot.d/<topic>.sh` holds equality checks, for facts that must stay
  written out in several files (patches, device tree, preinit shell). Each
  exits non-zero on drift.
- Run `sh ci/ssot.sh` before every commit. CI runs it on every push and
  pull request (`.github/workflows/test.yml`) and before release builds.
- It is the guard of every DTTOS repository: `sh ci/ssot.sh <checkout>` looks
  at another one. A child is checked with the rules every child shares
  (`ci/ssot.d/child`) and its own `ci/ssot.d`. Its CI runs them from `main`
  here (`.github/actions/child-test`), so a change to them or to `ci/ssot.sh`
  reaches every router: run it on each child's checkout first.

### Copies that are still duplicated on purpose

These are known duplicates. Each has a reason: either changing it without
testing on the router could cost the box, the phone line or the fibre
registration, or it needs the owner's decision. Until they are merged, **a
change to one copy must be made to every copy, and tested on a router**:

- Boot-flag words and the `show` parser: `configs/files/lib/g2425g/bootflag.sh`,
  `configs/files/usr/share/rpcd/ucode/g2425g-slot.uc`, `installer/install.sh`,
  `packages/g2425g-voice/files/g2425g-voice.run`, `tools/flash/bootflag.c`.
- Which slot runs: the kernel's partition parser (patch 0090, kernel patch 905) from the
  boot record, and `g2425g_running` in `bootflag.sh` from where `ubi` lies.
- The boot-healthy test: `g2425g-bootcount`, `g2425g-slot.uc`,
  `g2425g-fxs.init`, `g2425g-voice.run`, `ci/build.sh`.
- Flash slot names (`linux` = A, `image1` = B, `ubi-other` = the UBI of the slot
  that does not run) and the UBI offset:
  `tools/flash/common.h`, `kernelwrite.c`, `installer/install.sh`, `g2425g-slots`,
  `ci/build.sh`, patches 0002, 0005 and 0090. The 41.5 MiB slot size of the
  issue #72 layout (`SLOT_SIZE_415M`, read-only support): `common.h`,
  `common.c` (`procmtd_layout_415m`), `installer/install.sh`,
  `tools/flash/mkfixture.py` (`ci/ssot.d/release.sh` checks the copies).
- The `ri` factory record and its readers, and the `/proc/mtd` helper:
  `gpon-onu`, `omci` `identity.c`, `ims-identity.uc`, `cwmp-dm.uc`, and
  luci-cortex `cortex-hw.uc`, and `configs/files/lib/g2425g/wifi.sh`.
- ONU serial, PLOAM, LOID, hardware version and TR-069 OUI formats, and the identity
  checksum: `onu-identity.c`, omci `identity.c`, `g2425g-fibre.*`,
  `g2425g-gpon-onu.sh`, cwmp.uc `onu_override()`, and luci-cortex
  `cortex/set.js` (`gponIdFields`).
- PPE switch files and parameters (`/etc/econet-ppe*`): preinit
  `05_wait_lan`, `81_g2425g_ppe_latch`, the PPE watchdog, `96-g2425g-ppe`.
- FXS device-tree nodes, driver binding and DXS firmware names: the fxs
  dtsi, patch 0009, `g2425g-fxs.init`, `extract-dxs-firmware.sh`.
- The upstream ISP lookups stay separate (owner, 2026-12-08): Cloudflare in
  the UI's `cortex-isp`, Team Cymru in g2425g-ims.
  The UI asks Team Cymru in one case only (owner, 2027-01-02): for a line that
  is passed on to another router, with the first 32 bits of its IPv6 prefix, and
  40 where nobody is known for those (luci-cortex `isp.uc` `PART_BITS`).

The SIP account limit is one value: `voice.MAX_ACCOUNT_SECTIONS` (8, twice
`MAX_ACCOUNTS`), for both the web UI (cortex.voice) and TR-069 AddObject.

## 2. Safety on real hardware

- Test images go into **slot B only, with a one-shot boot**. Slot A keeps
  the working firmware. Never change the boot flags or slot A by hand.
- Slot A is written by one program only, `g2425g-slots` with `g2425g-kernelwrite`,
  and over the Nokia firmware only when the setting "Stock firmware" says "use its
  place" and a person started that one update (owner's decision, 2027-01-02). The bootloader reads slot A's first page at every start:
  while it is missing, a power cut leaves a router that only a serial cable can
  start. So that block comes last, and nothing else may write there. The router
  tests for it are in `notes/slot-updates-router-test.md`; until they have passed,
  the code may be in an image only switched off (`slot_a_on` in `g2425g-slots`): no
  update writes into slot A, and the web UI has no such setting. Only those tests
  switch it on, by hand, and no release before they have passed (owner, 2027-01-02).
- Every firmware must keep key-only SSH from preinit (port 22 on the LAN
  address).
- Never reload the PPE (hardware NAT) at runtime. It has wedged the router.
  Any guard script must end in `reboot -f` if the router loses LAN
  reachability.
- Do not change boot, flash, ONU identity or PPE code without a test on a
  router (see the list above).
- Do not run tools on the router with `--help` to learn what they do. Some
  start daemons. Read the source instead.

## 3. Tests

Run these before every commit, from the top of the repo:

```sh
export UCODE_HOST=<openwrt>/staging_dir/hostpkg   # host ucode (or CI's build)
export TMPDIR=<a scratch dir you own>
sh ci/ssot.sh
bash ci/test-lint.sh
for t in packages/*/tests/run.sh; do sh "$t" || echo "FAIL $t"; done
for t in tools/test/*/test.sh; do sh "$t" || echo "FAIL $t"; done
```

New shared modules need a host test. The tests stub `uci`, `ubus` and the
filesystem (see `packages/g2425g-voice/tests/stubs`). Never let a test reach
a real router, or the reboot of the PC it runs on: every test starts with
`tools/test/apart.sh`, which runs it in namespaces of its own (`ci/test-lint.sh`
checks that). A script that restarts the router takes the command from its test
(`RESET_REBOOT` in `g2425g-reset`), and restarts nothing when the test gives none.

ucode notes:
- Use ES modules (`import { x } from 'mod'`).
- No `\s \d \w` inside `[...]`; write `[ \t]` or `[0-9]`.
- musl caps regex repeats at 255.
- `^` and `$` match only the start and end of the whole text since the ucode
  of 2026-12-13; before, they matched at every line. For a line inside a
  text, split it into lines first, or write `(^|\n)`. That works on both.
- No NUL (`\0`) in a regex: that ucode refuses it. Use `rtrim(s, '\x00')`.
- A module imported from another package needs that package in `DEPENDS`
  and must be installed by its Makefile.

## 4. Data hygiene (this repo is public)

- No passwords, phone numbers, SIP domains, WAN addresses, serial numbers
  or real ISP account data. That covers code, fixtures, tests, notes and
  commit messages.
- Fixtures use documentation values only: `192.0.2.x`, `198.51.100.x`,
  `203.0.113.x`, `2001:db8::/32`, `example.net`.
- Scan the staged diff before every commit:

  ```sh
  git diff --cached | grep '^+' | grep -nE '[0-9]{10,}|192\.168\.56|172\.17\.|10\.255\.|100\.(8|9)[0-9]\.|2402:e280'
  ```

  Then add any provider-specific names or account ids you work with to that
  pattern.

## 5. Commits, pull requests, releases

- Branches are `ssot/<topic>`, `perf/<topic>`, `ui/<topic>`, `fix/<topic>` or
  `feat/<topic>`. Open one pull request per coherent topic. Never push to
  `main`. Merge with rebase (the history is linear).
- Commit messages have a short plain-English subject. The body says what
  moved where and why.
- Any change to a package's shipped files bumps that package's
  `PKG_RELEASE`, so routers that install packages one at a time see the
  update.
- After luci-cortex pull requests merge, bump the pin in
  `configs/feeds.conf` in its own pull request.
- `main` is protected on this repo, g2425g-openwrt and luci-cortex: every change goes through a pull
  request whose `test` check passes, merged by rebase. No force pushes.
- Every firmware change here builds a pre-release for each child by itself
  (owner's decision, 2026-12-23). No router is offered a pre-release.
- The Nokia's routers are offered one release a day (owner's decision,
  2026-12-21): the newest pre-release is tested, signed and promoted at
  14:00 IST. A fix is not promoted on its own; an urgent one (a regression
  that breaks routers) is the owner's call.
- Tags are made by the release workflow, in the router's own repository. For
  the Nokia it then opens a pull request there (branch `readme/<tag>`) with
  the README one-liner; merge it after the release is promoted.
- Signing (`tools/release/sign.sh`) and promoting (`promote=<tag>`) need
  the owner's keys, which never touch GitHub, so a tag only makes a
  pre-release that no router is offered. The owner signs and promotes, or
  the repo monitor does it after a passed router test (below).

### The repo monitor

A Claude bot (owner's decisions, 2026-12-16 and 2026-12-21) runs on the
owner's server and wakes on GitHub activity. It watches OpenWrt's main branch,
Linux 6.18 stable releases, and this repo's issues and pull requests. The owner gave it these powers, which override
the owner-only and router-test rules above for its own work:

- open pull requests (kernel and OpenWrt base bumps, issue fixes);
- keep the OpenWrt base at current `main` (owner's decision, 2026-12-22): at
  most one bump a day, together with the pins of OpenWrt's own feeds in
  `configs/feeds.conf` and the patches in `configs/feed-patches`. Its tools
  merge a bump only with a green full image build, and take a feed pin only
  when the commit is on that feed's own default branch;
- look once a day whether sqlite.org has a newer SQLite than we ship, and open a
  pull request with `configs/sqlite.pin` until OpenWrt's feed has it, then one
  that removes it. A person merges these (owner, 2027-01-02). When it cannot look, it says
  so;
- merge **its own** pull requests by rebase once the `test` check passes,
  even for boot, flash, ONU identity, PPE or base changes it could not test
  on a router (it says so in the pull request);
- router-test **its own** pull requests for fibre code that runs in userspace
  (`packages/g2425g-omci` without `kmod/`, the `cortex.gpon` status) on the
  owner's router, and merge them only after a pass on that exact commit
  (owner's decision, 2026-12-22): one a day, at night, backup first, and the
  release and settings always go back on afterwards. Its tools leave kernel
  modules, the laser driver, boot, flash and PPE pull requests to the owner's PC
  (upstream bumps excepted): when those crash, the router falls back to the
  stock firmware, which the bot can't log in to;
- ship one Nokia release a day (owner's decision, 2026-12-21): install the
  newest published pre-release on the owner's router with sysupgrade (settings
  kept, after a backup), check it comes back on that release with the fibre
  in O5 and SIP registered as before, and only then sign it with the
  owner's keys and promote it. A failed test stops the release and goes to
  the owner. The bot never holds the keys or the router login itself:
  root-owned tools on its server use them for these two steps only.

It never merges other people's pull requests, never pushes to `main`
directly, never force-pushes, never changes boot flags, slots or the PPE on
the router, and never signs a release that hasn't passed its router test.

## 6. Wording

Write plain words in user-facing text, commit messages and notes. Spell
things the way the UI does: "VoIP", "LAN 1", "WiFi", "Fibre".
