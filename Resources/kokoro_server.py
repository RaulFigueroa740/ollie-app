"""Ollie's voice: Kokoro-82M (open-source, Apache 2.0) kept warm behind a tiny local HTTP server.

GET  /          -> "ok" once the model is loaded
GET  /voices    -> JSON list of voice ids
POST /tts       -> body {"text": "...", "voice": "af_heart", "speed": 1.0}; returns 24 kHz mono 16-bit WAV

Run with the venv's python: kokoro_server.py <models dir> <port>
"""
import io
import json
import sys
import time
import wave
from http.server import BaseHTTPRequestHandler, HTTPServer

import numpy as np
from kokoro_onnx import Kokoro

models, port = sys.argv[1], int(sys.argv[2])
t0 = time.time()
kokoro = Kokoro(f"{models}/kokoro-v1.0.onnx", f"{models}/voices-v1.0.bin")
kokoro.create("Hi.", voice="af_heart", speed=1.0, lang="en-us")  # first run compiles; do it now
print(f"kokoro: loaded in {time.time() - t0:.1f}s", flush=True)


def wav_bytes(samples, rate):
    pcm = (np.clip(samples, -1.0, 1.0) * 32767).astype("<i2").tobytes()
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(pcm)
    return buf.getvalue()


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, body, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/voices":
            self._send(200, json.dumps(sorted(kokoro.get_voices())).encode(), "application/json")
        else:
            self._send(200, b"ok", "text/plain")

    def do_POST(self):
        if self.path != "/tts":
            self._send(404, b"not found", "text/plain")
            return
        try:
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
            text = str(req.get("text", "")).strip()[:600]
            voice = str(req.get("voice", "af_heart"))
            speed = float(req.get("speed", 1.0))
            lang = "en-gb" if voice.startswith("b") else "en-us"
            t = time.time()
            samples, rate = kokoro.create(text, voice=voice, speed=speed, lang=lang)
            print(f"kokoro: {voice} {len(text)} chars in {(time.time() - t) * 1000:.0f} ms", flush=True)
            self._send(200, wav_bytes(samples, rate), "audio/wav")
        except Exception as e:  # keep serving; Ollie falls back to the system voice
            print(f"kokoro: error {e!r}", flush=True)
            self._send(500, str(e).encode(), "text/plain")

    def log_message(self, *args):
        pass


HTTPServer(("127.0.0.1", port), Handler).serve_forever()
