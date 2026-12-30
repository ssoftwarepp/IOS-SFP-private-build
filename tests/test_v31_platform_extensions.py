"""Contracts and Python SDK tests for v31 extensions: worker memory trim, process state, background cleanup, shell capture, AX orientation & geometry tree."""
import base64
import json
from pathlib import Path
import sys
import unittest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout" / "usr" / "share" / "iossfp" / "python"))

from test_ax_elements import framed_response, make_device  # noqa: E402


class V31PlatformExtensionsTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.devctl = (ROOT / "pccontrol" / "DeviceControl.mm").read_text(encoding="utf-8")
        cls.process_xm = (ROOT / "pccontrol" / "Process.xm").read_text(encoding="utf-8")
        cls.ax_xm = (ROOT / "pccontrol" / "AccessibilityTree.xm").read_text(encoding="utf-8")
        cls.vis_inc = (ROOT / "pccontrol" / "Visible2095Capture.inc").read_text(encoding="utf-8")
        cls.task_xm = (ROOT / "pccontrol" / "Task.xm").read_text(encoding="utf-8")

    def test_native_source_contracts(self):
        for action in ("trim_worker_memory", "get_worker_stats", "get_process_state",
                       "list_running_apps", "clear_background_apps", "run_shell_capture"):
            self.assertIn(f'@"{action}"', self.devctl)
        self.assertIn("zxProcessState", self.process_xm)
        self.assertIn("zxRunningApplicationsList", self.process_xm)
        self.assertIn("zxClearBackgroundApps", self.process_xm)
        self.assertIn("zxBuildGeometryHierarchy", self.ax_xm)
        self.assertIn('@"orientation": @(curOrientation)', self.ax_xm)
        self.assertIn('@"orientation": @(curOrientation)', self.vis_inc)
        self.assertIn("Launch application failed", self.task_xm)
        self.assertIn("buildGeometryTree", self.task_xm)

    def test_worker_memory_and_stats_sdk(self):
        trim_reply = {"ok": True, "worker_pid": 555, "evictedTemplates": 12, "footprintMb": 68.4, "maxMemoryMb": 256}
        dev = make_device([framed_response(trim_reply)])
        ok, res = dev.trim_worker_memory(clear_current_frame=True, clear_templates=True, release_ocr=False, max_memory_mb=256)
        self.assertTrue(ok)
        self.assertEqual(res["evictedTemplates"], 12)
        payload = json.loads(base64.b64decode(dev.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertEqual(payload, {
            "action": "trim_worker_memory",
            "clearCurrentFrame": True,
            "clearTemplates": True,
            "releaseOcr": False,
            "clearOcrCache": True,
            "maxMemoryMb": 256,
        })

        stats_reply = {"ok": True, "worker_pid": 555, "footprintMb": 64.0, "maxMemoryMb": 320, "ocrLoaded": True}
        dev2 = make_device([framed_response(stats_reply)])
        ok2, res2 = dev2.get_worker_stats()
        self.assertTrue(ok2)
        self.assertEqual(res2["maxMemoryMb"], 320)

        with self.assertRaises(ValueError):
            dev.trim_worker_memory(max_memory_mb=64)

    def test_process_state_running_list_and_clear_background(self):
        ps_reply = {"ok": True, "bundleId": "com.yy.kiwi", "running": True, "pid": 4321, "foreground": True, "executable": "Kiwi"}
        dev = make_device([framed_response(ps_reply)])
        ok, res = dev.get_process_state("com.yy.kiwi")
        self.assertTrue(ok)
        self.assertEqual(res["pid"], 4321)

        list_reply = {"ok": True, "apps": [{"bundleId": "com.yy.kiwi", "pid": 4321, "foreground": True}], "count": 1}
        dev2 = make_device([framed_response(list_reply)])
        ok2, res2 = dev2.list_running_apps()
        self.assertTrue(ok2)
        self.assertEqual(res2["count"], 1)

        clear_reply = {"ok": True, "killed": ["com.meituan.imeituan"], "skipped": ["com.yy.kiwi"], "failed": [], "count": 1}
        dev3 = make_device([framed_response(clear_reply)])
        ok3, res3 = dev3.clear_background_apps(whitelist=["com.yy.kiwi"])
        self.assertTrue(ok3)
        self.assertEqual(res3["killed"], ["com.meituan.imeituan"])
        p3 = json.loads(base64.b64decode(dev3.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertEqual(p3["whitelist"], ["com.yy.kiwi"])

        with self.assertRaises(ValueError):
            dev.get_process_state("")

    def test_run_shell_capture_and_ax_geometry_tree_flag(self):
        sh_reply = {"ok": True, "exitCode": 0, "timedOut": False, "stdout": "hello\n", "truncated": False, "elapsedMs": 12.3}
        dev = make_device([framed_response(sh_reply)])
        ok, res = dev.run_shell_capture("echo hello", timeout_ms=5000, max_output_bytes=4096)
        self.assertTrue(ok)
        self.assertEqual(res["stdout"], "hello\n")
        p = json.loads(base64.b64decode(dev.s.sent[0].decode("ascii")[2:-2]).decode("utf-8"))
        self.assertEqual(p["action"], "run_shell_capture")
        self.assertEqual(p["timeoutMs"], 5000)

        ax_reply = {"pid": 100, "count": 3, "mode": "legacy", "orientation": 3, "geometryTree": True, "root": {"role": "AXApplication", "children": []}}
        dev2 = make_device([framed_response(ax_reply)])
        tree = dev2.get_element_tree(budget_ms=2000, mode="legacy", build_geometry_tree=True)
        self.assertEqual(tree["orientation"], 3)
        self.assertTrue(tree["geometryTree"])
        sent_parts = dev2.s.sent[0].decode("ascii").strip().split(";;")
        extra = json.loads(base64.b64decode(sent_parts[-1]).decode("utf-8"))
        self.assertTrue(extra["buildGeometryTree"])

        with self.assertRaises(ValueError):
            dev.run_shell_capture("", timeout_ms=5000)
        with self.assertRaises(ValueError):
            dev2.get_element_tree(build_geometry_tree="yes")


if __name__ == "__main__":
    unittest.main()
