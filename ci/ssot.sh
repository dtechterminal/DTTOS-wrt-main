#!/bin/sh
# ci/ssot.sh [TREE] - single source of truth guard of every DTTOS repository.
# Each rule is a pattern that marks a copy of a fact that has one home; a hit
# anywhere else fails. TREE is the checkout to look at (default: this one):
#
#   DTTOS-wrt-main       its rules are in ci/ssot.d
#   a router's child     has parent.lock. ci/ssot.d/child here (the rules every
#                        child shares), and its own ci/ssot.d when it has one
#   luci-cortex          packages/luci-app-cortex/tests/ssot: rules.tsv, rules.d
#
# In a rules directory:
#   <topic>.tsv     rules, see below
#   <topic>.plant   planted copies, one per line: a rule must catch each
#   <topic>.sh      equality checks, for facts that must stay literal in several
#                   files. Each runs from the top of TREE, with that path as $1,
#                   and exits non-zero, saying what differs, on drift. SSOT_HOME
#                   is the top of this repository
#
# <topic>.tsv, one rule per line, TAB-separated:
#   1 pattern (ERE) that marks a copy
#   2 where the fact lives (shown on a hit)
#   3 the files allowed to hold it: path suffixes separated by | or ,
#     (optional)
#   4 scope (optional): path globs relative to the top, separated by , or | :
#     only those files are scanned (a topic scopes its rules to its own
#     files). Empty = what ships; in luci-cortex the .js and .ut of it (also
#     written ui), and all = everything that ships
#   5 a sample copy (optional): the self-test plants it at a path in the
#     scope (not an owner) and expects this rule to catch it
# Lines starting with # are comments. TAB is whitespace to read, so an
# empty column followed by a filled one is written as - .
# Tests (a directory test or tests) and files git ignores are never scanned.
set -e
SSOT_HOME=$(cd "$(dirname "$0")/.." && pwd)
TOP=$(cd "${1:-$SSOT_HOME}" && pwd)
export SSOT_HOME
TAB=$(printf '\t')
NL='
'
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$TOP"
# no globbing: every * below is a pattern for case
set -f

L=packages/luci-app-cortex/tests/ssot
if [ -d "$L" ]; then
	dirs="$TOP/$L$NL$TOP/$L/rules.d"
	all='packages/*/htdocs/*,packages/*/ucode/*,packages/*/root/*,packages/*/files/*'
	ship=$(printf '%s' "$all" | sed 's/[^,]*/&.js,&.ut/g')
elif [ -f parent.lock ]; then
	dirs="$SSOT_HOME/ci/ssot.d/child$NL$TOP/ci/ssot.d"
	all='device/*,install/*,build.sh,ram-image.sh' ship=$all
else
	dirs=$TOP/ci/ssot.d
	# package sources and files, the image overlay, installer, tools
	all='packages/*/files/*,packages/*/src/*,packages/*/Makefile,configs/files/*,installer/*,tools/*' ship=$all
fi

pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { fail=$((fail + 1)); echo "FAIL $*"; }

# in_scope PATH GLOBS
in_scope() {
	local g IFS=',|'

	# shellcheck disable=SC2254
	for g in $2; do case $1 in $g) return 0 ;; esac; done
	return 1
}

# owned PATH OWNERS: the path ends in one of the owner suffixes
owned() {
	local o IFS=',|'

	for o in $2; do case $1 in *"$o") return 0 ;; esac; done
	return 1
}

# match PATTERN FILE...: grep's hits in $tmp/hits, its exit code returned
match() {
	local rc=0 pat=$1

	shift
	grep -nHE -I -e "$pat" -- "$@" >"$tmp/hits" </dev/null || rc=$?
	return $rc
}

# every rule's columns, "-" resolved: $tmp/rules. The files: $files
IFS=$NL
for d in $dirs; do
	[ -d "$d" ] || continue
	find "$d" -maxdepth 1 -type f | LC_ALL=C sort
done >"$tmp/rule-files"
for f in $(grep '\.tsv$' "$tmp/rule-files"); do
	grep -vE '^(#|$)' "$f" || true
done >"$tmp/rules"
[ -s "$tmp/rule-files" ] || { echo "FAIL no rules for $TOP"; exit 1; }
if [ "$(git rev-parse --show-toplevel 2>/dev/null)" = "$(pwd -P)" ]; then git ls-files -co --exclude-standard
else find . -name .git -prune -o -type f -print | sed 's|^\./||'; fi |
	grep -vE '(^|/)tests?/' | LC_ALL=C sort -u >"$tmp/files"
files=
for f in $(cat "$tmp/files"); do [ ! -f "$f" ] || files=$files$f$NL; done
[ -n "$files" ] || { echo "FAIL no files in $TOP"; exit 1; }

# The rules over the tree, and each rule's own sample
scopes=0 found=0
: >"$tmp/patterns"
: >"$tmp/samples"
# rule PATTERN WHY OWNERS SCOPE SAMPLE
rule() {
	local pat=$1 why=$2 own=$3 scope=$4 sample=$5 rc list f g path n

	[ "$own" != - ] || own=
	[ "$sample" != - ] || sample=
	case $scope in ''|-|ui) scope=$ship ;; all) scope=$all ;; esac
	rc=0
	printf '' | grep -E -e "$pat" >/dev/null 2>&1 || rc=$?
	[ "$rc" -le 1 ] || { found=1; echo "grep failed on rule: $pat"; return 0; }
	printf '%s\n' "$pat" >>"$tmp/patterns"

	# the files in this scope, worked out once per scope
	n=0 list=
	while [ "$n" -lt "$scopes" ]; do
		eval "g=\$scope_$n"
		[ "$g" != "$scope" ] || { eval "list=\$list_$n"; break; }
		n=$((n + 1))
	done
	if [ "$n" = "$scopes" ]; then
		for f in $files; do ! in_scope "$f" "$scope" || list=$list$f$NL; done
		eval "scope_$n=\$scope list_$n=\$list"
		scopes=$((scopes + 1))
	fi
	if [ -n "$list" ]; then
		rc=0
		# shellcheck disable=SC2086
		match "$pat" $list || rc=$?
		[ "$rc" -le 1 ] || { found=1; echo "grep failed on rule: $pat"; }
		: >"$tmp/left"
		while IFS= read -r f; do
			owned "${f%%:*}" "$own" || printf '    %s\n' "$f" >>"$tmp/left"
		done <"$tmp/hits"
		[ ! -s "$tmp/left" ] || { found=1; echo "copy of a single-source fact ($why):"; cat "$tmp/left"; }
	fi

	# its sample, at a path in the scope that is not an owner
	[ -n "$sample" ] || return 0
	path=
	for g in $(printf '%s' "$scope" | tr ',|' '\n\n'); do
		f=$(printf '%s' "$g" | sed 's/\*\*/x/g; s/\*/x/g; s/?/x/g; s/\[[^]]*\]/x/g')
		owned "$f" "$own" || { path=$f; break; }
	done
	if [ -z "$path" ]; then echo "FAIL no path in the scope of: $pat"
	elif in_scope "$path" "$scope" && printf '%s\n' "$sample" | grep -qE -e "$pat"; then echo "ok   sample at $path caught"
	else echo "FAIL sample at $path not caught: $sample"; fi >>"$tmp/samples"
}
while IFS=$TAB read -r pat why own scope sample; do
	IFS=$NL
	rule "$pat" "$why" "$own" "$scope" "$sample"
done <"$tmp/rules" >"$tmp/out"
# (the loop runs in this shell: its variables are kept)
if [ "$found" = 0 ]; then ok "no copies in the shipped tree"
else bad "the shipped tree has copies"; cat "$tmp/out"; fi

for f in $(grep '\.sh$' "$tmp/rule-files"); do
	case $f in */run.sh) continue ;; esac
	if sh "$f" "$TOP" >"$tmp/out" 2>&1; then ok "check $(basename "$f")"
	else bad "check $(basename "$f")"; sed 's/^/    /' "$tmp/out"; fi
done

# the planted copies: every rule looks at each, whatever its scope
for f in $(grep '\.plant$' "$tmp/rule-files"); do
	while IFS= read -r line; do
		[ -n "$line" ] || continue
		if printf '%s\n' "$line" | grep -qE -f "$tmp/patterns"; then ok "planted copy caught ($(basename "$f"))"
		else bad "planted copy not caught ($(basename "$f")): $line"; fi
	done <"$f"
done

# the samples, and the guard's own: it must bite with no rules at all, and
# leave alone what is outside a scope, a test, or an owner
n=$found out=$(files="packages/x/files/a${NL}other/a$NL" scopes=0
	cd "$tmp" && mkdir -p packages/x/files other
	echo ssot-selftest-42 | tee packages/x/files/a >other/a
	rule 'ssot-selftest-[0-9]+' 1 - 'none/*|packages/*/files/*' ssot-selftest-42
	rule 'ssot-selftest-[0-9]+' 2 files/a 'packages/*' -
	rule 'ssot-selftest-[0-9]+' 3 - 'none/*' -)
if [ "$out" = "copy of a single-source fact (1):$NL    packages/x/files/a:1:ssot-selftest-42" ]; then ok "the guard's own sample caught"
else bad "the guard's own sample: $out"; fi
while IFS= read -r line; do
	case $line in ok*) ok "${line#ok   }" ;; *) bad "${line#FAIL }" ;; esac
done <"$tmp/samples"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
