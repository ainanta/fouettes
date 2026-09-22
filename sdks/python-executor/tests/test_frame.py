import io
import unittest

from fouettes_executor_sdk import (
    MAX_FRAME_BODY_LEN,
    FrameError,
    decode_frame,
    encode_frame,
    read_frame,
    write_frame,
)


class OneByteReader:
    def __init__(self, data):
        self._stream = io.BytesIO(data)

    def read(self, length):
        return self._stream.read(min(length, 1))


class PrefixOnlyReader:
    def __init__(self, prefix):
        self._prefix = io.BytesIO(prefix)
        self.body_reads = 0

    def read(self, length):
        if self._prefix.tell() < 4:
            return self._prefix.read(length)
        self.body_reads += 1
        raise AssertionError("oversized frame body must not be read")


class PartialWriter:
    def __init__(self):
        self.data = bytearray()
        self.flushes = 0

    def write(self, data):
        accepted = min(len(data), 3)
        self.data.extend(data[:accepted])
        return accepted

    def flush(self):
        self.flushes += 1


class FrameTest(unittest.TestCase):
    def test_frame_when_lengths_vary_enforces_exact_boundary(self):
        body = b"\xa0"
        framed = encode_frame(body)
        self.assertEqual(framed, b"\x00\x00\x00\x01\xa0")
        self.assertEqual(decode_frame(framed), body)
        for invalid in (b"\x00" * 3, framed + b"\x00", framed[:-1]):
            with self.subTest(invalid=invalid), self.assertRaises(FrameError):
                decode_frame(invalid)

    def test_frame_when_body_exceeds_limit_is_rejected(self):
        with self.assertRaises(FrameError):
            encode_frame(bytes(MAX_FRAME_BODY_LEN + 1))
        reader = PrefixOnlyReader((MAX_FRAME_BODY_LEN + 1).to_bytes(4, "big"))
        with self.assertRaises(FrameError):
            read_frame(reader)
        self.assertEqual(reader.body_reads, 0)

    def test_frame_when_every_byte_is_fragmented_reassembles_body(self):
        body = bytes(range(256))
        stream = io.BytesIO()
        write_frame(stream, body)
        stream.seek(0)
        self.assertEqual(read_frame(OneByteReader(stream.getvalue())), body)

    def test_frames_when_coalesced_are_read_at_each_boundary(self):
        stream = io.BytesIO(encode_frame(b"\xa0") + encode_frame(b"\x81\x01"))
        self.assertEqual(read_frame(stream), b"\xa0")
        self.assertEqual(read_frame(stream), b"\x81\x01")
        with self.assertRaises(EOFError):
            read_frame(stream)

    def test_frame_when_writer_accepts_partial_writes_flushes_complete_frame(self):
        writer = PartialWriter()
        write_frame(writer, b"abcdef")
        self.assertEqual(writer.data, encode_frame(b"abcdef"))
        self.assertEqual(writer.flushes, 1)

    def test_frame_when_body_is_truncated_is_rejected(self):
        with self.assertRaises(FrameError):
            read_frame(io.BytesIO(b"\x00\x00\x00\x02\xa0"))


if __name__ == "__main__":
    unittest.main()
