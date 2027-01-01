import http.client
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
import direct_tls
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
            direct_tls.Direct("127.0.0.1", None, 0, "not-a-device")

    def test_tls_gateway(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            subprocess.run(["openssl","req","-new","-x509","-nodes","-newkey","ec",
                            "-pkeyopt","ec_paramgen_curve:prime256v1","-days","1",
                            "-subj","/CN=localhost","-addext","subjectAltName=IP:127.0.0.1",
                            "-keyout",str(tmp/"key"),"-out",str(tmp/"crt")],check=True)
            (tmp/"server.pem").write_bytes((tmp/"key").read_bytes()+(tmp/"crt").read_bytes())
            with direct_tls.Direct("127.0.0.1", direct_tls.context(tmp), 0, "lo") as server:
                self.assertEqual(server.socket.getsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, 16), b"lo\0")
                worker = threading.Thread(target=server.serve_forever,daemon=True)
                worker.start()
                try:
                    for path, status in [("security-key",200), ("security-key.js",200), ("unknown",404)]:
                        client = http.client.HTTPSConnection("127.0.0.1",server.server_port,timeout=4,
                                    context=ssl.create_default_context(cafile=str(tmp/"crt")))
                        client.request("GET","/mobile/v1/"+path)
                        response = client.getresponse()
                        self.assertEqual(response.status,status)
                        self.assertTrue(response.read())
                        client.close()
                finally:
                    server.shutdown()

    def test_setup_reverts_on_service_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            (base/"gateway.py").touch()
            drop = base/"drop"/"test.conf"
            with patch.multiple(admin, DIRECT=base/"config", APP=base/"direct.py", DROP=drop,
                                RENEW=base/"renew.service", UNITS=base, ENV=base/"env"), \
                    patch.object(admin, "confirm"), patch.object(admin, "run") as run, \
                    patch.object(admin.subprocess, "run") as sub, \
                    patch.object(admin, "reload_gateway", side_effect=ValueError):
                sub.return_value.returncode = 0
                with self.assertRaises(ValueError):
                    admin.direct_setup(HOST, ["100.70.0.1"], True, {"renew":"","tls":""})
                self.assertFalse(drop.exists())
                self.assertFalse(any("off" in c.args for c in run.call_args_list))
                run.assert_called_with("systemctl","restart",admin.GATE)
