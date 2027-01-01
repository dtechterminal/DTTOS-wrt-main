#!/bin/sh
# Host test of voice-addon.sh "auto" (the add-on put back after a firmware
# update) and of the releases "install" takes: a fake root (ADDON_TEST_ROOT) and stub uci, logger, ip, curl,
# apk, df and sleep on PATH. Nothing reaches the network or the host's apk.
set -u
here=$(cd "$(dirname "$0")" && pwd)
files=$here/../files
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*" >&2; }

STUB=$T/stub
mkdir -p "$STUB"
cat > "$STUB/uci" <<'EOF'
#!/bin/sh
case "$*" in
*g2425g-voice.main.enabled) echo 1 ;;
*) exit 1 ;;
esac
EOF
cat > "$STUB/logger" <<'EOF'
#!/bin/sh
shift 2
echo "$*" >> "$ADDON_TEST_ROOT/log"
EOF
# online once $R/online exists
cat > "$STUB/ip" <<'EOF'
#!/bin/sh
[ -e "$ADDON_TEST_ROOT/online" ] && [ "$1" = -4 ] && echo "default via 192.0.2.1 dev wan"
exit 0
EOF
# serves $R/srv/<name>; $R/curl-fail holds how many calls fail first
cat > "$STUB/curl" <<'EOF'
#!/bin/sh
R=$ADDON_TEST_ROOT out= url=
while [ $# -gt 0 ]; do
	case "$1" in
	-o) out=$2; shift ;;
	https://*) url=$1 ;;
	esac
	shift
done
echo "$url" >> "$R/curl.calls"
n=$(cat "$R/curl-fail" 2>/dev/null || echo 0)
if [ "$n" -gt 0 ]; then
	echo $((n - 1)) > "$R/curl-fail"
	echo "curl: (6) Could not resolve host" >&2
	exit 6
fi
cp "$R/srv/${url##*/}" "$out"
EOF
cat > "$STUB/apk" <<'EOF'
#!/bin/sh
. "$ADDON_TEST_ROOT/usr/share/g2425g-voice/paths.sh"
mkdir -p "$ADDON_TEST_ROOT${ASTERISK_BIN%/*}" "$ADDON_TEST_ROOT$MODULE_DIR"
printf '#!/bin/sh\n' > "$ADDON_TEST_ROOT$ASTERISK_BIN"
chmod +x "$ADDON_TEST_ROOT$ASTERISK_BIN"
: > "$ADDON_TEST_ROOT$MODULE_DIR/chan_en75xx.so"
echo "$*" >> "$ADDON_TEST_ROOT/apk.calls"
EOF
cat > "$STUB/df" <<'EOF'
#!/bin/sh
printf 'Filesystem 1K-blocks Used Available Use%% Mounted\nx 999999 0 999999 0%% /\n'
EOF
# no waiting; after $R/online-after sleeps the router goes online
cat > "$STUB/sleep" <<'EOF'
#!/bin/sh
R=$ADDON_TEST_ROOT
echo "$1" >> "$R/sleep.calls"
n=$(wc -l < "$R/sleep.calls")
[ -f "$R/online-after" ] && [ "$n" -ge "$(cat "$R/online-after")" ] && : > "$R/online"
exit 0
EOF
chmod +x "$STUB"/*

# a release's assets: voice-addon.tar and SHA256SUMS
SRV=$T/srv-template
mkdir -p "$SRV/x"
printf 'index\n' > "$SRV/x/packages.adb"
printf 'asterisk\nasterisk-chan-en75xx\n' > "$SRV/x/PACKAGES"
tar -cf "$SRV/voice-addon.tar" -C "$SRV/x" packages.adb PACKAGES
(cd "$SRV" && sha256sum voice-addon.tar > SHA256SUMS)

# fresh fake root: RELEASE $1
mkroot() {
	R=$T/root
	rm -rf "$R"
	mkdir -p "$R/usr/share/g2425g-voice" "$R/etc/init.d" "$R/srv" "$R/tmp"
	cp "$files/voice-paths.sh" "$R/usr/share/g2425g-voice/paths.sh"
	printf 'RELEASE=%s\nFLAVOUR=release\n' "$1" > "$R/etc/g2425g-release"
	printf '#!/bin/sh\necho "$1" >> "%s/init.calls"\n' "$R" > "$R/etc/init.d/g2425g-voice"
	chmod +x "$R/etc/init.d/g2425g-voice"
	cp "$SRV/voice-addon.tar" "$SRV/SHA256SUMS" "$R/srv/"
}

addon() {
	ADDON_TEST_ROOT=$R PATH="$STUB:$PATH" sh "$files/voice-addon.sh" "$1"
}
auto() { addon auto; }
lines() { [ -f "$1" ] && wc -l < "$1" | tr -d ' ' || echo 0; }
state() { sed -n 's/.*"state":"\([^"]*\)".*/\1/p' "$R/var/run/g2425g-voice/addon.json" 2>/dev/null; }
installed() {
	. "$files/voice-paths.sh"
	[ -x "$R$ASTERISK_BIN" ] && [ -f "$R$MODULE_DIR/chan_en75xx.so" ]
}

# 1. a development build: no published add-on, nothing happens
mkroot dev-0123abc
: > "$R/online"
auto && ok || bad "dev build: exit $?"
[ "$(lines "$R/curl.calls")" = 0 ] && ok || bad "dev build: downloaded"
[ ! -e "$R/log" ] && ok || bad "dev build: logged $(cat "$R/log")"

# 2. already installed: nothing to do
mkroot v2099.1.1
: > "$R/online"
ADDON_TEST_ROOT=$R "$STUB/apk" add x
rm -f "$R/apk.calls"
auto && ok || bad "installed: exit $?"
[ "$(lines "$R/curl.calls")" = 0 ] && ok || bad "installed: downloaded"

# 3. after an update: offline at first, then online; installs, restarts
mkroot v2099.1.1
echo 3 > "$R/online-after"
auto && ok || bad "update: exit $?"
installed && ok || bad "update: asterisk not installed"
[ "$(lines "$R/sleep.calls")" = 3 ] && ok || bad "update: $(lines "$R/sleep.calls") waits, want 3"
grep -q '^https://github.com/dtechterminal/g2425g-openwrt/releases/download/v2099.1.1/voice-addon.tar$' "$R/curl.calls" &&
	ok || bad "update: url $(cat "$R/curl.calls")"
[ "$(cat "$R/init.calls" 2>/dev/null)" = restart ] && ok || bad "update: service not restarted"
[ "$(state)" = done ] && ok || bad "update: state $(state)"
grep -q 'once the router is online' "$R/log" && ok || bad "update: no log line"

# 4. the first two downloads fail: the third try installs
mkroot v2099.1.1
: > "$R/online"
echo 2 > "$R/curl-fail"
auto && ok || bad "retry: exit $?"
installed && ok || bad "retry: not installed"
[ "$(grep -c '^300$' "$R/sleep.calls")" = 2 ] && ok || bad "retry: waits $(tr '\n' ' ' < "$R/sleep.calls")"

# 5. every try fails: gives up after three, the error stays for the UI
mkroot v2099.1.1
: > "$R/online"
echo 99 > "$R/curl-fail"
auto && bad "give up: exit 0" || ok
installed && bad "give up: installed" || ok
[ "$(lines "$R/curl.calls")" = 3 ] && ok || bad "give up: $(lines "$R/curl.calls") downloads, want 3"
[ "$(state)" = error ] && ok || bad "give up: state $(state)"

# 6. never online: one error after the wait, no download
mkroot v2099.1.1
auto && bad "offline: exit 0" || ok
[ "$(lines "$R/curl.calls")" = 0 ] && ok || bad "offline: downloaded"
[ "$(state)" = error ] && ok || bad "offline: state $(state)"
grep -q 'not online within 15 minutes' "$R/var/run/g2425g-voice/addon.json" && ok || bad "offline: $(cat "$R/var/run/g2425g-voice/addon.json")"

# 7. an install from the web UI holds the lock: leave it to that one
mkroot v2099.1.1
: > "$R/online"
mkdir -p "$R/var/run/g2425g-voice"
. "$files/voice-paths.sh"
exec 8>"$R$ADDON_LOCK"
flock -n 8 || bad "lock: cannot take it"
auto && ok || bad "lock: exit $?"
[ "$(lines "$R/curl.calls")" = 0 ] && ok || bad "lock: downloaded while another install runs"
exec 8>&-

# 8. a published test release: auto and install both take its own add-on
for mode in auto install; do
	mkroot test-fibre-2
	: > "$R/online"
	addon $mode && ok || bad "test release, $mode: exit $?"
	installed && ok || bad "test release, $mode: not installed"
	grep -q '/releases/download/test-fibre-2/voice-addon.tar$' "$R/curl.calls" && ok || bad "test release, $mode: url $(cat "$R/curl.calls")"
	[ "$(state)" = done ] && ok || bad "test release, $mode: state $(state)"
done

# 9. a test release without an add-on: a clear error, nothing installed
mkroot test-fibre-2
echo "$(printf '%064d' 0)  install.sh" > "$R/srv/SHA256SUMS"
addon install && bad "no add-on: exit 0" || ok
grep -q 'release test-fibre-2 has no voice add-on' "$R/var/run/g2425g-voice/addon.json" && ok || bad "no add-on: $(cat "$R/var/run/g2425g-voice/addon.json")"
[ ! -e "$R/apk.calls" ] && ok || bad "no add-on: apk ran"

# 10. install refuses builds that are not published, without a download
# (names that only start like a release's too)
for rel in dev-0123abc dev-test-1 test test- testing-1 vtest; do
	mkroot "$rel"
	addon install && bad "$rel: exit 0" || ok
	grep -q "release $rel is a development build" "$R/var/run/g2425g-voice/addon.json" && ok || bad "$rel: $(cat "$R/var/run/g2425g-voice/addon.json")"
	[ "$(lines "$R/curl.calls")" = 0 ] && ok || bad "$rel: downloaded"
done

echo "voice add-on: $pass passed, $fail failed"
[ "$fail" = 0 ]
