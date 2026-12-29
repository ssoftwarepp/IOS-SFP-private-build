#import <Foundation/Foundation.h>
#import "ZXSharedFrameStore.h"
#include <stdint.h>

// Native OpenCV color/region/edge/ring/points/diff analyzer inside iossfp-ocr-worker.
@interface ZXColorAnalyzeCV : NSObject
- (instancetype)initWithFrameStore:(ZXSharedFrameStore *)frameStore;
- (NSDictionary *)analyzeRequest:(NSDictionary *)request
                          pixels:(const uint8_t *)pixels
                           width:(uint32_t)width
                          height:(uint32_t)height
                          isBGRA:(BOOL)isBGRA;
@end
