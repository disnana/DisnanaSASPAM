## DisnanaSASPAM v1.1.0-beta.6

検証用プレリリースです。安定版は v1.0.0 のままです。既存の更新メニューと `--latest` でもこのベータが選択されます。独立したセキュリティ監査は未完了です。

- 初回登録・承認方式の切り替え・iPhoneの承認テストで対象のSSHユーザーを選べます。例は `sudo saspam test --user deploy` です。テストのために root を許可する必要はありません。
- Discord にアプリの承認者・拒否者の登録名を表示します。両方必須の設定では先に承認した人も表示します。承認テストと実際のSSH要求を区別し、セッション開始を断定しません。
- Bark に加えて ntfy にもアプリ用の要求別リンクを送信します。リンクの動作は通知クライアントに依存します。通知だけで承認はできません。
- Tailscale Serve の443番が旧SASPAMの専用転送と一致する場合、確認後に解除できます。他の転送やFunnelとの競合時は停止します。
- beta.6 の更新メニューは実行ファイルが入れ替わると再読み込みします。旧メニューからこの版に更新した直後は、一度終了してから開き直してください。
- [SSH承認 0.6.1](https://github.com/disnana/DisnanaSASPAM/releases/tag/ios-v0.6.1) と同一の未署名IPAを同梱しています。beta.5の登録はそのまま利用できます。

### 更新方法

復旧コンソールと既存のSSH接続を確保してください。beta.5 の更新スクリプトはテスト時に対話入力できない場合があります。端末で承認可能な一般ユーザーから sudo で更新してください。beta.4以前で旧iPhone連携を使用中の場合は、先にDiscord単独へ切り替えて承認テストを完了してください。更新後に新しいQRで再登録します。

```sh
sudo saspam update --list
sudo saspam update --version v1.1.0-beta.6 --dry-run
sudo saspam update --version v1.1.0-beta.6
```

### English

Prerelease for testing. Existing updaters include this build in the menu and in `--latest`. Stable remains v1.0.0. Includes Discord decision attribution, ntfy request links, confirmed migration of legacy Serve routes, menu reload for future updates, and the unchanged iOS 0.6.1 IPA. Keep a recovery console and an existing SSH session open. For pre-beta.5 iPhone configurations, test Discord-only mode before upgrading and enroll again afterward.
