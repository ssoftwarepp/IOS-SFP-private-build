#import "DeviceControl.h"
#import "Common.h"
#import "PaddleOCRBridge.h"
#import "Play.h"
#import "Process.h"
#import "Runner.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <math.h>
#include <memory>
#import <signal.h>
#import <stdint.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

@protocol ZXPrivateSelectors
@optional
+ (id)sharedInstance;
+ (id)sharedAwayController;
+ (id)sharedAVSystemController;
+ (id)defaultWorkspace;
+ (BOOL)isEnabled;
+ (void)setEnabled:(BOOL)enabled;
- (BOOL)setProperty:(id)value forKey:(NSString *)key;
- (id)copyPropertyForKey:(NSString *)key;
- (void)preventIdleSleep;
- (void)allowIdleSleep;
- (void)turnOnScreenFullyWithBacklightSource:(NSInteger)source;
- (void)setBacklightState:(NSInteger)state source:(NSInteger)source;
- (void)_animateBacklightToFactor:(float)factor duration:(double)duration source:(NSInteger)source silently:(BOOL)silently completion:(id)completion;
- (void)undim;
- (BOOL)screenIsOn;
- (BOOL)screenIsDim;
- (NSInteger)backlightState;
- (NSInteger)lockState;
- (BOOL)getVolume:(float *)volume forCategory:(NSString *)category;
- (BOOL)setVolumeTo:(float)volume forCategory:(NSString *)category;
- (BOOL)isRingerMuted;
- (void)setRingerMuted:(BOOL)muted;
- (BOOL)openSensitiveURL:(NSURL *)url withOptions:(NSDictionary *)options;
- (void)refresh;
- (BOOL)airplaneMode;
- (void)setAirplaneMode:(BOOL)enabled;
- (void)synchronize;
- (BOOL)isInAirplaneMode;
- (void)setInAirplaneMode:(BOOL)enabled;
- (BOOL)wiFiEnabled;
- (BOOL)isPowered;
- (void)setPowered:(BOOL)powered;
- (void)setWiFiEnabled:(BOOL)enabled;
- (unsigned long long)currentOnlyConnectionGrade;
- (id)currentConnectionWithGrade:(unsigned long long)grade;
- (NSArray *)vpnServicesForCurrentSetWithGrade:(unsigned long long)grade;
- (NSArray *)allConnections;
- (void)setActiveVPNID:(NSString *)serviceID withGrade:(unsigned long long)grade;
- (NSString *)displayName;
- (NSString *)serviceID;
- (unsigned long long)grade;
- (BOOL)connected;
- (NSUInteger)status;
- (NSString *)statusText;
- (void)connect;
- (void)disconnect;
- (id)visibleAlertItem;
- (id)alertController;
- (void)_dismissWithAction:(id)action;
- (void)_dismissWithCancelAction;
- (void)deactivateForButton;
- (void)deactivate;
- (void)deactivateAlertItem:(id)item;
- (BOOL)unlockUIFromSource:(NSUInteger)source withOptions:(NSDictionary *)options;
- (void)setCoverSheetPresented:(BOOL)presented animated:(BOOL)animated withCompletion:(id)completion;
- (void)_simulateHomeButtonPressWithCompletion:(id)completion;
- (BOOL)isShowingHomescreen;
@end

// Keep sender ID aligned with Touch.xm and Task.xm so SpringBoard/BackBoard accepts synthetic HID events.
static const uint64_t kZXSyntheticSenderID = 0x8000000817319372ULL;
static const uint32_t kZXUnicodeEncodingUTF16LE = 1;
static const uint16_t kZXHIDPageKeyboard = 0x07;
static const uint16_t kZXHIDPageConsumer = 0x0C;

typedef struct __IOHIDEvent *ZXHIDEventRef;
typedef struct __IOHIDEventSystemClient *ZXHIDClientRef;
typedef uint32_t ZXIOOptionBits;

typedef ZXHIDClientRef (*ZXHIDClientCreateFn)(CFAllocatorRef);
typedef ZXHIDEventRef (*ZXHIDCreateUnicodeFn)(CFAllocatorRef, uint64_t, const uint8_t *, uint32_t, uint32_t, ZXIOOptionBits);
typedef ZXHIDEventRef (*ZXHIDCreateKeyboardFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, Boolean, ZXIOOptionBits);
typedef void (*ZXHIDSetIntegerFn)(ZXHIDEventRef, uint32_t, int64_t);
typedef void (*ZXHIDSetSenderIDFn)(ZXHIDEventRef, uint64_t);
typedef void (*ZXHIDDispatchFn)(ZXHIDClientRef, ZXHIDEventRef);

typedef float (*ZXBKSBrightnessGetFn)(void);
typedef void (*ZXBKSBrightnessSetFn)(float, Boolean);

typedef Boolean (*ZXCTCellularGetFn)(void);
typedef void (*ZXCTCellularSetFn)(Boolean);

typedef void *(*ZXWiFiManagerCreateFn)(CFAllocatorRef, int);
typedef CFTypeRef (*ZXWiFiManagerCopyPropFn)(void *, CFStringRef);
typedef Boolean (*ZXWiFiManagerSetPropFn)(void *, CFStringRef, CFTypeRef);

// ---------------------------------------------------------------------------
// Helpers: safe main-thread execution & dynamic symbol / selector lookup
// ---------------------------------------------------------------------------

static void zxRunOnMainThread(dispatch_block_t block) {
    if (!block) return;
    if ([NSThread isMainThread]) {
        block();
    } else {
        dispatch_sync(dispatch_get_main_queue(), block);
    }
}

static id zxSharedInstanceOfClass(const char *className) {
    Class cls = objc_getClass(className);
    if (!cls) return nil;
    SEL sharedSel = @selector(sharedInstance);
    if ([cls respondsToSelector:sharedSel]) {
        return ((id (*)(id, SEL))objc_msgSend)((id)cls, sharedSel);
    }
    return nil;
}

static BOOL zxReadBoolSel(id target, SEL sel, BOOL *outValue) {
    if (!target || ![target respondsToSelector:sel]) return NO;
    @try {
        BOOL val = ((BOOL (*)(id, SEL))objc_msgSend)(target, sel);
        if (outValue) *outValue = val;
        return YES;
    } @catch (__unused NSException *exc) {
        return NO;
    }
}

static BOOL zxReadIntSel(id target, SEL sel, NSInteger *outValue) {
    if (!target || ![target respondsToSelector:sel]) return NO;
    @try {
        NSInteger val = ((NSInteger (*)(id, SEL))objc_msgSend)(target, sel);
        if (outValue) *outValue = val;
        return YES;
    } @catch (__unused NSException *exc) {
        return NO;
    }
}

static id zxIvarObject(id target, const char *name) {
    if (!target || !name) return nil;
    Ivar ivar = class_getInstanceVariable([target class], name);
    return ivar ? object_getIvar(target, ivar) : nil;
}

static void *zxOpenFramework(const char *path) {
    if (!path) return NULL;
    void *h = dlopen(path, RTLD_LAZY | RTLD_NOLOAD);
    if (!h) h = dlopen(path, RTLD_LAZY);
    return h;
}

// ---------------------------------------------------------------------------
// 1. Native HID Unicode Text Input (Zero Target-App Injection Required)
// ---------------------------------------------------------------------------

typedef struct {
    ZXHIDClientCreateFn createClient;
    ZXHIDCreateUnicodeFn createUnicode;
    ZXHIDCreateKeyboardFn createKeyboard;
    ZXHIDSetIntegerFn setInteger;
    ZXHIDSetSenderIDFn setSenderID;
    ZXHIDDispatchFn dispatchEvent;
    ZXHIDClientRef client;
    dispatch_queue_t queue;
} ZXHIDRuntime;

static ZXHIDRuntime *zxGetHIDRuntime(void) {
    static ZXHIDRuntime rt;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *ioKit = zxOpenFramework("/System/Library/Frameworks/IOKit.framework/IOKit");
        if (!ioKit) ioKit = RTLD_DEFAULT;
        rt.createClient = (ZXHIDClientCreateFn)dlsym(ioKit, "IOHIDEventSystemClientCreate");
        rt.createUnicode = (ZXHIDCreateUnicodeFn)dlsym(ioKit, "IOHIDEventCreateUnicodeEvent");
        if (!rt.createUnicode) {
            rt.createUnicode = (ZXHIDCreateUnicodeFn)dlsym(RTLD_DEFAULT, "IOHIDEventCreateUnicodeEvent");
        }
        rt.createKeyboard = (ZXHIDCreateKeyboardFn)dlsym(ioKit, "IOHIDEventCreateKeyboardEvent");
        rt.setInteger = (ZXHIDSetIntegerFn)dlsym(ioKit, "IOHIDEventSetIntegerValue");
        rt.setSenderID = (ZXHIDSetSenderIDFn)dlsym(ioKit, "IOHIDEventSetSenderID");
        rt.dispatchEvent = (ZXHIDDispatchFn)dlsym(ioKit, "IOHIDEventSystemClientDispatchEvent");
        rt.queue = dispatch_queue_create("com.iossfp.devicecontrol.hid", DISPATCH_QUEUE_SERIAL);
        if (rt.createClient) {
            rt.client = rt.createClient(kCFAllocatorDefault);
        }
    });
    return &rt;
}

static NSArray<NSString *> *zxChunkUnicodeText(NSString *text, NSUInteger maxUnits) {
    if (maxUnits == 0) maxUnits = 64;
    NSMutableArray<NSString *> *chunks = [NSMutableArray array];
    __block NSMutableString *current = [NSMutableString string];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *sub, NSRange r, NSRange er, BOOL *stop) {
        (void)r; (void)er; (void)stop;
        if (sub.length > maxUnits) {
            if (current.length > 0) {
                [chunks addObject:[current copy]];
                [current setString:@""];
            }
            [chunks addObject:sub];
            return;
        }
        if (current.length > 0 && current.length + sub.length > maxUnits) {
            [chunks addObject:[current copy]];
            [current setString:@""];
        }
        [current appendString:sub];
    }];
    if (current.length > 0) [chunks addObject:[current copy]];
    return chunks;
}

BOOL zxDispatchUnicodeHIDText(NSString *text) {
    if (![text isKindOfClass:[NSString class]] || text.length == 0) {
        return NO;
    }
    ZXHIDRuntime *rt = zxGetHIDRuntime();
    if (!rt || !rt->client || !rt->createUnicode || !rt->dispatchEvent) {
        return NO;
    }
    NSArray<NSString *> *chunks = zxChunkUnicodeText(text, 64);
    if (chunks.count == 0) return NO;

    zxBlackoutBeginInput();
    __block BOOL ok = YES;
    dispatch_sync(rt->queue, ^{
        for (NSString *chunk in chunks) {
            NSData *payload = [chunk dataUsingEncoding:NSUTF16LittleEndianStringEncoding];
            if (!payload || payload.length == 0 || payload.length > UINT32_MAX) {
                ok = NO;
                break;
            }
            ZXHIDEventRef event = rt->createUnicode(
                kCFAllocatorDefault,
                mach_absolute_time(),
                (const uint8_t *)payload.bytes,
                (uint32_t)payload.length,
                kZXUnicodeEncodingUTF16LE,
                0
            );
            if (!event) {
                ok = NO;
                break;
            }
            if (rt->setInteger) rt->setInteger(event, 4, 1);
            if (rt->setSenderID) rt->setSenderID(event, kZXSyntheticSenderID);
            rt->dispatchEvent(rt->client, event);
            CFRelease(event);
            if (chunks.count > 1) usleep(15000);
        }
    });
    zxBlackoutEndInput();
    return ok;
}

static BOOL zxDispatchConsumerButton(uint16_t usage, NSUInteger durationMs) {
    ZXHIDRuntime *rt = zxGetHIDRuntime();
    if (!rt || !rt->client || !rt->createKeyboard || !rt->dispatchEvent) return NO;
    __block BOOL ok = NO;
    dispatch_sync(rt->queue, ^{
        ZXHIDEventRef down = rt->createKeyboard(kCFAllocatorDefault, mach_absolute_time(),
                                                kZXHIDPageConsumer, usage, true, 0);
        if (!down) return;
        if (rt->setInteger) rt->setInteger(down, 4, 1);
        if (rt->setSenderID) rt->setSenderID(down, kZXSyntheticSenderID);
        rt->dispatchEvent(rt->client, down);
        CFRelease(down);

        NSUInteger holdMs = (durationMs < 20) ? 20 : durationMs;
        usleep((useconds_t)(holdMs * 1000));

        ZXHIDEventRef up = rt->createKeyboard(kCFAllocatorDefault, mach_absolute_time(),
                                              kZXHIDPageConsumer, usage, false, 0);
        if (!up) return;
        if (rt->setInteger) rt->setInteger(up, 4, 1);
        if (rt->setSenderID) rt->setSenderID(up, kZXSyntheticSenderID);
        rt->dispatchEvent(rt->client, up);
        CFRelease(up);
        ok = YES;
    });
    return ok;
}

// ---------------------------------------------------------------------------
// 2. Display Brightness, Blackout Mode & Screen Lock / Wake State
// ---------------------------------------------------------------------------

static volatile BOOL sZXBlackoutActive = NO;
static volatile BOOL sZXBlackoutWakeOnTouch = YES;
static volatile BOOL sZXPanelPoweredOff = NO;
static volatile int sZXBlackoutMethodCode = 0; // 0=none, 1=iomfb_panel_off, 2=brightness_floor
static BOOL sZXIdleSleepPrevented = NO;
static float sZXSavedBrightness = -1.0f;
static NSNumber *sZXSavedAutoBrightness = nil;
static dispatch_source_t sZXBlackoutTimer = nil;
static dispatch_source_t sZXInputCloseTimer = nil;
static CFAbsoluteTime sZXInputWindowEnds = 0;

static NSString *zxBlackoutMethodName(void) {
    int code = sZXBlackoutMethodCode;
    if (code == 1) return @"iomfb_panel_off";
    if (code == 2) return @"brightness_floor";
    return @"none";
}

static dispatch_queue_t zxBlackoutQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.iossfp.blackout", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static NSNumber *zxReadBacklightMicroAmps(void) {
    typedef CFMutableDictionaryRef (*MatchingFn)(const char *);
    typedef mach_port_t (*GetSvcFn)(mach_port_t, CFDictionaryRef);
    typedef kern_return_t (*CopyPropsFn)(mach_port_t, CFMutableDictionaryRef *, CFAllocatorRef, uint32_t);
    typedef kern_return_t (*ReleaseFn)(mach_port_t);
    static MatchingFn fnMatch = NULL;
    static GetSvcFn fnGetSvc = NULL;
    static CopyPropsFn fnCopy = NULL;
    static ReleaseFn fnRel = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        if (!h) return;
        fnMatch = (MatchingFn)dlsym(h, "IOServiceMatching");
        fnGetSvc = (GetSvcFn)dlsym(h, "IOServiceGetMatchingService");
        fnCopy = (CopyPropsFn)dlsym(h, "IORegistryEntryCreateCFProperties");
        fnRel = (ReleaseFn)dlsym(h, "IOObjectRelease");
    });
    if (!fnMatch || !fnGetSvc || !fnCopy || !fnRel) return nil;
    mach_port_t svc = fnGetSvc(0, fnMatch("AppleARMBacklight"));
    if (!svc) return nil;
    CFMutableDictionaryRef raw = NULL;
    kern_return_t kr = fnCopy(svc, &raw, kCFAllocatorDefault, 0);
    fnRel(svc);
    if (kr != KERN_SUCCESS || !raw) return nil;
    NSDictionary *props = (__bridge_transfer NSDictionary *)raw;
    NSDictionary *params = [props[@"IODisplayParameters"] isKindOfClass:[NSDictionary class]] ? props[@"IODisplayParameters"] : nil;
    NSDictionary *bma = [params[@"BrightnessMicroAmps"] isKindOfClass:[NSDictionary class]] ? params[@"BrightnessMicroAmps"] : nil;
    id val = bma[@"value"];
    return [val isKindOfClass:[NSNumber class]] ? (NSNumber *)val : nil;
}

static id zxBrightnessClientMain(void) {
    id backlight = zxSharedInstanceOfClass("SBBacklightController");
    id ivarClient = zxIvarObject(backlight, "_brightnessSystemClient");
    if (ivarClient) return ivarClient;

    static id sDirectClient = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        zxOpenFramework("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness");
        Class cls = objc_getClass("BrightnessSystemClient");
        if (cls) {
            @try {
                sDirectClient = [[cls alloc] init];
            } @catch (__unused NSException *exc) {
                sDirectClient = nil;
            }
        }
    });
    return sDirectClient;
}

static void zxLoadBrightnessSymbols(ZXBKSBrightnessGetFn *outGet, ZXBKSBrightnessSetFn *outSet) {
    static ZXBKSBrightnessGetFn getFn = NULL;
    static ZXBKSBrightnessSetFn setFn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *bks = zxOpenFramework("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices");
        if (!bks) bks = RTLD_DEFAULT;
        getFn = (ZXBKSBrightnessGetFn)dlsym(bks, "BKSDisplayBrightnessGetCurrent");
        if (!getFn) getFn = (ZXBKSBrightnessGetFn)dlsym(bks, "PSBKSDisplayBrightnessGetCurrent");
        setFn = (ZXBKSBrightnessSetFn)dlsym(bks, "BKSDisplayBrightnessSet");
        if (!setFn) setFn = (ZXBKSBrightnessSetFn)dlsym(bks, "PSBKSDisplayBrightnessSet");
    });
    if (outGet) *outGet = getFn;
    if (outSet) *outSet = setFn;
}

static float zxGetBrightnessMain(void) {
    ZXBKSBrightnessGetFn getFn = NULL;
    zxLoadBrightnessSymbols(&getFn, NULL);
    if (getFn) {
        float val = getFn();
        if (isfinite(val) && val >= 0.0f && val <= 1.0f) return val;
    }
    return (float)[UIScreen mainScreen].brightness;
}

static BOOL zxSetBrightnessMain(float level) {
    if (level < 0.0f) level = 0.0f;
    if (level > 1.0f) level = 1.0f;
    ZXBKSBrightnessSetFn setFn = NULL;
    zxLoadBrightnessSymbols(NULL, &setFn);
    if (setFn) {
        setFn(level, true);
    }
    @try {
        [UIScreen mainScreen].brightness = level;
    } @catch (__unused NSException *exc) {
    }
    return YES;
}

static BOOL zxSetBrightnessFactorMain(NSNumber *factor) {
    id client = zxBrightnessClientMain();
    SEL setPropSel = @selector(setProperty:forKey:);
    if (!client || ![client respondsToSelector:setPropSel]) return NO;
    @try {
        // Must pass a plain NSNumber to DisplayBrightnessFactor (passing an NSDictionary
        // to CoreBrightness fade properties crashes backboardd CBColorModuleiOS on iOS 15).
        return ((BOOL (*)(id, SEL, id, id))objc_msgSend)(client, setPropSel, factor, @"DisplayBrightnessFactor");
    } @catch (__unused NSException *exc) {
    }
    return NO;
}

static NSNumber *zxGetBrightnessAutoMain(void) {
    id client = zxBrightnessClientMain();
    SEL copyPropSel = @selector(copyPropertyForKey:);
    if (!client || ![client respondsToSelector:copyPropSel]) return nil;
    @try {
        id val = [(id<ZXPrivateSelectors>)client copyPropertyForKey:@"DisplayBrightnessAuto"];
        if ([val isKindOfClass:[NSNumber class]]) return (NSNumber *)val;
    } @catch (__unused NSException *exc) {
    }
    return nil;
}

static BOOL zxSetBrightnessAutoMain(BOOL enabled) {
    id client = zxBrightnessClientMain();
    SEL setPropSel = @selector(setProperty:forKey:);
    if (!client || ![client respondsToSelector:setPropSel]) return NO;
    @try {
        return ((BOOL (*)(id, SEL, id, id))objc_msgSend)(client, setPropSel, @(enabled ? 1 : 0), @"DisplayBrightnessAuto");
    } @catch (__unused NSException *exc) {
    }
    return NO;
}

static void zxSetIdleSleepPreventedMain(BOOL prevented) {
    if (sZXIdleSleepPrevented == prevented) return;
    id backlight = zxSharedInstanceOfClass("SBBacklightController");
    SEL sel = prevented ? @selector(preventIdleSleep) : @selector(allowIdleSleep);
    if (backlight && [backlight respondsToSelector:sel]) {
        @try {
            ((void (*)(id, SEL))objc_msgSend)(backlight, sel);
            sZXIdleSleepPrevented = prevented;
        } @catch (__unused NSException *exc) {
        }
    }
}

static void zxWakeDisplayMain(void) {
    id backlight = zxSharedInstanceOfClass("SBBacklightController");
    @try {
        SEL turnOnSel = @selector(turnOnScreenFullyWithBacklightSource:);
        SEL setStateSel = @selector(setBacklightState:source:);
        SEL animSel = @selector(_animateBacklightToFactor:duration:source:silently:completion:);
        if (backlight && [backlight respondsToSelector:turnOnSel]) {
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(backlight, turnOnSel, 3);
        } else if (backlight && [backlight respondsToSelector:setStateSel]) {
            ((void (*)(id, SEL, NSInteger, NSInteger))objc_msgSend)(backlight, setStateSel, 1, 3);
        }
        if (backlight && [backlight respondsToSelector:animSel]) {
            ((void (*)(id, SEL, float, double, NSInteger, BOOL, id))objc_msgSend)(
                backlight, animSel, 1.0f, 0.0, 3, YES, nil);
        }
    } @catch (__unused NSException *exc) {
    }
    UIApplication *app = [UIApplication sharedApplication];
    SEL undimSel = @selector(undim);
    if ([app respondsToSelector:undimSel]) {
        @try {
            ((void (*)(id, SEL))objc_msgSend)(app, undimSel);
        } @catch (__unused NSException *exc) {
        }
    }
    Class awayCls = objc_getClass("SBAwayController");
    SEL sharedAwaySel = @selector(sharedAwayController);
    if (awayCls && [awayCls respondsToSelector:sharedAwaySel]) {
        id away = ((id (*)(id, SEL))objc_msgSend)((id)awayCls, sharedAwaySel);
        if (away && [away respondsToSelector:undimSel]) {
            @try {
                ((void (*)(id, SEL))objc_msgSend)(away, undimSel);
            } @catch (__unused NSException *exc) {
            }
        }
    }
}

static NSDictionary *zxScreenStateMain(void) {
    id springBoard = [UIApplication sharedApplication];
    id lockMgr = zxSharedInstanceOfClass("SBLockScreenManager");
    id lockAgg = zxSharedInstanceOfClass("SBLockStateAggregator");
    id backlight = zxSharedInstanceOfClass("SBBacklightController");

    BOOL locked = NO, lockedKnown = NO;
    for (NSString *selName in @[@"isUILocked", @"isLocked", @"isSecurelyLocked", @"isDeviceLocked"]) {
        SEL sel = NSSelectorFromString(selName);
        BOOL v = NO;
        if (zxReadBoolSel(lockMgr, sel, &v) || zxReadBoolSel(springBoard, sel, &v)) {
            locked = locked || v;
            lockedKnown = YES;
        }
    }

    BOOL lockVisible = NO;
    for (NSString *selName in @[@"isLockScreenVisible", @"isLockScreenActive", @"isShowingLockScreen"]) {
        SEL sel = NSSelectorFromString(selName);
        BOOL v = NO;
        if (zxReadBoolSel(lockMgr, sel, &v) || zxReadBoolSel(springBoard, sel, &v)) {
            lockVisible = lockVisible || v;
        }
    }

    NSInteger rawLockState = 0;
    BOOL hasRawLockState = zxReadIntSel(lockAgg, @selector(lockState), &rawLockState);
    if (hasRawLockState && !lockedKnown && rawLockState != 0) {
        locked = YES;
    }
    BOOL passcodeLocked = hasRawLockState ? (((NSUInteger)rawLockState & 2u) != 0) : NO;

    BOOL screenOn = YES;
    BOOL screenOnKnown = NO;
    if (zxReadBoolSel(backlight, @selector(screenIsOn), &screenOn)) {
        screenOnKnown = YES;
    }
    NSInteger backlightState = -1;
    if (zxReadIntSel(backlight, @selector(backlightState), &backlightState) && !screenOnKnown) {
        screenOn = (backlightState != 0);
    }

    BOOL dimmed = NO;
    zxReadBoolSel(backlight, @selector(screenIsDim), &dimmed);

    float brightness = zxGetBrightnessMain();
    NSNumber *microAmps = zxReadBacklightMicroAmps();
    NSMutableDictionary *state = [@{
        @"ok": @YES,
        @"locked": @(locked),
        @"passcode_locked": @(passcodeLocked),
        @"lock_screen_visible": @(lockVisible),
        @"screen_on": @(screenOn),
        @"dimmed": @(dimmed),
        @"brightness": @(brightness),
        @"blackout": @((BOOL)sZXBlackoutActive),
        @"blackout_method": zxBlackoutMethodName(),
        @"wake_on_touch": @((BOOL)sZXBlackoutWakeOnTouch),
    } mutableCopy];
    if (microAmps) {
        state[@"backlight_microamps"] = microAmps;
        state[@"panel_lit"] = @(microAmps.integerValue > 0);
    }
    return state;
}

static BOOL zxPasscodeLockedMain(void) {
    id lockAgg = zxSharedInstanceOfClass("SBLockStateAggregator");
    NSInteger rawLockState = 0;
    if (zxReadIntSel(lockAgg, @selector(lockState), &rawLockState)) {
        return (((NSUInteger)rawLockState & 2u) != 0);
    }
    return NO;
}

static void zxDismissCoverSheetMain(void) {
    if (zxPasscodeLockedMain()) return;
    id pres = zxSharedInstanceOfClass("SBCoverSheetPresentationManager");
    SEL sel = @selector(setCoverSheetPresented:animated:withCompletion:);
    if (pres && [pres respondsToSelector:sel]) {
        @try {
            ((void (*)(id, SEL, BOOL, BOOL, id))objc_msgSend)(pres, sel, NO, NO, nil);
        } @catch (__unused NSException *exc) {
        }
    }
}

static void zxRequestUIUnlockMain(void) {
    zxWakeDisplayMain();
    if (zxPasscodeLockedMain()) return;
    id lockMgr = zxSharedInstanceOfClass("SBLockScreenManager");
    SEL unlockSel = @selector(unlockUIFromSource:withOptions:);
    if (lockMgr && [lockMgr respondsToSelector:unlockSel]) {
        @try {
            NSDictionary *opts = @{
                @"SBUIUnlockOptionsStartFadeInAnimation": @YES,
                @"SBUIUnlockOptionsTurnOnScreenFirstKey": @YES,
            };
            ((void (*)(id, SEL, NSUInteger, NSDictionary *))objc_msgSend)(lockMgr, unlockSel, 0, opts);
        } @catch (__unused NSException *exc) {
        }
    }
    zxDismissCoverSheetMain();
}

BOOL zxSimulateHomeButtonFallback(void) {
    __block BOOL invoked = NO;
    zxRunOnMainThread(^{
        UIApplication *app = [UIApplication sharedApplication];
        SEL sel = @selector(_simulateHomeButtonPressWithCompletion:);
        if ([app respondsToSelector:sel]) {
            @try {
                ((void (*)(id, SEL, dispatch_block_t))objc_msgSend)(app, sel, ^{});
                invoked = YES;
            } @catch (__unused NSException *exc) {
            }
        }
    });
    return invoked;
}

static BOOL zxIsShowingHomeScreenMain(void) {
    BOOL showing = NO;
    if (zxReadBoolSel([UIApplication sharedApplication], @selector(isShowingHomescreen), &showing)) {
        return showing;
    }
    return NO;
}

static void zxCancelBlackoutTimersLocked(void) {
    if (sZXBlackoutTimer) {
        dispatch_source_cancel(sZXBlackoutTimer);
        sZXBlackoutTimer = nil;
    }
    if (sZXInputCloseTimer) {
        dispatch_source_cancel(sZXInputCloseTimer);
        sZXInputCloseTimer = nil;
    }
}

static void zxScheduleBlackoutInputCloseLocked(NSTimeInterval delaySec) {
    if (sZXInputCloseTimer) {
        dispatch_source_cancel(sZXInputCloseTimer);
        sZXInputCloseTimer = nil;
    }
    sZXInputCloseTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, zxBlackoutQueue());
    dispatch_source_set_timer(sZXInputCloseTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (uint64_t)(20 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(sZXInputCloseTimer, ^{
        if (sZXInputCloseTimer) {
            dispatch_source_cancel(sZXInputCloseTimer);
            sZXInputCloseTimer = nil;
        }
        if (!sZXBlackoutActive || !sZXPanelPoweredOff) return;
        if (CFAbsoluteTimeGetCurrent() < sZXInputWindowEnds) return;
        sZXInputWindowEnds = 0;
        zxRunnerDeviceHealth(@{@"action": @"set_panel_power", @"on": @NO}, 3.0);
        usleep(50000);
        if (sZXBlackoutActive && CFAbsoluteTimeGetCurrent() >= sZXInputWindowEnds) {
            NSNumber *uA = zxReadBacklightMicroAmps();
            if (uA && uA.integerValue > 0) {
                zxRunnerDeviceHealth(@{@"action": @"set_panel_power", @"on": @NO, @"cycle": @YES}, 3.0);
            }
        }
    });
    dispatch_resume(sZXInputCloseTimer);
}

static void zxApplyBlackoutMainEnter(BOOL wakeOnTouch) {
    if (!sZXBlackoutActive) {
        float cur = zxGetBrightnessMain();
        if (cur > 0.05f) sZXSavedBrightness = cur;
        NSNumber *autoVal = zxGetBrightnessAutoMain();
        if (autoVal) sZXSavedAutoBrightness = autoVal;
    }
    zxSetBrightnessAutoMain(NO);
    zxSetBrightnessFactorMain(@0);
    zxSetBrightnessMain(0.0f);
    zxSetIdleSleepPreventedMain(YES);
    sZXBlackoutWakeOnTouch = wakeOnTouch;
    sZXBlackoutActive = YES;
}

static void zxApplyBlackoutMainExit(void) {
    sZXBlackoutActive = NO;
    sZXBlackoutMethodCode = 0;
    zxSetBrightnessFactorMain(@1);
    if (sZXSavedAutoBrightness) {
        zxSetBrightnessAutoMain([sZXSavedAutoBrightness boolValue]);
        sZXSavedAutoBrightness = nil;
    }
    zxSetIdleSleepPreventedMain(NO);
    zxWakeDisplayMain();
    float restore = (sZXSavedBrightness > 0.05f) ? sZXSavedBrightness : 0.35f;
    zxSetBrightnessMain(restore);
}

static void zxEnforceBlackoutStepLocked(void) {
    if (!sZXBlackoutActive) return;
    if (CFAbsoluteTimeGetCurrent() < sZXInputWindowEnds) return;
    NSNumber *uA = zxReadBacklightMicroAmps();
    if (uA && uA.integerValue == 0) return;

    zxRunOnMainThread(^{
        if (!sZXBlackoutActive) return;
        zxSetBrightnessAutoMain(NO);
        zxSetBrightnessFactorMain(@0);
        zxSetBrightnessMain(0.0f);
    });
    if (sZXPanelPoweredOff) {
        zxRunnerDeviceHealth(@{@"action": @"set_panel_power", @"on": @NO, @"cycle": @YES}, 5.0);
    }
}

static void zxStartBlackoutGuardTimerLocked(void) {
    if (sZXBlackoutTimer) {
        dispatch_source_cancel(sZXBlackoutTimer);
        sZXBlackoutTimer = nil;
    }
    sZXBlackoutTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, zxBlackoutQueue());
    dispatch_source_set_timer(sZXBlackoutTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                              (uint64_t)(3 * NSEC_PER_SEC),
                              (uint64_t)(250 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(sZXBlackoutTimer, ^{
        zxEnforceBlackoutStepLocked();
    });
    dispatch_resume(sZXBlackoutTimer);
}

static BOOL zxApplyBlackout(BOOL enabled, BOOL wakeOnTouch) {
    dispatch_sync(zxBlackoutQueue(), ^{
        if (enabled) {
            if (sZXInputCloseTimer) {
                dispatch_source_cancel(sZXInputCloseTimer);
                sZXInputCloseTimer = nil;
            }
            sZXInputWindowEnds = 0;

            zxRunOnMainThread(^{
                zxApplyBlackoutMainEnter(wakeOnTouch);
            });

            NSDictionary *panelRes = zxRunnerDeviceHealth(@{@"action": @"set_panel_power", @"on": @NO}, 5.0);
            BOOL panelOk = [panelRes[@"ok"] boolValue];
            usleep(80000);
            NSNumber *uA = zxReadBacklightMicroAmps();
            if (panelOk && uA && uA.integerValue > 0) {
                panelRes = zxRunnerDeviceHealth(@{@"action": @"set_panel_power", @"on": @NO, @"cycle": @YES}, 5.0);
                panelOk = [panelRes[@"ok"] boolValue];
                usleep(80000);
                uA = zxReadBacklightMicroAmps();
            }
            sZXPanelPoweredOff = panelOk || (uA != nil && uA.integerValue == 0);
            if ((uA && uA.integerValue == 0) || panelOk) {
                sZXBlackoutMethodCode = 1;
            } else {
                sZXBlackoutMethodCode = 2;
            }
            zxStartBlackoutGuardTimerLocked();
        } else {
            sZXBlackoutActive = NO;
            sZXInputWindowEnds = 0;
            zxCancelBlackoutTimersLocked();
            if (sZXPanelPoweredOff) {
                zxRunnerDeviceHealth(@{@"action": @"set_panel_power", @"on": @YES}, 5.0);
                sZXPanelPoweredOff = NO;
            }
            zxRunOnMainThread(^{
                zxApplyBlackoutMainExit();
            });
        }
    });
    return YES;
}

void zxBlackoutBeginInput(void) {
    if (!sZXBlackoutActive || !sZXBlackoutWakeOnTouch || !sZXPanelPoweredOff) return;
    if ([NSThread isMainThread]) return;
    dispatch_sync(zxBlackoutQueue(), ^{
        if (!sZXBlackoutActive || !sZXBlackoutWakeOnTouch || !sZXPanelPoweredOff) return;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL alreadyPowered = (sZXInputWindowEnds > now);
        sZXInputWindowEnds = now + 2.0;
        if (!alreadyPowered) {
            zxRunnerDeviceHealth(@{@"action": @"set_panel_power", @"on": @YES}, 3.0);
            usleep(250000);
        }
        zxScheduleBlackoutInputCloseLocked(2.1);
    });
}

void zxBlackoutEndInput(void) {
    if (!sZXBlackoutActive || !sZXBlackoutWakeOnTouch || !sZXPanelPoweredOff) return;
    if ([NSThread isMainThread]) return;
    dispatch_sync(zxBlackoutQueue(), ^{
        if (!sZXBlackoutActive || !sZXBlackoutWakeOnTouch || !sZXPanelPoweredOff) return;
        if (sZXInputWindowEnds <= 0) return;
        sZXInputWindowEnds = CFAbsoluteTimeGetCurrent() + 0.40;
        zxScheduleBlackoutInputCloseLocked(0.45);
    });
}

BOOL zxExitBlackoutMode(void) {
    if ([NSThread isMainThread]) {
        zxApplyBlackoutMainExit();
        dispatch_async(zxBlackoutQueue(), ^{
            sZXInputWindowEnds = 0;
            zxCancelBlackoutTimersLocked();
            if (sZXPanelPoweredOff) {
                zxRunnerDeviceHealth(@{@"action": @"set_panel_power", @"on": @YES}, 5.0);
                sZXPanelPoweredOff = NO;
            }
        });
        return YES;
    }
    return zxApplyBlackout(NO, YES);
}

void zxRegisterBlackoutSafetyButton(long usage) {
    if (!sZXBlackoutActive) return;
    // Normalize Home button usage 64 / 74 -> 64; VolUp=233, VolDown=234.
    long normalized = (usage == 74) ? 64 : usage;
    if (normalized != 64 && normalized != 233 && normalized != 234) return;

    static NSMutableArray<NSNumber *> *recent = nil;
    static CFTimeInterval lastTs = 0;
    CFTimeInterval now = CACurrentMediaTime();
    if (!recent) recent = [NSMutableArray array];
    if (now - lastTs > 1.5) [recent removeAllObjects];
    lastTs = now;
    [recent addObject:@(normalized)];
    while (recent.count > 3) [recent removeObjectAtIndex:0];

    if (recent.count == 3) {
        long a = [recent[0] longValue], b = [recent[1] longValue], c = [recent[2] longValue];
        BOOL matched = (a == 64 && b == 64 && c == 64) || (a == 233 && b == 234 && c == 233);
        if (matched) {
            [recent removeAllObjects];
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                zxApplyBlackout(NO, YES);
            });
        }
    }
}

// ---------------------------------------------------------------------------
// 3. Volume & Mute Control
// ---------------------------------------------------------------------------

static id zxAVSystemController(void) {
    Class cls = objc_getClass("AVSystemController");
    SEL sel = @selector(sharedAVSystemController);
    if (cls && [cls respondsToSelector:sel]) {
        return ((id (*)(id, SEL))objc_msgSend)((id)cls, sel);
    }
    return nil;
}

static NSDictionary *zxGetVolumeMain(void) {
    id ctrl = zxAVSystemController();
    float vol = -1.0f;
    BOOL muted = NO;
    if (ctrl) {
        SEL getSel = @selector(getVolume:forCategory:);
        if ([ctrl respondsToSelector:getSel]) {
            @try {
                float v = 0.0f;
                float *vPtr = &v;
                NSString *cat = @"Audio/Video";
                NSMethodSignature *sig = [ctrl methodSignatureForSelector:getSel];
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                inv.target = ctrl;
                inv.selector = getSel;
                [inv setArgument:&vPtr atIndex:2];
                [inv setArgument:&cat atIndex:3];
                [inv invoke];
                vol = v;
            } @catch (__unused NSException *exc) {
            }
        }
    }
    id ringer = zxSharedInstanceOfClass("SBRingerControl");
    if (!zxReadBoolSel(ringer, @selector(isRingerMuted), &muted)) {
        muted = (vol >= 0.0f && vol <= 0.001f);
    }
    if (vol < 0.0f) {
        return @{@"ok": @NO, @"error": @"AVSystemController unavailable"};
    }
    return @{@"ok": @YES, @"volume": @(vol), @"muted": @(muted)};
}

static NSDictionary *zxSetVolumeMain(float level) {
    if (level < 0.0f) level = 0.0f;
    if (level > 1.0f) level = 1.0f;
    id ctrl = zxAVSystemController();
    if (!ctrl) return @{@"ok": @NO, @"error": @"AVSystemController unavailable"};
    SEL setSel = @selector(setVolumeTo:forCategory:);
    if (![ctrl respondsToSelector:setSel]) {
        return @{@"ok": @NO, @"error": @"setVolumeTo:forCategory: unavailable"};
    }
    @try {
        NSString *cat = @"Audio/Video";
        NSMethodSignature *sig = [ctrl methodSignatureForSelector:setSel];
        NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
        inv.target = ctrl;
        inv.selector = setSel;
        [inv setArgument:&level atIndex:2];
        [inv setArgument:&cat atIndex:3];
        [inv invoke];
    } @catch (NSException *exc) {
        return @{@"ok": @NO, @"error": exc.reason ?: @"setVolume exception"};
    }
    return @{@"ok": @YES, @"volume": @(level)};
}

static NSDictionary *zxSetMuteMain(BOOL muted) {
    BOOL ringerOk = NO;
    id ringer = zxSharedInstanceOfClass("SBRingerControl");
    SEL muteSel = @selector(setRingerMuted:);
    if (ringer && [ringer respondsToSelector:muteSel]) {
        @try {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(ringer, muteSel, muted);
            ringerOk = YES;
        } @catch (__unused NSException *exc) {
        }
    }
    NSDictionary *volRes = muted ? zxSetVolumeMain(0.0f) : zxGetVolumeMain();
    return @{
        @"ok": @(ringerOk || [volRes[@"ok"] boolValue]),
        @"muted": @(muted),
        @"ringer_updated": @(ringerOk),
        @"volume": volRes[@"volume"] ?: @(-1),
    };
}

// ---------------------------------------------------------------------------
// 4. Open URL / URL Scheme
// ---------------------------------------------------------------------------

static NSDictionary *zxOpenURLMain(NSString *urlString) {
    if (![urlString isKindOfClass:[NSString class]] || urlString.length == 0) {
        return @{@"ok": @NO, @"error": @"Empty URL"};
    }
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        return @{@"ok": @NO, @"error": [NSString stringWithFormat:@"Invalid URL: %@", urlString]};
    }

    UIApplication *app = [UIApplication sharedApplication];
    SEL openOptsSel = @selector(openURL:options:completionHandler:);
    if ([app respondsToSelector:openOptsSel]) {
        __block BOOL done = NO;
        __block BOOL success = NO;
        [app openURL:url options:@{} completionHandler:^(BOOL ok) {
            success = ok;
            done = YES;
        }];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1.2];
        while (!done && [deadline timeIntervalSinceNow] > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        }
        if (success) {
            return @{@"ok": @YES, @"url": urlString, @"method": @"UIApplication"};
        }
    }

    Class wsCls = objc_getClass("LSApplicationWorkspace");
    SEL defSel = @selector(defaultWorkspace);
    SEL sensSel = @selector(openSensitiveURL:withOptions:);
    if (wsCls && [wsCls respondsToSelector:defSel]) {
        id ws = ((id (*)(id, SEL))objc_msgSend)((id)wsCls, defSel);
        if (ws && [ws respondsToSelector:sensSel]) {
            @try {
                NSMethodSignature *sig = [ws methodSignatureForSelector:sensSel];
                NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                inv.target = ws;
                inv.selector = sensSel;
                NSURL *u = url;
                NSDictionary *opts = @{};
                [inv setArgument:&u atIndex:2];
                [inv setArgument:&opts atIndex:3];
                [inv invoke];
                BOOL ok = YES;
                if (strcmp(sig.methodReturnType, @encode(BOOL)) == 0) {
                    [inv getReturnValue:&ok];
                }
                if (ok) {
                    return @{@"ok": @YES, @"url": urlString, @"method": @"LSApplicationWorkspace"};
                }
            } @catch (__unused NSException *exc) {
            }
        }
    }

    return @{@"ok": @NO, @"error": @"Unable to open URL", @"url": urlString};
}

// ---------------------------------------------------------------------------
// 5. Network Control (Airplane Mode, Wi-Fi, Cellular Data)
// ---------------------------------------------------------------------------

static id zxRadiosPreferences(void) {
    Class cls = objc_getClass("RadiosPreferences");
    if (!cls) {
        zxOpenFramework("/System/Library/PrivateFrameworks/AppSupport.framework/AppSupport");
        cls = objc_getClass("RadiosPreferences");
    }
    if (!cls) return nil;
    @try {
        return [[cls alloc] init];
    } @catch (__unused NSException *exc) {
        return nil;
    }
}

static BOOL zxGetAirplaneMain(BOOL *outVal) {
    id ctrl = zxSharedInstanceOfClass("SBAirplaneModeController");
    if (zxReadBoolSel(ctrl, @selector(isInAirplaneMode), outVal)) return YES;
    id radios = zxRadiosPreferences();
    if (radios) {
        if ([radios respondsToSelector:@selector(refresh)]) {
            ((void (*)(id, SEL))objc_msgSend)(radios, @selector(refresh));
        }
        return zxReadBoolSel(radios, @selector(airplaneMode), outVal);
    }
    return NO;
}

static BOOL zxSetAirplaneMain(BOOL enabled) {
    id ctrl = zxSharedInstanceOfClass("SBAirplaneModeController");
    SEL sbSel = @selector(setInAirplaneMode:);
    if (ctrl && [ctrl respondsToSelector:sbSel]) {
        @try {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(ctrl, sbSel, enabled);
            return YES;
        } @catch (__unused NSException *exc) {
        }
    }
    id radios = zxRadiosPreferences();
    SEL setSel = @selector(setAirplaneMode:);
    if (radios && [radios respondsToSelector:setSel]) {
        @try {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(radios, setSel, enabled);
            if ([radios respondsToSelector:@selector(synchronize)]) {
                ((void (*)(id, SEL))objc_msgSend)(radios, @selector(synchronize));
            }
            return YES;
        } @catch (__unused NSException *exc) {
        }
    }
    return NO;
}

static BOOL zxGetWiFiMain(BOOL *outVal) {
    id mgr = zxSharedInstanceOfClass("SBWiFiManager");
    if (zxReadBoolSel(mgr, @selector(wiFiEnabled), outVal)) return YES;
    if (zxReadBoolSel(mgr, @selector(isPowered), outVal)) return YES;
    void *mwf = zxOpenFramework("/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi");
    if (mwf) {
        ZXWiFiManagerCreateFn createFn = (ZXWiFiManagerCreateFn)dlsym(mwf, "WiFiManagerClientCreate");
        ZXWiFiManagerCopyPropFn copyFn = (ZXWiFiManagerCopyPropFn)dlsym(mwf, "WiFiManagerClientCopyProperty");
        if (createFn && copyFn) {
            void *client = createFn(kCFAllocatorDefault, 0);
            if (client) {
                CFTypeRef prop = copyFn(client, CFSTR("AllowEnable"));
                BOOL ok = NO;
                if (prop && CFGetTypeID(prop) == CFBooleanGetTypeID()) {
                    if (outVal) *outVal = CFBooleanGetValue((CFBooleanRef)prop) ? YES : NO;
                    ok = YES;
                }
                if (prop) CFRelease(prop);
                CFRelease(client);
                if (ok) return YES;
            }
        }
    }
    return NO;
}

static BOOL zxSetWiFiMain(BOOL enabled) {
    id mgr = zxSharedInstanceOfClass("SBWiFiManager");
    BOOL touched = NO;
    if (mgr) {
        @try {
            if ([mgr respondsToSelector:@selector(setPowered:)]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(mgr, @selector(setPowered:), enabled);
                touched = YES;
            }
            if ([mgr respondsToSelector:@selector(setWiFiEnabled:)]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(mgr, @selector(setWiFiEnabled:), enabled);
                touched = YES;
            }
        } @catch (__unused NSException *exc) {
        }
    }
    if (touched) return YES;

    void *mwf = zxOpenFramework("/System/Library/PrivateFrameworks/MobileWiFi.framework/MobileWiFi");
    if (mwf) {
        ZXWiFiManagerCreateFn createFn = (ZXWiFiManagerCreateFn)dlsym(mwf, "WiFiManagerClientCreate");
        ZXWiFiManagerSetPropFn setFn = (ZXWiFiManagerSetPropFn)dlsym(mwf, "WiFiManagerClientSetProperty");
        if (createFn && setFn) {
            void *client = createFn(kCFAllocatorDefault, 0);
            if (client) {
                Boolean ok = setFn(client, CFSTR("AllowEnable"), enabled ? kCFBooleanTrue : kCFBooleanFalse);
                CFRelease(client);
                return ok ? YES : NO;
            }
        }
    }
    return NO;
}

static BOOL zxGetCellularMain(BOOL *outVal) {
    void *ct = zxOpenFramework("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony");
    if (ct) {
        ZXCTCellularGetFn getFn = (ZXCTCellularGetFn)dlsym(ct, "CTCellularDataPlanGetIsEnabled");
        if (getFn) {
            if (outVal) *outVal = getFn() ? YES : NO;
            return YES;
        }
    }
    Class cls = objc_getClass("PSCellularDataSettingsDetail");
    if (cls && [cls respondsToSelector:@selector(isEnabled)]) {
        return zxReadBoolSel((id)cls, @selector(isEnabled), outVal);
    }
    return NO;
}

static BOOL zxSetCellularMain(BOOL enabled) {
    void *ct = zxOpenFramework("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony");
    if (ct) {
        ZXCTCellularSetFn setFn = (ZXCTCellularSetFn)dlsym(ct, "CTCellularDataPlanSetIsEnabled");
        if (setFn) {
            setFn(enabled ? true : false);
            return YES;
        }
    }
    Class cls = objc_getClass("PSCellularDataSettingsDetail");
    SEL setSel = @selector(setEnabled:);
    if (cls && [cls respondsToSelector:setSel]) {
        @try {
            ((void (*)(id, SEL, BOOL))objc_msgSend)((id)cls, setSel, enabled);
            return YES;
        } @catch (__unused NSException *exc) {
        }
    }
    return NO;
}

static NSDictionary *zxNetworkStateMain(void) {
    NSMutableDictionary *res = [NSMutableDictionary dictionaryWithObject:@YES forKey:@"ok"];
    BOOL v = NO;
    if (zxGetAirplaneMain(&v)) res[@"airplane"] = @(v);
    if (zxGetWiFiMain(&v)) res[@"wifi"] = @(v);
    if (zxGetCellularMain(&v)) res[@"cellular"] = @(v);
    return res;
}

// ---------------------------------------------------------------------------
// 5b. System VPN Control (VPNPreferences.bundle / VPNConnectionStore)
// ---------------------------------------------------------------------------

static id zxVPNConnectionStoreMain(void) {
    Class storeCls = objc_getClass("VPNConnectionStore");
    if (!storeCls) {
        @try {
            NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/PreferenceBundles/VPNPreferences.bundle"];
            if (bundle && ![bundle isLoaded]) {
                [bundle load];
            }
        } @catch (__unused NSException *exc) {
        }
        storeCls = objc_getClass("VPNConnectionStore");
    }
    if (!storeCls) return nil;
    SEL sharedSel = @selector(sharedInstance);
    if ([storeCls respondsToSelector:sharedSel]) {
        @try {
            return ((id (*)(id, SEL))objc_msgSend)((id)storeCls, sharedSel);
        } @catch (__unused NSException *exc) {
        }
    }
    return nil;
}

static NSString *zxReadStringSel(id target, SEL sel) {
    if (!target || ![target respondsToSelector:sel]) return nil;
    @try {
        id val = ((id (*)(id, SEL))objc_msgSend)(target, sel);
        return [val isKindOfClass:[NSString class]] ? (NSString *)val : nil;
    } @catch (__unused NSException *exc) {
        return nil;
    }
}

static unsigned long long zxReadU64Sel(id target, SEL sel, unsigned long long fallback) {
    if (!target || ![target respondsToSelector:sel]) return fallback;
    @try {
        return ((unsigned long long (*)(id, SEL))objc_msgSend)(target, sel);
    } @catch (__unused NSException *exc) {
        return fallback;
    }
}

static NSDictionary *zxSerializeVPNConnection(id conn) {
    NSString *name = zxReadStringSel(conn, @selector(displayName)) ?: @"";
    NSString *sid = zxReadStringSel(conn, @selector(serviceID)) ?: @"";
    NSString *statusText = zxReadStringSel(conn, @selector(statusText)) ?: @"";
    BOOL connected = NO;
    zxReadBoolSel(conn, @selector(connected), &connected);
    unsigned long long grade = zxReadU64Sel(conn, @selector(grade), 0);
    return @{
        @"name": name,
        @"service_id": sid,
        @"grade": @(grade),
        @"connected": @(connected),
        @"status_text": statusText,
    };
}

static NSArray *zxCollectVPNConnectionsMain(id store) {
    if (!store) return @[];
    NSMutableArray *list = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];

    void (^addConn)(id) = ^(id conn) {
        if (!conn) return;
        NSString *sid = zxReadStringSel(conn, @selector(serviceID));
        NSString *name = zxReadStringSel(conn, @selector(displayName));
        NSString *key = sid.length ? sid : (name.length ? name : [NSString stringWithFormat:@"%p", conn]);
        if ([seen containsObject:key]) return;
        [seen addObject:key];
        [list addObject:conn];
    };

    if ([store respondsToSelector:@selector(allConnections)]) {
        @try {
            id all = ((id (*)(id, SEL))objc_msgSend)(store, @selector(allConnections));
            if ([all isKindOfClass:[NSArray class]]) {
                for (id c in (NSArray *)all) addConn(c);
            }
        } @catch (__unused NSException *exc) {
        }
    }

    SEL listGradeSel = @selector(vpnServicesForCurrentSetWithGrade:);
    SEL curGradeSel = @selector(currentConnectionWithGrade:);
    for (unsigned long long grade = 0; grade <= 4; grade++) {
        if ([store respondsToSelector:curGradeSel]) {
            @try {
                id cur = ((id (*)(id, SEL, unsigned long long))objc_msgSend)(store, curGradeSel, grade);
                addConn(cur);
            } @catch (__unused NSException *exc) {
            }
        }
        if ([store respondsToSelector:listGradeSel]) {
            @try {
                id arr = ((id (*)(id, SEL, unsigned long long))objc_msgSend)(store, listGradeSel, grade);
                if ([arr isKindOfClass:[NSArray class]]) {
                    for (id c in (NSArray *)arr) addConn(c);
                }
            } @catch (__unused NSException *exc) {
            }
        }
    }
    return list;
}

static id zxCurrentVPNConnectionMain(id store) {
    if (!store) return nil;
    SEL onlyGradeSel = @selector(currentOnlyConnectionGrade);
    SEL curSel = @selector(currentConnectionWithGrade:);
    if ([store respondsToSelector:onlyGradeSel] && [store respondsToSelector:curSel]) {
        @try {
            unsigned long long grade = ((unsigned long long (*)(id, SEL))objc_msgSend)(store, onlyGradeSel);
            id cur = ((id (*)(id, SEL, unsigned long long))objc_msgSend)(store, curSel, grade);
            if (cur) return cur;
        } @catch (__unused NSException *exc) {
        }
    }
    NSArray *all = zxCollectVPNConnectionsMain(store);
    for (id conn in all) {
        BOOL connected = NO;
        if (zxReadBoolSel(conn, @selector(connected), &connected) && connected) {
            return conn;
        }
    }
    return all.firstObject;
}

static NSDictionary *zxGetVPNStateMain(void) {
    id store = zxVPNConnectionStoreMain();
    if (!store) {
        return @{@"ok": @NO, @"error": @"VPNConnectionStore unavailable"};
    }
    NSArray *conns = zxCollectVPNConnectionsMain(store);
    NSMutableArray *items = [NSMutableArray arrayWithCapacity:conns.count];
    BOOL anyConnected = NO;
    id activeConn = zxCurrentVPNConnectionMain(store);
    for (id conn in conns) {
        NSDictionary *info = zxSerializeVPNConnection(conn);
        [items addObject:info];
        if ([info[@"connected"] boolValue]) {
            anyConnected = YES;
            activeConn = conn;
        }
    }
    NSDictionary *activeInfo = activeConn ? zxSerializeVPNConnection(activeConn) : nil;
    return @{
        @"ok": @YES,
        @"connected": @(anyConnected),
        @"active_name": activeInfo[@"name"] ?: @"",
        @"active_service_id": activeInfo[@"service_id"] ?: @"",
        @"status_text": activeInfo[@"status_text"] ?: @"",
        @"vpns": items,
    };
}

static NSDictionary *zxSetVPNMain(BOOL enabled, NSString *targetName) {
    id store = zxVPNConnectionStoreMain();
    if (!store) {
        return @{@"ok": @NO, @"error": @"VPNConnectionStore unavailable"};
    }
    id target = nil;
    if (targetName.length > 0) {
        NSArray *all = zxCollectVPNConnectionsMain(store);
        for (id conn in all) {
            NSString *name = zxReadStringSel(conn, @selector(displayName)) ?: @"";
            NSString *sid = zxReadStringSel(conn, @selector(serviceID)) ?: @"";
            if ([name isEqualToString:targetName] || [sid isEqualToString:targetName]) {
                target = conn;
                break;
            }
        }
        if (!target) {
            for (id conn in all) {
                NSString *name = zxReadStringSel(conn, @selector(displayName)) ?: @"";
                if ([name caseInsensitiveCompare:targetName] == NSOrderedSame) {
                    target = conn;
                    break;
                }
            }
        }
        if (!target) {
            return @{@"ok": @NO, @"error": [NSString stringWithFormat:@"VPN not found: %@", targetName]};
        }
        if (enabled && [store respondsToSelector:@selector(setActiveVPNID:withGrade:)]) {
            NSString *sid = zxReadStringSel(target, @selector(serviceID));
            if (sid.length > 0) {
                unsigned long long grade = zxReadU64Sel(target, @selector(grade), 0);
                @try {
                    ((void (*)(id, SEL, NSString *, unsigned long long))objc_msgSend)(
                        store, @selector(setActiveVPNID:withGrade:), sid, grade);
                } @catch (__unused NSException *exc) {
                }
            }
        }
    } else {
        target = zxCurrentVPNConnectionMain(store);
        if (!target) {
            return @{@"ok": @NO, @"error": @"No VPN configuration found on device"};
        }
    }

    SEL actionSel = enabled ? @selector(connect) : @selector(disconnect);
    if (![target respondsToSelector:actionSel]) {
        return @{@"ok": @NO, @"error": enabled ? @"VPN connect selector unavailable" : @"VPN disconnect selector unavailable"};
    }
    @try {
        ((void (*)(id, SEL))objc_msgSend)(target, actionSel);
    } @catch (NSException *exc) {
        return @{@"ok": @NO, @"error": exc.reason ?: @"VPN toggle exception"};
    }
    NSDictionary *info = zxSerializeVPNConnection(target);
    return @{
        @"ok": @YES,
        @"enabled": @(enabled),
        @"name": info[@"name"] ?: @"",
        @"service_id": info[@"service_id"] ?: @"",
        @"connected": info[@"connected"] ?: @NO,
        @"status_text": info[@"status_text"] ?: @"",
    };
}

// ---------------------------------------------------------------------------
// 5c. SpringBoard System Alert Inspection & On-Demand Dismissal
// ---------------------------------------------------------------------------

static UIAlertController *zxFindPresentedAlertControllerMain(void) {
    UIApplication *app = [UIApplication sharedApplication];
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *win in ((UIWindowScene *)scene).windows) {
            UIViewController *vc = win.rootViewController;
            int depth = 0;
            while (vc && depth < 16) {
                if ([vc isKindOfClass:[UIAlertController class]]) {
                    return (UIAlertController *)vc;
                }
                vc = vc.presentedViewController;
                depth++;
            }
        }
    }
    return nil;
}

static void zxActiveSystemAlertMain(id *outItem, UIAlertController **outController) {
    id item = nil;
    UIAlertController *ac = nil;

    id ctrl = zxSharedInstanceOfClass("SBAlertItemsController");
    if (ctrl) {
        if ([ctrl respondsToSelector:@selector(visibleAlertItem)]) {
            @try {
                item = ((id (*)(id, SEL))objc_msgSend)(ctrl, @selector(visibleAlertItem));
            } @catch (__unused NSException *exc) {
            }
        }
        if (!item) {
            item = zxIvarObject(ctrl, "_visibleAlertItem");
        }
    }
    if (item && [item respondsToSelector:@selector(alertController)]) {
        @try {
            id candidate = ((id (*)(id, SEL))objc_msgSend)(item, @selector(alertController));
            if ([candidate isKindOfClass:[UIAlertController class]]) {
                ac = (UIAlertController *)candidate;
            }
        } @catch (__unused NSException *exc) {
        }
    }
    if (!ac) {
        ac = zxFindPresentedAlertControllerMain();
    }
    if (outItem) *outItem = item;
    if (outController) *outController = ac;
}

static NSArray<NSString *> *zxAlertButtonTitles(UIAlertController *ac) {
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    if (!ac) return titles;
    for (UIAlertAction *action in ac.actions) {
        [titles addObject:(action.title ?: @"")];
    }
    return titles;
}

static NSDictionary *zxGetSystemAlertMain(void) {
    id item = nil;
    UIAlertController *ac = nil;
    zxActiveSystemAlertMain(&item, &ac);
    if (!item && !ac) {
        return @{
            @"ok": @YES,
            @"present": @NO,
            @"title": @"",
            @"message": @"",
            @"buttons": @[],
        };
    }
    NSString *title = ac.title ?: @"";
    NSString *message = ac.message ?: @"";
    NSArray<NSString *> *buttons = zxAlertButtonTitles(ac);
    return @{
        @"ok": @YES,
        @"present": @YES,
        @"title": title,
        @"message": message,
        @"buttons": buttons,
        @"item_class": item ? NSStringFromClass([item class]) : @"",
    };
}

static UIAlertAction *zxPickAlertAction(UIAlertController *ac, NSString *requestedTitle) {
    if (!ac || ac.actions.count == 0) return nil;
    if (requestedTitle.length > 0) {
        for (UIAlertAction *a in ac.actions) {
            if (a.title && [a.title isEqualToString:requestedTitle]) return a;
        }
        for (UIAlertAction *a in ac.actions) {
            if (a.title && [a.title caseInsensitiveCompare:requestedTitle] == NSOrderedSame) return a;
        }
        return nil;
    }
    for (UIAlertAction *a in ac.actions) {
        if (a.style == UIAlertActionStyleCancel) return a;
    }
    NSArray<NSString *> *safeLabels = @[
        @"取消", @"关闭", @"稍后", @"以后", @"好", @"确定",
        @"Cancel", @"Close", @"Later", @"Not Now", @"Dismiss", @"OK"
    ];
    for (NSString *label in safeLabels) {
        for (UIAlertAction *a in ac.actions) {
            if (a.title && [a.title caseInsensitiveCompare:label] == NSOrderedSame) return a;
        }
    }
    if (ac.actions.count == 1) {
        return ac.actions.firstObject;
    }
    return nil;
}

static NSDictionary *zxDismissSystemAlertMain(NSString *requestedButton) {
    id item = nil;
    UIAlertController *ac = nil;
    zxActiveSystemAlertMain(&item, &ac);
    if (!item && !ac) {
        return @{@"ok": @YES, @"dismissed": @NO, @"reason": @"no_active_alert"};
    }
    NSString *title = ac.title ?: @"";
    NSArray<NSString *> *buttons = zxAlertButtonTitles(ac);

    if (ac) {
        UIAlertAction *chosen = zxPickAlertAction(ac, requestedButton);
        if (requestedButton.length > 0 && !chosen) {
            return @{
                @"ok": @NO,
                @"dismissed": @NO,
                @"error": [NSString stringWithFormat:@"Alert button not found: %@", requestedButton],
                @"title": title,
                @"buttons": buttons,
            };
        }
        if (chosen && [ac respondsToSelector:@selector(_dismissWithAction:)]) {
            @try {
                ((void (*)(id, SEL, id))objc_msgSend)(ac, @selector(_dismissWithAction:), chosen);
                return @{
                    @"ok": @YES,
                    @"dismissed": @YES,
                    @"title": title,
                    @"button": chosen.title ?: @"",
                    @"method": @"_dismissWithAction:",
                };
            } @catch (__unused NSException *exc) {
            }
        }
        if (requestedButton.length == 0 && [ac respondsToSelector:@selector(_dismissWithCancelAction)]) {
            @try {
                ((void (*)(id, SEL))objc_msgSend)(ac, @selector(_dismissWithCancelAction));
                return @{
                    @"ok": @YES,
                    @"dismissed": @YES,
                    @"title": title,
                    @"button": chosen.title ?: @"",
                    @"method": @"_dismissWithCancelAction",
                };
            } @catch (__unused NSException *exc) {
            }
        }
    } else if (requestedButton.length > 0) {
        return @{
            @"ok": @NO,
            @"dismissed": @NO,
            @"error": @"Active alert has no inspectable UIAlertController for button match",
        };
    }

    if (item) {
        if ([item respondsToSelector:@selector(deactivateForButton)]) {
            @try {
                ((void (*)(id, SEL))objc_msgSend)(item, @selector(deactivateForButton));
                return @{@"ok": @YES, @"dismissed": @YES, @"title": title, @"button": @"", @"method": @"deactivateForButton"};
            } @catch (__unused NSException *exc) {
            }
        }
        if ([item respondsToSelector:@selector(deactivate)]) {
            @try {
                ((void (*)(id, SEL))objc_msgSend)(item, @selector(deactivate));
                return @{@"ok": @YES, @"dismissed": @YES, @"title": title, @"button": @"", @"method": @"deactivate"};
            } @catch (__unused NSException *exc) {
            }
        }
        id ctrl = zxSharedInstanceOfClass("SBAlertItemsController");
        if (ctrl && [ctrl respondsToSelector:@selector(deactivateAlertItem:)]) {
            @try {
                ((void (*)(id, SEL, id))objc_msgSend)(ctrl, @selector(deactivateAlertItem:), item);
                return @{@"ok": @YES, @"dismissed": @YES, @"title": title, @"button": @"", @"method": @"deactivateAlertItem:"};
            } @catch (__unused NSException *exc) {
            }
        }
    }

    if (ac) {
        @try {
            [ac dismissViewControllerAnimated:NO completion:nil];
            return @{@"ok": @YES, @"dismissed": @YES, @"title": title, @"button": @"", @"method": @"dismissViewControllerAnimated:"};
        } @catch (__unused NSException *exc) {
        }
    }

    return @{@"ok": @NO, @"dismissed": @NO, @"error": @"Unable to dismiss active system alert", @"title": title, @"buttons": buttons};
}

// ---------------------------------------------------------------------------
// 6. Unified Dispatcher for TASK_DEVICE_CONTROL (51)
// ---------------------------------------------------------------------------

NSDictionary *zxHandleDeviceControlRequest(NSDictionary *request) {
    NSString *action = [request[@"action"] isKindOfClass:[NSString class]] ? request[@"action"] : @"";
    if (action.length == 0) {
        return @{@"ok": @NO, @"error": @"Missing action"};
    }

    if ([action isEqualToString:@"open_url"]) {
        NSString *url = [request[@"url"] isKindOfClass:[NSString class]] ? request[@"url"] : @"";
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{ res = zxOpenURLMain(url); });
        return res;
    }

    if ([action isEqualToString:@"get_screen_state"]) {
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{ res = zxScreenStateMain(); });
        return res;
    }

    if ([action isEqualToString:@"set_blackout"]) {
        id enabledObj = request[@"enabled"];
        if (![enabledObj isKindOfClass:[NSNumber class]]) {
            return @{@"ok": @NO, @"error": @"enabled must be boolean"};
        }
        BOOL enabled = [enabledObj boolValue];
        BOOL wakeOnTouch = ![request[@"wake_on_touch"] isKindOfClass:[NSNumber class]] || [request[@"wake_on_touch"] boolValue];
        zxApplyBlackout(enabled, wakeOnTouch);
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{
            res = zxScreenStateMain();
        });
        return res;
    }

    if ([action isEqualToString:@"unlock_screen"]) {
        __block NSDictionary *before = nil;
        __block BOOL passcodeLocked = NO;
        zxRunOnMainThread(^{
            before = zxScreenStateMain();
        });
        if (sZXBlackoutActive) zxApplyBlackout(NO, YES);
        zxRunOnMainThread(^{
            passcodeLocked = zxPasscodeLockedMain();
        });
        if (passcodeLocked) {
            return @{
                @"ok": @NO,
                @"unlocked": @NO,
                @"passcode_locked": @YES,
                @"error": @"Device is passcode locked; passwordless unlock cannot bypass passcode",
                @"before_state": before ?: @{},
            };
        }
        __block NSDictionary *after = before;
        for (int attempt = 0; attempt < 3; attempt++) {
            zxRunOnMainThread(^{
                zxRequestUIUnlockMain();
            });
            usleep(180000);
            zxRunOnMainThread(^{
                after = zxScreenStateMain();
            });
            if (![after[@"locked"] boolValue] && [after[@"screen_on"] boolValue]) {
                break;
            }
            if (attempt == 1) {
                zxDispatchConsumerButton(0x40, 80);
                usleep(200000);
            }
        }
        BOOL unlocked = ![after[@"locked"] boolValue] && [after[@"screen_on"] boolValue];
        return @{
            @"ok": @(unlocked),
            @"unlocked": @(unlocked),
            @"passcode_locked": @([after[@"passcode_locked"] boolValue]),
            @"before_state": before ?: @{},
            @"after_state": after ?: @{},
            @"error": unlocked ? @"" : @"Screen remained locked after unlock attempts",
        };
    }

    if ([action isEqualToString:@"wake_screen"]) {
        BOOL goHome = [request[@"go_home"] isKindOfClass:[NSNumber class]] && [request[@"go_home"] boolValue];
        BOOL wantUnlock = ![request[@"unlock"] isKindOfClass:[NSNumber class]] || [request[@"unlock"] boolValue];
        __block NSDictionary *before = nil;
        __block BOOL passcodeLocked = NO;
        zxRunOnMainThread(^{
            before = zxScreenStateMain();
        });
        if (sZXBlackoutActive) {
            zxApplyBlackout(NO, YES);
        } else {
            zxRunOnMainThread(^{
                zxWakeDisplayMain();
            });
        }
        zxRunOnMainThread(^{
            passcodeLocked = zxPasscodeLockedMain();
        });
        if (wantUnlock && !passcodeLocked) {
            BOOL wasLocked = [before[@"locked"] boolValue] || [before[@"lock_screen_visible"] boolValue];
            if (wasLocked) {
                for (int attempt = 0; attempt < 3; attempt++) {
                    zxRunOnMainThread(^{ zxRequestUIUnlockMain(); });
                    usleep(160000);
                    __block NSDictionary *cur = nil;
                    zxRunOnMainThread(^{ cur = zxScreenStateMain(); });
                    if (![cur[@"locked"] boolValue] && [cur[@"screen_on"] boolValue]) break;
                    if (attempt == 1) {
                        zxDispatchConsumerButton(0x40, 80);
                        usleep(180000);
                    }
                }
            }
        }
        if (goHome) {
            __block BOOL atHome = NO;
            zxRunOnMainThread(^{ atHome = zxIsShowingHomeScreenMain(); });
            if (!atHome) {
                BOOL sent = zxDispatchConsumerButton(0x40, 80);
                usleep(250000);
                zxRunOnMainThread(^{ atHome = zxIsShowingHomeScreenMain(); });
                if (!sent || !atHome) {
                    zxSimulateHomeButtonFallback();
                    usleep(200000);
                }
            }
        }
        __block NSDictionary *after = nil;
        zxRunOnMainThread(^{ after = zxScreenStateMain(); });
        BOOL unlocked = ![after[@"locked"] boolValue] && [after[@"screen_on"] boolValue];
        return @{
            @"ok": @YES,
            @"unlocked": @(unlocked),
            @"passcode_locked": @([after[@"passcode_locked"] boolValue]),
            @"before_state": before ?: @{},
            @"after_state": after ?: @{},
        };
    }

    if ([action isEqualToString:@"get_brightness"]) {
        __block float val = 0.0f;
        zxRunOnMainThread(^{ val = zxGetBrightnessMain(); });
        return @{@"ok": @YES, @"brightness": @(val)};
    }

    if ([action isEqualToString:@"set_brightness"]) {
        id lvl = request[@"level"];
        if (![lvl isKindOfClass:[NSNumber class]] || !isfinite([lvl doubleValue])) {
            return @{@"ok": @NO, @"error": @"level must be finite number 0..1"};
        }
        float val = (float)[lvl doubleValue];
        if (val < 0.0f) val = 0.0f;
        if (val > 1.0f) val = 1.0f;
        if (sZXBlackoutActive && val > 0.0f) {
            zxApplyBlackout(NO, YES);
        }
        zxRunOnMainThread(^{
            zxSetBrightnessMain(val);
        });
        return @{@"ok": @YES, @"brightness": @(val)};
    }

    if ([action isEqualToString:@"get_volume"]) {
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{ res = zxGetVolumeMain(); });
        return res;
    }

    if ([action isEqualToString:@"set_volume"]) {
        id lvl = request[@"level"];
        if (![lvl isKindOfClass:[NSNumber class]] || !isfinite([lvl doubleValue])) {
            return @{@"ok": @NO, @"error": @"level must be finite number 0..1"};
        }
        float val = (float)[lvl doubleValue];
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{ res = zxSetVolumeMain(val); });
        return res;
    }

    if ([action isEqualToString:@"set_mute"]) {
        BOOL muted = [request[@"muted"] isKindOfClass:[NSNumber class]] ? [request[@"muted"] boolValue] : YES;
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{ res = zxSetMuteMain(muted); });
        return res;
    }

    if ([action isEqualToString:@"get_network_state"]) {
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{ res = zxNetworkStateMain(); });
        return res;
    }

    if ([action isEqualToString:@"get_vpn_state"]) {
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{ res = zxGetVPNStateMain(); });
        return res;
    }

    if ([action isEqualToString:@"set_vpn"]) {
        id enabledObj = request[@"enabled"];
        if (![enabledObj isKindOfClass:[NSNumber class]]) {
            return @{@"ok": @NO, @"error": @"enabled must be boolean"};
        }
        BOOL enabled = [enabledObj boolValue];
        NSString *name = [request[@"name"] isKindOfClass:[NSString class]] ? request[@"name"] : nil;
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{ res = zxSetVPNMain(enabled, name); });
        return res;
    }

    if ([action isEqualToString:@"get_system_alert"]) {
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{ res = zxGetSystemAlertMain(); });
        return res;
    }

    if ([action isEqualToString:@"dismiss_system_alert"]) {
        NSString *button = [request[@"button"] isKindOfClass:[NSString class]] ? request[@"button"] : nil;
        __block NSDictionary *res = nil;
        zxRunOnMainThread(^{ res = zxDismissSystemAlertMain(button); });
        return res;
    }

    if ([action isEqualToString:@"set_network"]) {
        id airplane = request[@"airplane"];
        id wifi = request[@"wifi"];
        id cellular = request[@"cellular"];
        if (!airplane && !wifi && !cellular) {
            return @{@"ok": @NO, @"error": @"Specify at least one of airplane, wifi, cellular"};
        }
        __block NSMutableDictionary *applied = [NSMutableDictionary dictionary];
        __block BOOL allOk = YES;
        __block NSDictionary *after = nil;
        zxRunOnMainThread(^{
            if ([airplane isKindOfClass:[NSNumber class]]) {
                BOOL ok = zxSetAirplaneMain([airplane boolValue]);
                applied[@"airplane"] = @(ok);
                if (!ok) allOk = NO;
            }
            if ([wifi isKindOfClass:[NSNumber class]]) {
                BOOL ok = zxSetWiFiMain([wifi boolValue]);
                applied[@"wifi"] = @(ok);
                if (!ok) allOk = NO;
            }
            if ([cellular isKindOfClass:[NSNumber class]]) {
                BOOL ok = zxSetCellularMain([cellular boolValue]);
                applied[@"cellular"] = @(ok);
                if (!ok) allOk = NO;
            }
            after = zxNetworkStateMain();
        });
        NSMutableDictionary *out = [after mutableCopy];
        out[@"ok"] = @(allOk);
        out[@"applied"] = applied;
        if (!allOk) out[@"error"] = @"One or more network settings could not be applied";
        return out;
    }

    if ([action isEqualToString:@"get_device_health"] ||
        [action isEqualToString:@"configure_device_health"] ||
        [action isEqualToString:@"get_process_memory"] ||
        [action isEqualToString:@"get_system_metrics"] ||
        [action isEqualToString:@"safe_reboot"]) {
        double timeout = [action isEqualToString:@"get_system_metrics"] ? 45.0 : 20.0;
        return zxRunnerDeviceHealth(request, timeout);
    }

    if ([action isEqualToString:@"trim_worker_memory"]) {
        NSMutableDictionary *payload = [@{@"action": @"trim_memory"} mutableCopy];
        for (NSString *key in @[@"clearCurrentFrame", @"clearTemplates", @"releaseOcr", @"clearOcrCache", @"maxMemoryMb"]) {
            if (request[key] && request[key] != [NSNull null]) {
                payload[key] = request[key];
            }
        }
        NSString *err = nil;
        NSDictionary *res = [[ZXPaddleOCRBridge sharedBridge] sendWorkerJSON:payload timeout:10.0 error:&err];
        if (!res) {
            return @{@"ok": @NO, @"error": err ?: @"trim_worker_memory failed"};
        }
        return res;
    }

    if ([action isEqualToString:@"set_worker_config"]) {
        NSMutableDictionary *payload = [@{@"action": @"worker_config"} mutableCopy];
        for (NSString *key in @[@"ocrThreads", @"nice", @"maxMemoryMb"]) {
            if (request[key] && request[key] != [NSNull null]) {
                payload[key] = request[key];
            }
        }
        NSString *err = nil;
        NSDictionary *res = [[ZXPaddleOCRBridge sharedBridge] sendWorkerJSON:payload timeout:10.0 error:&err];
        if (!res) {
            return @{@"ok": @NO, @"error": err ?: @"set_worker_config failed"};
        }
        return res;
    }

    if ([action isEqualToString:@"play_script"]) {
        NSString *path = [request[@"path"] isKindOfClass:[NSString class]] ? request[@"path"] : @"";
        if (path.length == 0) {
            return @{@"ok": @NO, @"error": @"path is required"};
        }
        int repeat = [request[@"repeat"] isKindOfClass:[NSNumber class]] ? [request[@"repeat"] intValue] : 0;
        float speed = [request[@"speed"] isKindOfClass:[NSNumber class]] ? [request[@"speed"] floatValue] : 1.0f;
        float interval = [request[@"interval"] isKindOfClass:[NSNumber class]] ? [request[@"interval"] floatValue] : 0.0f;
        BOOL skipSettings = [request[@"skipSettings"] isKindOfClass:[NSNumber class]] && [request[@"skipSettings"] boolValue];
        NSError *playErr = nil;
        int rc = playScriptWithOptions((UInt8 *)path.UTF8String, repeat, speed, interval, skipSettings, &playErr);
        if (rc != 0 || playErr) {
            return @{@"ok": @NO, @"error": playErr.localizedDescription ?: @"play_script failed"};
        }
        return @{@"ok": @YES, @"path": path, @"skipSettings": @(skipSettings)};
    }

    if ([action isEqualToString:@"get_worker_stats"]) {
        NSString *err = nil;
        NSDictionary *res = [[ZXPaddleOCRBridge sharedBridge] sendWorkerJSON:@{@"action": @"worker_stats"} timeout:10.0 error:&err];
        if (!res) {
            return @{@"ok": @NO, @"error": err ?: @"get_worker_stats failed"};
        }
        return res;
    }

    if ([action isEqualToString:@"get_process_state"]) {
        NSString *bundleId = [request[@"bundleId"] isKindOfClass:[NSString class]] ? request[@"bundleId"] : @"";
        return zxProcessState(bundleId);
    }

    if ([action isEqualToString:@"list_running_apps"]) {
        NSArray<NSDictionary *> *apps = zxRunningApplicationsList();
        return @{@"ok": @YES, @"apps": apps ?: @[], @"count": @(apps.count)};
    }

    if ([action isEqualToString:@"clear_background_apps"]) {
        NSArray *whitelist = [request[@"whitelist"] isKindOfClass:[NSArray class]] ? request[@"whitelist"] : nil;
        return zxClearBackgroundApps(whitelist);
    }

    if ([action isEqualToString:@"run_shell_capture"]) {
        NSString *cmd = [request[@"command"] isKindOfClass:[NSString class]] ? request[@"command"] : @"";
        if (cmd.length == 0 || cmd.length > 8192) {
            return @{@"ok": @NO, @"error": @"command must be 1..8192 characters"};
        }
        double timeoutMs = [request[@"timeoutMs"] isKindOfClass:[NSNumber class]] ? [request[@"timeoutMs"] doubleValue] : 10000.0;
        if (!isfinite(timeoutMs) || timeoutMs < 100.0) timeoutMs = 100.0;
        if (timeoutMs > 30000.0) timeoutMs = 30000.0;
        NSUInteger maxBytes = [request[@"maxOutputBytes"] isKindOfClass:[NSNumber class]]
                              ? (NSUInteger)[request[@"maxOutputBytes"] unsignedIntegerValue] : 16384;
        if (maxBytes < 256) maxBytes = 256;
        if (maxBytes > 65536) maxBytes = 65536;

        char tmpl[] = "/tmp/iossfp-sh-XXXXXX";
        int fd = mkstemp(tmpl);
        if (fd < 0) {
            return @{@"ok": @NO, @"error": @"failed to create temporary output file"};
        }
        close(fd);
        NSString *outPath = [NSString stringWithUTF8String:tmpl];
        NSString *wrapped = [NSString stringWithFormat:@"( %@ ) > '%@' 2>&1", cmd, outPath];

        struct ZXShellState {
            pid_t pgid;
            volatile sig_atomic_t cancel;
            BOOL timedOut;
            ZXShellState() : pgid(0), cancel(0), timedOut(NO) {}
        };
        std::shared_ptr<ZXShellState> state = std::make_shared<ZXShellState>();
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                         dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0));
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutMs * NSEC_PER_MSEC)),
                                  DISPATCH_TIME_FOREVER, 50 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(timer, ^{
            state->timedOut = YES;
            state->cancel = 1;
            pid_t p = state->pgid;
            if (p > 0) kill(-p, SIGKILL);
        });
        dispatch_resume(timer);

        CFAbsoluteTime startTime = CFAbsoluteTimeGetCurrent();
        int exitCode = (int)system2Cancelable(wrapped.UTF8String, NULL, NULL, &state->pgid, &state->cancel);
        double elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0;
        dispatch_source_cancel(timer);
        BOOL timedOut = state->timedOut;

        NSData *rawOut = [NSData dataWithContentsOfFile:outPath options:0 error:nil] ?: [NSData data];
        unlink(tmpl);
        BOOL truncated = rawOut.length > maxBytes;
        NSData *sliced = truncated ? [rawOut subdataWithRange:NSMakeRange(0, maxBytes)] : rawOut;
        NSString *stdoutText = [[NSString alloc] initWithData:sliced encoding:NSUTF8StringEncoding];
        if (!stdoutText) {
            stdoutText = [[NSString alloc] initWithData:sliced encoding:NSISOLatin1StringEncoding] ?: @"";
        }
        return @{
            @"ok": @(!timedOut && exitCode == 0),
            @"exitCode": @(exitCode),
            @"timedOut": @(timedOut),
            @"stdout": stdoutText,
            @"truncated": @(truncated),
            @"elapsedMs": @(elapsedMs),
        };
    }

    return @{@"ok": @NO, @"error": [NSString stringWithFormat:@"Unknown action: %@", action]};
}
