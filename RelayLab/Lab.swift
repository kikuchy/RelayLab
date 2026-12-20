import SwiftUI
#if !E1_ONLY
import NetworkExtension
#endif
import UniformTypeIdentifiers

struct LabReport: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
            .suggestedFileName("RelayLab.json")
    }
}

@MainActor
final class Lab: ObservableObject {
    #if E1_ONLY
    @Published var host = Loopback.macHost
    let raw = false
    #else
    @Published var host = ""
    @Published var raw = false
    @Published var status = "未読込"
    private let manager: NERelayManager

    init(manager: NERelayManager = .shared()) {
        self.manager = manager
    }
    #endif
    @Published var ip = ""
    @Published var relay: Loopback?
    @Published var result = "未試行"
    @Published var busy = false
    @Published var recent: [String] = []
    private var history: [[String: Any]] = []

    func record(_ stage: String, _ code: String, trial: String = "", receipt: String = "") {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        history.append(["peakRSS": usage.ru_maxrss, "thermal": ProcessInfo.processInfo.thermalState.rawValue,
                        "ms": Int(Date().timeIntervalSince1970 * 1000),
                        "stage": stage, "code": code, "trial": trial, "receipt": receipt])
        if history.count > 256 { history.removeFirst() }
        refresh()
    }

    private func invalidateListener() {
        rl_stop()
        relay = nil
        #if !E1_ONLY
        if manager.isEnabled { status = "有効・待受なし。無効化してください。" }
        #endif
    }

    func refresh() {
        if relay != nil && !rl_running() {
            invalidateListener()
            result = "待受が終了しました。"
        }
        recent = Loopback.events().suffix(7).reversed().map { event in
            let label = "\(event["stage"] ?? "")  \(event["code"] ?? "")"
            if event["stage"] as? String == "transfer" {
                return label + "  ↑\(event["up"] ?? 0) ↓\(event["down"] ?? 0) B"
            }
            return label
        }
    }

    var report: LabReport {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "RelayLab"
        let object: [String: Any] = ["schema": 1, "app": name, "os": UIDevice.current.systemVersion,
                                    "actions": history, "relay": Loopback.events()]
        return LabReport(data: (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted,.sortedKeys])) ?? Data())
    }

    enum Action: String {
        case start, stop, probe
        #if !E1_ONLY
        case load, save, disable, remove
        #endif
    }

    func perform(_ action: Action) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let trial = action == .probe ? UUID().uuidString.lowercased() : ""
        do {
            switch action {
            case .start:
                relay = try Loopback.start(host: host, ip: ip, raw: raw)
                #if !E1_ONLY
                if manager.isEnabled { status = "有効・鍵が変わりました。再保存が必要です。" }
                #endif
                result = "待受を開始しました"
            case .stop:
                invalidateListener()
                result = "待受を停止しました。OS設定は変わりません。"
            case .probe:
                guard let relay else { throw LabError.notRunning }
                record("explicit", "started", trial: trial)
                let receipt = try await relay.explicitTest(trial: trial)
                result = "応答一致 · \(receipt.prefix(8))。転送記録も確認してください。"
                record("explicit", "match", trial: trial, receipt: receipt)
                return
            #if !E1_ONLY
            default:
                status = "確認中"
                try await manager.loadFromPreferences()
                switch action {
                case .save:
                    guard let relay else { throw LabError.notRunning }
                    try relay.configure(manager)
                    try await manager.saveToPreferences()
                case .disable:
                    if manager.isEnabled {
                        manager.isEnabled = false
                        try await manager.saveToPreferences()
                    }
                case .remove:
                    try await manager.removeFromPreferences()
                default: break
                }
                if action != .load { try await manager.loadFromPreferences() }
                let exists = !(manager.relays ?? []).isEmpty
                let current = relay?.matches(manager) == true
                if !exists { status = "構成なし" }
                else if !manager.isEnabled { status = "無効" }
                else { status = current ? "有効・現在の待受と一致" : "有効・待受と不一致。無効化してください。" }
                if (action == .save && (!current || !manager.isEnabled)) ||
                    (action == .disable && manager.isEnabled) || (action == .remove && (exists || manager.isEnabled)) {
                    throw LabError.readback
                }
                result = "OS設定を確認しました"
                record("preferences", manager.isEnabled ? (current ? "enabled" : "stale") : (exists ? "disabled" : "absent"))
                if #available(iOS 18.0, *), exists, action == .load {
                    manager.getLastClientErrors(120) { [weak self] errors in
                        let codes = errors?.prefix(6).map { String(($0 as NSError).code) }
                        Task { @MainActor in self?.record("appleClient", codes?.joined(separator: ",") ?? "unavailable") }
                    }
                }
            #endif
            }
            record(action.rawValue, "ok")
        } catch {
            #if !E1_ONLY
            if [.load,.save,.remove,.disable].contains(action) { status = "未確認。再読込してください。" }
            #endif
            let code = (error as? LabError)?.rawValue ?? String((error as NSError).code)
            switch error as? LabError {
            case .invalidInput: result = "試験用FQDNとMacのプライベートIPを確認してください。"
            case .readback: result = "保存した設定と一致しません。無効化または削除し、再読込してください。"
            case .notRunning: result = "待受を開始できません。ポートの使用状況を確認してください。"
            default: result = "\(action.rawValue) 失敗（\(code)）"
            }
            record(action.rawValue, code, trial: trial)
        }
    }
}
