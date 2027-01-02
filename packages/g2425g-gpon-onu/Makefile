#
# Nokia G-2425G GPON, TRANSMIT-CAPABLE ONU variant (laser gated).
#
# Not selected by default and in no diffconfig: build it on purpose with
#   make package/g2425g-gpon-onu/compile
# and install the .ipk files by hand for a supervised hardware run.
#
# Kernel modules, all out of tree and none autoloaded:
#   ux3320-onu                   UX3320 @0x51: DDM, calibration check (read
#                                only) and the soft TX disable (0x6e) only
#   phy-airoha-xpon-onu,
#   phy-airoha-xpon-en7528-onu   EN7528 PON PHY with upstream burst framing
#   gpon-onu                     GPON MAC, G.984.3 O1..O7, gated laser
# plus /usr/sbin/g2425g-gpon-onu (load / darktest / arm / status / disarm /
# unload). Each module is exclusive with its RX-only counterpart in package
# g2425g-gpon (same compatibles, renamed exported symbols).
#
# Source: github.com/Sirherobrine23/airoha_kernel branch airoha_all, commit
# 83fc64e197ba81758c38054245335d4d81ea7816 (GPL-2.0-only):
# drivers/net/ethernet/airoha/airoha_ploam.c -> src/onu-ploam.c,
# airoha_xpon.{c,h} -> src/gpon-onu-hw.c (EN7528 register sequences),
# drivers/phy/airoha/xpon/{core,en7528}.c -> src/phy-xpon-*-onu.c,
# drivers/net/optical/ux/ux3320.c -> src/ux3320-onu.c. onu-ctl.c (laser
# gates) and onu-identity.c are new. Design and owner procedure:
# notes/research/gpon.md section 13.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-gpon-onu
PKG_VERSION:=0.1
PKG_RELEASE:=31
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

include $(INCLUDE_DIR)/kernel.mk
include $(INCLUDE_DIR)/package.mk

define KernelPackage/g2425g-onu-optics
  SUBMENU:=Other modules
  TITLE:=UX3320 optics for the GPON ONU variant (G-2425G)
  DEPENDS:=@TARGET_econet +kmod-g2425g-sif-i2c
  FILES:=$(PKG_BUILD_DIR)/src/ux3320-onu.ko
endef

define KernelPackage/g2425g-onu-optics/description
 UX3320 driver for the transmit-capable ONU: DDM, a read-only check that
 the laser is calibrated, and the soft TX disable (A2 0x6e = 0x42/0x02)
 as its only TX-side write. No calibration, LUT, APC or NVM writes.
 Exclusive with ux3320.ko. Not autoloaded.
endef

define KernelPackage/g2425g-onu-optics-en7571
  SUBMENU:=Other modules
  TITLE:=EN7571 optics for the GPON ONU variant (RH821GWV-DG)
  DEPENDS:=@TARGET_econet +kmod-g2425g-sif-i2c +kmod-g2425g-optical-frontend +kmod-hwmon-core
  FILES:=$(PKG_BUILD_DIR)/src/en7571-laser.ko
endef

define KernelPackage/g2425g-onu-optics-en7571/description
 EN7571 driver for the transmit-capable ONU: receiver, readings, and the
 laser set-up from the unit's own calibration. It works only when the
 module option laser_unlock is given, on a board whose transmit-disable pin it knows, and sets
 the laser up only while that pin holds it off. Exclusive with en7571.ko.
 Not autoloaded.
endef

define KernelPackage/g2425g-onu-phy
  SUBMENU:=Other modules
  TITLE:=EN7528 PON PHY with upstream bursts (G-2425G ONU variant)
  DEPENDS:=@TARGET_econet
  FILES:= \
	$(PKG_BUILD_DIR)/src/phy-airoha-xpon-onu.ko \
	$(PKG_BUILD_DIR)/src/phy-airoha-xpon-en7528-onu.ko
endef

define KernelPackage/g2425g-onu-phy/description
 EN7528 GPON PHY with the upstream burst formatter (overhead, extended
 preamble, bit delay, ranging/operation states). TX calibration and the
 PHY's own TX enable stay refused. Exclusive with the RX-only PHY. Not
 autoloaded.
endef

define KernelPackage/g2425g-gpon-onu
  SUBMENU:=Other modules
  TITLE:=EN7528 GPON ONU with a gated laser (G-2425G, supervised use)
  DEPENDS:=+kmod-g2425g-onu-phy
  FILES:=$(PKG_BUILD_DIR)/src/gpon-onu.ko
endef

define KernelPackage/g2425g-gpon-onu/description
 GPON MAC driver running G.984.3 activation (O1..O5). The laser comes on
 only when armed by a person, in downstream sync, after an
 Upstream_Overhead, with an identity loaded and calibrated optics; it is
 turned off on any loss, error, O7, deactivation, unload and after
 tx_max_seconds. Reports to kmod-g2425g-omci if that is loaded. Not
 autoloaded.
endef

# The laser driver is the router's choice, by name in its diffconfig
# (kmod-g2425g-onu-optics or kmod-g2425g-onu-optics-en7571). Not here: this
# package is built once for all of them
define Package/g2425g-gpon-onu
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=Nokia G-2425G GPON ONU (transmit) helper
  DEPENDS:=@TARGET_econet +kmod-g2425g-gpon-onu +g2425g-gpon +g2425g-omci
  PKGARCH:=all
endef

define Package/g2425g-gpon-onu/description
 /usr/sbin/g2425g-gpon-onu loads the ONU modules by hand, runs the dark
 test, arms and disarms the transmitter and prints status. It refuses to
 arm unless the TX_DISABLE GPIO is driven high and downstream is in sync.
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)/src
	$(CP) ./src/. $(PKG_BUILD_DIR)/src/
	$(CP) ../g2425g-gpon/src/include $(PKG_BUILD_DIR)/src/
	$(CP) ../g2425g-gpon/src/xpon.h $(PKG_BUILD_DIR)/src/
	mkdir -p $(PKG_BUILD_DIR)/src/en7571
	$(CP) ../g2425g-optics-en7571/src/en757* $(PKG_BUILD_DIR)/src/en7571/
	$(CP) ../g2425g-omci/src/include/g2425g_omci_uapi.h $(PKG_BUILD_DIR)/src/include/
endef

define Build/Compile
	+$(KERNEL_MAKE) M=$(PKG_BUILD_DIR)/src modules
endef

define Package/g2425g-gpon-onu/conffiles
/etc/config/g2425g-fibre
endef

define Package/g2425g-gpon-onu/install
	$(INSTALL_DIR) $(1)/usr/sbin $(1)/etc/init.d $(1)/etc/config
	$(INSTALL_BIN) ./files/g2425g-gpon-onu.sh $(1)/usr/sbin/g2425g-gpon-onu
	$(INSTALL_BIN) ./files/g2425g-fibre.sh $(1)/usr/sbin/g2425g-fibre
	$(INSTALL_BIN) ./files/g2425g-fibre.init $(1)/etc/init.d/g2425g-fibre
	$(INSTALL_CONF) ./files/g2425g-fibre.config $(1)/etc/config/g2425g-fibre
	$(INSTALL_DIR) $(1)/usr/share/g2425g-fibre/rxinit
	$(INSTALL_DATA) ./files/rxinit/bank6.txt ./files/rxinit/bank3.txt $(1)/usr/share/g2425g-fibre/rxinit/
	$(INSTALL_DIR) $(1)/usr/share/g2425g-fibre/rxinit-b1
	$(INSTALL_DATA) ./files/rxinit-b1/bank6.txt ./files/rxinit-b1/bank3.txt $(1)/usr/share/g2425g-fibre/rxinit-b1/
	$(INSTALL_DIR) $(1)/lib/upgrade/keep.d
	$(INSTALL_DATA) ./files/g2425g-fibre.keep $(1)/lib/upgrade/keep.d/g2425g-gpon-onu
endef

$(eval $(call KernelPackage,g2425g-onu-optics))
$(eval $(call KernelPackage,g2425g-onu-optics-en7571))
$(eval $(call KernelPackage,g2425g-onu-phy))
$(eval $(call KernelPackage,g2425g-gpon-onu))
$(eval $(call BuildPackage,g2425g-gpon-onu))
