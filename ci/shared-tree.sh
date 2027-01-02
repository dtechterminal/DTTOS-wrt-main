#!/usr/bin/env bash
# ci/shared-tree.sh - on GitHub: hand the built OpenWrt tree of a chip from this
# repository's workflow run to the builds of the routers.
#
#   times        give the files of this checkout the date of their commit. A
#                checkout makes them new, and OpenWrt would build our packages again
#   pack FILE    the tree OPENWRT_DIR after "ci/build.sh prepare toolchain image",
#                without the keys it signs packages with, its settings and its images
#   name         the name of the artifact: the chip, and a hash of all it is made of
#   fetch        find the artifact for this very commit, check it and unpack it to
#                OPENWRT_DIR. Exit code 1, and why, when there is none to be used:
#                then the router builds everything itself
#
# Artifacts are public, and fetch runs in another repository with that one's own
# token, which can read them. It takes one only when GitHub says that image.yml on
# main of this repository made it, from this commit, and its sum is right.
#
#   DEVICE_DIR   the router, as in ci/build.sh
#   SHARED_RUN   take it from this workflow run, whatever started that (image.yml,
#                which tries a branch). The commit has to be the same all the same
set -euo pipefail
TOP=$(cd "$(dirname "$0")/.." && pwd)
PARENT=dtechterminal/DTTOS-wrt-main
OPENWRT_DIR=$(realpath -m "${OPENWRT_DIR:-$TOP/openwrt}")
say() { echo "ci/shared-tree.sh: $*" >&2; }
no() { say "no shared build: $*"; exit 1; }

commit() { git -C "$TOP" rev-parse HEAD; }
name() {
	local target
	target=$("$TOP/ci/build.sh" target)
	[ -n "$target" ] || no "this router's chip has none"
	git -C "$TOP" diff --quiet HEAD || no "the checkout has changes that are in no commit"
	# the commit says what OpenWrt, the patches, the feeds and our packages are.
	# The folder is written into the built files, and the PC's own compiler and
	# libraries are in the host tools
	printf 'shared-%s-%s\n' "${target/\//-}" "$({
		echo 1; commit; git -C "$TOP" rev-parse 'HEAD^{tree}'
		echo "$target"; echo "$TOP $OPENWRT_DIR"; echo "${ImageOS:-?} $(uname -m) ccache=${CCACHE:-0}"
	} | sha256sum | cut -c1-32)"
}

pack() {
	local d n bad
	d=$(dirname "$OPENWRT_DIR"); n=$(basename "$OPENWRT_DIR")
	[ -f "$OPENWRT_DIR/.kernel-built" ] || { say "no built kernel in $OPENWRT_DIR"; exit 2; }
	# each build signs its package lists with a key of its own, and the image
	# trusts that one: neither the key nor a list signed with it leaves here
	tar -C "$d" --anchored \
		--exclude="$n/private-key.pem" --exclude="$n/public-key.pem" --exclude="$n/key-build*" --exclude="$n/*/packages.adb" \
		--exclude="$n/files" --exclude="$n/.config*" --exclude="$n/.ccache" --exclude="$n/logs" \
		--exclude="$n/build_dir/host" --exclude="$n/build_dir/toolchain-*" \
		--exclude="$n/build_dir/target-*/root*" --exclude="$n/bin/targets/*-squashfs-*" \
		-cf - "$n" | zstd -q -T0 -3 -f -o "$1"
	bad=$(zstd -dc "$1" | tar -t | grep -E '(private-key\.pem|/key-build[^/]*|authorized_keys|packages\.adb)$' | grep -v '/feeds/\|/build_dir/' || true)
	[ -z "$bad" ] || { rm -f "$1"; say "these must not be in it: $(echo $bad)"; exit 2; }
	ls -l "$1"
}

fetch() {
	local n c a id digest run got
	n=$(name); c=$(commit)
	a=$(gh api "repos/$PARENT/actions/artifacts?name=$n&per_page=100") || no "GitHub does not answer"
	read -r id digest run < <(jq -r --arg c "$c" --arg run "${SHARED_RUN:-}" '[.artifacts[]
		| select((.expired | not) and .workflow_run.head_sha == $c and .workflow_run.head_repository_id == .workflow_run.repository_id)
		| select($run == "" or (.workflow_run.id | tostring) == $run)]
		| sort_by(.created_at) | last // empty | [.id, .digest // "none", .workflow_run.id] | @tsv' <<<"$a") || no "none for $PARENT@$c"
	gh api "repos/$PARENT/actions/runs/$run" | jq -e --arg c "$c" --arg p "$PARENT" --arg run "${SHARED_RUN:-}" '
		.head_sha == $c and .repository.full_name == $p and .head_repository.full_name == $p
		and .path == ".github/workflows/image.yml" and ($run != "" or .head_branch == "main")' >/dev/null ||
		no "run $run is not one of $PARENT's main at $c"
	tmp=$(mktemp -d -p "$(dirname "$OPENWRT_DIR")"); trap 'rm -rf -- "$tmp"' EXIT
	gh api "repos/$PARENT/actions/artifacts/$id/zip" > "$tmp/zip" || no "artifact $id cannot be downloaded"
	got=sha256:$(sha256sum "$tmp/zip" | cut -d' ' -f1)
	[ "$got" = "$digest" ] || no "artifact $id is $got, GitHub says $digest"
	mkdir "$tmp/x"
	unzip -p "$tmp/zip" tree.tar.zst | zstd -dc | tar -C "$tmp/x" -xf - || no "artifact $id cannot be unpacked"
	[ -d "$tmp/x/$(basename "$OPENWRT_DIR")/.git" ] || no "artifact $id has no $(basename "$OPENWRT_DIR")"
	[ ! -e "$OPENWRT_DIR" ] || no "$OPENWRT_DIR is there already"
	mv "$tmp/x/$(basename "$OPENWRT_DIR")" "$OPENWRT_DIR"
	say "kernel and packages are the shared ones of $PARENT@$c (run $run, $digest)"
}

case "${1:-}" in
times) git -C "$TOP" ls-files -z | (cd "$TOP" && xargs -0 touch -h -d "@$(git log -1 --format=%ct)") ;;
pack) pack "${2:?a file}" ;;
name) name ;;
fetch) fetch ;;
*) echo "usage: ci/shared-tree.sh times | pack FILE | name | fetch" >&2; exit 2 ;;
esac
