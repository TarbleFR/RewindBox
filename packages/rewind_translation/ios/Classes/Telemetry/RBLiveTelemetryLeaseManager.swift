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
///   request or incremented sequence is observed. A timestamp change is not a renewal.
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
        var console: String = ""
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
    // Both the watcher and explicit pollOnce() calls may initiate a scan.
    private let pollLock = NSLock()
    private var atStartup: Set<String>?
    private var lastRevision: [String: (identity: String, sequence: UInt64)] = [:]
    private let queue = DispatchQueue(label: "org.rewindbox.livedebug.lease", qos: .utility)
    private let leasesDir: URL
    private let ackDir: URL
    private var leases: [String: Lease] = [:]
    private var expiredAckTimestamps: [String: UInt64] = [:]
    private var timer: DispatchSourceTimer?
    private var dirSource: DispatchSourceFileSystemObject?
    private var foreground = true
    private var needsForegroundRefresh = false
    private var started = false
    private var contextCallback: (@Sendable (Lease) -> ActiveContextProvider)?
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
        start(scopedContextProvider: { _ in contextProvider() }, onStateChange: onStateChange)
    }

    func start(
        scopedContextProvider contextProvider: @escaping @Sendable (Lease) -> ActiveContextProvider,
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
        // A pre-existing file might be days old. Wait for the next renewal
        // instead of granting a new TTL after every app restart.
        pollLock.lock()
        atStartup = (try? FileManager.default.contentsOfDirectory(atPath: leasesDir.path)).map { Set($0) }
        lastRevision.removeAll()
        pollLock.unlock()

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
        leases.removeAll()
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
        if !isForeground { needsForegroundRefresh = true }
        foreground = isForeground
        lock.unlock()
        if isForeground {
            queue.async { [weak self] in
                self?.startTimerLockedOnQueue()
                self?.pollOnce()
            }
        } else {
            queue.async { [weak self] in
                guard let self else { return }
                self.timer?.cancel()
                self.timer = nil
                self.lock.lock()
                let onChange = self.onStateChangeCallback
                self.lock.unlock()
                // Discard the partial presentation window before suspension.
                onChange?()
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
        pollLock.lock()
        defer { pollLock.unlock() }
        lock.lock()
        let isForeground = started && foreground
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

        guard let files = try? fm.contentsOfDirectory(at: leasesDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { return }
        let names = Set(files.map { $0.lastPathComponent })
        if atStartup == nil { atStartup = names }
        atStartup?.formIntersection(names)
        lastRevision = lastRevision.filter { names.contains($0.key + ".json") }

        var seenIds = Set<String>()
        var updatedLeases: [String: Lease] = [:]
        var stoppedIds: [String: Lease] = [:]

        lock.lock()
        let previousLeases = leases
        lock.unlock()

        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = url.lastPathComponent
            guard name.hasSuffix(".json"), !name.hasSuffix(".tmp") else { continue }
            let attrs = try? url.resourceValues(forKeys: [.fileSizeKey])
            if let size = attrs?.fileSize, size <= 0 || size > Self.maxLeaseFileBytes { continue }
            guard let data = try? Data(contentsOf: url), data.count <= Self.maxLeaseFileBytes else { continue }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            guard let schema = json["schema"] as? String, schema == "rewindbox.livedebug.lease.v1" else { continue }

            let fallbackId = String(name.dropLast(5))
            let captureId = sanitizedId(json["capture_id"] as? String ?? fallbackId)
            guard !captureId.isEmpty, captureId == fallbackId else { continue }
            let requestId = sanitizedId(json["request_id"] as? String ?? "")
            let segment = (json["segment"] as? NSNumber)?.intValue ?? 0
            let broker = (json["broker"] as? String) ?? "unknown"
            guard let engine = json["engine"] as? String, !engine.isEmpty else { continue }
            let titleId = (json["title_id"] as? String) ?? ""
            let console = normalizedConsole(json["console"] as? String ?? "")
            let diagLevel = normalizedLevel(json["diagnostic_level"] as? String)
            guard let seq = json["seq"] as? UInt64, seq > 0 else { continue }
            let rawTtl = (json["ttl_seconds"] as? NSNumber)?.doubleValue ?? Self.defaultTtlSeconds
            let ttl = min(Self.maxTtlSeconds, max(Self.minTtlSeconds, rawTtl))
            let state = ((json["state"] as? String) ?? "active").lowercased()
            guard state == "active" || state == "stopped" || state == "expired" else { continue }
            let fingerprint = "\(captureId):\(requestId):\(segment):\(broker)"
            let prior = previousLeases[captureId]
            let revision = lastRevision[captureId]
            let sameRequest = revision?.identity == fingerprint
            let existingFile = atStartup?.remove(name) != nil
            if sameRequest && seq <= (revision?.sequence ?? 0) {
                // A stale or unchanged file must not revive an expired lease,
                // change its scope, or extend an existing deadline.
                guard let prior else { continue }
                seenIds.insert(captureId)
                if nowMono < prior.expiresMonoNs {
                    updatedLeases[captureId] = prior
                } else {
                    stoppedIds[captureId] = prior
                }
                continue
            }

            if state == "active", !existingFile, prior == nil,
               updatedLeases.count + previousLeases.keys.filter({ !seenIds.contains($0) }).count >= Self.maxLeases {
                // An over-capacity request needs a fresh renewal before admission.
                lastRevision[captureId] = (fingerprint, seq)
                continue
            }
            seenIds.insert(captureId)
            lastRevision[captureId] = (fingerprint, seq)

            if state == "stopped" || state == "expired" || existingFile {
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
                    state: state == "stopped" ? "stopped" : "expired",
                    fileFingerprint: fingerprint,
                    observedMonoNs: nowMono,
                    expiresMonoNs: nowMono
                )
                stoppedIds[captureId] = lease
                continue
            }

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
                state: "active",
                fileFingerprint: fingerprint,
                observedMonoNs: nowMono,
                expiresMonoNs: nowMono &+ UInt64(ttl * 1_000_000_000.0),
                console: console
            )
            updatedLeases[captureId] = lease
        }

        // Handle disappeared lease files as cleanly stopped.
        for (cid, old) in previousLeases where !seenIds.contains(cid) {
            if names.contains(cid + ".json") {
                // An AFC write can leave a zero-length or partial file during a
                // scan. Preserve only the prior scope and its original deadline.
                if nowMono < old.expiresMonoNs {
                    updatedLeases[cid] = old
                } else {
                    stoppedIds[cid] = old
                }
                continue
            }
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
        guard started && foreground else { lock.unlock(); return }
        let changed = needsForegroundRefresh || Set(previousLeases.keys) != Set(updatedLeases.keys)
            || previousLeases.contains { k, v in
                guard let nv = updatedLeases[k] else { return true }
                return nv.diagnosticLevel != v.diagnosticLevel || nv.engine != v.engine ||
                    nv.fileFingerprint != v.fileFingerprint || nv.titleId != v.titleId || nv.console != v.console
            }
        needsForegroundRefresh = false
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

        if let ctxProvider {
            for lease in updatedLeases.values {
                writeAck(for: lease, status: "active", nowMono: nowMono, ctx: ctxProvider(lease))
            }
            for lease in stoppedIds.values {
                let status = lease.state == "active" ? "expired" : lease.state
                writeAck(for: lease, status: status, nowMono: nowMono, ctx: ctxProvider(lease))
            }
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
            let current = self.foreground ? self.leases : [:]
            let ctxProvider = self.contextCallback
            self.lock.unlock()
            guard !current.isEmpty, let ctxProvider else { return }
            let nowMono = RBLiveTelemetryClock.continuousNs()
            for (_, lease) in current where lease.expiresMonoNs > nowMono {
                self.writeAck(for: lease, status: "active", nowMono: nowMono, ctx: ctxProvider(lease))
            }
        }
    }

    func isCaptureActive(forEngine engine: String) -> Bool {
        diagnosticLevelInt(forEngine: engine) > 0
    }

    /// Returns 0 (inactive), 1 (standard), 2 (detailed), or 3 (advanced).
    func diagnosticLevelInt(forEngine engine: String, titleId: String? = nil, console: String? = nil) -> Int {
        activeLeases(forEngine: engine, titleId: titleId, console: console)
            .reduce(0) { max($0, levelInt($1.diagnosticLevel)) }
    }

    func activeLeases(forEngine engine: String, titleId: String? = nil, console: String? = nil) -> [Lease] {
        let nowMono = RBLiveTelemetryClock.continuousNs()
        lock.lock()
        let snapshot = foreground ? leases : [:]
        lock.unlock()
        return snapshot.values.filter {
            $0.state == "active" && nowMono < $0.expiresMonoNs &&
                matches($0, engine: engine, titleId: titleId, console: console)
        }
    }

    func primaryActiveLease(forEngine engine: String, titleId: String? = nil, console: String? = nil) -> Lease? {
        // A periodic renewal must not steal a matching request from another session.
        func priority(_ lease: Lease) -> Int {
            let key = normalizedEngineKey(lease.engine)
            if key == "all" || key == "rewindbox" { return 0 }
            return 1 + (lease.titleId.isEmpty ? 0 : 2) + (engine == "libretro" && !lease.console.isEmpty ? 1 : 0)
        }
        return activeLeases(forEngine: engine, titleId: titleId, console: console).min {
            let a = priority($0), b = priority($1)
            return a == b ? $0.captureId < $1.captureId : a > b
        }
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
            "broker": lease.broker,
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

    func matches(_ lease: Lease, engine: String, titleId: String?, console: String?) -> Bool {
        let a = normalizedEngineKey(lease.engine)
        let b = normalizedEngineKey(engine)
        if b == "all" || b == "rewindbox" { return true } // App health aggregates all requests.
        if let titleId, !lease.titleId.isEmpty,
           titleId.caseInsensitiveCompare(lease.titleId) != .orderedSame { return false }
        if a == "all" || a == "rewindbox" { return true }
        if b == "libretro", let console {
            let wanted: String
            if !lease.console.isEmpty {
                wanted = lease.console
            } else {
                switch lease.engine.lowercased() {
                case "ppsspp": wanted = "psp"
                case "desmume": wanted = "nds"
                default: wanted = ""
                }
            }
            // A native Azahar/Beetle request can also name its Libretro alternative.
            if !wanted.isEmpty {
                return (a == "libretro" || (a == "azahar" && wanted == "3ds") ||
                        (a == "beetle_metal" && wanted == "ps1")) && wanted == normalizedConsole(console)
            }
        }
        return a == b
    }

    private func normalizedConsole(_ name: String) -> String {
        switch name.lowercased() {
        case "nintendo3ds", "n3ds": return "3ds"
        case "nintendods", "ds": return "nds"
        default: return name.lowercased()
        }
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
