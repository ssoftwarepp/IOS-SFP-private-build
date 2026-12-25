//
//  MoveCursorIntentHandler.h
//  shortcutext
//
//  IOS-SFP
//

#import <Foundation/Foundation.h>
#import <Intents/Intents.h>
#import <UIKit/UIKit.h>
#import "Socket.h"
#import "SocketDataHandler.h"
#import "SpringBoardSocketClient.h"
#import "../Task.h"

#import "MoveCursorIntent.h"

NS_ASSUME_NONNULL_BEGIN

@interface MoveCursorIntentHandler : NSObject<SpringBoardSocketClient, MoveCursorIntentHandling>

@end

NS_ASSUME_NONNULL_END
