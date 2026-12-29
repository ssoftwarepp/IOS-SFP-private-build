"""Contracts and Python SDK tests for Task 54 (atomic C-side gestures & HID queue serialization)."""
import base64
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "iossfp" / "python"))

from test_ax_elements import framed_response, make_device  # noqa: E402
from iossfp import tasktypes  # noqa: E402


class PerformGestureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.task_h = (ROOT / "pccontrol" / "Task.h").read_text(encoding="utf-8")
        cls.task_xm = (ROOT / "pccontrol" / "Task.xm").read_text(encoding="utf-8")
        cls.touch_h = (ROOT / "pccontrol" / "Touch.h").read_text(encoding="utf-8")
        cls.touch_xm = (ROOT / "pccontrol" / "Touch.xm").read_text(encoding="utf-8")

    def test_native_gesture_contracts_and_hid_serialization(self):
        self.assertEqual(tasktypes.TASK_PERFORM_GESTURE, 54)
        self.assertIn("#define TASK_PERFORM_GESTURE 54", self.task_h)
        self.assertIn("else if (taskType == TASK_PERFORM_GESTURE)", self.task_xm)
        self.assertIn("zxPerformGestureRequest(request, &failure)", self.task_xm)
        self.assertIn("zxPerformGestureRequest", self.touch_h)
        self.assertIn("com.iossfp.springboard.touch-dispatch", self.touch_xm)
        self.assertIn("zxMapOrientedCoordinate", self.touch_xm)
        self.assertIn("zxBlackoutBeginInput()", self.touch_xm)
        self.assertIn("zxBlackoutEndInput()", self.touch_xm)
        self.assertIn("@finally", self.touch_xm)
        self.assertIn("TOUCH_UP", self.touch_xm)

    def test_perform_drag_tap_swipe_long_press_wire_format(self):
        drag_reply = {"ok": True, "action": "drag", "orientation": 3, "elapsedMs": 642.1, "start": [79, 906], "end": [299, 695]}
        dev = make_device([framed_response(drag_reply)])
        res = dev.perform_drag(906, 670, 695, 450, hold_before_ms=120, duration_ms=420, hold_after_ms=100,
                               steps=12, curve="ease_out", orientation="auto", jitter_px=2)
        self.assertEqual(res["start"], [79, 906])
        sent = dev.s.sent[0].decode("ascii")
        self.assertTrue(sent.startswith("54"))
        payload = json.loads(base64.b64decode(sent[2:-2]).decode("utf-8"))
        self.assertEqual(payload, {
            "action": "drag",
            "orientation": "auto",
            "fingerIndex": 1,
            "jitterPx": 2,
            "x1": 906, "y1": 670, "x2": 695, "y2": 450,
            "holdBeforeMs": 120, "durationMs": 420, "holdAfterMs": 100,
            "steps": 12, "curve": "ease_out",
        })

        tap_reply = {"ok": True, "action": "tap", "orientation": 3, "elapsedMs": 52.0, "start": [711, 914], "end": [711, 914]}
        dev2 = make_device([framed_response(tap_reply)])
        res2 = dev2.perform_tap(914, 38, hold_ms=50, orientation=3)
        self.assertEqual(res2["start"], [711, 914])
        p2 = json.loads(base64.b64decode(dev2.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertEqual(p2["action"], "tap")
        self.assertEqual(p2["orientation"], 3)

        lp_reply = {"ok": True, "action": "long_press", "orientation": 1, "elapsedMs": 605.0, "start": [300, 400], "end": [300, 400]}
        dev3 = make_device([framed_response(lp_reply)])
        dev3.perform_long_press(300, 400, duration_ms=600, orientation="raw")
        p3 = json.loads(base64.b64decode(dev3.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertEqual(p3["action"], "long_press")
        self.assertEqual(p3["durationMs"], 600)

        sw_reply = {"ok": True, "action": "swipe", "orientation": 1, "elapsedMs": 255.0, "start": [600, 700], "end": [120, 700]}
        dev4 = make_device([framed_response(sw_reply)])
        dev4.perform_swipe(600, 700, 120, 700, duration_ms=250, steps=10, curve="ease_out")
        p4 = json.loads(base64.b64decode(dev4.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertEqual(p4["action"], "swipe")
        self.assertEqual(p4["curve"], "ease_out")

    def test_perform_gesture_validation(self):
        dev = make_device([])
        with self.assertRaises(ValueError):
            dev.perform_gesture("pinch")
        with self.assertRaises(ValueError):
            dev.perform_drag(0, 0, 100, 100, hold_before_ms=10000, duration_ms=6000)
        with self.assertRaises(ValueError):
            dev.perform_drag(0, 0, 100, 100, steps=1)
        with self.assertRaises(ValueError):
            dev.perform_drag(0, 0, 100, 100, curve="bezier")
        with self.assertRaises(ValueError):
            dev.perform_tap(10, 20, orientation=5)
        with self.assertRaises(ValueError):
            dev.perform_tap(10, 20, finger_index=0)
        with self.assertRaises(ValueError):
            dev.perform_tap(10, 20, jitter_px=25)
        self.assertEqual(dev.s.sent, [])


if __name__ == "__main__":
    unittest.main()
