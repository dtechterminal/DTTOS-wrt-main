#!/usr/bin/env bash
# ci/sqlite.sh - SQLite is always the newest release of sqlite.org.
#
# OpenWrt's package feed has it, pinned in configs/feeds.conf, and is mostly
# days behind. While it is, configs/sqlite.pin has the version and checksums of
# the newer one, for every router; once the feed has caught up, that file goes
# away again. There is no other place for a version of SQLite. Its build
# options are CONFIG_SQLITE3_* in configs/g2425g-test.diffconfig.
#
#   newest          what sqlite.org has: VERSION URL SHA3-256
#   watch           what there is to do: nothing (no output), "pin VERSION",
#                   "feed VERSION" (OpenWrt's feed has it: bump feeds.conf) or
#                   "drop VERSION" (the pinned feed has it: remove the pin)
#   pin             write configs/sqlite.pin for the newest one, from the file
#                   itself, checked against sqlite.org's checksum
#   verify          the pin says what sqlite.org says, and the file is that one
#   apply FEED      the pin into the feed's package (ci/build.sh prepare)
#   undo FEED       the feed's package as it was
#   scan DIR        the programs under DIR with an SQLite of their own in them
#
# 3: sqlite.org or the feed could not be read, which is never "nothing to do".
# Tests: SQLITE_ORG, FEED_RAW (addresses), SQLITE_PIN, FEEDS_CONF (files).
set -euo pipefail

TOP=$(cd "$(dirname "$0")/.." && pwd)
PIN=${SQLITE_PIN:-$TOP/configs/sqlite.pin}
CONF=${FEEDS_CONF:-$TOP/configs/feeds.conf}
ORG=${SQLITE_ORG:-https://www.sqlite.org}
RAW=${FEED_RAW:-https://raw.githubusercontent.com/openwrt/packages}
PKG=libs/sqlite3/Makefile

die() { echo "ci/sqlite.sh: $*" >&2; exit 1; }
blind() { echo "ci/sqlite.sh: cannot look: $*" >&2; exit 3; }
fetch() { curl -fsSL --retry 2 -m "${2:-60}" "$1"; }
# 3.55.0 -> 3550000, as in the names of its files
number() { local a b c d; IFS=. read -r a b c d <<<"$1"; printf '%d%02d%02d%02d\n' "$a" "$b" "$c" "${d:-0}"; }
newer() { [ "$(number "$1")" -gt "$(number "$2")" ]; }
is_version() { [[ $1 =~ ^3\.[0-9]{1,2}\.[0-9]{1,2}(\.[0-9]{1,2})?$ ]]; }

newest() {
	local page line v url sum
	page=$(fetch "$ORG/download.html") || blind "$ORG/download.html"
	line=$(grep -E '^PRODUCT,3\.[0-9.]+,20[0-9]{2}/sqlite-autoconf-3[0-9]{6}\.tar\.gz,[0-9]+,[0-9a-f]{64}' <<<"$page" | tr -d '\r') || blind "$ORG/download.html names no source file"
	[ "$(wc -l <<<"$line")" = 1 ] || blind "$ORG/download.html names more than one source file"
	IFS=, read -r _ v url _ sum <<<"$line"
	is_version "$v" && [ "${url#*/}" = "sqlite-autoconf-$(number "$v").tar.gz" ] || blind "$ORG/download.html: $v and $url do not fit"
	echo "$v $url $sum"
}

# the version in a package file of the feed (stdin)
feed_version() {
	local v
	v=$(sed -n 's/^PKG_VERSION:=//p')
	is_version "$v" || return 1
	echo "$v"
}

# VERSION, URL, SHA3_256 and SHA256 of the pin
read_pin() {
	local k v
	VERSION='' URL='' SHA3_256='' SHA256=''
	while IFS='=' read -r k v; do
		case $k in
		VERSION) VERSION=$v ;; URL) URL=$v ;; SHA3_256) SHA3_256=$v ;; SHA256) SHA256=$v ;;
		''|'#'*) ;;
		*) die "$PIN: what is $k?" ;;
		esac
	done < "$PIN"
	is_version "$VERSION" || die "$PIN: no version"
	[[ $URL =~ ^20[0-9]{2}/sqlite-autoconf-$(number "$VERSION")\.tar\.gz$ ]] || die "$PIN: $URL is not the file of $VERSION"
	[[ $SHA3_256 =~ ^[0-9a-f]{64}$ && $SHA256 =~ ^[0-9a-f]{64}$ ]] || die "$PIN: no checksum"
}

# the file at URL with this SHA3-256 -> its SHA-256
sha256_of() {
	local f got
	f=$(mktemp)
	# shellcheck disable=SC2064
	trap "rm -f '$f'" EXIT
	fetch "$ORG/$1" 300 > "$f" || blind "$ORG/$1"
	got=$(python3 -I -c 'import hashlib, sys; print(hashlib.sha3_256(open(sys.argv[1], "rb").read()).hexdigest())' "$f")
	[ "$got" = "$2" ] || die "$ORG/$1 is not the file that its page describes"
	sha256sum "$f" | cut -d' ' -f1
}

pinned_feed() {
	local rev v
	rev=$(sed -n 's|^src-git\(-full\)* packages .*^\([0-9a-f]\{40\}\)$|\2|p' "$CONF")
	[ -n "$rev" ] || die "$CONF: no pin for packages"
	v=$(fetch "$RAW/$rev/$PKG" | feed_version) || blind "$RAW/$rev/$PKG"
	echo "$v"
}

watch() {
	local new feed head have
	new=$(newest) || exit $?
	new=${new%% *}
	feed=$(pinned_feed) || exit $?
	have=$feed
	if [ -f "$PIN" ]; then
		read_pin
		if ! newer "$VERSION" "$feed"; then echo "drop $feed"; else have=$VERSION; fi
	fi
	newer "$new" "$have" || return 0
	head=$(fetch "$RAW/HEAD/$PKG" | feed_version) || blind "$RAW/HEAD/$PKG"
	if newer "$new" "$head"; then echo "pin $new"; else echo "feed $head"; fi
}

pin() {
	local v url sum sha
	read -r v url sum <<<"$(newest)"
	[ -n "$v" ] || exit 3
	sha=$(sha256_of "$url" "$sum")
	cat > "$PIN" <<-E
		# SQLite, newer than the one of the package feed: ci/sqlite.sh. Written by
		# "ci/sqlite.sh pin" and removed when the feed has caught up.
		VERSION=$v
		URL=$url
		SHA3_256=$sum
		SHA256=$sha
	E
	echo "$v"
}

verify() {
	[ -f "$PIN" ] || { echo "no pin: SQLite is the feed's"; return 0; }
	read_pin
	local v url sum sha
	read -r v url sum <<<"$(newest)"
	[ -n "$v" ] || exit 3
	# an older one than today's is fine (this may be an old commit); then only
	# the file itself is looked at
	if [ "$v" = "$VERSION" ]; then [ "$url $sum" = "$URL $SHA3_256" ] || die "the pin of $VERSION is not what sqlite.org says"; fi
	sha=$(sha256_of "$URL" "$SHA3_256")
	[ "$sha" = "$SHA256" ] || die "the SHA256 of $VERSION in the pin is wrong"
	echo "SQLite $VERSION: the pin fits"
}

undo() { git -C "$1" checkout -q HEAD -- "$PKG"; }

apply() {
	local feed
	undo "$1"
	feed=$(feed_version < "$1/$PKG") || die "$1/$PKG: no version"
	[ -f "$PIN" ] || { echo "SQLite $feed (the feed's)"; return 0; }
	read_pin
	newer "$VERSION" "$feed" || { echo "SQLite $feed (the feed's; configs/sqlite.pin has $VERSION and can go)"; return 0; }
	sed -i -e "s|^PKG_VERSION:=.*|PKG_VERSION:=$VERSION|" \
		-e "s|^PKG_SRC_VERSION:=.*|PKG_SRC_VERSION:=$(number "$VERSION")|" \
		-e "s|^PKG_RELEASE:=.*|PKG_RELEASE:=1|" \
		-e "s|^PKG_SOURCE_URL:=.*|PKG_SOURCE_URL:=https://www.sqlite.org/${URL%/*}/|" \
		-e "s|^PKG_HASH:=.*|PKG_HASH:=$SHA256|" "$1/$PKG"
	for feed in "VERSION:=$VERSION" "SRC_VERSION:=$(number "$VERSION")" "SOURCE_URL:=https://www.sqlite.org/${URL%/*}/" "HASH:=$SHA256"; do
		[ "$(grep -cxF "PKG_$feed" "$1/$PKG")" = 1 ] || die "the feed's package looks different: PKG_$feed is not in it once"
	done
	echo "SQLite $VERSION (configs/sqlite.pin)"
}

# every program with SQLite inside has the first words of its files in it
scan() {
	grep -rlaF --exclude='libsqlite3.so*' 'SQLite format 3' "$1" || [ $? = 1 ]
}

case ${1:-} in
newest|watch|pin|verify) "$1" ;;
apply|undo|scan) [ -d "${2:-}" ] || die "$1 needs a directory"; "$1" "$2" ;;
*) die "usage: newest|watch|pin|verify|apply FEED|undo FEED|scan DIR (see the head of this file)" ;;
esac
