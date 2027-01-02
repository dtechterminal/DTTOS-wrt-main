#!/bin/sh
# Host tests for g2425g-voice. Needs the OpenWrt tree's host ucode
# (openwrt/staging_dir/hostpkg). UPDATE=1 rewrites tests/expected/.
. "$(dirname "$0")/../../../tools/test/apart.sh"
set -e
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
U=${UCODE_HOST:-$root/openwrt/staging_dir/hostpkg}
mods=$(mktemp -d)
trap 'rm -rf "$mods"' EXIT
# ucode regex has no \s, \d or \w inside [...]: "[^\s]" means "not s"
# (an https URL check once rejected every URL with an "s" in it)
if grep -nE '\[[^]]*\\[sdwSDW]' "$here"/../files/*.uc; then
	echo "ucode regex: use explicit classes ([ \\t\\r\\n], [0-9]) inside [...]" >&2
	exit 1
fi
# Syntax-only compile of the shipped scripts (the rpcd plugin and the
# generator have no host test of their own): a construct ucode does not
# have fails here instead of on the box. Target-only modules stay dynamic.
dyn=dynlink=uci,dynlink=ubus,dynlink=g2425g.voice,dynlink=cortex.ims
for f in cortex-voice.uc voice-generate.uc phone-state.uc; do
	if ! out=$(LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -c"$dyn" -L "$U/lib/ucode" \
			-o "$mods/out.uc" "$here/../files/$f" 2>&1) || \
	   printf '%s' "$out" | grep -q 'Syntax error'; then
		printf '%s\n' "$out" >&2
		echo "compile failed: $f" >&2
		exit 1
	fi
done
rm -f "$mods/out.uc"
mkdir -p "$mods/g2425g"
ln -s "$here/../files/voice.uc" "$mods/g2425g/voice.uc"
# a job the init script leaves running in the background must not keep
# procd's lock of the service (fd 1000, procd.sh procd_lock): it blocks
# every later g2425g-voice call and procd's queue of config reloads
if grep -nE '[^&]&[ \t]*$' "$here/../files/g2425g-voice.init" | grep -v '1000>&-'; then
	echo "g2425g-voice.init: close fd 1000 (1000>&-) on every background job" >&2
	exit 1
fi
# the web UI shows set_state's text as it is: no file of this repo in it
if grep -nE 'set_state .*notes/' "$here/../files/g2425g-voice.init" "$here/../files/g2425g-voice.run"; then
	echo "set_state: the text is for the person at the web UI, not a path in this repo" >&2
	exit 1
fi
# the shell scripts' copy of the paths (files/voice-paths.sh) has the
# g2425g.voice values; sh -n on every shipped script
for f in voice-paths.sh g2425g-voice.init g2425g-voice.run calllog.sh voice-addon.sh; do
	sh -n "$here/../files/$f" || { echo "sh -n failed: $f" >&2; exit 1; }
done
shvals=$(sh -c '. "$1"; for n in STATE_DIR STATE_FILE RENDER_FILE ADDON_STATE ADDON_LOCK CALLS_SEEN ETC_DIR ASTERISK_BIN ASTERISK_CTL \
	MODULE_DIR FXS_DEVICE DXS_FW_DIR DXS_FW_LIST DXS_FW_FALLBACK CALL_LOG CALL_LOG_KEEP CALL_LOG_MAX CALL_TRACE CALL_TRACE_MAX \
	CALL_TRACE_METHODS COUNTRY_UCI CA_BUNDLE; do eval "printf \"%s=%s\\n\" \$n \"\$$n\""; done' _ "$here/../files/voice-paths.sh")
ucvals=$(printf '%s\n' "$shvals" | LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$mods" -e '
	import * as v from "g2425g.voice";
	for (let l in split(trim(require("fs").stdin.read("all")), "\n")) {
		let n = split(l, "=")[0], x = v[n];
		printf("%s=%s\n", n, type(x) == "array" ? join(" ", x) : x);
	}')
if [ "$shvals" != "$ucvals" ]; then
	echo "voice-paths.sh differs from g2425g.voice:" >&2
	printf '%s\n' "$shvals" > "$mods/sh"
	printf '%s\n' "$ucvals" > "$mods/uc"
	diff "$mods/sh" "$mods/uc" >&2
	exit 1
fi
echo "voice-paths.sh: $(printf '%s\n' "$shvals" | wc -l) values match g2425g.voice"
# the add-on put back after a firmware update (voice-addon.sh auto)
sh "$here/test-addon.sh"
# the IMS handoff tests use the real fragment builder of g2425g-ims
mkdir -p "$mods/cortex"
ln -s "$root/packages/g2425g-ims/files/ims.uc" "$mods/cortex/ims.uc"
LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" -L "$mods" \
	"$here/test-voice.uc" "$here" ${UPDATE:+update}
# the cortex.voice plugin's status against stub uci/ubus/fs and a fake root
st=$(mktemp -d)
mkdir -p "$st/root"
VOICE_TEST_ROOT="$st/root" VOICE_TEST_HOSTLIB="$U/lib/ucode" LD_LIBRARY_PATH="$U/lib" \
	"$U/bin/ucode" -L "$here/stubs" -L "$U/lib/ucode" -L "$mods" \
	"$here/test-status.uc" "$here/../files/cortex-voice.uc" "$st/root" || { rm -rf "$st"; exit 1; }
rm -rf "$st"
# the panel LEDs' helper: shell assignments from the same rules
st=$(mktemp -d)
out=$(VOICE_TEST_ROOT="$st" VOICE_TEST_HOSTLIB="$U/lib/ucode" LD_LIBRARY_PATH="$U/lib" \
	"$U/bin/ucode" -L "$here/stubs" -L "$U/lib/ucode" -L "$mods" \
	"$here/test-phone-state.uc" "$here/../files/phone-state.uc" 2>&1) || true
rm -rf "$st"
want=$(printf 'registered=1\nhook=off\nline=dialing')
if [ "$out" != "$want" ]; then
	printf 'phone-state: got\n%s\nwant\n%s\n' "$out" "$want" >&2
	exit 1
fi
echo "phone-state: ok"
