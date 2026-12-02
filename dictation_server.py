"""Private HTTP dictation service for Whisper-Dictate Lite."""

from __future__ import annotations

import argparse
import hmac
import ipaddress
import json
import logging
import os
import re
import secrets
import signal
import socket
import stat
import subprocess
import tempfile
import threading
import time
import wave
from dataclasses import replace
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs

from cleaner import MODES, TextCleaner
from transcribe_engine import TranscribeCppEngine, find_cli, find_model
from transcriber import Transcriber
from vocabulary import ICLOUD_DIR, Vocabulary
from whisper_server import WhisperCli, WhisperResponse, _wav_peak

ROOT = Path(__file__).resolve().parent
TOKEN_FILE = Path.home() / ".config/whisper-dictate/server.token"
TAILSCALE = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
TAILNET = ipaddress.IPv4Network("100.64.0.0/10")
AFCONVERT = "/usr/bin/afconvert"
LOCALHOST = "127.0.0.1"
ENGINE = "gigaam-v3-e2e-rnnt"
FALLBACK_ENGINE = "large-v3-turbo"
MAX_AUDIO_BYTES = 64 * 1024 * 1024
UPLOAD_TIMEOUT = 30.0
HEADER_TIMEOUT = 5.0
REQUEST_TIMEOUT = 56.0
ASR_QUEUE_TIMEOUT = 3.0
MAX_CONNECTIONS = 12
LOG = logging.getLogger("dictation_server")
FORMATS = {"audio/wav": ".wav", "audio/aac": ".aac"}


class TailnetUnavailable(ValueError):
    pass


class RequestError(Exception):
    def __init__(self, status: int, message: str) -> None:
        super().__init__(message)
        self.status = status


def quiet(_message: str) -> None:
    """Keep backend diagnostics, which can contain user data, out of service logs."""


def load_config() -> dict:
    config = {}
    for path in (ROOT / "config.json", ROOT / "config.local.json"):
        if path.exists():
            config.update(json.loads(path.read_text(encoding="utf-8")))
    return config


def _tailnet_address(value: str) -> str:
    address = ipaddress.IPv4Address(value)
    if address not in TAILNET:
        raise ValueError("server_bind must be localhost or a Tailscale IPv4 address")
    return str(address)


def bind_addresses(configured: str | None) -> list[str]:
    if configured == LOCALHOST:
        return [LOCALHOST]
    if configured:
        return [LOCALHOST, _tailnet_address(configured)]
    try:
        detected = subprocess.check_output(
            [TAILSCALE, "ip", "-4"], stderr=subprocess.DEVNULL, text=True, timeout=3,
        ).strip()
        return [LOCALHOST, _tailnet_address(detected)]
    except (OSError, subprocess.SubprocessError, ValueError):
        raise TailnetUnavailable("Tailscale IPv4 unavailable; retry when the interface is ready") from None


def _validate_token(value: str) -> str:
    if not value or not re.fullmatch(r"[!-~]+", value):
        raise ValueError("invalid server token")
    return value


def load_token(path: Path = TOKEN_FILE) -> str:
    def read() -> str:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, encoding="ascii") as token_file:
            info = os.fstat(token_file.fileno())
            if (not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o600
                    or info.st_uid != os.getuid() or info.st_size > 4096):
                raise ValueError("server token must be an owner-only regular file (mode 600)")
            return _validate_token(token_file.read(4096).strip())

    try:
        return read()
    except FileNotFoundError:
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        # Publish the complete 0600 file atomically in case two processes start together.
        with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, encoding="ascii") as pending:
            pending.write(secrets.token_urlsafe(32) + "\n")
            pending.flush()
            try:
                os.link(pending.name, path)
            except FileExistsError:
                pass
        return read()


def write_warmup_wav(path: Path) -> None:
    with wave.open(str(path), "wb") as wav:
        wav.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
        wav.writeframes(bytes(32000))


def _normalized_wav_duration(path: Path) -> float | None:
    try:
        with wave.open(str(path), "rb") as wav:
            frames = wav.getnframes()
            if frames:
                wav.setpos(frames - 1)
                if len(wav.readframes(1)) != wav.getnchannels() * wav.getsampwidth():
                    raise RequestError(400, "truncated WAV")
            if (wav.getframerate(), wav.getnchannels(), wav.getsampwidth()) == (16000, 1, 2):
                return frames / 16000
    except (wave.Error, EOFError):
        pass  # afconvert handles WAV formats unsupported by Python 3.11.
    return None


def _validate_adts(path: Path) -> None:
    with path.open("rb") as audio:
        size = path.stat().st_size
        while audio.tell() < size:
            header = audio.read(7)
            if len(header) != 7 or header[0] != 0xff or header[1] & 0xf6 != 0xf0:
                raise RequestError(400, "invalid ADTS AAC")
            length = ((header[3] & 3) << 11) | (header[4] << 3) | (header[5] >> 5)
            header_size = 7 if header[1] & 1 else 9
            end = audio.tell() - 7 + length
            if length <= header_size or end > size:
                raise RequestError(400, "truncated ADTS AAC frame")
            audio.seek(end)


def _normalize_converter_header(path: Path) -> None:
    # Core Audio can write the PCM subtype in WAVE_FORMAT_EXTENSIBLE (0xfffe).
    # The converter emits "fmt " first. Its PCM layout has the same first 16
    # bytes as classic WAV, which Python 3.11's wave reader requires.
    with path.open("r+b") as wav:
        header = wav.read(60)
        if (header[12:22] == b"fmt \x28\0\0\0\xfe\xff"
                and header[38:40] == b"\x10\0"
                and header[44:60] == bytes.fromhex("0100000000001000800000aa00389b71")):
            wav.seek(20)
            wav.write(b"\x01\0")


def decode_audio(source: Path, target: Path, mime: str, deadline: float) -> tuple[Path, float]:
    if mime == "audio/wav":
        with source.open("rb") as audio:
            magic = audio.read(12)
        if not (magic.startswith((b"RIFF", b"RF64", b"BW64")) and magic[8:12] == b"WAVE"
                or magic.startswith(b"riff\x2e\x91\xcf\x11")):
            raise RequestError(400, "invalid WAV")
        duration = _normalized_wav_duration(source)
        if duration is not None:
            return source, duration
    else:
        _validate_adts(source)
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise RequestError(503, "processing deadline exceeded")
    try:
        converted = subprocess.run(
            [AFCONVERT, "-f", "WAVE", "-d", "LEI16@16000", "--mix", "-c", "1", "--no-filler",
             str(source), str(target)],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=min(UPLOAD_TIMEOUT, remaining),
        )
    except subprocess.TimeoutExpired as exc:
        raise RequestError(503, "audio decoding timed out") from exc
    if converted.returncode:
        raise RequestError(400, "invalid audio")
    _normalize_converter_header(target)
    duration = _normalized_wav_duration(target)
    if duration is None:
        raise RequestError(400, "invalid decoded audio")
    return target, duration


class LocalEngine:
    def __init__(self, config: dict) -> None:
        cli = find_cli(os.path.expanduser(str(config.get("transcribe_cli") or "")))
        model = find_model(ENGINE)
        whisper = ROOT / "vendor/whisper.cpp"
        binary = whisper / "build/bin/whisper-cli"
        model_path = whisper / "models/ggml-large-v3-turbo.bin"
        self.fallback = None
        self.language = str(config.get("language", "ru"))
        if binary.is_file() and os.access(binary, os.X_OK) and model_path.is_file():
            self.fallback = WhisperCli(
                binary, model_path, timeout=120, language=self.language,
                beam_size=int(config.get("beam_size", 5)), best_of=int(config.get("best_of", 5)),
                suppress_nst=bool(config.get("suppress_nst", True)), vad=False,
            )
        self.primary = (
            TranscribeCppEngine(cli, model, ENGINE, self.fallback, log=quiet, fallback_min_seconds=0)
            if cli and model else None
        )

    @property
    def model_id(self) -> str:
        return FALLBACK_ENGINE if self.primary is None and self.fallback else ENGINE

    def warmup(self) -> bool:
        with tempfile.TemporaryDirectory(prefix="dictation-warmup-") as tmp:
            audio = Path(tmp) / "warmup.wav"
            write_warmup_wav(audio)
            if self.primary is not None and self.primary.warmup(audio):
                return True
            if self.fallback is not None:
                try:
                    self.fallback.transcribe_detailed(audio)
                    return True
                except (OSError, RuntimeError, subprocess.SubprocessError):
                    pass
        return False

    def transcribe(self, audio: Path, lang: str | None, deadline: float) -> WhisperResponse:
        # DictationPipeline holds the ASR lock while selecting the fallback language.
        if self.fallback is not None:
            self.fallback.language = lang.split("-")[0].lower() if lang else self.language
        try:
            if self.primary is not None:
                return self.primary.transcribe_detailed(audio, deadline=deadline)
            if self.fallback is not None:
                remaining = deadline - time.monotonic()
                if remaining > 0:
                    return replace(self.fallback.transcribe_detailed(audio, timeout=remaining), audio_peak=_wav_peak(audio))
        except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
            raise RequestError(503, "recognition engine unavailable") from exc
        raise RequestError(503, "recognition engine unavailable")


class DictationPipeline:
    def __init__(self, engine, cleaner, transcriber: Transcriber) -> None:
        self.engine = engine
        self.cleaner = cleaner
        self.transcriber = transcriber
        self.asr_lock = threading.Lock()

    @classmethod
    def from_config(cls, config: dict) -> DictationPipeline:
        default_dir = ICLOUD_DIR if ICLOUD_DIR.parent.exists() else ROOT
        dict_dir = Path(config.get("dictionary_dir") or default_dir).expanduser()
        vocabulary = Vocabulary(
            dict_dir / "dictionary.txt", context_dir=dict_dir / "dictionaries",
            cache_path=ROOT / "dictionary.cache.txt", context_cache_dir=ROOT / "dictionaries.cache",
        )
        return cls(
            LocalEngine(config), TextCleaner(config, vocabulary, log=quiet),
            Transcriber(None, smart_cleanup=bool(config.get("smart_cleanup", True)),
                        vocabulary=vocabulary, fillers=bool(config.get("strip_fillers", True))),
        )

    def dictate(
        self, source: Path, mime: str, mode: str, cleanup: bool, app: str | None, lang: str | None,
        timing: dict, deadline: float,
    ) -> dict:
        started = time.monotonic()
        try:
            audio, seconds = decode_audio(source, source.parent / "decoded.wav", mime, deadline)
        finally:
            timing["decode"] = time.monotonic() - started
        try:
            started = time.monotonic()
            try:
                response = WhisperResponse("", self.engine.model_id)  # Valid WAV with zero frames.
                if seconds:
                    remaining = min(ASR_QUEUE_TIMEOUT, deadline - time.monotonic())
                    if remaining <= 0 or not self.asr_lock.acquire(timeout=remaining):
                        raise RequestError(503, "recognition engine busy or deadline exceeded")
                    try:
                        response = self.engine.transcribe(audio, lang, deadline)
                    finally:
                        self.asr_lock.release()
            finally:
                timing["asr"] = time.monotonic() - started
        finally:
            # Remove both copies before local postprocessing or any network request.
            audio.unlink()
            if audio != source:
                source.unlink()

        raw = response.text
        text = self.transcriber.finalize_raw(raw, response, context=app).text
        status = "skipped" if cleanup else "none"
        if cleanup and text:
            started = time.monotonic()
            try:
                result = self.cleaner.clean_detailed(text, "gemini", app, mode=mode,
                                                     deadline=deadline, parallel=True)
                text = result.text
                status = result.model if result.status == "accepted" else result.status
            except Exception:
                status = "failed"
            finally:
                timing["clean"] = time.monotonic() - started
        backend = FALLBACK_ENGINE if response.backend.startswith("cli") else response.backend
        return dict(text=text, raw_text=raw, engine=backend, cleanup=status, audio_seconds=seconds)


class DictationHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle_one_request(self) -> None:
        # A socket inactivity timeout alone lets a client trickle headers indefinitely.
        guard = threading.Lock()
        active = True
        expired = False

        def expire():
            nonlocal expired
            with guard:
                if active:
                    expired = True
                    try:
                        self.connection.shutdown(socket.SHUT_RD)
                    except OSError:
                        pass

        def stop() -> bool:
            nonlocal active
            with guard:
                active = False
                timer.cancel()
                return expired

        self.connection.settimeout(HEADER_TIMEOUT)
        timer = threading.Timer(HEADER_TIMEOUT, expire)
        timer.daemon = True
        self._stop_header_timer = stop
        timer.start()
        try:
            super().handle_one_request()
        finally:
            stop()

    def parse_request(self) -> bool:
        parsed = super().parse_request()
        if self._stop_header_timer():
            self.close_connection = True
            return False
        self.connection.settimeout(HEADER_TIMEOUT)  # also bounds stalled response writes
        return parsed

    def handle_expect_100(self) -> bool:
        try:
            self._parameters()
            self._request_budget()
        except RequestError as exc:
            self._reply(exc.status, {"error": str(exc)})
            return False
        return super().handle_expect_100()

    def log_message(self, *_args) -> None:
        pass  # Never echo request lines, URLs, or parse errors.

    def send_error(self, code, message=None, explain=None) -> None:
        self._reply(code, {"error": "invalid HTTP request"})

    def _reply(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if status >= 400 or self.close_connection:
            self.close_connection = True
            self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self) -> None:
        if self.headers.get_all("Transfer-Encoding") or self.headers.get_all("Content-Length") not in (None, ["0"]):
            self._reply(400, {"error": "unexpected request body"})
            return
        if self.path.partition("?")[0] == "/v1/health":
            self._reply(200, {"ok": True, "engine": self.server.pipeline.engine.model_id, "version": 1})
        else:
            self._reply(404, {"error": "not found"})

    def _parameters(self) -> tuple[str, int, str, bool, str | None, str | None]:
        path, _, query = self.path.partition("?")
        if path != "/v1/dictate":
            raise RequestError(404, "not found")
        auth = self.headers.get_all("Authorization") or []
        if len(auth) != 1 or not hmac.compare_digest(auth[0].encode("latin-1"), self.server.bearer):
            raise RequestError(401, "unauthorized")
        mime = self.headers.get_content_type()
        if mime not in FORMATS:
            raise RequestError(415, "expected audio/wav or audio/aac")
        lengths = self.headers.get_all("Content-Length") or []
        if self.headers.get_all("Transfer-Encoding") or len(lengths) != 1 or not re.fullmatch(r"[0-9]+", lengths[0]):
            raise RequestError(400, "invalid Content-Length")
        digits = lengths[0].lstrip("0")
        if len(digits) > len(str(MAX_AUDIO_BYTES)) or int(digits or "0") > MAX_AUDIO_BYTES:
            raise RequestError(413, "audio exceeds 64 MiB")
        length = int(digits or "0")
        if not length:
            raise RequestError(400, "missing audio")
        params = parse_qs(query, keep_blank_values=True)
        mode = params.get("mode", ["normal"])[0]
        cleanup = params.get("cleanup", ["1"])[0]
        app = params.get("app", [""])[0]
        lang = params.get("lang", [""])[0]
        if (mode not in MODES or cleanup not in ("0", "1")
                or (lang and not re.fullmatch(r"[A-Za-z]{2,8}(?:-[A-Za-z0-9]{1,8})*", lang))):
            raise RequestError(400, "invalid dictation parameters")
        return mime, length, mode, cleanup == "1", app or None, lang or None

    def _request_budget(self) -> float:
        budgets = self.headers.get_all("X-Dictation-Budget-MS")
        if budgets is None:
            return REQUEST_TIMEOUT
        if len(budgets) != 1 or re.fullmatch(r"[1-9][0-9]{0,4}", budgets[0]) is None:
            raise RequestError(400, "invalid dictation budget")
        return min(REQUEST_TIMEOUT, int(budgets[0]) / 1000)

    def _receive_audio(self, path: Path, length: int, deadline: float) -> None:
        deadline = min(deadline, time.monotonic() + UPLOAD_TIMEOUT)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as audio:
            remaining = length
            while remaining:
                seconds_left = deadline - time.monotonic()
                if seconds_left <= 0:
                    raise RequestError(400, "audio upload timed out")
                self.connection.settimeout(seconds_left)
                try:
                    chunk = self.rfile.read1(min(remaining, 65536))
                except (socket.timeout, TimeoutError) as exc:
                    raise RequestError(400, "audio upload timed out") from exc
                if not chunk:
                    raise RequestError(400, "incomplete audio upload")
                audio.write(chunk)
                remaining -= len(chunk)
        self.connection.settimeout(HEADER_TIMEOUT)

    def do_POST(self) -> None:
        started = time.monotonic()
        size = 0
        duration = 0.0
        engine = self.server.pipeline.engine.model_id
        timing = dict(decode=0.0, asr=0.0, clean=0.0)
        try:
            mime, size, mode, cleanup, app, lang = self._parameters()
            deadline = started + self._request_budget()
            with tempfile.TemporaryDirectory(prefix="dictation-") as tmp:
                source = Path(tmp) / ("upload" + FORMATS[mime])
                self._receive_audio(source, size, deadline)
                result = self.server.pipeline.dictate(source, mime, mode, cleanup, app, lang, timing, deadline)
            duration, engine = result["audio_seconds"], result["engine"]
            status = 200
        except RequestError as exc:
            status, result = exc.status, {"error": str(exc)}
        except Exception:
            status, result = 500, {"error": "internal server error"}
        timing["total"] = time.monotonic() - started
        if status == 200:
            result["timing"] = {name: round(value, 6) for name, value in timing.items()}
        LOG.info("status=%d bytes=%d seconds=%.3f engine=%s decode=%.3f asr=%.3f clean=%.3f total=%.3f",
                 status, size, duration, engine, timing["decode"], timing["asr"], timing["clean"], timing["total"])
        self._reply(status, result)


class DictationHTTPServer(ThreadingHTTPServer):
    daemon_threads = False

    def __init__(self, address: tuple[str, int], token: str, pipeline: DictationPipeline,
                 slots: threading.BoundedSemaphore | None = None) -> None:
        self.bearer = ("Bearer " + _validate_token(token)).encode("ascii")
        self.pipeline = pipeline
        self.slots = slots if slots is not None else threading.BoundedSemaphore(MAX_CONNECTIONS)
        super().__init__(address, DictationHandler)

    def process_request(self, request, client_address) -> None:
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self.slots.release()
            raise

    def process_request_thread(self, request, client_address) -> None:
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.slots.release()

    def handle_error(self, request, client_address) -> None:
        pass  # Suppress tracebacks with paths, headers, or backend diagnostics.


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--check", action="store_true", help="validate token, bind addresses, and load the ASR model")
    group.add_argument("--print-url", action="store_true", help="print the client base URL")
    parser.add_argument("--port", type=int, help="override server_port")
    parser.add_argument("--bind", help="override server_bind with localhost or a Tailscale IPv4 address")
    args = parser.parse_args()
    os.umask(0o077)  # Uploads, converter/ASR outputs, and generated files are owner-only.
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")

    listeners = []
    try:
        config = load_config()
        addresses = bind_addresses(args.bind or config.get("server_bind"))
        port = args.port if args.port is not None else int(config.get("server_port", 8765))
        if not 1 <= port <= 65535:
            raise ValueError("invalid server port")
        if args.print_url:
            address = addresses[-1]
            with socket.socket() as probe:
                probe.bind((address, 0))
            print(f"http://{address}:{port}")
            return 0
        token_override = os.environ.get("WHISPER_DICTATE_SERVER_TOKEN")
        token = load_token() if token_override is None else _validate_token(token_override)
        pipeline = DictationPipeline.from_config(config)
        slots = threading.BoundedSemaphore(MAX_CONNECTIONS)
        for address in addresses:
            listeners.append(DictationHTTPServer((address, port), token, pipeline, slots))
        stopping = threading.Event()
        for signum in (signal.SIGTERM, signal.SIGINT):
            signal.signal(signum, lambda *_: stopping.set())
        ready = pipeline.engine.warmup()
        if args.check:
            bound = ", ".join(f"{host}:{port}" for host, port in (server.server_address for server in listeners))
            print(f"Token ready. Bind: {bound}. Engine: {pipeline.engine.model_id}, {'ready' if ready else 'unavailable'}.")
            return 0 if ready else 1
        if stopping.is_set():
            return 0
        threads = [threading.Thread(target=server.serve_forever) for server in listeners]
        for thread in threads:
            thread.start()
        try:
            stopping.wait()
        finally:
            for server in listeners:
                server.shutdown()
            for thread in threads:
                thread.join()
        return 0
    except TailnetUnavailable as exc:
        LOG.error("%s", exc)
        return 1
    except (OSError, ValueError, TypeError):
        LOG.error("server startup failed (configuration, token, or listener)")
        return 1
    finally:
        for server in listeners:
            server.server_close()


if __name__ == "__main__":
    raise SystemExit(main())
