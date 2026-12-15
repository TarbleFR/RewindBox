import Foundation
import Metal
import QuartzCore

/// Non-blocking Metal command buffer and `CAMetalDrawable` presentation observer.
/// Uses `MTLCommandBuffer.addCompletedHandler` (`GPUStartTime`/`GPUEndTime`) and
/// `CAMetalDrawable.addPresentedHandler` (`presentedTime`) only when an active
/// LiveDebug capture requests detailed Metal timing — never calls `waitUntilCompleted`.
internal final class RBLiveMetalPresentationObserver: @unchecked Sendable {
    private static let maxSamples = 240

    private final class GenerationBucket: @unchecked Sendable {
        var gpuMs: [Double] = []
        var drawableWaitMs: [Double] = []
        var submitMs: [Double] = []
        var presentIntervalsMs: [Double] = []
        var lastPresentedTime: Double = 0
        var lastPresentWindowDurationS: Double = 0
        var firstPresentedTime: Double = 0
        var submittedCount: UInt64 = 0
        var gpuCompletedCount: UInt64 = 0
        var presentedCount: UInt64 = 0
        var duplicateCount: UInt64 = 0
        var interpolatedCount: UInt64 = 0
    }

    private let lock = NSLock()
    private var buckets: [UInt64: GenerationBucket] = [:]

    func observe(
        generation: UInt64,
        commandBuffer: any MTLCommandBuffer,
        drawable: (any CAMetalDrawable)?,
        drawableWaitMs: Double,
        submitMs: Double,
        duplicated: Bool,
        interpolated: Bool,
        captureActive: Bool
    ) {
        guard captureActive, generation != 0 else { return }

        lock.lock()
        let bucket = buckets[generation] ?? {
            let b = GenerationBucket()
            buckets[generation] = b
            return b
        }()
        bucket.submittedCount += 1
        if duplicated { bucket.duplicateCount += 1 }
        if interpolated { bucket.interpolatedCount += 1 }
        if drawableWaitMs >= 0 && drawableWaitMs.isFinite && bucket.drawableWaitMs.count < Self.maxSamples {
            bucket.drawableWaitMs.append(drawableWaitMs)
        }
        if submitMs >= 0 && submitMs.isFinite && bucket.submitMs.count < Self.maxSamples {
            bucket.submitMs.append(submitMs)
        }
        lock.unlock()

        commandBuffer.addCompletedHandler { [weak self] completed in
            guard let self else { return }
            let start = completed.gpuStartTime
            let end = completed.gpuEndTime
            guard start > 0, end >= start else { return }
            let ms = (end - start) * 1000.0
            guard ms.isFinite && ms >= 0 && ms < 10_000.0 else { return }
            self.lock.lock()
            if let b = self.buckets[generation] {
                b.gpuCompletedCount += 1
                if b.gpuMs.count < Self.maxSamples {
                    b.gpuMs.append(ms)
                }
            }
            self.lock.unlock()
        }

        if let drawable {
            #if !targetEnvironment(simulator)
            drawable.addPresentedHandler { [weak self] presentedDrawable in
                guard let self else { return }
                let ts = presentedDrawable.presentedTime
                guard ts > 0 && ts.isFinite else { return }
                self.lock.lock()
                if let b = self.buckets[generation] {
                    b.presentedCount += 1
                    if b.firstPresentedTime == 0 {
                        b.firstPresentedTime = ts
                    }
                    if b.lastPresentedTime > 0 && ts > b.lastPresentedTime {
                        let gapMs = (ts - b.lastPresentedTime) * 1000.0
                        if gapMs.isFinite && gapMs < 5000.0 && b.presentIntervalsMs.count < Self.maxSamples {
                            b.presentIntervalsMs.append(gapMs)
                        }
                        b.lastPresentWindowDurationS = ts - b.firstPresentedTime
                    }
                    b.lastPresentedTime = ts
                }
                self.lock.unlock()
            }
            #else
            _ = drawable
            #endif
        }
    }

    func drainSnapshot(generation: UInt64) -> [String: Any]? {
        lock.lock()
        guard let b = buckets[generation] else {
            lock.unlock()
            return nil
        }
        let hasAny = b.submittedCount > 0 || b.presentedCount > 0 || !b.gpuMs.isEmpty
        if !hasAny {
            lock.unlock()
            return nil
        }

        let gpu = b.gpuMs
        let wait = b.drawableWaitMs
        let submit = b.submitMs
        let intervals = b.presentIntervalsMs
        let submitted = b.submittedCount
        let completed = b.gpuCompletedCount
        let presented = b.presentedCount
        let duplicates = b.duplicateCount
        let interpolated = b.interpolatedCount
        let windowSpanS = b.lastPresentWindowDurationS

        b.gpuMs.removeAll(keepingCapacity: true)
        b.drawableWaitMs.removeAll(keepingCapacity: true)
        b.submitMs.removeAll(keepingCapacity: true)
        b.presentIntervalsMs.removeAll(keepingCapacity: true)
        b.firstPresentedTime = b.lastPresentedTime
        b.lastPresentWindowDurationS = 0
        b.submittedCount = 0
        b.gpuCompletedCount = 0
        b.presentedCount = 0
        b.duplicateCount = 0
        b.interpolatedCount = 0
        lock.unlock()

        let presentedFps: Double?
        if windowSpanS > 0.05 && presented > 1 {
            presentedFps = Double(presented - 1) / windowSpanS
        } else if !intervals.isEmpty {
            let meanGap = intervals.reduce(0.0, +) / Double(intervals.count)
            presentedFps = meanGap > 0 ? (1000.0 / meanGap) : nil
        } else {
            presentedFps = nil
        }

        var out: [String: Any] = [
            "submitted_frames": submitted,
            "gpu_completed_frames": completed,
            "presented_frames": presented,
            "duplicate_frames": duplicates,
            "interpolated_frames": interpolated,
            "gpu_time_valid": !gpu.isEmpty,
            "presented_time_valid": !intervals.isEmpty || presentedFps != nil,
        ]
        if let presentedFps {
            out["presented_fps"] = (presentedFps * 100.0).rounded() / 100.0
        }
        if let gpuStats = summarize(gpu) {
            out["gpu_ms"] = gpuStats
        }
        if let waitStats = summarize(wait) {
            out["drawable_wait_ms"] = waitStats
        }
        if let submitStats = summarize(submit) {
            out["submit_ms"] = submitStats
        }
        if let presStats = summarize(intervals) {
            out["present_interval_ms"] = presStats
        }
        return out
    }

    func clear(generation: UInt64) {
        lock.lock()
        buckets.removeValue(forKey: generation)
        lock.unlock()
    }

    private func summarize(_ values: [Double]) -> [String: Any]? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mean = values.reduce(0.0, +) / Double(values.count)
        let p50 = percentile(sorted, 0.50)
        let p95 = percentile(sorted, 0.95)
        let p99 = percentile(sorted, 0.99)
        let mx = sorted.last ?? 0.0
        return [
            "count": values.count,
            "mean": round3(mean),
            "p50": round3(p50),
            "p95": round3(p95),
            "p99": round3(p99),
            "max": round3(mx),
        ]
    }

    private func percentile(_ sorted: [Double], _ p: Double) -> Double {
        if sorted.isEmpty { return 0 }
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    private func round3(_ v: Double) -> Double {
        (v * 1000.0).rounded() / 1000.0
    }
}
