"""The stand-ins of router.py, called as programs: UBI, mount and a few more.

Each counts as two steps for a power cut: half done, and done. kernelwrite and
bootflag are the real ones, which count their own erases and page writes.
"""
import os, pathlib, re, shutil, signal, subprocess, sys

UBI = 7 << 20
MTD = dict(linux=2, image1=4, log=7, ubi=15, other=17)


def tool(host, t, name, a):
    """host: the built flash tools, t: the router's directory"""
    step = t / "steps"
    cut = int((t / "cut").read_text() or 0) if (t / "cut").exists() else 0

    def steps():
        return len(step.read_bytes()) if step.exists() else 0

    def half():
        with step.open("ab") as f:
            f.write(b".")
        if steps() == cut:
            die()

    def die():
        (t / "was-cut").write_text(name)
        os.killpg(0, signal.SIGKILL)

    sysubi = t / "sys/ubi"

    def slot_of(mtd):
        run = (t / "running").read_text()
        return {MTD["ubi"]: run, MTD["other"]: "B" if run == "A" else "A", MTD["log"]: "log"}.get(mtd)

    def scan():
        """/sys/class/ubi and /dev from the volumes of the attached partitions"""
        for d in sysubi.glob("ubi*_*"):
            shutil.rmtree(d)
        for d in (t / "dev").glob("ubi*"):
            d.unlink()
        for d in sysubi.glob("ubi*"):
            store = t / "ubi" / slot_of(int((d / "mtd_num").read_text()))
            (t / "dev" / d.name).write_text("")
            vols = sorted(store.iterdir())
            (d / "volumes_count").write_text(f"{len(vols)}\n")
            for v in vols:
                i, n = v.name.split("-", 1)
                p = sysubi / f"{d.name}_{i}"
                p.mkdir()
                (p / "name").write_text(n + "\n")
                (t / "dev" / p.name).symlink_to(v)

    def dev(path):
        return sysubi / pathlib.Path(path).name

    if name in ("kernelwrite", "bootflag"):
        cmd = [f"{host}/{name}", *a, "--proc-mtd", str(t / "proc_mtd"), "--dev-dir", str(t / "dev")]
        if name == "kernelwrite":
            cmd += ["--sys-mtd", str(t / "sys/mtd")]
            if (t / "bad-block").exists() and (t / "bad-block").read_text() in a:
                cmd += ["--fake-bad-block", "0x40000"]
            if "--write" in a and (t / "fail-first").exists():
                (t / "fail-first").unlink()
                print("THE FIRST PAGE OF SLOT A IS MISSING.", file=sys.stderr)
                return 4
        before = steps()
        if "--write" in a:
            left = max(0, cut - steps())
            cmd += ["--test-cut", str(left if cut and left else 10 ** 9)]
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        n = re.search(r"^flash operations: (\d+)\n", r.stdout, re.M)
        sys.stdout.write(r.stdout.replace(n[0], "") if n else r.stdout)
        if r.returncode == 99:
            die()
        if n:
            with step.open("ab") as f:
                f.write(b"." * (2 * int(n[1])))
            if name == "kernelwrite":
                (t / "kernel-steps").write_text(f"{before} {steps()}")
        return r.returncode
    if name == "dxs-extract":
        good = b"the phone port's files"
        src = pathlib.Path(a[a.index("-s") + 1]) if "-s" in a else None
        out = pathlib.Path(a[a.index("-o") + 1]) if "-o" in a else t / "r/lib/firmware/airoha-voice"
        if src:
            ok = (src / "DXS").exists() and (src / "DXS").read_bytes() == good
        else:
            ok = not (t / "no-voice").exists() and (t / "dev/mtd2").open("rb").read(0x30)[0x10:].startswith(b"3FE")
        if ok and "-n" not in a:
            out.mkdir(parents=True, exist_ok=True)
            (out / "DXS").write_bytes(good)
        return 0 if ok else 2
    if name == "ubiattach":
        m = int(a[a.index("-m") + 1])
        store = t / "ubi" / (slot_of(m) or "none")
        if not store.exists() or any((d / "mtd_num").read_text().strip() == str(m) for d in sysubi.glob("ubi*") if "_" not in d.name):
            return 1
        n = next(i for i in range(9) if not (sysubi / f"ubi{i}").exists())
        (sysubi / f"ubi{n}").mkdir()
        (sysubi / f"ubi{n}/mtd_num").write_text(f"{m}\n")
        (sysubi / f"ubi{n}/max_vol_count").write_text("128\n")
        scan()
        return 0
    if name == "ubidetach":
        m = a[a.index("-m") + 1]
        for d in sysubi.glob("ubi*"):
            if "_" not in d.name and (d / "mtd_num").read_text().strip() == m:
                if (t / "mounts").exists() and f"{d.name}:" in (t / "mounts").read_text().replace("_", ":"):
                    return 1
                shutil.rmtree(d)
                scan()
                return 0
        return 1
    if name == "ubiformat":
        m = int(re.search(r"mtd(\d+)$", a[0])[1])
        s = slot_of(m)
        assert s in "AB" and m == MTD["other"], "only the other slot is formatted"
        shutil.rmtree(t / "ubi" / s, ignore_errors=True)

        def first(b):
            with (t / "dev" / f"mtd{MTD['linux' if s == 'A' else 'image1']}").open("r+b") as f:
                f.seek(UBI)
                f.write(b)
        first(b"\xff" * 68)
        half()
        (t / "ubi" / s).mkdir()
        first(b"UBI#" + os.urandom(64))
        half()
        return 0
    if name in ("ubimkvol", "ubirmvol"):
        d = dev(a[0])
        store = t / "ubi" / slot_of(int((d / "mtd_num").read_text()))
        v = a[a.index("-N") + 1]
        old = [p for p in store.iterdir() if p.name.split("-", 1)[1] == v]
        if name == "ubirmvol":
            shutil.rmtree(old[0]) if old[0].is_dir() else old[0].unlink()
        else:
            used = {int(p.name.split("-")[0]) for p in store.iterdir()}
            n = int(a[a.index("-n") + 1]) if "-n" in a else next(i for i in range(128) if i not in used)
            p = store / f"{n}-{v}"
            p.mkdir() if v == "rootfs_data" else p.write_bytes(b"")
        half()
        scan()
        half()
        return 0
    if name == "ubiupdatevol":
        data = sys.stdin.buffer.read() if a[-1] == "-" else open(a[-1], "rb").read()
        p = (t / "dev" / pathlib.Path(a[0]).name).resolve()
        p.write_bytes(data[:len(data) // 2])
        half()
        if (t / "bad-rootfs").exists():
            data = data[:-1] + b"?"
        p.write_bytes(data)
        half()
        return 0
    if name == "mount":
        src, dst = a[-2], pathlib.Path(a[-1])
        m = re.match(r"(?:.*/)?(ubi\d+)[:_](\w+)$", src)
        d = [p for p in sysubi.glob(m[1] + "_*") if m[2] in (p.name.split("_")[1], (p / "name").read_text().strip())]
        if not d:
            return 1
        os.rmdir(dst)
        dst.symlink_to((t / "dev" / d[0].name).resolve())
        with (t / "mounts").open("a") as f:
            f.write(f"{m[1]}:{(d[0] / 'name').read_text().strip()} {dst} ubifs {'ro' if 'ro' in a else 'rw'},noatime 0 0\n")
        return 0
    if name == "umount":
        f = t / "mounts"
        lines = f.read_text().splitlines(True) if f.exists() else []
        mine = [x for x in lines if x.split()[1] == a[-1]]
        if not mine:
            return 1
        f.write_text("".join(x for x in lines if x not in mine))
        os.unlink(a[-1])
        os.mkdir(a[-1])
        half()
        return 0
    sys.exit(f"no stand-in for {name}")


sys.exit(tool(sys.argv[1], pathlib.Path(sys.argv[2]), sys.argv[3], sys.argv[4:]))
