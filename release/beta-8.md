## DisnanaSASPAM v1.1.0-beta.8

検証用プレリリースです。既存の更新メニューと `--latest` の対象です。安定版は v1.0.0 です。独立したセキュリティ監査は未完了です。

### Discord の承認カード

- 以前のレイアウトに戻し、太字の状態行、説明文、接続先と接続元の2列表示を復元しました。処理済みのボタンは無効な状態で残ります。
- アプリで操作した人の登録名と Discord の操作ユーザーを表示します。両方の承認が必要な場合は先に承認した人も表示します。
- テストでは「テスト要求元」と表示し、実際の SSH 接続と区別します。

承認条件や登録情報の変更はありません。未署名 IPA は beta.7 と同じ SSH承認 0.6.2（ビルド10）です。アプリの更新は不要です。

### 更新方法

復旧コンソールと既存の SSH 接続を確保してください。テスト対象には登録端末で承認できる SSH ユーザーを指定してください。beta.4以前の旧iPhone連携からは、先に Discord 単独での承認を確認し、更新後に新しい QR で再登録してください。

```sh
sudo saspam update --list
sudo saspam update --version v1.1.0-beta.8 --dry-run
sudo saspam update --version v1.1.0-beta.8
```

### English

Testing prerelease included in the updater and `--latest`. Restores the earlier Discord card layout and disabled buttons, retains decision attribution and distinguishes test requests from SSH logins. The unsigned iOS 0.6.2 app is unchanged. Keep a recovery console and an open SSH session available during the update.
