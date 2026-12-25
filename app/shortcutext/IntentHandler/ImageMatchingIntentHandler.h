//
//  ImageMatchingIntentHandler.h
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

#import "ImageMatchingIntent.h"

NS_ASSUME_NONNULL_BEGIN

@interface ImageMatchingIntentHandler : NSObject<ImageMatchingIntentHandling,SpringBoardSocketClient>

@end

NS_ASSUME_NONNULL_END
