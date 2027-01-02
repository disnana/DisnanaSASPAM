# Embedded in saspam. Run only through the root-only config command.
set -Eeuo pipefail
umask 077
mode=$1
cfg=/etc/saspam/config.toml
exec 8>/run/lock/saspam-updater-singleton.lock
flock -n 8 || { echo 'Update or approval change already in progress' >&2; exit 1; }
install -d -m 0700 /var/lib/saspam/approval-changes
tx=$(mktemp -d /var/lib/saspam/approval-changes/change-XXXXXXXX)
unit=saspam-$(basename "$tx")
cp -p "$cfg" "$tx/previous"
IFS= read -r -d '' original
printf '%s' "$original" | cmp -s - "$tx/previous" || exit 1
cat > "$tx/candidate"
/usr/local/bin/saspamd --check-config --config "$tx/candidate"
if [[ $mode == discord ]]; then
  [[ -s /etc/saspam/discord.env ]] || { echo 'Missing discord.env' >&2; exit 1; }
  next=(saspam-discord)
  previous=(saspam-mobile-gateway saspam-mobile-verifier)
else
  grep -q "^SASPAM_PIN=" /etc/saspam/mobile.env || { echo "Set up native iPhone support first" >&2; exit 1; }
  [[ -s /etc/saspam/mobile.env && -x /opt/saspam/mobile-venv/bin/python ]] || {
    echo 'Install the mobile services and configure mobile.env first.' >&2; exit 1;
  }
  next=(saspam-mobile-verifier saspam-mobile-gateway)
  if [[ $mode == both || $mode == either ]]; then
    [[ -s /etc/saspam/discord.env ]] || { echo 'Missing discord.env' >&2; exit 1; }
    next+=(saspam-discord)
    previous=()
  else
    previous=(saspam-discord)
  fi
fi
for service in "${next[@]}"; do systemctl cat "$service" >/dev/null; done
for service in saspamd saspam-discord saspam-mobile-verifier saspam-mobile-gateway; do
  if systemctl is-active --quiet "$service"; then touch "$tx/$service.active"; fi
  if systemctl is-enabled --quiet "$service" 2>/dev/null; then touch "$tx/$service.enabled"; fi
done
cat > "$tx/restore" <<'RESTORE'
#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
exec 9>lock
flock 9
[[ -e pending ]] || exit 0
install -m 0600 previous /etc/saspam/config.toml.restore
mv -f /etc/saspam/config.toml.restore /etc/saspam/config.toml
rm -f /var/lib/saspam/approved-test
result=0
for service in saspamd saspam-discord saspam-mobile-verifier saspam-mobile-gateway; do
  if [[ -e $service.enabled ]]; then systemctl enable "$service" || result=1
  else systemctl disable "$service" 2>/dev/null || :; fi
  if [[ -e $service.active ]]; then systemctl restart "$service" || result=1
  else systemctl stop "$service" 2>/dev/null || :; fi
done
(( result == 0 )) || { echo 'Recovery incomplete. Check services from the console.' >&2; exit 1; }
mv pending restored
RESTORE
chmod 0700 "$tx/restore"
systemd-run --unit="$unit" --on-active=10min --timer-property=AccuracySec=1s /bin/bash "$tx/restore"
touch "$tx/pending"
trap 'exec 9>&-; /bin/bash "$tx/restore"' EXIT
exec 9>"$tx/lock"
flock 9
cmp -s "$cfg" "$tx/previous" || { mv "$tx/pending" "$tx/cancelled"; exit 1; }
echo "Recovery backup: $tx/previous"
rm -f /var/lib/saspam/approved-test
for service in "${previous[@]}"; do
  if [[ -e $tx/$service.active || -e $tx/$service.enabled ]]; then systemctl disable --now "$service"; fi
done
install -m 0600 "$tx/candidate" "$cfg.next"
mv -f "$cfg.next" "$cfg"
systemctl restart saspamd
systemctl enable saspamd
systemctl enable "${next[@]}"
systemctl restart "${next[@]}"
sleep 2
exec 9>&-
if [[ $mode != discord && $2 == wizard ]]; then
  echo '6分以内に登録し、承認テストを行ってください / Complete pairing within 6 minutes.'
  timeout --foreground -k 5 360 /usr/local/bin/saspam pair-in-trial --user "$3" </dev/tty
elif [[ $mode != discord && $2 == enroll ]]; then
  echo '別の管理端末で登録と有効化を完了し、6分以内に test と入力してください。'
  echo 'Finish enrollment and activation in a second console, then enter test within 6 minutes.'
  read -rt 360 answer </dev/tty && [[ $answer == test ]] || exit 1
fi
timeout -k 5 200 /usr/local/bin/saspam test --user "$3"
exec 9>"$tx/lock"
flock 9
[[ -e $tx/pending ]] && cmp -s "$cfg" "$tx/candidate" || exit 1
mv "$tx/pending" "$tx/committed"
trap - EXIT
systemctl stop "$unit.timer" || :
echo "Approval method verified: $mode"
