export TARGET = iphone:clang:latest:13.0
export ARCHS = arm64
export DEBUG = 0
include $(THEOS)/makefiles/common.mk

TOOL_NAME = iossfp-ocr-worker
PADDLE_DEPS ?= $(CURDIR)/../third_party/paddleocr/runtime/ios
iossfp-ocr-worker_FILES = main.mm ZXSharedFrameStore.mm PaddleOCR.mm TemplateMatchCV.mm ColorAnalyzeCV.mm ../third_party/paddleocr/clipper/clipper.cpp
iossfp-ocr-worker_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-error=nontrivial-memaccess -I$(PADDLE_DEPS)/include -I$(PADDLE_DEPS)/include/ncnn -I$(PADDLE_DEPS)/opencv/include/opencv4
iossfp-ocr-worker_CCFLAGS = -std=c++17 -fexceptions -fcxx-exceptions
iossfp-ocr-worker_FRAMEWORKS = Foundation CoreGraphics ImageIO
iossfp-ocr-worker_LIBRARIES = z
iossfp-ocr-worker_LDFLAGS = $(PADDLE_DEPS)/lib/libncnn.a $(PADDLE_DEPS)/opencv/lib/libopencv_imgproc.a $(PADDLE_DEPS)/opencv/lib/libopencv_core.a
iossfp-ocr-worker_CODESIGN_FLAGS = -Sentitlements.plist
iossfp-ocr-worker_INSTALL_PATH = /usr/libexec/iossfp
include $(THEOS_MAKE_PATH)/tool.mk
