#!/usr/bin/env python3
"""A G-2425G in a directory, for test.sh: updates into the slot that does not
run, with a power cut after every step.

Real: g2425g-slots, platform.sh (OpenWrt's file with our patches), OpenWrt's
nand.sh (base-nand.sh, a copy), g2425g-bootcount, bootflag and kernelwrite on
fake partitions, g2425g-slot.uc where a host ucode is given.
Stand-ins: the bootloader (boot(), the rules of
notes/research/bootloader-slot-logic.md), the kernel's choice of partitions
(openwrt-patches/0090, which has a test of its own), UBI, mount and
g2425g-dxs-extract, all in standins.py.
"""
import importlib.util, io, multiprocessing, os, pathlib, py_compile, random, re, shutil, struct, subprocess, sys, tarfile, zlib
from concurrent.futures import ProcessPoolExecutor

HERE = pathlib.Path(__file__).resolve().parent
TOP = HERE.parents[2]
FILES = TOP / "configs/files"
HOST = TOP / "tools/flash/build/host"
UBI, BLK, LOAD, FF = 7 << 20, 0x20000, 0x80002000, 0xffffffff
MTD = dict(linux=2, image1=4, config=6, log=7, extfs=8, flag=10, flagback=11, data=14, ubi=15, wifi=16, other=17)
NAME = {"wifi": "wifi-cal", "other": "ubi-other"}


TOOLS = "ubiattach ubidetach ubiformat ubimkvol ubirmvol ubiupdatevol mount umount".split()

# ---- images ------------------------------------------------------------------


def fixture():
    spec = importlib.util.spec_from_file_location("mkfixture", TOP / "tools/flash/mkfixture.py")
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def rootfs(rel):
    return b"hsqs\nRELEASE=" + rel.encode() + b"\n" + random.Random(rel).randbytes(3000)


def make_image(path, rel, ab=True, big=False):
    """a sysupgrade image of release `rel`"""
    f = path.with_suffix(".k")
    fixture().factory(str(f), ["--seed", str(zlib.crc32(rel.encode()) % 1000), "--kernel-size", "0x20000", "--ubi-size", "0", "--version",
                               "OpenWrt-" + ("415M-" if big else "") + ("AB-" if ab else "") + "r1"])
    k = f.read_bytes()
    k = k[:struct.unpack_from("<I", k, 8)[0]]
    board = "nokia_g-2425g" + ("-415m" if big else "")
    with tarfile.open(path, "w") as tar:
        d = tarfile.TarInfo(f"sysupgrade-{board}/")
        d.type = tarfile.DIRTYPE
        tar.addfile(d)
        for n, data in (("CONTROL", b"BOARD=x\n"), ("kernel", k), ("root", rootfs(rel))):
            i = tarfile.TarInfo(f"sysupgrade-{board}/{n}")
            i.size = len(data)
            tar.addfile(i, io.BytesIO(data))
    return k


# ---- the router ----------------------------------------------------------------

class Router:
    def __init__(self, t, pack, big=False, rec24=False):
        """freshly installed: stock in A, release v1 in B, one trial armed"""
        self.t, self.pack, self.big, self.rec24 = t, pack, big, rec24
        self.valid = 0x01000000 if rec24 else 1
        t.mkdir(parents=True)
        for d in ("dev", "sys/mtd", "sys/ubi", "ubi/log/0-logs", "ubi/B", "r/usr/sbin", "r/usr/share", "bin"):
            (t / d).mkdir(parents=True)
        self.size = size = 0x2980000 if big else 0x2200000
        shutil.copyfile(pack / ("stock415" if big else "stock"), t / "dev/mtd2")
        off_b = 0x80000 + size
        self.off = {"A": 0x80000, "B": off_b}
        sizes = dict(linux=size, image1=size, flag=0x40000, flagback=0x40000, ubi=size - UBI, other=size - UBI, wifi=BLK,
                     config=0x800000, log=0xc00000, extfs=0x600000, data=0x6e00000)
        names = [k for k in MTD if k != "data" or not rec24]
        (t / "proc_mtd").write_text("dev:    size   erasesize  name\n" + "".join(
            f'mtd{MTD[k]}: {sizes[k]:08x} 00020000 "{NAME.get(k, k)}"\n' for k in names))
        for k in names:
            d = t / f"sys/mtd/mtd{MTD[k]}"
            d.mkdir()
            (d / "name").write_text(NAME.get(k, k) + "\n")
            (d / "flags").write_text("0x400\n")
        # stock-volume.sh looks for sys/mtd/mtdN and sys/ubi
        k = pathlib.Path(str(pack / ("v1" if not big else "b1")) + ".k").read_bytes()
        k = k[:struct.unpack_from("<I", k, 8)[0]]
        with (t / "dev/mtd4").open("wb") as f:
            f.truncate(size)
        (t / "fac").write_bytes(k.ljust(UBI, b"\0") + b"UBI#" + bytes(BLK - 4))
        r = subprocess.run([HOST / "slotcompose", t / "fac", t / "dev/mtd2", t / "slotb"] + (["--415m"] if big else []), capture_output=True, text=True)
        assert r.returncode == 0, r.stderr + r.stdout
        with (t / "dev/mtd4").open("r+b") as f:
            f.write(b"\xff" * (UBI + BLK))
            f.seek(0)
            f.write((t / "slotb").read_bytes()[:UBI + 4])
        (t / "fac").unlink(), (t / "slotb").unlink()
        (t / "ubi/B/0-rootfs").write_bytes(rootfs("v1"))
        (t / "ubi/B/1-rootfs_data/upper/etc").mkdir(parents=True)
        self.rec([0, 1, 1, 1, 0, 0])
        self.programs()
        self.log = []

    def programs(self):
        t = self.t
        me = self.pack / "standins.pyc"
        for n in TOOLS:
            self.script(t / "bin" / n, f'exec python3 -I -S {me} {HOST} {t} {n} "$@"')
        self.script(t / "bin/logger", f'echo "$*" >> {t}/log')
        for n in ("sync", "sleep"):
            self.script(t / "bin" / n, ":")
        # one option of one file, which lies with the other settings
        # and the switch for slot A, which releases do not have on
        self.script(t / "bin/uci", f'f={t}/r/etc/config/system-keep_stock; case "$*" in *.slot_a) exec cat {t}/r/etc/config/system-slot_a ;; esac; case "$*" in *" get "*) cat "$f" ;; *" delete "*) rm "$f" ;; esac')
        for n in ("pidof", "ip"):
            self.script(t / "bin" / n, f'[ ! -e {t}/sick ] && echo "inet 192.0.2.1/24"')
        for n in ("kernelwrite", "bootflag", "dxs-extract"):
            self.script(t / "r/usr/sbin" / f"g2425g-{n}", f'exec python3 -I -S {me} {HOST} {t} {n} "$@"')
        # run by the shell under test, not by the PC's /bin/sh
        self.script(t / "r/usr/sbin/g2425g-slots", (FILES / "usr/sbin/g2425g-slots").read_text().split("\n", 1)[1])
        lib = t / "r/lib"
        for d in ("g2425g", "functions", "upgrade"):
            (lib / d).mkdir(parents=True)
        for n in ("bootflag.sh", "stock-volume.sh"):
            shutil.copy(FILES / "lib/g2425g" / n, lib / "g2425g")
        (lib / "functions.sh").write_text(
            f"find_mtd_index() {{ sed -n 's/^mtd\\([0-9]*\\): .* \"'\"$1\"'\"$/\\1/p' {t}/proc_mtd; }}\n")
        (lib / "functions/system.sh").write_text("")
        (lib / "upgrade/common.sh").write_text(
            "BACKUP_FILE=sysupgrade.tgz\nidentify_magic_long() { [ \"$1\" = 68737173 ] && echo squashfs || echo unknown; }\n"
            "fw_printenv() { :; }\nubiblock() { :; }\nmknod() { :; }\n")
        nand = (HERE / "base-nand.sh").read_text()
        # the "5" cuts "/dev/" off a name
        nand = re.sub(r"/sys/class/ubi|/dev/(?!null|zero)|(?<=find )/dev |/tmp/|/lib/functions\.sh|(?<=ubivol:)5",
                      lambda m: {"/sys/class/ubi": f"{t}/sys/ubi", "/tmp/": f"{t}/r/tmp/", "/lib/functions.sh": f"{lib}/functions.sh",
                                 "5": str(len(str(t)) + 5)}.get(m[0], f"{t}{m[0]}"), nand)
        (lib / "upgrade/nand.sh").write_text(nand)
        plat = (self.pack / "platform.sh").read_text()
        plat = re.sub(r"(/usr/sbin/g2425g-|/lib/g2425g/|/tmp/)", lambda m: f"{t}/r{m[1]}", plat)
        plat = plat.replace(" -e /etc/", f" -e {t}/r/etc/")
        (lib / "upgrade/platform.sh").write_text(plat)
        bc = (FILES / "etc/init.d/g2425g-bootcount").read_text().split("\n", 1)[1]
        bc = re.sub(r"(/usr/sbin/|/etc/g2425g-|/tmp/|/lib/g2425g/)", lambda m: f"{t}/r{m[1]}", bc).replace("sleep 10", "sleep 0")
        (t / "bootcount").write_text('procd_open_instance() { :; }\nprocd_close_instance() { :; }\n'
                                     'procd_set_param() { [ "$1" != command ] || { shift; shift; "$SHELL_" "$@"; }; }\n' + bc + "\nstart_service\n")
        board = "nokia,g-2425g" + ("-415m" if self.big else "")
        # what sysupgrade does, in its order; stage 2 ends with the restart
        (t / "upgrade").write_text(f"""
board_name() {{ echo {board}; }}
reboot() {{ exit 0; }}
. {lib}/functions.sh; . {lib}/upgrade/common.sh; . {lib}/upgrade/nand.sh; . {lib}/upgrade/platform.sh
platform_check_image "$1" || exit
[ "$2" != check ] || exit 0
tar czf {t}/r/tmp/sysupgrade.tgz -C {t}/r etc/config
platform_pre_upgrade "$1"
platform_do_upgrade "$1"
exit 0
""")

    def script(self, p, line):
        p.write_text(f"#!{self.shell()}\n{line}\n")
        p.chmod(0o755)

    def env(self):
        t = self.t
        busy = os.environ.get("BUSYBOX")
        return dict(PATH=f"{t}/bin:{t}/r/usr/sbin:" + (f"{self.pack}/busybox:" if busy else "") + os.environ["PATH"],
                    SLOTS_ROOT=f"{t}/r", SLOTS_DEV=f"{t}/dev", SLOTS_MOUNTS=f"{t}/mounts", SLOTS_RETRY="0", STOCK_PROC_MTD=f"{t}/proc_mtd",
                    STOCK_SYS=f"{t}/sys", G2425G_SYS_MTD=f"{t}/sys/mtd", G2425G_BF=f"{t}/r/usr/sbin/g2425g-bootflag",
                    BOOTCOUNT_SETTLE="0", ASAN_OPTIONS="detect_leaks=0", SHELL_=self.shell(),
                    LD_LIBRARY_PATH=os.environ.get("LD_LIBRARY_PATH", ""))

    def shell(self):
        sh = self.pack / "busybox/sh"
        return str(sh) if sh.exists() else shutil.which("bash")

    def sh(self, *a, cut=0):
        """(exit code, output); with cut: the power goes at that step"""
        t = self.t
        for n in ("steps", "was-cut"):
            (t / n).unlink(missing_ok=True)
        (t / "cut").write_text(str(cut))
        p = subprocess.Popen([self.env()["SHELL_"], *map(str, a)], env=self.env(), cwd=t, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.STDOUT, text=True, start_new_session=True)
        out, _ = p.communicate(timeout=100)
        self.steps = len((t / "steps").read_bytes()) if (t / "steps").exists() else 0
        self.out = out
        self.cut = (t / "was-cut").exists()
        return p.returncode, out.strip()

    # ---- the boot record
    def rec(self, w=None, copies=("flag", "flagback")):
        t = self.t
        if w is None:
            return list(struct.unpack("<6I", (t / f"dev/mtd{MTD['flag']}").read_bytes()[:24]))
        b = struct.pack("<6I", *[self.valid if i in (2, 3) and v == 1 else v for i, v in enumerate(w)])
        for c in copies:
            p = t / f"dev/mtd{MTD[c]}"
            old = p.read_bytes() if p.exists() else b"\xff" * 0x40000
            p.write_bytes(b + old[24:])

    def image(self, s):
        """(release or 'stock', whether the slot would start), as far as the slot goes"""
        with (self.t / f"dev/mtd{2 if s == 'A' else 4}").open("rb") as f:
            h = f.read(0x118)
            if h[:4] != b"HDR2":
                return None, False
            total, crc = struct.unpack_from("<II", h, 8)
            if not 0x118 < total < self.size:
                return None, False
            good = (~zlib.crc32(f.read(total - 0x118))) & FF == crc
        if h[0x10:].startswith(b"3FE"):
            return "stock", good
        root = self.t / "ubi" / s / "0-rootfs"
        root = root.read_bytes() if root.exists() else b""
        rel = re.match(rb"hsqs\nRELEASE=(\S+)\n", root)
        rel = rel[1].decode() if rel else None
        return rel, bool(good and rel and root == rootfs(rel) and (self.t / "ubi" / s / "1-rootfs_data").exists())

    def power(self):
        """the bootloader: one start. The slot it starts, and whether that one comes up"""
        r = self.rec()
        r[4] = (r[4] + 1) & FF
        if 9 <= r[4] < 1 << 31:
            r = [1, 1, 0, 1, 0, r[5]] if r[1] == 0 else [0, 0, 1, 0, 0, r[5]]
        ret = r[5] = r[1]
        if ret != r[0]:
            r[0] = r[1] = 1 if ret == 0 else 0
        b = struct.pack("<6I", *[self.valid if i in (2, 3) and v == 1 else v for i, v in enumerate(r)])
        for c in ("flag", "flagback"):
            p = self.t / f"dev/mtd{MTD[c]}"
            p.write_bytes(b + p.read_bytes()[24:])
        with (self.t / "dev/mtd2").open("rb") as f:
            h = f.read(0x80)
        s = "B" if ret == 1 else "A"
        rel, good = self.image(s)
        return s, rel, good and struct.unpack_from("<I", h, 0x7c)[0] == LOAD

    def boot(self, tries=3):
        """starts until something comes up, pulling the plug if not. Its release or None"""
        t = self.t
        for n in range(1, tries + 1):
            s, rel, good = self.power()
            if good:
                break
        else:
            return None
        self.starts = n
        for d in ("r/tmp", "sys/ubi"):
            shutil.rmtree(t / d, ignore_errors=True)
            (t / d).mkdir()
        for p in (t / "dev").glob("ubi*"):
            p.unlink()
        (t / "mounts").write_text("")
        etc = t / "r/etc"
        if etc.is_symlink():
            etc.unlink()
        if rel == "stock":
            (t / "running").write_text("stock")
            return rel
        (t / "running").write_text(s)
        o = self.off
        for k, v in dict(linux=o["A"], image1=o["B"], ubi=o[s] + UBI, wifi=o[s] + UBI - BLK,
                         other=o["A" if s == "B" else "B"] + UBI).items():
            (t / f"sys/mtd/mtd{MTD[k]}/offset").write_text(f"{v}\n")
        # the other slot's UBI, as far as anything reads it there
        with (t / f"dev/mtd{2 if s == 'B' else 4}").open("rb") as f:
            f.seek(UBI)
            (t / f"dev/mtd{MTD['other']}").write_bytes(f.read(64))
        data = t / "ubi" / s / "1-rootfs_data"
        up = data / "upper"
        (up / "etc/config").mkdir(parents=True, exist_ok=True)
        if (data / "sysupgrade.tgz").exists():
            subprocess.run(["tar", "xzf", data / "sysupgrade.tgz", "-C", up], check=True)
            (data / "sysupgrade.tgz").unlink()
        etc.symlink_to(up / "etc")
        (etc / "g2425g-release").write_text(f"RELEASE={rel}\nFLAVOUR=release\n")
        (etc / "econet-ppe.running").write_text("")
        self.sh("-c", f"ubiattach -m {MTD['ubi']}")
        self.running = s
        return rel

    def healthy(self, **k):
        return self.sh(self.t / "bootcount", **k)

    def up(self):
        rel = self.boot()
        if rel not in (None, "stock"):
            self.healthy()
        return rel

    def status(self):
        rc, out = self.sh(self.t / "r/usr/sbin/g2425g-slots", "status")
        return dict(x.split("=", 1) for x in out.splitlines())

    def says(self, *keys):
        s = self.status()
        return " ".join(s[k] or "-" for k in keys)

    def order(self, img, yes=True, sha=None, untested=True, choice="0"):
        """yes: as the web UI, which saves the choice first. choice None: nothing chosen"""
        if yes:
            p = self.t / "r/etc/config/system-keep_stock"
            p.unlink(missing_ok=True) if choice is None else p.write_text(choice)
        sha = sha or subprocess.run(["sha256sum", img], capture_output=True, text=True).stdout.split()[0]
        (self.t / "r/tmp/g2425g-update").write_text(f"release={img.stem}\n" + (f"replace_stock={sha}\n" if yes else "") +
            ("untested=yes\n" if untested and (self.big or self.rec24) else ""))

    def upgrade(self, img, yes=None, cut=0):
        """as cortex-update does (yes: True or False), or by command line (None)"""
        img = self.pack / f"{img}.bin"
        if yes is not None:
            self.order(img, yes)
        return self.sh(self.t / "upgrade", img, cut=cut)

    def check(self, img):
        rc, out = self.sh(self.t / "upgrade", self.pack / f"{img}.bin", "check")
        return rc, out.replace("verifying sysupgrade tar file integrity", "").strip()

    def previous(self, *a, **k):
        return self.sh(self.t / "r/usr/sbin/g2425g-slots", "previous", *a, **k)

    def copy(self, t):
        """the same router in another directory: all paths are in its files"""
        new = object.__new__(Router)
        new.__dict__.update(self.__dict__, t=t)
        subprocess.run(["cp", "-a", "--reflink=auto", self.t, t], check=True)
        for p in [t / "r/etc", *(t / "dev").glob("ubi*")]:
            if p.is_symlink():
                dst = os.readlink(p).replace(str(self.t), str(t))
                p.unlink()
                p.symlink_to(dst)
        shutil.rmtree(t / "r/lib")
        new.programs()
        return new


# ---- the tests --------------------------------------------------------------------

class Tests:
    def __init__(self, work, pack):
        self.work, self.pack, self.n, self.res = work, pack, 0, []

    def eq(self, what, got, want):
        ok = got == want
        self.res.append((ok, what if ok else f"{what} (got {got!r}, want {want!r})"))

    def has(self, what, text, want):
        self.res.append((want in text, what if want in text else f"{what} (got {text!r})"))

    def new(self, slot_a=True, **k):
        self.n += 1
        r = Router(self.work / f"r{self.n}", self.pack, **k)
        r.boot()
        if slot_a:
            switch(r, True)
        return r

    def kept(self, **k):
        """installed and kept by a person"""
        r = self.new(**k)
        r.healthy()
        keep(r)
        return r

    def both(self, last="v4", b="b" if 0 else "v", **k):
        """OpenWrt in both slots: v3 in B, v4 in A, which runs"""
        r = self.kept(**k)
        for v in ("2", "3"):
            r.upgrade(b + v)
            r.up()
        r.upgrade(b + "4", True)
        r.up()
        return r


def switch(r, on):
    p = r.t / "r/etc/config/system-slot_a"
    p.parent.mkdir(exist_ok=True)
    p.write_text("1") if on else p.unlink(missing_ok=True)


def keep(r):
    r.sh("-c", f"mkdir -p {r.t}/r/tmp/k && g2425g-bootflag commit-slot{'AB'.index(r.running)} --write --save-dir {r.t}/r/tmp/k && g2425g-slots started")


def part(r, n):
    return zlib.crc32((r.t / f"dev/mtd{n}").read_bytes())


def t_lifecycle(x, **k):
    b = "b" if k.get("big") else "v"
    r = x.new(**k)
    what = "41.5 MiB slots: " if k.get("big") else "#67 record: " if k.get("rec24") else ""
    eq = lambda w, g, e: x.eq(what + w, g, e)
    may = "0" if what else "1"     # the yes is not offered on a kind nobody has tried
    r.healthy()
    eq("a first installation waits for a person", (r.rec()[0], r.says("running", "kind", "count", "ready")), (0, "B stock 0 0"))
    keep(r)
    eq("kept", (r.rec()[:2], r.says("running", "kind", "count", "ready")), ([1, 1], "B stock 0 " + may))
    stock = part(r, 2)
    (r.t / "r/etc/config/mine").write_text("my settings")
    for v, n in (("2", 1), ("3", 2)):
        rc, out = r.upgrade(b + v, False)
        eq(f"update {n}: over slot B", (r.rec()[:2], part(r, 2) == stock), ([0, 1], True))
        eq(f"update {n}: starts", r.boot(), "v" + v)
        eq(f"update {n}: not counted before its check", r.says("count"), "0" if n == 1 else "0")
        r.healthy()
        eq(f"update {n}: kept and counted", (r.rec()[:2], r.says("running", "kind", "count", "ready")), ([1, 1], f"B stock {n} {may}"))
        r.up()
        eq(f"update {n}: one more start counts nothing", r.says("count"), str(n))
    r.upgrade(b + "4")
    r.up()
    eq("the third, by command line: the Nokia firmware stays", (r.says("running", "kind", "count"), part(r, 2) == stock), ("B stock 3", True))
    if what:
        eq("the page is told why", r.says("why"), "untested")
        r.order(r.pack / f"{b}4.bin", untested=False)
        r.upgrade(b + "4")
        r.up()
        eq("not even with a yes: over slot B", (r.running, part(r, 2) == stock), ("B", True))
    r.upgrade(b + "5", True)
    eq("with the person's yes: the default stays slot B", (r.rec()[:2], r.rec()[5]), ([1, 0], 1))
    eq("it starts from slot A", (r.boot(), r.running, r.rec()[:2]), ("v5", "A", [1, 1]))
    eq("with the settings", (r.t / "r/etc/config/mine").read_text(), "my settings")
    r.healthy()
    eq("and is kept", (r.rec()[:2], r.says("running", "other", "kind", "release", "failed")), ([0, 0], "A B openwrt v4 -"))
    eq("the phone port's files are kept", (r.t / "ubi/log/0-logs/g2425g/voice/DXS").exists(), True)
    r.upgrade(b + "6")
    r.up()
    eq("the next goes back into slot B, without a question", (r.rec()[:2], r.says("running", "kind", "release")), ([1, 1], "B openwrt v5"))
    eq("the old slot's hardware NAT mark is gone", (r.t / "ubi/A/1-rootfs_data/upper/etc/econet-ppe.running").exists(), False)
    eq("the version before: possible", r.previous()[0], 0)
    eq("the version before: started", r.previous("--write")[0], 0)
    eq("the version before: comes up", (r.boot(), r.rec()[:2]), ("v5", [1, 1]))
    r.healthy()
    eq("the version before: kept", (r.rec()[:2], r.says("running", "kind", "release")), ([0, 0], "A openwrt v6"))
    r.upgrade(b + "7")
    r.up()
    r.upgrade(b + "8")
    r.up()
    eq("and on: A, B, A", (r.rec()[:2], r.says("running", "kind", "release")), ([0, 0], "A openwrt v7"))
    eq("the settings came along all the way", (r.t / "r/etc/config/mine").read_text(), "my settings")


def t_choice(x):
    """the setting of the web UI: it lives with the settings, and only an order erases"""
    def choice(r):
        p = r.t / "r/etc/config/system-keep_stock"
        return p.read_text().strip() if p.exists() else None

    def choose(r, v):
        (r.t / "r/etc/config/system-keep_stock").write_text(v)

    r = x.kept()
    stock = part(r, 2)
    choose(r, "0")
    for v in ("v2", "v3", "v4"):
        r.upgrade(v, False)
        r.up()
        x.eq(f"its place chosen, automatic {v}: over slot B, and the choice stays",
             (r.running, r.says("kind"), part(r, 2) == stock, choice(r)), ("B", "stock", True, "0"))
    r.upgrade("v5")
    r.up()
    x.eq("nor by command line", (r.running, part(r, 2) == stock, choice(r)), ("B", True, "0"))
    for v in ("1", "0"):
        choose(r, v)
        r.upgrade("v6" if v == "1" else "v7", False)
        r.up()
        x.eq(f"changed to {v}: still there after an update", (r.running, part(r, 2) == stock, choice(r)), ("B", True, v))
    r.upgrade("v8", True)
    x.eq("an update that a person starts: into slot A", (r.boot(), r.running), ("v8", "A"))
    x.eq("until it is confirmed the choice is there", choice(r), "0")
    r.healthy()
    x.eq("then the stock firmware and the choice are gone", (r.says("kind"), choice(r)), ("openwrt", None))
    r.previous("--write")
    r.up()
    x.eq("the version before has its old settings: gone there as well", (r.running, r.says("kind"), choice(r)), ("B", "openwrt", None))
    shutil.copyfile(r.pack / "stock", r.t / "dev/mtd2")
    r.up()
    r.upgrade("v5", False)
    r.up()
    x.eq("the stock firmware put back from a backup: no old choice, and it stays", (r.running, r.says("kind"), choice(r)), ("B", "stock", None))


def t_switch(x):
    """as released: no update writes into slot A, whatever it holds and whoever says yes"""
    def slot_a(r):
        return part(r, 2)

    r = x.kept(slot_a=False)
    nokia = slot_a(r)
    for n, v in enumerate(("v2", "v3", "v4", "v5"), 1):
        r.upgrade(v, True)
        x.eq(f"switched off, update {n} with a yes: starts from slot B", (r.up(), r.running, r.rec()[:2]), (v, "B", [1, 1]))
        x.eq(f"switched off, update {n}: slot A is what it was", slot_a(r) == nokia, True)
    x.eq("the page has no setting, and is told why", r.says("kind", "count", "count_min", "ready", "why"), "stock 4 0 0 off")
    switch(r, True)
    r.up()
    x.eq("switched on by hand: the setting is there", r.says("count_min", "ready", "why"), "2 1 -")
    r.upgrade("v6", True)
    x.eq("and the next goes into slot A", (r.up(), r.running), ("v6", "A"))

    r = x.both()
    switch(r, False)
    old = slot_a(r)
    r.upgrade("v5")
    x.eq("it runs from A: the next goes into B, as before", (r.up(), r.running, r.says("kind")), ("v5", "B", "openwrt"))
    for v in ("v6", "v7"):
        r.upgrade(v, True)
        x.eq(f"OpenWrt is in A: {v} over slot B", (r.up(), r.running, r.rec()[:2]), (v, "B", [1, 1]))
    x.eq("slot A is what it was", slot_a(r) == old, True)
    x.eq("the version before in it still starts", (r.previous("--write")[0], r.boot(), r.running), (0, "v4", "A"))

    # an update into A that never got through, from before the switch went off
    r = x.both()
    r.upgrade("v5")
    r.up()
    (r.t / "ubi/log/0-logs/g2425g/updates").open("a").write("trying=A v6\n")
    switch(r, False)
    r.healthy()
    old, run = slot_a(r), r.says("running", "kind")
    rc, out = r.check("v7")
    x.eq("slot A is broken: refused", (run, rc), ("B broken", 74))
    x.has("slot A is broken: and why", out, "updates into slot A are switched off")
    r.upgrade("v7")
    x.eq("nothing was written", (r.up(), slot_a(r) == old), ("v5", True))


def t_big(x):
    t_lifecycle(x, big=True)


def t_rec24(x):
    t_lifecycle(x, rec24=True)


def t_in_place(x):
    """everything that leaves the Nokia firmware alone"""
    def ready():
        r = x.kept()
        for v in ("v2", "v3"):
            r.upgrade(v)
            r.up()
        return r
    base = ready()

    def case(what, img="v4", change=lambda r: None, **k):
        x.n += 1
        r = base.copy(x.work / f"r{x.n}")
        a = part(r, 2)
        change(r)
        r.upgrade(img, True) if not k else r.sh(r.t / "upgrade", x.pack / f"{img}.bin")
        rel = r.up()
        x.eq(f"in place: {what}", (rel, r.running, part(r, 2) == a), (rel if img == "old" else img, "B", True))
        return r

    case("the yes was for another image", change=lambda r: r.order(x.pack / "v4.bin", True, "0" * 64), plain=1)
    case("the order alone, but the setting says keep it", change=lambda r: r.order(x.pack / "v4.bin", choice="1"), plain=1)
    case("the order alone, and nobody has chosen", change=lambda r: r.order(x.pack / "v4.bin", choice=None), plain=1)
    case("an older release", "old")
    case("a bad block in slot A", change=lambda r: (r.t / "bad-block").write_text("A"))

    def no_voice(r):
        shutil.rmtree(r.t / "ubi/log/0-logs/g2425g/voice")
        (r.t / "no-voice").touch()
    r = case("the phone port's files can't be kept", change=no_voice)
    x.eq("and the page is told why", r.says("ready", "why"), "0 voice")

    def bad_voice(r):
        (r.t / "ubi/log/0-logs/g2425g/voice/DXS").write_text("damaged")
    r = case("the kept phone files are damaged", change=bad_voice)
    x.eq("the next start makes a good copy", (r.says("ready"), (r.t / "ubi/log/0-logs/g2425g/voice/DXS").read_text()), ("1", "the phone port's files"))
    r = case("no log partition", change=lambda r: (r.t / "proc_mtd").write_text((r.t / "proc_mtd").read_text().replace('"log"', '"gone"')))
    x.eq("no log partition: nothing is counted", r.says("count", "ready", "why"), "0 0 store")
    store = lambda r: r.t / "ubi/log/0-logs/g2425g/updates"
    for what, text, n in (("lost", None, 1), ("empty", "", 1), ("rubbish", "count=x1\ncount=99\n\0\1\n", 1), ("absurd", "count=1234567\n", 1)):
        r = case(f"the count is {what}", change=lambda r: store(r).unlink() if text is None else store(r).write_text(text))
        x.eq(f"the count is {what}: starts again at zero", r.says("count"), str(n))

    # not one image, but no yes at all, and the night
    x.n += 1
    r = base.copy(x.work / f"r{x.n}")
    a = part(r, 2)
    r.upgrade("v4", False)
    r.up()
    x.eq("in place: no yes", (r.running, part(r, 2) == a, r.says("count")), ("B", True, "3"))


def t_count(x):
    r = x.kept()
    # a release from before this one leaves an empty mark
    r.upgrade("v2")
    r.boot()
    (r.t / "r/etc/g2425g-commit-pending").write_text("")
    r.healthy()
    x.eq("the update that brings this is not counted", (r.rec()[0], r.says("count")), (1, "0"))
    r.upgrade("v3")
    r.boot()
    mark = (r.t / "r/etc/g2425g-commit-pending").read_text()
    r.healthy()
    (r.t / "r/etc/g2425g-commit-pending").write_text(mark)
    r.healthy()
    x.eq("the same update is counted once", r.says("count"), "1")
    x.eq("and its mark goes", (r.t / "r/etc/g2425g-commit-pending").exists(), False)
    r.upgrade("v4")
    (r.t / "sick").touch()
    r.boot()
    r.healthy()
    x.eq("an update that fails is not counted", r.rec()[0], 0)
    (r.t / "sick").unlink()
    x.eq("and ends in the Nokia firmware", r.boot(), "stock")
    # installed again from there, with an empty root
    shutil.rmtree(r.t / "ubi/B/1-rootfs_data/upper")
    r.rec([0, 1, 1, 1, 0, 0])
    r.up()
    x.eq("installed again: zero", r.says("count"), "0")
    keep(r)
    r.upgrade("v5")
    r.up()
    shutil.rmtree(r.t / "ubi/B/1-rootfs_data/upper")
    r.up()
    x.eq("a factory reset keeps the count", r.says("count"), "1")


def t_refused(x):
    r = x.both()
    x.eq("OpenWrt in both slots", r.says("running", "kind", "release"), "A openwrt v3")
    b = part(r, 4)
    x.eq("running A: an older release goes into slot B", r.check("old"), (0, ""))
    r.upgrade("old")
    x.eq("and starts there", (r.boot(), r.running), ("old", "B"))
    r.healthy()
    a = part(r, 2)
    r.upgrade("old2")
    r.up()
    x.eq("running B: an older release stays in slot B", (r.running, part(r, 2) == a, r.image("B")[0]), ("B", True, "old2"))

    r = x.both()
    flash = lambda: [part(r, n) for n in (2, 4, 10, 11)]

    def no(what, text, img="v5"):
        f = flash()
        rc, out = r.check(img)
        x.eq(f"{what}: refused, nothing written", (rc, flash() == f), (74, True))
        x.has(f"{what}: says why", out, text)
        x.eq(f"{what}: one line, under 270 characters", (len(out.splitlines()), len(out) < 270), (1, True))
        x.has(f"{what}: says that nothing was changed", out, "Nothing was changed.")

    r.upgrade("v5")
    r.boot()
    no("during the check", "still testing its last upgrade")
    (r.t / "r/tmp/g2425g-bootcount-gave-up").touch()
    no("after a failed check", "did not start properly")
    (r.t / "r/etc/g2425g-commit-pending").unlink()
    (r.t / "r/tmp/g2425g-bootcount-gave-up").unlink()
    no("nobody keeps it", "The next restart starts the version in the other slot")
    r.rec([1, 0, 1, 1, 1, 1])
    no("the other slot is armed", "boot flags do not allow")
    for w in ([1, 1, 1, 1, 9, 1], [1, 1, 0, 1, 1, 1], [FF] * 6, [1, 1, 1, 1, 1, 0]):
        r.rec(w)
        no(f"record {w}", "boot flags do not allow" if w[5] != 1 or w[0] == 1 else "")
    r.rec([1, 1, 1, 1, 1, 1])
    r.rec([0, 1, 1, 1, 1, 1], ("flagback",))
    no("the copies differ", "boot flags do not allow")

    r = x.both()
    (r.t / "bad-block").write_text("B")
    no("a bad block in slot B", "can't be written (bad block at image1+0x40000")
    (r.t / "bad-block").unlink()
    # running B: slot A may have one, B goes on alone
    r.upgrade("v5")
    r.up()
    (r.t / "bad-block").write_text("A")
    a = part(r, 2)
    r.upgrade("v6")
    r.up()
    x.eq("a bad block in slot A later: in place, slot A stays the way back", (r.running, part(r, 2) == a, r.image("B")[0]), ("B", True, "v6"))


def t_failed(x):
    for broken in ("sick", "hang", "bad-rootfs"):
        r = x.both()
        if broken == "bad-rootfs":
            (r.t / broken).touch()
            r.upgrade("v5", False)
            (r.t / broken).unlink()
            x.has("a root filesystem that does not read back: said", r.out, "does not read back")
            x.eq("and never armed", (r.rec()[:2], r.image("B")[1]), ([0, 0], False))
        else:
            r.upgrade("v5", False)
        if broken == "hang":    # the kernel does not start at all
            with (r.t / "dev/mtd4").open("r+b") as f:
                f.seek(0x1000)
                f.write(b"\0" * 64)
        if broken == "sick":
            (r.t / broken).touch()
            x.eq("the new version starts", r.boot(), "v5")
            r.healthy()
            (r.t / broken).unlink()
        x.eq(f"{broken}: back on the version before", (r.boot(), r.running, r.starts), ("v4", "A", 2 if broken == "hang" else 1))
        r.healthy()
        x.eq(f"{broken}: the page knows", r.says("running", "kind", "release", "failed"), "A broken - v5")
        x.eq(f"{broken}: the failed version is not offered", r.previous("--write")[0], 1)
        r.upgrade("v6", False)
        r.up()
        x.eq(f"{broken}: the next update takes the same slot", r.says("running", "kind", "release", "failed"), "B openwrt v4 -")

    # agreed to, but it stopped before it erased anything: whole, and not to be taken at night
    r = x.kept()
    for v in ("v2", "v3"):
        r.upgrade(v)
        r.up()
    stock = part(r, 2)
    for when in ("before the RAM disk", "before the first erase"):
        if when == "before the RAM disk":
            r.order(x.pack / "v4.bin")
            r.sh("-c", f"g2425g-slots begin {x.pack}/v4.bin")
            x.has("the update into slot A has begun", (r.t / "ubi/log/0-logs/g2425g/updates").read_text(), "trying=A v4")
        else:
            r.sh("-c", f"printf 'not a tar' > {r.t}/r/tmp/sysupgrade.tgz; echo A > {r.t}/r/tmp/g2425g-other-slot; g2425g-slots write {x.pack}/v4.bin")
            x.has("the settings are damaged: it says so", r.out, "can't be unpacked")
        r.up()
        x.eq(f"stopped {when}: still the Nokia firmware", (r.running, r.says("kind", "failed"), part(r, 2) == stock), ("B", "stock -", True))
        r.upgrade("v5", False)
        r.up()
        x.eq(f"stopped {when}: an automatic update leaves it alone", (r.running, r.says("kind"), part(r, 2) == stock), ("B", "stock", True))
    r.upgrade("v6", True)
    r.up()
    x.eq("a new yes: into slot A", r.says("running", "kind", "release"), "A openwrt v5")

    # the first replacement fails: the Nokia firmware is gone, and never called a way back
    r = x.kept()
    for v in ("v2", "v3"):
        r.upgrade(v)
        r.up()
    r.upgrade("v4", True)
    (r.t / "sick").touch()
    r.boot()
    r.healthy()
    (r.t / "sick").unlink()
    r.up()
    x.eq("the first update into slot A fails", r.says("running", "kind", "failed"), "B broken v4")
    rc, out = r.check("old")
    x.eq("an older release would have no way back: refused", rc, 74)
    x.has("and says so", out, "no way back")
    r.upgrade("v5")
    r.up()
    x.eq("a current one goes there without a new question", r.says("running", "kind", "release"), "A openwrt v3")

    # the version before, and it fails
    r.previous("--write")
    (r.t / "sick").touch()
    r.boot()
    r.healthy()
    (r.t / "sick").unlink()
    r.up()
    x.eq("the version before no longer works", r.says("running", "kind", "failed"), "A broken v3")

    r = x.both()
    for n in range(9):
        r.boot()
    x.eq("nine starts without a healthy one: the other slot, which is whole", (r.running, r.rec()[:2]), ("B", [1, 1]))
    r.healthy()
    x.eq("and it stays there", (r.rec()[:2], r.says("running", "kind", "release")), ([1, 1], "B openwrt v4"))


def t_store(x):
    r = x.both()
    fw = r.t / "r/lib/firmware"
    shutil.rmtree(fw, ignore_errors=True)
    shutil.rmtree(r.t / "ubi/A/1-rootfs_data/upper")
    r.up()
    rc, out = r.sh("-c", "g2425g-dxs-extract")
    x.eq("after a factory reset the files are not in the flash any more", rc, 2)
    rc, out = r.sh("-c", "g2425g-slots voice-restore")
    x.eq("but in the copy", (rc, (fw / "airoha-voice/DXS").exists()), (0, True))
    x.eq("nothing stays mounted", (r.t / "mounts").read_text(), "")
    # g2425g-logs has the volume mounted: use that, and leave it mounted
    r.sh("-c", f"ubiattach -m {MTD['log']}; mkdir {r.t}/r/tmp/logs; mount -t ubifs ubi1:logs {r.t}/r/tmp/logs")
    n = (r.t / "mounts").read_text()
    r.sh("-c", "g2425g-slots started")
    x.eq("the log's mount is used and stays", ((r.t / "mounts").read_text(), len(n.splitlines())), (n, 1))

    r = x.both()
    r.upgrade("v5")
    r.up()
    (r.t / "fail-first").touch()
    r.upgrade("v6")
    x.has("the first page is missing: it says so and goes on", r.out, "DO NOT UNPLUG")
    x.eq("until it is there", (r.up(), r.running), ("v6", "A"))
    # the small volume for credentials
    (r.t / "ubi/A/9-provisioning").write_bytes(b'{"x":1}'.ljust(4096, b"\0"))
    r.boot()
    r.healthy()
    r.upgrade("v7")
    p = [v for v in (r.t / "ubi/B").iterdir() if v.name.endswith("-provisioning")]
    x.eq("the provisioning volume comes along", [v.read_bytes()[:7] for v in p], [b'{"x":1}'])


# ---- a power cut at every step -------------------------------------------------------

def setting(x, name):
    """(router, what to run, releases that may come up, the phases' names)"""
    if name == "into A":      # over the Nokia firmware
        r = x.kept()
        for v in ("v2", "v3"):
            r.upgrade(v)
            r.up()
        return r, "v4", {"v3", "v4"}
    r = x.both()
    if name == "into B":
        return r, "v5", {"v4", "v5"}
    r.upgrade("v5")
    r.up()
    if name == "previous":
        return r, None, {"v4", "v5"}
    return r, "v6", {"v5", "v6"}    # "into A again"


def one_cut(a):
    """runs in a worker: copy the router, cut at step n, switch on again"""
    src, work, pack, name, what, n, full, start = a
    x = Tests(work, pack)
    d = work / f"cut-{name.replace(' ', '-')}-{what}-{n}"
    shutil.rmtree(d, ignore_errors=True)
    r, img, ok = src
    r = r.copy(d)
    try:
        if start:   # in the kernel: the steps before it are done in this copy
            r.sh("-c", f"g2425g-kernelwrite {d}/r/tmp/g2425g-kernel.hdr2 --slot {'A' if r.running == 'B' else 'B'} --write", cut=n - start)
        elif what == "confirm":
            r.healthy(cut=n)
        elif img:
            r.upgrade(img, True, cut=n)
        else:
            r.previous("--write", cut=n)
        if not r.cut:
            return n, "not cut", None, None
        with (d / "dev/mtd2").open("rb") as f:
            dead = struct.unpack_from("<I", f.read(0x80), 0x7c)[0] != LOAD
        rel = r.boot()
        if rel is None:
            return n, "DEAD" if dead else "DEAD WITHOUT A REASON", None, r.rec()
        if rel not in ok:
            return n, f"came up with {rel}", None, None
        if full:
            r.healthy()
            s = r.status()
            i = "AB".index(r.running)
            if r.rec()[:2] != [i, i] or (r.t / "r/etc/g2425g-commit-pending").exists():
                return n, f"{rel} in slot {r.running} not settled: {r.rec()} {s}\n{r.out}\n{(d / 'log').read_text()[-600:]}", None, None
            if s["kind"] == "openwrt" and not r.image(s["other"])[1]:
                return n, f"offers a broken slot {s['other']} as the way back: {s}", None, None
            if s["kind"] == "stock" and r.image("A") != ("stock", True):
                return n, f"takes slot A for the Nokia firmware: {s} {r.image('A')}", None, None
            # and the next update works
            r.upgrade("v9", True)
            if r.up() != "v9":
                return n, f"the next update does not work after {rel}: {r.out}", None, None
        return n, None, rel, r.starts
    finally:
        shutil.rmtree(d, ignore_errors=True)


def cuts(x, name, jobs):
    for what in ("write", "confirm"):
        r, img, ok = setting(x, name)
        if what == "confirm":
            r.upgrade(img, True) if img else r.previous("--write")
            r.boot()
        # a run to the end, for the number of steps
        x.n += 1
        whole = r.copy(x.work / f"r{x.n}")
        whole.healthy() if what == "confirm" else whole.upgrade(img, True) if img else whole.previous("--write")
        last = whole.steps
        first, end = map(int, (whole.t / "kernel-steps").read_text().split()) if what == "write" and img else (last, 0)
        shutil.rmtree(whole.t)
        ready = r
        if end:
            x.n += 1
            ready = r.copy(x.work / f"r{x.n}")
            ready.upgrade(img, True, cut=first)
        # all that follows for the first and last steps and every 13th between
        todo = []
        for n in range(1, last + 1):
            k = first < n <= end
            todo.append(((ready if k else r, img, ok), x.work, x.pack, name, what, n, n <= 16 or n > last - 16 or n % 13 == 0, first if k else 0))
        with ProcessPoolExecutor(jobs, multiprocessing.get_context("fork")) as ex:
            res = list(ex.map(one_cut, todo, chunksize=2))
        wrong = [(n, bad) for n, bad, *_ in res if bad and bad != "DEAD"]
        dead = [n for n, bad, *_ in res if bad == "DEAD"]
        x.eq(f"{name}, {what}: {last} cuts, each comes up with a whole version", wrong[:3], [])
        if what == "write" and name.startswith("into A"):
            x.eq(f"{name}, {what}: but for slot A's first page (its block half erased, and erased)",
                 (len(dead), dead[-1] - dead[0] if dead else None), (2, 1))
        else:
            x.eq(f"{name}, {what}: none that only a serial cable would help", dead, [])
        x.eq(f"{name}, {what}: never more than one pull of the plug", max([s for *_, s in res if isinstance(s, int)], default=0) <= 2, True)
        x.res.append((True, f"{name}, {what}: {sum(1 for *_, rel, s in res if rel == (img or 'v4'))} came up with the new version, "
                            f"{sum(1 for *_, s in res if s == 2)} needed the plug pulled once"))


def main():
    if sys.argv[1] == "pack":
        pack = pathlib.Path(sys.argv[2])
        # most of the time goes into starting these
        py_compile.compile(str(HERE / "standins.py"), str(pack / "standins.pyc"), doraise=True)
        m = fixture()
        m.stock(str(pack / "stock"), ["--kernel-len", "0x20000", "--rootfs-len", "0x20000", "--bootram-size", "0x4000"])
        m.stock(str(pack / "stock415"), ["--kernel-len", "0x20000", "--rootfs-len", "0x20000", "--bootram-size", "0x4000",
                                         "--slot-size", "0x2980000", "--slot-b", "0x2a00000"])
        # the Nokia firmware's root filesystem goes on where OpenWrt's UBI starts
        for n in ("stock", "stock415"):
            with (pack / n).open("r+b") as f:
                f.seek(UBI)
                f.write(random.Random(n).randbytes(2048))
        for i in range(1, 10):
            make_image(pack / f"v{i}.bin", f"v{i}")
            make_image(pack / f"b{i}.bin", f"v{i}", big=True)
        make_image(pack / "old.bin", "old", ab=False)
        make_image(pack / "old2.bin", "old2", ab=False)
        return
    work, pack, name = pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3]), sys.argv[4]
    work.mkdir()
    x = Tests(work, pack)
    try:
        if name.startswith("cut:"):
            cuts(x, name[4:], int(os.environ.get("JOBS", "4")))
        else:
            globals()["t_" + name](x)
    finally:
        for ok, what in x.res:
            print("PASS" if ok else "FAIL", what)


if __name__ == "__main__":
    main()
