#!/bin/sh
# Host test of ci/children.sh: the child list, "does this change the
# firmware" and the next release tag.
. "$(dirname "$0")/../apart.sh"
set -eu
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fails=0
is() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: '$2', want '$3'"; fails=$((fails + 1)); fi; }

printf '# note\nme/one\tyes\nme/two\tno\nme/three\tyes\n' > "$W/c.tsv"
is "list: only the ones that build" "$(CHILDREN=$W/c.tsv sh "$TOP/ci/children.sh" list | tr '\n' ' ')" "me/one me/three "
is "list: every line is owner/name, yes or no" "$(awk -F'\t' '!/^#/ && ($1 !~ /^[^\/ ]+\/[^\/ ]+$/ || $2 !~ /^(yes|no)$/ || NF != 2)' "$TOP/ci/children.tsv")" ""

next() { printf '%s\n' $2 | sh "$TOP/ci/children.sh" next-tag "$1"; }
is "next-tag: the first of a month" "$(next 2027.1 'v2026.12.9')" v2027.1.1
is "next-tag: by number, not by text" "$(next 2026.12 'v2026.12.9 v2026.12.10 v2026.12.2')" v2026.12.11
is "next-tag: 2026.1 is not 2026.12" "$(next 2026.1 'v2026.12.55')" v2026.1.1
is "next-tag: other tags are skipped" "$(next 2026.12 'v2026.12.3-rc1 test v2026.12.2')" v2026.12.3
is "next-tag: no tags at all" "$(next 2026.12 '')" v2026.12.1

G=$W/r; mkdir -p "$G/ci"; cp "$TOP/ci/children.sh" "$G/ci/"
g() { git -C "$G" -c user.name=t -c user.email=t@example.net "$@"; }
g init -q; g add -A; g commit -qm base; base=$(g rev-parse HEAD)
aff() {	# FILE: does a change of it alone reach the image
	g checkout -q --detach "$base"; mkdir -p "$G/$(dirname "$1")"; echo x >> "$G/$1"; g add -A; g commit -qm x
	if sh "$G/ci/children.sh" affects "$base" "$(g rev-parse HEAD)"; then echo yes; else echo no; fi
}
for f in packages/a/Makefile packages/a/files/x.uc openwrt-patches/0001-a.patch configs/feeds.conf ci/build.sh tools/flash/common.h; do
	is "affects: $f" "$(aff $f)" yes
done
for f in README.md notes/a.txt packages/a/README.md packages/a/tests/run.sh tools/test/x/test.sh .github/workflows/test.yml ci/ssot.d/a.tsv ci/children.tsv; do
	is "affects: not $f" "$(aff $f)" no
done
is "affects: nothing changed" "$(sh "$G/ci/children.sh" affects "$base" "$base" && echo yes || echo no)" no
is "affects: an unknown old commit" "$(sh "$G/ci/children.sh" affects 1111111111111111111111111111111111111111 "$base" && echo yes || echo no)" yes

# the install.sh that names a child's release for the updater: cortex-update's
# installer_release() takes one RELEASE= line and no second one
eval "$(sed -n '/^name_release() {/,/^}/p' "$TOP/ci/build.sh")"
SUMS_ASSET=SHA256SUMS REPO=me/one RELEASE=v2027.1.2
name_release > "$W/install.sh"
is "release name: one line the updater takes" "$(grep -Ex "RELEASE='[A-Za-z0-9._+-]{1,64}'" "$W/install.sh")" "RELEASE='v2027.1.2'"
is "release name: run by hand it installs nothing" "$(sh "$W/install.sh" 2>&1 || echo "exit $?")" "v2027.1.2: this router has no one-line installer. See https://github.com/me/one#readme
exit 1"
[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "children: all passed"
