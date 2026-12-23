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
        let console: String
        var backend: String
        var titleId: String
        var titleName: String
        var journalPath: String
        var capabilities: [String]
        var sequence: UInt64
        var owner: String? = nil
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
            scopedContextProvider: { [weak self] lease in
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
                return self.currentLeaseAckContext(for: lease)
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
        diagnosticLevel(forEngine: engine) > 0
    }

    @objc public func diagnosticLevel(forEngine engine: String) -> Int {
        bootstrap()
        lock.lock()
        let state = sessions.values.filter { $0.engine == engine }.max { $0.generation < $1.generation }
        lock.unlock()
        return leaseManager.diagnosticLevelInt(forEngine: engine, titleId: state?.titleId, console: state?.console)
    }

    private func level(_ state: SessionState) -> Int {
        leaseManager.diagnosticLevelInt(forEngine: state.engine, titleId: state.titleId, console: state.console)
    }

    private func activeCapture(_ generation: UInt64) -> Bool {
        lock.lock()
        let state = sessions[generation]
        lock.unlock()
        guard let state else { return false }
        return level(state) > 0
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

        // Libretro journals are in <system>/Libretro/livedebug-telemetry.jsonl.
        // Native engines keep their distinct identifiers even when the PC
        // includes a console for the optional Libretro bridge.
        let directory = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent()
        let console = engine == "libretro" && directory.lastPathComponent == "Libretro"
            ? directory.deletingLastPathComponent().lastPathComponent : ""
        lock.lock()
        let gen = nextGeneration
        nextGeneration &+= 1
        if nextGeneration == 0 { nextGeneration = 1 }
        let state = SessionState(
            generation: gen,
            sessionId: UUID().uuidString,
            engine: engine,
            console: console,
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
        let diagnosticLevel = level(state)
        emitEvent(
            generation: gen,
            kind: "capture_context",
            payload: [
                "title_name": titleName ?? "",
                "capabilities": capabilities ?? [],
                "capture_active": diagnosticLevel > 0,
                "diagnostic_level": diagnosticLevel,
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
        let previousBackend = state.backend
        let previousTitle = state.titleId
        if let backend, !backend.isEmpty { state.backend = backend }
        if let titleId { state.titleId = titleId }
        if let titleName { state.titleName = titleName }
        if let capabilities { state.capabilities = capabilities }
        if previousTitle != state.titleId || previousBackend != state.backend {
            signposts.clear(generation: generation)
            metalObserver.clear(generation: generation)
        }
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
        let activeLease = leaseManager.primaryActiveLease(
            forEngine: state.engine, titleId: state.titleId, console: state.console)
        if state.owner != activeLease?.fileFingerprint {
            state.owner = activeLease?.fileFingerprint
            sessions[generation] = state
            signposts.clear(generation: generation)
            metalObserver.clear(generation: generation)
        }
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
        let active = activeCapture(generation)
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
        let active = activeCapture(generation)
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
        for state in activeSessions {
            let currentLevel = level(state)
            if currentLevel == 0 {
                lock.lock()
                sessions[state.generation]?.owner = nil
                signposts.clear(generation: state.generation)
                metalObserver.clear(generation: state.generation)
                lock.unlock()
                continue
            }
            emitEvent(
                generation: state.generation,
                kind: "capture_context",
                payload: [
                    "title_name": state.titleName,
                    "capabilities": state.capabilities,
                    "capture_active": true,
                    "diagnostic_level": currentLevel,
                    "reason": "lease_activated",
                ],
                unavailable: [],
                requireActiveLease: true
            )
        }
    }

    private func currentLeaseAckContext(for lease: RBLiveTelemetryLeaseManager.Lease) -> RBLiveTelemetryLeaseManager.ActiveContextProvider {
        lock.lock()
        let latest = sessions.values.filter {
            leaseManager.matches(lease, engine: $0.engine, titleId: $0.titleId, console: $0.console)
        }.max(by: { $0.generation < $1.generation })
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
