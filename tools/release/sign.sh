#!/bin/sh
# tools/release/sign.sh - sign a release's checksum file on the owner's PC
# and upload the signature next to it.
#
#   tools/release/sign.sh [--cortex] TAG [--dry-run] [--clobber]
#
# CI publishes a tag as a pre-release (build-child.yml). This downloads the
# release's checksum file with gh (repository and asset names from
# ci/build.sh facts), checks that it lists every sysupgrade image, signs its
# exact bytes with every key pair in KEY_DIR (lib.sh key_privs: at least
# one per SIG_ALGS algorithm; during a key rotation old and new, one line
# each; format v1, lib.sh), checks the result with verify.sh, uploads it
# (gh release upload) and checks the uploaded copy again. Then promote the
# release:
#   gh workflow run release.yml -f promote=TAG
# whose promote job checks the signature against the keys the firmware at
# TAG trusts and the keys the boxes on the current latest release trust
# (check.sh) before it marks the release latest.
#
#   --cortex   a release of Cortex (luci-cortex, ci/cortex.sh), not of a firmware
#   --dry-run  sign and check, print the signature, upload nothing
#   --clobber  replace a signature the release already has
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../.." && pwd)
. "$HERE/lib.sh"

die() { echo "sign: $*" >&2; exit 1; }
usage() { echo "usage: sign.sh [--cortex] TAG [--dry-run] [--clobber]" >&2; exit 2; }
tag='' dry='' clobber='' cortex=''
for a in "$@"; do
	case $a in
	--cortex) cortex=1 ;;
	--dry-run) dry=1 ;;
	--clobber) clobber=1 ;;
	-*) usage ;;
	*) [ -z "$tag" ] || usage; tag=$a ;;
	esac
done
[ -n "$tag" ] || usage
case $tag in v[0-9]*) ;; *) die "not a release tag: $tag" ;; esac
case $tag in *[!A-Za-z0-9._+-]*) die "bad tag name: $tag" ;; esac
need_openssl || die "cannot sign with ML-DSA here"
command -v gh >/dev/null 2>&1 || die "no gh (GitHub CLI) on PATH"

facts=$(RELEASE=$tag bash "$TOP/ci/build.sh" facts) || die "ci/build.sh facts failed"
fact() { printf '%s\n' "$facts" | sed -n "s/^$1=//p"; }
repo=$(fact repo) sums=$(fact sums) sig=$(fact sig)
sups=$(fact sysupgrade)
if [ -n "$cortex" ]; then
	facts=$(bash "$TOP/ci/cortex.sh" facts) || die "ci/cortex.sh facts failed"
	repo=$(fact repo) sups=$(fact manifest)
fi
[ -n "$repo" ] && [ -n "$sums" ] && [ -n "$sig" ] && [ -n "$sups" ] || die "ci/build.sh facts is incomplete"

w=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-sign.XXXXXX")
trap 'rm -rf -- "$w"' EXIT
mkdir "$w/dl" "$w/out" "$w/pub" "$w/back"

# the key pairs ("alg keyid private public" lines): every private key must
# belong to its public key, no key twice
: >"$w/pairs"
for a in $SIG_ALGS; do
	key_privs "$a" >"$w/privs"
	[ -s "$w/privs" ] || die "no $a key pair in $KEY_DIR (tools/release/keygen.sh makes one)"
	while IFS= read -r k; do
		p=${k%.key.pem}.pub.pem
		[ -r "$k" ] && [ -r "$p" ] || die "$k has no readable public key $p"
		[ "$(key_alg "$p")" = "$a" ] || die "$p is not a $a public key"
		[ -n "$(pub_pem "$p")" ] && [ "$(pub_pem "$k")" = "$(pub_pem "$p")" ] || die "$k does not belong to $p"
		id=$(keyid "$p")
		! grep -q " $id " "$w/pairs" || die "$p is the same key as another pair in $KEY_DIR"
		printf '%s %s %s\n' "$a" "$id" "$k" >>"$w/pairs"
	done <"$w/privs"
done

# the release: a pre-release with the checksum file and no signature yet
info=$(gh release view "$tag" --repo "$repo" --json isPrerelease,assets \
	--jq '"prerelease=\(.isPrerelease)", (.assets[].name)') || die "gh cannot see release $tag in $repo"
printf '%s\n' "$info" | grep -qxF "$sums" || die "release $tag has no $sums"
if printf '%s\n' "$info" | grep -qxF "$sig" && [ -z "$clobber" ] && [ -z "$dry" ]; then
	die "release $tag already has $sig (--clobber replaces it)"
fi
printf '%s\n' "$info" | grep -qx 'prerelease=true' ||
	echo "sign: note: $tag is not a pre-release: boxes may already be offered it unsigned" >&2

gh release download "$tag" --repo "$repo" --pattern "$sums" --dir "$w/dl" || die "cannot download $sums of $tag"
f=$w/dl/$sums
[ -s "$f" ] || die "$sums of $tag is empty"
[ "$(wc -c <"$f")" -le "$DATA_MAX" ] || die "$sums of $tag is over $DATA_MAX bytes"
bad=$(LC_ALL=C grep -Evnx '[0-9a-f]{64}  [A-Za-z0-9._+-]+' "$f" | head -n 3) || true
[ -z "$bad" ] || die "$sums of $tag has lines that are not '<sha256>  <name>': $bad"
printf '%s\n' "$sups" >"$w/sups"
while IFS= read -r s; do
	[ -n "$s" ] || continue
	cut -c67- "$f" | grep -qxF "$s" || die "$sums of $tag does not list $s"
done <"$w/sups"

{
	echo "$SIG_HEADER"
	while read -r a id k; do
		openssl pkeyutl -sign -rawin -inkey "$k" -in "$f" -out "$w/sig.bin" ||
			die "openssl could not sign with $k"
		printf '%s %s %s\n' "$a" "$id" "$(openssl base64 -A -in "$w/sig.bin")"
		cp "${k%.key.pem}.pub.pem" "$w/pub/$a-$id.pem"
	done <"$w/pairs"
} >"$w/out/$sig"
rm -f "$w/sig.bin"
sh "$HERE/verify.sh" "$w/pub" "$w/out/$sig" "$f" >&2 || die "the new signature does not verify: not uploaded"

if [ -n "$dry" ]; then
	echo "sign: dry run: $sig for $tag not uploaded" >&2
	cat "$w/out/$sig"
	exit 0
fi

gh release upload "$tag" "$w/out/$sig" --repo "$repo" ${clobber:+--clobber} || die "upload failed"
# what the boxes will download: the release's own copies
gh release download "$tag" --repo "$repo" --pattern "$sums" --pattern "$sig" --dir "$w/back" ||
	die "cannot download $sig back from $tag"
cmp -s "$w/out/$sig" "$w/back/$sig" || die "the uploaded $sig differs from the one signed here"
sh "$HERE/verify.sh" "$w/pub" "$w/back/$sig" "$w/back/$sums" >&2 || die "the uploaded $sig does not verify"
echo "sign: $tag signed ($(cut -d' ' -f1,2 "$w/pairs" | tr '\n' ',' | sed 's/,$//; s/,/, /g')). Promote it with:"
echo "  gh workflow run $([ -z "$cortex" ] && echo release.yml || echo cortex.yml) --repo $repo -f promote=$tag"
