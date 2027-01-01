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
echo SASPAM_RP_ID=approval.example.org | sudo tee /etc/saspam/mobile.env >/dev/null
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
     curl -fsS http://127.0.0.1:8786/mobile/v1/security-key >/dev/null; then break; fi
  sleep 0.25
done
sudo test -S /run/saspam/mobile.sock
sudo test -S /run/saspam-verifier/verify.sock
curl -fsS http://127.0.0.1:8786/mobile/v1/security-key >/dev/null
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
