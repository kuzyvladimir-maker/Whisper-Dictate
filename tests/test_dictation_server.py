from __future__ import annotations

import contextlib
import http.client
import io
import json
import os
import socket
import stat
import subprocess
import tempfile
import threading
import time
import unittest
import wave
from pathlib import Path
from unittest.mock import Mock, patch

from cleaner import TextCleaner
from dictation_server import (
    AFCONVERT,
    ENGINE,
    FALLBACK_ENGINE,
    MAX_AUDIO_BYTES,
    DictationHTTPServer,
    DictationPipeline,
    LocalEngine,
    RequestError,
    bind_addresses,
    load_token,
)
from transcriber import Transcriber
from vocabulary import Vocabulary
from whisper_server import WhisperResponse

RAW = "Ну, отправь макет на ревью. Перед публикацией проверь остатки."
FILTERED = "Отправь макет на ревью. Перед публикацией проверь остатки."
TOKEN = "synthetic-test-token"


def wav_bytes(*, seconds: float = 1, rate: int = 16000, channels: int = 1) -> bytes:
    buffer = io.BytesIO()
    with wave.open(buffer, "wb") as wav:
        wav.setparams((channels, 2, rate, 0, "NONE", "not compressed"))
        wav.writeframes(b"\x00\x10\x00\xf0" * int(seconds * rate * channels / 2))
    return buffer.getvalue()


class FakeEngine:
    model_id = ENGINE

    def __init__(self) -> None:
        self.calls = []
        self.text = RAW
        self.peak = 0.25

    def transcribe(self, audio: Path, lang: str | None, deadline: float) -> WhisperResponse:
        with wave.open(str(audio), "rb") as wav:
            self.calls.append((wav.getframerate(), wav.getnchannels(), wav.getsampwidth(), lang, audio))
        return WhisperResponse(self.text, self.model_id, audio_peak=self.peak)


class FakeCleaner(TextCleaner):
    def __init__(self, vocabulary: Vocabulary) -> None:
        super().__init__({"cleanup_min_words": 1}, vocabulary, log=lambda _: None)
        self.reply = FILTERED
        self.calls = []
        self.failure = None

    def _clean_gemini(self, text: str, context: str | None, mode: str, deadline: float) -> tuple[str, str]:
        self.calls.append((text, context, mode))
        if self.failure is not None:
            raise self.failure
        return self.reply, "gemini-fake"


class DictationHTTPTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.directory = Path(tmp.name)
        vocabulary = Vocabulary(self.directory / "dictionary.txt", self.directory / "dictionaries")
        self.engine = FakeEngine()
        self.cleaner = FakeCleaner(vocabulary)
        pipeline = DictationPipeline(self.engine, self.cleaner, Transcriber(None, vocabulary=vocabulary, fillers=True))
        self.server = DictationHTTPServer(("127.0.0.1", 0), TOKEN, pipeline)
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01})
        self.thread.start()
        self.addCleanup(self.close_server)

    def close_server(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()

    def request(self, path="/v1/dictate", *, audio=None, mime="audio/wav",
                auth="Bearer " + TOKEN, method="POST", headers=None):
        if audio is None and method == "POST":
            audio = wav_bytes()
        request_headers = {"Content-Type": mime}
        if auth is not None:
            request_headers["Authorization"] = auth
        request_headers.update(headers or {})
        connection = http.client.HTTPConnection(*self.server.server_address, timeout=5)
        try:
            connection.request(method, path, body=audio, headers=request_headers)
            with connection.getresponse() as response:
                return response.status, json.load(response)
        finally:
            connection.close()

    def test_health_needs_no_token(self) -> None:
        self.assertEqual(
            self.request("/v1/health", method="GET", auth=None),
            (200, {"ok": True, "engine": ENGINE, "version": 1}),
        )

    def test_health_connection_reused_for_dictation(self) -> None:
        connection = http.client.HTTPConnection(*self.server.server_address, timeout=2)
        self.addCleanup(connection.close)
        connection.request("GET", "/v1/health")
        with connection.getresponse() as reply:
            self.assertEqual(reply.version, 11)
            self.assertEqual(reply.status, 200)
            reply.read()
        active_socket = connection.sock
        connection.request("POST", "/v1/dictate?cleanup=0", wav_bytes(),
                           {"Authorization": "Bearer " + TOKEN, "Content-Type": "audio/wav"})
        with connection.getresponse() as reply:
            self.assertEqual(reply.status, 200)
            reply.read()
        self.assertIsNotNone(active_socket)
        self.assertIs(connection.sock, active_socket)

    def test_slow_and_truncated_upload_close_with_http_400(self) -> None:
        header = (
            f"POST /v1/dictate HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer {TOKEN}\r\n"
            "Content-Type: audio/wav\r\nContent-Length: 1024\r\nX-Dictation-Budget-MS: 150\r\n\r\n"
        ).encode("ascii")
        for truncated in (False, True):
            with self.subTest(truncated=truncated), socket.create_connection(self.server.server_address, 2) as sock:
                sock.sendall(header + b"part")
                if truncated:
                    sock.shutdown(socket.SHUT_WR)
                with http.client.HTTPResponse(sock) as reply:
                    reply.begin()
                    self.assertEqual(reply.status, 400)
                    self.assertEqual(reply.getheader("Connection"), "close")
                    reason = "incomplete audio upload" if truncated else "audio upload timed out"
                    self.assertEqual(json.load(reply), {"error": reason})
        self.assertFalse(self.engine.calls)

    def test_header_trickle_has_absolute_deadline(self) -> None:
        with patch("dictation_server.HEADER_TIMEOUT", 0.25):
            with socket.create_connection(self.server.server_address, 2) as sock:
                sock.sendall(b"GET /v1/health HTTP/1.1\r\n")
                for _ in range(3):
                    sock.sendall(b"X-Pending: incomplete")
                    time.sleep(0.07)
                self.assertEqual(sock.recv(1024), b"")

    def test_asr_queue_timeout_respects_request_budget(self) -> None:
        with self.server.pipeline.asr_lock:
            start = time.monotonic()
            code, _ = self.request(headers={"X-Dictation-Budget-MS": "150"})
            elapsed = time.monotonic() - start
        self.assertEqual(code, 503)
        self.assertLess(elapsed, 0.7)
        self.assertFalse(self.engine.calls)

    def test_requires_correct_token(self) -> None:
        for auth in (None, "Bearer bad", "Bearer café"):
            with self.subTest(auth=auth):
                self.assertEqual(self.request(auth=auth), (401, {"error": "unauthorized"}))
        self.assertEqual(self.engine.calls, [])

    def test_wav_without_cleanup(self) -> None:
        status, result = self.request("/v1/dictate?cleanup=0&lang=ru-RU")
        self.assertEqual(status, 200)
        self.assertEqual(result["raw_text"], RAW)
        self.assertEqual(result["text"], FILTERED)
        self.assertEqual(result["cleanup"], "none")
        self.assertEqual(result["audio_seconds"], 1)
        self.assertEqual(result["engine"], ENGINE)
        self.assertEqual(set(result["timing"]), {"decode", "asr", "clean", "total"})
        self.assertEqual(self.engine.calls[0][:4], (16000, 1, 2, "ru-RU"))
        self.assertFalse(self.engine.calls[0][4].exists())
        self.assertFalse(self.cleaner.calls)

    @unittest.skipUnless(os.access(AFCONVERT, os.X_OK), "macOS afconvert required")
    def test_stereo_wav_normalized(self) -> None:
        code, response = self.request(audio=wav_bytes(rate=44100, channels=2))
        self.assertEqual(code, 200)
        self.assertAlmostEqual(response["audio_seconds"], 1)
        self.assertEqual(self.engine.calls[0][:3], (16000, 1, 2))

    @unittest.skipUnless(os.access(AFCONVERT, os.X_OK), "macOS afconvert required")
    def test_aac_adts_normalized_and_truncation_rejected(self) -> None:
        source = self.directory / "synthetic.wav"
        source.write_bytes(wav_bytes())
        target = self.directory / "synthetic.aac"
        subprocess.run([AFCONVERT, "-f", "adts", "-d", "aac@16000", str(source), str(target)],
                       check=True, capture_output=True)
        data = target.read_bytes()
        status, result = self.request(audio=data, mime="audio/aac")
        self.assertEqual(status, 200)
        self.assertAlmostEqual(result["audio_seconds"], 1, delta=0.2)
        self.assertEqual(self.engine.calls[0][:3], (16000, 1, 2))
        self.assertEqual(self.request(audio=data[:-1], mime="audio/aac")[0], 400)

    def test_invalid_requests(self) -> None:
        for expected, arguments in (
            (413, {"headers": {"Content-Length": str(MAX_AUDIO_BYTES + 1)}}),
            (415, {"mime": "application/octet-stream"}),
            (400, {"audio": b"not audio"}),
            (400, {"audio": wav_bytes()[:-2]}),
            (400, {"audio": b""}),
            (400, {"path": "/v1/dictate?mode=unknown"}),
        ):
            with self.subTest(expected=expected, arguments=list(arguments)):
                status, payload = self.request(**arguments)
                self.assertEqual(status, expected)
                self.assertEqual(set(payload), {"error"})
        self.assertEqual(self.engine.calls, [])

    def test_empty_wav_and_no_speech(self) -> None:
        code, response = self.request(audio=wav_bytes(seconds=0))
        self.assertEqual((code, response["text"], response["raw_text"], response["cleanup"]), (200, "", "", "skipped"))
        self.assertEqual(self.engine.calls, [])
        self.engine.peak = 0.0  # Even model hallucinations are suppressed on silence.
        code, response = self.request(audio=wav_bytes())
        self.assertEqual((code, response["text"], response["cleanup"]), (200, "", "skipped"))
        self.assertFalse(self.cleaner.calls)

    def test_mode_and_bundle_dictionary(self) -> None:
        dictionary = self.directory / "dictionaries" / "com.example.editor.txt"
        dictionary.parent.mkdir()
        dictionary.write_text("макет = эскиз\n", encoding="utf-8")
        self.cleaner.reply = FILTERED.replace("макет", "эскиз")
        code, response = self.request("/v1/dictate?mode=email&app=com.example.editor")
        self.assertEqual(code, 200)
        self.assertEqual(self.cleaner.calls, [(self.cleaner.reply, "com.example.editor", "email")])
        self.assertEqual(response["cleanup"], "gemini-fake")

    def test_cleanup_error_and_timeout_keep_local_text(self) -> None:
        for failure in (RuntimeError(RAW), TimeoutError(RAW)):
            with self.subTest(failure=type(failure)):
                self.cleaner.failure = failure
                code, response = self.request()
                self.assertEqual((code, response["text"], response["cleanup"]), (200, FILTERED, "failed"))

    def test_lost_last_phrase_rejected(self) -> None:
        self.engine.text = "Сначала отправь подготовленный макет на финальное ревью. Проверь остатки."
        self.cleaner.reply = "Сначала отправь подготовленный макет на финальное ревью."
        self.assertGreater(len(self.cleaner.reply) / len(self.engine.text), 0.55)
        code, response = self.request()
        self.assertEqual((code, response["text"], response["cleanup"]), (200, self.engine.text, "rejected"))

    def test_cleanup_preserves_early_negation_and_number_value(self) -> None:
        self.engine.text = "Не отправляй 125 коробок. Затем внеси итог проверки в общий журнал."
        for reply, expected, status in (
            (self.engine.text.replace("Не отправляй", "Отправляй"), self.engine.text, "rejected"),
            (self.engine.text.replace("125", "12.5"), self.engine.text, "rejected"),
            (self.engine.text.replace("125", "12,5"), self.engine.text, "rejected"),
            (self.engine.text.replace("125", "сто двадцать пять"), None, "gemini-fake"),
        ):
            with self.subTest(reply=reply):
                self.cleaner.reply = reply
                code, response = self.request()
                self.assertEqual((code, response["text"], response["cleanup"]),
                                 (200, expected or reply, status))

    def test_only_fillers_removed(self) -> None:
        self.server.pipeline.transcriber.fillers = False
        code, response = self.request()
        self.assertEqual((code, response["text"], response["raw_text"], response["cleanup"]),
                         (200, FILTERED, RAW, "gemini-fake"))

    def test_log_does_not_expose_transcript_headers_or_exceptions(self) -> None:
        stderr = io.StringIO()
        self.cleaner.failure = RuntimeError(RAW)
        with contextlib.redirect_stderr(stderr), self.assertLogs("dictation_server", "INFO") as captured:
            code, _ = self.request("/v1/dictate?app=private-app-identifier")
            self.assertEqual(code, 200)
            with patch.object(self.engine, "transcribe", side_effect=RequestError(503, "recognition engine unavailable")):
                self.assertEqual(self.request()[0], 503)
            with patch.object(self.engine, "transcribe", side_effect=RuntimeError(RAW)):
                self.assertEqual(self.request(), (500, {"error": "internal server error"}))
        logs = "\n".join(captured.output) + stderr.getvalue()
        for private in (RAW, FILTERED, "private-app-identifier", TOKEN):
            self.assertNotIn(private, logs)
        for code in (200, 503, 500):
            self.assertIn(f"status={code}", logs)

    def test_audio_is_removed_before_cleanup(self) -> None:
        original = self.cleaner._clean_gemini

        def verify(*args):
            audio = self.engine.calls[-1][4]
            self.assertFalse(audio.exists())
            self.assertFalse(any(audio.parent.iterdir()))
            return original(*args)

        with patch.object(self.cleaner, "_clean_gemini", side_effect=verify):
            code, response = self.request()
        self.assertEqual((code, response["cleanup"]), (200, "gemini-fake"))


class DictationConfigTests(unittest.TestCase):
    def test_token_creation_permissions_and_persistence(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "config/server.token"
            token = load_token(path)
            self.assertGreaterEqual(len(token), 40)
            self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
            self.assertEqual(load_token(path), token)
            path.chmod(0o644)
            with self.assertRaises(ValueError):
                load_token(path)

    def test_bind_addresses_are_restricted(self) -> None:
        self.assertEqual(bind_addresses("127.0.0.1"), ["127.0.0.1"])
        self.assertEqual(bind_addresses("100.100.0.1"), ["127.0.0.1", "100.100.0.1"])
        for address in ("0.0.0.0", "192.168.0.1", "8.8.8.8", "::"):
            with self.subTest(address=address), self.assertRaises(ValueError):
                bind_addresses(address)
        with patch("dictation_server.subprocess.check_output", side_effect=FileNotFoundError):
            with self.assertRaisesRegex(ValueError, "Tailscale IPv4 unavailable"):
                bind_addresses(None)

    def test_fallback_uses_requested_language_when_primary_unavailable(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        directory = Path(tmp.name)
        with (patch("dictation_server.ROOT", directory), patch("dictation_server.find_cli", return_value=None),
              patch("dictation_server.find_model", return_value=None)):
            engine = LocalEngine({})
        with self.assertRaises(RequestError) as raised:
            engine.transcribe(Path("test.wav"), "en", time.monotonic() + 2)
        self.assertEqual(raised.exception.status, 503)
        engine.fallback = Mock()
        engine.fallback.transcribe_detailed.return_value = WhisperResponse("test", "cli")
        self.assertEqual(engine.model_id, FALLBACK_ENGINE)
        self.assertEqual(engine.transcribe(Path("test.wav"), "en-US", time.monotonic() + 2).text, "test")
        self.assertEqual(engine.fallback.language, "en")
