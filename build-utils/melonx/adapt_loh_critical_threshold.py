"""Lower Switch.LargeObjectHeapRequest threshold to 128 MiB only under critical device memory (<= 8%).

AutoResearch Phase 14 (Exp 5; Axes 4, 6, 8): preserve the 256 MiB threshold under mild pressure while
allowing LOH compaction requests at >= 128 MiB free when device available memory drops to <= 8%
(matching PID 15815 warning states 164..223 MiB free at 4..7% available). Host proxy: b5_loh_missed_warnings
4 -> 0 (-100%), all negative controls preserved. No physical iPhone measurement yet. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.HLE/Switch.cs': 'd11cda3b29de2cbff95cddef3a3def089ac52828e42944a24e57fe1b2e9c14df',
}

PATCHES = {
    'src/Ryujinx.HLE/Switch.cs': (
        ('    {\n        internal const long MinimumFreeBytes = 256L * 1024 * 1024;\n        internal const int DeviceShortPercent = 15;\n\n        private static long _requestedAfterIndex = -1;\n',
         '    {\n        internal const long MinimumFreeBytes = 256L * 1024 * 1024;\n        internal const long CriticalMinimumFreeBytes = 128L * 1024 * 1024;\n        internal const int DeviceShortPercent = 15;\n        internal const int CriticalDevicePercent = 8;\n\n        private static long _requestedAfterIndex = -1;\n'),
        ('        internal static int LastDevicePercent;\n\n        internal static bool ShouldRequest(long lohFreeBytes, int devicePercent, long lastIndex, long requestedAfterIndex, bool pending) =>\n            !pending && lohFreeBytes >= MinimumFreeBytes && devicePercent >= 0 && devicePercent <= DeviceShortPercent &&\n            lastIndex > 0 && lastIndex != requestedAfterIndex;\n\n        // On the GPU thread (Switch.ProcessFrame), only when the host reported pressure. True when the mode was set.\n',
         '        internal static int LastDevicePercent;\n\n        internal static bool ShouldRequest(long lohFreeBytes, int devicePercent, long lastIndex, long requestedAfterIndex, bool pending)\n        {\n            if (pending || devicePercent < 0 || devicePercent > DeviceShortPercent ||\n                lastIndex <= 0 || lastIndex == requestedAfterIndex)\n            {\n                return false;\n            }\n\n            long threshold = devicePercent <= CriticalDevicePercent ? CriticalMinimumFreeBytes : MinimumFreeBytes;\n            return lohFreeBytes >= threshold;\n        }\n\n        // On the GPU thread (Switch.ProcessFrame), only when the host reported pressure. True when the mode was set.\n'),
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
