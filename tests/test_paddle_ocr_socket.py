"""Contracts and Python protocol tests for on-device PaddleOCR over TCP 6000 (task 49)."""
import base64
import contextlib
import io
import json
from pathlib import Path
import socket
import sys
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "zxtouch" / "python"))

from test_ax_elements import framed_response, make_device  # noqa: E402
from zxtouch import datahandler, tasktypes  # noqa: E402


class _TimeoutSocket:
    def __init__(self):
        self.sent = []
        self.closed = False
        self._timeout = None

    def gettimeout(self):
        return self._timeout

    def settimeout(self, value):
        self._timeout = value

    def sendall(self, data):
        self.sent.append(data)

    def recv(self, _size):
        raise socket.timeout("timed out")

    def close(self):
        self.closed = True


class PaddleOCRSocketTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.task_h = (ROOT / "pccontrol" / "Task.h").read_text(encoding="utf-8")
        cls.task_xm = (ROOT / "pccontrol" / "Task.xm").read_text(encoding="utf-8")
        cls.bridge_h = (ROOT / "pccontrol" / "PaddleOCRBridge.h").read_text(encoding="utf-8")
        cls.bridge_m = (ROOT / "pccontrol" / "PaddleOCRBridge.m").read_text(encoding="utf-8")
        cls.adv = (ROOT / "zxtouch" / "zxtouch" / "AdvancedTools.inc").read_text(encoding="utf-8")
        cls.readme = (ROOT / "readme.md").read_text(encoding="utf-8")
        cls.api_doc = (ROOT / "API_REFERENCE.md").read_text(encoding="utf-8")
        cls.v13_doc = (ROOT / "AX_PARAMS_AND_STABILITY_20261202.md").read_text(encoding="utf-8")

    def test_native_task49_and_bridge_contracts(self):
        self.assertEqual(tasktypes.TASK_PADDLE_OCR, 49)
        self.assertIn("#define TASK_PADDLE_OCR 49", self.task_h)
        self.assertIn('#import "PaddleOCRBridge.h"', self.task_xm)
        self.assertIn("static NSData *zxCaptureScreenPNGData(NSString **error)", self.task_xm)
        self.assertIn("else if (taskType == TASK_PADDLE_OCR)", self.task_xm)
        self.assertIn("recognizePNG:png region:region", self.task_xm)
        self.assertIn("minConfidence:minConfidence error:&failure", self.task_xm)
        self.assertIn("zxReplyJSON(result, writeStreamRef);", self.task_xm)
        self.assertIn("recognizePNG:(NSData *)png region:(NSArray<NSNumber *> *)region minConfidence:(double)minConfidence error:(NSString **)error;", self.bridge_h)
        self.assertIn("OCR_CONFIDENCE_INVALID", self.bridge_m)
        self.assertIn('@"min_confidence": @(minConfidence)', self.bridge_m)
        self.assertIn("minConfidence:minConfidence error:&failure", self.adv)

    def test_paddle_ocr_request_response_and_fragmented_stream(self):
        reply_obj = {
            "texts": [{"text": "立即领取", "x": 120, "y": 340, "width": 88, "height": 26, "confidence": 0.96}],
            "engine": "paddleocr",
            "provider": "CPUExecutionProvider",
            "worker_pid": 4321,
        }
        wire = framed_response(reply_obj)
        chunks = [wire[:11], wire[11:37], wire[37:], b"0;;pong\r\n"]
        device = make_device(chunks)
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            result = device.paddle_ocr((10, 20, 300, 400), min_confidence=0.55,
                                       screenshot="/var/mobile/Library/ZXTouch/templates/frame.png", timeout=20)
        self.assertEqual(result, reply_obj)
        self.assertIn("[hy_flow] paddle_ocr elapsedMs=", buf.getvalue())
        self.assertIn("texts=1 workerPid=4321", buf.getvalue())

        self.assertEqual(len(device.s.sent), 1)
        sent = device.s.sent[0].decode("ascii")
        self.assertTrue(sent.startswith("49"))
        self.assertTrue(sent.endswith("\r\n"))
        payload = json.loads(base64.b64decode(sent[2:-2]).decode("utf-8"))
        self.assertEqual(payload, {
            "region": [10, 20, 300, 400],
            "minConfidence": 0.55,
            "screenshot": "/var/mobile/Library/ZXTouch/templates/frame.png",
        })
        # Verify stream remains aligned for following command.
        self.assertEqual(device._recv_response(), (True, ["pong"]))

    def test_paddle_ocr_validation_and_error_paths(self):
        device = make_device([])
        for bad_region in ((1, 2, 3), (-1, 0, 10, 10), (0, 0, 10001, 10), (True, 0, 10, 10), (float("nan"), 0, 10, 10)):
            with self.subTest(bad_region=bad_region):
                with self.assertRaises(ValueError):
                    device.paddle_ocr(bad_region)
        for bad_conf in (-0.1, 1.1, True, float("inf")):
            with self.subTest(bad_conf=bad_conf):
                with self.assertRaises(ValueError):
                    device.paddle_ocr(min_confidence=bad_conf)
        for bad_shot in ("", "relative.png", 123):
            with self.subTest(bad_shot=bad_shot):
                with self.assertRaises(ValueError):
                    device.paddle_ocr(screenshot=bad_shot)
        self.assertEqual(device.s.sent, [])

        err_dev = make_device([b"-1;;OCR_BUSY: worker request in progress\r\n"])
        with self.assertRaisesRegex(RuntimeError, "OCR_BUSY"):
            err_dev.paddle_ocr()

        timeout_dev = make_device([])
        timeout_dev.s = _TimeoutSocket()
        with self.assertRaises(TimeoutError):
            timeout_dev.paddle_ocr(timeout=0.05)
        self.assertTrue(timeout_dev.s.closed)

    def test_ocr_engine_switch_preserves_vision_and_supports_paddleocr(self):
        reply_obj = {
            "texts": [{"text": "签到", "x": 50, "y": 60, "width": 40, "height": 20, "confidence": 0.91}],
            "engine": "paddleocr",
            "provider": "CPUExecutionProvider",
            "worker_pid": 99,
        }
        dev = make_device([framed_response(reply_obj)])
        ok, texts = dev.ocr((0, 0, 0, 0), engine="paddleocr", min_confidence=0.4)
        self.assertTrue(ok)
        self.assertEqual(texts, reply_obj["texts"])

        err_dev = make_device([b"-1;;OCR_WORKER_MISSING: executable not installed\r\n"])
        ok, detail = err_dev.ocr((0, 0, 0, 0), engine="paddleocr")
        self.assertFalse(ok)
        self.assertIn("OCR_WORKER_MISSING", detail)

        # Default engine="vision" keeps task 27 wire format intact.
        vis_dev = make_device([b"0;;hello,,1,,2,,3,,4\r\n"])
        ok, items = vis_dev.ocr((0, 0, 100, 100))
        self.assertTrue(ok)
        self.assertEqual(items, [{"text": "hello", "x": "1", "y": "2", "width": "3", "height": "4"}])
        self.assertEqual(vis_dev.s.sent, [datahandler.format_socket_data(
            tasktypes.TASK_TEXT_RECOGNIZER, 1, "0,,0,,100,,100", "", "", 0, "", 0, "")])

        with self.assertRaisesRegex(ValueError, "engine"):
            vis_dev.ocr((0, 0, 100, 100), engine="unknown")

    def test_docs_document_task49_and_paddle_ocr(self):
        for doc in (self.readme, self.api_doc, self.v13_doc):
            self.assertIn("TASK_PADDLE_OCR", doc)
            self.assertIn("paddle_ocr", doc)


if __name__ == "__main__":
    unittest.main()
