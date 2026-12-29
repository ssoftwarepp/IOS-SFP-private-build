#import "ZXSharedFrameStore.h"
#include <opencv2/imgproc.hpp>
#include <utility>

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
    if (!frame.raw_4ch.empty()) {
        cv::Mat patch;
        cv::cvtColor(frame.raw_4ch(rect), patch,
                     frame.raw_is_bgra ? cv::COLOR_BGRA2GRAY : cv::COLOR_RGBA2GRAY);
        return patch;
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
    if (!frame.raw_4ch.empty()) {
        cv::Mat patch;
        cv::cvtColor(frame.raw_4ch(rect), patch,
                     frame.raw_is_bgra ? cv::COLOR_BGRA2BGR : cv::COLOR_RGBA2BGR);
        return patch;
    }
    return cv::Mat();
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
        cv::Mat orientedMat;
        if (isBGRA && frameOrientation != 1) {
            int rotCode = (frameOrientation == 4) ? cv::ROTATE_90_CLOCKWISE :
                          (frameOrientation == 3) ? cv::ROTATE_90_COUNTERCLOCKWISE : cv::ROTATE_180;
            cv::rotate(rawMat, orientedMat, rotCode);
        } else {
            orientedMat = rawMat;
        }
        ZXCachedFrame next;
        next.frame_id = ++_nextFrameId;
        next.width = orientedMat.cols;
        next.height = orientedMat.rows;
        next.orientation = frameOrientation;
        next.lazy = (bool)lazyConvert;
        next.raw_is_bgra = (bool)isBGRA;
        if (lazyConvert) {
            next.raw_4ch = orientedMat.clone();
        } else {
            cv::cvtColor(orientedMat, next.bgr_1x, isBGRA ? cv::COLOR_BGRA2BGR : cv::COLOR_RGBA2BGR);
            cv::cvtColor(next.bgr_1x, next.gray_1x, cv::COLOR_BGR2GRAY);
            if (next.width >= 2 && next.height >= 2) {
                cv::resize(next.gray_1x, next.gray_half, cv::Size(next.width / 2, next.height / 2),
                           0, 0, cv::INTER_AREA);
            }
        }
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
