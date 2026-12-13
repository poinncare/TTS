import io
import sys
import unittest
from unittest.mock import patch

import edge_speech


class EdgeSpeechTests(unittest.IsolatedAsyncioTestCase):
    async def test_ava_sends_the_bilingual_text_and_writes_only_audio(self):
        async def stream():
            yield {"type": "SentenceBoundary", "text": "Проверка. Ready to go."}
            yield {"type": "audio", "data": b"mp3"}

        text = "Проверка. Ready to go."
        output = io.TextIOWrapper(io.BytesIO())
        with patch.object(edge_speech.edge_tts, "Communicate") as communicate:
            communicate.return_value.stream.side_effect = stream
            with patch.object(sys, "stdout", output):
                self.assertTrue(await edge_speech.synthesize(text))
            self.assertEqual(communicate.call_args.args, (text, "en-US-AvaMultilingualNeural"))
        self.assertEqual(output.buffer.getvalue(), b"mp3")

    async def test_blank_text_avoids_a_request(self):
        with patch.object(edge_speech.edge_tts, "Communicate") as communicate:
            self.assertFalse(await edge_speech.synthesize(" \n"))
            communicate.assert_not_called()


if __name__ == "__main__":
    unittest.main()
