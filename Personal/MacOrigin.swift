import Foundation
import Network

extension Loopback {
    static let macHost = "probe.invalid"

    func macResponse(trial: String) async throws -> Data {
        guard host == Self.macHost, UUID(uuidString: trial) != nil,
              let url = Bundle.main.url(forResource: "e1-origin", withExtension: "der"),
              let certificate = try? Data(contentsOf: url) else { throw LabError.invalidIdentity }

        let tls = Self.pinnedTLS(host: Self.macHost, certificate: certificate)
        let context = NWParameters.PrivacyContext(description: "E1")
        context.proxyConfigurations = [try explicitProxy()]
        let parameters = NWParameters(tls: tls)
        parameters.setPrivacyContext(context)
        let connection = NWConnection(host: .init(Self.macHost), port: 8443, using: parameters)
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            connection.cancel()
        }
        defer { deadline.cancel(); connection.cancel() }
        connection.start(queue: .global())
        let request = "GET /probe/\(trial) HTTP/1.1\r\nHost: \(Self.macHost):8443\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
            if error != nil { connection.cancel() }
        })
        // The test origin closes after one small HTTP/1.1 response.
        let response: Data = try await withCheckedThrowingContinuation { result in
            connection.receive(minimumIncompleteLength: 16384, maximumLength: 16384) { data, _, done, error in
                if let error { result.resume(throwing: error) }
                else if let data, done { result.resume(returning: data) }
                else { result.resume(throwing: LabError.mismatch) }
            }
        }
        guard response.starts(with: Data("HTTP/1.1 200 ".utf8)),
              let split = response.range(of: Data("\r\n\r\n".utf8)) else { throw LabError.mismatch }
        return response.subdata(in: split.upperBound..<response.endIndex)
    }
}
