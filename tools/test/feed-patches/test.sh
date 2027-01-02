#!/bin/sh
# feed_patches of ci/build.sh, on a small feed made here: two patches that change
# the same lines go in, stay as they are at the second prepare, and come out.
# With CORTEX=<a checkout of luci-cortex> also our own patches on the pinned one.
. "$(dirname "$0")/../apart.sh"
set -eu
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.net GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.net
fail=0
t() { n=$1; shift; if "$@" >"$W/out" 2>&1; then echo "ok   $n"; else echo "FAIL $n"; sed 's/^/     /' "$W/out"; fail=1; fi; }

{ echo 'set -eo pipefail; TOP=$1 OPENWRT_DIR=$2; die() { echo "$*" >&2; exit 1; }'
  sed -n '/^feed_patches() {/,/^}/p; /^feed_patched() {/,/^}/p' "$TOP/ci/build.sh"
  echo 'feed_patches "$3"'; } >"$W/run.sh"
clean() { [ -z "$(git -C "$F" status --porcelain)" ]; }
# what it holds and the dates of its files: both stay when there is nothing to do
state() { (cd "$F" && git status --porcelain -uall | cut -c4- | while read -r f; do [ ! -f "$f" ] || { stat -c '%n %y' "$f"; cat "$f"; }; done); }
# the same questions for the small feed and for a real one
all() {
	t "$1: applied" bash "$W/run.sh" "$2" "$W/o" apply
	state >"$W/one"
	t "$1: applied twice" bash "$W/run.sh" "$2" "$W/o" apply
	state >"$W/two"
	t "$1: the second time changes nothing" cmp "$W/one" "$W/two"
	t "$1: undone" bash "$W/run.sh" "$2" "$W/o" undo
	t "$1: nothing of them is left" clean
}

F=$W/o/feeds/web P=$W/p/configs/feed-patches/web; mkdir -p "$F" "$P"
git -C "$F" init -q; printf 'a\nRELEASE=1\nb\n' >"$F/Makefile"; git -C "$F" add -A; git -C "$F" commit -qm 1
patch() { git -C "$F" add -A; git -C "$F" diff --cached >"$P/$1.patch"; git -C "$F" commit -qm "$1"; }
printf 'a\nRELEASE=2\nb\n' >"$F/Makefile"; echo new >"$F/new"; patch 1
printf 'a\nRELEASE=3\nb\n' >"$F/Makefile"; echo newer >"$F/new"; patch 2
git -C "$F" reset -q --hard HEAD~2
all 'two patches of one line' "$W/p"
git -C "$F" apply "$P/1.patch"
t 'only the first one was in: the second follows' bash "$W/run.sh" "$W/p" "$W/o" apply
t 'and it is' grep -qx RELEASE=3 "$F/Makefile"
printf 'a\nRELEASE=9\nb\n' >"$F/Makefile"
if bash "$W/run.sh" "$W/p" "$W/o" apply >"$W/said" 2>&1; then echo 'FAIL a changed file is refused'; fail=1; else t 'a changed file is refused' grep -q 'does not apply' "$W/said"; fi

if [ -n "${CORTEX:-}" ]; then
	rm -rf "$W/o"; F=$W/o/feeds/cortex; mkdir -p "$W/o/feeds"
	git clone -q --shared "$CORTEX" "$F"
	git -C "$F" checkout -q "$(sed -n 's/^src-git-full cortex [^^]*^//p' "$TOP/configs/feeds.conf")"
	all 'our patches' "$TOP"
else
	echo 'SKIP our patches (set CORTEX=<a checkout of luci-cortex>)'
fi
exit $fail
