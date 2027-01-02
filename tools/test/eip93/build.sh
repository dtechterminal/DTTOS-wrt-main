#!/bin/sh
# Build the EIP-93 test modules against the kernel in openwrt/build_dir.
#   tools/test/eip93/build.sh [bind tm ctr dir big speed xts tc]
# tc needs the kernel's crypto/tcrypt.[ch] with tc/tcrypt.patch applied;
# the script copies and patches them. The modules only load on a kernel
# built from the same tree (same vermagic and symbol CRCs).
set -e
W=$(cd "$(dirname "$0")" && pwd)
O=$(cd "$W/../../../openwrt" && pwd)
K=$(ls -d $O/build_dir/target-mipsel_24kc_musl/linux-econet_en7528/linux-6.* | head -1)
TC=$(ls -d $O/staging_dir/toolchain-mipsel_24kc_gcc-*_musl | head -1)
export PATH=$TC/bin:$PATH STAGING_DIR=$O/staging_dir
for d in ${@:-bind tm ctr dir big speed xts tc}; do
	if [ "$d" = tc ]; then
		cp $K/crypto/tcrypt.c $K/crypto/tcrypt.h $W/tc/
		patch -s $W/tc/tcrypt.c < $W/tc/tcrypt.patch
	fi
	[ "$d" != xts ] || cp $K/crypto/xts.c $W/xts/
	make -s -C $K M=$W/$d ARCH=mips CROSS_COMPILE=mipsel-openwrt-linux-musl- modules
done
