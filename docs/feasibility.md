# E0　成立条件と判定方法

Xcode 27.2（27B52）の iPhoneOS 27.2 SDK で確認。対象は iOS 17.0 以降。ヘッダー上の可用性と実機での動作は別々に判定する。

| 項目 | 確認できたこと | 実機で残る確認 |
| --- | --- | --- |
| アプリ内 | Network.swiftinterface の ProxyConfiguration.RelayHop には HTTP/2 だけの初期化子がある。NWParameters.PrivacyContext は iOS 14 から、proxyConfigurations と URLSessionConfiguration の同名プロパティは 17 から | Apple が端末内 IPv4 に h2 CONNECT で到達できるか |
| 端末設定 | NERelay.h と NERelayManager.h は iOS 17 から。matchFQDNs は指定ホスト、matchDomains は配下を含む。両方 nil で全対象となるため、1件の FQDN 以外は投入しない。getLastClientErrors は 18、DNS failover 指定は 26 から | [WWDC23 の例](https://developer.apple.com/videos/play/wwdc2023/10002/) は他アプリにも適用されるが、同一端末の待受・DNS・既存 VPN との競合は未判定 |
| TLS | [NERelay.rawPublicKeys](https://developer.apple.com/documentation/networkextension/nerelay/rawpublickeys) は TLS 1.3 の生公開鍵用。E2 は [RFC 7250](https://www.rfc-editor.org/rfc/rfc7250.html) の DER SubjectPublicKeyInfo を仮定。E1 は別に X.509 の IP SAN と試行専用アンカーを検証する | Apple 側の受理形式と ALPN を実測。E1 成功から E2 の可否は推定しない |
| TCP | [RFC 9113 §8.5](https://www.rfc-editor.org/rfc/rfc9113.html#section-8.5) の CONNECT、FIN と END_STREAM の相互変換。固定 LAN IP へ接続し、名前解決の循環を避ける | CONNECT-UDP と HTTP/3 は未実装。必要性は Apple クライアントの観測から判定 |
| 背景実行 | [Apple DTS](https://developer.apple.com/forums/thread/685525) によると通常アプリは背景移行後に停止し得る。任意の待受を常駐させる汎用手段は示されていない。[継続処理タスク](https://developer.apple.com/documentation/backgroundtasks/performing-long-running-tasks-on-ios-and-ipados) も利用者が始めた完了可能な作業向け | E3 が製品化の最大の懸念。OS 設定が残ってもサーバーが動く保証はない。用途外の背景モードは付与しない |

[Aperture Plus](https://github.com/tailscale/aperture-plus) はアプリ内のユーザー空間ノードを使う例。[Tailscale #20060](https://github.com/tailscale/tailscale/issues/20060) にはサスペンド後の待受喪失の報告がある。いずれも本方式の E2・E3 の成否を証明しない。E3 が成立しなければ、前面で動かす専用クライアント案では既存アプリを使えず、既存 Mac を外部リレーにする案では常設運用と安全な到達経路が必要になる。どちらも合意なしに移行しない。

## 署名と配布

[Personal Team用のRelayLabE1](personal-team.md)では、E1の通信に `NWParameters.PrivacyContext` と `ProxyConfiguration` を使う。`probe.invalid` のHTTPS試験では `NWConnection` でMacの公開証明書とホスト名を検証する。Debug、ReleaseともにNetwork Extensionsの権限指定とフレームワークへの依存を外した。Personal Teamによる実機署名は未確認。

[Network Extensions](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.networking.networkextension) の relay を本体だけで要求する。Apple の値の説明には Developer ID への言及もあり、iOS での付与可否はプロファイルと実効権限で確認する。Developer の Identifiers で明示的な App ID と Network Extensions を確認し、開発用と App Store Connect 配布用を別に検査する。手元の既存プロファイルに RelayLab 用と relay 付与済みのものはなかった。登録・署名は未実施。

各署名済み .app（開発用、配布用に書き出した審査提出前のもの）で、次をローカル実行する。プロファイルは共有しない。

```sh
APP=/path/to/RelayLab.app
security cms -D -i "$APP/embedded.mobileprovision" | plutil -extract Entitlements xml1 -o - - | plutil -p -
codesign --verify --strict "$APP"
codesign -d --entitlements - "$APP" 2>/dev/null | plutil -p -
```

両方の application-identifier の接頭辞と Bundle ID が一致し、com.apple.developer.networking.networkextension 配列に relay があること。get-task-allow は開発用で true、配布用で false または不在。Probe 側には relay を付けない。未署名ビルドや Simulator の結果は証拠に数えない。

[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) の 2.5.1（公開 API）、2.5.4（背景機能の目的）、5.1（データの最小化、同意、開示と保持・削除）を確認。5.4 の VPN サービスに該当すれば NEVPNManager、組織登録、利用前の明示的なデータ説明、第三者への提供等の制限とプライバシーポリシー上の確約、地域ごとの免許等が関わる。今回の適用と日本での配布可否は未判定。

Apple への照会案（未送信）
「既存 VPN を変更せず、NERelayManager で利用者の選んだ FQDN 宛ての TCP だけを同一端末内のリレー経由で本人の tailnet へ送るアプリは 5.4 の対象ですか。iOS の開発・App Store 配布署名で relay の付与条件は何ですか。他アプリ利用中も当該待受を維持できる、用途に適合した公開 API はありますか。」
