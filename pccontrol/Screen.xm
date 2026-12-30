#include "Screen.h"
#include "Common.h"
#include "SocketServer.h"
#import <Accelerate/Accelerate.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>

static void zxFreeVImageBuffer(void *info, const void *data, size_t size)
{
    (void)info; (void)size;
    free((void *)data);
}

static atomic_int zxLastScreenOrientation = ATOMIC_VAR_INIT(1);
static atomic_int zxOrientationRefreshInFlight = ATOMIC_VAR_INIT(0);
static atomic_int zxOrientationEverSynced = ATOMIC_VAR_INIT(0);
static double zxLastOrientationRefreshSec = 0.0;

static pthread_mutex_t zxSurfaceMutex = PTHREAD_MUTEX_INITIALIZER;
static IOSurfaceRef zxPersistentSurface = NULL;
static int zxPersistentSurfaceW = 0;
static int zxPersistentSurfaceH = 0;

static double zxScreenMonotonicSeconds(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec + now.tv_nsec / 1000000000.0;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wavailability"
#pragma clang diagnostic ignored "-Wattributes"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#include "headers/IOSurface/IOSurfaceAccelerator.h"
#include "headers/IOSurface/IOMobileFramebuffer.h"
#import "headers/IOSurface/IOSurface.h"
#include "headers/IOSurface/CoreSurface.h"
#pragma clang diagnostic pop

OBJC_EXTERN void CARenderServerRenderDisplay(kern_return_t a, CFStringRef b, IOSurfaceRef surface, int x, int y);
OBJC_EXTERN kern_return_t IOSurfaceLock(IOSurfaceRef buffer, IOSurfaceLockOptions options, uint32_t *seed);
OBJC_EXTERN kern_return_t IOSurfaceUnLock(IOSurfaceRef buffer, IOSurfaceLockOptions options, uint32_t *seed);
OBJC_EXTERN IOSurfaceRef IOSurfaceCreate(CFDictionaryRef dictionary);
OBJC_EXTERN CGImageRef UICreateCGImageFromIOSurface(IOSurfaceRef surface);

static CGFloat device_screen_width = 0;
static CGFloat device_screen_height = 0;

@implementation Screen
{
    // device screen size
}


/*
Get the size of the screen and set them.
*/
+ (void)setScreenSize:(CGFloat)x height:(CGFloat) y
{
	device_screen_width = x;
	device_screen_height = y;

	if (device_screen_width == 0 || device_screen_height == 0 || device_screen_width > 10000 || device_screen_height > 10000)
	{
		NSLog(@"com.iossfp.springboard: Unable to initialze the screen size. screen width: %f, screen height: %f", device_screen_width, device_screen_height);
	}
	else
	{
		NSLog(@"com.iossfp.springboard: successfully initialize the screen size. screen width: %f, screen height: %f", device_screen_width, device_screen_height);
	}
}

+ (int)getScreenOrientation
{
    ZXSocketClientClosedCheck clientClosed = zxSocketCurrentRequestClosedCheck();

    if ([NSThread isMainThread]) {
        if (clientClosed()) return atomic_load_explicit(&zxLastScreenOrientation, memory_order_acquire);
        @try {
            SpringBoard *springboard = (SpringBoard*)[%c(SpringBoard) sharedApplication];
            int orientation = [springboard _frontMostAppOrientation];
            if (orientation >= 1 && orientation <= 4) {
                atomic_store_explicit(&zxLastScreenOrientation, orientation, memory_order_release);
                atomic_store_explicit(&zxOrientationEverSynced, 1, memory_order_release);
                zxLastOrientationRefreshSec = zxScreenMonotonicSeconds();
            }
            return orientation;
        }
        @catch (NSException *exception) {
            NSLog(@"com.iossfp.springboard: Debug: %@", exception.reason);
            return atomic_load_explicit(&zxLastScreenOrientation, memory_order_acquire);
        }
    }

    double submittedAt = zxScreenMonotonicSeconds();
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!clientClosed()) {
            @try {
                SpringBoard *springboard = (SpringBoard*)[%c(SpringBoard) sharedApplication];
                int orientation = [springboard _frontMostAppOrientation];
                if (orientation >= 1 && orientation <= 4) {
                    atomic_store_explicit(&zxLastScreenOrientation, orientation, memory_order_release);
                    atomic_store_explicit(&zxOrientationEverSynced, 1, memory_order_release);
                    zxLastOrientationRefreshSec = zxScreenMonotonicSeconds();
                }
            }
            @catch (NSException *exception) {
                NSLog(@"com.iossfp.springboard: Debug: %@", exception.reason);
            }
        }
        dispatch_semaphore_signal(done);
    });

    dispatch_time_t limit = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_MSEC));
    if (dispatch_semaphore_wait(done, limit) != 0) {
        int fallback = atomic_load_explicit(&zxLastScreenOrientation, memory_order_acquire);
        zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP mainQueue screenOrientation timeout=0.300s fallback=%d", fallback]);
        return fallback;
    }

    double queueSeconds = zxScreenMonotonicSeconds() - submittedAt;
    if (queueSeconds > 1.0)
        zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP mainQueue screenOrientation wait=%.3fs", queueSeconds]);

    return atomic_load_explicit(&zxLastScreenOrientation, memory_order_acquire);
}

+ (int)getCachedScreenOrientation
{
    if ([NSThread isMainThread]) {
        return [self getScreenOrientation];
    }
    if (!atomic_load_explicit(&zxOrientationEverSynced, memory_order_acquire)) {
        return [self getScreenOrientation];
    }
    double now = zxScreenMonotonicSeconds();
    if (now - zxLastOrientationRefreshSec >= 0.25) {
        int expected = 0;
        if (atomic_compare_exchange_strong_explicit(&zxOrientationRefreshInFlight, &expected, 1,
                                                    memory_order_acq_rel, memory_order_relaxed)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                @try {
                    SpringBoard *springboard = (SpringBoard*)[%c(SpringBoard) sharedApplication];
                    int orientation = [springboard _frontMostAppOrientation];
                    if (orientation >= 1 && orientation <= 4) {
                        atomic_store_explicit(&zxLastScreenOrientation, orientation, memory_order_release);
                    }
                } @catch (NSException *exception) {
                    NSLog(@"com.iossfp.springboard: Debug: %@", exception.reason);
                }
                zxLastOrientationRefreshSec = zxScreenMonotonicSeconds();
                atomic_store_explicit(&zxOrientationRefreshInFlight, 0, memory_order_release);
            });
        }
    }
    return atomic_load_explicit(&zxLastScreenOrientation, memory_order_acquire);
}

+ (CGFloat)getScreenWidth
{
    if (device_screen_width == 0)
    {
        NSLog(@"com.iossfp.springboard: Cannot get screen width. Maybe you call [Screen getScreenWidth] before springboard getting the screen size.");
    }
    return device_screen_width;
}

+ (CGFloat)getScreenHeight
{
    if (device_screen_height == 0)
    {
        NSLog(@"com.iossfp.springboard: Cannot get screen height. Maybe you call [Screen getScreenHeight] before springboard getting the screen size.");
    }
    return device_screen_height;
}

+ (CGFloat)getScale
{
    static CGFloat cachedScale = 0;
    if (cachedScale > 0) return cachedScale;
    CGFloat s = [[UIScreen mainScreen] scale];
    if (s > 0 && isfinite(s)) cachedScale = s;
    return s > 0 ? s : 1.0;
}

+ (CGRect)getBounds
{
    return [UIScreen mainScreen].bounds;
}


OBJC_EXTERN UIImage *_UICreateScreenUIImage(void);
+ (NSString*)screenShot
{
    UIImage *screenImage = _UICreateScreenUIImage();
    // Create path.
    NSString *filePath = [getDocumentRoot() stringByAppendingPathComponent:@"screenshot.png"];

    // Save image.
    [UIImagePNGRepresentation(screenImage) writeToFile:filePath atomically:NO];
    return filePath;
}

+ (UIImage*)screenShotUIImage // memory leak, need to be fixed
{
    return _UICreateScreenUIImage();
}

+ (CGImageRef)createScreenShotCGImageRef
{
    Boolean isiPad8orUp = false;

    CGFloat scale = [UIScreen mainScreen].scale;
    CGSize screenSize = [UIScreen mainScreen].bounds.size;

    int height = (int)(screenSize.height * scale);
    int width = (int)(screenSize.width * scale);

    // check whether it is ipad8 or later
    NSString *searchText = getDeviceName();

    NSRange range = [searchText rangeOfString:@"^iPad[8-9]|iPad[1-9][0-9]+" options:NSRegularExpressionSearch];
    if (range.location != NSNotFound) { // ipad pro (3rd) or later
        isiPad8orUp = true;
    }

    if (isiPad8orUp)
    {
        if (width < height)
        {
            int temp = width;
            width = height;
            height = temp;
        }
    }
    else
    {
        if (width > height)
        {
            int temp = width;
            width = height;
            height = temp;
        }
    }

    int bytesPerElement = 4;
    int bytesPerRow = roundUp(bytesPerElement * width, 32);

    NSNumber *IOSurfaceBytesPerElement = [NSNumber numberWithInteger:bytesPerElement]; 
    NSNumber *IOSurfaceBytesPerRow = [NSNumber numberWithInteger:bytesPerRow]; // don't know why but it should be a multiple of 32
    NSNumber *IOSurfaceAllocSize = [NSNumber numberWithInteger:bytesPerRow * height]; 
    NSNumber *nheight = [NSNumber numberWithInteger:height]; 
    NSNumber *nwidth = [NSNumber numberWithInteger:width]; 
    NSNumber *IOSurfacePixelFormat = [NSNumber numberWithInteger:1111970369]; 
    NSNumber *IOSurfaceIsGlobal = [NSNumber numberWithInteger:1]; 

    NSDictionary *properties = [[NSDictionary alloc] initWithObjectsAndKeys:IOSurfaceAllocSize, @"IOSurfaceAllocSize"
                                , IOSurfaceBytesPerElement, @"IOSurfaceBytesPerElement", IOSurfaceBytesPerRow, @"IOSurfaceBytesPerRow", nheight, @"IOSurfaceHeight", 
                                IOSurfaceIsGlobal, @"IOSurfaceIsGlobal", IOSurfacePixelFormat, @"IOSurfacePixelFormat", nwidth, @"IOSurfaceWidth", nil];    

    IOSurfaceRef screenSurface = IOSurfaceCreate((__bridge CFDictionaryRef)(properties));

    properties = nil;

    if (!screenSurface) {
        NSLog(@"com.iossfp.springboard: Unable to create IOSurface for screenshot.");
        return NULL;
    }

    kern_return_t lockResult = IOSurfaceLock(screenSurface, 0, NULL);
    if (lockResult != KERN_SUCCESS) {
        NSLog(@"com.iossfp.springboard: Unable to lock screenshot IOSurface: %d", lockResult);
        CFRelease(screenSurface);
        return NULL;
    }

    CARenderServerRenderDisplay(0, CFSTR("LCD"), screenSurface, 0, 0);
        
    CGImageRef cgImageRef = nil;
    if (screenSurface) {
        cgImageRef = UICreateCGImageFromIOSurface(screenSurface);
        int targetWidth = CGImageGetWidth(cgImageRef);
        int targetHeight = CGImageGetHeight(cgImageRef);

        if (isiPad8orUp) // rotate 90 degrees counterclockwise
        {
            CGColorSpaceRef colorSpaceInfo = CGImageGetColorSpace(cgImageRef);
            CGContextRef bitmap;

            //if (sourceImage.imageOrientation == UIImageOrientationUp || sourceImage.imageOrientation == UIImageOrientationDown) {
                bitmap = CGBitmapContextCreate(NULL, targetHeight, targetWidth, CGImageGetBitsPerComponent(cgImageRef), CGImageGetBytesPerRow(cgImageRef), colorSpaceInfo, kCGImageAlphaPremultipliedFirst);
            //} else {
                //bitmap = CGBitmapContextCreate(NULL, targetHeight, targetWidth, CGImageGetBitsPerComponent(cgImageRef), CGImageGetBytesPerRow(imageRef), colorSpaceInfo, bitmapInfo);

            //}   

            CGFloat degrees = -90.f;
            CGFloat radians = degrees * (M_PI / 180.f);

            if (bitmap) {
                CGContextTranslateCTM (bitmap, 0.5*targetHeight, 0.5*targetWidth);
                CGContextRotateCTM (bitmap, radians);
                CGContextTranslateCTM (bitmap, -0.5*targetWidth, -0.5*targetHeight);

                CGContextDrawImage(bitmap, CGRectMake(0, 0, targetWidth, targetHeight), cgImageRef);

                CGImageRef rotatedImage = CGBitmapContextCreateImage(bitmap);
                if (rotatedImage) {
                    CGImageRelease(cgImageRef);
                    cgImageRef = rotatedImage;
                }
                CGContextRelease(bitmap);
            }
        }
    }
    IOSurfaceUnlock(screenSurface, 0, NULL);
    CFRelease(screenSurface);
    screenSurface = nil;

    return cgImageRef;
}

static IOSurfaceRef zxEnsurePersistentSurfaceLocked(int width, int height) {
    if (zxPersistentSurface && zxPersistentSurfaceW == width && zxPersistentSurfaceH == height) {
        return zxPersistentSurface;
    }
    if (zxPersistentSurface) {
        CFRelease(zxPersistentSurface);
        zxPersistentSurface = NULL;
        zxPersistentSurfaceW = 0;
        zxPersistentSurfaceH = 0;
    }
    int bytesPerElement = 4;
    int bytesPerRow = roundUp(bytesPerElement * width, 32);
    NSDictionary *properties = @{
        @"IOSurfaceAllocSize": @(bytesPerRow * height),
        @"IOSurfaceBytesPerElement": @(bytesPerElement),
        @"IOSurfaceBytesPerRow": @(bytesPerRow),
        @"IOSurfaceHeight": @(height),
        @"IOSurfaceIsGlobal": @1,
        @"IOSurfacePixelFormat": @1111970369,
        @"IOSurfaceWidth": @(width),
    };
    IOSurfaceRef created = IOSurfaceCreate((__bridge CFDictionaryRef)properties);
    if (created) {
        zxPersistentSurface = created;
        zxPersistentSurfaceW = width;
        zxPersistentSurfaceH = height;
    }
    return zxPersistentSurface;
}

+ (BOOL)capturePortraitBGRAInto:(uint8_t *)dest
                       capacity:(size_t)capacity
                          width:(size_t *)outWidth
                         height:(size_t *)outHeight
{
    if (!dest || !outWidth || !outHeight) return NO;
    if ([self getScreenOrientation] != 1) return NO;

    NSString *searchText = getDeviceName();
    NSRange range = [searchText rangeOfString:@"^iPad[8-9]|iPad[1-9][0-9]+" options:NSRegularExpressionSearch];
    if (range.location != NSNotFound) return NO;

    CGFloat scale = [self getScale];
    CGSize screenSize = [UIScreen mainScreen].bounds.size;
    int width = (int)(screenSize.width * scale);
    int height = (int)(screenSize.height * scale);
    if (width > height) {
        int temp = width;
        width = height;
        height = temp;
    }
    if (width <= 0 || height <= 0 || width > 8192 || height > 8192) return NO;

    size_t packedRow = (size_t)width * 4ULL;
    size_t needed = packedRow * (size_t)height;
    if (needed > capacity) return NO;

    pthread_mutex_lock(&zxSurfaceMutex);
    IOSurfaceRef screenSurface = zxEnsurePersistentSurfaceLocked(width, height);
    if (!screenSurface) {
        pthread_mutex_unlock(&zxSurfaceMutex);
        return NO;
    }

    CARenderServerRenderDisplay(0, CFSTR("LCD"), screenSurface, 0, 0);

    // Lock read-only after GPU/WindowServer rendering completes so the kernel
    // waits for the IOSurface write fence and invalidates CPU cache lines.
    const uint32_t readOnly = 1; // kIOSurfaceLockReadOnly
    if (IOSurfaceLock(screenSurface, readOnly, NULL) != KERN_SUCCESS) {
        pthread_mutex_unlock(&zxSurfaceMutex);
        return NO;
    }

    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(screenSurface);
    size_t surfStride = IOSurfaceGetBytesPerRow(screenSurface);
    size_t surfW = IOSurfaceGetWidth(screenSurface);
    size_t surfH = IOSurfaceGetHeight(screenSurface);
    BOOL ok = (base != NULL && surfW == (size_t)width && surfH == (size_t)height && surfStride >= packedRow);
    if (ok) {
        if (surfStride == packedRow) {
            memcpy(dest, base, needed);
        } else {
            for (size_t y = 0; y < (size_t)height; ++y) {
                memcpy(dest + y * packedRow, base + y * surfStride, packedRow);
            }
        }
        *outWidth = (size_t)width;
        *outHeight = (size_t)height;
    }
    IOSurfaceUnlock(screenSurface, readOnly, NULL);
    pthread_mutex_unlock(&zxSurfaceMutex);
    return ok;
}

+ (BOOL)capturePhysicalBGRAInto:(uint8_t *)dest
                       capacity:(size_t)capacity
                          width:(size_t *)outWidth
                         height:(size_t *)outHeight
                orientationMode:(NSString *)orientationMode
                 outOrientation:(int *)outOrientation
{
    if (!dest || !outWidth || !outHeight) return NO;
    NSString *searchText = getDeviceName();
    NSRange range = [searchText rangeOfString:@"^iPad[8-9]|iPad[1-9][0-9]+" options:NSRegularExpressionSearch];
    if (range.location != NSNotFound) return NO;

    int orientation = 1;
    if ([orientationMode isEqualToString:@"raw"] || [orientationMode isEqualToString:@"portrait_fast"]) {
        orientation = 1;
    } else {
        orientation = [self getCachedScreenOrientation];
        if (orientation < 1 || orientation > 4) orientation = 1;
    }
    if (outOrientation) *outOrientation = orientation;

    CGFloat scale = [self getScale];
    CGSize screenSize = [UIScreen mainScreen].bounds.size;
    int width = (int)(screenSize.width * scale);
    int height = (int)(screenSize.height * scale);
    if (width > height) {
        int temp = width;
        width = height;
        height = temp;
    }
    if (width <= 0 || height <= 0 || width > 8192 || height > 8192) return NO;

    size_t packedRow = (size_t)width * 4ULL;
    size_t needed = packedRow * (size_t)height;
    if (needed > capacity) return NO;

    pthread_mutex_lock(&zxSurfaceMutex);
    IOSurfaceRef screenSurface = zxEnsurePersistentSurfaceLocked(width, height);
    if (!screenSurface) {
        pthread_mutex_unlock(&zxSurfaceMutex);
        return NO;
    }

    CARenderServerRenderDisplay(0, CFSTR("LCD"), screenSurface, 0, 0);

    const uint32_t readOnly = 1; // kIOSurfaceLockReadOnly
    if (IOSurfaceLock(screenSurface, readOnly, NULL) != KERN_SUCCESS) {
        pthread_mutex_unlock(&zxSurfaceMutex);
        return NO;
    }

    const uint8_t *base = (const uint8_t *)IOSurfaceGetBaseAddress(screenSurface);
    size_t surfStride = IOSurfaceGetBytesPerRow(screenSurface);
    size_t surfW = IOSurfaceGetWidth(screenSurface);
    size_t surfH = IOSurfaceGetHeight(screenSurface);
    BOOL ok = (base != NULL && surfW == (size_t)width && surfH == (size_t)height && surfStride >= packedRow);
    if (ok) {
        if (surfStride == packedRow) {
            memcpy(dest, base, needed);
        } else {
            for (size_t y = 0; y < (size_t)height; ++y) {
                memcpy(dest + y * packedRow, base + y * surfStride, packedRow);
            }
        }
        *outWidth = (size_t)width;
        *outHeight = (size_t)height;
    }
    IOSurfaceUnlock(screenSurface, readOnly, NULL);
    pthread_mutex_unlock(&zxSurfaceMutex);
    return ok;
}

+ (CGImageRef)createOrientedCGImageFromCGImage:(CGImageRef)src orientation:(int)screenOrientation
{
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
                    // outProvider took ownership of dstBytes only if created; otherwise free here.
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


+ (NSString*)screenShotAlwaysUp
{
     UIImage *screenImage = _UICreateScreenUIImage();
    int orientation = [self getScreenOrientation];

    UIImageOrientation after = UIImageOrientationUp;
    if (orientation == 4)
    {
        after = UIImageOrientationRight;
    }
    else if (orientation == 3)
    {
        after = UIImageOrientationLeft;
    }
    else if (orientation == 2)
    {
        after = UIImageOrientationDown;
    }

    UIImage *result = [UIImage imageWithCGImage:[screenImage CGImage]
              scale:[screenImage scale]
              orientation: after];

    // Create path.
    NSString *filePath = [getDocumentRoot() stringByAppendingPathComponent:@"screenshot.png"];

    // Save image.
    [UIImagePNGRepresentation(result) writeToFile:filePath atomically:NO];
    return filePath;
}
@end
