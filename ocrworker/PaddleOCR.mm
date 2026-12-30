#import "PaddleOCR.h"
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CommonCrypto/CommonDigest.h>
#include <ncnn/net.h>
#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>
#include "../third_party/paddleocr/clipper/clipper.h"
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstring>
#include <list>
#include <memory>
#include <stdexcept>
#include <stdlib.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

namespace {
using Quad = std::array<cv::Point2f, 4>;
void require(bool condition, const char *message) {
    if (!condition) throw std::runtime_error(message);
}
uint64_t steadyNowMs() {
    return (uint64_t)std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}
int resolveDefaultOcrThreads(int requested) {
    if (requested >= 1 && requested <= 4) return requested;
    const char *env = getenv("IOSSFP_OCR_THREADS");
    if (env && env[0] != '\0') {
        long parsed = strtol(env, nullptr, 10);
        if (parsed >= 1 && parsed <= 4) return (int)parsed;
    }
    NSUInteger cores = [[NSProcessInfo processInfo] processorCount];
    unsigned long long physMem = [[NSProcessInfo processInfo] physicalMemory];
    // On dual-core / 2GB devices (e.g. iPhone 7 A10), default to 1 thread so the foreground app keeps 1 full core.
    if ((cores > 0 && cores <= 2) || (physMem > 0 && physMem <= 2600ULL * 1024ULL * 1024ULL)) {
        return 1;
    }
    return 2;
}
std::string sha256(NSData *data) {
    unsigned char bytes[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, bytes);
    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (unsigned i = 0; i < sizeof(bytes); ++i) snprintf(hex + i * 2, 3, "%02x", bytes[i]);
    return hex;
}
// A CGBitmapContext's backing rows match CGImage scanline order. Do not apply the
// UIKit drawing flip here: it would vertically mirror the pixels fed to OpenCV.
cv::Mat decode(NSData *data) {
    require(data.length > 0 && data.length <= 24 * 1024 * 1024, "image payload exceeds limit or is empty");
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    require(source != NULL, "invalid image");
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    size_t w = [properties[(id)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    size_t h = [properties[(id)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    if (!w || !h || w > 8192 || h > 8192 || w * h > 16000000) {
        CFRelease(source); throw std::runtime_error("image dimensions exceed 16 megapixel / 8192 edge limit");
    }
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    require(image != NULL, "image decoding failed");
    cv::Mat rgba((int)h, (int)w, CV_8UC4);
    CGColorSpaceRef color = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba.data, w, h, 8, rgba.step, color,
                                  kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(color);
    if (!ctx) { CGImageRelease(image); throw std::runtime_error("image context allocation failed"); }
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), image);
    CGContextRelease(ctx); CGImageRelease(image);
    cv::Mat bgr;
    cv::cvtColor(rgba, bgr, cv::COLOR_RGBA2BGR);
    return bgr;
}
Quad corners(const cv::RotatedRect &rect) {
    cv::Point2f p[4]; rect.points(p);
    std::sort(p, p + 4, [](auto a, auto b) { return a.x < b.x; });
    Quad q;
    q[0] = p[p[0].y < p[1].y ? 0 : 1]; q[3] = p[p[0].y < p[1].y ? 1 : 0];
    q[1] = p[p[2].y < p[3].y ? 2 : 3]; q[2] = p[p[2].y < p[3].y ? 3 : 2];
    return q;
}
struct Runtime {
    // Declared BEFORE det/rec so ~Runtime() destroys nets before freeing pool allocators.
    ncnn::PoolAllocator blob_pool;
    ncnn::PoolAllocator workspace_pool;
    ncnn::Net det, rec;
    int num_threads;
    Runtime(NSString *directory, int threads) : num_threads(std::clamp(threads, 1, 4)) {
        cv::setNumThreads(1);
        blob_pool.set_size_compare_ratio(0.f);
        workspace_pool.set_size_compare_ratio(0.f);
        auto configure = [this](ncnn::Option &opt) {
            opt.num_threads = num_threads;    // Dual-core/2GB defaults to 1; multi-core defaults to 2.
            opt.use_vulkan_compute = false;   // Strict CPU-only inference.
            opt.use_fp16_packed = true;
            opt.use_fp16_storage = true;
            opt.use_fp16_arithmetic = true;   // ARMv8.2+ FP16 NEON acceleration.
            opt.lightmode = true;             // Release intermediate blobs promptly.
            opt.use_local_pool_allocator = false;
            opt.blob_allocator = &blob_pool;
            opt.workspace_allocator = &workspace_pool;
        };
        configure(det.opt);
        configure(rec.opt);
        require(det.load_param([directory stringByAppendingPathComponent:@"det.ncnn.param"].fileSystemRepresentation) == 0,
                "failed to load det.ncnn.param");
        require(det.load_model([directory stringByAppendingPathComponent:@"det.ncnn.bin"].fileSystemRepresentation) == 0,
                "failed to load det.ncnn.bin");
        require(rec.load_param([directory stringByAppendingPathComponent:@"rec.ncnn.param"].fileSystemRepresentation) == 0,
                "failed to load rec.ncnn.param");
        require(rec.load_model([directory stringByAppendingPathComponent:@"rec.ncnn.bin"].fileSystemRepresentation) == 0,
                "failed to load rec.ncnn.bin");
        fprintf(stderr, "[PaddleOCR] initialized runtime=ncnn-20261020 provider=ncnn-cpu-fp16 threads=%d pid=%d\n",
                det.opt.num_threads, getpid());
    }
    void clearPools() {
        blob_pool.clear();
        workspace_pool.clear();
    }
    ncnn::Mat run(const ncnn::Net &net, const ncnn::Mat &input) {
        ncnn::Extractor ex = net.create_extractor();
        require(ex.input("in0", input) == 0, "ncnn extractor input failed");
        ncnn::Mat output;
        require(ex.extract("out0", output) == 0, "ncnn extractor extract failed");
        require(!output.empty() && output.elemsize == sizeof(float), "model output must be float32");
        return output;
    }
};
std::vector<Quad> detect(Runtime &runtime, const cv::Mat &image, int maxDetSide, double maxDetUpscale) {
    // Isotropic resize capped by maxDetSide and maxDetUpscale, then letterbox-padded to stride 32
    // (det.ncnn.param downsamples 5x stride-2 = 32x) so small ROIs never blow up 50x or stretch.
    double ratio = (double)maxDetSide / (double)std::max(image.cols, image.rows);
    if (maxDetUpscale > 0.0 && ratio > maxDetUpscale) {
        ratio = maxDetUpscale;
    }
    int scaledW = std::max(1, (int)std::lround(image.cols * ratio));
    int scaledH = std::max(1, (int)std::lround(image.rows * ratio));
    int w = std::max(32, ((scaledW + 31) / 32) * 32);
    int h = std::max(32, ((scaledH + 31) / 32) * 32);
    cv::Mat resized;
    cv::resize(image, resized, cv::Size(scaledW, scaledH), 0, 0, cv::INTER_LINEAR);
    cv::Mat inputBgr = resized;
    if (w > scaledW || h > scaledH) {
        cv::copyMakeBorder(resized, inputBgr, 0, h - scaledH, 0, w - scaledW,
                           cv::BORDER_CONSTANT, cv::Scalar(0, 0, 0));
    }
    if (!inputBgr.isContinuous()) inputBgr = inputBgr.clone();
    ncnn::Mat input = ncnn::Mat::from_pixels(inputBgr.data, ncnn::Mat::PIXEL_BGR, w, h);
    const float detMeans[3] = {0.485f * 255.f, 0.456f * 255.f, 0.406f * 255.f};
    const float detNorms[3] = {1.f / (0.229f * 255.f), 1.f / (0.224f * 255.f), 1.f / (0.225f * 255.f)};
    input.substract_mean_normalize(detMeans, detNorms);
    ncnn::Mat output = runtime.run(runtime.det, input);
    require(output.c == 1 && output.h == h && output.w == w, "unexpected detector output shape");
    cv::Mat probabilities(h, w, CV_32F, output.channel(0)), bitmap;
    cv::compare(probabilities, .3, bitmap, cv::CMP_GT);
    std::vector<std::vector<cv::Point>> contours;
    cv::findContours(bitmap, contours, cv::RETR_LIST, cv::CHAIN_APPROX_SIMPLE);
    std::vector<Quad> boxes;
    for (size_t i = 0; i < std::min(contours.size(), (size_t)1000); i++) {
        if (contours[i].size() < 3) continue;
        auto rect = cv::minAreaRect(contours[i]);
        if (std::min(rect.size.width, rect.size.height) < 3) continue;
        Quad q = corners(rect);
        cv::Rect bounds = cv::boundingRect(std::vector<cv::Point2f>(q.begin(), q.end())) & cv::Rect(0, 0, w, h);
        if (bounds.empty()) continue;
        cv::Mat mask(bounds.size(), CV_8U, cv::Scalar(0));
        std::vector<cv::Point> polygon;
        for (auto p : q) polygon.emplace_back((int)floor(p.x) - bounds.x, (int)floor(p.y) - bounds.y);
        cv::fillPoly(mask, std::vector<std::vector<cv::Point>>{polygon}, cv::Scalar(1));
        if (cv::mean(probabilities(bounds), mask)[0] < .6) continue;
        std::vector<cv::Point2f> points(q.begin(), q.end());
        double perimeter = cv::arcLength(points, true);
        if (perimeter <= 0) continue;
        double distance = std::abs(cv::contourArea(points)) * 1.5 / perimeter;
        ClipperLib::Path path;
        for (auto p : q) path.emplace_back((ClipperLib::cInt)std::lround(p.x * 1024), (ClipperLib::cInt)std::lround(p.y * 1024));
        ClipperLib::ClipperOffset offset;
        offset.AddPath(path, ClipperLib::jtRound, ClipperLib::etClosedPolygon);
        ClipperLib::Paths expanded;
        offset.Execute(expanded, distance * 1024);
        if (expanded.size() != 1) continue;
        points.clear();
        for (auto p : expanded[0]) points.emplace_back(p.X / 1024.f, p.Y / 1024.f);
        if (points.size() < 3) continue;
        rect = cv::minAreaRect(points);
        if (std::min(rect.size.width, rect.size.height) < 5) continue;
        q = corners(rect);
        for (auto &p : q) {
            p.x = std::clamp(p.x * (float)image.cols / (float)scaledW, 0.f, (float)image.cols - 1);
            p.y = std::clamp(p.y * (float)image.rows / (float)scaledH, 0.f, (float)image.rows - 1);
        }
        float boxW = std::max(cv::norm(q[0] - q[1]), cv::norm(q[2] - q[3]));
        float boxH = std::max(cv::norm(q[0] - q[3]), cv::norm(q[1] - q[2]));
        if (!std::isfinite(boxW) || !std::isfinite(boxH) || boxW < 1 || boxH < 1) continue;
        boxes.push_back(q);
    }
    require(boxes.size() <= 128, "too many text lines (limit 128); use a smaller region");
    // Stable strict ordering, then same-row insertion like Paddle sorted_boxes.
    std::sort(boxes.begin(), boxes.end(), [](const Quad &a, const Quad &b) {
        return a[0].y == b[0].y ? a[0].x < b[0].x : a[0].y < b[0].y;
    });
    for (size_t i = 1; i < boxes.size(); i++) for (size_t j = i; j > 0; j--) {
        if (std::abs(boxes[j][0].y - boxes[j-1][0].y) < 10 && boxes[j][0].x < boxes[j-1][0].x)
            std::swap(boxes[j], boxes[j-1]);
        else break;
    }
    return boxes;
}
cv::Mat crop(const cv::Mat &image, const Quad &q) {
    int w = std::max(cv::norm(q[0] - q[1]), cv::norm(q[2] - q[3]));
    int h = std::max(cv::norm(q[0] - q[3]), cv::norm(q[1] - q[2]));
    if (w <= 0 || h <= 0 || w > 8192 || h > 8192) return cv::Mat();
    Quad target{{{0, 0}, {(float)w, 0}, {(float)w, (float)h}, {0, (float)h}}};
    auto transform = cv::getPerspectiveTransform(q.data(), target.data());
    cv::Mat result;
    cv::warpPerspective(image, result, transform, cv::Size(w, h), cv::INTER_CUBIC, cv::BORDER_REPLICATE);
    if (h >= w * 1.5) cv::rotate(result, result, cv::ROTATE_90_COUNTERCLOCKWISE);
    return result;
}
struct FileFingerprint {
    time_t mtime_sec = 0;
    long mtime_nsec = 0;
    off_t size = 0;
};

struct BinaryMaskAnalysis {
    bool isBlank = false;
    cv::Rect tightRect;
    cv::Rect paddedRect;
    cv::Mat tightMask;
    float aspect = 0.f;
    float fgRatio = 0.f;
    std::array<uint64_t, 16> bits{};
    bool hasFingerprint = false;
};

BinaryMaskAnalysis analyzeBinaryMask(const cv::Mat &regionBgr,
                                     NSString *trimMode,
                                     int brightThresh,
                                     int trimPad,
                                     double minFgRatio,
                                     bool buildFingerprint) {
    BinaryMaskAnalysis out;
    if (regionBgr.empty() || regionBgr.cols < 2 || regionBgr.rows < 2) {
        out.isBlank = true;
        return out;
    }
    if ([trimMode isEqualToString:@"none"] && !buildFingerprint) {
        out.tightRect = cv::Rect(0, 0, regionBgr.cols, regionBgr.rows);
        out.paddedRect = out.tightRect;
        return out;
    }
    cv::Mat gray, mask;
    cv::cvtColor(regionBgr, gray, cv::COLOR_BGR2GRAY);
    if ([trimMode isEqualToString:@"adaptive_binary"]) {
        cv::adaptiveThreshold(gray, mask, 255, cv::ADAPTIVE_THRESH_GAUSSIAN_C, cv::THRESH_BINARY, 15, -6);
    } else {
        int t = std::clamp(brightThresh, 0, 255);
        int flag = (t == 0) ? (cv::THRESH_BINARY | cv::THRESH_OTSU) : cv::THRESH_BINARY;
        cv::threshold(gray, mask, t, 255, flag);
    }
    int fgCount = cv::countNonZero(mask);
    double roiRatio = (double)fgCount / (double)(mask.rows * mask.cols);
    if (fgCount == 0 || roiRatio < minFgRatio) {
        out.isBlank = true;
        return out;
    }
    cv::Rect tight = cv::boundingRect(mask);
    if (tight.width < 4 || tight.height < 4) {
        out.isBlank = true;
        return out;
    }
    // Proportional guardrail padding prevents ultra-flat glyphs (e.g. '-', '一') from exploding 12x vertically.
    int pad = std::max(0, trimPad);
    int padX = std::max(pad, (int)std::lround(tight.height * 0.15));
    int padY = std::max(pad, (int)std::lround(tight.height * 0.15));
    int minH = std::min(regionBgr.rows, std::max(14, tight.height + 2 * padY));
    int cy = tight.y + tight.height / 2;
    int y0 = std::clamp(std::min(tight.y - padY, cy - minH / 2), 0, regionBgr.rows - 1);
    int y1 = std::clamp(std::max(tight.y + tight.height + padY, y0 + minH), y0 + 1, regionBgr.rows);
    if (y1 - y0 < minH) y0 = std::max(0, y1 - minH);
    int x0 = std::max(0, tight.x - padX);
    int x1 = std::min(regionBgr.cols, tight.x + tight.width + padX);

    out.tightRect = tight;
    out.paddedRect = ([trimMode isEqualToString:@"none"])
        ? cv::Rect(0, 0, regionBgr.cols, regionBgr.rows)
        : cv::Rect(x0, y0, x1 - x0, y1 - y0);
    out.tightMask = mask(tight);
    out.aspect = (float)tight.width / (float)std::max(1, tight.height);
    out.fgRatio = (float)cv::countNonZero(out.tightMask) / (float)std::max(1, tight.width * tight.height);
    if (buildFingerprint) {
        cv::Mat small;
        cv::resize(out.tightMask, small, cv::Size(64, 16), 0, 0, cv::INTER_AREA);
        out.bits.fill(0ULL);
        for (int r = 0; r < 16; ++r) {
            const uint8_t *row = small.ptr<uint8_t>(r);
            uint64_t word = 0ULL;
            for (int c = 0; c < 64; ++c) {
                if (row[c] >= 128) word |= (1ULL << c);
            }
            out.bits[(size_t)r] = word;
        }
        out.hasFingerprint = true;
    }
    return out;
}

struct OcrCachedLine {
    std::string text;
    double confidence = 0.0;
    double relX = 0.0;
    double relY = 0.0;
    double relW = 1.0;
    double relH = 1.0;
};

struct OcrPatchEntry {
    std::array<uint64_t, 16> bits{};
    float aspect = 0.f;
    float fgRatio = 0.f;
    uint64_t storedMs = 0;
    std::vector<OcrCachedLine> lines;
};

struct OcrCacheGroup {
    std::list<OcrPatchEntry> entries;
};

constexpr size_t kMaxOcrCacheGroups = 16;

double hammingRatio(const std::array<uint64_t, 16> &a, const std::array<uint64_t, 16> &b) {
    int diff = 0;
    for (size_t i = 0; i < 16; ++i) {
        diff += __builtin_popcountll(a[i] ^ b[i]);
    }
    return (double)diff / 1024.0;
}

} // namespace

@implementation PaddleOCR {
    NSString *_directory;
    NSArray<NSString *> *_dictionary;
    NSDictionary *_hashes;
    int _ocrThreads;
    std::unique_ptr<Runtime> _runtime;
    std::unordered_map<std::string, FileFingerprint> _verifiedFiles;
    std::list<std::string> _cacheGroupOrder;
    std::unordered_map<std::string, OcrCacheGroup> _ocrPatchCache;
    uint64_t _ocrCacheHits;
}
- (instancetype)initWithResourceDirectory:(NSString *)directory {
    return [self initWithResourceDirectory:directory threads:0];
}
- (instancetype)initWithResourceDirectory:(NSString *)directory threads:(int)threads {
    if ((self = [super init])) {
        _directory = [directory copy];
        _ocrThreads = resolveDefaultOcrThreads(threads);
        _ocrCacheHits = 0;
        _hashes = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"sha256.json"]] ?: [NSData data]
                                                 options:0 error:nil];
        require([_hashes isKindOfClass:NSDictionary.class], "missing resource checksum manifest");
        [self checkResources];
        _dictionary = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"dictionary.json"]]
                                                     options:0 error:nil];
        require([_dictionary isKindOfClass:NSArray.class] && _dictionary.count == 18385, "invalid PP-OCRv5 dictionary");
        for (id entry in _dictionary) require([entry isKindOfClass:NSString.class], "invalid dictionary entry");
        _runtime = std::make_unique<Runtime>(directory, _ocrThreads);
    }
    return self;
}
- (int)ocrThreads {
    return _ocrThreads;
}
- (int)setOcrThreads:(int)threads {
    int clamped = std::clamp(threads, 1, 4);
    if (clamped != _ocrThreads) {
        _ocrThreads = clamped;
        if (_runtime) {
            _runtime->clearPools();
            _runtime.reset();
        }
    }
    return _ocrThreads;
}
- (NSUInteger)ocrCacheEntries {
    NSUInteger total = 0;
    for (const auto &kv : _ocrPatchCache) {
        total += (NSUInteger)kv.second.entries.size();
    }
    return total;
}
- (uint64_t)ocrCacheHits {
    return _ocrCacheHits;
}
- (void)checkResources {
    // Verify full SHA-256 on startup and whenever stat(mtime/size) changes; missing/modified files never go undetected.
    for (NSString *name in @[@"det.ncnn.param", @"det.ncnn.bin", @"rec.ncnn.param", @"rec.ncnn.bin", @"dictionary.json"]) {
        NSString *fullPath = [_directory stringByAppendingPathComponent:name];
        struct stat st{};
        require(stat(fullPath.fileSystemRepresentation, &st) == 0 && st.st_size > 0 && st.st_size <= 32 * 1024 * 1024,
                "model/dictionary missing or oversized");
        std::string key(name.UTF8String);
        auto it = _verifiedFiles.find(key);
        if (it != _verifiedFiles.end() &&
            it->second.mtime_sec == st.st_mtimespec.tv_sec &&
            it->second.mtime_nsec == st.st_mtimespec.tv_nsec &&
            it->second.size == st.st_size) {
            continue;
        }
        NSData *data = [NSData dataWithContentsOfFile:fullPath options:NSDataReadingMappedIfSafe error:nil];
        require(data != nil && data.length <= 32 * 1024 * 1024, "model/dictionary missing or oversized");
        NSString *expected = _hashes[name];
        require([expected isKindOfClass:NSString.class] && sha256(data) == expected.UTF8String, "model/dictionary checksum mismatch");
        _verifiedFiles[key] = FileFingerprint{st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, st.st_size};
    }
}
- (void)trimMemory:(BOOL)releaseRuntime {
    [self trimMemory:releaseRuntime clearOcrCache:NO];
}
- (void)trimMemory:(BOOL)releaseRuntime clearOcrCache:(BOOL)clearOcrCache {
    if (_runtime) {
        _runtime->clearPools();
        if (releaseRuntime) {
            _runtime.reset();
        }
    }
    if (clearOcrCache) {
        _ocrPatchCache.clear();
        _cacheGroupOrder.clear();
    }
}

- (NSDictionary *)recognizeSingleLineMat:(const cv::Mat &)line
                                 leftPx:(double)leftPx
                                  topPx:(double)topPx
                                widthPx:(double)widthPx
                               heightPx:(double)heightPx
                                  fullW:(int)fullW
                                  fullH:(int)fullH
                          minConfidence:(double)minConfidence
                           maxLineWidth:(int)maxLineWidth
                            minRecWidth:(int)minRecWidth
                          skipOversized:(BOOL)skipOversized
                             pixelBoxes:(BOOL)pixelBoxes
                            outClamped:(BOOL *)outClamped {
    if (line.empty() || line.cols <= 0 || line.rows <= 0) return nil;
    int contentW = std::max(1, (int)ceil(48. * line.cols / line.rows));
    BOOL lineClamped = NO;
    if (contentW > maxLineWidth) {
        if (skipOversized && contentW > maxLineWidth * 2) return nil;
        contentW = maxLineWidth;
        lineClamped = YES;
        if (outClamped) *outClamped = YES;
    }
    // Always align inputW to multiple of 32 (>= 8x rec stride) and at least minRecWidth (default 320).
    int alignedW = ((contentW + 31) / 32) * 32;
    int inputW = std::max(minRecWidth, alignedW);
    cv::Mat resized;
    cv::resize(line, resized, cv::Size(contentW, 48), 0, 0, cv::INTER_LINEAR);
    if (!resized.isContinuous()) resized = resized.clone();
    const float recMeans[3] = {127.5f, 127.5f, 127.5f};
    const float recNorms[3] = {1.f / 127.5f, 1.f / 127.5f, 1.f / 127.5f};
    ncnn::Mat content = ncnn::Mat::from_pixels(resized.data, ncnn::Mat::PIXEL_BGR, contentW, 48);
    content.substract_mean_normalize(recMeans, recNorms);
    ncnn::Mat input;
    if (inputW == contentW) {
        input = content;
    } else {
        input.create(inputW, 48, 3);
        input.fill(0.f); // Rec right padding is exact zero AFTER normalization.
        for (int c = 0; c < 3; c++) {
            const ncnn::Mat srcC = content.channel(c);
            ncnn::Mat dstC = input.channel(c);
            for (int rowY = 0; rowY < 48; rowY++) {
                std::memcpy(dstC.row(rowY), srcC.row(rowY), (size_t)contentW * sizeof(float));
            }
        }
    }
    ncnn::Mat output = _runtime->run(_runtime->rec, input);
    require(output.dims == 2 && output.c == 1 && output.w == (int)_dictionary.count && output.h > 0 && output.h <= 4096,
            "recognizer output/dictionary mismatch");
    NSMutableString *text = [NSMutableString string];
    double confidence = 0; int count = 0; int previous = -1;
    for (int t = 0; t < output.h; t++) {
        const float *row = output.row(t);
        int index = (int)(std::max_element(row, row + output.w) - row);
        float probability = row[index];
        require(std::isfinite(probability) && probability >= 0 && probability <= 1.001, "invalid CTC probabilities");
        if (index && index != previous) {
            [text appendString:_dictionary[index]]; confidence += probability; count++;
        }
        previous = index;
    }
    if (!count || confidence / count < minConfidence) return nil;
    NSMutableDictionary *entry;
    if (pixelBoxes) {
        entry = [@{
            @"text": text,
            @"x": @((NSInteger)llround(leftPx)),
            @"y": @((NSInteger)llround(topPx)),
            @"width": @((NSInteger)llround(widthPx)),
            @"height": @((NSInteger)llround(heightPx)),
            @"confidence": @(confidence / count),
        } mutableCopy];
    } else {
        entry = [@{
            @"text": text,
            @"confidence": @(confidence / count),
            @"box": @[@(leftPx / fullW), @(topPx / fullH), @(widthPx / fullW), @(heightPx / fullH)],
        } mutableCopy];
    }
    if (lineClamped) entry[@"clamped"] = @YES;
    return entry;
}

- (NSDictionary *)runOnRegion:(const cv::Mat &)region
                        fullW:(int)fullW
                        fullH:(int)fullH
                         roiX:(int)x
                         roiY:(int)y
                      request:(NSDictionary *)request
                   pixelBoxes:(BOOL)pixelBoxes
                        extra:(NSDictionary *)extra {
    auto t0 = std::chrono::steady_clock::now();
    id confObj = request[@"min_confidence"] ?: request[@"minConfidence"];
    double minConfidence = [confObj isKindOfClass:NSNumber.class] ? [confObj doubleValue] : 0.3;
    require(std::isfinite(minConfidence) && minConfidence >= 0 && minConfidence <= 1, "invalid confidence threshold");

    int maxLineWidth = 2048;
    if ([request[@"maxLineWidth"] isKindOfClass:NSNumber.class]) {
        maxLineWidth = std::clamp([request[@"maxLineWidth"] intValue], 320, 4096);
    }
    int minRecWidth = 320;
    if ([request[@"minRecWidth"] isKindOfClass:NSNumber.class]) {
        int rawMinW = std::clamp([request[@"minRecWidth"] intValue], 96, 320);
        minRecWidth = ((rawMinW + 31) / 32) * 32;
    }
    BOOL skipOversized = [request[@"skipOversizedLines"] isKindOfClass:NSNumber.class] &&
                         [request[@"skipOversizedLines"] boolValue];
    BOOL recOnly = [request[@"recOnly"] isKindOfClass:NSNumber.class] && [request[@"recOnly"] boolValue];
    BOOL recFallbackToDet = [request[@"recFallbackToDet"] isKindOfClass:NSNumber.class] && [request[@"recFallbackToDet"] boolValue];
    double recFallbackConf = [request[@"recFallbackConfidence"] isKindOfClass:NSNumber.class]
        ? std::clamp([request[@"recFallbackConfidence"] doubleValue], 0.0, 1.0) : 0.75;
    NSString *recTrimMode = [request[@"recTrimMode"] isKindOfClass:NSString.class] ? request[@"recTrimMode"] : @"bright_binary";
    int recBrightThresh = [request[@"recBrightThresh"] isKindOfClass:NSNumber.class]
        ? std::clamp([request[@"recBrightThresh"] intValue], 0, 255) : 140;
    int recTrimPad = [request[@"recTrimPad"] isKindOfClass:NSNumber.class]
        ? std::clamp([request[@"recTrimPad"] intValue], 0, 32) : 4;
    double recMinFgRatio = [request[@"recMinFgRatio"] isKindOfClass:NSNumber.class]
        ? std::clamp([request[@"recMinFgRatio"] doubleValue], 0.0, 1.0) : 0.008;

    int maxDetSide = [request[@"maxDetSide"] isKindOfClass:NSNumber.class]
        ? std::clamp([request[@"maxDetSide"] intValue], 128, 960) : 960;
    double maxDetUpscale = 2.0; // Prevent 50x blind upscale on small ROIs while leaving full screens unchanged.
    if ([request[@"maxDetUpscale"] isKindOfClass:NSNumber.class]) {
        double u = [request[@"maxDetUpscale"] doubleValue];
        if (std::isfinite(u)) maxDetUpscale = u;
    }

    BOOL skipIfBlank = [request[@"skipIfBlank"] isKindOfClass:NSNumber.class] && [request[@"skipIfBlank"] boolValue];
    double blankStdThresh = [request[@"blankStdThresh"] isKindOfClass:NSNumber.class]
        ? std::max(0.0, [request[@"blankStdThresh"] doubleValue]) : 8.0;

    NSString *cacheGroupNS = [request[@"binaryCacheGroup"] isKindOfClass:NSString.class] ? request[@"binaryCacheGroup"] : nil;
    bool useBinaryCache = (cacheGroupNS.length > 0);
    std::string cacheGroup = useBinaryCache ? std::string(cacheGroupNS.UTF8String) : std::string();
    int cacheThresh = [request[@"binaryCacheThresh"] isKindOfClass:NSNumber.class]
        ? std::clamp([request[@"binaryCacheThresh"] intValue], 0, 255) : (recOnly ? recBrightThresh : 150);
    double cacheMaxHamming = [request[@"binaryCacheMaxHammingRatio"] isKindOfClass:NSNumber.class]
        ? std::clamp([request[@"binaryCacheMaxHammingRatio"] doubleValue], 0.0, 0.15) : 0.025;
    double cacheMinConf = [request[@"binaryCacheMinConfidence"] isKindOfClass:NSNumber.class]
        ? std::clamp([request[@"binaryCacheMinConfidence"] doubleValue], 0.0, 1.0) : 0.85;
    size_t cacheCapacity = [request[@"binaryCacheCapacity"] isKindOfClass:NSNumber.class]
        ? (size_t)std::clamp([request[@"binaryCacheCapacity"] intValue], 8, 256) : 96;
    uint64_t cacheTtlMs = [request[@"binaryCacheTtlMs"] isKindOfClass:NSNumber.class]
        ? (uint64_t)std::max(0LL, [request[@"binaryCacheTtlMs"] longLongValue]) : 0ULL;

    NSMutableArray *texts = [NSMutableArray array];
    BOOL anyClamped = NO;
    BOOL skippedBlank = NO;
    BOOL cacheHit = NO;
    double hitHamming = 0.0;

    auto makeResponse = [&]() -> NSDictionary * {
        double elapsedMs = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t0).count();
        NSMutableDictionary *resp = [@{
            @"ok": @YES,
            @"texts": texts,
            @"engine": @"paddleocr",
            @"provider": @"ncnn-cpu-fp16",
            @"runtime": @"ncnn-20261020",
            @"model": @"PP-OCRv5_mobile",
            @"worker_pid": @(getpid()),
            @"elapsedMs": @(elapsedMs),
        } mutableCopy];
        if (anyClamped) resp[@"clamped"] = @YES;
        if (skippedBlank) resp[@"skippedBlank"] = @YES;
        if (cacheHit) {
            resp[@"cacheHit"] = @YES;
            resp[@"cacheHammingRatio"] = @(hitHamming);
        }
        if (extra) [resp addEntriesFromDictionary:extra];
        return resp;
    };

    if (region.empty() || region.cols <= 0 || region.rows <= 0) {
        return makeResponse();
    }

    BinaryMaskAnalysis binAnalysis;
    bool hasBinAnalysis = false;
    if (recOnly || useBinaryCache) {
        int thresh = useBinaryCache && !recOnly ? cacheThresh : recBrightThresh;
        binAnalysis = analyzeBinaryMask(region, recOnly ? recTrimMode : @"bright_binary",
                                        thresh, recTrimPad, recMinFgRatio, useBinaryCache);
        hasBinAnalysis = true;
        if (binAnalysis.isBlank && (recOnly || skipIfBlank)) {
            skippedBlank = YES;
            return makeResponse();
        }
    }

    // Binary text-patch LRU cache lookup (zero neural network compute on hit).
    if (useBinaryCache && hasBinAnalysis && binAnalysis.hasFingerprint && !binAnalysis.isBlank) {
        auto gIt = _ocrPatchCache.find(cacheGroup);
        if (gIt != _ocrPatchCache.end()) {
            uint64_t nowMs = steadyNowMs();
            auto &entries = gIt->second.entries;
            auto bestIt = entries.end();
            double bestRatio = cacheMaxHamming + 1.0;
            for (auto it = entries.begin(); it != entries.end(); ) {
                if (cacheTtlMs > 0 && nowMs > it->storedMs && (nowMs - it->storedMs) > cacheTtlMs) {
                    it = entries.erase(it);
                    continue;
                }
                float maxAsp = std::max(binAnalysis.aspect, it->aspect);
                if (maxAsp > 0.f && std::abs(binAnalysis.aspect - it->aspect) / maxAsp <= 0.15f &&
                    std::abs(binAnalysis.fgRatio - it->fgRatio) <= 0.08f) {
                    double hr = hammingRatio(binAnalysis.bits, it->bits);
                    if (hr <= cacheMaxHamming && hr < bestRatio) {
                        bestRatio = hr;
                        bestIt = it;
                    }
                }
                ++it;
            }
            if (bestIt != entries.end()) {
                entries.splice(entries.begin(), entries, bestIt);
                _ocrCacheHits++;
                cacheHit = YES;
                hitHamming = bestRatio;
                const cv::Rect &tr = binAnalysis.tightRect;
                for (const auto &cl : bestIt->lines) {
                    double lx = (double)x + (double)tr.x + cl.relX * tr.width;
                    double ly = (double)y + (double)tr.y + cl.relY * tr.height;
                    double lw = std::max(1.0, cl.relW * tr.width);
                    double lh = std::max(1.0, cl.relH * tr.height);
                    NSString *txt = [NSString stringWithUTF8String:cl.text.c_str()] ?: @"";
                    if (pixelBoxes) {
                        [texts addObject:@{
                            @"text": txt,
                            @"x": @((NSInteger)llround(lx)),
                            @"y": @((NSInteger)llround(ly)),
                            @"width": @((NSInteger)llround(lw)),
                            @"height": @((NSInteger)llround(lh)),
                            @"confidence": @(cl.confidence),
                        }];
                    } else {
                        [texts addObject:@{
                            @"text": txt,
                            @"confidence": @(cl.confidence),
                            @"box": @[@(lx / fullW), @(ly / fullH), @(lw / fullW), @(lh / fullH)],
                        }];
                    }
                }
                return makeResponse();
            }
        }
    }

    // Blank short-circuit before DBNet (opt-in skipIfBlank).
    if (skipIfBlank && !recOnly) {
        cv::Mat gray;
        cv::cvtColor(region, gray, cv::COLOR_BGR2GRAY);
        cv::Scalar meanVal, stdVal;
        cv::meanStdDev(gray, meanVal, stdVal);
        if (stdVal[0] < blankStdThresh) {
            skippedBlank = YES;
            return makeResponse();
        }
    }

    if (!_runtime) {
        _runtime = std::make_unique<Runtime>(_directory, _ocrThreads);
    }

    bool needDet = !recOnly;
    if (recOnly && hasBinAnalysis && !binAnalysis.isBlank &&
        binAnalysis.paddedRect.width > 0 && binAnalysis.paddedRect.height > 0) {
        // Crop from ORIGINAL BGR pixels (never feed binary pixels into rec!).
        cv::Mat cropBgr = region(binAnalysis.paddedRect);
        const cv::Rect &pr = binAnalysis.paddedRect;
        NSDictionary *entry = [self recognizeSingleLineMat:cropBgr
                                                    leftPx:(double)(x + pr.x)
                                                     topPx:(double)(y + pr.y)
                                                   widthPx:(double)pr.width
                                                  heightPx:(double)pr.height
                                                     fullW:fullW
                                                     fullH:fullH
                                             minConfidence:minConfidence
                                              maxLineWidth:maxLineWidth
                                               minRecWidth:minRecWidth
                                             skipOversized:skipOversized
                                                pixelBoxes:pixelBoxes
                                                outClamped:&anyClamped];
        if (entry) {
            double conf = [entry[@"confidence"] doubleValue];
            if (recFallbackToDet && conf < recFallbackConf) {
                needDet = true;
            } else {
                [texts addObject:entry];
            }
        } else if (recFallbackToDet) {
            needDet = true;
        }
    }

    if (needDet) {
        auto boxes = detect(*_runtime, region, maxDetSide, maxDetUpscale);
        // Release det intermediate slabs immediately before running the rec loop.
        _runtime->clearPools();
        for (const auto &box : boxes) {
            cv::Mat line = crop(region, box);
            if (line.empty()) continue;
            float left = fullW, top = fullH, r = 0, b = 0;
            for (auto p : box) {
                left = std::min(left, p.x + x);
                top = std::min(top, p.y + y);
                r = std::max(r, p.x + x);
                b = std::max(b, p.y + y);
            }
            NSDictionary *entry = [self recognizeSingleLineMat:line
                                                        leftPx:left
                                                         topPx:top
                                                       widthPx:(r - left)
                                                      heightPx:(b - top)
                                                         fullW:fullW
                                                         fullH:fullH
                                                 minConfidence:minConfidence
                                                  maxLineWidth:maxLineWidth
                                                   minRecWidth:minRecWidth
                                                 skipOversized:skipOversized
                                                    pixelBoxes:pixelBoxes
                                                    outClamped:&anyClamped];
            if (entry) [texts addObject:entry];
        }
    }

    // Write back to binary text-patch LRU cache if high-confidence non-empty result.
    if (useBinaryCache && hasBinAnalysis && binAnalysis.hasFingerprint && !binAnalysis.isBlank && texts.count > 0) {
        bool allHighConf = true;
        std::vector<OcrCachedLine> cachedLines;
        const cv::Rect &tr = binAnalysis.tightRect;
        double trW = std::max(1.0, (double)tr.width);
        double trH = std::max(1.0, (double)tr.height);
        for (NSDictionary *item in texts) {
            double c = [item[@"confidence"] doubleValue];
            NSString *tStr = item[@"text"];
            if (c < cacheMinConf || !tStr.length) {
                allHighConf = false;
                break;
            }
            OcrCachedLine cl;
            cl.text = tStr.UTF8String;
            cl.confidence = c;
            if (pixelBoxes) {
                double lx = [item[@"x"] doubleValue];
                double ly = [item[@"y"] doubleValue];
                double lw = [item[@"width"] doubleValue];
                double lh = [item[@"height"] doubleValue];
                cl.relX = (lx - (x + tr.x)) / trW;
                cl.relY = (ly - (y + tr.y)) / trH;
                cl.relW = lw / trW;
                cl.relH = lh / trH;
            } else {
                NSArray *box = item[@"box"];
                if (box.count == 4) {
                    double lx = [box[0] doubleValue] * fullW;
                    double ly = [box[1] doubleValue] * fullH;
                    double lw = [box[2] doubleValue] * fullW;
                    double lh = [box[3] doubleValue] * fullH;
                    cl.relX = (lx - (x + tr.x)) / trW;
                    cl.relY = (ly - (y + tr.y)) / trH;
                    cl.relW = lw / trW;
                    cl.relH = lh / trH;
                }
            }
            cachedLines.push_back(std::move(cl));
        }
        if (allHighConf && !cachedLines.empty()) {
            if (_ocrPatchCache.find(cacheGroup) == _ocrPatchCache.end()) {
                if (_ocrPatchCache.size() >= kMaxOcrCacheGroups && !_cacheGroupOrder.empty()) {
                    _ocrPatchCache.erase(_cacheGroupOrder.back());
                    _cacheGroupOrder.pop_back();
                }
                _cacheGroupOrder.push_front(cacheGroup);
            }
            auto &entries = _ocrPatchCache[cacheGroup].entries;
            OcrPatchEntry pe;
            pe.bits = binAnalysis.bits;
            pe.aspect = binAnalysis.aspect;
            pe.fgRatio = binAnalysis.fgRatio;
            pe.storedMs = steadyNowMs();
            pe.lines = std::move(cachedLines);
            entries.push_front(std::move(pe));
            while (entries.size() > cacheCapacity) {
                entries.pop_back();
            }
        }
    }

    return makeResponse();
}
- (NSDictionary *)recognize:(NSDictionary *)request frame:(const ZXCachedFrame *)frame {
    [self checkResources];
    require(frame != nullptr && frame->width > 0 && frame->height > 0, "screen bitmap unavailable");
    int fullW = frame->width, fullH = frame->height;
    int x = 0, y = 0, right = fullW, bottom = fullH;
    NSArray *regionArr = [request[@"region"] isKindOfClass:NSArray.class] ? request[@"region"] : nil;
    if (regionArr) {
        require(regionArr.count == 4, "invalid region");
        double rv[4];
        for (int i = 0; i < 4; i++) {
            require([regionArr[i] isKindOfClass:NSNumber.class], "invalid region value");
            rv[i] = [regionArr[i] doubleValue];
            require(std::isfinite(rv[i]), "invalid region value");
        }
        if (rv[2] > 0 && rv[3] > 0) {
            x = (int)floor(rv[0]);
            y = (int)floor(rv[1]);
            right = (int)ceil(rv[0] + rv[2]);
            bottom = (int)ceil(rv[1] + rv[3]);
            require(x >= 0 && y >= 0 && right <= fullW && bottom <= fullH && right > x && bottom > y,
                    "OCR_ROI_INVALID: outside screenshot");
        }
    }
    cv::Mat patch = zxExtractBgrPatch(*frame, cv::Rect(x, y, right - x, bottom - y));
    return [self runOnRegion:patch
                       fullW:fullW
                       fullH:fullH
                        roiX:x
                        roiY:y
                     request:request
                  pixelBoxes:YES
                       extra:@{
                           @"frameId": @(frame->frame_id),
                           @"orientation": @(frame->orientation),
                           @"width": @(fullW),
                           @"height": @(fullH),
                       }];
}
- (NSDictionary *)recognize:(NSDictionary *)request {
    [self checkResources];
    NSData *imageData = [[NSData alloc] initWithBase64EncodedString:request[@"image"] options:0];
    cv::Mat image = decode(imageData);
    int orientation = [request[@"orientation"] intValue];
    if (orientation == 3) cv::rotate(image, image, cv::ROTATE_180);
    else if (orientation == 6) cv::rotate(image, image, cv::ROTATE_90_CLOCKWISE);
    else if (orientation == 8) cv::rotate(image, image, cv::ROTATE_90_COUNTERCLOCKWISE);
    else require(orientation == 1, "unsupported image orientation");
    int fullW = image.cols, fullH = image.rows;
    NSArray *roi = request[@"roi"];
    require([roi isKindOfClass:NSArray.class] && roi.count == 4, "invalid ROI");
    double v[4];
    for (int i = 0; i < 4; i++) {
        require([roi[i] isKindOfClass:NSNumber.class], "invalid ROI value");
        v[i] = [roi[i] doubleValue];
        require(std::isfinite(v[i]) && v[i] >= 0 && v[i] <= 1, "ROI outside normalized image");
    }
    require(v[0] + v[2] <= 1.000001 && v[1] + v[3] <= 1.000001, "ROI extends beyond image");
    int x = std::clamp((int)floor(v[0] * fullW), 0, fullW);
    int y = std::clamp((int)floor(v[1] * fullH), 0, fullH);
    int right = std::clamp((int)ceil((v[0] + v[2]) * fullW), x, fullW);
    int bottom = std::clamp((int)ceil((v[1] + v[3]) * fullH), y, fullH);
    cv::Mat region = (right > x && bottom > y) ? image(cv::Rect(x, y, right - x, bottom - y)) : cv::Mat();
    return [self runOnRegion:region
                       fullW:fullW
                       fullH:fullH
                        roiX:x
                        roiY:y
                     request:request
                  pixelBoxes:NO
                       extra:nil];
}
@end
