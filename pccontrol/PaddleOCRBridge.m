#import "PaddleOCRBridge.h"
#import <UIKit/UIKit.h>
#import <roothide.h>
#import "Common.h"
#import <arpa/inet.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <poll.h>
#import <signal.h>
#import <spawn.h>
#import <sys/mman.h>
#import <sys/select.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/wait.h>
#import <time.h>
#import <unistd.h>

static const int ZXShmInheritedFD = 3;
static const size_t ZXShmSlotCount = 2;
static const size_t ZXShmSlotBytes = 16ULL * 1024ULL * 1024ULL;
static const size_t ZXShmTotalBytes = ZXShmSlotCount * ZXShmSlotBytes;

static double ZXOCRMonotonicSeconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return now.tv_sec + now.tv_nsec / 1000000000.0;
}

static NSString *ZXOCRInstalledPath(NSString *suffix) {
    return [jbroot(suffix) copy];
}

typedef NS_ENUM(NSInteger, ZXOCRTransferStatus) {
    ZXOCRTransferOK, ZXOCRTransferTimeout, ZXOCRTransferClosed, ZXOCRTransferIOError
};

static void ZXOCRLogTransferIO(int fd, BOOL writing, int pollResult, int pollErrno,
                               int selectResult, int selectErrno, ssize_t sendResult, int sendErrno) {
    NSString *detail = [NSString stringWithFormat:
        @"IOS-SFP OCR: transfer fd=%d writing=%d poll=%d poll_errno=%d select=%d select_errno=%d send=%zd send_errno=%d (-2=not-called)",
        fd, writing, pollResult, pollErrno, selectResult, selectErrno, sendResult, sendErrno];
    NSLog(@"%@", detail);
    zxAppendRuntimeLog(detail);
}

static ZXOCRTransferStatus ZXOCRTransfer(int fd, void *buffer, size_t length, BOOL writing,
                                           CFAbsoluteTime deadline, int *failureErrno) {
    uint8_t *cursor = buffer;
    BOOL directTransfer = NO;
    while (length) {
        NSTimeInterval remaining = deadline - CFAbsoluteTimeGetCurrent();
        if (remaining <= 0) return ZXOCRTransferTimeout;
        int pollResult = -2, pollErrno = 0;
        int selectResult = -2, selectErrno = 0;
        if (!directTransfer) {
            struct pollfd ready = {fd, writing ? POLLOUT : POLLIN, 0};
            int interval = (int)MIN(remaining * 1000, 1000);
            pollResult = poll(&ready, 1, interval);
            pollErrno = pollResult < 0 ? errno : 0;
            int result = pollResult;
            if (pollResult < 0 && pollErrno == EPERM) {
                if (fd < FD_SETSIZE) {
                    fd_set descriptors; FD_ZERO(&descriptors); FD_SET(fd, &descriptors);
                    struct timeval wait = {interval / 1000, (interval % 1000) * 1000};
                    selectResult = select(fd + 1, writing ? NULL : &descriptors,
                                          writing ? &descriptors : NULL, NULL, &wait);
                    selectErrno = selectResult < 0 ? errno : 0;
                    result = selectResult;
                    if (result > 0) ready.revents = writing ? POLLOUT : POLLIN;
                } else {
                    directTransfer = YES;
                    result = 1;
                    NSString *detail = [NSString stringWithFormat:@"IOS-SFP OCR: poll EPERM fd=%d exceeds FD_SETSIZE=%d; using nonblocking transfer", fd, FD_SETSIZE];
                    NSLog(@"%@", detail);
                    zxAppendRuntimeLog(detail);
                }
            }
            if (result < 0 && (selectResult == -2 ? pollErrno : selectErrno) == EINTR) continue;
            if (result < 0) {
                *failureErrno = selectResult == -2 ? pollErrno : selectErrno;
                ZXOCRLogTransferIO(fd, writing, pollResult, pollErrno, selectResult, selectErrno, -2, 0);
                return ZXOCRTransferIOError;
            }
            if (!result) continue;
            if (ready.revents & (POLLNVAL | POLLERR)) {
                *failureErrno = (ready.revents & POLLNVAL) ? EBADF : EIO;
                ZXOCRLogTransferIO(fd, writing, pollResult, pollErrno, selectResult, selectErrno, -2, 0);
                return ZXOCRTransferIOError;
            }
        }
        ssize_t count = writing ? send(fd, cursor, length, MSG_DONTWAIT) : recv(fd, cursor, length, MSG_DONTWAIT);
        int transferErrno = count < 0 ? errno : 0;
        if (count < 0 && transferErrno == EINTR) continue;
        if (count < 0 && (transferErrno == EAGAIN || transferErrno == EWOULDBLOCK)) {
            if (directTransfer) {
                useconds_t pause = (useconds_t)MIN(MAX(deadline - CFAbsoluteTimeGetCurrent(), 0.0) * 1000000.0, 10000.0);
                if (pause) usleep(pause);
            }
            continue;
        }
        if (count < 0) {
            *failureErrno = transferErrno;
            ZXOCRLogTransferIO(fd, writing, pollResult, pollErrno, selectResult, selectErrno,
                               writing ? count : -2, writing ? transferErrno : 0);
            return ZXOCRTransferIOError;
        }
        if (!count) return ZXOCRTransferClosed;
        cursor += count;
        length -= (size_t)count;
    }
    return ZXOCRTransferOK;
}

@implementation ZXPaddleOCRBridge {
    NSLock *_lock;
    int _socket;
    pid_t _pid;
    int _shmFd;
    uint8_t *_shmBase;
    size_t _shmSize;
    uint32_t _shmSlot;
}
+ (instancetype)sharedBridge {
    static ZXPaddleOCRBridge *bridge;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ bridge = [self new]; });
    return bridge;
}
- (instancetype)init {
    if ((self = [super init])) {
        _lock = [NSLock new];
        _socket = -1;
        _pid = -1;
        _shmFd = -1;
        _shmBase = NULL;
        _shmSize = 0;
        _shmSlot = 0;
    }
    return self;
}
- (void)releaseSharedFrameBuffer {
    if (_shmBase && _shmSize > 0) {
        munmap(_shmBase, _shmSize);
        _shmBase = NULL;
        _shmSize = 0;
    }
    if (_shmFd >= 0) {
        close(_shmFd);
        _shmFd = -1;
    }
}
- (BOOL)ensureSharedFrameBuffer {
    if (_shmFd >= 0 && _shmBase && _shmSize >= ZXShmTotalBytes) return YES;
    [self releaseSharedFrameBuffer];
    char tmpl[] = "/tmp/iossfp-match-shm-XXXXXX";
    int fd = mkstemp(tmpl);
    if (fd < 0) return NO;
    unlink(tmpl);
    if (fd < 4) {
        int moved = fcntl(fd, F_DUPFD_CLOEXEC, 4);
        close(fd);
        if (moved < 0) return NO;
        fd = moved;
    } else {
        fcntl(fd, F_SETFD, FD_CLOEXEC);
    }
    if (ftruncate(fd, (off_t)ZXShmTotalBytes) != 0) {
        close(fd);
        return NO;
    }
    void *mapped = mmap(NULL, ZXShmTotalBytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (mapped == MAP_FAILED) {
        close(fd);
        return NO;
    }
    _shmFd = fd;
    _shmBase = (uint8_t *)mapped;
    _shmSize = ZXShmTotalBytes;
    _shmSlot = 0;
    return YES;
}
- (void)resetWorker {
    if (_socket >= 0) { close(_socket); _socket = -1; }
    if (_pid > 0) {
        int status = 0;
        pid_t child = waitpid(_pid, &status, WNOHANG);
        if (child == 0) {
            kill(_pid, SIGKILL);
            while ((child = waitpid(_pid, &status, 0)) < 0 && errno == EINTR) {}
        }
        _pid = -1;
    }
    [self releaseSharedFrameBuffer];
}
- (void)dealloc { [self resetWorker]; }
- (NSString *)failure:(NSString *)code stage:(NSString *)stage status:(ZXOCRTransferStatus)state
             systemError:(int)systemError {
    int workerPID = _pid;
    int childStatus = 0;
    pid_t child = workerPID > 0 ? waitpid(workerPID, &childStatus, WNOHANG) : -1;
    NSString *exitDetail = child == workerPID ?
        (WIFEXITED(childStatus) ? [NSString stringWithFormat:@"exit=%d", WEXITSTATUS(childStatus)] :
         (WIFSIGNALED(childStatus) ? [NSString stringWithFormat:@"signal=%d", WTERMSIG(childStatus)] : @"exited")) :
        (child < 0 && errno == ECHILD ? @"already-reaped" : @"running");
    if (child == workerPID) _pid = -1;
    NSString *reason = state == ZXOCRTransferTimeout ? @"TIMEOUT" :
                       (state == ZXOCRTransferClosed ? @"CLOSED" : @"IO");
    NSString *detail = [NSString stringWithFormat:@"OCR_%@_%@: %@ pid=%d %@ errno=%d",
                        code, reason, stage, workerPID, exitDetail, systemError];
    NSLog(@"[IOS-SFP OCR] %@", detail);
    zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP OCR: %@", detail]);
    [self resetWorker];
    return detail;
}
- (BOOL)startWorker:(NSString *)worker resources:(NSString *)resources error:(NSString **)error {
    if (_socket >= 0 && _pid > 0) return YES;
    if (_socket >= 0 || _pid > 0) [self resetWorker];
    int pair[2] = {-1, -1};
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair) != 0) {
        if (error) *error = [NSString stringWithFormat:@"OCR_SOCKETPAIR_IO: errno=%d", errno];
        return NO;
    }
    for (int i = 0; i < 2; ++i) {
        if (pair[i] >= 4) continue;
        int moved = fcntl(pair[i], F_DUPFD_CLOEXEC, 4);
        if (moved < 0) {
            int code = errno;
            close(pair[0]); close(pair[1]);
            if (error) *error = [NSString stringWithFormat:@"OCR_DUPFD_IO: errno=%d", code];
            return NO;
        }
        close(pair[i]); pair[i] = moved;
    }
    int noSignal = 1;
    setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &noSignal, sizeof(noSignal));
    int sockBuf = 512 * 1024;
    setsockopt(pair[0], SOL_SOCKET, SO_SNDBUF, &sockBuf, sizeof(sockBuf));
    setsockopt(pair[0], SOL_SOCKET, SO_RCVBUF, &sockBuf, sizeof(sockBuf));
    setsockopt(pair[1], SOL_SOCKET, SO_SNDBUF, &sockBuf, sizeof(sockBuf));
    setsockopt(pair[1], SOL_SOCKET, SO_RCVBUF, &sockBuf, sizeof(sockBuf));
    fcntl(pair[0], F_SETFD, FD_CLOEXEC);
    fcntl(pair[1], F_SETFD, FD_CLOEXEC);
    BOOL hasShm = [self ensureSharedFrameBuffer];
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, pair[1], STDIN_FILENO);
    posix_spawn_file_actions_adddup2(&actions, pair[1], STDOUT_FILENO);
    if (hasShm && _shmFd >= 0) {
        posix_spawn_file_actions_adddup2(&actions, _shmFd, ZXShmInheritedFD);
        posix_spawn_file_actions_addclose(&actions, _shmFd);
    }
    posix_spawn_file_actions_addclose(&actions, pair[0]);
    posix_spawn_file_actions_addclose(&actions, pair[1]);
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
    char *argv[] = {(char *)worker.fileSystemRepresentation, "--resources", (char *)resources.fileSystemRepresentation, NULL};
    char *env[] = {"PATH=/usr/bin:/bin", "LANG=en_US.UTF-8", NULL};
    pid_t pid = -1;
    int launched = posix_spawn(&pid, worker.fileSystemRepresentation, &actions, &attributes, argv, env);
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    close(pair[1]);
    if (launched) {
        close(pair[0]);
        [self releaseSharedFrameBuffer];
        if (error) *error = [NSString stringWithFormat:@"OCR_SPAWN_IO: errno=%d", launched];
        return NO;
    }
    _socket = pair[0]; _pid = pid;
    NSLog(@"[IOS-SFP worker] started pid=%d shm=%d", _pid, hasShm ? 1 : 0);
    zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP worker: started pid=%d shm=%d", _pid, hasShm ? 1 : 0]);
    return YES;
}
- (void)warmWorkerAsync {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        if (![_lock tryLock]) return;
        @try {
            if (_socket >= 0 && _pid > 0) return;
            NSString *worker = ZXOCRInstalledPath(@"/usr/libexec/iossfp/iossfp-ocr-worker");
            NSString *resources = ZXOCRInstalledPath(@"/usr/share/iossfp/paddleocr");
            if (!zxPathLooksExecutable(worker.fileSystemRepresentation)) return;
            NSString *ignored = nil;
            [self startWorker:worker resources:resources error:&ignored];
        } @finally {
            [_lock unlock];
        }
    });
}
- (NSDictionary *)recognizePNG:(NSData *)png region:(NSArray<NSNumber *> *)region error:(NSString **)error {
    return [self recognizePNG:png region:region minConfidence:0.3 error:error];
}
- (NSDictionary *)recognizePNG:(NSData *)png region:(NSArray<NSNumber *> *)region minConfidence:(double)minConfidence error:(NSString **)error {
    if (!isfinite(minConfidence) || minConfidence < 0.0 || minConfidence > 1.0) {
        if (error) *error = @"OCR_CONFIDENCE_INVALID: min_confidence must be 0..1";
        return nil;
    }
    if (![_lock tryLock]) { if (error) *error = @"OCR_BUSY: worker request in progress"; return nil; }
    @try {
        NSString *worker = ZXOCRInstalledPath(@"/usr/libexec/iossfp/iossfp-ocr-worker");
        NSString *resources = ZXOCRInstalledPath(@"/usr/share/iossfp/paddleocr");
        if (!zxPathLooksExecutable(worker.fileSystemRepresentation)) {
            if (error) *error = @"OCR_WORKER_MISSING: executable not installed";
            return nil;
        }
        UIImage *image = [UIImage imageWithData:png];
        if (!image.CGImage || region.count != 4) {
            if (error) *error = @"OCR_IMAGE_INVALID: screenshot or region";
            return nil;
        }
        CGFloat width = CGImageGetWidth(image.CGImage), height = CGImageGetHeight(image.CGImage);
        if (!width || !height) { if (error) *error = @"OCR_IMAGE_INVALID: image size"; return nil; }
        CGFloat x = region[0].doubleValue, y = region[1].doubleValue;
        CGFloat w = region[2].doubleValue, h = region[3].doubleValue;
        if (w <= 0 || h <= 0) { x = y = 0; w = width; h = height; }
        if (x < 0 || y < 0 || x + w > width || y + h > height) {
            if (error) *error = @"OCR_ROI_INVALID: outside screenshot";
            return nil;
        }
        NSDictionary *payload = @{ @"image": [png base64EncodedStringWithOptions:0], @"orientation": @1,
                                   @"min_confidence": @(minConfidence),
                                   @"roi": @[@(x / width), @(y / height), @(w / width), @(h / height)] };
        NSData *request = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        if (!request || request.length > 32 * 1024 * 1024) {
            if (error) *error = @"OCR_REQUEST_INVALID: payload exceeds 32 MiB";
            return nil;
        }
        if (![self startWorker:worker resources:resources error:error]) return nil;
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 30;
        uint32_t length = htonl((uint32_t)request.length), responseLength = 0;
        int systemError = 0;
        ZXOCRTransferStatus state = ZXOCRTransfer(_socket, &length, 4, YES, deadline, &systemError);
        if (state != ZXOCRTransferOK) {
            if (error) *error = [self failure:@"SEND_HEADER" stage:@"request length" status:state systemError:systemError];
            return nil;
        }
        state = ZXOCRTransfer(_socket, (void *)request.bytes, request.length, YES, deadline, &systemError);
        if (state != ZXOCRTransferOK) {
            if (error) *error = [self failure:@"SEND_BODY" stage:@"request JSON" status:state systemError:systemError];
            return nil;
        }
        state = ZXOCRTransfer(_socket, &responseLength, 4, NO, deadline, &systemError);
        if (state != ZXOCRTransferOK) {
            if (error) *error = [self failure:@"RECV_HEADER" stage:@"response length" status:state systemError:systemError];
            return nil;
        }
        responseLength = ntohl(responseLength);
        if (!responseLength || responseLength > 1024 * 1024) {
            if (error) *error = [self failure:@"HEADER_INVALID" stage:@"response length outside 1..1048576"
                                              status:ZXOCRTransferIOError systemError:0];
            return nil;
        }
        NSMutableData *response = [NSMutableData dataWithLength:responseLength];
        state = ZXOCRTransfer(_socket, response.mutableBytes, responseLength, NO, deadline, &systemError);
        if (state != ZXOCRTransferOK) {
            if (error) *error = [self failure:@"RECV_BODY" stage:@"response JSON" status:state systemError:systemError];
            return nil;
        }
        NSDictionary *result = [NSJSONSerialization JSONObjectWithData:response options:0 error:nil];
        if (![result isKindOfClass:NSDictionary.class] || ![result[@"texts"] isKindOfClass:NSArray.class]) {
            NSString *reason = [result[@"error"] isKindOfClass:NSString.class] ? result[@"error"] : @"invalid JSON or missing texts";
            if (error) *error = [NSString stringWithFormat:@"OCR_RESPONSE_INVALID: %@", reason];
            NSLog(@"[IOS-SFP OCR] OCR_RESPONSE_INVALID: %@", reason);
            zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP OCR: OCR_RESPONSE_INVALID: %@", reason]);
            if (![result isKindOfClass:NSDictionary.class]) [self resetWorker];
            return nil;
        }
        NSMutableArray *texts = [NSMutableArray array];
        for (NSDictionary *item in result[@"texts"]) {
            NSArray *box = item[@"box"];
            if (![box isKindOfClass:NSArray.class] || box.count != 4 || ![item[@"text"] isKindOfClass:NSString.class]) continue;
            [texts addObject:@{ @"text": item[@"text"], @"x": @((NSInteger)round([box[0] doubleValue] * width)),
                                @"y": @((NSInteger)round([box[1] doubleValue] * height)),
                                @"width": @((NSInteger)round([box[2] doubleValue] * width)),
                                @"height": @((NSInteger)round([box[3] doubleValue] * height)),
                                @"confidence": item[@"confidence"] ?: @0 }];
        }
        return @{ @"texts": texts, @"engine": @"paddleocr", @"provider": result[@"provider"] ?: @"CPUExecutionProvider",
                  @"worker_pid": @(_pid) };
    } @finally {
        [_lock unlock];
    }
}

- (NSDictionary *)receiveMatchResponseWithDeadline:(CFAbsoluteTime)deadline error:(NSString **)error {
    uint32_t responseLength = 0;
    int systemError = 0;
    ZXOCRTransferStatus state = ZXOCRTransfer(_socket, &responseLength, 4, NO, deadline, &systemError);
    if (state != ZXOCRTransferOK) {
        if (error) *error = [self failure:@"RECV_HEADER" stage:@"match response length" status:state systemError:systemError];
        return nil;
    }
    responseLength = ntohl(responseLength);
    if (!responseLength || responseLength > 1024 * 1024) {
        if (error) *error = [self failure:@"HEADER_INVALID" stage:@"match response length outside 1..1048576"
                                          status:ZXOCRTransferIOError systemError:0];
        return nil;
    }
    NSMutableData *response = [NSMutableData dataWithLength:responseLength];
    state = ZXOCRTransfer(_socket, response.mutableBytes, responseLength, NO, deadline, &systemError);
    if (state != ZXOCRTransferOK) {
        if (error) *error = [self failure:@"RECV_BODY" stage:@"match response JSON" status:state systemError:systemError];
        return nil;
    }
    NSDictionary *result = [NSJSONSerialization JSONObjectWithData:response options:0 error:nil];
    if (![result isKindOfClass:NSDictionary.class]) {
        if (error) *error = @"MATCH_RESPONSE_INVALID: invalid JSON";
        [self resetWorker];
        return nil;
    }
    if ([result[@"error"] isKindOfClass:NSString.class]) {
        if (error) *error = result[@"error"];
        return nil;
    }
    return result;
}

- (NSDictionary *)matchTemplatesRequest:(NSDictionary *)request
                            captureSlot:(BOOL)needCapture
                           fillFrameBuf:(BOOL (^)(uint8_t *buffer, size_t capacity,
                                                  uint32_t *outWidth, uint32_t *outHeight,
                                                  ZXMatchPixelFormat *outFormat,
                                                  NSString **fillError))fillBlock
                                  error:(NSString **)error {
    return [self sendWorkerFrameRequest:request captureSlot:needCapture fillFrameBuf:fillBlock timeout:20.0 error:error];
}

- (NSDictionary *)sendWorkerFrameRequest:(NSDictionary *)request
                             captureSlot:(BOOL)needCapture
                            fillFrameBuf:(BOOL (^)(uint8_t *buffer, size_t capacity,
                                                   uint32_t *outWidth, uint32_t *outHeight,
                                                   ZXMatchPixelFormat *outFormat,
                                                   NSString **fillError))fillBlock
                                 timeout:(double)timeout
                                   error:(NSString **)error {
    if (![request isKindOfClass:NSDictionary.class]) {
        if (error) *error = @"MATCH_REQUEST_INVALID: request must be dictionary";
        return nil;
    }
    [_lock lock];
    @try {
        double t0 = ZXOCRMonotonicSeconds();
        NSString *worker = ZXOCRInstalledPath(@"/usr/libexec/iossfp/iossfp-ocr-worker");
        NSString *resources = ZXOCRInstalledPath(@"/usr/share/iossfp/paddleocr");
        if (!zxPathLooksExecutable(worker.fileSystemRepresentation)) {
            if (error) *error = @"MATCH_WORKER_MISSING: iossfp-ocr-worker not installed";
            return nil;
        }
        NSData *meta = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
        if (!meta || meta.length == 0 || meta.length > 2 * 1024 * 1024) {
            if (error) *error = @"MATCH_REQUEST_INVALID: metadata serialization failed";
            return nil;
        }
        if (![self startWorker:worker resources:resources error:error]) return nil;
        double tSpawn = ZXOCRMonotonicSeconds();

        uint32_t imgW = 0, imgH = 0, slotIdx = 0;
        ZXMatchPixelFormat pixFmt = ZXMatchPixelFormatRGBA;
        uint8_t *fallbackBuf = NULL;
        BOOL useShm = (_shmBase != NULL && _shmSize >= ZXShmTotalBytes);

        if (needCapture) {
            if (!fillBlock) {
                if (error) *error = @"MATCH_REQUEST_INVALID: capture callback missing";
                return nil;
            }
            NSString *fillErr = nil;
            uint8_t *targetBuf = NULL;
            size_t targetCap = ZXShmSlotBytes;
            if (useShm) {
                slotIdx = _shmSlot;
                _shmSlot = (_shmSlot + 1) % (uint32_t)ZXShmSlotCount;
                targetBuf = _shmBase + (size_t)slotIdx * ZXShmSlotBytes;
            } else {
                fallbackBuf = (uint8_t *)malloc(targetCap);
                if (!fallbackBuf) {
                    if (error) *error = @"MATCH_CAPTURE_OOM: fallback buffer allocation failed";
                    return nil;
                }
                targetBuf = fallbackBuf;
            }
            BOOL filled = fillBlock(targetBuf, targetCap, &imgW, &imgH, &pixFmt, &fillErr);
            if (!filled || imgW == 0 || imgH == 0) {
                free(fallbackBuf);
                if (error) *error = fillErr ?: @"screen capture failed";
                return nil;
            }
        }
        double tCap = ZXOCRMonotonicSeconds();

        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + (timeout > 0 ? timeout : 20.0);
        int systemError = 0;
        ZXOCRTransferStatus state = ZXOCRTransferOK;

        if (useShm || !needCapture) {
            uint64_t totalLength = 24ULL + (uint64_t)meta.length;
            uint32_t netTotal = htonl((uint32_t)totalLength);
            uint8_t header[24];
            memcpy(header, "ZXTS", 4);
            uint32_t netMeta = htonl((uint32_t)meta.length);
            uint32_t netW = htonl(imgW);
            uint32_t netH = htonl(imgH);
            uint32_t netSlot = htonl(slotIdx);
            uint32_t netFmt = htonl((uint32_t)pixFmt);
            memcpy(header + 4, &netMeta, 4);
            memcpy(header + 8, &netW, 4);
            memcpy(header + 12, &netH, 4);
            memcpy(header + 16, &netSlot, 4);
            memcpy(header + 20, &netFmt, 4);

            state = ZXOCRTransfer(_socket, &netTotal, 4, YES, deadline, &systemError);
            if (state != ZXOCRTransferOK) {
                if (error) *error = [self failure:@"SEND_HEADER" stage:@"ZXTS total length" status:state systemError:systemError];
                return nil;
            }
            state = ZXOCRTransfer(_socket, header, 24, YES, deadline, &systemError);
            if (state != ZXOCRTransferOK) {
                if (error) *error = [self failure:@"SEND_BODY" stage:@"ZXTS header" status:state systemError:systemError];
                return nil;
            }
            state = ZXOCRTransfer(_socket, (void *)meta.bytes, meta.length, YES, deadline, &systemError);
            if (state != ZXOCRTransferOK) {
                if (error) *error = [self failure:@"SEND_BODY" stage:@"ZXTS metadata" status:state systemError:systemError];
                return nil;
            }
        } else {
            size_t pixelBytes = (size_t)imgW * (size_t)imgH * 4ULL;
            uint64_t totalLength = 16ULL + (uint64_t)meta.length + (uint64_t)pixelBytes;
            if (totalLength > 32ULL * 1024ULL * 1024ULL) {
                free(fallbackBuf);
                if (error) *error = @"MATCH_REQUEST_INVALID: frame exceeds 32 MiB";
                return nil;
            }
            uint32_t netTotal = htonl((uint32_t)totalLength);
            uint8_t header[16];
            memcpy(header, "ZXTM", 4);
            uint32_t netMeta = htonl((uint32_t)meta.length);
            uint32_t netW = htonl(imgW);
            uint32_t netH = htonl(imgH);
            memcpy(header + 4, &netMeta, 4);
            memcpy(header + 8, &netW, 4);
            memcpy(header + 12, &netH, 4);

            state = ZXOCRTransfer(_socket, &netTotal, 4, YES, deadline, &systemError);
            if (state == ZXOCRTransferOK) state = ZXOCRTransfer(_socket, header, 16, YES, deadline, &systemError);
            if (state == ZXOCRTransferOK) state = ZXOCRTransfer(_socket, (void *)meta.bytes, meta.length, YES, deadline, &systemError);
            if (state == ZXOCRTransferOK) state = ZXOCRTransfer(_socket, fallbackBuf, pixelBytes, YES, deadline, &systemError);
            free(fallbackBuf);
            if (state != ZXOCRTransferOK) {
                if (error) *error = [self failure:@"SEND_BODY" stage:@"ZXTM fallback payload" status:state systemError:systemError];
                return nil;
            }
        }
        double tSend = ZXOCRMonotonicSeconds();
        NSDictionary *result = [self receiveMatchResponseWithDeadline:deadline error:error];
        double tDone = ZXOCRMonotonicSeconds();
        if (tDone - t0 > 1.0) {
            zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP match slow total=%.3fs spawn=%.3fs cap=%.3fs send=%.3fs worker=%.3fs shm=%d fmt=%u",
                                tDone - t0, tSpawn - t0, tCap - tSpawn, tSend - tCap, tDone - tSend, useShm ? 1 : 0, (unsigned)pixFmt]);
        }
        if (result) {
            NSMutableDictionary *enriched = [result mutableCopy];
            enriched[@"captureMs"] = @(needCapture ? (tCap - tSpawn) * 1000.0 : 0.0);
            enriched[@"workerMs"] = @((tDone - tSend) * 1000.0);
            return enriched;
        }
        return result;
    } @finally {
        [_lock unlock];
    }
}

- (NSDictionary *)sendWorkerJSON:(NSDictionary *)payload
                         timeout:(double)timeout
                           error:(NSString **)error {
    if (![payload isKindOfClass:NSDictionary.class]) {
        if (error) *error = @"WORKER_REQUEST_INVALID: payload must be dictionary";
        return nil;
    }
    [_lock lock];
    @try {
        NSString *worker = ZXOCRInstalledPath(@"/usr/libexec/iossfp/iossfp-ocr-worker");
        NSString *resources = ZXOCRInstalledPath(@"/usr/share/iossfp/paddleocr");
        if (!zxPathLooksExecutable(worker.fileSystemRepresentation)) {
            if (error) *error = @"OCR_WORKER_MISSING: executable not installed";
            return nil;
        }
        NSData *request = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
        if (!request || request.length == 0 || request.length > 4 * 1024 * 1024) {
            if (error) *error = @"WORKER_REQUEST_INVALID: JSON serialization failed";
            return nil;
        }
        if (![self startWorker:worker resources:resources error:error]) return nil;
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + (timeout > 0 ? timeout : 10.0);
        uint32_t netLen = htonl((uint32_t)request.length);
        int systemError = 0;
        ZXOCRTransferStatus state = ZXOCRTransfer(_socket, &netLen, 4, YES, deadline, &systemError);
        if (state != ZXOCRTransferOK) {
            if (error) *error = [self failure:@"SEND_HEADER" stage:@"worker JSON length" status:state systemError:systemError];
            return nil;
        }
        state = ZXOCRTransfer(_socket, (void *)request.bytes, request.length, YES, deadline, &systemError);
        if (state != ZXOCRTransferOK) {
            if (error) *error = [self failure:@"SEND_BODY" stage:@"worker JSON body" status:state systemError:systemError];
            return nil;
        }
        return [self receiveMatchResponseWithDeadline:deadline error:error];
    } @finally {
        [_lock unlock];
    }
}

- (NSDictionary *)matchTemplatesRequest:(NSDictionary *)request
                                   rgba:(const uint8_t *)rgba
                                  width:(uint32_t)width
                                 height:(uint32_t)height
                                  error:(NSString **)error {
    if (![request isKindOfClass:NSDictionary.class]) {
        if (error) *error = @"MATCH_REQUEST_INVALID: request must be dictionary";
        return nil;
    }
    [_lock lock];
    @try {
        NSString *worker = ZXOCRInstalledPath(@"/usr/libexec/iossfp/iossfp-ocr-worker");
        NSString *resources = ZXOCRInstalledPath(@"/usr/share/iossfp/paddleocr");
        if (!zxPathLooksExecutable(worker.fileSystemRepresentation)) {
            if (error) *error = @"MATCH_WORKER_MISSING: iossfp-ocr-worker not installed";
            return nil;
        }
        NSData *meta = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
        if (!meta || meta.length == 0 || meta.length > 2 * 1024 * 1024) {
            if (error) *error = @"MATCH_REQUEST_INVALID: metadata serialization failed";
            return nil;
        }
        size_t pixelBytes = (rgba && width > 0 && height > 0) ? ((size_t)width * (size_t)height * 4ULL) : 0;
        uint64_t totalLength = 16ULL + (uint64_t)meta.length + (uint64_t)pixelBytes;
        if (totalLength > 32ULL * 1024ULL * 1024ULL) {
            if (error) *error = @"MATCH_REQUEST_INVALID: frame exceeds 32 MiB";
            return nil;
        }
        if (![self startWorker:worker resources:resources error:error]) return nil;

        uint8_t header[16];
        memcpy(header, "ZXTM", 4);
        uint32_t netMeta = htonl((uint32_t)meta.length);
        uint32_t netW = htonl(pixelBytes > 0 ? width : 0);
        uint32_t netH = htonl(pixelBytes > 0 ? height : 0);
        memcpy(header + 4, &netMeta, 4);
        memcpy(header + 8, &netW, 4);
        memcpy(header + 12, &netH, 4);

        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + (timeout > 0 ? timeout : 20.0);
        uint32_t netTotal = htonl((uint32_t)totalLength);
        int systemError = 0;
        ZXOCRTransferStatus state = ZXOCRTransfer(_socket, &netTotal, 4, YES, deadline, &systemError);
        if (state != ZXOCRTransferOK) {
            if (error) *error = [self failure:@"SEND_HEADER" stage:@"match total length" status:state systemError:systemError];
            return nil;
        }
        state = ZXOCRTransfer(_socket, header, 16, YES, deadline, &systemError);
        if (state != ZXOCRTransferOK) {
            if (error) *error = [self failure:@"SEND_BODY" stage:@"ZXTM header" status:state systemError:systemError];
            return nil;
        }
        state = ZXOCRTransfer(_socket, (void *)meta.bytes, meta.length, YES, deadline, &systemError);
        if (state != ZXOCRTransferOK) {
            if (error) *error = [self failure:@"SEND_BODY" stage:@"ZXTM metadata" status:state systemError:systemError];
            return nil;
        }
        if (pixelBytes > 0) {
            state = ZXOCRTransfer(_socket, (void *)rgba, pixelBytes, YES, deadline, &systemError);
            if (state != ZXOCRTransferOK) {
                if (error) *error = [self failure:@"SEND_BODY" stage:@"ZXTM RGBA pixels" status:state systemError:systemError];
                return nil;
            }
        }
        return [self receiveMatchResponseWithDeadline:deadline error:error];
    } @finally {
        [_lock unlock];
    }
}
@end
