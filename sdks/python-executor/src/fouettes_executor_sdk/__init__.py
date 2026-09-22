"""Public API for deterministic executor implementations.

确定性 Executor 实现的公共 API。
"""

from .cbor import CborError, CborMap, dumps, loads
from .executor import Executor, VerbError, verb
from .frame import (
    MAX_FRAME_BODY_LEN,
    FrameError,
    decode_frame,
    encode_frame,
    read_frame,
    write_frame,
)
from .protocol import (
    PROTOCOL_VERSION,
    DataWriteProof,
    ExecutionError,
    Failure,
    Health,
    Invoke,
    Progress,
    ProtocolError,
    Register,
    Result,
    Success,
    decode_message,
    encode_message,
)

__all__ = [
    "PROTOCOL_VERSION",
    "MAX_FRAME_BODY_LEN",
    "CborError",
    "CborMap",
    "DataWriteProof",
    "ExecutionError",
    "Executor",
    "Failure",
    "FrameError",
    "Health",
    "Invoke",
    "Progress",
    "ProtocolError",
    "Register",
    "Result",
    "Success",
    "VerbError",
    "banner",
    "decode_frame",
    "decode_message",
    "dumps",
    "encode_frame",
    "encode_message",
    "loads",
    "read_frame",
    "verb",
    "write_frame",
]


def banner() -> str:
    """Return the SDK banner line. 返回 SDK 横幅行。"""
    return "fouettes-executor-sdk 0.1.0"
