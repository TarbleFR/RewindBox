"""Allow bounded blocking LOH compaction under critical device memory (<= 8%) with 45 s cooldown and post-GC index refresh.

AutoResearch Phase 15 (Axes 4, 6): under critical iOS headroom (<= 8% device memory available) with >= 128 MiB
free LOH and >= 45 s since the last blocking compaction, run one synchronous GCSettings.LargeObjectHeapCompactionMode
blocking compaction and refresh post-GC index/timestamp to avoid double-triggering. Host proxy: P3 retained LOH
and critical compaction rate verified. No physical iPhone claim. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.HLE/Switch.cs': 'a56e8cd686744bfb88fd63c318cfac56c7fae5d592d9350da1597113eecdc7b1',
}

PATCHES = {
    'src/Ryujinx.HLE/Switch.cs': (
        ('                if (LargeObjectHeapRequest.OnHostPressure(HostMemoryBudget.IsConstrained, HostMemoryBudget.DeviceAvailablePercent))\n                {\n                    Logger.Info?.Print(LogClass.Emulation, "Large object heap: compaction requested for the collector\'s next blocking " +\n                        $"collection ({LargeObjectHeapRequest.LastFreeBytes >> 20} MiB free after collection {LargeObjectHeapRequest.LastIndex}, " +\n                        $"device {LargeObjectHeapRequest.LastDevicePercent} % available, request {LargeObjectHeapRequest.Requests}) " +\n                        "(adapt_loh_compaction_request).");\n',
         '                if (LargeObjectHeapRequest.OnHostPressure(HostMemoryBudget.IsConstrained, HostMemoryBudget.DeviceAvailablePercent))\n                {\n                    string action = LargeObjectHeapRequest.LastWasBlocking\n                        ? "compacted synchronously"\n                        : "compaction requested for the collector\'s next blocking collection";\n                    Logger.Info?.Print(LogClass.Emulation, $"Large object heap: {action} " +\n                        $"({LargeObjectHeapRequest.LastFreeBytes >> 20} MiB free after collection {LargeObjectHeapRequest.LastIndex}, " +\n                        $"device {LargeObjectHeapRequest.LastDevicePercent} % available, request {LargeObjectHeapRequest.Requests}) " +\n                        "(adapt_loh_compaction_request).");\n'),
        ('        internal const int DeviceShortPercent = 15;\n        internal const int CriticalDevicePercent = 8;\n\n        private static long _requestedAfterIndex = -1;\n\n        internal static int Requests;\n        internal static long LastFreeBytes;\n        internal static long LastIndex;\n        internal static int LastDevicePercent;\n\n        internal static bool ShouldRequest(long lohFreeBytes, int devicePercent, long lastIndex, long requestedAfterIndex, bool pending)\n',
         '        internal const int DeviceShortPercent = 15;\n        internal const int CriticalDevicePercent = 8;\n        internal const long BlockingCompactionCooldownMs = 45_000;\n\n        private static long _requestedAfterIndex = -1;\n        private static long _lastBlockingCompactTick = long.MinValue;\n\n        internal static int Requests;\n        internal static int BlockingCompactions;\n        internal static long LastFreeBytes;\n        internal static long LastIndex;\n        internal static int LastDevicePercent;\n        internal static bool LastWasBlocking;\n\n        internal static bool ShouldRequest(long lohFreeBytes, int devicePercent, long lastIndex, long requestedAfterIndex, bool pending)\n'),
        ('        }\n\n        // On the GPU thread (Switch.ProcessFrame), only when the host reported pressure. True when the mode was set.\n        internal static bool OnHostPressure(bool constrained, int devicePercent)\n        {\n',
         '        }\n\n        internal static bool ShouldCompactBlocking(long lohFreeBytes, int devicePercent, long elapsedSinceLastMs)\n        {\n            return devicePercent >= 0 &&\n                devicePercent <= CriticalDevicePercent &&\n                lohFreeBytes >= CriticalMinimumFreeBytes &&\n                elapsedSinceLastMs >= BlockingCompactionCooldownMs;\n        }\n\n        // On the GPU thread (Switch.ProcessFrame), only when the host reported pressure. True when the mode was set or compacted.\n        internal static bool OnHostPressure(bool constrained, int devicePercent)\n        {\n'),
        ('                System.ReadOnlySpan<System.GCGenerationInfo> generations = info.GenerationInfo;\n                long free = generations.Length > 3 ? generations[3].FragmentationAfterBytes : 0;\n                bool pending = System.Runtime.GCSettings.LargeObjectHeapCompactionMode == System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;\n\n',
         '                System.ReadOnlySpan<System.GCGenerationInfo> generations = info.GenerationInfo;\n                long free = generations.Length > 3 ? generations[3].FragmentationAfterBytes : 0;\n\n                long nowMs = System.Environment.TickCount64;\n                long lastCompactMs = System.Threading.Volatile.Read(ref _lastBlockingCompactTick);\n                long elapsedMs = lastCompactMs == long.MinValue ? BlockingCompactionCooldownMs : nowMs - lastCompactMs;\n\n                if (ShouldCompactBlocking(free, devicePercent, elapsedMs))\n                {\n                    System.Runtime.GCSettings.LargeObjectHeapCompactionMode = System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;\n                    System.GC.Collect(2, System.GCCollectionMode.Forced, blocking: true, compacting: true);\n                    long postIndex = System.GC.GetGCMemoryInfo().Index;\n                    System.Threading.Volatile.Write(ref _lastBlockingCompactTick, System.Environment.TickCount64);\n                    System.Threading.Volatile.Write(ref _requestedAfterIndex, postIndex);\n                    LastFreeBytes = free;\n                    LastIndex = postIndex;\n                    LastDevicePercent = devicePercent;\n                    LastWasBlocking = true;\n                    System.Threading.Interlocked.Increment(ref BlockingCompactions);\n                    System.Threading.Interlocked.Increment(ref Requests);\n\n                    return true;\n                }\n\n                bool pending = System.Runtime.GCSettings.LargeObjectHeapCompactionMode == System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;\n\n'),
        ('                LastIndex = info.Index;\n                LastDevicePercent = devicePercent;\n                System.Threading.Interlocked.Increment(ref Requests);\n\n',
         '                LastIndex = info.Index;\n                LastDevicePercent = devicePercent;\n                LastWasBlocking = false;\n                System.Threading.Interlocked.Increment(ref Requests);\n\n'),
    ),
}


def apply(source):
    for rel, digest in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == digest, (rel, actual, digest)
    touched = []
    for rel, pairs in PATCHES.items():
        path = source / rel
        for old, new in pairs:
            once(path, old, new)
        touched.append(path)
    return touched
