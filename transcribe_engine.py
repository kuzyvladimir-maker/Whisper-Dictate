"""Fast local ASR through transcribe.cpp (`transcribe-cli`, GGUF, Metal): GigaAM v3, Parakeet.

Same engine and model files as T3 Code / Handy. On an M4 a 5 s Russian dictation takes
~0.1 s with GigaAM v3 RNN-T versus 1.3-2 s through the whisper.cpp large-v3-turbo server.

Wraps the existing WhisperEngine and keeps it as the fallback: any transcribe-cli error,
or an empty result on audible audio, goes through whisper exactly as before. Selected by
`local_model` in config (empty = whisper only, the old behaviour).
"""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import replace
from pathlib import Path

from whisper_server import WhisperResponse, _wav_duration, _wav_peak

HOME = Path.home()
LOCAL_DIR = HOME / ".local/share/whisper-dictate"

# id -> (GGUF filename, size in bytes). Same catalog as macbook/Sources/SpeechModels.swift.
MODELS = {
    "gigaam-v3-e2e-rnnt": ("gigaam-v3-e2e-rnnt-Q8_0.gguf", 273_724_832),
    "gigaam-v3-e2e-ctc": ("gigaam-v3-e2e-ctc-Q8_0.gguf", 272_151_136),
    "parakeet-ultra": ("parakeet-ultra-Q8_0.gguf", 740_363_168),
    "parakeet-tdt-0.6b-v3": ("parakeet-tdt-0.6b-v3-Q8_0.gguf", 739_508_576),
}


def find_model(model_id: str) -> Path | None:
    entry = MODELS.get(model_id)
    if entry is None:
        return None
    filename, size = entry
    for d in (LOCAL_DIR / "models", HOME / ".t3/userdata/speech/models"):
        p = d / filename
        try:
            if p.stat().st_size == size:
                return p
        except OSError:
            continue
    return None


def find_cli(configured: str = "") -> Path | None:
    for c in (configured, str(LOCAL_DIR / "bin/transcribe-cli")):
        if c and os.access(c, os.X_OK):
            return Path(c)
    return None


class TranscribeCppEngine:
    """Drop-in for WhisperEngine (start/stop/transcribe_detailed/live chunk/warmup)."""

    def __init__(
        self, cli: Path, model: Path, model_id: str, fallback, timeout: float = 60.0,
        *, log=None, fallback_min_seconds: float = 2.0,
    ) -> None:
        self.cli = cli
        self.model = model
        self.model_id = model_id
        self.fallback = fallback
        self.timeout = timeout
        self.fallback_min_seconds = fallback_min_seconds
        self._lock = threading.Lock()
        self._log = log if log is not None else lambda msg: print(msg, file=sys.stderr, flush=True)

    # Whisper stays loaded so a fallback is instant; it is no longer pinged on every recording.
    def start(self) -> None:
        if self.fallback is not None:
            self.fallback.start()

    def stop(self) -> None:
        if self.fallback is not None:
            self.fallback.stop()

    def transcribe(self, audio_path: Path) -> str:
        return self.transcribe_detailed(audio_path).text

    def _run(self, audio_path: Path, *, deadline: float | None = None) -> str:
        threads = str(min(8, max(2, os.cpu_count() or 4)))
        with tempfile.TemporaryDirectory(prefix="transcribe-") as tmp:
            out = Path(tmp) / "out.txt"
            args = [str(self.cli), "-q", "-m", str(self.model), "--timestamps", "none",
                    "--threads", threads, "-o", str(out), str(audio_path)]
            with self._lock:
                timeout = self.timeout if deadline is None else min(self.timeout, deadline - time.monotonic())
                if timeout <= 0:
                    raise subprocess.TimeoutExpired(args, 0)
                proc = subprocess.run(args, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                                      timeout=timeout, check=False)
            if proc.returncode != 0:
                tail = proc.stderr.decode("utf-8", "replace").strip().splitlines()[-1:] or [f"exit {proc.returncode}"]
                raise RuntimeError(tail[0])
            return " ".join(out.read_text(encoding="utf-8").split()) if out.exists() else ""

    def transcribe_detailed(self, audio_path: Path, *, deadline: float | None = None) -> WhisperResponse:
        audio_path = Path(audio_path)
        duration = _wav_duration(audio_path)
        peak = _wav_peak(audio_path)
        try:
            t0 = time.monotonic()
            text = self._run(audio_path) if deadline is None else self._run(audio_path, deadline=deadline)
            elapsed = time.monotonic() - t0
        except Exception as exc:
            if self.fallback is None:
                raise
            self._log(f"transcribe.cpp: {exc}; falling back to whisper")
            return replace(self._retry(audio_path, deadline), retried=True, audio_peak=peak)
        # Audible speech but nothing recognised: let whisper have a go, as the confidence retry did.
        if (self.fallback is not None and not text and duration
                and duration >= self.fallback_min_seconds and (peak or 0) >= 0.02):
            self._log("transcribe.cpp: empty result on audible audio; retrying via whisper")
            return replace(self._retry(audio_path, deadline), retried=True, audio_peak=peak)
        self._log(f"transcribe.cpp {self.model_id}: {duration or 0:.1f}s audio in {elapsed:.2f}s")
        return WhisperResponse(text=text, backend=self.model_id, duration=duration, audio_peak=peak)

    def _retry(self, audio_path: Path, deadline: float | None) -> WhisperResponse:
        if deadline is None:
            return self.fallback.transcribe_detailed(audio_path)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise subprocess.TimeoutExpired("recognition", 0)
        return self.fallback.transcribe_detailed(audio_path, timeout=remaining)

    def transcribe_live_chunk(self, chunk_path: Path) -> str:
        return self.transcribe_detailed(chunk_path).text

    def warmup(self, warmup_wav: Path | None = None) -> bool:
        """Called when recording starts: keeps GigaAM's weights and Metal kernels hot (~0.1 s)."""
        if warmup_wav is None or not Path(warmup_wav).exists():
            return False
        if self._lock.locked():
            return False
        try:
            self._run(Path(warmup_wav))
        except Exception as exc:
            self._log(f"transcribe.cpp: warmup failed ({exc})")
            return False
        return True
