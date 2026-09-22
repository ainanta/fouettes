import io
import unittest

from fouettes_executor_sdk import (
    Executor,
    Failure,
    Health,
    Invoke,
    Progress,
    Register,
    Result,
    Success,
    VerbError,
    decode_message,
    encode_frame,
    encode_message,
    read_frame,
    verb,
)


@verb("demo.echo", inverse="demo.undo")
def echo(invocation):
    return invocation.args


@verb("demo.undo", inverse="demo.echo")
def undo(invocation):
    return invocation.args


@verb("demo.fail", inverse="demo.undo")
def fail(_invocation):
    raise VerbError("demo.failed", "safe diagnostic")


@verb("demo.crash", inverse="demo.undo")
def crash(_invocation):
    raise RuntimeError("internal detail")


@verb("demo.invalid", inverse="demo.undo")
def invalid_output(_invocation):
    return "not bytes"


def invoke(identifier, name, args=b"\xa0"):
    return Invoke(bytes([identifier]) * 16, name, "/svc/web", args, 1_000)


def run_with_messages(handlers, messages):
    incoming = b"".join(encode_frame(encode_message(message)) for message in messages)
    outgoing = io.BytesIO()
    status = Executor(
        "python-test",
        "1.0.0",
        handlers,
        health_interval_seconds=60,
        reader=io.BytesIO(incoming),
        writer=outgoing,
    ).run()
    outgoing.seek(0)
    decoded = []
    while True:
        try:
            decoded.append(decode_message(read_frame(outgoing)))
        except EOFError:
            return status, decoded


class VerbRegistryTest(unittest.TestCase):
    def test_registry_when_handlers_are_decorated_preserves_order_and_inverse(self):
        executor = Executor("python", "1", [echo, undo])
        self.assertEqual(executor.registered_verbs, ("demo.echo", "demo.undo"))
        self.assertEqual(executor.inverse("demo.echo"), "demo.undo")
        self.assertIsNone(executor.inverse("missing"))

    def test_registry_when_verb_is_duplicate_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "duplicate"):
            Executor("python", "1", [echo, echo])

    def test_decorator_when_inverse_is_empty_is_rejected(self):
        with self.assertRaises(ValueError):
            verb("demo.echo", inverse="")


class ExecutorRuntimeTest(unittest.TestCase):
    def test_runtime_when_echo_and_undo_are_invoked_returns_original_bytes(self):
        arguments = b"\xa1\x61x\x01"
        status, messages = run_with_messages(
            [echo, undo],
            [invoke(1, "demo.echo", arguments), invoke(2, "demo.undo", arguments)],
        )
        self.assertEqual(status, 0)
        self.assertEqual(
            messages[0], Register("python-test", "1.0.0", ("demo.echo", "demo.undo"))
        )
        results = [message for message in messages if isinstance(message, Result)]
        self.assertEqual(
            results,
            [
                Result(invoke(1, "demo.echo").intent_id, Success(arguments)),
                Result(invoke(2, "demo.undo").intent_id, Success(arguments)),
            ],
        )
        self.assertTrue(
            all(
                isinstance(message, Progress)
                for message in messages[1:-1]
                if not isinstance(message, Result)
            )
        )

    def test_runtime_when_handler_raises_verb_error_returns_structured_failure(self):
        status, messages = run_with_messages([fail], [invoke(3, "demo.fail")])
        self.assertEqual(status, 0)
        result = messages[-1]
        self.assertIsInstance(result.outcome, Failure)
        self.assertEqual(result.outcome.error.code, "demo.failed")
        self.assertEqual(result.outcome.error.message, "safe diagnostic")

    def test_runtime_when_verb_is_unknown_returns_structured_failure(self):
        status, messages = run_with_messages([echo], [invoke(4, "demo.missing")])
        self.assertEqual(status, 0)
        self.assertEqual(messages[-1].outcome.error.code, "verb_not_registered")

    def test_runtime_when_handler_fails_unexpectedly_sanitizes_diagnostic(self):
        status, messages = run_with_messages([crash], [invoke(5, "demo.crash")])
        self.assertEqual(status, 0)
        self.assertEqual(messages[-1].outcome.error.code, "verb_failed")
        self.assertNotIn(b"internal detail", encode_message(messages[-1]))

    def test_runtime_when_handler_returns_non_bytes_returns_structured_failure(self):
        status, messages = run_with_messages(
            [invalid_output], [invoke(6, "demo.invalid")]
        )
        self.assertEqual(status, 0)
        self.assertEqual(messages[-1].outcome.error.code, "verb_failed")

    def test_runtime_when_input_is_not_invoke_closes_protocol_channel(self):
        status, messages = run_with_messages([echo], [Health("ok")])
        self.assertEqual(status, 1)
        self.assertEqual(len(messages), 1)
        self.assertIsInstance(messages[0], Register)


if __name__ == "__main__":
    unittest.main()
