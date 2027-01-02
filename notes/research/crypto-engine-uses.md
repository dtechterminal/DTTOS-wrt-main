# Where the EIP-93 crypto engine could help (2027-01-02)

A choice for the owner, nothing here is built. Speeds are from `hw-accel.md` §7.3, `perf-round4.md` and
`vpn-bench.md`, measured on a Nokia G-2425G with AES-128. **[V]** measured, **[I]** worked out from the
source or from those numbers.

## What the engine is good at

- It can do: AES and 3DES (ECB, CBC, CTR), MD5, SHA-1, SHA-224, SHA-256, HMAC, and for IPsec both in one go.
- It can't do: ChaCha20 (WireGuard), the check sum half of AES-GCM (GHASH), SHA-384/512, or the public-key
  work at the start of a connection (RSA, curves, post-quantum).
- Every job has a fixed cost: descriptor, interrupt, waking the caller. Small jobs lose, large ones win.

| Work | CPU, one core | Engine | Gain |
|---|---|---|---|
| IPsec packet, 1,424 B, AES-CBC + SHA-256 [V] | 7.6 MB/s (61 Mbit/s) | 39.6 MB/s (317 Mbit/s) | 5x |
| the same with SHA-1 [V] | 7.5 MB/s | 44.8 MB/s (358 Mbit/s) | 6x |
| AES-CBC, 4 KB, one job at a time [V] | 13 MB/s | 39 MB/s | 3x |
| AES-CBC, 8 KB, eight jobs waiting [V] | 13 MB/s | 64 MB/s | 5x |
| AES-CBC, 1 KB, one job at a time [V] | 13 MB/s | 19 MB/s | 1.4x |
| AES, 512 B and less, one job at a time [V] | 13 MB/s | 12 MB/s and less | none, the CPU does it |
| SHA-1 alone, 8 KB [V] | 19 MB/s | 13 MB/s | slower |

Only the kernel reaches the engine. A program would need AF_ALG (not in our kernel) and a system call
with its data for every job.

## The candidates

| Use | Cipher, size of a job | Can the engine do it | What the user gets | Cost | Worth it |
|---|---|---|---|---|---|
| **IKEv2/IPsec VPN** | AES-CBC + SHA-256, ~1,400 B, many at once | all of it | VPN without an app: iPhone, Android, Windows and Mac have it built in. About line rate of a 100 Mbit/s port, with less CPU than WireGuard [I] | kernel with XFRM (every router's firmware), strongSwan ~0.4 MB packed, some MB of memory while on | **yes, first** |
| **Encrypted USB drive** (dm-crypt) | AES, 4 KB sectors, many at once | CBC all of it. XTS, the usual one: the AES part, the rest is light CPU work [I] | a lost or stolen drive can't be read. ~40-60 MB/s of AES instead of ~13, so a 100 Mbit/s port (12 MB/s) is full with CPU to spare [I] | kmod-dm, kmod-crypto-xts and cryptsetup. ~0.6 MB packed with its libraries, more if lvm2 comes along | **yes, second** |
| Encrypted network share (SMB3) | AES-GCM, up to 4 MiB | the AES half; it does so today | up to ~2x against the CPU alone [I] | none in flash. Needs 0092, without it 1 MiB and more goes wrong | repair it, then measure |
| OpenVPN | program: AES-GCM or ChaCha20, ~1,400 B | not from a program. In the kernel (DCO) only the AES half | little. WireGuard is there and faster | ~0.4 MB and more | no |
| kTLS, HTTPS of the web UI | AES-GCM or ChaCha20, up to 16 KB | the AES half at best | nothing one would notice: pages are small, and the start of a connection costs most | kernel TLS, a web server that uses it | no |
| SRTP of the phone | AES-CTR, 160-240 B, 50 a second | too small, the CPU does it | none: two calls are ~0.1 MB/s | | no |
| Check sums of downloads, signatures | SHA-256 of one file; Ed25519, ML-DSA | SHA-256 only, hardly faster or slower | none: a 15 MB image takes about a second, once | | no |
| TR-069, DDNS, DNS over HTTPS | TLS, a few KB | no | none | | no |
| Backups | a few hundred KB, rarely | not from a program | none | | no |
| WiFi | AES-CCM | not needed | the WiFi chip encrypts. mac80211 never gives work to drivers like this one | | no |
| WireGuard | ChaCha20-Poly1305 | **no** | | | not possible |

Which routers: Nokia G-2425G, DASAN H660GM-A, RH821GWV-DG/RH802W have the driver. The MT41P (EN7523) has
the same engine at 0x1fb70000, but no device tree node, and nobody has tried it.

## Recommendation

1. **IKEv2 VPN.** The only use where the engine does the whole job, at a size where it is 5-6x faster. People
   notice it: no app. WireGuard stays the first choice for people who can install one.
2. **Encrypted USB drive.** Good speed, little work in the driver. Fewer people will ask for it.

What is *not* known about 1: no IPsec tunnel has ever run on these routers, because our kernel has no XFRM. The
line-rate figure is worked out. AES-256, which Windows and Apple devices often ask for, is a little slower
than the AES-128 above. Behind the provider's shared IPv4 address (CGNAT) a phone outside reaches the router
only over IPv6, as with WireGuard.

## Plan for the IKEv2 VPN

1. **Driver first.** With a full ring (512 jobs) it sleeps, also for the network code, which must not. Refuse
   or queue instead (upstream wants the crypto_engine queue). Also limit the wait for the engine at the
   start, and report errors of every descriptor. Tests: `tools/test/eip93`. 0091 and 0092 have to be in.
2. **Measure before building more.** One test image with XFRM and ESP, and `tools/bench/vpn` with fixed keys, no
   strongSwan. **Go on only if** a tunnel reaches ~80 Mbit/s on a 100 Mbit/s port with less CPU than
   WireGuard's 275 cpu%/100 Mbit/s, and plain routing and hardware NAT are as fast as before. Otherwise stop
   here; only the driver work remains, which is worth having anyway.
3. **Packages.** strongSwan with only the parts we need, one ESP choice first: AES-CBC + SHA-256. The size goes
   into the release notes.
4. **Settings > VPN.** One switch, name and key for each device, steps for iPhone, Android and Windows. Off
   until somebody turns it on, and no open port before that (UDP 500 and 4500).
5. **Tests.** Real phones and Windows, over IPv6 and from behind another NAT; a day with traffic; the phone
   line and fibre as before. Traffic for the tunnel must never go out through the hardware NAT
   unencrypted: that gets a test of its own.

Every router gets the XFRM kernel, so step 2 needs a start on each model before a release.

## Plan for the USB drive, if chosen

4 KB sectors (`cryptsetup --sector-size 4096`): with 512 B the CPU does all the work. Unlocking must not take
more memory than a 256 MB router has: limit Argon2 when the drive is made. A drive made on a PC may ask for
1 GB and then can't be opened here; say so in the UI.
