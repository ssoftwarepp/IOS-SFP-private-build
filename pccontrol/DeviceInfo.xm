#include "DeviceInfo.h"
#include "Screen.h"
#include "Play.h"
#include "Process.h"
#include "Record.h"
#include "SocketServer.h"
#include "Common.h"
#import <sys/utsname.h>
#import <time.h>
#import <mach/mach.h>
#import <dirent.h>

static double zxDashboardMonotonicSeconds(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec + now.tv_nsec / 1000000000.0;
}

@interface ZXDashboardMainSample : NSObject
@property (atomic) BOOL cancelled;
@property (atomic, strong) NSDictionary *info;
@property (atomic) double enteredAt;
@property (nonatomic, strong) dispatch_semaphore_t done;
@end
@implementation ZXDashboardMainSample
@end

NSDictionary *zxDeviceDashboardSnapshot(void)
{
    ZXSocketClientClosedCheck clientClosed = zxSocketCurrentRequestClosedCheck();
    if (clientClosed()) return nil;
    ZXDashboardMainSample *sample = [ZXDashboardMainSample new];
    sample.done = dispatch_semaphore_create(0);
    double submittedAt = zxDashboardMonotonicSeconds();
    double deadline = submittedAt + 2.0;
    void (^readScreen)(void) = ^{
        @synchronized (sample) {
            sample.enteredAt = zxDashboardMonotonicSeconds();
            if (sample.cancelled || sample.enteredAt >= deadline || clientClosed()) {
                dispatch_semaphore_signal(sample.done);
                return;
            }
        }
        UIScreen *screen = [UIScreen mainScreen];
        CGRect bounds = screen.bounds;
        CGFloat scale = screen.scale;
        UIDevice *device = [UIDevice currentDevice];
        device.batteryMonitoringEnabled = YES;
        id frontMostApp = getFrontMostApplication();
        NSString *bundleIdentifier = [frontMostApp respondsToSelector:@selector(bundleIdentifier)] ?
            [frontMostApp bundleIdentifier] : nil;
        if (!bundleIdentifier.length) bundleIdentifier = @"com.apple.springboard";
        sample.info = @{
            @"sampledAt": @([[NSDate date] timeIntervalSince1970]),
            @"screen": @{ @"width": @(CGRectGetWidth(bounds) * scale),
                           @"height": @(CGRectGetHeight(bounds) * scale) },
            @"screenScale": @(scale),
            @"orientation": @([Screen getScreenOrientation]),
            @"battery": @(device.batteryLevel * 100.0),
            @"foregroundApp": bundleIdentifier
        };
        dispatch_semaphore_signal(sample.done);
    };
    BOOL timedOut = NO;
    if ([NSThread isMainThread]) readScreen();
    else {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try { readScreen(); }
            @catch (NSException *exception) {
                NSLog(@"IOS-SFP dashboard snapshot UI sample failed: %@", exception.reason);
                dispatch_semaphore_signal(sample.done);
            }
        });
        timedOut = dispatch_semaphore_wait(sample.done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0;
        if (timedOut) {
            @synchronized (sample) { sample.cancelled = YES; }
            zxAppendRuntimeLog(@"IOS-SFP dashboardSnapshot timeout waiting for main queue");
        }
    }
    double queueSeconds = sample.enteredAt - submittedAt;
    if (!timedOut && ![NSThread isMainThread] && sample.enteredAt > 0 && queueSeconds > 1.0)
        zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP mainQueue dashboardSnapshot wait=%.3fs", queueSeconds]);
    NSDictionary *screenInfo = timedOut ? nil : sample.info;
    NSUInteger descriptorCount = 0;
    DIR *descriptors = opendir("/dev/fd");
    if (descriptors) {
        struct dirent *entry;
        while ((entry = readdir(descriptors))) {
            if (entry->d_name[0] != '.') descriptorCount++;
        }
        closedir(descriptors);
        if (descriptorCount > 0) descriptorCount--; // The directory handle belongs to this sample.
    }
    thread_act_array_t threads = NULL;
    mach_msg_type_number_t threadCount = 0;
    kern_return_t threadResult = task_threads(mach_task_self(), &threads, &threadCount);
    BOOL sampledThreads = threadResult == KERN_SUCCESS && (threadCount == 0 || threads != NULL);
    if (threads) {
        for (mach_msg_type_number_t i = 0; i < threadCount; ++i) mach_port_deallocate(mach_task_self(), threads[i]);
        vm_deallocate(mach_task_self(), (vm_address_t)threads, threadCount * sizeof(thread_t));
    }
    NSMutableDictionary *snapshot = [zxSocketResourceSnapshot() mutableCopy];
    if (screenInfo) [snapshot addEntriesFromDictionary:screenInfo];
    [snapshot addEntriesFromDictionary:@{
        @"uiStale": @(!screenInfo),
        @"diagnosticsSampledAt": @([[NSDate date] timeIntervalSince1970]),
        @"scriptPlaying": @(isScriptPlaying()),
        @"recording": @(isRecordingStart()),
        @"springBoardFDs": descriptors ? @(descriptorCount) : [NSNull null],
        @"springBoardThreads": sampledThreads ? @(threadCount) : [NSNull null]
    }];
    return snapshot;
}

static NSString* modelName()
{
    struct utsname systemInfo;
    uname(&systemInfo);

    return [NSString stringWithCString:systemInfo.machine
                                encoding:NSUTF8StringEncoding];
}

NSString *getDeviceInfoFromRawData(UInt8* eventData, NSError **error)
{
    NSArray *data = [[NSString stringWithFormat:@"%s", eventData] componentsSeparatedByString:@";;"];
    int task = [data[0] intValue];
    if (task == DEVICE_INFO_TASK_GET_SCREEN_SIZE)
    {
        __block CGRect bounds = CGRectZero;
        __block CGFloat scale = 1.0f;
        void (^readScreen)(void) = ^{
            UIScreen *screen = [UIScreen mainScreen];
            bounds = screen.bounds;
            scale = screen.scale;
        };
        if ([NSThread isMainThread]) readScreen();
        else dispatch_sync(dispatch_get_main_queue(), readScreen);
        return [NSString stringWithFormat:@"%f;;%f", CGRectGetWidth(bounds) * scale, CGRectGetHeight(bounds) * scale];
    }
    else if (task == DEVICE_INFO_TASK_GET_SCREEN_ORIENTATION)
    {
        return [NSString stringWithFormat:@"%d", [Screen getScreenOrientation]];
    }
    else if (task == DEVICE_INFO_TASK_GET_SCREEN_SCALE)
    {
        return [NSString stringWithFormat:@"%f", [Screen getScale]];
    }
    else if (task == DEVICE_INFO_TASK_GET_DEVICE_INFO)
    {
        return [NSString stringWithFormat:@"%@;;%@;;%@;;%@;;%@", 
                                        [[UIDevice currentDevice] name], 
                                        [[UIDevice currentDevice] systemName], 
                                        [[UIDevice currentDevice] systemVersion], 
                                        modelName(), 
                                        [[UIDevice currentDevice] identifierForVendor]];
    }
    else if (task == DEVICE_INFO_TASK_GET_BATTERY_INFO)
    {
        UIDevice *myDevice = [UIDevice currentDevice];
        [myDevice setBatteryMonitoringEnabled:YES];

        int state = [myDevice batteryState];
        double batLeft = (float)[myDevice batteryLevel] * 100;


        return [NSString stringWithFormat:@"%d;;%f", 
                                state, 
                                batLeft];
    }
    else if (task == DEVICE_INFO_TASK_GET_RUNTIME_STATUS)
    {
        id frontMostApp = getFrontMostApplication();
        NSString *bundleIdentifier = nil;
        if ([frontMostApp respondsToSelector:@selector(bundleIdentifier)]) {
            bundleIdentifier = [frontMostApp bundleIdentifier];
        }
        if (bundleIdentifier.length == 0) bundleIdentifier = @"com.apple.springboard";
        return [NSString stringWithFormat:@"%@;;%d;;%d", bundleIdentifier, isScriptPlaying(), isRecordingStart()];
    }
    else
    {
        *error = [NSError errorWithDomain:@"com.zjx.zxtouchsp" code:999 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"-1;;Unknown device info task type. The task you provide: %d\r\n", task]}];
        return @"";
    }
}
