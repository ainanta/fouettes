"""Shared-vector conversion helpers for interoperability tests.

互通测试使用的共享向量转换辅助。
"""

import json
from pathlib import Path

from fouettes_executor_sdk import (
    CborMap,
    DataWriteProof,
    ExecutionError,
    Failure,
    Health,
    Invoke,
    Progress,
    Register,
    Result,
    Success,
)

REPOSITORY_ROOT = Path(__file__).resolve().parents[3]
VECTOR_ROOT = REPOSITORY_ROOT / "proto" / "test-vectors"


def load_documents(category):
    directory = VECTOR_ROOT / category
    return [
        (path, json.loads(path.read_text(encoding="utf-8")))
        for path in sorted(directory.glob("*.json"))
    ]


def value_from_json(value):
    if value is None or isinstance(value, (bool, int, float, str)):
        return value
    if isinstance(value, list):
        return [value_from_json(item) for item in value]
    if isinstance(value, dict):
        if len(value) == 1 and "$bytes" in value:
            return bytes.fromhex(value["$bytes"])
        if len(value) == 1 and "$map" in value:
            return CborMap(
                (value_from_json(key), value_from_json(item))
                for key, item in value["$map"]
            )
        return CborMap((key, value_from_json(item)) for key, item in value.items())
    raise TypeError("unsupported vector value")


def identifier_from_json(value):
    encoded = value["intent_id"]
    alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
    if len(encoded) != 26:
        raise ValueError("vector identifier must contain twenty-six characters")
    try:
        decoded = 0
        for character in encoded:
            decoded = (decoded << 5) | alphabet.index(character)
        return decoded.to_bytes(16, "big")
    except (ValueError, OverflowError) as error:
        raise ValueError("vector identifier must be a canonical ULID") from error


def message_from_json(document):
    decoded = document["decoded"]
    message_type = decoded["type"]
    if message_type == "register":
        return Register(
            decoded["executor"],
            decoded["executor_version"],
            tuple(decoded["verbs"]),
        )
    if message_type == "invoke":
        return Invoke(
            identifier_from_json(decoded),
            decoded["verb"],
            decoded["target"],
            bytes.fromhex(decoded["args"]["$bytes"]),
            decoded["deadline"],
        )
    if message_type == "progress":
        return Progress(
            identifier_from_json(decoded),
            decoded["percent"],
            decoded["message"],
        )
    if message_type == "result":
        intent_id = identifier_from_json(decoded)
        if decoded["status"] == "success":
            proof = decoded.get("data_write_proof")
            return Result(
                intent_id,
                Success(
                    bytes.fromhex(decoded["output"]["$bytes"]),
                    DataWriteProof(**proof) if proof is not None else None,
                ),
            )
        return Result(
            intent_id,
            Failure(ExecutionError(**decoded["error"])),
        )
    if message_type == "health":
        return Health(decoded["status"], decoded["message"])
    raise ValueError("unknown vector message type")
