import os
import sys
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parent.parent
PYTHON_CLIENT_ROOT = os.path.abspath(
    os.path.join(os.path.dirname(__file__), "..", "layout", "usr", "share", "zxtouch", "python")
)
sys.path.insert(0, PYTHON_CLIENT_ROOT)

from zxtouch import datahandler, tasktypes  # noqa: E402
from zxtouch.client import zxtouch  # noqa: E402


class ChunkedSocket:
    def __init__(self, chunks):
        self.chunks = [bytes(chunk) for chunk in chunks]
        self.sent = []
        self.timeout = None
        self.closed = False

    def gettimeout(self):
        return self.timeout

    def settimeout(self, value):
        self.timeout = value

    def fileno(self):
        return -1 if self.closed else 1

    def close(self):
        self.closed = True

    def sendall(self, data):
        self.sent.append(bytes(data))

    def send(self, data):
        self.sent.append(bytes(data))
        return len(data)

    def recv(self, size):
        if not self.chunks:
            return b""

        chunk = self.chunks[0]
        result = chunk[:size]
        if len(result) == len(chunk):
            self.chunks.pop(0)
        else:
            self.chunks[0] = chunk[size:]
        return result


def make_device(chunks):
    device = zxtouch.__new__(zxtouch)
    device.s = ChunkedSocket(chunks)
    device._recv_buffer = bytearray()
    return device


class ScreenshotProtocolTests(unittest.TestCase):
    def test_header_then_body(self):
        jpeg = b"\x89PNG\r\n\x1a\nheader-then-body\xff\xd9"
        device = make_device([
            b"0;;image/png;;%d\r\n" % len(jpeg),
            jpeg,
        ])

        self.assertEqual(device.screenshot(), jpeg)
        self.assertEqual(device.s.sent, [datahandler.format_socket_data(tasktypes.TASK_SCREENSHOT)])

    def test_header_split_across_reads(self):
        jpeg = b"\x89PNG\r\n\x1a\nsplit-header\xff\xd9"
        device = make_device([
            b"0;;ima",
            b"ge/png;;",
            str(len(jpeg)).encode("ascii") + b"\r",
            b"\n",
            jpeg,
        ])

        self.assertEqual(device.screenshot(), jpeg)

    def test_header_and_partial_body_in_same_read(self):
        jpeg = b"\x89PNG\r\n\x1a\nheader-and-body\xff\xd9"
        header = b"0;;image/png;;%d\r\n" % len(jpeg)
        device = make_device([header + jpeg[:5], jpeg[5:]])

        self.assertEqual(device.screenshot(), jpeg)

    def test_body_split_into_small_chunks(self):
        jpeg = b"\x89PNG\r\n\x1a\nmany-small-jpeg-chunks\x00\x01\xff\xd9"
        header = b"0;;image/png;;%d\r\n" % len(jpeg)
        device = make_device([header] + [bytes([byte]) for byte in jpeg])

        self.assertEqual(device.screenshot(), jpeg)

    def test_server_error_raises_runtime_error(self):
        device = make_device([b"-1;;Unable to capture screenshot\r\n"])

        with self.assertRaisesRegex(RuntimeError, "Unable to capture screenshot"):
            device.screenshot()

    def test_connection_closed_before_complete_body(self):
        jpeg = b"\x89PNG\r\n\x1a\ntruncated"
        header = b"0;;image/png;;%d\r\n" % (len(jpeg) + 10)
        device = make_device([header + jpeg])

        with self.assertRaisesRegex(ConnectionError, "screenshot bytes"):
            device.screenshot()

    def test_next_response_is_preserved(self):
        jpeg = b"\x89PNG\r\n\x1a\npersistent\xff\xd9"
        header = b"0;;image/png;;%d\r\n" % len(jpeg)
        next_response = b"0;;1170;;2532\r\n"
        device = make_device([header + jpeg + next_response])

        self.assertEqual(device.screenshot(), jpeg)
        self.assertEqual(device.get_screen_size(), (True, {"width": "1170", "height": "2532"}))
        self.assertEqual(
            device.s.sent,
            [
                datahandler.format_socket_data(tasktypes.TASK_SCREENSHOT),
                datahandler.format_socket_data(
                    tasktypes.TASK_GET_DEVICE_INFO,
                    1,
                ),
            ],
        )

    def test_region_screenshot_wire_format_and_validation(self):
        png = b"\x89PNG\r\n\x1a\ncropped-region\x00\x01"
        device = make_device([b"0;;image/png;;%d\r\n" % len(png), png])
        self.assertEqual(device.screenshot(region=(40, 120, 300, 200)), png)
        self.assertEqual(
            device.s.sent,
            [datahandler.format_socket_data(tasktypes.TASK_SCREENSHOT, 40, 120, 300, 200)],
        )

        bad_dev = make_device([])
        for bad in ((1, 2, 3), (-1, 0, 10, 10), (0, 0, 0, 10), (0, 0, 10, -5),
                    (True, 0, 10, 10), (0, 0, 10001, 10), (float("nan"), 0, 10, 10)):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    bad_dev.screenshot(region=bad)
        self.assertEqual(bad_dev.s.sent, [])

    def test_native_region_crop_and_http_route_contracts(self):
        task_xm = (ROOT / "pccontrol" / "Task.xm").read_text(encoding="utf-8")
        dash = (ROOT / "zxtouch" / "zxtouch" / "DashboardTools.inc").read_text(encoding="utf-8")
        adv = (ROOT / "zxtouch" / "zxtouch" / "AdvancedTools.inc").read_text(encoding="utf-8")
        self.assertIn("CGImageCreateWithImageInRect(orientedCG, cropRect)", task_xm)
        self.assertIn("Screenshot region outside screen bounds", task_xm)
        self.assertIn("CGImageRelease(croppedCG);", task_xm)
        self.assertIn("UIImageJPEGRepresentation(image, (CGFloat)jpegQuality / 100.0)", task_xm)
        self.assertIn('request.query[@"x"]', dash)
        self.assertIn('request.query[@"format"]', dash)
        self.assertIn('30%ld;;%ld;;%ld;;%ld', dash)
        self.assertIn('30%ld;;%ld;;%ld;;%ld;;jpeg;;%ld', dash)
        self.assertIn('path:@"/api/image/crop"', adv)

    def test_jpeg_screenshot_wire_format_and_validation(self):
        jpg = b"\xff\xd8\xff\xe0fake-jpeg-payload\xff\xd9"
        device = make_device([b"0;;image/jpeg;;%d\r\n" % len(jpg), jpg])
        self.assertEqual(device.screenshot(format="jpeg", quality=70), jpg)
        self.assertEqual(
            device.s.sent,
            [datahandler.format_socket_data(tasktypes.TASK_SCREENSHOT, "jpeg", 70)],
        )

        device2 = make_device([b"0;;image/jpeg;;%d\r\n" % len(jpg), jpg])
        self.assertEqual(device2.screenshot(region=(10, 20, 100, 50), format="jpg", quality=65), jpg)
        self.assertEqual(
            device2.s.sent,
            [datahandler.format_socket_data(tasktypes.TASK_SCREENSHOT, 10, 20, 100, 50, "jpeg", 65)],
        )

        bad_dev = make_device([])
        with self.assertRaises(ValueError):
            bad_dev.screenshot(format="webp")
        with self.assertRaises(ValueError):
            bad_dev.screenshot(format="jpeg", quality=0)
        with self.assertRaises(ValueError):
            bad_dev.screenshot(format="jpeg", quality=101)
        self.assertEqual(bad_dev.s.sent, [])

    def test_crop_image_helper(self):
        try:
            from PIL import Image
            import io
        except ImportError:
            self.skipTest("Pillow not installed")
        buf = io.BytesIO()
        Image.new("RGB", (200, 100), color=(12, 34, 56)).save(buf, format="PNG")
        png_bytes = buf.getvalue()
        cropped_jpg = zxtouch.crop_image(png_bytes, (10, 20, 80, 40), format="jpeg", quality=75)
        self.assertTrue(cropped_jpg.startswith(b"\xff\xd8"))
        with Image.open(io.BytesIO(cropped_jpg)) as out:
            self.assertEqual(out.size, (80, 40))
            self.assertEqual(out.format, "JPEG")
        cropped_png = zxtouch.crop_image(png_bytes, (0, 0, 50, 30), format="png")
        self.assertTrue(cropped_png.startswith(b"\x89PNG"))
        with Image.open(io.BytesIO(cropped_png)) as out:
            self.assertEqual(out.size, (50, 30))
        with self.assertRaises(ValueError):
            zxtouch.crop_image(png_bytes, (150, 0, 60, 20))


if __name__ == "__main__":
    unittest.main()
