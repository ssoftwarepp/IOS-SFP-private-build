#import "ScriptPlayer.h"
#include <roothide.h>
#include "Play.h"
#include "SocketServer.h"
#include "Process.h"
#include "Task.h"
#include "AlertBox.h"
#include "Config.h"
#include "Common.h"
#include "Runner.h"
#include "Toast.h"
#import "../app/iossfp/RuntimeLogs.h"
#import <sys/stat.h>
#include <errno.h>
#include <signal.h>
#include <unistd.h>
#include <string.h>
#include <limits.h>

static BOOL isPlaying = false;

static NSString *ZXShellQuote(NSString *value)
{
    if (!value) return @"''";
    return [NSString stringWithFormat:@"'%@'", [value stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

static NSString *ZXFirstExecutablePath(NSArray<NSString *> *candidates)
{
    // zxPathLooksExecutable deliberately avoids isExecutableFileAtPath:, which
    // reports NO inside SpringBoard on iOS 18 even for an installed, mode 0755
    // interpreter. See the comment on it in Common.xm.
    for (NSString *path in candidates) {
        if (path.length > 0 && zxPathLooksExecutable(path.fileSystemRepresentation)) {
            return path;
        }
    }
    return nil;
}

static NSArray<NSString *> *ZXPythonCandidates(void)
{
    // Prefer specific versions before the generic `python3` symlink. If a
    // previous install of IOS-SFP (or another package) pointed `python3` at a
    // broken interpreter (e.g. Procursus 3.7 whose libpython lives at a path
    // dyld can't resolve on rootless), a versioned binary is more likely to
    // actually load. 3.7 is dropped entirely — it aborts at dyld on 15+.
    return @[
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
        @"/usr/bin/python3"
    ];
}

static NSString *ZXPythonPath(void)
{
    return ZXFirstExecutablePath(ZXPythonCandidates());
}

// Describe one candidate precisely enough to tell "the file is not there" apart
// from "the file is there and this process is not allowed to see it". Those look
// identical through isExecutableFileAtPath:, which is why a device with python3
// plainly installed could still report it missing with nothing to go on.
static NSString *ZXDescribePath(NSString *path)
{
    if (path.length == 0) return @"(empty path)";

    const char *cpath = [path fileSystemRepresentation];
    struct stat st;
    if (lstat(cpath, &st) != 0) {
        return [NSString stringWithFormat:@"%@ -> MISSING (%s)", path, strerror(errno)];
    }

    NSMutableString *line = [NSMutableString stringWithFormat:@"%@ -> mode=%04o", path, st.st_mode & 07777];

    if ((st.st_mode & S_IFMT) == S_IFLNK) {
        char target[PATH_MAX];
        ssize_t n = readlink(cpath, target, sizeof(target) - 1);
        if (n > 0) {
            target[n] = '\0';
            [line appendFormat:@" symlink->%s", target];
            struct stat tst;
            [line appendString:(stat(cpath, &tst) == 0) ? @" (target ok)" : @" (TARGET BROKEN)"];
        }
    }

    [line appendFormat:@" exec=%@", access(cpath, X_OK) == 0 ? @"yes" : [NSString stringWithFormat:@"no(%s)", strerror(errno)]];
    [line appendFormat:@" read=%@", access(cpath, R_OK) == 0 ? @"yes" : [NSString stringWithFormat:@"no(%s)", strerror(errno)]];
    [line appendFormat:@" nsexec=%@", [[NSFileManager defaultManager] isExecutableFileAtPath:path] ? @"yes" : @"no"];
    return line;
}

// Built only when the lookup has already failed, so it costs nothing normally.
static NSString *ZXPythonDiagnostics(void)
{
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:@"IOS-SFP: no usable python3 found. Interpreter search:"];
    [lines addObject:[NSString stringWithFormat:@"  jbroot(\"/usr/bin\") = %@", jbroot(@"/usr/bin")]];

    for (NSString *candidate in ZXPythonCandidates()) {
        [lines addObject:[@"  " stringByAppendingString:ZXDescribePath(candidate)]];
    }

    // Listing the directory separately matters: if the candidates all report
    // MISSING but the directory itself cannot be read, the binaries are there
    // and this process is being denied, which is a different fix entirely.
    for (NSString *binDir in @[jbroot(@"/usr/bin"), @"/var/jb/usr/bin", @"/usr/bin"]) {
        NSError *dirError = nil;
        NSArray<NSString *> *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:binDir error:&dirError];
        if (entries) {
            NSMutableArray<NSString *> *pythons = [NSMutableArray array];
            for (NSString *entry in entries) {
                if ([entry hasPrefix:@"python"]) [pythons addObject:entry];
            }
            [lines addObject:[NSString stringWithFormat:@"  listing %@: %lu entries, python*: %@",
                              binDir, (unsigned long)entries.count,
                              pythons.count ? [pythons componentsJoinedByString:@", "] : @"none"]];
        } else {
            [lines addObject:[NSString stringWithFormat:@"  listing %@: FAILED (%@)",
                              binDir, dirError.localizedDescription ?: @"unknown error"]];
        }
    }

    return [lines componentsJoinedByString:@"\n"];
}



static NSString *ZXShellPath(void)
{
    return ZXFirstExecutablePath(@[
        jbroot(@"/bin/sh"),
        jbroot(@"/usr/bin/sh"),
        @"/var/jb/bin/sh",
        @"/var/jb/usr/bin/sh",
        @"/bin/sh",
        @"/usr/bin/sh"
    ]) ?: @"/bin/sh";
}

static NSString *ZXPythonModulePath(void)
{
    // The iossfp module ships under /usr/share/iossfp/python and the postinst
    // also copies it into every installed Python's site/dist-packages. Include
    // the share path unconditionally so scripts still find `import iossfp`
    // even if the copy step skipped a Python version installed later.
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *path in @[
        jbroot(@"/usr/share/iossfp/python"),
        jbroot(@"/usr/lib/python3/site-packages"),
        jbroot(@"/usr/lib/python3/dist-packages"),
        @"/var/jb/usr/share/iossfp/python",
        @"/var/jb/usr/lib/python3/site-packages",
        @"/var/jb/usr/lib/python3/dist-packages",
        @"/usr/lib/python3/site-packages",
        @"/usr/lib/python3/dist-packages"
    ]) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
            [paths addObject:path];
        }
    }
    return [paths componentsJoinedByString:@":"];
}

@implementation ScriptPlayer
{
    int repeatTime;
    float interval;
    float speed;
    NSString* scriptBundlePath;
    UIWindow *_playIndicator;
    int currentScriptType; // -1 no task has specified; 0 not playing but has upcoming task; 1 raw file playing; 2 py file playing
    NSTimer *replayTimer;
    UIView *circleView;
    Boolean scriptPlayForceStop;
    volatile sig_atomic_t scriptStopRequested;
    pid_t pythonProcessGroup;
    Boolean switchAppBeforePlaying;
    int _completedRuns;
}

- (BOOL)isPlaying {
    return isPlaying;
}

- (int)getCompletedRuns {
    return _completedRuns;
}

- (NSString*)getCurrentBundlePath {
    if (!scriptBundlePath)
    {
        return @"";
    }
    return scriptBundlePath;
}

- (void)setPath:(NSString*)path {
    if (isPlaying)
    {
        NSLog(@"com.iossfp.springboard: cannot change script path because a script is playing.");
        return;
    }
    scriptBundlePath = path;
}

- (void)setRepeatTime:(int)rt {
    if (isPlaying)
    {
        NSLog(@"com.iossfp.springboard: cannot change repeat time because a script is playing.");
        return;
    }
    repeatTime = rt;
}

- (void)setInterval:(float)intv {
    if (isPlaying)
    {
        NSLog(@"com.iossfp.springboard: cannot change interval because a script is playing.");
        return;
    }
    interval = intv;
}

- (void)setSpeed:(float)sp {
    if (isPlaying)
    {
        NSLog(@"com.iossfp.springboard: cannot change speed because a script is playing.");
        return;
    }
    speed = sp;
}

- (void)setSwitchApp:(BOOL)value {
    if (isPlaying)
    {
        NSLog(@"com.iossfp.springboard: cannot change speed because a script is playing.");
        return;
    }
    switchAppBeforePlaying = value;
}


- (id)init {
    self = [super init];
    if (self)
    {
        [self clear];
        scriptStopRequested = 0;
        pythonProcessGroup = 0;
    }
    return self;
}

- (id)initWithPath:(NSString*)path {
    self = [super init];
    if (self)
    {
        scriptBundlePath = path;
        currentScriptType = -1;
        scriptStopRequested = 0;
        pythonProcessGroup = 0;
    }
    return self;
}

-(int)runScript:(NSError**)error {
    scriptStopRequested = 0;
    pythonProcessGroup = 0;

    if (!scriptBundlePath)
    {
        NSLog(@"com.iossfp.springboard: Unable to run the script. ScriptBundlePath not set.");
        *error = [NSError errorWithDomain:@"com.iossfp.sp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Unable to run the script. ScriptBundlePath not set.\r\n"}];
        return -1;
    }

    BOOL isDir;
    if (![[NSFileManager defaultManager] fileExistsAtPath:scriptBundlePath isDirectory:&isDir] || !isDir)
    {
        NSLog(@"com.iossfp.springboard: Unable to run the script. Path not found or it is not a directory.");
        *error = [NSError errorWithDomain:@"com.iossfp.sp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Unable to run the script. Path not found or it is not a directory.\r\n"}];
        return -1;
    }

    // read info.plist into dictionary
    NSString *infoFilePath = [NSString stringWithFormat:@"%@/info.plist", scriptBundlePath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:infoFilePath isDirectory:&isDir])
    {
        NSLog(@"com.iossfp.springboard: Unable to run the script. Info.plist not found.");
        *error = [NSError errorWithDomain:@"com.iossfp.sp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Unable to run the script. Info.plist not found.\r\n"}];
        return -1;
    }
    NSDictionary *scriptInfo = [NSDictionary dictionaryWithContentsOfFile:infoFilePath];
    // get entry file extension
    NSString *entryFileName = scriptInfo[@"Entry"];
    NSString *fileExtension = [entryFileName pathExtension];

    NSString *foregroundApp = scriptInfo[@"FrontApp"];
    // call different functions depending on file extension

    // show indicator
    dispatch_async(dispatch_get_main_queue(), ^{
        // Attach to a UIWindowScene — a scene-less UIWindow is fatal from iOS 17
        // on. See the matching comment in Record.xm's startRecording.
        CGRect indicatorFrame = CGRectMake(0, 0, 10*2, 10*2);
        UIWindowScene *scene = (UIWindowScene *)[[UIApplication sharedApplication].connectedScenes anyObject];
        if (scene) {
            _playIndicator = [[UIWindow alloc] initWithWindowScene:scene];
            _playIndicator.frame = indicatorFrame;
        } else {
            _playIndicator = [[UIWindow alloc] initWithFrame:indicatorFrame];
        }
        UIViewController *indicatorRoot = [[UIViewController alloc] init];
        indicatorRoot.view.backgroundColor = [UIColor clearColor];
        _playIndicator.rootViewController = indicatorRoot;
        _playIndicator.windowLevel = UIWindowLevelStatusBar;
        [_playIndicator setBackgroundColor:[UIColor clearColor]];
        [_playIndicator setUserInteractionEnabled:NO];
        _playIndicator.accessibilityElementsHidden = YES;
        _playIndicator.isAccessibilityElement = NO;

        circleView = [[UIView alloc] initWithFrame:indicatorFrame];

        //circleView.alpha = 1;
        circleView.layer.cornerRadius = 10;  // half the width/height
        circleView.backgroundColor = [UIColor greenColor];
        circleView.isAccessibilityElement = NO;
        [_playIndicator addSubview:circleView];

        _playIndicator.hidden = NO;
    });

    NSString *entryFilePath = [scriptBundlePath stringByAppendingPathComponent:entryFileName];
    NSLog(@"com.iossfp.springboard: currently playing: %@. Repeat time: %d", entryFilePath, repeatTime);
    

    if ([fileExtension isEqualToString:@"raw"])
    {
        currentScriptType = 1;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            NSError *err = nil;
            [self playFromRawFile:entryFilePath foregroundApp:foregroundApp err:&err];
        }); 
    }
    else if ([fileExtension isEqualToString:@"py"])
    {
        currentScriptType = 2;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            NSError *err = nil;
            [self playFromPythonFile:entryFilePath foregroundApp:foregroundApp err:&err];
        });
        
    }
    else if ([[fileExtension lowercaseString] isEqualToString:@"sfb"])
    {
        currentScriptType = 2;
        NSString *bundleCopy = [scriptBundlePath copy];
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            NSError *err = nil;
            [self playFromSFBFile:bundleCopy foregroundApp:foregroundApp err:&err];
        });
    }
}

// play the script
- (int)play:(NSError**)error
{
    if (isPlaying)
    {
        NSLog(@"com.iossfp.springboard: Unable to run the script. Another script is currently running.");
        *error = [NSError errorWithDomain:@"com.iossfp.sp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Unable to run the script. Another script is currently running.\r\n"}];
        return -1;
    }
    _completedRuns = 0;
    [self runScript:error];
}


-(void)playFromRawFile:(NSString*) filePath foregroundApp:(NSString*)foregroundApp err:(NSError**)err
{
    isPlaying = true;
    if (switchAppBeforePlaying)
    {
        bringAppForeground(foregroundApp);
    }

    FILE *file = fopen([filePath UTF8String], "r");

    if (!file)
    {
        showAlertBox(@"Error", [NSString stringWithFormat:@"Cannot play this script because IOS-SFP cannot open the file. File path: %@", filePath], 999);
        isPlaying = false;
        return;
    }
    
    char buffer[256];
    int taskType;
    int sleepTime;
    
    BOOL stoppedByUser = NO;
    while (fgets(buffer, sizeof(char)*256, file) != NULL)
    {
        if (scriptPlayForceStop)
        {
            scriptPlayForceStop = false;
            stoppedByUser = YES;
            break;
        }
        if (speed > 0 && speed != 1)
        {
            // check whether need to speed up
            int type, sleepTime;
            sscanf(buffer, "%2d", &type);
            if (type == TASK_USLEEP)
            {
                sscanf(buffer, "%2d%d", &type, &sleepTime);
                sleepTime = sleepTime / speed; // truncate the float part
                processTask((UInt8*)[[NSString stringWithFormat:@"18%d", sleepTime] UTF8String], NULL);
            }
            else
            {
                processTask((UInt8*)buffer, NULL);
            }
        }
        else
        {
            processTask((UInt8*)buffer, NULL);
        }

    }
    fclose(file);

    if (!stoppedByUser) [self playHasStopped];
}

-(void) playFromPythonFile:(NSString*) filePath foregroundApp:(NSString*) foregroundApp err:(NSError**) err
{
    isPlaying = true;

    if (switchAppBeforePlaying)
    {
        bringAppForeground(foregroundApp);
    }
    
    NSString *pythonPath = ZXPythonPath();
    if (!pythonPath)
    {
        NSString *diagnostics = ZXPythonDiagnostics();
        NSLog(@"com.iossfp.springboard: %@", diagnostics);
        zxAppendRuntimeLog(diagnostics);

        showAlertBox(@"Python not installed",
                     @"IOS-SFP could not find a working python3 on this device.\n\nIf python3 is installed from Sileo already, open Logs: the interpreter search is recorded there and shows which paths were checked and why each was rejected.",
                     999);
        isPlaying = false;
        return;
    }

    if (![[NSFileManager defaultManager] fileExistsAtPath:filePath])
    {
        showAlertBox(@"Error", [NSString stringWithFormat:@"Cannot play this script. Script file not found in bdl folder. Script path: %@", filePath], 999);
        isPlaying = false;
        return;
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:ZXRuntimeLogDirectory()
                              withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dateWrapper = @"/var/mobile/Library/IOS-SFP/coreutils/ScriptRuntime/add_datetime.sh";
    NSString *shellPath = ZXShellPath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:dateWrapper]) {
        NSString *bundled = [jbroot(@"/usr/share/iossfp/add_datetime.sh") copy];
        NSString *source = [NSString stringWithContentsOfFile:bundled encoding:NSUTF8StringEncoding error:nil];
        NSRange firstLine = [source rangeOfString:@"\n"];
        if (firstLine.location != NSNotFound) {
            NSString *wrapper = [NSString stringWithFormat:@"#!%@\n%@", shellPath,
                                 [source substringFromIndex:NSMaxRange(firstLine)]];
            [wrapper writeToFile:dateWrapper atomically:YES encoding:NSUTF8StringEncoding error:nil];
            chmod(dateWrapper.UTF8String, 0755);
        }
    }

    NSString *scriptDir = [filePath stringByDeletingLastPathComponent];
    NSString *statusFile = @"/var/mobile/Library/IOS-SFP/coreutils/ScriptRuntime/last_python_status";
    NSString *pythonModulePath = ZXPythonModulePath();
    NSString *envPrefix = pythonModulePath.length > 0 ? [NSString stringWithFormat:@"PYTHONPATH=%@ ", ZXShellQuote(pythonModulePath)] : @"";
    NSString *commandToRun = [NSString stringWithFormat:@"rm -f %@; (cd %@ && %@%@ -u %@ 2>&1; echo $? > %@) | %@ %@ %@; exit $(cat %@ 2>/dev/null || echo 1)",
                              ZXShellQuote(statusFile),
                              ZXShellQuote(scriptDir),
                              envPrefix,
                              ZXShellQuote(pythonPath),
                              ZXShellQuote(filePath),
                              ZXShellQuote(statusFile),
                              ZXShellQuote(shellPath),
                              ZXShellQuote(dateWrapper),
                              ZXShellQuote(filePath),
                              ZXShellQuote(statusFile)];
    NSLog(@"com.iossfp.springboard: command to run for running py file %@", commandToRun);

    int shellExitCode = system2Cancelable([commandToRun UTF8String], NULL, NULL,
                                          &pythonProcessGroup, &scriptStopRequested);
    BOOL stoppedByUser = scriptStopRequested != 0;
    scriptStopRequested = 0;
    NSString *statusText = [NSString stringWithContentsOfFile:statusFile encoding:NSUTF8StringEncoding error:nil];
    int pythonExitCode = statusText ? [statusText intValue] : shellExitCode;
    if (!stoppedByUser && pythonExitCode != 0) {
        NSString *title = @"Script Error";
        NSString *message;
        NSString *logTail = ZXReadRuntimeLogs(262144);
        BOOL dyldLibpythonMissing = [logTail rangeOfString:@"Library not loaded" options:0].location != NSNotFound &&
                                    [logTail rangeOfString:@"libpython" options:0].location != NSNotFound;
        if (statusText == nil && shellExitCode < 0) {
            // system2 failed before python could run — spawn was denied or the
            // shell was unusable. Common on semi-jailbreaks with stripped
            // entitlements. Check Console.app for `system2` NSLog output.
            title = @"Script could not launch";
            message = @"IOS-SFP could not start a shell to run the script (posix_spawn failed).\n\nOpen Logs: the exact error and the shell path it tried are recorded there.";
        } else if (pythonExitCode == 134 && dyldLibpythonMissing) {
            // 134 = SIGABRT. Dyld couldn't find libpython — the interpreter
            // was linked against a path that doesn't exist on this JB (classic
            // Procursus python3.7 on rootless).
            title = @"Python interpreter is broken";
            message = @"The installed python3 aborted at launch because dyld cannot find its libpython dylib.\n\nInstall the 'python3' package (3.9 or newer) from Sileo (Procursus), then reinstall IOS-SFP so it re-picks the working interpreter.";
        } else if (pythonExitCode == 125) {
            title = @"Script could not launch";
            message = @"IOS-SFP started a process but the system refused to run a shell inside it.\n\nOpen Logs: the line beginning 'execve failed' gives the exact reason.";
        } else if (pythonExitCode == 127) {
            title = @"Python could not be run";
            message = @"The shell started but could not run python3.\n\nOpen Logs for the exact error. If python3 is not installed, install it from Sileo (Procursus).";
        } else {
            message = [NSString stringWithFormat:@"Python script exited with code %d. Open Logs for the traceback.", pythonExitCode];
        }
        NSLog(@"com.iossfp.springboard: %@ — %@", title, message);
        showAlertBox(title, message, 999);
    }
    if (!stoppedByUser) [self playHasStopped];
}

-(void) playFromSFBFile:(NSString*) bundlePath foregroundApp:(NSString*) foregroundApp err:(NSError**) err
{
    isPlaying = true;

    if (switchAppBeforePlaying && foregroundApp.length > 0)
    {
        bringAppForeground(foregroundApp);
    }

    if (!zxRunnerWaitAvailable(5.0))
    {
        showAlertBox(@"Runner unavailable",
                     @"iossfp-runner 守护进程未连接，无法运行受保护脚本。请重启设备或检查 launchd 服务。",
                     999);
        isPlaying = false;
        [self clear];
        return;
    }

    NSDictionary *playCfg = [NSDictionary dictionaryWithContentsOfFile:SCRIPT_PLAY_CONFIG_PATH];
    NSDictionary *ind = [playCfg isKindOfClass:[NSDictionary class]] ? playCfg[@"individual_configs"] : nil;
    NSDictionary *entryCfg = [ind isKindOfClass:[NSDictionary class]] ? ind[bundlePath] : nil;
    BOOL daemonMode = [entryCfg isKindOfClass:[NSDictionary class]] && [entryCfg[@"daemon_mode"] boolValue];
    if (daemonMode) {
        zxSetActiveDaemonBundle(bundlePath);
    }

    NSDictionary *meta = nil;
    int exitCode = -1;
    BOOL stoppedByUser = NO;
    int consecutiveRunnerDrops = 0;

    for (;;) {
        CFAbsoluteTime attemptStart = CFAbsoluteTimeGetCurrent();
        meta = nil;
        exitCode = zxRunnerRunSFB(bundlePath, YES, &pythonProcessGroup, &scriptStopRequested, &meta);
        stoppedByUser = scriptStopRequested != 0;
        if (stoppedByUser) break;

        BOOL hasScriptError = [meta[@"error"] isKindOfClass:[NSString class]] && [meta[@"error"] length] > 0;
        BOOL rolledBack = [meta[@"rolled_back"] boolValue];
        BOOL runnerDropped = (exitCode == -1 && !hasScriptError && !rolledBack);
        if (!runnerDropped) break;

        NSTimeInterval lived = CFAbsoluteTimeGetCurrent() - attemptStart;
        if (lived >= 60.0) {
            consecutiveRunnerDrops = 0;
        }
        consecutiveRunnerDrops++;
        if (consecutiveRunnerDrops > 5) {
            break;
        }

        zxAppendRuntimeLog([NSString stringWithFormat:
            @"IOS-SFP: iossfp-runner disconnected unexpectedly while running %@ (drop %d/5); waiting for reconnect to auto-resume...",
            bundlePath.lastPathComponent, consecutiveRunnerDrops]);

        BOOL reconnected = NO;
        for (int tick = 0; tick < 50; tick++) {
            if (scriptStopRequested != 0) {
                stoppedByUser = YES;
                break;
            }
            if (zxRunnerWaitAvailable(0.2)) {
                reconnected = YES;
                break;
            }
        }
        if (stoppedByUser || !reconnected) break;
        // Brief settle so the freshly launched runner finishes startup_recovery cleanup.
        usleep(500 * 1000);
        if (scriptStopRequested != 0) {
            stoppedByUser = YES;
            break;
        }
        zxAppendRuntimeLog([NSString stringWithFormat:
            @"IOS-SFP: iossfp-runner reconnected; seamlessly resuming %@.",
            bundlePath.lastPathComponent]);
    }

    scriptStopRequested = 0;
    if (stoppedByUser || !daemonMode) {
        zxSetActiveDaemonBundle(nil);
    }

    if ([meta[@"updated"] boolValue]) {
        NSString *ver = [meta[@"updated_version"] isKindOfClass:[NSString class]] ? meta[@"updated_version"] : @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            [Toast showToastWithContent:[NSString stringWithFormat:@"脚本已自动更新至 v%@", ver]
                                   type:0 duration:2.5f position:0 fontSize:14];
        });
    }

    if ([meta[@"rolled_back"] boolValue]) {
        NSString *msg = [meta[@"rollback_message"] isKindOfClass:[NSString class]]
            ? meta[@"rollback_message"] : @"新版本启动异常，已自动回退到上一版本。";
        showAlertBox(@"脚本已自动回滚", msg, 999);
    } else if (!stoppedByUser && exitCode != 0) {
        NSString *reason = [meta[@"error"] isKindOfClass:[NSString class]] && [meta[@"error"] length] > 0
            ? meta[@"error"]
            : [NSString stringWithFormat:@"受保护脚本异常退出（退出码 %d），请查看运行日志。", exitCode];
        showAlertBox(@"Script Error", reason, 999);
    }

    if (!stoppedByUser) [self playHasStopped];
}

- (void)replay:(NSTimer*)nstimer {
    NSLog(@"com.iossfp.springboard: script is replaying...");
    NSError *err = nil;

    [self runScript:&err];

    CFRunLoopStop(CFRunLoopGetCurrent());
}

-(void) playHasStopped
{
    // If forceStop already called clear(), isPlaying is false — don't show finished popup
    if (!isPlaying) return;

    NSLog(@"com.iossfp.springboard: script has finished");
    _completedRuns++;

    // check whether need to replay
    if (repeatTime != 0)
    {    
        dispatch_async(dispatch_get_main_queue(), ^{
            circleView.backgroundColor = [UIColor orangeColor];
        });

        NSLog(@"com.iossfp.springboard: need replay. Replay time: %d", repeatTime);

        replayTimer = [NSTimer scheduledTimerWithTimeInterval:interval
         target:self selector:@selector(replay:) 
         userInfo:nil repeats:NO];
        repeatTime--;

        currentScriptType = 0;

        CFRunLoopRun();
    }
    else
    {
        playHasStoppedCallBack();
        [self clear];
    }



}

- (void)clear {
    repeatTime = 0;
    interval = 0.0f;
    speed = 1.0f;
    scriptBundlePath = nil;
    isPlaying = false;
    currentScriptType = -1;
    //scriptPlayForceStop = false;

    // remove indicator
    dispatch_async(dispatch_get_main_queue(), ^{
        _playIndicator.hidden = YES;
        _playIndicator = nil;
    });

    if (replayTimer)
        [replayTimer invalidate];

    replayTimer = nil;
}

- (void)forceStop:(NSError**)error {
    if (currentScriptType == -1)
    {
        NSLog(@"com.iossfp.springboard: Cannot stop playing script. No script is playing.");
        *error = [NSError errorWithDomain:@"com.iossfp.sp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Cannot stop script. No script is playing.\r\n"}];
        return;
    }

    if (currentScriptType == 0)
    {
        [self clear];
    }
    else if (currentScriptType == 1)
    {
        // make stop to be true
        scriptPlayForceStop = true;
        [self clear];
    }
    else if (currentScriptType == 2)
    {
        scriptStopRequested = 1;
        pid_t processGroup = pythonProcessGroup;
        if (processGroup > 0) {
            // Graceful SIGTERM first so managed Python scripts can run finally blocks
            // (e.g. exit blackout mode, flush logs, report stop), then SIGKILL after 500ms.
            if (kill(-processGroup, SIGTERM) == 0) {
                for (int i = 0; i < 20; ++i) {
                    usleep(25 * 1000);
                    if (kill(-processGroup, 0) != 0 && errno == ESRCH) {
                        processGroup = 0;
                        break;
                    }
                }
            }
            if (processGroup > 0 && kill(-processGroup, SIGKILL) != 0 && errno != ESRCH) {
                NSLog(@"com.iossfp.springboard: failed to stop Python process group %d: errno %d",
                      processGroup, errno);
            }
        }
        [self clear];
    }
    else
    {
        NSLog(@"com.iossfp.springboard: unknown currently playing script type.");
        *error = [NSError errorWithDomain:@"com.iossfp.sp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Cannot stop script. Unkonwn currently playing script type.\r\n"}];
        return;
    }

}

@end
