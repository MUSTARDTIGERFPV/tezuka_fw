################################################################################
#
# plmgrd
#
################################################################################

PLMGRD_VERSION = 1.0
PLMGRD_SITE_METHOD = local
PLMGRD_SITE = $(BR2_EXTERNAL_PLUTOSDR_PATH)/app/plmgrd
PLMGRD_LICENSE = GPL-2.0-only

define PLMGRD_BUILD_CMDS
	$(TARGET_MAKE_ENV) $(MAKE) $(TARGET_CONFIGURE_OPTS) -C $(@D)
endef

define PLMGRD_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/plmgrd $(TARGET_DIR)/usr/sbin/plmgrd
	$(INSTALL) -D -m 0755 $(@D)/plctl $(TARGET_DIR)/usr/bin/plctl
endef

define PLMGRD_INSTALL_INIT_SYSV
	$(INSTALL) -D -m 0755 $(PLMGRD_PKGDIR)/S26plmgrd $(TARGET_DIR)/etc/init.d/S26plmgrd
endef

$(eval $(generic-package))
