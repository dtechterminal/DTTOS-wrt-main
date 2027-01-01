#!/bin/sh
# Host test of tools/test/apart.sh: a test cannot reach this computer's reboot,
# also when it is killed halfway while a script of the router still runs, and it
# does not run at all where it cannot be kept apart.
. "$(dirname "$0")/../apart.sh"
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
fails=0
ok() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fails=$((fails + 1)); fi; }

if [ "${GITHUB_ACTIONS:-}" = true ]; then echo "skip apart: a machine of CI is thrown away"; exit 0; fi

# t FILE: a test that starts like the others
t() { { printf '#!/bin/sh\n. "%s/../apart.sh"\nW=%s\n' "$HERE" "$W"; cat; } > "$W/$1"; chmod +x "$W/$1"; }
fresh() { env -u APART "$@"; }

t what <<'END'
echo "$# $2" > $W/args; cat > $W/in
command -v reboot > $W/cmd; reboot -f 2> $W/said; echo $? > $W/rc
ls /run > $W/run; ls -d /proc/[0-9]* | wc -l > $W/procs; id -u > $W/uid
( echo 1 > /proc/sysrq-trigger ) 2>/dev/null; echo $? > $W/sysrq
exit 7
END
echo hello | fresh "$W/what" one "two words" >/dev/null 2>&1; rc=$?
ok "the result of the test" '[ $rc = 7 ]'
ok "its arguments and its input" '[ "$(cat $W/args) $(cat $W/in)" = "2 two words hello" ]'
ok "the same user" '[ "$(cat $W/uid)" = "$(id -u)" ]'
ok "reboot is the one that does nothing" '[ "$(cat $W/cmd)" = /run/apart/reboot ] && [ "$(cat $W/rc)" = 1 ] && grep -q "not in a test" $W/said'
ok "no socket of systemd or of the system bus" '[ "$(cat $W/run)" = apart ]'
ok "no process of this computer" '[ "$(cat $W/procs)" -lt 12 ]'
ok "no sysrq" '[ "$(cat $W/sysrq)" != 0 ]'

# the script of a router that goes on alone, and a test that removes its stand-ins
t loop <<'END'
mkdir -p $W/bin; printf '#!/bin/sh\n' > $W/bin/reboot; chmod +x $W/bin/reboot
trap 'rm -rf $W/bin' EXIT HUP INT TERM
setsid sh -c "while :; do echo >> $W/alive; sleep 0.1; done" &
echo > $W/started; sleep 30
END
for s in TERM KILL; do
	rm -f "$W/started" "$W/alive"
	env -u APART "$W/loop" >/dev/null 2>&1 & p=$!
	n=0; while [ ! -s "$W/alive" ] && [ $n -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
	kill -$s $p
	wait $p 2>/dev/null; sleep 0.4; a=$(wc -l < "$W/alive"); sleep 0.5
	ok "killed ($s): nothing of it goes on" '[ $a -gt 0 ] && [ "$(wc -l < $W/alive)" = $a ]'
done

mkdir "$W/no"; printf '#!/bin/sh\nexit 1\n' > "$W/no/unshare"; chmod +x "$W/no/unshare"
t never <<'END'
echo > $W/ran
END
PATH=$W/no:$PATH fresh "$W/never" >/dev/null 2>&1; rc=$?
ok "where it cannot be kept apart it does not run" '[ $rc != 0 ] && [ ! -e $W/ran ]'
PATH=/nowhere APART='' "$W/never" >/dev/null 2>&1; rc=$?
ok "nor without unshare" '[ $rc != 0 ] && [ ! -e $W/ran ]'

[ $fails = 0 ] && echo "apart: all passed" || { echo "$fails failed"; exit 1; }
