#!/usr/bin/env bash
# Installs the opt-in companion services. Run install-from-build.sh first.
set -Eeuo pipefail
umask 022
[[ $(id -u) -eq 0 ]] || { echo 'Run with sudo' >&2; exit 1; }
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
[[ -x /usr/local/bin/saspamd ]] || { echo 'Run scripts/install-from-build.sh first.' >&2; exit 1; }

for account in saspam-mobile saspam-verify; do
  getent group "$account" >/dev/null || groupadd --system "$account"
  id "$account" >/dev/null 2>&1 ||
    useradd --system --gid "$account" --no-create-home --shell /usr/sbin/nologin "$account"
done
if systemctl is-active --quiet saspam-mobile-verifier || systemctl is-active --quiet saspam-mobile-gateway; then echo "Switch to Discord first"; exit 1; fi
install -d -m 0755 -o root -g root /opt/saspam/mobile
install -m 0644 "$ROOT"/integrations/mobile/{gateway.py,verifier.py,requirements.txt} /opt/saspam/mobile/
python3 -m venv /opt/saspam/mobile-venv
if /opt/saspam/mobile-venv/bin/python -m pip show fido2 &>/dev/null; then /opt/saspam/mobile-venv/bin/python -m pip uninstall -y fido2; fi
/opt/saspam/mobile-venv/bin/python -m pip install --disable-pip-version-check --no-input   -r /opt/saspam/mobile/requirements.txt
install -m 0644 "$ROOT"/systemd/saspam-mobile-{gateway,verifier}.service /etc/systemd/system/
if [[ -f /etc/systemd/system/saspam-direct-renew.timer ]]; then systemctl disable --now saspam-direct-renew.timer; systemctl stop saspam-direct-renew.service; fi
rm -f /etc/systemd/system/saspam-mobile-gateway.service.d/70-saspam-direct.conf /etc/systemd/system/saspam-direct-renew.{timer,service} /opt/saspam/mobile/{security-key.html,security-key.js,direct_tls.py} /etc/saspam/direct-https/renew_tls.py
systemctl daemon-reload
echo "Mobile components installed."
