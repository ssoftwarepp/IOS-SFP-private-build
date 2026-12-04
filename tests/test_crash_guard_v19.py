"""Regression tests for v19 crash guards, Task34 partial leaf timeout, and point-to-tree selection."""
from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent


class CrashGuardAndPointSelectTests(unittest.TestCase):
    def test_accessibility_tree_sanitizes_frame_and_catches_json_exception(self):
        tree = (ROOT / "pccontrol" / "AccessibilityTree.xm").read_text(encoding="utf-8")
        self.assertIn("isfinite(frame.origin.x)", tree)
        self.assertIn("zxSanitizeJSONValue(", tree)
        self.assertIn("[NSJSONSerialization isValidJSONObject:payload]", tree)
        self.assertIn("IOS-SFP task=32 jsonSerialize exception=", tree)

    def test_socket_server_and_dashboard_catch_exceptions(self):
        sock = (ROOT / "pccontrol" / "SocketServer.xm").read_text(encoding="utf-8")
        self.assertIn("IOS-SFP task=%d uncaught exception=", sock)
        self.assertIn('"-1;;Internal exception\\r\\n"', sock)
        dash = (ROOT / "zxtouch" / "zxtouch" / "RemoteDashboardServer.m").read_text(encoding="utf-8")
        self.assertIn("响应序列化失败", dash)

    def test_task34_leaf_caps_attribute_timeout_and_preserves_partial(self):
        point = (ROOT / "pccontrol" / "PointCapture.inc").read_text(encoding="utf-8")
        self.assertIn("zxPointTimeoutSecondsForBudget(c->start, zxPointNow(), c->totalNS, 0.45)", point)
        self.assertIn('node[@"partial"] = @YES;', point)

    def test_dashboard_point_test_selects_matching_tree_node(self):
        html = (ROOT / "zxtouch" / "zxtouch" / "http" / "index.html").read_text(encoding="utf-8")
        self.assertIn("function findMatchingAXNodeIndex(target, lx, ly)", html)
        self.assertIn("const matchedIndex = findMatchingAXNodeIndex(node, lx, ly);", html)
        self.assertIn("if (matchedIndex >= 0) { selectAX(matchedIndex);", html)


if __name__ == "__main__":
    unittest.main()
