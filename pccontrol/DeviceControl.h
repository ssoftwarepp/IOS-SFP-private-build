#ifndef ZX_DEVICE_CONTROL_H
#define ZX_DEVICE_CONTROL_H

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Dispatch arbitrary Unicode text directly via IOHID Unicode events (no target-app injection required).
/// Returns YES if dispatched successfully; NO if runtime symbols are unavailable so caller can fall back.
BOOL zxDispatchUnicodeHIDText(NSString *text);

/// Register a physical button release (usage 64/74=Home, 233=VolUp, 234=VolDown) for the
/// blackout emergency wake combo (VolUp-VolDown-VolUp or Home x 3).
void zxRegisterBlackoutSafetyButton(long usage);

/// Exit blackout mode immediately and restore backlight/idle sleep settings.
BOOL zxExitBlackoutMode(void);

/// Briefly power the display panel for synthetic touch/text input during hardware blackout,
/// and schedule rapid power-off after input finishes. No-op when blackout is inactive.
void zxBlackoutBeginInput(void);
void zxBlackoutEndInput(void);

/// SpringBoard private selector fallback for Home button press when HID dispatch fails.
BOOL zxSimulateHomeButtonFallback(void);

/// Unified dispatcher for TASK_DEVICE_CONTROL (51) JSON requests.
NSDictionary *zxHandleDeviceControlRequest(NSDictionary *request);

#ifdef __cplusplus
}
#endif

#endif
