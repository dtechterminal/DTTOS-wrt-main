#!/usr/bin/env bash
# ci/test-lint.sh - offline tests for the ci/build.sh drift checks
# (stages lint and base). Each case copies the files the checks read into
# a scratch tree, breaks one thing and expects the lint to fail.
set -euo pipefail
# Each case names its own RELEASE. On a tag build CI also sets
# GITHUB_REF_TYPE=tag, which makes build.sh treat RELEASE=test as a
# release tag (check_release_tag): the v2026.12.31 build failed 11 cases
# that way. The scratch builds are not that tag build.
# release.yml also sets OPENWRT_DIR (the job's real tree) for every step:
# the lint cases read the scratch tree's ./openwrt (build.sh's default), so
# the v2026.12.33 build checked the real feeds.conf.default and failed the
# two "upstream adds/drops a feed" cases. Cases that need a tree pass
# OPENWRT_DIR themselves.
unset GITHUB_REF_TYPE GITHUB_REF_NAME OPENWRT_DIR DEVICE_DIR

TOP=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

FILES="ci/build.sh ci/sqlite.sh tools/flash/common.h configs/files/sbin/g2425g-deadman
installer/install.sh installer/install-from-pc.ps1
configs/files/etc/uci-defaults/99-g2425g-slotb-test notes/release-pipeline.md configs/files/lib/g2425g/flavour.sh
packages/g2425g-voice/files/voice-paths.sh
configs/files/usr/share/rpcd/ucode/g2425g-slot.uc configs/files/etc/rc.local
configs/files/etc/init.d/g2425g-bootcount packages/g2425g-voice/files/g2425g-voice.run configs/files/usr/sbin/g2425g-slots
configs/g2425g-test.diffconfig configs/feeds.conf configs/debug.diffconfig ci/ssot.d/tls.tsv tools/release/lib.sh"

# the SSH key exchange list (name:SYMBOL pairs) as build.sh SSH_KEX has it,
# on one line or several
SSH_KEX_SRC=$(awk '/^SSH_KEX="/ { f = 1 } f { print } f && /[^=]"$/ { exit }' "$TOP/ci/build.sh")
SSH_KEX=$(eval "$SSH_KEX_SRC"; printf '%s' "$SSH_KEX")
[ -n "$SSH_KEX" ] || { echo "ci/test-lint.sh: no SSH_KEX in ci/build.sh" >&2; exit 1; }

# the post-quantum group name, from its one home in ci/build.sh
PQ=$(sed -n 's/^TLS_PQ_GROUP=//p' "$TOP/ci/build.sh")
[ -n "$PQ" ] || { echo "no TLS_PQ_GROUP in ci/build.sh"; exit 1; }

pass=0 fail=0
fresh() {
	rm -rf -- "$tmp/t"
	mkdir -p "$tmp/t"
	(cd "$TOP" && cp --parents $FILES openwrt-patches/*.patch "$tmp/t/")
	# the updater's names as the cortex feed's lib/cortex/update.uc has them
	cat >"$tmp/t/update.uc" <<'EOF'
export const BOARD = 'nokia,g-2425g';
export const ASSET = 'openwrt-econet-en7528-nokia_g-2425g-squashfs-sysupgrade.bin';
export const SUMS = 'SHA256SUMS';
export function asset(b, t) { }
export function parse_version(v) {
	const m = match(v ?? '', /^v([0-9]{1,9}(\.[0-9]{1,9}){0,5})$/);
}
EOF
	# and the release signature checker's format (luci-cortex cortex-sigverify.c)
	cat >"$tmp/t/sigverify.c" <<'EOF'
#define HEADER "g2425g-signature v1"
#define SIG_MAX 65536			/* the signature file */
#define DATA_MAX (1024 * 1024)		/* the signed file */
	[ALG_ED25519] = { "ed25519", "ED25519", 64 },
	[ALG_MLDSA65] = { "ml-dsa-65", "ML-DSA-65", 3309 },
EOF
	# and the notes heading as the feed's cortex/update.js has it
	printf '%s\n' "const NOTES_HEADING = \"## What's new\";" >"$tmp/t/update.js"
	# and luci-app-cortex's dependencies as the feed's Makefile has them
	printf '%s\n' 'LUCI_DEPENDS:=+luci-base +luci-theme-cortex +luci-proto-wireguard +luci-lib-uqr' \
		'LUCI_PKGARCH:=all' >"$tmp/t/app.mk"
	# and a cortex feed package with a curl call that pins nothing
	mkdir -p "$tmp/t/feed/packages/cortex-x/files" "$tmp/t/feed/packages/cortex-x/tests"
	printf '%s\n' "let args = [ 'curl', '-s', '--tlsv1.2', url ];" >"$tmp/t/feed/packages/cortex-x/files/x.uc"
}
# the Nokia's child repository: device.sh and the two pages lint reads
child() {
	mkdir -p "$tmp/t/child/device" "$tmp/t/child/notes"
	echo 'DEVICE=nokia_g-2425g' >"$tmp/t/child/device/device.sh"
	for f in README.md notes/install-guide.md; do
		echo 'Open https://192.168.1.254/ within 15 minutes.' >"$tmp/t/child/$f"
	done
	export DEVICE_DIR=$tmp/t/child/device
}
REL=test
lint() { CORTEX_SIGVERIFY_C=$tmp/t/sigverify.c CORTEX_FEED=$tmp/t/feed CORTEX_UPDATE_UC=$tmp/t/update.uc CORTEX_UPDATE_JS=$tmp/t/update.js CORTEX_APP_MK=$tmp/t/app.mk RELEASE=$REL "$tmp/t/ci/build.sh" lint >"$tmp/out" 2>&1; }
ok() { pass=$((pass + 1)); echo "ok   $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1"; sed 's/^/     /' "$tmp/out"; }
expect_pass() { if lint; then ok "$1"; else bad "$1"; fi; }
expect_fail() {
	if lint; then bad "$1 (lint passed)"
	elif grep -q -- "$2" "$tmp/out"; then ok "$1"
	else bad "$1 (wrong error)"; fi
}

fresh; expect_pass "unchanged tree"
[ "$(RELEASE=test "$tmp/t/ci/build.sh" base)" = "$(sed -n 's/^OPENWRT_BASE=//p' "$TOP/ci/build.sh")" ] &&
	ok "base prints OPENWRT_BASE" || { echo "base: wrong output" >"$tmp/out"; bad "base prints OPENWRT_BASE"; }

# a patch without its diff line applies, but prepare then refuses its own tree
fresh; f=$(ls "$tmp"/t/openwrt-patches/*.patch | tail -1); sed -i '0,/^diff --git /{/^diff --git /d}' "$f"
expect_fail "a kernel patch without its diff line" "$(basename "$f"): no \"diff --git\" line"

fresh; echo "export const SLOT_ORDER = '/tmp/g2425g-update';" >>"$tmp/t/update.uc"; expect_pass "the updater's note for the slots"
fresh; echo "export const SLOT_ORDER = '/tmp/g2425g-order';" >>"$tmp/t/update.uc"; expect_fail "the updater writes another note" 'is not the ORDER of g2425g-slots'

fresh; sed -i 's/LIMIT=900/LIMIT=1200/' "$tmp/t/configs/files/sbin/g2425g-deadman"
expect_fail "dead-man window changed, text not" '20 minutes'

fresh; sed -i 's/LIMIT=900/LIMIT=930/' "$tmp/t/configs/files/sbin/g2425g-deadman"
expect_fail "dead-man window not whole minutes" 'whole minutes'

fresh; sed -i 's|^#define UBI_OFF .*|#define UBI_OFF\t\t(7u << 20)|' "$tmp/t/tools/flash/common.h"
expect_pass "UBI_OFF in common.h, same value"

fresh; sed -i 's|^#define UBI_OFF .*|#define UBI_OFF\t\t(8u << 20)|' "$tmp/t/tools/flash/common.h"
expect_fail "UBI_OFF moved, installer not" 'UBI at 0x800000'

fresh; sed -i '/HDR2_MAX_KERNEL/d' "$tmp/t/tools/flash/common.h"
expect_fail "HDR2_MAX_KERNEL missing" 'no HDR2_MAX_KERNEL'

fresh; sed -i "s/^export const ASSET = '.*';/export const ASSET = 'other.bin';/" \
	"$tmp/t/update.uc"
expect_fail "updater ASSET renamed" "ASSET 'other.bin'"

fresh; sed -i "s/^export const BOARD = '.*';/export const BOARD = 'other,board';/" "$tmp/t/update.uc"
expect_fail "updater BOARD is not DEVICE" "BOARD 'other,board'"

fresh; sed -i "s/What's new/Changes/" "$tmp/t/update.js"
expect_fail "update.js notes heading drifted" "NOTES_HEADING '## Changes'"

fresh; sed -i 's/ +luci-proto-wireguard//' "$tmp/t/app.mk"
expect_fail "luci-app-cortex dropped the WireGuard dependency" 'LUCI_DEPENDS does not list +luci-proto-wireguard'

fresh; sed -i '/^CONFIG_PACKAGE_luci-proto-wireguard=y$/d' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "diffconfig dropped a package the UI needs" 'names luci-proto-wireguard for luci-app-cortex but does not select it'

fresh; sed -i '/^# luci-app-cortex depends:/d' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "diffconfig lost the UI dependency line" "no '# luci-app-cortex depends:' line"

# SSH key exchange: the diffconfig selects every SSH_KEX symbol (the PQ
# hybrids and the classical fallbacks)
fresh; sed -i '/^CONFIG_DROPBEAR_MLKEM768=y$/d' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "diffconfig dropped ML-KEM768 SSH key exchange" 'no CONFIG_DROPBEAR_MLKEM768=y'

fresh; sed -i 's/^CONFIG_DROPBEAR_SNTRUP761=y$/# CONFIG_DROPBEAR_SNTRUP761 is not set/' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "diffconfig turned sntrup761 SSH key exchange off" 'no CONFIG_DROPBEAR_SNTRUP761=y'

fresh; sed -i '/^CONFIG_DROPBEAR_CURVE25519=y$/d' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "diffconfig dropped the curve25519 fallback" 'no CONFIG_DROPBEAR_CURVE25519=y'

fresh; echo '# CONFIG_DROPBEAR_MLKEM768 is not set' >>"$tmp/t/configs/debug.diffconfig"
expect_fail "debug.diffconfig turned ML-KEM768 off" 'debug.diffconfig turns CONFIG_DROPBEAR_MLKEM768 off'

fresh; sed -i '/^CONFIG_DROPBEAR_DH_GROUP14_SHA256=y$/d' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "diffconfig dropped the group14 fallback" 'no CONFIG_DROPBEAR_DH_GROUP14_SHA256=y'

# kconfig keeps the last assignment: a later "off" wins over an earlier =y
fresh; echo '# CONFIG_DROPBEAR_MLKEM768 is not set' >>"$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "diffconfig turned ML-KEM768 off after selecting it" 'no CONFIG_DROPBEAR_MLKEM768=y'

fresh; echo 'CONFIG_DROPBEAR_SNTRUP761=y' >>"$tmp/t/configs/debug.diffconfig"
expect_pass "debug.diffconfig repeating a key exchange as =y"

fresh; printf '%s\n' 'CONFIG_DROPBEAR_MLKEM768=y' '# CONFIG_DROPBEAR_MLKEM768 is not set' >>"$tmp/t/configs/debug.diffconfig"
expect_fail "debug.diffconfig turned ML-KEM768 off after =y" 'debug.diffconfig turns CONFIG_DROPBEAR_MLKEM768 off'

fresh; printf '%s\n' '# CONFIG_DROPBEAR_CURVE25519 is not set' 'CONFIG_DROPBEAR_CURVE25519=y' >>"$tmp/t/configs/debug.diffconfig"
expect_pass "debug.diffconfig turning curve25519 back on"

# prepare runs the same check_ssh_kex on the .config after defconfig: run it
# (with build.sh's own SSH_KEX and die) on .config-shaped fixtures
kexcfg() {
	local c=$tmp/dotconfig k
	for k in $SSH_KEX; do echo "CONFIG_DROPBEAR_${k#*:}=y"; done >"$c"
	[ -z "${1:-}" ] || sed -i "s/^CONFIG_DROPBEAR_$1=y\$/# CONFIG_DROPBEAR_$1 is not set/" "$c"
	sed -i '1i CONFIG_PACKAGE_dropbear=y' "$c"
	bash -c "set -euo pipefail; $SSH_KEX_SRC
$(sed -n '/^die()/p; /^ssh_kex_last()/,/^}/p; /^check_ssh_kex()/,/^}/p' "$TOP/ci/build.sh")
check_ssh_kex '$c' 'the .config after defconfig'" >"$tmp/out" 2>&1
}
if kexcfg; then ok "prepare: .config with every key exchange"; else bad "prepare: .config with every key exchange"; fi
for k in $SSH_KEX; do
	if kexcfg "${k#*:}"; then bad "prepare: .config without ${k%%:*} (passed)"
	elif grep -q "no CONFIG_DROPBEAR_${k#*:}=y" "$tmp/out"; then ok "prepare: .config without ${k%%:*}"
	else bad "prepare: .config without ${k%%:*} (wrong error)"; fi
done

fresh; printf '%s\n' 'LUCI_DEPENDS:=+luci-base +luci-theme-cortex \' '	+luci-proto-wireguard \' '	+luci-lib-uqr' >"$tmp/t/app.mk"
expect_pass "LUCI_DEPENDS over continuation lines"

fresh; rm "$tmp/t/app.mk"
expect_pass "no cortex feed yet: lint leaves the UI depends to prepare"

fresh; REL=v2026.12.29; expect_pass "a v-tag release"
fresh; REL=v2026.12.29-rc1; expect_fail "a tag the updater refuses" "not a v-tag the updater accepts"
fresh; REL=vfoo; expect_fail "a tag without a version" "not a v-tag the updater accepts"
fresh; REL=v2026.12.29; sed -i 's|const m = match|const n = match|' "$tmp/t/update.uc"
expect_fail "parse_version regex not found" "no v-tag regex"
REL=test

fresh; sed -i 's/15 minutes/20 minutes/g' "$tmp/t/installer/install-from-pc.ps1"
expect_fail "dead-man text drifted in install-from-pc.ps1" 'install-from-pc.ps1 does not say "15 minutes"'

fresh; child; expect_pass "the Nokia's child: its pages agree"
fresh; child; sed -i 's/15 minutes/20 minutes/g' "$tmp/t/child/notes/install-guide.md"
expect_fail "dead-man text drifted in the child's install-guide.md" 'install-guide.md does not say "15 minutes"'
fresh; child; sed -i 's/192\.168\.1\.254/192.168.1.1/' "$tmp/t/child/README.md"
expect_fail "LAN address drifted in the child's README" 'README.md does not open https://192.168.1.254/'
unset DEVICE_DIR

fresh; sed -i 's/15 min dead-man/20 min dead-man/' "$tmp/t/configs/files/lib/g2425g/flavour.sh"
expect_fail "dead-man text drifted in flavour.sh" 'flavour.sh does not say "15 min dead-man"'

fresh; sed -i 's/dead-man 15 min/dead-man 20 min/' "$tmp/t/notes/release-pipeline.md"
expect_fail "dead-man text drifted in release-pipeline.md" 'release-pipeline.md does not say "dead-man 15 min"'

fresh; sed -i 's/^ADDON_KB=.*/ADDON_KB=lots/' "$tmp/t/packages/g2425g-voice/files/voice-paths.sh"
expect_fail "ADDON_KB not a number" 'no ADDON_KB=N line'

# TLS on OpenSSL (post-quantum key exchange): the diffconfig keeps every line
fresh; sed -i 's/^CONFIG_LIBCURL_OPENSSL=y$/CONFIG_LIBCURL_MBEDTLS=y/' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "libcurl back on mbedTLS" "lacks 'CONFIG_LIBCURL_OPENSSL=y'"
fresh; sed -i 's/^CONFIG_PACKAGE_libopenssl=y$/CONFIG_PACKAGE_libopenssl=m/' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "libopenssl back to the add-on" "lacks 'CONFIG_PACKAGE_libopenssl=y'"
fresh; sed -i '/^CONFIG_PACKAGE_libustream-openssl=y$/d' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "libustream-openssl dropped" "lacks 'CONFIG_PACKAGE_libustream-openssl=y'"
fresh; sed -i '/^# CONFIG_PACKAGE_libustream-mbedtls is not set$/d' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "libustream-mbedtls left to the target default" "lacks '# CONFIG_PACKAGE_libustream-mbedtls is not set'"
# and the cortex feed (most of the curl callers) pins no group or version
fresh; printf '%s\n' "push(args, '--curves', 'X25519');" >>"$tmp/t/feed/packages/cortex-x/files/x.uc"
expect_fail "cortex feed pins curl curves" 'the cortex feed pins TLS groups or versions'
fresh; printf '%s\n' "push(args, '--tls-max', '1.2');" >>"$tmp/t/feed/packages/cortex-x/files/x.uc"
expect_fail "cortex feed caps curl at TLS 1.2" 'the cortex feed pins TLS groups or versions'
fresh; printf '%s\n' "push(args, '--curves', 'X25519');" >"$tmp/t/feed/packages/cortex-x/tests/t.uc"
expect_pass "cortex feed tests may pin curves"

fresh; rm "$tmp/t/update.uc"
expect_pass "no cortex feed yet: lint leaves the updater names to prepare"

fresh; sed -i "s/^export const SUMS = '.*';/export const SUMS = 'sha256sums';/" \
	"$tmp/t/update.uc"
expect_fail "updater SUMS renamed" "SUMS 'sha256sums'"

# the release signature (update.uc SIG, SIG_MAX; cortex-sigverify.c)
sig_feed() { sed -i "/^export const SUMS = /a export const SIG = 'SHA256SUMS.sig';\nexport const SIG_MAX = 65536;" "$tmp/t/update.uc"; }
fresh; expect_pass "a feed without SIG (before release signatures)"
if grep -q "has no SIG" "$tmp/out"; then ok "no SIG: lint says it was not checked"; else bad "no SIG: lint says it was not checked"; fi
fresh; sig_feed; expect_pass "a feed with SIG and the same format"
fresh; sig_feed; sed -i "s/^export const SIG = '.*';/export const SIG = 'SHA256SUMS.asc';/" "$tmp/t/update.uc"
expect_fail "updater SIG renamed" "SIG 'SHA256SUMS.asc'"
fresh; sig_feed; sed -i "s/^export const SIG = '.*';/export const SIG = SIG_NAME;/" "$tmp/t/update.uc"
expect_fail "updater SIG not a plain string" "cannot read SIG"
fresh; sig_feed; sed -i 's/^export const SIG_MAX = .*/export const SIG_MAX = 4096;/' "$tmp/t/update.uc"
expect_fail "updater SIG_MAX drifted" "SIG_MAX 4096"
fresh; sig_feed; sed -i 's/signature v1/signature v2/' "$tmp/t/sigverify.c"
expect_fail "checker header drifted" "HEADER 'g2425g-signature v2'"
fresh; sig_feed; sed -i 's/^#define SIG_MAX .*/#define SIG_MAX 32768/' "$tmp/t/sigverify.c"
expect_fail "checker SIG_MAX drifted" "cortex-sigverify.c SIG_MAX '32768'"
fresh; sig_feed; sed -i '/ml-dsa-65/d' "$tmp/t/sigverify.c"
expect_fail "checker lost an algorithm" "does not check ml-dsa-65"
fresh; sig_feed; sed -i 's/^#define DATA_MAX .*/#define DATA_MAX (512 * 1024)/' "$tmp/t/sigverify.c"
expect_fail "checker DATA_MAX drifted" "DATA_MAX '(512 \* 1024)'"
fresh; sig_feed; sed -i 's/^#define DATA_MAX .*/#define DATA_MAX 1048576/' "$tmp/t/sigverify.c"
expect_pass "checker DATA_MAX as a plain number"
fresh; sig_feed; sed -i 's/"ML-DSA-65", 3309/"ML-DSA-65", 3293/' "$tmp/t/sigverify.c"
expect_fail "checker signature length drifted" "has ml-dsa-65 as"
fresh; sig_feed; sed -i 's/"ED25519", 64/"ED448", 64/' "$tmp/t/sigverify.c"
expect_fail "checker OpenSSL name drifted" "has ed25519 as"
fresh; sig_feed; rm "$tmp/t/sigverify.c"; expect_pass "a feed with SIG but no checker source: noted"

fresh; sed -i 's|/tmp/deadman.state|/tmp/deadman.st|g' "$tmp/t/configs/files/usr/share/rpcd/ucode/g2425g-slot.uc"
expect_fail "contract name drifted in g2425g-slot.uc" 'g2425g-slot.uc does not mention /tmp/deadman.state'

fresh; sed -i 's|/tmp/g2425g-boot-healthy|/tmp/boot-healthy|g' "$tmp/t/packages/g2425g-voice/files/g2425g-voice.run"
expect_fail "contract name drifted in g2425g-voice.run" 'g2425g-voice.run does not mention /tmp/g2425g-boot-healthy'

fresh; sed -i 's|/etc/g2425g-commit-pending|/etc/commit-pending|g' "$tmp/t"/openwrt-patches/*.patch
expect_fail "contract name gone from every patch" 'does not mention /etc/g2425g-commit-pending'

fresh; printf '# LIMIT=600 for dev\nLIMIT=1200\n' >>"$tmp/t/configs/files/sbin/g2425g-deadman"
expect_pass "later LIMIT= lines and comments ignored"

fresh; printf '[ "$x" = release ] && LIMIT=1200\n' >>"$tmp/t/configs/files/sbin/g2425g-deadman"
expect_fail "two release LIMIT lines" "exactly one"

fresh; sed -i 's/= release \] && LIMIT=900/= release ] \&\& LIMIT=$X/' "$tmp/t/configs/files/sbin/g2425g-deadman"
expect_fail "release LIMIT not numeric" 'not a number of seconds ($X)'

fresh; sed -i '/= release \] && LIMIT=/d' "$tmp/t/configs/files/sbin/g2425g-deadman"
expect_fail "release LIMIT line gone" "found 0"

# --- feeds that are not OpenWrt's stay out of the image's apk feed list ---
# (kconfig leaves a feed it is not told about on: CONFIG_FEED_<name> default y)
fresh; sed -i '/^# CONFIG_FEED_cortex is not set$/d' "$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "diffconfig no longer turns the cortex feed off" "want '# CONFIG_FEED_cortex is not set'"

# own_feeds_off: the same check prepare runs on .config after defconfig
fresh; echo 'CONFIG_FEED_cortex=y' >>"$tmp/t/configs/g2425g-test.diffconfig"
expect_fail "diffconfig has the cortex feed both off and on" "CONFIG_FEED_cortex is on"

fresh; echo 'src-git extra https://example.net/extra.git^deadbeefcafe' >>"$tmp/t/configs/feeds.conf"
expect_fail "a new feed of our own, not off in the diffconfig" "want '# CONFIG_FEED_extra is not set'"

# "ours" goes by feed name, not by URL: another repository under OpenWrt's
# GitHub is still not published on downloads.openwrt.org
fresh; echo 'src-git oldpackages https://github.com/openwrt/oldpackages.git^deadbeefcafe' >>"$tmp/t/configs/feeds.conf"
expect_fail "a feed downloads.openwrt.org does not publish, from OpenWrt's GitHub" "want '# CONFIG_FEED_oldpackages is not set'"

# and an upstream feed taken from git.openwrt.org instead stays in the list
fresh; sed -i 's|^src-git packages https://github.com/openwrt/packages.git|src-git packages https://git.openwrt.org/feed/packages.git|' "$tmp/t/configs/feeds.conf"
grep -q '^src-git packages https://git.openwrt.org/' "$tmp/t/configs/feeds.conf" &&
	expect_pass "an upstream feed from git.openwrt.org stays in the apk feed list" ||
	{ echo "sed did not change feeds.conf" >"$tmp/out"; bad "an upstream feed from git.openwrt.org stays in the apk feed list"; }

# OPENWRT_FEEDS against the tree's feeds.conf.default (lint checks it when
# the tree is there; a fixture of the upstream file here)
fdefault() {
	mkdir -p "$tmp/t/openwrt"
	cat >"$tmp/t/openwrt/feeds.conf.default" <<'EOF2'
src-git packages https://git.openwrt.org/feed/packages.git
src-git luci https://git.openwrt.org/project/luci.git
src-git routing https://git.openwrt.org/feed/routing.git
src-git telephony https://git.openwrt.org/feed/telephony.git
src-git video https://github.com/openwrt/video.git
#src-git targets https://github.com/openwrt/targets.git
EOF2
}
fresh; fdefault; expect_pass "OPENWRT_FEEDS matches the tree's feeds.conf.default"
fresh; fdefault; echo 'src-git extras https://git.openwrt.org/feed/extras.git' >>"$tmp/t/openwrt/feeds.conf.default"
expect_fail "upstream adds a feed that OPENWRT_FEEDS lacks" 'is not the feed list of'
fresh; fdefault; sed -i '/^src-git video /d' "$tmp/t/openwrt/feeds.conf.default"
expect_fail "upstream drops a feed that OPENWRT_FEEDS still has" 'is not the feed list of'

# --- FLAVOUR=dev needs a key, checked before prepare changes anything ---
run() { "$@" >"$tmp/out" 2>&1; }
ow=$tmp/ow
# OPENWRT_URL is a missing local path: a regression that gets past the key
# check fails at the clone instead of reaching the network
fresh; rm -rf -- "$ow"; mkdir -p "$ow"; ln -s ../configs/files "$ow/files"
if run env RELEASE=test FLAVOUR=dev OPENWRT_DIR="$ow" OPENWRT_URL="$tmp/none" "$tmp/t/ci/build.sh" prepare; then
	bad "dev prepare without authorized_keys (passed)"
elif grep -q 'FLAVOUR=dev needs configs/files/etc/dropbear/authorized_keys' "$tmp/out" &&
	[ "$(readlink "$ow/files")" = ../configs/files ] && [ ! -e "$ow/.git" ]; then
	ok "dev prepare without authorized_keys fails before touching the tree"
else bad "dev prepare without authorized_keys (wrong error or tree touched)"; fi

# with a key the check passes and prepare goes on to the tree (an empty git
# repo here, so it stops at the base-commit check: no network)
fresh; rm -rf -- "$ow"; mkdir -p "$ow" "$tmp/t/configs/files/etc/dropbear"
echo 'ssh-ed25519 AAAAtest test' >"$tmp/t/configs/files/etc/dropbear/authorized_keys"
git init -q "$ow"
if run env RELEASE=test FLAVOUR=dev OPENWRT_DIR="$ow" "$tmp/t/ci/build.sh" prepare; then
	bad "dev prepare with authorized_keys (passed on an empty tree)"
elif grep -q 'does not contain the base commit' "$tmp/out"; then
	ok "dev prepare with authorized_keys gets past the key check"
else bad "dev prepare with authorized_keys (wrong error)"; fi

# autoconf (host tool) takes a RELEASE from its environment as its version
fresh; rm -rf -- "$ow"; mkdir -p "$ow"; : >"$ow/.config"
cat >"$ow/Makefile" <<'EOF'
T := $(CURDIR)/staging_dir/toolchain-x
download:
	@echo "make sees [$$RELEASE]"
val.TOOLCHAIN_DIR:
	@echo $(T)
$(T)/stamp/.toolchain_compile:
	@echo "make sees [$$RELEASE]"; echo "toolchain built"; mkdir -p $(@D) $(CURDIR)/staging_dir/host/stamp; touch $@ $(CURDIR)/staging_dir/host/stamp/.a
.PHONY: download val.TOOLCHAIN_DIR
EOF
printf '#!/bin/sh\n' >"$tmp/t/ci/kernel-asks.sh"; chmod +x "$tmp/t/ci/kernel-asks.sh"	# (test: tools/test/kernel-asks)
if run env RELEASE=dev-0123456789 OPENWRT_DIR="$ow" "$tmp/t/ci/build.sh" toolchain &&
	grep -qF 'make sees []' "$tmp/out" && ! grep -qF 'make sees [dev' "$tmp/out"; then
	ok "the release name stays out of the build's environment"
else bad "the release name stays out of the build's environment"; fi
# a finished toolchain from a cache is used, not built again
touch -d '2020-01-01' "$ow"/staging_dir/*/stamp/.*[a-z]
if run env RELEASE=test OPENWRT_DIR="$ow" "$tmp/t/ci/build.sh" restored toolchain && ! grep -q 'toolchain built' "$tmp/out" &&
	[ "$(stat -c %y "$ow"/staging_dir/*/stamp/.*[a-z] | sort -u | wc -l)" = 1 ] && [ -n "$(find "$ow/staging_dir/host/stamp" -name .a -mmin -5)" ]; then
	ok "a restored toolchain is not built again, and all its stamps have one new time"
else bad "a restored toolchain is not built again"; fi
rm -rf -- "$ow/staging_dir"
if run env RELEASE=test OPENWRT_DIR="$ow" "$tmp/t/ci/build.sh" restored; then bad "a restored toolchain that is not finished (passed)"
elif grep -q 'not a finished one' "$tmp/out"; then ok "a restored toolchain that is not finished is refused"
else bad "a restored toolchain that is not finished (wrong error)"; fi
# a kernel that would ask stops the build before the toolchain, not after it
printf '#!/bin/sh\necho CONFIG_X=n; exit 1\n' >"$tmp/t/ci/kernel-asks.sh"
if run env RELEASE=test OPENWRT_DIR="$ow" "$tmp/t/ci/build.sh" toolchain; then bad "an open kernel option (the build went on)"
elif grep -q '^CONFIG_X=n' "$tmp/out" && [ "$(grep -c 'make sees' "$tmp/out")" = 1 ]; then ok "an open kernel option stops the build before the toolchain"
else bad "an open kernel option (wrong error)"; fi

# --- check stage (check_image) on fixture images ---
if command -v mksquashfs >/dev/null && command -v unsquashfs >/dev/null; then
	DEV=nokia_g-2425g
	PFX=openwrt-econet-en7528-$DEV-squashfs
	# the key exchange names the image's dropbear must have: build.sh SSH_KEX
	KEX=$(for k in $SSH_KEX; do echo "${k%%:*}"; done)
	# the sysupgrade images of both flash layouts, from one root filesystem
	pack_sup() {
		local d
		for d in $DEV $DEV-415m; do
			mkdir -p "$tmp/sup/sysupgrade-$d"
			cp "$tmp/rootfs" "$tmp/sup/sysupgrade-$d/root"
			tar -C "$tmp/sup" -cf "$ow/bin/targets/econet/en7528/openwrt-econet-en7528-$d-squashfs-sysupgrade.bin" "sysupgrade-$d"
			rm -rf -- "$tmp/sup"
		done
	}
	# fixture FLAVOUR KEY(0/1) KERNEL_LEN UBI(0/1) [KEX name left out of dropbear]
	# [FEEDS: the apk feed list's feed names, default OpenWrt ones; #name:
	# commented out; "none": no list] [TLS: openssl (default), mbedtls
	# (libcurl and ustream on mbedTLS) or nopq (libssl without ML-KEM)] [TLS: openssl (default),
	# mbedtls (libcurl and ustream on mbedTLS), nopq (OpenSSL without
	# ML-KEM as a real build has it: libssl still names the group in its
	# default list, libcrypto does not), nomlkem (the staged
	# configuration.h says OPENSSL_NO_ML_KEM) or nostaging (no staged
	# OpenSSL headers)]
	fixture() {
		local fl=$1 key=$2 kl=$3 ubi=$4 drop=${5:-} feeds=${6:-base luci packages} tls=${7:-openssl} r=$tmp/root bin=$ow/bin/targets/econet/en7528 f k
		fresh; rm -rf -- "$ow" "$r"
		mkdir -p "$bin" "$ow/staging_dir/host/bin" "$tmp/t/tools/flash/build/mipsel"
		ln -s "$(command -v unsquashfs)" "$ow/staging_dir/host/bin/unsquashfs4"
		printf 'bootflag fixture\n' >"$tmp/t/tools/flash/build/mipsel/bootflag"
		mkdir -p "$r/etc/dropbear" "$r/etc/uci-defaults" "$r/etc/rc.button" "$r/etc/init.d" "$r/etc/rc.wps" "$r/lib/preinit" "$r/lib/g2425g" "$r/sbin" \
			"$r/usr/sbin" "$r/usr/share/rpcd/ucode" "$r/usr/share/rpcd/acl.d" "$r/usr/libexec/g2425g-voice"
		for f in etc/uci-defaults/99-g2425g-slotb-test etc/uci-defaults/93-g2425g-apk-feeds lib/preinit/15_early_ssh sbin/g2425g-deadman \
			lib/g2425g/wifi.sh etc/rc.button/rfkill etc/rc.button/reset etc/rc.button/lights_toggle etc/rc.button/wps etc/rc.wps/40-wps_ap \
			usr/share/rpcd/ucode/g2425g-slot.uc usr/share/rpcd/acl.d/g2425g-slot.json \
			lib/preinit/82_g2425g_wifi_cal lib/g2425g/wifi-cal.sh etc/uci-defaults/95-g2425g-wifi-power usr/libexec/g2425g-voice/run usr/sbin/ubiattach usr/sbin/ubidetach sbin/mtd \
			usr/sbin/g2425g-reset etc/init.d/g2425g-reset etc/uci-defaults/00-g2425g-new-settings \
			usr/share/rpcd/ucode/g2425g-reset.uc usr/share/rpcd/acl.d/g2425g-reset.json usr/sbin/g2425g-slots; do
			echo x >"$r/$f"
		done
		echo /usr/sbin/g2425g-reset >"$r/sbin/firstboot"
		# what the firmware says about its Cortex, and the way back of an update
		mkdir -p "$r/lib/cortex" "$r/usr/share/cortex" "$r/etc/init.d" "$r/etc/rc.d"
		for f in lib/cortex/undo lib/cortex/base lib/cortex/own-files etc/init.d/cortex-recover; do echo x >"$r/$f"; done
		echo 1.2.3 | tee "$r/lib/cortex/version" >"$r/usr/share/cortex/version"
		echo cortex-update >"$r/lib/cortex/packages"
		ln -s ../init.d/cortex-recover "$r/etc/rc.d/S11cortex-recover"
		cp "$tmp/t/tools/flash/build/mipsel/bootflag" "$r/usr/sbin/g2425g-bootflag"
		printf 'kernelwrite fixture\n' | tee "$tmp/t/tools/flash/build/mipsel/kernelwrite" >"$r/usr/sbin/g2425g-kernelwrite"
		for k in $KEX; do [ "$k" = "$drop" ] || printf 'x\0%s\0' "$k"; done >"$r/usr/sbin/dropbear"
		mkdir -p "$r/lib" "$r/usr/lib"
		# everything that was built, for the look for a second SQLite
		mkdir -p "$ow/staging_dir/target-x/root-x/usr/lib"
		rm -f "$ow/staging_dir/target-x/root-x/usr/lib/"*
		echo 'SQLite format 3' > "$ow/staging_dir/target-x/root-x/usr/lib/libsqlite3.so.0"
		local impl=$PQ dep=libssl.so.3 inc=$ow/staging_dir/target-mipsel_24kc_musl/usr/include/openssl
		[ "$tls" != nopq ] || impl=X25519
		[ "$tls" != mbedtls ] || dep=libmbedtls.so.21
		printf 'default groups ?*%s / ?*X25519\n' "$PQ" >"$r/usr/lib/libssl.so.3"
		printf 'kem %s\n' "$impl" >"$r/usr/lib/libcrypto.so.3"
		if [ "$tls" != nostaging ]; then
			mkdir -p "$inc"
			printf '# define OPENSSL_CONFIGURATION_H\n' >"$inc/configuration.h"
			[ "$tls" != nomlkem ] || printf '# ifndef OPENSSL_NO_ML_KEM\n#  define OPENSSL_NO_ML_KEM\n# endif\n' >>"$inc/configuration.h"
		fi
		printf 'NEEDED %s\n' "$dep" >"$r/lib/libustream-ssl.so"
		printf 'NEEDED %s\n' "$dep" >"$r/usr/lib/libcurl.so.4.8.0"
		ln -s libcurl.so.4.8.0 "$r/usr/lib/libcurl.so.4"
		mkdir -p "$r/lib/apk/db"
		printf 'P:g2425g-voice\no:package/g2425g-voice\n\nP:cortex-update\n' >"$r/lib/apk/db/installed"
		printf 'RELEASE=test\nFLAVOUR=%s\n' "$fl" >"$r/etc/g2425g-release"
		[ "$key" = 0 ] || echo 'ssh-ed25519 AAAAtest test' >"$r/etc/dropbear/authorized_keys"
		if [ "$feeds" != none ]; then
			mkdir -p "$r/etc/apk/repositories.d"
			{
				echo '# Add your custom feeds to /etc/apk/repositories.d/customfeeds.list'
				echo 'https://downloads.example.net/targets/econet/en7528/packages/packages.adb'
				for f in $feeds; do
					case $f in
					'#'*) echo "# https://downloads.example.net/packages/mipsel_24kc/${f#?}/packages.adb" ;;
					*) echo "https://downloads.example.net/packages/mipsel_24kc/$f/packages.adb" ;;
					esac
				done
			} >"$r/etc/apk/repositories.d/distfeeds.list"
		fi
		mksquashfs "$r" "$tmp/rootfs" -noappend -all-root -quiet >/dev/null
	pack_sup
		# fwtool names the board an image is for
		printf '%s\n' '#!/bin/sh' 'case "$*" in *-415m-*) b=nokia,g-2425g-415m ;; *) b=nokia,g-2425g ;; esac' \
			'echo "{ \"supported_devices\":[\"$b\"] }"' >"$ow/staging_dir/host/bin/fwtool"
		chmod 755 "$ow/staging_dir/host/bin/fwtool"
		python3 -I - "$bin/$PFX-factory.bin" "$kl" "$ubi" "$bin/openwrt-econet-en7528-$DEV-415m-squashfs-factory.bin" <<'PYEOF'
import struct, sys
p, kl, ubi, p415 = sys.argv[1], int(sys.argv[2], 0), sys.argv[3] == "1", sys.argv[4]
b = bytearray(0x700000 + 4096)
b[0:4] = b"HDR2"
b[0x50:0x54] = struct.pack("<I", kl)
if ubi:
    b[0x700000:0x700004] = b"UBI#"
b[16:27] = b"OpenWrt-AB-"
open(p, "wb").write(b)
b[16:32] = b"OpenWrt-415M-AB-"
open(p415, "wb").write(b)
PYEOF
	}
	# the fixture's root file system again, after a change to it
	repack() {
		mksquashfs "$tmp/root" "$tmp/rootfs" -noappend -all-root -quiet >/dev/null
	pack_sup
	}
	check() { run env RELEASE=test FLAVOUR="$1" OPENWRT_DIR="$ow" "$tmp/t/ci/build.sh" check; }
	check_pass() { if check "$1"; then ok "$2"; else bad "$2"; fi; }
	check_fail() {
		if check "$1"; then bad "$2 (check passed)"
		elif grep -q -- "$3" "$tmp/out"; then ok "$2"
		else bad "$2 (wrong error)"; fi
	}
	fixture release 0 0x400000 1; check_pass release "check: release image without a key"
	fixture release 0 0x400000 1; echo 'SQLite format 3' > "$ow/staging_dir/target-x/root-x/usr/lib/libother.so"
	check_fail release "check: a program with an SQLite of its own" 'an SQLite of their own in: /usr/lib/libother.so'
	fixture release 0 0x400000 1; rm -rf "$ow/staging_dir/target-x"
	check_fail release "check: nothing to look for a second SQLite in" 'no root with the built packages'
	fixture release 0 0x400000 1; rm "$ow"/bin/targets/econet/en7528/*-415m-*factory.bin; check_fail release "check: no image for 41.5 MiB slots" 'images of nokia_g-2425g-415m missing'
	fixture release 0 0x400000 1; cp "$ow/bin/targets/econet/en7528/$PFX-factory.bin" "$ow/bin/targets/econet/en7528/openwrt-econet-en7528-$DEV-415m-squashfs-factory.bin"
	check_fail release "check: the other layout's image under the 41.5 MiB name" 'version does not start with OpenWrt-415M'
	fixture release 0 0x400000 1; cp "$ow/bin/targets/econet/en7528/openwrt-econet-en7528-$DEV-415m-squashfs-factory.bin" "$ow/bin/targets/econet/en7528/$PFX-factory.bin"
	check_fail release "check: the 41.5 MiB image under the normal name" 'is marked OpenWrt-415M'
	fixture release 0 0x400000 1; printf 'OpenWrt-r1\0' | dd of="$ow/bin/targets/econet/en7528/$PFX-factory.bin" bs=1 seek=16 conv=notrunc 2>/dev/null
	check_fail release "check: an image for slot B only" 'version does not start with OpenWrt-AB-'
	fixture release 0 0x400000 1; echo other >"$tmp/root/usr/sbin/g2425g-kernelwrite"; repack
	check_fail release "check: another build's kernelwrite" "is not this build's kernelwrite"
	fixture release 0 0x400000 1; rm "$tmp/root/usr/sbin/g2425g-slots"; repack
	check_fail release "check: image without the slot updates" 'image is missing /usr/sbin/g2425g-slots'
	fixture release 0 0x400000 1; rm "$tmp/root/usr/libexec/g2425g-voice/run"; repack
	check_fail release "check: image without the phone service" 'image is missing /usr/libexec/g2425g-voice/run'
	fixture release 0 0x400000 1; rm "$tmp/root/lib/cortex/undo"; repack
	check_fail release "check: image without the way back of a Cortex update" 'image is missing /lib/cortex/undo'
	fixture release 0 0x400000 1; echo cortex-gone >>"$tmp/root/lib/cortex/packages"; repack
	check_fail release "check: a Cortex package that is not in the image" 'does not have the Cortex package cortex-gone'
	fixture release 1 0x400000 1; check_fail release "check: release image with a key" 'release image contains etc/dropbear/authorized_keys'
	fixture dev 0 0x400000 1; check_fail dev "check: dev image without a key" 'dev image has no etc/dropbear/authorized_keys'
	fixture dev 1 0x400000 1; check_pass dev "check: dev image with a key"
	fixture release 0 0x5f0001 1; check_fail release "check: kernel over HDR2_MAX_KERNEL" 'stock bootram cannot load it'
	fixture release 0 0x400000 0; check_fail release "check: no UBI at the slot offset" 'no UBI at 0x700000'
	fixture dev 0 0x400000 1; check_fail release "check: stamp flavour differs" 'is not test (release)'
	fixture release 0 0x400000 1 "" "base cortex luci"; check_fail release "check: apk feed list names the cortex feed" 'names feed cortex'
	fixture release 0 0x400000 1 "" "base #cortex luci"; check_pass release "check: cortex feed commented out in the apk feed list"
	fixture release 0 0x400000 1 "" none; check_fail release "check: image without an apk feed list" 'has no /etc/apk/repositories.d/distfeeds.list'
	fixture release 0 0x400000 1; rm -f "$tmp/root/etc/uci-defaults/93-g2425g-apk-feeds"
	mksquashfs "$tmp/root" "$tmp/rootfs" -noappend -all-root -quiet >/dev/null
	pack_sup
	check_fail release "check: image without the target-feed script" 'image is missing /etc/uci-defaults/93-g2425g-apk-feeds'
	fixture release 0 0x400000 1; rm -f "$tmp/root/lib/preinit/82_g2425g_wifi_cal"
	mksquashfs "$tmp/root" "$tmp/rootfs" -noappend -all-root -quiet >/dev/null
	pack_sup
	check_fail release "check: image without the WiFi EEPROM hook" 'image is missing /lib/preinit/82_g2425g_wifi_cal'
	# the image must not tell who built it, and where
	fixture release 0 0x400000 1; echo 'o:/home/someone/fw/packages/g2425g-voice' >>"$tmp/root/lib/apk/db/installed"; repack
	check_fail release "check: a package names the builder's folder" "package database names the builder's folder: o:/home/someone"
	fixture release 0 0x400000 1; printf 'x\0--with-kernel=%s/build_dir/linux\0' "$ow" >"$tmp/root/lib/driver.ko"; repack
	check_fail release "check: a file with the path of the build" 'hold the path of this build: ./lib/driver.ko'
	fixture release 0 0x400000 1 mlkem768x25519-sha256
	check_fail release "check: dropbear without ML-KEM768" 'does not offer mlkem768x25519-sha256'
	fixture release 0 0x400000 1 sntrup761x25519-sha512
	check_fail release "check: dropbear without sntrup761" 'does not offer sntrup761x25519-sha512'
	fixture release 0 0x400000 1 curve25519-sha256
	check_fail release "check: dropbear without the curve25519 fallback" 'does not offer curve25519-sha256'
	fixture release 0 0x400000 1 diffie-hellman-group14-sha256
	check_fail release "check: dropbear without the group14 fallback" 'does not offer diffie-hellman-group14-sha256'
	fixture release 0 0x400000 1 "" "" mbedtls; check_fail release "check: libcurl and ustream on mbedTLS" 'is not built on OpenSSL'
	fixture release 0 0x400000 1 "" "" nopq; check_fail release "check: OpenSSL without ML-KEM (libssl still names it)" "libcrypto.so.3 does not implement $PQ"
	fixture release 0 0x400000 1 "" "" nomlkem; check_fail release "check: staged OpenSSL configured without ML-KEM" 'OpenSSL was built without ML-KEM'
	fixture release 0 0x400000 1 "" "" nostaging; check_fail release "check: no staged OpenSSL headers says why" 'no OpenSSL configuration.h'
elif [ -n "${CI:-}" ]; then
	# CI installs squashfs-tools (test.yml, release.yml): a skip there would
	# hide the image checks
	echo "mksquashfs/unsquashfs not installed" >"$tmp/out"
	bad "check-stage fixtures (squashfs-tools missing in CI)"
else
	echo "skip check-stage fixtures (mksquashfs/unsquashfs not installed)"
fi

# a test that is stopped halfway must not reach this computer's reboot
for f in "$TOP"/tools/test/*/test.sh "$TOP"/tools/test/*/offline.sh "$TOP"/packages/*/tests/run.sh "$TOP"/tools/flash/test*.sh "$TOP"/installer/test.sh; do
	grep -qE '^\s*\. "\$\(dirname "\$0"\)/[./a-z]*apart\.sh"$' "$f" || echo "${f#"$TOP"/}"
done >"$tmp/out"
if [ -s "$tmp/out" ]; then bad "tests that do not start with tools/test/apart.sh"; else ok "every test starts with tools/test/apart.sh"; fi

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
