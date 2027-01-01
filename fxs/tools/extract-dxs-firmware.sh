#!/bin/sh
# Extract the MaxLinear DXS (PEF32001) PRAM firmware and the IBB12 BBD
# coefficient file from a Nokia G-2425G-A stock image, on the build host.
#
# The blobs are MaxLinear binaries. Do not commit them or ship them in a
# public image. Take them from the owner's own unit at build or install time.
#
# Usage: extract-dxs-firmware.sh <stock-image> <out-dir>
#   <stock-image>  any file that contains the stock squashfs: a read-only
#                  dump of mtd "linux" (slot A, HDR2 image), or the squashfs
#                  slice itself (backups/mtd-*/mtd3_rootfs.bin).
#   <out-dir>      receives airoha-voice/DXS_FW.bin and
#                  airoha-voice/DXS_BBD_IBB12.bin (the names that
#                  the device tree, openwrt-patches/0009, expects).
#
# Needs: unsquashfs with LZMA (squashfs compression id 2), python3, sha256sum.
set -eu

IMG=${1:?stock image}
OUT=${2:?output dir}

# Expected hashes: stock G-2425G-A rootfs, /lib/modules/lantiq (2023-08-11 build).
# DXS_FW.bin is byte-identical to the Nokia G-240G-E copy in airoha_voip.
FW_SHA=708f929decc967544c03295dbc7601ec6eda24c7197166d1d757afcabf3dd882
BBD_SHA=6d4573c8aaf20c4e1e912ed638d8952ba21c7808fc3653ccf52ce652193a2be2

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Find the first squashfs v4 superblock and carve exactly bytes_used bytes.
python3 -I - "$IMG" "$TMP/rootfs.sqsh" <<'EOF'
import struct, sys
src, dst = sys.argv[1], sys.argv[2]
data = open(src, 'rb').read()
off = data.find(b'hsqs')
while off >= 0:
    major, minor = struct.unpack_from('<HH', data, off + 28)
    comp = struct.unpack_from('<H', data, off + 20)[0]
    used = struct.unpack_from('<Q', data, off + 40)[0]
    if (major, minor) == (4, 0) and 0 < used <= len(data) - off:
        print(f'squashfs at {off:#x}, {used:#x} bytes, compression id {comp}')
        open(dst, 'wb').write(data[off:off + used])
        sys.exit(0)
    off = data.find(b'hsqs', off + 1)
sys.exit('no squashfs v4 superblock found')
EOF

unsquashfs -q -n -d "$TMP/root" "$TMP/rootfs.sqsh" \
	lib/modules/lantiq/DXS_FW.bin lib/modules/lantiq/DXS_BBD_IBB12.bin

check() {
	got=$(sha256sum "$1" | cut -d' ' -f1)
	[ "$got" = "$2" ] || { echo "hash mismatch for $1: $got" >&2; exit 1; }
}
check "$TMP/root/lib/modules/lantiq/DXS_FW.bin" "$FW_SHA"
check "$TMP/root/lib/modules/lantiq/DXS_BBD_IBB12.bin" "$BBD_SHA"

mkdir -p "$OUT/airoha-voice"
cp "$TMP/root/lib/modules/lantiq/DXS_FW.bin" "$OUT/airoha-voice/DXS_FW.bin"
cp "$TMP/root/lib/modules/lantiq/DXS_BBD_IBB12.bin" "$OUT/airoha-voice/DXS_BBD_IBB12.bin"
echo "wrote $OUT/airoha-voice/{DXS_FW.bin,DXS_BBD_IBB12.bin}"
