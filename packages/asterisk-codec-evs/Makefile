# SPDX-License-Identifier: GPL-2.0-only
#
# asterisk-codec-evs: EVS for Asterisk (codec_evs + res_format_attr_evs) on
# libevs-fx. Needs the port's Asterisk build, which registers the "evs"
# format in core (patches-asterisk/230-codec-evs.patch, copied into the
# telephony feed by ci/build.sh like the AMR patch).
#
# EVS is patent-pooled: users are responsible for any codec licensing that
# applies where they use it.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=asterisk-codec-evs
PKG_VERSION:=23.2.2
PKG_RELEASE:=2
PKG_BUILD_FLAGS:=no-mips16
PKG_BUILD_DEPENDS:=asterisk
PKG_LICENSE:=GPL-2.0-only

include $(INCLUDE_DIR)/package.mk

define Package/asterisk-codec-evs
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Telephony
  TITLE:=Asterisk EVS codec and format modules
  DEPENDS:=+asterisk +libevs-fx
endef

define Package/asterisk-codec-evs/description
  EVS (3GPP Enhanced Voice Services, "HD+" on VoLTE/IMS) transcoding and
  SDP format attributes for Asterisk 23.2.2, on the 3GPP fixed-point code.
endef

AST_DIR:=$(BUILD_DIR)/asterisk-$(PKG_VERSION)
EVS_CFLAGS = $(TARGET_CFLAGS) $(TARGET_CPPFLAGS) -I$(AST_DIR)/include \
	$(call iremap,$(AST_DIR),$(notdir $(AST_DIR))) \
	-I$(PKG_BUILD_DIR) -D_GNU_SOURCE -fPIC -std=gnu11 -O2

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./src/* $(PKG_BUILD_DIR)/
endef

define Build/Configure
endef

define Build/Compile
	$(TARGET_CC) $(EVS_CFLAGS) \
		-DAST_MODULE='"codec_evs"' -DAST_MODULE_SELF_SYM=__internal_codec_evs_self \
		$(TARGET_LDFLAGS) -shared -o $(PKG_BUILD_DIR)/codec_evs.so \
		$(PKG_BUILD_DIR)/codec_evs.c -levs-fx
	$(TARGET_CC) $(EVS_CFLAGS) \
		-DAST_MODULE='"res_format_attr_evs"' -DAST_MODULE_SELF_SYM=__internal_res_format_attr_evs_self \
		$(TARGET_LDFLAGS) -shared -o $(PKG_BUILD_DIR)/res_format_attr_evs.so \
		$(PKG_BUILD_DIR)/res_format_attr_evs.c
endef

define Package/asterisk-codec-evs/install
	$(INSTALL_DIR) $(1)/usr/lib/asterisk/modules
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/codec_evs.so $(1)/usr/lib/asterisk/modules/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/res_format_attr_evs.so $(1)/usr/lib/asterisk/modules/
endef

$(eval $(call BuildPackage,asterisk-codec-evs))
