# Site-to-site tunnels with IPsec (IKEv2)

Settings > VPN > Site-to-Site VPN connects the home network with the network
behind another gateway: another DTTOS router, UniFi, pfSense, OPNsense, MikroTik,
FortiGate or strongSwan. State: first version. It ran between the H660GM-A and strongSwan
on a PC on 2027-01-02, without the crypto engine: `vpn-router-test.md`. No gateway of
another maker has been tried.

## Parts

Nothing is new in the firmware: the daemon (`packages/ikev2-charon`) and the modules
(`kmod-ikev2`) are those of `ikev2-vpn.md` (which needs `openwrt-patches/0095`), so the **kernel does not grow**. The rest
is in luci-cortex: `packages/cortex-ikev2` (`ipsec.uc`, `vici.uc`, the netifd protocol
`ipsec`) and the page `cortex/ipsec.js`, about 12 KB in the root file system.

## Route-based, and why

Each tunnel is an interface of its own (`ipsec1`, XFRM interface) with routes to the
networks of the other side. The kernel part for it is there already, for the VPN of
devices. It gives each tunnel a firewall zone, keeps its traffic away from the
masquerading of the Internet side, and **nothing can leave in the clear**: while the
tunnel is down, the routes still lead into the interface, which drops the packets.

What the two sides agree on (traffic selectors) is a setting, as makers differ:

| Setting | For |
|---|---|
| All in one (default) | DTTOS, strongSwan, pfSense and OPNsense with policies |
| One pair for each | MikroTik (one network a side in a policy), FortiGate with a phase 2 for each pair |
| Everything, routes decide | UniFi route-based, pfSense and OPNsense with VTI, FortiGate with 0.0.0.0/0 |

## Encryption

Automatic offers, in this order, for the data: AES-128-CBC with SHA-256 (the
fastest on the engine, 492 Mbit/s for the cipher alone), AES-256-CBC with SHA-256
(366), AES-256-CBC with SHA-512 or SHA-384, AES-GCM (the engine does only its AES: 90
to 100 at best). Groups 14, 19, 31, 15, 16 and 20; group 14 first, as every maker has
it. 3DES, MD5, SHA-1 and groups under 14 are not offered and cannot be chosen.

The page marks what the engine does not do in one go. It knows from `/proc/crypto`, so
the MT41P, whose engine is off, gets no such marks. Its processor has no AES
instructions and is not measured; AES-128 is the cheapest there as well.

The engine does not help with the key exchange. It runs once per connection and hour.

## What the other side needs

From the makers' documents and forums, **not tried**:

| Gateway | Set there |
|---|---|
| UniFi | IKEv2, AES-128 or AES-256, **SHA-256** (its default is SHA-1), DH 14 for IKE and ESP, PFS on. Its local ID is its Internet address unless another is set |
| pfSense, OPNsense | IKEv2, mutual PSK, AES-128 (or 256), SHA-256, group 14; identifiers "IP address" or the ID set here |
| MikroTik | profile and proposal: `aes-128`, `sha256`, `modp2048`; exchange mode `ike2`; one policy for each pair of networks, here "One pair for each" |
| FortiGate | IKE version 2, `aes128-sha256`, group 14 in phase 1 and 2; several subnets: one phase 2 each, here "One pair for each" |
| strongSwan | `proposals = aes256-sha256-modp2048`, `esp_proposals = aes128-sha256-modp2048`, `auth = psk` |

Without PFS on the other side, the tunnel comes up and its first renewal works as
well: "no key exchange" is the last choice of each list.

## Cases

- Behind CGNAT this router has to start, needs a local ID, and the page says both. It
  refuses to wait then. Both behind CGNAT cannot work; the page points to Tailscale.
- A name as remote address is looked up again at every try. A side without a fixed
  address leaves the field empty at the other end and is known by its ID.
- Networks that are on both sides, in this router or behind another tunnel are
  refused, with the reason.
- Both start at the same moment: each side ends the other's connection, and with
  strongSwan's own `close_action` both start again at once, over and over. So the
  service itself starts again what ended, after one to five seconds.
- The pre-shared key is a file, readable by root (`/etc/ikev2/psk`). UCI has only its
  name. The page can write it and not read it. Backups hold it, as they hold the
  keys of WireGuard. A key that no tunnel uses goes after a day, not at once: the
  rollback of an Apply may need it.

## Hardware NAT

The PPE only takes what leaves through the router's own ports, and
`nft_flow_offload` leaves alone what comes out of a tunnel, so nothing of a tunnel
reaches it. fw4 puts the interface into its flow table; the kernel refuses hardware
offload for it and goes on with the others (OpenWrt's kernel patch 701). A change
of the settings reloads the firewall, never the PPE. In the test a TCP connection in
the software flow table still goes encrypted.

## To test on a router

With a PC as the other side: `vpn-router-test.md`, which comes first. Then with two
routers, or one and a PC behind a switch. Nothing on a line that
somebody uses.

1. No tunnel: no module of `kmod-ikev2`, no `charon`, ports 500 and 4500 closed.
2. A tunnel to strongSwan on the PC with the defaults. The page says connected;
   `swanctl --list-sas` shows `AES_CBC-128/HMAC_SHA2_256_128`.
3. **Is the engine used?** `/proc/crypto`: `authenc(hmac(sha256-eip93),cbc(aes-eip93))`
   with a use count over 1 while the tunnel is up, and the engine's line in
   `/proc/interrupts` grows with the packets (`watch -n1 grep eip93 /proc/interrupts`).
4. **How fast?** `iperf3` between a PC behind each side, 30 s, each way, one and four
   connections, `mpstat -P ALL 1` beside it. AES-128-SHA-256, AES-256-SHA-256,
   AES-128-GCM, then with the engine's driver out (`rmmod crypto_hw_eip93`). Expected with
   today's driver: under 317 Mbit/s with the engine, about 60 for each core without.
5. The same while the other LAN ports carry a download with hardware NAT: its speed
   and processor use stay as they were.
6. A PPPoE reconnect, the other side restarted, the key changed on one side and back.
   The page gives the reason each time.
7. The VPN of devices together with a tunnel; a phone reaches the other site.
8. `tcpdump` on the Internet side: no packet with an address of the two LANs, also
   while the tunnel is down.
9. Remove everything: 1 again, the firewall has no rule of it, the LAN was reachable
   the whole time.
