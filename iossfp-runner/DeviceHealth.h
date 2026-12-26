#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Start the 30-second background device health, charge-limit, and thermal guard timer.
void ZXHealthStart(void);

/// Release SMC charge inhibit (CHTE=0, CHIE=0) and thermal throttling safely on shutdown/uninstall.
void ZXHealthReleasePower(void);

/// Unified dispatcher for SYS_HEALTH structured requests from pccontrol (Task 51).
/// Supported actions:
///   - get_device_health   (subaction: status | history | alerts)
///   - configure_device_health (chargeLimit, chargeMode, thermal, alerts)
///   - get_process_memory  (process?, limit?)
///   - get_system_metrics  (duration_ms?, interval_ms?, process?)
///   - set_panel_power     (on: bool, cycle?: bool)
///   - safe_reboot         (mode: sbreload | userspace)
NSDictionary *ZXHandleSystemHealthRequest(NSDictionary *request);

NS_ASSUME_NONNULL_END
