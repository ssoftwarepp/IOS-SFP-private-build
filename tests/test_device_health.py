import base64
import json
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "layout/usr/share/iossfp/python"))
from iossfp import tasktypes  # noqa: E402
from iossfp.client import IOSSFP, iossfp  # noqa: E402


class FakeSocket:
    def __init__(self, replies, timeout=10.0):
        self.replies = list(replies)
        self.sent = []
        self._timeout = timeout
        self.timeout_history = []

    def gettimeout(self):
        return self._timeout

    def settimeout(self, value):
        self.timeout_history.append(value)
        self._timeout = value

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


def phone(replies, timeout=10.0):
    client = iossfp.__new__(iossfp)
    client.s = FakeSocket(replies, timeout=timeout)
    client._recv_buffer = bytearray()
    return client


def sent_device_control_payload(raw_packet):
    prefix = str(tasktypes.TASK_DEVICE_CONTROL).encode("ascii")
    assert raw_packet.startswith(prefix) and raw_packet.endswith(b"\r\n")
    b64 = raw_packet[len(prefix):-2].decode("ascii")
    return json.loads(base64.b64decode(b64).decode("utf-8"))


class DeviceHealthAndUnlockTests(unittest.TestCase):
    def test_unlock_screen_and_wake_screen_unlock_flag(self):
        client = phone([
            json_reply({"ok": True, "unlocked": True, "passcode_locked": False}),
            json_reply({
                "ok": False,
                "unlocked": False,
                "passcode_locked": True,
                "error": "Device is passcode locked; passwordless unlock cannot bypass passcode",
            }),
            json_reply({"ok": True, "unlocked": False, "passcode_locked": False}),
        ])
        ok, res = client.unlock_screen()
        self.assertTrue(ok)
        self.assertTrue(res["unlocked"])
        self.assertEqual(sent_device_control_payload(client.s.sent[0]), {"action": "unlock_screen"})

        ok, err = client.unlock_screen()
        self.assertFalse(ok)
        self.assertIn("passcode locked", err)

        ok, wres = client.wake_screen(go_home=False, unlock=False)
        self.assertTrue(ok)
        self.assertEqual(
            sent_device_control_payload(client.s.sent[2]),
            {"action": "wake_screen", "go_home": False, "unlock": False},
        )
        with self.assertRaises(TypeError):
            client.wake_screen(go_home=False, unlock="no")

    def test_get_device_health_modes_and_validation(self):
        client = phone([
            json_reply({"ok": True, "battery": {"percent": 72, "temperatureC": 33.4}}),
            json_reply({"ok": True, "samples": [{"percent": 72}], "interval_seconds": 60}),
            json_reply({"ok": True, "alerts": [{"kind": "low_storage"}]}),
        ])
        ok, status = client.get_device_health()
        self.assertTrue(ok)
        self.assertEqual(status["battery"]["percent"], 72)
        self.assertEqual(
            sent_device_control_payload(client.s.sent[0]),
            {"action": "get_device_health", "subaction": "status"},
        )

        ok, hist = client.get_device_health("history", limit=60, since_ms=1700000000000)
        self.assertTrue(ok)
        self.assertEqual(len(hist["samples"]), 1)
        self.assertEqual(
            sent_device_control_payload(client.s.sent[1]),
            {
                "action": "get_device_health",
                "subaction": "history",
                "limit": 60,
                "since_ms": 1700000000000,
            },
        )

        ok, alerts = client.get_device_health("alerts", limit=20, clear=True)
        self.assertTrue(ok)
        self.assertEqual(alerts["alerts"][0]["kind"], "low_storage")
        self.assertEqual(
            sent_device_control_payload(client.s.sent[2]),
            {"action": "get_device_health", "subaction": "alerts", "limit": 20, "clear": True},
        )

        with self.assertRaises(ValueError):
            client.get_device_health("bogus")
        with self.assertRaises(ValueError):
            client.get_device_health("history", limit=0)
        with self.assertRaises(ValueError):
            client.get_device_health("history", limit=True)
        with self.assertRaises(ValueError):
            client.get_device_health("history", since_ms=-1)
        with self.assertRaises(TypeError):
            client.get_device_health("alerts", clear=1)

    def test_configure_device_health_and_set_charge_limit(self):
        client = phone([
            json_reply({"ok": True, "policy": {"chargeMode": "auto", "limitHolding": True}}),
            json_reply({"ok": True, "policy": {"chargeMode": "auto"}}),
        ])
        ok, res = client.configure_device_health(
            charge_limit={"enabled": True, "low": 45, "high": 75},
            charge_mode=" AUTO ",
            thermal={"enabled": True, "pauseChargingC": 40, "throttleC": 43, "dimC": 45, "resumeC": 37},
            alerts={"freeStorageMB": 1024},
        )
        self.assertTrue(ok)
        self.assertTrue(res["policy"]["limitHolding"])
        self.assertEqual(
            sent_device_control_payload(client.s.sent[0]),
            {
                "action": "configure_device_health",
                "chargeLimit": {"enabled": True, "low": 45, "high": 75},
                "chargeMode": "auto",
                "thermal": {"enabled": True, "pauseChargingC": 40, "throttleC": 43, "dimC": 45, "resumeC": 37},
                "alerts": {"freeStorageMB": 1024},
            },
        )

        ok, _ = client.set_charge_limit(True, low=50, high=80)
        self.assertTrue(ok)
        self.assertEqual(
            sent_device_control_payload(client.s.sent[1]),
            {
                "action": "configure_device_health",
                "chargeLimit": {"enabled": True, "low": 50, "high": 80},
            },
        )

        with self.assertRaises(ValueError):
            client.configure_device_health()
        with self.assertRaises(ValueError):
            client.configure_device_health(charge_mode="forced")
        with self.assertRaises(ValueError):
            client.set_charge_limit(True, low=80, high=80)
        with self.assertRaises(ValueError):
            client.set_charge_limit(True, low=3, high=80)
        with self.assertRaises(ValueError):
            client.set_charge_limit(True, low=50, high=101)
        with self.assertRaises(TypeError):
            client.set_charge_limit(1)

    def test_get_process_memory_and_system_metrics_timeout(self):
        client = phone([
            json_reply({"ok": True, "matched": 2, "processes": [{"pid": 99, "name": "SpringBoard", "footprint_mb": 142.5}]}),
            json_reply({"ok": True, "interval_ms": 500, "duration_ms": 3000, "summary": {"samples": 6}, "samples": []}),
            json_reply({"ok": True, "interval_ms": 1000, "duration_ms": 2000, "summary": {"samples": 2}, "samples": []}),
        ], timeout=12.0)

        ok, pm = client.get_process_memory(process=" SpringBoard ", limit=10)
        self.assertTrue(ok)
        self.assertEqual(pm["processes"][0]["name"], "SpringBoard")
        self.assertEqual(
            sent_device_control_payload(client.s.sent[0]),
            {"action": "get_process_memory", "process": "SpringBoard", "limit": 10},
        )

        ok, metrics = client.get_system_metrics(duration_ms=3000, interval_ms=500, process=99)
        self.assertTrue(ok)
        self.assertEqual(metrics["summary"]["samples"], 6)
        self.assertEqual(
            sent_device_control_payload(client.s.sent[1]),
            {"action": "get_system_metrics", "duration_ms": 3000, "interval_ms": 500, "process": 99},
        )
        self.assertEqual(client.s.timeout_history[:2], [18.0, 12.0])
        self.assertEqual(client.s.gettimeout(), 12.0)

        ok, _ = client.get_system_metrics(process=" WeChat ")
        self.assertTrue(ok)
        self.assertEqual(
            sent_device_control_payload(client.s.sent[2]),
            {"action": "get_system_metrics", "duration_ms": 2000, "interval_ms": 1000, "process": "WeChat"},
        )

        with self.assertRaises(ValueError):
            client.get_process_memory(limit=0)
        with self.assertRaises(ValueError):
            client.get_process_memory(process="   ")
        with self.assertRaises(ValueError):
            client.get_system_metrics(interval_ms=100)
        with self.assertRaises(ValueError):
            client.get_system_metrics(duration_ms=500, interval_ms=1000)
        with self.assertRaises(ValueError):
            client.get_system_metrics(duration_ms=31000)
        with self.assertRaises(ValueError):
            client.get_system_metrics(process=-5)
        with self.assertRaises(ValueError):
            client.get_system_metrics(process=True)

    def test_safe_reboot_modes_and_hard_blocks_hardware_reboot(self):
        client = phone([
            json_reply({"ok": True, "mode": "sbreload", "scheduled": True}),
            json_reply({"ok": True, "mode": "sbreload", "scheduled": True}),
            json_reply({"ok": True, "mode": "userspace", "scheduled": True}),
        ])
        self.assertTrue(client.safe_reboot()[0])
        self.assertTrue(client.safe_reboot("respring")[0])
        self.assertTrue(client.safe_reboot("userspace_reboot")[0])

        self.assertEqual(sent_device_control_payload(client.s.sent[0]), {"action": "safe_reboot", "mode": "sbreload"})
        self.assertEqual(sent_device_control_payload(client.s.sent[1]), {"action": "safe_reboot", "mode": "sbreload"})
        self.assertEqual(sent_device_control_payload(client.s.sent[2]), {"action": "safe_reboot", "mode": "userspace"})

        for forbidden in ("full", "hardware", "full_reboot", "hardware_reboot", "FULL"):
            with self.assertRaises(ValueError) as ctx:
                client.safe_reboot(forbidden)
            self.assertIn("jailbreak", str(ctx.exception).lower())

        with self.assertRaises(ValueError):
            client.safe_reboot("shutdown")
        with self.assertRaises(ValueError):
            client.safe_reboot("")

    def test_public_sdk_method_count_matches_docs(self):
        public_members = [
            k for k, v in IOSSFP.__dict__.items()
            if not k.startswith("_") and (callable(v) or isinstance(v, (staticmethod, classmethod)))
        ]
        self.assertEqual(len(public_members), 81)

    def test_native_health_smc_unlock_reboot_and_app_contracts(self):
        health_h = (ROOT / "iossfp-runner/DeviceHealth.h").read_text(encoding="utf-8")
        health_m = (ROOT / "iossfp-runner/DeviceHealth.m").read_text(encoding="utf-8")
        runner_mk = (ROOT / "iossfp-runner/Makefile").read_text(encoding="utf-8")
        runner_main = (ROOT / "iossfp-runner/main.m").read_text(encoding="utf-8")
        bin_ent = (ROOT / "iossfp-binary/entitlements.plist").read_text(encoding="utf-8")
        bin_mk = (ROOT / "iossfp-binary/Makefile").read_text(encoding="utf-8")
        bin_main = (ROOT / "iossfp-binary/main.mm").read_text(encoding="utf-8")
        postinst = (ROOT / "layout/DEBIAN/postinst").read_text(encoding="utf-8")
        postinst_rh = (ROOT / "layout/DEBIAN/postinst-roothide").read_text(encoding="utf-8")
        prerm = (ROOT / "layout/DEBIAN/prerm").read_text(encoding="utf-8")
        dev_ctrl = (ROOT / "pccontrol/DeviceControl.mm").read_text(encoding="utf-8")
        task_xm = (ROOT / "pccontrol/Task.xm").read_text(encoding="utf-8")
        runner_xm = (ROOT / "pccontrol/Runner.xm").read_text(encoding="utf-8")
        cloud_h = (ROOT / "app/iossfp/CloudUpdateHelper.h").read_text(encoding="utf-8")
        settings_m = (ROOT / "app/iossfp/Settings/SettingsPageViewController.m").read_text(encoding="utf-8")

        self.assertIn("ZXHealthStart", health_h)
        self.assertIn("ZXHealthReleasePower", health_h)
        self.assertIn("DeviceHealth.m", runner_mk)
        self.assertIn("SYS_HEALTH", runner_main)
        self.assertIn("ZXHealthStart();", runner_main)
        self.assertIn("ZXHealthReleasePower();", runner_main)

        for token in (
            "AppleSmartBattery",
            "CHTE",
            "CHIE",
            "kern.memorystatus_vm_pressure_level",
            "JetsamEvent",
            "proc_pid_rusage",
            "get_device_health",
            "configure_device_health",
            "get_process_memory",
            "get_system_metrics",
            "safe_reboot",
            "Hardware reboot is blocked to preserve jailbreak",
            '@"chargeLimit": @{@"enabled": @NO, @"low": @50, @"high": @80}',
            '@"thermal": @{@"enabled": @NO',
        ):
            self.assertIn(token, health_m)

        self.assertIn("com.apple.private.applesmc.user-access", bin_ent)
        self.assertIn("AppleSMCClient", bin_ent)
        self.assertIn("iossfpb_CODESIGN_FLAGS = -Sentitlements.plist", bin_mk)
        self.assertIn("--smc-charge", bin_main)
        self.assertIn("--sbreload", bin_main)
        self.assertIn("--userspace-reboot", bin_main)
        self.assertIn('zxSMCWriteKey("CHTE"', bin_main)

        for script in (postinst, postinst_rh):
            self.assertIn("com.apple.private.applesmc.user-access", script)
            self.assertIn("AppleSMCClient", script)
            self.assertIn("iossfp-runner-ent.plist", script)
            self.assertIn("zz-iossfp", script)
        self.assertIn("--smc-charge 0", prerm)

        for token in (
            "passcode_locked",
            "unlockUIFromSource:withOptions:",
            "setCoverSheetPresented:animated:withCompletion:",
            "_simulateHomeButtonPressWithCompletion:",
            "zxRunnerDeviceHealth(request",
        ):
            self.assertIn(token, dev_ctrl)
        self.assertIn("zxSimulateHomeButtonFallback", task_xm)
        self.assertIn('zxRunnerRunStructured(@"SYS_HEALTH"', runner_xm)

        self.assertIn("ZXDeviceControlPerform", cloud_h)
        self.assertIn("ZXBatteryGuardEnabled", cloud_h)
        self.assertNotIn("roothide.h", cloud_h)
        self.assertNotIn("roothide.h", settings_m)
        self.assertIn("电池防鼓包保护（50%–80%）", settings_m)
        self.assertIn("handleBatteryGuardToggle:", settings_m)
        self.assertIn("handleDeviceHealthTap:", settings_m)


if __name__ == "__main__":
    unittest.main()
