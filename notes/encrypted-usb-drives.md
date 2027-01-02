# Encrypted USB drives

A person encrypts a USB drive in Settings > USB, or plugs one in that a PC with
Linux encrypted. The format is LUKS2. Windows and macOS cannot open such a drive
themselves; they use it over the network while it is unlocked. The page says so.

Built and tested on a PC (2027-01-02), and built into an image for the H660GM-A, which starts
with it. Encrypting, unlocking and sharing a drive is **not yet tested on a router**: see the
list at the end. What each router has for it: `ikev2-vpn.md`, "The four routers".

## The parts

| Part | Where |
|---|---|
| The program that makes, opens, closes and re-keys a drive: `cryptdrive` | `packages/cryptdrive` |
| The kernel's device mapper, dm-crypt and XTS (`kmod-cryptdrive`): modules, loaded for the first such drive | `openwrt-patches/0099` |
| `mke2fs` for the file system inside | OpenWrt's `e2fsprogs` |
| Service, settings, keys, rpc `cortex.crypt`, page | luci-cortex: `packages/cortex-crypt`, `cortex/cryptdrive.js` |

On firmware without the first two, the page shows nothing of this.

## Decisions

- **Cipher.** `aes-xts-plain64` with a 256-bit key (AES-128 twice) and 4,096-byte
  sectors: what the crypto engine does fastest. It did AES-XTS in 4 KiB pieces at
  60 MB/s, the processor at 14. Drives with 512-byte sectors open too.
- **Password.** Argon2id with 32 MB, 2 seconds and one thread. PCs take more memory,
  but our routers have 256 or 512 MB in all. The password has at least 12 characters to
  make up for it. A drive from a PC that asks for more memory than there is free is
  refused with a sentence.
- **Opening by itself after a restart**: allowed, off until somebody turns it on
  (owner, 2027-01-02). The router then has a random key of its own in a further key
  slot, and never the password. The page says that it does not help against somebody
  who takes the router together with the drive.
- **That key** is `/etc/cortex-crypt/<id>.key`, for root only. It is in no backup, log or
  issue report. An update with "keep settings" takes it along. It goes away with a
  factory reset, when the option is turned off, and when the drive is removed from the
  list; then its slot on the drive goes too. A drive that is not plugged in at that
  moment keeps the slot, which nothing opens any more.
- **Encrypting erases the drive.** The window names the drive, its size and what is on
  it, and wants a tick for that drive. The service looks again before it starts: another
  drive or size in that place, or a drive the router itself uses, is refused. Only the
  headers are overwritten, so old files can be found until new ones take their place. The
  window says that too.
- **Passwords** go through pipes, from the page to `cryptdrive`. They are in no
  argument, file, log or event.
- **Locked by a person** stays locked, also when the router has a key, until the drive
  is plugged in again or the router restarts.

## Size

Measured on 2027-01-02 for the H660GM-A, whose kernel partition has 3,932,160 bytes:

| Kernel image (packed) | bytes | free |
|---|---|---|
| before | 3,728,964 | 191,958 |
| with the drives only | 3,729,254 | 191,668 |
| with the VPN only | 3,777,797 | 143,125 |
| with both | 3,775,784 | 145,138 |

(Free: after the 11,238 bytes that come with the kernel in its partition. The packed
size varies by a few KB with where things fall, so both together can look smaller
than one.)

The image's root file system grows by about 0.65 MB packed: `cryptdrive` 0.15, the
three modules 0.08, `mke2fs` and `e2fsck` with their libraries 0.37, service and page
0.01, the rest is rounding. `e2fsprogs` could be cut to `mke2fs` alone if room gets
tight.

## What is not tested

Everything that needs root or a router: opening a drive in the kernel, making ext4 on
it, mounting and sharing it, pulling it out while it writes, the speed, and the crypto
engine with it.

## Router test

With a USB drive that holds nothing of value, on the H660GM-A. Keep a second one,
encrypted on a PC with `cryptsetup luksFormat`. Passwords for the test only.

1. **Nothing changes without it.** After the start: `lsmod | grep dm_` is empty; an
   ordinary drive is mounted and shared as before. Note `free`.
2. **Encrypt.** Settings > USB > Encrypt a Drive. Too short a password, two
   different ones and no tick are refused. Then encrypt: how long does it take, how much
   memory is left (`free` once a second)? The drive is in the list as unlocked and is
   shared on the network. `cryptdrive info /dev/sdX`: aes-xts-plain64, 256, 4096.
3. **What the log has.** `logread`, `ps w` during the work, `ubus listen`: no password.
4. **Lock and unlock.** Lock while a file is being copied: refused as in use, nothing is
   lost. Lock at rest: `/dev/mapper` has nothing left. A wrong password: a sentence, and
   still locked. The right one: files are there.
5. **Restart without the option**: locked, not shared. **With it** (Options > Open by
   Itself): open and shared after the restart, without anybody. `ls -l /etc/cortex-crypt`:
   folder 0700, file 0600.
6. **The key stays home.** Download a backup and make an issue report: neither has the
   key or the folder. Update with "keep settings": the drive still opens by itself.
7. **Turn it off**: file gone, one slot fewer in `cryptdrive info`, locked after a restart.
8. **Change the password**: the old one is refused, the new one works, and a drive that
   opens by itself still does.
9. **Pull it out while it writes.** No crash; the list says "Not plugged in"; after
   plugging it in again it can be unlocked and the files that were complete are there.
10. **On a PC with Linux**: `cryptsetup open` with the password, mount, compare the
    checksums of some large files. **The PC's drive on the router**: unlock, read, write.
    One that asks for 1 GB of memory: the sentence about memory, and no crash.
11. **Speed**, a 1 GiB file with `dd`, `iflag=direct`/`oflag=direct`, `bs=1M`, and over the
    network share: an ordinary drive, an encrypted one with the processor alone, one
    with the crypto engine driver loaded before it is unlocked. Checksums each time.
12. **Together with the VPN**: copy to the encrypted drive over the network while a
    tunnel carries a speed test (`notes/vpn-router-test.md`). Both go on, no error in
    `dmesg`, checksums right.
13. **Factory reset** (on the test router only, last): `/etc/cortex-crypt` is gone, the
    drive asks for its password.
