#!/bin/bash
# Disposable runner only, after ssh_roundtrip has configured its local coordinator.
set -Eeuo pipefail
[[ ${GITHUB_ACTIONS:-} == true && ${TEST_RUNNER_KIND:-} == github-hosted ]]
helper=/usr/local/lib/saspam/update.sh
sudo install -d -m 0755 /usr/local/lib/saspam
sudo test ! -e "$helper"
sudo test ! -L "$helper"
trap 'sudo rm -f "$helper"' EXIT
# Reproduce the two shipped helpers' terminal process groups and argv.
for mode in legacy foreground; do
  flag=""
  if [[ $mode == foreground ]]; then flag="--foreground"; fi
  printf 'timeout %s -k 5 200 /usr/local/bin/saspam test || exit 1\necho verified\n' "$flag" | sudo tee "$helper" >/dev/null
  sudo python3 tests/integration/decision_bot.py approve --user saspam-ci --timeout 20 &
  bot=$!
  printf 'saspam-ci\n' | sudo env SUDO_USER=root timeout --foreground 25 script -qec "bash $helper" /dev/null | tee "$RUNNER_TEMP/$mode.log"
  wait "$bot"
  grep -F 'SASPAM-CLI-TEST → saspam-ci' "$RUNNER_TEMP/$mode.log"
done
# New menu prompts before launching the helper. The chosen target must arrive
# as exactly one argument and the explicit option must work without a terminal.
sudo tee "$helper" >/dev/null <<'SH'
set -eu
[[ $1 == --version && $3 == --test-user && $4 == saspam-ci && $# == 4 ]]
timeout --foreground -k 5 200 /usr/local/bin/saspam test --user "$4"
SH
tag=$(cat VERSION)
for mode in prompt explicit; do
  sudo python3 tests/integration/decision_bot.py approve --user saspam-ci --timeout 20 &
  bot=$!
  if [[ $mode == prompt ]]; then
    printf 'saspam-ci\n' | sudo env SUDO_USER=root timeout --foreground 25 script -qec "/usr/local/bin/saspam update --version $tag" /dev/null
  else
    sudo /usr/local/bin/saspam update --version "$tag" --test-user saspam-ci </dev/null
  fi
  wait "$bot"
done
