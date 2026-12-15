import Foundation
import Metal
import QuartzCore

/// Central iOS LiveDebug native telemetry coordinator (version `rewindbox.livedebug.v2`).
/// Connects lease management, `app-health.jsonl` + MetricKit, `OSSignposter` spans,
/// non-blocking Metal presentation stats, and bounded async NDJSON journals.
@objc(RBLiveTelemetryHub)
public final class RBLiveTelemetryHub: NSObject, @unchecked Sendable {
    @objc public static let shared = RBLiveTelemetryHub()
    public static let schemaVersion = "rewindbox.livedebug.v2"

    @objc public static func monotonicNs() -> UInt64 {
        RBLiveTelemetryClock.continuousNs()
    }

    private struct SessionState: Sendable {
        let generation: UInt64
        let sessionId: String
        let engine: String
        var backend: String
        var titleId: String
        var titleName: String
        var journalPath: String
        var capabilities: [String]
        var sequence: UInt64
    }

    private let lock = NSLock()
    private let writer = RBLiveTelemetryWriter()
    private let leaseManager: RBLiveTelemetryLeaseManager
    private let healthMonitor: RBLiveAppHealthMonitor
    private let signposts = RBLiveSignpostTracer()
    private let metalObserver = RBLiveMetalPresentationObserver()
    private let liveFeedPath: String
    private var bootstrapped = false
    private var nextGeneration: UInt64 = 1
    private var sessions: [UInt64: SessionState] = [:]

    private override init() {
        let root = RBLiveTelemetryClock.diagnosticsRootURL()
        self.leaseManager = RBLiveTelemetryLeaseManager(rootURL: root)
        self.healthMonitor = RBLiveAppHealthMonitor(writer: writer, rootURL: root)
        self.liveFeedPath = root
            .appendingPathComponent("System", isDirectory: true)
            .appendingPathComponent("LiveDebug", isDirectory: true)
            .appendingPathComponent("live-telemetry.jsonl")
            .path
        super.init()
    }

    @objc public func bootstrap() {
        lock.lock()
        if bootstrapped {
            lock.unlock()
            return
        }
        bootstrapped = true
        lock.unlock()

        leaseManager.start(
            contextProvider: { [weak self] in
                guard let self else {
                    return RBLiveTelemetryLeaseManager.ActiveContextProvider(
                        activeEngine: "RewindBox",
                        activeBackend: "ui",
                        activeTitleId: "",
                        generation: 0,
                        capabilities: [],
                        droppedEvents: 0
                    )
                }
                return self.currentLeaseAckContext()
            },
            onStateChange: { [weak self] in
                self?.healthMonitor.refreshSampleCadence()
                self?.emitCaptureContextForActiveLeases()
            }
        )

        healthMonitor.start { [weak self] in
            guard let self else { return false }
            return self.leaseManager.diagnosticLevelInt(forEngine: "RewindBox") >= 2
        }
    }

    @objc public func isCaptureActive(forEngine engine: String) -> Bool {
        bootstrap()
        return leaseManager.isCaptureActive(forEngine: engine)
    }

    @objc public func diagnosticLevel(forEngine engine: String) -> Int {
        bootstrap()
        return leaseManager.diagnosticLevelInt(forEngine: engine)
    }

    @objc public func claimMetricKitFingerprint(_ fingerprint: String) -> Bool {
        bootstrap()
        return healthMonitor.claimMetricKitFingerprint(fingerprint)
    }

    @objc public func beginSession(
        engine: String,
        backend: String,
        titleId: String?,
        titleName: String?,
        journalRelativePath: String?,
        capabilities: [String]?
    ) -> UInt64 {
        bootstrap()
        let root = RBLiveTelemetryClock.diagnosticsRootURL()
        let resolvedPath: String
        if let rel = journalRelativePath, !rel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = rel.hasPrefix("/") ? String(rel.dropFirst()) : rel
            resolvedPath = root.appendingPathComponent(trimmed).path
        } else {
            let safeEngine = engine.replacingOccurrences(of: " ", with: "")
            resolvedPath = root
                .appendingPathComponent(safeEngine, isDirectory: true)
                .appendingPathComponent("\(safeEngine)-telemetry.jsonl")
                .path
        }

        lock.lock()
        let gen = nextGeneration
        nextGeneration &+= 1
        if nextGeneration == 0 { nextGeneration = 1 }
        let state = SessionState(
            generation: gen,
            sessionId: UUID().uuidString,
            engine: engine,
            backend: backend,
            titleId: titleId ?? "",
            titleName: titleName ?? "",
            journalPath: resolvedPath,
            capabilities: capabilities ?? [],
            sequence: 0
        )
        sessions[gen] = state
        lock.unlock()

        leaseManager.notifyContextChanged()
        emitEvent(
            generation: gen,
            kind: "capture_context",
            payload: [
                "title_name": titleName ?? "",
                "capabilities": capabilities ?? [],
                "capture_active": leaseManager.isCaptureActive(forEngine: engine),
                "diagnostic_level": leaseManager.diagnosticLevelInt(forEngine: engine),
            ],
            unavailable: [],
            requireActiveLease: false
        )
        return gen
    }

    @objc public func updateContext(
        generation: UInt64,
        backend: String?,
        titleId: String?,
        titleName: String?,
        capabilities: [String]?
    ) {
        guard generation != 0 else { return }
        lock.lock()
        guard var state = sessions[generation] else {
            lock.unlock()
            return
        }
        if let backend, !backend.isEmpty { state.backend = backend }
        if let titleId { state.titleId = titleId }
        if let titleName { state.titleName = titleName }
        if let capabilities { state.capabilities = capabilities }
        sessions[generation] = state
        lock.unlock()

        leaseManager.notifyContextChanged()
    }

    @objc public func emitEventJSON(
        generation: UInt64,
        kind: String,
        payloadJson: String,
        unavailableCsv: String?
    ) {
        guard let data = payloadJson.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }
        let unavailable: [String]
        if let csv = unavailableCsv, !csv.isEmpty {
            unavailable = csv.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        } else {
            unavailable = []
        }
        emitEvent(
            generation: generation,
            kind: kind,
            payload: dict,
            unavailable: unavailable,
            requireActiveLease: kind != "capture_context" && kind != "session_end"
        )
    }

    public func emitEvent(
        generation: UInt64,
        kind: String,
        payload: [String: Any],
        unavailable: [String] = [],
        requireActiveLease: Bool = true
    ) {
        lock.lock()
        guard var state = sessions[generation] else {
            lock.unlock()
            return
        }
        let activeLease = leaseManager.primaryActiveLease(forEngine: state.engine)
        if requireActiveLease && activeLease == nil {
            lock.unlock()
            return
        }
        state.sequence &+= 1
        let seq = state.sequence
        sessions[generation] = state
        lock.unlock()

        var enrichedPayload = payload
        if let sp = signposts.drainPayload(generation: generation) {
            enrichedPayload["signposts"] = sp
        }
        if kind == "telemetry_window", enrichedPayload["metal_present"] == nil,
           let mp = metalObserver.drainSnapshot(generation: generation) {
            enrichedPayload["metal_present"] = mp
        }

        let envelope: [String: Any] = [
            "schema": Self.schemaVersion,
            "kind": kind,
            "emitted_utc": RBLiveTelemetryClock.isoUtcNow(),
            "device_monotonic_ns": RBLiveTelemetryClock.continuousNs(),
            "pid": RBLiveTelemetryClock.pid,
            "platform": RBLiveTelemetryClock.platformName,
            "isSimulator": RBLiveTelemetryClock.isSimulator,
            "build": RBLiveTelemetryClock.appBuild,
            "app_version": RBLiveTelemetryClock.appVersion,
            "engine": state.engine,
            "backend": state.backend,
            "title_id": state.titleId,
            "title_name": state.titleName,
            "session_id": state.sessionId,
            "generation": state.generation,
            "capture_id": activeLease?.captureId ?? "",
            "request_id": activeLease?.requestId ?? "",
            "segment": activeLease?.segment ?? 0,
            "sequence": seq,
            "dropped_events": writer.droppedEvents,
            "validity": "valid",
            "unavailable": unavailable,
            "payload": enrichedPayload,
        ]

        writer.enqueue(jsonObject: envelope, toPath: state.journalPath)
        if activeLease != nil {
            writer.enqueue(jsonObject: envelope, toPath: liveFeedPath)
        }
    }

    @objc public func recordSignpost(
        generation: UInt64,
        category: String,
        name: String,
        startMonoNs: UInt64,
        durationNs: UInt64,
        outcome: String?
    ) {
        let engineName: String
        lock.lock()
        engineName = sessions[generation]?.engine ?? ""
        lock.unlock()
        let active = !engineName.isEmpty && leaseManager.isCaptureActive(forEngine: engineName)
        signposts.record(
            generation: generation,
            category: category,
            name: name,
            startMonoNs: startMonoNs,
            durationNs: durationNs,
            outcome: outcome,
            captureActive: active
        )
    }

    @objc public func observeMetalCommandBuffer(
        generation: UInt64,
        commandBuffer: any MTLCommandBuffer,
        drawable: (any CAMetalDrawable)?,
        drawableWaitMs: Double,
        submitMs: Double,
        duplicated: Bool,
        interpolated: Bool
    ) {
        let engineName: String
        lock.lock()
        engineName = sessions[generation]?.engine ?? ""
        lock.unlock()
        let active = !engineName.isEmpty && leaseManager.isCaptureActive(forEngine: engineName)
        metalObserver.observe(
            generation: generation,
            commandBuffer: commandBuffer,
            drawable: drawable,
            drawableWaitMs: drawableWaitMs,
            submitMs: submitMs,
            duplicated: duplicated,
            interpolated: interpolated,
            captureActive: active
        )
    }

    @objc public func drainPresentationJSON(generation: UInt64) -> String? {
        guard let snap = metalObserver.drainSnapshot(generation: generation),
              JSONSerialization.isValidJSONObject(snap),
              let data = try? JSONSerialization.data(withJSONObject: snap, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    @objc public func endSession(generation: UInt64) {
        guard generation != 0 else { return }
        emitEvent(
            generation: generation,
            kind: "session_end",
            payload: [
                "dropped_events": writer.droppedEvents,
            ],
            unavailable: [],
            requireActiveLease: false
        )
        lock.lock()
        sessions.removeValue(forKey: generation)
        lock.unlock()
        signposts.clear(generation: generation)
        metalObserver.clear(generation: generation)
        writer.flushAsync()
        leaseManager.notifyContextChanged()
    }

    private func emitCaptureContextForActiveLeases() {
        lock.lock()
        let activeSessions = Array(sessions.values)
        lock.unlock()
        for state in activeSessions where leaseManager.isCaptureActive(forEngine: state.engine) {
            emitEvent(
                generation: state.generation,
                kind: "capture_context",
                payload: [
                    "title_name": state.titleName,
                    "capabilities": state.capabilities,
                    "capture_active": true,
                    "diagnostic_level": leaseManager.diagnosticLevelInt(forEngine: state.engine),
                    "reason": "lease_activated",
                ],
                unavailable: [],
                requireActiveLease: true
            )
        }
    }

    private func currentLeaseAckContext() -> RBLiveTelemetryLeaseManager.ActiveContextProvider {
        lock.lock()
        let latest = sessions.values.max(by: { $0.generation < $1.generation })
        lock.unlock()
        if let latest {
            return RBLiveTelemetryLeaseManager.ActiveContextProvider(
                activeEngine: latest.engine,
                activeBackend: latest.backend,
                activeTitleId: latest.titleId,
                generation: latest.generation,
                capabilities: latest.capabilities,
                droppedEvents: writer.droppedEvents
            )
        }
        return RBLiveTelemetryLeaseManager.ActiveContextProvider(
            activeEngine: "RewindBox",
            activeBackend: "ui",
            activeTitleId: "",
            generation: 0,
            capabilities: ["app_health", "metrickit", "signpost", "metal_present"],
            droppedEvents: writer.droppedEvents
        )
    }
}
