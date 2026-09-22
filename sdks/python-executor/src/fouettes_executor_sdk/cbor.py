"""Deterministic CBOR primitives backed by cbor2.

由 cbor2 支撑的确定性 CBOR 基础接口。
"""

from __future__ import annotations

import math
from collections.abc import Iterable, Iterator
from io import BytesIO
from typing import TypeAlias

import cbor2
from cbor2 import _types as cbor_types
from cbor2._decoder import CBORDecoder, break_marker, major_decoders

MAX_DEPTH = 128
MAX_UINT64 = (1 << 64) - 1
MIN_INT64_EXTENDED = -1 - MAX_UINT64


class CborError(ValueError):
    """Summary: rejects values or bytes outside the deterministic CBOR contract.
    拒绝不符合确定性 CBOR 契约的值或字节。

    Errors: `reason` is a stable non-secret category and never contains payload data.
    `reason` 是稳定的非机密类别，绝不包含载荷数据。
    """

    def __init__(self, reason: str) -> None:
        """Summary: creates a structured rejection without retaining input bytes.
        创建结构化拒绝，且不保留输入字节。
        """
        super().__init__(reason)
        self.reason = reason


class CborMap:
    """Summary: stores map entries without hashability or uniqueness assumptions.
    保存 map 键值对，不假设键可哈希或唯一。

    Params: `entries` contains key/value pairs in their logical or decoded order.
    参数 `entries` 按逻辑顺序或解码顺序保存键值对。
    Invariants: encoding sorts entries and rejects duplicate encoded keys.
    编码时对条目排序，并拒绝编码后相同的重复键。
    """

    def __init__(self, entries: Iterable[tuple[object, object]] = ()) -> None:
        """Summary: copies the supplied entries into an immutable sequence.
        将输入条目复制为不可变序列。
        """
        self._entries = tuple(entries)

    @property
    def entries(self) -> tuple[tuple[object, object], ...]:
        """Summary: returns the preserved key/value pairs.
        返回保留原始顺序的键值对。
        """
        return self._entries

    def __iter__(self) -> Iterator[tuple[object, object]]:
        """Summary: iterates over entries without reordering them.
        不重排地遍历键值对。
        """
        return iter(self._entries)

    def __len__(self) -> int:
        """Summary: returns the number of entries, including duplicates.
        返回条目数，包含重复项。
        """
        return len(self._entries)

    def __eq__(self, other: object) -> bool:
        """Summary: compares both entry order and values.
        同时比较条目顺序和值。
        """
        return isinstance(other, CborMap) and self._entries == other._entries

    def __repr__(self) -> str:
        """Summary: renders the entry sequence for local debugging.
        为本地调试渲染条目序列。
        """
        return f"CborMap({self._entries!r})"


CborValue: TypeAlias = object


def dumps(value: CborValue) -> bytes:
    """Summary: encodes one value with definite lengths and canonical map ordering.
    使用定长与规范 map 键序编码一个值。

    Params: maps may be dictionaries or `CborMap`; integers must fit the
    protocol's 64-bit model.
    map 可使用字典或 `CborMap`；整数必须落入协议的 64 位数据模型。
    Returns: exactly one deterministic CBOR item.
    返回恰好一个确定性 CBOR 数据项。
    Errors: raises `CborError` for duplicate keys, non-finite floats, excessive depth,
    unsupported values, or integers outside the representable range.
    重复键、非有限浮点、嵌套过深、不支持的值或整数越界时抛出 `CborError`。
    Side effects: none. 无副作用。
    """
    return _encode(value, 0)


def loads(data: bytes) -> CborValue:
    """Summary: decodes one deterministic item without normalizing invalid input.
    解码一个确定性数据项，不会规范化接受非法输入。

    Params: `data` is the complete encoded item; trailing bytes are forbidden.
    参数 `data` 是完整编码项，禁止尾随字节。
    Returns: decoded values with maps represented as `CborMap` and tags uninterpreted.
    返回解码值，map 表示为 `CborMap`，tag 保持未解释状态。
    Errors: raises `CborError` for malformed input, duplicate keys, non-shortest forms,
    indefinite lengths, misordered keys, invalid UTF-8, non-finite floats,
    or trailing data.
    非法输入、重复键、非最短形式、不定长、键序错误、非法 UTF-8、
    非有限浮点或尾随数据均抛出 `CborError`。
    Side effects: none. 无副作用。
    """
    if not isinstance(data, bytes):
        raise CborError("input must be bytes")
    try:
        stream = BytesIO(data)
        value = _DeterministicDecoder(stream, max_depth=MAX_DEPTH).decode()
        if stream.read(1):
            raise CborError("trailing CBOR data")
    except CborError:
        raise
    except Exception as error:
        raise CborError("malformed CBOR") from error
    canonical = dumps(value)
    if canonical != data:
        raise CborError("non-canonical CBOR")
    return value


class _DeterministicDecoder(CBORDecoder):
    """NOTE: static base dispatch requires explicit map and tag overrides here.
    基类使用静态分派表，因此必须在此显式覆盖 map 与 tag 分派。
    """

    def decode(self, immutable: bool = False, unshared: bool = False) -> object:
        if self._decode_depth > self._max_depth:
            raise cbor2.CBORDecodeError("maximum container nesting depth exceeded")
        if immutable:
            old_immutable = self._immutable
            self._immutable = True
        if unshared:
            old_index = self._share_index
            self._share_index = None
        self._decode_depth += 1
        try:
            initial_byte = self.read(1)[0]
            major_type = initial_byte >> 5
            subtype = initial_byte & 31
            if major_type == 5:
                return self.decode_map(subtype)
            if major_type == 6:
                return self.decode_semantic(subtype)
            return major_decoders[major_type](self, subtype)
        finally:
            if immutable:
                self._immutable = old_immutable
            if unshared:
                self._share_index = old_index
            self._decode_depth -= 1
            if self._decode_depth == 0:
                self._shareables.clear()
                self._share_index = None

    def decode_map(self, subtype: int) -> CborMap:
        length = self._decode_length(subtype, allow_indefinite=True)
        result = CborMap()
        self.set_shareable(result)
        entries: list[tuple[object, object]] = []
        if length is None:
            while True:
                key = self.decode(immutable=True, unshared=True)
                if key is break_marker:
                    break
                entries.append((key, self.decode(unshared=True)))
        else:
            for _ in range(length):
                key = self.decode(immutable=True, unshared=True)
                entries.append((key, self.decode(unshared=True)))
        result._entries = tuple(entries)
        return result

    def decode_semantic(self, subtype: int) -> cbor2.CBORTag:
        tag = cbor2.CBORTag(self._decode_length(subtype), None)
        self.set_shareable(tag)
        tag.value = self.decode(unshared=True)
        return self.set_shareable(tag)


def _encode(value: CborValue, depth: int) -> bytes:
    if depth >= MAX_DEPTH:
        raise CborError("CBOR nesting depth exceeded")
    if isinstance(value, (cbor2.CBORSimpleValue, cbor_types.CBORSimpleValue)):
        return _encode_simple(value.value)
    if isinstance(value, CborMap):
        return _encode_map(value.entries, depth)
    if isinstance(value, dict):
        return _encode_map(value.items(), depth)
    if isinstance(value, (list, tuple)):
        return _encode_head(4, len(value)) + b"".join(
            _encode(item, depth + 1) for item in value
        )
    if isinstance(value, (cbor2.CBORTag, cbor_types.CBORTag)):
        if type(value.tag) is not int or not 0 <= value.tag <= MAX_UINT64:
            raise CborError("invalid CBOR tag")
        return _encode_head(6, value.tag) + _encode(value.value, depth + 1)
    if value is cbor2.undefined or value is cbor_types.undefined:
        return b"\xf7"
    if isinstance(value, bool) or value is None:
        return cbor2.dumps(value, canonical=True)
    if type(value) is int:
        if not MIN_INT64_EXTENDED <= value <= MAX_UINT64:
            raise CborError("integer outside the CBOR protocol range")
        return cbor2.dumps(value, canonical=True)
    if isinstance(value, float):
        if not math.isfinite(value):
            raise CborError("non-finite floats have no ledger encoding")
        return cbor2.dumps(value, canonical=True)
    if isinstance(value, (bytes, str)):
        try:
            return cbor2.dumps(value, canonical=True)
        except (TypeError, ValueError, UnicodeError) as error:
            raise CborError("invalid CBOR scalar") from error
    raise CborError("unsupported CBOR value")


def _encode_map(entries: Iterable[tuple[object, object]], depth: int) -> bytes:
    encoded: list[tuple[bytes, bytes]] = []
    seen: set[bytes] = set()
    for key, value in entries:
        encoded_key = _encode(key, depth + 1)
        if encoded_key in seen:
            raise CborError("duplicate CBOR map key")
        seen.add(encoded_key)
        encoded.append((encoded_key, _encode(value, depth + 1)))
    encoded.sort(key=lambda entry: (len(entry[0]), entry[0]))
    return _encode_head(5, len(encoded)) + b"".join(
        key + value for key, value in encoded
    )


def _encode_simple(value: int) -> bytes:
    if type(value) is not int or not 0 <= value <= 0xFF or 20 <= value <= 31:
        raise CborError("invalid CBOR simple value")
    if value < 20:
        return bytes([0xE0 | value])
    return bytes([0xF8, value])


def _encode_head(major: int, argument: int) -> bytes:
    initial = major << 5
    if argument < 24:
        return bytes([initial | argument])
    if argument <= 0xFF:
        return bytes([initial | 24, argument])
    if argument <= 0xFFFF:
        return bytes([initial | 25]) + argument.to_bytes(2, "big")
    if argument <= 0xFFFFFFFF:
        return bytes([initial | 26]) + argument.to_bytes(4, "big")
    return bytes([initial | 27]) + argument.to_bytes(8, "big")
