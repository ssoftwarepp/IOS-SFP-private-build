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
#include <memory>
#include <stdexcept>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <unordered_map>

namespace {
using Quad = std::array<cv::Point2f, 4>;
void require(bool condition, const char *message) {
    if (!condition) throw std::runtime_error(message);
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
    Runtime(NSString *directory) {
        cv::setNumThreads(1);
        blob_pool.set_size_compare_ratio(0.f);
        workspace_pool.set_size_compare_ratio(0.f);
        auto configure = [this](ncnn::Option &opt) {
            opt.num_threads = 2;              // Match prior 2-thread budget; avoid Jetsam spikes.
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
std::vector<Quad> detect(Runtime &runtime, const cv::Mat &image) {
    // Exact DetResizeForTest resize_long=960: floor scaled sides then ceil to stride 128.
    double ratio = 960. / std::max(image.cols, image.rows);
    int w = std::max(128, (((int)(image.cols * ratio) + 127) / 128) * 128);
    int h = std::max(128, (((int)(image.rows * ratio) + 127) / 128) * 128);
    cv::Mat resized; cv::resize(image, resized, cv::Size(w, h), 0, 0, cv::INTER_LINEAR);
    if (!resized.isContinuous()) resized = resized.clone();
    ncnn::Mat input = ncnn::Mat::from_pixels(resized.data, ncnn::Mat::PIXEL_BGR, w, h);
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
            p.x = std::clamp(p.x * image.cols / w, 0.f, (float)image.cols - 1);
            p.y = std::clamp(p.y * image.rows / h, 0.f, (float)image.rows - 1);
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
}

@implementation PaddleOCR {
    NSString *_directory;
    NSArray<NSString *> *_dictionary;
    NSDictionary *_hashes;
    std::unique_ptr<Runtime> _runtime;
    struct FileFingerprint {
        time_t mtime_sec = 0;
        long mtime_nsec = 0;
        off_t size = 0;
    };
    std::unordered_map<std::string, FileFingerprint> _verifiedFiles;
}
- (instancetype)initWithResourceDirectory:(NSString *)directory {
    if ((self = [super init])) {
        _directory = [directory copy];
        _hashes = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"sha256.json"]] ?: [NSData data]
                                                 options:0 error:nil];
        require([_hashes isKindOfClass:NSDictionary.class], "missing resource checksum manifest");
        [self checkResources];
        _dictionary = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"dictionary.json"]]
                                                     options:0 error:nil];
        require([_dictionary isKindOfClass:NSArray.class] && _dictionary.count == 18385, "invalid PP-OCRv5 dictionary");
        for (id entry in _dictionary) require([entry isKindOfClass:NSString.class], "invalid dictionary entry");
        _runtime = std::make_unique<Runtime>(directory);
    }
    return self;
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
    if (_runtime) {
        _runtime->clearPools();
        if (releaseRuntime) {
            _runtime.reset();
        }
    }
}
- (NSDictionary *)runOnRegion:(const cv::Mat &)region
                        fullW:(int)fullW
                        fullH:(int)fullH
                         roiX:(int)x
                         roiY:(int)y
                      request:(NSDictionary *)request
                   pixelBoxes:(BOOL)pixelBoxes
                        extra:(NSDictionary *)extra {
    if (!_runtime) {
        _runtime = std::make_unique<Runtime>(_directory);
    }
    auto t0 = std::chrono::steady_clock::now();
    NSMutableArray *texts = [NSMutableArray array];
    BOOL anyClamped = NO;
    struct PoolGuard {
        Runtime *rt;
        ~PoolGuard() { if (rt) rt->clearPools(); }
    } poolGuard{_runtime.get()};
    if (!region.empty() && region.cols > 0 && region.rows > 0) {
        auto boxes = detect(*_runtime, region);
        // Release det intermediate slabs immediately before running the rec loop.
        _runtime->clearPools();
        id confObj = request[@"min_confidence"] ?: request[@"minConfidence"];
        double minConfidence = [confObj isKindOfClass:NSNumber.class] ? [confObj doubleValue] : 0.3;
        require(std::isfinite(minConfidence) && minConfidence >= 0 && minConfidence <= 1, "invalid confidence threshold");
        int maxLineWidth = 2048;
        if ([request[@"maxLineWidth"] isKindOfClass:NSNumber.class]) {
            maxLineWidth = std::clamp([request[@"maxLineWidth"] intValue], 320, 4096);
        }
        BOOL skipOversized = [request[@"skipOversizedLines"] isKindOfClass:NSNumber.class] &&
                             [request[@"skipOversizedLines"] boolValue];
        const float recMeans[3] = {127.5f, 127.5f, 127.5f};
        const float recNorms[3] = {1.f / 127.5f, 1.f / 127.5f, 1.f / 127.5f};
        for (const auto &box : boxes) {
            cv::Mat line = crop(region, box), resized;
            if (line.empty()) continue;
            int contentW = std::max(1, (int)ceil(48. * line.cols / line.rows));
            BOOL lineClamped = NO;
            if (contentW > maxLineWidth) {
                if (skipOversized && contentW > maxLineWidth * 2) continue;
                contentW = maxLineWidth;
                lineClamped = YES;
                anyClamped = YES;
            }
            int inputW = std::max(320, contentW);
            cv::resize(line, resized, cv::Size(contentW, 48), 0, 0, cv::INTER_LINEAR);
            if (!resized.isContinuous()) resized = resized.clone();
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
            if (!count || confidence / count < minConfidence) continue;
            float left = fullW, top = fullH, r = 0, b = 0;
            for (auto p : box) { left = std::min(left, p.x + x); top = std::min(top, p.y + y); r = std::max(r, p.x + x); b = std::max(b, p.y + y); }
            if (pixelBoxes) {
                NSMutableDictionary *entry = [@{
                    @"text": text,
                    @"x": @((NSInteger)llround(left)),
                    @"y": @((NSInteger)llround(top)),
                    @"width": @((NSInteger)llround(r - left)),
                    @"height": @((NSInteger)llround(b - top)),
                    @"confidence": @(confidence / count),
                } mutableCopy];
                if (lineClamped) entry[@"clamped"] = @YES;
                [texts addObject:entry];
            } else {
                NSMutableDictionary *entry = [@{
                    @"text": text,
                    @"confidence": @(confidence / count),
                    @"box": @[@(left / fullW), @(top / fullH), @((r - left) / fullW), @((b - top) / fullH)],
                } mutableCopy];
                if (lineClamped) entry[@"clamped"] = @YES;
                [texts addObject:entry];
            }
        }
    }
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
    if (extra) [resp addEntriesFromDictionary:extra];
    return resp;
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
