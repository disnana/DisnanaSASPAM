"""Invoked by the menu under the verifier account. No ticket on argv or disk."""
import json
import os
import re
import sys
import time

def tr(ja, en):
    return en if sys.argv[2] == "en" else ja


def select(items):
    if not items:
        raise ValueError(tr("対象がありません", "No matching items"))
    for n, item in enumerate(items, 1):
        print(n, json.dumps(item, ensure_ascii=True))
    index = int(input(tr("番号（0で戻る）", "Number (0 to return) ") + "> "))
    if index == 0:
        raise SystemExit(0)
    if not 1 <= index <= len(items):
        raise ValueError("Invalid selection")
    return items[index - 1]


def pair(registry, user, initial):
    import qrcode
    actor = input(tr("承認者名（英数字）", "Approver ID") + f" [{user}] > ").strip() or user
    users = input(tr("許可するSSHユーザー（空白区切り）", "Allowed SSH users (space separated)") +
                  f" [{user}] > ").split() or [user]
    if initial and user not in users:
        raise ValueError(tr("初回テスト用に次のユーザーを含めてください ", "Include the test account ") + user)
    method = input(tr("1 QR（暗い背景）  2 QR（明るい背景）  3 JSON", "1 QR (dark)  2 QR (light)  3 JSON") + " [1] > ").strip() or "1"
    if method not in ("1", "2", "3"):
        raise ValueError("Unknown format")
    invite = registry.invite(actor, users)
    pair_id = invite["pair_id"]
    active = False
    try:
        print(tr("招待は一度限りです。共有・録画禁止。iPhoneで「サーバー」→「＋」",
                 "Private single-use invitation. On iPhone open Servers → +."))
        data = json.dumps(invite, separators=(",", ":"))
        if method == "3":
            print(data)
        else:
            code = qrcode.QRCode(border=4)
            code.add_data(data)
            code.make()
            cols = os.get_terminal_size().columns if sys.stdout.isatty() else 0
            if cols and cols < code.modules_count + 8:
                input(tr("端末を広げてEnter ", "Widen terminal then press Enter "))
            code.print_ascii(invert=method == "1")
        input(tr("iPhoneでFace ID・YubiKey登録が終わったらEnter ", "Press Enter after registering with Face ID and YubiKey "))
        with registry.connect() as db:
            row = db.execute("SELECT fingerprint FROM pairs WHERE id=? AND state='pending' AND expires>?",
                             (pair_id, int(time.time()))).fetchone()
        if not row or not re.fullmatch("[0-9a-f]{64}", row[0]):
            raise ValueError(tr("未登録または期限切れ。再発行してください。", "Registration incomplete or expired. Reissue invitation."))
        print(tr("登録ID", "Registration ID"), pair_id)
        print(tr("照合コード", "Fingerprint"), row[0])
        if input(tr("iPhoneの登録IDと照合コードが全桁一致したら yes > ",
                    "Type yes only if the full ID and fingerprint match the phone > ")).strip() != "yes":
            raise ValueError("Cancelled")
        registry.activate(pair_id, row[0])
        active = True
        print(tr("登録完了", "Device registered"))
    finally:
        if not active:
            registry.revoke(pair_id)


def main():
    sys.path.insert(0, "/opt/saspam/mobile")
    from verifier import Registry
    os.umask(0o077)
    op, _, host, user = sys.argv[1:]
    registry = Registry("/var/lib/saspam-verifier/pairs.sqlite3", host)
    if op in ("pair", "first"):
        return pair(registry, user, op == "first")
    items = [r for r in registry.pairs() if r["state"] == "active"]
    device = select(items)
    keys = [k for k in registry.list_keys(device["id"]) if k["active"]]
    if op == "keys":
        for k in keys:
            print(json.dumps(k, ensure_ascii=True))
    elif op == "revoke-key":
        key = select(keys)
        if input(tr("この鍵を失効するには revoke > ", "Type revoke to disable key > ")) == "revoke":
            registry.revoke_key(device["id"], key["id"])
    elif op == "revoke":
        print(tr("必要な端末を失効するとログインできなくなります。復旧手段を確認してください。",
                 "Revoking a required device can lock you out. Verify recovery access."))
        if input(tr("端末を失効するには登録IDを入力 > ", "Enter registration ID to revoke > ")).strip() == device["id"]:
            registry.revoke(device["id"])


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, EOFError) as error:
        raise SystemExit(str(error)) from None
