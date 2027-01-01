#!/bin/sh
# Host tests for g2425g-passthrough (host ucode of the OpenWrt tree,
# openwrt/staging_dir/hostpkg, or UCODE_HOST), all without a router:
#   test-passthrough.uc   the module: state, commands, UCI staging and undo
#   test-netifd.sh        the protocol handler and pppd's script, with stubs
#   bench.sh              the real command in network namespaces (skipped
#                         where unprivileged ones are not allowed)
#   pd*.sh                the IPv6 prefix server's
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
U=${UCODE_HOST:-$root/openwrt/staging_dir/hostpkg}
files=$here/../files
if grep -nE '\[[^]]*\\[sdwSDW]' "$files"/*.uc; then
	echo "ucode regex: use explicit classes ([ \\t\\r\\n], [0-9]) inside [...]" >&2
	exit 1
fi
if grep -noE '\{[0-9]*,?[0-9]+\}' "$files"/*.uc |
	awk -F'[{,}]' '{ for (i = 2; i <= NF; i++) if ($i + 0 > 255) { print; bad = 1 } } END { exit !bad }'; then
	echo "regex repetition count above 255 (musl RE_DUP_MAX)" >&2
	exit 1
fi
sh "$here/test-netifd.sh"
[ -x "$U/bin/ucode" ] || { echo "g2425g-passthrough: SKIPPED (no host ucode in $U)"; exit 0; }
mods=$(mktemp -d)
trap 'rm -rf "$mods"' EXIT
mkdir "$mods/g2425g"
ln -s "$root/packages/g2425g-voice/files/voice.uc" "$mods/g2425g/voice.uc"
ln -s "$root/packages/g2425g-cwmp/files/cwmp.uc" "$mods/g2425g/cwmp.uc"
ln -s "$files/passthrough.uc" "$mods/g2425g/passthrough.uc"
ln -s "$here/stubs/uci.uc" "$here/stubs/ubus.uc" "$mods/"
export LD_LIBRARY_PATH="$U/lib"
ucode() { "$U/bin/ucode" -L "$U/lib/ucode" -L "$mods" "$@"; }
PT_TEST_UCI=$here/fixture-uci.json ucode "$here/test-passthrough.uc"
UCODE="$U/bin/ucode" MODS="$mods" HOSTLIB="$U/lib" sh "$here/bench.sh"
UCODE_HOST=$U sh "$here/pd.sh"
