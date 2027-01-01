## iPhone 0.4 と Tailscale 直接HTTPS（試験版）

- 未署名IPAはSideStoreで同じチーム・アプリIDのまま上書きしてください。登録を消す必要はありません。
- 認証ページとJavaScriptをFace IDの前に確認します。一時的な通信エラー時に公開ファイルの取得を1回だけ再試行します。認証中の表示を中央に揃えました。
- 本体更新だけでは経路は変わりません。既存接続と復旧コンソールを確保し、`sudo saspam update --version v1.1.0-beta.4 --dry-run` を確認後、同じコマンドから `--dry-run` を外してください。
- `sudo saspam iphone` → **12 接続診断** でサービスと入口を確認します。**11 直接HTTPS** で Serve を使わず、Linux の tailscale0 の Tailscale IP だけで TCP 443 を受けます。SASPAM専用の既存Serve経路は確認後に停止します。別の443設定やFunnelがあれば中止します。
- 初回は **1 初期セットアップ** で直接HTTPSを選択できます。iPhone承認モードが無効な間はゲートウェイも停止します。招待が切れた場合は **4 招待QR・JSONを発行** を使ってください。
- iPhoneではSideStore用VPNを切り、Tailscaleに接続します。MagicDNS、HTTPS証明書の有効化、TCP 443のアクセス許可が必要です。WebAuthnのためURLは従来の https://ホスト名.ts.net のままです。ホスト名は証明書透明性ログに記録されます。
- 直接HTTPSを解除するには **11** を再度選択し、Serveを復元する場合は **3** を実行してください。旧版へ戻す前にも解除してください。実際のtailnet・実機でのFace IDとYubiKeyは未検証です。

安定版は v1.0.0 です。既存の `--latest` はプレリリースも含みます。
