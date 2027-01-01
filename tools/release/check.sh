#!/bin/sh
# tools/release/check.sh - before a release is marked latest: its
# signature exists and verifies under every set of keys that matters.
#
#   tools/release/check.sh [--cortex] TAG [--keys DIR]
#
# Downloads the release's checksum file and its signature with gh (names
# and repository from ci/build.sh facts of this checkout). The signature
# must verify (verify.sh) under:
#   - the keys the firmware at TAG trusts: the boxes check the release
#     after this one with them, so the owner's keys must be among them;
#   - the keys the boxes on the release that is latest now trust: they are
#     the ones offered TAG, so a key rotation that left them behind would
#     lock every box out of updates. Skipped, with a note, when TAG is the
#     latest release, when there is none yet or that firmware has no keys (from before signatures:
#     those boxes do not check signatures at all).
# A firmware's trusted keys are luci-cortex's FEED_KEYS (lib.sh) at the
# cortex pin in configs/feeds.conf of that tag (git show, so the tags must
# be in this checkout: promote-child.yml checks both repositories out), fetched
# with git and not copied into this repository. A child repository's tag has
# parent.lock instead of feeds.conf: that names the commit of this repository
# to read it from. TAGS_DIR is the checkout with the tags (default: this one).
# --cortex: a release of Cortex (luci-cortex). Its keys are luci-cortex's own at
# TAG, at the latest Cortex release, and those of the firmware each router is
# offered now (ci/children.tsv): all of them check it.
# --keys DIR checks against
# DIR alone instead (a check by hand).
# verify.sh runs with the host openssl when it has ML-DSA, else in lib.sh
# OPENSSL_IMAGE with docker (GitHub's ubuntu-24.04 runners have OpenSSL
# 3.0). CHECK_FEEDS_DIR=dir (tests) reads dir/<tag> instead of a tag's
# configs/feeds.conf.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../.." && pwd)
TAGS_DIR=${TAGS_DIR:-$TOP}
. "$HERE/lib.sh"

die() { echo "check: $*" >&2; exit 1; }
usage() { echo "usage: check.sh [--cortex] TAG [--keys DIR]" >&2; exit 2; }
tag='' keys='' cortex=''
while [ $# -gt 0 ]; do
	case $1 in
	--cortex) cortex=1 ;;
	--keys) [ $# -ge 2 ] || usage; keys=$2; shift ;;
	-*) usage ;;
	*) [ -z "$tag" ] || usage; tag=$1 ;;
	esac
	shift
done
[ -n "$tag" ] || usage
is_tag() {
	case $1 in v[0-9]*) ;; *) return 1 ;; esac
	case $1 in *[!A-Za-z0-9._+-]*) return 1 ;; esac
}
is_tag "$tag" || die "not a release tag: $tag"

facts=$(RELEASE=$tag bash "$TOP/ci/build.sh" facts) || die "ci/build.sh facts failed"
fact() { printf '%s\n' "$facts" | sed -n "s/^$1=//p"; }
repo=$(fact repo) sums=$(fact sums) sig=$(fact sig)
if [ -n "$cortex" ]; then
	facts=$(bash "$TOP/ci/cortex.sh" facts) || die "ci/cortex.sh facts failed"
	repo=$(fact repo)
fi
[ -n "$repo" ] && [ -n "$sums" ] && [ -n "$sig" ] || die "ci/build.sh facts is incomplete"

w=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-check.XXXXXX")
trap 'rm -rf -- "$w"' EXIT
mkdir "$w/rel"

names=$(gh release view "$tag" --repo "$repo" --json assets --jq '.assets[].name') ||
	die "gh cannot see release $tag in $repo"
printf '%s\n' "$names" | grep -qxF "$sums" || die "release $tag has no $sums"
printf '%s\n' "$names" | grep -qxF "$sig" ||
	die "release $tag has no $sig: sign it first (tools/release/sign.sh $tag)"
gh release download "$tag" --repo "$repo" --pattern "$sums" --pattern "$sig" --dir "$w/rel" ||
	die "cannot download $sums and $sig of $tag"

# verify KEYDIR WHAT: the signature verifies under the keys in KEYDIR
verify() {
	echo "check: $2: trusted keys: $(cd "$1" && ls ./*.pem | sed 's|^\./||' | tr '\n' ' ')"
	if need_openssl 2>/dev/null; then
		sh "$HERE/verify.sh" "$1" "$w/rel/$sig" "$w/rel/$sums" || die "$tag: $sig does not verify under $2"
	elif command -v docker >/dev/null 2>&1; then
		echo "check: host $(openssl version 2>/dev/null || echo 'openssl: none') has no ML-DSA: checking in $OPENSSL_IMAGE"
		docker run --rm -v "$HERE:/t:ro" -v "$w/rel:/r:ro" -v "$1:/k:ro" -e TMPDIR=/tmp "$OPENSSL_IMAGE" \
			sh -c 'apk add -q --no-cache openssl >/dev/null && sh /t/verify.sh /k "/r/$1" "/r/$2"' \
			sh "$sig" "$sums" || die "$tag: $sig does not verify under $2"
	else
		die "need OpenSSL 3.5 or later, or docker, to check ML-DSA"
	fi
}

# keys_of URL REF DIR: luci-cortex's keys at REF; 3 when it has none
keys_of() {
	rm -rf "$w/feed" "$w/tree"
	git init -q "$w/feed"
	git -C "$w/feed" fetch -q --depth 1 "$1" "$2" || die "cannot fetch luci-cortex $2 from $1"
	git -C "$w/feed" archive FETCH_HEAD "$FEED_KEYS" >"$w/keys.tar" 2>/dev/null || return 3
	mkdir -p "$w/tree" "$3" && tar -xf "$w/keys.tar" -C "$w/tree"
	cp "$w/tree/$FEED_KEYS"/*.pem "$3/" 2>/dev/null || true
	ls "$3"/*.pem >/dev/null 2>&1 || die "luci-cortex $2 has $FEED_KEYS but no *.pem in it"
}

# feed_keys TAG DIR: the keys the firmware at TAG trusts, into DIR; returns
# 3 when that firmware has none (a cortex pin from before signatures)
feed_keys() {
	local t=$1 d=$2 conf=$w/feeds-$1 f url pin lock
	if [ -n "${CHECK_FEEDS_DIR:-}" ]; then
		cp "$CHECK_FEEDS_DIR/$t" "$conf" 2>/dev/null || die "no $CHECK_FEEDS_DIR/$t"
	else
		git -C "$TAGS_DIR" rev-parse -q --verify "refs/tags/$t^{commit}" >/dev/null ||
			die "tag $t is not in this checkout (git fetch --tags)"
		if ! git -C "$TAGS_DIR" show "refs/tags/$t:configs/feeds.conf" >"$conf" 2>/dev/null; then
			lock=$(git -C "$TAGS_DIR" show "refs/tags/$t:parent.lock" 2>/dev/null) ||
				die "tag $t has neither configs/feeds.conf nor parent.lock"
			printf '%s\n' "$lock" | grep -Eqx '[0-9a-f]{40}' || die "$t: parent.lock is not one commit id"
			git -C "$TOP" show "$lock:configs/feeds.conf" >"$conf" 2>/dev/null ||
				die "$t: the parent commit $lock is not in $TOP"
		fi
	fi
	f=$(RELEASE=$t FACTS_FEEDS=$conf bash "$TOP/ci/build.sh" facts) || die "ci/build.sh facts failed for $t"
	url=$(printf '%s\n' "$f" | sed -n 's/^cortex_url=//p')
	pin=$(printf '%s\n' "$f" | sed -n 's/^cortex_pin=//p')
	case $pin in *[!0-9a-f]* | '') die "$t: no cortex pin in configs/feeds.conf" ;; esac
	[ -n "$url" ] || die "$t: no cortex feed URL in configs/feeds.conf"
	keys_of "$url" "$pin" "$d" || return 3
	echo "check: $t trusts the keys at luci-cortex $pin"
}

if [ -n "$keys" ]; then
	[ -d "$keys" ] || die "no key directory $keys"
	keys=$(cd "$keys" && pwd)	# absolute: docker -v needs it
	ls "$keys"/*.pem >/dev/null 2>&1 || die "no trusted public keys (*.pem) in $keys"
	verify "$keys" "$keys"
	echo "check: $tag is signed (keys in $keys only)"
	exit 0
fi

if [ -n "$cortex" ]; then
	url=https://github.com/$repo.git
	keys_of "${CHECK_CORTEX_URL:-$url}" "refs/tags/$tag" "$w/keys-tag" || die "$tag has no $FEED_KEYS"
	verify "$w/keys-tag" "the keys of Cortex $tag"
	latest=$(gh api "repos/$repo/releases/latest" --jq .tag_name 2>/dev/null) || latest=
	if is_tag "$latest" && [ "$latest" != "$tag" ]; then
		keys_of "${CHECK_CORTEX_URL:-$url}" "refs/tags/$latest" "$w/keys-latest" || die "$latest has no $FEED_KEYS"
		verify "$w/keys-latest" "the keys of Cortex $latest (latest now)"
	fi
	for child in $(awk -F'\t' '!/^#/ && NF { print $1 }' "$TOP/ci/children.tsv"); do
		t=$(gh api "repos/$child/releases/latest" --jq .tag_name 2>/dev/null) && is_tag "$t" ||
			{ echo "check: note: $child has no latest release: no routers to check for"; continue; }
		lock=$(gh api "repos/$child/contents/parent.lock?ref=$t" -H 'Accept: application/vnd.github.raw' 2>/dev/null) &&
			printf '%s\n' "$lock" | grep -Eqx '[0-9a-f]{40}' || die "$child $t has no parent.lock"
		pin=$(git -C "$TOP" show "$lock:configs/feeds.conf" 2>/dev/null | sed -n 's|^src-git-full cortex [^^]*\^\([0-9a-f]*\).*|\1|p')
		[ -n "$pin" ] || die "$child $t: no cortex pin at its parent $lock"
		keys_of "${CHECK_CORTEX_URL:-$url}" "$pin" "$w/keys-${child#*/}" || die "$child $t has no release keys"
		verify "$w/keys-${child#*/}" "the keys of $child $t"
	done
	echo "check: Cortex $tag is signed"
	exit 0
fi

# the firmware at TAG
rc=0
feed_keys "$tag" "$w/keys-tag" || rc=$?
[ "$rc" = 0 ] ||
	die "the firmware at $tag trusts no release key (its luci-cortex pin has no $FEED_KEYS): bump configs/feeds.conf first"
verify "$w/keys-tag" "the keys of the firmware at $tag"

# the boxes in the field: the release that is latest now
# A repository's first release has none before it: GitHub then answers 404.
# Only a release list without a full release is taken as that
if ! latest=$(gh api "repos/$repo/releases/latest" --jq .tag_name); then
	n=$(gh api "repos/$repo/releases?per_page=100" --jq '[.[] | select((.prerelease or .draft) | not)] | length') &&
		[ "$n" = 0 ] || die "gh cannot find the latest release of $repo"
	latest=
fi
[ -z "$latest" ] || is_tag "$latest" || die "the latest release of $repo has an odd tag: '$latest'"
if [ -z "$latest" ]; then
	echo "check: note: $repo has no latest release yet: no boxes to check for"
elif [ "$latest" = "$tag" ]; then
	echo "check: note: $tag is already the latest release"
else
	rc=0
	feed_keys "$latest" "$w/keys-latest" || rc=$?
	if [ "$rc" = 3 ]; then
		echo "check: note: the firmware at $latest (latest now) has no release keys: those boxes do not check signatures"
	else
		verify "$w/keys-latest" "the keys of the boxes on $latest (latest now)"
	fi
fi
echo "check: $tag is signed"
