//
//  SocketDataHandler.h
//  shortcutext
//
//  IOS-SFP
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface SocketDataHandler : NSObject

+ (NSString*)formatSocketData:(int)taskType data:(NSArray*)dataArray;

@end

NS_ASSUME_NONNULL_END
