# Test: how strong is 5 GHz really? (a phone beside the router, 15 minutes)

Nobody has measured the radiated power of a G-2425G yet. What we know is what the
driver asks of the chip ([research/wifi.md](research/wifi.md#how-strong-5-ghz-is)).
This test compares settings on one router, so the phone's own error drops out.

**Result so far** (2027-01-02, one G-2425G on v2027.1.6, channel 36, a phone at 2 to 3 m):
Auto and 20 dBm were the same within 1 dB in all four rounds. The chip does not use the limit
that the driver sends ([research/wifi.md](research/wifi.md#how-strong-5-ghz-is)). Not
measured: the second place two rooms away, the speed, and stock.

**Needs**: a G-2425G with its WiFi on, a phone, an app that shows the signal
of one network in dBm (WiFi Analyzer on Android; on an iPhone, Apple's AirPort
Utility with its WiFi Scanner switched on). No login to the router's shell.

**Prepare**

1. Settings > WiFi, the 5 GHz radio: channel 36, width 80, the right country.
   Note the country. Turn Channel AI off for the test, or the channel may move.
2. Lay the phone down 3 m from the router, in sight of it. It does not
   move until the end, and nobody stands between them. Less than 2 m is no good: the
   phone's receiver is at its limit there.

**Measure**, in this order: Auto, 20 dBm, Auto, 20 dBm

1. Settings > WiFi > 5 GHz > Transmit Power, save, wait one minute.
2. Write down 10 readings of the 5 GHz network, about 3 seconds apart.
3. Take the middle one of the 10 (sort them, the 5th).

Then once more, Auto and 20 dBm, with the phone two rooms away: readings as above, and
a speed test on the phone at each setting.

**Stock against ours** (only if the router still has its stock firmware in the
other slot, and the owner wants to start it): on stock the same
channel, width and country, the phone in the same place, 10 readings; back on
ours, Auto, 10 readings again. The two rounds of ours must agree within 2 dB, or
something moved.

**What the answers mean**

| Result | Meaning |
|---|---|
| Auto is 4 to 8 dB stronger than 20 dBm | The chip follows the setting (worked out: about 7 dB at the slow rate that the signal is measured on) |
| Auto and 20 dBm are the same (within 2 dB) | The setting makes no difference to the signal. Either the chip does not follow the driver, or it sends below 20 dBm on both. Then the power chain needs another look |
| Stock is within 3 dB of ours on Auto | No power is missing against stock |
| Stock is more than 3 dB stronger | We miss something that the calibration data do not show |
| Only the speed two rooms away is better on stock, not the signal | Fits beamforming, which stock has and mt76 does not: it does not show in the signal of a network's beacons |

Put the setting back to Auto, and Channel AI back on.
