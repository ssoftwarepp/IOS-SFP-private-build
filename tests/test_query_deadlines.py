"""Behavioral tests for bounded image queries and framed-response recovery."""
import json
import os
import socket
import sys
import time
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.abspath(os.path.join(
    os.path.dirname(__file__), "..", "layout", "usr", "share", "zxtouch", "python")))
from zxtouch.client import zxtouch  # noqa: E402


class ScriptedSocket:
    def __init__(self, chunks):
        self.chunks = list(chunks)
        self.sent = []
        self.closed = False
        self.timeout = None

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
        return chunk


class QueryDeadlineTests(unittest.TestCase):
    def make_client(self, *streams):
        sockets = [ScriptedSocket(stream) for stream in streams]
        factory = patch("zxtouch.client.socket.socket", side_effect=sockets)
        sleep = patch("zxtouch.client.time.sleep")
        factory.start()
        sleep.start()
        self.addCleanup(factory.stop)
        self.addCleanup(sleep.stop)
        return zxtouch("127.0.0.1"), sockets

    def live_client(self, prefix):
        client_socket, peer_socket = socket.socketpair()
        peer_socket.sendall(prefix)
        client = zxtouch.__new__(zxtouch)
        client.s = client_socket
        client._recv_buffer = bytearray()
        self.addCleanup(client_socket.close)
        self.addCleanup(peer_socket.close)
        return client, peer_socket

    def test_match_timeout_closes_partial_response_without_replay(self):
        client, sockets = self.make_client([b"0;;application/json;;12\r\npartial", socket.timeout()],
                                           [b"0;;ready\r\n"])
        with self.assertRaisesRegex(TimeoutError, "template match exceeded"):
            client.match_templates(["/tmp/sample.png"], timeout=0.5)
        self.assertTrue(sockets[0].closed)
        self.assertEqual(client._recv_buffer, b"")
        self.assertEqual(len(sockets[0].sent), 1)
        client.reconnect()
        self.assertEqual(client._recv_line(), b"0;;ready\r\n")
        self.assertEqual(sockets[1].sent, [])

    def test_match_success_restores_original_socket_timeout(self):
        body = json.dumps({"matches": []}).encode("utf-8")
        client, sockets = self.make_client([b"0;;application/json;;%d\r\n" % len(body), body])
        result = client.match_templates(["/tmp/sample.png"], timeout=1)
        self.assertEqual(result, {"matches": []})
        self.assertIsNone(sockets[0].gettimeout())
        self.assertFalse(sockets[0].closed)

    def test_screenshot_timeout_closes_partial_image(self):
        client, sockets = self.make_client([b"0;;image/png;;100\r\nabc", socket.timeout()])
        with self.assertRaisesRegex(TimeoutError, "screenshot exceeded"):
            client.screenshot(timeout=0.5)
        self.assertTrue(sockets[0].closed)
        self.assertEqual(client._recv_buffer, b"")
        self.assertEqual(len(sockets[0].sent), 1)

    def test_real_socket_match_deadline(self):
        client, peer = self.live_client(b"0;;application/json;;20\r\npartial")
        started = time.monotonic()
        with self.assertRaisesRegex(TimeoutError, "template match exceeded"):
            client.match_templates(["/tmp/sample.png"], timeout=0.1)
        self.assertLess(time.monotonic() - started, 0.8)
        self.assertEqual(client.s.fileno(), -1)
        self.assertEqual(client._recv_buffer, b"")
        self.assertTrue(peer.recv(4096).startswith(b"33"))

    def test_real_socket_screenshot_deadline(self):
        client, peer = self.live_client(b"0;;image/png;;100\r\nabc")
        started = time.monotonic()
        with self.assertRaisesRegex(TimeoutError, "screenshot exceeded"):
            client.screenshot(timeout=0.1)
        self.assertLess(time.monotonic() - started, 0.8)
        self.assertEqual(client.s.fileno(), -1)
        self.assertEqual(client._recv_buffer, b"")
        self.assertEqual(peer.recv(4096), b"30\r\n")

    def test_match_rejects_nonpositive_deadline(self):
        client, sockets = self.make_client([])
        with self.assertRaises(ValueError):
            client.match_templates(["/tmp/sample.png"], timeout=0)
        self.assertEqual(sockets[0].sent, [])


if __name__ == "__main__":
    unittest.main()
