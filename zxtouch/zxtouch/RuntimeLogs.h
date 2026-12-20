#ifndef ZX_RUNTIME_LOGS_H
#define ZX_RUNTIME_LOGS_H

#import <Foundation/Foundation.h>
#import <string.h>
#import <time.h>

static inline BOOL ZXParseLogTimestampKey(const char *line, size_t len, int64_t *outKey) {
    if (len < 20 || line[2] != '-' || line[5] != '-' || line[10] != ' ' ||
        line[13] != ':' || line[16] != ':' || line[19] != ':') {
        return NO;
    }
    static const int pos[14] = {0, 1, 3, 4, 6, 7, 8, 9, 11, 12, 14, 15, 17, 18};
    int d[14];
    for (int i = 0; i < 14; ++i) {
        unsigned char c = (unsigned char)line[pos[i]];
        if (c < '0' || c > '9') return NO;
        d[i] = c - '0';
    }
    int64_t month = d[0] * 10 + d[1];
    int64_t day = d[2] * 10 + d[3];
    int64_t year = d[4] * 1000 + d[5] * 100 + d[6] * 10 + d[7];
    int64_t hour = d[8] * 10 + d[9];
    int64_t minute = d[10] * 10 + d[11];
    int64_t second = d[12] * 10 + d[13];
    if (month < 1 || month > 12 || day < 1 || day > 31 || hour > 23 || minute > 59 || second > 59) {
        return NO;
    }
    *outKey = year * 10000000000LL + month * 100000000LL + day * 1000000LL +
              hour * 10000LL + minute * 100LL + second;
    return YES;
}

static inline int64_t ZXCutoffTimestampKey(NSDate *cutoff) {
    time_t ts = (time_t)[cutoff timeIntervalSince1970];
    struct tm lt;
    localtime_r(&ts, &lt);
    return (int64_t)(lt.tm_year + 1900) * 10000000000LL +
           (int64_t)(lt.tm_mon + 1) * 100000000LL +
           (int64_t)lt.tm_mday * 1000000LL +
           (int64_t)lt.tm_hour * 10000LL +
           (int64_t)lt.tm_min * 100LL +
           (int64_t)lt.tm_sec;
}

static NSString *ZXRuntimeLogDirectory(void) {
    return @"/var/mobile/Library/ZXTouch/coreutils/ScriptRuntime";
}

static NSArray<NSString *> *ZXRuntimeLogPaths(void) {
    NSCalendar *calendar = [NSCalendar currentCalendar];
    NSDate *today = [calendar startOfDayForDate:[NSDate date]];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.calendar = calendar;
    formatter.timeZone = calendar.timeZone;
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd";
    NSMutableArray *paths = [NSMutableArray array];
    [paths addObject:[ZXRuntimeLogDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"output-%@.log", [formatter stringFromDate:today]]]];
    return paths;
}

static void ZXPruneRuntimeLogs(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-48 * 60 * 60];
    NSString *directory = ZXRuntimeLogDirectory();
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd";
    NSCalendar *calendar = [NSCalendar currentCalendar];
    for (NSString *name in [fm contentsOfDirectoryAtPath:directory error:nil]) {
        if (![name hasPrefix:@"output-"] || ![name hasSuffix:@".log"]) continue;
        if (name.length != @"output-0000-00-00.log".length) continue;
        NSString *path = [directory stringByAppendingPathComponent:name];
        NSString *day = [name substringWithRange:NSMakeRange(7, 10)];
        NSDate *date = [formatter dateFromString:day];
        NSDate *end = date ? [calendar dateByAddingUnit:NSCalendarUnitDay value:1 toDate:date options:0] : nil;
        if (end && [end compare:cutoff] != NSOrderedDescending)
            [fm removeItemAtPath:path error:nil];
    }
    NSString *legacy = [directory stringByAppendingPathComponent:@"output"];
    NSDate *modified = [[fm attributesOfItemAtPath:legacy error:nil] fileModificationDate];
    if (modified && [modified compare:cutoff] == NSOrderedAscending)
        [fm removeItemAtPath:legacy error:nil];
}

static NSArray<NSString *> *ZXReadableRuntimeLogPaths(NSDate *cutoff) {
    NSMutableArray *paths = [NSMutableArray array];
    NSString *directory = ZXRuntimeLogDirectory();
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd";
    NSCalendar *calendar = [NSCalendar currentCalendar];
    for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:directory error:nil]) {
        if (![name hasPrefix:@"output-"] || ![name hasSuffix:@".log"] ||
            name.length != @"output-0000-00-00.log".length) continue;
        NSDate *start = [formatter dateFromString:[name substringWithRange:NSMakeRange(7,10)]];
        NSDate *end = start ? [calendar dateByAddingUnit:NSCalendarUnitDay value:1 toDate:start options:0] : nil;
        if (end && [end compare:cutoff] == NSOrderedDescending)
            [paths addObject:[directory stringByAppendingPathComponent:name]];
    }
    [paths sortUsingSelector:@selector(compare:)];
    return paths;
}

static NSString *ZXFilterRuntimeLogContent(NSString *content, NSDate *cutoff, BOOL legacy) {
    NSData *utf8 = [content dataUsingEncoding:NSUTF8StringEncoding];
    if (!utf8.length) return @"";
    const char *bytes = (const char *)utf8.bytes;
    size_t total = utf8.length;
    int64_t cutoffKey = ZXCutoffTimestampKey(cutoff);
    NSMutableData *filtered = [NSMutableData dataWithCapacity:total];
    BOOL include = legacy;
    size_t offset = 0;
    while (offset < total) {
        const char *nl = (const char *)memchr(bytes + offset, '\n', total - offset);
        size_t lineLen = nl ? (size_t)(nl - (bytes + offset)) : (total - offset);
        if (lineLen >= 20 && bytes[offset + 19] == ':') {
            int64_t key = 0;
            if (ZXParseLogTimestampKey(bytes + offset, lineLen, &key)) {
                include = (key >= cutoffKey);
            }
        }
        if (include && lineLen > 0) {
            [filtered appendBytes:bytes + offset length:lineLen];
            [filtered appendBytes:"\n" length:1];
        }
        offset += lineLen + (nl ? 1 : 0);
    }
    NSString *result = [[NSString alloc] initWithData:filtered encoding:NSUTF8StringEncoding];
    return result ?: @"";
}

static NSString *ZXReadRuntimeLogs(NSUInteger maximumLength) {
    ZXPruneRuntimeLogs();
    NSMutableArray *paths = [NSMutableArray array];
    NSString *legacy = [ZXRuntimeLogDirectory() stringByAppendingPathComponent:@"output"];
    NSDate *modified = [[[NSFileManager defaultManager] attributesOfItemAtPath:legacy error:nil] fileModificationDate];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-48 * 60 * 60];
    if (modified && [modified compare:cutoff] != NSOrderedAscending) [paths addObject:legacy];
    [paths addObjectsFromArray:ZXReadableRuntimeLogPaths(cutoff)];
    NSMutableArray<NSString *> *chunks = [NSMutableArray array];
    NSUInteger collectedLength = 0;
    unsigned long long perFileReadCap = (unsigned long long)maximumLength + 65536ULL;
    for (NSInteger idx = (NSInteger)paths.count - 1; idx >= 0 && collectedLength < maximumLength; --idx) {
        NSString *path = paths[(NSUInteger)idx];
        NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
        if (!handle) continue;
        @try {
            unsigned long long length = [handle seekToEndOfFile];
            unsigned long long start = length > perFileReadCap ? length - perFileReadCap : 0;
            [handle seekToFileOffset:start];
            NSMutableData *data = [[handle readDataToEndOfFile] mutableCopy];
            if (start && data.length) {
                const void *newline = memchr(data.bytes, '\n', data.length);
                if (newline) {
                    NSUInteger skip = (const uint8_t *)newline - (const uint8_t *)data.bytes + 1;
                    [data replaceBytesInRange:NSMakeRange(0, skip) withBytes:NULL length:0];
                } else [data setLength:0];
            }
            NSString *content = nil;
            for (NSUInteger skip = 0; skip < 4 && skip < data.length; ++skip) {
                content = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(skip, data.length - skip)]
                                               encoding:NSUTF8StringEncoding];
                if (content) break;
            }
            if (content) {
                NSString *filtered = ZXFilterRuntimeLogContent(content,cutoff,
                    [path isEqualToString:legacy]);
                if (filtered.length) {
                    [chunks addObject:filtered];
                    collectedLength += filtered.length;
                }
            }
        } @catch (NSException *exception) {
            NSLog(@"ZXTouch: read runtime log failed: %@", exception.reason);
        } @finally { [handle closeFile]; }
    }
    NSMutableString *logs = [NSMutableString stringWithCapacity:MIN(collectedLength, maximumLength + 4096)];
    for (NSInteger i = (NSInteger)chunks.count - 1; i >= 0; --i) {
        [logs appendString:chunks[(NSUInteger)i]];
    }
    if (logs.length > maximumLength)
        [logs deleteCharactersInRange:NSMakeRange(0, logs.length - maximumLength)];
    return logs;
}

static BOOL ZXClearRuntimeLogs(NSError **error) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *paths = [NSMutableArray arrayWithObject:
        [ZXRuntimeLogDirectory() stringByAppendingPathComponent:@"output"]];
    [paths addObjectsFromArray:ZXRuntimeLogPaths()];
    for (NSString *name in [fm contentsOfDirectoryAtPath:ZXRuntimeLogDirectory() error:nil]) {
        if ([name hasPrefix:@"output-"] && [name hasSuffix:@".log"] &&
            name.length == @"output-0000-00-00.log".length)
            [paths addObject:[ZXRuntimeLogDirectory() stringByAppendingPathComponent:name]];
    }
    for (NSString *path in paths) {
        if ([fm fileExistsAtPath:path] && ![fm removeItemAtPath:path error:error]) return NO;
    }
    return YES;
}

#endif
