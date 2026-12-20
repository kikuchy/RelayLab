import XCTest
import Network
#if E1_ONLY
@testable import RelayLabE1
#else
import NetworkExtension
@testable import RelayLab
#endif

final class RelayLabTests: XCTestCase {
    override func tearDown() {
        rl_stop()
        super.tearDown()
    }

    func testInvalidInputNeverStarts() {
        for host in ["", "*.example", "a.example/other", "ok.example\0.invalid", "127.0.0.1"] {
            XCTAssertThrowsError(try Loopback.start(host: host, ip: "10.0.0.2", raw: false))
            XCTAssertFalse(rl_running())
        }
    }

    #if !E1_ONLY
    func testExactScopeAndRestart() throws {
        let manager = NERelayManager()
        let first = try Loopback.start(host: "Probe.Example", ip: "10.0.0.2", raw: true)
        try first.configure(manager)
        XCTAssertEqual(manager.matchFQDNs, ["probe.example"])
        XCTAssertNil(manager.matchDomains)
        XCTAssertTrue(manager.isEnabled && first.matches(manager))
        XCTAssertThrowsError(try Loopback.start(host: "other.example", ip: "10.0.0.2", raw: true))
        rl_stop()
        XCTAssertThrowsError(try first.configure(manager))
        let second = try Loopback.start(host: "probe.example", ip: "10.0.0.2", raw: true)
        XCTAssertNotEqual(first.identity, second.identity)
        XCTAssertTrue(first.token != second.token)
        XCTAssertFalse(second.matches(manager))
        try second.configure(manager)
        manager.matchDomains = ["example"]
        XCTAssertFalse(second.matches(manager))
    }
    #endif

    func testAppleExplicitRelayRejectsWrongPort() async throws {
        let relay = try Loopback.start(host: "probe.invalid", ip: "10.0.0.2", raw: false)
        let session = try relay.explicitSession()
        defer { session.invalidateAndCancel() }
        let index = Loopback.events().count
        do {
            _ = try await session.data(from: URL(string: "https://probe.invalid:8444/")!)
            XCTFail("unexpected response")
        } catch {
            let events = Loopback.events().dropFirst(index)
            XCTAssertTrue(events.contains { $0["code"] as? String == "403" }, "Apple client \((error as NSError).code), \(events)")
        }
    }

    func testAppleTLSAcceptsOnlyCurrentLeaf() throws {
        let old = try Loopback.start(host: "probe.example", ip: "10.0.0.2", raw: false)
        rl_stop()
        let fresh = try Loopback.start(host: "probe.example", ip: "10.0.0.2", raw: false)
        for relay in [old, fresh] {
            let connected = expectation(description: relay.token == old.token ? "reject stale" : "trust fresh")
            let socket = NWConnection(host: "127.0.0.1", port: 18443,
                                      using: NWParameters(tls: relay.tlsOptions()))
            socket.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    XCTAssertTrue(relay.token == fresh.token)
                case .failed(let error), .waiting(let error):
                    if case .tls = error {
                        XCTAssertTrue(relay.token == old.token, "TLS error \(error)")
                    } else { XCTFail("Other network failure \(error)") }
                default: return
                }
                connected.fulfill()
            }
            socket.start(queue: .global())
            if XCTWaiter.wait(for: [connected], timeout: 6) != .completed {
                XCTFail("Timeout \(connected.expectationDescription) \(socket.state) \(Loopback.events().suffix(5))")
            }
            socket.cancel()
        }
        let log = String(describing: Loopback.events())
        XCTAssertFalse(log.contains(fresh.token))
        XCTAssertFalse(log.contains(fresh.host))
    }
}

#if targetEnvironment(simulator) && E1_ONLY
extension RelayLabTests {
    func testMacCertificateIsBoundToItsHost() async throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "e1-origin", withExtension: "der"))
        let der = try Data(contentsOf: url)
        let leaf = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        var serverTrust: SecTrust?
        XCTAssertEqual(SecTrustCreateWithCertificates(leaf, SecPolicyCreateBasicX509(), &serverTrust), errSecSuccess)
        let trust = try XCTUnwrap(serverTrust)
        XCTAssertTrue(Loopback.verify(trust, host: Loopback.macHost, certificate: der))
        XCTAssertFalse(Loopback.verify(trust, host: "wrong.invalid", certificate: der))
    }

    @MainActor
    func testPersonalHTTPSAgainstMac() async throws {
        let lab = Lab()
        lab.ip = "127.0.0.1"
        await lab.perform(.start)
        XCTAssertNotNil(lab.relay)
        let index = Loopback.events().count
        await lab.perform(.probe)
        await lab.perform(.stop)
        let events = Loopback.events().dropFirst(index)
        let report = try XCTUnwrap(JSONSerialization.jsonObject(with: lab.report.data) as? [String: Any])
        let actions = try XCTUnwrap(report["actions"] as? [[String: Any]])
        XCTAssertEqual(report["app"] as? String, "RelayLabE1")
        XCTAssertTrue(actions.contains { $0["stage"] as? String == "explicit" && $0["code"] as? String == "match" },
                      "actions \(actions.compactMap { $0["code"] }), relay \(events)")
        XCTAssertTrue(events.contains { $0["stage"] as? String == "connect" && $0["code"] as? String == "200" })
        XCTAssertTrue(events.contains { $0["stage"] as? String == "transfer" &&
            ($0["up"] as? Int ?? 0) > 0 && ($0["down"] as? Int ?? 0) > 0 })
        XCTAssertFalse(rl_running())
    }
}
#elseif targetEnvironment(simulator)
extension RelayLabTests {
    func testNativeRelayTransfersNonce() throws {
        let serverParams = NWParameters.tcp
        serverParams.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 8443)
        let server = try NWListener(using: serverParams)
        defer { server.cancel() }
        let listening = expectation(description: "origin")
        let queue = DispatchQueue(label: "fixture")
        server.stateUpdateHandler = { state in
            if case .ready = state { listening.fulfill() }
        }
        let nonce = Data(UUID().uuidString.utf8)
        let answer = Data(UUID().uuidString.utf8)
        server.newConnectionHandler = { socket in
            socket.start(queue: queue)
            socket.receive(minimumIncompleteLength: nonce.count, maximumLength: nonce.count) { data, _, _, _ in
                guard data == nonce else { socket.cancel(); return }
                socket.send(content: answer, completion: .contentProcessed { _ in socket.cancel() })
            }
        }
        server.start(queue: queue)
        wait(for: [listening], timeout: 4)

        let relay = try Loopback.start(host: "probe.invalid", ip: "127.0.0.1", raw: false)
        let context = NWParameters.PrivacyContext(description: "relay-test")
        context.proxyConfigurations = [try relay.explicitProxy()]
        let params = NWParameters.tcp
        params.setPrivacyContext(context)
        let client = NWConnection(host: "probe.invalid", port: 8443, using: params)
        defer { client.cancel() }
        let connected = expectation(description: "native CONNECT")
        let index = Loopback.events().count
        client.start(queue: queue)
        client.send(content: nonce, completion: .contentProcessed { _ in })
        client.receive(minimumIncompleteLength: answer.count, maximumLength: answer.count) { data, _, _, _ in
            XCTAssertTrue(data == answer)
            connected.fulfill()
        }
        let result = XCTWaiter.wait(for: [connected], timeout: 8)
        let events = Loopback.events().dropFirst(index)
        XCTAssertTrue(result == .completed && events.contains { $0["code"] as? String == "200" }, "Stages \(events)")
    }
}
#endif

#if !E1_ONLY
private final class TestManager: NERelayManager, @unchecked Sendable {
    var saved: NERelayManager?
    var failLoad = false
    var writes = 0

    override func loadFromPreferences() async throws {
        if failLoad { throw LabError.readback }
        relays = saved?.relays
        matchFQDNs = saved?.matchFQDNs
        isEnabled = saved?.isEnabled ?? false
    }

    override func saveToPreferences() async throws {
        writes += 1
        let copy = NERelayManager()
        copy.relays = relays
        copy.matchFQDNs = matchFQDNs
        copy.isEnabled = isEnabled
        saved = copy
    }

    override func removeFromPreferences() async throws { saved = nil }
}

extension RelayLabTests {
    @MainActor
    func testRecoveryAfterFailedLoadAndRestart() async throws {
        let manager = TestManager()
        let lab = Lab(manager: manager)
        lab.host = "probe.example"
        lab.ip = "10.0.0.2"
        lab.raw = true
        await lab.perform(.start)
        manager.failLoad = true
        await lab.perform(.save)
        XCTAssertEqual(manager.writes, 0)
        manager.failLoad = false
        await lab.perform(.save)
        XCTAssertTrue(manager.saved?.isEnabled == true)
        await lab.perform(.stop)
        XCTAssertTrue(manager.saved?.isEnabled == true)
        await lab.perform(.disable)
        XCTAssertFalse(manager.saved?.isEnabled == true)
        await lab.perform(.remove)
        XCTAssertNil(manager.saved)
        XCTAssertEqual(lab.status, "構成なし")
        let report = try XCTUnwrap(String(data: lab.report.data, encoding: .utf8))
        XCTAssertFalse(report.contains(lab.host))
        XCTAssertFalse(report.contains(lab.ip))
    }
}
#endif
