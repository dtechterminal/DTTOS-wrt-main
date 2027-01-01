#!/bin/sh
# Host tests for the release signature tools (tools/release):
#   keygen.sh  makes the key pairs, modes 700/600, never replaces a key;
#              keygen.sh NAME makes the extra pairs of a key rotation
#   sign.sh    signs a release's SHA256SUMS (format v1, lib.sh) with every
#              key pair, with a stubbed gh: never GitHub
#   verify.sh  the PC-side check, the way the box's cortex-sigverify does it
#   check.sh   the promote job's check: keys of the firmware at the tag and
#              of the latest release, from a local "feed" git repo
#
#   tools/test/release-sign/test.sh
#
# Throwaway keys only (HOME points into a scratch dir). Skips (exit 0)
# when the host openssl has no ML-DSA (OpenSSL before 3.5, LibreSSL):
# GitHub's ubuntu-24.04 runners have OpenSSL 3.0, so test.yml also runs
# this in an Alpine container (lib.sh OPENSSL_IMAGE). BUSYBOX=path also
# runs verify.sh with busybox applets only (as in that container).
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
TOP=$(cd "$HERE/../../.." && pwd)
R=$TOP/tools/release
T=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-relsign.XXXXXX") || exit 1
trap 'rm -rf -- "$T"' EXIT

export HOME="$T/home"
unset G2425G_RELEASE_KEYS GH_TOKEN GITHUB_TOKEN CHECK_FEEDS_DIR
. "$R/lib.sh"
if ! need_openssl 2>"$T/why"; then
	echo "SKIP release-sign: $(cat "$T/why")"
	exit 0
fi

PASS=0 FAIL=0
ok() { PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$1"; [ ! -s "$T/err" ] || sed 's/^/     /' "$T/err"; }
# keep: the last command's output, for the next check to read ($T/out
# and $T/err are the running command's own)
keep() { cp "$T/out" "$T/last.out"; cp "$T/err" "$T/last.err"; }
# t NAME CMD...: CMD succeeds
t() { n=$1; shift; if "$@" >"$T/out" 2>"$T/err"; then ok "$n"; else bad "$n"; fi; keep; }
# f NAME TEXT CMD...: CMD fails and says TEXT (on stdout or stderr)
f() {
	n=$1 w=$2; shift 2
	if "$@" >"$T/out" 2>"$T/err"; then bad "$n (succeeded)"
	elif cat "$T/out" "$T/err" | grep -qF -- "$w"; then ok "$n"
	else bad "$n (wrong error, want: $w)"; fi
	keep
}

facts=$(RELEASE=v2026.12.32 bash "$TOP/ci/build.sh" facts)
fact() { printf '%s\n' "$facts" | sed -n "s/^$1=//p"; }
REPO=$(fact repo) SUMS=$(fact sums) SIG=$(fact sig)
SUPS=$(fact sysupgrade)
SUP=$(printf '%s\n' "$SUPS" | head -n 1)
TAG=v2026.12.32
KD=$HOME/.config/g2425g-release

# ---- keygen.sh --------------------------------------------------------
t "keygen makes the key pairs" sh "$R/keygen.sh"
t "keygen: key dir is mode 700" test "$(stat -c %a "$KD")" = 700
for a in $SIG_ALGS; do
	s=$(alg_stem "$a")
	for x in key pub; do
		t "keygen: $s.$x.pem is mode 600" test "$(stat -c %a "$KD/$s.$x.pem")" = 600
	done
	t "keygen: $s.pub.pem is a $a key" test "$(key_alg "$KD/$s.pub.pem")" = "$a"
done
sums_before=$(cat "$KD"/*.pem | sha256sum)
f "keygen refuses to replace existing keys" "refusing to replace" sh "$R/keygen.sh"
t "keygen: existing keys unchanged" test "$(cat "$KD"/*.pem | sha256sum)" = "$sums_before"
mkdir -p "$T/home2/.config/g2425g-release"
echo keep >"$T/home2/.config/g2425g-release/mldsa65.pub.pem"
f "keygen refuses when one key file exists" "refusing to replace" env HOME="$T/home2" sh "$R/keygen.sh"
t "keygen: nothing written next to the existing file" test ! -e "$T/home2/.config/g2425g-release/ed25519.key.pem"
t "keygen: the existing file is untouched" test "$(cat "$T/home2/.config/g2425g-release/mldsa65.pub.pem")" = keep
f "keygen refuses a bad key name" "usage" sh "$R/keygen.sh" 'New/Key'
f "keygen takes at most one name" "usage" sh "$R/keygen.sh" a b
t "keygen: a bad name wrote nothing" test "$(cat "$KD"/*.pem | sha256sum)" = "$sums_before"

# ---- key ids ----------------------------------------------------------
for a in $SIG_ALGS; do
	s=$(alg_stem "$a")
	want=$(openssl pkey -pubin -in "$KD/$s.pub.pem" -outform DER | openssl dgst -sha256 -r | cut -c1-16)
	got=$(keyid "$KD/$s.pub.pem")
	t "keyid of the $a key is SHA-256 of its DER, first 8 bytes" test "$got" = "$want"
	printf '%s' "$got" | grep -Eqx '[0-9a-f]{16}'
	t "keyid of the $a key is 16 lower-case hex digits" test $? = 0
done
t "keyid of a file that is no key is empty" test -z "$(echo junk >"$T/junk.pem"; keyid "$T/junk.pem")"

# ---- a fake release and a stubbed gh ----------------------------------
mkdir -p "$T/bin" "$T/rel"
hash() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
{
	for n in install.sh install-from-pc.sh slotcompose voice-addon.tar; do
		printf '%s  %s\n' "$(hash "$n")" "$n"
	done
	printf '%s\n' "$SUPS" | while IFS= read -r s; do
		[ -n "$s" ] || continue
		printf '%s  %s\n' "$(hash "$s")" "$s"
	done
} >"$T/rel/$SUMS"
cp "$T/rel/$SUMS" "$T/SUMS.orig"
cat >"$T/bin/gh" <<'EOF'
#!/bin/sh
# stub gh for the release-sign tests: "release view|download|upload" on
# the directory $GH_REL, which stands for release $GH_TAG of $GH_REPO;
# "api repos/$GH_REPO/releases/latest" says $GH_LATEST; when that is "none"
# it fails, and the release list has $GH_FULL full releases
echo "gh $*" >>"$GH_LOG"
if [ "$1" = api ]; then
	if [ "$GH_LATEST" = none ]; then
		case $2 in
		"repos/$GH_REPO/releases?per_page=100") [ -n "${GH_FULL:-}" ] || exit 1; echo "$GH_FULL"; exit 0 ;;
		*) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
		esac
	fi
	[ "$2" = "repos/$GH_REPO/releases/latest" ] || { echo "stub gh: api $2" >&2; exit 9; }
	echo "$GH_LATEST"; exit 0
fi
[ "$1" = release ] || { echo "stub gh: not a release command" >&2; exit 9; }
cmd=$2 tag=$3
shift 3
repo='' pats='' dir=. clobber='' files=''
while [ $# -gt 0 ]; do
	case $1 in
	--repo) repo=$2; shift ;;
	--pattern) pats="$pats $2"; shift ;;
	--dir) dir=$2; shift ;;
	--json | --jq) shift ;;
	--clobber) clobber=1 ;;
	-*) echo "stub gh: unknown option $1" >&2; exit 9 ;;
	*) files="$files $1" ;;
	esac
	shift
done
[ "$repo" = "$GH_REPO" ] || { echo "stub gh: wrong repo '$repo'" >&2; exit 9; }
[ "$tag" = "$GH_TAG" ] || { echo "release not found" >&2; exit 1; }
case $cmd in
view) echo "prerelease=${GH_PRE:-true}"; ls "$GH_REL" ;;
download)
	for p in $pats; do
		[ -f "$GH_REL/$p" ] || { echo "no asset matches $p" >&2; exit 1; }
		[ ! -e "$dir/$p" ] || { echo "$dir/$p exists" >&2; exit 1; }
		cp "$GH_REL/$p" "$dir/"
	done ;;
upload)
	for x in $files; do
		b=$(basename "$x")
		[ -n "$clobber" ] || [ ! -e "$GH_REL/$b" ] || { echo "asset $b already exists" >&2; exit 1; }
		cp "$x" "$GH_REL/$b"
	done ;;
*) echo "stub gh: no $cmd" >&2; exit 9 ;;
esac
EOF
chmod 755 "$T/bin/gh"
export PATH="$T/bin:$PATH" GH_REL="$T/rel" GH_TAG=$TAG GH_REPO=$REPO GH_LOG="$T/gh.log"
: >"$GH_LOG"

# ---- sign.sh ----------------------------------------------------------
t "sign --dry-run signs and checks" sh "$R/sign.sh" "$TAG" --dry-run
t "sign --dry-run prints the signature" test "$(head -n 1 "$T/last.out")" = "$SIG_HEADER"
t "sign --dry-run uploads nothing" test ! -e "$T/rel/$SIG"
t "sign signs and uploads" sh "$R/sign.sh" "$TAG"
t "sign: $SIG is on the release" test -s "$T/rel/$SIG"
t "sign: $SUMS is unchanged" cmp -s "$T/rel/$SUMS" "$T/SUMS.orig"
t "sign: no upload without --clobber" sh -c '! grep -q -- --clobber "$1"' sh "$GH_LOG"
S=$T/rel/$SIG
t "signature: line 1 is the header" test "$(head -n 1 "$S")" = "$SIG_HEADER"
t "signature: one line per algorithm" test "$(wc -l <"$S")" = $((1 + $(echo $SIG_ALGS | wc -w)))
t "signature: at most SIG_MAX bytes" test "$(wc -c <"$S")" -le "$SIG_MAX"
t "signature: LF line ends only" sh -c '! grep -q "$(printf "\r")" "$1"' sh "$S"
mkdir "$T/trust"
for a in $SIG_ALGS; do
	s=$(alg_stem "$a")
	id=$(keyid "$KD/$s.pub.pem")
	cp "$KD/$s.pub.pem" "$T/trust/$a-$id.pem"
	line=$(grep "^$a " "$S")
	# musl caps regex repeats at 255: the length is checked on its own
	b=${line##* }
	printf '%s\n' "$line" | grep -Eqx "$a $id [A-Za-z0-9+/]+={0,2}" && [ ${#b} = "$(alg_b64len "$a")" ]
	t "signature: the $a line is '<alg> <keyid> <base64>' with the key's id" test $? = 0
	printf '%s' "${line##* }" | openssl base64 -d -A >"$T/$s.bin"
	t "signature: the $a signature is $(alg_siglen "$a") bytes" test "$(wc -c <"$T/$s.bin")" = "$(alg_siglen "$a")"
	t "signature: openssl pkeyutl -verify takes the $a line" \
		openssl pkeyutl -verify -rawin -pubin -inkey "$KD/$s.pub.pem" -in "$T/rel/$SUMS" -sigfile "$T/$s.bin"
	cp "$T/rel/$SUMS" "$T/tampered"
	printf '0000000000000000000000000000000000000000000000000000000000000000  evil.bin\n' >>"$T/tampered"
	f "signature: the $a line does not verify a tampered $SUMS" "Failure" \
		openssl pkeyutl -verify -rawin -pubin -inkey "$KD/$s.pub.pem" -in "$T/tampered" -sigfile "$T/$s.bin"
done
f "sign refuses to replace a signature" "already has $SIG" sh "$R/sign.sh" "$TAG"
t "sign --clobber replaces it" sh "$R/sign.sh" "$TAG" --clobber
t "sign --clobber passes --clobber to gh upload" grep -q -- "upload $TAG .*--clobber" "$GH_LOG"
f "sign refuses a name that is not a v-tag" "not a release tag" sh "$R/sign.sh" latest
f "sign refuses a tag with odd characters" "bad tag name" sh "$R/sign.sh" 'v1;x'
f "sign refuses an unknown option" "usage" sh "$R/sign.sh" "$TAG" --force
f "sign: a release gh cannot see" "gh cannot see" sh "$R/sign.sh" v2026.12.99 --dry-run
grep -v "  $SUP\$" "$T/SUMS.orig" >"$T/rel/$SUMS"
f "sign refuses a $SUMS without the sysupgrade image" "does not list $SUP" sh "$R/sign.sh" "$TAG" --dry-run
{ cat "$T/SUMS.orig"; echo 'not a checksum line'; } >"$T/rel/$SUMS"
f "sign refuses a $SUMS with a line that is not a checksum" "not '<sha256>  <name>'" sh "$R/sign.sh" "$TAG" --dry-run
cp "$T/SUMS.orig" "$T/rel/$SUMS"
t "sign: a release that is not a pre-release is signed, with a note" env GH_PRE=false sh "$R/sign.sh" "$TAG" --dry-run
t "sign: a release that is not a pre-release: the note says so" grep -q "not a pre-release" "$T/last.err"
cp -a "$KD" "$T/kd-wrong"
openssl genpkey -algorithm ED25519 -out "$T/kd-wrong/ed25519.key.pem" 2>/dev/null
f "sign refuses a private key that is not the public key's" "does not belong" \
	env G2425G_RELEASE_KEYS="$T/kd-wrong" sh "$R/sign.sh" "$TAG" --dry-run
cp -a "$KD" "$T/kd-dup"
cp "$T/kd-dup/ed25519.key.pem" "$T/kd-dup/ed25519-dup.key.pem"
cp "$T/kd-dup/ed25519.pub.pem" "$T/kd-dup/ed25519-dup.pub.pem"
f "sign refuses the same key twice" "same key as another pair" \
	env G2425G_RELEASE_KEYS="$T/kd-dup" sh "$R/sign.sh" "$TAG" --dry-run
rm "$T/kd-dup/ed25519-dup.pub.pem"
f "sign refuses a private key without its public key" "no readable public key" \
	env G2425G_RELEASE_KEYS="$T/kd-dup" sh "$R/sign.sh" "$TAG" --dry-run
f "sign without keys says how to make them" "keygen.sh" env G2425G_RELEASE_KEYS="$T/none" sh "$R/sign.sh" "$TAG" --dry-run

# ---- verify.sh --------------------------------------------------------
V="sh $R/verify.sh"
D=$T/rel/$SUMS
ED=$(grep '^ed25519 ' "$S") ML=$(grep '^ml-dsa-65 ' "$S")
mk() { printf '%s\n' "$@" >"$T/s"; }
# a second, untrusted pair of each, and its lines
mkdir "$T/other"
for a in $SIG_ALGS; do
	s=$(alg_stem "$a")
	openssl genpkey -algorithm "$(alg_ossl "$a")" -out "$T/other/$s.key" 2>/dev/null
	openssl pkey -in "$T/other/$s.key" -pubout -out "$T/other/$a.pem"
	openssl pkeyutl -sign -rawin -inkey "$T/other/$s.key" -in "$D" -out "$T/other/$s.bin"
	eval "O_$s=\"$a \$(keyid \"\$T/other/\$a.pem\") \$(openssl base64 -A -in \"\$T/other/\$s.bin\")\""
done
t "verify: the uploaded signature is valid" $V "$T/trust" "$S" "$D"
f "verify: a tampered $SUMS is refused" "does not verify" $V "$T/trust" "$S" "$T/tampered"
b64=${ED##* } c=$(printf '%s' "$b64" | cut -c10)
case $c in A) r=B ;; *) r=A ;; esac
mk "$SIG_HEADER" "${ED%"$b64"}$(printf '%s' "$b64" | cut -c1-9)$r$(printf '%s' "$b64" | cut -c11-)" "$ML"
f "verify: a changed ed25519 signature is refused" "does not verify" $V "$T/trust" "$T/s" "$D"
b64=${ML##* } c=$(printf '%s' "$b64" | cut -c100)
case $c in A) r=B ;; *) r=A ;; esac
mk "$SIG_HEADER" "$ED" "${ML%"$b64"}$(printf '%s' "$b64" | cut -c1-99)$r$(printf '%s' "$b64" | cut -c101-)"
f "verify: a changed ml-dsa-65 signature is refused" "does not verify" $V "$T/trust" "$T/s" "$D"
mk "$SIG_HEADER" "$ED"
f "verify: no ml-dsa-65 line is refused (hybrid: both needed)" "no ml-dsa-65" $V "$T/trust" "$T/s" "$D"
mk "$SIG_HEADER" "$ML"
f "verify: no ed25519 line is refused (hybrid: both needed)" "no ed25519" $V "$T/trust" "$T/s" "$D"
mk "$SIG_HEADER" "slh-dsa-sha2-128s 0123456789abcdef c29tZXRoaW5n" "$ED" "" "future-alg whatever" "$ML"
t "verify: lines of other algorithms and empty lines are ignored" $V "$T/trust" "$T/s" "$D"
mk "$SIG_HEADER" "$O_ed25519" "$ED" "$O_mldsa65" "$ML"
t "verify: lines of untrusted keys are ignored (key rotation)" $V "$T/trust" "$T/s" "$D"
mk "$SIG_HEADER" "$O_ed25519" "$O_mldsa65"
f "verify: only untrusted keys: refused" "no ed25519" $V "$T/trust" "$T/s" "$D"
cp "$T/other/ed25519.pem" "$T/other/ml-dsa-65.pem" "$T/trust/"
mk "$SIG_HEADER" "$O_ed25519" "$O_mldsa65"
t "verify: a newly trusted key pair verifies on its own" $V "$T/trust" "$T/s" "$D"
rm "$T/trust/ed25519.pem" "$T/trust/ml-dsa-65.pem"
mk "g2425g-signature v2" "$ED" "$ML"
f "verify: another header is refused" "first line" $V "$T/trust" "$T/s" "$D"
mk "$ED" "$ML"
f "verify: no header is refused" "first line" $V "$T/trust" "$T/s" "$D"
printf '%s\r\n%s\r\n%s\r\n' "$SIG_HEADER" "$ED" "$ML" >"$T/s"
f "verify: CRLF line ends are refused" "LF line ends" $V "$T/trust" "$T/s" "$D"
# a NUL byte: grep takes it for a line break, the box refuses it
{ printf '%s\n%s' "$SIG_HEADER" "$ED"; printf '\000'; printf '\n%s\n' "$ML"; } >"$T/nul"
f "verify: a NUL byte in a line is refused" "not printable ASCII" $V "$T/trust" "$T/nul" "$D"
{ printf '%s\n%s\n%s\n' "$SIG_HEADER" "$ED" "$ML"; head -c 70000 /dev/zero | tr '\0' '\n'; } >"$T/s"
f "verify: a signature file over SIG_MAX is refused" "too large" $V "$T/trust" "$T/s" "$D"
mk "$SIG_HEADER" "ed25519 $(keyid "$T/trust/ed25519-"*.pem)" "$ML"
f "verify: an ed25519 line without a signature is refused" "malformed" $V "$T/trust" "$T/s" "$D"
e=${ED#ed25519 } ide=${e%% *}
# the first digit made an upper-case letter, so the id always changes
mk "$SIG_HEADER" "ed25519 A$(printf '%s' "${ide#?}" | tr 'a-f' 'A-F') ${e#* }" "$ML"
f "verify: an upper-case key id is refused" "malformed" $V "$T/trust" "$T/s" "$D"
mk "$SIG_HEADER" "$(printf '%s' "$ED" | sed 's/^ed25519 /ed25519  /')" "$ML"
f "verify: two spaces are refused" "malformed" $V "$T/trust" "$T/s" "$D"
mk "$SIG_HEADER" "${ED%==}AAAA==" "$ML"
f "verify: a signature of the wrong length is refused" "base64 characters" $V "$T/trust" "$T/s" "$D"
mk "$SIG_HEADER" "ed25519 $(keyid "$T/trust/ml-dsa-65-"*.pem) ${ED##* }" "$ML"
f "verify: a line naming a key of the other algorithm is refused" "is a ml-dsa-65 key" $V "$T/trust" "$T/s" "$D"
echo junk >"$T/trust/junk.pem"
t "verify: a key file that does not load is skipped" $V "$T/trust" "$S" "$D"
rm "$T/trust/junk.pem"
mkdir "$T/empty"
f "verify: no trusted keys: refused" "no ed25519" $V "$T/empty" "$S" "$D"
f "verify: wrong argument count" "usage" $V "$T/trust" "$S"
f "verify: a directory as the file" "not a readable regular file" $V "$T/trust" "$S" "$T"

if [ -n "${BUSYBOX:-}" ] && [ -x "$BUSYBOX" ]; then
	mkdir "$T/bb"
	for a in $("$BUSYBOX" --list); do ln -s "$BUSYBOX" "$T/bb/$a"; done
	ln -sf "$(command -v openssl)" "$T/bb/openssl"
	# a small busybox (e.g. initcpio's) may lack tr: then the host's
	[ -e "$T/bb/tr" ] || ln -s "$(command -v tr)" "$T/bb/tr"
	t "verify (busybox applets only): valid" env PATH="$T/bb" "$T/bb/sh" "$R/verify.sh" "$T/trust" "$S" "$D"
	f "verify (busybox applets only): tampered refused" "does not verify" \
		env PATH="$T/bb" "$T/bb/sh" "$R/verify.sh" "$T/trust" "$S" "$T/tampered"
	mk "$SIG_HEADER" "slh-dsa-sha2-128s 0123456789abcdef c29tZXRoaW5n" "$O_ed25519" "$ED" "$ML"
	t "verify (busybox applets only): other algorithms and keys ignored" \
		env PATH="$T/bb" "$T/bb/sh" "$R/verify.sh" "$T/trust" "$T/s" "$D"
	f "verify (busybox applets only): a NUL byte is refused" "not printable ASCII" \
		env PATH="$T/bb" "$T/bb/sh" "$R/verify.sh" "$T/trust" "$T/nul" "$D"
	cp -a "$T/bb" "$T/bb-notr" && rm "$T/bb-notr/tr"
	f "verify without tr refuses (never passes unchecked)" "tr failed" \
		env PATH="$T/bb-notr" "$T/bb-notr/sh" "$R/verify.sh" "$T/trust" "$S" "$D"
else
	echo "SKIP busybox cases (set BUSYBOX=/path/to/busybox)"
fi

# ---- check.sh ---------------------------------------------------------
t "check --keys: a signed release passes" sh "$R/check.sh" "$TAG" --keys "$T/trust"
t "check --keys: says it is signed" grep -q "is signed" "$T/last.out"
f "check --keys: keys that are not the signer's are refused" "does not verify" sh "$R/check.sh" "$TAG" --keys "$T/other"

# a key rotation: new pairs next to the old ones
t "keygen NAME makes the new pairs of a rotation" sh "$R/keygen.sh" new
f "keygen NAME refuses to replace them" "refusing to replace" sh "$R/keygen.sh" new
mkdir "$T/kd-new" "$T/newpub"
for a in $SIG_ALGS; do
	s=$(alg_stem "$a")
	t "keygen NAME: $s-new.key.pem is mode 600" test "$(stat -c %a "$KD/$s-new.key.pem")" = 600
	cp "$KD/$s-new.key.pem" "$T/kd-new/$s.key.pem"
	cp "$KD/$s-new.pub.pem" "$T/kd-new/$s.pub.pem"
	cp "$KD/$s-new.pub.pem" "$T/newpub/$a-$(keyid "$KD/$s-new.pub.pem").pem"
done

# the feed: a git repository with commits of different trusted keys
git init -q "$T/feed"
commit() { git -C "$T/feed" add -A && git -C "$T/feed" -c user.name=test -c user.email=test@example.net commit -qm "$1" --allow-empty && git -C "$T/feed" rev-parse HEAD; }
mkdir -p "$T/feed/$FEED_KEYS"
cp "$T/trust"/*.pem "$T/feed/$FEED_KEYS/"
pin_old=$(commit old)
cp "$T/newpub"/*.pem "$T/feed/$FEED_KEYS/"
pin_both=$(commit both)
rm "$T/feed/$FEED_KEYS"/*.pem
cp "$T/newpub"/*.pem "$T/feed/$FEED_KEYS/"
pin_new=$(commit new)
rm -r "${T:?}/feed/$FEED_KEYS"
pin_none=$(commit none)
# configs/feeds.conf of each tag (CHECK_FEEDS_DIR stands for git show)
OLD=v2026.12.31
mkdir "$T/feeds"
feeds() { echo "src-git-full cortex file://$T/feed^$2" >"$T/feeds/$1"; }
export CHECK_FEEDS_DIR="$T/feeds" GH_LATEST=$OLD

# the signature uploaded above: the old pairs only
feeds "$TAG" "$pin_old"; feeds "$OLD" "$pin_old"
t "check: a release both firmwares' keys verify passes" sh "$R/check.sh" "$TAG"
t "check: it checked the latest release's keys too" grep -q "boxes on $OLD" "$T/last.out"
feeds "$OLD" "$pin_none"
t "check: a latest release from before signatures is noted" sh "$R/check.sh" "$TAG"
t "check: the note says those boxes do not check" grep -q "do not check signatures" "$T/last.out"
t "check: a tag that is the latest release already" env GH_LATEST="$TAG" sh "$R/check.sh" "$TAG"
t "check: the note says it is the latest" grep -q "already the latest" "$T/last.out"
t "check: the first release of a repository" env GH_LATEST=none GH_FULL=0 sh "$R/check.sh" "$TAG"
t "check: the note says there is none yet" grep -q "no latest release yet" "$T/last.out"
f "check: no answer about the latest, but there are releases" "cannot find the latest" env GH_LATEST=none GH_FULL=2 sh "$R/check.sh" "$TAG"
f "check: no answer at all is refused" "cannot find the latest" env GH_LATEST=none sh "$R/check.sh" "$TAG"
feeds "$TAG" "$pin_none"
f "check: a tag whose firmware has no keys is refused" "trusts no release key" sh "$R/check.sh" "$TAG"
echo "src-git-full cortex file://$T/feed^main" >"$T/feeds/$TAG"
f "check: a pin that is not a commit id is refused" "no cortex pin" sh "$R/check.sh" "$TAG"
f "check: a tag that is not in the checkout is refused" "not in this checkout" \
	env -u CHECK_FEEDS_DIR GH_TAG=v2026.12.99 sh "$R/check.sh" v2026.12.99

# a child repository's tag names the parent commit in parent.lock, and the
# feeds.conf is that commit's; an older tag still has its own feeds.conf
PA=$T/parent CH=$T/child
mkdir -p "$PA/tools/flash" "$PA/configs" "$CH/configs"
cp -R "$TOP/ci" "$PA/"; cp -R "$TOP/tools/release" "$PA/tools/"
cp "$TOP/tools/flash/common.h" "$PA/tools/flash/"
cg() { d=$1; shift; git -C "$d" -c user.name=t -c user.email=t@example.net "$@"; }
echo "src-git-full cortex file://$T/feed^$pin_old" >"$PA/configs/feeds.conf"
cg "$PA" init -q; cg "$PA" add -A; cg "$PA" commit -qm parent
cp "$PA/configs/feeds.conf" "$CH/configs/"
cg "$CH" init -q; cg "$CH" add -A; cg "$CH" commit -qm old; cg "$CH" tag "$OLD"
cg "$CH" rm -q configs/feeds.conf; cg "$PA" rev-parse HEAD >"$CH/parent.lock"
cg "$CH" add -A; cg "$CH" commit -qm new; cg "$CH" tag "$TAG"
childcheck() { env -u CHECK_FEEDS_DIR TAGS_DIR="$CH" sh "$PA/tools/release/check.sh" "$TAG"; }
t "check: a child's tag, through parent.lock" childcheck
t "check: and the last release from before the split" grep -q "boxes on $OLD" "$T/last.out"
retag() { cg "$CH" add -A; cg "$CH" commit -qm x; cg "$CH" tag -f "$TAG" >/dev/null; }
echo 1111111111111111111111111111111111111111 >"$CH/parent.lock"; retag
f "check: a parent commit that is not there is refused" "is not in" childcheck
echo main >"$CH/parent.lock"; retag
f "check: a parent.lock that is not a commit id is refused" "not one commit id" childcheck
cg "$CH" rm -q parent.lock; retag
f "check: a tag with neither file is refused" "neither configs/feeds.conf nor parent.lock" childcheck

# rotation: firmware TAG trusts only the new keys, the boxes on OLD the old
feeds "$TAG" "$pin_new"; feeds "$OLD" "$pin_old"
f "check: signed with the old keys only, TAG trusts the new: refused" "under the keys of the firmware at $TAG" \
	sh "$R/check.sh" "$TAG"
t "sign with only the new pairs" env G2425G_RELEASE_KEYS="$T/kd-new" sh "$R/sign.sh" "$TAG" --clobber
f "check: signed with the new keys only, boxes trust the old: refused (lockout)" "under the keys of the boxes on $OLD" \
	sh "$R/check.sh" "$TAG"
t "sign with every pair, old and new" sh "$R/sign.sh" "$TAG" --clobber
for a in $SIG_ALGS; do
	t "signature: two $a lines (old and new key)" test "$(grep -c "^$a " "$S")" = 2
done
t "check: signed with old and new keys passes" sh "$R/check.sh" "$TAG"
feeds "$TAG" "$pin_both"
t "check: TAG trusting both keys passes" sh "$R/check.sh" "$TAG"
t "verify: boxes trusting only the new keys take it" $V "$T/newpub" "$S" "$D"
t "verify: boxes trusting only the old keys take it" $V "$T/trust" "$S" "$D"

cp "$T/tampered" "$T/rel/$SUMS"
f "check: a $SUMS changed after signing is refused" "does not verify" sh "$R/check.sh" "$TAG" --keys "$T/trust"
cp "$T/SUMS.orig" "$T/rel/$SUMS"
rm "$T/rel/$SIG"
f "check: a release without $SIG is refused" "has no $SIG" sh "$R/check.sh" "$TAG" --keys "$T/trust"
f "check refuses a name that is not a v-tag" "not a release tag" sh "$R/check.sh" main

# ---- a Cortex release (--cortex): luci-cortex's own, for every router ----
CT=v1.500.20 CO=v1.499.20 CREPO=$(bash "$TOP/ci/cortex.sh" facts | sed -n 's/^repo=//p')
mkdir "$T/crel" "$T/cbin"
{ for n in cortex.json cortex-mipsel_24kc.tar; do printf '%s  %s\n' "$(hash "$n")" "$n"; done; } >"$T/crel/$SUMS"
# "gh api" for luci-cortex and the routers' repositories; the rest is the stub above
cat >"$T/cbin/gh" <<EOF
#!/bin/sh
[ "\$1" = api ] || exec "$T/bin/gh" "\$@"
case \$2 in
repos/$CREPO/releases/latest) echo "$CO" ;;
repos/*/releases/latest) [ "\$2" != "\$GH_NEW_ROUTER" ] || exit 1; echo "$TAG" ;;
repos/*/contents/parent.lock*) cat "$T/lock" ;;
*) exit 9 ;;
esac
EOF
chmod 755 "$T/cbin/gh"
cg "$PA" rev-parse HEAD >"$T/lock"
cp "$TOP/configs/feeds.conf" "$PA/configs/"	# names the repository; the keys come from the commit in the lock
git -C "$T/feed" tag "$CO" "$pin_old"; git -C "$T/feed" tag "$CT" "$pin_both"
c() { x=$1; shift; env PATH="$T/cbin:$PATH" GH_REL="$T/crel" GH_TAG=$CT GH_REPO="$CREPO" CHECK_CORTEX_URL="file://$T/feed" sh "$PA/tools/release/$x.sh" --cortex "$CT" "$@"; }
t "cortex: signed and uploaded" c sign
t "cortex: the next step is its own workflow" grep -q "cortex.yml --repo $CREPO" "$T/last.out"
t "cortex: signed with every pair: passes" c check
cp "$T/last.out" "$T/check.out"
t "cortex: the keys of the last Cortex were checked" grep -q "Cortex $CO" "$T/last.out"
t "cortex: and those of every router" test "$(grep -c "the keys of dtechterminal/.* $TAG: trusted" "$T/check.out")" = "$(grep -c '^dtechterminal/' "$TOP/ci/children.tsv")"
t "cortex: a router without a release is noted" env GH_NEW_ROUTER="repos/$(grep -m1 -o '^dtechterminal/[^	]*' "$TOP/ci/children.tsv")/releases/latest" PATH="$T/cbin:$PATH" GH_REL="$T/crel" GH_TAG=$CT GH_REPO="$CREPO" CHECK_CORTEX_URL="file://$T/feed" sh "$PA/tools/release/check.sh" --cortex "$CT"
t "cortex: the note says so" grep -q "no latest release" "$T/last.out"
t "cortex: signed again with only the new pairs" env G2425G_RELEASE_KEYS="$T/kd-new" PATH="$T/cbin:$PATH" GH_REL="$T/crel" GH_TAG=$CT GH_REPO="$CREPO" sh "$PA/tools/release/sign.sh" --cortex "$CT" --clobber
f "cortex: routers trust only the old keys: refused" "under the keys of" c check
grep -v cortex.json "$T/crel/$SUMS" >"$T/x"; cp "$T/x" "$T/crel/$SUMS"
f "cortex: no manifest in $SUMS: refused" "does not list cortex.json" c sign --dry-run

# ---- multi-image router (DEVICE_DIR) ------------------------------------
# a device with two sysupgrade images, like the H660GM-A
H660_DIR=/home/ankur/orca/workspaces/h660gm-a-openwrt/parity-2026-12-65-h660/device
if [ -f "$H660_DIR/device.sh" ]; then
	mfacts=$(DEVICE_DIR="$H660_DIR" RELEASE=v2027.1.1 bash "$TOP/ci/build.sh" facts)
	mfact() { printf '%s\n' "$mfacts" | sed -n "s/^$1=//p"; }
	MSUPS=$(mfact sysupgrade)
	MREPO=$(mfact repo)
	MSUP_COUNT=$(printf '%s\n' "$MSUPS" | grep -c .)
	t "multi-image: facts lists two sysupgrade images" test "$MSUP_COUNT" = 2
	t "multi-image: facts lists the airtel image" sh -c 'printf "%s\n" "$1" | grep -qF airtel' sh "$MSUPS"
	t "multi-image: facts lists the generic image" sh -c 'printf "%s\n" "$1" | grep -qF generic' sh "$MSUPS"
	t "multi-image: REPO comes from the child's git remote" test "$MREPO" = dtechterminal/dttos-h660gm-a

	# sign/check with two images: build a checksum file that lists both
	MTAG=v2027.1.1
	mkdir -p "$T/mrel"
	{
		printf '%s  %s\n' "$(hash install)" install.sh
		printf '%s\n' "$MSUPS" | while IFS= read -r s; do
			[ -n "$s" ] || continue
			printf '%s  %s\n' "$(hash "$s")" "$s"
		done
	} >"$T/mrel/$SUMS"
	cp "$T/mrel/$SUMS" "$T/MSUMS.orig"

	export GH_REL="$T/mrel" GH_TAG=$MTAG GH_REPO=$MREPO
	t "multi-image: sign --dry-run with two images" \
		env DEVICE_DIR="$H660_DIR" REPO="$MREPO" sh "$R/sign.sh" "$MTAG" --dry-run
	t "multi-image: sign with two images uploads" \
		env DEVICE_DIR="$H660_DIR" REPO="$MREPO" sh "$R/sign.sh" "$MTAG"
	t "multi-image: signature is on the release" test -s "$T/mrel/$SIG"
	t "multi-image: check --keys passes" \
		env DEVICE_DIR="$H660_DIR" REPO="$MREPO" sh "$R/check.sh" "$MTAG" --keys "$T/trust"

	# one sysupgrade missing from SHA256SUMS
	MSUP2=$(printf '%s\n' "$MSUPS" | tail -n 1)
	grep -v "  $MSUP2\$" "$T/MSUMS.orig" >"$T/mrel/$SUMS"
	rm -f "$T/mrel/$SIG"
	f "multi-image: sign refuses when one image is missing" "does not list $MSUP2" \
		env DEVICE_DIR="$H660_DIR" REPO="$MREPO" sh "$R/sign.sh" "$MTAG" --dry-run

	# restore
	cp "$T/MSUMS.orig" "$T/mrel/$SUMS"
	export GH_REL="$T/rel" GH_TAG=$TAG GH_REPO=$REPO
else
	echo "SKIP multi-image tests (no H660GM-A device directory at $H660_DIR)"
fi

# ---- REPO unset for a port ---------------------------------------------
mkdir -p "$T/no-remote/device"
echo 'DEVICE=test_board' >"$T/no-remote/device/device.sh"
f "REPO unset for a port without a git remote" "REPO is not" \
	env -u REPO -u GITHUB_REPOSITORY DEVICE_DIR="$T/no-remote/device" RELEASE=v1 \
	bash "$TOP/ci/build.sh" facts

# ---- first promotion: no latest release (full sign + check) -------------
# restore the original checksum file and re-sign for the old tag
cp "$T/SUMS.orig" "$T/rel/$SUMS"
rm -f "$T/rel/$SIG"
feeds "$TAG" "$pin_old"
t "first-promo: sign" sh "$R/sign.sh" "$TAG"
t "first-promo: check with no latest release" env GH_LATEST=none GH_FULL=0 sh "$R/check.sh" "$TAG"
t "first-promo: check says no latest" grep -q "no latest release yet" "$T/last.out"

echo
echo "RESULT: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
