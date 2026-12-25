# OpenWrt patches for the Nokia G-2425G

The port's OpenWrt changes, exported from the local `nokia-g2425g` branch with
`git format-patch`. They apply on top of upstream openwrt/openwrt `main` at:

    b1a5dd519a2a62de7b2103972f7fe102ef279925  (2026-12-25 realtek: dsa: lag: update RTL93xx port members only after setup succeeds)

To rebuild the tree:

    git clone https://github.com/openwrt/openwrt.git openwrt
    cd openwrt
    git checkout -b nokia-g2425g b1a5dd519a2a62de7b2103972f7fe102ef279925
    git am ../openwrt-patches/*.patch
    ln -s ../configs/files files          # test overlay: early SSH, bootcount
    cp ../configs/feeds.conf feeds.conf   # feeds pinned to the tested revisions
    ./scripts/feeds update -a && ./scripts/feeds install -a
    install -C -m 0644 ../packages/*/patches-asterisk/*.patch feeds/telephony/net/asterisk/patches/
    for p in ../packages/*; do ln -s "../$p" package/; done    # Cortex theme and views
    cp ../configs/g2425g-test.diffconfig .config && make defconfig

ci/build.sh does all of this (and the release flavour, see
../notes/release-pipeline.md); its OPENWRT_BASE must match the commit above.

The flash tools in tools/flash must be built first (`make -C tools/flash files`),
because the image ships /usr/sbin/g2425g-bootflag from the overlay.

The LuCI theme and views in ../packages (luci-theme-cortex, luci-app-cortex)
are ordinary OpenWrt packages; the symlinks above put them in the build.
Cortex is the default theme: its uci-defaults script registers it and sets
luci.main.mediaurlbase on first registration, so it wins over bootstrap's
script, which only sets the theme when none is set. Bootstrap stays installed
as the fallback (System > System > Language and Style). Some
of the selected apps (SQM, nlbwmon, WireGuard) need kernel modules, so they
only work from a full image build, not from packages installed on an older
image.

The FXS (analog phone) stack is in ../packages too: en75xx-voip (kernel
modules, pinned airoha_voip commit), g2425g-fxs (init script, off by
default), asterisk-chan-en75xx (=m) and g2425g-dxs-firmware. The last one
is never selected in the committed config: it installs the owner's
MaxLinear blobs from G2425G_DXS_FIRMWARE_DIR and fails the build if they
are absent. Patch 0009 adds the FXS DT nodes, all disabled. Bring-up
procedure: ../notes/research/fxs.md §8.
