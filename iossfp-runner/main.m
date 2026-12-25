// iossfp-runner
//
// Runs shell commands for the IOS-SFP tweak from outside SpringBoard.
//
// On iOS 18, SpringBoard's sandbox refuses to exec anything inside the jbroot:
// posix_spawn and execve both fail with EPERM, and the executable extension
// Dopamine hands every process does not authorize exec for SpringBoard there.
// The tweak therefore cannot start a script itself. This daemon runs under
// launchd as mobile, connects to the tweak's socket on port 6000, proves it is
// the real runner with a shared secret, and runs whatever the tweak sends it.
//
// One message per line, CRLF terminated:
//   runner -> tweak   40<secret>                 register
//                     41STARTED;;<job>;;<pid>     running; pid is also its process group
//                     41DONE;;<job>;;<status>     exit code, or 128 + signal number
//                     41FAILED;;<job>;;<errno>    the shell could not be started
//                     41RESULT;;<job>;;<b64json>  structured result for SFB/cloud jobs
//   tweak -> runner   RUN;;<job>;;<base64 command>
//                     RUN_SFB;;<job>;;<base64 json>
//                     CLOUD_SYNC;;<job>;;<base64 json>
//                     KILL;;<pgid>
//                     KILL_ACTIVE

#import <Foundation/Foundation.h>
#import "SFBExecutor.h"
#import "CloudUpdater.h"
#import "DeviceHealth.h"
#include <roothide.h>
#include <spawn.h>
#include <signal.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <netinet/in.h>
#include <netinet/tcp.h>

extern char **environ;
extern int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags, void *buffer, size_t buffersize);

typedef struct {
    int32_t priority;
    uint64_t user_data;
} zx_memorystatus_priority_properties_t;

static void applyRunnerJetsamProtection(void)
{
    // Raise kernel Jetsam priority into the high system-daemon / foreground band (160)
    // and set a 64 MiB task memory limit so routine memory pressure waves kill idle
    // daemons/WebContent instead of iossfp-runner. Silently ignored if unentitled.
    const uint32_t kMemCmdSetPriorityProps = 2; // MEMORYSTATUS_CMD_SET_PRIORITY_PROPERTIES
    const uint32_t kMemCmdSetTaskLimit = 6;     // MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT
    zx_memorystatus_priority_properties_t props;
    props.priority = 160;
    props.user_data = 0;
    (void)memorystatus_control(kMemCmdSetPriorityProps, getpid(), 0, &props, sizeof(props));
    (void)memorystatus_control(kMemCmdSetTaskLimit, getpid(), 64, NULL, 0);
}

#define TWEAK_PORT 6000

static NSString *const kSecretPath = @"/var/mobile/Library/IOS-SFP/config/tweak/runner.secret";
static NSString *const kActiveScriptStatePath = @"/var/mobile/Library/IOS-SFP/coreutils/ScriptRuntime/active_script.json";

// Guards gSock, gGeneration, gGroups and job sets.
static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gActiveStateLock = PTHREAD_MUTEX_INITIALIZER;
static int gSock = -1;
static unsigned long gGeneration = 0;
static NSMutableSet<NSNumber *> *gGroups;
static NSMutableSet<NSNumber *> *gKilledGroups;
static NSMutableSet<NSString *> *gActiveJobs;
static NSMutableSet<NSString *> *gCanceledJobs;

static char gShellPath[PATH_MAX];

static void sendLine(unsigned long generation, NSString *line)
{
    NSData *data = [[line stringByAppendingString:@"\r\n"] dataUsingEncoding:NSUTF8StringEncoding];

    pthread_mutex_lock(&gLock);
    // A job can outlive the connection it arrived on. Its result must not be
    // written into a newer connection that reused the same descriptor number.
    if (generation == gGeneration && gSock >= 0) {
        const uint8_t *bytes = data.bytes;
        size_t left = data.length;
        while (left > 0) {
            ssize_t n = send(gSock, bytes, left, 0);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            bytes += n;
            left -= (size_t)n;
        }
    }
    pthread_mutex_unlock(&gLock);
}

static NSString *loadOrCreateSecret(void)
{
    NSString *existing = [[NSString stringWithContentsOfFile:kSecretPath encoding:NSUTF8StringEncoding error:nil]
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (existing.length >= 64) return existing;

    uint8_t raw[32];
    arc4random_buf(raw, sizeof(raw));
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(raw) * 2];
    for (size_t i = 0; i < sizeof(raw); i++) [hex appendFormat:@"%02x", raw[i]];

    [[NSFileManager defaultManager] createDirectoryAtPath:[kSecretPath stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];

    // Created 0600 from the outset so there is no moment where it is readable
    // by anyone but mobile.
    int fd = open(kSecretPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return nil;
    fchmod(fd, 0600);
    const char *bytes = hex.UTF8String;
    BOOL ok = write(fd, bytes, strlen(bytes)) == (ssize_t)strlen(bytes);
    close(fd);
    return ok ? hex : nil;
}

static BOOL looksExecutable(const char *path)
{
    struct stat st;
    return path && stat(path, &st) == 0 && S_ISREG(st.st_mode) && (st.st_mode & 0111);
}

static void resolveShell(void)
{
    // jbroot() writes into one static buffer, so take a copy before calling it
    // or anything else that might.
    char viaJbroot[PATH_MAX];
    strlcpy(viaJbroot, jbroot("/bin/sh"), sizeof(viaJbroot));

    const char *candidates[] = { viaJbroot, "/var/jb/bin/sh", "/var/jb/usr/bin/sh", "/bin/sh", NULL };
    for (int i = 0; candidates[i]; i++) {
        if (looksExecutable(candidates[i])) {
            strlcpy(gShellPath, candidates[i], sizeof(gShellPath));
            return;
        }
    }
    strlcpy(gShellPath, "/bin/sh", sizeof(gShellPath));
}

static void prepareEnvironment(void)
{
    // launchd starts daemons with a bare environment. Scripts call plain rm,
    // cat and friends, which on a rootless jailbreak only exist in the jbroot.
    NSArray<NSString *> *dirs = @[
        jbroot(@"/usr/local/bin"), jbroot(@"/usr/bin"), jbroot(@"/bin"),
        jbroot(@"/usr/sbin"), jbroot(@"/sbin"),
        @"/usr/bin", @"/bin", @"/usr/sbin", @"/sbin"
    ];
    setenv("PATH", [dirs componentsJoinedByString:@":"].UTF8String, 1);
    setenv("HOME", "/var/mobile", 0);
    setenv("USER", "mobile", 0);
    setenv("LOGNAME", "mobile", 0);
    setenv("TMPDIR", "/var/tmp", 0);
}

static void sendResultJSON(unsigned long generation, NSString *jobId, NSDictionary *payload)
{
    NSData *json = [NSJSONSerialization dataWithJSONObject:(payload ?: @{}) options:0 error:nil];
    NSString *b64 = json ? [json base64EncodedStringWithOptions:0] : @"e30=";
    sendLine(generation, [NSString stringWithFormat:@"41RESULT;;%@;;%@", jobId, b64]);
}

static BOOL queryProcInfo(pid_t pid, char *outComm, size_t commSize, long long *outStartSec)
{
    if (pid <= 1) return NO;
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_PID, (int)pid };
    struct kinfo_proc kp;
    memset(&kp, 0, sizeof(kp));
    size_t len = sizeof(kp);
    if (sysctl(mib, 4, &kp, &len, NULL, 0) != 0 || len != sizeof(kp)) return NO;
    if (kp.kp_proc.p_pid != pid) return NO;
    if (outComm && commSize > 0) {
        strlcpy(outComm, kp.kp_proc.p_comm, commSize);
    }
    if (outStartSec) {
        *outStartSec = (long long)kp.kp_proc.p_starttime.tv_sec;
    }
    return YES;
}

static BOOL isScriptProcessComm(const char *comm)
{
    if (!comm || !comm[0]) return NO;
    return strncmp(comm, "python", 6) == 0
        || strcmp(comm, "sh") == 0
        || strcmp(comm, "bash") == 0
        || strcmp(comm, "dash") == 0
        || strcmp(comm, "zsh") == 0;
}

static void saveActiveScriptState(pid_t pid, NSString *bundlePath)
{
    if (pid <= 1) return;
    @autoreleasepool {
        char comm[32] = {0};
        long long startSec = 0;
        (void)queryProcInfo(pid, comm, sizeof(comm), &startSec);
        NSDictionary *payload = @{
            @"pid": @((int)pid),
            @"pgid": @((int)pid),
            @"start_sec": @(startSec),
            @"comm": [NSString stringWithUTF8String:comm] ?: @"",
            @"bundle_path": bundlePath ?: @"",
            @"updated_at": @((long long)time(NULL)),
        };
        NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        if (!data.length) return;
        pthread_mutex_lock(&gActiveStateLock);
        [[NSFileManager defaultManager] createDirectoryAtPath:[kActiveScriptStatePath stringByDeletingLastPathComponent]
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        [data writeToFile:kActiveScriptStatePath options:NSDataWritingAtomic error:nil];
        pthread_mutex_unlock(&gActiveStateLock);
    }
}

static void clearActiveScriptStateIfPid(pid_t pid)
{
    @autoreleasepool {
        pthread_mutex_lock(&gActiveStateLock);
        if (pid <= 0) {
            [[NSFileManager defaultManager] removeItemAtPath:kActiveScriptStatePath error:nil];
        } else {
            NSData *raw = [NSData dataWithContentsOfFile:kActiveScriptStatePath];
            id obj = raw.length ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
            if (![obj isKindOfClass:[NSDictionary class]] || [obj[@"pid"] intValue] == (int)pid) {
                [[NSFileManager defaultManager] removeItemAtPath:kActiveScriptStatePath error:nil];
            }
        }
        pthread_mutex_unlock(&gActiveStateLock);
    }
}

static void terminatePersistedOrphanScript(NSString *reason)
{
    @autoreleasepool {
        pid_t pid = 0;
        pid_t pgid = 0;
        long long savedStartSec = 0;
        pthread_mutex_lock(&gActiveStateLock);
        NSData *raw = [NSData dataWithContentsOfFile:kActiveScriptStatePath];
        id obj = raw.length ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
        if ([obj isKindOfClass:[NSDictionary class]]) {
            pid = (pid_t)[obj[@"pid"] intValue];
            pgid = (pid_t)[obj[@"pgid"] intValue];
            if (pgid <= 1) pgid = pid;
            savedStartSec = [obj[@"start_sec"] longLongValue];
        }
        pthread_mutex_unlock(&gActiveStateLock);

        if (pid > 1) {
            char comm[32] = {0};
            long long liveStartSec = 0;
            BOOL alive = queryProcInfo(pid, comm, sizeof(comm), &liveStartSec);
            BOOL sameProcess = alive && isScriptProcessComm(comm) && (savedStartSec <= 0 || liveStartSec == savedStartSec);
            if (sameProcess) {
                SFBAppendRuntimeLogLine([NSString stringWithFormat:@"IOS-SFP runner (%@): terminating orphan script pid=%d pgid=%d (%s)",
                                         reason ?: @"cleanup", (int)pid, (int)pgid, comm]);
                kill(-pgid, SIGTERM);
                usleep(200 * 1000);
                kill(-pgid, SIGKILL);
                kill(pid, SIGKILL);
            }
            clearActiveScriptStateIfPid(pid);
        }
    }
}

static void cleanupOrphanIfIdle(NSString *reason)
{
    pthread_mutex_lock(&gLock);
    BOOL hasTracked = gGroups.count > 0;
    pthread_mutex_unlock(&gLock);
    if (!hasTracked) {
        terminatePersistedOrphanScript(reason);
    }
}

static void runSFBJob(unsigned long generation, NSString *jobId, NSDictionary *params)
{
    NSString *bundlePath = [params[@"bundle_path"] isKindOfClass:[NSString class]] ? params[@"bundle_path"] : @"";
    BOOL autoUpdate = (params[@"auto_update"] == nil) ? YES : [params[@"auto_update"] boolValue];
    if (bundlePath.length == 0) {
        sendResultJSON(generation, jobId, @{@"ok": @NO, @"error": @"缺少脚本包路径"});
        sendLine(generation, [NSString stringWithFormat:@"41DONE;;%@;;-1", jobId]);
        return;
    }

    cleanupOrphanIfIdle(@"pre_launch_sfb");
    pthread_mutex_lock(&gLock);
    if (jobId.length > 0) [gActiveJobs addObject:jobId];
    pthread_mutex_unlock(&gLock);

    SFBExecutionResult *res = SFBRunEncryptedBundle(
        bundlePath,
        autoUpdate,
        ^int(pid_t *outPid, int (^doSpawn)(pid_t *pid)) {
            pthread_mutex_lock(&gLock);
            int err = (generation == gGeneration && gSock >= 0) ? doSpawn(outPid) : ENOTCONN;
            if (err == 0 && outPid && *outPid > 0) {
                [gGroups addObject:@(*outPid)];
                [gKilledGroups removeObject:@(*outPid)];
            }
            pthread_mutex_unlock(&gLock);
            if (err == 0 && outPid && *outPid > 0) {
                saveActiveScriptState(*outPid, bundlePath);
            }
            return err;
        },
        ^(pid_t pid) {
            sendLine(generation, [NSString stringWithFormat:@"41STARTED;;%@;;%d", jobId, pid]);
        },
        ^(pid_t pid, BOOL *outWasCanceled) {
            pthread_mutex_lock(&gLock);
            BOOL canceled = [gKilledGroups containsObject:@(pid)] || [gCanceledJobs containsObject:jobId];
            [gKilledGroups removeObject:@(pid)];
            if ([gGroups containsObject:@(pid)]) {
                kill(-pid, SIGKILL);
                [gGroups removeObject:@(pid)];
            }
            pthread_mutex_unlock(&gLock);
            clearActiveScriptStateIfPid(pid);
            if (outWasCanceled) *outWasCanceled = canceled;
        },
        ^BOOL(void) {
            pthread_mutex_lock(&gLock);
            BOOL alive = (generation == gGeneration && gSock >= 0 && ![gCanceledJobs containsObject:jobId]);
            pthread_mutex_unlock(&gLock);
            return alive;
        }
    );
    pthread_mutex_lock(&gLock);
    [gActiveJobs removeObject:jobId];
    [gCanceledJobs removeObject:jobId];
    pthread_mutex_unlock(&gLock);

    NSMutableDictionary *meta = [NSMutableDictionary dictionary];
    meta[@"ok"] = @(res.errorMessage.length == 0 && !res.spawnFailed);
    if (res.updated) {
        meta[@"updated"] = @YES;
        if (res.updatedVersion) meta[@"updated_version"] = res.updatedVersion;
    }
    if (res.rolledBack) {
        meta[@"rolled_back"] = @YES;
        if (res.rollbackMessage) meta[@"rollback_message"] = res.rollbackMessage;
    }
    if (res.errorMessage.length > 0) {
        meta[@"error"] = res.errorMessage;
    }
    sendResultJSON(generation, jobId, meta);
    if (res.spawnFailed) {
        sendLine(generation, [NSString stringWithFormat:@"41FAILED;;%@;;%d", jobId, res.spawnErrno ?: EIO]);
    } else {
        sendLine(generation, [NSString stringWithFormat:@"41DONE;;%@;;%d", jobId, res.exitCode]);
    }
}

static void runCloudSyncJob(unsigned long generation, NSString *jobId, NSDictionary *params)
{
    NSDictionary *result = SFBHandleCloudSyncRequest(params ?: @{});
    sendResultJSON(generation, jobId, result);
    sendLine(generation, [NSString stringWithFormat:@"41DONE;;%@;;%d", jobId, [result[@"ok"] boolValue] ? 0 : 1]);
}

static void runJob(unsigned long generation, NSString *jobId, NSString *command)
{
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    // Matches the tweak's own spawn when no pipes are requested: the command
    // writes its own log, so the shell's standard streams go nowhere.
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attrs;
    posix_spawnattr_init(&attrs);
    sigset_t none, all;
    sigemptyset(&none);
    sigfillset(&all);
    posix_spawnattr_setsigmask(&attrs, &none);
    // This daemon ignores SIGPIPE. Without resetting dispositions the script
    // would inherit that and survive a broken pipe it should die from.
    posix_spawnattr_setsigdefault(&attrs, &all);
    // A process group of its own, so a stop ends the shell, python and the
    // log pipeline together.
    posix_spawnattr_setpgroup(&attrs, 0);
    posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP);

    char *argv[] = { (char *)"sh", (char *)"-c", (char *)command.UTF8String, NULL };
    pid_t pid = 0;
    cleanupOrphanIfIdle(@"pre_launch_sh");

    pthread_mutex_lock(&gLock);
    int err = generation == gGeneration && gSock >= 0
        ? posix_spawn(&pid, gShellPath, &actions, &attrs, argv, environ)
        : ENOTCONN;
    if (err == 0) {
        [gGroups addObject:@(pid)];
        if (jobId.length > 0) [gActiveJobs addObject:jobId];
    }
    pthread_mutex_unlock(&gLock);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attrs);

    if (err != 0) {
        sendLine(generation, [NSString stringWithFormat:@"41FAILED;;%@;;%d", jobId, err]);
        return;
    }

    saveActiveScriptState(pid, @"");
    sendLine(generation, [NSString stringWithFormat:@"41STARTED;;%@;;%d", jobId, pid]);

    int status = 0;
    pid_t waited;
    do {
        waited = waitpid(pid, &status, 0);
    } while (waited < 0 && errno == EINTR);

    pthread_mutex_lock(&gLock);
    [gActiveJobs removeObject:jobId];
    [gCanceledJobs removeObject:jobId];
    // A shell can exit before its background children; retire its group together.
    if ([gGroups containsObject:@(pid)]) {
        kill(-pid, SIGKILL);
        [gGroups removeObject:@(pid)];
    }
    pthread_mutex_unlock(&gLock);
    clearActiveScriptStateIfPid(pid);

    int code = -1;
    if (waited == pid) {
        if (WIFEXITED(status)) code = WEXITSTATUS(status);
        else if (WIFSIGNALED(status)) code = 128 + WTERMSIG(status);
    }
    sendLine(generation, [NSString stringWithFormat:@"41DONE;;%@;;%d", jobId, code]);
}

static void handleLine(unsigned long generation, NSString *line)
{
    NSArray<NSString *> *parts = [line componentsSeparatedByString:@";;"];

    if (parts.count == 3 && [parts[0] isEqualToString:@"RUN"]) {
        NSString *jobId = parts[1];
        NSData *decoded = [[NSData alloc] initWithBase64EncodedString:parts[2] options:0];
        NSString *command = decoded ? [[NSString alloc] initWithData:decoded encoding:NSUTF8StringEncoding] : nil;
        if (!command) {
            sendLine(generation, [NSString stringWithFormat:@"41FAILED;;%@;;%d", jobId, EINVAL]);
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                runJob(generation, jobId, command);
            }
        });
    }
    else if (parts.count == 3 && [parts[0] isEqualToString:@"RUN_SFB"]) {
        NSString *jobId = parts[1];
        NSData *decoded = [[NSData alloc] initWithBase64EncodedString:parts[2] options:0];
        id obj = decoded ? [NSJSONSerialization JSONObjectWithData:decoded options:0 error:nil] : nil;
        if (![obj isKindOfClass:[NSDictionary class]]) {
            sendResultJSON(generation, jobId, @{@"ok": @NO, @"error": @"无效的 RUN_SFB 参数"});
            sendLine(generation, [NSString stringWithFormat:@"41FAILED;;%@;;%d", jobId, EINVAL]);
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                runSFBJob(generation, jobId, (NSDictionary *)obj);
            }
        });
    }
    else if (parts.count == 3 && [parts[0] isEqualToString:@"CLOUD_SYNC"]) {
        NSString *jobId = parts[1];
        NSData *decoded = [[NSData alloc] initWithBase64EncodedString:parts[2] options:0];
        id obj = decoded ? [NSJSONSerialization JSONObjectWithData:decoded options:0 error:nil] : nil;
        if (![obj isKindOfClass:[NSDictionary class]]) {
            sendResultJSON(generation, jobId, @{@"ok": @NO, @"error": @"无效的 CLOUD_SYNC 参数"});
            sendLine(generation, [NSString stringWithFormat:@"41DONE;;%@;;1", jobId]);
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                runCloudSyncJob(generation, jobId, (NSDictionary *)obj);
            }
        });
    }
    else if (parts.count == 3 && [parts[0] isEqualToString:@"SYS_HEALTH"]) {
        NSString *jobId = parts[1];
        NSData *decoded = [[NSData alloc] initWithBase64EncodedString:parts[2] options:0];
        id obj = decoded ? [NSJSONSerialization JSONObjectWithData:decoded options:0 error:nil] : nil;
        if (![obj isKindOfClass:[NSDictionary class]]) {
            sendResultJSON(generation, jobId, @{@"ok": @NO, @"error": @"无效的 SYS_HEALTH 参数"});
            sendLine(generation, [NSString stringWithFormat:@"41DONE;;%@;;1", jobId]);
            return;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSDictionary *res = ZXHandleSystemHealthRequest((NSDictionary *)obj);
                sendResultJSON(generation, jobId, res ?: @{@"ok": @NO, @"error": @"health handler failed"});
                sendLine(generation, [NSString stringWithFormat:@"41DONE;;%@;;%d", jobId, [res[@"ok"] boolValue] ? 0 : 1]);
            }
        });
    }
    else if (parts.count == 2 && [parts[0] isEqualToString:@"CANCEL"]) {
        NSString *jobId = parts[1];
        if (jobId.length > 0) {
            pthread_mutex_lock(&gLock);
            [gCanceledJobs addObject:jobId];
            pthread_mutex_unlock(&gLock);
        }
    }
    else if (parts.count == 2 && [parts[0] isEqualToString:@"KILL"]) {
        pid_t pgid = (pid_t)[parts[1] intValue];
        pthread_mutex_lock(&gLock);
        // Only groups this runner started, never an arbitrary pid it is handed.
        if (pgid > 1 && [gGroups containsObject:@(pgid)]) {
            [gKilledGroups addObject:@(pgid)];
            kill(-pgid, SIGKILL);
        }
        pthread_mutex_unlock(&gLock);
    }
    else if (parts.count >= 1 && [parts[0] isEqualToString:@"KILL_ACTIVE"]) {
        pthread_mutex_lock(&gLock);
        for (NSString *jid in gActiveJobs) {
            [gCanceledJobs addObject:jid];
        }
        for (NSNumber *pgidNum in gGroups) {
            pid_t pgid = (pid_t)pgidNum.intValue;
            if (pgid > 1) {
                [gKilledGroups addObject:pgidNum];
                kill(-pgid, SIGKILL);
            }
        }
        pthread_mutex_unlock(&gLock);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            terminatePersistedOrphanScript(@"stop_requested");
        });
    }
}

static int connectToTweak(void)
{
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) return -1;

    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval sendTimeout = {5, 0};
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, sizeof(sendTimeout));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(TWEAK_PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (connect(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(s);
        return -1;
    }
    return s;
}

int main(void)
{
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        // Ensure runner and spawned script processes are not throttled into
        // Darwin Background QoS (PRI=4 timer coalescing slows swipe sleeps ~3x).
        setpriority(PRIO_DARWIN_PROCESS, 0, 0);
        setpriority(PRIO_DARWIN_THREAD, 0, 0);
        applyRunnerJetsamProtection();
        gGroups = [NSMutableSet set];
        gKilledGroups = [NSMutableSet set];
        gActiveJobs = [NSMutableSet set];
        gCanceledJobs = [NSMutableSet set];
        resolveShell();
        prepareEnvironment();
        terminatePersistedOrphanScript(@"startup_recovery");
        ZXHealthStart();

        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        static dispatch_source_t termSrc = nil;
        static dispatch_source_t intSrc = nil;
        dispatch_block_t shutdownBlock = ^{
            ZXHealthReleasePower();
            _exit(0);
        };
        termSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
        dispatch_source_set_event_handler(termSrc, shutdownBlock);
        dispatch_resume(termSrc);
        intSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
        dispatch_source_set_event_handler(intSrc, shutdownBlock);
        dispatch_resume(intSrc);
    }

    for (;;) {
        @autoreleasepool {
            NSString *secret = loadOrCreateSecret();
            int s = secret ? connectToTweak() : -1;
            if (s < 0) {
                // SpringBoard is not up yet, or is respringing.
                sleep(2);
                continue;
            }

            pthread_mutex_lock(&gLock);
            gSock = s;
            unsigned long generation = ++gGeneration;
            pthread_mutex_unlock(&gLock);

            sendLine(generation, [@"40" stringByAppendingString:secret]);

            NSData *crlf = [NSData dataWithBytes:"\r\n" length:2];
            NSMutableData *pending = [NSMutableData data];
            uint8_t buf[4096];
            for (;;) {
                ssize_t n = recv(s, buf, sizeof(buf), 0);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) break;
                [pending appendBytes:buf length:(NSUInteger)n];

                for (;;) {
                    NSRange r = [pending rangeOfData:crlf options:0 range:NSMakeRange(0, pending.length)];
                    if (r.location == NSNotFound) break;
                    NSString *line = [[NSString alloc] initWithData:[pending subdataWithRange:NSMakeRange(0, r.location)]
                                                           encoding:NSUTF8StringEncoding];
                    [pending replaceBytesInRange:NSMakeRange(0, r.location + 2) withBytes:NULL length:0];
                    if (line.length) handleLine(generation, line);
                }
                // A peer that never sends a line terminator is not the tweak.
                if (pending.length > (1 << 20)) break;
            }

            pthread_mutex_lock(&gLock);
            gSock = -1;
            ++gGeneration;
            // Finish the generation before any queued runJob can spawn or register.
            for (NSNumber *pgid in gGroups) kill(-pgid.intValue, SIGKILL);
            pthread_mutex_unlock(&gLock);
            close(s);
        }
        sleep(1);
    }
}
