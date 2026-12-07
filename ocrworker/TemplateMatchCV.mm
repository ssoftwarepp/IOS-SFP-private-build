#import "TemplateMatchCV.h"
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>

#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <cmath>
#include <list>
#include <string>
#include <sys/stat.h>
#include <unordered_map>
#include <vector>

namespace {

constexpr size_t kMaxTemplateCacheEntries = 128;
constexpr double kColorMeanGuardDelta = 35.0;
constexpr double kOverlapThreshold = 0.45;
constexpr int kCoarseMaxCandidates = 8;
constexpr int kRefineMargin = 4;

struct CachedTemplate {
    std::string key;
    time_t mtime_sec = 0;
    long mtime_nsec = 0;
    off_t file_size = 0;
    bool has_mask_file = false;
    time_t mask_mtime_sec = 0;
    long mask_mtime_nsec = 0;
    off_t mask_file_size = 0;
    int width = 0;
    int height = 0;
    size_t active_pixels = 0;
    bool has_alpha = false;
    cv::Mat bgr_1x;      // CV_8UC3, unpremultiplied BGR
    cv::Mat gray_1x;     // CV_8UC1, BT.601 luminance
    cv::Mat mask_1x;     // CV_8UC1, 255 for opaque active pixels; empty if !has_alpha
    cv::Mat gray_half;   // CV_8UC1, 1/2 INTER_AREA for coarse pyramid search
    cv::Scalar mean_bgr; // mean BGR over active pixels
};

struct CachedFrame {
    uint64_t frame_id = 0;
    int width = 0;
    int height = 0;
    cv::Mat bgr_1x;
    cv::Mat gray_1x;
    cv::Mat gray_half;
};

struct MatchHit {
    int index = 0;
    int x = 0;
    int y = 0;
    int width = 0;
    int height = 0;
    double scale = 1.0;
    double score = 0.0;
};

static bool decodeImageFileRGBA(const std::string &path, std::vector<uint8_t> &rgba, int &outW, int &outH) {
    NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path.c_str()]];
    if (!data || !data.length) return false;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return false;
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    if (!image) return false;
    size_t w = CGImageGetWidth(image);
    size_t h = CGImageGetHeight(image);
    if (w < 1 || h < 1 || w > 8192 || h > 8192) {
        CGImageRelease(image);
        return false;
    }
    rgba.assign(w * h * 4, 0);
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba.data(), w, h, 8, w * 4, space,
                                             kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!ctx) {
        CGImageRelease(image);
        return false;
    }
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)w, (CGFloat)h), image);
    CGContextRelease(ctx);
    CGImageRelease(image);
    outW = (int)w;
    outH = (int)h;
    return true;
}

static bool hitOverlaps(const MatchHit &a, const MatchHit &b) {
    double x = std::max(a.x, b.x);
    double y = std::max(a.y, b.y);
    double r = std::min(a.x + a.width, b.x + b.width);
    double bottom = std::min(a.y + a.height, b.y + b.height);
    double inter = std::max(0.0, r - x) * std::max(0.0, bottom - y);
    double small = std::min((double)a.width * a.height, (double)b.width * b.height);
    return small > 0.0 && (inter / small) > kOverlapThreshold;
}

static void insertWithNMS(std::vector<MatchHit> &matches, const MatchHit &hit, int limit) {
    for (const auto &prior : matches) {
        if (prior.index == hit.index && hitOverlaps(prior, hit) && prior.score >= hit.score) {
            return;
        }
    }
    matches.erase(std::remove_if(matches.begin(), matches.end(), [&](const MatchHit &prior) {
        return prior.index == hit.index && hitOverlaps(prior, hit);
    }), matches.end());
    auto pos = matches.begin();
    while (pos != matches.end() && pos->score >= hit.score) ++pos;
    if ((int)(pos - matches.begin()) >= limit) return;
    matches.insert(pos, hit);
    if ((int)matches.size() > limit) matches.resize((size_t)limit);
}

static bool passColorMeanGuard(const cv::Mat &screenBgr, int x, int y, const CachedTemplate &tpl) {
    cv::Rect patchRect(x, y, tpl.width, tpl.height);
    cv::Mat patch = screenBgr(patchRect);
    cv::Scalar patchMean = tpl.has_alpha ? cv::mean(patch, tpl.mask_1x) : cv::mean(patch);
    double db = std::abs(patchMean[0] - tpl.mean_bgr[0]);
    double dg = std::abs(patchMean[1] - tpl.mean_bgr[1]);
    double dr = std::abs(patchMean[2] - tpl.mean_bgr[2]);
    return std::max({db, dg, dr}) <= kColorMeanGuardDelta;
}

static void runExactWindow(const CachedFrame &frame, const CachedTemplate &tpl,
                           int winX, int winY, int winW, int winH,
                           int itemIndex, double scale, double threshold,
                           bool gray, int limit, std::vector<MatchHit> &hits) {
    if (winW < tpl.width || winH < tpl.height) return;
    cv::Rect rect(winX, winY, winW, winH);
    cv::Mat res;
    if (!tpl.has_alpha) {
        const cv::Mat &src = gray ? frame.gray_1x(rect) : frame.bgr_1x(rect);
        const cv::Mat &pat = gray ? tpl.gray_1x : tpl.bgr_1x;
        cv::matchTemplate(src, pat, res, cv::TM_CCOEFF_NORMED);
    } else {
        const cv::Mat &src = gray ? frame.gray_1x(rect) : frame.bgr_1x(rect);
        const cv::Mat &pat = gray ? tpl.gray_1x : tpl.bgr_1x;
        cv::matchTemplate(src, pat, res, cv::TM_CCORR_NORMED, tpl.mask_1x);
    }
    for (int r = 0; r < res.rows; ++r) {
        const float *row = res.ptr<float>(r);
        for (int c = 0; c < res.cols; ++c) {
            float val = row[c];
            if (!std::isfinite(val) || val < (float)threshold) continue;
            double score = std::min(1.0, std::max(0.0, (double)val));
            int gx = winX + c;
            int gy = winY + r;
            if (!gray && !passColorMeanGuard(frame.bgr_1x, gx, gy, tpl)) continue;
            MatchHit hit;
            hit.index = itemIndex;
            hit.x = gx;
            hit.y = gy;
            hit.width = tpl.width;
            hit.height = tpl.height;
            hit.scale = scale;
            hit.score = score;
            insertWithNMS(hits, hit, limit);
        }
    }
}

static void matchOneTemplate(const CachedFrame &frame, const CachedTemplate &tpl,
                             int roiX, int roiY, int roiW, int roiH,
                             int itemIndex, double scale, double threshold,
                             bool gray, int limit, std::vector<MatchHit> &hits) {
    if (tpl.active_pixels == 0 || roiW < tpl.width || roiH < tpl.height) return;
    const bool usePyramid = ((int64_t)roiW * roiH > 260LL * 260LL) &&
                            tpl.width >= 24 && tpl.height >= 24 &&
                            !tpl.gray_half.empty() && !frame.gray_half.empty();
    if (!usePyramid) {
        runExactWindow(frame, tpl, roiX, roiY, roiW, roiH, itemIndex, scale, threshold, gray, limit, hits);
        return;
    }

    int cX = roiX / 2;
    int cY = roiY / 2;
    int cRight = std::min(frame.gray_half.cols, (roiX + roiW + 1) / 2);
    int cBottom = std::min(frame.gray_half.rows, (roiY + roiH + 1) / 2);
    int cW = cRight - cX;
    int cH = cBottom - cY;
    if (cW < tpl.gray_half.cols || cH < tpl.gray_half.rows) {
        runExactWindow(frame, tpl, roiX, roiY, roiW, roiH, itemIndex, scale, threshold, gray, limit, hits);
        return;
    }

    cv::Mat coarseRes;
    cv::matchTemplate(frame.gray_half(cv::Rect(cX, cY, cW, cH)), tpl.gray_half, coarseRes, cv::TM_CCOEFF_NORMED);
    double coarseMin = std::max(0.55, threshold - 0.22);

    struct CoarsePeak {
        int x;
        int y;
        float score;
    };
    std::vector<CoarsePeak> peaks;
    for (int r = 0; r < coarseRes.rows; ++r) {
        const float *row = coarseRes.ptr<float>(r);
        for (int c = 0; c < coarseRes.cols; ++c) {
            float v = row[c];
            if (!std::isfinite(v) || v < (float)coarseMin) continue;
            bool isLocalMax = true;
            for (int dy = -1; dy <= 1 && isLocalMax; ++dy) {
                int nr = r + dy;
                if (nr < 0 || nr >= coarseRes.rows) continue;
                const float *nrow = coarseRes.ptr<float>(nr);
                for (int dx = -1; dx <= 1; ++dx) {
                    if (dx == 0 && dy == 0) continue;
                    int nc = c + dx;
                    if (nc < 0 || nc >= coarseRes.cols) continue;
                    if (nrow[nc] > v) {
                        isLocalMax = false;
                        break;
                    }
                }
            }
            if (isLocalMax) {
                peaks.push_back({cX + c, cY + r, v});
            }
        }
    }
    if (peaks.empty()) return;
    if ((int)peaks.size() > kCoarseMaxCandidates) {
        std::partial_sort(peaks.begin(), peaks.begin() + kCoarseMaxCandidates, peaks.end(),
                          [](const CoarsePeak &a, const CoarsePeak &b) { return a.score > b.score; });
        peaks.resize(kCoarseMaxCandidates);
    } else {
        std::sort(peaks.begin(), peaks.end(),
                  [](const CoarsePeak &a, const CoarsePeak &b) { return a.score > b.score; });
    }

    int roiRight = roiX + roiW;
    int roiBottom = roiY + roiH;
    for (const auto &pk : peaks) {
        int rx = std::max(roiX, pk.x * 2 - kRefineMargin);
        int ry = std::max(roiY, pk.y * 2 - kRefineMargin);
        int rr = std::min(roiRight, pk.x * 2 + tpl.width + kRefineMargin);
        int rb = std::min(roiBottom, pk.y * 2 + tpl.height + kRefineMargin);
        if (rr - rx < tpl.width || rb - ry < tpl.height) continue;
        runExactWindow(frame, tpl, rx, ry, rr - rx, rb - ry, itemIndex, scale, threshold, gray, limit, hits);
    }
}

struct MatchItemSpec {
    std::string templatePath;
    std::string maskPath;
    bool hasRegion = false;
    int rx = 0, ry = 0, rw = 0, rh = 0;
    double threshold = 0.85;
    int maxResults = 30;
    double minScale = 1.0;
    double maxScale = 1.0;
    int steps = 1;
    bool gray = false;
};

static NSDictionary *hitToDict(const MatchHit &h) {
    return @{
        @"index": @(h.index),
        @"x": @(h.x),
        @"y": @(h.y),
        @"width": @(h.width),
        @"height": @(h.height),
        @"scale": @(h.scale),
        @"score": @(h.score),
    };
}

} // namespace

@implementation ZXTemplateMatchCV {
    uint64_t _nextFrameId;
    CachedFrame _curFrame;
    CachedFrame _prevFrame;
    std::list<std::string> _lruOrder;
    std::unordered_map<std::string, std::pair<CachedTemplate, std::list<std::string>::iterator>> _templateCache;
}

- (instancetype)init {
    if ((self = [super init])) {
        cv::setNumThreads(1);
        _nextFrameId = 0;
    }
    return self;
}

- (const CachedTemplate *)loadTemplate:(const std::string &)path
                              maskPath:(const std::string &)maskPath
                                 scale:(double)scale
                                 error:(NSString **)error {
    struct stat st{};
    if (stat(path.c_str(), &st) != 0) {
        if (error) *error = @"template path does not exist";
        return nullptr;
    }
    struct stat mst{};
    bool hasMaskFile = !maskPath.empty();
    if (hasMaskFile && stat(maskPath.c_str(), &mst) != 0) {
        if (error) *error = @"mask path does not exist";
        return nullptr;
    }
    long scaleMilli = llround(scale * 1000.0);
    std::string key = path + "\n" + maskPath + "\n" + std::to_string(scaleMilli);

    auto it = _templateCache.find(key);
    if (it != _templateCache.end()) {
        const CachedTemplate &cached = it->second.first;
        bool sameFile = (cached.mtime_sec == st.st_mtimespec.tv_sec &&
                         cached.mtime_nsec == st.st_mtimespec.tv_nsec &&
                         cached.file_size == st.st_size);
        bool sameMask = (!hasMaskFile && !cached.has_mask_file) ||
                        (hasMaskFile && cached.has_mask_file &&
                         cached.mask_mtime_sec == mst.st_mtimespec.tv_sec &&
                         cached.mask_mtime_nsec == mst.st_mtimespec.tv_nsec &&
                         cached.mask_file_size == mst.st_size);
        if (sameFile && sameMask) {
            _lruOrder.splice(_lruOrder.begin(), _lruOrder, it->second.second);
            return &it->second.first;
        }
        _lruOrder.erase(it->second.second);
        _templateCache.erase(it);
    }

    std::vector<uint8_t> rgba;
    int origW = 0, origH = 0;
    if (!decodeImageFileRGBA(path, rgba, origW, origH)) {
        if (error) *error = @"template decode failed";
        return nullptr;
    }
    std::vector<uint8_t> maskRgba;
    if (hasMaskFile) {
        int mw = 0, mh = 0;
        if (!decodeImageFileRGBA(maskPath, maskRgba, mw, mh)) {
            if (error) *error = @"mask decode failed";
            return nullptr;
        }
        if (mw != origW || mh != origH) {
            if (error) *error = @"mask dimensions differ from template";
            return nullptr;
        }
    }

    // Unpremultiply alpha once into BGR + alpha channel
    cv::Mat origBgr(origH, origW, CV_8UC3);
    cv::Mat origAlpha(origH, origW, CV_8UC1);
    for (int y = 0; y < origH; ++y) {
        cv::Vec3b *bgrRow = origBgr.ptr<cv::Vec3b>(y);
        uint8_t *aRow = origAlpha.ptr<uint8_t>(y);
        const uint8_t *srcRow = rgba.data() + (size_t)y * origW * 4;
        const uint8_t *mRow = hasMaskFile ? (maskRgba.data() + (size_t)y * origW * 4) : nullptr;
        for (int x = 0; x < origW; ++x) {
            uint8_t r = srcRow[x * 4 + 0];
            uint8_t g = srcRow[x * 4 + 1];
            uint8_t b = srcRow[x * 4 + 2];
            uint8_t a = srcRow[x * 4 + 3];
            if (a > 0 && a < 255) {
                double inv = 255.0 / (double)a;
                r = (uint8_t)std::min(255.0, r * inv);
                g = (uint8_t)std::min(255.0, g * inv);
                b = (uint8_t)std::min(255.0, b * inv);
            }
            bgrRow[x] = cv::Vec3b(b, g, r);
            aRow[x] = mRow ? mRow[x * 4 + 3] : a;
        }
    }

    int tw = (int)llround((double)origW * scale);
    int th = (int)llround((double)origH * scale);
    if (tw < 2 || th < 2 || tw > 1024 || th > 1024) {
        return nullptr;
    }

    CachedTemplate entry;
    entry.key = key;
    entry.mtime_sec = st.st_mtimespec.tv_sec;
    entry.mtime_nsec = st.st_mtimespec.tv_nsec;
    entry.file_size = st.st_size;
    entry.has_mask_file = hasMaskFile;
    if (hasMaskFile) {
        entry.mask_mtime_sec = mst.st_mtimespec.tv_sec;
        entry.mask_mtime_nsec = mst.st_mtimespec.tv_nsec;
        entry.mask_file_size = mst.st_size;
    }
    entry.width = tw;
    entry.height = th;

    cv::Mat scaledAlpha;
    if (std::abs(scale - 1.0) > 0.0001) {
        int interp = scale < 1.0 ? cv::INTER_AREA : cv::INTER_LINEAR;
        cv::resize(origBgr, entry.bgr_1x, cv::Size(tw, th), 0, 0, interp);
        cv::resize(origAlpha, scaledAlpha, cv::Size(tw, th), 0, 0, cv::INTER_NEAREST);
    } else {
        entry.bgr_1x = origBgr;
        scaledAlpha = origAlpha;
    }

    cv::cvtColor(entry.bgr_1x, entry.gray_1x, cv::COLOR_BGR2GRAY);

    size_t active = 0;
    size_t total = (size_t)tw * (size_t)th;
    cv::Mat mask(th, tw, CV_8UC1);
    for (int y = 0; y < th; ++y) {
        const uint8_t *aRow = scaledAlpha.ptr<uint8_t>(y);
        uint8_t *mRow = mask.ptr<uint8_t>(y);
        for (int x = 0; x < tw; ++x) {
            if (aRow[x] == 255) {
                mRow[x] = 255;
                active++;
            } else {
                mRow[x] = 0;
            }
        }
    }
    entry.active_pixels = active;
    entry.has_alpha = (active < total);
    if (entry.has_alpha) {
        entry.mask_1x = mask;
        entry.mean_bgr = active > 0 ? cv::mean(entry.bgr_1x, entry.mask_1x) : cv::Scalar(0, 0, 0);
    } else {
        entry.mean_bgr = cv::mean(entry.bgr_1x);
    }

    if (tw >= 24 && th >= 24) {
        cv::resize(entry.gray_1x, entry.gray_half, cv::Size(std::max(1, tw / 2), std::max(1, th / 2)),
                   0, 0, cv::INTER_AREA);
    }

    if (_templateCache.size() >= kMaxTemplateCacheEntries && !_lruOrder.empty()) {
        std::string victim = _lruOrder.back();
        _lruOrder.pop_back();
        _templateCache.erase(victim);
    }
    _lruOrder.push_front(key);
    auto inserted = _templateCache.emplace(key, std::make_pair(std::move(entry), _lruOrder.begin()));
    return &inserted.first->second.first;
}

- (NSDictionary *)matchRequest:(NSDictionary *)request
                          rgba:(const uint8_t *)rgba
                         width:(uint32_t)width
                        height:(uint32_t)height {
    return [self matchRequest:request pixels:rgba width:width height:height isBGRA:NO];
}

- (NSDictionary *)matchRequest:(NSDictionary *)request
                        pixels:(const uint8_t *)pixels
                         width:(uint32_t)width
                        height:(uint32_t)height
                        isBGRA:(BOOL)isBGRA {
    if (![request isKindOfClass:NSDictionary.class]) {
        return @{@"error": @"invalid template match request"};
    }

    const CachedFrame *activeFrame = nullptr;
    if (pixels && width > 0 && height > 0) {
        if (width > 8192 || height > 8192) {
            return @{@"error": @"screen dimensions out of range"};
        }
        cv::Mat rawMat((int)height, (int)width, CV_8UC4, (void *)pixels);
        CachedFrame next;
        next.frame_id = ++_nextFrameId;
        next.width = (int)width;
        next.height = (int)height;
        cv::cvtColor(rawMat, next.bgr_1x, isBGRA ? cv::COLOR_BGRA2BGR : cv::COLOR_RGBA2BGR);
        cv::cvtColor(next.bgr_1x, next.gray_1x, cv::COLOR_BGR2GRAY);
        if (width >= 2 && height >= 2) {
            cv::resize(next.gray_1x, next.gray_half, cv::Size((int)width / 2, (int)height / 2),
                       0, 0, cv::INTER_AREA);
        }
        _prevFrame = std::move(_curFrame);
        _curFrame = std::move(next);
        activeFrame = &_curFrame;
    } else if ([request[@"frameId"] isKindOfClass:NSNumber.class]) {
        uint64_t wanted = [request[@"frameId"] unsignedLongLongValue];
        if (wanted > 0 && _curFrame.frame_id == wanted) {
            activeFrame = &_curFrame;
        } else if (wanted > 0 && _prevFrame.frame_id == wanted) {
            activeFrame = &_prevFrame;
        } else {
            return @{@"error": [NSString stringWithFormat:@"FRAME_EXPIRED: frameId %llu is not cached", wanted]};
        }
    } else if ([request[@"captureSlot"] isKindOfClass:NSString.class] &&
               [request[@"captureSlot"] isEqualToString:@"prev"]) {
        if (_prevFrame.frame_id > 0) {
            activeFrame = &_prevFrame;
        } else {
            return @{@"error": @"FRAME_EXPIRED: prev slot is empty"};
        }
    } else {
        return @{@"error": @"screen bitmap unavailable"};
    }

    int sw = activeFrame->width;
    int sh = activeFrame->height;

    // Top-level defaults
    double defaultThreshold = request[@"threshold"] ? [request[@"threshold"] doubleValue] : 0.85;
    int defaultMaxResults = request[@"maxResults"] ? [request[@"maxResults"] intValue] : 30;
    int defaultSteps = request[@"steps"] ? [request[@"steps"] intValue] : 1;
    double defaultMinScale = request[@"minScale"] ? [request[@"minScale"] doubleValue] : 1.0;
    double defaultMaxScale = request[@"maxScale"] ? [request[@"maxScale"] doubleValue] : 1.0;
    BOOL defaultGray = NO;
    id grayVal = request[@"gray"];
    if (grayVal && grayVal != [NSNull null]) {
        if (![grayVal isKindOfClass:NSNumber.class]) return @{@"error": @"gray must be boolean"};
        defaultGray = [grayVal boolValue];
    }
    if (!std::isfinite(defaultThreshold) || defaultThreshold <= 0 || defaultThreshold > 1 ||
        defaultMaxResults < 1 || defaultMaxResults > 100 ||
        defaultSteps < 1 || defaultSteps > 9 ||
        !std::isfinite(defaultMinScale) || !std::isfinite(defaultMaxScale) ||
        defaultMinScale < 0.25 || defaultMaxScale > 3.0 || defaultMinScale > defaultMaxScale) {
        return @{@"error": @"invalid threshold, scales or maxResults"};
    }

    bool hasDefaultRegion = false;
    int defLeft = 0, defTop = 0, defRight = sw, defBottom = sh;
    NSArray *topRoi = request[@"region"];
    if (topRoi && topRoi != (id)[NSNull null]) {
        if (![topRoi isKindOfClass:NSArray.class] || topRoi.count != 4) {
            return @{@"error": @"region must be [x,y,width,height]"};
        }
        for (id v in topRoi) {
            if (![v isKindOfClass:NSNumber.class] || !std::isfinite([v doubleValue])) {
                return @{@"error": @"region contains a non-number"};
            }
        }
        defLeft = std::max(0, [topRoi[0] intValue]);
        defTop = std::max(0, [topRoi[1] intValue]);
        defRight = std::min(sw, defLeft + [topRoi[2] intValue]);
        defBottom = std::min(sh, defTop + [topRoi[3] intValue]);
        if (defLeft >= defRight || defTop >= defBottom) return @{@"error": @"region is empty"};
        hasDefaultRegion = true;
    }

    std::vector<MatchItemSpec> specs;
    BOOL isBatchItems = [request[@"items"] isKindOfClass:NSArray.class];
    if (isBatchItems) {
        NSArray *items = request[@"items"];
        if (items.count == 0 || items.count > 32) {
            return @{@"error": @"items must contain 1..32 entries"};
        }
        for (id obj in items) {
            if (![obj isKindOfClass:NSDictionary.class]) {
                return @{@"error": @"each item must be a dictionary"};
            }
            NSDictionary *dict = obj;
            NSString *tplPath = dict[@"template"];
            if (![tplPath isKindOfClass:NSString.class] || !tplPath.length) {
                return @{@"error": @"item template path is required"};
            }
            MatchItemSpec spec;
            spec.templatePath = tplPath.UTF8String;
            id maskObj = dict[@"mask"];
            if (maskObj && maskObj != [NSNull null]) {
                if (![maskObj isKindOfClass:NSString.class]) return @{@"error": @"item mask must be string or null"};
                spec.maskPath = [maskObj UTF8String];
            }
            spec.threshold = dict[@"threshold"] ? [dict[@"threshold"] doubleValue] : defaultThreshold;
            spec.maxResults = dict[@"maxResults"] ? [dict[@"maxResults"] intValue] : defaultMaxResults;
            spec.steps = dict[@"steps"] ? [dict[@"steps"] intValue] : defaultSteps;
            spec.minScale = dict[@"minScale"] ? [dict[@"minScale"] doubleValue] : defaultMinScale;
            spec.maxScale = dict[@"maxScale"] ? [dict[@"maxScale"] doubleValue] : defaultMaxScale;
            id itemGray = dict[@"gray"];
            if (itemGray && itemGray != [NSNull null]) {
                if (![itemGray isKindOfClass:NSNumber.class]) return @{@"error": @"gray must be boolean"};
                spec.gray = [itemGray boolValue];
            } else {
                spec.gray = (bool)defaultGray;
            }
            if (!std::isfinite(spec.threshold) || spec.threshold <= 0 || spec.threshold > 1 ||
                spec.maxResults < 1 || spec.maxResults > 100 ||
                spec.steps < 1 || spec.steps > 9 ||
                !std::isfinite(spec.minScale) || !std::isfinite(spec.maxScale) ||
                spec.minScale < 0.25 || spec.maxScale > 3.0 || spec.minScale > spec.maxScale) {
                return @{@"error": @"invalid item threshold, scales or maxResults"};
            }
            NSArray *itemRoi = dict[@"region"];
            if (itemRoi && itemRoi != (id)[NSNull null]) {
                if (![itemRoi isKindOfClass:NSArray.class] || itemRoi.count != 4) {
                    return @{@"error": @"region must be [x,y,width,height]"};
                }
                for (id v in itemRoi) {
                    if (![v isKindOfClass:NSNumber.class] || !std::isfinite([v doubleValue])) {
                        return @{@"error": @"region contains a non-number"};
                    }
                }
                int l = std::max(0, [itemRoi[0] intValue]);
                int t = std::max(0, [itemRoi[1] intValue]);
                int r = std::min(sw, l + [itemRoi[2] intValue]);
                int b = std::min(sh, t + [itemRoi[3] intValue]);
                if (l >= r || t >= b) return @{@"error": @"region is empty"};
                spec.hasRegion = true;
                spec.rx = l; spec.ry = t; spec.rw = r - l; spec.rh = b - t;
            } else {
                spec.hasRegion = hasDefaultRegion;
                spec.rx = defLeft; spec.ry = defTop; spec.rw = defRight - defLeft; spec.rh = defBottom - defTop;
            }
            specs.push_back(std::move(spec));
        }
    } else {
        NSArray *templates = request[@"templates"];
        if (![templates isKindOfClass:NSArray.class] || templates.count == 0 || templates.count > 12) {
            return @{@"error": @"templates must contain 1..12 image paths"};
        }
        NSArray *masks = request[@"masks"];
        if (masks && (![masks isKindOfClass:NSArray.class] || masks.count != templates.count)) {
            return @{@"error": @"masks must match templates count"};
        }
        for (NSUInteger i = 0; i < templates.count; ++i) {
            id entry = templates[i];
            if (![entry isKindOfClass:NSString.class] || ![entry length]) {
                return @{@"error": @"template path does not exist"};
            }
            MatchItemSpec spec;
            spec.templatePath = [entry UTF8String];
            id maskObj = masks ? masks[i] : nil;
            if (maskObj && maskObj != [NSNull null]) {
                if (![maskObj isKindOfClass:NSString.class]) return @{@"error": @"mask path does not exist"};
                spec.maskPath = [maskObj UTF8String];
            }
            spec.hasRegion = hasDefaultRegion;
            spec.rx = defLeft; spec.ry = defTop; spec.rw = defRight - defLeft; spec.rh = defBottom - defTop;
            spec.threshold = defaultThreshold;
            spec.maxResults = defaultMaxResults;
            spec.minScale = defaultMinScale;
            spec.maxScale = defaultMaxScale;
            spec.steps = defaultSteps;
            spec.gray = (bool)defaultGray;
            specs.push_back(std::move(spec));
        }
    }

    std::vector<MatchHit> mergedMatches;
    NSMutableArray *itemResults = isBatchItems ? [NSMutableArray arrayWithCapacity:specs.size()] : nil;

    for (size_t idx = 0; idx < specs.size(); ++idx) {
        const auto &spec = specs[idx];
        std::vector<MatchHit> itemHits;
        for (int step = 0; step < spec.steps; ++step) {
            double factor = spec.steps == 1
                ? spec.minScale
                : spec.minScale + (spec.maxScale - spec.minScale) * step / (spec.steps - 1);
            NSString *loadError = nil;
            const CachedTemplate *tpl = [self loadTemplate:spec.templatePath
                                                  maskPath:spec.maskPath
                                                     scale:factor
                                                     error:&loadError];
            if (loadError) {
                return @{@"error": loadError};
            }
            if (!tpl) continue;
            matchOneTemplate(*activeFrame, *tpl,
                             spec.rx, spec.ry, spec.rw, spec.rh,
                             (int)idx, factor, spec.threshold,
                             spec.gray, spec.maxResults, itemHits);
        }
        if (isBatchItems) {
            NSMutableArray *arr = [NSMutableArray arrayWithCapacity:itemHits.size()];
            for (const auto &h : itemHits) [arr addObject:hitToDict(h)];
            [itemResults addObject:@{
                @"index": @(idx),
                @"matches": arr,
                @"count": @(arr.count),
            }];
        }
        for (const auto &h : itemHits) {
            insertWithNMS(mergedMatches, h, defaultMaxResults);
        }
    }

    NSMutableArray *outMatches = [NSMutableArray arrayWithCapacity:mergedMatches.size()];
    for (const auto &h : mergedMatches) [outMatches addObject:hitToDict(h)];

    NSMutableDictionary *response = [@{
        @"matches": outMatches,
        @"count": @(outMatches.count),
        @"width": @(sw),
        @"height": @(sh),
        @"gray": @(defaultGray),
        @"frameId": @(activeFrame->frame_id),
        @"engine": @"opencv",
    } mutableCopy];
    if (isBatchItems) {
        response[@"results"] = itemResults;
    }
    return response;
}

@end
