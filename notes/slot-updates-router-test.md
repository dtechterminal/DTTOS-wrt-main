# Router tests: updates into the other firmware slot (Nokia G-2425G)

They prove on a real G-2425G what the host tests (`tools/test/other-slot`,
`tools/test/slot-partitions`) can only model. Do them in this order and stop at the
first surprise. The result of each belongs in this file, with the date.

**Run so far (2027-01-02, one router, build with this code in slot B):** 1 and 2
passed. Three updates in a row counted 0, 1, 2; slot A had the same sum after each;
the phone port's files came back; the setting "Stock firmware" survived an update.
The dead moment took 1.7 ms on average and 2.9 ms at most, then without real-time
priority. That was fixed afterwards, and `--check-priority` says "granted" there.
**Test 3, the first write into slot A, and all later ones have not been run.**

**Serial cable:** tests 1 and 2 do without. From test 3 on it is a must, connected
and logged, before slot A is written for the first time. There is one moment in
which a power cut leaves nothing that starts (see "The dead moment"), and only the
bootloader's serial console gets a router out of that.

**Exception of 2027-01-02, for one router.** The owner was told about that moment and
asked "Shall we do the six tests without the serial cable?". The answer, before 15:47
IST: "Yes, without the cable: I accept that small risk". It holds for the owner's
home G-2425G only; on every other router the cable stays a must. Done instead: a
checked copy of the whole flash in two places, the slot A part of it accepted by
`slotcompose --check-stock`, and nobody touches the plug while slot A is written. If the
first page is reported missing: no restart, write the slot again from the running system.

**Not for this test:** a G-2425G-A with 41.5 MiB slots, or one with the flag
format of issue #67, needs its own run by somebody who owns one. Until then
`g2425g-slots` never offers slot A there (`why=untested`, function `tested`). In such a
run, test 3 needs one more line in `/tmp/g2425g-update`: `untested=yes`.

**Switched off in releases.** Until the tests below have passed, no update writes
into slot A: `g2425g-slots status` says `count_min=0` and `why=off`, the web UI has no
setting "Stock firmware", and every update goes over slot B. For these tests switch it
on first, and off again at the end:

```sh
ssh $R 'uci set system.@system[0].slot_a=1; uci commit system; rm -f /tmp/g2425g-slots; g2425g-slots status'
ssh $R 'uci delete system.@system[0].slot_a; uci commit system; rm -f /tmp/g2425g-slots; g2425g-slots status'
```

It is one of the settings: updates and backups keep it, a factory reset takes it out.

## Before the first test

On the PC. `R` is the router, `OLD` the release it runs, `NEW` and `NEW2` two newer
builds that have this feature.

```sh
R=root@192.168.1.254
OLD=old-sysupgrade.bin NEW=new-sysupgrade.bin NEW2=new2-sysupgrade.bin
mkdir -p dump && ssh $R 'cat /proc/mtd' > dump/proc_mtd.txt
for n in $(sed -n 's/^mtd\([0-9]*\):.*/\1/p' dump/proc_mtd.txt); do
	ssh $R "cat /dev/mtd${n}ro" > dump/mtd$n.bin
	[ "$(sha256sum < dump/mtd$n.bin)" = "$(ssh $R "sha256sum < /dev/mtd${n}ro")" ] || echo "mtd$n differs"
done
ssh $R 'sysupgrade -b -' > dump/settings.tar.gz
ssh $R 'g2425g-bootflag show; cat /sys/class/mtd/mtd*/bad_blocks'
```

`flag`, `ubi` and the log change while the router runs: those may differ. `linux`
(slot A, the Nokia firmware) must not. The dump holds passwords and the unit's own
data: keep it private.

The same look after every test, called **LOOK** below:

```sh
ssh $R 'cat /etc/g2425g-release; g2425g-slots status; g2425g-bootflag state
  cat /etc/g2425g-commit-pending; cat /proc/mtd; logread -e bootcount -e g2425g-slots
  dmesg | grep -iE "slot|ubi|bad|ecc"'
```

**Way back while slot B still starts** (tests 1 to 6): restart. If the router hangs,
unplug it once. Back to stock in tests 1 and 2: `g2425g-bootflag commit-slot0 --write
--save-dir /root/flag-save && reboot`, with the fibre unplugged.

## 1. No "Keep OpenWrt" after an update

Update from `OLD` to a build with only that change, in the web UI, with the
dashboard open in a second tab.

- Must be seen: "Checking the new firmware", no button; about two minutes later it is gone
  without a reload. LOOK: `commit=1 next_active=1 active=1`, no pending mark.

## 2. The new kernel part, still in slot B

`scp $NEW $R:/tmp/new.bin`, then `ssh $R 'sysupgrade -v /tmp/new.bin'`.

- Must be seen: the update goes over slot B as ever (no line "the update goes into
  slot A"). LOOK: `running=B other=A kind=stock count=0 ready=1`, the partitions `ubi`
  and `ubi-other` in `/proc/mtd`, same sizes, and the log line "kept the phone port's
  files". WiFi calibration, fibre, phone and hardware NAT as before.
- `count=0` is right: the release that brings the feature is not counted.
- Slot A is untouched: `ssh $R 'sha256sum < /dev/mtd2ro'` is that of `dump/mtd2.bin`
  (with the number of `"linux"` in `/proc/mtd`).
- The phone port's files: `ssh $R 'rm -r /lib/firmware/airoha-voice; g2425g-slots
  voice-restore; ls -l /lib/firmware/airoha-voice'` brings back 16984 and 498 bytes.
- Measure the dead moment now (next section). Nothing in slot A is touched by that.
- Then two ordinary updates in the web UI (`NEW2`, `NEW`): `count=1`, `count=2`.
  After the second: the note "Make a backup of the Nokia firmware now".

- The setting, before the second of them: Settings → Management → Backup and Restart,
  **Stock firmware**. Nothing is chosen. Choose "Keep it", then "Use its place for
  updates" (it asks for the tick), then "Keep it" again, and leave it there: the
  choice is still shown after the update and after a restart. LOOK after each:
  `uci get system.@system[0].keep_stock` says 1, 0, 1, and `"linux"` is unchanged.

### The dead moment

The bootloader reads the first page of slot A at **every** start, also to start
slot B (the load address is in it). When slot A is written, that page is missing
from the erase of its block until the page is written. Everything else is
written before that, the block comes last, with the data ready in memory, memory
locked and real-time priority. Whether the router grants that priority, without
touching the flash (musl's own call for it always fails, so the tool asks the
kernel itself):

```sh
ssh $R 'g2425g-kernelwrite --check-priority'
```

Expected: `real-time priority: granted (policy 1, priority 50), then policy 0 again`.
If a write does not get it, the output and the kernel log say
`kernelwrite: no real-time priority: <reason>`. Then the time of the dead moment:


```sh
ssh $R 'g2425g-kernelwrite --time-erase'
```

It does the same two steps on the block of `wifi-cal`, which the next start fills
again, and prints `erase and first page, N times: ... us on average`. Expected: a
few milliseconds. The real value is printed by every write into slot A:
`slot A: first page missing for N us`. Write both down here. More than 20 ms
is a reason to stop.

To see it from outside: a scope or logic analyser on the flash's R/B# pin shows the
erase and the page program.

It can't be made zero with this bootloader. That would need a small fixed loader in
slot A that is never written again.

## 3. OpenWrt into slot A, one start, not confirmed  (serial from here on)

By hand, as the web UI would after the yes. `count` is 2 from test 2.

```sh
scp $NEW2 $R:/tmp/new.bin
ssh $R 'h=$(sha256sum < /tmp/new.bin | cut -d " " -f 1)
  printf "release=test\nreplace_stock=%s\n" $h > /tmp/g2425g-update
  g2425g-slots check /tmp/new.bin; echo "exit $?"'          # must be: exit 0
ssh $R 'sysupgrade -v /tmp/new.bin'
```

- On the serial console: "the update goes into slot A", the root filesystem, the
  kernel, `slot A: first page missing for N us`, "slot A is written and starts next".
  Then the bootloader starts slot A.
- As soon as SSH answers, and within a minute: `ssh $R '/etc/init.d/g2425g-bootcount
  stop'`, so that nobody confirms it. LOOK: `commit=1 active=0`, `running=A other=B`,
  the root filesystem and WiFi calibration come from slot A (`dmesg`, no WiFi
  calibration error).
- `ssh $R reboot`: **slot B must start again**, with its settings. LOOK: `running=B
  kind=broken failed=test`. Web UI: "The last update did not work".
- If slot A does not start at all: unplug once. Slot B must start.

## 4. The same, confirmed

Run the web UI update to `NEW2` this time. It must not ask about the Nokia firmware (it is gone),
and the setting **Stock firmware** is no longer shown.

- Must be seen: after about two minutes `commit=0 next_active=0 active=0`,
  `running=A other=B kind=openwrt`, `release=` names the version in slot B.
- Everything from slot A: fibre to O5 and Internet, both WiFi bands with the same MAC
  addresses and power as before, VoIP call both ways, hardware NAT under load, the apps
  that were installed, the web UI with the slot card ("Way back").
- A factory reset in slot A, then the phone port: it must still work (the files come
  from the `log` partition). Put the settings back from `dump/settings.tar.gz`.

## 5. From A to B, and back with "Start the previous version"

- Update to `NEW`: goes into slot B, `running=B`, settings and apps there, voice add-on
  installed again by itself.
- "Start the previous version": slot A starts, with the settings of that time,
  confirms itself, `running=A`. Again: back in B.
- `sysupgrade` with `OLD` (an image from before this feature) from B: it must go over the
  slot that runs (`check` says exit 10) or be refused, never into slot A.

## 6. A broken version must return by itself

Running in B, confirmed, A holds the version before. First the root filesystem:

```sh
ssh $R 'g2425g-slots previous --write && mtd erase ubi-other && reboot'
```

- Serial: the kernel in A starts, finds no root filesystem, panics, restarts after
  5 s. Slot B must start. LOOK: `kind=broken`.

Then update once (fills slot A again), once more until B runs, and break the kernel.
Only with `bad_blocks` = 0 for `linux`, and **never block 0**:

```sh
ssh $R 'n=$(sed -n "s/^mtd\([0-9]*\):.*\"linux\"$/\1/p" /proc/mtd)
  g2425g-slots previous --write
  dd if=/dev/zero of=/dev/mtdblock$n bs=128k seek=8 count=1 && sync && reboot'
```

- Serial: the bootloader fails to unpack the kernel. It restarts or hangs; after one
  unplug slot B must start.

## 7. Power cuts while writing

With a switchable socket, running in B, updating into A, then running in A, updating into
B. At least three cuts each: while the root filesystem is written, while the settings are
written, while the kernel is written.

- **Not** in slot A's first block. It comes last: cut before the line
  "slot A: first page missing" can come, so within the first 5 s of the kernel part.
- After every cut the version that ran before must start, with its settings. LOOK:
  `kind=broken`. Then update again.
- One cut right after "slot A is written and starts next": either version may start, both
  are good.

## 8. The Nokia firmware back from a backup

The steps of the install guide, "Your own copy of the stock firmware", with
`dump/mtd2.bin`, running in slot B, fibre unplugged.

- Must be seen: `slotcompose --check-stock` accepts the file, `cmp` finds no difference,
  LOOK says `kind=stock`, and after `commit-slot0` the Nokia firmware starts.
- Then install OpenWrt again with the one-line installer.

## 9. Then

A pre-release, and some days on the owner's router. Then `slot_a_on` can go, and
routers are offered it.

## If nothing starts any more

Only the serial console helps: the bootloader loads a kernel into memory from there
([PORT_PLAN.md](PORT_PLAN.md), row D12). From that system put `dump/mtd2.bin` back into
`linux` as in test 8, and the boot record with `g2425g-bootflag restore`.
