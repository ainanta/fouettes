"""Decorator registration and supervised stdio runtime.

装饰器注册与受监管 stdio 运行时。
"""

from __future__ import annotations

import math
import sys
import threading
from collections.abc import Callable, Iterable
from typing import BinaryIO, TypeAlias

from .frame import FrameError, read_frame, write_frame
from .protocol import (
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

DEFAULT_HEALTH_INTERVAL_SECONDS = 1.0
_HEALTH_JOIN_TIMEOUT_SECONDS = 1.0


class VerbError(Exception):
    """Summary: requests a structured execution failure with non-secret diagnostics.
    请求返回包含非机密诊断的结构化执行失败。

    Params: `code` is a non-empty stable identifier; `message` may be empty.
    `code` 是非空稳定标识；`message` 可为空。
    Errors: invalid codes or message types raise `ValueError` at construction.
    非法代码或消息类型在构造时抛出 `ValueError`。
    """

    def __init__(self, code: str, message: str = "") -> None:
        """Summary: validates and stores diagnostics intended for the wire result.
        校验并保存可写入线上结果的诊断。
        """
        if not isinstance(code, str) or not code or not isinstance(message, str):
            raise ValueError("verb error requires a non-empty code and text message")
        super().__init__(message)
        self.code = code
        self.message = message


class _VerbDefinition:
    def __init__(self, name: str, inverse: str, handler: VerbHandler) -> None:
        self.name = name
        self.inverse = inverse
        self.handler = handler


VerbHandler: TypeAlias = Callable[[Invoke], bytes]


def verb(name: str, *, inverse: str) -> Callable[[VerbHandler], VerbHandler]:
    """Summary: declares a verb and inverse without global registration state.
    声明动词及 inverse，不使用全局注册状态。

    Params: both names must be non-empty text; the handler receives one `Invoke`.
    两个名称都必须是非空文本；处理函数接收一个 `Invoke`。
    Returns: a decorator that preserves the callable and attaches registration metadata.
    返回保留原可调用对象并附加注册元数据的装饰器。
    Errors: raises `ValueError` for invalid names or unsupported callables.
    名称非法或可调用对象不支持元数据时抛出 `ValueError`。
    Side effects: mutates only the decorated callable's metadata.
    仅修改被装饰可调用对象的元数据。
    Example: `@verb("demo.echo", inverse="demo.undo")` above a function returning bytes.
    示例：在返回字节的函数上使用 `@verb("demo.echo", inverse="demo.undo")`。
    """
    if (
        not isinstance(name, str)
        or not name
        or not isinstance(inverse, str)
        or not inverse
    ):
        raise ValueError("verb and inverse names must be non-empty text")

    def decorate(handler: VerbHandler) -> VerbHandler:
        if not callable(handler):
            raise ValueError("verb handler must be callable")
        try:
            handler._fouettes_verb_definition = _VerbDefinition(name, inverse, handler)
        except (AttributeError, TypeError) as error:
            raise ValueError(
                "verb handler cannot carry registration metadata"
            ) from error
        return handler

    return decorate


class Executor:
    """Summary: owns an explicit verb registry and serves serial invocations over stdio.
    持有显式动词注册表，并通过 stdio 串行处理调用。

    Params: `handlers` must contain decorated functions; `reader` and `writer`
    default to binary stdin/stdout when `run` starts. The health interval must
    be positive and finite.
    `handlers` 必须包含被装饰函数；`reader` 与 `writer` 在 `run` 启动时默认使用二进制
    stdin/stdout；健康周期必须为正且有限。
    Errors: construction rejects empty registries, undecorated handlers,
    and duplicate verbs.
    构造时拒绝空注册表、未装饰处理函数及重复动词。
    Concurrency: one instance serves one process and is not safe for concurrent
    `run` calls; invocation handlers are serial, while health and result writes
    share a lock.
    一个实例服务一个进程，不支持并发 `run`；调用处理串行，健康写入与结果写入共用锁。
    Side effects: `run` consumes streams, starts one daemon health thread,
    and writes protocol frames.
    `run` 消耗流、启动一个守护健康线程并写入协议帧。
    """

    def __init__(
        self,
        name: str,
        version: str,
        handlers: Iterable[VerbHandler],
        *,
        health_interval_seconds: float = DEFAULT_HEALTH_INTERVAL_SECONDS,
        reader: BinaryIO | None = None,
        writer: BinaryIO | None = None,
    ) -> None:
        """Summary: validates identity and builds an insertion-ordered registry.
        校验身份并构建保持插入顺序的注册表。
        """
        if (
            not isinstance(name, str)
            or not name
            or not isinstance(version, str)
            or not version
        ):
            raise ValueError("executor name and version must be non-empty text")
        if not math.isfinite(health_interval_seconds) or health_interval_seconds <= 0:
            raise ValueError("health interval must be positive and finite")
        self._name = name
        self._version = version
        self._definitions: dict[str, _VerbDefinition] = {}
        for handler in handlers:
            definition = getattr(handler, "_fouettes_verb_definition", None)
            if not isinstance(definition, _VerbDefinition):
                raise ValueError("every handler must use the verb decorator")
            if definition.name in self._definitions:
                raise ValueError("duplicate verb registration")
            self._definitions[definition.name] = definition
        if not self._definitions:
            raise ValueError("executor requires at least one verb")
        self._health_interval_seconds = health_interval_seconds
        self._reader = reader
        self._writer = writer
        self._write_lock = threading.Lock()
        self._stop_health = threading.Event()

    @property
    def registered_verbs(self) -> tuple[str, ...]:
        """Summary: returns verb names in registration order for the handshake.
        按注册顺序返回握手使用的动词名。
        """
        return tuple(self._definitions)

    def inverse(self, name: str) -> str | None:
        """Summary: returns the declared inverse, or `None` for an unknown verb.
        返回已声明 inverse；未知动词返回 `None`。

        Params: `name` is the exact registered verb text. 参数 `name` 是精确注册动词名。
        Side effects: none. 无副作用。
        """
        definition = self._definitions.get(name)
        return definition.inverse if definition is not None else None

    def run(self) -> int:
        """Summary: sends registration, then serves invocations until EOF or failure.
        首先发送注册，随后处理调用，直至 EOF 或失败。

        Returns: zero for clean input EOF or shutdown, one for framing, protocol,
        or stream failure.
        正常输入 EOF 或关闭返回零；帧、协议或流失败返回一。
        Errors: execution failures are encoded as `Result`; malformed protocol
        input closes the channel.
        执行失败编码为 `Result`；非法协议输入关闭通道。
        Concurrency: invokes are serial; no deadline timer or process control
        is introduced.
        调用串行处理；不引入 deadline 计时器或进程控制。
        Side effects: writes register/progress/result/health frames and starts
        a health thread.
        写入 register/progress/result/health 帧并启动健康线程。
        """
        reader = self._reader if self._reader is not None else sys.stdin.buffer
        writer = self._writer if self._writer is not None else sys.stdout.buffer
        self._writer = writer
        self._stop_health.clear()
        try:
            self._write_message(
                Register(self._name, self._version, self.registered_verbs)
            )
        except (FrameError, OSError, ProtocolError):
            return 1
        health = threading.Thread(target=self._health_loop, daemon=True)
        health.start()
        try:
            while True:
                try:
                    message = decode_message(read_frame(reader))
                    if not isinstance(message, Invoke):
                        raise ProtocolError("executor input must be invoke")
                    self._handle_invoke(message)
                except EOFError:
                    return 0
                except (FrameError, OSError, ProtocolError):
                    return 1
        finally:
            self._stop_health.set()
            health.join(timeout=_HEALTH_JOIN_TIMEOUT_SECONDS)

    def _handle_invoke(self, invocation: Invoke) -> None:
        self._write_message(Progress(invocation.intent_id, 0, "invocation started"))
        definition = self._definitions.get(invocation.verb)
        if definition is None:
            self._write_message(
                Result(
                    invocation.intent_id,
                    Failure(_unknown_verb_error()),
                )
            )
            return
        try:
            output = definition.handler(invocation)
            if not isinstance(output, bytes):
                raise TypeError("verb handler must return bytes")
        except VerbError as error:
            outcome = Failure(ExecutionError(error.code, error.message))
        except Exception:
            outcome = Failure(_sanitized_execution_error())
        else:
            self._write_message(
                Progress(invocation.intent_id, 100, "invocation completed")
            )
            outcome = Success(output)
        self._write_message(Result(invocation.intent_id, outcome))

    def _health_loop(self) -> None:
        while not self._stop_health.wait(self._health_interval_seconds):
            try:
                self._write_message(Health("ok"))
            except (FrameError, OSError, ProtocolError):
                return

    def _write_message(self, message: Register | Progress | Result | Health) -> None:
        body = encode_message(message)
        with self._write_lock:
            if self._writer is None:
                raise OSError("executor output is not configured")
            write_frame(self._writer, body)


def _unknown_verb_error() -> ExecutionError:
    return ExecutionError("verb_not_registered", "the verb is not currently registered")


def _sanitized_execution_error() -> ExecutionError:
    return ExecutionError("verb_failed", "verb execution failed")
