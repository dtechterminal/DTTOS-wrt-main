#
# EN75xx voice stack for a phone port behind a MaxLinear "DUSLIC-xS" line chip:
# - Nokia G-2425G: EcoNet EN7528, PEF32001, IBB12 DC/DC converter;
# - Airoha EN7523 boards: the GX Group MT41P has a PEF31001 and IB12.
#
# Source: Sirherobrine23/airoha_voip, pinned by commit in airoha-voip.mk
# (shared with asterisk-chan-en75xx). Its OpenWrt package
# (openwrt/package/kernel/en75xx-voip) is the model for this one, with these
# changes for this board:
#  - patches/001: adds the econet,en7528-csi-spi transport (fxs.md §4);
#  - nothing autoloads. The modules are inert until /etc/init.d/g2425g-fxs
#    loads them, which it does only when the owner enables it (package
#    g2425g-fxs). The FXS DT nodes are disabled by default as well;
#  - no MaxLinear blobs. The upstream tarball carries copies of DXS_FW.bin
#    and the BBD files; they are deleted in Build/Prepare and never
#    packaged. Package g2425g-dxs-firmware installs the owner's own copies.
#  - only the DXS path is packaged (no Le9642/ProSLIC packages);
#  - patches 002-007 and src/en75xx-looptest.c come from the 2026-12-01
#    bring-up on the box (fxs.md §9);
#  - patch 008: a DXS with more FXS channels than the DT describes (the
#    2-channel chip on some G-2425G-A units, issue #76) drives the
#    described line and keeps the others powered down;
#  - patches 009 to 011: other converters than IBB12, and the EN7523
#    (notes/research/fxs-en7523.md);
#  - patch 012: "the line is off" only when the chip has said so.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=en75xx-voip
PKG_RELEASE:=12

include $(CURDIR)/airoha-voip.mk

# drv_tapi_dxs is built for one DC/DC converter. A coefficient file for another
# one can destroy the parts around it, so each converter has its own package.
DXS_VARIANTS:=ibb12 ib12
DXS_DCDC_ibb12:=IBB12
DXS_DCDC_ib12:=IB12
DXS_SELECTED=$(foreach v,$(DXS_VARIANTS),$(if $(CONFIG_PACKAGE_kmod-en75xx-slic-dxs-$(v)),$(v)))
PKG_CONFIG_DEPENDS:=$(DXS_VARIANTS:%=CONFIG_PACKAGE_kmod-en75xx-slic-dxs-%)

PKG_LICENSE:=GPL-2.0-only GPL-2.0-or-later BSD-2-Clause
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

include $(INCLUDE_DIR)/kernel.mk
include $(INCLUDE_DIR)/package.mk

VOIP_TARGETS:=@(TARGET_econet||TARGET_airoha_en7523)

define KernelPackage/en75xx-lec
  SUBMENU:=Voice over IP
  TITLE:=OSLEC line echo canceller (EN75xx voice)
  DEPENDS:=$(VOIP_TARGETS)
  FILES:=$(PKG_BUILD_DIR)/src/en75xx-lec.ko
endef

define KernelPackage/en75xx-pcm
  SUBMENU:=Voice over IP
  TITLE:=EcoNet/Airoha EN75xx PCM/TDM controller and /dev/en75xx-fxsN
  DEPENDS:=$(VOIP_TARGETS) +kmod-en75xx-lec
  FILES:= \
	$(PKG_BUILD_DIR)/src/en75xx-pcm.ko \
	$(PKG_BUILD_DIR)/src/en75xx-voice.ko
endef

define KernelPackage/en75xx-pcm/description
 TDM engine behind the FXS port on EN7528 and EN7523, plus the /dev/en75xx-fxsN
 character device that carries 8 kHz 16-bit linear audio to userspace.
 Not autoloaded; see package g2425g-fxs.
endef

define KernelPackage/en75xx-slic-serial
  SUBMENU:=Voice over IP
  TITLE:=EcoNet/Airoha EN75xx ISI/CSI/ZSI SLIC transports
  DEPENDS:=+kmod-en75xx-pcm
  FILES:= \
	$(PKG_BUILD_DIR)/src/en75xx-isi-spi.ko \
	$(PKG_BUILD_DIR)/src/en75xx-zsi.ko
endef

define KernelPackage/en75xx-slic-serial/description
 SLIC control transports multiplexed over the EN75xx PCM wrapper, with
 the CSI mode used by the Nokia G-2425G and the MT41P. Not autoloaded.
endef

define KernelPackage/en75xx-slic-dxs/Default
  SUBMENU:=Voice over IP
  DEPENDS:=+kmod-en75xx-pcm +kmod-en75xx-slic-serial
  FILES:= \
	$(PKG_BUILD_DIR)/dxs-build-$(1)/src/drv_tapi_dxs.ko \
	$(PKG_BUILD_DIR)/src/en75xx-slic-dxs.ko
endef

define KernelPackage/en75xx-slic-dxs-ibb12
  $(call KernelPackage/en75xx-slic-dxs/Default,ibb12)
  TITLE:=MaxLinear PEF32001/PEF32002 TAPI (IBB12)
endef

define KernelPackage/en75xx-slic-dxs-ibb12/description
 MaxLinear standalone TAPI driver (drv_tapi_dxs 1.0.0.0) for the
 PEF32001/DXS101, built for the IBB12 converter topology, plus the
 en75xx-slic-dxs bridge to the EN75xx PCM engine. Not autoloaded. Voice
 mode needs the PRAM and BBD blobs (package g2425g-dxs-firmware).
endef

define KernelPackage/en75xx-slic-dxs-ib12
  $(call KernelPackage/en75xx-slic-dxs/Default,ib12)
  TITLE:=MaxLinear PEF31001/PEF31002 TAPI (IB12)
  CONFLICTS:=kmod-en75xx-slic-dxs-ibb12
endef

define KernelPackage/en75xx-slic-dxs-ib12/description
 The same drivers, built for the IB12 converter topology of the GX Group
 MT41P. Not autoloaded, and never tried on hardware. Every mode but
 "identify" needs the firmware and the coefficient file of the board's own
 stock firmware.
endef

define Package/en75xx-fxs-bench-test
  SUBMENU:=Voice over IP
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=EN75xx FXS bench test tool (en75xx-test)
  DEPENDS:=$(VOIP_TARGETS)
endef

define Package/en75xx-fxs-bench-test/description
 Standalone ioctl/PCM exerciser for /dev/en75xx-fxsN: hook and ring
 control, tone/record/play over the PCM path. For bring-up and PCM slot
 discovery outside Asterisk. en75xx-looptest checks the PCM round trip
 through the DXS 8 kHz test loop without a phone.
endef

DXS_SRC_DIR:=$(PKG_BUILD_DIR)/vendor/maxlinear/drv_tapi_dxs-1.0.0.0
DXS_BUILD_DIR=$(PKG_BUILD_DIR)/dxs-build-$(1)
BENCH_DIR:=$(PKG_BUILD_DIR)/openwrt/package/en75xx-fxs-bench-test

# The upstream tree ships MaxLinear and Skyworks binaries. Remove them before
# anything else runs so that no install rule can pick them up.
define Build/Prepare
	$(call Build/Prepare/Default)
	rm -rf $(PKG_BUILD_DIR)/firmware
endef

# Same configure line as upstream's packages, for one converter. The module
# keeps that line as text: without the builder's folder.
define DXS/Configure
	mkdir -p $(DXS_BUILD_DIR)
	(cd $(DXS_BUILD_DIR); \
		$(TARGET_CONFIGURE_OPTS) \
		ARCH=$(LINUX_KARCH) \
		$(DXS_SRC_DIR)/configure \
			--build=$(GNU_HOST_NAME) \
			--host=$(GNU_TARGET_NAME) \
			--target=$(GNU_TARGET_NAME) \
			--with-kernel-incl=$(LINUX_DIR)/include \
			--with-kernel-build=$(LINUX_DIR) \
			--with-kernel-module \
			--enable-tapi3 \
			--enable-kernel-api \
			--enable-ring-engine \
			--disable-ring-adaptive-bittime \
			--enable-tone-generator \
			--enable-dcdc-hw=$(DXS_DCDC_$(1)) \
			--with-max-devices=2)
	$(SED) 's,$(LINUX_DIR),linux-$(LINUX_VERSION),g' $(DXS_BUILD_DIR)/include/drv_config_defines.h

endef

define DXS/Compile
	$(MAKE) $(PKG_JOBS) -C $(DXS_BUILD_DIR) \
		ACLOCAL=true AUTOCONF=true AUTOHEADER=true AUTOMAKE=true

endef

define Build/Configure
	$(foreach v,$(DXS_SELECTED),$(call DXS/Configure,$(v)))
endef

# en75xx-slic-dxs.ko is the same for every converter: it asks drv_tapi_dxs.
define Build/Compile
	$(foreach v,$(DXS_SELECTED),$(call DXS/Compile,$(v)))
	+$(KERNEL_MAKE) M=$(PKG_BUILD_DIR)/src \
		$(foreach v,$(firstword $(DXS_SELECTED)), \
			EN75XX_DXS_BUILD=$(call DXS_BUILD_DIR,$(v)) \
			KBUILD_EXTRA_SYMBOLS=$(call DXS_BUILD_DIR,$(v))/src/Module.symvers) \
		modules
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_LDFLAGS) \
		-I$(BENCH_DIR)/include \
		-o $(PKG_BUILD_DIR)/en75xx-test \
		$(BENCH_DIR)/en75xx-test.c -lm
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_LDFLAGS) \
		-I$(BENCH_DIR) \
		-o $(PKG_BUILD_DIR)/en75xx-looptest \
		./src/en75xx-looptest.c -lm
endef

define Package/en75xx-fxs-bench-test/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/en75xx-test $(1)/usr/bin/en75xx-test
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/en75xx-looptest $(1)/usr/bin/en75xx-looptest
endef

$(eval $(call KernelPackage,en75xx-lec))
$(eval $(call KernelPackage,en75xx-pcm))
$(eval $(call KernelPackage,en75xx-slic-serial))
$(eval $(call KernelPackage,en75xx-slic-dxs-ibb12))
$(eval $(call KernelPackage,en75xx-slic-dxs-ib12))
$(eval $(call BuildPackage,en75xx-fxs-bench-test))
