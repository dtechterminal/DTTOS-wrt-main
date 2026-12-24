#
# G-2425G front-panel status LEDs. The radios, LAN ports and USB LEDs have
# kernel triggers; LINK, AUTH, INTERNET, VOIP and TEL1 follow PON, routing
# and phone state, which only userspace knows, so a small service drives them.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-leds
PKG_VERSION:=1.0
PKG_RELEASE:=5
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

include $(INCLUDE_DIR)/package.mk

define Package/g2425g-leds
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=G-2425G front-panel status LEDs (LINK, AUTH, LOS, INTERNET, VOIP, TEL1)
  PKGARCH:=all
endef

define Package/g2425g-leds/description
 Drives the G-2425G status LEDs that no kernel trigger covers: LINK and
 AUTH from the GPON state (cortex.gpon), INTERNET from the default route,
 VOIP from SIP registration and TEL1 from the phone line. Honours the LED
 on/off button and skips any LED that /etc/config/system configures.
 Also moves old WLAN LED settings to the radios' own LEDs.
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Configure
endef

define Build/Compile
endef

define Package/g2425g-leds/install
	$(INSTALL_DIR) $(1)/etc/init.d $(1)/etc/uci-defaults $(1)/usr/libexec
	$(INSTALL_BIN) ./files/g2425g-leds.init $(1)/etc/init.d/g2425g-leds
	$(INSTALL_BIN) ./files/g2425g-leds.sh $(1)/usr/libexec/g2425g-leds
	$(INSTALL_DATA) ./files/g2425g-leds.defaults $(1)/etc/uci-defaults/90-g2425g-leds
endef

$(eval $(call BuildPackage,g2425g-leds))
