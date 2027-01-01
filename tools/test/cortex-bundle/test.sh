#!/bin/sh
# Host test of ci/cortex.sh: the version, which packages are Cortex, what the
# firmware says about them, and from which firmware on a release runs. With
# APK (OpenWrt's host apk) also the check that a changed package has a new
# version. The bundle step itself needs built packages: tools/test/cortex-install.
. "$(dirname "$0")/../apart.sh"
set -eu
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fails=0
is() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: '$2', want '$3'"; fails=$((fails + 1)); fi; }
g() { d=$1; shift; git -C "$d" -c user.name=t -c user.email=t@example.net "$@"; }
save() { g "$1" add -A; g "$1" commit -qm x; g "$1" rev-parse HEAD; }

# a parent and a feed
P=$W/p F=$W/f; mkdir -p "$P/ci" "$P/configs/files/lib/cortex" "$P/configs/feed-patches/cortex" "$F/packages/cortex-update" "$F/packages/luci-app-cortex" "$F/packages/cortex-speed" "$F/tools"
cp "$TOP/ci/cortex.sh" "$P/ci/"; cp "$TOP/configs/feeds.conf" "$P/configs/"; printf 'me/one\tyes\nme/two\tno\n' > "$P/ci/children.tsv"
g "$P" init -q; g "$F" init -q
p0=$(save "$P")
echo LEVEL=1 > "$P/configs/files/lib/cortex/base"; echo a > "$P/configs/feed-patches/cortex/1.patch"; p1=$(save "$P")
echo LEVEL=2 > "$P/configs/files/lib/cortex/base"; p2=$(save "$P")
printf 'define Package/cortex-update\nendef\n' > "$F/packages/cortex-update/Makefile"
printf 'LUCI_NAME:=luci-app-cortex\n' > "$F/packages/luci-app-cortex/Makefile"
printf 'define Package/cortex-speed\nendef\ndefine Package/kmod-cortex-speed\nendef\n' > "$F/packages/cortex-speed/Makefile"
echo 'print(2)' > "$F/tools/needs.py"; save "$F" >/dev/null; echo 2 > "$F/x"; save "$F" >/dev/null
cx() { bash "$P/ci/cortex.sh" "$@" 2>&1; }
is "version: both repositories count" "$(cx version "$F")" 1.2.1
g "$W" clone -q --depth 1 "file://$F" "$W/shallow"
case $(cx version "$W/shallow" || true) in *"shallow clone"*) r=refused ;; *) r=counted ;; esac; is "version: not from a shallow clone" "$r" refused
printf 'CONFIG_PACKAGE_%s=y\n' luci-app-cortex cortex-update kmod-cortex-speed other > "$W/config"
is "names: selected, from the feed, no kernel module" "$(cx names "$F" "$W/config" | tr '\n' ' ')" "cortex-update luci-app-cortex "
mkdir -p "$W/files/www"; echo x > "$W/files/www/logo"; ln -s logo "$W/files/www/link"
cx stamp "$F" "$W/config" "$W/files" >/dev/null; cx stamp "$F" "$W/config" "$W/files" >/dev/null
is "stamp: the version on both sides" "$(cat "$W/files/lib/cortex/version" "$W/files/usr/share/cortex/version" | tr '\n' ' ')" "1.2.1 1.2.1 "
is "stamp: the router's own files" "$(tr '\n' ' ' < "$W/files/lib/cortex/own-files")" "www/link www/logo "
is "needs: the level in use" "$(cx needs "$F")" 2
echo 'print(3)' > "$F/tools/needs.py"; case $(cx needs "$F" || true) in *"needs level 3"*) r=refused ;; *) r=taken ;; esac
is "needs: more than this tree's firmware has" "$r" refused

# releases of the routers
mkdir "$W/c"; for c in one two; do g "$W" init -q "$W/c/$c"; done
rel() { echo "$3" > "$W/c/$1/parent.lock"; save "$W/c/$1" >/dev/null; g "$W/c/$1" tag "$2"; }
rel one v2026.12.9 "$p0"; rel one v2026.12.10 "$p1"; rel one v2027.1.1 "$p2"; rel two v2027.1.1 "$p1"
is "floors: the first release with that level, or none yet" "$(cx floors 2 "$W/c")" '{"me/one": "v2027.1.1", "me/two": null}'
is "floors: releases in order of their number" "$(cx floors 1 "$W/c")" '{"me/one": "v2026.12.10", "me/two": "v2027.1.1"}'

# the manifest
mkdir "$W/d" "$W/i"; for a in mips arm; do printf '{"version": "1.2.1", "level": 2, "arch": "%s"}' $a > "$W/i/info.json"; tar -cf "$W/d/cortex-$a.tar" -C "$W/i" ./info.json; done
cx floors 2 "$W/c" > "$W/floors"; cx finish "$W/d" 1.2.1 "$W/floors" >/dev/null
is "finish: all files are in SHA256SUMS" "$(cd "$W/d" && sha256sum -c SHA256SUMS | tr '\n' ' ')" "cortex.json: OK cortex-arm.tar: OK cortex-mips.tar: OK "
is "finish: the manifest" "$(python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); print(m["version"], m["level"], sorted(m["files"]), m["firmware"]["me/one"])' "$W/d/cortex.json")" "1.2.1 2 ['arm', 'mips'] v2027.1.1"
case $(cx finish "$W/d" 1.2.2 "$W/floors" || true) in *"not 1.2.2"*) r=refused ;; *) r=taken ;; esac; is "finish: bundles of another version" "$r" refused

if [ -n "${APK:-}" ]; then
	mk() { mkdir -p "$W/$1" "$W/t/www"; echo "$3" > "$W/t/www/a.js"; "$APK" mkpkg --info name:ui --info "version:$2" --info arch:noarch --files "$W/t" --output "$W/$1/ui-$2.apk" >/dev/null 2>&1; tar -cf "$W/$1.tar" -C "$W/$1" .; }
	mk b1 1.0-r1 old; mk b2 1.0-r1 new; mk b3 1.0-r2 new; cp "$W/b1.tar" "$W/b4.tar"
	cmp() { if cx compare "$W/$1.tar" "$W/$2.tar" >/dev/null; then echo fine; else echo refused; fi; }
	is "compare: changed, same version" "$(cmp b1 b2)" refused
	is "compare: changed, new version" "$(cmp b1 b3)" fine
	is "compare: unchanged" "$(cmp b1 b4)" fine
fi
[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "cortex-bundle: all passed"
