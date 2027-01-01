## SSH承認 0.5 · Face ID と Secure Enclave

**検証用プレリリースです。安定版は v1.0.0 です。既存の更新メニューと --latest はこのベータも対象にします。**

- BarkキーとDiscord Botトークンの貼り付け時に端末へ文字が表示される競合を修正しました。
- iPhone側のYubiKey・WebAuthn・Web画面を廃止しました。PCのSSH認証は変更しません。PCでFIDO2を必須にする場合はSSH側で別途設定してください。
- SideStore用の未署名 DisnanaApproval.ipa（iOS 17以上、Face ID搭載機）を同梱。元のアプリIDとDアイコンを使用します。承認と拒否の両方にFace IDによる端末署名が必要です。
- Tailscale IPv4 TCP 443で、QRで固定したサーバー証明書を使ってTLS 1.3で直接通信します。Serve、公開HTTPS証明書、ブラウザは不要です。
- 複数サーバー、端末失効、2名承認、Discordとのハイブリッド、Barkの要求別リンクに対応。端末のハードウェアをサーバーが証明する機能はありません。

### 更新前の注意

**旧iPhone単独・ハイブリッド利用中の環境はそのまま更新できません。** 復旧コンソールと既存SSH接続を確保し、旧版でDiscord単独に切り替えて承認テストを完了してください。切り替えられない場合は更新を停止し、現行環境を維持してください。旧WebAuthn登録は移行されず再登録が必要です。旧Serve経路が443を使用している場合は管理者が用途を確認して整理してください。既存の経路は自動削除しません。

1. Discord単独の環境で sudo saspam update --version v1.1.0-beta.5 --dry-run を確認後、同じコマンドから --dry-run を外します。
2. sudo saspam iphone → 初期セットアップ・端末登録でサービスを導入し、Tailscaleを設定します。初回にiPhone単独を選ぶと、スマホ側の保護要素はFace IDと端末鍵になります。
3. iPhoneをTailscaleに接続。SSH承認 → サーバー → ＋でQRを読み取り、登録IDと照合コードを全桁照合して承認テストを完了します。招待QRとJSONは共有しないでください。

実機のSideStore再署名後のFace ID・Secure Enclaveと実際のTailnet経由の動作は未確認です。本番環境への適用は推奨しません。
