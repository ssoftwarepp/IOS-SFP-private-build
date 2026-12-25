#include "Runner.h"
#include "SocketServer.h"
#include "Common.h"
#include "Play.h"

// SpringBoard side of iossfp-runner (see iossfp-runner/main.m for why it
// exists). Jobs travel over the runner's own connection to the socket server,
// and the caller blocks until the runner reports how the job ended.

@interface ZXRunnerJob : NSObject
@property (nonatomic, strong) dispatch_semaphore_t signal;
@property (nonatomic) pid_t pid;
@property (nonatomic) int status;
@property (nonatomic) BOOL finished;
@property (nonatomic, strong) NSDictionary *resultJSON;
@end

@implementation ZXRunnerJob
@end

static NSString *const kRunnerSecretPath = @"/var/mobile/Library/IOS-SFP/config/tweak/runner.secret";

// gRunnerLock guards the stream, the job table and the job counter.
// gRunnerWriteLock serialises writes, so blocking I/O never holds gRunnerLock.
static NSLock *gRunnerLock;
static NSLock *gRunnerWriteLock;
static CFWriteStreamRef gRunnerStream;
static NSMutableDictionary<NSNumber *, ZXRunnerJob *> *gRunnerJobs;
static long long gRunnerNextJob;

static void zxRunnerInit(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gRunnerLock = [NSLock new];
        gRunnerWriteLock = [NSLock new];
        gRunnerJobs = [NSMutableDictionary dictionary];
    });
}

static BOOL zxRunnerSend(CFWriteStreamRef stream, NSString *line)
{
    NSData *data = [[line stringByAppendingString:@"\r\n"] dataUsingEncoding:NSUTF8StringEncoding];
    [gRunnerWriteLock lock];
    [gRunnerLock lock];
    BOOL current = stream && stream == gRunnerStream;
    [gRunnerLock unlock];
    int rc = current ? notifyClientData((const UInt8 *)data.bytes, (CFIndex)data.length, stream) : -1;
    [gRunnerWriteLock unlock];
    return rc == 0;
}

void zxRunnerRegister(const char *secret, CFWriteStreamRef stream)
{
    zxRunnerInit();

    // Port 6000 listens on every interface so IOS-SFP can be driven over Wi-Fi.
    // The runner is always local, so a registration from anywhere else is not it.
    if (!zxSocketClientIsLoopback(stream)) {
        zxAppendRuntimeLog(@"IOS-SFP: ignored a runner registration from a non-local connection.");
        return;
    }

    NSString *expected = [[NSString stringWithContentsOfFile:kRunnerSecretPath encoding:NSUTF8StringEncoding error:nil]
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *offered = secret ? [NSString stringWithUTF8String:secret] : nil;
    if (expected.length < 64 || ![expected isEqualToString:offered]) {
        zxAppendRuntimeLog(@"IOS-SFP: ignored a runner registration with the wrong secret.");
        return;
    }

    NSArray<ZXRunnerJob *> *orphaned = nil;
    CFWriteStreamRef previousStream = NULL;
    [gRunnerWriteLock lock];
    [gRunnerLock lock];
    if (gRunnerStream && gRunnerStream != stream) {
        previousStream = gRunnerStream;
        CFRetain(previousStream);
        orphaned = gRunnerJobs.allValues;
        for (ZXRunnerJob *job in orphaned) {
            if (!job.finished) {
                job.status = -1;
                job.finished = YES;
            }
        }
    }
    gRunnerStream = stream;
    [gRunnerLock unlock];
    [gRunnerWriteLock unlock];
    for (ZXRunnerJob *job in orphaned) dispatch_semaphore_signal(job.signal);
    if (previousStream) {
        zxSocketDisconnectClient(previousStream);
        CFRelease(previousStream);
    }
    NSLog(@"com.iossfp.springboard: iossfp-runner connected.");
    zxMaybeAutoResumeDaemonScript();
}

void zxRunnerHandleEvent(const char *payload, CFWriteStreamRef stream)
{
    zxRunnerInit();
    if (!payload) return;

    NSArray<NSString *> *parts = [[NSString stringWithUTF8String:payload] componentsSeparatedByString:@";;"];
    if (parts.count != 3) return;

    NSNumber *jobId = @([parts[1] longLongValue]);
    int value = [parts[2] intValue];

    ZXRunnerJob *job = nil;
    [gRunnerLock lock];
    // Only the registered runner may report on jobs. Anyone else on port 6000
    // could otherwise fake a script finishing.
    if (stream == gRunnerStream) {
        job = gRunnerJobs[jobId];
        if ([parts[0] isEqualToString:@"STARTED"]) {
            job.pid = value;
        } else if ([parts[0] isEqualToString:@"RESULT"]) {
            NSData *decoded = [[NSData alloc] initWithBase64EncodedString:parts[2] options:0];
            id obj = decoded ? [NSJSONSerialization JSONObjectWithData:decoded options:0 error:nil] : nil;
            if ([obj isKindOfClass:[NSDictionary class]]) {
                job.resultJSON = (NSDictionary *)obj;
            }
        } else if ([parts[0] isEqualToString:@"DONE"]) {
            job.status = value;
            job.finished = YES;
        } else if ([parts[0] isEqualToString:@"FAILED"]) {
            job.status = -1;
            job.finished = YES;
        } else {
            job = nil;
        }
    }
    [gRunnerLock unlock];

    if (job && [parts[0] isEqualToString:@"FAILED"]) {
        zxAppendRuntimeLog([NSString stringWithFormat:
            @"IOS-SFP: iossfp-runner could not start the shell: %s", strerror(value)]);
    }
    if (job) dispatch_semaphore_signal(job.signal);
}

void zxRunnerStreamClosed(CFWriteStreamRef stream)
{
    zxRunnerInit();

    NSArray<ZXRunnerJob *> *orphaned = nil;
    [gRunnerWriteLock lock];
    [gRunnerLock lock];
    if (stream && stream == gRunnerStream) {
        gRunnerStream = NULL;
        orphaned = gRunnerJobs.allValues;
        for (ZXRunnerJob *job in orphaned) {
            if (!job.finished) {
                job.status = -1;
                job.finished = YES;
            }
        }
    }
    [gRunnerLock unlock];
    [gRunnerWriteLock unlock];

    // The runner kills its children when it loses us. Release anyone waiting
    // rather than leaving a script thread blocked forever.
    for (ZXRunnerJob *job in orphaned) dispatch_semaphore_signal(job.signal);
}

BOOL zxRunnerWaitAvailable(double seconds)
{
    zxRunnerInit();
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    for (;;) {
        [gRunnerLock lock];
        BOOL available = gRunnerStream != NULL;
        [gRunnerLock unlock];
        if (available) return YES;
        if ([deadline timeIntervalSinceNow] <= 0) return NO;
        // Right after a respring the runner may still be reconnecting.
        usleep(100 * 1000);
    }
}

int zxRunnerRunCommand(const char *command, pid_t *processGroup, volatile sig_atomic_t *cancelRequested)
{
    zxRunnerInit();
    if (processGroup) *processGroup = 0;
    if (!command) return -1;

    ZXRunnerJob *job = [ZXRunnerJob new];
    job.signal = dispatch_semaphore_create(0);

    [gRunnerLock lock];
    CFWriteStreamRef stream = gRunnerStream;
    if (stream) CFRetain(stream);
    long long jobId = ++gRunnerNextJob;
    if (stream) gRunnerJobs[@(jobId)] = job;
    [gRunnerLock unlock];
    if (!stream) return -1;

    NSString *encoded = [[NSData dataWithBytes:command length:strlen(command)] base64EncodedStringWithOptions:0];
    if (!zxRunnerSend(stream, [NSString stringWithFormat:@"RUN;;%lld;;%@", jobId, encoded])) {
        [gRunnerLock lock];
        [gRunnerJobs removeObjectForKey:@(jobId)];
        [gRunnerLock unlock];
        CFRelease(stream);
        return -1;
    }

    BOOL cancelSent = NO;
    pid_t killedPid = 0;
    for (;;) {
        dispatch_semaphore_wait(job.signal, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC));

        [gRunnerLock lock];
        pid_t pid = job.pid;
        BOOL finished = job.finished;
        int status = job.status;
        if (finished) [gRunnerJobs removeObjectForKey:@(jobId)];
        [gRunnerLock unlock];

        if (processGroup) *processGroup = finished ? 0 : pid;
        if (finished) {
            CFRelease(stream);
            return status;
        }

        // ScriptPlayer's stop sets cancelRequested and also tries kill() itself,
        // which a sandboxed SpringBoard may not be allowed to do to a process
        // the runner started. Ask the runner, which owns that group.
        if (cancelRequested && *cancelRequested) {
            if (!cancelSent) {
                zxRunnerSend(stream, [NSString stringWithFormat:@"CANCEL;;%lld", jobId]);
                cancelSent = YES;
            }
            if (pid > 0 && pid != killedPid) {
                zxRunnerSend(stream, [NSString stringWithFormat:@"KILL;;%d", pid]);
                killedPid = pid;
            }
        }
    }
}

static int zxRunnerRunStructured(NSString *verb,
                                 NSDictionary *params,
                                 pid_t *processGroup,
                                 volatile sig_atomic_t *cancelRequested,
                                 double timeoutSeconds,
                                 NSDictionary **outResult)
{
    zxRunnerInit();
    if (processGroup) *processGroup = 0;
    if (outResult) *outResult = nil;
    if (!verb.length || !params) return -1;

    NSData *json = [NSJSONSerialization dataWithJSONObject:params options:0 error:nil];
    if (!json) return -1;
    NSString *encoded = [json base64EncodedStringWithOptions:0];

    ZXRunnerJob *job = [ZXRunnerJob new];
    job.signal = dispatch_semaphore_create(0);

    [gRunnerLock lock];
    CFWriteStreamRef stream = gRunnerStream;
    if (stream) CFRetain(stream);
    long long jobId = ++gRunnerNextJob;
    if (stream) gRunnerJobs[@(jobId)] = job;
    [gRunnerLock unlock];
    if (!stream) return -1;

    if (!zxRunnerSend(stream, [NSString stringWithFormat:@"%@;;%lld;;%@", verb, jobId, encoded])) {
        [gRunnerLock lock];
        [gRunnerJobs removeObjectForKey:@(jobId)];
        [gRunnerLock unlock];
        CFRelease(stream);
        return -1;
    }

    NSDate *deadline = (timeoutSeconds > 0) ? [NSDate dateWithTimeIntervalSinceNow:timeoutSeconds] : nil;
    BOOL cancelSent = NO;
    pid_t killedPid = 0;
    for (;;) {
        dispatch_semaphore_wait(job.signal, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC));

        [gRunnerLock lock];
        pid_t pid = job.pid;
        BOOL finished = job.finished;
        int status = job.status;
        NSDictionary *resultJSON = job.resultJSON;
        if (finished) [gRunnerJobs removeObjectForKey:@(jobId)];
        [gRunnerLock unlock];

        if (processGroup) *processGroup = finished ? 0 : pid;
        if (finished) {
            if (outResult) *outResult = resultJSON;
            CFRelease(stream);
            return status;
        }

        if (deadline && [deadline timeIntervalSinceNow] <= 0) {
            [gRunnerLock lock];
            [gRunnerJobs removeObjectForKey:@(jobId)];
            [gRunnerLock unlock];
            if (!cancelSent) {
                zxRunnerSend(stream, [NSString stringWithFormat:@"CANCEL;;%lld", jobId]);
            }
            if (pid > 0 && pid != killedPid) {
                zxRunnerSend(stream, [NSString stringWithFormat:@"KILL;;%d", pid]);
            }
            if (outResult) *outResult = @{@"ok": @NO, @"error": @"云同步操作超时"};
            CFRelease(stream);
            return -1;
        }

        if (cancelRequested && *cancelRequested) {
            if (!cancelSent) {
                zxRunnerSend(stream, [NSString stringWithFormat:@"CANCEL;;%lld", jobId]);
                cancelSent = YES;
            }
            if (pid > 0 && pid != killedPid) {
                zxRunnerSend(stream, [NSString stringWithFormat:@"KILL;;%d", pid]);
                killedPid = pid;
            }
        }
    }
}

int zxRunnerRunSFB(NSString *bundlePath,
                   BOOL autoUpdate,
                   pid_t *processGroup,
                   volatile sig_atomic_t *cancelRequested,
                   NSDictionary **outResult)
{
    if (!bundlePath.length) return -1;
    return zxRunnerRunStructured(@"RUN_SFB",
                                 @{@"bundle_path": bundlePath, @"auto_update": @(autoUpdate)},
                                 processGroup,
                                 cancelRequested,
                                 0.0,
                                 outResult);
}

NSDictionary *zxRunnerCloudSync(NSDictionary *request, double timeoutSeconds)
{
    NSDictionary *res = nil;
    int rc = zxRunnerRunStructured(@"CLOUD_SYNC",
                                   request ?: @{},
                                   NULL,
                                   NULL,
                                   timeoutSeconds > 0 ? timeoutSeconds : 60.0,
                                   &res);
    if (res) return res;
    return @{@"ok": @NO, @"error": rc < 0 ? @"iossfp-runner 未连接" : @"云同步未返回结果"};
}

NSDictionary *zxRunnerDeviceHealth(NSDictionary *request, double timeoutSeconds)
{
    NSDictionary *res = nil;
    int rc = zxRunnerRunStructured(@"SYS_HEALTH",
                                   request ?: @{},
                                   NULL,
                                   NULL,
                                   timeoutSeconds > 0 ? timeoutSeconds : 30.0,
                                   &res);
    if (res) return res;
    return @{@"ok": @NO, @"error": rc < 0 ? @"iossfp-runner 未连接" : @"设备健康服务未返回结果"};
}

BOOL zxRunnerKillActive(void)
{
    zxRunnerInit();
    [gRunnerLock lock];
    CFWriteStreamRef stream = gRunnerStream;
    if (stream) CFRetain(stream);
    [gRunnerLock unlock];
    if (!stream) return NO;
    BOOL ok = zxRunnerSend(stream, @"KILL_ACTIVE");
    CFRelease(stream);
    return ok;
}
