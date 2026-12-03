from pathlib import Path
import unittest


SOURCE = Path(__file__).resolve().parent.parent / 'pccontrol'
TREE = SOURCE / 'AccessibilityTree.xm'
POINT = SOURCE / 'PointCapture.inc'


class AXRuntimeStateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.source = TREE.read_text(encoding='utf-8')
        cls.point = POINT.read_text(encoding='utf-8')
        cls.initializer = cls.source.split('static void zxInitializeLegacyRuntime(void)\n{', 1)[1].split(
            '\nNSData *zxCopyAccessibilityTreeWithBudget', 1)[0]
        cls.capture = cls.source.split('NSData *zxCopyAccessibilityTreeWithBudget', 1)[1].split(
            '// Task34 has its own pinned runtime', 1)[0]

    def test_legacy_symbols_only_written_during_once_initialization(self):
        self.assertIn('dispatch_once(&zxLegacyRuntimeOnce, ^{ zxInitializeLegacyRuntime(); });', self.capture)
        for name in ('zxCreateApplication', 'zxCopyAttribute', 'zxSetRequestingClient',
                     'zxValueTypeID', 'zxValueType', 'zxValueGet', 'zxAssociatePID',
                     'zxSetMessagingTimeout', 'zxFocusedPID'):
            with self.subTest(name=name):
                self.assertRegex(self.initializer, rf'\b{name}\s*=')
                self.assertNotRegex(self.capture, rf'\b{name}\s*=')
        self.assertLess(self.capture.index('dispatch_once(&zxLegacyRuntimeOnce'),
                        self.capture.index('ZXFocusedPID focusedPID = zxFocusedPID;'))
        self.assertNotIn('@synchronized(captureLock)', self.capture)

    def test_dlopen_refs_balanced_or_pinned_once(self):
        self.assertEqual(self.initializer.count('dlopen('), 2)
        self.assertIn('if (frontBoard) zxFocusedPID', self.initializer)
        self.assertIn('if (nextCreate && nextCopy) {', self.initializer)
        self.assertRegex(self.initializer, r'zxSetMessagingTimeout = .*?;\s*//.*?\n\s*break;')
        self.assertIn('dlclose(candidate);', self.initializer)
        self.assertNotIn('dlclose(frontBoard)', self.source)
        self.assertNotIn('dlclose(candidate)', self.capture)
        self.assertNotIn('dlopen(', self.capture)

    def test_main_thread_never_waits_on_legacy_lock(self):
        self.assertIn('if ([NSThread isMainThread]) readForegroundPID();', self.capture)
        self.assertIn('dispatch_sync(dispatch_get_main_queue(), readForegroundPID);', self.capture)
        self.assertIn('void (^readForegroundPID)(void) = ^{\n        if (clientClosed())', self.capture)
        self.assertIn('BOOL isSelfPID = (pid == getpid());', self.capture)
        self.assertIn('if ([NSThread isMainThread] || !isSelfPID) capture();', self.capture)
        self.assertIn('dispatch_sync(dispatch_get_main_queue(), capture);', self.capture)
        self.assertIn('void (^capture)(void) = ^{\n            if (clientClosed())', self.capture)
        self.assertIn('zxUnpackFocusedPID(focusedPID)', self.capture)
        self.assertNotIn('@synchronized', self.capture)
        self.assertNotIn('dispatch_sync', self.initializer)

    def test_task32_34_contracts_remain_separate(self):
        self.assertIn('"mode": @"legacy"', self.capture)
        self.assertIn('for (NSUInteger attempt = 0; attempt < 4; ++attempt)', self.capture)
        self.assertIn('tree = zxNode(application, 0, &count, &candidateCount, &limitReached, budget, sourceCounts, attrScope, probeCounts);', self.capture)
        self.assertIn('#include "PointCapture.inc"', self.source)
        self.assertIn('dispatch_once(&zxPointRuntimeOnce, ^{ zxPointInit(); });', self.point)
        self.assertIn('dispatch_async(zxPointWorkerQueue, ^{', self.point)
        self.assertNotRegex(self.point, r'\bzx(?:CopyAttribute|ValueTypeID|ValueType|ValueGet|SetRequestingClient)\s*=')


if __name__ == '__main__':
    unittest.main()
