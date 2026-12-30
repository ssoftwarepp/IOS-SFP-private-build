#import "Popup.h"
#include <roothide.h>
#import "Screen.h"
#import "Record.h"
#include "Play.h"
#include "AlertBox.h"
#include "Toast.h"
#include "Common.h"
#include "Config.h"
#import "ScriptSettings.h"
#import <UIKit/UIKit.h>
#include <math.h>

#define BTN_H 40
#define SETTINGS_KEY_REPEAT  @"repeat_times"
#define SETTINGS_KEY_SPEED   @"speed"
#define SETTINGS_KEY_INTERVAL @"interval"
#define SETTINGS_KEY_ENABLED @"settings_enabled"

static UIButton* makeBtn(NSString *title, UIColor *color) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    b.backgroundColor = [UIColor secondarySystemBackgroundColor];
    b.layer.cornerRadius = 8;
    b.layer.borderColor = color.CGColor;
    b.layer.borderWidth = 1;
    [b setTitleColor:color forState:UIControlStateNormal];
    return b;
}

static UIImage *panelSymbol(NSString *name) {
    if (@available(iOS 13.0, *)) {
        return [UIImage systemImageNamed:name];
    }
    return nil;
}

static void styleIconButton(UIButton *button, NSString *symbolName, UIColor *color) {
    UIImage *image = panelSymbol(symbolName);
    if (image) {
        [button setImage:image forState:UIControlStateNormal];
        button.tintColor = color;
    }
    button.backgroundColor = [UIColor secondarySystemBackgroundColor];
    button.layer.cornerRadius = 8;
}

@implementation PopupWindow
{
    UIWindow       *_window;
    UIButton       *_backdropBtn;
    UIView         *_panelView;
    UILabel        *_titleLabel;
    UIButton       *_closeBtn;
    UIView         *_sep1;
    UIButton       *_recBtn;
    UIButton       *_stopBtn;
    UIView         *_sep2;
    UILabel        *_scriptsLabel;
    UIScrollView   *_scriptScrollView;
    UIButton       *_gearBtn;
    NSArray<NSDictionary*> *_currentItems;
    CGFloat         _panelWidth;
    CGFloat         _panelHeight;
    int             _repeatCount;
    float           _speed;
    float           _interval;
    BOOL            _settingsVisible;  // whether to show settings dialog before playing
    BOOL            isShown;
}

- (id) init {
    self = [super init];
    if (self) {
        _repeatCount = 0;
        _speed = 1.0f;
        _interval = 0.0f;
        _settingsVisible = NO;
        isShown = NO;
        _panelWidth = 260;
        _panelHeight = 320;
        [self buildWindow];
    }
    return self;
}

- (void) layoutPanelContentsForWidth:(CGFloat)pw height:(CGFloat)ph {
    _panelWidth = pw;
    _panelHeight = ph;
    _titleLabel.frame = CGRectMake(12, 8, pw - 104, 30);
    _gearBtn.frame = CGRectMake(pw - 80, 6, 36, 36);
    _closeBtn.frame = CGRectMake(pw - 42, 6, 36, 36);
    _sep1.frame = CGRectMake(0, 46, pw, 1);
    CGFloat btnW = (pw - 24) / 2;
    _recBtn.frame = CGRectMake(8, 54, btnW, BTN_H);
    _stopBtn.frame = CGRectMake(pw / 2 + 4, 54, btnW, BTN_H);
    _sep2.frame = CGRectMake(0, 54 + BTN_H + 8, pw, 1);
    _scriptsLabel.frame = CGRectMake(12, 54 + BTN_H + 14, pw - 20, 18);
    CGFloat scrollTop = 54 + BTN_H + 36;
    _scriptScrollView.frame = CGRectMake(0, scrollTop, pw, MAX(40, ph - scrollTop - 8));
}

- (void) buildWindow {
    dispatch_async(dispatch_get_main_queue(), ^{
        CGRect sb = [UIScreen mainScreen].bounds;

        UIWindowScene *scene = (UIWindowScene *)[[UIApplication sharedApplication].connectedScenes anyObject];
        if (scene) {
            _window = [[UIWindow alloc] initWithWindowScene:scene];
            _window.frame = sb;
        } else {
            _window = [[UIWindow alloc] initWithFrame:sb];
        }
        _window.windowLevel = UIWindowLevelAlert + 1;
        _window.backgroundColor = [UIColor clearColor];
        _window.autoresizingMask = UIViewAutoresizingNone;

        UIViewController *rvc = [[UIViewController alloc] init];
        rvc.view.backgroundColor = [UIColor clearColor];
        rvc.view.frame = sb;
        _window.rootViewController = rvc;

        // Full-screen transparent backdrop dismisses panel when tapping outside.
        _backdropBtn = [UIButton buttonWithType:UIButtonTypeCustom];
        _backdropBtn.frame = rvc.view.bounds;
        _backdropBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.18];
        [_backdropBtn addAction:[UIAction actionWithTitle:@"" image:nil identifier:nil handler:^(__kindof UIAction *a) {
            [self hide];
        }] forControlEvents:UIControlEventTouchUpInside];
        [rvc.view addSubview:_backdropBtn];

        _panelView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, _panelWidth, _panelHeight)];
        _panelView.backgroundColor = [UIColor systemBackgroundColor];
        _panelView.layer.cornerRadius = 14;
        _panelView.layer.borderColor = [UIColor separatorColor].CGColor;
        _panelView.layer.borderWidth = 1;
        _panelView.clipsToBounds = YES;
        [rvc.view addSubview:_panelView];
        UIView *cv = _panelView;

        // Header
        _titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _titleLabel.text = @"IOS-SFP 控制面板";
        _titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
        _titleLabel.textColor = [UIColor labelColor];
        [cv addSubview:_titleLabel];

        // ⚙️ toggle — tap to enable/disable "ask settings before play"
        _gearBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [_gearBtn setTitle:@"" forState:UIControlStateNormal];
        styleIconButton(_gearBtn, @"slider.horizontal.3", [UIColor systemBlueColor]);
        [_gearBtn addAction:[UIAction actionWithTitle:@"" image:nil identifier:nil handler:^(__kindof UIAction *a) {
            _settingsVisible = !_settingsVisible;
            [self updateSettingsButtonAppearance];
            [self saveSettings:_repeatCount speed:_speed interval:_interval enabled:_settingsVisible];
        }] forControlEvents:UIControlEventTouchUpInside];
        [cv addSubview:_gearBtn];

        // Close button
        _closeBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        [_closeBtn setTitle:@"" forState:UIControlStateNormal];
        styleIconButton(_closeBtn, @"xmark", [UIColor secondaryLabelColor]);
        [_closeBtn addAction:[UIAction actionWithTitle:@"" image:nil identifier:nil handler:^(__kindof UIAction *a) {
            [self hide];
        }] forControlEvents:UIControlEventTouchUpInside];
        [cv addSubview:_closeBtn];

        _sep1 = [self makeSepAt:CGRectZero];
        [cv addSubview:_sep1];

        // REC / STOP buttons
        _recBtn = makeBtn(@"Record", [UIColor systemRedColor]);
        [_recBtn setImage:panelSymbol(@"record.circle.fill") forState:UIControlStateNormal];
        _recBtn.tintColor = [UIColor systemRedColor];
        _recBtn.backgroundColor = [UIColor.systemRedColor colorWithAlphaComponent:0.12];
        [_recBtn addAction:[UIAction actionWithTitle:@"" image:nil identifier:nil handler:^(__kindof UIAction *a) {
            [self recordingStart];
        }] forControlEvents:UIControlEventTouchUpInside];
        [cv addSubview:_recBtn];

        _stopBtn = makeBtn(@"Stop", [UIColor secondaryLabelColor]);
        [_stopBtn setImage:panelSymbol(@"stop.fill") forState:UIControlStateNormal];
        _stopBtn.tintColor = [UIColor secondaryLabelColor];
        [_stopBtn addAction:[UIAction actionWithTitle:@"" image:nil identifier:nil handler:^(__kindof UIAction *a) {
            [self stopAction];
        }] forControlEvents:UIControlEventTouchUpInside];
        [cv addSubview:_stopBtn];

        _sep2 = [self makeSepAt:CGRectZero];
        [cv addSubview:_sep2];

        // Scripts label — shows hint when settings mode on
        _scriptsLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        _scriptsLabel.text = @"Scripts";
        _scriptsLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        _scriptsLabel.textColor = [UIColor secondaryLabelColor];
        [cv addSubview:_scriptsLabel];

        // Script scroll view
        _scriptScrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
        _scriptScrollView.backgroundColor = [UIColor clearColor];
        [cv addSubview:_scriptScrollView];

        [self repositionWindow];

        // Reposition on rotation
        [[NSNotificationCenter defaultCenter] addObserverForName:UIDeviceOrientationDidChangeNotification
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
                if (isShown) [self repositionWindow];
            }];
    });
}

- (UIView*) makeSepAt:(CGRect)r {
    UIView *s = [[UIView alloc] initWithFrame:r];
    s.backgroundColor = [UIColor separatorColor];
    return s;
}

- (void) updateSettingsButtonAppearance {
    if (!_gearBtn) return;
    _gearBtn.backgroundColor = _settingsVisible ?
        [UIColor colorWithRed:0.2 green:0.6 blue:1.0 alpha:0.25] :
        [UIColor secondarySystemBackgroundColor];
}

void applyPanelDarkMode(BOOL dark) {
    extern PopupWindow *popupWindow;
    if (popupWindow) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [popupWindow setDarkMode:dark];
        });
    }
}



- (void) repositionWindow {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!_window || !_panelView) return;
        CGRect sb = [UIScreen mainScreen].bounds;
        CGFloat shortSide = MIN(sb.size.width, sb.size.height);
        CGFloat longSide  = MAX(sb.size.width, sb.size.height);
        int ori = [Screen getScreenOrientation];
        if (ori < 1 || ori > 4) ori = 1;
        BOOL isLandscape = (ori == 3 || ori == 4);

        CGFloat pw, ph;
        if (isLandscape) {
            pw = longSide * 0.52f;
            pw = MAX(pw, 280.0f);
            pw = MIN(pw, MIN(420.0f, longSide - 64.0f));
            ph = shortSide * 0.80f;
            ph = MAX(ph, 220.0f);
            ph = MIN(ph, MAX(220.0f, shortSide - 36.0f));
        } else {
            pw = shortSide * 0.72f;
            pw = MAX(pw, 240.0f);
            pw = MIN(pw, 320.0f);
            ph = longSide * 0.55f;
            ph = MAX(ph, 280.0f);
            ph = MIN(ph, MIN(420.0f, longSide - 80.0f));
        }

        _window.frame = sb;
        _window.rootViewController.view.frame = sb;
        _backdropBtn.frame = _window.rootViewController.view.bounds;

        _panelView.transform = CGAffineTransformIdentity;
        _panelView.bounds = CGRectMake(0, 0, pw, ph);
        _panelView.center = CGPointMake(CGRectGetMidX(sb), CGRectGetMidY(sb));

        BOOL sbIsPortrait = (sb.size.height > sb.size.width);
        if (sbIsPortrait && ori == 3) {
            _panelView.transform = CGAffineTransformMakeRotation(M_PI_2);
        } else if (sbIsPortrait && ori == 4) {
            _panelView.transform = CGAffineTransformMakeRotation(-M_PI_2);
        } else if (ori == 2) {
            _panelView.transform = CGAffineTransformMakeRotation(M_PI);
        }

        [self layoutPanelContentsForWidth:pw height:ph];
        if (_currentItems) {
            [self populateScrollView:_currentItems];
        }
    });
}

- (void) populateScrollView:(NSArray<NSDictionary*>*)items {
    _currentItems = [items copy];
    for (UIView *v in _scriptScrollView.subviews) [v removeFromSuperview];
    CGFloat pw = _panelWidth > 10 ? _panelWidth : 260;
    CGFloat y = 4;
    for (NSDictionary *item in items) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        [btn setTitle:item[@"label"] forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:13];
        btn.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        BOOL hasCustomSettings = [item[@"action"] isEqualToString:@"play"] && zxScriptHasSettings(item[@"path"]);
        btn.frame = CGRectMake(8, y, pw - (hasCustomSettings ? 58 : 16), BTN_H);
        btn.backgroundColor = [UIColor secondarySystemBackgroundColor];
        btn.layer.cornerRadius = 8;
        btn.layer.borderColor = [UIColor separatorColor].CGColor;
        btn.layer.borderWidth = 1;
        NSString *action = item[@"action"];
        if ([action isEqualToString:@"folder"]) {
            [btn setImage:panelSymbol(@"folder.fill") forState:UIControlStateNormal];
            btn.tintColor = [UIColor systemBlueColor];
            [btn setTitleColor:[UIColor systemBlueColor] forState:UIControlStateNormal];
            NSString *fp = item[@"path"], *fn = item[@"folderName"];
            [btn addAction:[UIAction actionWithTitle:@"" image:nil identifier:nil handler:^(__kindof UIAction *a) {
                [self showFolder:fp name:fn];
            }] forControlEvents:UIControlEventTouchUpInside];
        } else if ([action isEqualToString:@"back"]) {
            [btn setImage:panelSymbol(@"chevron.left") forState:UIControlStateNormal];
            btn.tintColor = [UIColor systemOrangeColor];
            [btn setTitleColor:[UIColor systemOrangeColor] forState:UIControlStateNormal];
            [btn addAction:[UIAction actionWithTitle:@"" image:nil identifier:nil handler:^(__kindof UIAction *a) {
                [self refreshScriptList];
            }] forControlEvents:UIControlEventTouchUpInside];
        } else {
            [btn setImage:panelSymbol(@"play.fill") forState:UIControlStateNormal];
            btn.tintColor = [UIColor labelColor];
            NSString *fullPath = item[@"path"];
            [btn addAction:[UIAction actionWithTitle:@"" image:nil identifier:nil handler:^(__kindof UIAction *a) {
                // Logged because a play button that silently does nothing is
                // otherwise indistinguishable from one whose tap never fired.
                zxAppendRuntimeLog([NSString stringWithFormat:
                    @"IOS-SFP: panel play tapped. settingsMode=%@ path=%@",
                    _settingsVisible ? @"on" : @"off", fullPath]);
                if (_settingsVisible) {
                    UIAlertController *alert = [UIAlertController
                        alertControllerWithTitle:@"Play Settings"
                        message:item[@"label"]
                        preferredStyle:UIAlertControllerStyleAlert];
                    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
                        tf.placeholder = @"Repeat count (e.g. 3)";
                        tf.keyboardType = UIKeyboardTypeNumberPad;
                        tf.text = _repeatCount > 0 ? [NSString stringWithFormat:@"%d", _repeatCount] : @"";
                    }];
                    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
                        tf.placeholder = @"Speed (e.g. 1.0)";
                        tf.keyboardType = UIKeyboardTypeDecimalPad;
                        tf.text = [NSString stringWithFormat:@"%.1f", _speed];
                    }];
                    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
                        tf.placeholder = @"Interval between runs in sec (e.g. 0)";
                        tf.keyboardType = UIKeyboardTypeDecimalPad;
                        tf.text = _interval > 0 ? [NSString stringWithFormat:@"%.1f", _interval] : @"";
                    }];
                    [alert addAction:[UIAlertAction actionWithTitle:@"Run" style:UIAlertActionStyleDefault handler:^(UIAlertAction *aa) {
                        NSString *repeatStr  = alert.textFields[0].text;
                        NSString *speedStr   = alert.textFields[1].text;
                        NSString *intervalStr = alert.textFields[2].text;
                        int repeat   = (repeatStr.length > 0)   ? [repeatStr intValue]      : 0;
                        float sp     = (speedStr.length > 0)    ? [speedStr floatValue]     : 1.0f;
                        float intv   = (intervalStr.length > 0) ? [intervalStr floatValue]  : 0.0f;
                        if (sp <= 0) sp = 1.0f;
                        _repeatCount = repeat; _speed = sp; _interval = intv;
                        [self hide];
                        [self saveSettings:_repeatCount speed:_speed interval:_interval];
                        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                            NSError *err = nil;
                            playScriptWithSettings((UInt8*)[fullPath UTF8String], repeat, sp, intv, &err);
                            if (err) showAlertBox(@"Error", [err localizedDescription], 999);
                        });
                    }]];
                    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        UIViewController *presenter = _window.rootViewController;
                        zxAppendRuntimeLog([NSString stringWithFormat:
                            @"IOS-SFP: presenting play settings. rootVC=%@ windowHidden=%@ alreadyPresenting=%@",
                            presenter ?: @"(nil)",
                            _window.hidden ? @"yes" : @"no",
                            presenter.presentedViewController ? @"yes" : @"no"]);
                        [presenter presentViewController:alert animated:YES completion:^{
                            zxAppendRuntimeLog(@"IOS-SFP: play settings dialog presented.");
                        }];
                    });
                } else {
                    // Direct play
                    [self hide];
                    [self saveSettings:_repeatCount speed:_speed interval:_interval enabled:NO];
                    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                        NSError *err = nil;
                        int rc = playScriptWithSettings((UInt8*)[fullPath UTF8String], 0, 1.0f, 0.0f, &err);
                        zxAppendRuntimeLog([NSString stringWithFormat:
                            @"IOS-SFP: panel direct play returned %d%@", rc,
                            err ? [@", error: " stringByAppendingString:[err localizedDescription]] : @""]);
                        if (err) showAlertBox(@"Error", [err localizedDescription], 999);
                    });
                }
            }] forControlEvents:UIControlEventTouchUpInside];
        }
        [_scriptScrollView addSubview:btn];
        if (hasCustomSettings) {
            UIButton *settings = [UIButton buttonWithType:UIButtonTypeSystem];
            settings.frame = CGRectMake(pw - 46, y, 38, BTN_H);
            [settings setImage:panelSymbol(@"slider.horizontal.3") forState:UIControlStateNormal];
            settings.tintColor = UIColor.systemBlueColor;
            settings.accessibilityLabel = @"脚本设置";
            NSString *path = item[@"path"];
            [settings addAction:[UIAction actionWithTitle:@"" image:nil identifier:nil handler:^(__kindof UIAction *action) {
                [self hide];
                if (zxReserveScriptSettings()) zxPresentScriptSettings(path, NO, nil);
            }] forControlEvents:UIControlEventTouchUpInside];
            [_scriptScrollView addSubview:settings];
        }
        y += BTN_H + 6;
    }
    _scriptScrollView.contentSize = CGSizeMake(pw, y + 4);
    [_scriptScrollView setContentOffset:CGPointZero animated:NO];
}

- (void) saveSettings:(int)repeat speed:(float)speed interval:(float)interval {
    [self saveSettings:repeat speed:speed interval:interval enabled:_settingsVisible];
}

- (void) saveSettings:(int)repeat speed:(float)speed interval:(float)interval enabled:(BOOL)enabled {
    NSMutableDictionary *config = [NSMutableDictionary dictionary];
    NSDictionary *existing = [[NSDictionary alloc] initWithContentsOfFile:SCRIPT_PLAY_CONFIG_PATH];
    if (existing) [config addEntriesFromDictionary:existing];
    config[@"panelPlaybackInfo"] = @{
        SETTINGS_KEY_REPEAT: @(repeat),
        SETTINGS_KEY_SPEED: @(speed),
        SETTINGS_KEY_INTERVAL: @(interval),
        SETTINGS_KEY_ENABLED: @(enabled)
    };
    [config writeToFile:SCRIPT_PLAY_CONFIG_PATH atomically:YES];
}

- (void) showFolder:(NSString*)folderPath name:(NSString*)name {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *contents = [[fm contentsOfDirectoryAtPath:folderPath error:nil]
                         sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    NSMutableArray *items = [NSMutableArray array];
    [items addObject:@{@"label": @"← Back", @"action": @"back"}];
    for (NSString *n in contents) {
        if (![n hasSuffix:@".bdl"]) continue;
        NSString *path = [folderPath stringByAppendingPathComponent:n];
        [items addObject:@{@"label": [n substringToIndex:n.length-4], @"path": path, @"action": @"play"}];
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self populateScrollView:items]; });
}

- (void) refreshScriptList {
    NSString *base = getScriptsFolder();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *top = [[fm contentsOfDirectoryAtPath:base error:nil]
                    sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    NSMutableArray *items = [NSMutableArray array];
    for (NSString *name in top) {
        NSString *path = [base stringByAppendingPathComponent:name];
        BOOL isDir = NO; [fm fileExistsAtPath:path isDirectory:&isDir];
        if ([name hasSuffix:@".bdl"]) {
            [items addObject:@{@"label": [name substringToIndex:name.length-4], @"path": path, @"action": @"play"}];
        } else if (isDir) {
            [items addObject:@{@"label": name, @"path": path, @"folderName": name, @"action": @"folder"}];
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self populateScrollView:items]; });
}

- (void) recordingStart {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [self hide];
        NSError *err = nil;
        startRecording(0, &err);
        if (err) showAlertBox(@"Error", [NSString stringWithFormat:@"Unable to start recording: %@", [err localizedDescription]], 999);
    });
}

- (void) stopPlaying {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        NSError *err = nil;
        // Always delegate to stopScriptPlaying so iossfp-runner also terminates any
        // orphaned script process group even if SpringBoard's isPlaying flag was cleared.
        stopScriptPlaying(&err);
        // Don't show alert here — volume button handler shows it
    });
}

- (void) stopAction {
    // The Stop button is the only stop affordance in the panel, so it has to
    // mirror the hotkey handler and end a recording as well as a script.
    // It previously called -stopPlaying, which returns silently unless a script
    // is playing, so pressing Stop while recording did nothing at all and the
    // recording could only be ended with the hotkey.
    if (isRecordingStart())
    {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            stopRecording();
            showAlertBox(@"IOS-SFP", @"Recording stopped and saved.", 1);
        });
        return;
    }

    [self stopPlaying];
}

- (void) setDarkMode:(BOOL)dark {
    dispatch_async(dispatch_get_main_queue(), ^{
        _window.overrideUserInterfaceStyle = dark ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
    });
}

- (void) show {
    [self refreshScriptList];
    [self repositionWindow];
    dispatch_async(dispatch_get_main_queue(), ^{
        // Apply dark mode from config each time the panel opens
        NSDictionary *cfg = [[NSDictionary alloc] initWithContentsOfFile:SCRIPT_PLAY_CONFIG_PATH];
        NSDictionary *panelInfo = cfg[@"panelPlaybackInfo"];
        if (panelInfo) {
            _repeatCount = [panelInfo[@"repeat_times"] intValue];
            float sp = [panelInfo[@"speed"] floatValue];
            _speed = sp > 0 ? sp : 1.0f;
            _interval = [panelInfo[@"interval"] floatValue];
            _settingsVisible = [panelInfo[SETTINGS_KEY_ENABLED] boolValue];
        } else {
            _settingsVisible = NO;
        }
        [self updateSettingsButtonAppearance];
        NSDictionary *tweakCfg = nil;
        NSString *configFilePath = [NSString stringWithFormat:@"/var/mobile/Library/IOS-SFP/config/tweak/config.plist"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:configFilePath])
            tweakCfg = [[NSDictionary alloc] initWithContentsOfFile:configFilePath];
        BOOL dark = tweakCfg[@"dark_mode"] ? [tweakCfg[@"dark_mode"] boolValue] : NO;
        _window.overrideUserInterfaceStyle = dark ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
        _window.hidden = NO;
    });
    isShown = YES;
}

- (void) hide {
    dispatch_async(dispatch_get_main_queue(), ^{
        _window.hidden = YES;
    });
    isShown = NO;
}

- (BOOL) isShown { return isShown; }

@end
