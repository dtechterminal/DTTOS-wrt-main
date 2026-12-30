# SPDX-License-Identifier: GPL-2.0-only
include $(TOPDIR)/rules.mk

PKG_NAME:=asterisk-codec-amr
PKG_VERSION:=23.2.2
PKG_RELEASE:=3

AMR_REV:=420ab33f236e15955351e45bf9fbb256228afe21
PKG_SOURCE:=asterisk-amr-420ab33f.tar.gz
PKG_SOURCE_URL:=https://codeload.github.com/traud/asterisk-amr/tar.gz/$(AMR_REV)?
PKG_HASH:=ac86a10451c37572b42b24cc0531be40362f742286336f99904e62f48f180baa
PKG_BUILD_DIR:=$(BUILD_DIR)/asterisk-amr-$(AMR_REV)
PKG_BUILD_FLAGS:=no-mips16
PKG_BUILD_DEPENDS:=asterisk
PKG_LICENSE:=Unlicense
PKG_LICENSE_FILES:=LICENSE

include $(INCLUDE_DIR)/package.mk

define Package/asterisk-codec-amr
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Telephony
  TITLE:=Asterisk AMR-NB codec and format modules
  URL:=https://github.com/traud/asterisk-amr
  DEPENDS:=+asterisk +libopencore-amrnb
endef

define Package/asterisk-codec-amr/description
  AMR-NB transcoding and RTP format attributes for Asterisk 23.2.2.
  Use with the G-2425G port's Asterisk build, which registers AMR-NB in core.
endef

AST_DIR:=$(BUILD_DIR)/asterisk-$(PKG_VERSION)
AMR_CFLAGS = $(TARGET_CFLAGS) $(TARGET_CPPFLAGS) -I$(AST_DIR)/include \
	$(call iremap,$(AST_DIR),$(notdir $(AST_DIR))) \
	-I$(PKG_BUILD_DIR)/include -D_GNU_SOURCE -fPIC -std=gnu11 -O2

# Keep the codec modules in their own APK, like the out-of-tree FXS driver.
# They use the generated headers from the matching, patched feed build.
define Build/Configure
endef

define Build/Compile
	$(TARGET_CC) $(AMR_CFLAGS) \
		-DAST_MODULE='"codec_amr"' -DAST_MODULE_SELF_SYM=__internal_codec_amr_self \
		$(TARGET_LDFLAGS) -shared -o $(PKG_BUILD_DIR)/codec_amr.so \
		$(PKG_BUILD_DIR)/codecs/codec_amr.c -lopencore-amrnb
	$(TARGET_CC) $(AMR_CFLAGS) \
		-DAST_MODULE='"res_format_attr_amr"' -DAST_MODULE_SELF_SYM=__internal_res_format_attr_amr_self \
		$(TARGET_LDFLAGS) -shared -o $(PKG_BUILD_DIR)/res_format_attr_amr.so \
		$(PKG_BUILD_DIR)/res/res_format_attr_amr.c
endef

define Package/asterisk-codec-amr/install
	$(INSTALL_DIR) $(1)/usr/lib/asterisk/modules
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/codec_amr.so $(1)/usr/lib/asterisk/modules/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/res_format_attr_amr.so $(1)/usr/lib/asterisk/modules/
endef

$(eval $(call BuildPackage,asterisk-codec-amr))
