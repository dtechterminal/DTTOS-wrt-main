#!/bin/sh
# ci/ssot.d/sqlite.sh: no second copy of SQLite in the tree, whatever it says
# inside, and the pin is one that ci/sqlite.sh can read.
set -e
n=$(git ls-files -co --exclude-standard 2>/dev/null | grep -E '(^|/)(sqlite3?(ext|rc)?\.(c|h|a|so)|libsqlite3[^/]*|sqlite-[a-z]+-[0-9]+[^/]*)$' || true)
[ -z "$n" ] || { echo "ssot sqlite: a copy of SQLite: $n" >&2; exit 1; }
[ ! -f configs/sqlite.pin ] || grep -qxE 'VERSION=3\.[0-9.]+' configs/sqlite.pin || { echo "ssot sqlite: configs/sqlite.pin has no version" >&2; exit 1; }
