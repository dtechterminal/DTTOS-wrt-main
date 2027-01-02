#!/usr/bin/env bash
# ci/build.sh - build the G-2425G OpenWrt release (GitHub Actions or locally).
#
#   ci/build.sh [prepare] [build] [bundle]     (default: all three)
#
# Stages
#   prepare  OpenWrt at the pinned base + openwrt-patches/, pinned feeds,
#            the packages/ symlinks, the files overlay for FLAVOUR and the
#            .config (diffconfig, then modules (=m) dropped in release)
#   build    = toolchain + image:
#     toolchain  downloads, host tools and the cross toolchain
#     image      the flash tools for the box (static mipsel), then the image
#   bundle   dist/: install.sh, install-from-pc.sh (hashes pinned), the
#            flash tools, the factory and sysupgrade images, the voice
#            add-on (release: voice-addon.tar), SHA256SUMS and
#            release-notes.md (changelog since the previous v* tag, then
#            the install text); checks the image before it is published
#   check    (only when named) the bundle's image checks on bin/ alone
#   notes    (only when named) print the changelog section
#   readme   (only when named) put this release's one-liners in README.md
#   tckey    (only when named) print the host-tools/toolchain cache key
#   restored (only when named, before toolchain) staging_dir/host and the
#            toolchain came back from a cache: they are up to date
#   base     (only when named) print the pinned OpenWrt base commit
#   target   (only when named) print the OpenWrt target of this router, when its
#            chip has a shared kernel (configs/kernel), else nothing
#   cortex   (only when named, after prepare and toolchain) build the Cortex
#            packages alone, without a kernel or an image, and bundle them in
#            DIST for routers to install without a restart (ci/cortex.sh)
#   facts    (only when named) print the release facts tools/release reads
#            (name=value lines: repo, asset names, the cortex feed's URL
#            and pin)
#   lint     (also run by prepare) drift checks that need no OpenWrt tree:
#            slot geometry, the dead-man window text, the slot contract
#            file names, the SSH key exchange the diffconfig selects;
#            the updater's asset names once the cortex feed is checked
#            out (prepare checks them after the feeds); the feeds that
#            are not OpenWrt's are off in the diffconfig
#
# Environment
#   OPENWRT_DIR  OpenWrt tree (default ./openwrt). Cloned if missing; an
#                existing tree is used only if it holds exactly the base +
#                these patches.
#   FLAVOUR      release (default) or dev. dev keeps the owner's files
#                overlay (authorized_keys -> early SSH); release ships none.
#                dev needs configs/files/etc/dropbear/authorized_keys: the
#                image's flavour at runtime is "has a key" (flavour.sh).
#   DEVICE_DIR   the device directory of another router (a child repository's
#                device/): device.sh (its facts), diffconfig (added to the
#                G-2425G's, and wins where both have a line), files.drop
#                (shared overlay parts it must not have) and files/ (its
#                own). With openwrt-patches/*.patch (optional: a board
#                OpenWrt does not have) those go on top of ours. They describe
#                the board only: routers with the same chip share one kernel
#                (configs/kernel), and the same OPENWRT_DIR can serve all of
#                them, one after another (ci/all-routers.sh). Not set:
#                the G-2425G.
#                A router with another chip also says in device.sh:
#                TARGET (OpenWrt target/subtarget, default econet/en7528),
#                IMAGES (the endings of its image files; one has to be
#                sysupgrade.bin) and device_check_images PREFIX PROFILE,
#                a function that checks PREFIX-<ending> in place of the
#                checks for a .trx.
#                And, if the release needs more files (a licence, the
#                kernel's .config): device_bundle DIR, which puts them into
#                DIR. SHA256SUMS names them, so they are published too.
#                The G-2425G's own child names it in device.sh and has
#                nothing else there: its config and files are the shared ones.
#                Release notes written by hand (notes/releases/<tag>.md) and
#                the README for the readme stage are next to device/
#   CHANGES_FROM commit of this repository the last release was built from:
#                the changelog starts there (default: the previous v* tag)
#   CORTEX_REV   build this commit of luci-cortex, not the one configs/feeds.conf
#                pins (the cortex stage's releases)
#   RELEASE      release name (default: the tag, else dev-<commit>)
#   REPO         owner/name on GitHub (default: GITHUB_REPOSITORY or
#                dtechterminal/g2425g-openwrt), for the download URLs
#   DIST         output directory (default ./dist)
#   JOBS         make -j (default: nproc)
#   CCACHE       1: build with ccache (CONFIG_CCACHE, dir openwrt/.ccache);
#                CI caches that directory between runs
#   MAKE_WRAP    command prefixed to every OpenWrt make, e.g.
#                "flock /path/.build.lock" when the tree is shared
#   FORCE_FILES  1: replace an existing openwrt/files that this script did
#                not create (it is moved to openwrt/files.ci-saved)
set -euo pipefail

TOP=$(cd "$(dirname "$0")/.." && pwd)
cd "$TOP"

OPENWRT_URL=${OPENWRT_URL:-https://github.com/openwrt/openwrt.git}
# The feeds downloads.openwrt.org publishes packages for: the feeds of
# OpenWrt's feeds.conf.default (check_openwrt_feeds), by name. Any other
# feed in configs/feeds.conf is this build's own (own_feeds).
OPENWRT_FEEDS="packages luci routing telephony video"
OPENWRT_BASE=80e89d38d9a04f61e1414889b3e79473a652ece2
# Another router: DEVICE_DIR is its device directory (a child repository's
# device/), and its device.sh sets DEVICE. Without one this is the G-2425G.
DEVICE_DIR=${DEVICE_DIR:+$(realpath -m "$DEVICE_DIR")}
NOKIA=nokia_g-2425g
DEVICE=$NOKIA
# the G-2425G-A with 41.5 MiB slots (issue #72): a second image from the same
# build, with the same root filesystem and its own flash layout
NOKIA_415M=$NOKIA-415m
# OpenWrt target/subtarget; another device may name its own in device.sh
TARGET=econet/en7528
# where the router's own pages are: its child repository
CHILD=$TOP
if [ -n "$DEVICE_DIR" ]; then
	CHILD=$(dirname "$DEVICE_DIR")
	[ -f "$DEVICE_DIR/device.sh" ] || { echo "ci/build.sh: no $DEVICE_DIR/device.sh" >&2; exit 1; }
	DEVICE=
	. "$DEVICE_DIR/device.sh"
	[ -n "$DEVICE" ] || { echo "ci/build.sh: $DEVICE_DIR/device.sh sets no DEVICE" >&2; exit 1; }
	# the shared config, files and image checks are the G-2425G's
	if [ "$DEVICE" = "$NOKIA" ]; then DEVICE_DIR=; fi
fi
# the image files of PROFILE start with $IMG_BASE-PROFILE
IMG_BASE=openwrt-${TARGET/\//-}
IMG_PREFIX=$IMG_BASE-$DEVICE
[ -n "$DEVICE_DIR" ] || PROFILES="$NOKIA $NOKIA_415M"
PROFILES=${PROFILES:-$DEVICE}
IMAGES=${IMAGES:-tclinux.trx sysupgrade.bin}
# All routers with a chip have one kernel, when the chip has this list: what
# their modules are on top of the shared config's (shared_kernel)
KERNEL_LIST=$TOP/configs/kernel/${TARGET/\//-}.packages

OPENWRT_DIR=$(realpath -m "${OPENWRT_DIR:-$TOP/openwrt}")
FLAVOUR=${FLAVOUR:-release}
if [ -n "$DEVICE_DIR" ]; then
	REPO=${REPO:-${GITHUB_REPOSITORY:-}}
	if [ -z "$REPO" ]; then
		_url=$(git -C "$CHILD" remote get-url origin 2>/dev/null) || true
		REPO=$(printf '%s' "$_url" | sed -n 's|.*github\.com[:/]\([^/]*/[^/.]*\)\(\.git\)\{0,1\}$|\1|p')
	fi
	[ -n "$REPO" ] || { echo "ci/build.sh: DEVICE_DIR is set but REPO is not: pass REPO=owner/name (the child repository of this router)" >&2; exit 1; }
else
	REPO=${REPO:-${GITHUB_REPOSITORY:-dtechterminal/g2425g-openwrt}}
fi
DIST=$(realpath -m "${DIST:-$TOP/dist}")
JOBS=${JOBS:-$(nproc)}
MAKE_WRAP=${MAKE_WRAP:-}
if [ -z "${RELEASE:-}" ]; then
	if [ "${GITHUB_REF_TYPE:-}" = tag ]; then
		RELEASE=$GITHUB_REF_NAME
	else
		RELEASE=dev-$(git -C "$TOP" rev-parse --short=10 HEAD)
	fi
fi
# Not for the programs we build: autoconf's maint.mk takes RELEASE as its own
# version, and libtool refuses an autoconf that calls itself "dev-..."
export -n RELEASE
# where the assets of release tag $1 are downloaded (cortex-update's
# update.uc release_base() builds the same URL on the box)
release_url() { printf 'https://github.com/%s/releases/download/%s' "$REPO" "$1"; }
BASE_URL=$(release_url "$RELEASE")
# the static flash tools a release ships next to the images (built in
# tools/flash; installer/install.sh pins each one as PIN_<tool>)
TOOLS="slotcompose slotwrite bootflag"
# the stock-shell install line for release URL $1 whose install.sh has
# SHA-256 $2 (release notes and the README block)
release_oneliner() {
	printf 'cd /tmp && curl -kfsSLo i.sh %s/install.sh && echo "%s  i.sh" > i.sum && sha256sum -c i.sum && sh i.sh\n' "$1" "$2"
}
# the release notes' section the box's update popup shows: cortex/update.js
# NOTES_HEADING in the cortex feed must start the same (check_updater_assets)
NOTES_HEADING="## What's new"
# The release's checksum file and the owner's hybrid signature over it
# (Ed25519 + ML-DSA-65, format v1 in tools/release/lib.sh). CI publishes a
# tag as a pre-release; the owner adds SIG_ASSET with tools/release/sign.sh
# and then promotes it. cortex-update's update.uc SUMS and SIG must match
# (check_updater_assets).
SUMS_ASSET=SHA256SUMS
SIG_ASSET=SHA256SUMS.sig
# The voice add-on: release images carry no Asterisk (flash budget); these
# =m packages and the libraries they pull in that the image lacks are built
# anyway and published as voice-addon.tar (Settings > Phone installs it)
VOICE_ADDON=voice-addon.tar
VOICE_ADDON_RE='^CONFIG_PACKAGE_(asterisk|asterisk-[a-z0-9-]+|libopencore-amr[a-z]+|libvo-amrwbenc)=m$'
# SSH key exchange the image's dropbear must offer (the early SSH from
# preinit runs the same binary), as name:CONFIG_DROPBEAR_ symbol. The two
# post-quantum hybrids, and the classical ones for clients without them
# (paramiko 3.x gets curve25519, older Windows ssh group14). The diffconfig
# selects each (lint), defconfig must keep each (prepare), and the built
# binary must have each name (the image check).
SSH_KEX="mlkem768x25519-sha256:MLKEM768 sntrup761x25519-sha512:SNTRUP761
curve25519-sha256:CURVE25519 diffie-hellman-group14-sha256:DH_GROUP14_SHA256"
# TLS: OpenSSL for libcurl and ustream, for its post-quantum hybrid key
# exchange (TLS_PQ_GROUP below, on by default; mbedTLS has no ML-KEM). The
# diffconfig must carry these lines (lint), defconfig must keep them
# (prepare), and check (and bundle) makes sure the staged OpenSSL has
# ML-KEM, the image's libcrypto implements TLS_PQ_GROUP, its libssl lists it
# and its libcurl and libustream link libssl. libssl holds the name even
# without ML-KEM (OpenSSL's default group list is plain text); only
# libcrypto's copies are compiled out with OPENSSL_NO_ML_KEM. The pinned
# feed must not pin TLS groups or versions either (ci/ssot.d/tls.tsv).
# TLS_PQ_GROUP is the one home of the group name in ci/ (test-lint reads it).
TLS_CONFIG='CONFIG_PACKAGE_libopenssl=y
CONFIG_PACKAGE_libustream-openssl=y
# CONFIG_PACKAGE_libustream-mbedtls is not set
CONFIG_LIBCURL_OPENSSL=y'
TLS_PQ_GROUP=X25519MLKEM768

log() { printf '\n### %s\n' "$*"; }
die() { printf 'ci/build.sh: %s\n' "$*" >&2; exit 1; }
owmake() { $MAKE_WRAP make -C "$OPENWRT_DIR" "$@"; }

# Slot geometry: tools/flash/common.h is the one place it is set.
# hdr_const NAME -> the value of "#define NAME ..." in decimal, or nothing
# when common.h has no such define
hdr_const() {
	local v
	v=$(sed -n "s|^#define[[:space:]]\{1,\}$1[[:space:]]\{1,\}\([^/]*\).*|\1|p" "$TOP/tools/flash/common.h" |
		sed 's/\([0-9a-fA-F]\)[uU]/\1/g; s/[[:space:]]*$//')
	[ -n "$v" ] || return 0
	[ "$(printf '%s\n' "$v" | wc -l)" = 1 ] || die "tools/flash/common.h defines $1 more than once"
	! printf '%s' "$v" | grep -q '[^0-9a-fA-Fx()<> +*]' || die "tools/flash/common.h: cannot read $1 ($v)"
	printf '%d' $((v))
}
KERNEL_MAX=$(hdr_const HDR2_MAX_KERNEL)	# what the stock bootram copies
[ -n "$KERNEL_MAX" ] || die "tools/flash/common.h has no HDR2_MAX_KERNEL"
UBI_AT=$(hdr_const UBI_OFF)		# UBI inside the slot (factory image too)
UBI_AT=${UBI_AT:-$((0x700000))}		# common.h without UBI_OFF yet
KERNEL_MAX_HEX=$(printf 0x%x "$KERNEL_MAX")
UBI_AT_HEX=$(printf 0x%x "$UBI_AT")

case "$FLAVOUR" in release|dev) ;; *) die "FLAVOUR must be release or dev";; esac
[ -z "$DEVICE_DIR" ] || [ "$FLAVOUR" = release ] || die "DEVICE=$DEVICE builds only FLAVOUR=release (dev is the slot-B test image)"
case "$RELEASE" in *[!A-Za-z0-9._+-]*|'') die "bad RELEASE name: $RELEASE";; esac

patch_ids() { git patch-id --stable | cut -d' ' -f1 | sort; }

# the patches every router's tree has, and the ones of this router (its board,
# when OpenWrt does not have it), each in the order they go on
parent_patches() { find "$TOP/openwrt-patches" -maxdepth 1 -name '*.patch' | LC_ALL=C sort; }
device_patches() {
	[ -n "$DEVICE_DIR" ] && [ -d "$DEVICE_DIR/openwrt-patches" ] || return 0
	find "$DEVICE_DIR/openwrt-patches" -maxdepth 1 -name '*.patch' | LC_ALL=C sort
}

# Each file a patch changes needs its "diff --git" line: git applies the patch
# without it too, but patch_ids() then sees another patch than the tree has, and
# the second prepare refuses the tree.
check_patch_files() {
	local p bad
	while read -r p; do
		bad=$(awk '/^diff --git / { d = 1 } /^\+\+\+ / && old != "" { if (!d) print old; d = 0 } { old = /^--- ./ ? $2 : "" }' "$p")
		[ -z "$bad" ] || die "$(basename "$p"): no \"diff --git\" line above \"---\" of $(echo $bad)"
	done < <(parent_patches; device_patches)
}

# The tree is the base and our patches as commits. This router's own patches are
# only in the files and the index: one tree serves every router with a chip, and
# OpenWrt's version and dates (the last commit's) are the same for all of them.
prepare_tree() {
	local patches own have cur want mark=$OPENWRT_DIR/.git/dttos-device
	mapfile -t patches < <(parent_patches)
	mapfile -t own < <(device_patches)
	if [ ! -d "$OPENWRT_DIR/.git" ]; then
		log "OpenWrt $OPENWRT_BASE + openwrt-patches"
		git init -q "$OPENWRT_DIR"
		git -C "$OPENWRT_DIR" fetch -q --depth 1 "$OPENWRT_URL" "$OPENWRT_BASE"
		git -C "$OPENWRT_DIR" checkout -q -b g2425g FETCH_HEAD
		git -C "$OPENWRT_DIR" -c user.name=ci -c user.email=ci@localhost \
			am -q --committer-date-is-author-date "${patches[@]}"
	else
		log "existing tree $OPENWRT_DIR"
		git -C "$OPENWRT_DIR" cat-file -e "$OPENWRT_BASE^{commit}" 2>/dev/null ||
			die "$OPENWRT_DIR does not contain the base commit $OPENWRT_BASE"
		have=$(git -C "$OPENWRT_DIR" format-patch -q --stdout "$OPENWRT_BASE..HEAD" | patch_ids)
		if [ "$have" != "$(cat "${patches[@]}" | patch_ids)" ]; then
			# a tree from before, with this router's patches as commits too: the
			# files stay, only those commits go
			[ ${#own[@]} -gt 0 ] && [ "$have" = "$(cat "${patches[@]}" "${own[@]}" | patch_ids)" ] ||
				die "$OPENWRT_DIR is not base + openwrt-patches (patch-ids differ)"
			git -C "$OPENWRT_DIR" diff --quiet HEAD -- . ':!feeds.conf' ||
				die "$OPENWRT_DIR has uncommitted changes to tracked files"
			git -C "$OPENWRT_DIR" reset -q --soft "HEAD~${#own[@]}"
			git -C "$OPENWRT_DIR" write-tree > "$mark"
		fi
	fi
	# from the patches of the router before (or none) to this one's. Anything
	# else in the files is somebody's work
	git -C "$OPENWRT_DIR" update-index -q --refresh || true
	cur=$(git -C "$OPENWRT_DIR" write-tree)
	git -C "$OPENWRT_DIR" diff --quiet -- . ':!feeds.conf' &&
		{ [ "$cur" = "$(git -C "$OPENWRT_DIR" rev-parse 'HEAD^{tree}')" ] || [ "$cur" = "$(cat "$mark" 2>/dev/null)" ]; } ||
		die "$OPENWRT_DIR has uncommitted changes to tracked files"
	want=$(device_tree ${own[@]+"${own[@]}"}) || die "the patches of $DEVICE do not apply"
	[ "$cur" != "$want" ] || return 0
	echo "$want" > "$mark"
	git -C "$OPENWRT_DIR" read-tree --reset -u "$want"
}

# device_tree PATCH...: the git tree of HEAD with these patches
device_tree() {
	local p
	(
		GIT_INDEX_FILE=$(mktemp -u) && export GIT_INDEX_FILE
		trap 'rm -f -- "$GIT_INDEX_FILE"' EXIT
		cd "$OPENWRT_DIR" && git read-tree HEAD || exit 1
		for p; do git apply --cached --whitespace=nowarn "$p" || exit 1; done
		git write-tree
	)
}

# A router's patches may describe its board and no more, when its chip has a
# shared kernel. Anything below patches-*/ or files/ would be another kernel
check_board_patches() {
	local other
	[ -f "$KERNEL_LIST" ] || return 0
	other=$(git -C "$OPENWRT_DIR" diff --cached --name-only HEAD |
		grep -vE "^target/linux/${TARGET%/*}/(dts|image|base-files)/") || return 0
	die "the patches of $DEVICE change more than its board: $(echo $other). Every router with this chip has the same kernel and packages (configs/kernel): such a change goes into openwrt-patches/ of DTTOS-wrt-main, and does nothing on the others"
}

# configs/feed-patches/<feed>/*.patch: our changes to feed packages (git
# patches against the pinned feed). Undone before a feed update and applied
# again after it; applying twice is a no-op.
# A patch may change lines that one before it wrote. So whether they are in is
# asked of all of them together, and they come out last one first.
feed_patches() {
	local mode=$1 dir feed i patches
	for dir in "$TOP"/configs/feed-patches/*/; do
		feed=$OPENWRT_DIR/feeds/$(basename "$dir")
		[ -d "$feed/.git" ] || continue
		patches=("$dir"*.patch)
		[ -f "${patches[0]}" ] || continue
		# nothing to do: no file gets a new date, and nothing is built again
		if [ "$mode" = apply ] && feed_patched "$feed" "${patches[@]}"; then continue; fi
		for ((i = ${#patches[@]} - 1; i >= 0; i--)); do
			! git -C "$feed" apply -R --check "${patches[i]}" 2>/dev/null || git -C "$feed" apply -R "${patches[i]}"
		done
		[ "$mode" = apply ] || continue
		for i in "${patches[@]}"; do
			git -C "$feed" apply "$i" || die "feed patch $i does not apply"
		done
	done
}

# feed_patched FEED PATCH...: are the files the patches change as they are with
# all of them in? (Worked out in an index of its own; the feed stays as it is.)
feed_patched() {
	local feed=$1 rc=0 tmp; shift
	tmp=$(mktemp -d)
	(
		export GIT_INDEX_FILE=$tmp/index
		cd "$feed" && git read-tree HEAD && git apply --cached "$@" 2>/dev/null || exit 1
		git diff --cached --name-only -z HEAD > "$tmp/files"
		git update-index -q --refresh >/dev/null || true
		xargs -0 -r git diff --quiet -- < "$tmp/files"
	) || rc=1
	rm -rf -- "$tmp"
	return $rc
}

prepare_feeds() {
	sed "/^src-git-full cortex /s/\\^.*/^${CORTEX_REV:-$(cortex_pin <"$TOP/configs/feeds.conf")}/" "$TOP/configs/feeds.conf" > "$OPENWRT_DIR/feeds.conf"
	local stale=0 name url rev
	while read -r _ name url; do
		rev=${url#*^}
		[ "$(git -C "$OPENWRT_DIR/feeds/$name" rev-parse HEAD 2>/dev/null)" = "$rev" ] || stale=1
	done < <(grep -E '^src-git(-full)? ' "$OPENWRT_DIR/feeds.conf")
	if [ "$stale" = 1 ]; then
		log "feeds: update (pinned)"
		feed_patches undo
		[ ! -d "$OPENWRT_DIR/feeds/packages/.git" ] || "$TOP/ci/sqlite.sh" undo "$OPENWRT_DIR/feeds/packages"
		(cd "$OPENWRT_DIR" && ./scripts/feeds update -a)
	else
		log "feeds: already at the pinned revisions"
	fi
	# The packages/ links from an earlier prepare go first: a package that
	# moved to a feed (the Cortex UI, now feed "cortex") must not be built
	# from a stale link, which would also keep feeds install from installing
	# it; nor a package this flavour skips. OpenWrt has no links of its own
	# at this level.
	find "$OPENWRT_DIR/package" -mindepth 1 -maxdepth 1 -type l -delete
	feed_patches apply
	log "feeds: $("$TOP/ci/sqlite.sh" apply "$OPENWRT_DIR/feeds/packages")"
	(cd "$OPENWRT_DIR" && ./scripts/feeds install -a >/dev/null)
	# Asterisk core patches of our packages (the AMR-NB, EVS and AMR-WB
	# formats; g2425g-voice: the SIP logger's response filter)
	install -C -m 0644 "$TOP"/packages/*/patches-asterisk/*.patch \
		"$OPENWRT_DIR/feeds/telephony/net/asterisk/patches/"
	for p in "$TOP"/packages/*/; do
		p=${p%/}
		# never even offer the package that installs the owner's DXS blobs
		[ "$(basename "$p")" = g2425g-dxs-firmware ] && [ "$FLAVOUR" = release ] && continue
		ln -sfn "$(realpath --relative-to="$OPENWRT_DIR/package" "$p")" "$OPENWRT_DIR/package/$(basename "$p")"
	done
}

# A dev image without a key decides "release" at runtime (flavour.sh): no
# early SSH on :22, although /etc/g2425g-release says dev. Checked before
# anything is changed (prepare runs it first, prepare_files again before it
# touches the existing overlay).
need_dev_key() {
	[ "$FLAVOUR" != dev ] || [ -s "$TOP/configs/files/etc/dropbear/authorized_keys" ] ||
		die "FLAVOUR=dev needs configs/files/etc/dropbear/authorized_keys (else the image boots as release)"
}

# files overlay: dev = the owner's configs/files (with authorized_keys),
# release = a copy without any key, so nothing but the normal dropbear runs
prepare_files() {
	local f=$OPENWRT_DIR/files
	need_dev_key
	if [ -e "$f" ] || [ -L "$f" ]; then
		if [ ! -e "$f/.g2425g-ci" ] && ! { [ -L "$f" ] && [ "$(readlink "$f")" = ../configs/files ]; }; then
			[ "${FORCE_FILES:-0}" = 1 ] || die "$f exists and was not made by ci/build.sh (FORCE_FILES=1 moves it to files.ci-saved)"
			rm -rf "$f.ci-saved"
			mv "$f" "$f.ci-saved"
		elif [ -L "$f" ] && [ "$FLAVOUR" = release ]; then
			[ "${FORCE_FILES:-0}" = 1 ] || die "$f is the dev overlay symlink; FORCE_FILES=1 moves it to files.ci-saved for a release build"
			rm -rf "$f.ci-saved"
			mv "$f" "$f.ci-saved"
		else
			rm -rf "$f"
		fi
	fi
	if [ "$FLAVOUR" = dev ]; then
		ln -s ../configs/files "$f"
	else
		mkdir "$f"
		cp -a "$TOP/configs/files/." "$f/"
		rm -f "$f/etc/dropbear/authorized_keys" "$f/usr/sbin/g2425g-bootflag" "$f/usr/sbin/g2425g-kernelwrite"
		touch "$f/.g2425g-ci"
	fi
	if [ -n "$DEVICE_DIR" ]; then
		local p
		while read -r p; do
			case $p in '' | '#'*) continue ;; esac
			[ -e "$f/$p" ] || [ -L "$f/$p" ] || die "$DEVICE files.drop: configs/files has no $p"
			rm -f "$f/$p"
		done <"$DEVICE_DIR/files.drop"
		cp -a "$DEVICE_DIR/files/." "$f/"
	fi
	# the release name, for the updater (cortex-update) and the web UI;
	# dev builds are dev-<commit> and never count as a release
	mkdir -p "$f/etc"
	printf 'RELEASE=%s\nFLAVOUR=%s\n' "$RELEASE" "$FLAVOUR" > "$f/etc/g2425g-release"
	log "files overlay: $FLAVOUR, release $RELEASE"
}

# the diffconfig this build starts from: the G-2425G's, and for another
# device without its DROP_PACKAGES and what its own diffconfig sets or unsets
seed_config() {
	local base=$TOP/configs/g2425g-test.diffconfig
	if [ -z "$DEVICE_DIR" ]; then
		# both images in one build, from one root filesystem
		grep -vx "CONFIG_TARGET_${TARGET/\//_}_DEVICE_$NOKIA=y" "$base"
		printf 'CONFIG_TARGET_MULTI_PROFILE=y\n# CONFIG_TARGET_PER_DEVICE_ROOTFS is not set\n'
		# shellcheck disable=SC2086
		printf "CONFIG_TARGET_DEVICE_${TARGET/\//_}_DEVICE_%s=y\n" $PROFILES
		return
	fi
	grep -vE "^CONFIG_(TARGET_econet(_.*)?|TARGET_PREINIT_IP|PACKAGE_($DROP_PACKAGES))=" "$base" |
		awk 'function name() { return /^# CONFIG_[^ ]+ is not set$/ ? $2 : /^CONFIG_[^=]+=/ ? substr($0, 1, index($0, "=") - 1) : "" }
			NR == FNR { if (name() != "") own[name()]; next }
			!(name() in own)' "$DEVICE_DIR/diffconfig" -
	printf "CONFIG_TARGET_%s=y\n" "${TARGET%/*}" "${TARGET/\//_}"
	cat "$DEVICE_DIR/diffconfig"
}

# What the .config FILE makes of the kernel: the options of its packages, and
# its own. The same lines are the same kernel
kernel_options() {
	local v
	v=$(sed -n 's/^KERNEL_PATCHVER:=//p' "$OPENWRT_DIR/target/linux/${TARGET%/*}/Makefile")
	[ -n "$v" ] || die "no KERNEL_PATCHVER for ${TARGET%/*}"
	grep -E '^(# )?CONFIG_KERNEL_' "$1" | sort
	(cd "$OPENWRT_DIR" && ./scripts/package-metadata.pl kconfig tmp/.packageinfo "$1" "$v")
}

# One kernel for all routers with this chip: the modules that another one needs
# are built too (=m) and not in the image. The kernel is the one of the shared
# config with configs/kernel/<target>.packages; a router that would get
# another one is refused, before anything is built.
shared_kernel() {
	local c=$OPENWRT_DIR/.config ref=$OPENWRT_DIR/.config.kernel k y0 y1 d
	[ -f "$KERNEL_LIST" ] || return 0
	log "the kernel of all routers with ${TARGET#*/}"
	mv "$c" "$c.own"
	(DEVICE_DIR='' PROFILES="$NOKIA $NOKIA_415M" && seed_config) |
		if [ "$FLAVOUR" = release ]; then grep -v '^CONFIG_PACKAGE_kmod-.*=m$'; else cat; fi > "$c"
	[ "${CCACHE:-0}" != 1 ] || printf 'CONFIG_DEVEL=y\nCONFIG_CCACHE=y\n' >> "$c"
	sed -n 's/^\(kmod-[a-z0-9-]*\)$/CONFIG_PACKAGE_\1=m/p' "$KERNEL_LIST" >> "$c"
	owmake defconfig >/dev/null
	mv "$c" "$ref"; mv "$c.own" "$c"
	for k in $(sed -n 's/^kmod-[a-z0-9-]*$/CONFIG_PACKAGE_&/p' "$KERNEL_LIST"); do
		grep -q "^$k=" "$ref" || die "${KERNEL_LIST#"$TOP"/}: OpenWrt does not know ${k#CONFIG_PACKAGE_}"
	done
	y0=$(grep '^CONFIG_PACKAGE_.*=y$' "$c" | sort)
	for k in $(sed -n 's/^\(CONFIG_PACKAGE_kmod-[^=]*\)=[ym]$/\1/p' "$ref"); do
		grep -q "^$k=" "$c" || { sed -i "/^# $k is not set\$/d" "$c"; echo "$k=m" >> "$c"; }
	done
	owmake defconfig >/dev/null
	y1=$(grep '^CONFIG_PACKAGE_.*=y$' "$c" | sort)
	[ "$y0" = "$y1" ] || { diff <(echo "$y0") <(echo "$y1") || true; die "the other routers' kernel modules changed the image package set"; }
	d=$(diff <(kernel_options "$ref") <(kernel_options "$c")) ||
		die "$DEVICE would get a kernel of its own (< all routers, > this one):
$d
A kernel module it needs goes into ${KERNEL_LIST#"$TOP"/}, a kernel option into the shared config"
}

# The kernel that was built, for every image from this tree: the same sources
# and options have to give the same vmlinux and .config, or the routers do
# not share it
check_shared_kernel() {
	local k=$OPENWRT_DIR/.kernel-built dir of is
	[ -f "$KERNEL_LIST" ] || return 0
	dir=$(echo "$OPENWRT_DIR"/build_dir/target-*/linux-"${TARGET/\//_}"/linux-*/vmlinux)
	[ -f "$dir" ] || die "no kernel in build_dir"
	dir=${dir%/vmlinux}
	of=$({ git -C "$OPENWRT_DIR" rev-parse HEAD; kernel_options "$OPENWRT_DIR/.config"; } | sha256sum | cut -c1-64)
	is=$(cat "$dir/vmlinux" "$dir/.config" | sha256sum | cut -c1-64)
	if [ "$(cut -d' ' -f1 "$k" 2>/dev/null)" = "$of" ]; then
		[ "$(cut -d' ' -f2 "$k")" = "$is" ] || die "the kernel of $DEVICE is not the one of the image before it from the same sources"
		log "the kernel is the one of the image before"
	fi
	echo "$of $is" > "$k"
}

prepare_config() {
	local c=$OPENWRT_DIR/.config
	local dc=$OPENWRT_DIR/.config.seed
	seed_config > "$dc"
	cp "$dc" "$c"
	if [ "${CCACHE:-0}" = 1 ]; then
		printf 'CONFIG_DEVEL=y\nCONFIG_CCACHE=y\n' >> "$c"
	fi
	owmake defconfig >/dev/null
	if [ "$FLAVOUR" = release ]; then
		# Packages built as modules (=m) are not in the image; building them
		# only costs CI time. Drop them and prove the image set is unchanged.
		local y0 y1
		y0=$(grep '^CONFIG_PACKAGE_.*=y$' "$c" | sort)
		for _ in 1 2 3; do
			grep -q '^CONFIG_PACKAGE_.*=m$' "$c" || break
			sed -i 's/^\(CONFIG_PACKAGE_[^=]*\)=m$/# \1 is not set/' "$c"
			owmake defconfig >/dev/null
		done
		y1=$(grep '^CONFIG_PACKAGE_.*=y$' "$c" | sort)
		[ "$y0" = "$y1" ] || { diff <(echo "$y0") <(echo "$y1") || true; die "dropping =m packages changed the image package set"; }
		grep -q '^CONFIG_PACKAGE_.*=m$' "$c" && die "=m packages keep coming back: $(grep '^CONFIG_PACKAGE_.*=m$' "$c" | head -3)"
		grep -q '^CONFIG_PACKAGE_g2425g-dxs-firmware=y' "$c" && die "g2425g-dxs-firmware selected"
		# then the voice add-on's set back as =m: kconfig adds their missing
		# libraries as =m, and the image set must stay the same
		local v
		v=$(sed -nE "/$VOICE_ADDON_RE/s/=m\$//p" "$dc")
		[ -n "$v" ] || [ -n "$DEVICE_DIR" ] || die "no voice add-on packages (=m asterisk*) in the diffconfig"
		for p in $v; do
			sed -i "/^# $p is not set\$/d" "$c"
			echo "$p=m" >> "$c"
		done
		# and their libraries' options (CONFIG_OPENSSL_WITH_DTLS...): defconfig
		# forgot them while the libraries were dropped, and an option with no
		# default does not come back by itself
		local o
		for o in $(grep -E '^CONFIG_[A-Z0-9_]+=' "$dc" | grep -v '^CONFIG_PACKAGE_' | cut -d= -f1); do
			grep -q "^$o=" "$c" && continue
			sed -i "/^# $o is not set\$/d" "$c"
			grep "^$o=" "$dc" >> "$c"
		done
		# the ones switched off as well: some are on by default
		for o in $(sed -n 's/^# \(CONFIG_[A-Z0-9_]*\) is not set$/\1/p' "$dc" | grep -v '^CONFIG_PACKAGE_'); do
			grep -q "$o[= ]" "$c" || echo "# $o is not set" >> "$c"
		done
		owmake defconfig >/dev/null
		for p in $v; do grep -qx "$p=m" "$c" || die "voice add-on: $p is not =m after defconfig"; done
		y1=$(grep '^CONFIG_PACKAGE_.*=y$' "$c" | sort)
		[ "$y0" = "$y1" ] || { diff <(echo "$y0") <(echo "$y1") || true; die "the voice add-on changed the image package set"; }
	fi
	# the voice add-on's packages and their libraries (bundle_voice_addon). What
	# comes next is built for other routers
	sed -n 's/^CONFIG_PACKAGE_\(.*\)=m$/\1/p' "$c" > "$OPENWRT_DIR/.config.addon"
	shared_kernel
	if [ -n "$DEVICE_DIR" ]; then
		grep -q "^CONFIG_TARGET_${TARGET/\//_}_DEVICE_${PROFILES%% *}=y" "$c" || die "device not selected after defconfig"
	else
		for p in $PROFILES; do
			grep -qx "CONFIG_TARGET_DEVICE_${TARGET/\//_}_DEVICE_$p=y" "$c" || die "$p not selected after defconfig"
		done
	fi
	check_ssh_kex "$c" "the .config after defconfig"
	# the web phone (WebRTC) needs DTLS-SRTP from the image's libopenssl
	if grep -q '^CONFIG_PACKAGE_libopenssl=[ym]$' "$c"; then
		grep -qx 'CONFIG_OPENSSL_WITH_DTLS=y' "$c" || die "libopenssl without DTLS: web phone calls would fail"
	fi
	# the parts of SQLite that are switched off stay off
	for p in $(sed -n 's/^# \(CONFIG_SQLITE3_[A-Z0-9_]*\) is not set$/\1/p' "$dc"); do
		! grep -qx "$p=y" "$c" || die "$p is on after defconfig"
	done
	# defconfig keeps libustream-mbedtls (a target default) unless told not to
	check_tls_config "$c"
	# defconfig drops a package it cannot find without a word: the web UI
	# comes from the cortex feed
	local p
	for p in $(grep -E '^CONFIG_PACKAGE_(luci-app-cortex|luci-theme-cortex|cortex-[a-z-]+)=y$' "$dc"); do
		grep -qx "$p" "$c" || die "${p%=y} is not in the image after defconfig (cortex feed not installed?)"
	done
	[ -z "$DEVICE_DIR" ] || ! grep -E "^CONFIG_PACKAGE_($DROP_PACKAGES)=y" "$c" ||
		die "a package $DEVICE must not have is still selected (above)"
	# and the image's apk feed list leaves out the feeds that are ours
	own_feeds_off "$c" "after defconfig"
	# without these the kernel names the login and the computer that built it
	for p in USER DOMAIN; do
		grep -q "^CONFIG_KERNEL_BUILD_$p=\"[^\"]" "$c" || die "CONFIG_KERNEL_BUILD_$p is empty after defconfig: the image would name its builder"
	done
	log "config: $(grep -c '^CONFIG_PACKAGE_.*=y$' "$c") packages in the image, $(grep -c '^CONFIG_PACKAGE_.*=m$' "$c" || true) as modules"
}

stage_prepare() {
	stage_lint
	need_dev_key
	prepare_tree
	check_board_patches
	check_openwrt_feeds
	prepare_feeds
	check_updater_assets
	check_cortex_depends
	check_cortex_tls
	check_release_tag
	prepare_files
	prepare_config
	# what the firmware says about the Cortex in it, for updates without a restart
	"$TOP/ci/cortex.sh" stamp "$OPENWRT_DIR/feeds/cortex" "$OPENWRT_DIR/.config" "$OPENWRT_DIR/files"
	"$TOP/ci/cortex.sh" needs "$OPENWRT_DIR/feeds/cortex" >/dev/null
}

# Cache key for staging_dir/host + toolchain: only what the host tools and
# the toolchain are built from (the OpenWrt base, our changes under tools/,
# toolchain/, include/, scripts/, the kernel version files, and the
# toolchain-related .config lines). Package or image changes keep the key.
stage_tckey() {
	[ -f "$OPENWRT_DIR/.config" ] || die "run the prepare stage first"
	{
		echo "$OPENWRT_BASE"
		git -C "$OPENWRT_DIR" diff --cached "$OPENWRT_BASE" -- tools toolchain include scripts rules.mk \
			'target/linux/generic/kernel-*'
		grep -E '^CONFIG_(GCC|BINUTILS|LIBC|MUSL|GDB|TOOLCHAIN|EXTERNAL_TOOLCHAIN|KERNEL_HEADERS|LINUX_|USE_|SSP|PKG_FORTIFY|PKG_CC|CCACHE|DEVEL|SOFT_FLOAT|CPU_TYPE|ARCH|TARGET_(ARCH|BOARD|SUBTARGET|SUFFIX|OPTIMIZATION|CFLAGS|mips|econet))' \
			"$OPENWRT_DIR/.config" | sort
	} | sha256sum | cut -c1-16
}

stage_toolchain() {
	[ -f "$OPENWRT_DIR/.config" ] || die "run the prepare stage first"
	log "download"
	owmake -j"$JOBS" download || owmake -j1 download V=s
	# now and not after the toolchain, where the kernel would stop
	log "kernel options without an answer"
	"$TOP/ci/kernel-asks.sh" "$OPENWRT_DIR" ||
		die "the kernel's configuration would stop and ask for the options above (none above: the check itself failed). Answer each in the KCONFIG of the package that opens it"
	log "tools and toolchain"
	# OpenWrt's own "the toolchain is finished" stamp, which needs the host
	# tools' one. Not tools/install and toolchain/install: those do not look at
	# the stamps and build everything again when build_dir/ is not there
	local stamp
	stamp=$(toolchain_dir)/stamp/.toolchain_compile
	owmake -j"$JOBS" "$stamp" || owmake -j1 V=s "$stamp"
	[ -f "$stamp" ] || die "no $stamp after the toolchain was built"
}

# where OpenWrt installs the toolchain of this .config
toolchain_dir() {
	local d
	d=$(make --no-print-directory -s -C "$OPENWRT_DIR" OPENWRT_BUILD=1 val.TOOLCHAIN_DIR | tail -n 1)
	case $d in "$OPENWRT_DIR"/staging_dir/toolchain-*) printf '%s\n' "$d" ;; *) die "OpenWrt does not name its toolchain's folder ($d)" ;; esac
}

# OpenWrt builds again what has a source newer than its stamp, and a fresh
# checkout makes every source new. All stamps get the same time: some of them
# are compared with each other
stage_restored() {
	local now=$OPENWRT_DIR/staging_dir/.restored
	[ -f "$(toolchain_dir)/stamp/.toolchain_compile" ] || die "the restored toolchain is not a finished one"
	touch "$now"
	find "$OPENWRT_DIR"/staging_dir/host "$OPENWRT_DIR"/staging_dir/toolchain-* \
		\( -path '*/stamp/.*' -o -name .prereq-build \) -type f -exec touch -r "$now" {} +
}

stage_image() {
	[ -f "$OPENWRT_DIR/.config" ] || die "run the prepare stage first"
	[ -n "$DEVICE_DIR" ] || image_flash_tools
	# the address and the board files of the router before would stay in it
	owmake package/base-files/clean
	log "image"
	owmake -j"$JOBS" || owmake -j1 V=s
	check_shared_kernel
}

# package NAME -> the folder of its source
source_of() {
	awk -v p="$1" '/^Source-Makefile: / { m = $2 } $0 == "Package: " p { sub(/\/Makefile$/, "", m); print m; exit }' "$OPENWRT_DIR/tmp/.packageinfo" |
		grep . || die "no source for $1"
}

# The Cortex packages and what their compiled ones link to, nothing else:
# libraries and the PC's own build tools (LuCI's minifiers, ucode) with
# everything they need, the packages themselves with NO_DEPS, as a kernel module
# they depend on would build the kernel. Its feed and version are the prepare
# stage's.
stage_cortex() {
	local feed=$OPENWRT_DIR/feeds/cortex names n d src libs='' nokmod
	[ -f "$OPENWRT_DIR/.config" ] || die "run the prepare stage first"
	names=$("$TOP/ci/cortex.sh" names "$feed" "$OPENWRT_DIR/.config")
	# the source of each library a compiled package (no PKGARCH all) names
	for n in $names; do
		d=$feed/packages/$n/Makefile
		! grep -q 'PKGARCH:=all' "$d" || continue
		for n in $(grep -oE '\+lib[a-z0-9-]+' "$d" | tr -d +); do
			src=$(source_of "$n")
			libs="$libs $src/compile"
		done
	done
	# "luci-base/host", or "LUCI_UTMIN:ucode/host" when that option is on
	for d in $(awk -v names="$names" 'BEGIN { split(names, a, "\n"); for (i in a) ours["package/feeds/cortex/" a[i] "/Makefile"] }
		/^Source-Makefile: / { m = $2 } /^Build-Depends: / && m in ours { for (i = 2; i <= NF; i++) if ($i ~ /\/host$/ && !seen[$i]++) print $i }' "$OPENWRT_DIR/tmp/.packageinfo"); do
		case $d in *:*) grep -qx "CONFIG_${d%%:*}=y" "$OPENWRT_DIR/.config" || continue ;; esac
		n=${d##*:}; src=$(source_of "${n%/host}")
		libs="$libs $src/host/compile"
	done
	log "Cortex packages"
	# shellcheck disable=SC2086
	[ -z "$libs" ] || owmake -j"$JOBS" $libs || owmake -j1 V=s $libs
	n=$(printf ' package/feeds/cortex/%s/compile' $names)
	# no kernel is built here, and a kernel module is firmware: a package that has
	# one next to its programs (cortex-speedtest) is built without it. OpenWrt
	# wants to see a kernel's .config all the same: an empty one
	mkdir -p "$OPENWRT_DIR/tmp/no-kernel"; : > "$OPENWRT_DIR/tmp/no-kernel/.config"
	nokmod="KERNEL_MAKE=: LINUX_DIR=$OPENWRT_DIR/tmp/no-kernel $(sed -n 's/^define KernelPackage\/\([a-z0-9-]*\)$/CONFIG_PACKAGE_kmod-\1=/p' "$feed"/packages/*/Makefile | tr '\n' ' ')"
	# shellcheck disable=SC2086
	owmake -j"$JOBS" $n NO_DEPS=1 $nokmod || owmake -j1 V=s $n NO_DEPS=1 $nokmod
	mkdir -p "$DIST"
	"$TOP/ci/cortex.sh" bundle "$feed" "$OPENWRT_DIR" "$DIST"
}

# the G-2425G's slot tools, for the image and the installer
image_flash_tools() {
	log "flash tools (static mipsel)"
	make -C "$TOP/tools/flash" clean >/dev/null
	make -C "$TOP/tools/flash" mipsel STAGING_DIR="$OPENWRT_DIR/staging_dir"
	# the image ships bootflag and kernelwrite in /usr/sbin
	install -D -m 0755 "$TOP/tools/flash/build/mipsel/bootflag" "$OPENWRT_DIR/files/usr/sbin/g2425g-bootflag"
	install -D -m 0755 "$TOP/tools/flash/build/mipsel/kernelwrite" "$OPENWRT_DIR/files/usr/sbin/g2425g-kernelwrite"
}

u32le() { od -An -tu4 -j "$2" -N4 "$1" | tr -d ' '; }

check_image() {
	local fac=$1 sup=$2 profile=$3 kl
	log "checking the image of $profile"
	[ "$(head -c 4 "$fac")" = HDR2 ] || die "factory image has no HDR2 header"
	kl=$(u32le "$fac" $((0x50)))
	[ "$kl" -le "$KERNEL_MAX" ] || die "kernel_len $(printf 0x%x "$kl") > $(printf 0x%x $KERNEL_MAX): the stock bootram cannot load it"
	printf 'HDR2 kernel_len 0x%x (max 0x%x)\n' "$kl" "$KERNEL_MAX"
	[ "$(dd if="$fac" bs=1 skip="$UBI_AT" count=4 2>/dev/null)" = "UBI#" ] || die "no UBI at $UBI_AT_HEX in the factory image"

	"$OPENWRT_DIR/staging_dir/host/bin/fwtool" -q -i - "$sup" | grep -qF "\"${profile/_/,}\"" ||
		die "$profile: the sysupgrade image does not name this board"
	check_rootfs "$sup" "$profile"
}

# check_rootfs SYSUPGRADE PROFILE: the root filesystem of an image
check_rootfs() {
	local sup=$1 profile=$2 tmp df n own f want hits
	tmp=$(mktemp -d)
	tar -xOf "$sup" "sysupgrade-$profile/root" > "$tmp/root"
	"$OPENWRT_DIR/staging_dir/host/bin/unsquashfs4" -no-progress -d "$tmp/r" "$tmp/root" \
		etc/dropbear etc/uci-defaults etc/g2425g-release lib/preinit lib/g2425g etc/rc.button etc/rc.wps etc/init.d/g2425g-reset etc/rc.d/S99g2425g-reset sbin/firstboot usr/share/rpcd usr/libexec/g2425g-voice sbin/g2425g-deadman sbin/mtd usr/sbin \
		etc/apk/repositories.d lib/libustream-ssl.so usr/lib/libssl.so.3 usr/lib/libcrypto.so.3 'usr/lib/libcurl.so*' \
		lib/apk/db/installed lib/cortex usr/share/cortex etc/init.d/cortex-recover etc/rc.d/S11cortex-recover >/dev/null
	if [ "$FLAVOUR" = release ]; then
		[ ! -e "$tmp/r/etc/dropbear/authorized_keys" ] || [ ! -s "$tmp/r/etc/dropbear/authorized_keys" ] ||
			die "release image contains etc/dropbear/authorized_keys"
	else
		[ -s "$tmp/r/etc/dropbear/authorized_keys" ] ||
			die "dev image has no etc/dropbear/authorized_keys (it would boot as release)"
	fi
	grep -qx "RELEASE=$RELEASE" "$tmp/r/etc/g2425g-release" && grep -qx "FLAVOUR=$FLAVOUR" "$tmp/r/etc/g2425g-release" ||
		die "the image's /etc/g2425g-release is not $RELEASE ($FLAVOUR)"
	want="etc/uci-defaults/93-g2425g-apk-feeds usr/sbin/ubiattach usr/sbin/ubidetach sbin/mtd
		usr/sbin/g2425g-reset etc/rc.button/reset etc/uci-defaults/00-g2425g-new-settings etc/init.d/g2425g-reset
		usr/share/rpcd/ucode/g2425g-reset.uc usr/share/rpcd/acl.d/g2425g-reset.json
		lib/cortex/undo lib/cortex/base lib/cortex/version lib/cortex/packages lib/cortex/own-files usr/share/cortex/version
		etc/init.d/cortex-recover etc/rc.d/S11cortex-recover"
	if [ -z "$DEVICE_DIR" ]; then
		want="$want etc/uci-defaults/99-g2425g-slotb-test lib/preinit/15_early_ssh sbin/g2425g-deadman
			usr/sbin/g2425g-bootflag usr/sbin/g2425g-kernelwrite usr/sbin/g2425g-slots
			usr/share/rpcd/ucode/g2425g-slot.uc usr/share/rpcd/acl.d/g2425g-slot.json
			lib/preinit/82_g2425g_wifi_cal lib/g2425g/wifi-cal.sh etc/uci-defaults/95-g2425g-wifi-power usr/libexec/g2425g-voice/run
			lib/g2425g/wifi.sh etc/rc.button/rfkill etc/rc.button/lights_toggle
			etc/rc.button/wps etc/rc.wps/40-wps_ap"
	else
		check_device_rootfs "$tmp/root"
	fi
	for f in $want; do
		[ -s "$tmp/r/$f" ] || die "image is missing /$f"
	done
	# what was built for other routers only is not in it (their laser drivers)
	hits=$(grep -Fx -f <(sed -n 's/^CONFIG_PACKAGE_\(.*\)=m$/P:\1/p' "$OPENWRT_DIR/.config") "$tmp/r/lib/apk/db/installed" || true)
	[ -z "$hits" ] || die "$profile: the image has packages it must not have: $(echo $hits)"
	# base-files has one of its own, which would erase without its checks
	grep -q /usr/sbin/g2425g-reset "$tmp/r/sbin/firstboot" || die "the image's /sbin/firstboot is not g2425g-reset's"
	while read -r f; do
		grep -qx "P:$f" "$tmp/r/lib/apk/db/installed" || die "the image does not have the Cortex package $f"
	done < "$tmp/r/lib/cortex/packages"
	# apk on the box reads this list; a feed downloads.openwrt.org does not
	# have is a 404 on every "apk update" (own_feeds; the target feed line is
	# commented out on the box by uci-defaults/93-g2425g-apk-feeds)
	df=$tmp/r/etc/apk/repositories.d/distfeeds.list
	[ -s "$df" ] || die "image has no /etc/apk/repositories.d/distfeeds.list (apk feed list)"
	own=$(own_feeds)
	for n in $own; do
		! grep -Eq "^[^#].*/$n/packages\.adb\$" "$df" ||
			die "the image's apk feed list (/etc/apk/repositories.d/distfeeds.list) names feed $n, which downloads.openwrt.org does not have"
	done
	[ -n "$DEVICE_DIR" ] || cmp -s "$tmp/r/usr/sbin/g2425g-bootflag" "$TOP/tools/flash/build/mipsel/bootflag" ||
		die "the image's g2425g-bootflag is not this build's bootflag"
	[ -n "$DEVICE_DIR" ] || cmp -s "$tmp/r/usr/sbin/g2425g-kernelwrite" "$TOP/tools/flash/build/mipsel/kernelwrite" ||
		die "the image's g2425g-kernelwrite is not this build's kernelwrite"
	local k
	[ -s "$tmp/r/usr/sbin/dropbear" ] || die "image is missing /usr/sbin/dropbear"
	for k in $SSH_KEX; do
		grep -aqF -- "${k%%:*}" "$tmp/r/usr/sbin/dropbear" ||
			die "the image's dropbear does not offer ${k%%:*} (SSH_KEX)"
	done
	# TLS is OpenSSL with the post-quantum group (TLS_CONFIG): libcrypto
	# implements it (its copies of the name exist only with ML-KEM), libssl
	# lists it in the default groups (the name is there either way)
	grep -qa "$TLS_PQ_GROUP" "$tmp/r/usr/lib/libcrypto.so.3" 2>/dev/null ||
		die "the image's libcrypto.so.3 does not implement $TLS_PQ_GROUP (OpenSSL without ML-KEM, or missing)"
	grep -qa "$TLS_PQ_GROUP" "$tmp/r/usr/lib/libssl.so.3" 2>/dev/null ||
		die "the image's libssl.so.3 does not list $TLS_PQ_GROUP in its default groups (or is missing)"
	for f in lib/libustream-ssl.so usr/lib/libcurl.so.4; do
		grep -qa 'libssl\.so\.3' "$tmp/r/$f" 2>/dev/null || die "the image's /$f is not built on OpenSSL (libssl.so.3)"
	done
	check_no_builder "$tmp/root" "$tmp/r/lib/apk/db/installed"
	check_one_sqlite
	echo "rootfs: authorized_keys $( [ -s "$tmp/r/etc/dropbear/authorized_keys" ] && echo present || echo absent), overlay files present, dropbear key exchange: $(for k in $SSH_KEX; do printf '%s ' "${k%%:*}"; done), TLS on OpenSSL ($TLS_PQ_GROUP)"
	rm -rf "$tmp"
}

# check_one_sqlite: of everything that was built (the image, and packages for
# later like the voice add-on) only libsqlite3 has SQLite inside. A copy of its
# own in another program would stay old when ours is updated.
check_one_sqlite() {
	local d hits n=0
	for d in "$OPENWRT_DIR"/staging_dir/target-*/root-*; do
		[ -d "$d" ] || continue
		n=1
		hits=$("$TOP/ci/sqlite.sh" scan "$d" | sed "s|^$d||" | xargs)
		[ -z "$hits" ] || die "an SQLite of their own in: $hits (ci/sqlite.sh)"
	done
	[ "$n" = 1 ] || die "no root with the built packages in the staging dir"
}

# check_no_builder SQUASHFS PACKAGE-DB: the image does not tell where it was
# built (on a PC the folder has its owner's name): no package names a folder
# as its origin (openwrt-patches/0080), and no file holds the path of this
# build. The second is only known to hold for the G-2425G's packages.
check_no_builder() {
	local d hits
	hits=$(grep -m3 '^o:/' "$2" || true)
	[ -z "$hits" ] || die "the image's package database names the builder's folder: $hits"
	[ -z "$DEVICE_DIR" ] || return 0
	d=$(mktemp -d)
	# device nodes need root and are left out: its exit code says no more
	"$OPENWRT_DIR/staging_dir/host/bin/unsquashfs4" -no-progress -d "$d/r" "$1" >/dev/null 2>&1 || true
	[ -s "$d/r/etc/g2425g-release" ] || die "cannot unpack the image's root filesystem"
	hits=$(names_builder "$d/r")
	rm -rf "$d"
	[ -z "$hits" ] || die "files of the image hold the path of this build: $hits"
}
# names_builder DIR: the files below DIR (three at most) with this build's path
names_builder() {
	(cd "$1" && grep -rlaF -e "$OPENWRT_DIR/" -e "$TOP/" . || true) | awk 'NR <= 3' | xargs
}

# check_device_rootfs SQUASHFS: another device's image has its own overlay
# files and none of the parts that would misfire on it: the files.drop list,
# the Nokia flash tools, and the files its device.sh forbids (DROP_FILES: a
# regular expression; without one no fibre and no phone driver may be there)
check_device_rootfs() {
	local list p
	list=$("$OPENWRT_DIR/staging_dir/host/bin/unsquashfs4" -l -d '' "$1" | sed 's|^/||')
	while read -r p; do
		case $p in '' | '#'*) continue ;; esac
		# rc.local: OpenWrt's own empty one is back in its place
		[ "$p" != etc/rc.local ] || continue
		! grep -qxF -- "$p" <<<"$list" || die "the image has /$p ($DEVICE files.drop)"
	done <"$DEVICE_DIR/files.drop"
	p=${DROP_FILES:-'/(gpon-onu|gpon-rxmon|ux3320[a-z-]*|bosa-rx[a-z-]*|en7571[a-z-]*|phy-airoha-xpon[a-z0-9-]*|optical[-_]frontend|i2c-en7528-sif|en75xx[a-z0-9_-]*|drv_tapi_dxs|slic-dxs[a-z0-9-]*)\.ko$|^usr/s?bin/(asterisk|omcid)$'}
	! grep -E "^usr/sbin/g2425g-(bootflag|kernelwrite|slots)$|$p" <<<"$list" ||
		die "the image has a part that $DEVICE must not have (above)"
	# base-files is not rebuilt for a new CONFIG_TARGET_PREINIT_IP alone
	p=$(sed -n 's/^CONFIG_TARGET_PREINIT_IP=//p' "$DEVICE_DIR/diffconfig")
	"$OPENWRT_DIR/staging_dir/host/bin/unsquashfs4" -cat "$1" lib/preinit/00_preinit.conf | grep -qxF "pi_ip=$p" ||
		die "the image's failsafe address is not $p (stale base-files: make package/base-files/clean)"
	while read -r p; do
		grep -qxF -- "${p#./}" <<<"$list" || die "the image is missing /${p#./} ($DEVICE files)"
	done < <(cd "$DEVICE_DIR/files" && find . -type f)
}

# check_trx TRX SYSUPGRADE PROFILE: a kernel + UBI image for the vendor's
# own installer, and its sysupgrade twin
check_trx() {
	local trx=$1 sup=$2 profile=$3 size
	log "checking $profile"
	size=$(stat -c %s "$trx")
	[ "$(head -c 4 "$trx")" = HDR2 ] || die "$profile: the .trx has no HDR2 header"
	[ "$size" -le "$TRX_MAX" ] || die "$profile: the .trx is $size bytes, the slot $TRX_MAX: it would overwrite the vendor firmware"
	[ "$(dd if="$trx" bs=1 skip="$TRX_UBI_AT" count=4 2>/dev/null)" = "UBI#" ] || die "$profile: no UBI at $TRX_UBI_AT in the .trx"
	[ "$(tar -xOf "$sup" "sysupgrade-$profile/kernel" | sha256sum)" = "$(head -c "$TRX_UBI_AT" "$trx" | sha256sum)" ] ||
		die "$profile: the .trx and the sysupgrade image have different kernels"
	echo "$profile: .trx $size bytes (slot $TRX_MAX)"
}

# the Cortex version (web UI and services) in this build's image
cortex_version() { cat "$OPENWRT_DIR/files/lib/cortex/version"; }

# The install.sh of a device without a one-line installer. The signature of a
# release covers SHA256SUMS, which names no release; cortex-update reads the
# tag from the RELEASE= line of the install.sh listed there (update.uc
# installer_release) and refuses a signed release without one.
name_release() {
	cat <<EOF
#!/bin/sh
# Names the release its signed $SUMS_ASSET belongs to: the updater on the router
# reads the next lines. It installs nothing.
RELEASE='$RELEASE'
CORTEX='$(cortex_version)'
echo "\$RELEASE: this router has no one-line installer. See https://github.com/$REPO#readme" >&2
exit 1
EOF
}

# another device: check its images and put them in dist/ with their hashes
stage_bundle_device() {
	local bin=$OPENWRT_DIR/bin/targets/$TARGET p pre f
	for p in $PROFILES; do
		pre=$bin/$IMG_BASE-$p-squashfs
		for f in $IMAGES; do [ -f "$pre-$f" ] || die "no $f for $p in $bin (build stage)"; done
		if declare -F device_check_images >/dev/null; then
			device_check_images "$pre" "$p" || die "$p: the image checks of $DEVICE_DIR failed"
		else
			check_trx "$pre-tclinux.trx" "$pre-sysupgrade.bin" "$p"
		fi
		"$OPENWRT_DIR/staging_dir/host/bin/fwtool" -q -i - "$pre-sysupgrade.bin" | grep -qF "\"${p/_/,}\"" ||
			die "$p: the sysupgrade image does not name this board"
		check_rootfs "$pre-sysupgrade.bin" "$p"
	done
	check_openssl_pq
	log "bundle $RELEASE -> $DIST"
	rm -rf "$DIST"
	mkdir -p "$DIST"
	for p in $PROFILES; do
		for f in $IMAGES; do cp "$bin/$IMG_BASE-$p-squashfs-$f" "$DIST/"; done
	done
	name_release > "$DIST/install.sh"
	if declare -F device_bundle >/dev/null; then
		device_bundle "$DIST" || die "device_bundle of $DEVICE_DIR failed"
	fi
	f=$(cd "$DIST" && sha256sum -- *) || die "$DIST: only files go into a release"
	printf '%s\n' "$f" > "$DIST/$SUMS_ASSET"
	changelog > "$DIST/release-notes.md"
	ls -l "$DIST"
}

# check_image on the images the build stage left in bin/
stage_check() {
	local pre p mark ab v want
	# the flash tools tell the two images apart by this mark
	mark=$(sed -n 's/^#define MARK_415M *"\(.*\)"$/\1/p' "$TOP/tools/flash/common.h")
	[ -n "$mark" ] || die "tools/flash/common.h: no MARK_415M"
	# and an image that may go into slot A by this one
	ab=$(sed -n 's/^#define MARK_AB *"\(.*\)"$/\1/p' "$TOP/tools/flash/common.h")
	[ -n "$ab" ] || die "tools/flash/common.h: no MARK_AB"
	for p in $PROFILES; do
		pre=$OPENWRT_DIR/bin/targets/$TARGET/$IMG_BASE-$p-squashfs
		[ -f "$pre-factory.bin" ] && [ -f "$pre-sysupgrade.bin" ] || die "images of $p missing in ${pre%/*} (build stage)"
		check_image "$pre-factory.bin" "$pre-sysupgrade.bin" "$p"
		v=$(dd if="$pre-factory.bin" bs=1 skip=16 count=${#mark} 2>/dev/null)
		if [ "$p" = "$NOKIA_415M" ]; then
			[ "$v" = "$mark" ] || die "$p: the image's version does not start with $mark"
			want=$mark-$ab
		else
			[ "$v" != "$mark" ] || die "$p: the image is marked $mark, for the other flash layout"
			want=OpenWrt-$ab
		fi
		v=$(dd if="$pre-factory.bin" bs=1 skip=16 count=${#want} 2>/dev/null)
		[ "$v" = "$want" ] || die "$p: the image's version does not start with $want (an image for both slots)"
	done
	check_openssl_pq
}

stage_bundle() {
	if [ -n "$DEVICE_DIR" ]; then stage_bundle_device; return; fi
	local bin=$OPENWRT_DIR/bin/targets/$TARGET
	local fac=$IMG_PREFIX-squashfs-factory.bin sup=$IMG_PREFIX-squashfs-sysupgrade.bin
	local fac415=$IMG_BASE-$NOKIA_415M-squashfs-factory.bin sup415=$IMG_BASE-$NOKIA_415M-squashfs-sysupgrade.bin
	stage_check

	log "bundle $RELEASE -> $DIST"
	rm -rf "$DIST"
	mkdir -p "$DIST"
	cp "$bin/$fac" "$bin/$sup" "$bin/$fac415" "$bin/$sup415" "$DIST/"
	local t
	for t in $TOOLS; do cp "$TOP/tools/flash/build/mipsel/$t" "$DIST/"; done
	local addon=
	if [ "$FLAVOUR" = release ]; then
		bundle_voice_addon "$sup"
		addon=$VOICE_ADDON
	fi
	file "$DIST/slotcompose" 2>/dev/null | grep -q 'MIPS.*statically linked' ||
		{ command -v file >/dev/null && die "slotcompose is not a static MIPS binary"; }
	# shellcheck disable=SC2086
	ISHA=$(CORTEX=$(cortex_version) python3 "$TOP/ci/stamp.py" "$DIST" "$RELEASE" "$BASE_URL" "$fac" "$fac415" $TOOLS)
	# shellcheck disable=SC2086
	(cd "$DIST" && sha256sum install.sh install-from-pc.sh install-from-pc.ps1 $TOOLS "$fac" "$sup" "$fac415" "$sup415" $addon > SHA256SUMS)
	# the pins inside install.sh must be the published hashes
	local name pin
	for name in $TOOLS factory factory_415m; do
		pin=$(sed -n "s/^PIN_$name='\([0-9a-f]\{64\}\)'$/\1/p" "$DIST/install.sh")
		grep -q "^$pin  " "$DIST/SHA256SUMS" || die "install.sh pin for $name is not in SHA256SUMS"
	done
	# the updater downloads $sup and finds its hash in SHA256SUMS
	check_updater_assets
	check_release_tag
	grep -q "  $sup\$" "$DIST/SHA256SUMS" || die "SHA256SUMS does not list $sup"
	write_notes "$fac" "$sup" "$fac415" "$sup415"
	# a preview for the log: awk reads the whole file, so a section longer
	# than the preview cannot fail on a closed pipe (sed | head did: sed
	# exits 4 when head stops reading, and pipefail ended the bundle)
	awk -v h="$NOTES_HEADING" -v max=40 'index($0, h) == 1 { on = 1 } on && n++ < max { print } on && /^## About/ { on = 0 }' "$DIST/release-notes.md"
	awk -v max=20 '/^## Install/ { on = 1 } on && n++ < max { print } on && /^## Manual/ { on = 0 }' "$DIST/release-notes.md"
	ls -l "$DIST"
}

# voice-addon.tar: every =m package of this router (the add-on set and the libraries
# kconfig added for it), PACKAGES (their names) and packages.adb, an index
# signed with this build's key. The image's /etc/apk/keys carries the
# matching public key (base-files), so apk on the box checks the index
# signature and through it each package's hash: no --allow-untrusted.
bundle_voice_addon() {
	local sup=$1 c=$OPENWRT_DIR/.config tmp names name f n=0 kb hits
	local apk=$OPENWRT_DIR/staging_dir/host/bin/apk
	[ -x "$apk" ] || die "voice add-on: no host apk in $apk"
	[ -s "$OPENWRT_DIR/private-key.pem" ] && [ -s "$OPENWRT_DIR/public-key.pem" ] || die "voice add-on: no build key"
	grep -q '^CONFIG_SIGNED_PACKAGES=y' "$c" || die "voice add-on: CONFIG_SIGNED_PACKAGES is off"

	# the image must trust this build's key
	tmp=$(mktemp -d)
	tar -xOf "$DIST/$sup" "sysupgrade-$DEVICE/root" > "$tmp/root"
	"$OPENWRT_DIR/staging_dir/host/bin/unsquashfs4" -no-progress -d "$tmp/r" "$tmp/root" etc/apk/keys >/dev/null
	cmp -s "$tmp/r/etc/apk/keys/public-key.pem" "$OPENWRT_DIR/public-key.pem" ||
		die "voice add-on: the image's /etc/apk/keys/public-key.pem is not this build's key"
	rm -rf "$tmp"

	tmp=$(mktemp -d)
	names=$(cat "$OPENWRT_DIR/.config.addon")
	local info abi
	info=$(echo "$OPENWRT_DIR"/staging_dir/target-*/pkginfo)
	[ -d "$info" ] || die "voice add-on: no pkginfo in the staging dir (build stage)"
	for name in $names; do
		# libraries with an ABI version are packaged as <name><abi>, or
		# <name>-<abi> when the name ends in a digit (libsqlite3-0)
		abi=$(cat "$info/$name.version" 2>/dev/null || true)
		case "$abi" in
		'') ;;
		*[!A-Za-z0-9.]*) die "voice add-on: odd ABI version for $name" ;;
		*) case "$name" in *[0-9]) name=$name-$abi ;; *) name=$name$abi ;; esac ;;
		esac
		# <name>-<version>.apk, the newest if bin/ holds older builds
		f=$(find "$OPENWRT_DIR/bin/packages" "$OPENWRT_DIR/bin/targets/$TARGET/packages" -name "$name-[0-9]*.apk" -printf '%T@ %p\n' 2>/dev/null |
			sort -rn | head -n 1 | cut -d' ' -f2-)
		[ -n "$f" ] || die "voice add-on: no apk for $name (build stage)"
		cp "$f" "$tmp/"
		# nothing in it tells where it was built (check_no_builder)
		! grep -q '^ *origin: /' <<<"$("$apk" adbdump "$f")" || die "voice add-on: $name names the builder's folder as its origin"
		mkdir "$tmp/x"
		"$apk" extract --allow-untrusted --destination "$tmp/x" "$f" >/dev/null 2>&1 || die "voice add-on: cannot unpack $name"
		hits=$(names_builder "$tmp/x")
		rm -rf "$tmp/x"
		[ -z "$hits" ] || die "voice add-on: $name holds the path of this build: $hits"
		echo "$name" >> "$tmp/PACKAGES"
		n=$((n + 1))
	done
	(cd "$tmp" && "$apk" mkndx --root "$OPENWRT_DIR" --keys-dir "$OPENWRT_DIR" --allow-untrusted \
		--sign "$OPENWRT_DIR/private-key.pem" --output packages.adb ./*.apk >/dev/null) ||
		die "voice add-on: apk mkndx failed"
	# the index must verify with the public key alone, as on the box:
	# apk in an empty root lists its packages only when the signature is good
	# (a bad one is "UNTRUSTED signature" and an empty result)
	mkdir -p "$tmp/k" "$tmp/root" && cp "$OPENWRT_DIR/public-key.pem" "$tmp/k/"
	"$apk" --root "$tmp/root" add --initdb --no-scripts --repositories-file /dev/null >/dev/null 2>&1 || true
	"$apk" --root "$tmp/root" --no-cache --repositories-file /dev/null --repository "$tmp/packages.adb" \
		--keys-dir "$tmp/k" search asterisk > "$tmp/search.log" 2>&1 || true
	grep -q '^asterisk-[0-9]' "$tmp/search.log" && ! grep -qi untrusted "$tmp/search.log" ||
		die "voice add-on: packages.adb does not verify with public-key.pem: $(head -c 200 "$tmp/search.log")"
	rm -rf "$tmp/k" "$tmp/root" "$tmp/search.log"
	(cd "$tmp" && sha256sum ./*.apk packages.adb PACKAGES | sed 's|  \./|  |' > MANIFEST.sha256)
	tar -cf "$DIST/$VOICE_ADDON" -C "$tmp" --owner=0 --group=0 --sort=name .
	rm -rf "$tmp"
	kb=$(( $(stat -c %s "$DIST/$VOICE_ADDON") / 1024 ))
	echo "voice add-on: $n packages, $kb KB"
	# the box's installer wants twice ADDON_KB free in /tmp: tar + unpacked
	local max
	max=$(addon_kb)
	[ "$kb" -lt "$max" ] || die "voice add-on is $kb KB; the box's installer (ADDON_KB $max) expects less"
}

# ADDON_KB: the voice add-on's size budget, set once in g2425g-voice's
# voice-paths.sh (the box's installer reads it from there)
addon_kb() {
	local n
	n=$(sed -n 's/^ADDON_KB=\([0-9][0-9]*\)$/\1/p' "$TOP/packages/g2425g-voice/files/voice-paths.sh")
	[ -n "$n" ] || die "packages/g2425g-voice/files/voice-paths.sh: no ADDON_KB=N line"
	echo "$n"
}

# check_tls_config FILE: FILE has every TLS_CONFIG line
check_tls_config() {
	local l
	while IFS= read -r l; do
		grep -qxF -- "$l" "$1" ||
			die "${1#"$TOP"/} lacks '$l': libcurl and ustream must use OpenSSL ($TLS_PQ_GROUP key exchange)"
	done <<<"$TLS_CONFIG"
}

# check_openssl_pq: the OpenSSL this build staged was configured with
# ML-KEM (check_image looks at the libraries in the image). A glob loop,
# not find | head: under pipefail a find on a missing dir would end the
# script before die says why.
check_openssl_pq() {
	local h='' f
	for f in "$OPENWRT_DIR"/staging_dir/target-*/usr/include/openssl/configuration.h; do
		[ -f "$f" ] && { h=$f; break; }
	done
	[ -n "$h" ] || die "no OpenSSL configuration.h in $OPENWRT_DIR/staging_dir/target-* (build stage)"
	! grep -q 'OPENSSL_NO_ML_KEM' "$h" || die "OpenSSL was built without ML-KEM ($h): no $TLS_PQ_GROUP"
	echo "openssl: configured with ML-KEM ($TLS_PQ_GROUP)"
}

# check_cortex_tls: the cortex feed (the web UI and the cortex-* services,
# most of the curl callers) pins no TLS group or version either: every
# rule of ci/ssot.d/tls.tsv over its shipped files (not tests). The feed
# has no owners for these, so any hit fails.
CORTEX_FEED=${CORTEX_FEED:-$OPENWRT_DIR/feeds/cortex}
check_cortex_tls() {
	local pkgs=$CORTEX_FEED/packages rules=$TOP/ci/ssot.d/tls.tsv pat rest hits
	[ -d "$pkgs" ] || die "no $pkgs (cortex feed not checked out)"
	[ -f "$rules" ] || die "no $rules"
	while IFS=$'\t' read -r pat rest; do
		case $pat in '' | '#'*) continue ;; esac
		hits=$(grep -rnE -I --exclude-dir=tests --exclude-dir=test --exclude-dir=.git -e "$pat" "$pkgs" || true)
		[ -z "$hits" ] || die "the cortex feed pins TLS groups or versions, which can drop $TLS_PQ_GROUP (ci/ssot.d/tls.tsv):
$hits"
	done <"$rules"
}

# The release dead-man window in minutes. LIMIT in sbin/g2425g-deadman is
# the only place it is set: exactly one line "... = release ] && LIMIT=N"
# (N seconds, whole minutes). Other LIMIT= lines and comments do not count.
deadman_minutes() {
	local f=$TOP/configs/files/sbin/g2425g-deadman n l
	n=$(grep -c '= release \] && LIMIT=' "$f" || true)
	[ "$n" = 1 ] || die "sbin/g2425g-deadman: want exactly one '= release ] && LIMIT=N' line, found ${n:-0}"
	l=$(sed -n 's/.*= release \] && LIMIT=\([^[:space:];]*\).*/\1/p' "$f")
	case "$l" in '' | 0* | *[!0-9]*) die "sbin/g2425g-deadman: the release LIMIT is not a number of seconds ($l)" ;; esac
	[ $((l % 60)) = 0 ] || die "sbin/g2425g-deadman: the release LIMIT is not whole minutes ($l s)"
	echo $((l / 60))
}

# The updater (cortex-update, feed "cortex") looks for these asset names in
# the release; its lib/cortex/update.uc owns them, this build has to produce
# them. It also owns the board name it checks images against (the DTS
# compatible, DEVICE with _ as ,) and the v-tag rule (parse_version), and
# cortex/update.js owns the heading of the notes it shows. CORTEX_UPDATE_UC
# and CORTEX_UPDATE_JS override the files (ci/test-lint.sh).
CORTEX_UPDATE_UC=${CORTEX_UPDATE_UC:-$OPENWRT_DIR/feeds/cortex/packages/cortex-update/files/lib/cortex/update.uc}
CORTEX_UPDATE_JS=${CORTEX_UPDATE_JS:-$OPENWRT_DIR/feeds/cortex/packages/luci-app-cortex/htdocs/luci-static/resources/cortex/update.js}
# The Cortex UI needs packages outside LuCI itself (WireGuard for Settings >
# VPN, the QR library). The diffconfig names them on its "# luci-app-cortex
# depends:" line and selects each one; the feed's luci-app-cortex Makefile
# must list each in LUCI_DEPENDS, so neither side can drop them alone.
CORTEX_APP_MK=${CORTEX_APP_MK:-$OPENWRT_DIR/feeds/cortex/packages/luci-app-cortex/Makefile}
check_cortex_depends() {
	local dc=$TOP/configs/g2425g-test.diffconfig want deps p
	want=$(sed -n 's/^# luci-app-cortex depends:[[:space:]]*//p' "$dc")
	[ -n "$want" ] || die "configs/g2425g-test.diffconfig: no '# luci-app-cortex depends:' line"
	[ -f "$CORTEX_APP_MK" ] || die "no $CORTEX_APP_MK (cortex feed not checked out)"
	# LUCI_DEPENDS:= with any backslash continuation lines, as one line
	deps=" $(sed -n '/^LUCI_DEPENDS[[:space:]]*:\?=/{:a;/\\$/{N;ba};s/\\\n/ /g;s/^LUCI_DEPENDS[[:space:]]*:\?=//;p}' "$CORTEX_APP_MK" | tr -s '[:space:]' ' ') "
	for p in $want; do
		grep -qx "CONFIG_PACKAGE_$p=y" "$dc" ||
			die "configs/g2425g-test.diffconfig names $p for luci-app-cortex but does not select it (=y)"
		case "$deps" in
		*" +$p "*) ;;
		*) die "luci-app-cortex LUCI_DEPENDS does not list +$p (the diffconfig says the Cortex UI needs it)" ;;
		esac
	done
}

# The feeds of configs/feeds.conf that downloads.openwrt.org does not
# publish (not in OPENWRT_FEEDS; today the Cortex UI). OpenWrt writes one apk feed line per enabled feed into the image
# (CONFIG_FEED_<name>, include/feeds.mk FeedSourcesAppendAPK), all under
# downloads.openwrt.org, which has no packages for ours: every "apk update"
# on the box would fail on it. The diffconfig turns each one off with
# "# CONFIG_FEED_<name> is not set"; the upstream feeds and openwrt-keyring
# stay as they are.
own_feeds() {
	[ -f "$TOP/configs/feeds.conf" ] || die "no configs/feeds.conf"
	awk -v up=" $OPENWRT_FEEDS " '$1 ~ /^src-/ && index(up, " " $2 " ") == 0 { print $2 }' "$TOP/configs/feeds.conf"
}
# own_feeds_off CONFIG WHAT: no feed of ours is on in kconfig file CONFIG
# (the diffconfig in lint, .config after defconfig in prepare)
own_feeds_off() {
	local n own
	own=$(own_feeds)
	for n in $own; do
		! grep -q "^CONFIG_FEED_$n=" "$1" ||
			die "$2: CONFIG_FEED_$n is on, so the image's apk feed list would name feed $n, which downloads.openwrt.org does not have"
	done
}
check_own_feeds() {
	local dc=$TOP/configs/g2425g-test.diffconfig n own
	own=$(own_feeds)
	for n in $own; do
		grep -qx "# CONFIG_FEED_$n is not set" "$dc" ||
			die "configs/g2425g-test.diffconfig: want '# CONFIG_FEED_$n is not set' (feed $n is not on downloads.openwrt.org, so the image's apk feed list must not name it)"
	done
	own_feeds_off "$dc" configs/g2425g-test.diffconfig
}
# OPENWRT_FEEDS against the tree's feeds.conf.default (the feeds upstream
# builds and publishes): run by prepare once the tree is there, and by lint
# when it already is
check_openwrt_feeds() {
	local d=$OPENWRT_DIR/feeds.conf.default have want
	[ -f "$d" ] || die "no $d"
	have=$(awk '$1 ~ /^src-/ { print $2 }' "$d" | sort | xargs)
	# shellcheck disable=SC2086
	want=$(printf '%s\n' $OPENWRT_FEEDS | sort | xargs)
	[ "$have" = "$want" ] ||
		die "OPENWRT_FEEDS ($want) is not the feed list of $d ($have)"
}

check_updater_assets() {
	local u=$CORTEX_UPDATE_UC asset sums sig board re head
	[ -f "$u" ] || die "no $u (cortex feed not checked out)"
	asset=$(sed -n "s/^export const ASSET = '\([^']*\)';.*/\1/p" "$u")
	sums=$(sed -n "s/^export const SUMS = '\([^']*\)';.*/\1/p" "$u")
	board=$(sed -n "s/^export const BOARD = '\([^']*\)';.*/\1/p" "$u")
	if [ -n "$DEVICE_DIR" ]; then
		# the updater names another board's image after the board
		grep -q '^export function asset(' "$u" || die "update.uc has no asset(): $DEVICE would be offered the G-2425G's firmware"
		[ "$TARGET" = econet/en7528 ] || grep -q DISTRIB_TARGET "$u" ||
			die "update.uc does not look at the OpenWrt target: $DEVICE would never find its firmware"
		return 0
	fi
	[ "$asset" = "$IMG_PREFIX-squashfs-sysupgrade.bin" ] ||
		die "update.uc ASSET '$asset' is not the sysupgrade image this build makes ($IMG_PREFIX-squashfs-sysupgrade.bin)"
	grep -q '^export function asset(' "$u" || die "update.uc has no asset(): $NOKIA_415M would be offered the image for the other flash layout"
	[ "$sums" = "$SUMS_ASSET" ] || die "update.uc SUMS '$sums' is not $SUMS_ASSET"
	# the note for one update (a feed from before it has none)
	sums=$(sed -n "s|^export const SLOT_ORDER = '/tmp/\([^']*\)';.*|\1|p" "$u")
	[ -z "$sums" ] || grep -qxF "ORDER=\$TMP/$sums" "$TOP/configs/files/usr/sbin/g2425g-slots" ||
		die "update.uc SLOT_ORDER /tmp/$sums is not the ORDER of g2425g-slots"
	# SIG: a feed from before release signatures (the cortex pin up to
	# 431b5fb) has none; then there is nothing to compare yet
	sig=$(sed -n "s/^export const SIG = '\([^']*\)';.*/\1/p" "$u")
	if [ -n "$sig" ]; then
		[ "$sig" = "$SIG_ASSET" ] || die "update.uc SIG '$sig' is not $SIG_ASSET"
		check_signature_format
	elif grep -q '^export const SIG[[:space:]]*=' "$u"; then
		die "update.uc: cannot read SIG"
	else
		echo "note: update.uc has no SIG (cortex feed from before release signatures): not checked" >&2
	fi
	[ "$board" = "${DEVICE//_/,}" ] || die "update.uc BOARD '$board' is not this build's board (${DEVICE//_/,})"
	re=$(release_tag_re)
	[ -n "$re" ] || die "update.uc parse_version: no v-tag regex found"
	if [ -f "$CORTEX_UPDATE_JS" ]; then
		head=$(sed -n 's/^const NOTES_HEADING = "\([^"]*\)";.*/\1/p' "$CORTEX_UPDATE_JS")
		[ "$head" = "$NOTES_HEADING" ] || die "update.js NOTES_HEADING '$head' is not this build's '$NOTES_HEADING'"
	fi
}

# The signature format the box checks (luci-cortex cortex-sigverify, the
# C checker cortex-update runs) is the one tools/release/lib.sh signs: the
# header line, the size limits (SIG_MAX, also update.uc SIG_MAX, the
# download cap; DATA_MAX, the signed file) and the algorithm table (name,
# OpenSSL name, signature length). Checked when the feed has the checker.
CORTEX_SIGVERIFY_C=${CORTEX_SIGVERIFY_C:-$OPENWRT_DIR/feeds/cortex/packages/cortex-sigverify/src/cortex-sigverify.c}
check_signature_format() {
	local lib=$TOP/tools/release/lib.sh c=$CORTEX_SIGVERIFY_C f h m d algs a row v
	# lib.sh is POSIX sh: its facts, read in a subshell
	f=$(HOME=${HOME:-/} sh -c '. "$1" && printf "%s\n" "$SIG_HEADER" "$SIG_MAX" "$DATA_MAX" "$SIG_ALGS" &&
		for a in $SIG_ALGS; do echo "{ \"$a\", \"$(alg_ossl "$a")\", $(alg_siglen "$a") }"; done' sh "$lib") ||
		die "tools/release/lib.sh does not load"
	{ read -r h; read -r m; read -r d; read -r algs; } <<<"$f"
	[ -n "$h" ] && [ -n "$m" ] && [ -n "$d" ] && [ -n "$algs" ] ||
		die "tools/release/lib.sh: no SIG_HEADER, SIG_MAX, DATA_MAX or SIG_ALGS"
	v=$(sed -n 's/^export const SIG_MAX = \([0-9]*\);.*/\1/p' "$CORTEX_UPDATE_UC")
	[ -z "$v" ] || [ "$v" = "$m" ] || die "update.uc SIG_MAX $v is not tools/release/lib.sh SIG_MAX $m"
	[ -f "$c" ] || { echo "note: no $c: signature format not checked" >&2; return 0; }
	v=$(sed -n 's/^#define HEADER "\([^"]*\)".*/\1/p' "$c")
	[ "$v" = "$h" ] || die "cortex-sigverify.c HEADER '$v' is not tools/release/lib.sh SIG_HEADER '$h'"
	v=$(sed -n 's/^#define SIG_MAX[[:space:]]*\([0-9]*\).*/\1/p' "$c")
	[ "$v" = "$m" ] || die "cortex-sigverify.c SIG_MAX '$v' is not tools/release/lib.sh SIG_MAX $m"
	# DATA_MAX: a number or a product such as (1024 * 1024)
	v=$(sed -n 's|^#define DATA_MAX[[:space:]]*\([0-9 ()*]*[0-9)]\).*|\1|p' "$c")
	[ -n "$v" ] && [ "$((v))" = "$d" ] ||
		die "cortex-sigverify.c DATA_MAX '$v' is not tools/release/lib.sh DATA_MAX $d"
	for a in $algs; do
		grep -q "{ \"$a\"," "$c" || die "cortex-sigverify.c does not check $a (tools/release/lib.sh SIG_ALGS)"
		row=$(grep -m1 -o "{ \"$a\", \"[^\"]*\", [0-9]* }" "$c")
		[ -n "$row" ] && grep -qxF -- "$row" <<<"$(grep -F "{ \"$a\"," <<<"$f")" ||
			die "cortex-sigverify.c has $a as '$row', tools/release/lib.sh as '$(grep -F "{ \"$a\"," <<<"$f")'"
	done
}

# The v-tag rule, as cortex-update's parse_version has it (an ERE)
release_tag_re() {
	grep -m1 -F "const m = match(v ?? '', /^v" "$CORTEX_UPDATE_UC" | sed 's|^.*, /||; s|/);[[:space:]]*$||' || true
}

# A release tag (a tag build in CI, or any RELEASE starting with v) must be
# one the updater takes as a version, else no router would ever offer it
check_release_tag() {
	local re
	[ "${GITHUB_REF_TYPE:-}" = tag ] || case $RELEASE in v*) ;; *) return 0 ;; esac
	[ -f "$CORTEX_UPDATE_UC" ] || die "no $CORTEX_UPDATE_UC: cannot check the release tag"
	re=$(release_tag_re)
	[ -n "$re" ] || die "update.uc parse_version: no v-tag regex found"
	printf '%s' "$RELEASE" | grep -Eqx -- "$re" ||
		die "release tag '$RELEASE' is not a v-tag the updater accepts ($re)"
}

# ssh_kex_last CONFIG SYMBOL: the last line of CONFIG that sets
# CONFIG_DROPBEAR_SYMBOL (=value or "is not set"); kconfig keeps the last one
ssh_kex_last() {
	grep -E "^(# )?CONFIG_DROPBEAR_$2([= ]|\$)" "$1" | tail -n1 || true
}
# check_ssh_kex CONFIG WHAT: CONFIG (a diffconfig or .config) selects every
# SSH_KEX symbol
check_ssh_kex() {
	local k
	for k in $SSH_KEX; do
		[ "$(ssh_kex_last "$1" "${k#*:}")" = "CONFIG_DROPBEAR_${k#*:}=y" ] ||
			die "$2 has no CONFIG_DROPBEAR_${k#*:}=y: dropbear would not offer ${k%%:*} (SSH_KEX)"
	done
}
# check_ssh_kex_kept CONFIG WHAT: a config layered on the test config
# (debug.diffconfig) turns no SSH_KEX symbol off
check_ssh_kex_kept() {
	local k l
	[ -f "$1" ] || return 0
	for k in $SSH_KEX; do
		l=$(ssh_kex_last "$1" "${k#*:}")
		[ -z "$l" ] || [ "$l" = "CONFIG_DROPBEAR_${k#*:}=y" ] ||
			die "$2 turns CONFIG_DROPBEAR_${k#*:} off: dropbear would not offer ${k%%:*} (SSH_KEX)"
	done
}

# Names shared by the slot-B trial machinery: each must appear verbatim in
# every file that writes or reads it (a glob needs one matching file).
lint_contract() {
	local name files f
	while read -r name files; do
		set -f
		for f in $files; do
			set +f
			# a glob expands here: grep -q succeeds if any file matches
			# shellcheck disable=SC2086
			grep -qsF -- "$name" "$TOP"/$f || die "slot contract: $f does not mention $name"
			set -f
		done
		set +f
	done <<'EOF'
/tmp/keepalive configs/files/sbin/g2425g-deadman configs/files/usr/share/rpcd/ucode/g2425g-slot.uc
/tmp/deadman.pid configs/files/sbin/g2425g-deadman configs/files/etc/rc.local configs/files/etc/init.d/g2425g-bootcount configs/files/usr/share/rpcd/ucode/g2425g-slot.uc
/tmp/deadman.state configs/files/sbin/g2425g-deadman configs/files/usr/share/rpcd/ucode/g2425g-slot.uc
/etc/g2425g-commit-pending configs/files/etc/init.d/g2425g-bootcount configs/files/usr/share/rpcd/ucode/g2425g-slot.uc packages/g2425g-voice/files/g2425g-voice.run openwrt-patches/*.patch
/tmp/g2425g-boot-healthy configs/files/etc/init.d/g2425g-bootcount packages/g2425g-voice/files/g2425g-voice.run
/tmp/g2425g-bootcount-gave-up configs/files/etc/init.d/g2425g-bootcount packages/g2425g-voice/files/g2425g-voice.run openwrt-patches/*.patch
/tmp/g2425g-bootcount.pid configs/files/etc/init.d/g2425g-bootcount configs/files/usr/share/rpcd/ucode/g2425g-slot.uc
/g2425g-slots configs/files/usr/sbin/g2425g-slots configs/files/usr/share/rpcd/ucode/g2425g-slot.uc
/g2425g-other-slot configs/files/usr/sbin/g2425g-slots openwrt-patches/*.patch
EOF
}

# The G-2425G's pages are in its child repository, the values they quote here
lint_nokia_pages() {
	local m=$1 f ip
	ip=$(sed -n "s/^set network\.lan\.ipaddr='\([0-9.]*\)'.*/\1/p" "$TOP/configs/files/etc/uci-defaults/99-g2425g-slotb-test" | sort -u)
	for f in README.md notes/install-guide.md; do
		grep -q "$m minutes" "$CHILD/$f" || die "$f does not say \"$m minutes\" (release LIMIT in sbin/g2425g-deadman)"
		grep -qF "https://$ip/" "$CHILD/$f" || die "$f does not open https://$ip/ (LAN address in 99-g2425g-slotb-test)"
	done
}

# Drift checks that need no OpenWrt tree (run by prepare, and on their own)
stage_lint() {
	local m f
	m=$(deadman_minutes)
	check_patch_files
	for f in installer/install.sh installer/install-from-pc.ps1; do
		grep -q "$m minutes" "$TOP/$f" || die "$f does not say \"$m minutes\" (release LIMIT in sbin/g2425g-deadman)"
	done
	if [ -z "$DEVICE_DIR" ] && [ "$CHILD" != "$TOP" ]; then lint_nokia_pages "$m"; fi
	grep -q "$m min dead-man" "$TOP/configs/files/lib/g2425g/flavour.sh" ||
		die "lib/g2425g/flavour.sh does not say \"$m min dead-man\" (release LIMIT in sbin/g2425g-deadman)"
	grep -q "dead-man $m min" "$TOP/notes/release-pipeline.md" ||
		die "notes/release-pipeline.md does not say \"dead-man $m min\" (release LIMIT in sbin/g2425g-deadman)"
	addon_kb >/dev/null
	check_tls_config "$TOP/configs/g2425g-test.diffconfig"
	grep -Eq "^UBI_AT=$UBI_AT_HEX([[:space:]]|\$)" "$TOP/installer/install.sh" ||
		die "installer/install.sh does not put UBI at $UBI_AT_HEX (tools/flash/common.h)"
	# the feed checks only on a feed at the pin: before prepare updates it,
	# the old checkout is not what this build ships (prepare checks again)
	local ua="updater assets, UI depends and UI TLS after the feeds"
	# (and for another device not before configs/feed-patches are in)
	if [ -z "$DEVICE_DIR" ] && [ -f "$CORTEX_UPDATE_UC" ] && feed_at_pin; then
		check_updater_assets; check_release_tag; ua="updater assets"
		if [ -f "$CORTEX_APP_MK" ]; then check_cortex_depends; ua="$ua, UI depends"; fi
		if [ -d "$CORTEX_FEED/packages" ]; then check_cortex_tls; ua="$ua, UI TLS"; fi
	fi
	lint_contract
	check_own_feeds
	[ ! -f "$OPENWRT_DIR/feeds.conf.default" ] || check_openwrt_feeds
	check_ssh_kex "$TOP/configs/g2425g-test.diffconfig" configs/g2425g-test.diffconfig
	check_ssh_kex_kept "$TOP/configs/debug.diffconfig" configs/debug.diffconfig
	log "lint: dead-man $m min, UBI at $UBI_AT_HEX, kernel max $KERNEL_MAX_HEX, TLS on OpenSSL, $ua, slot contract, own feeds off, SSH key exchange"
}

# "## What's new in RELEASE": the commit subjects since the previous v* tag,
# one bullet each, without merges and commits that only touch docs, notes
# or CI (the box's update popup shows this section)
changelog() {
	local prev range c subj files
	prev=${CHANGES_FROM:-$(git -C "$TOP" describe --tags --abbrev=0 --match 'v[0-9]*' HEAD^ 2>/dev/null || true)}
	range=${prev:+$prev..}HEAD
	echo "$NOTES_HEADING in $RELEASE"
	echo
	# Hand-written, plain-language notes win: notes/releases/<tag>.md
	# in the router's own repository
	if [ -f "$CHILD/notes/releases/$RELEASE.md" ]; then
		sed -e '/^# /d' "$CHILD/notes/releases/$RELEASE.md"
		echo
		return
	fi
	[ -n "$prev" ] || echo "First release."
	changelog_commits "$TOP" "$range"
	changelog_cortex "$prev"
	[ -z "$prev" ] || printf '\nChanges since %s.\n' "$prev"
	echo
}

# One bullet per commit subject in RANGE of the git tree DIR
changelog_commits() {
	local dir=$1 range=$2 c subj files
	git -C "$dir" log --no-merges --format=%H "$range" | while read -r c; do
		subj=$(git -C "$dir" log -1 --format=%s "$c")
		case "$subj" in
		docs:*|doc:*|notes:*|notes/*|ci:*|README*|Merge\ *|tools:*|research:*|vpn-bench:*|bench:*) continue ;;
		esac
		files=$(git -C "$dir" diff-tree --no-commit-id --name-only -r "$c" |
			grep -Ev '^(notes/|handoff/|docs/|ci/|\.github/)|\.md$' || true)
		[ -n "$files" ] || continue
		# Markdown: keep the subject as text
		printf -- '- %s\n' "$(printf '%s' "$subj" | sed 's/[<>]/\\&/g')"
	done
}

# The web UI's part: the cortex feed's commits from its pin at the previous
# tag to its pin now. A tag from before the split has no pin; then from
# CORTEX_SPLIT, the feed's first commit of its own (the ones before it are
# in this repository's log). The feed is a full clone (src-git-full).
CORTEX_SPLIT=dcce45e85cd83d34c08796bf815e84cf35cf7cc3
cortex_pin() { sed -n 's|^src-git-full cortex [^^]*\^\([0-9a-f]*\).*|\1|p'; }
cortex_url() { sed -n 's|^src-git-full cortex \([^^]*\)\^.*|\1|p'; }
# the cortex files lint checks are this build's: given by hand (the lint
# tests), or a feed checked out at configs/feeds.conf's pin
feed_at_pin() {
	case $CORTEX_UPDATE_UC in "$OPENWRT_DIR"/feeds/cortex/*) ;; *) return 0 ;; esac
	local pin
	pin=$(cortex_pin < "$TOP/configs/feeds.conf")
	[ -n "$pin" ] && [ "$(git -C "$OPENWRT_DIR/feeds/cortex" rev-parse HEAD 2>/dev/null)" = "$pin" ]
}
changelog_cortex() {
	local prev=$1 old='' new feed=$OPENWRT_DIR/feeds/cortex
	new=$(cortex_pin <"$TOP/configs/feeds.conf")
	[ -n "$new" ] || die "changelog: no cortex pin in configs/feeds.conf"
	[ -z "$prev" ] || old=$(git -C "$TOP" show "$prev:configs/feeds.conf" 2>/dev/null | cortex_pin)
	old=${old:-$CORTEX_SPLIT}
	[ "$old" != "$new" ] || return 0
	git -C "$feed" cat-file -e "$old^{commit}" 2>/dev/null && git -C "$feed" cat-file -e "$new^{commit}" 2>/dev/null ||
		die "changelog: $feed does not have the cortex commits $old..$new (run prepare)"
	changelog_commits "$feed" "$old..$new"
}

write_notes() {
	local fac=$1 sup=$2 fac415=$3 sup415=$4 kl mins
	kl=$(u32le "$DIST/$fac" $((0x50)))
	mins=$(deadman_minutes)
	changelog > "$DIST/release-notes.md"
	cat >> "$DIST/release-notes.md" <<EOF
## About

DTTOS for the Nokia G-2425G (EcoNet EN7528), based on OpenWrt, installed into
the second firmware slot. Installing never touches the stock firmware in slot A, and the first
boot is a one-shot trial: if you do not click **Keep OpenWrt** in the web UI
within $mins minutes, or the box restarts, it goes back to stock by itself.

Read the [README](https://github.com/$REPO#readme) before installing.

## Install in one line

Log in to the **stock firmware's root shell** (telnet or SSH) and paste:

\`\`\`
$(release_oneliner "$BASE_URL" "$ISHA")
\`\`\`

The box needs internet access for this. \`-k\` is there because the stock curl
has no CA certificates; the SHA-256 in the line pins install.sh, and
install.sh pins every file it downloads.

**No internet on the stock firmware?** Connect a Linux or macOS PC to a LAN
port and run on the PC:

\`\`\`
curl -fsSL $BASE_URL/install-from-pc.sh | sh
\`\`\`

On a **Windows** PC instead, open PowerShell (no admin needed) and run:

\`\`\`
irm $BASE_URL/install-from-pc.ps1 | iex
\`\`\`

Either one downloads and verifies the release, serves it on your LAN, and prints the
line to paste into the stock shell (it can also run it over SSH for you).

After the reboot open https://192.168.1.254/, set a password, and click
**Keep OpenWrt**.

WiFi is on after a new install or a factory reset. The name starts with \`DTTOS-\`
and the password is the serial number on the router's label (like
\`ALCL0123ABCD\`, in capitals, no spaces). Change both in the setup. If the
serial can't be read, WiFi stays off. An update never changes your WiFi settings.

## Manual install

\`\`\`
cd /tmp
for f in $TOOLS $fac SHA256SUMS; do curl -kfsSLO $BASE_URL/\$f; done
grep -v -e install -e sysupgrade SHA256SUMS > s.sum && sha256sum -c s.sum
chmod +x $TOOLS
./bootflag show                              # commit=0 next_active=0 active=0
./slotcompose --check-stock /dev/mtd2
./slotcompose $fac /dev/mtd2 slotb.bin
./slotwrite /dev/mtd4 image1 slotb.bin --ubi-at $UBI_AT_HEX           # dry run
./slotwrite /dev/mtd4 image1 slotb.bin --ubi-at $UBI_AT_HEX --write
mkdir -p /tmp/flag-save
./bootflag oneshot-slot1 --write --save-dir /tmp/flag-save
reboot
\`\`\`

Copy /tmp/flag-save off the box before the reboot. Details, updating and the
way back to stock: [README](https://github.com/$REPO#readme).

## Updating an installed box

Boxes running a release show this update in the web UI (Settings > System >
Firmware, and a popup) and install it with one click. By hand: use
\`$sup\` with sysupgrade (LuCI: System > Backup / Flash Firmware).

An update can go into the firmware slot that is not running, so the version you
have stays on the router as the way back. The first time, this erases the stock
firmware. The router asks you before that, keeps no copy of it, and never does it
for an update at night or by hand. Make your own backup first:
[install guide](https://github.com/$REPO/blob/main/notes/install-guide.md#2-back-up-everything-first).

## G-2425G-A with 41.5 MiB firmware slots

This is hardware version 3TN00562DBAA. The install lines above work there too:
the installer recognises the flash layout and takes the image made for it.
OpenWrt has run on one such router. **It had no fibre internet**, because its
optics chip is not supported yet; the LAN ports and WiFi drivers start. The
stock firmware stays in slot A, and "Return to stock" under Settings > Management >
Backup and Restart goes back to it. The manual install and \`$sup\`
are not for this router: updates by hand use \`$sup415\`.

## Files

| File | What |
|---|---|
| install.sh | installer for the stock firmware's shell |
| install-from-pc.sh | offline helper for a Linux or macOS PC on the box's LAN |
| install-from-pc.ps1 | the same for a Windows PC (PowerShell) |
| ${TOOLS// /, } | static MIPS tools the installer runs (source: tools/flash) |
| $fac | slot-B image without the stock loader (slotcompose adds the box's own) |
| $sup | sysupgrade image for a box that already runs OpenWrt |
| $fac415 | the slot-B image for 41.5 MiB slots |
| $sup415 | the sysupgrade image for 41.5 MiB slots |
| $VOICE_ADDON | voice add-on: Asterisk for the phone port (Settings > Phone installs it) |
| $SUMS_ASSET | SHA-256 of every file |
| $SIG_ASSET | the owner's signature of $SUMS_ASSET (Ed25519 and post-quantum ML-DSA-65), added before the release is marked latest |

Kernel image 0x$(printf %x "$kl") bytes (the stock loader takes up to $KERNEL_MAX_HEX).
Built from $(git -C "$TOP" rev-parse HEAD) on OpenWrt $OPENWRT_BASE.
No Nokia or vendor binaries are included: the stock boot loader slot B needs
is copied from your own slot A by slotcompose.
EOF
}

# README: replace the block between the one-liner markers with this
# release's lines (run after bundle; the workflow's publish job commits it
# to main once the release is out)
stage_readme() {
	[ -f "$DIST/install.sh" ] || die "run the bundle stage first"
	local isha
	isha=$(sha256sum "$DIST/install.sh" | cut -d' ' -f1)
	python3 - "$CHILD/README.md" "$RELEASE" "$BASE_URL" "$(release_oneliner "$BASE_URL" "$isha")" <<'PYEOF'
import re, sys
p, rel, url, oneliner = sys.argv[1:]
s = open(p).read()
# the PC helpers go through GitHub's latest-release link: each release's
# copy is pinned to that release, so they always install the newest one
latest = url.rsplit("/download/", 1)[0] + "/latest/download"
block = f"""<!-- one-liner:begin (ci/build.sh readme) -->
Release **{rel}**. On the stock firmware's root shell, with internet:

```
{oneliner}
```

Without internet on the stock firmware, on a Linux or macOS PC on the box's LAN:

```
curl -fsSL {latest}/install-from-pc.sh | sh
```

On a Windows PC on the box's LAN, in PowerShell (the PC needs internet, the box doesn't).
One run does everything and always installs the latest release:

```
irm {latest}/install-from-pc.ps1 | iex
```
<!-- one-liner:end -->"""
n = re.subn(r"<!-- one-liner:begin.*?<!-- one-liner:end -->", lambda m: block, s, flags=re.S)
if n[1] != 1:
    sys.exit("README.md: one-liner markers not found")
open(p, "w").write(n[0])
PYEOF
	log "README.md one-liners set to $RELEASE"
}

# name=value lines for tools/release (sign.sh, check.sh): the release
# facts live here, the tools do not repeat them
# (FACTS_FEEDS=file: the cortex feed from another feeds.conf, e.g. a
# tag's, which check.sh passes)
stage_facts() {
	local feeds=${FACTS_FEEDS:-$TOP/configs/feeds.conf} p
	[ -f "$feeds" ] || die "no $feeds"
	printf 'repo=%s\nsums=%s\nsig=%s\n' "$REPO" "$SUMS_ASSET" "$SIG_ASSET"
	for p in $PROFILES; do
		printf 'sysupgrade=%s\n' "$IMG_BASE-$p-squashfs-sysupgrade.bin"
	done
	printf 'cortex_url=%s\ncortex_pin=%s\n' "$(cortex_url <"$feeds")" "$(cortex_pin <"$feeds")"
}

stages=("$@")
[ ${#stages[@]} -gt 0 ] || stages=(prepare build bundle)
for s in "${stages[@]}"; do
	case "$s" in
	prepare) stage_prepare ;;
	build) stage_toolchain; stage_image ;;
	toolchain) stage_toolchain ;;
	restored) stage_restored ;;
	image) stage_image ;;
	bundle) stage_bundle ;;
	check) stage_check ;;
	readme) stage_readme ;;
	notes) changelog ;;
	tckey) stage_tckey ;;
	base) echo "$OPENWRT_BASE" ;;
	target) [ ! -f "$KERNEL_LIST" ] || echo "$TARGET" ;;
	facts) stage_facts ;;
	cortex) stage_cortex ;;
	lint) stage_lint ;;
	*) die "unknown stage $s" ;;
	esac
done
