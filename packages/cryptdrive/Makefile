#
# cryptdrive: encrypted USB drives (LUKS2) for the web UI (luci-cortex
# cortex-crypt). One program with the few parts it needs of libcryptsetup and
# libdevmapper inside; JSON and ciphers come from libraries the image has
# already. OpenWrt's own cryptsetup brings LVM and four programs more. Versions
# and checksums are those of OpenWrt's package feed, so new ones come with it.
# Nothing here starts anything.
#
include $(TOPDIR)/rules.mk

CRYPTSETUP_MK:=$(TOPDIR)/feeds/packages/utils/cryptsetup/Makefile
LVM2_MK:=$(TOPDIR)/feeds/packages/utils/lvm2/Makefile
of=$(shell sed -n 's/^$(2):=//p' $(1) 2>/dev/null)

PKG_NAME:=cryptdrive
PKG_VERSION:=$(or $(call of,$(CRYPTSETUP_MK),PKG_VERSION),0)
PKG_RELEASE:=2

PKG_SOURCE:=cryptsetup-$(PKG_VERSION).tar.xz
PKG_SOURCE_URL:=@KERNEL/linux/utils/cryptsetup/v$(subst $(space),.,$(wordlist 1,2,$(subst .,$(space),$(PKG_VERSION))))
PKG_HASH:=$(call of,$(CRYPTSETUP_MK),PKG_HASH)
PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)/cryptsetup-$(PKG_VERSION)

LVM2_VERSION:=$(or $(call of,$(LVM2_MK),PKG_VERSION),0)
LVM2_SOURCE:=LVM2.$(LVM2_VERSION).tgz
LVM2_DIR:=$(BUILD_DIR)/$(PKG_NAME)/LVM2.$(LVM2_VERSION)

PKG_LICENSE:=GPL-2.0-or-later LGPL-2.1-or-later
PKG_LICENSE_FILES:=COPYING COPYING.LGPL
PKG_CPE_ID:=cpe:/a:cryptsetup_project:cryptsetup
PKG_BUILD_PARALLEL:=1
PKG_INSTALL:=0

include $(INCLUDE_DIR)/package.mk

define Download/lvm2
  FILE:=$(LVM2_SOURCE)
  URL:=https://sourceware.org/pub/lvm2 https://www.mirrorservice.org/sites/sourceware.org/pub/lvm2
  HASH:=$(call of,$(LVM2_MK),PKG_HASH)
endef
$(eval $(call Download,lvm2))

define Package/cryptdrive
  SECTION:=utils
  CATEGORY:=Utilities
  SUBMENU:=Encryption
  TITLE:=Encrypted USB drives (LUKS2) for the Cortex UI
  URL:=https://gitlab.com/cryptsetup/cryptsetup/
  DEPENDS:=+kmod-cryptdrive +libopenssl +libjson-c +libuuid
endef

define Package/cryptdrive/description
 Makes, opens and closes encrypted USB drives (LUKS2) and changes their
 password. The web UI (cortex-crypt) calls it. Passwords are read from standard
 input only.
endef

define Build/Prepare
	$(call Build/Prepare/Default)
	$(TAR) -C $(BUILD_DIR)/$(PKG_NAME) -xzf $(DL_DIR)/$(LVM2_SOURCE)
endef

# device-mapper alone, without udev: there is none
define Build/Configure
	(cd $(LVM2_DIR); $(TARGET_CONFIGURE_OPTS) CFLAGS="$(TARGET_CFLAGS)" ac_cv_func_malloc_0_nonnull=yes ac_cv_func_realloc_0_nonnull=yes \
		./configure $(CONFIGURE_ARGS) --enable-static_link --disable-selinux --disable-udev_sync --disable-udev_rules \
			--disable-readline --disable-blkid_wiping --with-thin=none --with-cache=none --with-vdo=none --with-writecache=none --with-integrity=none)
	+$(MAKE) $(PKG_JOBS) -C $(LVM2_DIR)/libdm CC="$(TARGET_CC)" AR="$(TARGET_AR)" ioctl/libdevmapper.a
	mkdir -p $(PKG_BUILD_DIR)/static && $(TARGET_AR) rc $(PKG_BUILD_DIR)/static/libpopt.a && $(CP) $(LVM2_DIR)/libdm/ioctl/libdevmapper.a $(PKG_BUILD_DIR)/static/
	# OpenWrt's OpenSSL names Argon2 in its header and is built without it: take cryptsetup's own
	$(call Build/Configure/Default, \
		--disable-shared --enable-static --disable-nls --disable-blkid --disable-udev --disable-asciidoc \
		--disable-cryptsetup --disable-veritysetup --disable-integritysetup --disable-ssh-token --disable-external-tokens \
		--with-crypto_backend=openssl --enable-internal-argon2 --with-tmpfilesdir=no, \
		$(CONFIGURE_VARS) ac_cv_have_decl_OSSL_KDF_PARAM_ARGON2_VERSION=no LIBS="-lm -lpthread")
endef

define Build/Compile
	grep -q '^#define USE_INTERNAL_ARGON2 1' $(PKG_BUILD_DIR)/config.h || { echo 'cryptdrive: no Argon2, so no drive could be encrypted' >&2; exit 1; }
	+$(MAKE) $(PKG_JOBS) -C $(PKG_BUILD_DIR) libcryptsetup.la
	$(TARGET_CC) $(TARGET_CPPFLAGS) $(TARGET_CFLAGS) -Wall -I$(PKG_BUILD_DIR)/lib -o $(PKG_BUILD_DIR)/cryptdrive ./src/cryptdrive.c \
		$(TARGET_LDFLAGS) -Wl,--gc-sections $(PKG_BUILD_DIR)/.libs/libcryptsetup.a -ldevmapper \
		-ljson-c -luuid -lcrypto -lm -lpthread
endef

# what is linked in. Only cryptsetup's programs use popt, and none is built: an empty library will do
TARGET_LDFLAGS += -L$(PKG_BUILD_DIR)/static
CONFIGURE_VARS += ac_cv_lib_popt_poptConfigFileToString=yes ac_cv_header_popt_h=yes
TARGET_CPPFLAGS += -I$(LVM2_DIR)/libdm
TARGET_CFLAGS += -ffunction-sections -fdata-sections

define Package/cryptdrive/install
	$(INSTALL_DIR) $(1)/usr/libexec
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/cryptdrive $(1)/usr/libexec/cryptdrive
endef

$(eval $(call BuildPackage,cryptdrive))
