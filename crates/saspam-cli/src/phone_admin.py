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
        if any(k != key and k.endswith(":443") for k in web) or not config.get("TCP", {}).get("443", {}).get("HTTPS"):
            raise ValueError("Unexpected 443 listener. No changes made.")
        handlers = web[key].get("Handlers", {})
        if set(handlers) == {"/"} and set(handlers["/"]) == {"Proxy"} and handlers["/"]["Proxy"].rstrip("/") == TARGET:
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


DIRECT = Path("/etc/saspam/direct-https")
UNITS = Path("/etc/systemd/system")
DROP = UNITS / "saspam-mobile-gateway.service.d/70-saspam-direct.conf"
TIMER = "saspam-direct-renew.timer"
RENEW = UNITS / "saspam-direct-renew.service"
APP = Path("/opt/saspam/mobile/direct_tls.py")
GATE = "saspam-mobile-gateway.service"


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


def direct_config(ips):
    return f"""[Unit]
After=tailscaled.service
StartLimitIntervalSec=0
[Service]
LoadCredential=server.pem:{DIRECT}/server.pem
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
RestrictAddressFamilies=
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
ExecStart=
ExecStart=/usr/bin/python3 -I {APP} {' '.join(ips)}
"""


def reload_gateway():
    import time
    run("systemctl", "daemon-reload")
    if subprocess.run(["systemctl", "is-active", "--quiet", GATE]).returncode == 0:
        run("systemctl", "restart", GATE)
        time.sleep(2)
        run("systemctl", "is-active", "--quiet", GATE)


def direct_setup(host, ips, has_route, files):
    if not (APP.parent / "gateway.py").is_file():
        raise ValueError("Install mobile services first")
    if DROP.exists():
        raise ValueError("Direct HTTPS already configured")
    print(host, ips, "TCP 443 · tailscale0")
    confirm("復旧コンソールを確保してください。公開証明書にホスト名が記録されます。現在のSASPAM用Serve設定があれば停止し、直接HTTPSに切り替えますか？",
            "Keep a recovery console. Certificate logs expose the DNS name. Replace the SASPAM Serve route if present with direct HTTPS?")
    DIRECT.mkdir(mode=0o700, exist_ok=True)
    renew = DIRECT / "renew_tls.py"
    renew.write_text(files["renew"])
    run("/usr/bin/python3", "-I", str(renew), host, "initial")
    APP.write_text(files["tls"])
    APP.chmod(0o644)
    DROP.parent.mkdir(mode=0o755, exist_ok=True)
    active = subprocess.run(["systemctl", "is-active", "--quiet", GATE]).returncode == 0
    stopped = False
    try:
        RENEW.write_text(f"[Service]\nType=oneshot\nExecStart=/usr/bin/python3 -I {renew} {host}\n")
        (UNITS / TIMER).write_text("[Timer]\nOnCalendar=daily\nPersistent=true\nRandomizedDelaySec=30min\n[Install]\nWantedBy=timers.target\n")
        DROP.write_text(direct_config(ips))
        run("systemctl", "daemon-reload")
        run("systemctl", "enable", "--now", TIMER)
        if active:
            reload_gateway()
        else:
            import time
            try:
                run("systemctl", "start", GATE)
                time.sleep(2)
                run("systemctl", "is-active", "--quiet", GATE)
            finally:
                run("systemctl", "stop", GATE)
        if has_route:
            # Certificate issuance may take time. Re-check ownership before removing the handler.
            if serve_needed(json.loads(run("tailscale", "serve", "status", "--json", capture=True)) or {}, host):
                raise ValueError("Serve configuration changed")
            run("tailscale", "serve", "--https=443", "off")
            stopped = True
            if not serve_needed(json.loads(run("tailscale", "serve", "status", "--json", capture=True)) or {}, host):
                raise ValueError("Serve route is still active")
        if not ENV.exists():
            ENV.write_text("SASPAM_RP_ID=" + host + "\n")
    except BaseException:
        DROP.unlink(missing_ok=True)
        subprocess.run(["systemctl", "disable", "--now", TIMER])
        if stopped:
            subprocess.run(["tailscale", "serve", "--bg", TARGET])
        run("systemctl", "daemon-reload")
        if active:
            run("systemctl", "restart", GATE)
        raise
    print("HTTPS", host, "443", tr("iPhone承認モード中のみ有効", "Active in mobile approval modes only"))


def configure(direct=None):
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
    if direct is not None:
        return direct_setup(host, addresses(status), not serve_needed(config(), host), direct)
    if DROP.exists():
        raise ValueError("Direct HTTPS enabled. Use menu 11 to disable it first.")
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


def diagnostics():
    host = current()
    if not host:
        raise ValueError("Configure HTTPS first")
    print("https://" + host + "/mobile/v1/security-key")
    for unit in ("saspam-mobile-verifier", GATE):
        print(unit, flush=True)
        subprocess.run(["systemctl", "is-active", unit])
    if DROP.exists():
        print("Direct HTTPS · tailscale0 · TCP 443", flush=True)
        subprocess.run(["ss", "-ltnp", "sport = :443"])
        subprocess.run(["openssl", "x509", "-noout", "-enddate", "-in", str(DIRECT / "server.pem")])
    else:
        for path in ("security-key", "security-key.js"):
            subprocess.run(["curl", "--noproxy", "*", "--max-time", "4", "-sS", "-o", "/dev/null",
                            "-w", path + " HTTP %{http_code}\\n", TARGET + "/mobile/v1/" + path])
        if host.endswith(".ts.net") and shutil.which("tailscale"):
            subprocess.run(["tailscale", "serve", "status"])
    print(tr("iPhoneで上記URLを開き「承認アプリから開いてください」と表示されれば到達しています。",
             "Open the URL on iPhone to verify reachability. No invitation is required."))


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
        elif action == "direct":
            if DROP.exists():
                confirm("直接HTTPSを止め、127.0.0.1:8786に戻しますか？ 必要なら次にメニュー3でServeを設定してください。", "Return to loopback? Then use menu 3 for Serve.")
                DROP.unlink()
                run("systemctl", "disable", "--now", TIMER)
                reload_gateway()
            else:
                configure(json.loads(sys.argv[3]))
        elif action == "tailscale":
            configure()


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, EOFError, subprocess.CalledProcessError) as e:
        raise SystemExit(str(e)) from None
