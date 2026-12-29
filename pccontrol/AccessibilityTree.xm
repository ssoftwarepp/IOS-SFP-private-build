#import "AccessibilityTree.h"
#import "Process.h"
#import "Screen.h"
#import "SocketServer.h"
#import "Common.h"
#import <CoreGraphics/CoreGraphics.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <unistd.h>
#import <signal.h>
#import <errno.h>
#import <float.h>
#import <math.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <time.h>

static double zxAXQueueMonotonicSeconds(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec + now.tv_nsec / 1000000000.0;
}

// iOS AXRuntime exports are resolved at runtime so the tweak does not link
// against an SDK that lacks private accessibility headers.
typedef CFTypeRef (*ZXCreateApplication)(pid_t);
typedef int32_t (*ZXCopyAttribute)(CFTypeRef, CFStringRef, CFTypeRef *);
typedef int32_t (*ZXSetTimeout)(CFTypeRef, float);
typedef CFTypeID (*ZXValueTypeID)(void);
typedef int32_t (*ZXValueType)(CFTypeRef);
typedef Boolean (*ZXValueGet)(CFTypeRef, int32_t, void *);
typedef uintptr_t (*ZXFocusedPID)(void);
typedef void (*ZXAssociatePID)(pid_t, pid_t, int);

static pid_t zxUnpackFocusedPID(ZXFocusedPID focusedFn)
{
    if (!focusedFn) return 0;
    uintptr_t raw = focusedFn();
    if (!raw) return 0;
    if (raw <= 99999) return (pid_t)raw;
    // AXFrontBoardFocusedAppPID on iOS 15+ returns an NSNumber * (tagged or heap pointer).
    @try {
        id obj = (__bridge id)(void *)raw;
        if ([obj isKindOfClass:[NSNumber class]]) {
            long long value = [(NSNumber *)obj longLongValue];
            if (value > 0 && value <= 99999) return (pid_t)value;
        }
    } @catch (NSException *exception) {
        return 0;
    }
    return 0;
}

typedef void (*ZXSetRequestingClient)(uint32_t);
typedef Boolean (*ZXAppAXEnabled)(void);
typedef void (*ZXAppAXSetEnabled)(Boolean);

static BOOL zxNodeFrameRect(NSDictionary *node, CGRect *outRect)
{
    NSDictionary *frame = [node[@"frame"] isKindOfClass:[NSDictionary class]] ? node[@"frame"] : nil;
    if (!frame) return NO;
    id x = frame[@"x"], y = frame[@"y"], w = frame[@"width"], h = frame[@"height"];
    if (![x isKindOfClass:[NSNumber class]] || ![y isKindOfClass:[NSNumber class]] ||
        ![w isKindOfClass:[NSNumber class]] || ![h isKindOfClass:[NSNumber class]]) return NO;
    double rw = [w doubleValue], rh = [h doubleValue];
    if (!isfinite(rw) || !isfinite(rh) || rw <= 0.0 || rh <= 0.0) return NO;
    if (outRect) *outRect = CGRectMake([x doubleValue], [y doubleValue], rw, rh);
    return YES;
}

static NSArray *zxBuildGeometryHierarchy(NSArray *flatNodes)
{
    NSUInteger n = flatNodes.count;
    if (n <= 1) return flatNodes ?: @[];
    NSMutableArray<NSMutableDictionary *> *clones = [NSMutableArray arrayWithCapacity:n];
    CGRect *rects = (CGRect *)calloc(n, sizeof(CGRect));
    double *areas = (double *)calloc(n, sizeof(double));
    BOOL *hasRect = (BOOL *)calloc(n, sizeof(BOOL));
    NSInteger *parentIdx = (NSInteger *)malloc(n * sizeof(NSInteger));
    if (!rects || !areas || !hasRect || !parentIdx) {
        free(rects); free(areas); free(hasRect); free(parentIdx);
        return flatNodes;
    }
    for (NSUInteger i = 0; i < n; ++i) {
        parentIdx[i] = -1;
        NSDictionary *src = [flatNodes[i] isKindOfClass:[NSDictionary class]] ? flatNodes[i] : @{};
        NSMutableDictionary *copy = [src mutableCopy];
        NSArray *existingChildren = [copy[@"children"] isKindOfClass:[NSArray class]] ? copy[@"children"] : @[];
        copy[@"children"] = [existingChildren mutableCopy];
        [clones addObject:copy];
        CGRect r = CGRectZero;
        if (zxNodeFrameRect(copy, &r)) {
            hasRect[i] = YES;
            rects[i] = r;
            areas[i] = (double)r.size.width * (double)r.size.height;
        }
    }
    const CGFloat tol = 1.0;
    for (NSUInteger i = 0; i < n; ++i) {
        if (!hasRect[i]) continue;
        CGRect child = rects[i];
        double childArea = areas[i];
        NSInteger bestParent = -1;
        double bestArea = DBL_MAX;
        for (NSUInteger j = 0; j < n; ++j) {
            if (i == j || !hasRect[j]) continue;
            if (areas[j] <= childArea + 1.0) continue;
            CGRect cand = rects[j];
            if (CGRectGetMinX(child) >= CGRectGetMinX(cand) - tol &&
                CGRectGetMinY(child) >= CGRectGetMinY(cand) - tol &&
                CGRectGetMaxX(child) <= CGRectGetMaxX(cand) + tol &&
                CGRectGetMaxY(child) <= CGRectGetMaxY(cand) + tol) {
                if (areas[j] < bestArea) {
                    bestArea = areas[j];
                    bestParent = (NSInteger)j;
                }
            }
        }
        parentIdx[i] = bestParent;
    }
    NSMutableArray *roots = [NSMutableArray array];
    for (NSUInteger i = 0; i < n; ++i) {
        NSInteger p = parentIdx[i];
        if (p >= 0 && (NSUInteger)p < n) {
            [(NSMutableArray *)clones[(NSUInteger)p][@"children"] addObject:clones[i]];
        } else {
            [roots addObject:clones[i]];
        }
    }
    free(rects);
    free(areas);
    free(hasRect);
    free(parentIdx);
    return roots;
}

static BOOL zxIsLivePID(pid_t pid);
static pid_t zxPIDFromObject(id object);

// Published once by zxInitializeLegacyRuntime; successful handles remain pinned.
static ZXSetRequestingClient zxSetRequestingClient = NULL;
static ZXCopyAttribute zxCopyAttribute = NULL;
static ZXValueTypeID zxValueTypeID = NULL;
static ZXValueType zxValueType = NULL;
static ZXValueGet zxValueGet = NULL;
static ZXCreateApplication zxCreateApplication = NULL;
static ZXAssociatePID zxAssociatePID = NULL;
static ZXSetTimeout zxSetMessagingTimeout = NULL;
static ZXFocusedPID zxFocusedPID = NULL;
static ZXAppAXEnabled zxAppAXEnabled = NULL;
static ZXAppAXSetEnabled zxAppAXSetEnabled = NULL;
static dispatch_once_t zxLegacyRuntimeOnce;
static const NSUInteger zxMaxCandidates = 2000;
static const NSUInteger zxMaxTreeNodes = 2002;
static const NSUInteger zxMaxDepth = 16;
static const NSUInteger zxMaxNodeTextLength = 4096;

static NSString *zxAttrScopeName(ZXAXAttributeScope attrScope)
{
    if (attrScope == ZXAXAttributeScopeBoth) return @"both";
    if (attrScope == ZXAXAttributeScopeString) return @"string";
    return @"numeric";
}

static NSString *zxTruncateAXText(NSString *text)
{
    if (!text.length || text.length <= zxMaxNodeTextLength) return text;
    return [[text substringToIndex:zxMaxNodeTextLength] stringByAppendingString:@"..."];
}

static int zxEnsureApplicationAccessibilityEnabled(BOOL forceEnable)
{
    ZXAppAXEnabled getEnabled = zxAppAXEnabled;
    ZXAppAXSetEnabled setEnabled = zxAppAXSetEnabled;
    if (!setEnabled) return -1;
    Boolean current = getEnabled ? getEnabled() : false;
    if (forceEnable || !current) {
        setEnabled(true);
        current = getEnabled ? getEnabled() : true;
    }
    return current ? 1 : 0;
}

static float zxLegacyMessagingTimeout(NSTimeInterval budget)
{
    return (float)fmin(1.5, fmax(0.5, budget * 0.4));
}

static atomic_int zxAssociatedPIDCache = 0;

static void zxInvalidateAssociatedPIDCache(void)
{
    atomic_store(&zxAssociatedPIDCache, 0);
}

static void zxAssociatePIDOnMain(ZXAssociatePID associate, pid_t pid)
{
    if (!associate || !zxIsLivePID(pid)) return;
    if (atomic_load(&zxAssociatedPIDCache) == (int)pid) return;
    void (^work)(void) = ^{
        associate(getpid(), pid, 1);
        associate(pid, getpid(), 1);
        associate(getpid(), pid, 0);
        associate(pid, getpid(), 0);
    };
    if ([NSThread isMainThread]) work();
    else dispatch_sync(dispatch_get_main_queue(), work);
    atomic_store(&zxAssociatedPIDCache, (int)pid);
}

static NSString *zxString(CFTypeRef value)
{
    if (!value) return nil;
    if (CFGetTypeID(value) == CFStringGetTypeID()) return (__bridge NSString *)value;
    if (CFGetTypeID(value) == CFNumberGetTypeID()) return [(__bridge NSNumber *)value stringValue];
    return nil;
}

static CFTypeRef zxAttribute(CFTypeRef element, CFStringRef key)
{
    CFTypeRef value = NULL;
    if (zxSetRequestingClient) zxSetRequestingClient(2);
    int32_t status = zxCopyAttribute(element, key, &value);
    if (status != 0) {
        if (value) CFRelease(value);
        return NULL;
    }
    return value;
}

static CFTypeRef zxNumericAttribute(CFTypeRef element, uint32_t attributeID)
{
    return zxAttribute(element, (CFStringRef)(uintptr_t)attributeID);
}

static NSString *zxNumericString(CFTypeRef element, uint32_t attributeID)
{
    CFTypeRef raw = zxNumericAttribute(element, attributeID);
    if (!raw) return nil;
    NSString *text = [zxString(raw) copy];
    CFRelease(raw);
    return text;
}

static NSNumber *zxNumericNumber(CFTypeRef element, uint32_t attributeID)
{
    CFTypeRef raw = zxNumericAttribute(element, attributeID);
    if (!raw) return nil;
    NSNumber *number = CFGetTypeID(raw) == CFNumberGetTypeID() ? [(__bridge NSNumber *)raw copy] : nil;
    CFRelease(raw);
    return number.longLongValue > 0 ? number : nil;
}

static NSDictionary *zxFrame(CFTypeRef element, ZXAXAttributeScope attrScope)
{
    BOOL useNumeric = (attrScope & ZXAXAttributeScopeNumeric) != 0;
    BOOL useString = (attrScope & ZXAXAttributeScopeString) != 0;
    CFTypeRef raw = useNumeric ? zxNumericAttribute(element, 2003) : NULL;
    if (!raw && useString) raw = zxAttribute(element, CFSTR("AXFrame"));
    if (!raw) return nil;
    CGRect frame = CGRectZero;
    BOOL valid = NO;
    if (zxValueTypeID && zxValueType && zxValueGet &&
        CFGetTypeID(raw) == zxValueTypeID() && zxValueType(raw) == 3)
        valid = zxValueGet(raw, 3, &frame);
    if (!valid && CFGetTypeID(raw) == CFDictionaryGetTypeID()) {
        NSDictionary *dict = (__bridge NSDictionary *)raw;
        NSNumber *x = dict[@"x"] ?: dict[@"X"];
        NSNumber *y = dict[@"y"] ?: dict[@"Y"];
        NSNumber *width = dict[@"width"] ?: dict[@"Width"];
        NSNumber *height = dict[@"height"] ?: dict[@"Height"];
        if (x && y && width && height) {
            frame = CGRectMake(x.doubleValue, y.doubleValue, width.doubleValue, height.doubleValue);
            valid = YES;
        }
    }
    CFRelease(raw);
    if (!valid || !isfinite(frame.origin.x) || !isfinite(frame.origin.y) ||
        !isfinite(frame.size.width) || !isfinite(frame.size.height)) return nil;
    return @{@"x": @(frame.origin.x), @"y": @(frame.origin.y),
             @"width": @(frame.size.width), @"height": @(frame.size.height)};
}

static id zxSanitizeJSONValue(id value)
{
    if (!value || value == [NSNull null]) return [NSNull null];
    if ([value isKindOfClass:[NSString class]]) return value;
    if ([value isKindOfClass:[NSNumber class]]) {
        double number = [(NSNumber *)value doubleValue];
        return isfinite(number) ? value : [NSNull null];
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *clean = [NSMutableArray arrayWithCapacity:[(NSArray *)value count]];
        for (id item in (NSArray *)value) {
            [clean addObject:zxSanitizeJSONValue(item)];
        }
        return clean;
    }
    if ([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *clean = [NSMutableDictionary dictionaryWithCapacity:[(NSDictionary *)value count]];
        [(NSDictionary *)value enumerateKeysAndObjectsUsingBlock:^(id key, id obj, BOOL *stop) {
            (void)stop;
            NSString *keyString = [key isKindOfClass:[NSString class]] ? key : [key description];
            if (keyString.length) clean[keyString] = zxSanitizeJSONValue(obj);
        }];
        return clean;
    }
    if ([value isKindOfClass:[NSAttributedString class]]) {
        return [(NSAttributedString *)value string] ?: @"";
    }
    return [value description] ?: @"";
}

typedef struct {
    __unsafe_unretained NSDictionary *filter;
    NSUInteger targetIndex;
    NSUInteger matchCount;
    BOOL matched;
} ZXAXFilterState;

static BOOL zxAXStringMatches(NSString *actual, id expected, BOOL contains)
{
    if (![expected isKindOfClass:[NSString class]]) return YES;
    NSString *exp = (NSString *)expected;
    if (!exp.length) return YES;
    if (![actual isKindOfClass:[NSString class]] || !actual.length) return NO;
    return contains ? [actual containsString:exp] : [actual isEqualToString:exp];
}

static BOOL zxAXNodeMatchesFilter(NSDictionary *node, NSDictionary *filter)
{
    if (![node isKindOfClass:[NSDictionary class]] || ![filter isKindOfClass:[NSDictionary class]] || !filter.count) {
        return NO;
    }
    BOOL hasConstraint = NO;
    BOOL contains = [filter[@"contains"] isKindOfClass:[NSNumber class]] && [filter[@"contains"] boolValue];
    for (NSString *field in @[@"label", @"identifier", @"elementType", @"role"]) {
        id expected = filter[field];
        if ([expected isKindOfClass:[NSString class]] && [(NSString *)expected length] > 0) {
            hasConstraint = YES;
            if (!zxAXStringMatches(node[field], expected, contains)) return NO;
        }
    }
    return hasConstraint;
}

static BOOL zxAXCheckFilterHit(NSDictionary *node, ZXAXFilterState *state)
{
    if (!state || !state->filter || state->matched) return state ? state->matched : NO;
    if (zxAXNodeMatchesFilter(node, state->filter)) {
        if (state->matchCount >= state->targetIndex) {
            state->matched = YES;
            return YES;
        }
        state->matchCount += 1;
    }
    return NO;
}

static NSMutableDictionary *zxLeafNodeWithOptions(CFTypeRef element, ZXAXAttributeScope attrScope, BOOL compactAttrs)
{
    BOOL useNumeric = (attrScope & ZXAXAttributeScopeNumeric) != 0;
    BOOL useString = (attrScope & ZXAXAttributeScopeString) != 0;
    NSMutableDictionary *node = [NSMutableDictionary dictionaryWithObject:@"AXElement" forKey:@"role"];
    NSString *identifier = useNumeric ? zxNumericString(element, 5019) : nil;
    if (!identifier.length && useString) {
        CFTypeRef rawIdentifier = zxAttribute(element, CFSTR("AXIdentifier"));
        identifier = [zxString(rawIdentifier) copy];
        if (rawIdentifier) CFRelease(rawIdentifier);
    }
    if (identifier.length) node[@"identifier"] = zxTruncateAXText(identifier);
    if (useNumeric && !compactAttrs) {
        NSNumber *windowContextId = zxNumericNumber(element, 2021);
        if (windowContextId) node[@"windowContextId"] = windowContextId;
        NSNumber *displayId = zxNumericNumber(element, 2123);
        if (displayId) node[@"displayId"] = displayId;
    }
    NSString *label = useNumeric ? zxNumericString(element, 2001) : nil;
    if (label.length) node[@"label"] = zxTruncateAXText(label);
    if (!label.length && useString) {
        CFTypeRef rawLabel = zxAttribute(element, CFSTR("AXLabel"));
        NSString *text = [zxString(rawLabel) copy];
        if (text.length) node[@"label"] = zxTruncateAXText(text);
        if (rawLabel) CFRelease(rawLabel);
    }
    NSString *value = useNumeric ? zxNumericString(element, 2006) : nil;
    if (!value.length && useString) {
        CFTypeRef rawValue = zxAttribute(element, CFSTR("AXValue"));
        value = [zxString(rawValue) copy];
        if (rawValue) CFRelease(rawValue);
    }
    if (value.length) node[@"value"] = zxTruncateAXText(value);
    if (useString) {
        const NSDictionary<NSString *, NSString *> *attributes = @{
            @"AXRole": @"role", @"AXSubrole": @"subrole", @"AXHelp": @"hint",
            @"AXDescription": @"description", @"AXTitle": @"title",
            @"AXEnabled": @"enabled", @"AXFocused": @"focused"
        };
        for (NSString *key in @[@"AXRole", @"AXSubrole", @"AXHelp", @"AXDescription", @"AXTitle", @"AXEnabled", @"AXFocused"]) {
            CFTypeRef raw = zxAttribute(element, (__bridge CFStringRef)key);
            if (!raw) continue;
            CFTypeID type = CFGetTypeID(raw);
            if (type == CFStringGetTypeID()) {
                NSString *text = (__bridge NSString *)raw;
                if (text.length) node[attributes[key]] = zxTruncateAXText(text);
            } else if (([key isEqualToString:@"AXEnabled"] || [key isEqualToString:@"AXFocused"]) &&
                       (type == CFBooleanGetTypeID() || type == CFNumberGetTypeID())) {
                node[attributes[key]] = @([(__bridge NSNumber *)raw boolValue]);
            }
            CFRelease(raw);
        }
    }
    if (useNumeric) {
        CFTypeRef elementType = zxNumericAttribute(element, 5003);
        if (elementType) {
            NSString *typeName = zxString(elementType);
            if (typeName.length) node[@"elementType"] = typeName;
            CFRelease(elementType);
        }
    }
    NSDictionary *frame = zxFrame(element, attrScope);
    if (frame) node[@"frame"] = frame;
    if (useString) {
        if ([node[@"elementType"] isEqualToString:@"WebAccessibilityObjectWrapper"]) {
            for (NSString *key in @[@"AXRoleDescription", @"AXDOMIdentifier", @"AXURL", @"AXPlaceholderValue"]) {
                CFTypeRef raw = zxAttribute(element, (__bridge CFStringRef)key);
                if (!raw) continue;
                if (CFGetTypeID(raw) == CFStringGetTypeID()) {
                    NSString *text = zxTruncateAXText((__bridge NSString *)raw);
                    if (text.length) node[key] = text;
                } else if (CFGetTypeID(raw) == CFURLGetTypeID()) {
                    node[key] = [(__bridge NSURL *)raw absoluteString];
                }
                CFRelease(raw);
            }
        }
    }
    node[@"children"] = @[];
    return node;
}

static BOOL zxRememberElement(CFTypeRef element, NSMutableDictionary<NSNumber *, NSMutableArray *> *seen)
{
    NSNumber *bucketKey = @(CFHash(element));
    NSMutableArray *bucket = seen[bucketKey];
    if (!bucket) {
        bucket = [NSMutableArray array];
        seen[bucketKey] = bucket;
    }
    for (id previous in bucket) {
        if (CFEqual(element, (__bridge CFTypeRef)previous)) return NO;
    }
    [bucket addObject:(__bridge id)element];
    return YES;
}

static BOOL zxWithinSnapshot(CFAbsoluteTime deadline, NSUInteger count, BOOL *limitReached)
{
    if (count < zxMaxTreeNodes && CFAbsoluteTimeGetCurrent() < deadline) return YES;
    *limitReached = YES;
    return NO;
}

static void zxWalkChildren(CFTypeRef element, NSMutableDictionary *node, NSString *path,
                           NSUInteger depth, CFAbsoluteTime deadline, CFTypeID elementType,
                           NSMutableDictionary<NSNumber *, NSMutableArray *> *seen,
                           NSMutableArray *sources, NSUInteger *count, BOOL *limitReached,
                           ZXAXAttributeScope attrScope, BOOL compactAttrs, ZXAXFilterState *filterState)
{
    if (filterState && filterState->matched) return;
    if (CFAbsoluteTimeGetCurrent() >= deadline) {
        *limitReached = YES;
        return;
    }
    if (depth >= zxMaxDepth) {
        node[@"depthLimitReached"] = @YES;
        *limitReached = YES;
        return;
    }
    CFTypeRef raw = zxAttribute(element, CFSTR("AXChildren"));
    if (!raw) return;
    if (CFAbsoluteTimeGetCurrent() >= deadline) {
        *limitReached = YES;
        CFRelease(raw);
        return;
    }
    if (CFGetTypeID(raw) == CFArrayGetTypeID()) {
        CFArrayRef array = (CFArrayRef)raw;
        CFIndex length = CFArrayGetCount(array);
        NSMutableArray *children = [NSMutableArray array];
        for (CFIndex i = 0; i < length; ++i) {
            if ((filterState && filterState->matched) || !zxWithinSnapshot(deadline, *count, limitReached)) break;
            CFTypeRef child = CFArrayGetValueAtIndex(array, i);
            if (!child || CFGetTypeID(child) != elementType || !zxRememberElement(child, seen)) continue;
            NSString *childPath = [path stringByAppendingFormat:@"/AXChildren[%ld]", (long)i];
            NSMutableDictionary *childNode = zxLeafNodeWithOptions(child, attrScope, compactAttrs);
            childNode[@"snapshotPath"] = childPath;
            childNode[@"source"] = @"AXChildren";
            [children addObject:childNode];
            [sources addObject:@{ @"element": (__bridge id)child, @"path": childPath }];
            ++*count;
            if (zxAXCheckFilterHit(childNode, filterState)) break;
            zxWalkChildren(child, childNode, childPath, depth + 1, deadline, elementType,
                           seen, sources, count, limitReached, attrScope, compactAttrs, filterState);
        }
        node[@"children"] = children;
    }
    CFRelease(raw);
}

static void zxAppendCandidates(CFTypeRef source, NSString *sourcePath, NSMutableArray *candidates,
                               NSMutableDictionary<NSNumber *, NSMutableArray *> *seen,
                               CFTypeID elementType, CFAbsoluteTime deadline,
                               NSUInteger *count, NSUInteger *candidateCount, BOOL *limitReached,
                               ZXAXAttributeScope attrScope, BOOL compactAttrs,
                               ZXAXFilterState *filterState, NSMutableDictionary *sourceCounts)
{
    const uint32_t candidateIDs[] = {3015, 3025, 3022, 3029, 3031, 3032};
    for (NSUInteger index = 0; index < sizeof(candidateIDs) / sizeof(candidateIDs[0]); ++index) {
        if ((filterState && filterState->matched) || *candidateCount >= zxMaxCandidates || !zxWithinSnapshot(deadline, *count, limitReached)) break;
        CFTypeRef raw = zxNumericAttribute(source, candidateIDs[index]);
        if (CFAbsoluteTimeGetCurrent() >= deadline) {
            *limitReached = YES;
            if (raw) CFRelease(raw);
            break;
        }
        if (!raw) continue;
        CFArrayRef array = CFGetTypeID(raw) == CFArrayGetTypeID() ? (CFArrayRef)raw : NULL;
        CFIndex length = array ? CFArrayGetCount(array) : 1;
        if (candidateIDs[index] == 3015 && [sourcePath isEqualToString:@"root"] &&
            sourceCounts && [sourceCounts[@"3015"] isEqual:[NSNull null]]) {
            sourceCounts[@"3015"] = @(length);
        }
        for (CFIndex i = 0; i < length; ++i) {
            if ((filterState && filterState->matched) || *candidateCount >= zxMaxCandidates || !zxWithinSnapshot(deadline, *count, limitReached)) break;
            CFTypeRef candidate = array ? CFArrayGetValueAtIndex(array, i) : raw;
            if (!candidate || CFGetTypeID(candidate) != elementType ||
                CFEqual(candidate, source) || !zxRememberElement(candidate, seen)) continue;
            NSMutableDictionary *leaf = zxLeafNodeWithOptions(candidate, attrScope, compactAttrs);
            leaf[@"candidateAttribute"] = @(candidateIDs[index]);
            leaf[@"candidateIndex"] = @(i);
            leaf[@"candidateSourcePath"] = sourcePath;
            leaf[@"snapshotPath"] = [NSString stringWithFormat:@"%@/candidate[%u:%ld]", sourcePath,
                                     candidateIDs[index], (long)i];
            leaf[@"source"] = @"numericCandidate";
            [candidates addObject:leaf];
            ++*count;
            ++*candidateCount;
            if (zxAXCheckFilterHit(leaf, filterState)) break;
        }
        CFRelease(raw);
    }
    if (*candidateCount >= zxMaxCandidates) *limitReached = YES;
}

static NSDictionary *zxNode(CFTypeRef application, NSUInteger depth, NSUInteger *count,
                             NSUInteger *candidateCount, BOOL *limitReached,
                              NSTimeInterval budget, NSMutableDictionary *sourceCounts,
                              ZXAXAttributeScope attrScope, BOOL probeCounts,
                              BOOL compactAttrs, ZXAXFilterState *filterState)
{
    *count = 1;
    *candidateCount = 0;
    *limitReached = NO;
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + budget;
    if (probeCounts && sourceCounts) {
        for (NSNumber *attribute in @[@3015, @2095]) {
            if (CFAbsoluteTimeGetCurrent() >= deadline) {
                *limitReached = YES;
                break;
            }
            CFTypeRef raw = zxNumericAttribute(application, attribute.unsignedIntValue);
            if (!raw) continue;
            sourceCounts[attribute.stringValue] = @(CFGetTypeID(raw) == CFArrayGetTypeID() ? CFArrayGetCount((CFArrayRef)raw) : 1);
            CFRelease(raw);
        }
    }
    CFTypeID elementType = CFGetTypeID(application);
    NSMutableDictionary *root = zxLeafNodeWithOptions(application, attrScope, compactAttrs);
    root[@"role"] = @"AXApplication";
    root[@"source"] = @"application";
    root[@"snapshotPath"] = @"root";
    NSMutableArray *sources = [NSMutableArray arrayWithObject:@{ @"element": (__bridge id)application,
                                                                   @"path": @"root" }];
    NSMutableDictionary<NSNumber *, NSMutableArray *> *seen = [NSMutableDictionary dictionary];
    zxRememberElement(application, seen);
    zxAXCheckFilterHit(root, filterState);
    if (!(filterState && filterState->matched)) {
        zxWalkChildren(application, root, @"root", depth, deadline, elementType,
                       seen, sources, count, limitReached, attrScope, compactAttrs, filterState);
    }

    // Window and numeric candidate lists are discovery sources, not AXChildren edges.
    NSMutableArray *candidates = [NSMutableArray array];
    CFTypeRef rawWindows = (!(filterState && filterState->matched) && zxWithinSnapshot(deadline, *count, limitReached)) ?
        zxNumericAttribute(application, 5001) : NULL;
    if (rawWindows && CFAbsoluteTimeGetCurrent() >= deadline) {
        *limitReached = YES;
        CFRelease(rawWindows);
        rawWindows = NULL;
    }
    if (rawWindows) {
        CFArrayRef windows = CFGetTypeID(rawWindows) == CFArrayGetTypeID() ? (CFArrayRef)rawWindows : NULL;
        CFIndex length = windows ? CFArrayGetCount(windows) : 1;
        for (CFIndex i = 0; i < length; ++i) {
            if ((filterState && filterState->matched) || !zxWithinSnapshot(deadline, *count, limitReached)) break;
            CFTypeRef window = windows ? CFArrayGetValueAtIndex(windows, i) : rawWindows;
            if (!window || CFGetTypeID(window) != elementType) continue;
            NSString *windowPath = [NSString stringWithFormat:@"root/windowCandidate[%ld]", (long)i];
            if (zxRememberElement(window, seen)) {
                NSMutableDictionary *windowNode = zxLeafNodeWithOptions(window, attrScope, compactAttrs);
                windowNode[@"role"] = @"AXWindow";
                windowNode[@"source"] = @"windowCandidate";
                windowNode[@"snapshotPath"] = windowPath;
                [candidates addObject:windowNode];
                ++*count;
                if (zxAXCheckFilterHit(windowNode, filterState)) break;
                zxWalkChildren(window, windowNode, windowPath, depth, deadline, elementType,
                               seen, sources, count, limitReached, attrScope, compactAttrs, filterState);
            }
            [sources addObject:@{ @"element": (__bridge id)window, @"path": windowPath }];
        }
        CFRelease(rawWindows);
    }
    // Discover all real children before visiting candidate lists, so duplicate
    // candidate references never steal the real child's tree position.
    for (NSDictionary *item in sources) {
        if ((filterState && filterState->matched) || !zxWithinSnapshot(deadline, *count, limitReached)) break;
        zxAppendCandidates((__bridge CFTypeRef)item[@"element"], item[@"path"], candidates,
                           seen, elementType, deadline, count, candidateCount, limitReached,
                           attrScope, compactAttrs, filterState, sourceCounts);
    }
    if (candidates.count) {
        NSMutableArray *children = [root[@"children"] mutableCopy];
        [children addObject:@{ @"role": @"AXCandidateGroup", @"source": @"candidateGroup",
                               @"snapshotPath": @"root/candidates", @"children": candidates }];
        root[@"children"] = children;
    }
    return root;
}

static BOOL zxNodeFrameRect(NSDictionary *node, CGRect *outRect)
{
    NSDictionary *frame = [node[@"frame"] isKindOfClass:[NSDictionary class]] ? node[@"frame"] : nil;
    if (!frame) return NO;
    id x = frame[@"x"], y = frame[@"y"], w = frame[@"width"], h = frame[@"height"];
    if (![x isKindOfClass:[NSNumber class]] || ![y isKindOfClass:[NSNumber class]] ||
        ![w isKindOfClass:[NSNumber class]] || ![h isKindOfClass:[NSNumber class]]) return NO;
    double rw = [w doubleValue], rh = [h doubleValue];
    if (!isfinite(rw) || !isfinite(rh) || rw <= 0.0 || rh <= 0.0) return NO;
    if (outRect) *outRect = CGRectMake([x doubleValue], [y doubleValue], rw, rh);
    return YES;
}

static NSArray *zxBuildGeometryHierarchy(NSArray *flatNodes)
{
    NSUInteger n = flatNodes.count;
    if (n <= 1) return flatNodes ?: @[];
    NSMutableArray<NSMutableDictionary *> *clones = [NSMutableArray arrayWithCapacity:n];
    CGRect *rects = (CGRect *)calloc(n, sizeof(CGRect));
    double *areas = (double *)calloc(n, sizeof(double));
    BOOL *hasRect = (BOOL *)calloc(n, sizeof(BOOL));
    NSInteger *parentIdx = (NSInteger *)malloc(n * sizeof(NSInteger));
    if (!rects || !areas || !hasRect || !parentIdx) {
        free(rects); free(areas); free(hasRect); free(parentIdx);
        return flatNodes;
    }
    for (NSUInteger i = 0; i < n; ++i) {
        parentIdx[i] = -1;
        NSDictionary *src = [flatNodes[i] isKindOfClass:[NSDictionary class]] ? flatNodes[i] : @{};
        NSMutableDictionary *copy = [src mutableCopy];
        NSArray *existingChildren = [copy[@"children"] isKindOfClass:[NSArray class]] ? copy[@"children"] : @[];
        copy[@"children"] = [existingChildren mutableCopy];
        [clones addObject:copy];
        CGRect r = CGRectZero;
        if (zxNodeFrameRect(copy, &r)) {
            hasRect[i] = YES;
            rects[i] = r;
            areas[i] = (double)r.size.width * (double)r.size.height;
        }
    }
    const CGFloat tol = 1.0;
    for (NSUInteger i = 0; i < n; ++i) {
        if (!hasRect[i]) continue;
        CGRect child = rects[i];
        double childArea = areas[i];
        NSInteger bestParent = -1;
        double bestArea = DBL_MAX;
        for (NSUInteger j = 0; j < n; ++j) {
            if (i == j || !hasRect[j]) continue;
            if (areas[j] <= childArea + 1.0) continue;
            CGRect cand = rects[j];
            if (CGRectGetMinX(child) >= CGRectGetMinX(cand) - tol &&
                CGRectGetMinY(child) >= CGRectGetMinY(cand) - tol &&
                CGRectGetMaxX(child) <= CGRectGetMaxX(cand) + tol &&
                CGRectGetMaxY(child) <= CGRectGetMaxY(cand) + tol) {
                if (areas[j] < bestArea) {
                    bestArea = areas[j];
                    bestParent = (NSInteger)j;
                }
            }
        }
        parentIdx[i] = bestParent;
    }
    NSMutableArray *roots = [NSMutableArray array];
    for (NSUInteger i = 0; i < n; ++i) {
        NSInteger p = parentIdx[i];
        if (p >= 0 && (NSUInteger)p < n) {
            [(NSMutableArray *)clones[(NSUInteger)p][@"children"] addObject:clones[i]];
        } else {
            [roots addObject:clones[i]];
        }
    }
    free(rects);
    free(areas);
    free(hasRect);
    free(parentIdx);
    return roots;
}

static BOOL zxIsLivePID(pid_t pid)
{
    if (pid <= 0 || pid > 99999) return NO;
    return kill(pid, 0) == 0 || errno == EPERM;
}

#include "Visible2095Capture.inc"

static pid_t zxPIDFromObject(id object)
{
    if (!object) return 0;
    for (NSString *name in @[@"pid", @"processIdentifier"]) {
        SEL selector = NSSelectorFromString(name);
        if (![object respondsToSelector:selector]) continue;
        NSMethodSignature *signature = [object methodSignatureForSelector:selector];
        if (!signature || (signature.methodReturnType[0] != 'i' && signature.methodReturnType[0] != 'I')) continue;
        NSInvocation *call = [NSInvocation invocationWithMethodSignature:signature];
        call.target = object;
        call.selector = selector;
        [call invoke];
        pid_t pid = 0;
        [call getReturnValue:&pid];
        if (zxIsLivePID(pid)) return pid;
    }
    return 0;
}

static void zxInitializeLegacyRuntime(void)
{
    void *frontBoard = dlopen("/System/Library/PrivateFrameworks/AXFrontBoardUtils.framework/AXFrontBoardUtils", RTLD_LAZY);
    if (frontBoard) zxFocusedPID = (ZXFocusedPID)dlsym(frontBoard, "AXFrontBoardFocusedAppPID");
    zxAppAXEnabled = (ZXAppAXEnabled)dlsym(RTLD_DEFAULT, "_AXSApplicationAccessibilityEnabled");
    zxAppAXSetEnabled = (ZXAppAXSetEnabled)dlsym(RTLD_DEFAULT, "_AXSApplicationAccessibilitySetEnabled");
    // The successful FrontBoard handle stays open for the lifetime of its symbol.
    const char *frameworks[] = {
        "/System/Library/PrivateFrameworks/AXRuntime.framework/AXRuntime",
        "/System/Library/Frameworks/Accessibility.framework/Accessibility",
        "/System/Library/PrivateFrameworks/Accessibility.framework/Accessibility"
    };
    for (NSUInteger i = 0; i < sizeof(frameworks) / sizeof(frameworks[0]); ++i) {
        void *candidate = dlopen(frameworks[i], RTLD_LAZY | RTLD_GLOBAL);
        if (!candidate) continue;
        ZXCreateApplication nextCreate = (ZXCreateApplication)dlsym(candidate, "AXUIElementCreateApplication");
        if (!nextCreate) nextCreate = (ZXCreateApplication)dlsym(candidate, "_AXUIElementCreateAppElementWithPid");
        ZXCopyAttribute nextCopy = (ZXCopyAttribute)dlsym(candidate, "AXUIElementCopyAttributeValue");
        if (nextCreate && nextCopy) {
            zxCreateApplication = nextCreate;
            zxCopyAttribute = nextCopy;
            zxSetRequestingClient = (ZXSetRequestingClient)dlsym(candidate, "__AXSetRequestingClient");
            zxValueTypeID = (ZXValueTypeID)dlsym(candidate, "AXValueGetTypeID");
            zxValueType = (ZXValueType)dlsym(candidate, "AXValueGetType");
            zxValueGet = (ZXValueGet)dlsym(candidate, "AXValueGetValue");
            zxAssociatePID = (ZXAssociatePID)dlsym(candidate, "_AXAddAssociatedPid");
            zxSetMessagingTimeout = (ZXSetTimeout)dlsym(candidate, "AXUIElementSetMessagingTimeout");
            // Keep only the selected AX image pinned; every rejected load is balanced.
            break;
        }
        dlclose(candidate);
    }
}

NSData *zxCopyAccessibilityTreeWithBudget(NSTimeInterval budget, NSError **error)
{
    return zxCopyAccessibilityTreeWithOptions(budget, ZXAXAttributeScopeNumeric, NO, error);
}

NSData *zxCopyAccessibilityTreeWithOptions(NSTimeInterval budget, ZXAXAttributeScope attrScope, BOOL probeCounts, NSError **error)
{
    return zxCopyAccessibilityTreeWithExtras(budget, attrScope, probeCounts, nil, error);
}

NSData *zxCopyAccessibilityTreeWithExtras(NSTimeInterval budget, ZXAXAttributeScope attrScope, BOOL probeCounts, NSDictionary *extraOptions, NSError **error)
{
    double startedAt = zxAXQueueMonotonicSeconds();
    double totalMainQueueWait = 0.0;
    if (!isfinite(budget) || budget < 0.1 || budget > 30.0) {
        if (error) *error = [NSError errorWithDomain:@"IOSSFPAX" code:6
                                            userInfo:@{NSLocalizedDescriptionKey: @"AX budget must be 100 to 30000 milliseconds"}];
        return nil;
    }
    if ((attrScope & ZXAXAttributeScopeBoth) == 0) attrScope = ZXAXAttributeScopeNumeric;
    BOOL compactAttrs = [extraOptions[@"compactAttrs"] isKindOfClass:[NSNumber class]] &&
                        [extraOptions[@"compactAttrs"] boolValue];
    NSUInteger maxAttempts = 4;
    if ([extraOptions[@"maxAttempts"] isKindOfClass:[NSNumber class]]) {
        NSInteger rawAttempts = [extraOptions[@"maxAttempts"] integerValue];
        if (rawAttempts >= 1 && rawAttempts <= 4) maxAttempts = (NSUInteger)rawAttempts;
    }
    NSDictionary *filterDict = [extraOptions[@"filter"] isKindOfClass:[NSDictionary class]] ? extraOptions[@"filter"] : nil;
    NSUInteger filterIndex = 0;
    if ([filterDict[@"index"] isKindOfClass:[NSNumber class]] && [filterDict[@"index"] integerValue] > 0) {
        filterIndex = (NSUInteger)[filterDict[@"index"] integerValue];
    }
    ZXSocketClientClosedCheck clientClosed = zxSocketCurrentRequestClosedCheck();
    if (clientClosed()) return nil;
    dispatch_once(&zxLegacyRuntimeOnce, ^{ zxInitializeLegacyRuntime(); });
    ZXFocusedPID focusedPID = zxFocusedPID;
    __block pid_t pid = 0;
    __block NSString *pidSource = @"none";
    __block BOOL preferFrontMost = NO;
    __block double foregroundEnteredAt = 0;
    void (^readForegroundPID)(void) = ^{
        if (clientClosed()) { foregroundEnteredAt = zxAXQueueMonotonicSeconds(); return; }
        foregroundEnteredAt = zxAXQueueMonotonicSeconds();
        pid = (!preferFrontMost && focusedPID) ? zxUnpackFocusedPID(focusedPID) : 0;
        pidSource = @"focused";
        if (!zxIsLivePID(pid)) {
            id app = getFrontMostApplication();
            pid = zxPIDFromObject(app);
            pidSource = @"frontmost";
            if (!pid && [app respondsToSelector:@selector(processState)]) {
                id state = ((id (*)(id, SEL))objc_msgSend)(app, @selector(processState));
                pid = zxPIDFromObject(state);
                pidSource = @"processState";
            }
            NSString *bundleID = nil;
            if ([app respondsToSelector:@selector(bundleIdentifier)]) {
                bundleID = ((id (*)(id, SEL))objc_msgSend)(app, @selector(bundleIdentifier));
            }
            if (!zxIsLivePID(pid) && (!app || [bundleID isEqualToString:@"com.apple.springboard"])) {
                pid = getpid();
                pidSource = @"springboard";
            }
        }
    };
    if ([NSThread isMainThread]) readForegroundPID();
    else {
        double submittedAt = zxAXQueueMonotonicSeconds();
        dispatch_sync(dispatch_get_main_queue(), readForegroundPID);
        double queueWait = foregroundEnteredAt - submittedAt;
        if (queueWait > 0) totalMainQueueWait += queueWait;
        if (queueWait > 1.0)
            zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP mainQueue AX foregroundPID wait=%.3fs", queueWait]);
    }
    if (clientClosed()) return nil;
    ZXCreateApplication create = zxCreateApplication;
    if (pid <= 0 || !create || !zxCopyAttribute) {
        if (error) *error = [NSError errorWithDomain:@"IOSSFPAX" code:1
                                            userInfo:@{NSLocalizedDescriptionKey: @"AX runtime or foreground PID unavailable"}];
        return nil;
    }
    ZXAssociatePID associate = zxAssociatePID;
    ZXSetTimeout setTimeout = zxSetMessagingTimeout;
    __block NSUInteger count = 0;
    __block NSUInteger candidateCount = 0;
    __block NSMutableDictionary *sourceCounts = nil;
    __block BOOL limitReached = NO;
    __block BOOL filterMatched = NO;
    __block NSDictionary *tree = nil;
    __block NSString *failure = nil;
    const useconds_t delays[] = {150000, 450000, 900000};
    for (NSUInteger attempt = 0; attempt < maxAttempts; ++attempt) {
        if (clientClosed()) return nil;
        if (attempt > 0) {
            if ([NSThread isMainThread]) readForegroundPID();
            else {
                double submittedAt = zxAXQueueMonotonicSeconds();
                dispatch_sync(dispatch_get_main_queue(), readForegroundPID);
                double queueWait = foregroundEnteredAt - submittedAt;
                if (queueWait > 0) totalMainQueueWait += queueWait;
            }
            if (clientClosed()) return nil;
        }
        __block double captureEnteredAt = 0;
        void (^capture)(void) = ^{
            if (clientClosed()) { captureEnteredAt = zxAXQueueMonotonicSeconds(); return; }
            captureEnteredAt = zxAXQueueMonotonicSeconds();
            failure = nil;
            if (!zxIsLivePID(pid)) {
                failure = @"AX foreground PID unavailable";
                return;
            }
            int axState = zxEnsureApplicationAccessibilityEnabled(attempt > 0);
            zxAssociatePIDOnMain(associate, pid);
            if (zxSetRequestingClient) zxSetRequestingClient(2);
            CFTypeRef application = create(pid);
            if (!application) {
                failure = @"AX application element unavailable";
                return;
            }
            if (setTimeout) setTimeout(application, zxLegacyMessagingTimeout(budget));
            sourceCounts = [@{@"2095": [NSNull null], @"3015": [NSNull null]} mutableCopy];
            ZXAXFilterState filterState = { filterDict, filterIndex, 0, NO };
            tree = zxNode(application, 0, &count, &candidateCount, &limitReached, budget,
                          sourceCounts, attrScope, probeCounts, compactAttrs,
                          filterDict.count ? &filterState : NULL);
            filterMatched = filterState.matched;
            if (count <= 1 && !filterMatched) {
                zxInvalidateAssociatedPIDCache();
                if (attempt == 0 && [pidSource isEqualToString:@"focused"]) {
                    preferFrontMost = YES;
                }
                if (attempt + 1 == maxAttempts) {
                    NSMutableArray *details = [NSMutableArray array];
                    [details addObject:[NSString stringWithFormat:@"pidSource=%@", pidSource ?: @"none"]];
                    [details addObject:[NSString stringWithFormat:@"axEnabled=%d", axState]];
                    if (setTimeout) setTimeout(application, 0.25f);
                    const uint32_t numericIDs[] = {3015, 3025, 3022, 3029, 3031, 3032, 5001};
                    CFAbsoluteTime diagnosticDeadline = CFAbsoluteTimeGetCurrent() + 0.6;
                    for (NSUInteger i = 0; i < sizeof(numericIDs) / sizeof(numericIDs[0]) &&
                                           CFAbsoluteTimeGetCurrent() < diagnosticDeadline; ++i) {
                        CFTypeRef value = NULL;
                        if (zxSetRequestingClient) zxSetRequestingClient(2);
                        int32_t status = zxCopyAttribute(application, (CFStringRef)(uintptr_t)numericIDs[i], &value);
                        CFIndex size = value && CFGetTypeID(value) == CFArrayGetTypeID()
                            ? CFArrayGetCount((CFArrayRef)value) : (value ? 1 : 0);
                        [details addObject:[NSString stringWithFormat:@"%u=%d/%ld", numericIDs[i], status, (long)size]];
                        if (value) CFRelease(value);
                    }
                    failure = [NSString stringWithFormat:@"AX application pid=%d returned no child elements (%@)",
                               pid, [details componentsJoinedByString:@", "]];
                } else {
                    failure = [NSString stringWithFormat:@"AX application pid=%d returned no child elements (pidSource=%@, axEnabled=%d)",
                               pid, pidSource ?: @"none", axState];
                }
            }
            CFRelease(application);
        };
        BOOL isSelfPID = (pid == getpid());
        if ([NSThread isMainThread] || !isSelfPID) capture();
        else {
            double submittedAt = zxAXQueueMonotonicSeconds();
            dispatch_sync(dispatch_get_main_queue(), capture);
            double queueWait = captureEnteredAt - submittedAt;
            if (queueWait > 0) totalMainQueueWait += queueWait;
            if (queueWait > 1.0)
                zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP mainQueue AX capture wait=%.3fs", queueWait]);
        }
        if (clientClosed()) return nil;
        if (count > 1 || filterMatched || [failure isEqualToString:@"AX application element unavailable"]) break;
        if (attempt + 1 < maxAttempts && ![NSThread isMainThread]) usleep(delays[attempt < 3 ? attempt : 2]);
    }
    if (count <= 1 && !filterMatched) {
        if (error) *error = [NSError errorWithDomain:@"IOSSFPAX"
                                                code:[failure isEqualToString:@"AX application element unavailable"] ? 2 : 3
                                            userInfo:@{NSLocalizedDescriptionKey: failure ?: @"AX candidates empty"}];
        return nil;
    }
    double elapsedMs = (zxAXQueueMonotonicSeconds() - startedAt) * 1000.0;
    BOOL buildGeoTree = [extraOptions[@"buildGeometryTree"] isKindOfClass:[NSNumber class]] &&
                        [extraOptions[@"buildGeometryTree"] boolValue];
    NSDictionary *finalRoot = tree ?: @{};
    if (buildGeoTree && [finalRoot[@"children"] isKindOfClass:[NSArray class]]) {
        NSMutableDictionary *mutableRoot = [finalRoot mutableCopy];
        NSMutableArray *newChildren = [NSMutableArray array];
        for (id child in finalRoot[@"children"]) {
            if ([child isKindOfClass:[NSDictionary class]] &&
                [child[@"role"] isEqualToString:@"AXCandidateGroup"] &&
                [child[@"children"] isKindOfClass:[NSArray class]]) {
                NSMutableDictionary *groupCopy = [child mutableCopy];
                groupCopy[@"children"] = zxBuildGeometryHierarchy(child[@"children"]);
                [newChildren addObject:groupCopy];
            } else {
                [newChildren addObject:child];
            }
        }
        mutableRoot[@"children"] = newChildren;
        finalRoot = mutableRoot;
    }
    int curOrientation = [Screen getCachedScreenOrientation];
    if (curOrientation < 1 || curOrientation > 4) curOrientation = 1;
    NSMutableDictionary *payload = [@{@"pid": @(pid), @"count": @(count),
                                      @"candidateCount": @(candidateCount),
                                      @"sourceCounts": sourceCounts ?: @{},
                                      @"mode": @"legacy",
                                      @"orientation": @(curOrientation),
                                      @"attrScope": zxAttrScopeName(attrScope),
                                      @"probeCounts": @(probeCounts),
                                      @"budgetMs": @(budget * 1000),
                                      @"elapsedMs": @(elapsedMs),
                                      @"mainQueueWaitMs": @(totalMainQueueWait * 1000.0),
                                      @"limitReached": @(limitReached),
                                      @"root": finalRoot} mutableCopy];
    if (buildGeoTree) payload[@"geometryTree"] = @YES;
    if (filterDict.count) payload[@"filterMatched"] = @(filterMatched);
    @try {
        id safePayload = [NSJSONSerialization isValidJSONObject:payload] ? payload : zxSanitizeJSONValue(payload);
        return [NSJSONSerialization dataWithJSONObject:safePayload options:0 error:error];
    } @catch (NSException *exception) {
        zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP task=32 jsonSerialize exception=%@ reason=%@",
                            exception.name, exception.reason]);
        if (error) *error = [NSError errorWithDomain:@"IOSSFPAX" code:4
                                            userInfo:@{NSLocalizedDescriptionKey: exception.reason ?: @"AX JSON serialization exception"}];
        return nil;
    }
}

// Task34 has its own pinned runtime, request context and absolute deadline.
#include "PointCapture.inc"
