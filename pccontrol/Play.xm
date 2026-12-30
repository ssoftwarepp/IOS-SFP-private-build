#include "Play.h"
#include "SocketServer.h"
#include "Process.h"
#include "Task.h"
#include "AlertBox.h"
#include "Config.h"
#import "ScriptPlayer.h"
#import "ScriptSettings.h"
#include "Common.h"
#include "Runner.h"
#import <CoreFoundation/CoreFoundation.h>

static BOOL switchAppBeforeRunScript = true;
ScriptPlayer *scriptPlayer;
static float currentRunSpeed = 1.0f;
static NSString *const kActiveDaemonPath = @"/var/mobile/Library/IOS-SFP/config/tweak/active_daemon.plist";
static int zxStartScript(NSString *path, int repeatTime, float playSpeed, float interval, NSError **error);

void initScriptPlayer()
{
    scriptPlayer = [[ScriptPlayer alloc] init];
}

void updateSwtichAppBeforeRunScript(BOOL value)
{
    switchAppBeforeRunScript = value;
}

int playScript(UInt8* path, NSError **error)
{
    if (!scriptPlayer)
    {
        NSLog(@"com.iossfp.springboard: Unable to run the script. Internal error. scriptPlayer is null.");
        *error = [NSError errorWithDomain:@"com.iossfp.sp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Unable to run the script. Internal error. scriptPlayer is null.\r\n"}];
        return -1;
    }
    NSString *rawArg = path ? [NSString stringWithUTF8String:(const char *)path] : @"";
    BOOL skipSettings = NO;
    NSRange sep = [rawArg rangeOfString:@";;"];
    NSString *actualPath = rawArg;
    if (sep.location != NSNotFound) {
        actualPath = [rawArg substringToIndex:sep.location];
        NSString *opts = [rawArg substringFromIndex:sep.location + sep.length];
        if ([opts rangeOfString:@"skipSettings=1" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [opts rangeOfString:@"skipSettings=true" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            skipSettings = YES;
        }
    }
    // read config file to get repeat time etc
    int repeatTime = 0;
    float sleepBetweenRun = 0;
    float playSpeed = 1.0f;
    
    NSLog(@"com.iossfp.springboard: path: %@", actualPath);
    NSDictionary *config = nil;
    if ([[NSFileManager defaultManager] fileExistsAtPath:SCRIPT_PLAY_CONFIG_PATH])
        config = [[NSDictionary alloc] initWithContentsOfFile:SCRIPT_PLAY_CONFIG_PATH];

    if (config)
    {
        // App-launched scripts only use per-script settings written by the app.
        // Floating panel settings are handled separately so they do not leak.
        NSDictionary *individualConfigs = config[@"individual_configs"];
        NSDictionary *scriptInfo = [individualConfigs valueForKey:actualPath];

        if (scriptInfo)
        {
            repeatTime = [scriptInfo[@"repeat_times"] intValue];
            sleepBetweenRun = [scriptInfo[@"interval"] floatValue];
            float sp = [scriptInfo[@"speed"] floatValue];
            if (sp > 0) playSpeed = sp;
        }
    }

    return playScriptWithOptions((UInt8 *)actualPath.UTF8String, repeatTime, playSpeed, sleepBetweenRun, skipSettings, error);
}

int playScriptWithSettings(UInt8* path, int repeatTime, float playSpeed, float sleepBetweenRun, NSError **error)
{
    return playScriptWithOptions(path, repeatTime, playSpeed, sleepBetweenRun, NO, error);
}

int playScriptWithOptions(UInt8* path, int repeatTime, float playSpeed, float sleepBetweenRun, BOOL skipSettings, NSError **error)
{
    if (!scriptPlayer)
    {
        NSLog(@"com.iossfp.springboard: Unable to run the script. Internal error. scriptPlayer is null.");
        *error = [NSError errorWithDomain:@"com.iossfp.sp" code:999 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Unable to run the script. Internal error. scriptPlayer is null.\r\n"}];
        return -1;
    }
    NSString *bundlePath = [[NSString stringWithUTF8String:(const char *)path] stringByStandardizingPath];
    if (!bundlePath.length) {
        *error = [NSError errorWithDomain:@"IOS-SFP" code:1 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Invalid script path\r\n"}];
        return -1;
    }
    if (isScriptPlaying() || zxScriptSettingsVisible()) {
        *error = [NSError errorWithDomain:@"IOS-SFP" code:2 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Another script or settings page is active\r\n"}];
        return -1;
    }
    if (!skipSettings && zxScriptHasSettings(bundlePath)) {
        if (!zxReserveScriptSettings()) {
            *error = [NSError errorWithDomain:@"IOS-SFP" code:2 userInfo:@{NSLocalizedDescriptionKey:@"-1;;Settings page is already active\r\n"}];
            return -1;
        }
        zxPresentScriptSettings(bundlePath, YES, ^(BOOL saved) {
            if (saved) {
                NSError *startError = nil;
                zxStartScript(bundlePath, repeatTime, playSpeed, sleepBetweenRun, &startError);
                if (startError) showAlertBox(@"Error", startError.localizedDescription, 999);
            }
        });
        return 0;
    }
    return zxStartScript(bundlePath, repeatTime, playSpeed, sleepBetweenRun, error);
}

static int zxStartScript(NSString *path, int repeatTime, float playSpeed, float interval, NSError **error) {
    if (playSpeed <= 0) playSpeed = 1.0f;
    currentRunSpeed = playSpeed;

    [scriptPlayer setPath:path];
    [scriptPlayer setRepeatTime:repeatTime];
    [scriptPlayer setSpeed:playSpeed];
    [scriptPlayer setInterval:interval];
    [scriptPlayer setSwitchApp:switchAppBeforeRunScript];

    [scriptPlayer play:error];

    return 0;
}


void stopScriptPlaying(NSError **error)
{
    zxSetActiveDaemonBundle(nil);
    BOOL wasPlaying = isScriptPlaying();
    if (wasPlaying) {
        [scriptPlayer forceStop:error];
    }
    // Always notify iossfp-runner to terminate any active or orphaned script process group,
    // so Stop still works even if SpringBoard lost tracking state after a runner restart.
    BOOL sentKill = zxRunnerKillActive();
    if (!wasPlaying && !sentKill && error) {
        [scriptPlayer forceStop:error];
    }
}

void zxSetActiveDaemonBundle(NSString *bundlePath)
{
    NSFileManager *fm = [NSFileManager defaultManager];
    if (bundlePath.length == 0) {
        [fm removeItemAtPath:kActiveDaemonPath error:nil];
        return;
    }
    NSDictionary *payload = @{@"bundle_path": bundlePath, @"updated_at": @((long long)[[NSDate date] timeIntervalSince1970])};
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:payload format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
    [data writeToFile:kActiveDaemonPath options:NSDataWritingAtomic error:nil];
}

void zxMaybeAutoResumeDaemonScript(void)
{
    NSDictionary *tweakCfg = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/IOS-SFP/config/tweak/config.plist"];
    if (![tweakCfg isKindOfClass:[NSDictionary class]] || ![tweakCfg[@"auto_resume_daemon"] boolValue]) return;

    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:kActiveDaemonPath];
    NSString *bundlePath = [saved isKindOfClass:[NSDictionary class]] && [saved[@"bundle_path"] isKindOfClass:[NSString class]]
        ? saved[@"bundle_path"] : nil;
    if (bundlePath.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:bundlePath]) return;

    NSDictionary *playCfg = [NSDictionary dictionaryWithContentsOfFile:SCRIPT_PLAY_CONFIG_PATH];
    NSDictionary *ind = [playCfg isKindOfClass:[NSDictionary class]] ? playCfg[@"individual_configs"] : nil;
    NSDictionary *entry = [ind isKindOfClass:[NSDictionary class]] ? ind[bundlePath] : nil;
    if (![entry isKindOfClass:[NSDictionary class]] || ![entry[@"daemon_mode"] boolValue]) return;

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (isScriptPlaying() || zxScriptSettingsVisible()) return;
        NSError *err = nil;
        zxStartScript(bundlePath, 0, 1.0f, 0.0f, &err);
    });
}

BOOL isScriptPlaying()
{
    return scriptPlayer && [scriptPlayer isPlaying];
}

void playHasStoppedCallBack()
{
    // Users can turn the "Script Finished" popup off in the app's settings
    // (Script -> Script Finished Popup). Absent key means on, so existing
    // installs keep the previous behaviour.
    NSDictionary *tweakCfg = [[NSDictionary alloc] initWithContentsOfFile:@"/var/mobile/Library/IOS-SFP/config/tweak/config.plist"];
    id showFinishedPopup = tweakCfg[@"show_script_finished_popup"];
    if (showFinishedPopup != nil && ![showFinishedPopup boolValue]) {
        NSLog(@"com.iossfp.springboard: Script Finished popup disabled in settings.");
        return;
    }

    if (CFAbsoluteTimeGetCurrent() - lastAlertBoxRequestTime() < 4.0) {
        NSLog(@"com.iossfp.springboard: skipping Script Finished popup because script recently showed an alert.");
        return;
    }

    NSString *bundlePath = [scriptPlayer getCurrentBundlePath];
    NSString *scriptName = (bundlePath.length > 0) ? [[bundlePath lastPathComponent] stringByDeletingPathExtension] : @"Unknown";
    int completedRuns = [scriptPlayer getCompletedRuns];

    NSString *msg = [NSString stringWithFormat:@"Script: %@\nSpeed: %.1f×\nPlayed: %d time(s)",
                     scriptName, currentRunSpeed, completedRuns];
    showAlertBox(@"Script Finished", msg, 0);
}
