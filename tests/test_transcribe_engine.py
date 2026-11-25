import stat
import tempfile
import unittest
import wave
from array import array
from pathlib import Path

from transcribe_engine import TranscribeCppEngine
from whisper_server import WhisperResponse


def _wav(path: Path, amplitude: int, seconds: float = 3.0) -> Path:
    n = int(16000 * seconds)
    samples = array("h", [amplitude if i % 2 else -amplitude for i in range(n)])
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(samples.tobytes())
    return path


def _cli(path: Path, body: str) -> Path:
    path.write_text("#!/bin/sh\n" + body + "\n")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


class Fallback:
    def __init__(self):
        self.calls = 0

    def transcribe_detailed(self, p):
        self.calls += 1
        return WhisperResponse(text="whisper text", backend="server")


class TranscribeEngineTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.loud = _wav(self.tmp / "loud.wav", 8000)
        self.silent = _wav(self.tmp / "silent.wav", 0)

    # The fake CLI writes its text to the path after -o (args: ... -o OUT AUDIO).
    def _engine(self, body):
        fb = Fallback()
        cli = _cli(self.tmp / "cli.sh", body)
        return TranscribeCppEngine(cli, self.tmp / "m.gguf", "gigaam-v3-e2e-rnnt", fb), fb

    def test_text_from_output_file(self):
        e, fb = self._engine('while [ "$1" != "-o" ]; do shift; done; printf "Привет.\\n  Мир." > "$2"')
        r = e.transcribe_detailed(self.loud)
        self.assertEqual(r.text, "Привет. Мир.")
        self.assertEqual(r.backend, "gigaam-v3-e2e-rnnt")
        self.assertEqual(fb.calls, 0)

    def test_cli_error_falls_back(self):
        e, fb = self._engine("echo boom >&2; exit 3")
        r = e.transcribe_detailed(self.loud)
        self.assertEqual(r.text, "whisper text")
        self.assertTrue(r.retried)
        self.assertEqual(fb.calls, 1)

    def test_empty_on_loud_audio_falls_back(self):
        e, fb = self._engine('while [ "$1" != "-o" ]; do shift; done; : > "$2"')
        self.assertEqual(e.transcribe_detailed(self.loud).text, "whisper text")
        self.assertEqual(fb.calls, 1)

    def test_empty_on_silence_stays_empty(self):
        e, fb = self._engine('while [ "$1" != "-o" ]; do shift; done; : > "$2"')
        self.assertEqual(e.transcribe_detailed(self.silent).text, "")
        self.assertEqual(fb.calls, 0)


if __name__ == "__main__":
    unittest.main()
