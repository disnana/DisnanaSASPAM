# iPhone＋YubiKeyでSSH承認する試作

Ubuntu上のOpenSSHと、iOS 17以降の実機iPhoneが対象です。Face IDまたはTouch ID、端末のパスコード、FIDO2 PINに対応したYubiKeyを用意します。検証中はUbuntuの管理コンソールと既存のSSH接続を維持してください。

## 既存のDiscord環境から更新する場合

既存のPAM設定とDiscord承認を維持して、先に本体だけを更新します。この機能を含む正式なタグが公開されてから使用してください。開発ビルドの上書きインストールは更新手順には含みません。

1. 管理コンソールと現在のSSH接続を確保します。`sudo saspam doctor`、`sudo saspam test` で現在の承認経路を確認します。
2. v1.0.0 からは `sudo saspam update --list` で試験版を確認し、`sudo saspam update --version v1.1.0-beta.4 --dry-run` の成功後、同じコマンドから `--dry-run` を外して実行します。安定版を維持する場合は試験版も選択する `--latest` を使用しないでください。更新時は既存のDiscordでテストします。更新だけでは承認方法は変わりません。
3. iPhoneに未署名IPAをSideStoreで入れ、Tailscaleに接続します。beta.1から使っているアプリと登録はそのまま使えます。
4. `sudo saspam` → **10. iPhone連携管理** → **1. 初期セットアップ・端末登録** を開きます。直接開く場合は `sudo saspam iphone` です。ここから同梱した連携サービスと依存パッケージのインストール、Tailscale IPの直接HTTPSまたはServeの設定、承認方法選択まで進めます。Tailscale未導入時は確認後に公式Ubuntuパッケージを導入します。ブラウザでログインや管理者の許可を求められたら案内に従います。既存の443番やFunnelと競合する場合や登録先が変わる場合は設定を上書きしません。
5. 既存のSSH接続と別の復旧コンソールを保ったまま変更を開始します。新規SSHが一時的に拒否される場合があります。承認者名と対象のSSHユーザーを指定します。同一人物の予備端末には同じ承認者名を使ってください。端末の背景に合わせたQRまたはJSONを選びます。画面共有・ログ保存は避けてください。
6. 同じ画面で6分以内に登録を完了します。iPhoneの「サーバー」→「＋」→「招待QRコードを読み取る」からホストを確認し、Face ID等とYubiKeyで登録します。登録が完了してからUbuntu側でEnterを押し、iPhoneの登録IDと照合コードが全桁一致した場合だけ `yes` を入力します。続く `SASPAM-CLI-TEST` を選んだ方式で承認します。成功時に方式が保存されます。失敗時は以前の承認設定とサービス状態の復元を試みます。インストール済みファイル、Tailscale設定、有効化済み端末は残ります。再起動をまたぐ自動復旧は保証されません。
7. 追加端末は「招待QR・JSONを発行」、端末や鍵の確認・失効は同じメニュー内から行います。YubiKeyの追加・交換はiPhoneで行います。元のPAM保護は変更しません。

### SSHの承認方法

「iPhone連携管理」→「SSHの承認方法」、または「部分設定・言語切替」から選びます。

| 設定 | 許可条件 |
| --- | --- |
| Discord | 指定ロールのDiscord承認 |
| iPhone | 登録iPhoneとFIDO2キー |
| iPhone 2人承認 | 登録済みの異なる承認者名から2件の承認 |
| ハイブリッド 両方必須 | 同じ要求にDiscordとiPhoneの承認。片方の再承認では完了しません |
| ハイブリッド どちらか | DiscordかiPhoneの承認で完了。先に確定した判断が有効です。Discordだけでもログインできるため、FIDO必須の環境では使用しないでください |

ハイブリッドは設定済みのDiscord Botが必要です。承認経路を2つ使っても、別人であることは保証しません。切替テスト中は両サービスを起動します。従来版へ戻す前にはDiscord単独へ切り替えてテストしてください。

### 手動設定を利用する場合のみ

以下は以前からの手動手順です。メニューで登録した場合は実行不要です。

```sh
sudo saspam config show
sudo saspam config set approval iphone --enroll --ack-recovery --ack-interruption
# 追加の承認者を事前登録・有効化してから2人承認へ
sudo saspam config set approval iphone-2 --ack-recovery --ack-interruption
# Discordへ戻す場合
sudo saspam config set approval discord --ack-recovery --ack-interruption
```

各コマンドは別々の操作です。登録待機中は別の管理コンソールで後述の invite と activate を行い、6分以内に元の端末へ `test` と入力します。テスト対象は sudo を実行したユーザーです。テストに成功すると保存されます。失敗時は旧設定とサービス状態の復元を試みます。端末が切断された場合に備えて10分のsystemdタイマーも作成します。再起動をまたぐ復旧は保証されません。復旧時は表示されたバックアップと `sudo saspam doctor` で確認します。手動で旧バージョンに戻す前には、旧版が対応する承認方式に戻してテストしてください。

## 1. 承認サーバーを設定する

PAM保護が無効な検証用Ubuntuで、ホストごとに実行します。

```sh
cargo build --locked --release --workspace
sudo bash scripts/install-from-build.sh
sudo bash scripts/install-mobile-from-build.sh
```

各ホストの `/etc/saspam/mobile.env` をroot所有で作ります。`SASPAM_RP_ID` はiPhoneの認証ブラウザが開くHTTPSホスト名と完全に一致させます。たとえばサーバー2台なら、1台目は `prod-01.example-tailnet.ts.net`、2台目は `staging-01.example-tailnet.ts.net` を指定します。

```ini
SASPAM_RP_ID=prod-01.example-tailnet.ts.net
```

`sudoedit /etc/saspam/config.toml` で値を設定します。既に同じセクションがある場合は、その中の値を更新してください。

```toml
[general]
server_name = "prod-01"
timeout_seconds = 120
language = "ja"

[discord]
enabled = false

[mobile]
required = true
approvers = 1
```

通常のOpenSSHで `UsePAM yes` と `AuthenticationMethods publickey` が適用されていることを確認します。`LoginGraceTime` は、一次認証とiPhoneでの承認を合わせた時間より長くなるよう検証してください。セットアップはsshdの設定を自動変更しません。

```sh
sudo /usr/local/bin/saspamd --check-config --config /etc/saspam/config.toml
sudo systemctl enable --now saspam-mobile-verifier.service saspamd.service saspam-mobile-gateway.service
sudo systemctl restart saspamd.service saspam-mobile-verifier.service
```

### Tailscaleを使う場合

MagicDNSとHTTPS証明書を有効にしたtailnetで、**各Ubuntuホスト**のループバック上にある承認サービスをTailscale Serveで配信します。表示されたHTTPSホスト名を `SASPAM_RP_ID` に指定します。iPhoneは同じtailnetに接続し、承認者から対象ノードのTCP 443への接続をTailscaleのアクセスポリシーで許可します。SSHクライアントにも、通常のOpenSSHが待ち受けるポートへのアクセス権が必要です。

```sh
sudo tailscale serve --bg http://127.0.0.1:8786
tailscale serve status
```

PAMを通す接続には、各Ubuntuの通常のOpenSSHを使います。Tailscale SSHを有効にすると、tailnet内のポート22をTailscale自身が扱うため、このPAM承認経路から外れます。対象ホストでTailscale SSHが有効になっている場合は、既存利用者への影響を確認した上で無効にするか、通常のOpenSSHの別ポートを選んでください。承認サイトはTailscale Serveでtailnet内に限定します。 [Tailscale Serve](https://tailscale.com/docs/features/tailscale-serve) · [Tailscale SSH](https://tailscale.com/docs/features/tailscale-ssh)

通常のHTTPSリバースプロキシを使う場合は、iPhoneから到達できる正規のTLS証明書付きのホストを用意します。`/mobile/v1/*` のGETとPOSTを、パスを保ったまま `127.0.0.1:8786` へ転送します。POST本文のログは無効にし、接続数・レートを制限してください。

## 2. GitHub ReleasesのIPAを各自で入れる

公開せずに試す場合は、Actions の **iPhone IPA** でタグを空欄にするか、専用の `build/iphone-ipa` ブランチにプッシュします。実行結果の **iphone-unsigned-ipa** をダウンロードし、ZIPを展開して中の `DisnanaApproval.ipa` をSideStoreで開きます。Macではプロジェクトルートで `bash ios/build-unsigned-ipa.sh` を実行すると `dist/` に未署名IPAが生成されます。

管理者は、iPhoneアプリを含むタグでGitHub Releaseを作成し、Actionsの **iPhone IPA** を実行します。対象のタグを指定すると、macOSランナーで署名前の `DisnanaApproval.ipa` を作り、そのリリースにSHA-256チェックサムと一緒に添付します。

1. 各自がGitHub ReleasesからIPAをダウンロードし、自分のApple Accountで設定したSideStoreなどで署名してインストールします。MacとXcodeがある場合は `ios/DisnanaApproval.xcodeproj` を開き、Personal Teamで直接Runする方法もあります。
2. SideStoreで入れる・更新する間はSideStore用のVPNに接続します。作業が終わったらTailscaleに切り替えてから、SSH承認アプリを開きます。無料署名は7日で失効するので、期限前にSideStoreで更新します。
3. アプリの「サーバー」タブで「サーバーを追加」を選び、管理者の招待QRコードを読むか、同じiPhoneでコピーした招待JSONを「ペースト」で読み込みます。登録先のホスト名を確認してから登録します。iPhoneでFace IDなどを済ませ、iOSの認証ブラウザでYubiKeyを使います。キーの確認後に「SSH承認アプリに戻る」を押します。
4. 管理者は実機に表示された登録IDと照合コード全体を確認し、登録を有効化します。別のサーバーでもこの手順を繰り返します。

更新で使うチームとアプリIDは維持します。署名方式やチームを変えて端末鍵を使えなくなった場合は、旧登録を失効させて再登録します。YubiKeyは対象ホストのHTTPSページでWebAuthnを実行するため、アプリにAssociated DomainsやNFC読み取りの追加権限は不要です。 [SideStoreのVPN設定](https://docs.sidestore.io/docs/installation/prerequisites) · [Tailscaleと他のVPN](https://tailscale.com/docs/reference/faq/other-vpns) · [AppleのPersonal Team](https://developer.apple.com/help/account/basics/about-your-developer-account/)

管理側では対象のUbuntu上で実行します。QR表示にはモバイルサービスの更新が必要です。下の例の `invite alice ubuntu` を `invite --qr alice ubuntu` に変更すると端末上にQRコードを表示します。明るい背景の端末では色を反転するか暗いテーマで表示してください。QRとJSONには同じ一回限りの招待情報が含まれます。画面共有、端末ログ、クリップボードの扱いに注意してください。`invite` の引数は承認者ラベルと、許可するSSHユーザー名です。招待は10分間・一度限りで、同じ期限内に照合と有効化を行います。

```sh
sudo -u saspam-verify /opt/saspam/mobile-venv/bin/python \
  /opt/saspam/mobile/verifier.py --rp prod-01.example-tailnet.ts.net invite alice ubuntu

sudo -u saspam-verify /opt/saspam/mobile-venv/bin/python \
  /opt/saspam/mobile/verifier.py --rp prod-01.example-tailnet.ts.net activate PAIR_ID FINGERPRINT
```

## 3. 実際のSSHへの接続を確認する

1. 招待の対象に含まれるLinuxユーザーで `sudo saspam test` を実行します。アプリの「承認」タブを更新し、対象ホストの `SASPAM-CLI-TEST` を開いて承認を試します。
2. テスト成功後、検証用Ubuntuで `sudo saspam enable --ack-recovery --ack-tested` を実行します。既存接続を維持して、別のターミナルで `ssh -o ControlMaster=no -o ControlPath=none ubuntu@SSH_HOST` を試します。
3. iPhoneのTailscaleを切った場合や、別ホストで登録した組を使った場合、承認を間に合わせなかった場合にも接続が許可されないことを確認します。別ホストの到達エラーは、他ホストの承認画面に影響しません。

## 通知

「通知」タブから「通知を許可」を選ぶと、アプリを開いている間は8秒おきに新しい要求を確認し、iOSのローカル通知を表示します。個人署名版で、ロック中やアプリを閉じた状態でも受け取る場合はBarkを使います。新しいサーバーとアプリの両方を導入すると、Bark通知もアプリ内の通知も、タップした要求の詳細を開きます。ローカル通知には接続元IP、ログイン先ユーザー、サーバー名を表示します。

### Bark通知を設定する

`sudo saspam` → **4. Bark / ntfy 通知設定・テスト** → **1. Bark通知設定・端末管理** から開きます。直接開くには `sudo saspam bark` を使います。

1. 「端末を追加」で名前とBarkのデバイスキーを入力します。キーは非表示入力です。通知先は重複を除いて最大8台です。自前のサーバーを使う場合は「配信先」にHTTPSのベースURLを指定します。信頼できる配信先を選んでください。デバイスキーと本文が送信されます。
2. 「通知」をONにして「接続元IP」「ログイン先ユーザー」「サーバー名」を選びます。表示設定は全通知先に共通です。ONにした項目はロック画面にも表示される可能性があります。アプリ内の承認画面とiOSのローカル通知には影響しません。
3. 「保存して反映」でBarkだけを再読み込みします。「テスト通知」で全端末または1台を選んで着信を確認します。テストには実際のSSH接続情報は含まれません。
4. 「端末一覧・変更・削除」で名前やキーを変更できます。最後の1台を削除するとBark通知はOFFになります。通知先の削除後もSSH承認の端末登録は残ります。紛失時は「iPhone連携管理」から承認端末も失効させてください。

既存の `device_key` と `device_keys` は併用できます。従来の設定ではDiscord単独は3項目を表示し、iPhone・ハイブリッドは `include_connection` に従います。個別の表示設定は全モードで優先します。新規セットアップの初期値はすべてOFFです。旧版に戻すと個別設定は無視されるため、必要に応じて先に通知をOFFにしてください。

リンクは `disnana-saspam://request/要求UUID` です。Bark側でURLを開ける設定が必要です。旧サーバーの通知や通知テストは一覧を開きます。アプリは未処理の要求を再取得し、IDが一意に一致した場合だけ詳細を表示します。リンクだけで承認されることはありません。接続情報の取得と承認は、アプリでサーバーに接続してから行います。APNsをアプリ自体に直接組み込む場合は、AppleのPush Notifications署名権限とプロバイダー設定が必要です。 [AppleのAPNs登録手順](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns) · [Bark](https://github.com/Finb/Bark)

## 予備キーの追加・交換

サーバーの登録情報から、iPhoneの登録1件につきFIDOキーを最大5本まで登録できます。SSH承認には、そのiPhoneの端末署名と有効なFIDOキーのうち1本が必要です。予備には別の物理キーを使い、普段のキーと別の場所に保管してください。

- **追加**では、新しいキーを登録したあと、登録済みのキー1本とiPhoneの生体認証でその変更を承認します。
- **交換**では、交換対象を選んだあと、同じ手順で承認します。交換対象のキーがなくても、別の登録済みキー1本で変更できます。新しいキーの有効化と旧キーの失効はサーバー側で一緒に確定します。期限切れや同じ変更応答の再送は拒否されます。
- **紛失時**は、管理コンソールから特定のキーだけを失効できます。最後のキーを失くした場合やiPhone自体が侵害された場合は、登録の組全体を失効させ、管理者の招待・照合で登録し直します。予備のiPhoneは別の組として登録できます。

管理コンソールの操作例です。 `keys` で表示したIDを `revoke-key` に渡します。

```sh
sudo -u saspam-verify /opt/saspam/mobile-venv/bin/python \
  /opt/saspam/mobile/verifier.py --rp prod-01.example-tailnet.ts.net keys PAIR_ID
sudo -u saspam-verify /opt/saspam/mobile-venv/bin/python \
  /opt/saspam/mobile/verifier.py --rp prod-01.example-tailnet.ts.net revoke-key PAIR_ID KEY_ID
sudo -u saspam-verify /opt/saspam/mobile-venv/bin/python \
  /opt/saspam/mobile/verifier.py --rp prod-01.example-tailnet.ts.net revoke PAIR_ID
```

失効は以後の承認判定に効きます。確立済みのSSHセッションを切る場合はSSHホスト側で終了します。監査は `journalctl -u saspamd` と `journalctl -u saspam-mobile-verifier` で確認できます。

## 重要ホストで二人承認にする

`[mobile]` の `approvers = 2` を設定し、管理者が別々の承認者ラベルで、それぞれのiPhone・YubiKeyを登録します。両者の承認対象に必要なSSHユーザーを含めます。最初の承認は保留になり、同じ要求への二人目の承認を受けるとSSHが許可されます。同じ承認者が予備キーや別端末で繰り返しても、二人分にはなりません。二人目を判定する時点で、失効した端末やキーによる一人目の承認も集計から外れます。

完全に侵害されたiPhoneでは、攻撃者がアプリ画面を偽装し、持ち主を誘導してYubiKeyを使わせる可能性があります。二人承認では、もう一人が自分のiPhoneで接続情報を確認します。管理者は二人のiPhoneと物理キーが別々であることを登録時に確認してください。

## iPhoneの保護と再送対策

- アプリはサーバーごとにSecure Enclaveで端末鍵を生成します。パスコード必須かつ端末から移行できないKeychain項目として扱い、署名には現在登録されている生体情報を使います。Face IDやTouch IDの登録を変更したら端末鍵の再発行が必要です。
- 署名対象には承認用の用途、APIのHTTPSオリジン、組のID、SSH要求ID、接続情報と期限が入ります。iOSの認証ブラウザからの戻りはランダムなセッション値で照合し、サーバーはそのブラウザのWebAuthnオリジンとRP ID、ユーザー検証済みフラグ、FIDO署名を検証します。
- デーモンが期限と保留状態を確認しながら要求を一度だけ確定します。同じ応答を並行送信しても、確定処理を通るのは一回です。WebAuthn署名カウンターが利用できるキーでは、非増加の値も拒否します。カウンターを常に0とするキーにも、要求の一回性は適用されます。
- 登録済み端末と外付けキーの両方が必要です。App Attestや端末鍵そのもののハードウェア証明は試作に含まず、機種の確認と初回の信頼は管理者立会いの登録に依存します。互いの予備には別の物理キーを使ってください。

## iPhoneでの確認手順と画面の設計方針

SSHを開始した人が、手元のiPhoneで自分の接続を見分け、承認結果まで確認できることを優先します。

- 「承認」には全サーバーの要求を期限順に表示します。表示名が同じ場合も、登録したホスト名、SSHユーザー、接続元を照合してください。先頭の要求が本人のものとは限りません。
- 各行をタップすると「接続内容を確認」が開きます。心当たりがなければ戻ってください。戻る操作で要求は失効しません。内容が一致したときだけ「YubiKeyで承認」を選びます。二人承認の待機中は接続の許可が確定していません。
- 一部のサーバーで取得に失敗した場合は未取得の範囲を表示します。「サーバー」からホスト名で検索し、登録情報やエラーを確認できます。
- 期限の近さだけで特定の要求を大きく表示せず、各行を同じ順序で比較できるようにします。警告色は残り30秒以下や取得エラーに使い、必ず文言を添えます。登録・鍵管理は「サーバー」にまとめます。

画面を変更したら、同名のホスト、IPv6、期限切れ、全台・一部の取得失敗、未登録、検索結果なしを確認します。実機では文字を最大にした状態、画面の回転、VoiceOver、外付けキーボードでも、値の末尾と操作対象を確認できることを検証します。

## Serve を使わない直接 HTTPS（beta.4 以降）

Linux の通常の tailscale0 が対象です。既存サーバーでは復旧コンソールとSSH接続を維持し、`sudo saspam iphone` の 12 で診断後、11 を選択します。初回は 1 のウィザードから選べます。既存の認証先名は変更しません。別の443リスナーとの競合、Funnel、証明書の発行失敗時は解消してから再実行してください。証明書透明性ログにホスト名が記録されます。

従来は Serve → 127.0.0.1:8786 です。直接HTTPSでは同じゲートウェイが tailscale0 の登録時のIPv4・IPv6だけで TCP 443 を受け、8786 は使用しません。WebAuthn と TLS のため、iPhone は引き続き MagicDNS 名を使います。iPhone側からの443への到達をtailnetのルールとホストのファイアウォールで許可してください。パブリック側のポート開放は不要です。12 で表示されるURLを同じtailnetのiPhoneから開きます。認証方法がDiscordのみの場合や切替のタイムアウト後はゲートウェイが停止するため、iPhone承認の試行中または有効化後に確認します。

`saspam-direct-renew.timer` は毎日証明書を確認し、証明書が変わった場合のみ稼働中のゲートウェイを再起動します。状態は `systemctl status saspam-direct-renew.timer` で確認できます。Tailscale IP が変わった場合は 11 で解除して再設定してください。Serveに戻すときは 11 で解除後、3 で設定します。旧版へのダウングレード前にも直接HTTPSを解除してください。秘密鍵は /etc/saspam/direct-https に保存され、アンインストール後も残ります。
