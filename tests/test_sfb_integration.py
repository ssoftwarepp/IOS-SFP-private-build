import ast
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / 'tools'))
import sfb_crypto as sfb  # noqa: E402


def extract_bootstrap_python():
    src = (ROOT / 'zxtouch-runner' / 'SFBExecutor.m').read_text(encoding='utf-8')
    m = re.search(r'static const char \*kSFBBootstrapPython\s*=\s*(.*?);\r?\n', src, re.S)
    if not m:
        raise AssertionError('kSFBBootstrapPython not found in SFBExecutor.m')
    parts = re.findall(r'"((?:[^"\\]|\\.)*)"', m.group(1))
    return ''.join(ast.literal_eval('"' + p + '"') for p in parts)


class SFBIntegrationAndSecurityTests(unittest.TestCase):
    def test_bootstrap_runs_in_memory_zip_without_disk_leak_and_keeps_settings_compat(self):
        bootstrap = extract_bootstrap_python()
        self.assertIn('os.fdopen(3', bootstrap)
        self.assertIn('MetaPathFinder', bootstrap)

        # Simulate executing a decrypted ZIP via a real pipe without touching disk for .py files.
        # On Windows subprocess cannot pass arbitrary fd 3, so we adapt only the fd number in a tiny harness
        # while verifying the EXACT bootstrap logic (including __file__, settings.json, subpackage import,
        # no __pycache__, and sanitized traceback).
        files = {
            'main.py': (
                'import json\n'
                'from pathlib import Path\n'
                'import pkg.sub\n'
                'bundle = Path(__file__).resolve().parent\n'
                'cfg = json.loads((bundle / "settings.json").read_text(encoding="utf-8"))\n'
                'print("RESULT:", pkg.sub.compute(cfg["n"]))\n'
            ).encode('utf-8'),
            'pkg/__init__.py': b'',
            'pkg/sub.py': b'def compute(x):\n    return x * 6\n',
        }
        zip_bytes = sfb.build_zip(files)

        with tempfile.TemporaryDirectory() as tmp:
            bundle = Path(tmp) / 'Demo.bdl'
            bundle.mkdir()
            (bundle / 'settings.json').write_text('{"n": 7}', encoding='utf-8')

            # Feed zip via stdin by rewriting only fdopen(3,'rb') -> sys.stdin.buffer for cross-OS test
            test_code = bootstrap.replace("with os.fdopen(3,'rb') as _f:\n _raw=_f.read()", "_raw=sys.stdin.buffer.read()")
            env = dict(os.environ)
            env['ZX_BUNDLE_DIR'] = str(bundle)
            env['ZX_ENTRY'] = 'main.py'
            env['ZX_PYTHON_MODULE_PATH'] = str(ROOT / 'layout' / 'usr' / 'share' / 'zxtouch' / 'python')

            proc = subprocess.run(
                [sys.executable, '-I', '-B', '-u', '-c', test_code],
                input=zip_bytes,
                capture_output=True,
                env=env,
                timeout=15,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr.decode('utf-8', 'replace'))
            self.assertIn('RESULT: 42', proc.stdout.decode('utf-8'))
            # No .py or __pycache__ leaked into bundle dir
            self.assertEqual(sorted(p.name for p in bundle.iterdir()), ['settings.json'])

            # Now test sanitized exception output (must NOT leak source code line)
            crash_zip = sfb.build_zip({'main.py': b'SECRET_TOKEN_LINE = "do_not_leak"\nraise RuntimeError("boom")\n'})
            proc2 = subprocess.run(
                [sys.executable, '-I', '-B', '-u', '-c', test_code],
                input=crash_zip,
                capture_output=True,
                env=env,
                timeout=15,
            )
            self.assertEqual(proc2.returncode, 1)
            err_text = proc2.stderr.decode('utf-8', 'replace')
            self.assertIn('Script failed: RuntimeError: boom', err_text)
            self.assertNotIn('SECRET_TOKEN_LINE', err_text)
            self.assertNotIn('do_not_leak', err_text)

    def test_security_hardening_and_task_id_hygiene(self):
        # 1. get-task-allow removed from all three entitlement files
        for rel in (
            'zxtouch/app-entitlements.plist',
            'layout/DEBIAN/postinst',
            'layout/DEBIAN/postinst-roothide',
        ):
            text = (ROOT / rel).read_text(encoding='utf-8')
            self.assertNotIn('get-task-allow', text, f'{rel} still contains get-task-allow')

        # 2. Protected bundles blocked in App list & RemoteDashboardServer
        dash = (ROOT / 'zxtouch/zxtouch/RemoteDashboardServer.m').read_text(encoding='utf-8')
        self.assertGreaterEqual(dash.count('ZXBundleIsProtected(bundlePath)'), 2)
        list_vc = (ROOT / 'zxtouch/zxtouch/ScriptListViewController.m').read_text(encoding='utf-8')
        self.assertIn('ZXBundleIsProtected(path)', list_vc)

        # 3. Port 6000 rejects non-loopback unless allow_remote_socket is enabled
        sock = (ROOT / 'pccontrol/SocketServer.xm').read_text(encoding='utf-8')
        self.assertIn('allow_remote_socket', sock)
        self.assertIn('if (!isLoopback && !zxRemoteSocketAllowed())', sock)

        # 4. TASK_CLOUD_SYNC does not collide with TASK_PADDLE_OCR (49)
        task_h = (ROOT / 'pccontrol/Task.h').read_text(encoding='utf-8')
        self.assertIn('#define TASK_PADDLE_OCR 49', task_h)
        self.assertIn('#define TASK_CLOUD_SYNC 50', task_h)

        # 5. SFBCrypto.m uses only public Apple APIs (no CCCryptorGCM private SPI)
        crypto_m = (ROOT / 'zxtouch-runner/SFBCrypto.m').read_text(encoding='utf-8')
        self.assertNotIn('CCCryptorGCM', crypto_m)
        self.assertIn('kSecKeyAlgorithmECDSASignatureMessageX962SHA256', crypto_m)
        self.assertIn('memset_s', crypto_m)

        # 6. Runner Makefile links Security and z, passes ZX_PLATFORM_VERSION
        runner_mk = (ROOT / 'zxtouch-runner/Makefile').read_text(encoding='utf-8')
        self.assertIn('SFBCrypto.m', runner_mk)
        self.assertIn('SFBExecutor.m', runner_mk)
        self.assertIn('CloudUpdater.m', runner_mk)
        self.assertIn('Security', runner_mk)
        self.assertIn('zxtouch-runner_LIBRARIES = z', runner_mk)

        # 7. Open-platform TOFU, offline key cache, 24h daemon reload, respring auto-resume, log rotation
        updater_m = (ROOT / 'zxtouch-runner/CloudUpdater.m').read_text(encoding='utf-8')
        self.assertIn('/api/updates/pubkey', updater_m)
        self.assertIn('.key.enc', updater_m)
        self.assertIn('kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly', updater_m)
        self.assertIn('SFBStageUpdateForBundle', updater_m)
        self.assertIn('SFBCommitStagedUpdate', updater_m)
        self.assertIn('.update_ready', updater_m)
        self.assertIn('SFBProbeServerCertificate', updater_m)
        self.assertIn('SFBTrustAndPinServerCertificate', updater_m)
        self.assertIn('server_ca.pem', updater_m)
        self.assertIn('"probe_cert"', updater_m)
        self.assertIn('"trust_cert"', updater_m)

        exec_m = (ROOT / 'zxtouch-runner/SFBExecutor.m').read_text(encoding='utf-8')
        self.assertIn('SFBIsDaemonModeEnabledForBundle', exec_m)
        self.assertIn('kSFBExitCodeGracefulReload', exec_m)
        self.assertIn('SFBPruneOldLogsLocked', exec_m)
        self.assertIn('kMaxSingleDayLogBytes', exec_m)

        play_xm = (ROOT / 'pccontrol/Play.xm').read_text(encoding='utf-8')
        self.assertIn('auto_resume_daemon', play_xm)
        self.assertIn('zxMaybeAutoResumeDaemonScript', play_xm)

        settings_m = (ROOT / 'zxtouch/zxtouch/Settings/SettingsPageViewController.m').read_text(encoding='utf-8')
        self.assertIn('auto_resume_daemon', settings_m)
        self.assertIn('bind_pubkey', settings_m)
        self.assertIn('reset_pubkey', settings_m)
        self.assertIn('probe_cert', settings_m)
        self.assertIn('trust_cert', settings_m)
        self.assertIn('promptAutoTrustServerCertificateResetPubKey:', settings_m)

        wf = (ROOT / '.github/workflows/build.yml').read_text(encoding='utf-8')
        self.assertNotIn('SFB_KEYS_HEADER_B64', wf)


if __name__ == '__main__':
    unittest.main()
