"""Bounded native TLS gateway on the configured Tailscale IP."""
import ipaddress
import os
import ssl
import socketserver
import json
import socket
from pathlib import Path
from threading import BoundedSemaphore

SOCKET = "/run/saspam/mobile.sock"
MAX_BODY = 7000
class GatewayServer(socketserver.ThreadingTCPServer):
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


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        try:
            line = self.rfile.readline(MAX_BODY)
            if not line.endswith(b"\n"):
                return
            command = json.loads(line)
            if command["action"] not in ("pending","enroll","approve","deny"):
                return
            with socket.socket(socket.AF_UNIX) as stream:
                stream.settimeout(6)
                stream.connect(SOCKET)
                stream.sendall(line)
                with stream.makefile("rb") as response:
                    raw = response.readline(65536)
            if raw.endswith(b"\n"):
                self.wfile.write(raw)
        except (OSError, ValueError, TypeError, KeyError):
            return


def context(folder):
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_3
    tls.load_cert_chain(folder / "server.pem")
    return tls


class Direct(GatewayServer):
    def __init__(self, address, tls, port=443, interface="tailscale0"):
        self.tls = tls
        self.interface = interface
        self.address_family = socket.AF_INET6 if ":" in address else socket.AF_INET
        super().__init__((address, port), Handler)

    def server_bind(self):
        self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, self.interface.encode() + b"\0")
        if self.address_family == socket.AF_INET6:
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        self.socket.bind(self.server_address)
        self.server_address = self.socket.getsockname()
        self.server_name, self.server_port = self.server_address[:2]

    def finish_request(self, request, client_address):
        # Handshake inside the bounded worker, not on the accept loop.
        request.settimeout(8)
        try:
            with self.tls.wrap_socket(request, server_side=True) as stream:
                super().finish_request(stream, client_address)
        except OSError:
            pass


if __name__ == "__main__":
    ip = ipaddress.IPv4Address(os.environ["SASPAM_IP"])
    if ip not in ipaddress.ip_network("100.64.0.0/10"):
        raise SystemExit("Tailscale IPv4 required")
    Direct(str(ip), context(Path(os.environ["CREDENTIALS_DIRECTORY"]))).serve_forever()
