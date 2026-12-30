#!/bin/sh
# Host tests of the prefix server (pt-pd.uc): packet bytes, then the real
# odhcp6c in network namespaces. PD_TESTS=unit or e2e runs one of them.
here=$(cd "$(dirname "$0")" && pwd)
U=${UCODE_HOST:-$here/../../../openwrt/staging_dir/hostpkg}
PD=$here/../files/pt-pd.uc
rc=0
# struct is not in the image; \s, \d, \w do not work inside [...]
grep -nE "from 'struct'|require\('struct'\)|\[[^]]*\\\\[sdwSDW]" "$PD" && { echo "pt-pd.uc: not for this image's ucode"; rc=1; }
if [ "${PD_TESTS:-unit}" = unit ]; then
	tmp=$(mktemp -d)
	LD_LIBRARY_PATH="$U/lib" "$U/bin/ucode" -L "$U/lib/ucode" "$here/pd-unit.uc" "$U/bin/ucode -L $U/lib/ucode" "$PD" "$tmp" || rc=1
	rm -rf "$tmp"
fi
[ "${PD_TESTS:-e2e}" != e2e ] || sh "$here/pd-e2e.sh" "$U" "$PD" || rc=1
exit $rc
