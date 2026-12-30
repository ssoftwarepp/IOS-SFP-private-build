#ifndef SCREEN_H
#define SCREEN_H

#import <UIKit/UIKit.h>


@interface Screen :NSObject
{
    
}

+ (void)setScreenSize:(CGFloat)x height:(CGFloat) y;
+ (int)getScreenOrientation;
+ (int)getCachedScreenOrientation;
+ (CGFloat)getScreenWidth;
+ (CGFloat)getScreenHeight;
+ (CGFloat)getScale;
+ (NSString*)screenShot;
+ (CGRect)getBounds;
+ (NSString*)screenShotAlwaysUp;
+ (UIImage*)screenShotUIImage;
+ (void)releaseUIImage:(UIImage**)img;
+ (CGImageRef)createScreenShotCGImageRef;
+ (CGImageRef)createOrientedCGImageFromCGImage:(CGImageRef)src orientation:(int)screenOrientation;
+ (BOOL)capturePortraitBGRAInto:(uint8_t *)dest
                       capacity:(size_t)capacity
                          width:(size_t *)outWidth
                         height:(size_t *)outHeight;
+ (BOOL)capturePhysicalBGRAInto:(uint8_t *)dest
                       capacity:(size_t)capacity
                          width:(size_t *)outWidth
                         height:(size_t *)outHeight
                orientationMode:(NSString *)orientationMode
                 outOrientation:(int *)outOrientation;

@end

#endif
