//
//  Config.h
//  IOS-SFP
//
//  IOS-SFP
//

#ifndef Config_h
#define Config_h

#define SCRIPTS_PATH @"/var/mobile/Library/IOS-SFP/scripts/"
#define EXAMPLE_SCRIPTS_PATH @"/var/mobile/Library/IOS-SFP/scripts/examples/"
#define SCRIPT_REGISTRY_PATH @"/var/mobile/Library/IOS-SFP/config/tweak/script_registry.plist"
#define RUNTIME_OUTPUT_PATH @"/var/mobile/Library/IOS-SFP/coreutils/ScriptRuntime/output"

#define SPRINGBOARD_CONFIG_PATH @"/var/mobile/Library/IOS-SFP/config/tweak/config.plist"

#define SCRIPT_PLAY_CONFIG_PATH @"/var/mobile/Library/IOS-SFP/config/tweak/script_play_settings.plist"

#define TOUCH_INDICATOR_DEFAULT_ALPHA 0.7

// Activator is not used in this rootless build; define path to avoid compile errors
#define ACTIVATOR_CONFIG_PATH @"/var/mobile/Library/IOS-SFP/config/tweak/activator_config.plist"

#endif /* Config_h */
