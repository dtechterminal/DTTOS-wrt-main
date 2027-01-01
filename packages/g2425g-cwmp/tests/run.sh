#!/bin/sh
# Host tests for g2425g-cwmp (policy matrix and data model). Needs the
# OpenWrt tree's host ucode (openwrt/staging_dir/hostpkg).
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
U=${UCODE_HOST:-$root/openwrt/staging_dir/hostpkg}
# musl (the target) rejects regex repetition counts above RE_DUP_MAX
# (255); glibc on the host does not, so check the sources here
if grep -noE '\{[0-9]*,?[0-9]+\}' "$here"/../files/*.uc "$root"/packages/g2425g-voice/files/*.uc |
	awk -F'[{,}]' '{ for (i = 2; i <= NF; i++) if ($i + 0 > 255) { print; bad = 1 } } END { exit !bad }'; then
	echo "regex repetition count above 255 (musl RE_DUP_MAX)" >&2
	exit 1
fi
mods=$(mktemp -d)
trap 'rm -rf "$mods"' EXIT
# ucode regex has no \s, \d or \w inside [...]: "[^\s]" means "not s"
# (an https URL check once rejected every URL with an "s" in it)
if grep -nE '\[[^]]*\\[sdwSDW]' "$here"/../files/*.uc; then
	echo "ucode regex: use explicit classes ([ \\t\\r\\n], [0-9]) inside [...]" >&2
	exit 1
fi
mkdir -p "$mods/g2425g"
ln -s "$root/packages/g2425g-voice/files/voice.uc" "$mods/g2425g/voice.uc"
ln -s "$here/../files/cwmp.uc" "$mods/g2425g/cwmp.uc"
LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$mods" "$here/test-cwmp.uc"
# the data-model script end to end (provision mode), stub uci/ubus
cp "$here/stubs/uci.uc" "$here/stubs/ubus.uc" "$mods/"
G2425G_DM_LIBARGS="-L $U/lib/ucode -L $mods" LD_LIBRARY_PATH="$U/lib" \
	"$U/bin/ucode" -L "$U/lib/ucode" "$here/test-dm.uc" "$U/bin/ucode" "$U/lib" "$here/../files/cwmp-dm.uc" "$mods/root"
# init script: firewall include and status.json across start/reload/stop
sh "$here/test-init.sh"
# paths.sh and the shipped config against the ucode sources
shvals=$(sh -c '. "$1"; for n in STATE DHCP_ACS_URL FW_WAN FW_LAN OLT_IMAGE_DIR PRECONFIG_DIR MODES MODE_DEFAULT \
	CONNREQ_PORT ACS_URL_MAX; do eval "printf \"%s=%s\\n\" \$n \"\$$n\""; done' _ "$here/../files/cwmp-paths.sh")
# acs_url_ok on each line of fixtures/acs-urls.txt: 1 or 0 per line
acsok=$(sh -c '. "$1"; while IFS= read -r u; do if acs_url_ok "$u"; then echo 1; else echo 0; fi; done <"$2"' _ \
	"$here/../files/cwmp-paths.sh" "$here/fixtures/acs-urls.txt")
LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$mods" "$here/test-shared.uc" \
	"$shvals" "$here/../files/g2425g-cwmp.config" "$here/../files/g2425g-cwmp.init" \
	"$here/fixtures/acs-urls.txt" "$acsok"
# the renderer (easycwmp config, firewall rule) under a scratch root
G2425G_CWMP_TEST_ROOT="$mods/render" LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" "$here/test-render.uc" \
	"$U/bin/ucode" "-L $U/lib/ucode -L $mods" "$here/../files/cwmp-render.uc" "$mods/render"
