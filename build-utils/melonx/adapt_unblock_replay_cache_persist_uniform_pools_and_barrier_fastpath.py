"""Lot 40 (Axes C, B & D): Unblock disk-cached shader & replay pipeline (C15), size-scaled
pipeline cache checkpoints (C16), bounded per-set persistent/written descriptor caches with
lazy Data buffers and streaming-Uniform bypass (B12), and inlined TextureStorage write-to-read
barrier fast path (D16).

Driven by physical Segment 13 capture of IPA 907 / Lot 39 on Hogwarts Legacy (0100f7e00c70e000),
PID 13830 (8 min, 173 perf rows, 97 render-stage windows, all 7 MP4 clips verified 0 visual
defects, 0 crashes, 4 survived iOS memoryWarnings):
- Axis C (48.5 s compile freezes across 26/97 windows, 77 sync waits, 21 freezes >= 1 s):
  * C15: Lot 39 C14 added IsSpeculativeLowMemorySuspended() (device <= 8%) inside WorkerQueue
    without checking _thermalThrottleSpeculative. Because Hogwarts runs permanently at 4-8%
    device available RAM (with 2.3-2.7 GiB process headroom), BOTH queues froze dead:
    (1) _shaderQueue._lowPriorityQueue stalled disk-cached vkCreateShaderModule (~5 us CPU,
    zero Metal compile), blocking OfferRecordedVariants() and trapping 574 recorded graphics
    variants in _plan (0 active moved first -> 69 late on-draw stalls = 28.4 s);
    (2) _pipelineQueue._lowPriorityQueue froze all disk-cached compute warm-ups for 8 min ->
    9 sync 1.1-2.1 s compute freezes (14.3 s). Gate IsSpeculativeLowMemorySuspended() behind
    _thermalThrottleSpeculative so _shaderQueue never pauses on low RAM, and align
    _pipelineQueue speculative low-RAM pause to genuine severe pressure (<= 3% device RAM or
    < 768 MiB process headroom), keeping DemandCooldownMs=250, PrebuildBurst=8, heldForDraw,
    and single background worker.
  * C16: With MoltenVK part 5 key-stripping, Hogwarts' full main pipeline cache is 204 MiB
    (not 627-793 MiB). 73 new pipelines (143.4 s) added only +5.68 MiB, below the 8 MiB
    threshold, so CheckpointMainIfDue skipped saving 4 times (up to 550 s) and smallPauseGrowth
    (<= 128 MiB) also skipped on pause -> 30 pipelines recompiled next session (70.75 s).
    Scale MainGrowthWorthWriting growth thresholds by cache size (<=256 MiB: 2 MiB, <=512 MiB:
    4 MiB, >512 MiB: 8 MiB), stale flush at 240 s for <=256 MiB (>= 512 KiB growth), and extend
    smallPauseGrowth cap to <= 320 MiB (>= 512 KiB after 120 s) while preserving the >= 8 MiB
    large-cache guard and keeping all checkpoints off the render thread via _sideCache.
- Axis B & Axis D (+609 MiB footprint growth, 3,283 live Metal descriptor pools = 108 MiB,
  +135 MiB Gen2 retained, 1,453.5 ms/5s Vulkan descriptors with 81% Set 0 miss rate):
  * B12: Lot 39 D15 doubled PersistentSetSlotCapacity & WrittenSetSlotCapacity to 64 slots
    (32 KiB byte[] each) across all sets while D14 kept persistent sets for 2x idleEpochs and
    CommitPersistentDescriptorSet refreshed LastUseEpoch on every miss. Streaming UE4 Uniform
    (Set 0) shaders (168,005 writes / 5 s, 81% miss rate) pinned 64 Vulkan sets + 64 KiB Gen2
    byte[] per program indefinitely. Bound PersistentSetSlotCapacity per set (Uniform <= 8 /
    4 KiB, Storage <= 16 / 8 KiB, Texture/Image <= 32 / 16-32 KiB) and WrittenSetSlotCapacity
    to <= 16 / 8 KiB SOH; lazy-allocate PersistentSetCache.Data and null it in ReleaseAll();
    track LastHitEpoch on PersistentSetCache to evict zero-hit Uniform caches after idleEpochs;
    and bypass Set 0 PersistentSetCache (skipping BucketBit loop + persistent probe) for 256
    writes after 16 consecutive misses with hysteresis on trim (zero alloc/free oscillation).
  * D16: Split TextureStorage.QueueWriteToReadBarrier into an [AggressiveInlining] 4-op hot
    check + [NoInlining] QueueWriteToReadBarrierSlow with identical barrier/hazard semantics,
    eliminating ~1M+ non-inlined calls / 5 s across SetTextureAndSampler (944,803 calls /
    234.3 ms), SetImage, PrepareForUsage, and TextureArray.QueueWriteToReadBarriers.
"""
import hashlib
from pathlib import Path
from adapt_session import once

SCHEDULER = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'
PIPELINE_CACHE = 'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
LAYOUT_ENTRY = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
DESCRIPTOR_UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
TEXTURE_STORAGE = 'src/Ryujinx.Graphics.Vulkan/TextureStorage.cs'

BASELINE = {
    SCHEDULER: '39c26e79c60e538b4d1b108f34052d1ecf07f477d6f4a15bebf2b49b27da88b9',
    PIPELINE_CACHE: '8e415ca4b40e6bac7c67d506da7efb0852623b966471b1d23b3a996ad5ebd228',
    SHADER_COLLECTION: '7e260e61a3669ee66b0835149e942de78d30b8f7f2b2d749fb2d1a262db1f961',
    LAYOUT_ENTRY: '31e63d153e2238036f23cf28ae1dae0d4a8ef792f2f8f7b4b9ff3710c1f10f67',
    DESCRIPTOR_UPDATER: '6b2b85443fe2a690ddc492bc38bd144e9c90d1a89460be7521cc9b984fd66eed',
    TEXTURE_STORAGE: '1d0d5ddd4aa4a8f049f23565b8cee811a0db510dd1c6f8b2e1406ee44280170a',
}

# --- 1. BackgroundCompilationScheduler.cs (C15) ---

SCHED_OLD_1 = '''        internal const int DemandCooldownMs = 250;
        internal const int LowRamSpeculativePercent = 8;'''

SCHED_NEW_1 = '''        internal const int DemandCooldownMs = 250;
        // RewindBox (adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath): pause purely
        // speculative _pipelineQueue warm-ups only under genuine severe memory pressure (<= 3% device RAM or
        // < 768 MiB process headroom), never in Hogwarts' normal 4-8% operating band.
        internal const int LowRamSpeculativePercent = 3;
        internal const ulong LowRamSpeculativeAvailableBytes = 768UL << 20;'''

SCHED_OLD_2 = '''            // Post-demand cooldown (ms on AdaptiveCompileWorker.Clock) and low-RAM cache for speculative warm-ups.
            private long _speculativeHoldUntilMs = long.MinValue;
            private long _lastDeviceRamCheckMs = long.MinValue;
            private int _cachedDevicePercent = -1;'''

SCHED_NEW_2 = '''            // Post-demand cooldown (ms on AdaptiveCompileWorker.Clock) and low-RAM cache for speculative warm-ups.
            private long _speculativeHoldUntilMs = long.MinValue;
            private long _lastDeviceRamCheckMs = long.MinValue;
            private int _cachedDevicePercent = -1;
            private ulong _cachedAvailableBytes;'''

SCHED_OLD_3 = '''            private bool IsSpeculativeLowMemorySuspended()
            {
                long now = AdaptiveCompileWorker.Clock();
                if (_lastDeviceRamCheckMs == long.MinValue || now - _lastDeviceRamCheckMs >= AdaptiveCompileWorker.RecheckMs)
                {
                    _lastDeviceRamCheckMs = now;
                    _cachedDevicePercent = AdaptiveCompileWorker.DeviceAvailablePercent?.Invoke() ?? -1;
                }

                return _cachedDevicePercent >= 0 && _cachedDevicePercent <= AdaptiveCompileWorker.LowRamSpeculativePercent;
            }'''

SCHED_NEW_3 = '''            private bool IsSpeculativeLowMemorySuspended()
            {
                // RewindBox (adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath): only pause
                // Metal-compiling _pipelineQueue speculative warm-ups; _shaderQueue runs fast CPU-only
                // vkCreateShaderModule required by OfferRecordedVariants() and must never freeze on low RAM.
                if (!_thermalThrottleSpeculative)
                {
                    return false;
                }

                long now = AdaptiveCompileWorker.Clock();
                if (_lastDeviceRamCheckMs == long.MinValue || now - _lastDeviceRamCheckMs >= AdaptiveCompileWorker.RecheckMs)
                {
                    _lastDeviceRamCheckMs = now;
                    _cachedDevicePercent = AdaptiveCompileWorker.DeviceAvailablePercent?.Invoke() ?? -1;
                    _cachedAvailableBytes = AdaptiveCompileWorker.AvailableBytes?.Invoke() ?? 0;
                }

                return (_cachedDevicePercent >= 0 && _cachedDevicePercent <= AdaptiveCompileWorker.LowRamSpeculativePercent) ||
                    (_cachedAvailableBytes > 0 && _cachedAvailableBytes < AdaptiveCompileWorker.LowRamSpeculativeAvailableBytes);
            }'''

SCHED_OLD_4 = '''                            // RewindBox (adapt_replay_budget_accounting): a cached program's warm-up gets a turn after
                            // PrebuildBurst replays in a row unless device RAM is low (<= 8%).'''

SCHED_NEW_4 = '''                            // RewindBox (adapt_replay_budget_accounting): a cached program's warm-up gets a turn after
                            // PrebuildBurst replays in a row unless severe memory pressure (<= 3% or < 768 MiB).'''

# --- 2. PipelineCacheManager.cs (C16) ---

CACHE_OLD_1 = '''            bool smallPauseGrowth = size <= 128L * 1024 * 1024 && grown >= 512L * 1024 && sinceMs >= 180_000;
            bool write = pause
                ? grown >= MainCheckpointMinimumGrowthBytes || smallPauseGrowth
                : grown >= MainCheckpointMinimumGrowthBytes || (grown > 0 && sinceMs >= MainCheckpointStaleMs);'''

CACHE_NEW_1 = '''            // RewindBox (adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath): scale the
            // checkpoint growth threshold with key-stripped cache size (<= 256 MiB: 2 MiB, <= 512 MiB: 4 MiB,
            // > 512 MiB: 8 MiB) so ~204 MiB caches persist new pipelines off the render thread instead of
            // skipping every checkpoint (Seg 13: +5.68 MiB / 73 pipelines skipped at 550 s).
            long minGrowth = size <= 256L * 1024 * 1024
                ? 2L * 1024 * 1024
                : (size <= 512L * 1024 * 1024 ? 4L * 1024 * 1024 : MainCheckpointMinimumGrowthBytes);
            long staleMs = size <= 256L * 1024 * 1024 ? 240_000L : MainCheckpointStaleMs;
            long stalePlayGrowth = size <= 256L * 1024 * 1024 ? 512L * 1024 : 1L;
            bool smallPauseGrowth = size <= 320L * 1024 * 1024 && grown >= 512L * 1024 && sinceMs >= 120_000;
            bool write = pause
                ? grown >= minGrowth || smallPauseGrowth
                : grown >= minGrowth || (grown >= stalePlayGrowth && sinceMs >= staleMs);'''

# --- 3. ShaderCollection.cs (B12 + D16) ---

SHADER_OLD_1 = '''        internal sealed class PersistentSetCache
        {
            public readonly Auto<DescriptorSetCollection>[] Sets;
            public readonly ulong[] Hashes;
            public readonly long[] SlotEpochs;
            public readonly ulong[] SlotBucketMasks;
            public readonly byte[] Valid;
            public readonly byte[] Data;
            public readonly byte[] PairVictim;
            public readonly int Stride;
            public readonly int PairMask;
            public int LastUseEpoch;

            public PersistentSetCache(int capacity, int stride)
            {
                Sets = new Auto<DescriptorSetCollection>[capacity];
                Hashes = new ulong[capacity];
                SlotEpochs = new long[capacity];
                SlotBucketMasks = new ulong[capacity];
                Valid = new byte[capacity];
                Data = stride > 0 ? new byte[capacity * stride] : Array.Empty<byte>();
                int pairs = capacity >= 2 ? capacity >> 1 : 1;
                PairVictim = new byte[pairs];
                PairMask = pairs - 1;
                Stride = stride;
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
        }'''

SHADER_NEW_1 = '''        internal sealed class PersistentSetCache
        {
            public readonly Auto<DescriptorSetCollection>[] Sets;
            public readonly ulong[] Hashes;
            public readonly long[] SlotEpochs;
            public readonly ulong[] SlotBucketMasks;
            public readonly byte[] Valid;
            // RewindBox (adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath): lazy-allocated
            // on first commit and nulled in ReleaseAll() so idle or streaming programs return Gen2 byte[] RAM.
            public byte[] Data;
            public readonly byte[] PairVictim;
            public readonly int SetIndex;
            public readonly int Stride;
            public readonly int PairMask;
            public int LastUseEpoch;
            public int LastHitEpoch;
            public int ConsecutiveMisses;
            public int BypassRemaining;

            public PersistentSetCache(int setIndex, int capacity, int stride)
            {
                Sets = new Auto<DescriptorSetCollection>[capacity];
                Hashes = new ulong[capacity];
                SlotEpochs = new long[capacity];
                SlotBucketMasks = new ulong[capacity];
                Valid = new byte[capacity];
                Data = null;
                int pairs = capacity >= 2 ? capacity >> 1 : 1;
                PairVictim = new byte[pairs];
                SetIndex = setIndex;
                PairMask = pairs - 1;
                Stride = stride;
                int nowEpoch = DescriptorSetTrimPolicy.Epoch;
                LastUseEpoch = nowEpoch;
                LastHitEpoch = nowEpoch;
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

                Data = null;
                return freed;
            }
        }'''

SHADER_OLD_2 = '''        private static bool IsPersistentSlotValid(PersistentSetCache cache, int idx, bool isBuffer, long currentEpoch)
        {
            if (cache.Valid[idx] == 0 || cache.Sets[idx] == null)
            {
                return false;
            }

            long slotEpoch = cache.SlotEpochs[idx];
            if (slotEpoch == currentEpoch)
            {
                return true;
            }

            if (DescriptorResourceEpoch.IsUnchanged(
                isBuffer,
                slotEpoch,
                cache.SlotBucketMasks[idx],
                cache.Data.AsSpan(idx * cache.Stride, cache.Stride),
                currentEpoch))
            {
                cache.SlotEpochs[idx] = currentEpoch;
                return true;
            }

            cache.Valid[idx] = 0;
            return false;
        }

        internal Auto<DescriptorSetCollection> TryGetPersistentDescriptorSet(
            int setIndex,
            ReadOnlySpan<byte> data,
            out ulong hash,
            out long lookupEpoch,
            out bool hit,
            out bool isNew,
            out int slot)
        {
            hit = false;
            isNew = false;
            slot = -1;
            lookupEpoch = 0;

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

            bool isBuffer = setIndex is PipelineBase.UniformSetIndex or PipelineBase.StorageSetIndex;
            long epoch = isBuffer
                ? DescriptorResourceEpoch.CurrentBufferEpoch
                : DescriptorResourceEpoch.CurrentImageEpoch;
            lookupEpoch = epoch;

            PersistentSetCache[] caches = _persistentCaches ??= new PersistentSetCache[Templates.Length];
            PersistentSetCache cache = caches[setIndex];

            if (cache == null || cache.Stride != data.Length)
            {
                if (cache != null)
                {
                    _plce.UnregisterPersistentCache(cache);
                }

                cache = new PersistentSetCache(PersistentSetSlotCapacity(data.Length), data.Length);
                caches[setIndex] = cache;
                _plce.RegisterPersistentCache(cache);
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
                if (valid[0] != 0 && hashes[0] == hash &&
                    IsPersistentSlotValid(cache, 0, isBuffer, epoch) &&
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
            if (valid[baseSlot] != 0 && hashes[baseSlot] == hash &&
                IsPersistentSlotValid(cache, baseSlot, isBuffer, epoch) &&
                data.SequenceEqual(buffer.AsSpan(baseSlot * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way0;
            }

            Auto<DescriptorSetCollection> way1 = sets[baseSlot + 1];
            if (valid[baseSlot + 1] != 0 && hashes[baseSlot + 1] == hash &&
                IsPersistentSlotValid(cache, baseSlot + 1, isBuffer, epoch) &&
                data.SequenceEqual(buffer.AsSpan((baseSlot + 1) * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way1;
            }

            // Pick a target slot that is either unallocated/invalidated or idle (not referenced by any in-flight CB).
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

        internal void CommitPersistentDescriptorSet(
            int setIndex,
            int slot,
            ReadOnlySpan<byte> data,
            ulong hash,
            long epoch,
            ulong bucketMask)
        {
            PersistentSetCache cache = _persistentCaches?[setIndex];
            if (cache == null || (uint)slot >= (uint)cache.Sets.Length || cache.Stride != data.Length)
            {
                return;
            }

            data.CopyTo(cache.Data.AsSpan(slot * cache.Stride, cache.Stride));
            cache.Hashes[slot] = hash;
            cache.SlotEpochs[slot] = epoch;
            cache.SlotBucketMasks[slot] = bucketMask;
            cache.Valid[slot] = 1;
            cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
        }

        private static int PersistentSetSlotCapacity(int length)
        {
            // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync): 32 KiB SOH cap doubles
            // associativity for 12-40 texture UE4 materials (528-1024 B) without touching LOH (85 KiB).
            if (length <= 512)
            {
                return 64;
            }

            if (length <= 1024)
            {
                return 32;
            }

            if (length <= 2048)
            {
                return 16;
            }

            if (length <= 4096)
            {
                return 8;
            }

            if (length <= 8192)
            {
                return 4;
            }

            return 1;
        }

        private static int WrittenSetSlotCapacity(int length)
        {
            if (length <= 0)
            {
                return 1;
            }

            if (length <= 512)
            {
                return 64;
            }

            if (length <= 1024)
            {
                return 32;
            }

            if (length <= 2048)
            {
                return 16;
            }

            if (length <= 4096)
            {
                return 8;
            }

            if (length <= 8192)
            {
                return 4;
            }

            return 1;
        }'''

SHADER_NEW_2 = '''        private static bool IsPersistentSlotValid(PersistentSetCache cache, int idx, bool isBuffer, long currentEpoch)
        {
            byte[] buffer = cache.Data;
            if (buffer == null || cache.Valid[idx] == 0 || cache.Sets[idx] == null)
            {
                return false;
            }

            long slotEpoch = cache.SlotEpochs[idx];
            if (slotEpoch == currentEpoch)
            {
                return true;
            }

            if (DescriptorResourceEpoch.IsUnchanged(
                isBuffer,
                slotEpoch,
                cache.SlotBucketMasks[idx],
                buffer.AsSpan(idx * cache.Stride, cache.Stride),
                currentEpoch))
            {
                cache.SlotEpochs[idx] = currentEpoch;
                return true;
            }

            cache.Valid[idx] = 0;
            return false;
        }

        // RewindBox (adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath): bypass Set 0
        // PersistentSetCache (and its BucketBit scan) for streaming ring-buffer uniform shaders while
        // re-probing every 256 writes so shaders that become static recover automatically.
        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        internal bool ShouldBypassPersistentUniform()
        {
            PersistentSetCache[] caches = _persistentCaches;
            if (caches == null)
            {
                return false;
            }

            PersistentSetCache cache = caches[PipelineBase.UniformSetIndex];
            if (cache != null && cache.BypassRemaining > 0)
            {
                cache.BypassRemaining--;
                return true;
            }

            return false;
        }

        internal Auto<DescriptorSetCollection> TryGetPersistentDescriptorSet(
            int setIndex,
            ReadOnlySpan<byte> data,
            out ulong hash,
            out long lookupEpoch,
            out bool hit,
            out bool isNew,
            out int slot)
        {
            hit = false;
            isNew = false;
            slot = -1;
            lookupEpoch = 0;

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

            bool isBuffer = setIndex is PipelineBase.UniformSetIndex or PipelineBase.StorageSetIndex;
            long epoch = isBuffer
                ? DescriptorResourceEpoch.CurrentBufferEpoch
                : DescriptorResourceEpoch.CurrentImageEpoch;
            lookupEpoch = epoch;

            PersistentSetCache[] caches = _persistentCaches ??= new PersistentSetCache[Templates.Length];
            PersistentSetCache cache = caches[setIndex];

            if (cache == null || cache.Stride != data.Length)
            {
                if (cache != null)
                {
                    _plce.UnregisterPersistentCache(cache);
                }

                cache = new PersistentSetCache(setIndex, PersistentSetSlotCapacity(setIndex, data.Length), data.Length);
                caches[setIndex] = cache;
                _plce.RegisterPersistentCache(cache);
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
                if (buffer != null && valid[0] != 0 && hashes[0] == hash &&
                    IsPersistentSlotValid(cache, 0, isBuffer, epoch) &&
                    data.SequenceEqual(buffer.AsSpan(0, stride)))
                {
                    int nowEpoch = DescriptorSetTrimPolicy.Epoch;
                    cache.LastUseEpoch = nowEpoch;
                    cache.LastHitEpoch = nowEpoch;
                    cache.ConsecutiveMisses = 0;
                    cache.BypassRemaining = 0;
                    hit = true;
                    return single;
                }

                if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 16)
                {
                    cache.BypassRemaining = 256;
                    return null;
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
            if (buffer != null && valid[baseSlot] != 0 && hashes[baseSlot] == hash &&
                IsPersistentSlotValid(cache, baseSlot, isBuffer, epoch) &&
                data.SequenceEqual(buffer.AsSpan(baseSlot * stride, stride)))
            {
                int nowEpoch = DescriptorSetTrimPolicy.Epoch;
                cache.LastUseEpoch = nowEpoch;
                cache.LastHitEpoch = nowEpoch;
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 0;
                hit = true;
                return way0;
            }

            Auto<DescriptorSetCollection> way1 = sets[baseSlot + 1];
            if (buffer != null && valid[baseSlot + 1] != 0 && hashes[baseSlot + 1] == hash &&
                IsPersistentSlotValid(cache, baseSlot + 1, isBuffer, epoch) &&
                data.SequenceEqual(buffer.AsSpan((baseSlot + 1) * stride, stride)))
            {
                int nowEpoch = DescriptorSetTrimPolicy.Epoch;
                cache.LastUseEpoch = nowEpoch;
                cache.LastHitEpoch = nowEpoch;
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 0;
                hit = true;
                return way1;
            }

            if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 16)
            {
                cache.BypassRemaining = 256;
                return null;
            }

            // Pick a target slot that is either unallocated/invalidated or idle (not referenced by any in-flight CB).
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

        internal void CommitPersistentDescriptorSet(
            int setIndex,
            int slot,
            ReadOnlySpan<byte> data,
            ulong hash,
            long epoch,
            ulong bucketMask)
        {
            PersistentSetCache cache = _persistentCaches?[setIndex];
            if (cache == null || (uint)slot >= (uint)cache.Sets.Length || cache.Stride != data.Length)
            {
                return;
            }

            byte[] buffer = cache.Data ?? (cache.Data = cache.Stride > 0 ? new byte[cache.Sets.Length * cache.Stride] : Array.Empty<byte>());
            data.CopyTo(buffer.AsSpan(slot * cache.Stride, cache.Stride));
            cache.Hashes[slot] = hash;
            cache.SlotEpochs[slot] = epoch;
            cache.SlotBucketMasks[slot] = bucketMask;
            cache.Valid[slot] = 1;
            cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
        }

        private static int PersistentSetSlotCapacity(int setIndex, int length)
        {
            // RewindBox (adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath): size persistent
            // slot capacity by set class so streaming Uniform (Set 0) shaders never pin 64 Vulkan sets / 32 KiB
            // Gen2 buffers while Texture/Image sets keep high associativity for UE4 materials (<= 32 KiB SOH).
            if (setIndex == PipelineBase.UniformSetIndex)
            {
                if (length <= 512)
                {
                    return 8;
                }

                if (length <= 1024)
                {
                    return 4;
                }

                if (length <= 2048)
                {
                    return 2;
                }

                return 1;
            }

            if (setIndex == PipelineBase.StorageSetIndex)
            {
                if (length <= 512)
                {
                    return 16;
                }

                if (length <= 1024)
                {
                    return 8;
                }

                if (length <= 2048)
                {
                    return 4;
                }

                if (length <= 4096)
                {
                    return 2;
                }

                return 1;
            }

            if (length <= 1024)
            {
                return 32;
            }

            if (length <= 2048)
            {
                return 16;
            }

            if (length <= 4096)
            {
                return 8;
            }

            if (length <= 8192)
            {
                return 4;
            }

            return 1;
        }

        private static int WrittenSetSlotCapacity(int length)
        {
            // RewindBox (adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath): bound per-CB
            // WrittenSetCache to <= 8 KiB SOH (16 slots max) to prevent 32 KiB Gen2 retention across programs.
            if (length <= 0)
            {
                return 1;
            }

            if (length <= 512)
            {
                return 16;
            }

            if (length <= 1024)
            {
                return 8;
            }

            if (length <= 2048)
            {
                return 4;
            }

            if (length <= 4096)
            {
                return 2;
            }

            return 1;
        }'''

# --- 4. PipelineLayoutCacheEntry.cs (B12) ---

PLCE_OLD_1 = '''                        for (int i = 0; i < _persistentCaches.Count && released < budget; i++)
                        {
                            ShaderCollection.PersistentSetCache persistent = _persistentCaches[i];
                            if (idle || epoch - persistent.LastUseEpoch >= idleEpochs * 2)
                            {
                                int freed = persistent.ReleaseAll();
                                if (freed > 0)
                                {
                                    _persistentCachedSets -= freed;
                                    released += freed;
                                }
                            }
                        }'''

PLCE_NEW_1 = '''                        for (int i = 0; i < _persistentCaches.Count && released < budget; i++)
                        {
                            ShaderCollection.PersistentSetCache persistent = _persistentCaches[i];
                            int persistentIdleEpochs = persistent.SetIndex is PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex
                                ? idleEpochs * 2
                                : idleEpochs;
                            bool staleUniform = persistent.SetIndex == PipelineBase.UniformSetIndex &&
                                epoch - persistent.LastHitEpoch >= idleEpochs;
                            if (idle || epoch - persistent.LastUseEpoch >= persistentIdleEpochs || staleUniform)
                            {
                                int freed = persistent.ReleaseAll();
                                if (freed > 0 || idle)
                                {
                                    if (staleUniform && !idle && persistent.ConsecutiveMisses >= 14)
                                    {
                                        persistent.ConsecutiveMisses = 14;
                                        persistent.BypassRemaining = 256;
                                    }
                                    else
                                    {
                                        persistent.ConsecutiveMisses = 0;
                                        persistent.BypassRemaining = 0;
                                    }
                                }

                                if (freed > 0)
                                {
                                    _persistentCachedSets -= freed;
                                    released += freed;
                                }
                            }
                        }'''

# --- 5. DescriptorSetUpdater.cs (B12 + D16) ---

DSU_OLD_1 = '''            long descriptorsWritten = 0;
            ulong bucketMask = 0;
            bool allowPersistent = true;'''

DSU_NEW_1 = '''            long descriptorsWritten = 0;
            ulong bucketMask = 0;
            bool allowPersistent = setIndex != PipelineBase.UniformSetIndex || !program.ShouldBypassPersistentUniform();'''

# --- 6. TextureStorage.cs (D16) ---

TS_OLD_1 = '''        public void QueueWriteToReadBarrier(CommandBufferScoped cbs, AccessFlags dstAccessFlags, PipelineStageFlags dstStageFlags)
        {
            _lastReadAccess |= dstAccessFlags;
            _lastReadStage |= dstStageFlags;

            if (_lastModificationAccess != AccessFlags.None)
            {'''

TS_NEW_1 = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void QueueWriteToReadBarrier(CommandBufferScoped cbs, AccessFlags dstAccessFlags, PipelineStageFlags dstStageFlags)
        {
            _lastReadAccess |= dstAccessFlags;
            _lastReadStage |= dstStageFlags;

            if (_lastModificationAccess != AccessFlags.None ||
                (_readCoverageAccess != AccessFlags.None && (dstStageFlags & ~_readCoveredStages) != 0))
            {
                QueueWriteToReadBarrierSlow(cbs, dstAccessFlags, dstStageFlags);
            }
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        private void QueueWriteToReadBarrierSlow(CommandBufferScoped cbs, AccessFlags dstAccessFlags, PipelineStageFlags dstStageFlags)
        {
            if (_lastModificationAccess != AccessFlags.None)
            {'''


def apply(source: Path):
    source = Path(source)
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == expected, f'{rel}: baseline mismatch {actual} != {expected}'

    sched = source / SCHEDULER
    once(sched, SCHED_OLD_1, SCHED_NEW_1)
    once(sched, SCHED_OLD_2, SCHED_NEW_2)
    once(sched, SCHED_OLD_3, SCHED_NEW_3)
    once(sched, SCHED_OLD_4, SCHED_NEW_4)

    cache = source / PIPELINE_CACHE
    once(cache, CACHE_OLD_1, CACHE_NEW_1)

    shader = source / SHADER_COLLECTION
    once(shader, SHADER_OLD_1, SHADER_NEW_1)
    once(shader, SHADER_OLD_2, SHADER_NEW_2)

    plce = source / LAYOUT_ENTRY
    once(plce, PLCE_OLD_1, PLCE_NEW_1)

    dsu = source / DESCRIPTOR_UPDATER
    once(dsu, DSU_OLD_1, DSU_NEW_1)

    ts = source / TEXTURE_STORAGE
    once(ts, TS_OLD_1, TS_NEW_1)

    return [source / rel for rel in BASELINE]
