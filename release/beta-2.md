## iPhone連携を `sudo saspam` に統合

既存のDiscord利用者は `sudo saspam update --version v1.1.0-beta.2 --dry-run` で確認してから、同じコマンドの `--dry-run` を外して更新してください。既存の承認方式は維持されます。更新後にメニューを開き直してください。

1. iPhoneに **DisnanaApproval.ipa**（未署名 0.2）をSideStoreなどで入れ、Tailscaleに接続します。beta.1のアプリをそのまま利用できます。
2. Ubuntu側で `sudo saspam` → **10. iPhone連携管理** → **1. 初期セットアップ・端末登録** を選びます。追加サービスはCLIに同梱しています。個別ダウンロードは不要です。依存パッケージの取得にはネット接続が必要です。
3. Tailscaleの案内に従い、HTTPSホスト名と転送先を確認します。初回ログインや管理者によるMagicDNS・HTTPSの許可が必要な場合はブラウザを使用します。
4. 復旧用コンソールと既存SSH接続を確保し、承認方法を選びます。6分以内に、iPhoneの「サーバー」→「＋」から招待QRを読み取り、Face ID等とYubiKeyで登録します。登録IDと照合コードの全桁を比較し、一致した場合だけ yes と入力します。続いてテスト要求を承認します。

**シングル** はDiscordのみ、iPhone＋YubiKeyのみ、iPhone側の2人承認に対応します。2人承認は先に異なる承認者名で2台登録してください。

**ハイブリッド** は両方必須、またはどちらか一方です。両方必須では同一要求に両方の承認が必要です。どちらか一方ではDiscordだけで許可でき、先に確定した判断が有効になります。常にYubiKeyを必要とする場合は選ばないでください。

検証用のプレリリースです。安定版はv1.0.0ですが、既存の `--latest` は試験版も選択します。実機のNFC、実際のtailnetとDiscord APIを組み合わせた一連の操作は未確認です。切替中は新規SSHが拒否される場合があります。

[登録・復旧ガイド](https://github.com/disnana/DisnanaSASPAM/blob/v1.1.0-beta.2/docs/iphone-yubikey.md)
