#import "ScriptSettings.h"
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <math.h>
#import <roothide.h>
#import "Process.h"
#import "Screen.h"
#import "DeviceControl.h"

static UIWindow *zxSettingsWindow;
static id zxSettingsPresenter;
static __weak UIWindow *zxPreviousKeyWindow;
static BOOL zxSettingsOpening;

BOOL zxScriptSettingsVisible(void) {
    @synchronized(NSFileManager.defaultManager) { return zxSettingsOpening; }
}
BOOL zxReserveScriptSettings(void) {
    @synchronized(NSFileManager.defaultManager) {
        if (zxSettingsOpening) return NO;
        zxSettingsOpening = YES;
        return YES;
    }
}

static NSString *zxBuiltinXUIRendererPath(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *candidates = @[
        jbroot(@"/usr/share/iossfp/ui/xui_renderer.html"),
        @"/var/jb/usr/share/iossfp/ui/xui_renderer.html",
        @"/usr/share/iossfp/ui/xui_renderer.html",
    ];
    for (NSString *path in candidates) {
        if (path.length > 0 && [fm fileExistsAtPath:path]) {
            return path;
        }
    }
    return candidates.firstObject;
}

BOOL zxScriptHasSettings(NSString *bundlePath) {
    NSString *std = [bundlePath stringByStandardizingPath];
    if (![std.pathExtension.lowercaseString isEqualToString:@"bdl"]) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    return [fm fileExistsAtPath:[std stringByAppendingPathComponent:@"index.html"]] ||
           [fm fileExistsAtPath:[std stringByAppendingPathComponent:@"ui.json"]];
}

static NSString *zxBridgeBootstrapJS(void) {
    return @"(function(){"
            "if(window.iosSfpBridge)return;"
            "var pending={};var seq=0;"
            "window.__iosSfpBridgeResolve=function(id,ok,payload){"
            "  var p=pending[id];if(!p)return;delete pending[id];"
            "  if(ok)p.resolve(payload);else p.reject(new Error((payload&&payload.error)||String(payload||'bridge error')));"
            "};"
            "window.iosSfpBridge={call:function(method,params){"
            "  return new Promise(function(resolve,reject){"
            "    var id='b'+(++seq)+'_'+Date.now();"
            "    pending[id]={resolve:resolve,reject:reject};"
            "    try{window.webkit.messageHandlers.iosSfpSettings.postMessage({action:'bridge',id:id,method:String(method||''),params:params||{}});}"
            "    catch(e){delete pending[id];reject(e);}"
            "  });"
            "}};"
            "})();";
}

static NSString *zxJSONLiteral(id obj) {
    if (!obj) return @"null";
    @try {
        NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:NSJSONWritingFragmentsAllowed error:nil];
        if (!data) return @"null";
        return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"null";
    } @catch (__unused NSException *exc) {
        return @"null";
    }
}

static NSDictionary *zxCaptureUnderlyingScreenForBridge(void) {
    CGImageRef cg = [Screen createScreenShotCGImageRef];
    if (!cg) {
        return @{@"ok": @NO, @"error": @"Unable to capture screen"};
    }
    int ori = [Screen getScreenOrientation];
    CGFloat scale = [Screen getScale];
    if (scale <= 0) scale = 2.0;

    CGImageRef oriented = [Screen createOrientedCGImageFromCGImage:cg orientation:ori];
    CGImageRelease(cg);
    if (!oriented) {
        return @{@"ok": @NO, @"error": @"Unable to orient screenshot"};
    }
    CGFloat physW = CGImageGetWidth(oriented);
    CGFloat physH = CGImageGetHeight(oriented);
    UIImage *image = [UIImage imageWithCGImage:oriented scale:scale orientation:UIImageOrientationUp];
    CGImageRelease(oriented);

    NSData *jpeg = image ? UIImageJPEGRepresentation(image, 0.78) : nil;
    if (!jpeg) {
        return @{@"ok": @NO, @"error": @"Failed to encode screenshot"};
    }
    return @{
        @"ok": @YES,
        @"width": @((NSInteger)llround(physW)),
        @"height": @((NSInteger)llround(physH)),
        @"scale": @(scale),
        @"mime": @"image/jpeg",
        @"data": [jpeg base64EncodedStringWithOptions:0],
    };
}

@interface ZXScriptSettingsController : UIViewController <WKScriptMessageHandler, WKNavigationDelegate>
@property (nonatomic, copy) NSString *bundlePath;
@property (nonatomic, copy) void (^completion)(BOOL);
@property (nonatomic, copy) void (^runtimeCompletion)(BOOL submitted, NSDictionary *data);
@property (nonatomic, strong) NSDictionary *runtimeSchema;
@property (nonatomic, strong) NSDictionary *runtimeValues;
@property (nonatomic, copy) NSString *runtimeHTML;
@property (nonatomic, copy) NSString *customTitle;
@property (nonatomic, assign) BOOL runtimeMode;
@property (nonatomic, assign) BOOL usingSchemaRenderer;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, assign) BOOL runAfterSave;
@property (nonatomic, assign) BOOL finished;
@end

@implementation ZXScriptSettingsController

- (void)loadView {
    self.view = [[UIView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    WKUserScript *bridgeScript = [[WKUserScript alloc] initWithSource:zxBridgeBootstrapJS()
                                                        injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                     forMainFrameOnly:YES];
    [configuration.userContentController addUserScript:bridgeScript];
    [configuration.userContentController addScriptMessageHandler:self name:@"iosSfpSettings"];
    self.webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:configuration];
    self.webView.translatesAutoresizingMaskIntoConstraints = NO;
    self.webView.navigationDelegate = self;
    [self.view addSubview:self.webView];
    [NSLayoutConstraint activateConstraints:@[
        [self.webView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.webView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.webView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor]
    ]];

    if (self.runtimeMode) {
        if (self.runtimeHTML.length > 0) {
            self.usingSchemaRenderer = NO;
            [self.webView loadHTMLString:self.runtimeHTML baseURL:nil];
        } else {
            self.usingSchemaRenderer = YES;
            NSString *renderer = zxBuiltinXUIRendererPath();
            [self.webView loadFileURL:[NSURL fileURLWithPath:renderer]
                allowingReadAccessToURL:[NSURL fileURLWithPath:[renderer stringByDeletingLastPathComponent] isDirectory:YES]];
        }
        return;
    }

    NSString *stdBundle = [self.bundlePath stringByStandardizingPath];
    NSString *html = [stdBundle stringByAppendingPathComponent:@"index.html"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:html]) {
        self.usingSchemaRenderer = NO;
        [self.webView loadFileURL:[NSURL fileURLWithPath:html]
            allowingReadAccessToURL:[NSURL fileURLWithPath:stdBundle isDirectory:YES]];
    } else {
        self.usingSchemaRenderer = YES;
        NSString *renderer = zxBuiltinXUIRendererPath();
        [self.webView loadFileURL:[NSURL fileURLWithPath:renderer]
            allowingReadAccessToURL:[NSURL fileURLWithPath:[renderer stringByDeletingLastPathComponent] isDirectory:YES]];
    }
}

- (void)viewDidLoad {
    [super viewDidLoad];
    if (self.customTitle.length > 0) {
        self.title = self.customTitle;
    } else if (self.bundlePath.length > 0) {
        self.title = [self.bundlePath.lastPathComponent stringByDeletingPathExtension];
    } else {
        self.title = @"脚本界面";
    }
    NSString *submitLabel = self.runtimeMode
        ? (self.runtimeSchema[@"submitText"] ?: @"确定")
        : (self.runAfterSave ? @"保存并运行" : @"保存");
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
        target:self action:@selector(cancelSettings)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:submitLabel style:UIBarButtonItemStyleDone
        target:self action:@selector(saveSettings)];
    self.navigationItem.rightBarButtonItem.enabled = NO;
}

- (void)cancelSettings { [self finishWithSaved:NO data:nil]; }

- (void)saveSettings {
    [self.webView evaluateJavaScript:@"window.iosSfpSettingsSubmit && window.iosSfpSettingsSubmit()"
        completionHandler:^(id result, NSError *error) {
            if (error || result == nil || [result isKindOfClass:NSNull.class])
                [self showError:@"页面需要定义 iosSfpSettingsSubmit()。"];
        }];
}

- (void)showError:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)resolveBridgeRequest:(NSString *)reqId ok:(BOOL)ok payload:(id)payload {
    if (self.finished || reqId.length == 0) return;
    NSString *idLit = zxJSONLiteral(reqId);
    NSString *valLit = zxJSONLiteral(payload ?: @{});
    NSString *js = [NSString stringWithFormat:@"window.__iosSfpBridgeResolve && window.__iosSfpBridgeResolve(%@, %@, %@);",
                    idLit, ok ? @"true" : @"false", valLit];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.finished && self.webView) {
            [self.webView evaluateJavaScript:js completionHandler:nil];
        }
    });
}

- (void)handleBridgeRequest:(NSString *)reqId method:(NSString *)method params:(NSDictionary *)params {
    if ([method isEqualToString:@"list_apps"]) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSArray *apps = zxInstalledApplications();
            if (!apps) {
                [self resolveBridgeRequest:reqId ok:NO payload:@{@"error": @"无法读取已安装应用列表"}];
            } else {
                [self resolveBridgeRequest:reqId ok:YES payload:@{@"apps": apps}];
            }
        });
        return;
    }
    if ([method isEqualToString:@"list_vpns"]) {
        NSDictionary *res = zxHandleDeviceControlRequest(@{@"action": @"get_vpn_state"});
        BOOL ok = [res[@"ok"] boolValue];
        [self resolveBridgeRequest:reqId ok:ok payload:res];
        return;
    }
    if ([method isEqualToString:@"get_clipboard"]) {
        NSString *text = UIPasteboard.generalPasteboard.string ?: @"";
        [self resolveBridgeRequest:reqId ok:YES payload:@{@"text": text}];
        return;
    }
    if ([method isEqualToString:@"set_clipboard"]) {
        NSString *text = [params[@"text"] isKindOfClass:[NSString class]] ? params[@"text"] : @"";
        UIPasteboard.generalPasteboard.string = text;
        [self resolveBridgeRequest:reqId ok:YES payload:@{@"ok": @YES}];
        return;
    }
    if ([method isEqualToString:@"get_device_info"]) {
        NSDictionary *screen = zxHandleDeviceControlRequest(@{@"action": @"get_screen_state"});
        NSDictionary *net = zxHandleDeviceControlRequest(@{@"action": @"get_network_state"});
        [self resolveBridgeRequest:reqId ok:YES payload:@{
            @"width": @([Screen getScreenWidth]),
            @"height": @([Screen getScreenHeight]),
            @"scale": @([Screen getScale]),
            @"screen": screen ?: @{},
            @"network": net ?: @{},
        }];
        return;
    }
    if ([method isEqualToString:@"reset_settings"]) {
        if (!self.runtimeMode && self.bundlePath.length > 0) {
            NSString *settingsPath = [self.bundlePath stringByAppendingPathComponent:@"settings.json"];
            [[NSFileManager defaultManager] removeItemAtPath:settingsPath error:nil];
        }
        [self resolveBridgeRequest:reqId ok:YES payload:@{@"ok": @YES}];
        return;
    }
    if ([method isEqualToString:@"screenshot"]) {
        // Temporarily hide settings overlay so the user picks coordinates/colors from the real underlying app!
        UIWindow *win = zxSettingsWindow;
        if (win) win.hidden = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            NSDictionary *shot = zxCaptureUnderlyingScreenForBridge();
            if (win && !self.finished) {
                win.hidden = NO;
                [win makeKeyAndVisible];
            }
            [self resolveBridgeRequest:reqId ok:[shot[@"ok"] boolValue] payload:shot];
        });
        return;
    }
    if ([method isEqualToString:@"cancel"]) {
        [self resolveBridgeRequest:reqId ok:YES payload:@{@"ok": @YES}];
        [self finishWithSaved:NO data:nil];
        return;
    }
    [self resolveBridgeRequest:reqId ok:NO payload:@{@"error": [NSString stringWithFormat:@"Unknown bridge method: %@", method ?: @""]}];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    NSDictionary *stored = @{};
    if (self.runtimeMode) {
        stored = [self.runtimeValues isKindOfClass:[NSDictionary class]] ? self.runtimeValues : @{};
    } else {
        NSData *savedData = [NSData dataWithContentsOfFile:[self.bundlePath stringByAppendingPathComponent:@"settings.json"]];
        id parsed = savedData ? [NSJSONSerialization JSONObjectWithData:savedData options:0 error:nil] : nil;
        if ([parsed isKindOfClass:[NSDictionary class]]) stored = parsed;
    }

    if (self.usingSchemaRenderer) {
        NSDictionary *schemaObj = self.runtimeSchema;
        if (!self.runtimeMode && !schemaObj) {
            NSData *uiData = [NSData dataWithContentsOfFile:[self.bundlePath stringByAppendingPathComponent:@"ui.json"]];
            id parsedUI = uiData ? [NSJSONSerialization JSONObjectWithData:uiData options:0 error:nil] : nil;
            schemaObj = [parsedUI isKindOfClass:[NSDictionary class]] ? parsedUI : @{};
        }
        NSString *initLit = zxJSONLiteral(@{@"schema": schemaObj ?: @{}, @"values": stored ?: @{}});
        NSString *xuiScript = [NSString stringWithFormat:@"window.dispatchEvent(new CustomEvent('ios-sfp-xui-init', {detail: %@}));", initLit];
        [webView evaluateJavaScript:xuiScript completionHandler:nil];
    } else {
        NSString *literal = zxJSONLiteral(stored ?: @{});
        NSString *script = [NSString stringWithFormat:@"window.dispatchEvent(new CustomEvent('ios-sfp-settings', {detail: %@}));", literal];
        [webView evaluateJavaScript:script completionHandler:nil];
    }
    self.navigationItem.rightBarButtonItem.enabled = YES;
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self showError:[NSString stringWithFormat:@"加载设置页失败：%@", error.localizedDescription ?: @"未知错误"]];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self showError:[NSString stringWithFormat:@"渲染设置页失败：%@", error.localizedDescription ?: @"未知错误"]];
}

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    NSDictionary *payload = [message.body isKindOfClass:NSDictionary.class] ? message.body : nil;
    NSString *action = [payload[@"action"] isKindOfClass:NSString.class] ? payload[@"action"] : @"";
    if ([action isEqualToString:@"bridge"]) {
        NSString *reqId = [payload[@"id"] isKindOfClass:NSString.class] ? payload[@"id"] : @"";
        NSString *method = [payload[@"method"] isKindOfClass:NSString.class] ? payload[@"method"] : @"";
        NSDictionary *params = [payload[@"params"] isKindOfClass:NSDictionary.class] ? payload[@"params"] : @{};
        [self handleBridgeRequest:reqId method:method params:params];
        return;
    }
    if ([action isEqualToString:@"cancel"]) {
        [self finishWithSaved:NO data:nil];
        return;
    }
    if (![action isEqualToString:@"save"] || ![payload[@"data"] isKindOfClass:NSDictionary.class]) {
        [self showError:@"设置数据必须是 JSON 对象。"]; return;
    }
    NSDictionary *dataObj = (NSDictionary *)payload[@"data"];
    if (self.runtimeMode) {
        [self finishWithSaved:YES data:dataObj];
        return;
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:dataObj options:NSJSONWritingPrettyPrinted error:nil];
    if (!json || json.length > 256 * 1024 || ![json writeToFile:[self.bundlePath stringByAppendingPathComponent:@"settings.json"] atomically:YES]) {
        [self showError:@"写入 settings.json 失败。"]; return;
    }
    [self finish:YES];
}

- (void)cleanupWindowWithSaved:(BOOL)saved data:(NSDictionary *)data {
    if (self.finished) return;
    self.finished = YES;
    [self.webView.configuration.userContentController removeScriptMessageHandlerForName:@"iosSfpSettings"];
    self.webView.navigationDelegate = nil;
    void (^done)(BOOL) = self.completion;
    void (^rtDone)(BOOL, NSDictionary *) = self.runtimeCompletion;
    self.completion = nil;
    self.runtimeCompletion = nil;
    if (zxSettingsWindow) {
        zxSettingsWindow.hidden = YES;
        zxSettingsWindow.rootViewController = nil;
        zxSettingsWindow = nil;
    }
    [zxPreviousKeyWindow makeKeyWindow];
    zxPreviousKeyWindow = nil;
    zxSettingsPresenter = nil;
    @synchronized(NSFileManager.defaultManager) { zxSettingsOpening = NO; }
    if (done) done(saved);
    if (rtDone) rtDone(saved, data ?: @{});
}

- (void)finishWithSaved:(BOOL)saved data:(NSDictionary *)data {
    [self cleanupWindowWithSaved:saved data:data];
}

- (void)finish:(BOOL)saved {
    [self cleanupWindowWithSaved:saved data:nil];
}
@end

static UIWindowScene *zxActiveWindowScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        if (ws.activationState == UISceneActivationStateForegroundActive) {
            return ws;
        }
        if (!fallback) fallback = ws;
    }
    return fallback;
}

static void zxShowControllerWindow(ZXScriptSettingsController *page) {
    UINavigationController *navigation = [[UINavigationController alloc] initWithRootViewController:page];
    UIWindowScene *scene = zxActiveWindowScene();
    CGRect sb = UIScreen.mainScreen.bounds;
    zxSettingsWindow = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:sb];
    zxSettingsWindow.frame = sb;
    zxSettingsWindow.windowLevel = UIWindowLevelAlert + 2;
    zxSettingsWindow.backgroundColor = UIColor.systemBackgroundColor;

    // Adapt orientation when SpringBoard stays portrait while the foreground app is landscape.
    int ori = [Screen getScreenOrientation];
    BOOL sbIsPortrait = (sb.size.height > sb.size.width);
    if (sbIsPortrait && (ori == 3 || ori == 4 || ori == 2)) {
        UIViewController *host = [[UIViewController alloc] init];
        host.view.backgroundColor = UIColor.systemBackgroundColor;
        host.view.frame = sb;
        [host addChildViewController:navigation];
        CGFloat shortSide = MIN(sb.size.width, sb.size.height);
        CGFloat longSide = MAX(sb.size.width, sb.size.height);
        CGRect targetBounds = (ori == 2) ? CGRectMake(0, 0, shortSide, longSide)
                                         : CGRectMake(0, 0, longSide, shortSide);
        navigation.view.transform = CGAffineTransformIdentity;
        navigation.view.bounds = targetBounds;
        navigation.view.center = CGPointMake(CGRectGetMidX(sb), CGRectGetMidY(sb));
        if (ori == 3) {
            navigation.view.transform = CGAffineTransformMakeRotation(M_PI_2);
        } else if (ori == 4) {
            navigation.view.transform = CGAffineTransformMakeRotation(-M_PI_2);
        } else {
            navigation.view.transform = CGAffineTransformMakeRotation(M_PI);
        }
        [host.view addSubview:navigation.view];
        [navigation didMoveToParentViewController:host];
        zxSettingsWindow.rootViewController = host;
        zxSettingsPresenter = host;
    } else {
        zxSettingsWindow.rootViewController = navigation;
        zxSettingsPresenter = navigation;
    }
    zxPreviousKeyWindow = UIApplication.sharedApplication.keyWindow;
    [zxSettingsWindow makeKeyAndVisible];
}

void zxPresentScriptSettings(NSString *bundlePath, BOOL runAfterSave, void (^completion)(BOOL saved)) {
    NSString *stdPath = [bundlePath stringByStandardizingPath];
    if (!zxScriptHasSettings(stdPath)) {
        @synchronized(NSFileManager.defaultManager) { zxSettingsOpening = NO; }
        if (completion) completion(NO);
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        ZXScriptSettingsController *page = [[ZXScriptSettingsController alloc] init];
        page.bundlePath = stdPath;
        page.runAfterSave = runAfterSave;
        page.completion = completion;
        zxShowControllerWindow(page);
    });
}

NSDictionary *zxPresentRuntimeUI(NSDictionary *request) {
    NSDictionary *schema = [request[@"schema"] isKindOfClass:[NSDictionary class]] ? request[@"schema"] : nil;
    NSString *html = [request[@"html"] isKindOfClass:[NSString class]] ? request[@"html"] : nil;
    if (!schema && html.length == 0) {
        return @{@"ok": @NO, @"error": @"show_ui requires schema dict or html string"};
    }
    if (!zxReserveScriptSettings()) {
        return @{@"ok": @NO, @"error": @"Another settings or UI window is already open"};
    }
    NSDictionary *values = [request[@"values"] isKindOfClass:[NSDictionary class]] ? request[@"values"] : @{};
    NSString *title = [request[@"title"] isKindOfClass:[NSString class]] ? request[@"title"] : (schema[@"title"] ?: @"脚本交互");
    double timeoutSec = 300.0;
    if ([request[@"timeout"] isKindOfClass:[NSNumber class]]) {
        double v = [request[@"timeout"] doubleValue];
        if (isfinite(v)) timeoutSec = fmax(5.0, fmin(1800.0, v));
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL didSubmit = NO;
    __block NSDictionary *submittedData = @{};
    __block __weak ZXScriptSettingsController *weakPage = nil;

    dispatch_async(dispatch_get_main_queue(), ^{
        ZXScriptSettingsController *page = [[ZXScriptSettingsController alloc] init];
        page.runtimeMode = YES;
        page.runtimeSchema = schema;
        page.runtimeValues = values;
        page.runtimeHTML = html;
        page.customTitle = title;
        page.runtimeCompletion = ^(BOOL submitted, NSDictionary *data) {
            didSubmit = submitted;
            submittedData = data ?: @{};
            dispatch_semaphore_signal(sem);
        };
        weakPage = page;
        zxShowControllerWindow(page);
    });

    long waitRes = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeoutSec * NSEC_PER_SEC)));
    if (waitRes != 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            ZXScriptSettingsController *strongPage = weakPage;
            if (strongPage && !strongPage.finished) {
                [strongPage finishWithSaved:NO data:nil];
            }
        });
        return @{@"ok": @NO, @"submitted": @NO, @"cancelled": @NO, @"timeout": @YES, @"error": @"UI timed out"};
    }
    return @{
        @"ok": @YES,
        @"submitted": @(didSubmit),
        @"cancelled": @(!didSubmit),
        @"data": didSubmit ? (submittedData ?: @{}) : @{},
    };
}
