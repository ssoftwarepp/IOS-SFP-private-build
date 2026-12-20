#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stddef.h>

// Runs inside zxtouch-ocr-worker (arm64) using linked libopencv_core + libopencv_imgproc.
// No UIKit/Vision/ONNX dependency.
@interface ZXTemplateMatchCV : NSObject
- (NSDictionary *)matchRequest:(NSDictionary *)request
                          rgba:(const uint8_t *)rgba
                         width:(uint32_t)width
                        height:(uint32_t)height;
- (NSDictionary *)matchRequest:(NSDictionary *)request
                        pixels:(const uint8_t *)pixels
                         width:(uint32_t)width
                        height:(uint32_t)height
                        isBGRA:(BOOL)isBGRA;
@end
