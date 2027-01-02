## DisnanaSASPAM v1.1.0-beta.7

検証用プレリリースです。安定版は v1.0.0 です。既存の更新メニューと `--latest` にも表示されます。独立したセキュリティ監査は未完了です。

### 承認テストの対象を選択

- beta.5／beta.6 からの対話更新では、新版の配置後にテスト対象の SSH ユーザーを入力します。root で作業していても、端末に許可した一般ユーザー（例 `ubuntu`）を指定できます。端末の許可リストは変わりません。
- beta.7 導入後の通常更新では、サービスの入れ替え前に選べます。`--test-user ubuntu` による指定にも対応します。承認失敗時は従来通り自動復旧します。
- Discord カードの状態アイコンを復元し、操作した人と接続情報を整理しました。確定後の操作ボタンは非表示です。
- 同梱の SSH承認 0.6.2（ビルド10）は未署名です。設定の自動確認スイッチ、Face ID ボタンの中央揃え、履歴の色とアイコンを改善しました。サーバー更新のためにアプリを入れ替える必要はありません。

### 更新手順

復旧コンソールと既存の SSH 接続を確保してください。beta.4以前で旧iPhone連携を利用中の場合は、更新前に Discord 単独での承認を確認し、更新後に新しい QR で再登録してください。

```sh
sudo saspam update --list
sudo saspam update --version v1.1.0-beta.7 --dry-run
sudo saspam update --version v1.1.0-beta.7
```

旧版で端末入力ができない場合は、最後のコマンドの代わりに以下を使えます。`ubuntu` は実際に承認できるユーザー名に置き換えてください。

```sh
sudo env SASPAM_TEST_USER=ubuntu /usr/local/bin/saspam update --version v1.1.0-beta.7
```

### English

Testing prerelease, included in existing update lists and `--latest`. Keep a recovery console and an open SSH session available. From beta.5 or beta.6, enter the authorized SSH account when the new CLI starts its approval test, or use the environment option above. Once beta.7 is installed, choose before replacement or pass `--test-user USER`. No additional root authorization is needed. Includes revised Discord cards and the unsigned iOS 0.6.2 app.
