import base64
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout/usr/share/iossfp/python"))

from iossfp import tasktypes  # noqa: E402
from iossfp.client import iossfp  # noqa: E402


class FakeSocket:
    def __init__(self, replies):
        self.replies = list(replies)
        self.sent = []
        self._timeout = 10.0

    def gettimeout(self):
        return self._timeout

    def settimeout(self, value):
        self._timeout = value

    def sendall(self, data):
        self.sent.append(data)

    def send(self, data):
        self.sent.append(data)

    def recv(self, count):
        chunk = self.replies.pop(0)
        if len(chunk) > count:
            self.replies.insert(0, chunk[count:])
        return chunk[:count]

    def close(self):
        pass


def framed_json(obj):
    raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
    return b"0;;application/json;;" + str(len(raw)).encode("ascii") + b"\r\n" + raw


def make_client(replies):
    dev = iossfp.__new__(iossfp)
    dev.s = FakeSocket(replies)
    dev._recv_buffer = bytearray()
    dev._last_frame_id = None
    return dev


def decode_task_json(packet, expected_task):
    prefix = str(expected_task).encode("ascii")
    assert packet.startswith(prefix) and packet.endswith(b"\r\n")
    return json.loads(base64.b64decode(packet[len(prefix):-2]).decode("utf-8"))


class V32UpgradesTests(unittest.TestCase):
    def test_paddle_ocr_v32_fast_options_and_binary_cache(self):
        dev = make_client([framed_json({
            "ok": True,
            "texts": [{"text": "上阵蔡文姬", "x": 1110, "y": 20, "width": 80, "height": 18, "confidence": 0.99}],
            "cacheHit": True,
            "cacheHammingRatio": 0.004,
            "frameId": 88,
            "orientation": 3,
        })])
        res = dev.paddle_ocr(
            (1105, 16, 155, 50),
            rec_only=True,
            rec_trim_mode="bright_binary",
            rec_bright_thresh=145,
            rec_trim_pad=4,
            rec_min_fg_ratio=0.01,
            rec_fallback_to_det=True,
            rec_fallback_confidence=0.8,
            min_rec_width=160,
            max_det_side=480,
            max_det_upscale=1.5,
            skip_if_blank=True,
            blank_std_thresh=7.5,
            binary_cache_group="lingbao_text",
            binary_cache_thresh=150,
            binary_cache_max_hamming_ratio=0.025,
            binary_cache_min_confidence=0.88,
            binary_cache_capacity=64,
            binary_cache_ttl_ms=60000,
        )
        self.assertTrue(res["cacheHit"])
        payload = decode_task_json(dev.s.sent[0], tasktypes.TASK_PADDLE_OCR)
        self.assertEqual(payload["recOnly"], True)
        self.assertEqual(payload["recTrimMode"], "bright_binary")
        self.assertEqual(payload["recBrightThresh"], 145)
        self.assertEqual(payload["recFallbackToDet"], True)
        self.assertEqual(payload["minRecWidth"], 160)
        self.assertEqual(payload["maxDetSide"], 480)
        self.assertEqual(payload["maxDetUpscale"], 1.5)
        self.assertEqual(payload["skipIfBlank"], True)
        self.assertEqual(payload["binaryCacheGroup"], "lingbao_text")
        self.assertEqual(payload["binaryCacheCapacity"], 64)

        with self.assertRaises(ValueError):
            dev.paddle_ocr((0, 0, 100, 50), min_rec_width=64)
        with self.assertRaises(ValueError):
            dev.paddle_ocr((0, 0, 100, 50), binary_cache_max_hamming_ratio=0.5)
        with self.assertRaises(ValueError):
            dev.paddle_ocr((0, 0, 100, 50), rec_trim_mode="invalid")

    def test_perform_drag_waypoints_validation_and_wire(self):
        dev = make_client([framed_json({
            "ok": True,
            "action": "drag",
            "orientation": 3,
            "waypointCount": 3,
            "start": [79, 1054],
            "end": [89, 1262],
            "elapsedMs": 620.0,
        })])
        res = dev.perform_drag(
            waypoints=[[1054, 670], [1054, 440], [1262, 660]],
            orientation=3,
            hold_before_ms=180,
            duration_ms=540,
            hold_after_ms=200,
            steps=20,
        )
        self.assertEqual(res["waypointCount"], 3)
        payload = decode_task_json(dev.s.sent[0], tasktypes.TASK_PERFORM_GESTURE)
        self.assertEqual(payload["waypoints"], [[1054, 670], [1054, 440], [1262, 660]])
        self.assertNotIn("x1", payload)

        with self.assertRaises(ValueError):
            dev.perform_drag(waypoints=[[10, 20]])
        with self.assertRaises(ValueError):
            dev.perform_drag(waypoints=[[i, i] for i in range(9)])

    def test_wait_region_change_and_binary_region_diff(self):
        dev = make_client([
            framed_json({"ok": True, "mode": "wait_region_change", "changed": True, "elapsedMs": 920.5, "checks": 3, "changedRatio": 0.08, "frameId": 51}),
            framed_json({"ok": True, "mode": "region_diff", "hasComparison": True, "changedRatio": 0.002, "stable": True}),
        ])
        wres = dev.wait_region_change(
            (1105, 16, 155, 50),
            interval_ms=300,
            timeout_ms=10000,
            pixel_threshold=24,
            changed_ratio_threshold=0.03,
            binary_thresh=150,
        )
        self.assertTrue(wres["changed"])
        self.assertEqual(wres["frameId"], 51)
        wpay = decode_task_json(dev.s.sent[0], tasktypes.TASK_COLOR_ANALYZE)
        self.assertEqual(wpay["mode"], "wait_region_change")
        self.assertEqual(wpay["binaryThresh"], 150)
        self.assertEqual(wpay["intervalMs"], 300.0)

        dres = dev.region_diff((1105, 16, 155, 50), binary_thresh=150)
        self.assertTrue(dres["stable"])
        dpay = decode_task_json(dev.s.sent[1], tasktypes.TASK_COLOR_ANALYZE)
        self.assertEqual(dpay["binaryThresh"], 150)

        with self.assertRaises(ValueError):
            dev.wait_region_change((0, 0, 100, 50), interval_ms=10)
        with self.assertRaises(ValueError):
            dev.wait_region_change((0, 0, 100, 50), timeout_ms=90000)

    def test_match_templates_binary_bright_and_worker_config_and_play_skip(self):
        dev = make_client([
            framed_json({"matches": [], "count": 0, "frameId": 12}),
            framed_json({"ok": True, "ocrThreads": 1, "nice": 10, "maxMemoryMb": 320}),
            framed_json({"ok": True, "evictedTemplates": 2, "ocrCacheEntries": 0}),
            b"0\r\n",
        ])
        dev.match_templates(
            items=[{"template": "/tmp/btn.png", "preprocess": "binary_bright", "binary_thresh": 155}],
            preprocess="binary_bright",
            binary_thresh=155,
        )
        mpay = decode_task_json(dev.s.sent[0], tasktypes.TASK_MASKED_TEMPLATE_MATCH)
        self.assertEqual(mpay["preprocess"], "binary_bright")
        self.assertEqual(mpay["binaryThresh"], 155)
        self.assertEqual(mpay["items"][0]["preprocess"], "binary_bright")
        self.assertEqual(mpay["items"][0]["binaryThresh"], 155)

        ok, cfg = dev.set_worker_config(ocr_threads=1, nice=10, max_memory_mb=320)
        self.assertTrue(ok)
        self.assertEqual(cfg["ocrThreads"], 1)
        cpay = decode_task_json(dev.s.sent[1], tasktypes.TASK_DEVICE_CONTROL)
        self.assertEqual(cpay, {"action": "set_worker_config", "ocrThreads": 1, "nice": 10, "maxMemoryMb": 320})

        ok, trim = dev.trim_worker_memory(clear_ocr_cache=True)
        self.assertTrue(ok)
        tpay = decode_task_json(dev.s.sent[2], tasktypes.TASK_DEVICE_CONTROL)
        self.assertTrue(tpay["clearOcrCache"])

        ok, _ = dev.play_script("/var/mobile/Library/IOS-SFP/scripts/demo.bdl", skip_settings=True)
        self.assertTrue(ok)
        self.assertIn(b"skipSettings=1", dev.s.sent[3])

        with self.assertRaises(ValueError):
            dev.set_worker_config()
        with self.assertRaises(ValueError):
            dev.set_worker_config(ocr_threads=8)
        with self.assertRaises(ValueError):
            dev.set_worker_config(nice=25)

    def test_native_v32_contracts(self):
        store = (ROOT / "ocrworker/ZXSharedFrameStore.mm").read_text(encoding="utf-8")
        self.assertIn("zxLogicalToPhysicalRect", store)
        self.assertIn("zxReadPixelRGB", store)
        self.assertIn("next.phys_raw_4ch = rawMat.clone();", store)

        color = (ROOT / "ocrworker/ColorAnalyzeCV.mm").read_text(encoding="utf-8")
        for token in ("parseHsvRanges", "adaptiveContrast", "excludeRects", "cv::boxFilter", "binaryThresh", "matchColorRules"):
            self.assertIn(token, color)

        ocr = (ROOT / "ocrworker/PaddleOCR.mm").read_text(encoding="utf-8")
        for token in ("resolveDefaultOcrThreads", "maxDetUpscale", "recOnly", "minRecWidth", "skipIfBlank", "binaryCacheGroup", "hammingRatio", "cv::copyMakeBorder"):
            self.assertIn(token, ocr)

        worker_main = (ROOT / "ocrworker/main.mm").read_text(encoding="utf-8")
        for token in ("setpriority(PRIO_PROCESS, 0,", "QOS_CLASS_UTILITY", "waitHeaderWithIdleTrim", "worker_config", "ocrCacheHits"):
            self.assertIn(token, worker_main)

        screen = (ROOT / "pccontrol/Screen.xm").read_text(encoding="utf-8")
        matcher = (ROOT / "pccontrol/MaskedTemplateMatch.mm").read_text(encoding="utf-8")
        self.assertIn("vImageRotate90_ARGB8888", screen + matcher)
        self.assertIn("createOrientedCGImageFromCGImage:", screen)

        popup = (ROOT / "pccontrol/Popup.xm").read_text(encoding="utf-8")
        for token in ("_panelView", "_backdropBtn", "[Screen getScreenOrientation]", "CGAffineTransformMakeRotation"):
            self.assertIn(token, popup)

        player = (ROOT / "pccontrol/ScriptPlayer.xm").read_text(encoding="utf-8")
        self.assertIn("kill(-processGroup, SIGTERM)", player)
        self.assertIn("kill(-processGroup, SIGKILL)", player)

        touch = (ROOT / "pccontrol/Touch.xm").read_text(encoding="utf-8")
        self.assertIn('request[@"waypoints"]', touch)
        self.assertIn("waypointCount", touch)

        matcher = (ROOT / "pccontrol/MaskedTemplateMatch.mm").read_text(encoding="utf-8")
        self.assertIn("zxWaitRegionChange", matcher)
        self.assertIn("zxSocketCurrentRequestClosedCheck()", matcher)


if __name__ == "__main__":
    unittest.main()
