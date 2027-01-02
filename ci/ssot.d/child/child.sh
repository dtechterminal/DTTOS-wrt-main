#!/bin/sh
# What every child repository repeats and must agree on. Runs from the top of
# the child; SSOT_HOME is the parent this file belongs to.
bad=0
no() { echo "$*"; bad=1; }

grep -Eqx '[0-9a-f]{40}' parent.lock || no "parent.lock is not a commit id"

# the repository's own name: the updater's setting and build.sh have it, and
# the parent's list. In our own CI it is also the repository that runs this
list=$(grep -v '^#' "$SSOT_HOME/ci/children.tsv" | cut -f1)
default=$(sed -n 's/.*{GITHUB_REPOSITORY:-\([^}][^}]*\)}}.*/\1/p' "$SSOT_HOME/ci/build.sh" | sort -u)
[ -n "$default" ] || no "no default repository in the parent's ci/build.sh"
self=
for r in $list; do [ "${GITHUB_REPOSITORY:-}" != "$r" ] || self=$r; done
set -- device/files/etc/uci-defaults/51-*-update-repo
if [ -f "$1" ]; then
	[ $# = 1 ] || no "more than one update-repo script: $*"
	name=$(sed -n "s/^uci set cortex-update\.settings\.repo='\(.*\)'\$/\1/p" "$1")
	echo "$list" | grep -qxF -- "$name" || no "$1 sets '$name', which is not in the parent's ci/children.tsv"
	[ -z "$self" ] || [ "$name" = "$self" ] || no "$1 sets '$name', but this is $self"
	want="[ \"\$(uci -q get cortex-update.settings.repo)\" = \"$default\" ] || exit 0
uci set cortex-update.settings.repo='$name'
uci commit cortex-update
exit 0"
	[ "$(grep -v '^#' "$1")" = "$want" ] || no "$1 is not the same script as in the other children"
else
	name=$default
	[ -z "$self" ] || [ "$self" = "$default" ] || no "no 51-*-update-repo: this router would be offered $default's updates"
fi
repo=$(sed -n 's/^export REPO=\${REPO:-\(.*\)}$/\1/p' build.sh)
[ -z "$repo" ] || [ "$repo" = "$name" ] || no "build.sh has REPO $repo, the updater $name"

# the part of build.sh that gets the parent. REPO may stand in between
sed '/^# the links in install\.sh/d; /^export REPO=/d' build.sh |
	sed -n '/^set -euo pipefail$/,/^export DEVICE_DIR=/p' |
	diff "$SSOT_HOME/ci/ssot.d/child/build.sh.txt" - || no "build.sh differs from the other children's (the parent's ci/ssot.d/child/build.sh.txt)"

# the router's address in links and ssh commands is the one in the image
ip=$(sed -n 's/^CONFIG_TARGET_PREINIT_IP="\(.*\)"$/\1/p' device/diffconfig 2>/dev/null)
if [ -n "$ip" ]; then
	for f in README.md device/release.md notes/*.md; do
		[ -f "$f" ] || continue
		for a in $(grep -oE '(https?://|root@)192\.168\.[0-9]+\.[0-9]+' "$f" | sed 's/.*[/@]//' | sort -u); do
			[ "$a" = "$ip" ] || no "$f sends people to $a, the image has $ip (device/diffconfig)"
		done
	done
fi

# releases are made by the parent's workflows, at its main. Offering one to
# routers is optional: a router with test builds only has no such job
w=.github/workflows/release.yml
if [ -f "$w" ]; then
	for u in build-child promote-child; do
		[ "$u" = build-child ] || grep -q 'promote' "$w" || continue
		grep -qxE " *uses: dtechterminal/DTTOS-wrt-main/\.github/workflows/$u\.yml@main" "$w" || no "$w does not call the parent's $u.yml@main"
	done
fi
exit $bad
