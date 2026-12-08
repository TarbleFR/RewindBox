"""Lot 20: Full render-target identity reuse (active + inactive passes), zero-alloc RenderPassCacheKey,
GPU BufferManager dirty-check & active-VB-slice + ThreadedPipeline uniform/storage binding deltas +
BufferMap null-handle fast paths, in-place VertexBufferState reuse, and bitmask/shift BufferUsageBitmap
(every title).

Observed in IPA 899 live capture (Hogwarts Legacy, core 1964f0701, segment 3, 27 core-performance windows):
- NeoStation.MeloNX.Render (2,331-3,542 ms / 5s):
  * SetVertexBuffers = 95k-117k calls / 101-195 ms / 5s: BufferManager.CommitGraphicsBindings always sent all
    16 VertexBufferDescriptor slots (512 B copied into CircularSpanPool per call, 12-14 null slots), BufferMap
    looked up BufferHandle.Null in a locked Dictionary >1M times / 5s, PipelineBase.SetVertexBuffers ran a
    pre-pass loop over all slots even when _vertexHandleRecorded == 0, and every offset change inside UE4's
    shared vertex pool did Interlocked.Decrement + Interlocked.Increment on the exact same Auto<DisposableBuffer>.
  * SetUniformBuffers = 111k-137k calls / 85-101 ms / 5s: BufferManager.SetGraphicsUniformBuffer unconditionally
    dirtied _gpUniformBuffersDirty even on identical ranges, and BindBuffers resent all 10-16 UBOs across all
    shader stages whenever a single constant buffer changed, causing ~1.5M locked BufferMap lookups and
    DescriptorSetUpdater checks / 5s.
  * SetRenderTargets = 8,118-8,725 calls / 109-116 ms / 5s: MatchesSingleColorTarget only preserved single-color
    passes without depth-stencil, ending and rebuilding Color+Depth, MRT+Depth, and Depth-only passes even when
    targets were identical; inactive unchanged SetRenderTargets still rebuilt FramebufferParams, looked up
    RenderPassCacheKey (using LINQ Enumerable.SequenceEqual), and called SignalStateChange(); RenderPassCacheKey
    used LINQ SequenceEqual on every cache lookup.
  * BufferSetData = 47k-83k calls / 175-247 ms / 5s: BufferUsageBitmap.OverlapsWith(offset, size, write) scanned
    all 16 command buffers using integer division (/ _granularity) on every BufferHolder.SetData, TryGetMirror,
    and SettleIdleRanges call, including write==true checks on read-only UBO/VB/IB buffers with zero GPU writers.

Changes:
1. Ryujinx.Graphics.Gpu/Memory/BufferManager.cs: check equality before dirtying _indexBufferDirty,
   _vertexBuffersDirty, and _gpUniformBuffersDirty; slice CommitGraphicsBindings SetVertexBuffers span to
   the highest enabled vertex buffer slot instead of always sending 16 slots.
2. Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs: increment BufferDeletionEpoch unconditionally on
   DeleteBuffer so every title gets safe host-binding cache invalidation on deletion.
3. Ryujinx.Graphics.GAL/Multithreading/ThreadedPipeline.cs: delta-filter SetUniformBuffers and read-only
   SetStorageBuffers slots on GPU.MainThread using per-binding cached ranges validated against
   BufferDeletionEpoch (passing empty spans and writable SSBO bindings through unchanged).
4. Ryujinx.Graphics.GAL/Multithreading/BufferMap.cs: fast-path BufferHandle.Null and empty spans without
   taking _bufferMap lock or hashing Null in Dictionary.
5. Ryujinx.Graphics.Vulkan/BufferUsageBitmap.cs: replace integer division with power-of-two bit shift and
   track per-CB read/write usage bitmasks (uint _readCbMask / _writeCbMask) for O(1) idle/read-only checks
   and bit-iterated OverlapsWith/Clear.
6. Ryujinx.Graphics.Vulkan/VertexBufferState.cs (joins from upstream): add TryUpdateSameBuffer to update
   offset/size/stride/descriptorIndex in place when the resolved Auto<DisposableBuffer> is unchanged.
7. Ryujinx.Graphics.Vulkan/RenderPassCacheKey.cs (joins from upstream): replace LINQ SequenceEqual with a
   direct ReferenceEquals loop and indexed hash loop.
8. Ryujinx.Graphics.Vulkan/FramebufferParams.cs: add MatchesTargets covering single-color, color+depth,
   MRT+depth, and depth-only framebuffers with exact view/imageView/extent/format/sample checks and no
   duplicate color attachments.
9. Ryujinx.Graphics.Vulkan/PipelineBase.cs: generalize SetRenderTargets active-pass fast path to MatchesTargets,
   add inactive-pass reuse when targets and FeedbackLoopAspects are unchanged, skip SetVertexBuffers pre-pass
   when _vertexHandleRecorded == 0, and use VertexBufferState.TryUpdateSameBuffer on the aligned path.

Fail closed: all 9 files must match their exact Lot 19 (b70a0e7ad) preparation SHA-256 digests.
Rollback: drop this adapter from prepare_embedded.py, ORDER, and the contract/plan files.
"""
import hashlib

from adapt_session import once

GPU_BUFFER_MANAGER = 'src/Ryujinx.Graphics.Gpu/Memory/BufferManager.cs'
THREADED_RENDERER = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs'
THREADED_PIPELINE = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedPipeline.cs'
BUFFER_MAP = 'src/Ryujinx.Graphics.GAL/Multithreading/BufferMap.cs'
BUFFER_USAGE_BITMAP = 'src/Ryujinx.Graphics.Vulkan/BufferUsageBitmap.cs'
VERTEX_BUFFER_STATE = 'src/Ryujinx.Graphics.Vulkan/VertexBufferState.cs'
RENDER_PASS_KEY = 'src/Ryujinx.Graphics.Vulkan/RenderPassCacheKey.cs'
FRAMEBUFFER_PARAMS = 'src/Ryujinx.Graphics.Vulkan/FramebufferParams.cs'
PIPELINE_BASE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'

# The preparation of Core b70a0e7ad (Lot 19): all 9 files as the previous 209 adapters leave them
# (VertexBufferState.cs and RenderPassCacheKey.cs unchanged from upstream).
BASELINE = {
    GPU_BUFFER_MANAGER: 'ce461e5f9c75e500739d7b89ecc0ca887f43bae00ccf950a6a89527bff16d0b0',
    THREADED_RENDERER: '2b3e59d76233b5cd2f67f8c6c1f48e8c513c667eda2a4c6c32fd0fcbc296d441',
    THREADED_PIPELINE: '0a0d717b34a646dd744e110c1a08f05b65e5ba2ccbbd15b5f7f613103f1caf07',
    BUFFER_MAP: '7c3be0c40d1fcaf1f41a2e8be3a4137b8a0738725fccd3f11f9f6e6f5a1bf206',
    BUFFER_USAGE_BITMAP: 'a9d8acbb38e4bdc23fc3ee39c9635159b08197e3857955798e9a1917694bba44',
    VERTEX_BUFFER_STATE: '55ded45736d7e8f2a220493d00b38f1f2428005cfc567a48e90f8d6653e86555',
    RENDER_PASS_KEY: 'ddb16b47d5c8f109d3077f512eff16bc48ce0318305b0da435d949456a094a18',
    FRAMEBUFFER_PARAMS: 'b37a2d560ef54814d349f7b5598eb03e21c3bc2488881b3701e9df01b2518216',
    PIPELINE_BASE: '2d315d777c52a8d43652653f287196c33f348ed1ad4783419674a335948eeba5',
}

# --- 1. Ryujinx.Graphics.Gpu/Memory/BufferManager.cs ---

BM_USING_OLD = '''using System;
using System.Collections.Generic;
using System.Runtime.CompilerServices;'''

BM_USING_NEW = '''using System;
using System.Collections.Generic;
using System.Numerics;
using System.Runtime.CompilerServices;'''

BM_SET_IB_OLD = '''        public void SetIndexBuffer(ulong gpuVa, ulong size, IndexType type)
        {
            MultiRange range = _channel.MemoryManager.Physical.BufferCache.TranslateAndCreateBuffer(_channel.MemoryManager, gpuVa, size, BufferStage.IndexBuffer);

            _indexBuffer.Range = range;
            _indexBuffer.Type = type;

            _indexBufferDirty = true;
        }'''

BM_SET_IB_NEW = '''        public void SetIndexBuffer(ulong gpuVa, ulong size, IndexType type)
        {
            MultiRange range = _channel.MemoryManager.Physical.BufferCache.TranslateAndCreateBuffer(_channel.MemoryManager, gpuVa, size, BufferStage.IndexBuffer);

            // RewindBox (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): skip dirtying when unchanged.
            if (!_indexBuffer.Range.Equals(range) || _indexBuffer.Type != type)
            {
                _indexBuffer.Range = range;
                _indexBuffer.Type = type;

                _indexBufferDirty = true;
            }
        }'''

BM_SET_VB_OLD = '''        public void SetVertexBuffer(int index, ulong gpuVa, ulong size, int stride, int divisor)
        {
            MultiRange range = _channel.MemoryManager.Physical.BufferCache.TranslateAndCreateBuffer(_channel.MemoryManager, gpuVa, size, BufferStage.VertexBuffer);

            _vertexBuffers[index].Range = range;
            _vertexBuffers[index].Stride = stride;
            _vertexBuffers[index].Divisor = divisor;

            _vertexBuffersDirty = true;

            if (!range.IsUnmapped)
            {
                _vertexBuffersEnableMask |= 1u << index;
            }
            else
            {
                _vertexBuffersEnableMask &= ~(1u << index);
            }
        }'''

BM_SET_VB_NEW = '''        public void SetVertexBuffer(int index, ulong gpuVa, ulong size, int stride, int divisor)
        {
            MultiRange range = _channel.MemoryManager.Physical.BufferCache.TranslateAndCreateBuffer(_channel.MemoryManager, gpuVa, size, BufferStage.VertexBuffer);

            ref VertexBuffer vb = ref _vertexBuffers[index];
            if (!vb.Range.Equals(range) || vb.Stride != stride || vb.Divisor != divisor)
            {
                vb.Range = range;
                vb.Stride = stride;
                vb.Divisor = divisor;

                _vertexBuffersDirty = true;

                if (!range.IsUnmapped)
                {
                    _vertexBuffersEnableMask |= 1u << index;
                }
                else
                {
                    _vertexBuffersEnableMask &= ~(1u << index);
                }
            }
        }'''

BM_SET_UBO_OLD = '''        public void SetGraphicsUniformBuffer(int stage, int index, ulong gpuVa, ulong size)
        {
            MultiRange range = _channel.MemoryManager.Physical.BufferCache.TranslateAndCreateBuffer(_channel.MemoryManager, gpuVa, size, BufferStageUtils.FromShaderStage(stage));

            _gpUniformBuffers[stage].SetBounds(index, range);
            _gpUniformBuffersDirty = true;
        }'''

BM_SET_UBO_NEW = '''        public void SetGraphicsUniformBuffer(int stage, int index, ulong gpuVa, ulong size)
        {
            MultiRange range = _channel.MemoryManager.Physical.BufferCache.TranslateAndCreateBuffer(_channel.MemoryManager, gpuVa, size, BufferStageUtils.FromShaderStage(stage));

            BuffersPerStage buffers = _gpUniformBuffers[stage];
            if (!buffers.Buffers[index].Range.Equals(range))
            {
                _gpUniformBuffersDirty = true;
            }

            buffers.SetBounds(index, range);
        }'''

BM_COMMIT_VB_OLD = '''            if (_vertexBuffersDirty || _rebind)
            {
                _vertexBuffersDirty = false;

                Span<VertexBufferDescriptor> vertexBuffers = stackalloc VertexBufferDescriptor[Constants.TotalVertexBuffers];

                for (int index = 0; (vbEnableMask >> index) != 0; index++)
                {
                    VertexBuffer vb = _vertexBuffers[index];

                    if (vb.Range.IsUnmapped)
                    {
                        continue;
                    }

                    BufferRange buffer = bufferCache.GetBufferRange(vb.Range, BufferStage.VertexBuffer);

                    vertexBuffers[index] = new VertexBufferDescriptor(buffer, vb.Stride, vb.Divisor);
                }

                _context.Renderer.Pipeline.SetVertexBuffers(vertexBuffers);
            }'''

BM_COMMIT_VB_NEW = '''            if (_vertexBuffersDirty || _rebind)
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
            }'''

# --- 2. Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs ---

TR_DEL_OLD = '''        public unsafe void DeleteBuffer(BufferHandle buffer)
        {
            if (CoalesceTextureStorage)
            {
                BufferDeletionEpoch++;
            }
            New<BufferDisposeCommand>()->Set(buffer);
            QueueCommand();
        }'''

TR_DEL_NEW = '''        public unsafe void DeleteBuffer(BufferHandle buffer)
        {
            // RewindBox (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): advance deletion epoch for
            // every title so ThreadedPipeline's uniform/storage binding delta cache invalidates safely on deletion.
            BufferDeletionEpoch++;
            New<BufferDisposeCommand>()->Set(buffer);
            QueueCommand();
        }'''

# --- 3. Ryujinx.Graphics.GAL/Multithreading/ThreadedPipeline.cs ---

TP_FIELDS_OLD = '''        private readonly ThreadedRenderer _renderer;

        public ThreadedPipeline(ThreadedRenderer renderer)
        {
            _renderer = renderer;
        }'''

TP_FIELDS_NEW = '''        private readonly ThreadedRenderer _renderer;

        // RewindBox (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): GPU.MainThread-only delta
        // filter for SetUniformBuffers and read-only SetStorageBuffers bindings, validated by BufferDeletionEpoch.
        private struct CachedBufferSlot
        {
            public BufferRange Range;
            public ulong Epoch;
            public bool Valid;
        }

        private const int MaxCachedBufferBindings = 256;
        private CachedBufferSlot[] _uniformSlots = new CachedBufferSlot[64];
        private CachedBufferSlot[] _storageSlots = new CachedBufferSlot[64];
        private BufferAssignment[] _filteredAssignments = new BufferAssignment[32];

        public ThreadedPipeline(ThreadedRenderer renderer)
        {
            _renderer = renderer;
        }

        private ReadOnlySpan<BufferAssignment> FilterBufferAssignments(
            ReadOnlySpan<BufferAssignment> buffers,
            ref CachedBufferSlot[] slots,
            bool passWrites)
        {
            if (_filteredAssignments.Length < buffers.Length)
            {
                _filteredAssignments = new BufferAssignment[buffers.Length];
            }

            ulong epoch = _renderer.BufferDeletionEpoch;
            int outCount = 0;

            for (int i = 0; i < buffers.Length; i++)
            {
                BufferAssignment assignment = buffers[i];
                int binding = assignment.Binding;
                BufferRange range = assignment.Range;

                if ((uint)binding >= MaxCachedBufferBindings)
                {
                    _filteredAssignments[outCount++] = assignment;
                    continue;
                }

                if (binding >= slots.Length)
                {
                    int newLen = Math.Min(MaxCachedBufferBindings, Math.Max(binding + 16, slots.Length * 2));
                    Array.Resize(ref slots, newLen);
                }

                ref CachedBufferSlot slot = ref slots[binding];
                bool same = slot.Valid &&
                    slot.Epoch == epoch &&
                    slot.Range.Handle == range.Handle &&
                    slot.Range.Offset == range.Offset &&
                    slot.Range.Size == range.Size &&
                    slot.Range.Write == range.Write;

                if (!same || (passWrites && range.Write))
                {
                    slot.Range = range;
                    slot.Epoch = epoch;
                    slot.Valid = true;
                    _filteredAssignments[outCount++] = assignment;
                }
            }

            return outCount == 0
                ? ReadOnlySpan<BufferAssignment>.Empty
                : new ReadOnlySpan<BufferAssignment>(_filteredAssignments, 0, outCount);
        }'''

TP_DRAW_TEX_OLD = '''        public unsafe void DrawTexture(ITexture texture, ISampler sampler, Extents2DF srcRegion, Extents2DF dstRegion)
        {
            _renderer.New<DrawTextureCommand>()->Set(Ref(texture), Ref(sampler), srcRegion, dstRegion);
            _renderer.QueueCommand();
        }'''

TP_DRAW_TEX_NEW = '''        public unsafe void DrawTexture(ITexture texture, ISampler sampler, Extents2DF srcRegion, Extents2DF dstRegion)
        {
            // HelperShader.DrawTexture overwrites uniform binding 1 directly on the main pipeline.
            if (_uniformSlots.Length > 1)
            {
                _uniformSlots[1].Valid = false;
            }

            _renderer.New<DrawTextureCommand>()->Set(Ref(texture), Ref(sampler), srcRegion, dstRegion);
            _renderer.QueueCommand();
        }'''

TP_SSBO_OLD = '''        public unsafe void SetStorageBuffers(ReadOnlySpan<BufferAssignment> buffers)
        {
            _renderer.New<SetStorageBuffersCommand>()->Set(_renderer.CopySpan(buffers));
            _renderer.QueueCommand();
        }'''

TP_SSBO_NEW = '''        public unsafe void SetStorageBuffers(ReadOnlySpan<BufferAssignment> buffers)
        {
            if (!buffers.IsEmpty)
            {
                buffers = FilterBufferAssignments(buffers, ref _storageSlots, passWrites: true);
                if (buffers.IsEmpty)
                {
                    return;
                }
            }

            _renderer.New<SetStorageBuffersCommand>()->Set(_renderer.CopySpan(buffers));
            _renderer.QueueCommand();
        }'''

TP_UBO_OLD = '''        public unsafe void SetUniformBuffers(ReadOnlySpan<BufferAssignment> buffers)
        {
            _renderer.New<SetUniformBuffersCommand>()->Set(_renderer.CopySpan(buffers));
            _renderer.QueueCommand();
        }'''

TP_UBO_NEW = '''        public unsafe void SetUniformBuffers(ReadOnlySpan<BufferAssignment> buffers)
        {
            if (!buffers.IsEmpty)
            {
                buffers = FilterBufferAssignments(buffers, ref _uniformSlots, passWrites: false);
                if (buffers.IsEmpty)
                {
                    return;
                }
            }

            _renderer.New<SetUniformBuffersCommand>()->Set(_renderer.CopySpan(buffers));
            _renderer.QueueCommand();
        }'''

# --- 4. Ryujinx.Graphics.GAL/Multithreading/BufferMap.cs ---

BMAP_OLD = '''        internal BufferHandle MapBuffer(BufferHandle handle)
        {
            // Maps a threaded buffer to a backend one.
            // Threaded buffers are returned on creation as the buffer
            // isn't actually created until the queue runs the command.

            lock (_bufferMap)
            {
                if (!_bufferMap.TryGetValue(handle, out BufferHandle result))
                {
                    result = BufferHandle.Null;
                }

                return result;
            }
        }'''

BMAP_NEW = '''        internal BufferHandle MapBuffer(BufferHandle handle)
        {
            // Maps a threaded buffer to a backend one.
            // Threaded buffers are returned on creation as the buffer
            // isn't actually created until the queue runs the command.
            if (handle == BufferHandle.Null)
            {
                return BufferHandle.Null;
            }

            lock (_bufferMap)
            {
                if (!_bufferMap.TryGetValue(handle, out BufferHandle result))
                {
                    result = BufferHandle.Null;
                }

                return result;
            }
        }'''

BMAP_RANGES_OLD = '''        internal Span<BufferRange> MapBufferRanges(Span<BufferRange> ranges)
        {
            // Rewrite the buffer ranges to point to the mapped handles.

            lock (_bufferMap)
            {
                for (int i = 0; i < ranges.Length; i++)
                {
                    ref BufferRange range = ref ranges[i];

                    if (!_bufferMap.TryGetValue(range.Handle, out BufferHandle result))
                    {
                        result = BufferHandle.Null;
                    }

                    range = new BufferRange(result, range.Offset, range.Size, range.Write);
                }
            }

            return ranges;
        }

        internal Span<BufferAssignment> MapBufferRanges(Span<BufferAssignment> ranges)
        {
            // Rewrite the buffer ranges to point to the mapped handles.

            lock (_bufferMap)
            {
                for (int i = 0; i < ranges.Length; i++)
                {
                    ref BufferAssignment assignment = ref ranges[i];
                    BufferRange range = assignment.Range;

                    if (!_bufferMap.TryGetValue(range.Handle, out BufferHandle result))
                    {
                        result = BufferHandle.Null;
                    }

                    assignment = new BufferAssignment(ranges[i].Binding, new BufferRange(result, range.Offset, range.Size, range.Write));
                }
            }

            return ranges;
        }

        internal Span<VertexBufferDescriptor> MapBufferRanges(Span<VertexBufferDescriptor> ranges)
        {
            // Rewrite the buffer ranges to point to the mapped handles.

            lock (_bufferMap)
            {
                for (int i = 0; i < ranges.Length; i++)
                {
                    BufferRange range = ranges[i].Buffer;

                    if (!_bufferMap.TryGetValue(range.Handle, out BufferHandle result))
                    {
                        result = BufferHandle.Null;
                    }

                    range = new BufferRange(result, range.Offset, range.Size, range.Write);

                    ranges[i] = new VertexBufferDescriptor(range, ranges[i].Stride, ranges[i].Divisor);
                }
            }

            return ranges;
        }'''

BMAP_RANGES_NEW = '''        internal Span<BufferRange> MapBufferRanges(Span<BufferRange> ranges)
        {
            // Rewrite the buffer ranges to point to the mapped handles.
            if (ranges.IsEmpty)
            {
                return ranges;
            }

            lock (_bufferMap)
            {
                for (int i = 0; i < ranges.Length; i++)
                {
                    ref BufferRange range = ref ranges[i];

                    if (range.Handle == BufferHandle.Null)
                    {
                        continue;
                    }

                    if (!_bufferMap.TryGetValue(range.Handle, out BufferHandle result))
                    {
                        result = BufferHandle.Null;
                    }

                    range = new BufferRange(result, range.Offset, range.Size, range.Write);
                }
            }

            return ranges;
        }

        internal Span<BufferAssignment> MapBufferRanges(Span<BufferAssignment> ranges)
        {
            // Rewrite the buffer ranges to point to the mapped handles.
            if (ranges.IsEmpty)
            {
                return ranges;
            }

            lock (_bufferMap)
            {
                for (int i = 0; i < ranges.Length; i++)
                {
                    ref BufferAssignment assignment = ref ranges[i];
                    BufferRange range = assignment.Range;

                    if (range.Handle == BufferHandle.Null)
                    {
                        continue;
                    }

                    if (!_bufferMap.TryGetValue(range.Handle, out BufferHandle result))
                    {
                        result = BufferHandle.Null;
                    }

                    assignment = new BufferAssignment(assignment.Binding, new BufferRange(result, range.Offset, range.Size, range.Write));
                }
            }

            return ranges;
        }

        internal Span<VertexBufferDescriptor> MapBufferRanges(Span<VertexBufferDescriptor> ranges)
        {
            // Rewrite the buffer ranges to point to the mapped handles.
            if (ranges.IsEmpty)
            {
                return ranges;
            }

            lock (_bufferMap)
            {
                for (int i = 0; i < ranges.Length; i++)
                {
                    BufferRange range = ranges[i].Buffer;

                    if (range.Handle == BufferHandle.Null)
                    {
                        continue;
                    }

                    if (!_bufferMap.TryGetValue(range.Handle, out BufferHandle result))
                    {
                        result = BufferHandle.Null;
                    }

                    range = new BufferRange(result, range.Offset, range.Size, range.Write);

                    ranges[i] = new VertexBufferDescriptor(range, ranges[i].Stride, ranges[i].Divisor);
                }
            }

            return ranges;
        }'''

# --- 5. Ryujinx.Graphics.Vulkan/BufferUsageBitmap.cs ---

BUB_OLD = '''namespace Ryujinx.Graphics.Vulkan
{
    internal class BufferUsageBitmap
    {
        private readonly BitMap _bitmap;
        private readonly int _size;
        private readonly int _granularity;
        private readonly int _bits;
        private readonly int _writeBitOffset;

        private readonly int _intsPerCb;
        private readonly int _bitsPerCb;

        public BufferUsageBitmap(int size, int granularity)
        {
            _size = size;
            _granularity = granularity;

            // There are two sets of bits - one for read tracking, and the other for write.
            int bits = (size + (granularity - 1)) / granularity;
            _writeBitOffset = bits;
            _bits = bits << 1;

            _intsPerCb = (_bits + (BitMap.IntSize - 1)) / BitMap.IntSize;
            _bitsPerCb = _intsPerCb * BitMap.IntSize;

            _bitmap = new BitMap(_bitsPerCb * CommandBufferPool.MaxCommandBuffers);
        }

        public void Add(int cbIndex, int offset, int size, bool write)
        {
            if (size == 0)
            {
                return;
            }

            // Some usages can be out of bounds (vertex buffer on amd), so bound if necessary.
            if (offset + size > _size)
            {
                size = _size - offset;
            }

            int cbBase = cbIndex * _bitsPerCb + (write ? _writeBitOffset : 0);
            int start = cbBase + offset / _granularity;
            int end = cbBase + (offset + size - 1) / _granularity;

            _bitmap.SetRange(start, end);
        }

        public bool OverlapsWith(int cbIndex, int offset, int size, bool write = false)
        {
            if (size == 0)
            {
                return false;
            }

            int cbBase = cbIndex * _bitsPerCb + (write ? _writeBitOffset : 0);
            int start = cbBase + offset / _granularity;
            int end = cbBase + (offset + size - 1) / _granularity;

            return _bitmap.IsSet(start, end);
        }

        public bool OverlapsWith(int offset, int size, bool write)
        {
            if (size == 0)
            {
                return false;
            }

            int start = offset / _granularity;
            int end = (offset + size - 1) / _granularity;

            for (int i = 0; i < CommandBufferPool.MaxCommandBuffers; i++)
            {
                int cbBase = i * _bitsPerCb + (write ? _writeBitOffset : 0);

                if (_bitmap.IsSet(cbBase + start, cbBase + end))
                {
                    return true;
                }
            }

            return false;
        }

        public void Clear(int cbIndex)
        {
            _bitmap.ClearInt(cbIndex * _intsPerCb, (cbIndex + 1) * _intsPerCb - 1);
        }
    }
}'''

BUB_NEW = '''using System.Numerics;
using System.Threading;

namespace Ryujinx.Graphics.Vulkan
{
    internal class BufferUsageBitmap
    {
        private readonly BitMap _bitmap;
        private readonly int _size;
        private readonly int _granularity;
        private readonly int _granularityShift;
        private readonly int _bits;
        private readonly int _writeBitOffset;

        private readonly int _intsPerCb;
        private readonly int _bitsPerCb;

        // RewindBox (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): bitmasks of command buffers
        // (MaxCommandBuffers == 16) with recorded read or write ranges for O(1) idle/read-only queries and clears.
        private uint _readCbMask;
        private uint _writeCbMask;

        public BufferUsageBitmap(int size, int granularity)
        {
            _size = size;
            _granularity = granularity;
            _granularityShift = BitOperations.IsPow2((uint)granularity) ? BitOperations.TrailingZeroCount((uint)granularity) : -1;

            // There are two sets of bits - one for read tracking, and the other for write.
            int bits = (size + (granularity - 1)) / granularity;
            _writeBitOffset = bits;
            _bits = bits << 1;

            _intsPerCb = (_bits + (BitMap.IntSize - 1)) / BitMap.IntSize;
            _bitsPerCb = _intsPerCb * BitMap.IntSize;

            _bitmap = new BitMap(_bitsPerCb * CommandBufferPool.MaxCommandBuffers);
        }

        private int ToUnit(int value)
        {
            return _granularityShift >= 0 ? value >> _granularityShift : value / _granularity;
        }

        public void Add(int cbIndex, int offset, int size, bool write)
        {
            if (size == 0)
            {
                return;
            }

            // Some usages can be out of bounds (vertex buffer on amd), so bound if necessary.
            if (offset + size > _size)
            {
                size = _size - offset;
                if (size <= 0)
                {
                    return;
                }
            }

            uint bit = 1u << cbIndex;
            if (write)
            {
                if ((Volatile.Read(ref _writeCbMask) & bit) == 0)
                {
                    Interlocked.Or(ref _writeCbMask, bit);
                }
            }
            else if ((Volatile.Read(ref _readCbMask) & bit) == 0)
            {
                Interlocked.Or(ref _readCbMask, bit);
            }

            int cbBase = cbIndex * _bitsPerCb + (write ? _writeBitOffset : 0);
            int start = cbBase + ToUnit(offset);
            int end = cbBase + ToUnit(offset + size - 1);

            _bitmap.SetRange(start, end);
        }

        public bool OverlapsWith(int cbIndex, int offset, int size, bool write = false)
        {
            if (size == 0)
            {
                return false;
            }

            uint mask = write ? Volatile.Read(ref _writeCbMask) : Volatile.Read(ref _readCbMask);
            if ((mask & (1u << cbIndex)) == 0)
            {
                return false;
            }

            int cbBase = cbIndex * _bitsPerCb + (write ? _writeBitOffset : 0);
            int start = cbBase + ToUnit(offset);
            int end = cbBase + ToUnit(offset + size - 1);

            return _bitmap.IsSet(start, end);
        }

        public bool OverlapsWith(int offset, int size, bool write)
        {
            if (size == 0)
            {
                return false;
            }

            uint mask = write ? Volatile.Read(ref _writeCbMask) : Volatile.Read(ref _readCbMask);
            if (mask == 0)
            {
                return false;
            }

            int start = ToUnit(offset);
            int end = ToUnit(offset + size - 1);
            int writeOffset = write ? _writeBitOffset : 0;

            while (mask != 0)
            {
                int i = BitOperations.TrailingZeroCount(mask);
                mask &= mask - 1;

                int cbBase = i * _bitsPerCb + writeOffset;

                if (_bitmap.IsSet(cbBase + start, cbBase + end))
                {
                    return true;
                }
            }

            return false;
        }

        public void Clear(int cbIndex)
        {
            uint bit = 1u << cbIndex;
            if (((Volatile.Read(ref _readCbMask) | Volatile.Read(ref _writeCbMask)) & bit) == 0)
            {
                return;
            }

            _bitmap.ClearInt(cbIndex * _intsPerCb, (cbIndex + 1) * _intsPerCb - 1);

            if ((Volatile.Read(ref _readCbMask) & bit) != 0)
            {
                Interlocked.And(ref _readCbMask, ~bit);
            }

            if ((Volatile.Read(ref _writeCbMask) & bit) != 0)
            {
                Interlocked.And(ref _writeCbMask, ~bit);
            }
        }
    }
}'''

# --- 6. Ryujinx.Graphics.Vulkan/VertexBufferState.cs ---

VBS_FIELDS_OLD = '''        private readonly int _offset;
        private readonly int _size;
        private readonly int _stride;

        private readonly BufferHandle _handle;
        private Auto<DisposableBuffer> _buffer;

        internal readonly int DescriptorIndex;'''

VBS_FIELDS_NEW = '''        private int _offset;
        private int _size;
        private int _stride;

        private readonly BufferHandle _handle;
        private Auto<DisposableBuffer> _buffer;

        internal int DescriptorIndex;'''

VBS_UPDATE_OLD = '''        public readonly bool Matches(Auto<DisposableBuffer> buffer, int descriptorIndex, int offset, int size, int stride = 0)
        {
            return _buffer == buffer && DescriptorIndex == descriptorIndex && _offset == offset && _size == size && _stride == stride;
        }'''

VBS_UPDATE_NEW = '''        public readonly bool Matches(Auto<DisposableBuffer> buffer, int descriptorIndex, int offset, int size, int stride = 0)
        {
            return _buffer == buffer && DescriptorIndex == descriptorIndex && _offset == offset && _size == size && _stride == stride;
        }

        // RewindBox (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): update an aligned binding
        // in place when the backing Auto<DisposableBuffer> is identical, avoiding Interlocked Dec + Inc per draw.
        public bool TryUpdateSameBuffer(Auto<DisposableBuffer> buffer, int descriptorIndex, int offset, int size, int stride = 0)
        {
            if (_handle != BufferHandle.Null || !ReferenceEquals(_buffer, buffer))
            {
                return false;
            }

            DescriptorIndex = descriptorIndex;
            _offset = offset;
            _size = size;
            _stride = stride;
            return true;
        }'''

# --- 7. Ryujinx.Graphics.Vulkan/RenderPassCacheKey.cs ---

RPK_OLD = '''using System;
using System.Linq;

namespace Ryujinx.Graphics.Vulkan
{
    internal readonly struct RenderPassCacheKey : IRefEquatable<RenderPassCacheKey>
    {
        private readonly TextureView _depthStencil;
        private readonly TextureView[] _colors;

        public RenderPassCacheKey(TextureView depthStencil, TextureView[] colors)
        {
            _depthStencil = depthStencil;
            _colors = colors;
        }

        public override int GetHashCode()
        {
            HashCode hc = new();

            hc.Add(_depthStencil);

            if (_colors != null)
            {
                foreach (TextureView color in _colors)
                {
                    hc.Add(color);
                }
            }

            return hc.ToHashCode();
        }

        public bool Equals(ref RenderPassCacheKey other)
        {
            bool colorsNull = _colors == null;
            bool otherNull = other._colors == null;
            return other._depthStencil == _depthStencil &&
                colorsNull == otherNull &&
                (colorsNull || other._colors.SequenceEqual(_colors));
        }
    }
}'''

RPK_NEW = '''using System;

namespace Ryujinx.Graphics.Vulkan
{
    internal readonly struct RenderPassCacheKey : IRefEquatable<RenderPassCacheKey>
    {
        private readonly TextureView _depthStencil;
        private readonly TextureView[] _colors;

        public RenderPassCacheKey(TextureView depthStencil, TextureView[] colors)
        {
            _depthStencil = depthStencil;
            _colors = colors;
        }

        public override int GetHashCode()
        {
            HashCode hc = new();

            hc.Add(_depthStencil);

            TextureView[] colors = _colors;
            if (colors != null)
            {
                for (int i = 0; i < colors.Length; i++)
                {
                    hc.Add(colors[i]);
                }
            }

            return hc.ToHashCode();
        }

        public bool Equals(ref RenderPassCacheKey other)
        {
            if (!ReferenceEquals(other._depthStencil, _depthStencil))
            {
                return false;
            }

            TextureView[] colors = _colors;
            TextureView[] otherColors = other._colors;
            if (ReferenceEquals(colors, otherColors))
            {
                return true;
            }

            if (colors == null || otherColors == null || colors.Length != otherColors.Length)
            {
                return false;
            }

            // RewindBox (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): avoid LINQ SequenceEqual.
            for (int i = 0; i < colors.Length; i++)
            {
                if (!ReferenceEquals(colors[i], otherColors[i]))
                {
                    return false;
                }
            }

            return true;
        }
    }
}'''

# --- 8. Ryujinx.Graphics.Vulkan/FramebufferParams.cs ---

FBP_OLD = '''            TextureView view = _colors[0];
            return view is { Valid: true } && ReferenceEquals(_attachments[0], view.GetImageViewForAttachment()) &&
                Width == (uint)view.Width && Height == (uint)view.Height && Layers == (uint)view.Layers &&
                AttachmentFormats[0] == view.VkFormat && AttachmentSamples[0] == (uint)view.Info.Samples;
        }'''

FBP_NEW = '''            TextureView view = _colors[0];
            return view is { Valid: true } && ReferenceEquals(_attachments[0], view.GetImageViewForAttachment()) &&
                Width == (uint)view.Width && Height == (uint)view.Height && Layers == (uint)view.Layers &&
                AttachmentFormats[0] == view.VkFormat && AttachmentSamples[0] == (uint)view.Info.Samples;
        }

        // RewindBox (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): generalizes single-color
        // target identity to Color+Depth, MRT+Depth, and Depth-only passes with exact attachment, extent, format,
        // sample, and no-duplicate-color-attachment verification.
        internal bool MatchesTargets(ReadOnlySpan<ITexture> colors, ITexture depthStencil)
        {
            if (AttachmentsCount <= 0 || colors.Length != _totalCount)
            {
                return false;
            }

            TextureView dsView = depthStencil as TextureView;
            if (dsView is { Valid: true })
            {
                if (!HasDepthStencil || !ReferenceEquals(dsView, _depthStencil))
                {
                    return false;
                }
            }
            else if (HasDepthStencil || _depthStencil != null)
            {
                return false;
            }

            if (colors.Length > 0)
            {
                if (_colorsCanonical == null || _colorsCanonical.Length < colors.Length)
                {
                    return false;
                }

                for (int i = 0; i < colors.Length; i++)
                {
                    TextureView cv = colors[i] as TextureView;
                    TextureView expected = _colorsCanonical[i];
                    if (cv is { Valid: true })
                    {
                        if (!ReferenceEquals(cv, expected))
                        {
                            return false;
                        }
                    }
                    else if (expected != null)
                    {
                        return false;
                    }
                }
            }

            uint width = uint.MaxValue;
            uint height = uint.MaxValue;
            uint layers = uint.MaxValue;

            int colorCount = ColorAttachmentsCount;
            if (colorCount > 0)
            {
                if (_colors == null || _colors.Length < colorCount)
                {
                    return false;
                }

                for (int i = 0; i < colorCount; i++)
                {
                    TextureView view = _colors[i];
                    if (view is not { Valid: true } ||
                        !ReferenceEquals(_attachments[i], view.GetImageViewForAttachment()) ||
                        AttachmentFormats[i] != view.VkFormat ||
                        AttachmentSamples[i] != (uint)view.Info.Samples)
                    {
                        return false;
                    }

                    // Keep TBDR duplicate-attachment write-mask filtering on the full SetRenderTargetsInternal path.
                    for (int j = 0; j < i; j++)
                    {
                        if (ReferenceEquals(view, _colors[j]))
                        {
                            return false;
                        }
                    }

                    width = Math.Min(width, (uint)view.Width);
                    height = Math.Min(height, (uint)view.Height);
                    layers = Math.Min(layers, (uint)view.Layers);
                }
            }

            if (HasDepthStencil)
            {
                int dsIdx = AttachmentsCount - 1;
                TextureView view = _depthStencil;
                if (view is not { Valid: true } ||
                    !ReferenceEquals(_attachments[dsIdx], view.GetImageViewForAttachment()) ||
                    AttachmentFormats[dsIdx] != view.VkFormat ||
                    AttachmentSamples[dsIdx] != (uint)view.Info.Samples)
                {
                    return false;
                }

                width = Math.Min(width, (uint)view.Width);
                height = Math.Min(height, (uint)view.Height);
                layers = Math.Min(layers, (uint)view.Layers);
            }

            return Width == width && Height == height && Layers == layers;
        }'''

# --- 9. Ryujinx.Graphics.Vulkan/PipelineBase.cs ---

PB_SRT_OLD = '''        public void SetRenderTargets(Span<ITexture> colors, ITexture depthStencil)
        {
            // No actual attachment transition: a live, single-color pass, exact view/extent/format/sample identity,
            // no query, conditional render, transform feedback, feedback loop, write mask alias or skipped draw.
            // Preserve binding barrier re-evaluation and optional flush policy, never suppress an explicit sync.
            if (Gd.IsMoltenVk && IsMainPipeline && RenderPassActive && CanKeepIdenticalColorPass &&
                !_framebufferUsingColorWriteMask && !_tfEnabled && _feedbackLoop == 0 &&
                _newState.FeedbackLoopAspects == FeedbackLoopAspects.None &&
                _renderPassHadSuccessfulDraw && !_renderPassHadSkippedDraw &&
                FramebufferParams.MatchesSingleColorTarget(colors, depthStencil))
            {
                _bindingBarriersDirty = true;
                UpdatePassDepthStencil();
                SignalAttachmentChange();
                return;
            }

            _framebufferUsingColorWriteMask = false;
            SetRenderTargetsInternal(colors, depthStencil, Gd.IsTBDR);
        }'''

PB_SRT_NEW = '''        public void SetRenderTargets(Span<ITexture> colors, ITexture depthStencil)
        {
            // RewindBox (adapt_render_target_reuse_buffer_binding_deltas_and_bitmap_masks): preserve active and
            // inactive passes when every color and depth-stencil attachment matches identically (including
            // Color+Depth, MRT+Depth, and Depth-only passes) without duplicate color targets or write-mask aliasing.
            if (IsMainPipeline &&
                !_framebufferUsingColorWriteMask &&
                _feedbackLoop == 0 &&
                _newState.FeedbackLoopAspects == FeedbackLoopAspects.None &&
                FramebufferParams != null)
            {
                if (RenderPassActive)
                {
                    if (Gd.IsMoltenVk && CanKeepIdenticalColorPass &&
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
                }
            }

            _framebufferUsingColorWriteMask = false;
            SetRenderTargetsInternal(colors, depthStencil, Gd.IsTBDR);
        }'''

PB_SVB_PREPASS_OLD = '''            ulong vertexHandleSent = 0;

            for (int i = 0; i < count; i++)
            {
                if (vertexBuffers[i].Buffer.Handle != BufferHandle.Null)
                {
                    vertexHandleSent |= 1UL << (i + 1);
                }
            }

            ClearVertexHandleRecords(_vertexHandleRecorded & ~vertexHandleSent);
            _vertexHandleRecorded &= vertexHandleSent;'''

PB_SVB_PREPASS_NEW = '''            if (_vertexHandleRecorded != 0)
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
            }'''

PB_SVB_REUSE_OLD = '''                        if (Gd.Capabilities.VertexBufferAlignment < 2 &&
                            (vertexBuffer.Stride % FormatExtensions.MaxBufferFormatScalarSize) == 0)
                        {
                            if (!buffer.Matches(vb, descriptorIndex, vertexBuffer.Buffer.Offset, vbSize, vertexBuffer.Stride))
                            {
                                buffer.Dispose();

                                buffer = new VertexBufferState(
                                    vb,
                                    descriptorIndex,
                                    vertexBuffer.Buffer.Offset,
                                    vbSize,
                                    vertexBuffer.Stride);

                                buffer.BindVertexBuffer(Gd, Cbs, (uint)binding, ref _newState, _vertexBufferUpdater);
                            }
                        }'''

PB_SVB_REUSE_NEW = '''                        if (Gd.Capabilities.VertexBufferAlignment < 2 &&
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
                        }'''


def _sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def apply(source):
    for rel, expected in BASELINE.items():
        actual = _sha(source / rel)
        assert actual == expected, f'{rel}: expected {expected}, got {actual}'

    gpu_bm = source / GPU_BUFFER_MANAGER
    once(gpu_bm, BM_USING_OLD, BM_USING_NEW)
    once(gpu_bm, BM_SET_IB_OLD, BM_SET_IB_NEW)
    once(gpu_bm, BM_SET_VB_OLD, BM_SET_VB_NEW)
    once(gpu_bm, BM_SET_UBO_OLD, BM_SET_UBO_NEW)
    once(gpu_bm, BM_COMMIT_VB_OLD, BM_COMMIT_VB_NEW)

    threaded_renderer = source / THREADED_RENDERER
    once(threaded_renderer, TR_DEL_OLD, TR_DEL_NEW)

    threaded_pipeline = source / THREADED_PIPELINE
    once(threaded_pipeline, TP_FIELDS_OLD, TP_FIELDS_NEW)
    once(threaded_pipeline, TP_DRAW_TEX_OLD, TP_DRAW_TEX_NEW)
    once(threaded_pipeline, TP_SSBO_OLD, TP_SSBO_NEW)
    once(threaded_pipeline, TP_UBO_OLD, TP_UBO_NEW)

    buffer_map = source / BUFFER_MAP
    once(buffer_map, BMAP_OLD, BMAP_NEW)
    once(buffer_map, BMAP_RANGES_OLD, BMAP_RANGES_NEW)

    bitmap = source / BUFFER_USAGE_BITMAP
    once(bitmap, BUB_OLD, BUB_NEW)

    vbs = source / VERTEX_BUFFER_STATE
    once(vbs, VBS_FIELDS_OLD, VBS_FIELDS_NEW)
    once(vbs, VBS_UPDATE_OLD, VBS_UPDATE_NEW)

    rpk = source / RENDER_PASS_KEY
    once(rpk, RPK_OLD, RPK_NEW)

    fbp = source / FRAMEBUFFER_PARAMS
    once(fbp, FBP_OLD, FBP_NEW)

    pb = source / PIPELINE_BASE
    once(pb, PB_SRT_OLD, PB_SRT_NEW)
    once(pb, PB_SVB_PREPASS_OLD, PB_SVB_PREPASS_NEW)
    once(pb, PB_SVB_REUSE_OLD, PB_SVB_REUSE_NEW)

    return [
        gpu_bm,
        threaded_renderer,
        threaded_pipeline,
        buffer_map,
        bitmap,
        vbs,
        rpk,
        fbp,
        pb,
    ]
