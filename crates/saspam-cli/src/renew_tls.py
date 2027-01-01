"""Root-only maintenance. Replace a complete PEM atomically after validation."""
from pathlib import Path
import os
import ssl
import subprocess
import sys
import tempfile


def issue(host, directory):
    os.umask(0o077)
    pem = directory / "server.pem"
    with tempfile.TemporaryDirectory(dir=directory) as work:
        cert, key = Path(work, "cert"), Path(work, "key")
        subprocess.run(["tailscale", "cert", "--cert-file", str(cert), "--key-file", str(key), host],
                       check=True, timeout=90)
        staged = Path(work, "server.pem")
        staged.write_bytes(key.read_bytes() + b"\n" + cert.read_bytes())
        ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(staged)
        subprocess.run(["openssl", "x509", "-checkend", "86400", "-noout", "-in", str(cert)], check=True)
        subprocess.run(["openssl", "verify", "-verify_hostname", host, "-untrusted", str(cert), str(cert)], check=True)
        if pem.exists() and pem.read_bytes() == staged.read_bytes():
            return False
        staged.replace(pem)
        return True


if __name__ == "__main__" and issue(sys.argv[1], Path(__file__).parent) and len(sys.argv) == 2:
    subprocess.run(["systemctl", "try-restart", "saspam-mobile-gateway.service"], check=True)
