import SwiftUI
import UniformTypeIdentifiers

enum Mode: String, CaseIterable {
    case session = "URLSession · HTTPS"
    case web = "WKWebView · HTTPS"
    case webSocket = "WKWebView · WSS"
    case tcp = "NWConnection · TLS/TCP"
    case checkpoints = "新規接続 · 6時点"
    case idle = "30分放置後に新規接続"
    case continuous = "WSSを30分継続"

    static let seconds = [0, 30, 120, 300, 900, 1800]
    var schedule: [Int] {
        switch self {
        case .checkpoints: return Self.seconds
        case .idle: return [1800]
        case .continuous: return Array(stride(from: 0, through: 1800, by: 5))
        default: return [0]
        }
    }
}

enum Condition: String, CaseIterable {
    case off = "構成無効"
    case on = "構成有効"
    case stopped = "有効・待受停止"
    case outside = "対象外ホスト"
    case resumed = "前面復帰後"
}

struct ProbeReport: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
            .suggestedFileName("RelayProbe.json")
    }
}

@MainActor
final class Experiment: ObservableObject {
    @Published var host = ""
    @Published var mode = Mode.session
    @Published var condition = Condition.off
    @Published var armed = false
    @Published var job: Task<Void, Never>?
    @Published var status = "未試行"
    @Published var recent: [String] = []
    private var history: [[String: Any]] = []
    private var runID = ""
    private var startTime = ContinuousClock.now

    private func record(_ event: String, _ code: String, at offset: Int = -1,
                        trial: String = "", receipt: String = "") {
        let time = startTime.duration(to: .now).components
        let elapsed = Int(time.seconds * 1000 + time.attoseconds / 1_000_000_000_000_000)
        let device = UIDevice.current
        let row: [String: Any] = [
            "ms": Int(Date().timeIntervalSince1970 * 1000), "elapsedMs": elapsed, "scheduledSec": offset,
            "run": runID, "mode": mode.rawValue, "condition": condition.rawValue, "stage": event,
            "code": code, "trial": trial, "receipt": receipt,
            "battery": device.batteryLevel, "thermal": ProcessInfo.processInfo.thermalState.rawValue
        ]
        history.append(row)
        if history.count > 3000 { history.removeFirst() }
        if code != "started" {
            let line = "\(elapsed / 1000)s  \(event)  \(code)  \(receipt.prefix(8))"
            recent = Array(([line] + recent).prefix(6))
        }
    }

    var report: ProbeReport {
        let object: [String: Any] = ["schema": 1, "app": "RelayProbe", "os": UIDevice.current.systemVersion, "events": history]
        return ProbeReport(data: (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])) ?? Data())
    }

    func phaseChanged(_ phase: ScenePhase) {
        if armed && phase == .active { start() }
        else if job != nil { record("scene", phase == .active ? "active" : phase == .background ? "background" : "inactive") }
    }

    func start() {
        guard job == nil else { return }
        armed = false
        guard let endpoint = try? Endpoint(host) else { status = "ホスト名またはIPを確認してください"; return }
        let wasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        runID = UUID().uuidString.lowercased()
        recent.removeAll()
        startTime = .now
        status = "試験中"
        job = Task {
            defer {
                UIApplication.shared.isIdleTimerDisabled = wasDisabled
                UIDevice.current.isBatteryMonitoringEnabled = false
                job = nil
            }
            await measure(endpoint)
        }
    }

    private func measure(_ endpoint: Endpoint) async {
        let session = freshSession(resourceTimeout: 1850)
        defer { session.invalidateAndCancel() }
        var socket: URLSessionWebSocketTask?
        defer { socket?.cancel(with: .normalClosure, reason: nil) }
        let schedule = mode.schedule
        var matches = 0
        var late = false
        var previous = Set<String>()
        record("run", "begin")
        for offset in schedule {
            let due = startTime.advanced(by: .seconds(offset))
            let trial = UUID().uuidString.lowercased()
            do {
                try await Task.sleep(until: due, clock: .continuous)
                try Task.checkCancellation()
                if due.duration(to: .now) > .seconds(2) {
                    late = true
                    record("timing", "late", at: offset)
                    if mode == .continuous { throw ProbeError.missedDeadline }
                }
                record("request", "started", at: offset, trial: trial)
                let data: Data
                switch mode {
                case .session, .checkpoints, .idle:
                    data = try await https(endpoint.url(trial))
                case .web:
                    data = try await WebProbe().run(endpoint.url(trial), trial: trial, ws: false)
                case .webSocket:
                    data = try await WebProbe().run(endpoint.websocket(), trial: trial, ws: true)
                case .tcp:
                    data = try await TCPProbe(endpoint, trial: trial).run()
                case .continuous:
                    if socket == nil {
                        socket = session.webSocketTask(with: try endpoint.websocket())
                        socket?.maximumMessageSize = 1024
                        socket?.resume()
                    }
                    guard let socket else { throw ProbeError.disconnected }
                    data = try await exchange(socket, trial)
                }
                try Task.checkCancellation()
                let receipt = try Answer.verify(data, trial: trial)
                guard previous.insert(receipt).inserted else { throw ProbeError.invalidResponse }
                matches += 1
                record("response", "match", at: offset, trial: trial, receipt: receipt)
                status = "応答一致 \(matches) / \(schedule.count)"
            } catch {
                let code = Task.isCancelled ? "cancelled" : (error as? ProbeError)?.rawValue ?? String((error as NSError).code)
                record("request", code, at: offset, trial: trial)
                status = Task.isCancelled ? "中止しました" : "通信失敗（\(code)）"
                if Task.isCancelled || mode != .checkpoints { return }
            }
        }
        let complete = matches == schedule.count && !late
        record("run", complete ? "matched" : "incomplete")
        status = "応答一致 \(matches) / \(schedule.count)" + (late ? "・計測遅延あり" : "")
    }

    private func exchange(_ socket: URLSessionWebSocketTask, _ trial: String) async throws -> Data {
        let timeout = Task {
            try await Task.sleep(for: .seconds(12))
            socket.cancel()
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            try await socket.send(.string(trial))
            guard case .string(let message) = try await socket.receive() else { throw ProbeError.invalidResponse }
            return Data(message.utf8)
        } onCancel: { socket.cancel() }
    }
}
