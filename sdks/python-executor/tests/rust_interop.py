"""Emits deterministic Python SDK frames for Rust decoding tests.

为 Rust 解码测试输出确定性的 Python SDK 帧。
"""

import sys

from fouettes_executor_sdk import (
    DataWriteProof,
    Register,
    Result,
    encode_message,
    write_frame,
)
from vector_support import load_documents, message_from_json

RANDOM_CASE_COUNT = 128
MASK64 = (1 << 64) - 1


class SplitMix64:
    def __init__(self, state):
        self.state = state

    def next(self):
        self.state = (self.state + 0x9E3779B97F4A7C15) & MASK64
        value = self.state
        value = ((value ^ (value >> 30)) * 0xBF58476D1CE4E5B9) & MASK64
        value = ((value ^ (value >> 27)) * 0x94D049BB133111EB) & MASK64
        return value ^ (value >> 31)


def random_messages():
    random = SplitMix64(0xC0B05EED)
    for index in range(RANDOM_CASE_COUNT):
        intent_id = random.next().to_bytes(8, "big") * 2
        branch = index % 4
        if branch == 0:
            verb_count = 1 + random.next() % 4
            yield Register(
                f"python-{random.next() % 17}",
                f"0.{random.next() % 9}.0",
                tuple(f"demo.v{number}" for number in range(verb_count)),
            )
        elif branch == 1:
            output = bytes(random.next() % 256 for _ in range(random.next() % 33))
            yield Result.success(intent_id, output)
        elif branch == 2:
            yield Result.failure(
                intent_id,
                f"demo.e{random.next() % 23}",
                f"失败 {random.next() % 101}",
            )
        else:
            yield Result.success(
                intent_id,
                bytes(random.next() % 256 for _ in range(random.next() % 17)),
                DataWriteProof(
                    before_size=random.next(),
                    before_wal_frames=0,
                    before_data_version=1 + random.next() % 1000,
                    after_size=random.next(),
                    after_wal_frames=0,
                    after_data_version=1 + random.next() % 1000,
                ),
            )


def main():
    """Summary: writes shared vectors followed by deterministic random frames.
    先写共享向量，再写固定种子的随机帧。

    Side effects: writes only binary protocol frames to stdout.
    只向 stdout 写入二进制协议帧。
    """
    messages = [
        message_from_json(document) for _, document in load_documents("executor")
    ]
    messages.extend(random_messages())
    for message in messages:
        write_frame(sys.stdout.buffer, encode_message(message))


if __name__ == "__main__":
    main()
