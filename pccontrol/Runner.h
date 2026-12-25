#ifndef RUNNER_H
#define RUNNER_H

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#include <signal.h>

// SpringBoard side of iossfp-runner. See iossfp-runner/main.m.

void zxRunnerRegister(const char *secret, CFWriteStreamRef stream);
void zxRunnerHandleEvent(const char *payload, CFWriteStreamRef stream);
void zxRunnerStreamClosed(CFWriteStreamRef stream);

BOOL zxRunnerWaitAvailable(double seconds);

// Runs `/bin/sh -c command` through the runner and blocks until it exits.
// Returns the exit code, 128 + signal, or -1 if it could not be run.
int zxRunnerRunCommand(const char *command, pid_t *processGroup, volatile sig_atomic_t *cancelRequested);

// Runs a protected .sfb bundle in memory through iossfp-runner.
int zxRunnerRunSFB(NSString *bundlePath,
                   BOOL autoUpdate,
                   pid_t *processGroup,
                   volatile sig_atomic_t *cancelRequested,
                   NSDictionary **outResult);

// Executes a cloud sync command (list / install / update / check_platform) via iossfp-runner.
NSDictionary *zxRunnerCloudSync(NSDictionary *request, double timeoutSeconds);

// Executes a system health / SMC charge control / metrics / safe reboot request via iossfp-runner.
NSDictionary *zxRunnerDeviceHealth(NSDictionary *request, double timeoutSeconds);

// Requests iossfp-runner to terminate any currently running or orphaned script process group.
BOOL zxRunnerKillActive(void);

#endif
