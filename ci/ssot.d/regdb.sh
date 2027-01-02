#!/bin/sh
# ci/ssot.d/regdb.sh: no second copy of the WiFi country rules in the tree, and
# the pin is one that ci/regdb.sh can read, of the signer it trusts.
set -e
n=$(git ls-files -co --exclude-standard 2>/dev/null | grep -E '(^|/)(regulatory\.(db|bin)(\.p7s)?|wireless-regdb[^/]*\.(tar|patch)[^/]*)$' || true)
[ -z "$n" ] || { echo "ssot regdb: a copy of the WiFi country rules: $n" >&2; exit 1; }
[ -f configs/regdb.pin ] || exit 0
grep -qxE 'VERSION=20[0-9]{2}\.[01][0-9]\.[0-3][0-9]' configs/regdb.pin || { echo "ssot regdb: configs/regdb.pin has no version" >&2; exit 1; }
s=$(sed -n 's/^SIGNER=\${REGDB_SIGNER:-\([0-9A-F]*\)}$/\1/p' ci/regdb.sh)
[ -n "$s" ] && grep -qxF "SIGNED_BY=$s" configs/regdb.pin || { echo "ssot regdb: configs/regdb.pin is not of the signer in ci/regdb.sh" >&2; exit 1; }
