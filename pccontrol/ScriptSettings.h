#ifndef SCRIPT_SETTINGS_H
#define SCRIPT_SETTINGS_H

#import <Foundation/Foundation.h>

BOOL zxScriptHasSettings(NSString *bundlePath);
BOOL zxScriptSettingsVisible(void);
BOOL zxReserveScriptSettings(void);
void zxPresentScriptSettings(NSString *bundlePath, BOOL runAfterSave, void (^completion)(BOOL saved));

/// Synchronously present a runtime UI dialog (schema JSON or raw HTML) from Python TASK_SHOW_UI (52)
/// and block until user submits, cancels, or timeout expires.
NSDictionary *zxPresentRuntimeUI(NSDictionary *request);

#endif
