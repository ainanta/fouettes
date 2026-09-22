import unittest

from fouettes_executor_sdk import (
    CborMap,
    Health,
    ProtocolError,
    Register,
    Result,
    decode_message,
    dumps,
    encode_message,
    loads,
)
from vector_support import load_documents, message_from_json


class ProtocolVectorTest(unittest.TestCase):
    def test_shared_messages_when_encoded_and_decoded_match_golden_bytes(self):
        documents = load_documents("executor")
        self.assertEqual(len(documents), 7)
        observed_types = set()
        for path, document in documents:
            with self.subTest(vector=path.name):
                message = message_from_json(document)
                expected = bytes.fromhex(document["hex"])
                self.assertEqual(encode_message(message), expected)
                self.assertEqual(decode_message(expected), message)
                observed_types.add(document["message"])
        self.assertEqual(
            observed_types, {"register", "invoke", "progress", "result", "health"}
        )

    def test_message_with_unknown_field_when_decoded_is_rejected(self):
        health = loads(encode_message(Health("ok")))
        self.assertIsInstance(health, CborMap)
        extended = CborMap([*health, ("internal", 1)])
        with self.assertRaisesRegex(ProtocolError, "unknown"):
            decode_message(dumps(extended))

    def test_message_with_unsupported_version_when_decoded_is_rejected(self):
        health = loads(encode_message(Health("ok")))
        changed = CborMap(
            (key, 2 if key == "protocol_version" else value) for key, value in health
        )
        with self.assertRaisesRegex(ProtocolError, "version"):
            decode_message(dumps(changed))

    def test_success_with_failure_payload_when_decoded_is_rejected(self):
        documents = dict(load_documents("executor"))
        success = next(
            document
            for path, document in documents.items()
            if path.name == "result-success.json"
        )
        result = loads(bytes.fromhex(success["hex"]))
        mixed = CborMap(
            [*result, ("error", CborMap([("code", "failed"), ("message", "")]))]
        )
        with self.assertRaises(ProtocolError):
            decode_message(dumps(mixed))

    def test_success_with_null_write_proof_when_decoded_is_rejected(self):
        documents = dict(load_documents("executor"))
        success = next(
            document
            for path, document in documents.items()
            if path.name == "result-success.json"
        )
        result = loads(bytes.fromhex(success["hex"]))
        invalid = CborMap([*result, ("data_write_proof", None)])
        with self.assertRaisesRegex(ProtocolError, "data_write_proof"):
            decode_message(dumps(invalid))

    def test_register_with_duplicate_verbs_when_encoded_is_rejected(self):
        message = Register("python", "1", ("demo.echo", "demo.echo"))
        with self.assertRaisesRegex(ProtocolError, "duplicate"):
            encode_message(message)

    def test_result_with_short_identifier_when_encoded_is_rejected(self):
        message = Result.success(b"short", b"")
        with self.assertRaisesRegex(ProtocolError, "intent_id"):
            encode_message(message)


if __name__ == "__main__":
    unittest.main()
