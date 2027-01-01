# shellcheck shell=sh
# A test must never restart the PC it runs on. Scripts of the router call reboot,
# reboot -f and sysrq, and a stand-in in PATH is not enough: a test that was
# stopped halfway has removed its stand-ins while a script still ran, and that
# one found the PC's own reboot. So every test starts with
#
#	. "$(dirname "$0")/../apart.sh"
#
# which starts it again in namespaces of its own (Linux, no root needed):
#   - processes: when the test ends or is killed, everything it started is gone
#   - users: no right to restart or to write /proc/sysrq-trigger
#   - an empty /run: no socket of systemd, logind or the system bus
# and with a reboot, poweroff, halt and shutdown that do nothing behind the
# test's own. Where this does not work the test does not run. Only a machine of
# GitHub's CI, thrown away afterwards, goes on without.
# ci/test-lint.sh looks for the line above in every test.

apart() { [ "${APART:-}" = 1 ] && [ ! -e /run/systemd ] && [ ! -e /run/dbus ]; }

if ! apart && [ "${GITHUB_ACTIONS:-}" != true ]; then
	# shellcheck disable=SC2016
	APART_IN='
		mount -t tmpfs none /run && mkdir /run/apart || exit 1
		for n in reboot poweroff halt shutdown; do
			printf "#!/bin/sh\necho \"%s: not in a test\" >&2\nexit 1\n" "$n" > "/run/apart/$n" && chmod 755 "/run/apart/$n" || exit 1
		done
		unset DBUS_SYSTEM_BUS_ADDRESS DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR APART_IN
		PATH=/run/apart:$PATH APART=1; export PATH APART
		u=$1 g=$2; shift 2
		# this shell is the first process here: when it goes, all the others do
		trap "exit 143" HUP INT TERM
		exec 3<&0
		unshare -U --map-user="$u" --map-group="$g" -- "$@" <&3 3<&- &
		wait $!'
	# shellcheck disable=SC2046
	exec unshare -Urmpf --forward-signals --kill-child=KILL --mount-proc sh -c "$APART_IN" sh "$(id -u)" "$(id -g)" \
		$(sed -n '1s/^#! *//p' "$0") "$0" "$@"
	echo "$0: cannot be run apart from this computer (see tools/test/apart.sh): not run" >&2
	exit 1
fi
