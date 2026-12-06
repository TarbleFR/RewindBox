"""Phase 22 P1 regression recovery proven by IPA 884 vs IPA 879 physical Hogwarts Legacy device logs:
1. Library.cs / GpuContext.cs / DmaClass.cs / BufferCache.cs / AutoFlushCounter.cs: restore the Phase 18 strict-sync and TBDR command-buffer pacing policy (PaceStrictHostSyncs = hogwarts, SubmitPacing.Paced = hogwarts, StrictSyncPacer.IntervalMs = 6.0 with IncrementSyncpoint/SetReference and unconditional NoteStrictSubmission, DmaClass/BufferCache paced strict-sync checks, AutoFlushCounter TBDR thresholds 28/32 ms and 48 draws) that Phase 19 disabled — eliminating the 5.1x strict-sync surge (297->1502/5s), 3.7x submit split (501->1847/5s), 2.6x Metal CB inflation (970->2492/5s), and 2.3x GPU busy regression (15.0->34.4 ms/f) while keeping crossCbEligible = false and DynamicExtendedState2 = false for fidelity/cache safety.
2. Switch.cs / MemoryOwner.cs: restore critical-pressure blocking LOH compaction (<= 8% device RAM, >= 128 MiB LOH fragmentation, 45s cooldown) and ArrayPooling LOH retention budget (MaxSpareBytes 64 MiB, MaxPooledBytes 96 MiB, SpareIdleMilliseconds 30s) without reintroducing NativeMemory/finalizer CA2015 risk — addressing IPA 884's 366.7 MiB LOH / 268.5 MiB fragmentation / 0 compactions / t=59 iOS memory warning."""
from __future__ import annotations

import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Library/Library.cs': '777fec85f27c159d8382abbc7de48f36a2c9a49808aa1b43e3dfc941320dceab',
    'src/Ryujinx.Graphics.Gpu/GpuContext.cs': '8914e9f362703ca91655b5760ea77af4a5260df65d167cde5f934c841056f8cc',
    'src/Ryujinx.Graphics.Gpu/Engine/Dma/DmaClass.cs': '76956dfae7960651613d05d622f4fc67695531217abc1dc2323947164783a223',
    'src/Ryujinx.Graphics.Gpu/Memory/BufferCache.cs': '4d62f5364b3b3ea675541c6be09fae0649b1beebcaae456f6102f762a4a28985',
    'src/Ryujinx.Graphics.Vulkan/AutoFlushCounter.cs': '46bbb0002265a3fc8ab361f4d462ad16598f12853ba17c524f842ade7cb39ff6',
    'src/Ryujinx.HLE/Switch.cs': '39fceb6164d673d48bc37f082cafcf40bad4da6cb22dfb333bef79a52ddcc83e',
    'src/Ryujinx.Common/Memory/MemoryOwner.cs': '064b05741badfc8c0141febc2bea02f1fe1ae3eb8451c9d98b001a4f88f85500',
}

PATCHES = {
    'src/Ryujinx.Library/Library.cs': (
        (
            '            // RewindBox (p19 counter-expertise R7/R9): strict sync pacing refuted (>4 ms/fr syncWaits on B876/B877/B879); keep off.\n'
            '            Ryujinx.Graphics.Gpu.GpuContext.PaceStrictHostSyncs = false;\n'
            '            Ryujinx.Graphics.Vulkan.SubmitPacing.Paced = false;\n',
            '            // RewindBox (p22 recovery): restore P18 strict-sync & submit pacing (IPA 884 disabling it caused 5.1x strict syncs, 3.7x submits, 2.3x GPU busy).\n'
            '            Ryujinx.Graphics.Gpu.GpuContext.PaceStrictHostSyncs = hogwarts;\n'
            '            Ryujinx.Graphics.Vulkan.SubmitPacing.Paced = hogwarts;\n',
        ),
    ),
    'src/Ryujinx.Graphics.Gpu/GpuContext.cs': (
        (
            '                    long nowTicks = System.Diagnostics.Stopwatch.GetTimestamp();\n'
            '                    _lastStrictSubmission = nowTicks;\n'
            '                    if (!force)\n'
            '                    {\n'
            '                        _strictSyncPacer.NoteStrictSubmission(nowTicks);\n'
            '                    }\n'
            '                    _deferredReportSince = 0;\n',
            '                    long nowTicks = System.Diagnostics.Stopwatch.GetTimestamp();\n'
            '                    _lastStrictSubmission = nowTicks;\n'
            '                    _strictSyncPacer.NoteStrictSubmission(nowTicks);\n'
            '                    _deferredReportSince = 0;\n',
        ),
        (
            '    internal struct StrictSyncPacer\n'
            '    {\n'
            '        public const double IntervalMs = 2.0;\n',
            '    internal struct StrictSyncPacer\n'
            '    {\n'
            '        public const double IntervalMs = 6.0;\n',
        ),
        (
            '            if (!GpuContext.PaceStrictHostSyncs ||\n'
            '                (caller != "IncrementSyncpoint" && caller != "SetReference" && caller != "Syncpointb"))\n',
            '            if (!GpuContext.PaceStrictHostSyncs || (caller != "IncrementSyncpoint" && caller != "SetReference"))\n',
        ),
    ),
    'src/Ryujinx.Graphics.Gpu/Engine/Dma/DmaClass.cs': (
        (
            '            // Strict: submit the DMA read-back copy now so a CPU reader does not stall in WaitSync on an unsubmitted CB.\n'
            '            _context.CreateHostSyncIfNeeded(\n'
            '                Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Force |\n'
            '                Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Strict);\n'
            '            _gpuReadBacks++;\n'
            '\n'
            '            if (!_gpuReadBackNoted)\n',
            '            // Strict: the host submits the copy now when strict syncs are not paced; under PaceStrictHostSyncs,\n'
            '            // Force creates the sync on the open command buffer so a CPU reader submits only if it actually waits.\n'
            '            _context.CreateHostSyncIfNeeded(\n'
            '                GpuContext.PaceStrictHostSyncs\n'
            '                    ? Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Force\n'
            '                    : (Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Force |\n'
            '                       Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Strict));\n'
            '            _gpuReadBacks++;\n'
            '\n'
            '            if (!_gpuReadBackNoted)\n',
        ),
        (
            '            Array.Clear(_readBackReceivers, 0, textures);\n'
            '\n'
            '            _context.CreateHostSyncIfNeeded(\n'
            '                Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Force |\n'
            '                Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Strict);\n'
            '            _gpuReadBacks++;\n'
            '            _bufferReadBacks++;\n',
            '            Array.Clear(_readBackReceivers, 0, textures);\n'
            '\n'
            '            _context.CreateHostSyncIfNeeded(\n'
            '                GpuContext.PaceStrictHostSyncs\n'
            '                    ? Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Force\n'
            '                    : (Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Force |\n'
            '                       Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Strict));\n'
            '            _gpuReadBacks++;\n'
            '            _bufferReadBacks++;\n',
        ),
    ),
    'src/Ryujinx.Graphics.Gpu/Memory/BufferCache.cs': (
        (
            '                dstBuffer.SignalModified(dstAddress, size, BufferStage.Copy);\n'
            '                if (dstBuffer.HasFlushed)\n'
            '                {\n'
            '                    _context.CreateHostSyncIfNeeded(Synchronization.HostSyncFlags.Strict);\n'
            '                }\n',
            '                dstBuffer.SignalModified(dstAddress, size, BufferStage.Copy);\n'
            '                if (dstBuffer.HasFlushed)\n'
            '                {\n'
            '                    _context.CreateHostSyncIfNeeded(\n'
            '                        GpuContext.PaceStrictHostSyncs\n'
            '                            ? Synchronization.HostSyncFlags.None\n'
            '                            : Synchronization.HostSyncFlags.Strict);\n'
            '                }\n',
        ),
    ),
    'src/Ryujinx.Graphics.Vulkan/AutoFlushCounter.cs': (
        (
            '        // RewindBox (adapt_paced_strict_syncs): with SubmitPacing.Paced or TBDR, avoid splitting a 33 ms frame\n'
            '        // into many tiny render-pass submissions while still draining work promptly when a thread is waiting.\n'
            '        private readonly static long _pacedFramebufferFlushTimer = Stopwatch.Frequency * 6 / 1000;\n'
            '        private readonly static long _fastPacedFlushTimer = Stopwatch.Frequency * 4 / 1000;\n',
            '        // RewindBox (adapt_paced_strict_syncs): with SubmitPacing.Paced or TBDR, avoid splitting a 33 ms frame\n'
            '        // into many tiny render-pass submissions. A real waiter still submits through SyncManager.\n'
            '        private readonly static long _pacedFramebufferFlushTimer = Stopwatch.Frequency * 28 / 1000;\n'
            '        private readonly static long _pacedDrawFlushTimer = Stopwatch.Frequency * 32 / 1000;\n',
        ),
        (
            '        private const int MinDrawCountForFlush = 10;\n'
            '        private const int TbdrMinDrawCountForFlush = 16;\n'
            '        private const int FastFlushMinDrawCount = 16;\n',
            '        private const int MinDrawCountForFlush = 10;\n'
            '        private const int TbdrMinDrawCountForFlush = 48;\n',
        ),
        (
            '                long draws = (long)(drawCount - _lastDrawCount);\n'
            '                bool pacedOrTbdr = SubmitPacing.Paced || _gd.IsTBDR;\n'
            '                int minDraws = pacedOrTbdr ? Math.Min(TbdrMinDrawCountForFlush, FastFlushMinDrawCount) : MinDrawCountForFlush;\n'
            '\n'
            '                if (draws < minDraws)\n'
            '                {\n'
            '                    if (draws <= 0)\n'
            '                    {\n'
            '                        _lastFlush = Stopwatch.GetTimestamp();\n'
            '                        _lastDrawCount = drawCount;\n'
            '                    }\n'
            '\n'
            '                    return false;\n'
            '                }\n'
            '\n'
            '                long flushTimeout = pacedOrTbdr\n'
            '                    ? _fastPacedFlushTimer\n'
            '                    : _drawFlushTimer; // adapt_paced_strict_syncs\n',
            '                long draws = (long)(drawCount - _lastDrawCount);\n'
            '                bool pacedOrTbdr = SubmitPacing.Paced || _gd.IsTBDR;\n'
            '                int minDraws = pacedOrTbdr ? TbdrMinDrawCountForFlush : MinDrawCountForFlush;\n'
            '\n'
            '                if (draws < minDraws)\n'
            '                {\n'
            '                    if (draws <= 0)\n'
            '                    {\n'
            '                        _lastFlush = Stopwatch.GetTimestamp();\n'
            '                        _lastDrawCount = drawCount;\n'
            '                    }\n'
            '\n'
            '                    return false;\n'
            '                }\n'
            '\n'
            '                long flushTimeout = pacedOrTbdr ? _pacedDrawFlushTimer : _drawFlushTimer; // adapt_paced_strict_syncs\n',
        ),
        (
            '            long draws = (long)(drawCount - _lastDrawCount);\n'
            '            bool pacedOrTbdr = SubmitPacing.Paced || _gd.IsTBDR;\n'
            '            int minDraws = pacedOrTbdr\n'
            '                ? (_fastFlushMode ? Math.Min(TbdrMinDrawCountForFlush, FastFlushMinDrawCount) : TbdrMinDrawCountForFlush)\n'
            '                : MinDrawCountForFlush;\n'
            '\n'
            '            if (draws < minDraws)\n'
            '            {\n'
            '                if (draws <= 0)\n'
            '                {\n'
            '                    _lastFlush = Stopwatch.GetTimestamp();\n'
            '                    _lastDrawCount = drawCount;\n'
            '                }\n'
            '\n'
            '                return false;\n'
            '            }\n'
            '\n'
            '            long flushTimeout = pacedOrTbdr\n'
            '                ? (_fastFlushMode ? Math.Min(_pacedFramebufferFlushTimer, _fastPacedFlushTimer) : _pacedFramebufferFlushTimer)\n'
            '                : _framebufferFlushTimer; // adapt_paced_strict_syncs\n',
            '            long draws = (long)(drawCount - _lastDrawCount);\n'
            '            bool pacedOrTbdr = SubmitPacing.Paced || _gd.IsTBDR;\n'
            '            int minDraws = pacedOrTbdr ? TbdrMinDrawCountForFlush : MinDrawCountForFlush;\n'
            '\n'
            '            if (draws < minDraws)\n'
            '            {\n'
            '                if (draws <= 0)\n'
            '                {\n'
            '                    _lastFlush = Stopwatch.GetTimestamp();\n'
            '                    _lastDrawCount = drawCount;\n'
            '                }\n'
            '\n'
            '                return false;\n'
            '            }\n'
            '\n'
            '            long flushTimeout = pacedOrTbdr ? _pacedFramebufferFlushTimer : _framebufferFlushTimer; // adapt_paced_strict_syncs\n',
        ),
    ),
    'src/Ryujinx.HLE/Switch.cs': (
        (
            '                if (LargeObjectHeapRequest.OnHostPressure(HostMemoryBudget.IsConstrained, HostMemoryBudget.DeviceAvailablePercent))\n'
            '                {\n'
            '                    Logger.Info?.Print(LogClass.Emulation, "Large object heap: compaction requested for the collector\'s next blocking collection " +\n'
            '                        $"({LargeObjectHeapRequest.LastFreeBytes >> 20} MiB free after collection {LargeObjectHeapRequest.LastIndex}, " +\n'
            '                        $"device {LargeObjectHeapRequest.LastDevicePercent} % available, request {LargeObjectHeapRequest.Requests}) " +\n'
            '                        "(adapt_loh_compaction_request).");\n'
            '                }\n',
            '                if (LargeObjectHeapRequest.OnHostPressure(HostMemoryBudget.IsConstrained, HostMemoryBudget.DeviceAvailablePercent))\n'
            '                {\n'
            '                    string action = LargeObjectHeapRequest.LastWasBlocking\n'
            '                        ? "compacted synchronously"\n'
            '                        : "compaction requested for the collector\'s next blocking collection";\n'
            '                    Logger.Info?.Print(LogClass.Emulation, $"Large object heap: {action} " +\n'
            '                        $"({LargeObjectHeapRequest.LastFreeBytes >> 20} MiB free after collection {LargeObjectHeapRequest.LastIndex}, " +\n'
            '                        $"device {LargeObjectHeapRequest.LastDevicePercent} % available, request {LargeObjectHeapRequest.Requests}) " +\n'
            '                        "(adapt_loh_compaction_request).");\n'
            '                }\n',
        ),
        (
            '        internal const long CriticalMinimumFreeBytes = 128L * 1024 * 1024;\n'
            '        internal const int DeviceShortPercent = 15;\n'
            '        internal const int CriticalDevicePercent = 8;\n'
            '\n'
            '        private static long _requestedAfterIndex = -1;\n'
            '\n'
            '        internal static int Requests;\n'
            '        internal static long LastFreeBytes;\n'
            '        internal static long LastIndex;\n'
            '        internal static int LastDevicePercent;\n',
            '        internal const long CriticalMinimumFreeBytes = 128L * 1024 * 1024;\n'
            '        internal const int DeviceShortPercent = 15;\n'
            '        internal const int CriticalDevicePercent = 8;\n'
            '        internal const long BlockingCompactionCooldownMs = 45_000;\n'
            '\n'
            '        private static long _requestedAfterIndex = -1;\n'
            '        private static long _lastBlockingCompactTick = long.MinValue;\n'
            '\n'
            '        internal static int Requests;\n'
            '        internal static int BlockingCompactions;\n'
            '        internal static long LastFreeBytes;\n'
            '        internal static long LastIndex;\n'
            '        internal static int LastDevicePercent;\n'
            '        internal static bool LastWasBlocking;\n',
        ),
        (
            '        // On the GPU thread (Switch.ProcessFrame), only when the host reported pressure. Non-blocking CompactOnce request only (never synchronous GC.Collect on GPU.MainThread).\n'
            '        internal static bool OnHostPressure(bool constrained, int devicePercent)\n'
            '        {\n'
            '            try\n'
            '            {\n'
            '                if (!constrained)\n'
            '                {\n'
            '                    return false;\n'
            '                }\n'
            '\n'
            '                System.GCMemoryInfo info = System.GC.GetGCMemoryInfo();\n'
            '                System.ReadOnlySpan<System.GCGenerationInfo> generations = info.GenerationInfo;\n'
            '                long free = generations.Length > 3 ? generations[3].FragmentationAfterBytes : 0;\n'
            '\n'
            '                bool pending = System.Runtime.GCSettings.LargeObjectHeapCompactionMode == System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;\n'
            '\n'
            '                if (!ShouldRequest(free, devicePercent, info.Index, System.Threading.Volatile.Read(ref _requestedAfterIndex), pending))\n'
            '                {\n'
            '                    return false;\n'
            '                }\n'
            '\n'
            '                System.Runtime.GCSettings.LargeObjectHeapCompactionMode = System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;\n'
            '                System.Threading.Volatile.Write(ref _requestedAfterIndex, info.Index);\n'
            '                LastFreeBytes = free;\n'
            '                LastIndex = info.Index;\n'
            '                LastDevicePercent = devicePercent;\n'
            '                System.Threading.Interlocked.Increment(ref Requests);\n',
            '        internal static bool ShouldCompactBlocking(long lohFreeBytes, int devicePercent, long elapsedSinceLastMs)\n'
            '        {\n'
            '            return devicePercent >= 0 &&\n'
            '                devicePercent <= CriticalDevicePercent &&\n'
            '                lohFreeBytes >= CriticalMinimumFreeBytes &&\n'
            '                elapsedSinceLastMs >= BlockingCompactionCooldownMs;\n'
            '        }\n'
            '\n'
            '        // On the GPU thread (Switch.ProcessFrame), only when the host reported pressure. True when the mode was set or compacted.\n'
            '        internal static bool OnHostPressure(bool constrained, int devicePercent)\n'
            '        {\n'
            '            try\n'
            '            {\n'
            '                if (!constrained)\n'
            '                {\n'
            '                    return false;\n'
            '                }\n'
            '\n'
            '                System.GCMemoryInfo info = System.GC.GetGCMemoryInfo();\n'
            '                System.ReadOnlySpan<System.GCGenerationInfo> generations = info.GenerationInfo;\n'
            '                long free = generations.Length > 3 ? generations[3].FragmentationAfterBytes : 0;\n'
            '\n'
            '                long nowMs = System.Environment.TickCount64;\n'
            '                long lastCompactMs = System.Threading.Volatile.Read(ref _lastBlockingCompactTick);\n'
            '                long elapsedMs = lastCompactMs == long.MinValue ? BlockingCompactionCooldownMs : nowMs - lastCompactMs;\n'
            '\n'
            '                if (ShouldCompactBlocking(free, devicePercent, elapsedMs))\n'
            '                {\n'
            '                    System.Runtime.GCSettings.LargeObjectHeapCompactionMode = System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;\n'
            '                    System.GC.Collect(2, System.GCCollectionMode.Forced, blocking: true, compacting: true);\n'
            '                    long postIndex = System.GC.GetGCMemoryInfo().Index;\n'
            '                    System.Threading.Volatile.Write(ref _lastBlockingCompactTick, System.Environment.TickCount64);\n'
            '                    System.Threading.Volatile.Write(ref _requestedAfterIndex, postIndex);\n'
            '                    LastFreeBytes = free;\n'
            '                    LastIndex = postIndex;\n'
            '                    LastDevicePercent = devicePercent;\n'
            '                    LastWasBlocking = true;\n'
            '                    System.Threading.Interlocked.Increment(ref BlockingCompactions);\n'
            '                    System.Threading.Interlocked.Increment(ref Requests);\n'
            '\n'
            '                    return true;\n'
            '                }\n'
            '\n'
            '                bool pending = System.Runtime.GCSettings.LargeObjectHeapCompactionMode == System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;\n'
            '\n'
            '                if (!ShouldRequest(free, devicePercent, info.Index, System.Threading.Volatile.Read(ref _requestedAfterIndex), pending))\n'
            '                {\n'
            '                    return false;\n'
            '                }\n'
            '\n'
            '                System.Runtime.GCSettings.LargeObjectHeapCompactionMode = System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;\n'
            '                System.Threading.Volatile.Write(ref _requestedAfterIndex, info.Index);\n'
            '                LastFreeBytes = free;\n'
            '                LastIndex = info.Index;\n'
            '                LastDevicePercent = devicePercent;\n'
            '                LastWasBlocking = false;\n'
            '                System.Threading.Interlocked.Increment(ref Requests);\n',
        ),
    ),
    'src/Ryujinx.Common/Memory/MemoryOwner.cs': (
        (
            '            private const long MaxSpareBytes = 16L * 1024 * 1024;\n'
            '            private const long MaxPooledBytes = 32L * 1024 * 1024;\n'
            '            private const int SpareIdleMilliseconds = 5000;\n',
            '            private const long MaxSpareBytes = 64L * 1024 * 1024;\n'
            '            private const long MaxPooledBytes = 96L * 1024 * 1024;\n'
            '            private const int SpareIdleMilliseconds = 30000;\n',
        ),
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
