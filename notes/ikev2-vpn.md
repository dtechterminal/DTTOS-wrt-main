# The IKEv2 VPN

People reach their home network from a phone or computer with the VPN that iOS,
iPadOS, macOS, Windows and Android have built in. State: first version. It ran on the
H660GM-A on 2027-01-02 with strongSwan on a PC as the phone, without the crypto engine:
`vpn-router-test.md`. No real phone or Windows PC has used it yet.

## Parts

| Part | Where |
|---|---|
| strongSwan's `charon` and `swanctl`, only IKEv2 with certificates, one piece | `packages/ikev2-charon` (version: OpenWrt's package feed) |
| ESP, the xfrm interface, no DES, MD5, AH, IPComp, PF_KEY; nothing loaded at boot | `kmod-ikev2`, `openwrt-patches/0098` |
| Keys, profiles, settings, state | luci-cortex `packages/cortex-ikev2` |
| The page, Settings > VPN > IKEv2 | luci-cortex `cortex/ikev2.js` |
| **Needed first**: the crypto engine's driver never sleeps for a packet. Without it a full ring stops the router from network code | `openwrt-patches/0095` (EIP-93: a full ring never makes network code sleep), on `main` |

## Size

Built for the H660GM-A, whose kernel partition is the tightest (3,932,160
bytes, a hard limit): the kernel grows by about 47 KB. With the encrypted drives in
the same image 154,955 bytes stay free (2027-01-02). The modules are 43 KB, strongSwan
470 KB and our part 29 KB as packages.

## The four routers

The packages come with the shared list (`configs/g2425g-test.diffconfig`), so every
router gets the VPNs and the encrypted drives. None leaves them out.

| | Encryption | Room for the kernel | State |
|---|---|---|---|
| Nokia G-2425G | crypto engine (EIP-93) | 6,225,920 bytes, about 2.4 MB free | in no image that ran yet |
| DASAN H660GM-A | crypto engine | 3,932,160 bytes, 154,955 free: the tightest. The build stops when it is too large | ran without the engine |
| Richerlink RH821GWV-DG | crypto engine, the same chip | 4,325,376 bytes, about 0.5 MB free with a kernel of that size | in no image that ran yet |
| GX Group MT41P | the processor alone. The chip has an EIP-93, but nobody has tried it there, and the router leaves the driver out (`DROP_PACKAGES`). Its cores have no AES instructions | 3,682,304 bytes for the whole boot image, 121,156 free in v2027.1.1, before this. The growth there is not measured yet | in no image that ran yet |

## What is encrypted with what

First for the data: AES-128-CBC with HMAC-SHA-256. The EIP-93 does both in one
pass: 492 Mbit/s with 1,424-byte packets, measured on the H660GM-A with the
engine alone. With AES-256 it does 366. The driver of today gets 317 of it, one
processor core about 60. A whole tunnel is not measured. AES-256 is the second
choice, and stays the first for the connection itself (IKE), where speed is nothing.
AES-GCM is last, for a device that has nothing else: the engine does only its
AES, 90 to 100 Mbit/s at best. Nothing with SHA-1, MD5, 3DES or MODP-1024.

| System | How it gets AES-128-CBC with SHA-256 |
|---|---|
| iPhone, iPad, Mac | `.mobileconfig`: `AES-128`, `SHA2-256`, group 19 |
| Windows 10, 11 | a script: `Set-VpnConnectionIPsecConfiguration`; its own window offers only weak keys |
| Android 11 and newer, IKEv2/IPSec RSA | offers it itself; our server picks it |

## Certificates

Each router has a certificate authority of its own, RSA 3072 (Android and the
iPhone's own VPN window take no other kind). A device gets a key and a
certificate; the router keeps the certificate and never the key, so a profile
is there once, and gone after ten minutes if nobody fetches it. A new profile
ends the old one. The server's certificate lasts
824 days (Apple: 825 at most). Once a week the router looks, and makes a new one
90 days before the end. Devices know the router by `vpn-<6 hex>.internal`, so a new public name
needs no new certificate authority.

## The network

- The interface `ikev2` (xfrm) is in the LAN's zone, as WireGuard servers are.
- Each device has an address of its own; IPv6 from the LAN's /64
  (`cortex-ip6share`, `<prefix>::f:2:<n>`), DNS is the router.
- All traffic through home, or only the home network's. In the second case a
  device gets IPv4 only.
- A phone that goes from WiFi to mobile comes back before its old tunnel has
  ended. strongSwan gave it no address then, as each device has only one:
  `packages/ikev2-charon/patches/100-pool-of-one-address.patch`. A strongSwan
  where it does not apply stops the build: look at `get_existing()` again.
- Hardware NAT does not take what comes out of or goes into the tunnel: the
  kernel leaves packets with an IPsec state alone (`nft_flow_offload`), and the
  interface is none that the PPE knows. The processor forwards them, as with
  WireGuard. Other traffic keeps hardware NAT.
- Behind CGNAT nobody can connect over IPv4. The page says so before the setup.

Tunnels between two sites use the same daemon and modules: `ipsec-site-to-site.md`.

## To test on a router

1. The VPN is off: no module of `kmod-ikev2` loaded, no `charon`, ports 500 and
   4500 closed.
2. Switch it on: how long the first keys take (RSA 3072 on this processor:
   expected tens of seconds), memory of `charon` with one and five devices
   (11 MB on the PC, 3 MB its own).
3. iPhone, Mac, Windows 11, Android: profile, connect, LAN, Internet, IPv6.
   `swanctl --list-sas` must show `AES_CBC-128/HMAC_SHA2_256_128`.
4. `/proc/crypto`: `authenc(hmac(sha256-eip93),cbc(aes-eip93))` in use, and
   the speed of a download and an upload through the tunnel, next to WireGuard.
5. A phone goes from WiFi to mobile and back during a call or a download. A PPPoE
   reconnect with a new IPv6 prefix, with a phone connected.
6. The same while the network share copies a large signed file (the full ring).
7. Turn off, remove: everything from 1 again. Restart: it comes back by itself.
8. The LAN stays reachable through all of it, hardware NAT for other traffic too.

## Later

- The router as a client of another IKEv2 server: the program can do it, the
  page and the routing (policy, DNS, which devices use it) are the work.
