#
# Copyright (C) 2026 G-2425G OpenWrt port
#
# This is free software, licensed under the GNU General Public License v2.
#
# g2425g-ims: native IMS/VoLTE voice support for the Nokia G-2425G.
#
# NOT a port of the owner's Rust proxy. The firmware's own Asterisk (res_pjsip
# + chan_en75xx on the FXS line) registers to the IMS core directly and handles
# calls. This package supplies only the two things stock Asterisk can't do by
# itself for a Jio line:
#
#   1. The Jio CCS/ACS provisioner (fetches the rotating SIP password + MSISDN
#      using the box's OWN identity: serial from the `ri` partition + TR-069
#      password), and writes them into the voice config so Asterisk can
#      register. ucode orchestrator + curl for HTTPS (no shipped Rust binary).
#   2. The Jio detection + profile logic (ASN -> jio|standard, opt-in) and the
#      pjsip/dialplan config fragments that carry Jio's proprietary quirks
#      (contact_header_params, sdp_owner, legacy TLS cipher, P-headers).
#
# The Jio-specific behaviour activates ONLY when Jio is the detected/selected
# upstream; otherwise the standard pjsip/TR-069/manual-SIP path is used and
# none of Jio's proprietary headers/provisioning run.
#
# AMR-NB (opencore-amr + asterisk-codec-amr) is packaged separately and is the
# media codec in both paths. See notes/research/ims-voice.md.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-ims
PKG_VERSION:=0.1.0
PKG_RELEASE:=7

PKG_MAINTAINER:=G-2425G OpenWrt port
PKG_LICENSE:=GPL-2.0-only

include $(INCLUDE_DIR)/package.mk

# The project's GitHub repository: the one ci/build.sh releases to
# (GITHUB_REPOSITORY in CI, the same default otherwise; ci/ssot.d/ims.sh
# checks the defaults agree)
G2425G_REPO:=$(or $(GITHUB_REPOSITORY),dtechterminal/g2425g-openwrt)

define Package/g2425g-ims
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Telephony
  TITLE:=Native IMS/VoLTE (Jio provisioner + profile) for the G-2425G
  URL:=https://github.com/$(G2425G_REPO)
  DEPENDS:=@TARGET_econet +ucode +ucode-mod-fs +ucode-mod-uci +ucode-mod-ubus +ucode-mod-digest +curl +g2425g-voice
endef

define Package/g2425g-ims/description
  Jio IMS CCS/ACS provisioner (ucode + curl) and Jio-vs-standard profile logic
  with opt-in ASN detection. Feeds credentials and the Jio pjsip quirk fragments
  to g2425g-voice; Asterisk does the IMS registration and the calls. Default off.
  No Rust binary is shipped. Uses the box's own identity; never logs secrets.
  Needs the g2425g-voice of the same firmware release (it imports named
  exports of g2425g.voice): upgrade the two together.
endef

define Package/g2425g-ims/conffiles
/etc/config/g2425g-ims
endef

define Build/Compile
endef

define Package/g2425g-ims/install
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/g2425g-ims.config $(1)/etc/config/g2425g-ims
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/g2425g-ims.init $(1)/etc/init.d/g2425g-ims

	# ucode library (pure logic, shared with host tests).
	$(INSTALL_DIR) $(1)/usr/share/ucode/cortex
	$(INSTALL_DATA) ./files/ims.uc $(1)/usr/share/ucode/cortex/ims.uc
	# next to ims.uc: load_profiles() looks there
	$(INSTALL_DATA) ./files/ims-profiles.json $(1)/usr/share/ucode/cortex/ims-profiles.json

	# runtime helpers.
	$(INSTALL_DIR) $(1)/usr/libexec/g2425g-ims
	$(INSTALL_BIN) ./files/ims-provision.uc $(1)/usr/libexec/g2425g-ims/provision
	$(INSTALL_BIN) ./files/ims-detect.uc $(1)/usr/libexec/g2425g-ims/detect
	$(INSTALL_BIN) ./files/ims-identity.uc $(1)/usr/libexec/g2425g-ims/identity

	# rpcd object cortex.ims + ACL.
	$(INSTALL_DIR) $(1)/usr/share/rpcd/ucode
	$(INSTALL_DATA) ./files/rpcd-cortex-ims.uc $(1)/usr/share/rpcd/ucode/cortex-ims.uc
	$(INSTALL_DIR) $(1)/usr/share/rpcd/acl.d
	$(INSTALL_DATA) ./files/cortex-ims.acl.json $(1)/usr/share/rpcd/acl.d/cortex-ims.json
endef

$(eval $(call BuildPackage,g2425g-ims))
