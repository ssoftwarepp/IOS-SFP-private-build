include $(THEOS)/makefiles/common.mk

ZX_PLATFORM_VER := $(shell grep '^Version:' ../control | awk '{print $$2}')

TOOL_NAME = iossfp-runner
iossfp-runner_ARCHS = arm64 arm64e
iossfp-runner_FILES = main.m SFBCrypto.m SFBExecutor.m CloudUpdater.m DeviceHealth.m
iossfp-runner_CFLAGS = -fobjc-arc -O2 -DNDEBUG -Wno-module-import-in-extern-c -DZX_PLATFORM_VERSION=\"$(ZX_PLATFORM_VER)\"
iossfp-runner_FRAMEWORKS = Foundation Security
iossfp-runner_LIBRARIES = z
iossfp-runner_CODESIGN_FLAGS = -Sentitlements.plist
iossfp-runner_INSTALL_PATH = /usr/libexec

include $(THEOS_MAKE_PATH)/tool.mk
