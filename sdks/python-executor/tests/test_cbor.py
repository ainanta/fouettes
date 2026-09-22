import struct
import unittest

import cbor2

from fouettes_executor_sdk import CborError, CborMap, dumps, loads
from vector_support import REPOSITORY_ROOT, load_documents, value_from_json

MASK64 = (1 << 64) - 1
ALPHABET = (
    0x61,
    0x7A,
    0x41,
    0x5A,
    0x30,
    0x39,
    0x20,
    0x4E2D,
    0x6587,
    0x1F600,
    0xE9,
    0x0A,
)


class SplitMix64:
    def __init__(self, state):
        self.state = state

    def next(self):
        self.state = (self.state + 0x9E3779B97F4A7C15) & MASK64
        value = self.state
        value = ((value ^ (value >> 30)) * 0xBF58476D1CE4E5B9) & MASK64
        value = ((value ^ (value >> 27)) * 0x94D049BB133111EB) & MASK64
        return value ^ (value >> 31)


def generate_value(random, depth=0):
    kind = random.next() % (12 if depth < 4 else 9)
    if kind == 0:
        return random.next()
    if kind == 1:
        return -1 - random.next()
    if kind == 2:
        return bytes(random.next() % 256 for _ in range(random.next() % 17))
    if kind == 3:
        return "".join(
            chr(ALPHABET[random.next() % len(ALPHABET)])
            for _ in range(random.next() % 13)
        )
    if kind == 4:
        bits = random.next()
        if (bits >> 52) & 0x7FF == 0x7FF:
            bits = 0
        return struct.unpack(">d", bits.to_bytes(8, "big"))[0]
    if kind == 5:
        return random.next() % 2 == 0
    if kind == 6:
        return None
    if kind == 7:
        return cbor2.undefined
    if kind == 8:
        value = random.next() % 256
        return cbor2.CBORSimpleValue(0 if 20 <= value <= 31 else value)
    if kind == 9:
        return [generate_value(random, depth + 1) for _ in range(random.next() % 9)]
    if kind == 10:
        entries = []
        seen = set()
        for _ in range(random.next() % 9):
            key = generate_value(random, depth + 1)
            value = generate_value(random, depth + 1)
            encoded_key = dumps(key)
            if encoded_key not in seen:
                seen.add(encoded_key)
                entries.append((key, value))
        return CborMap(entries)
    return cbor2.CBORTag(random.next(), generate_value(random, depth + 1))


class CborVectorTest(unittest.TestCase):
    def test_positive_vectors_when_encoded_and_decoded_preserve_canonical_bytes(self):
        documents = [
            document for _, document in load_documents("cbor") if document["valid"]
        ]
        self.assertGreater(len(documents), 20)
        for path, document in load_documents("cbor"):
            if not document["valid"]:
                continue
            with self.subTest(vector=path.name):
                expected = bytes.fromhex(document["hex"])
                value = value_from_json(document["decoded"])
                self.assertEqual(dumps(value), expected)
                self.assertEqual(dumps(loads(expected)), expected)

    def test_negative_vectors_when_decoded_are_rejected(self):
        documents = [
            document for _, document in load_documents("cbor") if not document["valid"]
        ]
        self.assertGreaterEqual(len(documents), 6)
        for path, document in load_documents("cbor"):
            if document["valid"]:
                continue
            with self.subTest(vector=path.name, rule=document["reject_rule"]):
                with self.assertRaises(CborError):
                    loads(bytes.fromhex(document["hex"]))

    def test_cross_lang_values_when_generated_match_one_thousand_rust_lines(self):
        random = SplitMix64(0xC0B05EED)
        fixture = (
            REPOSITORY_ROOT / "proto" / "test-vectors" / "cbor" / "cross-lang-1000.hex"
        )
        expected_lines = fixture.read_text(encoding="ascii").splitlines()
        self.assertEqual(len(expected_lines), 1000)
        for index, expected_hex in enumerate(expected_lines):
            with self.subTest(case=index):
                encoded = dumps(generate_value(random))
                self.assertEqual(encoded.hex(), expected_hex)
                self.assertEqual(dumps(loads(encoded)), encoded)

    def test_map_with_duplicate_entries_when_encoded_is_rejected(self):
        with self.assertRaisesRegex(CborError, "duplicate"):
            dumps(CborMap([("a", 1), ("a", 2)]))

    def test_non_finite_float_when_encoded_is_rejected(self):
        for value in (float("nan"), float("inf"), float("-inf")):
            with self.subTest(value=value), self.assertRaises(CborError):
                dumps(value)


if __name__ == "__main__":
    unittest.main()
