#
# OMCI (ITU-T G.988) ONU side for the Nokia G-2425G GPON port.
#
# omcid answers the ISP's OLT the way the stock unit does (MIB, vendor
# MEs, software image versions), turns the provisioned service (T-CONT,
# GEM ports, 802.1p mapper, Extended VLAN rules, multicast) into the pon0
# datapath and into UCI (through the g2425g-cwmp planner), and raises the
# vendor WAN/PPPoE alarm. Software images pushed by the OLT are never
# written to flash. Off by default (g2425g-omci.main.enabled).
#
# kmod-g2425g-omci is the receive-only channel /dev/g2425g-omci between
# the GPON MAC and omcid: it has no transmit path (write() = EPERM) and
# programs nothing. Not autoloaded. See notes/research/omci.md.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-omci
PKG_VERSION:=0.1
PKG_RELEASE:=20
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

include $(INCLUDE_DIR)/kernel.mk
include $(INCLUDE_DIR)/package.mk

define KernelPackage/g2425g-omci
  SUBMENU:=Other modules
  TITLE:=G-2425G OMCI channel for omcid (receive-only)
  DEPENDS:=@TARGET_econet
  FILES:=$(PKG_BUILD_DIR)/kmod/g2425g-omci.ko
endef

define KernelPackage/g2425g-omci/description
 /dev/g2425g-omci: OMCI frames from the GPON MAC to omcid, the ONU state
 and OMCC port, and the datapath description omcid derives. This build
 has no transmit path (write() is refused) and programs no hardware.
 Not autoloaded.
endef

# The RH802W's images have no TR-069 client and no phone, so not the planner
# that writes the OLT's service into /etc/config: option apply is 0 there
define Package/g2425g-omci
  SECTION:=net
  CATEGORY:=Network
  TITLE:=G-2425G OMCI daemon (ITU-T G.988 ONU side, off by default)
  DEPENDS:=@TARGET_econet +kmod-g2425g-omci \
	+!TARGET_econet_en7528_DEVICE_richerlink_rh802w:g2425g-cwmp +!TARGET_econet_en7528_DEVICE_richerlink_rh802w:g2425g-voice +ucode +ucode-mod-fs +ucode-mod-uci +jsonfilter
endef

define Package/g2425g-omci/description
 omcid: the G.988 OMCI ONU side for the Nokia G-2425G. Reproduces the
 stock unit's MIB for the ISP's OLT, maps the provisioned service onto
 pon0 and UCI, never writes a pushed software image anywhere but RAM.
endef

define Package/g2425g-omci/conffiles
/etc/config/g2425g-omci
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./src ./kmod $(PKG_BUILD_DIR)/
endef

define Build/Configure
endef

define Build/Compile
	+$(KERNEL_MAKE) M=$(PKG_BUILD_DIR)/kmod modules
	$(MAKE) -C $(PKG_BUILD_DIR)/src \
		CC="$(TARGET_CC)" CFLAGS="$(TARGET_CFLAGS)" \
		CPPFLAGS="$(TARGET_CPPFLAGS)" LDFLAGS="$(TARGET_LDFLAGS)" omcid
endef

define Package/g2425g-omci/install
	$(INSTALL_DIR) $(1)/usr/sbin $(1)/usr/libexec/g2425g-omci $(1)/etc/config \
		$(1)/etc/init.d $(1)/etc/hotplug.d/iface
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/src/omcid $(1)/usr/sbin/omcid
	$(INSTALL_BIN) ./files/omci-apply.uc $(1)/usr/libexec/g2425g-omci/apply
	$(INSTALL_BIN) ./files/pon-restart.sh $(1)/usr/libexec/g2425g-omci/pon-restart
	$(INSTALL_CONF) ./files/g2425g-omci.config $(1)/etc/config/g2425g-omci
	$(INSTALL_BIN) ./files/g2425g-omci.init $(1)/etc/init.d/g2425g-omci
	$(INSTALL_DATA) ./files/g2425g-omci.hotplug $(1)/etc/hotplug.d/iface/50-g2425g-omci
	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_DATA) ./files/g2425g-omci.fibre-default $(1)/etc/uci-defaults/89-g2425g-fibre-wan
	$(INSTALL_DATA) ./files/g2425g-omci.uci-defaults $(1)/etc/uci-defaults/90-g2425g-omci-voip
	$(INSTALL_DATA) ./files/g2425g-omci.hw-version $(1)/etc/uci-defaults/88-g2425g-omci-hw-version
endef

$(eval $(call KernelPackage,g2425g-omci))
$(eval $(call BuildPackage,g2425g-omci))
