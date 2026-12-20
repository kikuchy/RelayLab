import SwiftUI

@main
struct RelayLabApp: App {
    var body: some Scene {
        WindowGroup { LabView() }
    }
}

struct LabView: View {
    @StateObject private var lab = Lab()
    #if !E1_ONLY
    @State private var pending: Lab.Action?
    #endif
    @Environment(\.scenePhase) private var phase

    private func run(_ action: Lab.Action) { Task { await lab.perform(action) } }

    var body: some View {
        NavigationStack {
            Form {
                Section("実験の状態") {
                    LabeledContent("端末内リレー", value: lab.relay == nil ? "停止" : "待受中")
                    #if E1_ONLY
                    Text("アプリ内のHTTPS試験専用です。端末のリレー設定は変更しません。").font(.footnote)
                    #else
                    LabeledContent("OS設定", value: lab.status)
                    #endif
                    Text(lab.result).font(.callout)
                }
                Section {
                    Group {
                        #if !E1_ONLY
                        Picker("試験", selection: $lab.raw) {
                            Text("E1 アプリ内").tag(false)
                            Text("E2・E3 OS設定").tag(true)
                        }.pickerStyle(.segmented)
                        #endif
                        TextField("試験用FQDN", text: $lab.host).keyboardType(.URL)
                        TextField("MacのLAN IP", text: $lab.ip)
                    }
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(lab.relay != nil)
                    if lab.relay == nil {
                        Button("待受を開始") { run(.start) }
                    } else {
                        if !lab.raw { Button("Appleの明示指定でHTTPS試験") { run(.probe) } }
                        #if E1_ONLY
                        Button("待受を停止") { run(.stop) }
                        #else
                        Button("待受だけ停止", role: .destructive) { pending = .stop }
                        #endif
                    }
                } header: { Text("試験先 · TCP 8443") } footer: {
                    Text("127.0.0.1:18443 で待ち受けます。転送先は指定したMacの TCP 8443 のみです。")
                }
                #if !E1_ONLY
                Section {
                    Button("設定を再読込") { run(.load) }
                    Button("このホストに限定して保存・有効化") { pending = .save }
                        .disabled(lab.relay?.raw != true)
                    Button("RelayLabの設定を無効化") { run(.disable) }
                    Button("RelayLabの設定を削除", role: .destructive) { pending = .remove }
                } header: { Text("このアプリのOS設定") } footer: {
                    Text("終了後も設定が残ります。復旧時は無効化か削除を行い、再読込してください。再起動後は鍵が変わります。")
                }
                #endif
                Section("リレーの直近の記録") {
                    ForEach(lab.recent.indices, id: \.self) { index in
                        Text(lab.recent[index]).font(.caption.monospaced())
                    }
                    Button("転送記録を更新") { lab.refresh() }
                    ShareLink(item: lab.report, preview: SharePreview("RelayLab.json")) { Label("診断JSONを共有", systemImage: "square.and.arrow.up") }
                }
                Text("未実装 · Tailscale、UDP、HTTP/3").font(.footnote).foregroundStyle(.secondary)
            }
            .disabled(lab.busy)
            #if E1_ONLY
            .navigationTitle("RelayLab E1")
            #else
            .navigationTitle("RelayLab")
            .task { await lab.perform(.load) }
            #endif
            .navigationBarTitleDisplayMode(.inline)
            .scrollDismissesKeyboard(.immediately)
            .onChange(of: phase) { _, new in
                lab.record("scene", new == .active ? "active" : new == .background ? "background" : "inactive")
                if new == .active { lab.refresh() }
            }
            #if !E1_ONLY
            .confirmationDialog("試験設定を変更します", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending) { action in
                Button(action == .save ? "保存して有効化" : action == .stop ? "待受だけ停止" : "設定を削除", role: action == .save ? nil : .destructive) { run(action) }
                Button("キャンセル", role: .cancel) {}
            } message: { action in
                if action == .save {
                    Text("他アプリを含む \(lab.host) 宛ての通信が対象です。8443以外のポートは拒否されます。待受が止まると通信できない場合があります。")
                } else if action == .stop {
                    Text("有効なOS設定は残ります。停止時の比較試験後、設定を無効化してください。")
                } else { Text("RelayLabが保存したリレー設定を端末から削除します。") }
            }
            #endif
        }
    }
}
