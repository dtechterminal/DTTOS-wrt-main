#
# EcoNet EN7571 optics, RECEIVE-ONLY, for boards with that chip in front of
# the EN7528 (Richerlink RH821GWV-DG). In no image: not selected by any config,
# and the RH821GWV-DG's DROP_PACKAGES leaves the name out. Tested there 2026-12-24.
# The GX Group MT41P (EN7523) has the same chip; not run there yet.
# It also takes the older EN7570, which no router has run yet: untested.
#
# The Nokia G-2425G has a UX3320 instead (package g2425g-gpon), which also
# has the bus driver and the optical frontend class used here.
#
# Findings, step by step plan and the lock on the transmitter:
# notes/research/en7570.md.
#
include $(TOPDIR)/rules.mk

PKG_NAME:=g2425g-optics-en7571
PKG_VERSION:=0.1
PKG_RELEASE:=6
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=Ankur Pandey <ankurpandeyvns@gmail.com>

include $(INCLUDE_DIR)/kernel.mk
include $(INCLUDE_DIR)/package.mk

define KernelPackage/g2425g-optics-en7571
  SUBMENU:=Other modules
  TITLE:=EN7571 and EN7570 optics, receive-only
  DEPENDS:=@(TARGET_econet||TARGET_airoha_en7523) +kmod-g2425g-sif-i2c +kmod-g2425g-optical-frontend +kmod-hwmon-core
  FILES:=$(PKG_BUILD_DIR)/src/en7571.ko
endef

define KernelPackage/g2425g-optics-en7571/description
 Optical frontend driver for the EcoNet EN7571 laser driver and receiver:
 chip ID, temperature, supply, RX power, loss of signal and the photodiode
 bias. It also takes the EN7570 (untested), whose laser it sets to no
 current. It has no code to send with and touches no GPIO. Not autoloaded.
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)/src
	$(CP) ./src/. $(PKG_BUILD_DIR)/src/
	$(CP) ../g2425g-gpon/src/include $(PKG_BUILD_DIR)/src/
endef

define Build/Compile
	+$(KERNEL_MAKE) M=$(PKG_BUILD_DIR)/src EN7571_ALLOW_LASER_TRANSMIT=n modules
endef

$(eval $(call KernelPackage,g2425g-optics-en7571))
