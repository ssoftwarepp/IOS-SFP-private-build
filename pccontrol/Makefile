include $(THEOS)/makefiles/common.mk

TWEAK_NAME = pccontrol

pccontrol_FILES = Tweak.xm SocketServer.xm Touch.xm Screen.xm Task.xm DeviceControl.mm AccessibilityTree.xm MaskedTemplateMatch.mm PaddleOCRBridge.m Process.xm AlertBox.xm Common.xm Record.xm Play.xm ScriptSettings.xm Window.xm Popup.xm Toast.xm UIKeyboard.xm DeviceInfo.xm TouchIndicator/TouchIndicatorWindow.xm TouchIndicator/TouchIndicatorView.xm TouchIndicator/TouchIndicatorCoordinateView.xm TouchIndicator/TouchIndicatorViewList.xm ScriptPlayer.xm Runner.xm TextRecognization/VKOcrManager.xm TextRecognization/TextRecognizer.xm UpdateCache.xm ColorPicker.xm TemplateMatch.xm ScreenMatch.xm \
	../app/iossfp/RemoteDashboardServer.m \
	../app/iossfp/GCDWebServer/Core/GCDWebServerResponse.m \
	../app/iossfp/GCDWebServer/Core/GCDWebServerRequest.m \
	../app/iossfp/GCDWebServer/Core/GCDWebServerFunctions.m \
	../app/iossfp/GCDWebServer/Core/GCDWebServer.m \
	../app/iossfp/GCDWebServer/Core/GCDWebServerConnection.m \
	../app/iossfp/GCDWebServer/Responses/GCDWebServerErrorResponse.m \
	../app/iossfp/GCDWebServer/Responses/GCDWebServerFileResponse.m \
	../app/iossfp/GCDWebServer/Responses/GCDWebServerDataResponse.m \
	../app/iossfp/GCDWebServer/Responses/GCDWebServerStreamedResponse.m \
	../app/iossfp/GCDWebServer/Requests/GCDWebServerURLEncodedFormRequest.m \
	../app/iossfp/GCDWebServer/Requests/GCDWebServerMultiPartFormRequest.m \
	../app/iossfp/GCDWebServer/Requests/GCDWebServerDataRequest.m \
	../app/iossfp/GCDWebServer/Requests/GCDWebServerFileRequest.m
pccontrol_CFLAGS = -Wno-error -Wno-module-import-in-extern-c -fobjc-arc \
	-Wno-deprecated-declarations -Wno-unused-variable -Wno-unused-function \
	-Wno-format -Wno-return-type -Wno-incomplete-implementation \
	-Wno-unused-but-set-variable -Wno-macro-redefined -Wno-unicode-whitespace \
	-Wno-block-capture-autoreleasing -Wno-shadow-ivar -Wno-nonnull \
	-Wno-format-extra-args -DZX_DASHBOARD_SPRINGBOARD_SERVER=1 \
	-I../app/iossfp/GCDWebServer/Core \
	-I../app/iossfp/GCDWebServer/Responses \
	-I../app/iossfp/GCDWebServer/Requests
pccontrol_FRAMEWORKS = UIKit WebKit AssetsLibrary AVFoundation CoreMedia CoreVideo IOSurface IOMobileFramebuffer Accelerate MobileCoreServices Vision CoreImage ImageIO
pccontrol_ARCHS = arm64 arm64e

pccontrol_PRIVATE_FRAMEWORKS = IOKit
pccontrol_LIBRARIES = substrate
pccontrol_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "chown -R mobile:mobile /var/mobile/Library/IOS-SFP && killall -9 SpringBoard;"
