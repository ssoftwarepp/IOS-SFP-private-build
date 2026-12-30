#ifndef PLAY_H
#define PLAY_H

#import <Foundation/Foundation.h>

int playScript(UInt8* path, NSError** error);
int playScriptWithSettings(UInt8* path, int repeatTime, float playSpeed, float interval, NSError** error);
int playScriptWithOptions(UInt8* path, int repeatTime, float playSpeed, float interval, BOOL skipSettings, NSError** error);
void playFromRawFile(NSString* filePath, NSString* foregroundApp, NSError **err);
void playFromPythonFile(NSString* filePath, NSString* foregroundApp, NSError **err);
void stopScriptPlaying(NSError **error);
BOOL isScriptPlaying();
void playHasStoppedCallBack();
void initScriptPlayer();
void zxSetActiveDaemonBundle(NSString *bundlePath);
void zxMaybeAutoResumeDaemonScript(void);

#endif
