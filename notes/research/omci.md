# OMCI (ITU-T G.988) ONU side for the G-2425G: design, MIB, provisioning

Date: 2026-12-05. Package: `packages/g2425g-omci` (omcid + kmod-g2425g-omci). Offline work only: no router was
touched, nothing was flashed. Tags as in `gpon.md`: **[V]** verified (trace, code, build), **[I]** inferred, **[O]** open.
No per-unit values (serial, LOID, MAC, lock key) appear here or in the package.

Related: `gpon.md` §4 (identity in `ri`), §5 (how stock carries OMCI), §6 (WAN datapath plan, `pon0`), §12.6/§12.10
(RX bring-up), the identity-override section at its end; `voice-tr069.md` (g2425g-cwmp provision mode).
Parallel work: `packages/g2425g-gpon-onu` (PLOAM O1..O5, transmit-capable ONU module, written by another agent).

---

## 1. What exists

| piece | file(s) | state |
|---|---|---|
| daemon `omcid` (C, 41 KB stripped, no libs beyond musl) | `src/*.c`, `src/omci.h` | builds with the tree (`make package/g2425g-omci/compile`), host tests pass |
| user/kernel API | `src/include/g2425g_omci_uapi.h` | v1: RX + datapath description, no TX |
| kernel stub `/dev/g2425g-omci` | `kmod/g2425g-omci.c`, `kmod/g2425g_omci_kapi.h` | receive-only: `write()` = `-EPERM`, programs nothing |
| UCI apply | `files/omci-apply.uc` | reuses the g2425g-cwmp planner (`plan_isp`) |
| config, init, WAN hotplug | `files/g2425g-omci.{config,init,hotplug}` | `enabled '0'` by default |
| host tests | `tests/run.sh` (+ `unit.c`, `omci-sim.c`, `test_replay.py`, `test-apply.sh`) | see §9 |

Written from G.988 and the decoded trace only. No code was taken from the stock firmware. No open-source OMCI stack was
copied. The Sirherobrine `airoha_omci.c` integration (GPL-2.0-only) was read for its hook shape (an xmit-by-GEM-port
callback plus T-CONT/GEM set callbacks). Its OMCI core is not in that tree, and no code from it is used.

## 2. Architecture

```
 OLT --GEM(OMCC)--> GPON MAC (g2425g-gpon-onu, later) --g2425g_omci_rx()--> kmod-g2425g-omci
                                                                              | read()/poll()
                                                                            omcid
           MIB (me_defs.c / profile.c / mib.c), message engine (omci.c), swdl.c
                  |                       |                              |
          datapath.json (tmpfs)   ioctl FLUSH..COMMIT (kept only)   status.json, software.json
                  |
   /usr/libexec/g2425g-omci/apply --> g2425g.cwmp plan_isp --> network / firewall / igmpproxy
```

- **Transport is abstracted**. `omci_handle(ctx, frame)` takes one frame in; `ctx->out()` sends one frame out. `main.c`
  wires it to the character device. The tests wire it to stdin/stdout or memory.
- **Message set: baseline only**. ONU2-G reports OMCC version 0xA0, as the stock capability files do (`gpon.md` §5).
  Extended-format frames (device ID 0x0B) are counted and ignored.
- **Messages handled:** MIB reset; MIB upload and upload-next; Create; Delete (OLT-created MEs only); Set; Set-table;
  Get; Get-current-data; Get-next (table snapshot taken at Get); get-all-alarms and get-all-alarms-next;
  Synchronize-time; Reboot; Test (answered "not supported"); the software-download set (§6).
- **Autonomous messages:** Alarms carry a 1..255 sequence number that a get-all-alarms resets. AVC support exists.
  An autonomous frame raised while a request is being handled is sent *after* that request's answer.
- **MIB data sync** goes up by one (wrapping 255 → 1) on every successful Create, Delete or Set. It is 0 after a MIB
  reset and is reported in ONU data attribute 1.
- **Retransmissions:** the last request and answer are kept per TCI priority bit. A byte-identical request gets the
  cached answer and is not executed a second time.
- **Unknown classes** (`unknown_me 'store'`): a Create or Set is stored as raw payload per attribute mask and echoed on
  Get. For known vendor classes, the exact Set payload is also kept per mask, so a Get echoes what the OLT wrote even
  if an attribute size guess in `me_defs.c` is wrong.
- **Datapath apply:** provisioning arrives in bursts, so the datapath is rebuilt 2 s after the last frame that changed
  it. `datapath.json` is written to tmpfs and the kernel gets a FLUSH..COMMIT session. Then the apply script runs: a
  fixed path, the only `exec` in the daemon.

## 3. MIB (what the stock unit reports)

**[V]** The trace holds upload-next answers 0x1d8 … 0x355. The stock upload is therefore **854 messages**, and the
first 472 are missing from the log. `profile.c` builds them from G.988 defaults with this split:

| part | classes (instances) | upload msgs |
|---|---|---|
| not in trace [I] | ONU-G (4 msgs), ONU2-G (2), OLT-G (3), power shedding (1), cardholder ×3 (2 each), circuit pack ×3 (4 each), ANI-G 0x8001 (1), UNI-G ×13 (1 each), T-CONT 0x8001..0x8020 (1 each), traffic scheduler ×32 (1 each), downstream priority queues ×32 (2 each) | 170 |
| not in trace [I] | upstream priority queues 0x8001..0x8097 (2 each) | 302 |
| trace [V] | upstream PQ 0x8098..0x8100; PPTP Ethernet UNI 0x0101..0x010c; 340 0x0e01; VEIP 329 0x0e01; IP host 134; VoIP config 138; software image 0..5; 160; ONU data 2; 0xFF19 ×13; 0xFF15 ×13 (3 msgs each); 0xFF20 0x8001 (2); 0xFFF8; 0xFF10 (3); 0xFF11 ×13; 0xFF18; 0xFF2C; 0xFF1F ×12 (4 each); 0xFF26 ×12; 0xFFF9; 247; 253 ×12 | 382 |

With these counts the trace part lands on the same sequence numbers, so `MIB upload` answers 0x0356, as stock does.
Not uploaded but present: OMCI 287, 0xFF37 instance 1. The 210 priority queues the brief mentions are the 32×8
upstream queues (256 total) minus the 46 that fall in the missing part. Stock's 12 PPTP UNIs (the unit has 4 LAN
ports) are reproduced as-is.

### ME table (structure only; sizes in bytes, `me_defs.c` is the reference)

| class | name | attrs | upload masks (stock) | notes |
|---|---|---|---|---|
| 2 | ONU data | 1 | 8000 | MIB data sync |
| 5 / 6 | cardholder / circuit pack | 9 / 14 | f000,0f80 / f000,0f00,00f8,0004 | slots 0x0101 (Eth), 0x0180 (GPON), 0x010e (VEIP) [I] |
| 7 | software image | 4 | f000 | §6. The optional attributes 5 (product code) and 6 (image hash) are not in the stock upload, so a Get of them is refused. An OLT in #129 Gets attribute 5 of instance 2 last, before it deactivates the ONU; a Nokia on stock (image 3TN00795HJLI94) answers that Get with result 1 and no masks [V], and so does omcid with the Nokia's MIB (result 9 and the unsupported mask with another MIB) |
| 11 | PPTP Ethernet UNI | 15 | fff0 (attrs 1-12 only) | stock does not upload 13-15 |
| 45, 47, 84, 130, 171, 266, 268, 272, 273, 274, 281, 309, 310, 311 | OLT-created service MEs | G.988 | — | Create SBC layout per G.988 |
| 131 | OLT-G | 4 | c000,2000,1000 | Set by the OLT (vendor + version) |
| 134 | IP host config | 16 | de00,2000 | MAC = factory MAC + offset |
| 138 | VoIP config | 8 | fe00 | SIP, OMCI-configured |
| 160 | (vendor-range use) | 2×2 | c000 | value 0x54.. [V], meaning [O] |
| 247 | vendor: model | 3 (1,1,20) | 2000 | attr 3 = "G-2425G-A" [V] |
| 253 | vendor, per UNI | 2 | 4000 | zero on stock |
| 256 / 257 | ONU-G / ONU2-G | 13 / 14 | e000,1f80,0040,0038 / f800,07fc | [I] split; identity |
| 262 / 263 / 264 / 277 / 278 | T-CONT / ANI-G / UNI-G / PQ / scheduler | G.988 | PQ fff0,000f [V] | |
| 287 | OMCI | 2 tables | not uploaded | stock quirk, §8 |
| 329 / 340 | VEIP / TR-069 mgmt server 0x0e01 | 5 / 3 | 1000 / e000 | |
| 0xFF01 | vendor | 12 (1,2×11) [guess] | — | OLT creates (attr 2 = null ptr), polls with Get; all zero on stock: counters? |
| 0xFF10 | ONT generic v2 | 12 [guess] | ff40,0020,0010 | identity-bearing, values redacted in trace; OLT Set d880 |
| 0xFF11 | UNI supplemental 1 v2, per UNI+VEIP | 11 (1,2,1×9) | ffe0 | OLT Sets 7e00/0100/0080/00a0: per-UNI policy bytes |
| 0xFF15 (65301) | per UNI+VEIP | 13 | fe00,01e0,0018 | all 0xff: unset filters/limits [I] |
| 0xFF18 | OLT time | 10 | fec0 | attr 9 = UTC seconds (Set, then Set-table every few min), attr 10 = offset minutes (330 = UTC+5:30) [V] |
| 0xFF19 | DS VLAN egress, per UNI+VEIP | 2 (1, table of 4) | 8000 | attr 2 entry `00 81 <VID>`: tag put on downstream frames to the UNI |
| 0xFF1F (65311) | per UNI | 13 | c000,2000,1ff0,0008 | 0x05dc (1500) pairs: MTU/MRU-like [I] |
| 0xFF20 (65312) | ANI 0x8001 | 16 | fff8,0007 | four (0x00,0x80,0xffffffff) groups, 0x8100 TPIDs |
| 0xFF26 (65318) | per UNI | 1 | 8000 | value 2 |
| 0xFF2C | ONT customized alarm | 0 | 0000 | alarms only, §7 |
| 0xFF37 | ONU lock key data | 2 [guess] | not uploaded | written once by the OLT at the end; identity-bearing |
| 0xFFF8 (65528) / 0xFFF9 (65529) | vendor | 4 | f000 | start with the ONU serial (vendor ID + VSSN); 0xFFF8 then `d0 00 2c` |
| 0xFFFA (65530) | LOID authentication (China Telecom CTC OMCI) | 4 (4,24,12,1) | not uploaded | operator ID `CTC `, LOID, LOID password, authentication status (OLT Sets it). Not on the stock unit or the Nokia OLT. OLTs that register by LOID Get attributes 2 and 3 after ranging and deactivate the ONU ~11 s later when it has no such ME (#129, two OLTs). Sizes from the CTC layout as other open ONU stacks use it [W] |

"guess" means only the masks or the total payload are known. Because of the per-mask echo, a wrong split does not change
what the OLT reads back.

## 4. Provisioning in the trace, decoded

Order: Get OMCI ME → OLT-G ×2 / ONU-G Set → multicast GEM → 0xFF18 time → 0xFF01, thresholds → ANI-G → GAL →
0xFF10 → circuit pack → PPTP unlock → bridge → Ext VLAN → multicast profile → T-CONT/PQ → mapper → GEM ports →
VLAN rules → broadcast GEM → 0xFF19 → get-all-alarms → 0xFF37.

- **T-CONT 0x8001**: alloc-ID 267. PQ 0x8001 → scheduler 0x8001, weight 2.
- **Unicast GEM 267** (CTP 0x010b, bidirectional, upstream queue 0x8001) → GEM IW TP (option 5, 802.1p mapper 0x1102,
  GAL profile 1). The mapper sends **all 8 PCPs to GEM 267**.
- **Downstream broadcast GEM 2046** (CTP 0x07fe, IW option 6) → bridge port 0x110b.
- **Multicast GEM 2047** (CTP 0x07ff, downstream) → multicast GEM IW TP 1. The dynamic address table holds one entry,
  GEM 2047 for 224.0.0.0–239.255.255.255. No bridge port is created for it: stock attaches it implicitly [O].
- **Bridge 0x0101** (no learning flags; max age 20, hello 2, forward delay 15). Ports: 0x0101 = **PPTP Ethernet UNI
  0x0101** (MAC learning depth 4); 0x1102 = mapper; 0x110b = broadcast GEM. Both ANI ports have a VLAN tagging filter
  that lists **VID 2513** only (forward operation 0x10). The VEIP gets no service in this trace.
- **PPTP 0x0101**: unlocked, max frame 2000, auto-detect, no loopback, PPPoE filter off.
- **Ext VLAN 0x0101** (association type 2 → PPTP 0x0101): TPIDs 0x8100/0x8100, downstream mode 0 (inverse), plus a
  DSCP→PCP map. Rules, in order (filter → treatment):

| # | filter | treatment | meaning |
|---|---|---|---|
| 1 | single tag, default | drop | other single-tagged frames are discarded |
| 2 | double tag, default | drop | other double-tagged frames are discarded |
| 3 | untagged (inner VID field 4051) | drop | replaced by rule 8 |
| 4, 5 | priority-tagged single / double | delete (all-0xff treatment) | clean-up of absent rules |
| 6 | single tag VID 4051, any PCP | remove 1, add VID 2513, PCP copied, output TPID | **router VLAN 4051 ↔ line VLAN 2513** |
| 7 | double tag, outer VID 4051 | remove 1, add 2513 with outer PCP | same for the outer tag |
| 8 | untagged | add VID 2513, PCP 0 | untagged router traffic goes on 2513 too |
| 9 | single tag VID 0 (priority-tagged) | remove 1, add 2513, PCP copied | |
| 10 | double tag, outer VID 0 | remove 1, add 2513, outer PCP | |

- **0xFF19 on UNI 0x0101**: mode 1, egress tag VID 4051. Downstream frames reach the UNI tagged 4051, which matches the
  inverse of rule 6.
- **Multicast operations profile 0x0101:** IGMPv3, transparent snooping, immediate leave on, no upstream IGMP tag
  control, upstream IGMP rate 16/s, robustness 2, query interval 125 s, max response 10 s, unauthorised joins
  *forwarded* (attr 15 = 1), no ACL entries.
- **Multicast subscriber config 0x0101**: on the UNI bridge port, profile 0x0101, unlimited groups, max bandwidth
  3,000,000 B/s, enforced. A subscriber monitor is also created.
- **ANI-G:** ARC off, lower optical threshold 0x32 (−25 dBm), upper at the ONU default.
- **GAL Ethernet:** max GEM payload 0x0030 [I: the trace trims trailing zeros].
- **Thresholds 1/2 instance 0**: all 0xff.
- **0xFF01**: Create with null pointer, then Gets (bc00/02c0/0030) that return zeros.

### What it means for OpenWrt (`datapath.json`, checked by the replay)

- `pon0.4051` is the router's Internet VLAN: PPPoE, line VLAN 2513 through GEM 267 on T-CONT alloc 267.
- `pon0` untagged also reaches 2513 (rule 8). It is not used.
- Multicast arrives on GEM 2047 and reaches the router **on VLAN 4051** (0xFF19 egress tag, inverse rule). So the IGMP
  proxy upstream is `wan`, not a separate IPTV VLAN.
- **VLAN 4052 has no path in this provisioning.** Default rule 1 drops it and both VLAN filters list 2513 only. Stock's
  DHCP WAN on 4052 must be served some other way (VEIP, a later OMCI session, or TR-069) or not leave the box [O]. It
  is still set up as configured (`wan2_vlan 4052`, network `iptv`, DHCP), flagged `"omci": false` with a note.
- **A VLAN only the ANI side names** (g2425g-openwrt#191, Airtel): the voice VLAN has a GEM port and a VLAN tagging filter
  of its own, and no rule on the UNI, because the ONU itself is the phone. omcid lets such a VLAN through unchanged on
  that GEM port (`add_ani_vlans()`), unless a rule names it or translates to it. A default rule that passes tagged frames
  has one GEM port for all of them, the first one's, so with such a rule a VLAN whose own GEM port is another one gets
  its rule too. On the line in this trace that adds nothing: 2513 is what 4051 is translated to.

## 5. Mapping to UCI (coordination with g2425g-cwmp)

`omci-apply.uc` feeds the datapath into **the same planner TR-069 uses** (`g2425g.cwmp` `plan_isp`). The Internet
connection becomes an `isp_conn` with service INTERNET and the second WAN one with service IPTV. The script then writes
the same sections TR-069 does: `network.wan` (device `pon0.<vid>`), `network.iptv`, `firewall.isp_iptv_igmp/_mcast` plus
wan-zone membership, and `igmpproxy` upstream/downstream. It writes only what differs and reloads only what changed.

Rules:
- Nothing is applied unless `network.wan` is already on `pon0`, i.e. the owner picked the fibre port.
- If g2425g-cwmp is in provision/full mode and has `isp_conn` sections, TR-069 wins and OMCI only records.
- The PPPoE user name and password are never written; OMCI does not carry them. Without a local user name, `network.wan`
  is left alone and a note says why.
- The IGMP upstream follows `multicast_router_vid`: 4051 → `wan`.

Notes go to `/var/run/g2425g-omci/apply.json`.

Kernel side (`g2425g_omci_uapi.h`): T-CONT (ME, alloc-ID), GEM (port, alloc-ID, direction, role
unicast/broadcast/multicast, upstream queue, encryption), VLAN (router VID or untagged/any → network VID,
translate/push/transparent/drop, PCP copy/fixed, upstream GEM per PCP), multicast (GEM, IPv4 range). Each programming
session is FLUSH … COMMIT, and the driver keeps the previous set until COMMIT.

## 6. Software download policy

**Choice: `download 'emulate'` (default).** Every step is answered per G.988 A.2.25–A.2.30, the data never leaves RAM,
and nothing is ever booted or written.
- **Start software download:** accepted for the inactive bank (refused for an active one). The bank is reported invalid
  for the duration.
- **Download sections:** kept for one window only (≤ 256×31 B), plus the first 0x118 bytes (header). A missing section
  gets result 1 on the window's last section, so the OLT resends that window.
- **End software download:** size and CRC are checked; both the I.363.5 CRC and the reflected CRC are accepted, since
  OLTs differ [O]. The version string is parsed from an HDR2 header, the bank is reported valid with that version, and
  all data is dropped.
- **Activate image:** the bank is *reported* active. For firmware banks 0/1 a reboot is emulated: MIB reset, plus a PON
  restart request to the ONU module, so the OLT sees the ONU re-register as it would after a real reboot.
  Config-profile banks 2..5 change without a reboot.
- **Commit image:** reported committed.
- **After a real router reboot**, the configured versions (stock IJJK17/IJJK06, PRETSKY005, XMLTSBB101) are reported
  again.

Why not refuse? With the stock versions reported, a Nokia OLT has nothing to push unless the ISP plans an upgrade. If
it does, a refusal ("not supported") leaves the OLT retrying for ever and probably raising a download-failure alarm
against the ONU. Emulation ends the job cleanly. The worst case is one push per router boot, never a loop within a
boot. `download 'refuse'` remains available.

**Impossible by construction:**
- The only function that opens a file for writing is `ram_open_write()` (`swdl.c`). It refuses `/dev`, `/sys`, `/proc`,
  relative paths, `..`, symlinks (`O_NOFOLLOW`) and non-regular files. It checks the filesystem is tmpfs/ramfs both
  before (`statfs`) and after (`fstatfs`) opening.
- The only other write-open is the OMCI device, a constant path in `main.c`.
- The only `exec` runs the fixed apply script. There is no `system()` or `popen()` in the daemon.
- `tests/run.sh` greps the sources for MTD/UBI paths, sysupgrade, nandwrite and flash tools, ioctls and boot-flag
  tools, and fails if any appear.
- A unit test links the core with `--wrap` around `open`, `openat`, `creat`, `fopen`, `freopen`, `exec*`, `system`,
  `popen` and `fork`. It then runs a full 100 KB download with a lost section, activation and commit, plus the bad-CRC
  and refuse paths, and asserts zero write-opens and zero exec attempts.

Optional `capture '1'` keeps a copy of the pushed image in `capture_dir`, size-capped and tmpfs-only (enforced by
`ram_open_write`), for looking at what the ISP pushes.

## 7. Alarms

- **PPTP Ethernet UNI** alarm 0 (LAN-LOS) is raised while the UNI is unlocked and its LAN port (`lan_ifnames`) has no
  carrier. It is cleared on link-up. Configuration indication follows speed and duplex.
- **Vendor 0xFF2C** "ONT customized alarm" ME 0 **[V trace b]**:
  - bit 0 = WAN down (first alarm: bitmap 0x80);
  - bit 2 = PPPoE authentication failure (second alarm: 0xa0, bits 0+2).
- `files/g2425g-omci.hotplug` writes `up`, `down` or `auth` for the `wan` interface. `auth` is chosen when netifd
  reports an AUTH error code. The daemon picks it up within a second.
- Bits are configurable (`alarm_wan_down_bit`, `alarm_auth_fail_bit`; empty = off).

## 8. Identity sources

1. `/etc/config/g2425g-gpon` section `identity`: `serial` (4 characters + 8 hex), `loid`, `loid_password`.
2. Else the unit's own `ri` record (`gpon.md` §4.1):
   - read through `/sys/bus/nvmem/devices/mtdN/nvmem`, with N found by name in `/proc/mtd`;
   - `O_RDONLY`, root-only, read-only nvmem provider; no MTD device node is opened;
   - the checksum at 0x7c is verified;
   - fields used: MfrID, G984Serial, MACAddress (also used if the serial came from UCI), HardwareVersion, Mnemonic.

Values live only in memory and are zeroed after parsing. The log says where they came from ("serial from uci/ri/none").

In debug traces the contents of ONU-G, OLT-G, IP host, 0xFF10, 0xFF37, 0xFFF8 and 0xFFF9 are replaced by
`<content redacted>`. Both test suites run with debug on, using a fake identity, and fail if any fake identity byte
reaches the log.

The PLOAM password is not an OMCI matter: g2425g-gpon-onu handles it.

## 9. Tests (host only)

`sh packages/g2425g-omci/tests/run.sh` runs four stages. It needs `cc` and python3, plus the tree's host ucode for
stage 4.

1. **Source guard:** checks there is no flash, exec or transmit path in the daemon or the kmod.
2. **`unit.c`:** 75 checks, ASan/UBSan, `-Werror`. It covers:
   - `ram_open_write` refusals;
   - the software-download paths and the zero-writes/zero-exec proof;
   - retransmission cache, result codes, the extended set being ignored, unknown-class echo;
   - Ext VLAN table add/replace/delete and Get/Get-next;
   - delete rules, MIB reset, the 854-message upload, Reboot;
   - LAN-LOS and 0xFF2C alarms with sequence numbers;
   - identity priority and redaction;
   - a provisioning run built from decoded fields, with no trace needed.
3. **`test_replay.py`:**
   - every OLT>ONU frame of `olt-trace-a.txt` and `-b-alarms.txt` is rebuilt and fed to `omci-sim`;
   - each answer is decoded exactly as the trace was (message type, flags, TCI, class/instance, result,
     MIB-upload class/instance/mask/values, Get masks and values; identity redacted);
   - the stock alarms are reproduced from link/WAN events;
   - then 12 datapath assertions: 4051 → 2513/GEM 267, untagged push, single-tag drop, egress 4051, multicast GEM
     2047 224/4 on router VLAN 4051, IGMPv3, GEM roles, alloc 267, and 4052 listed but not OLT-passed;
   - plus the identity-leak check.
   - The trace stays outside the repository (`OMCI_TRACE_DIR`, default `/tmp/omci-ref/out`). Without it the stage is
     skipped and stage 4 uses the synthetic datapath from `unit.c`.
4. **`test-apply.sh`:** 11 checks of the apply script against the real cwmp planner, with uci stubbed:
   - `pon0.4051` PPPoE with the local credentials kept;
   - `network.iptv` on `pon0.4052`, zone, IGMP proxy upstream `wan`, multicast rule;
   - idempotent second run;
   - no user name → WAN untouched; WAN on eth → nothing; TR-069 provisioning → OMCI defers.

Result 2026-12-05: guard OK; unit 75/0; replay 449 trace answers, 464 checks, 0 failed; apply 11/0.

## 10. Hardware bring-up (done 2026-12-05)

All of it works on the box; `gpon.md` §13.3 has the details.

1. **ONU module hooks.** Configure_Port-ID programs the OMCC GEM port (AES on this OLT), and
   `g2425g_omci_set_link()` follows every O-state change. OMCC frames arrive from QDMA1 through the
   econet-eth PON client API.
2. **Ranging O3 to O5.** It needed GPIO16 (laser supply) and PHY oper state 2 in O4.
3. **TX.** omcid's `write()` goes through the ONU module, which sends only in O5, on the OMCC port.
   The `run.sh` source guard still bans any direct hardware access (laser, GPIO, registers,
   `dev_queue_xmit`) from the OMCI module.
4. **PON restart** (`G2425G_OMCI_IOC_RESET`): still `-EOPNOTSUPP`. The fibre supervisor re-arms
   instead.
5. **Datapath.** COMMIT is handed to the ONU module (`g2425g_omci_set_dp()`). It applies the GEM
   ports and the VLAN translation 4051 to 2513 on the `pon0` netdev. The data Alloc-ID takes a MAC
   T-CONT slot, and that slot number is the QDMA channel. The OLT's bridge is on the VEIP, so
   `dp_build` falls back to any VEIP/PPTP bridge port when no PPTP is configured.
6. Fibre at boot: `/etc/init.d/g2425g-fibre` sets `g2425g-omci.main.enabled=1` when `network.wan`
   is on pon0.

## 11. Open questions

- **The first 472 upload messages:** ONU-G/ONU2-G attribute values and upload split, cardholder/circuit-pack slot IDs
  and types, and the order are reconstructed [I]. The Nokia OLT may compare ONU2-G equipment ID or circuit-pack
  version against its ONT profile. Configurable through `profile.equipment_id`/`hw_version` and `config override`
  sections; a stock capture of the upload start would settle it.
- **OLT-G Set:** the trace redaction (`ALCL`+4 bytes) also hid the first 4 bytes of the OLT's version string. Not
  needed; stored as received.
- **OMCI ME 287:** stock answers a table size of 2 bytes, then Get-next "parameter error". omcid copies that
  (`omci_me_quirk`); a G.988-conformant table is available with the quirk off.
- **VLAN 4052** (§4): no path in this provisioning.
- **Vendor ME meanings** (0xFF01, 0xFF10, 0xFF11, 0xFF15, 0xFF1F, 0xFF20, 0xFF26, 0xFFF8/9, 160, 247, 253): inferred
  from values only. 0xFF10 and 0xFF37 contents are unknown (redacted). omcid echoes whatever the OLT writes.
- **Software image file format:** the version is taken from an HDR2 header. A different container would be reported
  with an empty version, and the OLT might then push again; capture once (`capture '1'`) to check.
- **CRC flavour** of End software download on this OLT: both are accepted.
- **ONU-G Set mask 0600** (battery backup, admin state): accepted; it has no effect on OpenWrt.
