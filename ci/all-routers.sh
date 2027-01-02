#!/usr/bin/env bash
# ci/all-routers.sh CHILD... - the images of several routers from one OpenWrt tree.
#
# Each CHILD is a checkout of a router's repository. The first one builds the
# compiler, the kernel and the packages, the next ones only what is their own:
# the board's device tree, the files and the image. Give the Nokia first, it has
# the most packages. All of them are built from this checkout, whatever their
# parent.lock says. One router alone: its own build.sh.
#
#   OPENWRT_DIR  the tree (default ./openwrt)
#   DIST         DIST/<child>/ gets the images, DIST/<child>.log what was said
#                (default ./dist)
#   and what ci/build.sh reads: JOBS, CCACHE, RELEASE, MAKE_WRAP
#
# A router that fails does not stop the others. The exit code is 1 then.
set -euo pipefail
TOP=$(cd "$(dirname "$0")/.." && pwd)
die() { echo "ci/all-routers.sh: $*" >&2; exit 2; }
[ $# -gt 0 ] || die "which routers? Give the folders of their repositories"
OPENWRT_DIR=$(realpath -m "${OPENWRT_DIR:-$TOP/openwrt}")
DIST=$(realpath -m "${DIST:-$TOP/dist}")
for c; do [ -f "$c/device/device.sh" ] && [ -x "$c/build.sh" ] || die "$c is not a router's repository"; done

mkdir -p "$DIST"
exec 9> "$OPENWRT_DIR.lock"
flock -n 9 || die "another build uses $OPENWRT_DIR"
bad=0
for c; do
	c=$(realpath "$c"); n=$(basename "$c"); t=$SECONDS
	echo "$n: building, see $DIST/$n.log"
	# REPO and DEVICE_DIR are each router's own
	if env -u REPO -u DEVICE_DIR PARENT_DIR="$TOP" OPENWRT_DIR="$OPENWRT_DIR" DIST="$DIST/$n" \
		"$c/build.sh" prepare build bundle > "$DIST/$n.log" 2>&1 9>&-; then r=done; else r=FAILED bad=1; tail -n 5 "$DIST/$n.log" >&2; fi
	t=$((SECONDS - t))
	printf '%s: %s in %d:%02d\n' "$n" "$r" $((t / 60)) $((t % 60))
done
exit $bad
