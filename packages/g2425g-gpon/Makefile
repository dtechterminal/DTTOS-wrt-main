#
# Nokia G-2425G GPON, RECEIVE-ONLY bring-up (laser held off).
#
# Kernel modules, all out of tree and none autoloaded:
#   i2c-en7528-sif   SIF I2C master 0 @1fbf8000 (i2c-mt7621 + airoha caps)
#   optical_frontend optical frontend class + hwmon bridge
#   ux3320           UX3320 optics controller @0x51 (UX3320S0 on the G-2425G), read-only
#   bosa-rx          other optics chips @0x51 (GN25L98, M02180, ...), receive-only,
#                    untested
#   phy-airoha-xpon, phy-airoha-xpon-en7528   EN7528 PON PHY
#   phy-airoha-xpon-en7523   the same for the EN7523 (GX Group MT41P), has never
#                    received anything; replaces the en7528 and ux3320 modules
#   gpon-rxmon       downstream-only GPON MAC monitor, held at O2
# plus /usr/sbin/g2425g-gpon (manual load/unload/status), the rpcd
# ucode object cortex.gpon (status, read-only) and /etc/config/g2425g-gpon
# (an owner-typed ONU identity override, 0600; not used while RX-only).
#
# Source: the GPL-2.0-only drivers of
#   https://github.com/Sirherobrine23/airoha_kernel  branch airoha_all
#   commit 83fc64e197ba81758c38054245335d4d81ea7816 (2026-11-30)
#   drivers/i2c/busses/i2c-mt7621.c (GPL-2.0), drivers/net/optical/{core,
#   hwmon}.c, drivers/net/optical/ux/ux3320.c, drivers/phy/airoha/xpon/
#   {core,en7528}.c + xpon.h, include/linux/{optical_frontend.h,
#   phy/phy-airoha-xpon.h}; gpon-rxmon.c is new and takes its register
#   layout from drivers/net/ethernet/airoha/airoha_xpon.{c,h}.
# They are copied into src/ (the tree is a whole kernel) and changed for
# the RX-only build: g2425g_rx_only.h defines G2425G_GPON_RX_ONLY and every
# file includes it; the TX paths are removed or return -EPERM. Audit and
# procedure: notes/research/gpon.md, "RX-only bring-up log".
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-gpon
PKG_VERSION:=0.1
PKG_RELEASE:=17
PKG_LICENSE:=GPL-2.0-only GPL-2.0
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

# where the modules are built: their exports go to the packages that depend on
# them (the optics drivers use optical_frontend.ko)
PKG_EXTMOD_SUBDIRS:=src

include $(INCLUDE_DIR)/kernel.mk
include $(INCLUDE_DIR)/package.mk

# the modules for the PHY's backend and the optics differ per chip
GPON_TARGETS:=@(TARGET_econet||TARGET_airoha_en7523)
GPON_PHY_CHIP:=$(if $(CONFIG_TARGET_airoha_en7523),en7523,en7528)

define KernelPackage/g2425g-sif-i2c
  SUBMENU:=Other modules
  TITLE:=EN7528 SIF I2C master (G-2425G optics bus)
  DEPENDS:=$(GPON_TARGETS) +kmod-i2c-core
  FILES:=$(PKG_BUILD_DIR)/src/i2c-en7528-sif.ko
endef

define KernelPackage/g2425g-sif-i2c/description
 I2C master 0 of the SIF block in the EcoNet EN7528 and Airoha EN7523, which
 carries the optics controller. Not autoloaded.
endef

define KernelPackage/g2425g-optical-frontend
  SUBMENU:=Other modules
  TITLE:=Optical frontend class (GPON optics drivers)
  DEPENDS:=$(GPON_TARGETS) +kmod-hwmon-core
  FILES:=$(PKG_BUILD_DIR)/src/optical_frontend.ko
endef

define KernelPackage/g2425g-optical-frontend/description
 What the optics drivers (UX3320, EN7571) register with and the PON PHY and
 MAC drivers read them through. Not autoloaded.
endef

define KernelPackage/g2425g-optics
  SUBMENU:=Other modules
  TITLE:=Optics, read-only (G-2425G GPON RX-only)
  DEPENDS:=@TARGET_econet +kmod-g2425g-sif-i2c +kmod-g2425g-optical-frontend +kmod-hwmon-core
  FILES:= \
	$(PKG_BUILD_DIR)/src/ux3320.ko \
	$(PKG_BUILD_DIR)/src/bosa-rx.ko
endef

define KernelPackage/g2425g-optics/description
 A read-only UX3320 driver (B1 or S0): chip ID, DDM
 (temperature, supply, RX power), LOS and TX-disable state. Its only writes
 are the bank selector, the stock soft-TX-disable value 0x42 for 0x6e, and
 (rx_init) the receive-side volatile registers: the bank 6 APD table and
 non-TX bank 3 device settings. No laser calibration, no bias/modulation
 LUT, no NVM; it cannot enable the laser.
 bosa-rx is for units with another chip (GN25L98, GN28L95, M02180, M02181C): it
 holds the laser off, sets the receiver up where the chip does not do it itself,
 and reads the light level. It has not run on a real unit yet. Neither is
 autoloaded.
endef

define KernelPackage/g2425g-pon-phy
  SUBMENU:=Other modules
  TITLE:=EN7528/EN7523 PON PHY, receive-only
  DEPENDS:=$(GPON_TARGETS)
  FILES:= \
	$(PKG_BUILD_DIR)/src/phy-airoha-xpon.ko \
	$(PKG_BUILD_DIR)/src/phy-airoha-xpon-$(GPON_PHY_CHIP).ko
endef

define KernelPackage/g2425g-pon-phy/description
 EN7528 or EN7523 digital GPON PHY (downstream CDR/framing, LOS, counters). Upstream
 burst framing, TX calibration and TX enable are not built. Not
 autoloaded.
endef

define KernelPackage/g2425g-gpon-rxmon
  SUBMENU:=Other modules
  TITLE:=EN7528/EN7523 GPON MAC receive-only monitor
  DEPENDS:=+kmod-g2425g-pon-phy +kmod-g2425g-optical-frontend +TARGET_econet:kmod-g2425g-optics
  FILES:=$(PKG_BUILD_DIR)/src/gpon-rxmon.ko
endef

define KernelPackage/g2425g-gpon-rxmon/description
 Holds the GPON MAC at O2 and reports downstream sync, frame counters and
 PLOAM message types/counts. No upstream code; halts on any sign of TX.
 Not autoloaded.
endef

define Package/g2425g-gpon
  SECTION:=utils
  CATEGORY:=Utilities
  TITLE:=Nokia G-2425G GPON RX-only tools and cortex.gpon status
  DEPENDS:=@TARGET_econet +rpcd-mod-ucode
  PKGARCH:=all
endef

define Package/g2425g-gpon/description
 /usr/sbin/g2425g-gpon loads the RX-only GPON modules by hand and prints
 their status; the rpcd ucode object cortex.gpon (method status) reports
 RX power, temperature, supply, LOS, sync and ONU state read-only.
 /etc/config/g2425g-gpon holds an optional ONU identity override
 (serial number, PLOAM password or registration ID, LOID) typed in by
 the owner, for registration once upstream exists.
endef

define Package/g2425g-gpon/conffiles
/etc/config/g2425g-gpon
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./src $(PKG_BUILD_DIR)/
endef

define Build/Compile
	+$(KERNEL_MAKE) M=$(PKG_BUILD_DIR)/src modules
endef

define Package/g2425g-gpon/install
	$(INSTALL_DIR) $(1)/usr/sbin $(1)/usr/share/rpcd/ucode $(1)/usr/share/rpcd/acl.d $(1)/etc/config
	$(INSTALL_CONF) ./files/g2425g-gpon.config $(1)/etc/config/g2425g-gpon
	$(INSTALL_BIN) ./files/g2425g-gpon.sh $(1)/usr/sbin/g2425g-gpon
	$(INSTALL_DIR) $(1)/lib/g2425g
	$(INSTALL_DATA) ./files/gpon.sh ./files/gpon-rh821gwv.sh $(1)/lib/g2425g/
	$(INSTALL_DATA) ./files/cortex-gpon.uc $(1)/usr/share/rpcd/ucode/cortex-gpon.uc
	$(INSTALL_DATA) ./files/cortex-gpon.acl.json $(1)/usr/share/rpcd/acl.d/cortex-gpon.json
endef

define Package/g2425g-gpon/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
chmod 0600 /etc/config/g2425g-gpon
exit 0
endef

$(eval $(call KernelPackage,g2425g-sif-i2c))
$(eval $(call KernelPackage,g2425g-optical-frontend))
$(eval $(call KernelPackage,g2425g-optics))
$(eval $(call KernelPackage,g2425g-pon-phy))
$(eval $(call KernelPackage,g2425g-gpon-rxmon))
$(eval $(call BuildPackage,g2425g-gpon))
