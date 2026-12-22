#import "SFBExecutor.h"
#import "SFBCrypto.h"
#import "CloudUpdater.h"

#include <roothide.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

extern char **environ;

static NSString *const kRuntimeLogDir = @"/var/mobile/Library/ZXTouch/coreutils/ScriptRuntime";
static NSString *const kScriptPlayConfigPath = @"/var/mobile/Library/ZXTouch/config/tweak/script_play_settings.plist";
static const uint64_t kMaxSingleDayLogBytes = 20ULL * 1024ULL * 1024ULL;
static const NSTimeInterval kForceUpdateGraceSeconds = 600.0;

static const char *kSFBBootstrapPython =
    "import importlib.abc,importlib.machinery,io,os,sys,traceback,zipfile\n"
    "with os.fdopen(3,'rb') as _f:\n"
    " _raw=_f.read()\n"
    "if not _raw:\n"
    " sys.exit(2)\n"
    "_zf=zipfile.ZipFile(io.BytesIO(_raw))\n"
    "del _raw\n"
    "_names=set(_zf.namelist())\n"
    "_b=os.environ['ZX_BUNDLE_DIR']\n"
    "_e=os.environ.get('ZX_ENTRY','main.py')\n"
    "class _L(importlib.abc.InspectLoader):\n"
    " def __init__(self,p,pkg): self._p=p; self._pkg=pkg\n"
    " def get_source(self,n): return None\n"
    " def get_code(self,n): return compile(_zf.read(self._p).decode('utf-8-sig'),'<sfb:'+self._p+'>','exec')\n"
    " def exec_module(self,m):\n"
    "  m.__file__=os.path.join(_b,self._p)\n"
    "  if self._pkg: m.__path__=[]; m.__package__=m.__name__\n"
    "  exec(self.get_code(m.__name__),m.__dict__)\n"
    " def get_data(self,p): return _zf.read(p.lstrip('/'))\n"
    "class _F(importlib.abc.MetaPathFinder):\n"
    " def find_spec(self,name,path=None,target=None):\n"
    "  r=name.replace('.','/')\n"
    "  if r+'/__init__.py' in _names: return importlib.machinery.ModuleSpec(name,_L(r+'/__init__.py',True),is_package=True)\n"
    "  if r+'.py' in _names: return importlib.machinery.ModuleSpec(name,_L(r+'.py',False),is_package=False)\n"
    "  return None\n"
    "for _p in reversed(os.environ.get('ZX_PYTHON_MODULE_PATH','').split(':')):\n"
    " if _p and _p not in sys.path: sys.path.insert(0,_p)\n"
    "sys.meta_path.insert(0,_F())\n"
    "os.chdir(_b)\n"
    "_g={'__name__':'__main__','__file__':os.path.join(_b,_e),'__package__':None,'__builtins__':__builtins__}\n"
    "try:\n"
    " exec(compile(_zf.read(_e).decode('utf-8-sig'),'<sfb:'+_e+'>','exec'),_g)\n"
    "except SystemExit:\n"
    " raise\n"
    "except KeyboardInterrupt:\n"
    " sys.exit(130)\n"
    "except BaseException as _x:\n"
    " _tb=traceback.extract_tb(_x.__traceback__)\n"
    " _loc=(' at %s:%d'%(_tb[-1].filename,_tb[-1].lineno)) if _tb else ''\n"
    " sys.stderr.write('Script failed: %s: %s%s\\n'%(type(_x).__name__,_x,_loc))\n"
    " sys.stderr.flush()\n"
    " sys.exit(1)\n";

@implementation SFBExecutionResult
@end

#pragma mark - Rotating Daily Runtime Log Writer (24/7 Safe)

static pthread_mutex_t gLogLock = PTHREAD_MUTEX_INITIALIZER;
static int gLogFd = -1;
static char gLogDay[16] = {0};
static time_t gLastPruneTs = 0;

static void SFBPruneOldLogsLocked(time_t nowTs) {
    if (nowTs - gLastPruneTs < 3600) return;
    gLastPruneTs = nowTs;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSince1970:(double)(nowTs - 48 * 3600)];
    NSDateFormatter *df = [NSDateFormatter new];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.dateFormat = @"yyyy-MM-dd";
    NSCalendar *cal = [NSCalendar currentCalendar];

    for (NSString *name in [fm contentsOfDirectoryAtPath:kRuntimeLogDir error:nil]) {
        if (![name hasPrefix:@"output-"] || ![name hasSuffix:@".log"] ||
            name.length != @"output-0000-00-00.log".length) continue;
        NSString *dayStr = [name substringWithRange:NSMakeRange(7, 10)];
        NSDate *start = [df dateFromString:dayStr];
        NSDate *end = start ? [cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:start options:0] : nil;
        if (end && [end compare:cutoff] != NSOrderedDescending) {
            [fm removeItemAtPath:[kRuntimeLogDir stringByAppendingPathComponent:name] error:nil];
        }
    }
    NSString *legacy = [kRuntimeLogDir stringByAppendingPathComponent:@"output"];
    NSDate *mtime = [[fm attributesOfItemAtPath:legacy error:nil] fileModificationDate];
    if (mtime && [mtime compare:cutoff] == NSOrderedAscending) {
        [fm removeItemAtPath:legacy error:nil];
    }
}

void SFBAppendRuntimeLogLine(NSString *line) {
    if (!line) return;
    @autoreleasepool {
        time_t nowTs = time(NULL);
        struct tm lt;
        localtime_r(&nowTs, &lt);

        char dayBuf[16];
        snprintf(dayBuf, sizeof(dayBuf), "%04d-%02d-%02d", lt.tm_year + 1900, lt.tm_mon + 1, lt.tm_mday);
        char tsBuf[32];
        snprintf(tsBuf, sizeof(tsBuf), "%02d-%02d-%04d %02d:%02d:%02d",
                 lt.tm_mon + 1, lt.tm_mday, lt.tm_year + 1900, lt.tm_hour, lt.tm_min, lt.tm_sec);

        NSString *formatted = [NSString stringWithFormat:@"%s: %@\n", tsBuf, line];
        NSData *utf8 = [formatted dataUsingEncoding:NSUTF8StringEncoding];
        if (!utf8.length) return;

        pthread_mutex_lock(&gLogLock);
        SFBPruneOldLogsLocked(nowTs);

        // Rotate on day change or if the open file was deleted / exceeded 20 MiB.
        BOOL needReopen = (gLogFd < 0 || strcmp(gLogDay, dayBuf) != 0);
        if (!needReopen) {
            struct stat st;
            if (fstat(gLogFd, &st) != 0 || st.st_nlink == 0 || (uint64_t)st.st_size >= kMaxSingleDayLogBytes) {
                if (fstat(gLogFd, &st) == 0 && (uint64_t)st.st_size >= kMaxSingleDayLogBytes) {
                    (void)ftruncate(gLogFd, 0);
                    (void)lseek(gLogFd, 0, SEEK_END);
                } else {
                    needReopen = YES;
                }
            }
        }
        if (needReopen) {
            if (gLogFd >= 0) { close(gLogFd); gLogFd = -1; }
            [[NSFileManager defaultManager] createDirectoryAtPath:kRuntimeLogDir
                                      withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *logPath = [kRuntimeLogDir stringByAppendingPathComponent:
                [NSString stringWithFormat:@"output-%s.log", dayBuf]];
            gLogFd = open(logPath.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0644);
            strlcpy(gLogDay, dayBuf, sizeof(gLogDay));
        }
        if (gLogFd >= 0) {
            (void)write(gLogFd, utf8.bytes, utf8.length);
        }
        pthread_mutex_unlock(&gLogLock);
    }
}

#pragma mark - Interpreter & Per-Script Daemon Setting

static BOOL SFBLooksExecutable(const char *path) {
    struct stat st;
    return path && stat(path, &st) == 0 && S_ISREG(st.st_mode) && (st.st_mode & 0111);
}

NSString *SFBResolvePythonPath(void) {
    NSArray<NSString *> *candidates = @[
        jbroot(@"/usr/bin/python3.12"),
        jbroot(@"/usr/bin/python3.11"),
        jbroot(@"/usr/bin/python3.10"),
        jbroot(@"/usr/bin/python3.9"),
        jbroot(@"/usr/bin/python3.8"),
        jbroot(@"/usr/bin/python3"),
        @"/var/jb/usr/bin/python3.12",
        @"/var/jb/usr/bin/python3.11",
        @"/var/jb/usr/bin/python3.10",
        @"/var/jb/usr/bin/python3.9",
        @"/var/jb/usr/bin/python3.8",
        @"/var/jb/usr/bin/python3",
        @"/usr/bin/python3.12",
        @"/usr/bin/python3.11",
        @"/usr/bin/python3.10",
        @"/usr/bin/python3.9",
        @"/usr/bin/python3.8",
        @"/usr/bin/python3",
    ];
    for (NSString *p in candidates) {
        if (p.length > 0 && SFBLooksExecutable(p.fileSystemRepresentation)) return p;
    }
    return nil;
}

NSString *SFBResolvePythonModulePath(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    NSArray<NSString *> *candidates = @[
        jbroot(@"/usr/share/zxtouch/python"),
        jbroot(@"/usr/lib/python3/site-packages"),
        jbroot(@"/usr/lib/python3/dist-packages"),
        @"/var/jb/usr/share/zxtouch/python",
        @"/var/jb/usr/lib/python3/site-packages",
        @"/var/jb/usr/lib/python3/dist-packages",
        @"/usr/lib/python3/site-packages",
        @"/usr/lib/python3/dist-packages",
    ];
    for (NSString *p in candidates) {
        if ([fm fileExistsAtPath:p] && ![paths containsObject:p]) {
            [paths addObject:p];
        }
    }
    return [paths componentsJoinedByString:@":"];
}

BOOL SFBIsDaemonModeEnabledForBundle(NSString *bundlePath) {
    if (bundlePath.length == 0) return NO;
    NSString *std = [bundlePath stringByStandardizingPath];
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:kScriptPlayConfigPath];
    if (![cfg isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *individual = cfg[@"individual_configs"];
    if (![individual isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *entry = individual[std] ?: individual[bundlePath];
    return [entry isKindOfClass:[NSDictionary class]] && [entry[@"daemon_mode"] boolValue];
}

static NSArray<NSString *> *SFBBuildChildEnvironment(NSString *bundlePath, NSString *entry, NSString *modulePath) {
    NSMutableArray<NSString *> *env = [NSMutableArray array];
    NSArray<NSString *> *blocked = @[@"PYTHONPATH=", @"PYTHONSTARTUP=", @"PYTHONINSPECT=", @"PYTHONHOME=", @"ZX_"];
    if (environ) {
        for (char **p = environ; *p != NULL; p++) {
            NSString *kv = [NSString stringWithUTF8String:*p];
            if (!kv) continue;
            BOOL skip = NO;
            for (NSString *prefix in blocked) {
                if ([kv hasPrefix:prefix]) { skip = YES; break; }
            }
            if (!skip) [env addObject:kv];
        }
    }
    NSString *assetsCandidate = [bundlePath stringByAppendingPathComponent:@"assets"];
    NSString *assetsDir = [[NSFileManager defaultManager] fileExistsAtPath:assetsCandidate]
        ? assetsCandidate : bundlePath;
    [env addObject:[@"ZX_BUNDLE_DIR=" stringByAppendingString:bundlePath]];
    [env addObject:[@"ZX_ASSETS_DIR=" stringByAppendingString:assetsDir]];
    [env addObject:[@"ZX_SETTINGS_PATH=" stringByAppendingString:[bundlePath stringByAppendingPathComponent:@"settings.json"]]];
    [env addObject:[@"ZX_UPDATE_READY_PATH=" stringByAppendingString:[bundlePath stringByAppendingPathComponent:@".update_ready"]]];
    [env addObject:[NSString stringWithFormat:@"ZX_RELOAD_EXIT_CODE=%d", kSFBExitCodeGracefulReload]];
    [env addObject:[@"ZX_ENTRY=" stringByAppendingString:(entry.length ? entry : @"main.py")]];
    [env addObject:[@"ZX_PYTHON_MODULE_PATH=" stringByAppendingString:(modulePath ?: @"")]];
    [env addObject:@"ZX_PROTECTED=1"];
    return env;
}

static void SFBDrainLogPipe(int readFd) {
    NSMutableData *pending = [NSMutableData dataWithCapacity:4096];
    uint8_t buf[4096];
    for (;;) {
        ssize_t n = read(readFd, buf, sizeof(buf));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) break;
        @autoreleasepool {
            [pending appendBytes:buf length:(NSUInteger)n];
            for (;;) {
                const uint8_t *bytes = (const uint8_t *)pending.bytes;
                const uint8_t *nl = (const uint8_t *)memchr(bytes, '\n', pending.length);
                if (!nl) break;
                NSUInteger lineLen = (NSUInteger)(nl - bytes);
                NSUInteger trimLen = (lineLen > 0 && bytes[lineLen - 1] == '\r') ? lineLen - 1 : lineLen;
                NSString *line = [[NSString alloc] initWithBytes:bytes length:trimLen encoding:NSUTF8StringEncoding] ?: @"";
                SFBAppendRuntimeLogLine(line);
                [pending replaceBytesInRange:NSMakeRange(0, lineLen + 1) withBytes:NULL length:0];
            }
            // Cap partial unterminated line buffer to avoid unbounded growth.
            if (pending.length > 65536) {
                NSString *chunk = [[NSString alloc] initWithData:pending encoding:NSUTF8StringEncoding] ?: @"";
                if (chunk.length > 0) SFBAppendRuntimeLogLine(chunk);
                pending.length = 0;
            }
        }
    }
    @autoreleasepool {
        if (pending.length > 0) {
            NSString *tail = [[NSString alloc] initWithData:pending encoding:NSUTF8StringEncoding];
            if (tail.length > 0) SFBAppendRuntimeLogLine(tail);
        }
    }
    close(readFd);
}

#pragma mark - Single Launch + 24/7 Watchdog & Graceful Reload Loop

SFBExecutionResult *SFBRunEncryptedBundle(NSString *bundlePath,
                                          BOOL autoUpdate,
                                          SFBSpawnHook spawnHook,
                                          SFBStartedHook startedHook,
                                          SFBReapHook reapHook,
                                          SFBConnectionAliveHook isAliveHook) {
    SFBExecutionResult *res = [SFBExecutionResult new];
    res.exitCode = -1;

    int backoffSec = 5;

    for (;;) {
        if (isAliveHook && !isAliveHook()) break;

        // 1. Pre-run update check (or commit already-staged update).
        NSDictionary *cfg = SFBLoadCloudConfig();
        BOOL autoUpdateEnabled = autoUpdate && ((cfg[@"auto_update_on_run"] == nil) ? YES : [cfg[@"auto_update_on_run"] boolValue]);
        if (autoUpdateEnabled) {
            NSDictionary *updInfo = nil;
            NSError *updErr = nil;
            BOOL ok = SFBCheckAndUpdateBundle(bundlePath, 3.0, YES, &updInfo, &updErr);
            if (!ok) {
                res.errorMessage = updErr.localizedDescription ?: @"云更新检查失败";
                SFBAppendRuntimeLogLine([@"ZXTouch SFB update blocked: " stringByAppendingString:res.errorMessage]);
                return res;
            }
            if ([updInfo[@"updated"] boolValue]) {
                res.updated = YES;
                res.updatedVersion = [updInfo[@"version"] isKindOfClass:[NSString class]] ? updInfo[@"version"] : @"";
                SFBAppendRuntimeLogLine([NSString stringWithFormat:@"ZXTouch SFB switched to v%@", res.updatedVersion]);
            }
        }

        // 2. Load, parse, verify ECDSA signature using runtime TOFU pinned public key.
        NSString *sfbPath = [bundlePath stringByAppendingPathComponent:@"payload.sfb"];
        NSData *blob = [NSData dataWithContentsOfFile:sfbPath];
        if (blob.length == 0) {
            res.errorMessage = @"找不到 payload.sfb 文件";
            return res;
        }

        NSError *err = nil;
        SFBParsedContainer *parsed = SFBParseContainer(blob, &err);
        if (!parsed) {
            res.errorMessage = err.localizedDescription ?: @"脚本包格式无效";
            return res;
        }

        NSData *pubKey = SFBPinnedPublicKey();
        if (!SFBVerifyContainerSignature(blob, parsed, pubKey, &err)) {
            res.errorMessage = err.localizedDescription ?: @"脚本包签名校验失败";
            return res;
        }

        NSString *entry = [parsed.header[@"entry"] isKindOfClass:[NSString class]] ? parsed.header[@"entry"] : @"main.py";
        NSString *minPlatform = [parsed.header[@"min_platform"] isKindOfClass:[NSString class]] ? parsed.header[@"min_platform"] : @"";
        if (!SFBVersionMeetsMinimum(SFBCurrentPlatformVersion(), minPlatform)) {
            res.errorMessage = [NSString stringWithFormat:@"脚本需要底座版本 >= %@（当前 %@）", minPlatform, SFBCurrentPlatformVersion()];
            return res;
        }

        // 3. Resolve master key (online /unlock with device-bound offline cache fallback!).
        NSMutableData *masterKey = SFBResolveMasterKeyForBundle(bundlePath, parsed, YES, &err);
        if (!masterKey) {
            res.errorMessage = err.localizedDescription ?: @"获取解密密钥失败";
            return res;
        }

        NSMutableData *zipData = SFBDecryptContainer(blob, parsed, masterKey, &err);
        SFBZeroData(masterKey);
        masterKey = nil;
        if (!zipData) {
            res.errorMessage = err.localizedDescription ?: @"脚本包解密失败";
            return res;
        }

        // 4. Spawn python3 -I -B -u with fd=3 in-memory ZIP pipe and log pipe.
        NSString *pythonPath = SFBResolvePythonPath();
        if (!pythonPath) {
            SFBZeroData(zipData);
            res.errorMessage = @"未找到可用的 python3 解释器";
            return res;
        }

        int payloadPipe[2] = {-1, -1};
        int logPipe[2] = {-1, -1};
        if (pipe(payloadPipe) != 0) {
            SFBZeroData(zipData);
            res.spawnFailed = YES;
            res.spawnErrno = errno;
            res.errorMessage = @"创建内存管道失败";
            return res;
        }
        if (pipe(logPipe) != 0) {
            close(payloadPipe[0]); close(payloadPipe[1]);
            SFBZeroData(zipData);
            res.spawnFailed = YES;
            res.spawnErrno = errno;
            res.errorMessage = @"创建日志管道失败";
            return res;
        }

        fcntl(payloadPipe[1], F_SETFD, FD_CLOEXEC);
        fcntl(logPipe[0], F_SETFD, FD_CLOEXEC);

        posix_spawn_file_actions_t actions;
        posix_spawn_file_actions_init(&actions);
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
        posix_spawn_file_actions_adddup2(&actions, logPipe[1], STDOUT_FILENO);
        posix_spawn_file_actions_adddup2(&actions, logPipe[1], STDERR_FILENO);
        posix_spawn_file_actions_adddup2(&actions, payloadPipe[0], 3);
        if (payloadPipe[0] != 3) posix_spawn_file_actions_addclose(&actions, payloadPipe[0]);
        posix_spawn_file_actions_addclose(&actions, payloadPipe[1]);
        posix_spawn_file_actions_addclose(&actions, logPipe[0]);
        if (logPipe[1] != STDOUT_FILENO && logPipe[1] != STDERR_FILENO) {
            posix_spawn_file_actions_addclose(&actions, logPipe[1]);
        }

        posix_spawnattr_t attrs;
        posix_spawnattr_init(&attrs);
        sigset_t none, all;
        sigemptyset(&none);
        sigfillset(&all);
        posix_spawnattr_setsigmask(&attrs, &none);
        posix_spawnattr_setsigdefault(&attrs, &all);
        posix_spawnattr_setpgroup(&attrs, 0);
        posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP);

        NSArray<NSString *> *envStrings = SFBBuildChildEnvironment(bundlePath, entry, SFBResolvePythonModulePath());
        char **envp = (char **)calloc(envStrings.count + 1, sizeof(char *));
        for (NSUInteger i = 0; i < envStrings.count; i++) {
            envp[i] = (char *)envStrings[i].UTF8String;
        }
        char *argv[] = {
            (char *)pythonPath.fileSystemRepresentation,
            (char *)"-I", (char *)"-B", (char *)"-u", (char *)"-c",
            (char *)kSFBBootstrapPython,
            NULL,
        };
        char **argvPtr = argv;
        posix_spawn_file_actions_t *actionsPtr = &actions;
        posix_spawnattr_t *attrsPtr = &attrs;

        SFBAppendRuntimeLogLine([NSString stringWithFormat:@"Start running protected script: %@ (v%@, daemon=%d)",
                                 bundlePath.lastPathComponent,
                                 parsed.header[@"version"] ?: @"?",
                                 SFBIsDaemonModeEnabledForBundle(bundlePath) ? 1 : 0]);

        CFAbsoluteTime startTs = CFAbsoluteTimeGetCurrent();
        pid_t pid = 0;
        int spawnErr = spawnHook(&pid, ^int(pid_t *pOut) {
            return posix_spawn(pOut, pythonPath.fileSystemRepresentation, actionsPtr, attrsPtr, argvPtr, envp);
        });

        free(envp);
        posix_spawn_file_actions_destroy(&actions);
        posix_spawnattr_destroy(&attrs);
        close(payloadPipe[0]);
        close(logPipe[1]);

        if (spawnErr != 0) {
            close(payloadPipe[1]);
            close(logPipe[0]);
            SFBZeroData(zipData);
            res.spawnFailed = YES;
            res.spawnErrno = spawnErr;
            res.errorMessage = [NSString stringWithFormat:@"启动 python3 失败: %s", strerror(spawnErr)];
            return res;
        }

        if (startedHook) startedHook(pid);

        // 5. Async write decrypted ZIP to fd=3 and wipe RAM immediately.
        int writeFd = payloadPipe[1];
        dispatch_group_t ioGroup = dispatch_group_create();
        dispatch_group_async(ioGroup, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            const uint8_t *ptr = (const uint8_t *)zipData.bytes;
            size_t left = zipData.length;
            while (left > 0) {
                ssize_t w = write(writeFd, ptr, left);
                if (w < 0 && errno == EINTR) continue;
                if (w <= 0) break;
                ptr += w;
                left -= (size_t)w;
            }
            close(writeFd);
            SFBZeroData(zipData);
        });

        int logReadFd = logPipe[0];
        dispatch_group_async(ioGroup, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                SFBDrainLogPipe(logReadFd);
            }
        });

        // 6. Background 30-min cloud update poller (non-blocking, offline-safe, graceful reload).
        __block volatile BOOL forceReloadTriggered = NO;
        __block volatile BOOL hardRevoked = NO;
        __block NSString *revokedReason = nil;
        __block CFAbsoluteTime forceDeadline = 0;
        dispatch_source_t pollTimer = nil;

        NSInteger pollSec = (cfg[@"poll_interval_sec"] != nil) ? [cfg[@"poll_interval_sec"] integerValue] : 1800;
        if (autoUpdateEnabled && pollSec > 0) {
            if (pollSec < 60) pollSec = 60;
            dispatch_queue_t pollQ = dispatch_queue_create("com.zjx.zxtouch.sfb.poll", DISPATCH_QUEUE_SERIAL);
            pollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, pollQ);
            // Tick every 60s so force-update grace deadlines fire promptly, while polling server every pollSec.
            __block CFAbsoluteTime nextPollAt = CFAbsoluteTimeGetCurrent() + (double)pollSec;
            dispatch_source_set_timer(pollTimer,
                                      dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC),
                                      60 * NSEC_PER_SEC,
                                      5 * NSEC_PER_SEC);
            pid_t childPid = pid;
            dispatch_source_set_event_handler(pollTimer, ^{
                @autoreleasepool {
                    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                    if (forceDeadline > 0 && now >= forceDeadline) {
                        SFBAppendRuntimeLogLine(@"ZXTouch SFB force-update grace period expired; reloading now.");
                        forceReloadTriggered = YES;
                        kill(-childPid, SIGTERM);
                        usleep(500 * 1000);
                        kill(-childPid, SIGKILL);
                        return;
                    }
                    if (now < nextPollAt) return;
                    nextPollAt = now + (double)pollSec;

                    NSDictionary *staged = nil;
                    NSError *pollErr = nil;
                    BOOL ok = SFBStageUpdateForBundle(bundlePath, 10.0, YES, &staged, &pollErr);
                    if (!ok && pollErr && (pollErr.code == SFBCloudErrorAuth || pollErr.code == SFBCloudErrorRevoked)) {
                        hardRevoked = YES;
                        revokedReason = pollErr.localizedDescription ?: @"云端账号或版本已被停用";
                        SFBAppendRuntimeLogLine([@"ZXTouch SFB revoked while running: " stringByAppendingString:revokedReason]);
                        kill(-childPid, SIGTERM);
                        usleep(500 * 1000);
                        kill(-childPid, SIGKILL);
                        return;
                    }
                    if (ok && [staged[@"staged"] boolValue]) {
                        SFBAppendRuntimeLogLine([NSString stringWithFormat:@"ZXTouch SFB background update v%@ staged (.update_ready).",
                                                 staged[@"version"] ?: @"?"]);
                        if ([staged[@"force"] boolValue] && forceDeadline == 0) {
                            forceDeadline = now + kForceUpdateGraceSeconds;
                        }
                    }
                }
            });
            dispatch_resume(pollTimer);
        }

        int status = 0;
        pid_t waited;
        do {
            waited = waitpid(pid, &status, 0);
        } while (waited < 0 && errno == EINTR);

        if (pollTimer) {
            dispatch_source_cancel(pollTimer);
            pollTimer = nil;
        }

        BOOL wasCanceled = NO;
        if (reapHook) reapHook(pid, &wasCanceled);
        dispatch_group_wait(ioGroup, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

        int code = -1;
        if (waited == pid) {
            if (WIFEXITED(status)) code = WEXITSTATUS(status);
            else if (WIFSIGNALED(status)) code = 128 + WTERMSIG(status);
        }
        res.exitCode = code;

        if (hardRevoked) {
            res.errorMessage = revokedReason ?: @"账号或版本已被停用";
            return res;
        }
        if (wasCanceled) {
            return res;
        }

        // 7. Graceful hot-reload (exit code 75 or force-update timeout): commit .staging/ & immediately relaunch!
        if (code == kSFBExitCodeGracefulReload || forceReloadTriggered) {
            NSDictionary *commitRes = nil;
            NSError *commitErr = nil;
            if (SFBCommitStagedUpdate(bundlePath, &commitRes, &commitErr)) {
                res.updated = YES;
                res.updatedVersion = [commitRes[@"version"] isKindOfClass:[NSString class]] ? commitRes[@"version"] : @"";
                SFBAppendRuntimeLogLine([NSString stringWithFormat:@"ZXTouch SFB graceful reload -> v%@", res.updatedVersion]);
            } else {
                SFBAppendRuntimeLogLine([NSString stringWithFormat:@"ZXTouch SFB reload commit skipped: %@", commitErr.localizedDescription ?: @""]);
            }
            backoffSec = 5;
            continue;
        }

        // 8. Startup health check & auto-rollback after 2 fast crashes (<10s).
        NSTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - startTs;
        NSString *rollbackMsg = nil;
        BOOL rolledBack = SFBRecordRunOutcomeAndMaybeRollback(bundlePath, elapsed, code, NO, &rollbackMsg);
        if (rolledBack) {
            res.rolledBack = YES;
            res.rollbackMessage = rollbackMsg;
            SFBAppendRuntimeLogLine([@"ZXTouch SFB auto-rollback: " stringByAppendingString:rollbackMsg ?: @""]);
        }

        // 9. Per-script 24/7 daemon watchdog loop (re-read live so App toggle takes effect immediately).
        if (!SFBIsDaemonModeEnabledForBundle(bundlePath)) {
            return res;
        }

        if (elapsed >= 60.0) backoffSec = 5;
        int waitSec = rolledBack ? 3 : backoffSec;
        SFBAppendRuntimeLogLine([NSString stringWithFormat:@"ZXTouch SFB daemon exited (code=%d, %.1fs); restarting in %ds...",
                                 code, elapsed, waitSec]);
        for (int ticks = 0; ticks < waitSec * 4; ticks++) {
            if (isAliveHook && !isAliveHook()) return res;
            usleep(250 * 1000);
        }
        if (!rolledBack) {
            if (backoffSec == 5) backoffSec = 15;
            else backoffSec = 30;
        }
    }

    return res;
}
