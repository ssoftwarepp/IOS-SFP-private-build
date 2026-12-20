#ifndef SFB_EXECUTOR_H
#define SFB_EXECUTOR_H

#import <Foundation/Foundation.h>
#include <sys/types.h>

static const int kSFBExitCodeGracefulReload = 75;

typedef int (^SFBSpawnHook)(pid_t *outPid, int (^doSpawn)(pid_t *pid));
typedef void (^SFBReapHook)(pid_t pid, BOOL *outWasCanceled);
typedef void (^SFBStartedHook)(pid_t pid);
typedef BOOL (^SFBConnectionAliveHook)(void);

@interface SFBExecutionResult : NSObject
@property (nonatomic, assign) int exitCode;
@property (nonatomic, assign) BOOL spawnFailed;
@property (nonatomic, assign) int spawnErrno;
@property (nonatomic, assign) BOOL updated;
@property (nonatomic, copy) NSString *updatedVersion;
@property (nonatomic, assign) BOOL rolledBack;
@property (nonatomic, copy) NSString *rollbackMessage;
@property (nonatomic, copy) NSString *errorMessage;
@end

NSString *SFBResolvePythonPath(void);
NSString *SFBResolvePythonModulePath(void);
BOOL SFBIsDaemonModeEnabledForBundle(NSString *bundlePath);
void SFBAppendRuntimeLogLine(NSString *line);

SFBExecutionResult *SFBRunEncryptedBundle(NSString *bundlePath,
                                          BOOL autoUpdate,
                                          SFBSpawnHook spawnHook,
                                          SFBStartedHook startedHook,
                                          SFBReapHook reapHook,
                                          SFBConnectionAliveHook isAliveHook);

#endif
