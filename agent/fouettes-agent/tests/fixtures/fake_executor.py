"""Scripted executor used by real child-process supervision tests.
用于真实子进程监管测试的脚本化 executor。
"""

import os
from pathlib import Path
import signal
import sys
import threading
import time


MODE = sys.argv[1] if len(sys.argv) > 1 else "normal"
RECORD = Path(sys.argv[2]) if len(sys.argv) > 2 and sys.argv[2] else None
NAME = sys.argv[3] if len(sys.argv) > 3 else "fake"
VERBS = sys.argv[4].split(",") if len(sys.argv) > 4 else ["svc.stop"]
WRITE_LOCK = threading.Lock()


def head(major, length):
    if length < 24:
        return bytes([(major << 5) | length])
    if length < 256:
        return bytes([(major << 5) | 24, length])
    if length < 65536:
        return bytes([(major << 5) | 25]) + length.to_bytes(2, "big")
    return bytes([(major << 5) | 26]) + length.to_bytes(4, "big")


def text(value):
    encoded = value.encode("utf-8")
    return head(3, len(encoded)) + encoded


def byte_string(value):
    return head(2, len(value)) + value


def uint(value):
    return head(0, value)


def array(values):
    return head(4, len(values)) + b"".join(values)


def cbor_map(entries):
    encoded = [(text(key), value) for key, value in entries]
    encoded.sort(key=lambda pair: (len(pair[0]), pair[0]))
    return head(5, len(encoded)) + b"".join(key + value for key, value in encoded)


def send(value):
    with WRITE_LOCK:
        sys.stdout.buffer.write(len(value).to_bytes(4, "big") + value)
        sys.stdout.buffer.flush()


def read_exact(length):
    data = bytearray()
    while len(data) < length:
        chunk = sys.stdin.buffer.read(length - len(data))
        if not chunk:
            raise EOFError
        data.extend(chunk)
    return bytes(data)


def receive():
    length = int.from_bytes(read_exact(4), "big")
    if length > 1024 * 1024:
        raise ValueError("frame too large")
    return read_exact(length)


def decode_length(data, offset, additional):
    if additional < 24:
        return additional, offset
    widths = {24: 1, 25: 2, 26: 4, 27: 8}
    width = widths[additional]
    return int.from_bytes(data[offset : offset + width], "big"), offset + width


def decode_value(data, offset=0):
    initial = data[offset]
    major, additional = initial >> 5, initial & 0x1F
    length, offset = decode_length(data, offset + 1, additional)
    if major == 0:
        return length, offset
    if major in (2, 3):
        end = offset + length
        value = data[offset:end]
        return (value if major == 2 else value.decode("utf-8")), end
    if major == 4:
        values = []
        for _ in range(length):
            value, offset = decode_value(data, offset)
            values.append(value)
        return values, offset
    if major == 5:
        values = {}
        for _ in range(length):
            key, offset = decode_value(data, offset)
            value, offset = decode_value(data, offset)
            values[key] = value
        return values, offset
    raise ValueError("unsupported fixture value")


def decode(data):
    value, offset = decode_value(data)
    if offset != len(data):
        raise ValueError("trailing bytes")
    return value


def register():
    version = 2 if MODE == "version_mismatch" else 1
    send(
        cbor_map(
            [
                ("protocol_version", uint(version)),
                ("type", text("register")),
                ("executor", text(NAME)),
                ("executor_version", text("1.0.0")),
                ("verbs", array([text(verb) for verb in VERBS])),
            ]
        )
    )


def health_loop():
    while True:
        time.sleep(0.03)
        try:
            send(
                cbor_map(
                    [
                        ("protocol_version", uint(1)),
                        ("type", text("health")),
                        ("status", text("ok")),
                        ("message", text("")),
                    ]
                )
            )
        except (BrokenPipeError, OSError):
            return


def record(kind, invoke):
    if RECORD is not None:
        with RECORD.open("a", encoding="utf-8") as output:
            output.write(f"{kind} {invoke['intent_id'].hex()} {invoke['verb']}\n")


def invocation_count():
    if RECORD is None or not RECORD.exists():
        return 0
    return sum(
        1
        for line in RECORD.read_text(encoding="utf-8").splitlines()
        if line.startswith("invoke ")
    )


def result(invoke, failed=False):
    entries = [
        ("protocol_version", uint(1)),
        ("type", text("result")),
        ("intent_id", byte_string(invoke["intent_id"])),
        ("status", text("failure" if failed else "success")),
    ]
    if failed:
        entries.append(
            (
                "error",
                cbor_map(
                    [
                        ("code", text("executor_failure")),
                        ("message", text("injected failure")),
                    ]
                ),
            )
        )
    else:
        entries.append(("output", byte_string(invoke["args"])))
    send(cbor_map(entries))


def main():
    if MODE == "timeout_ignore_term":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    register()
    if MODE == "version_mismatch":
        time.sleep(10)
        return
    if MODE != "no_health":
        threading.Thread(target=health_loop, daemon=True).start()
    while True:
        try:
            invoke = decode(receive())
        except EOFError:
            return
        record("invoke", invoke)
        if MODE == "crash_once" and invocation_count() == 1:
            os._exit(1)
        if MODE == "crash":
            os._exit(1)
        if MODE == "orphan" and invocation_count() == 1:
            import subprocess

            subprocess.Popen(
                ["/bin/sleep", "60"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            os._exit(1)
        if MODE == "memory_hog":
            value = bytearray(256 * 1024 * 1024)
            time.sleep(10)
            continue
        if MODE in ("timeout", "timeout_ignore_term", "no_health"):
            time.sleep(10)
            continue
        if MODE == "serial":
            record("start", invoke)
            time.sleep(0.12)
            record("end", invoke)
        result(invoke, failed=MODE == "failure")


if __name__ == "__main__":
    main()
