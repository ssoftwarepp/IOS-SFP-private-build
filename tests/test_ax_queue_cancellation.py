"""Source contracts for AX queued cancellation and main-queue wait telemetry."""
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent / "pccontrol"


class AXQueueCancellationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.legacy = (ROOT / "AccessibilityTree.xm").read_text(encoding="utf-8")
        cls.visible = (ROOT / "Visible2095Capture.inc").read_text(encoding="utf-8")
        cls.socket = (ROOT / "SocketServer.xm").read_text(encoding="utf-8")

    def test_socket_token_is_captured_on_request_worker(self):
        self.assertIn('threadDictionary[zxRequestClosedKey] = requestClosed;', self.socket)
        self.assertIn('return state.closed;', self.socket)
        self.assertIn('clock_gettime(CLOCK_MONOTONIC, &now);', self.legacy)
        self.assertEqual(self.legacy.count('static double zxAXQueueMonotonicSeconds(void)'), 1)
        self.assertEqual(self.legacy.count('zxSocketCurrentRequestClosedCheck()'), 1)
        self.assertEqual(self.visible.count('zxSocketCurrentRequestClosedCheck()'), 1)
        for source in (self.legacy, self.visible):
            self.assertRegex(source, r'ZXSocketClientClosedCheck clientClosed = zxSocketCurrentRequestClosedCheck\(\);\s*if \(clientClosed\(\)\) return nil;')

    def test_all_three_main_blocks_check_token_before_capture(self):
        for source, name in ((self.legacy, 'readForegroundPID'),
                             (self.legacy, 'capture'), (self.visible, 'runCapture')):
            with self.subTest(block=name):
                body = source.split('void (^' + name + ')(void) = ^{', 1)[1]
                first = body.strip().splitlines()[0].strip()
                self.assertRegex(first, r'^if \(clientClosed\(\)\) \{ .* return; \}$')
                self.assertNotIn('zxSocketCurrentRequestClosedCheck()', body.split('};', 1)[0])

    def test_legacy_retry_ends_on_closed_without_ax_failure(self):
        self.assertRegex(self.legacy, r'for \(NSUInteger attempt = 0; attempt < maxAttempts; \+\+attempt\) \{\s*if \(clientClosed\(\)\) return nil;')
        self.assertRegex(self.legacy, r'if \(clientClosed\(\)\) return nil;\s*if \(count > 1')
        self.assertIn('if (attempt + 1 < maxAttempts && ![NSThread isMainThread]) usleep(delays[attempt < 3 ? attempt : 2]);', self.legacy)
        self.assertIn('const useconds_t delays[] = {150000, 450000, 900000};', self.legacy)

    def test_wait_measures_dispatch_entry_and_logs_on_worker(self):
        for source, call, label in ((self.legacy, 'readForegroundPID', 'AX foregroundPID'),
                                    (self.legacy, 'capture', 'AX capture'),
                                    (self.visible, 'runCapture', 'AX visible2095')):
            with self.subTest(call=call):
                sync = 'dispatch_sync(dispatch_get_main_queue(), ' + call + ');'
                self.assertIn(sync, source)
                worker = source.split(sync, 1)[1].split('\n    }', 1)[0]
                self.assertRegex(worker, r'queueWait = \w+ - submittedAt;')
                self.assertIn('if (queueWait > 1.0)', worker)
                self.assertIn('zxAppendRuntimeLog([NSString stringWithFormat:@"IOS-SFP mainQueue ' + label + ' wait=%.3fs", queueWait]);', worker)
                self.assertRegex(source, r'void \(\^' + call + r'\)\(void\) = \^\{\s*if \(clientClosed\(\)\) \{ \w+ = zxAXQueueMonotonicSeconds\(\); return; \}\s*\w+ = zxAXQueueMonotonicSeconds\(\);')
                self.assertIn('double submittedAt = zxAXQueueMonotonicSeconds();', source)
                self.assertLess(source.index('submittedAt = ', source.index('void (^' + call + ')')),
                                source.index(sync, source.index('void (^' + call + ')')))

    def test_visible_cancel_skips_failure_and_serialization(self):
        start = self.visible.index('dispatch_sync(dispatch_get_main_queue(), runCapture);')
        tail = self.visible[start:]
        self.assertRegex(tail, r'if \(clientClosed\(\)\) return nil;\s*if \(capture.failure\)')
        self.assertIn('if (!zxVisibleWithinBudget(capture))', self.visible)
        self.assertIn('capture.deadline = capture.captureStarted + budget;', self.visible)


if __name__ == '__main__':
    unittest.main()
