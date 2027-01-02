## DisnanaSASPAM v1.1.0-beta.9

検証用プレリリースです。安定版は v1.0.0 です。既存の更新メニューと `--latest` でも選択されます。独立したセキュリティ監査は未完了です。

### Discord の承認カード

- beta.5 の Embed を基に、接続先サーバー、接続元IP / ホスト、要求日時、セッションID、Discord の「操作した人」欄を元の配置に戻しました。
- アプリで承認・拒否した人の登録名と、ハイブリッド承認で先に操作した人を表示します。
- テスト要求と実際の SSH 接続を区別し、承認時に PAM がログインを許可したと断定する文言を修正しました。

### CLI の確認操作

確認には `y` / `n` と `yes` / `no` を使用できます。Enter だけなら「いいえ」です。更新を開始すると承認テストが自動で始まり、失敗すると旧版に戻ります。旧版からの更新開始時には旧版の入力規則が適用されるので、初回は `yes` を使用してください。

認証条件と登録情報は変わりません。同梱 IPA は beta.8 と同じ SSH承認 0.6.2（ビルド10）です。アプリの更新は不要です。

### 更新

復旧コンソールと既存の SSH 接続を確保し、テスト対象には承認できる SSH ユーザーを指定してください。beta.4以前の旧iPhone連携を使用中の場合は、先に Discord 単独での承認を確認し、更新後に新しい QR で再登録してください。

```sh
sudo saspam update --list
sudo saspam update --version v1.1.0-beta.9 --dry-run
sudo saspam update --version v1.1.0-beta.9
```

### English

Testing prerelease included in existing update menus and `--latest`. Restores the beta.5 Discord embed fields and layout, retains app and hybrid decision attribution, and distinguishes approval tests from real SSH requests. The approval policy and bundled iOS 0.6.2 app are unchanged. Keep a recovery console and an SSH session open while updating.
