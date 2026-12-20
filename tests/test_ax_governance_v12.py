"""Regression contracts for v12 AX intermittent-failure governance (G1-G5)."""
import contextlib
import io
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "zxtouch" / "python"))

from test_ax_elements import make_device  # noqa: E402


class AXGovernanceV12Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tree = (ROOT / "pccontrol" / "AccessibilityTree.xm").read_text(encoding="utf-8")
        cls.visible = (ROOT / "pccontrol" / "Visible2095Capture.inc").read_text(encoding="utf-8")
        cls.point = (ROOT / "pccontrol" / "PointCapture.inc").read_text(encoding="utf-8")
        cls.deadline = (ROOT / "pccontrol" / "PointDeadline.h").read_text(encoding="utf-8")
        cls.player = (ROOT / "pccontrol" / "ScriptPlayer.xm").read_text(encoding="utf-8")

    def test_g1_application_accessibility_enablement_wired_across_all_three_paths(self):
        self.assertIn('dlsym(RTLD_DEFAULT, "_AXSApplicationAccessibilityEnabled")', self.tree)
        self.assertIn('dlsym(RTLD_DEFAULT, "_AXSApplicationAccessibilitySetEnabled")', self.tree)
        self.assertIn('int axState = zxEnsureApplicationAccessibilityEnabled(attempt > 0);', self.tree)
        self.assertIn('zxVisibleResolve(handles, "_AXSApplicationAccessibilityEnabled")', self.visible)
        self.assertIn('zxVisibleResolve(handles, "_AXSApplicationAccessibilitySetEnabled")', self.visible)
        self.assertIn('@"appAccessibilityEnabled": @(appAXState)', self.visible)
        self.assertIn('dlsym(RTLD_DEFAULT, "_AXSApplicationAccessibilityEnabled")', self.point)
        self.assertIn('dlsym(RTLD_DEFAULT, "_AXSApplicationAccessibilitySetEnabled")', self.point)
        self.assertIn('if (r->appAXSetEnabled) r->appAXSetEnabled(true);', self.point)

    def test_g2_dynamic_timeouts_and_bounded_final_attempt_diagnostics(self):
        self.assertIn('return (float)fmin(1.5, fmax(0.5, budget * 0.4));', self.tree)
        self.assertIn('if (setTimeout) setTimeout(application, zxLegacyMessagingTimeout(budget));', self.tree)
        self.assertIn('if (attempt + 1 == maxAttempts) {', self.tree)
        self.assertIn('if (setTimeout) setTimeout(application, 0.25f);', self.tree)
        self.assertIn('CFAbsoluteTime diagnosticDeadline = CFAbsoluteTimeGetCurrent() + 0.6;', self.tree)
        self.assertIn('double maxTimeout = (attribute == 2095 || attribute == 3015) ? 1.2 : 0.5;', self.visible)
        self.assertIn('return (float)fmin(1.0, seconds);', self.deadline)

    def test_g3_script_play_indicator_hidden_from_accessibility(self):
        self.assertIn('_playIndicator.accessibilityElementsHidden = YES;', self.player)
        self.assertIn('_playIndicator.isAccessibilityElement = NO;', self.player)
        self.assertIn('circleView.isAccessibilityElement = NO;', self.player)

    def test_g4_client_preserves_empty_tree_contract_and_exposes_ax_error(self):
        raw_detail = "ZXTouchAX: 3: AX application pid=77405 returned no child elements (pidSource=frontmost, axEnabled=1, 3015=-25215/0)"
        device = make_device([("-1;;" + raw_detail + "\r\n").encode("utf-8")])
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            tree = device.get_element_tree()
        self.assertEqual(tree["count"], 0)
        self.assertEqual(tree["root"]["children"], [])
        self.assertEqual(tree["axError"], raw_detail)
        output = buf.getvalue()
        self.assertIn("count=0", output)
        self.assertIn("axError=" + raw_detail, output)

    def test_g5_live_pid_bounds_and_focused_retry_fallback(self):
        self.assertIn('if (pid <= 0 || pid > 99999) return NO;', self.tree)
        self.assertIn('if (attempt == 0 && [pidSource isEqualToString:@"focused"]) {', self.tree)
        self.assertIn('preferFrontMost = YES;', self.tree)
        self.assertIn('pidSource=%@', self.tree)
        self.assertIn('axEnabled=%d', self.tree)


if __name__ == "__main__":
    unittest.main()
