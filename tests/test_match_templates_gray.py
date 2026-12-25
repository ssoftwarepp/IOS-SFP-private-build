"""Protocol and native contract tests for grayscale support in device.match_templates()."""
import base64
import contextlib
import io
import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "zxtouch" / "python"))

from test_ax_elements import framed_response, make_device  # noqa: E402


class MatchTemplatesGrayTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.matcher = (ROOT / "pccontrol" / "MaskedTemplateMatch.mm").read_text(encoding="utf-8")
        cls.adv = (ROOT / "zxtouch" / "zxtouch" / "AdvancedTools.inc").read_text(encoding="utf-8")
        cls.api_doc = (ROOT / "API_REFERENCE.md").read_text(encoding="utf-8")

    def test_default_omits_gray_and_gray_true_sets_payload(self):
        reply = {
            "matches": [{"index": 0, "x": 10, "y": 20, "width": 32, "height": 32, "scale": 1.0, "score": 0.96}],
            "count": 1,
            "width": 750,
            "height": 1334,
            "gray": False,
        }
        dev_default = make_device([framed_response(reply)])
        buf = io.StringIO()
        with patch.dict(os.environ, {"ZXTOUCH_TRACE_FLOW": "1"}), contextlib.redirect_stdout(buf):
            res = dev_default.match_templates(["/var/mobile/Library/ZXTouch/templates/btn.png"])
        self.assertEqual(res, reply)
        self.assertIn("templates=1 matches=1 gray=0", buf.getvalue())
        sent = dev_default.s.sent[0].decode("ascii")
        self.assertTrue(sent.startswith("33"))
        payload = json.loads(base64.b64decode(sent[2:-2]).decode("utf-8"))
        self.assertNotIn("gray", payload)

        gray_reply = dict(reply, gray=True)
        dev_gray = make_device([framed_response(gray_reply)])
        buf_gray = io.StringIO()
        with patch.dict(os.environ, {"ZXTOUCH_TRACE_FLOW": "1"}), contextlib.redirect_stdout(buf_gray):
            res_gray = dev_gray.match_templates(
                ["/var/mobile/Library/ZXTouch/templates/btn.png"],
                region=(0, 0, 400, 400),
                threshold=0.9,
                gray=True,
            )
        self.assertEqual(res_gray, gray_reply)
        self.assertIn("templates=1 matches=1 gray=1", buf_gray.getvalue())
        sent_gray = dev_gray.s.sent[0].decode("ascii")
        self.assertTrue(sent_gray.startswith("33"))
        payload_gray = json.loads(base64.b64decode(sent_gray[2:-2]).decode("utf-8"))
        self.assertIs(payload_gray["gray"], True)
        self.assertEqual(payload_gray["region"], [0, 0, 400, 400])
        self.assertEqual(payload_gray["threshold"], 0.9)

    def test_non_boolean_gray_rejected_before_sending(self):
        device = make_device([])
        for bad in (1, 0, "true", "false", None, [True]):
            with self.subTest(bad=bad):
                with self.assertRaisesRegex(ValueError, "gray"):
                    device.match_templates(["/var/mobile/Library/ZXTouch/templates/btn.png"], gray=bad)
        self.assertEqual(device.s.sent, [])

    def test_native_grayscale_and_alpha_mask_contracts(self):
        self.assertIn("static unsigned char *zxGray(const unsigned char *rgba, size_t count, BOOL unpremultiply)", self.matcher)
        self.assertIn("0.299 * r + 0.587 * g + 0.114 * b", self.matcher)
        self.assertIn('id grayValue = request[@"gray"];', self.matcher)
        self.assertIn('zxMatchError(@"gray must be boolean")', self.matcher)
        self.assertIn("unsigned char *screenGray = gray ? zxGray(screen, sw * sh, NO) : NULL;", self.matcher)
        self.assertIn("unsigned char *patternGray = gray ? zxGray(pattern, tw * th, YES) : NULL;", self.matcher)
        self.assertIn("double channels = gray ? 1.0 : 3.0;", self.matcher)
        self.assertIn("double budget = (1 - threshold) * (1 - threshold) * 255 * 255 * channels * active;", self.matcher)
        self.assertIn("double difference = (double)screenGray[target] - (double)patternGray[source];", self.matcher)
        self.assertIn('sqrt(squared / (channels * active)) / 255.0', self.matcher)
        self.assertIn("free(patternGray);", self.matcher)
        self.assertIn("free(screenGray);", self.matcher)
        self.assertIn('@"gray": @(gray)', self.matcher)
        self.assertIn('id grayValue = body[@"gray"];', self.adv)
        self.assertIn('parameters[@"gray"] = @([grayValue boolValue]);', self.adv)
        self.assertIn("gray=False", self.api_doc)
        self.assertIn("0.299R + 0.587G + 0.114B", self.api_doc)


if __name__ == "__main__":
    unittest.main()
