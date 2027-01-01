#!/bin/sh
# Host tests for g2425g-ims pure logic. Needs the OpenWrt tree's host ucode
# (openwrt/staging_dir/hostpkg). No network, no box, FAKE identity only.
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
U=${UCODE_HOST:-$root/openwrt/staging_dir/hostpkg}
mods=$(mktemp -d)
trap 'rm -rf "$mods"' EXIT
# ucode regex has no \s/\d/\w inside [...]; guard against it like g2425g-voice.
if grep -nE '\[[^]]*\\[sdwSDW]' "$here"/../files/*.uc; then
	echo "ucode regex: use explicit classes inside [...]" >&2
	exit 1
fi
# Syntax-only compile of every shipped ucode file, so a construct ucode does not
# have (e.g. `new RegExp`) fails here instead of on the box. Target-only modules
# (uci, ubus, digest) and the package's own modules are left to runtime linking.
dyn=dynlink=uci,dynlink=ubus,dynlink=digest,dynlink=cortex.ims,dynlink=g2425g.voice
for f in ims-provision.uc ims-detect.uc ims-identity.uc rpcd-cortex-ims.uc; do
	if ! out=$(LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -c"$dyn" -L "$U/lib/ucode" \
			-o "$mods/out.uc" "$here/../files/$f" 2>&1) || \
	   printf '%s' "$out" | grep -q 'Syntax error'; then
		printf '%s\n' "$out" >&2
		echo "compile failed: $f" >&2
		exit 1
	fi
done
if ! out=$(LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -cmodule,dynlink=g2425g.voice \
		-o "$mods/out.uc" "$here/../files/ims.uc" 2>&1) || \
   printf '%s' "$out" | grep -q 'Syntax error'; then
	printf '%s\n' "$out" >&2
	echo "compile failed: ims.uc (module)" >&2
	exit 1
fi
rm -f "$mods/out.uc"

mkdir -p "$mods/cortex" "$mods/g2425g"
ln -s "$here/../files/ims.uc" "$mods/cortex/ims.uc"
# what voice and IMS share: g2425g-voice's g2425g.voice
ln -s "$root/packages/g2425g-voice/files/voice.uc" "$mods/g2425g/voice.uc"
LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$mods" \
	"$here/test-ims.uc" "$here"

# The identity helper must use the same (tested) token derivation as ims.uc:
# run it with stub uci/digest modules and the FAKE serial 'test'.
tok=$(LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$mods" \
	-L "$here/stubs" "$here/../files/ims-identity.uc" --reveal | sed -n 's/^DEVICE_TOKEN=//p')
if [ "$tok" != '<urn:uuid:098F6BCD-4621-D373-CADE-4E832627B4F6>' ]; then
	echo "NOT OK  identity helper token differs from ims.device_token ($tok)" >&2
	exit 1
fi
echo "identity helper token matches ims.device_token"

run_uc() {
	LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$mods" "$@"
}

# The init script's shell copy of cortex.ims's values (its RUN_DIR= ..
# IMS_INTERVAL_DEFAULT= block) must hold them.
vars=$(sed -n '/^RUN_DIR=/,/^IMS_INTERVAL_DEFAULT=/p' "$here/../files/g2425g-ims.init")
printf '%s\n' "$vars" >"$mods/vars.sh"
# shellcheck disable=SC2016
sh_vals=$(sh -c '. "$1"; for n in RUN_DIR SIP_ENV LAST_ERROR PROVISION_ERR IMS_MODE_OFF IMS_MODE_DEFAULT IMS_WAN_DEFAULT IMS_INTERVAL_DEFAULT; do
	eval "printf \"%s=%s\\n\" $n \"\$$n\""; done' _ "$mods/vars.sh")
uc_vals=$(run_uc -e "import * as i from 'cortex.ims';
for (let n, v in { RUN_DIR: i.RUN.dir, SIP_ENV: i.RUN.env, LAST_ERROR: i.RUN.error, PROVISION_ERR: i.RUN.err,
	IMS_MODE_OFF: i.MODE_OFF, IMS_MODE_DEFAULT: i.DEFAULT_MODE, IMS_WAN_DEFAULT: i.MAIN_DEFAULTS.wan_interface,
	IMS_INTERVAL_DEFAULT: i.DEFAULT_INTERVAL }) printf('%s=%s\n', n, v);")
if [ "$sh_vals" != "$uc_vals" ]; then
	echo "NOT OK  g2425g-ims.init values differ from cortex.ims:" >&2
	printf '%s\n' "$sh_vals" >"$mods/sh"
	printf '%s\n' "$uc_vals" >"$mods/uc"
	diff "$mods/sh" "$mods/uc" >&2
	exit 1
fi
echo "g2425g-ims.init: $(printf '%s\n' "$sh_vals" | wc -l) values match cortex.ims"

# The init script asks cortex.ims for the re-provision period (one rule for
# the supervisor loop and the 'stale' threshold), and falls back to the
# default only when ucode cannot answer. Stub uci, ucode -> the host ucode.
init_fn=$(sed -n '/^ims_interval() {/,/^}/p' "$here/../files/g2425g-ims.init")
[ -n "$init_fn" ] || { echo "NOT OK  ims_interval missing from g2425g-ims.init" >&2; exit 1; }
for v in '' 0 1 299 300 301 600 0600 -600 1e4 3600 7200 86400 86401 99999 999999 abc '6 00' 12x; do
	# shellcheck disable=SC2016
	sh_v=$(V=$v U=$U mods=$mods sh -c '. "$1"
uci() { printf "%s\n" "$V"; }
ucode() { LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$mods" "$@"; }
'"$init_fn"'
ims_interval' sh "$mods/vars.sh" 2>&1)
	uc_v=$(run_uc -e "import { reprovision_interval } from 'cortex.ims'; print(reprovision_interval(ARGV[0]))" -- "$v" 2>&1)
	if [ "$sh_v" != "$uc_v" ]; then
		echo "NOT OK  interval '$v': init=$sh_v cortex.ims=$uc_v" >&2
		exit 1
	fi
done
# shellcheck disable=SC2016
fb=$(sh -c '. "$1"
uci() { echo 600; }
ucode() { return 1; }
'"$init_fn"'
ims_interval' sh "$mods/vars.sh")
[ "$fb" = "$(run_uc -e "import { DEFAULT_INTERVAL } from 'cortex.ims'; print(DEFAULT_INTERVAL)")" ] ||
	{ echo "NOT OK  init interval without ucode: $fb" >&2; exit 1; }
echo "init interval comes from cortex.ims reprovision_interval (default without ucode)"

# The rpcd plugin, the detector and the provisioner run on the host against
# stub uci/ubus (no box, no network): cortex.ims settings, names and status.
st() {
	LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$mods" -L "$here/stubs" "$@"
}
status() {
	IMS_MODE=$1 st -e "let m = loadfile(ARGV[0], { raw_mode: true })(); printf('%J', m['cortex.ims'].status.call());" \
		-- "$here/../files/rpcd-cortex-ims.uc"
}
s_unset=$(status '')
s_manual=$(status manual)
case $s_unset in *'"mode": "off", "profile": "standard", "is_jio": false,'*'"provisioning": "idle", "registration": "unregistered", "codec": "G.711"'*) ;;
*) echo "NOT OK  cortex.ims status, mode unset: $s_unset" >&2; exit 1 ;; esac
case $s_manual in *'"mode": "manual",'*'"isp": "standard/other",'*'"provisioning": "waiting", "registration": "unknown"'*) ;;
*) echo "NOT OK  cortex.ims status, manual: $s_manual" >&2; exit 1 ;; esac
d=$(IMS_MODE=auto st "$here/../files/ims-detect.uc")
[ "$d" = '{ "mode": "auto", "profile": "standard", "asn_masked": "(not detected)", "is_jio": false, "detection": "none" }' ] ||
	{ echo "NOT OK  detect, auto without an ASN source: $d" >&2; exit 1; }
p=$(IMS_MODE= st "$here/../files/ims-provision.uc" 2>&1) && [ "$p" = 'g2425g-ims: mode=off, not provisioning' ] ||
	{ echo "NOT OK  provision with mode unset: $p" >&2; exit 1; }
echo "rpcd cortex.ims status, detect and provision (mode off) run with stub uci/ubus"
