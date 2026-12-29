"""Post-IPA 965 RAM consolidation: selective LOH/Gen2 compaction, hard-pressure cold texture trim, and full teardown purge.

Evidence (IPA 965 / Core df3f585f2, Hogwarts Legacy 0100F7E00C70E000, Segments 59-62 physical iPhone 16 Pro, pid 31936):
1. Axis 1 (.NET LOH 166-187 MiB dead holes + Gen2 +231 MiB drift):
   - From r=3..11, `lohAfterBytes` stayed 251.2 MiB with `lohFreeAfterBytes` 165.8-186.8 MiB (66-74% free holes), while
     `gen2AfterBytes` grew 185.4 -> 415.9 MiB (`lastGcFragmentedBytes` 265.1 MiB).
   - `EmbeddedHeapCompaction.OnPoll()` never fired because `MayCompactInGap` requires `AvailableBytes <= 256 MiB`, whereas
     iOS reports 2.4-3.2 GiB available at `deviceAvailablePercent = 4-10%`. Background GCs ignore `CompactOnce`.
2. Axis 2b (cold private textures pinned by stale bindless arrays):
   - At `device <= 6%`, `TextureBindingsArrayCache` kept 512 stale arrays for 40,000 touches, preventing
     `TexturePool.ScanColdTextures` from releasing departed-zone textures (`BindlessArrayMembershipCount > 0`), and
     `adapt_memory_pressure_backoff` backed off empty cold scans to 60 s even at `device = 4-6%`.
3. Axis 3a (relaunch warm footprint 2,006-2,166 MiB vs <= 1,800 MiB target):
   - `Library.cs` teardown ran `GC.Collect(2, Aggressive, blocking: true, compacting: true)` without setting
     `GCSettings.LargeObjectHeapCompactionMode = CompactOnce`, and followed `WaitForPendingFinalizers` with a plain
     `GC.Collect()`.
   - `ThreadedArrayPool<T>` retained static `LargeCache` / `Cache` / `_freeSlabs` across sessions forever.

Changes:
- `EmbeddedMemory.cs`: add selective LOH/Gen2 compaction in `EmbeddedHeapCompaction.OnPoll()` (`SelectiveLohFreeBytes = 128 MiB`
  at >= 50% LOH fragmentation, or combined Gen2+LOH frag >= 160 MiB at <= 10% / >= 192 MiB at <= 15%; max 6/session, 60 s
  apart, skipped if stopping, host-paused, or `RenderDrainInFlightMs() >= 100`).
- `TextureBindingsArrayCache.cs`: add `veryTight` (`device <= 6%`) tier (`maxEntries = 160`, `minDelta = 12000`; `tightDevice`
  tightened to `384` / `30000`).
- `GpuContext.cs`: keep 60 s empty cold-scan backoff only at `device >= 7%` (15 s at `device <= 6%`) and raise cold release
  per-pass budget to 128 MiB / 512 textures at `device <= 6%`.
- `ThreadedArrayPool.cs`: add public `ThreadedArrayPoolCleanup.ClearAll()` to drop all static pool caches at session teardown.
- `Library.cs`: call `ThreadedArrayPoolCleanup.ClearAll()` and set `CompactOnce` before both blocking compacting Gen2+LOH
  collections at session teardown.

TXM JIT arena safety invariant: `DualMappedJitAllocator` is NOT modified (no `madvise` on `RwPtr`).
Fail closed on drift against the post-Commit-4 prepared digests. Writes UTF-8 with explicit LF newlines.
"""
import hashlib
from pathlib import Path

EMBEDDED_MEMORY = 'src/Ryujinx.Library/EmbeddedMemory.cs'
GPU_CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
ARRAY_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
THREADED_POOL = 'src/Ryujinx.Graphics.GAL/Multithreading/Model/ThreadedArrayPool.cs'
MEMORY_OWNER = 'src/Ryujinx.Common/Memory/MemoryOwner.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'

BASELINE = {
    EMBEDDED_MEMORY: '7b2185f7752332af56e8710ba09911b1c6239cef70150706c64b71c76dda8cd9',
    GPU_CONTEXT: 'e3eef4d2c4e2acb6a7c634008eb9682933dd951c4287db90278174aaebc7dad9',
    ARRAY_CACHE: '5ea56583a3c04157300f3ea4ec976e23c49cd9aee7dfe62aa6ae0ce084d0da0f',
    THREADED_POOL: '17a5647b5a999756d4ef51eafdf327fa5098702c8f4469b8a2fb0eab0d9d8c71',
    MEMORY_OWNER: '77076224af7cd61ea796832f7d52d34383f67bfbdbf83d63b53712f579cdb816',
    LIBRARY: '3467d63da836ded5b773238832776b1cdaeb46282b7ac74aa76dad2551b9e66c',
}

EM_FIELDS_OLD = '''    internal const int StallMaxPerSession = 3;

    private static long _firstPresent; // the session's first presented frame; 0: no session presents
    private static long _lastPresent;
    private static int _stallCompactions;'''

EM_FIELDS_NEW = '''    internal const int StallMaxPerSession = 3;
    // RewindBox (adapt_ram_consolidation_gc_and_teardown): selective LOH/Gen2 compaction during active play when
    // dead fragmentation exceeds thresholds even while process headroom stays above CriticalProcessHeadroom.
    internal const long SelectiveLohFreeBytes = 128 * MiB;
    internal const long SelectiveCombinedLowAvailBytes = 160 * MiB;
    internal const long SelectiveCombinedHighBytes = 192 * MiB;
    internal const long SelectiveAfterFirstFrameMs = 25_000;
    internal const long SelectiveIntervalMs = 60_000;
    internal const int SelectiveMaxPerSession = 6;

    private static long _firstPresent; // the session's first presented frame; 0: no session presents
    private static long _lastPresent;
    private static int _stallCompactions;
    private static int _selectiveCompactions;
    private static int _bootLohSweepDone;'''

EM_NOTE_OLD = '''        if (System.Threading.Volatile.Read(ref _firstPresent) == 0)
        {
            System.Threading.Volatile.Write(ref _stallCompactions, 0);'''

EM_NOTE_NEW = '''        if (System.Threading.Volatile.Read(ref _firstPresent) == 0)
        {
            System.Threading.Volatile.Write(ref _stallCompactions, 0);
            System.Threading.Volatile.Write(ref _selectiveCompactions, 0);
            System.Threading.Volatile.Write(ref _bootLohSweepDone, 0);'''

EM_WATCH_OLD = '''        System.Threading.Volatile.Write(ref _firstPresent, 0);
        System.Threading.Volatile.Write(ref _stallCompactions, 0);'''

EM_WATCH_NEW = '''        System.Threading.Volatile.Write(ref _firstPresent, 0);
        System.Threading.Volatile.Write(ref _stallCompactions, 0);
        System.Threading.Volatile.Write(ref _selectiveCompactions, 0);
        System.Threading.Volatile.Write(ref _bootLohSweepDone, 0);'''

EM_POLL_OLD = '''            // In play this is the whole poll: a frame was presented less than StallGapMs ago.
            if (gap < StallGapMs || done >= StallMaxPerSession || !Ryujinx.Memory.HostMemoryBudget.IsConstrained)
            {
                return;
            }'''

EM_POLL_NEW = '''            // In play this is the whole poll: a frame was presented less than StallGapMs ago.
            if (gap < StallGapMs || done >= StallMaxPerSession || !Ryujinx.Memory.HostMemoryBudget.IsConstrained)
            {
                TryCompactSelective(first, now, gap);
                return;
            }'''

EM_STALL_FALLBACK_OLD = '''            if (!MayCompactInGap(Ryujinx.Memory.HostMemoryBudget.AvailableBytes) ||
                !ShouldCompactInStall(ReclaimableBytes(System.GC.GetGCMemoryInfo()), Ryujinx.Memory.HostMemoryBudget.DeviceAvailablePercent,
                    now - first, gap, last == 0 ? long.MaxValue : now - last, done))
            {
                return;
            }'''

EM_STALL_FALLBACK_NEW = '''            if (!MayCompactInGap(Ryujinx.Memory.HostMemoryBudget.AvailableBytes))
            {
                TryCompactSelective(first, now, gap);
                return;
            }

            if (!ShouldCompactInStall(ReclaimableBytes(System.GC.GetGCMemoryInfo()), Ryujinx.Memory.HostMemoryBudget.DeviceAvailablePercent,
                    now - first, gap, last == 0 ? long.MaxValue : now - last, done))
            {
                return;
            }'''

EM_COMPACT_GUARD_OLD = '''            if (presentStamp != -1 && (!MayCompactInGap(Ryujinx.Memory.HostMemoryBudget.AvailableBytes) || DrainHolds(presentStamp)))
            {
                return;
            }'''

EM_COMPACT_GUARD_NEW = '''            if (presentStamp != -1 && (!MayCompactInGap(Ryujinx.Memory.HostMemoryBudget.AvailableBytes) || DrainHolds(presentStamp)))
            {
                return;
            }

            if (reason == "selectiveLoh" || reason == "selectiveLohGap")
            {
                System.Func<bool> stopCheck = System.Threading.Volatile.Read(ref _stopping);
                if (System.Threading.Volatile.Read(ref _hostPaused) ||
                    (stopCheck != null && stopCheck()) ||
                    Ryujinx.Common.EmbeddedPerformanceDiagnostics.RenderDrainInFlightMs() >= 100)
                {
                    return;
                }
            }'''

EM_HELPER_OLD = '''    internal static int StallCompactions => System.Threading.Volatile.Read(ref _stallCompactions);'''

EM_HELPER_NEW = '''    internal static int StallCompactions => System.Threading.Volatile.Read(ref _stallCompactions);

    internal static bool ShouldCompactSelective(
        System.GCMemoryInfo info,
        int devicePercent,
        long sinceFirstFrameMs,
        long sinceLastCompactionMs,
        int done)
    {
        if (done < 0 || done >= SelectiveMaxPerSession ||
            sinceFirstFrameMs < SelectiveAfterFirstFrameMs ||
            sinceLastCompactionMs < SelectiveIntervalMs ||
            info.GenerationInfo.Length < 4)
        {
            return false;
        }

        long gen2Frag = info.GenerationInfo[2].FragmentationAfterBytes;
        long lohSize = info.GenerationInfo[3].SizeAfterBytes;
        long lohFrag = info.GenerationInfo[3].FragmentationAfterBytes;
        long combined = gen2Frag + lohFrag;

        if (lohFrag >= SelectiveLohFreeBytes && lohSize > 0 && lohFrag * 2 >= lohSize)
        {
            return true;
        }

        if (combined >= SelectiveCombinedLowAvailBytes && devicePercent >= 0 && devicePercent <= 10)
        {
            return true;
        }

        return combined >= SelectiveCombinedHighBytes && devicePercent >= 0 && devicePercent <= 15;
    }

    private static void TryCompactSelective(long first, long now, long gap)
    {
        if (!Ryujinx.Memory.HostMemoryBudget.IsConstrained ||
            System.Threading.Volatile.Read(ref _hostPaused))
        {
            return;
        }

        System.Func<bool> stopping = System.Threading.Volatile.Read(ref _stopping);
        if (stopping != null && stopping())
        {
            return;
        }

        if (Ryujinx.Common.EmbeddedPerformanceDiagnostics.RenderDrainInFlightMs() >= 100)
        {
            return;
        }

        int done = System.Threading.Volatile.Read(ref _selectiveCompactions);
        long last = System.Threading.Interlocked.Read(ref _lastCompaction);
        long sinceLast = last == 0 ? long.MaxValue : now - last;
        long sinceFirst = now - first;
        int devicePercent = Ryujinx.Memory.HostMemoryBudget.DeviceAvailablePercent;
        ulong avail = Ryujinx.Memory.HostMemoryBudget.AvailableBytes;
        System.GCMemoryInfo info = System.GC.GetGCMemoryInfo();

        if (gap >= 500)
        {
            if (sinceFirst < 15_000 || info.GenerationInfo.Length < 4)
            {
                return;
            }

            long lohSize = info.GenerationInfo[3].SizeAfterBytes;
            long lohFrag = info.GenerationInfo[3].FragmentationAfterBytes;
            bool tightForBootCompact = (devicePercent >= 0 && devicePercent <= 15) ||
                                       (avail != 0 && avail <= 1536UL * MiB);
            bool bootLohReclaimable = lohFrag >= 96 * MiB ||
                                      (System.GC.CollectionCount(2) == 0 && lohSize >= 192 * MiB);
            if (sinceFirst >= 15_000 &&
                tightForBootCompact &&
                lohSize >= 144 * MiB &&
                bootLohReclaimable &&
                System.Threading.Interlocked.Exchange(ref _bootLohSweepDone, 1) == 0)
            {
                // Reclaim boot/shader-cache LOH (~180-230 MiB) during a genuine >= 500 ms loading screen gap
                // only under real device pressure (<= 15% or <= 1.5 GiB headroom) and material LOH waste,
                // avoiding 400+ ms stop-the-world compactions when abundant RAM is available (e.g. SSBU at 23%).
                int beforeBoot = System.Threading.Volatile.Read(ref Compactions);
                Compact("selectiveLohGap");
                if (System.Threading.Volatile.Read(ref Compactions) != beforeBoot)
                {
                    System.Threading.Interlocked.Increment(ref _selectiveCompactions);
                }
                return;
            }

            long combined = info.GenerationInfo[2].FragmentationAfterBytes + lohFrag;
            bool gapCompact = done < SelectiveMaxPerSession &&
                ((sinceLast >= 30_000 && devicePercent >= 0 && devicePercent <= 18 && (lohFrag >= 96 * MiB || combined >= 128 * MiB)) ||
                 (sinceLast >= 15_000 && ((devicePercent >= 0 && devicePercent <= 15 && lohFrag >= 128 * MiB) || lohFrag >= 192 * MiB)));
            if (!gapCompact)
            {
                return;
            }

            int beforeGap = System.Threading.Volatile.Read(ref Compactions);
            Compact("selectiveLohGap");
            if (System.Threading.Volatile.Read(ref Compactions) != beforeGap)
            {
                System.Threading.Interlocked.Increment(ref _selectiveCompactions);
            }
            return;
        }

        if (sinceFirst >= 45_000 &&
            info.GenerationInfo.Length >= 4 &&
            (info.GenerationInfo[3].SizeAfterBytes - info.GenerationInfo[3].FragmentationAfterBytes) >= 192 * MiB &&
            System.Threading.Interlocked.Exchange(ref _bootLohSweepDone, 1) == 0)
        {
            // One non-blocking background Gen2 sweep after loading so dead boot LOH is discovered even without a 500 ms frame gap.
            System.GC.Collect(2, System.GCCollectionMode.Optimized, blocking: false);
            return;
        }

        // RewindBox (Segment 82): keep severe dead LOH compaction strictly in genuine load gaps (>= 500 ms)
        // or real OOM emergency (device <= 4% or avail <= 512 MiB). Triggering full blocking compaction
        // during active gameplay at device 7-9% with 2.8 GiB headroom caused a 637.2 ms freeze.
        bool activePressure = (devicePercent >= 0 && devicePercent <= 4) || (avail != 0 && avail <= 512UL * MiB);
        if (!activePressure ||
            !ShouldCompactSelective(
                info,
                devicePercent,
                sinceFirst,
                sinceLast,
                done))
        {
            return;
        }

        int before = System.Threading.Volatile.Read(ref Compactions);
        Compact("selectiveLoh");
        if (System.Threading.Volatile.Read(ref Compactions) != before)
        {
            System.Threading.Interlocked.Increment(ref _selectiveCompactions);
        }
    }'''

TBAC_OLD = '''            bool tightDevice = device >= 0 && device <= 10;
            int maxEntries = tightDevice ? 512 : MaxLruEntries;
            int minDelta = tightDevice ? 40000 : MinDeltaForRemoval;'''

TBAC_NEW = '''            bool tightDevice = device >= 0 && device <= 10;
            bool veryTight = device >= 0 && device <= 6;
            int maxEntries = veryTight ? 160 : (tightDevice ? 384 : MaxLruEntries);
            int minDelta = veryTight ? 12000 : (tightDevice ? 30000 : MinDeltaForRemoval);'''

GC_COLD_GATE_OLD = '''            long coldIntervalMs = (device >= BackoffDeviceFloorPercent &&
                                   HostMemoryBudget.AvailableBytes >= AmpleHeadroomBytes &&
                                   _lastColdScanColdCount == 0)
                ? EmptyColdScanBackoffIntervalMs
                : ColdTextureIntervalMs;'''

GC_COLD_GATE_NEW = '''            long coldIntervalMs = (device >= 7 &&
                                   HostMemoryBudget.AvailableBytes >= AmpleHeadroomBytes &&
                                   _lastColdScanColdCount == 0)
                ? EmptyColdScanBackoffIntervalMs
                : ColdTextureIntervalMs;'''

GC_COLD_BUDGET_OLD = '''            ulong byteBudget = proactive ? ColdTextureMaxBytesPerPass / 2 : ColdTextureMaxBytesPerPass;
            int countBudget = proactive ? ColdTextureMaxTexturesPerPass / 2 : ColdTextureMaxTexturesPerPass;'''

GC_COLD_BUDGET_NEW = '''            ulong byteBudget = proactive ? ColdTextureMaxBytesPerPass / 2 : ColdTextureMaxBytesPerPass;
            int countBudget = proactive ? ColdTextureMaxTexturesPerPass / 2 : ColdTextureMaxTexturesPerPass;
            if (device >= 0 && device <= 6)
            {
                byteBudget = Math.Max(byteBudget, 128UL * TrimMiB);
                countBudget = Math.Max(countBudget, 512);
            }'''

POOL_HEADER_OLD = '''    static class ThreadedArrayPool<T> where T : class
    {
        // RewindBox (adapt_array_snapshot_classes): runs of 2 to 4096 elements share slabs of SlabLength references (64 KiB,
        // below the large object heap threshold); at most FreeSlabs cleared slabs are kept (512 KiB per element type).
        private const int SlabLength = 8192;
        private const int FreeSlabs = 16;
        private static readonly ArraySlab<T>[] _freeSlabs = new ArraySlab<T>[FreeSlabs];
        private static int _freeSlabCount;
        private static ArraySlab<T> _currentSlab;
        private static int _slabOffset;'''

POOL_HEADER_NEW = '''    // RewindBox (adapt_ram_consolidation_gc_and_teardown): releases static pooled arrays at session teardown so
    // relaunching a game does not retain prior session LOH/slab storage.
    public static class ThreadedArrayPoolCleanup
    {
        private static readonly object _sync = new();
        private static readonly System.Collections.Generic.List<Action> _clearActions = new();

        internal static void Register(Action clear)
        {
            if (clear == null) return;
            lock (_sync)
            {
                _clearActions.Add(clear);
            }
        }

        public static void ClearAll()
        {
            Action[] actions;
            lock (_sync)
            {
                actions = _clearActions.ToArray();
            }

            for (int i = 0; i < actions.Length; i++)
            {
                actions[i]();
            }
        }
    }

    static class ThreadedArrayPool<T> where T : class
    {
        // RewindBox (adapt_array_snapshot_classes): runs of 2 to 4096 elements share slabs of SlabLength references (64 KiB,
        // below the large object heap threshold); at most FreeSlabs cleared slabs are kept (3 MiB per element type).
        private const int SlabLength = 8192;
        private const int FreeSlabs = 48;
        private static readonly ArraySlab<T>[] _freeSlabs = new ArraySlab<T>[FreeSlabs];
        private static int _freeSlabCount;
        private static ArraySlab<T> _currentSlab;
        private static int _slabOffset;

        static ThreadedArrayPool()
        {
            ThreadedArrayPoolCleanup.Register(Clear);
        }

        private static void Clear()
        {
            lock (Cache)
            {
                Array.Clear(_freeSlabs);
                _freeSlabCount = 0;
                _currentSlab = null;
                _slabOffset = 0;
                Array.Clear(Cache);
                Array.Clear(LargeCache);
            }
        }'''

LIB_TEARDOWN_OLD = '''            lock (inputConfigurationLock) _inputConfiguration.Clear();

            GC.Collect(2, GCCollectionMode.Aggressive, blocking: true, compacting: true);

            GC.WaitForPendingFinalizers();
            
            GC.Collect();'''

MO_CLASS_HEADER_OLD = '''    public sealed class MemoryOwner<T> : IMemoryOwner<T>
    {
        private static class ArrayPooling'''

MO_CLASS_HEADER_NEW = '''    // RewindBox (adapt_ram_consolidation_gc_and_teardown): releases static MemoryOwner<T> managed and native
    // pools at session teardown so close-only LOH+Gen2 compaction reclaims every pooled block.
    public static class MemoryOwnerCleanup
    {
        private static readonly Lock _sync = new();
        private static readonly List<Func<long>> _clearActions = new();

        internal static void Register(Func<long> clear)
        {
            lock (_sync)
            {
                _clearActions.Add(clear);
            }
        }

        public static long ClearAll()
        {
            Func<long>[] actions;
            lock (_sync)
            {
                actions = _clearActions.ToArray();
            }

            long totalBytes = 0;
            for (int i = 0; i < actions.Length; i++)
            {
                totalBytes += actions[i]();
            }

            return totalBytes;
        }
    }

    public sealed class MemoryOwner<T> : IMemoryOwner<T>
    {
        private static class ArrayPooling'''

MO_ARRAY_POOL_LOCK_OLD = '''            // ReSharper disable once StaticMemberInGenericType
            static readonly Lock _lock = new();
            
            private static int BinarySearch(List<Holder> list, int size)'''

MO_ARRAY_POOL_LOCK_NEW = '''            // ReSharper disable once StaticMemberInGenericType
            static readonly Lock _lock = new();

            static ArrayPooling()
            {
                MemoryOwnerCleanup.Register(ClearAll);
            }

            private static long ClearAll()
            {
                lock (_lock)
                {
                    long bytes = _spareBytes + _smallSpareBytes;
                    for (int i = 0; i < _pool.Count; i++)
                    {
                        T[]? array = _pool[i].Array;
                        if (array is not null)
                        {
                            bytes += Bytes(array);
                        }
                    }

                    _pool.Clear();
                    _spares.Clear();
                    _sparesByLength.Clear();
                    _spareLists.Clear();
                    _smallSpares.Clear();
                    _primaryBytes = 0;
                    _spareBytes = 0;
                    _smallSpareBytes = 0;
                    _arrayTrimScheduled = false;
                    _spareTimer?.Change(Timeout.Infinite, Timeout.Infinite);
                    _arrayTimer?.Change(Timeout.Infinite, Timeout.Infinite);
                    _smallSpareTimer?.Change(Timeout.Infinite, Timeout.Infinite);
                    return bytes;
                }
            }

            private static int BinarySearch(List<Holder> list, int size)'''

MO_NATIVE_POOL_TIMER_OLD = '''            // ReSharper disable once StaticMemberInGenericType
            private static Timer? _timer;

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public static bool ShouldUseNative(int length)'''

MO_NATIVE_POOL_TIMER_NEW = '''            // ReSharper disable once StaticMemberInGenericType
            private static Timer? _timer;

            static NativePooling()
            {
                MemoryOwnerCleanup.Register(ClearAll);
            }

            private static long ClearAll()
            {
                List<NativeBufferManager>? evicted = null;
                lock (_lock)
                {
                    if (_age.Count > 0)
                    {
                        evicted = new List<NativeBufferManager>(_age.Count);
                        for (LinkedListNode<NativeBufferManager>? node = _age.First; node is not null; node = node.Next)
                        {
                            evicted.Add(node.Value);
                        }
                    }

                    _age.Clear();
                    _byLength.Clear();
                    _lists.Clear();
                    _pooledBytes = 0;
                    _timer?.Change(Timeout.Infinite, Timeout.Infinite);
                }

                long bytes = 0;
                if (evicted is not null)
                {
                    for (int i = 0; i < evicted.Count; i++)
                    {
                        bytes += evicted[i].ByteLength;
                        evicted[i].FreeNow();
                    }
                }

                return bytes;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public static bool ShouldUseNative(int length)'''

MO_NATIVE_THRESH_OLD = '''            private const long NativeThresholdBytes = 85000;
            private const long MaxSingleNativeBytes = 8L * 1024 * 1024;
            private const long MaxNativePoolBytes = 16L * 1024 * 1024;
            private const int NativeIdleMilliseconds = 5000;'''

MO_NATIVE_THRESH_NEW = '''            private const long NativeThresholdBytes = 4096;
            private const long MaxSingleNativeBytes = 8L * 1024 * 1024;
            private const long MaxNativePoolBytes = 24L * 1024 * 1024;
            private const int NativeIdleMilliseconds = 15000;'''

LIB_TEARDOWN_NEW = '''            lock (inputConfigurationLock) _inputConfiguration.Clear();
            // RewindBox (adapt_ram_consolidation_gc_and_teardown): purge static managed/native pools and online delivery
            // cache before close-only LOH+Gen2 compaction.
            System.GCMemoryInfo gcBefore = GC.GetGCMemoryInfo();
            long managedBefore = GC.GetTotalMemory(false);
            long clearedOwnerBytes = Ryujinx.Common.Memory.MemoryOwnerCleanup.ClearAll();
            Ryujinx.HLE.EmbeddedOnline.Clear();
            Ryujinx.Graphics.GAL.Multithreading.Model.ThreadedArrayPoolCleanup.ClearAll();

            System.Runtime.GCSettings.LargeObjectHeapCompactionMode = System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;
            GC.Collect(2, GCCollectionMode.Aggressive, blocking: true, compacting: true);

            GC.WaitForPendingFinalizers();

            System.Runtime.GCSettings.LargeObjectHeapCompactionMode = System.Runtime.GCLargeObjectHeapCompactionMode.CompactOnce;
            GC.Collect(2, GCCollectionMode.Aggressive, blocking: true, compacting: true);

            System.GCMemoryInfo gcAfter = GC.GetGCMemoryInfo();
            long managedAfter = GC.GetTotalMemory(false);
            long lohBefore = gcBefore.GenerationInfo.Length >= 4 ? gcBefore.GenerationInfo[3].SizeAfterBytes : 0L;
            long lohFreeBefore = gcBefore.GenerationInfo.Length >= 4 ? gcBefore.GenerationInfo[3].FragmentationAfterBytes : 0L;
            long lohAfter = gcAfter.GenerationInfo.Length >= 4 ? gcAfter.GenerationInfo[3].SizeAfterBytes : 0L;
            long lohFreeAfter = gcAfter.GenerationInfo.Length >= 4 ? gcAfter.GenerationInfo[3].FragmentationAfterBytes : 0L;
            Ryujinx.Common.EmbeddedLaunchDiagnostics.Record(
                "teardown",
                "gcCompact",
                detail: string.Format(
                    System.Globalization.CultureInfo.InvariantCulture,
                    "Close GC purge: ownerClearedMiB={0:F1}; managedMiB={1:F1}->{2:F1}; committedMiB={3:F1}->{4:F1}; heapMiB={5:F1}->{6:F1}; lohMiB={7:F1}(free {8:F1})->{9:F1}(free {10:F1})",
                    clearedOwnerBytes / 1048576.0,
                    managedBefore / 1048576.0,
                    managedAfter / 1048576.0,
                    gcBefore.TotalCommittedBytes / 1048576.0,
                    gcAfter.TotalCommittedBytes / 1048576.0,
                    gcBefore.HeapSizeBytes / 1048576.0,
                    gcAfter.HeapSizeBytes / 1048576.0,
                    lohBefore / 1048576.0,
                    lohFreeBefore / 1048576.0,
                    lohAfter / 1048576.0,
                    lohFreeAfter / 1048576.0));'''


def _once_lf(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding='utf-8').replace('\r\n', '\n')
    count = text.count(old)
    if count != 1:
        raise ValueError(f'{path}: expected 1 match for anchor, got {count}: {old[:80]!r}')
    updated = text.replace(old, new, 1)
    with path.open('w', encoding='utf-8', newline='\n') as handle:
        handle.write(updated)


def apply(source):
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise ValueError(f'adapt_ram_consolidation_gc_and_teardown: unexpected digest for {rel}: {actual} != {expected}')

    _once_lf(source / EMBEDDED_MEMORY, EM_FIELDS_OLD, EM_FIELDS_NEW)
    _once_lf(source / EMBEDDED_MEMORY, EM_NOTE_OLD, EM_NOTE_NEW)
    _once_lf(source / EMBEDDED_MEMORY, EM_WATCH_OLD, EM_WATCH_NEW)
    _once_lf(source / EMBEDDED_MEMORY, EM_POLL_OLD, EM_POLL_NEW)
    _once_lf(source / EMBEDDED_MEMORY, EM_STALL_FALLBACK_OLD, EM_STALL_FALLBACK_NEW)
    _once_lf(source / EMBEDDED_MEMORY, EM_COMPACT_GUARD_OLD, EM_COMPACT_GUARD_NEW)
    _once_lf(source / EMBEDDED_MEMORY, EM_HELPER_OLD, EM_HELPER_NEW)
    _once_lf(source / ARRAY_CACHE, TBAC_OLD, TBAC_NEW)
    _once_lf(source / GPU_CONTEXT, GC_COLD_GATE_OLD, GC_COLD_GATE_NEW)
    _once_lf(source / GPU_CONTEXT, GC_COLD_BUDGET_OLD, GC_COLD_BUDGET_NEW)
    _once_lf(source / THREADED_POOL, POOL_HEADER_OLD, POOL_HEADER_NEW)
    _once_lf(source / MEMORY_OWNER, MO_CLASS_HEADER_OLD, MO_CLASS_HEADER_NEW)
    _once_lf(source / MEMORY_OWNER, MO_ARRAY_POOL_LOCK_OLD, MO_ARRAY_POOL_LOCK_NEW)
    _once_lf(source / MEMORY_OWNER, MO_NATIVE_POOL_TIMER_OLD, MO_NATIVE_POOL_TIMER_NEW)
    _once_lf(source / MEMORY_OWNER, MO_NATIVE_THRESH_OLD, MO_NATIVE_THRESH_NEW)
    _once_lf(source / LIBRARY, LIB_TEARDOWN_OLD, LIB_TEARDOWN_NEW)

    return [source / rel for rel in BASELINE]
