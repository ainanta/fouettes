"""Minimal 9P2000.L client for per-certificate view assertions.
用于按证书断言视图的最小 9P2000.L 客户端。
"""

import socket
import ssl
import struct
from pathlib import Path

NO_FID = 0xFFFFFFFF
MSIZE = 65_540
MAX_READ_BYTES = 1_048_576


def u16(value):
    return struct.pack("<H", value)


def u32(value):
    return struct.pack("<I", value)


def u64(value):
    return struct.pack("<Q", value)


def string(value):
    encoded = value.encode("utf-8")
    return u16(len(encoded)) + encoded


def read_exact(connection, length):
    chunks = []
    while length:
        chunk = connection.recv(length)
        if not chunk:
            raise EOFError("connection closed before a complete 9P frame")
        chunks.append(chunk)
        length -= len(chunk)
    return b"".join(chunks)


class NinePView:
    """Own one authenticated connection and its independent fid namespace.
    拥有一个已认证连接及其独立 fid 命名空间。
    """

    def __init__(self, port: int, ca: Path, certificate: Path, key: Path) -> None:
        raw = socket.create_connection(("127.0.0.1", port), timeout=2)
        try:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
            context.minimum_version = ssl.TLSVersion.TLSv1_3
            context.maximum_version = ssl.TLSVersion.TLSv1_3
            context.load_verify_locations(cafile=ca)
            context.load_cert_chain(certfile=certificate, keyfile=key)
            self.connection = context.wrap_socket(raw, server_hostname="localhost")
            self.connection.settimeout(2)
        except Exception:
            raw.close()
            raise
        self.tag = 0
        self.next_fid = 2
        self._call(100, u32(MSIZE) + string("9P2000.L"), expected=101)
        body = u32(1) + u32(NO_FID) + string("root") + string("/") + u32(0)
        self._call(104, body, expected=105)

    def close(self):
        self.connection.close()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def walk(self, path):
        """Return the complete Twalk response for one canonical absolute path.
        返回一个规范绝对路径的完整 Twalk 响应。
        """

        names = [part for part in path.split("/") if part]
        encoded_names = b"".join(string(name) for name in names)
        fid = self.next_fid
        self.next_fid += 1
        body = u32(1) + u32(fid) + u16(len(names)) + encoded_names
        return fid, self._call(110, body)

    def stat(self, path):
        """Walk and stat one path, returning its synthetic permission bits.
        遍历并 stat 一个路径，返回其合成权限位。
        """

        fid, response = self.walk(path)
        if response[0] != 111:
            return response
        response = self._call(24, u32(fid) + u64(0x7FF), expected=25)
        return struct.unpack("<I", response[24:28])[0]

    def write(self, path, data):
        fid, response = self.walk(path)
        if response[0] != 111:
            return response
        return self._call(118, u32(fid) + u64(0) + u32(len(data)) + data)

    def read(self, path):
        """Read one regular file with bounded 9P reads until EOF.
        以有界 9P 读取一个普通文件直至 EOF。
        Errors: rejects non-files and content larger than one MiB.
        拒绝非普通文件及超过 1 MiB 的内容。
        """

        fid, response = self.walk(path)
        if response[0] != 111:
            raise ValueError(f"cannot read 9P path: {path}")
        chunks = []
        offset = 0
        while True:
            response = self._call(
                116, u32(fid) + u64(offset) + u32(60_000), expected=117
            )
            chunk = response[7:]
            if not chunk:
                return b"".join(chunks)
            chunks.append(chunk)
            offset += len(chunk)
            if offset > MAX_READ_BYTES:
                raise ValueError("9P file exceeds the one-MiB read bound")

    def root_names(self):
        """Read the root directory in one bounded readdir operation.
        通过一次有界 readdir 读取根目录。
        """

        response = self._call(116, u32(1) + u64(0) + u32(4096), expected=117)
        data = response[7:]
        names = []
        while data:
            name_length = struct.unpack("<H", data[22:24])[0]
            names.append(data[24 : 24 + name_length].decode("utf-8"))
            data = data[24 + name_length :]
        return names

    @staticmethod
    def error_number(response):
        if len(response) != 7 or response[0] != 7:
            raise AssertionError(f"expected Rerror, got {response.hex()}")
        return struct.unpack("<I", response[3:7])[0]

    def _call(self, opcode, body, *, expected=None):
        self.tag += 1
        frame = u32(7 + len(body)) + bytes([opcode]) + u16(self.tag) + body
        self.connection.sendall(frame)
        size = struct.unpack("<I", read_exact(self.connection, 4))[0]
        if size < 7 or size > MSIZE:
            raise ValueError("invalid 9P response size")
        response = read_exact(self.connection, size - 4)
        if struct.unpack("<H", response[1:3])[0] != self.tag:
            raise ValueError("9P response tag mismatch")
        if expected is not None and response[0] != expected:
            raise AssertionError(f"unexpected 9P response: {response.hex()}")
        return response
