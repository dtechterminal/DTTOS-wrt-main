#
# asterisk-codec-amrwb: AMR-WB for Asterisk (codec_amrwb +
# res_format_attr_amrwb) on libopencore-amrwb (decoder) and libvo-amrwbenc
# (encoder). Needs the port's Asterisk build, which registers the "amr-wb"
# format in core (patches-asterisk/240-codec-amr-wb.patch, copied into the
# telephony feed by ci/build.sh like the AMR-NB and EVS patches).
#
# AMR-WB is patent-pooled: users are responsible for any codec licensing
# that applies where they use it.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=asterisk-codec-amrwb
PKG_VERSION:=23.2.2
PKG_RELEASE:=2
PKG_BUILD_FLAGS:=no-mips16
PKG_BUILD_DEPENDS:=asterisk
PKG_LICENSE:=Unlicense
PKG_LICENSE_FILES:=NOTICE

include $(INCLUDE_DIR)/package.mk

define Package/asterisk-codec-amrwb
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Telephony
  TITLE:=Asterisk AMR-WB codec and format modules
  DEPENDS:=+asterisk +libopencore-amrwb +libvo-amrwbenc
endef

define Package/asterisk-codec-amrwb/description
  AMR-WB (wideband AMR, "HD voice" on VoLTE/IMS) transcoding and SDP
  format attributes for Asterisk 23.2.2.
endef

AST_DIR:=$(BUILD_DIR)/asterisk-$(PKG_VERSION)
AMRWB_CFLAGS = $(TARGET_CFLAGS) $(TARGET_CPPFLAGS) -I$(AST_DIR)/include \
	$(call iremap,$(AST_DIR),$(notdir $(AST_DIR))) \
	-I$(PKG_BUILD_DIR) -D_GNU_SOURCE -fPIC -std=gnu11 -O2

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./src/* $(PKG_BUILD_DIR)/
endef

define Build/Configure
endef

define Build/Compile
	$(TARGET_CC) $(AMRWB_CFLAGS) \
		-DAST_MODULE='"codec_amrwb"' -DAST_MODULE_SELF_SYM=__internal_codec_amrwb_self \
		$(TARGET_LDFLAGS) -shared -o $(PKG_BUILD_DIR)/codec_amrwb.so \
		$(PKG_BUILD_DIR)/codec_amrwb.c -lopencore-amrwb -lvo-amrwbenc
	$(TARGET_CC) $(AMRWB_CFLAGS) \
		-DAST_MODULE='"res_format_attr_amrwb"' -DAST_MODULE_SELF_SYM=__internal_res_format_attr_amrwb_self \
		$(TARGET_LDFLAGS) -shared -o $(PKG_BUILD_DIR)/res_format_attr_amrwb.so \
		$(PKG_BUILD_DIR)/res_format_attr_amrwb.c
endef

define Package/asterisk-codec-amrwb/install
	$(INSTALL_DIR) $(1)/usr/lib/asterisk/modules
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/codec_amrwb.so $(1)/usr/lib/asterisk/modules/
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/res_format_attr_amrwb.so $(1)/usr/lib/asterisk/modules/
endef

$(eval $(call BuildPackage,asterisk-codec-amrwb))
