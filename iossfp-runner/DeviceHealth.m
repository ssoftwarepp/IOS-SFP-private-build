#import "DeviceHealth.h"
#include <arpa/inet.h>
#include <dlfcn.h>
#include <ifaddrs.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <math.h>
#include <net/if.h>
#include <roothide.h>
#include <spawn.h>
#include <stdint.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;
extern int proc_listallpids(void *buffer, int buffersize);
extern int proc_name(int pid, void *buffer, uint32_t buffersize);
extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);

static NSString *const kHealthConfigPath = @"/var/mobile/Library/IOS-SFP/config/tweak/device_health.json";
static NSString *const kHealthStatePath = @"/var/mobile/Library/IOS-SFP/coreutils/ScriptRuntime/device_health_state.json";
static NSString *const kCrashReporterPath = @"/var/mobile/Library/Logs/CrashReporter";
static const NSUInteger kHistoryLimit = 1440;
static const NSUInteger kAlertLimit = 200;
static const NSTimeInterval kPolicyInterval = 30.0;
static const NSTimeInterval kSampleInterval = 60.0;

static dispatch_queue_t sHealthQueue = nil;
static dispatch_source_t sHealthTimer = nil;
static NSMutableDictionary *sConfig = nil;
static NSMutableArray<NSDictionary *> *sHistory = nil;
static NSMutableArray<NSDictionary *> *sAlerts = nil;
static NSMutableDictionary *sPolicy = nil;
static NSDate *sLastSample = nil;
static NSDate *sLastPersist = nil;
static NSDate *sLastCrashScan = nil;

// ---------------------------------------------------------------------------
// 1. Dynamic IOKit / AppleSMC Bridge
// ---------------------------------------------------------------------------

typedef struct {
    unsigned char major, minor, build;
    unsigned short release;
} ZXSMCVersion;

typedef struct {
    uint16_t version, length;
    uint32_t cpuLimit, gpuLimit, memoryLimit;
} ZXSMCLimits;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t dataAttributes;
} ZXSMCKeyInfo;

typedef struct {
    uint32_t key;
    struct {
        ZXSMCVersion version;
        ZXSMCLimits limits;
        ZXSMCKeyInfo keyInfo;
        uint8_t result, status, command;
        uint32_t data32;
        unsigned char bytes[120];
    } param;
} ZXSMCParam;

typedef struct {
    CFMutableDictionaryRef (*matching)(const char *);
    mach_port_t (*matchingService)(mach_port_t, CFDictionaryRef);
    kern_return_t (*copyProperties)(mach_port_t, CFMutableDictionaryRef *, CFAllocatorRef, uint32_t);
    kern_return_t (*open)(mach_port_t, task_port_t, uint32_t, mach_port_t *);
    kern_return_t (*callStruct)(mach_port_t, uint32_t, const void *, size_t, void *, size_t *);
    kern_return_t (*release)(mach_port_t);
} ZXIOKitFns;

static ZXIOKitFns *zxIOKit(void) {
    static ZXIOKitFns fns;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
        if (!handle) return;
        fns.matching = (CFMutableDictionaryRef (*)(const char *))dlsym(handle, "IOServiceMatching");
        fns.matchingService = (mach_port_t (*)(mach_port_t, CFDictionaryRef))dlsym(handle, "IOServiceGetMatchingService");
        fns.copyProperties = (kern_return_t (*)(mach_port_t, CFMutableDictionaryRef *, CFAllocatorRef, uint32_t))dlsym(handle, "IORegistryEntryCreateCFProperties");
        fns.open = (kern_return_t (*)(mach_port_t, task_port_t, uint32_t, mach_port_t *))dlsym(handle, "IOServiceOpen");
        fns.callStruct = (kern_return_t (*)(mach_port_t, uint32_t, const void *, size_t, void *, size_t *))dlsym(handle, "IOConnectCallStructMethod");
        fns.release = (kern_return_t (*)(mach_port_t))dlsym(handle, "IOObjectRelease");
    });
    return (fns.matching && fns.matchingService) ? &fns : NULL;
}

static NSDictionary *zxIORegistryProps(const char *serviceClass) {
    ZXIOKitFns *io = zxIOKit();
    if (!io || !io->copyProperties || !io->release) return nil;
    mach_port_t svc = io->matchingService(0, io->matching(serviceClass));
    if (!svc) return nil;
    CFMutableDictionaryRef props = NULL;
    kern_return_t kr = io->copyProperties(svc, &props, kCFAllocatorDefault, 0);
    io->release(svc);
    return (kr == KERN_SUCCESS && props) ? (__bridge_transfer NSDictionary *)props : nil;
}

static uint32_t zxFourCC(const char *k) {
    return ((uint32_t)(uint8_t)k[0] << 24) | ((uint32_t)(uint8_t)k[1] << 16) |
           ((uint32_t)(uint8_t)k[2] << 8) | (uint32_t)(uint8_t)k[3];
}

static mach_port_t zxSMCConn(void) {
    static mach_port_t conn = MACH_PORT_NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        ZXIOKitFns *io = zxIOKit();
        if (!io || !io->open || !io->callStruct || !io->release) return;
        mach_port_t svc = io->matchingService(0, io->matching("AppleSMC"));
        if (!svc) return;
        if (io->open(svc, mach_task_self(), 0, &conn) != KERN_SUCCESS) conn = MACH_PORT_NULL;
        io->release(svc);
    });
    return conn;
}

static BOOL zxSMCCall(ZXSMCParam *inParam, ZXSMCParam *outParam) {
    mach_port_t conn = zxSMCConn();
    ZXIOKitFns *io = zxIOKit();
    if (conn == MACH_PORT_NULL || !io || !io->callStruct) return NO;
    size_t outSize = sizeof(*outParam);
    return io->callStruct(conn, 2, inParam, sizeof(*inParam), outParam, &outSize) == KERN_SUCCESS &&
           outParam->param.result == 0;
}

static BOOL zxSMCKeyInfo(uint32_t key, ZXSMCKeyInfo *info) {
    ZXSMCParam inP = {0}, outP = {0};
    inP.key = key;
    inP.param.command = 9;
    if (!zxSMCCall(&inP, &outP) || outP.param.keyInfo.dataSize == 0) return NO;
    *info = outP.param.keyInfo;
    return YES;
}

static BOOL zxSMCRead(const char *keyName, void *bytes, uint32_t size) {
    ZXSMCParam inP = {0}, outP = {0};
    inP.key = zxFourCC(keyName);
    if (!zxSMCKeyInfo(inP.key, &inP.param.keyInfo)) return NO;
    inP.param.command = 5;
    if (!zxSMCCall(&inP, &outP)) return NO;
    uint32_t n = size < inP.param.keyInfo.dataSize ? size : inP.param.keyInfo.dataSize;
    memcpy(bytes, outP.param.bytes, n);
    return YES;
}

static BOOL zxSMCWriteDirect(const char *keyName, const void *bytes, uint32_t size) {
    ZXSMCParam inP = {0}, outP = {0};
    inP.key = zxFourCC(keyName);
    if (!zxSMCKeyInfo(inP.key, &inP.param.keyInfo) || inP.param.keyInfo.dataSize > sizeof(inP.param.bytes)) return NO;
    uint32_t n = size < inP.param.keyInfo.dataSize ? size : inP.param.keyInfo.dataSize;
    memcpy(inP.param.bytes, bytes, n);
    inP.param.command = 6;
    return zxSMCCall(&inP, &outP);
}

static int zxRunHelperSync(NSArray<NSString *> *args, BOOL useSudo) {
    NSString *helperPath = [jbroot(@"/usr/bin/iossfpb") copy];
    if (helperPath.length == 0 || access(helperPath.fileSystemRepresentation, X_OK) != 0) {
        helperPath = @"/var/jb/usr/bin/iossfpb";
    }
    if (access(helperPath.fileSystemRepresentation, X_OK) != 0) return -1;

    NSString *execPath = helperPath;
    NSMutableArray<NSString *> *fullArgs = [NSMutableArray array];
    if (useSudo && geteuid() != 0) {
        NSString *sudoPath = [jbroot(@"/usr/bin/sudo") copy];
        if (sudoPath.length == 0 || access(sudoPath.fileSystemRepresentation, X_OK) != 0) {
            sudoPath = @"/var/jb/usr/bin/sudo";
        }
        if (access(sudoPath.fileSystemRepresentation, X_OK) == 0) {
            execPath = sudoPath;
            [fullArgs addObject:@"sudo"];
            [fullArgs addObject:@"-n"];
            [fullArgs addObject:helperPath];
        } else {
            [fullArgs addObject:@"iossfpb"];
        }
    } else {
        [fullArgs addObject:@"iossfpb"];
    }
    [fullArgs addObjectsFromArray:args];

    size_t argc = fullArgs.count;
    char **argv = (char **)calloc(argc + 1, sizeof(char *));
    for (size_t i = 0; i < argc; i++) {
        argv[i] = (char *)fullArgs[i].UTF8String;
    }
    pid_t pid = 0;
    int err = posix_spawn(&pid, execPath.fileSystemRepresentation, NULL, NULL, argv, environ);
    free(argv);
    if (err != 0) return -1;
    int status = 0;
    waitpid(pid, &status, 0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}

static BOOL zxSetSMCChargeInhibit(BOOL inhibited) {
    uint32_t chte = inhibited ? 1u : 0u;
    if (zxSMCWriteDirect("CHTE", &chte, sizeof(chte))) {
        if (!inhibited) {
            uint8_t chie = 0;
            zxSMCWriteDirect("CHIE", &chie, sizeof(chie));
        }
        return YES;
    }
    // Fallback to sudo-privileged iossfpb when runner runs as mobile.
    return zxRunHelperSync(@[@"--smc-charge", inhibited ? @"1" : @"0"], YES) == 0;
}

typedef int (*ZXIOMFBMainDisplayFn)(void **);
typedef int (*ZXIOMFBPowerChangeFn)(void *, int);

static BOOL sPanelPoweredOffByRunner = NO;

static dispatch_queue_t zxPanelQueue(void) {
    static dispatch_queue_t q = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.iossfp.panel", DISPATCH_QUEUE_SERIAL);
    });
    return q;
}

static NSNumber *zxReadBacklightMicroAmpsRunner(void) {
    NSDictionary *props = zxIORegistryProps("AppleARMBacklight");
    NSDictionary *params = [props[@"IODisplayParameters"] isKindOfClass:[NSDictionary class]] ? props[@"IODisplayParameters"] : nil;
    NSDictionary *bma = [params[@"BrightnessMicroAmps"] isKindOfClass:[NSDictionary class]] ? params[@"BrightnessMicroAmps"] : nil;
    id val = bma[@"value"];
    return [val isKindOfClass:[NSNumber class]] ? (NSNumber *)val : nil;
}

static BOOL zxIOMFBSetPanelPowerDirect(BOOL on, int *outRC) {
    static ZXIOMFBMainDisplayFn mainDisplay = NULL;
    static ZXIOMFBPowerChangeFn requestPower = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer", RTLD_NOW);
        if (!handle) return;
        mainDisplay = (ZXIOMFBMainDisplayFn)dlsym(handle, "IOMobileFramebufferGetMainDisplay");
        requestPower = (ZXIOMFBPowerChangeFn)dlsym(handle, "IOMobileFramebufferRequestPowerChange");
    });
    if (!mainDisplay || !requestPower) {
        if (outRC) *outRC = -1;
        return NO;
    }
    void *fb = NULL;
    int rc = mainDisplay(&fb);
    if (rc != 0 || !fb) {
        if (outRC) *outRC = rc ? rc : -2;
        return NO;
    }
    rc = requestPower(fb, on ? 1 : 0);
    if (outRC) *outRC = rc;
    return rc == 0;
}

static BOOL zxSetPanelPowerLocked(BOOL on, BOOL cycle, NSString **outMethod, int *outRC) {
    int directRC = 0;
    BOOL ok = NO;
    NSString *method = @"unavailable";

    if (cycle && !on) {
        if (zxIOMFBSetPanelPowerDirect(YES, &directRC)) {
            usleep(200000);
            ok = zxIOMFBSetPanelPowerDirect(NO, &directRC);
            if (ok) method = @"iomfb_direct";
        }
        if (!ok) {
            if (zxRunHelperSync(@[@"--panel-power", @"cycle"], YES) == 0) {
                ok = YES;
                method = @"iomfb_sudo_helper";
            }
        }
    } else {
        if (zxIOMFBSetPanelPowerDirect(on, &directRC)) {
            ok = YES;
            method = @"iomfb_direct";
        } else if (zxRunHelperSync(@[@"--panel-power", on ? @"1" : @"0"], YES) == 0) {
            ok = YES;
            method = @"iomfb_sudo_helper";
        }
    }

    if (ok) {
        sPanelPoweredOffByRunner = !on;
    } else if (on) {
        sPanelPoweredOffByRunner = NO;
    }
    if (outMethod) *outMethod = method;
    if (outRC) *outRC = directRC;
    return ok;
}

static NSDictionary *zxHandleSetPanelPower(NSDictionary *params) {
    BOOL on = ![params[@"on"] isKindOfClass:[NSNumber class]] || [params[@"on"] boolValue];
    BOOL cycle = [params[@"cycle"] isKindOfClass:[NSNumber class]] && [params[@"cycle"] boolValue];
    __block BOOL ok = NO;
    __block NSString *method = @"unavailable";
    __block int directRC = 0;
    dispatch_sync(zxPanelQueue(), ^{
        ok = zxSetPanelPowerLocked(on, cycle, &method, &directRC);
    });
    NSMutableDictionary *out = [@{
        @"ok": @(ok),
        @"on": @(on),
        @"method": method ?: @"unavailable",
        @"direct_rc": @(directRC),
    } mutableCopy];
    NSNumber *uA = zxReadBacklightMicroAmpsRunner();
    if (uA) {
        out[@"backlight_microamps"] = uA;
        out[@"panel_lit"] = @(uA.integerValue > 0);
    }
    if (!ok) {
        out[@"error"] = @"IOMobileFramebufferRequestPowerChange unavailable";
    }
    return out;
}

// ---------------------------------------------------------------------------
// 2. Config, Persistence & Snapshot Helpers
// ---------------------------------------------------------------------------

static NSDictionary *zxDefaultHealthConfig(void) {
    return @{
        @"chargeLimit": @{@"enabled": @NO, @"low": @50, @"high": @80},
        @"chargeMode": @"auto",
        @"thermal": @{@"enabled": @NO, @"pauseChargingC": @40, @"throttleC": @43, @"dimC": @45, @"resumeC": @37},
        @"alerts": @{@"freeStorageMB": @2048, @"availableMemoryPercent": @8, @"temperatureC": @42},
    };
}

static id zxReadJSONFile(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil] : nil;
}

static void zxWriteJSONFile(NSString *path, id obj) {
    if (!obj) return;
    NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    if (!data) return;
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
                              withIntermediateDirectories:YES attributes:nil error:nil];
    [data writeToFile:path atomically:YES];
}

static NSMutableDictionary *zxMergeSection(NSDictionary *defaults, id overrides) {
    NSMutableDictionary *merged = [defaults mutableCopy];
    if ([overrides isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in (NSDictionary *)overrides) {
            id val = ((NSDictionary *)overrides)[k];
            if ([defaults[k] isKindOfClass:[NSDictionary class]]) {
                merged[k] = zxMergeSection(defaults[k], val);
            } else if (val && val != [NSNull null]) {
                merged[k] = val;
            }
        }
    }
    return merged;
}

static double zxNumVal(NSDictionary *dict, NSString *key, double fallback) {
    id v = [dict isKindOfClass:[NSDictionary class]] ? dict[key] : nil;
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : fallback;
}

static double zxCfgVal(NSString *section, NSString *key) {
    return zxNumVal(sConfig[section], key, zxNumVal(zxDefaultHealthConfig()[section], key, 0));
}

static BOOL zxCfgEnabled(NSString *section) {
    return [sConfig[section][@"enabled"] boolValue];
}

static NSNumber *zxNowMs(void) {
    return @((long long)(NSDate.date.timeIntervalSince1970 * 1000.0));
}

static void zxRecordAlert(NSString *kind, NSString *severity, NSString *message, NSDictionary *details) {
    NSMutableDictionary *entry = [@{
        @"time": zxNowMs(),
        @"kind": kind ?: @"",
        @"severity": severity ?: @"info",
        @"message": message ?: @"",
    } mutableCopy];
    if (details.count > 0) entry[@"details"] = details;
    [sAlerts addObject:entry];
    if (sAlerts.count > kAlertLimit) {
        [sAlerts removeObjectsInRange:NSMakeRange(0, sAlerts.count - kAlertLimit)];
    }
}

static int64_t zxSysctlI64(const char *name) {
    int64_t val = 0;
    size_t sz = sizeof(val);
    if (sysctlbyname(name, &val, &sz, NULL, 0) != 0) return -1;
    if (sz == sizeof(int32_t)) return *(int32_t *)&val;
    return val;
}

static NSString *zxThermalStateName(void) {
    switch (NSProcessInfo.processInfo.thermalState) {
        case NSProcessInfoThermalStateNominal: return @"nominal";
        case NSProcessInfoThermalStateFair: return @"fair";
        case NSProcessInfoThermalStateSerious: return @"serious";
        case NSProcessInfoThermalStateCritical: return @"critical";
    }
    return @"unknown";
}

static NSString *zxThermalSimMode(void) {
    id v = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("thermalSimulationMode"), CFSTR("com.apple.cltm")));
    return [v isKindOfClass:[NSString class]] ? (NSString *)v : @"off";
}

static void zxSetThermalSimMode(NSString *mode) {
    CFPreferencesSetAppValue(CFSTR("thermalSimulationMode"), (__bridge CFStringRef)mode, CFSTR("com.apple.cltm"));
    CFPreferencesAppSynchronize(CFSTR("com.apple.cltm"));
}

static void zxRequestSpringBoardBlackout(BOOL enabled) {
    NSDictionary *req = @{@"action": @"set_blackout", @"enabled": @(enabled)};
    NSData *json = [NSJSONSerialization dataWithJSONObject:req options:0 error:nil];
    if (!json) return;
    NSString *b64 = [json base64EncodedStringWithOptions:0];
    NSString *wire = [NSString stringWithFormat:@"51%@\r\n", b64];
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return;
    struct timeval tv = {2, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(6000);
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
        NSData *bytes = [wire dataUsingEncoding:NSUTF8StringEncoding];
        send(fd, bytes.bytes, bytes.length, 0);
        char buf[256];
        recv(fd, buf, sizeof(buf), 0);
    }
    close(fd);
}

static NSDictionary *zxBatterySnapshot(void) {
    NSDictionary *bat = zxIORegistryProps("AppleSmartBattery") ?: zxIORegistryProps("IOPMPowerSource");
    if (!bat) return @{@"available": @NO};
    NSDictionary *adapter = [bat[@"AdapterDetails"] isKindOfClass:[NSDictionary class]] ? bat[@"AdapterDetails"] : @{};
    NSDictionary *charger = [bat[@"ChargerData"] isKindOfClass:[NSDictionary class]] ? bat[@"ChargerData"] : @{};
    double design = zxNumVal(bat, @"DesignCapacity", 0);
    double nominal = zxNumVal(bat, @"NominalChargeCapacity", zxNumVal(bat, @"AppleRawMaxCapacity", 0));
    double adV = zxNumVal(adapter, @"AdapterVoltage", 0);
    double adI = zxNumVal(adapter, @"Current", 0);
    double volt = zxNumVal(bat, @"Voltage", 0);
    double amp = zxNumVal(bat, @"InstantAmperage", zxNumVal(bat, @"Amperage", 0));
    uint32_t chte = 0;
    uint8_t chie = 0;
    BOOL chteOk = zxSMCRead("CHTE", &chte, sizeof(chte));
    BOOL chieOk = zxSMCRead("CHIE", &chie, sizeof(chie));
    NSMutableDictionary *snap = [@{
        @"available": @YES,
        @"percent": bat[@"CurrentCapacity"] ?: @0,
        @"currentCapacityMah": bat[@"AppleRawCurrentCapacity"] ?: @0,
        @"fullChargeCapacityMah": bat[@"AppleRawMaxCapacity"] ?: @0,
        @"designCapacityMah": @(design),
        @"healthPercent": design > 0 ? @(round(nominal / design * 1000.0) / 10.0) : @0,
        @"cycleCount": bat[@"CycleCount"] ?: @0,
        @"temperatureC": @(round(zxNumVal(bat, @"Temperature", 0)) / 100.0),
        @"voltageMv": @(volt),
        @"amperageMa": @(amp),
        @"powerW": @(round(volt * amp / 1000.0) / 1000.0),
        @"isCharging": @([bat[@"IsCharging"] boolValue]),
        @"externalConnected": @([bat[@"ExternalConnected"] boolValue]),
        @"fullyCharged": @([bat[@"FullyCharged"] boolValue]),
        @"notChargingReason": charger[@"NotChargingReason"] ?: @0,
        @"adapter": @{
            @"description": adapter[@"Description"] ?: @"",
            @"voltageMv": @(adV),
            @"currentMa": @(adI),
            @"watts": @(round(adV * adI / 100000.0) / 10.0),
            @"wireless": @([adapter[@"IsWireless"] boolValue]),
        },
    } mutableCopy];
    if (chteOk) snap[@"chargeInhibited"] = @((BOOL)(chte != 0));
    if (chieOk) snap[@"inflowInhibited"] = @((BOOL)(chie != 0));
    return snap;
}

static NSDictionary *zxMemorySnapshot(void) {
    vm_statistics64_data_t st = {0};
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    vm_size_t pageSize = 0;
    host_page_size(mach_host_self(), &pageSize);
    host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&st, &count);
    double mb = 1024.0 * 1024.0;
    int64_t pressure = zxSysctlI64("kern.memorystatus_vm_pressure_level");
    NSString *pName = pressure >= 4 ? @"critical" : (pressure >= 2 ? @"warning" : @"normal");
    return @{
        @"totalMB": @(round(zxSysctlI64("hw.memsize") / mb)),
        @"freeMB": @(round((double)(st.free_count + st.speculative_count) * pageSize / mb)),
        @"activeMB": @(round((double)st.active_count * pageSize / mb)),
        @"inactiveMB": @(round((double)st.inactive_count * pageSize / mb)),
        @"wiredMB": @(round((double)st.wire_count * pageSize / mb)),
        @"compressedMB": @(round((double)st.compressor_page_count * pageSize / mb)),
        @"pressure": pName,
        @"availableLevel": @(zxSysctlI64("kern.memorystatus_level")),
    };
}

static NSDictionary *zxStorageSnapshot(void) {
    struct statfs fs = {0};
    if (statfs("/private/var", &fs) != 0) return @{};
    double mb = 1024.0 * 1024.0;
    return @{
        @"freeMB": @(round((double)fs.f_bavail * fs.f_bsize / mb)),
        @"totalMB": @(round((double)fs.f_blocks * fs.f_bsize / mb)),
    };
}

static NSNumber *zxBootTimeMs(void) {
    struct timeval bt = {0};
    size_t sz = sizeof(bt);
    if (sysctlbyname("kern.boottime", &bt, &sz, NULL, 0) != 0) return @0;
    return @((long long)bt.tv_sec * 1000LL);
}

static NSArray<NSDictionary *> *zxCrashReportsSince(NSDate *since, NSString *prefix) {
    NSMutableArray *list = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in [fm contentsOfDirectoryAtPath:kCrashReporterPath error:nil] ?: @[]) {
        if (![name hasPrefix:prefix]) continue;
        NSString *path = [kCrashReporterPath stringByAppendingPathComponent:name];
        NSDate *mod = [fm attributesOfItemAtPath:path error:nil][NSFileModificationDate];
        if (mod && (!since || [mod compare:since] == NSOrderedDescending)) {
            [list addObject:@{@"path": path, @"time": @((long long)(mod.timeIntervalSince1970 * 1000.0))}];
        }
    }
    return list;
}

static void zxApplyChargeInhibitPolicy(BOOL inhibited, NSString *reason) {
    uint32_t current = 0;
    BOOL readable = zxSMCRead("CHTE", &current, sizeof(current));
    if (readable && (current != 0) == inhibited) {
        sPolicy[@"chargeInhibitReason"] = inhibited ? (reason ?: @"policy") : [NSNull null];
        return;
    }
    // Only write when actively inhibiting, OR when releasing a previously inhibited state.
    if (!inhibited && ![sPolicy[@"chargeInhibitedByPolicy"] boolValue] && !(readable && current != 0)) {
        sPolicy[@"chargeInhibitReason"] = [NSNull null];
        return;
    }
    BOOL written = zxSetSMCChargeInhibit(inhibited);
    sPolicy[@"chargeControl"] = written ? @"smc" : @"unavailable";
    sPolicy[@"chargeInhibitedByPolicy"] = @(inhibited && written);
    sPolicy[@"chargeInhibitReason"] = (inhibited && written) ? (reason ?: @"policy") : [NSNull null];
    if (!written && inhibited) {
        zxRecordAlert(@"charge_control", @"warning", @"SMC charge inhibit unavailable on this device", @{@"reason": reason ?: @""});
    }
}

static void zxEvaluatePolicy(NSDictionary *battery) {
    double pct = zxNumVal(battery, @"percent", 0);
    double temp = zxNumVal(battery, @"temperatureC", 0);

    BOOL thermalOn = zxCfgEnabled(@"thermal");
    BOOL hot = [sPolicy[@"thermalPaused"] boolValue]
        ? (temp > zxCfgVal(@"thermal", @"resumeC"))
        : (temp >= zxCfgVal(@"thermal", @"pauseChargingC"));
    hot = thermalOn && hot;
    if (hot != [sPolicy[@"thermalPaused"] boolValue]) {
        zxRecordAlert(@"thermal", hot ? @"warning" : @"info",
                      hot ? @"battery hot: charging paused" : @"battery cooled: charging resumed",
                      @{@"temperatureC": @(temp)});
        sPolicy[@"thermalPaused"] = @(hot);
    }

    BOOL limitOn = zxCfgEnabled(@"chargeLimit");
    BOOL holding = [sPolicy[@"limitHolding"] boolValue]
        ? (pct > zxCfgVal(@"chargeLimit", @"low"))
        : (pct >= zxCfgVal(@"chargeLimit", @"high"));
    holding = limitOn && holding;
    sPolicy[@"limitHolding"] = @(holding);

    NSString *mode = [sConfig[@"chargeMode"] isKindOfClass:[NSString class]] ? sConfig[@"chargeMode"] : @"auto";
    if ([mode isEqualToString:@"inhibit"]) {
        zxApplyChargeInhibitPolicy(YES, @"manual");
    } else if ([mode isEqualToString:@"allow"]) {
        zxApplyChargeInhibitPolicy(hot, @"thermal");
    } else {
        zxApplyChargeInhibitPolicy(hot || holding, hot ? @"thermal" : @"limit");
    }

    BOOL throttle = thermalOn && ([sPolicy[@"throttling"] boolValue]
        ? (temp > zxCfgVal(@"thermal", @"resumeC"))
        : (temp >= zxCfgVal(@"thermal", @"throttleC")));
    if (throttle != [sPolicy[@"throttling"] boolValue]) {
        zxSetThermalSimMode(throttle ? @"moderate" : @"off");
        sPolicy[@"throttling"] = @(throttle);
        zxRecordAlert(@"thermal_throttle", throttle ? @"critical" : @"info",
                      throttle ? @"battery very hot: thermal throttle active" : @"thermal throttle released",
                      @{@"temperatureC": @(temp)});
    }

    BOOL dim = thermalOn && (temp >= zxCfgVal(@"thermal", @"dimC"));
    if (dim && ![sPolicy[@"dimmed"] boolValue]) {
        zxRecordAlert(@"thermal_dim", @"critical", @"battery critically hot: requesting display blackout", @{@"temperatureC": @(temp)});
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            zxRequestSpringBoardBlackout(YES);
        });
    }
    sPolicy[@"dimmed"] = @(dim);
}

static void zxCheckAlerts(NSDictionary *battery, NSDictionary *memory, NSDictionary *storage) {
    NSString *pressure = memory[@"pressure"] ?: @"normal";
    if (![pressure isEqualToString:(sPolicy[@"memoryPressure"] ?: @"normal")] && ![pressure isEqualToString:@"normal"]) {
        zxRecordAlert(@"memory_pressure", [pressure isEqualToString:@"critical"] ? @"critical" : @"warning",
                      [NSString stringWithFormat:@"memory pressure is %@", pressure], memory);
    }
    sPolicy[@"memoryPressure"] = pressure;

    double avail = zxNumVal(memory, @"availableLevel", -1);
    BOOL lowMem = (avail >= 0 && avail < zxCfgVal(@"alerts", @"availableMemoryPercent"));
    if (lowMem && ![sPolicy[@"lowMemory"] boolValue]) {
        zxRecordAlert(@"low_memory", @"warning", @"available memory is low", memory);
    }
    sPolicy[@"lowMemory"] = @(lowMem);

    BOOL lowDisk = storage.count > 0 && zxNumVal(storage, @"freeMB", 0) < zxCfgVal(@"alerts", @"freeStorageMB");
    if (lowDisk && ![sPolicy[@"lowStorage"] boolValue]) {
        zxRecordAlert(@"low_storage", @"warning", @"free storage is low", storage);
    }
    sPolicy[@"lowStorage"] = @(lowDisk);

    BOOL hot = zxNumVal(battery, @"temperatureC", 0) >= zxCfgVal(@"alerts", @"temperatureC");
    if (hot && ![sPolicy[@"hot"] boolValue]) {
        zxRecordAlert(@"temperature", @"warning", @"battery temperature is high", @{@"temperatureC": battery[@"temperatureC"] ?: @0});
    }
    sPolicy[@"hot"] = @(hot);

    NSDate *scanStart = sLastCrashScan;
    sLastCrashScan = NSDate.date;
    if (!scanStart) return;
    for (NSDictionary *rep in zxCrashReportsSince(scanStart, @"JetsamEvent")) {
        zxRecordAlert(@"jetsam", @"warning", @"a jetsam event was recorded", rep);
    }
    for (NSDictionary *rep in zxCrashReportsSince(scanStart, @"panic")) {
        zxRecordAlert(@"panic", @"critical", @"a kernel panic was recorded", rep);
    }
}

static void zxPersistHealthState(void) {
    zxWriteJSONFile(kHealthStatePath, @{
        @"bootTime": zxBootTimeMs(),
        @"history": sHistory ?: @[],
        @"alerts": sAlerts ?: @[],
    });
    sLastPersist = NSDate.date;
}

static void zxHealthTick(void) {
    @autoreleasepool {
        NSDictionary *battery = zxBatterySnapshot();
        NSDictionary *memory = zxMemorySnapshot();
        NSDictionary *storage = zxStorageSnapshot();
        if ([battery[@"available"] boolValue]) {
            zxEvaluatePolicy(battery);
        }
        zxCheckAlerts(battery, memory, storage);
        if (!sLastSample || -sLastSample.timeIntervalSinceNow >= kSampleInterval - 1.0) {
            sLastSample = NSDate.date;
            [sHistory addObject:@{
                @"time": zxNowMs(),
                @"percent": battery[@"percent"] ?: @0,
                @"temperatureC": battery[@"temperatureC"] ?: @0,
                @"voltageMv": battery[@"voltageMv"] ?: @0,
                @"amperageMa": battery[@"amperageMa"] ?: @0,
                @"charging": battery[@"isCharging"] ?: @NO,
                @"chargeInhibited": battery[@"chargeInhibited"] ?: @NO,
                @"thermalState": zxThermalStateName(),
                @"freeMemoryMB": memory[@"freeMB"] ?: @0,
                @"memoryPressure": memory[@"pressure"] ?: @"normal",
                @"freeStorageMB": storage[@"freeMB"] ?: @0,
            }];
            if (sHistory.count > kHistoryLimit) {
                [sHistory removeObjectsInRange:NSMakeRange(0, sHistory.count - kHistoryLimit)];
            }
        }
        if (!sLastPersist || -sLastPersist.timeIntervalSinceNow >= 600.0) {
            zxPersistHealthState();
        }
    }
}

static void zxLoadHealthState(void) {
    sConfig = zxMergeSection(zxDefaultHealthConfig(), zxReadJSONFile(kHealthConfigPath));
    NSDictionary *state = zxReadJSONFile(kHealthStatePath);
    sHistory = [state[@"history"] isKindOfClass:[NSArray class]] ? [state[@"history"] mutableCopy] : [NSMutableArray array];
    sAlerts = [state[@"alerts"] isKindOfClass:[NSArray class]] ? [state[@"alerts"] mutableCopy] : [NSMutableArray array];
    sPolicy = [NSMutableDictionary dictionary];
    NSNumber *prevBoot = state[@"bootTime"];
    NSNumber *curBoot = zxBootTimeMs();
    if ([prevBoot isKindOfClass:[NSNumber class]] && ![prevBoot isEqual:curBoot]) {
        NSMutableDictionary *details = [@{@"previousBootTime": prevBoot, @"bootTime": curBoot} mutableCopy];
        NSArray *panics = zxCrashReportsSince([NSDate dateWithTimeIntervalSince1970:prevBoot.doubleValue / 1000.0], @"panic");
        if (panics.count > 0) details[@"panics"] = panics;
        zxRecordAlert(@"reboot", panics.count ? @"critical" : @"info",
                      panics.count ? @"device rebooted after a kernel panic" : @"device rebooted", details);
    }
}

void ZXHealthStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sHealthQueue = dispatch_queue_create("com.iossfp.health", DISPATCH_QUEUE_SERIAL);
        dispatch_async(sHealthQueue, ^{
            zxLoadHealthState();
            zxHealthTick();
        });
        sHealthTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, sHealthQueue);
        dispatch_source_set_timer(
            sHealthTimer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPolicyInterval * NSEC_PER_SEC)),
            (uint64_t)(kPolicyInterval * NSEC_PER_SEC),
            NSEC_PER_SEC
        );
        dispatch_source_set_event_handler(sHealthTimer, ^{
            zxHealthTick();
        });
        dispatch_resume(sHealthTimer);
    });
}

static void zxReleasePowerControlsInternal(void) {
    zxSetSMCChargeInhibit(NO);
    if (![zxThermalSimMode() isEqualToString:@"off"]) {
        zxSetThermalSimMode(@"off");
    }
    dispatch_sync(zxPanelQueue(), ^{
        if (sPanelPoweredOffByRunner) {
            zxSetPanelPowerLocked(YES, NO, NULL, NULL);
        }
    });
    if (sHistory) {
        zxPersistHealthState();
    }
}

void ZXHealthReleasePower(void) {
    if (sHealthQueue) {
        dispatch_sync(sHealthQueue, ^{
            zxReleasePowerControlsInternal();
        });
    } else {
        zxReleasePowerControlsInternal();
    }
}

static NSArray *zxTailItems(NSArray *items, NSInteger limit, id sinceObj) {
    NSArray *filtered = items ?: @[];
    double since = [sinceObj respondsToSelector:@selector(doubleValue)] ? [sinceObj doubleValue] : 0.0;
    if (since > 0.0) {
        filtered = [filtered filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"time >= %@", @(since)]];
    }
    if (limit <= 0 || (NSUInteger)limit >= filtered.count) return filtered;
    return [filtered subarrayWithRange:NSMakeRange(filtered.count - (NSUInteger)limit, (NSUInteger)limit)];
}

static NSDictionary *zxHealthStatusPayload(void) {
    return @{
        @"ok": @YES,
        @"battery": zxBatterySnapshot(),
        @"policy": @{
            @"chargeMode": sConfig[@"chargeMode"] ?: @"auto",
            @"chargeControl": sPolicy[@"chargeControl"] ?: @"smc",
            @"chargeInhibitReason": sPolicy[@"chargeInhibitReason"] ?: [NSNull null],
            @"limitHolding": sPolicy[@"limitHolding"] ?: @NO,
            @"thermalPaused": sPolicy[@"thermalPaused"] ?: @NO,
            @"throttling": sPolicy[@"throttling"] ?: @NO,
            @"dimmed": sPolicy[@"dimmed"] ?: @NO,
        },
        @"thermal": @{
            @"state": zxThermalStateName(),
            @"simulationMode": zxThermalSimMode(),
        },
        @"memory": zxMemorySnapshot(),
        @"storage": zxStorageSnapshot(),
        @"boot_time": zxBootTimeMs(),
        @"uptime_seconds": @((long long)NSProcessInfo.processInfo.systemUptime),
        @"config": sConfig ?: zxDefaultHealthConfig(),
        @"alerts": zxTailItems(sAlerts, 20, nil),
    };
}

// ---------------------------------------------------------------------------
// 3. System Metrics & Process Memory (CPU / GPU / Net / Top Footprints)
// ---------------------------------------------------------------------------

typedef struct {
    uint64_t user, system, idle, nice;
} ZXCPUTicks;

static double zxRound1(double v) { return round(v * 10.0) / 10.0; }

static NSArray<NSValue *> *zxReadCPUTicks(void) {
    natural_t count = 0;
    processor_info_array_t info = NULL;
    mach_msg_type_number_t infoCount = 0;
    if (host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) != KERN_SUCCESS) return @[];
    NSMutableArray *cores = [NSMutableArray arrayWithCapacity:count];
    for (natural_t c = 0; c < count; c++) {
        integer_t *t = &info[c * CPU_STATE_MAX];
        ZXCPUTicks v = {(uint64_t)t[CPU_STATE_USER], (uint64_t)t[CPU_STATE_SYSTEM], (uint64_t)t[CPU_STATE_IDLE], (uint64_t)t[CPU_STATE_NICE]};
        [cores addObject:[NSValue valueWithBytes:&v objCType:@encode(ZXCPUTicks)]];
    }
    vm_deallocate(mach_task_self(), (vm_address_t)info, infoCount * sizeof(integer_t));
    return cores;
}

static NSDictionary *zxCPUDelta(NSArray<NSValue *> *before, NSArray<NSValue *> *after) {
    uint64_t u = 0, s = 0, idl = 0;
    NSMutableArray *cores = [NSMutableArray array];
    NSUInteger n = MIN(before.count, after.count);
    for (NSUInteger i = 0; i < n; i++) {
        ZXCPUTicks a, b;
        [before[i] getValue:&a];
        [after[i] getValue:&b];
        uint64_t cu = (b.user - a.user) + (b.nice - a.nice);
        uint64_t cs = (b.system - a.system);
        uint64_t ci = (b.idle - a.idle);
        uint64_t tot = cu + cs + ci;
        [cores addObject:@(tot ? zxRound1(100.0 * (cu + cs) / (double)tot) : 0.0)];
        u += cu; s += cs; idl += ci;
    }
    uint64_t tot = u + s + idl;
    return @{
        @"userPercent": @(tot ? zxRound1(100.0 * u / (double)tot) : 0.0),
        @"systemPercent": @(tot ? zxRound1(100.0 * s / (double)tot) : 0.0),
        @"totalPercent": @(tot ? zxRound1(100.0 * (u + s) / (double)tot) : 0.0),
        @"cores": cores,
    };
}

static NSDictionary<NSString *, NSArray<NSNumber *> *> *zxInterfaceBytes(void) {
    struct ifaddrs *addrs = NULL;
    if (getifaddrs(&addrs) != 0) return @{};
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    for (struct ifaddrs *e = addrs; e; e = e->ifa_next) {
        if (!e->ifa_addr || e->ifa_addr->sa_family != AF_LINK || !e->ifa_data || !(e->ifa_flags & IFF_UP)) continue;
        struct if_data *d = (struct if_data *)e->ifa_data;
        if (d->ifi_ibytes == 0 && d->ifi_obytes == 0) continue;
        map[@(e->ifa_name)] = @[@(d->ifi_ibytes), @(d->ifi_obytes)];
    }
    freeifaddrs(addrs);
    return map;
}

static NSDictionary *zxNetDelta(NSDictionary *before, NSDictionary *after, double sec) {
    if (sec <= 0.0) sec = 1.0;
    NSMutableDictionary *rates = [NSMutableDictionary dictionary];
    for (NSString *name in after) {
        NSArray *st = before[name];
        if (!st) continue;
        uint32_t rx = (uint32_t)([after[name][0] unsignedIntValue] - [st[0] unsignedIntValue]);
        uint32_t tx = (uint32_t)([after[name][1] unsignedIntValue] - [st[1] unsignedIntValue]);
        rates[name] = @{@"rxBytesPerSecond": @(llround(rx / sec)), @"txBytesPerSecond": @(llround(tx / sec))};
    }
    return rates;
}

static NSDictionary *zxGPUSnapshot(void) {
    NSDictionary *acc = zxIORegistryProps("IOGPU") ?: zxIORegistryProps("IOAccelerator");
    NSDictionary *stats = [acc[@"PerformanceStatistics"] isKindOfClass:[NSDictionary class]] ? acc[@"PerformanceStatistics"] : nil;
    if (!stats) return @{@"available": @NO};
    return @{
        @"available": @YES,
        @"devicePercent": stats[@"Device Utilization %"] ?: @0,
        @"rendererPercent": stats[@"Renderer Utilization %"] ?: @0,
        @"tilerPercent": stats[@"Tiler Utilization %"] ?: @0,
        @"memoryMB": @(llround([stats[@"In use system memory"] doubleValue] / 1048576.0)),
    };
}

static pid_t zxResolveProcess(id selector, NSString **outName) {
    NSString *q = [selector isKindOfClass:[NSString class]] ? (NSString *)selector : ([selector isKindOfClass:[NSNumber class]] ? [selector stringValue] : @"");
    if (q.length == 0) return 0;
    pid_t numeric = (pid_t)q.intValue;
    int cap = proc_listallpids(NULL, 0) + 64;
    if (cap <= 0) return 0;
    pid_t *pids = (pid_t *)calloc((size_t)cap, sizeof(pid_t));
    if (!pids) return 0;
    int count = proc_listallpids(pids, cap * (int)sizeof(pid_t));
    pid_t match = 0;
    for (int i = 0; i < count && !match; i++) {
        char nm[256] = {0};
        proc_name(pids[i], nm, sizeof(nm));
        NSString *pName = @(nm);
        BOOL ok = (numeric > 0)
            ? (pids[i] == numeric)
            : ([pName caseInsensitiveCompare:q] == NSOrderedSame || [pName.lowercaseString containsString:q.lowercaseString]);
        if (ok) {
            match = pids[i];
            if (outName) *outName = pName;
        }
    }
    free(pids);
    return match;
}

static NSDictionary *zxProcessMemoryRequest(NSDictionary *params) {
    NSString *query = [params[@"process"] isKindOfClass:[NSString class]] ? [(NSString *)params[@"process"] lowercaseString] : nil;
    NSInteger limit = [params[@"limit"] respondsToSelector:@selector(integerValue)] ? [params[@"limit"] integerValue] : 15;
    if (limit < 1) limit = 1;
    if (limit > 100) limit = 100;

    int cap = proc_listallpids(NULL, 0) + 64;
    pid_t *pids = (pid_t *)calloc((size_t)MAX(cap, 64), sizeof(pid_t));
    if (!pids) return @{@"ok": @NO, @"error": @"Out of memory"};
    int count = proc_listallpids(pids, MAX(cap, 64) * (int)sizeof(pid_t));
    NSMutableArray<NSDictionary *> *procs = [NSMutableArray array];
    double mb = 1048576.0;
    for (int i = 0; i < count; i++) {
        char nm[256] = {0};
        proc_name(pids[i], nm, sizeof(nm));
        NSString *pName = @(nm);
        if (query.length > 0 && ![pName.lowercaseString containsString:query]) continue;
        struct rusage_info_v4 usage = {0};
        if (proc_pid_rusage(pids[i], RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0) continue;
        [procs addObject:@{
            @"pid": @(pids[i]),
            @"name": pName,
            @"footprint_mb": @(zxRound1(usage.ri_phys_footprint / mb)),
            @"peak_footprint_mb": @(zxRound1(usage.ri_lifetime_max_phys_footprint / mb)),
            @"resident_mb": @(zxRound1(usage.ri_resident_size / mb)),
        }];
    }
    free(pids);
    [procs sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"footprint_mb"] compare:a[@"footprint_mb"]];
    }];
    NSArray *top = [procs subarrayWithRange:NSMakeRange(0, MIN((NSUInteger)limit, procs.count))];
    return @{@"ok": @YES, @"processes": top, @"matched": @(procs.count)};
}

static NSDictionary *zxSystemMetricsSample(NSDictionary *params) {
    double intervalMs = zxNumVal(params, @"interval_ms", 1000.0);
    if (intervalMs < 250.0) intervalMs = 250.0;
    if (intervalMs > 5000.0) intervalMs = 5000.0;
    double durationMs = zxNumVal(params, @"duration_ms", 2000.0);
    if (durationMs < intervalMs) durationMs = intervalMs;
    if (durationMs > 30000.0) durationMs = 30000.0;

    NSString *procName = nil;
    id procSel = params[@"process"];
    pid_t pid = zxResolveProcess(procSel, &procName);
    if (procSel && [procSel description].length > 0 && pid == 0) {
        return @{@"ok": @NO, @"error": @"No running process matches selector"};
    }

    NSArray *cpuBefore = zxReadCPUTicks();
    NSDictionary *netBefore = zxInterfaceBytes();
    struct rusage_info_v4 uBefore = {0}, uAfter = {0};
    BOOL hasProc = (pid > 0 && proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&uBefore) == 0);
    mach_timebase_info_data_t tb = {0};
    mach_timebase_info(&tb);

    NSDate *start = NSDate.date;
    NSUInteger steps = (NSUInteger)MAX(1.0, floor(durationMs / intervalMs));
    NSMutableArray *samples = [NSMutableArray arrayWithCapacity:steps];
    double cpuSum = 0, cpuPeak = 0, gpuPeak = 0;

    for (NSUInteger i = 0; i < steps; i++) {
        @autoreleasepool {
            NSDate *t0 = NSDate.date;
            usleep((useconds_t)(intervalMs * 1000.0));
            double sec = MAX(0.05, -t0.timeIntervalSinceNow);
            NSArray *cpuAfter = zxReadCPUTicks();
            NSDictionary *netAfter = zxInterfaceBytes();
            NSDictionary *cpu = zxCPUDelta(cpuBefore, cpuAfter);
            NSDictionary *gpu = zxGPUSnapshot();
            NSDictionary *bat = zxBatterySnapshot();
            double cVal = [cpu[@"totalPercent"] doubleValue];
            cpuSum += cVal;
            if (cVal > cpuPeak) cpuPeak = cVal;
            double gVal = [gpu[@"devicePercent"] doubleValue];
            if (gVal > gpuPeak) gpuPeak = gVal;

            NSMutableDictionary *sample = [@{
                @"offset_ms": @(llround(-start.timeIntervalSinceNow * 1000.0)),
                @"cpu": cpu,
                @"memory": zxMemorySnapshot(),
                @"gpu": gpu,
                @"network": zxNetDelta(netBefore, netAfter, sec),
                @"energy": @{
                    @"batteryPowerW": bat[@"powerW"] ?: @0,
                    @"amperageMa": bat[@"amperageMa"] ?: @0,
                    @"temperatureC": bat[@"temperatureC"] ?: @0,
                },
            } mutableCopy];
            if (hasProc && proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&uAfter) == 0) {
                double ns = (double)((uAfter.ri_user_time + uAfter.ri_system_time) - (uBefore.ri_user_time + uBefore.ri_system_time)) *
                            (tb.denom ? ((double)tb.numer / (double)tb.denom) : 1.0);
                sample[@"process"] = @{
                    @"pid": @(pid),
                    @"name": procName ?: @"",
                    @"cpu_percent": @(zxRound1(ns / (sec * 1e9) * 100.0)),
                    @"footprint_mb": @(zxRound1(uAfter.ri_phys_footprint / 1048576.0)),
                    @"resident_mb": @(zxRound1(uAfter.ri_resident_size / 1048576.0)),
                    @"disk_read_bps": @(llround((double)(uAfter.ri_diskio_bytesread - uBefore.ri_diskio_bytesread) / sec)),
                    @"disk_write_bps": @(llround((double)(uAfter.ri_diskio_byteswritten - uBefore.ri_diskio_byteswritten) / sec)),
                };
                uBefore = uAfter;
            }
            [samples addObject:sample];
            cpuBefore = cpuAfter;
            netBefore = netAfter;
        }
    }
    return @{
        @"ok": @YES,
        @"interval_ms": @(intervalMs),
        @"duration_ms": @(llround(-start.timeIntervalSinceNow * 1000.0)),
        @"summary": @{
            @"samples": @(samples.count),
            @"cpu_average_percent": @(zxRound1(cpuSum / MAX(1.0, (double)samples.count))),
            @"cpu_peak_percent": @(cpuPeak),
            @"gpu_peak_percent": @(gpuPeak),
        },
        @"samples": samples,
    };
}

// ---------------------------------------------------------------------------
// 4. Safe Reboot (sbreload / userspace only — hardware reboot blocked!)
// ---------------------------------------------------------------------------

static NSDictionary *zxHandleSafeReboot(NSDictionary *params) {
    NSString *mode = [params[@"mode"] isKindOfClass:[NSString class]] ? [(NSString *)params[@"mode"] lowercaseString] : @"sbreload";
    if ([mode isEqualToString:@"respring"]) mode = @"sbreload";
    if ([mode isEqualToString:@"userspace_reboot"]) mode = @"userspace";

    if ([mode isEqualToString:@"full"] || [mode isEqualToString:@"hardware"] ||
        [mode isEqualToString:@"full_reboot"] || [mode isEqualToString:@"hardware_reboot"]) {
        return @{
            @"ok": @NO,
            @"error": @"Hardware reboot is blocked to preserve jailbreak; use 'sbreload' or 'userspace'",
        };
    }
    if (![mode isEqualToString:@"sbreload"] && ![mode isEqualToString:@"userspace"]) {
        return @{@"ok": @NO, @"error": @"mode must be 'sbreload' or 'userspace'"};
    }

    NSString *chosen = [mode copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(350 * NSEC_PER_MSEC)),
                   dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            if ([chosen isEqualToString:@"userspace"]) {
                ZXHealthReleasePower();
                if (zxRunHelperSync(@[@"--userspace-reboot"], YES) != 0) {
                    NSString *lc = [jbroot(@"/usr/bin/launchctl") copy];
                    char *argv[] = {(char *)"launchctl", (char *)"reboot", (char *)"userspace", NULL};
                    pid_t pid = 0;
                    if (lc.length > 0 && access(lc.fileSystemRepresentation, X_OK) == 0) {
                        posix_spawn(&pid, lc.fileSystemRepresentation, NULL, NULL, argv, environ);
                    }
                }
            } else {
                if (zxRunHelperSync(@[@"--sbreload"], YES) != 0) {
                    NSString *sb = [jbroot(@"/usr/bin/sbreload") copy];
                    char *argv[] = {(char *)"sbreload", NULL};
                    pid_t pid = 0;
                    if (sb.length > 0 && access(sb.fileSystemRepresentation, X_OK) == 0) {
                        posix_spawn(&pid, sb.fileSystemRepresentation, NULL, NULL, argv, environ);
                    }
                }
            }
        }
    });
    return @{@"ok": @YES, @"mode": chosen, @"scheduled": @YES};
}

// ---------------------------------------------------------------------------
// 5. Unified Dispatcher
// ---------------------------------------------------------------------------

NSDictionary *ZXHandleSystemHealthRequest(NSDictionary *request) {
    ZXHealthStart();
    NSString *action = [request[@"action"] isKindOfClass:[NSString class]] ? request[@"action"] : @"";

    if ([action isEqualToString:@"get_device_health"]) {
        NSString *sub = [request[@"subaction"] isKindOfClass:[NSString class]] ? [(NSString *)request[@"subaction"] lowercaseString] : @"status";
        __block NSDictionary *out = nil;
        dispatch_sync(sHealthQueue, ^{
            if (!sConfig) zxLoadHealthState();
            if (sub.length == 0 || [sub isEqualToString:@"status"]) {
                out = zxHealthStatusPayload();
            } else if ([sub isEqualToString:@"history"]) {
                NSInteger limit = [request[@"limit"] respondsToSelector:@selector(integerValue)] ? [request[@"limit"] integerValue] : 120;
                out = @{
                    @"ok": @YES,
                    @"samples": zxTailItems(sHistory, limit, request[@"since_ms"]),
                    @"interval_seconds": @(kSampleInterval),
                };
            } else if ([sub isEqualToString:@"alerts"]) {
                NSInteger limit = [request[@"limit"] respondsToSelector:@selector(integerValue)] ? [request[@"limit"] integerValue] : 50;
                NSArray *alerts = zxTailItems(sAlerts, limit, request[@"since_ms"]);
                if ([request[@"clear"] boolValue]) {
                    [sAlerts removeAllObjects];
                    zxPersistHealthState();
                }
                out = @{@"ok": @YES, @"alerts": alerts};
            } else {
                out = @{@"ok": @NO, @"error": @"subaction must be status, history, or alerts"};
            }
        });
        return out;
    }

    if ([action isEqualToString:@"configure_device_health"]) {
        __block NSDictionary *out = nil;
        dispatch_sync(sHealthQueue, ^{
            if (!sConfig) zxLoadHealthState();
            NSMutableDictionary *overrides = [NSMutableDictionary dictionary];
            for (NSString *k in @[@"chargeLimit", @"thermal", @"alerts"]) {
                if ([request[k] isKindOfClass:[NSDictionary class]]) {
                    overrides[k] = request[k];
                }
            }
            NSString *mode = [request[@"chargeMode"] isKindOfClass:[NSString class]] ? [(NSString *)request[@"chargeMode"] lowercaseString] : nil;
            if (mode && ![@[@"auto", @"inhibit", @"allow"] containsObject:mode]) {
                out = @{@"ok": @NO, @"error": @"chargeMode must be auto, inhibit, or allow"};
                return;
            }
            NSMutableDictionary *next = zxMergeSection(zxDefaultHealthConfig(), sConfig);
            next = zxMergeSection(next, overrides);
            if (mode) next[@"chargeMode"] = mode;
            double low = zxNumVal(next[@"chargeLimit"], @"low", 50.0);
            double high = zxNumVal(next[@"chargeLimit"], @"high", 80.0);
            if (low < 5.0 || high > 100.0 || low >= high) {
                out = @{@"ok": @NO, @"error": @"chargeLimit requires 5 <= low < high <= 100"};
                return;
            }
            sConfig = next;
            zxWriteJSONFile(kHealthConfigPath, sConfig);
            zxHealthTick();
            out = zxHealthStatusPayload();
        });
        return out;
    }

    if ([action isEqualToString:@"get_process_memory"]) {
        return zxProcessMemoryRequest(request);
    }

    if ([action isEqualToString:@"get_system_metrics"]) {
        return zxSystemMetricsSample(request);
    }

    if ([action isEqualToString:@"set_panel_power"]) {
        return zxHandleSetPanelPower(request);
    }

    if ([action isEqualToString:@"safe_reboot"]) {
        return zxHandleSafeReboot(request);
    }

    return @{@"ok": @NO, @"error": [NSString stringWithFormat:@"Unknown system health action: %@", action]};
}
