"""GitHub disposable VM only. Never print the invitation or capture it as an artifact."""
import os
from pathlib import Path
import pty
import select
import sys
import time

assert os.getuid() == 0
assert "CI-SSH-POSTAUTH" in Path("/etc/saspam/config.toml").read_text()
assert "pam_saspam.so" not in Path("/etc/pam.d/sshd").read_text()
pid, fd = pty.fork()
if not pid:
    os.execv("/usr/local/bin/saspam", ["saspam"])


def expect(text, keys="", timeout=35):
    end = time.monotonic() + timeout
    data = b""
    while text.encode() not in data:
        if time.monotonic() > end:
            raise TimeoutError(f"Did not reach {text}: {data[-420:]!r}")
        if select.select([fd], [], [], 1)[0]:
            data += os.read(fd, 8192)
    if keys:
        os.write(fd, keys.encode())
    return data


try:
    expect("iPhone連携管理", "10\r")
    if len(sys.argv) == 1:
        expect("初期セットアップ", "2\r")
        expect("Python依存", "yes\r")
        result = expect("Enterでメニュー", timeout=150)
        assert b"Mobile components installed." in result and b"[ERROR]" not in result
    else:
        expect("初期セットアップ", "4\r")
        expect("両方必須", "2\r")
        expect("復旧コンソール", "yes\r")
        expect("テスト対象のSSHユーザー", "deploy\r")
        expect("承認者名", "example\r")
        assert Path("/run/saspam/mobile.sock").is_socket()
        assert Path("/run/saspam/bot.sock").is_socket()
        expect("許可するSSHユーザー（空白区切り） [deploy]", "\r")
        expect("QR（暗い背景）", "1\r")
        qr = expect("Face ID登録が終わったら", "\r")
        assert "█".encode() in qr
        expect("未登録または期限切れ")
        expect("Enterでメニュー")
    os.write(fd, b"\r")
    expect("初期セットアップ", "0\r")
    expect("メインメニュー", "0\r")
    assert os.waitpid(pid, 0)[1] == 0
finally:
    os.close(fd)
