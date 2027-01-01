#
# G-2425G phone service: /etc/config/g2425g-voice, the generator that
# renders Asterisk's pjsip/extensions/en75xx config from it (into tmpfs,
# Asterisk started with -C), the procd service that loads the FXS stack and
# runs Asterisk, and the rpcd object cortex.voice used by the Cortex UI.
# Off by default; see notes/research/voice-tr069.md and fxs.md.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-voice
PKG_VERSION:=1.0
PKG_RELEASE:=44
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

include $(INCLUDE_DIR)/package.mk

# Only the G-2425G has a phone port that works. On the others this package is for
# bridge mode, the TR-069 settings and the lists the web UI reads, without the
# FXS stack, which exists only for the EN7528
define Package/g2425g-voice
  SECTION:=utils
  CATEGORY:=Utilities
  SUBMENU:=Voice over IP
  TITLE:=G-2425G phone service (FXS line, SIP accounts, Asterisk config)
  DEPENDS:=+ucode +ucode-mod-fs +ucode-mod-uci +ucode-mod-ubus +rpcd-mod-ucode +jsonfilter \
	+TARGET_econet_en7528_DEVICE_nokia_g-2425g:g2425g-fxs +TARGET_econet_en7528_DEVICE_nokia_g-2425g:g2425g-dxs-extract \
	+TARGET_DEVICE_econet_en7528_DEVICE_nokia_g-2425g:g2425g-fxs +TARGET_DEVICE_econet_en7528_DEVICE_nokia_g-2425g:g2425g-dxs-extract \
	+curl +ca-bundle
  PKGARCH:=all
endef

define Package/g2425g-voice/description
 /etc/config/g2425g-voice holds the SIP accounts, FXS line settings and
 an optional LAN softphone of the G-2425G phone port. The service
 /etc/init.d/g2425g-voice loads the FXS stack, renders Asterisk's
 pjsip.conf, extensions.conf, en75xx.conf and modules.conf into tmpfs and
 runs Asterisk on them; the rpcd object cortex.voice exposes status,
 the call log and validated setters to the web UI. Does nothing until
 g2425g-voice.main.enabled=1; Asterisk itself is a separate package.
endef

define Package/g2425g-voice/conffiles
/etc/config/g2425g-voice
/etc/g2425g-voice/custom/
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Configure
endef

define Build/Compile
endef

define Package/g2425g-voice/install
	$(INSTALL_DIR) $(1)/etc/config $(1)/etc/init.d $(1)/etc/g2425g-voice/custom \
		$(1)/usr/share/ucode/g2425g $(1)/usr/libexec/g2425g-voice \
		$(1)/usr/share/rpcd/ucode $(1)/usr/share/rpcd/acl.d $(1)/usr/share/g2425g-voice
	$(INSTALL_CONF) ./files/g2425g-voice.config $(1)/etc/config/g2425g-voice
	$(INSTALL_BIN) ./files/g2425g-voice.init $(1)/etc/init.d/g2425g-voice
	$(INSTALL_DATA) ./files/voice.uc $(1)/usr/share/ucode/g2425g/voice.uc
	$(INSTALL_DATA) ./files/voice-paths.sh $(1)/usr/share/g2425g-voice/paths.sh
	$(INSTALL_BIN) ./files/voice-generate.uc $(1)/usr/libexec/g2425g-voice/generate
# TARGET_DEVICE_...: its name when a build makes more than one image (ci/build.sh)
ifneq ($(CONFIG_TARGET_econet_en7528_DEVICE_nokia_g-2425g)$(CONFIG_TARGET_DEVICE_econet_en7528_DEVICE_nokia_g-2425g),)
	# without a phone port this file is left out: the web UI shows its phone
	# pages where it is
	$(INSTALL_BIN) ./files/g2425g-voice.run $(1)/usr/libexec/g2425g-voice/run
endif
	$(INSTALL_BIN) ./files/voice-addon.sh $(1)/usr/libexec/g2425g-voice/addon
	$(INSTALL_BIN) ./files/calllog.sh $(1)/usr/libexec/g2425g-voice/calllog
	$(INSTALL_BIN) ./files/phone-state.uc $(1)/usr/libexec/g2425g-voice/phone-state
	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_BIN) ./files/g2425g-voice.uci-defaults $(1)/etc/uci-defaults/90-g2425g-voice-codec-auto
	$(INSTALL_DATA) ./files/cortex-voice.uc $(1)/usr/share/rpcd/ucode/cortex-voice.uc
	$(INSTALL_DATA) ./files/cortex-voice.acl.json $(1)/usr/share/rpcd/acl.d/cortex-voice.json
endef

define Package/g2425g-voice/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
chmod 0600 /etc/config/g2425g-voice
/etc/init.d/rpcd reload
exit 0
endef

$(eval $(call BuildPackage,g2425g-voice))
