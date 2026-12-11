#import <Foundation/Foundation.h>

#ifndef ZX_AX_ATTRIBUTE_SCOPE_DEFINED
#define ZX_AX_ATTRIBUTE_SCOPE_DEFINED
typedef NS_OPTIONS(NSUInteger, ZXAXAttributeScope) {
    ZXAXAttributeScopeNumeric = 1 << 0,
    ZXAXAttributeScopeString  = 1 << 1,
    ZXAXAttributeScopeBoth    = ZXAXAttributeScopeNumeric | ZXAXAttributeScopeString,
};
#endif

NSData *zxCopyAccessibilityTreeWithBudget(NSTimeInterval budget, NSError **error);
NSData *zxCopyAccessibilityTreeWithOptions(NSTimeInterval budget, ZXAXAttributeScope attrScope, BOOL probeCounts, NSError **error);
NSData *zxCopyAccessibilityTreeWithExtras(NSTimeInterval budget, ZXAXAttributeScope attrScope, BOOL probeCounts, NSDictionary *extraOptions, NSError **error);
NSData *zxCopyAccessibilityVisible2095WithBudget(NSTimeInterval budget, NSError **error);
NSData *zxCopyAccessibilityVisible2095WithOptions(NSTimeInterval budget, ZXAXAttributeScope attrScope, BOOL probeCounts, NSError **error);
NSData *zxCopyAccessibilityVisible2095WithExtras(NSTimeInterval budget, ZXAXAttributeScope attrScope, BOOL probeCounts, NSDictionary *extraOptions, NSError **error);
NSData *zxCopyAccessibilityElementAtPoint(CGPoint point, NSError **error);
NSData *zxCopyAccessibilityElementAtPointWithOptions(CGPoint point, NSDictionary *options, NSError **error);
