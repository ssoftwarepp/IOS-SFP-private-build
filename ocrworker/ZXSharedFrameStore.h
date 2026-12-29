#import <Foundation/Foundation.h>
#include <opencv2/core.hpp>
#include <stdint.h>

struct ZXCachedFrame {
    uint64_t frame_id = 0;
    int width = 0;
    int height = 0;
    int orientation = 1;
    bool lazy = false;
    bool raw_is_bgra = false;
    cv::Mat raw_4ch;
    cv::Mat bgr_1x;
    cv::Mat gray_1x;
    cv::Mat gray_half;
};

cv::Mat zxExtractGrayPatch(const ZXCachedFrame &frame, const cv::Rect &rect);
cv::Mat zxExtractBgrPatch(const ZXCachedFrame &frame, const cv::Rect &rect);

// Shared two-slot (cur/prev) mmap frame cache inside iossfp-ocr-worker.
// Enables zero-copy frameId reuse across TemplateMatchCV, PaddleOCR, and ColorAnalyzeCV.
@interface ZXSharedFrameStore : NSObject
- (const ZXCachedFrame *)resolveFrameForRequest:(NSDictionary *)request
                                         pixels:(const uint8_t *)pixels
                                          width:(uint32_t)width
                                         height:(uint32_t)height
                                         isBGRA:(BOOL)isBGRA
                                    defaultLazy:(BOOL)defaultLazy
                                          error:(NSString **)error;
- (const ZXCachedFrame *)frameById:(uint64_t)frameId;
- (const ZXCachedFrame *)currentFrame;
- (const ZXCachedFrame *)previousFrame;
- (void)trimMemory:(BOOL)clearCurrent;
- (NSDictionary *)stats;
@end
