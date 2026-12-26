#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <roothide.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static int call_system(const char *cmd) {
    static int (*sys_fn)(const char *) = NULL;
    if (!sys_fn) {
        sys_fn = (int (*)(const char *))dlsym(RTLD_DEFAULT, "system");
    }
    return sys_fn ? sys_fn(cmd) : -1;
}

#define SPRINGBOARD_PORT 6000
#define equal(a, b) (strcmp((a), (b)) == 0)

// ---------------------------------------------------------------------------
// Privileged SMC charge inhibit helper (--smc-charge 0|1)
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

static uint32_t zxFourCC(const char *k) {
    return ((uint32_t)(uint8_t)k[0] << 24) | ((uint32_t)(uint8_t)k[1] << 16) |
           ((uint32_t)(uint8_t)k[2] << 8) | (uint32_t)(uint8_t)k[3];
}

static BOOL zxSMCWriteKey(const char *keyName, const void *bytes, uint32_t size) {
    void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    if (!handle) return NO;
    CFMutableDictionaryRef (*matching)(const char *) = (CFMutableDictionaryRef (*)(const char *))dlsym(handle, "IOServiceMatching");
    mach_port_t (*matchingService)(mach_port_t, CFDictionaryRef) = (mach_port_t (*)(mach_port_t, CFDictionaryRef))dlsym(handle, "IOServiceGetMatchingService");
    kern_return_t (*openFn)(mach_port_t, task_port_t, uint32_t, mach_port_t *) = (kern_return_t (*)(mach_port_t, task_port_t, uint32_t, mach_port_t *))dlsym(handle, "IOServiceOpen");
    kern_return_t (*closeFn)(mach_port_t) = (kern_return_t (*)(mach_port_t))dlsym(handle, "IOServiceClose");
    kern_return_t (*callStruct)(mach_port_t, uint32_t, const void *, size_t, void *, size_t *) = (kern_return_t (*)(mach_port_t, uint32_t, const void *, size_t, void *, size_t *))dlsym(handle, "IOConnectCallStructMethod");
    kern_return_t (*releaseFn)(mach_port_t) = (kern_return_t (*)(mach_port_t))dlsym(handle, "IOObjectRelease");
    if (!matching || !matchingService || !openFn || !callStruct || !releaseFn) return NO;

    mach_port_t service = matchingService(0, matching("AppleSMC"));
    if (!service) return NO;
    mach_port_t conn = MACH_PORT_NULL;
    kern_return_t kr = openFn(service, mach_task_self(), 0, &conn);
    releaseFn(service);
    if (kr != KERN_SUCCESS || conn == MACH_PORT_NULL) return NO;

    BOOL ok = NO;
    ZXSMCParam infoIn = {0}, infoOut = {0};
    infoIn.key = zxFourCC(keyName);
    infoIn.param.command = 9; // GetKeyInfo
    size_t outSize = sizeof(infoOut);
    if (callStruct(conn, 2, &infoIn, sizeof(infoIn), &infoOut, &outSize) == KERN_SUCCESS &&
        infoOut.param.result == 0 && infoOut.param.keyInfo.dataSize > 0 &&
        infoOut.param.keyInfo.dataSize <= sizeof(infoIn.param.bytes)) {
        ZXSMCParam wrIn = {0}, wrOut = {0};
        wrIn.key = infoIn.key;
        wrIn.param.keyInfo = infoOut.param.keyInfo;
        wrIn.param.command = 6; // WriteKey
        uint32_t copyLen = size < wrIn.param.keyInfo.dataSize ? size : wrIn.param.keyInfo.dataSize;
        memcpy(wrIn.param.bytes, bytes, copyLen);
        outSize = sizeof(wrOut);
        if (callStruct(conn, 2, &wrIn, sizeof(wrIn), &wrOut, &outSize) == KERN_SUCCESS &&
            wrOut.param.result == 0) {
            ok = YES;
        }
    }
    if (closeFn) closeFn(conn);
    return ok;
}

static int handleSMCCharge(const char *arg) {
    BOOL inhibit = (arg && equal(arg, "1"));
    uint32_t chte = inhibit ? 1u : 0u;
    BOOL ok = zxSMCWriteKey("CHTE", &chte, sizeof(chte));
    if (!inhibit) {
        uint8_t chie = 0;
        zxSMCWriteKey("CHIE", &chie, sizeof(chie));
    }
    printf("{\"ok\":%s,\"inhibited\":%s}\n", ok ? "true" : "false", inhibit ? "true" : "false");
    return ok ? 0 : 1;
}

typedef int (*ZXIOMFBGetMainDisplayFn)(void **);
typedef int (*ZXIOMFBRequestPowerChangeFn)(void *, int);

static BOOL zxIOMFBSetPanelPower(BOOL on, int *outRC) {
    static ZXIOMFBGetMainDisplayFn getMainDisplay = NULL;
    static ZXIOMFBRequestPowerChangeFn requestPower = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer", RTLD_NOW);
        if (!handle) return;
        getMainDisplay = (ZXIOMFBGetMainDisplayFn)dlsym(handle, "IOMobileFramebufferGetMainDisplay");
        requestPower = (ZXIOMFBRequestPowerChangeFn)dlsym(handle, "IOMobileFramebufferRequestPowerChange");
    });
    if (!getMainDisplay || !requestPower) {
        if (outRC) *outRC = -1;
        return NO;
    }
    void *fb = NULL;
    int rc = getMainDisplay(&fb);
    if (rc != 0 || !fb) {
        if (outRC) *outRC = rc ? rc : -2;
        return NO;
    }
    rc = requestPower(fb, on ? 1 : 0);
    if (outRC) *outRC = rc;
    return rc == 0;
}

static int handlePanelPower(const char *arg) {
    if (!arg || !arg[0]) arg = "1";
    int rc = 0;
    BOOL ok = NO;
    BOOL on = YES;
    if (equal(arg, "cycle")) {
        on = NO;
        zxIOMFBSetPanelPower(YES, NULL);
        usleep(200000);
        ok = zxIOMFBSetPanelPower(NO, &rc);
    } else if (equal(arg, "0") || equal(arg, "off") || equal(arg, "false")) {
        on = NO;
        ok = zxIOMFBSetPanelPower(NO, &rc);
    } else {
        on = YES;
        ok = zxIOMFBSetPanelPower(YES, &rc);
    }
    printf("{\"ok\":%s,\"on\":%s,\"rc\":%d}\n", ok ? "true" : "false", on ? "true" : "false", rc);
    return ok ? 0 : 1;
}

static int spawnAndWait(const char *path, char *const argv[]) {
    if (!path || access(path, X_OK) != 0) return -1;
    pid_t pid = 0;
    int err = posix_spawn(&pid, path, NULL, NULL, argv, environ);
    if (err != 0) return -1;
    int status = 0;
    waitpid(pid, &status, 0);
    return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}

static int handleSBReload(void) {
    NSString *sbreload = [jbroot(@"/usr/bin/sbreload") copy];
    char *argv[] = {(char *)"sbreload", NULL};
    if (spawnAndWait(sbreload.fileSystemRepresentation, argv) == 0) return 0;
    NSString *killall = [jbroot(@"/usr/bin/killall") copy];
    char *kargv[] = {(char *)"killall", (char *)"-9", (char *)"SpringBoard", NULL};
    if (spawnAndWait(killall.fileSystemRepresentation, kargv) == 0) return 0;
    return call_system("killall -9 SpringBoard") == 0 ? 0 : 1;
}

static int handleUserspaceReboot(void) {
    // Release SMC charge inhibit and restore display panel power before userspace reboot.
    uint32_t chte = 0;
    uint8_t chie = 0;
    zxSMCWriteKey("CHTE", &chte, sizeof(chte));
    zxSMCWriteKey("CHIE", &chie, sizeof(chie));
    zxIOMFBSetPanelPower(YES, NULL);

    NSString *launchctl = [jbroot(@"/usr/bin/launchctl") copy];
    char *argv[] = {(char *)"launchctl", (char *)"reboot", (char *)"userspace", NULL};
    if (launchctl.length > 0 && access(launchctl.fileSystemRepresentation, X_OK) == 0) {
        pid_t pid = 0;
        if (posix_spawn(&pid, launchctl.fileSystemRepresentation, NULL, NULL, argv, environ) == 0) {
            return 0;
        }
    }
    pid_t pid = 0;
    if (access("/bin/launchctl", X_OK) == 0 &&
        posix_spawn(&pid, "/bin/launchctl", NULL, NULL, argv, environ) == 0) {
        return 0;
    }
    return 1;
}

int executeCommand();
int playBackFromRawFile();

int getSpringboardSocket() {
    int sock = 0;
    struct sockaddr_in serv_addr;

    if ((sock = socket(AF_INET, SOCK_STREAM, 0)) < 0) {
        NSLog(@"### com.iossfp.cli: Socket creation error");
        return -1;
    }

    serv_addr.sin_family = AF_INET;
    serv_addr.sin_port = htons(SPRINGBOARD_PORT);

    if (inet_pton(AF_INET, "127.0.0.1", &serv_addr.sin_addr) <= 0) {
        NSLog(@"### com.iossfp.cli: Invalid address. Address not supported");
        close(sock);
        return -1;
    }

    if (connect(sock, (struct sockaddr *)&serv_addr, sizeof(serv_addr)) < 0) {
        NSLog(@"### com.iossfp.cli: Connection Failed");
        close(sock);
        return -1;
    }

    return sock;
}

int main(int argc, char *argv[], char *envp[]) {
    @autoreleasepool {
        if (argc < 2) {
            NSLog(@"com.iossfp.cli: usage: iossfpb [-e <cmd> | -pr <raw> | --smc-charge <0|1> | --panel-power <0|1|cycle> | --sbreload | --userspace-reboot]");
            printf("com.iossfp.cli: usage: iossfpb [-e <cmd> | -pr <raw> | --smc-charge <0|1> | --panel-power <0|1|cycle> | --sbreload | --userspace-reboot]\n");
            return 0;
        }

        if (equal(argv[1], "--smc-charge")) {
            return handleSMCCharge(argc >= 3 ? argv[2] : "0");
        }
        if (equal(argv[1], "--panel-power")) {
            return handlePanelPower(argc >= 3 ? argv[2] : "1");
        }
        if (equal(argv[1], "--sbreload")) {
            return handleSBReload();
        }
        if (equal(argv[1], "--userspace-reboot")) {
            return handleUserspaceReboot();
        }
        if (equal(argv[1], "-e")) {
            return executeCommand();
        }
        if (equal(argv[1], "-pr")) {
            return playBackFromRawFile();
        }

        NSLog(@"com.iossfp.cli: unknown option %s", argv[1]);
        return 1;
    }
}

int executeCommand() {
    NSArray *parameterArr = [[NSProcessInfo processInfo] arguments];
    if ([parameterArr count] < 3) {
        NSLog(@"com.iossfp.cli: please specify the command to be executed.");
        return 0;
    }
    NSLog(@"com.iossfp.cli: command to run: %@", [NSString stringWithFormat:@"%@", parameterArr[2]]);
    return call_system([[NSString stringWithFormat:@"%@", parameterArr[2]] UTF8String]);
}

int playBackFromRawFile() {
    NSArray *parameterArr = [[NSProcessInfo processInfo] arguments];
    if ([parameterArr count] < 3) {
        NSLog(@"com.iossfp.cli: please specify the raw file path.");
        return 0;
    }

    int sbSocket = getSpringboardSocket();
    if (sbSocket < 0) return 1;
    FILE *file = fopen([parameterArr[2] UTF8String], "r");
    if (!file) {
        close(sbSocket);
        return 1;
    }

    char buffer[256];
    int taskType;
    int sleepTime;

    while (fgets(buffer, sizeof(char) * 256, file) != NULL) {
        sscanf(buffer, "%2d%d", &taskType, &sleepTime);
        if (taskType == 18) {
            usleep((useconds_t)(sleepTime / 2));
        } else {
            send(sbSocket, buffer, strlen(buffer), 0);
        }
    }
    fclose(file);
    close(sbSocket);
    return 0;
}
