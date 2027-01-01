#!/bin/sh
# prep.sh OUT: everything run.py needs, in OUT (kept between runs; remove it
# after a change of the packages). See test.sh for the environment.
set -eu
here=$(cd "$(dirname "$0")" && pwd); TOP=$(cd "$here/../../.." && pwd); O=$1
mkdir -p "$O/x86/bin" "$O/x86/lib" "$O/x86/ucode" "$O/srv" "$O/keys"

# the PC's own build of each program, with the libraries it needs
cp "$BUSYBOX" "$O/x86/bin/busybox"; cp "$APK" "$O/x86/bin/apk.bin"; cp "$UCODE_HOST/bin/ucode" "$O/x86/bin/ucode.bin"
cp "$UCODE_HOST"/lib/ucode/*.so "$O/x86/ucode/"; cp "$here/stubs/uci.uc" "$O/x86/ucode/"
cc -O2 -o "$O/x86/bin/sigverify.bin" "$CORTEX_FEED/packages/cortex-sigverify/src/cortex-sigverify.c" -lcrypto
cc -O2 -w -shared -fPIC -U_FORTIFY_SOURCE -o "$O/x86/lib/cut.so" "$here/cut.c"
for f in "$O"/x86/bin/* "$O"/x86/ucode/*.so; do LD_LIBRARY_PATH=$UCODE_HOST/lib ldd "$f"; done | sed -n 's/.*=> \(\/[^ ]*\).*/\1/p' | sort -u | while read -r l; do cp -L "$l" "$O/x86/lib/"; done
cp -L /lib64/ld-linux-x86-64.so.2 "$O/x86/lib/"
L='/x86/lib/ld-linux-x86-64.so.2 --library-path /x86/lib'
printf '#!/bin/sh\nexec %s /x86/bin/apk.bin "$@"\n' "$L" > "$O/x86/bin/apk"
printf '#!/bin/sh\nexec %s /x86/bin/ucode.bin -L "/x86/ucode/*.so" -L "/x86/ucode/*.uc" -L "/usr/share/ucode/*.uc" "$@"\n' "$L" > "$O/x86/bin/ucode"
printf '#!/bin/sh\nexec %s /x86/bin/sigverify.bin "$@"\n' "$L" > "$O/x86/bin/cortex-sigverify"
cp "$here"/stubs/rc.common "$here"/stubs/ubus "$here"/stubs/curl "$O/x86/bin/"
chmod +x "$O"/x86/bin/*

# the router's image: its root file system with this tree's shared files and
# the updater of version A
rm -rf "$O/img"; cp -a "$ROOTFS" "$O/img"; I=$O/img
rm -rf "$I/rom" "$I/overlay" "$I/tmp" "$I/proc" "$I/dev" "$I/x86"
mkdir -p "$I/rom" "$I/overlay" "$I/tmp" "$I/proc" "$I/dev" "$I/x86" "$I/lib64" "$I/srv"
rm -f "$I/var"; ln -s tmp "$I/var"; : > "$I/etc/ld.so.preload"
mkdir -p "$I/lib/cortex" "$I/usr/share/cortex"
# the first start has turned this one off (uci-defaults of cortex-nas)
rm -f "$I"/etc/rc.d/[SK][0-9][0-9]ksmbd
cp "$TOP"/configs/files/lib/cortex/undo "$TOP"/configs/files/lib/cortex/base "$I/lib/cortex/"
cp "$TOP/configs/files/etc/init.d/cortex-recover" "$I/etc/init.d/"; ln -sf ../init.d/cortex-recover "$I/etc/rc.d/S11cortex-recover"
"$APK" --root "$I" --allow-untrusted --no-network --no-cache --no-scripts --repositories-file /dev/null add "$APK_A" >/dev/null 2>&1 ||
	{ echo "the updater A cannot be installed in the image"; exit 1; }
sed -i "s/^cortex-update><.*/cortex-update/" "$I/etc/apk/world"
rm -rf "$I/var"; ln -s tmp "$I/var"
mkdir -p "$I/etc/rc.d"; printf 'RELEASE=v2027.1.1\nFLAVOUR=release\n' > "$I/etc/g2425g-release"
echo 1.400.10 | tee "$I/lib/cortex/version" > "$I/usr/share/cortex/version"
tar -xOf "$BUNDLE" ./info.json | python3 -c 'import json,sys; print(*json.load(sys.stdin)["packages"], sep="\n")' > "$I/lib/cortex/packages"
cp "$O/x86/bin/cortex-sigverify" "$I/usr/bin/cortex-sigverify"
# a file of this router's own on top of the theme's
echo '<svg id="own"/>' > "$I/www/luci-static/cortex/logo.svg"; echo www/luci-static/cortex/logo.svg > "$I/lib/cortex/own-files"
sed -i 's/^RELEASE.*/&/' "$I/etc/g2425g-release"

# the release, signed with throwaway keys the image trusts
for a in ed25519:ED25519 ml-dsa-65:ML-DSA-65; do
	openssl genpkey -algorithm "${a#*:}" -out "$O/keys/${a%%:*}.key" 2>/dev/null
	openssl pkey -in "$O/keys/${a%%:*}.key" -pubout -out "$I/usr/share/cortex-update/keys/test-${a%%:*}.pem"
done
cp "$BUNDLE" "$O/srv/"
CHILD='{"dtechterminal/g2425g-openwrt": "v2027.1.1"}'; echo "$CHILD" > "$O/floors"
"$TOP/ci/cortex.sh" finish "$O/srv" "$(tar -xOf "$BUNDLE" ./info.json | sed -n 's/^ "version": "\(.*\)"$/\1/p')" "$O/floors" > /dev/null
touch "$O/done"
