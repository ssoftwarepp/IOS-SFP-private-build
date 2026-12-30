#import "ColorAnalyzeCV.h"
#import "PaddleOCR.h"
#import "TemplateMatchCV.h"
#import "ZXSharedFrameStore.h"
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <poll.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <signal.h>
#include <stdlib.h>
#include <unistd.h>
#include <mach/mach.h>
#include <algorithm>
#include <atomic>
#include <thread>
#include <chrono>
#include <stdexcept>

static constexpr int kShmInheritedFD = 3;
static constexpr size_t kShmSlotCount = 2;
static constexpr size_t kShmSlotBytes = 16ULL * 1024ULL * 1024ULL;
static constexpr size_t kShmTotalBytes = kShmSlotCount * kShmSlotBytes;
static constexpr int kIdlePoolTrimMs = 3000;

static std::atomic<uint64_t> gMaxMemoryBytes{512ULL * 1024ULL * 1024ULL};
static std::atomic<int> gWorkerNice{10};
static std::atomic<int> gConfiguredOcrThreads{0};

static uint64_t defaultWorkerMemoryCapBytes(void) {
    unsigned long long physMem = [[NSProcessInfo processInfo] physicalMemory];
    // 2GB devices (e.g. iPhone 7) default to 320 MiB to reduce Jetsam pressure; larger devices keep 512 MiB.
    uint64_t defMb = (physMem > 0 && physMem <= 2600ULL * 1024ULL * 1024ULL) ? 320ULL : 512ULL;
    const char *envCap = getenv("IOSSFP_WORKER_MAX_MB");
    if (envCap && envCap[0] != '\0') {
        long parsed = strtol(envCap, nullptr, 10);
        if (parsed >= 128 && parsed <= 1024) defMb = (uint64_t)parsed;
    }
    return defMb * 1024ULL * 1024ULL;
}

static int applyWorkerPriority(int requestedNice) {
    int clamped = std::clamp(requestedNice, 0, 19);
    (void)setpriority(PRIO_PROCESS, 0, clamped);
    (void)pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    gWorkerNice.store(clamped);
    return clamped;
}

static int defaultWorkerNice(void) {
    int niceVal = 10;
    const char *envNice = getenv("IOSSFP_WORKER_NICE");
    if (envNice && envNice[0] != '\0') {
        long parsed = strtol(envNice, nullptr, 10);
        if (parsed >= 0 && parsed <= 19) niceVal = (int)parsed;
    }
    return niceVal;
}

static uint64_t currentFootprintBytes(void) {
    task_vm_info_data_t info{};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS) {
        return (uint64_t)info.phys_footprint;
    }
    return 0;
}

static double currentFootprintMB(void) {
    uint64_t fp = currentFootprintBytes();
    return fp > 0 ? ((double)fp / (1024.0 * 1024.0)) : -1.0;
}

static const uint8_t *mapInheritedShm(size_t *mappedSize) {
    struct stat st{};
    if (fstat(kShmInheritedFD, &st) != 0 || !S_ISREG(st.st_mode) || (size_t)st.st_size < kShmTotalBytes) {
        return nullptr;
    }
    void *addr = mmap(nullptr, (size_t)st.st_size, PROT_READ, MAP_SHARED, kShmInheritedFD, 0);
    if (addr == MAP_FAILED) return nullptr;
    *mappedSize = (size_t)st.st_size;
    return (const uint8_t *)addr;
}

// Wait for input on fd with periodic idle timeout callback (used to lazily release OCR pools on idle).
static bool waitHeaderWithIdleTrim(int fd, void (^onIdle)(void)) {
    bool trimmed = false;
    while (true) {
        pollfd f{fd, POLLIN, 0};
        int ready;
        do { ready = poll(&f, 1, trimmed ? -1 : kIdlePoolTrimMs); } while (ready < 0 && errno == EINTR);
        if (ready < 0 && errno == EPERM && fd < FD_SETSIZE) {
            do {
                fd_set descriptors; FD_ZERO(&descriptors); FD_SET(fd, &descriptors);
                struct timeval tv{kIdlePoolTrimMs / 1000, (kIdlePoolTrimMs % 1000) * 1000};
                ready = select(fd + 1, &descriptors, nullptr, nullptr, trimmed ? nullptr : &tv);
            } while (ready < 0 && errno == EINTR);
        }
        if (ready == 0) {
            if (!trimmed && onIdle) onIdle();
            trimmed = true;
            continue;
        }
        return ready > 0;
    }
}

static bool transfer(int fd, void *bytes, size_t length, bool writing) {
    auto *p = (uint8_t *)bytes;
    while (length) {
        pollfd f{fd, (short)(writing ? POLLOUT : POLLIN), 0};
        int ready;
        do { ready = poll(&f, 1, -1); } while (ready < 0 && errno == EINTR);
        if (ready < 0 && errno == EPERM && fd < FD_SETSIZE) {
            do {
                fd_set descriptors; FD_ZERO(&descriptors); FD_SET(fd, &descriptors);
                ready = select(fd + 1, writing ? nullptr : &descriptors,
                               writing ? &descriptors : nullptr, nullptr, nullptr);
            } while (ready < 0 && errno == EINTR);
        }
        if (ready <= 0) return false; // Idle shutdown releases both model sessions.
        ssize_t n = writing ? write(fd, p, length) : read(fd, p, length);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return false;
        p += n; length -= n;
    }
    return true;
}

static NSDictionary *dispatchFrameAction(NSDictionary *request,
                                         const uint8_t *pixels,
                                         uint32_t imgW,
                                         uint32_t imgH,
                                         BOOL isBGRA,
                                         NSString *resources,
                                         ZXSharedFrameStore *frameStore,
                                         ZXTemplateMatchCV * __strong *matcherRef,
                                         ZXColorAnalyzeCV * __strong *colorRef,
                                         PaddleOCR * __strong *engineRef) {
    NSString *action = [request[@"action"] isKindOfClass:NSString.class] ? request[@"action"] : @"match_templates";
    if ([action isEqualToString:@"color_analyze"]) {
        if (!*colorRef) *colorRef = [[ZXColorAnalyzeCV alloc] initWithFrameStore:frameStore];
        return [*colorRef analyzeRequest:request pixels:pixels width:imgW height:imgH isBGRA:isBGRA];
    }
    if ([action isEqualToString:@"paddle_ocr"]) {
        NSString *frameErr = nil;
        const ZXCachedFrame *frame = [frameStore resolveFrameForRequest:request
                                                                 pixels:pixels
                                                                  width:imgW
                                                                 height:imgH
                                                                 isBGRA:isBGRA
                                                            defaultLazy:YES
                                                                  error:&frameErr];
        if (!frame) return @{@"error": frameErr ?: @"screen bitmap unavailable"};
        if (!*engineRef) *engineRef = [[PaddleOCR alloc] initWithResourceDirectory:resources threads:gConfiguredOcrThreads.load()];
        return [*engineRef recognize:request frame:frame];
    }
    if (!*matcherRef) *matcherRef = [[ZXTemplateMatchCV alloc] initWithFrameStore:frameStore];
    return [*matcherRef matchRequest:request pixels:pixels width:imgW height:imgH isBGRA:isBGRA];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        if (argc != 3 || strcmp(argv[1], "--resources")) return 64;
        NSString *resources = @(argv[2]);
        gMaxMemoryBytes.store(defaultWorkerMemoryCapBytes());
        int startupNice = applyWorkerPriority(defaultWorkerNice());
        fprintf(stderr, "[iossfp-ocr-worker] startup pid=%d nice=%d maxMb=%llu\n",
                getpid(), startupNice, (unsigned long long)(gMaxMemoryBytes.load() / (1024ULL * 1024ULL)));
        // Bounds peak physical footprint even if an allocator/operator misbehaves.
        std::thread([] {
            while (true) {
                task_vm_info_data_t info{}; mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
                if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS &&
                    info.phys_footprint > gMaxMemoryBytes.load()) _exit(75);
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
            }
        }).detach();
        ZXSharedFrameStore *frameStore = [ZXSharedFrameStore new];
        PaddleOCR *engine = nil;
        ZXTemplateMatchCV *matcher = nil;
        ZXColorAnalyzeCV *colorAnalyzer = nil;
        size_t shmSize = 0;
        const uint8_t *shmBase = mapInheritedShm(&shmSize);
        while (true) {
            @autoreleasepool {
                if (!waitHeaderWithIdleTrim(STDIN_FILENO, ^{
                    if (engine) [engine trimMemory:NO clearOcrCache:NO];
                })) break;
                uint32_t length;
                if (!transfer(STDIN_FILENO, &length, sizeof(length), false)) break;
                length = ntohl(length);
                if (!length || length > 32 * 1024 * 1024) return 65;
                NSMutableData *data = [NSMutableData dataWithLength:length];
                if (!transfer(STDIN_FILENO, data.mutableBytes, length, false)) break;
                NSDictionary *response;
                try {
                    @try {
                        const uint8_t *bytes = (const uint8_t *)data.bytes;
                        if (length >= 24 && memcmp(bytes, "ZXTS", 4) == 0) {
                            uint32_t metaLen = 0, imgW = 0, imgH = 0, slotIdx = 0, pixFmt = 0;
                            memcpy(&metaLen, bytes + 4, 4); metaLen = ntohl(metaLen);
                            memcpy(&imgW, bytes + 8, 4); imgW = ntohl(imgW);
                            memcpy(&imgH, bytes + 12, 4); imgH = ntohl(imgH);
                            memcpy(&slotIdx, bytes + 16, 4); slotIdx = ntohl(slotIdx);
                            memcpy(&pixFmt, bytes + 20, 4); pixFmt = ntohl(pixFmt);
                            if (24ULL + metaLen != length) throw std::runtime_error("invalid ZXTS header");
                            NSData *metaData = [NSData dataWithBytesNoCopy:(void *)(bytes + 24)
                                                                    length:metaLen
                                                              freeWhenDone:NO];
                            id request = [NSJSONSerialization JSONObjectWithData:metaData options:0 error:nil];
                            if (![request isKindOfClass:NSDictionary.class]) throw std::runtime_error("invalid frame request");
                            const uint8_t *pixelPtr = nullptr;
                            if (imgW > 0 && imgH > 0) {
                                size_t expectedBytes = (size_t)imgW * (size_t)imgH * 4ULL;
                                size_t slotOffset = (size_t)slotIdx * kShmSlotBytes;
                                if (!shmBase || slotIdx >= kShmSlotCount ||
                                    expectedBytes > kShmSlotBytes || slotOffset + expectedBytes > shmSize) {
                                    throw std::runtime_error("invalid shared memory frame slot");
                                }
                                pixelPtr = shmBase + slotOffset;
                            }
                            response = dispatchFrameAction(request, pixelPtr, imgW, imgH, (pixFmt == 1),
                                                           resources, frameStore, &matcher, &colorAnalyzer, &engine);
                        } else if (length >= 16 && memcmp(bytes, "ZXTM", 4) == 0) {
                            uint32_t metaLen = 0, imgW = 0, imgH = 0;
                            memcpy(&metaLen, bytes + 4, 4); metaLen = ntohl(metaLen);
                            memcpy(&imgW, bytes + 8, 4); imgW = ntohl(imgW);
                            memcpy(&imgH, bytes + 12, 4); imgH = ntohl(imgH);
                            if (16ULL + metaLen > length) throw std::runtime_error("invalid ZXTM header");
                            NSData *metaData = [NSData dataWithBytesNoCopy:(void *)(bytes + 16)
                                                                    length:metaLen
                                                              freeWhenDone:NO];
                            id request = [NSJSONSerialization JSONObjectWithData:metaData options:0 error:nil];
                            if (![request isKindOfClass:NSDictionary.class]) throw std::runtime_error("invalid frame request");
                            size_t pixelOffset = 16 + metaLen;
                            size_t pixelBytes = length - pixelOffset;
                            size_t expectedBytes = (size_t)imgW * (size_t)imgH * 4ULL;
                            if (expectedBytes > 0 && pixelBytes != expectedBytes) {
                                throw std::runtime_error("invalid RGBA frame length");
                            }
                            response = dispatchFrameAction(request, (expectedBytes > 0 ? (bytes + pixelOffset) : nullptr),
                                                           imgW, imgH, NO,
                                                           resources, frameStore, &matcher, &colorAnalyzer, &engine);
                        } else {
                            id request = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                            if (![request isKindOfClass:NSDictionary.class]) throw std::runtime_error("invalid request");
                            NSString *action = [request[@"action"] isKindOfClass:NSString.class] ? request[@"action"] : nil;
                            if ([action isEqualToString:@"trim_memory"]) {
                                BOOL clearCurrent = [request[@"clearCurrentFrame"] isKindOfClass:NSNumber.class] &&
                                                    [request[@"clearCurrentFrame"] boolValue];
                                BOOL clearTemplates = ![request[@"clearTemplates"] isKindOfClass:NSNumber.class] ||
                                                      [request[@"clearTemplates"] boolValue];
                                BOOL releaseOcr = [request[@"releaseOcr"] isKindOfClass:NSNumber.class] &&
                                                  [request[@"releaseOcr"] boolValue];
                                BOOL clearOcrCache = ![request[@"clearOcrCache"] isKindOfClass:NSNumber.class] ||
                                                     [request[@"clearOcrCache"] boolValue];
                                if ([request[@"maxMemoryMb"] isKindOfClass:NSNumber.class]) {
                                    long mb = std::clamp([request[@"maxMemoryMb"] longValue], 128L, 1024L);
                                    gMaxMemoryBytes.store((uint64_t)mb * 1024ULL * 1024ULL);
                                }
                                [frameStore trimMemory:clearCurrent];
                                NSUInteger evicted = (clearTemplates && matcher) ? [matcher trimMemory] : 0;
                                if (engine) [engine trimMemory:releaseOcr clearOcrCache:clearOcrCache];
                                response = @{
                                    @"ok": @YES,
                                    @"worker_pid": @(getpid()),
                                    @"evictedTemplates": @(evicted),
                                    @"footprintMb": @(currentFootprintMB()),
                                    @"maxMemoryMb": @(gMaxMemoryBytes.load() / (1024ULL * 1024ULL)),
                                    @"ocrCacheEntries": @(engine ? [engine ocrCacheEntries] : 0),
                                    @"frames": [frameStore stats],
                                };
                            } else if ([action isEqualToString:@"worker_config"]) {
                                if ([request[@"ocrThreads"] isKindOfClass:NSNumber.class]) {
                                    int t = std::clamp([request[@"ocrThreads"] intValue], 1, 4);
                                    gConfiguredOcrThreads.store(t);
                                    if (engine) [engine setOcrThreads:t];
                                }
                                if ([request[@"nice"] isKindOfClass:NSNumber.class]) {
                                    applyWorkerPriority([request[@"nice"] intValue]);
                                }
                                if ([request[@"maxMemoryMb"] isKindOfClass:NSNumber.class]) {
                                    long mb = std::clamp([request[@"maxMemoryMb"] longValue], 128L, 1024L);
                                    gMaxMemoryBytes.store((uint64_t)mb * 1024ULL * 1024ULL);
                                }
                                response = @{
                                    @"ok": @YES,
                                    @"worker_pid": @(getpid()),
                                    @"ocrThreads": @(engine ? [engine ocrThreads] : gConfiguredOcrThreads.load()),
                                    @"nice": @(gWorkerNice.load()),
                                    @"maxMemoryMb": @(gMaxMemoryBytes.load() / (1024ULL * 1024ULL)),
                                };
                            } else if ([action isEqualToString:@"worker_stats"]) {
                                response = @{
                                    @"ok": @YES,
                                    @"worker_pid": @(getpid()),
                                    @"footprintMb": @(currentFootprintMB()),
                                    @"maxMemoryMb": @(gMaxMemoryBytes.load() / (1024ULL * 1024ULL)),
                                    @"ocrLoaded": @(engine != nil),
                                    @"ocrThreads": @(engine ? [engine ocrThreads] : gConfiguredOcrThreads.load()),
                                    @"nice": @(gWorkerNice.load()),
                                    @"ocrCacheEntries": @(engine ? [engine ocrCacheEntries] : 0),
                                    @"ocrCacheHits": @(engine ? [engine ocrCacheHits] : 0ULL),
                                    @"frames": [frameStore stats],
                                };
                            } else if ([action isEqualToString:@"match_templates"] ||
                                       [action isEqualToString:@"color_analyze"] ||
                                       [action isEqualToString:@"paddle_ocr"]) {
                                response = dispatchFrameAction(request, nullptr, 0, 0, NO,
                                                               resources, frameStore, &matcher, &colorAnalyzer, &engine);
                            } else {
                                if (!engine) engine = [[PaddleOCR alloc] initWithResourceDirectory:resources threads:gConfiguredOcrThreads.load()];
                                response = [engine recognize:request];
                            }
                        }
                    } @catch (NSException *e) {
                        response = @{@"error": [@"PaddleOCR: " stringByAppendingString:e.reason ?: e.name]};
                        engine = nil;
                    }
                } catch (const std::exception &e) {
                    response = @{@"error": [NSString stringWithFormat:@"PaddleOCR: %s", e.what()]};
                    engine = nil;
                }
                // High-watermark pool trim: release ncnn allocator slabs if approaching Jetsam limit.
                uint64_t fp = currentFootprintBytes();
                uint64_t cap = gMaxMemoryBytes.load();
                if (engine && fp > 0 && cap > 0 && fp > (cap * 3ULL) / 4ULL) {
                    [engine trimMemory:NO clearOcrCache:NO];
                }
                NSData *out = [NSJSONSerialization dataWithJSONObject:response options:0 error:nil];
                if (!out || out.length > 1024 * 1024) return 65;
                length = htonl((uint32_t)out.length);
                if (!transfer(STDOUT_FILENO, &length, sizeof(length), true) ||
                    !transfer(STDOUT_FILENO, (void *)out.bytes, out.length, true)) break;
            }
        }
    }
    return 0;
}
