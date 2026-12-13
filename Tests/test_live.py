import json
import pathlib
import tempfile
import unittest
from unittest import mock

import LiveSpeech


class LiveTests(unittest.TestCase):
    def test_no_code_or_unpinned_model(self):
        with self.assertRaises(ValueError):
            LiveSpeech.recognizer("wrong", pathlib.Path("."))
        with mock.patch("ModelIntegrity.verify_model", side_effect=ValueError("bad hash")) as verify:
            with self.assertRaisesRegex(ValueError, "bad hash"):
                LiveSpeech.recognizer("cohere-nano", pathlib.Path("."))
            self.assertEqual(verify.call_count, 1)

    def test_vocabulary_is_bounded_and_literal(self):
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "terms"
            self.assertEqual(LiveSpeech.vocabulary(path), {})
            path.write_text(json.dumps({"ok": "OK", "nil": 4, "": "x", "a": "x" * 200}))
            self.assertEqual(LiveSpeech.vocabulary(path), {"ok": "OK"})
            path.write_text(json.dumps({str(i): "x" for i in range(257)}))
            self.assertEqual(LiveSpeech.vocabulary(path), {})

    def test_reset_erases_audio_and_context(self):
        worker = LiveSpeech.Recognition(lambda x: "", pathlib.Path("missing"))
        worker.pending.extend(b"1234")
        worker.committed.append("sample")
        worker.session = "11"
        worker.reset()
        self.assertEqual(worker.pending, bytearray())
        self.assertEqual(worker.committed, [])
        self.assertIsNone(worker.session)
