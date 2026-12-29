#include "Task.h"
#include <roothide.h>
#include "Touch.h"
#include <mach/mach_time.h>
#include "ColorPicker.h"
#include "ScreenMatch.h"
#include "Process.h"
#include "AlertBox.h"
#include "Record.h"
#include "Play.h"
#include "SocketServer.h"
#include "Toast.h"
#include "Common.h"
#include "UIKeyboard.h"
#include "DeviceInfo.h"
#include "TouchIndicator/TouchIndicatorWindow.h"
#import <mach/mach.h>
#import <dlfcn.h>
#import <signal.h>
#import <errno.h>
#include <Foundation/NSDistributedNotificationCenter.h>
#include <TextRecognization/TextRecognizer.h>
#include "UpdateCache.h"
#include "Screen.h"
#include "Runner.h"
#include "AccessibilityTree.h"
#include "MaskedTemplateMatch.h"
#import "PaddleOCRBridge.h"
#import "ScriptSettings.h"
#import "DeviceControl.h"
#import <time.h>
#import <math.h>

extern CFRunLoopRef recordRunLoop;

static NSData *zxCaptureScreenPNGData(NSString **error) {
    CGImageRef screenshot = NULL;
    @try {
        screenshot = [Screen createScreenShotCGImageRef];
        if (!screenshot) {
            if (error) *error = @"Unable to capture screenshot";
            return nil;
        }
        UIImageOrientation imageOrientation = UIImageOrientationUp;
        int screenOrientation = [Screen getScreenOrientation];
        if (screenOrientation == 4) {
            imageOrientation = UIImageOrientationRight;
        } else if (screenOrientation == 3) {
            imageOrientation = UIImageOrientationLeft;
        } else if (screenOrientation == 2) {
            imageOrientation = UIImageOrientationDown;
        }
        UIImage *image = [UIImage imageWithCGImage:screenshot
                                             scale:[Screen getScale]
                                       orientation:imageOrientation];
        if (image && imageOrientation != UIImageOrientationUp) {
            CGFloat scale = [Screen getScale];
            CGSize orientedSize = CGSizeMake(CGImageGetWidth(screenshot) / scale,
                                             CGImageGetHeight(screenshot) / scale);
            if (imageOrientation == UIImageOrientationLeft ||
                imageOrientation == UIImageOrientationRight) {
                orientedSize = CGSizeMake(orientedSize.height, orientedSize.width);
            }
            UIGraphicsBeginImageContextWithOptions(orientedSize, YES, scale);
            [image drawInRect:CGRectMake(0, 0, orientedSize.width, orientedSize.height)];
            UIImage *orientedImage = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
            image = orientedImage;
        }
        NSData *pngData = image ? UIImagePNGRepresentation(image) : nil;
        if (!pngData || [pngData length] == 0) {
            if (error) *error = @"Unable to encode screenshot as PNG";
            return nil;
        }
        return pngData;
    }
    @catch (NSException *exception) {
        NSLog(@"com.iossfp.springboard: Screenshot capture failed: %@", exception.reason);
        if (error) *error = @"Unable to capture screenshot";
        return nil;
    }
    @finally {
        if (screenshot) {
            CGImageRelease(screenshot);
        }
    }
}

static void zxReplyJSON(id object, CFWriteStreamRef stream) {
    NSData *body = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    if (!body) {
        notifyClient((UInt8 *)"-1;;Unable to encode response\r\n", stream);
        return;
    }
    NSData *header = [[NSString stringWithFormat:@"0;;application/json;;%lu\r\n",
        (unsigned long)body.length] dataUsingEncoding:NSUTF8StringEncoding];
    if (notifyClientData((const UInt8 *)header.bytes, (CFIndex)header.length, stream) == 0)
        notifyClientData((const UInt8 *)body.bytes, (CFIndex)body.length, stream);
}

static double zxTaskMonotonicSeconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec + now.tv_nsec / 1000000000.0;
}

typedef NS_ENUM(NSInteger, ZXPasteboardResult) {
    ZXPasteboardResultCancelled,
    ZXPasteboardResultCompleted,
    ZXPasteboardResultStartedUnknown,
    ZXPasteboardResultFailed
};

static ZXPasteboardResult zxAccessPasteboard(void (^operation)(void)) {
    ZXSocketClientClosedCheck clientClosed = zxSocketCurrentRequestClosedCheck();
    if (clientClosed()) return ZXPasteboardResultCancelled;
    if ([NSProcessInfo processInfo].operatingSystemVersion.majorVersion >= 16) {
        static dispatch_queue_t queue;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ queue = dispatch_queue_create("com.iossfp.app.pasteboard", DISPATCH_QUEUE_SERIAL); });
        dispatch_semaphore_t finished = dispatch_semaphore_create(0);
        volatile int32_t *requestState = (volatile int32_t *)calloc(3, sizeof(*requestState));
        if (!requestState) return ZXPasteboardResultCancelled;
        requestState[1] = 2;
        dispatch_async(queue, ^{
            @try {
                if (__sync_bool_compare_and_swap(&requestState[0], 0, 1) && !clientClosed()) {
                    operation();
                    requestState[2] = 1;
                }
            } @catch (NSException *exception) {
                requestState[2] = -1;
                NSLog(@"IOS-SFP pasteboard operation failed: %@", exception.reason);
            } @finally {
                dispatch_semaphore_signal(finished);
                if (__sync_sub_and_fetch(&requestState[1], 1) == 0) free((void *)requestState);
            }
        });
        BOOL completed = dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0;
        if (!completed && !__sync_bool_compare_and_swap(&requestState[0], 0, 2))
            completed = dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0;
        ZXPasteboardResult result = completed ?
            (requestState[2] == 1 ? ZXPasteboardResultCompleted :
             requestState[2] == -1 ? ZXPasteboardResultFailed : ZXPasteboardResultCancelled) :
            (__sync_add_and_fetch(&requestState[0], 0) == 2 ? ZXPasteboardResultCancelled : ZXPasteboardResultStartedUnknown);
        if (__sync_sub_and_fetch(&requestState[1], 1) == 0) free((void *)requestState);
        return result;
    }
    __block ZXPasteboardResult result = ZXPasteboardResultCancelled;
    void (^run)(void) = ^{
        if (clientClosed()) return;
        @try {
            operation();
            result = ZXPasteboardResultCompleted;
        } @catch (NSException *exception) {
            result = ZXPasteboardResultFailed;
            NSLog(@"IOS-SFP pasteboard operation failed: %@", exception.reason);
        }
    };
    if ([NSThread isMainThread]) {
        run();
    } else {
        double submittedAt = zxTaskMonotonicSeconds();
        __block double enteredAt = 0;
        dispatch_sync(dispatch_get_main_queue(), ^{
            enteredAt = zxTaskMonotonicSeconds();
            run();
        });
        double waitSeconds = enteredAt - submittedAt;
        if (waitSeconds > 1.0)
            zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP mainQueue pasteboard wait=%.3fs", waitSeconds]);
    }
    return result;
}

static NSString *zxBundleIDFromRequest(UInt8 *data) {
    NSString *identifier = [NSString stringWithUTF8String:(const char *)data];
    if (!identifier.length || [identifier rangeOfString:@";;"].location != NSNotFound ||
        [identifier rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound)
        return nil;
    return identifier;
}

static BOOL zxSendKeyEvent(IOHIDEventSystemClientRef client, uint16_t page, uint16_t usage, BOOL down) {
    IOHIDEventRef event = IOHIDEventCreateKeyboardEvent(kCFAllocatorDefault, mach_absolute_time(),
                                                        page, usage, down, 0);
    if (!event) return NO;
    IOHIDEventSetIntegerValue(event, 4, 1);
    IOHIDEventSetSenderID(event, 0x8000000817319372ULL);
    IOHIDEventSystemClientDispatchEvent(client, event);
    CFRelease(event);
    return YES;
}

static BOOL zxPressKey(NSString *key, NSUInteger durationMs) {
    static dispatch_queue_t keyQueue;
    static IOHIDEventSystemClientRef hidClient;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keyQueue = dispatch_queue_create("com.iossfp.app.keys", DISPATCH_QUEUE_SERIAL);
        hidClient = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    });
    NSDictionary<NSString *, NSNumber *> *keys = @{
        @"enter": @40, @"return": @40, @"tab": @43, @"delete": @76, @"del": @76,
        @"backspace": @42, @"space": @44, @"up": @82, @"down": @81,
        @"left": @80, @"right": @79, @"home": @64, @"power": @48,
        @"volume_up": @233, @"volume_down": @234, @"mute": @226
    };
    NSString *name = key.lowercaseString;
    NSNumber *usage = keys[name];
    if (!usage || !hidClient) return NO;
    BOOL isConsumer = ([name isEqualToString:@"home"] || [name isEqualToString:@"power"] ||
                       [name isEqualToString:@"volume_up"] || [name isEqualToString:@"volume_down"] ||
                       [name isEqualToString:@"mute"]);
    uint16_t page = isConsumer ? 0x0c : 0x07;
    __block BOOL success = NO;
    dispatch_sync(keyQueue, ^{
        BOOL pressed = zxSendKeyEvent(hidClient, page, usage.unsignedShortValue, YES);
        if (pressed) usleep((useconds_t)(durationMs * 1000));
        BOOL released = pressed && zxSendKeyEvent(hidClient, page, usage.unsignedShortValue, NO);
        success = pressed && released;
    });
    if (!success && [name isEqualToString:@"home"]) {
        success = zxSimulateHomeButtonFallback();
    }
    return success;
}

static void zxReplyError(NSError *error, CFWriteStreamRef stream) {
    NSString *detail = error.localizedDescription ?: @"Application operation failed";
    NSString *reply = [NSString stringWithFormat:@"-1;;%@\r\n", detail];
    notifyClient((UInt8 *)reply.UTF8String, stream);
}

/*
get task type
*/
static int getTaskType(UInt8* dataArray)
{
	int taskType = 0;
	for (int i = 0; i <= 1; i++)
	{
		taskType += (dataArray[i] - '0')*pow(10, 1-i);
	}
	return taskType;
}

/**
Process Task
*/
void processTask(UInt8 *buff, CFWriteStreamRef writeStreamRef)
{
    //NSLog(@"### com.iossfp.springboard: task type: %d. Data: %s", getTaskType(buff), buff);
    UInt8 *eventData = buff + 0x2;
    int taskType = getTaskType(buff);

    //for touching
    if (taskType == TASK_PERFORM_TOUCH)
    {
        @autoreleasepool{
            performTouchFromRawData(eventData);
        }
    }
    else if (taskType == TASK_PROCESS_BRING_FOREGROUND) //bring to foreground
    {
        @autoreleasepool{   
            int launchStatus = switchProcessForegroundFromRawData(eventData);
            if (launchStatus != 0)
            {
                NSString *reply = [NSString stringWithFormat:@"-1;;Launch application failed (status=%d)\r\n", launchStatus];
                notifyClient((UInt8 *)reply.UTF8String, writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)"0\r\n", writeStreamRef); 
            }
        }
    }
    else if (taskType == TASK_SHOW_ALERT_BOX)
    {
        @autoreleasepool{   
            NSError *err = nil;
            showAlertBoxFromRawData(eventData, &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)"0\r\n", writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_USLEEP)
    {
        if (writeStreamRef)
        {
            int usleepTime = 0;
            @try{
                usleepTime = atoi((char*)eventData);
            }
            @catch (NSException *exception) {
                NSLog(@"com.iossfp.springboard: Debug: %@", exception.reason);
                return;
            }
            //NSLog(@"com.iossfp.springboard: sleep %d microseconds", usleepTime);
            usleep(usleepTime);
            notifyClient((UInt8*)"0;;Sleep ends\r\n", writeStreamRef); 
        }
        else
        {
            int usleepTime = 0;

            @try{
                usleepTime = atoi((char*)eventData);
            }
            @catch (NSException *exception) {
                NSLog(@"com.iossfp.springboard: Debug: %@", exception.reason);
                return;
            }
            //NSLog(@"com.iossfp.springboard: sleep %d microseconds", usleepTime);
            usleep(usleepTime);
        }

    }
    else if (taskType == TASK_RUN_SHELL)
    {
        @autoreleasepool{
            system2([[NSString stringWithFormat:@"%@ -c \"%s\"", jbroot(@"/bin/sh"), eventData] UTF8String], NULL, NULL);
            notifyClient((UInt8*)"0\r\n", writeStreamRef);
        }
    }
    else if (taskType == TASK_TOUCH_RECORDING_START)
    {
        @autoreleasepool {
            NSError *err = nil;
            startRecording(writeStreamRef, &err);    
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)"0\r\n", writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_TOUCH_RECORDING_STOP)
    {
        @autoreleasepool {
            stopRecording(); 
            notifyClient((UInt8*)"0\r\n", writeStreamRef); 
        }
    }
    else if (taskType == TASK_PLAY_SCRIPT)
    {
        @autoreleasepool {
            NSError *err = nil;
            playScript((UInt8*)eventData, &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)"0\r\n", writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_PLAY_SCRIPT_FORCE_STOP)
    {
        @autoreleasepool {
            NSError *err = nil;
            stopScriptPlaying(&err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)"0\r\n", writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_TEMPLATE_MATCH)
    {
        @autoreleasepool {
            NSError *err = nil;
            CGRect result = screenMatchFromRawData(eventData, &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)[[NSString stringWithFormat:@"0;;%.2f;;%.2f;;%.2f;;%.2f\r\n",
                    result.origin.x, result.origin.y, result.size.width, result.size.height] UTF8String], writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_SHOW_TOAST)
    {
        @autoreleasepool {
            NSError *err = nil;
            showToastFromRawData(eventData, &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)"0\r\n", writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_COLOR_PICKER)
    {
        @autoreleasepool {
            NSError *err = nil;
            NSDictionary *result = getRGBFromRawData(eventData, &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)[[NSString stringWithFormat:@"0;;%@;;%@;;%@\r\n",
                    result[@"red"], result[@"green"], result[@"blue"]] UTF8String], writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_TEXT_INPUT)
    {
        @autoreleasepool {
            NSError *err = nil;
            NSString *result = inputTextFromRawData(eventData,  &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)[[NSString stringWithFormat:@"0;;%@\r\n", result] UTF8String], writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_GET_DEVICE_INFO)
    {
        @autoreleasepool {
            if (strcmp((const char *)eventData, "33") == 0) {
                NSDictionary *snapshot = zxDeviceDashboardSnapshot();
                if (snapshot) zxReplyJSON(snapshot, writeStreamRef);
                else notifyClient((UInt8 *)"-1;;Dashboard snapshot cancelled or unavailable\r\n", writeStreamRef);
                return;
            }
            NSError *err = nil;
            NSString *deviceInfo = getDeviceInfoFromRawData(eventData,  &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)[[NSString stringWithFormat:@"0;;%@\r\n", deviceInfo] UTF8String], writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_TOUCH_INDICATOR)
    {
        @autoreleasepool {
            NSError *err = nil;
            handleTouchIndicatorTaskWithRawData(eventData, &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)"0\r\n", writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_TEXT_RECOGNIZER)
    {
        @autoreleasepool {
            NSError *err = nil;
            NSString *text = performTextRecognizerTextFromRawData(eventData,  &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)[[NSString stringWithFormat:@"0;;%@\r\n", text] UTF8String], writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_COLOR_SEARCHER)
    {
        @autoreleasepool {
            NSError *err = nil;
            NSString *result = searchRGBFromRawData(eventData, &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)[[NSString stringWithFormat:@"0;;%@\r\n", result] UTF8String], writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_PROMPT_INPUT)
    {
        @autoreleasepool {
            NSError *err = nil;
            NSString *result = promptInputFromRawData(eventData, &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                result = [[result stringByReplacingOccurrencesOfString:@"\r" withString:@" "] stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
                notifyClient((UInt8*)[[NSString stringWithFormat:@"0;;%@\r\n", result] UTF8String], writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_MASKED_TEMPLATE_MATCH || taskType == TASK_ACCESSIBILITY_AT_POINT)
    {
        @autoreleasepool {
            if (!writeStreamRef) return;
            NSData *encoded = [[NSData alloc] initWithBase64EncodedString:
                [NSString stringWithUTF8String:(char *)eventData] options:0];
            NSDictionary *request = encoded ? [NSJSONSerialization JSONObjectWithData:encoded options:0 error:nil] : nil;
            if (![request isKindOfClass:[NSDictionary class]]) {
                notifyClient((UInt8 *)"-1;;Invalid JSON request\r\n", writeStreamRef);
                return;
            }
            NSError *error = nil;
            NSData *result = nil;
            if (taskType == TASK_MASKED_TEMPLATE_MATCH) {
                result = zxMaskedTemplateMatches(request, &error);
            } else if ([request[@"x"] isKindOfClass:[NSNumber class]] &&
                       [request[@"y"] isKindOfClass:[NSNumber class]]) {
                double reqX = [request[@"x"] doubleValue];
                double reqY = [request[@"y"] doubleValue];
                NSString *coordUnit = [request[@"coordUnit"] isKindOfClass:[NSString class]] ? request[@"coordUnit"] : @"logical";
                if (![coordUnit isEqualToString:@"logical"] && ![coordUnit isEqualToString:@"physical"]) {
                    error = [NSError errorWithDomain:@"IOSSFPAXTask34" code:3400 userInfo:@{
                        NSLocalizedDescriptionKey: @"AXPOINT-20261203-01/task34/v7 stage=point-validate code=3400 axStatus=null diagnostics={\"error\":\"coordUnit must be logical or physical\"}"}];
                } else {
                    CGFloat scale = [Screen getScale];
                    if (scale <= 0 || !isfinite(scale)) scale = 1.0;
                    CGFloat physW = [Screen getScreenWidth];
                    CGFloat physH = [Screen getScreenHeight];
                    int orientation = [Screen getScreenOrientation];
                    CGFloat orientedW = (orientation == 3 || orientation == 4) ? physH : physW;
                    CGFloat orientedH = (orientation == 3 || orientation == 4) ? physW : physH;
                    double logicalW = orientedW > 0 ? orientedW / scale : 0;
                    double logicalH = orientedH > 0 ? orientedH / scale : 0;
                    if ([coordUnit isEqualToString:@"physical"]) {
                        reqX /= scale;
                        reqY /= scale;
                    }
                    NSMutableDictionary *opts = [NSMutableDictionary dictionary];
                    opts[@"coordUnit"] = coordUnit;
                    opts[@"screenScale"] = @(scale);
                    if (logicalW > 0 && logicalH > 0) {
                        opts[@"logicalWidth"] = @(logicalW);
                        opts[@"logicalHeight"] = @(logicalH);
                    }
                    if ([request[@"budgetMs"] isKindOfClass:[NSNumber class]]) {
                        opts[@"budgetMs"] = request[@"budgetMs"];
                    }
                    if ([request[@"attrScope"] isKindOfClass:[NSString class]]) {
                        opts[@"attrScope"] = request[@"attrScope"];
                    }
                    if ([request[@"allowSystemWide"] isKindOfClass:[NSNumber class]]) {
                        opts[@"allowSystemWide"] = request[@"allowSystemWide"];
                    }
                    result = zxCopyAccessibilityElementAtPointWithOptions(CGPointMake(reqX, reqY), opts, &error);
                }
            }
            if (taskType == TASK_ACCESSIBILITY_AT_POINT) {
                static const UInt8 fallback[] = "-1;;AXPOINT-20261203-01/task34/v7 stage=protocol-size code=3417 diagnostics={}\r\n";
                if (!result) {
                    NSString *description = error.localizedDescription ?: @"Invalid AX position";
                    NSString *message = [NSString stringWithFormat:@"-1;;%@\r\n", description];
                    NSData *line = [message dataUsingEncoding:NSUTF8StringEncoding];
                    BOOL safe = line.length > 0 && line.length <= 65536 &&
                        [description rangeOfString:@";;"].location == NSNotFound &&
                        [description rangeOfString:@"\r"].location == NSNotFound &&
                        [description rangeOfString:@"\n"].location == NSNotFound;
                    if (safe) notifyClientData((const UInt8 *)line.bytes,(CFIndex)line.length,writeStreamRef);
                    else notifyClientData(fallback,sizeof(fallback)-1,writeStreamRef);
                    return;
                }
                if (result.length == 0 || result.length > 65536 ||
                    ![[NSString alloc] initWithData:result encoding:NSUTF8StringEncoding]) {
                    notifyClientData(fallback,sizeof(fallback)-1,writeStreamRef);
                    return;
                }
            }
            if (!result) {
                NSString *message = [NSString stringWithFormat:@"-1;;%@\r\n",
                                     error.localizedDescription ?: @"Invalid AX position"];
                notifyClient((UInt8 *)message.UTF8String, writeStreamRef);
                return;
            }
            NSString *header = [NSString stringWithFormat:@"0;;application/json;;%lu\r\n", (unsigned long)result.length];
            NSData *head = [header dataUsingEncoding:NSUTF8StringEncoding];
            if (notifyClientData((const UInt8 *)head.bytes, (CFIndex)head.length, writeStreamRef) == 0)
                notifyClientData((const UInt8 *)result.bytes, (CFIndex)result.length, writeStreamRef);
        }
    }
    else if (taskType == TASK_ACCESSIBILITY_HIERARCHY)
    {
        @autoreleasepool {
            if (!writeStreamRef) return;
            NSError *error = nil;
            NSString *options = [NSString stringWithUTF8String:(const char *)eventData];
            NSArray<NSString *> *parts = [options componentsSeparatedByString:@";;"];
            NSString *budgetText = parts.firstObject;
            NSString *mode = parts.count > 1 ? parts[1] : @"legacy";
            NSString *attrScopeText = parts.count > 2 && [parts[2] length] ? parts[2] : @"numeric";
            NSString *probeCountsText = parts.count > 3 && [parts[3] length] ? parts[3] : @"0";
            NSString *extraText = parts.count > 4 && [parts[4] length] ? parts[4] : nil;
            if (parts.count > 5 || ![@[@"legacy", @"visible2095"] containsObject:mode]) {
                notifyClient((UInt8 *)"-1;;AX mode must be legacy or visible2095\r\n", writeStreamRef);
                return;
            }
            NSDictionary *extraOptions = nil;
            if (extraText.length) {
                NSData *extraData = nil;
                if ([extraText hasPrefix:@"{"]) {
                    extraData = [extraText dataUsingEncoding:NSUTF8StringEncoding];
                } else {
                    extraData = [[NSData alloc] initWithBase64EncodedString:extraText options:0];
                }
                id parsedExtra = extraData ? [NSJSONSerialization JSONObjectWithData:extraData options:0 error:nil] : nil;
                if (![parsedExtra isKindOfClass:[NSDictionary class]]) {
                    notifyClient((UInt8 *)"-1;;AX extra options must be a JSON object\r\n", writeStreamRef);
                    return;
                }
                NSDictionary *extraDict = (NSDictionary *)parsedExtra;
                id compactVal = extraDict[@"compactAttrs"];
                if (compactVal && compactVal != [NSNull null] && ![compactVal isKindOfClass:[NSNumber class]]) {
                    notifyClient((UInt8 *)"-1;;AX compactAttrs must be a boolean\r\n", writeStreamRef);
                    return;
                }
                id geoVal = extraDict[@"buildGeometryTree"];
                if (geoVal && geoVal != [NSNull null] && ![geoVal isKindOfClass:[NSNumber class]]) {
                    notifyClient((UInt8 *)"-1;;AX buildGeometryTree must be a boolean\r\n", writeStreamRef);
                    return;
                }
                id maxAttemptsVal = extraDict[@"maxAttempts"];
                if (maxAttemptsVal && maxAttemptsVal != [NSNull null]) {
                    if (![maxAttemptsVal isKindOfClass:[NSNumber class]]) {
                        notifyClient((UInt8 *)"-1;;AX maxAttempts must be an integer from 1 to 4\r\n", writeStreamRef);
                        return;
                    }
                    NSInteger ma = [maxAttemptsVal integerValue];
                    if (ma < 1 || ma > 4) {
                        notifyClient((UInt8 *)"-1;;AX maxAttempts must be an integer from 1 to 4\r\n", writeStreamRef);
                        return;
                    }
                }
                id filterVal = extraDict[@"filter"];
                if (filterVal && filterVal != [NSNull null] && ![filterVal isKindOfClass:[NSDictionary class]]) {
                    notifyClient((UInt8 *)"-1;;AX filter must be a JSON object\r\n", writeStreamRef);
                    return;
                }
                extraOptions = extraDict;
            }
            ZXAXAttributeScope attrScope = ZXAXAttributeScopeNumeric;
            if ([attrScopeText isEqualToString:@"numeric"]) {
                attrScope = ZXAXAttributeScopeNumeric;
            } else if ([attrScopeText isEqualToString:@"string"]) {
                attrScope = ZXAXAttributeScopeString;
            } else if ([attrScopeText isEqualToString:@"both"]) {
                attrScope = ZXAXAttributeScopeBoth;
            } else {
                notifyClient((UInt8 *)"-1;;AX attrScope must be numeric, string, or both\r\n", writeStreamRef);
                return;
            }
            BOOL probeCounts = NO;
            if ([probeCountsText isEqualToString:@"0"] || [probeCountsText isEqualToString:@"false"]) {
                probeCounts = NO;
            } else if ([probeCountsText isEqualToString:@"1"] || [probeCountsText isEqualToString:@"true"]) {
                probeCounts = YES;
            } else {
                notifyClient((UInt8 *)"-1;;AX probeCounts must be 0 or 1\r\n", writeStreamRef);
                return;
            }
            NSTimeInterval budget = 3.0;
            if (budgetText.length) {
                NSScanner *scanner = [NSScanner scannerWithString:budgetText];
                NSInteger milliseconds = 0;
                if (![scanner scanInteger:&milliseconds] || !scanner.isAtEnd || milliseconds < 100 || milliseconds > 30000) {
                    notifyClient((UInt8 *)"-1;;AX budget must be 100 to 30000 milliseconds\r\n", writeStreamRef);
                    return;
                }
                budget = milliseconds / 1000.0;
            }
            NSData *treeData = nil;
            if (extraOptions) {
                treeData = [mode isEqualToString:@"visible2095"] ?
                    zxCopyAccessibilityVisible2095WithExtras(budget, attrScope, probeCounts, extraOptions, &error) :
                    zxCopyAccessibilityTreeWithExtras(budget, attrScope, probeCounts, extraOptions, &error);
            } else {
                treeData = [mode isEqualToString:@"visible2095"] ?
                    zxCopyAccessibilityVisible2095WithOptions(budget, attrScope, probeCounts, &error) :
                    zxCopyAccessibilityTreeWithOptions(budget, attrScope, probeCounts, &error);
            }
            if (!treeData) {
                NSLog(@"com.iossfp.springboard: AX hierarchy failed: %@", error);
                NSString *detail = error ? [NSString stringWithFormat:@"%@: %ld: %@",
                                            error.domain, (long)error.code, error.localizedDescription]
                                         : @"IOSSFPAX: 0: AX hierarchy unavailable";
                NSString *reply = [NSString stringWithFormat:@"-1;;%@\r\n", detail];
                notifyClient((UInt8 *)reply.UTF8String, writeStreamRef);
                return;
            }
            NSString *header = [NSString stringWithFormat:@"0;;application/json;;%lu\r\n",
                                (unsigned long)[treeData length]];
            NSData *headerData = [header dataUsingEncoding:NSUTF8StringEncoding];
            if (notifyClientData((const UInt8 *)[headerData bytes], (CFIndex)[headerData length],
                                 writeStreamRef) != 0) return;
            notifyClientData((const UInt8 *)[treeData bytes], (CFIndex)[treeData length], writeStreamRef);
        }
    }
    else if (taskType == TASK_ACCESSIBILITY_TREE)
    {
        @autoreleasepool {
            if (!writeStreamRef) {
                return;
            }
            NSDictionary *parameters = @{@"name": @"get_ui_elements",
                                         @"arguments": @{@"visible_only": @YES,
                                                         @"clickable_only": @NO,
                                                         @"max_elements": @2000,
                                                         @"debug": @NO}};
            NSDictionary *message = @{@"jsonrpc": @"2.0", @"id": @1,
                                      @"method": @"tools/call", @"params": parameters};
            NSError *encodingError = nil;
            NSData *body = [NSJSONSerialization dataWithJSONObject:message options:0 error:&encodingError];
            if (!body) {
                notifyClient((UInt8 *)"-1;;Unable to encode AX request\r\n", writeStreamRef);
                return;
            }

            NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
                [NSURL URLWithString:@"http://127.0.0.1:8090/mcp"]];
            [request setHTTPMethod:@"POST"];
            [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
            [request setValue:@"application/json, text/event-stream" forHTTPHeaderField:@"Accept"];
            [request setHTTPBody:body];
            [request setTimeoutInterval:20];

            __block NSData *responseData = nil;
            __block NSInteger responseStatus = 0;
            dispatch_semaphore_t finished = dispatch_semaphore_create(0);
            NSURLSession *session = [NSURLSession sessionWithConfiguration:
                [NSURLSessionConfiguration ephemeralSessionConfiguration]];
            NSURLSessionDataTask *task = [session dataTaskWithRequest:request
                completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                    if (!error) {
                        responseData = data;
                        responseStatus = [(NSHTTPURLResponse *)response statusCode];
                    }
                    dispatch_semaphore_signal(finished);
                }];
            [task resume];
            if (dispatch_semaphore_wait(finished,
                dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC)) != 0) {
                [task cancel];
                [session invalidateAndCancel];
                notifyClient((UInt8 *)"-1;;AX service request timed out\r\n", writeStreamRef);
                return;
            }
            [session finishTasksAndInvalidate];
            if (responseStatus != 200 || [responseData length] == 0) {
                notifyClient((UInt8 *)"-1;;AX service unavailable or request failed\r\n", writeStreamRef);
                return;
            }
            NSString *header = [NSString stringWithFormat:@"0;;application/json;;%lu\r\n",
                                (unsigned long)[responseData length]];
            NSData *headerData = [header dataUsingEncoding:NSUTF8StringEncoding];
            if (notifyClientData((const UInt8 *)[headerData bytes],
                                 (CFIndex)[headerData length], writeStreamRef) != 0) {
                return;
            }
            notifyClientData((const UInt8 *)[responseData bytes],
                             (CFIndex)[responseData length], writeStreamRef);
        }
    }
    else if (taskType == TASK_SCREENSHOT)
    {
        @autoreleasepool {
            if (!writeStreamRef) {
                return;
            }

            CGImageRef screenshot = NULL;
            CGImageRef croppedCG = NULL;
            BOOL responseHeaderSent = NO;

            @try {
                BOOL hasRegion = NO;
                NSInteger rx = 0, ry = 0, rw = 0, rh = 0;
                BOOL useJPEG = NO;
                NSInteger jpegQuality = 80;
                if (eventData && eventData[0] != '\0') {
                    NSString *regionText = [NSString stringWithUTF8String:(const char *)eventData];
                    NSArray<NSString *> *parts = [regionText componentsSeparatedByString:@";;"];
                    NSUInteger fmtIdx = NSNotFound;
                    if (parts.count == 1 || parts.count == 2) {
                        fmtIdx = 0;
                    } else if (parts.count == 4) {
                        hasRegion = YES;
                    } else if (parts.count == 5 || parts.count == 6) {
                        hasRegion = YES;
                        fmtIdx = 4;
                    } else {
                        notifyClient((UInt8 *)"-1;;Screenshot region must be x;;y;;width;;height\r\n", writeStreamRef);
                        return;
                    }
                    if (hasRegion) {
                        NSInteger vals[4] = {0, 0, 0, 0};
                        for (NSUInteger i = 0; i < 4; i++) {
                            NSScanner *scanner = [NSScanner scannerWithString:parts[i]];
                            if (![scanner scanInteger:&vals[i]] || !scanner.isAtEnd) {
                                notifyClient((UInt8 *)"-1;;Screenshot region coordinates must be integers\r\n", writeStreamRef);
                                return;
                            }
                        }
                        rx = vals[0]; ry = vals[1]; rw = vals[2]; rh = vals[3];
                        if (rx < 0 || ry < 0 || rw <= 0 || rh <= 0 || rx > 10000 || ry > 10000 || rw > 10000 || rh > 10000) {
                            notifyClient((UInt8 *)"-1;;Screenshot region coordinates out of range\r\n", writeStreamRef);
                            return;
                        }
                    }
                    if (fmtIdx != NSNotFound) {
                        NSString *fmt = [parts[fmtIdx] lowercaseString];
                        if ([fmt isEqualToString:@"jpeg"] || [fmt isEqualToString:@"jpg"]) {
                            useJPEG = YES;
                        } else if (![fmt isEqualToString:@"png"]) {
                            notifyClient((UInt8 *)"-1;;Screenshot format must be png or jpeg\r\n", writeStreamRef);
                            return;
                        }
                        if (fmtIdx + 1 < parts.count) {
                            NSScanner *qScanner = [NSScanner scannerWithString:parts[fmtIdx + 1]];
                            if (![qScanner scanInteger:&jpegQuality] || !qScanner.isAtEnd || jpegQuality < 1 || jpegQuality > 100) {
                                notifyClient((UInt8 *)"-1;;Screenshot quality must be an integer in 1..100\r\n", writeStreamRef);
                                return;
                            }
                        }
                    }
                }

                screenshot = [Screen createScreenShotCGImageRef];
                if (!screenshot) {
                    notifyClient((UInt8 *)"-1;;Unable to capture screenshot\r\n", writeStreamRef);
                    return;
                }

                UIImageOrientation imageOrientation = UIImageOrientationUp;
                int screenOrientation = [Screen getScreenOrientation];
                if (screenOrientation == 4) {
                    imageOrientation = UIImageOrientationRight;
                } else if (screenOrientation == 3) {
                    imageOrientation = UIImageOrientationLeft;
                } else if (screenOrientation == 2) {
                    imageOrientation = UIImageOrientationDown;
                }

                UIImage *image = [UIImage imageWithCGImage:screenshot
                                                     scale:[Screen getScale]
                                               orientation:imageOrientation];
                if (image && imageOrientation != UIImageOrientationUp) {
                    CGFloat scale = [Screen getScale];
                    CGSize orientedSize = CGSizeMake(CGImageGetWidth(screenshot) / scale,
                                                     CGImageGetHeight(screenshot) / scale);
                    if (imageOrientation == UIImageOrientationLeft ||
                        imageOrientation == UIImageOrientationRight) {
                        orientedSize = CGSizeMake(orientedSize.height, orientedSize.width);
                    }

                    UIGraphicsBeginImageContextWithOptions(orientedSize, YES, scale);
                    [image drawInRect:CGRectMake(0, 0, orientedSize.width, orientedSize.height)];
                    UIImage *orientedImage = UIGraphicsGetImageFromCurrentImageContext();
                    UIGraphicsEndImageContext();
                    image = orientedImage;
                }

                if (hasRegion) {
                    CGImageRef orientedCG = image.CGImage;
                    if (!orientedCG) {
                        notifyClient((UInt8 *)"-1;;Unable to crop screenshot\r\n", writeStreamRef);
                        return;
                    }
                    size_t imgW = CGImageGetWidth(orientedCG);
                    size_t imgH = CGImageGetHeight(orientedCG);
                    if ((size_t)rx >= imgW || (size_t)ry >= imgH ||
                        (size_t)rx + (size_t)rw > imgW || (size_t)ry + (size_t)rh > imgH) {
                        notifyClient((UInt8 *)"-1;;Screenshot region outside screen bounds\r\n", writeStreamRef);
                        return;
                    }
                    CGRect cropRect = CGRectMake((CGFloat)rx, (CGFloat)ry, (CGFloat)rw, (CGFloat)rh);
                    croppedCG = CGImageCreateWithImageInRect(orientedCG, cropRect);
                    if (!croppedCG) {
                        notifyClient((UInt8 *)"-1;;Unable to crop screenshot\r\n", writeStreamRef);
                        return;
                    }
                    image = [UIImage imageWithCGImage:croppedCG
                                                scale:[Screen getScale]
                                          orientation:UIImageOrientationUp];
                }

                NSData *encodedData = nil;
                NSString *mimeType = useJPEG ? @"image/jpeg" : @"image/png";
                if (image) {
                    encodedData = useJPEG
                        ? UIImageJPEGRepresentation(image, (CGFloat)jpegQuality / 100.0)
                        : UIImagePNGRepresentation(image);
                }
                if (!encodedData || [encodedData length] == 0) {
                    notifyClient((UInt8 *)(useJPEG ? "-1;;Unable to encode screenshot as JPEG\r\n" : "-1;;Unable to encode screenshot as PNG\r\n"), writeStreamRef);
                    return;
                }

                NSString *header = [NSString stringWithFormat:@"0;;%@;;%lu\r\n",
                                                             mimeType,
                                                             (unsigned long)[encodedData length]];
                NSData *headerData = [header dataUsingEncoding:NSUTF8StringEncoding];
                if (!headerData || notifyClientData((const UInt8 *)[headerData bytes],
                                                    (CFIndex)[headerData length],
                                                    writeStreamRef) != 0) {
                    return;
                }
                responseHeaderSent = YES;

                if (notifyClientData((const UInt8 *)[encodedData bytes],
                                     (CFIndex)[encodedData length],
                                     writeStreamRef) != 0) {
                    NSLog(@"com.iossfp.springboard: Failed to send screenshot payload.");
                }
            }
            @catch (NSException *exception) {
                NSLog(@"com.iossfp.springboard: Screenshot task failed: %@", exception.reason);
                if (!responseHeaderSent) {
                    notifyClient((UInt8 *)"-1;;Unable to capture screenshot\r\n", writeStreamRef);
                }
            }
            @finally {
                if (croppedCG) {
                    CGImageRelease(croppedCG);
                }
                if (screenshot) {
                    CGImageRelease(screenshot);
                }
            }
        }
    }
    else if (taskType == TASK_SHOW_SCRIPT_SETTINGS)
    {
        NSString *path = [NSString stringWithUTF8String:(const char *)eventData];
        if (!zxScriptHasSettings(path)) {
            notifyClient((UInt8 *)"-1;;Script settings page not found\r\n", writeStreamRef);
        } else if (!zxReserveScriptSettings()) {
            notifyClient((UInt8 *)"-1;;Settings page is already active\r\n", writeStreamRef);
        } else {
            zxPresentScriptSettings(path, NO, nil);
            notifyClient((UInt8 *)"0\r\n", writeStreamRef);
        }
    }
    else if (taskType == TASK_KILL_PROCESS)
    {
        NSString *bundleID = zxBundleIDFromRequest(eventData);
        if (!bundleID) {
            notifyClient((UInt8 *)"-1;;Invalid Bundle ID\r\n", writeStreamRef);
            return;
        }
        NSError *error = nil;
        NSInteger count = zxTerminateApplication(bundleID, &error);
        if (count < 0) zxReplyError(error, writeStreamRef);
        else {
            NSString *reply = [NSString stringWithFormat:@"0;;%ld\r\n", (long)count];
            notifyClient((UInt8 *)reply.UTF8String, writeStreamRef);
        }
    }
    else if (taskType == TASK_LIST_INSTALLED_APPS)
    {
        NSArray *apps = zxInstalledApplications();
        if (!apps) notifyClient((UInt8 *)"-1;;Unable to list installed applications\r\n", writeStreamRef);
        else zxReplyJSON(@{@"apps": apps}, writeStreamRef);
    }
    else if (taskType == TASK_GET_CLIPBOARD_TEXT)
    {
        __block NSString *text = nil;
        void (^readClipboard)(void) = ^{ text = UIPasteboard.generalPasteboard.string ?: @""; };
        ZXPasteboardResult result = zxAccessPasteboard(readClipboard);
        if (result == ZXPasteboardResultCompleted) zxReplyJSON(@{@"text": text}, writeStreamRef);
        else if (result == ZXPasteboardResultStartedUnknown)
            notifyClient((UInt8 *)"-1;;Clipboard operation started; completion unknown\r\n", writeStreamRef);
        else if (result == ZXPasteboardResultFailed)
            notifyClient((UInt8 *)"-1;;Clipboard operation failed\r\n", writeStreamRef);
        else notifyClient((UInt8 *)"-1;;Clipboard read timed out\r\n", writeStreamRef);
    }
    else if (taskType == TASK_SET_CLIPBOARD_TEXT)
    {
        NSData *decoded = [[NSData alloc] initWithBase64EncodedString:
            [NSString stringWithUTF8String:(const char *)eventData] options:0];
        NSString *text = decoded ? [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding] : nil;
        if (!text) {
            notifyClient((UInt8 *)"-1;;Invalid clipboard text\r\n", writeStreamRef);
            return;
        }
        void (^writeClipboard)(void) = ^{ UIPasteboard.generalPasteboard.string = text; };
        ZXPasteboardResult result = zxAccessPasteboard(writeClipboard);
        if (result == ZXPasteboardResultCompleted) notifyClient((UInt8 *)"0\r\n", writeStreamRef);
        else if (result == ZXPasteboardResultStartedUnknown)
            notifyClient((UInt8 *)"-1;;Clipboard operation started; completion unknown\r\n", writeStreamRef);
        else if (result == ZXPasteboardResultFailed)
            notifyClient((UInt8 *)"-1;;Clipboard operation failed\r\n", writeStreamRef);
        else notifyClient((UInt8 *)"-1;;Clipboard write timed out\r\n", writeStreamRef);
    }
    else if (taskType == TASK_INPUT_TEXT)
    {
        NSData *decoded = [[NSData alloc] initWithBase64EncodedString:
            [NSString stringWithUTF8String:(const char *)eventData] options:0];
        NSString *text = decoded ? [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding] : nil;
        if (!text) {
            notifyClient((UInt8 *)"-1;;Invalid input text\r\n", writeStreamRef);
        } else {
            BOOL hidDispatched = (text.length == 0) || zxDispatchUnicodeHIDText(text);
            if (!hidDispatched) {
                [[NSDistributedNotificationCenter defaultCenter]
                    postNotificationName:@"com.iossfp.keyboardcontrol" object:nil
                    userInfo:@{@"task_id": @"1", @"task_content": text} deliverImmediately:NO];
            }
            notifyClient((UInt8 *)"0\r\n", writeStreamRef);
        }
    }
    else if (taskType == TASK_PRESS_KEY)
    {
        NSString *request = [NSString stringWithUTF8String:(const char *)eventData];
        NSArray<NSString *> *parts = [request componentsSeparatedByString:@";;"];
        NSInteger duration = parts.count == 2 ? [parts[1] integerValue] : 50;
        NSString *key = parts.firstObject.lowercaseString;
        if (parts.count > 2 || duration < 1 || duration > 5000 || !zxPressKey(key, (NSUInteger)duration))
            notifyClient((UInt8 *)"-1;;Invalid key or HID dispatch failed\r\n", writeStreamRef);
        else notifyClient((UInt8 *)"0\r\n", writeStreamRef);
    }
    else if (taskType == TASK_PADDLE_OCR)
    {
        @autoreleasepool {
            if (!writeStreamRef) return;
            NSDictionary *request = @{};
            if (eventData && eventData[0] != '\0') {
                NSData *encoded = [[NSData alloc] initWithBase64EncodedString:
                    [NSString stringWithUTF8String:(const char *)eventData] options:0];
                id parsed = encoded ? [NSJSONSerialization JSONObjectWithData:encoded options:0 error:nil] : nil;
                if (![parsed isKindOfClass:[NSDictionary class]]) {
                    notifyClient((UInt8 *)"-1;;Invalid PaddleOCR JSON request\r\n", writeStreamRef);
                    return;
                }
                request = (NSDictionary *)parsed;
            }
            NSArray *region = request[@"region"] ?: @[@0, @0, @0, @0];
            if (![region isKindOfClass:[NSArray class]] || region.count != 4) {
                notifyClient((UInt8 *)"-1;;Invalid PaddleOCR region\r\n", writeStreamRef);
                return;
            }
            for (id value in region) {
                if (![value isKindOfClass:[NSNumber class]] || !isfinite([value doubleValue]) ||
                    [value doubleValue] < 0 || [value doubleValue] > 10000) {
                    notifyClient((UInt8 *)"-1;;PaddleOCR region coordinate out of range\r\n", writeStreamRef);
                    return;
                }
            }
            double minConfidence = 0.3;
            id confidenceValue = request[@"minConfidence"] ?: request[@"min_confidence"];
            if (confidenceValue && confidenceValue != [NSNull null]) {
                if (![confidenceValue isKindOfClass:[NSNumber class]] || !isfinite([confidenceValue doubleValue]) ||
                    [confidenceValue doubleValue] < 0.0 || [confidenceValue doubleValue] > 1.0) {
                    notifyClient((UInt8 *)"-1;;PaddleOCR minConfidence must be 0..1\r\n", writeStreamRef);
                    return;
                }
                minConfidence = [confidenceValue doubleValue];
            }
            id screenshotValue = request[@"screenshot"];
            if (screenshotValue && screenshotValue != [NSNull null]) {
                if (![screenshotValue isKindOfClass:[NSString class]] || ![(NSString *)screenshotValue hasPrefix:@"/"]) {
                    notifyClient((UInt8 *)"-1;;PaddleOCR screenshot must be an absolute path\r\n", writeStreamRef);
                    return;
                }
                NSError *readError = nil;
                NSData *png = [NSData dataWithContentsOfFile:(NSString *)screenshotValue options:0 error:&readError];
                if (!png || png.length == 0 || png.length > 25 * 1024 * 1024) {
                    notifyClient((UInt8 *)"-1;;Unable to read PaddleOCR screenshot file\r\n", writeStreamRef);
                    return;
                }
                NSString *failure = nil;
                NSDictionary *result = [[ZXPaddleOCRBridge sharedBridge] recognizePNG:png region:region
                                                                        minConfidence:minConfidence error:&failure];
                if (!result) {
                    NSString *detail = [failure ?: @"PaddleOCR failed" stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
                    detail = [detail stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
                    NSString *reply = [NSString stringWithFormat:@"-1;;%@\r\n", detail];
                    notifyClient((UInt8 *)reply.UTF8String, writeStreamRef);
                    return;
                }
                zxReplyJSON(result, writeStreamRef);
                return;
            }
            // Live / cached-frame zero-copy mmap path sharing ZXSharedFrameStore with Task 33 & Task 53.
            NSMutableDictionary *wireRequest = [request mutableCopy];
            wireRequest[@"region"] = region;
            wireRequest[@"minConfidence"] = @(minConfidence);
            NSError *workerError = nil;
            NSData *jsonData = zxSharedFrameWorkerQuery(wireRequest, @"paddle_ocr", 30.0, &workerError);
            if (!jsonData) {
                NSString *detail = [workerError.localizedDescription ?: @"PaddleOCR failed" stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
                detail = [detail stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
                NSString *reply = [NSString stringWithFormat:@"-1;;%@\r\n", detail];
                notifyClient((UInt8 *)reply.UTF8String, writeStreamRef);
                return;
            }
            NSString *header = [NSString stringWithFormat:@"0;;application/json;;%lu\r\n", (unsigned long)jsonData.length];
            NSData *headerData = [header dataUsingEncoding:NSUTF8StringEncoding];
            NSMutableData *packet = [NSMutableData dataWithCapacity:headerData.length + jsonData.length];
            [packet appendData:headerData];
            [packet appendData:jsonData];
            notifyClientWithData(packet, writeStreamRef);
        }
    }
    else if (taskType == TASK_COLOR_ANALYZE)
    {
        @autoreleasepool {
            if (!writeStreamRef) return;
            NSDictionary *request = @{};
            if (eventData && eventData[0] != '\0') {
                NSData *encoded = [[NSData alloc] initWithBase64EncodedString:
                    [NSString stringWithUTF8String:(const char *)eventData] options:0];
                id parsed = encoded ? [NSJSONSerialization JSONObjectWithData:encoded options:0 error:nil] : nil;
                if (![parsed isKindOfClass:[NSDictionary class]]) {
                    notifyClient((UInt8 *)"-1;;Invalid color analyze JSON request\r\n", writeStreamRef);
                    return;
                }
                request = (NSDictionary *)parsed;
            }
            NSError *workerError = nil;
            NSData *jsonData = zxSharedFrameWorkerQuery(request, @"color_analyze", 15.0, &workerError);
            if (!jsonData) {
                NSString *detail = [workerError.localizedDescription ?: @"Color analyze failed" stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
                detail = [detail stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
                NSString *reply = [NSString stringWithFormat:@"-1;;%@\r\n", detail];
                notifyClient((UInt8 *)reply.UTF8String, writeStreamRef);
                return;
            }
            NSString *header = [NSString stringWithFormat:@"0;;application/json;;%lu\r\n", (unsigned long)jsonData.length];
            NSData *headerData = [header dataUsingEncoding:NSUTF8StringEncoding];
            NSMutableData *packet = [NSMutableData dataWithCapacity:headerData.length + jsonData.length];
            [packet appendData:headerData];
            [packet appendData:jsonData];
            notifyClientWithData(packet, writeStreamRef);
        }
    }
    else if (taskType == TASK_PERFORM_GESTURE)
    {
        @autoreleasepool {
            if (!writeStreamRef) return;
            NSDictionary *request = @{};
            if (eventData && eventData[0] != '\0') {
                NSData *encoded = [[NSData alloc] initWithBase64EncodedString:
                    [NSString stringWithUTF8String:(const char *)eventData] options:0];
                id parsed = encoded ? [NSJSONSerialization JSONObjectWithData:encoded options:0 error:nil] : nil;
                if (![parsed isKindOfClass:[NSDictionary class]]) {
                    notifyClient((UInt8 *)"-1;;Invalid gesture JSON request\r\n", writeStreamRef);
                    return;
                }
                request = (NSDictionary *)parsed;
            }
            NSString *failure = nil;
            NSDictionary *result = zxPerformGestureRequest(request, &failure);
            if (!result) {
                NSString *detail = [failure ?: @"Gesture failed" stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
                detail = [detail stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
                NSString *reply = [NSString stringWithFormat:@"-1;;%@\r\n", detail];
                notifyClient((UInt8 *)reply.UTF8String, writeStreamRef);
                return;
            }
            zxReplyJSON(result, writeStreamRef);
        }
    }
    else if (taskType == TASK_CLOUD_SYNC)
    {
        @autoreleasepool {
            if (!writeStreamRef) return;
            if (!zxSocketClientIsLoopback(writeStreamRef)) {
                notifyClient((UInt8 *)"-1;;Cloud sync is only allowed from local clients\r\n", writeStreamRef);
                return;
            }
            NSDictionary *request = @{};
            if (eventData && eventData[0] != '\0') {
                NSData *encoded = [[NSData alloc] initWithBase64EncodedString:
                    [NSString stringWithUTF8String:(const char *)eventData] options:0];
                id parsed = encoded ? [NSJSONSerialization JSONObjectWithData:encoded options:0 error:nil] : nil;
                if (![parsed isKindOfClass:[NSDictionary class]]) {
                    notifyClient((UInt8 *)"-1;;Invalid cloud sync JSON request\r\n", writeStreamRef);
                    return;
                }
                request = (NSDictionary *)parsed;
            }
            if (!zxRunnerWaitAvailable(3.0)) {
                zxReplyJSON(@{@"ok": @NO, @"error": @"iossfp-runner 未连接"}, writeStreamRef);
                return;
            }
            NSDictionary *result = zxRunnerCloudSync(request, 180.0);
            zxReplyJSON(result, writeStreamRef);
        }
    }
    else if (taskType == TASK_DEVICE_CONTROL)
    {
        @autoreleasepool {
            if (!writeStreamRef) return;
            NSDictionary *request = @{};
            if (eventData && eventData[0] != '\0') {
                NSData *encoded = [[NSData alloc] initWithBase64EncodedString:
                    [NSString stringWithUTF8String:(const char *)eventData] options:0];
                id parsed = encoded ? [NSJSONSerialization JSONObjectWithData:encoded options:0 error:nil] : nil;
                if (![parsed isKindOfClass:[NSDictionary class]]) {
                    notifyClient((UInt8 *)"-1;;Invalid device control JSON request\r\n", writeStreamRef);
                    return;
                }
                request = (NSDictionary *)parsed;
            }
            NSDictionary *result = zxHandleDeviceControlRequest(request);
            zxReplyJSON(result ?: @{@"ok": @NO, @"error": @"Device control failed"}, writeStreamRef);
        }
    }
    else if (taskType == TASK_SHOW_UI)
    {
        @autoreleasepool {
            if (!writeStreamRef) return;
            NSDictionary *request = @{};
            if (eventData && eventData[0] != '\0') {
                NSData *encoded = [[NSData alloc] initWithBase64EncodedString:
                    [NSString stringWithUTF8String:(const char *)eventData] options:0];
                id parsed = encoded ? [NSJSONSerialization JSONObjectWithData:encoded options:0 error:nil] : nil;
                if (![parsed isKindOfClass:[NSDictionary class]]) {
                    notifyClient((UInt8 *)"-1;;Invalid show_ui JSON request\r\n", writeStreamRef);
                    return;
                }
                request = (NSDictionary *)parsed;
            }
            NSDictionary *result = zxPresentRuntimeUI(request);
            zxReplyJSON(result ?: @{@"ok": @NO, @"error": @"show_ui failed"}, writeStreamRef);
        }
    }
    else if (taskType == TASK_CLEAR_APP_DATA)
    {
        NSString *bundleID = zxBundleIDFromRequest(eventData);
        if (!bundleID) {
            notifyClient((UInt8 *)"-1;;Invalid Bundle ID\r\n", writeStreamRef);
            return;
        }
        NSError *error = nil;
        NSDictionary *result = zxClearApplicationData(bundleID, &error);
        if (!result) zxReplyError(error, writeStreamRef);
        else zxReplyJSON(result, writeStreamRef);
    }
    else if (taskType == TASK_GET_FOREGROUND_PROCESS_NAME)
    {
        NSString *name = zxForegroundProcessName();
        if (!name) notifyClient((UInt8 *)"-1;;Foreground process unavailable\r\n", writeStreamRef);
        else zxReplyJSON(@{@"name": name}, writeStreamRef);
    }
    else if (taskType == TASK_UPDATE_CACHE)
    {
        @autoreleasepool{
            NSError *err = nil;
            updateCacheFromRawData(eventData,  &err);
            if (err)
            {
                notifyClient((UInt8*)[[err localizedDescription] UTF8String], writeStreamRef);
            }
            else
            {
                notifyClient((UInt8*)[@"0\r\n" UTF8String], writeStreamRef);
            }
        }
    }
    else if (taskType == TASK_RUNNER_REGISTER)
    {
        // No reply on purpose: this connection is the runner's job channel and
        // it reads every line written to it as an instruction.
        zxRunnerRegister((const char *)eventData, writeStreamRef);
    }
    else if (taskType == TASK_RUNNER_EVENT)
    {
        zxRunnerHandleEvent((const char *)eventData, writeStreamRef);
    }
    else if (taskType == TASK_TEST)
    {

    }
}
