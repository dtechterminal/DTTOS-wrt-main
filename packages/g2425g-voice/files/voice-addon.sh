#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
#
# /usr/libexec/g2425g-voice/addon install|status
# /usr/libexec/g2425g-voice/addon install-file TAR SHA256SUMS
#   (offline: a voice-addon.tar and the release's SHA256SUMS copied to the
#   router; the same checks from step 4 on)
# /usr/libexec/g2425g-voice/addon auto
#   (the init script, when the phone service is on but Asterisk is missing:
#   a firmware update keeps the settings but not the add-on. Waits until
#   the router is online, then installs; see auto_install)
#
# Installs the voice add-on of THIS release: Asterisk and the libraries the
# image does not carry, published as voice-addon.tar next to the image.
#   1. RELEASE from /etc/g2425g-release, repo from cortex-update (uci)
#   2. free space: /usr needs ADDON_KB, /tmp twice the download
#   3. SHA256SUMS and voice-addon.tar over HTTPS only (curl, CA checked)
#   4. the tar's SHA-256 must be the one in SHA256SUMS
#   5. apk add from the tar's packages.adb, signed with this build's key
#      (/etc/apk/keys, put there by base-files): apk checks the index
#      signature and every package's hash; nothing is installed untrusted
#   6. restart g2425g-voice when it is enabled
# Progress and the result go to $STATE (JSON) for cortex.voice to read.
# Safe to run again: apk skips what is installed. One run at a time.

# ADDON_TEST_ROOT: the host test's fake root (tests/test-addon.sh); empty
# on the router
ROOT=${ADDON_TEST_ROOT:-}

# STATE_DIR, ADDON_STATE, ADDON_LOCK, ADDON_KB (free space the
# install needs; see voice-paths.sh), ASTERISK_BIN, MODULE_DIR, CA_BUNDLE
# and write_state()
. "$ROOT/usr/share/g2425g-voice/paths.sh"

ADDON=voice-addon.tar
RUN=$ROOT$STATE_DIR
STATE=$ROOT$ADDON_STATE
WORK=$ROOT/tmp/g2425g-voice-addon
LOCK=$ROOT$ADDON_LOCK
CA=$CA_BUNDLE
# the releases: the GitHub repository cortex-update checks
# (cortex-update.settings.repo), else this one
REPO_DEFAULT=dtechterminal/g2425g-openwrt
# auto: wait up to AUTO_WAIT seconds for a default route, then try
# AUTO_TRIES times, AUTO_RETRY seconds apart
AUTO_WAIT=900
AUTO_TRIES=3
AUTO_RETRY=300

state() { # state detail
	write_state "$STATE" "$1" "$(printf '%s' "$2" | tr -d '"\\' | tr '\n\t' '  ' | cut -c1-200)"
	logger -t g2425g-voice "add-on: $1${2:+: $2}"
}

# the RELEASE= of /etc/g2425g-release (written by ci/build.sh), or ''
addon_release() {
	sed -n "s/^RELEASE=['\"]\{0,1\}\([A-Za-z0-9._+-]*\).*/\1/p" "$ROOT/etc/g2425g-release" 2>/dev/null
}

# published RELEASE: is it a tag that can have an add-on to download? Releases
# are v<digits>..., test releases test-<name>. A development build is
# dev-<commit> (ci/build.sh) and is published nowhere.
published() {
	case "$1" in
	v[0-9]*|test-?*) return 0 ;;
	esac
	return 1
}

# owner/name of the release repository
addon_repo() {
	local repo

	repo=$(uci -q get cortex-update.settings.repo)
	case "$repo" in
	*/*) ;;
	*) repo=$REPO_DEFAULT ;;
	esac
	echo "$repo"
}

# release_url REPO TAG: where the release's assets are downloaded from
release_url() {
	echo "https://github.com/$1/releases/download/$2"
}

fail() { state error "$1"; rm -rf "$WORK"; exit 1; }

fetch() { # url out
	set -- curl -sSfL --proto '=https' --proto-redir '=https' --retry 2 --connect-timeout 20 -o "$2" "$1"
	[ -f "$CA" ] && set -- "$@" --cacert "$CA"
	"$@" 2>"$WORK/curl.err"
}

install_addon() {
	local release repo base want

	release=$(addon_release)
	[ -n "$release" ] || fail "no RELEASE in /etc/g2425g-release"
	published "$release" || fail "release $release is a development build: it has no published add-on"
	repo=$(addon_repo)
	printf '%s' "$repo" | grep -qE '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' || fail "bad repository name in cortex-update"
	base=$(release_url "$repo" "$release")

	space_check

	rm -rf "$WORK"
	mkdir -p "$WORK" || fail "cannot create $WORK"

	state downloading "SHA256SUMS of $release"
	fetch "$base/SHA256SUMS" "$WORK/SHA256SUMS" || fail "cannot download SHA256SUMS of $release: $(head -c 160 "$WORK/curl.err")"
	want=$(awk -v n="$ADDON" '$2 == n || $2 == "*" n { print $1 }' "$WORK/SHA256SUMS" | head -n 1)
	printf '%s' "$want" | grep -qE '^[0-9a-f]{64}$' || fail "release $release has no voice add-on"

	state downloading "$ADDON of $release"
	fetch "$base/$ADDON" "$WORK/$ADDON" || fail "cannot download the add-on: $(head -c 160 "$WORK/curl.err")"
	install_from "$release"
}

# $WORK/$ADDON and $WORK/SHA256SUMS are there; $1: the release, for messages
install_from() {
	local want got names

	want=$(awk -v n="$ADDON" '$2 == n || $2 == "*" n { print $1 }' "$WORK/SHA256SUMS" | head -n 1)
	printf '%s' "$want" | grep -qE '^[0-9a-f]{64}$' || fail "SHA256SUMS lists no $ADDON"
	state verifying "$ADDON"
	got=$(sha256sum "$WORK/$ADDON" | cut -d' ' -f1)
	[ "$got" = "$want" ] || fail "the add-on's SHA-256 does not match SHA256SUMS"

	mkdir -p "$WORK/x"
	tar -xf "$WORK/$ADDON" -C "$WORK/x" || fail "cannot unpack the add-on"
	rm -f "$WORK/$ADDON"
	[ -s "$WORK/x/packages.adb" ] && [ -s "$WORK/x/PACKAGES" ] || fail "the add-on has no package index"
	names=$(grep -E '^[a-z0-9][a-z0-9._+-]*$' "$WORK/x/PACKAGES" | tr '\n' ' ')
	[ -n "$names" ] || fail "the add-on lists no packages"

	state installing "$(echo $names | wc -w) packages"
	# only this index: no feeds from the internet, no cache on flash; the lock
	# may be held by /usr/sbin/g2425g-apps, which puts the apps back
	# shellcheck disable=SC2086
	apk add --wait 600 --no-cache --repositories-file /dev/null --repository "$WORK/x/packages.adb" $names \
		> "$WORK/apk.log" 2>&1 || fail "apk: $(tail -n 3 "$WORK/apk.log")"
	command -v asterisk >/dev/null || [ -x "$ROOT$ASTERISK_BIN" ] || fail "apk finished but asterisk is missing"

	# not apps of the user's: /usr/sbin/g2425g-apps leaves them to us
	mkdir -p "$ROOT/lib/g2425g" && printf '%s\n' $names > "$ROOT/lib/g2425g/voice-addon-packages"
	rm -rf "$WORK"
	if [ "$(uci -q get g2425g-voice.main.enabled)" = 1 ]; then
		state restarting g2425g-voice
		"$ROOT/etc/init.d/g2425g-voice" restart >/dev/null 2>&1
	fi
	state done "installed for $1"
}

# what the init script needs to start Asterisk on the line
installed() {
	[ -x "$ROOT$ASTERISK_BIN" ] && [ -f "$ROOT$MODULE_DIR/chan_en75xx.so" ]
}

# a default route (IPv4 or IPv6): the download has a chance
online() {
	ip -4 route 2>/dev/null | grep -q '^default' ||
		ip -6 route 2>/dev/null | grep -q '^default'
}

# auto: after a firmware update the image has no Asterisk again, while the
# settings still have the phone service on. Put this release's add-on back
# without anyone pressing the button. Development builds have no published
# add-on: nothing to do. An install the web UI starts meanwhile wins (the
# lock); a failure leaves the button and its error, as a manual install would.
auto_install() {
	local waited=0 try=1 rc

	published "$(addon_release)" || return 0
	installed && return 0
	logger -t g2425g-voice "add-on: missing (removed by a firmware update?); installing it for this release once the router is online"
	until online; do
		if [ "$waited" -ge "$AUTO_WAIT" ]; then
			state error "not online within $((AUTO_WAIT / 60)) minutes: install the add-on from the Phone settings"
			return 1
		fi
		sleep 10
		waited=$((waited + 10))
	done
	while :; do
		installed && return 0
		# a subshell: fail() exits it, and the lock goes with it
		(
			exec 9>"$LOCK"
			flock -n 9 || exit 2
			install_addon
		)
		rc=$?
		[ "$rc" = 0 ] && return 0
		[ "$rc" = 2 ] && return 0	# another install is running
		[ "$try" -ge "$AUTO_TRIES" ] && return 1
		try=$((try + 1))
		sleep "$AUTO_RETRY"
	done
}

# free space checks shared by both modes
space_check() {
	local free kb

	# where /usr goes: the big partition (/usr/sbin/g2425g-apps) or the overlay
	free=$(df -k /usr | awk 'NR==2 { print $4 }')
	[ "${free:-0}" -ge "$ADDON_KB" ] || fail "not enough flash: ${free:-0} KB free, the add-on needs about $ADDON_KB KB"
	kb=$(df -k /tmp | awk 'NR==2 { print $4 }')
	[ "${kb:-0}" -ge $((ADDON_KB * 2)) ] || fail "not enough memory in /tmp for the download"
}

case "$1" in
install)
	mkdir -p "$RUN"
	# one run at a time; a second caller reports busy
	exec 9>"$LOCK"
	flock -n 9 || { echo busy; exit 2; }
	install_addon
	;;
install-file)
	[ -f "$2" ] && [ -f "$3" ] || { echo "usage: $0 install-file TAR SHA256SUMS" >&2; exit 1; }
	mkdir -p "$RUN"
	exec 9>"$LOCK"
	flock -n 9 || { echo busy; exit 2; }
	space_check
	rm -rf "$WORK"
	mkdir -p "$WORK" || fail "cannot create $WORK"
	cp "$2" "$WORK/$ADDON" && cp "$3" "$WORK/SHA256SUMS" || fail "cannot copy the files to $WORK"
	install_from "$(addon_release)"
	;;
auto)
	mkdir -p "$RUN"
	auto_install
	;;
status)
	cat "$STATE" 2>/dev/null || echo '{"state":"none"}'
	;;
*)
	echo "usage: $0 install|install-file|auto|status" >&2
	exit 1
	;;
esac
