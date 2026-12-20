# Personal TeamでE1を試す

**RelayLabE1** は、アプリ内で指定したHTTPS通信だけを、iPhone内のHTTP/2リレーからMacへ転送します。端末のリレー設定、VPN、Defender、DNSは変更しません。通常版のRelayLabとRelayProbeはインストール不要です。

## iPhoneにインストールする

1. 初回は[Macでのビルド](../README.md#macでのビルド)に沿って `./scripts/check.sh` を実行します。このMacで実行済みなら、生成済みの `RelayLab.xcodeproj` をXcodeで開きます。実機に入れるアプリはXcodeのRunで署名します。
2. Xcodeの「Settings」→「Apple Accounts」に自分のApple Accountを追加します。プロジェクトの「TARGETS」で **RelayLabE1** を選び、「Signing & Capabilities」で「Automatically manage signing」をオンにし、「Team」に **自分の名前 (Personal Team)** を選びます。Team IDの手入力は不要です。
3. Bundle Identifierの重複を指摘されたら、リポジトリ直下の `Local.xcconfig` で `BUNDLE_PREFIX` の値を自分専用の文字列に変更します。例は `BUNDLE_PREFIX = jp.example.myownlab` です。末尾の `.RelayLabE1` は自動で付きます。`DEVELOPMENT_TEAM` は省略できます。
4. iPhone（iOS 17以降）をUSBで接続し、ロックを解除してMacを信頼します。必要ならペアリング後に「設定」→「プライバシーとセキュリティ」→「デベロッパモード」をオンにし、再起動後に有効化を確定します。[Appleのデベロッパモード手順](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device)
5. Xcode上部のスキームも **RelayLabE1**、実行先はそのiPhoneを選択し、⌘Rで実行します。画面上部に「RelayLab E1」と出ればインストール完了です。Network Extensionsの権限エラーが出たら、ターゲットとスキームを両方確認してください。

Personal Teamのプロファイルは[発行から7日で期限切れ](https://developer.apple.com/jp/help/account/basics/about-your-developer-account)になります。期限が切れたらもう一度⌘Rでビルドし、インストールします。`check.sh` や `generate.sh` でプロジェクトを再生成した後は、Teamの選択を確認してください。

## Macの試験サービスを起動する

アプリをビルドしたMacとiPhoneを、端末同士で通信できる信頼済みのWi-Fiに接続します。リポジトリ直下で次を実行し、ターミナルを開いたままにします。

```sh
./scripts/e1-origin.sh "$(ipconfig getifaddr en0)" | tee -a .build/e1/origin.jsonl
```

`192.168.1.20 の TCP 8443 で待受中` のように表示されます。アドレスが取得できない場合は、Macの「システム設定」→「Wi-Fi」→接続中のネットワークの「詳細」でIPアドレスを調べ、`./scripts/e1-origin.sh 192.168.1.20` のように実際の値を指定してください。試験中は同じネットワークからこのポートに接続できます。外部へのポート公開は不要です。

## iPhoneから通信を確認する

1. 「試験用FQDN」は **`probe.invalid`** のまま、「MacのLAN IP」にターミナルに出たIPアドレスだけを入力します。実機で `127.0.0.1` を指定するとiPhone自身を指すため、使えません。
2. 「待受を開始」→「Appleの明示指定でHTTPS試験」を押します。アプリを前面に保ち、ローカルネットワークへのアクセスを求められたら許可します。初回の許可中に失敗した場合は、もう一度HTTPS試験を実行します。
3. 次の3点が同じ試行でそろえばE1成功です。記録がまだなければ「転送記録を更新」を押します。

   | 場所 | 確認する内容 |
   | --- | --- |
   | iPhoneの「実験の状態」 | 「応答一致」に続く8文字が、Macの最新のHTTPSログの `receipt` の先頭8文字と同じ |
   | iPhoneの「リレーの直近の記録」 | `connect 200` があり、`transfer` の ↑ と ↓ が両方とも0バイトより大きい |
   | Macのターミナル | `"stage": "https"` の行が試験ごとに増え、再試行すると新しい `trial` と `receipt` が出る |

4. 「診断JSONを共有」で `RelayLab.json` を保存すると、`actions` の `match` とMacの `.build/e1/origin.jsonl` の `trial` と `receipt` を全文で照合できます。アプリの記録は終了すると消えます。
5. iPhoneで「待受を停止」を押し、MacでControl+Cを押します。E1専用版にはOSから削除するリレー設定はありません。

## 通信できないとき

- **Macにログが出ない**　IPアドレス、同じWi-Fi内での端末間通信、iPhoneのローカルネットワーク許可、Mac側でのTCP 8443の受信可否を確認します。保護機能は無効にしないでください。
- **`connect 200` は出ても応答が一致しない**　アプリとサーバーが同じMacの同じ作業ディレクトリで用意されたか確認します。生成時に有効期間30日の試験用証明書を作り、アプリには公開証明書だけを同梱します。更新後はMacのサービスを再起動し、⌘Rでアプリも入れ直します。iPhoneへの証明書のインストールは不要です。`.build/e1/key.pem` はMacから持ち出さないでください。
- **Xcodeからシミュレータ試験だけを実行したい**　事前に `./scripts/e1-origin.sh 127.0.0.1` を起動します。`./scripts/check.sh` では起動と停止が自動です。

他アプリへの適用とバックグラウンド動作はE2・E3の検証項目です。登録後、権限を用意できたら[通常版の手順](iphone.md)に進みます。
