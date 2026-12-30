"""Protocol and native contract tests for OpenCV worker template matching (frameId, items, cache, pyramid)."""
import base64
import contextlib
import io
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "iossfp" / "python"))

from test_ax_elements import framed_response, make_device  # noqa: E402


class OpenCVTemplateMatchTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cv_src = (ROOT / "ocrworker" / "TemplateMatchCV.mm").read_text(encoding="utf-8")
        cls.worker_main = (ROOT / "ocrworker" / "main.mm").read_text(encoding="utf-8")
        cls.worker_mk = (ROOT / "ocrworker" / "Makefile").read_text(encoding="utf-8")
        cls.bridge = (ROOT / "pccontrol" / "PaddleOCRBridge.m").read_text(encoding="utf-8")
        cls.matcher = (ROOT / "pccontrol" / "MaskedTemplateMatch.mm").read_text(encoding="utf-8")
        cls.adv = (ROOT / "app" / "iossfp" / "AdvancedTools.inc").read_text(encoding="utf-8")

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
        import os
        from unittest.mock import patch
        dev = make_device([framed_response(reply1), framed_response(reply2)])
        buf = io.StringIO()
        with patch.dict(os.environ, {"IOSSFP_TRACE_FLOW": "1"}), contextlib.redirect_stdout(buf):
            res1 = dev.match_templates(["/var/mobile/Library/IOS-SFP/templates/a.png"], capture_slot="cur")
            self.assertEqual(dev._last_frame_id, 1024)
            res2 = dev.match_templates(
                ["/var/mobile/Library/IOS-SFP/templates/b.png"],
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
        self.assertIn("kMinMaskedCcoeffStddev = 2.0", self.cv_src)
        self.assertIn("kMaxTemplateCacheEntries = 128", self.cv_src)
        frame_store_src = (ROOT / "ocrworker" / "ZXSharedFrameStore.mm").read_text(encoding="utf-8")
        self.assertIn("FRAME_EXPIRED", self.cv_src + frame_store_src)
        self.assertIn("cv::INTER_AREA", self.cv_src)
        self.assertIn("!tpl.has_alpha &&", self.cv_src)
        self.assertIn("if (!entry.has_alpha && !entry.binary_bright && tw >= 24 && th >= 24)", self.cv_src)
        self.assertIn("cv::matchTemplate(*srcPtr, pat, res, cv::TM_CCOEFF_NORMED, tpl.mask_1x);", self.cv_src)
        self.assertIn("passGrayMeanGuard", self.cv_src)
        self.assertIn("resizeWithAlphaMask", self.cv_src)
        self.assertIn('NSString *engine = @"opencv";', self.matcher)
        self.assertIn('legacy_ssd', self.matcher)
        self.assertIn('parameters[@"engine"] = engineValue;', self.adv)
        self.assertIn('parameters[@"frameId"] = frameIdValue;', self.adv)
        self.assertIn('parameters[@"captureSlot"] = slotValue;', self.adv)

    def test_alpha_template_exact_masked_matching_and_white_bg_guard(self):
        try:
            import cv2
            import numpy as np
        except ImportError:
            self.skipTest("opencv-python/numpy unavailable")

        # Reproduce 525x60 template with ~53% transparent pixels on 554x1236 white ROI.
        h, w = 1236, 554
        th, tw = 60, 525
        white_bg = np.full((h, w, 3), 248, dtype=np.uint8)
        cv2.line(white_bg, (0, 200), (w, 200), (235, 235, 235), 1)
        cv2.line(white_bg, (0, 400), (w, 400), (235, 235, 235), 1)

        tpl_bgr = np.zeros((th, tw, 3), dtype=np.uint8)
        mask = np.zeros((th, tw), dtype=np.uint8)
        cv2.rectangle(mask, (10, 8), (210, 52), 255, -1)
        cv2.rectangle(mask, (345, 12), (510, 48), 255, -1)
        cv2.rectangle(tpl_bgr, (10, 8), (210, 52), (240, 240, 240), -1)
        cv2.putText(tpl_bgr, "TASK DONE", (20, 40), cv2.FONT_HERSHEY_SIMPLEX, 0.85, (50, 50, 50), 2)
        cv2.rectangle(tpl_bgr, (345, 12), (510, 48), (60, 180, 255), -1)
        cv2.putText(tpl_bgr, "OK", (405, 40), cv2.FONT_HERSHEY_SIMPLEX, 0.85, (255, 255, 255), 2)

        pos_bg = white_bg.copy()
        pos_bg[500:500 + th, 15:15 + tw][mask == 255] = tpl_bgr[mask == 255]
        tpl_gray = cv2.cvtColor(tpl_bgr, cv2.COLOR_BGR2GRAY)
        pos_gray = cv2.cvtColor(pos_bg, cv2.COLOR_BGR2GRAY)
        white_gray = cv2.cvtColor(white_bg, cv2.COLOR_BGR2GRAY)

        # Confirm unmasked coarse pyramid reproduces the bug (<0.55).
        coarse_res = cv2.matchTemplate(
            cv2.resize(pos_gray, (w // 2, h // 2), interpolation=cv2.INTER_AREA),
            cv2.resize(tpl_gray, (tw // 2, th // 2), interpolation=cv2.INTER_AREA),
            cv2.TM_CCOEFF_NORMED,
        )
        self.assertLess(float(coarse_res.max()), 0.55)

        # Exact masked TM_CCOEFF_NORMED hits exact location in both gray and color modes,
        # and rejects targetless white background.
        for src_pos, src_neg, pat in ((pos_gray, white_gray, tpl_gray), (pos_bg, white_bg, tpl_bgr)):
            r_pos = cv2.matchTemplate(src_pos, pat, cv2.TM_CCOEFF_NORMED, mask=mask)
            pos_clean = np.where(np.isfinite(r_pos), r_pos, -1.0)
            py, px = divmod(int(np.argmax(pos_clean)), pos_clean.shape[1])
            self.assertEqual((px, py), (15, 500))
            self.assertGreater(float(pos_clean[py, px]), 0.99)

            r_neg = cv2.matchTemplate(src_neg, pat, cv2.TM_CCOEFF_NORMED, mask=mask)
            neg_clean = np.where(np.isfinite(r_neg), r_neg, -1.0)
            self.assertLess(float(neg_clean.max()), 0.30)

        # Flat uniform-color cutout (stddev == 0) uses TM_CCORR_NORMED + mean guard.
        flat_gray = np.zeros((th, tw), dtype=np.uint8)
        flat_mask = np.zeros((th, tw), dtype=np.uint8)
        cv2.putText(flat_mask, "DONE", (30, 42), cv2.FONT_HERSHEY_SIMPLEX, 1.0, 255, 3)
        cv2.putText(flat_gray, "DONE", (30, 42), cv2.FONT_HERSHEY_SIMPLEX, 1.0, 40, 3)
        _, flat_std = cv2.meanStdDev(flat_gray, mask=flat_mask)
        self.assertLessEqual(float(flat_std[0, 0]), 2.0)
        tpl_mean = float(cv2.mean(flat_gray, flat_mask)[0])
        neg_patch_mean = float(cv2.mean(white_gray[0:th, 0:tw], flat_mask)[0])
        self.assertGreater(abs(neg_patch_mean - tpl_mean), 35.0)

        # Normalized alpha-aware resize avoids black-edge bleed on scale != 1.0.
        scale = 0.8
        sw, sh = round(tw * scale), round(th * scale)
        mf = (mask == 255).astype(np.float32)
        s_wbgr = cv2.resize(tpl_bgr.astype(np.float32) * mf[:, :, None], (sw, sh), interpolation=cv2.INTER_AREA)
        s_mf = cv2.resize(mf, (sw, sh), interpolation=cv2.INTER_AREA)
        norm_mask = np.where(s_mf >= 0.5, 255, 0).astype(np.uint8)
        norm_bgr = np.clip(np.round(s_wbgr / np.where(s_mf > 1e-6, s_mf, 1.0)[:, :, None]), 0, 255).astype(np.uint8)
        norm_bgr[norm_mask == 0] = 0
        scaled_pos = cv2.resize(pos_bg, (round(w * scale), round(h * scale)), interpolation=cv2.INTER_AREA)
        r_scaled = cv2.matchTemplate(scaled_pos, norm_bgr, cv2.TM_CCOEFF_NORMED, mask=norm_mask)
        self.assertGreater(float(np.nanmax(r_scaled)), 0.99)


if __name__ == "__main__":
    unittest.main()
