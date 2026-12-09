"""Lot 35 (Axes D & E): Cross-CB persistent descriptor sets (Sets 1/2/3), prefix-compatible layout retention,
MoltenVK aligned vertex-buffer fast path, mirror cap 256 KiB, deferred compute render-pass end, texture/image
same-binding fast path, strict-sync pacer alignment, and thermal throttle for speculative pipeline compiles.

Driven by physical Hogwarts Legacy segment 8 steady-state render-thread profile (IPA 903 / Lot 32, PID 7333):
- DrawIndexed: 1,549.4 ms / 5.05 s (draw prepare descriptors 1,243.3 ms: 293,138 writes / 5,062,162 descriptors
  across 749 CB submits, including 122,464 Set 1/2/3 writes wiped every 6.7 ms by DescriptorSetGeneration++).
- Same framebuffer re-entered after DrawIndexed (2,076), BufferSetData (270), SetProgram (119), CopyBuffer (37).
- SetVertexBuffers: 134,401 calls / 201.0 ms (100% excluded from aligned fast path on MoltenVK because
  VertexBufferAlignment == 4 failed the `< 2` guard).
- SetTextureAndSampler: 744,572 calls / 176.3 ms (unconditional 3-ref struct write barriers + ClearUsage/PrepareForUsage
  churn on unchanged bindings).
- CreateSync: 2,513 calls / 226.1 ms, 480 strict syncs / 749 submits (forced queued syncpoints didn't update
  StrictSyncPacer._lastStrictTicks, triggering back-to-back duplicate strict submits).
- Background computePipelineBuild: 114.1 s / 115 s continuous burn 15 min after launch with no thermal guard on
  purely speculative compiles.

Changes (9 already-tracked upstream files, zero title-specific hardcoding):
1. Auto.cs (D3):
   Add DescriptorResourceEpoch (ImageEpoch / BufferEpoch) incremented before _value.Dispose() in
   Auto<T>.DecrementReferenceCount() for DisposableImageView, DisposableSampler, DisposableBufferView, and
   DisposableBuffer (compile-time folded under NativeAOT: zero overhead on other Auto<T> types).
2. PipelineLayoutCacheEntry.cs (D3 + D4):
   - Store _setDescriptors and _usePushDescriptors and implement Vulkan spec 14.2.2 CompatibleThroughSet(other)
     (0 push constant ranges in PipelineLayoutFactory).
   - Add AllocatePersistentDescriptorSet(setIndex) and idle-trim-integrated persistent cache registry so
     persistent sets participate in TrimDescriptorSets and pool retirement on idle layouts (Axis B synergy).
3. ShaderCollection.cs (D3 + D4):
   - Expose LayoutEntry and CompatibleLayoutThroughSet(other).
   - Add bounded 2-way set-associative PersistentSetCache (8/4/2/1 slots for stride <= 256/1024/4096/16384 B)
     for Sets 1 (Storage), 2 (Texture), and 3 (Image), keyed by DescriptorResourceEpoch + hash + bytes.
     Rewrites idle persistent sets in place (zero pool churn), falls back to per-CB cache if all ways are in
     flight (zero write-while-in-flight), and leaves Set 0 (Uniform) on the per-CB ring.
4. DescriptorSetUpdater.cs (D2 + D3 + D4 + D5):
   - D2: Raise StorageBufferMaxMirrorable from 128 KiB (0x20000) to 256 KiB (0x40000).
   - D3: Use persistent descriptor sets for Sets 1/2/3 in UpdateAndBind with hash-preserving per-CB fallback.
   - D4: Track bound PipelineLayoutCacheEntry per bind point and retain prefix-compatible sets 0..N across
     SetProgram, BindDescriptorSetIfNeeded, and UpdateAndBindUniformBufferPd.
   - D5: Fast path for unchanged TextureView in SetTextureAndSampler / SetImage and skip redundant struct
     writes (GC card-table write barriers) when binding is unchanged.
5. PipelineBase.cs, VertexBufferState.cs, IndexBufferState.cs (D1 + D2):
   - D1: Fix SetVertexBuffers aligned fast path guard using max(VertexBufferAlignment, MaxBufferFormatScalarSize)
     so stride % 4 == 0 VBs on MoltenVK reuse bindings, update in-place via TryUpdateSameBuffer, avoid spurious
     pipelineChanged/SignalStateChange, and clear _vertexBuffersDirty when bound.
   - D2: Remove eager EndRenderPass() in SetProgram(compute) (DispatchCompute/DispatchComputeIndirect/ComputeBarrier
     ensure EndRenderPass before compute work) and raise VertexBufferMaxMirrorable / IndexBufferMaxMirrorable /
     VertexHandleBinding.MaxMirrorable from 128 KiB to 256 KiB.
6. GpuContext.cs (D6):
   - Update StrictSyncPacer._lastStrictTicks via NoteSubmitted() on every strict submission (including forced
     queued syncpoints) so back-to-back IncrementSyncpoint/SetReference calls coalesce properly.
7. BackgroundCompilationScheduler.cs (E1):
   - Pause purely speculative pipeline queue work (_highPriorityQueue, _prebuildQueue, _lowPriorityQueue) when
     AdaptiveCompileWorker.ThermalState() >= SuspendThermalState (Serious/Critical), rechecking every RecheckMs
     while never delaying _demandQueue or _shaderQueue.
"""
import hashlib
from pathlib import Path
from adapt_session import once

AUTO = 'src/Ryujinx.Graphics.Vulkan/Auto.cs'
PLCE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DS_UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
PIPELINE_BASE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
VB_STATE = 'src/Ryujinx.Graphics.Vulkan/VertexBufferState.cs'
IB_STATE = 'src/Ryujinx.Graphics.Vulkan/IndexBufferState.cs'
GPU_CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
BG_SCHEDULER = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'

BASELINE = {
    AUTO: '8d1c7b6c17c61ec05ce98eb1899c509d413ef7e6c2142e022da55feba4b51b39',
    PLCE: 'de3c070ebe78728c140e70dfbc717526fcc810b9771766f8385ba8a9378e1e4e',
    SHADER_COLLECTION: '32155d5eba9019483dd7e95a8140d746118a3bb588cb0f64909c6caafa46513f',
    DS_UPDATER: '1321d68358beee579e91d8173ebc6bc015a22721c756716ff730e1e5b60b260f',
    PIPELINE_BASE: 'bca0295289387316d05dbd2988f0ba49c26f6010dd1f757b9785b46aa691f76c',
    VB_STATE: '42637236b079dfeb87a3084d0a563d8ce1d5a18bb7d304e40f9b757e0a495eae',
    IB_STATE: 'e7e6edff9fbb7c207b191fbc03b299628f96e70989d7da22e514adfca60bca74',
    GPU_CONTEXT: 'b4d006b1c20844d3ef5b89245759a731a2f865014ef79f885bd0d84bcc47c688',
    BG_SCHEDULER: 'd2823e3996f6251d85ee5319d059a0921403f961df90198bcb4b3f40055795f5',
}


def apply(source: Path) -> list:
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == expected, f'{rel}: expected {expected}, got {actual}'

    # 1. Auto.cs (D3: DescriptorResourceEpoch invalidated before handle disposal)
    auto_file = source / AUTO
    once(
        auto_file,
        """namespace Ryujinx.Graphics.Vulkan
{
    interface IAuto""",
        """namespace Ryujinx.Graphics.Vulkan
{
    // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): monotonic epochs incremented before
    // underlying Vulkan resource handles are destroyed, guaranteeing cross-CB persistent descriptor sets never
    // match stale or recycled handles.
    internal static class DescriptorResourceEpoch
    {
        internal static long ImageEpoch = 1;
        internal static long BufferEpoch = 1;
    }

    interface IAuto""",
    )
    once(
        auto_file,
        """        public void DecrementReferenceCount()
        {
            if (Interlocked.Decrement(ref _referenceCount) == 0)
            {
                _value.Dispose();""",
        """        public void DecrementReferenceCount()
        {
            if (Interlocked.Decrement(ref _referenceCount) == 0)
            {
                // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): compile-time folded per
                // generic specialization; invalidates persistent descriptor caches before the Vulkan handle frees.
                if (typeof(T) == typeof(DisposableImageView) ||
                    typeof(T) == typeof(DisposableSampler) ||
                    typeof(T) == typeof(DisposableBufferView))
                {
                    Interlocked.Increment(ref DescriptorResourceEpoch.ImageEpoch);
                }
                else if (typeof(T) == typeof(DisposableBuffer))
                {
                    Interlocked.Increment(ref DescriptorResourceEpoch.BufferEpoch);
                }

                _value.Dispose();""",
    )

    # 2. PipelineLayoutCacheEntry.cs (D3: persistent descriptor allocation + idle trim; D4: prefix compatibility)
    plce = source / PLCE
    once(
        plce,
        """        private readonly int[] _consumedDescriptorsPerSet;
        private readonly DescriptorPoolSize[][] _poolSizes;
        private readonly DescriptorPoolSize[][] _rolloverPoolSizes;""",
        """        private readonly ReadOnlyCollection<ResourceDescriptorCollection> _setDescriptors;
        private readonly bool _usePushDescriptors;
        private readonly object _persistentCachesLock = new();
        private List<ShaderCollection.PersistentSetCache> _persistentCaches;
        private int _persistentCachedSets;

        private readonly int[] _consumedDescriptorsPerSet;
        private readonly DescriptorPoolSize[][] _poolSizes;
        private readonly DescriptorPoolSize[][] _rolloverPoolSizes;""",
    )
    once(
        plce,
        """        public PipelineLayoutCacheEntry(
            VulkanRenderer gd,
            Device device,
            ReadOnlyCollection<ResourceDescriptorCollection> setDescriptors,
            bool usePushDescriptors) : this(gd, device, setDescriptors.Count)
        {
            ResourceLayouts layouts = PipelineLayoutFactory.Create(gd, device, setDescriptors, usePushDescriptors);""",
        """        public PipelineLayoutCacheEntry(
            VulkanRenderer gd,
            Device device,
            ReadOnlyCollection<ResourceDescriptorCollection> setDescriptors,
            bool usePushDescriptors) : this(gd, device, setDescriptors.Count)
        {
            _setDescriptors = setDescriptors;
            _usePushDescriptors = usePushDescriptors;

            ResourceLayouts layouts = PipelineLayoutFactory.Create(gd, device, setDescriptors, usePushDescriptors);""",
    )
    once(
        plce,
        """            bool idle = epoch - _lastUseEpoch >= idleEpochs;
            if (_cachedSets == 0 && !idle)
            {
                return 0;
            }""",
        """            bool idle = epoch - _lastUseEpoch >= idleEpochs;
            if (_cachedSets == 0 && _persistentCachedSets == 0 && !idle)
            {
                return 0;
            }""",
    )
    once(
        plce,
        """            if (idle && _cachedSets == 0)
            {
                // RewindBox (adapt_native_loh_image_pools_and_ram_trims): drain completed fences and release any""",
        """            if (_persistentCachedSets > 0 && released < budget)
            {
                lock (_persistentCachesLock)
                {
                    if (_persistentCaches != null)
                    {
                        for (int i = 0; i < _persistentCaches.Count && released < budget; i++)
                        {
                            ShaderCollection.PersistentSetCache persistent = _persistentCaches[i];
                            if (idle || epoch - persistent.LastUseEpoch >= idleEpochs)
                            {
                                int freed = persistent.ReleaseAll();
                                if (freed > 0)
                                {
                                    _persistentCachedSets -= freed;
                                    released += freed;
                                }
                            }
                        }
                    }
                }
            }

            if (idle && _cachedSets == 0 && _persistentCachedSets == 0)
            {
                // RewindBox (adapt_native_loh_image_pools_and_ram_trims): drain completed fences and release any""",
    )
    once(
        plce,
        """        internal int CachedDescriptorSets => _cachedSets;""",
        """        internal int CachedDescriptorSets => _cachedSets + _persistentCachedSets;

        /// <summary>
        /// RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): Vulkan spec 14.2.2 prefix
        /// compatibility (PipelineLayoutFactory declares zero push constant ranges). Returns the highest set index
        /// whose layout prefix 0..N matches identically, or -1 if even set 0 differs.
        /// </summary>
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

            if (_setDescriptors == null || other._setDescriptors == null)
            {
                return -1;
            }

            int minCount = Math.Min(_setDescriptors.Count, other._setDescriptors.Count);
            int compatible = -1;

            for (int setIndex = 0; setIndex < minCount; setIndex++)
            {
                if (setIndex == 0 && _usePushDescriptors != other._usePushDescriptors)
                {
                    break;
                }

                if (DescriptorSetLayoutsUpdateAfterBind[setIndex] != other.DescriptorSetLayoutsUpdateAfterBind[setIndex] ||
                    !_setDescriptors[setIndex].Equals(other._setDescriptors[setIndex]))
                {
                    break;
                }

                compatible = setIndex;
            }

            return compatible;
        }

        internal Auto<DescriptorSetCollection> AllocatePersistentDescriptorSet(int setIndex)
        {
            Auto<DescriptorSetCollection> dsc = _descriptorSetManager.AllocateDescriptorSet(
                _gd.Api,
                DescriptorSetLayouts[setIndex],
                _poolSizes[setIndex],
                setIndex,
                _consumedDescriptorsPerSet[setIndex],
                DescriptorSetLayoutsUpdateAfterBind[setIndex],
                _rolloverPoolSizes[setIndex]);

            lock (_persistentCachesLock)
            {
                _persistentCachedSets++;
            }

            return dsc;
        }

        internal void RegisterPersistentCache(ShaderCollection.PersistentSetCache cache)
        {
            lock (_persistentCachesLock)
            {
                (_persistentCaches ??= []).Add(cache);
            }
        }

        internal void UnregisterPersistentCache(ShaderCollection.PersistentSetCache cache)
        {
            lock (_persistentCachesLock)
            {
                _persistentCaches?.Remove(cache);
                int freed = cache.ReleaseAll();
                if (freed > 0)
                {
                    _persistentCachedSets -= freed;
                }
            }
        }""",
    )
    once(
        plce,
        """                for (int i = 0; i < _manualDsCache.Length; i++)
                {""",
        """                lock (_persistentCachesLock)
                {
                    if (_persistentCaches != null)
                    {
                        for (int i = 0; i < _persistentCaches.Count; i++)
                        {
                            _persistentCachedSets -= _persistentCaches[i].ReleaseAll();
                        }

                        _persistentCaches.Clear();
                    }
                }

                for (int i = 0; i < _manualDsCache.Length; i++)
                {""",
    )

    # 3. ShaderCollection.cs (D3: cross-CB persistent Sets 1/2/3 cache; D4: layout entry & prefix helper)
    sc = source / SHADER_COLLECTION
    once(
        sc,
        """        public PipelineLayout PipelineLayout => _plce.PipelineLayout;
        public bool CanBindWhileIncomplete => CompilesInBackground && AllowAsyncCompileSkip;""",
        """        public PipelineLayout PipelineLayout => _plce.PipelineLayout;
        internal PipelineLayoutCacheEntry LayoutEntry => _plce;
        public bool CanBindWhileIncomplete => CompilesInBackground && AllowAsyncCompileSkip;""",
    )
    once(
        sc,
        """        private const int MaxWrittenDescriptorData = 16 * 1024;
        private WrittenSetCache[] _writtenCaches;""",
        """        private const int MaxWrittenDescriptorData = 16 * 1024;
        private WrittenSetCache[] _writtenCaches;
        // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): cross-CB persistent descriptor sets
        // for Sets 1 (Storage), 2 (Texture), and 3 (Image), bounded per shader and integrated with TrimDescriptorSets.
        private PersistentSetCache[] _persistentCaches;

        internal sealed class PersistentSetCache
        {
            public readonly Auto<DescriptorSetCollection>[] Sets;
            public readonly ulong[] Hashes;
            public readonly byte[] Valid;
            public readonly byte[] Data;
            public readonly byte[] PairVictim;
            public readonly int Stride;
            public readonly int PairMask;
            public long Epoch;
            public int LastUseEpoch;

            public PersistentSetCache(int capacity, int stride, long epoch)
            {
                Sets = new Auto<DescriptorSetCollection>[capacity];
                Hashes = new ulong[capacity];
                Valid = new byte[capacity];
                Data = stride > 0 ? new byte[capacity * stride] : Array.Empty<byte>();
                int pairs = capacity >= 2 ? capacity >> 1 : 1;
                PairVictim = new byte[pairs];
                PairMask = pairs - 1;
                Stride = stride;
                Epoch = epoch;
                LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
            }

            internal int ReleaseAll()
            {
                int freed = 0;
                for (int i = 0; i < Sets.Length; i++)
                {
                    Auto<DescriptorSetCollection> set = Sets[i];
                    if (set != null)
                    {
                        Sets[i] = null;
                        set.Dispose();
                        freed++;
                    }

                    Valid[i] = 0;
                }

                return freed;
            }
        }""",
    )
    once(
        sc,
        """        public Auto<DescriptorSetCollection> FindWrittenDescriptorSet(int setIndex, ReadOnlySpan<byte> data, out ulong hash)
        {
            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                hash = 0;
                return null;
            }

            hash = HashDescriptorData(data);

            WrittenSetCache[] caches = _writtenCaches;""",
        """        public Auto<DescriptorSetCollection> FindWrittenDescriptorSet(int setIndex, ReadOnlySpan<byte> data, out ulong hash)
        {
            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                hash = 0;
                return null;
            }

            hash = HashDescriptorData(data);

            return FindWrittenDescriptorSetWithHash(setIndex, data, hash);
        }

        internal Auto<DescriptorSetCollection> FindWrittenDescriptorSetWithHash(int setIndex, ReadOnlySpan<byte> data, ulong hash)
        {
            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                return null;
            }

            WrittenSetCache[] caches = _writtenCaches;""",
    )
    once(
        sc,
        """        private static int WrittenSetSlotCapacity(int length)""",
        """        internal Auto<DescriptorSetCollection> TryGetPersistentDescriptorSet(
            int setIndex,
            ReadOnlySpan<byte> data,
            out ulong hash,
            out bool hit,
            out bool isNew,
            out int slot)
        {
            hit = false;
            isNew = false;
            slot = -1;

            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                hash = 0;
                return null;
            }

            hash = HashDescriptorData(data);

            if (data.Length <= 0 ||
                (uint)setIndex >= (uint)_plce.DescriptorSetLayoutsUpdateAfterBind.Length ||
                _plce.DescriptorSetLayoutsUpdateAfterBind[setIndex])
            {
                return null;
            }

            long epoch = setIndex == PipelineBase.StorageSetIndex
                ? Volatile.Read(ref DescriptorResourceEpoch.BufferEpoch)
                : Volatile.Read(ref DescriptorResourceEpoch.ImageEpoch);

            PersistentSetCache[] caches = _persistentCaches ??= new PersistentSetCache[Templates.Length];
            PersistentSetCache cache = caches[setIndex];

            if (cache == null || cache.Stride != data.Length)
            {
                if (cache != null)
                {
                    _plce.UnregisterPersistentCache(cache);
                }

                cache = new PersistentSetCache(PersistentSetSlotCapacity(data.Length), data.Length, epoch);
                caches[setIndex] = cache;
                _plce.RegisterPersistentCache(cache);
            }
            else if (cache.Epoch != epoch)
            {
                // Keep allocated Vulkan sets for zero-pool-churn in-place rewrite once idle.
                cache.Epoch = epoch;
                Array.Clear(cache.Valid);
            }

            int stride = cache.Stride;
            Auto<DescriptorSetCollection>[] sets = cache.Sets;
            ulong[] hashes = cache.Hashes;
            byte[] valid = cache.Valid;
            byte[] buffer = cache.Data;
            CommandBufferPool cbp = _gd.CommandBufferPool;

            if (sets.Length == 1)
            {
                Auto<DescriptorSetCollection> single = sets[0];
                if (valid[0] != 0 && single != null && hashes[0] == hash &&
                    data.SequenceEqual(buffer.AsSpan(0, stride)))
                {
                    cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                    hit = true;
                    return single;
                }

                if (single == null)
                {
                    single = _plce.AllocatePersistentDescriptorSet(setIndex);
                    sets[0] = single;
                    valid[0] = 0;
                    isNew = true;
                    slot = 0;
                    return single;
                }

                if (!single.HasRentedCommandBufferDependency(cbp))
                {
                    valid[0] = 0;
                    slot = 0;
                    return single;
                }

                return null;
            }

            int pair = (int)(hash ^ (hash >> 32)) & cache.PairMask;
            int baseSlot = pair << 1;

            Auto<DescriptorSetCollection> way0 = sets[baseSlot];
            if (valid[baseSlot] != 0 && way0 != null && hashes[baseSlot] == hash &&
                data.SequenceEqual(buffer.AsSpan(baseSlot * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way0;
            }

            Auto<DescriptorSetCollection> way1 = sets[baseSlot + 1];
            if (valid[baseSlot + 1] != 0 && way1 != null && hashes[baseSlot + 1] == hash &&
                data.SequenceEqual(buffer.AsSpan((baseSlot + 1) * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way1;
            }

            // Pick a target slot that is either unallocated or idle (not referenced by any in-flight CB).
            int target = -1;
            if (valid[baseSlot] == 0 && (way0 == null || !way0.HasRentedCommandBufferDependency(cbp)))
            {
                target = baseSlot;
            }
            else if (valid[baseSlot + 1] == 0 && (way1 == null || !way1.HasRentedCommandBufferDependency(cbp)))
            {
                target = baseSlot + 1;
            }
            else
            {
                int victimOffset = cache.PairVictim[pair];
                int first = baseSlot + victimOffset;
                int second = baseSlot + (victimOffset ^ 1);
                Auto<DescriptorSetCollection> firstSet = sets[first];
                Auto<DescriptorSetCollection> secondSet = sets[second];

                if (firstSet == null || !firstSet.HasRentedCommandBufferDependency(cbp))
                {
                    target = first;
                    cache.PairVictim[pair] = (byte)(victimOffset ^ 1);
                }
                else if (secondSet == null || !secondSet.HasRentedCommandBufferDependency(cbp))
                {
                    target = second;
                    cache.PairVictim[pair] = (byte)victimOffset;
                }
            }

            if (target < 0)
            {
                // Both persistent slots in this pair are still in flight: fall back to per-CB cache.
                return null;
            }

            Auto<DescriptorSetCollection> chosen = sets[target];
            if (chosen == null)
            {
                chosen = _plce.AllocatePersistentDescriptorSet(setIndex);
                sets[target] = chosen;
                isNew = true;
            }

            valid[target] = 0;
            slot = target;
            return chosen;
        }

        internal void CommitPersistentDescriptorSet(int setIndex, int slot, ReadOnlySpan<byte> data, ulong hash)
        {
            PersistentSetCache cache = _persistentCaches?[setIndex];
            if (cache == null || (uint)slot >= (uint)cache.Sets.Length || cache.Stride != data.Length)
            {
                return;
            }

            data.CopyTo(cache.Data.AsSpan(slot * cache.Stride, cache.Stride));
            cache.Hashes[slot] = hash;
            cache.Valid[slot] = 1;
            cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
        }

        private static int PersistentSetSlotCapacity(int length)
        {
            if (length <= 256)
            {
                return 8;
            }

            if (length <= 1024)
            {
                return 4;
            }

            if (length <= 4096)
            {
                return 2;
            }

            return 1;
        }

        private static int WrittenSetSlotCapacity(int length)""",
    )
    once(
        sc,
        """        public bool HasSameLayout(ShaderCollection other)
        {
            return other != null && _plce == other._plce;
        }""",
        """        public bool HasSameLayout(ShaderCollection other)
        {
            return other != null && _plce == other._plce;
        }

        internal int CompatibleLayoutThroughSet(ShaderCollection other)
        {
            return other != null ? _plce.CompatibleThroughSet(other._plce) : -1;
        }""",
    )
    once(
        sc,
        """                _disposed = true;
                _writtenCaches = null;""",
        """                _disposed = true;
                _writtenCaches = null;

                PersistentSetCache[] persistentCaches = _persistentCaches;
                _persistentCaches = null;
                if (persistentCaches != null)
                {
                    for (int i = 0; i < persistentCaches.Length; i++)
                    {
                        if (persistentCaches[i] != null)
                        {
                            _plce.UnregisterPersistentCache(persistentCaches[i]);
                        }
                    }
                }""",
    )

    # 4. DescriptorSetUpdater.cs (D2: 256 KiB SSBO mirror cap; D3: persistent Sets 1/2/3; D4: prefix-compatible
    #    layout retention; D5: same-view fast path & skip redundant GC write barriers)
    dsu = source / DS_UPDATER
    once(
        dsu,
        """        // RewindBox (adapt_mirror_pages_and_pass_paths): match VertexBufferMaxMirrorable / IndexBufferMaxMirrorable
        // (128 KiB) for read-only SSBOs so pending writes mirror into StagingBuffer instead of ending the render pass.
        private const ulong StorageBufferMaxMirrorable = 0x20000;""",
        """        // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): 256 KiB mirror cap matches
        // DeviceLocalSizeThreshold (and StagingBuffer falls back cleanly when full), eliminating mid-pass splits on
        // 128-256 KiB dynamic buffers.
        private const ulong StorageBufferMaxMirrorable = 0x40000;""",
    )
    once(
        dsu,
        """        private nint _boundGraphicsCbHandle;
        private ulong _boundGraphicsLayoutHandle;
        private ulong[] _boundGraphicsSets = new ulong[16];
        private nint _boundComputeCbHandle;
        private ulong _boundComputeLayoutHandle;
        private ulong[] _boundComputeSets = new ulong[16];""",
        """        private nint _boundGraphicsCbHandle;
        private PipelineLayoutCacheEntry _boundGraphicsPlce;
        private ulong[] _boundGraphicsSets = new ulong[16];
        private nint _boundComputeCbHandle;
        private PipelineLayoutCacheEntry _boundComputePlce;
        private ulong[] _boundComputeSets = new ulong[16];""",
    )
    once(
        dsu,
        """        private void InvalidateBoundDescriptorSets()
        {
            _boundGraphicsCbHandle = 0;
            _boundGraphicsLayoutHandle = 0;
            _boundComputeCbHandle = 0;
            _boundComputeLayoutHandle = 0;
            _dummyReferencedCbHandle = 0;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void BindDescriptorSetIfNeeded(
            CommandBufferScoped cbs,
            PipelineBindPoint pbp,
            PipelineLayout layout,
            int setIndex,
            DescriptorSet[] sets)
        {
            nint cbHandle = cbs.CommandBuffer.Handle;
            ulong layoutHandle = layout.Handle;

            if (sets.Length == 1 && (uint)setIndex < 64u)
            {
                ulong setHandle = sets[0].Handle;
                if (pbp == PipelineBindPoint.Graphics)
                {
                    if (_boundGraphicsCbHandle != cbHandle || _boundGraphicsLayoutHandle != layoutHandle)
                    {
                        Array.Clear(_boundGraphicsSets);
                        _boundGraphicsCbHandle = cbHandle;
                        _boundGraphicsLayoutHandle = layoutHandle;
                    }

                    if (setIndex >= _boundGraphicsSets.Length)
                    {
                        Array.Resize(ref _boundGraphicsSets, setIndex + 8);
                    }

                    if (_boundGraphicsSets[setIndex] == setHandle && setHandle != 0)
                    {
                        return;
                    }

                    _boundGraphicsSets[setIndex] = setHandle;
                }
                else if (pbp == PipelineBindPoint.Compute)
                {
                    if (_boundComputeCbHandle != cbHandle || _boundComputeLayoutHandle != layoutHandle)
                    {
                        Array.Clear(_boundComputeSets);
                        _boundComputeCbHandle = cbHandle;
                        _boundComputeLayoutHandle = layoutHandle;
                    }

                    if (setIndex >= _boundComputeSets.Length)
                    {
                        Array.Resize(ref _boundComputeSets, setIndex + 8);
                    }

                    if (_boundComputeSets[setIndex] == setHandle && setHandle != 0)
                    {
                        return;
                    }

                    _boundComputeSets[setIndex] = setHandle;
                }
            }
            else
            {
                if (pbp == PipelineBindPoint.Graphics)
                {
                    _boundGraphicsCbHandle = 0;
                }
                else if (pbp == PipelineBindPoint.Compute)
                {
                    _boundComputeCbHandle = 0;
                }
            }

            _gd.Api.CmdBindDescriptorSets(cbs.CommandBuffer, pbp, layout, (uint)setIndex, 1, sets, 0, ReadOnlySpan<uint>.Empty);
        }""",
        """        private void InvalidateBoundDescriptorSets()
        {
            _boundGraphicsCbHandle = 0;
            _boundGraphicsPlce = null;
            _boundComputeCbHandle = 0;
            _boundComputePlce = null;
            _dummyReferencedCbHandle = 0;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void BindDescriptorSetIfNeeded(
            CommandBufferScoped cbs,
            PipelineBindPoint pbp,
            PipelineLayoutCacheEntry plce,
            int setIndex,
            DescriptorSet[] sets)
        {
            nint cbHandle = cbs.CommandBuffer.Handle;
            PipelineLayout layout = plce.PipelineLayout;

            if (sets.Length == 1 && (uint)setIndex < 64u)
            {
                ulong setHandle = sets[0].Handle;
                if (pbp == PipelineBindPoint.Graphics)
                {
                    if (_boundGraphicsCbHandle != cbHandle)
                    {
                        Array.Clear(_boundGraphicsSets);
                        _boundGraphicsCbHandle = cbHandle;
                        _boundGraphicsPlce = plce;
                    }
                    else if (!ReferenceEquals(_boundGraphicsPlce, plce))
                    {
                        int compat = plce.CompatibleThroughSet(_boundGraphicsPlce);
                        int clearFrom = compat + 1;
                        if (clearFrom < _boundGraphicsSets.Length)
                        {
                            Array.Clear(_boundGraphicsSets, clearFrom, _boundGraphicsSets.Length - clearFrom);
                        }

                        _boundGraphicsPlce = plce;
                    }

                    if (setIndex >= _boundGraphicsSets.Length)
                    {
                        Array.Resize(ref _boundGraphicsSets, setIndex + 8);
                    }

                    if (_boundGraphicsSets[setIndex] == setHandle && setHandle != 0)
                    {
                        return;
                    }

                    _boundGraphicsSets[setIndex] = setHandle;
                }
                else if (pbp == PipelineBindPoint.Compute)
                {
                    if (_boundComputeCbHandle != cbHandle)
                    {
                        Array.Clear(_boundComputeSets);
                        _boundComputeCbHandle = cbHandle;
                        _boundComputePlce = plce;
                    }
                    else if (!ReferenceEquals(_boundComputePlce, plce))
                    {
                        int compat = plce.CompatibleThroughSet(_boundComputePlce);
                        int clearFrom = compat + 1;
                        if (clearFrom < _boundComputeSets.Length)
                        {
                            Array.Clear(_boundComputeSets, clearFrom, _boundComputeSets.Length - clearFrom);
                        }

                        _boundComputePlce = plce;
                    }

                    if (setIndex >= _boundComputeSets.Length)
                    {
                        Array.Resize(ref _boundComputeSets, setIndex + 8);
                    }

                    if (_boundComputeSets[setIndex] == setHandle && setHandle != 0)
                    {
                        return;
                    }

                    _boundComputeSets[setIndex] = setHandle;
                }
            }
            else
            {
                if (pbp == PipelineBindPoint.Graphics)
                {
                    _boundGraphicsCbHandle = 0;
                    _boundGraphicsPlce = null;
                }
                else if (pbp == PipelineBindPoint.Compute)
                {
                    _boundComputeCbHandle = 0;
                    _boundComputePlce = null;
                }
            }

            _gd.Api.CmdBindDescriptorSets(cbs.CommandBuffer, pbp, layout, (uint)setIndex, 1, sets, 0, ReadOnlySpan<uint>.Empty);
        }""",
    )
    once(
        dsu,
        """        public void SetProgram(CommandBufferScoped cbs, ShaderCollection program, bool isBound)
        {
            bool sameLayout = program.HasSameLayout(_program);
            if (!sameLayout)
            {
                // When the pipeline layout changes, push descriptor bindings are invalidated.

                AdvancePdSequence();
            }

            RenderDetail.ProgramSets++;

            // RewindBox (adapt_same_program_descriptors): the program already set keeps the sets bound at its last update;
            // every change since marked its own set dirty. Buffer textures and buffer images can change view without a
            // setter call, so their sets are written again as before.
            if (ReferenceEquals(program, _program))
            {
                RenderDetail.SameProgramSets++;
                _updateDescriptorCacheCbIndex = true;
                _dirty |= program.BufferViewDirtyFlags;
                return;
            }

            // Matching layouts and binding segments can retain their sets.
            // Array-dependent textures and dynamic buffer views still update.
            DirtyFlags changed = DirtyFlags.All;
            if (EncodingPolicy.IncrementalArrayDescriptors && isBound && sameLayout && program.IsCompute == _program.IsCompute)
            {
                if (!program.UpdateTexturesWithoutTemplate && !_program.UpdateTexturesWithoutTemplate &&
                    SameBindings(program, _program, PipelineBase.TextureSetIndex, scalarTextures: true))
                {
                    changed &= ~DirtyFlags.Texture;
                }
                if (program.UsePushDescriptors == _program.UsePushDescriptors &&
                    SameBindings(program, _program, PipelineBase.UniformSetIndex))
                {
                    changed &= ~DirtyFlags.Uniform;
                }
                if (SameBindings(program, _program, PipelineBase.StorageSetIndex))
                {
                    changed &= ~DirtyFlags.Storage;
                }
                if (SameScalarImages(program, _program))
                {
                    changed &= ~DirtyFlags.Image;
                }
                if (SameNonBufferExtraSets(program, _program))
                {
                    changed &= ~(DirtyFlags.TextureArrayExtra | DirtyFlags.ImageArrayExtra);
                }
            }""",
        """        public void SetProgram(CommandBufferScoped cbs, ShaderCollection program, bool isBound)
        {
            int compatibleThroughSet = program.CompatibleLayoutThroughSet(_program);
            bool sameLayout = program.HasSameLayout(_program);
            if (compatibleThroughSet < PipelineBase.UniformSetIndex ||
                _program == null ||
                program.UsePushDescriptors != _program.UsePushDescriptors)
            {
                // When set 0 layout or push-descriptor mode changes, push descriptor bindings are invalidated.

                AdvancePdSequence();
            }

            RenderDetail.ProgramSets++;

            // RewindBox (adapt_same_program_descriptors): the program already set keeps the sets bound at its last update;
            // every change since marked its own set dirty. Buffer textures and buffer images can change view without a
            // setter call, so their sets are written again as before.
            if (ReferenceEquals(program, _program))
            {
                RenderDetail.SameProgramSets++;
                _updateDescriptorCacheCbIndex = true;
                _dirty |= program.BufferViewDirtyFlags;
                return;
            }

            // Vulkan spec 14.2.2: prefix-compatible layouts retain descriptor sets 0..compatibleThroughSet when
            // their binding segments match (zero push constant ranges in PipelineLayoutFactory).
            DirtyFlags changed = DirtyFlags.All;
            if (EncodingPolicy.IncrementalArrayDescriptors && isBound && _program != null &&
                compatibleThroughSet >= 0 && program.IsCompute == _program.IsCompute)
            {
                if (compatibleThroughSet >= PipelineBase.UniformSetIndex &&
                    program.UsePushDescriptors == _program.UsePushDescriptors &&
                    SameBindings(program, _program, PipelineBase.UniformSetIndex))
                {
                    changed &= ~DirtyFlags.Uniform;
                }
                if (compatibleThroughSet >= PipelineBase.StorageSetIndex &&
                    SameBindings(program, _program, PipelineBase.StorageSetIndex))
                {
                    changed &= ~DirtyFlags.Storage;
                }
                if (compatibleThroughSet >= PipelineBase.TextureSetIndex &&
                    !program.UpdateTexturesWithoutTemplate && !_program.UpdateTexturesWithoutTemplate &&
                    SameBindings(program, _program, PipelineBase.TextureSetIndex, scalarTextures: true))
                {
                    changed &= ~DirtyFlags.Texture;
                }
                if (compatibleThroughSet >= PipelineBase.ImageSetIndex &&
                    SameScalarImages(program, _program))
                {
                    changed &= ~DirtyFlags.Image;
                }
                if (sameLayout && SameNonBufferExtraSets(program, _program))
                {
                    changed &= ~(DirtyFlags.TextureArrayExtra | DirtyFlags.ImageArrayExtra);
                }
            }""",
    )
    once(
        dsu,
        """            else if (image is TextureView view)
            {
                ref ImageRef iRef = ref _imageRefs[binding];

                iRef.View?.ClearUsage(FeedbackLoopHazards);
                view?.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);

                ImageRef newRef = new(stage, view, view.GetIdentityImageView());
                bool hadBuffer = _bufferImageRefs[binding] != null;
                changed = !iRef.Equals(newRef) || hadBuffer;
                iRef = newRef;
                if (hadBuffer)
                {
                    _bufferImageRefs[binding] = null;
                }
            }""",
        """            else if (image is TextureView view)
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

                    changed = iRef.Stage != stage || !ReferenceEquals(iRef.ImageView, identityView) || hadBuffer;
                    if (changed)
                    {
                        iRef = new ImageRef(stage, view, identityView);
                        if (hadBuffer)
                        {
                            _bufferImageRefs[binding] = null;
                        }
                    }
                }
                else
                {
                    iRef.View?.ClearUsage(FeedbackLoopHazards);
                    view.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);

                    iRef = new ImageRef(stage, view, identityView);
                    if (hadBuffer)
                    {
                        _bufferImageRefs[binding] = null;
                    }
                }
            }""",
    )
    once(
        dsu,
        """        public void SetImage(int binding, Auto<DisposableImageView> image)
        {
            ImageRef newRef = new(ShaderStage.Compute, null, image);
            bool changed = !_imageRefs[binding].Equals(newRef) || _bufferImageRefs[binding] != null;
            _imageRefs[binding] = newRef;

            if (changed)
            {
                SignalDirty(DirtyFlags.Image);
            }
        }""",
        """        public void SetImage(int binding, Auto<DisposableImageView> image)
        {
            ref ImageRef iRef = ref _imageRefs[binding];
            ImageRef newRef = new(ShaderStage.Compute, null, image);
            bool changed = !iRef.Equals(newRef) || _bufferImageRefs[binding] != null;

            if (changed)
            {
                iRef = newRef;
                SignalDirty(DirtyFlags.Image);
            }
        }""",
    )
    once(
        dsu,
        """            else if (texture is TextureView view)
            {
                ref TextureRef iRef = ref _textureRefs[binding];

                iRef.View?.ClearUsage(FeedbackLoopHazards);
                view?.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);

                TextureRef newRef = new(stage, view, view.GetImageView(), ((SamplerHolder)sampler)?.GetSampler());
                bool hadBuffer = _bufferTextureRefs[binding] != null;
                changed = !iRef.Equals(newRef) || hadBuffer;
                iRef = newRef;
                if (hadBuffer)
                {
                    _bufferTextureRefs[binding] = null;
                }
            }""",
        """            else if (texture is TextureView view)
            {
                ref TextureRef iRef = ref _textureRefs[binding];
                Auto<DisposableImageView> imageView = view.GetImageView();
                Auto<DisposableSampler> samplerAuto = ((SamplerHolder)sampler)?.GetSampler();
                bool hadBuffer = _bufferTextureRefs[binding] != null;

                if (ReferenceEquals(iRef.View, view))
                {
                    PipelineStageFlags stageFlags = stage.ConvertToPipelineStageFlags();
                    view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                    if (FeedbackLoopHazards != null && view.Storage.IsBound(view) && !FeedbackLoopHazards.Contains(view))
                    {
                        view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                    }

                    changed = iRef.Stage != stage || !ReferenceEquals(iRef.ImageView, imageView) ||
                              !ReferenceEquals(iRef.Sampler, samplerAuto) || hadBuffer;
                    if (changed)
                    {
                        iRef = new TextureRef(stage, view, imageView, samplerAuto);
                        if (hadBuffer)
                        {
                            _bufferTextureRefs[binding] = null;
                        }
                    }
                }
                else
                {
                    iRef.View?.ClearUsage(FeedbackLoopHazards);
                    view.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);

                    iRef = new TextureRef(stage, view, imageView, samplerAuto);
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                    }
                }
            }""",
    )
    once(
        dsu,
        """                TextureRef newRef = new(stage, view, view.GetIdentityImageView(), ((SamplerHolder)sampler)?.GetSampler());
                bool hadBuffer = _bufferTextureRefs[binding] != null;
                bool changed = !_textureRefs[binding].Equals(newRef) || hadBuffer;
                _textureRefs[binding] = newRef;
                if (hadBuffer)
                {
                    _bufferTextureRefs[binding] = null;
                }

                if (changed)
                {
                    SignalDirty(DirtyFlags.Texture);
                }""",
        """                ref TextureRef iRef = ref _textureRefs[binding];
                TextureRef newRef = new(stage, view, view.GetIdentityImageView(), ((SamplerHolder)sampler)?.GetSampler());
                bool hadBuffer = _bufferTextureRefs[binding] != null;
                bool changed = !iRef.Equals(newRef) || hadBuffer;

                if (changed)
                {
                    iRef = newRef;
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                    }
                    SignalDirty(DirtyFlags.Texture);
                }""",
    )
    once(
        dsu,
        """            // RewindBox (adapt_descriptor_set_reuse): the set this program wrote last at this index, with the same bytes, since
            // its layout's set cursors last restarted, holds what a new set would: it is bound again, nothing written. Get
            // makes the command buffer recording hold it, as for a set taken from the cursor (only a bit test when it does).
            Auto<DescriptorSetCollection> written = program.FindWrittenDescriptorSet(setIndex, setData, out ulong setHash);
            DescriptorSet[] sets;

            if (written != null)
            {
                sets = written.Get(cbs).GetSets();
            }
            else
            {
                Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                var dsc = taken.Get(cbs);

                if (!program.HasMinimalLayout)
                {
                    if (isNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }
                }

                sets = dsc.GetSets();
                WriteSetData(sets[0], template, setData);
                program.NoteWrittenDescriptorSet(setIndex, taken, setData, setHash);

                // RewindBox (adapt_same_program_descriptors): sets written and their descriptors, per window.
                RenderDetail.DescriptorSetWrites[setIndex]++;
                RenderDetail.DescriptorsWritten += descriptorsWritten;
            }

            BindDescriptorSetIfNeeded(cbs, pbp, _program.PipelineLayout, setIndex, sets);""",
        """            // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): Sets 1 (Storage), 2 (Texture),
            // and 3 (Image) use bounded cross-CB persistent descriptor sets validated by DescriptorResourceEpoch,
            // eliminating redundant vkUpdateDescriptorSetWithTemplate writes across CB boundaries. Set 0 (Uniform)
            // and in-flight overflow stay on the per-CB ring.
            DescriptorSet[] sets;

            if (setIndex is PipelineBase.StorageSetIndex or PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex)
            {
                Auto<DescriptorSetCollection> persistent = program.TryGetPersistentDescriptorSet(
                    setIndex,
                    setData,
                    out ulong setHash,
                    out bool persistentHit,
                    out bool persistentIsNew,
                    out int persistentSlot);

                if (persistentHit)
                {
                    sets = persistent.Get(cbs).GetSets();
                }
                else if (persistent != null)
                {
                    var dsc = persistent.Get(cbs);
                    if (!program.HasMinimalLayout && persistentIsNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }

                    sets = dsc.GetSets();
                    WriteSetData(sets[0], template, setData);
                    program.CommitPersistentDescriptorSet(setIndex, persistentSlot, setData, setHash);

                    RenderDetail.DescriptorSetWrites[setIndex]++;
                    RenderDetail.DescriptorsWritten += descriptorsWritten;
                }
                else
                {
                    Auto<DescriptorSetCollection> written = program.FindWrittenDescriptorSetWithHash(setIndex, setData, setHash);
                    if (written != null)
                    {
                        sets = written.Get(cbs).GetSets();
                    }
                    else
                    {
                        Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                        var dsc = taken.Get(cbs);

                        if (!program.HasMinimalLayout && isNew)
                        {
                            Initialize(cbs, setIndex, dsc);
                        }

                        sets = dsc.GetSets();
                        WriteSetData(sets[0], template, setData);
                        program.NoteWrittenDescriptorSet(setIndex, taken, setData, setHash);

                        RenderDetail.DescriptorSetWrites[setIndex]++;
                        RenderDetail.DescriptorsWritten += descriptorsWritten;
                    }
                }
            }
            else
            {
                Auto<DescriptorSetCollection> written = program.FindWrittenDescriptorSet(setIndex, setData, out ulong setHash);

                if (written != null)
                {
                    sets = written.Get(cbs).GetSets();
                }
                else
                {
                    Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                    var dsc = taken.Get(cbs);

                    if (!program.HasMinimalLayout && isNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }

                    sets = dsc.GetSets();
                    WriteSetData(sets[0], template, setData);
                    program.NoteWrittenDescriptorSet(setIndex, taken, setData, setHash);

                    // RewindBox (adapt_same_program_descriptors): sets written and their descriptors, per window.
                    RenderDetail.DescriptorSetWrites[setIndex]++;
                    RenderDetail.DescriptorsWritten += descriptorsWritten;
                }
            }

            BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, setIndex, sets);""",
    )
    once(
        dsu,
        """            BindDescriptorSetIfNeeded(cbs, pbp, _program.PipelineLayout, setIndex, sets);
        }


        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void UpdateAndBind(CommandBufferScoped cbs, int setIndex, PipelineBindPoint pbp)""",
        """            BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, setIndex, sets);
        }


        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void UpdateAndBind(CommandBufferScoped cbs, int setIndex, PipelineBindPoint pbp)""",
    )
    once(
        dsu,
        """            BindDescriptorSetIfNeeded(cbs, pbp, _program.PipelineLayout, setIndex, sets);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void UpdateAndBindUniformBufferPd(CommandBufferScoped cbs)""",
        """            BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, setIndex, sets);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void UpdateAndBindUniformBufferPd(CommandBufferScoped cbs)""",
    )
    once(
        dsu,
        """                _templateUpdater.CommitPushDescriptor(_gd, cbs, template, _program.PipelineLayout);
                ulong layoutHandle = _program.PipelineLayout.Handle;
                if (_program.IsCompute)
                {
                    if (_boundComputeLayoutHandle != layoutHandle)
                    {
                        _boundComputeCbHandle = 0;
                        _boundComputeLayoutHandle = 0;
                    }
                    else
                    {
                        _boundComputeSets[0] = 0;
                    }
                }
                else
                {
                    if (_boundGraphicsLayoutHandle != layoutHandle)
                    {
                        _boundGraphicsCbHandle = 0;
                        _boundGraphicsLayoutHandle = 0;
                    }
                    else
                    {
                        _boundGraphicsSets[0] = 0;
                    }
                }""",
        """                _templateUpdater.CommitPushDescriptor(_gd, cbs, template, _program.PipelineLayout);
                PipelineLayoutCacheEntry plce = _program.LayoutEntry;
                if (_program.IsCompute)
                {
                    if (_boundComputeCbHandle == cbs.CommandBuffer.Handle)
                    {
                        if (!ReferenceEquals(_boundComputePlce, plce))
                        {
                            int compat = plce.CompatibleThroughSet(_boundComputePlce);
                            int clearFrom = compat + 1;
                            if (clearFrom < _boundComputeSets.Length)
                            {
                                Array.Clear(_boundComputeSets, clearFrom, _boundComputeSets.Length - clearFrom);
                            }

                            _boundComputePlce = plce;
                        }

                        _boundComputeSets[0] = 0;
                    }
                    else
                    {
                        _boundComputeCbHandle = 0;
                        _boundComputePlce = null;
                    }
                }
                else
                {
                    if (_boundGraphicsCbHandle == cbs.CommandBuffer.Handle)
                    {
                        if (!ReferenceEquals(_boundGraphicsPlce, plce))
                        {
                            int compat = plce.CompatibleThroughSet(_boundGraphicsPlce);
                            int clearFrom = compat + 1;
                            if (clearFrom < _boundGraphicsSets.Length)
                            {
                                Array.Clear(_boundGraphicsSets, clearFrom, _boundGraphicsSets.Length - clearFrom);
                            }

                            _boundGraphicsPlce = plce;
                        }

                        _boundGraphicsSets[0] = 0;
                    }
                    else
                    {
                        _boundGraphicsCbHandle = 0;
                        _boundGraphicsPlce = null;
                    }
                }""",
    )
    once(
        dsu,
        """                    if (sets != null)
                    {
                        BindDescriptorSetIfNeeded(cbs, pbp, _program.PipelineLayout, setIndex, sets);
                    }""",
        """                    if (sets != null)
                    {
                        BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, setIndex, sets);
                    }""",
    )

    # 5. PipelineBase.cs (D1: aligned VB fast path on MoltenVK; D2: defer compute EndRenderPass + 256 KiB VB cap)
    pb = source / PIPELINE_BASE
    once(
        pb,
        """            /// <summary>VertexBufferState's VertexBufferMaxMirrorable: a larger range is bound through Get.</summary>
            public const int MaxMirrorable = 0x20000;""",
        """            /// <summary>VertexBufferState's VertexBufferMaxMirrorable: a larger range is bound through Get.</summary>
            public const int MaxMirrorable = 0x40000;""",
    )
    once(
        pb,
        """        public void ComputeBarrier()
        {
            if (!RenderPassActive && _pendingClearMask != 0)
            {
                EndRenderPass();
            }""",
        """        public void ComputeBarrier()
        {
            // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): since SetProgram(compute) no
            // longer eagerly ends an active render pass, guarantee render pass exit before a compute barrier.
            EndRenderPass();""",
    )
    once(
        pb,
        """                _newState.StagesCount = (uint)stages.Length;
                stages.CopyTo(_newState.Stages.AsSpan()[..stages.Length]);
            }

            SignalStateChange();

            if (internalProgram.IsCompute)
            {
                EndRenderPass();
            }
        }""",
        """                _newState.StagesCount = (uint)stages.Length;
                stages.CopyTo(_newState.Stages.AsSpan()[..stages.Length]);
            }

            SignalStateChange();
        }""",
    )
    once(
        pb,
        """                        if (Gd.Capabilities.VertexBufferAlignment < 2 &&
                            (vertexBuffer.Stride % FormatExtensions.MaxBufferFormatScalarSize) == 0)
                        {
                            if (!buffer.Matches(vb, descriptorIndex, vertexBuffer.Buffer.Offset, vbSize, vertexBuffer.Stride))
                            {
                                if (!buffer.TryUpdateSameBuffer(vb, descriptorIndex, vertexBuffer.Buffer.Offset, vbSize, vertexBuffer.Stride))
                                {
                                    buffer.Dispose();

                                    buffer = new VertexBufferState(
                                        vb,
                                        descriptorIndex,
                                        vertexBuffer.Buffer.Offset,
                                        vbSize,
                                        vertexBuffer.Stride);
                                }

                                buffer.BindVertexBuffer(Gd, Cbs, (uint)binding, ref _newState, _vertexBufferUpdater);
                            }
                        }""",
        """                        // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): MoltenVK reports
                        // VertexBufferAlignment == 4, which previously excluded 100% of aligned VBs from this fast
                        // path. Any stride divisible by max(VertexBufferAlignment, MaxBufferFormatScalarSize) never
                        // requires restriding in NeedsVertexBufferAlignment.
                        int alignedStrideDivisor = Math.Max((int)Gd.Capabilities.VertexBufferAlignment, FormatExtensions.MaxBufferFormatScalarSize);
                        if (alignedStrideDivisor < 2 || (vertexBuffer.Stride % alignedStrideDivisor) == 0)
                        {
                            ulong bindingBit = 1UL << binding;
                            if ((_vertexBuffersDirty & bindingBit) != 0 ||
                                !buffer.Matches(vb, descriptorIndex, vertexBuffer.Buffer.Offset, vbSize, vertexBuffer.Stride))
                            {
                                if (!buffer.TryUpdateSameBuffer(vb, descriptorIndex, vertexBuffer.Buffer.Offset, vbSize, vertexBuffer.Stride))
                                {
                                    buffer.Dispose();

                                    buffer = new VertexBufferState(
                                        vb,
                                        descriptorIndex,
                                        vertexBuffer.Buffer.Offset,
                                        vbSize,
                                        vertexBuffer.Stride);
                                }

                                buffer.BindVertexBuffer(Gd, Cbs, (uint)binding, ref _newState, _vertexBufferUpdater);
                                _vertexBuffersDirty &= ~bindingBit;
                            }
                        }""",
    )

    # 6. VertexBufferState.cs & IndexBufferState.cs (D2: 256 KiB mirror cap)
    once(
        source / VB_STATE,
        """        private const int VertexBufferMaxMirrorable = 0x20000;""",
        """        private const int VertexBufferMaxMirrorable = 0x40000;""",
    )
    once(
        source / IB_STATE,
        """        private const int IndexBufferMaxMirrorable = 0x20000;""",
        """        private const int IndexBufferMaxMirrorable = 0x40000;""",
    )

    # 7. GpuContext.cs (D6: update StrictSyncPacer on forced strict submissions too)
    gpu_ctx = source / GPU_CONTEXT
    once(
        gpu_ctx,
        """                if (strict && PaceStrictHostSyncs)
                {
                    _lastStrictSubmission = System.Diagnostics.Stopwatch.GetTimestamp();
                    _deferredReportSince = 0;
                }""",
        """                if (strict && PaceStrictHostSyncs)
                {
                    _lastStrictSubmission = System.Diagnostics.Stopwatch.GetTimestamp();
                    _strictSyncPacer.NoteSubmitted(_lastStrictSubmission);
                    _deferredReportSince = 0;
                }""",
    )
    once(
        gpu_ctx,
        """            _any = true;
            _lastStrictTicks = nowTicks;

            return false;
        }
    }""",
        """            _any = true;
            _lastStrictTicks = nowTicks;

            return false;
        }

        public void NoteSubmitted(long nowTicks)
        {
            _any = true;
            _lastStrictTicks = nowTicks;
        }
    }""",
    )

    # 8. BackgroundCompilationScheduler.cs (E1: pause purely speculative pipeline compiles at thermal >= Serious)
    bg = source / BG_SCHEDULER
    once(
        bg,
        """            _pipelineQueue = new("Pipeline", pipelineWorkers, adaptive: pipelineWorkers > GetBackgroundCompileThreadCount());""",
        """            _pipelineQueue = new("Pipeline", pipelineWorkers, adaptive: pipelineWorkers > GetBackgroundCompileThreadCount(), thermalThrottleSpeculative: true);""",
    )
    once(
        bg,
        """            private readonly int _adaptiveWorker = -1;
            private bool _primaryBusy, _demandRunning, _backlogged;""",
        """            private readonly int _adaptiveWorker = -1;
            private readonly bool _thermalThrottleSpeculative;
            private bool _primaryBusy, _demandRunning, _backlogged;
            private long _lastThermalCheckMs = long.MinValue;
            private int _cachedThermalState = -1;""",
    )
    once(
        bg,
        """            public WorkerQueue(string name, int workerCount, bool adaptive = false)
            {
                _name = name;
                _threads = new Thread[workerCount + 1];""",
        """            public WorkerQueue(string name, int workerCount, bool adaptive = false, bool thermalThrottleSpeculative = false)
            {
                _name = name;
                _thermalThrottleSpeculative = thermalThrottleSpeculative;
                _threads = new Thread[workerCount + 1];""",
    )
    once(
        bg,
        """                            if ((item = TryTake(demandOnly)) != null)
                            {
                                break;
                            }

                            if (_stopping)
                            {
                                return;
                            }

                            Monitor.Wait(_queueLock);""",
        """                            if ((item = TryTake(demandOnly, out bool thermalDeferred)) != null)
                            {
                                break;
                            }

                            if (_stopping)
                            {
                                return;
                            }

                            if (thermalDeferred)
                            {
                                Monitor.Wait(_queueLock, AdaptiveCompileWorker.RecheckMs);
                            }
                            else
                            {
                                Monitor.Wait(_queueLock);
                            }""",
    )
    once(
        bg,
        """            private WorkItem TryTake(bool demandOnly)
            {""",
        """            private bool IsSpeculativeThermalSuspended()
            {
                if (!_thermalThrottleSpeculative)
                {
                    return false;
                }

                long now = AdaptiveCompileWorker.Clock();
                if (now - _lastThermalCheckMs >= AdaptiveCompileWorker.RecheckMs)
                {
                    _lastThermalCheckMs = now;
                    _cachedThermalState = AdaptiveCompileWorker.ThermalState();
                }

                return _cachedThermalState >= AdaptiveCompileWorker.SuspendThermalState;
            }

            private WorkItem TryTake(bool demandOnly, out bool thermalDeferred)
            {
                thermalDeferred = false;""",
    )
    once(
        bg,
        """                if (node == null && !demandOnly && !heldForDraw)
                {
                    // A replay only uses this background lane when there is no eligible demanded job.""",
        """                if (node == null && !demandOnly && !heldForDraw)
                {
                    bool hasSpeculative = _highPriorityQueue.First != null || _prebuildQueue.First != null || _lowPriorityQueue.First != null;
                    if (hasSpeculative && IsSpeculativeThermalSuspended())
                    {
                        thermalDeferred = true;
                    }
                    else
                    {
                    // A replay only uses this background lane when there is no eligible demanded job.""",
    )
    once(
        bg,
        """                    if (node != null && ReferenceEquals(node.List, _prebuildQueue) && _lowPriorityQueue.First != null &&
                        _prebuildSinceLow >= PrebuildBurst)
                    {
                        node = _lowPriorityQueue.First;
                    }
                }""",
        """                    if (node != null && ReferenceEquals(node.List, _prebuildQueue) && _lowPriorityQueue.First != null &&
                        _prebuildSinceLow >= PrebuildBurst)
                    {
                        node = _lowPriorityQueue.First;
                    }
                    }
                }""",
    )

    return [source / rel for rel in BASELINE]
