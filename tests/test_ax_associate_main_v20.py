"""Regression tests for v20: main-thread _AXAddAssociatedPid serialization, SpringBoard desktop hitTest fallback, and dashboard gray find-image option."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent


class AXAssociateMainAndGrayFindTests(unittest.TestCase):
    def test_associate_pid_runs_on_main_thread_everywhere(self):
        tree = (ROOT / "pccontrol" / "AccessibilityTree.xm").read_text(encoding="utf-8")
        self.assertIn("static void zxAssociatePIDOnMain(ZXAssociatePID associate, pid_t pid)", tree)
        self.assertIn("zxAssociatePIDOnMain(associate, pid);", tree)
        vis = (ROOT / "pccontrol" / "Visible2095Capture.inc").read_text(encoding="utf-8")
        self.assertIn("zxAssociatePIDOnMain(capture.associate, capture.pid);", vis)
        point = (ROOT / "pccontrol" / "PointCapture.inc").read_text(encoding="utf-8")
        self.assertIn("zxPointRunOnMainBounded(zxPointMainHopTimeoutNS, work);", point)

    def test_springboard_local_hittest_fallback_present(self):
        point = (ROOT / "pccontrol" / "PointCapture.inc").read_text(encoding="utf-8")
        self.assertIn("zxPointLocalSpringBoardHit(CGPoint point)", point)
        self.assertIn('c->hitMode = @"springboard-local-hittest";', point)

    def test_dashboard_find_image_has_gray_checkbox(self):
        html = (ROOT / "zxtouch" / "zxtouch" / "http" / "index.html").read_text(encoding="utf-8")
        self.assertIn('id="imageGray"', html)
        self.assertIn("gray: Boolean(elements.imageGray?.checked)", html)


if __name__ == "__main__":
    unittest.main()
