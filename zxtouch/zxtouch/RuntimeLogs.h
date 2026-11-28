#ifndef ZX_RUNTIME_LOGS_H
#define ZX_RUNTIME_LOGS_H

#import <Foundation/Foundation.h>
#import <string.h>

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
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"MM-dd-yyyy HH:mm:ss";
    NSMutableString *filtered = [NSMutableString string];
    BOOL include = legacy;
    for (NSString *line in [content componentsSeparatedByString:@"\n"]) {
        if (line.length >= 20 && [line characterAtIndex:19] == ':') {
            NSDate *stamp = [formatter dateFromString:[line substringToIndex:19]];
            if (stamp) include = [stamp compare:cutoff] != NSOrderedAscending;
        }
        if (include && line.length) [filtered appendFormat:@"%@\n",line];
    }
    return filtered;
}

static NSString *ZXReadRuntimeLogs(NSUInteger maximumLength) {
    ZXPruneRuntimeLogs();
    NSMutableArray *paths = [NSMutableArray array];
    NSString *legacy = [ZXRuntimeLogDirectory() stringByAppendingPathComponent:@"output"];
    NSDate *modified = [[[NSFileManager defaultManager] attributesOfItemAtPath:legacy error:nil] fileModificationDate];
    NSDate *cutoff = [NSDate dateWithTimeIntervalSinceNow:-48 * 60 * 60];
    if (modified && [modified compare:cutoff] != NSOrderedAscending) [paths addObject:legacy];
    [paths addObjectsFromArray:ZXReadableRuntimeLogPaths(cutoff)];
    NSMutableString *logs = [NSMutableString string];
    for (NSString *path in paths) {
        NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
        if (!handle) continue;
        @try {
            unsigned long long length = [handle seekToEndOfFile];
            unsigned long long start = length > maximumLength * 4 ? length - maximumLength * 4 : 0;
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
            if (content) [logs appendString:ZXFilterRuntimeLogContent(content,cutoff,
                [path isEqualToString:legacy])];
        } @catch (NSException *exception) {
            NSLog(@"ZXTouch: read runtime log failed: %@", exception.reason);
        } @finally { [handle closeFile]; }
        if (logs.length > maximumLength)
            [logs deleteCharactersInRange:NSMakeRange(0, logs.length - maximumLength)];
    }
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
