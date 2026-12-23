import Foundation
import OSLog

/// Emits native `OSSignposter` intervals/events for JIT, shaders, PSOs, transfers, waits,
/// and loads, AND aggregates structured spans in bounded memory for LiveDebug when capture
/// is active — without requiring Instruments or Xcode attached.
internal final class RBLiveSignpostTracer: @unchecked Sendable {
    private struct SpanAggregate {
        var count: Int = 0
        var totalMs: Double = 0
        var maxMs: Double = 0
        var lastDurationMs: Double = 0
        var lastStartMonoNs: UInt64 = 0
        var lastOutcome: String = "ok"
    }

    private struct SpanEventSample {
        let category: String
        let name: String
        let startMonoNs: UInt64
        let durationMs: Double
        let outcome: String
    }

    private static let maxAggregates = 64
    private static let maxRecentSpans = 48

    private let lock = NSLock()
    private let signposters: [String: OSSignposter]
    private var aggregatesByGeneration: [UInt64: [String: SpanAggregate]] = [:]
    private var recentSpansByGeneration: [UInt64: [SpanEventSample]] = [:]

    init() {
        let subsystem = "org.rewindbox.telemetry"
        var map: [String: OSSignposter] = [:]
        for cat in ["jit", "shader", "pso", "transfer", "wait", "load", "present", "frame"] {
            map[cat] = OSSignposter(subsystem: subsystem, category: cat)
        }
        self.signposters = map
    }

    func record(
        generation: UInt64,
        category: String,
        name: String,
        startMonoNs: UInt64,
        durationNs: UInt64,
        outcome: String?,
        captureActive: Bool
    ) {
        let cat = Self.normalizedCategory(category)
        let durMs = Double(durationNs) / 1_000_000.0

        // Lightweight OS signpost event (safe off main thread, zero string log noise).
        if let sp = signposters[cat] {
            let sid = sp.makeSignpostID()
            sp.emitEvent("rb_span", id: sid, "\(cat, privacy: .public).\(name, privacy: .public)")
        }

        guard captureActive, generation != 0 else { return }

        let safeOutcome = outcome?.isEmpty == false ? outcome! : "ok"
        let key = "\(cat)::\(name)"

        lock.lock()
        var genAgg = aggregatesByGeneration[generation] ?? [:]
        if genAgg[key] != nil || genAgg.count < Self.maxAggregates {
            var agg = genAgg[key] ?? SpanAggregate()
            agg.count += 1
            agg.totalMs += durMs
            agg.maxMs = max(agg.maxMs, durMs)
            agg.lastDurationMs = durMs
            agg.lastStartMonoNs = startMonoNs
            agg.lastOutcome = safeOutcome
            genAgg[key] = agg
            aggregatesByGeneration[generation] = genAgg
        }

        var recent = recentSpansByGeneration[generation] ?? []
        if recent.count < Self.maxRecentSpans {
            recent.append(SpanEventSample(
                category: cat,
                name: name,
                startMonoNs: startMonoNs,
                durationMs: durMs,
                outcome: safeOutcome
            ))
            recentSpansByGeneration[generation] = recent
        }
        lock.unlock()
    }

    /// Drains bounded signpost summaries & recent individual spans (for Perfetto / LiveDebug).
    func drainPayload(generation: UInt64) -> [String: Any]? {
        lock.lock()
        let agg = aggregatesByGeneration.removeValue(forKey: generation)
        let recent = recentSpansByGeneration.removeValue(forKey: generation)
        lock.unlock()

        guard (agg?.isEmpty == false) || (recent?.isEmpty == false) else {
            return nil
        }

        var summaries: [[String: Any]] = []
        if let agg {
            for (key, s) in agg.sorted(by: { $0.value.totalMs > $1.value.totalMs }) {
                let parts = key.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                let cat = parts.first.map(String.init) ?? "other"
                let name = parts.count >= 3 ? String(parts[2]) : key
                summaries.append([
                    "category": cat,
                    "name": name,
                    "count": s.count,
                    "total_ms": (s.totalMs * 1000.0).rounded() / 1000.0,
                    "max_ms": (s.maxMs * 1000.0).rounded() / 1000.0,
                    "last_ms": (s.lastDurationMs * 1000.0).rounded() / 1000.0,
                    "outcome": s.lastOutcome,
                ])
            }
        }

        var spans: [[String: Any]] = []
        if let recent {
            spans.reserveCapacity(recent.count)
            for item in recent {
                spans.append([
                    "category": item.category,
                    "name": item.name,
                    "start_mono_ns": item.startMonoNs,
                    "duration_ms": (item.durationMs * 1000.0).rounded() / 1000.0,
                    "outcome": item.outcome,
                ])
            }
        }

        return [
            "summaries": summaries,
            "spans": spans,
        ]
    }

    func clear(generation: UInt64) {
        lock.lock()
        aggregatesByGeneration.removeValue(forKey: generation)
        recentSpansByGeneration.removeValue(forKey: generation)
        lock.unlock()
    }

    private static func normalizedCategory(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "jit", "shader", "pso", "transfer", "wait", "load", "present", "frame":
            return lower
        default:
            return "load"
        }
    }
}
