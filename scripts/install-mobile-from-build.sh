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
install -d -m 0755 -o root -g root /opt/saspam/mobile
install -m 0644 "$ROOT"/integrations/mobile/{gateway.py,verifier.py,requirements.txt,security-key.html,security-key.js} /opt/saspam/mobile/
python3 -m venv /opt/saspam/mobile-venv
/opt/saspam/mobile-venv/bin/python -m pip install --disable-pip-version-check --no-input   -r /opt/saspam/mobile/requirements.txt
install -m 0644 "$ROOT"/systemd/saspam-mobile-{gateway,verifier}.service /etc/systemd/system/
systemctl daemon-reload
echo 'Mobile components installed. Configure the RP ID, TLS, and registration using docs/iphone-yubikey.md.'
