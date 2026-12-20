"""Static contracts for the one-command SpringBoard dashboard status sample."""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class DashboardStatusSnapshotTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.device = (ROOT / 'pccontrol/DeviceInfo.xm').read_text(encoding='utf-8')
        cls.header = (ROOT / 'pccontrol/DeviceInfo.h').read_text(encoding='utf-8')
        cls.task = (ROOT / 'pccontrol/Task.xm').read_text(encoding='utf-8')
        cls.server = (ROOT / 'pccontrol/SocketServer.xm').read_text(encoding='utf-8')
        cls.dashboard = (ROOT / 'zxtouch/zxtouch/RemoteDashboardServer.m').read_text(encoding='utf-8')

    def test_unique_subcommand_preserves_legacy_device_commands(self):
        self.assertIn('#define DEVICE_INFO_TASK_GET_DASHBOARD_SNAPSHOT 33', self.header)
        for old in ('DEVICE_INFO_TASK_GET_SCREEN_SIZE', 'DEVICE_INFO_TASK_GET_SCREEN_ORIENTATION',
                    'DEVICE_INFO_TASK_GET_BATTERY_INFO', 'DEVICE_INFO_TASK_GET_RUNTIME_STATUS'):
            self.assertIn('task == ' + old, self.device)

    def test_snapshot_skips_closed_request_at_main_block_entry(self):
        self.assertIn('ZXSocketClientClosedCheck clientClosed = zxSocketCurrentRequestClosedCheck();', self.device)
        self.assertIn('sample.enteredAt >= deadline || clientClosed()', self.device)
        self.assertIn('dispatch_async(dispatch_get_main_queue(), ^{', self.device)
        self.assertIn('dispatch_semaphore_wait(sample.done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))', self.device)
        self.assertIn('@property (nonatomic, strong) dispatch_semaphore_t done;', self.device)
        self.assertIn('mainQueue dashboardSnapshot wait=', self.device)
        self.assertIn('dashboardSnapshot timeout waiting for main queue', self.device)
        self.assertIn('if (screenInfo) [snapshot addEntriesFromDictionary:screenInfo];', self.device)
        self.assertIn('diagnosticsSampledAt', self.device)
        self.assertIn('sampledAt', self.device)
        self.assertIn('@"uiStale": @(!screenInfo)', self.device)
        self.assertIn('BOOL timedOut = NO;', self.device)
        self.assertIn('NSDictionary *screenInfo = timedOut ? nil : sample.info;', self.device)
        self.assertLess(self.device.index('if (timedOut) {'),
                        self.device.index('NSDictionary *screenInfo = timedOut ? nil : sample.info;'))
        self.assertLess(self.device.index('NSDictionary *screenInfo = timedOut ? nil : sample.info;'),
                        self.device.index('NSUInteger descriptorCount = 0;'))

    def test_resource_sample_omits_own_fd_and_marks_failures_unknown(self):
        self.assertIn('if (descriptorCount > 0) descriptorCount--;', self.device)
        self.assertIn('closedir(descriptors);', self.device)
        self.assertIn('descriptors ? @(descriptorCount) : [NSNull null]', self.device)
        self.assertIn('sampledThreads ? @(threadCount) : [NSNull null]', self.device)
        self.assertIn('threadResult == KERN_SUCCESS && (threadCount == 0 || threads != NULL)', self.device)
        self.assertIn('if (threads) {', self.device)
        self.assertIn('mach_port_deallocate(mach_task_self(), threads[i]);', self.device)
        self.assertIn('vm_deallocate(mach_task_self(), (vm_address_t)threads, threadCount * sizeof(thread_t));', self.device)

    def test_task_33_is_one_framed_json_reply(self):
        branch = self.task.split('else if (taskType == TASK_GET_DEVICE_INFO)', 1)[1].split(
            'else if (taskType == TASK_TOUCH_INDICATOR)', 1)[0]
        self.assertIn('strcmp((const char *)eventData, "33") == 0', branch)
        self.assertIn('if (snapshot) zxReplyJSON(snapshot, writeStreamRef);', branch)
        self.assertIn('Dashboard snapshot cancelled or unavailable', branch)
        self.assertIn('getDeviceInfoFromRawData(eventData', branch)

    def test_status_query_is_one_socket_with_three_second_total_deadline(self):
        query = self.dashboard.split('static NSData *ZXStatusQuerySnapshot(void)', 1)[1].split('\n#endif', 1)[0]
        self.assertIn('double deadline = ZXStatusClock() + 3.0;', query)
        self.assertIn('static const char command[] = "2533\\r\\n";', query)
        self.assertIn('bodyLength > 65536', query)
        self.assertGreaterEqual(query.count('ZXStatusWait(fd,'), 4)
        status = self.dashboard.split('- (NSDictionary *)status\n{', 1)[1].split('\n- (NSString *)recentLogs', 1)[0]
        self.assertIn('if (!self.statusInFlight)', status)
        self.assertIn('self.lastStatus = merged;', status)
        self.assertIn('self.lastQuerySucceeded = fresh != nil;', status)
        self.assertIn('querySucceeded = self.lastQuerySucceeded;', status)
        self.assertIn('status[@"serviceOnline"] = @(querySucceeded);', status)
        self.assertIn('status[@"stale"] = @(!querySucceeded || uiStale);', status)
        self.assertIn('sampleTime.doubleValue', status)
        self.assertIn('status[@"staleAgeSeconds"]', status)
        self.assertNotIn('dispatch_sync(dispatch_get_main_queue()', status)
        for old in ('@"251"', '@"252"', '@"2531"', '@"2532"'):
            self.assertNotIn(old, status)

    def test_socket_resource_snapshot_contains_timing_aggregates(self):
        for key in ('socketClients', 'socketRejectedTotal', 'slowQueuedTasks', 'slowExecutingTasks',
                    'queueLastTaskCode', 'executionLastTaskCode', 'queueTaskCount', 'queueTotalMs',
                    'queueLastMs', 'queueMaxMs', 'executionTaskCount', 'executionTotalMs',
                    'executionLastMs', 'executionMaxMs'):
            self.assertIn('@"' + key + '"', self.server)
        self.assertIn('zxRecordTaskDuration(&zxQueuedTaskCount', self.server)
        self.assertIn('zxRecordTaskDuration(&zxExecutedTaskCount', self.server)
        self.assertIn('@synchronized (zxTimingPairLock()) {', self.server)
        self.assertIn('zxLastQueuedTaskCode = taskCode;\n                        zxLastQueueMs =', self.server)
        self.assertIn('zxLastExecutedTaskCode = taskCode;\n                        zxLastExecutionMs =', self.server)


if __name__ == '__main__':
    unittest.main()
