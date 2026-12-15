"""Serves the talking head and passes /tts and /voices through to Ollie's local Kokoro voice (127.0.0.1:8179).

Code (head.js, index.html, lib/) is served from this folder; your face data (face.png, mesh.json, made by
make_head.py) from ~/Library/Application Support/Ollie/avatar.
Run:  python3 server.py   then open http://127.0.0.1:8790
"""
import http.server, os, urllib.request

KOKORO = "http://127.0.0.1:8179"
PORT = int(os.environ.get("PORT", 8790))
HERE = os.path.dirname(os.path.abspath(__file__))
DATA = os.path.expanduser("~/Library/Application Support/Ollie/avatar")
os.chdir(HERE)


class Handler(http.server.SimpleHTTPRequestHandler):
    def _proxy(self, method, body=None):
        try:
            req = urllib.request.Request(KOKORO + self.path, data=body, method=method,
                                         headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=30) as r:
                data, ctype, code = r.read(), r.headers.get("Content-Type", "application/octet-stream"), r.status
        except Exception as e:
            data, ctype, code = f"voice server not reachable: {e}".encode(), "text/plain", 502
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/voices":
            return self._proxy("GET")
        return super().do_GET()

    def do_POST(self):
        if self.path == "/tts":
            n = int(self.headers.get("Content-Length", 0))
            return self._proxy("POST", self.rfile.read(n))
        self.send_error(404)

    def translate_path(self, path):
        p = super().translate_path(path)
        if not os.path.exists(p):  # face.png / mesh.json live with Ollie's data, not in the repo
            alt = os.path.join(DATA, os.path.relpath(p, HERE))
            if os.path.exists(alt):
                return alt
        return p

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def log_message(self, *a):
        pass


print(f"Talking head on http://127.0.0.1:{PORT}", flush=True)
http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
