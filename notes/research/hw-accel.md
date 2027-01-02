# Hardware acceleration on the EN7528 (Nokia G-2425G)

Status: 2026-12-01. Covers what offload hardware the EN7528 has, what the OpenWrt port uses,
measurements on the box, what was changed, and the PPE (HW NAT) port.
Evidence tags as elsewhere: **[V]** verified on this box or in code/binaries, **[W]** web/PR claim,
**[I]** inference.

## 1. Summary matrix

| Block | On EN7528? | Evidence | Driver status | Gain on this box | Effort | Risk |
|---|---|---|---|---|---|---|
| PPE / FoE HW NAT (FE 0x1fb50c00) | yes | stock `hw_nat.ko`/`fe_core.ko`; SDK `foe_fdb_7528.h`; FE map in econet_eth | **ported**: econet-eth patch 102 (from community PR #18), off unless `en75_ppe=1` [V, §8]; per-flow counters (patch 105) [V, §10]; GDM2/WAN egress (patch 107, entry encoding checked, **not tested with traffic**, §13) | large: a NATed UDP flow at 85k pps for 1% CPU, where the CPU path tops out at ~60k pps for 86% of a CPU | done (≈2.9k LOC) | medium: driver on the only network path; off by default |
| QDMA hardware QoS (stock API: 32 channels × 8 queues, SP/WRR, per-channel rate limit; on EN7528 only 8 channels have their own scheduler mode, the mode words alias [V, §15.1]) | yes | stock `qdma_lan.ko` symbols; register readback on the box [V, §15] | **ported**: econet-eth patch 110, tc ETS + HTB offload on channels 0..7, off unless `hw-tc-offload` is on (needs `ethtool`; `ethtool` and `kmod-sched-ets` are in the test diffconfig from the accel-batch image on, `accel-batch.md`) [V, §15] | a 20 Mbit/s cap held within 6%. Strict priority versus a FIFO baseline, and WRR 3:1 / 1:3, measured. Ping under load: 2.3 ms with an fq_codel leaf, 47 ms with the default pfifo leaf. No CPU saving for box-generated traffic at 20 Mbit/s (§15.3) | done | low (inert by default) |
| QDMA (2 engines, 4 IRQ banks each) | yes | stock `/proc/interrupts` qdma_lan 4 IRQs; airoha_all en7528.dtsi | econet_eth uses 1 IRQ per QDMA | small at 100 Mbit/s; IRQ banks could split RX/TX-done | medium | medium |
| RX checksum (GDM) | partly | GDM1 FWD_CFG 0x02300000 (TCP/UDP check bits 20-21 on). RX descriptor parser flags are **zero while the PPE is off** [V, §4.3] | econet_eth: was "trust everything"; now flag-checked (patch 101) | none until the PPE runs | — | — |
| TX checksum / SG / TSO | yes (TX desc ICO/UCO/TCO; TSO v1 per airoha_all) | `qdma_desc.h`; airoha_all `airoha_tso.c`; PR #13 commit cb9d4cf | TX csum **on** with patch 102 (GDM +0x0 bit 0 for DSA), SG/TSO not | small: box TCP TX 94 → 81 cpu%/100Mb [V] | done | low (`ethtool -K eth0 tx off`) |
| Interrupt coalescing | yes (QDMA `rx_int_delay` +0x5c, `tx_int_delay` +0x58) | probed with devmem: MTK DELAY_INT RX layout [V, §5.2] | **exposed**: econet-eth patch 108, `ethtool -C eth0 rx-usecs/rx-frames`, default 100 µs / 64 frames | 12-27% fewer interrupts; 93% → 100% delivered at an overloaded 40k pps; +0.1 ms idle latency | done | low |
| MT7530 switch: bridge/FDB offload | yes | DSA mt7530-mmio | upstream, active (bridged LAN-LAN never touches the CPU) | already used | — | — |
| Switch VLAN filtering / IGMP snooping | yes | mt7530 DSA | upstream; VLAN handled by the VLAN agent; IGMP snooping = bridge `multicast_snooping` + mt7530 MDB offload | already available | — | — |
| EIP-93 crypto (0x1fb70000, GIC shared 28) | **yes** | stock `crypto_k.ko` (EIP93v2, base 0xbfb7xxxx); live read: REVISION 0x0301A25D (EIP 93 v3.0p1), OPTION_1 0x000FE007, out of reset [V] | upstream `drivers/crypto/inside-secure/eip93` + econet patches 047, 321-326 (5 driver fixes for non-coherent DMA/CTR/direction); all 36 self-tests pass [V, §7]; DT node on, kmod `=m` | IPsec ESP 5-6x at 1420 B (sha1+aes 44.8 vs 7.5 MB/s), dm-crypt AES-CBC; **not** WireGuard, **not** userspace TLS | done | low (optional package, not on the boot path) |
| TRNG / hw_random | **no** | no RNG in the SDK EN7528 tables; airoha-trng is EN7581 only; EIP-93 PRNG is a seeded DRBG, not entropy | — | none; jitterentropy + urngd already run | — | — |
| GDMA (0x1fb30000, 8 memcpy channels) | yes | airoha_all `airoha-gdma.c` [W] | none for EcoNet | none for networking | — | — |
| "unzip" decompression block | exists (reset bit EN7528_FE_UNZIP_RST) | SDK; its SRAM is lent to the FE as PSE buffer [W] | none anywhere | none (kernel/squashfs use CPU LZMA/XZ) | — | — |
| SPI-NAND ECC/DMA | on-die ECC; NFI DMA | board-hardware.md; spi-airoha-snfi | upstream, used | already used | — | — |
| VoIP DSP / LEC | yes | stock DSPCore/lec; en75xx stack | out-of-tree en75xx (FXS work) | already used by the FXS stack | — | — |
| CPU: MIPS MT, FPU, idle, cpufreq | 2 cores × 2 VPEs, no FPU (soft-float), `wait` yes; 900 MHz measured [V] | cpuinfo, rdhwr cycle counter | `wait` used by r4k idle; no cpuidle driver; econet-cpufreq exists only in airoha_all (600-900 MHz OPPs) | cpufreq = power only, already at max | medium | medium (PLL changes can hang) |
| Wi-Fi WED/WO | **no** | WED is MT7622/MT7986/EN7581+; MT7603E/MT7663 on EN7528 PCIe have no WED path | — | — | — | — |

Wi-Fi offloads that are already on (mt76): hardware CCMP/GCMP/TKIP encryption (mac80211 HW crypto,
`nohwcrypt` not set), A-MPDU aggregation in hardware, A-MSDU TX in mt76 (software-built, hardware-sent),
MT7663 firmware offloads (beacon, TX status). Nothing more to enable.

## 2. Test setup and its limits

- Only wired client: this PC on lan1. **lan1 links at 100 Mbit/s**: at a driver reload it came up at
  1 Gbps, dropped, and came back at 100 Mbps (downshift), and the link partner then advertised 10/100 only.
  That points at the cable or a pair, not the PC NIC (1 Gbps). **Owner: try another cable on lan1**; every
  number below is capped at ~94 Mbit/s of wire.
- So the metric is CPU cost, not throughput: per-CPU `/proc/stat` over the middle 10 s of a 13 s iperf3 run
  (`hwbench.sh`), cross-checked with a niced per-CPU spin counter ("cyclesoak", independent of the
  kernel's tick accounting). Both agree. `cpu%/100Mb` = percent of one CPU per 100 Mbit/s.
- iperf3 server on the box (the PC firewall blocks inbound), client on the PC, `-R` for box TX.
- iperf3 3.22.1 and ethtool 7.2 were built from the tree and installed on the box with `apk add --allow-untrusted`.
  Remove with `apk del iperf3 libiperf3 ethtool`.

## 3. Baseline (image as of 2026-12-01, econet_eth 3ba0abe + patch 100)

| Test | Mbit/s | CPU0 | total cpu%/100Mb | unaligned traps/s |
|---|---|---|---|---|
| TCP PC→box (box RX) | 94.1 | 100% (si 85%) | 178 | ~395k |
| TCP box→PC (box TX) | 94.0 | 49-59% | 106 | ~177k (from the RX'd ACKs) |
| TCP RX, 4 flows | 94.0 | 100% | 183 | ~472k |

Idle: ~4-5% CPU. Unaligned-access counter (`/sys/kernel/debug/mips/unaligned_instructions`) read
21.9 M after 1.5 h of uptime.

## 4. Findings in the RX path

### 4.1 Unaligned IP headers (fixed, econet-eth patch 101)
econet_eth gave the QDMA buffers with no headroom and the QDMA wrote frames at offset 0. Behind the
14-byte Ethernet header plus the 4-byte MTK tag the IP header was 2-byte aligned, so every 32-bit
header load trapped (~50 traps per packet). The QDMA has `QDMA_CFG.RX_2B_OFFSET` (bit 31). The stock
firmware sets it (stock QDMA0 cfg 0x94180075), econet_eth did not (live 0x140800F5). Patch 101 reserves
NET_SKB_PAD and sets the bit (now 0x940800F5). Verified: the RX dump shows two pad bytes then the frame;
`len` excludes the pad (146 for a 100-byte ping); pings 0-8000 bytes (fragmented) pass; traps 0/s under load.

### 4.2 Constant RX hash (fixed, patch 101)
econet_eth set `skb_set_hash(jhash(ppe_entry))`. With the PPE off, `ppe_entry` is constant, so RPS put
every flow on one CPU (seen: 4 TCP flows with RPS over CPUs 1-3 all landed on CPU1). Now off unless
`rx_ppe_hash=1`.

### 4.3 RX checksum flags
The descriptor's ip4/ip6/l4f bits are **zero with the PPE off** (RX msg word 1 = 0x000f8000: sport=1 (GDM1),
CPU reason bits only). econet_eth marked everything CHECKSUM_UNNECESSARY regardless. Patch 101 trusts the
flags only (`rx_csum_mode=1`, default), so today the stack checksums in software; the cost difference at
94 Mbit/s was within noise (RX 161 vs 170 cpu%/100Mb). Once the PPE parses frames the flags may fill in.

### 4.4 Where the remaining CPU goes
After the fix the RX cost only fell ~5-10% (traps cost less than they look). A one-shot microbenchmark
module measured: `dma_sync_single_for_device(4 KB)` 1.6 µs, `for_cpu` 55 ns, MMIO readl 230 ns,
uncached descriptor read 105 ns, skb alloc+free 1.2 µs, memcpy 1500 B 1.2 µs. The driver's own per-packet
overhead is a few µs. A hrtimer PC-sampling profiler (no perf/ftrace/kprobes in this kernel; `configs/debug.diffconfig` now builds a perf image, see `chip-docs.md` §9) under 64-byte
UDP RX gives a flat profile: GRO (incl. fraglist re-segmentation), `dsa_switch_rcv`/`mtk_tag_rcv`, bridge
(`br_handle_frame*`, `fdb_find_rcu`), nft/conntrack, siphash, UDP; no single hotspot, 11% idle.
That is the normal Linux stack on a single-issue MT core: ~25-60k pps per VPE, the same order as MT7621
without HW NAT. **This is why the PPE matters**: routed/NATed traffic at gigabit is out of reach in software.

The CPU is at 900 MHz (`rdhwr` cycle counter: 450 MHz count rate × CCRes 2). L1 32+32 KB, L2 256 KB.

### 4.5 After patch 101

| Test | Mbit/s | cpu%/100Mb | traps/s |
|---|---|---|---|
| TCP RX | 94.1 | 161-170 | 0 |
| TCP TX | 94.0 | 94 | 0 |
| UDP 1470 B RX | 90.0 | 98 | 0 |
| UDP 1470 B TX | 90.0 | 93 | 0 |
| UDP 64 B RX, 1 flow | 20 Mbit/s offered (39k pps): CPU0 100% si, 0.01% loss | | |

## 5. Offload toggles and steering

`ethtool -k eth0`: everything except GRO/GSO is `[fixed] off` (econet_eth `hw_features = 0`), so the
only toggles are software ones. Measured (TCP, cpu%/100Mb, RX / TX), all reverted afterwards:

| Setting | RX | TX |
|---|---|---|
| default (GRO on, rx-gro-list on) | 183 | 89 |
| rx-gro-list off (eth0+lan1) | 162 | 85 |
| eth0 GRO off | 166 | 89 |
| eth0+lan1 GRO off | 170 | 98 |

All within run-to-run noise (±10%). At 100 Mbit/s frames arrive about one per interrupt, so there is
nothing to aggregate. Defaults kept.

### 5.1 Receive steering (updated 2026-12-01, after patch 103)

**Earlier result, now obsolete.** Before patch 103 (threaded NAPI), RPS made things worse: 64-byte UDP,
4 flows, ~62.5k pps offered gave 62.5k received with RPS off, 60.8k with `1`, 58.6k with `e`, 53.4k
with `c` and 18.7k with `f`. A board hook therefore forced RPS off on eth0 and lan*.

**Patch 103 changed that.** The NAPI is now a softirq on the CPU that takes the econet_eth interrupt
(CPU0). All receive work, from the IP stack to forwarding and NAT, then runs on CPU0 unless RPS moves it.
Measured with the 104-107 module, PPE off:

| Load | RPS off (old board hook) | RPS `e` (CPUs 1-3) |
|---|---|---|
| CPU-path NAT hairpin, 4 UDP flows × 10k pps, 64 B | **13% delivered**, CPU0 100% softirq | **100% delivered**; CPU0 93%, CPU2 100%, CPU3 100% (CPU1 got no flow: 4 flows, 3 CPUs) |
| same, 4 × 2000 pps, 1400 B | 100%, CPU0 100% softirq | 100%, CPU0 3%, CPU3 98% |
| box TCP RX, iperf3 -P 4, 94 Mbit/s | 140.5 cpu%/100Mb, CPU0 93% (si 90%) | 149.0 cpu%/100Mb, CPU0 24%, CPU1 1%, CPU2 60%, CPU3 55% |
| box TCP TX, iperf3 -P 4 -R | 85.2, CPU0 69% | 110.8, no CPU above 38% |

The image driver (patches 100-103) measured the same: RX 140.5 → 149.1 and TX 89.5 → 106.5 cpu%/100Mb,
with RPS `c` (core 1 only) at 144.8 / 106.5. So RPS costs 6-25% more CPU in total for box-terminated
TCP. In exchange no CPU saturates, and the CPU-path forwarding ceiling goes up several times. The
lockup repro of §9 (1400 B offered at 84k pps, CPU path) passed with the new module and RPS `e`: 100.3%
delivered, PAUSE-limited at 8.5k pps, CPU0 32%, CPU2 62%, no warnings.

**Generic script fixed instead of a board override** (openwrt commit "netifd: find the interrupts of
devices behind a MIPS GIC"). `packet-steering.uc` looked for the interrupt CPU with ARM GIC
numbering. The MIPS GIC differs in two ways:
- its chip name in `/proc/interrupts` is two words ("MIPS GIC");
- its shared interrupts are numbered after the 7 local ones (hwirq = spec + 7).

So it never found the econet_eth interrupt. It then chose by load alone, which gave CPU0. With the fix,
its default mode gives eth0 `rps_cpus` = `e`. The lan* DSA ports keep 0, because the script skips
devices with `lower_*` links.

**SMT siblings (second netifd commit, "keep RPS off the SMT siblings of the interrupt CPUs").** With
`e`, a flow hashed to CPU1 competes with the NAPI on CPU0, because both VPEs share core 0's pipeline.
Which CPUs the flows land on depends on the per-boot hash seed, so the results above varied from boot
to boot. A same-boot, same-driver A/B on the image driver (4 UDP flows, 64 B, CPU path):

| offered | `e` (CPUs 1-3) | `c` (CPUs 2-3), two runs |
|---|---|---|
| 40k pps | 97.4% delivered, CPU0 100%, CPU1 71% | 101.5% / 101.6%, CPU0 66% / 87% |
| 60k pps | 60.4% | 91.6% / 95.8% |

So the script now leaves out the `thread_siblings_list` of the interrupt CPUs while other cores
remain. On this box that gives eth0 `c`; a dry run on the box printed `echo c > …/eth0/…/rps_cpus`.
Systems without SMT get the same mask as before. This box has no `/sys/kernel/irq` (no SPARSE_IRQ), so the fix parses
`/proc/interrupts`.

The board hook no longer forces RPS off; see §5.3 for what it does now. IRQ affinity: the MIPS GIC
can move the econet_eth interrupt (`smp_affinity_list` writes work). It was left on CPU0, because the
softirq NAPI has to run somewhere and RPS spreads the rest.

**RX hash (patch 104).** With the PPE on, the RX descriptor's `ppe_entry` is the FoE slot of the
packet's 5-tuple. That is a free flow hash for RPS. Patch 101 had dropped it, because frames the PPE
does not look up carry a constant there: 0 with the PPE off, and 1 or 2 for CPU reason 0x1e (bypass:
ARP, IPv6, broadcast, VLAN).

A descriptor dump showed that each TCP or ICMP flow keeps one `ppe_entry` across CPU reasons 0x0c,
0x0d, 0x0e and 0x0f. Patch 104 therefore sets `skb->hash` only for reasons 0x0c-0x16 and leaves the
other frames to the stack's own hash. `rx_ppe_hash` now defaults to on.

With the PPE on and RPS `e`, box TCP RX -P 4 measured 140.6 cpu%/100Mb, spread over CPU0 31%, CPU1
29%, CPU2 18% and CPU3 55%. The CPU reason counters for that run: 0x0f 163k, 0x0e 3.9k, 0x1e 525.

### 5.2 QDMA RX interrupt moderation (econet-eth patch 108, chip-docs plan #6)

**Register.** QDMA+0x5c (`rx_int_delay`). QDMA0 is at 0x1fb54000. `struct qregs` in `qdma_regs.h` puts
`int_status` at +0x50, `int_enable` at +0x54 and `tx_int_delay` at +0x58. devmem agreed: it read the
same `int_status` as debugfs.

**Layout.** It is the RX half of the MediaTek frame engine's DELAY_INT (SDK `mtk_eth_soc.h`
`MTK_PDMA_DELAY_RX_*`): bit 15 enable, bits 14:8 frames, bits 7:0 timeout in 20 µs ticks.

Probed with devmem at 10 kpps of 64 B to the box. A guard restored 0 after 40 s.

| value | RX IRQs/s | idle ping avg |
|---|---|---|
| 0 | 9956 | 0.32 ms |
| 0x8404 (4 frames / 80 µs; the frames are 100 µs apart) | 9973 | 0.36 ms |
| 0x8001, 0x8101 | ~9900 | 0.30-0.32 ms |
| 0x0404 (no enable bit) | 10004 | 0.29 ms |
| **0x8f10** (15 frames / 320 µs) | **2520** | 0.60 ms |

**Patch 108** exposes it as `ethtool -C eth0 rx-usecs N rx-frames M` (`-c` reads it back):
- `rx-usecs 0 rx-frames 1` turns it off.
- A zero in one field with the other set uses that field's maximum: 5100 µs or 127 frames.
- It is per QDMA. eth0 and a future GDM2 port on the same QDMA share it.
- Module parameters `rx_coal_usecs` and `rx_coal_frames` set the value written at init.
- Default: **100 µs / 64 frames**.

**Results.** CPU-path NAT hairpin, 4 UDP flows of 64 B, RPS `e`. Each block below is one boot and one
module, with the setting changed by ethtool between runs. That matters, because the stack's flow
hash is seeded per boot, which decides which RPS CPUs the 4 flows land on.

Boot A: the flows landed on CPU2 and CPU3 (the other core).

| setting | 40k pps: delivered, CPU0, econet IRQ/s | 60k pps: delivered, CPU0, IRQ/s | idle ping avg |
|---|---|---|---|
| 20 µs / 16 | 100%, 76%, 51.3k | 100%, 92%, 51.8k | 0.30 ms |
| 40 µs / 32 | 100%, 73%, 43.9k | 100%, 90%, 44.8k | 0.36 ms |
| 100 µs / 64 | 100%, **65%**, **38.3k** | 100%, 85%, 39.7k | 0.41 ms |

Boot B: the flows landed on CPU1 (CPU0's SMT sibling) and CPU3. Two rounds; the values are round 1 /
round 2.

| setting | 40k pps: delivered, IRQ/s | 60k pps: delivered, IRQ/s | idle ping avg |
|---|---|---|---|
| off | 94.0 / 92.6%, 31.6k / 32.5k | 49.7 / 49.2%, 27.3k / 26.4k | 0.47 / 0.33 ms |
| 20 µs / 16 | 91.8 / 93.4%, 31.1k / 30.6k | 49.6 / 48.7%, 26.1k / 25.7k | 0.38 / 0.29 ms |
| 100 µs / 64 | **100.0 / 100.0%**, 27.8k / 27.7k | 51.8 / 51.9%, **19.9k / 19.9k** | 0.43 / 0.39 ms |

The IRQ counts include TX-done interrupts: the box sends the 40-60k pps back out. Those are not
moderated.

So 20 µs / 16 frames changes nothing measurable. 100 µs / 64 frames does three things:
- cuts econet_eth interrupts by 12-27%;
- lifts the overloaded 40k pps case from 93% to 100% delivered;
- costs about 0.1 ms on an idle ping.

It does not fix the 60k pps case in boot B. There, the limit is CPU1 doing RPS work on the
interrupt CPU's core (§5.1).

**Clean A/B after the box was power-cycled** (patch 109 module, RPS `c`, one boot, two rounds):

| setting | 40k pps: delivered, CPU0, IRQ/s | 60k pps: delivered, CPU0, IRQ/s |
|---|---|---|
| off | 101.1 / 100.4%, 100% / 100%, 55.8k / 58.6k | 90.8 / 90.3%, 100% / 100%, 51.0k / 50.4k |
| 100 µs / 64 | 101.6 / 100.5%, **85% / 70%**, **40.1k / 39.9k** | **100.0 / 99.4%**, 82% / 86%, 39.5k / 39.0k |

The §9 lockup repro passed twice:
- at 20 µs / 16 with RPS `e`: 100.6% delivered;
- at the **100 µs / 64 default with RPS `c`**: 105.2% delivered (the PC also counts other traffic),
  CPU0 29%, no lockup, RCU or oops messages.

### 5.3 Wi-Fi off CPU0 (chip-docs plan #10)

The two radios are MT7603E (`mt7603e`, PCIe INTx, irq 28 on the "dummy" chip) and MT7663
(`mt7615e`, PCIe MSI, irq 30 on "MTK-PCI-MSI"). Both interrupt chains end in the PCIe controllers'
chained handlers on GIC shared 23/24. Neither the chained parents nor the INTx/MSI children can be
moved: there is no `/proc/irq/<n>` for the parents, and the MSI domain is `MSI_FLAG_NO_AFFINITY`. So the
hard interrupts stay on CPU0 [V, `/proc/interrupts`, `/proc/irq`]. They are small: mt76 only kicks its
NAPI.

The work runs in the NAPI threads `napi/phy0-0` and `napi/phy1-0` (two each), and those can move.

- **Generic script, with the MIPS GIC fix.** Its load model after the Ethernet pass was CPU0 1.19,
  CPU1 1.0, CPU2 0.44, CPU3 0.44 (`-n -d -d` on the box). So it would put phy0's threads on CPU2 and
  phy1's on CPU3, both on core 1, and the Wi-Fi RPS on CPU1. Without the fix, the econet_eth weight
  was missing and the threads could land anywhere.
- **Gap.** The generic script only places the threads while a Wi-Fi netdev exists. On this box both
  radios are disabled in the owner's config, so it does nothing and the threads stay at mask `f`.
- **Board hook (`configs/files/usr/libexec/platform/packet-steering.sh`).** It runs the generic script,
  then moves every `napi/phy*` thread that is not already on core 1 to mask `c` (CPUs 2-3). It skips
  this when `packet_steering` is 0. It does not touch the Wi-Fi config.
- **Tested on the box** with the image driver, the fixed generic script and the hook from `/tmp`:
  eth0 `rps_cpus` = `e`, lan*/br-lan 0, all four `napi/phy*` threads at `c`, exit 0. The image's
  steering was reloaded and the threads were set back to `f` afterwards.
- **Not measured:** Wi-Fi throughput. There is no Wi-Fi client, and the radios are off by the owner's
  choice. To measure: an iperf3 to a Wi-Fi client with a parallel wired load, and per-CPU `/proc/stat`.
  Expect the mt76 NAPI time to show on CPU2/3 instead of CPU0.

## 6. What was changed (and how to revert)

| Change | Where | Revert |
|---|---|---|
| econet-eth patch 101 (alignment, flag-checked RX csum, no PPE hash) | openwrt `package/kernel/econet-eth/patches/101-…`, exported as openwrt-patches/0012 | drop the patch; at runtime `rx_csum_mode=0` / `rx_ppe_hash=1` |
| econet-eth patch 103 (TX ring-full UAF fix, softirq NAPI; 3 clean repro runs) | openwrt `package/kernel/econet-eth/patches/103-…`, exported as openwrt-patches/0016 | drop the patch. Threaded NAPI back at runtime: load with `napi_threaded=1` (not recommended on PREEMPT_NONE) |
| econet-eth patch 102 (PPE flowtable offload, TX csum) | openwrt `package/kernel/econet-eth/patches/102-…`, exported as openwrt-patches/0014 | drop the patch; at runtime: PPE is off unless loaded with `en75_ppe=1`; `ethtool -K eth0 tx off` |
| On the box now (2026-12-01 evening) | the image driver (patches 100-103), RPS from the image's board hook (0); iperf3, libiperf3 and ethtool removed; no test table, no hand-loaded module. Patches 104-108 and the new steering are not in an image yet | — |
| econet-eth patch 104 (RX hash from the PPE only for lookup CPU reasons; `rx_ppe_hash` default on) | openwrt `package/kernel/econet-eth/patches/104-…` | drop the patch; at runtime `rx_ppe_hash=0` |
| econet-eth patch 105 (per-flow counters from the PPE accounting groups) | `…/105-…` | drop the patch; at runtime `en75_ppe_acnt=0` |
| econet-eth patch 106 (GDM2 uses its own register block at FE+0x1400) | `…/106-…` | drop the patch (no runtime change: GDM2 is not enabled on this board) |
| econet-eth patch 107 (PPE egress through GDM2; debugfs `test_bind` 1/2/0) | `…/107-…` | drop the patch; at runtime nothing binds unless `en75_ppe=1` |
| econet-eth patch 108 (QDMA RX interrupt moderation, `ethtool -C eth0 rx-usecs N rx-frames M`) | `…/108-…` | drop the patch; at runtime `ethtool -C eth0 rx-usecs 0 rx-frames 1`, or load with `rx_coal_usecs=0` |
| econet-eth patch 109 (probe always quiesces the PPE: GLO_CFG, FLOW_CFG, cache, table base; remove points the GDM ports back at the CPU before stopping it) | `…/109-…` | drop the patch |
| netifd packet-steering: MIPS GIC fix, then SMT siblings left out (eth0 RPS = CPUs 2-3) | openwrt `package/network/config/netifd/files/usr/libexec/network/packet-steering.uc` | revert those two commits; at runtime `uci set network.@globals[0].packet_steering=0` |
| Board steering hook: no longer forces RPS off; keeps the mt76 NAPI threads on core 1 (§5.3) | `configs/files/usr/libexec/platform/packet-steering.sh` | delete the file, `/etc/init.d/packet_steering reload` |
| iperf3, libiperf3, ethtool | box overlay | `apk del iperf3 libiperf3 ethtool` |

Driver swaps on the box use `/tmp/ethswap.sh`: arm an auto-revert (stock module back after 120 s unless
`/tmp/hwaccel-ok` exists, reboot at 300 s), rmmod/insmod, rebind `mt7530-mmio` if needed. Each swap is a
~15 s LAN outage. DSA holds a device link to econet_eth, so the switch is unbound and rebinds itself.
Leave the ok file in place until the guard's reboot deadline has passed, even after `kill`ing the guard. On 2026-12-01 the box rebooted almost exactly 300 s after a guard (`chip-docs.md` §9) had been killed and its ok file deleted at the end of the session. Whether that guard caused it was not confirmed.

## 7. EIP-93 crypto engine

Status 2026-12-01: **fixed and enabled in the DT; the driver stays an optional package.** With
econet patches 047 and 322-326, every algorithm the driver registers passes the kernel's full self-tests
(`CONFIG_CRYPTO_SELFTESTS_FULL`), and the engine is 3.5-6x faster than the CPU at IPsec packet sizes.
The `crypto@1fb70000` node in `en7528.dtsi` is now `okay`. `kmod-crypto-hw-eip93` stays `=m`, so no
image loads the driver unless the package is installed. Installing it autoloads it (OpenWrt's
`AutoLoad,09`).

Hardware: EIP-93 rev 3.0p1, PE_OPTION_1 0x000FE007 (DES/3DES, ARC4, AES-128/192/256, MD5,
SHA-1/224/256, the `ies` feature set), GIC shared 28, out of reset at boot. The probe prints
`EIP93:3:0:1,PE(0xfe007:0x41710041)`. Kconfig: patch 321 (upstream in v7.1).

What it serves: kernel IPsec ESP (`authenc(hmac(sha1/sha256),cbc(aes))`, `rfc3686(ctr(aes))`), and
dm-crypt/LUKS with aes-cbc. ccm/gcm built on its `ctr(aes)` also work. AF_ALG users work too
(`openssl` afalg, `cryptsetup`). What it can't serve: WireGuard (ChaCha20-Poly1305), uhttpd/mbedtls/OpenSSL
TLS without AF_ALG, SSH, or AES-GCM as a single engine operation. The box runs no IPsec today, so the
value is for owners who add strongSwan/xfrm.

### 7.1 How it was tested without a new image

The running image has no `CONFIG_CRYPTO_SELFTESTS`, no OF overlays and no configfs. The kernel's own
tests were run as modules from `tools/test/eip93/` (`build.sh`; they load only on a kernel from the
same build tree):

- `bind/eip93bind.ko` creates the platform device for the disabled DT node (`of_device_alloc` +
  `device_add`). That is enough to probe the driver from /tmp.
- `tm/eip93tm.ko` compiles the kernel's `crypto/testmgr.c` with `SELFTESTS_FULL` forced on. It runs
  `alg_test()` on the driver names in `tests=`, and `fuzz_iterations=`/`seed=` work as in the kernel.
  It prints `eip93tm: RESULT <alg> (<driver>) PASS|FAIL` and never stays loaded.
- `ctr/eip93ctr.ko` compares ctr(aes-eip93) with ctr(aes-generic), data and output IV. It covers counter
  wraps and odd lengths (`sweep_base=` for a 128-length sweep).
- `dir/eip93dir.ko` runs decrypt then encrypt on one tfm.
- `tc/tcrypt.patch` adds 1420 B and 4096 B sizes and an authenc speed mode (699, `alg=` with the
  driver name).
- Box side: `box/load.sh`, `box/tm.sh "$(cat all.txt)" fuzz_iterations=2000`, `box/speed.sh 600
  "cbc(aes-eip93)" klen=16 num_mb=8`. Use `insmod`, because OpenWrt's modprobe drops the parameters.
  Cut dmesg output at a unique kmsg marker, since a line count breaks once the ring buffer is full.

A final check of the `selftest: passed` lines in /proc/crypto still needs a local image with
`CONFIG_CRYPTO_SELFTESTS=y` and `_FULL=y` (not to be committed).

### 7.2 What was wrong (all on the driver side; the engine is fine)

The unmodified driver passed at 100 fuzz iterations. At 1000-2000 iterations, `ctr(aes-eip93)` and
`rfc3686(ctr(aes-eip93))` failed, and so did ccm/rfc4309 built on them. A decrypt-then-encrypt probe
found a third bug that testmgr never hits.

1. **CTR tail (patch 322).** With a length that is not a block multiple, the engine sometimes gets the
   last byte of a partial block wrong. Lengths of 0x40a mod 0x800 (1034, 3082, 7178 ...) fail roughly
   half the time; byte len-2 is written with the value of byte len-1. It is not a race or a cache
   effect: an uncached read at completion and again 200 µs later gives the same bytes, and the buffers
   were page-aligned bounces. The fix gives the engine whole blocks for CTR: the request is bounced,
   padded with zeros to the block size, and only `cryptlen` bytes are copied back. With it there were 0
   mismatches in 1368 probe cases and 5×128-length sweeps, and 3×10000 fuzz iterations passed.
2. **CTR output IV (patch 323).** The driver copied the engine's saved counter. That loses the carry
   on an exact 32-bit wrap (ctr …ffffff00 + 4096 B), and for rfc3686 it wrote the nonce into
   `req->iv`. The fix computes the output IV in software as iv + ceil(len/16) (a 128-bit add) and leaves
   rfc3686 alone.
3. **Shared SA record (patch 324).** `decrypt()` set DIRECTION_IN in the one SA record per tfm, so a
   later `encrypt()` on the same tfm decrypted (cbc/ecb AES and 3DES; CTR is symmetric). The fix keeps
   two records per tfm, written at setkey time.
4. **Destination cache lines on a non-coherent SoC (patch 325).** The EN7528 has no IOCU, and the
   1004Kc has `cpu_needs_post_dma_flush()` false, so nothing invalidates after DMA. ccm's decrypt puts
   its 16-byte tag block (in the request context, sharing a line with scatterlists the driver walks
   after mapping) first in the in-place CTR request. The line comes back stale and every rfc4309
   decryption fails with -EBADMSG. The fix: on non-coherent devices, destination segments must start
   and end on `dma_get_cache_alignment()` (128 B here) or they are bounced.
5. **Atomic allocations (patch 326).** SA state and bounce buffers were allocated with GFP_KERNEL even
   for IPsec requests from softirq. They now use GFP_ATOMIC unless `CRYPTO_TFM_REQ_MAY_SLEEP`.
6. Patch 047 backports upstream 9503ab5a1d0e (v7.1), which renames `ebc(des-eip93)` to `ecb(des-eip93)`.

Results with all patches (seed 1, `fuzz_iterations=2000`; ccm/gcm 3000, ctr 10000): **36/36 pass, no
WARN/BUG.** That covers ecb/cbc aes, ctr(aes), rfc3686, ecb/cbc des and des3_ede, md5/sha1/sha224/sha256,
hmac×4, all 16 authenc combinations, and ccm(aes), rfc4309, gcm(aes) and rfc4106 built on ctr(aes-eip93).
No algorithm had to be disabled. The series applies to pristine 6.18.66 + hack 926 + 321 and gives
exactly the tested source.

Not fixed, pre-existing upstream:

- When the descriptor ring (512) was full, `eip93_send_req()` called `usleep_range()`, even for atomic
  (IPsec) requests. Repaired in 7.2e.
- AEAD needs a constant assoclen per tfm (`setassoc`).
- The standalone hashes (md5/sha*-eip93, hmac) are slower than the CPU at every size. One-shot sha1:
  0.3 vs 4.1 MB/s at 16 B, 12.7 vs 19.2 MB/s at 8 KB. They register at priority 300, the same as the
  `-lib` versions, which register first and therefore win the tie. In authenc, by contrast, hashing is
  free because it runs in the same pass.
- OpenWrt hack 926 (software fallback for AES requests ≤ 512 B) tests `AES_KEYSIZE_128 ? …` instead of
  the key length, so the 512 B threshold applies to every key size. That is harmless.

### 7.2b Hash results at address 0 (2027-01-02, openwrt-patches/0091)

**Every image since v2026.12.4 that loads the driver had this fault**: the Nokia G-2425G, DASAN H660GM-A
and RH821GWV-DG (with RH802W). The JCOW407/414 device tree has the engine too, we publish no image for
them. The MT41P (EN7523) leaves the driver out, and its RAM starts at 0x80000000, not at 0.

- A hash request takes its digest from the state record. The driver left the destination of the descriptor
  at 0, but it also sets COPY_DIGEST, so the engine writes the digest (16-32 bytes) there as well. On the
  EN7528 RAM starts at physical 0 and the kernel gives that page away like any other.
- The self-tests (patch 0037) run hashes at every start, so the first 32 bytes of memory were overwritten
  at every start. What was there decides what the user sees. On an H660GM-A it was once the start of
  libc.so: no program started any more (ELIBBAD). The first 16 bytes were the digest of the last vector of
  `md5_tv_template`. [V] for the bytes, [I] for the address (from the missing destination).
- The self-tests can't find it: every result is right. It is in mainline too (7.4-rc5), from the first
  version of the driver. There it does not show on Airoha, where no RAM is at 0; MT7621 has RAM at 0.
- 328 gives hash requests a page of the driver's own as destination. 329 repairs two error paths: a refused
  request ended twice (ESP would free the packet twice; upstream took the same change on 2026-11-27 from
  Gleb Pesin), and a failed `idr_alloc()` was ignored.

`tools/test/eip93/test.sh` is the check that would have caught it. It builds the driver the firmware gets
as a program, with a made-up engine that only may touch what the driver mapped for it, and compares all 32
algorithms with OpenSSL. Without 0091 it says "the engine writes 16 bytes at address 0x0, which nobody gave
it". It can't know what the chip does on its own (7.2, 1 and 4): that stays with `tm` on a router.

With a full ring (512) the driver slept, also for callers that must not. 0095 repairs that (7.2e).

### 7.2c Large requests and three small faults (2027-01-02, openwrt-patches/0092)

Found while reading the driver for 7.2b and with its test, all with the made-up engine. Then run on an
H660GM-A (below).

- 330: a descriptor's length has 20 bits and the driver did not check. Of 1 MiB + 80 bytes the engine did 80,
  and the request ended without an error. The one user that sends such requests is the network share, when a
  client uses SMB encryption: ksmbd's gcm(aes) takes its ctr(aes) from this driver (up to 4 MiB at once).
  [V] on a router, below. Shares without encryption never use the engine.
- 331: bounce buffers are one piece of memory as long as the request. None free: software now (AES), before
  an error. Bounce buffers of a request that failed were never given back.
- 332: a hash request was touched after its owner could have freed it.
- 333: authenc with an authentication key of more than 64 bytes made wrong tags. IPsec's keys are shorter.

For a router there is `tools/test/eip93/big`: the engine encrypts up to 4 MiB at once, software decrypts, every
byte is compared. Without 330 it reports wrong bytes from 1 MiB on.

On an H660GM-A, driver loaded from memory [V]: 30 of 30 large jobs right (with only 0091, AES-CBC was wrong from
1 MiB + 80 on), and the self-tests with random data passed. A 20 MiB file to an encrypted share and back over WiFi:

| Driver | File | To the router |
|---|---|---|
| 0091 only | **wrong both ways** | 9.7 MB/s |
| none, CPU alone | right | 7.8 MB/s |
| 0091 and 0092 | right, twice | 14.4 and 13.7 MB/s |
| 0091 and 0092, share signed, not encrypted (CPU does the signing) | right | 8.4 MB/s |

### 7.2d AES-CMAC, and signing for the network share (2027-01-02, openwrt-patches/0093)

Draft. Tested on a PC with a made-up engine and in two runs on an H660GM-A, modules from memory (below). Where it
helps: `notes/research/crypto-engine-uses.md`.

- **The engine has no CMAC.** It is AES-CBC of which only the last block counts, so `cmac(aes-eip93)` lets the engine do
  that. The CPU prepares the last block. What the engine writes goes to a buffer that is cleared. Up to 1,024 B, and
  messages that come in parts, go to the CPU.
- **Pieces of 16 KiB.** A long message uses two small buffers in turn. While the engine works on one, the CPU
  copies the other. No large buffer is needed.
- **The network share** (337): ksmbd signs and checks with the CPU only. Messages of 8 KiB and more now go to the
  engine, if there is one; on any error the CPU does it.

Measure on a router: `tools/test/eip93/box/modes.sh` (speed and CPU load of each mode, CPU against engine, about a
minute), correctness with `box/modes.txt` and `big/`.

**On an H660GM-A [V]**, one run, 0.7 s for each figure, MB/s. The router was not quite idle, so single figures may be off by a fifth:

| Mode, size | CPU | kernel's own way with the engine | 0093 |
|---|---|---|---|
| AES-CMAC, 64 KiB / 1 MiB | 12.5 / 12.1 | - | **51.0 / 53.8** |
| AES-GCM, 64 KiB / 1 MiB | 4.6 / 6.2 | 12.1 / 9.9 | - |
| AES-GCM, 1,424 B, 8 at once, AES-128 / 256 | 7.4 / 6.2 | 12.5 / 11.2 | - |
| AES-CBC + SHA-256, 1,424 B, 8 at once, AES-128 / 256 | 4.6 / 6.5 | 43.6 / 45.4, one pass | - |
| AES-XTS, 4 KiB, 8 at once, AES-128 / 256 | 14.1 / 10.7 | 59.7 / 49.0 | - |
| GHASH alone, 16 KiB | 18.0 | - | - |

A 32 MB file to a signed share over WiFi, one run: 10.2 MB/s before, **18.9 MB/s** after. CPU time for 1 MB to / from the
router: 264 / 230 ms before, **119 / 111 ms** after.

A second run had the driver with AES-CMAC alone (the first one had a draft of our own AES-GCM in it too). 32 MB there and back, twice:

| Share | To the router | From the router | CPU time for 1 MB | Checksums |
|---|---|---|---|---|
| signed | 20.7 and 22.2 MB/s | 20.9 and 22.4 MB/s | 110-142 ms | the same, both times |
| encrypted | 13.4 and 13.8 MB/s | 7.9 and 7.9 MB/s | 206-249 ms | the same, both times |

- Random data against the CPU passed. Large requests: 46 of 46 right. No warning in the kernel log.
- An encrypted share is slow from the router to the PC. 0093 does not touch that: the CPU time for 1 MB was the same
  before it (202 ms). That speed was not measured before, and why it is slower than the other way is not known.

### 7.2e The tag of IPsec's packets, a full ring, and no copies (2027-01-02, openwrt-patches/0094 to 0096)

**0094 is a repair of correctness and security.** IPsec packets carry a tag that shows that they are
authentic. In the mode this driver uses, the engine makes the digest but does not compare it with the
tag. The driver has to do that and did not, so `authenc()` with this engine did not refuse a packet that was not
authentic. Our images have no IPsec VPN, and the network share does not use `authenc()`. Who added
IPsec to an image themself should take one with 0094.

- 336: the engine leaves its digest in the state record, and the driver compares it with the tag in constant
  time. No digest there, a message shorter than its tag, or a tag of a length the engine can't make: refused (since 0100 the processor makes those, 7.2f).
- 3361: a request can be several pieces for the engine. An error in any of them is now an error of the request.
  Before, only the last one counted.
- 3362: loading the driver said "failed to allocate transform for cmac-aes-eip93: -22" unless something
  had used `cmac(aes)` before.
- 338 (0095): a request that may not sleep is refused when the ring is full, before any part of it is queued. The
  packet is lost, as in any full queue. The hash code still waits; IPsec does not use it.
- 339 (0096): up to eight results for one interrupt and one register write. The engine writes the result of a
  command to the same place of the result ring, so no lookup is needed.
- 340 (0096): IPsec's packets are encrypted where they are. IPsec owns the packet and says with
  `CRYPTO_TFM_REQ_DMA_QUIET` that nobody touches the cache lines at its ends meanwhile. Requests without
  that promise get one copy instead of two.

Per packet of 1,424 bytes, 32 waiting, counted by the PC test:

| | With 0094 only | With 0096 |
|---|---|---|
| Bytes copied | 2,896 | **0** |
| Pieces of memory taken | 5 | **0** |
| Memory flushed from the cache | 3,080 bytes | 1,448 bytes |
| Registers read / written | 3 / 6 | 0.4 / 0.8 |
| Interrupts | 1 | 0.13 |

**On an H660GM-A [V]**, modules from memory, AES-CBC + SHA-256, a new packet for each that ends. Busy: 100 is one
CPU of four; it comes from the clock tick and jumps between 16 and 43 for the same work.

| Packets | With 0094 only, Mbit/s / busy | With 0096 |
|---|---|---|
| AES-128, 1,424 bytes, seal | 481 / 108 | **492 / 16** |
| AES-128, 1,424 bytes, open | 473 / 107 | **506 / 43** |
| AES-256, 1,424 bytes, seal | 360 / 113 | **366 / 37** |
| AES-128, 272 bytes, seal | 145 / 101 | **356 / 70** |

The engine is at its limit now, and nearly a whole CPU is free for the rest. Before the timing, 2,360 packets of any
length and place were compared with the CPU's result: all right, with both drivers, and every one of about 4,700
changed packets was refused. **Not tested yet: a real IPsec connection**, and other routers than the H660GM-A.

`tools/test/eip93/test.sh` checks all of this with the made-up engine. That engine used to compare the tag itself, so
the test could not see that the driver did not. Now it behaves like the chip.

### 7.2f Tags of every length (2027-01-02, openwrt-patches/0100)

The engine counts in 32-bit words, and keeps the length of the header with the key. `authenc()` now takes every length
the crypto API knows: what the engine is not made for, the processor does, the whole message, and compares the tag in
constant time (341). The processor gets

- a tag, a header or a text whose length is no multiple of 4 bytes;
- a header of more than 1,020 bytes, or of another length than that of the first message with the same key;
- a message without text, and one of more than 1,048,448 bytes.

Everything else goes to the engine as before. IPsec as we set it up (tags of 16 bytes, one length of header for each
connection, whole blocks of text) stays on the engine. In an image that has no software for one of the algorithms, these
lengths are refused, as before. The one place that decides is `eip93_aead_engine_can()`.

`tools/test/eip93/test.sh` tries every tag length of every algorithm with such headers and texts, many with one key, also
changed ones, and also without the software. **Not run on a router yet.** To do there: the kernel's random test of
`authenc()` (`CRYPTO_SELFTESTS_FULL`), and the changed packets of 7.2e once more.

### 7.3 Speed (tcrypt, `sec=1`, AES-128, 8 requests in flight, MB/s, encrypt)

| size | cbc(aes) CPU | cbc(aes-eip93) | cbc eip93 raw¹ | ctr eip93 raw¹ (CPU 9.5-13.9) | 3DES-CBC CPU | 3DES eip93 | authenc sha1+aes CPU | authenc eip93 | authenc sha256+aes CPU | authenc eip93 |
|---|---|---|---|---|---|---|---|---|---|---|
| 16 | 8.0 | 7.6 | 0.6 | 1.2 | 2.4 | 1.2 | 1.5 | 1.1 | 1.4 | 1.1 |
| 64 | 11.3 | 11.0 | 2.8 | 4.7 | 2.6 | 4.6 | 3.5 | 4.5 | 3.3 | 2.8 |
| 256 | 12.6 | 12.3 | 21.6 | 31.3 | 2.7 | 31.0 | 5.9 | 17.0 | 6.0 | 10.4 |
| 1024 | 13.0 | 49.4 | 46.3 | 50.2 | 2.7 | 52.8 | 7.2 | 40.3 | 7.5 | 32.9 |
| 1420-1424 | 13.1 | 46.5 | 40.1 | 46.7 | 2.7 | 42.9 | 7.5 | **44.8** | 7.6 | **39.6** |
| 8192 | 13.1 | 64.9 | 63.7 | 65.1 | 2.75 | 69.7 | 7.7 | 58.8 | 7.9 | 58.1 |

¹ A build with the hack-926 fallback threshold set to 0, so the engine handles every size.

Crossover:
- **With requests in flight** (IPsec, multi-buffer): AES at 64-256 B, 3DES and authenc(sha1) at 16-64 B,
  authenc(sha256) at 64-256 B.
- **One request at a time** (`num_mb=1`, synchronous callers like dm-crypt per sector): the raw engine
  does 6.4 MB/s at 256 B, 11.7 at 512 B and 20.1 at 1 KB, against 12.5-13 MB/s for the CPU. So the
  crossover is 512 B-1 KB, and hack 926's 512 B AES fallback is about right.
- **At IPsec MTU size**, ESP with HMAC-SHA1 runs at 44.8 vs 7.5 MB/s (6.0x), and with HMAC-SHA256 at
  39.6 vs 7.6 MB/s (5.2x). The CPU is free while the engine works.

To use it on an image built with these patches: `apk add kmod-crypto-hw-eip93` (it pulls in authenc,
des, md5/sha1/sha256). Check `grep -A3 eip93 /proc/crypto` (driver/priority 1500 for ciphers and
authenc).

## 8. PPE (HW NAT) port: econet-eth patch 102

### 8.1 Source and licence

- Base: community pull request https://github.com/cjdelisle/econet_eth/pull/18, head
  `36ad1d6a00df3b2cdca54f3b1f07895026b10791`, based exactly on econet_eth `3ba0abe` (the commit OpenWrt
  builds) and on PR #13 (`a31f0c4451e5643bbc35ffb2e7dc05053eb6d755`). Authors Emre Yavuzalp and Sergey.
  Every new file is `SPDX-License-Identifier: GPL-2.0-only`, the same as econet_eth. Modelled on mainline
  `mtk_ppe.c` / `mtk_ppe_offload.c`.
- Rebased onto patches 100 + 101 (no rejects). The merged RX path was then fixed by hand.

### 8.2 How it works

nft flowtable with `flags offload` (fw4 `flow_offloading_hw=1`)
→ `ndo_setup_tc(TC_SETUP_FT)` on the DSA user port, passed to the conduit (econet_eth GDM1), or an
indirect flow block for bridge/VLAN uppers
→ `FLOW_CLS_REPLACE` builds an 80-byte FoE v1 entry
→ the entry is bound when the hardware reports the flow's slot.

The EN7528 hash can't be reproduced in software. Instead the engine learns an UNBIND entry by itself
(search-miss action FORWARD_BUILD) and asks for a bind with CPU reason 0x0e/0x0f in the RX descriptor.
The RX path then finds that slot from the descriptor's `ppe_entry` (scaled by 2.5, mod 16384) or by
scanning, and writes the prepared entry there as BIND.

| Offloaded | Not offloaded |
|---|---|
| IPv4 NAPT (SNAT/DNAT/masquerade, TCP+UDP) and IPv4 routing | IPv6 NAT; 6RD / DS-Lite (not wired) |
| IPv6 5-tuple routing | flows to or from Wi-Fi (PCIe radios, no WED on EN7528) |
| egress to a DSA port via the MTK special tag; egress through GDM2 (WAN MAC, patch 107, **untested**, §13) | egress to anything other than GDM1/GDM2. GPON upstream may need the WAN QDMA (PSE port 6) and a GEM/T-CONT channel instead of GDM2 (§13) |
| up to two VLAN tags pushed; PPPoE session push; per-flow byte/packet counters from the accounting groups (patch 105, §10) | counters for more than 63 bound flows at once (the rest wait their turn, §10) |
| aging: lastused from the bind timestamp; flows expire from the flowtable and from the PPE | box-terminated traffic (that is plain CPU work) |

**Runtime switches.** The PPE stays off unless the module is loaded with `en75_ppe=1` (default 0). With it
off, `ndo_setup_tc` returns -EOPNOTSUPP like the stock driver, and fw4's `nft_try_hw_offload` probe falls
back to the software flowtable. With it on, nothing is bound until a flowtable with `flags offload` asks
for it (fw4 `flow_offloading=1` + `flow_offloading_hw=1`). `en75_hw_stag` (default 1) sets GDM `stag_en`,
and only when the PPE is on.

**Changes against PR #18:**
- `en75_ppe` defaults to off.
- `stag_en` is gated on the PPE being on.
- RX: patch 101's alignment and checksum handling are kept. The `ppe_entry` hint is always read; PPE
  hints are only acted on when the PPE exists. (The merge had left `hash` uninitialised when
  `rx_ppe_hash=0`.)
- Stats: PR #18 reported `lastused = jiffies` on every `FLOW_CLS_STATS`, so no flow ever expired. Now the
  idle time is computed as now − ib1 bind timestamp. The FE timestamp at FE+0x10 ticks at 1 Hz (measured:
  +5 in 5 s). If the engine has already aged the bind away, the flow is re-armed (debugfs diag
  `hw_aged`) and the next miss binds it again.
- Teardown: `FLOW_CLS_DESTROY` clears the slot. rmmod → `en75_ppe_stop` → flow-block unregister,
  rhashtables freed, PPE GLO_CFG=0. On link down, nf_flowtable's NETDEV_DOWN cleanup tears the flows down
  through `FLOW_CLS_DESTROY`.
- Debug: `/sys/kernel/debug/econet_ppe/{diag,foe,foe_slot,test_bind}`. `foe` prints table occupancy
  (`states: invalid/unbind/bind/fin`).

### 8.3 Test topology (no PC root, no owner)

A one-way UDP NAT hairpin on lan1. The PC sends UDP to 192.168.1.254:7000. A temporary nft table
`inet hwaccel_test` DNATs it to PC:7001 and masquerades it. The packet is routed in on lan1 and back out
on lan1 through br-lan, and arrives at the PC with the box as its source. That is a real forwarded and
NATed flow over the DSA port.

The table has its own flowtable on `lan1` (none, plain, or `flags offload`) and a `flow add` rule in a
forward chain at priority filter−5. fw4's ruleset and the live config were not touched; the table was
deleted after each run. Measured from the PC NIC `rx_packets` (delivery), box `/proc/stat` (CPU) and
econet_eth IRQ counts. Tools are in the session scratchpad (`hairpin/run.sh`, `udpblast.c`).

lan1 links at 100 Mbit/s (§2), so 1400-byte runs are wire-limited at ~8.5k pps. When the box can't keep
up, the switch sends PAUSE frames and the PC's sender slows down: the achieved rate is the forwarding
ceiling.

### 8.4 Results

| Run (15 s, single UDP flow) | CPU path (no flowtable) | SW flowtable (= fw4 `flow_offloading=1`) | HW flowtable (`flow_offloading_hw=1`, `en75_ppe=1`) |
|---|---|---|---|
| 1400 B, 8000 pps (92 Mbit/s wire) | 100% delivered, CPU 27% total (one CPU 67%) | 100%, CPU 3% | 100%, **CPU 1%** |
| 64 B, 85k pps offered | **capped at 62k pps** (PAUSE), CPU 38% total, one CPU 86% | capped at 59k pps, CPU 35% | **85k pps, all delivered, CPU 1%**; 342 econet_eth IRQs in 15 s vs 487k on the CPU path |
| 1400 B, 4000 pps for 50 s (longer than the 30 s flowtable UDP timeout) | — | — | stayed `[HW_OFFLOAD]`, bound once, 583 IRQs in 50 s |

- **Aging.** After the 50 s run, the flow was still bound 15 s later (the engine had aged the bind, UDP
  delta 12 s, which the stats path picked up as `hw_aged=1`). 45 s after the last packet the flowtable
  had expired it, and the FoE table was back to `bind=0`.
- **Teardown on rmmod.** rmmod was run with a bound flow carrying 2000 pps, followed by insmod of the
  image driver. No warnings. The flow fell back to the software flowtable (`[OFFLOAD]`) and the PC kept
  receiving 2002 pps.
- **Table occupancy** during the tests: 16384 entries. 1 bound per offloaded flow; 3-14 UNBIND entries
  the engine learned from other traffic (ARP, mDNS, SSH); the rest invalid.
- **TX checksum** (patch 102, PPE off): box TCP TX 94 → 81 cpu%/100Mb. UDP and TCP RX/TX were verified
  with iperf3.
- **Open issue.** One run offered 64 B at up to 300k pps. The PC achieved 80k, so the CPU was saturated
  before offload. The flow got a software flowtable entry (`[OFFLOAD]`), but the HW add never reached the
  driver in 25 s (`repl_ok` unchanged, so it was not rejected either). Possibly the nf_flowtable offload
  work is starved under that load. The same test at 85k pps bound at once. Not isolated; worth a retest
  once §9 is fixed.

### 8.5 Owner test plan

A real test needs two L3 segments behind the switch, for example WAN on a LAN port. lan1 stays as it is.

1. Install an image that has patch 102. It is inert until enabled.
2. Put lan4 in its own network with a second device, for example `wan2` 192.168.50.1/24 in the wan zone
   with masquerade. Or plug a real upstream router into lan4 as WAN.
3. Enable the PPE, which reloads the only LAN driver for about 15 s:

   ```
   rmmod econet_eth; insmod econet-eth en75_ppe=1
   ```

   To make it permanent: `echo "econet-eth en75_ppe=1" > /etc/modules.d/90-econet-eth`, and the same in
   `/etc/modules-boot.d/`.
4. In LuCI, Network > Firewall > Routing/NAT Offloading, choose "Hardware flow offloading". This is
   fw4 `flow_offloading=1`, `flow_offloading_hw=1`.
5. Run iperf3 from a LAN client to a host behind lan4.
   - Expect `[HW_OFFLOAD]` in `/proc/net/nf_conntrack`.
   - Expect `bind=` > 0 in `/sys/kernel/debug/econet_ppe/foe`.
   - Expect near-idle CPU in `top`.
   - Expect line rate if both links are at 1 Gbit/s.
6. Check expiry. After stopping traffic, the entry should leave `[HW_OFFLOAD]` within about 30-45 s and
   `bind=` should drop.
7. Revert:
   - Set offloading back to software or none.
   - `rmmod econet_eth; insmod econet-eth` (or reboot).
   - Remove `en75_ppe=1` from modules.d.

### 8.6 Next steps

| Item | Effort |
|---|---|
| GPON/PON egress: GDM2 egress is in (patch 107, §13); test it once a PON netdev exists, and add the WAN QDMA (PSE port 6) + GEM/T-CONT channel if GPON upstream needs it | medium, after the PON driver works |
| Per-flow counters | done (patch 105, §10) |
| Upstream the stats fix to PR #18 | small |
| Retest the open issue in §8.4 | small |

### 8.7 Should the next image load the PPE (`en75_ppe=1`) by default?

**Recommendation: yes, in the next test image (slot B), with fw4 hardware offload
(`flow_offloading_hw`) still off by default.** With `en75_ppe=1` and no `flags offload` flowtable, the
engine runs and learns, but binds nothing. Only the owner's LuCI choice ("Hardware flow offloading")
makes it forward.

Evidence for:
- 85k pps NAT at 1% CPU, against a 62k pps cap at 86% of a CPU on the CPU path (§8.4).
- Aging, expiry and rmmod teardown were clean (§8.4).
- Per-flow conntrack counters now work: 79,999 of 79,999 packets counted while `[HW_OFFLOAD]` (§10).
  The old blocker for per-client graphs is gone.
- With the engine on, RPS gets a real flow hash (patch 104). Box TCP RX measured 140.6 cpu%/100Mb with
  the PPE on, against 149.0 with it off, both at RPS `e`.
- The §9 lockup path is fixed (patch 103) and passed its repro again with patches 104-108.
- No warnings in any run with the PPE on.

Evidence against, or not yet shown:
- **It speeds up nothing on this box's real internet path yet.** The WAN is GPON, and GDM2/PON egress
  (patch 107) has not forwarded a packet (§13). Today only LAN↔LAN routing between L3 segments, or a
  WAN on a LAN port, would bind.
- `stag_en` changes how GDM1 handles the special tag whenever the PPE is on. It was exercised by every
  test here, but only on lan1 at 100 Mbit/s with one client.
- Wi-Fi flows are never offloaded (§8.2); they fall back to the software flowtable.
- The §8.4 open issue (an HW add never reaching the driver under a 300k pps overload) was not retested.
- Module swaps between PPE users can leave the engine in a bad state. On 2026-12-01 at about 21:00,
  after another session swapped a Wi-Fi HW NAT test build of econet_eth back to the image driver, the
  box answered ICMP but no TCP or UDP until it was power-cycled. TCP and UDP are what the PPE diverts.
  The image driver never touches the PPE when `en75_ppe=0`. Patch 109 makes every probe start from a
  disabled engine, and every remove hand the GDM forwarding back to the CPU first. Ship 109 in any
  image where the PPE can be loaded.
- Patch 109 on the box: with the PPE on and a flow bound, the engine read GLO_CFG 0x20d, FLOW_CFG
  0x3f7c0 and TB_BASE set, and GDM1 fwd_cfg 0x03f04004 (to the PPE). After unloading to the image
  driver, it read GLO_CFG 0x3603, FLOW_CFG 0, TB_BASE 0 and GDM1 0x03f00000, the same as at power-on.
  TCP 22, TCP 53 and DNS from the PC worked.
  - The image driver's probe resets the frame engine (reset controller), which also returns the PPE
    to its power-on values (GLO_CFG 0x3603, FLOW_CFG 0). So leftover PPE registers are unlikely to
    explain the 21:00 outage on their own; another FE or switch setting may have been involved.
    Not found.

So: load the engine by default in the next slot-B image, so it gets runtime across real traffic. Make
fw4 hardware offload the default only after the owner test (§8.5) and a GPON egress test (§13).

## 9. Finding: soft lockup when software forwarding is overloaded (pre-existing, fixed by patch 103)

Reproduced twice, the second time with the **image driver** (no patch 101/102, no PPE), so the HW NAT
port did not cause it.

- **Repro:** the hairpin of §8.3 on the CPU path (no flowtable), 1400-byte UDP offered at 84k pps from a
  1 Gbit/s PC. lan1 is at 100 Mbit/s with flow control rx/tx, so the switch is in a PAUSE storm.
- **What happens:** within about 2 s of the start, `napi/qdma0_eth` on CPU0 stops yielding. The watchdog
  reports "soft lockup - CPU#0 stuck for 22s", and `softlockup_panic=1` reboots the box. The box came
  back on slot B by itself both times, in about 60 s.
- **Traces** (ramoops): `gro_cell_poll` → `napi_complete_done` → `netif_receive_skb_list` →
  `br_handle_frame_finish`; the second time in `nft_do_chain`. Both under `napi_threaded_poll_loop` →
  `__local_bh_enable_ip` → `net_rx_action`.
- **Not a trigger:** the same flow at 8k pps, the 1 Gbit-offered HW-offloaded runs, and 64 B at 85k pps
  offered.
- **Cause:** see §9.1. There were two bugs: a use-after-free on a full TX ring, and forced threaded
  NAPI that never yields on this PREEMPT_NONE kernel.
- **Why it matters:** any LAN host that sends routed traffic faster than 100 Mbit/s into a
  flow-controlled port can reboot the router. It needs a fix in econet_eth.
- **Interim mitigations (superseded by patch 103):** `ethtool -A lan1 rx off tx off` (no PAUSE), or HW
  offload, which keeps the flow off the CPU.
- **Rule:** this was "two hangs on the same step", so overload tests stopped there.

### 9.1 Root cause and fix (econet-eth patch 103)

All 256 TX queues of a GDM netdev feed one 128-descriptor QDMA ring. Under the repro, lan1 egress is
paused, so the ring fills, and the full-ring path was wrong in three ways:

1. **Use-after-free.** `en75_dev_xmit()` freed the skb on `-EBUSY` and then returned `NETDEV_TX_BUSY`.
   On `NETDEV_TX_BUSY` the qdisc keeps the skb and requeues it, so a freed skb went back on the queue
   and was later sent and freed again. The memory had meanwhile been reused for received skbs, which
   corrupted the RX lists. That is why both traces sat in the RX/bridge/nft path and the NAPI thread
   never finished.
2. **Lost wake-up.** Only the current skb's TX queue was stopped, and only after the ring lock had been
   dropped. A completion could run in between and miss it.
3. **Stranded queues.** A completion only woke the TX queue of the skb it reclaimed. A queue stopped by
   the drop path had nothing in flight, so it was never woken.

A third run of the repro, with only this part of the fix and threaded NAPI, still locked up. That trace
(ramoops) is CPU0 in the `napi/qdma0_eth` kthread, forwarding normally
(`gro_cell_poll` → bridge → `ip_output` → `dsa_user_xmit` → `en75_qdma_xmit`). It was not stuck in one
place; it simply never yielded. That is the second bug:

4. **Threaded NAPI never yields.** The driver forced `napi_dev->threaded = true`, and the kernel is
   `PREEMPT_NONE`.
   - In 6.18, `napi_threaded_poll_loop()` calls `cond_resched()` only after a poll that used its whole
     budget.
   - `napi_thread_wait()` returns without `schedule()` when the IRQ has already re-armed the NAPI.
   - At 1400 B, each RX poll takes fewer than 64 frames. The real forwarding work runs afterwards in the
     `local_bh_enable()` (DSA's gro_cell softirq), and meanwhile new frames re-arm the NAPI.
   - So the kthread loops without ever reaching a schedule point, and the soft-lockup watchdog panics.
   - At 64 B the budget is used up, the loop yields, and that is why 64-byte overload never locked up.

The fix for 1-3 follows airoha_eth and mtk_eth_soc:
- The ring counts its free descriptors.
- The TX queue is stopped under the ring lock when fewer than 8 remain.
- A full ring returns `NETDEV_TX_BUSY` with the skb untouched.
- Completions wake every TX queue of the netdev once a quarter of the ring is free.
- Closing the device returns the dropped in-flight descriptors to the free count and resets BQL.

The fix for 4: NAPI runs in softirq by default (module parameter `napi_threaded`, default 0).
`net_rx_action()` bounds each round to 2 ms / 300 packets and then hands off to ksoftirqd, which
reschedules.

**Audit of other paths.** There is only one `ndo_start_xmit` (GDM1 and GDM2/PON share it; each has
its own QDMA ring). The PPE code has no CPU TX path. The RX drop path frees skbs it owns. Patch 102's
TX checksum bits are rebuilt on every xmit attempt, so a requeued skb gets them again.

**Box results.** The coordinator's limits were 2 unfixed and 3 fixed runs, stopping after 2 fixed
lockups. Repro: CPU-path NAT hairpin, 1400 B offered at 84k pps, lan1 at 100 Mbit/s with PAUSE.

| Run | Driver | Result |
|---|---|---|
| unfixed ×2 (earlier) | image econet_eth, and the hand-loaded PPE build | soft lockup and panic within ~2 s, both times |
| fixed-1 | UAF fix only, threaded NAPI | survived 55 s; 100% forwarded at the 8.5k pps wire rate; **947 qdisc requeues** (the ring-full path ran cleanly); `tx_dropped` 0 |
| fixed-2 | same | **soft lockup** 26 s in (the threaded-NAPI trace above); box rebooted by itself |
| fixed-3 | final patch 103 (UAF fix + softirq NAPI) | **survived 55 s**; 100% forwarded at 8.5k pps; CPU0 86% softirq; 3 requeues; switch drops 0; box answered SSH throughout |
| confirm-1 | final patch 103 | 1400 B at 84k pps offered for **~375 s** (the sender overran the planned 120 s under PAUSE): no soft-lockup or RCU-stall messages, SSH 0.3-2 s per call throughout, 3510 ring-full requeues, switch drops 0, no reboot |
| confirm-2 | final patch 103 | **mixed** 64 B (60k pps offered) + 1400 B (84k pps offered) flows, PAUSE on, 120 s: CPU0 100% softirq (saturated), 92% forwarded (the rest dropped under saturation), SSH a steady 0.5 s per call, no lockup or stall messages, no reboot |

Softirq NAPI is also cheaper. Box TCP RX went from 144 to 119 cpu%/100Mb (probably from no kthread wake-up per
batch); TX stayed at 81. The trade-off is that RX processing stays on the IRQ CPU (CPU0) instead of
being spread out by the scheduler.

### 9.2 TX checksum offload check (patch 102)

The PC has no root and no capture tools, so the checks were made at the receiver.

- **iperf3 box→PC (box TX):** TCP and UDP, IPv4 and IPv6 link-local, at ~94 Mbit/s. 0 PC
  `InCsumErrors` (Tcp/Udp/Udp6), 0% UDP loss.
- **TCP integrity:** an 8 MB random file read over SSH had the same md5 on both ends.
- **Hardware fills it in, untagged and VLAN-tagged.** An AF_PACKET tool on the box (`csumtx.c`) sends
  UDP with `PACKET_VNET_HDR` + `NEEDS_CSUM` (CHECKSUM_PARTIAL) through lan1, so behind the MTK DSA tag.
  It runs untagged and with an 802.1Q tag (VID 0, which the PC accepts as untagged).
  - The PC receives on a socket and checks each payload.
  - With the checksum field **zeroed**, software would produce a wrong checksum, yet all 300/300 frames
    arrived intact in every case (IPv4/IPv6, untagged and VID 0). So the QDMA computes the whole
    checksum itself, pseudo-header included, through the DSA and VLAN tags.
  - Control: deliberately bad checksums are dropped by the PC (0/300).

Result: the offload is correct, and patch 102 leaves it on. Box-originated traffic in a VLAN (bridge
VLAN filtering with an IP on a tagged VLAN) uses the same path.

The csum test tools are in the session scratchpad (`csum/`).

## 10. Per-client counters with HW offload

**Who is affected.** The per-client traffic history (cortex-clientid) and the Insights view read nlbwmon,
and nlbwmon reads conntrack byte/packet accounting. The flowtable keeps that accounting up to date in two
cases: on the software path, and on the HW path when the driver returns counters in `FLOW_CLS_STATS`
(`nf_flow_offload_stats` → `nf_ct_acct_add`, with the flowtable `counter` flag that fw4 sets).

FoE v1 entries have no per-entry counters. So once a flow is bound in the PPE, its conntrack counters
stop growing: per-client graphs undercount HW-offloaded traffic, possibly down to near zero for a
long-lived bulk flow.

**Not affected:**
- per-port charts: DSA port counters come from the switch MIB, which counts HW-forwarded frames, as the
  hairpin runs showed;
- Wi-Fi charts;
- anything while the PPE is off (the default).

**Implemented: econet-eth patch 105, PPE accounting groups.** The EN7528 frame engine has 64 counter
groups at FE+0x2400 (`PPE_ACNT_*`, 16 bytes each: byte count low/high, packet count low/high). A bound
entry adds each frame it forwards to the group in its ib2 `port_ag` field (bits 23:18). The stock
firmware (`fe.c`, `acntGrpGeneralTable`) uses them for per-interface and per-device bandwidth.

Measured on this box (image driver, `en75_ppe=1`, the stock-style group 0x1f) [V]:
- The registers clear when read: a second read returns 0.
- The byte count is the egress frame without FCS. ib2 ALEN is clear (post mode). Each 1428-byte IP
  packet counted 1446 bytes: 14 Ethernet + 4 MTK tag (the flow left through a DSA port).
- A 4000 pps × 10 s hairpin counted 39,985 packets in group 31, while conntrack stayed at `packets=3`.
  That was the bug.

How the patch uses them:
- Each bound flow gets a group of its own, 1-63. Group 0 is the shared "none".
- On every `FLOW_CLS_STATS` the driver reads the group and reports the delta with
  `flow_stats_update()`. It subtracts the L2 bytes per frame: Ethernet, VLANs, PPPoE, and the MTK tag
  on DSA egress. conntrack then gets IP-level bytes, like the software path.
- If more flows are bound than there are groups, the rest wait in a FIFO and count into group 0, which
  is never reported. A flow whose group counted nothing since the last query hands it to the oldest
  waiter and queues up again. Busy flows keep their group; idle ones rotate.
- Moving a group rewrites only the ib2 word of the live entry, after checking that the slot still
  holds that flow as BIND.
- `en75_ppe_acnt=N` (default 63) caps the groups used; 0 turns the counters off.
- debugfs: `econet_ppe/diag` shows `acnt_groups used/total`, `acnt_waiting` and `acnt_rotate`.
  `econet_ppe/foe` shows `ag=` for each bound entry.

fw4 always writes `counter` on its flowtable (`ruleset.uc`), and with `flags offload` when
`flow_offloading_hw=1`. So `nf_flow_offload_stats` → `nf_ct_acct_add` is live [V, template read].

Results (module with patches 104-107, `en75_ppe=1`, hairpin with a `flags offload; counter` flowtable)
[V]:

| Test | Result |
|---|---|
| one flow, 1400 B, 4000 pps, 20 s | `[HW_OFFLOAD]` throughout; conntrack `packets` grew every few seconds to **79,999 of 79,999 sent**, 1428 bytes per packet (IP level); `ag=1`, `acnt_groups 1/63` |
| `en75_ppe_acnt=1`, flow A 3000 pps × 10 s, flow B starts 1 s later for 24 s | B waited at the 4 packets seen in software while A held the group. After A stopped, `acnt_rotate` went up and B took the group and counted on (33,291 packets in its last 14 s). A counted at its full 3000 pps while it held the group (28,084 packets by t=10 s). |

nlbwmon zeroes conntrack counters when it reads them, so a live `nf_conntrack` reading jumps back to
0 every 30 s or so. That is normal. The run above summed across those resets.

**Limits.** With more than 63 busy offloaded flows, the extra flows count nothing until a group frees
up. For a home router that is rarely reached. The usual case is a few bulk flows plus many short,
mostly idle ones, and the idle ones give their group up.

## 11. `csum_partial()` with `maddu` + prefetch (chip-docs plan #5)

**Status: already in the kernel; nothing to carry.** The plan was to port OpenWrt realtek's
`309-mips-csum-partial-maddu.patch` (3d1645ee26d6) to the econet target. OpenWrt has since moved it to
generic as `target/linux/generic/pending-6.18/344-MIPS-lib-use-maddu-and-prefetch-in-csum_partial.patch`
(818516b92c, 2026-10-23), with a 256-byte-ahead `pref` added, for every MIPS32r1-r5 target. Our base
(see `openwrt-patches/README.md`) is newer than that, so the econet kernel already builds it, and
an econet copy would no longer apply. Checked three ways:

- `build_dir/.../arch/mips/lib/csum_partial.o` disassembles to the `multu`/`maddu` loop with
  `pref 0x0,256(a0)`. The config has `CPU_MIPS32_R2`, `CPU_HAS_PREFETCH` and `DMA_NONCOHERENT`.
- On the box (kernel built 2026-12-01), the test module reads the live `csum_partial` text: 16 `maddu`
  and 1 `pref` in its first 512 bytes.
- The prefetch is safe on the 1004K for the reason the patch gives. `cpu_needs_post_dma_flush()` is false
  for the 1004K (no MAAR), and the loop only prefetches lines inside the buffer it is summing.

### 11.1 Correctness (off the box, then on it)

`tools/test/csum-bench/` holds a test module, `csumbench.ko`. It builds three copies of the routine from
the same tree:
- `addc`: the pre-patch `csum_partial.S`, made by reverse-applying 344.
- `maddu`: as shipped.
- `maddu-nopref`: as shipped, without `CONFIG_CPU_HAS_PREFETCH`.

It runs these three plus the running kernel's `csum_partial()`. It checks every length 0..1536 at every
source alignment 0..31, plus 13 large lengths up to 65000. It uses five data patterns (random, 0xff, 0x00,
ff/00 alternating, a ramp) and five seeds (0, 0xffffffff, 0x80000001, 0x0001ffff, random). Each folded
result is compared against a byte-at-a-time RFC 1071 reference. Then it times the variants. As a module,
it returns `-ECANCELED` from init, so it never stays loaded.

| Where | `checksum_kunit` (CONFIG_CHECKSUM_KUNIT) | csum_bench verify |
|---|---|---|
| QEMU 10.1.2 Malta, `-cpu 24Kc`, mips32r2 LE, kernel from the econet 6.18.66 source tree | 5/5 pass | 4,960,000 checks, 0 mismatches |
| same, `-cpu 74Kf` | 5/5 pass | 4,960,000 checks, 0 mismatches |
| the box (1004Kc, live kernel) | not built into this kernel | 4,960,000 checks, 0 mismatches (23 s) |

The PC has no `qemu-system-mipsel` package and no sudo. `tools/test/csum-bench/qemu-kunit.sh` builds QEMU
from the release tarball (mipsel-softmmu only), then builds a Malta kernel from a copy of the patched
econet source. The copy is made under `.build.lock`, without objects. The script adds KUnit and csum_bench
built-in and boots both CPU models. It needs a work dir on /home: `/tmp` is a 16 GB tmpfs and was full.

QEMU TCG timings are meaningless (it emulates `maddu` through a helper). The script also runs once with
`-icount shift=0`, where guest time follows the instruction count. Ratios there: addc/maddu-nopref =
1.83 at 16 KiB, exactly 33/18 instructions per 32 bytes, and addc/maddu = 1.73 (the `pref` adds one
instruction per 32 bytes).

### 11.2 Speed on the box (1004Kc, 900 MHz; CP0 Count at 450 MHz, so cycles = ticks × 2)

`insmod /tmp/csumbench.ko` was run once. First `accel-csum:` was written to /dev/kmsg and a 300 s reboot
guard was armed (a background subshell: `sleep 300`, then reboot unless `/tmp/csum-ok` exists). The
guard was disarmed afterwards by killing the subshell, and the files were removed. Killing the subshell
does not kill its `sleep 300` child, so that orphaned `sleep` stayed until it timed out on its own. It
was harmless, because the subshell that would have checked the flag and rebooted was gone, and the box
did not reboot. A cleaner guard would `kill` the whole process group, or poll the flag in a loop instead
of one long `sleep`. The module unloaded
itself, and the box was otherwise idle (load 0.7). Hot runs use one buffer, in batches of about 0.3 ms
with interrupts off, and keep the best of 7. Cold runs take 1460/576/64 bytes from each of 2048
separate 2 KiB kmalloc buffers. That is 4 MiB, far more than the 256 KB L2, so every line comes from DRAM,
as it does for a received frame after the non-coherent DMA invalidate. ns per call:

| Case | addc (old) | maddu (now) | maddu-nopref | kernel | old/now |
|---|---|---|---|---|---|
| hot 20 B | 111 | 110 | 111 | 112 | 1.0 (no loop under 56 B) |
| hot 64 B | 151 | 124 | 119 | 126 | 1.22 |
| hot 576 B | 742 | 461 | 440 | 463 | 1.61 |
| hot 1460 B | 1787 | 1084 | 1035 | 1085 | 1.65 |
| hot 1460 B, src+2 | 1799 | 1085 | 1035 | 1089 | 1.66 |
| hot 16384 B | 18886 | 10913 | 10346 | 10920 | 1.73 |
| **cold 1460 B** | **6633** | **2216** | 5955 | 2226 | **2.99** |
| cold 1460 B, src+2 | 6598 | 2083 | 5610 | 2083 | 3.17 |
| cold 576 B | 2614 | 1441 | 2342 | 1442 | 1.81 |
| cold 64 B | 371 | 344 | 344 | 354 | 1.08 |

- In cycles, a hot 1460 B call costs 1606 cycles (1.10/byte) for `addc` and 975 (0.67/byte) for `maddu`.
  A cold one costs 5968 cycles (4.1/byte) for `addc` and 1994 (1.37/byte) for `maddu`.
- Hot, `maddu` alone is worth 1.7x on the 1004K. The prefetch costs about 5% when the data is already
  cached.
- Cold is the case that matters, because an RX buffer is never cached after DMA. There the prefetch is
  the big part: `maddu-nopref` is only 1.1x faster than `addc`, and with the prefetch it is 3x.
- What it is worth per packet: GRO validates each received TCP segment once (`skb_gro_checksum_validate`
  → `csum_partial`) while the RX descriptor flags are zero (§4.3). A full-size segment now costs about
  2.2 µs, down from 6.6 µs. At 100 Mbit/s (≈8.1k segments/s) that works out to about 3.5% of one CPU
  less. This figure is **estimated** (segment rate × the measured per-call saving), not measured with
  iperf3. It is small next to the 160-170 cpu%/100Mb box TCP RX cost (§4.3), because most of the cost is the stack
  (§4.4). Forwarded flows in the PPE or the software flowtable are not checksummed per packet after setup.
- Not measured: a before/after iperf3 cpu%/100Mb. That needs a kernel without the patch, and we are not
  flashing for that. The microbenchmark is the measurement.
- Possible follow-up, not tried: the prefetch distance (256 B = 8 lines ahead ≈ 190 ns of hot loop) is
  close to the DRAM latency. A cold 1460 B call is still 2x the hot one, so 384-512 B might help a little
  on the 1004K. It would be an econet-only tweak to an upstream-pending patch. Measure it with this
  module before carrying anything.

## 12. IGMP/MLD snooping on br-lan (chip-docs plan #3)

**Status: partial, gated on patch 730.** The default is **not** in the image. It is staged in
`configs/staged/uci-defaults/90-g2425g-igmp-snooping`, outside `configs/files`, until the go/no-go test in
§12.3 passes on an image that contains openwrt patch 730 (§12.1). Patch 730 has not run on hardware.
Snooping without it drops LAN-joined groups before the CPU, which breaks IPv6 mDNS/ND for Wi-Fi and for
the box (§12.1).

**What the staged default does:** on the LAN bridge device, only while `igmp_snooping` is unset, it sets
`igmp_snooping 1`, `multicast_querier 1`, `snoop_igmp_version 3`, `snoop_mld_version 2`. uci-defaults
run on the first boot of an image **and on the first boot after every sysupgrade, including one that
keeps settings**. So once shipped it applies to every existing config where `igmp_snooping` is unset, not
only to fresh installs. **That includes the owner's box**: `igmp_snooping` is unset there (checked
read-only 2026-12-01), so the first image that ships the file switches the owner's LAN to snooping and
the box to IGMP/MLD querier. Its release notes must say so.

An explicit `igmp_snooping '0'` is kept. The Cortex toggle writes one; stock LuCI does not: unchecking its
"Enable IGMP snooping" flag removes the option, so the default would turn snooping back on at the next
upgrade. The Cortex toggle is in Settings › Networks › (LAN) › Advanced: "Multicast Snooping" and
"Multicast Querier". It ships in the image (opt-in), so on an image without patch 730 turning it on
hits the §12.1 bug.

Which groups the bridge snoops (kernel 6.18 `br_multicast.c`, `br_ip4_multicast_add_group` /
`br_ip6_multicast_add_group`): IPv4 skips 224.0.0.x (`ipv4_is_local_multicast`), so IPv4 mDNS
(224.0.0.251) is never snooped. IPv6 skips only the all-nodes group ff02::1
(`ipv6_addr_is_ll_all_nodes`). ff02::fb (mDNS), ff02::c (SSDP), ff02::1:3 (LLMNR) and the
solicited-node groups ff02::1:ffXX:XXXX (IPv6 neighbour discovery) are snooped like any other group.

- **Why v3/v2 queries.** The mt7530 driver does not trap IGMP/MLD to the CPU. IGMPv3/MLDv2 reports go
  to 224.0.0.22 / ff02::16. Those are never in the MDB, so they always reach the CPU. IGMPv2/MLDv1
  reports go to the group address, which the switch may forward in hardware without the CPU. The bridge
  default (v2/v1 queries) would push hosts into v2/v1 mode. Without patch 730 a v2/v1-only host on a
  second LAN port is never learned once a group has an entry: its report goes to the group address,
  which the entry forwards only to the ports already in it, not to the CPU.
- **Querier source.** netifd has no `multicast_query_use_ifaddr` option, so IGMP queries go out from
  0.0.0.0. The bridge gives way to any other querier with a real address (`br_multicast_select_querier`).

### 12.1 MDB offload in the switch driver

The driver offloads the MDB. `mt7530_switch_ops` has `.port_mdb_add`/`.port_mdb_del`, and EN7528 uses the
same ops: a static ATU entry with a port map. On the box every learned lan1 group showed `offload` in
`bridge -d mdb show`.

**The gap (measured).** The bridge offloads a group only to the switch ports that joined it. Two kinds of
member sit behind the CPU port and never appear in the ATU port map:
- foreign bridge ports (Wi-Fi);
- the host, unless one of its sockets joined.

The ATU entry then drops the group's LAN frames before they reach the CPU. Test: snooping on, a
temporary static entry `239.7.7.7 → lan1`, and 2000 frames at 500 pps from a PC behind lan1.

| Group | lan1 HW MIB multicast | eth0 RX (frames reaching the CPU) |
|---|---|---|
| 239.7.7.7 (MDB entry on lan1 only) | +2001 | +70 (background only) |
| 239.7.7.8 (no entry: unknown, flooded incl. CPU) | +2011 | +2062 |

With snooping on, every group a wired host joins is lost to Wi-Fi members of that group and to the box.
Real groups learned within 20 s on the owner's LAN show the problem: `ff02::fb` (IPv6 mDNS), `ff02::c`
and `239.255.255.250` (SSDP), `ff02::1:3` (LLMNR), `ff05::2`, 233.89.188.1, 239.254.127.63 and a dozen
solicited-node groups. IPv4 mDNS (224.0.0.251) is link-local: the bridge never snoops it, so it is not
affected.

**Fix:** openwrt `target/linux/generic/pending-6.18/730-net-dsa-mt7530-keep-the-CPU-port-in-MDB-entries.patch`
(about 40 lines).
- `port_mdb_add` on a user port also sets the CPU port bit.
- `port_mdb_del` clears the CPU bit with the last user port, unless the host holds the address. It checks
  this in `cpu_dp->mdbs` under `addr_lists_lock`, taken before `reg_mutex`, the same order DSA uses for
  host MDB.
- A host leave keeps the CPU bit while user ports remain.
- The bridge does not send these frames back out of the switch ports (`offload_fwd_mark`); it forwards
  them only to its other members (Wi-Fi).
- LAN ports still get only their groups. The CPU still gets known groups, as it does today without
  snooping.

`mt7530` is built into the kernel, so the patch could not be loaded by hand. Build check: the patch
applied to the 6.18.66 `build_dir` `mt7530.c` and the file compiled with the kernel's own command line
for that object (taken from the kbuild `.cmd` file; it includes `-Werror`; mipsel gcc 15.3.0). Re-run
2026-12-01 under `.build.lock`, again clean. **Not tested on the box. It needs an image.** The test and
the go/no-go rule are in §12.3.

### 12.2 Live test (temporary, 2026-12-01, runtime sysfs only; uci untouched; auto-revert armed at 600 s)

Tools: the box image has no `bridge` binary. For the test I copied `/usr/sbin/bridge` from the
`ip-bridge-7.3.0-r1` apk of this tree's build to `/tmp/igmp/bridge` and used it for every `bridge mdb`
command; it was removed with `/tmp/igmp` afterwards. The querier state came from
`ip -d link show br-lan` (`mcast_querier_state_ipv4/ipv6`), the counters from
`/sys/class/net/{eth0,lan1,br-lan}/statistics/`, and the traffic from a Python UDP sender on the PC
behind lan1 (2000 frames at 500 pps, TTL 1). Time: about 14:16-14:37 UTC (from the test scripts'
file times; the scripts also log `accel-igmp: ...` lines to the kernel log). The box had rebooted at about 13:12 UTC, about an hour **before** this test began; this test
did not cause that reboot, and I did not find its cause (not in my scope, not investigated here).

Steps: `multicast_igmp_version 3`, `multicast_mld_version 2`, `multicast_snooping 1`,
`multicast_querier 1` on br-lan. A `start-stop-daemon` job would restore the saved values after 600 s.
I reverted by hand after about 7.5 min and checked the result. On the box, only lan1 is linked and
Wi-Fi is off, so no home traffic passes *through* the box. The test covers the box's own reception, its
querier role on the home LAN, and the MDB/offload state.

- **Querier:** `mcast_querier_state_ipv4 0.0.0.0` (own querier, no other IGMP querier on the LAN).
  `mcast_querier_state_ipv6` showed the box's own link-local address, so it was the elected MLD querier.
  Within 20 s, 36 MDB entries: 32 offloaded on lan1, 4 host entries. Of these, 4 IPv4 groups:
  239.255.255.250, 233.89.188.1, 239.254.127.63, 224.0.37.42.
- **mDNS on the box:** a listener joined to 224.0.0.251 counted 10 packets from 6 hosts in 20 s with
  snooping on, and 13 from 2 hosts in 20 s after the revert. mDNS flows either way, as expected for a
  link-local group.
- **`cortex-clientid` mDNS counters:** `captured 60 / mdns 60 / mdns_parsed 38` did not move before,
  during or after the test, while `mdns_queries` went 15 → 20. They were already flat with snooping off,
  so snooping is not the cause. Snooping also cannot be the cause: the bridge does not snoop
  224.0.0.251. But I could **not** confirm "the counters keep growing". This is a separate clientid
  question.
- **SSDP:** a box listener joined to 239.255.255.250 received 30/30 NOTIFYs sent from the PC. That is the
  host-joined path: the bridge adds a `port br-lan` entry, and DSA puts the CPU in the ATU entry. No
  SSDP between home devices crosses the box here. The PC-side M-SEARCH/NOTIFY listeners heard nothing
  either before or during the test (the PC firewall, without root), so there is no end-to-end SSDP
  measurement.
- **Revert verified (at the time):** sysfs back to 0/0/2/1, `ip -d link` the same, lan1 MDB entries
  gone at once. The 4 host entries expired by themselves (timers about 12 s; `/tmp/igmp/bridge mdb show`
  empty afterwards; that binary is gone now, so this one reading cannot be repeated without copying it
  again).
  The ATU entries went with them: 2000 frames to 233.89.188.1, which had been offloaded on lan1, reached
  the CPU again (eth0 RX +2046). `/etc/config/network` md5 was
  unchanged, `igmp_snooping` still unset in uci, the auto-revert job ended, and `/tmp/igmp` was removed.
- **Not tested:** Wi-Fi members (no Wi-Fi test client, radios off); IPTV; per-port switch MIB with
  several LAN hosts (only lan1 has a link).

### 12.3 Go/no-go before the default ships

The default (§12, staged file) ships only in an image that also carries patch 730, and only after
these pass on that image. Never ship one without the other. Run them at runtime through sysfs with the
§12.2 auto-revert, so the owner's config is not changed.

1. **Patch present:** the image was built from an openwrt branch that contains
   `econet: mt7530: keep the CPU port in offloaded MDB entries`.
2. **Gate 1, the 239.7.7.7 rerun:** snooping and querier on, a temporary static entry
   `239.7.7.7 → lan1`, 2000 frames at 500 pps from a host behind lan1. Pass: eth0 RX grows by about
   +2000 (it was +70, background only, without the patch). Also check 239.7.7.8 (no entry) still gives
   about +2000, and that the frames are not sent back out of lan1.
3. **Gate 2, IPv6 ND and mDNS across LAN and Wi-Fi:** with a LAN host and a Wi-Fi client both joined to
   ff02::fb and their solicited-node groups (both learned with `offload` on the LAN side): `ping -6` from
   the LAN host to the Wi-Fi client's link-local and global addresses and back, `ping -6` to the box's
   link-local address from both, and an mDNS lookup of each from the other (e.g. `avahi-resolve` /
   `dns-sd`), with snooping on and after several query intervals. Pass: everything answers as with
   snooping off. This needs a Wi-Fi client; without one, gate 2 is untested and the default stays staged.
4. **If both pass:** move the file to `configs/files/etc/uci-defaults/` for the next image, and say in
   its release notes that existing configs with `igmp_snooping` unset, the owner's box included, switch
   to snooping on with the box as querier. Turning it off in Cortex keeps it off.
5. **If either fails:** leave the file staged and fix or drop patch 730. If someone already turned the
   Cortex toggle on, turn it off.

## 13. PPE egress through GDM2 (WAN/PON): econet-eth patches 106-107, **UNTESTED with traffic**

Status 2026-12-01: in the driver behind `en75_ppe=1`. The entry encoding was checked on the box. No
packet has been forwarded through it, because GDM2 is not enabled on the G-2425G and the PON has no
fibre. `packages/g2425g-gpon` was not touched.

- **Patch 106.** GDM2 was initialised with GDM1's registers (port0, FE+0x400). So its forwarding
  config, MAC, length limits, special tag and counters all landed on GDM1. GDM2's own block is at
  FE+0x1400: forwarding config at FE+0x1500 and counters at FE+0x1600 (SDK `GDMA2_BASE`,
  `GDMA2_COUNT_BASE`). Nothing changes at runtime on this board until a DT enables GDM2.
- **Patch 107.** When the PPE is enabled on a GDM port, the driver records which netdev is GDM1 and
  which is GDM2. `FLOW_CLS_REPLACE` maps the flow's output device to a PSE port (GDM1 = 1, GDM2 = 2) and
  refuses anything else, as before.
  - A VLAN or PPPoE session over GDM2 is pushed by the entry, the same as on the LAN side.
  - No MTK tag is added for GDM2.
  - On RX, a frame that came in through GDM2 (descriptor `sport`) is not parsed for an MTK tag when
    its ingress tuple is looked up.
  - debugfs `diag` counts `repl_gdm2`.
- **Synthetic test** [V]. `echo 2 > /sys/kernel/debug/econet_ppe/test_bind` commits a static TEST-NET
  HNAPT entry egressing GDM2 with VLAN 10 and PPPoE session 0x1234. Reading it back from the live table
  (`echo <slot> > foe_slot; cat foe_slot`) gave:
  `ib2 dest_port=2 acnt_group=0 meter_group=63 vlan_layer=1 pppoe=1`, `etype=8864 vlan1=10 pppoe=1234`.
  The CPU-port variant (`echo 1`) read back `dest_port=0 vlan_layer=0 pppoe=0`. `echo 0` clears the
  test entry; the table was back to `bind=0` before and after.
- **Open for GPON.** The stock firmware sends GPON upstream through the WAN QDMA (QDMA1, PSE port 6)
  with a GEM port / T-CONT channel, not out of GDM2 directly. If the PON netdev the GPON work produces
  sits on QDMA1, the FoE entry needs `dest_port` 6 plus the QDMA channel/queue fields
  (`en75_ppe_egress_pse_port()` has a comment where that goes). Test once a PON netdev exists:
  1. `[HW_OFFLOAD]` on a LAN→WAN flow;
  2. `bind=` in `econet_ppe/foe` with `dport=2` (or 6);
  3. the WAN side's counters;
  4. the `acnt` counters growing.

## 14. Software flow offloading (chip-docs plan #1)

**Round 3 status.** The scratch UCI and live ruleset gates passed, and the
dev image carries `configs/files/etc/uci-defaults/95-g2425g-flow-offload`.
The first-boot checks in §14.4 remain pending. [Round 3 results](perf-round3.md#5-staged-defaults)

The measured gain is about 1.7x less CPU per forwarded
1400-byte packet, with no per-packet gain at 64 B / 15k pps; §8.4's ~10x did not reproduce.

Corrections to the first version of this section (commit e41b659, review 2026-12-01):
- It shipped the default in `configs/files` without it ever running anywhere. It was staged pending qualification.
- "For fresh installs" / "an owner who turned offloading off is never overridden" was wrong for the
  first image that carries the script (see the upgrade behaviour below).
- A 30k pps 64 B row ("61.7 / 59.2 / 55.9% delivered vs 100.2%") had no saved raw output. It is removed,
  and nothing rests on it any more.
- "Every packet takes the slow path without the flowtable" only held at 1400 B. At 64 B the forward-chain
  counter saw 46-62% of the packets, most likely because of fraglist GRO (§14.3).
- "It covers Wi-Fi too" is removed: no Wi-Fi client was tested.

### 14.1 What changed

- **Staged default** `configs/staged/uci-defaults/95-g2425g-flow-offload`: sets
  `firewall.@defaults[0].flow_offloading=1` only while the option is unset, then writes the marker
  `system.@system[0].g2425g_flow_offload=1`, which is kept over sysupgrades, and never runs again.
  `flow_offloading_hw` is not touched; it stays tied to `en75_ppe` (§8).
  **Upgrade behaviour:** uci-defaults run on the first boot of an image and again after every sysupgrade,
  including one that keeps settings. So the first image that carries this script turns offloading on for
  **every existing config where `flow_offloading` is unset, the owner's box included** (chip-docs §1: its
  `uci show firewall` has no `flow_offloading` [V]). That includes an owner who unticked offloading in
  LuCI, because LuCI deletes the option rather than writing '0', and before the marker exists the two
  cases look the same. Only after that first run is a LuCI untick or a Cortex "Off" ('0') kept.
  The owner has to agree to this before the default ships.
- **Cortex › Settings › Internet** has a **Flow Offloading** box with Off / Software / Hardware. "Off" writes
  '0'. Hardware is greyed out, with the reason, unless econet_eth runs the PPE (`en75_ppe=Y`). A choice
  that is already configured stays selectable. If Hardware is configured while the PPE is off, a warning
  says fw4 is offloading in software. The box also shows how many conntrack entries are `[OFFLOAD]` /
  `[HW_OFFLOAD]` right now. The data comes from a new read-only rpcd method, `cortex.hw offload`
  (`/sys/module/econet_eth/parameters/en75_ppe`, `/sys/module/nf_flow_table`, `/proc/net/nf_conntrack`).
  Changes are staged as UCI changes and applied with Save & Apply, like every other Cortex setting.
- **Tools** in `tools/test/flow-offload/`: `hp.sh` (the hairpin below), `soak.c` (cyclesoak spinner, built
  static for the box), `udpblast.c` (paced UDP sender on the PC), a `Makefile`, `ucitest.sh` (the
  uci-defaults script against scratch uci dirs), `ppe-default-test.sh` (the same for `96-g2425g-ppe`; on
  a PC with the uci that `make host-uci` builds from OpenWrt's `dl/`) and `fw4-check.sh` (`nft -c` of the
  ruleset fw4 would generate with offloading on). Addresses are parameters (`PC=192.168.1.x`, `NIC=`, `OW=`).
- The box's own firewall config was not changed. The measurements below used a temporary table.

### 14.2 Method

The §8.3 hairpin, `tools/test/flow-offload/hp.sh`: the PC sends to box:7000 over lan1, the box DNATs to
PC:7001 and masquerades, so every packet goes in and out of lan1. It runs in a temporary `inet fo_test`
table with its own flowtable on lan1 ("swft") or none ("full path"). The table is deleted by a trap and by
a box-side 240 s timer. Each run is 15 s.
- A counter in the forward chain counts the skbs that took the full path. With the flowtable it reads
  **2 per flow** for the whole run in every case.
- CPU is the cyclesoak spinner (§2): one nice-19 spinner per CPU, against an idle baseline taken once at
  the start of the same session. `/proc/stat` tick accounting is **unusable** here: at HZ=100 with paced
  traffic the same software-flowtable case read anywhere from 7% to 100% of a CPU from run to run, and the
  full path 84-103%. Cyclesoak repeated within ~2 points.
- **Background load:** other agents were active on the box. Just before the cyclesoak series the log shows
  `accel-speedtest: REAL 3 via cortex-speedtest start` and `accel-wifi-ppe: restore retry`. The idle
  baseline was taken once per session, so the absolute CPU figures may include background load. Full path
  and flowtable runs were interleaved (cpu, swft, cpu, swft), so the direction of the result holds.
- **Driver state.** Other agents swapped and reloaded econet_eth during this work (QoS, Wi-Fi PPE); one of
  their auto-reverts rebooted the box (ramoops: `accel-qos: still no ok -> reboot`). The cyclesoak series
  ran on the image driver with `en75_ppe=Y` left loaded by another agent. The test table had no `flags
  offload`, so the PPE bound nothing (`[OFFLOAD]`, not `[HW_OFFLOAD]`). The 60k pps runs were on a freshly
  booted image driver with `en75_ppe=N`.
- The raw output of these runs was kept only in the session scratchpad (series 5-7); the numbers below
  are copied from it. Re-running needs the box, which stopped answering TCP before this revision.

### 14.3 Results

| Run (1 UDP NAT flow, lan1 at 100 Mbit/s) | Full path: CPU, µs/packet, forward-chain count / sent | Software flowtable: CPU, µs/packet |
|---|---|---|
| 1400 B, 4000 pps (45 Mbit/s), 2 runs each | 46.3 / 46.0% of one CPU = **115 µs**; 59996 / 59999 (100%) both runs | 26.5 / 28.0% = **66-70 µs** |
| 1400 B, 8000 pps (90 Mbit/s), 1 run each | 87.5% = 109 µs; 118683 / 119999 (98.9%) | 55.3% = 69 µs |
| 64 B, 15000 pps, 2 runs each | 91.2 / 87.4% = 58-61 µs; **103425 and 103093 / 224999 (46%)** | 94.6 / 94.5% = 63 µs |
| 64 B, 15000 pps, 2 runs, an earlier series (CPU from `/proc/stat`, not used) | forward-chain count 140374 and 138485 / 224999 (62%) | n/a |
| 64 B, 60000 pps offered, 1 run each, delivered share only | 34444 / 699904 delivered (4.9%); forward-chain count 10939 (32% of delivered) | 180091 / 899999 delivered (20.0%) |

Except at 60k pps, the PC's NIC counted at least as many packets as were sent in every run (that counter
also includes other LAN traffic), so no measurable loss.

- **1400 B:** one 45 Mbit/s flow costs about 46% of a CPU on the full path and about 27% through the
  flowtable, ~40% less CPU per forwarded packet (~1.7x). Here the full path really does see one skb per
  packet (forward-chain count = sent), so this is a like-for-like comparison.
- **64 B: the full path is batched, so the modes are not directly comparable.** At 15k pps the forward
  chain saw only 46-62% of the packets the PC sent and received, and at 60k pps 32% of those delivered.
  The likely cause is fraglist GRO: OpenWrt enables it on every device by default
  (`target/linux/generic/hack-6.18/600-net-enable-fraglist-GRO-by-default.patch`); DSA user ports such as
  lan1 receive through `gro_cells` (`net/dsa/tag.c`); and for UDP to a local address with no socket (port
  7000 before DNAT), `udp_gro_receive()` chains consecutive packets of the flow into one skb whenever the
  device has `NETIF_F_GRO_FRAGLIST`. That skb passes the forward chain once and is segmented on egress.
  It fits the counts: about one packet per poll at 1400 B / 4k pps (100%), slightly more at 8k (98.9%),
  much more at 64 B / 15k (46-62%). **Not verified on the box:** `ethtool -k lan1` was not read, because the
  box was unreachable when the review raised this. `hp.sh` now prints the GRO features of eth0, lan1 and
  br-lan at the start of each session. The flowtable hook also sits after `gro_cells`, so it sees the same
  aggregated skbs. The full path also took 3.4x fewer econet_eth interrupts (12.6k/s against 43k/s), which
  points to NAPI batching too. So at 64 B / 15k pps the measurement shows **no per-packet gain** from the
  flowtable, for a full path that was already batched. It says nothing about an unbatched 64 B flow.
- **§8.4's "27% → 3%" (~10x) did not reproduce** on today's driver. Each forwarded packet costs about 3
  econet_eth interrupts at 4-8k pps (120k IRQs per 10 s at 4000 pps), in both modes. The driver/IRQ part
  dominates, and the flowtable can only remove the netfilter and routing share. Interrupt coalescing is
  the econet_eth session's work.
- **Overload:** at 60k pps of 64 B offered, both paths fall into receive livelock, with no lockup or
  reboot: 4.9% delivered on the full path, 20% through the flowtable (one run each, fresh driver,
  `en75_ppe=N`). For the econet_eth session (NAPI budget, coalescing).

**Not tested:**
- Wi-Fi clients: no Wi-Fi test client.
- Real WAN traffic: GPON is dark.
- fw4 with `flow_offloading=1` on the box: fw4 has never generated or loaded its own flowtable on an
  EN7528. Only the hand-written one-device table above ran. `fw4-check.sh` exists for that and has not run
  (§14.4).
- The uci-defaults script: `sh -n` only; this PC has no `uci`, and `ucitest.sh` has not run on the box.
- The UI on the box. The package builds (rebuilt 2026-12-01 21:45 from the committed sources; jsmin is a
  minifier, not a parser), and the committed `internet.js`, `hw.js` and `set.js` parse in headless
  Chromium (`new Function`). `cortex.hw offload` was run on the box with `ucode` and returned
  `{ software: true, hardware: true, hardware_driver: true, flows: {...} }` while `en75_ppe=Y`. The planned
  render check (bind mounts, a temporary rpcd session, headless Chromium at 360 px and 1280 px, light and
  dark, with and without the PPE, and a staged Save) could not run: the box stopped answering TCP after
  another agent's QoS test and still did not answer during this revision. Light/dark and 360 px are
  **unverified**. The new markup reuses existing classes (`u-sinfo`, `u-form`, `u-fradios`, `u-sacts`) plus
  one rule, `.u-fcheck.u-fdis`, which uses the theme token `--u-t3`.
- Hardware mode applied from the UI.

### 14.4 Go/no-go before the default ships

The file moves from `configs/staged/uci-defaults/` to `configs/files/etc/uci-defaults/` only when all of
these pass, in this order:
1. **`tools/test/flow-offload/ucitest.sh` on the box** (scratch `uci -c` and `-t` dirs; the live config and
   `/tmp/.uci` are not used): all six cases PASS, including `luci-unticked-no-marker` (expects
   offloading **on**, the first-upgrade behaviour) and `luci-unticked-marker` (expects it to stay unset),
   and the live firewall config shows no change.
2. **`tools/test/flow-offload/fw4-check.sh` on the box:** renders the ruleset fw4 would generate with
   `flow_offloading=1` from a scratch copy of the live config (every zone's lower devices, Wi-Fi members,
   and the `<wifi>.sta*` name-prefix hooks fw4 adds on Linux >= 6.17) and runs `nft -c -f` on it. Check
   mode commits nothing. It must print the expected device list and PASS. `HW=1` adds a
   `flow_offloading_hw` pass; fw4's own PPE probe then binds and unbinds econet_eth's flow block, so run
   that only with the econet_eth owner's OK.
3. **The owner agrees** to the first-upgrade behaviour in §14.1.
4. **First boot of the combined image:** `uci get firewall.@defaults[0].flow_offloading` → 1;
   `fw4 check` → "Ruleset passes nftables check."; `nft list flowtables` shows `inet fw4 ft` with the
   expected devices; `nft list table inet fw4 | grep -c masquerade` ≥ 1; `logread | grep -iE
   'offload|fw4|firewall|nft'` shows no errors; a hairpin or LAN→WAN flow shows `[OFFLOAD]` in
   `/proc/net/nf_conntrack`.

**If fw4 fails to load at boot** there is no previous ruleset to keep, so the box runs with no input
filtering and no masquerade. Recover from lan1 only:
- Normal boot, SSH up: `uci set firewall.@defaults[0].flow_offloading=0; uci commit firewall; fw4 restart`,
  then `nft list table inet fw4 | head` to confirm the table is back.
- No normal userspace: the preinit key-only SSH (port 22, the box's LAN address; see the early-SSH notes),
  `mount_root`, the same two `uci` commands, then `reboot`.

**Revert:** delete the staged file, or once shipped, `configs/files/etc/uci-defaults/95-g2425g-flow-offload`.
On a box: choose Off in Cortex, or `uci set firewall.@defaults[0].flow_offloading=0; uci commit firewall;
fw4 reload`.

## 15. QDMA hardware QoS: econet-eth patch 110 (chip-docs plan #8)

**Status 2026-12-01: tested on the box with a hand-loaded module (swapped back afterwards); not in an
image yet.** It is inert unless `hw-tc-offload` is turned on, and that is off by default.

Patch 110 was revised the same evening after a review (openwrt commit "QDMA QoS: aliased mode words,
per-queue in-flight cap, leaf routing"). The first version had three real problems, all fixed and
re-tested below (§15.4):
- a root ETS delete left every channel in the ETS mode (aliased mode words);
- nothing bounded how many ring descriptors a throttled queue could hold;
- the "strict priority works" result did not separate strict priority from a plain FIFO.

### 15.1 What the hardware has and where the layout came from

The stock driver's API has 32 TX channels of 8 queues per QDMA (QDMA0 = GDM1/LAN, QDMA1 = GDM2/WAN).
Each channel has:
- a scheduler: strict priority, WRR, or WRR on the low N queues with the queues above them strict;
- an egress token-bucket rate limiter.

**Only 8 channels have their own scheduler mode on EN7528 [V].** The stock driver keeps one mode word
per 8 channels at 0x180, 0x184, 0x188 and 0x18c. On the box, a write to channel 1's nibble in 0x180 read
back in all four words (0x11111171 everywhere), and a root ETS that wrote 0x180 made all four read
0x77777777. So channel N shares its mode with N+8, N+16 and N+24. The offload therefore only programs
channels 0..7. That covers the DSA user ports, which are 1..4.

Not checked: whether the WRR weights, PIR/PBS and the enable bits of channels 8..31 are also aliases.
The offload does not use them.

econet_eth already maps netdev TX queue N to channel N / 8, queue N % 8, but it never configured
either block.

The register layout comes from the stock `qdma_lan.ko`. It is not stripped, so the symbol names are
there [V]:
- functions `qdmaSetTxQosScheduler`, `qdmaGetTxQosScheduler`, `qdma_set_tx_ratelimit`,
  `qdma_enable_tx_ratelimit` and `qdma_dev_init`;
- bit fields cross-checked against airoha_all `econet_en751221_tx_rl_param` [V].

The register map, as offsets from the QDMA base:

| Offset | Use |
|---|---|
| 0x080 | TXWRR mode (stock 0x8: WRR by bytes) |
| 0x088 | WRR weight, indirect: bit 31 write, bit 30 done, channel [23:19], queue [18:16], weight [7:0] |
| 0x098 | rate limit config: [31] enable, [19:16] bucket scale, [15:0] tick in µs (stock 0x7d, disabled) |
| 0x09c | rate limit parameter, indirect: bit 31 write, bit 30 done, type [29:28] (CIR/CBS/PIR/PBS), channel [20:16], value [15:0] |
| 0x160 | per-channel rate limit enable |
| 0x180 | channel scheduler mode, 4 bits per channel 0..7: 0 WRR8, 1 SP, 2..7 = WRR on 7..2 low queues + SP above. 0x184/0x188/0x18c read back the same [V] |
| 0x600 (EN7528 only) | per-channel tick select. A set bit selects the 0x098 tick; reads 0xffffffff after boot |
| 0x620 | the other tick, 0 here |

As left by the boot, every channel is in mode 1, strict priority [V, debugfs]. So in the current
driver, a flow that the stock queue hash puts on a higher queue is served first whenever the QDMA backs
up. That only matters once the link is saturated, and nothing ever changed it.

No register was touched from userspace. All accesses are by the driver, to registers the stock driver
programs.

### 15.2 Mapping (tc → hardware)

Turning it on (needs `ethtool`, which the image does not have, see §15.5):

```
ethtool -K eth0 hw-tc-offload on                   # off by default
tc qdisc replace dev eth0 root handle 1: htb offload
tc class add dev eth0 parent 1: classid 1:1 htb rate 20mbit   # channel 1 = lan1, 20 Mbit/s
tc qdisc replace dev eth0 parent 1:1 fq_codel                 # AQM on the limited channel's backlog
# or, instead of fq_codel, hardware priority inside the channel:
tc qdisc replace dev eth0 parent 1:1 handle 10: ets bands 2 strict 2 priomap 1 1 1 1 1 1 0 1 1 1 1 1 1 1 1 1
# without HTB: hardware scheduling on channels 0..7
tc qdisc replace dev eth0 root ets bands 4 strict 2 quanta 3000 1500
```

- **HTB classes.**
  - Classes 1:1..1:7 directly below the root limit channels 1..7 to their ceil; 1:8 is channel 0.
    Other minors are refused (1:9 was refused on the box with "Not supported").
  - The channel is the DSA port on the conduit (tag_mtk sets the queue mapping to the port index), so
    1:1 is lan1.
  - An skb whose `priority` equals the classid (for example `tc filter ... action skbedit priority 1:2`)
    goes to that class's channel.
  - Nested classes are refused.
  - The limiter runs with a 320 µs tick, which gives 25 kbit/s steps up to 1.6 Gbit/s. The bucket holds
    4 ms of traffic, at least 4.5 KiB.
- **Where the backlog waits.**
  - A limited channel **without ETS** sends everything through the class's own TX queue, so the class
    qdisc holds the backlog. By default HTB makes that a `pfifo` of `txqueuelen` (1000) packets;
    `tc qdisc replace dev eth0 parent 1:1 fq_codel` gives it AQM (measured in §15.3).
  - A channel **with ETS** uses one netdev queue per hardware queue, so the hardware scheduler has one
    backlog per queue. Those are HTB's direct `pfifo` qdiscs (`txqueuelen` packets each, no AQM). The
    ETS qdisc carries the configuration and holds no packets. A shorter FIFO needs
    `ip link set eth0 txqueuelen N` before the HTB root is created.
  - Unlimited channels keep the direct `pfifo` qdiscs that HTB offload puts on every queue (not the
    `fq_codel` that `mq` gives them without HTB).
- **ETS.**
  - Strict bands go to queues 7, 6, ... with queue 7 served first, measured against a FIFO baseline in
    §15.3.
  - WRR bands go to queues 0, 1, ... with the ETS weights (percent) as the WRR weights. 3:1 and 1:3
    were measured.
  - At the root, ETS applies to channels 0..7; under class 1:N, to that class's channel. A channel
    owned by one ETS qdisc is refused to another.
  - The band comes from the priomap on `skb->priority & 15`, the same way sch_ets classifies.
- **In-flight cap (head-of-line protection).**
  - All channels share TX ring 0 (128 descriptors). A throttled queue frees descriptors only at its
    rate, and a starved strict-priority queue does not free them at all.
  - Each hardware queue of a limited channel may hold at most about 8 ms of its rate in descriptors:
    rate (kbit/s) / 1514, clamped to 8..64. With ETS the cap is split between the bands, at least 4
    each (20 Mbit/s: 13; with 2 bands, 6 per queue).
  - Above the cap the netdev queue that feeds it is stopped, and it is woken at half the cap. A
    `skb->cb` tag carries the count to the TX completion (and to the ring flush at close).
- **Queue selection.** `ndo_select_queue` only deviates from `netdev_pick_tx` while an offloaded qdisc
  is installed.
- **HTB leaf queues.** The netdev has 256 + 8 TX queues. The 8 leaf queues are only "real" while a leaf
  exists, because HTB puts a direct qdisc on every real queue it finds at creation (§15.4, first bug).
- **Restore.** These are saved before the first write and put back when the last user goes, and again
  at `ndo_uninit`:
  - the 0x180 mode word, as a whole word;
  - the WRR weights of each channel used;
  - the rate limit config, the enable bits and the tick select;
  - each limited channel's PIR/PBS.

  A failed rate-limit write restores what it had changed.
- **Debug view.** `/sys/kernel/debug/econet_qos_qdma<N>/state` reads the state back from the hardware:
  all four mode words, the saved word, and the per-queue in-flight count, cap stops and peak (the peak
  resets on each read). `txcap_disable` (0600) stops enforcing the cap but keeps counting; it exists
  for the A/B test below.

### 15.3 Results [V] (lan1 at 100 Mbit/s; box-terminated iperf3, box TX `-R`)

Runs `qos/run2-223714` and `qos/run3-224711`, 2026-12-01, with the revised module:
- CPU is `/proc/stat` over 7 s in the middle of a 10 s run;
- the ping goes from the PC to the box every 0.2 s during the run, 55 samples.

Its replies leave through lan1, so they queue behind the shaped traffic. Idle ping: median 0.4 ms.

**Rate cap and latency under load (20 Mbit/s).**

| Case | Rate | CPU total | ping median / p90 |
|---|---|---|---|
| **HW HTB, default pfifo leaf**, TCP | 18.8 Mb/s, 0 retr | 8.1% | 46.9 / 60.6 ms |
| **HW HTB, default pfifo leaf**, UDP 60M offered | 19.1 Mb/s | 4.9% | 36.5 / 48.3 ms |
| **HW HTB + fq_codel leaf**, TCP | 18.8 Mb/s, 42 retr | 7.8% | **2.3 / 2.5 ms** |
| **HW HTB + fq_codel leaf**, UDP 60M | 19.1 Mb/s, 13.3% dropped | 6.0% | **2.2 / 2.6 ms** |
| SW tbf (burst 32kb, latency 100ms), TCP | 19.1 Mb/s, 0 retr | 5.6% | 46.5 / 58.8 ms |
| SW tbf, UDP 60M | 19.4 Mb/s | 5.4% | 34.2 / 45.9 ms |
| SW cake, TCP | 19.0 Mb/s, 97 retr | 7.4% | 0.5 / 0.8 ms |
| SW cake, UDP 60M | 19.4 Mb/s, 13.5% dropped | 6.5% | 0.7 / 0.8 ms |

- The hardware cap holds: 6% under 20 Mbit/s for TCP and 5% under for UDP, the same as on the first
  run. The rate is goodput, and the limiter counts L2 bytes.
- **Latency: the default leaf behaves like tbf (about 47 ms with TCP); with fq_codel on the leaf it is
  2.3 ms.** Cake stays the best at 0.5 ms. The first version could not do this at all: its leaf queue
  was never used, and the backlog sat in 256 direct pfifos.
- The 0 retransmits of the first run were the deep FIFO, not a virtue. With fq_codel there are 42.
- **Box-generated UDP underestimates the FIFO case.** The socket's send buffer throttles iperf3 before
  the pfifo fills (0% loss at 60M offered). Forwarded traffic has no such brake and would fill the 1000
  packets: about 600 ms at 20 Mbit/s with the default leaf. That figure is calculated, not measured:
  with one LAN client there is no forwarded flow.

**Scheduling under the 20 Mbit/s cap.** Two flows, with sport 5202 → `skbedit priority 6` on lan1
egress. The ETS qdisc is under 1:1, with priority 6 → band 0, everything else → band 1.

| ETS under 1:1 | flow on 5202 (priority 6) | flow on 5201 (priority 0) |
|---|---|---|
| none (FIFO leaf), UDP 30M + UDP 30M | 9.5 Mb/s | 9.6 Mb/s |
| none (FIFO leaf), TCP + UDP 30M | 9.4 Mb/s (TCP) | 9.5 Mb/s |
| **strict, 2 bands**, UDP 30M + UDP 30M | **19.1 Mb/s** | **0.02 Mb/s** |
| **strict, 2 bands**, TCP + UDP 30M | **18.8 Mb/s (TCP)** | **0.01 Mb/s** |
| **WRR quanta 3000 1000** (weights 75/25), UDP + UDP | **14.35 Mb/s** | **4.78 Mb/s** (3.00 : 1) |
| **WRR quanta 1000 3000** (weights 25/75), UDP + UDP | **4.79 Mb/s** | **14.34 Mb/s** |

- Strict priority is now told apart from FIFO. With both flows offered above the cap, FIFO splits them
  evenly, while strict gives the priority-6 queue (queue 7) everything and starves queue 6.
- The ping replies are priority 0, so they share the starved band: median 4.4 s during the strict runs.
  That is what strict priority means; put latency-sensitive traffic in the high band.
- The WRR weights are programmed as given: 3:1 and 1:3 come out at 3.00:1 and 1:2.99.
- The first run's strict result (12.0 against TCP 7.0) did not show this. The 12 Mbit/s flow was below
  the cap, and a FIFO would have given the same split.

**Head-of-line protection.**
- **Starved strict queue (run3).** Channel 1 at 20 Mbit/s with strict ETS: UDP 30M at priority 6 and
  UDP 30M at priority 0, which starves queue 6. TCP was steered to channel 2 (class 1:2 at 500 Mbit/s)
  with `skbedit priority 1:2`.
  - With the cap, queue 6 held at most 6 descriptors (13 cap stops).
  - With `txcap_disable`, it held up to **33 of the 128** descriptors and kept them while starved.
  - TCP on channel 2 got 94.07 Mb/s in both cases, the same as alone. One starved queue does not fill
    the ring. BQL stopped it at 33.
  - Several starved bands (up to 7 per channel), or several such channels, would add up. That is
    calculated, not measured, and the cap is what bounds it.
- **Slow channel (run2).** Class 1:2 at 2 Mbit/s fed with 10M of UDP via `skbedit priority 1:2`, with
  TCP on channel 1 unlimited.
  - TCP got 92.2 Mb/s with the cap and 92.9 Mb/s without it, and the ping was the same.
  - The cap never triggered, because BQL on the leaf queue kept it under 8 descriptors.
  - So with leaf routing, BQL already covers the single-queue case, and the cap is a backstop.
- Not tested: two real LAN clients (only lan1 has one); traffic forwarded by the CPU between ports.

**Restore readback [V].**
- Root ETS `bands 4 strict 2 quanta 3000 1000` set all four mode words to 0x77777777 and the weights of
  channels 0..7 to 75/25. TCP through it ran at 94.1 Mb/s.
- Replacing it with `bands 8 quanta 1000 ×8` gave 0x00000000 and weights 12/13.
- `tc qdisc del dev eth0 root` put all four words back to 0x11111111, with `mq` back on eth0. That is
  the case that left every channel in the ETS mode in the first version.
- The HTB class wrote PIR 800 and PBS 5000, both read back equal. The saved PIR/PBS were 0/0 and were
  written back.
- After every delete these were back at their boot values: wrr_mode 0x8, txrl_cfg 0x7d, ch_lim_en 0,
  ticksel 0xffffffff, all four mode words 0x11111111, and 256 real TX queues.
- No kernel `WARNING` in either session.
- **Inert check.** With `hw-tc-offload` off, `htb offload` was refused ("Not supported"), and eth0 had
  `mq` with `fq_codel` on its 256 real queues.

**CPU: not the hoped-for "fraction of tbf".** For box-generated traffic at 20 Mbit/s, hardware shaping
costs the same as tbf or cake (5-8% total CPU, inside the noise of iperf3's own cost). Hardware
shaping should pay off in two places, **neither tested**:
- traffic the PPE forwards (HW NAT), which never meets a CPU qdisc;
- rates where cake's per-packet work dominates.

The CPU has no faster shaper to offer for the first case.

### 15.4 Bugs found

**1. Leaked direct qdisc (first test run, fixed before the first commit).** The first build allocated
288 TX queues with all 288 "real". HTB offload put direct qdiscs on all of them, and the leaf for 1:1
(queue 257) then replaced one:
- the kernel warned at `WARNING: net/sched/sch_htb.c:1944`;
- the replaced qdisc leaked, and with it a netdev reference;
- `rmmod` hung in `unregister_netdevice: waiting for eth0 ... Usage count = 2`;
- the auto-revert rebooted the box at 300 s, and it came back on slot B normally.

The fix:
- `netif_set_real_num_tx_queues(256)` before `register_netdev`;
- `TC_HTB_CREATE` refuses a device whose real queue count is not 256;
- the test driver aborts on any new kernel `WARNING`.

**2. Aliased mode words (review, fixed in the revision).** Root ETS saved and applied channel by
channel. By channel 8, the "saved" nibble was already the new mode (it aliases channel 0), so a delete
restored channels 0..7 and then wrote the ETS mode back for channels 8..31. The first run never
exercised root ETS; its own readback after ETS under 1:1 already showed all four words equal. Fixed
as described in §15.1-15.2 and verified above.

**3. Unbounded ring share (review, fixed in the revision).** Nothing stopped a throttled or starved
queue from holding ring descriptors other than BQL per netdev queue. The in-flight cap now bounds it
(§15.2); measured above.

**4. Leaf queue unused (review, fixed in the revision).** The first version, like airoha_eth, never
sent traffic through the HTB leaf queue. The class qdisc therefore could not do AQM, and every hardware
queue had a 1000-packet pfifo. Limited channels without ETS now use the leaf queue (§15.2).

The first version also allocated 32 leaf queues; the revision allocates 8.

### 15.5 Limits and not tested

- **Packaging: the feature cannot be turned on in the current image.** There is no `ethtool`, and
  `hw-tc-offload` (needed for HTB and ETS alike) can only be set with it. ETS also needs `sch_ets`
  (`kmod-sched-ets`; `CONFIG_NET_SCH_ETS` is not set). HTB and fq_codel are in `kmod-sched-core`. The
  test loaded `ethtool` and an out-of-tree `sch_ets.ko` built from the 6.18.66 source into `/tmp`, and
  removed them afterwards.

  The combined-image step (`accel-batch.md`) added `ethtool` (the tiny variant) and `kmod-sched-ets`
  to `configs/g2425g-test.diffconfig`, so from that image on the feature can be switched on without
  copying tools in. It stays off: `hw-tc-offload` defaults to off and nothing adds a qdisc.
- **Memory cost while off.** The 8 extra TX queues are not real until a leaf exists, so `mq` gives them
  `pfifo_fast`, not `fq_codel`. Each has three 1000-entry pointer rings (about 12 KB), so about 100 KB
  in total. That is **calculated, not measured**: MemAvailable fell by 1.9 MB across the module swap,
  but that also includes the module itself and the re-created 256 `fq_codel` qdiscs, so it cannot be
  attributed.
- **Boot-time default path.** The new queue allocation (264 TX queues, 256 real) has only been
  exercised through hand-loading, never at boot.
- **Since OpenWrt patch 0062 there are 72 TX queues, 8 of them real.** The 256 real ones each had an
  `fq_codel` of 68 KB, about 17 MB in all, and only the first few ever carried traffic. The 64 for the
  hardware's channels come into use when `hw-tc-offload` is turned on. After it is turned off again
  their memory stays in use until the next restart.
- **Forwarded traffic and real multi-client load are not measured:**
  - shaping of flows the CPU forwards (the 600 ms default-pfifo figure is calculated);
  - head-of-line blocking with two LAN clients;
  - CPU savings at higher packet rates.
- **GDM2/PON** has the same code. It is untested because GPON is dark. Stock sends GPON upstream through
  QDMA1 with T-CONT channels; whether QDMA1 has the same aliasing is unknown.
- **Flows the PPE forwards** take their channel and queue from the FoE entry, not from
  `ndo_select_queue`. Shaping them needs the FoE `qid`/channel fields set (airoha_eth's "QoS channel for
  offloaded flows"). Not done.
- Not done either: trTCM (CIR/CBS) and matchall police (RX meter); ETS `STATS` returns nothing because no
  hardware counters are wired.
- **Wi-Fi** does not use the QDMA, so this does not apply to it.

### 15.6 How it was tested (repeatable)

- Box sessions under `.box.lock`. The image module was checked first, by comparing parameter lists, and
  the run refused to start if a QoS module was already loaded.
- Swap with auto-revert: `accel-qos:` kmsg markers, revert at 120 s and reboot at 300 s unless
  `/tmp/qos-ok` is touched. If `insmod` of the test module fails, the swap script now loads the image
  module at once.
- iperf3 3.22.1, ethtool, `sch_ets.ko` and the module were copied to `/tmp/qos`. iperf3 ran with
  `LD_LIBRARY_PATH`; no apk was installed.
- The trap restore did the following:
  - killed iperf3;
  - reset `txcap_disable`;
  - deleted the lan1 clsact and the eth0 root qdisc;
  - turned `hw-tc-offload` off;
  - swapped the image module back;
  - removed `sch_ets`, `/tmp/qos` and the timer.
- Verified afterwards:
  - image econet_eth loaded;
  - `mq` with `fq_codel` on eth0 and `noqueue` on lan1;
  - no iperf3 and no `sch_ets`;
  - no new `WARNING`.
- Both sessions together held the box for about 6 minutes.

**Revert:** `tc qdisc del dev eth0 root; ethtool -K eth0 hw-tc-offload off`. To drop the code, remove
`package/kernel/econet-eth/patches/110-qdma-hw-qos-ets-htb-offload.patch`.
