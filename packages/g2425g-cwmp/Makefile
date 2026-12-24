#
# TR-069 (CWMP) SIP provisioning for the Nokia G-2425G port: easycwmpd
# with a G-2425G data model (DeviceInfo, ManagementServer and the TR-104
# voice service mapped onto /etc/config/g2425g-voice), a mode switch
# (off / voice-only / provision / full, default off) and the firewall rule for the
# connection-request port. See notes/research/voice-tr069.md.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-cwmp
PKG_VERSION:=1.0
PKG_RELEASE:=21
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

include $(INCLUDE_DIR)/package.mk

define Package/g2425g-cwmp
  SECTION:=net
  CATEGORY:=Network
  TITLE:=G-2425G TR-069 client: SIP, WAN and IPTV provisioning (off by default)
  DEPENDS:=+easycwmp +g2425g-voice +ucode +ucode-mod-fs +ucode-mod-uci +ucode-mod-math \
	+ucode-mod-ubus +jsonfilter +curl
  PKGARCH:=all
endef

define Package/g2425g-cwmp/description
 Lets an ISP's ACS provision the G-2425G SIP account over TR-069
 (InternetGatewayDevice TR-104 v1 or Device TR-104 v2 voice objects),
 with four modes: off (default: nothing runs or listens), voice-only
 (the ACS may only touch the voice service; Download, Reboot,
 FactoryReset and other writes are refused), provision (the SIP
 accounts, the WAN connection, IPTV and the ACS's own access are taken,
 ping/traceroute diagnostics run, fibre health is reported, every other
 pushed setting is recorded and answered as accepted; Reboot,
 FactoryReset and firmware Download are answered as done and not done)
 and full (firmware Download and configuration
 Download/Upload still refused unless explicitly allowed).
endef

define Package/g2425g-cwmp/conffiles
/etc/config/g2425g-cwmp
/etc/g2425g-cwmp/
/etc/easycwmp/
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Configure
endef

define Build/Compile
endef

define Package/g2425g-cwmp/install
	$(INSTALL_DIR) $(1)/etc/config $(1)/etc/init.d $(1)/etc/udhcpc.user.d \
		$(1)/usr/sbin $(1)/usr/libexec/g2425g-cwmp $(1)/usr/share/ucode/g2425g \
		$(1)/usr/share/g2425g-cwmp
	$(INSTALL_CONF) ./files/g2425g-cwmp.config $(1)/etc/config/g2425g-cwmp
	$(INSTALL_BIN) ./files/g2425g-cwmp.init $(1)/etc/init.d/g2425g-cwmp
	$(INSTALL_DATA) ./files/g2425g-cwmp.udhcpc $(1)/etc/udhcpc.user.d/50-g2425g-cwmp
	$(INSTALL_BIN) ./files/cwmp-dm.uc $(1)/usr/sbin/easycwmp
	$(INSTALL_BIN) ./files/cwmp-render.uc $(1)/usr/libexec/g2425g-cwmp/render
	$(INSTALL_BIN) ./files/cwmp-diag.uc $(1)/usr/libexec/g2425g-cwmp/diag
	$(INSTALL_DATA) ./files/cwmp.uc $(1)/usr/share/ucode/g2425g/cwmp.uc
	$(INSTALL_DATA) ./files/cwmp-paths.sh $(1)/usr/share/g2425g-cwmp/paths.sh
endef

define Package/g2425g-cwmp/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
chmod 0600 /etc/config/g2425g-cwmp
exit 0
endef

define Package/g2425g-cwmp/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
/etc/init.d/g2425g-cwmp stop
# STATE, FW_WAN, FW_LAN (the stop removes the firewall includes already)
. /usr/share/g2425g-cwmp/paths.sh
[ -n "$$FW_WAN" ] && rm -f "$$FW_WAN" "$$FW_LAN"
rm -rf /etc/easycwmp
[ -n "$$STATE" ] && rm -rf "$$STATE"
exit 0
endef

$(eval $(call BuildPackage,g2425g-cwmp))
