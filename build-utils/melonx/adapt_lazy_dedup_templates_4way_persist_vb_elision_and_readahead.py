#!/usr/bin/env python3
"""Lot 43 (Segment 16 IPA 909 deep optimization):
1. Axis C20/B16 — Lazy & deduplicated DescriptorSetTemplate ownership in PipelineLayoutCacheEntry
   plus PipelineLayoutCache.GetOrCreate TryGetValue fast path and empty-set Array.Empty in
   ShaderCollection.BuildClearSegments/BuildBindingSegments (eliminates ~35,000 eager native
   VkDescriptorUpdateTemplate objects at SSBU boot and ~6,000 at Hogwarts boot, shrinking CreateProgram
   wall time and native MoltenVK RAM while disposing templates strictly before DestroyPipelineLayout).
2. Axis C21 — DiskCacheHostStorage ReadAheadThreadCount=3 on 6+ cores (iPhone A18 Pro) and Window=16
   to overlap Zstd decompression across 3 read-ahead threads + GPU.MainThread during cold boot.
3. Axis D20/C22 — 4-way set-associative PersistentSetCache with expanded SOH capacities for Set 1
   (32/16/8/4/1 <= 16 KiB) and Set 2/3 (64/32/16/8/1 <= 64 KiB, strictly < 85 KiB LOH), 1024-write
   streaming Uniform bypass, lazy ComputeBucketMask (computed only on persistent cache miss commit),
   direct zero-copy streaming Uniform Set 0 UpdateDescriptorSetWithTemplate fast path, and early
   SetProgram same-program fast path before layout comparison.
4. Axis D21 — Per-CB-submission redundant vertex buffer bind elision in VertexBufferUpdater (keyed by
   CommandBuffer handle, index, and submission count), eliding duplicate CmdBindVertexBuffers2 calls
   across inline HelperShader restores and repeated vertex buffer sets.
5. Axis D22 — Hoisted bounds/null checks, dead try/catch removal, and page-hoisted fast loops in
   TextureArray.SetRange(int, ReadOnlySpan<ISampler>) eliminating ~205 us/call sampler pool churn.
"""
import hashlib
from pathlib import Path

PLC = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCache.cs'
PLCE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DESCRIPTOR_UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
TEXTURE_ARRAY = 'src/Ryujinx.Graphics.Vulkan/TextureArray.cs'
IMAGE_ARRAY = 'src/Ryujinx.Graphics.Vulkan/ImageArray.cs'
VB_UPDATER = 'src/Ryujinx.Graphics.Vulkan/VertexBufferUpdater.cs'
DISK_CACHE_HOST = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/DiskCacheHostStorage.cs'

BASELINE = {
    PLC: '7f9f870053c3479312002791a85152c4b45d7cb68a656cbab6d98edd9bfb7440',
    PLCE: '51feb97ac5a32b7a4df675e66af43fa85a5b58a0fafa3ee318a423b0ccd285bc',
    SHADER_COLLECTION: 'd3716840ca05fb2e8f4bd4e7a459fb35a73a991e3e1a8943d5b96257740332dd',
    DESCRIPTOR_UPDATER: '469dacb2bf467fef22c2a1dda1b925cd03262c8d27a28de1139e69ee9a8130ca',
    TEXTURE_ARRAY: '14d065787b104527a879b83921e3a903943206660ea5e0876b4c4b77022f538c',
    IMAGE_ARRAY: 'd0f5e4066da0ed0651683e0db397403aa08628495b32a5208c8a3a69b2498413',
    VB_UPDATER: '28df125624fecb08e461d700920992ba7533eb1d150d15dc678b851fb5c5f687',
    DISK_CACHE_HOST: '40f56ba078774e656a22d52d49a0e9ad83c5ec4b2c25e9a36cb7bc8b41ad6387',
}


def once(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding='utf-8-sig')
    assert text.count(old) == 1, (str(path), old[:100], text.count(old))
    path.write_text(text.replace(old, new, 1), encoding='utf-8', newline='\n')


# ---------------------------------------------------------------------------
# 1. PipelineLayoutCache.cs: TryGetValue fast path before GetOrAdd closure
# ---------------------------------------------------------------------------
PLC_GET_OLD = '''            PlceKey key = new(setDescriptors, usePushDescriptors);

            return _plces.GetOrAdd(key, newKey => new PipelineLayoutCacheEntry(gd, device, setDescriptors, usePushDescriptors));'''

PLC_GET_NEW = '''            PlceKey key = new(setDescriptors, usePushDescriptors);

            // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): avoid allocating the
            // GetOrAdd factory closure on the 99%+ layout cache hits during shader cache boot and gameplay.
            if (_plces.TryGetValue(key, out PipelineLayoutCacheEntry existing))
            {
                return existing;
            }

            return _plces.GetOrAdd(key, newKey => new PipelineLayoutCacheEntry(gd, device, setDescriptors, usePushDescriptors));'''

# ---------------------------------------------------------------------------
# 2. PipelineLayoutCacheEntry.cs: shared lazy DescriptorSetTemplate table + 1024 bypass
# ---------------------------------------------------------------------------
PLCE_FIELDS_OLD = '''        private readonly Dictionary<long, DescriptorSetTemplate> _pdTemplates;
        private readonly ResourceDescriptorCollection _pdDescriptors;
        private long _lastPdUsage;
        private DescriptorSetTemplate _lastPdTemplate;'''

PLCE_FIELDS_NEW = '''        private readonly Dictionary<long, DescriptorSetTemplate> _pdTemplates;
        private readonly ResourceDescriptorCollection _pdDescriptors;
        private long _lastPdUsage;
        private DescriptorSetTemplate _lastPdTemplate;

        // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): lazy, deduplicated
        // DescriptorSetTemplate cache owned by the PipelineLayoutCacheEntry and destroyed before PipelineLayout.
        private readonly struct DsTemplateKey : IEquatable<DsTemplateKey>
        {
            public readonly PipelineBindPoint BindPoint;
            public readonly int SetIndex;
            public readonly ResourceBindingSegment[] Segments;

            public DsTemplateKey(PipelineBindPoint bindPoint, int setIndex, ResourceBindingSegment[] segments)
            {
                BindPoint = bindPoint;
                SetIndex = setIndex;
                Segments = segments;
            }

            public override int GetHashCode()
            {
                HashCode hasher = new();
                hasher.Add((int)BindPoint);
                hasher.Add(SetIndex);
                hasher.Add(Segments.Length);

                for (int i = 0; i < Segments.Length; i++)
                {
                    ref readonly ResourceBindingSegment seg = ref Segments[i];
                    hasher.Add(seg.Binding);
                    hasher.Add(seg.Count);
                    hasher.Add((int)seg.Type);
                }

                return hasher.ToHashCode();
            }

            public override bool Equals(object obj)
            {
                return obj is DsTemplateKey other && Equals(other);
            }

            public bool Equals(DsTemplateKey other)
            {
                if (BindPoint != other.BindPoint || SetIndex != other.SetIndex || Segments.Length != other.Segments.Length)
                {
                    return false;
                }

                for (int i = 0; i < Segments.Length; i++)
                {
                    ref readonly ResourceBindingSegment a = ref Segments[i];
                    ref readonly ResourceBindingSegment b = ref other.Segments[i];
                    if (a.Binding != b.Binding || a.Count != b.Count || a.Type != b.Type)
                    {
                        return false;
                    }
                }

                return true;
            }
        }

        private readonly object _dsTemplatesLock = new();
        private Dictionary<DsTemplateKey, DescriptorSetTemplate> _dsTemplates;'''

PLCE_BYPASS_OLD = '''                                    if (staleUniform && !idle && persistent.ConsecutiveMisses >= 14)
                                    {
                                        persistent.ConsecutiveMisses = 14;
                                        persistent.BypassRemaining = 256;
                                    }'''

PLCE_BYPASS_NEW = '''                                    if (staleUniform && !idle && persistent.ConsecutiveMisses >= 14)
                                    {
                                        persistent.ConsecutiveMisses = 14;
                                        persistent.BypassRemaining = 1024;
                                    }'''

PLCE_TEMPLATE_DISPOSE_OLD = '''        public DescriptorSetTemplate GetPushDescriptorTemplate(PipelineBindPoint pbp, long updateMask)
        {
            if (_lastPdUsage == updateMask && _lastPdTemplate != null)
            {
                // Most likely result is that it asks to update the same buffers.
                return _lastPdTemplate;
            }

            if (!_pdTemplates.TryGetValue(updateMask, out DescriptorSetTemplate template))
            {
                template = new DescriptorSetTemplate(_gd, _device, _pdDescriptors, updateMask, this, pbp, 0);

                _pdTemplates.Add(updateMask, template);
            }

            _lastPdUsage = updateMask;
            _lastPdTemplate = template;

            return template;
        }

        protected virtual unsafe void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_pdTemplates != null)
                {
                    foreach (DescriptorSetTemplate template in _pdTemplates.Values)
                    {
                        template.Dispose();
                    }
                }'''

PLCE_TEMPLATE_DISPOSE_NEW = '''        public DescriptorSetTemplate GetPushDescriptorTemplate(PipelineBindPoint pbp, long updateMask)
        {
            if (_lastPdUsage == updateMask && _lastPdTemplate != null)
            {
                // Most likely result is that it asks to update the same buffers.
                return _lastPdTemplate;
            }

            if (!_pdTemplates.TryGetValue(updateMask, out DescriptorSetTemplate template))
            {
                template = new DescriptorSetTemplate(_gd, _device, _pdDescriptors, updateMask, this, pbp, 0);

                _pdTemplates.Add(updateMask, template);
            }

            _lastPdUsage = updateMask;
            _lastPdTemplate = template;

            return template;
        }

        internal DescriptorSetTemplate GetOrCreateDescriptorSetTemplate(
            PipelineBindPoint pbp,
            int setIndex,
            ResourceBindingSegment[] segments)
        {
            DsTemplateKey key = new(pbp, setIndex, segments);

            lock (_dsTemplatesLock)
            {
                _dsTemplates ??= new Dictionary<DsTemplateKey, DescriptorSetTemplate>();

                if (!_dsTemplates.TryGetValue(key, out DescriptorSetTemplate template))
                {
                    template = new DescriptorSetTemplate(_gd, _device, segments, this, pbp, setIndex);
                    _dsTemplates.Add(key, template);
                }

                return template;
            }
        }

        protected virtual unsafe void Dispose(bool disposing)
        {
            if (disposing)
            {
                if (_pdTemplates != null)
                {
                    foreach (DescriptorSetTemplate template in _pdTemplates.Values)
                    {
                        template.Dispose();
                    }
                }

                lock (_dsTemplatesLock)
                {
                    if (_dsTemplates != null)
                    {
                        foreach (DescriptorSetTemplate template in _dsTemplates.Values)
                        {
                            template.Dispose();
                        }

                        _dsTemplates.Clear();
                    }
                }'''

# ---------------------------------------------------------------------------
# 3. ShaderCollection.cs: lazy/dedup templates, empty-segment fast paths,
#    4-way PersistentSetCache + expanded SOH Set 1/2 capacities + 1024 bypass
# ---------------------------------------------------------------------------
SC_PERSISTENT_CLASS_OLD = '''            public byte[] Data;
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
            }'''

SC_PERSISTENT_CLASS_NEW = '''            public byte[] Data;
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
            }'''

SC_CTOR_TEMPLATES_OLD = '''            BufferViewDirtyFlags = DescriptorSetUpdater.BufferViewSets(BindingSegments);
            Templates = BuildTemplates(usePushDescriptors);
            (IncoherentBufferWriteStages, IncoherentTextureWriteStages) = BuildIncoherentStages(resourceLayout.SetUsages);'''

SC_CTOR_TEMPLATES_NEW = '''            BufferViewDirtyFlags = DescriptorSetUpdater.BufferViewSets(BindingSegments);
            // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): lazily populate
            // Templates[setIndex] on first draw from _plce's deduplicated table instead of eagerly creating
            // thousands of native VkDescriptorUpdateTemplate objects at shader cache boot.
            Templates = new DescriptorSetTemplate[BindingSegments.Length];
            (IncoherentBufferWriteStages, IncoherentTextureWriteStages) = BuildIncoherentStages(resourceLayout.SetUsages);'''

SC_SEGMENTS_AND_TEMPLATES_OLD = '''        private static ResourceBindingSegment[][] BuildClearSegments(ReadOnlyCollection<ResourceDescriptorCollection> sets)
        {
            ResourceBindingSegment[][] segments = new ResourceBindingSegment[sets.Count][];

            for (int setIndex = 0; setIndex < sets.Count; setIndex++)
            {
                List<ResourceBindingSegment> currentSegments = [];

                ResourceDescriptor currentDescriptor = default;
                int currentCount = 0;

                for (int index = 0; index < sets[setIndex].Descriptors.Count; index++)
                {
                    ResourceDescriptor descriptor = sets[setIndex].Descriptors[index];

                    if (currentDescriptor.Binding + currentCount != descriptor.Binding ||
                        currentDescriptor.Type != descriptor.Type ||
                        currentDescriptor.Stages != descriptor.Stages ||
                        currentDescriptor.Count > 1 ||
                        descriptor.Count > 1)
                    {
                        if (currentCount != 0)
                        {
                            currentSegments.Add(new ResourceBindingSegment(
                                currentDescriptor.Binding,
                                currentCount,
                                currentDescriptor.Type,
                                currentDescriptor.Stages,
                                currentDescriptor.Count > 1));
                        }

                        currentDescriptor = descriptor;
                        currentCount = descriptor.Count;
                    }
                    else
                    {
                        currentCount += descriptor.Count;
                    }
                }

                if (currentCount != 0)
                {
                    currentSegments.Add(new ResourceBindingSegment(
                        currentDescriptor.Binding,
                        currentCount,
                        currentDescriptor.Type,
                        currentDescriptor.Stages,
                        currentDescriptor.Count > 1));
                }

                segments[setIndex] = currentSegments.ToArray();
            }

            return segments;
        }

        private static ResourceBindingSegment[][] BuildBindingSegments(ReadOnlyCollection<ResourceUsageCollection> setUsages, out bool usesBufferTextures)
        {
            usesBufferTextures = false;

            ResourceBindingSegment[][] segments = new ResourceBindingSegment[setUsages.Count][];

            for (int setIndex = 0; setIndex < setUsages.Count; setIndex++)
            {
                List<ResourceBindingSegment> currentSegments = [];

                ResourceUsage currentUsage = default;
                int currentCount = 0;

                for (int index = 0; index < setUsages[setIndex].Usages.Count; index++)
                {
                    ResourceUsage usage = setUsages[setIndex].Usages[index];

                    if (usage.Type == ResourceType.BufferTexture)
                    {
                        usesBufferTextures = true;
                    }

                    if (currentUsage.Binding + currentCount != usage.Binding ||
                        currentUsage.Type != usage.Type ||
                        currentUsage.Stages != usage.Stages ||
                        currentUsage.ArrayLength > 1 ||
                        usage.ArrayLength > 1)
                    {
                        if (currentCount != 0)
                        {
                            currentSegments.Add(new ResourceBindingSegment(
                                currentUsage.Binding,
                                currentCount,
                                currentUsage.Type,
                                currentUsage.Stages,
                                currentUsage.ArrayLength > 1));
                        }

                        currentUsage = usage;
                        currentCount = usage.ArrayLength;
                    }
                    else
                    {
                        currentCount++;
                    }
                }

                if (currentCount != 0)
                {
                    currentSegments.Add(new ResourceBindingSegment(
                        currentUsage.Binding,
                        currentCount,
                        currentUsage.Type,
                        currentUsage.Stages,
                        currentUsage.ArrayLength > 1));
                }

                segments[setIndex] = currentSegments.ToArray();
            }

            return segments;
        }

        private DescriptorSetTemplate[] BuildTemplates(bool usePushDescriptors)
        {
            DescriptorSetTemplate[] templates = new DescriptorSetTemplate[BindingSegments.Length];

            for (int setIndex = 0; setIndex < BindingSegments.Length; setIndex++)
            {
                if (usePushDescriptors && setIndex == 0)
                {
                    // Push descriptors get updated using templates owned by the pipeline layout.
                    continue;
                }

                ResourceBindingSegment[] segments = BindingSegments[setIndex];

                if (segments != null && segments.Length > 0)
                {
                    templates[setIndex] = new DescriptorSetTemplate(
                        _gd,
                        _device,
                        segments,
                        _plce,
                        IsCompute ? PipelineBindPoint.Compute : PipelineBindPoint.Graphics,
                        setIndex);
                }
            }

            return templates;
        }'''

SC_SEGMENTS_AND_TEMPLATES_NEW = '''        private static ResourceBindingSegment[][] BuildClearSegments(ReadOnlyCollection<ResourceDescriptorCollection> sets)
        {
            ResourceBindingSegment[][] segments = new ResourceBindingSegment[sets.Count][];

            for (int setIndex = 0; setIndex < sets.Count; setIndex++)
            {
                ReadOnlyCollection<ResourceDescriptor> descriptors = sets[setIndex].Descriptors;
                if (descriptors.Count == 0)
                {
                    segments[setIndex] = Array.Empty<ResourceBindingSegment>();
                    continue;
                }

                List<ResourceBindingSegment> currentSegments = [];

                ResourceDescriptor currentDescriptor = default;
                int currentCount = 0;

                for (int index = 0; index < descriptors.Count; index++)
                {
                    ResourceDescriptor descriptor = descriptors[index];

                    if (currentDescriptor.Binding + currentCount != descriptor.Binding ||
                        currentDescriptor.Type != descriptor.Type ||
                        currentDescriptor.Stages != descriptor.Stages ||
                        currentDescriptor.Count > 1 ||
                        descriptor.Count > 1)
                    {
                        if (currentCount != 0)
                        {
                            currentSegments.Add(new ResourceBindingSegment(
                                currentDescriptor.Binding,
                                currentCount,
                                currentDescriptor.Type,
                                currentDescriptor.Stages,
                                currentDescriptor.Count > 1));
                        }

                        currentDescriptor = descriptor;
                        currentCount = descriptor.Count;
                    }
                    else
                    {
                        currentCount += descriptor.Count;
                    }
                }

                if (currentCount != 0)
                {
                    currentSegments.Add(new ResourceBindingSegment(
                        currentDescriptor.Binding,
                        currentCount,
                        currentDescriptor.Type,
                        currentDescriptor.Stages,
                        currentDescriptor.Count > 1));
                }

                segments[setIndex] = currentSegments.Count == 0 ? Array.Empty<ResourceBindingSegment>() : currentSegments.ToArray();
            }

            return segments;
        }

        private static ResourceBindingSegment[][] BuildBindingSegments(ReadOnlyCollection<ResourceUsageCollection> setUsages, out bool usesBufferTextures)
        {
            usesBufferTextures = false;

            ResourceBindingSegment[][] segments = new ResourceBindingSegment[setUsages.Count][];

            for (int setIndex = 0; setIndex < setUsages.Count; setIndex++)
            {
                ReadOnlyCollection<ResourceUsage> usages = setUsages[setIndex].Usages;
                if (usages.Count == 0)
                {
                    segments[setIndex] = Array.Empty<ResourceBindingSegment>();
                    continue;
                }

                List<ResourceBindingSegment> currentSegments = [];

                ResourceUsage currentUsage = default;
                int currentCount = 0;

                for (int index = 0; index < usages.Count; index++)
                {
                    ResourceUsage usage = usages[index];

                    if (usage.Type == ResourceType.BufferTexture)
                    {
                        usesBufferTextures = true;
                    }

                    if (currentUsage.Binding + currentCount != usage.Binding ||
                        currentUsage.Type != usage.Type ||
                        currentUsage.Stages != usage.Stages ||
                        currentUsage.ArrayLength > 1 ||
                        usage.ArrayLength > 1)
                    {
                        if (currentCount != 0)
                        {
                            currentSegments.Add(new ResourceBindingSegment(
                                currentUsage.Binding,
                                currentCount,
                                currentUsage.Type,
                                currentUsage.Stages,
                                currentUsage.ArrayLength > 1));
                        }

                        currentUsage = usage;
                        currentCount = usage.ArrayLength;
                    }
                    else
                    {
                        currentCount++;
                    }
                }

                if (currentCount != 0)
                {
                    currentSegments.Add(new ResourceBindingSegment(
                        currentUsage.Binding,
                        currentCount,
                        currentUsage.Type,
                        currentUsage.Stages,
                        currentUsage.ArrayLength > 1));
                }

                segments[setIndex] = currentSegments.Count == 0 ? Array.Empty<ResourceBindingSegment>() : currentSegments.ToArray();
            }

            return segments;
        }

        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        public DescriptorSetTemplate GetTemplate(int setIndex)
        {
            return Templates[setIndex] ?? GetTemplateSlow(setIndex);
        }

        private DescriptorSetTemplate GetTemplateSlow(int setIndex)
        {
            if (UsePushDescriptors && setIndex == 0)
            {
                // Push descriptors get updated using templates owned by the pipeline layout.
                return null;
            }

            ResourceBindingSegment[] segments = BindingSegments[setIndex];

            if (segments == null || segments.Length == 0)
            {
                return null;
            }

            DescriptorSetTemplate template = _plce.GetOrCreateDescriptorSetTemplate(
                IsCompute ? PipelineBindPoint.Compute : PipelineBindPoint.Graphics,
                setIndex,
                segments);
            Templates[setIndex] = template;
            return template;
        }'''

SC_WRITTEN_BYPASS_OLD = '''            if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 32)
            {
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 256;
                Array.Clear(cache.Sets);
                cache.Data = null;
                return;
            }'''

SC_WRITTEN_BYPASS_NEW = '''            if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 32)
            {
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 1024;
                Array.Clear(cache.Sets);
                cache.Data = null;
                return;
            }'''

SC_PERSISTENT_PROBE_AND_CAP_OLD = '''                if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 16)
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
        }'''

SC_PERSISTENT_PROBE_AND_CAP_NEW = '''                if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 16)
                {
                    cache.BypassRemaining = 1024;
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

            int ways = cache.Ways;
            int group = (int)(hash ^ (hash >> 32)) & cache.GroupMask;
            int baseSlot = ways == 4 ? (group << 2) : (group << 1);

            if (buffer != null)
            {
                for (int w = 0; w < ways; w++)
                {
                    int idx = baseSlot + w;
                    Auto<DescriptorSetCollection> candidate = sets[idx];
                    if (valid[idx] != 0 && hashes[idx] == hash &&
                        IsPersistentSlotValid(cache, idx, isBuffer, epoch) &&
                        data.SequenceEqual(buffer.AsSpan(idx * stride, stride)))
                    {
                        int nowEpoch = DescriptorSetTrimPolicy.Epoch;
                        cache.LastUseEpoch = nowEpoch;
                        cache.LastHitEpoch = nowEpoch;
                        cache.ConsecutiveMisses = 0;
                        cache.BypassRemaining = 0;
                        hit = true;
                        return candidate;
                    }
                }
            }

            if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 16)
            {
                cache.BypassRemaining = 1024;
                return null;
            }

            // Pick a target slot: first prefer an unallocated/invalidated idle slot; otherwise round-robin idle ways.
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
            {
                int victimOffset = cache.GroupVictim[group];
                int wayMask = ways - 1;
                for (int attempt = 0; attempt < ways; attempt++)
                {
                    int w = (victimOffset + attempt) & wayMask;
                    int idx = baseSlot + w;
                    Auto<DescriptorSetCollection> s = sets[idx];
                    if (s == null || !s.HasRentedCommandBufferDependency(cbp))
                    {
                        target = idx;
                        cache.GroupVictim[group] = (byte)((w + 1) & wayMask);
                        break;
                    }
                }
            }

            if (target < 0)
            {
                // All persistent slots in this group are still in flight: fall back to per-CB cache.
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
            // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): keep streaming Uniform
            // (Set 0) small (<= 4 KiB SOH) while doubling Storage (<= 16 KiB SOH) and Texture/Image (<= 64 KiB SOH,
            // strictly < 85 KiB LOH) capacities for 4-way material persistence across in-flight command buffers.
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

            return 1;
        }'''

SC_DISPOSE_TEMPLATES_OLD = '''                for (int i = 0; i < Templates.Length; i++)
                {
                    Templates[i]?.Dispose();
                }'''

SC_DISPOSE_TEMPLATES_NEW = '''                // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): templates are
                // shared across programs on _plce and disposed in PipelineLayoutCacheEntry.Dispose().'''

# ---------------------------------------------------------------------------
# 4. DescriptorSetUpdater.cs: same-program fast path, GetTemplate(setIndex),
#    direct zero-copy streaming Uniform path, and lazy ComputeBucketMask
# ---------------------------------------------------------------------------
DSU_SETPROGRAM_OLD = '''        public void SetProgram(CommandBufferScoped cbs, ShaderCollection program, bool isBound)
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
            }'''

DSU_SETPROGRAM_NEW = '''        public void SetProgram(CommandBufferScoped cbs, ShaderCollection program, bool isBound)
        {
            RenderDetail.ProgramSets++;

            // RewindBox (adapt_same_program_descriptors, adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead):
            // check ReferenceEquals before layout prefix comparison; the same program always shares layout & push-descriptor mode.
            if (ReferenceEquals(program, _program))
            {
                RenderDetail.SameProgramSets++;
                _updateDescriptorCacheCbIndex = true;
                _dirty |= program.BufferViewDirtyFlags;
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
            }'''

DSU_UPDATE_OLD = '''            DescriptorSetTemplate template = program.Templates[setIndex];

            // RewindBox (adapt_descriptor_set_reuse): the bytes are gathered first, every binding resolved as before, and a
            // set is taken and written only when they differ from those of the set this program wrote last at this index.
            if (_setData.Length < template.Size)
            {
                _setData = new byte[(template.Size + 511) & ~511];
            }

            Span<byte> setData = _setData.AsSpan(0, template.Size);
            TemplateDataWriter tu = new(setData);
            long descriptorsWritten = 0;
            ulong bucketMask = 0;
            bool allowPersistent = setIndex != PipelineBase.UniformSetIndex || !program.ShouldBypassPersistentUniform();

            foreach (ResourceBindingSegment segment in bindingSegments)
            {
                int binding = segment.Binding;
                int count = segment.Count;
                descriptorsWritten += count;

                if (setIndex == PipelineBase.UniformSetIndex)
                {
                    for (int i = 0; i < count; i++)
                    {
                        int index = binding + i;

                        if (_uniformSet.Set(index))
                        {
                            ref BufferRef buffer = ref _uniformBufferRefs[index];

                            bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, dummyBuffer, true);

                            _uniformMirrored.Set(index, mirrored);
                        }

                        if (_uniformMirrored.IsSet(index))
                        {
                            allowPersistent = false;
                        }
                    }

                    ReadOnlySpan<DescriptorBufferInfo> uniformBuffers = _uniformBuffers.AsSpan(binding, count);

                    if (allowPersistent)
                    {
                        for (int i = 0; i < uniformBuffers.Length; i++)
                        {
                            bucketMask |= DescriptorResourceEpoch.BucketBit(uniformBuffers[i].Buffer.Handle);
                        }
                    }

                    tu.Push(uniformBuffers);
                }
                else if (setIndex == PipelineBase.StorageSetIndex)
                {
                    for (int i = 0; i < count; i++)
                    {
                        int index = binding + i;

                        ref BufferRef buffer = ref _storageBufferRefs[index];

                        if (_storageSet.Set(index))
                        {
                            ref var info = ref _storageBuffers[index];

                            bool mirrored = UpdateBuffer(cbs,
                                ref info,
                                ref _storageBufferRefs[index],
                                dummyBuffer,
                                !buffer.Write && info.Range <= StorageBufferMaxMirrorable);

                            _storageMirrored.Set(index, mirrored);
                        }

                        if (_storageMirrored.IsSet(index))
                        {
                            allowPersistent = false;
                        }
                    }

                    ReadOnlySpan<DescriptorBufferInfo> storageBuffers = _storageBuffers.AsSpan(binding, count);

                    if (allowPersistent)
                    {
                        for (int i = 0; i < storageBuffers.Length; i++)
                        {
                            bucketMask |= DescriptorResourceEpoch.BucketBit(storageBuffers[i].Buffer.Handle);
                        }
                    }

                    tu.Push(storageBuffers);
                }
                else if (setIndex == PipelineBase.TextureSetIndex)
                {
                    if (!segment.IsArray)
                    {
                        int scratchLimit = EncodingPolicy.BindingSizedDescriptorScratch ? _textures.Length : Constants.MaxTexturesPerStage;
                        if ((uint)binding > (uint)scratchLimit || (uint)(binding + count) > (uint)scratchLimit)
                        {
                            throw new IndexOutOfRangeException();
                        }

                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            Span<DescriptorImageInfo> dst = tu.Reserve<DescriptorImageInfo>(count);

                            for (int i = 0; i < count; i++)
                            {
                                ref var refs = ref _textureRefs[binding + i];
                                ImageView imageView = refs.ImageView?.Get(cbs).Value ?? default;
                                Silk.NET.Vulkan.Sampler sampler = refs.Sampler?.Get(cbs).Value ?? default;

                                if (imageView.Handle == 0 || sampler.Handle == 0)
                                {
                                    EnsureDummyReferenced(cbs);
                                    if (imageView.Handle == 0)
                                    {
                                        imageView = _dummyImageViewValue;
                                    }

                                    if (sampler.Handle == 0)
                                    {
                                        sampler = _dummySamplerValue;
                                    }
                                }

                                bucketMask |= DescriptorResourceEpoch.BucketBit(imageView.Handle) |
                                              DescriptorResourceEpoch.BucketBit(sampler.Handle);
                                dst[i] = new DescriptorImageInfo
                                {
                                    Sampler = sampler,
                                    ImageView = imageView,
                                    ImageLayout = ImageLayout.General,
                                };
                            }
                        }
                        else
                        {
                            Span<BufferView> dst = tu.Reserve<BufferView>(count);

                            for (int i = 0; i < count; i++)
                            {
                                BufferView bv = _bufferTextureRefs[binding + i]?.GetBufferView(cbs, false) ?? default;
                                bucketMask |= DescriptorResourceEpoch.BucketBit(bv.Handle);
                                dst[i] = bv;
                            }
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            ReadOnlySpan<DescriptorImageInfo> infos = _textureArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture, _dummySampler);
                            for (int i = 0; i < infos.Length; i++)
                            {
                                bucketMask |= DescriptorResourceEpoch.BucketBit(infos[i].ImageView.Handle) |
                                              DescriptorResourceEpoch.BucketBit(infos[i].Sampler.Handle);
                            }

                            tu.Push(infos);
                        }
                        else
                        {
                            ReadOnlySpan<BufferView> views = _textureArrayRefs[binding].Array.GetBufferViews(cbs);
                            for (int i = 0; i < views.Length; i++)
                            {
                                bucketMask |= DescriptorResourceEpoch.BucketBit(views[i].Handle);
                            }

                            tu.Push(views);
                        }
                    }
                }
                else if (setIndex == PipelineBase.ImageSetIndex)
                {
                    if (!segment.IsArray)
                    {
                        int scratchLimit = EncodingPolicy.BindingSizedDescriptorScratch ? _images.Length : Constants.MaxImagesPerStage;
                        if ((uint)binding > (uint)scratchLimit || (uint)(binding + count) > (uint)scratchLimit)
                        {
                            throw new IndexOutOfRangeException();
                        }

                        if (segment.Type != ResourceType.BufferImage)
                        {
                            Span<DescriptorImageInfo> dst = tu.Reserve<DescriptorImageInfo>(count);

                            for (int i = 0; i < count; i++)
                            {
                                Auto<DisposableImageView> imageAuto = _imageRefs[binding + i].ImageView;
                                ImageView imageView;
                                if (imageAuto != null)
                                {
                                    imageView = imageAuto.Get(cbs).Value;
                                }
                                else
                                {
                                    EnsureDummyReferenced(cbs);
                                    imageView = _dummyImageViewValue;
                                }

                                bucketMask |= DescriptorResourceEpoch.BucketBit(imageView.Handle);
                                dst[i] = new DescriptorImageInfo
                                {
                                    ImageView = imageView,
                                    ImageLayout = ImageLayout.General,
                                };
                            }
                        }
                        else
                        {
                            Span<BufferView> dst = tu.Reserve<BufferView>(count);

                            for (int i = 0; i < count; i++)
                            {
                                BufferView bv = _bufferImageRefs[binding + i]?.GetBufferView(cbs, true) ?? default;
                                bucketMask |= DescriptorResourceEpoch.BucketBit(bv.Handle);
                                dst[i] = bv;
                            }
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            ReadOnlySpan<DescriptorImageInfo> infos = _imageArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture);
                            for (int i = 0; i < infos.Length; i++)
                            {
                                bucketMask |= DescriptorResourceEpoch.BucketBit(infos[i].ImageView.Handle);
                            }

                            tu.Push(infos);
                        }
                        else
                        {
                            ReadOnlySpan<BufferView> views = _imageArrayRefs[binding].Array.GetBufferViews(cbs);
                            for (int i = 0; i < views.Length; i++)
                            {
                                bucketMask |= DescriptorResourceEpoch.BucketBit(views[i].Handle);
                            }

                            tu.Push(views);
                        }
                    }
                }
            }

            // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): Sets 0 (non-mirrored
            // Uniform), 1 (non-mirrored Storage), 2 (Texture), and 3 (Image) use bounded cross-CB persistent
            // descriptor sets validated by exact-handle DescriptorResourceEpoch. Mirrored staging offsets and
            // in-flight overflow stay on the per-CB ring so transient offsets never evict stable persistent sets.
            DescriptorSet[] sets;

            if (allowPersistent &&
                setIndex is PipelineBase.UniformSetIndex or PipelineBase.StorageSetIndex or PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex)
            {
                Auto<DescriptorSetCollection> persistent = program.TryGetPersistentDescriptorSet(
                    setIndex,
                    setData,
                    out ulong setHash,
                    out long persistentEpoch,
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
                    program.CommitPersistentDescriptorSet(setIndex, persistentSlot, setData, setHash, persistentEpoch, bucketMask);'''

DSU_UPDATE_NEW = '''            DescriptorSetTemplate template = program.GetTemplate(setIndex);

            bool allowPersistent = setIndex != PipelineBase.UniformSetIndex || !program.ShouldBypassPersistentUniform();

            // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): direct zero-copy streaming
            // Uniform path when both PersistentSetCache and WrittenSetCache are in adaptive bypass for single-segment Set 0.
            if (setIndex == PipelineBase.UniformSetIndex && !allowPersistent &&
                bindingSegments.Length == 1 && program.ShouldBypassWrittenUniform())
            {
                ResourceBindingSegment segment = bindingSegments[0];
                int binding = segment.Binding;
                int count = segment.Count;

                for (int i = 0; i < count; i++)
                {
                    int index = binding + i;

                    if (_uniformSet.Set(index))
                    {
                        ref BufferRef buffer = ref _uniformBufferRefs[index];

                        bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, dummyBuffer, true);

                        _uniformMirrored.Set(index, mirrored);
                    }
                }

                Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                var dsc = taken.Get(cbs);

                if (!program.HasMinimalLayout && isNew)
                {
                    Initialize(cbs, setIndex, dsc);
                }

                DescriptorSet[] directSets = dsc.GetSets();
                WriteSetData(directSets[0], template, MemoryMarshal.AsBytes(_uniformBuffers.AsSpan(binding, count)));

                RenderDetail.DescriptorSetWrites[setIndex]++;
                RenderDetail.DescriptorsWritten += count;
                BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, setIndex, directSets);
                return;
            }

            // RewindBox (adapt_descriptor_set_reuse): the bytes are gathered first, every binding resolved as before, and a
            // set is taken and written only when they differ from those of the set this program wrote last at this index.
            if (_setData.Length < template.Size)
            {
                _setData = new byte[(template.Size + 511) & ~511];
            }

            Span<byte> setData = _setData.AsSpan(0, template.Size);
            TemplateDataWriter tu = new(setData);
            long descriptorsWritten = 0;

            foreach (ResourceBindingSegment segment in bindingSegments)
            {
                int binding = segment.Binding;
                int count = segment.Count;
                descriptorsWritten += count;

                if (setIndex == PipelineBase.UniformSetIndex)
                {
                    for (int i = 0; i < count; i++)
                    {
                        int index = binding + i;

                        if (_uniformSet.Set(index))
                        {
                            ref BufferRef buffer = ref _uniformBufferRefs[index];

                            bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, dummyBuffer, true);

                            _uniformMirrored.Set(index, mirrored);
                        }

                        if (_uniformMirrored.IsSet(index))
                        {
                            allowPersistent = false;
                        }
                    }

                    tu.Push<DescriptorBufferInfo>(_uniformBuffers.AsSpan(binding, count));
                }
                else if (setIndex == PipelineBase.StorageSetIndex)
                {
                    for (int i = 0; i < count; i++)
                    {
                        int index = binding + i;

                        ref BufferRef buffer = ref _storageBufferRefs[index];

                        if (_storageSet.Set(index))
                        {
                            ref var info = ref _storageBuffers[index];

                            bool mirrored = UpdateBuffer(cbs,
                                ref info,
                                ref _storageBufferRefs[index],
                                dummyBuffer,
                                !buffer.Write && info.Range <= StorageBufferMaxMirrorable);

                            _storageMirrored.Set(index, mirrored);
                        }

                        if (_storageMirrored.IsSet(index))
                        {
                            allowPersistent = false;
                        }
                    }

                    tu.Push<DescriptorBufferInfo>(_storageBuffers.AsSpan(binding, count));
                }
                else if (setIndex == PipelineBase.TextureSetIndex)
                {
                    if (!segment.IsArray)
                    {
                        int scratchLimit = EncodingPolicy.BindingSizedDescriptorScratch ? _textures.Length : Constants.MaxTexturesPerStage;
                        if ((uint)binding > (uint)scratchLimit || (uint)(binding + count) > (uint)scratchLimit)
                        {
                            throw new IndexOutOfRangeException();
                        }

                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            Span<DescriptorImageInfo> dst = tu.Reserve<DescriptorImageInfo>(count);

                            for (int i = 0; i < count; i++)
                            {
                                ref var refs = ref _textureRefs[binding + i];
                                ImageView imageView = refs.ImageView?.Get(cbs).Value ?? default;
                                Silk.NET.Vulkan.Sampler sampler = refs.Sampler?.Get(cbs).Value ?? default;

                                if (imageView.Handle == 0 || sampler.Handle == 0)
                                {
                                    EnsureDummyReferenced(cbs);
                                    if (imageView.Handle == 0)
                                    {
                                        imageView = _dummyImageViewValue;
                                    }

                                    if (sampler.Handle == 0)
                                    {
                                        sampler = _dummySamplerValue;
                                    }
                                }

                                dst[i] = new DescriptorImageInfo
                                {
                                    Sampler = sampler,
                                    ImageView = imageView,
                                    ImageLayout = ImageLayout.General,
                                };
                            }
                        }
                        else
                        {
                            Span<BufferView> dst = tu.Reserve<BufferView>(count);

                            for (int i = 0; i < count; i++)
                            {
                                dst[i] = _bufferTextureRefs[binding + i]?.GetBufferView(cbs, false) ?? default;
                            }
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            tu.Push(_textureArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture, _dummySampler));
                        }
                        else
                        {
                            tu.Push(_textureArrayRefs[binding].Array.GetBufferViews(cbs));
                        }
                    }
                }
                else if (setIndex == PipelineBase.ImageSetIndex)
                {
                    if (!segment.IsArray)
                    {
                        int scratchLimit = EncodingPolicy.BindingSizedDescriptorScratch ? _images.Length : Constants.MaxImagesPerStage;
                        if ((uint)binding > (uint)scratchLimit || (uint)(binding + count) > (uint)scratchLimit)
                        {
                            throw new IndexOutOfRangeException();
                        }

                        if (segment.Type != ResourceType.BufferImage)
                        {
                            Span<DescriptorImageInfo> dst = tu.Reserve<DescriptorImageInfo>(count);

                            for (int i = 0; i < count; i++)
                            {
                                Auto<DisposableImageView> imageAuto = _imageRefs[binding + i].ImageView;
                                ImageView imageView;
                                if (imageAuto != null)
                                {
                                    imageView = imageAuto.Get(cbs).Value;
                                }
                                else
                                {
                                    EnsureDummyReferenced(cbs);
                                    imageView = _dummyImageViewValue;
                                }

                                dst[i] = new DescriptorImageInfo
                                {
                                    ImageView = imageView,
                                    ImageLayout = ImageLayout.General,
                                };
                            }
                        }
                        else
                        {
                            Span<BufferView> dst = tu.Reserve<BufferView>(count);

                            for (int i = 0; i < count; i++)
                            {
                                dst[i] = _bufferImageRefs[binding + i]?.GetBufferView(cbs, true) ?? default;
                            }
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            tu.Push(_imageArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture));
                        }
                        else
                        {
                            tu.Push(_imageArrayRefs[binding].Array.GetBufferViews(cbs));
                        }
                    }
                }
            }

            // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): Sets 0 (non-mirrored
            // Uniform), 1 (non-mirrored Storage), 2 (Texture), and 3 (Image) use bounded cross-CB persistent
            // descriptor sets validated by exact-handle DescriptorResourceEpoch. Mirrored staging offsets and
            // in-flight overflow stay on the per-CB ring so transient offsets never evict stable persistent sets.
            DescriptorSet[] sets;

            if (allowPersistent &&
                setIndex is PipelineBase.UniformSetIndex or PipelineBase.StorageSetIndex or PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex)
            {
                Auto<DescriptorSetCollection> persistent = program.TryGetPersistentDescriptorSet(
                    setIndex,
                    setData,
                    out ulong setHash,
                    out long persistentEpoch,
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
                    ulong bucketMask = ComputeBucketMask(setIndex, bindingSegments, setData);
                    program.CommitPersistentDescriptorSet(setIndex, persistentSlot, setData, setHash, persistentEpoch, bucketMask);'''

DSU_BUCKET_HELPER_OLD = '''        // RewindBox (adapt_descriptor_set_reuse): DescriptorSetTemplateUpdater.Commit, from the gathered bytes.
        private unsafe void WriteSetData(DescriptorSet set, DescriptorSetTemplate template, Span<byte> data)
        {
            fixed (byte* pointer = data)
            {
                _gd.Api.UpdateDescriptorSetWithTemplate(_device, set, template.Template, pointer);
            }
        }'''

DSU_BUCKET_HELPER_NEW = '''        // RewindBox (adapt_descriptor_set_reuse): DescriptorSetTemplateUpdater.Commit, from the gathered bytes.
        private unsafe void WriteSetData(DescriptorSet set, DescriptorSetTemplate template, Span<byte> data)
        {
            fixed (byte* pointer = data)
            {
                _gd.Api.UpdateDescriptorSetWithTemplate(_device, set, template.Template, pointer);
            }
        }

        // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): compute the exact
        // DescriptorResourceEpoch bucket bitmask only on a persistent cache miss commit (never on hits or bypasses).
        private static ulong ComputeBucketMask(int setIndex, ResourceBindingSegment[] bindingSegments, ReadOnlySpan<byte> setData)
        {
            ulong bucketMask = 0;

            if (setIndex is PipelineBase.UniformSetIndex or PipelineBase.StorageSetIndex)
            {
                ReadOnlySpan<DescriptorBufferInfo> infos = MemoryMarshal.Cast<byte, DescriptorBufferInfo>(setData);
                for (int i = 0; i < infos.Length; i++)
                {
                    bucketMask |= DescriptorResourceEpoch.BucketBit(infos[i].Buffer.Handle);
                }

                return bucketMask;
            }

            ReadOnlySpan<byte> remaining = setData;

            if (setIndex == PipelineBase.TextureSetIndex)
            {
                foreach (ResourceBindingSegment segment in bindingSegments)
                {
                    if (segment.Type != ResourceType.BufferTexture)
                    {
                        int bytes = Math.Min(remaining.Length, segment.Count * Unsafe.SizeOf<DescriptorImageInfo>());
                        ReadOnlySpan<DescriptorImageInfo> infos = MemoryMarshal.Cast<byte, DescriptorImageInfo>(remaining[..bytes]);
                        for (int i = 0; i < infos.Length; i++)
                        {
                            bucketMask |= DescriptorResourceEpoch.BucketBit(infos[i].ImageView.Handle) |
                                          DescriptorResourceEpoch.BucketBit(infos[i].Sampler.Handle);
                        }

                        remaining = remaining[bytes..];
                    }
                    else
                    {
                        int bytes = Math.Min(remaining.Length, segment.Count * Unsafe.SizeOf<BufferView>());
                        ReadOnlySpan<BufferView> views = MemoryMarshal.Cast<byte, BufferView>(remaining[..bytes]);
                        for (int i = 0; i < views.Length; i++)
                        {
                            bucketMask |= DescriptorResourceEpoch.BucketBit(views[i].Handle);
                        }

                        remaining = remaining[bytes..];
                    }
                }
            }
            else if (setIndex == PipelineBase.ImageSetIndex)
            {
                foreach (ResourceBindingSegment segment in bindingSegments)
                {
                    bool isImage = !segment.IsArray
                        ? segment.Type != ResourceType.BufferImage
                        : segment.Type != ResourceType.BufferTexture;

                    if (isImage)
                    {
                        int bytes = Math.Min(remaining.Length, segment.Count * Unsafe.SizeOf<DescriptorImageInfo>());
                        ReadOnlySpan<DescriptorImageInfo> infos = MemoryMarshal.Cast<byte, DescriptorImageInfo>(remaining[..bytes]);
                        for (int i = 0; i < infos.Length; i++)
                        {
                            bucketMask |= DescriptorResourceEpoch.BucketBit(infos[i].ImageView.Handle);
                        }

                        remaining = remaining[bytes..];
                    }
                    else
                    {
                        int bytes = Math.Min(remaining.Length, segment.Count * Unsafe.SizeOf<BufferView>());
                        ReadOnlySpan<BufferView> views = MemoryMarshal.Cast<byte, BufferView>(remaining[..bytes]);
                        for (int i = 0; i < views.Length; i++)
                        {
                            bucketMask |= DescriptorResourceEpoch.BucketBit(views[i].Handle);
                        }

                        remaining = remaining[bytes..];
                    }
                }
            }

            return bucketMask;
        }'''

# ---------------------------------------------------------------------------
# 5. TextureArray.cs: page-hoisted SetRange(ISampler) + GetTemplate(setIndex)
# ---------------------------------------------------------------------------
TA_SAMPLERS_OLD = '''        // RewindBox (adapt_array_snapshot_classes): the elements of a run, from the threaded command's slab region.
        public void SetRange(int index, ReadOnlySpan<ISampler> samplers)
        {
            // EncodingPolicy.IncrementalArrayDescriptors: a small update keeps the distinct samplers counted, a large one has
            // them counted again at the next use.
            bool counted = _incremental && !_referencesInvalid && samplers.Length <= LargeChange;
            int firstChanged = -1;
            int lastChanged = -1;

            for (int i = 0; i < samplers.Length; i++)
            {
                int slot = index + i;
                // RewindBox (adapt_bindless_retention): preserve delivered exceptions (buffer array null, out-of-range index).
                if (_paged)
                {
                    if ((uint)slot >= (uint)_length)
                    {
                        throw new IndexOutOfRangeException();
                    }
                }
                else
                {
                    _ = _views[slot];
                }

                SamplerHolder previousHolder = SamplerHolderAt(slot);
                SamplerHolder currentHolder;

                try
                {
                    currentHolder = samplers[i] as SamplerHolder;
                }
                catch
                {
                    currentHolder = null;
                }

                // RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): skip no-op elements.
                if (ReferenceEquals(previousHolder, currentHolder))
                {
                    continue;
                }

                if (firstChanged < 0)
                {
                    firstChanged = slot;
                }

                lastChanged = slot;

                if (_paged)
                {
                    int page = slot >> PageShift;
                    int offset = slot & PageMask;
                    if (currentHolder != null)
                    {
                        EnsureSamplerPage(page)[offset] = currentHolder;
                    }
                    else if (_samplerPages != null && _samplerPages[page] != null)
                    {
                        _samplerPages[page][offset] = null;
                    }
                }
                else
                {
                    if (currentHolder != null && _samplers == null)
                    {
                        _samplers = new SamplerHolder[_views.Length];
                        Inventory(0, (long)_samplers.Length * IntPtr.Size);
                    }

                    if (_samplers != null)
                    {
                        _samplers[slot] = currentHolder;
                    }
                }

                if (counted && _leases)
                {
                    SwapSamplerMember(previousHolder, currentHolder);
                }
                else if (counted)
                {
                    SwapReference(_samplerReferences, previousHolder?.GetSampler(), currentHolder?.GetSampler(), ref _newSamplerReferences);
                }
            }

            if (firstChanged < 0)
            {
                return;
            }'''

TA_SAMPLERS_NEW = '''        // RewindBox (adapt_array_snapshot_classes, adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead):
        // hoist bounds/null checks and page lookups out of the inner loop and drop dead try/catch around `as`.
        public void SetRange(int index, ReadOnlySpan<ISampler> samplers)
        {
            int count = samplers.Length;
            if (count == 0)
            {
                return;
            }

            if (!_paged)
            {
                TextureView[] views = _views;
                if (views == null)
                {
                    throw new NullReferenceException();
                }

                if ((uint)index >= (uint)views.Length || (uint)count > (uint)(views.Length - index))
                {
                    throw new IndexOutOfRangeException();
                }
            }
            else if ((uint)index >= (uint)_length || (uint)count > (uint)(_length - index))
            {
                throw new IndexOutOfRangeException();
            }

            // EncodingPolicy.IncrementalArrayDescriptors: a small update keeps the distinct samplers counted, a large one has
            // them counted again at the next use.
            bool counted = _incremental && !_referencesInvalid && count <= LargeChange;
            int firstChanged = -1;
            int lastChanged = -1;

            if (_paged)
            {
                int i = 0;
                while (i < count)
                {
                    int slot = index + i;
                    int page = slot >> PageShift;
                    int offset = slot & PageMask;
                    int chunk = Math.Min(count - i, PageSize - offset);
                    SamplerHolder[][] samplerPages = _samplerPages;
                    SamplerHolder[] pageArr = samplerPages?[page];

                    if (pageArr == null)
                    {
                        for (int j = 0; j < chunk; j++)
                        {
                            SamplerHolder currentHolder = samplers[i + j] as SamplerHolder;
                            if (currentHolder == null)
                            {
                                continue;
                            }

                            pageArr ??= EnsureSamplerPage(page);
                            pageArr[offset + j] = currentHolder;

                            int curSlot = slot + j;
                            if (firstChanged < 0)
                            {
                                firstChanged = curSlot;
                            }

                            lastChanged = curSlot;

                            if (counted && _leases)
                            {
                                SwapSamplerMember(null, currentHolder);
                            }
                            else if (counted)
                            {
                                SwapReference(_samplerReferences, null, currentHolder.GetSampler(), ref _newSamplerReferences);
                            }
                        }
                    }
                    else
                    {
                        for (int j = 0; j < chunk; j++)
                        {
                            SamplerHolder currentHolder = samplers[i + j] as SamplerHolder;
                            SamplerHolder previousHolder = pageArr[offset + j];
                            if (ReferenceEquals(previousHolder, currentHolder))
                            {
                                continue;
                            }

                            pageArr[offset + j] = currentHolder;

                            int curSlot = slot + j;
                            if (firstChanged < 0)
                            {
                                firstChanged = curSlot;
                            }

                            lastChanged = curSlot;

                            if (counted && _leases)
                            {
                                SwapSamplerMember(previousHolder, currentHolder);
                            }
                            else if (counted)
                            {
                                SwapReference(_samplerReferences, previousHolder?.GetSampler(), currentHolder?.GetSampler(), ref _newSamplerReferences);
                            }
                        }
                    }

                    i += chunk;
                }
            }
            else
            {
                SamplerHolder[] samplerArr = _samplers;
                if (samplerArr == null)
                {
                    for (int i = 0; i < count; i++)
                    {
                        SamplerHolder currentHolder = samplers[i] as SamplerHolder;
                        if (currentHolder == null)
                        {
                            continue;
                        }

                        if (samplerArr == null)
                        {
                            samplerArr = new SamplerHolder[_views.Length];
                            _samplers = samplerArr;
                            Inventory(0, (long)samplerArr.Length * IntPtr.Size);
                        }

                        int slot = index + i;
                        samplerArr[slot] = currentHolder;

                        if (firstChanged < 0)
                        {
                            firstChanged = slot;
                        }

                        lastChanged = slot;

                        if (counted && _leases)
                        {
                            SwapSamplerMember(null, currentHolder);
                        }
                        else if (counted)
                        {
                            SwapReference(_samplerReferences, null, currentHolder.GetSampler(), ref _newSamplerReferences);
                        }
                    }
                }
                else
                {
                    for (int i = 0; i < count; i++)
                    {
                        int slot = index + i;
                        SamplerHolder currentHolder = samplers[i] as SamplerHolder;
                        SamplerHolder previousHolder = samplerArr[slot];
                        if (ReferenceEquals(previousHolder, currentHolder))
                        {
                            continue;
                        }

                        samplerArr[slot] = currentHolder;

                        if (firstChanged < 0)
                        {
                            firstChanged = slot;
                        }

                        lastChanged = slot;

                        if (counted && _leases)
                        {
                            SwapSamplerMember(previousHolder, currentHolder);
                        }
                        else if (counted)
                        {
                            SwapReference(_samplerReferences, previousHolder?.GetSampler(), currentHolder?.GetSampler(), ref _newSamplerReferences);
                        }
                    }
                }
            }

            if (firstChanged < 0)
            {
                return;
            }'''

TA_TEMPLATE_OLD = '            DescriptorSetTemplate template = program.Templates[setIndex];'
TA_TEMPLATE_NEW = '            DescriptorSetTemplate template = program.GetTemplate(setIndex);'

# ---------------------------------------------------------------------------
# 6. ImageArray.cs: GetTemplate(setIndex)
# ---------------------------------------------------------------------------
IA_TEMPLATE_OLD = '            DescriptorSetTemplate template = program.Templates[setIndex];'
IA_TEMPLATE_NEW = '            DescriptorSetTemplate template = program.GetTemplate(setIndex);'

# ---------------------------------------------------------------------------
# 7. VertexBufferUpdater.cs: per-CB-submission redundant bind elision
# ---------------------------------------------------------------------------
VB_OLD = '''        private readonly NativeArray<VkBuffer> _buffers;
        private readonly NativeArray<ulong> _offsets;
        private readonly NativeArray<ulong> _sizes;
        private readonly NativeArray<ulong> _strides;

        public VertexBufferUpdater(VulkanRenderer gd)
        {
            _gd = gd;

            _buffers = new NativeArray<VkBuffer>(Constants.MaxVertexBuffers + 1);
            _offsets = new NativeArray<ulong>(Constants.MaxVertexBuffers + 1);
            _sizes = new NativeArray<ulong>(Constants.MaxVertexBuffers + 1);
            _strides = new NativeArray<ulong>(Constants.MaxVertexBuffers + 1);
        }

        public void BindVertexBuffer(CommandBufferScoped cbs, uint binding, VkBuffer buffer, ulong offset, ulong size, ulong stride)
        {
            if (_count == 0)'''

VB_NEW = '''        private readonly NativeArray<VkBuffer> _buffers;
        private readonly NativeArray<ulong> _offsets;
        private readonly NativeArray<ulong> _sizes;
        private readonly NativeArray<ulong> _strides;

        // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): track the vertex buffers
        // already bound on the active command buffer submission to elide redundant CmdBindVertexBuffers2 calls
        // (including after inline HelperShader restores, which never bind vertex buffers).
        private nint _boundCbHandle;
        private int _boundCbIndex = -1;
        private int _boundSubmissionCount;
        private ulong _boundMask;
        private readonly ulong[] _boundBuffers;
        private readonly ulong[] _boundOffsets;
        private readonly ulong[] _boundSizes;
        private readonly ulong[] _boundStrides;

        public VertexBufferUpdater(VulkanRenderer gd)
        {
            _gd = gd;

            int capacity = Constants.MaxVertexBuffers + 1;
            _buffers = new NativeArray<VkBuffer>(capacity);
            _offsets = new NativeArray<ulong>(capacity);
            _sizes = new NativeArray<ulong>(capacity);
            _strides = new NativeArray<ulong>(capacity);

            _boundBuffers = new ulong[capacity];
            _boundOffsets = new ulong[capacity];
            _boundSizes = new ulong[capacity];
            _boundStrides = new ulong[capacity];
        }

        public void BindVertexBuffer(CommandBufferScoped cbs, uint binding, VkBuffer buffer, ulong offset, ulong size, ulong stride)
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
            }

            if (cbHandle != 0 && binding < (uint)_boundBuffers.Length)
            {
                ulong bit = 1UL << (int)binding;
                if ((_boundMask & bit) != 0 &&
                    _boundBuffers[binding] == buffer.Handle &&
                    _boundOffsets[binding] == offset &&
                    _boundSizes[binding] == size &&
                    _boundStrides[binding] == stride)
                {
                    return;
                }

                _boundMask |= bit;
                _boundBuffers[binding] = buffer.Handle;
                _boundOffsets[binding] = offset;
                _boundSizes[binding] = size;
                _boundStrides[binding] = stride;
            }

            if (_count == 0)'''

# ---------------------------------------------------------------------------
# 8. DiskCacheHostStorage.cs: 3 read-ahead threads on 6+ cores + Window = 16
# ---------------------------------------------------------------------------
DCH_THREADS_OLD = '''        private static int ReadAheadThreadCount(int processors)
        {
            return Math.Clamp(processors / 2 - 1, processors > 1 ? 1 : 0, MaximumReadAheadThreads);
        }'''

DCH_THREADS_NEW = '''        private static int ReadAheadThreadCount(int processors)
        {
            // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): use all 3 read-ahead
            // threads on 6+ core Apple Silicon devices to overlap Zstd decompression ahead of GPU.MainThread.
            return Math.Clamp(processors >= 6 ? MaximumReadAheadThreads : processors / 2 - 1, processors > 1 ? 1 : 0, MaximumReadAheadThreads);
        }'''

DCH_WINDOW_OLD = '''            // Programs read, or being read, and not yet taken by the GPU thread, the one it is at included.
            public const int Window = 8;'''

DCH_WINDOW_NEW = '''            // Programs read, or being read, and not yet taken by the GPU thread, the one it is at included.
            public const int Window = 16;'''


def apply(source: Path) -> list:
    for rel, expected in BASELINE.items():
        digest = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert digest == expected, f'{rel}: expected {expected}, got {digest}'

    once(source / PLC, PLC_GET_OLD, PLC_GET_NEW)

    once(source / PLCE, PLCE_FIELDS_OLD, PLCE_FIELDS_NEW)
    once(source / PLCE, PLCE_BYPASS_OLD, PLCE_BYPASS_NEW)
    once(source / PLCE, PLCE_TEMPLATE_DISPOSE_OLD, PLCE_TEMPLATE_DISPOSE_NEW)

    once(source / SHADER_COLLECTION, SC_PERSISTENT_CLASS_OLD, SC_PERSISTENT_CLASS_NEW)
    once(source / SHADER_COLLECTION, SC_CTOR_TEMPLATES_OLD, SC_CTOR_TEMPLATES_NEW)
    once(source / SHADER_COLLECTION, SC_SEGMENTS_AND_TEMPLATES_OLD, SC_SEGMENTS_AND_TEMPLATES_NEW)
    once(source / SHADER_COLLECTION, SC_WRITTEN_BYPASS_OLD, SC_WRITTEN_BYPASS_NEW)
    once(source / SHADER_COLLECTION, SC_PERSISTENT_PROBE_AND_CAP_OLD, SC_PERSISTENT_PROBE_AND_CAP_NEW)
    once(source / SHADER_COLLECTION, SC_DISPOSE_TEMPLATES_OLD, SC_DISPOSE_TEMPLATES_NEW)

    once(source / DESCRIPTOR_UPDATER, DSU_SETPROGRAM_OLD, DSU_SETPROGRAM_NEW)
    once(source / DESCRIPTOR_UPDATER, DSU_UPDATE_OLD, DSU_UPDATE_NEW)
    once(source / DESCRIPTOR_UPDATER, DSU_BUCKET_HELPER_OLD, DSU_BUCKET_HELPER_NEW)

    once(source / TEXTURE_ARRAY, TA_SAMPLERS_OLD, TA_SAMPLERS_NEW)
    once(source / TEXTURE_ARRAY, TA_TEMPLATE_OLD, TA_TEMPLATE_NEW)

    once(source / IMAGE_ARRAY, IA_TEMPLATE_OLD, IA_TEMPLATE_NEW)

    once(source / VB_UPDATER, VB_OLD, VB_NEW)

    once(source / DISK_CACHE_HOST, DCH_THREADS_OLD, DCH_THREADS_NEW)
    once(source / DISK_CACHE_HOST, DCH_WINDOW_OLD, DCH_WINDOW_NEW)

    return [source / rel for rel in BASELINE]
