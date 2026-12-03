"""Protocol and native contract tests for OpenCV worker template matching (frameId, items, cache, pyramid)."""
import base64
import contextlib
import io
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "zxtouch" / "python"))

from test_ax_elements import framed_response, make_device  # noqa: E402


class OpenCVTemplateMatchTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cv_src = (ROOT / "ocrworker" / "TemplateMatchCV.mm").read_text(encoding="utf-8")
        cls.worker_main = (ROOT / "ocrworker" / "main.mm").read_text(encoding="utf-8")
        cls.worker_mk = (ROOT / "ocrworker" / "Makefile").read_text(encoding="utf-8")
        cls.bridge = (ROOT / "pccontrol" / "PaddleOCRBridge.m").read_text(encoding="utf-8")
        cls.matcher = (ROOT / "pccontrol" / "MaskedTemplateMatch.mm").read_text(encoding="utf-8")
        cls.adv = (ROOT / "zxtouch" / "zxtouch" / "AdvancedTools.inc").read_text(encoding="utf-8")

    def test_client_frame_id_capture_slot_engine_and_invalidation(self):
        reply1 = {
            "matches": [{"index": 0, "x": 10, "y": 20, "width": 32, "height": 32, "scale": 1.0, "score": 0.98}],
            "count": 1,
            "width": 750,
            "height": 1334,
            "gray": False,
            "frameId": 1024,
            "engine": "opencv",
        }
        reply2 = dict(reply1, matches=[], count=0)
        dev = make_device([framed_response(reply1), framed_response(reply2)])
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            res1 = dev.match_templates(["/var/mobile/Library/ZXTouch/templates/a.png"], capture_slot="cur")
            self.assertEqual(dev._last_frame_id, 1024)
            res2 = dev.match_templates(
                ["/var/mobile/Library/ZXTouch/templates/b.png"],
                frame_id=res1["frameId"],
                engine="opencv",
            )
        self.assertEqual(res1["frameId"], 1024)
        self.assertEqual(res2["frameId"], 1024)
        self.assertIn("frameId=1024", buf.getvalue())

        sent1 = json.loads(base64.b64decode(dev.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        sent2 = json.loads(base64.b64decode(dev.s.sent[1].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertEqual(sent1["captureSlot"], "cur")
        self.assertEqual(sent2["frameId"], 1024)
        self.assertEqual(sent2["engine"], "opencv")

        dev.touch(1, 1, 100, 200)
        self.assertIsNone(dev._last_frame_id)

    def test_client_batch_items_payload_and_validation(self):
        reply = {
            "matches": [{"index": 1, "x": 50, "y": 60, "width": 40, "height": 40, "scale": 1.0, "score": 0.96}],
            "results": [
                {"index": 0, "matches": [], "count": 0},
                {"index": 1, "matches": [{"index": 1, "x": 50, "y": 60, "width": 40, "height": 40, "scale": 1.0, "score": 0.96}], "count": 1},
            ],
            "count": 1,
            "width": 750,
            "height": 1334,
            "gray": False,
            "frameId": 7,
            "engine": "opencv",
        }
        dev = make_device([framed_response(reply)])
        res = dev.match_templates(
            items=[
                {"template": "/tmp/a.png", "region": (0, 0, 300, 300), "threshold": 0.9, "gray": True},
                {"template": "/tmp/b.png", "region": (300, 0, 300, 300), "threshold": 0.85, "max_results": 5},
            ],
            frame_id=7,
        )
        self.assertEqual(res["results"][1]["count"], 1)
        sent = json.loads(base64.b64decode(dev.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertNotIn("templates", sent)
        self.assertEqual(len(sent["items"]), 2)
        self.assertEqual(sent["items"][0]["region"], [0, 0, 300, 300])
        self.assertIs(sent["items"][0]["gray"], True)
        self.assertEqual(sent["items"][1]["maxResults"], 5)
        self.assertEqual(sent["frameId"], 7)

    def test_client_rejects_invalid_opencv_params_before_sending(self):
        dev = make_device([])
        with self.assertRaisesRegex(ValueError, "frame_id"):
            dev.match_templates(["/tmp/a.png"], frame_id=0)
        with self.assertRaisesRegex(ValueError, "frame_id"):
            dev.match_templates(["/tmp/a.png"], frame_id=True)
        with self.assertRaisesRegex(ValueError, "capture_slot"):
            dev.match_templates(["/tmp/a.png"], capture_slot="other")
        with self.assertRaisesRegex(ValueError, "engine"):
            dev.match_templates(["/tmp/a.png"], engine="invalid")
        with self.assertRaisesRegex(ValueError, "items"):
            dev.match_templates(items=[])
        with self.assertRaisesRegex(ValueError, "item gray"):
            dev.match_templates(items=[{"template": "/tmp/a.png", "gray": "yes"}])
        self.assertEqual(dev.s.sent, [])

    def test_native_worker_and_bridge_contracts(self):
        self.assertIn("TemplateMatchCV.mm", self.worker_mk)
        self.assertIn('memcmp(bytes, "ZXTM", 4) == 0', self.worker_main)
        self.assertIn("ZXTemplateMatchCV", self.worker_main)
        self.assertIn('memcpy(header, "ZXTM", 4);', self.bridge)
        self.assertIn("matchTemplatesRequest:", self.bridge)
        self.assertIn("cv::TM_CCOEFF_NORMED", self.cv_src)
        self.assertIn("cv::TM_CCORR_NORMED", self.cv_src)
        self.assertIn("kColorMeanGuardDelta = 35.0", self.cv_src)
        self.assertIn("kMaxTemplateCacheEntries = 128", self.cv_src)
        self.assertIn("FRAME_EXPIRED", self.cv_src)
        self.assertIn("cv::INTER_AREA", self.cv_src)
        self.assertIn('NSString *engine = @"opencv";', self.matcher)
        self.assertIn('legacy_ssd', self.matcher)
        self.assertIn('parameters[@"engine"] = engineValue;', self.adv)
        self.assertIn('parameters[@"frameId"] = frameIdValue;', self.adv)
        self.assertIn('parameters[@"captureSlot"] = slotValue;', self.adv)


if __name__ == "__main__":
    unittest.main()
