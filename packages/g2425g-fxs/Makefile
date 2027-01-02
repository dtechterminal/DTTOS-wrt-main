#
# Nokia G-2425G FXS port glue: /etc/init.d/g2425g-fxs and its UCI switch,
# which load the EN75xx PCM/CSI + MaxLinear DXS stack (package en75xx-voip).
# Shipped disabled; see files/g2425g-fxs.init and notes/research/fxs.md.
# The DXS blobs come from package g2425g-dxs-firmware or are copied to
# /lib/firmware/airoha-voice/ by hand (kept across sysupgrade by keep.d).
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-fxs
PKG_VERSION:=1.0
PKG_RELEASE:=10
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

include $(INCLUDE_DIR)/package.mk

define Package/g2425g-fxs
  SECTION:=utils
  CATEGORY:=Utilities
  SUBMENU:=Voice over IP
  TITLE:=Nokia G-2425G FXS bring-up (disabled by default)
  DEPENDS:=@TARGET_econet +kmod-en75xx-slic-dxs-ibb12
  PKGARCH:=all
endef

define Package/g2425g-fxs/description
 /etc/init.d/g2425g-fxs loads the EN75xx PCM, CSI and MaxLinear DXS
 modules for the G-2425G analog phone port, in a chosen bring-up stage.
 It does nothing unless g2425g-fxs.main.enabled is set to 1 and the
 image's FXS device tree nodes are enabled.
endef

define Package/g2425g-fxs/conffiles
/etc/config/g2425g-fxs
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Configure
endef

define Build/Compile
endef

define Package/g2425g-fxs/install
	$(INSTALL_DIR) $(1)/etc/init.d $(1)/etc/config $(1)/etc/uci-defaults \
		$(1)/lib/upgrade/keep.d $(1)/usr/share/g2425g-fxs $(1)/usr/libexec/g2425g-voice
	$(INSTALL_BIN) ./files/g2425g-fxs.init $(1)/etc/init.d/g2425g-fxs
	$(INSTALL_CONF) ./files/g2425g-fxs.config $(1)/etc/config/g2425g-fxs
	$(INSTALL_BIN) ./files/g2425g-fxs.uci-defaults $(1)/etc/uci-defaults/90-g2425g-fxs
	$(INSTALL_DATA) ./files/g2425g-fxs.keep $(1)/lib/upgrade/keep.d/g2425g-fxs
	$(INSTALL_DATA) ./files/firmware.list $(1)/usr/share/g2425g-fxs/firmware.list
	$(INSTALL_DATA) ./files/fxs.env $(1)/usr/share/g2425g-fxs/fxs.env
	# the phone service's process (g2425g-voice), only where a phone port is
	$(INSTALL_BIN) ../g2425g-voice/files/g2425g-voice.run $(1)/usr/libexec/g2425g-voice/run
endef

$(eval $(call BuildPackage,g2425g-fxs))
