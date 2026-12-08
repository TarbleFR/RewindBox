"""Lot 26: Native TBDR AttachmentLoadOp.Clear (MTLLoadActionClear) lazy-clear folding for Hogwarts Legacy & all titles.

Inspired by seedds/nxnative's "Lazy clears folded into the next pass" (MIT License, Copyright (c) 2026 seedds),
adapted cleanly for Ryujinx.Graphics.Vulkan + MoltenVK on Apple Silicon TBDR GPUs.

Problem on Apple Silicon TBDR (Unreal Engine 4 / Hogwarts Legacy & all Vulkan titles):
- RenderPassHolder created every VkRenderPass with AttachmentLoadOp.Load for all color and depth-stencil attachments.
- Every ClearRenderTargetColor / ClearRenderTargetDepthStencil called BeginRenderPass() (triggering MTLLoadActionLoad
  from DRAM into TBDR tile memory for the entire G-buffer / HDR / shadow / depth framebuffer) followed by a fullscreen
  MoltenVK CmdClearAttachments clear draw.
- Sequential clears (e.g., UE4 clearing 4 G-buffer MRTs + D32F_S8 depth/stencil) plus intervening UBO copies,
  BeginQuery resets, or redundant identical SetRenderTargets paid unnecessary DRAM tile loads and clear-only passes.

Fix across 6 already-prepared Vulkan files (0 new upstream files):
1. FramebufferParams.cs:
   - Add TryGetColorAttachmentIndex(bindIndex, out attachmentIndex) and HasDuplicateColorAttachment(attachmentIndex)
     to map logical color bind indices to physical VkRenderPass attachment indices safely.
2. RenderPassHolder.cs:
   - Extract CreateVulkanRenderPass(gd, device, fb, clearMask) and lazily cache compatible clear-loadOp VkRenderPass
     variants in _clearRenderPasses (bits 0..7 = color attachments, bit 8 = depth, bit 9 = stencil), disposed cleanly
     with RenderPassHolder. Per Vulkan Spec 8.2, loadOp/stencilLoadOp do not affect VkFramebuffer or VkPipeline
     compatibility (zero pipeline recompilation).
3. PipelineBase.cs:
   - On IsMainPipeline && Gd.IsTBDR && !RenderPassActive, fold whole-surface ClearRenderTargetColor and
     ClearRenderTargetDepthStencil calls (without duplicate color attachment storage) into _pendingClearMask /
     _pendingClearValues (merging separate color, depth, and stencil clears into one pass), and touch
     _framebuffer?.Get(Cbs) immediately so TextureView.SetData and disposed-resource tracking preserve exact CB order.
   - BeginRenderPass consumes _pendingClearMask and begins the render pass with GetClearRenderPass + PClearValues
     (emitting native Metal MTLLoadActionClear with zero DRAM load and zero fullscreen clear quad).
   - EndRenderPass flushes any unconsumed _pendingClearMask via BeginRenderPass before ending, preserving exact
     semantics across SetRenderTargetsInternal, DispatchCompute, TextureView copies/reads, HelperShader, and Submit.
   - Expose EndActiveRenderPass / EndActiveRenderPassDelegate for pure buffer commands (CmdUpdateBuffer /
     CmdCopyBuffer) that only require RenderPassActive == false and do not depend on image clears.
   - Barrier / CommandBufferBarrier / TextureBarrier / ComputeBarrier flush pending clears to preserve ordering.
   - Pure buffer ClearBuffer / CopyBuffer skip EndRenderPass when !RenderPassActive so mid-setup UBO updates between
     Clear and Draw stay folded into MTLLoadActionClear.
4. PipelineFull.cs:
   - BeginQuery(needsReset: true) skips EndRenderPass when !RenderPassActive so query-pool resets between Clear and
     Draw do not flush pending image clears into a clear-only pass.
5. VulkanRenderer.cs & BufferHolder.cs:
   - Pass EndActiveRenderPassDelegate to pure buffer SetData uploads so Unreal Engine 4 uniform/constant-buffer
     updates between ClearRenderTarget and Draw stay folded into the Draw pass's MTLLoadActionClear.

No physical iPhone FPS, bandwidth, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

FRAMEBUFFER_PARAMS = 'src/Ryujinx.Graphics.Vulkan/FramebufferParams.cs'
RENDER_PASS_HOLDER = 'src/Ryujinx.Graphics.Vulkan/RenderPassHolder.cs'
PIPELINE_BASE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
PIPELINE_FULL = 'src/Ryujinx.Graphics.Vulkan/PipelineFull.cs'
VULKAN_RENDERER = 'src/Ryujinx.Graphics.Vulkan/VulkanRenderer.cs'
BUFFER_HOLDER = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'

BASELINE = {
    FRAMEBUFFER_PARAMS: '07dc7923e05ad6034528f71a03e8ed253184d9d3c6e2b5c4374816fd6de6bd18',
    RENDER_PASS_HOLDER: 'a3b2cdb55d2a22ca1aa6564b6e3220cc8c7c7b360353eadfca3c247a3d5040d6',
    PIPELINE_BASE: 'e793db934df8737872c7c437d80fe9d03297e98402331c19274544436603d07f',
    PIPELINE_FULL: 'd49b5f1e6d3aa710e903cf2db322dfa57c045a5fc9459b1de93c609f4fa32fc8',
    VULKAN_RENDERER: '7934f18ed6d37c218110ea59d79284faf1b1c2618e9d86a499ceb6001581094a',
    BUFFER_HOLDER: '642ac5dfc30d06d60256dedb40b0ed0e49ae251edeb0873ad91d833a63888629',
}

# 1. FramebufferParams.cs: bindIndex -> physical attachment index & duplicate storage guard
FB_OLD = '''        public bool IsValidColorAttachment(int bindIndex)
        {
            return (uint)bindIndex < Constants.MaxRenderTargets && (_validColorAttachments & (1u << bindIndex)) != 0;
        }'''

FB_NEW = '''        public bool IsValidColorAttachment(int bindIndex)
        {
            return (uint)bindIndex < Constants.MaxRenderTargets && (_validColorAttachments & (1u << bindIndex)) != 0;
        }

        // RewindBox (adapt_lazy_loadop_clear_and_tbdr_pass_reuse): map logical color bind index to physical
        // VkRenderPass attachment index and detect duplicate color storage so AttachmentLoadOp.Clear stays exact.
        internal bool TryGetColorAttachmentIndex(int bindIndex, out int attachmentIndex)
        {
            int count = ColorAttachmentsCount;
            for (int i = 0; i < count; i++)
            {
                if (AttachmentIndices[i] == bindIndex)
                {
                    attachmentIndex = i;
                    return true;
                }
            }

            attachmentIndex = -1;
            return false;
        }

        internal bool HasDuplicateColorAttachment(int attachmentIndex)
        {
            int count = ColorAttachmentsCount;
            if (_colors == null || (uint)attachmentIndex >= (uint)count)
            {
                return true;
            }

            TextureView target = _colors[attachmentIndex];
            TextureStorage targetStorage = target?.Storage;
            for (int i = 0; i < count; i++)
            {
                if (i != attachmentIndex &&
                    (ReferenceEquals(_colors[i], target) ||
                     (targetStorage != null && ReferenceEquals(_colors[i]?.Storage, targetStorage))))
                {
                    return true;
                }
            }

            return false;
        }'''

# 2. RenderPassHolder.cs: lazily cached AttachmentLoadOp.Clear VkRenderPass variants
RPH_FIELDS_OLD = '''        private readonly TextureView[] _textures;
        private readonly Auto<DisposableRenderPass> _renderPass;
        private readonly HashTableSlim<FramebufferCacheKey, Auto<DisposableFramebuffer>> _framebuffers;'''

RPH_FIELDS_NEW = '''        internal const uint ClearDepthBit = 1u << 8;
        internal const uint ClearStencilBit = 1u << 9;

        private readonly TextureView[] _textures;
        private readonly Auto<DisposableRenderPass> _renderPass;
        private Dictionary<uint, Auto<DisposableRenderPass>> _clearRenderPasses;
        private readonly HashTableSlim<FramebufferCacheKey, Auto<DisposableFramebuffer>> _framebuffers;'''

RPH_CTOR_OLD = '''        public unsafe RenderPassHolder(VulkanRenderer gd, Device device, RenderPassCacheKey key, FramebufferParams fb)
        {
            // Create render pass using framebuffer params.

            const int MaxAttachments = Constants.MaxRenderTargets + 1;

            AttachmentDescription[] attachmentDescs = null;

            SubpassDescription subpass = new()
            {
                PipelineBindPoint = PipelineBindPoint.Graphics,
            };

            AttachmentReference* attachmentReferences = stackalloc AttachmentReference[MaxAttachments];

            bool hasFramebuffer = fb != null;

            if (hasFramebuffer && fb.AttachmentsCount != 0)
            {
                attachmentDescs = new AttachmentDescription[fb.AttachmentsCount];

                for (int i = 0; i < fb.AttachmentsCount; i++)
                {
                    attachmentDescs[i] = new AttachmentDescription(
                        0,
                        fb.AttachmentFormats[i],
                        TextureStorage.ConvertToSampleCountFlags(gd.Capabilities.SupportedSampleCounts, fb.AttachmentSamples[i]),
                        AttachmentLoadOp.Load,
                        AttachmentStoreOp.Store,
                        AttachmentLoadOp.Load,
                        AttachmentStoreOp.Store,
                        ImageLayout.General,
                        ImageLayout.General);
                }

                int colorAttachmentsCount = fb.ColorAttachmentsCount;

                if (colorAttachmentsCount > MaxAttachments - 1)
                {
                    colorAttachmentsCount = MaxAttachments - 1;
                }

                if (colorAttachmentsCount != 0)
                {
                    int maxAttachmentIndex = fb.MaxColorAttachmentIndex;
                    subpass.ColorAttachmentCount = (uint)maxAttachmentIndex + 1;
                    subpass.PColorAttachments = &attachmentReferences[0];

                    // Fill with VK_ATTACHMENT_UNUSED to cover any gaps.
                    for (int i = 0; i <= maxAttachmentIndex; i++)
                    {
                        subpass.PColorAttachments[i] = new AttachmentReference(Vk.AttachmentUnused, ImageLayout.Undefined);
                    }

                    for (int i = 0; i < colorAttachmentsCount; i++)
                    {
                        int bindIndex = fb.AttachmentIndices[i];

                        subpass.PColorAttachments[bindIndex] = new AttachmentReference((uint)i, ImageLayout.General);
                    }
                }

                if (fb.HasDepthStencil)
                {
                    uint dsIndex = (uint)fb.AttachmentsCount - 1;

                    subpass.PDepthStencilAttachment = &attachmentReferences[MaxAttachments - 1];
                    *subpass.PDepthStencilAttachment = new AttachmentReference(dsIndex, ImageLayout.General);
                }
            }

            SubpassDependency subpassDependency = PipelineConverter.CreateSubpassDependency(gd);

            fixed (AttachmentDescription* pAttachmentDescs = attachmentDescs)
            {
                RenderPassCreateInfo renderPassCreateInfo = new()
                {
                    SType = StructureType.RenderPassCreateInfo,
                    PAttachments = pAttachmentDescs,
                    AttachmentCount = attachmentDescs != null ? (uint)attachmentDescs.Length : 0,
                    PSubpasses = &subpass,
                    SubpassCount = 1,
                    PDependencies = &subpassDependency,
                    DependencyCount = 1,
                };

                gd.Api.CreateRenderPass(device, in renderPassCreateInfo, null, out RenderPass renderPass).ThrowOnError();

                _renderPass = new Auto<DisposableRenderPass>(new DisposableRenderPass(gd.Api, device, renderPass));
            }'''

RPH_CTOR_NEW = '''        public unsafe RenderPassHolder(VulkanRenderer gd, Device device, RenderPassCacheKey key, FramebufferParams fb)
        {
            // Create render pass using framebuffer params.
            _renderPass = CreateVulkanRenderPass(gd, device, fb, clearMask: 0);'''

RPH_GETRP_OLD = '''        public Auto<DisposableRenderPass> GetRenderPass()
        {
            return _renderPass;
        }'''

RPH_GETRP_NEW = '''        public Auto<DisposableRenderPass> GetRenderPass()
        {
            return _renderPass;
        }

        // RewindBox (adapt_lazy_loadop_clear_and_tbdr_pass_reuse): returns a render-pass-compatible VkRenderPass
        // whose cleared attachments use AttachmentLoadOp.Clear (native Metal MTLLoadActionClear on TBDR).
        internal Auto<DisposableRenderPass> GetClearRenderPass(VulkanRenderer gd, Device device, FramebufferParams fb, uint clearMask)
        {
            if (clearMask == 0 || fb == null || fb.AttachmentsCount == 0)
            {
                return _renderPass;
            }

            if (_clearRenderPasses != null && _clearRenderPasses.TryGetValue(clearMask, out Auto<DisposableRenderPass> cached))
            {
                return cached;
            }

            Auto<DisposableRenderPass> created = CreateVulkanRenderPass(gd, device, fb, clearMask);
            _clearRenderPasses ??= new Dictionary<uint, Auto<DisposableRenderPass>>(4);
            _clearRenderPasses.Add(clearMask, created);
            return created;
        }

        private static unsafe Auto<DisposableRenderPass> CreateVulkanRenderPass(
            VulkanRenderer gd,
            Device device,
            FramebufferParams fb,
            uint clearMask)
        {
            const int MaxAttachments = Constants.MaxRenderTargets + 1;

            AttachmentDescription[] attachmentDescs = null;

            SubpassDescription subpass = new()
            {
                PipelineBindPoint = PipelineBindPoint.Graphics,
            };

            AttachmentReference* attachmentReferences = stackalloc AttachmentReference[MaxAttachments];

            bool hasFramebuffer = fb != null;

            if (hasFramebuffer && fb.AttachmentsCount != 0)
            {
                attachmentDescs = new AttachmentDescription[fb.AttachmentsCount];
                int colorCount = fb.ColorAttachmentsCount;

                for (int i = 0; i < fb.AttachmentsCount; i++)
                {
                    bool isDepthStencil = fb.HasDepthStencil && i == fb.AttachmentsCount - 1;
                    AttachmentLoadOp loadOp = isDepthStencil
                        ? ((clearMask & ClearDepthBit) != 0 ? AttachmentLoadOp.Clear : AttachmentLoadOp.Load)
                        : (i < colorCount && (clearMask & (1u << i)) != 0 ? AttachmentLoadOp.Clear : AttachmentLoadOp.Load);
                    AttachmentLoadOp stencilLoadOp = isDepthStencil && (clearMask & ClearStencilBit) != 0
                        ? AttachmentLoadOp.Clear
                        : AttachmentLoadOp.Load;

                    attachmentDescs[i] = new AttachmentDescription(
                        0,
                        fb.AttachmentFormats[i],
                        TextureStorage.ConvertToSampleCountFlags(gd.Capabilities.SupportedSampleCounts, fb.AttachmentSamples[i]),
                        loadOp,
                        AttachmentStoreOp.Store,
                        stencilLoadOp,
                        AttachmentStoreOp.Store,
                        ImageLayout.General,
                        ImageLayout.General);
                }

                int colorAttachmentsCount = colorCount;

                if (colorAttachmentsCount > MaxAttachments - 1)
                {
                    colorAttachmentsCount = MaxAttachments - 1;
                }

                if (colorAttachmentsCount != 0)
                {
                    int maxAttachmentIndex = fb.MaxColorAttachmentIndex;
                    subpass.ColorAttachmentCount = (uint)maxAttachmentIndex + 1;
                    subpass.PColorAttachments = &attachmentReferences[0];

                    // Fill with VK_ATTACHMENT_UNUSED to cover any gaps.
                    for (int i = 0; i <= maxAttachmentIndex; i++)
                    {
                        subpass.PColorAttachments[i] = new AttachmentReference(Vk.AttachmentUnused, ImageLayout.Undefined);
                    }

                    for (int i = 0; i < colorAttachmentsCount; i++)
                    {
                        int bindIndex = fb.AttachmentIndices[i];

                        subpass.PColorAttachments[bindIndex] = new AttachmentReference((uint)i, ImageLayout.General);
                    }
                }

                if (fb.HasDepthStencil)
                {
                    uint dsIndex = (uint)fb.AttachmentsCount - 1;

                    subpass.PDepthStencilAttachment = &attachmentReferences[MaxAttachments - 1];
                    *subpass.PDepthStencilAttachment = new AttachmentReference(dsIndex, ImageLayout.General);
                }
            }

            SubpassDependency subpassDependency = PipelineConverter.CreateSubpassDependency(gd);

            fixed (AttachmentDescription* pAttachmentDescs = attachmentDescs)
            {
                RenderPassCreateInfo renderPassCreateInfo = new()
                {
                    SType = StructureType.RenderPassCreateInfo,
                    PAttachments = pAttachmentDescs,
                    AttachmentCount = attachmentDescs != null ? (uint)attachmentDescs.Length : 0,
                    PSubpasses = &subpass,
                    SubpassCount = 1,
                    PDependencies = &subpassDependency,
                    DependencyCount = 1,
                };

                gd.Api.CreateRenderPass(device, in renderPassCreateInfo, null, out RenderPass renderPass).ThrowOnError();

                return new Auto<DisposableRenderPass>(new DisposableRenderPass(gd.Api, device, renderPass));
            }
        }'''

RPH_DISPOSE_OLD = '''            // Dispose render pass.

            _renderPass.Dispose();'''

RPH_DISPOSE_NEW = '''            // Dispose render pass and any cached clear-loadOp render passes.

            if (_clearRenderPasses != null)
            {
                foreach (Auto<DisposableRenderPass> clearRp in _clearRenderPasses.Values)
                {
                    clearRp.Dispose();
                }

                _clearRenderPasses.Clear();
            }

            _renderPass.Dispose();'''

# 3. PipelineBase.cs: lazy clear folding into BeginRenderPass + ordering guards + EndActiveRenderPassDelegate
PB_DELEGATE_FIELD_OLD = '''        public readonly AutoFlushCounter AutoFlush;
        public readonly Action EndRenderPassDelegate;'''

PB_DELEGATE_FIELD_NEW = '''        public readonly AutoFlushCounter AutoFlush;
        public readonly Action EndRenderPassDelegate;
        public readonly Action EndActiveRenderPassDelegate;'''

PB_DELEGATE_INIT_OLD = '''            AutoFlush = new AutoFlushCounter(gd);
            EndRenderPassDelegate = EndRenderPass;'''

PB_DELEGATE_INIT_NEW = '''            AutoFlush = new AutoFlushCounter(gd);
            EndRenderPassDelegate = EndRenderPass;
            EndActiveRenderPassDelegate = EndActiveRenderPass;'''

PB_FIELDS_OLD = '''        private Auto<DisposableRenderPass> _renderPass;
        private RenderPassHolder _nullRenderPass;
        private int _writtenAttachmentCount;
        private bool _renderPassHadSuccessfulDraw;
        private bool _renderPassHadSkippedDraw;'''

PB_FIELDS_NEW = '''        private Auto<DisposableRenderPass> _renderPass;
        private RenderPassHolder _nullRenderPass;
        // RewindBox (adapt_lazy_loadop_clear_and_tbdr_pass_reuse): pending whole-surface clears folded into
        // BeginRenderPass via AttachmentLoadOp.Clear (native MTLLoadActionClear on Apple Silicon TBDR).
        private uint _pendingClearMask;
        private readonly ClearValue[] _pendingClearValues = new ClearValue[Constants.MaxRenderTargets + 1];
        private int _writtenAttachmentCount;
        private bool _renderPassHadSuccessfulDraw;
        private bool _renderPassHadSkippedDraw;'''

PB_BARRIER_OLD = '''        public unsafe void Barrier()
        {
            PD.Count(PD.Counter.BarrierRequests);
            Gd.Barriers.QueueMemoryBarrier();
        }

        public void ComputeBarrier()
        {
            PD.Count(PD.Counter.BarrierRequests);'''

PB_BARRIER_NEW = '''        public unsafe void Barrier()
        {
            if (!RenderPassActive && _pendingClearMask != 0)
            {
                EndRenderPass();
            }

            PD.Count(PD.Counter.BarrierRequests);
            Gd.Barriers.QueueMemoryBarrier();
        }

        public void ComputeBarrier()
        {
            if (!RenderPassActive && _pendingClearMask != 0)
            {
                EndRenderPass();
            }

            PD.Count(PD.Counter.BarrierRequests);'''

PB_CLEARBUF_OLD = '''            if (dstHolder != null &&
                !dstHolder.IsRangeUsedIn(Cbs, offset, size) &&
                !dstHolder.HasPendingOrMirrors(offset, size))
            {
                targetCbs = Gd.PipelineInternal.GetPreloadCommandBuffer();
            }
            else
            {
                EndRenderPass();
            }'''

PB_CLEARBUF_NEW = '''            if (dstHolder != null &&
                !dstHolder.IsRangeUsedIn(Cbs, offset, size) &&
                !dstHolder.HasPendingOrMirrors(offset, size))
            {
                targetCbs = Gd.PipelineInternal.GetPreloadCommandBuffer();
            }
            else if (RenderPassActive)
            {
                EndRenderPass();
            }'''

PB_CLEARS_OLD = '''        public unsafe void ClearRenderTargetColor(int index, int layer, int layerCount, ColorF color)
        {
            if (FramebufferParams == null || !FramebufferParams.IsValidColorAttachment(index))
            {
                return;
            }

            if (_renderPass == null)
            {
                CreateRenderPass();
            }

            Gd.Barriers.Flush(Cbs, RenderPassActive, _rpHolder, EndRenderPassDelegate);

            BeginRenderPass();

            ClearValue clearValue = new(new ClearColorValue(color.Red, color.Green, color.Blue, color.Alpha));
            ClearAttachment attachment = new(ImageAspectFlags.ColorBit, (uint)index, clearValue);
            ClearRect clearRect = FramebufferParams.GetClearRect(ClearScissor, layer, layerCount);

            Gd.Api.CmdClearAttachments(CommandBuffer, 1, &attachment, 1, &clearRect);

            // RewindBox (adapt_async_regenerated_targets): a whole clear regenerates the target in this frame.
            if (FramebufferParams.ClearsWhole(in clearRect))
            {
                FramebufferParams.GetColorView(index)?.Storage?.NoteAsyncFullClear(Gd.AsyncFrame);
            }
        }

        public unsafe void ClearRenderTargetDepthStencil(int layer, int layerCount, float depthValue, bool depthMask, int stencilValue, bool stencilMask)
        {
            if (FramebufferParams == null || !FramebufferParams.HasDepthStencil)
            {
                return;
            }

            ClearValue clearValue = new(null, new ClearDepthStencilValue(depthValue, (uint)stencilValue));
            ImageAspectFlags flags = depthMask ? ImageAspectFlags.DepthBit : 0;

            if (stencilMask)
            {
                flags |= ImageAspectFlags.StencilBit;
            }

            flags &= FramebufferParams.GetDepthStencilAspectFlags();

            if (flags == ImageAspectFlags.None)
            {
                return;
            }

            if (_renderPass == null)
            {
                CreateRenderPass();
            }

            Gd.Barriers.Flush(Cbs, RenderPassActive, _rpHolder, EndRenderPassDelegate);

            BeginRenderPass();

            ClearAttachment attachment = new(flags, 0, clearValue);
            ClearRect clearRect = FramebufferParams.GetClearRect(ClearScissor, layer, layerCount);

            Gd.Api.CmdClearAttachments(CommandBuffer, 1, &attachment, 1, &clearRect);

            // RewindBox (adapt_async_regenerated_targets): a whole depth clear regenerates the depth target in this frame.
            if ((flags & ImageAspectFlags.DepthBit) != 0 && FramebufferParams.ClearsWhole(in clearRect))
            {
                FramebufferParams.GetDepthStencilView()?.Storage?.NoteAsyncFullClear(Gd.AsyncFrame);
            }
        }

        public unsafe void CommandBufferBarrier()
        {
            Gd.Barriers.QueueCommandBufferBarrier();
        }'''

PB_CLEARS_NEW = '''        public unsafe void ClearRenderTargetColor(int index, int layer, int layerCount, ColorF color)
        {
            if (FramebufferParams == null || !FramebufferParams.IsValidColorAttachment(index))
            {
                return;
            }

            ClearValue clearValue = new(new ClearColorValue(color.Red, color.Green, color.Blue, color.Alpha));
            ClearRect clearRect = FramebufferParams.GetClearRect(ClearScissor, layer, layerCount);
            bool clearsWhole = FramebufferParams.ClearsWhole(in clearRect);

            // RewindBox (adapt_lazy_loadop_clear_and_tbdr_pass_reuse): fold whole-surface clears before pass begin
            // into AttachmentLoadOp.Clear (native MTLLoadActionClear without DRAM load or fullscreen clear quad).
            if (IsMainPipeline &&
                Gd.IsTBDR &&
                !RenderPassActive &&
                clearsWhole &&
                FramebufferParams.TryGetColorAttachmentIndex(index, out int physIndex) &&
                (uint)physIndex < (uint)_pendingClearValues.Length &&
                !FramebufferParams.HasDuplicateColorAttachment(physIndex))
            {
                if (_renderPass == null)
                {
                    CreateRenderPass();
                }

                // Register attachment ownership on Cbs immediately so TextureView.SetData and disposed-resource
                // flushes observe the pending clear and preserve exact command order.
                _framebuffer?.Get(Cbs);
                _pendingClearValues[physIndex] = clearValue;
                _pendingClearMask |= 1u << physIndex;
                FramebufferParams.GetColorView(index)?.Storage?.NoteAsyncFullClear(Gd.AsyncFrame);
                return;
            }

            if (_renderPass == null)
            {
                CreateRenderPass();
            }

            Gd.Barriers.Flush(Cbs, RenderPassActive, _rpHolder, EndRenderPassDelegate);

            BeginRenderPass();

            ClearAttachment attachment = new(ImageAspectFlags.ColorBit, (uint)index, clearValue);

            Gd.Api.CmdClearAttachments(CommandBuffer, 1, &attachment, 1, &clearRect);

            // RewindBox (adapt_async_regenerated_targets): a whole clear regenerates the target in this frame.
            if (clearsWhole)
            {
                FramebufferParams.GetColorView(index)?.Storage?.NoteAsyncFullClear(Gd.AsyncFrame);
            }
        }

        public unsafe void ClearRenderTargetDepthStencil(int layer, int layerCount, float depthValue, bool depthMask, int stencilValue, bool stencilMask)
        {
            if (FramebufferParams == null || !FramebufferParams.HasDepthStencil)
            {
                return;
            }

            ClearValue clearValue = new(null, new ClearDepthStencilValue(depthValue, (uint)stencilValue));
            ImageAspectFlags flags = depthMask ? ImageAspectFlags.DepthBit : 0;

            if (stencilMask)
            {
                flags |= ImageAspectFlags.StencilBit;
            }

            flags &= FramebufferParams.GetDepthStencilAspectFlags();

            if (flags == ImageAspectFlags.None)
            {
                return;
            }

            ClearRect clearRect = FramebufferParams.GetClearRect(ClearScissor, layer, layerCount);
            bool clearsWhole = FramebufferParams.ClearsWhole(in clearRect);

            // RewindBox (adapt_lazy_loadop_clear_and_tbdr_pass_reuse): fold whole-surface depth/stencil clears
            // before pass begin into AttachmentLoadOp.Clear (merging separate depth and stencil clears cleanly).
            if (IsMainPipeline &&
                Gd.IsTBDR &&
                !RenderPassActive &&
                clearsWhole &&
                (uint)(FramebufferParams.AttachmentsCount - 1) < (uint)_pendingClearValues.Length)
            {
                if (_renderPass == null)
                {
                    CreateRenderPass();
                }

                _framebuffer?.Get(Cbs);
                int dsIndex = FramebufferParams.AttachmentsCount - 1;
                ClearDepthStencilValue dsClear = _pendingClearValues[dsIndex].DepthStencil;

                if ((flags & ImageAspectFlags.DepthBit) != 0)
                {
                    dsClear.Depth = depthValue;
                    _pendingClearMask |= RenderPassHolder.ClearDepthBit;
                }

                if ((flags & ImageAspectFlags.StencilBit) != 0)
                {
                    dsClear.Stencil = (uint)stencilValue;
                    _pendingClearMask |= RenderPassHolder.ClearStencilBit;
                }

                _pendingClearValues[dsIndex] = new ClearValue(null, dsClear);

                if ((flags & ImageAspectFlags.DepthBit) != 0)
                {
                    FramebufferParams.GetDepthStencilView()?.Storage?.NoteAsyncFullClear(Gd.AsyncFrame);
                }

                return;
            }

            if (_renderPass == null)
            {
                CreateRenderPass();
            }

            Gd.Barriers.Flush(Cbs, RenderPassActive, _rpHolder, EndRenderPassDelegate);

            BeginRenderPass();

            ClearAttachment attachment = new(flags, 0, clearValue);

            Gd.Api.CmdClearAttachments(CommandBuffer, 1, &attachment, 1, &clearRect);

            // RewindBox (adapt_async_regenerated_targets): a whole depth clear regenerates the depth target in this frame.
            if ((flags & ImageAspectFlags.DepthBit) != 0 && clearsWhole)
            {
                FramebufferParams.GetDepthStencilView()?.Storage?.NoteAsyncFullClear(Gd.AsyncFrame);
            }
        }

        public unsafe void CommandBufferBarrier()
        {
            if (!RenderPassActive && _pendingClearMask != 0)
            {
                EndRenderPass();
            }

            Gd.Barriers.QueueCommandBufferBarrier();
        }'''

PB_COPYBUF_OLD = '''            else
            {
                EndRenderPass();
            }

            Auto<DisposableBuffer> src = Gd.BufferManager.GetBuffer(targetCbs.CommandBuffer, source, srcOffset, size, false);'''

PB_COPYBUF_NEW = '''            else if (RenderPassActive)
            {
                EndRenderPass();
            }

            Auto<DisposableBuffer> src = Gd.BufferManager.GetBuffer(targetCbs.CommandBuffer, source, srcOffset, size, false);'''

PB_TEXBARRIER_OLD = '''        public unsafe void TextureBarrier()
        {
            Gd.Barriers.QueueTextureBarrier();
        }'''

PB_TEXBARRIER_NEW = '''        public unsafe void TextureBarrier()
        {
            if (!RenderPassActive && _pendingClearMask != 0)
            {
                EndRenderPass();
            }

            Gd.Barriers.QueueTextureBarrier();
        }'''

PB_BEGINEND_OLD = '''                Rect2D renderArea = new(null, new Extent2D(FramebufferParams.Width, FramebufferParams.Height));
                ClearValue clearValue = new();

                RenderPassBeginInfo renderPassBeginInfo = new()
                {
                    SType = StructureType.RenderPassBeginInfo,
                    RenderPass = _renderPass.Get(Cbs).Value,
                    Framebuffer = _framebuffer.Get(Cbs).Value,
                    RenderArea = renderArea,
                    PClearValues = &clearValue,
                    ClearValueCount = 1,
                };

                Gd.Api.CmdBeginRenderPass(CommandBuffer, in renderPassBeginInfo, SubpassContents.Inline);
                RenderPassActive = true;
                FramebufferParams.NoteAsyncPass(Gd.AsyncFrame); // RewindBox (adapt_async_regenerated_targets)
                RenderStageTimer.PassTicks += RenderStageTimer.Now() - passStart;
                RenderStageTimer.PassBegins++;
            }
        }

        public void EndRenderPass()
        {
            if (RenderPassActive)'''

PB_BEGINEND_NEW = '''                uint clearMask = _pendingClearMask;
                _pendingClearMask = 0;

                Rect2D renderArea = new(null, new Extent2D(FramebufferParams.Width, FramebufferParams.Height));
                Auto<DisposableRenderPass> activeRenderPass = clearMask != 0 && _rpHolder != null
                    ? _rpHolder.GetClearRenderPass(Gd, Device, FramebufferParams, clearMask)
                    : _renderPass;

                if (clearMask != 0)
                {
                    fixed (ClearValue* pClearValues = _pendingClearValues)
                    {
                        RenderPassBeginInfo renderPassBeginInfo = new()
                        {
                            SType = StructureType.RenderPassBeginInfo,
                            RenderPass = activeRenderPass.Get(Cbs).Value,
                            Framebuffer = _framebuffer.Get(Cbs).Value,
                            RenderArea = renderArea,
                            PClearValues = pClearValues,
                            ClearValueCount = (uint)Math.Min(FramebufferParams.AttachmentsCount, _pendingClearValues.Length),
                        };

                        Gd.Api.CmdBeginRenderPass(CommandBuffer, in renderPassBeginInfo, SubpassContents.Inline);
                    }
                }
                else
                {
                    ClearValue clearValue = new();

                    RenderPassBeginInfo renderPassBeginInfo = new()
                    {
                        SType = StructureType.RenderPassBeginInfo,
                        RenderPass = activeRenderPass.Get(Cbs).Value,
                        Framebuffer = _framebuffer.Get(Cbs).Value,
                        RenderArea = renderArea,
                        PClearValues = &clearValue,
                        ClearValueCount = 1,
                    };

                    Gd.Api.CmdBeginRenderPass(CommandBuffer, in renderPassBeginInfo, SubpassContents.Inline);
                }

                RenderPassActive = true;
                FramebufferParams.NoteAsyncPass(Gd.AsyncFrame); // RewindBox (adapt_async_regenerated_targets)
                RenderStageTimer.PassTicks += RenderStageTimer.Now() - passStart;
                RenderStageTimer.PassBegins++;
            }
        }

        // RewindBox (adapt_lazy_loadop_clear_and_tbdr_pass_reuse): ends only an already-active render pass,
        // leaving pending AttachmentLoadOp.Clear state intact across pure buffer uploads (SetBufferData).
        public void EndActiveRenderPass()
        {
            if (RenderPassActive)
            {
                EndRenderPass();
            }
        }

        public void EndRenderPass()
        {
            if (!RenderPassActive && _pendingClearMask != 0 && FramebufferParams != null && _renderPass != null && _framebuffer != null)
            {
                Gd.Barriers.Flush(Cbs, false, _rpHolder, null);
                BeginRenderPass();
            }

            if (RenderPassActive)'''

# 4. PipelineFull.cs: BeginQuery reset does not need to flush pending image clears when outside a render pass
PF_QUERY_OLD = '''        public void BeginQuery(BufferedQuery query, QueryPool pool, bool needsReset, bool isOcclusion, bool fromSamplePool)
        {
            if (needsReset)
            {
                EndRenderPass();'''

PF_QUERY_NEW = '''        public void BeginQuery(BufferedQuery query, QueryPool pool, bool needsReset, bool isOcclusion, bool fromSamplePool)
        {
            if (needsReset)
            {
                if (RenderPassActive)
                {
                    EndRenderPass();
                }'''

# 5. VulkanRenderer.cs: pure buffer SetBufferData only needs to end an already-active render pass
VR_SETBUF_OLD = '''        public void SetBufferData(BufferHandle buffer, int offset, ReadOnlySpan<byte> data)
        {
            BufferManager.SetData(buffer, offset, data, _pipeline.CurrentCommandBuffer, _pipeline.EndRenderPassDelegate);
        }'''

VR_SETBUF_NEW = '''        public void SetBufferData(BufferHandle buffer, int offset, ReadOnlySpan<byte> data)
        {
            BufferManager.SetData(buffer, offset, data, _pipeline.CurrentCommandBuffer, _pipeline.EndActiveRenderPassDelegate);
        }'''

# 6. BufferHolder.cs: pending-page buffer flush only needs to end an already-active render pass
BH_SETDATA_OLD = '''                        if (_gd.PipelineInternal.CurrentCommandBuffer.CommandBuffer.Handle == cbs.CommandBuffer.Handle)
                        {
                            SetData(rangeOffset, span, cbs, _gd.PipelineInternal.EndRenderPassDelegate, false);
                        }'''

BH_SETDATA_NEW = '''                        if (_gd.PipelineInternal.CurrentCommandBuffer.CommandBuffer.Handle == cbs.CommandBuffer.Handle)
                        {
                            SetData(rangeOffset, span, cbs, _gd.PipelineInternal.EndActiveRenderPassDelegate, false);
                        }'''


def apply(source: Path) -> list[Path]:
    paths = {rel: source / rel for rel in BASELINE}
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256(paths[rel].read_bytes()).hexdigest()
        assert actual == expected, f'{rel}: {actual} != {expected}'

    once(paths[FRAMEBUFFER_PARAMS], FB_OLD, FB_NEW)
    once(paths[RENDER_PASS_HOLDER], RPH_FIELDS_OLD, RPH_FIELDS_NEW)
    once(paths[RENDER_PASS_HOLDER], RPH_CTOR_OLD, RPH_CTOR_NEW)
    once(paths[RENDER_PASS_HOLDER], RPH_GETRP_OLD, RPH_GETRP_NEW)
    once(paths[RENDER_PASS_HOLDER], RPH_DISPOSE_OLD, RPH_DISPOSE_NEW)
    once(paths[PIPELINE_BASE], PB_DELEGATE_FIELD_OLD, PB_DELEGATE_FIELD_NEW)
    once(paths[PIPELINE_BASE], PB_DELEGATE_INIT_OLD, PB_DELEGATE_INIT_NEW)
    once(paths[PIPELINE_BASE], PB_FIELDS_OLD, PB_FIELDS_NEW)
    once(paths[PIPELINE_BASE], PB_BARRIER_OLD, PB_BARRIER_NEW)
    once(paths[PIPELINE_BASE], PB_CLEARBUF_OLD, PB_CLEARBUF_NEW)
    once(paths[PIPELINE_BASE], PB_CLEARS_OLD, PB_CLEARS_NEW)
    once(paths[PIPELINE_BASE], PB_COPYBUF_OLD, PB_COPYBUF_NEW)
    once(paths[PIPELINE_BASE], PB_TEXBARRIER_OLD, PB_TEXBARRIER_NEW)
    once(paths[PIPELINE_BASE], PB_BEGINEND_OLD, PB_BEGINEND_NEW)
    once(paths[PIPELINE_FULL], PF_QUERY_OLD, PF_QUERY_NEW)
    once(paths[VULKAN_RENDERER], VR_SETBUF_OLD, VR_SETBUF_NEW)
    once(paths[BUFFER_HOLDER], BH_SETDATA_OLD, BH_SETDATA_NEW)

    return list(paths.values())
