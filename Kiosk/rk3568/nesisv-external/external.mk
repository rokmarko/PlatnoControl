# include $(sort $(wildcard $(BR2_EXTERNAL_NESISV_PATH)/package/*/*.mk))

# Hook to install custom DTS files for Nesis V
define NESISV_LINUX_INSTALL_DTS
	$(BR2_EXTERNAL_NESISV_PATH)/board/nesisv/linux-post-patch.sh $(LINUX_DIR)
endef
LINUX_POST_PATCH_HOOKS += NESISV_LINUX_INSTALL_DTS

