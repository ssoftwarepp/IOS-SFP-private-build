#import "ColorAnalyzeCV.h"
#include <opencv2/core.hpp>
#include <opencv2/imgproc.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <vector>

namespace {

static bool parseRgbTriplet(id obj, int outRgb[3]) {
    if (![obj isKindOfClass:NSArray.class] || [(NSArray *)obj count] != 3) return false;
    NSArray *arr = (NSArray *)obj;
    for (int i = 0; i < 3; ++i) {
        if (![arr[i] isKindOfClass:NSNumber.class]) return false;
        double v = [arr[i] doubleValue];
        if (!std::isfinite(v)) return false;
        outRgb[i] = std::clamp((int)llround(v), 0, 255);
    }
    return true;
}

static bool parseRect(id obj, int sw, int sh, cv::Rect &outRect, NSString **error) {
    if (!obj || obj == [NSNull null]) {
        outRect = cv::Rect(0, 0, sw, sh);
        return sw > 0 && sh > 0;
    }
    if (![obj isKindOfClass:NSArray.class] || [(NSArray *)obj count] != 4) {
        if (error) *error = @"region must be [x,y,width,height]";
        return false;
    }
    NSArray *arr = (NSArray *)obj;
    double vals[4];
    for (int i = 0; i < 4; ++i) {
        if (![arr[i] isKindOfClass:NSNumber.class] || !std::isfinite([arr[i] doubleValue])) {
            if (error) *error = @"region contains a non-number";
            return false;
        }
        vals[i] = [arr[i] doubleValue];
    }
    int rx = (int)floor(vals[0]);
    int ry = (int)floor(vals[1]);
    int rw = (int)ceil(vals[2]);
    int rh = (int)ceil(vals[3]);
    if (rw <= 0 || rh <= 0) {
        outRect = cv::Rect(0, 0, sw, sh);
        return sw > 0 && sh > 0;
    }
    int left = std::max(0, rx);
    int top = std::max(0, ry);
    int right = std::min(sw, rx + rw);
    int bottom = std::min(sh, ry + rh);
    if (left >= right || top >= bottom) {
        if (error) *error = @"region is empty";
        return false;
    }
    outRect = cv::Rect(left, top, right - left, bottom - top);
    return true;
}

static inline int pixelSat(int r, int g, int b) {
    int hi = std::max({r, g, b});
    int lo = std::min({r, g, b});
    return hi - lo;
}

static inline bool readPixelRGB(const ZXCachedFrame &frame, int x, int y, int &r, int &g, int &b) {
    if (x < 0 || y < 0 || x >= frame.width || y >= frame.height) return false;
    if (!frame.bgr_1x.empty()) {
        const cv::Vec3b &p = frame.bgr_1x.at<cv::Vec3b>(y, x);
        b = p[0]; g = p[1]; r = p[2];
        return true;
    }
    if (!frame.raw_4ch.empty()) {
        const cv::Vec4b &p = frame.raw_4ch.at<cv::Vec4b>(y, x);
        if (frame.raw_is_bgra) {
            b = p[0]; g = p[1]; r = p[2];
        } else {
            r = p[0]; g = p[1]; b = p[2];
        }
        return true;
    }
    return false;
}

static inline bool matchRgbRules(int r, int g, int b,
                                 const int rgbMin[3], const int rgbMax[3],
                                 int maxSat, int maxBlueExcess) {
    if (r < rgbMin[0] || r > rgbMax[0] ||
        g < rgbMin[1] || g > rgbMax[1] ||
        b < rgbMin[2] || b > rgbMax[2]) {
        return false;
    }
    if (maxSat >= 0 && pixelSat(r, g, b) > maxSat) return false;
    if (maxBlueExcess >= 0 && (b - std::max(r, g)) > maxBlueExcess) return false;
    return true;
}

static NSDictionary *runPointsMode(const ZXCachedFrame &frame, NSDictionary *spec, NSString **error) {
    NSArray *pts = spec[@"points"];
    if (![pts isKindOfClass:NSArray.class] || pts.count == 0 || pts.count > 256) {
        if (error) *error = @"points must be a non-empty array (1..256)";
        return nil;
    }
    int defaultTol = [spec[@"tol"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"tol"] intValue], 0, 255) : 15;
    NSMutableArray *outPoints = [NSMutableArray arrayWithCapacity:pts.count];
    BOOL allMatched = YES;
    for (id item in pts) {
        if (![item isKindOfClass:NSDictionary.class]) {
            if (error) *error = @"each point entry must be a dictionary";
            return nil;
        }
        NSDictionary *p = (NSDictionary *)item;
        if (![p[@"x"] isKindOfClass:NSNumber.class] || ![p[@"y"] isKindOfClass:NSNumber.class]) {
            if (error) *error = @"point entry missing numeric x/y";
            return nil;
        }
        int x = [p[@"x"] intValue];
        int y = [p[@"y"] intValue];
        int r = 0, g = 0, b = 0;
        if (!readPixelRGB(frame, x, y, r, g, b)) {
            allMatched = NO;
            [outPoints addObject:@{@"x": @(x), @"y": @(y), @"inBounds": @NO, @"matched": @NO}];
            continue;
        }
        BOOL matched = YES;
        int targetRgb[3];
        if (p[@"rgb"] && p[@"rgb"] != [NSNull null]) {
            if (!parseRgbTriplet(p[@"rgb"], targetRgb)) {
                if (error) *error = @"point rgb must be [r,g,b]";
                return nil;
            }
            int tol = [p[@"tol"] isKindOfClass:NSNumber.class] ? std::clamp([p[@"tol"] intValue], 0, 255) : defaultTol;
            matched = (std::abs(r - targetRgb[0]) <= tol &&
                       std::abs(g - targetRgb[1]) <= tol &&
                       std::abs(b - targetRgb[2]) <= tol);
        }
        if (!matched) allMatched = NO;
        [outPoints addObject:@{
            @"x": @(x), @"y": @(y),
            @"r": @(r), @"g": @(g), @"b": @(b),
            @"inBounds": @YES,
            @"matched": @(matched),
        }];
    }
    return @{@"mode": @"points", @"allMatched": @(allMatched), @"points": outPoints};
}

static NSDictionary *runMultiColorMode(const ZXCachedFrame &frame, NSDictionary *spec, NSString **error) {
    cv::Rect rect;
    if (!parseRect(spec[@"region"], frame.width, frame.height, rect, error)) return nil;
    int firstRgb[3];
    if (!parseRgbTriplet(spec[@"firstRgb"], firstRgb)) {
        if (error) *error = @"multi_color requires firstRgb=[r,g,b]";
        return nil;
    }
    int baseTol = [spec[@"tol"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"tol"] intValue], 0, 255) : 15;
    int step = [spec[@"step"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"step"] intValue], 1, 16) : 1;
    int maxResults = [spec[@"maxResults"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"maxResults"] intValue], 1, 64) : 5;

    struct OffsetRule { int dx, dy, r, g, b, tol; };
    std::vector<OffsetRule> offsets;
    NSArray *rawOffsets = spec[@"offsets"];
    if (rawOffsets && rawOffsets != (id)[NSNull null]) {
        if (![rawOffsets isKindOfClass:NSArray.class] || rawOffsets.count > 64) {
            if (error) *error = @"offsets must be an array (0..64)";
            return nil;
        }
        for (id item in rawOffsets) {
            if (![item isKindOfClass:NSDictionary.class]) {
                if (error) *error = @"offset item must be a dictionary";
                return nil;
            }
            NSDictionary *d = (NSDictionary *)item;
            int rgb[3];
            if (![d[@"dx"] isKindOfClass:NSNumber.class] || ![d[@"dy"] isKindOfClass:NSNumber.class] ||
                !parseRgbTriplet(d[@"rgb"], rgb)) {
                if (error) *error = @"offset item requires dx, dy, rgb";
                return nil;
            }
            int tol = [d[@"tol"] isKindOfClass:NSNumber.class] ? std::clamp([d[@"tol"] intValue], 0, 255) : baseTol;
            offsets.push_back({[d[@"dx"] intValue], [d[@"dy"] intValue], rgb[0], rgb[1], rgb[2], tol});
        }
    }

    cv::Mat bgr = zxExtractBgrPatch(frame, rect);
    if (bgr.empty()) {
        if (error) *error = @"failed to extract region pixels";
        return nil;
    }
    NSMutableArray *matches = [NSMutableArray array];
    for (int ly = 0; ly < bgr.rows && (int)matches.count < maxResults; ly += step) {
        const cv::Vec3b *row = bgr.ptr<cv::Vec3b>(ly);
        int gy = rect.y + ly;
        for (int lx = 0; lx < bgr.cols && (int)matches.count < maxResults; lx += step) {
            int b = row[lx][0], g = row[lx][1], r = row[lx][2];
            if (std::abs(r - firstRgb[0]) > baseTol ||
                std::abs(g - firstRgb[1]) > baseTol ||
                std::abs(b - firstRgb[2]) > baseTol) {
                continue;
            }
            int gx = rect.x + lx;
            bool ok = true;
            for (const auto &o : offsets) {
                int ox = gx + o.dx, oy = gy + o.dy;
                int or_, og, ob;
                if (!readPixelRGB(frame, ox, oy, or_, og, ob) ||
                    std::abs(or_ - o.r) > o.tol ||
                    std::abs(og - o.g) > o.tol ||
                    std::abs(ob - o.b) > o.tol) {
                    ok = false;
                    break;
                }
            }
            if (ok) {
                [matches addObject:@{@"x": @(gx), @"y": @(gy)}];
            }
        }
    }
    return @{@"mode": @"multi_color", @"matches": matches, @"count": @(matches.count)};
}

static NSDictionary *runBlobsMode(const ZXCachedFrame &frame, NSDictionary *spec, NSString **error) {
    cv::Rect rect;
    if (!parseRect(spec[@"region"], frame.width, frame.height, rect, error)) return nil;
    int rgbMin[3] = {158, 158, 158};
    int rgbMax[3] = {255, 255, 255};
    if (spec[@"rgbMin"] && spec[@"rgbMin"] != [NSNull null] && !parseRgbTriplet(spec[@"rgbMin"], rgbMin)) {
        if (error) *error = @"invalid rgbMin";
        return nil;
    }
    if (spec[@"rgbMax"] && spec[@"rgbMax"] != [NSNull null] && !parseRgbTriplet(spec[@"rgbMax"], rgbMax)) {
        if (error) *error = @"invalid rgbMax";
        return nil;
    }
    int maxSat = [spec[@"maxSat"] isKindOfClass:NSNumber.class] ? [spec[@"maxSat"] intValue] : -1;
    int maxBlueExcess = [spec[@"maxBlueExcess"] isKindOfClass:NSNumber.class] ? [spec[@"maxBlueExcess"] intValue] : -1;
    int minW = [spec[@"minWidth"] isKindOfClass:NSNumber.class] ? [spec[@"minWidth"] intValue] : 1;
    int maxW = [spec[@"maxWidth"] isKindOfClass:NSNumber.class] ? [spec[@"maxWidth"] intValue] : rect.width;
    int minH = [spec[@"minHeight"] isKindOfClass:NSNumber.class] ? [spec[@"minHeight"] intValue] : 1;
    int maxH = [spec[@"maxHeight"] isKindOfClass:NSNumber.class] ? [spec[@"maxHeight"] intValue] : rect.height;
    double minFill = [spec[@"minFillRatio"] isKindOfClass:NSNumber.class] ? [spec[@"minFillRatio"] doubleValue] : 0.0;
    double minHaloJump = [spec[@"minHaloJump"] isKindOfClass:NSNumber.class] ? [spec[@"minHaloJump"] doubleValue] : 0.0;
    double maxOuterRatio = [spec[@"maxOuterRatio"] isKindOfClass:NSNumber.class] ? [spec[@"maxOuterRatio"] doubleValue] : 1.0;
    int maxResults = [spec[@"maxResults"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"maxResults"] intValue], 1, 64) : 10;

    cv::Mat bgr = zxExtractBgrPatch(frame, rect);
    if (bgr.empty()) {
        if (error) *error = @"failed to extract region pixels";
        return nil;
    }
    cv::Mat mask(bgr.rows, bgr.cols, CV_8UC1, cv::Scalar(0));
    cv::Mat luma(bgr.rows, bgr.cols, CV_8UC1);
    for (int y = 0; y < bgr.rows; ++y) {
        const cv::Vec3b *src = bgr.ptr<cv::Vec3b>(y);
        uint8_t *m = mask.ptr<uint8_t>(y);
        uint8_t *l = luma.ptr<uint8_t>(y);
        for (int x = 0; x < bgr.cols; ++x) {
            int b = src[x][0], g = src[x][1], r = src[x][2];
            l[x] = (uint8_t)((r * 77 + g * 150 + b * 29) >> 8);
            if (matchRgbRules(r, g, b, rgbMin, rgbMax, maxSat, maxBlueExcess)) {
                m[x] = 255;
            }
        }
    }

    cv::Mat labels, stats, centroids;
    int nLabels = cv::connectedComponentsWithStats(mask, labels, stats, centroids, 8, CV_32S);
    struct BlobHit {
        int x, y, w, h, cx, cy, area;
        double fillRatio, haloJump, score;
    };
    std::vector<BlobHit> hits;
    for (int idx = 1; idx < nLabels; ++idx) {
        int bx = stats.at<int>(idx, cv::CC_STAT_LEFT);
        int by = stats.at<int>(idx, cv::CC_STAT_TOP);
        int bw = stats.at<int>(idx, cv::CC_STAT_WIDTH);
        int bh = stats.at<int>(idx, cv::CC_STAT_HEIGHT);
        int area = stats.at<int>(idx, cv::CC_STAT_AREA);
        if (bw < minW || bw > maxW || bh < minH || bh > maxH) continue;
        double fill = (bw > 0 && bh > 0) ? ((double)area / ((double)bw * (double)bh)) : 0.0;
        if (fill < minFill) continue;

        double innerMean = cv::mean(luma(cv::Rect(bx, by, bw, bh)))[0];
        int pad = 6;
        int ox0 = std::max(0, bx - pad), oy0 = std::max(0, by - pad);
        int ox1 = std::min(bgr.cols, bx + bw + pad), oy1 = std::min(bgr.rows, by + bh + pad);
        double outerSum = 0.0;
        int outerCount = 0;
        int outerBright = 0;
        for (int y = oy0; y < oy1; ++y) {
            const uint8_t *lRow = luma.ptr<uint8_t>(y);
            const uint8_t *mRow = mask.ptr<uint8_t>(y);
            for (int x = ox0; x < ox1; ++x) {
                if (x >= bx && x < bx + bw && y >= by && y < by + bh) continue;
                outerSum += lRow[x];
                if (mRow[x]) outerBright++;
                outerCount++;
            }
        }
        double outerMean = outerCount > 0 ? (outerSum / outerCount) : innerMean;
        double outerRatio = outerCount > 0 ? ((double)outerBright / outerCount) : 0.0;
        double haloJump = innerMean - outerMean;
        if (haloJump < minHaloJump) continue;
        if (outerRatio > maxOuterRatio) continue;

        double score = fill * 0.5 + std::min(1.0, std::max(0.0, haloJump / 100.0)) * 0.5;
        hits.push_back({rect.x + bx, rect.y + by, bw, bh,
                        rect.x + bx + bw / 2, rect.y + by + bh / 2,
                        area, fill, haloJump, score});
    }
    std::sort(hits.begin(), hits.end(), [](const BlobHit &a, const BlobHit &b) {
        return a.score > b.score;
    });
    if ((int)hits.size() > maxResults) hits.resize((size_t)maxResults);
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:hits.size()];
    for (const auto &h : hits) {
        [out addObject:@{
            @"x": @(h.x), @"y": @(h.y), @"width": @(h.w), @"height": @(h.h),
            @"cx": @(h.cx), @"cy": @(h.cy), @"area": @(h.area),
            @"fillRatio": @(h.fillRatio), @"haloJump": @(h.haloJump), @"score": @(h.score),
        }];
    }
    return @{@"mode": @"blobs", @"matches": out, @"count": @(out.count)};
}

static NSDictionary *runVEdgesMode(const ZXCachedFrame &frame, NSDictionary *spec, NSString **error) {
    cv::Rect rect;
    if (!parseRect(spec[@"region"], frame.width, frame.height, rect, error)) return nil;
    int rgbMin[3] = {200, 200, 235};
    int rgbMax[3] = {255, 255, 255};
    if (spec[@"rgbMin"] && spec[@"rgbMin"] != [NSNull null] && !parseRgbTriplet(spec[@"rgbMin"], rgbMin)) {
        if (error) *error = @"invalid rgbMin";
        return nil;
    }
    if (spec[@"rgbMax"] && spec[@"rgbMax"] != [NSNull null] && !parseRgbTriplet(spec[@"rgbMax"], rgbMax)) {
        if (error) *error = @"invalid rgbMax";
        return nil;
    }
    double minColRatio = [spec[@"minColRatio"] isKindOfClass:NSNumber.class] ? [spec[@"minColRatio"] doubleValue] : 0.42;
    int pairMinW = [spec[@"pairMinWidth"] isKindOfClass:NSNumber.class] ? [spec[@"pairMinWidth"] intValue] : 148;
    int pairMaxW = [spec[@"pairMaxWidth"] isKindOfClass:NSNumber.class] ? [spec[@"pairMaxWidth"] intValue] : 176;
    int singleOffset = [spec[@"allowSingleEdgeOffset"] isKindOfClass:NSNumber.class] ? [spec[@"allowSingleEdgeOffset"] intValue] : 0;
    int maxResults = [spec[@"maxResults"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"maxResults"] intValue], 1, 32) : 5;

    cv::Mat bgr = zxExtractBgrPatch(frame, rect);
    if (bgr.empty()) {
        if (error) *error = @"failed to extract region pixels";
        return nil;
    }
    std::vector<double> colRatio((size_t)bgr.cols, 0.0);
    for (int x = 0; x < bgr.cols; ++x) {
        int hits = 0;
        for (int y = 0; y < bgr.rows; ++y) {
            const cv::Vec3b &p = bgr.at<cv::Vec3b>(y, x);
            if (matchRgbRules(p[2], p[1], p[0], rgbMin, rgbMax, -1, -1)) hits++;
        }
        colRatio[(size_t)x] = (double)hits / (double)bgr.rows;
    }

    struct EdgeCluster { int x; double ratio; };
    std::vector<EdgeCluster> edges;
    int x = 0;
    while (x < bgr.cols) {
        if (colRatio[(size_t)x] < minColRatio) { x++; continue; }
        int start = x;
        double bestR = colRatio[(size_t)x];
        int bestX = x;
        while (x < bgr.cols && colRatio[(size_t)x] >= minColRatio) {
            if (colRatio[(size_t)x] > bestR) { bestR = colRatio[(size_t)x]; bestX = x; }
            x++;
        }
        if (!edges.empty() && (rect.x + bestX - edges.back().x) <= 6) {
            if (bestR > edges.back().ratio) {
                edges.back() = {rect.x + bestX, bestR};
            }
        } else {
            edges.push_back({rect.x + bestX, bestR});
        }
        (void)start;
    }

    struct CardHit { int x, y, w, h, cx, cy; bool paired; double score; };
    std::vector<CardHit> cards;
    std::vector<bool> used(edges.size(), false);
    for (size_t i = 0; i < edges.size(); ++i) {
        if (used[i]) continue;
        for (size_t j = i + 1; j < edges.size(); ++j) {
            int w = edges[j].x - edges[i].x;
            if (w >= pairMinW && w <= pairMaxW) {
                used[i] = used[j] = true;
                double sc = (edges[i].ratio + edges[j].ratio) * 0.5;
                cards.push_back({edges[i].x, rect.y, w, rect.height,
                                 edges[i].x + w / 2, rect.y + rect.height / 2, true, sc});
                break;
            }
            if (w > pairMaxW) break;
        }
    }
    if (cards.empty() && singleOffset > 0) {
        for (size_t i = 0; i < edges.size(); ++i) {
            int cx = std::clamp(edges[i].x + singleOffset, rect.x, rect.x + rect.width - 1);
            int w = singleOffset * 2;
            cards.push_back({std::max(rect.x, cx - singleOffset), rect.y, w, rect.height,
                             cx, rect.y + rect.height / 2, false, edges[i].ratio * 0.6});
        }
    }
    std::sort(cards.begin(), cards.end(), [](const CardHit &a, const CardHit &b) { return a.score > b.score; });
    if ((int)cards.size() > maxResults) cards.resize((size_t)maxResults);

    NSMutableArray *outMatches = [NSMutableArray arrayWithCapacity:cards.size()];
    for (const auto &c : cards) {
        [outMatches addObject:@{
            @"x": @(c.x), @"y": @(c.y), @"width": @(c.w), @"height": @(c.h),
            @"cx": @(c.cx), @"cy": @(c.cy), @"paired": @(c.paired), @"score": @(c.score),
        }];
    }
    NSMutableArray *outEdges = [NSMutableArray arrayWithCapacity:edges.size()];
    for (const auto &e : edges) [outEdges addObject:@(e.x)];
    return @{@"mode": @"v_edges", @"matches": outMatches, @"count": @(outMatches.count), @"edges": outEdges};
}

static NSDictionary *runRingMode(const ZXCachedFrame &frame, NSDictionary *spec, NSString **error) {
    cv::Rect rect;
    if (!parseRect(spec[@"region"], frame.width, frame.height, rect, error)) return nil;
    int rMin = [spec[@"radiusMin"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"radiusMin"] intValue], 6, 120) : 26;
    int rMax = [spec[@"radiusMax"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"radiusMax"] intValue], rMin, 140) : std::max(rMin, 34);
    int rgbMin[3] = {165, 165, 175};
    int rgbMax[3] = {255, 255, 255};
    if (spec[@"rgbMin"] && spec[@"rgbMin"] != [NSNull null] && !parseRgbTriplet(spec[@"rgbMin"], rgbMin)) {
        if (error) *error = @"invalid rgbMin";
        return nil;
    }
    int maxSat = [spec[@"maxSat"] isKindOfClass:NSNumber.class] ? [spec[@"maxSat"] intValue] : 38;
    int minAngles = [spec[@"minAngles"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"minAngles"] intValue], 1, 12) : 8;
    int bezelR = [spec[@"bezelRadius"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"bezelRadius"] intValue], 4, rMax) : std::min(22, rMax);
    double maxBezelMean = [spec[@"maxBezelMean"] isKindOfClass:NSNumber.class] ? [spec[@"maxBezelMean"] doubleValue] : 105.0;
    double minInnerSat = [spec[@"minInnerSat"] isKindOfClass:NSNumber.class] ? [spec[@"minInnerSat"] doubleValue] : 35.0;
    int maxResults = [spec[@"maxResults"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"maxResults"] intValue], 1, 16) : 3;

    cv::Mat bgr = zxExtractBgrPatch(frame, rect);
    if (bgr.empty()) {
        if (error) *error = @"failed to extract region pixels";
        return nil;
    }
    constexpr int kAngles = 12;
    constexpr double kTwoPi = 6.28318530717958647692;
    double cosA[kAngles], sinA[kAngles];
    for (int k = 0; k < kAngles; ++k) {
        double rad = (kTwoPi * k) / kAngles;
        cosA[k] = std::cos(rad);
        sinA[k] = std::sin(rad);
    }

    struct RingHit { int cx, cy, r, angles, darkBezel; double score; };
    std::vector<RingHit> rawHits;
    int step = 3;
    int margin = rMax + 2;
    for (int cy = margin; cy < bgr.rows - margin; cy += step) {
        for (int cx = margin; cx < bgr.cols - margin; cx += step) {
            int brightAngles = 0;
            int bestR = (rMin + rMax) / 2;
            for (int k = 0; k < kAngles; ++k) {
                bool angleOk = false;
                for (int r = rMin; r <= rMax; r += 2) {
                    int px = cx + (int)llround(cosA[k] * r);
                    int py = cy + (int)llround(sinA[k] * r);
                    if (px < 0 || py < 0 || px >= bgr.cols || py >= bgr.rows) continue;
                    const cv::Vec3b &p = bgr.at<cv::Vec3b>(py, px);
                    if (matchRgbRules(p[2], p[1], p[0], rgbMin, rgbMax, maxSat, -1)) {
                        angleOk = true;
                        bestR = r;
                        break;
                    }
                }
                if (angleOk) brightAngles++;
            }
            if (brightAngles < minAngles) continue;

            int darkBezel = 0;
            double bezelSum = 0.0;
            for (int k = 0; k < kAngles; ++k) {
                int px = cx + (int)llround(cosA[k] * bezelR);
                int py = cy + (int)llround(sinA[k] * bezelR);
                if (px < 0 || py < 0 || px >= bgr.cols || py >= bgr.rows) continue;
                const cv::Vec3b &p = bgr.at<cv::Vec3b>(py, px);
                double luma = 0.299 * p[2] + 0.587 * p[1] + 0.114 * p[0];
                bezelSum += luma;
                if (luma <= maxBezelMean) darkBezel++;
            }
            if ((bezelSum / kAngles) > maxBezelMean) continue;

            int innerR = std::max(4, bezelR / 2);
            double satSum = 0.0;
            int satCnt = 0;
            for (int dy = -innerR; dy <= innerR; dy += 2) {
                for (int dx = -innerR; dx <= innerR; dx += 2) {
                    const cv::Vec3b &p = bgr.at<cv::Vec3b>(cy + dy, cx + dx);
                    satSum += pixelSat(p[2], p[1], p[0]);
                    satCnt++;
                }
            }
            double innerSat = satCnt > 0 ? (satSum / satCnt) : 0.0;
            if (innerSat < minInnerSat) continue;

            double score = ((double)brightAngles / kAngles) * 0.6 + ((double)darkBezel / kAngles) * 0.4;
            rawHits.push_back({rect.x + cx, rect.y + cy, bestR, brightAngles, darkBezel, score});
        }
    }

    std::sort(rawHits.begin(), rawHits.end(), [](const RingHit &a, const RingHit &b) { return a.score > b.score; });
    std::vector<RingHit> kept;
    for (const auto &cand : rawHits) {
        bool near = false;
        for (const auto &prev : kept) {
            int dx = cand.cx - prev.cx, dy = cand.cy - prev.cy;
            if (dx * dx + dy * dy <= (rMax * rMax)) { near = true; break; }
        }
        if (!near) {
            kept.push_back(cand);
            if ((int)kept.size() >= maxResults) break;
        }
    }
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:kept.size()];
    for (const auto &h : kept) {
        [out addObject:@{
            @"x": @(h.cx - h.r), @"y": @(h.cy - h.r),
            @"width": @(h.r * 2), @"height": @(h.r * 2),
            @"cx": @(h.cx), @"cy": @(h.cy),
            @"angles": @(h.angles), @"darkBezel": @(h.darkBezel), @"score": @(h.score),
        }];
    }
    return @{@"mode": @"ring", @"matches": out, @"count": @(out.count)};
}

static NSDictionary *runGridStatsMode(const ZXCachedFrame &frame, NSDictionary *spec, NSString **error) {
    NSArray *boxes = spec[@"boxes"];
    if (![boxes isKindOfClass:NSArray.class] || boxes.count == 0 || boxes.count > 64) {
        if (error) *error = @"grid_stats requires boxes array (1..64)";
        return nil;
    }
    BOOL borderOnly = [spec[@"borderOnly"] isKindOfClass:NSNumber.class] && [spec[@"borderOnly"] boolValue];
    int thickness = [spec[@"borderThickness"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"borderThickness"] intValue], 1, 32) : 3;
    int rgbMin[3] = {0, 0, 0};
    int rgbMax[3] = {255, 255, 255};
    bool hasFilter = ((spec[@"rgbMin"] != nil && spec[@"rgbMin"] != [NSNull null]) ||
                      (spec[@"rgbMax"] != nil && spec[@"rgbMax"] != [NSNull null]));
    if (spec[@"rgbMin"] && spec[@"rgbMin"] != [NSNull null] && !parseRgbTriplet(spec[@"rgbMin"], rgbMin)) {
        if (error) *error = @"invalid rgbMin";
        return nil;
    }
    if (spec[@"rgbMax"] && spec[@"rgbMax"] != [NSNull null] && !parseRgbTriplet(spec[@"rgbMax"], rgbMax)) {
        if (error) *error = @"invalid rgbMax";
        return nil;
    }
    int maxSat = [spec[@"maxSat"] isKindOfClass:NSNumber.class] ? [spec[@"maxSat"] intValue] : -1;

    NSMutableArray *stats = [NSMutableArray arrayWithCapacity:boxes.count];
    for (NSUInteger idx = 0; idx < boxes.count; ++idx) {
        cv::Rect rect;
        if (!parseRect(boxes[idx], frame.width, frame.height, rect, error)) return nil;
        cv::Mat bgr = zxExtractBgrPatch(frame, rect);
        if (bgr.empty()) continue;
        double sumR = 0, sumG = 0, sumB = 0, sumSat = 0;
        size_t cnt = 0, matched = 0;
        for (int y = 0; y < bgr.rows; ++y) {
            const cv::Vec3b *row = bgr.ptr<cv::Vec3b>(y);
            bool yBorder = (y < thickness || y >= bgr.rows - thickness);
            for (int x = 0; x < bgr.cols; ++x) {
                if (borderOnly && !yBorder && x >= thickness && x < bgr.cols - thickness) continue;
                int b = row[x][0], g = row[x][1], r = row[x][2];
                sumR += r; sumG += g; sumB += b;
                sumSat += pixelSat(r, g, b);
                if (!hasFilter || matchRgbRules(r, g, b, rgbMin, rgbMax, maxSat, -1)) matched++;
                cnt++;
            }
        }
        double denom = cnt > 0 ? (double)cnt : 1.0;
        [stats addObject:@{
            @"index": @(idx),
            @"meanRgb": @[@(sumR / denom), @(sumG / denom), @(sumB / denom)],
            @"meanSat": @(sumSat / denom),
            @"matchRatio": @((double)matched / denom),
            @"pixels": @(cnt),
        }];
    }
    return @{@"mode": @"grid_stats", @"stats": stats, @"count": @(stats.count)};
}

static NSDictionary *runRegionDiffMode(ZXSharedFrameStore *store,
                                       const ZXCachedFrame &frame,
                                       NSDictionary *spec,
                                       NSString **error) {
    cv::Rect rect;
    if (!parseRect(spec[@"region"], frame.width, frame.height, rect, error)) return nil;
    const ZXCachedFrame *other = nullptr;
    if ([spec[@"compareFrameId"] isKindOfClass:NSNumber.class]) {
        other = [store frameById:[spec[@"compareFrameId"] unsignedLongLongValue]];
    } else {
        const ZXCachedFrame *prev = [store previousFrame];
        if (prev && prev != &frame) other = prev;
    }
    if (!other || other->frame_id == 0) {
        return @{
            @"mode": @"region_diff",
            @"hasComparison": @NO,
            @"comparedFrameId": @0,
            @"meanAbsDiff": [NSNull null],
            @"changedRatio": [NSNull null],
            @"stable": [NSNull null],
        };
    }
    if (other->width != frame.width || other->height != frame.height) {
        return @{
            @"mode": @"region_diff",
            @"hasComparison": @NO,
            @"comparedFrameId": @(other->frame_id),
            @"reason": @"dimension_mismatch",
            @"meanAbsDiff": [NSNull null],
            @"changedRatio": [NSNull null],
            @"stable": @NO,
        };
    }
    int pxThresh = [spec[@"pixelThreshold"] isKindOfClass:NSNumber.class] ? std::clamp([spec[@"pixelThreshold"] intValue], 1, 255) : 12;
    double stableThresh = [spec[@"stableThreshold"] isKindOfClass:NSNumber.class] ? [spec[@"stableThreshold"] doubleValue] : 0.01;
    cv::Mat curGray = zxExtractGrayPatch(frame, rect);
    cv::Mat prevGray = zxExtractGrayPatch(*other, rect);
    if (curGray.empty() || prevGray.empty() || curGray.size() != prevGray.size()) {
        if (error) *error = @"failed to extract gray patches for region_diff";
        return nil;
    }
    cv::Mat diff;
    cv::absdiff(curGray, prevGray, diff);
    double meanAbs = cv::mean(diff)[0] / 255.0;
    size_t changed = 0;
    size_t total = (size_t)diff.rows * (size_t)diff.cols;
    for (int y = 0; y < diff.rows; ++y) {
        const uint8_t *row = diff.ptr<uint8_t>(y);
        for (int x = 0; x < diff.cols; ++x) {
            if (row[x] >= pxThresh) changed++;
        }
    }
    double changedRatio = total > 0 ? ((double)changed / (double)total) : 0.0;
    return @{
        @"mode": @"region_diff",
        @"hasComparison": @YES,
        @"comparedFrameId": @(other->frame_id),
        @"meanAbsDiff": @(meanAbs),
        @"changedRatio": @(changedRatio),
        @"changedPixels": @(changed),
        @"totalPixels": @(total),
        @"stable": @(changedRatio <= stableThresh),
    };
}

static NSDictionary *dispatchSingleMode(ZXSharedFrameStore *store,
                                        const ZXCachedFrame &frame,
                                        NSDictionary *spec,
                                        NSString **error) {
    NSString *mode = [spec[@"mode"] isKindOfClass:NSString.class] ? spec[@"mode"] : @"";
    if ([mode isEqualToString:@"points"]) return runPointsMode(frame, spec, error);
    if ([mode isEqualToString:@"multi_color"]) return runMultiColorMode(frame, spec, error);
    if ([mode isEqualToString:@"blobs"]) return runBlobsMode(frame, spec, error);
    if ([mode isEqualToString:@"v_edges"]) return runVEdgesMode(frame, spec, error);
    if ([mode isEqualToString:@"ring"]) return runRingMode(frame, spec, error);
    if ([mode isEqualToString:@"grid_stats"]) return runGridStatsMode(frame, spec, error);
    if ([mode isEqualToString:@"region_diff"]) return runRegionDiffMode(store, frame, spec, error);
    if (error) *error = [NSString stringWithFormat:@"unsupported color analyze mode: %@", mode];
    return nil;
}

} // namespace

@implementation ZXColorAnalyzeCV {
    ZXSharedFrameStore *_frameStore;
}

- (instancetype)initWithFrameStore:(ZXSharedFrameStore *)frameStore {
    if ((self = [super init])) {
        _frameStore = frameStore ?: [ZXSharedFrameStore new];
    }
    return self;
}

- (NSDictionary *)analyzeRequest:(NSDictionary *)request
                          pixels:(const uint8_t *)pixels
                           width:(uint32_t)width
                          height:(uint32_t)height
                          isBGRA:(BOOL)isBGRA {
    if (![request isKindOfClass:NSDictionary.class]) {
        return @{@"error": @"invalid color analyze request"};
    }
    NSString *frameErr = nil;
    const ZXCachedFrame *activeFrame = [_frameStore resolveFrameForRequest:request
                                                                    pixels:pixels
                                                                     width:width
                                                                    height:height
                                                                    isBGRA:isBGRA
                                                               defaultLazy:YES
                                                                     error:&frameErr];
    if (!activeFrame) {
        return @{@"error": frameErr ?: @"screen bitmap unavailable"};
    }

    NSMutableDictionary *response = [@{
        @"ok": @YES,
        @"frameId": @(activeFrame->frame_id),
        @"orientation": @(activeFrame->orientation),
        @"width": @(activeFrame->width),
        @"height": @(activeFrame->height),
    } mutableCopy];

    NSArray *items = [request[@"items"] isKindOfClass:NSArray.class] ? request[@"items"] : nil;
    if (items) {
        if (items.count == 0 || items.count > 16) {
            return @{@"error": @"items must contain 1..16 color analyze queries"};
        }
        NSMutableArray *results = [NSMutableArray arrayWithCapacity:items.count];
        for (id entry in items) {
            if (![entry isKindOfClass:NSDictionary.class]) {
                return @{@"error": @"each items entry must be a dictionary"};
            }
            NSString *itemErr = nil;
            NSDictionary *res = dispatchSingleMode(_frameStore, *activeFrame, (NSDictionary *)entry, &itemErr);
            if (!res) return @{@"error": itemErr ?: @"color analyze item failed"};
            [results addObject:res];
        }
        response[@"results"] = results;
    } else {
        NSString *itemErr = nil;
        NSDictionary *res = dispatchSingleMode(_frameStore, *activeFrame, request, &itemErr);
        if (!res) return @{@"error": itemErr ?: @"color analyze failed"};
        [response addEntriesFromDictionary:res];
    }

    if ([request[@"includeFrameDiff"] isKindOfClass:NSNumber.class] && [request[@"includeFrameDiff"] boolValue]) {
        const ZXCachedFrame *cur = [_frameStore currentFrame];
        const ZXCachedFrame *prev = [_frameStore previousFrame];
        if (activeFrame == cur && prev && prev->width == activeFrame->width && prev->height == activeFrame->height) {
            cv::Rect full(0, 0, activeFrame->width, activeFrame->height);
            cv::Mat cG = zxExtractGrayPatch(*activeFrame, full);
            cv::Mat pG = zxExtractGrayPatch(*prev, full);
            if (!cG.empty() && !pG.empty() && cG.size() == pG.size()) {
                cv::Mat diff;
                cv::absdiff(cG, pG, diff);
                response[@"frameDiff"] = @(cv::mean(diff)[0] / 255.0);
            } else {
                response[@"frameDiff"] = [NSNull null];
            }
        } else {
            response[@"frameDiff"] = [NSNull null];
        }
    }
    return response;
}

@end
