import Darwin
import Foundation

@_silgen_name("os_proc_available_memory")
private func rb_os_proc_available_memory() -> UInt

/// High-resolution monotonic clock, process metrics, and device metadata for LiveDebug telemetry.
/// All queries use public iOS/Darwin APIs without blocking rendering or emulation threads.
internal enum RBLiveTelemetryClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        if info.denom == 0 {
            info.numer = 1
            info.denom = 1
        }
        return info
    }()

    /// Continuous monotonic clock in nanoseconds (advances across sleep, strictly monotonic).
    static func continuousNs() -> UInt64 {
        let ticks = mach_continuous_time()
        return ticksToNanoseconds(ticks)
    }

    /// Active monotonic clock in nanoseconds (matches `ProcessInfo.systemUptime` basis).
    static func absoluteNs() -> UInt64 {
        let ticks = mach_absolute_time()
        return ticksToNanoseconds(ticks)
    }

    static func ticksToNanoseconds(_ ticks: UInt64) -> UInt64 {
        let tb = timebase
        if tb.numer == tb.denom || tb.denom == 0 {
            return ticks
        }
        let denom = UInt64(tb.denom)
        let wide = ticks.multipliedFullWidth(by: UInt64(tb.numer))
        if wide.high >= denom {
            return (ticks / denom) &* UInt64(tb.numer)
        }
        return denom.dividingFullWidth(wide).quotient
    }

    static func isoUtcNow() -> String {
        Date.now.formatted(
            Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        )
    }

    static func isoUtc(from date: Date) -> String {
        date.formatted(
            Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        )
    }

    static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    static var platformName: String {
        "ios"
    }

    static let pid: Int32 = ProcessInfo.processInfo.processIdentifier

    static let appBuild: String = {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return (raw?.isEmpty == false) ? raw! : "0"
    }()

    static let appVersion: String = {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return (raw?.isEmpty == false) ? raw! : "0.0.0"
    }()

    static let physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory

    struct ProcessSnapshot: Sendable {
        let monotonicNs: UInt64
        let uptimeSeconds: Double
        let footprintBytes: UInt64
        let residentBytes: UInt64
        let compressedLedgerBytes: UInt64
        let availableBytes: UInt64
        let cpuUserUs: UInt64
        let cpuSystemUs: UInt64
        let pageFaults: UInt64
        let majorPageFaults: UInt64
        let diskReadOps: UInt64
        let diskWriteOps: UInt64
        let voluntarySwitches: UInt64
        let involuntarySwitches: UInt64
        let thermalStateRaw: Int
        let thermalStateName: String
        let lowPowerMode: Bool
    }

    static func captureProcessSnapshot() -> ProcessSnapshot {
        let mono = continuousNs()
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        var footprint: UInt64 = 0
        var resident: UInt64 = 0
        var compressed: UInt64 = 0
        let kr = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &vmCount)
            }
        }
        if kr == KERN_SUCCESS {
            footprint = vmInfo.phys_footprint
            resident = vmInfo.resident_size
            compressed = UInt64(clamping: vmInfo.compressed)
        }

        var ru = rusage()
        var cpuUserUs: UInt64 = 0
        var cpuSystemUs: UInt64 = 0
        var pageFaults: UInt64 = 0
        var majFaults: UInt64 = 0
        var diskReads: UInt64 = 0
        var diskWrites: UInt64 = 0
        var nivcsw: UInt64 = 0
        var nvcsw: UInt64 = 0
        if getrusage(RUSAGE_SELF, &ru) == 0 {
            cpuUserUs = UInt64(max(0, ru.ru_utime.tv_sec)) &* 1_000_000 &+ UInt64(max(0, ru.ru_utime.tv_usec))
            cpuSystemUs = UInt64(max(0, ru.ru_stime.tv_sec)) &* 1_000_000 &+ UInt64(max(0, ru.ru_stime.tv_usec))
            majFaults = UInt64(max(0, ru.ru_majflt))
            pageFaults = UInt64(max(0, ru.ru_minflt)) &+ majFaults
            diskReads = UInt64(max(0, ru.ru_inblock))
            diskWrites = UInt64(max(0, ru.ru_oublock))
            nvcsw = UInt64(max(0, ru.ru_nvcsw))
            nivcsw = UInt64(max(0, ru.ru_nivcsw))
        }

        var eventsInfo = task_events_info_data_t()
        var eventsCount = mach_msg_type_number_t(MemoryLayout<task_events_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let evKr = withUnsafeMutablePointer(to: &eventsInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(eventsCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), intPtr, &eventsCount)
            }
        }
        if evKr == KERN_SUCCESS {
            if eventsInfo.faults > 0 {
                pageFaults = UInt64(eventsInfo.faults)
            }
            if eventsInfo.pageins > 0 {
                majFaults = max(majFaults, UInt64(eventsInfo.pageins))
            }
            if eventsInfo.csw >= 0 {
                voluntarySwitchesFallback(&nvcsw, eventsCsw: UInt64(eventsInfo.csw))
            }
        }

        let procInfo = ProcessInfo.processInfo
        let thermal = procInfo.thermalState
        let thermalName: String
        switch thermal {
        case .nominal: thermalName = "nominal"
        case .fair: thermalName = "fair"
        case .serious: thermalName = "serious"
        case .critical: thermalName = "critical"
        @unknown default: thermalName = "unknown"
        }

        let avail = UInt64(rb_os_proc_available_memory())

        return ProcessSnapshot(
            monotonicNs: mono,
            uptimeSeconds: procInfo.systemUptime,
            footprintBytes: footprint,
            residentBytes: resident,
            compressedLedgerBytes: compressed,
            availableBytes: avail,
            cpuUserUs: cpuUserUs,
            cpuSystemUs: cpuSystemUs,
            pageFaults: pageFaults,
            majorPageFaults: majFaults,
            diskReadOps: diskReads,
            diskWriteOps: diskWrites,
            voluntarySwitches: nvcsw,
            involuntarySwitches: nivcsw,
            thermalStateRaw: thermal.rawValue,
            thermalStateName: thermalName,
            lowPowerMode: procInfo.isLowPowerModeEnabled
        )
    }

    static func diagnosticsRootURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return docs.appendingPathComponent("Diagnostics", isDirectory: true)
    }
    private static func voluntarySwitchesFallback(_ nvcsw: inout UInt64, eventsCsw: UInt64) {
        if nvcsw == 0 {
            nvcsw = eventsCsw
        }
    }
}
