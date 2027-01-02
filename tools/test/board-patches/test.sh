#!/bin/sh
# Host test of ci/build.sh prepare_tree: the OpenWrt tree is the base, our
# openwrt-patches/ and then the patches of the child's device directory, and
# an existing tree with anything else is refused. Uses a small repository in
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
# the country rules have a test of their own (tools/test/regdb-pin)
mkdir -p "$W/p/ci"; printf '#!/bin/sh\n' > "$W/p/ci/regdb.sh"; chmod +x "$W/p/ci/regdb.sh"

# prepare DEVICE_DIR TREE: the real functions on the small repository
sed -n '/^patch_ids() /p; /^tree_patches() {$/,/^}$/p; /^prepare_tree() {$/,/^}$/p' "$TOP/ci/build.sh" > "$W/fn.sh"
is "the three functions are found" "$(grep -c '^[a-z_]*() {' "$W/fn.sh")" 3
prepare() {
	TOP=$W/p DEVICE_DIR=$1 DEVICE=board OPENWRT_DIR=$2 OPENWRT_BASE=$base OPENWRT_URL=file://$W/up \
		bash -c 'set -euo pipefail; log() { :; }; die() { echo "$*" >&2; exit 1; }; . "$1"; prepare_tree' - "$W/fn.sh" \
		> "$W/log" 2>&1 && echo built || { grep -o 'patch-ids differ\|uncommitted changes' "$W/log" || cat "$W/log"; }
}
lines() { cat "$1/a" "$1/b" 2>/dev/null | tr '\n' ' '; }

is "no device: built" "$(prepare '' "$W/t0")" built
is "no device: base and our patches" "$(lines "$W/t0")" "base parent "
is "no device: the same tree again" "$(prepare '' "$W/t0")" built
is "a device without patches: the same tree" "$(prepare "$W/plain" "$W/t0")" built
is "a device with patches: built" "$(prepare "$W/one" "$W/t1")" built
is "a device with patches: they go on last, in order" "$(lines "$W/t1")" "base parent child-one board-one "
is "a device with patches: the same tree again" "$(prepare "$W/one" "$W/t1")" built
is "a tree without the device's patches is refused" "$(prepare "$W/one" "$W/t0")" "patch-ids differ"
is "a tree with a device's patches is refused without it" "$(prepare '' "$W/t1")" "patch-ids differ"
is "a tree of another device is refused" "$(prepare "$W/two" "$W/t1")" "patch-ids differ"
echo x >> "$W/t1/a"
is "uncommitted changes are refused" "$(prepare "$W/one" "$W/t1")" "uncommitted changes"
[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "board-patches: all passed"
