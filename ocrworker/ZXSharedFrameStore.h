#import <Foundation/Foundation.h>
#include <opencv2/core.hpp>
#include <stdint.h>

struct ZXCachedFrame {
    uint64_t frame_id = 0;
    int width = 0;        // Logical width (after orientation)
    int height = 0;       // Logical height (after orientation)
    int phys_width = 0;   // Unrotated physical buffer width
    int phys_height = 0;  // Unrotated physical buffer height
    int orientation = 1;  // 1=portrait, 2=upside-down, 3=landscape-left(CCW90), 4=landscape-right(CW90)
    bool lazy = false;
    bool raw_is_bgra = false;
    bool phys_needs_rotate = false;
    cv::Mat phys_raw_4ch;        // Single copy of raw physical buffer (zero full-frame rotate on ingest)
    mutable cv::Mat bgr_1x;      // Materialized lazily only if full-screen scan requests it
    mutable cv::Mat gray_1x;
    mutable cv::Mat gray_half;
};

cv::Rect zxLogicalToPhysicalRect(const ZXCachedFrame &frame, const cv::Rect &logicalRect);
cv::Mat zxExtractGrayPatch(const ZXCachedFrame &frame, const cv::Rect &rect);
cv::Mat zxExtractBgrPatch(const ZXCachedFrame &frame, const cv::Rect &rect);
bool zxReadPixelRGB(const ZXCachedFrame &frame, int x, int y, int &r, int &g, int &b);
void zxEnsureFullGrayHalf(const ZXCachedFrame &frame);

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
