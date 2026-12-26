import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class SocketResourceCleanupTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = (ROOT / 'pccontrol/SocketServer.xm').read_text(encoding='utf-8')
        cls.client = (ROOT / 'app/iossfp/Socket.m').read_text(encoding='utf-8')

    def test_disconnect_drains_replies_before_closing_socket(self):
        source = self.server
        self.assertIn('if (state.closed && !cancel) cancel = YES;', source)
        self.assertIn('if (!cancel) zxProcessPendingCommands(readStream);', source)
        self.assertIn('if (state.eof)', source)
        self.assertIn('state.queued == 0', source)
        self.assertIn('CFReadStreamUnscheduleFromRunLoop(readStream, state.runLoop, kCFRunLoopCommonModes);', source)
        self.assertIn('CFReadStreamClose(readStream);', source)
        self.assertIn('CFRelease(readStream);', source)
        self.assertIn('state.closed = YES;', source)
        self.assertIn('dispatch_async(clientQueue, ^{\n        @synchronized (state) {', source)
        self.assertIn('CFWriteStreamClose(writeStream);\n            CFRelease(writeStream);', source)
        self.assertIn('close(socketHandle.intValue);', source)
        self.assertIn('if (!state.closed) {', source)
        self.assertIn('processTask((UInt8 *)[nullTerminatedCommand mutableBytes], clientWriteStream);', source)
        self.assertIn('if (hasRead < 0 || CFReadStreamGetStatus(stream) == kCFStreamStatusAtEnd)', source)

    def test_accepted_socket_is_closed_exactly_once(self):
        source = self.server
        self.assertIn('CFReadStreamSetProperty(clientReadStream, kCFStreamPropertyShouldCloseNativeSocket, kCFBooleanFalse)', source)
        self.assertIn('CFWriteStreamSetProperty(clientWriteStream, kCFStreamPropertyShouldCloseNativeSocket, kCFBooleanFalse)', source)
        self.assertIn('[socketClientHandles setObject:@(nativeSocketHandle)', source)
        self.assertIn('if (clientReadStream) CFRelease(clientReadStream);', source)
        self.assertIn('if (clientWriteStream) CFRelease(clientWriteStream);', source)
        self.assertIn('if (!CFReadStreamOpen(clientReadStream) || !CFWriteStreamOpen(clientWriteStream))', source)
        self.assertIn('if (!CFReadStreamSetClient(clientReadStream, streamEvents, readStream, &context))', source)
        self.assertIn('close(nativeSocketHandle);', source)

    def test_bounded_queue_preserves_pending_commands_and_resumes(self):
        source = self.server
        self.assertIn('static const NSUInteger zxMaxQueuedCommands = 32;', source)
        self.assertIn('static const NSUInteger zxMaxPendingCommandBytes = 16 * 1024 * 1024;', source)
        self.assertIn('state.queued < zxMaxQueuedCommands', source)
        self.assertIn('zxSetReadEvents(readStream, kCFStreamEventEndEncountered |', source)
        self.assertIn('zxProcessPendingCommands(readStream);', source)
        self.assertIn('zxSetReadEvents(readStream, kCFStreamEventHasBytesAvailable |', source)
        self.assertIn('CFReadStreamHasBytesAvailable(readStream)', source)
        self.assertIn('CFReadStreamSetClient(stream, events, readStream, &context);', source)
        self.assertIn('if (pendingData.length > zxMaxPendingCommandBytes + 1)', source)
        self.assertIn('if (pendingData.length > zxMaxPendingCommandBytes + 1)\n        zxCloseSocketClient(readStream, YES);', source)
        self.assertIn('state.scanOffset = pendingData.length ? pendingData.length - 1 : 0;', source)
        self.assertIn('if (zxOpenSocketClients >= zxMaxSocketClients)', source)

    def test_runner_writes_and_disconnect_share_lock_order(self):
        runner = (ROOT / 'pccontrol/Runner.xm').read_text(encoding='utf-8')
        send = runner[runner.index('static BOOL zxRunnerSend('):runner.index('void zxRunnerRegister(')]
        self.assertLess(send.index('[gRunnerWriteLock lock];'), send.index('[gRunnerLock lock];'))
        self.assertIn('stream && stream == gRunnerStream', send)
        closed = runner[runner.index('void zxRunnerStreamClosed('):runner.index('BOOL zxRunnerWaitAvailable(')]
        self.assertLess(closed.index('[gRunnerWriteLock lock];'), closed.index('[gRunnerLock lock];'))
        self.assertIn('@synchronized (state) {\n            state.closed = YES;', self.server)
        self.assertIn('CFWriteStreamClose(writeStream);\n            CFRelease(writeStream);', self.server)

    def test_recording_reply_does_not_outlive_client_queue(self):
        recording = (ROOT / 'pccontrol/Record.xm').read_text(encoding='utf-8')
        start = recording.index('void startRecording(')
        end = recording.index('void stopRecording(', start)
        body = recording[start:end]
        self.assertLess(body.index('notifyClient((UInt8*)[scriptDirectory UTF8String], requestClient);'),
                        body.index('dispatch_async(dispatch_get_global_queue('))

    def test_listener_and_failed_client_connect_release_resources(self):
        self.assertIn('CFRelease(address);', self.server)
        self.assertIn('CFSocketInvalidate(_socket);', self.server)
        self.assertIn('CFRelease(_socket);', self.server)
        for failure in ('Invalid address. Address not supported', 'Connection Failed'):
            start = self.client.index(failure)
            self.assertIn('close(sock);', self.client[start:start + 110])


if __name__ == '__main__':
    unittest.main()
