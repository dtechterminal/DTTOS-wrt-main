#!/bin/sh
# build.sh OUT [OPENWRT]: vpntest for this PC and, with a built OpenWrt, for the router (static)
here=$(cd "$(dirname "$0")" && pwd); mkdir -p "$1" || exit 1
${CC:-cc} -O2 -Wall -o "$1/vpntest" "$here/vpntest.c" || exit 1
[ -n "${2:-}" ] || exit 0
TC=$(echo "$2"/staging_dir/toolchain-*/bin); export STAGING_DIR=$2/staging_dir
"$TC"/*-openwrt-linux-musl-gcc -O2 -static -s -o "$1/vpntest.router" "$here/vpntest.c"
