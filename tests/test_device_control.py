import base64
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout/usr/share/iossfp/python"))
from iossfp import datahandler, kbdtasktypes, tasktypes  # noqa: E402
from iossfp.client import iossfp  # noqa: E402


class FakeSocket:
    def __init__(self, replies):
        self.replies = list(replies)
        self.sent = []

    def sendall(self, value):
        self.sent.append(value)

    def send(self, value):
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


def sent_device_control_payload(raw_packet):
    prefix = str(tasktypes.TASK_DEVICE_CONTROL).encode("ascii")
    assert raw_packet.startswith(prefix) and raw_packet.endswith(b"\r\n")
    b64 = raw_packet[len(prefix):-2].decode("ascii")
    return json.loads(base64.b64decode(b64).decode("utf-8"))


class DeviceControlTests(unittest.TestCase):
    def test_paste_from_clipboard_constant_defined_and_works(self):
        self.assertEqual(kbdtasktypes.KEYBOARD_PASTE_FROM_CLIPBOARD, 5)
        client = phone([b"0\r\n"])
        self.assertEqual(client.paste_from_clipboard(), (True, []))
        self.assertEqual(
            client.s.sent,
            [datahandler.format_socket_data(tasktypes.TASK_KEYBOARDIMPL, 5)],
        )

    def test_extended_hardware_buttons(self):
        client = phone([b"0\r\n", b"0\r\n", b"0\r\n"])
        self.assertEqual(client.press_volume_up(120), (True, []))
        self.assertEqual(client.press_volume_down(), (True, []))
        self.assertEqual(client.press_mute(80), (True, []))
        self.assertEqual(
            client.s.sent,
            [
                datahandler.format_socket_data(tasktypes.TASK_PRESS_KEY, "volume_up", 120),
                datahandler.format_socket_data(tasktypes.TASK_PRESS_KEY, "volume_down", 100),
                datahandler.format_socket_data(tasktypes.TASK_PRESS_KEY, "mute", 80),
            ],
        )

    def test_open_url_and_validation(self):
        client = phone([json_reply({"ok": True, "url": "kiwi://home", "method": "UIApplication"})])
        ok, res = client.open_url("  kiwi://home ")
        self.assertTrue(ok)
        self.assertEqual(res["method"], "UIApplication")
        self.assertEqual(
            sent_device_control_payload(client.s.sent[0]),
            {"action": "open_url", "url": "kiwi://home"},
        )
        with self.assertRaises(ValueError):
            client.open_url("   ")
        with self.assertRaises(ValueError):
            client.open_url(None)

    def test_screen_state_blackout_and_wake(self):
        client = phone([
            json_reply({"ok": True, "locked": False, "screen_on": True, "blackout": False, "brightness": 0.5}),
            json_reply({"ok": True, "locked": False, "screen_on": True, "blackout": True, "brightness": 0.0, "backlight_microamps": 0, "panel_lit": False, "blackout_method": "iomfb_panel_off"}),
            json_reply({"ok": True, "locked": False, "screen_on": True, "blackout": True, "brightness": 0.0, "wake_on_touch": False}),
            json_reply({"ok": True, "before_state": {"blackout": True}, "after_state": {"blackout": False}}),
        ])
        ok, state = client.get_screen_state()
        self.assertTrue(ok)
        self.assertFalse(state["blackout"])

        ok, bstate = client.set_blackout(True)
        self.assertTrue(ok)
        self.assertTrue(bstate["blackout"])
        self.assertEqual(bstate["backlight_microamps"], 0)
        self.assertFalse(bstate["panel_lit"])

        ok, bstate2 = client.set_blackout(True, wake_on_touch=False)
        self.assertTrue(ok)
        self.assertFalse(bstate2["wake_on_touch"])

        ok, wstate = client.wake_screen(go_home=True)
        self.assertTrue(ok)
        self.assertFalse(wstate["after_state"]["blackout"])

        self.assertEqual(sent_device_control_payload(client.s.sent[0]), {"action": "get_screen_state"})
        self.assertEqual(sent_device_control_payload(client.s.sent[1]), {"action": "set_blackout", "enabled": True})
        self.assertEqual(sent_device_control_payload(client.s.sent[2]), {"action": "set_blackout", "enabled": True, "wake_on_touch": False})
        self.assertEqual(sent_device_control_payload(client.s.sent[3]), {"action": "wake_screen", "go_home": True})

        with self.assertRaises(TypeError):
            client.set_blackout(1)
        with self.assertRaises(TypeError):
            client.set_blackout(True, wake_on_touch=0)
        with self.assertRaises(TypeError):
            client.wake_screen("yes")

    def test_brightness_volume_and_mute(self):
        client = phone([
            json_reply({"ok": True, "brightness": 0.42}),
            json_reply({"ok": True, "brightness": 0.1}),
            json_reply({"ok": True, "volume": 0.5, "muted": False}),
            json_reply({"ok": True, "volume": 0.0}),
            json_reply({"ok": True, "muted": True, "volume": 0.0}),
        ])
        self.assertEqual(client.get_brightness(), (True, 0.42))
        ok, _ = client.set_brightness(0.1)
        self.assertTrue(ok)
        ok, v = client.get_volume()
        self.assertTrue(ok)
        self.assertEqual(v["volume"], 0.5)
        self.assertTrue(client.set_volume(0.0)[0])
        self.assertTrue(client.set_mute(True)[0])

        with self.assertRaises(ValueError):
            client.set_brightness(1.5)
        with self.assertRaises(ValueError):
            client.set_brightness(True)
        with self.assertRaises(ValueError):
            client.set_volume(-0.1)
        with self.assertRaises(TypeError):
            client.set_mute(1)

    def test_network_state_set_and_airplane_cycle(self):
        client = phone([
            json_reply({"ok": True, "airplane": False, "wifi": True, "cellular": True}),
            json_reply({"ok": True, "airplane": False, "wifi": False, "cellular": True, "applied": {"wifi": True}}),
            json_reply({"ok": True, "airplane": True, "applied": {"airplane": True}}),
            json_reply({"ok": True, "airplane": False, "applied": {"airplane": True}}),
        ])
        ok, state = client.get_network_state()
        self.assertTrue(ok)
        self.assertTrue(state["wifi"])

        ok, res = client.set_wifi(False)
        self.assertTrue(ok)
        self.assertFalse(res["wifi"])

        with patch("iossfp.client.time.sleep") as sleep_mock:
            ok, res = client.cycle_airplane_mode(wait_s=2.5)
            self.assertTrue(ok)
            self.assertFalse(res["airplane"])
            sleep_mock.assert_called_once_with(2.5)

        self.assertEqual(sent_device_control_payload(client.s.sent[1]), {"action": "set_network", "wifi": False})
        self.assertEqual(sent_device_control_payload(client.s.sent[2]), {"action": "set_network", "airplane": True})
        self.assertEqual(sent_device_control_payload(client.s.sent[3]), {"action": "set_network", "airplane": False})

        with self.assertRaises(ValueError):
            client.set_network()
        with self.assertRaises(TypeError):
            client.set_network(airplane=1)
        with self.assertRaises(ValueError):
            client.cycle_airplane_mode(wait_s=61)

    def test_system_vpn_state_list_and_toggle(self):
        client = phone([
            json_reply({
                "ok": True,
                "connected": False,
                "active_name": "Shadowrocket",
                "active_service_id": "svc-1",
                "status_text": "未连接",
                "vpns": [
                    {"name": "Shadowrocket", "service_id": "svc-1", "grade": 1, "connected": False},
                    {"name": "Work-IKEv2", "service_id": "svc-2", "grade": 0, "connected": False},
                ],
            }),
            json_reply({
                "ok": True,
                "connected": True,
                "vpns": [{"name": "Shadowrocket", "service_id": "svc-1", "grade": 1, "connected": True}],
            }),
            json_reply({"ok": True, "enabled": True, "name": "Shadowrocket", "service_id": "svc-1", "connected": False}),
            json_reply({"ok": True, "enabled": True, "name": "Work-IKEv2", "service_id": "svc-2", "connected": False}),
            json_reply({"ok": True, "enabled": False, "name": "Work-IKEv2", "service_id": "svc-2", "connected": False}),
        ])
        ok, state = client.get_vpn_state()
        self.assertTrue(ok)
        self.assertEqual(state["active_name"], "Shadowrocket")
        self.assertEqual(len(state["vpns"]), 2)

        ok, vpns = client.list_vpns()
        self.assertTrue(ok)
        self.assertEqual(vpns[0]["name"], "Shadowrocket")

        self.assertTrue(client.set_vpn(True)[0])
        self.assertTrue(client.set_vpn(True, name=" Work-IKEv2 ")[0])
        self.assertTrue(client.set_vpn(False)[0])

        self.assertEqual(sent_device_control_payload(client.s.sent[0]), {"action": "get_vpn_state"})
        self.assertEqual(sent_device_control_payload(client.s.sent[2]), {"action": "set_vpn", "enabled": True})
        self.assertEqual(
            sent_device_control_payload(client.s.sent[3]),
            {"action": "set_vpn", "enabled": True, "name": "Work-IKEv2"},
        )
        self.assertEqual(sent_device_control_payload(client.s.sent[4]), {"action": "set_vpn", "enabled": False})

        with self.assertRaises(TypeError):
            client.set_vpn(1)
        with self.assertRaises(ValueError):
            client.set_vpn(True, name="   ")

    def test_springboard_system_alert_inspect_and_dismiss(self):
        client = phone([
            json_reply({
                "ok": True,
                "present": True,
                "title": "电池电量不足",
                "message": "还剩 20% 电量",
                "buttons": ["关闭", "低电量模式"],
            }),
            json_reply({"ok": True, "dismissed": True, "title": "电池电量不足", "button": "关闭", "method": "_dismissWithAction:"}),
            json_reply({"ok": True, "dismissed": True, "title": "软件更新", "button": "稍后", "method": "_dismissWithAction:"}),
            json_reply({"ok": True, "dismissed": False, "reason": "no_active_alert"}),
        ])
        ok, alert = client.get_system_alert()
        self.assertTrue(ok)
        self.assertTrue(alert["present"])
        self.assertEqual(alert["buttons"], ["关闭", "低电量模式"])

        ok, d1 = client.dismiss_system_alert()
        self.assertTrue(ok)
        self.assertTrue(d1["dismissed"])

        ok, d2 = client.dismiss_system_alert(button=" 稍后 ")
        self.assertTrue(ok)
        self.assertEqual(d2["button"], "稍后")

        ok, d3 = client.dismiss_system_alert()
        self.assertTrue(ok)
        self.assertFalse(d3["dismissed"])

        self.assertEqual(sent_device_control_payload(client.s.sent[0]), {"action": "get_system_alert"})
        self.assertEqual(sent_device_control_payload(client.s.sent[1]), {"action": "dismiss_system_alert"})
        self.assertEqual(sent_device_control_payload(client.s.sent[2]), {"action": "dismiss_system_alert", "button": "稍后"})

        with self.assertRaises(ValueError):
            client.dismiss_system_alert(button="   ")
        with self.assertRaises(ValueError):
            client.dismiss_system_alert(button=123)

    def test_error_propagation(self):
        client = phone([
            json_reply({"ok": False, "error": "Unable to open URL"}),
            b"-1;;Invalid device control JSON request\r\n",
        ])
        self.assertEqual(client.open_url("bad://url"), (False, "Unable to open URL"))
        self.assertEqual(client.get_screen_state(), (False, "Invalid device control JSON request"))

    def test_native_contracts_and_makefile(self):
        task_h = (ROOT / "pccontrol/Task.h").read_text(encoding="utf-8")
        task_xm = (ROOT / "pccontrol/Task.xm").read_text(encoding="utf-8")
        tweak_xm = (ROOT / "pccontrol/Tweak.xm").read_text(encoding="utf-8")
        makefile = (ROOT / "pccontrol/Makefile").read_text(encoding="utf-8")
        dev_ctrl = (ROOT / "pccontrol/DeviceControl.mm").read_text(encoding="utf-8")

        self.assertIn("#define TASK_DEVICE_CONTROL 51", task_h)
        self.assertEqual(tasktypes.TASK_DEVICE_CONTROL, 51)
        self.assertIn("DeviceControl.mm", makefile)
        self.assertIn("zxDispatchUnicodeHIDText(text)", task_xm)
        self.assertIn("zxHandleDeviceControlRequest(request)", task_xm)
        self.assertIn('@"volume_up": @233, @"volume_down": @234, @"mute": @226', task_xm)
        self.assertIn("zxRegisterBlackoutSafetyButton(usage)", tweak_xm)
        self.assertIn("IOHIDEventCreateUnicodeEvent", dev_ctrl)
        self.assertIn("kZXUnicodeEncodingUTF16LE = 1", dev_ctrl)
        self.assertIn("DisplayBrightnessFactor", dev_ctrl)
        self.assertNotIn("DisplayBrightnessFactorWithFade", dev_ctrl)
        self.assertIn("DisplayBrightnessAuto", dev_ctrl)
        self.assertIn("BrightnessSystemClient", dev_ctrl)
        self.assertIn("AppleARMBacklight", dev_ctrl)
        self.assertIn("set_panel_power", dev_ctrl)
        self.assertIn("zxBlackoutBeginInput", dev_ctrl)
        self.assertIn("preventIdleSleep", dev_ctrl)

        touch_xm = (ROOT / "pccontrol/Touch.xm").read_text(encoding="utf-8")
        self.assertIn("zxBlackoutBeginInput()", touch_xm)
        self.assertIn("zxBlackoutEndInput()", touch_xm)

        sock_xm = (ROOT / "pccontrol/SocketServer.xm").read_text(encoding="utf-8")
        self.assertIn("CFReadStreamHasBytesAvailable(readStream)", sock_xm)

        runner_health = (ROOT / "iossfp-runner/DeviceHealth.m").read_text(encoding="utf-8")
        runner_mk = (ROOT / "iossfp-runner/Makefile").read_text(encoding="utf-8")
        runner_ent = (ROOT / "iossfp-runner/entitlements.plist").read_text(encoding="utf-8")
        cli_main = (ROOT / "iossfp-binary/main.mm").read_text(encoding="utf-8")
        cli_ent = (ROOT / "iossfp-binary/entitlements.plist").read_text(encoding="utf-8")
        self.assertIn("IOMobileFramebufferRequestPowerChange", runner_health)
        self.assertIn("set_panel_power", runner_health)
        self.assertIn("iossfp-runner_CODESIGN_FLAGS = -Sentitlements.plist", runner_mk)
        self.assertIn("com.apple.private.iomfb.set-block", runner_ent)
        self.assertIn("IOMobileFramebufferUserClient", runner_ent)
        self.assertIn("--panel-power", cli_main)
        self.assertIn("IOMobileFramebufferRequestPowerChange", cli_main)
        self.assertIn("com.apple.private.iomfb.set-block", cli_ent)
        self.assertIn("SBAirplaneModeController", dev_ctrl)
        self.assertIn("SBWiFiManager", dev_ctrl)
        self.assertIn("CTCellularDataPlanSetIsEnabled", dev_ctrl)
        self.assertIn("VPNPreferences.bundle", dev_ctrl)
        self.assertIn("VPNConnectionStore", dev_ctrl)
        self.assertIn("setActiveVPNID:withGrade:", dev_ctrl)
        self.assertIn("SBAlertItemsController", dev_ctrl)
        self.assertIn("_dismissWithAction:", dev_ctrl)
        self.assertIn("deactivateForButton", dev_ctrl)


if __name__ == "__main__":
    unittest.main()
