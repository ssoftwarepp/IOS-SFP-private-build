"""Regression contracts for v13 AX attribute-scope/probe parameterization and stability fixes."""
import contextlib
import io
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "zxtouch" / "python"))

from test_ax_elements import framed_response, make_device  # noqa: E402
from zxtouch import datahandler, tasktypes  # noqa: E402
from zxtouch.automation import tap_element  # noqa: E402


class _CapturingDevice:
    def __init__(self, tree):
        self.tree = tree
        self.calls = []
        self.events = []

    def get_element_tree(self, **kwargs):
        self.calls.append(kwargs)
        return self.tree

    def get_screen_scale(self):
        return True, "2.0"

    def touch_with_list(self, events):
        self.events.append(events)


class AXParamsAndStabilityV13Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.header = (ROOT / "pccontrol" / "AccessibilityTree.h").read_text(encoding="utf-8")
        cls.tree = (ROOT / "pccontrol" / "AccessibilityTree.xm").read_text(encoding="utf-8")
        cls.visible = (ROOT / "pccontrol" / "Visible2095Capture.inc").read_text(encoding="utf-8")
        cls.task = (ROOT / "pccontrol" / "Task.xm").read_text(encoding="utf-8")
        cls.tools = (ROOT / "zxtouch" / "zxtouch" / "DashboardTools.inc").read_text(encoding="utf-8")
        cls.dashboard = (ROOT / "zxtouch" / "zxtouch" / "RemoteDashboardServer.m").read_text(encoding="utf-8")
        cls.log_vc = (ROOT / "zxtouch" / "zxtouch" / "LogViewController.m").read_text(encoding="utf-8")
        cls.html = (ROOT / "zxtouch" / "zxtouch" / "http" / "index.html").read_text(encoding="utf-8")
        cls.readme = (ROOT / "readme.md").read_text(encoding="utf-8")
        cls.api_doc = (ROOT / "API_REFERENCE.md").read_text(encoding="utf-8")
        cls.visible_doc = (ROOT / "AX_VISIBLE2095_DIAGNOSTICS.md").read_text(encoding="utf-8")
        cls.v13_doc = (ROOT / "AX_PARAMS_AND_STABILITY_20261202.md").read_text(encoding="utf-8")

    def test_native_attr_scope_and_probe_counts_contracts(self):
        for symbol in ("ZXAXAttributeScopeNumeric", "ZXAXAttributeScopeString", "ZXAXAttributeScopeBoth",
                       "zxCopyAccessibilityTreeWithOptions", "zxCopyAccessibilityVisible2095WithOptions"):
            self.assertIn(symbol, self.header)
        self.assertIn("static const NSUInteger zxMaxNodeTextLength = 4096;", self.tree)
        self.assertIn("zxTruncateAXText", self.tree)
        self.assertIn("if (probeCounts && sourceCounts)", self.tree)
        self.assertIn('candidateIDs[index] == 3015 && [sourcePath isEqualToString:@"root"]', self.tree)
        self.assertIn('@"attrScope": zxAttrScopeName(attrScope)', self.tree)
        self.assertIn('@"probeCounts": @(probeCounts)', self.tree)
        self.assertIn("if (capture.probeCounts)", self.visible)
        self.assertIn('@"count-skip-3015"', self.visible)
        self.assertIn("zxVisibleCopyNamed", self.visible)
        self.assertIn('@"attrScope": zxAttrScopeName(capture.attrScope)', self.visible)
        self.assertIn('@"probeCounts": @(capture.probeCounts)', self.visible)

    def test_task32_and_http_validate_attr_scope_and_probe_counts(self):
        self.assertIn("if (parts.count > 5 ||", self.task)
        self.assertIn("AX attrScope must be numeric, string, or both", self.task)
        self.assertIn("AX probeCounts must be 0 or 1", self.task)
        self.assertIn("zxCopyAccessibilityVisible2095WithOptions(budget, attrScope, probeCounts, &error)", self.task)
        self.assertIn("zxCopyAccessibilityTreeWithOptions(budget, attrScope, probeCounts, &error)", self.task)
        self.assertIn('request.query[@"attrScope"]', self.tools)
        self.assertIn('request.query[@"probeCounts"]', self.tools)
        self.assertIn('32%ld;;%@;;%@;;%@', self.tools)

    def test_dashboard_priority_and_frontend_decoupling(self):
        self.assertIn("GCDWebServerOption_DispatchQueuePriority: @(DISPATCH_QUEUE_PRIORITY_HIGH)", self.dashboard)
        self.assertIn('id="axAttrScope"', self.html)
        self.assertIn('id="axProbeCounts"', self.html)
        self.assertIn("状态轮询超时（4 秒）", self.html)
        self.assertIn("loadStatus().catch(() => {})", self.html)
        self.assertIn("attrScope=${encodeURIComponent(attrScope)}&probeCounts=${probeCounts ? 1 : 0}", self.html)
        self.assertIn("attr_scope=${JSON.stringify(axSnapshotAttrScope)}", self.html)
        self.assertIn("probe_counts=${axSnapshotProbeCounts ? 'True' : 'False'}", self.html)
        self.assertNotIn("await loadStatus(); const budget", self.html)

    def test_log_view_controller_background_queue_and_ax_isolation(self):
        self.assertIn('dispatch_queue_create("com.zjx.zxtouch.log-view-reader", DISPATCH_QUEUE_SERIAL)', self.log_vc)
        self.assertIn("_textView.isAccessibilityElement = NO;", self.log_vc)
        self.assertIn("_textView.accessibilityElementsHidden = YES;", self.log_vc)
        self.assertIn("ZXReadRuntimeLogs(65536)", self.log_vc)
        self.assertIn("currentLogSignature", self.log_vc)

    def test_python_client_wire_format_validation_and_logging(self):
        tree = {
            "pid": 42, "mode": "legacy", "attrScope": "numeric", "probeCounts": False,
            "count": 2, "candidateCount": 1, "limitReached": False, "budgetMs": 3000,
            "root": {"role": "AXApplication", "children": [
                {"role": "AXElement", "label": "确定", "frame": {"x": 10, "y": 20, "width": 40, "height": 20}, "children": []}
            ]}
        }
        # Default stays 2-field wire format for backward compatibility.
        import os
        from unittest.mock import patch
        device = make_device([framed_response(tree)])
        buf = io.StringIO()
        with patch.dict(os.environ, {"ZXTOUCH_TRACE_FLOW": "1"}), contextlib.redirect_stdout(buf):
            received = device.get_element_tree()
        self.assertEqual(received, tree)
        self.assertEqual(device.s.sent, [datahandler.format_socket_data(
            tasktypes.TASK_ACCESSIBILITY_HIERARCHY, 3000, "legacy")])
        self.assertIn("attrScope=numeric probeCounts=0", buf.getvalue())

        # Non-default sends 4-field wire format.
        for mode, attr_scope, probe_counts, expected_probe in (
            ("legacy", "string", False, 0),
            ("legacy", "both", True, 1),
            ("visible2095", "numeric", True, 1),
            ("visible2095", "both", False, 0),
        ):
            with self.subTest(mode=mode, attr_scope=attr_scope, probe_counts=probe_counts):
                dev = make_device([framed_response(tree)])
                dev.get_element_tree(budget_ms=5000, mode=mode, attr_scope=attr_scope, probe_counts=probe_counts)
                self.assertEqual(dev.s.sent, [datahandler.format_socket_data(
                    tasktypes.TASK_ACCESSIBILITY_HIERARCHY, 5000, mode, attr_scope, expected_probe)])

        # Validation rejects bad attr_scope and non-bool probe_counts.
        dev = make_device([])
        with self.assertRaisesRegex(ValueError, "attr_scope"):
            dev.get_element_tree(attr_scope="all")
        with self.assertRaisesRegex(ValueError, "probe_counts"):
            dev.get_element_tree(probe_counts=1)
        self.assertEqual(dev.s.sent, [])

        # find_tree_elements & tap_element forward parameters.
        dev2 = make_device([framed_response(tree)])
        matches = dev2.find_tree_elements(label="确定", mode="visible2095", budget_ms=6000,
                                          attr_scope="both", probe_counts=True)
        self.assertEqual(len(matches), 1)
        self.assertEqual(dev2.s.sent, [datahandler.format_socket_data(
            tasktypes.TASK_ACCESSIBILITY_HIERARCHY, 6000, "visible2095", "both", 1)])

        cap = _CapturingDevice(tree)
        with patch("zxtouch.automation.random.uniform", side_effect=[20.0, 30.0]):
            tap_element(cap, label="确定", mode="visible2095", budget_ms=8000,
                        attr_scope="string", probe_counts=True)
        self.assertEqual(cap.calls, [{
            "mode": "visible2095", "budget_ms": 8000,
            "attr_scope": "string", "probe_counts": True,
        }])

    def test_docs_cover_v13_parameters_and_fixes(self):
        for doc in (self.readme, self.api_doc, self.visible_doc, self.v13_doc):
            self.assertIn("attrScope", doc)
            self.assertIn("probeCounts", doc)
        self.assertIn("1.0.2-sfp18-axparams20261202", self.readme)
        self.assertIn("AX_PARAMS_AND_STABILITY_20261202.md", self.readme)
        self.assertIn("LogViewController.m", self.v13_doc)
        self.assertIn("DISPATCH_QUEUE_PRIORITY_HIGH", self.v13_doc)


if __name__ == "__main__":
    unittest.main()
