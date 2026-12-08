"""Lot 28: Canonicalize MoltenVK dynamic vertex input pipeline keys, inline Auto<T>.Get fast path, and reuse GPU scratch arrays.

Root causes proven by physical iPhone IPA 902 (segment 6, Hogwarts Legacy 0100f7e00c70e000, pid 4915):

1. PipelineState.cs, PipelineBase.cs, ShaderCollection.cs (40 of 51 non-first late pipeline variants = 78%, 6,597 ms
   differing only in vertex input):
   - On MoltenVK with VK_EXT_extended_dynamic_state, every graphics pipeline declares
     VK_DYNAMIC_STATE_VERTEX_INPUT_BINDING_STRIDE (PipelineState.cs:1308) and VertexBufferUpdater always supplies
     runtime strides via vkCmdBindVertexBuffers2 (VertexBufferUpdater.cs:56). In MoltenVK MVKPipeline.mm, any
     non-zero binding stride compiles with MTLBufferLayoutStrideDynamic (ignoring the static numeric stride), while
     Stride == 0 selects MTLVertexStepFunctionConstant.
   - However, PipelineUid still keyed unreferenced vertex buffer bindings (which CreateGraphicsPipeline only
     compacted after lookup) and distinct valid non-zero strides, triggering redundant ~200 ms Metal PSO compiles
     and missing warm-ups/replays.
   - Fix: add PipelineState.CanonicalizeVertexInput(VulkanRenderer gd) on MoltenVK + SupportsExtendedDynamicState
     (excluding tessellation / PatchList) to remove unreferenced vertex bindings (including attribute-less draws),
     canonicalize valid non-zero strides (>= max attribute end -> 4-byte-aligned max(4, alignUp4(maxAttrEnd))) while
     preserving Stride == 0 (MTLVertexStepFunctionConstant) and truncated strides (< maxAttrEnd for
     UpdateVertexAttributeDescriptions), sort bindings by ascending Binding, and clear trailing slots for
     deterministic PipelineBuildKey hashing. Apply symmetrically on:
     (a) PipelineBase.CreatePipeline (on a local copy so _newState is never mutated for SetVertexBuffers /
         VertexBufferState.BindVertexBuffer), both background and legacy paths;
     (b) ShaderCollection.GetInitialGraphicsPipelineKey (after setting HasTessellationControlShader);
     (c) ShaderCollection.CreateBackgroundGraphicsPipeline (after setting HasTessellationControlShader);
     (d) ShaderCollection.Schedule (variant journal replay, so older disk records canonicalize on load).

2. Auto.cs (> 3 million Auto<T>.Get(cbs) calls per 5 s across DescriptorSetUpdater, VertexBufferState, PipelineBase):
   - Auto<T>.Get(CommandBufferScoped cbs) was not inlined and unconditionally called AddCommandBufferDependencies
     even when _cbOwnership.IsSet(cbs.CommandBufferIndex) was already true (> 99.5% of calls).
   - Fix: mark Auto<T>.Get(cbs), Auto<T>.Get(cbs, offset, size, write), GetUnsafe, and HasCommandBufferDependency
     with AggressiveInlining, guard AddCommandBufferDependencies with !_cbOwnership.IsSet(cbs.CommandBufferIndex),
     and mark AddCommandBufferDependencies NoInlining while leaving its body intact.

3. Ryujinx.Graphics.Gpu/Memory/BufferManager.cs & BufferCache.cs (per-commit and overlap-lookup heap allocations):
   - BufferManager.CommitBufferTextureBindings allocated `new ITexture[1]` on every commit with buffer texture/image
     arrays even though SetTextures/SetImages copy element 0 synchronously. Reuse a cleared field `_singleTextureArray`.
   - BufferCache.CreateMultiRangeBufferImpl and GetMultiRangeBuffer allocated `new MultiRangeBuffer[10]` on overlap
     lookups. Reuse a cleared field `_multiRangeOverlaps` on those non-reentrant lookups (keeping
     RecreateMultiRangeBuffers local for reentrancy safety).

No physical iPhone FPS, pipeline-stall, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

PIPELINE_STATE = 'src/Ryujinx.Graphics.Vulkan/PipelineState.cs'
PIPELINE_BASE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
AUTO = 'src/Ryujinx.Graphics.Vulkan/Auto.cs'
GPU_BUFFER_MANAGER = 'src/Ryujinx.Graphics.Gpu/Memory/BufferManager.cs'
GPU_BUFFER_CACHE = 'src/Ryujinx.Graphics.Gpu/Memory/BufferCache.cs'

BASELINE = {
    PIPELINE_STATE: '11f46ca8ebe9ec5ec2ea2eaf2608787a6ea3610d001de127a7ce30b7b216c713',
    PIPELINE_BASE: 'f9c2d1c2b3333b4b8df8daa392f35ba3450207124781aa36ff68835038a9b37b',
    SHADER_COLLECTION: '14032c45789797485fc59b400f132c3c114c6e008bebb322a61b4c5fa84cd271',
    AUTO: '72aa2a2cf1edbd45fb7351e6266e0479775048d0048e713161dfc2697d46c88b',
    GPU_BUFFER_MANAGER: '476c650dc1d2ee7bdf278743c907db2ded5e30c1be4a367cde6f45949ad4c4e5',
    GPU_BUFFER_CACHE: '14c05b63820f3e4078c631b626655a1298614c0754afdf15bb79ba58d4c466dc',
}

# 1. PipelineState.cs: CanonicalizeVertexInput
PS_CLEAR_OLD = '''        internal void ClearDynamicDepthStencilCull()
        {
            Internal.Id6 &= ~DynamicDepthStencilCullBits;
        }'''

PS_CLEAR_NEW = '''        internal void ClearDynamicDepthStencilCull()
        {
            Internal.Id6 &= ~DynamicDepthStencilCullBits;
        }

        // RewindBox (adapt_vertex_canonical_key_inline_auto_and_gpu_allocs): on MoltenVK with
        // VK_EXT_extended_dynamic_state, every graphics pipeline declares VK_DYNAMIC_STATE_VERTEX_INPUT_BINDING_STRIDE
        // and VertexBufferUpdater always supplies runtime strides through vkCmdBindVertexBuffers2. Compact
        // unreferenced vertex bindings (including attribute-less draws), canonicalize valid non-zero strides
        // (>= max attribute end) to a deterministic 4-byte-aligned stride while preserving Stride == 0
        // (MTLVertexStepFunctionConstant) and truncated strides (< max attribute end for
        // UpdateVertexAttributeDescriptions), sort by Binding, and clear trailing slots so PipelineUid and
        // PipelineBuildKey share one Metal PSO across draws differing only in unused bindings or dynamic strides.
        internal void CanonicalizeVertexInput(VulkanRenderer gd)
        {
            if (!gd.IsMoltenVk ||
                !gd.Capabilities.SupportsExtendedDynamicState ||
                HasTessellationControlShader ||
                Topology == PrimitiveTopology.PatchList)
            {
                return;
            }

            uint attrCount = VertexAttributeDescriptionsCount;
            uint bindingCount = VertexBindingDescriptionsCount;

            if (bindingCount == 0 ||
                attrCount > Constants.MaxVertexAttributes ||
                bindingCount > Constants.MaxVertexBuffers + 1)
            {
                return;
            }

            ReadOnlySpan<VertexInputAttributeDescription> attrs = Internal.VertexAttributeDescriptions.AsSpan();
            Span<VertexInputBindingDescription> bindings = Internal.VertexBindingDescriptions.AsSpan();
            Span<ulong> maxAttrEnd = stackalloc ulong[64];
            maxAttrEnd.Clear();
            ulong usedMask = 0;

            for (int i = 0; i < (int)attrCount; i++)
            {
                VertexInputAttributeDescription attr = attrs[i];
                uint b = attr.Binding;

                if (b >= 64)
                {
                    return;
                }

                usedMask |= 1UL << (int)b;
                ulong end = (ulong)attr.Offset + (ulong)FormatTable.GetAttributeFormatSize(attr.Format);

                if (end > maxAttrEnd[(int)b])
                {
                    maxAttrEnd[(int)b] = end;
                }
            }

            Span<VertexInputBindingDescription> compact = stackalloc VertexInputBindingDescription[Constants.MaxVertexBuffers + 1];
            ulong foundMask = 0;
            int compactCount = 0;

            for (int i = 0; i < (int)bindingCount; i++)
            {
                VertexInputBindingDescription binding = bindings[i];
                uint b = binding.Binding;

                if (b >= 64)
                {
                    return;
                }

                ulong bit = 1UL << (int)b;

                if ((usedMask & bit) == 0)
                {
                    continue;
                }

                if ((foundMask & bit) != 0)
                {
                    return;
                }

                foundMask |= bit;

                if (binding.Stride != 0 && (ulong)binding.Stride >= maxAttrEnd[(int)b])
                {
                    ulong canonicalStride = Math.Max(4UL, (maxAttrEnd[(int)b] + 3UL) & ~3UL);

                    if (canonicalStride <= uint.MaxValue)
                    {
                        binding.Stride = (uint)canonicalStride;
                    }
                }

                int insert = compactCount++;

                while (insert > 0 && compact[insert - 1].Binding > binding.Binding)
                {
                    compact[insert] = compact[insert - 1];
                    insert--;
                }

                compact[insert] = binding;
            }

            if (foundMask != usedMask)
            {
                return;
            }

            for (int i = 0; i < compactCount; i++)
            {
                bindings[i] = compact[i];
            }

            bindings[compactCount..].Clear();
            VertexBindingDescriptionsCount = (uint)compactCount;
        }'''

# 2. PipelineBase.cs: canonicalize local copy on legacy and background graphics paths
PB_LEGACY_OLD = '''                Auto<DisposablePipeline> legacyPipeline = pbp == PipelineBindPoint.Compute
                    ? _newState.CreateComputePipeline(Gd, Device, _program, PipelineCache)
                    : _newState.CreateGraphicsPipeline(Gd, Device, _program, PipelineCache, _renderPass.Get(Cbs).Value);'''

PB_LEGACY_NEW = '''                Auto<DisposablePipeline> legacyPipeline;

                if (pbp == PipelineBindPoint.Compute)
                {
                    legacyPipeline = _newState.CreateComputePipeline(Gd, Device, _program, PipelineCache);
                }
                else
                {
                    // RewindBox (adapt_vertex_canonical_key_inline_auto_and_gpu_allocs): canonicalize a local copy
                    // without mutating _newState (SetVertexBuffers / VertexBufferState still read live guest bindings).
                    PipelineState canonicalState = _newState;
                    canonicalState.CanonicalizeVertexInput(Gd);
                    legacyPipeline = canonicalState.CreateGraphicsPipeline(Gd, Device, _program, PipelineCache, _renderPass.Get(Cbs).Value);
                }'''

PB_BG_OLD = '''                else
                {
                    ref PipelineUid key = ref _newState.Internal;

                    if (!_program.TryGetGraphicsPipeline(ref key, out pipeline))
                    {
                        Auto<DisposableRenderPass> renderPass = _renderPass;
                        long lateStart = System.Diagnostics.Stopwatch.GetTimestamp(); // RewindBox (adapt_pipeline_variant_replay)
                        bool lateJoined = false;

                        if (!canSkipForBackgroundCompile)
                        {
                            _program.TryWaitForBackgroundGraphicsPipeline(
                                ref key,
                                Timeout.Infinite,
                                out pipeline);
                            lateJoined = pipeline != null;
                        }

                        // RewindBox (adapt_render_thread_compile_relief): a draw that may skip no longer creates its
                        // pipeline here. The driver compiled the cached library and the Metal state on this thread
                        // whatever the "fail on compile required" flag (IPA 821, Hogwarts Legacy: 24 s of 174 s).

                        // RewindBox (adapt_queued_variant_record): a draw that will skip hands its framebuffer: the state is
                        // recorded for the next launch once built. A draw that will wait hands none and notes it itself.
                        if (pipeline == null &&
                            canSkipForBackgroundCompile &&
                            _program.QueueBackgroundGraphicsPipeline(
                                ref _newState, renderPass, waitForBackgroundGraphicsPipeline ? null : FramebufferParams))
                        {
                            if (!waitForBackgroundGraphicsPipeline)
                            {
                                // RewindBox (adapt_render_thread_compile_relief): the compile is queued (demanded). Wait
                                // for it within the allowance, so a pipeline that is quick to obtain is drawn in its frame;
                                // otherwise skip. Nothing is compiled on this thread.
                                int shortWaitMs = SkippableDrawWait.Take();

                                if (shortWaitMs > 0)
                                {
                                    long shortWaitStart = RenderStageTimer.Now();
                                    _program.TryWaitBrieflyForQueuedGraphicsPipeline(ref key, shortWaitMs, out pipeline);
                                    SkippableDrawWait.Spend(RenderStageTimer.Now() - shortWaitStart, pipeline != null);
                                }

                                if (pipeline == null)
                                {
                                    _renderPassHadSkippedDraw = true;
                                    RenderStageTimer.AsyncSkips++; // RewindBox (adapt_pipeline_failure_identity)
                                    RenderStageTimer.AsyncQueuedSkips++; // RewindBox (adapt_queued_variant_record)
                                    return false;
                                }
                            }
                            else if (!_program.TryWaitForBackgroundGraphicsPipeline(
                                ref key,
                                Timeout.Infinite,
                                out pipeline))
                            {
                                pipeline = _newState.CreateGraphicsPipeline(
                                    Gd,
                                    Device,
                                    _program,
                                    PipelineCache,
                                    renderPass.Get(Cbs).Value);
                            }
                        }
                        else if (pipeline == null)
                        {
                            pipeline = _newState.CreateGraphicsPipeline(Gd, Device, _program, PipelineCache, renderPass.Get(Cbs).Value);
                        }

                        // RewindBox (adapt_pipeline_variant_replay): a state this program had not built: recorded for the next launch.
                        if (pipeline != null)
                        {
                            _program.NoteLateVariant(
                                ref _newState, FramebufferParams, System.Diagnostics.Stopwatch.GetElapsedTime(lateStart), lateJoined,
                                pipeline.GetUnsafe().Value.Handle);
                        }
                    }
                }'''

PB_BG_NEW = '''                else
                {
                    // RewindBox (adapt_vertex_canonical_key_inline_auto_and_gpu_allocs): canonicalize a local copy
                    // for lookup, background queueing, synchronous creation, and variant journaling without mutating
                    // _newState (whose Stages NativeArray stays owned by _newState and is cloned by background queue).
                    PipelineState canonicalState = _newState;
                    canonicalState.CanonicalizeVertexInput(Gd);
                    ref PipelineUid key = ref canonicalState.Internal;

                    if (!_program.TryGetGraphicsPipeline(ref key, out pipeline))
                    {
                        Auto<DisposableRenderPass> renderPass = _renderPass;
                        long lateStart = System.Diagnostics.Stopwatch.GetTimestamp(); // RewindBox (adapt_pipeline_variant_replay)
                        bool lateJoined = false;

                        if (!canSkipForBackgroundCompile)
                        {
                            _program.TryWaitForBackgroundGraphicsPipeline(
                                ref key,
                                Timeout.Infinite,
                                out pipeline);
                            lateJoined = pipeline != null;
                        }

                        // RewindBox (adapt_render_thread_compile_relief): a draw that may skip no longer creates its
                        // pipeline here. The driver compiled the cached library and the Metal state on this thread
                        // whatever the "fail on compile required" flag (IPA 821, Hogwarts Legacy: 24 s of 174 s).

                        // RewindBox (adapt_queued_variant_record): a draw that will skip hands its framebuffer: the state is
                        // recorded for the next launch once built. A draw that will wait hands none and notes it itself.
                        if (pipeline == null &&
                            canSkipForBackgroundCompile &&
                            _program.QueueBackgroundGraphicsPipeline(
                                ref canonicalState, renderPass, waitForBackgroundGraphicsPipeline ? null : FramebufferParams))
                        {
                            if (!waitForBackgroundGraphicsPipeline)
                            {
                                // RewindBox (adapt_render_thread_compile_relief): the compile is queued (demanded). Wait
                                // for it within the allowance, so a pipeline that is quick to obtain is drawn in its frame;
                                // otherwise skip. Nothing is compiled on this thread.
                                int shortWaitMs = SkippableDrawWait.Take();

                                if (shortWaitMs > 0)
                                {
                                    long shortWaitStart = RenderStageTimer.Now();
                                    _program.TryWaitBrieflyForQueuedGraphicsPipeline(ref key, shortWaitMs, out pipeline);
                                    SkippableDrawWait.Spend(RenderStageTimer.Now() - shortWaitStart, pipeline != null);
                                }

                                if (pipeline == null)
                                {
                                    _renderPassHadSkippedDraw = true;
                                    RenderStageTimer.AsyncSkips++; // RewindBox (adapt_pipeline_failure_identity)
                                    RenderStageTimer.AsyncQueuedSkips++; // RewindBox (adapt_queued_variant_record)
                                    return false;
                                }
                            }
                            else if (!_program.TryWaitForBackgroundGraphicsPipeline(
                                ref key,
                                Timeout.Infinite,
                                out pipeline))
                            {
                                pipeline = canonicalState.CreateGraphicsPipeline(
                                    Gd,
                                    Device,
                                    _program,
                                    PipelineCache,
                                    renderPass.Get(Cbs).Value);
                            }
                        }
                        else if (pipeline == null)
                        {
                            pipeline = canonicalState.CreateGraphicsPipeline(Gd, Device, _program, PipelineCache, renderPass.Get(Cbs).Value);
                        }

                        // RewindBox (adapt_pipeline_variant_replay): a state this program had not built: recorded for the next launch.
                        if (pipeline != null)
                        {
                            _program.NoteLateVariant(
                                ref canonicalState, FramebufferParams, System.Diagnostics.Stopwatch.GetElapsedTime(lateStart), lateJoined,
                                pipeline.GetUnsafe().Value.Handle);
                        }
                    }
                }'''

# 3. ShaderCollection.cs: symmetric canonicalization for initial key, warm-up, and variant replay
SC_INITIAL_OLD = '''            try
            {
                pipeline.StagesCount = (uint)_shaders.Length;

                return pipeline.Internal;
            }'''

SC_INITIAL_NEW = '''            try
            {
                pipeline.HasTessellationControlShader = HasTessellationControlShader;
                pipeline.StagesCount = (uint)_shaders.Length;
                pipeline.CanonicalizeVertexInput(_gd);

                return pipeline.Internal;
            }'''

SC_WARMUP_OLD = '''                pipeline.HasTessellationControlShader = HasTessellationControlShader;
                pipeline.StagesCount = (uint)_shaders.Length;
                pipeline.PipelineLayout = PipelineLayout;'''

SC_WARMUP_NEW = '''                pipeline.HasTessellationControlShader = HasTessellationControlShader;
                pipeline.StagesCount = (uint)_shaders.Length;
                pipeline.PipelineLayout = PipelineLayout;
                pipeline.CanonicalizeVertexInput(_gd);'''

SC_REPLAY_OLD = '''            // RewindBox (adapt_extended_dynamic_state): a record from before (or with "extendedDynamicState" off) names the
            // key a draw produces now; records that differed only in these states become one key, built or queued once.
            if (_gd.DynamicDepthStencilCull)
            {
                state.ClearDynamicDepthStencilCull();
            }'''

SC_REPLAY_NEW = '''            // RewindBox (adapt_extended_dynamic_state): a record from before (or with "extendedDynamicState" off) names the
            // key a draw produces now; records that differed only in these states become one key, built or queued once.
            if (_gd.DynamicDepthStencilCull)
            {
                state.ClearDynamicDepthStencilCull();
            }

            state.CanonicalizeVertexInput(_gd);'''

# 4. Auto.cs: inline fast path on Auto<T>.Get while keeping AddCommandBufferDependencies intact
AUTO_USINGS_OLD = '''using System;
using System.Diagnostics;
using System.Threading;'''

AUTO_USINGS_NEW = '''using System;
using System.Diagnostics;
using System.Runtime.CompilerServices;
using System.Threading;'''

AUTO_GET_OLD = '''        public T Get(CommandBufferScoped cbs, int offset, int size, bool write = false)
        {
            _mirrorable?.ClearMirrors(cbs, offset, size);
            _waitable?.AddBufferUse(cbs.CommandBufferIndex, offset, size, write);
            return Get(cbs);
        }

        public T GetUnsafe()
        {
            return _value;
        }

        public T Get(CommandBufferScoped cbs)
        {
            if (!_destroyed)
            {
                AddCommandBufferDependencies(cbs);
            }

            return _value;
        }

        public bool HasCommandBufferDependency(CommandBufferScoped cbs)
        {
            return _cbOwnership.IsSet(cbs.CommandBufferIndex);
        }

        public bool HasRentedCommandBufferDependency(CommandBufferPool cbp)
        {
            return _cbOwnership.AnySet();
        }

        public void AddCommandBufferDependencies(CommandBufferScoped cbs)'''

AUTO_GET_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public T Get(CommandBufferScoped cbs, int offset, int size, bool write = false)
        {
            _mirrorable?.ClearMirrors(cbs, offset, size);
            _waitable?.AddBufferUse(cbs.CommandBufferIndex, offset, size, write);
            return Get(cbs);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public T GetUnsafe()
        {
            return _value;
        }

        // RewindBox (adapt_vertex_canonical_key_inline_auto_and_gpu_allocs): inline the already-owned fast path
        // for Auto<T>.Get (millions of calls per 5 s in DescriptorSetUpdater / VertexBufferState / PipelineBase),
        // keeping AddCommandBufferDependencies out-of-line and intact.
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public T Get(CommandBufferScoped cbs)
        {
            if (!_destroyed && !_cbOwnership.IsSet(cbs.CommandBufferIndex))
            {
                AddCommandBufferDependencies(cbs);
            }

            return _value;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public bool HasCommandBufferDependency(CommandBufferScoped cbs)
        {
            return _cbOwnership.IsSet(cbs.CommandBufferIndex);
        }

        public bool HasRentedCommandBufferDependency(CommandBufferPool cbp)
        {
            return _cbOwnership.AnySet();
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        public void AddCommandBufferDependencies(CommandBufferScoped cbs)'''

# 5. Ryujinx.Graphics.Gpu/Memory/BufferManager.cs: reuse cleared 1-element scratch array
BM_FIELD_OLD = '''        private readonly BufferAssignment[] _ranges;'''

BM_FIELD_NEW = '''        private readonly BufferAssignment[] _ranges;
        // RewindBox (adapt_vertex_canonical_key_inline_auto_and_gpu_allocs): reusable single-element scratch
        // for CommitBufferTextureBindings (cleared after use; SetTextures/SetImages copy synchronously).
        private readonly ITexture[] _singleTextureArray = new ITexture[1];'''

BM_COMMIT_OLD = '''            if (_bufferTextureArrays.Count > 0 || _bufferImageArrays.Count > 0)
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
            }'''

BM_COMMIT_NEW = '''            if (_bufferTextureArrays.Count > 0 || _bufferImageArrays.Count > 0)
            {
                ITexture[] textureArray = _singleTextureArray;

                try
                {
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
                }
                finally
                {
                    textureArray[0] = null;
                }

                if (clear)
                {
                    _bufferTextureArrays.Clear();
                    _bufferImageArrays.Clear();
                }
            }'''

# 6. Ryujinx.Graphics.Gpu/Memory/BufferCache.cs: reuse cleared MultiRangeBuffer[] scratch on non-reentrant lookups
BC_FIELD_OLD = '''        private readonly Dictionary<MultiRangeBuffer, int> _multiRangeLastUse;'''

BC_FIELD_NEW = '''        private readonly Dictionary<MultiRangeBuffer, int> _multiRangeLastUse;
        // RewindBox (adapt_vertex_canonical_key_inline_auto_and_gpu_allocs): reusable scratch for
        // non-reentrant _multiRangeBuffers.FindOverlaps calls (cleared after each lookup).
        private MultiRangeBuffer[] _multiRangeOverlaps = new MultiRangeBuffer[10];'''

BC_CREATE_OLD = '''            // Create sparse buffer.
            MultiRangeBuffer[] overlaps = new MultiRangeBuffer[10];

            int overlapCount = _multiRangeBuffers.FindOverlaps(range, ref overlaps);

            for (int index = 0; index < overlapCount; index++)
            {
                if (overlaps[index].Range.Contains(range))
                {
                    _multiRangeLastUse[overlaps[index]] = UseEpoch();
                    return;
                }
            }

            for (int index = 0; index < overlapCount; index++)
            {
                if (range.Contains(overlaps[index].Range))
                {
                    _multiRangeBuffers.Remove(overlaps[index]);
                    _multiRangeLastUse.Remove(overlaps[index]);
                    overlaps[index].Dispose();
                }
            }'''

BC_CREATE_NEW = '''            // Create sparse buffer.
            int overlapCount = _multiRangeBuffers.FindOverlaps(range, ref _multiRangeOverlaps);

            try
            {
                for (int index = 0; index < overlapCount; index++)
                {
                    if (_multiRangeOverlaps[index].Range.Contains(range))
                    {
                        _multiRangeLastUse[_multiRangeOverlaps[index]] = UseEpoch();
                        return;
                    }
                }

                for (int index = 0; index < overlapCount; index++)
                {
                    if (range.Contains(_multiRangeOverlaps[index].Range))
                    {
                        _multiRangeBuffers.Remove(_multiRangeOverlaps[index]);
                        _multiRangeLastUse.Remove(_multiRangeOverlaps[index]);
                        _multiRangeOverlaps[index].Dispose();
                    }
                }
            }
            finally
            {
                if (overlapCount > 0)
                {
                    Array.Clear(_multiRangeOverlaps, 0, overlapCount);
                }
            }'''

BC_GET1_OLD = '''            if (predicate.Exhausted)
            {
                // Keep the original deduplication path for complex misses.
                // Rechecking at most eight pure predicates is bounded, unlike
                // repeatedly testing a highly fragmented alias at every hit.
                MultiRangeBuffer[] overlaps = new MultiRangeBuffer[10];
                int overlapCount = _multiRangeBuffers.FindOverlaps(range, ref overlaps);
                buffer = null;

                for (int i = 0; i < overlapCount; i++)
                {
                    if (overlaps[i].Range.Contains(range))
                    {
                        buffer = overlaps[i];
                        break;
                    }
                }
            }'''

BC_GET1_NEW = '''            if (predicate.Exhausted)
            {
                // Keep the original deduplication path for complex misses.
                // Rechecking at most eight pure predicates is bounded, unlike
                // repeatedly testing a highly fragmented alias at every hit.
                int overlapCount = _multiRangeBuffers.FindOverlaps(range, ref _multiRangeOverlaps);
                buffer = null;

                for (int i = 0; i < overlapCount; i++)
                {
                    if (_multiRangeOverlaps[i].Range.Contains(range))
                    {
                        buffer = _multiRangeOverlaps[i];
                        break;
                    }
                }

                if (overlapCount > 0)
                {
                    Array.Clear(_multiRangeOverlaps, 0, overlapCount);
                }
            }'''

BC_GET2_OLD = '''                if (predicate.Exhausted || buffer == null)
                {
                    MultiRangeBuffer[] overlaps = new MultiRangeBuffer[10];
                    int overlapCount = _multiRangeBuffers.FindOverlaps(range, ref overlaps);
                    buffer = null;

                    for (int i = 0; i < overlapCount; i++)
                    {
                        if (overlaps[i].Range.Contains(range))
                        {
                            buffer = overlaps[i];
                            break;
                        }
                    }
                }'''

BC_GET2_NEW = '''                if (predicate.Exhausted || buffer == null)
                {
                    int overlapCount = _multiRangeBuffers.FindOverlaps(range, ref _multiRangeOverlaps);
                    buffer = null;

                    for (int i = 0; i < overlapCount; i++)
                    {
                        if (_multiRangeOverlaps[i].Range.Contains(range))
                        {
                            buffer = _multiRangeOverlaps[i];
                            break;
                        }
                    }

                    if (overlapCount > 0)
                    {
                        Array.Clear(_multiRangeOverlaps, 0, overlapCount);
                    }
                }'''


def apply(source: Path) -> list[Path]:
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        assert actual == expected, f'{rel} digest drift: {actual} != {expected}'

    ps = source / PIPELINE_STATE
    once(ps, PS_CLEAR_OLD, PS_CLEAR_NEW)

    pb = source / PIPELINE_BASE
    once(pb, PB_LEGACY_OLD, PB_LEGACY_NEW)
    once(pb, PB_BG_OLD, PB_BG_NEW)

    sc = source / SHADER_COLLECTION
    once(sc, SC_INITIAL_OLD, SC_INITIAL_NEW)
    once(sc, SC_WARMUP_OLD, SC_WARMUP_NEW)
    once(sc, SC_REPLAY_OLD, SC_REPLAY_NEW)

    auto = source / AUTO
    once(auto, AUTO_USINGS_OLD, AUTO_USINGS_NEW)
    once(auto, AUTO_GET_OLD, AUTO_GET_NEW)

    bm = source / GPU_BUFFER_MANAGER
    once(bm, BM_FIELD_OLD, BM_FIELD_NEW)
    once(bm, BM_COMMIT_OLD, BM_COMMIT_NEW)

    bc = source / GPU_BUFFER_CACHE
    once(bc, BC_FIELD_OLD, BC_FIELD_NEW)
    once(bc, BC_CREATE_OLD, BC_CREATE_NEW)
    once(bc, BC_GET1_OLD, BC_GET1_NEW)
    once(bc, BC_GET2_OLD, BC_GET2_NEW)

    return [source / rel for rel in BASELINE]
