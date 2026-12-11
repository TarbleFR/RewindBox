"""MeloNX Lot 45 (IPA 911 / Lot 44 Segment 18 physical profile):
- P0 Correctness (DescriptorSetUpdater.cs): split Lot 44's shared _lastBufferViewGlobalVersion into independent
  _lastBufferTextureGlobalVersion and _lastBufferImageGlobalVersion checked and updated per set inside
  UpdateAndBindDescriptorSets, preventing BufferImage refreshes from hiding pending BufferTexture refreshes (or
  vice versa) across draws, dispatches, and compatible-layout switches.
- Axis B18 + D28 (ShaderCollection.cs, DescriptorSetManager.cs, PipelineLayoutCache.cs, PipelineLayoutCacheEntry.cs):
  dynamic on-demand PersistentSetCache growth (initial capacity min(maxCapacity, 4) <= 4 KiB SOH, collision-free
  doubling 4 -> 8 -> 16 -> 32 -> 64 and up to 128 for <= 512 B Set 2/3, shrinking back on ReleaseAll), slashing
  cold-shader Gen2 byte[] growth (~16x smaller on 1-4 material shaders) while doubling hot uber-shader Set 1/2
  persistent capacity; adaptive descriptor rollover pool multiplier (4x = 32 sets for <= 32 descriptors, 2x = 16
  sets for 33..128 descriptors) to curb Metal descriptor pool buffer RAM (112 MiB across 1,766 pools in Seg 18);
  idle-only layout/persistent trim aligned to 25 s when device RAM <= 10% (deviceShort) without touching active
  working-set trimming.
- Axis D28 (ShaderCollection.cs, DescriptorSetUpdater.cs): exact precomputed per-binding UsedUniform/Storage/Texture/Image
  bitmasks and per-binding dirty tracking in DescriptorSetUpdater so unrelated setter/Rebind updates on unused slots
  elide UpdateAndBind in O(1) when the bound program (or SameBindings prefix) already synced that set on the active CB;
  same-view stage-only changes in SetTextureAndSampler / SetImage / SetTextureAndSamplerIdentitySwizzle update
  barrier stage without dirtying identical Vulkan descriptors.
- Axis D29 (DescriptorSetUpdater.cs, PipelineBase.cs): same-array stage-only fast path in SetTextureArraySeparate,
  SetImageArraySeparate, SetTextureArray, and SetImageArray (preserving QueueWriteToReadBarriers without bind-count
  churn or redundant dirtying); guard SignalStateChange() (via graphics-only SignalGraphicsStateChange) on actual
  pipeline state mutation in SetScissors, SetViewports, SetBlendState, SetDepthBias, SetDepthClamp, SetLineParameters,
  SetLogicOpState, SetMultisampleState, SetPatchParameters, SetPrimitiveRestart, SetPrimitiveTopology,
  SetRasterizerDiscard, and same-program SetProgram (37,360 CreatePipeline calls/5 s in Seg 18).

No physical iPhone visual, FPS, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path


def _replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise RuntimeError(
            f'adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision: {label}: expected 1 match, found {count}'
        )
    return text.replace(old, new, 1)

DSU = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
SHADER_COLL = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DSM = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetManager.cs'
PLC = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCache.cs'
PLCE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
PIPELINE_BASE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'

BASELINE = {
    DSU: '68dbf32a5e9a0d334ded4a1aed4961856c97c029eb57b0784d23acc94c29d166',
    SHADER_COLL: '85da86a7c03297be7f38c42107f2ceb78f5bcf881b687a8e750f34badb6a2ca9',
    DSM: '82ad68c7369adcaa74bc216271851dbb802f55f61cbbf7058c3ee8bbf26589bd',
    PLC: '3dfd5ceea0feda0e63c268d84c3e7a35f00b9b8f1d12425e65a4fbe88394dccd',
    PLCE: '74cc62a9acf081e7d5c42512b72344665d0e866e7a29cc0192ce8ae50a10d523',
    PIPELINE_BASE: 'b6954834bfd12265c98cde393e1aab936f7c35cd750399d1e6dbb488c6c19461',
}

# ---------------------------------------------------------------------------
# 1. ShaderCollection.cs
#    - Precomputed per-binding UsedUniform/Storage/Texture/Image bitmasks
#    - Dynamic on-demand PersistentSetCache growth (4 -> 8 -> ... -> 128) & shrink on ReleaseAll
# ---------------------------------------------------------------------------
SC_FIELDS_OLD = '''        internal DescriptorSetUpdater.DirtyFlags BufferViewDirtyFlags { get; }
        internal bool Set2HasTextureArray { get; }
        public DescriptorSetTemplate[] Templates { get; }'''

SC_FIELDS_NEW = '''        internal DescriptorSetUpdater.DirtyFlags BufferViewDirtyFlags { get; }
        internal bool Set2HasTextureArray { get; }
        // RewindBox (adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision): exact precomputed
        // per-binding usage masks for O(1) DescriptorSetUpdater elision when unused slots change.
        internal ulong UsedUniformLo { get; }
        internal ulong UsedUniformHi { get; }
        internal bool UniformMaskComplete { get; }
        internal ulong UsedStorageLo { get; }
        internal ulong UsedStorageHi { get; }
        internal bool StorageMaskComplete { get; }
        internal ulong UsedTexture0 { get; }
        internal ulong UsedTexture1 { get; }
        internal ulong UsedTexture2 { get; }
        internal ulong UsedTexture3 { get; }
        internal ulong UsedTexture4 { get; }
        internal bool TextureMaskComplete { get; }
        internal ulong UsedImage0 { get; }
        internal ulong UsedImage1 { get; }
        internal ulong UsedImage2 { get; }
        internal bool ImageMaskComplete { get; }
        public DescriptorSetTemplate[] Templates { get; }'''

SC_PERSIST_CLASS_OLD = '''        internal sealed class PersistentSetCache
        {
            public readonly Auto<DescriptorSetCollection>[] Sets;
            public readonly ulong[] Hashes;
            public readonly long[] SlotEpochs;
            public readonly ulong[] SlotBucketMasks;
            public readonly byte[] Valid;
            // RewindBox (adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath): lazy-allocated
            // on first commit and nulled in ReleaseAll() so idle or streaming programs return Gen2 byte[] RAM.
            public byte[] Data;
            // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): 4-way set-associative
            // grouping (2-way/1-way fallback for small capacities) reduces in-flight pair collisions across UE4 materials.
            public readonly byte[] GroupVictim;
            public readonly int SetIndex;
            public readonly int Stride;
            public readonly int GroupMask;
            public readonly int Ways;
            public int LastUseEpoch;
            public int LastHitEpoch;
            public int ConsecutiveMisses;
            public int BypassRemaining;
            // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): 4-slot 2-hit
            // admission filter for Set 0 Uniform persistent caching so streaming UBO shaders never allocate
            // wasted sets while alternating 2..4 UBO working sets still admit cleanly.
            public ulong LastProbeHash0;
            public ulong LastProbeHash1;
            public ulong LastProbeHash2;
            public ulong LastProbeHash3;

            public bool MatchOrRecordProbeHash(ulong hash)
            {
                ulong key = hash == 0 ? 1UL : hash;
                if (LastProbeHash0 == key || LastProbeHash1 == key || LastProbeHash2 == key || LastProbeHash3 == key)
                {
                    return true;
                }

                LastProbeHash3 = LastProbeHash2;
                LastProbeHash2 = LastProbeHash1;
                LastProbeHash1 = LastProbeHash0;
                LastProbeHash0 = key;
                return false;
            }

            public void ClearProbeHashes()
            {
                LastProbeHash0 = 0;
                LastProbeHash1 = 0;
                LastProbeHash2 = 0;
                LastProbeHash3 = 0;
            }

            public PersistentSetCache(int setIndex, int capacity, int stride)
            {
                Sets = new Auto<DescriptorSetCollection>[capacity];
                Hashes = new ulong[capacity];
                SlotEpochs = new long[capacity];
                SlotBucketMasks = new ulong[capacity];
                Valid = new byte[capacity];
                Data = null;
                int ways = capacity >= 4 ? 4 : (capacity >= 2 ? 2 : 1);
                int groups = capacity / ways;
                GroupVictim = new byte[groups];
                SetIndex = setIndex;
                GroupMask = groups - 1;
                Ways = ways;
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
                ClearProbeHashes();
                return freed;
            }
        }'''

SC_PERSIST_CLASS_NEW = '''        internal sealed class PersistentSetCache
        {
            // RewindBox (adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision): grow on demand
            // from <= 4 slots (<= 4 KiB SOH) up to MaxCapacity (<= 64 KiB SOH) on 4-way group saturation and
            // shrink back on ReleaseAll() so cold/1-4 material shaders do not retain 64 KiB Gen2 arrays.
            public Auto<DescriptorSetCollection>[] Sets;
            public ulong[] Hashes;
            public long[] SlotEpochs;
            public ulong[] SlotBucketMasks;
            public byte[] Valid;
            // RewindBox (adapt_unblock_replay_cache_persist_uniform_pools_and_barrier_fastpath): lazy-allocated
            // on first commit and nulled in ReleaseAll() so idle or streaming programs return Gen2 byte[] RAM.
            public byte[] Data;
            // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): 4-way set-associative
            // grouping (2-way/1-way fallback for small capacities) reduces in-flight pair collisions across UE4 materials.
            public byte[] GroupVictim;
            public readonly int SetIndex;
            public readonly int Stride;
            public readonly int MaxCapacity;
            public readonly int InitialCapacity;
            public int GroupMask;
            public readonly int Ways;
            public int LastUseEpoch;
            public int LastHitEpoch;
            public int ConsecutiveMisses;
            public int BypassRemaining;
            // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): 4-slot 2-hit
            // admission filter for Set 0 Uniform persistent caching so streaming UBO shaders never allocate
            // wasted sets while alternating 2..4 UBO working sets still admit cleanly.
            public ulong LastProbeHash0;
            public ulong LastProbeHash1;
            public ulong LastProbeHash2;
            public ulong LastProbeHash3;

            public bool MatchOrRecordProbeHash(ulong hash)
            {
                ulong key = hash == 0 ? 1UL : hash;
                if (LastProbeHash0 == key || LastProbeHash1 == key || LastProbeHash2 == key || LastProbeHash3 == key)
                {
                    return true;
                }

                LastProbeHash3 = LastProbeHash2;
                LastProbeHash2 = LastProbeHash1;
                LastProbeHash1 = LastProbeHash0;
                LastProbeHash0 = key;
                return false;
            }

            public void ClearProbeHashes()
            {
                LastProbeHash0 = 0;
                LastProbeHash1 = 0;
                LastProbeHash2 = 0;
                LastProbeHash3 = 0;
            }

            public PersistentSetCache(int setIndex, int maxCapacity, int stride)
            {
                int initialCapacity = Math.Min(maxCapacity, 4);
                Sets = new Auto<DescriptorSetCollection>[initialCapacity];
                Hashes = new ulong[initialCapacity];
                SlotEpochs = new long[initialCapacity];
                SlotBucketMasks = new ulong[initialCapacity];
                Valid = new byte[initialCapacity];
                Data = null;
                int ways = initialCapacity >= 4 ? 4 : (initialCapacity >= 2 ? 2 : 1);
                int groups = initialCapacity / ways;
                GroupVictim = new byte[groups];
                SetIndex = setIndex;
                MaxCapacity = maxCapacity;
                InitialCapacity = initialCapacity;
                GroupMask = groups - 1;
                Ways = ways;
                Stride = stride;
                int nowEpoch = DescriptorSetTrimPolicy.Epoch;
                LastUseEpoch = nowEpoch;
                LastHitEpoch = nowEpoch;
            }

            internal bool TryGrow()
            {
                int oldCap = Sets.Length;
                if (Ways != 4 || oldCap >= MaxCapacity)
                {
                    return false;
                }

                int newCap = Math.Min(oldCap * 2, MaxCapacity);
                if (newCap <= oldCap)
                {
                    return false;
                }

                int oldGroups = oldCap >> 2;
                int newGroups = newCap >> 2;
                int newGroupMask = newGroups - 1;

                var newSets = new Auto<DescriptorSetCollection>[newCap];
                var newHashes = new ulong[newCap];
                var newSlotEpochs = new long[newCap];
                var newSlotBucketMasks = new ulong[newCap];
                var newValid = new byte[newCap];
                var newGroupVictim = new byte[newGroups];
                byte[] oldData = Data;
                byte[] newData = oldData != null && Stride > 0 ? new byte[newCap * Stride] : null;

                // Doubling 4-way groups splits each old 4-slot group g into disjoint new groups g and (g + oldGroups),
                // so every valid entry and every invalid allocated set fits with zero overflow and zero pool churn.
                for (int g = 0; g < oldGroups; g++)
                {
                    int oldBase = g << 2;
                    int baseA = g << 2;
                    int baseB = (g + oldGroups) << 2;
                    int countA = 0;
                    int countB = 0;

                    for (int w = 0; w < 4; w++)
                    {
                        int oldIdx = oldBase + w;
                        if (Valid[oldIdx] == 0)
                        {
                            continue;
                        }

                        ulong h = Hashes[oldIdx];
                        int targetGroup = (int)(h ^ (h >> 32)) & newGroupMask;
                        int dst = (targetGroup != g && countB < 4) ? (baseB + countB++) : (baseA + countA++);

                        newSets[dst] = Sets[oldIdx];
                        newHashes[dst] = h;
                        newSlotEpochs[dst] = SlotEpochs[oldIdx];
                        newSlotBucketMasks[dst] = SlotBucketMasks[oldIdx];
                        newValid[dst] = 1;
                        if (newData != null)
                        {
                            oldData.AsSpan(oldIdx * Stride, Stride).CopyTo(newData.AsSpan(dst * Stride, Stride));
                        }
                    }

                    for (int w = 0; w < 4; w++)
                    {
                        int oldIdx = oldBase + w;
                        if (Valid[oldIdx] != 0)
                        {
                            continue;
                        }

                        Auto<DescriptorSetCollection> idleSet = Sets[oldIdx];
                        if (idleSet != null)
                        {
                            int dst = countA < 4 ? (baseA + countA++) : (baseB + countB++);
                            newSets[dst] = idleSet;
                        }
                    }
                }

                Sets = newSets;
                Hashes = newHashes;
                SlotEpochs = newSlotEpochs;
                SlotBucketMasks = newSlotBucketMasks;
                Valid = newValid;
                Data = newData;
                GroupVictim = newGroupVictim;
                GroupMask = newGroupMask;
                return true;
            }

            internal int ReleaseAll()
            {
                int freed = 0;
                Auto<DescriptorSetCollection>[] sets = Sets;
                byte[] valid = Valid;
                for (int i = 0; i < sets.Length; i++)
                {
                    Auto<DescriptorSetCollection> set = sets[i];
                    if (set != null)
                    {
                        sets[i] = null;
                        set.Dispose();
                        freed++;
                    }

                    valid[i] = 0;
                }

                Data = null;
                if (sets.Length > InitialCapacity)
                {
                    int cap = InitialCapacity;
                    int groups = cap / Ways;
                    Sets = new Auto<DescriptorSetCollection>[cap];
                    Hashes = new ulong[cap];
                    SlotEpochs = new long[cap];
                    SlotBucketMasks = new ulong[cap];
                    Valid = new byte[cap];
                    GroupVictim = new byte[groups];
                    GroupMask = groups - 1;
                }

                ClearProbeHashes();
                return freed;
            }
        }'''

SC_CTOR_OLD = '''            BufferViewDirtyFlags = DescriptorSetUpdater.BufferViewSets(BindingSegments);
            Set2HasTextureArray = HasIncrementalArrayCandidateInSet2(BindingSegments);'''

SC_CTOR_NEW = '''            BufferViewDirtyFlags = DescriptorSetUpdater.BufferViewSets(BindingSegments);
            Set2HasTextureArray = HasIncrementalArrayCandidateInSet2(BindingSegments);
            (UsedUniformLo, UsedUniformHi, UniformMaskComplete) = BuildBufferUsedMask(BindingSegments, PipelineBase.UniformSetIndex);
            (UsedStorageLo, UsedStorageHi, StorageMaskComplete) = BuildBufferUsedMask(BindingSegments, PipelineBase.StorageSetIndex);
            (UsedTexture0, UsedTexture1, UsedTexture2, UsedTexture3, UsedTexture4, TextureMaskComplete) = BuildTextureUsedMask(BindingSegments);
            (UsedImage0, UsedImage1, UsedImage2, ImageMaskComplete) = BuildImageUsedMask(BindingSegments);'''

SC_GROW_OLD = '''            // Pick a target slot: first prefer an unallocated/invalidated idle slot; otherwise round-robin idle ways.
            int target = -1;
            for (int w = 0; w < ways; w++)
            {
                int idx = baseSlot + w;
                Auto<DescriptorSetCollection> s = sets[idx];
                if (valid[idx] == 0 && (s == null || !s.HasRentedCommandBufferDependency(cbp)))
                {
                    target = idx;
                    break;
                }
            }

            if (target < 0)
            {'''

SC_GROW_NEW = '''            // Pick a target slot: first prefer an unallocated/invalidated idle slot; on 4-way group saturation,
            // grow dynamically up to MaxCapacity before evicting so cold shaders stay <= 4 KiB while hot uber-shaders scale.
            int target = -1;
            for (int w = 0; w < ways; w++)
            {
                int idx = baseSlot + w;
                Auto<DescriptorSetCollection> s = sets[idx];
                if (valid[idx] == 0 && (s == null || !s.HasRentedCommandBufferDependency(cbp)))
                {
                    target = idx;
                    break;
                }
            }

            if (target < 0 && sets.Length < cache.MaxCapacity && cache.TryGrow())
            {
                sets = cache.Sets;
                valid = cache.Valid;
                group = (int)(hash ^ (hash >> 32)) & cache.GroupMask;
                baseSlot = group << 2;

                for (int w = 0; w < ways; w++)
                {
                    int idx = baseSlot + w;
                    Auto<DescriptorSetCollection> s = sets[idx];
                    if (valid[idx] == 0 && (s == null || !s.HasRentedCommandBufferDependency(cbp)))
                    {
                        target = idx;
                        break;
                    }
                }
            }

            if (target < 0)
            {'''

SC_CAP_OLD = '''            if (setIndex == PipelineBase.StorageSetIndex)
            {
                if (length <= 512)
                {
                    return 32;
                }

                if (length <= 1024)
                {
                    return 16;
                }

                if (length <= 2048)
                {
                    return 8;
                }

                if (length <= 4096)
                {
                    return 4;
                }

                return 1;
            }

            if (length <= 1024)
            {
                return 64;
            }

            if (length <= 2048)
            {
                return 32;
            }

            if (length <= 4096)
            {
                return 16;
            }

            if (length <= 8192)
            {
                return 8;
            }

            if (length <= 16384)
            {
                return 4;
            }

            return 1;
        }'''

SC_CAP_NEW = '''            if (setIndex == PipelineBase.StorageSetIndex)
            {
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

            if (length <= 512)
            {
                return 128;
            }

            if (length <= 1024)
            {
                return 64;
            }

            if (length <= 2048)
            {
                return 32;
            }

            if (length <= 4096)
            {
                return 16;
            }

            if (length <= 8192)
            {
                return 8;
            }

            if (length <= 16384)
            {
                return 4;
            }

            return 1;
        }

        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        internal bool OverlapsUniformDirty(ulong lo, ulong hi)
        {
            return ((lo & UsedUniformLo) | (hi & UsedUniformHi)) != 0;
        }

        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        internal bool OverlapsStorageDirty(ulong lo, ulong hi)
        {
            return ((lo & UsedStorageLo) | (hi & UsedStorageHi)) != 0;
        }

        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        internal bool OverlapsTextureDirty(ulong m0, ulong m1, ulong m2, ulong m3, ulong m4)
        {
            return ((m0 & UsedTexture0) | (m1 & UsedTexture1) | (m2 & UsedTexture2) | (m3 & UsedTexture3) | (m4 & UsedTexture4)) != 0;
        }

        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        internal bool OverlapsImageDirty(ulong m0, ulong m1, ulong m2)
        {
            return ((m0 & UsedImage0) | (m1 & UsedImage1) | (m2 & UsedImage2)) != 0;
        }

        private static (ulong Lo, ulong Hi, bool Complete) BuildBufferUsedMask(ResourceBindingSegment[][] segments, int setIndex)
        {
            ulong lo = 0;
            ulong hi = 0;
            if ((uint)setIndex >= (uint)segments.Length)
            {
                return (0, 0, true);
            }

            foreach (ResourceBindingSegment segment in segments[setIndex])
            {
                if (segment.IsArray)
                {
                    return (ulong.MaxValue, ulong.MaxValue, false);
                }

                for (int i = 0; i < segment.Count; i++)
                {
                    int b = segment.Binding + i;
                    if ((uint)b < 64u)
                    {
                        lo |= 1UL << b;
                    }
                    else if ((uint)b < 128u)
                    {
                        hi |= 1UL << (b - 64);
                    }
                    else
                    {
                        return (ulong.MaxValue, ulong.MaxValue, false);
                    }
                }
            }

            return (lo, hi, true);
        }

        private static (ulong M0, ulong M1, ulong M2, ulong M3, ulong M4, bool Complete) BuildTextureUsedMask(ResourceBindingSegment[][] segments)
        {
            ulong m0 = 0, m1 = 0, m2 = 0, m3 = 0, m4 = 0;
            if (segments.Length <= PipelineBase.TextureSetIndex)
            {
                return (0, 0, 0, 0, 0, true);
            }

            foreach (ResourceBindingSegment segment in segments[PipelineBase.TextureSetIndex])
            {
                if (segment.IsArray)
                {
                    return (ulong.MaxValue, ulong.MaxValue, ulong.MaxValue, ulong.MaxValue, ulong.MaxValue, false);
                }

                for (int i = 0; i < segment.Count; i++)
                {
                    int b = segment.Binding + i;
                    int word = b >> 6;
                    if (b < 0 || word > 4)
                    {
                        return (ulong.MaxValue, ulong.MaxValue, ulong.MaxValue, ulong.MaxValue, ulong.MaxValue, false);
                    }

                    ulong bit = 1UL << (b & 63);
                    switch (word)
                    {
                        case 0: m0 |= bit; break;
                        case 1: m1 |= bit; break;
                        case 2: m2 |= bit; break;
                        case 3: m3 |= bit; break;
                        default: m4 |= bit; break;
                    }
                }
            }

            return (m0, m1, m2, m3, m4, true);
        }

        private static (ulong M0, ulong M1, ulong M2, bool Complete) BuildImageUsedMask(ResourceBindingSegment[][] segments)
        {
            ulong m0 = 0, m1 = 0, m2 = 0;
            if (segments.Length <= PipelineBase.ImageSetIndex)
            {
                return (0, 0, 0, true);
            }

            foreach (ResourceBindingSegment segment in segments[PipelineBase.ImageSetIndex])
            {
                if (segment.IsArray)
                {
                    return (ulong.MaxValue, ulong.MaxValue, ulong.MaxValue, false);
                }

                for (int i = 0; i < segment.Count; i++)
                {
                    int b = segment.Binding + i;
                    int word = b >> 6;
                    if (b < 0 || word > 2)
                    {
                        return (ulong.MaxValue, ulong.MaxValue, ulong.MaxValue, false);
                    }

                    ulong bit = 1UL << (b & 63);
                    switch (word)
                    {
                        case 0: m0 |= bit; break;
                        case 1: m1 |= bit; break;
                        default: m2 |= bit; break;
                    }
                }
            }

            return (m0, m1, m2, true);
        }'''

# ---------------------------------------------------------------------------
# 2. DescriptorSetUpdater.cs
#    - P0: split _lastBufferViewGlobalVersion -> _lastBufferTextureGlobalVersion + _lastBufferImageGlobalVersion
#    - Axis D28: exact per-binding dirty bitmasks + O(1) UsedMask elision + stage-only no-dirty on SetTexture/Image
#    - Axis D29: same-array stage-only fast path on SetTextureArray[Separate] / SetImageArray[Separate]
# ---------------------------------------------------------------------------
DSU_FIELDS_OLD = '''        private readonly int[] _bufferTextureVersions;
        private readonly int[] _bufferImageVersions;
        private int _lastBufferViewGlobalVersion = -1;'''

DSU_FIELDS_NEW = '''        private readonly int[] _bufferTextureVersions;
        private readonly int[] _bufferImageVersions;
        // RewindBox (adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision): independent Texture/Image
        // buffer-view storage versions and per-binding dirty bitmasks for O(1) unused-slot descriptor elision.
        private int _lastBufferTextureGlobalVersion = -1;
        private int _lastBufferImageGlobalVersion = -1;
        private ulong _dirtyUniformLo = ulong.MaxValue;
        private ulong _dirtyUniformHi = ulong.MaxValue;
        private ulong _dirtyStorageLo = ulong.MaxValue;
        private ulong _dirtyStorageHi = ulong.MaxValue;
        private ulong _dirtyTexture0 = ulong.MaxValue;
        private ulong _dirtyTexture1 = ulong.MaxValue;
        private ulong _dirtyTexture2 = ulong.MaxValue;
        private ulong _dirtyTexture3 = ulong.MaxValue;
        private ulong _dirtyTexture4 = ulong.MaxValue;
        private ulong _dirtyImage0 = ulong.MaxValue;
        private ulong _dirtyImage1 = ulong.MaxValue;
        private ulong _dirtyImage2 = ulong.MaxValue;
        private ShaderCollection _syncedProgram;
        private nint _syncedCbHandle;
        private byte _syncedSets;'''

DSU_INVAL_OLD = '''        private void InvalidateBoundDescriptorSets()
        {
            _boundGraphicsCbHandle = 0;
            _boundGraphicsPlce = null;
            _boundComputeCbHandle = 0;
            _boundComputePlce = null;
            _dummyReferencedCbHandle = 0;
        }'''

DSU_INVAL_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void MarkUniformDirty(int binding)
        {
            if ((uint)binding < 64u)
            {
                _dirtyUniformLo |= 1UL << binding;
            }
            else if ((uint)binding < 128u)
            {
                _dirtyUniformHi |= 1UL << (binding - 64);
            }
            else
            {
                _dirtyUniformLo = ulong.MaxValue;
                _dirtyUniformHi = ulong.MaxValue;
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void MarkStorageDirty(int binding)
        {
            if ((uint)binding < 64u)
            {
                _dirtyStorageLo |= 1UL << binding;
            }
            else if ((uint)binding < 128u)
            {
                _dirtyStorageHi |= 1UL << (binding - 64);
            }
            else
            {
                _dirtyStorageLo = ulong.MaxValue;
                _dirtyStorageHi = ulong.MaxValue;
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void MarkTextureDirty(int binding)
        {
            int word = binding >> 6;
            if (binding < 0 || word > 4)
            {
                MarkAllTextureDirty();
                return;
            }

            ulong bit = 1UL << (binding & 63);
            switch (word)
            {
                case 0: _dirtyTexture0 |= bit; break;
                case 1: _dirtyTexture1 |= bit; break;
                case 2: _dirtyTexture2 |= bit; break;
                case 3: _dirtyTexture3 |= bit; break;
                default: _dirtyTexture4 |= bit; break;
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void MarkImageDirty(int binding)
        {
            int word = binding >> 6;
            if (binding < 0 || word > 2)
            {
                MarkAllImageDirty();
                return;
            }

            ulong bit = 1UL << (binding & 63);
            switch (word)
            {
                case 0: _dirtyImage0 |= bit; break;
                case 1: _dirtyImage1 |= bit; break;
                default: _dirtyImage2 |= bit; break;
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void MarkAllTextureDirty()
        {
            _dirtyTexture0 = ulong.MaxValue;
            _dirtyTexture1 = ulong.MaxValue;
            _dirtyTexture2 = ulong.MaxValue;
            _dirtyTexture3 = ulong.MaxValue;
            _dirtyTexture4 = ulong.MaxValue;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void MarkAllImageDirty()
        {
            _dirtyImage0 = ulong.MaxValue;
            _dirtyImage1 = ulong.MaxValue;
            _dirtyImage2 = ulong.MaxValue;
        }

        private void MarkAllBindingsDirty()
        {
            _dirtyUniformLo = ulong.MaxValue;
            _dirtyUniformHi = ulong.MaxValue;
            _dirtyStorageLo = ulong.MaxValue;
            _dirtyStorageHi = ulong.MaxValue;
            MarkAllTextureDirty();
            MarkAllImageDirty();
        }

        private void InvalidateBoundDescriptorSets()
        {
            _boundGraphicsCbHandle = 0;
            _boundGraphicsPlce = null;
            _boundComputeCbHandle = 0;
            _boundComputePlce = null;
            _dummyReferencedCbHandle = 0;
            _syncedProgram = null;
            _syncedCbHandle = 0;
            _syncedSets = 0;
            _lastBufferTextureGlobalVersion = -1;
            _lastBufferImageGlobalVersion = -1;
            MarkAllBindingsDirty();
        }'''

DSU_REBIND_OLD = '''                    if (BindingOverlaps(ref info, bindingOffset, s.Offset, s.Size))
                    {
                        s.Updater._uniformSet.Clear(binding);
                        s.Updater._uniformSetPd[binding] = 0;
                        s.Updater.SignalDirty(DirtyFlags.Uniform);
                    }
                }
            });

            _storageMirrored.Union(_storageSet).SignalSet(state, static (binding, s) =>
            {
                ref BufferRef bufferRef = ref s.Updater._storageBufferRefs[binding];
                if (bufferRef.Buffer == s.Buffer)
                {
                    ref DescriptorBufferInfo info = ref s.Updater._storageBuffers[binding];
                    int bindingOffset = bufferRef.Offset;

                    if (BindingOverlaps(ref info, bindingOffset, s.Offset, s.Size))
                    {
                        s.Updater._storageSet.Clear(binding);
                        s.Updater.SignalDirty(DirtyFlags.Storage);
                    }'''

DSU_REBIND_NEW = '''                    if (BindingOverlaps(ref info, bindingOffset, s.Offset, s.Size))
                    {
                        s.Updater._uniformSet.Clear(binding);
                        s.Updater._uniformSetPd[binding] = 0;
                        s.Updater.MarkUniformDirty(binding);
                        s.Updater.SignalDirty(DirtyFlags.Uniform);
                    }
                }
            });

            _storageMirrored.Union(_storageSet).SignalSet(state, static (binding, s) =>
            {
                ref BufferRef bufferRef = ref s.Updater._storageBufferRefs[binding];
                if (bufferRef.Buffer == s.Buffer)
                {
                    ref DescriptorBufferInfo info = ref s.Updater._storageBuffers[binding];
                    int bindingOffset = bufferRef.Offset;

                    if (BindingOverlaps(ref info, bindingOffset, s.Offset, s.Size))
                    {
                        s.Updater._storageSet.Clear(binding);
                        s.Updater.MarkStorageDirty(binding);
                        s.Updater.SignalDirty(DirtyFlags.Storage);
                    }'''

DSU_COPYFROM_OLD = '''            Array.Copy(other._bufferTextureVersions, _bufferTextureVersions, _bufferTextureVersions.Length);
            Array.Copy(other._bufferImageVersions, _bufferImageVersions, _bufferImageVersions.Length);
            _lastBufferViewGlobalVersion = -1;'''

DSU_COPYFROM_NEW = '''            Array.Copy(other._bufferTextureVersions, _bufferTextureVersions, _bufferTextureVersions.Length);
            Array.Copy(other._bufferImageVersions, _bufferImageVersions, _bufferImageVersions.Length);
            _lastBufferTextureGlobalVersion = -1;
            _lastBufferImageGlobalVersion = -1;'''

DSU_SETPROGRAM_OLD = '''            // RewindBox (adapt_same_program_descriptors, adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead):
            // check ReferenceEquals before layout prefix comparison; the same program always shares layout & push-descriptor mode.
            if (ReferenceEquals(program, _program))
            {
                RenderDetail.SameProgramSets++;
                _updateDescriptorCacheCbIndex = true;
                if (program.BufferViewDirtyFlags != DirtyFlags.None)
                {
                    int bvVer = TextureBuffer.GlobalStorageVersion;
                    if (bvVer != _lastBufferViewGlobalVersion)
                    {
                        _lastBufferViewGlobalVersion = bvVer;
                        _dirty |= program.BufferViewDirtyFlags;
                    }
                }
                return;
            }

            int compatibleThroughSet = program.CompatibleLayoutThroughSet(_program);
            bool sameLayout = program.HasSameLayout(_program);
            if (compatibleThroughSet < PipelineBase.UniformSetIndex ||
                _program == null ||
                program.UsePushDescriptors != _program.UsePushDescriptors)
            {
                // When set 0 layout or push-descriptor mode changes, push descriptor bindings are invalidated.

                AdvancePdSequence();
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
            }

            _program = program;
            _updateDescriptorCacheCbIndex = true;
            // Setters and buffer migrations may have marked these sets dirty
            // already. Compatible layouts never clear a pending invalidation.
            _dirty |= changed;'''

DSU_SETPROGRAM_NEW = '''            // RewindBox (adapt_same_program_descriptors, adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead):
            // check ReferenceEquals before layout prefix comparison; the same program always shares layout & push-descriptor mode.
            if (ReferenceEquals(program, _program))
            {
                RenderDetail.SameProgramSets++;
                _updateDescriptorCacheCbIndex = true;
                return;
            }

            int compatibleThroughSet = program.CompatibleLayoutThroughSet(_program);
            bool sameLayout = program.HasSameLayout(_program);
            if (compatibleThroughSet < PipelineBase.UniformSetIndex ||
                _program == null ||
                program.UsePushDescriptors != _program.UsePushDescriptors)
            {
                // When set 0 layout or push-descriptor mode changes, push descriptor bindings are invalidated.

                AdvancePdSequence();
            }

            // Vulkan spec 14.2.2: prefix-compatible layouts retain descriptor sets 0..compatibleThroughSet when
            // their binding segments match (zero push constant ranges in PipelineLayoutFactory).
            DirtyFlags changed = DirtyFlags.All;
            byte preservedSynced = 0;
            if (EncodingPolicy.IncrementalArrayDescriptors && isBound && _program != null &&
                compatibleThroughSet >= 0 && program.IsCompute == _program.IsCompute)
            {
                if (compatibleThroughSet >= PipelineBase.UniformSetIndex &&
                    program.UsePushDescriptors == _program.UsePushDescriptors &&
                    SameBindings(program, _program, PipelineBase.UniformSetIndex))
                {
                    changed &= ~DirtyFlags.Uniform;
                    if (!program.UsePushDescriptors)
                    {
                        preservedSynced |= 1 << PipelineBase.UniformSetIndex;
                    }
                }
                if (compatibleThroughSet >= PipelineBase.StorageSetIndex &&
                    SameBindings(program, _program, PipelineBase.StorageSetIndex))
                {
                    changed &= ~DirtyFlags.Storage;
                    preservedSynced |= 1 << PipelineBase.StorageSetIndex;
                }
                if (compatibleThroughSet >= PipelineBase.TextureSetIndex &&
                    !program.UpdateTexturesWithoutTemplate && !_program.UpdateTexturesWithoutTemplate &&
                    SameBindings(program, _program, PipelineBase.TextureSetIndex, scalarTextures: true))
                {
                    changed &= ~DirtyFlags.Texture;
                    preservedSynced |= 1 << PipelineBase.TextureSetIndex;
                }
                if (compatibleThroughSet >= PipelineBase.ImageSetIndex &&
                    SameScalarImages(program, _program))
                {
                    changed &= ~DirtyFlags.Image;
                    preservedSynced |= 1 << PipelineBase.ImageSetIndex;
                }
                if (sameLayout && SameNonBufferExtraSets(program, _program))
                {
                    changed &= ~(DirtyFlags.TextureArrayExtra | DirtyFlags.ImageArrayExtra);
                }
            }

            if (ReferenceEquals(_syncedProgram, _program) && (preservedSynced & _syncedSets) != 0)
            {
                _syncedProgram = program;
                _syncedSets = (byte)(_syncedSets & preservedSynced);
            }
            else
            {
                _syncedProgram = null;
                _syncedSets = 0;
            }

            _program = program;
            _updateDescriptorCacheCbIndex = true;
            // Setters and buffer migrations may have marked these sets dirty
            // already. Compatible layouts never clear a pending invalidation.
            _dirty |= changed;'''

DSU_SETIMAGE_OLD = '''                    changed = iRef.Stage != stage || !ReferenceEquals(iRef.ImageView, identityView) || hadBuffer;
                    if (changed)
                    {
                        iRef = new ImageRef(stage, view, identityView);
                        if (hadBuffer)
                        {
                            _bufferImageRefs[binding] = null;
                            _bufferImageVersions[binding] = 0;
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
                        _bufferImageVersions[binding] = 0;
                    }
                }
            }
            else
            {
                changed = !_imageRefs[binding].Equals(default(ImageRef)) || _bufferImageRefs[binding] != null;
                _imageRefs[binding] = default;
                _bufferImageRefs[binding] = null;
                _bufferImageVersions[binding] = 0;
            }

            if (changed)
            {
                SignalDirty(DirtyFlags.Image);
            }'''

DSU_SETIMAGE_NEW = '''                    bool descriptorChanged = !ReferenceEquals(iRef.ImageView, identityView) || hadBuffer;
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
                    view.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);

                    iRef = new ImageRef(stage, view, identityView);
                    if (hadBuffer)
                    {
                        _bufferImageRefs[binding] = null;
                        _bufferImageVersions[binding] = 0;
                    }
                }
            }
            else
            {
                changed = !_imageRefs[binding].Equals(default(ImageRef)) || _bufferImageRefs[binding] != null;
                _imageRefs[binding] = default;
                _bufferImageRefs[binding] = null;
                _bufferImageVersions[binding] = 0;
            }

            if (changed)
            {
                MarkImageDirty(binding);
                SignalDirty(DirtyFlags.Image);
            }'''

DSU_SETSTORAGE_OLD = '''                if (!currentBufferRef.Equals(newRef) || currentInfo.Range != info.Range)
                {
                    _storageSet.Clear(index);

                    currentInfo = info;
                    currentBufferRef = newRef;
                    SignalDirty(DirtyFlags.Storage);
                }
            }

            if (buffers.IsEmpty)
            {
                SignalDirty(DirtyFlags.Storage);
            }
        }

        public void SetStorageBuffers(CommandBuffer commandBuffer, int first, ReadOnlySpan<Auto<DisposableBuffer>> buffers)
        {
            for (int i = 0; i < buffers.Length; i++)
            {
                var vkBuffer = buffers[i];
                int index = first + i;

                ref BufferRef currentBufferRef = ref _storageBufferRefs[index];

                DescriptorBufferInfo info = new()
                {
                    Offset = 0,
                    Range = Vk.WholeSize,
                };

                BufferRef newRef = new(vkBuffer);

                ref DescriptorBufferInfo currentInfo = ref _storageBuffers[index];

                if (!currentBufferRef.Equals(newRef) || currentInfo.Range != info.Range)
                {
                    _storageSet.Clear(index);

                    currentInfo = info;
                    currentBufferRef = newRef;
                    SignalDirty(DirtyFlags.Storage);
                }
            }

            if (buffers.IsEmpty)
            {
                SignalDirty(DirtyFlags.Storage);
            }'''

DSU_SETSTORAGE_NEW = '''                if (!currentBufferRef.Equals(newRef) || currentInfo.Range != info.Range)
                {
                    _storageSet.Clear(index);

                    currentInfo = info;
                    currentBufferRef = newRef;
                    MarkStorageDirty(index);
                    SignalDirty(DirtyFlags.Storage);
                }
            }

            if (buffers.IsEmpty)
            {
                _dirtyStorageLo = ulong.MaxValue;
                _dirtyStorageHi = ulong.MaxValue;
                SignalDirty(DirtyFlags.Storage);
            }
        }

        public void SetStorageBuffers(CommandBuffer commandBuffer, int first, ReadOnlySpan<Auto<DisposableBuffer>> buffers)
        {
            for (int i = 0; i < buffers.Length; i++)
            {
                var vkBuffer = buffers[i];
                int index = first + i;

                ref BufferRef currentBufferRef = ref _storageBufferRefs[index];

                DescriptorBufferInfo info = new()
                {
                    Offset = 0,
                    Range = Vk.WholeSize,
                };

                BufferRef newRef = new(vkBuffer);

                ref DescriptorBufferInfo currentInfo = ref _storageBuffers[index];

                if (!currentBufferRef.Equals(newRef) || currentInfo.Range != info.Range)
                {
                    _storageSet.Clear(index);

                    currentInfo = info;
                    currentBufferRef = newRef;
                    MarkStorageDirty(index);
                    SignalDirty(DirtyFlags.Storage);
                }
            }

            if (buffers.IsEmpty)
            {
                _dirtyStorageLo = ulong.MaxValue;
                _dirtyStorageHi = ulong.MaxValue;
                SignalDirty(DirtyFlags.Storage);
            }'''

DSU_SETTEXTURE_OLD = '''                    changed = iRef.Stage != stage || !ReferenceEquals(iRef.ImageView, imageView) ||
                              !ReferenceEquals(iRef.Sampler, samplerAuto) || hadBuffer;
                    if (changed)
                    {
                        iRef = new TextureRef(stage, view, imageView, samplerAuto);
                        if (hadBuffer)
                        {
                            _bufferTextureRefs[binding] = null;
                            _bufferTextureVersions[binding] = 0;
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
                        _bufferTextureVersions[binding] = 0;
                    }
                }
            }
            else
            {
                changed = !_textureRefs[binding].Equals(default(TextureRef)) || _bufferTextureRefs[binding] != null;
                _textureRefs[binding] = default;
                _bufferTextureRefs[binding] = null;
                _bufferTextureVersions[binding] = 0;
            }

            if (changed)
            {
                SignalDirty(DirtyFlags.Texture);
            }
        }

        public void SetTextureAndSamplerIdentitySwizzle(
            CommandBufferScoped cbs,
            ShaderStage stage,
            int binding,
            ITexture texture,
            ISampler sampler)
        {
            if (texture is TextureView view)
            {
                view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stage.ConvertToPipelineStageFlags());

                ref TextureRef iRef = ref _textureRefs[binding];
                TextureRef newRef = new(stage, view, view.GetIdentityImageView(), ((SamplerHolder)sampler)?.GetSampler());
                bool hadBuffer = _bufferTextureRefs[binding] != null;
                bool changed = !iRef.Equals(newRef) || hadBuffer;

                if (changed)
                {
                    iRef = newRef;
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                        _bufferTextureVersions[binding] = 0;
                    }
                    SignalDirty(DirtyFlags.Texture);
                }
            }'''

DSU_SETTEXTURE_NEW = '''                    bool descriptorChanged = !ReferenceEquals(iRef.ImageView, imageView) ||
                                             !ReferenceEquals(iRef.Sampler, samplerAuto) || hadBuffer;
                    if (descriptorChanged || iRef.Stage != stage)
                    {
                        iRef = new TextureRef(stage, view, imageView, samplerAuto);
                        if (hadBuffer)
                        {
                            _bufferTextureRefs[binding] = null;
                            _bufferTextureVersions[binding] = 0;
                        }
                    }

                    changed = descriptorChanged;
                }
                else
                {
                    iRef.View?.ClearUsage(FeedbackLoopHazards);
                    view.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);

                    iRef = new TextureRef(stage, view, imageView, samplerAuto);
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                        _bufferTextureVersions[binding] = 0;
                    }
                }
            }
            else
            {
                changed = !_textureRefs[binding].Equals(default(TextureRef)) || _bufferTextureRefs[binding] != null;
                _textureRefs[binding] = default;
                _bufferTextureRefs[binding] = null;
                _bufferTextureVersions[binding] = 0;
            }

            if (changed)
            {
                MarkTextureDirty(binding);
                SignalDirty(DirtyFlags.Texture);
            }
        }

        public void SetTextureAndSamplerIdentitySwizzle(
            CommandBufferScoped cbs,
            ShaderStage stage,
            int binding,
            ITexture texture,
            ISampler sampler)
        {
            if (texture is TextureView view)
            {
                view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stage.ConvertToPipelineStageFlags());

                ref TextureRef iRef = ref _textureRefs[binding];
                Auto<DisposableImageView> identityView = view.GetIdentityImageView();
                Auto<DisposableSampler> samplerAuto = ((SamplerHolder)sampler)?.GetSampler();
                bool hadBuffer = _bufferTextureRefs[binding] != null;
                bool descriptorChanged = !ReferenceEquals(iRef.View, view) ||
                                         !ReferenceEquals(iRef.ImageView, identityView) ||
                                         !ReferenceEquals(iRef.Sampler, samplerAuto) || hadBuffer;

                if (descriptorChanged || iRef.Stage != stage)
                {
                    iRef = new TextureRef(stage, view, identityView, samplerAuto);
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                        _bufferTextureVersions[binding] = 0;
                    }
                }

                if (descriptorChanged)
                {
                    MarkTextureDirty(binding);
                    SignalDirty(DirtyFlags.Texture);
                }
            }'''

DSU_SETARRAYS_OLD = '''        public void SetTextureArray(CommandBufferScoped cbs, ShaderStage stage, int binding, ITextureArray array)
        {
            ref ArrayRef<TextureArray> arrayRef = ref GetArrayRef(ref _textureArrayRefs, binding, ArrayGrowthSize);

            if (arrayRef.Stage != stage || arrayRef.Array != array)
            {
                arrayRef.Array?.DecrementBindCount();

                if (array is TextureArray textureArray)
                {
                    textureArray.IncrementBindCount();
                    textureArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
                }

                arrayRef = new ArrayRef<TextureArray>(stage, array as TextureArray);

                SignalDirty(DirtyFlags.Texture);
            }
        }

        public void SetTextureArraySeparate(CommandBufferScoped cbs, ShaderStage stage, int setIndex, ITextureArray array)
        {
            ref ArrayRef<TextureArray> arrayRef = ref GetArrayRef(ref _textureArrayExtraRefs, setIndex - PipelineBase.DescriptorSetLayouts);

            if (arrayRef.Stage != stage || arrayRef.Array != array)
            {
                arrayRef.Array?.DecrementBindCount();

                if (array is TextureArray textureArray)
                {
                    textureArray.IncrementBindCount();
                    textureArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
                }

                arrayRef = new ArrayRef<TextureArray>(stage, array as TextureArray);

                // RewindBox (adapt_extra_array_dirty): only the extra sets are bound again; set 2 does not hold this array.
                SignalDirty(DirtyFlags.TextureArrayExtra);
            }
        }

        public void SetImageArray(CommandBufferScoped cbs, ShaderStage stage, int binding, IImageArray array)
        {
            ref ArrayRef<ImageArray> arrayRef = ref GetArrayRef(ref _imageArrayRefs, binding, ArrayGrowthSize);

            if (arrayRef.Stage != stage || arrayRef.Array != array)
            {
                arrayRef.Array?.DecrementBindCount();

                if (array is ImageArray imageArray)
                {
                    imageArray.IncrementBindCount();
                    imageArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
                }

                arrayRef = new ArrayRef<ImageArray>(stage, array as ImageArray);

                SignalDirty(DirtyFlags.Image);
            }
        }

        public void SetImageArraySeparate(CommandBufferScoped cbs, ShaderStage stage, int setIndex, IImageArray array)
        {
            ref ArrayRef<ImageArray> arrayRef = ref GetArrayRef(ref _imageArrayExtraRefs, setIndex - PipelineBase.DescriptorSetLayouts);

            if (arrayRef.Stage != stage || arrayRef.Array != array)
            {
                arrayRef.Array?.DecrementBindCount();

                if (array is ImageArray imageArray)
                {
                    imageArray.IncrementBindCount();
                    imageArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
                }

                arrayRef = new ArrayRef<ImageArray>(stage, array as ImageArray);

                SignalDirty(DirtyFlags.ImageArrayExtra);
            }
        }'''

DSU_SETARRAYS_NEW = '''        public void SetTextureArray(CommandBufferScoped cbs, ShaderStage stage, int binding, ITextureArray array)
        {
            ref ArrayRef<TextureArray> arrayRef = ref GetArrayRef(ref _textureArrayRefs, binding, ArrayGrowthSize);

            if (ReferenceEquals(arrayRef.Array, array))
            {
                if (arrayRef.Stage != stage)
                {
                    if (array is TextureArray sameTextureArray)
                    {
                        sameTextureArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
                    }

                    arrayRef = new ArrayRef<TextureArray>(stage, array as TextureArray);
                }

                return;
            }

            arrayRef.Array?.DecrementBindCount();

            if (array is TextureArray textureArray)
            {
                textureArray.IncrementBindCount();
                textureArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
            }

            arrayRef = new ArrayRef<TextureArray>(stage, array as TextureArray);

            MarkAllTextureDirty();
            SignalDirty(DirtyFlags.Texture);
        }

        public void SetTextureArraySeparate(CommandBufferScoped cbs, ShaderStage stage, int setIndex, ITextureArray array)
        {
            ref ArrayRef<TextureArray> arrayRef = ref GetArrayRef(ref _textureArrayExtraRefs, setIndex - PipelineBase.DescriptorSetLayouts);

            // RewindBox (adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision): stage-only changes on the
            // same TextureArray only need stage barrier flags, avoiding bind-count churn and extra-set rebind dirtying.
            if (ReferenceEquals(arrayRef.Array, array))
            {
                if (arrayRef.Stage != stage)
                {
                    if (array is TextureArray sameTextureArray)
                    {
                        sameTextureArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
                    }

                    arrayRef = new ArrayRef<TextureArray>(stage, array as TextureArray);
                }

                return;
            }

            arrayRef.Array?.DecrementBindCount();

            if (array is TextureArray textureArray)
            {
                textureArray.IncrementBindCount();
                textureArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
            }

            arrayRef = new ArrayRef<TextureArray>(stage, array as TextureArray);

            // RewindBox (adapt_extra_array_dirty): only the extra sets are bound again; set 2 does not hold this array.
            SignalDirty(DirtyFlags.TextureArrayExtra);
        }

        public void SetImageArray(CommandBufferScoped cbs, ShaderStage stage, int binding, IImageArray array)
        {
            ref ArrayRef<ImageArray> arrayRef = ref GetArrayRef(ref _imageArrayRefs, binding, ArrayGrowthSize);

            if (ReferenceEquals(arrayRef.Array, array))
            {
                if (arrayRef.Stage != stage)
                {
                    if (array is ImageArray sameImageArray)
                    {
                        sameImageArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
                    }

                    arrayRef = new ArrayRef<ImageArray>(stage, array as ImageArray);
                }

                return;
            }

            arrayRef.Array?.DecrementBindCount();

            if (array is ImageArray imageArray)
            {
                imageArray.IncrementBindCount();
                imageArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
            }

            arrayRef = new ArrayRef<ImageArray>(stage, array as ImageArray);

            MarkAllImageDirty();
            SignalDirty(DirtyFlags.Image);
        }

        public void SetImageArraySeparate(CommandBufferScoped cbs, ShaderStage stage, int setIndex, IImageArray array)
        {
            ref ArrayRef<ImageArray> arrayRef = ref GetArrayRef(ref _imageArrayExtraRefs, setIndex - PipelineBase.DescriptorSetLayouts);

            if (ReferenceEquals(arrayRef.Array, array))
            {
                if (arrayRef.Stage != stage)
                {
                    if (array is ImageArray sameImageArray)
                    {
                        sameImageArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
                    }

                    arrayRef = new ArrayRef<ImageArray>(stage, array as ImageArray);
                }

                return;
            }

            arrayRef.Array?.DecrementBindCount();

            if (array is ImageArray imageArray)
            {
                imageArray.IncrementBindCount();
                imageArray.QueueWriteToReadBarriers(cbs, stage.ConvertToPipelineStageFlags());
            }

            arrayRef = new ArrayRef<ImageArray>(stage, array as ImageArray);

            SignalDirty(DirtyFlags.ImageArrayExtra);
        }'''

DSU_SETUNIFORM_OLD = '''                if (!currentBufferRef.Equals(newRef) || currentInfo.Range != info.Range)
                {
                    _uniformSet.Clear(index);
                    _uniformSetPd[index] = 0;

                    currentInfo = info;
                    currentBufferRef = newRef;
                    SignalDirty(DirtyFlags.Uniform);
                }
            }

            if (buffers.IsEmpty)
            {
                SignalDirty(DirtyFlags.Uniform);
            }'''

DSU_SETUNIFORM_NEW = '''                if (!currentBufferRef.Equals(newRef) || currentInfo.Range != info.Range)
                {
                    _uniformSet.Clear(index);
                    _uniformSetPd[index] = 0;

                    currentInfo = info;
                    currentBufferRef = newRef;
                    MarkUniformDirty(index);
                    SignalDirty(DirtyFlags.Uniform);
                }
            }

            if (buffers.IsEmpty)
            {
                _dirtyUniformLo = ulong.MaxValue;
                _dirtyUniformHi = ulong.MaxValue;
                SignalDirty(DirtyFlags.Uniform);
            }'''

DSU_UPDATE_ALL_OLD = '''        public void UpdateAndBindDescriptorSets(CommandBufferScoped cbs, PipelineBindPoint pbp)
        {
            var program = _program;

            if (program != null && program.BufferViewDirtyFlags != DirtyFlags.None)
            {
                int bvVer = TextureBuffer.GlobalStorageVersion;
                if (bvVer != _lastBufferViewGlobalVersion)
                {
                    _lastBufferViewGlobalVersion = bvVer;
                    _dirty |= program.BufferViewDirtyFlags;
                }
            }

            if ((_dirty & DirtyFlags.All) == 0)
            {
                return;
            }

            if (_dirty.HasFlag(DirtyFlags.Uniform))
            {
                if (program.UsePushDescriptors)
                {
                    UpdateAndBindUniformBufferPd(cbs);
                }
                else
                {
                    try
                    {
                        UpdateAndBind(cbs, program, PipelineBase.UniformSetIndex, pbp);
                    }
                    catch
                    {
                        RenderDetail.TemplateFallbacks[0]++;
                        UpdateAndBind(cbs, PipelineBase.UniformSetIndex, pbp);
                    }
                }
            }

            if (_dirty.HasFlag(DirtyFlags.Storage))
            {
                try
                {
                    UpdateAndBind(cbs, program, PipelineBase.StorageSetIndex, pbp);
                }
                catch
                {
                    RenderDetail.TemplateFallbacks[1]++;
                    UpdateAndBind(cbs, PipelineBase.StorageSetIndex, pbp);
                }
            }

            if (_dirty.HasFlag(DirtyFlags.Texture))
                {
                    if (program.UpdateTexturesWithoutTemplate)
                    {
                        UpdateAndBindTexturesWithoutTemplate(cbs, program, pbp);
                    }
                    else
                    {
                        try
                        {
                            UpdateAndBind(cbs, program, PipelineBase.TextureSetIndex, pbp);
                        }
                        catch
                        {
                            RenderDetail.TemplateFallbacks[2]++;
                            UpdateAndBind(cbs, PipelineBase.TextureSetIndex, pbp);
                        }
                    }
                }

            if (_dirty.HasFlag(DirtyFlags.Image))
            {
                try
                {
                    UpdateAndBind(cbs, program, PipelineBase.ImageSetIndex, pbp);
                }
                catch 
                {
                    RenderDetail.TemplateFallbacks[3]++;
                    UpdateAndBind(cbs, PipelineBase.ImageSetIndex, pbp);
                }
            }

            if (program.BindingSegments.Length > PipelineBase.DescriptorSetLayouts)
            {
                // Setters for scalar bindings cannot replace an independently bound array. Buffer
                // views may change without a setter and are always visited inside BindExtraSets.
                BindExtraSets(cbs, program, pbp);
            }

            _dirty = DirtyFlags.None;
        }'''

DSU_UPDATE_ALL_NEW = '''        public void UpdateAndBindDescriptorSets(CommandBufferScoped cbs, PipelineBindPoint pbp)
        {
            var program = _program;
            int bvVer = 0;
            bool needBvTex = false;
            bool needBvImg = false;

            if (program != null && program.BufferViewDirtyFlags != DirtyFlags.None)
            {
                bvVer = TextureBuffer.GlobalStorageVersion;
                if ((program.BufferViewDirtyFlags & DirtyFlags.Texture) != 0 && bvVer != _lastBufferTextureGlobalVersion)
                {
                    needBvTex = true;
                    _dirty |= DirtyFlags.Texture;
                    MarkAllTextureDirty();
                }

                if ((program.BufferViewDirtyFlags & DirtyFlags.Image) != 0 && bvVer != _lastBufferImageGlobalVersion)
                {
                    needBvImg = true;
                    _dirty |= DirtyFlags.Image;
                    MarkAllImageDirty();
                }
            }

            if ((_dirty & DirtyFlags.All) == 0)
            {
                return;
            }

            nint cbHandle = cbs.CommandBuffer.Handle;
            bool sameSyncedProgram = ReferenceEquals(_syncedProgram, program) && _syncedCbHandle == cbHandle;
            if (!sameSyncedProgram)
            {
                _syncedProgram = program;
                _syncedCbHandle = cbHandle;
                _syncedSets = 0;
            }

            if (_dirty.HasFlag(DirtyFlags.Uniform))
            {
                if (program.UsePushDescriptors)
                {
                    UpdateAndBindUniformBufferPd(cbs);
                }
                else if (!(sameSyncedProgram &&
                           (_syncedSets & (1 << PipelineBase.UniformSetIndex)) != 0 &&
                           program.UniformMaskComplete &&
                           !program.OverlapsUniformDirty(_dirtyUniformLo, _dirtyUniformHi)))
                {
                    try
                    {
                        UpdateAndBind(cbs, program, PipelineBase.UniformSetIndex, pbp);
                    }
                    catch
                    {
                        RenderDetail.TemplateFallbacks[0]++;
                        UpdateAndBind(cbs, PipelineBase.UniformSetIndex, pbp);
                    }

                    _dirtyUniformLo &= ~program.UsedUniformLo;
                    _dirtyUniformHi &= ~program.UsedUniformHi;
                    _syncedSets |= 1 << PipelineBase.UniformSetIndex;
                }
            }

            if (_dirty.HasFlag(DirtyFlags.Storage))
            {
                if (!(sameSyncedProgram &&
                      (_syncedSets & (1 << PipelineBase.StorageSetIndex)) != 0 &&
                      program.StorageMaskComplete &&
                      !program.OverlapsStorageDirty(_dirtyStorageLo, _dirtyStorageHi)))
                {
                    try
                    {
                        UpdateAndBind(cbs, program, PipelineBase.StorageSetIndex, pbp);
                    }
                    catch
                    {
                        RenderDetail.TemplateFallbacks[1]++;
                        UpdateAndBind(cbs, PipelineBase.StorageSetIndex, pbp);
                    }

                    _dirtyStorageLo &= ~program.UsedStorageLo;
                    _dirtyStorageHi &= ~program.UsedStorageHi;
                    _syncedSets |= 1 << PipelineBase.StorageSetIndex;
                }
            }

            if (_dirty.HasFlag(DirtyFlags.Texture))
            {
                if (program.UpdateTexturesWithoutTemplate)
                {
                    UpdateAndBindTexturesWithoutTemplate(cbs, program, pbp);
                    _dirtyTexture0 &= ~program.UsedTexture0;
                    _dirtyTexture1 &= ~program.UsedTexture1;
                    _dirtyTexture2 &= ~program.UsedTexture2;
                    _dirtyTexture3 &= ~program.UsedTexture3;
                    _dirtyTexture4 &= ~program.UsedTexture4;
                    if ((program.BufferViewDirtyFlags & DirtyFlags.Texture) != 0)
                    {
                        _lastBufferTextureGlobalVersion = bvVer;
                    }
                }
                else if (!(sameSyncedProgram &&
                           (_syncedSets & (1 << PipelineBase.TextureSetIndex)) != 0 &&
                           program.TextureMaskComplete &&
                           !needBvTex &&
                           !program.OverlapsTextureDirty(_dirtyTexture0, _dirtyTexture1, _dirtyTexture2, _dirtyTexture3, _dirtyTexture4)))
                {
                    try
                    {
                        UpdateAndBind(cbs, program, PipelineBase.TextureSetIndex, pbp);
                    }
                    catch
                    {
                        RenderDetail.TemplateFallbacks[2]++;
                        UpdateAndBind(cbs, PipelineBase.TextureSetIndex, pbp);
                    }

                    _dirtyTexture0 &= ~program.UsedTexture0;
                    _dirtyTexture1 &= ~program.UsedTexture1;
                    _dirtyTexture2 &= ~program.UsedTexture2;
                    _dirtyTexture3 &= ~program.UsedTexture3;
                    _dirtyTexture4 &= ~program.UsedTexture4;
                    if ((program.BufferViewDirtyFlags & DirtyFlags.Texture) != 0)
                    {
                        _lastBufferTextureGlobalVersion = bvVer;
                    }

                    _syncedSets |= 1 << PipelineBase.TextureSetIndex;
                }
            }

            if (_dirty.HasFlag(DirtyFlags.Image))
            {
                if (!(sameSyncedProgram &&
                      (_syncedSets & (1 << PipelineBase.ImageSetIndex)) != 0 &&
                      program.ImageMaskComplete &&
                      !needBvImg &&
                      !program.OverlapsImageDirty(_dirtyImage0, _dirtyImage1, _dirtyImage2)))
                {
                    try
                    {
                        UpdateAndBind(cbs, program, PipelineBase.ImageSetIndex, pbp);
                    }
                    catch
                    {
                        RenderDetail.TemplateFallbacks[3]++;
                        UpdateAndBind(cbs, PipelineBase.ImageSetIndex, pbp);
                    }

                    _dirtyImage0 &= ~program.UsedImage0;
                    _dirtyImage1 &= ~program.UsedImage1;
                    _dirtyImage2 &= ~program.UsedImage2;
                    if ((program.BufferViewDirtyFlags & DirtyFlags.Image) != 0)
                    {
                        _lastBufferImageGlobalVersion = bvVer;
                    }

                    _syncedSets |= 1 << PipelineBase.ImageSetIndex;
                }
            }

            if (program.BindingSegments.Length > PipelineBase.DescriptorSetLayouts)
            {
                // Setters for scalar bindings cannot replace an independently bound array. Buffer
                // views may change without a setter and are always visited inside BindExtraSets.
                BindExtraSets(cbs, program, pbp);
            }

            _dirty = DirtyFlags.None;
        }'''

DSU_CB_FORCE_SWAP_OLD = '''        public void SignalCommandBufferChange()
        {
            _updateDescriptorCacheCbIndex = true;
            _dirty = DirtyFlags.All;

            _uniformSet.Clear();
            _storageSet.Clear();
            AdvancePdSequence();
            InvalidateBoundDescriptorSets();
            _lastBufferViewGlobalVersion = -1;
        }

        public void ForceTextureDirty()
        {
            SignalDirty(DirtyFlags.Texture | DirtyFlags.TextureArrayExtra);
        }

        public void ForceImageDirty()
        {
            SignalDirty(DirtyFlags.Image | DirtyFlags.ImageArrayExtra);
        }

        private static void SwapBuffer(BufferRef[] list, Auto<DisposableBuffer> from, Auto<DisposableBuffer> to)
        {
            for (int i = 0; i < list.Length; i++)
            {
                if (list[i].Buffer == from)
                {
                    list[i].Buffer = to;
                }
            }
        }

        public void SwapBuffer(Auto<DisposableBuffer> from, Auto<DisposableBuffer> to)
        {
            SwapBuffer(_uniformBufferRefs, from, to);
            SwapBuffer(_storageBufferRefs, from, to);
        }'''

DSU_CB_FORCE_SWAP_NEW = '''        public void SignalCommandBufferChange()
        {
            _updateDescriptorCacheCbIndex = true;
            _dirty = DirtyFlags.All;

            _uniformSet.Clear();
            _storageSet.Clear();
            AdvancePdSequence();
            InvalidateBoundDescriptorSets();
        }

        public void ForceTextureDirty()
        {
            MarkAllTextureDirty();
            SignalDirty(DirtyFlags.Texture | DirtyFlags.TextureArrayExtra);
        }

        public void ForceImageDirty()
        {
            MarkAllImageDirty();
            SignalDirty(DirtyFlags.Image | DirtyFlags.ImageArrayExtra);
        }

        private bool SwapBufferUniform(Auto<DisposableBuffer> from, Auto<DisposableBuffer> to)
        {
            bool swapped = false;
            for (int i = 0; i < _uniformBufferRefs.Length; i++)
            {
                if (_uniformBufferRefs[i].Buffer == from)
                {
                    _uniformBufferRefs[i].Buffer = to;
                    MarkUniformDirty(i);
                    swapped = true;
                }
            }

            return swapped;
        }

        private bool SwapBufferStorage(Auto<DisposableBuffer> from, Auto<DisposableBuffer> to)
        {
            bool swapped = false;
            for (int i = 0; i < _storageBufferRefs.Length; i++)
            {
                if (_storageBufferRefs[i].Buffer == from)
                {
                    _storageBufferRefs[i].Buffer = to;
                    MarkStorageDirty(i);
                    swapped = true;
                }
            }

            return swapped;
        }

        public void SwapBuffer(Auto<DisposableBuffer> from, Auto<DisposableBuffer> to)
        {
            SwapBufferUniform(from, to);
            SwapBufferStorage(from, to);
        }'''

# ---------------------------------------------------------------------------
# 3. DescriptorSetManager.cs
#    - Adaptive rollover pool multiplier (4x = 32 sets for <= 32 descriptors,
#      2x = 16 sets for 33..128 descriptors) to curb Metal descriptor pool buffer RAM
# ---------------------------------------------------------------------------
DSM_ROLLOVER_OLD = '''            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): hot non-UAB layouts that already
            // overflowed their initial 8-set pool roll over to 32 sets (<= 16 KiB Metal argument buffer page), slashing
            // vkCreateDescriptorPool/MTLBuffer churn ~4x without inflating one-shot layouts.
            if (replacing && !updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 128 &&
                !rolloverPoolSizes.IsEmpty && rolloverPoolSizes.Length <= 8)
            {
                Span<DescriptorPoolSize> scaled = stackalloc DescriptorPoolSize[rolloverPoolSizes.Length];
                rolloverPoolSizes.CopyTo(scaled);
                for (int i = 0; i < scaled.Length; i++)
                {
                    scaled[i].DescriptorCount *= RolloverMultiplier;
                }

                try
                {
                    var pool = new DescriptorPoolHolder(api, _device, scaled, updateAfterBind, RolloverMaxSets);
                    Interlocked.Increment(ref _expandedPools);
                    return pool;
                }
                catch (VulkanException e) when (e.ResultCode is Result.ErrorOutOfHostMemory or Result.ErrorOutOfDeviceMemory)
                {
                    // Fall through to the standard 8-set pool under memory pressure.
                }
            }'''

DSM_ROLLOVER_NEW = '''            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown,
            // adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision): hot non-UAB layouts that already
            // overflowed their initial 8-set pool roll over to 32 sets for <= 32 descriptors (<= 16 KiB Metal argbuf)
            // and 16 sets for 33..128 descriptors, capping large Set 2 Metal descriptor pool buffer RAM by 50%.
            if (replacing && !updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 128 &&
                !rolloverPoolSizes.IsEmpty && rolloverPoolSizes.Length <= 8)
            {
                uint multiplier = descriptorsCount <= 32 ? RolloverMultiplier : 2u;
                uint maxSets = MaxSets * multiplier;
                Span<DescriptorPoolSize> scaled = stackalloc DescriptorPoolSize[rolloverPoolSizes.Length];
                rolloverPoolSizes.CopyTo(scaled);
                for (int i = 0; i < scaled.Length; i++)
                {
                    scaled[i].DescriptorCount *= multiplier;
                }

                try
                {
                    var pool = new DescriptorPoolHolder(api, _device, scaled, updateAfterBind, maxSets);
                    Interlocked.Increment(ref _expandedPools);
                    return pool;
                }
                catch (VulkanException e) when (e.ResultCode is Result.ErrorOutOfHostMemory or Result.ErrorOutOfDeviceMemory)
                {
                    // Fall through to the standard 8-set pool under memory pressure.
                }
            }'''

# ---------------------------------------------------------------------------
# 4. PipelineLayoutCache.cs + PipelineLayoutCacheEntry.cs
#    - Align idle-only layout & persistent cache retirement to 25 s when deviceShort (<= 10% RAM)
#      without touching active working-set trimming (zero active pool churn regression)
# ---------------------------------------------------------------------------
PLC_IDLE_OLD = '''            bool severePressure = (device >= 0 && device <= AdaptiveCompileWorker.LowRamSpeculativePercent) ||
                (availableBytes > 0 && availableBytes < AdaptiveCompileWorker.LowRamSpeculativeAvailableBytes);
            int idleEpochs = severePressure ? 15 : 40;'''

PLC_IDLE_NEW = '''            bool severePressure = (device >= 0 && device <= AdaptiveCompileWorker.LowRamSpeculativePercent) ||
                (availableBytes > 0 && availableBytes < AdaptiveCompileWorker.LowRamSpeculativeAvailableBytes);
            // RewindBox (adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision): keep active-layout trim
            // strictly on severePressure while retiring departed-zone idle layouts after 25 s when device RAM <= 10%.
            int idleEpochs = severePressure ? 12 : (deviceShort ? 25 : 40);'''

PLCE_PERSIST_IDLE_OLD = '''                            int persistentIdleEpochs = persistent.SetIndex is PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex
                                ? idleEpochs * 2
                                : idleEpochs;'''

PLCE_PERSIST_IDLE_NEW = '''                            int persistentIdleEpochs = persistent.SetIndex is PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex
                                ? (idleEpochs <= 25 ? idleEpochs : idleEpochs * 2)
                                : idleEpochs;'''

# ---------------------------------------------------------------------------
# 5. PipelineBase.cs
#    - Guard SignalStateChange() on actual pipeline state mutation (graphics-only SignalGraphicsStateChange)
#      across SetBlendState, SetDepthBias, SetDepthClamp, SetLineParameters, SetLogicOpState,
#      SetMultisampleState, SetPatchParameters, SetPrimitiveRestart, SetPrimitiveTopology,
#      SetProgram (same-program ready), SetRasterizerDiscard, SetScissors, SetViewports.
# ---------------------------------------------------------------------------
PB_BLEND_DEPTH_OLD = '''        public void SetBlendState(int index, BlendDescriptor blend)
        {
            ref PipelineColorBlendAttachmentState vkBlend = ref _newState.Internal.ColorBlendAttachmentState[index];

            if (blend.Enable)
            {
                vkBlend.BlendEnable = blend.Enable;
                vkBlend.SrcColorBlendFactor = blend.ColorSrcFactor.Convert();
                vkBlend.DstColorBlendFactor = blend.ColorDstFactor.Convert();
                vkBlend.ColorBlendOp = blend.ColorOp.Convert();
                vkBlend.SrcAlphaBlendFactor = blend.AlphaSrcFactor.Convert();
                vkBlend.DstAlphaBlendFactor = blend.AlphaDstFactor.Convert();
                vkBlend.AlphaBlendOp = blend.AlphaOp.Convert();
            }
            else
            {
                vkBlend = new PipelineColorBlendAttachmentState(
                    colorWriteMask: vkBlend.ColorWriteMask);
            }

            if (vkBlend.ColorWriteMask == 0)
            {
                _storedBlend[index] = vkBlend;

                vkBlend = new PipelineColorBlendAttachmentState();
            }

            DynamicState.SetBlendConstants(
                blend.BlendConstant.Red,
                blend.BlendConstant.Green,
                blend.BlendConstant.Blue,
                blend.BlendConstant.Alpha);

            // Reset advanced blend state back defaults to the cache to help the pipeline cache.
            _newState.AdvancedBlendSrcPreMultiplied = true;
            _newState.AdvancedBlendDstPreMultiplied = true;
            _newState.AdvancedBlendOverlap = BlendOverlapEXT.UncorrelatedExt;

            SignalStateChange();
        }

        public void SetDepthBias(PolygonModeMask enables, float factor, float units, float clamp)
        {
            DynamicState.SetDepthBias(factor, units, clamp);

            _newState.DepthBiasEnable = enables != 0;
            SignalStateChange();
        }

        public void SetDepthClamp(bool clamp)
        {
            _newState.DepthClampEnable = clamp;
            SignalStateChange();
        }'''

PB_BLEND_DEPTH_NEW = '''        public void SetBlendState(int index, BlendDescriptor blend)
        {
            ref PipelineColorBlendAttachmentState vkBlend = ref _newState.Internal.ColorBlendAttachmentState[index];
            PipelineColorBlendAttachmentState oldBlend = vkBlend;

            if (blend.Enable)
            {
                vkBlend.BlendEnable = blend.Enable;
                vkBlend.SrcColorBlendFactor = blend.ColorSrcFactor.Convert();
                vkBlend.DstColorBlendFactor = blend.ColorDstFactor.Convert();
                vkBlend.ColorBlendOp = blend.ColorOp.Convert();
                vkBlend.SrcAlphaBlendFactor = blend.AlphaSrcFactor.Convert();
                vkBlend.DstAlphaBlendFactor = blend.AlphaDstFactor.Convert();
                vkBlend.AlphaBlendOp = blend.AlphaOp.Convert();
            }
            else
            {
                vkBlend = new PipelineColorBlendAttachmentState(
                    colorWriteMask: vkBlend.ColorWriteMask);
            }

            if (vkBlend.ColorWriteMask == 0)
            {
                _storedBlend[index] = vkBlend;

                vkBlend = new PipelineColorBlendAttachmentState();
            }

            DynamicState.SetBlendConstants(
                blend.BlendConstant.Red,
                blend.BlendConstant.Green,
                blend.BlendConstant.Blue,
                blend.BlendConstant.Alpha);

            bool changed =
                (bool)oldBlend.BlendEnable != (bool)vkBlend.BlendEnable ||
                oldBlend.SrcColorBlendFactor != vkBlend.SrcColorBlendFactor ||
                oldBlend.DstColorBlendFactor != vkBlend.DstColorBlendFactor ||
                oldBlend.ColorBlendOp != vkBlend.ColorBlendOp ||
                oldBlend.SrcAlphaBlendFactor != vkBlend.SrcAlphaBlendFactor ||
                oldBlend.DstAlphaBlendFactor != vkBlend.DstAlphaBlendFactor ||
                oldBlend.AlphaBlendOp != vkBlend.AlphaBlendOp ||
                oldBlend.ColorWriteMask != vkBlend.ColorWriteMask ||
                !_newState.AdvancedBlendSrcPreMultiplied ||
                !_newState.AdvancedBlendDstPreMultiplied ||
                _newState.AdvancedBlendOverlap != BlendOverlapEXT.UncorrelatedExt;

            // Reset advanced blend state back defaults to the cache to help the pipeline cache.
            _newState.AdvancedBlendSrcPreMultiplied = true;
            _newState.AdvancedBlendDstPreMultiplied = true;
            _newState.AdvancedBlendOverlap = BlendOverlapEXT.UncorrelatedExt;

            if (changed)
            {
                SignalGraphicsStateChange();
            }
        }

        public void SetDepthBias(PolygonModeMask enables, float factor, float units, float clamp)
        {
            DynamicState.SetDepthBias(factor, units, clamp);

            bool enable = enables != 0;
            if (_newState.DepthBiasEnable != enable)
            {
                _newState.DepthBiasEnable = enable;
                SignalGraphicsStateChange();
            }
        }

        public void SetDepthClamp(bool clamp)
        {
            if (_newState.DepthClampEnable != clamp)
            {
                _newState.DepthClampEnable = clamp;
                SignalGraphicsStateChange();
            }
        }'''

PB_LINE_TO_RASTER_OLD = '''        public void SetLineParameters(float width, bool smooth)
        {
            _newState.LineWidth = width;
            SignalStateChange();
        }

        public void SetLogicOpState(bool enable, LogicalOp op)
        {
            _newState.LogicOpEnable = enable;
            _newState.LogicOp = op.Convert();
            SignalStateChange();
        }

        public void SetMultisampleState(MultisampleDescriptor multisample)
        {
            _newState.AlphaToCoverageEnable = multisample.AlphaToCoverageEnable;
            _newState.AlphaToOneEnable = multisample.AlphaToOneEnable;
            SignalStateChange();
        }

        public void SetPatchParameters(int vertices, ReadOnlySpan<float> defaultOuterLevel, ReadOnlySpan<float> defaultInnerLevel)
        {
            _newState.PatchControlPoints = (uint)vertices;
            SignalStateChange();

            // TODO: Default levels (likely needs emulation on shaders?)
        }

        public void SetPointParameters(float size, bool isProgramPointSize, bool enablePointSprite, Origin origin)
        {
            // TODO.
        }

        public void SetPolygonMode(PolygonMode frontMode, PolygonMode backMode)
        {
            // TODO.
        }

        public void SetPrimitiveRestart(bool enable, int index)
        {
            // RewindBox (adapt_warmup_key_parity): keyed as the pipeline is created, as for warm-ups.
            _primitiveRestartRequested = enable;
            _newState.PrimitiveRestartEnable = PipelineConverter.PipelinePrimitiveRestart(Gd, enable, _newState.Topology);
            // TODO: What to do about the index?
            SignalStateChange();
        }

        public void SetPrimitiveTopology(PrimitiveTopology topology)
        {
            _topology = topology;

            Silk.NET.Vulkan.PrimitiveTopology vkTopology = Gd.TopologyRemap(topology).Convert();

            _newState.Topology = vkTopology;
            // RewindBox (adapt_warmup_key_parity): whether restart is created depends on the topology.
            _newState.PrimitiveRestartEnable = PipelineConverter.PipelinePrimitiveRestart(Gd, _primitiveRestartRequested, vkTopology);

            SignalStateChange();
        }

        public void SetProgram(IProgram program)
        {
            ShaderCollection internalProgram = (ShaderCollection)program;

            _program = internalProgram;

            _descriptorSetUpdater.SetProgram(Cbs, internalProgram, _currentPipelineHandle != 0);
            _bindingBarriersDirty = true;

            _newState.PipelineLayout = internalProgram.PipelineLayout;
            _newState.HasTessellationControlShader = internalProgram.HasTessellationControlShader;

            if (internalProgram.CompilesInBackground)
            {
                _programStagesReady = false;
                _newState.StagesCount = 0;

                UpdateProgramStagesIfReady(blocking: false);
            }
            else
            {
                PipelineShaderStageCreateInfo[] stages = internalProgram.GetInfos();

                _programStagesReady = true;
                _newState.StagesCount = (uint)stages.Length;
                stages.CopyTo(_newState.Stages.AsSpan()[..stages.Length]);
            }

            SignalStateChange();
        }

        public void Specialize<T>(in T data) where T : unmanaged
        {
            ReadOnlySpan<byte> dataSpan = MemoryMarshal.AsBytes(MemoryMarshal.CreateReadOnlySpan(ref Unsafe.AsRef(in data), 1));

            if (!dataSpan.SequenceEqual(_newState.SpecializationData.Span))
            {
                _newState.SpecializationData = new SpecData(dataSpan);

                SignalStateChange();
            }
        }

        protected virtual void SignalAttachmentChange()
        {
        }

        public void SetRasterizerDiscard(bool discard)
        {
            _newState.RasterizerDiscardEnable = discard;
            SignalStateChange();'''

PB_LINE_TO_RASTER_NEW = '''        public void SetLineParameters(float width, bool smooth)
        {
            if (_newState.LineWidth != width)
            {
                _newState.LineWidth = width;
                SignalGraphicsStateChange();
            }
        }

        public void SetLogicOpState(bool enable, LogicalOp op)
        {
            Silk.NET.Vulkan.LogicOp vkOp = op.Convert();
            if (_newState.LogicOpEnable != enable || _newState.LogicOp != vkOp)
            {
                _newState.LogicOpEnable = enable;
                _newState.LogicOp = vkOp;
                SignalGraphicsStateChange();
            }
        }

        public void SetMultisampleState(MultisampleDescriptor multisample)
        {
            if (_newState.AlphaToCoverageEnable != multisample.AlphaToCoverageEnable ||
                _newState.AlphaToOneEnable != multisample.AlphaToOneEnable)
            {
                _newState.AlphaToCoverageEnable = multisample.AlphaToCoverageEnable;
                _newState.AlphaToOneEnable = multisample.AlphaToOneEnable;
                SignalGraphicsStateChange();
            }
        }

        public void SetPatchParameters(int vertices, ReadOnlySpan<float> defaultOuterLevel, ReadOnlySpan<float> defaultInnerLevel)
        {
            uint controlPoints = (uint)vertices;
            if (_newState.PatchControlPoints != controlPoints)
            {
                _newState.PatchControlPoints = controlPoints;
                SignalGraphicsStateChange();
            }

            // TODO: Default levels (likely needs emulation on shaders?)
        }

        public void SetPointParameters(float size, bool isProgramPointSize, bool enablePointSprite, Origin origin)
        {
            // TODO.
        }

        public void SetPolygonMode(PolygonMode frontMode, PolygonMode backMode)
        {
            // TODO.
        }

        public void SetPrimitiveRestart(bool enable, int index)
        {
            // RewindBox (adapt_warmup_key_parity): keyed as the pipeline is created, as for warm-ups.
            _primitiveRestartRequested = enable;
            bool restart = PipelineConverter.PipelinePrimitiveRestart(Gd, enable, _newState.Topology);
            // TODO: What to do about the index?
            if (_newState.PrimitiveRestartEnable != restart)
            {
                _newState.PrimitiveRestartEnable = restart;
                SignalGraphicsStateChange();
            }
        }

        public void SetPrimitiveTopology(PrimitiveTopology topology)
        {
            _topology = topology;

            Silk.NET.Vulkan.PrimitiveTopology vkTopology = Gd.TopologyRemap(topology).Convert();
            // RewindBox (adapt_warmup_key_parity): whether restart is created depends on the topology.
            bool restart = PipelineConverter.PipelinePrimitiveRestart(Gd, _primitiveRestartRequested, vkTopology);

            if (_newState.Topology != vkTopology || _newState.PrimitiveRestartEnable != restart)
            {
                _newState.Topology = vkTopology;
                _newState.PrimitiveRestartEnable = restart;
                SignalGraphicsStateChange();
            }
        }

        public void SetProgram(IProgram program)
        {
            ShaderCollection internalProgram = (ShaderCollection)program;

            // RewindBox (adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision): skip redundant
            // stages copy and SignalStateChange when the exact same ready program is bound again.
            if (ReferenceEquals(internalProgram, _program) && _programStagesReady)
            {
                _descriptorSetUpdater.SetProgram(Cbs, internalProgram, _currentPipelineHandle != 0);
                _bindingBarriersDirty = true;
                return;
            }

            _program = internalProgram;

            _descriptorSetUpdater.SetProgram(Cbs, internalProgram, _currentPipelineHandle != 0);
            _bindingBarriersDirty = true;

            _newState.PipelineLayout = internalProgram.PipelineLayout;
            _newState.HasTessellationControlShader = internalProgram.HasTessellationControlShader;

            if (internalProgram.CompilesInBackground)
            {
                _programStagesReady = false;
                _newState.StagesCount = 0;

                UpdateProgramStagesIfReady(blocking: false);
            }
            else
            {
                PipelineShaderStageCreateInfo[] stages = internalProgram.GetInfos();

                _programStagesReady = true;
                _newState.StagesCount = (uint)stages.Length;
                stages.CopyTo(_newState.Stages.AsSpan()[..stages.Length]);
            }

            SignalStateChange();
        }

        public void Specialize<T>(in T data) where T : unmanaged
        {
            ReadOnlySpan<byte> dataSpan = MemoryMarshal.AsBytes(MemoryMarshal.CreateReadOnlySpan(ref Unsafe.AsRef(in data), 1));

            if (!dataSpan.SequenceEqual(_newState.SpecializationData.Span))
            {
                _newState.SpecializationData = new SpecData(dataSpan);

                SignalStateChange();
            }
        }

        protected virtual void SignalAttachmentChange()
        {
        }

        public void SetRasterizerDiscard(bool discard)
        {
            if (_newState.RasterizerDiscardEnable != discard)
            {
                _newState.RasterizerDiscardEnable = discard;
                SignalGraphicsStateChange();
            }'''

PB_SCISSORS_OLD = '''            DynamicState.ScissorsCount = count;

            _newState.ScissorsCount = (uint)count;
            SignalStateChange();'''

PB_SCISSORS_NEW = '''            DynamicState.ScissorsCount = count;

            uint scissorCount = (uint)count;
            if (_newState.ScissorsCount != scissorCount)
            {
                _newState.ScissorsCount = scissorCount;
                SignalGraphicsStateChange();
            }'''

PB_VIEWPORTS_OLD = '''            _newState.ViewportsCount = (uint)count;
            SignalStateChange();'''

PB_VIEWPORTS_NEW = '''            uint viewportCount = (uint)count;
            if (_newState.ViewportsCount != viewportCount)
            {
                _newState.ViewportsCount = viewportCount;
                SignalGraphicsStateChange();
            }'''

PB_SIGNAL_OLD = '''        protected void SignalStateChange()
        {
            _graphicsStateDirty = true;
            _computeStateDirty = true;
        }'''

PB_SIGNAL_NEW = '''        protected void SignalStateChange()
        {
            _graphicsStateDirty = true;
            _computeStateDirty = true;
        }

        private void SignalGraphicsStateChange()
        {
            _graphicsStateDirty = true;
        }'''

PATCHES = {
    SHADER_COLL: [
        (SC_FIELDS_OLD, SC_FIELDS_NEW, 'ShaderCollection used-binding mask fields'),
        (SC_PERSIST_CLASS_OLD, SC_PERSIST_CLASS_NEW, 'ShaderCollection dynamic PersistentSetCache'),
        (SC_CTOR_OLD, SC_CTOR_NEW, 'ShaderCollection ctor used-binding masks'),
        (SC_GROW_OLD, SC_GROW_NEW, 'ShaderCollection PersistentSetCache TryGrow on group saturation'),
        (SC_CAP_OLD, SC_CAP_NEW, 'ShaderCollection PersistentSetSlotCapacity & mask helpers'),
    ],
    DSU: [
        (DSU_FIELDS_OLD, DSU_FIELDS_NEW, 'DescriptorSetUpdater split bufferview versions & dirty masks'),
        (DSU_INVAL_OLD, DSU_INVAL_NEW, 'DescriptorSetUpdater dirty-bit helpers & InvalidateBoundDescriptorSets'),
        (DSU_REBIND_OLD, DSU_REBIND_NEW, 'DescriptorSetUpdater Rebind per-binding dirty marks'),
        (DSU_COPYFROM_OLD, DSU_COPYFROM_NEW, 'DescriptorSetUpdater CopyFrom split bufferview versions'),
        (DSU_SETPROGRAM_OLD, DSU_SETPROGRAM_NEW, 'DescriptorSetUpdater SetProgram synced-set preservation'),
        (DSU_SETIMAGE_OLD, DSU_SETIMAGE_NEW, 'DescriptorSetUpdater SetImage stage-only & dirty mark'),
        (DSU_SETSTORAGE_OLD, DSU_SETSTORAGE_NEW, 'DescriptorSetUpdater SetStorageBuffers dirty marks'),
        (DSU_SETTEXTURE_OLD, DSU_SETTEXTURE_NEW, 'DescriptorSetUpdater SetTextureAndSampler stage-only & dirty marks'),
        (DSU_SETARRAYS_OLD, DSU_SETARRAYS_NEW, 'DescriptorSetUpdater same-array stage-only fast path'),
        (DSU_SETUNIFORM_OLD, DSU_SETUNIFORM_NEW, 'DescriptorSetUpdater SetUniformBuffers dirty marks'),
        (DSU_UPDATE_ALL_OLD, DSU_UPDATE_ALL_NEW, 'DescriptorSetUpdater split BufferView check & UsedMask elision'),
        (DSU_CB_FORCE_SWAP_OLD, DSU_CB_FORCE_SWAP_NEW, 'DescriptorSetUpdater SignalCommandBufferChange, ForceDirty & SwapBuffer'),
    ],
    DSM: [
        (DSM_ROLLOVER_OLD, DSM_ROLLOVER_NEW, 'DescriptorSetManager adaptive rollover multiplier'),
    ],
    PLC: [
        (PLC_IDLE_OLD, PLC_IDLE_NEW, 'PipelineLayoutCache deviceShort idleEpochs'),
    ],
    PLCE: [
        (PLCE_PERSIST_IDLE_OLD, PLCE_PERSIST_IDLE_NEW, 'PipelineLayoutCacheEntry persistentIdleEpochs alignment'),
    ],
    PIPELINE_BASE: [
        (PB_BLEND_DEPTH_OLD, PB_BLEND_DEPTH_NEW, 'PipelineBase SetBlendState/SetDepthBias/SetDepthClamp elision'),
        (PB_LINE_TO_RASTER_OLD, PB_LINE_TO_RASTER_NEW, 'PipelineBase state setters & same-program elision'),
        (PB_SCISSORS_OLD, PB_SCISSORS_NEW, 'PipelineBase SetScissors elision'),
        (PB_VIEWPORTS_OLD, PB_VIEWPORTS_NEW, 'PipelineBase SetViewports elision'),
        (PB_SIGNAL_OLD, PB_SIGNAL_NEW, 'PipelineBase SignalGraphicsStateChange helper'),
    ],
}


def apply(source):
    source = Path(source)
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(
                f'adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision: baseline drift in {rel}: '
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
                f'adapt_bufferview_split_dynamic_persist_used_mask_and_state_elision: reverse drift in {rel}: '
                f'expected {expected}, got {actual}'
            )
    return [source / rel for rel in BASELINE]
