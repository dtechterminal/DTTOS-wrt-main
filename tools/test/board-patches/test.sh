#!/bin/sh
# Host test of ci/build.sh prepare_tree: the OpenWrt tree is the base, our
# openwrt-patches/ as commits, then the patches of the child's device directory
# in the files only, so that one tree serves several routers; an existing tree
# with anything else is refused. Uses a small repository in
# place of OpenWrt; no network.
. "$(dirname "$0")/../apart.sh"
set -eu
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fails=0
is() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: '$2', want '$3'"; fails=$((fails + 1)); fi; }
g() { git -C "$W/up" -c user.name=t -c user.email=t@example.net -c commit.gpgsign=false "$@"; }

# "OpenWrt": one commit, then the parent's patch and two children's
git init -q "$W/up"; echo base > "$W/up/a"; g add -A; g commit -qm base; base=$(g rev-parse HEAD)
g config uploadpack.allowAnySHA1InWant true
patch() {	# DIR FILE LINE: the commit that adds LINE to FILE, as a patch in DIR
	mkdir -p "$1"; echo "$3" >> "$W/up/$2"; g add -A; g commit -qm "$3"
	g format-patch -q -1 --start-number "$4" -o "$1"
}
patch "$W/p/openwrt-patches" a parent 1; parent=$(g rev-parse HEAD)
# changes the line after the parent's: applies only on top of it
patch "$W/one/openwrt-patches" a child-one 1
patch "$W/one/openwrt-patches" b board-one 2
g checkout -q "$parent"
patch "$W/two/openwrt-patches" a child-two 1
mkdir -p "$W/plain"

# prepare DEVICE_DIR TREE: the real functions on the small repository
sed -n '/^patch_ids() /p; /^parent_patches() /p; /^device_patches() {$/,/^}$/p; /^prepare_tree() {$/,/^}$/p; /^device_tree() {$/,/^}$/p; /^check_board_patches() {$/,/^}$/p' \
	"$TOP/ci/build.sh" > "$W/fn.sh"
is "the functions are found" "$(grep -c '^[a-z_]*() {' "$W/fn.sh")" 6
run() {	# DEVICE_DIR TREE COMMAND
	TOP=$W/p DEVICE_DIR=$1 DEVICE=board OPENWRT_DIR=$2 OPENWRT_BASE=$base OPENWRT_URL=file://$W/up TARGET=chip/sub KERNEL_LIST=$W/list \
		bash -c 'set -euo pipefail; log() { :; }; die() { echo "$*" >&2; exit 1; }; . "$1"; '"$3" - "$W/fn.sh" > "$W/log" 2>&1
}
prepare() {
	run "$1" "$2" prepare_tree && echo built || { grep -o 'patch-ids differ\|uncommitted changes\|do not apply' "$W/log" || cat "$W/log"; }
}
lines() { cat "$1/a" "$1/b" 2>/dev/null | tr '\n' ' '; }

is "no device: built" "$(prepare '' "$W/t0")" built
is "no device: base and our patches" "$(lines "$W/t0")" "base parent "
is "no device: the same tree again" "$(prepare '' "$W/t0")" built
is "a device without patches: the same tree" "$(prepare "$W/plain" "$W/t0")" built
is "a device with patches: built" "$(prepare "$W/one" "$W/t1")" built
is "a device with patches: they go on last, in order" "$(lines "$W/t1")" "base parent child-one board-one "
is "a device with patches: no commits of their own" "$(git -C "$W/t1" rev-parse HEAD)" "$(git -C "$W/t0" rev-parse HEAD)"
touch -d @1 "$W/t1/a"
is "a device with patches: the same tree again" "$(prepare "$W/one" "$W/t1")" built
is "a device with patches: its files are not written again" "$(stat -c %Y "$W/t1/a")" 1
is "the next device in the same tree" "$(prepare "$W/two" "$W/t1")" built
is "the next device: only its patches" "$(lines "$W/t1")" "base parent child-two "
is "the next device: the file of the one before is gone" "$([ -e "$W/t1/b" ] || echo gone)" gone
is "no device in the same tree" "$(prepare '' "$W/t1")" built
is "no device in the same tree: our patches only" "$(lines "$W/t1")" "base parent "
is "and the first device again" "$(prepare "$W/one" "$W/t1") $(lines "$W/t1")" "built base parent child-one board-one "

# somebody's own work in the tree
echo x >> "$W/t1/a"
is "uncommitted changes are refused" "$(prepare "$W/one" "$W/t1")" "uncommitted changes"
is "and for another device" "$(prepare "$W/two" "$W/t1")" "uncommitted changes"
git -C "$W/t1" add a
is "and when they are in the index" "$(prepare "$W/two" "$W/t1")" "uncommitted changes"
is "and they are still there" "$(tail -n 1 "$W/t1/a")" x
git -C "$W/t0" -c user.name=t -c user.email=t@example.net -c commit.gpgsign=false commit -q --allow-empty -m more
echo y >> "$W/t0/a"; git -C "$W/t0" -c user.name=t -c user.email=t@example.net -c commit.gpgsign=false commit -qam more
is "a commit that is no patch of ours is refused" "$(prepare '' "$W/t0")" "patch-ids differ"

# a tree from before: the device's patches are commits
git clone -q "$W/up" "$W/t2" 2>/dev/null; git -C "$W/t2" checkout -q "$parent"
git -C "$W/t2" -c user.name=t -c user.email=t@example.net -c commit.gpgsign=false am -q "$W"/one/openwrt-patches/*.patch
is "a tree from before" "$(prepare "$W/one" "$W/t2") $(lines "$W/t2")" "built base parent child-one board-one "
is "a tree from before: the patches are no commits now" "$(git -C "$W/t2" rev-parse HEAD)" "$parent"
is "a tree from before: the next device" "$(prepare "$W/two" "$W/t2") $(lines "$W/t2")" "built base parent child-two "

# patches that do not apply
mkdir -p "$W/bad/openwrt-patches"; sed 's/^ parent$/ other/' "$W/one/openwrt-patches/0001-child-one.patch" > "$W/bad/openwrt-patches/0001-x.patch"
is "patches that do not apply" "$(prepare "$W/bad" "$W/t2")" "do not apply"

# what a device may change when its chip has a shared kernel
g checkout -q "$parent"; mkdir -p "$W/up/target/linux/chip/dts" "$W/up/target/linux/chip/patches-6.18"
patch "$W/board/openwrt-patches" target/linux/chip/dts/x.dts board 1
mkdir -p "$W/kernel/openwrt-patches"; cp "$W/board/openwrt-patches/"* "$W/kernel/openwrt-patches/"
patch "$W/kernel/openwrt-patches" target/linux/chip/patches-6.18/9-x.patch kernel 2
scope() { run "$1" "$W/t3" 'prepare_tree; check_board_patches' && echo fine || grep -o 'change more than its board: [^ ]*\.patch' "$W/log"; }
: > "$W/list"
is "a board" "$(scope "$W/board")" fine
is "a board without patches" "$(scope "$W/plain")" fine
is "a change of the kernel" "$(scope "$W/kernel")" "change more than its board: target/linux/chip/patches-6.18/9-x.patch"
rm "$W/list"
is "a change of the kernel, for a chip without a shared one" "$(scope "$W/kernel")" fine
[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "board-patches: all passed"
