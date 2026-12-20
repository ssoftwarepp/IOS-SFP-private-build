"""AX timeout recovery and idempotent retry behavior."""
import json
import os
import socket
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.abspath(os.path.join(
    os.path.dirname(__file__), "..", "layout", "usr", "share", "zxtouch", "python")))

from zxtouch import datahandler, tasktypes  # noqa: E402
from zxtouch.client import zxtouch  # noqa: E402


def framed(value):
    body = json.dumps(value).encode("utf-8")
    return b"0;;application/json;;%d\r\n" % len(body) + body


class ScriptedSocket:
    def __init__(self, chunks):
        self.chunks = list(chunks)
        self.sent = []
        self.closed = False
        self.timeout = None
        self.address = None

    def connect(self, address):
        self.address = address

    def close(self):
        self.closed = True

    def fileno(self):
        return -1 if self.closed else 1

    def gettimeout(self):
        return self.timeout

    def settimeout(self, timeout):
        self.timeout = timeout

    def sendall(self, data):
        self.sent.append(data)

    def recv(self, count):
        chunk = self.chunks.pop(0)
        if isinstance(chunk, BaseException):
            raise chunk
        result, remaining = chunk[:count], chunk[count:]
        if remaining:
            self.chunks.insert(0, remaining)
        return result


class AXReconnectTests(unittest.TestCase):
    def make_client(self, *streams):
        sockets = [ScriptedSocket(stream) for stream in streams]
        factory = patch("zxtouch.client.socket.socket", side_effect=sockets)
        sleep = patch("zxtouch.client.time.sleep")
        factory.start()
        sleep.start()
        self.addCleanup(factory.stop)
        self.addCleanup(sleep.stop)
        return zxtouch("127.0.0.1"), sockets

    def test_tree_timeout_retries_once_with_fresh_stream_and_buffer(self):
        tree = {"root": {"role": "AXApplication", "children": []}}
        client, sockets = self.make_client(
            [b"0;;application/json;;99\r\npartial", socket.timeout()],
            [framed(tree)])
        self.assertEqual(client.get_element_tree(timeout=2), tree)
        self.assertTrue(sockets[0].closed)
        self.assertEqual(sockets[1].address, ("127.0.0.1", 6000))
        self.assertIs(client.s, sockets[1])
        self.assertEqual(client._recv_buffer, b"")
        self.assertEqual(sockets[0].sent, sockets[1].sent)
        self.assertEqual(len(sockets[1].sent), 1)
        self.assertIsNone(client.s.gettimeout())

    def test_point_timeout_retries_once(self):
        point = {"pid": 1, "element": {"label": "ok"}}
        client, sockets = self.make_client([socket.timeout()], [framed(point)])
        self.assertEqual(client.get_element_at_point(3, 4), point)
        request = sockets[0].sent[0]
        self.assertEqual(sockets[1].sent, [request])
        self.assertIn(b"3", request)
        self.assertTrue(sockets[0].closed)

    def test_second_timeout_does_not_retry_again(self):
        client, sockets = self.make_client([socket.timeout()], [socket.timeout()])
        with self.assertRaisesRegex(TimeoutError, "reconnect"):
            client.get_element_tree(timeout=1)
        self.assertEqual([len(item.sent) for item in sockets], [1, 1])
        self.assertTrue(sockets[1].closed)
        self.assertEqual(client._recv_buffer, b"")

    def test_ui_timeout_manual_reconnect_preserves_same_client(self):
        client, sockets = self.make_client(
            [b"0;;application/json;;30\r\nold", socket.timeout()],
            [b"0;;ready\r\n"])
        with self.assertRaisesRegex(TimeoutError, "reconnect"):
            client.get_ui_elements(timeout=1)
        self.assertTrue(sockets[0].closed)
        self.assertEqual(client._recv_buffer, b"")
        self.assertEqual(len(sockets[0].sent), 1)
        client.reconnect()
        self.assertEqual(client._recv_line(), b"0;;ready\r\n")
        self.assertIs(client.s, sockets[1])
        self.assertEqual(len(sockets[1].sent), 0)

    def test_control_command_is_not_replayed_after_timeout(self):
        client, sockets = self.make_client([socket.timeout()], [b"0;;ok\r\n"])
        with self.assertRaises(TimeoutError):
            client.get_ui_elements(timeout=1)
        client.reconnect()
        self.assertEqual(client.press_key("enter"), (True, ["ok"]))
        self.assertEqual(sockets[1].sent, [datahandler.format_socket_data(
            tasktypes.TASK_PRESS_KEY, "enter", 50)])


if __name__ == "__main__":
    unittest.main()
