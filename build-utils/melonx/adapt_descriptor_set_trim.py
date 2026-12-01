"""Release the descriptor sets a pipeline layout no longer needs, so their Vulkan pools (MoltenVK argument buffers) go.

IPA 861 (private journals, Hogwarts Legacy, pid 8383, Core 9540bdcf; counts only). MoltenVK's own Metal memory line
counts 924 descriptor pool buffers (30 MiB) in the light first scene, 7 971 (136 MiB) 45 s after the heavy area starts and
8 797 (149 MiB) at the end; the engine journal counts 8 758 pools created and none destroyed. The device then has 4-7 % of
its memory available, the kernel decompresses 10 000-77 000 pages a second and the .NET collector trims its gen0 budget to
16 MiB after every gen1 (the 85 % device load rule). Earlier sessions put MoltenVK's CPU side of the same pools at
61-98 MiB of native heap.

Cause (PipelineLayoutCacheEntry, DescriptorSetManager): each pipeline layout keeps, per command buffer slot (16) and per
set, a list of descriptor sets that only grows. A slot's list holds as many sets as the busiest command buffer that slot
ever recorded with that layout (the 18 857 texture creations and 1 300 draws a frame of the heavy area's first seconds),
and a layout no draw uses any more keeps all of its sets for the session. A pool (8 sets, 17.9 KiB of argument buffer on
average) is destroyed only once all of its sets are released, which never happens while they sit in those lists.

Change (PipelineLayoutCacheEntry.cs, DescriptorSetManager.cs, ShaderCollection.cs, PipelineLayoutCache.cs,
VulkanRenderer.cs, Library.cs; EmbeddedGraphicsSettings.cs in native/melonx; every title, "descriptorSetTrim" true by
default, false keeps every list as before on the same binary):
- each list records the deepest cursor its slot reached (folded when the layout leaves a command buffer), a peak that
  loses a quarter at each visit of the trimmer;
- about once a second, on the thread that records the command buffers (VulkanRenderer.PreFrame, a command of the threaded
  renderer, in order with the draws), the trimmer visits the layouts. A layout no draw used for 30 s (10 s with 10 % of the
  device's memory available or less) releases every cached set and retires its open pools. A layout in use releases the
  tail of a slot's list beyond its peak plus a margin (half the peak and at least 8 sets; a quarter and 4 under pressure);
- the first sets of the slot a layout is still recording into (its cursor, while that slot's submission count is the one
  it last saw) are never released;
- at most 256 sets a visit (1 024 under pressure). A released set is destroyed by its pool once the last command buffer
  that used it completes (Auto reference counting, unchanged); a pool goes once all of its sets have gone;
- layouts a helper or effect program shares (minimal layouts: they may record on a background command buffer) are never
  trimmed; manual descriptor sets (texture arrays) are not touched;
- a slot that needs sets again allocates fresh ones (isNew: initialised, then written by the template, as any new set).
Journal: one Info line per 30 s that released something ("Descriptor set trim over N s: ..."), and the Vulkan memory
sample's pool totals gain "destroyed N".

Verified on the host (ad hoc, not committed per AGENTS.md): production Ryujinx.Graphics.Vulkan on Mesa lavapipe, Khronos
validation layer, 0 errors. 64 layouts with entry bursts: cached sets and live pools -63 %. Hogwarts-like workloads (1 500 to
3 000 layouts, Zipf use, 250 draws per command buffer, twelve zone cycles, with adapt_descriptor_first_pool): cached sets
-13 to -19 % (-6 % with a flatter use), live descriptor capacity -19 %, for 27-35 % more set and pool creations (layouts used
again after an idle trim); trimming only idle layouts keeps -14 % of capacity, the tails add the rest. MoltenVK sizes a pool's
argument buffer by its descriptors (no page per pool), so the Metal saving follows the capacity: projected -10 to -30 MiB of
IPA 861's 149 MiB of descriptor buffers, not measured on an iPhone: read the "descriptor pool buffers" of MoltenVK's Metal
memory line and the pool totals (created/destroyed) at a comparable point of the route. Fail closed on drift.
"""
import hashlib

from adapt_session import once

ENTRY = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
MANAGER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetManager.cs'
COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
CACHE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCache.cs'
RENDERER = 'src/Ryujinx.Graphics.Vulkan/VulkanRenderer.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
# The final preparation of Claude f7c8061e (Core 9540bdcf, IPA 861): the files as the earlier adapters leave them.
BASELINE = {
    ENTRY: '2ccaff626c06ad0f74a5a78916d67ca271619207bb565d4c7f1dc9d67a198710',
    MANAGER: 'ed00ca25614ba23abbb45a6956c32bd95f0754fa50fc07840fd14dd515cba907',
    COLLECTION: 'a599cb37ebd621068b5157d3bf02fe02e50fea96df57e82638930ae127e08c4a',
    CACHE: '3ab4fa765c1b96e816232c22538fe2e6ce54ec9df3171ff2ecc8f4efa8309a9f',
    RENDERER: 'b8bd9e5cc99a740acb3be39c1e1c0ef58d648b2bfa23049f23ad417115b1f9d1',
    LIBRARY: '810f16884f8e9362093ccc99dea741bee26ce6c77cfb0834f71a32019f18f489',
}

ENTRY_FIELDS = '''        private int _dsLastCbIndex;
        private int _dsLastSubmissionCount;

        // RewindBox (adapt_descriptor_set_trim): the deepest cursor each slot's list reached ([command buffer index * sets +
        // set], folded when the layout leaves a command buffer, a quarter lost at each visit of the trimmer), the trimmer's
        // epoch of the last use, the number of sets the lists hold, and whether a helper or effect program shares the layout
        // (minimal layouts may record on a background command buffer: never trimmed).
        private readonly int[] _slotPeak;
        private int _lastUseEpoch;
        private int _cachedSets;
        internal bool SharedWithHelper;'''

ENTRY_UPDATE_OLD = '''            if (_dsLastCbIndex != commandBufferIndex || _dsLastSubmissionCount != submissionCount)
            {
                _dsLastCbIndex = commandBufferIndex;
                _dsLastSubmissionCount = submissionCount;
                Array.Clear(_dsCacheCursor);
            }

            _currentDsCache = _dsCache[commandBufferIndex];
        }'''

ENTRY_UPDATE_NEW = '''            if (_dsLastCbIndex != commandBufferIndex || _dsLastSubmissionCount != submissionCount)
            {
                FoldSlotPeaks(); // RewindBox (adapt_descriptor_set_trim)
                _dsLastCbIndex = commandBufferIndex;
                _dsLastSubmissionCount = submissionCount;
                Array.Clear(_dsCacheCursor);
            }

            _currentDsCache = _dsCache[commandBufferIndex];
            _lastUseEpoch = DescriptorSetTrimPolicy.Epoch; // RewindBox (adapt_descriptor_set_trim)
        }

        // RewindBox (adapt_descriptor_set_trim): the cursors the layout reached in the command buffer it leaves.
        private void FoldSlotPeaks()
        {
            int sets = _dsCacheCursor.Length;
            int baseIndex = _dsLastCbIndex * sets;

            for (int set = 0; set < sets; set++)
            {
                if (_dsCacheCursor[set] > _slotPeak[baseIndex + set])
                {
                    _slotPeak[baseIndex + set] = _dsCacheCursor[set];
                }
            }
        }

        /// <summary>
        /// RewindBox (adapt_descriptor_set_trim): releases cached descriptor sets this layout no longer needs, at most
        /// <paramref name="budget"/>, on the thread that records the command buffers (between two commands). An idle layout
        /// (no use for <paramref name="idleEpochs"/> visits) releases all of them and retires its open pools; a layout in use
        /// releases the tail of each slot's list beyond its recent peak and a margin. The first sets of the slot it still
        /// records into stay. A released set is destroyed once the last command buffer that used it completes.
        /// </summary>
        internal int TrimDescriptorSets(int epoch, int idleEpochs, bool pressure, int budget, ref int idleLayouts)
        {
            if (SharedWithHelper || _cachedSets == 0 || budget <= 0)
            {
                return 0;
            }

            int sets = _dsCacheCursor.Length;
            bool idle = epoch - _lastUseEpoch >= idleEpochs;
            // The slot of the last command buffer that used this layout still records while its submission count is the one
            // seen then: its first sets (the cursors) may be bound in it.
            bool lastRecording = _gd.CommandBufferPool.GetSubmissionCount(_dsLastCbIndex) == _dsLastSubmissionCount;
            int released = 0;

            for (int cb = 0; cb < _dsCache.Length; cb++)
            {
                for (int set = 0; set < sets; set++)
                {
                    int peakIndex = cb * sets + set;
                    int peak = _slotPeak[peakIndex];
                    int inUse = 0;

                    if (cb == _dsLastCbIndex)
                    {
                        peak = Math.Max(peak, _dsCacheCursor[set]);
                        inUse = lastRecording ? _dsCacheCursor[set] : 0;
                    }

                    int keep = idle ? inUse : Math.Max(inUse, peak + (pressure ? Math.Max(4, peak >> 2) : Math.Max(8, peak >> 1)));
                    List<Auto<DescriptorSetCollection>> list = _dsCache[cb][set];
                    int count = Math.Min(list.Count - keep, budget - released);

                    if (count > 0)
                    {
                        int start = list.Count - count;

                        for (int index = start; index < list.Count; index++)
                        {
                            list[index].Dispose();
                        }

                        list.RemoveRange(start, count);
                        released += count;
                        _cachedSets -= count;
                    }

                    _slotPeak[peakIndex] -= _slotPeak[peakIndex] >> 2;
                }
            }

            if (idle && _cachedSets == 0)
            {
                // Nothing of this layout is listed any more: its open pools go once their issued sets have (texture array
                // sets keep their own references).
                _descriptorSetManager.RetireCurrentPools();
                idleLayouts++;
            }

            return released;
        }

        internal int CachedDescriptorSets => _cachedSets;'''


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name

    entry = source / ENTRY
    once(entry, '''        private int _dsLastCbIndex;
        private int _dsLastSubmissionCount;''', ENTRY_FIELDS)
    once(entry, '''            _dsCacheCursor = new int[setsCount];''', '''            _dsCacheCursor = new int[setsCount];
            _slotPeak = new int[CommandBufferPool.MaxCommandBuffers * setsCount]; // RewindBox (adapt_descriptor_set_trim)''')
    once(entry, ENTRY_UPDATE_OLD, ENTRY_UPDATE_NEW)
    once(entry, '''                list.Add(dsc);
                isNew = true;
                return dsc;''', '''                list.Add(dsc);
                _cachedSets++; // RewindBox (adapt_descriptor_set_trim)
                isNew = true;
                return dsc;''')

    manager = source / MANAGER
    once(manager, '''                if (remaining == 0)
                {
                    Api.DestroyDescriptorPool(Device, _pool, null);''', '''                if (remaining == 0)
                {
                    Interlocked.Increment(ref _poolsDestroyed); // RewindBox (adapt_descriptor_set_trim)
                    Api.DestroyDescriptorPool(Device, _pool, null);''')
    once(manager, '''        private static long _expandedPools;''', '''        private static long _expandedPools;
        private static long _poolsDestroyed; // RewindBox (adapt_descriptor_set_trim)''')
    once(manager, '''expanded {Interlocked.Read(ref _expandedPools)}";''',
         '''expanded {Interlocked.Read(ref _expandedPools)}, destroyed {Interlocked.Read(ref _poolsDestroyed)}";''')
    once(manager, '''        private DescriptorPoolHolder GetPool(''', '''        /// <summary>
        /// RewindBox (adapt_descriptor_set_trim): an idle layout gives its open pools back. Each one is destroyed once the sets
        /// it issued have been released; the next allocation creates a new pool, as the first one did.
        /// </summary>
        internal void RetireCurrentPools()
        {
            lock (_currentPools)
            {
                for (int index = 0; index < _currentPools.Length; index++)
                {
                    _currentPools[index]?.Dispose();
                    _currentPools[index] = null;
                }
            }
        }

        private DescriptorPoolHolder GetPool(''')

    collection = source / COLLECTION
    once(collection, '''            _plce = gd.PipelineLayoutCache.GetOrCreate(gd, device, sets, usePushDescriptors);
''', '''            _plce = gd.PipelineLayoutCache.GetOrCreate(gd, device, sets, usePushDescriptors);

            if (isMinimal)
            {
                // RewindBox (adapt_descriptor_set_trim): helper and effect programs may record on a background command buffer.
                _plce.SharedWithHelper = true;
            }
''')

    cache = source / CACHE
    once(cache, '''using System.Collections.ObjectModel;''', '''using System.Collections.ObjectModel;
using Ryujinx.Common.Logging;
using System.Diagnostics;''')
    once(cache, '''    class PipelineLayoutCache
    {''', '''    /// <summary>
    /// RewindBox (adapt_descriptor_set_trim): whether cached descriptor sets that a layout no longer needs are released
    /// ("descriptorSetTrim", every title, on by default), and the trimmer's epoch (one per visit, about one a second).
    /// </summary>
    public static class DescriptorSetTrimPolicy
    {
        public static bool Enabled { get; set; } = true;
        internal const int PressureDevicePercent = 10;
        internal static int Epoch;
    }

    class PipelineLayoutCache
    {''')
    once(cache, '''        protected virtual void Dispose(bool disposing)
        {''', '''        // RewindBox (adapt_descriptor_set_trim): the trimmer's schedule and the counters of its journal line.
        private long _nextTrimTicks;
        private long _trimJournalStart;
        private int _trimVisits;
        private long _trimSets;
        private int _trimIdleLayouts;

        /// <summary>
        /// RewindBox (adapt_descriptor_set_trim): about once a second, on the thread that records the command buffers.
        /// </summary>
        public void TrimDescriptorSetsIfDue()
        {
            if (!DescriptorSetTrimPolicy.Enabled)
            {
                return;
            }

            long now = Stopwatch.GetTimestamp();

            if (now < _nextTrimTicks)
            {
                return;
            }

            _nextTrimTicks = now + Stopwatch.Frequency;

            if (_trimJournalStart == 0)
            {
                _trimJournalStart = now;
            }

            int epoch = ++DescriptorSetTrimPolicy.Epoch;
            bool pressure = PipelineVariantJournal.DeviceAvailablePercent() <= DescriptorSetTrimPolicy.PressureDevicePercent;
            int budget = pressure ? 1024 : 256;
            int released = 0;
            long cached = 0;

            foreach (PipelineLayoutCacheEntry plce in _plces.Values)
            {
                if (released < budget)
                {
                    released += plce.TrimDescriptorSets(epoch, pressure ? 10 : 30, pressure, budget - released, ref _trimIdleLayouts);
                }

                cached += plce.CachedDescriptorSets;
            }

            _trimVisits++;
            _trimSets += released;

            if (now - _trimJournalStart >= Stopwatch.Frequency * 30)
            {
                if (_trimSets != 0)
                {
                    Logger.Info?.Print(LogClass.Gpu,
                        $"Descriptor set trim over {(now - _trimJournalStart) / Stopwatch.Frequency} s: {_trimVisits} visits, " +
                        $"{_trimSets} cached sets released ({_trimIdleLayouts} idle layouts emptied), {cached} cached now, " +
                        $"device {(pressure ? "short" : "not short")}; {DescriptorSetManager.PoolCreationTotals()} (adapt_descriptor_set_trim)");
                }

                _trimJournalStart = now;
                _trimVisits = 0;
                _trimSets = 0;
                _trimIdleLayouts = 0;
            }
        }

        protected virtual void Dispose(bool disposing)
        {''')

    renderer = source / RENDERER
    once(renderer, '''        public void PreFrame()
        {
            ThrowIfBackgroundPipelineFailed();

            SyncManager.Cleanup();
        }''', '''        public void PreFrame()
        {
            ThrowIfBackgroundPipelineFailed();

            SyncManager.Cleanup();

            // RewindBox (adapt_descriptor_set_trim): between two commands of the thread that records the command buffers.
            PipelineLayoutCache?.TrimDescriptorSetsIfDue();
        }''')

    library = source / LIBRARY
    once(library, '''            Ryujinx.Graphics.Vulkan.DrawWaitPolicy.Enabled = EmbeddedGraphics.DrawWaitPriority && hogwarts;''',
         '''            Ryujinx.Graphics.Vulkan.DrawWaitPolicy.Enabled = EmbeddedGraphics.DrawWaitPriority && hogwarts;
            // RewindBox (adapt_descriptor_set_trim): cached descriptor sets a layout no longer needs are released, so their pools
            // and MoltenVK argument buffers go ("descriptorSetTrim", every title, on by default).
            Ryujinx.Graphics.Vulkan.DescriptorSetTrimPolicy.Enabled = EmbeddedGraphics.DescriptorSetTrim;''')

    return [entry, manager, collection, cache, renderer, library]
