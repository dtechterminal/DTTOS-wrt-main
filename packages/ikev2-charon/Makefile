#
# ikev2-charon: strongSwan's IKEv2 daemon with the few parts the IKEv2 VPN of
# the web UI needs (luci-cortex cortex-ikev2), in one piece: the certificates
# and ciphers come from the OpenSSL that is in the image already, the kernel
# does the encryption. OpenWrt's own strongswan packages bring iptables, old
# ciphers and a service of their own. Version and checksum are theirs, so a new
# one comes with the package feed. Nothing here starts anything.
#
include $(TOPDIR)/rules.mk

STRONGSWAN_MK:=$(TOPDIR)/feeds/packages/net/strongswan/Makefile
strongswan=$(shell sed -n 's/^$(1):=//p' $(STRONGSWAN_MK) 2>/dev/null)

PKG_NAME:=ikev2-charon
PKG_VERSION:=$(or $(call strongswan,PKG_VERSION),0)
PKG_RELEASE:=1

PKG_SOURCE:=strongswan-$(PKG_VERSION).tar.bz2
PKG_SOURCE_URL:=https://download.strongswan.org/ https://download2.strongswan.org/
PKG_HASH:=$(call strongswan,PKG_HASH)
PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)/strongswan-$(PKG_VERSION)

PKG_LICENSE:=GPL-2.0-or-later
PKG_LICENSE_FILES:=COPYING LICENSE
PKG_CPE_ID:=cpe:/a:strongswan:strongswan
PKG_BUILD_PARALLEL:=1

include $(INCLUDE_DIR)/package.mk

define Package/ikev2-charon
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=VPN
  TITLE:=IKEv2 daemon (strongSwan) for the Cortex UI
  URL:=https://www.strongswan.org/
  DEPENDS:=+kmod-ikev2 +libopenssl
  CONFLICTS:=strongswan
endef

define Package/ikev2-charon/description
 strongSwan's charon and swanctl, only for IKEv2 with certificates. The web UI
 (cortex-ikev2) writes their settings and starts them when somebody has set up
 the IKEv2 VPN.
endef

# what is in it; everything else of strongSwan stays out
CONFIGURE_ARGS += \
	--disable-defaults --disable-static --enable-monolithic --disable-compsigs \
	--enable-charon --enable-ikev2 --enable-vici --enable-swanctl \
	--enable-openssl --enable-pem --enable-random --enable-nonce \
	--enable-kernel-netlink --enable-socket-default \
	--with-ipsecdir=/usr/lib/ipsec --with-piddir=/var/run \
	--with-random-device=/dev/random --with-urandom-device=/dev/urandom \
	--with-systemdsystemunitdir=no

TARGET_CFLAGS += -ffunction-sections -fdata-sections
TARGET_LDFLAGS += -Wl,--gc-sections

define Package/ikev2-charon/install
	$(INSTALL_DIR) $(1)/usr/lib/ipsec $(1)/usr/sbin
	$(CP) $(PKG_INSTALL_DIR)/usr/lib/ipsec/lib{strongswan,charon,vici}.so.* $(1)/usr/lib/ipsec/
	$(INSTALL_BIN) $(PKG_INSTALL_DIR)/usr/lib/ipsec/charon $(1)/usr/lib/ipsec/charon
	$(INSTALL_BIN) $(PKG_INSTALL_DIR)/usr/sbin/swanctl $(1)/usr/sbin/swanctl
endef

PKG_INSTALL:=1

$(eval $(call BuildPackage,ikev2-charon))
