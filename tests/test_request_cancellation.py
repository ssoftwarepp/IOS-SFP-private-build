"""Source contracts for per-client cancellation and bounded pasteboard replies."""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class RequestCancellationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.task = (ROOT / 'pccontrol/Task.xm').read_text(encoding='utf-8')
        cls.socket = (ROOT / 'pccontrol/SocketServer.xm').read_text(encoding='utf-8')
        cls.screen = (ROOT / 'pccontrol/Screen.xm').read_text(encoding='utf-8')

    def test_screen_main_block_uses_worker_captured_client_token(self):
        method = self.screen.split('+ (int)getScreenOrientation', 1)[1].split('+ (CGFloat)getScreenWidth', 1)[0]
        self.assertIn('ZXSocketClientClosedCheck clientClosed = zxSocketCurrentRequestClosedCheck();', method)
        self.assertLess(method.index('if (!clientClosed())'), method.index('SpringBoard *springboard', method.index('dispatch_async')))
        self.assertEqual(method.count('zxSocketCurrentRequestClosedCheck()'), 1)
        self.assertIn('dispatch_async(dispatch_get_main_queue(), ^{', method)
        self.assertIn('dispatch_semaphore_wait(done, limit)', method)
        self.assertIn('mainQueue screenOrientation timeout=0.300s fallback=', method)
        self.assertIn('mainQueue screenOrientation wait=', method)

    def test_objcpp_calloc_has_explicit_pointer_cast(self):
        self.assertIn('volatile int32_t *requestState = (volatile int32_t *)calloc(3, sizeof(*requestState));', self.task)

    def test_queued_operation_is_cancelled_before_entry(self):
        self.assertIn('ZXSocketClientClosedCheck clientClosed = zxSocketCurrentRequestClosedCheck();', self.task)
        self.assertIn('__sync_bool_compare_and_swap(&requestState[0], 0, 1) && !clientClosed()', self.task)
        self.assertIn('__sync_bool_compare_and_swap(&requestState[0], 0, 2)', self.task)
        self.assertIn('return ZXPasteboardResultCancelled;', self.task)

    def test_started_operation_is_bounded_and_reports_unknown(self):
        self.assertEqual(self.task.count('dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC))'), 2)
        self.assertNotIn('DISPATCH_TIME_FOREVER', self.task)
        self.assertIn('ZXPasteboardResultStartedUnknown', self.task)
        self.assertEqual(self.task.count('Clipboard operation started; completion unknown'), 2)

    def test_exception_signals_and_releases_once_with_failure_reply(self):
        async_block = self.task.split('dispatch_async(queue, ^{', 1)[1].split('\n        });', 1)[0]
        self.assertIn('@try {', async_block)
        self.assertIn('@catch (NSException *exception)', async_block)
        self.assertIn('requestState[2] = -1;', async_block)
        final = async_block.split('@finally {', 1)[1]
        self.assertEqual(final.count('dispatch_semaphore_signal(finished);'), 1)
        self.assertEqual(final.count('free((void *)requestState);'), 1)
        self.assertEqual(self.task.count('Clipboard operation failed'), 2)

    def test_completed_operation_only_reads_finished_result(self):
        self.assertIn('requestState[2] = 1;', self.task)
        self.assertIn('dispatch_semaphore_signal(finished);', self.task)
        self.assertIn('if (result == ZXPasteboardResultCompleted) zxReplyJSON(@{@"text": text}', self.task)
        self.assertIn('if (result == ZXPasteboardResultCompleted) notifyClient((UInt8 *)"0\\r\\n"', self.task)
        self.assertIn('if (__sync_sub_and_fetch(&requestState[1], 1) == 0) free((void *)requestState);', self.task)
        self.assertIn('[NSThread currentThread].threadDictionary[zxRequestClosedKey] = requestClosed;', self.socket)
        self.assertIn('removeObjectForKey:zxRequestClosedKey', self.socket)


if __name__ == '__main__':
    unittest.main()
