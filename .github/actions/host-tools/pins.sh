#!/bin/sh
# What the firmware's OpenWrt base pins, as NAME=value lines: the host tests of
# this repository and luci-cortex run on the same versions as the router.
# The base is ci/build.sh OPENWRT_BASE, so a base bump moves the tests too.
#   OPENWRT_RAW   where OpenWrt's files are read (default raw.githubusercontent.com)
set -e
base=$(RELEASE=test "$(dirname "$0")/../../../ci/build.sh" base)
raw=${OPENWRT_RAW:-https://raw.githubusercontent.com/openwrt/openwrt/$base}

# pin NAME MAKEFILE VARIABLE PATTERN
pin() {
	local v

	v=$(curl -fsSL --retry 3 "$raw/$2" | sed -n "s/^$3:=\($4\)\$/\1/p")
	[ -n "$v" ] || { echo "::error::no $3 in $2 of OpenWrt $base" >&2; exit 1; }
	echo "$1=$v"
}
echo "OPENWRT_BASE=$base"
pin UCODE_REV package/utils/ucode/Makefile PKG_SOURCE_VERSION '[0-9a-f]\{40\}'
pin FWTOOL_REV package/system/fwtool/Makefile PKG_SOURCE_VERSION '[0-9a-f]\{40\}'
pin OPENSSL_VER package/libs/openssl/Makefile PKG_VERSION '[0-9.]*'
pin OPENSSL_SHA256 package/libs/openssl/Makefile PKG_HASH '[0-9a-f]\{64\}'
