#!/usr/bin/env bash
# ci/cortex.sh - Cortex (the web UI and its services) as an update of its own,
# which routers install without a restart. The packages are luci-cortex's, in
# every image; the ones with a kernel module stay part of the firmware.
#
#   version FEED             1.<commits of luci-cortex>.<commits here that touch
#                            its patches (configs/feed-patches/cortex)>
#   names FEED CONFIG        its packages in a build: selected in .config, from
#                            that feed, no kernel module
#   stamp FEED CONFIG FILES [DEVICE_FILES]
#                            write what the firmware says about its Cortex into
#                            the overlay FILES: version (twice, see
#                            /lib/cortex/undo), packages, own-files (the router's
#                            own files, put back after an update)
#   needs FEED               the level its packages need (its tools/needs.py), checked
#                            against /lib/cortex/base of this tree
#   bundle FEED OPENWRT OUT  OUT/cortex-<arch>.tar from the packages built in
#                            OPENWRT, signed with that build's key
#   compare OLD.tar NEW.tar  fail when a package changed but kept its version: a
#                            router that has the old one would not update it
#   floors LEVEL CHILDREN    {"owner/name": "v…" or null, …}: the first release
#                            of each router whose firmware has LEVEL. CHILDREN
#                            holds clones of the child repositories
#   finish DIR VERSION FLOORS_FILE
#                            DIR/cortex.json (the manifest) and DIR/SHA256SUMS
#                            for the bundles in DIR
#   facts                    the asset names, for tools/release
#
# APK=path of apk (default: the build's own)
set -euo pipefail

TOP=$(cd "$(dirname "$0")/.." && pwd)
BASE=configs/files/lib/cortex/base
PATCHES=configs/feed-patches/cortex
MANIFEST=cortex.json
FORMAT=1

die() { echo "ci/cortex.sh: $*" >&2; exit 1; }
full() { [ "$(git -C "$1" rev-parse --is-shallow-repository)" = false ] || die "$1 is a shallow clone: its commits cannot be counted"; }

version() {
	full "$1"; full "$TOP"
	echo "1.$(git -C "$1" rev-list --count HEAD).$(git -C "$TOP" rev-list --count HEAD -- $PATCHES)"
}

names() {
	local n
	# LuCI packages have no "define Package" of their own
	n=$(sed -n 's/^define Package\/\([a-z0-9-]*\)$/\1/p; s/^LUCI_NAME:=//p' "$1"/packages/*/Makefile | grep -v '^kmod-' | sort -u |
		while read -r n; do if grep -qx "CONFIG_PACKAGE_$n=y" "$2"; then echo "$n"; fi; done)
	grep -qx luci-app-cortex <<<"$n" && grep -qx cortex-update <<<"$n" || die "no Cortex packages selected in $2"
	echo "$n"
}

stamp() {
	local v n
	v=$(version "$1"); n=$(names "$1" "$2")
	mkdir -p "$3/lib/cortex" "$3/usr/share/cortex"
	echo "$v" | tee "$3/lib/cortex/version" > "$3/usr/share/cortex/version"
	echo "$n" > "$3/lib/cortex/packages"
	(cd "$3/" && find . \( -type f -o -type l \) ! -path './lib/cortex/*' ! -path './usr/share/cortex/*' ! -name .g2425g-ci | sed 's|^\./||' | sort) > "$3/lib/cortex/own-files"
	echo "Cortex $v in this firmware: $(wc -l <<<"$n") packages"
}

needs() {
	local l have
	l=$(python3 "$1/tools/needs.py") || die "Cortex uses something its needs.tsv does not have"
	have=$(sed -n 's/^LEVEL=//p' "$TOP/$BASE")
	[ "$l" -ge 1 ] && [ "$l" -le "$have" ] || die "Cortex needs level $l, $BASE says $have"
	echo "$l"
}

bundle() {
	local feed=$1 ow=$2 out=$3 apk arch v level tmp n f nv
	apk=${APK:-$ow/staging_dir/host/bin/apk}
	arch=$(sed -n 's/^CONFIG_TARGET_ARCH_PACKAGES="\(.*\)"$/\1/p' "$ow/.config")
	[ -n "$arch" ] || die "$ow/.config names no architecture"
	v=${CORTEX_VERSION:-$(version "$feed")}; level=$(needs "$feed")
	tmp=$(mktemp -d); mkdir -p "$tmp/b/keys" "$tmp/x" "$out"
	names "$feed" "$ow/.config" > "$tmp/names"
	while read -r n; do
		f=$(find "$ow/bin/packages/$arch/cortex" -name "$n-[0-9]*.apk" -printf '%T@ %p\n' | sort -rn | head -n 1 | cut -d' ' -f2-)
		[ -n "$f" ] || die "no apk of $n: build it first"
		mkdir "$tmp/x/$n"
		"$apk" extract --allow-untrusted --destination "$tmp/x/$n" "$f" >/dev/null 2>&1 || die "cannot unpack $n"
		[ ! -e "$tmp/x/$n/lib/modules" ] || die "$n has a kernel module: it is firmware, not Cortex"
		# nothing in it tells where it was built
		! grep -rqF -- "$(realpath "$ow")" "$tmp/x/$n" || die "$n holds the path of this build"
		nv=${f##*/"$n"-}; echo "$n ${nv%.apk}" >> "$tmp/versions"
		cp "$f" "$tmp/b/"
	done < "$tmp/names"
	cp "$ow/public-key.pem" "$tmp/b/keys/cortex.pem"
	(cd "$tmp/b" && "$apk" mkndx --root "$ow" --keys-dir "$ow" --allow-untrusted --sign "$ow/private-key.pem" --output packages.adb ./*.apk >/dev/null) || die "apk mkndx failed"
	# as the router will read it: with the public key alone
	mkdir "$tmp/root"
	"$apk" --root "$tmp/root" add --initdb --no-scripts --repositories-file /dev/null >/dev/null 2>&1 || true
	"$apk" --root "$tmp/root" --no-cache --repositories-file /dev/null --repository "$tmp/b/packages.adb" --keys-dir "$tmp/b/keys" search > "$tmp/found" 2>&1 || true
	[ "$(grep -c -- '-r[0-9]' "$tmp/found")" = "$(wc -l < "$tmp/names")" ] && ! grep -qi untrusted "$tmp/found" || die "packages.adb does not verify with the build's public key"
	python3 - "$tmp" "$v" "$level" "$arch" "$FORMAT" <<'PY' > "$tmp/b/info.json"
import glob, json, re, sys
tmp, v, level, arch, fmt = sys.argv[1:]
objects = {}
for f in sorted(glob.glob(tmp + '/x/*/usr/share/rpcd/ucode/*.uc')):
    for o in re.findall(r"^return \{\s*'([a-z0-9._-]+)'\s*:", open(f).read(), re.M):
        objects[o] = f.split('/x/', 1)[1].split('/', 1)[1]
if 'cortex.update' not in objects:
    sys.exit('no rpcd object cortex.update found')
print(json.dumps({'format': int(fmt), 'version': v, 'level': int(level), 'arch': arch,
    'packages': dict(l.split() for l in open(tmp + '/versions')), 'objects': objects}, indent=1, sort_keys=True))
PY
	tar -cf "$out/cortex-$arch.tar" -C "$tmp/b" --owner=0 --group=0 --sort=name --mtime=@0 .
	rm -rf "$tmp"
	echo "cortex-$arch.tar: Cortex $v, needs level $level, $(($(stat -c %s "$out/cortex-$arch.tar") / 1024)) KB"
}

compare() {
	local apk=${APK:-apk} tmp s f n bad=
	tmp=$(mktemp -d)
	for s in old new; do
		mkdir "$tmp/$s"; tar -xf "$1" -C "$tmp/$s"; shift
	done
	for f in "$tmp"/new/*.apk; do
		n=${f##*/}
		[ -f "$tmp/old/$n" ] || continue
		# compiled ones change with the compiler; the version says enough there
		"$apk" adbdump "$f" | grep -qE '^ *arch: (noarch|all)$' || continue
		for s in old new; do
			mkdir -p "$tmp/x$s/$n"; "$apk" extract --allow-untrusted --destination "$tmp/x$s/$n" "$tmp/$s/$n" >/dev/null 2>&1
		done
		diff -rq "$tmp/xold/$n" "$tmp/xnew/$n" >&2 || { echo "$n changed but has the same version: raise its PKG_RELEASE" >&2; bad=1; }
	done
	rm -rf "$tmp"
	[ -z "$bad" ]
}

# LEVEL of a release of a child: that of the parent commit in its parent.lock
level_of() {
	local c
	c=$(git -C "$1" show "$2:parent.lock" 2>/dev/null | tr -dc 0-9a-f) && [ -n "$c" ] || { echo 0; return; }
	{ git -C "$TOP" show "$c:$BASE" 2>/dev/null || true; } | sed -n 's/^LEVEL=//p' | grep . || echo 0
}

floors() {
	local repo t found sep=
	printf '{'
	while read -r repo; do
		found=null
		for t in $(git -C "$2/${repo#*/}" tag -l 'v*' --sort=version:refname); do
			if [ "$(level_of "$2/${repo#*/}" "$t")" -ge "$1" ]; then found="\"$t\""; break; fi
		done
		printf '%s"%s": %s' "$sep" "$repo" "$found"; sep=', '
	done < <(awk -F'\t' '!/^#/ && NF { print $1 }' "$TOP/ci/children.tsv")
	printf '}\n'
}

finish() {
	python3 - "$1" "$2" "$3" "$FORMAT" <<'PY' > "$1/$MANIFEST.new"
import glob, json, os, sys, tarfile
d, v, floors, fmt = sys.argv[1:]
files, levels = {}, set()
for f in sorted(glob.glob(d + '/cortex-*.tar')):
    i = json.load(tarfile.open(f).extractfile('./info.json'))
    if i['version'] != v: sys.exit(f"{f} is Cortex {i['version']}, not {v}")
    levels.add(i['level'])
    files[i['arch']] = {'name': os.path.basename(f), 'size': os.path.getsize(f)}
if not files or len(levels) != 1: sys.exit('no bundles, or bundles with different needs')
print(json.dumps({'format': int(fmt), 'version': v, 'level': levels.pop(), 'firmware': json.load(open(floors)), 'files': files}, indent=1, sort_keys=True))
PY
	mv "$1/$MANIFEST.new" "$1/$MANIFEST"
	(cd "$1" && sha256sum $MANIFEST cortex-*.tar > SHA256SUMS)
	cat "$1/$MANIFEST"
}

cmd=${1:-}; shift || true
case $cmd in
version|names|stamp|needs|bundle|compare|floors|finish) "$cmd" "$@" ;;
# what tools/release/sign.sh and check.sh need: the repository of Cortex
# releases, and the file every one of them has to list
facts)
	echo "repo=$(sed -n 's|^src-git-full cortex https://github.com/\([^^]*\)\.git^.*|\1|p' "$TOP/configs/feeds.conf")"
	echo "manifest=$MANIFEST" ;;
*) die "usage: version|names|stamp|needs|bundle|compare|floors|finish|facts (see the head of this file)" ;;
esac
