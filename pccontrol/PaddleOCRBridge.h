#import <Foundation/Foundation.h>
#include <stdint.h>

@interface ZXPaddleOCRBridge : NSObject
+ (instancetype)sharedBridge;
- (NSDictionary *)recognizePNG:(NSData *)png region:(NSArray<NSNumber *> *)region error:(NSString **)error;
- (NSDictionary *)recognizePNG:(NSData *)png region:(NSArray<NSNumber *> *)region minConfidence:(double)minConfidence error:(NSString **)error;
- (NSDictionary *)matchTemplatesRequest:(NSDictionary *)request
                                   rgba:(const uint8_t *)rgba
                                  width:(uint32_t)width
                                 height:(uint32_t)height
                                  error:(NSString **)error;
@end
