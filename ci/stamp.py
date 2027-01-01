#!/usr/bin/env python3
"""Pin a release into the installer templates.

usage: stamp.py DIST RELEASE BASE_URL FACTORY_NAME FACTORY_415M_NAME TOOL...

DIST holds the release files: the static tools TOOL... (ci/build.sh TOOLS:
slotcompose slotwrite bootflag) and the factory images: FACTORY_NAME, and
FACTORY_415M_NAME for the G-2425G-A with 41.5 MiB slots. Writes, in this
order:

  DIST/install.sh          installer/install.sh with RELEASE, BASE_URL, the
                           factory names and sizes, and the SHA-256 of every
                           file it downloads
  DIST/install-from-pc.sh  installer/install-from-pc.sh with the same pins
                           plus the SHA-256 of the stamped install.sh
  DIST/install-from-pc.ps1 the same for Windows (PowerShell)

and prints the SHA-256 of install.sh. Refuses if a placeholder is left.
"""
import hashlib, os, re, sys

TOP = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def sha(p):
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def stamp(src, dst, values):
    s = open(src).read()
    for k, v in values.items():
        if not re.fullmatch(r"[A-Za-z0-9._:/+-]+", v):
            sys.exit(f"stamp: refusing value for {k}: {v!r}")
        s = s.replace(f"@{k}@", v)
    left = re.findall(r"'@[A-Za-z0-9_]+@'", s)
    if left:
        sys.exit(f"stamp: {dst}: placeholders left: {sorted(set(left))}")
    with open(dst, "w") as f:
        f.write(s)
    os.chmod(dst, 0o755)


def main(dist, release, base_url, factory, factory_415m, *tools):
    files = [*tools, factory, factory_415m]
    for f in files:
        if not os.path.isfile(os.path.join(dist, f)):
            sys.exit(f"stamp: {dist}/{f} missing")
    v = {
        "RELEASE": release,
        # the Cortex version in the images (ci/build.sh cortex_version)
        "CORTEX": os.environ.get("CORTEX", "unknown"),
        "BASE_URL": base_url.rstrip("/"),
        "FACTORY": factory,
        "SIZE_factory": str(os.path.getsize(os.path.join(dist, factory))),
        "SHA256_factory": sha(os.path.join(dist, factory)),
        "FACTORY_415M": factory_415m,
        "SIZE_factory_415m": str(os.path.getsize(os.path.join(dist, factory_415m))),
        "SHA256_factory_415m": sha(os.path.join(dist, factory_415m)),
    }
    for t in tools:
        v[f"SHA256_{t}"] = sha(os.path.join(dist, t))
    inst = os.path.join(dist, "install.sh")
    stamp(os.path.join(TOP, "installer", "install.sh"), inst, v)
    v["SHA256_install"] = sha(inst)
    stamp(os.path.join(TOP, "installer", "install-from-pc.sh"),
          os.path.join(dist, "install-from-pc.sh"), v)
    stamp(os.path.join(TOP, "installer", "install-from-pc.ps1"),
          os.path.join(dist, "install-from-pc.ps1"), v)
    print(v["SHA256_install"])


if __name__ == "__main__":
    if len(sys.argv) < 7:
        sys.exit(__doc__)
    main(*sys.argv[1:])
