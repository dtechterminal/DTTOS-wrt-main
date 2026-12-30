#!/bin/sh
# ci/ssot.d/tls.sh: the directory with the CA certificates as one file each
# is made by ca-certificates (an OpenWrt patch) and read by https-dns-proxy
# (a feed patch). Both must name the same one: with another name the proxy
# quietly takes the whole bundle and 0.6 MB more for each resolver.
set -e
made=$(cat openwrt-patches/*-ca-certificates-*.patch | sed -n 's/^+.*\$(INSTALL_DIR) \$(1)\(\/etc\/ssl\/[a-z-]*\)$/\1/p' | sort -u)
read_=$(sed -n "s/^+readonly caHashedDir='\([^']*\)'$/\1/p" configs/feed-patches/packages/*-https-dns-proxy-ca-directory.patch)
[ -n "$made" ] && [ "$made" = "$read_" ] && exit 0
echo "ssot tls: ca-certificates makes '$made', https-dns-proxy reads '$read_'" >&2
exit 1
