import json
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT/"integrations/mobile"), str(ROOT/"crates/saspam-cli/src")]
import gateway
import phone_admin as admin

HOST = "node.example.ts.net"


class DirectTests(unittest.TestCase):
    def test_address_scope(self):
        with patch.object(Path, "exists", return_value=True):
            for ip in ["0.0.0.0", "::", "127.0.0.1", "10.0.0.1", "::1", "100.128.0.0"]:
                with self.assertRaises(ValueError):
                    admin.addresses({"Self": {"TailscaleIPs": [ip]}})
            ips = ["100.70.0.1", "fd7a:115c:a1e0::3"]
            self.assertEqual(admin.addresses({"Self": {"TailscaleIPs": ips}}), ips)
        with self.assertRaises(OSError):
            gateway.Direct("127.0.0.1", None, 0, "not-a-device")

    def test_tls_gateway(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            subprocess.run(["openssl","req","-new","-x509","-nodes","-newkey","ec",
                            "-pkeyopt","ec_paramgen_curve:prime256v1","-days","1",
                            "-subj","/CN=localhost","-addext","subjectAltName=IP:127.0.0.1",
                            "-keyout",str(tmp/"key"),"-out",str(tmp/"crt")],check=True)
            (tmp/"server.pem").write_bytes((tmp/"key").read_bytes()+(tmp/"crt").read_bytes())
            with gateway.Direct("127.0.0.1", gateway.context(tmp), 0, "lo") as server:
                self.assertEqual(server.socket.getsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, 16), b"lo\0")
                worker = threading.Thread(target=server.serve_forever,daemon=True)
                worker.start()
                try:
                    ctx = ssl.create_default_context(cafile=str(tmp/"crt"))
                    with socket.socket(socket.AF_UNIX) as bridge, patch.object(gateway,"SOCKET",str(tmp/"socket")):
                        bridge.bind(str(tmp/"socket"))
                        bridge.listen()
                        bridge.settimeout(4)
                        with socket.create_connection(("127.0.0.1",server.server_port),timeout=4) as raw:
                            with ctx.wrap_socket(raw,server_hostname="localhost") as client:
                                self.assertEqual(client.version(),"TLSv1.3")
                                client.sendall(b'{"action":"pending"}\n')
                                with bridge.accept()[0] as peer:
                                    self.assertEqual(peer.recv(512),b'{"action":"pending"}\n')
                                    peer.sendall(b'{"ok":true}\n')
                                self.assertEqual(client.recv(512),b'{"ok":true}\n')
                        with socket.create_connection(("127.0.0.1",server.server_port),timeout=4) as raw:
                            with ctx.wrap_socket(raw,server_hostname="localhost") as client:
                                client.sendall(b'GET /mobile/v1/security-key HTTP/1.0\r\n\r\n')
                                self.assertFalse(client.recv(512))
                finally:
                    server.shutdown()
