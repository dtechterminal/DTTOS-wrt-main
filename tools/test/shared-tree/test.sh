#!/bin/sh
# Host test of ci/shared-tree.sh and ci/all-routers.sh: which built tree a router
# takes from GitHub, what never goes into one, and several routers from one tree.
# GitHub is a folder here (a stand-in for gh); no network, no build.
. "$(dirname "$0")/../apart.sh"
set -eu
TOP=$(cd "$(dirname "$0")/../../.." && pwd)
for t in jq zstd unzip python3; do command -v $t >/dev/null || { echo "SKIP shared-tree: no $t"; exit 0; }; done
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fails=0
is() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: '$2', want '$3'"; fails=$((fails + 1)); fi; }

# a checkout of "the parent", with a stand-in for ci/build.sh
mkdir -p "$W/p/ci" "$W/bin" "$W/hub"
cp "$TOP/ci/shared-tree.sh" "$TOP/ci/all-routers.sh" "$W/p/ci/"
printf '#!/bin/sh\n[ "$1" != target ] || echo "${T_TARGET-chip/sub}"\n' > "$W/p/ci/build.sh"; chmod +x "$W/p/ci/build.sh"
g() { git -C "$W/p" -c user.name=t -c user.email=t@example.net -c commit.gpgsign=false "$@"; }
git init -q "$W/p"; g add -A; GIT_COMMITTER_DATE='@1000000000 +0000' g commit -qm x; c=$(g rev-parse HEAD)
# gh api URL: a file of the hub, asked for by its last parts
cat > "$W/bin/gh" <<'E2'
#!/bin/sh
case $2 in
*/actions/artifacts\?name=*) n=${2#*name=}; jq --arg n "${n%%&*}" '{artifacts: [.artifacts[] | select(.name == $n)]}' "$HUB/list" ;;
*/actions/runs/*) cat "$HUB/run" ;;
*/zip) cat "$HUB/zip" ;;
*) exit 1 ;;
esac
E2
chmod +x "$W/bin/gh"
export HUB="$W/hub" PATH="$W/bin:$PATH" OPENWRT_DIR="$W/o/openwrt" ImageOS=ubuntu24
S=$W/p/ci/shared-tree.sh

"$S" times
is "times: the files have the date of the commit" "$(stat -c %Y "$W/p/ci/build.sh")" 1000000000

# a built tree, with everything that must stay at home
o=$OPENWRT_DIR
mkdir -p "$o/.git" "$o/files/etc/dropbear" "$o/bin/targets/chip/sub/packages" "$o/bin/packages/a" "$o/build_dir/host/x" \
	"$o/build_dir/toolchain-x" "$o/build_dir/target-x/root-chip" "$o/build_dir/target-x/linux-chip_sub/linux-6" "$o/staging_dir/packages/chip" "$o/dl" "$o/.ccache"
for f in .git/HEAD .kernel-built private-key.pem public-key.pem key-build key-build.pub files/etc/dropbear/authorized_keys files/etc/wifi-key \
	.config .config.seed .ccache/x bin/packages/a/packages.adb bin/packages/a/x-1.apk staging_dir/packages/chip/packages.adb \
	bin/targets/chip/sub/o-squashfs-factory.bin bin/targets/chip/sub/packages/kmod-1.apk build_dir/host/x/x build_dir/toolchain-x/x \
	build_dir/target-x/root-chip/x build_dir/target-x/linux-chip_sub/linux-6/.config build_dir/target-x/linux-chip_sub/linux-6/vmlinux dl/x.tar.xz; do echo "$f" > "$o/$f"; done
"$S" pack "$W/tree.tar.zst" >/dev/null
is "pack: what is in it" "$(zstd -dc "$W/tree.tar.zst" | tar -t | grep -v '/$' | sed 's|^openwrt/||' | LC_ALL=C sort | tr '\n' ' ')" \
	".git/HEAD .kernel-built bin/packages/a/x-1.apk bin/targets/chip/sub/packages/kmod-1.apk build_dir/target-x/linux-chip_sub/linux-6/.config build_dir/target-x/linux-chip_sub/linux-6/vmlinux dl/x.tar.xz "
mkdir "$o/x"; echo k > "$o/x/private-key.pem"
is "pack: a key in another folder stops it" "$("$S" pack "$W/no.zst" 2>&1 >/dev/null | grep -o 'must not be in it: .*'; ls "$W/no.zst" 2>/dev/null)" "must not be in it: openwrt/x/private-key.pem"
rm -r "$o"

name=$("$S" name)
is "name: the chip and a hash" "$(echo "$name" | grep -cE '^shared-chip-sub-[0-9a-f]{32}$')" 1
is "name: the folder counts" "$([ "$(OPENWRT_DIR=$W/other "$S" name)" != "$name" ] && echo other)" other
is "name: a chip without a shared kernel" "$(T_TARGET='' "$S" name 2>&1)" "ci/shared-tree.sh: no shared build: this router's chip has none"

P=dtechterminal/DTTOS-wrt-main
(cd "$W" && python3 -m zipfile -c "$HUB/zip" tree.tar.zst); sum=sha256:$(sha256sum "$HUB/zip" | cut -d' ' -f1)
good() {	# the artifact and its run as they have to be
	jq -n --arg n "$name" --arg c "$c" --arg d "$sum" '{artifacts: [{id: 5, name: $n, expired: false, created_at: "2027-01-01", digest: $d,
		workflow_run: {id: 7, head_sha: $c, repository_id: 1, head_repository_id: 1}}]}' > "$HUB/list"
	jq -n --arg c "$c" --arg p $P '{head_sha: $c, head_branch: "main", path: ".github/workflows/image.yml", repository: {full_name: $p}, head_repository: {full_name: $p}}' > "$HUB/run"
}
change() { jq "$2" "$HUB/$1" > "$HUB/new"; mv "$HUB/new" "$HUB/$1"; }
fetch() { rm -rf "$OPENWRT_DIR"; if "$S" fetch 2> "$W/why"; then echo taken; else sed 's/.*no shared build: //; s/ .*//' "$W/why" | tail -n 1; fi; [ ! -d "$OPENWRT_DIR" ] || echo tree; }
no() { is "$1" "$(fetch | tr '\n' ' ')" "$2 "; }
good; no "fetch: the right one" "taken tree"
is "fetch: nothing else is left" "$(ls "$W/o")" openwrt
is "fetch: it says from where" "$(grep -c "shared ones of $P@$c (run 7, $sum)" "$W/why")" 1
good; change list '.artifacts = []'; no "fetch: none" none
good; change list '.artifacts[0].expired = true'; no "fetch: too old" none
good; change list '.artifacts[0].workflow_run.head_sha = "0"'; no "fetch: of another commit" none
good; change list '.artifacts[0].workflow_run.head_repository_id = 2'; no "fetch: of a fork" none
good; change list '.artifacts[0].name = "shared-x"'; no "fetch: of other ingredients" none
good; change run '.head_branch = "feat/x"'; no "fetch: of a branch" run
good; change run '.path = ".github/workflows/test.yml"'; no "fetch: of another workflow" run
good; change run '.head_repository.full_name = "someone/DTTOS-wrt-main"'; no "fetch: the run is of a fork" run
good; change list '.artifacts[0].digest = "sha256:0"'; no "fetch: a wrong sum" artifact
good; change list 'del(.artifacts[0].digest)'; no "fetch: no sum" artifact
good; change run '.head_branch = "feat/x"'; SHARED_RUN=7; export SHARED_RUN
no "fetch: a branch, the run is named" "taken tree"
SHARED_RUN=8 no "fetch: another run is named" none
unset SHARED_RUN; rm -rf "$W/o"
echo x >> "$W/p/ci/build.sh"; good; no "fetch: a checkout with changes" the
g checkout -q ci/build.sh

# several routers
for r in one two three; do
	mkdir -p "$W/$r/device"; : > "$W/$r/device/device.sh"
	printf '#!/bin/sh\necho "%s $* ${REPO:-norepo} $PARENT_DIR $OPENWRT_DIR" >> "%s/calls"\n[ %s != two ] || { echo broken; exit 3; }\nmkdir -p "$DIST"; echo image > "$DIST/image"\n' $r "$W" $r > "$W/$r/build.sh"
	chmod +x "$W/$r/build.sh"
done
mkdir -p "$W/o"
all() { REPO=a/b DIST=$W/dist "$W/p/ci/all-routers.sh" "$@" 2>&1; }
if all "$W/one" "$W/two" "$W/three" > "$W/out"; then rc=0; else rc=$?; fi
is "all routers: one failed" "$rc" 1
is "all routers: each from the same parent and tree" "$(tr '\n' ';' < "$W/calls")" \
	"$(for r in one two three; do printf '%s prepare build bundle norepo %s %s;' $r "$W/p" "$OPENWRT_DIR"; done)"
is "all routers: the others have their images" "$(cd "$W/dist" && ls -d */image | tr '\n' ' ')" "one/image three/image "
is "all routers: what it says" "$(grep -cE '^(one: done|two: FAILED|three: done) in [0-9]+:[0-9]{2}$' "$W/out")" 3
if all "$W/one" "$W/p" > "$W/out"; then rc=0; else rc=$?; fi
is "all routers: a folder that is none" "$rc $(grep -c "is not a router's repository" "$W/out")" "2 1"
[ "$fails" = 0 ] || { echo "$fails failed"; exit 1; }
echo "shared-tree: all passed"
