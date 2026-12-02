#!/usr/bin/env python3
"""Loopback-only HTTP fixture for Whisper Dictate Lite. Use generated audio and a test token."""
import argparse
import hmac
import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit


def handler_for(args, token):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_):
            # Test output contains timings/status only, never authorization headers or audio.
            pass

        def respond(self, status, body):
            payload = json.dumps(body).encode("utf-8")
            try:
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
            except (BrokenPipeError, ConnectionResetError):
                self.close_connection = True

        def do_GET(self):
            if self.path != "/v1/health":
                self.respond(404, {"error": "unknown route"})
                return
            print(f"health HTTP {args.health_status}", flush=True)
            time.sleep(args.health_delay)
            if args.health_status == 200:
                self.respond(200, {"ok": True, "engine": "fake-v1", "version": 1})
            else:
                self.respond(args.health_status, {"error": "health failure"})

        def do_POST(self):
            url = urlsplit(self.path)
            if url.path != "/v1/dictate":
                self.respond(404, {"error": "unknown route"})
                return
            try:
                size = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                size = -1
            if size < 0 or size > 32 * 1024 * 1024:
                self.close_connection = True
                self.respond(413, {"error": "invalid content length"})
                return
            audio = self.rfile.read(size)
            if not hmac.compare_digest(self.headers.get("Authorization", "").encode("utf-8"), b"Bearer " + token):
                print("dictate HTTP 401", flush=True)
                self.respond(401, {"error": "unauthorized"})
                return
            mime = self.headers.get_content_type()
            query = parse_qs(url.query, keep_blank_values=True)
            cleanup = query.get("cleanup")
            if mime not in ("audio/wav", "audio/aac"):
                self.respond(415, {"error": "unsupported mime"})
                return
            if (not audio or query.get("mode") not in (["normal"], ["email"], ["code"])
                    or cleanup not in (["0"], ["1"]) or len(query.get("app", [])) != 1):
                self.respond(400, {"error": "missing audio or invalid query"})
                return
            print(f"dictate HTTP {args.status}, {mime}, {len(audio)} bytes, cleanup={cleanup[0]}, "
                  f"delay={args.delay:g}s", flush=True)
            time.sleep(args.delay)
            if args.status != 200:
                self.respond(args.status, {"error": "requested fixture failure"})
                return
            self.respond(200, {
                "text": "" if args.empty else "Синтетический ответ.",
                "raw_text": "" if args.empty else "синтетический ответ",
                "engine": "fake-v1",
                "cleanup": "fake-clean" if cleanup == ["1"] else "none",
                "audio_seconds": 2.0,
                "timing": {"decode": 0.01, "asr": 0.02, "clean": 0.03, "total": 0.06},
            })

    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--token-file", type=Path, required=True)
    parser.add_argument("--status", type=int, choices=(200, 400, 401, 413, 415, 500, 503), default=200)
    parser.add_argument("--delay", type=float, default=0)
    parser.add_argument("--health-status", type=int, choices=(200, 503), default=200)
    parser.add_argument("--health-delay", type=float, default=0)
    parser.add_argument("--empty", action="store_true")
    args = parser.parse_args()
    token = next(iter(args.token_file.read_bytes().splitlines()), b"").strip()
    if not token:
        parser.error("empty token file")
    with ThreadingHTTPServer(("127.0.0.1", args.port), handler_for(args, token)) as server:
        print(f"http://127.0.0.1:{server.server_port}", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
