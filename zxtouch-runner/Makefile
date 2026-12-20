include $(THEOS)/makefiles/common.mk

ZX_PLATFORM_VER := $(shell grep '^Version:' ../control | awk '{print $$2}')

TOOL_NAME = zxtouch-runner
zxtouch-runner_ARCHS = arm64 arm64e
zxtouch-runner_FILES = main.m SFBCrypto.m SFBExecutor.m CloudUpdater.m
zxtouch-runner_CFLAGS = -fobjc-arc -O2 -DNDEBUG -Wno-module-import-in-extern-c -DZX_PLATFORM_VERSION=\"$(ZX_PLATFORM_VER)\"
zxtouch-runner_FRAMEWORKS = Foundation Security
zxtouch-runner_LIBRARIES = z
zxtouch-runner_INSTALL_PATH = /usr/libexec

include $(THEOS_MAKE_PATH)/tool.mk
