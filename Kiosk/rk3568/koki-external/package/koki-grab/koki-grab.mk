################################################################################
#
# koki-grab
#
################################################################################

KOKI_GRAB_VERSION = 1.0
KOKI_GRAB_SITE = $(BR2_EXTERNAL_KOKI_PATH)/package/koki-grab/src
KOKI_GRAB_SITE_METHOD = local
KOKI_GRAB_LICENSE = MIT
KOKI_GRAB_DEPENDENCIES = libdrm host-pkgconf

define KOKI_GRAB_BUILD_CMDS
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_LDFLAGS) -Wall -Wextra \
		$$($(PKG_CONFIG_HOST_BINARY) --cflags libdrm) \
		-o $(@D)/koki-grab $(@D)/koki-grab.c \
		$$($(PKG_CONFIG_HOST_BINARY) --libs libdrm)
endef

define KOKI_GRAB_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/koki-grab $(TARGET_DIR)/usr/bin/koki-grab
endef

$(eval $(generic-package))
