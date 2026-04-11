"""Real-byte socket tests for the Hub 9P2000.L skeleton.
Hub 9P2000.L 骨架的真实字节 socket 测试。
"""

import os
from pathlib import Path
import socket
import struct
import subprocess
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
HUB = ROOT / "hub"
MIN_MSIZE = 65_540
MAX_MSIZE = 131_072
NO_FID = 0xFFFFFFFF


def u16(value):
    return struct.pack("<H", value)


def u32(value):
    return struct.pack("<I", value)


def u64(value):
    return struct.pack("<Q", value)


def string(value):
    encoded = value.encode("utf-8")
    return u16(len(encoded)) + encoded


def request(opcode, tag, body=b""):
    return u32(7 + len(body)) + bytes([opcode]) + u16(tag) + body


def recv_exact(connection, length):
    chunks = []
    remaining = length
    while remaining:
        chunk = connection.recv(remaining)
        if not chunk:
            raise EOFError("connection closed before a complete frame arrived")
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def read_frame(connection):
    prefix = recv_exact(connection, 4)
    size = struct.unpack("<I", prefix)[0]
    if size < 7 or size > MAX_MSIZE:
        raise ValueError(f"invalid response size: {size}")
    return recv_exact(connection, size - 4)


def fnv1a64(value):
    result = 0xCBF29CE484222325
    for byte in value:
        result ^= byte
        result = (result * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return result


class NinePServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            cls.port = probe.getsockname()[1]
        environment = os.environ.copy()
        environment["FOUETTES_HUB_9P_PORT"] = str(cls.port)
        cls.process = subprocess.Popen(
            ["gleam", "run"],
            cwd=HUB,
            env=environment,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        deadline = time.monotonic() + 20
        while True:
            if cls.process.poll() is not None:
                output = cls.process.stdout.read()
                raise RuntimeError(f"hub exited before listening:\n{output}")
            try:
                with socket.create_connection(("127.0.0.1", cls.port), timeout=0.2):
                    return
            except OSError:
                if time.monotonic() >= deadline:
                    raise RuntimeError("hub did not start within 20 seconds")
                time.sleep(0.05)

    @classmethod
    def tearDownClass(cls):
        cls.process.terminate()
        try:
            cls.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            cls.process.kill()
            cls.process.wait(timeout=5)

    def connect(self):
        connection = socket.create_connection(("127.0.0.1", self.port), timeout=2)
        connection.settimeout(2)
        self.addCleanup(connection.close)
        return connection

    def negotiate(self, connection, msize=MIN_MSIZE, version="9P2000.L", tag=1):
        connection.sendall(request(100, tag, u32(msize) + string(version)))
        return read_frame(connection)

    def attach(self, connection, fid=7, tag=2):
        body = u32(fid) + u32(NO_FID) + string("root") + string("/") + u32(0)
        connection.sendall(request(104, tag, body))
        return read_frame(connection)

    def assert_error(self, frame, tag, errno):
        self.assertEqual(frame, bytes([7]) + u16(tag) + u32(errno))

    def test_version_when_valid_returns_negotiated_protocol_and_msize(self):
        connection = self.connect()
        response = self.negotiate(connection)
        self.assertEqual(
            response, bytes([101]) + u16(1) + u32(MIN_MSIZE) + string("9P2000.L")
        )

    def test_version_when_unsupported_returns_unknown_then_disconnects(self):
        connection = self.connect()
        response = self.negotiate(connection, version="9P2000")
        self.assertEqual(
            response, bytes([101]) + u16(1) + u32(MIN_MSIZE) + string("unknown")
        )
        self.assertEqual(connection.recv(1), b"")

    def test_version_when_msize_is_too_small_returns_einval_then_disconnects(self):
        connection = self.connect()
        response = self.negotiate(connection, msize=MIN_MSIZE - 1)
        self.assert_error(response, 1, 22)
        self.assertEqual(connection.recv(1), b"")

    def test_attach_and_clunk_when_using_real_bytes_return_qid_and_release_fid(self):
        connection = self.connect()
        self.negotiate(connection)
        response = self.attach(connection)
        expected_qid = bytes([0x80]) + u32(0) + u64(fnv1a64(b"/"))
        self.assertEqual(response, bytes([105]) + u16(2) + expected_qid)

        connection.sendall(request(120, 3, u32(7)))
        self.assertEqual(read_frame(connection), bytes([121]) + u16(3))

        connection.sendall(request(120, 4, u32(7)))
        self.assert_error(read_frame(connection), 4, 9)

    def test_unknown_operation_when_received_returns_eopnotsupp(self):
        connection = self.connect()
        self.negotiate(connection)
        connection.sendall(request(255, 8, b"opaque"))
        self.assert_error(read_frame(connection), 8, 95)

    def test_namespace_stubs_when_called_return_enoent(self):
        connection = self.connect()
        self.negotiate(connection)
        requests = [
            (110, u32(0) + u32(1) + u16(1) + string("svc")),
            (116, u32(0) + u64(0) + u32(1)),
            (118, u32(0) + u64(0) + u32(1) + b"x"),
            (24, u32(0) + u64(0x7FF)),
        ]
        for tag, (opcode, body) in enumerate(requests, start=10):
            with self.subTest(opcode=opcode):
                connection.sendall(request(opcode, tag, body))
                self.assert_error(read_frame(connection), tag, 2)

    def test_frame_above_msize_when_received_disconnects_without_response(self):
        connection = self.connect()
        self.negotiate(connection)
        connection.sendall(u32(MIN_MSIZE + 1))
        self.assertEqual(connection.recv(1), b"")


if __name__ == "__main__":
    unittest.main()
