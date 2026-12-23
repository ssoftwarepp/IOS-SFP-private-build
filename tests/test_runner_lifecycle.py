from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parent.parent
RUNNER = ROOT / 'pccontrol' / 'Runner.xm'


class RunnerLifecycleTests(unittest.TestCase):
    def test_replacement_wakes_jobs_from_prior_runner(self):
        source = RUNNER.read_text(encoding='utf-8')
        register = source.split('void zxRunnerRegister(', 1)[1].split('void zxRunnerHandleEvent(', 1)[0]
        self.assertIn('gRunnerStream && gRunnerStream != stream', register)
        self.assertIn('orphaned = gRunnerJobs.allValues;', register)
        self.assertLess(register.index('job.finished = YES;'), register.index('gRunnerStream = stream;'))
        self.assertLess(register.index('[gRunnerLock unlock];'),
                        register.index('dispatch_semaphore_signal(job.signal);'))
        self.assertIn('[gRunnerWriteLock lock];', register)
        self.assertIn('CFRetain(previousStream);', register)
        self.assertIn('zxSocketDisconnectClient(previousStream);', register)
        self.assertIn('CFRelease(previousStream);', register)
        self.assertLess(register.index('[gRunnerWriteLock unlock];'),
                        register.index('zxSocketDisconnectClient(previousStream);'))
        socket = (ROOT / 'pccontrol' / 'SocketServer.xm').read_text(encoding='utf-8')
        self.assertIn('void zxSocketDisconnectClient(CFWriteStreamRef client)', socket)
        self.assertIn('zxCloseSocketClient(read, YES);', socket)

    def test_runner_spawn_and_disconnect_are_linearized(self):
        source = (ROOT / 'zxtouch-runner' / 'main.m').read_text(encoding='utf-8')
        spawn = source.split('static void runJob(', 1)[1].split('static void handleLine(', 1)[0]
        locked = spawn.split('pthread_mutex_lock(&gLock);', 1)[1].split('pthread_mutex_unlock(&gLock);', 1)[0]
        self.assertIn('generation == gGeneration && gSock >= 0', locked)
        self.assertIn('posix_spawn(&pid, gShellPath, &actions, &attrs, argv, environ)', locked)
        self.assertIn('[gGroups addObject:@(pid)];', locked)
        disconnect = source.split('for (;;) {\n        @autoreleasepool {', 1)[1]
        disconnect = disconnect.split('pthread_mutex_lock(&gLock);\n            gSock = -1;', 1)[1]
        disconnect = disconnect.split('pthread_mutex_unlock(&gLock);', 1)[0]
        self.assertIn('++gGeneration;', disconnect)
        self.assertIn('for (NSNumber *pgid in gGroups) kill(-pgid.intValue, SIGKILL);', disconnect)
        reap = source.split('waited = waitpid(pid, &status, 0);', 1)[1].split('sendLine(generation, [NSString stringWithFormat:@"41DONE', 1)[0]
        self.assertLess(reap.index('kill(-pid, SIGKILL);'),
                        reap.index('[gGroups removeObject:@(pid)];'))
        self.assertIn('setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, sizeof(sendTimeout));', source)

    def test_send_refuses_previous_connection(self):
        source = RUNNER.read_text(encoding='utf-8')
        send = source.split('static BOOL zxRunnerSend(', 1)[1].split('void zxRunnerRegister(', 1)[0]
        self.assertIn('stream && stream == gRunnerStream', send)
        self.assertLess(send.index('[gRunnerWriteLock lock];'), send.index('[gRunnerLock lock];'))

    def test_jetsam_priority_and_orphan_script_kill_active_contracts(self):
        for rel in ('layout/DEBIAN/postinst', 'layout/DEBIAN/postinst-roothide'):
            plist = (ROOT / rel).read_text(encoding='utf-8')
            self.assertIn('<key>POSIXSpawnType</key>', plist, rel)
            self.assertIn('<key>EnablePressuredExit</key>', plist, rel)
            self.assertIn('<key>JetsamPriority</key>', plist, rel)
            self.assertIn('<key>ActiveSoftMemoryLimit</key>', plist, rel)
            self.assertIn('<key>com.apple.private.memorystatus</key>', plist, rel)
            self.assertIn('zxtouch-runner-ent.plist', plist, rel)

        runner_main = (ROOT / 'zxtouch-runner' / 'main.m').read_text(encoding='utf-8')
        self.assertIn('active_script.json', runner_main)
        self.assertIn('terminatePersistedOrphanScript(@"startup_recovery")', runner_main)
        self.assertIn('[parts[0] isEqualToString:@"KILL_ACTIVE"]', runner_main)
        self.assertIn('memorystatus_control', runner_main)
        self.assertIn('applyRunnerJetsamProtection();', runner_main)

        script_player = (ROOT / 'pccontrol' / 'ScriptPlayer.xm').read_text(encoding='utf-8')
        self.assertIn('consecutiveRunnerDrops', script_player)
        self.assertIn('zxtouch-runner reconnected; seamlessly resuming', script_player)

        runner_xm = RUNNER.read_text(encoding='utf-8')
        self.assertIn('BOOL zxRunnerKillActive(void)', runner_xm)
        self.assertIn('zxRunnerSend(stream, @"KILL_ACTIVE")', runner_xm)

        play_xm = (ROOT / 'pccontrol' / 'Play.xm').read_text(encoding='utf-8')
        self.assertIn('zxRunnerKillActive()', play_xm)

        popup_xm = (ROOT / 'pccontrol' / 'Popup.xm').read_text(encoding='utf-8')
        stop_playing = popup_xm.split('- (void) stopPlaying {', 1)[1].split('- (void) stopAction {', 1)[0]
        self.assertNotIn('if (!isScriptPlaying())', stop_playing)
        self.assertIn('stopScriptPlaying(&err);', stop_playing)


if __name__ == '__main__':
    unittest.main()
