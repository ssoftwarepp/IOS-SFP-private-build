#import <Foundation/Foundation.h>
#import "ZXSharedFrameStore.h"

// No UIKit/Vision dependency: this class only runs inside the disposable worker.
@interface PaddleOCR : NSObject
- (instancetype)initWithResourceDirectory:(NSString *)directory;
- (NSDictionary *)recognize:(NSDictionary *)request;
- (NSDictionary *)recognize:(NSDictionary *)request frame:(const ZXCachedFrame *)frame;
- (void)trimMemory:(BOOL)releaseRuntime;
@end
