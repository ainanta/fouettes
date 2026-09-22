"""Strict message codecs for the executor stdio protocol.

Executor stdio 协议的严格消息编解码。
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import TypeAlias

from .cbor import CborError, CborMap, dumps, loads

PROTOCOL_VERSION = 1
INTENT_ID_LEN = 16


class ProtocolError(ValueError):
    """Summary: reports a stable protocol rejection without exposing payload contents.
    报告稳定的协议拒绝，不暴露载荷内容。
    """

    def __init__(self, reason: str) -> None:
        """Summary: creates a non-secret protocol error category.
        创建非机密的协议错误类别。
        """
        super().__init__(reason)
        self.reason = reason


@dataclass(frozen=True, slots=True)
class Register:
    """Summary: describes the identity and ordered verb set sent in the first frame.
    描述首帧发送的身份及有序动词集合。
    """

    executor: str
    executor_version: str
    verbs: tuple[str, ...]


@dataclass(frozen=True, slots=True)
class Invoke:
    """Summary: carries one invocation and its opaque argument bytes.
    承载一次调用及其不透明参数字节。
    """

    intent_id: bytes
    verb: str
    target: str
    args: bytes
    deadline: int


@dataclass(frozen=True, slots=True)
class Progress:
    """Summary: reports non-terminal integer progress for one invocation.
    报告一次调用的非终态整数进度。
    """

    intent_id: bytes
    percent: int
    message: str


@dataclass(frozen=True, slots=True)
class ExecutionError:
    """Summary: carries a stable non-secret execution failure code and diagnostic.
    承载稳定的非机密执行失败代码与诊断。
    """

    code: str
    message: str


@dataclass(frozen=True, slots=True)
class DataWriteProof:
    """Summary: carries the six validated SQLite before/after measurements.
    承载六项经过校验的 SQLite 写前写后测量值。
    """

    before_size: int
    before_wal_frames: int
    before_data_version: int
    after_size: int
    after_wal_frames: int
    after_data_version: int


@dataclass(frozen=True, slots=True)
class Success:
    """Summary: carries opaque successful output and optional data-write evidence.
    承载不透明的成功输出及可选数据写入证明。
    """

    output: bytes
    data_write_proof: DataWriteProof | None = None


@dataclass(frozen=True, slots=True)
class Failure:
    """Summary: carries only a structured execution error and no success payload.
    只承载结构化执行错误，不携带成功载荷。
    """

    error: ExecutionError


@dataclass(frozen=True, slots=True)
class Result:
    """Summary: correlates exactly one terminal success or failure with an invocation.
    将恰好一个成功或失败终态与调用关联。
    """

    intent_id: bytes
    outcome: Success | Failure

    @classmethod
    def success(
        cls,
        intent_id: bytes,
        output: bytes,
        data_write_proof: DataWriteProof | None = None,
    ) -> Result:
        """Summary: constructs a successful terminal result.
        构造成功终态结果。

        Params: output remains opaque; data evidence is optional only for non-data work.
        输出保持不透明；数据证明仅对非数据工作可省略。
        """
        return cls(intent_id, Success(output, data_write_proof))

    @classmethod
    def failure(cls, intent_id: bytes, code: str, message: str) -> Result:
        """Summary: constructs a failed terminal result from non-secret diagnostics.
        使用非机密诊断构造失败终态结果。
        """
        return cls(intent_id, Failure(ExecutionError(code, message)))


@dataclass(frozen=True, slots=True)
class Health:
    """Summary: reports one of the two closed health states with non-secret detail.
    报告两种封闭健康状态之一及非机密说明。
    """

    status: str
    message: str = ""


Message: TypeAlias = Register | Invoke | Progress | Result | Health


def encode_message(message: Message) -> bytes:
    """Summary: validates and encodes one message without a frame prefix.
    校验并编码一个不带帧前缀的消息。

    Params: `message` must be one of the five closed message variants.
    参数 `message` 必须是五种封闭消息变体之一。
    Returns: canonical message-body bytes. 返回规范消息 body 字节。
    Errors: raises `ProtocolError` for invalid fields or inconsistent result payloads.
    字段非法或结果载荷不一致时抛出 `ProtocolError`。
    Side effects: none. 无副作用。
    """
    value = _message_value(message)
    try:
        return dumps(value)
    except CborError as error:
        raise ProtocolError(
            "message cannot be encoded as deterministic CBOR"
        ) from error


def decode_message(data: bytes) -> Message:
    """Summary: decodes one strict executor message and rejects every unknown extension.
    解码一个严格 Executor 消息，并拒绝所有未知扩展。

    Params: `data` contains exactly one unframed deterministic CBOR body.
    参数 `data` 恰好包含一个不带帧前缀的确定性 CBOR body。
    Returns: a validated message dataclass. 返回通过校验的消息数据类。
    Errors: raises `ProtocolError` for malformed CBOR, wrong types,
    absent or unknown fields, unsupported versions, invalid identifiers,
    and mixed result payloads.
    非法 CBOR、类型错误、缺字段、未知字段、版本不符、标识非法及
    结果载荷混用时抛出 `ProtocolError`。
    Side effects: none. 无副作用。
    """
    try:
        value = loads(data)
    except CborError as error:
        raise ProtocolError("invalid deterministic CBOR") from error
    if not isinstance(value, CborMap):
        raise ProtocolError("executor message must be a map")
    common = _fields(
        value,
        _all_field_names(),
        frozenset({"protocol_version", "type"}),
    )
    if _uint(common["protocol_version"], "protocol_version") != PROTOCOL_VERSION:
        raise ProtocolError("unsupported executor protocol version")
    message_type = _text(common["type"], "type")
    decoders = {
        "register": _decode_register,
        "invoke": _decode_invoke,
        "progress": _decode_progress,
        "result": _decode_result,
        "health": _decode_health,
    }
    decoder = decoders.get(message_type)
    if decoder is None:
        raise ProtocolError("unknown executor message type")
    return decoder(value)


def _all_field_names() -> frozenset[str]:
    return frozenset(
        {
            "protocol_version",
            "type",
            "executor",
            "executor_version",
            "verbs",
            "intent_id",
            "verb",
            "target",
            "args",
            "deadline",
            "percent",
            "message",
            "status",
            "output",
            "data_write_proof",
            "error",
        }
    )


def _message_value(message: Message) -> dict[str, object]:
    if isinstance(message, Register):
        _validate_register(message)
        return _common("register") | {
            "executor": message.executor,
            "executor_version": message.executor_version,
            "verbs": list(message.verbs),
        }
    if isinstance(message, Invoke):
        _validate_invoke(message)
        return _common("invoke") | {
            "intent_id": message.intent_id,
            "verb": message.verb,
            "target": message.target,
            "args": message.args,
            "deadline": message.deadline,
        }
    if isinstance(message, Progress):
        _validate_progress(message)
        return _common("progress") | {
            "intent_id": message.intent_id,
            "percent": message.percent,
            "message": message.message,
        }
    if isinstance(message, Result):
        _validate_result(message)
        value = _common("result") | {"intent_id": message.intent_id}
        if isinstance(message.outcome, Success):
            value |= {"status": "success", "output": message.outcome.output}
            if message.outcome.data_write_proof is not None:
                value["data_write_proof"] = _proof_value(
                    message.outcome.data_write_proof
                )
        else:
            value |= {
                "status": "failure",
                "error": {
                    "code": message.outcome.error.code,
                    "message": message.outcome.error.message,
                },
            }
        return value
    if isinstance(message, Health):
        _validate_health(message)
        return _common("health") | {
            "status": message.status,
            "message": message.message,
        }
    raise ProtocolError("unknown executor message variant")


def _proof_value(proof: DataWriteProof) -> dict[str, int]:
    return {
        "before_size": proof.before_size,
        "before_wal_frames": proof.before_wal_frames,
        "before_data_version": proof.before_data_version,
        "after_size": proof.after_size,
        "after_wal_frames": proof.after_wal_frames,
        "after_data_version": proof.after_data_version,
    }


def _common(message_type: str) -> dict[str, object]:
    return {"protocol_version": PROTOCOL_VERSION, "type": message_type}


def _decode_register(value: CborMap) -> Register:
    fields = _variant_fields(
        value,
        frozenset({"executor", "executor_version", "verbs"}),
    )
    verbs_value = fields["verbs"]
    if not isinstance(verbs_value, list):
        raise ProtocolError("invalid executor field: verbs")
    verbs = tuple(_text(item, "verbs") for item in verbs_value)
    message = Register(
        executor=_text(fields["executor"], "executor"),
        executor_version=_text(fields["executor_version"], "executor_version"),
        verbs=verbs,
    )
    _validate_register(message)
    return message


def _decode_invoke(value: CborMap) -> Invoke:
    fields = _variant_fields(
        value,
        frozenset({"intent_id", "verb", "target", "args", "deadline"}),
    )
    message = Invoke(
        intent_id=_identifier(fields["intent_id"]),
        verb=_text(fields["verb"], "verb"),
        target=_text(fields["target"], "target"),
        args=_bytes(fields["args"], "args"),
        deadline=_uint(fields["deadline"], "deadline"),
    )
    _validate_invoke(message)
    return message


def _decode_progress(value: CborMap) -> Progress:
    fields = _variant_fields(
        value,
        frozenset({"intent_id", "percent", "message"}),
    )
    message = Progress(
        intent_id=_identifier(fields["intent_id"]),
        percent=_uint(fields["percent"], "percent"),
        message=_text(fields["message"], "message"),
    )
    _validate_progress(message)
    return message


def _decode_result(value: CborMap) -> Result:
    status_fields = _fields(
        value,
        _all_field_names(),
        frozenset({"protocol_version", "type", "intent_id", "status"}),
    )
    intent_id = _identifier(status_fields["intent_id"])
    status = _text(status_fields["status"], "status")
    if status == "success":
        fields = _variant_fields(
            value,
            frozenset({"intent_id", "status", "output"}),
            optional=frozenset({"data_write_proof"}),
        )
        proof = (
            _decode_proof(fields["data_write_proof"])
            if "data_write_proof" in fields
            else None
        )
        message = Result(intent_id, Success(_bytes(fields["output"], "output"), proof))
    elif status == "failure":
        fields = _variant_fields(
            value,
            frozenset({"intent_id", "status", "error"}),
        )
        message = Result(intent_id, Failure(_decode_error(fields["error"])))
    else:
        raise ProtocolError("invalid executor field: status")
    _validate_result(message)
    return message


def _decode_health(value: CborMap) -> Health:
    fields = _variant_fields(value, frozenset({"status", "message"}))
    message = Health(
        status=_text(fields["status"], "status"),
        message=_text(fields["message"], "message"),
    )
    _validate_health(message)
    return message


def _decode_error(value: object) -> ExecutionError:
    if not isinstance(value, CborMap):
        raise ProtocolError("invalid executor field: error")
    fields = _fields(
        value, frozenset({"code", "message"}), frozenset({"code", "message"})
    )
    error = ExecutionError(
        code=_text(fields["code"], "error.code"),
        message=_text(fields["message"], "error.message"),
    )
    _validate_error(error)
    return error


def _decode_proof(value: object) -> DataWriteProof:
    if not isinstance(value, CborMap):
        raise ProtocolError("invalid executor field: data_write_proof")
    names = (
        "before_size",
        "before_wal_frames",
        "before_data_version",
        "after_size",
        "after_wal_frames",
        "after_data_version",
    )
    fields = _fields(value, frozenset(names), frozenset(names))
    proof = DataWriteProof(**{name: _uint(fields[name], name) for name in names})
    _validate_proof(proof)
    return proof


def _variant_fields(
    value: CborMap,
    required: frozenset[str],
    optional: frozenset[str] = frozenset(),
) -> dict[str, object]:
    allowed = frozenset({"protocol_version", "type"}) | required | optional
    return _fields(value, allowed, frozenset({"protocol_version", "type"}) | required)


def _fields(
    value: CborMap,
    allowed: frozenset[str],
    required: frozenset[str],
) -> dict[str, object]:
    fields: dict[str, object] = {}
    for key, item in value:
        if not isinstance(key, str):
            raise ProtocolError("executor field names must be text")
        if key not in allowed:
            raise ProtocolError("unknown executor field")
        fields[key] = item
    if not required.issubset(fields):
        raise ProtocolError("missing required executor field")
    return fields


def _validate_register(message: Register) -> None:
    _require_non_empty(message.executor, "executor")
    _require_non_empty(message.executor_version, "executor_version")
    if not isinstance(message.verbs, tuple) or not message.verbs:
        raise ProtocolError("invalid executor field: verbs")
    if any(not isinstance(item, str) or not item for item in message.verbs):
        raise ProtocolError("invalid executor field: verbs")
    if len(set(message.verbs)) != len(message.verbs):
        raise ProtocolError("duplicate registered verb")


def _validate_invoke(message: Invoke) -> None:
    _identifier(message.intent_id)
    _require_non_empty(message.verb, "verb")
    _require_non_empty(message.target, "target")
    _bytes(message.args, "args")
    _uint(message.deadline, "deadline")


def _validate_progress(message: Progress) -> None:
    _identifier(message.intent_id)
    if type(message.percent) is not int or not 0 <= message.percent <= 100:
        raise ProtocolError("invalid executor field: percent")
    _text(message.message, "message")


def _validate_result(message: Result) -> None:
    _identifier(message.intent_id)
    if isinstance(message.outcome, Success):
        _bytes(message.outcome.output, "output")
        if message.outcome.data_write_proof is not None:
            _validate_proof(message.outcome.data_write_proof)
    elif isinstance(message.outcome, Failure):
        _validate_error(message.outcome.error)
    else:
        raise ProtocolError("invalid result outcome")


def _validate_health(message: Health) -> None:
    status = _text(message.status, "status")
    if status not in {"ok", "unhealthy"}:
        raise ProtocolError("invalid executor field: status")
    _text(message.message, "message")


def _validate_error(error: ExecutionError) -> None:
    if not isinstance(error, ExecutionError):
        raise ProtocolError("invalid execution error")
    _require_non_empty(error.code, "error.code")
    _text(error.message, "error.message")


def _validate_proof(proof: DataWriteProof) -> None:
    if not isinstance(proof, DataWriteProof):
        raise ProtocolError("invalid data write proof")
    values = (
        proof.before_size,
        proof.before_wal_frames,
        proof.before_data_version,
        proof.after_size,
        proof.after_wal_frames,
        proof.after_data_version,
    )
    if any(type(value) is not int or value < 0 for value in values):
        raise ProtocolError("invalid data write proof")
    if proof.before_wal_frames != 0 or proof.after_wal_frames != 0:
        raise ProtocolError("invalid data write proof WAL frames")
    if proof.before_data_version == 0 or proof.after_data_version == 0:
        raise ProtocolError("invalid data write proof data version")


def _identifier(value: object) -> bytes:
    identifier = _bytes(value, "intent_id")
    if len(identifier) != INTENT_ID_LEN:
        raise ProtocolError("invalid executor field: intent_id")
    return identifier


def _require_non_empty(value: object, name: str) -> str:
    text = _text(value, name)
    if not text:
        raise ProtocolError(f"invalid executor field: {name}")
    return text


def _text(value: object, name: str) -> str:
    if not isinstance(value, str):
        raise ProtocolError(f"invalid executor field: {name}")
    return value


def _bytes(value: object, name: str) -> bytes:
    if not isinstance(value, bytes):
        raise ProtocolError(f"invalid executor field: {name}")
    return value


def _uint(value: object, name: str) -> int:
    if type(value) is not int or not 0 <= value <= (1 << 64) - 1:
        raise ProtocolError(f"invalid executor field: {name}")
    return value
