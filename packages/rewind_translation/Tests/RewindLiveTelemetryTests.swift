import Foundation
import XCTest
@testable import RewindTranslation

final class RewindLiveTelemetryTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("RBLiveTelemetryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    func testLeaseActivationIsolationAckAndStop() throws {
        let manager = RBLiveTelemetryLeaseManager(rootURL: tempRoot)
        manager.start(
            contextProvider: {
                RBLiveTelemetryLeaseManager.ActiveContextProvider(
                    activeEngine: "Azahar",
                    activeBackend: "metal",
                    activeTitleId: "0004000000164800",
                    generation: 3,
                    capabilities: ["metal_present", "signpost"],
                    droppedEvents: 0
                )
            },
            onStateChange: {}
        )
        defer { manager.stop() }

        XCTAssertFalse(manager.isCaptureActive(forEngine: "Azahar"))
        XCTAssertEqual(manager.diagnosticLevelInt(forEngine: "Azahar"), 0)

        let leasesDir = tempRoot
            .appendingPathComponent("System", isDirectory: true)
            .appendingPathComponent("LiveDebug", isDirectory: true)
            .appendingPathComponent("leases", isDirectory: true)
        let ackDir = tempRoot
            .appendingPathComponent("System", isDirectory: true)
            .appendingPathComponent("LiveDebug", isDirectory: true)
            .appendingPathComponent("ack", isDirectory: true)
        try FileManager.default.createDirectory(at: leasesDir, withIntermediateDirectories: true)

        let leaseA: [String: Any] = [
            "schema": "rewindbox.livedebug.lease.v1",
            "capture_id": "cap_azahar_1",
            "request_id": "req_a",
            "segment": 21,
            "broker": "test",
            "engine": "Azahar",
            "title_id": "0004000000164800",
            "diagnostic_level": "detailed",
            "ttl_seconds": 30,
            "seq": 1,
            "state": "active",
        ]
        let leaseB: [String: Any] = [
            "schema": "rewindbox.livedebug.lease.v1",
            "capture_id": "cap_rpcs3_2",
            "request_id": "req_b",
            "segment": 5,
            "broker": "test",
            "engine": "RPCS3",
            "title_id": "BLES01807",
            "diagnostic_level": "advanced",
            "ttl_seconds": 30,
            "seq": 1,
            "state": "active",
        ]
        try JSONSerialization.data(withJSONObject: leaseA).write(to: leasesDir.appendingPathComponent("cap_azahar_1.json"))
        try JSONSerialization.data(withJSONObject: leaseB).write(to: leasesDir.appendingPathComponent("cap_rpcs3_2.json"))

        manager.pollOnce()

        XCTAssertTrue(manager.isCaptureActive(forEngine: "Azahar"))
        XCTAssertEqual(manager.diagnosticLevelInt(forEngine: "Azahar"), 2)
        XCTAssertTrue(manager.isCaptureActive(forEngine: "RPCS3"))
        XCTAssertEqual(manager.diagnosticLevelInt(forEngine: "RPCS3"), 3)
        XCTAssertFalse(manager.isCaptureActive(forEngine: "Dolphin"))

        let ackData = try Data(contentsOf: ackDir.appendingPathComponent("cap_azahar_1.json"))
        let ack = try XCTUnwrap(JSONSerialization.jsonObject(with: ackData) as? [String: Any])
        XCTAssertEqual(ack["schema"] as? String, "rewindbox.livedebug.ack.v1")
        XCTAssertEqual(ack["status"] as? String, "active")
        XCTAssertEqual(ack["active_title_id"] as? String, "0004000000164800")

        // Remove Azahar lease -> stops only Azahar while RPCS3 remains active.
        try FileManager.default.removeItem(at: leasesDir.appendingPathComponent("cap_azahar_1.json"))
        manager.pollOnce()
        XCTAssertFalse(manager.isCaptureActive(forEngine: "Azahar"))
        XCTAssertTrue(manager.isCaptureActive(forEngine: "RPCS3"))

        let stoppedAckData = try Data(contentsOf: ackDir.appendingPathComponent("cap_azahar_1.json"))
        let stoppedAck = try XCTUnwrap(JSONSerialization.jsonObject(with: stoppedAckData) as? [String: Any])
        XCTAssertEqual(stoppedAck["status"] as? String, "stopped")
    }

    func testWriterBoundedQueueAccountsDroppedEventsAndWritesNDJSON() throws {
        let writer = RBLiveTelemetryWriter(rotationBytes: 64 * 1024)
        let logFile = tempRoot.appendingPathComponent("telemetry.jsonl")
        for i in 0..<700 {
            writer.enqueue(jsonObject: ["seq": i, "schema": "rewindbox.livedebug.v2"], toPath: logFile.path)
        }
        writer.flushSync(timeoutMs: 1000)

        let text = try String(contentsOf: logFile, encoding: .utf8)
        let lines = text.split(separator: "\n")
        XCTAssertGreaterThan(lines.count, 0)
        XCTAssertGreaterThan(writer.droppedEvents, 0)
    }

    func testAppHealthDeduplicatesMetricKitFingerprints() throws {
        let writer = RBLiveTelemetryWriter()
        let monitor = RBLiveAppHealthMonitor(writer: writer, rootURL: tempRoot)
        XCTAssertTrue(monitor.claimMetricKitFingerprint("crash|100|200|1|2|11"))
        XCTAssertFalse(monitor.claimMetricKitFingerprint("crash|100|200|1|2|11"))
        XCTAssertTrue(monitor.claimMetricKitFingerprint("crash|100|200|1|2|6"))
    }
}
