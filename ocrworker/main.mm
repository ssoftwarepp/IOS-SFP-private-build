#import "PaddleOCR.h"
#import "TemplateMatchCV.h"
#import <Foundation/Foundation.h>
#include <arpa/inet.h>
#include <poll.h>
#include <sys/mman.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <signal.h>
#include <unistd.h>
#include <mach/mach.h>
#include <thread>
#include <chrono>
#include <stdexcept>

static constexpr int kShmInheritedFD = 3;
static constexpr size_t kShmSlotCount = 2;
static constexpr size_t kShmSlotBytes = 16ULL * 1024ULL * 1024ULL;
static constexpr size_t kShmTotalBytes = kShmSlotCount * kShmSlotBytes;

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
int main(int argc, char **argv) {
    @autoreleasepool {
        signal(SIGPIPE, SIG_IGN);
        if (argc != 3 || strcmp(argv[1], "--resources")) return 64;
        NSString *resources = @(argv[2]);
        // Bounds peak physical footprint even if an allocator/operator misbehaves.
        std::thread([] {
            while (true) {
                task_vm_info_data_t info{}; mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
                if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS &&
                    info.phys_footprint > 512ULL * 1024 * 1024) _exit(75);
                std::this_thread::sleep_for(std::chrono::milliseconds(100));
            }
        }).detach();
        PaddleOCR *engine = nil;
        ZXTemplateMatchCV *matcher = nil;
        size_t shmSize = 0;
        const uint8_t *shmBase = mapInheritedShm(&shmSize);
        while (true) {
            @autoreleasepool {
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
                            if (![request isKindOfClass:NSDictionary.class]) throw std::runtime_error("invalid match request");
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
                            if (!matcher) matcher = [ZXTemplateMatchCV new];
                            response = [matcher matchRequest:request
                                                      pixels:pixelPtr
                                                       width:imgW
                                                      height:imgH
                                                      isBGRA:(pixFmt == 1)];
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
                            if (![request isKindOfClass:NSDictionary.class]) throw std::runtime_error("invalid match request");
                            size_t pixelOffset = 16 + metaLen;
                            size_t pixelBytes = length - pixelOffset;
                            size_t expectedBytes = (size_t)imgW * (size_t)imgH * 4ULL;
                            if (expectedBytes > 0 && pixelBytes != expectedBytes) {
                                throw std::runtime_error("invalid RGBA frame length");
                            }
                            if (!matcher) matcher = [ZXTemplateMatchCV new];
                            response = [matcher matchRequest:request
                                                        rgba:(expectedBytes > 0 ? (bytes + pixelOffset) : nullptr)
                                                       width:imgW
                                                      height:imgH];
                        } else {
                            id request = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                            if (![request isKindOfClass:NSDictionary.class]) throw std::runtime_error("invalid request");
                            if ([request[@"action"] isEqualToString:@"match_templates"]) {
                                if (!matcher) matcher = [ZXTemplateMatchCV new];
                                response = [matcher matchRequest:request rgba:nullptr width:0 height:0];
                            } else {
                                if (!engine) engine = [[PaddleOCR alloc] initWithResourceDirectory:resources];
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
