#!/usr/bin/env bash
# bootflag must behave exactly as before on every flag record that does not
# hold 0x01000000 in w2/w3 (all G-2425G units known before issue #67). This
# builds tools/flash/bootflag from a base commit and from the working tree,
# runs both over a matrix of records and every command (dry run and
# --write) on fake partitions, and compares exit code, stdout, stderr, both
# flag partitions and the saved blocks byte for byte (compat.py). It does
# so against BASE (the commit before the #67 read-only change) and against
# MAIN (the main branch before #67 writes were allowed).
#
# Records with 0x01000000 in w2/w3 changed on purpose (written since the
# #67 install support): be67.py runs the working tree's bootflag over the
# whole install life of such a unit, from stock in slot A and from stock in
# slot B (the record posted in #67), on the 14-partition flash.
#
#   tools/test/bootflag-compat/test.sh [--full]   BASE f1948c1, MAIN 872eeda
#   BOOTFLAG_BASE=<commit> BOOTFLAG_MAIN=<commit> tools/test/bootflag-compat/test.sh
#
# Each comparison is skipped when its base is not in the local clone (CI
# checks out one commit); be67.py always runs.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
BASE=${BOOTFLAG_BASE:-f1948c1}
MAIN=${BOOTFLAG_MAIN:-872eeda}
CC=${CC:-cc}

T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-bfcompat.XXXXXX")
trap 'rm -rf "$T"' EXIT

rc=0
compare() {	# compare BASE [compat.py options]
	local base=$1 v f
	shift
	if ! git -C "$TOP" cat-file -e "$base:tools/flash/bootflag.c" 2>/dev/null; then
		echo "SKIP bootflag-compat: $base is not in this clone"
		return 0
	fi
	rm -rf "$T/old" "$T/new" "$T/dev"
	mkdir -p "$T/old" "$T/new"
	for f in bootflag.c common.c common.h; do
		git -C "$TOP" show "$base:tools/flash/$f" > "$T/old/$f" || return 1
		cp "$TOP/tools/flash/$f" "$T/new/$f"
	done
	for v in old new; do
		$CC -std=gnu11 -O2 -D_FILE_OFFSET_BITS=64 -o "$T/$v/bootflag" \
			"$T/$v/bootflag.c" "$T/$v/common.c" || { echo "build ($v) failed"; return 1; }
	done
	python3 -I "$TOP/tools/flash/mkfixture.py" devset "$T/dev" || { echo "fixture failed"; return 1; }
	python3 -I "$HERE/compat.py" "$T/old/bootflag" "$T/new/bootflag" "$T/dev" "$T" "$@"
}
echo "=== bootflag $BASE vs working tree (records without 0x01000000)"
compare "$BASE" "$@" || rc=1
echo "=== bootflag $MAIN vs working tree (records without 0x01000000)"
compare "$MAIN" "$@" || rc=1
echo "=== bootflag (working tree) on the issue #67 record, both starting states"
rm -rf "$T/dev"
$CC -std=gnu11 -O2 -D_FILE_OFFSET_BITS=64 -o "$T/bootflag67" \
	"$TOP/tools/flash/bootflag.c" "$TOP/tools/flash/common.c" || { echo "build failed"; exit 1; }
python3 -I "$TOP/tools/flash/mkfixture.py" devset "$T/dev" || { echo "fixture failed"; exit 1; }
TMPDIR=$T python3 -I "$HERE/be67.py" "$T/bootflag67" "$T/dev" || rc=1
exit $rc
