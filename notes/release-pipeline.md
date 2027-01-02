# Release pipeline: design decisions

> Since 2026-12-23 each router has its own repository, and the workflows are
> `build-child.yml` and `promote-child.yml` here, called by the child's
> `release.yml`. A change on `main` here makes the tag and the pre-release;
> nobody pushes tags by hand. Signing, the promote check and the README pull
> request work as described below.

The owner was away when this was built (2026-12-01), so the choices are recorded here.

## Pieces

| Piece | Where | What |
|---|---|---|
| on-box composer | `tools/flash/slotcompose.c`, `lzmadec.c` | C twin of `compose-slot.py` + `add-bootram.py`: reads the factory image and the bootram trailer from slot A (read-only), runs the same checks, writes the slot-B image. Byte-identical output; tested against the Python on synthetic and real images (`test-compose.sh`) |
| installer | `installer/install.sh` | busybox 1.16 ash; preflight, pinned downloads, compose, slotwrite dry run then write, `bootflag oneshot-slot1`, prints the old flag block, reboots |
| offline helper | `installer/install-from-pc.sh` | PC downloads over TLS, verifies, serves the bundle over HTTP on the LAN, prints a hash-pinned line for the stock shell, optionally runs it over SSH |
| stamping | `ci/stamp.py` | writes release name, base URL, factory size and every SHA-256 into the two scripts; refuses if a placeholder is left |
| build | `ci/build.sh` | prepare / toolchain / image / bundle / readme, plus lint, check, base, tckey, notes; same script in Actions and locally |
| drift checks | `ci/build.sh lint`, `ci/test-lint.sh` | lint runs at the start of prepare and on its own; `ci/test-lint.sh` (CI host tests) breaks one thing at a time in a scratch tree and expects lint, the dev-key check or the image check (`check` stage, on fixture images) to fail |
| the kernel's questions | `ci/kernel-asks.sh` | after the downloads and before the toolchain: names every kernel option that a package opens and nobody answers. By hand, in a few seconds, on any tree after prepare: `ci/kernel-asks.sh <openwrt>` |
| CI | `.github/workflows/release.yml` | two jobs. **build** (`contents: read`, checkout with `persist-credentials: false`): host tests, prepare, toolchain, image, bundle; uploads the checked `dist/` as an artifact. **publish** (`v*` tags only, `needs: build`, `contents: write`): downloads that artifact, `sha256sum -c SHA256SUMS`, refuses any listed name that is not a plain file name, uploads exactly those files plus SHA256SUMS **as a pre-release** (boxes are not offered it yet), then opens a pull request with the README one-liner (`readme/<tag>`). push to `main` (except README/`notes/`-only pushes): build only (artifact), which keeps the caches in main's scope where every tag run can restore them (caches saved on a tag ref are invisible to the next tag); `workflow_dispatch`: build only (artifact); with `promote=TAG`: check the release signature (`tools/release/check.sh` from the dispatched ref, with all tags fetched) against the keys of the firmware at TAG and of the current latest release, then mark that release latest. Only `GITHUB_TOKEN` |
| release signature | `tools/release/` | `keygen.sh` (once: the owner's Ed25519 and ML-DSA-65 key pairs), `sign.sh TAG` (owner's PC: signs the release's SHA256SUMS, uploads SHA256SUMS.sig), `verify.sh` (the check the box's `cortex-sigverify` does), `check.sh TAG` (the promote job's check); `lib.sh` holds the format. Host test: `tools/test/release-sign/test.sh` |
| Keep / Return | `configs/files/usr/share/rpcd/ucode/g2425g-slot.uc` + ACL; `luci-app-cortex` `cortex/slot.js` | rpcd object `g2425g.slot` (status, keep, revert, keepalive), dry run unless `dry_run: false`; Firmware tab in Settings > System and a dashboard banner during a trial boot |
| upgrade during a trial | `openwrt-patches/0007` `platform.sh` `g2425g_check_slot`; test `tools/test/upgrade-on-trial/test.sh` | sysupgrade's image check runs `g2425g-bootflag trial-slot1` without `--write` and refuses (not even `-F` forces it) when that refuses: slot B not committed yet, or a flag record it cannot work with. `sysupgrade -T`, LuCI, the web UI's updater and procd all go through this check |

## Cortex releases (no restart)

The web UI and its services (luci-cortex without its kernel module) also come
as releases of their own, in the luci-cortex repository. Routers install them
without a restart; the firmware still has them in the image.

- **Where.** `ci/cortex.sh` (bundle, version, manifest) and
  `.github/workflows/build-cortex.yml`, called by luci-cortex's `cortex.yml`.
  They are not in the routers' repositories, because older firmware takes the
  latest release there for a firmware.
- **One bundle per processor** (`cortex-<arch>.tar`), not per router: the
  packages are the same. Files of one router (`device/files`) that replace a
  Cortex file are put back after an update (`/lib/cortex/own-files`).
- **Version** `1.<commits of luci-cortex>.<commits of its patches here>`. It
  goes up by itself, also in the firmware, so a router can tell which is newer.
- **Needs firmware X or newer** is worked out. luci-cortex's
  `packages/cortex-update/needs.tsv` names the level of everything its code
  uses, and its `tools/needs.py` stops the build for a module, rpcd object or
  package that is not listed. The firmware's level is `LEVEL` in
  `configs/files/lib/cortex/base`. `ci/cortex.sh floors` finds each router's
  first release with that level.
- **Signing and promoting** are as for a firmware: `tools/release/sign.sh
  --cortex TAG`, then luci-cortex's `cortex.yml` with `promote=TAG`. The check
  asks for the keys of the last Cortex and of every router's latest firmware.
- **On the router** `cortex-update` saves the old files first
  (`/lib/cortex/undo`), and goes back when the new ones do not answer.
  `/etc/init.d/cortex-recover` does the same after a power cut.

## Decisions

- **Release signature (2026-12-10).** Before this, a firmware update was
  checked only against the SHA256SUMS of the same GitHub release: whoever
  controlled the GitHub account or CI could ship firmware every box would
  take. Now the owner signs SHA256SUMS on his PC with two keys that never
  touch GitHub: Ed25519 (classical) and ML-DSA-65 (post-quantum, FIPS 204).
  A box (cortex-update with `cortex-sigverify`, luci-cortex) accepts a
  signature only when **both** verify, so it stays safe if either algorithm
  is broken. The file is `SHA256SUMS.sig`, format v1 (`tools/release/lib.sh`):
  a header line `g2425g-signature v1`, then one `<alg> <keyid> <base64>`
  line per signature. Lines of other algorithms are ignored, so a later
  release can add e.g. SLH-DSA without breaking older boxes; lines naming
  an untrusted key are ignored, so keys can be rotated by signing with old
  and new keys for a while (below). The keys the box trusts live in
  luci-cortex (`packages/cortex-update/files/keys`, named
  `<alg>-<keyid>.pem`), not in this repository: `check.sh` fetches them at
  the cortex pin of a tag's `configs/feeds.conf`. The asset name has one
  home, `ci/build.sh` `SIG_ASSET`, checked against update.uc `SIG`; the
  format's header, size limits (`SIG_MAX`, `DATA_MAX`) and algorithm table
  (names, OpenSSL names, signature lengths) are checked against
  `cortex-sigverify.c` (both skipped, with a note, for a cortex pin from
  before signatures).
- **Two key sets at promote.** The boxes offered a new release are the ones
  on the release that is latest now, and they check it with *their* keys.
  So `check.sh TAG` needs the signature to verify under the keys of the
  firmware at TAG (they check the release after it) **and** under the keys
  of the current latest release (they check this one). Checking only TAG's
  keys would let a key change lock every box in the field out of updates.
  The second check is skipped, with a note, while the latest release is from
  before signatures (those boxes check none).
- **Key rotation.** `tools/release/keygen.sh NAME` makes new pairs next to
  the old ones (`<stem>-NAME.key.pem`, `.pub.pem`); `sign.sh` signs with
  every pair in the key directory, one line each. Order: (1) make the new
  pairs; (2) add the new public keys to luci-cortex, keep the old ones, bump
  `configs/feeds.conf`; (3) release and sign with old and new keys; (4) only
  once that release is latest (boxes trust both), drop the old public keys
  in luci-cortex and release again, still signed by both; (5) after that
  release is latest, move the old pairs out of the key directory. The
  promote check refuses any step taken too early.
- **Rolling back "latest".** A release from before signatures (every tag up
  to v2026.12.31) has no `SHA256SUMS.sig`, so the promote job refuses it.
  Pointing latest back at one is a deliberate owner step by hand:
  `gh release edit <tag> --prerelease=false --latest`. Boxes never
  downgrade (cortex-update does not offer a version older than the one
  installed); it only changes what new installs get. For a signed
  older release, `gh workflow run release.yml -f promote=<tag>` works,
  since the job runs the dispatched ref's tools.
- **Merge order.** This needs the luci-cortex keys in the pinned feed: a
  tag whose cortex pin has no `packages/cortex-update/files/keys` stays a
  pre-release the promote job refuses. Merge the luci-cortex signature
  change first, bump `configs/feeds.conf`, then tag.
- **Release order.** Tag → CI builds and publishes a **pre-release** (the
  box asks GitHub for `/releases/latest`, which never returns a pre-release,
  so no box sees it) → the owner runs `tools/release/sign.sh <tag>` on his
  PC (it checks the new signature before and after the upload) → the owner
  runs `gh workflow run release.yml -f promote=<tag>`; the promote job
  runs `tools/release/check.sh <tag>`, and only marks the release latest
  when SHA256SUMS.sig verifies under the keys that firmware trusts and the
  keys the boxes on the current latest release trust. Then merge the `readme/<tag>` pull request. GitHub's
  ubuntu-24.04 runners have OpenSSL 3.0 (no ML-DSA), so `check.sh` and the
  host test run in a digest-pinned Alpine 3.22 container (OpenSSL 3.5,
  `lib.sh` `OPENSSL_IMAGE`) there. The owner's PC needs OpenSSL 3.5 or later.

- **Trust anchor.** The one-line command pins `install.sh` by SHA-256; `install.sh`
  pins every other file. The stock curl has no CA bundle, hence `-k`; integrity comes
  from the hashes, not TLS. The offline helper downloads with TLS on the PC and
  serves plain HTTP on the LAN for the same reason.
- **Flag block output.** Stock busybox 1.16 has no `base64` applet, but has
  `uuencode -m`, so the installer prints `gzip | uuencode -m` (`begin-base64 … ====`)
  and falls back to `base64` if uuencode is missing.
- **busybox `sha256sum -c`** in 1.16 needs two spaces between hash and name; the
  one-liner uses two. Newer busyboxes and coreutils accept one as well.
- **Flavour switch at runtime, fixed at build time.** `/lib/g2425g/flavour.sh` says
  `dev` when the read-only image carries a non-empty
  `etc/dropbear/authorized_keys`, else `release`. The owner's builds (key present)
  behave exactly as before. Release: LAN .254/24 with DHCP on, RA as stock
  OpenWrt, WiFi on (WPA2, the label's serial as password), dropbear :22 with password logins, no preinit SSH, rc.local
  does not restart one, dead-man 15 min (dev: 10). A password-enabled preinit
  dropbear is never started: preinit sees only the ROM shadow (empty root password).
- **Release overlay.** `ci/build.sh` copies `configs/files` without
  `authorized_keys` instead of symlinking it, and refuses to replace a `files` it did
  not create unless `FORCE_FILES=1` (then it is moved to `files.ci-saved`).
- **Modules dropped in release.** `=m` packages (Asterisk and its libraries) are not in
  the image, so CI does not build them; `ci/build.sh` proves the `=y` set is unchanged
  after dropping them. `g2425g-dxs-firmware` (the owner's MaxLinear blobs) is not even
  linked into a release tree.
- **Feeds pinned** in `configs/feeds.conf` to the revisions of the owner's tree,
  through the GitHub mirrors.
- **One kernel for all routers with a chip.** OpenWrt makes the kernel's options from the
  packages that are selected, built (`=m`) or in the image (`=y`) alike. So each
  router's `.config` has the modules of all of them, its own as `=y` and the others' as
  `=m`, and the kernel is the same. The image check looks that none of the `=m` ones is
  in the image: a router never has the laser driver of another board.
  A router's own patches are not commits in the OpenWrt tree, only changes of its files:
  the version and the dates that go into the kernel and the packages come from the last
  commit. `prepare` takes the patches of the router before out and puts the next ones
  in, and refuses a tree with anybody else's changes. After that, `make` has only the
  board files, the root filesystem and the image to do.
- **The built tree on GitHub.** `image.yml` keeps it as an artifact of its run, for 7
  days. A router's build finds it by the parent commit and a hash of what goes into it, checks that
  `image.yml` on main of this repository made it, and the sum GitHub has for it, and
  else builds everything itself and says why. Artifacts are public, so the key that
  signs the packages does not go in: each router's build makes a key of its own, as before.
- **CI caches** `dl/` and `staging_dir/{host,toolchain-*}`, keyed on the OpenWrt base,
  the patches and the `.config` hash; after a restore `ci/build.sh restored` gives the
  stamp files one new time, so OpenWrt does not rebuild tools and toolchain (its
  timestamp check compares stamps with the freshly checked-out sources). The toolchain
  stage asks for OpenWrt's stamp of the finished toolchain: `tools/install` and
  `toolchain/install` look for `build_dir/`, which is not in the cache, and built
  everything again on every run until 2027-01-02. The toolchain cache is saved right after the
  toolchain step, so a failed image build still leaves a warm cache.
- **Run time** on a 4-core `ubuntu-24.04` runner: estimated ~2.5–3 h cold (tools
  ~25 min, toolchain ~40 min, kernel + packages + LuCI ~90 min), ~1–1.5 h warm. The
  job timeout is 340 min. Not yet measured: the workflow has never run.
- **README one-liners.** The hash changes with every release, so the README block
  between the `one-liner` markers shows the shape; `ci/build.sh readme` stamps the
  real lines for a release. The workflow's publish job runs it after the release is
  out, pushes the README commit to a `readme/<tag>` branch and opens a pull
  request for it (main is protected; the only step with a push token; a
  failure there does not fail the release). The release notes always carry the
  real lines.
- **Derived values, not literals.** The slot geometry (kernel maximum
  `HDR2_MAX_KERNEL`, the UBI offset `UBI_OFF`, 0x700000 until common.h has it) comes
  from `tools/flash/common.h`; the dead-man minutes come from the single
  `= release ] && LIMIT=N` line in `sbin/g2425g-deadman` (exactly one such line, N
  whole minutes in seconds). The release notes print these values, and lint fails
  when `install.sh` or `README.md` disagree with them.
- **Dev builds need a key.** `FLAVOUR=dev` without
  `configs/files/etc/dropbear/authorized_keys` fails at the start of prepare, before
  the tree or the files overlay is touched, and again in the image check: such an
  image is stamped dev but boots as release (no early SSH).
- **Keep / Return backend** is a ucode rpcd plugin calling `g2425g-bootflag`
  (`commit-slot1` / `commit-slot0`), saving the old block under
  `/root/g2425g-flag-save/<date>-keep|revert`. Keep also stops the dead-man and clears
  `/etc/g2425g-commit-pending`. Return reboots 3 s after the flag write, detached from
  rpcd. "More time" touches `/tmp/keepalive`; the dead-man writes
  `/tmp/deadman.state` (`<epoch> <window>`) for the countdown.
- **Git history.** Local `main` still has the pre-public history; the public README
  commit (29767a1 on origin/main) was cherry-picked onto it (same patch-id) so the
  README could be extended. `git rebase --onto origin/main <old-root> main` drops it.

## Tested / not tested

- Host: `tools/flash/test.sh` (incl. `test-compose.sh`), `installer/test.sh` under
  busybox 1.16 (the stock version), 1.38 and plain sh; one end-to-end run of the
  release `install.sh` with the real factory image and a real slot-A backup copy
  (host-built tools, file-backed partitions).
- Box (OpenWrt, slot B committed): the rpcd plugin's status and dry runs; the UI
  against the live box with the repo's view files served by request interception and
  `g2425g.slot` stubbed in the browser (keep/revert never reached the box).
- **Not tested:** the static MIPS tools inside `install.sh` on a real stock box; a
  release image booting; the GitHub workflow itself (never run).
