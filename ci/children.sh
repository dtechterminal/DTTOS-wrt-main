#!/bin/sh
# ci/children.sh - what the parent and its child repositories share about
# "is there something to build, and what is it called".
#
#   list               the child repositories that build (ci/children.tsv)
#   affects OLD NEW    exit 0 when OLD..NEW of this repository changes the
#                      firmware (not only docs, notes, tests or CI), 1 when
#                      not. An OLD this repository does not have counts as a
#                      change
#   next-tag YYYY.M    the next release tag of that month, from the existing
#                      tags on stdin: v2026.12.3 -> v2026.12.4
set -eu
TOP=$(cd "$(dirname "$0")/.." && pwd)

case "${1:-}" in
list)
	awk -F'\t' '!/^#/ && $2 == "yes" { print $1 }' "${CHILDREN:-$TOP/ci/children.tsv}"
	;;
affects)
	git -C "$TOP" cat-file -e "$3^{commit}"
	git -C "$TOP" cat-file -e "$2^{commit}" 2>/dev/null || exit 0
	files=$(git -C "$TOP" diff --name-only "$2" "$3")
	# ci/build.sh makes the image; the rest of ci/, the tests and the
	# release signing tools (they run after the build, not during it) do not
	printf '%s\n' "$files" |
		grep -Ev '^$|^(notes|docs|handoff|\.github|tools/(test|release)|ci/ssot\.d)/|^ci/(ssot|test-lint|children)\.|^packages/[^/]*/tests/|\.md$|^(LICENSE|\.gitignore)$' |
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
