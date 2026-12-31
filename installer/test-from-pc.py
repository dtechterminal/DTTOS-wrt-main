#!/usr/bin/env python3
"""How the PC helpers end when the installer on the box ends.

  test-from-pc.py HELPER CASE [LIMIT]   (HELPER: install-from-pc.ps1 or .sh)

CASE: refuse    install.sh stops with an error
      download  the box cannot get install.sh from the PC
      ok        install.sh succeeds and the box restarts

Runs in its own network namespace (unshare -rn), with loopback standing in
for the LAN, so it never reaches a real router. The .ps1 needs pwsh and talks
to a fake stock telnet login; the .sh gets a stand-in for ssh. Exit status 0:
the helper stopped by itself within LIMIT seconds and said the right thing.
"""
import hashlib, http.server, os, pty, re, select, shutil, socket, subprocess, sys, tempfile, threading, time

BOX, OWRT = "192.168.1.1", "192.168.1.254"
REASON = "ERROR: this flash layout is not supported yet."
FILES = ["install.sh", "slotcompose", "slotwrite", "bootflag", "factory.bin", "factory_415m.bin"]
SAYS = {
    "refuse": [REASON, "the installer on the box stopped"],
    "download": ["could not get the installer from this PC"],
    "ok": ["installer ran"],
}


def ip(*a):
    subprocess.run(["ip", *a], check=True)


def serve(addr, port, fn):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((addr, port))
    s.listen(8)

    def loop():
        while True:
            c, _ = s.accept()
            threading.Thread(target=fn, args=(c,), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()


def line(c):
    b = b""
    while not b.endswith(b"\n"):
        d = c.recv(1)
        if not d:
            return None
        b += d
    return b.decode().strip()


def main(helper, case, limit=60):
    ps1 = helper.endswith(".ps1")
    t = tempfile.mkdtemp(prefix="from-pc-test.")
    box, bundle, pc = (os.path.join(t, d) for d in ("box", "bundle", "bin"))
    for d in (box, bundle, pc):
        os.mkdir(d)
    env = {"PATH": pc + ":" + os.environ["PATH"], "HOME": t, "TMPDIR": t, "TERM": "xterm",
           "DOTNET_SYSTEM_GLOBALIZATION_INVARIANT": "1", "POWERSHELL_TELEMETRY_OPTOUT": "1",
           "POWERSHELL_UPDATECHECK": "Off",
           "G2425G_BOX": BOX, "G2425G_SSH": "root", "BOXDIR": box}
    # the installer on the "box"
    end = {"refuse": f"echo '{REASON}' >&2; exit 1", "download": "exit 0",
           "ok": "echo 'installer ran'; (sleep 1; touch $BOXDIR/restart) & exit 0"}[case]
    for f in FILES:
        with open(os.path.join(bundle, f), "w") as o:
            o.write(f"#!/bin/sh\n{end}\n" if f == "install.sh" else f * (300000 if f.startswith("factory") else 1))
    if case == "download":      # a firewall on the PC
        for n in ("curl", "wget"):
            with open(os.path.join(box, n), "w") as o:
                o.write("#!/bin/sh\nexit 7\n")
            os.chmod(o.name, 0o755)
    boxenv = dict(env, PATH=box + ":" + env["PATH"])

    def boxrun(cmd, **k):
        return subprocess.run(["sh", "-c", cmd.replace("/tmp", box)], env=boxenv, cwd=box, **k)

    # the helper, pinned to these files the way ci/stamp.py does it
    with open(helper) as f:
        s = f.read()
    pins = {"RELEASE": "vTEST", "BASE_URL": "http://127.0.0.1:8099", "FACTORY": "factory.bin", "FACTORY_415M": "factory_415m.bin"}
    for f in FILES:
        with open(os.path.join(bundle, f), "rb") as i:
            pins["SHA256_" + f.split(".")[0]] = hashlib.sha256(i.read()).hexdigest()
    for k, v in pins.items():
        s = s.replace(f"@{k}@", v)
    script = os.path.join(t, os.path.basename(helper))
    with open(script, "w") as f:
        f.write(s)

    ip("link", "set", "lo", "up")
    for a in (BOX, OWRT):
        ip("addr", "add", a + "/32", "dev", "lo")
    ip("addr", "add", "192.168.1.10/32", "dev", "lo")
    env["G2425G_IP"] = "192.168.1.10"
    # a stand-in for GitHub's release download URL
    gh = http.server.ThreadingHTTPServer(("127.0.0.1", 8099), type("H", (http.server.SimpleHTTPRequestHandler,), {
        "log_message": lambda *a: None,
        "__init__": lambda self, *a: http.server.SimpleHTTPRequestHandler.__init__(self, *a, directory=bundle)}))
    threading.Thread(target=gh.serve_forever, daemon=True).start()

    def telnet(c):
        c.sendall(b"\r\nAONT login: ")
        if line(c) is None:
            return c.close()
        c.sendall(b"root\r\nPassword: ")
        line(c)
        c.sendall(b"\r\n[root@AONT: /root]# ")
        cmd = line(c)
        if cmd is None:
            return c.close()
        c.sendall(cmd.encode() + b"\r\n")     # the shell echoes what is typed
        r = boxrun(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        c.sendall(r.stdout.replace(b"\n", b"\r\n"))
        if not re.search(r"\bexit \$r$", cmd):  # still logged in: a prompt, no close
            c.sendall(b"[root@AONT: /root]# ")
            line(c)
        c.close()

    def restart():
        while not os.path.exists(os.path.join(box, "restart")):
            time.sleep(0.2)
        ip("addr", "del", BOX + "/32", "dev", "lo")
    threading.Thread(target=restart, daemon=True).start()
    serve(OWRT, 443, lambda c: c.close())

    if ps1:
        serve(BOX, 23, telnet)
        cmd = [shutil.which("pwsh"), "-NoProfile", "-File", script]
        answers = [(b"Install now?", b"y\r"), (b"Password for root", b"x\r"), (b"Press Enter to close", b"\r")]
    else:
        with open(os.path.join(pc, "ssh"), "w") as o:   # ssh -Q kex; ssh OPTIONS USER@BOX COMMAND
            o.write('#!/bin/sh\n[ "$1" = -Q ] && { echo diffie-hellman-group1-sha1; exit 0; }\n'
                    'for c; do :; done\ncd "$BOXDIR"\nPATH=$BOXDIR:$PATH exec sh -c '
                    '"$(printf %s "$c" | sed "s|/tmp|$BOXDIR|g")"\n')
        os.chmod(o.name, 0o755)
        cmd = ["sh", script, "--box", BOX, "--ip", "192.168.1.10", "--ssh", "root"]
        answers = [(b"press Enter to stop serving", b"\n")]

    with open(os.path.join(pc, "xdg-open"), "w") as o:      # never open a real browser
        o.write("#!/bin/sh\nexit 0\n")
    os.chmod(o.name, 0o755)

    pid, fd = pty.fork()
    if pid == 0:
        os.execvpe(cmd[0], cmd, env)
    out, seen, t0, ended = b"", 0, time.time(), False
    while time.time() - t0 < limit:
        if select.select([fd], [], [], 0.2)[0]:
            try:
                d = os.read(fd, 4096)
            except OSError:
                d = b""
            if not d:
                ended = True
                break
            out += d
            if b"\x1b[6n" in d:         # the console asks where the cursor is
                os.write(fd, b"\x1b[1;1R")
        for q, a in answers:
            i = out.find(q, seen)
            if i >= 0:
                seen = i + len(q)
                time.sleep(0.3)
                os.write(fd, a)
                break
    if not ended:
        os.kill(pid, 9)
    os.waitpid(pid, 0)
    text = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", out.decode(errors="replace"))
    print(text)
    print(f"--- {'ended' if ended else 'STILL RUNNING'} after {time.time() - t0:.0f} s")
    shutil.rmtree(t, ignore_errors=True)
    flat = re.sub(r"\s+", " ", text)
    return 0 if ended and all(w in flat for w in SAYS[case]) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2], *map(int, sys.argv[3:4])))
