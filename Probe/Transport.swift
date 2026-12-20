import Foundation
import Network
import WebKit

enum ProbeError: String, Error {
    case invalidHost, invalidResponse, timeout, disconnected, missedDeadline
}

struct Endpoint {
    let host: String
    let authority: String

    init(_ value: String) throws {
        let host = value.lowercased()
        guard host.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { throw ProbeError.invalidHost }
        if IPv6Address(host) != nil && !host.contains("%") {
            authority = "[\(host)]:8443"
        } else {
            guard IPv4Address(host) != nil ||
                    (host.utf8.count <= 253 && host.contains(".") &&
                     host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
                         $0.range(of: "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$", options: .regularExpression) != nil
                     }) else { throw ProbeError.invalidHost }
            authority = host + ":8443"
        }
        self.host = host
    }

    func url(_ trial: String) throws -> URL {
        guard let url = URL(string: "https://\(authority)/probe/\(trial)") else { throw ProbeError.invalidHost }
        return url
    }

    func websocket() throws -> URL {
        guard let url = URL(string: "wss://\(authority)/ws") else { throw ProbeError.invalidHost }
        return url
    }
}

struct Answer: Decodable {
    let trial: String
    let receipt: String

    static func verify(_ data: Data, trial: String) throws -> String {
        guard data.count < 1024, let answer = try? JSONDecoder().decode(Answer.self, from: data),
              answer.trial == trial, UUID(uuidString: answer.receipt) != nil, answer.receipt != trial
        else { throw ProbeError.invalidResponse }
        return answer.receipt
    }
}

func freshSession(resourceTimeout: TimeInterval = 15) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 12
    config.timeoutIntervalForResource = resourceTimeout
    return URLSession(configuration: config)
}

func https(_ url: URL) async throws -> Data {
    let session = freshSession()
    defer { session.invalidateAndCancel() }
    let (data, response) = try await session.data(from: url)
    guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url else {
        throw ProbeError.invalidResponse
    }
    return data
}

// All completion paths run on this connection's serial queue.
final class TCPProbe: @unchecked Sendable {
    private let queue = DispatchQueue(label: "RelayProbe.tcp")
    private let socket: NWConnection
    private let request: Data
    private var buffer = Data()
    private var completion: CheckedContinuation<Data, Error>?

    init(_ endpoint: Endpoint, trial: String) {
        socket = NWConnection(host: .init(endpoint.host), port: 8443, using: .tls)
        request = Data("GET /probe/\(trial) HTTP/1.1\r\nHost: \(endpoint.authority)\r\nConnection: close\r\n\r\n".utf8)
    }

    func run() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                if Task.isCancelled { finish(.failure(CancellationError())); return }
                socket.stateUpdateHandler = { [self] state in
                    switch state {
                    case .ready:
                        socket.send(content: request, completion: .contentProcessed { [self] error in
                            if let error { finish(.failure(error)) } else { receive() }
                        })
                    case .failed(let error): finish(.failure(error))
                    case .cancelled: finish(.failure(CancellationError()))
                    default: break
                    }
                }
                socket.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 15) { [weak self] in self?.finish(.failure(ProbeError.timeout)) }
            }
        } onCancel: { socket.cancel() }
    }

    private func finish(_ result: Result<Data,Error>) {
        let handler = completion
        completion = nil
        socket.stateUpdateHandler = nil
        socket.cancel()
        handler?.resume(with: result)
    }

    private func receive() {
        socket.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] data, _, done, error in
            if let error { finish(.failure(error)); return }
            if let data { buffer.append(data) }
            guard buffer.count < 16384 else { finish(.failure(ProbeError.invalidResponse)); return }
            if !done { receive(); return }
            guard buffer.starts(with: Data("HTTP/1.1 200 ".utf8)),
                  let range = buffer.range(of: Data("\r\n\r\n".utf8))
            else { finish(.failure(ProbeError.invalidResponse)); return }
            finish(.success(buffer.subdata(in: range.upperBound..<buffer.endIndex)))
        }
    }
}

@MainActor
final class WebProbe: NSObject, WKNavigationDelegate {
    private var completion: CheckedContinuation<Void, Error>?
    private let web: WKWebView

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        web = WKWebView(frame: .zero, configuration: config)
        super.init()
        web.navigationDelegate = self
    }

    func run(_ url: URL, trial: String, ws: Bool) async throws -> Data {
        let timer = Task {
            try await Task.sleep(for: .seconds(15))
            finish(.failure(ProbeError.timeout))
        }
        defer { timer.cancel(); web.stopLoading() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                completion = continuation
                if ws { web.loadHTMLString("<html></html>", baseURL: nil) }
                else { web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)) }
            }
        } onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } }
        let text: Any?
        if ws {
            text = try await web.callAsyncJavaScript("""
                return await new Promise((resolve, reject) => {
                  const socket = new WebSocket(endpoint);
                  const timer = setTimeout(() => { socket.close(); reject("timeout"); }, 12000);
                  socket.onopen = () => socket.send(trial);
                  socket.onmessage = event => { clearTimeout(timer); resolve(event.data); socket.close(); };
                  socket.onclose = () => { clearTimeout(timer); reject("closed"); };
                });
                """, arguments: ["endpoint": url.absoluteString, "trial": trial], in: nil, contentWorld: .defaultClient)
        } else {
            guard web.url == url else { throw ProbeError.invalidResponse }
            text = try await web.evaluateJavaScript("document.body.innerText")
        }
        guard let text = text as? String else { throw ProbeError.invalidResponse }
        return Data(text.utf8)
    }

    private func finish(_ result: Result<Void,Error>) {
        let handler = completion
        completion = nil
        handler?.resume(with: result)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }
}
