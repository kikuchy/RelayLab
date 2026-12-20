# RelayLab

iPhone内のHTTP/2リレーを、プロキシを指定しない別アプリから利用できるかを調べる実験です。既存VPNを変更しません。初回はMacの試験サービスにだけ転送します。Tailscale、HTTP/3、UDP、常駐機能は含みません。

[Personal TeamでE1を試す](docs/personal-team.md) ・ [通常版の実機実験と復旧](docs/iphone.md) ・ [APIと署名・配布条件](docs/feasibility.md)

Apple Developer Programの登録待ちの間は、Xcodeで **RelayLabE1** だけを選びます。アプリ内のHTTPS通信を端末内リレー経由でMacへ送ります。Network Extensionsの権限は使いません。

## Macでのビルド

Apple Silicon、Xcode 27.2、iOS 27.0 Simulator、XcodeGen 2.46.0、XcodeBuildMCP CLI 2.3.2、Rust 1.93.1、Python 3.13、OpenSSL 3で検証しました。iOSの対象は17.0以降です。XcodeGen、XcodeBuildMCP、rustup、PythonとOpenSSLはPATHに通してください。Rustの依存は core/Cargo.lock、Pythonは tools/requirements.txt で固定しています。

```sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
./scripts/check.sh
```

`check.sh` は初回に `python3`（3.10以降）でプロジェクト専用の `.venv` を作り、`tools/requirements.txt` の依存パッケージをインストールします。初回のダウンロードにはネットワーク接続が必要です。次回から同じ環境を自動で使うため、手動での有効化は不要です。

既定のシミュレータは iPhone 17。別の機種を使う場合は `SIMULATOR="iPhone 18 Pro" ./scripts/check.sh` とします。初回起動でタイムアウトしたときは起動完了後に再実行します。テストは127.0.0.1の18443番と8443番を使用するため、試験サービスとアプリを停止してから実行してください。RelayLabE1のシミュレータ試験では、MacのHTTPSサービスも自動で起動・停止します。

`./scripts/generate.sh` だけでもRustの静的ライブラリと RelayLab.xcodeproj、共有schemeを再生成できます。Rustやファイル構成を変更した後は再生成してください。プロジェクトと秘密情報はGit管理外です。署名なしの実機向け出力は `.build/Xcode/Build/Products/Release-iphoneos/` にあり、そのままではインストールできません。

LinuxではRust、Python 3.10以降（venvを含む）、OpenSSLを用意し、`./scripts/check.sh` を実行します。GitHub Actionsも同じコマンドで通信コアと試験サービスを検証します。単体テストで ignored と表示される https_origin は、直後にPythonが一時証明書とサービスを準備して実行します。

## 実装と判定

| 範囲 | 環境 | 判定 | 実測・制限 |
| --- | --- | --- | --- |
| E0 APIとビルド | macOS・Xcode | PASS | RelayLab、RelayLabE1、RelayProbeのarm64 Releaseを署名なしでビルド。Simulatorでも3本を起動 |
| E0 権限と配布 | 実機・Apple Developer | BLOCKED | 対象プロファイルなし。App ID、実効権限、審査は未確認 |
| E1 通信コア | macOS・ループバック | PASS | 5テストと実サービス統合1件。X.509と生公開鍵の両方でTLS内のHTTPS応答を照合。WSSは試験先単体で2往復 |
| E1 Apple明示指定 | iOS 27.0 Simulator | PASS | アプリ内のNWConnectionと試験用TCP応答でCONNECT 200と識別値一致、URLSessionの別ポートで403。旧証明書を拒否 |
| E1 Personal Team用ターゲット | iOS 27.0 Simulator | PASS | 5件。MacのHTTPS応答、CONNECT 200、双方向の転送量、証明書とホスト名の検証を含む。実機署名は未確認 |
| E2 設定操作 | Simulator・モック | PASS | 1ホスト限定、再起動、読込失敗と再試行、無効化、削除。本体テストはE1と合わせて6件 |
| E3 試行制御 | Simulator | PASS | クライアント2テスト。識別値、予定時刻、前面復帰、重複防止、中止を確認 |
| E1〜E3 通信と背景実行 | 実機 | NOT RUN | AppleからMacへのHTTPS、OS保存、他アプリへの適用、30分の継続・アイドル、復旧は未判定 |

RelayLabはRustのrustlsとh2を使用します。TLS 1.3、ALPN h2、接続ごとのヘッダー認証、許可済みFQDNの8443番に限定し、DNSを引き直さず指定したプライベートIPへ転送します。転送は同時に1本です。待受開始時にP-256鍵とランダムな認証値を生成し、秘密鍵はメモリ内だけに保持します。OS設定には公開鍵とヘッダー認証値が残るため、終了後は削除してください。RelayProbeにはリレー指定、通信コア、App Groupの依存がありません。

通常の転送では、接続準備の各段階は10秒、双方向とも無通信なら45秒で終了します。E3のアイドル試験は既存のトンネルに依存せず、新規接続を開始します。Simulatorに限り probe.invalid の転送先に127.0.0.1を指定できるのは自動試験用です。実機の転送先はRFC 1918のIPv4またはIPv6 ULAです。
