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
constexpr double kMinMaskedCcoeffStddev = 2.0;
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
    bool binary_bright = false;
    int binary_thresh = 155;
    cv::Mat bgr_1x;        // CV_8UC3, unpremultiplied BGR
    cv::Mat gray_1x;       // CV_8UC1, BT.601 luminance (or binary 0/255 when binary_bright)
    cv::Mat mask_1x;       // CV_8UC1, 255 for opaque active pixels; empty if !has_alpha
    cv::Mat gray_half;     // CV_8UC1, 1/2 INTER_AREA for opaque coarse pyramid search
    cv::Scalar mean_bgr;   // mean BGR over active pixels
    double mean_gray = 0.0;
    double gray_stddev = 0.0;
    double bgr_max_stddev = 0.0;
};

using CachedFrame = ZXCachedFrame;

static inline cv::Mat extractGrayPatch(const CachedFrame &frame, const cv::Rect &rect) {
    return zxExtractGrayPatch(frame, rect);
}

static inline cv::Mat extractBgrPatch(const CachedFrame &frame, const cv::Rect &rect) {
    return zxExtractBgrPatch(frame, rect);
}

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

static bool passGrayMeanGuard(const cv::Mat &screenGray, int x, int y, const CachedTemplate &tpl) {
    cv::Rect patchRect(x, y, tpl.width, tpl.height);
    cv::Mat patch = screenGray(patchRect);
    cv::Scalar patchMean = tpl.has_alpha ? cv::mean(patch, tpl.mask_1x) : cv::mean(patch);
    return std::abs(patchMean[0] - tpl.mean_gray) <= kColorMeanGuardDelta;
}

// Normalized alpha-aware resize prevents transparent (0,0,0) pixels from bleeding
// into opaque foreground borders when scaling masked templates.
static void resizeWithAlphaMask(const cv::Mat &origBgr, const cv::Mat &origAlpha,
                                int tw, int th, double scale,
                                cv::Mat &outBgr, cv::Mat &outAlpha) {
    int interp = scale < 1.0 ? cv::INTER_AREA : cv::INTER_LINEAR;
    cv::Mat origMaskF(origAlpha.rows, origAlpha.cols, CV_32FC1);
    cv::Mat weightedBgr(origBgr.rows, origBgr.cols, CV_32FC3);
    for (int y = 0; y < origBgr.rows; ++y) {
        const cv::Vec3b *bRow = origBgr.ptr<cv::Vec3b>(y);
        const uint8_t *aRow = origAlpha.ptr<uint8_t>(y);
        float *mRow = origMaskF.ptr<float>(y);
        cv::Vec3f *wRow = weightedBgr.ptr<cv::Vec3f>(y);
        for (int x = 0; x < origBgr.cols; ++x) {
            if (aRow[x] == 255) {
                mRow[x] = 1.0f;
                wRow[x] = cv::Vec3f(bRow[x][0], bRow[x][1], bRow[x][2]);
            } else {
                mRow[x] = 0.0f;
                wRow[x] = cv::Vec3f(0.0f, 0.0f, 0.0f);
            }
        }
    }
    cv::Mat scaledWeighted, scaledMaskF;
    cv::resize(weightedBgr, scaledWeighted, cv::Size(tw, th), 0, 0, interp);
    cv::resize(origMaskF, scaledMaskF, cv::Size(tw, th), 0, 0, interp);
    outBgr.create(th, tw, CV_8UC3);
    outAlpha.create(th, tw, CV_8UC1);
    for (int y = 0; y < th; ++y) {
        const cv::Vec3f *wRow = scaledWeighted.ptr<cv::Vec3f>(y);
        const float *mRow = scaledMaskF.ptr<float>(y);
        cv::Vec3b *bRow = outBgr.ptr<cv::Vec3b>(y);
        uint8_t *aRow = outAlpha.ptr<uint8_t>(y);
        for (int x = 0; x < tw; ++x) {
            float w = mRow[x];
            if (w >= 0.5f) {
                float inv = 1.0f / w;
                bRow[x] = cv::Vec3b(
                    cv::saturate_cast<uint8_t>(wRow[x][0] * inv),
                    cv::saturate_cast<uint8_t>(wRow[x][1] * inv),
                    cv::saturate_cast<uint8_t>(wRow[x][2] * inv));
                aRow[x] = 255;
            } else {
                bRow[x] = cv::Vec3b(0, 0, 0);
                aRow[x] = 0;
            }
        }
    }
}

static void runExactWindow(const CachedFrame &frame, const CachedTemplate &tpl,
                           int winX, int winY, int winW, int winH,
                           int itemIndex, double scale, double threshold,
                           bool gray, int limit, std::vector<MatchHit> &hits) {
    if (winW < tpl.width || winH < tpl.height) return;
    cv::Rect rect(winX, winY, winW, winH);
    cv::Mat srcStorage;
    const cv::Mat *srcPtr = nullptr;
    if (gray || tpl.binary_bright) {
        if (!frame.gray_1x.empty()) {
            srcStorage = frame.gray_1x(rect);
        } else {
            srcStorage = extractGrayPatch(frame, rect);
        }
        if (tpl.binary_bright && !srcStorage.empty()) {
            cv::Mat binSrc;
            int flag = (tpl.binary_thresh == 0) ? (cv::THRESH_BINARY | cv::THRESH_OTSU) : cv::THRESH_BINARY;
            cv::threshold(srcStorage, binSrc, tpl.binary_thresh, 255, flag);
            srcStorage = binSrc;
        }
        srcPtr = &srcStorage;
    } else {
        if (!frame.bgr_1x.empty()) {
            srcStorage = frame.bgr_1x(rect);
        } else {
            srcStorage = extractBgrPatch(frame, rect);
        }
        srcPtr = &srcStorage;
    }
    if (srcPtr->empty()) return;
    const bool effectiveGray = gray || tpl.binary_bright;
    cv::Mat res;
    bool usedMaskedCcorr = false;
    if (!tpl.has_alpha) {
        const cv::Mat &pat = effectiveGray ? tpl.gray_1x : tpl.bgr_1x;
        cv::matchTemplate(*srcPtr, pat, res, cv::TM_CCOEFF_NORMED);
    } else {
        const cv::Mat &pat = effectiveGray ? tpl.gray_1x : tpl.bgr_1x;
        double tplStd = effectiveGray ? tpl.gray_stddev : tpl.bgr_max_stddev;
        if (tplStd > kMinMaskedCcoeffStddev) {
            // Zero-mean masked correlation avoids false highs on bright/white backgrounds.
            cv::matchTemplate(*srcPtr, pat, res, cv::TM_CCOEFF_NORMED, tpl.mask_1x);
        } else {
            // Flat-color masked cutouts degenerate to 0/0 under TM_CCOEFF_NORMED; fall back
            // to TM_CCORR_NORMED and enforce mean guard in both color and gray modes.
            usedMaskedCcorr = true;
            cv::matchTemplate(*srcPtr, pat, res, cv::TM_CCORR_NORMED, tpl.mask_1x);
        }
    }
    for (int r = 0; r < res.rows; ++r) {
        const float *row = res.ptr<float>(r);
        for (int c = 0; c < res.cols; ++c) {
            float val = row[c];
            if (!std::isfinite(val) || val < (float)threshold) continue;
            double score = std::min(1.0, std::max(0.0, (double)val));
            int gx = winX + c;
            int gy = winY + r;
            if (!effectiveGray) {
                if (!frame.bgr_1x.empty()) {
                    if (!passColorMeanGuard(frame.bgr_1x, gx, gy, tpl)) continue;
                } else {
                    if (!passColorMeanGuard(*srcPtr, c, r, tpl)) continue;
                }
            } else if (usedMaskedCcorr) {
                if (!tpl.binary_bright && !frame.gray_1x.empty()) {
                    if (!passGrayMeanGuard(frame.gray_1x, gx, gy, tpl)) continue;
                } else {
                    if (!passGrayMeanGuard(*srcPtr, c, r, tpl)) continue;
                }
            }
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
    // Masked/transparent and binary_bright templates bypass unmasked coarse pyramid.
    const bool canPyramid = !tpl.has_alpha &&
                            !tpl.binary_bright &&
                            ((int64_t)roiW * roiH > 260LL * 260LL) &&
                            tpl.width >= 24 && tpl.height >= 24 &&
                            !tpl.gray_half.empty();
    if (!canPyramid) {
        runExactWindow(frame, tpl, roiX, roiY, roiW, roiH, itemIndex, scale, threshold, gray, limit, hits);
        return;
    }

    cv::Mat coarseSrc;
    int cX = roiX / 2;
    int cY = roiY / 2;
    // Materialize full-frame half pyramid lazily only when searching a large (>50% screen) non-lazy frame.
    if (frame.gray_half.empty() && !frame.lazy &&
        (int64_t)roiW * roiH * 2 >= (int64_t)frame.width * frame.height) {
        zxEnsureFullGrayHalf(frame);
    }
    if (!frame.gray_half.empty()) {
        int cRight = std::min(frame.gray_half.cols, (roiX + roiW + 1) / 2);
        int cBottom = std::min(frame.gray_half.rows, (roiY + roiH + 1) / 2);
        int cW = cRight - cX;
        int cH = cBottom - cY;
        if (cW < tpl.gray_half.cols || cH < tpl.gray_half.rows) {
            runExactWindow(frame, tpl, roiX, roiY, roiW, roiH, itemIndex, scale, threshold, gray, limit, hits);
            return;
        }
        coarseSrc = frame.gray_half(cv::Rect(cX, cY, cW, cH));
    } else if (!frame.phys_raw_4ch.empty()) {
        cv::Mat roiGray = extractGrayPatch(frame, cv::Rect(roiX, roiY, roiW, roiH));
        int cW = roiW / 2;
        int cH = roiH / 2;
        if (roiGray.empty() || cW < tpl.gray_half.cols || cH < tpl.gray_half.rows) {
            runExactWindow(frame, tpl, roiX, roiY, roiW, roiH, itemIndex, scale, threshold, gray, limit, hits);
            return;
        }
        cv::resize(roiGray, coarseSrc, cv::Size(cW, cH), 0, 0, cv::INTER_AREA);
        cX = roiX / 2;
        cY = roiY / 2;
    } else {
        runExactWindow(frame, tpl, roiX, roiY, roiW, roiH, itemIndex, scale, threshold, gray, limit, hits);
        return;
    }

    cv::Mat coarseRes;
    cv::matchTemplate(coarseSrc, tpl.gray_half, coarseRes, cv::TM_CCOEFF_NORMED);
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
    bool binaryBright = false;
    int binaryThresh = 155;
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
    ZXSharedFrameStore *_frameStore;
    std::list<std::string> _lruOrder;
    std::unordered_map<std::string, std::pair<CachedTemplate, std::list<std::string>::iterator>> _templateCache;
}

- (instancetype)init {
    return [self initWithFrameStore:[ZXSharedFrameStore new]];
}

- (instancetype)initWithFrameStore:(ZXSharedFrameStore *)frameStore {
    if ((self = [super init])) {
        cv::setNumThreads(1);
        _frameStore = frameStore ?: [ZXSharedFrameStore new];
    }
    return self;
}

- (NSUInteger)trimMemory {
    NSUInteger evicted = (NSUInteger)_templateCache.size();
    _templateCache.clear();
    _lruOrder.clear();
    return evicted;
}

- (const CachedTemplate *)loadTemplate:(const std::string &)path
                              maskPath:(const std::string &)maskPath
                                 scale:(double)scale
                          binaryBright:(BOOL)binaryBright
                          binaryThresh:(int)binaryThresh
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
    std::string key = path + "\n" + maskPath + "\n" + std::to_string(scaleMilli) +
                      (binaryBright ? ("\nbin:" + std::to_string(binaryThresh)) : "\nraw");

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
    bool origHasAlpha = false;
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
            uint8_t effectiveAlpha = mRow ? mRow[x * 4 + 3] : a;
            aRow[x] = effectiveAlpha;
            if (effectiveAlpha != 255) origHasAlpha = true;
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
        if (origHasAlpha) {
            resizeWithAlphaMask(origBgr, origAlpha, tw, th, scale, entry.bgr_1x, scaledAlpha);
        } else {
            int interp = scale < 1.0 ? cv::INTER_AREA : cv::INTER_LINEAR;
            cv::resize(origBgr, entry.bgr_1x, cv::Size(tw, th), 0, 0, interp);
            cv::resize(origAlpha, scaledAlpha, cv::Size(tw, th), 0, 0, cv::INTER_NEAREST);
        }
    } else {
        entry.bgr_1x = origBgr;
        scaledAlpha = origAlpha;
    }

    cv::cvtColor(entry.bgr_1x, entry.gray_1x, cv::COLOR_BGR2GRAY);
    entry.binary_bright = (bool)binaryBright;
    entry.binary_thresh = std::clamp(binaryThresh, 0, 255);
    if (entry.binary_bright) {
        cv::Mat binTpl;
        int flag = (entry.binary_thresh == 0) ? (cv::THRESH_BINARY | cv::THRESH_OTSU) : cv::THRESH_BINARY;
        cv::threshold(entry.gray_1x, binTpl, entry.binary_thresh, 255, flag);
        entry.gray_1x = binTpl;
    }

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
        if (active > 0) {
            cv::Scalar bgrMean, bgrStd;
            cv::meanStdDev(entry.bgr_1x, bgrMean, bgrStd, entry.mask_1x);
            entry.mean_bgr = bgrMean;
            entry.bgr_max_stddev = std::max({bgrStd[0], bgrStd[1], bgrStd[2]});
            cv::Scalar grayMean, grayStd;
            cv::meanStdDev(entry.gray_1x, grayMean, grayStd, entry.mask_1x);
            entry.mean_gray = grayMean[0];
            entry.gray_stddev = grayStd[0];
        } else {
            entry.mean_bgr = cv::Scalar(0, 0, 0);
        }
    } else {
        entry.mean_bgr = cv::mean(entry.bgr_1x);
        entry.mean_gray = cv::mean(entry.gray_1x)[0];
    }

    if (!entry.has_alpha && !entry.binary_bright && tw >= 24 && th >= 24) {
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

    NSString *frameErr = nil;
    const CachedFrame *activeFrame = [_frameStore resolveFrameForRequest:request
                                                                  pixels:pixels
                                                                   width:width
                                                                  height:height
                                                                  isBGRA:isBGRA
                                                             defaultLazy:NO
                                                                   error:&frameErr];
    if (!activeFrame) {
        return @{@"error": frameErr ?: @"screen bitmap unavailable"};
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
    BOOL defaultBinaryBright = NO;
    id preVal = request[@"preprocess"];
    if (preVal && preVal != [NSNull null]) {
        if (![preVal isKindOfClass:NSString.class]) return @{@"error": @"preprocess must be string"};
        if ([(NSString *)preVal isEqualToString:@"binary_bright"]) {
            defaultBinaryBright = YES;
        } else if (![(NSString *)preVal isEqualToString:@"none"] && [(NSString *)preVal length] > 0) {
            return @{@"error": @"preprocess must be none or binary_bright"};
        }
    }
    int defaultBinaryThresh = [request[@"binaryThresh"] isKindOfClass:NSNumber.class]
        ? std::clamp([request[@"binaryThresh"] intValue], 0, 255) : 155;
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
            id itemPre = dict[@"preprocess"];
            if (itemPre && itemPre != [NSNull null]) {
                if (![itemPre isKindOfClass:NSString.class]) return @{@"error": @"preprocess must be string"};
                if ([(NSString *)itemPre isEqualToString:@"binary_bright"]) {
                    spec.binaryBright = true;
                } else if ([(NSString *)itemPre isEqualToString:@"none"] || [(NSString *)itemPre length] == 0) {
                    spec.binaryBright = false;
                } else {
                    return @{@"error": @"preprocess must be none or binary_bright"};
                }
            } else {
                spec.binaryBright = (bool)defaultBinaryBright;
            }
            spec.binaryThresh = [dict[@"binaryThresh"] isKindOfClass:NSNumber.class]
                ? std::clamp([dict[@"binaryThresh"] intValue], 0, 255) : defaultBinaryThresh;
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
            spec.binaryBright = (bool)defaultBinaryBright;
            spec.binaryThresh = defaultBinaryThresh;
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
                                              binaryBright:spec.binaryBright
                                              binaryThresh:spec.binaryThresh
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
        @"orientation": @(activeFrame->orientation),
        @"engine": @"opencv",
    } mutableCopy];
    if ([request[@"includeFrameDiff"] isKindOfClass:NSNumber.class] && [request[@"includeFrameDiff"] boolValue]) {
        cv::Rect diffRect(0, 0, sw, sh);
        NSArray *diffRoi = request[@"diffRegion"];
        if ([diffRoi isKindOfClass:NSArray.class] && diffRoi.count == 4) {
            int dl = std::max(0, [diffRoi[0] intValue]);
            int dt = std::max(0, [diffRoi[1] intValue]);
            int dr = std::min(sw, dl + [diffRoi[2] intValue]);
            int db = std::min(sh, dt + [diffRoi[3] intValue]);
            if (dl < dr && dt < db) diffRect = cv::Rect(dl, dt, dr - dl, db - dt);
        }
        const CachedFrame *cur = [_frameStore currentFrame];
        const CachedFrame *prev = [_frameStore previousFrame];
        if (activeFrame == cur && prev && prev->frame_id > 0 &&
            prev->width == sw && prev->height == sh) {
            cv::Mat curGray = extractGrayPatch(*activeFrame, diffRect);
            cv::Mat prevGray = extractGrayPatch(*prev, diffRect);
            if (!curGray.empty() && !prevGray.empty() && curGray.size() == prevGray.size()) {
                cv::Mat diffMat;
                cv::absdiff(curGray, prevGray, diffMat);
                response[@"frameDiff"] = @(cv::mean(diffMat)[0] / 255.0);
            } else {
                response[@"frameDiff"] = [NSNull null];
            }
        } else {
            response[@"frameDiff"] = [NSNull null];
        }
    }
    if (isBatchItems) {
        response[@"results"] = itemResults;
    }
    return response;
}

@end
