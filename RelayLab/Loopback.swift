import Foundation
import Network
#if !E1_ONLY
import NetworkExtension
#endif
import Security

enum LabError: String, Error {
    case invalidInput, invalidIdentity, notRunning, mismatch, readback, alreadyRunning
}

struct Loopback {
    let host: String
    let raw: Bool
    let identity: Data
    let token: String

    private init(host: String, raw: Bool, identity: Data, token: String) {
        self.host = host
        self.raw = raw
        self.identity = identity
        self.token = token
    }

    static let endpoint = URL(string: "https://127.0.0.1:18443")!
    var headers: [String: String] { ["X-RelayLab-Token": token] }

    private struct Startup: Decodable {
        let identity: [UInt8]?
        let error: String?
    }

    static func start(host: String, ip: String, raw: Bool) throws -> Loopback {
        let host = host.lowercased()
        guard !host.utf8.contains(0), !ip.utf8.contains(0) else { throw LabError.invalidInput }
        guard !rl_running() else { throw LabError.alreadyRunning }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw LabError.invalidIdentity
        }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        let result = rl_start(host, ip, token, raw)
        defer { rl_free(result) }
        let response = try JSONDecoder().decode(Startup.self, from: Data(String(cString: result).utf8))
        guard let key = response.identity else {
            if response.error == "invalid_target" { throw LabError.invalidInput }
            throw LabError.notRunning
        }
        return Loopback(host: host, raw: raw, identity: Data(key), token: token)
    }

    static func events() -> [[String: Any]] {
        let result = rl_events()
        defer { rl_free(result) }
        let data = Data(String(cString: result).utf8)
        return (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
    }

    #if !E1_ONLY
    func configure(_ manager: NERelayManager) throws {
        guard raw, rl_running(), !host.isEmpty, !identity.isEmpty else { throw LabError.notRunning }
        let hop = NERelay()
        hop.http2RelayURL = Self.endpoint
        hop.rawPublicKeys = [identity]
        hop.additionalHTTPHeaderFields = headers
        manager.localizedDescription = "RelayLab"
        manager.matchFQDNs = [host]
        manager.matchDomains = nil
        manager.relays = [hop]
        manager.isUIToggleEnabled = true
        manager.isEnabled = true
    }

    func matches(_ manager: NERelayManager) -> Bool {
        guard raw, manager.matchFQDNs == [host], manager.matchDomains == nil,
              manager.relays?.count == 1, let hop = manager.relays?.first else { return false }
        return hop.http2RelayURL == Self.endpoint && hop.http3RelayURL == nil
            && hop.rawPublicKeys == [identity] && hop.additionalHTTPHeaderFields == headers
    }
    #endif

    static func verify(_ trust: SecTrust, host: String, certificate: Data) -> Bool {
        guard let anchor = SecCertificateCreateWithData(nil, certificate as CFData),
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return false }
        return SecCertificateCopyData(leaf) as Data == certificate
    }

    static func pinnedTLS(host: String, certificate: Data) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_verify_block(options, { _, serverTrust, complete in
            let trust = sec_trust_copy_ref(serverTrust).takeRetainedValue()
            complete(verify(trust, host: host, certificate: certificate))
        }, .global())
        return tls
    }

    func tlsOptions() -> NWProtocolTLS.Options {
        let tls = Self.pinnedTLS(host: "127.0.0.1", certificate: identity)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "h2")
        return tls
    }

    func explicitProxy() throws -> ProxyConfiguration {
        guard !raw, rl_running() else { throw LabError.notRunning }
        let hop = ProxyConfiguration.RelayHop(http2RelayEndpoint: .url(Self.endpoint),
                                              tlsOptions: tlsOptions(), additionalHTTPHeaderFields: headers)
        var proxy = ProxyConfiguration(relayHops: [hop])
        proxy.allowFailover = false
        return proxy
    }

    func explicitSession() throws -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.proxyConfigurations = [try explicitProxy()]
        config.timeoutIntervalForResource = 15
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    private func responseData(trial: String) async throws -> Data {
        #if E1_ONLY
        if host == Self.macHost { return try await macResponse(trial: trial) }
        #endif
        let session = try explicitSession()
        defer { session.invalidateAndCancel() }
        guard let url = URL(string: "https://\(host):8443/probe/\(trial)") else { throw LabError.invalidInput }
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == url else { throw LabError.mismatch }
        return data
    }

    func explicitTest(trial: String) async throws -> String {
        let data = try await responseData(trial: trial)
        guard let result = try? JSONDecoder().decode([String: String].self, from: data),
              result["trial"] == trial, let receipt = result["receipt"], UUID(uuidString: receipt) != nil
        else { throw LabError.mismatch }
        return receipt
    }
}
