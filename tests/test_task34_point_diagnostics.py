"""Task34 point-only framing and source-contract cases; native/device tests run separately."""
import json
import socket
from pathlib import Path
import unittest
from test_ax_elements import make_device, framed_response
from zxtouch.client import zxtouch
from zxtouch import tasktypes

ROOT = Path(__file__).resolve().parent.parent
CLIENT = ROOT / 'layout/usr/share/zxtouch/python/zxtouch/client.py'
NATIVE = ROOT / 'pccontrol/PointCapture.inc'
ENTRY = ROOT / 'pccontrol/AccessibilityTree.xm'
TASK = ROOT / 'pccontrol/Task.xm'


class PointProtocol(unittest.TestCase):
    def test_point_success_and_next_packet(self):
        obj = {"pid": 42, "element": {"role": "AXButton", "label": "中文😀"}}
        next_packet = framed_response({"after": True})
        device = make_device([framed_response(obj) + next_packet])
        self.assertEqual(device.get_element_at_point(10, 20), obj)
        self.assertEqual(device._recv_buffer, next_packet)
        self.assertEqual(device.s.gettimeout(), None)
        self.assertEqual(device._json_query(tasktypes.TASK_MASKED_TEMPLATE_MATCH, {}), {"after": True})

    def test_error_and_next_packet(self):
        response = b'-1;;AXPOINT-20261203-01/task34/v7 diagnostics={"label":"a\\u003Bb"}\r\n'
        next_packet = framed_response({"after": 2})
        device = make_device([response + next_packet])
        with self.assertRaisesRegex(RuntimeError, 'AXPOINT-20261203-01'):
            device.get_element_at_point(1, 2)
        self.assertEqual(device._recv_buffer, next_packet)
        self.assertIsNone(device.s.gettimeout())
        self.assertEqual(device._json_query(tasktypes.TASK_MASKED_TEMPLATE_MATCH, {}), {"after": 2})

    def test_header_exact_limit_and_overflow(self):
        device = make_device([b'-1;;' + b'a' * (65536 - 6) + b'\r\n'])
        with self.assertRaises(RuntimeError):
            device.get_element_at_point(1, 2)
        self.assertFalse(device.s.closed)
        device = make_device([b'-1;;' + b'a' * (65537 - 6) + b'\r\n'])
        with self.assertRaisesRegex(RuntimeError, 'header exceeds'):
            device.get_element_at_point(1, 2)
        self.assertTrue(device.s.closed)
        self.assertEqual(device._recv_buffer, b'')

    def test_unterminated_header_and_bad_length_close(self):
        for packet in (b'X' * 65537, b'0;;application/json;;not-a-number\r\n'):
            with self.subTest(packet=packet[:20]):
                device = make_device([packet])
                with self.assertRaises(RuntimeError):
                    device.get_element_at_point(1, 2)
                self.assertTrue(device.s.closed)

    def test_point_body_boundary(self):
        for size, valid in ((65536, True), (65537, False)):
            body = json.dumps({"text": "x" * (size - 11)}, separators=(',', ':')).encode()
            assert len(body) == size
            device = make_device([b'0;;application/json;;%d\r\n' % size + body])
            if valid:
                self.assertEqual(len(device.get_element_at_point(1, 2)['text']), size - 11)
            else:
                with self.assertRaisesRegex(RuntimeError, 'length'):
                    device.get_element_at_point(1, 2)
                self.assertTrue(device.s.closed)

    def test_real_socketpair_keeps_protocol_exception_after_close(self):
        client, server = socket.socketpair()
        try:
            device = zxtouch.__new__(zxtouch)
            device.s = client
            device._recv_buffer = bytearray()
            server.sendall(b'0;;application/json;;invalid\r\n')
            with self.assertRaisesRegex(RuntimeError, 'Malformed JSON response length'):
                device.get_element_at_point(1, 2)
            self.assertEqual(client.fileno(), -1)
        finally:
            client.close()
            server.close()

    def test_real_socketpair_oversize_exception_after_close(self):
        client, server = socket.socketpair()
        try:
            device = zxtouch.__new__(zxtouch)
            device.s = client
            device._recv_buffer = bytearray(b'X' * 65537)
            with self.assertRaisesRegex(RuntimeError, 'header exceeds 65536'):
                device.get_element_at_point(1, 2)
            self.assertEqual(client.fileno(), -1)
        finally:
            client.close()
            server.close()

    def test_other_tasks_keep_default_limits(self):
        device = make_device([framed_response({"ok": True})])
        self.assertEqual(device._json_query(tasktypes.TASK_MASKED_TEMPLATE_MATCH, {}), {"ok": True})
        self.assertFalse(device.s.closed)


class NativeContract(unittest.TestCase):
    def test_unique_direct_hit_and_private_create(self):
        source = NATIVE.read_text(encoding='utf-8')
        entry = ENTRY.read_text(encoding='utf-8')
        self.assertIn('#include "PointCapture.inc"', entry)
        self.assertEqual(entry.count('NSData *zxCopyAccessibilityElementAtPoint('), 0)
        self.assertIn('"_AXUIElementCreateAppElementWithPid"', source)
        self.assertIn('"AXUIElementCopyElementAtPosition"', source)
        self.assertIn('CopyElementAtPositionWithParams', source)
        self.assertIn('ZXPointHitWithParams', source)
        self.assertNotIn('dlclose(', source.replace('Never dlclose(', ''))
        self.assertNotIn('zxCopyAttribute =', source)

    def test_process_state_fallback_precedes_desktop_fallback(self):
        source = NATIVE.read_text(encoding='utf-8')
        resolver = source.split('static pid_t zxPointResolveForegroundPID(', 1)[1].split(
            'static void zxPointAssociatePID(', 1)[0]
        direct = resolver.index('pid_t pid = zxPIDFromObject(foreground)')
        state = resolver.index('pid_t statePID = zxPIDFromObject(state)')
        desktop = resolver.index('pid = getpid()')
        self.assertLess(direct, state)
        self.assertLess(state, desktop)
        self.assertIn('[foreground respondsToSelector:@selector(processState)]', resolver)
        self.assertIn('[bundle isEqualToString:@"com.apple.springboard"]', resolver)
        capture = source.split('static void zxPointCapture(', 1)[1]
        self.assertIn('zxPointClaim(c,3405,nil)', capture)
        self.assertIn('AXPOINT-20261203-01/task34/v7', source)

    def test_frontboard_focused_pid_always_runs_on_main_queue(self):
        source = NATIVE.read_text(encoding='utf-8')
        capture = source.split('static void zxPointCapture(', 1)[1].split('// The fallback uses', 1)[0]
        self.assertNotIn('r->focused()', capture)
        self.assertNotIn('zxUnpackFocusedPID(r->focused)', capture)
        self.assertIn('zxPointFocusedPIDOnMain(r)', capture)
        helper = source.split('static pid_t zxPointFocusedPIDOnMain(', 1)[1].split(
            'static pid_t zxPointResolveForegroundPID(', 1)[0]
        self.assertIn('dispatch_sync(dispatch_get_main_queue()', helper)
        self.assertIn('zxUnpackFocusedPID(r->focused)', helper)
        resolver = source.split('static pid_t zxPointResolveForegroundPID(', 1)[1].split(
            'static void zxPointAssociatePID(', 1)[0]
        lookup_pos = resolver.index('void (^lookup)(void) = ^{')
        focused_pos = resolver.index('zxUnpackFocusedPID(r->focused)')
        self.assertGreater(focused_pos, lookup_pos)

    def test_deadline_and_ownership_paths(self):
        source = NATIVE.read_text(encoding='utf-8')
        header = (ROOT / 'pccontrol/PointDeadline.h').read_text(encoding='utf-8')
        self.assertIn('zxPointQueueNS = 750000000ULL', header)
        self.assertIn('zxPointTotalNS = 3000000000ULL', header)
        self.assertIn('zxPointReserveNS = 250000000ULL', header)
        self.assertIn('zxPointMaxCallTimeoutSec = 2.0', header)
        self.assertIn('mach_continuous_time()', source)
        self.assertIn('if (!workerSubmitted) zxPointFinish(c);', source)
        self.assertIn('if (!completionSubmitted) zxPointFinish(c);', source)
        self.assertIn('if (element) { CFRelease(element); element=NULL; }', source)
        self.assertIn('if (app) { CFRelease(app); app=NULL; }', source)
        self.assertIn('if (systemRoot) { CFRelease(systemRoot); systemRoot=NULL; }', source)
        self.assertIn('if (hitStatus != 0)', source)
        self.assertIn('atomic_compare_exchange_strong_explicit', source)

    def test_retry_refreshes_pid_and_uses_direct_system_fallback_only(self):
        source = NATIVE.read_text(encoding='utf-8')
        capture = source.split('static void zxPointCapture(', 1)[1].split('// The fallback uses', 1)[0]
        self.assertIn('zxPointIsRetryableStatus(hitStatus)', capture)
        self.assertIn('status == -25202 || status == -25204 || status == -25215', source)
        self.assertEqual(capture.count('r->hit(app,&element,(float)c->point.x,(float)c->point.y)'), 2)
        self.assertEqual(capture.count('r->create(c->pid)'), 2)
        self.assertEqual(capture.count('zxPointResolveForegroundPID(r)'), 2)
        self.assertIn('usleep(100000)', capture)
        self.assertNotIn('r->hitWithParams(', capture)
        self.assertNotIn('r->hitWithParams(systemRoot,&element,1', source)
        self.assertNotIn('r->hitWithParams(app,&element,1', source)
        self.assertIn('systemRoot = r->createSystemWide();', capture)
        self.assertIn('r->hit(systemRoot, &sysElement, (float)c->point.x, (float)c->point.y)', capture)
        self.assertIn('AXUIElementGetPid', source)
        self.assertIn('applicationWithParamsStatus', source)
        self.assertIn('systemWithParamsStatus', source)
        self.assertIn('app=r->create(c->pid)', source)
        self.assertIn('"directRetryStatus"', source)
        self.assertIn('"directRetryTried"', source)
        self.assertIn('"backoffApplied"', source)
        self.assertIn('"outOfLogicalBounds"', source)
        for field in ('applicationHitStatus', 'systemHitStatus', 'systemRootSymbol',
                      'systemRootAvailable', 'systemRootTried', 'hitRoot',
                      'allowSystemWide', 'retryPid', 'hitPid'):
            self.assertIn('@"' + field + '"', source)
        self.assertNotIn('AXChildren', source)

    def test_wire_only_task34_branch(self):
        source = TASK.read_text(encoding='utf-8')
        self.assertIn('if (taskType == TASK_ACCESSIBILITY_AT_POINT) {', source)
        self.assertIn('AXPOINT-20261203-01/task34/v7 stage=protocol-size', source)
        self.assertIn('zxCopyAccessibilityElementAtPointWithOptions', source)
        self.assertIn('line.length <= 65536', source)
        self.assertIn('result.length > 65536', source)
        client = CLIENT.read_text(encoding='utf-8')
        self.assertIn('header_limit=65536, response_limit=65536', client)

    def test_client_point_options_and_tree_fallback(self):
        import base64
        device = make_device([framed_response({"pid": 10, "element": {"role": "AXButton"}})])
        res = device.get_element_at_point(
            120, 240, coord_unit="physical", budget_ms=5000,
            attr_scope="both", allow_system_wide=False)
        self.assertEqual(res["pid"], 10)
        raw = device.s.sent[0].decode('utf-8').strip()
        self.assertTrue(raw.startswith('34'))
        sent_payload = json.loads(base64.b64decode(raw[2:]).decode('utf-8'))
        self.assertEqual(sent_payload, {
            "x": 120, "y": 240, "coordUnit": "physical",
            "budgetMs": 5000, "attrScope": "both", "allowSystemWide": False,
        })
        # Tree geometry fallback when native hit-test returns -25204
        tree = {
            "pid": 88,
            "root": {
                "role": "AXApplication",
                "frame": {"x": 0, "y": 0, "width": 375, "height": 667},
                "children": [
                    {"role": "AXElement", "label": "跳过",
                     "frame": {"x": 300, "y": 10, "width": 60, "height": 30}, "children": []},
                    {"role": "AXElement", "label": "大背景",
                     "frame": {"x": 0, "y": 0, "width": 375, "height": 100}, "children": []},
                ],
            },
        }
        device2 = make_device([
            b'-1;;AXPOINT-20261203-01/task34/v7 stage=native-hit-test code=3407 axStatus=-25204 diagnostics={}\r\n',
            framed_response(tree),
        ])
        fb = device2.get_element_at_point(320, 20, fallback_tree=True)
        self.assertEqual(fb["element"]["label"], "跳过")
        self.assertEqual(fb["diagnostics"]["hitMode"], "tree-geometry-fallback")

    def test_dashboard_has_point_test_panel(self):
        html = (ROOT / 'zxtouch/zxtouch/http/index.html').read_text(encoding='utf-8')
        for control in ('axClickMode', 'axShotOnly', 'axPointX', 'axPointY', 'axPointUnit',
                        'axPointAttrScope', 'axPointBudget', 'axPointSystemWide',
                        'axPointTest', 'axPointCopyCode', 'axPointStatus', 'axPointScreenInfo'):
            self.assertIn(f'id="{control}"', html)
        self.assertIn("postJSON('/api/ax/point', payload)", html)
        advanced = (ROOT / 'zxtouch/zxtouch/AdvancedTools.inc').read_text(encoding='utf-8')
        for field in ('coordUnit', 'budgetMs', 'attrScope', 'allowSystemWide'):
            self.assertIn(f'@"{field}"', advanced)


if __name__ == '__main__':
    unittest.main()
