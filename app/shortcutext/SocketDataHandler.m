//
//  SocketDataHandler.m
//  shortcutext
//
//  IOS-SFP
//

#import "SocketDataHandler.h"

@implementation SocketDataHandler

+ (NSString*)formatSocketData:(int)taskType data:(NSArray*)dataArray {
    return [NSString stringWithFormat:@"%2d%@\r\n", taskType, [dataArray componentsJoinedByString:@";;"]];
}

@end
