################################################################################
#
# piiod
#
################################################################################

PIIOD_VERSION = 087f190489061b754868e57f5ca7c395c39a9904
PIIOD_SITE = https://github.com/MUSTARDTIGERFPV/pluto-iiod/archive
PIIOD_SOURCE = $(PIIOD_VERSION).tar.gz
PIIOD_LICENSE = GPL-2.0-only
PIIOD_LICENSE_FILES = LICENSE

# libiio.so.0 is dlopen()ed at runtime, so there is no link-time dependency
define PIIOD_BUILD_CMDS
	cd $(@D)/piiod && \
	PATH="$(HOST_DIR)/bin:$$PATH" \
	cargo build --release --locked --target armv7-unknown-linux-gnueabihf \
		--config "target.armv7-unknown-linux-gnueabihf.linker=\"$(TARGET_CROSS)gcc\""
endef

define PIIOD_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 \
		$(@D)/piiod/target/armv7-unknown-linux-gnueabihf/release/piiod \
		$(TARGET_DIR)/usr/sbin/piiod
endef

define PIIOD_INSTALL_INIT_SYSV
	$(INSTALL) -D -m 0755 $(PIIOD_PKGDIR)/S24piiod $(TARGET_DIR)/etc/init.d/S24piiod
endef

$(eval $(generic-package))
