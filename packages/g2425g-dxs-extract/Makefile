#
# g2425g-dxs-extract: copy the phone port's MaxLinear DXS firmware
# (DXS_FW.bin, DXS_BBD_IBB12.bin) out of the router's own stock firmware.
#
# The blobs are never shipped or downloaded. A G-2425G has the stock firmware
# in slot A (mtd "linux") until an update goes there with the owner's consent;
# /usr/sbin/g2425g-slots keeps a copy of the two files before that (-s). The
# stock firmware's root filesystem is squashfs
# with the legacy LZMA compressor, which the OpenWrt kernel cannot mount.
# g2425g-dxs-extract reads it in userspace from /dev/mtdNro (read-only),
# decodes only the blocks of the two files and writes them to
# /lib/firmware/airoha-voice/ (tmp + rename) only when their SHA-256 matches
# the stock G-2425G-A copies. The rpcd object cortex.voice runs it
# (copy_firmware_from_stock, Settings > Phone in the Cortex UI).
#
# The LZMA decoder is the public-domain LZMA SDK 4.65 LzmaDec.c, built in
# (about 5 KB of code): liblzma from xz is not in the image and would cost
# far more flash for one decoder call.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-dxs-extract
PKG_VERSION:=1.0
PKG_RELEASE:=3
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

include $(INCLUDE_DIR)/package.mk

define Package/g2425g-dxs-extract
  SECTION:=utils
  CATEGORY:=Utilities
  SUBMENU:=Voice over IP
  TITLE:=Copy the DXS phone firmware from the router's stock firmware
  DEPENDS:=@TARGET_econet
endef

define Package/g2425g-dxs-extract/description
 g2425g-dxs-extract finds the stock firmware's LZMA squashfs in mtd
 "linux" (or "image1"), opened read-only, and copies DXS_FW.bin and
 DXS_BBD_IBB12.bin to /lib/firmware/airoha-voice/ when their SHA-256
 matches the stock G-2425G-A copies. Nothing is downloaded.
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./src/* $(PKG_BUILD_DIR)/
endef

define Build/Configure
endef

define Build/Compile
	$(MAKE) -C $(PKG_BUILD_DIR) \
		CC="$(TARGET_CC)" CFLAGS="$(TARGET_CFLAGS)" \
		CPPFLAGS="$(TARGET_CPPFLAGS)" LDFLAGS="$(TARGET_LDFLAGS)" g2425g-dxs-extract
endef

define Package/g2425g-dxs-extract/install
	$(INSTALL_DIR) $(1)/usr/sbin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/g2425g-dxs-extract $(1)/usr/sbin/g2425g-dxs-extract
endef

$(eval $(call BuildPackage,g2425g-dxs-extract))
