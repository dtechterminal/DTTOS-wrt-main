#
# PPPoE passthrough for the WAN: this router dials PPPoE on the fibre and
# hands the ISP's address (DHCP) and IPv6 prefix (DHCPv6) to the router behind
# a LAN port VLAN, without NAT. Off until "g2425g-passthrough enable".
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-passthrough
PKG_VERSION:=1.0
PKG_RELEASE:=1
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

include $(INCLUDE_DIR)/package.mk

define Package/g2425g-passthrough
  SECTION:=net
  CATEGORY:=Network
  TITLE:=PPPoE passthrough to a router behind (off by default)
  DEPENDS:=+g2425g-voice +ppp-mod-pppoe +odhcp6c +firewall4 +rpcd-mod-ucode \
	+ucode +ucode-mod-fs +ucode-mod-uci +ucode-mod-ubus +ucode-mod-socket
  PKGARCH:=all
endef

define Package/g2425g-passthrough/description
 A third WAN mode next to router and bridge mode: the PPPoE session ends in
 this router, whose hardware forwards it, and the router behind gets the ISP's
 IPv4 address by DHCP and its IPv6 prefix by DHCPv6. No NAT and no filtering
 here. Needs dnsmasq (any variant) and odhcpd, which the image has.
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
endef

define Build/Configure
endef

define Build/Compile
endef

define Package/g2425g-passthrough/install
	$(INSTALL_DIR) $(1)/usr/sbin $(1)/usr/share/ucode/g2425g $(1)/usr/share/g2425g-passthrough \
		$(1)/lib/netifd/proto $(1)/etc/init.d $(1)/etc/hotplug.d/iface \
		$(1)/usr/share/rpcd/ucode $(1)/usr/share/rpcd/acl.d
	$(INSTALL_BIN) ./files/g2425g-passthrough.uc $(1)/usr/sbin/g2425g-passthrough
	$(INSTALL_DATA) ./files/passthrough.uc $(1)/usr/share/ucode/g2425g/passthrough.uc
	$(INSTALL_DATA) ./files/pt-pd.uc $(1)/usr/share/g2425g-passthrough/pt-pd.uc
	$(INSTALL_BIN) ./files/pppoept.sh $(1)/lib/netifd/proto/pppoept.sh
	$(INSTALL_BIN) ./files/pppoept-up $(1)/lib/netifd/pppoept-up
	$(INSTALL_BIN) ./files/g2425g-passthrough.init $(1)/etc/init.d/g2425g-passthrough
	$(INSTALL_DATA) ./files/passthrough.hotplug $(1)/etc/hotplug.d/iface/25-passthrough
	$(INSTALL_DATA) ./files/cortex-passthrough.uc $(1)/usr/share/rpcd/ucode/cortex-passthrough.uc
	$(INSTALL_DATA) ./files/cortex-passthrough.acl.json $(1)/usr/share/rpcd/acl.d/cortex-passthrough.json
endef

$(eval $(call BuildPackage,g2425g-passthrough))
