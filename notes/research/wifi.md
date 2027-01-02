# Wi-Fi: channel, security and queueing tests (2026-12-04)

Radios: MT7603E (2.4 GHz, mt7603) and MT7663 (5 GHz, mt7615 driver, `mt7663_n9_rebb` +
`mt7663pr2h_rebb` AP firmware). Tests ran a temporary hostapd on its own interface (country IN,
reverted afterwards) against an Intel AX200 client on the build host; nothing persistent changed.

## Results

| Band | Channels / widths | AP up, beacon correct | Client joins (WPA3-SAE) | TCP down / up |
|---|---|---|---|---|
| 2.4 GHz | 1-13 at 20 MHz, 1/5/9/13 at 40 MHz | all | all | 68-90 / 60-85 Mb/s |
| 5 GHz | 36-48, 149-165 at 20/40/80 MHz | all | all, **after mt76 patch 108** | 115-135 / 60-110 Mb/s |
| 5 GHz | 52-64, 100-144 (DFS) | no: hostapd `start_dfs_cac() failed` | - | - |

Throughput is limited by the router CPU running `nc`, not by the radio.
Beacons carried the right country element, width and centre segment, RSN with SAE and MFP required.

## MT7663 dropped everything received after a channel switch (fixed, patch 108)

Symptom: only the channel the radio started on (36) worked. On any other channel the AP beaconed,
the survey showed receive time, but clients' SAE authentication frames were never answered
("network not found" in NetworkManager; `SME: Trying to authenticate` then `CONN_FAILED` in
wpa_supplicant).

Cause: `mt7615_set_channel()` reads `MT_CHFREQ` straight after the CHANNEL_SWITCH MCU command. The
firmware answers that command before it updates the register, so the read can return the old
channel. Without offload firmware `mt7615_mac_fill_rx()` drops every frame whose RXD channel differs
from `phy->chfreq`. Debug prints showed `ch 36 -> chfreq reg 44` followed by
`rx drop: rxd ch 36, phy chfreq 44`. Whether a switch worked was timing luck.

Fix: `package/kernel/mt76/patches/108-wifi-mt76-mt7615-wait-for-MT_CHFREQ-after-a-channel-switch.patch`
polls the register for the new primary channel (up to 200 ms) before storing it. With it, 11 of 11
client-reachable combinations joined first time (channel 173 is outside the AX200's list), no
"switch not confirmed" warnings. A candidate for upstream.

The stock driver (MediaTek mt_wifi, built into the 3.18 kernel) waits for the firmware's channel
switch (`MtCmdChannelSwitch`) and does not filter received frames by channel tag, so it never hit this.
It also keeps a per-channel RF calibration cache (`rlmCalCache*`: TX LPF/IQ/DC, RX FI/FD); mt76 only
applies flash calibration (DCOC/DPD) on MT7615, and that was not needed here.

160 MHz, re-checked with patch 108 and a print at the channel-tag drop: a receive-only monitor
interface on primary 100 got 6,400-7,800 frames per 20 s at 80 MHz and 0 at 160 MHz (centre 5570),
three rounds each. `MT_CHFREQ` read back 100 correctly at 160 and nothing was dropped by the tag
check in the 160 windows, so no frames reach the driver: the MT7663 does not receive at 160 MHz,
matching the vendor driver's 80 MHz limit.

## DFS on the MT7663: not available with mt76

Upstream mt76 leaves radar detection out for MT7663 on purpose: `mt7615_init_wiphy()` gives MT7663
the interface combinations without `radar_detect_widths`, and `mt7615_dfs_init_radar_detector()`
returns early for it. hostapd then fails the CAC (`start_dfs_cac() failed, -1`). The wireless-regdb entry for IN is also `DFS-UNSET`, which makes nl80211
refuse a CAC even on a radio that supports it. Using channels 52-144
legally would need working radar detection in the driver, which is a compliance feature and not
something to improvise. Cortex already shows DFS as "not available on this radio".

The stock 5 GHz profile (`/etc/Wireless/RT2860AP_AC/RT2860AP.dat`) ships with `IEEE80211H=0`,
`CountryRegionABand=0` and automatic channel selection; its kernel has the full vendor radar stack
(radar detection, CAC, zero-wait DFS) but the shipped profile turns 802.11h off.

## WPA3: the current suite works on both radios

hostapd (wpad-basic-mbedtls) with `wpa_key_mgmt=SAE`, `sae_pwe=1` (hash-to-element only),
`ieee80211w=2`, `beacon_prot=1`, `ocv=1`, `transition_disable=0x01`:

- CCMP-128 + BIP-CMAC-128: joins on both bands (above).
- GCMP-256 + BIP-GMAC-256: joins on both bands (wpa_supplicant reports pairwise and group GCMP-256,
  `mgmt_group_cipher=BIP-GMAC-256`, `sae_group=19`, `sae_h2e=1`, `pmf=2`) and carries data (router to
  client ping 3/3, ~1.4 ms). MT7663 does GCMP-256 in hardware; MT7603 has hardware keys only for
  TKIP/CCMP, so GCMP-256 on 2.4 GHz is done by mac80211 in software.
- WPA2/WPA3 mixed (`WPA-PSK SAE`, `sae_pwe=2`, `ieee80211w=1`) and WPA2-PSK also join.

NetworkManager cannot pin GCMP-256 (its pairwise setting only knows TKIP/CCMP); the test drove the
client with wpa_supplicant directly.

## Bufferbloat through the router (5 GHz, channel 36, 80 MHz)

Client on the test AP, NAT through the router; ping to a public anycast resolver every 0.2 s, idle and
under four parallel download / upload streams.

| | Download | Added latency | Upload | Added latency |
|---|---|---|---|---|
| No SQM | 91.9 Mb/s | +8.3 ms | 93.0 Mb/s | +28.7 ms (p95 41.6) |
| SQM cake (piece_of_cake), 85 % of measured rate | 72.5 Mb/s | +4.2 ms | 74.1 Mb/s | +1.7 ms |

Cake almost removes the upload queueing delay, at the cost of the 15 % shaping margin and some CPU.
The router CPU stayed ~66 % idle without SQM at these rates.

## How strong 5 GHz is

(2027-01-02, mt76 at 8ff5a5a, after reports of slow and weak 5 GHz. Marked:
**measured**, **read** in the source or a flash copy, **worked out** from those, or
**assumed**. No radiated power has been measured: [the test](../wifi-5ghz-power-test.md).)

- **A phone heard Auto and 20 dBm equally strong** (measured 2027-01-02: one G-2425G on
  v2027.1.6, channel 36, a phone at 2 to 3 m, 72 scans in the order Auto, 20, Auto, 20). The
  medians were -48, -48, -49 and -48.5 dBm, while the driver reported 27 and 20 dBm. Only
  the network's beacons were measured, not data packets.
- **The MT7663 does not use the limit that mt76 sends** (measured 2027-01-02 on an H660GM-A, which
  has the same chip). Asked for the power of every rate, its firmware gave the same table on
  Auto, on 20 and on Auto again, for data rates as for beacons, and above what "20" allows. The
  table was that router's calibration plus 1 dB at every rate compared. So the chip sends with its calibrated
  power, whatever is chosen. That the table is what goes out on the air was not measured.
  The likely reason (read): mt76 writes the limit into the channel command, where MediaTek's own
  driver always writes "no limit"; that one sends its limits with another command (`0x58`, format 4).
- What follows: on 5 GHz, High, Medium, Low and a typed number make no difference with this chip,
  and a lower limit of a country is not kept to by this way either. The figures below are what the
  driver asks for. Other chips (MT7603, MT7916) were not asked.
- Nothing in the answer explains a weak 5 GHz. It does not show a power below the calibration.
- **The driver asks for no less on Auto than stock's** (worked out). mt76 reads the same calibration
  fields as MediaTek's own driver. At 80 MHz it asks for about 1 dB more
  per antenna at the slowest rate than stock's India table allows, and for the same at the fastest.
  Two units: one with its calibration in extfs, one with it in the config volume.
- mt76 counts both antennas: 27 dBm on the page stands for 24 dBm each at most, and a
  saved "20" for 17 each.
- **With an empty calibration the driver asks for exactly 3.00 dBm, in every country** (read). That was
  issue #28, repaired 2026-12-13. But the pages saved High, Medium and Low as the number
  they gave at that moment (3, 0, 0), so the repair did not change the saved number of whoever had picked one.
  Now the choice is saved (`txpower_choice`), and `95-g2425g-wifi-power` takes a stuck 3
  or 0 away once. It can still hit somebody who picked exactly 3 or 0 between
  2026-12-13 and that update, on that kind of unit: the log says so.
- **No country: no 5 GHz at all**, not weak 5 GHz. The world rules let no access
  point start there (read).
- **The country and the channel matter** (read, wireless-regdb). Germany: 23 dBm on
  36-48, 14 on 149-165. Emirates: 17 on 36-48, 30 on 149-165. India: 30 on both. Channel
  AI weighs this since luci-cortex #86: 9 dB less counts as much as half the airtime
  taken by others, so a German router goes to 149 only when 36-48 are much busier. On the MT7663 the
  limits are not kept to today (above), but the weighing stays: it leads to the channels where the
  rules allow more.

### Speed

- Measured here: 115-135 Mbit/s down to a client, limited by the program on the router
  that made the traffic; 279 Mbit/s through NAT; 18.9 MB/s from the network share. The
  highest link rate is 867 Mbit/s (80 MHz, two antennas). A real top speed has not been measured.
- As it should be (read): 80 MHz, two antennas, encryption in hardware, frames sent in
  bundles, PCIe at 5 GT/s, receive work in threads on other cores.
- Hardware NAT does not reach WiFi on this SoC ([hw-accel.md](hw-accel.md)), so WiFi costs
  processor time. Whether stock has a way around that is not known.
- Less than stock (read): no beamforming (below). MU-MIMO is off on stock as well.
- 40 or 20 MHz halves or quarters the speed, and a busy channel costs as much. On
  2.4 GHz nothing is wrong with 60-90 Mbit/s: a phone that joined 2.4 GHz looks like "slow WiFi".
- mt76 has open issues for its MT7615 family, none about low power on the MT7663.
  #1154 (fails after a warm restart) and #1216 (a client that stops receiving) can look
  like "slow" and are worth a question when a reporter's problem comes and goes.

### Beamforming: what it would take

Stock has explicit beamforming on, which helps one client at a distance
by up to about 3 dB (assumed: the gain of two antennas). mt76's `mt7615` driver has no code
for it on any chip. The pieces exist: MediaTek's driver uses for the MT7663 the same
command number (`0x1e`) and station record (`STA_REC_BF`, 4) that mt76 already has for
the MT7915, so the shape is known (read). What would be needed: say in the beacons that we can
beamform, switch on sounding when the access point starts, give each client its
beamforming record, and manage the chip's memory for the profiles, which on this chip is
the driver's work in MediaTek's source. About 300 to 500 lines
(assumed), and two weeks with a router and two kinds of clients for tests. **The firmware we load
(linux-firmware's `mt7663_n9_rebb.bin`) has the function** (measured 2027-01-02 on an H660GM-A): it
answered two reading questions about the beamforming memory with data, and refused a command number that
does not exist. **Not known: whether a beam comes out of it**, and whether a client gets a stronger
signal. The next step would be to send the "sounding on" command, and look at the answer and at the air.

### Other routers

H660GM-A and RH821 have the same two WiFi chips, but their calibration is read
straight from flash, so the 3 dBm fault of issue #28 cannot happen to them; the backup of
an RH821 has full targets (read). The MT41P has another chip (MT7916) and driver. The
saved number of High, Medium and Low was the same trap on all of them.
