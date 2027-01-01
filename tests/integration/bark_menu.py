"""Exercise the installed CLI in a disposable VM. No live Bark push is sent."""
import os
from pathlib import Path
import pty
import select
import subprocess
import time
import termios

assert os.getuid() == 0
cfg = Path("/etc/saspam/config.toml")
assert "CI-SSH-POSTAUTH" in cfg.read_text() and "[bark]" not in cfg.read_text()
assert "pam_saspam.so" not in Path("/etc/pam.d/sshd").read_text()


def services():
    return subprocess.check_output(["systemctl", "show", "-p", "MainPID", "saspamd", "saspam-discord"])


before = services()
pid, fd = pty.fork()
if not pid:
    os.execv("/usr/local/bin/saspam", ["saspam"])


def expect(text, reply):
    end = time.monotonic() + 12
    data = b""
    while text.encode() not in data:
        if time.monotonic() > end:
            raise TimeoutError(text)
        if select.select([fd], [], [], 1)[0]:
            data += os.read(fd, 8192)
    assert b"ci-bark-key-" not in data
    if reply.startswith("ci-bark-key-"):
        assert not termios.tcgetattr(fd)[3] & termios.ECHO
    os.write(fd, (reply + "\r").encode())


def add(name, suffix):
    expect("端末を追加", "3")
    expect("端末名 [", name)
    expect("非表示）: ", "ci-bark-key-" + suffix)


try:
    expect("メインメニュー", "4")
    expect("Bark通知設定・端末管理", "1")
    add("Primary", "1234")
    add("Backup", "5678")
    # Wait for each refreshed frame, ignoring redraws while typing numbers.
    expect("2/8", "1")
    expect("通知  ON", "4")
    expect("接続元IP  ON", "8")
    expect("ロック画面", "yes")
    expect("Enterでメニュー", "")
    saved = cfg.read_text()
    assert 'include_ip = true' in saved and 'include_user = false' in saved
    assert 'include_server = false' in saved and 'ci-bark-key-1234' in saved
    expect("端末を追加", "2")
    expect("通知先端末", "1")
    expect("名前を変更", "3")
    expect("この通知先を削除", "yes")
    expect("1/8", "8")
    expect("ロック画面", "yes")
    expect("Enterでメニュー", "")
    assert 'ci-bark-key-1234' not in cfg.read_text()
    assert 'ci-bark-key-5678' in cfg.read_text()
    expect("端末を追加", "1")
    expect("通知  OFF", "8")
    expect("Enterでメニュー", "")
    expect("端末を追加", "0")
    expect("Enterでメニュー", "")
    expect("メインメニュー", "0")
    assert os.waitpid(pid, 0)[1] == 0
    assert cfg.stat().st_mode & 0o777 == 0o600
    assert before == services()
finally:
    os.close(fd)
