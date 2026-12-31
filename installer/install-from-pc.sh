#!/bin/sh
# install-from-pc.sh - install OpenWrt on a Nokia G-2425G whose stock
# firmware has no internet, with the help of a Linux or macOS PC on its LAN.
#
#   curl -fsSL https://github.com/dtechterminal/g2425g-openwrt/releases/latest/download/install-from-pc.sh | sh   (latest release)
#   sh install-from-pc.sh [--bundle DIR] [--box ADDR] [--ip ADDR] [--port N]
#                         [--ssh USER | --no-ssh] [--serve-only]
#
#   --bundle DIR   use release files already in DIR instead of downloading
#   --box ADDR     the stock box's address (default: found by itself among
#                  this PC's gateways, 192.168.1.254, 192.168.1.1, ...)
#   --ip ADDR      this PC's address on the box's LAN (default: the address
#                  this PC uses to reach the box)
#   --port N       port to serve on (default: a free one the OS picks)
#   --ssh USER     run the installer on the box over SSH as USER (a stock
#                  account with a root shell); --no-ssh: never ask
#   --serve-only   no questions: serve until stopped (Ctrl-C)
#
# It downloads the release files with normal TLS checks, verifies them
# against the SHA-256 values pinned below, serves them over plain HTTP on
# the LAN for a few minutes and prints the one line to paste into the stock
# firmware's root shell. That line checks install.sh against its pinned
# SHA-256, and install.sh checks every other file the same way, so plain
# HTTP on the LAN is fine.

set -u

# ---- pinned by ci/build.sh when a release is made ----------------------
RELEASE='@RELEASE@'
BASE_URL='@BASE_URL@'
FACTORY='@FACTORY@'
PIN_install='@SHA256_install@'
PIN_slotcompose='@SHA256_slotcompose@'
PIN_slotwrite='@SHA256_slotwrite@'
PIN_bootflag='@SHA256_bootflag@'
PIN_factory='@SHA256_factory@'
FACTORY_415M='@FACTORY_415M@'
PIN_factory_415m='@SHA256_factory_415m@'
# ------------------------------------------------------------------------

BOX=${G2425G_BOX:-}
BUNDLE='' IP='' PORT=0 SSHUSER='' NOSSH=0 SERVEONLY=0

say()  { printf '%s\n' "$*"; }
die()  { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
	case "$1" in
	--bundle) BUNDLE=$2; shift ;;
	--box) BOX=$2; shift ;;
	--ip) IP=$2; shift ;;
	--port) PORT=$2; shift ;;
	--ssh) SSHUSER=$2; shift ;;
	--no-ssh) NOSSH=1 ;;
	--serve-only) SERVEONLY=1; NOSSH=1 ;;
	--base-url) BASE_URL=$2; shift ;;	# for testing a release copy
	-h|--help) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
	*) die "unknown option $1 (see --help)" ;;
	esac
	shift
done

case "$RELEASE$FACTORY$PIN_install$PIN_slotcompose$PIN_slotwrite$PIN_bootflag$PIN_factory$FACTORY_415M$PIN_factory_415m" in
*@*) die "this is the unreleased template. Download install-from-pc.sh from a release (see README)." ;;
esac

# /dev/tty, so that questions work under "curl ... | sh"
tty_ok() { [ "$SERVEONLY" = 0 ] && (exec </dev/tty) 2>/dev/null; }
ask_tty() { printf '%s' "$1" >/dev/tty; read -r REPLY </dev/tty || REPLY=; }

if command -v sha256sum >/dev/null 2>&1; then
	sha() { sha256sum "$1" | cut -d' ' -f1; }
elif command -v shasum >/dev/null 2>&1; then
	sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
else
	die "need sha256sum or shasum."
fi
PY=
for p in python3 python; do
	if command -v "$p" >/dev/null 2>&1 && "$p" -c 'import sys; assert sys.version_info >= (3, 7)' 2>/dev/null; then
		PY=$p
		break
	fi
done
[ -n "$PY" ] || die "need Python 3.7 or newer for the small web server (python3 -m http.server)."

say "OpenWrt for the Nokia G-2425G, release $RELEASE: offline install helper"

# ---- release files -------------------------------------------------------
DIR=$(mktemp -d "${TMPDIR:-/tmp}/g2425g-$RELEASE.XXXXXX") || die "mktemp failed"
SRV_PID=
cleanup() {
	[ -n "$SRV_PID" ] && kill "$SRV_PID" 2>/dev/null
	rm -rf "$DIR"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# both images: install.sh on the box picks the one for its flash layout
for f in install.sh slotcompose slotwrite bootflag "$FACTORY" "$FACTORY_415M"; do
	case "$f" in
	install.sh) pin=$PIN_install ;;
	slotcompose) pin=$PIN_slotcompose ;;
	slotwrite) pin=$PIN_slotwrite ;;
	bootflag) pin=$PIN_bootflag ;;
	"$FACTORY_415M") pin=$PIN_factory_415m ;;
	*) pin=$PIN_factory ;;
	esac
	if [ -n "$BUNDLE" ]; then
		cp "$BUNDLE/$f" "$DIR/$f" || die "$BUNDLE/$f missing."
	else
		say "downloading $f"
		curl -fsSL --retry 3 -o "$DIR/$f" "${BASE_URL%/}/$f" || die "download of ${BASE_URL%/}/$f failed."
	fi
	got=$(sha "$DIR/$f")
	[ "$got" = "$pin" ] || die "$f: SHA-256 mismatch (got $got, expected $pin)."
	say "$f: SHA-256 OK"
done

# ---- find the box ----------------------------------------------------------
# Stock's LAN address depends on its settings (192.168.1.254 by default,
# 192.168.1.1 on Airtel's and other operator builds). Try this PC's gateways
# and the usual addresses, and pick the one that looks most like a Nokia ONT
# (the same scoring as install-from-pc.ps1). The address is only needed to
# find this PC's own address and for SSH, so --ip with --serve-only (or
# --no-ssh) skips the search.
probe_box() {	# $1: address -> prints 0 no box, 1 SSH/telnet, 2-3 looks like a Nokia ONT
	"$PY" -I -c '
import re, socket, sys, urllib.error, urllib.request
ip, score = sys.argv[1], 0
nokia = re.compile(r"(?i)AONT|Nokia|G-?2425|ALCL")
try:
    with socket.create_connection((ip, 23), 1.5) as s:
        score, txt = 1, b""
        s.settimeout(3)
        try:
            while len(txt) < 2048 and not re.search(rb"(?i)login|password", txt):
                b = s.recv(2048)
                if not b:
                    break
                txt += b
        except OSError:
            pass
        if nokia.search(txt.decode("latin-1")):
            score = 3
except OSError:
    pass
if score == 0:
    try:
        socket.create_connection((ip, 22), 1.5).close()
        score = 1
    except OSError:
        pass
if score < 3:
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *a):
            return None
    page = ""
    try:
        r = urllib.request.build_opener(NoRedirect).open("http://%s/" % ip, timeout=4)
        page = r.read(65536).decode("latin-1") + " " + (r.headers.get("Location") or "")
    except urllib.error.HTTPError as e:
        page = e.headers.get("Location") or ""
    except Exception:
        pass
    if nokia.search(page):
        score = max(score, 2)
print(score)
' "$1" 2>/dev/null || echo 0
}
gateways() {
	if command -v ip >/dev/null 2>&1; then
		ip -4 route show default 2>/dev/null | sed -n 's/.* via \([0-9.]*\).*/\1/p'
	elif command -v route >/dev/null 2>&1; then
		route -n get default 2>/dev/null | sed -n 's/^ *gateway: *\([0-9.]*\).*/\1/p'
	fi
}
if [ -z "$BOX" ] && { [ -z "$IP" ] || [ "$NOSSH" = 0 ]; }; then
	say "Looking for the box..."
	best=0 tried=' '
	for c in $(gateways) 192.168.1.254 192.168.1.1 192.168.18.1 192.168.0.1; do
		case "$tried" in *" $c "*) continue ;; esac
		tried="$tried$c "
		sc=$(probe_box "$c")
		case "$sc" in [0-3]) ;; *) sc=0 ;; esac
		if [ "$sc" -gt "$best" ]; then best=$sc; BOX=$c; fi
		[ "$best" -ge 3 ] && break
	done
	if [ "$best" -ge 1 ]; then
		say "the box is at $BOX"
	else
		BOX=
		if tty_ok; then
			ask_tty "Could not find the box by itself. Its IP address (its web page address, e.g. 192.168.1.1): "
			BOX=$REPLY
		fi
		[ -n "$BOX" ] || die "could not find the box. Pass --box ADDR (its web page address, e.g. 192.168.1.1)."
	fi
fi
case "$BOX" in
'') BOX=192.168.1.254 ;;	# --ip and no SSH: only used in messages
*[!0-9.]*|*..*|.*|*.) die "--box: not an IPv4 address: $BOX" ;;
esac

# ---- this PC's address on the box's LAN ----------------------------------
if [ -z "$IP" ]; then
	if command -v ip >/dev/null 2>&1; then
		IP=$(ip -4 route get "$BOX" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)
	elif command -v route >/dev/null 2>&1 && command -v ipconfig >/dev/null 2>&1; then
		ifc=$(route -n get "$BOX" 2>/dev/null | sed -n 's/^ *interface: *//p' | head -n 1)
		[ -n "$ifc" ] && IP=$(ipconfig getifaddr "$ifc" 2>/dev/null)
	fi
fi
[ -n "$IP" ] || die "could not find this PC's address towards $BOX. Pass --ip ADDR (the PC's address on the box's LAN)."
case "$IP" in
192.168.1.*) ;;
*) say "Note: $IP is not in 192.168.1.0/24. The box must be able to reach it." ;;
esac

# ---- serve -----------------------------------------------------------------
PORTFILE=$DIR/.port
"$PY" - "$IP" "$PORT" "$DIR" "$PORTFILE" <<'PYEOF' &
import functools, http.server, os, socketserver, sys
ip, port, d, pf = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]

class H(http.server.SimpleHTTPRequestHandler):
    def list_directory(self, path):
        self.send_error(404)
        return None
    def log_message(self, fmt, *a):
        sys.stderr.write("  box %s: %s\n" % (self.client_address[0], fmt % a))

class S(http.server.ThreadingHTTPServer):
    # HTTPServer looks up this PC's name here, which takes too long when the
    # box is the DNS server and has no internet
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]

s = S((ip, port), functools.partial(H, directory=d))
tmp = pf + ".tmp"
with open(tmp, "w") as f:
    f.write(str(s.server_address[1]))
os.rename(tmp, pf)
s.serve_forever()
PYEOF
SRV_PID=$!
i=0
while [ ! -s "$PORTFILE" ] && [ $i -lt 50 ]; do
	kill -0 "$SRV_PID" 2>/dev/null || die "the web server did not start on $IP (port $PORT)."
	sleep 0.1 2>/dev/null || sleep 1
	i=$((i + 1))
done
[ -s "$PORTFILE" ] || die "the web server did not start."
PORT=$(cat "$PORTFILE")
URL="http://$IP:$PORT"

LINE="curl -fsSo /tmp/i.sh $URL/install.sh && echo \"$PIN_install  /tmp/i.sh\" > /tmp/i.sum && sha256sum -c /tmp/i.sum && sh /tmp/i.sh --base-url $URL"
# The same for SSH from here, with an exit status that says how it ended (as
# in install-from-pc.ps1). 76: the box did not get install.sh from this PC.
# 77: install.sh stopped with an error.
AUTO="if ${LINE% && sh /tmp/i.sh*}; then sh /tmp/i.sh --base-url $URL && exit 0; exit 77; fi; exit 76"
WLINE="wget -qO /tmp/i.sh $URL/install.sh && echo \"$PIN_install  /tmp/i.sh\" > /tmp/i.sum && sha256sum -c /tmp/i.sum && sh /tmp/i.sh --base-url $URL"

say ""
say "Serving the release on $URL"
say ""
say "Paste this into the stock firmware's root shell:"
say ""
say "$LINE"
say ""
say "(no curl on the box? use: $WLINE)"
say ""
say "If the box cannot connect, allow incoming TCP port $PORT in this PC's firewall."

# ---- optionally run it over SSH ------------------------------------------
LEGACY="-o KexAlgorithms=+diffie-hellman-group1-sha1 -o HostKeyAlgorithms=+ssh-rsa -o PubkeyAcceptedAlgorithms=+ssh-rsa"
if [ "$NOSSH" = 0 ] && [ -z "$SSHUSER" ] && tty_ok && command -v ssh >/dev/null 2>&1; then
	say ""
	ask_tty "Run it on the box over SSH now? Stock SSH user with a root shell (empty: skip): "
	SSHUSER=$REPLY
fi
if [ "$NOSSH" = 0 ] && [ -n "$SSHUSER" ]; then
	if ! ssh -Q kex 2>/dev/null | grep -qx 'diffie-hellman-group1-sha1'; then
		say "Your OpenSSH cannot speak diffie-hellman-group1-sha1, which the stock"
		say "firmware's SSH server needs. Log in some other way and paste the line above."
	else
		say "Connecting to $SSHUSER@$BOX (old algorithms the stock firmware needs)..."
		# stdin must not be this script (curl ... | sh): use the terminal
		if tty_ok; then IN=/dev/tty; else IN=/dev/null; fi
		# shellcheck disable=SC2086
		ssh -tt $LEGACY "$SSHUSER@$BOX" "$AUTO" <"$IN"
		rc=$?
		case "$rc" in
		0) say "The installer on the box finished." ;;
		76) die "the box could not get the installer from this PC ($URL). Nothing was changed on the box. Allow incoming TCP connections in this PC's firewall, then run this again." ;;
		77) die "the installer on the box stopped, so OpenWrt was not installed. The reason is above, in the line that starts with ERROR." ;;
		*)
			say "SSH did not work (exit $rc). Paste the line above into the stock shell"
			say "instead; this PC keeps serving."
			;;
		esac
	fi
fi

say ""
if tty_ok; then
	ask_tty "Keep this running until the box has downloaded everything, then press Enter to stop serving. "
else
	say "Serving until stopped (Ctrl-C)."
	wait "$SRV_PID"
fi
