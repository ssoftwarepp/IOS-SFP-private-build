// macOS native fixture for Task34 direct hit, retry, leaf, and diagnostics.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <unistd.h>
#import <signal.h>
#import <errno.h>
#include <assert.h>
#include <stdint.h>
#include <string.h>

typedef CFTypeRef (*ZXCreateApplication)(pid_t);
typedef int32_t (*ZXCopyAttribute)(CFTypeRef, CFStringRef, CFTypeRef *);
typedef int32_t (*ZXSetTimeout)(CFTypeRef, float);
typedef CFTypeID (*ZXValueTypeID)(void);
typedef int32_t (*ZXValueType)(CFTypeRef);
typedef Boolean (*ZXValueGet)(CFTypeRef, int32_t, void *);
typedef pid_t (*ZXFocusedPID)(void);
typedef void (*ZXAssociatePID)(pid_t,pid_t,int);
typedef void (*ZXSetRequestingClient)(uint32_t);
static BOOL zxIsLivePID(pid_t pid) { return pid > 0; }
static pid_t zxPIDFromObject(id object) { (void)object; return getpid(); }
static id getFrontMostApplication(void) { return nil; }
#define ZX_POINT_TEST 1
int zxPointEncoderFault=0;
unsigned zxPointEncoderCalls=0;
#include "../../pccontrol/PointCapture.inc"

static int32_t fixtureTimeout(CFTypeRef element,float seconds) {
    (void)element; return seconds > 0 ? 0 : -1;
}
static int fixtureVariant=0;
static int32_t fixtureCopy(CFTypeRef element,CFStringRef key,CFTypeRef *out) {
    (void)element;
    uintptr_t raw=(uintptr_t)key;
    if (raw == 5019) *out=CFRetain(fixtureVariant ? CFSTR("switch-id") : CFSTR("button-id"));
    else if (raw == 2001) *out=CFRetain(fixtureVariant ? CFSTR("切换") : CFSTR("中文按钮"));
    else if (raw == 2006) *out=CFRetain(CFSTR("42"));
    else if (raw == 5003) *out=CFRetain(CFSTR("AXNativeButton"));
    else if (raw == 2021 || raw == 2123) {
        int64_t number=raw == 2021 ? (fixtureVariant ? 92 : 91) : (fixtureVariant ? 3 : 2);
        *out=CFNumberCreate(kCFAllocatorDefault,kCFNumberSInt64Type,&number);
    } else if (raw < 65536) *out=NULL;
    else if (CFEqual(key,CFSTR("AXRole"))) *out=CFRetain(fixtureVariant ? CFSTR("AXSwitch") : CFSTR("AXButton"));
    else if (CFEqual(key,CFSTR("AXSubrole"))) *out=CFRetain(CFSTR("AXCloseButton"));
    else if (CFEqual(key,CFSTR("AXHelp"))) *out=CFRetain(CFSTR("Close"));
    else if (CFEqual(key,CFSTR("AXDescription"))) *out=CFRetain(CFSTR("Description"));
    else if (CFEqual(key,CFSTR("AXTitle"))) *out=CFRetain(CFSTR("Title"));
    else if (CFEqual(key,CFSTR("AXEnabled"))) *out=CFRetain(kCFBooleanTrue);
    else if (CFEqual(key,CFSTR("AXFocused"))) *out=CFRetain(kCFBooleanFalse);
    else *out=NULL;
    return *out ? 0 : -25212;
}

static CFTypeRef fixtureAppRoot;
static CFTypeRef fixtureRetryRoot;
static CFTypeRef fixtureAppElement;
static CFTypeRef fixtureRetryElement;
static unsigned fixtureAppCreates;
static unsigned fixtureDirectHits;
static unsigned fixtureTimeouts;
static char fixtureOrder[5];
static unsigned fixtureOrderLength;
static int fixtureCaptureCase;

enum {
    fixtureAppSuccess,
    fixtureRetrySuccess25202,
    fixtureRetrySuccess25204,
    fixtureRetrySuccess25215,
    fixtureRetryFail25202,
    fixtureRetryFail25204,
    fixtureRetryFail25215,
    fixtureRetryNullElement,
    fixtureOtherFailure
};
static BOOL fixtureShouldRetry(void) {
    return fixtureCaptureCase != fixtureAppSuccess && fixtureCaptureCase != fixtureOtherFailure;
}
static BOOL fixtureRetrySucceeds(void) {
    return fixtureCaptureCase >= fixtureRetrySuccess25202 &&
           fixtureCaptureCase <= fixtureRetrySuccess25215;
}
static int32_t fixtureFirstStatus(void) {
    if (fixtureCaptureCase == fixtureAppSuccess) return 0;
    if (fixtureCaptureCase == fixtureOtherFailure) return -25201;
    if (fixtureCaptureCase == fixtureRetrySuccess25204 ||
        fixtureCaptureCase == fixtureRetryFail25204) return -25204;
    if (fixtureCaptureCase == fixtureRetrySuccess25215 ||
        fixtureCaptureCase == fixtureRetryFail25215) return -25215;
    return -25202;
}
static CFTypeRef fixtureCreateApp(pid_t pid) {
    assert(pid == getpid());
    ++fixtureAppCreates;
    if (fixtureAppCreates == 1) return CFRetain(fixtureAppRoot);
    assert(fixtureShouldRetry() && fixtureAppCreates == 2);
    assert(CFGetRetainCount(fixtureAppElement) == 1);
    fixtureRetryRoot=CFDataCreateMutable(kCFAllocatorDefault,0);
    assert(fixtureRetryRoot && fixtureRetryRoot != fixtureAppRoot);
    return CFRetain(fixtureRetryRoot);
}
static CFTypeRef fixtureCreateSystem(void) {
    assert(0 && "system-wide root must not be created");
    return NULL;
}
static int32_t fixtureCaptureTimeout(CFTypeRef root,float seconds) {
    assert(root == fixtureAppRoot || root == fixtureRetryRoot ||
           root == fixtureAppElement || root == fixtureRetryElement);
    assert(seconds > 0 && seconds <= 1.0f);
    ++fixtureTimeouts;
    return 0;
}
static void fixtureRecord(char step) {
    assert(fixtureOrderLength < sizeof(fixtureOrder)-1);
    fixtureOrder[fixtureOrderLength++]=step;
    fixtureOrder[fixtureOrderLength]=0;
}
static int32_t fixtureHit(CFTypeRef root,CFTypeRef *out,float x,float y) {
    assert(x == 17.25f && y == 29.5f);
    assert(*out == NULL);
    ++fixtureDirectHits;
    if (fixtureDirectHits == 1) {
        assert(root == fixtureAppRoot);
        fixtureRecord('D');
        *out=CFRetain(fixtureAppElement);
        return fixtureFirstStatus();
    }
    assert(fixtureShouldRetry() && fixtureDirectHits == 2);
    assert(root == fixtureRetryRoot && root != fixtureAppRoot);
    assert(CFGetRetainCount(fixtureAppElement) == 1);
    fixtureRecord('R');
    if (fixtureCaptureCase != fixtureRetryNullElement) *out=CFRetain(fixtureRetryElement);
    return fixtureRetrySucceeds() || fixtureCaptureCase == fixtureRetryNullElement ? 0 : -25212;
}
static int32_t fixtureHitWithParams(CFTypeRef root,CFTypeRef *out,int32_t flags,float x,float y) {
    (void)root; (void)out; (void)flags; (void)x; (void)y;
    assert(0 && "WithParams must not be called");
    return -25212;
}
static void fixtureTestCapture(int scenario) {
    fixtureCaptureCase=scenario;
    fixtureAppCreates=fixtureDirectHits=fixtureTimeouts=fixtureOrderLength=0;
    fixtureOrder[0]=0;
    fixtureAppRoot=CFDataCreateMutable(kCFAllocatorDefault,0);
    fixtureRetryRoot=NULL;
    fixtureAppElement=CFDataCreateMutable(kCFAllocatorDefault,0);
    fixtureRetryElement=CFDataCreateMutable(kCFAllocatorDefault,0);
    ZXPointRuntime table={};
    table.create=fixtureCreateApp;
    table.createSystemWide=fixtureCreateSystem;
    table.hit=fixtureHit;
    table.hitWithParams=fixtureHitWithParams;
    table.copy=fixtureCopy;
    table.timeout=fixtureCaptureTimeout;
    ZXPointContext *context=[ZXPointContext new];
    context->runtime=&table;
    context->start=zxPointNow();
    context->point=CGPointMake(17.25,29.5);
    fixtureVariant=0;
    zxPointCapture(context);

    BOOL retry=fixtureShouldRetry();
    BOOL success=scenario == fixtureAppSuccess || fixtureRetrySucceeds();
    int32_t finalStatus=scenario == fixtureAppSuccess ? 0 :
        scenario == fixtureOtherFailure ? -25201 :
        scenario == fixtureRetryNullElement ? 0 :
        success ? 0 : -25212;
    assert(strcmp(fixtureOrder,retry ? "DR" : "D") == 0);
    assert(fixtureAppCreates == (retry ? 2U : 1U));
    assert(fixtureDirectHits == (retry ? 2U : 1U));
    if (success) assert(fixtureTimeouts > (retry ? 2U : 1U));
    else assert(fixtureTimeouts == (retry ? 2U : 1U));
    assert(context->pid == getpid());
    assert(context->running && context->inFlight);
    assert(context->appHitStatus == fixtureFirstStatus());
    assert(context->directRetryTried == retry);
    assert(context->directRetryStatus == (retry ? finalStatus : INT32_MIN));
    assert(context->axStatus == finalStatus);
    assert(context->systemHitStatus == INT32_MIN);
    assert(context->systemParamsStatus == INT32_MIN);
    assert(context->appParamsStatus == INT32_MIN);
    assert(!context->systemRootAvailable && !context->systemRootTried && !context->appParamsTried);
    assert(context->claimed == !success);
    assert(context->code == (success ? 0 : (scenario == fixtureRetryNullElement ? 3408 : 3407)));
    assert([context->lastStage isEqual:success ? @"node-build" : @"native-hit-test"]);
    NSDictionary *attempts=zxPointAttemptsLocked(context);
    assert([attempts[@"applicationHitStatus"] intValue] == fixtureFirstStatus());
    assert([attempts[@"directRetryTried"] boolValue] == retry);
    assert(retry ? [attempts[@"directRetryStatus"] intValue] == finalStatus :
           attempts[@"directRetryStatus"] == [NSNull null]);
    assert(attempts[@"systemWithParamsStatus"] == [NSNull null]);
    assert(attempts[@"applicationWithParamsStatus"] == [NSNull null]);
    assert(![attempts[@"systemRootTried"] boolValue]);
    assert(![attempts[@"applicationWithParamsTried"] boolValue]);
    assert([attempts[@"hitRoot"] isEqual:@"application"]);
    assert([attempts[@"hitMode"] isEqual:retry ? @"application-direct-retry" : @"application-direct"]);
    if (success) {
        assert([context->leaf[@"role"] isEqual:@"AXButton"]);
        assert([context->leaf[@"label"] isEqual:@"中文按钮"]);
        assert([context->leaf[@"identifier"] isEqual:@"button-id"]);
    } else {
        assert(context->leaf == nil);
        NSString *description=zxPointErrorDescriptionDetails(context->code,context->axStatus,
            context->pid,context->lastStage,context->inFlight,0,&table,attempts);
        NSRange marker=[description rangeOfString:@"diagnostics="];
        assert(marker.location != NSNotFound);
        NSData *bytes=[[description substringFromIndex:NSMaxRange(marker)] dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *payload=[NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
        assert([payload[@"axStatus"] intValue] == finalStatus);
        assert([payload[@"applicationHitStatus"] intValue] == fixtureFirstStatus());
        assert([payload[@"directRetryTried"] boolValue] == retry);
        assert(retry ? [payload[@"directRetryStatus"] intValue] == finalStatus :
               payload[@"directRetryStatus"] == [NSNull null]);
    }
    assert(CFGetRetainCount(fixtureAppRoot) == 1);
    assert(CFGetRetainCount(fixtureAppElement) == 1);
    assert(CFGetRetainCount(fixtureRetryElement) == 1);
    if (retry) assert(CFGetRetainCount(fixtureRetryRoot) == 1);
    CFRelease(fixtureAppRoot);
    CFRelease(fixtureAppElement);
    CFRelease(fixtureRetryElement);
    if (retry) CFRelease(fixtureRetryRoot);
    fixtureAppRoot=fixtureRetryRoot=fixtureAppElement=fixtureRetryElement=NULL;
}

int main(void) {
    @autoreleasepool {
        ZXPointRuntime table={}; table.copy=fixtureCopy; table.timeout=fixtureTimeout;
        ZXPointContext *context=[ZXPointContext new];
        context->runtime=&table;
        context->start=zxPointNow(); context->running=YES;
        NSDictionary *leaf=zxPointLeaf(context,CFSTR("synthetic element"));
        assert([leaf[@"role"] isEqual:@"AXButton"]);
        assert([leaf[@"subrole"] isEqual:@"AXCloseButton"]);
        assert([leaf[@"hint"] isEqual:@"Close"]);
        assert([leaf[@"description"] isEqual:@"Description"]);
        assert([leaf[@"title"] isEqual:@"Title"]);
        assert([leaf[@"label"] isEqual:@"中文按钮"]);
        assert([leaf[@"identifier"] isEqual:@"button-id"]);
        assert([leaf[@"windowContextId"] intValue] == 91);
        assert([leaf[@"displayId"] intValue] == 2);
        assert([leaf[@"enabled"] boolValue]);
        assert(![leaf[@"focused"] boolValue]);
        assert([leaf[@"children"] count] == 0);
        fixtureVariant=1;
        ZXPointContext *other=[ZXPointContext new];
        other->runtime=&table;
        other->start=zxPointNow(); other->running=YES;
        NSDictionary *switchLeaf=zxPointLeaf(other,CFSTR("second direct element"));
        assert([switchLeaf[@"role"] isEqual:@"AXSwitch"]);
        assert([switchLeaf[@"label"] isEqual:@"切换"]);
        assert([switchLeaf[@"identifier"] isEqual:@"switch-id"]);
        assert([switchLeaf[@"windowContextId"] intValue] == 92);
        assert([switchLeaf[@"displayId"] intValue] == 3);
        fixtureTestCapture(fixtureAppSuccess);
        fixtureTestCapture(fixtureRetrySuccess25202);
        fixtureTestCapture(fixtureRetrySuccess25204);
        fixtureTestCapture(fixtureRetrySuccess25215);
        fixtureTestCapture(fixtureRetryFail25202);
        fixtureTestCapture(fixtureRetryFail25204);
        fixtureTestCapture(fixtureRetryFail25215);
        fixtureTestCapture(fixtureRetryNullElement);
        fixtureTestCapture(fixtureOtherFailure);
        for (int fault=1;fault<=3;++fault) {
            zxPointEncoderFault=fault; zxPointEncoderCalls=0;
            NSDictionary *retryAttempts=@{@"applicationHitStatus":@(-25204),
                @"directRetryStatus":@(-25212),@"directRetryTried":@YES};
            NSString *description=zxPointErrorDescriptionDetails(3407,-25212,42,
                @"native-hit-test",YES,5000000ULL,&table,retryAttempts);
            assert(zxPointEncoderCalls == 1);
            NSRange marker=[description rangeOfString:@"diagnostics="];
            assert(marker.location != NSNotFound);
            NSData *bytes=[[description substringFromIndex:NSMaxRange(marker)] dataUsingEncoding:NSUTF8StringEncoding];
            assert(bytes.length <= 32768);
            NSDictionary *payload=[NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil];
            assert([payload[@"schemaVersion"] intValue] == 1);
            assert([payload[@"task"] intValue] == 34);
            assert([payload[@"stage"] isEqual:@"native-hit-test"]);
            assert([payload[@"lastStage"] isEqual:@"native-hit-test"]);
            assert([payload[@"errorCode"] intValue] == 3407);
            assert([payload[@"pid"] intValue] == 42);
            assert([payload[@"axStatus"] intValue] == -25212);
            assert([payload[@"applicationHitStatus"] intValue] == -25204);
            assert([payload[@"directRetryStatus"] intValue] == -25212);
            assert([payload[@"directRetryTried"] boolValue]);
            assert([payload[@"truncated"] boolValue]);
        }
        NSString *emptyStatus=zxPointASCIIErrorJSON(3411,INT32_MIN,0,@"runtime-load",nil);
        NSDictionary *emptyPayload=[NSJSONSerialization JSONObjectWithData:
            [emptyStatus dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        assert(emptyPayload[@"axStatus"] == [NSNull null]);
        assert([emptyPayload[@"errorCode"] intValue] == 3411);
        assert([emptyPayload[@"lastStage"] isEqual:@"runtime-load"]);
    }
    return 0;
}
