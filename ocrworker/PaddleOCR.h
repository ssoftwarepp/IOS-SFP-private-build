#import <Foundation/Foundation.h>
#import "ZXSharedFrameStore.h"

// No UIKit/Vision dependency: this class only runs inside the disposable worker.
@interface PaddleOCR : NSObject
- (instancetype)initWithResourceDirectory:(NSString *)directory;
- (instancetype)initWithResourceDirectory:(NSString *)directory threads:(int)threads;
- (NSDictionary *)recognize:(NSDictionary *)request;
- (NSDictionary *)recognize:(NSDictionary *)request frame:(const ZXCachedFrame *)frame;
- (void)trimMemory:(BOOL)releaseRuntime;
- (void)trimMemory:(BOOL)releaseRuntime clearOcrCache:(BOOL)clearOcrCache;
- (int)ocrThreads;
- (int)setOcrThreads:(int)threads;
- (NSUInteger)ocrCacheEntries;
- (uint64_t)ocrCacheHits;
@end
