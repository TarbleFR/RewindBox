import Darwin
import Foundation

/// Bounded, privacy-safe numeric telemetry journal for LiveDebug validation.
/// Writes strictly numeric timing/cache/thermal/RAM summaries under:
/// `Documents/Diagnostics/System/Translation/rewind_translation_live.log`
///
/// PRIVACY INVARIANT: Never logs recognized game text, translated text, or frame screenshots.
public final class RBTranslationMetricsJournal: @unchecked Sendable {
    private let lock = NSLock()
    private let engineId: String
    private let logURL: URL
    private let maxBytes: Int = 256 * 1024
    private let maxSamples: Int = 120

    private var framesEvaluated: Int = 0
    private var framesSkippedUnchanged: Int = 0
    private var framesDroppedQueue: Int = 0
    private var totalOCRPasses: Int = 0
    private var totalTranslationBatches: Int = 0
    private var ocrSamplesMs: [Double] = []
    private var translationSamplesMs: [Double] = []
    private var endToEndSamplesMs: [Double] = []
    private var cacheHits: Int = 0
    private var cacheMisses: Int = 0
    private var regionsRejectedHUD: Int = 0
    private var regionsRejectedLowQuality: Int = 0
    private var regionsMerged: Int = 0
    private var menuItemsSeparated: Int = 0
    private var regionsLocked: Int = 0
    private var localizedROIPasses: Int = 0
    private var uncertainRetries: Int = 0
    private var stableSourceTranslationChanges: Int = 0
    private var lastCadenceMs: Int = 450
    private var lastEnabled: Bool = false
    private var lastContinuous: Bool = true
    private var lastOfflineReady: Bool = false
    private var lastFlushUptime: TimeInterval = 0

    public init(engineId: String, logURL: URL? = nil) {
        self.engineId = Self.sanitizeIdentifier(engineId)
        self.logURL = logURL ?? Self.defaultLogURL()
    }

    public static func defaultLogURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return docs
            .appendingPathComponent("Diagnostics", isDirectory: true)
            .appendingPathComponent("System", isDirectory: true)
            .appendingPathComponent("Translation", isDirectory: true)
            .appendingPathComponent("rewind_translation_live.log", isDirectory: false)
    }

    private static func sanitizeIdentifier(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = value.unicodeScalars.filter { allowed.contains($0) }
        let result = String(String.UnicodeScalarView(cleaned))
        return result.isEmpty ? "unknown" : result
    }

    public func updateMode(enabled: Bool, continuousMode: Bool, cadenceMs: Int, offlineReady: Bool) {
        lock.withLock {
            lastEnabled = enabled
            lastContinuous = continuousMode
            lastCadenceMs = cadenceMs
            lastOfflineReady = offlineReady
        }
    }

    public func recordFrameSkippedUnchanged() {
        lock.withLock {
            framesEvaluated += 1
            framesSkippedUnchanged += 1
        }
        maybeFlushPeriodic()
    }

    public func recordFrameDroppedQueue() {
        lock.withLock {
            framesDroppedQueue += 1
        }
    }

    public func recordRegionDiagnostics(
        rejectedHUD: Int = 0,
        rejectedLowQuality: Int = 0,
        merged: Int = 0,
        menuSeparated: Int = 0,
        locked: Int = 0,
        localizedROI: Int = 0,
        uncertainRetry: Int = 0,
        stableTranslationChanges: Int = 0
    ) {
        lock.withLock {
            regionsRejectedHUD += max(0, rejectedHUD)
            regionsRejectedLowQuality += max(0, rejectedLowQuality)
            regionsMerged += max(0, merged)
            menuItemsSeparated += max(0, menuSeparated)
            regionsLocked += max(0, locked)
            localizedROIPasses += max(0, localizedROI)
            uncertainRetries += max(0, uncertainRetry)
            stableSourceTranslationChanges += max(0, stableTranslationChanges)
        }
    }

    public func recordPipelinePass(
        ocrMs: Double,
        translationMs: Double?,
        endToEndMs: Double,
        hits: Int,
        misses: Int
    ) {
        lock.withLock {
            framesEvaluated += 1
            totalOCRPasses += 1
            appendBounded(&ocrSamplesMs, value: max(0, ocrMs))
            if let translationMs {
                totalTranslationBatches += 1
                appendBounded(&translationSamplesMs, value: max(0, translationMs))
            }
            appendBounded(&endToEndSamplesMs, value: max(0, endToEndMs))
            cacheHits += max(0, hits)
            cacheMisses += max(0, misses)
        }
        maybeFlushPeriodic()
    }

    public func snapshot() -> RBTranslationMetricsSnapshot {
        let thermal = Self.thermalLabel(ProcessInfo.processInfo.thermalState)
        let rssMB = Self.currentResidentMemoryMB()
        return lock.withLock {
            let totalLookups = cacheHits + cacheMisses
            let hitRate = totalLookups > 0 ? (Double(cacheHits) / Double(totalLookups)) * 100.0 : 0.0
            return RBTranslationMetricsSnapshot(
                engineId: engineId,
                enabled: lastEnabled,
                continuousMode: lastContinuous,
                cadenceIntervalMs: lastCadenceMs,
                framesEvaluated: framesEvaluated,
                framesSkippedUnchanged: framesSkippedUnchanged,
                framesDroppedQueue: framesDroppedQueue,
                ocrPasses: totalOCRPasses,
                ocrP50Ms: Self.percentile(ocrSamplesMs, 0.50),
                ocrP95Ms: Self.percentile(ocrSamplesMs, 0.95),
                translationBatches: totalTranslationBatches,
                translationP50Ms: Self.percentile(translationSamplesMs, 0.50),
                translationP95Ms: Self.percentile(translationSamplesMs, 0.95),
                endToEndP50Ms: Self.percentile(endToEndSamplesMs, 0.50),
                endToEndP95Ms: Self.percentile(endToEndSamplesMs, 0.95),
                cacheHits: cacheHits,
                cacheMisses: cacheMisses,
                cacheHitRatePercent: hitRate,
                thermalState: thermal,
                residentMemoryMB: rssMB,
                offlineReady: lastOfflineReady,
                regionsRejectedHUD: regionsRejectedHUD,
                regionsRejectedLowQuality: regionsRejectedLowQuality,
                regionsMerged: regionsMerged,
                menuItemsSeparated: menuItemsSeparated,
                regionsLocked: regionsLocked,
                localizedROIPasses: localizedROIPasses,
                uncertainRetries: uncertainRetries,
                stableSourceTranslationChanges: stableSourceTranslationChanges
            )
        }
    }

    public func flushNow(reason: String = "summary") {
        let snap = snapshot()
        // Never create log files when translation was never enabled or evaluated.
        guard snap.enabled || snap.framesEvaluated > 0 else { return }
        let line = Self.formatSummaryLine(snap, reason: reason)
        writeLine(line)
        lock.withLock {
            lastFlushUptime = ProcessInfo.processInfo.systemUptime
        }
    }

    public static func formatSummaryLine(_ snap: RBTranslationMetricsSnapshot, reason: String) -> String {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let safeReason = sanitizeIdentifier(reason)
        return String(
            format: "%@ event=rewind_translation_%@ engine=%@ enabled=%d mode=%@ cadence_ms=%d evaluated=%d skipped=%d dropped=%d ocr_passes=%d ocr_p50_ms=%.1f ocr_p95_ms=%.1f tr_batches=%d tr_p50_ms=%.1f tr_p95_ms=%.1f e2e_p50_ms=%.1f e2e_p95_ms=%.1f cache_hits=%d cache_misses=%d cache_hit_pct=%.1f rej_hud=%d rej_lowq=%d merged=%d menu_sep=%d locked=%d roi_passes=%d retries=%d stable_drift=%d thermal=%@ rss_mb=%.1f offline_ready=%d\n",
            timestamp,
            safeReason,
            snap.engineId,
            snap.enabled ? 1 : 0,
            snap.continuousMode ? "continuous" : "manual",
            snap.cadenceIntervalMs,
            snap.framesEvaluated,
            snap.framesSkippedUnchanged,
            snap.framesDroppedQueue,
            snap.ocrPasses,
            snap.ocrP50Ms,
            snap.ocrP95Ms,
            snap.translationBatches,
            snap.translationP50Ms,
            snap.translationP95Ms,
            snap.endToEndP50Ms,
            snap.endToEndP95Ms,
            snap.cacheHits,
            snap.cacheMisses,
            snap.cacheHitRatePercent,
            snap.regionsRejectedHUD,
            snap.regionsRejectedLowQuality,
            snap.regionsMerged,
            snap.menuItemsSeparated,
            snap.regionsLocked,
            snap.localizedROIPasses,
            snap.uncertainRetries,
            snap.stableSourceTranslationChanges,
            snap.thermalState,
            snap.residentMemoryMB,
            snap.offlineReady ? 1 : 0
        )
    }

    private func maybeFlushPeriodic() {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldFlush = lock.withLock { () -> Bool in
            guard now - lastFlushUptime >= 5.0 else { return false }
            lastFlushUptime = now
            return true
        }
        if shouldFlush {
            flushNow(reason: "periodic")
        }
    }

    private func appendBounded(_ array: inout [Double], value: Double) {
        if array.count >= maxSamples {
            array.removeFirst(array.count - maxSamples + 1)
        }
        array.append(value)
    }

    private func writeLine(_ line: String) {
        guard let data = line.data(using: .utf8) else { return }
        lock.withLock {
            let fm = FileManager.default
            let dir = logURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

            if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
               let size = attrs[.size] as? Int,
               size + data.count > maxBytes
            {
                let oldURL = logURL.appendingPathExtension("old")
                try? fm.removeItem(at: oldURL)
                try? fm.moveItem(at: logURL, to: oldURL)
            }

            if fm.fileExists(atPath: logURL.path),
               let handle = try? FileHandle(forWritingTo: logURL)
            {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logURL, options: .atomic)
            }
        }
    }

    public static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        let clamped = min(max(p, 0.0), 1.0)
        let index = Int((Double(sorted.count - 1) * clamped).rounded())
        return sorted[min(max(index, 0), sorted.count - 1)]
    }

    public static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    public static func currentResidentMemoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0.0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
}
