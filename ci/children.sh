#!/bin/sh
# ci/children.sh - what the parent and its child repositories share about
# "is there something to build, and what is it called".
#
#   list               the child repositories that build (ci/children.tsv)
#   affects OLD NEW    exit 0 when OLD..NEW of this repository changes the
#                      firmware (not only docs, notes, tests or CI), 1 when
#                      not. An OLD this repository does not have counts as a
#                      change. Cortex (the web UI) without its kernel module is
#                      not firmware: it has releases of its own, without a
#                      restart (ci/cortex.sh), and every firmware takes the
#                      pinned one along. CORTEX_GIT: a clone of luci-cortex
#   next-tag YYYY.M    the next release tag of that month, from the existing
#                      tags on stdin: v2026.12.3 -> v2026.12.4
set -eu
TOP=$(cd "$(dirname "$0")/.." && pwd)

PIN='^src-git-full cortex .*\^\([0-9a-f]*\)$'
# does OLD..NEW leave what feeds.conf and the Cortex patches mean for the
# firmware alone? Only when it can be seen: the feed's other lines are the
# same, and no package with a kernel module changed. Else: no
cortex_only() {
	local a b old new url g=${CORTEX_GIT:-} tmp='' kmods k rc=0
	a=$(git -C "$TOP" show "$1:configs/feeds.conf" 2>/dev/null) && b=$(git -C "$TOP" show "$2:configs/feeds.conf" 2>/dev/null) || return 1
	[ "$(printf '%s\n' "$a" | grep -v '^#\|^src-git-full cortex ')" = "$(printf '%s\n' "$b" | grep -v '^#\|^src-git-full cortex ')" ] || return 1
	old=$(printf '%s\n' "$a" | sed -n "s/$PIN/\1/p"); new=$(printf '%s\n' "$b" | sed -n "s/$PIN/\1/p")
	url=$(printf '%s\n' "$b" | sed -n 's/^src-git-full cortex \([^^]*\)^.*/\1/p')
	[ -n "$old" ] && [ -n "$new" ] && [ -n "$url" ] || return 1
	if [ -z "$g" ]; then
		tmp=$(mktemp -d); g=$tmp/g
		git clone -q --bare --filter=blob:none "$url" "$g" 2>/dev/null || { rm -rf "$tmp"; return 1; }
	fi
	kmods=$(git -C "$g" grep -l KernelPackage "$new" -- 'packages/*/Makefile' 2>/dev/null | sed 's/^[^:]*://; s|Makefile$||') || rc=1
	[ -n "$kmods" ] || rc=1
	for k in $kmods; do
		git -C "$g" diff --quiet "$old" "$new" -- "$k" 2>/dev/null || rc=1
		! git -C "$TOP" diff "$1" "$2" -- configs/feed-patches/cortex | grep -q "^[-+][-+ ]*[+-][+-][+-] [ab]/$k" || rc=1
	done
	[ -z "$tmp" ] || rm -rf "$tmp"
	return $rc
}

case "${1:-}" in
list)
	awk -F'\t' '!/^#/ && $2 == "yes" { print $1 }' "${CHILDREN:-$TOP/ci/children.tsv}"
	;;
affects)
	git -C "$TOP" cat-file -e "$3^{commit}"
	git -C "$TOP" cat-file -e "$2^{commit}" 2>/dev/null || exit 0
	files=$(git -C "$TOP" diff --name-only "$2" "$3")
	if cortex_only "$2" "$3"; then
		files=$(printf '%s\n' "$files" | grep -vE '^configs/(feeds\.conf$|feed-patches/cortex/)' || true)
	fi
	# ci/build.sh makes the image; the rest of ci/, the tests and the
	# release signing tools (they run after the build, not during it) do not
	printf '%s\n' "$files" |
		grep -Ev '^$|^(notes|docs|handoff|\.github|tools/(test|release)|ci/ssot\.d)/|^ci/(ssot|test-lint|children|cortex|kernel-asks|shared-tree|all-routers)\.|^packages/[^/]*/tests/|\.md$|^(LICENSE|\.gitignore)$' |
		grep -q .
	;;
next-tag)
	case "${2:-}" in [0-9][0-9][0-9][0-9].[1-9]|[0-9][0-9][0-9][0-9].1[0-2]) ;; *) echo "bad month: ${2:-}" >&2; exit 2 ;; esac
	awk -v m="v$2." 'index($0, m) == 1 { n = substr($0, length(m) + 1); if (n ~ /^[0-9]+$/ && n + 0 > max) max = n + 0 }
		END { print m max + 1 }'
	;;
*)
	echo "usage: ci/children.sh list | affects OLD NEW | next-tag YYYY.M" >&2
	exit 2
	;;
esac
