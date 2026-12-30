#import "MaskedTemplateMatch.h"
#import "PaddleOCRBridge.h"
#import "Screen.h"
#import "SocketServer.h"
#import <Accelerate/Accelerate.h>
#import <UIKit/UIKit.h>
#import <math.h>
#import <stdlib.h>
#import <unistd.h>

static void zxFreeVImageBuffer(void *info, const void *data, size_t size) {
    (void)info; (void)size;
    free((void *)data);
}

CGImageRef zxCreateOrientedCGImageVImage(CGImageRef src, int screenOrientation) {
    if (!src) return NULL;
    if (screenOrientation != 2 && screenOrientation != 3 && screenOrientation != 4) {
        CGImageRetain(src);
        return src;
    }
    size_t srcW = CGImageGetWidth(src);
    size_t srcH = CGImageGetHeight(src);
    if (srcW == 0 || srcH == 0 || srcW > 8192 || srcH > 8192) {
        CGImageRetain(src);
        return src;
    }
    uint8_t rotConst = kRotate180DegreesClockwise;
    BOOL swapWH = NO;
    if (screenOrientation == 3) {
        // Home on right -> 90 deg CCW (matches UIImageOrientationLeft & cv::ROTATE_90_COUNTERCLOCKWISE)
        rotConst = kRotate90DegreesCounterClockwise;
        swapWH = YES;
    } else if (screenOrientation == 4) {
        // Home on left -> 90 deg CW (matches UIImageOrientationRight & cv::ROTATE_90_CLOCKWISE)
        rotConst = kRotate90DegreesClockwise;
        swapWH = YES;
    }
    size_t dstW = swapWH ? srcH : srcW;
    size_t dstH = swapWH ? srcW : srcH;
    size_t dstRowBytes = dstW * 4ULL;
    size_t dstTotalBytes = dstRowBytes * dstH;

    // Fast lossless path: permute raw 32-bit pixels directly with vImage (zero interpolation, zero color drift).
    if (CGImageGetBitsPerPixel(src) == 32 && CGImageGetBitsPerComponent(src) == 8) {
        CGDataProviderRef provider = CGImageGetDataProvider(src);
        CFDataRef rawData = provider ? CGDataProviderCopyData(provider) : NULL;
        size_t srcRowBytes = CGImageGetBytesPerRow(src);
        if (rawData && CFDataGetLength(rawData) >= (CFIndex)(srcRowBytes * srcH) && srcRowBytes >= srcW * 4ULL) {
            uint8_t *dstBytes = (uint8_t *)malloc(dstTotalBytes);
            if (dstBytes) {
                vImage_Buffer srcBuf = { (void *)CFDataGetBytePtr(rawData), (vImagePixelCount)srcH, (vImagePixelCount)srcW, srcRowBytes };
                vImage_Buffer dstBuf = { dstBytes, (vImagePixelCount)dstH, (vImagePixelCount)dstW, dstRowBytes };
                uint8_t bg[4] = {0, 0, 0, 255};
                vImage_Error err = vImageRotate90_ARGB8888(&srcBuf, &dstBuf, rotConst, bg, kvImageNoFlags);
                CFRelease(rawData);
                if (err == kvImageNoError) {
                    CGDataProviderRef outProvider = CGDataProviderCreateWithData(NULL, dstBytes, dstTotalBytes, zxFreeVImageBuffer);
                    if (outProvider) {
                        CGColorSpaceRef cs = CGImageGetColorSpace(src);
                        CGColorSpaceRef fallbackCS = cs ? NULL : CGColorSpaceCreateDeviceRGB();
                        CGImageRef outImg = CGImageCreate(dstW, dstH, 8, 32, dstRowBytes,
                                                          cs ?: fallbackCS,
                                                          CGImageGetBitmapInfo(src),
                                                          outProvider, NULL, false, kCGRenderingIntentDefault);
                        if (fallbackCS) CGColorSpaceRelease(fallbackCS);
                        CGDataProviderRelease(outProvider);
                        if (outImg) return outImg;
                    }
                    if (!outProvider) free(dstBytes);
                } else {
                    free(dstBytes);
                }
            } else {
                CFRelease(rawData);
            }
        } else if (rawData) {
            CFRelease(rawData);
        }
    }

    // Fallback for non-32bpp CGImage: unpack 1:1 with kCGInterpolationNone then vImage rotate.
    size_t srcRowBytes = srcW * 4ULL;
    uint8_t *srcBytes = (uint8_t *)malloc(srcRowBytes * srcH);
    uint8_t *dstBytes = (uint8_t *)malloc(dstTotalBytes);
    if (!srcBytes || !dstBytes) {
        free(srcBytes);
        free(dstBytes);
        CGImageRetain(src);
        return src;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bi = (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGContextRef ctx = CGBitmapContextCreate(srcBytes, srcW, srcH, 8, srcRowBytes, cs, bi);
    if (!ctx) {
        CGColorSpaceRelease(cs);
        free(srcBytes);
        free(dstBytes);
        CGImageRetain(src);
        return src;
    }
    CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
    CGContextDrawImage(ctx, CGRectMake(0, 0, (CGFloat)srcW, (CGFloat)srcH), src);
    CGContextRelease(ctx);

    vImage_Buffer srcBuf = { srcBytes, (vImagePixelCount)srcH, (vImagePixelCount)srcW, srcRowBytes };
    vImage_Buffer dstBuf = { dstBytes, (vImagePixelCount)dstH, (vImagePixelCount)dstW, dstRowBytes };
    uint8_t bg[4] = {0, 0, 0, 255};
    vImage_Error err = vImageRotate90_ARGB8888(&srcBuf, &dstBuf, rotConst, bg, kvImageNoFlags);
    free(srcBytes);
    if (err != kvImageNoError) {
        CGColorSpaceRelease(cs);
        free(dstBytes);
        CGImageRetain(src);
        return src;
    }
    CGDataProviderRef outProvider = CGDataProviderCreateWithData(NULL, dstBytes, dstTotalBytes, zxFreeVImageBuffer);
    CGImageRef outImg = outProvider ? CGImageCreate(dstW, dstH, 8, 32, dstRowBytes, cs, bi,
                                                    outProvider, NULL, false, kCGRenderingIntentDefault) : NULL;
    CGColorSpaceRelease(cs);
    if (outProvider) CGDataProviderRelease(outProvider);
    else free(dstBytes);
    if (outImg) return outImg;
    CGImageRetain(src);
    return src;
}

static NSError *zxMatchError(NSString *message) {
    return [NSError errorWithDomain:@"IOS-SFP.Match" code:1
                           userInfo:@{NSLocalizedDescriptionKey:message}];
}

// Decode both images into the same top-left-origin RGBA bitmap convention.
static unsigned char *zxRGBA(CGImageRef image, size_t *width, size_t *height) {
    *width = CGImageGetWidth(image);
    *height = CGImageGetHeight(image);
    if (!*width || !*height || *width > 8192 || *height > 8192) return NULL;
    unsigned char *pixels = (unsigned char *)calloc(*width * *height, 4);
    if (!pixels) return NULL;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef bitmap = CGBitmapContextCreate(pixels, *width, *height, 8, *width * 4,
                                                space, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!bitmap) { free(pixels); return NULL; }
    CGContextDrawImage(bitmap, CGRectMake(0, 0, *width, *height), image);
    CGContextRelease(bitmap);
    return pixels;
}

// Convert top-left RGBA bitmap into BT.601 luminance (matches OpenCV COLOR_RGB2GRAY).
static unsigned char *zxGray(const unsigned char *rgba, size_t count, BOOL unpremultiply) {
    unsigned char *luma = (unsigned char *)malloc(count);
    if (!luma) return NULL;
    for (size_t p = 0; p < count; p++) {
        size_t i = p * 4;
        double r = rgba[i], g = rgba[i + 1], b = rgba[i + 2];
        if (unpremultiply) {
            unsigned char alpha = rgba[i + 3];
            if (alpha > 0 && alpha < 255) {
                double inv = 255.0 / alpha;
                r = MIN(255.0, r * inv);
                g = MIN(255.0, g * inv);
                b = MIN(255.0, b * inv);
            }
        }
        long y = llround(0.299 * r + 0.587 * g + 0.114 * b);
        luma[p] = (unsigned char)(y < 0 ? 0 : (y > 255 ? 255 : y));
    }
    return luma;
}

static BOOL zxOverlap(NSDictionary *a, NSDictionary *b) {
    double x = MAX([a[@"x"] doubleValue], [b[@"x"] doubleValue]);
    double y = MAX([a[@"y"] doubleValue], [b[@"y"] doubleValue]);
    double r = MIN([a[@"x"] doubleValue] + [a[@"width"] doubleValue],
                   [b[@"x"] doubleValue] + [b[@"width"] doubleValue]);
    double bottom = MIN([a[@"y"] doubleValue] + [a[@"height"] doubleValue],
                        [b[@"y"] doubleValue] + [b[@"height"] doubleValue]);
    double intersection = MAX(0, r - x) * MAX(0, bottom - y);
    double small = MIN([a[@"width"] doubleValue] * [a[@"height"] doubleValue],
                       [b[@"width"] doubleValue] * [b[@"height"] doubleValue]);
    return small > 0 && intersection / small > .45;
}

static unsigned char *zxCaptureScreenRGBA(NSString *snapshotPath, size_t *outW, size_t *outH, NSError **error) {
    UIImage *snapshot = snapshotPath ? [UIImage imageWithContentsOfFile:snapshotPath] : nil;
    if (snapshotPath && !snapshot.CGImage) {
        if (error) *error = zxMatchError(@"snapshot decode failed");
        return NULL;
    }
    CGImageRef screenshot = snapshotPath ? CGImageRetain(snapshot.CGImage) : [Screen createScreenShotCGImageRef];
    if (!screenshot) {
        if (error) *error = zxMatchError(@"screen capture failed");
        return NULL;
    }
    int orientation = snapshotPath ? 1 : [Screen getScreenOrientation];
    UIImageOrientation turn = orientation == 4 ? UIImageOrientationRight :
                              orientation == 3 ? UIImageOrientationLeft :
                              orientation == 2 ? UIImageOrientationDown : UIImageOrientationUp;
    UIImage *image = [UIImage imageWithCGImage:screenshot scale:1 orientation:turn];
    CGImageRelease(screenshot);
    if (turn != UIImageOrientationUp) {
        CGSize size = CGSizeMake(CGImageGetWidth(image.CGImage), CGImageGetHeight(image.CGImage));
        if (turn == UIImageOrientationLeft || turn == UIImageOrientationRight) size = CGSizeMake(size.height, size.width);
        UIGraphicsBeginImageContextWithOptions(size, YES, 1);
        [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
        image = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    }
    size_t sw = 0, sh = 0;
    unsigned char *screen = image.CGImage ? zxRGBA(image.CGImage, &sw, &sh) : NULL;
    if (!screen) {
        if (error) *error = zxMatchError(@"screen bitmap unavailable");
        return NULL;
    }
    *outW = sw;
    *outH = sh;
    return screen;
}

static BOOL zxCaptureScreenIntoBuffer(NSString *snapshotPath,
                                      NSString *orientationMode,
                                      int *outOrientation,
                                      uint8_t *dest,
                                      size_t capacity,
                                      uint32_t *outW,
                                      uint32_t *outH,
                                      ZXMatchPixelFormat *outFmt,
                                      NSString **outError) {
    if (!snapshotPath) {
        size_t bw = 0, bh = 0;
        int capturedOrient = 1;
        if (orientationMode.length) {
            if ([Screen capturePhysicalBGRAInto:dest capacity:capacity width:&bw height:&bh
                                orientationMode:orientationMode outOrientation:&capturedOrient]) {
                *outW = (uint32_t)bw;
                *outH = (uint32_t)bh;
                *outFmt = ZXMatchPixelFormatBGRA;
                if (outOrientation) *outOrientation = capturedOrient;
                return YES;
            }
        } else {
            if ([Screen capturePortraitBGRAInto:dest capacity:capacity width:&bw height:&bh]) {
                *outW = (uint32_t)bw;
                *outH = (uint32_t)bh;
                *outFmt = ZXMatchPixelFormatBGRA;
                if (outOrientation) *outOrientation = 1;
                return YES;
            }
            if ([Screen capturePhysicalBGRAInto:dest capacity:capacity width:&bw height:&bh
                                orientationMode:@"auto" outOrientation:&capturedOrient]) {
                *outW = (uint32_t)bw;
                *outH = (uint32_t)bh;
                *outFmt = ZXMatchPixelFormatBGRA;
                if (outOrientation) *outOrientation = capturedOrient;
                return YES;
            }
        }
    }
    NSError *capErr = nil;
    size_t sw = 0, sh = 0;
    unsigned char *screen = zxCaptureScreenRGBA(snapshotPath, &sw, &sh, &capErr);
    if (!screen) {
        if (outError) *outError = capErr.localizedDescription ?: @"screen capture failed";
        return NO;
    }
    size_t bytes = sw * sh * 4ULL;
    if (bytes > capacity) {
        free(screen);
        if (outError) *outError = @"screen frame exceeds shared buffer capacity";
        return NO;
    }
    memcpy(dest, screen, bytes);
    free(screen);
    *outW = (uint32_t)sw;
    *outH = (uint32_t)sh;
    *outFmt = ZXMatchPixelFormatRGBA;
    if (outOrientation) *outOrientation = snapshotPath ? 1 : [Screen getCachedScreenOrientation];
    return YES;
}

NSData *zxSharedFrameWorkerQuery(NSDictionary *request, NSString *action, double timeout, NSError **error) {
    if (![request isKindOfClass:[NSDictionary class]]) {
        if (error) *error = zxMatchError(@"invalid worker frame request");
        return nil;
    }
    BOOL hasFrameId = [request[@"frameId"] isKindOfClass:[NSNumber class]] &&
                      [request[@"frameId"] unsignedLongLongValue] > 0;
    NSString *captureSlot = [request[@"captureSlot"] isKindOfClass:[NSString class]] ? request[@"captureSlot"] : nil;
    NSString *snapshotPath = [request[@"screenshot"] isKindOfClass:[NSString class]] ? request[@"screenshot"] : nil;
    NSString *orientationMode = @"auto";
    id omVal = request[@"orientationMode"];
    if (omVal && omVal != [NSNull null]) {
        if (![omVal isKindOfClass:[NSString class]] ||
            ![@[@"auto", @"portrait_fast", @"raw"] containsObject:omVal]) {
            if (error) *error = zxMatchError(@"orientationMode must be auto, portrait_fast, or raw");
            return nil;
        }
        orientationMode = (NSString *)omVal;
    }
    BOOL reuseCached = (hasFrameId || [captureSlot isEqualToString:@"prev"]) && !snapshotPath &&
                       ![captureSlot isEqualToString:@"cur"];

    NSMutableDictionary *wireRequest = [request mutableCopy];
    if (action.length) {
        wireRequest[@"action"] = action;
    }
    int targetOrientation = 1;
    if (!reuseCached && !snapshotPath) {
        if ([orientationMode isEqualToString:@"raw"] || [orientationMode isEqualToString:@"portrait_fast"]) {
            targetOrientation = 1;
        } else {
            targetOrientation = [Screen getCachedScreenOrientation];
            if (targetOrientation < 1 || targetOrientation > 4) targetOrientation = 1;
        }
        wireRequest[@"frameOrientation"] = @(targetOrientation);
    }

    __block int actualOrientation = targetOrientation;
    NSString *workerError = nil;
    NSDictionary *result = [[ZXPaddleOCRBridge sharedBridge]
        sendWorkerFrameRequest:wireRequest
                   captureSlot:!reuseCached
                  fillFrameBuf:^BOOL(uint8_t *buffer, size_t capacity,
                                     uint32_t *outW, uint32_t *outH,
                                     ZXMatchPixelFormat *outFmt,
                                     NSString **fillErr) {
                      return zxCaptureScreenIntoBuffer(snapshotPath, orientationMode, &actualOrientation,
                                                       buffer, capacity, outW, outH, outFmt, fillErr);
                  }
                       timeout:(timeout > 0 ? timeout : 20.0)
                         error:&workerError];
    if (!result) {
        if (error) *error = zxMatchError(workerError ?: @"worker frame request failed");
        return nil;
    }
    if (!result[@"orientation"]) {
        NSMutableDictionary *mutableRes = [result mutableCopy];
        mutableRes[@"orientation"] = @(actualOrientation);
        result = mutableRes;
    }
    return [NSJSONSerialization dataWithJSONObject:result options:0 error:error];
}

NSData *zxWaitRegionChange(NSDictionary *request, NSError **error) {
    if (![request isKindOfClass:[NSDictionary class]]) {
        if (error) *error = zxMatchError(@"invalid wait_region_change request");
        return nil;
    }
    double intervalMs = [request[@"intervalMs"] isKindOfClass:[NSNumber class]] ? [request[@"intervalMs"] doubleValue] : 300.0;
    double timeoutMs = [request[@"timeoutMs"] isKindOfClass:[NSNumber class]] ? [request[@"timeoutMs"] doubleValue] : 12000.0;
    int pxThresh = [request[@"pixelThreshold"] isKindOfClass:[NSNumber class]] ? [request[@"pixelThreshold"] intValue] : 24;
    double changedRatioThresh = [request[@"changedRatioThreshold"] isKindOfClass:[NSNumber class]]
        ? [request[@"changedRatioThreshold"] doubleValue] : 0.03;
    if (!isfinite(intervalMs) || intervalMs < 50.0) intervalMs = 50.0;
    if (intervalMs > 5000.0) intervalMs = 5000.0;
    if (!isfinite(timeoutMs) || timeoutMs < 100.0) timeoutMs = 100.0;
    if (timeoutMs > 60000.0) timeoutMs = 60000.0;
    if (pxThresh < 1) pxThresh = 1;
    if (pxThresh > 255) pxThresh = 255;
    if (!isfinite(changedRatioThresh) || changedRatioThresh < 0.0) changedRatioThresh = 0.0;
    if (changedRatioThresh > 1.0) changedRatioThresh = 1.0;

    NSMutableDictionary *diffReq = [@{
        @"mode": @"region_diff",
        @"pixelThreshold": @(pxThresh),
        @"stableThreshold": @(changedRatioThresh),
    } mutableCopy];
    if (request[@"region"] && request[@"region"] != [NSNull null]) diffReq[@"region"] = request[@"region"];
    if (request[@"orientationMode"] && request[@"orientationMode"] != [NSNull null]) diffReq[@"orientationMode"] = request[@"orientationMode"];
    if ([request[@"binaryThresh"] isKindOfClass:[NSNumber class]]) diffReq[@"binaryThresh"] = request[@"binaryThresh"];

    ZXSocketClientClosedCheck clientClosed = zxSocketCurrentRequestClosedCheck();
    CFAbsoluteTime tStart = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime deadline = tStart + (timeoutMs / 1000.0);

    // Capture initial baseline frame into worker cur slot (lock released immediately after call).
    NSError *baseErr = nil;
    NSData *baseData = zxSharedFrameWorkerQuery(diffReq, @"color_analyze", 10.0, &baseErr);
    if (!baseData) {
        if (error) *error = baseErr ?: zxMatchError(@"wait_region_change baseline capture failed");
        return nil;
    }
    NSDictionary *lastRes = [NSJSONSerialization JSONObjectWithData:baseData options:0 error:nil];
    NSUInteger checks = 0;
    BOOL changed = NO;
    double lastRatio = 0.0;

    while (CFAbsoluteTimeGetCurrent() < deadline) {
        if (clientClosed && clientClosed()) {
            if (error) *error = zxMatchError(@"client disconnected");
            return nil;
        }
        // Sleep in short slices without holding any worker lock so concurrent requests are never blocked.
        double remainingMs = (deadline - CFAbsoluteTimeGetCurrent()) * 1000.0;
        double waitMs = fmin(intervalMs, fmax(0.0, remainingMs));
        while (waitMs > 0.0) {
            if (clientClosed && clientClosed()) {
                if (error) *error = zxMatchError(@"client disconnected");
                return nil;
            }
            double sliceMs = fmin(waitMs, 50.0);
            usleep((useconds_t)(sliceMs * 1000.0));
            waitMs -= sliceMs;
        }
        NSError *tickErr = nil;
        NSData *tickData = zxSharedFrameWorkerQuery(diffReq, @"color_analyze", 10.0, &tickErr);
        if (!tickData) {
            if (error) *error = tickErr ?: zxMatchError(@"wait_region_change poll failed");
            return nil;
        }
        checks++;
        NSDictionary *parsed = [NSJSONSerialization JSONObjectWithData:tickData options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) {
            lastRes = parsed;
            if ([parsed[@"hasComparison"] boolValue] && [parsed[@"changedRatio"] isKindOfClass:[NSNumber class]]) {
                lastRatio = [parsed[@"changedRatio"] doubleValue];
                if (lastRatio >= changedRatioThresh) {
                    changed = YES;
                    break;
                }
            }
        }
    }

    double elapsedMs = (CFAbsoluteTimeGetCurrent() - tStart) * 1000.0;
    NSMutableDictionary *out = [@{
        @"ok": @YES,
        @"mode": @"wait_region_change",
        @"changed": @(changed),
        @"elapsedMs": @(elapsedMs),
        @"checks": @(checks),
        @"changedRatio": @(lastRatio),
    } mutableCopy];
    if ([lastRes isKindOfClass:[NSDictionary class]]) {
        if (lastRes[@"frameId"]) out[@"frameId"] = lastRes[@"frameId"];
        if (lastRes[@"orientation"]) out[@"orientation"] = lastRes[@"orientation"];
        if (lastRes[@"width"]) out[@"width"] = lastRes[@"width"];
        if (lastRes[@"height"]) out[@"height"] = lastRes[@"height"];
        if (lastRes[@"meanAbsDiff"]) out[@"meanAbsDiff"] = lastRes[@"meanAbsDiff"];
    }
    return [NSJSONSerialization dataWithJSONObject:out options:0 error:error];
}

static NSData *zxMaskedTemplateMatchesOpenCV(NSDictionary *request, NSError **error) {
    BOOL hasFrameId = [request[@"frameId"] isKindOfClass:[NSNumber class]] &&
                      [request[@"frameId"] unsignedLongLongValue] > 0;
    NSString *captureSlot = [request[@"captureSlot"] isKindOfClass:[NSString class]] ? request[@"captureSlot"] : nil;
    NSString *snapshotPath = [request[@"screenshot"] isKindOfClass:[NSString class]] ? request[@"screenshot"] : nil;
    NSString *orientationMode = nil;
    id omVal = request[@"orientationMode"];
    if (omVal && omVal != [NSNull null]) {
        if (![omVal isKindOfClass:[NSString class]] ||
            ![@[@"auto", @"portrait_fast", @"raw"] containsObject:omVal]) {
            if (error) *error = zxMatchError(@"orientationMode must be auto, portrait_fast, or raw");
            return nil;
        }
        orientationMode = (NSString *)omVal;
    }
    BOOL reuseCached = (hasFrameId || [captureSlot isEqualToString:@"prev"]) && !snapshotPath &&
                       ![captureSlot isEqualToString:@"cur"];

    NSMutableDictionary *wireRequest = [request mutableCopy];
    int targetOrientation = 1;
    if (!reuseCached && !snapshotPath) {
        if ([orientationMode isEqualToString:@"raw"] || [orientationMode isEqualToString:@"portrait_fast"]) {
            targetOrientation = 1;
        } else {
            targetOrientation = [Screen getCachedScreenOrientation];
            if (targetOrientation < 1 || targetOrientation > 4) targetOrientation = 1;
        }
        wireRequest[@"frameOrientation"] = @(targetOrientation);
    }

    __block int actualOrientation = targetOrientation;
    NSString *workerError = nil;
    NSDictionary *result = [[ZXPaddleOCRBridge sharedBridge]
        matchTemplatesRequest:wireRequest
                  captureSlot:!reuseCached
                 fillFrameBuf:^BOOL(uint8_t *buffer, size_t capacity,
                                    uint32_t *outW, uint32_t *outH,
                                    ZXMatchPixelFormat *outFmt,
                                    NSString **fillErr) {
                     return zxCaptureScreenIntoBuffer(snapshotPath, orientationMode, &actualOrientation,
                                                      buffer, capacity, outW, outH, outFmt, fillErr);
                 }
                        error:&workerError];
    if (!result) {
        if (error) *error = zxMatchError(workerError ?: @"opencv template match failed");
        return nil;
    }
    if (!result[@"orientation"]) {
        NSMutableDictionary *mutableRes = [result mutableCopy];
        mutableRes[@"orientation"] = @(actualOrientation);
        result = mutableRes;
    }
    return [NSJSONSerialization dataWithJSONObject:result options:0 error:error];
}

NSData *zxMaskedTemplateMatches(NSDictionary *request, NSError **error) {
    if (![request isKindOfClass:[NSDictionary class]]) {
        if (error) *error = zxMatchError(@"invalid template match request");
        return nil;
    }
    id engineValue = request[@"engine"];
    NSString *engine = @"opencv";
    if (engineValue && engineValue != [NSNull null]) {
        if (![engineValue isKindOfClass:[NSString class]]) {
            if (error) *error = zxMatchError(@"engine must be opencv or legacy_ssd");
            return nil;
        }
        engine = engineValue;
        if (![engine isEqualToString:@"opencv"] && ![engine isEqualToString:@"legacy_ssd"]) {
            if (error) *error = zxMatchError(@"engine must be opencv or legacy_ssd");
            return nil;
        }
    }
    if ([engine isEqualToString:@"opencv"]) {
        NSError *cvError = nil;
        NSData *cvData = zxMaskedTemplateMatchesOpenCV(request, &cvError);
        if (cvData) return cvData;
        NSString *msg = cvError.localizedDescription ?: @"";
        // Only fall back to legacy_ssd when worker binary is absent and caller did not request OpenCV-only features.
        BOOL canFallback = [msg hasPrefix:@"MATCH_WORKER_MISSING"] &&
                           ![request[@"items"] isKindOfClass:[NSArray class]] &&
                           !request[@"frameId"] && !request[@"captureSlot"];
        if (!canFallback) {
            if (error) *error = cvError ?: zxMatchError(@"opencv template match failed");
            return nil;
        }
    }

    if (![request[@"templates"] isKindOfClass:[NSArray class]] ||
        [request[@"templates"] count] == 0 || [request[@"templates"] count] > 12) {
        if (error) *error = zxMatchError(@"templates must contain 1..12 image paths");
        return nil;
    }
    NSArray *roi = request[@"region"];
    if (roi && (![roi isKindOfClass:[NSArray class]] || roi.count != 4)) {
        if (error) *error = zxMatchError(@"region must be [x,y,width,height]");
        return nil;
    }
    double threshold = request[@"threshold"] ? [request[@"threshold"] doubleValue] : .85;
    int limit = request[@"maxResults"] ? [request[@"maxResults"] intValue] : 30;
    int steps = request[@"steps"] ? [request[@"steps"] intValue] : 1;
    double minScale = request[@"minScale"] ? [request[@"minScale"] doubleValue] : 1;
    double maxScale = request[@"maxScale"] ? [request[@"maxScale"] doubleValue] : 1;
    BOOL gray = NO;
    id grayValue = request[@"gray"];
    if (grayValue && grayValue != [NSNull null]) {
        if (![grayValue isKindOfClass:[NSNumber class]]) {
            if (error) *error = zxMatchError(@"gray must be boolean");
            return nil;
        }
        gray = [grayValue boolValue];
    }
    if (!isfinite(threshold) || threshold <= 0 || threshold > 1 || limit < 1 || limit > 100 ||
        steps < 1 || steps > 9 || !isfinite(minScale) || !isfinite(maxScale) ||
        minScale < .25 || maxScale > 3 || minScale > maxScale) {
        if (error) *error = zxMatchError(@"invalid threshold, scales or maxResults");
        return nil;
    }
    NSString *snapshotPath = request[@"screenshot"];
    UIImage *snapshot = snapshotPath ? [UIImage imageWithContentsOfFile:snapshotPath] : nil;
    if (snapshotPath && !snapshot.CGImage) { if (error) *error = zxMatchError(@"snapshot decode failed"); return nil; }
    CGImageRef screenshot = snapshotPath ? CGImageRetain(snapshot.CGImage) : [Screen createScreenShotCGImageRef];
    if (!screenshot) { if (error) *error = zxMatchError(@"screen capture failed"); return nil; }
    int orientation = snapshotPath ? 1 : [Screen getScreenOrientation];
    UIImageOrientation turn = orientation == 4 ? UIImageOrientationRight :
                              orientation == 3 ? UIImageOrientationLeft :
                              orientation == 2 ? UIImageOrientationDown : UIImageOrientationUp;
    UIImage *image = [UIImage imageWithCGImage:screenshot scale:1 orientation:turn];
    CGImageRelease(screenshot);
    if (turn != UIImageOrientationUp) {
        CGSize size = CGSizeMake(CGImageGetWidth(image.CGImage), CGImageGetHeight(image.CGImage));
        if (turn == UIImageOrientationLeft || turn == UIImageOrientationRight) size = CGSizeMake(size.height, size.width);
        UIGraphicsBeginImageContextWithOptions(size, YES, 1);
        [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
        image = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    }
    size_t sw = 0, sh = 0;
    unsigned char *screen = image.CGImage ? zxRGBA(image.CGImage, &sw, &sh) : NULL;
    if (!screen) { if (error) *error = zxMatchError(@"screen bitmap unavailable"); return nil; }
    unsigned char *screenGray = gray ? zxGray(screen, sw * sh, NO) : NULL;
    if (gray && !screenGray) { free(screen); if (error) *error = zxMatchError(@"screen gray bitmap unavailable"); return nil; }
    int left = 0, top = 0, right = (int)sw, bottom = (int)sh;
    if (roi) {
        for (id value in roi) if (![value isKindOfClass:[NSNumber class]] || !isfinite([value doubleValue])) {
            free(screenGray); free(screen); if (error) *error = zxMatchError(@"region contains a non-number"); return nil;
        }
        left = MAX(0, [roi[0] intValue]); top = MAX(0, [roi[1] intValue]);
        right = MIN((int)sw, left + [roi[2] intValue]);
        bottom = MIN((int)sh, top + [roi[3] intValue]);
        if (left >= right || top >= bottom) { free(screenGray); free(screen); if (error) *error = zxMatchError(@"region is empty"); return nil; }
    }
    NSMutableArray *matches = [NSMutableArray array];
    NSArray *masks = request[@"masks"];
    if (masks && (![masks isKindOfClass:[NSArray class]] || masks.count != [request[@"templates"] count])) {
        if (error) *error = zxMatchError(@"masks must match templates count");
        free(screenGray); free(screen); return nil;
    }
    NSUInteger index = 0;
    for (id entry in request[@"templates"]) {
        if (![entry isKindOfClass:[NSString class]] || ![entry length] || ![[NSFileManager defaultManager] fileExistsAtPath:entry]) {
            free(screenGray); free(screen); if (error) *error = zxMatchError(@"template path does not exist"); return nil;
        }
        UIImage *original = [UIImage imageWithContentsOfFile:entry];
        if (!original.CGImage) { free(screenGray); free(screen); if (error) *error = zxMatchError(@"template decode failed"); return nil; }
        for (int step = 0; step < steps; step++) {
            double factor = steps == 1 ? minScale : minScale + (maxScale - minScale) * step / (steps - 1);
            size_t width = (size_t)llround(CGImageGetWidth(original.CGImage) * factor);
            size_t height = (size_t)llround(CGImageGetHeight(original.CGImage) * factor);
            if (width < 2 || height < 2 || width > 1024 || height > 1024 || width > right - left || height > bottom - top) continue;
            UIImage *scaled = original;
            if (fabs(factor - 1) > .0001) {
                UIGraphicsBeginImageContextWithOptions(CGSizeMake(width, height), NO, 1);
                [original drawInRect:CGRectMake(0, 0, width, height)];
                scaled = UIGraphicsGetImageFromCurrentImageContext();
                UIGraphicsEndImageContext();
            }
            size_t tw = 0, th = 0;
            unsigned char *pattern = zxRGBA(scaled.CGImage, &tw, &th);
            if (!pattern) continue;
            unsigned char *mask = NULL;
            size_t mw = 0, mh = 0;
            id maskEntry = masks ? masks[index] : nil;
            if (maskEntry && maskEntry != [NSNull null]) {
                if (![maskEntry isKindOfClass:[NSString class]] || ![[NSFileManager defaultManager] fileExistsAtPath:maskEntry]) {
                    free(pattern); free(screenGray); free(screen); if (error) *error = zxMatchError(@"mask path does not exist"); return nil;
                }
                UIImage *maskImage = [UIImage imageWithContentsOfFile:maskEntry];
                if (!maskImage.CGImage || CGImageGetWidth(maskImage.CGImage) != CGImageGetWidth(original.CGImage) ||
                    CGImageGetHeight(maskImage.CGImage) != CGImageGetHeight(original.CGImage)) {
                    free(pattern); free(screenGray); free(screen); if (error) *error = zxMatchError(@"mask dimensions differ from template"); return nil;
                }
                if (fabs(factor - 1) > .0001) {
                    UIGraphicsBeginImageContextWithOptions(CGSizeMake(width, height), NO, 1);
                    [maskImage drawInRect:CGRectMake(0, 0, width, height)];
                    maskImage = UIGraphicsGetImageFromCurrentImageContext();
                    UIGraphicsEndImageContext();
                }
                mask = zxRGBA(maskImage.CGImage, &mw, &mh);
                if (!mask || mw != tw || mh != th) {
                    free(mask); free(pattern); free(screenGray); free(screen); if (error) *error = zxMatchError(@"mask decode failed"); return nil;
                }
            }
            // Standard PNG alpha: opaque pixels participate, transparent pixels do not.
            size_t active = 0;
            for (size_t p = 0; p < tw * th; p++) {
                unsigned char alpha = mask ? mask[p * 4 + 3] : pattern[p * 4 + 3];
                if (alpha == 255) active++;
            }
            if (!active) { free(mask); free(pattern); continue; }
            unsigned char *patternGray = gray ? zxGray(pattern, tw * th, YES) : NULL;
            if (gray && !patternGray) { free(mask); free(pattern); continue; }
            double channels = gray ? 1.0 : 3.0;
            double budget = (1 - threshold) * (1 - threshold) * 255 * 255 * channels * active;
            for (int y = top; y + (int)th <= bottom; y++) {
                for (int x = left; x + (int)tw <= right; x++) {
                    double squared = 0;
                    if (gray) {
                        for (size_t yy = 0; yy < th && squared <= budget; yy++) {
                            size_t target = ((size_t)y + yy) * sw + (size_t)x;
                            size_t source = yy * tw;
                            for (size_t xx = 0; xx < tw; xx++, target++, source++) {
                                unsigned char maskAlpha = mask ? mask[source * 4 + 3] : pattern[source * 4 + 3];
                                if (maskAlpha != 255) continue;
                                double difference = (double)screenGray[target] - (double)patternGray[source];
                                squared += difference * difference;
                                if (squared > budget) break;
                            }
                        }
                    } else {
                        for (size_t yy = 0; yy < th && squared <= budget; yy++) {
                            size_t target = ((size_t)y + yy) * sw * 4 + (size_t)x * 4;
                            size_t source = yy * tw * 4;
                            for (size_t xx = 0; xx < tw; xx++, target += 4, source += 4) {
                                unsigned char alpha = pattern[source + 3];
                                unsigned char maskAlpha = mask ? mask[source + 3] : alpha;
                                if (maskAlpha != 255) continue;
                                for (int channel = 0; channel < 3; channel++) {
                                    double color = alpha ? MIN(255.0, pattern[source + channel] * 255.0 / alpha) : pattern[source + channel];
                                    double difference = screen[target + channel] - color;
                                    squared += difference * difference;
                                }
                                if (squared > budget) break;
                            }
                        }
                    }
                    if (squared > budget) continue;
                    NSDictionary *hit = @{ @"index": @(index), @"x": @(x), @"y": @(y),
                                           @"width": @(tw), @"height": @(th), @"scale": @(factor),
                                           @"score": @(MAX(0, 1 - sqrt(squared / (channels * active)) / 255.0)) };
                    BOOL dominated = NO;
                    for (NSDictionary *prior in matches) {
                        if ([prior[@"index"] isEqual:hit[@"index"]] && zxOverlap(prior, hit) &&
                            [prior[@"score"] doubleValue] >= [hit[@"score"] doubleValue]) {
                            dominated = YES;
                            break;
                        }
                    }
                    if (dominated) continue;
                    for (NSInteger i = (NSInteger)matches.count - 1; i >= 0; i--) {
                        NSDictionary *prior = matches[(NSUInteger)i];
                        if ([prior[@"index"] isEqual:hit[@"index"]] && zxOverlap(prior, hit))
                            [matches removeObjectAtIndex:(NSUInteger)i];
                    }
                    NSUInteger insert = 0;
                    while (insert < matches.count && [matches[insert][@"score"] doubleValue] >= [hit[@"score"] doubleValue]) insert++;
                    if (insert >= (NSUInteger)limit) continue;
                    [matches insertObject:hit atIndex:insert];
                    if (matches.count > (NSUInteger)limit) [matches removeLastObject];
                }
            }
            free(patternGray);
            free(mask);
            free(pattern);
        }
        index++;
    }
    free(screenGray);
    free(screen);
    return [NSJSONSerialization dataWithJSONObject:@{ @"matches": matches, @"count": @(matches.count),
                                                     @"width": @(sw), @"height": @(sh), @"gray": @(gray),
                                                     @"engine": @"legacy_ssd" } options:0 error:error];
}
