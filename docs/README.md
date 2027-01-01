# DisnanaSASPAM ドキュメント / Documentation

> **v1.1.0-beta.2** は検証用です。安定版は v1.0.0 です。v1.0.0 の更新メニューと `--latest` もこのベータを選択できます。安定版を維持する場合は `--latest` を使用しないでください。[GitHub Release](https://github.com/disnana/DisnanaSASPAM/releases/tag/v1.1.0-beta.2)

[**日本語**](../README.md) | [**English**](../README.en.md)

**Current release / 現行正式版:** `v1.0.0`. Not independently security audited and not recommended for production SSH servers / 独立監査は未完了で、本番SSHサーバーへの導入は推奨しません。正式版という区分は本番運用の安全性を保証しません。

| 項目 / Topic | 日本語 | English |
|---|---|---|
| 使い方 / Overview | [README.md](../README.md) | [README.en.md](../README.en.md) |
| インストール・設定 / Installation | [日本語](installation.md) | [English](en/installation.md) |
| 構成 / Architecture | [日本語](architecture.md) | [English](en/architecture.md) |
| 復旧 / Recovery | [日本語](recovery.md) | [English](en/recovery.md) |
| セキュリティ / Security | [日本語](security.md) | [English](en/security.md) |
| 更新・復帰 / Updates & rollback | [日本語](updates.md) | [English](en/updates.md) |

物理コンソール・`sudo`・`su`はSASPAMのPAM保護対象外です。ただしサーバーの実際のコンソール復旧手段を確認してからSSH保護を有効化してください

Physical-console, `sudo` and `su` PAM stacks are outside SASPAM's SSH-only gate. Verify real out-of-band recovery before enabling SSH protection.
