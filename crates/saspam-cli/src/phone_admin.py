"""Embedded in saspam. Root handles setup only. Registry operations run as saspam-verify."""
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ENV = Path("/etc/saspam/mobile.env")
PYTHON = "/opt/saspam/mobile-venv/bin/python"
english = False


def tr(ja, en):
    return en if english else ja


def confirm(ja, en):
    if input(tr(ja, en) + " [y/N] ").strip().lower() not in ("y", "yes"):
        raise SystemExit(tr("中止しました", "Cancelled"))


def run(*args, capture=False):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE if capture else None,
                          text=True).stdout


def install_tailscale():
    confirm("Tailscaleの公式Ubuntuリポジトリを追加してインストールしますか？",
            "Install Tailscale from its official Ubuntu repository?")
    import platform
    info = platform.freedesktop_os_release()
    codename = info["VERSION_CODENAME"]
    if info["ID"] != "ubuntu" or not re.fullmatch("[a-z]+", codename):
        raise ValueError("Ubuntu required")
    key = Path("/usr/share/keyrings/saspam-tailscale.gpg")
    repo = Path("/etc/apt/sources.list.d/saspam-tailscale.list")
    url = "https://pkgs.tailscale.com/stable/ubuntu"
    if not key.exists():
        with tempfile.TemporaryDirectory() as work:
            run("curl", "-fsS", "--max-time", "30", url + "/" + codename + ".noarmor.gpg",
                "-o", work + "/key")
            run("install", "-m", "0644", work + "/key", key)
    line = f"deb [signed-by={key}] {url} {codename} main\n"
    if not repo.exists():
        with repo.open("x") as f:
            f.write(line)
    elif repo.read_text() != line:
        raise ValueError("Existing apt repository differs")
    repo.chmod(0o644)
    run("apt-get", "update")
    run("apt-get", "install", "-y", "tailscale")



DIRECT = Path("/etc/saspam/native")

def addresses(status):
    import ipaddress
    result = []
    for raw in status["Self"]["TailscaleIPs"]:
        ip = ipaddress.ip_address(raw)
        if ip not in ipaddress.ip_network("100.64.0.0/10") and ip not in ipaddress.ip_network("fd7a:115c:a1e0::/48"):
            raise ValueError("Unexpected Tailscale IP")
        result.append(str(ip))
    if not result or not Path("/sys/class/net/tailscale0").exists():
        raise ValueError("Linux tailscale0 interface required")
    return result


LEGACY_TARGET = "http://127.0.0.1:8786"


def serve_status():
    return json.loads(run("tailscale", "serve", "status", "--json", capture=True)) or {}


def check_serve(routes, host):
    tcp = routes.get("TCP", {})
    web = {k: v for k, v in routes.get("Web", {}).items() if k.endswith(":443")}
    if "443" not in tcp and not web:
        return False
    if (host and tcp.get("443") == {"HTTPS": True}
            and not any(routes.get("AllowFunnel", {}).values())
            and not routes.get("Foreground")
            and any(web == {host + ":443": {"Handlers": {"/": {"Proxy": target}}}}
                    for target in (LEGACY_TARGET, LEGACY_TARGET + "/"))):
        return True
    raise ValueError(tr(
        "Serve が443番を使用中です。旧SASPAM専用と確認できないため変更しません。sudo tailscale serve status で確認してください。",
        "Port 443 is not exclusively the legacy SASPAM route. No changes made. Check sudo tailscale serve status."))


def release_legacy_route(routes):
    confirm("旧SASPAMの転送先と一致します。Serve の HTTPS 443 → http://127.0.0.1:8786 を停止しますか？",
            "Matches legacy SASPAM. Stop Serve HTTPS 443 → http://127.0.0.1:8786?")
    if serve_status() != routes:
        raise ValueError(tr("Serve 設定が変わったため中止しました。", "Serve changed. Aborted."))
    run("tailscale", "serve", "--https=443", "off")
    check_serve(serve_status(), "")


def configure():
    if not shutil.which("tailscale"):
        install_tailscale()
    if subprocess.run(["systemctl", "is-active", "--quiet", "tailscaled"]).returncode:
        confirm("tailscaled を起動し自動起動を有効にしますか？", "Start and enable tailscaled?")
        run("systemctl", "enable", "--now", "tailscaled")
    status = json.loads(run("tailscale", "status", "--json", capture=True))
    if status.get("BackendState") != "Running":
        confirm("Tailscaleに接続しますか？ 表示されるURLで認証してください。",
                "Connect to Tailscale? Sign in via the URL if prompted.")
        run("tailscale", "up")
        status = json.loads(run("tailscale", "status", "--json", capture=True))
    if status.get("BackendState") != "Running":
        raise ValueError("Tailscale is offline")
    ip = next((x for x in addresses(status) if ":" not in x),None)
    if not ip:
        raise ValueError("Tailscale IPv4 required")
    if subprocess.run(["systemctl", "is-active", "--quiet", "saspam-mobile-gateway"]).returncode == 0:
        raise ValueError("Switch to Discord before changing an active gateway")
    routes = serve_status()
    migrate = check_serve(routes, status.get("Self", {}).get("DNSName", "").rstrip("."))
    print("tailscale0",ip,"TCP 443")
    confirm("このIPでiPhoneアプリの接続を受け付けますか？", "Use this address for native approvals?")
    import base64, hashlib, ssl
    DIRECT.mkdir(mode=0o700,parents=True,exist_ok=True)
    pem = DIRECT / "server.pem"
    if not pem.exists():
        with tempfile.TemporaryDirectory(dir=DIRECT) as tmp:
            key, cert = Path(tmp)/"key", Path(tmp)/"cert"
            run("openssl","req","-x509","-newkey","ec","-pkeyopt","ec_paramgen_curve:P-256",
                "-nodes","-days","3650","-subj","/CN=SASPAM","-keyout",key,"-out",cert)
            with pem.open("xb") as stream:
                stream.write(cert.read_bytes()+key.read_bytes())
    ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(pem)
    der = ssl.PEM_cert_to_DER_cert(pem.read_text().split("-----END CERTIFICATE-----")[0]+"-----END CERTIFICATE-----")
    pin = base64.urlsafe_b64encode(hashlib.sha256(der).digest()).decode().rstrip("=")
    next_env = DIRECT / "next.env"
    next_env.write_text(f"SASPAM_IP={ip}\nSASPAM_PIN={pin}\n")
    if ENV.exists() and not (DIRECT/"previous.env").exists():
        shutil.copyfile(ENV,DIRECT/"previous.env")
    if migrate:
        release_legacy_route(routes)
    next_env.replace(ENV)
    print("SHA-256", pin)

def install(files):
    confirm("同梱サービスとPython依存パッケージを導入しますか？", "Install bundled services and Python dependencies?")
    with tempfile.TemporaryDirectory() as work:
        for name, text in files.items():
            path = Path(work, name)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        run("/bin/bash", work + "/scripts/install-mobile-from-build.sh")
    run(PYTHON, "-I", "-c", "import cryptography, qrcode")


def diagnostics():
    print(ENV.read_text() if ENV.exists() else "Not configured")
    run("systemctl","is-active","saspam-mobile-verifier","saspam-mobile-gateway")
    run("ss","-lnt","sport","=" ,":443")


def main():
    global english
    action, lang = sys.argv[1:3]
    english = lang == "en"
    os.umask(0o077)
    os.environ["PATH"] = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
    os.chdir("/")
    with open("/run/lock/saspam-updater-singleton.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if action == "install":
            install(json.loads(sys.argv[3]))
        elif action == "diagnose":
            diagnostics()
        elif action == "tailscale":
            configure()


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, EOFError, subprocess.CalledProcessError) as e:
        raise SystemExit(str(e)) from None
