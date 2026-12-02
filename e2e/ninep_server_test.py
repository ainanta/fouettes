"""Real-byte socket tests for the Hub 9P2000.L server.
Hub 9P2000.L 服务端的真实字节 socket 测试。
"""

import os
from pathlib import Path
import signal
import socket
import ssl
import struct
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
HUB = ROOT / "hub"
FIXTURES = ROOT / "pki" / "testdata"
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


def open_tls_connection(port):
    raw = socket.create_connection(("127.0.0.1", port), timeout=2)
    try:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.minimum_version = ssl.TLSVersion.TLSv1_3
        context.maximum_version = ssl.TLSVersion.TLSv1_3
        context.load_verify_locations(cafile=FIXTURES / "ca-cert.pem")
        context.load_cert_chain(
            certfile=FIXTURES / "operations-key-cert.pem",
            keyfile=FIXTURES / "operations-key-key.pem",
        )
        connection = context.wrap_socket(raw, server_hostname="localhost")
        connection.settimeout(2)
        return connection
    except Exception:
        raw.close()
        raise


def fnv1a64(value):
    result = 0xCBF29CE484222325
    for byte in value:
        result ^= byte
        result = (result * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return result


class NinePServerTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with socket.socket() as ninep_probe, socket.socket() as intent_probe:
            ninep_probe.bind(("127.0.0.1", 0))
            intent_probe.bind(("127.0.0.1", 0))
            cls.port = ninep_probe.getsockname()[1]
            cls.intent_port = intent_probe.getsockname()[1]
        environment = os.environ.copy()
        cls.temp_dir = tempfile.TemporaryDirectory(prefix="fouettes-hub-e2e-")
        cls.database_path = Path(cls.temp_dir.name) / "hub.db"
        environment["FOUETTES_HUB_9P_PORT"] = str(cls.port)
        environment["FOUETTES_HUB_INTENT_PORT"] = str(cls.intent_port)
        environment["FOUETTES_HUB_DB_PATH"] = str(cls.database_path)
        environment["FOUETTES_HUB_TLS_CA_CERT"] = str(FIXTURES / "ca-cert.pem")
        environment["FOUETTES_HUB_TLS_SERVER_CERT"] = str(
            FIXTURES / "localhost-cert.pem"
        )
        environment["FOUETTES_HUB_TLS_SERVER_KEY"] = str(FIXTURES / "localhost-key.pem")
        environment["FOUETTES_HUB_TLS_REVOCATIONS"] = str(FIXTURES / "revoked.txt")
        cls.process = subprocess.Popen(
            ["gleam", "run"],
            cwd=HUB,
            env=environment,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            start_new_session=True,
        )
        deadline = time.monotonic() + 20
        while True:
            if cls.process.poll() is not None:
                output = cls.process.stdout.read()
                raise RuntimeError(f"hub exited before listening:\n{output}")
            try:
                with open_tls_connection(cls.port):
                    return
            except OSError:
                if time.monotonic() >= deadline:
                    raise RuntimeError("hub did not start within 20 seconds")
                time.sleep(0.05)

    @classmethod
    def tearDownClass(cls):
        os.killpg(cls.process.pid, signal.SIGTERM)
        try:
            cls.process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            os.killpg(cls.process.pid, signal.SIGKILL)
            cls.process.wait(timeout=5)
        cls.temp_dir.cleanup()

    def connect(self):
        connection = open_tls_connection(self.port)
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

    def test_namespace_routes_when_fid_is_unknown_return_ebadf(self):
        connection = self.connect()
        self.negotiate(connection)
        requests = [
            (110, u32(0) + u32(1) + u16(1) + string("svc")),
            (116, u32(0) + u64(0) + u32(1)),
            (24, u32(0) + u64(0x7FF)),
        ]
        for tag, (opcode, body) in enumerate(requests, start=10):
            with self.subTest(opcode=opcode):
                connection.sendall(request(opcode, tag, body))
                self.assert_error(read_frame(connection), tag, 9)

        connection.sendall(request(118, 13, u32(0) + u64(0) + u32(1) + b"x"))
        self.assert_error(read_frame(connection), 13, 9)

    def test_status_path_when_walked_read_and_stat_uses_real_socket_bytes(self):
        connection = self.connect()
        self.negotiate(connection)
        self.attach(connection)
        names = u16(2) + string("sys") + string("status")
        connection.sendall(request(110, 3, u32(7) + u32(8) + names))
        sys_qid = bytes([0x80]) + u32(0) + u64(fnv1a64(b"/sys"))
        status_qid = bytes([0]) + u32(0) + u64(fnv1a64(b"/sys/status"))
        self.assertEqual(
            read_frame(connection),
            bytes([111]) + u16(3) + u16(2) + sys_qid + status_qid,
        )

        connection.sendall(request(116, 4, u32(8) + u64(1) + u32(2)))
        self.assertEqual(
            read_frame(connection), bytes([117]) + u16(4) + u32(2) + b"k\n"
        )

        connection.sendall(request(24, 5, u32(8) + u64(0x7FF)))
        expected_attr = (
            bytes([25])
            + u16(5)
            + u64(0x7FF)
            + status_qid
            + u32(0o400)
            + u32(0)
            + u32(0)
            + u64(1)
            + u64(0)
            + u64(3)
            + u64(4096)
            + u64(1)
            + bytes(80)
        )
        self.assertEqual(read_frame(connection), expected_attr)

    def test_root_readdir_when_read_returns_sorted_directory_entries(self):
        connection = self.connect()
        self.negotiate(connection)
        self.attach(connection)
        connection.sendall(request(116, 3, u32(7) + u64(0) + u32(4096)))
        response = read_frame(connection)
        self.assertEqual(response[:3], bytes([117]) + u16(3))
        count = struct.unpack("<I", response[3:7])[0]
        self.assertEqual(count, len(response) - 7)
        data = response[7:]
        names = []
        offsets = []
        while data:
            self.assertGreaterEqual(len(data), 24)
            qid_type = data[0]
            offset = struct.unpack("<Q", data[13:21])[0]
            name_length = struct.unpack("<H", data[22:24])[0]
            self.assertGreaterEqual(len(data), 24 + name_length)
            name = data[24 : 24 + name_length].decode("utf-8")
            self.assertEqual(qid_type, 0x80)
            self.assertEqual(data[21], 4)
            names.append(name)
            offsets.append(offset)
            data = data[24 + name_length :]
        self.assertEqual(names, ["config", "goal", "intent", "node", "svc", "sys"])
        self.assertEqual(offsets, [1, 2, 3, 4, 5, 6])

    def test_frame_above_msize_when_received_disconnects_without_response(self):
        connection = self.connect()
        self.negotiate(connection)
        connection.sendall(u32(MIN_MSIZE + 1))
        self.assertEqual(connection.recv(1), b"")


if __name__ == "__main__":
    unittest.main()
