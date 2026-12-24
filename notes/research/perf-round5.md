# Speed at 1 Gbit/s (2026-12-24)

First measurements on a LAN port that really links at 1 Gbit/s. G-2425G,
Linux 6.18.70, iperf3 on the router against the gateway, hardware NAT off,
9 s runs. The limit is the CPU, not the link. A clean link carries about
941 Mbit/s of TCP. All figures are Mbit/s.

| Direction | Streams | Before | Patches 120-122 | Same, checksums already verified |
|---|---:|---:|---:|---:|
| Router sends | 1 | 338 | 684 | 683-730 |
| Router sends | 4 | 374 | 750 | 800-847 |
| Router receives | 1 | 600 | 655-679 | 752-863 |
| Router receives | 4 | 746 | 794-799 | 928-936 |

- With patch 120 alone sending gave 689 (1 stream) and 862 (4 streams).
  Runs vary by 10% or more with the CPUs the flows and iperf3 land on.
- "Checksums already verified" is `rx_csum_mode=0`, a test setting that
  skips the software checksum. On the router measured here the RX
  descriptor's IP and L4 flags were zero with the PPE off. On the second
  router `rx_csum_hw` (in `/sys/module/econet_eth/parameters`, the frames
  the hardware verified) rose with the PPE off too, so some frames do carry
  them. What share, and whether it grows with the PPE on, is **not
  measured yet**.
- RPS masks c, e and f and `tcp_tso_win_divisor` 1 and 3 made no clear
  difference, so the defaults stay.
- Not measured: routed or NAT traffic, and WiFi, at these speeds.
- Checked on the wire: segments cut by the QDMA have correct IP and TCP
  checksums, lengths, sequence numbers and IP IDs for IPv4 (MSS 1460,
  1000, 536, 88) and IPv6. Files of 40 MB (sent) and 60 MB (received)
  arrive intact.

The test driver was swapped in RAM, with hardware NAT off. The swap showed
the bug patch 121 fixes: opening a LAN port before DSA has marked `eth0` as
its conduit left the router answering ping but no TCP or UDP.
