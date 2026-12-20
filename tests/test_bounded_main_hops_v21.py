"""Regression tests for v21: bounded main-queue hops in Screen.xm and PointCapture.inc."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent


class BoundedMainQueueHopTests(unittest.TestCase):
    def test_screen_orientation_uses_bounded_async_and_atomic_cache(self):
        screen = (ROOT / "pccontrol" / "Screen.xm").read_text(encoding="utf-8")
        self.assertIn("static atomic_int zxLastScreenOrientation = ATOMIC_VAR_INIT(1);", screen)
        method = screen.split("+ (int)getScreenOrientation", 1)[1].split("+ (CGFloat)getScreenWidth", 1)[0]
        self.assertNotIn("dispatch_sync(", method)
        self.assertIn("dispatch_async(dispatch_get_main_queue(), ^{", method)
        self.assertIn("dispatch_semaphore_wait(done, limit)", method)
        self.assertIn("300 * NSEC_PER_MSEC", method)
        scale_method = screen.split("+ (CGFloat)getScale", 1)[1].split("+ (CGRect)getBounds", 1)[0]
        self.assertIn("static CGFloat cachedScale = 0;", scale_method)

    def test_point_capture_has_no_unbounded_dispatch_sync(self):
        point = (ROOT / "pccontrol" / "PointCapture.inc").read_text(encoding="utf-8")
        self.assertNotIn("dispatch_sync(", point)
        self.assertIn("static const uint64_t zxPointMainHopTimeoutNS = 500000000ULL;", point)
        self.assertIn("static BOOL zxPointRunOnMainBounded(uint64_t timeoutNS, dispatch_block_t work)", point)
        self.assertGreaterEqual(point.count("zxPointRunOnMainBounded("), 4)


if __name__ == "__main__":
    unittest.main()
