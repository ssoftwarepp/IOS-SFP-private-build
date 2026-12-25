//
//  SettingsPageViewController.m
//  IOS-SFP
//
//  IOS-SFP
//

#import "SettingsPageViewController.h"
#import "ScriptListTableCell.h"
#import "TouchIndicatorConfigurationViewController.h"
#import "Util.h"
#import "Socket.h"

#import "TableViewCellWithSwitch.h"
#import "TableViewCellWithSlider.h"
#import "TableViewCellWithEntry.h"

#import "GCDWebServer.h"
#import "GCDWebServerDataResponse.h"

#import <dlfcn.h>
#import <objc/runtime.h>
#import "Config.h"
#import "ConfigManager.h"
#import "../CloudUpdateHelper.h"
#import "RemoteDashboardServer.h"

#define SETTING_CELL_SWITCH 0
#define SETTING_CELL_ENTRY 1

#define ZX_ACTION_SMART_TOGGLE @"smart_toggle"
#define ZX_ACTION_TOGGLE_PANEL @"toggle_panel"
#define ZX_ACTION_STOP_SCRIPT @"stop_script"
#define ZX_ACTION_TOGGLE_RECORDING @"toggle_recording"
#define ZX_ACTION_RUN_SCRIPT @"run_script"

#define ZX_TRIGGER_VOLUME_UP @"volume_up"
#define ZX_TRIGGER_VOLUME_DOWN @"volume_down"
#define ZX_TRIGGER_HOME @"home"

static UIImage *ZXSettingsSymbol(NSString *name) {
    if (@available(iOS 13.0, *)) {
        return [UIImage systemImageNamed:name];
    }
    return nil;
}

@interface SettingsPageViewController ()
{
    GCDWebServer* _webServer;
}
@end

@implementation SettingsPageViewController
{
    NSArray *sections;
    NSArray<NSArray*> *cellsForEachSection;
    ConfigManager *configManager;
}

- (BOOL)darkModeEnabled {
    id configValue = [configManager getValueFromKey:@"dark_mode"];
    if (configValue) {
        return [configValue boolValue];
    }
    BOOL legacyValue = [[NSUserDefaults standardUserDefaults] boolForKey:@"dark_mode"];
    [configManager updateKey:@"dark_mode" forValue:@(legacyValue)];
    [configManager save];
    return legacyValue;
}

- (NSString *)triggerActionTitle:(NSString *)action {
    if ([action isEqualToString:ZX_ACTION_TOGGLE_PANEL]) return @"显示或隐藏面板";
    if ([action isEqualToString:ZX_ACTION_STOP_SCRIPT]) return @"停止脚本";
    if ([action isEqualToString:ZX_ACTION_TOGGLE_RECORDING]) return @"开始或停止录制";
    if ([action isEqualToString:ZX_ACTION_RUN_SCRIPT]) return @"运行默认脚本";
    return @"智能切换";
}

- (NSString *)triggerTitle:(NSString *)triggerKey {
    if ([triggerKey isEqualToString:ZX_TRIGGER_VOLUME_UP]) return @"音量加键";
    if ([triggerKey isEqualToString:ZX_TRIGGER_HOME]) return @"主屏幕键";
    return @"音量减键";
}

- (NSMutableDictionary *)triggerConfigForKey:(NSString *)triggerKey {
    NSMutableDictionary *allTriggers = [[configManager getValueFromKey:@"trigger_configs"] mutableCopy];
    NSDictionary *existing = [allTriggers isKindOfClass:[NSDictionary class]] ? allTriggers[triggerKey] : nil;
    if ([existing isKindOfClass:[NSDictionary class]]) return [existing mutableCopy];

    if ([triggerKey isEqualToString:ZX_TRIGGER_VOLUME_DOWN]) {
        BOOL enabled = YES;
        if ([configManager getValueFromKey:@"double_click_volume_show_popup"])
            enabled = [[configManager getValueFromKey:@"double_click_volume_show_popup"] boolValue];
        return [@{
            @"enabled": @(enabled),
            @"count": @(2),
            @"action": [configManager getValueFromKey:@"double_click_volume_action"] ?: ZX_ACTION_SMART_TOGGLE,
            @"script": [configManager getValueFromKey:@"double_click_volume_script"] ?: @""
        } mutableCopy];
    }

    return [@{@"enabled": @(NO), @"count": @(2), @"action": ZX_ACTION_SMART_TOGGLE, @"script": @""} mutableCopy];
}

- (void)saveTriggerConfig:(NSMutableDictionary *)trigger forKey:(NSString *)triggerKey {
    NSMutableDictionary *allTriggers = [[configManager getValueFromKey:@"trigger_configs"] mutableCopy];
    if (![allTriggers isKindOfClass:[NSMutableDictionary class]]) allTriggers = [NSMutableDictionary dictionary];
    allTriggers[triggerKey] = trigger;
    [configManager updateKey:@"trigger_configs" forValue:allTriggers];

    if ([triggerKey isEqualToString:ZX_TRIGGER_VOLUME_DOWN]) {
        [configManager updateKey:@"double_click_volume_show_popup" forValue:trigger[@"enabled"]];
        [configManager updateKey:@"double_click_volume_action" forValue:trigger[@"action"]];
        [configManager updateKey:@"double_click_volume_script" forValue:trigger[@"script"]];
    }
    [configManager save];
    [self reloadSettingsModel];
}

- (NSString *)triggerSummaryForKey:(NSString *)triggerKey {
    NSDictionary *trigger = [self triggerConfigForKey:triggerKey];
    if (![trigger[@"enabled"] boolValue]) return @"已关闭";
    NSString *actionTitle = [self triggerActionTitle:trigger[@"action"]];
    NSString *script = trigger[@"script"];
    if ([trigger[@"action"] isEqualToString:ZX_ACTION_RUN_SCRIPT] && [script length] > 0) {
        actionTitle = [NSString stringWithFormat:@"运行 %@", [[script lastPathComponent] stringByDeletingPathExtension]];
    }
    return [NSString stringWithFormat:@"%@ 次点击 → %@", trigger[@"count"], actionTitle];
}

- (NSArray<NSString *> *)availableScriptPaths {
    NSMutableArray *paths = [NSMutableArray array];
    NSDirectoryEnumerator *enumerator = [[NSFileManager defaultManager] enumeratorAtPath:SCRIPTS_PATH];
    NSString *relative = nil;
    while ((relative = [enumerator nextObject])) {
        if ([[relative pathExtension] isEqualToString:@"bdl"]) {
            [paths addObject:[SCRIPTS_PATH stringByAppendingPathComponent:relative]];
            [enumerator skipDescendants];
        }
    }
    return [paths sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

- (NSString *)iconNameForCellTitle:(NSString *)title {
    if ([title containsString:@"网页"] || [title containsString:@"控制台"]) return @"globe";
    if ([title containsString:@"触摸"]) return @"hand.tap";
    if ([title containsString:@"双击"]) return @"bolt.badge.clock";
    if ([title containsString:@"音量"]) return @"speaker.wave.2";
    if ([title containsString:@"默认触发"]) return @"play.square.stack";
    if ([title containsString:@"切换应用"]) return @"arrow.triangle.2.circlepath";
    if ([title containsString:@"示例"]) return @"folder";
    if ([title containsString:@"注册表"]) return @"list.bullet.rectangle";
    if ([title containsString:@"云更新"]) return @"icloud";
    if ([title containsString:@"云端脚本"]) return @"icloud.and.arrow.down";
    if ([title containsString:@"底座"]) return @"arrow.down.app";
    if ([title containsString:@"远程 6000"]) return @"lock.shield";
    if ([title containsString:@"Respring"]) return @"arrow.clockwise.circle";
    if ([title containsString:@"电池"]) return @"battery.100";
    if ([title containsString:@"设备健康"]) return @"waveform.path.ecg";
    if ([title containsString:@"深色"]) return @"moon";
    if ([title containsString:@"IOS-SFP"] || [title containsString:@"关于"]) return @"info.circle";
    return @"gearshape";
}

- (NSArray<NSDictionary *> *)remoteManagementCells {
    BOOL enabled = ZXRemoteDashboardIsEnabled();
    NSMutableArray *cells = [NSMutableArray arrayWithObject:@{
        @"type": @(SETTING_CELL_SWITCH),
        @"title": NSLocalizedString(@"webServer", nil),
        @"switch_click_handler": NSStringFromSelector(@selector(handleWebServerWithSwitchCellInstance:)),
        @"switch_init_status": @(enabled)
    }];
    if (enabled) {
        [cells addObject:@{
            @"type": @(SETTING_CELL_ENTRY),
            @"title": @"控制台地址",
            @"secondary_title": @"点击查看并复制",
            @"row_click_handler": NSStringFromSelector(@selector(handleDashboardURLTap:))
        }];
    }
    return cells;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // Do any additional setup after loading the view.
    self.title = @"设置";
    
    sections = @[NSLocalizedString(@"remoteManagement", nil), NSLocalizedString(@"control", nil), @"自动化", NSLocalizedString(@"script", nil), @"外观", @"关于"];
    configManager = [[ConfigManager alloc] initWithPath:SPRINGBOARD_CONFIG_PATH];
    BOOL doubleClickPopup = YES;
    if ([configManager getValueFromKey:@"double_click_volume_show_popup"])
    {
        doubleClickPopup = [[configManager getValueFromKey:@"double_click_volume_show_popup"] boolValue];
    }
    
    BOOL switchAppBeforeRunScript = YES;
    if ([configManager getValueFromKey:@"switch_app_before_run_script"])
    {
        switchAppBeforeRunScript = [[configManager getValueFromKey:@"switch_app_before_run_script"] boolValue];
    }

    BOOL showFinishedPopup = YES;
    if ([configManager getValueFromKey:@"show_script_finished_popup"])
    {
        showFinishedPopup = [[configManager getValueFromKey:@"show_script_finished_popup"] boolValue];
    }

    BOOL darkMode = [self darkModeEnabled];

    // [@{"type": ?, @"title": ?, @"content": ?, ... more depends on the cell type}]
    //
    cellsForEachSection = @[
        [self remoteManagementCells],
        @[
            @{@"type": @(SETTING_CELL_ENTRY), @"title": NSLocalizedString(@"touchIndicator", nil), @"secondary_title": @"", @"row_click_handler": NSStringFromSelector(@selector(handleTouchIndicatorWithEntryCellInstance:))},
            @{@"type": @(SETTING_CELL_SWITCH), @"title": NSLocalizedString(@"doubleClickShowPopup", nil), @"switch_click_handler": NSStringFromSelector(@selector(handlePopupWindowDoubleClick:)), @"switch_init_status": @(doubleClickPopup)}
        ],
        @[
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"音量加键", @"secondary_title": [self triggerSummaryForKey:ZX_TRIGGER_VOLUME_UP], @"trigger_key": ZX_TRIGGER_VOLUME_UP, @"row_click_handler": NSStringFromSelector(@selector(handleTriggerTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"音量减键", @"secondary_title": [self triggerSummaryForKey:ZX_TRIGGER_VOLUME_DOWN], @"trigger_key": ZX_TRIGGER_VOLUME_DOWN, @"row_click_handler": NSStringFromSelector(@selector(handleTriggerTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"主屏幕键", @"secondary_title": [self triggerSummaryForKey:ZX_TRIGGER_HOME], @"trigger_key": ZX_TRIGGER_HOME, @"row_click_handler": NSStringFromSelector(@selector(handleTriggerTap:))}
        ],
        @[
            @{@"type": @(SETTING_CELL_SWITCH), @"title": NSLocalizedString(@"switchAppBeforePlaying", nil), @"switch_click_handler": NSStringFromSelector(@selector(handleSwitchAppBeforePlaying:)), @"switch_init_status": @(switchAppBeforeRunScript)},
            @{@"type": @(SETTING_CELL_SWITCH), @"title": @"脚本结束时弹窗", @"switch_click_handler": NSStringFromSelector(@selector(handleScriptFinishedPopupToggle:)), @"switch_init_status": @(showFinishedPopup)},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"示例脚本", @"secondary_title": EXAMPLE_SCRIPTS_PATH, @"row_click_handler": NSStringFromSelector(@selector(handleExamplesTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"脚本注册表", @"secondary_title": SCRIPT_REGISTRY_PATH, @"row_click_handler": NSStringFromSelector(@selector(handleRegistryTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"云更新配置", @"secondary_title": [self cloudServerSummary], @"row_click_handler": NSStringFromSelector(@selector(handleCloudConfigTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"云端脚本导入", @"secondary_title": @"从服务器拉取并安装受保护脚本", @"row_click_handler": NSStringFromSelector(@selector(handleCloudCatalogTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"检查底座更新", @"secondary_title": @"检查当前越狱方案的新版 .deb", @"row_click_handler": NSStringFromSelector(@selector(handleCloudPlatformTap:))},
            @{@"type": @(SETTING_CELL_SWITCH), @"title": @"Respring 后自动恢复常驻脚本", @"switch_click_handler": NSStringFromSelector(@selector(handleAutoResumeDaemonToggle:)), @"switch_init_status": @([[configManager getValueFromKey:@"auto_resume_daemon"] boolValue])},
            @{@"type": @(SETTING_CELL_SWITCH), @"title": @"允许远程 6000 端口", @"switch_click_handler": NSStringFromSelector(@selector(handleRemoteSocketToggle:)), @"switch_init_status": @([[configManager getValueFromKey:@"allow_remote_socket"] boolValue])},
            @{@"type": @(SETTING_CELL_SWITCH), @"title": @"电池防鼓包保护（50%–80%）", @"switch_click_handler": NSStringFromSelector(@selector(handleBatteryGuardToggle:)), @"switch_init_status": @(ZXBatteryGuardEnabled())},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"设备健康状态", @"secondary_title": @"查看电池温度、充电限制、内存与告警", @"row_click_handler": NSStringFromSelector(@selector(handleDeviceHealthTap:))}
        ],
        @[
            @{@"type": @(SETTING_CELL_SWITCH), @"title": @"深色模式", @"switch_click_handler": NSStringFromSelector(@selector(handleDarkModeToggle:)), @"switch_init_status": @(darkMode)}
        ],
        @[
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"关于 IOS-SFP", @"secondary_title": @"版本信息与开源致谢", @"row_click_handler": NSStringFromSelector(@selector(handleCreditsTap:))}
        ]
    ];
     
    UINib *SwitchCellNib = [UINib nibWithNibName:@"TableViewCellWithSwitch" bundle:nil];
    [_tableView registerNib:SwitchCellNib forCellReuseIdentifier:@"SwitchCell"];

    UINib *entryCellNib = [UINib nibWithNibName:@"TableViewCellWithEntry" bundle:nil];
    [_tableView registerNib:entryCellNib forCellReuseIdentifier:@"EntryCell"];
    
    _tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    _tableView.tableFooterView = [[UIView alloc] init];
    _tableView.rowHeight = 54;
    _tableView.separatorInset = UIEdgeInsetsMake(0, 52, 0, 0);
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (configManager) {
        [self reloadSettingsModel];
    }
}

- (void)reloadSettingsModel {
    configManager = [[ConfigManager alloc] initWithPath:SPRINGBOARD_CONFIG_PATH];
    BOOL doubleClickPopup = YES;
    if ([configManager getValueFromKey:@"double_click_volume_show_popup"])
        doubleClickPopup = [[configManager getValueFromKey:@"double_click_volume_show_popup"] boolValue];
    BOOL switchAppBeforeRunScript = YES;
    if ([configManager getValueFromKey:@"switch_app_before_run_script"])
        switchAppBeforeRunScript = [[configManager getValueFromKey:@"switch_app_before_run_script"] boolValue];
    BOOL showFinishedPopup = YES;
    if ([configManager getValueFromKey:@"show_script_finished_popup"])
    {
        showFinishedPopup = [[configManager getValueFromKey:@"show_script_finished_popup"] boolValue];
    }

    BOOL darkMode = [self darkModeEnabled];

    sections = @[NSLocalizedString(@"remoteManagement", nil), NSLocalizedString(@"control", nil), @"自动化", NSLocalizedString(@"script", nil), @"外观", @"关于"];
    cellsForEachSection = @[
        [self remoteManagementCells],
        @[
            @{@"type": @(SETTING_CELL_ENTRY), @"title": NSLocalizedString(@"touchIndicator", nil), @"secondary_title": @"", @"row_click_handler": NSStringFromSelector(@selector(handleTouchIndicatorWithEntryCellInstance:))},
            @{@"type": @(SETTING_CELL_SWITCH), @"title": NSLocalizedString(@"doubleClickShowPopup", nil), @"switch_click_handler": NSStringFromSelector(@selector(handlePopupWindowDoubleClick:)), @"switch_init_status": @(doubleClickPopup)}
        ],
        @[
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"音量加键", @"secondary_title": [self triggerSummaryForKey:ZX_TRIGGER_VOLUME_UP], @"trigger_key": ZX_TRIGGER_VOLUME_UP, @"row_click_handler": NSStringFromSelector(@selector(handleTriggerTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"音量减键", @"secondary_title": [self triggerSummaryForKey:ZX_TRIGGER_VOLUME_DOWN], @"trigger_key": ZX_TRIGGER_VOLUME_DOWN, @"row_click_handler": NSStringFromSelector(@selector(handleTriggerTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"主屏幕键", @"secondary_title": [self triggerSummaryForKey:ZX_TRIGGER_HOME], @"trigger_key": ZX_TRIGGER_HOME, @"row_click_handler": NSStringFromSelector(@selector(handleTriggerTap:))}
        ],
        @[
            @{@"type": @(SETTING_CELL_SWITCH), @"title": NSLocalizedString(@"switchAppBeforePlaying", nil), @"switch_click_handler": NSStringFromSelector(@selector(handleSwitchAppBeforePlaying:)), @"switch_init_status": @(switchAppBeforeRunScript)},
            @{@"type": @(SETTING_CELL_SWITCH), @"title": @"脚本结束时弹窗", @"switch_click_handler": NSStringFromSelector(@selector(handleScriptFinishedPopupToggle:)), @"switch_init_status": @(showFinishedPopup)},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"示例脚本", @"secondary_title": EXAMPLE_SCRIPTS_PATH, @"row_click_handler": NSStringFromSelector(@selector(handleExamplesTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"脚本注册表", @"secondary_title": SCRIPT_REGISTRY_PATH, @"row_click_handler": NSStringFromSelector(@selector(handleRegistryTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"云更新配置", @"secondary_title": [self cloudServerSummary], @"row_click_handler": NSStringFromSelector(@selector(handleCloudConfigTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"云端脚本导入", @"secondary_title": @"从服务器拉取并安装受保护脚本", @"row_click_handler": NSStringFromSelector(@selector(handleCloudCatalogTap:))},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"检查底座更新", @"secondary_title": @"检查当前越狱方案的新版 .deb", @"row_click_handler": NSStringFromSelector(@selector(handleCloudPlatformTap:))},
            @{@"type": @(SETTING_CELL_SWITCH), @"title": @"Respring 后自动恢复常驻脚本", @"switch_click_handler": NSStringFromSelector(@selector(handleAutoResumeDaemonToggle:)), @"switch_init_status": @([[configManager getValueFromKey:@"auto_resume_daemon"] boolValue])},
            @{@"type": @(SETTING_CELL_SWITCH), @"title": @"允许远程 6000 端口", @"switch_click_handler": NSStringFromSelector(@selector(handleRemoteSocketToggle:)), @"switch_init_status": @([[configManager getValueFromKey:@"allow_remote_socket"] boolValue])},
            @{@"type": @(SETTING_CELL_SWITCH), @"title": @"电池防鼓包保护（50%–80%）", @"switch_click_handler": NSStringFromSelector(@selector(handleBatteryGuardToggle:)), @"switch_init_status": @(ZXBatteryGuardEnabled())},
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"设备健康状态", @"secondary_title": @"查看电池温度、充电限制、内存与告警", @"row_click_handler": NSStringFromSelector(@selector(handleDeviceHealthTap:))}
        ],
        @[
            @{@"type": @(SETTING_CELL_SWITCH), @"title": @"深色模式", @"switch_click_handler": NSStringFromSelector(@selector(handleDarkModeToggle:)), @"switch_init_status": @(darkMode)}
        ],
        @[
            @{@"type": @(SETTING_CELL_ENTRY), @"title": @"关于 IOS-SFP", @"secondary_title": @"版本信息与开源致谢", @"row_click_handler": NSStringFromSelector(@selector(handleCreditsTap:))}
        ]
    ];
    [_tableView reloadData];
}

- (NSString *)cloudServerSummary {
    NSDictionary *cfg = ZXCloudConfigLoad();
    NSString *url = [cfg[@"server_url"] isKindOfClass:[NSString class]] ? cfg[@"server_url"] : @"";
    NSString *acc = [cfg[@"account"] isKindOfClass:[NSString class]] ? cfg[@"account"] : @"";
    if (url.length == 0) return @"未配置";
    return acc.length ? [NSString stringWithFormat:@"%@ (%@)", url, acc] : url;
}

- (void)handleRemoteSocketToggle:(UISwitch *)s {
    [configManager updateKey:@"allow_remote_socket" forValue:@([s isOn])];
    [configManager save];
}

- (void)handleAutoResumeDaemonToggle:(UISwitch *)s {
    [configManager updateKey:@"auto_resume_daemon" forValue:@([s isOn])];
    [configManager save];
}

- (void)handleBatteryGuardToggle:(UISwitch *)s {
    BOOL enabled = [s isOn];
    s.enabled = NO;
    NSDictionary *req = @{
        @"action": @"configure_device_health",
        @"chargeLimit": @{@"enabled": @(enabled), @"low": @50, @"high": @80},
        @"chargeMode": @"auto",
        @"thermal": @{@"enabled": @(enabled), @"pauseChargingC": @40, @"throttleC": @43, @"dimC": @45, @"resumeC": @37},
    };
    ZXDeviceControlPerform(req, ^(NSDictionary *res) {
        s.enabled = YES;
        if (![res[@"ok"] boolValue]) {
            [s setOn:!enabled animated:YES];
            NSString *err = [res[@"error"] isKindOfClass:[NSString class]] ? res[@"error"] : @"无法更新电池防鼓包策略";
            [Util showAlertBoxWithOneOption:self title:@"电池防鼓包保护" message:err buttonString:@"确定"];
            return;
        }
        NSString *msg = enabled
            ? @"已开启电池防鼓包与温控保护：\n• 电量充至 80% 暂停充电，降至 50% 恢复充电\n• 电池 ≥40°C 暂停充电，≥43°C 轻度限频，≥45°C 自动息屏\n• 守护停止、用户空间重启或卸载时自动解除充电限制"
            : @"已关闭电池防鼓包与温控保护，并恢复正常充电。";
        [Util showAlertBoxWithOneOption:self title:@"电池防鼓包保护" message:msg buttonString:@"确定"];
    });
}

- (void)handleDeviceHealthTap:(TableViewCellWithEntry *)cell {
    ZXDeviceControlPerform(@{@"action": @"get_device_health", @"subaction": @"status"}, ^(NSDictionary *res) {
        if (![res[@"ok"] boolValue]) {
            NSString *err = [res[@"error"] isKindOfClass:[NSString class]] ? res[@"error"] : @"无法获取设备健康状态";
            [Util showAlertBoxWithOneOption:self title:@"设备健康状态" message:err buttonString:@"确定"];
            return;
        }
        NSDictionary *bat = [res[@"battery"] isKindOfClass:[NSDictionary class]] ? res[@"battery"] : @{};
        NSDictionary *pol = [res[@"policy"] isKindOfClass:[NSDictionary class]] ? res[@"policy"] : @{};
        NSDictionary *mem = [res[@"memory"] isKindOfClass:[NSDictionary class]] ? res[@"memory"] : @{};
        NSDictionary *sto = [res[@"storage"] isKindOfClass:[NSDictionary class]] ? res[@"storage"] : @{};
        NSDictionary *thm = [res[@"thermal"] isKindOfClass:[NSDictionary class]] ? res[@"thermal"] : @{};
        NSArray *alerts = [res[@"alerts"] isKindOfClass:[NSArray class]] ? res[@"alerts"] : @[];
        BOOL inhibited = [bat[@"chargeInhibited"] boolValue];
        NSString *reason = [pol[@"chargeInhibitReason"] isKindOfClass:[NSString class]] ? pol[@"chargeInhibitReason"] : @"无";
        NSString *msg = [NSString stringWithFormat:
            @"电量：%@%%（健康度 %@%%，循环 %@ 次）\n"
            @"电池温度：%.2f°C｜热状态：%@\n"
            @"充电状态：%@｜SMC 限充：%@（原因：%@）\n"
            @"内存压力：%@｜可用：%@ MB / %@ MB\n"
            @"存储可用：%@ MB / %@ MB\n"
            @"近期告警：%lu 条",
            bat[@"percent"] ?: @"--",
            bat[@"healthPercent"] ?: @"--",
            bat[@"cycleCount"] ?: @"--",
            [bat[@"temperatureC"] doubleValue],
            thm[@"state"] ?: @"unknown",
            [bat[@"isCharging"] boolValue] ? @"充电中" : @"未充电",
            inhibited ? @"已限充" : @"允许充电",
            reason,
            mem[@"pressure"] ?: @"normal",
            mem[@"freeMB"] ?: @"--",
            mem[@"totalMB"] ?: @"--",
            sto[@"freeMB"] ?: @"--",
            sto[@"totalMB"] ?: @"--",
            (unsigned long)alerts.count];
        [Util showAlertBoxWithOneOption:self title:@"设备健康状态" message:msg buttonString:@"确定"];
    });
}

- (void)promptAutoTrustServerCertificateResetPubKey:(BOOL)resetPubKey fallbackMessage:(NSString *)fallbackMsg {
    ZXCloudSyncPerform(@{@"action": @"probe_cert"}, ^(NSDictionary *probe) {
        if (![probe[@"ok"] boolValue] || [probe[@"system_trusted"] boolValue]) {
            [Util showAlertBoxWithOneOption:self title:@"云更新配置" message:fallbackMsg buttonString:@"确定"];
            return;
        }
        NSString *sha = [probe[@"sha256"] isKindOfClass:[NSString class]] ? probe[@"sha256"] : @"";
        NSString *subject = [probe[@"subject"] isKindOfClass:[NSString class]] ? probe[@"subject"] : @"";
        NSInteger chainCount = [probe[@"chain_count"] integerValue];
        BOOL anchorValid = [probe[@"anchor_valid"] boolValue];
        if (!anchorValid) {
            NSString *detail = [probe[@"anchor_error"] isKindOfClass:[NSString class]] ? probe[@"anchor_error"] : @"";
            NSString *errMsg = [NSString stringWithFormat:@"检测到自签证书（%@），但与当前 IP/域名不匹配或已失效：\n%@",
                                subject, detail.length ? detail : @"请检查 IP SAN 与有效期（<=397 天）"];
            [Util showAlertBoxWithOneOption:self title:@"证书不兼容" message:errMsg buttonString:@"确定"];
            return;
        }
        NSString *fpPretty = sha.length == 64
            ? [NSString stringWithFormat:@"%@\n%@", [sha substringToIndex:32], [sha substringFromIndex:32]]
            : sha;
        NSString *askMsg = [NSString stringWithFormat:@"检测到服务器使用私有/自签 HTTPS 证书：\n证书主题：%@\n证书链长度：%ld\nSHA-256 指纹：\n%@\n\n信任后将自动保存到本机并永久锁定，无需手动传文件。",
                            subject.length ? subject : @"(未知)", (long)chainCount, fpPretty];
        UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"信任自签服务器证书？"
            message:askMsg preferredStyle:UIAlertControllerStyleAlert];
        [confirm addAction:[UIAlertAction actionWithTitle:@"信任并锁定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            ZXCloudSyncPerform(@{
                @"action": @"trust_cert",
                @"expected_sha256": sha,
                @"reset_pubkey": @(resetPubKey),
            }, ^(NSDictionary *tr) {
                [self reloadSettingsModel];
                if (![tr[@"ok"] boolValue]) {
                    [Util showAlertBoxWithOneOption:self title:@"锁定证书失败" message:tr[@"error"] ?: @"未知错误" buttonString:@"确定"];
                    return;
                }
                NSString *pubFp = [tr[@"fingerprint"] isKindOfClass:[NSString class]] ? tr[@"fingerprint"] : @"";
                NSString *shortPub = pubFp.length >= 16 ? [pubFp substringToIndex:16] : pubFp;
                NSString *shortCA = sha.length >= 16 ? [sha substringToIndex:16] : sha;
                NSString *doneMsg = [tr[@"pubkey_bound"] boolValue]
                    ? [NSString stringWithFormat:@"已自动下载并锁定服务器 CA 证书（%@…），同时锁定发布公钥（%@…）。", shortCA, shortPub]
                    : [NSString stringWithFormat:@"服务器 CA 证书已锁定（%@…），但绑定发布公钥未完成：%@", shortCA, tr[@"pubkey_error"] ?: @""];
                [Util showAlertBoxWithOneOption:self title:@"信任完成" message:doneMsg buttonString:@"确定"];
            });
        }]];
        [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:confirm animated:YES completion:nil];
    });
}

- (void)handleCloudConfigTap:(TableViewCellWithEntry *)cell {
    NSDictionary *cfg = ZXCloudConfigLoad();
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"云更新配置"
        message:@"填写 servers_v2 的 HTTPS 地址、账号密码、通道（默认 stable）。自签证书可留空自动拉取并锁定。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"https://your-server-host";
        tf.text = [cfg[@"server_url"] isKindOfClass:[NSString class]] ? cfg[@"server_url"] : @"";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"账号";
        tf.text = [cfg[@"account"] isKindOfClass:[NSString class]] ? cfg[@"account"] : @"";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"密码";
        tf.text = [cfg[@"password"] isKindOfClass:[NSString class]] ? cfg[@"password"] : @"";
        tf.secureTextEntry = YES;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"通道 (默认 stable)";
        tf.text = [cfg[@"channel"] isKindOfClass:[NSString class]] ? cfg[@"channel"] : @"stable";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"CA 路径（留空则首次自动拉取并锁定）";
        tf.text = [cfg[@"ca_cert_path"] isKindOfClass:[NSString class]] ? cfg[@"ca_cert_path"] : @"";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSMutableDictionary *updated = [cfg mutableCopy] ?: [NSMutableDictionary dictionary];
        NSString *serverUrl = [alert.textFields[0].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        NSString *caPath = [alert.textFields[4].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        updated[@"server_url"] = serverUrl;
        updated[@"account"] = [alert.textFields[1].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";
        updated[@"password"] = alert.textFields[2].text ?: @"";
        NSString *ch = [alert.textFields[3].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        updated[@"channel"] = ch.length ? ch : @"stable";
        updated[@"ca_cert_path"] = caPath;
        if (updated[@"auto_update_on_run"] == nil) updated[@"auto_update_on_run"] = @YES;
        BOOL ok = ZXCloudConfigSave(updated);
        [self reloadSettingsModel];
        if (!ok) {
            [Util showAlertBoxWithOneOption:self title:@"保存失败" message:@"无法写入 cloud_update.plist。" buttonString:@"确定"];
            return;
        }
        ZXCloudSyncPerform(@{@"action": @"bind_pubkey"}, ^(NSDictionary *res) {
            if ([res[@"ok"] boolValue]) {
                NSString *fp = [res[@"fingerprint"] isKindOfClass:[NSString class]] ? res[@"fingerprint"] : @"";
                NSString *shortFp = fp.length >= 16 ? [fp substringToIndex:16] : fp;
                NSString *msg = [NSString stringWithFormat:@"配置已保存（0600），发布公钥已锁定。\n指纹：%@…", shortFp];
                [Util showAlertBoxWithOneOption:self title:@"云更新配置" message:msg buttonString:@"确定"];
                return;
            }
            NSString *fallbackMsg = [NSString stringWithFormat:@"配置已保存，但自动绑定公钥未完成：%@\n（可在联网后重试或确认服务端已配 SFP2_RELEASE_PUBKEY）", res[@"error"] ?: @""];
            if (caPath.length == 0 && [serverUrl hasPrefix:@"https://"]) {
                [self promptAutoTrustServerCertificateResetPubKey:NO fallbackMessage:fallbackMsg];
            } else {
                [Util showAlertBoxWithOneOption:self title:@"云更新配置" message:fallbackMsg buttonString:@"确定"];
            }
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"重置公钥与信任证书" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        ZXCloudSyncPerform(@{@"action": @"reset_pubkey", @"reset_ca": @YES}, ^(NSDictionary *res) {
            [self reloadSettingsModel];
            if ([res[@"ok"] boolValue]) {
                NSString *fp = [res[@"fingerprint"] isKindOfClass:[NSString class]] ? res[@"fingerprint"] : @"";
                NSString *shortFp = fp.length >= 16 ? [fp substringToIndex:16] : fp;
                NSString *msg = [NSString stringWithFormat:@"已重新绑定发布公钥。\n新指纹：%@…", shortFp];
                [Util showAlertBoxWithOneOption:self title:@"发布公钥" message:msg buttonString:@"确定"];
                return;
            }
            NSString *curUrl = [ZXCloudConfigLoad()[@"server_url"] isKindOfClass:[NSString class]] ? ZXCloudConfigLoad()[@"server_url"] : @"";
            NSString *errMsg = res[@"error"] ?: @"重置公钥失败";
            if ([curUrl hasPrefix:@"https://"]) {
                [self promptAutoTrustServerCertificateResetPubKey:YES fallbackMessage:errMsg];
            } else {
                [Util showAlertBoxWithOneOption:self title:@"发布公钥" message:errMsg buttonString:@"确定"];
            }
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)handleCloudCatalogTap:(TableViewCellWithEntry *)cell {
    NSDictionary *cfg = ZXCloudConfigLoad();
    NSString *ch = [cfg[@"channel"] isKindOfClass:[NSString class]] && [cfg[@"channel"] length] ? cfg[@"channel"] : @"stable";
    ZXCloudSyncPerform(@{@"action": @"list", @"channel": ch}, ^(NSDictionary *result) {
        if (![result[@"ok"] boolValue]) {
            [Util showAlertBoxWithOneOption:self title:@"获取云脚本失败" message:result[@"error"] ?: @"请先检查云更新配置" buttonString:@"确定"];
            return;
        }
        NSArray *scripts = [result[@"scripts"] isKindOfClass:[NSArray class]] ? result[@"scripts"] : @[];
        if (scripts.count == 0) {
            [Util showAlertBoxWithOneOption:self title:@"云端脚本" message:@"当前通道暂无已发布脚本。" buttonString:@"确定"];
            return;
        }
        UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择要安装的云脚本"
            message:[NSString stringWithFormat:@"通道：%@", ch]
            preferredStyle:UIAlertControllerStyleActionSheet];
        for (NSDictionary *item in scripts) {
            NSString *sid = [item[@"script_id"] isKindOfClass:[NSString class]] ? item[@"script_id"] : @"";
            NSString *name = [item[@"name"] isKindOfClass:[NSString class]] ? item[@"name"] : sid;
            NSString *ver = [item[@"version"] isKindOfClass:[NSString class]] ? item[@"version"] : @"";
            NSString *title = [NSString stringWithFormat:@"%@ (v%@)", name, ver];
            [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                ZXCloudSyncPerform(@{@"action": @"install", @"script_id": sid, @"name": name, @"channel": ch}, ^(NSDictionary *inst) {
                    if (![inst[@"ok"] boolValue]) {
                        [Util showAlertBoxWithOneOption:self title:@"安装失败" message:inst[@"error"] ?: @"未知错误" buttonString:@"确定"];
                        return;
                    }
                    NSString *msg = [NSString stringWithFormat:@"已安装 %@ v%@", name, inst[@"version"] ?: ver];
                    [Util showAlertBoxWithOneOption:self title:@"安装完成" message:msg buttonString:@"确定"];
                });
            }]];
        }
        [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        if (sheet.popoverPresentationController && cell) {
            sheet.popoverPresentationController.sourceView = cell;
            sheet.popoverPresentationController.sourceRect = cell.bounds;
        }
        [self presentViewController:sheet animated:YES completion:nil];
    });
}

- (void)handleCloudPlatformTap:(TableViewCellWithEntry *)cell {
    ZXCloudSyncPerform(@{@"action": @"check_platform"}, ^(NSDictionary *result) {
        if (![result[@"ok"] boolValue]) {
            [Util showAlertBoxWithOneOption:self title:@"检查底座失败" message:result[@"error"] ?: @"请先检查云更新配置" buttonString:@"确定"];
            return;
        }
        NSDictionary *latest = [result[@"latest"] isKindOfClass:[NSDictionary class]] ? result[@"latest"] : nil;
        if (![result[@"update"] boolValue] || !latest) {
            NSString *msg = [NSString stringWithFormat:@"当前底座 %@（%@）已是最新。", result[@"current_version"] ?: @"", result[@"scheme"] ?: @""];
            [Util showAlertBoxWithOneOption:self title:@"底座更新" message:msg buttonString:@"确定"];
            return;
        }
        NSString *urlStr = [latest[@"download_url"] isKindOfClass:[NSString class]] ? latest[@"download_url"] : @"";
        NSString *msg = [NSString stringWithFormat:@"发现新版 %@（当前 %@）\n%@\n\n下载地址：%@",
                         latest[@"version"] ?: @"", result[@"current_version"] ?: @"", latest[@"changelog"] ?: @"", urlStr];
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"发现新底座" message:msg preferredStyle:UIAlertControllerStyleAlert];
        if (urlStr.length > 0) {
            [alert addAction:[UIAlertAction actionWithTitle:@"复制下载地址" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                UIPasteboard.generalPasteboard.string = urlStr;
            }]];
        }
        [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)handleSwitchAppBeforePlaying:(UISwitch*)s {
    if ([s isOn])
    {
        [configManager updateKey:@"switch_app_before_run_script" forValue:@(true)];
        [configManager save];
    }
    else
    {
        [configManager updateKey:@"switch_app_before_run_script" forValue:@(false)];
        [configManager save];
    }
    
    Socket *socket = [[Socket alloc] init];
    [socket connect:@"127.0.0.1" byPort:6000];
    [socket send:@"902"];
    [socket recv:1024];
    [socket close];
}

- (void)handleScriptFinishedPopupToggle:(UISwitch*)s {
    // Controls the "Script Finished" popup the tweak shows when a script ends.
    // Stored in the SpringBoard config so Play.xm can read it; defaults to on so
    // existing installs keep their current behaviour.
    [configManager updateKey:@"show_script_finished_popup" forValue:@([s isOn])];
    [configManager save];
}

- (void)handlePopupWindowDoubleClick:(UISwitch*)s {
    if ([s isOn])
    {
        [configManager updateKey:@"double_click_volume_show_popup" forValue:@(true)];
        [configManager save];
    }
    else
    {
        [configManager updateKey:@"double_click_volume_show_popup" forValue:@(false)];
        [configManager save];
    }
    Socket *socket = [[Socket alloc] init];
    [socket connect:@"127.0.0.1" byPort:6000];
    [socket send:@"901"];
    [socket recv:1024];
    [socket close];
}

- (void)setVolumeAction:(NSString *)action {
    [configManager updateKey:@"double_click_volume_action" forValue:action];
    [configManager save];
    [self reloadSettingsModel];
}

- (NSString *)triggerKeyFromCell:(TableViewCellWithEntry *)cell {
    if ([cell.title.text isEqualToString:@"音量加键"]) return ZX_TRIGGER_VOLUME_UP;
    if ([cell.title.text isEqualToString:@"主屏幕键"]) return ZX_TRIGGER_HOME;
    return ZX_TRIGGER_VOLUME_DOWN;
}

- (void)setAction:(NSString *)action forTrigger:(NSString *)triggerKey {
    NSMutableDictionary *trigger = [self triggerConfigForKey:triggerKey];
    trigger[@"enabled"] = @(YES);
    trigger[@"action"] = action;
    [self saveTriggerConfig:trigger forKey:triggerKey];
}

- (void)setCount:(NSInteger)count forTrigger:(NSString *)triggerKey {
    NSMutableDictionary *trigger = [self triggerConfigForKey:triggerKey];
    trigger[@"enabled"] = @(YES);
    trigger[@"count"] = @(count);
    [self saveTriggerConfig:trigger forKey:triggerKey];
}

- (void)chooseScriptForTrigger:(NSString *)triggerKey fromCell:(UITableViewCell *)cell {
    NSArray<NSString *> *scripts = [self availableScriptPaths];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"运行脚本"
        message:scripts.count ? @"选择此触发器要运行的脚本。" : @"未找到 .bdl 脚本。"
        preferredStyle:UIAlertControllerStyleActionSheet];

    for (NSString *script in scripts) {
        NSString *title = [[script lastPathComponent] stringByDeletingPathExtension];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            NSMutableDictionary *trigger = [self triggerConfigForKey:triggerKey];
            trigger[@"enabled"] = @(YES);
            trigger[@"action"] = ZX_ACTION_RUN_SCRIPT;
            trigger[@"script"] = script;
            [self saveTriggerConfig:trigger forKey:triggerKey];
        }]];
        if (sheet.actions.count >= 18) break;
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"输入路径…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self handleTriggerScriptTap:(TableViewCellWithEntry *)cell];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    UIPopoverPresentationController *pop = sheet.popoverPresentationController;
    if (pop) {
        pop.sourceView = cell;
        pop.sourceRect = cell.bounds;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)handleTriggerTap:(TableViewCellWithEntry*)cell {
    NSString *triggerKey = [self triggerKeyFromCell:cell];
    NSMutableDictionary *trigger = [self triggerConfigForKey:triggerKey];
    NSString *title = [self triggerTitle:triggerKey];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:title
        message:[NSString stringWithFormat:@"当前：%@", [self triggerSummaryForKey:triggerKey]]
        preferredStyle:UIAlertControllerStyleActionSheet];

    if ([trigger[@"enabled"] boolValue]) {
        [sheet addAction:[UIAlertAction actionWithTitle:@"关闭触发器" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
            NSMutableDictionary *updated = [self triggerConfigForKey:triggerKey];
            updated[@"enabled"] = @(NO);
            [self saveTriggerConfig:updated forKey:triggerKey];
        }]];
    } else {
        [sheet addAction:[UIAlertAction actionWithTitle:@"启用触发器" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            NSMutableDictionary *updated = [self triggerConfigForKey:triggerKey];
            updated[@"enabled"] = @(YES);
            [self saveTriggerConfig:updated forKey:triggerKey];
        }]];
    }

    for (NSInteger count = 1; count <= 5; count++) {
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%ld 次点击", (long)count] style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            [self setCount:count forTrigger:triggerKey];
        }]];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"运行脚本…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self chooseScriptForTrigger:triggerKey fromCell:cell];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"显示或隐藏面板" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self setAction:ZX_ACTION_TOGGLE_PANEL forTrigger:triggerKey];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"停止脚本" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self setAction:ZX_ACTION_STOP_SCRIPT forTrigger:triggerKey];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"开始或停止录制" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self setAction:ZX_ACTION_TOGGLE_RECORDING forTrigger:triggerKey];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"智能切换" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self setAction:ZX_ACTION_SMART_TOGGLE forTrigger:triggerKey];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    UIPopoverPresentationController *pop = sheet.popoverPresentationController;
    if (pop) {
        pop.sourceView = cell;
        pop.sourceRect = cell.bounds;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)handleVolumeActionTap:(TableViewCellWithEntry*)cell {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"触发动作"
        message:@"选择双击音量减键时执行的动作。"
        preferredStyle:UIAlertControllerStyleActionSheet];

    [sheet addAction:[UIAlertAction actionWithTitle:@"智能切换" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self setVolumeAction:ZX_ACTION_SMART_TOGGLE];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"显示或隐藏面板" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self setVolumeAction:ZX_ACTION_TOGGLE_PANEL];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"停止脚本" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self setVolumeAction:ZX_ACTION_STOP_SCRIPT];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"开始或停止录制" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self setVolumeAction:ZX_ACTION_TOGGLE_RECORDING];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"运行默认脚本" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self setVolumeAction:ZX_ACTION_RUN_SCRIPT];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    UIPopoverPresentationController *pop = sheet.popoverPresentationController;
    if (pop) {
        pop.sourceView = cell;
        pop.sourceRect = cell.bounds;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)handleTriggerScriptTap:(TableViewCellWithEntry*)cell {
    NSString *triggerKey = [self triggerKeyFromCell:cell];
    NSMutableDictionary *trigger = [self triggerConfigForKey:triggerKey];
    NSString *current = trigger[@"script"] ?: @"";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"默认触发脚本"
        message:@"输入此触发器运行的 .bdl 脚本路径。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"/var/mobile/Library/IOS-SFP/scripts/example.bdl";
        textField.text = current;
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"清除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSMutableDictionary *updated = [self triggerConfigForKey:triggerKey];
        updated[@"script"] = @"";
        [self saveTriggerConfig:updated forKey:triggerKey];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *path = alert.textFields.firstObject.text ?: @"";
        NSMutableDictionary *updated = [self triggerConfigForKey:triggerKey];
        updated[@"enabled"] = @(YES);
        updated[@"action"] = ZX_ACTION_RUN_SCRIPT;
        updated[@"script"] = path;
        [self saveTriggerConfig:updated forKey:triggerKey];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)handleWebServerWithSwitchCellInstance:(UISwitch*)s {
    if (![s isOn]) {
        ZXRemoteDashboardSetEnabled(NO);
        [self reloadSettingsModel];
        return;
    }

    if (!ZXRemoteDashboardSetEnabled(YES)) {
        [s setOn:NO animated:YES];
        NSString *dashboardError = ZXRemoteDashboardLastError();
        [Util showAlertBoxWithOneOption:self title:@"控制台不可用"
            message:dashboardError.length ? dashboardError : @"本机控制台启动失败。"
            buttonString:@"确定"];
        return;
    }

    [Util showAlertBoxWithOneOption:self title:@"远程控制台"
        message:[NSString stringWithFormat:@"请在同一 Wi-Fi 下打开：\n\n%@\n\n如果无法访问，请在越狱工具中重启 SpringBoard（Respring）。", ZXRemoteDashboardURL()]
        buttonString:@"确定"];
    [self reloadSettingsModel];
}

- (void)handleDashboardURLTap:(TableViewCellWithEntry *)cell {
    NSString *url = ZXRemoteDashboardURL();
    UIPasteboard.generalPasteboard.string = url;
    [Util showAlertBoxWithOneOption:self title:@"控制台地址"
        message:[NSString stringWithFormat:@"%@\n\n已复制到剪贴板。", url]
        buttonString:@"确定"];
}

- (void)handleDarkModeToggle:(UISwitch*)s {
    BOOL dark = [s isOn];
    [configManager updateKey:@"dark_mode" forValue:@(dark)];
    [configManager save];

    [[NSUserDefaults standardUserDefaults] setBool:dark forKey:@"dark_mode"];
    [[NSUserDefaults standardUserDefaults] synchronize];

    // Apply to all app windows immediately (iOS 13+)
    if (@available(iOS 13.0, *)) {
        UIUserInterfaceStyle style = dark ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
        for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                    win.overrideUserInterfaceStyle = style;
                }
            }
        }
    }

    // Notify SpringBoard to apply dark mode to the panel (command 903)
    Socket *socket = [[Socket alloc] init];
    [socket connect:@"127.0.0.1" byPort:6000];
    [socket send:@"903"];
    [socket recv:1024];
    [socket close];
}

- (void)handleCreditsTap:(TableViewCellWithEntry*)cell {
    // 仅在「关于」中保留原项目致谢
    [Util showAlertBoxWithOneOption:self title:@"关于 IOS-SFP"
        message:@"IOS-SFP — iOS 15–18 自动化平台\n\n致谢：底层原型源自开源项目 ZXTouch（Jason Z）及 iOS 15–18 无根移植（Epic0001）。"
        buttonString:@"确定"];
}

- (void)handleExamplesTap:(TableViewCellWithEntry*)cell {
    NSArray *examples = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:EXAMPLE_SCRIPTS_PATH error:nil];
    NSString *message = [NSString stringWithFormat:@"已安装 %lu 个内置示例：\n%@", (unsigned long)examples.count, EXAMPLE_SCRIPTS_PATH];
    [Util showAlertBoxWithOneOption:self title:@"示例脚本" message:message buttonString:@"确定"];
}

- (void)handleRegistryTap:(TableViewCellWithEntry*)cell {
    NSDictionary *registry = [NSDictionary dictionaryWithContentsOfFile:SCRIPT_REGISTRY_PATH];
    NSString *version = registry[@"version"] ?: @"缺失";
    NSString *examplesPath = registry[@"examplesPath"] ?: EXAMPLE_SCRIPTS_PATH;
    NSArray *scripts = registry[@"scripts"] ?: @[];
    NSString *message = [NSString stringWithFormat:@"注册表版本：%@\n脚本：%lu\n示例：%@", version, (unsigned long)scripts.count, examplesPath];
    [Util showAlertBoxWithOneOption:self title:@"脚本注册表" message:message buttonString:@"确定"];
}

- (void)handleTouchIndicatorWithEntryCellInstance:(TableViewCellWithEntry*)cell {
    if ([cell isSelected])
    {
        UIStoryboard *sb = [UIStoryboard storyboardWithName:@"SettingPages" bundle:nil];
        TouchIndicatorConfigurationViewController *touchIndicatorConfigurationViewController = [sb instantiateViewControllerWithIdentifier:@"TouchIndicatorConfigurationPage"];
        [self.navigationController pushViewController:touchIndicatorConfigurationViewController animated:YES];
        //[self.navigationController setTitle:@"Touch Indicator"];
    }

}


//配置每个section(段）有多少row（行） cell
//默认只有一个section
-(NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section{
    return cellsForEachSection[section].count;
}

-(NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    return sections.count;
}

//每行显示什么东西
-(UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath{

    UITableViewCell *result;
    

    NSInteger indexInCurrentSection = indexPath.row;

    
    NSArray* cellList = cellsForEachSection[indexPath.section];

    NSDictionary *cellInfo = cellList[indexInCurrentSection];
    if ([cellInfo[@"type"] intValue] == SETTING_CELL_SWITCH)
    {
        static NSString *cellID = @"SwitchCell";

        TableViewCellWithSwitch *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
        
        //判断队列里面是否有这个cell 没有自己创建，有直接使用
        if (cell == nil) {
            //没有,创建一个
            cell = [[TableViewCellWithSwitch alloc]initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cellID];
        }
        
        cell.title.text = cellInfo[@"title"];
        cell.title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
        cell.iconView.image = ZXSettingsSymbol([self iconNameForCellTitle:cellInfo[@"title"]]);
        cell.iconView.tintColor = [UIColor systemBlueColor];
        cell.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        [cell.switchBtn removeTarget:nil action:NULL forControlEvents:UIControlEventValueChanged];
        [cell.switchBtn addTarget:self action:NSSelectorFromString(cellInfo[@"switch_click_handler"]) forControlEvents:UIControlEventValueChanged];
        [cell.switchBtn setOn:[cellInfo[@"switch_init_status"] boolValue]];
        
        result = cell;
    }
    else if ([cellInfo[@"type"] intValue] == SETTING_CELL_ENTRY)
    {
        static NSString *cellID = @"EntryCell";

        TableViewCellWithEntry *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
        
        //判断队列里面是否有这个cell 没有自己创建，有直接使用
        if (cell == nil) {
            //没有,创建一个
            NSLog(@"create a setting cell switch");
            cell = [[TableViewCellWithEntry alloc]initWithStyle:UITableViewCellStyleDefault reuseIdentifier:cellID];
        }
        
        cell.title.text = cellInfo[@"title"];
        cell.subTitle.text = cellInfo[@"secondary_title"];
        cell.title.font = [UIFont systemFontOfSize:15 weight:UIFontWeightRegular];
        cell.subTitle.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
        cell.subTitle.textColor = [UIColor secondaryLabelColor];
        cell.iconView.image = ZXSettingsSymbol([self iconNameForCellTitle:cellInfo[@"title"]]);
        cell.iconView.tintColor = [UIColor systemBlueColor];
        cell.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.clickHandler = cellInfo[@"row_click_handler"];
        
        result = cell;
    }
    
    
    return result;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath{
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
    UITableViewCell *cell = [_tableView cellForRowAtIndexPath:indexPath];
    if ([cell isKindOfClass:[TableViewCellWithEntry class]])
    {
        TableViewCellWithEntry *entry = (TableViewCellWithEntry*)cell;
        [self performSelector:NSSelectorFromString(entry.clickHandler) withObject:entry];
    }
}

// Override to support editing the table view.
- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {

}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    return NO;
}


- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    UIView *resultView = [[UIView alloc] init];
    //view.backgroundColor = [UIColor greenColor];
    
    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    title.textColor = [UIColor secondaryLabelColor];

    title.text = sections[section];

    
    [resultView addSubview:title];
    
    [[title.leftAnchor constraintEqualToAnchor:resultView.leftAnchor constant:20] setActive:YES];
    [[title.bottomAnchor constraintEqualToAnchor:resultView.bottomAnchor constant:-5] setActive:YES];

    return resultView;
}

- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 38;
}
/*
#pragma mark - Navigation

// In a storyboard-based application, you will often want to do a little preparation before navigation
- (void)prepareForSegue:(UIStoryboardSegue *)segue sender:(id)sender {
    // Get the new view controller using [segue destinationViewController].
    // Pass the selected object to the new view controller.
}
*/

@end
