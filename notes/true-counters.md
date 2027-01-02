# Counters of a line when the hardware forwards

What a fast connection moves does not pass through the processor: the packet
engine (PPE) sends it from port to port, and the flowtable of the kernel does
the same in software for what the engine can not take (WiFi). The devices of a
line stand above the ports, so they saw nothing of it: `pon0` counted the
frames of the processor only, a VLAN or PPPoE device on it the same. The
switch's sockets (`lan1`...) and `eth0` were right all along.

Seen on a G-2425G: the fibre port of the chip had received 613.7 MB, `lan1`
had sent 613.6 MB, `pon0` said 59.4 MB.

## Where each byte is counted now

| Way of a frame | `pon0` | VLAN, PPPoE, bridge |
|---|---|---|
| through the network stack | the chip's fibre port | the device itself |
| flowtable, by the processor | the chip's fibre port | the device that sends; the others get it from the flowtable (`flow_path_rx()`, `flow_path_tx()`) |
| PPE | the chip's fibre port | the engine's accounting groups, five times a second |

- `pon0`: the counters of GDM2 replace the processor's, they hold its frames as
  well. 32 bits, 14 s of bytes at 2.5 Gbit/s: read every two seconds by
  difference, never cleared (econet-eth patch 127, `en75_pon_get_stats64()`).
- The engine has 64 accounting groups and no other counter. A connection
  without a group of its own used the shared group 0, which nobody read. Now
  the connections of one path (the devices in, the devices out) share a group,
  at most 31 of them. A group is cleared when it is read and has one reader.
- More paths than that: the devices are named in
  `/sys/module/econet_eth/parameters/uncounted`, and the pages say "Not known".

Files: `openwrt-patches/0097`, `packages/g2425g-gpon-onu/src/gpon-onu-hw.c`.
Test: `tools/test/true-counters` (the router's own code against a made-up chip,
and counters recorded on a router).

## Not proven before a router has run it

- That the engine counts the whole Ethernet frame for a flow that goes out to
  the fibre, as measured for one to a socket. If not, the upload of a VLAN is
  wrong by 4 bytes per frame (0.3 % at full size); `pon0` is not affected.
- The speed and the processor's load under full traffic.
- A line with a VLAN on the fibre and NAT in this router, LAN and WiFi devices
  behind it: no router here has it.

## Proof with one short cable, no PC at it

`tools/test/true-counters/one-cable.sh`, for the H660GM-A (it refuses any other router). The cable goes
from LAN 3 to LAN 4 of the router itself, with two VLANs in it: 77 plays the Internet, 78 a home. The
ends on LAN 4 live in name spaces of their own, so every packet crosses the cable, and the router does
NAT between the two ends on LAN 3. Everything is in RAM; the way in over WiFi stays.

1. Copy it to `/tmp/one-cable.sh` on the router. `sh /tmp/one-cable.sh check` only reads.
2. `sh /tmp/one-cable.sh start`. It says when LAN 3 and LAN 4 are out of the LAN. **Only then** the cable:
   while both are in the LAN it makes a loop, and the LAN and its WiFi stand still.
3. `sh /tmp/one-cable.sh run`, about 2 minutes: a download, an upload, 100 downloads at once. The last
   line is `ALL PASSED` or the number of failures. Keep the whole output.
4. `sh /tmp/one-cable.sh back`, **then** pull the cable. The sockets go back when it is out. Without `back`
   the same happens 30 minutes after `start`, by itself.

If the router restarts with the cable in, pull the cable: after a start both sockets are in the LAN.
Nobody may save settings, or reload the network or the firewall, while it runs.

It shows that the counters of a VLAN are right in both directions (against the socket's own counters, the
other VLAN and the size of the files), that they move every second, that 100 connections are still
counted, and that the hardware forwards: a counter before the flow table says how much the processor saw.

It does not show the full speed or the load of forwarding alone, as the router also makes and takes the
traffic. Nor a fibre, WiFi devices or PPPoE. Host test: `tools/test/one-cable`.

## The full speed: a PC and one cable

One network cable from a PC to a free socket (here `lan3`) and two VLANs in it:
77 plays the Internet, 78 a home network. Nothing is written to the flash, and a
restart of the router takes all of it back.

Router (`ssh`):

    ip link add link lan3 name lan3.77 type vlan id 77
    ip link add link lan3 name lan3.78 type vlan id 78
    ip addr add 192.0.2.1/24 dev lan3.77; ip addr add 198.51.100.1/24 dev lan3.78
    ip link set lan3.77 up; ip link set lan3.78 up
    nft insert rule inet fw4 forward iifname "lan3.7*" oifname "lan3.7*" accept
    nft insert rule inet fw4 forward iifname "lan3.7*" oifname "lan3.7*" meta l4proto { tcp, udp } flow add @ft

`lan3` has to be in the list of `nft list flowtable inet fw4 ft`. The rules go
in from the top, so the `flow add` stands before the `accept`.

PC, with the socket of the cable as `$IF` and a name space for each side:

    for v in 77 78; do ip netns add v$v; ip link add link $IF name v$v type vlan id $v; ip link set v$v netns v$v; done
    ip netns exec v77 sh -c 'ip addr add 192.0.2.2/24 dev v77; ip link set v77 up; ip route add default via 192.0.2.1'
    ip netns exec v78 sh -c 'ip addr add 198.51.100.2/24 dev v78; ip link set v78 up; ip route add default via 198.51.100.1'
    ip netns exec v77 iperf3 -s &
    ip netns exec v78 iperf3 -c 192.0.2.2 -R -t 30     # a download, then without -R an upload

1. Before and after each run read `statistics/{rx,tx}_{bytes,packets}` of
   `lan3`, `lan3.77` and `lan3.78`, and `/sys/kernel/debug/*/diag` of the engine.
2. `lan3.77` rx (download) must be the bytes that iperf3 received plus 40 to 52
   per packet, and the same number of packets as `v77` sent on the PC, within
   0.1 %. During the run it must rise every second.
3. `mpstat 1`: the processor as idle as with the old firmware, the speed the
   same within 2 % (three runs each).
4. 200 connections at once (`-P 100` twice): still right, `acct_paths` 2/2 in
   `diag`, `uncounted` empty.
5. The same with PPPoE: a server in `v77` (`pppoe-server`) is a test of its own.

A G-2425G with its line: read `pon0` and the VLAN device next to a speed test of
known size.
