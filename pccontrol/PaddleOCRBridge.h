#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stddef.h>

typedef NS_ENUM(uint32_t, ZXMatchPixelFormat) {
    ZXMatchPixelFormatRGBA = 0,
    ZXMatchPixelFormatBGRA = 1,
};

@interface ZXPaddleOCRBridge : NSObject
+ (instancetype)sharedBridge;
- (void)warmWorkerAsync;
- (NSDictionary *)recognizePNG:(NSData *)png region:(NSArray<NSNumber *> *)region error:(NSString **)error;
- (NSDictionary *)recognizePNG:(NSData *)png region:(NSArray<NSNumber *> *)region minConfidence:(double)minConfidence error:(NSString **)error;
- (NSDictionary *)matchTemplatesRequest:(NSDictionary *)request
                                   rgba:(const uint8_t *)rgba
                                  width:(uint32_t)width
                                 height:(uint32_t)height
                                  error:(NSString **)error;
- (NSDictionary *)matchTemplatesRequest:(NSDictionary *)request
                            captureSlot:(BOOL)needCapture
                           fillFrameBuf:(BOOL (^)(uint8_t *buffer, size_t capacity,
                                                  uint32_t *outWidth, uint32_t *outHeight,
                                                  ZXMatchPixelFormat *outFormat,
                                                  NSString **fillError))fillBlock
                                  error:(NSString **)error;
- (NSDictionary *)sendWorkerFrameRequest:(NSDictionary *)request
                             captureSlot:(BOOL)needCapture
                            fillFrameBuf:(BOOL (^)(uint8_t *buffer, size_t capacity,
                                                   uint32_t *outWidth, uint32_t *outHeight,
                                                   ZXMatchPixelFormat *outFormat,
                                                   NSString **fillError))fillBlock
                                 timeout:(double)timeout
                                   error:(NSString **)error;
- (NSDictionary *)sendWorkerJSON:(NSDictionary *)payload
                         timeout:(double)timeout
                           error:(NSString **)error;
@end
