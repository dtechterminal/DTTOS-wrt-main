#!/bin/sh
# The OpenWrt base commit is typed once, ci/build.sh OPENWRT_BASE. Texts and
# tools ask for it (ci/build.sh base). notes/ tell what was true at their date.
base=$(sed -n 's/^OPENWRT_BASE=\([0-9a-f]\{40\}\)$/\1/p' ci/build.sh)
[ -n "$base" ] || { echo "no OPENWRT_BASE in ci/build.sh"; exit 1; }
hits=$(grep -rnF --exclude-dir=notes -- "$base" ci configs/*.conf configs/*.diffconfig installer packages tools openwrt-patches/README* .github ./*.md |
	grep -v '^ci/build\.sh:[0-9]*:OPENWRT_BASE=')
[ -z "$hits" ] || { echo "the OpenWrt base is also typed out in:"; echo "$hits"; exit 1; }
