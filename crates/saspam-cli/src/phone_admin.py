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
TARGET = "http://127.0.0.1:8786"
PYTHON = "/opt/saspam/mobile-venv/bin/python"
english = False


def tr(ja, en):
    return en if english else ja


def confirm(ja, en):
    if input(tr(ja, en) + " [yes/no] ").strip().lower() != "yes":
        raise SystemExit(tr("中止しました", "Cancelled"))


def run(*args, capture=False):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE if capture else None,
                          text=True).stdout


def hostname(value):
    name = value.rstrip(".").lower()
    if len(name) > 253 or "." not in name or name.split(".")[-1].isdigit() or not all(
            re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", part)
            for part in name.split(".")):
        raise ValueError("Invalid DNS hostname")
    return name


def current():
    if not ENV.exists():
        return None
    rows = [s.strip() for s in ENV.read_text().splitlines() if s.strip().startswith("SASPAM_RP_ID=")]
    if len(rows) != 1:
        raise ValueError("Check SASPAM_RP_ID in mobile.env")
    return hostname(rows[0].split("=", 1)[1])


def serve_needed(config, host):
    # Never replace an existing 443 handler or expose enrollment via Funnel.
    key = host + ":443"
    if any(config.get("AllowFunnel", {}).values()):
        raise ValueError("Funnel is enabled. Check tailscale serve status.")
    web = config.get("Web", {})
    if key in web:
        handlers = web[key].get("Handlers", {})
        if set(handlers) == {"/"} and handlers["/"].get("Proxy", "").rstrip("/") == TARGET:
            return False
        raise ValueError("Existing HTTPS route on 443. No changes made.")
    if "443" in config.get("TCP", {}) or any(k.endswith(":443") for k in web):
        raise ValueError("Existing listener on 443. No changes made.")
    return True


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


def configure():
    old = current()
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
    host = hostname(status["Self"]["DNSName"])
    if status.get("BackendState") != "Running" or not host.endswith(".ts.net"):
        raise ValueError("Check Tailscale, MagicDNS and HTTPS")
    if old and old != host:
        raise ValueError(f"Existing RP ID {old} differs from {host}. Preserving existing registrations.")
    def config():
        return json.loads(run("tailscale", "serve", "status", "--json", capture=True)) or {}
    print(f"https://{host} → {TARGET}")
    if serve_needed(config(), host):
        confirm("このサーバーの承認画面をtailnet内に公開しますか？", "Serve this approval site inside the tailnet?")
        run("tailscale", "serve", "--bg", TARGET)
        if serve_needed(config(), host):
            raise ValueError("Verify Tailscale Serve and HTTPS settings")
    if old is None:
        with ENV.open("x") as stream:
            stream.write("SASPAM_RP_ID=" + host + "\n")
    print("OK", host)


def install(files):
    confirm("同梱サービスとPython依存パッケージを導入しますか？", "Install bundled services and Python dependencies?")
    with tempfile.TemporaryDirectory() as work:
        for name, text in files.items():
            path = Path(work, name)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        run("/bin/bash", work + "/scripts/install-mobile-from-build.sh")
    run(PYTHON, "-I", "-c", "import fido2, qrcode")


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
        elif action == "tailscale":
            configure()


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, EOFError, subprocess.CalledProcessError) as e:
        raise SystemExit(str(e)) from None
