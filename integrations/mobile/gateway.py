"""Loopback HTTP adapter. TLS and rate limits are supplied by a reverse proxy."""

import json
import socket
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from threading import BoundedSemaphore

SOCKET = "/run/saspam/mobile.sock"
MAX_BODY = 7000
WEB_FILES = {
    "/mobile/v1/security-key": ("security-key.html", "text/html; charset=utf-8"),
    "/mobile/v1/security-key.js": ("security-key.js", "text/javascript; charset=utf-8"),
}


class GatewayServer(ThreadingHTTPServer):
    def __init__(self, address, handler):
        self.slots = BoundedSemaphore(16)
        super().__init__(address, handler)

    def process_request(self, request, address):
        if not self.slots.acquire(blocking=False):
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, address)
        except Exception:
            self.slots.release()
            raise

    def process_request_thread(self, request, address):
        try:
            super().process_request_thread(request, address)
        finally:
            self.slots.release()


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        self.request.settimeout(8)
        super().setup()

    def do_GET(self):
        asset = WEB_FILES.get(self.path)
        if asset is None:
            self.send_error(404)
            return
        filename, mime = asset
        content = Path(__file__).with_name(filename).read_bytes()
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy",
                         "default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; "
                         "frame-ancestors 'none'; base-uri 'none'; form-action 'none'")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        self.wfile.write(content)

    def do_POST(self):
        try:
            length = int(self.headers["Content-Length"])
            if (not 0 < length <= MAX_BODY or self.headers.get("Transfer-Encoding")
                    or len(self.headers.get_all("Content-Length", [])) != 1):
                raise ValueError
            body = json.loads(self.rfile.read(length))
            if self.path == "/mobile/v1/enroll":
                request = {"action": "enroll", "body": body}
            elif self.path == "/mobile/v1/keys/change":
                request = {"action": "change_key", "body": body}
            elif self.path == "/mobile/v1/pending":
                request = {"action": "pending", "pair_id": body["pair_id"], "token": body["token"]}
            elif self.path == "/mobile/v1/approve":
                request = {"action": "approve", "request_id": body["request_id"], "proof": body["proof"]}
            else:
                self.send_error(404)
                return
            frame = json.dumps(request, ensure_ascii=False, separators=(",", ":")).encode() + b"\n"
            if len(frame) >= 8000:
                raise ValueError
        except (TypeError, ValueError, KeyError, OSError):
            self.send_error(400)
            return

        try:
            with socket.socket(socket.AF_UNIX) as stream:
                stream.settimeout(6)
                stream.connect(SOCKET)
                stream.sendall(frame)
                with stream.makefile("rb") as response:
                    raw = response.readline(65536)
            if not raw.endswith(b"\n"):
                raise ValueError
            reply = json.loads(raw)
        except (OSError, ValueError):
            self.send_error(503)
            return
        self.send_response(200 if reply["ok"] else 403)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, format_string, *args):
        # Never log URLs, invitation contents, tokens or approval credentials.
        pass


if __name__ == "__main__":
    GatewayServer(("127.0.0.1", 8786), Handler).serve_forever()
