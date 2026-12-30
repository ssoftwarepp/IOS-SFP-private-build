#import "ZXSharedFrameStore.h"
#include <opencv2/imgproc.hpp>
#include <utility>

namespace {

static inline int zxRotateCodeForOrientation(int orientation) {
    if (orientation == 4) return cv::ROTATE_90_CLOCKWISE;
    if (orientation == 3) return cv::ROTATE_90_COUNTERCLOCKWISE;
    return cv::ROTATE_180;
}

static inline cv::Mat zxRotateMatIfNeeded(const cv::Mat &src, const ZXCachedFrame &frame) {
    if (!frame.phys_needs_rotate || frame.orientation == 1) {
        return src;
    }
    cv::Mat out;
    cv::rotate(src, out, zxRotateCodeForOrientation(frame.orientation));
    return out;
}

} // namespace

cv::Rect zxLogicalToPhysicalRect(const ZXCachedFrame &frame, const cv::Rect &r) {
    if (!frame.phys_needs_rotate || frame.orientation == 1) {
        return r;
    }
    if (frame.orientation == 3) {
        // Logical dst(y, x) = phys(x, physW - 1 - y)  [ROTATE_90_COUNTERCLOCKWISE]
        return cv::Rect(frame.phys_width - (r.y + r.height), r.x, r.height, r.width);
    }
    if (frame.orientation == 4) {
        // Logical dst(y, x) = phys(physH - 1 - x, y)  [ROTATE_90_CLOCKWISE]
        return cv::Rect(r.y, frame.phys_height - (r.x + r.width), r.height, r.width);
    }
    // orientation == 2 [ROTATE_180]: dst(y, x) = phys(physH - 1 - y, physW - 1 - x)
    return cv::Rect(frame.phys_width - (r.x + r.width),
                    frame.phys_height - (r.y + r.height),
                    r.width,
                    r.height);
}

bool zxReadPixelRGB(const ZXCachedFrame &frame, int x, int y, int &r, int &g, int &b) {
    if (x < 0 || y < 0 || x >= frame.width || y >= frame.height) return false;
    if (!frame.bgr_1x.empty()) {
        const cv::Vec3b &p = frame.bgr_1x.at<cv::Vec3b>(y, x);
        b = p[0]; g = p[1]; r = p[2];
        return true;
    }
    if (frame.phys_raw_4ch.empty()) return false;
    int px = x, py = y;
    if (frame.phys_needs_rotate) {
        if (frame.orientation == 3) {
            px = frame.phys_width - 1 - y;
            py = x;
        } else if (frame.orientation == 4) {
            px = y;
            py = frame.phys_height - 1 - x;
        } else if (frame.orientation == 2) {
            px = frame.phys_width - 1 - x;
            py = frame.phys_height - 1 - y;
        }
    }
    if (px < 0 || py < 0 || px >= frame.phys_width || py >= frame.phys_height) return false;
    const cv::Vec4b &p = frame.phys_raw_4ch.at<cv::Vec4b>(py, px);
    if (frame.raw_is_bgra) {
        b = p[0]; g = p[1]; r = p[2];
    } else {
        r = p[0]; g = p[1]; b = p[2];
    }
    return true;
}

cv::Mat zxExtractGrayPatch(const ZXCachedFrame &frame, const cv::Rect &rect) {
    if (rect.width <= 0 || rect.height <= 0 ||
        rect.x < 0 || rect.y < 0 ||
        rect.x + rect.width > frame.width || rect.y + rect.height > frame.height) {
        return cv::Mat();
    }
    if (!frame.gray_1x.empty()) {
        return frame.gray_1x(rect);
    }
    if (!frame.bgr_1x.empty()) {
        cv::Mat patch;
        cv::cvtColor(frame.bgr_1x(rect), patch, cv::COLOR_BGR2GRAY);
        return patch;
    }
    if (!frame.phys_raw_4ch.empty()) {
        cv::Rect physRect = zxLogicalToPhysicalRect(frame, rect);
        if (physRect.x < 0 || physRect.y < 0 ||
            physRect.x + physRect.width > frame.phys_raw_4ch.cols ||
            physRect.y + physRect.height > frame.phys_raw_4ch.rows) {
            return cv::Mat();
        }
        cv::Mat grayPhys;
        cv::cvtColor(frame.phys_raw_4ch(physRect), grayPhys,
                     frame.raw_is_bgra ? cv::COLOR_BGRA2GRAY : cv::COLOR_RGBA2GRAY);
        return zxRotateMatIfNeeded(grayPhys, frame);
    }
    return cv::Mat();
}

cv::Mat zxExtractBgrPatch(const ZXCachedFrame &frame, const cv::Rect &rect) {
    if (rect.width <= 0 || rect.height <= 0 ||
        rect.x < 0 || rect.y < 0 ||
        rect.x + rect.width > frame.width || rect.y + rect.height > frame.height) {
        return cv::Mat();
    }
    if (!frame.bgr_1x.empty()) {
        return frame.bgr_1x(rect);
    }
    if (!frame.phys_raw_4ch.empty()) {
        cv::Rect physRect = zxLogicalToPhysicalRect(frame, rect);
        if (physRect.x < 0 || physRect.y < 0 ||
            physRect.x + physRect.width > frame.phys_raw_4ch.cols ||
            physRect.y + physRect.height > frame.phys_raw_4ch.rows) {
            return cv::Mat();
        }
        cv::Mat bgrPhys;
        cv::cvtColor(frame.phys_raw_4ch(physRect), bgrPhys,
                     frame.raw_is_bgra ? cv::COLOR_BGRA2BGR : cv::COLOR_RGBA2BGR);
        return zxRotateMatIfNeeded(bgrPhys, frame);
    }
    return cv::Mat();
}

void zxEnsureFullGrayHalf(const ZXCachedFrame &frame) {
    if (!frame.gray_half.empty() || frame.phys_raw_4ch.empty()) return;
    if (frame.gray_1x.empty()) {
        cv::Mat grayPhys;
        cv::cvtColor(frame.phys_raw_4ch, grayPhys,
                     frame.raw_is_bgra ? cv::COLOR_BGRA2GRAY : cv::COLOR_RGBA2GRAY);
        frame.gray_1x = zxRotateMatIfNeeded(grayPhys, frame);
    }
    if (frame.width >= 2 && frame.height >= 2 && !frame.gray_1x.empty()) {
        cv::resize(frame.gray_1x, frame.gray_half, cv::Size(frame.width / 2, frame.height / 2),
                   0, 0, cv::INTER_AREA);
    }
}

@implementation ZXSharedFrameStore {
    uint64_t _nextFrameId;
    ZXCachedFrame _curFrame;
    ZXCachedFrame _prevFrame;
}

- (instancetype)init {
    if ((self = [super init])) {
        _nextFrameId = 0;
    }
    return self;
}

- (const ZXCachedFrame *)resolveFrameForRequest:(NSDictionary *)request
                                         pixels:(const uint8_t *)pixels
                                          width:(uint32_t)width
                                         height:(uint32_t)height
                                         isBGRA:(BOOL)isBGRA
                                    defaultLazy:(BOOL)defaultLazy
                                          error:(NSString **)error {
    BOOL lazyConvert = defaultLazy;
    if ([request[@"lazyConvert"] isKindOfClass:NSNumber.class]) {
        lazyConvert = [request[@"lazyConvert"] boolValue];
    }
    int frameOrientation = [request[@"frameOrientation"] isKindOfClass:NSNumber.class]
                           ? [request[@"frameOrientation"] intValue] : 1;
    if (frameOrientation < 1 || frameOrientation > 4) frameOrientation = 1;

    if (pixels && width > 0 && height > 0) {
        if (width > 8192 || height > 8192) {
            if (error) *error = @"screen dimensions out of range";
            return nullptr;
        }
        cv::Mat rawMat((int)height, (int)width, CV_8UC4, (void *)pixels);
        bool needsRotate = (isBGRA && frameOrientation != 1);
        bool swapWH = (needsRotate && (frameOrientation == 3 || frameOrientation == 4));
        ZXCachedFrame next;
        next.frame_id = ++_nextFrameId;
        next.phys_width = (int)width;
        next.phys_height = (int)height;
        next.width = swapWH ? (int)height : (int)width;
        next.height = swapWH ? (int)width : (int)height;
        next.orientation = frameOrientation;
        next.lazy = (bool)lazyConvert;
        next.raw_is_bgra = (bool)isBGRA;
        next.phys_needs_rotate = needsRotate;
        // Always copy physical buffer exactly once; defer all rotation/color conversion to ROI demand.
        next.phys_raw_4ch = rawMat.clone();
        _prevFrame = std::move(_curFrame);
        _curFrame = std::move(next);
        return &_curFrame;
    }

    if ([request[@"frameId"] isKindOfClass:NSNumber.class]) {
        uint64_t wanted = [request[@"frameId"] unsignedLongLongValue];
        if (wanted > 0 && _curFrame.frame_id == wanted) {
            return &_curFrame;
        }
        if (wanted > 0 && _prevFrame.frame_id == wanted) {
            return &_prevFrame;
        }
        if (error) *error = [NSString stringWithFormat:@"FRAME_EXPIRED: frameId %llu is not cached", wanted];
        return nullptr;
    }

    if ([request[@"captureSlot"] isKindOfClass:NSString.class]) {
        NSString *slot = request[@"captureSlot"];
        if ([slot isEqualToString:@"prev"]) {
            if (_prevFrame.frame_id > 0) return &_prevFrame;
            if (error) *error = @"FRAME_EXPIRED: prev slot is empty";
            return nullptr;
        }
        if ([slot isEqualToString:@"cur"]) {
            if (_curFrame.frame_id > 0) return &_curFrame;
            if (error) *error = @"FRAME_EXPIRED: cur slot is empty";
            return nullptr;
        }
    }

    if (error) *error = @"screen bitmap unavailable";
    return nullptr;
}

- (const ZXCachedFrame *)frameById:(uint64_t)frameId {
    if (frameId == 0) return nullptr;
    if (_curFrame.frame_id == frameId) return &_curFrame;
    if (_prevFrame.frame_id == frameId) return &_prevFrame;
    return nullptr;
}

- (const ZXCachedFrame *)currentFrame {
    return _curFrame.frame_id > 0 ? &_curFrame : nullptr;
}

- (const ZXCachedFrame *)previousFrame {
    return _prevFrame.frame_id > 0 ? &_prevFrame : nullptr;
}

- (void)trimMemory:(BOOL)clearCurrent {
    _prevFrame = ZXCachedFrame{};
    if (clearCurrent) {
        _curFrame = ZXCachedFrame{};
    }
}

- (NSDictionary *)stats {
    return @{
        @"curFrameId": @(_curFrame.frame_id),
        @"prevFrameId": @(_prevFrame.frame_id),
        @"curWidth": @(_curFrame.width),
        @"curHeight": @(_curFrame.height),
    };
}

@end
