"""Run the embedded method-switch transaction against a private fake service tree."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SWITCH = ROOT / "crates/saspam-cli/src/switch-approval.sh"


class ApprovalSwitch(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for path in ["etc/saspam", "var/lib/saspam", "run/lock", "usr/local/bin", "opt/saspam/mobile-venv/bin"]:
            (self.root / path).mkdir(parents=True)
        self.cfg = self.root / "etc/saspam/config.toml"
        self.cfg.write_text("original\n")
        self.env = self.cfg.with_name("discord.env")
        self.env.write_text("# retained\n")
        self.cfg.with_name("mobile.env").write_text("SASPAM_PIN=test\n")
        self.command("opt/saspam/mobile-venv/bin/python", "exit 0")
        self.command("usr/local/bin/saspamd", 'exit "$CHECK"')
        self.command("usr/local/bin/saspam", '[[ "$*" == "test --user deploy" ]] || exit 99; exit "$TEST"')
        self.command("systemctl", '''
echo "$@" >> "$LOG"
case "$1" in
  is-active|is-enabled) [[ "$3" == saspamd || "$3" == saspam-discord ]] ;;
  *) exit 0 ;;
esac''')
        self.command("systemd-run", 'exit "$TIMER"')
        self.command("sleep", "exit 0")
        self.script = SWITCH.read_text()
        for prefix in ("/etc/saspam", "/var/lib/saspam", "/run/lock", "/usr/local/bin", "/opt/saspam"):
            self.script = self.script.replace(prefix, str(self.root) + prefix)

    def command(self, name, body):
        path = self.root / name
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o700)

    def switch(self, check=0, timer=0, test=0):
        result = subprocess.run(
            ["bash", "-c", self.script, "trial", "iphone", "test", "deploy"],
            env=dict(os.environ, PATH=str(self.root) + ":" + os.environ["PATH"],
                     CHECK=str(check), TIMER=str(timer), TEST=str(test), LOG=str(self.root / "log")),
            input=b"original\n\0candidate\n", capture_output=True, timeout=8)
        self.assertEqual(self.env.read_text(), "# retained\n")
        return result

    def test_commit_after_success(self):
        result = self.switch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.cfg.read_text(), "candidate\n")
        self.assertIn("restart saspam-mobile-verifier saspam-mobile-gateway", (self.root / "log").read_text())

    def test_restore_on_rejected_test(self):
        self.assertNotEqual(self.switch(test=1).returncode, 0)
        self.assertEqual(self.cfg.read_text(), "original\n")
        self.assertIn("restart saspam-discord", (self.root / "log").read_text())

    def test_config_or_timer_failure_leaves_current_method(self):
        for options in ({"check": 1}, {"timer": 1}):
            self.assertNotEqual(self.switch(**options).returncode, 0)
            self.assertEqual(self.cfg.read_text(), "original\n")
