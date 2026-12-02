#ifndef ZX_POINT_DEADLINE_H
#define ZX_POINT_DEADLINE_H
#include <stdint.h>
#include <math.h>
// Shared production/test deadline decisions. Times are continuous monotonic ns.
static const uint64_t zxPointQueueNS = 750000000ULL;
static const uint64_t zxPointTotalNS = 3000000000ULL;
static const uint64_t zxPointReserveNS = 250000000ULL;
static const uint64_t zxPointMinTotalNS = 500000000ULL;
static const uint64_t zxPointMaxTotalNS = 15000000000ULL;
static const double zxPointMaxCallTimeoutSec = 2.0;

static inline uint64_t zxPointClampTotalNS(uint64_t totalNS) {
    if (totalNS == 0) return zxPointTotalNS;
    if (totalNS < zxPointMinTotalNS) return zxPointMinTotalNS;
    if (totalNS > zxPointMaxTotalNS) return zxPointMaxTotalNS;
    return totalNS;
}
static inline int zxPointDeadlineCodeForBudget(uint64_t start, uint64_t now, uint64_t totalNS,
                                               bool running, bool workBoundary) {
    const uint64_t total = zxPointClampTotalNS(totalNS);
    const uint64_t elapsed = now >= start ? now - start : 0;
    if (!running && elapsed >= zxPointQueueNS) return 3411;
    const uint64_t reserve = workBoundary && total > zxPointReserveNS ? zxPointReserveNS : 0;
    if (running && elapsed >= total - reserve) return 3412;
    return 0;
}
static inline int zxPointDeadlineCode(uint64_t start, uint64_t now, bool running,
                                     bool workBoundary) {
    return zxPointDeadlineCodeForBudget(start, now, zxPointTotalNS, running, workBoundary);
}
static inline float zxPointTimeoutSecondsForBudget(uint64_t start, uint64_t now, uint64_t totalNS,
                                                   double maxCallSeconds) {
    const uint64_t total = zxPointClampTotalNS(totalNS);
    const uint64_t elapsed = now >= start ? now - start : 0;
    const uint64_t work = total > zxPointReserveNS ? total - zxPointReserveNS : total;
    if (elapsed >= work || work - elapsed <= 25000000ULL) return 0;
    const double seconds = (work - elapsed - 20000000ULL) / 1000000000.0;
    const double cap = maxCallSeconds > 0 ? maxCallSeconds : 1.0;
    return (float)fmin(cap, seconds);
}
static inline float zxPointTimeoutSeconds(uint64_t start, uint64_t now) {
    const uint64_t elapsed = now >= start ? now - start : 0;
    const uint64_t work = zxPointTotalNS - zxPointReserveNS;
    if (elapsed >= work || work - elapsed <= 25000000ULL) return 0;
    const double seconds = (work - elapsed - 20000000ULL) / 1000000000.0;
    return (float)fmin(1.0, seconds);
}
#endif
