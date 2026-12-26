// TODO: multiple client write back support


#include "SocketServer.h"
#include "Task.h"
#include "Runner.h"
#include "Common.h"
#include <errno.h>
#include <netinet/tcp.h>
#include <time.h>


static NSMutableDictionary *socketClients = NULL;
static NSMutableDictionary *socketClientBuffers = NULL;
static NSMutableDictionary *socketClientQueues = NULL;
static NSMutableDictionary *socketClientHandles = NULL;
@interface ZXSocketClientState : NSObject
@property (atomic) BOOL closed;
@property (nonatomic) BOOL eof;
@property (nonatomic) BOOL paused;
@property (nonatomic) NSUInteger queued;
@property (nonatomic) NSUInteger scanOffset;
@property (nonatomic) CFReadStreamRef readStream;
@property (nonatomic) CFWriteStreamRef writeStream;
@property (nonatomic) int nativeSocketHandle;
@property (nonatomic) CFRunLoopRef runLoop;
@end
@implementation ZXSocketClientState
@end

static NSMutableDictionary *socketClientStates = NULL;
static NSMutableDictionary *socketWriteStates = NULL;
static const NSUInteger zxMaxSocketClients = 32;
static const NSUInteger zxMaxPendingCommandBytes = 16 * 1024 * 1024;
static const NSUInteger zxMaxQueuedCommands = 32;
static const NSUInteger zxResumeQueuedCommands = 16;
static volatile int zxOpenSocketClients = 0;
static volatile int zxRejectedSocketClients = 0;
static volatile int zxSlowQueuedTasks = 0;
static volatile int zxSlowExecutingTasks = 0;
static volatile int64_t zxQueuedTaskCount = 0;
static volatile int64_t zxQueueTotalMs = 0;
static volatile int64_t zxQueueMaxMs = 0;
static volatile int64_t zxExecutedTaskCount = 0;
static volatile int64_t zxExecutionTotalMs = 0;
static volatile int64_t zxExecutionMaxMs = 0;
static int zxLastQueuedTaskCode = -1;
static int zxLastExecutedTaskCode = -1;
static int64_t zxLastQueueMs = 0;
static int64_t zxLastExecutionMs = 0;
static NSObject *zxTimingPairLock(void)
{
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSObject new]; });
    return lock;
}

static void zxRecordTaskDuration(volatile int64_t *count, volatile int64_t *total,
                                 volatile int64_t *maximum, double seconds)
{
    int64_t elapsed = (int64_t)(seconds * 1000.0);
    __sync_add_and_fetch(count, 1);
    __sync_add_and_fetch(total, elapsed);
    int64_t previous;
    do {
        previous = __sync_add_and_fetch(maximum, 0);
        if (elapsed <= previous) break;
    } while (!__sync_bool_compare_and_swap(maximum, previous, elapsed));
}
static NSMutableSet *socketLoopbackClients = NULL;
static NSString *const zxRequestClosedKey = @"com.iossfp.springboard.requestClosed";

ZXSocketClientClosedCheck zxSocketCurrentRequestClosedCheck(void)
{
    ZXSocketClientClosedCheck check = [NSThread currentThread].threadDictionary[zxRequestClosedKey];
    return check ?: ^BOOL { return NO; };
}

static double zxSocketMonotonicSeconds(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec + now.tv_nsec / 1000000000.0;
}

NSDictionary *zxSocketResourceSnapshot(void)
{
    int queueCode, executionCode;
    int64_t queueLast, executionLast;
    @synchronized (zxTimingPairLock()) {
        queueCode = zxLastQueuedTaskCode;
        queueLast = zxLastQueueMs;
        executionCode = zxLastExecutedTaskCode;
        executionLast = zxLastExecutionMs;
    }
    return @{  @"socketClients": @(__sync_add_and_fetch(&zxOpenSocketClients, 0)),
              @"socketClientLimit": @(zxMaxSocketClients),
              @"socketRejectedTotal": @(__sync_add_and_fetch(&zxRejectedSocketClients, 0)),
              @"slowQueuedTasks": @(__sync_add_and_fetch(&zxSlowQueuedTasks, 0)),
              @"slowExecutingTasks": @(__sync_add_and_fetch(&zxSlowExecutingTasks, 0)),
               @"queueLastTaskCode": @(queueCode),
               @"executionLastTaskCode": @(executionCode),
               @"queueTaskCount": @(__sync_add_and_fetch(&zxQueuedTaskCount, 0)),
               @"queueTotalMs": @(__sync_add_and_fetch(&zxQueueTotalMs, 0)),
               @"queueLastMs": @(queueLast),
               @"queueMaxMs": @(__sync_add_and_fetch(&zxQueueMaxMs, 0)),
               @"executionTaskCount": @(__sync_add_and_fetch(&zxExecutedTaskCount, 0)),
               @"executionTotalMs": @(__sync_add_and_fetch(&zxExecutionTotalMs, 0)),
               @"executionLastMs": @(executionLast),
               @"executionMaxMs": @(__sync_add_and_fetch(&zxExecutionMaxMs, 0)) };
}
void report_memory(void);
static void zxProcessPendingCommands(CFReadStreamRef readStream);
static void zxFinishSocketClient(CFReadStreamRef stream, ZXSocketClientState *state);
static void zxSetReadEvents(CFReadStreamRef stream, CFOptionFlags events)
{
    CFStreamClientContext context = {0, NULL, NULL, NULL, NULL};
    CFReadStreamSetClient(stream, events, readStream, &context);
}

// Reference: https://www.jianshu.com/p/9353105a9129

void socketServer()
{
    @autoreleasepool {
        CFSocketRef _socket = CFSocketCreate(kCFAllocatorDefault, PF_INET, SOCK_STREAM, IPPROTO_TCP, kCFSocketAcceptCallBack, TCPServerAcceptCallBack, NULL);
        
        if (_socket == NULL) {
            NSLog(@"### com.iossfp.springboard: failed to create socket.");
            return;
        }
        
        UInt32 reused = 1;
        
        setsockopt(CFSocketGetNative(_socket), SOL_SOCKET, SO_REUSEADDR, (const void *)&reused, sizeof(reused));
        
        struct sockaddr_in Socketaddr;
        memset(&Socketaddr, 0, sizeof(Socketaddr));
        Socketaddr.sin_len = sizeof(Socketaddr);
        Socketaddr.sin_family = AF_INET;
        
        Socketaddr.sin_addr.s_addr = inet_addr(ADDR);

        Socketaddr.sin_port = htons(PORT);
        
        CFDataRef address = CFDataCreate(kCFAllocatorDefault,  (UInt8 *)&Socketaddr, sizeof(Socketaddr));
        
        CFSocketError bindResult = CFSocketSetAddress(_socket, address);
        CFRelease(address);
        if (bindResult != kCFSocketSuccess) {
            NSLog(@"### com.iossfp.springboard: failed to bind socket on port %d", PORT);
            [@"socket-bind-failed" writeToFile:@"/var/mobile/d_sockfail.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil];
            if (_socket) CFRelease(_socket);
            return;
        }
        [@"socket-bound-ok" writeToFile:@"/var/mobile/d_sockbound.txt" atomically:YES encoding:NSUTF8StringEncoding error:nil];
        
        socketClients = [[NSMutableDictionary alloc] init];
        socketClientBuffers = [[NSMutableDictionary alloc] init];
        socketClientQueues = [[NSMutableDictionary alloc] init];
        socketClientHandles = [[NSMutableDictionary alloc] init];
        socketClientStates = [[NSMutableDictionary alloc] init];
        socketWriteStates = [[NSMutableDictionary alloc] init];
        socketLoopbackClients = [[NSMutableSet alloc] init];

        NSLog(@"### com.iossfp.springboard: connection waiting");
        CFRunLoopRef cfrunLoop = CFRunLoopGetCurrent();
        CFRunLoopSourceRef source = CFSocketCreateRunLoopSource(kCFAllocatorDefault, _socket, 0);

        CFRunLoopAddSource(cfrunLoop, source, kCFRunLoopCommonModes);

        CFRelease(source);
        CFRunLoopRun();
        CFSocketInvalidate(_socket);
        CFRelease(_socket);
    }

}

static void zxFinishSocketClient(CFReadStreamRef readStream, ZXSocketClientState *state)
{
    NSNumber *clientKey = @((long)readStream);
    if ([socketClientStates objectForKey:clientKey] != state) return;
    NSNumber *writeKey = @((long)state.writeStream);
    CFWriteStreamRef writeStream = state.writeStream;
    dispatch_queue_t clientQueue = [socketClientQueues objectForKey:clientKey];
    NSNumber *socketHandle = [socketClientHandles objectForKey:clientKey];
    [socketClients removeObjectForKey:clientKey];
    [socketClientBuffers removeObjectForKey:clientKey];
    [socketClientQueues removeObjectForKey:clientKey];
    [socketClientHandles removeObjectForKey:clientKey];
    [socketClientStates removeObjectForKey:clientKey];
    CFReadStreamClose(readStream);
    CFRelease(readStream);
    dispatch_async(clientQueue, ^{
        @synchronized (state) {
            state.closed = YES;
            @synchronized (socketWriteStates) {
                if (socketWriteStates[writeKey] == state)
                    [socketWriteStates removeObjectForKey:writeKey];
            }
            CFWriteStreamClose(writeStream);
            CFRelease(writeStream);
        }
        close(socketHandle.intValue);
        __sync_sub_and_fetch(&zxOpenSocketClients, 1);
    });
}

static void zxCloseSocketClient(CFReadStreamRef readStream, BOOL cancel)
{
    NSNumber *clientKey = @((long)readStream);
    ZXSocketClientState *state = [socketClientStates objectForKey:clientKey];
    if (!state) return;
    if (state.closed && !cancel) cancel = YES;
    if (state.eof && !cancel) return;
    NSNumber *socketHandle = [socketClientHandles objectForKey:clientKey];
    BOOL wasEOF = state.eof;
    state.eof = YES;
    if (cancel) {
        state.closed = YES;
        shutdown(socketHandle.intValue, SHUT_RDWR);
    }
    if (!wasEOF) {
        CFReadStreamSetClient(readStream, kCFStreamEventNone, NULL, NULL);
        CFReadStreamUnscheduleFromRunLoop(readStream, state.runLoop, kCFRunLoopCommonModes);
    }
    if (!cancel) zxProcessPendingCommands(readStream);
    if ([socketClientStates objectForKey:clientKey] != state) return;
    if (cancel || state.queued == 0) {
        zxRunnerStreamClosed(state.writeStream);
        @synchronized (socketLoopbackClients) {
            [socketLoopbackClients removeObject:@((long)state.writeStream)];
        }
        zxFinishSocketClient(readStream, state);
    }
}

static void readStream(CFReadStreamRef stream, CFStreamEventType eventype, void * clientCallBackInfo)
{
    if (eventype == kCFStreamEventEndEncountered || eventype == kCFStreamEventErrorOccurred) {
        zxCloseSocketClient(stream, eventype == kCFStreamEventErrorOccurred);
        return;
    }
    NSNumber *clientKey = @((long)stream);
    if (![socketClientHandles objectForKey:clientKey]) return;
    UInt8 readDataBuff[2048];
    CFIndex hasRead = CFReadStreamRead(stream, readDataBuff, sizeof(readDataBuff));
    if (hasRead <= 0) {
        if (hasRead < 0 || CFReadStreamGetStatus(stream) == kCFStreamStatusAtEnd)
            zxCloseSocketClient(stream, hasRead < 0);
        return;
    }

    NSMutableData *pendingData = [socketClientBuffers objectForKey:clientKey];
    [pendingData appendBytes:readDataBuff length:(NSUInteger)hasRead];
    zxProcessPendingCommands(stream);
}

static void zxReadAvailableFromStream(CFReadStreamRef stream)
{
    readStream(stream, kCFStreamEventHasBytesAvailable, NULL);
}

static void zxProcessPendingCommands(CFReadStreamRef readStream)
{
    NSNumber *clientKey = @((long)readStream);
    ZXSocketClientState *state = [socketClientStates objectForKey:clientKey];
    if (!state) return;
    NSMutableData *pendingData = [socketClientBuffers objectForKey:clientKey];
    dispatch_queue_t clientQueue = [socketClientQueues objectForKey:clientKey];
    CFWriteStreamRef clientWriteStream = state.writeStream;

    while ([pendingData length] >= 2 && state.queued < zxMaxQueuedCommands) {
        const UInt8 *bytes = (const UInt8 *)[pendingData bytes];
        NSUInteger commandLength = NSNotFound;
        for (NSUInteger index = state.scanOffset; index + 1 < [pendingData length]; index++) {
            if (bytes[index] == '\r' && bytes[index + 1] == '\n') {
                commandLength = index;
                break;
            }
        }

        if (commandLength == NSNotFound) {
            state.scanOffset = pendingData.length ? pendingData.length - 1 : 0;
            break;
        }
        state.scanOffset = 0;

        if (commandLength > zxMaxPendingCommandBytes) {
            zxCloseSocketClient(readStream, YES);
            return;
        }
        NSData *commandData = [pendingData subdataWithRange:NSMakeRange(0, commandLength)];
        [pendingData replaceBytesInRange:NSMakeRange(0, commandLength + 2)
                               withBytes:NULL
                                  length:0];

        if ([commandData length] < 2) {
            continue;
        }

        NSMutableData *nullTerminatedCommand = [commandData mutableCopy];
        const UInt8 terminator = 0;
        [nullTerminatedCommand appendBytes:&terminator length:1];

        ++state.queued;
        const double enqueuedAt = zxSocketMonotonicSeconds();
        const UInt8 *commandBytes = (const UInt8 *)commandData.bytes;
        const int taskCode = (commandBytes[0] - '0') * 10 + (commandBytes[1] - '0');
        dispatch_async(clientQueue, ^{
            @autoreleasepool {
                if (!state.closed) {
                    double startedAt = zxSocketMonotonicSeconds();
                    double queueSeconds = startedAt - enqueuedAt;
                    @synchronized (zxTimingPairLock()) {
                        zxLastQueuedTaskCode = taskCode;
                        zxLastQueueMs = (int64_t)(queueSeconds * 1000.0);
                    }
                    zxRecordTaskDuration(&zxQueuedTaskCount, &zxQueueTotalMs,
                                         &zxQueueMaxMs, queueSeconds);
                    if (queueSeconds > 1.0) {
                        __sync_add_and_fetch(&zxSlowQueuedTasks, 1);
                        zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP task=%d queueWait=%.3fs", taskCode, queueSeconds]);
                    }
                    ZXSocketClientClosedCheck requestClosed = [^BOOL { return state.closed; } copy];
                    [NSThread currentThread].threadDictionary[zxRequestClosedKey] = requestClosed;
                    @try {
                        processTask((UInt8 *)[nullTerminatedCommand mutableBytes], clientWriteStream);
                    } @catch (NSException *exception) {
                        zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP task=%d uncaught exception=%@ reason=%@",
                                            taskCode, exception.name, exception.reason]);
                        notifyClient((UInt8 *)"-1;;Internal exception\r\n", clientWriteStream);
                    } @finally {
                        [[NSThread currentThread].threadDictionary removeObjectForKey:zxRequestClosedKey];
                    }
                    double executionSeconds = zxSocketMonotonicSeconds() - startedAt;
                    @synchronized (zxTimingPairLock()) {
                        zxLastExecutedTaskCode = taskCode;
                        zxLastExecutionMs = (int64_t)(executionSeconds * 1000.0);
                    }
                    zxRecordTaskDuration(&zxExecutedTaskCount, &zxExecutionTotalMs,
                                         &zxExecutionMaxMs, executionSeconds);
                    if (executionSeconds > 1.0) {
                        __sync_add_and_fetch(&zxSlowExecutingTasks, 1);
                        zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP task=%d execution=%.3fs", taskCode, executionSeconds]);
                    }
                }
            }
            CFRunLoopPerformBlock(state.runLoop, kCFRunLoopCommonModes, ^{
                NSNumber *key = @((long)readStream);
                if ([socketClientStates objectForKey:key] != state) return;
                --state.queued;
                if (state.eof) {
                    if (!state.closed) zxProcessPendingCommands(readStream);
                    if ([socketClientStates objectForKey:key] == state &&
                        state.queued == 0) {
                        zxRunnerStreamClosed(state.writeStream);
                        @synchronized (socketLoopbackClients) {
                            [socketLoopbackClients removeObject:@((long)state.writeStream)];
                        }
                        zxFinishSocketClient(readStream, state);
                    }
                } else if (state.paused && state.queued <= zxResumeQueuedCommands) {
                    zxProcessPendingCommands(readStream);
                    if ([socketClientStates objectForKey:key] == state &&
                        state.queued < zxMaxQueuedCommands) {
                        state.paused = NO;
                        zxSetReadEvents(readStream, kCFStreamEventHasBytesAvailable |
                            kCFStreamEventEndEncountered | kCFStreamEventErrorOccurred);
                        while (!state.paused && !state.eof && !state.closed &&
                               [socketClientStates objectForKey:key] == state &&
                               CFReadStreamHasBytesAvailable(readStream)) {
                            zxReadAvailableFromStream(readStream);
                        }
                    }
                }
            });
            CFRunLoopWakeUp(state.runLoop);
        });
    }
    if ([socketClientStates objectForKey:clientKey] != state) return;
    if (state.queued == zxMaxQueuedCommands && !state.paused && !state.eof) {
        state.paused = YES;
        zxSetReadEvents(readStream, kCFStreamEventEndEncountered |
            kCFStreamEventErrorOccurred);
    }
    if (pendingData.length > zxMaxPendingCommandBytes + 1)
        zxCloseSocketClient(readStream, YES);
}

static int zxWriteClientData(const UInt8 *data, CFIndex length, CFWriteStreamRef client)
{
    CFIndex totalWritten = 0;
    struct timespec started;
    clock_gettime(CLOCK_MONOTONIC, &started);
    const double maxWriteSeconds = 15.0;

    while (totalWritten < length) {
        struct timespec now;
        clock_gettime(CLOCK_MONOTONIC, &now);
        double elapsed = (double)(now.tv_sec - started.tv_sec) +
                         (double)(now.tv_nsec - started.tv_nsec) / 1000000000.0;
        if (elapsed >= maxWriteSeconds) {
            NSLog(@"com.iossfp.springboard: socket write deadline after %ld/%ld bytes",
                  (long)totalWritten, (long)length);
            return -1;
        }
        CFIndex remaining = length - totalWritten;
        CFIndex written = CFWriteStreamWrite(client, data + totalWritten,
                                              remaining > 65536 ? 65536 : remaining);

        if (written > 0) {
            totalWritten += written;
            continue;
        }

        if (written == 0) {
            // The stream cannot accept bytes at this instant. That is ordinary
            // back-pressure rather than a failure, and it is routine when
            // sending a payload as large as a screenshot. Returning here would
            // abandon the transfer half sent, so wait briefly and retry.
            CFStreamStatus status = CFWriteStreamGetStatus(client);
            if (status == kCFStreamStatusError || status == kCFStreamStatusClosed ||
                status == kCFStreamStatusNotOpen) {
                NSLog(@"com.iossfp.springboard: socket closed after %ld/%ld bytes (status %ld)",
                      (long)totalWritten, (long)length, (long)status);
                return -1;
            }
            usleep(2000);
            continue;
        }

        CFStreamError error = CFWriteStreamGetError(client);
        NSLog(@"com.iossfp.springboard: socket write failed after %ld/%ld bytes (domain: %ld, error: %d)",
              (long)totalWritten, (long)length, (long)error.domain, (int)error.error);
        return -1;
    }

    return 0;
}

int notifyClientData(const UInt8 *data, CFIndex length, CFWriteStreamRef client)
{
    if (client == NULL || data == NULL || length < 0 || !socketWriteStates) return -1;
    ZXSocketClientState *state;
    @synchronized (socketWriteStates) {
        state = [socketWriteStates objectForKey:@((long)client)];
    }
    if (!state) return -1;
    int result;
    @synchronized (state) {
        if (state.closed || state.writeStream != client) return -1;
        result = zxWriteClientData(data, length, client);
        if (result != 0) {
            state.closed = YES;
            shutdown(state.nativeSocketHandle, SHUT_RDWR);
        }
    }
    if (result != 0) zxSocketDisconnectClient(client);
    return result;
}

int notifyClient(UInt8* msg, CFWriteStreamRef client)
{
    if (msg == NULL) {
        return -1;
    }
    return notifyClientData(msg, (CFIndex)strlen((char *)msg), client);
}

static BOOL zxRemoteSocketAllowed(void)
{
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/IOS-SFP/config/tweak/config.plist"];
    return [cfg isKindOfClass:[NSDictionary class]] && [cfg[@"allow_remote_socket"] boolValue];
}

static void TCPServerAcceptCallBack(CFSocketRef socket, CFSocketCallBackType type, CFDataRef address, const void *data, void *info)
{
    if (kCFSocketAcceptCallBack == type) {
        
        CFSocketNativeHandle nativeSocketHandle = *(CFSocketNativeHandle *)data;
        if (zxOpenSocketClients >= zxMaxSocketClients) {
            __sync_add_and_fetch(&zxRejectedSocketClients, 1);
            close(nativeSocketHandle);
            return;
        }
        int noSigPipe = 1;
        setsockopt(nativeSocketHandle, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, sizeof(noSigPipe));
        setsockopt(nativeSocketHandle, IPPROTO_TCP, TCP_NODELAY, &noSigPipe, sizeof(noSigPipe));
        struct timeval sendTimeout = {2, 0};
        setsockopt(nativeSocketHandle, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, sizeof(sendTimeout));
        
        uint8_t name[SOCK_MAXADDRLEN];
        socklen_t namelen = sizeof(name);
        
        if (getpeername(nativeSocketHandle, (struct sockaddr *)name, &namelen) != 0) {
            
            NSLog(@"### com.iossfp.springboard: getpeername failed");
            close(nativeSocketHandle);
            return;
        }
        
        struct sockaddr_in *addr_in = (struct sockaddr_in *)name;
        BOOL isLoopback = ((ntohl(addr_in->sin_addr.s_addr) >> 24) == 127);
        if (!isLoopback && !zxRemoteSocketAllowed()) {
            NSLog(@"### com.iossfp.springboard: rejected non-local socket client %s (enable allow_remote_socket to permit)", inet_ntoa(addr_in->sin_addr));
            close(nativeSocketHandle);
            return;
        }
        NSLog(@"### com.iossfp.springboard: connection from %s:%d", inet_ntoa(addr_in->sin_addr), addr_in->sin_port);
        
        CFReadStreamRef clientReadStream = NULL;
        CFWriteStreamRef clientWriteStream = NULL;
        CFStreamCreatePairWithSocket(kCFAllocatorDefault, nativeSocketHandle, &clientReadStream, &clientWriteStream);
        if (!clientReadStream || !clientWriteStream) {
            if (clientReadStream) CFRelease(clientReadStream);
            if (clientWriteStream) CFRelease(clientWriteStream);
            close(nativeSocketHandle);
            return;
        }

        // Close the socket after queued replies finish, independently of both streams.
        CFReadStreamSetProperty(clientReadStream, kCFStreamPropertyShouldCloseNativeSocket, kCFBooleanFalse);
        CFWriteStreamSetProperty(clientWriteStream, kCFStreamPropertyShouldCloseNativeSocket, kCFBooleanFalse);
        if (!CFReadStreamOpen(clientReadStream) || !CFWriteStreamOpen(clientWriteStream)) {
            CFReadStreamClose(clientReadStream);
            CFWriteStreamClose(clientWriteStream);
            CFRelease(clientReadStream);
            CFRelease(clientWriteStream);
            close(nativeSocketHandle);
            return;
        }

        CFStreamClientContext context = {0, NULL, NULL, NULL, NULL};
        CFOptionFlags streamEvents = kCFStreamEventHasBytesAvailable |
                                     kCFStreamEventEndEncountered |
                                     kCFStreamEventErrorOccurred;
        if (!CFReadStreamSetClient(clientReadStream, streamEvents, readStream, &context)) {
            NSLog(@"### com.iossfp.springboard: error 1");
            CFReadStreamClose(clientReadStream);
            CFWriteStreamClose(clientWriteStream);
            CFRelease(clientReadStream);
            CFRelease(clientWriteStream);
            close(nativeSocketHandle);
            return;
        }

        CFReadStreamScheduleWithRunLoop(clientReadStream, CFRunLoopGetCurrent(), kCFRunLoopCommonModes);

        [socketClients setObject:@((long)clientWriteStream) forKey:@((long)clientReadStream)];
        [socketClientHandles setObject:@(nativeSocketHandle) forKey:@((long)clientReadStream)];

        if ((ntohl(addr_in->sin_addr.s_addr) >> 24) == 127) {
            @synchronized (socketLoopbackClients) {
                [socketLoopbackClients addObject:@((long)clientWriteStream)];
            }
        }
        [socketClientBuffers setObject:[NSMutableData data] forKey:@((long)clientReadStream)];
        ZXSocketClientState *state = [ZXSocketClientState new];
        state.readStream = clientReadStream;
        state.writeStream = clientWriteStream;
        state.nativeSocketHandle = nativeSocketHandle;
        state.runLoop = CFRunLoopGetCurrent();
        [socketClientStates setObject:state forKey:@((long)clientReadStream)];
        @synchronized (socketWriteStates) {
            [socketWriteStates setObject:state forKey:@((long)clientWriteStream)];
        }
        __sync_add_and_fetch(&zxOpenSocketClients, 1);

        dispatch_queue_t clientQueue =
            dispatch_queue_create("com.iossfp.springboard.socket-client", DISPATCH_QUEUE_SERIAL);
        [socketClientQueues setObject:clientQueue forKey:@((long)clientReadStream)];
		
    }
    
}

void zxSocketDisconnectClient(CFWriteStreamRef client)
{
    if (!client || !socketWriteStates) return;
    ZXSocketClientState *state;
    @synchronized (socketWriteStates) {
        state = [socketWriteStates objectForKey:@((long)client)];
    }
    if (!state) return;
    CFReadStreamRef read = state.readStream;
    CFRunLoopPerformBlock(state.runLoop, kCFRunLoopCommonModes, ^{
        if ([socketClientStates objectForKey:@((long)read)] == state)
            zxCloseSocketClient(read, YES);
    });
    CFRunLoopWakeUp(state.runLoop);
}

BOOL zxSocketClientIsLoopback(CFWriteStreamRef client)
{
    if (!client || !socketLoopbackClients) return NO;
    @synchronized (socketLoopbackClients) {
        return [socketLoopbackClients containsObject:@((long)client)];
    }
}
