"""Exercise the PPE preinit loader, latch, watchdog and its init script with fake LAN, phone and
reboot commands, and check that the PPE file names agree across the files that use them."""

from pathlib import Path
import io
import os
import re
import tarfile
import subprocess
import tempfile

# BUSYBOX=/path/to/busybox runs the scripts under test with "busybox sh"
# (the box's ash) instead of the host's sh; the stubs stay host scripts.
SH = [os.environ["BUSYBOX"], "sh"] if os.environ.get("BUSYBOX") else ["sh"]


def shim(bindir):
    """Some busybox builds run sleep as a built-in applet, ahead of PATH; a
    shell function wins over an applet, so route sleep to the stub."""
    return f'sleep() {{ "{bindir}/sleep" "$@"; }}\n' if os.environ.get("BUSYBOX") else ""


root = Path(__file__).resolve().parents[3] / "configs/files"
watchdog_src = (root / "usr/sbin/g2425g-ppe-watchdog").read_text()
loader_src = (root / "lib/preinit/05_wait_lan").read_text()
rearm_src = (root / "lib/preinit/81_g2425g_ppe_latch").read_text()
initd_src = (root / "etc/init.d/g2425g-ppe-watchdog").read_text()

OK, FAIL = ["ok"], ["fail"] * 3  # lan_ok stops at the first port that connects


def stubs(temp):
    scripts = {
        # nc pops one outcome per call; when the script runs out the case ends.
        "nc": '''o=$(head -n 1 "$SEQ"); sed -i 1d "$SEQ"
[ -n "$o" ] || { echo END >> "$MARK"; kill -TERM "$(cat "$WDPID")"; exit 1; }
[ "$o" = ok ] && exit 0
echo "NC $1" >> "$MARK"
[ "$o" = refused ] && { echo "nc: can't connect to remote host ($1): Connection refused" >&2; exit 1; }
echo $(( $(cat "$UPTIME") + 3 )) > "$UPTIME"; exit 1''',
        "timeout": 'shift; exec "$@"',
        # MAXUP ends a case in which nc is never called (nothing to check)
        # and the start trial (/sbin/boot-guard) ends at uptime TRIAL_END
        "sleep": '''echo SLEEP >> "$MARK"; echo $(( $(cat "$UPTIME") + $1 )) > "$UPTIME"
[ -z "$TRIAL_END" ] || [ "$(cat "$UPTIME")" -lt "$TRIAL_END" ] || rm -f "$PPE_TRIAL_PID"
[ -z "$MAXUP" ] || [ "$(cat "$UPTIME")" -lt "$MAXUP" ] || { echo END >> "$MARK"; kill -TERM $PPID; }''',
        # the default route appears at uptime IP_FROM (never when NOIP is set)
        # and is gone from IP_GONE to IP_BACK. The gateway's neighbour entry
        # stays REACHABLE until the watchdog flushes it; after that it has an
        # address only while the gateway answers ARP (from uptime ARP_FROM on,
        # never when it is empty).
        "ip": '''up=$(cat "$UPTIME")
case "$*" in
*"neigh flush"*) echo NFLUSH >> "$MARK"; : > "$MARK.flushed";;
*neigh*) echo NSHOW >> "$MARK"
  if [ ! -e "$MARK.flushed" ] || { [ -n "$ARP_FROM" ] && [ "$up" -ge "$ARP_FROM" ]; }; then
    echo "192.168.1.1 dev br-lan lladdr gw-mac REACHABLE"
  else echo "192.168.1.1 dev br-lan  FAILED"; fi;;
*) [ -z "$NOIP" ] && [ "$up" -ge "${IP_FROM:-0}" ] &&
  { [ -z "$IP_GONE" ] || [ "$up" -lt "$IP_GONE" ] || [ "$up" -ge "$IP_BACK" ]; } &&
  echo "default via 192.168.1.1 dev br-lan";;
esac; exit 0''',
        # ping pops one outcome from PSEQ per call when that file is not empty;
        # otherwise it answers from uptime PING_FROM on (never when it is empty)
        "ping": '''echo PING >> "$MARK"
if [ -s "$PSEQ" ]; then o=$(head -n 1 "$PSEQ"); sed -i 1d "$PSEQ"; [ "$o" = ok ]; exit; fi
[ -n "$PING_FROM" ] && [ "$(cat "$UPTIME")" -ge "$PING_FROM" ]''',
        "pidof": 'test -n "$CALLS"',
        "asterisk": '''n=$(cat "$MARK.calls" 2>/dev/null || echo 0); echo $((n + 1)) > "$MARK.calls"
if [ "$n" -lt "$CALLS" ]; then echo "1 active calls"; else echo "0 active calls"; fi''',
        "sync": 'echo SYNC >> "$MARK"',
        "uci": 'echo "UCI $*" >> "$MARK"',
        "logger": 'echo "LOGGER $*" >> "$MARK"',
        "reboot": 'echo "REBOOT $*" >> "$MARK"; kill -TERM $PPID',
        "insmod": 'echo "INSMOD $*" >> "$MARK"',
        "start-stop-daemon": 'echo "SSD $*" | tr "\\n\\t" "  " >> "$MARK"; echo >> "$MARK"',
    }
    (temp / "bin").mkdir()
    for cmd, body in scripts.items():
        exe = temp / "bin" / cmd
        exe.write_text("#!/bin/sh\n" + body + "\n")
        exe.chmod(0o755)


def run_watchdog(temp, seq, persistent=True, calls="", call_wait=4, resolv="", fxs_up=True,
                 arp_from=0, ping_from="", ping_seq=(), ip_from=0, ip_gone=None, noip=False,
                 maxup="", module=True, cuts=False, beyond="",
                 trial_pid=None, trial_end="", outage=None, latch=True):
    log, state, rlog = temp / "markers", temp / "econet-ppe", temp / "recovery.log"
    (temp / "cuts").unlink(missing_ok=True)
    (temp / "trial.pid").unlink(missing_ok=True)
    for name, there in (("outage", outage), ("latch", "" if latch else None)):
        (temp / name).unlink(missing_ok=True)
        if there is not None:
            (temp / name).write_text(there)
    if trial_pid is not None:
        (temp / "trial.pid").write_text(f"{trial_pid}\n")
    if cuts:
        (temp / "cuts").write_text("2\n")
    for f in (log, rlog, Path(f"{log}.calls"), Path(f"{log}.flushed")):
        f.unlink(missing_ok=True)
    log.write_text("")
    state.write_text("on\n")
    (temp / "uptime").write_text("0\n")
    (temp / "resolv").write_text(resolv)
    (temp / "seq").write_text("".join(o + "\n" for o in seq))
    (temp / "pseq").write_text("".join(o + "\n" for o in ping_seq))
    (temp / "mounts").write_text(
        "/dev/ubi0_1 /overlay ubifs rw,noatime 0 0\n" if persistent else "tmpfs /overlay tmpfs rw 0 0\n")
    src = watchdog_src.replace("/proc/mounts", str(temp / "mounts"))
    src = src.replace("/proc/sysrq-trigger", str(temp / "sysrq"))
    # nc runs in a command substitution, so its parent is not the watchdog
    (temp / "wd").write_text(f'echo $$ > "{temp}/wdpid"\n' + shim(temp / "bin") + src)
    env = dict(os.environ, PATH=f"{temp}/bin:{os.environ['PATH']}", MARK=str(log),
               SEQ=str(temp / "seq"), CALLS=calls, PPE_STATE=str(state), PPE_LOG=str(rlog),
               PPE_GRACE="20", PPE_LIMIT="20", PPE_UPTIME=str(temp / "uptime"), UPTIME=str(temp / "uptime"), PPE_CALL_WAIT=str(call_wait),
               PPE_RESOLV=str(temp / "resolv"), PPE_FXS_DEV=str(temp / "fxsdev"),
               PPE_FXS_ATTEMPT=str(temp / "fxs-attempt"), PPE_OUTAGE_LIMIT="300",
               PPE_MODULE=str(temp / "module"), ARP_FROM=str(arp_from), PING_FROM=str(ping_from),
               PSEQ=str(temp / "pseq"), IP_FROM=str(ip_from), NOIP="1" if noip else "",
               IP_GONE=str(ip_gone[0]) if ip_gone else "", IP_BACK=str(ip_gone[1]) if ip_gone else "",
               MAXUP=str(maxup), PPE_CUTS=str(temp / "cuts"), PPE_CUTS_OK="50",
               PPE_OUTAGE=str(temp / "outage"), PPE_OUTAGE_OK="80", PPE_LATCH=str(temp / "latch"),
               PPE_BEYOND=beyond, WDPID=str(temp / "wdpid"),
               PPE_TRIAL_PID=str(temp / "trial.pid"), PPE_TRIAL_WAIT="400", TRIAL_END=str(trial_end))
    subprocess.run(["rm", "-rf", str(temp / "module")], check=True)
    if module:
        (temp / "module").mkdir()
    (temp / "fxs-attempt").write_text("")  # voice loaded the FXS stack < 60 s ago
    (temp / "fxsdev").unlink(missing_ok=True)
    if fxs_up:
        (temp / "fxsdev").write_text("")
    subprocess.run([*SH, str(temp / "wd")], env=env, timeout=10)
    if "REBOOT" in log.read_text():
        assert (temp / "fxs-attempt").exists() != fxs_up, "FXS marker handling"
    assert not (temp / "sysrq").exists(), "sysrq fallback ran although reboot -f was called"
    return log.read_text().splitlines(), state.read_text().strip(), \
        rlog.read_text() if rlog.exists() else "", int((temp / "uptime").read_text())


def watchdog_cases(temp):
    cases = [
        # name, nc outcomes, persistent, calls, call_wait, expect reboot, expect state, reason
        # (the gateway answers ARP in these, so every failed check looks like a wedge)
        ("healthy", OK * 8, True, "", 4, False, "on", None),
        ("never-up", FAIL * 2, True, "", 4, True, "off", "boot grace"),
        ("up-then-icmp-only", OK * 2 + FAIL * 2, True, "", 4, True, "off", "lost"),
        ("intermittent", (OK + FAIL) * 5 + OK, True, "", 4, False, "on", None),
        ("ram-overlay", FAIL * 2, False, "", 4, True, "on", None),
        ("call-ends", OK + FAIL * 2, True, "2", 4, True, "off", "lost"),
        ("call-stuck", OK + FAIL * 2, True, "999", 4, True, "off", "lost"),
        # the gateway refuses TCP, an upstream DNS server answers (router mode)
        ("dns-answers", (FAIL + OK) * 4, True, "", 4, False, "on", None),
        ("dns-and-gateway-dead", OK + FAIL * 4, True, "", 4, True, "off", "lost"),
        ("lost-fxs-not-loaded", OK + FAIL * 2, True, "", 4, True, "off", "lost"),
    ]
    resolv = "nameserver 127.0.0.1\nnameserver 192.0.2.53\n"
    for name, seq, persistent, calls, call_wait, reboot, want_state, reason in cases:
        events, state, rlog, _ = run_watchdog(temp, seq, persistent, calls, call_wait,
                                              resolv if name.startswith("dns") else "",
                                              fxs_up=name != "lost-fxs-not-loaded")
        rebooted = "REBOOT -f" in events
        assert rebooted == reboot, (name, events)
        assert ("END" in events) == (not reboot), (name, events)
        assert state == want_state, (name, state)
        if reason:
            assert reason in rlog, (name, rlog)
            assert events.index("SYNC") < events.index("REBOOT -f"), (name, events)
        # /etc/econet-ppe is the only switch: recovery leaves flow_offloading_hw alone
        assert not any(e.startswith("UCI") for e in events), (name, events)
        if name == "call-ends":
            tail = events[events.index("SYNC") + 1:]
            assert tail == ["SLEEP", "SLEEP", "SYNC", "REBOOT -f"], (name, tail)
        if name == "call-stuck":
            tail = events[events.index("SYNC") + 1:]
            assert tail == ["SLEEP"] * 4 + ["SYNC", "REBOOT -f"], (name, tail)
        print("watchdog", name, "pass")

    # name, nc outcomes, options, expect reboot, expect state, reason, uptime bounds at the end
    NEVER = ""
    WEDGE, LOST = "ok", "fail"  # ping outcomes, one per failed check (no ARP reply in these)
    for name, seq, opts, reboot, want_state, reason, up in [
        # no gateway and no DNS server: nothing to check, no clock runs
        ("no-target", [], dict(noip=True, maxup=400), False, "on", None, (400, 410)),
        # the gateway appears at 200 s, long after GRACE, then never answers TCP:
        # GRACE runs from the first check that had a target
        ("no-target-then-gateway-dead", FAIL * 2, dict(ip_from=200), True, "off", "boot grace", (220, 240)),
        # econet-eth did not load at all although the PPE was requested
        ("no-driver", [], dict(module=False, maxup=400), True, "off", "did not load", (20, 30)),
        # gateway gone at L2 (no ARP, no ping) for ~130 s, then back: an outage, not a wedge
        ("outage-then-back", OK + FAIL * 7 + OK * 2, dict(arp_from=NEVER), False, "on", None, (0, 300)),
        # gateway gone at L2 past OUTAGE_LIMIT (300 s here), after a restart
        # for the same reason (the first one: outage_cases)
        ("outage-past-limit", OK + FAIL * 20, dict(arp_from=NEVER, outage="x\n"), True, "off",
         "again after a restart", (300, 330)),
        # the gateway went away right after a good check; its old REACHABLE
        # entry is no evidence (the watchdog flushes it): an outage, not a wedge
        ("gone-entry-lingers", OK + FAIL * 8, dict(arp_from=NEVER), False, "on", None, (0, 300)),
        # no ARP reply, but the gateway answers ping and not TCP: a wedge, LIMIT applies
        ("icmp-up-tcp-down", OK + FAIL * 2, dict(arp_from=NEVER, ping_from=0), True, "off", "lost", (20, 60)),
        # an outage turns into the wedge signature at 100 s: LIMIT runs from then
        ("outage-then-wedge", OK + FAIL * 12, dict(arp_from=NEVER, ping_from=100), True, "off", "lost",
         (120, 160)),
        # ARP comes back at 100 s (the gateway blocks ping): LIMIT runs from then
        ("outage-then-arp", OK + FAIL * 12, dict(arp_from=100), True, "off", "lost", (120, 160)),
        # wedge and outage checks alternate: one outage check keeps the wedge
        # clock, so LIMIT still runs from the last good check
        ("flap-one-gap", OK + FAIL * 6, dict(arp_from=NEVER, ping_seq=[WEDGE, LOST] * 3), True, "off", "lost",
         (50, 70)),
        # two outage checks between wedge checks clear the wedge clock each
        # time; OUTAGE_LIMIT (300 s) still recovers
        ("flap-two-gaps", OK + FAIL * 25, dict(arp_from=NEVER, ping_seq=[WEDGE, LOST, LOST] * 9, outage="x\n"), True, "off",
         "gateway unreachable", (300, 330)),
        # good, then no target for a while (the route is gone from 10 to 100 s),
        # then a failing target: LIMIT (not GRACE) runs from the first failure
        ("ok-gone-then-dead", OK + FAIL * 4, dict(ip_gone=(10, 100), ping_from=0), True, "off", "lost",
         (120, 135)),
        # a refused connection is TCP that came back
        ("gateway-refuses", ["refused"] * 12, {}, False, "on", None, (110, 130)),
        # the gateway's firewall drops our TCP, a server beyond it answers
        ("gateway-drops-internet-ok", OK + (FAIL + OK) * 8, dict(beyond="192.0.2.1"), False, "on", None,
         (100, 200)),
        # the same from the first check on: GRACE does not end it either
        ("gateway-always-drops", (FAIL + OK) * 8, dict(beyond="192.0.2.1"), False, "on", None, (100, 200)),
        # nothing beyond the gateway answers either: still a wedge
        ("wedge-beyond-dead", OK + FAIL * 6, dict(beyond="192.0.2.1"), True, "off", "lost", (20, 60)),
        # an outage never asks beyond the gateway
        ("outage-asks-nobody", OK + FAIL * 7, dict(arp_from=NEVER, beyond="192.0.2.1"), False, "on", None,
         (0, 300)),
    ]:
        events, state, rlog, uptime = run_watchdog(temp, seq, **opts)
        rebooted = "REBOOT -f" in events
        assert rebooted == reboot, (name, events)
        assert ("END" in events) == (not reboot), (name, events)
        assert state == want_state, (name, state)
        assert up[0] <= uptime <= up[1], (name, uptime)
        if reason:
            assert reason in rlog, (name, rlog)
        if name == "no-target":
            assert sum("no gateway or DNS server" in e for e in events) == 1, (name, events)
        # the neighbour entry is flushed before the ping and the state read
        for i, e in enumerate(events):
            if e == "NSHOW":
                assert events[i - 2:i] == ["NFLUSH", "PING"], (name, events[i - 3:i + 1])
        if name == "gateway-drops-internet-ok":
            assert sum("the PPE is fine" in e for e in events) == 1, (name, events)
        if name == "outage-asks-nobody":
            assert "NC 192.0.2.1" not in events, (name, events)
        if name == "gone-entry-lingers":
            assert events.count("NFLUSH") == 8, (name, events)
        print("watchdog", name, "pass")

    # the power-cut count (05_wait_lan) is cleared once the PPE has passed
    # traffic for PPE_CUTS_OK (50 s here) of uptime, not before
    for name, seq, cleared in [("cuts-kept-early", OK * 3, False), ("cuts-cleared", OK * 8, True)]:
        events, state, _, _ = run_watchdog(temp, seq, cuts=True)
        assert state == "on" and "REBOOT -f" not in events, (name, events)
        assert (temp / "cuts").exists() != cleared, name
        print("watchdog", name, "pass")


def outage_cases(temp):
    """A gateway that stays away: one clean restart with the PPE on, then the PPE goes off."""
    GONE = dict(arp_from="")
    marker, latch = temp / "outage", temp / "latch"
    why = "gateway unreachable (no TCP, ARP or ping reply) for 300 s"
    #   name, nc outcomes, options, restart (clean, forced or None), state after, marker after
    for name, seq, opts, restart, want_state, want_mark in [
        ("outage-first", OK + FAIL * 20, GONE, "clean", "on", True),
        # never reachable since the start: the same
        ("outage-first-from-boot", FAIL * 20, GONE, "clean", "on", True),
        ("outage-first-flapping", OK + FAIL * 25, dict(arp_from="", ping_seq=["ok", "fail", "fail"] * 9),
         "clean", "on", True),
        # the boot after it: still away -> off, and no third restart (the PPE is off then)
        ("outage-again-from-boot", FAIL * 20, dict(GONE, outage="x\n"), "forced", "off", False),
        ("outage-again-later", OK * 3 + FAIL * 20, dict(GONE, outage="x\n"), "forced", "off", False),
        # good past OUTAGE_OK (80 s here): the marker goes, the next outage is a first one
        ("outage-marker-kept-early", OK * 5, dict(outage="x\n"), None, "on", True),
        ("outage-marker-cleared", OK * 11, dict(outage="x\n"), None, "on", False),
        ("outage-after-good-spell", OK * 11 + FAIL * 20, dict(GONE, outage="x\n"), "clean", "on", True),
        # a wedge turns the PPE off at once, with or without the marker
        ("wedge-no-marker", OK + FAIL * 2, {}, "forced", "off", False),
        ("wedge-with-marker", OK + FAIL * 2, dict(outage="x\n"), "forced", "off", False),
        # the marker can't be saved: not a clean restart, which could loop. The
        # off switch can't be saved either; the latch turns the PPE off
        ("outage-ram-overlay", OK + FAIL * 20, dict(GONE, persistent=False), "forced", "on", False),
        # the restart waits for a call
        ("outage-call-ends", OK + FAIL * 20, dict(GONE, calls="2"), "clean", "on", True),
    ]:
        events, state, rlog, _ = run_watchdog(temp, seq, **opts)
        reboots = [e.strip() for e in events if e.startswith("REBOOT")]
        assert reboots == {"clean": ["REBOOT"], "forced": ["REBOOT -f"], None: []}[restart], (name, events)
        assert state == want_state, (name, state)
        assert marker.exists() == want_mark, name
        # the preinit latch: gone only before a clean restart, or the next
        # boot would take it for a crash
        assert latch.exists() == (restart != "clean"), name
        # the recovery log has only what turned the PPE off
        assert bool(rlog) == (state == "off"), (name, rlog)
        ssd = [e for e in events if e.startswith("SSD")]
        if restart == "clean":
            assert marker.read_text() == why + "\n", (name, marker.read_text())
            assert any("restarting with the PPE still on" in e for e in events), (name, events)
            # the forced restart is armed first, outside the service's cgroup
            assert len(ssd) == 1 and " -m -p /" in ssd[0] and "cgroup.procs" in ssd[0] and "sleep 120" in ssd[0] and "reboot -f" in ssd[0], (name, ssd)
            assert events.index(ssd[0]) < events.index("REBOOT "), (name, events)
            assert events.index("SYNC") < events.index("REBOOT "), (name, events)
        else:
            assert not ssd, (name, ssd)
        if name.startswith("outage-again"):
            assert rlog == f"watchdog: PPE disabled: {why}, again after a restart with the PPE on\n", (name, rlog)
        if name == "outage-call-ends":
            i = next(k for k, e in enumerate(events) if "still on" in e)
            assert events[i + 1:i + 3] == ["SLEEP", "SLEEP"], (name, events[i:])
        if opts.get("outage"):
            assert any("restarted with the PPE on after: x" in e for e in events), (name, events)
        print("watchdog", name, "pass")

    # what the forced restart runs is a valid script, with the number in place
    out = watchdog_src.split("-x /bin/sh -- -c \"", 1)[1].split('" 2>/dev/null', 1)[0]
    out = out.replace("\\$", "$").replace("$STOP_WAIT", "120")
    subprocess.run([*SH, "-n", "-c", out], check=True)
    print("watchdog forced-restart-script pass")


def trial_cases(temp):
    """A board whose early restarts go back to stock: the recovery saves the off switch at once
    and reboots only when the start trial is over."""
    dead = subprocess.Popen(["true"])
    dead.wait()
    for name, opts, up in [
        ("trial-ends", dict(trial_pid=os.getpid(), trial_end=200), (200, 215)),
        ("trial-stuck", dict(trial_pid=os.getpid()), (420, 450)),
        ("trial-gone", dict(trial_pid=dead.pid), (20, 40)),
        ("trial-ended-before", {}, (20, 40)),
    ]:
        events, state, rlog, uptime = run_watchdog(temp, FAIL * 2, **opts)
        assert "REBOOT -f" in events and state == "off" and "boot grace" in rlog, (name, events)
        assert events.index("SYNC") < events.index("REBOOT -f"), (name, events)
        assert up[0] <= uptime <= up[1], (name, uptime)
        print("watchdog", name, "pass")


def initd_cases(temp):
    for name, param, module, rom, latch, persistent, want_start, want_latch in [
        ("initd-ppe-loaded", "Y", True, "on", True, True, True, True),
        ("initd-ppe-loaded-rearm", "Y", True, "on", False, True, True, True),
        ("initd-ppe-loaded-ram-overlay", "Y", True, "on", False, False, True, False),
        ("initd-driver-without-ppe", "N", True, "on", False, True, False, False),
        ("initd-driver-missing-rom-on", None, False, "on", False, True, True, False),
        ("initd-driver-missing-off", None, False, "off", False, True, False, False),
    ]:
        etc, mod, log = temp / "ietc", temp / "imod", temp / "markers"
        for d in (etc, mod):
            subprocess.run(["rm", "-rf", str(d)], check=True)
        etc.mkdir()
        if module:
            (mod / "parameters").mkdir(parents=True)
            (mod / "parameters/en75_ppe").write_text(param + "\n")
        (etc / "econet-ppe").write_text(rom + "\n")
        if latch:
            (etc / "econet-ppe.running").write_text("")
        (temp / "mounts").write_text(
            "/dev/ubi0_1 /overlay ubifs rw,noatime 0 0\n" if persistent else "tmpfs /overlay tmpfs rw 0 0\n")
        log.write_text("")
        src = initd_src
        for a, b in (("/sys/module/econet_eth", str(mod)), ("/etc/econet-ppe", f"{etc}/econet-ppe"),
                     ("/proc/mounts", str(temp / "mounts"))):
            assert a in src, a
            src = src.replace(a, b)
        script = ('procd_open_instance() { echo START >> "$MARK"; }\n'
                  'procd_set_param() { :; }\nprocd_close_instance() { :; }\n'
                  'stop() { echo STOP >> "$MARK"; }\n' + src + "\nstart_service\n")
        env = dict(os.environ, PATH=f"{temp}/bin:{os.environ['PATH']}", MARK=str(log))
        subprocess.run(["sh", "-c", script], env=env, check=True)
        assert ("START" in log.read_text()) == want_start, (name, log.read_text())
        assert (etc / "econet-ppe.running").exists() == want_latch, name
        print("initd", name, "pass")

    # only a shutdown clears the latch; a plain stop or restart leaves it set
    etc = temp / "ietc"
    for action, want in (("stop_service", True), ("shutdown", False)):
        (etc / "econet-ppe.running").write_text("")
        (etc / "econet-ppe.outage").write_text("x\n")
        (temp / "markers").write_text("")
        src = initd_src.replace("/etc/econet-ppe", f"{etc}/econet-ppe")
        subprocess.run(["sh", "-c", 'stop() { echo STOP >> "$MARK"; }\n' + src + f"\n{action}\n"],
                       env=dict(os.environ, PATH=f"{temp}/bin:{os.environ['PATH']}",
                                MARK=str(temp / "markers")), check=True)
        assert (etc / "econet-ppe.running").exists() == want, action
        assert (etc / "econet-ppe.outage").exists(), action
        if action == "shutdown":
            assert "STOP" in (temp / "markers").read_text(), action
        print("initd", action, "latch" if want else "no latch", "pass")


def names_agree():
    """The PPE switch, latch, log and sysfs flag are literals in several files; they must agree."""
    files = {
        "05_wait_lan": loader_src,
        "81_g2425g_ppe_latch": rearm_src,
        "init.d": initd_src,
        "usr/sbin": watchdog_src,
        "96-g2425g-ppe": (root / "etc/uci-defaults/96-g2425g-ppe").read_text(),
    }
    names = {
        # name: files that must spell it exactly so
        "econet-ppe.running": ("05_wait_lan", "81_g2425g_ppe_latch", "init.d", "usr/sbin"),
        "econet-ppe.outage": ("05_wait_lan", "init.d", "usr/sbin"),
        "econet-ppe-recovery.log": ("05_wait_lan", "usr/sbin"),
        "econet-ppe.cuts": ("05_wait_lan", "init.d", "usr/sbin"),
        "/etc/econet-ppe": ("05_wait_lan", "81_g2425g_ppe_latch", "init.d", "usr/sbin", "96-g2425g-ppe"),
        "/sys/module/econet_eth/parameters/en75_ppe":
            ("81_g2425g_ppe_latch", "init.d", "96-g2425g-ppe"),
    }
    for name, where in names.items():
        for f in where:
            assert name in files[f], (name, f)
    # 05_wait_lan reads the switch on the mounted volume, not through /etc
    assert "$up/econet-ppe\"" in loader_src and "$up/econet-ppe.running\"" in loader_src
    # any other spelling of the names is drift
    for f, src in files.items():
        for m in re.findall(r"econet[-_]ppe[\w.-]*", src):
            assert m in ("econet-ppe", "econet-ppe.running", "econet-ppe-recovery.log", "econet-ppe.new",
                         "econet-ppe.cuts", "econet-ppe.outage"), (f, m)
        for m in re.findall(r"/sys/module/econet_eth[\w/]*", src):
            assert m in ("/sys/module/econet_eth", "/sys/module/econet_eth/parameters/en75_ppe"), (f, m)
    keep = [line for line in (root / "lib/upgrade/keep.d/g2425g-ppe").read_text().splitlines()
            if line and not line.startswith("#")]
    # the latch is deliberately not kept across a sysupgrade (81_g2425g_ppe_latch sets it again)
    assert keep == ["/etc/econet-ppe", "/etc/econet-ppe-recovery.log"], keep
    print("names agree pass")


def preinit_stubs(temp):
    scripts = {
        # the 300 s insmod timer takes 0.5 s here
        "sleep": 'case "$1" in 300) exec /bin/sleep 0.5;; *) echo SLEEP >> "$MARK";; esac',
        "insmod": 'echo "INSMOD $*" >> "$MARK"; [ "$HANG" != 1 ] || /bin/sleep 1.5',
        "reboot": 'echo "REBOOT $*" >> "$MARK"',
        "sync": ':',
        # PPE_MNT is the volume's content; mount only records what was asked
        "mount": '''case "$*" in
*remount,rw*) echo "MOUNT rw" >> "$MARK"; [ "$RO" != 1 ];;
*"-t pstore"*) echo "MOUNT pstore" >> "$MARK"; [ "$NOPSTORE" != 1 ];;
*) echo "MOUNT $*" >> "$MARK"; [ "$NOMOUNT" != 1 ];;
esac''',
        "umount": 'echo UMOUNT >> "$MARK"',
        "rmdir": ':',
    }
    (temp / "pbin").mkdir()
    for cmd, body in scripts.items():
        exe = temp / "pbin" / cmd
        exe.write_text("#!/bin/sh\n" + body + "\n")
        exe.chmod(0o755)


def run_preinit(temp, mode="on", latch=False, tgz=None, rom="on", nomount=False, ro=False,
                failsafe=False, hang=False, lan1=True, hostkey=False, tgzkey=None,
                pstore="warm", cuts=None, outage=False):
    # pstore: "warm" (a record of the previous boot), "cold" (empty: power cut), "none" (no pstore)
    vol, tmp, log, ps = temp / "vol", temp / "tmp", temp / "markers", temp / "pstore"
    for d in (vol, tmp, ps):
        subprocess.run(["rm", "-rf", str(d)], check=True)
        d.mkdir()
    up = vol / "upper/etc"
    if mode is not None or latch or hostkey or outage or cuts is not None:
        up.mkdir(parents=True)
    if hostkey:
        (up / "dropbear").mkdir()
        (up / "dropbear/dropbear_ed25519_host_key").write_text("hostkey\n")
    if mode is not None:
        (up / "econet-ppe").write_text(mode + "\n")
    if latch:
        (up / "econet-ppe.running").write_text("")
    if cuts is not None:
        (up / "econet-ppe.cuts").write_text(cuts + "\n")
    if outage:
        (up / "econet-ppe.outage").write_text("x\n")
    if pstore == "warm":
        (ps / "console-ramoops-0").write_text("previous boot\n")
    if tgz is not None:
        with tarfile.open(vol / "sysupgrade.tgz", "w:gz") as t:
            files = {"./etc/config/system": b"x\n"}
            if tgz != "absent":
                files["./etc/econet-ppe"] = (tgz + "\n").encode()
            if tgzkey is not None:
                files["./etc/dropbear/dropbear_ed25519_host_key"] = tgzkey.encode()
            for name, data in files.items():
                info = tarfile.TarInfo(name); info.size = len(data)
                t.addfile(info, io.BytesIO(data))
    (temp / "rom-ppe").write_text(rom + "\n")
    (temp / "cmdline").write_text("console=ttyS0" + (" failsafe=true" if failsafe else "") + "\n")
    (temp / "lan1").unlink(missing_ok=True)
    if lan1:
        (temp / "lan1").write_text("")
    (temp / "kmsg").write_text("")
    log.write_text("")
    src = loader_src
    for a, b in (("cat /etc/econet-ppe", f"cat {temp}/rom-ppe"), ("/tmp/g2425g", f"{tmp}/g2425g"),
                 ("/tmp/early_ssh", f"{tmp}/early_ssh"),
                 ("/proc/cmdline", str(temp / "cmdline")), ("/dev/kmsg", str(temp / "kmsg")),
                 ("/sys/class/net/lan1", str(temp / "lan1"))):
        assert a in src, a
        src = src.replace(a, b)
    script = f'{shim(temp / "pbin")}boot_hook_add() {{ :; }}\n{src}\ng2425g_eth_load\nwait\n'
    env = dict(os.environ, PATH=f"{temp}/pbin:{os.environ['PATH']}", MARK=str(log),
               PPE_MNT=str(vol), PPE_VOL="/dev/ubi0_1", HANG="1" if hang else "",
               PPE_PSTORE=str(ps), NOPSTORE="1" if pstore == "none" else "",
               NOMOUNT="1" if nomount else "", RO="1" if ro else "")
    subprocess.run([*SH, "-c", script], env=env, check=True, timeout=10)
    read = lambda f: f.read_text().strip() if f.exists() else None
    copy = tmp / "early_ssh_ed25519_host_key"
    want = "hostkey" if hostkey else (tgzkey.strip() or None) if tgzkey is not None and tgz else None
    if want and not (failsafe or nomount):
        assert read(copy) == want and (copy.stat().st_mode & 0o777) == 0o400, "host key copy"
        if hostkey:
            assert read(up / "dropbear/dropbear_ed25519_host_key") == "hostkey", "host key on the volume"
    else:
        assert not copy.exists(), "host key copied without a readable volume key"
    if not hostkey:
        assert not (up / "dropbear").exists(), "preinit wrote to the volume"
    return (log.read_text().splitlines(), read(up / "econet-ppe"),
            (up / "econet-ppe.running").exists(), (up / "econet-ppe-recovery.log").exists(),
            (temp / "kmsg").read_text())


def preinit_cases(temp):
    preinit_stubs(temp)
    # name, options, insmod argument, saved state after, latch, recovery log, reboot
    for name, opts, arg, want_state, want_latch, want_log, reboot in [
        ("on", {}, "1", "on", True, False, False),
        ("on-after-unclean", dict(latch=True), "0", "off", False, True, False),
        ("off", dict(mode="off"), "0", "off", False, False, False),
        ("off-with-latch", dict(mode="off", latch=True), "0", "off", False, False, False),
        ("invalid", dict(mode="maybe"), "0", "maybe", False, False, False),
        ("mount-fails", dict(nomount=True), "0", "on", False, False, False),
        ("read-only", dict(ro=True), "0", "on", False, False, False),
        ("read-only-unclean", dict(ro=True, latch=True), "0", "on", True, False, False),
        ("upgrade-saved-off", dict(mode=None, tgz="off"), "0", None, False, False, False),
        ("upgrade-saved-on", dict(mode=None, tgz="on", rom="off"), "1", None, True, False, False),
        ("upgrade-not-saved", dict(mode=None, tgz="absent"), "1", None, True, False, False),
        ("fresh-volume-rom-on", dict(mode=None), "1", None, True, False, False),
        ("fresh-volume-rom-off", dict(mode=None, rom="off"), "0", None, False, False, False),
        ("failsafe-cmdline", dict(failsafe=True), "0", "on", False, False, False),
        ("insmod-hangs", dict(hang=True), "1", "on", True, False, True),
        ("no-lan1", dict(lan1=False), "1", "on", True, False, False),
        # the early SSH host key is copied to tmpfs, the PPE decision is unchanged
        ("hostkey-copied", dict(hostkey=True), "1", "on", True, False, False),
        ("hostkey-ppe-off", dict(mode="off", hostkey=True), "0", "off", False, False, False),
        ("hostkey-mount-fails", dict(nomount=True, hostkey=True), "0", "on", False, False, False),
        ("hostkey-failsafe", dict(failsafe=True, hostkey=True), "0", "on", False, False, False),
        # first boot after a sysupgrade: the key is only in sysupgrade.tgz
        ("hostkey-from-tgz", dict(mode=None, tgz="on", tgzkey="tgzkey\n"), "1", None, True, False, False),
        ("hostkey-from-tgz-ppe-off", dict(mode=None, tgz="off", tgzkey="tgzkey\n"), "0", None, False, False, False),
        ("hostkey-tgz-empty", dict(mode=None, tgz="on", tgzkey=""), "1", None, True, False, False),
        ("hostkey-tgz-without-key", dict(mode=None, tgz="on"), "1", None, True, False, False),
        ("hostkey-upper-wins", dict(tgz="on", tgzkey="tgzkey\n", hostkey=True), "1", "on", True, False, False),
        ("hostkey-tgz-mount-fails", dict(mode=None, tgz="on", tgzkey="tgzkey\n", nomount=True), "0", None, False, False, False),
        # unclean end without a pstore record: the router lost power, the PPE stays on
        ("power-cut", dict(latch=True, pstore="cold"), "1", "on", True, False, False),
        ("power-cut-second", dict(latch=True, pstore="cold", cuts="1"), "1", "on", True, False, False),
        ("power-cut-bad-count", dict(latch=True, pstore="cold", cuts="x"), "1", "on", True, False, False),
        ("power-cut-third", dict(latch=True, pstore="cold", cuts="2"), "0", "off", False, True, False),
        ("power-cut-read-only", dict(latch=True, pstore="cold", ro=True), "0", "on", True, False, False),
        ("pstore-unreadable", dict(latch=True, pstore="none"), "0", "off", False, True, False),
        ("warm-clears-count", dict(latch=True, cuts="1"), "0", "off", False, True, False),
        # the watchdog's clean restart for an outage: no latch, PPE on, the marker stays
        ("outage-restart", dict(outage=True), "1", "on", True, False, False),
        ("outage-restart-power-cut", dict(outage=True, latch=True, pstore="cold"), "1", "on", True, False, False),
        # a crash after it turns the PPE off and takes the marker along
        ("outage-then-crash", dict(outage=True, latch=True), "0", "off", False, True, False),
        ("outage-off-with-latch", dict(outage=True, mode="off", latch=True), "0", "off", False, False, False),
        # pstore is only looked at when the latch is set
        ("on-ignores-pstore", dict(pstore="none"), "1", "on", True, False, False),
    ]:
        events, state, latch, rlog, kmsg = run_preinit(temp, **opts)
        insmods = [e for e in events if e.startswith("INSMOD")]
        assert insmods == [f"INSMOD econet-eth en75_ppe={arg}"], (name, events)
        assert state == want_state, (name, state)
        assert latch == want_latch, (name, latch)
        assert rlog == want_log, (name, rlog)
        assert ("REBOOT -f" in events) == reboot, (name, events)
        mounted = any(e.startswith("MOUNT -t ubifs -o ro /dev/ubi0_1") for e in events)
        assert mounted == (not opts.get("failsafe")), (name, events)
        if mounted and not opts.get("nomount"):
            assert "UMOUNT" in events and events.index("UMOUNT") < events.index(insmods[0]), (name, events)
        if name == "no-lan1":
            assert events.count("SLEEP") == 10 and "lan1 did not appear" in kmsg, (name, events, kmsg)
        if name in ("mount-fails", "read-only"):
            assert "PPE off for this boot" in kmsg, (name, kmsg)
        cutf = temp / "vol/upper/etc/econet-ppe.cuts"
        want_cuts = {"power-cut": "1", "power-cut-second": "2", "power-cut-bad-count": "1",
                     "outage-restart-power-cut": "1"}.get(name)
        assert (cutf.read_text().strip() if cutf.exists() else None) == want_cuts, (name, want_cuts)
        assert (temp / "vol/upper/etc/econet-ppe.outage").exists() == name.startswith("outage-restart"), name
        looked = "MOUNT pstore" in events
        assert looked == bool(opts.get("latch") and opts.get("mode", "on") == "on"
                              and not opts.get("nomount") and not opts.get("failsafe")), (name, events)
        if looked:
            assert events.index("MOUNT pstore") < events.index(insmods[0]), (name, events)
        if name in ("power-cut", "power-cut-second", "power-cut-bad-count", "outage-restart-power-cut"):
            assert "lost power" in kmsg and "stays on" in kmsg, (name, kmsg)
        rl = temp / "vol/upper/etc/econet-ppe-recovery.log"
        if name == "power-cut-third":
            assert "lost power 3 times" in rl.read_text(), (name, rl.read_text())
        if name in ("on-after-unclean", "warm-clears-count"):
            assert "hang, crash or forced reboot" in rl.read_text(), (name, rl.read_text())
        if name == "pstore-unreadable":
            assert "did not shut down cleanly" in rl.read_text(), (name, rl.read_text())
        print("preinit", name, "pass")


def rearm_cases(temp):
    for name, param, persistent, latch, want in [
        ("rearm-after-pending-wipe", "Y", True, False, True),
        ("rearm-ppe-off", "N", True, False, False),
        ("rearm-ram-overlay", "Y", False, False, False),
        ("rearm-already-set", "Y", True, True, True),
    ]:
        etc = temp / "retc"
        subprocess.run(["rm", "-rf", str(etc)], check=True); etc.mkdir()
        if latch:
            (etc / "econet-ppe.running").write_text("")
        (temp / "param").write_text(param + "\n")
        (temp / "mounts").write_text(
            "/dev/ubi0_1 /overlay ubifs rw,noatime 0 0\n" if persistent else "tmpfs /overlay tmpfs rw 0 0\n")
        src = rearm_src
        for a, b in (("/sys/module/econet_eth/parameters/en75_ppe", str(temp / "param")),
                     ("/etc/", f"{etc}/"), ("/proc/mounts", str(temp / "mounts"))):
            assert a in src, a
            src = src.replace(a, b)
        subprocess.run([*SH, "-c", f"boot_hook_add() {{ :; }}\n{src}\nppe_rearm_latch"],
                       env=dict(os.environ, PATH=f"{temp}/pbin:{os.environ['PATH']}"), check=True)
        assert (etc / "econet-ppe.running").exists() == want, name
        print("preinit", name, "pass")


def volume_lookup(temp):
    sysubi = temp / "sysubi"
    for vid, name in ((0, "rootfs"), (2, "rootfs_data"), (127, "provisioning")):
        (sysubi / f"ubi0_{vid}").mkdir(parents=True)
        (sysubi / f"ubi0_{vid}" / "name").write_text(name + "\n")
    out = subprocess.run([*SH, "-c", f"boot_hook_add() {{ :; }}\n{loader_src}\ng2425g_data_vol"],
                         env=dict(os.environ, PPE_SYSUBI=str(sysubi)), capture_output=True,
                         text=True, check=True).stdout.strip()
    assert out == "/dev/ubi0_2", out
    print("preinit volume-lookup-by-name pass")


with tempfile.TemporaryDirectory() as directory:
    temp = Path(directory)
    stubs(temp)
    watchdog_cases(temp)
    outage_cases(temp)
    trial_cases(temp)
    initd_cases(temp)
    preinit_cases(temp)
    rearm_cases(temp)
    volume_lookup(temp)
names_agree()
