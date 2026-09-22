"""Bounded length-prefixed framing for executor byte streams.

Executor 字节流的有界长度前缀帧。
"""

from __future__ import annotations

from typing import BinaryIO

MAX_FRAME_BODY_LEN = 1_048_576
PREFIX_LEN = 4


class FrameError(ValueError):
    """Summary: rejects malformed boundaries, oversized bodies, and truncated streams.
    拒绝非法边界、超长 body 及截断流。
    """

    def __init__(self, reason: str) -> None:
        """Summary: creates a non-secret frame rejection category.
        创建非机密的帧拒绝类别。
        """
        super().__init__(reason)
        self.reason = reason


def encode_frame(body: bytes) -> bytes:
    """Summary: wraps one body in a four-byte big-endian length prefix.
    将 body 包装为四字节大端长度前缀帧。

    Params: `body` may be empty but must not exceed 1 MiB.
    body 可为空，但不得超过 1 MiB。
    Returns: exactly four prefix bytes followed by the unchanged body.
    返回四字节前缀及保持不变的 body。
    Errors: raises `FrameError` when the body exceeds the protocol limit.
    body 超过协议上限时抛出 `FrameError`。
    Side effects: none. 无副作用。
    """
    if not isinstance(body, bytes):
        raise FrameError("frame body must be bytes")
    if len(body) > MAX_FRAME_BODY_LEN:
        raise FrameError("frame body exceeds 1 MiB")
    return len(body).to_bytes(PREFIX_LEN, "big") + body


def decode_frame(data: bytes) -> bytes:
    """Summary: decodes one complete frame and rejects extra or missing bytes.
    解码一个完整帧，并拒绝额外或缺失字节。

    Params: `data` contains one prefix and one body, with no additional bytes.
    参数 `data` 包含一个前缀和一个 body，不含额外字节。
    Returns: the opaque body. 返回不透明 body。
    Errors: raises `FrameError` for short prefixes, oversized declarations,
    or length mismatches.
    前缀不足、声明超长或长度不一致时抛出 `FrameError`。
    Side effects: none. 无副作用。
    """
    if not isinstance(data, bytes) or len(data) < PREFIX_LEN:
        raise FrameError("incomplete frame prefix")
    declared = int.from_bytes(data[:PREFIX_LEN], "big")
    if declared > MAX_FRAME_BODY_LEN:
        raise FrameError("frame body exceeds 1 MiB")
    if len(data) - PREFIX_LEN != declared:
        raise FrameError("frame body length mismatch")
    return data[PREFIX_LEN:]


def read_frame(stream: BinaryIO) -> bytes:
    """Summary: reads exactly one frame across arbitrary short reads.
    跨任意短读读取恰好一个帧。

    Params: `stream` is a blocking binary reader positioned at a frame prefix.
    参数 `stream` 是位于帧前缀处的阻塞二进制读取流。
    Returns: one bounded body after reading its complete prefix and payload.
    完整读取前缀与载荷后返回一个有界 body。
    Errors: raises `EOFError` only for a clean EOF before a new prefix;
    raises `FrameError` for partial frames or oversized declarations before
    allocating the body.
    仅在新前缀前正常 EOF 时抛出 `EOFError`；半帧或声明超长时抛出 `FrameError`，
    且在分配 body 前拒绝超长帧。
    Concurrency: callers must serialize reads on the same stream.
    调用方必须串行读取同一流。
    Side effects: consumes bytes and allocates at most 1 MiB for a body.
    消耗流字节，body 最多分配 1 MiB。
    """
    prefix = _read_exact(stream, PREFIX_LEN, allow_clean_eof=True)
    body_length = int.from_bytes(prefix, "big")
    if body_length > MAX_FRAME_BODY_LEN:
        raise FrameError("frame body exceeds 1 MiB")
    return _read_exact(stream, body_length, allow_clean_eof=False)


def write_frame(stream: BinaryIO, body: bytes) -> None:
    """Summary: writes and flushes one complete frame without retrying a failed write.
    写入并刷新一个完整帧，写失败后不重试。

    Params: `stream` is a blocking binary writer; `body` must satisfy the 1 MiB limit.
    参数 `stream` 是阻塞二进制写入流；body 必须满足 1 MiB 上限。
    Errors: raises `FrameError` for invalid bodies or zero-length writes;
    propagates stream errors.
    body 非法或写入返回零时抛出 `FrameError`；流错误原样传播。
    Concurrency: callers must serialize writes so frames cannot interleave.
    调用方必须串行写入，避免帧交错。
    Side effects: may leave a partial frame if the stream fails after accepting bytes.
    流在接受部分字节后失败时可能留下半帧。
    """
    data = encode_frame(body)
    view = memoryview(data)
    written = 0
    while written < len(view):
        count = stream.write(view[written:])
        if count is None or count <= 0:
            raise FrameError("frame stream made no write progress")
        written += count
    stream.flush()


def _read_exact(stream: BinaryIO, length: int, allow_clean_eof: bool) -> bytes:
    data = bytearray()
    while len(data) < length:
        chunk = stream.read(length - len(data))
        if not chunk:
            if allow_clean_eof and not data:
                raise EOFError("executor stream closed")
            raise FrameError("truncated frame")
        data.extend(chunk)
    return bytes(data)
