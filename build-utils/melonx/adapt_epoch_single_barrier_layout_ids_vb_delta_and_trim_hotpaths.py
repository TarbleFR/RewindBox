"""MeloNX Lot 48 (IPA 914 / Lot 47 Segment 21 physical Deep Optimization, Hogwarts Legacy 0100F7E00C70E000):

- Preserve Lot 47's verified Cour de metamorphose visual fix and NanScrubCodeGenVersionStep (0x0002_0000) untouched so
  existing Hogwarts Legacy shader/Metal library caches stay 100% valid with zero forced recompilation.
- Axis D34 (Auto.cs, BufferHolder.cs, PipelineLayoutCache.cs, PipelineLayoutCacheEntry.cs, ShaderCollection.cs,
  DescriptorSetUpdater.cs):
  * DescriptorResourceEpoch.IsUnchanged: replace per-entry Thread.MemoryBarrier() + 3x Volatile.Read inside the ring
    scan (up to 63 full ARM64 dmb ish barriers per persistent lookup) with plain reads guarded by a 64-entry wraparound
    margin (RingMargin = 64) and a single trailing Thread.MemoryBarrier() + Volatile.Read(ref ring.Epoch).
  * Auto<T>.GetMirrorable & Auto<T>.Get(cbs, offset, size, write) + BufferHolder.HasPendingData / HasPendingOrActiveMirrors:
    compile-time-folded typeof(T) devirtualization skips IMirrorable<T> interface dispatch on the 99%+ non-mirrored
    unified-buffer/VB/IB/UBO bind path (~1.5M calls/5 s), keeping the mirror path out-of-line.
  * PipelineLayoutCache + PipelineLayoutCacheEntry: intern per-set compatibility IDs once at layout creation and store
    inline _compatId0..3 so CompatibleThroughSet executes 4 plain integer comparisons instead of virtual
    ResourceDescriptorCollection.Equals loops (~220k calls/5 s).
  * PipelineLayoutCacheEntry.GetNewDescriptorSetCollection & ShaderCollection.GetNewDescriptorSetCollection: inline
    the cache-hit fast path ((uint)index < (uint)list.Count) and outline borrow/allocation to GetNewDescriptorSetCollectionSlow.
  * ShaderCollection.HashDescriptorData: 4-lane unrolled ulong ILP mixer + SplitMix64 finalizer replacing serial FNV-1a.
  * DescriptorSetUpdater: allocate FeedbackLoopHazards only when isMainPipeline && _gd.IsAmdRdna3 (ChangeFeedbackLoop is
    strictly AMD RDNA 3 only), guard ClearUsage with FeedbackLoopHazards != null (eliminates ~598k dead TextureView
    _hazardUses cache-line touches/5 s on Apple Silicon), add inline ConvertStageFast(ShaderStage), use
    TryFastShaderReadNoHazard in InsertBindingBarriers, and widen Set 0 streaming stackalloc from 36 to 48 UBOs.
- Axis D35 (VertexBufferUpdater.cs, PipelineBase.cs, ThreadedPipeline.cs):
  * PipelineBase.SetRenderTargets: remove redundant SignalAttachmentChange() on identical-target active/inactive reuse
    paths so unchanged SetRenderTargets calls never trigger mid-pass AttachmentAutoFlush submits (111/5 s observed).
  * PipelineBase.SetIndexBuffer: early-return when _indexBuffer.Matches(...) is already true (keeps _selectedFirst/Count
    and avoids redundant vkCmdBindIndexBuffer).
  * PipelineBase.SignalCommandBufferChange + VertexBufferUpdater: dirty only _boundVertexBuffersMask | 1UL instead of
    all 33 VB slots across ~704 CB switches/5 s, add VertexBufferUpdater.InvalidateIfSubmissionChanged(Cbs) (preserving
    inline HelperShader restore elision), inline BindVertexBuffer, and remove per-bind GetSubmissionCount(cbIndex).
  * PipelineBase.UpdateFeedbackLoop: early-return false when !Gd.IsAmdRdna3 (~154k draws/5 s).
  * ThreadedPipeline: GPU.MainThread-only BufferDeletionEpoch-validated delta filters for SetVertexBuffers (~105k/5 s)
    and SetIndexBuffer.
- Axis D36 (PipelineLayoutCache.cs):
  * Raise DescriptorSetTrimPolicy.PressureDevicePercent from 10 to 14 to match iOS's observed 11-14% memoryWarning band
    so departed-zone/title-screen idle layouts retire after 25 s instead of 40 s, while keeping active-layout
    severePressure trim strictly at <= 3% device RAM or < 768 MiB process headroom.

No physical iPhone visual, FPS, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path


def _replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise RuntimeError(
            f'adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths: {label}: expected 1 match, found {count}'
        )
    return text.replace(old, new, 1)


AUTO = 'src/Ryujinx.Graphics.Vulkan/Auto.cs'
BH = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
PLC = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCache.cs'
PLCE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
SC = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DSU = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
VBU = 'src/Ryujinx.Graphics.Vulkan/VertexBufferUpdater.cs'
PB = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
TP = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedPipeline.cs'

BASELINE = {
    AUTO: '4c6f893e5d66997c4eaa52e00e37ab004f86c87a54ba8f778d8c4a91285f1d4e',
    BH: '235f209759b8e9c6d4739187a660757a1d15c9d6a9f623226e7fa90ce6b9ba00',
    PLC: '98350689920ee19a2bd229780c87fdaebbcfa3fd497b8f2d29e2a2c4eb4583ef',
    PLCE: '8c67ebb09d208f0a08d83f2de9764381ede91a835bf4af5bc30e97abb01baa2f',
    SC: '86f3409f5df47b08b36d08bd4a1cc7a1483458edd5373d4fe4b78648f063ed69',
    DSU: '68d893358e7828ed1189250eeb3e11e49c9c8fa0a70b40fad737b6135f870c50',
    VBU: '2f9bebebb3d61a4153edd5d8399be3d491662a91a11efcc1c5205f5f9acb787b',
    PB: '8f68cc83ba1f438bd03ee9367ffe298ac9435af8dd9f643205bead1728f463fc',
    TP: '62990f9d7535a17cc040efd0f7642e2065d38f6aae3574d38e99856b7637db43',
}

# 1. Auto.cs: single-barrier DescriptorResourceEpoch.IsUnchanged + devirtualized Auto<T>.GetMirrorable / Get
AUTO_RING_OLD = """        private const int RingSize = 4096;
        private const int RingMask = RingSize - 1;
        private const int BlockShift = 6;
        private const int BlockSize = 1 << BlockShift;
        private const int BlockMask = BlockSize - 1;
        private const int BlockCount = RingSize >> BlockShift;"""

AUTO_RING_NEW = """        private const int RingSize = 4096;
        private const int RingMask = RingSize - 1;
        private const int RingMargin = 64;
        private const int BlockShift = 6;
        private const int BlockSize = 1 << BlockShift;
        private const int BlockMask = BlockSize - 1;
        private const int BlockCount = RingSize >> BlockShift;"""

AUTO_ISUNCHANGED_OLD = """        internal static bool IsUnchanged(bool isBuffer, long slotEpoch, ulong slotMask, ReadOnlySpan<byte> slotData, long currentEpoch)
        {
            if (slotEpoch == currentEpoch)
            {
                return true;
            }

            long delta = currentEpoch - slotEpoch;
            if ((ulong)delta > RingSize)
            {
                return false;
            }

            Ring ring = isBuffer ? _bufferRing : _imageRing;

            for (long seq = slotEpoch + 1; seq <= currentEpoch;)
            {
                int idx = (int)seq & RingMask;

                if ((idx & BlockMask) == 0 && seq + BlockMask <= currentEpoch)
                {
                    int block = idx >> BlockShift;
                    long blockEnd = seq + BlockMask;
                    long be1 = Volatile.Read(ref ring.BlockEpochs[block]);
                    if (be1 == blockEnd)
                    {
                        ulong bm = Volatile.Read(ref ring.BlockMasks[block]);
                        Thread.MemoryBarrier();
                        long be2 = Volatile.Read(ref ring.BlockEpochs[block]);
                        if (be2 == blockEnd && (bm & slotMask) == 0)
                        {
                            seq += BlockSize;
                            continue;
                        }
                    }
                }

                long e1 = Volatile.Read(ref ring.EntryEpochs[idx]);
                if (e1 != seq)
                {
                    return false;
                }

                ulong m = Volatile.Read(ref ring.EntryMasks[idx]);
                ulong h = (m & slotMask) != 0 ? Volatile.Read(ref ring.EntryHandles[idx]) : 0;
                Thread.MemoryBarrier();
                long e2 = Volatile.Read(ref ring.EntryEpochs[idx]);
                if (e2 != seq)
                {
                    return false;
                }

                if ((m & slotMask) != 0 && (h == 0 || ContainsHandle(slotData, h)))
                {
                    return false;
                }

                seq++;
            }

            return true;
        }"""

AUTO_ISUNCHANGED_NEW = """        internal static bool IsUnchanged(bool isBuffer, long slotEpoch, ulong slotMask, ReadOnlySpan<byte> slotData, long currentEpoch)
        {
            if (slotEpoch == currentEpoch)
            {
                return true;
            }

            if (slotEpoch < 1)
            {
                return false;
            }

            long delta = currentEpoch - slotEpoch;
            if ((ulong)delta > RingSize - RingMargin)
            {
                return false;
            }

            // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): currentEpoch was
            // acquire-loaded after NoteDestroyed finalized every entry and complete block <= currentEpoch. Plain
            // loads remain race-free while ring.Epoch stays within RingSize - RingMargin of slotEpoch, verified by
            // one trailing full barrier + acquire load instead of up to 63 per-entry barriers.
            Ring ring = isBuffer ? _bufferRing : _imageRing;
            ulong[] blockMasks = ring.BlockMasks;
            ulong[] entryMasks = ring.EntryMasks;
            ulong[] entryHandles = ring.EntryHandles;

            for (long seq = slotEpoch + 1; seq <= currentEpoch;)
            {
                int idx = (int)seq & RingMask;

                if ((idx & BlockMask) == 0 && seq + BlockMask <= currentEpoch)
                {
                    if ((blockMasks[idx >> BlockShift] & slotMask) == 0)
                    {
                        seq += BlockSize;
                        continue;
                    }
                }

                ulong m = entryMasks[idx];
                if ((m & slotMask) != 0)
                {
                    ulong h = entryHandles[idx];
                    if (h == 0 || ContainsHandle(slotData, h))
                    {
                        return false;
                    }
                }

                seq++;
            }

            Thread.MemoryBarrier();
            long afterEpoch = Volatile.Read(ref ring.Epoch);
            return (ulong)(afterEpoch - slotEpoch) <= RingSize - RingMargin;
        }"""

AUTO_MIRROR_OLD = """        public T GetMirrorable(CommandBufferScoped cbs, ref int offset, int size, out bool mirrored)
        {
            Auto<T> mirror = _mirrorable.GetMirrorable(cbs, ref offset, size, out mirrored);
            mirror._waitable?.AddBufferUse(cbs.CommandBufferIndex, offset, size, false);
            return mirror.Get(cbs);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public T Get(CommandBufferScoped cbs, int offset, int size, bool write = false)
        {
            _mirrorable?.ClearMirrors(cbs, offset, size);
            _waitable?.AddBufferUse(cbs.CommandBufferIndex, offset, size, write);
            return Get(cbs);
        }"""

AUTO_MIRROR_NEW = """        // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): devirtualize the 99%+
        // non-mirrored BufferHolder fast path in GetMirrorable and Get(cbs, offset, size, write).
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public T GetMirrorable(CommandBufferScoped cbs, ref int offset, int size, out bool mirrored)
        {
            if (typeof(T) == typeof(DisposableBuffer) && _mirrorable is BufferHolder bh && !bh.HasPendingData)
            {
                mirrored = false;
                _waitable?.AddBufferUse(cbs.CommandBufferIndex, offset, size, false);
                return Get(cbs);
            }

            return GetMirrorableSlow(cbs, ref offset, size, out mirrored);
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        private T GetMirrorableSlow(CommandBufferScoped cbs, ref int offset, int size, out bool mirrored)
        {
            Auto<T> mirror = _mirrorable.GetMirrorable(cbs, ref offset, size, out mirrored);
            mirror._waitable?.AddBufferUse(cbs.CommandBufferIndex, offset, size, false);
            return mirror.Get(cbs);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public T Get(CommandBufferScoped cbs, int offset, int size, bool write = false)
        {
            if (_mirrorable != null)
            {
                if ((typeof(T) == typeof(DisposableBuffer) || typeof(T) == typeof(DisposableBufferView)) &&
                    _mirrorable is BufferHolder bh)
                {
                    if (bh.HasPendingOrActiveMirrors)
                    {
                        bh.ClearMirrors(cbs, offset, size);
                    }
                }
                else
                {
                    ClearMirrorsSlow(cbs, offset, size);
                }
            }

            _waitable?.AddBufferUse(cbs.CommandBufferIndex, offset, size, write);
            return Get(cbs);
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        private void ClearMirrorsSlow(CommandBufferScoped cbs, int offset, int size)
        {
            _mirrorable.ClearMirrors(cbs, offset, size);
        }"""

# 2. BufferHolder.cs: inline mirror/pending-data probes for Auto<T> devirtualization
BH_PENDING_OLD = """        private byte[][] _pendingPages;
        private int _pendingPageCount;"""

BH_PENDING_NEW = """        private byte[][] _pendingPages;
        private int _pendingPageCount;

        // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): inline fast-path probes for Auto<T>.
        internal bool HasPendingData
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => _pendingPageCount > 0;
        }

        internal bool HasPendingOrActiveMirrors
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => _pendingPageCount > 0 || (_mirrors != null && _mirrors.Count > 0);
        }"""

# 3. PipelineLayoutCache.cs: PressureDevicePercent 10 -> 14 + interned per-set compatibility IDs
PLC_PRESSURE_OLD = """        public static bool Enabled { get; set; } = true;
        internal const int PressureDevicePercent = 10;
        internal static int Epoch;"""

PLC_PRESSURE_NEW = """        public static bool Enabled { get; set; } = true;
        // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): match iOS's observed 11-14%
        // memoryWarning band so departed-zone idle layouts retire after 25 s instead of 40 s (active-layout trim
        // stays strictly gated on severePressure <= 3% device RAM or < 768 MiB headroom).
        internal const int PressureDevicePercent = 14;
        internal static int Epoch;"""

PLC_COMPAT_OLD = """        private readonly ConcurrentDictionary<PlceKey, PipelineLayoutCacheEntry> _plces;

        public PipelineLayoutCache()
        {
            _plces = new ConcurrentDictionary<PlceKey, PipelineLayoutCacheEntry>();
        }"""

PLC_COMPAT_NEW = """        private readonly struct SetCompatKey : IEquatable<SetCompatKey>
        {
            public readonly ResourceDescriptorCollection Descriptors;
            public readonly bool UpdateAfterBind;
            public readonly bool UsePushDescriptors;

            public SetCompatKey(ResourceDescriptorCollection descriptors, bool updateAfterBind, bool usePushDescriptors)
            {
                Descriptors = descriptors;
                UpdateAfterBind = updateAfterBind;
                UsePushDescriptors = usePushDescriptors;
            }

            public override int GetHashCode()
            {
                return HashCode.Combine(Descriptors, UpdateAfterBind, UsePushDescriptors);
            }

            public override bool Equals(object obj)
            {
                return obj is SetCompatKey other && Equals(other);
            }

            public bool Equals(SetCompatKey other)
            {
                return UpdateAfterBind == other.UpdateAfterBind &&
                    UsePushDescriptors == other.UsePushDescriptors &&
                    Descriptors.Equals(other.Descriptors);
            }
        }

        private readonly ConcurrentDictionary<PlceKey, PipelineLayoutCacheEntry> _plces;
        // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): intern per-set layout keys
        // once at layout creation so PipelineLayoutCacheEntry.CompatibleThroughSet compares plain integer IDs.
        private readonly ConcurrentDictionary<SetCompatKey, int> _setCompatIds;
        private int _nextSetCompatId;

        public PipelineLayoutCache()
        {
            _plces = new ConcurrentDictionary<PlceKey, PipelineLayoutCacheEntry>();
            _setCompatIds = new ConcurrentDictionary<SetCompatKey, int>();
        }

        internal int GetSetCompatId(ResourceDescriptorCollection descriptors, bool updateAfterBind, bool usePushDescriptors)
        {
            SetCompatKey key = new(descriptors, updateAfterBind, usePushDescriptors);
            if (_setCompatIds.TryGetValue(key, out int id))
            {
                return id;
            }

            return _setCompatIds.GetOrAdd(key, _ => System.Threading.Interlocked.Increment(ref _nextSetCompatId));
        }"""

PLC_DISPOSE_OLD = """                _plces.Clear();
            }
        }"""

PLC_DISPOSE_NEW = """                _plces.Clear();
                _setCompatIds.Clear();
            }
        }"""

# 4. PipelineLayoutCacheEntry.cs: inline _compatId0..3 + O(1) CompatibleThroughSet + inlined GetNewDescriptorSetCollection
PLCE_FIELDS_OLD = """        private readonly ReadOnlyCollection<ResourceDescriptorCollection> _setDescriptors;
        private readonly bool _usePushDescriptors;"""

PLCE_FIELDS_NEW = """        private readonly ReadOnlyCollection<ResourceDescriptorCollection> _setDescriptors;
        private readonly bool _usePushDescriptors;
        // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): interned per-set layout IDs.
        private readonly int[] _setCompatIds;
        private readonly int _compatId0;
        private readonly int _compatId1;
        private readonly int _compatId2;
        private readonly int _compatId3;
        private readonly int _compatCount;"""

PLCE_CTOR_OLD = """            DescriptorSetLayouts = layouts.DescriptorSetLayouts;
            DescriptorSetLayoutsUpdateAfterBind = layouts.DescriptorSetLayoutsUpdateAfterBind;
            PipelineLayout = layouts.PipelineLayout;"""

PLCE_CTOR_NEW = """            DescriptorSetLayouts = layouts.DescriptorSetLayouts;
            DescriptorSetLayoutsUpdateAfterBind = layouts.DescriptorSetLayoutsUpdateAfterBind;
            PipelineLayout = layouts.PipelineLayout;

            PipelineLayoutCache layoutCache = gd.PipelineLayoutCache;
            if (layoutCache != null && setDescriptors != null)
            {
                int setCount = setDescriptors.Count;
                _compatCount = setCount;
                int[] ids = new int[setCount];
                for (int setIndex = 0; setIndex < setCount; setIndex++)
                {
                    ids[setIndex] = layoutCache.GetSetCompatId(
                        setDescriptors[setIndex],
                        DescriptorSetLayoutsUpdateAfterBind[setIndex],
                        setIndex == 0 && usePushDescriptors);
                }

                _setCompatIds = ids;
                if (setCount > 0)
                {
                    _compatId0 = ids[0];
                }
                if (setCount > 1)
                {
                    _compatId1 = ids[1];
                }
                if (setCount > 2)
                {
                    _compatId2 = ids[2];
                }
                if (setCount > 3)
                {
                    _compatId3 = ids[3];
                }
            }"""

PLCE_COMPAT_OLD = """        internal int CompatibleThroughSet(PipelineLayoutCacheEntry other)
        {
            if (other == null)
            {
                return -1;
            }

            if (ReferenceEquals(this, other))
            {
                return DescriptorSetLayouts.Length - 1;
            }

            if (_setDescriptors == null || other._setDescriptors == null)
            {
                return -1;
            }"""

PLCE_COMPAT_NEW = """        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        internal int CompatibleThroughSet(PipelineLayoutCacheEntry other)
        {
            if (other == null)
            {
                return -1;
            }

            if (ReferenceEquals(this, other))
            {
                return DescriptorSetLayouts.Length - 1;
            }

            int[] ids = _setCompatIds;
            int[] otherIds = other._setCompatIds;
            if (ids != null && otherIds != null)
            {
                int minIds = Math.Min(_compatCount, other._compatCount);
                if (minIds <= 0 || _compatId0 != other._compatId0)
                {
                    return -1;
                }
                if (minIds == 1 || _compatId1 != other._compatId1)
                {
                    return 0;
                }
                if (minIds == 2 || _compatId2 != other._compatId2)
                {
                    return 1;
                }
                if (minIds == 3 || _compatId3 != other._compatId3)
                {
                    return 2;
                }
                if (minIds == 4)
                {
                    return 3;
                }

                int compat = 3;
                for (int setIndex = 4; setIndex < minIds; setIndex++)
                {
                    if (ids[setIndex] != otherIds[setIndex])
                    {
                        break;
                    }

                    compat = setIndex;
                }

                return compat;
            }

            if (_setDescriptors == null || other._setDescriptors == null)
            {
                return -1;
            }"""

PLCE_GETDS_OLD = """        public Auto<DescriptorSetCollection> GetNewDescriptorSetCollection(int setIndex, out bool isNew)
        {
            List<Auto<DescriptorSetCollection>> list = _currentDsCache[setIndex];
            int index = _dsCacheCursor[setIndex]++;
            if (index == list.Count)
            {
                // RewindBox (adapt_descriptor_set_sharing): a set of this layout no command buffer holds, from another
                // slot's list, before a new one. It was initialised when it was allocated: a reused set.
                if (TryBorrowDescriptorSet(setIndex, list))
                {
                    if (list.Count > _setWindowPeak[setIndex])
                    {
                        _setWindowPeak[setIndex] = list.Count;
                    }

                    isNew = false;
                    return list[index];
                }

                Auto<DescriptorSetCollection> dsc = _descriptorSetManager.AllocateDescriptorSet(
                    _gd.Api,
                    DescriptorSetLayouts[setIndex],
                    _poolSizes[setIndex],
                    setIndex,
                    _consumedDescriptorsPerSet[setIndex],
                    DescriptorSetLayoutsUpdateAfterBind[setIndex],
                    _rolloverPoolSizes[setIndex]);

                list.Add(dsc);
                _cachedSets++; // RewindBox (adapt_descriptor_set_trim)
                int totalForSet = ++_cachedSetsPerSet[setIndex];
                if (totalForSet > _setWindowPeak[setIndex])
                {
                    _setWindowPeak[setIndex] = totalForSet;
                }

                isNew = true;
                return dsc;
            }

            isNew = false;
            return list[index];
        }"""

PLCE_GETDS_NEW = """        // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): inline the cursor hit path.
        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        public Auto<DescriptorSetCollection> GetNewDescriptorSetCollection(int setIndex, out bool isNew)
        {
            List<Auto<DescriptorSetCollection>> list = _currentDsCache[setIndex];
            int index = _dsCacheCursor[setIndex]++;
            if ((uint)index < (uint)list.Count)
            {
                isNew = false;
                return list[index];
            }

            return GetNewDescriptorSetCollectionSlow(setIndex, list, index, out isNew);
        }

        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.NoInlining)]
        private Auto<DescriptorSetCollection> GetNewDescriptorSetCollectionSlow(
            int setIndex,
            List<Auto<DescriptorSetCollection>> list,
            int index,
            out bool isNew)
        {
            if (index == list.Count)
            {
                // RewindBox (adapt_descriptor_set_sharing): a set of this layout no command buffer holds, from another
                // slot's list, before a new one. It was initialised when it was allocated: a reused set.
                if (TryBorrowDescriptorSet(setIndex, list))
                {
                    if (list.Count > _setWindowPeak[setIndex])
                    {
                        _setWindowPeak[setIndex] = list.Count;
                    }

                    isNew = false;
                    return list[index];
                }

                Auto<DescriptorSetCollection> dsc = _descriptorSetManager.AllocateDescriptorSet(
                    _gd.Api,
                    DescriptorSetLayouts[setIndex],
                    _poolSizes[setIndex],
                    setIndex,
                    _consumedDescriptorsPerSet[setIndex],
                    DescriptorSetLayoutsUpdateAfterBind[setIndex],
                    _rolloverPoolSizes[setIndex]);

                list.Add(dsc);
                _cachedSets++; // RewindBox (adapt_descriptor_set_trim)
                int totalForSet = ++_cachedSetsPerSet[setIndex];
                if (totalForSet > _setWindowPeak[setIndex])
                {
                    _setWindowPeak[setIndex] = totalForSet;
                }

                isNew = true;
                return dsc;
            }

            isNew = false;
            return list[index];
        }"""

# 5. ShaderCollection.cs: inline GetNewDescriptorSetCollection + 4-lane ILP HashDescriptorData
SC_GETDS_OLD = """        public Auto<DescriptorSetCollection> GetNewDescriptorSetCollection(int setIndex, out bool isNew)
        {
            return _plce.GetNewDescriptorSetCollection(setIndex, out isNew);
        }"""

SC_GETDS_NEW = """        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        public Auto<DescriptorSetCollection> GetNewDescriptorSetCollection(int setIndex, out bool isNew)
        {
            return _plce.GetNewDescriptorSetCollection(setIndex, out isNew);
        }"""

SC_HASH_OLD = """        private static ulong HashDescriptorData(ReadOnlySpan<byte> data)
        {
            ulong hash = 14695981039346656037UL ^ (ulong)(uint)data.Length;
            ReadOnlySpan<ulong> words = System.Runtime.InteropServices.MemoryMarshal.Cast<byte, ulong>(data);

            for (int i = 0; i < words.Length; i++)
            {
                hash = (hash ^ words[i]) * 1099511628211UL;
            }

            int tailStart = words.Length * sizeof(ulong);
            for (int i = tailStart; i < data.Length; i++)
            {
                hash = (hash ^ data[i]) * 1099511628211UL;
            }

            return hash;
        }"""

SC_HASH_NEW = """        // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): 4-lane unrolled ILP
        // descriptor-data mixer breaking FNV-1a's serial multiply dependency chain on ARM64.
        private static ulong HashDescriptorData(ReadOnlySpan<byte> data)
        {
            const ulong Prime1 = 11400714785074694791UL;
            const ulong Prime2 = 14029467366897019727UL;
            const ulong Prime3 = 1609587929392839161UL;
            const ulong Prime4 = 9650029242287828579UL;
            const ulong Prime5 = 2870177450012600261UL;

            ReadOnlySpan<ulong> words = System.Runtime.InteropServices.MemoryMarshal.Cast<byte, ulong>(data);
            int i = 0;
            int len = words.Length;
            ulong h;

            if (len >= 4)
            {
                ulong v1 = unchecked(Prime1 + Prime2);
                ulong v2 = Prime2;
                ulong v3 = 0UL;
                ulong v4 = unchecked(0UL - Prime1);

                for (; i <= len - 4; i += 4)
                {
                    v1 = System.Numerics.BitOperations.RotateLeft(v1 + words[i] * Prime2, 31) * Prime1;
                    v2 = System.Numerics.BitOperations.RotateLeft(v2 + words[i + 1] * Prime2, 31) * Prime1;
                    v3 = System.Numerics.BitOperations.RotateLeft(v3 + words[i + 2] * Prime2, 31) * Prime1;
                    v4 = System.Numerics.BitOperations.RotateLeft(v4 + words[i + 3] * Prime2, 31) * Prime1;
                }

                h = System.Numerics.BitOperations.RotateLeft(v1, 1) +
                    System.Numerics.BitOperations.RotateLeft(v2, 7) +
                    System.Numerics.BitOperations.RotateLeft(v3, 12) +
                    System.Numerics.BitOperations.RotateLeft(v4, 18);
            }
            else
            {
                h = Prime5;
            }

            h += (ulong)(uint)data.Length;

            for (; i < len; i++)
            {
                ulong k = System.Numerics.BitOperations.RotateLeft(words[i] * Prime2, 31) * Prime1;
                h = System.Numerics.BitOperations.RotateLeft(h ^ k, 27) * Prime1 + Prime4;
            }

            int tailStart = len * sizeof(ulong);
            for (int t = tailStart; t < data.Length; t++)
            {
                h = System.Numerics.BitOperations.RotateLeft(h ^ (data[t] * Prime5), 11) * Prime1;
            }

            h ^= h >> 33;
            h *= Prime2;
            h ^= h >> 29;
            h *= Prime3;
            h ^= h >> 32;
            return h;
        }"""

# 6. DescriptorSetUpdater.cs: RDNA3-only FeedbackLoopHazards + ConvertStageFast + InsertBindingBarriers fast path + 48-UBO stackalloc
DSU_INIT_OLD = """            if (isMainPipeline)
            {
                FeedbackLoopHazards = [];
            }
        }"""

DSU_INIT_NEW = """            // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): ChangeFeedbackLoop is
            // AMD RDNA 3 only; leave FeedbackLoopHazards null on Apple Silicon/MoltenVK to skip dead hazard tracking.
            if (isMainPipeline && _gd.IsAmdRdna3)
            {
                FeedbackLoopHazards = [];
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private static PipelineStageFlags ConvertStageFast(ShaderStage stage)
        {
            return stage switch
            {
                ShaderStage.Fragment => PipelineStageFlags.FragmentShaderBit,
                ShaderStage.Vertex => PipelineStageFlags.VertexShaderBit,
                ShaderStage.Compute => PipelineStageFlags.ComputeShaderBit,
                ShaderStage.Geometry => PipelineStageFlags.GeometryShaderBit,
                ShaderStage.TessellationControl => PipelineStageFlags.TessellationControlShaderBit,
                ShaderStage.TessellationEvaluation => PipelineStageFlags.TessellationEvaluationShaderBit,
                _ => stage.ConvertToPipelineStageFlags(),
            };
        }"""

DSU_IBB_OLD = """            foreach (ResourceBindingSegment segment in _program.BindingSegments[PipelineBase.TextureSetIndex])
            {
                if (segment.Type == ResourceType.TextureAndSampler)
                {
                    if (!segment.IsArray)
                    {
                        for (int i = 0; i < segment.Count; i++)
                        {
                            ref var texture = ref _textureRefs[segment.Binding + i];
                            texture.View?.PrepareForUsage(cbs, texture.Stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);
                        }
                    }
                    else
                    {
                        ref var arrayRef = ref _textureArrayRefs[segment.Binding];
                        PipelineStageFlags stageFlags = arrayRef.Stage.ConvertToPipelineStageFlags();
                        arrayRef.Array?.QueueWriteToReadBarriers(cbs, stageFlags);
                    }
                }
            }

            foreach (ResourceBindingSegment segment in _program.BindingSegments[PipelineBase.ImageSetIndex])
            {
                if (segment.Type == ResourceType.Image)
                {
                    if (!segment.IsArray)
                    {
                        for (int i = 0; i < segment.Count; i++)
                        {
                            ref var image = ref _imageRefs[segment.Binding + i];
                            image.View?.PrepareForUsage(cbs, image.Stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);
                        }
                    }
                    else
                    {
                        ref var arrayRef = ref _imageArrayRefs[segment.Binding];
                        PipelineStageFlags stageFlags = arrayRef.Stage.ConvertToPipelineStageFlags();
                        arrayRef.Array?.QueueWriteToReadBarriers(cbs, stageFlags);
                    }
                }
            }

            for (int setIndex = PipelineBase.DescriptorSetLayouts; setIndex < _program.BindingSegments.Length; setIndex++)
            {
                ResourceBindingSegment[] bindingSegments = _program.BindingSegments[setIndex];

                if (bindingSegments.Length == 0)
                {
                    continue;
                }

                ResourceBindingSegment segment = bindingSegments[0];

                if (segment.IsArray)
                {
                    if (segment.Type is ResourceType.Texture or
                        ResourceType.Sampler or
                        ResourceType.TextureAndSampler or
                        ResourceType.BufferTexture)
                    {
                        ref ArrayRef<TextureArray> arrayRef = ref _textureArrayExtraRefs[setIndex - PipelineBase.DescriptorSetLayouts];
                        PipelineStageFlags stageFlags = arrayRef.Stage.ConvertToPipelineStageFlags();
                        arrayRef.Array?.QueueWriteToReadBarriers(cbs, stageFlags);
                    }
                    else if (segment.Type is ResourceType.Image or ResourceType.BufferImage)
                    {
                        ref ArrayRef<ImageArray> arrayRef = ref _imageArrayExtraRefs[setIndex - PipelineBase.DescriptorSetLayouts];
                        PipelineStageFlags stageFlags = arrayRef.Stage.ConvertToPipelineStageFlags();
                        arrayRef.Array?.QueueWriteToReadBarriers(cbs, stageFlags);
                    }
                }
            }"""

DSU_IBB_NEW = """            foreach (ResourceBindingSegment segment in _program.BindingSegments[PipelineBase.TextureSetIndex])
            {
                if (segment.Type == ResourceType.TextureAndSampler)
                {
                    if (!segment.IsArray)
                    {
                        for (int i = 0; i < segment.Count; i++)
                        {
                            ref var texture = ref _textureRefs[segment.Binding + i];
                            TextureView view = texture.View;
                            if (view != null)
                            {
                                PipelineStageFlags stageFlags = ConvertStageFast(texture.Stage);
                                if (!view.Storage.TryFastShaderReadNoHazard(stageFlags))
                                {
                                    view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                                }
                            }
                        }
                    }
                    else
                    {
                        ref var arrayRef = ref _textureArrayRefs[segment.Binding];
                        PipelineStageFlags stageFlags = ConvertStageFast(arrayRef.Stage);
                        arrayRef.Array?.QueueWriteToReadBarriers(cbs, stageFlags);
                    }
                }
            }

            foreach (ResourceBindingSegment segment in _program.BindingSegments[PipelineBase.ImageSetIndex])
            {
                if (segment.Type == ResourceType.Image)
                {
                    if (!segment.IsArray)
                    {
                        for (int i = 0; i < segment.Count; i++)
                        {
                            ref var image = ref _imageRefs[segment.Binding + i];
                            TextureView view = image.View;
                            if (view != null)
                            {
                                PipelineStageFlags stageFlags = ConvertStageFast(image.Stage);
                                if (!view.Storage.TryFastShaderReadNoHazard(stageFlags))
                                {
                                    view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                                }
                            }
                        }
                    }
                    else
                    {
                        ref var arrayRef = ref _imageArrayRefs[segment.Binding];
                        PipelineStageFlags stageFlags = ConvertStageFast(arrayRef.Stage);
                        arrayRef.Array?.QueueWriteToReadBarriers(cbs, stageFlags);
                    }
                }
            }

            for (int setIndex = PipelineBase.DescriptorSetLayouts; setIndex < _program.BindingSegments.Length; setIndex++)
            {
                ResourceBindingSegment[] bindingSegments = _program.BindingSegments[setIndex];

                if (bindingSegments.Length == 0)
                {
                    continue;
                }

                ResourceBindingSegment segment = bindingSegments[0];

                if (segment.IsArray)
                {
                    if (segment.Type is ResourceType.Texture or
                        ResourceType.Sampler or
                        ResourceType.TextureAndSampler or
                        ResourceType.BufferTexture)
                    {
                        ref ArrayRef<TextureArray> arrayRef = ref _textureArrayExtraRefs[setIndex - PipelineBase.DescriptorSetLayouts];
                        PipelineStageFlags stageFlags = ConvertStageFast(arrayRef.Stage);
                        arrayRef.Array?.QueueWriteToReadBarriers(cbs, stageFlags);
                    }
                    else if (segment.Type is ResourceType.Image or ResourceType.BufferImage)
                    {
                        ref ArrayRef<ImageArray> arrayRef = ref _imageArrayExtraRefs[setIndex - PipelineBase.DescriptorSetLayouts];
                        PipelineStageFlags stageFlags = ConvertStageFast(arrayRef.Stage);
                        arrayRef.Array?.QueueWriteToReadBarriers(cbs, stageFlags);
                    }
                }
            }"""

DSU_SETIMG_OLD = """                if (changed)
                {
                    _imageRefs[binding].View?.ClearUsage(FeedbackLoopHazards);
                    _imageRefs[binding] = default;
                    _bufferImageRefs[binding] = imageBuffer;
                    _bufferImageVersions[binding] = ver;
                }
            }
            else if (image is TextureView view)
            {
                ref ImageRef iRef = ref _imageRefs[binding];
                Auto<DisposableImageView> identityView = view.GetIdentityImageView();
                bool hadBuffer = _bufferImageRefs[binding] != null;

                if (ReferenceEquals(iRef.View, view))
                {
                    PipelineStageFlags stageFlags = stage.ConvertToPipelineStageFlags();
                    view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                    if (FeedbackLoopHazards != null && view.Storage.IsBound(view) && !FeedbackLoopHazards.Contains(view))
                    {
                        view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                    }

                    bool descriptorChanged = !ReferenceEquals(iRef.ImageView, identityView) || hadBuffer;
                    if (descriptorChanged || iRef.Stage != stage)
                    {
                        iRef = new ImageRef(stage, view, identityView);
                        if (hadBuffer)
                        {
                            _bufferImageRefs[binding] = null;
                            _bufferImageVersions[binding] = 0;
                        }
                    }

                    changed = descriptorChanged;
                }
                else
                {
                    iRef.View?.ClearUsage(FeedbackLoopHazards);
                    view.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);"""

DSU_SETIMG_NEW = """                if (changed)
                {
                    if (FeedbackLoopHazards != null)
                    {
                        _imageRefs[binding].View?.ClearUsage(FeedbackLoopHazards);
                    }
                    _imageRefs[binding] = default;
                    _bufferImageRefs[binding] = imageBuffer;
                    _bufferImageVersions[binding] = ver;
                }
            }
            else if (image is TextureView view)
            {
                ref ImageRef iRef = ref _imageRefs[binding];
                PipelineStageFlags stageFlags = ConvertStageFast(stage);
                Auto<DisposableImageView> identityView = view.GetIdentityImageView();
                bool hadBuffer = _bufferImageRefs[binding] != null;

                if (ReferenceEquals(iRef.View, view))
                {
                    if (!view.Storage.TryFastShaderReadNoHazard(stageFlags))
                    {
                        view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                        if (FeedbackLoopHazards != null && view.Storage.IsBound(view) && !FeedbackLoopHazards.Contains(view))
                        {
                            view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                        }
                    }

                    bool descriptorChanged = !ReferenceEquals(iRef.ImageView, identityView) || hadBuffer;
                    if (descriptorChanged || iRef.Stage != stage)
                    {
                        iRef = new ImageRef(stage, view, identityView);
                        if (hadBuffer)
                        {
                            _bufferImageRefs[binding] = null;
                            _bufferImageVersions[binding] = 0;
                        }
                    }

                    changed = descriptorChanged;
                }
                else
                {
                    if (FeedbackLoopHazards != null)
                    {
                        iRef.View?.ClearUsage(FeedbackLoopHazards);
                    }
                    if (!view.Storage.TryFastShaderReadNoHazard(stageFlags))
                    {
                        view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                    }"""

DSU_SETTEX_OLD = """                if (changed)
                {
                    _textureRefs[binding].View?.ClearUsage(FeedbackLoopHazards);
                    _textureRefs[binding] = default;
                    _bufferTextureRefs[binding] = textureBuffer;
                    _bufferTextureVersions[binding] = ver;
                }
            }
            else if (texture is TextureView view)
            {
                ref TextureRef iRef = ref _textureRefs[binding];
                PipelineStageFlags stageFlags = stage.ConvertToPipelineStageFlags();
                Auto<DisposableImageView> imageView = view.GetImageView();
                Auto<DisposableSampler> samplerAuto = ((SamplerHolder)sampler)?.GetSampler();
                bool hadBuffer = _bufferTextureRefs[binding] != null;

                if (ReferenceEquals(iRef.View, view))
                {
                    if (!view.Storage.TryFastShaderReadNoHazard(stageFlags))
                    {
                        view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                        if (FeedbackLoopHazards != null && view.Storage.IsBound(view) && !FeedbackLoopHazards.Contains(view))
                        {
                            view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                        }
                    }

                    if (ReferenceEquals(iRef.ImageView, imageView) &&
                        ReferenceEquals(iRef.Sampler, samplerAuto) &&
                        !hadBuffer)
                    {
                        if (iRef.Stage != stage)
                        {
                            iRef.Stage = stage;
                        }

                        return;
                    }

                    iRef = new TextureRef(stage, view, imageView, samplerAuto);
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                        _bufferTextureVersions[binding] = 0;
                    }
                }
                else
                {
                    iRef.View?.ClearUsage(FeedbackLoopHazards);
                    if (!view.Storage.TryFastShaderReadNoHazard(stageFlags))
                    {
                        view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                    }"""

DSU_SETTEX_NEW = """                if (changed)
                {
                    if (FeedbackLoopHazards != null)
                    {
                        _textureRefs[binding].View?.ClearUsage(FeedbackLoopHazards);
                    }
                    _textureRefs[binding] = default;
                    _bufferTextureRefs[binding] = textureBuffer;
                    _bufferTextureVersions[binding] = ver;
                }
            }
            else if (texture is TextureView view)
            {
                ref TextureRef iRef = ref _textureRefs[binding];
                PipelineStageFlags stageFlags = ConvertStageFast(stage);
                Auto<DisposableImageView> imageView = view.GetImageView();
                Auto<DisposableSampler> samplerAuto = ((SamplerHolder)sampler)?.GetSampler();
                bool hadBuffer = _bufferTextureRefs[binding] != null;

                if (ReferenceEquals(iRef.View, view))
                {
                    if (!view.Storage.TryFastShaderReadNoHazard(stageFlags))
                    {
                        view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                        if (FeedbackLoopHazards != null && view.Storage.IsBound(view) && !FeedbackLoopHazards.Contains(view))
                        {
                            view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                        }
                    }

                    if (ReferenceEquals(iRef.ImageView, imageView) &&
                        ReferenceEquals(iRef.Sampler, samplerAuto) &&
                        !hadBuffer)
                    {
                        if (iRef.Stage != stage)
                        {
                            iRef.Stage = stage;
                        }

                        return;
                    }

                    iRef = new TextureRef(stage, view, imageView, samplerAuto);
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                        _bufferTextureVersions[binding] = 0;
                    }
                }
                else
                {
                    if (FeedbackLoopHazards != null)
                    {
                        iRef.View?.ClearUsage(FeedbackLoopHazards);
                    }
                    if (!view.Storage.TryFastShaderReadNoHazard(stageFlags))
                    {
                        view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                    }"""

DSU_STACK_OLD = """                else if (template.Size <= 36 * Unsafe.SizeOf<DescriptorBufferInfo>())
                {
                    Span<DescriptorBufferInfo> stackBuf = stackalloc DescriptorBufferInfo[36];"""

DSU_STACK_NEW = """                else if (template.Size <= 48 * Unsafe.SizeOf<DescriptorBufferInfo>())
                {
                    Span<DescriptorBufferInfo> stackBuf = stackalloc DescriptorBufferInfo[48];"""

# 7. VertexBufferUpdater.cs: submission-change hook + inline BindVertexBuffer without per-bind GetSubmissionCount
VBU_BIND_OLD = """        public void BindVertexBuffer(CommandBufferScoped cbs, uint binding, VkBuffer buffer, ulong offset, ulong size, ulong stride)
        {
            nint cbHandle = cbs.CommandBuffer.Handle;
            int cbIndex = cbs.CommandBufferIndex;
            int submissionCount = _gd.CommandBufferPool?.GetSubmissionCount(cbIndex) ?? 0;

            if (cbHandle == 0 || _boundCbHandle != cbHandle || _boundCbIndex != cbIndex || _boundSubmissionCount != submissionCount)
            {
                _boundCbHandle = cbHandle;
                _boundCbIndex = cbIndex;
                _boundSubmissionCount = submissionCount;
                _boundMask = 0;
            }"""

VBU_BIND_NEW = """        // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): check recycled-slot
        // submission count once on SignalCommandBufferChange (preserving inline HelperShader restore elision)
        // instead of querying CommandBufferPool.GetSubmissionCount on every BindVertexBuffer call.
        internal void InvalidateIfSubmissionChanged(CommandBufferScoped cbs)
        {
            nint cbHandle = cbs.CommandBuffer.Handle;
            int cbIndex = cbs.CommandBufferIndex;
            int submissionCount = cbHandle != 0 ? (_gd.CommandBufferPool?.GetSubmissionCount(cbIndex) ?? 0) : 0;

            if (cbHandle == 0 || _boundCbHandle != cbHandle || _boundCbIndex != cbIndex || _boundSubmissionCount != submissionCount)
            {
                _boundCbHandle = cbHandle;
                _boundCbIndex = cbIndex;
                _boundSubmissionCount = submissionCount;
                _boundMask = 0;
            }
        }

        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        public void BindVertexBuffer(CommandBufferScoped cbs, uint binding, VkBuffer buffer, ulong offset, ulong size, ulong stride)
        {
            nint cbHandle = cbs.CommandBuffer.Handle;
            int cbIndex = cbs.CommandBufferIndex;

            if (cbHandle == 0 || _boundCbHandle != cbHandle || _boundCbIndex != cbIndex)
            {
                _boundCbHandle = cbHandle;
                _boundCbIndex = cbIndex;
                _boundSubmissionCount = cbHandle != 0 ? (_gd.CommandBufferPool?.GetSubmissionCount(cbIndex) ?? 0) : 0;
                _boundMask = 0;
            }"""

# 8. PipelineBase.cs: SetIndexBuffer match elision, identical SetRenderTargets no-flush, sparse VB dirty mask, RDNA3 fast return
PB_SETIB_OLD = """        public void SetIndexBuffer(BufferRange buffer, IndexType type)
        {
            if (buffer.Handle != BufferHandle.Null)
            {
                _indexBuffer = new IndexBufferState(buffer.Handle, buffer.Offset, buffer.Size, type.Convert());
            }
            else
            {
                _indexBuffer = IndexBufferState.Null;
            }

            _needsIndexBufferRebind = true;
        }"""

PB_SETIB_NEW = """        public void SetIndexBuffer(BufferRange buffer, IndexType type)
        {
            // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): keep bound state and
            // selected draw range when the exact same index buffer range and type are bound again.
            if (buffer.Handle != BufferHandle.Null)
            {
                Silk.NET.Vulkan.IndexType vkType = type.Convert();
                if (_indexBuffer.Matches(buffer.Handle, buffer.Offset, buffer.Size, vkType))
                {
                    return;
                }

                _indexBuffer = new IndexBufferState(buffer.Handle, buffer.Offset, buffer.Size, vkType);
            }
            else
            {
                if (_indexBuffer.Matches(BufferHandle.Null, 0, 0, Silk.NET.Vulkan.IndexType.Uint16))
                {
                    return;
                }

                _indexBuffer = IndexBufferState.Null;
            }

            _needsIndexBufferRebind = true;
        }"""

PB_SETRT_REUSE_OLD = """                    if (Gd.IsMoltenVk && CanKeepIdenticalColorPass &&
                        !_tfEnabled &&
                        _renderPassHadSuccessfulDraw && !_renderPassHadSkippedDraw &&
                        FramebufferParams.MatchesTargets(colors, depthStencil))
                    {
                        _bindingBarriersDirty = true;
                        UpdatePassDepthStencil();
                        SignalAttachmentChange();
                        return;
                    }
                }
                else if (_rpHolder != null && _framebuffer != null && _renderPass != null &&
                         FramebufferParams.MatchesTargets(colors, depthStencil))
                {
                    _bindingBarriersDirty = true;
                    _passWritesDepthStencil = false;
                    UpdatePassDepthStencil();
                    SignalAttachmentChange();
                    return;
                }"""

PB_SETRT_REUSE_NEW = """                    if (Gd.IsMoltenVk && CanKeepIdenticalColorPass &&
                        !_tfEnabled &&
                        _renderPassHadSuccessfulDraw && !_renderPassHadSkippedDraw &&
                        FramebufferParams.MatchesTargets(colors, depthStencil))
                    {
                        _bindingBarriersDirty = true;
                        UpdatePassDepthStencil();
                        return;
                    }
                }
                else if (_rpHolder != null && _framebuffer != null && _renderPass != null &&
                         FramebufferParams.MatchesTargets(colors, depthStencil))
                {
                    _bindingBarriersDirty = true;
                    _passWritesDepthStencil = false;
                    UpdatePassDepthStencil();
                    return;
                }"""

PB_SIGCB_OLD = """        protected void SignalCommandBufferChange()
        {
            _needsIndexBufferRebind = true;
            _needsTransformFeedbackBuffersRebind = true;
            _vertexBuffersDirty = ulong.MaxValue >> (64 - _vertexBuffers.Length);

            _descriptorSetUpdater.SignalCommandBufferChange();
            DynamicState.ForceAllDirty();
            _dynamicDirty = DynamicAll; // RewindBox (adapt_extended_dynamic_state): recorded only when dynamic
            _currentPipelineHandle = 0;
        }"""

PB_SIGCB_NEW = """        protected void SignalCommandBufferChange()
        {
            _needsIndexBufferRebind = true;
            _needsTransformFeedbackBuffersRebind = true;
            // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): dirty only the superset
            // of bound VB slots (+ slot 0 dummy) and refresh VertexBufferUpdater submission tracking once per switch.
            _vertexBuffersDirty = _boundVertexBuffersMask | 1UL;
            _vertexBufferUpdater.InvalidateIfSubmissionChanged(Cbs);

            _descriptorSetUpdater.SignalCommandBufferChange();
            DynamicState.ForceAllDirty();
            _dynamicDirty = DynamicAll; // RewindBox (adapt_extended_dynamic_state): recorded only when dynamic
            _currentPipelineHandle = 0;
        }"""

PB_FB_OLD = """        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private bool UpdateFeedbackLoop()
        {
            List<TextureView> hazards = _descriptorSetUpdater.FeedbackLoopHazards;"""

PB_FB_NEW = """        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private bool UpdateFeedbackLoop()
        {
            if (!Gd.IsAmdRdna3)
            {
                return false;
            }

            List<TextureView> hazards = _descriptorSetUpdater.FeedbackLoopHazards;"""

# 9. ThreadedPipeline.cs: GPU.MainThread-only BufferDeletionEpoch-validated delta filters for SetIndexBuffer & SetVertexBuffers
TP_FIELDS_OLD = """        private const int MaxCachedBufferBindings = 256;
        private CachedBufferSlot[] _uniformSlots = new CachedBufferSlot[64];
        private CachedBufferSlot[] _storageSlots = new CachedBufferSlot[64];
        private BufferAssignment[] _filteredAssignments = new BufferAssignment[32];"""

TP_FIELDS_NEW = """        private const int MaxCachedBufferBindings = 256;
        private CachedBufferSlot[] _uniformSlots = new CachedBufferSlot[64];
        private CachedBufferSlot[] _storageSlots = new CachedBufferSlot[64];
        private BufferAssignment[] _filteredAssignments = new BufferAssignment[32];

        // RewindBox (adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths): GPU.MainThread-only
        // BufferDeletionEpoch-validated delta cache for SetVertexBuffers and SetIndexBuffer.
        private VertexBufferDescriptor[] _lastVertexBuffers = new VertexBufferDescriptor[16];
        private int _lastVertexBufferCount;
        private ulong _lastVertexBuffersEpoch;
        private bool _lastVertexBuffersValid;

        private BufferRange _lastIndexBuffer;
        private IndexType _lastIndexType;
        private ulong _lastIndexBufferEpoch;
        private bool _lastIndexBufferValid;"""

TP_SETIB_OLD = """        public unsafe void SetIndexBuffer(BufferRange buffer, IndexType type)
        {
            _renderer.New<SetIndexBufferCommand>()->Set(buffer, type);
            _renderer.QueueCommand();
        }"""

TP_SETIB_NEW = """        public unsafe void SetIndexBuffer(BufferRange buffer, IndexType type)
        {
            ulong epoch = _renderer.BufferDeletionEpoch;
            if (_lastIndexBufferValid &&
                _lastIndexBufferEpoch == epoch &&
                _lastIndexType == type &&
                _lastIndexBuffer.Handle == buffer.Handle &&
                _lastIndexBuffer.Offset == buffer.Offset &&
                _lastIndexBuffer.Size == buffer.Size &&
                _lastIndexBuffer.Write == buffer.Write)
            {
                return;
            }

            _lastIndexBuffer = buffer;
            _lastIndexType = type;
            _lastIndexBufferEpoch = epoch;
            _lastIndexBufferValid = true;

            _renderer.New<SetIndexBufferCommand>()->Set(buffer, type);
            _renderer.QueueCommand();
        }"""

TP_SETVB_OLD = """        public unsafe void SetVertexBuffers(ReadOnlySpan<VertexBufferDescriptor> vertexBuffers)
        {
            _renderer.New<SetVertexBuffersCommand>()->Set(_renderer.CopySpan(vertexBuffers));
            _renderer.QueueCommand();
        }"""

TP_SETVB_NEW = """        public unsafe void SetVertexBuffers(ReadOnlySpan<VertexBufferDescriptor> vertexBuffers)
        {
            ulong epoch = _renderer.BufferDeletionEpoch;
            int count = vertexBuffers.Length;

            if (_lastVertexBuffersValid &&
                _lastVertexBuffersEpoch == epoch &&
                _lastVertexBufferCount == count)
            {
                bool allSame = true;
                for (int i = 0; i < count; i++)
                {
                    VertexBufferDescriptor cur = vertexBuffers[i];
                    VertexBufferDescriptor prev = _lastVertexBuffers[i];
                    if (cur.Buffer.Handle != prev.Buffer.Handle ||
                        cur.Buffer.Offset != prev.Buffer.Offset ||
                        cur.Buffer.Size != prev.Buffer.Size ||
                        cur.Buffer.Write != prev.Buffer.Write ||
                        cur.Stride != prev.Stride ||
                        cur.Divisor != prev.Divisor)
                    {
                        allSame = false;
                        break;
                    }
                }

                if (allSame)
                {
                    return;
                }
            }

            if (_lastVertexBuffers.Length < count)
            {
                _lastVertexBuffers = new VertexBufferDescriptor[count];
            }

            vertexBuffers.CopyTo(_lastVertexBuffers);
            _lastVertexBufferCount = count;
            _lastVertexBuffersEpoch = epoch;
            _lastVertexBuffersValid = true;

            _renderer.New<SetVertexBuffersCommand>()->Set(_renderer.CopySpan(vertexBuffers));
            _renderer.QueueCommand();
        }"""

PATCHES = {
    AUTO: [
        (AUTO_RING_OLD, AUTO_RING_NEW, 'DescriptorResourceEpoch RingMargin'),
        (AUTO_ISUNCHANGED_OLD, AUTO_ISUNCHANGED_NEW, 'DescriptorResourceEpoch single-barrier IsUnchanged'),
        (AUTO_MIRROR_OLD, AUTO_MIRROR_NEW, 'Auto<T> devirtualized GetMirrorable and Get'),
    ],
    BH: [
        (BH_PENDING_OLD, BH_PENDING_NEW, 'BufferHolder HasPendingData and HasPendingOrActiveMirrors'),
    ],
    PLC: [
        (PLC_PRESSURE_OLD, PLC_PRESSURE_NEW, 'DescriptorSetTrimPolicy PressureDevicePercent 10 -> 14'),
        (PLC_COMPAT_OLD, PLC_COMPAT_NEW, 'PipelineLayoutCache interned per-set compatibility IDs'),
        (PLC_DISPOSE_OLD, PLC_DISPOSE_NEW, 'PipelineLayoutCache clear _setCompatIds on dispose'),
    ],
    PLCE: [
        (PLCE_FIELDS_OLD, PLCE_FIELDS_NEW, 'PipelineLayoutCacheEntry inline compat ID fields'),
        (PLCE_CTOR_OLD, PLCE_CTOR_NEW, 'PipelineLayoutCacheEntry populate compat IDs in constructor'),
        (PLCE_COMPAT_OLD, PLCE_COMPAT_NEW, 'PipelineLayoutCacheEntry O(1) CompatibleThroughSet'),
        (PLCE_GETDS_OLD, PLCE_GETDS_NEW, 'PipelineLayoutCacheEntry inlined GetNewDescriptorSetCollection'),
    ],
    SC: [
        (SC_GETDS_OLD, SC_GETDS_NEW, 'ShaderCollection inline GetNewDescriptorSetCollection'),
        (SC_HASH_OLD, SC_HASH_NEW, 'ShaderCollection 4-lane ILP HashDescriptorData'),
    ],
    DSU: [
        (DSU_INIT_OLD, DSU_INIT_NEW, 'DescriptorSetUpdater RDNA3-only FeedbackLoopHazards + ConvertStageFast'),
        (DSU_IBB_OLD, DSU_IBB_NEW, 'DescriptorSetUpdater InsertBindingBarriers fast path + ConvertStageFast'),
        (DSU_SETIMG_OLD, DSU_SETIMG_NEW, 'DescriptorSetUpdater SetImage guarded ClearUsage + fast barrier + ConvertStageFast'),
        (DSU_SETTEX_OLD, DSU_SETTEX_NEW, 'DescriptorSetUpdater SetTextureAndSampler guarded ClearUsage + ConvertStageFast'),
        (DSU_STACK_OLD, DSU_STACK_NEW, 'DescriptorSetUpdater Set 0 streaming stackalloc 36 -> 48'),
    ],
    VBU: [
        (VBU_BIND_OLD, VBU_BIND_NEW, 'VertexBufferUpdater InvalidateIfSubmissionChanged + inline BindVertexBuffer'),
    ],
    PB: [
        (PB_SETIB_OLD, PB_SETIB_NEW, 'PipelineBase SetIndexBuffer match elision'),
        (PB_SETRT_REUSE_OLD, PB_SETRT_REUSE_NEW, 'PipelineBase identical SetRenderTargets skip SignalAttachmentChange'),
        (PB_SIGCB_OLD, PB_SIGCB_NEW, 'PipelineBase SignalCommandBufferChange sparse VB dirty + VBU submission check'),
        (PB_FB_OLD, PB_FB_NEW, 'PipelineBase UpdateFeedbackLoop RDNA3 early return'),
    ],
    TP: [
        (TP_FIELDS_OLD, TP_FIELDS_NEW, 'ThreadedPipeline VB/IB delta cache fields'),
        (TP_SETIB_OLD, TP_SETIB_NEW, 'ThreadedPipeline SetIndexBuffer delta filter'),
        (TP_SETVB_OLD, TP_SETVB_NEW, 'ThreadedPipeline SetVertexBuffers delta filter'),
    ],
}


def apply(source):
    source = Path(source)
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(
                f'adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths: baseline drift in {rel}: '
                f'expected {expected}, got {actual}'
            )
    for rel, edits in PATCHES.items():
        path = source / rel
        text = path.read_text(encoding='utf-8')
        for old, new, label in edits:
            text = _replace_once(text, old, new, f'{rel}: {label}')
        path.write_text(text, encoding='utf-8', newline='\n')
    return [source / rel for rel in BASELINE]


def _reverse(source):
    source = Path(source)
    for rel, edits in PATCHES.items():
        path = source / rel
        text = path.read_text(encoding='utf-8')
        for old, new, label in reversed(edits):
            text = _replace_once(text, new, old, f'reverse {rel}: {label}')
        path.write_text(text, encoding='utf-8', newline='\n')
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(
                f'adapt_epoch_single_barrier_layout_ids_vb_delta_and_trim_hotpaths: reverse drift in {rel}: '
                f'expected {expected}, got {actual}'
            )
    return [source / rel for rel in BASELINE]
