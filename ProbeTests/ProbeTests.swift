import XCTest
@testable import RelayProbe

final class ProbeTests: XCTestCase {
    func testEndpointAndTrialVerification() throws {
        let trial = UUID().uuidString.lowercased()
        let receipt = UUID().uuidString.lowercased()
        for invalid in ["", "user@host.test", "probe.example:8080", "example.test/x", "bad.example\n"] {
            XCTAssertThrowsError(try Endpoint(invalid))
        }
        XCTAssertEqual(try Endpoint("fd00::1").websocket().absoluteString, "wss://[fd00::1]:8443/ws")
        XCTAssertEqual(try Endpoint("example.test").url(trial).path, "/probe/\(trial)")
        let data = try JSONEncoder().encode(["trial":trial, "receipt":receipt])
        XCTAssertEqual(try Answer.verify(data, trial: trial), receipt)
        XCTAssertThrowsError(try Answer.verify(data, trial: UUID().uuidString))
        XCTAssertThrowsError(try Answer.verify(Data(), trial: trial))
    }

    @MainActor
    func testForegroundTimerAndCancel() async {
        XCTAssertEqual(Mode.checkpoints.schedule, [0, 30, 120, 300, 900, 1800])
        XCTAssertEqual(Mode.idle.schedule, [1800])
        XCTAssertEqual(Mode.continuous.schedule.count, 361)
        XCTAssertTrue(Set(Mode.seconds).isSubset(of: Mode.continuous.schedule))
        let probe = Experiment()
        probe.mode = .idle
        probe.host = "probe.invalid"
        probe.armed = true
        probe.phaseChanged(.background)
        XCTAssertNil(probe.job)
        probe.phaseChanged(.active)
        let running = probe.job
        XCTAssertNotNil(running)
        probe.start()
        XCTAssertEqual(running, probe.job)
        running?.cancel()
        await running?.value
        XCTAssertNil(probe.job)
        XCTAssertEqual(probe.status, "中止しました")
        let report = String(decoding: probe.report.data, as: UTF8.self)
        XCTAssertFalse(report.contains(probe.host))
        XCTAssertTrue(report.contains("cancelled"))
    }
}
