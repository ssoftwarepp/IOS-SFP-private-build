import base64
import json
import plistlib
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout/usr/share/iossfp/python"))
sys.path.insert(0, str(ROOT / "tools"))
from iossfp import tasktypes  # noqa: E402
from iossfp.client import iossfp  # noqa: E402
import release_script  # noqa: E402

RENDERER = ROOT / "layout/usr/share/iossfp/ui/xui_renderer.html"
XUI_EXAMPLE = ROOT / "Example-Scripts/XUI Schema Form.bdl"


class FakeSocket:
    def __init__(self, replies):
        self.replies = list(replies)
        self.sent = []
        self.timeout = 10.0
        self.timeouts_set = []

    def gettimeout(self):
        return self.timeout

    def settimeout(self, val):
        self.timeouts_set.append(val)
        self.timeout = val

    def sendall(self, value):
        self.sent.append(value)

    def recv(self, count):
        chunk = self.replies.pop(0)
        if len(chunk) > count:
            self.replies.insert(0, chunk[count:])
        return chunk[:count]


def json_reply(obj):
    raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
    return b"0;;application/json;;" + str(len(raw)).encode("ascii") + b"\r\n" + raw


def phone(replies):
    client = iossfp.__new__(iossfp)
    client.s = FakeSocket(replies)
    client._recv_buffer = bytearray()
    return client


def decode_task_payload(raw_packet, task_num):
    prefix = str(task_num).encode("ascii")
    assert raw_packet.startswith(prefix) and raw_packet.endswith(b"\r\n")
    return json.loads(base64.b64decode(raw_packet[len(prefix):-2].decode("ascii")).decode("utf-8"))


class XUIRuntimeTests(unittest.TestCase):
    def test_builtin_xui_renderer_and_example_bundle(self):
        self.assertTrue(RENDERER.is_file())
        html = RENDERER.read_text(encoding="utf-8")
        for token in (
            "ios-sfp-xui-init",
            "iosSfpSettingsSubmit",
            "iosSfpBridge",
            "app_picker",
            "vpn_picker",
            "rect_picker",
            "poscolor_picker",
            "ordered",
            "stepper",
            "slider",
            "segment",
            "showWhen",
            "copy_settings",
            "import_clipboard_json",
            "reset_defaults",
        ):
            self.assertIn(token, html)

        info = plistlib.loads((XUI_EXAMPLE / "info.plist").read_bytes())
        self.assertEqual(info["Entry"], "main.py")
        schema = json.loads((XUI_EXAMPLE / "ui.json").read_text(encoding="utf-8"))
        self.assertIn("groups", schema)
        self.assertTrue((XUI_EXAMPLE / "main.py").is_file())

        # release_script must pack ui.json into ui (ui.zip), never drop it or mix it into code
        _info, code, ui, assets = release_script.read_bundle(XUI_EXAMPLE)
        self.assertIn("main.py", code)
        self.assertIn("ui.json", ui)
        self.assertNotIn("ui.json", assets)

    def test_client_show_ui_submit_cancel_timeout_and_restore_socket_timeout(self):
        schema = {"title": "验证码确认", "items": [{"type": "text", "key": "code", "label": "验证码"}]}
        client = phone([
            json_reply({"ok": True, "submitted": True, "cancelled": False, "data": {"code": "8392"}}),
            json_reply({"ok": True, "submitted": False, "cancelled": True, "data": {}}),
            json_reply({"ok": False, "submitted": False, "cancelled": False, "timeout": True, "error": "UI timed out"}),
        ])
        ok, res = client.show_ui(schema, values={"code": ""}, title="人工核验", timeout=45)
        self.assertTrue(ok)
        self.assertTrue(res["submitted"])
        self.assertEqual(res["data"]["code"], "8392")
        self.assertEqual(client.s.timeout, 10.0)
        self.assertEqual(client.s.timeouts_set[:2], [55.0, 10.0])

        req0 = decode_task_payload(client.s.sent[0], tasktypes.TASK_SHOW_UI)
        self.assertEqual(req0["schema"], schema)
        self.assertEqual(req0["values"], {"code": ""})
        self.assertEqual(req0["title"], "人工核验")
        self.assertEqual(req0["timeout"], 45.0)

        ok2, res2 = client.show_ui(html="<html><body>hi</body></html>", timeout=20)
        self.assertTrue(ok2)
        self.assertTrue(res2["cancelled"])
        req1 = decode_task_payload(client.s.sent[1], tasktypes.TASK_SHOW_UI)
        self.assertEqual(req1["html"], "<html><body>hi</body></html>")

        ok3, err3 = client.show_ui(schema, timeout=10)
        self.assertFalse(ok3)
        self.assertIn("timed out", err3)

        with self.assertRaises(ValueError):
            client.show_ui()
        with self.assertRaises(TypeError):
            client.show_ui(schema="not-dict")
        with self.assertRaises(ValueError):
            client.show_ui(schema, timeout=2)
        with self.assertRaises(ValueError):
            client.show_ui(schema, timeout=3600)

    def test_native_xui_bridge_and_app_ui_json_contracts(self):
        task_h = (ROOT / "pccontrol/Task.h").read_text(encoding="utf-8")
        task_xm = (ROOT / "pccontrol/Task.xm").read_text(encoding="utf-8")
        ss_h = (ROOT / "pccontrol/ScriptSettings.h").read_text(encoding="utf-8")
        ss_xm = (ROOT / "pccontrol/ScriptSettings.xm").read_text(encoding="utf-8")
        app_list = (ROOT / "app/iossfp/ScriptListViewController.m").read_text(encoding="utf-8")
        app_more = (ROOT / "app/iossfp/ScriptManagement/MoreOptionsPopOverTableViewController.m").read_text(encoding="utf-8")
        cloud = (ROOT / "iossfp-runner/CloudUpdater.m").read_text(encoding="utf-8")

        self.assertIn("#define TASK_SHOW_UI 52", task_h)
        self.assertEqual(tasktypes.TASK_SHOW_UI, 52)
        self.assertIn("taskType == TASK_SHOW_UI", task_xm)
        self.assertIn("zxPresentRuntimeUI(request)", task_xm)
        self.assertIn("zxPresentRuntimeUI(", ss_h)

        for token in (
            "ui.json",
            "xui_renderer.html",
            "window.iosSfpBridge",
            "NSJSONWritingFragmentsAllowed",
            "list_apps",
            "list_vpns",
            "screenshot",
            "get_clipboard",
            "set_clipboard",
            "get_device_info",
            "reset_settings",
            "ios-sfp-xui-init",
        ):
            self.assertIn(token, ss_xm)

        self.assertIn('"ui.json"', app_list)
        self.assertIn('"ui.json"', app_more)
        self.assertIn('isEqualToString:@"ui.json"', cloud)
        self.assertEqual(cloud.count('@"ui.json"'), 3)


if __name__ == "__main__":
    unittest.main()
