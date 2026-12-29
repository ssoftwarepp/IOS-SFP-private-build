"""Contracts and Python SDK tests for Task 53 (ColorAnalyzeCV) and Task 49 zero-copy frameId reuse."""
import base64
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "iossfp" / "python"))

from test_ax_elements import framed_response, make_device  # noqa: E402
from iossfp import tasktypes  # noqa: E402


class ColorAnalyzeAndZeroCopyOCRTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.task_h = (ROOT / "pccontrol" / "Task.h").read_text(encoding="utf-8")
        cls.task_xm = (ROOT / "pccontrol" / "Task.xm").read_text(encoding="utf-8")
        cls.bridge_h = (ROOT / "pccontrol" / "PaddleOCRBridge.h").read_text(encoding="utf-8")
        cls.bridge_m = (ROOT / "pccontrol" / "PaddleOCRBridge.m").read_text(encoding="utf-8")
        cls.match_mm = (ROOT / "pccontrol" / "MaskedTemplateMatch.mm").read_text(encoding="utf-8")
        cls.worker_make = (ROOT / "ocrworker" / "Makefile").read_text(encoding="utf-8")
        cls.worker_main = (ROOT / "ocrworker" / "main.mm").read_text(encoding="utf-8")
        cls.frame_store = (ROOT / "ocrworker" / "ZXSharedFrameStore.mm").read_text(encoding="utf-8")
        cls.color_cv = (ROOT / "ocrworker" / "ColorAnalyzeCV.mm").read_text(encoding="utf-8")
        cls.paddle_mm = (ROOT / "ocrworker" / "PaddleOCR.mm").read_text(encoding="utf-8")

    def test_native_contracts_for_shared_frame_store_task49_and_task53(self):
        self.assertEqual(tasktypes.TASK_COLOR_ANALYZE, 53)
        self.assertIn("#define TASK_COLOR_ANALYZE 53", self.task_h)
        self.assertIn("else if (taskType == TASK_COLOR_ANALYZE)", self.task_xm)
        self.assertIn('zxSharedFrameWorkerQuery(wireRequest, @"paddle_ocr", 30.0, &workerError)', self.task_xm)
        self.assertIn('zxSharedFrameWorkerQuery(request, @"color_analyze", 15.0, &workerError)', self.task_xm)
        self.assertIn("ZXSharedFrameStore.mm", self.worker_make)
        self.assertIn("ColorAnalyzeCV.mm", self.worker_make)
        self.assertIn("ZXSharedFrameStore *frameStore", self.worker_main)
        self.assertIn('[action isEqualToString:@"color_analyze"]', self.worker_main)
        self.assertIn('[action isEqualToString:@"paddle_ocr"]', self.worker_main)
        self.assertIn("FRAME_EXPIRED", self.frame_store)
        for mode in ("points", "multi_color", "blobs", "v_edges", "ring", "grid_stats", "region_diff"):
            self.assertIn(f'@"{mode}"', self.color_cv)
        # Wide-line auto scaling instead of hard abort on >2048px
        self.assertIn("maxLineWidth", self.paddle_mm)
        self.assertNotIn("text line too wide (2048 normalized pixels)", self.paddle_mm)
        # Fast stat-guarded checksum verification
        self.assertIn("_verifiedFiles", self.paddle_mm)
        self.assertIn("st_mtimespec", self.paddle_mm)

    def test_paddle_ocr_zero_copy_payload_options(self):
        reply_obj = {
            "ok": True,
            "frameId": 1043,
            "orientation": 3,
            "elapsedMs": 142.5,
            "worker_pid": 7843,
            "texts": [{"text": "上阵蔡文姬", "x": 1147, "y": 95, "width": 73, "height": 14, "confidence": 0.994}],
        }
        dev = make_device([framed_response(reply_obj)])
        res = dev.paddle_ocr(
            (1110, 78, 155, 50),
            min_confidence=0.35,
            frame_id=1042,
            capture_slot="cur",
            orientation_mode="auto",
            max_line_width=2048,
            skip_oversized_lines=True,
        )
        self.assertEqual(res["frameId"], 1043)
        sent = dev.s.sent[0].decode("ascii")
        self.assertTrue(sent.startswith("49"))
        payload = json.loads(base64.b64decode(sent[2:-2]).decode("utf-8"))
        self.assertEqual(payload, {
            "region": [1110, 78, 155, 50],
            "minConfidence": 0.35,
            "frameId": 1042,
            "captureSlot": "cur",
            "orientationMode": "auto",
            "maxLineWidth": 2048,
            "skipOversizedLines": True,
        })

    def test_paddle_ocr_option_validation(self):
        dev = make_device([])
        with self.assertRaises(ValueError):
            dev.paddle_ocr(frame_id=0)
        with self.assertRaises(ValueError):
            dev.paddle_ocr(capture_slot="next")
        with self.assertRaises(ValueError):
            dev.paddle_ocr(orientation_mode="sideways")
        with self.assertRaises(ValueError):
            dev.paddle_ocr(max_line_width=100)
        self.assertEqual(dev.s.sent, [])

    def test_analyze_color_regions_and_helpers_wire_format(self):
        # 1) pick_colors_batch
        pts_reply = {
            "ok": True, "frameId": 1043, "orientation": 3, "allMatched": True,
            "points": [
                {"x": 100, "y": 565, "r": 210, "g": 215, "b": 248, "matched": True},
                {"x": 1236, "y": 658, "r": 238, "g": 241, "b": 254, "matched": True},
            ],
        }
        dev = make_device([framed_response(pts_reply)])
        out = dev.pick_colors_batch(
            [{"x": 100, "y": 565}, {"x": 1236, "y": 658, "rgb": [240, 242, 255], "tol": 25}],
            frame_id=1043,
        )
        self.assertTrue(out["allMatched"])
        sent = dev.s.sent[0].decode("ascii")
        self.assertTrue(sent.startswith("53"))
        payload = json.loads(base64.b64decode(sent[2:-2]).decode("utf-8"))
        self.assertEqual(payload["mode"], "points")
        self.assertEqual(payload["frameId"], 1043)
        self.assertEqual(len(payload["points"]), 2)

        # 2) find_multi_color
        mc_reply = {"ok": True, "frameId": 1044, "mode": "multi_color", "matches": [{"x": 500, "y": 300}], "count": 1}
        dev2 = make_device([framed_response(mc_reply)])
        out2 = dev2.find_multi_color(
            [255, 220, 40],
            [{"dx": 10, "dy": 0, "rgb": [255, 255, 255], "tol": 15}],
            region=(100, 100, 500, 500),
            tol=20,
            step=2,
        )
        self.assertEqual(out2["count"], 1)
        p2 = json.loads(base64.b64decode(dev2.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertEqual(p2["mode"], "multi_color")
        self.assertEqual(p2["firstRgb"], [255, 220, 40])
        self.assertEqual(p2["step"], 2)

        # 3) region_diff
        rd_reply = {"ok": True, "frameId": 1045, "mode": "region_diff", "hasComparison": True, "changedRatio": 0.002, "stable": True}
        dev3 = make_device([framed_response(rd_reply)])
        out3 = dev3.region_diff((50, 850, 650, 80), compare_frame_id=1044, pixel_threshold=15, stable_threshold=0.01)
        self.assertTrue(out3["stable"])
        p3 = json.loads(base64.b64decode(dev3.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertEqual(p3["compareFrameId"], 1044)
        self.assertEqual(p3["pixelThreshold"], 15)

        # 4) batch items on same frame
        batch_reply = {"ok": True, "frameId": 1046, "results": [{"mode": "blobs", "matches": []}, {"mode": "v_edges", "matches": []}]}
        dev4 = make_device([framed_response(batch_reply)])
        out4 = dev4.analyze_color_regions(
            items=[{"mode": "blobs", "region": [0, 0, 200, 200]}, {"mode": "v_edges", "region": [200, 595, 950, 152]}],
            include_frame_diff=True,
        )
        self.assertEqual(len(out4["results"]), 2)
        p4 = json.loads(base64.b64decode(dev4.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertTrue(p4["includeFrameDiff"])
        self.assertEqual(len(p4["items"]), 2)

    def test_analyze_color_regions_validation(self):
        dev = make_device([])
        with self.assertRaises(ValueError):
            dev.analyze_color_regions(mode="unknown_mode")
        with self.assertRaises(ValueError):
            dev.analyze_color_regions(items=[])
        with self.assertRaises(ValueError):
            dev.analyze_color_regions(items=[{"mode": "points"}] * 17)
        with self.assertRaises(ValueError):
            dev.pick_colors_batch([])
        with self.assertRaises(ValueError):
            dev.find_multi_color([255, 0])
        self.assertEqual(dev.s.sent, [])


if __name__ == "__main__":
    unittest.main()
