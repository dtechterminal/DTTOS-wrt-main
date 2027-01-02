# 160 MHz and radar channels on 5 GHz

Written 2027-01-02. **Nothing here has run on a router yet.** Everything is read in the
source or tried on a PC. The test on a router: `notes/wifi-160-test.md` in dttos-mt41p.

## Why no 160 MHz until now

Every 160 MHz block on 5 GHz has channels on which a radar may work. An access point may
use them only when its driver hears a radar and when the country's rules say how to look for
it. For India the rules had neither a way (`DFS-UNSET`) nor a 160 MHz block at 36 to 64.
wireless-regdb 2026.12.31 has both.

## What the newer country rules change (2026.09.03 to 2026.12.31)

- **India**: how to look for radar is known now (ETSI), and 36 to 64 may be one block of
  160 MHz. Channels and power are the same.
- Belarus: loses 100 to 128; 36 to 48 with 23 instead of 20 dBm.
- Georgia: gains 100 to 140 and 149 to 173, and more power.
- Kazakhstan: gains 144. French Polynesia, Samoa, Wallis and Futuna: gain 149 to 173 with
  14 dBm.
- Iraq is new. Small changes to 2.4, 6 or 60 GHz for a few others.

The Nokia G-2425G, H660GM-A and RH821GWV-DG have an MT7603 and an MT7663. Their driver does
not list radar detection, so hostapd keeps the radar channels closed and no page offers
them. Their 5 GHz starts as before: hostapd's settings, made by the old and the new scripts,
are the same to the byte (test `tools/test/acs-radar`).

The pin is `configs/regdb.pin`. `ci/regdb.sh` leaves it out by itself when OpenWrt has the
same version or a newer one; `ci/regdb.sh watch` says so.

## How it works

- **Which chip may**: `/lib/cortex/wifi-tested` in the image, a line per chip, e.g.
  `14c3:7906 160`. It belongs into the `device/files` of the child whose router passed the
  test. Without it a page says that the radio has not passed its test yet. For the test
  itself: `cortex-chanai trial radio1 160`, in RAM.
- **80 MHz without radar channels stays the default.** With 80 MHz or less, "Auto" leaves
  the radar channels out (patch 0102). Before, it would have taken them once India's rules
  were known, and WiFi would have started a minute later.
- **Before WiFi starts** at 160 MHz it listens for 60 seconds. The pages count that down.
  2.4 GHz is another radio and sends on.
- **When a radar is heard** hostapd leaves the channel at once: for another 160 MHz block
  (where it listens for 60 seconds first, 5 GHz is off meanwhile), or for a narrower one
  without radar. The channel stays closed for 30 minutes. It does not go back to 160 MHz by
  itself, only when WiFi starts again. The system log, the Channel AI page and its history say so.
- **Channel AI** does not scan while a radio has to listen for radar, and never moves a
  radio to such a channel.
- **Another country**: a radio at 160 MHz goes back to 80 MHz, and to "Auto" when its
  channel needs radar detection. If the new country does not allow the block, hostapd would
  not start 5 GHz at all. Both bands restart for a few seconds, as before. Somebody who
  changes the country in LuCI or with uci has to look at the width too.

## Known faults: MT7916, 160 MHz, radar, WED

Read in mt76 2026.12.17, hostapd 2026.12.03, backports 7.2, and in the public lists.

| What | Where | For us |
|---|---|---|
| One radar, real or not, and 5 GHz goes to 80 MHz and stays there until WiFi starts again | hostapd `dfs.c`; reports for other MediaTek routers at [forum 110440](https://forum.openwrt.org/t/160mhz-channel-width-on-totolink-x5000r-was-dfs-support-with-mt7915e/110440), [175544](https://forum.openwrt.org/t/mt7915-and-dfs-support/175544) | Likely to be seen. The page says it |
| 5 GHz is off for a minute after a radar when the next block needs listening too | the driver cannot listen after a switch (`CAC_AFTER_CSA` is missing) | Expected |
| Listening on a second receiver, so that a switch needs no minute, looks only at the first channel's flag | `mt7915_set_radar_background` | Off by default, not used |
| A scan stops the radar detection of the same radio | mt7915 | Channel AI does not scan there. A scan from LuCI or `iw` still does |
| A full reset of the chip ends the minute of listening | mt7915 `mac.c` | hostapd may have to start again. Not tried |
| The WED hangs, and the chip with it | our patches 110 to 119 | They know nothing about the width. At 160 MHz more frames wait at the same time. Not tried. `mt41p-wed` switches the WED off after a hang |
| Many repeated frames at 160 MHz | measured with stock firmware: 49 % at 160, 41 % at 80 (board-facts.md) | 160 MHz may bring little for download |
| More heat | 93 to 100 C at 80 MHz during downloads; the limit is 110 C | To be measured |

No report was found of the MT7916 with false radar at 160 MHz, or of WED failing because of
160 MHz. That is not proof that there is none. VHT160 was taken out of mt76 for the MT7915
and left in [for the MT7916](https://lists.openwrt.org/pipermail/openwrt-devel/2023-August/041425.html).
