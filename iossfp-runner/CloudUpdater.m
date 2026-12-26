#import "CloudUpdater.h"
#import "SFBCrypto.h"

#include <roothide.h>
#import <CommonCrypto/CommonHMAC.h>
#import <Security/Security.h>
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

#ifndef ZX_PLATFORM_VERSION
#define ZX_PLATFORM_VERSION "1.0.2-sfp39"
#endif

NSString *const SFBCloudConfigPath = @"/var/mobile/Library/IOS-SFP/config/tweak/cloud_update.plist";
NSString *const SFBCloudErrorDomain = @"com.iossfp.cloud";

static NSString *const kDeviceIdPath = @"/var/mobile/Library/IOS-SFP/config/tweak/device_id";
static NSString *const kDeviceSealKeyPath = @"/var/mobile/Library/IOS-SFP/config/tweak/.device_seal.key";
static NSString *const kAutoPinnedCAPath = @"/var/mobile/Library/IOS-SFP/config/tweak/server_ca.pem";
static NSString *const kScriptsRoot = @"/var/mobile/Library/IOS-SFP/scripts";
static const uint64_t kMaxUIZipTotalUnpacked = 4ULL * 1024ULL * 1024ULL;
static const NSUInteger kMaxUIZipFiles = 32;

static NSError *SFBCloudError(SFBCloudErrorCode code, NSString *msg) {
    return [NSError errorWithDomain:SFBCloudErrorDomain
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: msg ?: @"云更新错误"}];
}

static NSRecursiveLock *SFBCloudSyncLock(void) {
    static NSRecursiveLock *lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [[NSRecursiveLock alloc] init];
    });
    return lock;
}

static BOOL SFBWriteAtomicFile(NSString *path, NSData *data, mode_t mode, NSError **error) {
    if (!path.length || !data) {
        if (error) *error = SFBCloudError(SFBCloudErrorIO, @"写入路径或内容为空");
        return NO;
    }
    NSString *parent = [path stringByDeletingLastPathComponent];
    if (parent.length > 0) {
        [[NSFileManager defaultManager] createDirectoryAtPath:parent
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
    }
    NSString *tmp = [path stringByAppendingString:@".zxt_tmp"];
    int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, mode);
    if (fd < 0) {
        int e = errno;
        if (error) *error = SFBCloudError(SFBCloudErrorIO, [NSString stringWithFormat:@"创建临时文件失败 (%s)", strerror(e)]);
        return NO;
    }
    fchmod(fd, mode);
    const uint8_t *p = (const uint8_t *)data.bytes;
    size_t left = data.length;
    BOOL ok = YES;
    int lastErr = 0;
    while (left > 0) {
        ssize_t w = write(fd, p, left);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) { lastErr = (w < 0) ? errno : EIO; ok = NO; break; }
        p += w;
        left -= (size_t)w;
    }
    close(fd);
    if (!ok || rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) != 0) {
        int e = ok ? errno : lastErr;
        unlink(tmp.fileSystemRepresentation);
        if (error) *error = SFBCloudError(SFBCloudErrorIO, [NSString stringWithFormat:@"写入文件失败 (%s)", strerror(e)]);
        return NO;
    }
    chmod(path.fileSystemRepresentation, mode);
    return YES;
}

static BOOL SFBWritePrivateData(NSString *path, NSData *data) {
    return SFBWriteAtomicFile(path, data, 0600, NULL);
}

static void SFBMakeBundleOwnedByMobile(NSString *bundlePath) {
    if (!bundlePath.length) return;
    uid_t mobileUid = 501;
    gid_t mobileGid = 501;
    struct passwd *pw = getpwnam("mobile");
    if (pw) {
        mobileUid = pw->pw_uid;
        mobileGid = pw->pw_gid;
    }
    chown(bundlePath.fileSystemRepresentation, mobileUid, mobileGid);
    chmod(bundlePath.fileSystemRepresentation, 0755);

    NSFileManager *fm = [NSFileManager defaultManager];
    NSDirectoryEnumerator *it = [fm enumeratorAtPath:bundlePath];
    NSString *rel = nil;
    while ((rel = [it nextObject]) != nil) {
        NSString *full = [bundlePath stringByAppendingPathComponent:rel];
        NSString *last = rel.lastPathComponent;
        if ([last isEqualToString:@".key.enc"]) {
            // Keep offline sealed key readable only by root while allowing mobile to delete parent bundle.
            chown(full.fileSystemRepresentation, 0, 0);
            chmod(full.fileSystemRepresentation, 0600);
            continue;
        }
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&isDir]) {
            chown(full.fileSystemRepresentation, mobileUid, mobileGid);
            chmod(full.fileSystemRepresentation, isDir ? 0755 : 0644);
        }
    }
}

static BOOL SFBSaveCloudConfig(NSDictionary *cfg) {
    if (![cfg isKindOfClass:[NSDictionary class]]) return NO;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:cfg
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:nil];
    return data ? SFBWritePrivateData(SFBCloudConfigPath, data) : NO;
}

NSString *SFBCurrentPlatformVersion(void) {
    return @ZX_PLATFORM_VERSION;
}

NSString *SFBCurrentJailbreakScheme(void) {
    NSString *resolved = jbroot(@"/usr/libexec/iossfp-runner");
    if ([resolved hasPrefix:@"/var/jb/"]) return @"rootless";
    if ([resolved rangeOfString:@".jbroot-"].location != NSNotFound) return @"roothide";
    return @"rootless";
}

static NSArray<NSNumber *> *SFBVersionTuple(NSString *ver) {
    NSMutableArray<NSNumber *> *nums = [NSMutableArray array];
    if (![ver isKindOfClass:[NSString class]] || ver.length == 0) return @[@0, @0, @0, @0];
    NSArray<NSString *> *dashParts = [ver componentsSeparatedByString:@"-"];
    NSArray<NSString *> *dots = [dashParts[0] componentsSeparatedByString:@"."];
    for (NSUInteger i = 0; i < 3; i++) {
        NSInteger v = (i < dots.count) ? [dots[i] integerValue] : 0;
        [nums addObject:@(v)];
    }
    NSInteger sfpNum = 0;
    for (NSUInteger i = 1; i < dashParts.count; i++) {
        NSString *p = dashParts[i].lowercaseString;
        if ([p hasPrefix:@"sfp"]) {
            sfpNum = [[p substringFromIndex:3] integerValue];
            break;
        }
    }
    [nums addObject:@(sfpNum)];
    return nums;
}

BOOL SFBVersionMeetsMinimum(NSString *currentVersion, NSString *minVersion) {
    if (minVersion.length == 0) return YES;
    NSArray<NSNumber *> *cur = SFBVersionTuple(currentVersion);
    NSArray<NSNumber *> *req = SFBVersionTuple(minVersion);
    for (NSUInteger i = 0; i < 4; i++) {
        NSInteger a = cur[i].integerValue;
        NSInteger b = req[i].integerValue;
        if (a > b) return YES;
        if (a < b) return NO;
    }
    return YES;
}

NSDictionary *SFBLoadCloudConfig(void) {
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:SFBCloudConfigPath];
    return [cfg isKindOfClass:[NSDictionary class]] ? cfg : @{};
}

NSString *SFBLoadOrCreateDeviceId(void) {
    NSString *existing = [[NSString stringWithContentsOfFile:kDeviceIdPath encoding:NSUTF8StringEncoding error:nil]
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (existing.length >= 16) return existing;

    NSString *fresh = [NSUUID UUID].UUIDString.lowercaseString;
    SFBWritePrivateData(kDeviceIdPath, [fresh dataUsingEncoding:NSUTF8StringEncoding]);
    return fresh;
}

#pragma mark - Device-Bound Seal Key (Keychain first, 0600 fallback for unentitled daemon)

static NSData *SFBLoadOrCreateDeviceSealKey(void) {
    NSMutableData *rawRoot = nil;

    // 1. Try iOS Keychain (ThisDeviceOnly, available after first unlock for 24/7 daemons).
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: @"com.iossfp.sfb",
        (__bridge id)kSecAttrAccount: @"device_seal_root",
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef item = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &item);
    if (st == errSecSuccess && item) {
        NSData *found = (__bridge_transfer NSData *)item;
        if (found.length == 32) rawRoot = [found mutableCopy];
    } else if (st == errSecItemNotFound) {
        uint8_t fresh[32];
        arc4random_buf(fresh, sizeof(fresh));
        NSData *freshData = [NSData dataWithBytes:fresh length:sizeof(fresh)];
        NSDictionary *add = @{
            (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
            (__bridge id)kSecAttrService: @"com.iossfp.sfb",
            (__bridge id)kSecAttrAccount: @"device_seal_root",
            (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            (__bridge id)kSecValueData: freshData,
        };
        if (SecItemAdd((__bridge CFDictionaryRef)add, NULL) == errSecSuccess) {
            rawRoot = [freshData mutableCopy];
        }
        SFBZeroBytes(fresh, sizeof(fresh));
    }

    // 2. Fallback to 0600 local root file if launchd CLI daemon lacks Keychain entitlement (-34018).
    if (!rawRoot) {
        NSData *disk = [NSData dataWithContentsOfFile:kDeviceSealKeyPath];
        if (disk.length == 32) {
            rawRoot = [disk mutableCopy];
        } else {
            uint8_t fresh[32];
            arc4random_buf(fresh, sizeof(fresh));
            NSData *freshData = [NSData dataWithBytes:fresh length:sizeof(fresh)];
            SFBWritePrivateData(kDeviceSealKeyPath, freshData);
            rawRoot = [freshData mutableCopy];
            SFBZeroBytes(fresh, sizeof(fresh));
        }
    }

    // Mix with persistent device_id so a standalone copied file is useless on another device.
    NSData *devId = [SFBLoadOrCreateDeviceId() dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *mixed = [NSMutableData dataWithLength:32];
    CCHmac(kCCHmacAlgSHA256, rawRoot.bytes, rawRoot.length, devId.bytes, devId.length, mixed.mutableBytes);
    SFBZeroData(rawRoot);
    return mixed;
}

static NSString *SFBOfflineKeyContext(NSString *scriptId, NSInteger buildCode) {
    return [NSString stringWithFormat:@"%@:%ld", scriptId ?: @"", (long)buildCode];
}

static BOOL SFBSaveOfflineKeyToPath(NSString *path, NSString *scriptId, NSInteger buildCode, NSData *masterKey) {
    if (masterKey.length != 32 || scriptId.length == 0 || buildCode <= 0) return NO;
    NSData *sealKey = SFBLoadOrCreateDeviceSealKey();
    NSData *wrapped = SFBWrapSecret(masterKey, sealKey, SFBOfflineKeyContext(scriptId, buildCode));
    if ([sealKey isKindOfClass:[NSMutableData class]]) SFBZeroData((NSMutableData *)sealKey);
    return wrapped ? SFBWritePrivateData(path, wrapped) : NO;
}

static NSMutableData *SFBLoadOfflineKeyFromBundle(NSString *bundlePath, NSString *scriptId, NSInteger buildCode) {
    NSString *keyPath = [bundlePath stringByAppendingPathComponent:@".key.enc"];
    NSData *wrapped = [NSData dataWithContentsOfFile:keyPath];
    if (wrapped.length == 0) return nil;
    NSData *sealKey = SFBLoadOrCreateDeviceSealKey();
    NSMutableData *plain = SFBUnwrapSecret(wrapped, sealKey, SFBOfflineKeyContext(scriptId, buildCode));
    if ([sealKey isKindOfClass:[NSMutableData class]]) SFBZeroData((NSMutableData *)sealKey);
    if (plain.length != 32) {
        SFBZeroData(plain);
        return nil;
    }
    return plain;
}

void SFBClearOfflineKeyForBundle(NSString *bundlePath) {
    if (bundlePath.length == 0) return;
    [[NSFileManager defaultManager] removeItemAtPath:[bundlePath stringByAppendingPathComponent:@".key.enc"] error:nil];
}

#pragma mark - Runtime Pinned Public Key (TOFU)

NSData *SFBPinnedPublicKey(void) {
    NSDictionary *cfg = SFBLoadCloudConfig();
    NSString *b64 = [cfg[@"signing_pubkey_b64"] isKindOfClass:[NSString class]] ? cfg[@"signing_pubkey_b64"] : nil;
    if (b64.length == 0) return nil;
    NSData *raw = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
    if (raw.length != 65 || ((const uint8_t *)raw.bytes)[0] != 0x04) return nil;
    return raw;
}

#pragma mark - TLS Custom CA Anchor Delegate

@interface SFBPinnedSessionDelegate : NSObject <NSURLSessionDelegate>
@property (nonatomic, strong) NSArray *anchorCerts;
@end

@implementation SFBPinnedSessionDelegate

+ (instancetype)delegateWithCACertPath:(NSString *)path {
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return nil;
    NSData *raw = [NSData dataWithContentsOfFile:path];
    if (raw.length == 0) return nil;

    NSMutableArray *certs = [NSMutableArray array];
    NSString *text = [[NSString alloc] initWithData:raw encoding:NSASCIIStringEncoding];
    if (text && [text rangeOfString:@"-----BEGIN CERTIFICATE-----"].location != NSNotFound) {
        NSArray<NSString *> *blocks = [text componentsSeparatedByString:@"-----BEGIN CERTIFICATE-----"];
        for (NSUInteger i = 1; i < blocks.count; i++) {
            NSRange end = [blocks[i] rangeOfString:@"-----END CERTIFICATE-----"];
            if (end.location == NSNotFound) continue;
            NSString *b64 = [[blocks[i] substringToIndex:end.location]
                             stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSData *der = [[NSData alloc] initWithBase64EncodedString:b64
                                                              options:NSDataBase64DecodingIgnoreUnknownCharacters];
            if (der.length > 0) {
                SecCertificateRef cert = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)der);
                if (cert) [certs addObject:(__bridge_transfer id)cert];
            }
        }
    } else {
        SecCertificateRef cert = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)raw);
        if (cert) [certs addObject:(__bridge_transfer id)cert];
    }
    if (certs.count == 0) return nil;
    SFBPinnedSessionDelegate *del = [SFBPinnedSessionDelegate new];
    del.anchorCerts = certs;
    return del;
}

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    if (![challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust]) {
        completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
        return;
    }
    SecTrustRef trust = challenge.protectionSpace.serverTrust;
    if (!trust || self.anchorCerts.count == 0) {
        completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
        return;
    }
    SecTrustSetAnchorCertificates(trust, (__bridge CFArrayRef)self.anchorCerts);
    SecTrustSetAnchorCertificatesOnly(trust, true);
    CFErrorRef err = NULL;
    BOOL trusted = SecTrustEvaluateWithError(trust, &err);
    if (err) CFRelease(err);
    if (trusted) {
        completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:trust]);
    } else {
        completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
    }
}

@end

#pragma mark - TLS Certificate TOFU Probe Delegate

static NSString *SFBCertificateDERToPEM(NSData *der) {
    if (der.length == 0) return nil;
    NSString *b64 = [der base64EncodedStringWithOptions:(NSDataBase64Encoding64CharacterLineLength |
                                                         NSDataBase64EncodingEndLineWithLineFeed)];
    return [NSString stringWithFormat:@"-----BEGIN CERTIFICATE-----\n%@\n-----END CERTIFICATE-----\n", b64];
}

static NSArray *SFBCopyTrustChainCertificates(SecTrustRef trust) {
    if (!trust) return @[];
    if (@available(iOS 15.0, *)) {
        CFArrayRef chain = SecTrustCopyCertificateChain(trust);
        if (chain) {
            return (__bridge_transfer NSArray *)chain;
        }
        return @[];
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CFIndex count = SecTrustGetCertificateCount(trust);
    NSMutableArray *arr = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(count, 0)];
    for (CFIndex i = 0; i < count; i++) {
        SecCertificateRef cert = SecTrustGetCertificateAtIndex(trust, i);
        if (cert) [arr addObject:(__bridge id)cert];
    }
    return arr;
#pragma clang diagnostic pop
}

@interface SFBCertProbeDelegate : NSObject <NSURLSessionDelegate>
@property (nonatomic) BOOL didReceiveTrust;
@property (nonatomic) BOOL systemTrusted;
@property (nonatomic) BOOL anchorValidForHost;
@property (nonatomic) NSUInteger chainCount;
@property (nonatomic, copy) NSString *anchorSubject;
@property (nonatomic, copy) NSString *anchorSHA256;
@property (nonatomic, copy) NSString *leafSHA256;
@property (nonatomic, copy) NSString *anchorPEM;
@property (nonatomic, copy) NSString *anchorErrorText;
@end

@implementation SFBCertProbeDelegate

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    if (![challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust]) {
        completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
        return;
    }
    SecTrustRef trust = challenge.protectionSpace.serverTrust;
    if (trust) {
        self.didReceiveTrust = YES;
        CFErrorRef sysErr = NULL;
        self.systemTrusted = SecTrustEvaluateWithError(trust, &sysErr);
        if (sysErr) CFRelease(sysErr);

        NSArray *chain = SFBCopyTrustChainCertificates(trust);
        self.chainCount = chain.count;
        if (chain.count > 0) {
            SecCertificateRef leaf = (__bridge SecCertificateRef)chain.firstObject;
            SecCertificateRef anchor = (__bridge SecCertificateRef)chain.lastObject;
            NSData *leafDER = (__bridge_transfer NSData *)SecCertificateCopyData(leaf);
            NSData *anchorDER = (__bridge_transfer NSData *)SecCertificateCopyData(anchor);
            self.leafSHA256 = SFBSHA256HexOfData(leafDER) ?: @"";
            self.anchorSHA256 = SFBSHA256HexOfData(anchorDER) ?: @"";
            self.anchorPEM = SFBCertificateDERToPEM(anchorDER) ?: @"";
            NSString *summary = (__bridge_transfer NSString *)SecCertificateCopySubjectSummary(anchor);
            self.anchorSubject = summary ?: @"";

            // Verify that pinning this anchor actually validates the peer cert (IP SAN / expiry / EKU).
            SecTrustSetAnchorCertificates(trust, (__bridge CFArrayRef)@[(__bridge id)anchor]);
            SecTrustSetAnchorCertificatesOnly(trust, true);
            CFErrorRef pinErr = NULL;
            self.anchorValidForHost = SecTrustEvaluateWithError(trust, &pinErr);
            if (pinErr) {
                NSError *nsErr = (__bridge_transfer NSError *)pinErr;
                self.anchorErrorText = nsErr.localizedDescription ?: @"";
            }
        }
    }
    // Never transmit credentials or accept an unpinned cert during probe.
    completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
}

@end

#pragma mark - Synchronous HTTP Helpers

static NSString *SFBBasicAuthHeader(NSDictionary *cfg) {
    NSString *acc = [cfg[@"account"] isKindOfClass:[NSString class]] ? cfg[@"account"] : @"";
    NSString *pwd = [cfg[@"password"] isKindOfClass:[NSString class]] ? cfg[@"password"] : @"";
    if (acc.length == 0 || pwd.length == 0) return nil;
    NSString *pair = [NSString stringWithFormat:@"%@:%@", acc, pwd];
    NSString *b64 = [[pair dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0];
    return [@"Basic " stringByAppendingString:b64];
}

static NSString *SFBServerBaseURL(NSDictionary *cfg, NSError **error) {
    NSString *url = [cfg[@"server_url"] isKindOfClass:[NSString class]] ? cfg[@"server_url"] : @"";
    url = [url stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([url hasSuffix:@"/"]) url = [url substringToIndex:url.length - 1];
    if (url.length == 0) {
        if (error) *error = SFBCloudError(SFBCloudErrorNotConfigured, @"尚未配置云更新服务器地址");
        return nil;
    }
    if (![url hasPrefix:@"https://"] && ![url hasPrefix:@"http://127.0.0.1"] && ![url hasPrefix:@"http://localhost"]) {
        if (error) *error = SFBCloudError(SFBCloudErrorNotConfigured, @"云更新服务器必须使用 https://");
        return nil;
    }
    return url;
}

static NSURLSession *SFBCreateCloudSession(NSDictionary *cfg, NSTimeInterval timeoutSec) {
    NSTimeInterval t = timeoutSec > 0 ? timeoutSec : 15.0;
    NSURLSessionConfiguration *sc = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    sc.timeoutIntervalForRequest = t;
    sc.timeoutIntervalForResource = MAX(t * 2.0, 60.0);
    sc.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    sc.HTTPMaximumConnectionsPerHost = 6;
    NSString *caPath = [cfg[@"ca_cert_path"] isKindOfClass:[NSString class]] ? cfg[@"ca_cert_path"] : nil;
    SFBPinnedSessionDelegate *del = [SFBPinnedSessionDelegate delegateWithCACertPath:caPath];
    return [NSURLSession sessionWithConfiguration:sc delegate:del delegateQueue:nil];
}

static NSData *SFBHTTPRequestWithSession(NSDictionary *cfg,
                                         NSURLSession *sharedSession,
                                         NSString *method,
                                         NSString *pathAndQuery,
                                         NSData *body,
                                         NSTimeInterval timeoutSec,
                                         NSInteger *outStatus,
                                         NSError **error) {
    if (outStatus) *outStatus = 0;
    NSString *base = SFBServerBaseURL(cfg, error);
    if (!base) return nil;
    NSString *auth = SFBBasicAuthHeader(cfg);
    if (!auth) {
        if (error) *error = SFBCloudError(SFBCloudErrorNotConfigured, @"尚未配置云端账号或密码");
        return nil;
    }

    NSURL *url = [NSURL URLWithString:[base stringByAppendingString:pathAndQuery]];
    if (!url) {
        if (error) *error = SFBCloudError(SFBCloudErrorNotConfigured, @"服务器 URL 无效");
        return nil;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = method;
    req.timeoutInterval = timeoutSec > 0 ? timeoutSec : 15.0;
    [req setValue:auth forHTTPHeaderField:@"Authorization"];
    if (body) {
        req.HTTPBody = body;
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    }

    BOOL ownSession = (sharedSession == nil);
    NSURLSession *session = sharedSession ?: SFBCreateCloudSession(cfg, req.timeoutInterval);

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respData = nil;
    __block NSInteger statusCode = 0;
    __block NSError *netErr = nil;

    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
                                            completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            statusCode = ((NSHTTPURLResponse *)response).statusCode;
        }
        respData = data;
        netErr = err;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (ownSession) {
        [session finishTasksAndInvalidate];
    }

    if (outStatus) *outStatus = statusCode;
    if (netErr) {
        if (error) *error = SFBCloudError(SFBCloudErrorNetwork, netErr.localizedDescription ?: @"网络请求失败");
        return nil;
    }
    return respData ?: [NSData data];
}

static NSData *SFBHTTPRequest(NSDictionary *cfg,
                              NSString *method,
                              NSString *pathAndQuery,
                              NSData *body,
                              NSTimeInterval timeoutSec,
                              NSInteger *outStatus,
                              NSError **error) {
    return SFBHTTPRequestWithSession(cfg, nil, method, pathAndQuery, body, timeoutSec, outStatus, error);
}

NSDictionary *SFBBindPublicKey(BOOL forceReset, NSError **error) {
    NSData *existing = SFBPinnedPublicKey();
    if (existing && !forceReset) {
        return @{@"ok": @YES, @"bound": @NO, @"fingerprint": SFBSHA256HexOfData(existing) ?: @""};
    }
    NSMutableDictionary *cfg = [SFBLoadCloudConfig() mutableCopy];
    NSInteger status = 0;
    NSData *resp = SFBHTTPRequest(cfg, @"GET", @"/api/updates/pubkey", nil, 10.0, &status, error);
    if (!resp) return nil;
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:resp options:0 error:nil];
    if (status != 200 || ![json isKindOfClass:[NSDictionary class]]) {
        NSString *msg = [json[@"error"] isKindOfClass:[NSString class]]
            ? json[@"error"] : [NSString stringWithFormat:@"获取发布公钥失败 (HTTP %ld)", (long)status];
        if (error) *error = SFBCloudError(status == 401 ? SFBCloudErrorAuth : SFBCloudErrorServer, msg);
        return nil;
    }
    NSString *b64 = [json[@"public_key_x963_b64"] isKindOfClass:[NSString class]] ? json[@"public_key_x963_b64"] : nil;
    NSData *raw = b64 ? [[NSData alloc] initWithBase64EncodedString:b64 options:0] : nil;
    if (raw.length != 65 || ((const uint8_t *)raw.bytes)[0] != 0x04) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"服务端返回的发布公钥格式无效");
        return nil;
    }
    NSString *fp = SFBSHA256HexOfData(raw);
    cfg[@"signing_pubkey_b64"] = b64;
    if (!SFBSaveCloudConfig(cfg)) {
        if (error) *error = SFBCloudError(SFBCloudErrorIO, @"保存发布公钥到 cloud_update.plist 失败");
        return nil;
    }
    return @{@"ok": @YES, @"bound": @YES, @"fingerprint": fp ?: @""};
}

static NSDictionary *SFBInspectServerCertificateInternal(NSDictionary *cfg, NSError **error) {
    NSString *base = SFBServerBaseURL(cfg, error);
    if (!base) return nil;
    if (![base hasPrefix:@"https://"]) {
        if (error) *error = SFBCloudError(SFBCloudErrorNotConfigured, @"仅 https:// 服务器支持抓拉 TLS 证书");
        return nil;
    }
    NSURL *url = [NSURL URLWithString:[base stringByAppendingString:@"/health"]];
    if (!url) {
        if (error) *error = SFBCloudError(SFBCloudErrorNotConfigured, @"服务器 URL 无效");
        return nil;
    }

    NSURLSessionConfiguration *sc = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    sc.timeoutIntervalForRequest = 10.0;
    sc.timeoutIntervalForResource = 12.0;
    sc.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;

    SFBCertProbeDelegate *del = [SFBCertProbeDelegate new];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:sc delegate:del delegateQueue:nil];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"HEAD";
    req.timeoutInterval = 10.0;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSError *netErr = nil;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req
                                            completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
        netErr = err;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    [session finishTasksAndInvalidate];

    if (!del.didReceiveTrust || del.anchorSHA256.length != 64 || del.anchorPEM.length == 0) {
        if (error) *error = SFBCloudError(SFBCloudErrorNetwork, netErr.localizedDescription ?: @"无法获取服务器 TLS 证书");
        return nil;
    }
    return @{
        @"ok": @YES,
        @"system_trusted": @(del.systemTrusted),
        @"anchor_valid": @(del.anchorValidForHost),
        @"anchor_error": del.anchorErrorText ?: @"",
        @"subject": del.anchorSubject ?: @"",
        @"sha256": del.anchorSHA256,
        @"leaf_sha256": del.leafSHA256 ?: @"",
        @"chain_count": @(del.chainCount),
        @"anchor_pem": del.anchorPEM,
    };
}

NSDictionary *SFBProbeServerCertificate(NSError **error) {
    NSDictionary *cfg = SFBLoadCloudConfig();
    NSDictionary *info = SFBInspectServerCertificateInternal(cfg, error);
    if (!info) return nil;
    NSMutableDictionary *pub = [info mutableCopy];
    [pub removeObjectForKey:@"anchor_pem"];
    return pub;
}

NSDictionary *SFBTrustAndPinServerCertificate(NSString *expectedSHA256, BOOL forceResetPubKey, NSError **error) {
    NSMutableDictionary *cfg = [SFBLoadCloudConfig() mutableCopy] ?: [NSMutableDictionary dictionary];
    NSDictionary *info = SFBInspectServerCertificateInternal(cfg, error);
    if (!info) return nil;

    NSString *sha = info[@"sha256"];
    if (expectedSHA256.length > 0 && ![sha.lowercaseString isEqualToString:expectedSHA256.lowercaseString]) {
        if (error) *error = SFBCloudError(SFBCloudErrorSignature, @"服务器证书指纹已变化，已中止锁定");
        return nil;
    }
    if (![info[@"anchor_valid"] boolValue]) {
        NSString *detail = [info[@"anchor_error"] isKindOfClass:[NSString class]] ? info[@"anchor_error"] : @"";
        NSString *msg = detail.length > 0
            ? [NSString stringWithFormat:@"服务器证书与当前 IP/域名不匹配或已失效：%@", detail]
            : @"服务器证书与当前 IP/域名不匹配（请确认已使用含 IP SAN 且 <=397 天的证书）";
        if (error) *error = SFBCloudError(SFBCloudErrorSignature, msg);
        return nil;
    }

    NSString *pem = info[@"anchor_pem"];
    NSData *pemData = [pem dataUsingEncoding:NSUTF8StringEncoding];
    if (!SFBWritePrivateData(kAutoPinnedCAPath, pemData)) {
        if (error) *error = SFBCloudError(SFBCloudErrorIO, @"保存服务器 CA 证书失败");
        return nil;
    }
    cfg[@"ca_cert_path"] = kAutoPinnedCAPath;
    cfg[@"pinned_ca_sha256"] = sha;
    if (!SFBSaveCloudConfig(cfg)) {
        if (error) *error = SFBCloudError(SFBCloudErrorIO, @"写入 cloud_update.plist 失败");
        return nil;
    }

    NSError *bindErr = nil;
    NSDictionary *bindRes = SFBBindPublicKey(forceResetPubKey, &bindErr);
    return @{
        @"ok": @YES,
        @"ca_cert_path": kAutoPinnedCAPath,
        @"ca_sha256": sha,
        @"subject": info[@"subject"] ?: @"",
        @"chain_count": info[@"chain_count"] ?: @1,
        @"pubkey_bound": @(bindRes != nil),
        @"fingerprint": [bindRes[@"fingerprint"] isKindOfClass:[NSString class]] ? bindRes[@"fingerprint"] : @"",
        @"pubkey_error": bindErr.localizedDescription ?: @"",
    };
}

static BOOL SFBDownloadBlobToFileWithSession(NSDictionary *cfg,
                                             NSURLSession *sharedSession,
                                             NSString *sha256,
                                             NSString *destPath,
                                             uint64_t expectedSize,
                                             NSError **error) {
    NSInteger status = 0;
    NSString *path = [@"/api/updates/blobs/" stringByAppendingString:sha256];
    NSData *data = SFBHTTPRequestWithSession(cfg, sharedSession, @"GET", path, nil, 60.0, &status, error);
    if (!data) return NO;
    if (status == 401 || status == 403) {
        if (error) *error = SFBCloudError(SFBCloudErrorAuth, @"下载失败：账号认证无效或已被停用");
        return NO;
    }
    if (status != 200) {
        if (error) *error = SFBCloudError(SFBCloudErrorServer, [NSString stringWithFormat:@"下载文件失败 (HTTP %ld)", (long)status]);
        return NO;
    }
    if (expectedSize > 0 && data.length != expectedSize) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"下载文件大小与清单不一致");
        return NO;
    }
    if (![SFBSHA256HexOfData(data) isEqualToString:sha256]) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"下载文件 SHA-256 校验失败");
        return NO;
    }
    return SFBWriteAtomicFile(destPath, data, 0644, error);
}

#pragma mark - Minimal Safe UI ZIP Extractor

static uint16_t SFBReadLE16(const uint8_t *p) { return (uint16_t)p[0] | ((uint16_t)p[1] << 8); }
static uint32_t SFBReadLE32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static BOOL SFBIsSafeAssetRelativePath(NSString *name) {
    if (![name isKindOfClass:[NSString class]] || name.length == 0 || name.length > 180) return NO;
    if ([name hasPrefix:@"/"] || [name hasSuffix:@"/"]) return NO;
    if ([name rangeOfString:@"\\"].location != NSNotFound) return NO;
    if ([name rangeOfString:@":"].location != NSNotFound) return NO;
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if (c < 32 || c == 127) return NO;
    }
    NSArray<NSString *> *parts = [name componentsSeparatedByString:@"/"];
    if (parts.count == 0 || parts.count > 5) return NO;
    for (NSString *p in parts) {
        if (p.length == 0 || [p isEqualToString:@"."] || [p isEqualToString:@".."] || [p hasPrefix:@"."]) {
            return NO;
        }
    }
    NSString *lower = name.lowercaseString;
    if ([lower isEqualToString:@"settings.json"] || [lower isEqualToString:@"info.plist"] ||
        [lower isEqualToString:@"payload.sfb"] || [lower isEqualToString:@"manifest.json"] ||
        [lower isEqualToString:@"manifest.sig"] || [lower hasSuffix:@".py"] || [lower hasSuffix:@".pyc"]) {
        return NO;
    }
    return YES;
}

static BOOL SFBIsSafeFlatName(NSString *name) {
    if (![name isKindOfClass:[NSString class]] || name.length == 0 || name.length > 128) return NO;
    if ([name hasPrefix:@"."]) return NO;
    if ([name rangeOfString:@"/"].location != NSNotFound) return NO;
    if ([name rangeOfString:@"\\"].location != NSNotFound) return NO;
    if ([name rangeOfString:@".."].location != NSNotFound) return NO;
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if (c < 32 || c == 127) return NO;
    }
    return YES;
}

static BOOL SFBIsAllowedUIFileName(NSString *name) {
    if (!SFBIsSafeFlatName(name)) return NO;
    NSString *lower = name.lowercaseString;
    if ([lower isEqualToString:@"settings.json"] || [lower isEqualToString:@"info.plist"] ||
        [lower hasSuffix:@".sfb"] || [lower hasSuffix:@".py"]) {
        return NO;
    }
    return [lower hasSuffix:@".html"] || [lower hasSuffix:@".js"] || [lower hasSuffix:@".css"] ||
           [lower isEqualToString:@"ui.json"];
}

static BOOL SFBExtractUIZip(NSData *zipData, NSString *destDir, NSArray<NSString *> **outNames, NSError **error) {
    const uint8_t *buf = (const uint8_t *)zipData.bytes;
    const NSUInteger len = zipData.length;
    if (!buf || len < 22) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 格式无效");
        return NO;
    }
    NSUInteger minPos = (len > 65557) ? (len - 65557) : 0;
    NSInteger eocdPos = -1;
    for (NSInteger p = (NSInteger)len - 22; p >= (NSInteger)minPos; p--) {
        if (SFBReadLE32(buf + p) == 0x06054b50u) { eocdPos = p; break; }
    }
    if (eocdPos < 0) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 缺少 EOCD");
        return NO;
    }
    uint16_t entryCount = SFBReadLE16(buf + eocdPos + 10);
    uint32_t cdSize = SFBReadLE32(buf + eocdPos + 12);
    uint32_t cdOffset = SFBReadLE32(buf + eocdPos + 16);
    if (entryCount > kMaxUIZipFiles || (uint64_t)cdOffset + (uint64_t)cdSize > (uint64_t)eocdPos) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 目录越界或文件过多");
        return NO;
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray<NSString *> *extracted = [NSMutableArray array];
    NSUInteger pos = cdOffset;
    uint64_t totalUnpacked = 0;
    for (uint16_t i = 0; i < entryCount; i++) {
        if (pos + 46 > cdOffset + cdSize || SFBReadLE32(buf + pos) != 0x02014b50u) {
            if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 中央目录损坏");
            return NO;
        }
        uint16_t method = SFBReadLE16(buf + pos + 10);
        uint32_t compSize = SFBReadLE32(buf + pos + 20);
        uint32_t uncompSize = SFBReadLE32(buf + pos + 24);
        uint16_t nameLen = SFBReadLE16(buf + pos + 28);
        uint16_t extraLen = SFBReadLE16(buf + pos + 30);
        uint16_t commentLen = SFBReadLE16(buf + pos + 32);
        uint32_t localOffset = SFBReadLE32(buf + pos + 42);
        if (pos + 46 + nameLen + extraLen + commentLen > cdOffset + cdSize) {
            if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 条目越界");
            return NO;
        }
        NSString *name = [[NSString alloc] initWithBytes:buf + pos + 46 length:nameLen encoding:NSUTF8StringEncoding];
        pos += 46 + nameLen + extraLen + commentLen;
        if (!SFBIsAllowedUIFileName(name)) {
            if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, [NSString stringWithFormat:@"ui.zip 包含禁止的文件名：%@", name ?: @""]);
            return NO;
        }
        totalUnpacked += uncompSize;
        if (totalUnpacked > kMaxUIZipTotalUnpacked) {
            if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 解压后超出 4 MiB 限制");
            return NO;
        }
        if ((uint64_t)localOffset + 30 > len || SFBReadLE32(buf + localOffset) != 0x04034b50u) {
            if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 本地头损坏");
            return NO;
        }
        uint16_t lNameLen = SFBReadLE16(buf + localOffset + 26);
        uint16_t lExtraLen = SFBReadLE16(buf + localOffset + 28);
        uint64_t dataStart = (uint64_t)localOffset + 30 + lNameLen + lExtraLen;
        if (dataStart + compSize > len) {
            if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 数据越界");
            return NO;
        }
        NSData *outData = nil;
        if (method == 0) {
            if (compSize != uncompSize) {
                if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 存储大小不匹配");
                return NO;
            }
            outData = [NSData dataWithBytes:buf + dataStart length:compSize];
        } else if (method == 8) {
            if (uncompSize == 0) {
                outData = [NSData data];
            } else {
                NSMutableData *inflated = [NSMutableData dataWithLength:uncompSize];
                z_stream zs;
                memset(&zs, 0, sizeof(zs));
                zs.next_in = (Bytef *)(buf + dataStart);
                zs.avail_in = (uInt)compSize;
                zs.next_out = (Bytef *)inflated.mutableBytes;
                zs.avail_out = (uInt)uncompSize;
                if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) {
                    if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"zlib 初始化失败");
                    return NO;
                }
                int zrc = inflate(&zs, Z_FINISH);
                inflateEnd(&zs);
                if (zrc != Z_STREAM_END || zs.total_out != uncompSize) {
                    if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 解压失败");
                    return NO;
                }
                outData = inflated;
            }
        } else {
            if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"ui.zip 使用了不支持的压缩方法");
            return NO;
        }
        if (!SFBWriteAtomicFile([destDir stringByAppendingPathComponent:name], outData, 0644, error)) {
            return NO;
        }
        [extracted addObject:name];
    }
    if (outNames) *outNames = extracted;
    return YES;
}

#pragma mark - Unlock & Offline Key Resolution

static NSMutableData *SFBFetchOnlineUnlockKeyWithSession(NSDictionary *cfg,
                                                         NSURLSession *sharedSession,
                                                         NSString *scriptId,
                                                         NSString *channel,
                                                         NSInteger buildCode,
                                                         NSTimeInterval timeoutSec,
                                                         NSInteger *outHTTPStatus,
                                                         NSError **error) {
    if (outHTTPStatus) *outHTTPStatus = 0;
    NSString *ch = channel.length ? channel : ([cfg[@"channel"] isKindOfClass:[NSString class]] && [cfg[@"channel"] length] ? cfg[@"channel"] : @"stable");
    NSDictionary *reqObj = @{
        @"build_code": @(buildCode),
        @"channel": ch,
        @"device_id": SFBLoadOrCreateDeviceId(),
    };
    NSData *body = [NSJSONSerialization dataWithJSONObject:reqObj options:0 error:nil];
    NSString *path = [NSString stringWithFormat:@"/api/updates/scripts/%@/unlock", scriptId];
    NSInteger status = 0;
    NSData *resp = SFBHTTPRequestWithSession(cfg, sharedSession, @"POST", path, body, timeoutSec, &status, error);
    if (outHTTPStatus) *outHTTPStatus = status;
    if (!resp) return nil;

    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:resp options:0 error:nil];
    NSString *serverMsg = [json isKindOfClass:[NSDictionary class]] && [json[@"error"] isKindOfClass:[NSString class]]
        ? json[@"error"] : nil;

    if (status == 401 || status == 403) {
        if (error) *error = SFBCloudError(SFBCloudErrorAuth, serverMsg ?: @"云端账号认证失败或已被停用");
        return nil;
    }
    if (status == 410) {
        if (error) *error = SFBCloudError(SFBCloudErrorRevoked, serverMsg ?: @"该版本已停用，请先更新");
        return nil;
    }
    if (status != 200 || ![json isKindOfClass:[NSDictionary class]] || ![json[@"key_b64"] isKindOfClass:[NSString class]]) {
        if (error) *error = SFBCloudError(SFBCloudErrorServer, serverMsg ?: [NSString stringWithFormat:@"获取解密密钥失败 (HTTP %ld)", (long)status]);
        return nil;
    }
    NSData *key = [[NSData alloc] initWithBase64EncodedString:json[@"key_b64"] options:0];
    if (key.length != 32) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"服务端返回的密钥长度无效");
        return nil;
    }
    return [key mutableCopy];
}

static NSMutableData *SFBFetchOnlineUnlockKey(NSDictionary *cfg,
                                              NSString *scriptId,
                                              NSString *channel,
                                              NSInteger buildCode,
                                              NSTimeInterval timeoutSec,
                                              NSInteger *outHTTPStatus,
                                              NSError **error) {
    return SFBFetchOnlineUnlockKeyWithSession(cfg, nil, scriptId, channel, buildCode, timeoutSec, outHTTPStatus, error);
}

NSMutableData *SFBResolveMasterKeyForBundle(NSString *bundlePath,
                                            SFBParsedContainer *parsed,
                                            BOOL allowOfflineFallback,
                                            NSError **error) {
    NSString *scriptId = [parsed.header[@"script_id"] isKindOfClass:[NSString class]] ? parsed.header[@"script_id"] : @"";
    NSInteger buildCode = [parsed.header[@"build_code"] integerValue];
    NSDictionary *cfg = SFBLoadCloudConfig();

    if (parsed.keyMode == 2) {
        NSString *pass = [cfg[@"offline_passphrase"] isKindOfClass:[NSString class]] ? cfg[@"offline_passphrase"] : nil;
        if (pass.length == 0) {
            if (error) *error = SFBCloudError(SFBCloudErrorNotConfigured, @"该脚本使用离线口令模式，请在云更新配置中填写 offline_passphrase");
            return nil;
        }
        NSData *secret = [pass dataUsingEncoding:NSUTF8StringEncoding];
        NSMutableData *derived = SFBDeriveOfflineMasterKey(secret, scriptId);
        if (!derived && error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"派生离线密钥失败");
        return derived;
    }

    // keyMode == 1: online unlock with device-bound offline cache (.key.enc).
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"info.plist"]];
    NSString *channel = [info[@"Channel"] isKindOfClass:[NSString class]] ? info[@"Channel"] : @"stable";

    NSInteger httpStatus = 0;
    NSError *netErr = nil;
    NSMutableData *onlineKey = SFBFetchOnlineUnlockKey(cfg, scriptId, channel, buildCode, 4.0, &httpStatus, &netErr);
    if (onlineKey) {
        // Refresh local device-bound offline cache so subsequent offline runs succeed.
        SFBSaveOfflineKeyToPath([bundlePath stringByAppendingPathComponent:@".key.enc"], scriptId, buildCode, onlineKey);
        return onlineKey;
    }

    // Hard server rejection (disabled account or revoked build): wipe offline key immediately!
    if (httpStatus == 401 || httpStatus == 403 || httpStatus == 410) {
        SFBClearOfflineKeyForBundle(bundlePath);
        if (error) *error = netErr;
        return nil;
    }

    // Offline / network unreachable -> use device-bound offline cache if allowed.
    if (allowOfflineFallback) {
        NSMutableData *cached = SFBLoadOfflineKeyFromBundle(bundlePath, scriptId, buildCode);
        if (cached) return cached;
    }

    if (error) *error = netErr ?: SFBCloudError(SFBCloudErrorNetwork, @"离线模式下未找到本机缓存密钥，请先联网运行一次");
    return nil;
}

#pragma mark - 2-Phase Staging & Atomic Commit + Rollback

static BOOL SFBCopyReplaceFile(NSString *src, NSString *dst) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:src]) return YES;
    NSString *tmp = [dst stringByAppendingString:@".zxt_tmp"];
    [fm removeItemAtPath:tmp error:nil];
    if (![fm copyItemAtPath:src toPath:tmp error:nil]) return NO;
    if (rename(tmp.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) {
        [fm removeItemAtPath:tmp error:nil];
        return NO;
    }
    return YES;
}

static BOOL SFBReplaceFromStaging(NSString *src, NSString *dst) {
    if (rename(src.fileSystemRepresentation, dst.fileSystemRepresentation) == 0) return YES;
    return SFBCopyReplaceFile(src, dst);
}

BOOL SFBStageUpdateForBundle(NSString *bundlePath,
                             NSTimeInterval timeoutSec,
                             BOOL allowOfflineFallback,
                             NSDictionary **outResult,
                             NSError **error) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *infoPath = [bundlePath stringByAppendingPathComponent:@"info.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath] ?: @{};
    NSString *scriptId = [info[@"ScriptId"] isKindOfClass:[NSString class]] ? info[@"ScriptId"] : nil;
    if (scriptId.length == 0) {
        if (outResult) *outResult = @{@"ok": @YES, @"updated": @NO, @"reason": @"no_script_id"};
        return YES;
    }

    NSDictionary *cfg = SFBLoadCloudConfig();
    if (![cfg[@"server_url"] isKindOfClass:[NSString class]] || [cfg[@"server_url"] length] == 0) {
        if (allowOfflineFallback) {
            if (outResult) *outResult = @{@"ok": @YES, @"updated": @NO, @"offline": @YES};
            return YES;
        }
        if (error) *error = SFBCloudError(SFBCloudErrorNotConfigured, @"尚未配置云更新服务器");
        return NO;
    }

    // TOFU: auto-bind public key on first online contact if not yet pinned.
    NSData *pubKey = SFBPinnedPublicKey();
    if (!pubKey) {
        NSError *bindErr = nil;
        if (!SFBBindPublicKey(NO, &bindErr)) {
            if (allowOfflineFallback) {
                if (outResult) *outResult = @{@"ok": @YES, @"updated": @NO, @"offline": @YES};
                return YES;
            }
            if (error) *error = bindErr ?: SFBCloudError(SFBCloudErrorSignature, @"无法绑定服务端发布公钥");
            return NO;
        }
        pubKey = SFBPinnedPublicKey();
    }

    NSString *channel = [info[@"Channel"] isKindOfClass:[NSString class]] && [info[@"Channel"] length]
        ? info[@"Channel"]
        : ([cfg[@"channel"] isKindOfClass:[NSString class]] && [cfg[@"channel"] length] ? cfg[@"channel"] : @"stable");
    NSInteger localBuild = [info[@"BuildCode"] integerValue];
    NSString *localVersion = [info[@"Version"] isKindOfClass:[NSString class]] ? info[@"Version"] : @"0";

    NSData *localManifestData = [NSData dataWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"manifest.json"]];
    NSDictionary *localManifest = localManifestData ? [NSJSONSerialization JSONObjectWithData:localManifestData options:0 error:nil] : nil;
    BOOL localForce = [localManifest isKindOfClass:[NSDictionary class]] && [localManifest[@"force"] boolValue];

    NSString *q = [NSString stringWithFormat:@"/api/updates/scripts/%@/manifest?channel=%@&build_code=%ld",
                   scriptId, channel, (long)localBuild];
    NSInteger status = 0;
    NSError *netErr = nil;
    NSData *resp = SFBHTTPRequest(cfg, @"GET", q, nil, timeoutSec, &status, &netErr);
    if (!resp) {
        if (allowOfflineFallback && !localForce && localBuild > 0) {
            if (outResult) *outResult = @{@"ok": @YES, @"updated": @NO, @"offline": @YES};
            return YES;
        }
        if (error) *error = netErr ?: SFBCloudError(SFBCloudErrorNetwork, @"检查更新失败");
        return NO;
    }

    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:resp options:0 error:nil];
    if (status == 401 || status == 403) {
        SFBClearOfflineKeyForBundle(bundlePath);
        if (error) *error = SFBCloudError(SFBCloudErrorAuth, [json[@"error"] isKindOfClass:[NSString class]] ? json[@"error"] : @"云端账号认证失败或已停用");
        return NO;
    }
    if (status != 200 || ![json isKindOfClass:[NSDictionary class]]) {
        if (allowOfflineFallback && !localForce && localBuild > 0) {
            if (outResult) *outResult = @{@"ok": @YES, @"updated": @NO, @"http_status": @(status)};
            return YES;
        }
        if (error) *error = SFBCloudError(SFBCloudErrorServer, [json[@"error"] isKindOfClass:[NSString class]] ? json[@"error"] : [NSString stringWithFormat:@"检查更新失败 (HTTP %ld)", (long)status]);
        return NO;
    }

    BOOL hasUpdate = [json[@"update"] boolValue];
    BOOL currentRevoked = [json[@"current_revoked"] boolValue];
    BOOL isServerRollback = [json[@"rollback"] boolValue];

    if (!hasUpdate) {
        if (currentRevoked) {
            SFBClearOfflineKeyForBundle(bundlePath);
            if (error) *error = SFBCloudError(SFBCloudErrorRevoked, @"当前脚本版本已被管理员停用");
            return NO;
        }
        if (outResult) *outResult = @{@"ok": @YES, @"updated": @NO, @"version": localVersion, @"build_code": @(localBuild)};
        return YES;
    }

    NSString *manifestRaw = [json[@"manifest_raw"] isKindOfClass:[NSString class]] ? json[@"manifest_raw"] : nil;
    NSString *manifestSigB64 = [json[@"manifest_sig"] isKindOfClass:[NSString class]] ? json[@"manifest_sig"] : nil;
    if (manifestRaw.length == 0 || manifestSigB64.length == 0) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"服务端返回的清单不完整");
        return NO;
    }

    NSData *manifestBytes = [manifestRaw dataUsingEncoding:NSUTF8StringEncoding];
    NSData *manifestSig = [[NSData alloc] initWithBase64EncodedString:manifestSigB64 options:0];
    NSError *sigErr = nil;
    if (!SFBVerifyECDSASignature(manifestBytes, manifestSig, pubKey, &sigErr)) {
        if (error) *error = SFBCloudError(SFBCloudErrorSignature, sigErr.localizedDescription ?: @"云清单签名校验失败（若服务端换了密钥，请在设置中重置公钥）");
        return NO;
    }

    NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:manifestBytes options:0 error:nil];
    if (![manifest isKindOfClass:[NSDictionary class]] || [manifest[@"schema"] integerValue] != 1 ||
        ![[manifest[@"script_id"] description] isEqualToString:scriptId]) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"云清单内容不合法或脚本 ID 不匹配");
        return NO;
    }

    NSInteger newBuild = [manifest[@"build_code"] integerValue];
    NSString *newVersion = [manifest[@"version"] isKindOfClass:[NSString class]] ? manifest[@"version"] : @"";
    NSString *minPlatform = [manifest[@"min_platform"] isKindOfClass:[NSString class]] ? manifest[@"min_platform"] : @"";
    BOOL newForce = [manifest[@"force"] boolValue];
    if (newBuild <= 0) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"清单 build_code 无效");
        return NO;
    }
    if (newBuild <= localBuild && !(isServerRollback && currentRevoked)) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"拒绝降级到旧版本");
        return NO;
    }
    if (!SFBVersionMeetsMinimum(SFBCurrentPlatformVersion(), minPlatform)) {
        NSString *msg = [NSString stringWithFormat:@"脚本 v%@ 需要底座版本 >= %@（当前 %@），请先更新 IOS-SFP",
                         newVersion, minPlatform, SFBCurrentPlatformVersion()];
        if (error) *error = SFBCloudError(SFBCloudErrorIncompatiblePlatform, msg);
        return NO;
    }

    // If this exact build is already staged and ready, skip re-downloading!
    NSString *readyPath = [bundlePath stringByAppendingPathComponent:@".update_ready"];
    NSData *readyData = [NSData dataWithContentsOfFile:readyPath];
    NSDictionary *readyObj = readyData ? [NSJSONSerialization JSONObjectWithData:readyData options:0 error:nil] : nil;
    if ([readyObj isKindOfClass:[NSDictionary class]] && [readyObj[@"build_code"] integerValue] == newBuild &&
        [fm fileExistsAtPath:[bundlePath stringByAppendingPathComponent:@".staging/payload.sfb"]]) {
        if (outResult) *outResult = @{@"ok": @YES, @"updated": @YES, @"staged": @YES, @"version": newVersion, @"build_code": @(newBuild), @"force": @(newForce)};
        return YES;
    }

    NSDictionary *payloadRef = [manifest[@"payload"] isKindOfClass:[NSDictionary class]] ? manifest[@"payload"] : nil;
    NSString *payloadSha = [payloadRef[@"sha256"] isKindOfClass:[NSString class]] ? payloadRef[@"sha256"] : nil;
    uint64_t payloadSize = [payloadRef[@"size"] unsignedLongLongValue];
    if (payloadSha.length != 64 || payloadSize == 0) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"清单缺少有效 payload 信息");
        return NO;
    }

    NSArray *assets = [manifest[@"assets"] isKindOfClass:[NSArray class]] ? manifest[@"assets"] : @[];
    for (id item in assets) {
        if (![item isKindOfClass:[NSDictionary class]] ||
            !SFBIsSafeAssetRelativePath(item[@"name"]) ||
            ![item[@"sha256"] isKindOfClass:[NSString class]] ||
            [item[@"sha256"] length] != 64) {
            if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"清单包含非法的资源条目");
            return NO;
        }
    }

    NSString *stagingDir = [bundlePath stringByAppendingPathComponent:@".staging"];
    NSString *stagingAssets = [stagingDir stringByAppendingPathComponent:@"assets"];
    NSString *stagingUI = [stagingDir stringByAppendingPathComponent:@"ui"];
    [fm removeItemAtPath:stagingDir error:nil];
    if (![fm createDirectoryAtPath:stagingAssets withIntermediateDirectories:YES attributes:nil error:nil]) {
        if (error) *error = SFBCloudError(SFBCloudErrorIO, @"无法创建更新暂存目录");
        return NO;
    }

    // Reuse one HTTP/2 NSURLSession across payload + unlock + ui + all asset blobs (1 TLS handshake instead of 75+).
    NSURLSession *dlSession = SFBCreateCloudSession(cfg, 60.0);
    NSUInteger downloadedAssets = 0;
    BOOL stageOK = NO;
    @try {
        // 1. Download & verify payload.sfb
        NSString *stagedPayload = [stagingDir stringByAppendingPathComponent:@"payload.sfb"];
        if (!SFBDownloadBlobToFileWithSession(cfg, dlSession, payloadSha, stagedPayload, payloadSize, error)) {
            [fm removeItemAtPath:stagingDir error:nil];
            return NO;
        }
        NSData *payloadData = [NSData dataWithContentsOfFile:stagedPayload];
        NSError *sfbErr = nil;
        SFBParsedContainer *parsed = SFBParseContainer(payloadData, &sfbErr);
        if (!parsed || !SFBVerifyContainerSignature(payloadData, parsed, pubKey, &sfbErr)) {
            [fm removeItemAtPath:stagingDir error:nil];
            if (error) *error = SFBCloudError(SFBCloudErrorSignature, sfbErr.localizedDescription ?: @"新版本 payload.sfb 验签失败");
            return NO;
        }

        // 1b. Pre-fetch & seal offline key for keyMode=1 so the new build works offline right away!
        if (parsed.keyMode == 1) {
            NSInteger unlockStatus = 0;
            NSError *unlockErr = nil;
            NSMutableData *newKey = SFBFetchOnlineUnlockKeyWithSession(cfg, dlSession, scriptId, channel, newBuild, 15.0, &unlockStatus, &unlockErr);
            if (newKey) {
                SFBSaveOfflineKeyToPath([stagingDir stringByAppendingPathComponent:@".key.enc"], scriptId, newBuild, newKey);
                SFBZeroData(newKey);
            }
        }

        // 2. Optional ui.zip (skip download if local manifest already has identical ui.sha256!)
        NSDictionary *uiRef = [manifest[@"ui"] isKindOfClass:[NSDictionary class]] ? manifest[@"ui"] : nil;
        NSString *localUISha = ([localManifest isKindOfClass:[NSDictionary class]] && [localManifest[@"ui"] isKindOfClass:[NSDictionary class]])
            ? localManifest[@"ui"][@"sha256"] : nil;
        if (uiRef) {
            NSString *uiSha = [uiRef[@"sha256"] isKindOfClass:[NSString class]] ? uiRef[@"sha256"] : nil;
            uint64_t uiSize = [uiRef[@"size"] unsignedLongLongValue];
            if (uiSha.length != 64 || uiSize == 0) {
                [fm removeItemAtPath:stagingDir error:nil];
                if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"清单 ui 信息无效");
                return NO;
            }
            if (![uiSha isEqualToString:localUISha]) {
                NSString *stagedUIZip = [stagingDir stringByAppendingPathComponent:@"ui.zip"];
                if (!SFBDownloadBlobToFileWithSession(cfg, dlSession, uiSha, stagedUIZip, uiSize, error)) {
                    [fm removeItemAtPath:stagingDir error:nil];
                    return NO;
                }
                NSData *uiZipData = [NSData dataWithContentsOfFile:stagedUIZip];
                if (!SFBExtractUIZip(uiZipData, stagingUI, NULL, error)) {
                    [fm removeItemAtPath:stagingDir error:nil];
                    return NO;
                }
                [fm removeItemAtPath:stagedUIZip error:nil];
            }
        }

        // 3. Incremental assets download (preserves safe relative paths like assets/tslj.png & config.json)
        for (NSDictionary *a in assets) {
            NSString *name = a[@"name"];
            NSString *sha = a[@"sha256"];
            uint64_t sz = [a[@"size"] unsignedLongLongValue];
            NSString *livePath = [bundlePath stringByAppendingPathComponent:name];
            NSString *localSha = SFBSHA256HexOfFile(livePath, NULL);
            if ([localSha isEqualToString:sha]) continue;
            NSString *stagedPath = [stagingAssets stringByAppendingPathComponent:name];
            [fm createDirectoryAtPath:[stagedPath stringByDeletingLastPathComponent]
          withIntermediateDirectories:YES attributes:nil error:nil];
            if (!SFBDownloadBlobToFileWithSession(cfg, dlSession, sha, stagedPath, sz, error)) {
                [fm removeItemAtPath:stagingDir error:nil];
                return NO;
            }
            downloadedAssets++;
        }

        // 4. Write staged manifest + sig + ready marker (POSIX atomic writes, never NSDataWritingAtomic)
        if (!SFBWriteAtomicFile([stagingDir stringByAppendingPathComponent:@"manifest.json"], manifestBytes, 0644, error) ||
            !SFBWriteAtomicFile([stagingDir stringByAppendingPathComponent:@"manifest.sig"],
                                [manifestSigB64 dataUsingEncoding:NSUTF8StringEncoding], 0644, error)) {
            [fm removeItemAtPath:stagingDir error:nil];
            return NO;
        }
        stageOK = YES;
    } @finally {
        [dlSession finishTasksAndInvalidate];
    }
    if (!stageOK) return NO;

    NSDictionary *readyInfo = @{
        @"script_id": scriptId,
        @"version": newVersion,
        @"build_code": @(newBuild),
        @"channel": channel,
        @"force": @(newForce),
        @"downloaded_assets": @(downloadedAssets),
        @"changelog": [manifest[@"changelog"] isKindOfClass:[NSString class]] ? manifest[@"changelog"] : @"",
        @"staged_at": @((long long)[[NSDate date] timeIntervalSince1970]),
    };
    NSData *readyBytes = [NSJSONSerialization dataWithJSONObject:readyInfo options:0 error:nil];
    SFBWriteAtomicFile(readyPath, readyBytes, 0644, NULL);

    if (outResult) {
        NSMutableDictionary *r = [readyInfo mutableCopy];
        r[@"ok"] = @YES;
        r[@"updated"] = @YES;
        r[@"staged"] = @YES;
        *outResult = r;
    }
    return YES;
}

BOOL SFBCommitStagedUpdate(NSString *bundlePath,
                           NSDictionary **outResult,
                           NSError **error) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *stagingDir = [bundlePath stringByAppendingPathComponent:@".staging"];
    NSString *stagedPayload = [stagingDir stringByAppendingPathComponent:@"payload.sfb"];
    NSString *stagedManifestPath = [stagingDir stringByAppendingPathComponent:@"manifest.json"];
    NSString *stagedSigPath = [stagingDir stringByAppendingPathComponent:@"manifest.sig"];
    NSString *readyPath = [bundlePath stringByAppendingPathComponent:@".update_ready"];

    if (![fm fileExistsAtPath:stagedPayload] || ![fm fileExistsAtPath:stagedManifestPath]) {
        [fm removeItemAtPath:readyPath error:nil];
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"暂存更新不完整");
        return NO;
    }

    NSData *newManifestData = [NSData dataWithContentsOfFile:stagedManifestPath];
    NSDictionary *manifest = newManifestData ? [NSJSONSerialization JSONObjectWithData:newManifestData options:0 error:nil] : nil;
    if (![manifest isKindOfClass:[NSDictionary class]]) {
        if (error) *error = SFBCloudError(SFBCloudErrorIntegrity, @"暂存清单损坏");
        return NO;
    }

    NSString *infoPath = [bundlePath stringByAppendingPathComponent:@"info.plist"];
    NSMutableDictionary *info = [[NSDictionary dictionaryWithContentsOfFile:infoPath] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSInteger localBuild = [info[@"BuildCode"] integerValue];
    NSString *localVersion = [info[@"Version"] isKindOfClass:[NSString class]] ? info[@"Version"] : @"0";
    NSData *oldManifestData = [NSData dataWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"manifest.json"]];
    NSDictionary *oldManifest = oldManifestData ? [NSJSONSerialization JSONObjectWithData:oldManifestData options:0 error:nil] : nil;

    // 1. Backup live version to .prev/ (including .key.enc, NEVER touching settings.json).
    NSString *prevDir = [bundlePath stringByAppendingPathComponent:@".prev"];
    if (localBuild > 0 && [fm fileExistsAtPath:[bundlePath stringByAppendingPathComponent:@"payload.sfb"]]) {
        [fm removeItemAtPath:prevDir error:nil];
        [fm createDirectoryAtPath:prevDir withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString *fname in @[@"payload.sfb", @"manifest.json", @"manifest.sig", @"info.plist", @"index.html", @"settings.js", @"ui.json", @".key.enc"]) {
            NSString *src = [bundlePath stringByAppendingPathComponent:fname];
            if ([fm fileExistsAtPath:src]) {
                SFBCopyReplaceFile(src, [prevDir stringByAppendingPathComponent:fname]);
            }
        }
    }

    // 2. Commit staged assets (supporting safe relative paths like assets/*.png & config.json) and prune obsolete ones.
    NSString *stagingAssets = [stagingDir stringByAppendingPathComponent:@"assets"];
    NSMutableSet<NSString *> *newAssetNames = [NSMutableSet set];
    for (id item in ([manifest[@"assets"] isKindOfClass:[NSArray class]] ? manifest[@"assets"] : @[])) {
        if ([item isKindOfClass:[NSDictionary class]] && SFBIsSafeAssetRelativePath(item[@"name"])) {
            NSString *relName = item[@"name"];
            [newAssetNames addObject:relName];
            NSString *src = [stagingAssets stringByAppendingPathComponent:relName];
            if ([fm fileExistsAtPath:src]) {
                NSString *dst = [bundlePath stringByAppendingPathComponent:relName];
                [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent]
              withIntermediateDirectories:YES attributes:nil error:nil];
                SFBReplaceFromStaging(src, dst);
            }
        }
    }
    if ([oldManifest isKindOfClass:[NSDictionary class]] && [oldManifest[@"assets"] isKindOfClass:[NSArray class]]) {
        for (id oldItem in oldManifest[@"assets"]) {
            if ([oldItem isKindOfClass:[NSDictionary class]] && SFBIsSafeAssetRelativePath(oldItem[@"name"])) {
                NSString *oldName = oldItem[@"name"];
                if (![newAssetNames containsObject:oldName]) {
                    [fm removeItemAtPath:[bundlePath stringByAppendingPathComponent:oldName] error:nil];
                }
            }
        }
    }

    // 2b. One-time settings.json migration from legacy bundle (e.g. hy_batch_v4.bdl) if target has no settings.json yet.
    NSString *targetSettingsPath = [bundlePath stringByAppendingPathComponent:@"settings.json"];
    NSArray *migrateFrom = [manifest[@"migrate_settings_from"] isKindOfClass:[NSArray class]] ? manifest[@"migrate_settings_from"] : nil;
    if (migrateFrom.count > 0 && ![fm fileExistsAtPath:targetSettingsPath]) {
        NSString *parentDir = [bundlePath stringByDeletingLastPathComponent];
        for (id cand in migrateFrom) {
            if (![cand isKindOfClass:[NSString class]] || !SFBIsSafeFlatName(cand)) continue;
            NSString *legacySettings = [[parentDir stringByAppendingPathComponent:cand] stringByAppendingPathComponent:@"settings.json"];
            if ([fm fileExistsAtPath:legacySettings]) {
                NSData *legacyData = [NSData dataWithContentsOfFile:legacySettings];
                id parsedLegacy = legacyData ? [NSJSONSerialization JSONObjectWithData:legacyData options:0 error:nil] : nil;
                if ([parsedLegacy isKindOfClass:[NSDictionary class]]) {
                    SFBWriteAtomicFile(targetSettingsPath, legacyData, 0644, NULL);
                    break;
                }
            }
        }
    }

    // 3. Commit staged UI files (never touching settings.json).
    NSString *stagingUI = [stagingDir stringByAppendingPathComponent:@"ui"];
    for (NSString *uiFile in [fm contentsOfDirectoryAtPath:stagingUI error:nil]) {
        if (SFBIsAllowedUIFileName(uiFile)) {
            SFBReplaceFromStaging([stagingUI stringByAppendingPathComponent:uiFile],
                                  [bundlePath stringByAppendingPathComponent:uiFile]);
        }
    }

    // 4. Commit payload.sfb, sealed .key.enc (if staged), manifest, sig, info.plist.
    if (!SFBReplaceFromStaging(stagedPayload, [bundlePath stringByAppendingPathComponent:@"payload.sfb"])) {
        if (error) *error = SFBCloudError(SFBCloudErrorIO, @"替换 payload.sfb 失败");
        return NO;
    }
    NSString *stagedKey = [stagingDir stringByAppendingPathComponent:@".key.enc"];
    if ([fm fileExistsAtPath:stagedKey]) {
        SFBReplaceFromStaging(stagedKey, [bundlePath stringByAppendingPathComponent:@".key.enc"]);
        chmod([bundlePath stringByAppendingPathComponent:@".key.enc"].fileSystemRepresentation, 0600);
    }
    SFBReplaceFromStaging(stagedManifestPath, [bundlePath stringByAppendingPathComponent:@"manifest.json"]);
    if ([fm fileExistsAtPath:stagedSigPath]) {
        SFBReplaceFromStaging(stagedSigPath, [bundlePath stringByAppendingPathComponent:@"manifest.sig"]);
    }

    NSString *newVersion = [manifest[@"version"] isKindOfClass:[NSString class]] ? manifest[@"version"] : @"";
    NSInteger newBuild = [manifest[@"build_code"] integerValue];
    info[@"Entry"] = @"payload.sfb";
    info[@"Protected"] = @YES;
    info[@"ScriptId"] = [manifest[@"script_id"] description];
    info[@"Version"] = newVersion;
    info[@"BuildCode"] = @(newBuild);
    if ([manifest[@"channel"] isKindOfClass:[NSString class]] && [manifest[@"channel"] length] > 0) {
        info[@"Channel"] = manifest[@"channel"];
    }
    if ([manifest[@"front_app"] isKindOfClass:[NSString class]] && [manifest[@"front_app"] length] > 0) {
        info[@"FrontApp"] = manifest[@"front_app"];
    }
    NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:info
                                                                   format:NSPropertyListXMLFormat_v1_0
                                                                  options:0
                                                                    error:nil];
    SFBWriteAtomicFile(infoPath, plistData, 0644, NULL);

    // 5. Write pending verification marker for crash auto-rollback.
    if (localBuild > 0) {
        NSDictionary *pv = @{
            @"new_build": @(newBuild),
            @"prev_build": @(localBuild),
            @"new_version": newVersion,
            @"prev_version": localVersion,
            @"fail_count": @0,
        };
        NSData *pvData = [NSJSONSerialization dataWithJSONObject:pv options:0 error:nil];
        SFBWriteAtomicFile([bundlePath stringByAppendingPathComponent:@".pending_verify.json"], pvData, 0644, NULL);
    }

    [fm removeItemAtPath:readyPath error:nil];
    [fm removeItemAtPath:stagingDir error:nil];
    SFBMakeBundleOwnedByMobile(bundlePath);

    if (outResult) {
        *outResult = @{
            @"ok": @YES,
            @"updated": @YES,
            @"script_id": info[@"ScriptId"] ?: @"",
            @"version": newVersion,
            @"build_code": @(newBuild),
            @"changelog": [manifest[@"changelog"] isKindOfClass:[NSString class]] ? manifest[@"changelog"] : @"",
        };
    }
    return YES;
}

BOOL SFBCheckAndUpdateBundle(NSString *bundlePath,
                             NSTimeInterval timeoutSec,
                             BOOL allowOfflineFallback,
                             NSDictionary **outResult,
                             NSError **error) {
    NSRecursiveLock *lock = SFBCloudSyncLock();
    [lock lock];
    @try {
        // First commit any previously staged update if present.
        NSString *readyPath = [bundlePath stringByAppendingPathComponent:@".update_ready"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:readyPath]) {
            NSDictionary *commitRes = nil;
            if (SFBCommitStagedUpdate(bundlePath, &commitRes, nil)) {
                if (outResult) *outResult = commitRes;
                return YES;
            }
        }

        NSDictionary *stageRes = nil;
        if (!SFBStageUpdateForBundle(bundlePath, timeoutSec, allowOfflineFallback, &stageRes, error)) {
            return NO;
        }
        if ([stageRes[@"staged"] boolValue]) {
            return SFBCommitStagedUpdate(bundlePath, outResult, error);
        }
        if (outResult) *outResult = stageRes;
        return YES;
    } @finally {
        [lock unlock];
    }
}

BOOL SFBRecordRunOutcomeAndMaybeRollback(NSString *bundlePath,
                                         NSTimeInterval elapsedSec,
                                         int exitCode,
                                         BOOL canceledByUser,
                                         NSString **outRollbackMessage) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *pvPath = [bundlePath stringByAppendingPathComponent:@".pending_verify.json"];
    NSData *pvData = [NSData dataWithContentsOfFile:pvPath];
    if (!pvData) return NO;

    NSMutableDictionary *pv = [[NSJSONSerialization JSONObjectWithData:pvData options:0 error:nil] mutableCopy];
    if (![pv isKindOfClass:[NSMutableDictionary class]]) {
        [fm removeItemAtPath:pvPath error:nil];
        return NO;
    }

    if (canceledByUser || exitCode == 0 || exitCode == 75 || elapsedSec >= 10.0) {
        [fm removeItemAtPath:pvPath error:nil];
        return NO;
    }

    NSInteger fails = [pv[@"fail_count"] integerValue] + 1;
    if (fails < 2) {
        pv[@"fail_count"] = @(fails);
        NSData *updated = [NSJSONSerialization dataWithJSONObject:pv options:0 error:nil];
        SFBWriteAtomicFile(pvPath, updated, 0644, NULL);
        return NO;
    }

    NSString *prevDir = [bundlePath stringByAppendingPathComponent:@".prev"];
    if (![fm fileExistsAtPath:[prevDir stringByAppendingPathComponent:@"payload.sfb"]]) {
        [fm removeItemAtPath:pvPath error:nil];
        return NO;
    }

    for (NSString *fname in @[@"payload.sfb", @"manifest.json", @"manifest.sig", @"info.plist", @"index.html", @"settings.js", @"ui.json", @".key.enc"]) {
        NSString *src = [prevDir stringByAppendingPathComponent:fname];
        if ([fm fileExistsAtPath:src]) {
            SFBCopyReplaceFile(src, [bundlePath stringByAppendingPathComponent:fname]);
        }
    }
    [fm removeItemAtPath:pvPath error:nil];
    SFBMakeBundleOwnedByMobile(bundlePath);

    if (outRollbackMessage) {
        *outRollbackMessage = [NSString stringWithFormat:@"v%@ 启动异常，已自动回退到 v%@",
                               pv[@"new_version"] ?: @"?", pv[@"prev_version"] ?: @"?"];
    }
    return YES;
}

#pragma mark - High-Level Cloud Sync Dispatcher (TASK_CLOUD_SYNC = 50)

static NSString *SFBSanitizeBundleDirName(NSString *rawName, NSString *fallbackId) {
    NSString *base = rawName.length ? rawName : fallbackId;
    NSMutableString *clean = [NSMutableString string];
    for (NSUInteger i = 0; i < base.length; i++) {
        unichar c = [base characterAtIndex:i];
        if (c == '/' || c == '\\' || c == ':' || c < 32) continue;
        [clean appendFormat:@"%C", c];
    }
    NSString *trimmed = [clean stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || [trimmed hasPrefix:@"."]) trimmed = fallbackId;
    return [trimmed stringByAppendingString:@".bdl"];
}

NSDictionary *SFBHandleCloudSyncRequest(NSDictionary *request) {
    NSString *action = [request[@"action"] isKindOfClass:[NSString class]] ? request[@"action"] : @"";
    NSDictionary *cfg = SFBLoadCloudConfig();
    NSError *err = nil;

    if ([action isEqualToString:@"probe_cert"]) {
        NSDictionary *res = SFBProbeServerCertificate(&err);
        if (!res) return @{@"ok": @NO, @"error": err.localizedDescription ?: @"获取服务器证书失败"};
        return res;
    }

    if ([action isEqualToString:@"trust_cert"]) {
        NSString *expected = [request[@"expected_sha256"] isKindOfClass:[NSString class]] ? request[@"expected_sha256"] : nil;
        BOOL resetPub = [request[@"reset_pubkey"] boolValue];
        NSDictionary *res = SFBTrustAndPinServerCertificate(expected, resetPub, &err);
        if (!res) return @{@"ok": @NO, @"error": err.localizedDescription ?: @"锁定服务器证书失败"};
        return res;
    }

    if ([action isEqualToString:@"bind_pubkey"] || [action isEqualToString:@"reset_pubkey"]) {
        BOOL reset = [action isEqualToString:@"reset_pubkey"];
        if (reset && [request[@"reset_ca"] boolValue]) {
            NSMutableDictionary *mcfg = [cfg mutableCopy] ?: [NSMutableDictionary dictionary];
            NSString *curCA = [mcfg[@"ca_cert_path"] isKindOfClass:[NSString class]] ? mcfg[@"ca_cert_path"] : @"";
            if ([curCA isEqualToString:kAutoPinnedCAPath]) {
                [[NSFileManager defaultManager] removeItemAtPath:kAutoPinnedCAPath error:nil];
                mcfg[@"ca_cert_path"] = @"";
                [mcfg removeObjectForKey:@"pinned_ca_sha256"];
                SFBSaveCloudConfig(mcfg);
            }
        }
        NSDictionary *res = SFBBindPublicKey(reset, &err);
        if (!res) return @{@"ok": @NO, @"error": err.localizedDescription ?: @"绑定公钥失败"};
        return res;
    }

    if ([action isEqualToString:@"list"]) {
        NSString *ch = [request[@"channel"] isKindOfClass:[NSString class]] ? request[@"channel"] : @"";
        NSString *path = ch.length ? [@"/api/updates/scripts?channel=" stringByAppendingString:ch] : @"/api/updates/scripts";
        NSInteger status = 0;
        NSData *resp = SFBHTTPRequest(cfg, @"GET", path, nil, 15.0, &status, &err);
        if (!resp) return @{@"ok": @NO, @"error": err.localizedDescription ?: @"网络失败"};
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:resp options:0 error:nil];
        if (status != 200 || ![json isKindOfClass:[NSDictionary class]]) {
            return @{@"ok": @NO, @"error": [json[@"error"] isKindOfClass:[NSString class]] ? json[@"error"] : [NSString stringWithFormat:@"获取列表失败 (HTTP %ld)", (long)status]};
        }
        return json;
    }

    if ([action isEqualToString:@"install"]) {
        NSString *scriptId = [request[@"script_id"] isKindOfClass:[NSString class]] ? request[@"script_id"] : @"";
        NSString *name = [request[@"name"] isKindOfClass:[NSString class]] ? request[@"name"] : scriptId;
        NSString *channel = [request[@"channel"] isKindOfClass:[NSString class]] && [request[@"channel"] length]
            ? request[@"channel"]
            : ([cfg[@"channel"] isKindOfClass:[NSString class]] && [cfg[@"channel"] length] ? cfg[@"channel"] : @"stable");
        if (scriptId.length == 0) return @{@"ok": @NO, @"error": @"缺少 script_id"};

        NSRecursiveLock *lock = SFBCloudSyncLock();
        [lock lock];
        @try {
            NSString *bundlePath = [kScriptsRoot stringByAppendingPathComponent:SFBSanitizeBundleDirName(name, scriptId)];
            NSFileManager *fm = [NSFileManager defaultManager];
            BOOL existedBefore = [fm fileExistsAtPath:bundlePath];
            [fm createDirectoryAtPath:bundlePath withIntermediateDirectories:YES attributes:nil error:nil];

            NSString *infoPath = [bundlePath stringByAppendingPathComponent:@"info.plist"];
            if (![fm fileExistsAtPath:infoPath]) {
                NSDictionary *seed = @{
                    @"Entry": @"payload.sfb",
                    @"Protected": @YES,
                    @"ScriptId": scriptId,
                    @"Version": @"0.0.0",
                    @"BuildCode": @0,
                    @"Channel": channel,
                };
                NSData *plist = [NSPropertyListSerialization dataWithPropertyList:seed format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
                SFBWriteAtomicFile(infoPath, plist, 0644, NULL);
            }

            NSDictionary *res = nil;
            if (!SFBCheckAndUpdateBundle(bundlePath, 20.0, NO, &res, &err)) {
                if (!existedBefore && ![fm fileExistsAtPath:[bundlePath stringByAppendingPathComponent:@"payload.sfb"]]) {
                    [fm removeItemAtPath:bundlePath error:nil];
                }
                return @{@"ok": @NO, @"error": err.localizedDescription ?: @"安装失败"};
            }
            SFBMakeBundleOwnedByMobile(bundlePath);
            NSMutableDictionary *out = [res mutableCopy] ?: [NSMutableDictionary dictionary];
            out[@"bundle_path"] = bundlePath;
            return out;
        } @finally {
            [lock unlock];
        }
    }

    if ([action isEqualToString:@"update"]) {
        NSString *bundlePath = [request[@"bundle_path"] isKindOfClass:[NSString class]] ? request[@"bundle_path"] : @"";
        if (bundlePath.length == 0) return @{@"ok": @NO, @"error": @"缺少 bundle_path"};
        NSRecursiveLock *lock = SFBCloudSyncLock();
        [lock lock];
        @try {
            NSDictionary *res = nil;
            if (!SFBCheckAndUpdateBundle(bundlePath, 20.0, NO, &res, &err)) {
                return @{@"ok": @NO, @"error": err.localizedDescription ?: @"更新失败"};
            }
            SFBMakeBundleOwnedByMobile(bundlePath);
            return res ?: @{@"ok": @YES, @"updated": @NO};
        } @finally {
            [lock unlock];
        }
    }

    if ([action isEqualToString:@"delete"]) {
        NSString *rawPath = [request[@"bundle_path"] isKindOfClass:[NSString class]] ? request[@"bundle_path"] : @"";
        NSString *stdRoot = [kScriptsRoot stringByStandardizingPath];
        NSString *stdTarget = [rawPath stringByStandardizingPath];
        NSString *prefix = [stdRoot stringByAppendingString:@"/"];
        if (stdTarget.length == 0 || ![stdTarget hasPrefix:prefix] || [stdTarget isEqualToString:stdRoot]) {
            return @{@"ok": @NO, @"error": @"拒绝删除脚本目录之外的路径"};
        }
        NSRecursiveLock *lock = SFBCloudSyncLock();
        [lock lock];
        @try {
            NSFileManager *fm = [NSFileManager defaultManager];
            if (![fm fileExistsAtPath:stdTarget]) {
                return @{@"ok": @YES, @"deleted": @NO};
            }
            NSError *rmErr = nil;
            if (![fm removeItemAtPath:stdTarget error:&rmErr]) {
                return @{@"ok": @NO, @"error": rmErr.localizedDescription ?: @"删除失败"};
            }
            return @{@"ok": @YES, @"deleted": @YES};
        } @finally {
            [lock unlock];
        }
    }

    if ([action isEqualToString:@"check_platform"]) {
        NSString *scheme = SFBCurrentJailbreakScheme();
        NSString *cur = SFBCurrentPlatformVersion();
        NSString *path = [NSString stringWithFormat:@"/api/updates/platform?scheme=%@&current_version=%@",
                          scheme, [cur stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]]];
        NSInteger status = 0;
        NSData *resp = SFBHTTPRequest(cfg, @"GET", path, nil, 15.0, &status, &err);
        if (!resp) return @{@"ok": @NO, @"error": err.localizedDescription ?: @"检查底座更新失败"};
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:resp options:0 error:nil];
        if (status != 200 || ![json isKindOfClass:[NSDictionary class]]) {
            return @{@"ok": @NO, @"error": [json[@"error"] isKindOfClass:[NSString class]] ? json[@"error"] : [NSString stringWithFormat:@"检查底座失败 (HTTP %ld)", (long)status]};
        }
        NSMutableDictionary *out = [json mutableCopy];
        out[@"current_version"] = cur;
        out[@"scheme"] = scheme;
        return out;
    }

    return @{@"ok": @NO, @"error": @"未知的云同步操作"};
}
