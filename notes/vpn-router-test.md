# Testing both VPNs on a router

The IKEv2 VPN for devices (`ikev2-vpn.md`) and the site-to-site tunnels
(`ipsec-site-to-site.md`) on one router, with a PC in its LAN or WiFi as the other side.
State (2027-01-02, H660GM-A): parts A and B are done on the processor, see "What the first
test showed". Part C, with the crypto engine, and part D, what was repaired after it, are
still to run.

## The processor first, then the crypto engine

One thing at a time: parts A and B ran on the processor's own code, in an image that did
not load the engine's driver. Part C is the same with the engine: a normal image, which
loads the driver at the start. It begins with the changed packets.

## The two sides

`tools/test/vpn`: `build.sh OUT OPENWRT` makes `vpntest` for the PC and `vpntest.router`.
On the router, `/tmp/vpntest` and `/tmp/router.sh`. On the PC, a folder with `vpntest`,
`site.conf` and, from step B1, `phone.json` and `phone.conf`; `pc.sh` starts strongSwan in
namespaces. The PC needs no root and none of its network settings change. It looks like
somebody behind a NAT, so only the PC can begin; the router waits. The router beginning
by itself is not in this test. It would need ports 500 and 4500 of the PC.

    site.conf:  KEY_FILE=... LOCAL_ID=test-pc REMOTE_ID=test-router
                LOCAL_IP=10.99.0.1 LOCAL_NET=10.99.0.0/24 REMOTE_NET=<the router's LAN>
    phone.conf: ROUTER_ID=<content of /etc/ikev2/id>

Speed over WiFi is the speed of the WiFi: first without a tunnel, and every figure
with a tunnel is named beside it. Whether a VPN reaches more needs a cable.
`vpntest serve 5001` runs on the router, so its figures hold the work of making or
taking the data too: a router that only forwards is faster.

## A. Site to site, on the processor

| | Do | Right |
|---|---|---|
| A0 | Before anything: `router.sh save`; `lsmod`, `ps`, `netstat -lun`, memory | no `esp4`, no `xfrm_*`, no `charon`, nothing on 500 and 4500; the engine's driver is not loaded |
| A1 | `router.sh site PC LAN`, `router.sh key FILE`, `pc.sh up`, a ping to the router's LAN address from `pc.sh in WORK site` | answered within 20 s; the page (Settings > VPN > Site-to-Site) says connected, `AES_CBC 128` |
| A2 | `router.sh chip` | the driver is not loaded, `authenc(hmac(sha256-lib…` or `-generic`, nothing with `eip93` |
| A3 | `pc.sh forge WORK site LAN-ADDRESS` with `ROUTER_SH` set | 16 lines, all ok. **One FAIL ends the test** |
| A4 | The same with `pc.sh cipher WORK site aes256-sha256-modp2048` and `aes256gcm16-modp2048` | as A3 |
| A5 | `vpntest tcp` up and down, 10 s, 1 and 4 connections: without a tunnel, then AES-128, AES-256, AES-256-GCM; `router.sh load 8` beside each | figures and the busiest core; no reset, no line in the kernel log |
| A6 | `pc.sh spoil WORK site gone` for 60 s, then `none` | the page says "Not answering" after about 40 s (`quiet` in `router.sh state`), and no more after `none`; the same tunnel goes on within 30 s. The daemon itself gives up only after about 200 s |
| A7 | `pc.sh down`, `pc.sh up` | connected again, one tunnel in `router.sh state`, not two |
| A8 | A wrong key on the PC, then the right one | the page says the keys differ; then connected |

## B. The VPN for devices, and both together

| | Do | Right |
|---|---|---|
| B1 | `router.sh phone`, `router.sh profile > phone.json` | a time for the router's keys and one for the device's; RSA 3072 on this processor can take a minute |
| B2 | `pc.sh down`, `pc.sh up`, `pc.sh ctl WORK phone --initiate --child phone` | connected, address 192.168.8.2, the page shows the device |
| B3 | A ping to the router from the phone; one to an Internet address, when the router has the Internet | answered |
| B4 | `pc.sh forge WORK phone LAN-ADDRESS`, AES-128, then AES-256-SHA-256 and AES-256-GCM | 16 lines, all ok, each time |
| B5 | Both at once: `forge` of both side by side, then `vpntest tcp` of both | the two do not disturb each other; figures |
| B6 | The phone pings 10.99.0.1, and back | not answered: 192.168.8.0/24 is not among the tunnel's networks. With it added on both sides: answered |
| B7 | A normal restart of the router with both connected | the site is there again with a ping from the PC, without a hand on the router; the phone connects again (`pc.sh cipher WORK phone aes128-sha256-ecp256`); time from the start to the first ping; the driver is still out |
| B8 | The memory of `router.sh state` before, with both, and after an hour of traffic | `charon` about 5 to 8 MB, nothing grows |
| B9 | The page: switched off, on, the device removed | its tunnel ends at once, the other stays |
| B10 | Hardware NAT: a download through the router while A5 runs | its speed and load as without the VPN |
| B11 | `router.sh off` | as A0, and no key left in `/etc/ikev2` |

## C. With the engine

An image with the repaired driver (`openwrt-patches/0094` to `0096`), which loads it at the
start. AES-GCM does not use the engine, so all of C is with AES-128 and AES-256-CBC.

| | Do | Right |
|---|---|---|
| C1 | After the start: `router.sh save`, `router.sh chip` | `authenc(hmac(sha256-eip93),cbc(aes-eip93))`; "passed" in `/proc/crypto` for each algorithm of the engine |
| C2 | Settings as in A1 and B1, B2, then `pc.sh forge` for `site` and `phone`, each with AES-128 and AES-256 | 16 lines, all ok, each time. **Any FAIL: `router.sh chip off`, and the test ends** |
| C3 | `forge` of both at once, while `vpntest tcp` runs in the site's tunnel | good packets pass, the changed ones are counted, no other loss |
| C4 | A5 with AES-128 and AES-256, `router.sh load 8` beside each; then `router.sh chip off` and AES-128 once more | the engine's interrupts grow while it is in; figures and the busiest core with it and without it, on the same day and the same WiFi |
| C5 | `router.sh chip on`, then five times `chip off`, `chip on` with both VPNs set up, a ping through each after every step | answered each time, no line in the kernel log |
| C6 | Three normal restarts, both VPNs set up | each time: driver in, both answer again without a hand on the router, `forge site` once: 16 lines ok |
| C7 | One hour of traffic both ways, both VPNs | no line in the kernel log, no packet refused (`router.sh state`), memory stays |

## D. What was repaired

The tunnel with two networks, `router.sh site PC LAN-NET,192.168.8.0/24`, and the same two in
`REMOTE_NET` of `site.conf`. A ping from the PC through the site's tunnel runs all the time.

| | Do | Right |
|---|---|---|
| D1 | `router.sh source` | the line with `src` has the LAN's address, and there is a second line with `metric` |
| D2 | `router.sh vpn off`, a minute later `vpn on` | the ping goes on, a lost packet or two at most; `since` of the site in `router.sh state` keeps counting |
| D3 | `router.sh device off`, `on`, and another device added on the page | as D2 |
| D4 | With the phone connected: `router.sh device gone` | no certificate of it in the list, its tunnel ends, the site's goes on |
| D5 | `router.sh device again`, then the phone with the OLD profile: `pc.sh ctl WORK phone --initiate --child phone` | **refused** |
| D6 | `router.sh profile > phone.new.json`; once more with the old one; then with the new one | refused; connected |
| D7 | `/etc/init.d/network restart` | both answer again without a hand |
| D8 | `router.sh off`, then `uci get cortex.flows.managed_zone` | no `ipsec1` in it |

Stop at once, save the kernel log and go back to the earlier firmware: a changed packet
that is answered, a crash, a LAN that is not reachable, memory that keeps falling.

## What the first test showed

H660GM-A, 2027-01-02, on the processor, the PC over 5 GHz WiFi. Parts A and B are good:
no changed packet got through (8 runs, 16 of 16 each), no line in the kernel log, both
connected again after a restart. `charon` has 5.8 to 6.3 MB. The router's keys took 77 s,
a device's 28 s.

| Mbit/s, 1 and 4 connections | to the router | from the router |
|---|---|---|
| no tunnel | 310, 235 | 64, 94 |
| AES-128-CBC with SHA-256 | 30, 34 | 19, 28 |
| AES-256-CBC with SHA-256 | 33, 33 | 24, 23 |
| AES-256-GCM | 32, 32 | 11, 19 |

Each figure is one run.

**Where the time goes.** To the router one core (cpu1) is full, 86 to 100 %, nearly all of it
in network code, and the other three are nearly idle: one tunnel is one flow, and a flow
stays on one core. 34 Mbit/s are about 3,000 packets a second, so each costs that core about
320 µs. This is what is in them. The sum is measured, the parts are an estimate, no profile
was taken:

| | µs a packet | from |
|---|---|---|
| decrypt and check | about 180 | 63 Mbit/s of the C code on one core; this image had no assembly (79 to 85) |
| WiFi, network and TCP as without a tunnel | about 25 | 52 % of cpu1 at 235 Mbit/s |
| the answers (ACK), one for two packets, encrypted too | about 25 | estimate |
| IPsec's own way: out of UDP, the state, the second pass through the network code | about 90 | the rest |

So the cipher alone would do 60, and the rest brings it to about half. From the router no core is full
in most runs: there the WiFi and `vpntest`, which makes the data on the router, set the
limit, as without a tunnel (64 and 94).

**What the engine should bring.** With the driver on `main` the processor's part of a packet
falls from about 180 to 4 to 10 µs, and the same goes for the answers. About 130 µs stay, so one
core would reach 70 to 100 Mbit/s to the router (estimate). From the router the WiFi stays
the limit, so little changes there but the load. The engine itself does 492 with AES-128 and 366
with AES-256: after this the packet path is what counts, not the cipher.

Not run: everything with an Internet side (B3's second half, B10), and the hour of traffic.

Found and repaired: a site's tunnel with the devices' network in it stopped when that VPN was
switched off; a removed device's old profile worked again when a device of the same name was
added; a dead line was shown as connected for 200 s; the relay of `pc.sh` started
before its folder was there.
