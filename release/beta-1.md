## iPhone＋YubiKeyによるSSH承認を追加

検証用プレリリースです。安定版は v1.0.0 のままです。実機でのSideStore再署名、YubiKeyのNFC認証、通知からの遷移は未確認です。まず検証用サーバーでお試しください。

- `sudo saspam config` の「SSHの承認方法」で Discord / iPhone＋YubiKey / iPhone＋YubiKey（2人承認）を選択できます。既存設定の更新だけで方式は変わりません。Discordとの同時承認は未対応です。
- iOS 17以降向けの未署名版 **DisnanaApproval.ipa 0.2** をSideStore等で各自署名してください。複数サーバー、招待QR・JSON貼り付け、接続元IPとログイン先ユーザーの確認に対応します。
- バックグラウンド通知にはBarkを使用します。iPhone承認時は接続情報を既定でBark本文に含めません。`[bark]` の `include_connection = true` で外部に送信されます。従来の `device_key` と複数の `device_keys` を併用できます。

## Ubuntuへの導入

v1.0.0の自動更新対象から外すため本体の配布名に `beta-` を付けています。**このタグのソース**を取得し、そのディレクトリで下記の該当する手順だけを実行してください。ダウンロードした配布物は `SHA256SUMS` で確認できます。

- 新規環境では `sudo bash scripts/install.sh --version v1.1.0-beta.1` を実行してください。
- v1.0.0から更新する場合は、復旧用コンソールと既存SSH接続を確保し、`sudo saspam doctor` と `sudo saspam test` で確認します。`sudo bash scripts/update.sh --version v1.1.0-beta.1 --dry-run` が成功したら同じコマンドから `--dry-run` を外して実行してください。
- iPhone承認には別途 `mobile-approval-v1.1.0-beta.1.tar.gz` とHTTPS設定が必要です。[登録・設定・切り戻し手順](https://github.com/disnana/DisnanaSASPAM/blob/v1.1.0-beta.1/docs/iphone-yubikey.md) を確認してください。追加サービスは本体と別管理です。
