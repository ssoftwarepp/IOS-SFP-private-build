"""Contract and protocol tests for Batch A (AX optimizations) and Batch B (screen/CV optimizations)."""
import base64
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "iossfp" / "python"))

from test_ax_elements import framed_response, make_device  # noqa: E402
from iossfp import datahandler, tasktypes  # noqa: E402


class BatchABContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ax_h = (ROOT / "pccontrol" / "AccessibilityTree.h").read_text(encoding="utf-8")
        cls.ax_xm = (ROOT / "pccontrol" / "AccessibilityTree.xm").read_text(encoding="utf-8")
        cls.visible_inc = (ROOT / "pccontrol" / "Visible2095Capture.inc").read_text(encoding="utf-8")
        cls.task_xm = (ROOT / "pccontrol" / "Task.xm").read_text(encoding="utf-8")
        cls.screen_h = (ROOT / "pccontrol" / "Screen.h").read_text(encoding="utf-8")
        cls.screen_xm = (ROOT / "pccontrol" / "Screen.xm").read_text(encoding="utf-8")
        cls.matcher_mm = (ROOT / "pccontrol" / "MaskedTemplateMatch.mm").read_text(encoding="utf-8")
        cls.bridge_m = (ROOT / "pccontrol" / "PaddleOCRBridge.m").read_text(encoding="utf-8")
        cls.cv_mm = (ROOT / "ocrworker" / "TemplateMatchCV.mm").read_text(encoding="utf-8")

    def test_batch_a_native_contracts(self):
        self.assertIn("zxCopyAccessibilityTreeWithExtras", self.ax_h)
        self.assertIn("zxCopyAccessibilityVisible2095WithExtras", self.ax_h)
        for token in (
            "zxLeafNodeWithOptions",
            "ZXAXFilterState",
            "zxAXCheckFilterHit",
            "zxInvalidateAssociatedPIDCache()",
            'extraOptions[@"compactAttrs"]',
            'extraOptions[@"maxAttempts"]',
            'extraOptions[@"filter"]',
            '@"elapsedMs": @(elapsedMs)',
            '@"mainQueueWaitMs": @(totalMainQueueWait * 1000.0)',
            'payload[@"filterMatched"] = @(filterMatched)',
        ):
            self.assertIn(token, self.ax_xm)
        for token in (
            "zxCopyAccessibilityVisible2095WithExtras",
            "ZXAXFilterState filterState = { filterDict, filterIndex, 0, NO };",
            '[@"mainQueueWaitMs"] = @(mainQueueWaitMs)',
            '[@"elapsedMs"] = @(elapsedMs)',
            'mutableSnapshot[@"filterMatched"] = @(filterState.matched)',
        ):
            self.assertIn(token, self.visible_inc)
        for token in (
            "if (parts.count > 5 ||",
            "AX extra options must be a JSON object",
            "AX compactAttrs must be a boolean",
            "AX maxAttempts must be an integer from 1 to 4",
            "AX filter must be a JSON object",
            "zxCopyAccessibilityVisible2095WithExtras(budget, attrScope, probeCounts, extraOptions, &error)",
            "zxCopyAccessibilityTreeWithExtras(budget, attrScope, probeCounts, extraOptions, &error)",
        ):
            self.assertIn(token, self.task_xm)

    def test_batch_a_client_protocol_and_validation(self):
        tree = {"count": 2, "candidateCount": 1, "limitReached": False, "budgetMs": 3000,
                "elapsedMs": 12.5, "mainQueueWaitMs": 0.4, "filterMatched": True,
                "root": {"role": "AXApplication", "children": [{"role": "AXButton", "label": "跳过", "children": []}]}}
        # Default call remains backward-compatible 2-segment packet.
        dev_default = make_device([framed_response(tree)])
        dev_default.get_element_tree()
        self.assertEqual(dev_default.s.sent, [datahandler.format_socket_data(
            tasktypes.TASK_ACCESSIBILITY_HIERARCHY, 3000, "legacy")])

        # Extra options encode as base64 JSON in 5th segment.
        ax_filter = {"label": "跳过", "contains": True, "index": 0}
        dev_extra = make_device([framed_response(tree)])
        received = dev_extra.get_element_tree(compact_attrs=True, max_attempts=1, filter=ax_filter)
        self.assertEqual(received["elapsedMs"], 12.5)
        self.assertEqual(received["mainQueueWaitMs"], 0.4)
        self.assertTrue(received["filterMatched"])
        expected_b64 = base64.b64encode(json.dumps(
            {"compactAttrs": True, "maxAttempts": 1, "filter": ax_filter},
            ensure_ascii=False).encode("utf-8")).decode("ascii")
        self.assertEqual(dev_extra.s.sent, [datahandler.format_socket_data(
            tasktypes.TASK_ACCESSIBILITY_HIERARCHY, 3000, "legacy", "numeric", 0, expected_b64)])

        # find_tree_elements forwards Batch A options.
        dev_find = make_device([])
        with patch.object(dev_find, "get_element_tree", return_value=tree) as mocked:
            matches = dev_find.find_tree_elements(label="跳过", compact_attrs=True, max_attempts=1, filter=ax_filter)
            self.assertEqual(len(matches), 1)
            mocked.assert_called_once_with(
                timeout=None, budget_ms=3000, mode="legacy", attr_scope="numeric", probe_counts=False,
                compact_attrs=True, max_attempts=1, filter=ax_filter)

        # Validation rejects invalid arguments.
        dev_bad = make_device([])
        for bad_kwargs in (
            {"compact_attrs": 1},
            {"max_attempts": 0},
            {"max_attempts": 5},
            {"max_attempts": True},
            {"filter": "label=ok"},
        ):
            with self.subTest(bad_kwargs=bad_kwargs), self.assertRaises(ValueError):
                dev_bad.get_element_tree(**bad_kwargs)

    def test_batch_b_native_contracts(self):
        self.assertIn("+ (int)getCachedScreenOrientation;", self.screen_h)
        self.assertIn("capturePhysicalBGRAInto:(uint8_t *)dest", self.screen_h)
        for token in (
            "zxSurfaceMutex",
            "zxPersistentSurface",
            "zxEnsurePersistentSurfaceLocked",
            "+ (int)getCachedScreenOrientation",
            "capturePhysicalBGRAInto:(uint8_t *)dest",
        ):
            self.assertIn(token, self.screen_xm)
        # Verify IOSurface lock ordering in capturePhysicalBGRAInto as well.
        phys_start = self.screen_xm.index("capturePhysicalBGRAInto:(uint8_t *)dest")
        render_idx = self.screen_xm.index('CARenderServerRenderDisplay(0, CFSTR("LCD"), screenSurface, 0, 0);', phys_start)
        lock_idx = self.screen_xm.index("IOSurfaceLock(screenSurface, readOnly, NULL)", render_idx)
        unlock_idx = self.screen_xm.index("IOSurfaceUnlock(screenSurface, readOnly, NULL);", lock_idx)
        self.assertGreater(lock_idx, render_idx)
        self.assertGreater(unlock_idx, lock_idx)

        for token in (
            'request[@"orientationMode"]',
            'wireRequest[@"frameOrientation"] = @(targetOrientation);',
            "capturePhysicalBGRAInto:dest capacity:capacity",
            'mutableRes[@"orientation"] = @(actualOrientation);',
        ):
            self.assertIn(token, self.matcher_mm)
        self.assertIn('enriched[@"captureMs"]', self.bridge_m)
        self.assertIn('enriched[@"workerMs"]', self.bridge_m)
        cv_and_store = self.cv_mm + (ROOT / "ocrworker" / "ZXSharedFrameStore.mm").read_text(encoding="utf-8")
        for token in (
            "cv::ROTATE_90_CLOCKWISE",
            "cv::ROTATE_90_COUNTERCLOCKWISE",
            "cv::ROTATE_180",
            "cv::rotate(rawMat, orientedMat, rotCode);",
            'request[@"lazyConvert"]',
            "extractGrayPatch",
            "extractBgrPatch",
            "next.raw_4ch = orientedMat.clone();",
            'request[@"includeFrameDiff"]',
            'request[@"diffRegion"]',
            "cv::absdiff(curGray, prevGray, diffMat);",
            'response[@"frameDiff"]',
            '@"orientation": @(activeFrame->orientation)',
        ):
            self.assertIn(token, cv_and_store)

    def test_batch_b_client_protocol_and_validation(self):
        reply = {"matches": [], "count": 0, "width": 750, "height": 1334, "gray": False,
                 "frameId": 3, "orientation": 1, "frameDiff": 0.012, "captureMs": 4.2, "workerMs": 6.1}
        # Default call omits new optional keys.
        dev_default = make_device([framed_response(reply)])
        dev_default.match_templates(["/tmp/a.png"])
        sent_default = dev_default.s.sent[0].decode("ascii")
        self.assertTrue(sent_default.startswith("33"))
        payload_default = json.loads(base64.b64decode(sent_default[2:-2]).decode("utf-8"))
        for key in ("orientationMode", "lazyConvert", "includeFrameDiff", "diffRegion"):
            self.assertNotIn(key, payload_default)

        # Explicit Batch B options serialize into JSON payload.
        dev_opt = make_device([framed_response(reply)])
        res = dev_opt.match_templates(
            ["/tmp/a.png"],
            orientation_mode="portrait_fast",
            lazy_convert=True,
            include_frame_diff=True,
            diff_region=(10, 20, 100, 80),
        )
        self.assertEqual(res["orientation"], 1)
        self.assertAlmostEqual(res["frameDiff"], 0.012)
        sent_opt = dev_opt.s.sent[0].decode("ascii")
        self.assertTrue(sent_opt.startswith("33"))
        payload_opt = json.loads(base64.b64decode(sent_opt[2:-2]).decode("utf-8"))
        self.assertEqual(payload_opt["orientationMode"], "portrait_fast")
        self.assertIs(payload_opt["lazyConvert"], True)
        self.assertIs(payload_opt["includeFrameDiff"], True)
        self.assertEqual(payload_opt["diffRegion"], [10, 20, 100, 80])

        # Validation rejects invalid arguments.
        dev_bad = make_device([])
        for bad_kwargs in (
            {"orientation_mode": "landscape"},
            {"lazy_convert": 1},
            {"include_frame_diff": "yes"},
            {"diff_region": (1, 2, 3)},
        ):
            with self.subTest(bad_kwargs=bad_kwargs), self.assertRaises(ValueError):
                dev_bad.match_templates(["/tmp/a.png"], **bad_kwargs)


if __name__ == "__main__":
    unittest.main()
