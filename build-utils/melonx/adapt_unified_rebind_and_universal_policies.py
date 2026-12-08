"""Lot 23: fix unified-buffer mid-commit rebind wipe, harden unified fallback/tracking, promote universal policies.

Observed on physical iPhone (IPA 900 fb5dcea53, Super Smash Bros. Ultimate, Segment 5 videos & logs):
1. All 3D fighters and stage geometry rendered completely black while HUD/particles rendered normally, recovering
   briefly only on scene transitions that dirtied buffer bindings. Root cause proven in code:
   Buffer.SynchronizeMemory() invokes DemoteFromHostUnified() during BufferManager.CommitGraphicsBindings()
   (via SynchronizeBufferRange / UpdateBuffers). DemoteFromHostUnified() deletes oldHandle and raises _rebind = true,
   but CommitGraphicsBindings() neither rebounds already-processed slots nor retried, and then cleared _rebind = false
   at line 765, leaving Vulkan bound to the deleted oldHandle until the guest bound a different address.
   Fix: snapshot and clear _rebind at the top of a bounded loop (up to 4 passes) in CommitGraphicsBindings() and
   CommitComputeBindings(), deferring ClearBufferTextureBindings() until !_rebind, and preserving pending graphics
   rebinds across compute dispatches.
2. Unified buffer safety/anti-oscillation hardening:
   - Buffer.cs: track _wasDemoted across merges (and pending _demoteRequested on base buffers) so a CPU-dynamic
     region never re-unifies in a unify -> stall -> demote -> merge loop.
   - RegionHandle.cs: when RegisterWritePreAction arms a non-null action on a previously _volatile handle, mark
     Dirty = true after ClearVolatile() so the next SynchronizeMemory reprotects pages to PROT_READ.
   - Vulkan/BufferManager.cs: if TryTakePreparedAllocation misses an import token, fall back to CreateWithHandle
     (without dereferencing a potentially unpinned pointer); in CreateBacking, always destroy buffer + free
     allocation on BindBufferMemory failure even when !poolSmallBuffer.
3. Universal policy promotion in Library.cs (still gated on Hogwarts Legacy despite being title-independent and
   directly matching Smash Ultimate Segment 5 stalls: 77-84k SetProgram / 1.19M descriptor writes / 557-676 ms/5s,
   90-104k SetVertexBuffers / 110-142 ms/5s, 12-19 draw compile waits / 693-2399 ms/5s with 0 moved first, 8 late
   stencil-only pipeline variants, and 2 ServiceNv slow-GPU forced syncpoint waits):
   - ProgressAwareForcedSyncpointWait = true
   - EncodingPolicy.IncrementalArrayDescriptors = true
   - EncodingPolicy.ArrayReferenceLeases = EmbeddedGraphics.ArrayReferenceLeases
   - EncodingPolicy.ExtendedDynamicState = EmbeddedGraphics.ExtendedDynamicState
   - DrawWaitPolicy.Enabled = EmbeddedGraphics.DrawWaitPriority
   - threaded.CoalesceTextureStorage = true

No physical device FPS, RAM, or visual fix claim until verified on an iPhone build. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

GPU_BUFFER_MANAGER = 'src/Ryujinx.Graphics.Gpu/Memory/BufferManager.cs'
GPU_BUFFER = 'src/Ryujinx.Graphics.Gpu/Memory/Buffer.cs'
REGION_HANDLE = 'src/Ryujinx.Memory/Tracking/RegionHandle.cs'
VK_BUFFER_MANAGER = 'src/Ryujinx.Graphics.Vulkan/BufferManager.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'

BASELINE = {
    GPU_BUFFER_MANAGER: 'de23e9bd521efe109c705c4980df9538223bce0ea1a0e9b029471a774e6c8d9c',
    GPU_BUFFER: '7cc155fb6794504b45c56af9b57d0f5a736c3b66bdf169e6da26a22bddf89958',
    REGION_HANDLE: '791cb4b9bf0b12bd8e9ad910ed8c8dbd0d41c06be8257254461c256e68796a80',
    VK_BUFFER_MANAGER: 'df31f4c823379e8d1d7e530aa75a0e13a6b1a378bfeb44358bc5eed5ff8e35e2',
    LIBRARY: '1bedaff7a568c774cd57049886b987a374d5f4de1329c8ae2ef7e6108982c591',
}

# 1. src/Ryujinx.Graphics.Gpu/Memory/BufferManager.cs
GPU_BM_COMMIT_OLD = '''        public void CommitComputeBindings()
        {
            BufferCache bufferCache = _channel.MemoryManager.Physical.BufferCache;

            BindBuffers(bufferCache, _cpStorageBuffers, isStorage: true);
            BindBuffers(bufferCache, _cpUniformBuffers, isStorage: false);

            CommitBufferTextureBindings(bufferCache);

            // RewindBox (adapt_descriptor_cache_image_pools_and_gpu_paths): compute only overwrites uniform and
            // storage buffer slots (and emulated transform feedback slots when native transform feedback is
            // unsupported); graphics vertex and index buffer bindings remain intact on the host pipeline.
            _gpStorageBuffersDirty = true;
            _gpUniformBuffersDirty = true;

            if (!_context.Capabilities.SupportsTransformFeedback)
            {
                _transformFeedbackBuffersDirty = true;
            }

            _context.SupportBufferUpdater.Commit();
        }

        /// <summary>
        /// Commit any queued buffer texture bindings.
        /// </summary>
        /// <param name="bufferCache">Buffer cache</param>
        private void CommitBufferTextureBindings(BufferCache bufferCache)
        {
            if (_bufferTextures.Count > 0)
            {
                foreach (BufferTextureBinding binding in _bufferTextures)
                {
                    bool isStore = binding.BindingInfo.Flags.HasFlag(TextureUsageFlags.ImageStore);
                    BufferRange range = bufferCache.GetBufferRange(binding.Range, BufferStageUtils.TextureBuffer(binding.Stage, binding.BindingInfo.Flags), isStore);
                    binding.Texture.SetStorage(range);

                    // The texture must be rebound to use the new storage if it was updated.

                    if (binding.IsImage)
                    {
                        _context.Renderer.Pipeline.SetImage(binding.Stage, binding.BindingInfo.Binding, binding.Texture);
                    }
                    else
                    {
                        _context.Renderer.Pipeline.SetTextureAndSampler(binding.Stage, binding.BindingInfo.Binding, binding.Texture, null);
                    }
                }

                _bufferTextures.Clear();
            }

            if (_bufferTextureArrays.Count > 0 || _bufferImageArrays.Count > 0)
            {
                ITexture[] textureArray = new ITexture[1];

                foreach (BufferTextureArrayBinding<ITextureArray> binding in _bufferTextureArrays)
                {
                    BufferRange range = bufferCache.GetBufferRange(binding.Range, BufferStage.None);
                    binding.Texture.SetStorage(range);

                    textureArray[0] = binding.Texture;
                    binding.Array.SetTextures(binding.Index, textureArray);
                }

                foreach (BufferTextureArrayBinding<IImageArray> binding in _bufferImageArrays)
                {
                    bool isStore = binding.BindingInfo.Flags.HasFlag(TextureUsageFlags.ImageStore);
                    BufferRange range = bufferCache.GetBufferRange(binding.Range, BufferStage.None, isStore);
                    binding.Texture.SetStorage(range);

                    textureArray[0] = binding.Texture;
                    binding.Array.SetImages(binding.Index, textureArray);
                }

                _bufferTextureArrays.Clear();
                _bufferImageArrays.Clear();
            }
        }

        /// <summary>
        /// Ensures that the graphics engine bindings are visible to the host GPU.
        /// Note: this actually performs the binding using the host graphics API.
        /// </summary>
        /// <param name="indexed">True if the index buffer is in use</param>
        public void CommitGraphicsBindings(bool indexed)
        {
            BufferCache bufferCache = _channel.MemoryManager.Physical.BufferCache;

            if (indexed)
            {
                if (_indexBufferDirty || _rebind)
                {
                    _indexBufferDirty = false;

                    if (!_indexBuffer.Range.IsUnmapped)
                    {
                        BufferRange buffer = bufferCache.GetBufferRange(_indexBuffer.Range, BufferStage.IndexBuffer);

                        _context.Renderer.Pipeline.SetIndexBuffer(buffer, _indexBuffer.Type);
                    }
                }
                else if (!_indexBuffer.Range.IsUnmapped)
                {
                    bufferCache.SynchronizeBufferRange(_indexBuffer.Range);
                }
            }
            else if (_rebind)
            {
                _indexBufferDirty = true;
            }

            uint vbEnableMask = _vertexBuffersEnableMask;

            if (_vertexBuffersDirty || _rebind)
            {
                _vertexBuffersDirty = false;

                // RewindBox (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): only copy up to the
                // highest enabled vertex buffer slot instead of always sending all 16 slots across CircularSpanPool.
                int vbCount = vbEnableMask != 0
                    ? Math.Min(Constants.TotalVertexBuffers, 32 - BitOperations.LeadingZeroCount(vbEnableMask))
                    : 0;
                Span<VertexBufferDescriptor> vertexBuffers = stackalloc VertexBufferDescriptor[vbCount];

                for (int index = 0; index < vbCount; index++)
                {
                    if ((vbEnableMask & (1u << index)) == 0)
                    {
                        continue;
                    }

                    VertexBuffer vb = _vertexBuffers[index];

                    if (vb.Range.IsUnmapped)
                    {
                        continue;
                    }

                    BufferRange buffer = bufferCache.GetBufferRange(vb.Range, BufferStage.VertexBuffer);

                    vertexBuffers[index] = new VertexBufferDescriptor(buffer, vb.Stride, vb.Divisor);
                }

                _context.Renderer.Pipeline.SetVertexBuffers(vertexBuffers);
            }
            else
            {
                for (int index = 0; (vbEnableMask >> index) != 0; index++)
                {
                    VertexBuffer vb = _vertexBuffers[index];

                    if (vb.Range.IsUnmapped)
                    {
                        continue;
                    }

                    bufferCache.SynchronizeBufferRange(vb.Range);
                }
            }

            if (_transformFeedbackBuffersDirty || _rebind)
            {
                _transformFeedbackBuffersDirty = false;

                if (_context.Capabilities.SupportsTransformFeedback)
                {
                    Span<BufferRange> tfbs = stackalloc BufferRange[Constants.TotalTransformFeedbackBuffers];

                    for (int index = 0; index < Constants.TotalTransformFeedbackBuffers; index++)
                    {
                        BufferBounds tfb = _transformFeedbackBuffers[index];

                        if (tfb.IsUnmapped)
                        {
                            tfbs[index] = BufferRange.Empty;
                            continue;
                        }

                        tfbs[index] = bufferCache.GetBufferRange(tfb.Range, BufferStage.TransformFeedback, write: true);
                    }

                    _context.Renderer.Pipeline.SetTransformFeedbackBuffers(tfbs);
                }
                else if (HasTransformFeedbackOutputs)
                {
                    Span<BufferAssignment> buffers = stackalloc BufferAssignment[Constants.TotalTransformFeedbackBuffers];

                    int alignment = _context.Capabilities.StorageBufferOffsetAlignment;

                    for (int index = 0; index < Constants.TotalTransformFeedbackBuffers; index++)
                    {
                        BufferBounds tfb = _transformFeedbackBuffers[index];

                        if (tfb.IsUnmapped)
                        {
                            buffers[index] = new BufferAssignment(index, BufferRange.Empty);
                        }
                        else
                        {
                            MultiRange range = tfb.Range;
                            ulong address0 = range.GetSubRange(0).Address;
                            ulong address = BitUtils.AlignDown(address0, (ulong)alignment);

                            if (range.Count == 1)
                            {
                                range = new MultiRange(address, range.GetSubRange(0).Size + (address0 - address));
                            }
                            else
                            {
                                MemoryRange[] subRanges = new MemoryRange[range.Count];

                                subRanges[0] = new MemoryRange(address, range.GetSubRange(0).Size + (address0 - address));

                                for (int i = 1; i < range.Count; i++)
                                {
                                    subRanges[i] = range.GetSubRange(i);
                                }

                                range = new MultiRange(subRanges);
                            }

                            int tfeOffset = ((int)address0 & (alignment - 1)) / 4;

                            _context.SupportBufferUpdater.SetTfeOffset(index, tfeOffset);

                            buffers[index] = new BufferAssignment(index, bufferCache.GetBufferRange(range, BufferStage.TransformFeedback, write: true));
                        }
                    }

                    _context.Renderer.Pipeline.SetStorageBuffers(buffers);
                }
            }
            else
            {
                for (int index = 0; index < Constants.TotalTransformFeedbackBuffers; index++)
                {
                    BufferBounds tfb = _transformFeedbackBuffers[index];

                    if (tfb.IsUnmapped)
                    {
                        continue;
                    }

                    bufferCache.SynchronizeBufferRange(tfb.Range);
                }
            }

            if (_gpStorageBuffersDirty || _rebind)
            {
                _gpStorageBuffersDirty = false;

                BindBuffers(bufferCache, _gpStorageBuffers, isStorage: true);
            }
            else
            {
                UpdateBuffers(_gpStorageBuffers);
            }

            if (_gpUniformBuffersDirty || _rebind)
            {
                _gpUniformBuffersDirty = false;

                BindBuffers(bufferCache, _gpUniformBuffers, isStorage: false);
            }
            else
            {
                UpdateBuffers(_gpUniformBuffers);
            }

            CommitBufferTextureBindings(bufferCache);

            _rebind = false;

            _context.SupportBufferUpdater.Commit();
        }
'''

GPU_BM_COMMIT_NEW = '''        public void CommitComputeBindings()
        {
            BufferCache bufferCache = _channel.MemoryManager.Physical.BufferCache;

            // RewindBox (adapt_unified_rebind_and_universal_policies): a unified buffer demotion, merge or eviction
            // triggered inside BindBuffers / CommitBufferTextureBindings deletes the old handle and raises _rebind.
            // Re-run (bounded) when _rebind fires mid-pass so no compute slot stays bound to a deleted handle, and
            // preserve pending graphics rebinds across compute dispatches.
            bool hadGraphicsRebind = _rebind;
            bool computeRebound = false;

            for (int pass = 0; pass < 4; pass++)
            {
                _rebind = false;

                BindBuffers(bufferCache, _cpStorageBuffers, isStorage: true);
                BindBuffers(bufferCache, _cpUniformBuffers, isStorage: false);

                CommitBufferTextureBindings(bufferCache, clear: false);

                if (!_rebind)
                {
                    break;
                }

                computeRebound = true;
            }

            ClearBufferTextureBindings();
            _rebind = hadGraphicsRebind || computeRebound || _rebind;

            // RewindBox (adapt_descriptor_cache_image_pools_and_gpu_paths): compute only overwrites uniform and
            // storage buffer slots (and emulated transform feedback slots when native transform feedback is
            // unsupported); graphics vertex and index buffer bindings remain intact on the host pipeline.
            _gpStorageBuffersDirty = true;
            _gpUniformBuffersDirty = true;

            if (!_context.Capabilities.SupportsTransformFeedback)
            {
                _transformFeedbackBuffersDirty = true;
            }

            _context.SupportBufferUpdater.Commit();
        }

        private void ClearBufferTextureBindings()
        {
            if (_bufferTextures.Count > 0)
            {
                _bufferTextures.Clear();
            }

            if (_bufferTextureArrays.Count > 0)
            {
                _bufferTextureArrays.Clear();
            }

            if (_bufferImageArrays.Count > 0)
            {
                _bufferImageArrays.Clear();
            }
        }

        /// <summary>
        /// Commit any queued buffer texture bindings.
        /// </summary>
        /// <param name="bufferCache">Buffer cache</param>
        private void CommitBufferTextureBindings(BufferCache bufferCache, bool clear = true)
        {
            if (_bufferTextures.Count > 0)
            {
                foreach (BufferTextureBinding binding in _bufferTextures)
                {
                    bool isStore = binding.BindingInfo.Flags.HasFlag(TextureUsageFlags.ImageStore);
                    BufferRange range = bufferCache.GetBufferRange(binding.Range, BufferStageUtils.TextureBuffer(binding.Stage, binding.BindingInfo.Flags), isStore);
                    binding.Texture.SetStorage(range);

                    // The texture must be rebound to use the new storage if it was updated.

                    if (binding.IsImage)
                    {
                        _context.Renderer.Pipeline.SetImage(binding.Stage, binding.BindingInfo.Binding, binding.Texture);
                    }
                    else
                    {
                        _context.Renderer.Pipeline.SetTextureAndSampler(binding.Stage, binding.BindingInfo.Binding, binding.Texture, null);
                    }
                }

                if (clear)
                {
                    _bufferTextures.Clear();
                }
            }

            if (_bufferTextureArrays.Count > 0 || _bufferImageArrays.Count > 0)
            {
                ITexture[] textureArray = new ITexture[1];

                foreach (BufferTextureArrayBinding<ITextureArray> binding in _bufferTextureArrays)
                {
                    BufferRange range = bufferCache.GetBufferRange(binding.Range, BufferStage.None);
                    binding.Texture.SetStorage(range);

                    textureArray[0] = binding.Texture;
                    binding.Array.SetTextures(binding.Index, textureArray);
                }

                foreach (BufferTextureArrayBinding<IImageArray> binding in _bufferImageArrays)
                {
                    bool isStore = binding.BindingInfo.Flags.HasFlag(TextureUsageFlags.ImageStore);
                    BufferRange range = bufferCache.GetBufferRange(binding.Range, BufferStage.None, isStore);
                    binding.Texture.SetStorage(range);

                    textureArray[0] = binding.Texture;
                    binding.Array.SetImages(binding.Index, textureArray);
                }

                if (clear)
                {
                    _bufferTextureArrays.Clear();
                    _bufferImageArrays.Clear();
                }
            }
        }

        /// <summary>
        /// Ensures that the graphics engine bindings are visible to the host GPU.
        /// Note: this actually performs the binding using the host graphics API.
        /// </summary>
        /// <param name="indexed">True if the index buffer is in use</param>
        public void CommitGraphicsBindings(bool indexed)
        {
            BufferCache bufferCache = _channel.MemoryManager.Physical.BufferCache;

            // RewindBox (adapt_unified_rebind_and_universal_policies): SynchronizeBufferRange / UpdateBuffers /
            // GetBufferRange can demote a unified buffer (or merge/evict), deleting the old handle and raising
            // _rebind mid-commit. Snapshot and clear _rebind before each pass, then repeat (bounded) if _rebind
            // was raised during the pass so no already-processed slot stays bound to a deleted handle.
            for (int pass = 0; pass < 4; pass++)
            {
                bool rebind = _rebind;
                _rebind = false;

                if (indexed)
                {
                    if (_indexBufferDirty || rebind)
                    {
                        _indexBufferDirty = false;

                        if (!_indexBuffer.Range.IsUnmapped)
                        {
                            BufferRange buffer = bufferCache.GetBufferRange(_indexBuffer.Range, BufferStage.IndexBuffer);

                            _context.Renderer.Pipeline.SetIndexBuffer(buffer, _indexBuffer.Type);
                        }
                    }
                    else if (!_indexBuffer.Range.IsUnmapped)
                    {
                        bufferCache.SynchronizeBufferRange(_indexBuffer.Range);
                    }
                }
                else if (rebind)
                {
                    _indexBufferDirty = true;
                }

                uint vbEnableMask = _vertexBuffersEnableMask;

                if (_vertexBuffersDirty || rebind)
                {
                    _vertexBuffersDirty = false;

                    // RewindBox (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): only copy up to the
                    // highest enabled vertex buffer slot instead of always sending all 16 slots across CircularSpanPool.
                    int vbCount = vbEnableMask != 0
                        ? Math.Min(Constants.TotalVertexBuffers, 32 - BitOperations.LeadingZeroCount(vbEnableMask))
                        : 0;
                    Span<VertexBufferDescriptor> vertexBuffers = stackalloc VertexBufferDescriptor[vbCount];

                    for (int index = 0; index < vbCount; index++)
                    {
                        if ((vbEnableMask & (1u << index)) == 0)
                        {
                            continue;
                        }

                        VertexBuffer vb = _vertexBuffers[index];

                        if (vb.Range.IsUnmapped)
                        {
                            continue;
                        }

                        BufferRange buffer = bufferCache.GetBufferRange(vb.Range, BufferStage.VertexBuffer);

                        vertexBuffers[index] = new VertexBufferDescriptor(buffer, vb.Stride, vb.Divisor);
                    }

                    _context.Renderer.Pipeline.SetVertexBuffers(vertexBuffers);
                }
                else
                {
                    for (int index = 0; (vbEnableMask >> index) != 0; index++)
                    {
                        VertexBuffer vb = _vertexBuffers[index];

                        if (vb.Range.IsUnmapped)
                        {
                            continue;
                        }

                        bufferCache.SynchronizeBufferRange(vb.Range);
                    }
                }

                if (_transformFeedbackBuffersDirty || rebind)
                {
                    _transformFeedbackBuffersDirty = false;

                    if (_context.Capabilities.SupportsTransformFeedback)
                    {
                        Span<BufferRange> tfbs = stackalloc BufferRange[Constants.TotalTransformFeedbackBuffers];

                        for (int index = 0; index < Constants.TotalTransformFeedbackBuffers; index++)
                        {
                            BufferBounds tfb = _transformFeedbackBuffers[index];

                            if (tfb.IsUnmapped)
                            {
                                tfbs[index] = BufferRange.Empty;
                                continue;
                            }

                            tfbs[index] = bufferCache.GetBufferRange(tfb.Range, BufferStage.TransformFeedback, write: true);
                        }

                        _context.Renderer.Pipeline.SetTransformFeedbackBuffers(tfbs);
                    }
                    else if (HasTransformFeedbackOutputs)
                    {
                        Span<BufferAssignment> buffers = stackalloc BufferAssignment[Constants.TotalTransformFeedbackBuffers];

                        int alignment = _context.Capabilities.StorageBufferOffsetAlignment;

                        for (int index = 0; index < Constants.TotalTransformFeedbackBuffers; index++)
                        {
                            BufferBounds tfb = _transformFeedbackBuffers[index];

                            if (tfb.IsUnmapped)
                            {
                                buffers[index] = new BufferAssignment(index, BufferRange.Empty);
                            }
                            else
                            {
                                MultiRange range = tfb.Range;
                                ulong address0 = range.GetSubRange(0).Address;
                                ulong address = BitUtils.AlignDown(address0, (ulong)alignment);

                                if (range.Count == 1)
                                {
                                    range = new MultiRange(address, range.GetSubRange(0).Size + (address0 - address));
                                }
                                else
                                {
                                    MemoryRange[] subRanges = new MemoryRange[range.Count];

                                    subRanges[0] = new MemoryRange(address, range.GetSubRange(0).Size + (address0 - address));

                                    for (int i = 1; i < range.Count; i++)
                                    {
                                        subRanges[i] = range.GetSubRange(i);
                                    }

                                    range = new MultiRange(subRanges);
                                }

                                int tfeOffset = ((int)address0 & (alignment - 1)) / 4;

                                _context.SupportBufferUpdater.SetTfeOffset(index, tfeOffset);

                                buffers[index] = new BufferAssignment(index, bufferCache.GetBufferRange(range, BufferStage.TransformFeedback, write: true));
                            }
                        }

                        _context.Renderer.Pipeline.SetStorageBuffers(buffers);
                    }
                }
                else
                {
                    for (int index = 0; index < Constants.TotalTransformFeedbackBuffers; index++)
                    {
                        BufferBounds tfb = _transformFeedbackBuffers[index];

                        if (tfb.IsUnmapped)
                        {
                            continue;
                        }

                        bufferCache.SynchronizeBufferRange(tfb.Range);
                    }
                }

                if (_gpStorageBuffersDirty || rebind)
                {
                    _gpStorageBuffersDirty = false;

                    BindBuffers(bufferCache, _gpStorageBuffers, isStorage: true);
                }
                else
                {
                    UpdateBuffers(_gpStorageBuffers);
                }

                if (_gpUniformBuffersDirty || rebind)
                {
                    _gpUniformBuffersDirty = false;

                    BindBuffers(bufferCache, _gpUniformBuffers, isStorage: false);
                }
                else
                {
                    UpdateBuffers(_gpUniformBuffers);
                }

                CommitBufferTextureBindings(bufferCache, clear: false);

                if (!_rebind)
                {
                    break;
                }
            }

            ClearBufferTextureBindings();

            _context.SupportBufferUpdater.Commit();
        }
'''

# 2. src/Ryujinx.Graphics.Gpu/Memory/Buffer.cs
BUF_FIELDS_OLD = '''        // RewindBox (adapt_unified_memory_zero_copy): whether this buffer directly aliases guest RAM (zero Metal RAM).
        private bool _isHostUnified;
        private int _usedByGpu;
        private int _demoteRequested;
        private int _unmappedUnified;
'''

BUF_FIELDS_NEW = '''        // RewindBox (adapt_unified_memory_zero_copy): whether this buffer directly aliases guest RAM (zero Metal RAM).
        private bool _isHostUnified;
        private bool _wasDemoted;
        private int _usedByGpu;
        private int _demoteRequested;
        private int _unmappedUnified;
'''

BUF_CTOR_OLD = '''            bool hasNonUnifiedGpuWrites = false;
            for (int i = 0; i < baseBuffers.Length; i++)
            {
                if (!baseBuffers[i]._isHostUnified && baseBuffers[i]._modifiedRanges is { HasRanges: true })
                {
                    hasNonUnifiedGpuWrites = true;
                    break;
                }
            }

            bool tryUnified = !sparseCompatible &&
                !hasNonUnifiedGpuWrites &&
                stage != BufferStage.Internal &&
                !access.HasFlag(BufferAccess.Stream) &&
                size >= UnifiedBufferMinSize &&
                size <= UnifiedBufferMaxSize &&
                context.Renderer.SupportsUnifiedGpuBuffers;
'''

BUF_CTOR_NEW = '''            bool hasNonUnifiedGpuWrites = false;
            bool anyBaseDemoted = false;
            for (int i = 0; i < baseBuffers.Length; i++)
            {
                if (baseBuffers[i]._wasDemoted || Volatile.Read(ref baseBuffers[i]._demoteRequested) != 0)
                {
                    anyBaseDemoted = true;
                }

                if (!baseBuffers[i]._isHostUnified && baseBuffers[i]._modifiedRanges is { HasRanges: true })
                {
                    hasNonUnifiedGpuWrites = true;
                }
            }

            _wasDemoted = anyBaseDemoted;

            bool tryUnified = !sparseCompatible &&
                !hasNonUnifiedGpuWrites &&
                !anyBaseDemoted &&
                stage != BufferStage.Internal &&
                !access.HasFlag(BufferAccess.Stream) &&
                size >= UnifiedBufferMinSize &&
                size <= UnifiedBufferMaxSize &&
                context.Renderer.SupportsUnifiedGpuBuffers;
'''

BUF_DEMOTE_OLD = '''            _isHostUnified = false;
            Volatile.Write(ref _demoteRequested, 0);
            RegisterUnifiedWritePreAction(null);
'''

BUF_DEMOTE_NEW = '''            _isHostUnified = false;
            _wasDemoted = true;
            Volatile.Write(ref _demoteRequested, 0);
            RegisterUnifiedWritePreAction(null);
'''

# 3. src/Ryujinx.Memory/Tracking/RegionHandle.cs
REGION_PREACTION_OLD = '''        public void RegisterWritePreAction(RegionSignal action)
        {
            if (action != null)
            {
                ClearVolatile();
            }

            Volatile.Write(ref _writePreAction, action);
        }
'''

REGION_PREACTION_NEW = '''        public void RegisterWritePreAction(RegionSignal action)
        {
            if (action != null)
            {
                bool wasVolatile = _volatile;
                ClearVolatile();
                if (wasVolatile)
                {
                    Dirty = true;
                }
            }

            Volatile.Write(ref _writePreAction, action);
        }
'''

# 4. src/Ryujinx.Graphics.Vulkan/BufferManager.cs
VK_BM_TOKEN_OLD = '''            if (importToken != 0)
            {
                if (!gd.HostMemoryAllocator.TryTakePreparedAllocation(importToken, out allocation, out offset))
                {
                    return CreateFallbackCopiedBuffer(gd, pointer, size);
                }
            }
'''

VK_BM_TOKEN_NEW = '''            if (importToken != 0)
            {
                if (!gd.HostMemoryAllocator.TryTakePreparedAllocation(importToken, out allocation, out offset))
                {
                    return CreateWithHandle(gd, size, out _);
                }
            }
'''

VK_BM_BIND_OLD = '''            Result bound = gd.Api.BindBufferMemory(_device, buffer, allocation.Memory, allocation.Offset);
            if (poolSmallBuffer && bound != Result.Success)
            {
                allocation.Dispose();
                allocation = default;
                try
                {
                    allocation = gd.MemoryAllocator.AllocateDeviceMemory(requirements, GetMemoryFlags(type), isBuffer: true);
                    if (allocation.Memory.Handle != 0 &&
                        gd.Api.BindBufferMemory(_device, buffer, allocation.Memory, allocation.Offset) == Result.Success)
                    {
                        return (buffer, allocation, type);
                    }
                }
                catch (VulkanException)
                {
                    // Use the caller's ordinary allocation failure path below.
                }

                gd.Api.DestroyBuffer(_device, buffer, null);
                if (allocation.Memory.Handle != 0)
                {
                    allocation.Dispose();
                }
                return default;
            }
'''

VK_BM_BIND_NEW = '''            Result bound = gd.Api.BindBufferMemory(_device, buffer, allocation.Memory, allocation.Offset);
            if (bound != Result.Success)
            {
                allocation.Dispose();
                allocation = default;
                if (poolSmallBuffer)
                {
                    try
                    {
                        allocation = gd.MemoryAllocator.AllocateDeviceMemory(requirements, GetMemoryFlags(type), isBuffer: true);
                        if (allocation.Memory.Handle != 0 &&
                            gd.Api.BindBufferMemory(_device, buffer, allocation.Memory, allocation.Offset) == Result.Success)
                        {
                            return (buffer, allocation, type);
                        }
                    }
                    catch (VulkanException)
                    {
                        // Use the caller's ordinary allocation failure path below.
                    }
                }

                gd.Api.DestroyBuffer(_device, buffer, null);
                if (allocation.Memory.Handle != 0)
                {
                    allocation.Dispose();
                }
                return default;
            }
'''

# 5. src/Ryujinx.Library/Library.cs
LIB_SYNC_OLD = '''            // RewindBox (adapt_forced_syncpoint_wait): the forced CPU-side syncpoint wait goes on while the GPU progresses.
            Ryujinx.Graphics.Gpu.GraphicsConfig.ProgressAwareForcedSyncpointWait = hogwarts;
'''

LIB_SYNC_NEW = '''            // RewindBox (adapt_forced_syncpoint_wait, adapt_unified_rebind_and_universal_policies): the forced CPU-side
            // syncpoint wait goes on while the GPU progresses (every title).
            Ryujinx.Graphics.Gpu.GraphicsConfig.ProgressAwareForcedSyncpointWait = true;
'''

LIB_ENCODING_OLD = '''            // Descriptor encoding: template scratch sized by binding (every title: without it a fragment texture or a buffer
            // texture throws and the set is rewritten one descriptor at a time; adapt_descriptor_scratch_all_titles),
            // texture arrays written by changed range (Hogwarts Legacy).
            Ryujinx.Graphics.Vulkan.EncodingPolicy.BindingSizedDescriptorScratch = true;
            Ryujinx.Graphics.Vulkan.EncodingPolicy.IncrementalArrayDescriptors = hogwarts;
            // RewindBox (adapt_array_reference_leases): one lease per texture array and command buffer instead of a reference
            // to each distinct view ("arrayReferenceLeases", on by default for this title).
            Ryujinx.Graphics.Vulkan.EncodingPolicy.ArrayReferenceLeases = EmbeddedGraphics.ArrayReferenceLeases && hogwarts;
            // RewindBox (adapt_extended_dynamic_state): cull mode, front face, depth and stencil test as dynamic states, out of
            // the pipeline keys ("extendedDynamicState", on by default for this title).
            Ryujinx.Graphics.Vulkan.EncodingPolicy.ExtendedDynamicState = EmbeddedGraphics.ExtendedDynamicState && hogwarts;
            // RewindBox (adapt_draw_wait_priority): the compile a draw waits for runs next, alone, at user-interactive QoS
            // ("drawWaitPriority", on by default for this title).
            Ryujinx.Graphics.Vulkan.DrawWaitPolicy.Enabled = EmbeddedGraphics.DrawWaitPriority && hogwarts;
'''

LIB_ENCODING_NEW = '''            // Descriptor encoding: template scratch sized by binding, incremental descriptor-set/vertex retention and
            // changed-range array updates (every title; adapt_descriptor_scratch_all_titles,
            // adapt_unified_rebind_and_universal_policies).
            Ryujinx.Graphics.Vulkan.EncodingPolicy.BindingSizedDescriptorScratch = true;
            Ryujinx.Graphics.Vulkan.EncodingPolicy.IncrementalArrayDescriptors = true;
            // RewindBox (adapt_array_reference_leases, adapt_unified_rebind_and_universal_policies): one lease per texture
            // array and command buffer instead of a reference to each distinct view ("arrayReferenceLeases", every title).
            Ryujinx.Graphics.Vulkan.EncodingPolicy.ArrayReferenceLeases = EmbeddedGraphics.ArrayReferenceLeases;
            // RewindBox (adapt_extended_dynamic_state, adapt_unified_rebind_and_universal_policies): cull mode, front face,
            // depth and stencil test as dynamic states, out of the pipeline keys ("extendedDynamicState", every title).
            Ryujinx.Graphics.Vulkan.EncodingPolicy.ExtendedDynamicState = EmbeddedGraphics.ExtendedDynamicState;
            // RewindBox (adapt_draw_wait_priority, adapt_unified_rebind_and_universal_policies): the compile a draw waits for
            // runs next, alone, at user-interactive QoS ("drawWaitPriority", every title).
            Ryujinx.Graphics.Vulkan.DrawWaitPolicy.Enabled = EmbeddedGraphics.DrawWaitPriority;
'''

LIB_COALESCE_OLD = '''            if (renderer is Ryujinx.Graphics.GAL.Multithreading.ThreadedRenderer threaded)
            {
                threaded.CoalesceTextureStorage = hogwarts;
            }
'''

LIB_COALESCE_NEW = '''            if (renderer is Ryujinx.Graphics.GAL.Multithreading.ThreadedRenderer threaded)
            {
                // RewindBox (adapt_unified_rebind_and_universal_policies): BufferDeletionEpoch advances for every title.
                threaded.CoalesceTextureStorage = true;
            }
'''


def _check_baseline(source: Path) -> None:
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == expected, f'baseline drift in {rel}: {actual} != {expected}'


def apply(source: Path) -> list[Path]:
    _check_baseline(source)

    once(source / GPU_BUFFER_MANAGER, GPU_BM_COMMIT_OLD, GPU_BM_COMMIT_NEW)

    once(source / GPU_BUFFER, BUF_FIELDS_OLD, BUF_FIELDS_NEW)
    once(source / GPU_BUFFER, BUF_CTOR_OLD, BUF_CTOR_NEW)
    once(source / GPU_BUFFER, BUF_DEMOTE_OLD, BUF_DEMOTE_NEW)

    once(source / REGION_HANDLE, REGION_PREACTION_OLD, REGION_PREACTION_NEW)

    once(source / VK_BUFFER_MANAGER, VK_BM_TOKEN_OLD, VK_BM_TOKEN_NEW)
    once(source / VK_BUFFER_MANAGER, VK_BM_BIND_OLD, VK_BM_BIND_NEW)

    once(source / LIBRARY, LIB_SYNC_OLD, LIB_SYNC_NEW)
    once(source / LIBRARY, LIB_ENCODING_OLD, LIB_ENCODING_NEW)
    once(source / LIBRARY, LIB_COALESCE_OLD, LIB_COALESCE_NEW)

    return [source / rel for rel in BASELINE]
