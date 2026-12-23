"""MeloNX Lot 46 (IPA 912 / Lot 45 Segment 19 physical Deep Optimization, Hogwarts Legacy 0100F7E00C70E000):

- Axis B19 (DescriptorSetManager.cs, ShaderCollection.cs, PipelineLayoutCacheEntry.cs, TextureBindingsArrayCache.cs):
  * Restore full RolloverMaxSets (32 sets) for 1..128 descriptors in DescriptorSetManager.CreateReplacementOrDefault,
    reverting Lot 45's 2x pool-count regression (2,642+ created / 3,821 MoltenVK pools, 150 MiB peak pool buffers
    caused by Apple Silicon 16 KiB VM page alignment on halved 16-set pools).
  * Cap PersistentSetSlotCapacity at 64/32/16/8/4/2/1 (Set 2/3) and 32/16/8/4/2/1 (Set 1) while preserving Lot 45's
    dynamic 4-slot SOH initial allocation & TryGrow(), curbing worst-case persistent descriptor set RAM by 50%.
  * Remove the 2x idleEpochs multiplier on Set 2/3 persistent caches in PipelineLayoutCacheEntry.TrimDescriptorSets
    so zone-transition persistent sets trim at idleEpochs (40 s nominal / 25 s deviceShort) instead of 80 s.
  * Raise TextureBindingsArrayCache.MinDeltaForRemoval from 20,000 to 120,000 with an explicit MaxLruEntries = 1024
    hard cap in RemoveLeastUsedEntries() to stop 2-6 s LRU eviction/recreation churn of small 64-128 element
    buffer-backed TextureArrays (4,677 setsAdded & whole writes in 90 s on Seg 19) while bounding managed/metal RAM.
- Axis D30 (VertexBufferState.cs, PipelineBase.cs):
  * Return bool strideChanged from VertexBufferState.BindVertexBuffer (false on aligned path and whenever
    VertexBindingDescriptions[DescriptorIndex].Stride is unchanged) so PipelineBase.SetVertexBuffers and
    PipelineBase.SetVertexAttribs drop the unconditional `_vertexBuffersDirty != 0` pipeline dirtying and use
    graphics-only SignalGraphicsStateChange() instead of SignalStateChange().
  * Hoist alignedStrideDivisor and isAmdHack out of the SetVertexBuffers loop; guard SetRenderTargetColorMasks
    SignalGraphicsStateChange() / SetRenderTargetsInternal() on actual ColorWriteMask mutation.
- Axis D31 (TextureStorage.cs, SamplerHolder.cs, BufferManager.cs, BufferHolder.cs, DescriptorSetUpdater.cs,
  ShaderCollection.cs):
  * Add TextureStorage.TryFastShaderReadNoHazard (single combined check on (_lastModificationAccess | _readCoverageAccess)
    == None && _bindCount == 0) and AggressiveInlining on SamplerHolder.GetSampler, BufferManager.GetBuffer/TryGetBuffer,
    and BufferHolder.GetBuffer.
  * Fast-path DescriptorSetUpdater.SetTextureAndSampler (646,785 calls/5 s in Seg 19) to return immediately on
    unchanged read-only views/samplers without redundant struct writes, IsBound, or PrepareForUsage calls.
  * Fast-path SetUniformBuffers (145,942 calls/5 s) & SetStorageBuffers by checking field equality before constructing
    DescriptorBufferInfo/BufferRef and hoisting SignalDirty out of the loop; make UpdateBuffer fetch _dummyBuffer lazily
    only on null buffer handles; align Set 0 streaming WrittenSetCache bypass threshold to 16 misses / 8,192 draws.

No physical iPhone visual, FPS, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path


def _replace_once(text: str, old: str, new: str, label: str) -> str:
    count = text.count(old)
    if count != 1:
        raise RuntimeError(
            f'adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath: {label}: expected 1 match, found {count}'
        )
    return text.replace(old, new, 1)


DSM = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetManager.cs'
SHADER_COLL = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
PLCE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
TBAC = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
VBS = 'src/Ryujinx.Graphics.Vulkan/VertexBufferState.cs'
PB = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
TS = 'src/Ryujinx.Graphics.Vulkan/TextureStorage.cs'
SAMPLER = 'src/Ryujinx.Graphics.Vulkan/SamplerHolder.cs'
BM = 'src/Ryujinx.Graphics.Vulkan/BufferManager.cs'
BH = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
DSU = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'

BASELINE = {
    DSM: 'cfc6d9b0791a0f7060f5d0525a82942b2d768c6ca84a2ee5c868227c4a105c8f',
    SHADER_COLL: 'ba1456cc6b157f2e842faacc3963b42ba11323b4e9a3acb0d6e8fa0057894cea',
    PLCE: 'd33faf6bb7cc1db4fd6b363d3861a9e079fb6102ac33c841af2c696a6a6b05aa',
    TBAC: 'bd765efe8a585151bd7e7be92557c3a23258a8a0e95ceddfed070f2278c48c7b',
    VBS: 'e02b8faa284b0c70ea15c338843e9e82245f8ebd2e235fa30f339627ac83e96f',
    PB: '110679384c53c088fa8e39e965814ae8be8035686098991c750b86081826e315',
    TS: '40a509628c945c67e95bb08660b5a733bf3a92e301891a2988474f1fd1e5822f',
    SAMPLER: 'b95244c57d1308ebb59726f142dd9073ae44295940e36b0eed4086babbddd76a',
    BM: 'd07b4f94948fb87a76572f0643575ab2316fffb2714cf934d419b0f6de8cf86f',
    BH: 'cc1990f0637eeb63af419315d2d8d4dfccc28f146edeaa3ee1dd431e315e5af8',
    DSU: '14a812834b8f3a45960c67bbed9408d9e51c512918727422b677a520308dc4e6',
}

# 1. DescriptorSetManager.cs: restore RolloverMaxSets (32 sets) for 1..128 descriptors
DSM_OLD = """            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown,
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
                    var pool = new DescriptorPoolHolder(api, _device, scaled, updateAfterBind, maxSets);"""

DSM_NEW = """            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown,
            // adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath): hot non-UAB layouts that already overflowed
            // their initial 8-set pool roll over to RolloverMaxSets (32 sets) across 1..128 descriptors, avoiding the
            // 2x MoltenVK pool-count and 16 KiB Apple Silicon VM page-alignment overhead seen with halved 16-set pools.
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
                    var pool = new DescriptorPoolHolder(api, _device, scaled, updateAfterBind, RolloverMaxSets);"""

# 2. ShaderCollection.cs: cap PersistentSetSlotCapacity (64/32) & tune streaming Set 0 bypass (16 misses / 8192 draws)
SC_WRITTEN_BYPASS_OLD = """            if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 32)
            {
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 4096;
                Array.Clear(cache.Sets);
                cache.Data = null;
                return;
            }"""

SC_WRITTEN_BYPASS_NEW = """            if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 16)
            {
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 8192;
                Array.Clear(cache.Sets);
                cache.Data = null;
                return;
            }"""

SC_PERSIST_BYPASS_SINGLE_OLD = """                if (setIndex == PipelineBase.UniformSetIndex)
                {
                    if (++cache.ConsecutiveMisses >= 16)
                    {
                        _plce.ReleasePersistentCache(cache);
                        cache.ConsecutiveMisses = 0;
                        cache.BypassRemaining = 4096;
                        return null;
                    }"""

SC_PERSIST_BYPASS_SINGLE_NEW = """                if (setIndex == PipelineBase.UniformSetIndex)
                {
                    if (++cache.ConsecutiveMisses >= 16)
                    {
                        _plce.ReleasePersistentCache(cache);
                        cache.ConsecutiveMisses = 0;
                        cache.BypassRemaining = 8192;
                        return null;
                    }"""

SC_PERSIST_BYPASS_MULTI_OLD = """            if (setIndex == PipelineBase.UniformSetIndex)
            {
                if (++cache.ConsecutiveMisses >= 16)
                {
                    _plce.ReleasePersistentCache(cache);
                    cache.ConsecutiveMisses = 0;
                    cache.BypassRemaining = 4096;
                    return null;
                }"""

SC_PERSIST_BYPASS_MULTI_NEW = """            if (setIndex == PipelineBase.UniformSetIndex)
            {
                if (++cache.ConsecutiveMisses >= 16)
                {
                    _plce.ReleasePersistentCache(cache);
                    cache.ConsecutiveMisses = 0;
                    cache.BypassRemaining = 8192;
                    return null;
                }"""

SC_CAP_OLD = """        private static int PersistentSetSlotCapacity(int setIndex, int length)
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
        }"""

SC_CAP_NEW = """        private static int PersistentSetSlotCapacity(int setIndex, int length)
        {
            // RewindBox (adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath): keep dynamic 4-slot SOH growth
            // while capping hot Set 1 (<= 32 slots) and Set 2/3 (<= 64 slots) so Metal descriptor pool buffer RAM
            // stays bounded across multi-zone open-world play without sacrificing 4-way material persistence.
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

                if (length <= 8192)
                {
                    return 2;
                }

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

            if (length <= 16384)
            {
                return 2;
            }

            return 1;
        }"""

# 3. PipelineLayoutCacheEntry.cs: trim Set 2/3 persistent caches at idleEpochs (not 2*idleEpochs) + 8192 bypass
PLCE_TRIM_OLD = """                            ShaderCollection.PersistentSetCache persistent = _persistentCaches[i];
                            int persistentIdleEpochs = persistent.SetIndex is PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex
                                ? (idleEpochs <= 25 ? idleEpochs : idleEpochs * 2)
                                : idleEpochs;
                            bool staleUniform = persistent.SetIndex == PipelineBase.UniformSetIndex &&
                                epoch - persistent.LastHitEpoch >= idleEpochs;
                            if (idle || epoch - persistent.LastUseEpoch >= persistentIdleEpochs || staleUniform)
                            {
                                int freed = persistent.ReleaseAll();
                                if (freed > 0 || idle)
                                {
                                    if (staleUniform && !idle)
                                    {
                                        persistent.ConsecutiveMisses = 0;
                                        persistent.BypassRemaining = 4096;
                                        persistent.ClearProbeHashes();
                                    }"""

PLCE_TRIM_NEW = """                            ShaderCollection.PersistentSetCache persistent = _persistentCaches[i];
                            bool staleUniform = persistent.SetIndex == PipelineBase.UniformSetIndex &&
                                epoch - persistent.LastHitEpoch >= idleEpochs;
                            if (idle || epoch - persistent.LastUseEpoch >= idleEpochs || staleUniform)
                            {
                                int freed = persistent.ReleaseAll();
                                if (freed > 0 || idle)
                                {
                                    if (staleUniform && !idle)
                                    {
                                        persistent.ConsecutiveMisses = 0;
                                        persistent.BypassRemaining = 8192;
                                        persistent.ClearProbeHashes();
                                    }"""

# 4. TextureBindingsArrayCache.cs: stop 2-6 s LRU eviction churn with explicit 1024-entry RAM cap
TBAC_CONST_OLD = """        /// <summary>
        /// Minimum timestamp delta until texture array can be removed from the cache.
        /// </summary>
        private const int MinDeltaForRemoval = 20000;"""

TBAC_CONST_NEW = """        /// <summary>
        /// Minimum timestamp delta until texture array can be removed from the cache.
        /// RewindBox (adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath): hold active open-world buffer-backed
        /// material arrays across camera pans (120,000 touches) while bounding LRU size strictly to MaxLruEntries.
        /// </summary>
        private const int MinDeltaForRemoval = 120000;
        private const int MaxLruEntries = 1024;"""

TBAC_LRU_OLD = """            while (nextNode != null && _currentTimestamp - nextNode.Value.CacheTimestamp >= MinDeltaForRemoval)"""

TBAC_LRU_NEW = """            while (nextNode != null && (_lruCache.Count > MaxLruEntries || _currentTimestamp - nextNode.Value.CacheTimestamp >= MinDeltaForRemoval))"""

# 5. VertexBufferState.cs: return bool strideChanged from BindVertexBuffer
VBS_BIND_OLD = """        public void BindVertexBuffer(VulkanRenderer gd, CommandBufferScoped cbs, uint binding, ref PipelineState state, VertexBufferUpdater updater)
        {
            Auto<DisposableBuffer> autoBuffer = _buffer;

            if (_handle != BufferHandle.Null)
            {
                // May need to restride the vertex buffer.
                //
                // Fix divide by zero when recovering from missed draw (Oct. 16 2024)
                // (fixes crash in 'Baldo: The Guardian Owls' opening cutscene)
                if (gd.NeedsVertexBufferAlignment(AttributeScalarAlignment, out int alignment) && alignment != 0 && (_stride % alignment) != 0)
                {
                    autoBuffer = gd.BufferManager.GetAlignedVertexBuffer(cbs, _handle, _offset, _size, _stride, alignment);

                    if (autoBuffer != null)
                    {
                        int stride = (_stride + (alignment - 1)) & -alignment;
                        int newSize = (_size / _stride) * stride;

                        Buffer buffer = autoBuffer.Get(cbs, 0, newSize).Value;

                        updater.BindVertexBuffer(cbs, binding, buffer, 0, (ulong)newSize, (ulong)stride);

                        _buffer = autoBuffer;

                        state.Internal.VertexBindingDescriptions[DescriptorIndex].Stride = (uint)stride;
                    }

                    return;
                }

                autoBuffer = gd.BufferManager.GetBuffer(cbs.CommandBuffer, _handle, false, out int size);

                // The original stride must be reapplied in case it was rewritten.
                state.Internal.VertexBindingDescriptions[DescriptorIndex].Stride = (uint)_stride;

                if (_offset >= size)
                {
                    autoBuffer = null;
                }
            }

            if (autoBuffer != null)
            {
                int offset = _offset;
                bool mirrorable = _size <= VertexBufferMaxMirrorable;
                Buffer buffer = mirrorable ? autoBuffer.GetMirrorable(cbs, ref offset, _size, out _).Value : autoBuffer.Get(cbs, offset, _size).Value;

                updater.BindVertexBuffer(cbs, binding, buffer, (ulong)offset, (ulong)_size, (ulong)_stride);
            }
        }"""

VBS_BIND_NEW = """        public bool BindVertexBuffer(VulkanRenderer gd, CommandBufferScoped cbs, uint binding, ref PipelineState state, VertexBufferUpdater updater)
        {
            Auto<DisposableBuffer> autoBuffer = _buffer;
            bool strideChanged = false;

            if (_handle != BufferHandle.Null)
            {
                // May need to restride the vertex buffer.
                //
                // Fix divide by zero when recovering from missed draw (Oct. 16 2024)
                // (fixes crash in 'Baldo: The Guardian Owls' opening cutscene)
                if (gd.NeedsVertexBufferAlignment(AttributeScalarAlignment, out int alignment) && alignment != 0 && (_stride % alignment) != 0)
                {
                    autoBuffer = gd.BufferManager.GetAlignedVertexBuffer(cbs, _handle, _offset, _size, _stride, alignment);

                    if (autoBuffer != null)
                    {
                        int stride = (_stride + (alignment - 1)) & -alignment;
                        int newSize = (_size / _stride) * stride;

                        Buffer buffer = autoBuffer.Get(cbs, 0, newSize).Value;

                        updater.BindVertexBuffer(cbs, binding, buffer, 0, (ulong)newSize, (ulong)stride);

                        _buffer = autoBuffer;

                        ref VertexInputBindingDescription bindingDesc = ref state.Internal.VertexBindingDescriptions[DescriptorIndex];
                        strideChanged = bindingDesc.Stride != (uint)stride;
                        bindingDesc.Stride = (uint)stride;
                    }

                    return strideChanged;
                }

                autoBuffer = gd.BufferManager.GetBuffer(cbs.CommandBuffer, _handle, false, out int size);

                // The original stride must be reapplied in case it was rewritten.
                ref VertexInputBindingDescription origBindingDesc = ref state.Internal.VertexBindingDescriptions[DescriptorIndex];
                strideChanged = origBindingDesc.Stride != (uint)_stride;
                origBindingDesc.Stride = (uint)_stride;

                if (_offset >= size)
                {
                    autoBuffer = null;
                }
            }

            if (autoBuffer != null)
            {
                int offset = _offset;
                bool mirrorable = _size <= VertexBufferMaxMirrorable;
                Buffer buffer = mirrorable ? autoBuffer.GetMirrorable(cbs, ref offset, _size, out _).Value : autoBuffer.Get(cbs, offset, _size).Value;

                updater.BindVertexBuffer(cbs, binding, buffer, (ulong)offset, (ulong)_size, (ulong)_stride);
            }

            return strideChanged;
        }"""

# 6. PipelineBase.cs: SetRenderTargetColorMasks, SetVertexAttribs, SetVertexBuffers, Draw VB flush
PB_COLOR_MASK_OLD = """        public void SetRenderTargetColorMasks(ReadOnlySpan<uint> componentMask)
        {
            int count = Math.Min(Constants.MaxRenderTargets, componentMask.Length);
            int writtenAttachments = 0;
            
            Span<PipelineColorBlendAttachmentState> colorBlendAttachmentStateSpan = _newState.Internal.ColorBlendAttachmentState.AsSpan();

            for (int i = 0; i < count; i++)
            {
                ref PipelineColorBlendAttachmentState vkBlend = ref colorBlendAttachmentStateSpan[i];
                ColorComponentFlags newMask = (ColorComponentFlags)componentMask[i];

                // When color write mask is 0, remove all blend state to help the pipeline cache.
                // Restore it when the mask becomes non-zero.
                if (vkBlend.ColorWriteMask != newMask)
                {
                    if (newMask == 0)
                    {
                        _storedBlend[i] = vkBlend;

                        vkBlend = new PipelineColorBlendAttachmentState();
                    }
                    else if (vkBlend.ColorWriteMask == 0)
                    {
                        vkBlend = _storedBlend[i];
                    }
                }

                vkBlend.ColorWriteMask = newMask;

                if (componentMask[i] != 0)
                {
                    writtenAttachments++;
                }
            }

            if (_framebufferUsingColorWriteMask)
            {
                SetRenderTargetsInternal(_preMaskColors, _preMaskDepthStencil, true);
            }
            else
            {
                SignalStateChange();

                if (writtenAttachments != _writtenAttachmentCount)
                {
                    SignalAttachmentChange();
                    _writtenAttachmentCount = writtenAttachments;
                }
            }
        }"""

PB_COLOR_MASK_NEW = """        public void SetRenderTargetColorMasks(ReadOnlySpan<uint> componentMask)
        {
            int count = Math.Min(Constants.MaxRenderTargets, componentMask.Length);
            int writtenAttachments = 0;
            bool maskChanged = false;
            
            Span<PipelineColorBlendAttachmentState> colorBlendAttachmentStateSpan = _newState.Internal.ColorBlendAttachmentState.AsSpan();

            for (int i = 0; i < count; i++)
            {
                ref PipelineColorBlendAttachmentState vkBlend = ref colorBlendAttachmentStateSpan[i];
                ColorComponentFlags newMask = (ColorComponentFlags)componentMask[i];

                // When color write mask is 0, remove all blend state to help the pipeline cache.
                // Restore it when the mask becomes non-zero.
                if (vkBlend.ColorWriteMask != newMask)
                {
                    maskChanged = true;

                    if (newMask == 0)
                    {
                        _storedBlend[i] = vkBlend;

                        vkBlend = new PipelineColorBlendAttachmentState();
                    }
                    else if (vkBlend.ColorWriteMask == 0)
                    {
                        vkBlend = _storedBlend[i];
                    }

                    vkBlend.ColorWriteMask = newMask;
                }

                if (componentMask[i] != 0)
                {
                    writtenAttachments++;
                }
            }

            if (_framebufferUsingColorWriteMask)
            {
                if (maskChanged)
                {
                    SetRenderTargetsInternal(_preMaskColors, _preMaskDepthStencil, true);
                }
            }
            else
            {
                if (maskChanged)
                {
                    SignalGraphicsStateChange();
                }

                if (writtenAttachments != _writtenAttachmentCount)
                {
                    SignalAttachmentChange();
                    _writtenAttachmentCount = writtenAttachments;
                }
            }
        }"""

PB_VB_OLD = """            _newState.VertexAttributeDescriptionsCount = (uint)count;
            if (!Gd.IsMoltenVk || changed || _vertexBuffersDirty != 0)
            {
                SignalStateChange();
            }
        }

        public void SetVertexBuffers(ReadOnlySpan<VertexBufferDescriptor> vertexBuffers)
        {
            int count = Math.Min(Constants.MaxVertexBuffers, vertexBuffers.Length);

            bool pipelineChanged = !Gd.IsMoltenVk || !EncodingPolicy.IncrementalArrayDescriptors || _vertexBuffersDirty != 0;
            VertexInputBindingDescription dummy = _newState.Internal.VertexBindingDescriptions[0];
            pipelineChanged |= dummy.Binding != 0 || dummy.Stride != 0 || dummy.InputRate != VertexInputRate.Vertex;
            _newState.Internal.VertexBindingDescriptions[0] = new VertexInputBindingDescription(0, 0, VertexInputRate.Vertex);

            int validCount = 1;
            ulong vertexHandleKept = 0; // RewindBox (adapt_vertex_handle_rebind): slots recorded by this call

            // RewindBox (adapt_vertex_handle_rebind): a slot this call leaves unbound (null handle, beyond the count) loses
            // its record first, so no Rebind during the loop (an aligned binding through Get) marks its stale state, which
            // the draw-time loop would then bind.
            if (_vertexHandleRecorded != 0)
            {
                ulong vertexHandleSent = 0;

                for (int i = 0; i < count; i++)
                {
                    if (vertexBuffers[i].Buffer.Handle != BufferHandle.Null)
                    {
                        vertexHandleSent |= 1UL << (i + 1);
                    }
                }

                ClearVertexHandleRecords(_vertexHandleRecorded & ~vertexHandleSent);
                _vertexHandleRecorded &= vertexHandleSent;
            }

            BufferHandle lastHandle = default;
            Auto<DisposableBuffer> lastBuffer = null;
            
            Span<VertexInputBindingDescription> vertexBindingDescriptionsSpan = _newState.Internal.VertexBindingDescriptions.AsSpan();

            for (int i = 0; i < count; i++)
            {
                VertexBufferDescriptor vertexBuffer = vertexBuffers[i];

                // TODO: Support divisor > 1
                VertexInputRate inputRate = vertexBuffer.Divisor != 0 ? VertexInputRate.Instance : VertexInputRate.Vertex;

                if (vertexBuffer.Buffer.Handle != BufferHandle.Null)
                {
                    Auto<DisposableBuffer> vb = (vertexBuffer.Buffer.Handle == lastHandle) ? lastBuffer :
                        Gd.BufferManager.GetBuffer(CommandBuffer, vertexBuffer.Buffer.Handle, false);

                    lastHandle = vertexBuffer.Buffer.Handle;
                    lastBuffer = vb;

                    if (vb != null)
                    {
                        int binding = i + 1;
                        int descriptorIndex = validCount++;
                        _boundVertexBuffersMask |= 1UL << binding;

                        ref VertexInputBindingDescription description = ref vertexBindingDescriptionsSpan[descriptorIndex];
                        pipelineChanged |= description.Binding != (uint)binding ||
                            description.Stride != (uint)vertexBuffer.Stride || description.InputRate != inputRate;
                        description = new VertexInputBindingDescription(
                            (uint)binding,
                            (uint)vertexBuffer.Stride,
                            inputRate);

                        int vbSize = vertexBuffer.Buffer.Size;

                        if (Gd.Vendor == Vendor.Amd && !Gd.IsMoltenVk && vertexBuffer.Stride > 0)
                        {
                            // AMD has a bug where if offset + stride * count is greater than
                            // the size, then the last attribute will have the wrong value.
                            // As a workaround, simply use the full buffer size.
                            int remainder = vbSize % vertexBuffer.Stride;
                            if (remainder != 0)
                            {
                                vbSize += vertexBuffer.Stride - remainder;
                            }
                        }

                        ref VertexBufferState buffer = ref _vertexBuffers[binding];
                        int oldScalarAlign = buffer.AttributeScalarAlignment;

                        // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): MoltenVK reports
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
                        }"""

PB_VB_NEW = """            _newState.VertexAttributeDescriptionsCount = (uint)count;
            if (!Gd.IsMoltenVk || changed)
            {
                SignalGraphicsStateChange();
            }
        }

        public void SetVertexBuffers(ReadOnlySpan<VertexBufferDescriptor> vertexBuffers)
        {
            int count = Math.Min(Constants.MaxVertexBuffers, vertexBuffers.Length);

            // RewindBox (adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath): only mark graphics pipeline state
            // dirty when VertexBindingDescriptions actually change (BindVertexBuffer reports any unaligned restride).
            bool pipelineChanged = !Gd.IsMoltenVk || !EncodingPolicy.IncrementalArrayDescriptors;
            VertexInputBindingDescription dummy = _newState.Internal.VertexBindingDescriptions[0];
            pipelineChanged |= dummy.Binding != 0 || dummy.Stride != 0 || dummy.InputRate != VertexInputRate.Vertex;
            _newState.Internal.VertexBindingDescriptions[0] = new VertexInputBindingDescription(0, 0, VertexInputRate.Vertex);

            int validCount = 1;
            ulong vertexHandleKept = 0; // RewindBox (adapt_vertex_handle_rebind): slots recorded by this call

            // RewindBox (adapt_vertex_handle_rebind): a slot this call leaves unbound (null handle, beyond the count) loses
            // its record first, so no Rebind during the loop (an aligned binding through Get) marks its stale state, which
            // the draw-time loop would then bind.
            if (_vertexHandleRecorded != 0)
            {
                ulong vertexHandleSent = 0;

                for (int i = 0; i < count; i++)
                {
                    if (vertexBuffers[i].Buffer.Handle != BufferHandle.Null)
                    {
                        vertexHandleSent |= 1UL << (i + 1);
                    }
                }

                ClearVertexHandleRecords(_vertexHandleRecorded & ~vertexHandleSent);
                _vertexHandleRecorded &= vertexHandleSent;
            }

            BufferHandle lastHandle = default;
            Auto<DisposableBuffer> lastBuffer = null;
            bool isAmdHack = Gd.Vendor == Vendor.Amd && !Gd.IsMoltenVk;
            int alignedStrideDivisor = Math.Max((int)Gd.Capabilities.VertexBufferAlignment, FormatExtensions.MaxBufferFormatScalarSize);
            
            Span<VertexInputBindingDescription> vertexBindingDescriptionsSpan = _newState.Internal.VertexBindingDescriptions.AsSpan();

            for (int i = 0; i < count; i++)
            {
                VertexBufferDescriptor vertexBuffer = vertexBuffers[i];

                // TODO: Support divisor > 1
                VertexInputRate inputRate = vertexBuffer.Divisor != 0 ? VertexInputRate.Instance : VertexInputRate.Vertex;

                if (vertexBuffer.Buffer.Handle != BufferHandle.Null)
                {
                    Auto<DisposableBuffer> vb = (vertexBuffer.Buffer.Handle == lastHandle) ? lastBuffer :
                        Gd.BufferManager.GetBuffer(CommandBuffer, vertexBuffer.Buffer.Handle, false);

                    lastHandle = vertexBuffer.Buffer.Handle;
                    lastBuffer = vb;

                    if (vb != null)
                    {
                        int binding = i + 1;
                        int descriptorIndex = validCount++;
                        _boundVertexBuffersMask |= 1UL << binding;

                        ref VertexInputBindingDescription description = ref vertexBindingDescriptionsSpan[descriptorIndex];
                        pipelineChanged |= description.Binding != (uint)binding ||
                            description.Stride != (uint)vertexBuffer.Stride || description.InputRate != inputRate;
                        description = new VertexInputBindingDescription(
                            (uint)binding,
                            (uint)vertexBuffer.Stride,
                            inputRate);

                        int vbSize = vertexBuffer.Buffer.Size;

                        if (isAmdHack && vertexBuffer.Stride > 0)
                        {
                            // AMD has a bug where if offset + stride * count is greater than
                            // the size, then the last attribute will have the wrong value.
                            // As a workaround, simply use the full buffer size.
                            int remainder = vbSize % vertexBuffer.Stride;
                            if (remainder != 0)
                            {
                                vbSize += vertexBuffer.Stride - remainder;
                            }
                        }

                        ref VertexBufferState buffer = ref _vertexBuffers[binding];
                        int oldScalarAlign = buffer.AttributeScalarAlignment;

                        // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): MoltenVK reports
                        // VertexBufferAlignment == 4, which previously excluded 100% of aligned VBs from this fast
                        // path. Any stride divisible by max(VertexBufferAlignment, MaxBufferFormatScalarSize) never
                        // requires restriding in NeedsVertexBufferAlignment.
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

                                if (buffer.BindVertexBuffer(Gd, Cbs, (uint)binding, ref _newState, _vertexBufferUpdater))
                                {
                                    pipelineChanged = true;
                                }

                                _vertexBuffersDirty &= ~bindingBit;
                            }
                        }"""

PB_VB_END_OLD = """            pipelineChanged |= _newState.VertexBindingDescriptionsCount != (uint)validCount;
            _newState.VertexBindingDescriptionsCount = (uint)validCount;
            if (pipelineChanged)
            {
                SignalStateChange();
            }"""

PB_VB_END_NEW = """            pipelineChanged |= _newState.VertexBindingDescriptionsCount != (uint)validCount;
            _newState.VertexBindingDescriptionsCount = (uint)validCount;
            if (pipelineChanged)
            {
                SignalGraphicsStateChange();
            }"""

PB_DRAW_VB1_OLD = """            if (_vertexBuffersDirty != 0)
            {
                while (_vertexBuffersDirty != 0)
                {
                    int i = BitOperations.TrailingZeroCount(_vertexBuffersDirty);

                    _vertexBuffers[i].BindVertexBuffer(Gd, Cbs, (uint)i, ref _newState, _vertexBufferUpdater);

                    _vertexBuffersDirty &= ~(1UL << i);
                }

                _vertexBufferUpdater.Commit(Cbs);
            }"""

PB_DRAW_VB1_NEW = """            if (_vertexBuffersDirty != 0)
            {
                while (_vertexBuffersDirty != 0)
                {
                    int i = BitOperations.TrailingZeroCount(_vertexBuffersDirty);

                    if (_vertexBuffers[i].BindVertexBuffer(Gd, Cbs, (uint)i, ref _newState, _vertexBufferUpdater))
                    {
                        SignalGraphicsStateChange();
                    }

                    _vertexBuffersDirty &= ~(1UL << i);
                }

                _vertexBufferUpdater.Commit(Cbs);
            }"""

PB_DRAW_VB2_OLD = """                if (_vertexBuffersDirty != 0)
                {
                    while (_vertexBuffersDirty != 0)
                    {
                        int i = BitOperations.TrailingZeroCount(_vertexBuffersDirty);
                        _vertexBuffers[i].BindVertexBuffer(Gd, Cbs, (uint)i, ref _newState, _vertexBufferUpdater);
                        _vertexBuffersDirty &= ~(1UL << i);
                    }"""

PB_DRAW_VB2_NEW = """                if (_vertexBuffersDirty != 0)
                {
                    while (_vertexBuffersDirty != 0)
                    {
                        int i = BitOperations.TrailingZeroCount(_vertexBuffersDirty);
                        if (_vertexBuffers[i].BindVertexBuffer(Gd, Cbs, (uint)i, ref _newState, _vertexBufferUpdater))
                        {
                            SignalGraphicsStateChange();
                        }

                        _vertexBuffersDirty &= ~(1UL << i);
                    }"""

# 7. TextureStorage.cs: single combined TryFastShaderReadNoHazard helper
TS_FAST_OLD = """        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void QueueWriteToReadBarrier(CommandBufferScoped cbs, AccessFlags dstAccessFlags, PipelineStageFlags dstStageFlags)
        {
            _lastReadAccess |= dstAccessFlags;
            _lastReadStage |= dstStageFlags;

            if (_lastModificationAccess != AccessFlags.None ||
                (_readCoverageAccess != AccessFlags.None && (dstStageFlags & ~_readCoveredStages) != 0))
            {
                QueueWriteToReadBarrierSlow(cbs, dstAccessFlags, dstStageFlags);
            }
        }"""

TS_FAST_NEW = """        // RewindBox (adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath): single combined fast path for
        // static read-only textures with no pending modification, stage coverage debt, or active RT binding.
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        internal bool TryFastShaderReadNoHazard(PipelineStageFlags dstStageFlags)
        {
            if ((_lastModificationAccess | _readCoverageAccess) == AccessFlags.None && _bindCount == 0)
            {
                _lastReadAccess |= AccessFlags.ShaderReadBit;
                _lastReadStage |= dstStageFlags;
                return true;
            }

            return false;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void QueueWriteToReadBarrier(CommandBufferScoped cbs, AccessFlags dstAccessFlags, PipelineStageFlags dstStageFlags)
        {
            _lastReadAccess |= dstAccessFlags;
            _lastReadStage |= dstStageFlags;

            if (_lastModificationAccess != AccessFlags.None ||
                (_readCoverageAccess != AccessFlags.None && (dstStageFlags & ~_readCoveredStages) != 0))
            {
                QueueWriteToReadBarrierSlow(cbs, dstAccessFlags, dstStageFlags);
            }
        }"""

# 8. SamplerHolder.cs: AggressiveInlining on GetSampler
SAMPLER_OLD = """        public Auto<DisposableSampler> GetSampler()
        {
            return _sampler;
        }"""

SAMPLER_NEW = """        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        public Auto<DisposableSampler> GetSampler()
        {
            return _sampler;
        }"""

# 9. BufferManager.cs: AggressiveInlining on GetBuffer and TryGetBuffer
BM_GET_OLD = """        public Auto<DisposableBuffer> GetBuffer(CommandBuffer commandBuffer, BufferHandle handle, bool isWrite, bool isSSBO = false)
        {
            if (TryGetBuffer(handle, out BufferHolder holder))
            {
                return holder.GetBuffer(commandBuffer, isWrite, isSSBO);
            }

            return null;
        }

        public Auto<DisposableBuffer> GetBuffer(CommandBuffer commandBuffer, BufferHandle handle, int offset, int size, bool isWrite)
        {
            if (TryGetBuffer(handle, out BufferHolder holder))
            {
                return holder.GetBuffer(commandBuffer, offset, size, isWrite);
            }

            return null;
        }"""

BM_GET_NEW = """        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public Auto<DisposableBuffer> GetBuffer(CommandBuffer commandBuffer, BufferHandle handle, bool isWrite, bool isSSBO = false)
        {
            if (TryGetBuffer(handle, out BufferHolder holder))
            {
                return holder.GetBuffer(commandBuffer, isWrite, isSSBO);
            }

            return null;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public Auto<DisposableBuffer> GetBuffer(CommandBuffer commandBuffer, BufferHandle handle, int offset, int size, bool isWrite)
        {
            if (TryGetBuffer(handle, out BufferHolder holder))
            {
                return holder.GetBuffer(commandBuffer, offset, size, isWrite);
            }

            return null;
        }"""

BM_TRY_OLD = """        private bool TryGetBuffer(BufferHandle handle, out BufferHolder holder)
        {
            return _buffers.TryGetValue((int)Unsafe.As<BufferHandle, ulong>(ref handle), out holder);
        }"""

BM_TRY_NEW = """        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private bool TryGetBuffer(BufferHandle handle, out BufferHolder holder)
        {
            return _buffers.TryGetValue((int)Unsafe.As<BufferHandle, ulong>(ref handle), out holder);
        }"""

# 10. BufferHolder.cs: AggressiveInlining on GetBuffer overloads
BH_GET_OLD = """        public Auto<DisposableBuffer> GetBuffer()
        {
            return _buffer;
        }

        public Auto<DisposableBuffer> GetBuffer(CommandBuffer commandBuffer, bool isWrite = false, bool isSSBO = false)
        {
            if (isWrite)
            {
                SignalWrite(0, Size);
            }

            return _buffer;
        }

        public Auto<DisposableBuffer> GetBuffer(CommandBuffer commandBuffer, int offset, int size, bool isWrite = false)
        {
            if (isWrite)
            {
                SignalWrite(offset, size);
            }

            return _buffer;
        }"""

BH_GET_NEW = """        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public Auto<DisposableBuffer> GetBuffer()
        {
            return _buffer;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public Auto<DisposableBuffer> GetBuffer(CommandBuffer commandBuffer, bool isWrite = false, bool isSSBO = false)
        {
            if (isWrite)
            {
                SignalWrite(0, Size);
            }

            return _buffer;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public Auto<DisposableBuffer> GetBuffer(CommandBuffer commandBuffer, int offset, int size, bool isWrite = false)
        {
            if (isWrite)
            {
                SignalWrite(offset, size);
            }

            return _buffer;
        }"""

# 11. DescriptorSetUpdater.cs: SetStorageBuffers, SetTextureAndSampler, SetUniformBuffers, lazy _dummyBuffer UpdateBuffer
DSU_SSBO_OLD = """        public void SetStorageBuffers(CommandBuffer commandBuffer, ReadOnlySpan<BufferAssignment> buffers)
        {
            BufferHandle lastReadHandle = BufferHandle.Null;
            Auto<DisposableBuffer> lastReadVkBuffer = null;

            for (int i = 0; i < buffers.Length; i++)
            {
                var assignment = buffers[i];
                var buffer = assignment.Range;
                int index = assignment.Binding;

                Auto<DisposableBuffer> vkBuffer;
                if (buffer.Handle == BufferHandle.Null)
                {
                    vkBuffer = null;
                }
                else if (!buffer.Write && buffer.Handle == lastReadHandle)
                {
                    vkBuffer = lastReadVkBuffer;
                }
                else
                {
                    vkBuffer = _gd.BufferManager.GetBuffer(commandBuffer, buffer.Handle, buffer.Write, isSSBO: true);
                    if (!buffer.Write)
                    {
                        lastReadHandle = buffer.Handle;
                        lastReadVkBuffer = vkBuffer;
                    }
                }

                ref BufferRef currentBufferRef = ref _storageBufferRefs[index];

                DescriptorBufferInfo info = new()
                {
                    Offset = (ulong)buffer.Offset,
                    Range = (ulong)buffer.Size,
                };

                var newRef = new BufferRef(vkBuffer, ref buffer);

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
            }
        }"""

DSU_SSBO_NEW = """        public void SetStorageBuffers(CommandBuffer commandBuffer, ReadOnlySpan<BufferAssignment> buffers)
        {
            BufferHandle lastReadHandle = BufferHandle.Null;
            Auto<DisposableBuffer> lastReadVkBuffer = null;
            bool anyChanged = false;

            for (int i = 0; i < buffers.Length; i++)
            {
                var assignment = buffers[i];
                var buffer = assignment.Range;
                int index = assignment.Binding;

                Auto<DisposableBuffer> vkBuffer;
                if (buffer.Handle == BufferHandle.Null)
                {
                    vkBuffer = null;
                }
                else if (!buffer.Write && buffer.Handle == lastReadHandle)
                {
                    vkBuffer = lastReadVkBuffer;
                }
                else
                {
                    vkBuffer = _gd.BufferManager.GetBuffer(commandBuffer, buffer.Handle, buffer.Write, isSSBO: true);
                    if (!buffer.Write)
                    {
                        lastReadHandle = buffer.Handle;
                        lastReadVkBuffer = vkBuffer;
                    }
                }

                ref BufferRef currentBufferRef = ref _storageBufferRefs[index];
                ref DescriptorBufferInfo currentInfo = ref _storageBuffers[index];
                ulong range = (ulong)buffer.Size;

                if (!ReferenceEquals(currentBufferRef.Buffer, vkBuffer) ||
                    currentBufferRef.Offset != buffer.Offset ||
                    currentBufferRef.Write != buffer.Write ||
                    currentInfo.Range != range)
                {
                    _storageSet.Clear(index);

                    currentInfo = new DescriptorBufferInfo
                    {
                        Offset = (ulong)buffer.Offset,
                        Range = range,
                    };
                    currentBufferRef = new BufferRef(vkBuffer, ref buffer);
                    MarkStorageDirty(index);
                    anyChanged = true;
                }
            }

            if (anyChanged)
            {
                SignalDirty(DirtyFlags.Storage);
            }
            else if (buffers.IsEmpty)
            {
                _dirtyStorageLo = ulong.MaxValue;
                _dirtyStorageHi = ulong.MaxValue;
                SignalDirty(DirtyFlags.Storage);
            }
        }"""

DSU_TEX_OLD = """            else if (texture is TextureView view)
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

                    bool descriptorChanged = !ReferenceEquals(iRef.ImageView, imageView) ||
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
            }"""

DSU_TEX_NEW = """            else if (texture is TextureView view)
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
                    }

                    iRef = new TextureRef(stage, view, imageView, samplerAuto);
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                        _bufferTextureVersions[binding] = 0;
                    }
                }
            }"""

DSU_UBO_OLD = """        public void SetUniformBuffers(CommandBuffer commandBuffer, ReadOnlySpan<BufferAssignment> buffers)
        {
            // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync): multiple uniform bindings
            // within one call typically slice the same GPU constant mega-buffer; cache the last read-only handle.
            BufferHandle lastHandle = BufferHandle.Null;
            Auto<DisposableBuffer> lastVkBuffer = null;

            for (int i = 0; i < buffers.Length; i++)
            {
                var assignment = buffers[i];
                var buffer = assignment.Range;
                int index = assignment.Binding;

                Auto<DisposableBuffer> vkBuffer;
                if (buffer.Handle == BufferHandle.Null)
                {
                    vkBuffer = null;
                }
                else if (buffer.Handle == lastHandle)
                {
                    vkBuffer = lastVkBuffer;
                }
                else
                {
                    vkBuffer = _gd.BufferManager.GetBuffer(commandBuffer, buffer.Handle, false);
                    lastHandle = buffer.Handle;
                    lastVkBuffer = vkBuffer;
                }

                ref BufferRef currentBufferRef = ref _uniformBufferRefs[index];

                DescriptorBufferInfo info = new()
                {
                    Offset = (ulong)buffer.Offset,
                    Range = (ulong)buffer.Size,
                };

                BufferRef newRef = new(vkBuffer, ref buffer);

                ref DescriptorBufferInfo currentInfo = ref _uniformBuffers[index];

                if (!currentBufferRef.Equals(newRef) || currentInfo.Range != info.Range)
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
            }
        }"""

DSU_UBO_NEW = """        public void SetUniformBuffers(CommandBuffer commandBuffer, ReadOnlySpan<BufferAssignment> buffers)
        {
            // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync,
            // adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath): cache the last read-only handle, compare
            // binding fields before constructing structs, and signal DirtyFlags.Uniform once per call.
            BufferHandle lastHandle = BufferHandle.Null;
            Auto<DisposableBuffer> lastVkBuffer = null;
            bool anyChanged = false;

            for (int i = 0; i < buffers.Length; i++)
            {
                var assignment = buffers[i];
                var buffer = assignment.Range;
                int index = assignment.Binding;

                Auto<DisposableBuffer> vkBuffer;
                if (buffer.Handle == BufferHandle.Null)
                {
                    vkBuffer = null;
                }
                else if (buffer.Handle == lastHandle)
                {
                    vkBuffer = lastVkBuffer;
                }
                else
                {
                    vkBuffer = _gd.BufferManager.GetBuffer(commandBuffer, buffer.Handle, false);
                    lastHandle = buffer.Handle;
                    lastVkBuffer = vkBuffer;
                }

                ref BufferRef currentBufferRef = ref _uniformBufferRefs[index];
                ref DescriptorBufferInfo currentInfo = ref _uniformBuffers[index];
                ulong range = (ulong)buffer.Size;

                if (!ReferenceEquals(currentBufferRef.Buffer, vkBuffer) ||
                    currentBufferRef.Offset != buffer.Offset ||
                    currentBufferRef.Write != buffer.Write ||
                    currentInfo.Range != range)
                {
                    _uniformSet.Clear(index);
                    _uniformSetPd[index] = 0;

                    currentInfo = new DescriptorBufferInfo
                    {
                        Offset = (ulong)buffer.Offset,
                        Range = range,
                    };
                    currentBufferRef = new BufferRef(vkBuffer, ref buffer);
                    MarkUniformDirty(index);
                    anyChanged = true;
                }
            }

            if (anyChanged)
            {
                SignalDirty(DirtyFlags.Uniform);
            }
            else if (buffers.IsEmpty)
            {
                _dirtyUniformLo = ulong.MaxValue;
                _dirtyUniformHi = ulong.MaxValue;
                SignalDirty(DirtyFlags.Uniform);
            }
        }"""

DSU_UB_DEF_OLD = """        private static bool UpdateBuffer(
            CommandBufferScoped cbs,
            ref DescriptorBufferInfo info,
            ref BufferRef buffer,
            Auto<DisposableBuffer> dummyBuffer,
            bool mirrorable)
        {
            int offset = buffer.Offset;
            bool mirrored = false;

            if (mirrorable)
            {
                info.Buffer = buffer.Buffer?.GetMirrorable(cbs, ref offset, (int)info.Range, out mirrored).Value ?? default;
            }
            else
            {
                info.Buffer = buffer.Buffer?.Get(cbs, offset, (int)info.Range, buffer.Write).Value ?? default;
            }

            info.Offset = (ulong)offset;

            // The spec requires that buffers with null handle have offset as 0 and range as VK_WHOLE_SIZE.
            if (info.Buffer.Handle == 0)
            {
                info.Buffer = dummyBuffer?.Get(cbs).Value ?? default;
                info.Offset = 0;
                info.Range = Vk.WholeSize;
            }

            return mirrored;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void UpdateAndBind(CommandBufferScoped cbs, ShaderCollection program, int setIndex, PipelineBindPoint pbp)
        {
            var bindingSegments = program.BindingSegments[setIndex];

            if (bindingSegments.Length == 0)
            {
                return;
            }

            var dummyBuffer = _dummyBuffer?.GetBuffer();"""

DSU_UB_DEF_NEW = """        private bool UpdateBuffer(
            CommandBufferScoped cbs,
            ref DescriptorBufferInfo info,
            ref BufferRef buffer,
            bool mirrorable)
        {
            int offset = buffer.Offset;
            bool mirrored = false;

            if (mirrorable)
            {
                info.Buffer = buffer.Buffer?.GetMirrorable(cbs, ref offset, (int)info.Range, out mirrored).Value ?? default;
            }
            else
            {
                info.Buffer = buffer.Buffer?.Get(cbs, offset, (int)info.Range, buffer.Write).Value ?? default;
            }

            info.Offset = (ulong)offset;

            // The spec requires that buffers with null handle have offset as 0 and range as VK_WHOLE_SIZE.
            if (info.Buffer.Handle == 0)
            {
                info.Buffer = _dummyBuffer?.GetBuffer().Get(cbs).Value ?? default;
                info.Offset = 0;
                info.Range = Vk.WholeSize;
            }

            return mirrored;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void UpdateAndBind(CommandBufferScoped cbs, ShaderCollection program, int setIndex, PipelineBindPoint pbp)
        {
            var bindingSegments = program.BindingSegments[setIndex];

            if (bindingSegments.Length == 0)
            {
                return;
            }"""

DSU_UB_DIRECT1_OLD = """                            bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, dummyBuffer, true);

                            _uniformMirrored.Set(index, mirrored);
                        }
                    }

                    Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);"""

DSU_UB_DIRECT1_NEW = """                            bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, true);

                            _uniformMirrored.Set(index, mirrored);
                        }
                    }

                    Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);"""

DSU_UB_DIRECT2_OLD = """                                bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, dummyBuffer, true);

                                _uniformMirrored.Set(index, mirrored);
                            }
                        }

                        _uniformBuffers.AsSpan(binding, count).CopyTo(stackBuf.Slice(written, count));"""

DSU_UB_DIRECT2_NEW = """                                bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, true);

                                _uniformMirrored.Set(index, mirrored);
                            }
                        }

                        _uniformBuffers.AsSpan(binding, count).CopyTo(stackBuf.Slice(written, count));"""

DSU_UB_TPL_OLD = """                        if (_uniformSet.Set(index))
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
                        }"""

DSU_UB_TPL_NEW = """                        if (_uniformSet.Set(index))
                        {
                            ref BufferRef buffer = ref _uniformBufferRefs[index];

                            bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, true);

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
                                !buffer.Write && info.Range <= StorageBufferMaxMirrorable);

                            _storageMirrored.Set(index, mirrored);
                        }"""

DSU_UB_FB_OLD = """            if (bindingSegments.Length == 0)
            {
                return;
            }

            var dummyBuffer = _dummyBuffer?.GetBuffer();

            if (_updateDescriptorCacheCbIndex)
            {
                _updateDescriptorCacheCbIndex = false;
                program.UpdateDescriptorCacheCommandBufferIndex(cbs.CommandBufferIndex);
            }

            var dsc = program.GetNewDescriptorSetCollection(setIndex, out var isNew).Get(cbs);
            
            var dummyImageInfo = new DescriptorImageInfo
            {
                ImageView = _dummyTexture.GetImageView().Get(cbs).Value,
                Sampler = _dummySampler.GetSampler().Get(cbs).Value,
                ImageLayout = ImageLayout.General
            };

            Span<DescriptorImageInfo> imageScratch = stackalloc DescriptorImageInfo[1];
            Span<BufferView> bufferScratch = stackalloc BufferView[1];

            foreach (ResourceBindingSegment segment in bindingSegments)
            {
                int binding = segment.Binding;
                int count = segment.Count;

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
                    }

                    ReadOnlySpan<DescriptorBufferInfo> uniformBuffers = _uniformBuffers;
                    dsc.UpdateBuffers(0, binding, uniformBuffers.Slice(binding, count), DescriptorType.UniformBuffer);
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
                        }"""

DSU_UB_FB_NEW = """            if (bindingSegments.Length == 0)
            {
                return;
            }

            if (_updateDescriptorCacheCbIndex)
            {
                _updateDescriptorCacheCbIndex = false;
                program.UpdateDescriptorCacheCommandBufferIndex(cbs.CommandBufferIndex);
            }

            var dsc = program.GetNewDescriptorSetCollection(setIndex, out var isNew).Get(cbs);
            
            var dummyImageInfo = new DescriptorImageInfo
            {
                ImageView = _dummyTexture.GetImageView().Get(cbs).Value,
                Sampler = _dummySampler.GetSampler().Get(cbs).Value,
                ImageLayout = ImageLayout.General
            };

            Span<DescriptorImageInfo> imageScratch = stackalloc DescriptorImageInfo[1];
            Span<BufferView> bufferScratch = stackalloc BufferView[1];

            foreach (ResourceBindingSegment segment in bindingSegments)
            {
                int binding = segment.Binding;
                int count = segment.Count;

                if (setIndex == PipelineBase.UniformSetIndex)
                {
                    for (int i = 0; i < count; i++)
                    {
                        int index = binding + i;

                        if (_uniformSet.Set(index))
                        {
                            ref BufferRef buffer = ref _uniformBufferRefs[index];

                            bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, true);

                            _uniformMirrored.Set(index, mirrored);
                        }
                    }

                    ReadOnlySpan<DescriptorBufferInfo> uniformBuffers = _uniformBuffers;
                    dsc.UpdateBuffers(0, binding, uniformBuffers.Slice(binding, count), DescriptorType.UniformBuffer);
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
                                !buffer.Write && info.Range <= StorageBufferMaxMirrorable);

                            _storageMirrored.Set(index, mirrored);
                        }"""

DSU_UB_PD_OLD = """            int sequence = _pdSequence;
            ResourceBindingSegment[] bindingSegments = _program.BindingSegments[PipelineBase.UniformSetIndex];
            Auto<DisposableBuffer> dummyBuffer = _dummyBuffer?.GetBuffer();

            long updatedBindings = 0;
            DescriptorSetTemplateWriter writer = _templateUpdater.Begin(32 * Unsafe.SizeOf<DescriptorBufferInfo>());

            foreach (ResourceBindingSegment segment in bindingSegments)
            {
                int binding = segment.Binding;
                int count = segment.Count;

                ReadOnlySpan<DescriptorBufferInfo> uniformBuffers = _uniformBuffers;

                for (int i = 0; i < count; i++)
                {
                    int index = binding + i;

                    if (_uniformSet.Set(index))
                    {
                        ref BufferRef buffer = ref _uniformBufferRefs[index];

                        bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, dummyBuffer, true);"""

DSU_UB_PD_NEW = """            int sequence = _pdSequence;
            ResourceBindingSegment[] bindingSegments = _program.BindingSegments[PipelineBase.UniformSetIndex];

            long updatedBindings = 0;
            DescriptorSetTemplateWriter writer = _templateUpdater.Begin(32 * Unsafe.SizeOf<DescriptorBufferInfo>());

            foreach (ResourceBindingSegment segment in bindingSegments)
            {
                int binding = segment.Binding;
                int count = segment.Count;

                ReadOnlySpan<DescriptorBufferInfo> uniformBuffers = _uniformBuffers;

                for (int i = 0; i < count; i++)
                {
                    int index = binding + i;

                    if (_uniformSet.Set(index))
                    {
                        ref BufferRef buffer = ref _uniformBufferRefs[index];

                        bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, true);"""

PATCHES = {
    DSM: [
        (DSM_OLD, DSM_NEW, 'DescriptorSetManager restore RolloverMaxSets (32 sets) for 1..128 descriptors'),
    ],
    SHADER_COLL: [
        (SC_WRITTEN_BYPASS_OLD, SC_WRITTEN_BYPASS_NEW, 'ShaderCollection Set 0 WrittenSetCache bypass 16/8192'),
        (SC_PERSIST_BYPASS_SINGLE_OLD, SC_PERSIST_BYPASS_SINGLE_NEW, 'ShaderCollection Set 0 single-slot bypass 8192'),
        (SC_PERSIST_BYPASS_MULTI_OLD, SC_PERSIST_BYPASS_MULTI_NEW, 'ShaderCollection Set 0 multi-slot bypass 8192'),
        (SC_CAP_OLD, SC_CAP_NEW, 'ShaderCollection cap PersistentSetSlotCapacity 64/32'),
    ],
    PLCE: [
        (PLCE_TRIM_OLD, PLCE_TRIM_NEW, 'PipelineLayoutCacheEntry Set 2/3 idleEpochs trim + 8192 bypass'),
    ],
    TBAC: [
        (TBAC_CONST_OLD, TBAC_CONST_NEW, 'TextureBindingsArrayCache MinDeltaForRemoval 120000 + MaxLruEntries 1024'),
        (TBAC_LRU_OLD, TBAC_LRU_NEW, 'TextureBindingsArrayCache bounded LRU eviction'),
    ],
    VBS: [
        (VBS_BIND_OLD, VBS_BIND_NEW, 'VertexBufferState BindVertexBuffer returns strideChanged'),
    ],
    PB: [
        (PB_COLOR_MASK_OLD, PB_COLOR_MASK_NEW, 'PipelineBase SetRenderTargetColorMasks maskChanged elision'),
        (PB_VB_OLD, PB_VB_NEW, 'PipelineBase SetVertexAttribs/SetVertexBuffers elision + hoisted constants'),
        (PB_VB_END_OLD, PB_VB_END_NEW, 'PipelineBase SetVertexBuffers SignalGraphicsStateChange'),
        (PB_DRAW_VB1_OLD, PB_DRAW_VB1_NEW, 'PipelineBase Draw pre-pipeline VB flush strideChanged check'),
        (PB_DRAW_VB2_OLD, PB_DRAW_VB2_NEW, 'PipelineBase Draw post-descriptor VB flush strideChanged check'),
    ],
    TS: [
        (TS_FAST_OLD, TS_FAST_NEW, 'TextureStorage TryFastShaderReadNoHazard'),
    ],
    SAMPLER: [
        (SAMPLER_OLD, SAMPLER_NEW, 'SamplerHolder GetSampler AggressiveInlining'),
    ],
    BM: [
        (BM_GET_OLD, BM_GET_NEW, 'BufferManager GetBuffer AggressiveInlining'),
        (BM_TRY_OLD, BM_TRY_NEW, 'BufferManager TryGetBuffer AggressiveInlining'),
    ],
    BH: [
        (BH_GET_OLD, BH_GET_NEW, 'BufferHolder GetBuffer AggressiveInlining'),
    ],
    DSU: [
        (DSU_SSBO_OLD, DSU_SSBO_NEW, 'DescriptorSetUpdater SetStorageBuffers field compare + hoisted SignalDirty'),
        (DSU_TEX_OLD, DSU_TEX_NEW, 'DescriptorSetUpdater SetTextureAndSampler TryFastShaderReadNoHazard fast path'),
        (DSU_UBO_OLD, DSU_UBO_NEW, 'DescriptorSetUpdater SetUniformBuffers field compare + hoisted SignalDirty'),
        (DSU_UB_DEF_OLD, DSU_UB_DEF_NEW, 'DescriptorSetUpdater lazy _dummyBuffer UpdateBuffer'),
        (DSU_UB_DIRECT1_OLD, DSU_UB_DIRECT1_NEW, 'DescriptorSetUpdater UpdateBuffer single-segment direct call'),
        (DSU_UB_DIRECT2_OLD, DSU_UB_DIRECT2_NEW, 'DescriptorSetUpdater UpdateBuffer multi-segment direct call'),
        (DSU_UB_TPL_OLD, DSU_UB_TPL_NEW, 'DescriptorSetUpdater UpdateBuffer template gather calls'),
        (DSU_UB_FB_OLD, DSU_UB_FB_NEW, 'DescriptorSetUpdater UpdateBuffer fallback calls'),
        (DSU_UB_PD_OLD, DSU_UB_PD_NEW, 'DescriptorSetUpdater UpdateBuffer push descriptor call'),
    ],
}


def apply(source):
    source = Path(source)
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(
                f'adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath: baseline drift in {rel}: '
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
                f'adapt_pool_restore_set2_cap_vb_elision_and_tex_fastpath: reverse drift in {rel}: '
                f'expected {expected}, got {actual}'
            )
    return [source / rel for rel in BASELINE]
