import CryptoKit
import Foundation
#if os(iOS)
import UIKit
#endif
#if os(iOS) && canImport(MetricKit)
import MetricKit
#endif

/// Produces `/Documents/Diagnostics/System/Application/app-health.jsonl` matching
/// LiveDebug `app_context.py` (`HEALTH_KEYS`, `HEALTH_EVENTS`), and hosts a single
/// deduplicated `MXMetricManager` subscriber separating deferred system reports
/// from active gameplay frames (`deferred: true, attached_to_frame: false`).
internal final class RBLiveAppHealthMonitor: @unchecked Sendable {
    private static let idleSampleIntervalSeconds: TimeInterval = 5.0
    private static let activeCaptureSampleIntervalSeconds: TimeInterval = 5.0
    private static let maxSeenFingerprints = 128

    private let lock = NSLock()
    private let writer: RBLiveTelemetryWriter
    private let healthPath: String
    private let seenPath: String
    private let queue = DispatchQueue(label: "org.rewindbox.livedebug.health", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var started = false
    private var foreground = true
    private var lastThermalRaw = -1
    private var lastLowPower = false
    private var memoryWarningsCount: Int = 0
    private var seenFingerprints: [String] = []
    private var observers: [NSObjectProtocol] = []
    private var isDetailedCaptureActive: (@Sendable () -> Bool)?
    #if os(iOS) && canImport(MetricKit)
    private var metricSubscriber: MetricSubscriber?
    #endif

    init(writer: RBLiveTelemetryWriter, rootURL: URL = RBLiveTelemetryClock.diagnosticsRootURL()) {
        self.writer = writer
        let appDir = rootURL
            .appendingPathComponent("System", isDirectory: true)
            .appendingPathComponent("Application", isDirectory: true)
        let liveDir = rootURL
            .appendingPathComponent("System", isDirectory: true)
            .appendingPathComponent("LiveDebug", isDirectory: true)
        self.healthPath = appDir.appendingPathComponent("app-health.jsonl").path
        self.seenPath = liveDir.appendingPathComponent("metrickit-seen.json").path
        loadSeenFingerprints()
    }

    func start(detailedCaptureCheck: @escaping @Sendable () -> Bool) {
        lock.lock()
        if started {
            isDetailedCaptureActive = detailedCaptureCheck
            lock.unlock()
            return
        }
        started = true
        isDetailedCaptureActive = detailedCaptureCheck
        let initialThermal = ProcessInfo.processInfo.thermalState.rawValue
        let initialLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        lastThermalRaw = initialThermal
        lastLowPower = initialLowPower
        lock.unlock()

        registerObservers()
        emitHealthEvent("process_start")

        #if os(iOS) && canImport(MetricKit)
        let sub = MetricSubscriber(monitor: self)
        lock.lock()
        metricSubscriber = sub
        lock.unlock()
        MXMetricManager.shared.add(sub)
        let past = MXMetricManager.shared.pastDiagnosticPayloads
        if !past.isEmpty {
            sub.didReceive(past)
        }
        #endif

        scheduleSampleTimer()
    }

    func refreshSampleCadence() {
        scheduleSampleTimer()
    }

    func claimMetricKitFingerprint(_ fingerprint: String) -> Bool {
        let digest = sha256Hex(fingerprint)
        lock.lock()
        if seenFingerprints.contains(digest) {
            lock.unlock()
            return false
        }
        seenFingerprints.append(digest)
        if seenFingerprints.count > Self.maxSeenFingerprints {
            seenFingerprints.removeFirst(seenFingerprints.count - Self.maxSeenFingerprints)
        }
        let snapshot = seenFingerprints
        lock.unlock()
        persistSeenFingerprints(snapshot)
        return true
    }

    func emitHealthEvent(_ event: String, extra: [String: Any] = [:]) {
        let snap = RBLiveTelemetryClock.captureProcessSnapshot()
        lock.lock()
        let fg = foreground
        let warnings = memoryWarningsCount
        let detailedCheck = isDetailedCaptureActive
        lock.unlock()

        var record: [String: Any] = [
            "schema": 1,
            "scope": "rewindbox_process",
            "event": event,
            "timestamp": Date().timeIntervalSince1970,
            "emitted_utc": RBLiveTelemetryClock.isoUtcNow(),
            "device_monotonic_ns": snap.monotonicNs,
            "uptimeSeconds": snap.uptimeSeconds,
            "pid": RBLiveTelemetryClock.pid,
            "platform": RBLiveTelemetryClock.platformName,
            "isSimulator": RBLiveTelemetryClock.isSimulator,
            "build": RBLiveTelemetryClock.appBuild,
            "version": RBLiveTelemetryClock.appVersion,
            "thermalState": snap.thermalStateRaw,
            "lowPowerMode": snap.lowPowerMode,
            "foreground": fg,
            "processFootprintBytes": snap.footprintBytes,
            "processResidentBytes": snap.residentBytes,
            "processCompressedLedgerBytes": snap.compressedLedgerBytes,
            "processAvailableBytes": snap.availableBytes,
            "physicalMemoryBytes": RBLiveTelemetryClock.physicalMemoryBytes,
            "cpuUserUs": snap.cpuUserUs,
            "cpuSystemUs": snap.cpuSystemUs,
            "pageFaults": snap.pageFaults,
            "majorPageFaults": snap.majorPageFaults,
            "diskReadOperations": snap.diskReadOps,
            "diskWriteOperations": snap.diskWriteOps,
            "voluntaryContextSwitches": snap.voluntarySwitches,
            "involuntaryContextSwitches": snap.involuntarySwitches,
            "memoryWarnings": warnings,
            "droppedEvents": writer.droppedEvents,
            "capture_active": detailedCheck?() ?? false,
        ]
        for (k, v) in extra {
            record[k] = v
        }
        writer.enqueue(jsonObject: record, toPath: healthPath)
    }

    private func registerObservers() {
        let center = NotificationCenter.default
        var list: [NSObjectProtocol] = []

        list.append(center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            let raw = ProcessInfo.processInfo.thermalState.rawValue
            self.lock.lock()
            let changed = raw != self.lastThermalRaw
            self.lastThermalRaw = raw
            self.lock.unlock()
            if changed {
                self.queue.async { [weak self] in
                    self?.emitHealthEvent("thermal_change")
                }
            }
        })

        list.append(center.addObserver(forName: NSNotification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            let lp = ProcessInfo.processInfo.isLowPowerModeEnabled
            self.lock.lock()
            let changed = lp != self.lastLowPower
            self.lastLowPower = lp
            self.lock.unlock()
            if changed {
                self.queue.async { [weak self] in
                    self?.emitHealthEvent("power_change")
                }
            }
        })

        #if os(iOS)
        list.append(center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.memoryWarningsCount += 1
            self.lock.unlock()
            self.queue.async { [weak self] in
                self?.emitHealthEvent("memory_warning")
            }
        })

        list.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.foreground = true
            self.lock.unlock()
            self.emitHealthEvent("foreground")
            self.scheduleSampleTimer()
        })

        list.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.foreground = false
            self.lock.unlock()
            self.emitHealthEvent("background")
            self.writer.flushAsync()
            self.scheduleSampleTimer()
        })

        list.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.emitHealthEvent("active")
        })

        list.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { [weak self] _ in
            self?.emitHealthEvent("inactive")
        })

        list.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            self?.emitHealthEvent("will_terminate")
            self?.writer.flushSync(timeoutMs: 150)
        })
        #endif

        lock.lock()
        observers = list
        lock.unlock()
    }

    private func scheduleSampleTimer() {
        lock.lock()
        let fg = foreground
        let detailed = isDetailedCaptureActive?() ?? false
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            self.timer = nil
            if !fg { return }
            let interval = detailed ? Self.activeCaptureSampleIntervalSeconds : Self.idleSampleIntervalSeconds
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(
                deadline: .now() + .milliseconds(Int(interval * 1000)),
                repeating: .milliseconds(Int(interval * 1000)),
                leeway: .milliseconds(250)
            )
            t.setEventHandler { [weak self] in
                self?.emitHealthEvent("sample")
            }
            t.resume()
            self.timer = t
        }
    }

    private func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func loadSeenFingerprints() {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: seenPath)),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return
        }
        seenFingerprints = Array(arr.suffix(Self.maxSeenFingerprints))
    }

    private func persistSeenFingerprints(_ snapshot: [String]) {
        let url = URL(fileURLWithPath: seenPath)
        let dir = url.deletingLastPathComponent()
        queue.async {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONSerialization.data(withJSONObject: snapshot, options: []) {
                let tmp = url.path + ".tmp"
                if (try? data.write(to: URL(fileURLWithPath: tmp), options: [])) != nil {
                    _ = rename(tmp, url.path)
                }
            }
        }
    }

    #if os(iOS) && canImport(MetricKit)
    private final class MetricSubscriber: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
        private weak var monitor: RBLiveAppHealthMonitor?
        init(monitor: RBLiveAppHealthMonitor) {
            self.monitor = monitor
        }

        func didReceive(_ payloads: [MXMetricPayload]) {
            guard let monitor else { return }
            for payload in payloads {
                let begin = payload.timeStampBegin.timeIntervalSince1970
                let end = payload.timeStampEnd.timeIntervalSince1970
                var crashCount = 0
                var memoryLimit = 0
                var watchdogCount = 0
                var abnormalCount = 0
                if let exits = payload.applicationExitMetrics {
                    let f = exits.foregroundExitData
                    let b = exits.backgroundExitData
                    crashCount = f.cumulativeBadAccessExitCount + f.cumulativeIllegalInstructionExitCount
                    memoryLimit = f.cumulativeMemoryResourceLimitExitCount + b.cumulativeMemoryResourceLimitExitCount + b.cumulativeMemoryPressureExitCount
                    watchdogCount = f.cumulativeAppWatchdogExitCount + b.cumulativeAppWatchdogExitCount
                    abnormalCount = f.cumulativeAbnormalExitCount + b.cumulativeAbnormalExitCount
                }
                let peakBytes = UInt64(payload.memoryMetrics?.peakMemoryUsage.converted(to: .bytes).value ?? 0)
                let sig = "metric|\(Int64(begin))|\(Int64(end))|\(crashCount)|\(memoryLimit)|\(watchdogCount)|\(peakBytes)"
                guard monitor.claimMetricKitFingerprint(sig) else { continue }
                monitor.emitHealthEvent("metrickit_report", extra: [
                    "deferred": true,
                    "attached_to_frame": false,
                    "scope_detail": "deferred_system_report",
                    "reportBegin": begin,
                    "reportEnd": end,
                    "window_begin_utc": RBLiveTelemetryClock.isoUtc(from: payload.timeStampBegin),
                    "window_end_utc": RBLiveTelemetryClock.isoUtc(from: payload.timeStampEnd),
                    "crashCount": crashCount + abnormalCount,
                    "memoryLimitExits": memoryLimit,
                    "watchdogExits": watchdogCount,
                    "processFootprintBytes": peakBytes,
                ])
            }
        }

        func didReceive(_ payloads: [MXDiagnosticPayload]) {
            guard let monitor else { return }
            for payload in payloads {
                let begin = payload.timeStampBegin.timeIntervalSince1970
                let end = payload.timeStampEnd.timeIntervalSince1970
                let beginUtc = RBLiveTelemetryClock.isoUtc(from: payload.timeStampBegin)
                let endUtc = RBLiveTelemetryClock.isoUtc(from: payload.timeStampEnd)

                for crash in payload.crashDiagnostics ?? [] {
                    let exType = crash.exceptionType?.intValue ?? -1
                    let exCode = crash.exceptionCode?.int64Value ?? -1
                    let sigNum = crash.signal?.intValue ?? -1
                    let sig = "crash|\(Int64(begin))|\(Int64(end))|\(exType)|\(exCode)|\(sigNum)"
                    guard monitor.claimMetricKitFingerprint(sig) else { continue }
                    monitor.emitHealthEvent("metrickit_crash", extra: [
                        "deferred": true,
                        "attached_to_frame": false,
                        "scope_detail": "deferred_crash_diagnostic",
                        "reportBegin": begin,
                        "reportEnd": end,
                        "window_begin_utc": beginUtc,
                        "window_end_utc": endUtc,
                        "crashCount": 1,
                        "exceptionType": exType,
                        "exceptionCode": exCode,
                        "signal": sigNum,
                    ])
                }

                let hangs = payload.hangDiagnostics ?? []
                let cpuExceptions = payload.cpuExceptionDiagnostics ?? []
                if !hangs.isEmpty || !cpuExceptions.isEmpty {
                    let sig = "diag|\(Int64(begin))|\(Int64(end))|\(hangs.count)|\(cpuExceptions.count)"
                    guard monitor.claimMetricKitFingerprint(sig) else { continue }
                    let maxHangMs = hangs.map { $0.hangDuration.converted(to: .milliseconds).value }.max() ?? 0.0
                    monitor.emitHealthEvent("metrickit_report", extra: [
                        "deferred": true,
                        "attached_to_frame": false,
                        "scope_detail": "deferred_diagnostic_payload",
                        "reportBegin": begin,
                        "reportEnd": end,
                        "window_begin_utc": beginUtc,
                        "window_end_utc": endUtc,
                        "hangCount": hangs.count,
                        "cpuExceptionCount": cpuExceptions.count,
                        "maxHangMs": (maxHangMs * 10.0).rounded() / 10.0,
                    ])
                }
            }
        }
    }
    #endif
}
