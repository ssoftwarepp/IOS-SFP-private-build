import contextlib
import io
import logging
import os
import sys
import unittest
from pathlib import Path
from unittest import mock

PY_ROOT = Path(__file__).resolve().parents[1] / "layout" / "usr" / "share" / "zxtouch" / "python"
if str(PY_ROOT) not in sys.path:
    sys.path.insert(0, str(PY_ROOT))

from zxtouch import client as zclient  # noqa: E402


class _FakeSocket:
    def gettimeout(self):
        return 10.0

    def settimeout(self, _t):
        pass

    def fileno(self):
        return 1


def _make_stub_client():
    c = zclient.zxtouch.__new__(zclient.zxtouch)
    c._ip = "127.0.0.1"
    c.s = _FakeSocket()
    c._recv_buffer = bytearray()
    c._last_frame_id = None
    return c


class HyFlowLoggingTests(unittest.TestCase):
    def setUp(self):
        self._prev_root_level = logging.getLogger().level
        self._prev_zx_level = logging.getLogger("zxtouch").level
        logging.getLogger().setLevel(logging.INFO)
        logging.getLogger("zxtouch").setLevel(logging.NOTSET)

    def tearDown(self):
        logging.getLogger().setLevel(self._prev_root_level)
        logging.getLogger("zxtouch").setLevel(self._prev_zx_level)

    def test_fast_normal_find_image_and_find_node_suppressed_at_info(self):
        c = _make_stub_client()
        buf = io.StringIO()
        with mock.patch.dict(os.environ, {"ZXTOUCH_TRACE_FLOW": ""}, clear=False), \
                mock.patch.object(c, "_json_query", return_value={"matches": [], "frameId": 10}), \
                mock.patch.object(c, "_get_element_tree", return_value={"count": 5, "limitReached": False}), \
                mock.patch.object(zclient.time, "perf_counter", side_effect=[1.0, 1.05, 2.0, 2.08]), \
                contextlib.redirect_stdout(buf):
            c.match_templates([{"path": "a.png"}])
            c.get_element_tree()
        self.assertEqual(buf.getvalue(), "")

    def test_slow_or_error_or_limit_reached_always_prints_at_info(self):
        c = _make_stub_client()
        buf = io.StringIO()
        with mock.patch.dict(os.environ, {"ZXTOUCH_TRACE_FLOW": ""}, clear=False), \
                mock.patch.object(c, "_json_query", return_value={"matches": [], "frameId": 11}), \
                mock.patch.object(c, "_get_element_tree", return_value={"count": 5, "limitReached": True}), \
                mock.patch.object(zclient.time, "perf_counter", side_effect=[1.0, 1.6, 2.0, 2.05]), \
                contextlib.redirect_stdout(buf):
            c.match_templates([{"path": "a.png"}])
            c.get_element_tree()
        out = buf.getvalue()
        self.assertIn("[hy_flow] find_image elapsedMs=600.0", out)
        self.assertIn("[hy_flow] find_node elapsedMs=50.0", out)
        self.assertIn("limitReached=True", out)

    def test_debug_level_or_env_var_restores_verbose_output(self):
        c = _make_stub_client()
        # 1) DEBUG logging level enables fast prints
        logging.getLogger().setLevel(logging.DEBUG)
        buf1 = io.StringIO()
        with mock.patch.dict(os.environ, {"ZXTOUCH_TRACE_FLOW": ""}, clear=False), \
                mock.patch.object(c, "_json_query", return_value={"matches": [], "frameId": 12}), \
                mock.patch.object(zclient.time, "perf_counter", side_effect=[1.0, 1.02]), \
                contextlib.redirect_stdout(buf1):
            c.match_templates([{"path": "a.png"}])
        self.assertIn("[hy_flow] find_image elapsedMs=20.0", buf1.getvalue())

        # 2) INFO level + ZXTOUCH_TRACE_FLOW=1 enables fast prints
        logging.getLogger().setLevel(logging.INFO)
        buf2 = io.StringIO()
        with mock.patch.dict(os.environ, {"ZXTOUCH_TRACE_FLOW": "1"}, clear=False), \
                mock.patch.object(c, "_get_element_tree", return_value={"count": 3, "limitReached": False}), \
                mock.patch.object(zclient.time, "perf_counter", side_effect=[2.0, 2.03]), \
                contextlib.redirect_stdout(buf2):
            c.get_element_tree()
        self.assertIn("[hy_flow] find_node elapsedMs=30.0", buf2.getvalue())


if __name__ == "__main__":
    unittest.main()
