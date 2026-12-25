#ifndef ZX_CLOUD_UPDATE_HELPER_H
#define ZX_CLOUD_UPDATE_HELPER_H

#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

static NSString *const ZXCloudConfigFilePath = @"/var/mobile/Library/IOS-SFP/config/tweak/cloud_update.plist";
static NSString *const ZXPlaySettingsFilePath = @"/var/mobile/Library/IOS-SFP/config/tweak/script_play_settings.plist";
static NSString *const ZXDeviceHealthConfigFilePath = @"/var/mobile/Library/IOS-SFP/config/tweak/device_health.json";

static inline BOOL ZXBatteryGuardEnabled(void) {
    NSData *data = [NSData dataWithContentsOfFile:ZXDeviceHealthConfigFilePath];
    if (!data.length) return NO;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *cl = [obj[@"chargeLimit"] isKindOfClass:[NSDictionary class]] ? obj[@"chargeLimit"] : nil;
    return [cl[@"enabled"] boolValue];
}

static inline BOOL ZXDaemonModeForBundle(NSString *bundlePath) {
    if (![bundlePath isKindOfClass:[NSString class]] || bundlePath.length == 0) return NO;
    NSString *std = [bundlePath stringByStandardizingPath];
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:ZXPlaySettingsFilePath];
    NSDictionary *ind = [cfg isKindOfClass:[NSDictionary class]] ? cfg[@"individual_configs"] : nil;
    NSDictionary *entry = [ind isKindOfClass:[NSDictionary class]] ? (ind[std] ?: ind[bundlePath]) : nil;
    return [entry isKindOfClass:[NSDictionary class]] && [entry[@"daemon_mode"] boolValue];
}

static inline BOOL ZXSetDaemonModeForBundle(NSString *bundlePath, BOOL enabled) {
    if (![bundlePath isKindOfClass:[NSString class]] || bundlePath.length == 0) return NO;
    NSString *std = [bundlePath stringByStandardizingPath];
    NSMutableDictionary *cfg = [[NSDictionary dictionaryWithContentsOfFile:ZXPlaySettingsFilePath] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *ind = [cfg[@"individual_configs"] isKindOfClass:[NSDictionary class]]
        ? [cfg[@"individual_configs"] mutableCopy] : [NSMutableDictionary dictionary];
    NSMutableDictionary *entry = [(ind[std] ?: ind[bundlePath]) isKindOfClass:[NSDictionary class]]
        ? [(ind[std] ?: ind[bundlePath]) mutableCopy] : [NSMutableDictionary dictionary];
    entry[@"daemon_mode"] = @(enabled);
    if (![bundlePath isEqualToString:std]) [ind removeObjectForKey:bundlePath];
    ind[std] = entry;
    cfg[@"individual_configs"] = ind;
    return [cfg writeToFile:ZXPlaySettingsFilePath atomically:YES];
}

static inline BOOL ZXBundleIsProtected(NSString *bundlePath) {
    if (![bundlePath isKindOfClass:[NSString class]] || bundlePath.length == 0) return NO;
    if (![bundlePath.pathExtension.lowercaseString isEqualToString:@"bdl"]) return NO;
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"info.plist"]];
    if (![info isKindOfClass:[NSDictionary class]]) return NO;
    if ([info[@"Protected"] boolValue]) return YES;
    NSString *entry = [info[@"Entry"] isKindOfClass:[NSString class]] ? info[@"Entry"] : @"";
    return [entry.pathExtension.lowercaseString isEqualToString:@"sfb"];
}

static inline NSDictionary *ZXCloudConfigLoad(void) {
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:ZXCloudConfigFilePath];
    return [cfg isKindOfClass:[NSDictionary class]] ? cfg : @{};
}

static inline BOOL ZXCloudConfigSave(NSDictionary *cfg) {
    if (![cfg isKindOfClass:[NSDictionary class]]) return NO;
    [[NSFileManager defaultManager] createDirectoryAtPath:[ZXCloudConfigFilePath stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:cfg
                                                              format:NSPropertyListXMLFormat_v1_0
                                                             options:0
                                                               error:nil];
    if (!data) return NO;
    NSString *tmp = [ZXCloudConfigFilePath stringByAppendingString:@".tmp"];
    int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return NO;
    fchmod(fd, 0600);
    const uint8_t *p = (const uint8_t *)data.bytes;
    size_t left = data.length;
    BOOL ok = YES;
    while (left > 0) {
        ssize_t w = write(fd, p, left);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) { ok = NO; break; }
        p += w;
        left -= (size_t)w;
    }
    close(fd);
    if (!ok || rename(tmp.fileSystemRepresentation, ZXCloudConfigFilePath.fileSystemRepresentation) != 0) {
        unlink(tmp.fileSystemRepresentation);
        return NO;
    }
    chmod(ZXCloudConfigFilePath.fileSystemRepresentation, 0600);
    return YES;
}

static inline void ZXTaskJSONPerform(int taskType, int timeoutSec, NSDictionary *request, void (^completion)(NSDictionary *result)) {
    NSDictionary *reqCopy = [request copy] ?: @{};
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = nil;
        NSData *json = [NSJSONSerialization dataWithJSONObject:reqCopy options:0 error:nil];
        if (!json) {
            result = @{@"ok": @NO, @"error": @"请求编码失败"};
        } else {
            int s = socket(AF_INET, SOCK_STREAM, 0);
            if (s < 0) {
                result = @{@"ok": @NO, @"error": @"无法创建本机连接"};
            } else {
                struct timeval tv = {timeoutSec > 0 ? timeoutSec : 15, 0};
                setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
                struct sockaddr_in addr;
                memset(&addr, 0, sizeof(addr));
                addr.sin_family = AF_INET;
                addr.sin_port = htons(6000);
                inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);

                if (connect(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
                    result = @{@"ok": @NO, @"error": @"IOS-SFP 服务未响应（端口 6000）"};
                } else {
                    NSString *line = [NSString stringWithFormat:@"%d%@\r\n", taskType, [json base64EncodedStringWithOptions:0]];
                    NSData *outData = [line dataUsingEncoding:NSUTF8StringEncoding];
                    const uint8_t *sp = (const uint8_t *)outData.bytes;
                    size_t sleft = outData.length;
                    while (sleft > 0) {
                        ssize_t n = send(s, sp, sleft, 0);
                        if (n < 0 && errno == EINTR) continue;
                        if (n <= 0) break;
                        sp += n;
                        sleft -= (size_t)n;
                    }

                    NSMutableData *buf = [NSMutableData data];
                    NSData *crlf = [NSData dataWithBytes:"\r\n" length:2];
                    uint8_t chunk[4096];
                    NSRange headerEnd = NSMakeRange(NSNotFound, 0);
                    while (headerEnd.location == NSNotFound && buf.length < 16384) {
                        ssize_t n = recv(s, chunk, sizeof(chunk), 0);
                        if (n < 0 && errno == EINTR) continue;
                        if (n <= 0) break;
                        [buf appendBytes:chunk length:(NSUInteger)n];
                        headerEnd = [buf rangeOfData:crlf options:0 range:NSMakeRange(0, buf.length)];
                    }

                    if (headerEnd.location == NSNotFound) {
                        result = @{@"ok": @NO, @"error": @"服务响应超时或格式无效"};
                    } else {
                        NSString *header = [[NSString alloc] initWithData:[buf subdataWithRange:NSMakeRange(0, headerEnd.location)]
                                                                 encoding:NSUTF8StringEncoding];
                        NSArray<NSString *> *parts = [header componentsSeparatedByString:@";;"];
                        if (parts.count >= 3 && [parts[0] isEqualToString:@"0"]) {
                            NSUInteger bodyLen = (NSUInteger)[parts[2] longLongValue];
                            NSMutableData *body = [NSMutableData dataWithData:
                                [buf subdataWithRange:NSMakeRange(headerEnd.location + 2, buf.length - (headerEnd.location + 2))]];
                            while (body.length < bodyLen && bodyLen <= 4 * 1024 * 1024) {
                                ssize_t n = recv(s, chunk, sizeof(chunk), 0);
                                if (n < 0 && errno == EINTR) continue;
                                if (n <= 0) break;
                                [body appendBytes:chunk length:(NSUInteger)n];
                            }
                            if (body.length >= bodyLen) {
                                id parsed = [NSJSONSerialization JSONObjectWithData:[body subdataWithRange:NSMakeRange(0, bodyLen)] options:0 error:nil];
                                if ([parsed isKindOfClass:[NSDictionary class]]) {
                                    result = (NSDictionary *)parsed;
                                }
                            }
                            if (!result) result = @{@"ok": @NO, @"error": @"无法解析服务返回结果"};
                        } else {
                            NSString *msg = (parts.count >= 2) ? parts[1] : (header ?: @"服务调用失败");
                            result = @{@"ok": @NO, @"error": msg};
                        }
                    }
                }
                close(s);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(result ?: @{@"ok": @NO, @"error": @"未知错误"});
        });
    });
}

static inline void ZXCloudSyncPerform(NSDictionary *request, void (^completion)(NSDictionary *result)) {
    ZXTaskJSONPerform(50, 180, request, completion);
}

static inline void ZXDeviceControlPerform(NSDictionary *request, void (^completion)(NSDictionary *result)) {
    ZXTaskJSONPerform(51, 20, request, completion);
}

#endif
