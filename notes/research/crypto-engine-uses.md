# Where the EIP-93 crypto engine could help (2027-01-02)

A choice for the owner. Nothing here is in a release. Two new modes, AES-CMAC and AES-GCM, were written
(AES-CMAC is openwrt-patches/0093; AES-GCM stayed a draft, pull request 78) and were measured on a DASAN H660GM-A (**[M]**). The other speeds are from `hw-accel.md` §7.3, `perf-round4.md` and
`vpn-bench.md`, measured on a Nokia G-2425G with AES-128. **[V]** measured, **[I]** worked out from the
source or from those numbers, not measured.

## What the engine is good at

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

## All the chip can do

Read from the engine's option registers and its register description (EIP-93 3.0p1).

| | In the engine | Used by our driver |
|---|---|---|
| AES-128/192/256 ECB, CBC, CTR | yes | yes |
| DES, 3DES (ECB, CBC) | yes | yes. Old, nothing new should use it |
| ARC4 | yes | no. Broken, leave it |
| MD5, SHA-1, SHA-224, SHA-256, each with HMAC | yes | yes |
| Cipher and HMAC in one pass | yes | yes, for IPsec |
| Whole packets of IPsec ESP, TLS 1.0/1.1, DTLS, SRTP: header, padding, number and tag | yes, old versions | no. The stock firmware uses ESP. For Linux, patches for ESP on another chip with this engine were posted in May 2026: 17 % faster than with the engine as a plain cipher. Their author withdrew them, because that chip has a faster unit. Something for later, if the VPN is built |
| Pseudo-random numbers | yes, but it needs a seed from elsewhere | no. Not a source of randomness |
| CBC-MAC, XCBC, AES-CMAC | **no**, the option bits are 0 | built from AES-CBC: 0093 |
| AES-GCM, GMAC | **no** GHASH | AES half in the engine: the draft |
| ChaCha20, Poly1305, SHA-384/512, SHA-3 | **no** | |
| RSA, curves, post-quantum | **no** | |

Other parts of the chip: the fibre unit has AES, but only for the frames on the fibre, with keys per GEM port. The
frame engine and the PPE have no crypto. We found no random number generator; the kernel makes its
randomness from timing. The WiFi chips encrypt their own frames.

## Newer modes, with the work shared

Each figure is from one run of 0.7 s, and the router was not quite idle: single ones may be off by a fifth.

| Mode | CPU alone [M] | The kernel's way with the engine [M] | Own version [M] | Verdict |
|---|---|---|---|---|
| **AES-CMAC**, 64 KiB and more | 12 MB/s | none | **51-54 MB/s** (0093) | **take it**, 4x |
| **AES-GCM**, 64 KiB and more | 5-6 MB/s | 10-12 MB/s | 14 MB/s (the draft) | little: GHASH stays on the CPU, 18 MB/s alone |
| AES-GCM for IPsec (rfc4106), 1,424 B | 6-7 MB/s | 11-13 MB/s (plain GCM) | 11-13 MB/s | no gain. AES-CBC + SHA-256 is far better |
| AES-CBC with HMAC-SHA-256, 1,424 B | 5-6 MB/s | 44-45 MB/s, one pass | not needed | best for IPsec: ~350 Mbit/s |
| AES-XTS, 4 KiB | 11-14 MB/s | 49-60 MB/s | not worth it, 10-20 % more at best [I] | the kernel's way, once CONFIG_CRYPTO_XTS is on |
| AES-CCM | not measured | engine for CTR, CPU for the tag | could share the code of 0093 | clients prefer GCM |
| GMAC | all of it is GHASH | none | no gain | no |

## The candidates

| Use | Cipher, size of a job | Can the engine do it | What the user gets | Cost | Worth it |
|---|---|---|---|---|---|
| **Signed network share (SMB3)** | AES-CMAC, up to megabytes | all of it, with 0093 | Windows 11 (24H2 and later) asks for signing by default. Today the CPU signs every byte. Over WiFi a file went to the router at 18.9 MB/s in place of 10.2, with half the CPU time [M] | ~6 KB of driver and up to ~6 KB of ksmbd, unpacked. No setting | **yes, first** |
| **Encrypted network share (SMB3)** | AES-GCM, up to 4 MiB | the AES half, with the draft | 0092 already gives ~14 MB/s against 7.8 without the engine [M]. The draft on top: 15.2 against 12.6 in one run, the same CPU time [M] | in the ~6 KB above | **done with 0092**, the draft is not needed |
| **IKEv2/IPsec VPN** | AES-CBC + SHA-256, ~1,400 B, many at once | all of it | VPN without an app: iPhone, Android, Windows and Mac have it built in. About line rate of a 100 Mbit/s port, with less CPU than WireGuard [I] | kernel with XFRM (every router's firmware), strongSwan ~0.4 MB packed, some MB of memory while on | **yes, second** |
| **Encrypted USB drive** (dm-crypt) | AES, 4 KB sectors, many at once | CBC all of it. XTS, the usual one: the AES part, the rest is light CPU work [I] | a lost or stolen drive can't be read. ~40-60 MB/s of AES instead of ~13, so a 100 Mbit/s port (12 MB/s) is full with CPU to spare [I] | kmod-dm, kmod-crypto-xts and cryptsetup. ~0.6 MB packed with its libraries, more if lvm2 comes along | **yes, third** |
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

1. **The signed network share: take 0093.** The code is written, costs about 12 KB and needs no setting. A signed share is
   nearly twice as fast with half the CPU time. It helps everyone with a Windows 11 PC and a USB drive on the router.
   **Leave the AES-GCM draft out:** it is a lot of security code for little gain. Encrypted shares have what matters from 0092.
2. **IKEv2 VPN.** The engine does the whole job, at a size where it is 5-6x faster. People notice it: no
   app. It is the most work: kernel, package, UI, tests with phones. WireGuard stays the first choice for
   people who can install an app.
3. **Encrypted USB drive.** Good speed and no work in the driver, but packages and UI. Fewer people will ask for it.

What is *not* known about 2: no IPsec tunnel has ever run on these routers, because our kernel has no XFRM. The
line-rate figure is worked out. AES-256, which Windows and Apple devices often ask for, is a little slower
than the AES-128 above. Behind the provider's shared IPv4 address (CGNAT) a phone outside reaches the router
only over IPv6, as with WireGuard.

## Plan for the signed network share

1. Done: 0091 and 0092 are in `main`. Self-tests with random data, speed and load of each mode are measured.
2. Done: files through the changed ksmbd, signed and encrypted, came back the same each time, signed ones at 21-22 MB/s both
   ways. Large requests are right.
3. The owner decides. Then a release, with the phone line, fibre and WiFi watched as usual.

## Plan for the IKEv2 VPN

1. **Driver first.** Done in 0094 to 0096 (`hw-accel.md` 7.2e): it compares the tag of every packet, never
   sleeps for the network code, reports the errors of every descriptor, and copies no packets. Still open: a
   limit for the wait for the engine at the start. Tests: `tools/test/eip93`.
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
