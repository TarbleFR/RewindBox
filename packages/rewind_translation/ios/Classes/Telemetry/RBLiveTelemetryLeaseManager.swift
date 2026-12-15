import Foundation
#if os(iOS)
import UIKit
#endif

/// Manages bounded House Arrest / AFC telemetry leases written by LiveDebug PC under:
///   Documents/Diagnostics/System/LiveDebug/leases/<capture_id>.json
/// and publishes bounded atomic acknowledgments under:
///   Documents/Diagnostics/System/LiveDebug/ack/<capture_id>.json
///
/// Safety properties:
/// - Never trusts PC wall clock for expiry: TTL is anchored to iPhone monotonic time when a new
///   lease or incremented `seq` / file fingerprint is observed.
/// - Supports up to 8 isolated concurrent sessions without cross-contamination.
/// - Polling suspends cleanly in the background.
internal final class RBLiveTelemetryLeaseManager: @unchecked Sendable {
    struct Lease: Sendable {
        let captureId: String
        let requestId: String
        let segment: Int
        let broker: String
        let engine: String
        let titleId: String
        let diagnosticLevel: String // standard | detailed | advanced
        let seq: UInt64
        let ttlSeconds: Double
        let state: String // active | stopped
        let fileFingerprint: String
        let observedMonoNs: UInt64
        let expiresMonoNs: UInt64
    }

    struct ActiveContextProvider: Sendable {
        let activeEngine: String
        let activeBackend: String
        let activeTitleId: String
        let generation: UInt64
        let capabilities: [String]
        let droppedEvents: UInt64
    }

    private static let maxLeases = 8
    private static let maxLeaseFileBytes = 16 * 1024
    private static let minTtlSeconds = 10.0
    private static let maxTtlSeconds = 120.0
    private static let defaultTtlSeconds = 45.0
    private static let staleAckRetentionSeconds = 300.0

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "org.rewindbox.livedebug.lease", qos: .utility)
    private let leasesDir: URL
    private let ackDir: URL
    private var leases: [String: Lease] = [:]
    private var expiredAckTimestamps: [String: UInt64] = [:]
    private var timer: DispatchSourceTimer?
    private var dirSource: DispatchSourceFileSystemObject?
    private var foreground = true
    private var started = false
    private var contextCallback: (@Sendable () -> ActiveContextProvider)?
    private var onStateChangeCallback: (@Sendable () -> Void)?
    private var observerTokens: [NSObjectProtocol] = []

    init(rootURL: URL = RBLiveTelemetryClock.diagnosticsRootURL()) {
        let liveRoot = rootURL
            .appendingPathComponent("System", isDirectory: true)
            .appendingPathComponent("LiveDebug", isDirectory: true)
        self.leasesDir = liveRoot.appendingPathComponent("leases", isDirectory: true)
        self.ackDir = liveRoot.appendingPathComponent("ack", isDirectory: true)
    }

    deinit {
        stop()
    }

    func start(
        contextProvider: @escaping @Sendable () -> ActiveContextProvider,
        onStateChange: @escaping @Sendable () -> Void
    ) {
        lock.lock()
        if started {
            contextCallback = contextProvider
            onStateChangeCallback = onStateChange
            lock.unlock()
            return
        }
        started = true
        contextCallback = contextProvider
        onStateChangeCallback = onStateChange
        lock.unlock()

        try? FileManager.default.createDirectory(at: leasesDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: ackDir, withIntermediateDirectories: true)

        #if os(iOS)
        let center = NotificationCenter.default
        let bg = center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.setForeground(false)
        }
        let fg = center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.setForeground(true)
        }
        lock.lock()
        observerTokens = [bg, fg]
        lock.unlock()
        #endif

        queue.async { [weak self] in
            self?.setupWatcher()
            self?.pollOnce()
        }
    }

    func stop() {
        lock.lock()
        let tokens = observerTokens
        observerTokens.removeAll()
        started = false
        let t = timer
        let d = dirSource
        timer = nil
        dirSource = nil
        lock.unlock()
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        t?.cancel()
        d?.cancel()
    }

    private func setForeground(_ isForeground: Bool) {
        lock.lock()
        foreground = isForeground
        lock.unlock()
        if isForeground {
            queue.async { [weak self] in
                self?.startTimerLockedOnQueue()
                self?.pollOnce()
            }
        } else {
            queue.async { [weak self] in
                self?.timer?.cancel()
                self?.timer = nil
            }
        }
    }

    private func setupWatcher() {
        startTimerLockedOnQueue()
        let fd = open(leasesDir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: queue)
        src.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        src.setCancelHandler {
            close(fd)
        }
        src.resume()
        dirSource = src
    }

    private func startTimerLockedOnQueue() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2), leeway: .milliseconds(250))
        t.setEventHandler { [weak self] in
            self?.pollOnce()
        }
        t.resume()
        timer = t
    }

    /// Evaluates active leases synchronously (useful in unit tests and immediate triggers).
    func pollOnce() {
        lock.lock()
        let isForeground = foreground
        let ctxProvider = contextCallback
        let onChange = onStateChangeCallback
        lock.unlock()
        if !isForeground { return }

        let nowMono = RBLiveTelemetryClock.continuousNs()
        let fm = FileManager.default
        if !fm.fileExists(atPath: leasesDir.path) {
            try? fm.createDirectory(at: leasesDir, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: ackDir.path) {
            try? fm.createDirectory(at: ackDir, withIntermediateDirectories: true)
        }

        let files = (try? fm.contentsOfDirectory(at: leasesDir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey], options: [.skipsHiddenFiles])) ?? []

        var seenIds = Set<String>()
        var updatedLeases: [String: Lease] = [:]
        var stoppedIds: [String: Lease] = [:]

        lock.lock()
        let previousLeases = leases
        lock.unlock()

        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            guard name.hasSuffix(".json"), !name.hasSuffix(".tmp") else { continue }
            if updatedLeases.count >= Self.maxLeases { break }

            let attrs = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            if let size = attrs?.fileSize, size <= 0 || size > Self.maxLeaseFileBytes { continue }
            guard let data = try? Data(contentsOf: url), data.count <= Self.maxLeaseFileBytes else { continue }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            guard let schema = json["schema"] as? String, schema == "rewindbox.livedebug.lease.v1" else { continue }

            let fallbackId = String(name.dropLast(5))
            let captureId = sanitizedId(json["capture_id"] as? String ?? fallbackId)
            guard !captureId.isEmpty else { continue }
            let requestId = sanitizedId(json["request_id"] as? String ?? "")
            let segment = (json["segment"] as? NSNumber)?.intValue ?? 0
            let broker = (json["broker"] as? String) ?? "unknown"
            let engine = (json["engine"] as? String) ?? "RewindBox"
            let titleId = (json["title_id"] as? String) ?? ""
            let diagLevel = normalizedLevel(json["diagnostic_level"] as? String)
            let seq = (json["seq"] as? NSNumber)?.uint64Value ?? 0
            let rawTtl = (json["ttl_seconds"] as? NSNumber)?.doubleValue ?? Self.defaultTtlSeconds
            let ttl = min(Self.maxTtlSeconds, max(Self.minTtlSeconds, rawTtl))
            let state = ((json["state"] as? String) ?? "active").lowercased()
            let mtimeMs = Int64(((attrs?.contentModificationDate?.timeIntervalSince1970) ?? 0) * 1000)
            let fingerprint = "\(captureId):\(requestId):\(segment):\(seq):\(diagLevel):\(state):\(data.count):\(mtimeMs)"

            seenIds.insert(captureId)

            if state == "stopped" || state == "expired" {
                let lease = Lease(
                    captureId: captureId,
                    requestId: requestId,
                    segment: segment,
                    broker: broker,
                    engine: engine,
                    titleId: titleId,
                    diagnosticLevel: diagLevel,
                    seq: seq,
                    ttlSeconds: ttl,
                    state: "stopped",
                    fileFingerprint: fingerprint,
                    observedMonoNs: nowMono,
                    expiresMonoNs: nowMono
                )
                stoppedIds[captureId] = lease
                continue
            }

            let prior = previousLeases[captureId]
            let renewed = prior == nil
                || prior?.fileFingerprint != fingerprint
                || seq > (prior?.seq ?? 0)
                || prior?.requestId != requestId
                || prior?.segment != segment

            let obsMono = renewed ? nowMono : (prior?.observedMonoNs ?? nowMono)
            let expMono = renewed
                ? nowMono &+ UInt64(ttl * 1_000_000_000.0)
                : (prior?.expiresMonoNs ?? (nowMono &+ UInt64(ttl * 1_000_000_000.0)))

            let expired = nowMono >= expMono
            let lease = Lease(
                captureId: captureId,
                requestId: requestId,
                segment: segment,
                broker: broker,
                engine: engine,
                titleId: titleId,
                diagnosticLevel: diagLevel,
                seq: seq,
                ttlSeconds: ttl,
                state: expired ? "expired" : "active",
                fileFingerprint: fingerprint,
                observedMonoNs: obsMono,
                expiresMonoNs: expMono
            )
            if expired {
                stoppedIds[captureId] = lease
            } else {
                updatedLeases[captureId] = lease
            }
        }

        // Handle disappeared lease files as cleanly stopped.
        for (cid, old) in previousLeases where !seenIds.contains(cid) {
            stoppedIds[cid] = Lease(
                captureId: cid,
                requestId: old.requestId,
                segment: old.segment,
                broker: old.broker,
                engine: old.engine,
                titleId: old.titleId,
                diagnosticLevel: old.diagnosticLevel,
                seq: old.seq,
                ttlSeconds: old.ttlSeconds,
                state: "stopped",
                fileFingerprint: old.fileFingerprint,
                observedMonoNs: old.observedMonoNs,
                expiresMonoNs: nowMono
            )
        }

        lock.lock()
        let changed = Set(previousLeases.keys) != Set(updatedLeases.keys)
            || previousLeases.contains { k, v in
                guard let nv = updatedLeases[k] else { return true }
                return nv.diagnosticLevel != v.diagnosticLevel || nv.engine != v.engine || nv.requestId != v.requestId
            }
        leases = updatedLeases
        for (cid, _) in stoppedIds {
            if expiredAckTimestamps[cid] == nil {
                expiredAckTimestamps[cid] = nowMono
            }
        }
        for cid in updatedLeases.keys {
            expiredAckTimestamps.removeValue(forKey: cid)
        }
        lock.unlock()

        let ctx = ctxProvider?() ?? ActiveContextProvider(
            activeEngine: "RewindBox",
            activeBackend: "ui",
            activeTitleId: "",
            generation: 0,
            capabilities: [],
            droppedEvents: 0
        )

        for (_, lease) in updatedLeases {
            writeAck(for: lease, status: "active", nowMono: nowMono, ctx: ctx)
        }
        for (_, lease) in stoppedIds {
            writeAck(for: lease, status: lease.state, nowMono: nowMono, ctx: ctx)
        }
        pruneOldAcks(nowMono: nowMono)

        if changed {
            onChange?()
        }
    }

    func notifyContextChanged() {
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let current = self.leases
            let ctxProvider = self.contextCallback
            self.lock.unlock()
            if current.isEmpty { return }
            let nowMono = RBLiveTelemetryClock.continuousNs()
            let ctx = ctxProvider?() ?? ActiveContextProvider(
                activeEngine: "RewindBox",
                activeBackend: "ui",
                activeTitleId: "",
                generation: 0,
                capabilities: [],
                droppedEvents: 0
            )
            for (_, lease) in current {
                self.writeAck(for: lease, status: "active", nowMono: nowMono, ctx: ctx)
            }
        }
    }

    func isCaptureActive(forEngine engine: String) -> Bool {
        diagnosticLevelInt(forEngine: engine) > 0
    }

    /// Returns 0 (inactive), 1 (standard), 2 (detailed), or 3 (advanced).
    func diagnosticLevelInt(forEngine engine: String) -> Int {
        let nowMono = RBLiveTelemetryClock.continuousNs()
        lock.lock()
        let snapshot = leases.values.filter { $0.state == "active" && nowMono < $0.expiresMonoNs }
        lock.unlock()
        if snapshot.isEmpty { return 0 }

        var maxLevel = 0
        for lease in snapshot where matchesEngine(leaseEngine: lease.engine, queryEngine: engine) {
            maxLevel = max(maxLevel, levelInt(lease.diagnosticLevel))
        }
        return maxLevel
    }

    func activeLeases(forEngine engine: String) -> [Lease] {
        let nowMono = RBLiveTelemetryClock.continuousNs()
        lock.lock()
        let snapshot = leases.values.filter {
            $0.state == "active" && nowMono < $0.expiresMonoNs && matchesEngine(leaseEngine: $0.engine, queryEngine: engine)
        }
        lock.unlock()
        return Array(snapshot)
    }

    func primaryActiveLease(forEngine engine: String) -> Lease? {
        activeLeases(forEngine: engine).sorted {
            if $0.observedMonoNs != $1.observedMonoNs {
                return $0.observedMonoNs > $1.observedMonoNs
            }
            return $0.captureId < $1.captureId
        }.first
    }

    private func writeAck(for lease: Lease, status: String, nowMono: UInt64, ctx: ActiveContextProvider) {
        let remainingS: Double
        if status == "active" && lease.expiresMonoNs > nowMono {
            remainingS = Double(lease.expiresMonoNs - nowMono) / 1_000_000_000.0
        } else {
            remainingS = 0.0
        }
        let ack: [String: Any] = [
            "schema": "rewindbox.livedebug.ack.v1",
            "capture_id": lease.captureId,
            "request_id": lease.requestId,
            "segment": lease.segment,
            "seq": lease.seq,
            "status": status,
            "diagnostic_level": lease.diagnosticLevel,
            "pid": RBLiveTelemetryClock.pid,
            "platform": RBLiveTelemetryClock.platformName,
            "isSimulator": RBLiveTelemetryClock.isSimulator,
            "build": RBLiveTelemetryClock.appBuild,
            "app_version": RBLiveTelemetryClock.appVersion,
            "engine": lease.engine,
            "active_engine": ctx.activeEngine,
            "active_backend": ctx.activeBackend,
            "active_title_id": ctx.activeTitleId,
            "generation": ctx.generation,
            "device_monotonic_ns": nowMono,
            "emitted_utc": RBLiveTelemetryClock.isoUtcNow(),
            "expires_in_s": (remainingS * 10.0).rounded() / 10.0,
            "capabilities": ctx.capabilities,
            "dropped_events": ctx.droppedEvents,
        ]
        let path = ackDir.appendingPathComponent("\(lease.captureId).json").path
        RBLiveTelemetryWriter.writeAtomicJSON(ack, toPath: path)
    }

    private func pruneOldAcks(nowMono: UInt64) {
        let cutoffNs = UInt64(Self.staleAckRetentionSeconds * 1_000_000_000.0)
        var toDelete: [String] = []
        lock.lock()
        for (cid, ts) in expiredAckTimestamps {
            if nowMono >= ts && (nowMono - ts) > cutoffNs {
                toDelete.append(cid)
            }
        }
        for cid in toDelete {
            expiredAckTimestamps.removeValue(forKey: cid)
        }
        lock.unlock()

        let fm = FileManager.default
        for cid in toDelete {
            try? fm.removeItem(at: ackDir.appendingPathComponent("\(cid).json"))
        }
    }

    private func matchesEngine(leaseEngine: String, queryEngine: String) -> Bool {
        let a = normalizedEngineKey(leaseEngine)
        let b = normalizedEngineKey(queryEngine)
        if a == "all" || a == "rewindbox" || b == "all" || b == "rewindbox" {
            return true
        }
        return a == b
    }

    private func normalizedEngineKey(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        switch lower {
        case "s2arm": return "s2arm"
        case "melonx", "ryujinx": return "melonx"
        case "rpcs3": return "rpcs3"
        case "dolphin", "dolphinios": return "dolphin"
        case "azahar", "azaharmetal": return "azahar"
        case "beetle", "beetlemetal", "beetleps1", "mednafenpsx": return "beetle_metal"
        case "armsx2", "pcsx2": return "armsx2"
        case "xenia", "xenios": return "xenia"
        case "libretro", "ppsspp", "desmume", "mupen64plus", "n64": return "libretro"
        default: return lower
        }
    }

    private func normalizedLevel(_ raw: String?) -> String {
        switch (raw ?? "").lowercased() {
        case "advanced": return "advanced"
        case "detailed": return "detailed"
        default: return "standard"
        }
    }

    private func levelInt(_ level: String) -> Int {
        switch level {
        case "advanced": return 3
        case "detailed": return 2
        case "standard": return 1
        default: return 0
        }
    }

    private func sanitizedId(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.filter { allowed.contains($0) }
        return String(String.UnicodeScalarView(cleaned).prefix(64))
    }
}
