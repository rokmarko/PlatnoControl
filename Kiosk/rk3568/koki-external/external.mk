# include $(sort $(wildcard $(BR2_EXTERNAL_KOKI_PATH)/package/*/*.mk))

# WebKit: one compile job can take 3-5 GB (unified sources), and Buildroot's
# default -j$(nproc+1) ran a 96 GB build host out of memory. Cap ninja's job
# count for wpewebkit only; the args after "--" go to ninja, whose last -j wins.
WPEWEBKIT_BUILD_OPTS += -- -j32
