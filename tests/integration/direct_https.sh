#!/bin/bash
# Disposable CI VM. Exercise the real service drop-in using loopback and a temporary test certificate.
set -euo pipefail
work=$(mktemp -d /run/saspam-ci.XXXXXXXX)
unit="saspam-direct-test-${RANDOM}.service"
cleanup() {
    systemctl stop "$unit" || :
    rm -f "/run/systemd/system/$unit" "/run/systemd/system/$unit.d/test.conf"
    rmdir "/run/systemd/system/$unit.d" || :
    systemctl daemon-reload
    rm -rf "$work"
}
trap cleanup EXIT
chmod 755 "$work"
cp integrations/mobile/gateway.py integrations/mobile/security-key.{html,js} "$work"
sed -e "s|/opt/saspam/mobile|$work|" -e 's/interface="tailscale0"/interface="lo"/' \
    -e 's/port=443/port=9443/' crates/saspam-cli/src/direct_tls.py > "$work/direct_tls.py"
chmod 644 "$work"/*.py "$work"/security-key.*
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=localhost -addext subjectAltName=IP:127.0.0.1 -days 1 \
    -keyout "$work/key" -out "$work/crt" 2>/dev/null
(umask 077; cat "$work/key" "$work/crt" > "$work/server.pem")
sed 's/=saspam-mobile$/=nobody/;s/Group=nobody/Group=nogroup/;s/^Restart=on-failure/Restart=no/' \
    systemd/saspam-mobile-gateway.service > "/run/systemd/system/$unit"
mkdir "/run/systemd/system/$unit.d"
PYTHONPATH=crates/saspam-cli/src python3 - "$work" > "/run/systemd/system/$unit.d/test.conf" <<'PY'
import phone_admin as admin
import sys
admin.DIRECT = admin.Path(sys.argv[1])
admin.APP = admin.DIRECT / "direct_tls.py"
print(admin.direct_config(["127.0.0.1", "::1"]))
PY
systemctl daemon-reload
systemctl start "$unit"
curl -fsS --retry 4 --retry-connrefused --cacert "$work/crt" --noproxy '*' \
    https://127.0.0.1:9443/mobile/v1/security-key | grep -q 'id="security-key"' || {
    journalctl -u "$unit" --no-pager; exit 1;
}
