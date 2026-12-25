//
//  PlayScriptIntentHandler.h
//  shortcutext
//
//  IOS-SFP
//

#import <Foundation/Foundation.h>
#import <Intents/Intents.h>
#import "Socket.h"
#import "SocketDataHandler.h"
#import "SpringBoardSocketClient.h"
#import "../Task.h"

#import "PlayScriptIntent.h"

NS_ASSUME_NONNULL_BEGIN

@interface PlayScriptIntentHandler : NSObject<PlayScriptIntentHandling,SpringBoardSocketClient>

@end

NS_ASSUME_NONNULL_END
