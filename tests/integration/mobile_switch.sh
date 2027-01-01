#!/usr/bin/env bash
# Run only on the ephemeral Ubuntu runner after ssh_roundtrip and install-from-build.
set -Eeuo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${TEST_RUNNER_KIND:-} == github-hosted ]]
if grep -q pam_saspam /etc/pam.d/sshd; then exit 1; fi
sudo grep -qx 'server_name = "CI-SSH-POSTAUTH"' /etc/saspam/config.toml
# Exercise the same embedded installer as the interactive menu.
sudo python3 tests/integration/phone_menu.py
sudo install -d /etc/systemd/system/saspam-discord.service.d
# Keep the Discord unit lifecycle but never connect the CI fixture to Discord.
printf '[Service]\nExecStart=\nExecStart=/bin/sleep 240\n' |
  sudo tee /etc/systemd/system/saspam-discord.service.d/test.conf >/dev/null
sudo ip link add tailscale0 type dummy
sudo ip address add 100.88.44.11/32 dev tailscale0
sudo ip link set tailscale0 up
trap 'sudo ip link del tailscale0' EXIT
sudo install -d -m700 /etc/saspam/native
sudo openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=SASPAM -days 1 -keyout /etc/saspam/native/key -out /etc/saspam/native/cert
sudo bash -c 'umask 077; cat /etc/saspam/native/{cert,key} >/etc/saspam/native/server.pem'
pin=$(sudo openssl x509 -in /etc/saspam/native/cert -outform DER | openssl dgst -sha256 -binary | openssl base64 -A | tr '+/' '-_' | tr -d '=')
printf 'SASPAM_IP=100.88.44.11\nSASPAM_PIN=%s\n' "$pin" | sudo tee /etc/saspam/mobile.env >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable --now saspamd saspam-discord
sleep 2
sudo saspam doctor
before=$(sudo sha256sum /etc/saspam/config.toml /etc/saspam/discord.env /etc/pam.d/sshd)
sudo saspam config show | grep -Fx 'SSH approval: discord'
# No phone is enrolled. The real approval must expire, and the transaction must revert.
sudo saspam config set approval iphone --ack-recovery >"$RUNNER_TEMP/trial.log" 2>&1 &
trial=$!
for i in {1..30}; do
  if sudo test -S /run/saspam/mobile.sock && sudo test -S /run/saspam-verifier/verify.sock &&
     sudo ss -lnt | grep -q '100.88.44.11.*:443'; then break; fi
  sleep 0.25
done
sudo test -S /run/saspam/mobile.sock
sudo test -S /run/saspam-verifier/verify.sock
sudo ss -lnt | grep -q '100.88.44.11.*:443'
sudo saspam config show | grep -Fx 'SSH approval: iphone'
if wait "$trial"; then echo 'Unexpected success with no enrolled phone'; exit 1; fi
cat "$RUNNER_TEMP/trial.log"
grep -F 'test not approved' "$RUNNER_TEMP/trial.log"
echo "$before" | sudo sha256sum -c -
sudo saspam doctor
sudo saspam config show | grep -Fx 'SSH approval: discord'
for unit in saspam-mobile-verifier saspam-mobile-gateway; do
  if systemctl is-active --quiet "$unit" || systemctl is-enabled --quiet "$unit"; then exit 1; fi
done
# Check hybrid sockets, a real one-time QR and cancellation rollback.
sudo python3 tests/integration/phone_menu.py pair
echo "$before" | sudo sha256sum -c -
sudo saspam doctor
sudo python3 tests/integration/bark_menu.py
sudo systemctl disable --now saspam-discord saspamd
