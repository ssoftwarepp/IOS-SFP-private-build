include $(THEOS)/makefiles/common.mk

TOOL_NAME = iossfpb
iossfpb_ARCHS = arm64 arm64e

iossfpb_FILES = main.mm
iossfpb_CFLAGS = -fobjc-arc -Wno-error -Wno-module-import-in-extern-c -O2 -DNDEBUG \
	-Wno-unused-variable -Wno-return-type
iossfpb_FRAMEWORKS = Foundation
iossfpb_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tool.mk
