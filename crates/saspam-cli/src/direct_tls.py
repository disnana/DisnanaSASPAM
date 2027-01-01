"""Run the installed mobile gateway on Tailscale addresses only, under saspam-mobile."""
import ipaddress
import os
from pathlib import Path
import socket
import ssl
import sys
import threading
if __name__ == "__main__":
    sys.path.insert(0, "/opt/saspam/mobile")
import gateway


def context(folder):
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_2
    tls.load_cert_chain(folder / "server.pem")
    return tls


class Direct(gateway.GatewayServer):
    def __init__(self, address, tls, port=443, interface="tailscale0"):
        self.tls = tls
        self.interface = interface
        self.address_family = socket.AF_INET6 if ":" in address else socket.AF_INET
        super().__init__((address, port), gateway.Handler)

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
    tls = context(Path(os.environ["CREDENTIALS_DIRECTORY"]))
    servers = [Direct(str(ipaddress.ip_address(ip)), tls) for ip in sys.argv[1:]]
    for server in servers[1:]:
        threading.Thread(target=server.serve_forever, daemon=True).start()
    servers[0].serve_forever()
