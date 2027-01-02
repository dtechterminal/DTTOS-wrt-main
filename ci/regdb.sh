#!/usr/bin/env bash
# ci/regdb.sh - the WiFi rules of each country (wireless-regdb) are the newest
# release of kernel.org.
#
# OpenWrt has them as a package of its own tree, and is at times months behind.
# While it is, configs/regdb.pin has the version, the checksum and the signer of
# the newer release, for every router. A build leaves the pin out by itself once
# OpenWrt (OPENWRT_BASE in ci/build.sh) has the same release or a newer one;
# "watch" then says that the file can go. There is no other place for a version.
#
#   newest          what kernel.org has: VERSION SHA256
#   watch           what there is to do: nothing (no output), "pin VERSION" or
#                   "drop VERSION" (our OpenWrt has it: remove the pin)
#   pin             write configs/regdb.pin for the newest release, after its
#                   checksum and its signature were checked
#   verify          the release of the pin has that checksum and that signer
#   apply TREE      the pin into an OpenWrt tree (ci/build.sh prepare)
#   undo TREE       OpenWrt's own package again
#
# 3: kernel.org or OpenWrt could not be read, which is never "nothing to do".
# Tests: REGDB_ORG, REGDB_KEY, OPENWRT_RAW (addresses), REGDB_PIN (file),
# REGDB_SIGNER (fingerprint).
set -euo pipefail

TOP=$(cd "$(dirname "$0")/.." && pwd)
PIN=${REGDB_PIN:-$TOP/configs/regdb.pin}
ORG=${REGDB_ORG:-https://cdn.kernel.org/pub/software/network/wireless-regdb}
RAW=${OPENWRT_RAW:-https://raw.githubusercontent.com/openwrt/openwrt}
PKG=package/firmware/wireless-regdb/Makefile
# Who signs the releases: the maintainer of wireless-regdb, with the key that
# kernel.org gives out for this person (the address is OpenPGP's web key directory)
SIGNER=${REGDB_SIGNER:-B3F2469D78D78BD09D366F37C94035C21B4F2AEB}
KEY=${REGDB_KEY:-https://www.kernel.org/.well-known/openpgpkey/hu/n8wmzzo538ok6hb76e76ykz6mndrw1oa?l=wens}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

die() { echo "ci/regdb.sh: $*" >&2; exit 1; }
blind() { echo "ci/regdb.sh: cannot look: $*" >&2; exit 3; }
fetch() { curl -fsSL --retry 2 -m 120 -o "$2" "$1" || blind "$1"; }
is_version() { [[ $1 =~ ^20[0-9]{2}\.[01][0-9]\.[0-3][0-9]$ ]]; }
# a version is a date with fixed places, so the order of the text is the order in time
newer() { [[ $1 > $2 ]]; }

newest() {
	local line sum file
	fetch "$ORG/sha256sums.asc" "$WORK/sums"
	line=$(grep -E '^[0-9a-f]{64}  wireless-regdb-20[0-9.]{8}\.tar\.xz$' "$WORK/sums" | sort -k2 | tail -n 1) || blind "$ORG/sha256sums.asc names no release"
	read -r sum file <<<"$line"
	file=${file#wireless-regdb-}; file=${file%.tar.xz}
	is_version "$file" || blind "$ORG/sha256sums.asc: what is release $file?"
	echo "$file $sum"
}

package_version() {
	local v
	v=$(sed -n 's/^PKG_VERSION:=//p' "$1")
	is_version "$v" || return 1
	echo "$v"
}

# VERSION, SHA256 and SIGNED_BY of the pin
read_pin() {
	local k v
	VERSION='' SHA256='' SIGNED_BY=''
	while IFS='=' read -r k v; do
		case $k in
		VERSION) VERSION=$v ;; SHA256) SHA256=$v ;; SIGNED_BY) SIGNED_BY=$v ;;
		''|'#'*) ;;
		*) die "$PIN: what is $k?" ;;
		esac
	done < "$PIN"
	is_version "$VERSION" || die "$PIN: no version"
	[[ $SHA256 =~ ^[0-9a-f]{64}$ ]] || die "$PIN: no checksum"
	[ "$SIGNED_BY" = "$SIGNER" ] || die "$PIN: signed by ${SIGNED_BY:-nobody}, not by $SIGNER"
}

# release VERSION SHA256: that file has this checksum and a good signature of SIGNER.
# kernel.org signs the .tar inside the .tar.xz.
release() {
	local f=wireless-regdb-$1.tar
	fetch "$ORG/$f.xz" "$WORK/$f.xz"
	[ "$(sha256sum "$WORK/$f.xz" | cut -d' ' -f1)" = "$2" ] || die "$f.xz does not have the checksum $2"
	fetch "$ORG/$f.sign" "$WORK/$f.sign"
	fetch "$KEY" "$WORK/key"
	xz -dc "$WORK/$f.xz" > "$WORK/$f" || die "$f.xz is damaged"
	mkdir -p -m 700 "$WORK/gpg"
	gpg --homedir "$WORK/gpg" --batch -q --import "$WORK/key" 2>/dev/null || die "the signer's key cannot be read"
	# the last word of VALIDSIG is the main key, whichever subkey signed
	gpg --homedir "$WORK/gpg" --batch --status-fd 1 --verify "$WORK/$f.sign" "$WORK/$f" 2>/dev/null |
		grep -q "^\[GNUPG:\] VALIDSIG .* $SIGNER\$" || die "$f has no good signature of $SIGNER"
}

base_version() {
	local rev
	rev=$(sed -n 's/^OPENWRT_BASE=\([0-9a-f]\{40\}\)$/\1/p' "$TOP/ci/build.sh")
	[ -n "$rev" ] || die "ci/build.sh: no OPENWRT_BASE"
	fetch "$RAW/$rev/$PKG" "$WORK/base"
	package_version "$WORK/base" || blind "$RAW/$rev/$PKG: no version"
}

watch() {
	local new base have
	new=$(newest) || exit $?
	new=${new% *}
	base=$(base_version) || exit $?
	have=$base
	if [ -f "$PIN" ]; then
		read_pin
		if newer "$VERSION" "$base"; then have=$VERSION; else echo "drop $base"; fi
	fi
	! newer "$new" "$have" || echo "pin $new"
}

pin() {
	local new
	new=$(newest) || exit $?
	release "${new% *}" "${new#* }"
	cat > "$PIN" <<-E
		# The WiFi rules of each country, newer than OpenWrt's: ci/regdb.sh. Written by
		# "ci/regdb.sh pin"; "ci/regdb.sh watch" says when OpenWrt has caught up.
		VERSION=${new% *}
		SHA256=${new#* }
		SIGNED_BY=$SIGNER
	E
	echo "${new% *}"
}

verify() {
	[ -f "$PIN" ] || { echo "no pin: the WiFi rules are OpenWrt's"; return 0; }
	read_pin
	release "$VERSION" "$SHA256"
	echo "wireless-regdb $VERSION: the pin fits, signed by $SIGNED_BY"
}

undo() { git -C "$1" checkout -q HEAD -- "$PKG"; }

apply() {
	local base l
	undo "$1"
	base=$(package_version "$1/$PKG") || die "$1/$PKG: no version"
	[ -f "$PIN" ] || { echo "WiFi rules $base (OpenWrt's)"; return 0; }
	read_pin
	newer "$VERSION" "$base" || { echo "WiFi rules $base (OpenWrt's; configs/regdb.pin has $VERSION and can go)"; return 0; }
	sed -i -e "s|^PKG_VERSION:=.*|PKG_VERSION:=$VERSION|" -e "s|^PKG_RELEASE:=.*|PKG_RELEASE:=1|" \
		-e "s|^PKG_HASH:=.*|PKG_HASH:=$SHA256|" "$1/$PKG"
	for l in "VERSION:=$VERSION" "RELEASE:=1" "HASH:=$SHA256"; do
		[ "$(grep -cxF "PKG_$l" "$1/$PKG")" = 1 ] || die "OpenWrt's package looks different: PKG_$l is not in it once"
	done
	echo "WiFi rules $VERSION (configs/regdb.pin)"
}

case ${1:-} in
newest|watch|pin|verify) "$1" ;;
apply|undo) [ -d "${2:-}" ] || die "$1 needs a directory"; "$1" "$2" ;;
*) die "usage: newest|watch|pin|verify|apply TREE|undo TREE (see the head of this file)" ;;
esac
