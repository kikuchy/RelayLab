import SwiftUI

@main
struct RelayProbeApp: App {
    @StateObject private var test = Experiment()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            NavigationStack {
                Form {
                    Section {
                        TextField("試験先ホスト名またはIP", text: $test.host)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        Picker("比較条件", selection: $test.condition) {
                            ForEach(Condition.allCases, id: \.self) { Text($0.rawValue) }
                        }
                        Picker("通信方法", selection: $test.mode) {
                            ForEach(Mode.allCases, id: \.self) { Text($0.rawValue) }
                        }
                    } header: { Text("TCP 8443") } footer: {
                        Text("比較条件は記録用です。ここでOS設定は変わりません。")
                    }
                    .disabled(test.job != nil || test.armed)
                    Section {
                        if test.armed {
                            Text("RelayLabに切り替えてから、このアプリに戻ると開始します。")
                            Button("予約を取り消す") { test.armed = false }
                        } else if let job = test.job {
                            Button("試験を中止", role: .destructive) { job.cancel() }
                        } else {
                            Button("今すぐ開始") { test.start() }
                            Button("次に前面に戻ったときに開始") { test.armed = true }
                        }
                    } footer: {
                        Text("新規接続は直後、30秒、2分、5分、15分、30分に実行します。継続試験では同一のWSS接続で5秒ごとに照合します。試験中は自動ロックを停止します。")
                    }
                    Section("結果") {
                        Text(test.status).font(.headline)
                        ForEach(test.recent.indices, id: \.self) { index in
                            Text(test.recent[index]).font(.caption.monospaced())
                        }
                        ShareLink(item: test.report, preview: SharePreview("RelayProbe.json")) {
                            Label("診断JSONを共有", systemImage: "square.and.arrow.up")
                        }.disabled(test.job != nil || test.armed)
                    }
                    Text("応答一致だけでは経路を判定できません。RelayLabとMacの記録を照合してください。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .navigationTitle("RelayProbe")
                .navigationBarTitleDisplayMode(.inline)
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .onChange(of: phase) { _, new in test.phaseChanged(new) }
    }
}
