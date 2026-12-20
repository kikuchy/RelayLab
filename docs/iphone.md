# iPhoneでの初回実験

**Personal TeamでE1を試す場合は、[E1専用の手順](personal-team.md)を使ってください。** 以下は、Network Extensionsのrelay権限を使う通常版のRelayLabと、比較用のRelayProbeの手順です。

## 1　署名とインストール

1. [Macでのビルド](../README.md)を行い、リポジトリ直下に `Local.xcconfig` を作ります。次の2行の値を自分のTeam IDと一意の接頭辞に置き換えてください。Gitには入りません。

   ```xcconfig
   DEVELOPMENT_TEAM = YOURTEAMID
   BUNDLE_PREFIX = jp.example.yourlab
   ```

2. Xcodeで `RelayLab.xcodeproj` を開き、両ターゲットのSigning & CapabilitiesでTeamと個別のBundle IDを確認します。RelayLabだけにNetwork Extensionsのrelayが必要です。付与できない場合はE2を保留し、[プロファイルの検査](feasibility.md)で切り分けます。
3. 許可済みのiPhoneを接続し、必要なら開発者モードを有効にします。実行先にiPhoneを選択し、RelayLabとRelayProbeの各schemeで順にRunします。RunはRelease、Debug executableはオフです。両方を停止し、Xcodeから切り離してホーム画面から開き直します。会社指定の保護機能やネットワーク設定は変更しません。

## 2　Macの試験先

同じ管理下のWi-Fiに接続します。試験専用のFQDNと、その名前に有効でiPhoneが既に信頼するサーバー証明書（中間証明書を含むPEM）と秘密鍵を用意します。自己署名の試験用ルートは端末に追加しません。通常経路でMacに解決しない専用名を使えると、直接通信と区別しやすくなります。DNSや外部公開ポートの変更は不要です。

```sh
.venv/bin/python tools/origin.py --bind 192.168.1.20 --cert /path/to/fullchain.pem --key /path/to/key.pem | tee /tmp/relaylab-origin.jsonl
```

IPはMacの実際のLANアドレスに置き換えます。試験中だけそのIPのTCP 8443を使用します。iOSがローカルネットワークの利用を確認したら、許可された環境でのみ許可します。

## 3　切り分けと復旧

1. **復旧方法を先に確認**します。RelayLabで「設定を再読込」し、自アプリの「無効化」「削除」を確認します。終了や「待受だけ停止」ではOS設定が残ります。起動不能時はiOSの「設定」で「リレー」または「RelayLab」を探し、自分の構成だけをオフにします。表示位置・削除可否は実機未確認です。見つからない場合は同じ署名・Bundle IDで再ビルドして上書きし、アプリから無効化・削除します。
2. **E1**　構成を無効にし、RelayLabの「E1 アプリ内」にFQDNとMacのIPを入力します。待受を開始し、「Appleの明示指定でHTTPS試験」を実行します。「応答一致」、転送記録の `connect 200`、双方向の転送量、Macの同時刻の応答を確認してから待受を停止します。
3. **E2**　RelayProbeに同じFQDNを入力します。比較条件は記録用です。①構成無効、②RelayLabで「E2・E3 OS設定」→待受開始→対象を確認して保存→再読込後に有効、③有効のまま待受だけ停止、④再開始・再保存し対象外の許可済みホストを指定、の順に1試行ずつ実施します。待受の再開始で鍵が変わるので再保存が必要です。各条件でURLSession、WKWebViewのHTTPSとWSS、NWConnectionを分けます。Safariは `https://試験用FQDN:8443/` を新しいプライベートタブで開き、毎回異なる応答を照合します。サブドメイン、IPv4、IPv6は別試行とし、IP用の証明書がない場合のTLS失敗は経路判定に使いません。
4. **E3**　②で経路を確認後、RelayProbeで「次に前面に戻ったときに開始」を選び、RelayLabを前面にしてからRelayProbeへ戻ります。「新規接続・6時点」（直後、30秒、2分、5分、15分、30分）、「WSSを30分継続」（同一接続で5秒間隔）、「30分放置後に新規接続」を別々に実施します。前面復帰後、ロック・解除、回線切替、強制終了、端末再起動と残存設定からの復旧も別に記録します。携帯回線からの到達はE4まで保留です。継続と30分アイドル後の新規接続が各3回成功するまで暫定合格にしません。計測遅延、復帰後だけの成功は分けます。
5. **終了**　診断を保存し、設定を無効化→削除→再読込で「構成なし」を確認して待受を停止します。MacはCtrl+Cで終了します。保護機能に影響があれば、試験を中断して同じ手順で復旧します。

## 4　次回の判定材料

各アプリの「診断JSONを共有」で `RelayLab.json` と `RelayProbe.json` を保存し、Macの `relaylab-origin.jsonl`、iOS・回線・VPNの種類、試行順と実測時間、操作上の異常を添えます。アプリの記録はメモリ上に限るので、強制終了・再起動前に保存します。証明書、鍵、端末名や業務情報は送らないでください。

試験先とクライアントの trial と receipt を照合し、リレー側は同じ時刻（msはUnixミリ秒）の tcp → tls → alpn → connect 200 → transfer の順と up/down バイト数で突き合わせます。停止中の応答一致で転送記録がなければ直接到達の可能性があります。構成保存や単独の応答一致だけでは経路を確定できません。iOS 18以降は再読込時の appleClient に直近120秒のエラー番号を採取します。peakRSSはRelayLabの最大常駐メモリ、batteryは残量（負値は不明）、thermalはOSの温度状態です。
