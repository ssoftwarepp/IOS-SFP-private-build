#ifndef SFB_CLOUD_UPDATER_H
#define SFB_CLOUD_UPDATER_H

#import <Foundation/Foundation.h>

@class SFBParsedContainer;

extern NSString *const SFBCloudConfigPath;
extern NSString *const SFBCloudErrorDomain;

typedef NS_ENUM(NSInteger, SFBCloudErrorCode) {
    SFBCloudErrorNotConfigured = 1,
    SFBCloudErrorNetwork = 2,
    SFBCloudErrorAuth = 3,
    SFBCloudErrorRevoked = 4,
    SFBCloudErrorSignature = 5,
    SFBCloudErrorIncompatiblePlatform = 6,
    SFBCloudErrorIntegrity = 7,
    SFBCloudErrorIO = 8,
    SFBCloudErrorServer = 9,
};

NSString *SFBCurrentPlatformVersion(void);
NSString *SFBCurrentJailbreakScheme(void);
BOOL SFBVersionMeetsMinimum(NSString *currentVersion, NSString *minVersion);

NSDictionary *SFBLoadCloudConfig(void);
NSString *SFBLoadOrCreateDeviceId(void);

// Runtime TOFU public key (65-byte uncompressed X9.63 ECDSA P-256), read from cloud_update.plist.
NSData *SFBPinnedPublicKey(void);
NSDictionary *SFBBindPublicKey(BOOL forceReset, NSError **error);

// TLS CA certificate TOFU probe & pin (for pure-IP / self-signed HTTPS servers).
NSDictionary *SFBProbeServerCertificate(NSError **error);
NSDictionary *SFBTrustAndPinServerCertificate(NSString *expectedSHA256, BOOL forceResetPubKey, NSError **error);

// Resolves 32-byte master key in RAM (caller must SFBZeroData when done):
// - keyMode 1: tries online /unlock (4s), refreshes device-bound offline cache (.key.enc);
//              clears cache on 401/410; falls back to .key.enc when offline.
// - keyMode 2: derives from offline_passphrase in cloud_update.plist.
NSMutableData *SFBResolveMasterKeyForBundle(NSString *bundlePath,
                                            SFBParsedContainer *parsed,
                                            BOOL allowOfflineFallback,
                                            NSError **error);
void SFBClearOfflineKeyForBundle(NSString *bundlePath);

// Phase 1 (safe while 24/7 script is running): downloads & verifies new version into .staging/
// and writes .update_ready without modifying live files.
BOOL SFBStageUpdateForBundle(NSString *bundlePath,
                             NSTimeInterval timeoutSec,
                             BOOL allowOfflineFallback,
                             NSDictionary **outResult,
                             NSError **error);

// Phase 2 (called when script is stopped or exited with code 75): atomically commits .staging/
// -> live bundle, backs up .prev/ (preserving settings.json), and writes .pending_verify.json.
BOOL SFBCommitStagedUpdate(NSString *bundlePath,
                           NSDictionary **outResult,
                           NSError **error);

// Convenience: stages + immediately commits (for pre-run or manual update when idle).
BOOL SFBCheckAndUpdateBundle(NSString *bundlePath,
                             NSTimeInterval timeoutSec,
                             BOOL allowOfflineFallback,
                             NSDictionary **outResult,
                             NSError **error);

// Tracks startup health after an update; restores .prev/ (including .key.enc) after 2 fast crashes (<10s).
BOOL SFBRecordRunOutcomeAndMaybeRollback(NSString *bundlePath,
                                         NSTimeInterval elapsedSec,
                                         int exitCode,
                                         BOOL canceledByUser,
                                         NSString **outRollbackMessage);

// High-level sync operations invoked via CLOUD_SYNC (TASK_CLOUD_SYNC = 50).
NSDictionary *SFBHandleCloudSyncRequest(NSDictionary *request);

#endif
