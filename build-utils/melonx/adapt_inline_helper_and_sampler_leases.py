"""Lot 17: inline HelperShader.Blit/Clear on the active render command buffer and extend TextureArray reference leases
to SamplerHolder members (Vulkan backend, every title).

Observed in IPA 898 live capture (Hogwarts Legacy, core 6e8ce0f6a, segment 2):
- submits by cause: helper 297 per 5 s (out of 1,038 submits, 313.2 ms). HelperShader.Blit (called from
  TextureView.CopyTo / TextureCopyToScaled: 877 calls / 77.6 ms) and HelperShader.Clear (color + depth/stencil,
  called from PipelineFull) were the last three HelperShader methods still calling gd.FlushAllCommands() and
  gd.CommandBufferPool.Rent() (2 vkQueueSubmits per call = ~594 submits/5 s), whereas the other 10 HelperShader
  methods already record inline onto gd.PipelineInternal.CurrentCommandBuffer and restore pipeline state via
  _pipeline.Finish(gd, cbs) -> gd.PipelineInternal.Restore().
- texture arrays: reference passes 37,633 (755,536 references, 125.4 ms/5 s). adapt_array_reference_leases already
  leased TextureView members under Auto<ArrayLease>, but AddReferences still walked _samplerReferences.Keys (~20
  samplers per pass = ~715k Auto<DisposableSampler>.Get(cbs) calls/5 s) on every command buffer transition.

Changes:
1. PipelineFull.cs: expose internal bool HasActiveQueries => _activeQueries.Count > 0.
2. HelperShader.cs: in Blit, Clear(color), and Clear(depth/stencil), when gd.CommandBufferPool.OwnedByCurrentThread &&
   gd.PipelineInternal != null && !gd.PipelineInternal.HasActiveQueries &&
   gd.PipelineInternal.CurrentCommandBuffer.CommandBuffer.Handle != 0, end the active render pass and record inline on
   gd.PipelineInternal.CurrentCommandBuffer, finishing with _pipeline.Finish(gd, cbs) (which invokes
   gd.PipelineInternal.Restore()). When off the render thread or while any occlusion/primitive query is active, keep
   the exact FlushAllCommands() + CommandBufferPool.Rent() fallback so no helper draw pixels are ever counted in a
   guest query. Also replace new[] { componentMask } heap allocation in Clear(color) with [componentMask].
3. SamplerHolder.cs (joins from upstream): add Valid, _arrayMembers, NoteArrayMember(TextureArray, int), and notify
   member arrays via OnMemberSamplerDisposed(this) in Dispose() before _sampler.Dispose().
4. TextureArray.cs: store SamplerHolder in _samplers/_samplerPages (same reference size as Auto<DisposableSampler>,
   zero extra memory), extend _leases to track _samplerMembers / _disposedSamplers with TakeByHolders on leave,
   disposal, and array teardown, skip the _samplerReferences.Keys loop in AddReferences when _leases is true, and
   short-circuit empty delta AddNewReferences under _leases.

Fail closed: all 4 files must match their exact Lot 16 (1bf890bd4) preparation SHA-256 digests.
Rollback: drop this adapter from prepare_embedded.py, ORDER, and the contract/plan files.
"""
import hashlib

from adapt_session import once

HELPER_SHADER = 'src/Ryujinx.Graphics.Vulkan/HelperShader.cs'
PIPELINE_FULL = 'src/Ryujinx.Graphics.Vulkan/PipelineFull.cs'
TEXTURE_ARRAY = 'src/Ryujinx.Graphics.Vulkan/TextureArray.cs'
SAMPLER_HOLDER = 'src/Ryujinx.Graphics.Vulkan/SamplerHolder.cs'

# The preparation of Core 1bf890bd4 (Lot 16): all 4 files as the previous 206 adapters leave them
# (SamplerHolder.cs unchanged from upstream).
BASELINE = {
    HELPER_SHADER: '2e884257a07b03bb2a50a28892ddf7c537839b8faaa352db8e83606d32cb13e5',
    PIPELINE_FULL: '3a3049510278ccdcbc66773fde35e417c33d78a26d8408b2f101c237bebc4ba4',
    TEXTURE_ARRAY: '0347a112704b6866e657fddcae795a6144ade08e69723994a0635679fe7f4857',
    SAMPLER_HOLDER: 'be974d954dd1d36fd3963f27936768e4be8b8739fb279d83a9514e72102b0429',
}

# --- 1. PipelineFull.cs: expose HasActiveQueries ---

PF_QUERIES_OLD = '''        protected override bool CanKeepIdenticalColorPass => _activeQueries.Count == 0 &&
'''

PF_QUERIES_NEW = '''        // RewindBox (adapt_inline_helper_and_sampler_leases): helper graphics draws must not record inline while a
        // guest occlusion or primitive query is active on the main command buffer.
        internal bool HasActiveQueries => _activeQueries.Count > 0;

        protected override bool CanKeepIdenticalColorPass => _activeQueries.Count == 0 &&
'''

# --- 2. HelperShader.cs: inline Blit and Clear on active render CB when no query is active ---

HS_BLIT_OLD = '''        public void Blit(
            VulkanRenderer gd,
            TextureView src,
            TextureView dst,
            Extents2D srcRegion,
            Extents2D dstRegion,
            int layers,
            int levels,
            bool isDepthOrStencil,
            bool linearFilter,
            bool clearAlpha = false)
        {
            RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
            gd.FlushAllCommands();

            using CommandBufferScoped cbs = gd.CommandBufferPool.Rent();

            for (int l = 0; l < levels; l++)
            {
                Extents2D mipSrcRegion = new(
                    srcRegion.X1 >> l,
                    srcRegion.Y1 >> l,
                    srcRegion.X2 >> l,
                    srcRegion.Y2 >> l);

                Extents2D mipDstRegion = new(
                    dstRegion.X1 >> l,
                    dstRegion.Y1 >> l,
                    dstRegion.X2 >> l,
                    dstRegion.Y2 >> l);

                for (int z = 0; z < layers; z++)
                {
                    TextureView srcView = Create2DLayerView(src, z, l);
                    TextureView dstView = Create2DLayerView(dst, z, l);

                    if (isDepthOrStencil)
                    {
                        BlitDepthStencil(
                            gd,
                            cbs,
                            srcView,
                            dstView,
                            mipSrcRegion,
                            mipDstRegion);
                    }
                    else
                    {
                        BlitColor(
                            gd,
                            cbs,
                            srcView,
                            dstView,
                            mipSrcRegion,
                            mipDstRegion,
                            linearFilter,
                            clearAlpha);
                    }

                    if (srcView != src)
                    {
                        srcView.Release();
                    }

                    if (dstView != dst)
                    {
                        dstView.Release();
                    }
                }
            }
        }
'''

HS_BLIT_NEW = '''        private static bool CanInlineHelperDraw(VulkanRenderer gd)
        {
            return gd.CommandBufferPool.OwnedByCurrentThread &&
                gd.PipelineInternal != null &&
                !gd.PipelineInternal.HasActiveQueries &&
                gd.PipelineInternal.CurrentCommandBuffer.CommandBuffer.Handle != 0;
        }

        public void Blit(
            VulkanRenderer gd,
            TextureView src,
            TextureView dst,
            Extents2D srcRegion,
            Extents2D dstRegion,
            int layers,
            int levels,
            bool isDepthOrStencil,
            bool linearFilter,
            bool clearAlpha = false)
        {
            // RewindBox (adapt_inline_helper_and_sampler_leases): record Blit inline on the active main command buffer
            // when on the render thread with no active occlusion/primitive query (BlitColor/BlitDepthStencil already
            // call _pipeline.Finish(gd, cbs) -> gd.PipelineInternal.Restore()). Avoids flushing and submitting a
            // separate command buffer on every helper blit.
            bool inline = CanInlineHelperDraw(gd);
            CommandBufferScoped cbs;

            if (inline)
            {
                gd.PipelineInternal.EndRenderPass();
                cbs = gd.PipelineInternal.CurrentCommandBuffer;
            }
            else
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
                gd.FlushAllCommands();
                cbs = gd.CommandBufferPool.Rent();
            }

            try
            {
                for (int l = 0; l < levels; l++)
                {
                    Extents2D mipSrcRegion = new(
                        srcRegion.X1 >> l,
                        srcRegion.Y1 >> l,
                        srcRegion.X2 >> l,
                        srcRegion.Y2 >> l);

                    Extents2D mipDstRegion = new(
                        dstRegion.X1 >> l,
                        dstRegion.Y1 >> l,
                        dstRegion.X2 >> l,
                        dstRegion.Y2 >> l);

                    for (int z = 0; z < layers; z++)
                    {
                        TextureView srcView = Create2DLayerView(src, z, l);
                        TextureView dstView = Create2DLayerView(dst, z, l);

                        if (isDepthOrStencil)
                        {
                            BlitDepthStencil(
                                gd,
                                cbs,
                                srcView,
                                dstView,
                                mipSrcRegion,
                                mipDstRegion);
                        }
                        else
                        {
                            BlitColor(
                                gd,
                                cbs,
                                srcView,
                                dstView,
                                mipSrcRegion,
                                mipDstRegion,
                                linearFilter,
                                clearAlpha);
                        }

                        if (srcView != src)
                        {
                            srcView.Release();
                        }

                        if (dstView != dst)
                        {
                            dstView.Release();
                        }
                    }
                }
            }
            finally
            {
                if (!inline)
                {
                    cbs.Dispose();
                }
            }
        }
'''

HS_CLEAR_OLD = '''        public void Clear(
            VulkanRenderer gd,
            TextureView dst,
            ReadOnlySpan<float> clearColor,
            uint componentMask,
            int dstWidth,
            int dstHeight,
            ComponentType type,
            Rectangle<int> scissor)
        {
            const int ClearColorBufferSize = 16;

            RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
            gd.FlushAllCommands();

            using CommandBufferScoped cbs = gd.CommandBufferPool.Rent();

            _pipeline.SetCommandBuffer(cbs);

            using ScopedTemporaryBuffer buffer = gd.BufferManager.ReserveOrCreate(gd, cbs, ClearColorBufferSize);

            buffer.Holder.SetDataUnchecked(buffer.Offset, clearColor);

            _pipeline.SetUniformBuffers([new BufferAssignment(1, buffer.Range)]);

            Span<Viewport> viewports = stackalloc Viewport[1];

            viewports[0] = new Viewport(
                new Rectangle<float>(0, 0, dstWidth, dstHeight),
                ViewportSwizzle.PositiveX,
                ViewportSwizzle.PositiveY,
                ViewportSwizzle.PositiveZ,
                ViewportSwizzle.PositiveW,
                0f,
                1f);

            IProgram program;

            if (type == ComponentType.SignedInteger)
            {
                program = _programColorClearSI;
            }
            else if (type == ComponentType.UnsignedInteger)
            {
                program = _programColorClearUI;
            }
            else
            {
                program = _programColorClearF;
            }

            _pipeline.SetProgram(program);
            _pipeline.SetRenderTarget(dst, (uint)dstWidth, (uint)dstHeight);
            _pipeline.SetRenderTargetColorMasks(new[] { componentMask });
            _pipeline.SetViewports(viewports);
            _pipeline.SetScissors([scissor]);
            _pipeline.SetPrimitiveTopology(PrimitiveTopology.TriangleStrip);
            _pipeline.Draw(4, 1, 0, 0);
            _pipeline.Finish();
        }

        public void Clear(
            VulkanRenderer gd,
            TextureView dst,
            float depthValue,
            bool depthMask,
            int stencilValue,
            int stencilMask,
            int dstWidth,
            int dstHeight,
            VkFormat dstFormat,
            Rectangle<int> scissor)
        {
            const int ClearColorBufferSize = 16;

            RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
            gd.FlushAllCommands();

            using CommandBufferScoped cbs = gd.CommandBufferPool.Rent();

            _pipeline.SetCommandBuffer(cbs);

            using ScopedTemporaryBuffer buffer = gd.BufferManager.ReserveOrCreate(gd, cbs, ClearColorBufferSize);

            buffer.Holder.SetDataUnchecked<float>(buffer.Offset, [depthValue]);

            _pipeline.SetUniformBuffers([new BufferAssignment(1, buffer.Range)]);

            Span<Viewport> viewports = stackalloc Viewport[1];

            viewports[0] = new Viewport(
                new Rectangle<float>(0, 0, dstWidth, dstHeight),
                ViewportSwizzle.PositiveX,
                ViewportSwizzle.PositiveY,
                ViewportSwizzle.PositiveZ,
                ViewportSwizzle.PositiveW,
                0f,
                1f);

            _pipeline.SetProgram(_programDepthStencilClear);
            _pipeline.SetRenderTarget(dst, (uint)dstWidth, (uint)dstHeight);
            _pipeline.SetViewports(viewports);
            _pipeline.SetScissors([scissor]);
            _pipeline.SetPrimitiveTopology(PrimitiveTopology.TriangleStrip);
            _pipeline.SetDepthTest(new DepthTestDescriptor(true, depthMask, CompareOp.Always));
            _pipeline.SetStencilTest(CreateStencilTestDescriptor(stencilMask != 0, stencilValue, 0xff, stencilMask));
            _pipeline.Draw(4, 1, 0, 0);
            _pipeline.Finish();
        }
'''

HS_CLEAR_NEW = '''        public void Clear(
            VulkanRenderer gd,
            TextureView dst,
            ReadOnlySpan<float> clearColor,
            uint componentMask,
            int dstWidth,
            int dstHeight,
            ComponentType type,
            Rectangle<int> scissor)
        {
            const int ClearColorBufferSize = 16;

            // RewindBox (adapt_inline_helper_and_sampler_leases): record masked Clear inline when no query is active.
            bool inline = CanInlineHelperDraw(gd);
            CommandBufferScoped cbs;

            if (inline)
            {
                gd.PipelineInternal.EndRenderPass();
                cbs = gd.PipelineInternal.CurrentCommandBuffer;
            }
            else
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
                gd.FlushAllCommands();
                cbs = gd.CommandBufferPool.Rent();
            }

            try
            {
                _pipeline.SetCommandBuffer(cbs);

                using ScopedTemporaryBuffer buffer = gd.BufferManager.ReserveOrCreate(gd, cbs, ClearColorBufferSize);

                buffer.Holder.SetDataUnchecked(buffer.Offset, clearColor);

                _pipeline.SetUniformBuffers([new BufferAssignment(1, buffer.Range)]);

                Span<Viewport> viewports = stackalloc Viewport[1];

                viewports[0] = new Viewport(
                    new Rectangle<float>(0, 0, dstWidth, dstHeight),
                    ViewportSwizzle.PositiveX,
                    ViewportSwizzle.PositiveY,
                    ViewportSwizzle.PositiveZ,
                    ViewportSwizzle.PositiveW,
                    0f,
                    1f);

                IProgram program;

                if (type == ComponentType.SignedInteger)
                {
                    program = _programColorClearSI;
                }
                else if (type == ComponentType.UnsignedInteger)
                {
                    program = _programColorClearUI;
                }
                else
                {
                    program = _programColorClearF;
                }

                _pipeline.SetProgram(program);
                _pipeline.SetRenderTarget(dst, (uint)dstWidth, (uint)dstHeight);
                _pipeline.SetRenderTargetColorMasks([componentMask]);
                _pipeline.SetViewports(viewports);
                _pipeline.SetScissors([scissor]);
                _pipeline.SetPrimitiveTopology(PrimitiveTopology.TriangleStrip);
                _pipeline.Draw(4, 1, 0, 0);
                _pipeline.Finish(gd, cbs);
            }
            finally
            {
                if (!inline)
                {
                    cbs.Dispose();
                }
            }
        }

        public void Clear(
            VulkanRenderer gd,
            TextureView dst,
            float depthValue,
            bool depthMask,
            int stencilValue,
            int stencilMask,
            int dstWidth,
            int dstHeight,
            VkFormat dstFormat,
            Rectangle<int> scissor)
        {
            const int ClearColorBufferSize = 16;

            // RewindBox (adapt_inline_helper_and_sampler_leases): record masked depth/stencil Clear inline when no query is active.
            bool inline = CanInlineHelperDraw(gd);
            CommandBufferScoped cbs;

            if (inline)
            {
                gd.PipelineInternal.EndRenderPass();
                cbs = gd.PipelineInternal.CurrentCommandBuffer;
            }
            else
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
                gd.FlushAllCommands();
                cbs = gd.CommandBufferPool.Rent();
            }

            try
            {
                _pipeline.SetCommandBuffer(cbs);

                using ScopedTemporaryBuffer buffer = gd.BufferManager.ReserveOrCreate(gd, cbs, ClearColorBufferSize);

                buffer.Holder.SetDataUnchecked<float>(buffer.Offset, [depthValue]);

                _pipeline.SetUniformBuffers([new BufferAssignment(1, buffer.Range)]);

                Span<Viewport> viewports = stackalloc Viewport[1];

                viewports[0] = new Viewport(
                    new Rectangle<float>(0, 0, dstWidth, dstHeight),
                    ViewportSwizzle.PositiveX,
                    ViewportSwizzle.PositiveY,
                    ViewportSwizzle.PositiveZ,
                    ViewportSwizzle.PositiveW,
                    0f,
                    1f);

                _pipeline.SetProgram(_programDepthStencilClear);
                _pipeline.SetRenderTarget(dst, (uint)dstWidth, (uint)dstHeight);
                _pipeline.SetViewports(viewports);
                _pipeline.SetScissors([scissor]);
                _pipeline.SetPrimitiveTopology(PrimitiveTopology.TriangleStrip);
                _pipeline.SetDepthTest(new DepthTestDescriptor(true, depthMask, CompareOp.Always));
                _pipeline.SetStencilTest(CreateStencilTestDescriptor(stencilMask != 0, stencilValue, 0xff, stencilMask));
                _pipeline.Draw(4, 1, 0, 0);
                _pipeline.Finish(gd, cbs);
            }
            finally
            {
                if (!inline)
                {
                    cbs.Dispose();
                }
            }
        }
'''

# --- 3. SamplerHolder.cs: track leased TextureArray membership & notify on Dispose ---

SH_USING_OLD = '''using Ryujinx.Graphics.GAL;
using Silk.NET.Vulkan;
using SamplerCreateInfo = Ryujinx.Graphics.GAL.SamplerCreateInfo;
'''

SH_USING_NEW = '''using Ryujinx.Graphics.GAL;
using Silk.NET.Vulkan;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using SamplerCreateInfo = Ryujinx.Graphics.GAL.SamplerCreateInfo;
'''

SH_FIELDS_OLD = '''        private readonly VulkanRenderer _gd;
        private readonly Auto<DisposableSampler> _sampler;
'''

SH_FIELDS_NEW = '''        private readonly VulkanRenderer _gd;
        private readonly Auto<DisposableSampler> _sampler;
        // RewindBox (adapt_inline_helper_and_sampler_leases): leased texture arrays holding this sampler. Render thread.
        private Dictionary<TextureArray, int> _arrayMembers;

        public bool Valid { get; private set; } = true;

        internal void NoteArrayMember(TextureArray array, int delta)
        {
            Dictionary<TextureArray, int> members = _arrayMembers ??= new Dictionary<TextureArray, int>(1);
            ref int count = ref CollectionsMarshal.GetValueRefOrAddDefault(members, array, out _);
            count += delta;

            if (count <= 0)
            {
                members.Remove(array);
            }
        }
'''

SH_DISPOSE_OLD = '''        public void Dispose()
        {
            if (_gd.Samplers.Remove(this))
            {
                _sampler.Dispose();
            }
        }
'''

SH_DISPOSE_NEW = '''        public void Dispose()
        {
            if (_gd.Samplers.Remove(this))
            {
                Valid = false;

                if (_arrayMembers != null && _arrayMembers.Count != 0)
                {
                    foreach (TextureArray array in _arrayMembers.Keys)
                    {
                        array.OnMemberSamplerDisposed(this);
                    }
                }

                _sampler.Dispose();
            }
        }
'''

# --- 4. TextureArray.cs: store SamplerHolder and extend ArrayLease to samplers ---

TA_SAMPLER_STORE_OLD = '''        private Auto<DisposableSampler>[] _samplers;
        private Auto<DisposableSampler>[][] _samplerPages;
        private readonly TextureBuffer[] _bufferTextureRefs;
        private bool _inventoried;
        private long _pagedAllocatedBytes;
        private DescriptorImageInfo[] _dummyPage;
        private ImageView _dummyPageView;
        private Silk.NET.Vulkan.Sampler _dummyPageSampler;

        private int PageLength(int page) => Math.Min(PageSize, _length - (page << PageShift));

        private TextureView ViewOwnerAt(int index) => _paged ? _viewPages[index >> PageShift]?[index & PageMask] : _views[index];

        private Auto<DisposableImageView> ViewAt(int index) => ViewOwnerAt(index)?.GetImageView();

        private Auto<DisposableSampler> SamplerAt(int index) => _paged ? _samplerPages?[index >> PageShift]?[index & PageMask] : _samplers?[index];
'''

TA_SAMPLER_STORE_NEW = '''        // RewindBox (adapt_inline_helper_and_sampler_leases): hold SamplerHolder directly (same reference size as
        // Auto<DisposableSampler>) so leased arrays can register and unregister membership without extra arrays.
        private SamplerHolder[] _samplers;
        private SamplerHolder[][] _samplerPages;
        private readonly TextureBuffer[] _bufferTextureRefs;
        private bool _inventoried;
        private long _pagedAllocatedBytes;
        private DescriptorImageInfo[] _dummyPage;
        private ImageView _dummyPageView;
        private Silk.NET.Vulkan.Sampler _dummyPageSampler;

        private int PageLength(int page) => Math.Min(PageSize, _length - (page << PageShift));

        private TextureView ViewOwnerAt(int index) => _paged ? _viewPages[index >> PageShift]?[index & PageMask] : _views[index];

        private Auto<DisposableImageView> ViewAt(int index) => ViewOwnerAt(index)?.GetImageView();

        private SamplerHolder SamplerHolderAt(int index) => _paged ? _samplerPages?[index >> PageShift]?[index & PageMask] : _samplers?[index];

        private Auto<DisposableSampler> SamplerAt(int index) => SamplerHolderAt(index)?.GetSampler();
'''

TA_ENSURE_SAMPLER_OLD = '''        private Auto<DisposableSampler>[] EnsureSamplerPage(int page)
        {
            if (_samplerPages == null)
            {
                _samplerPages = new Auto<DisposableSampler>[_viewPages.Length][];
                long addTable = (long)_samplerPages.Length * IntPtr.Size;
                _pagedAllocatedBytes += addTable;
                Inventory(0, addTable);
            }
            Auto<DisposableSampler>[] arr = _samplerPages[page];
            if (arr == null)
            {
                int len = PageLength(page);
                arr = new Auto<DisposableSampler>[len];
                _samplerPages[page] = arr;
                long add = (long)len * IntPtr.Size;
                _pagedAllocatedBytes += add;
                Inventory(0, add);
            }
            return arr;
        }
'''

TA_ENSURE_SAMPLER_NEW = '''        private SamplerHolder[] EnsureSamplerPage(int page)
        {
            if (_samplerPages == null)
            {
                _samplerPages = new SamplerHolder[_viewPages.Length][];
                long addTable = (long)_samplerPages.Length * IntPtr.Size;
                _pagedAllocatedBytes += addTable;
                Inventory(0, addTable);
            }
            SamplerHolder[] arr = _samplerPages[page];
            if (arr == null)
            {
                int len = PageLength(page);
                arr = new SamplerHolder[len];
                _samplerPages[page] = arr;
                long add = (long)len * IntPtr.Size;
                _pagedAllocatedBytes += add;
                Inventory(0, add);
            }
            return arr;
        }
'''

TA_LEASE_FIELDS_OLD = '''        private Dictionary<Auto<DisposableImageView>, TextureView> _viewMembers;
        private List<Auto<DisposableImageView>> _disposedMembers;
        private List<(Auto<DisposableImageView> View, TextureView Owner)> _entering;
        private List<Auto<DisposableImageView>> _leaving;
'''

TA_LEASE_FIELDS_NEW = '''        private Dictionary<Auto<DisposableImageView>, TextureView> _viewMembers;
        private List<Auto<DisposableImageView>> _disposedMembers;
        private List<(Auto<DisposableImageView> View, TextureView Owner)> _entering;
        private List<Auto<DisposableImageView>> _leaving;
        // RewindBox (adapt_inline_helper_and_sampler_leases): sampler lease state mirroring view members.
        private Dictionary<Auto<DisposableSampler>, SamplerHolder> _samplerMembers;
        private List<Auto<DisposableSampler>> _disposedSamplers;
        private List<(Auto<DisposableSampler> Sampler, SamplerHolder Owner)> _enteringSamplers;
        private List<Auto<DisposableSampler>> _leavingSamplers;
'''

TA_SETRANGE_SAMPLER_OLD = '''                Auto<DisposableSampler> previous = counted ? SamplerAt(slot) : null;
                Auto<DisposableSampler> current;

                try
                {
                    current = samplers[i] is SamplerHolder samplerHolder ? samplerHolder.GetSampler() : default;
                }
                catch
                {
                    current = default;
                }

                if (_paged)
                {
                    int page = slot >> PageShift;
                    int offset = slot & PageMask;
                    if (current != null)
                    {
                        EnsureSamplerPage(page)[offset] = current;
                    }
                    else if (_samplerPages != null && _samplerPages[page] != null)
                    {
                        _samplerPages[page][offset] = null;
                    }
                }
                else
                {
                    if (current != null && _samplers == null)
                    {
                        _samplers = new Auto<DisposableSampler>[_views.Length];
                        Inventory(0, (long)_samplers.Length * IntPtr.Size);
                    }

                    if (_samplers != null)
                    {
                        _samplers[slot] = current;
                    }
                }

                if (counted)
                {
                    SwapReference(_samplerReferences, previous, current, ref _newSamplerReferences);
                }
'''

TA_SETRANGE_SAMPLER_NEW = '''                SamplerHolder previousHolder = counted ? SamplerHolderAt(slot) : null;
                SamplerHolder currentHolder;

                try
                {
                    currentHolder = samplers[i] as SamplerHolder;
                }
                catch
                {
                    currentHolder = null;
                }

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
'''

TA_REBUILD_SAMPLER_OLD = '''                if (elementSampler != null)
                {
                    if (elementSampler.GetUnsafe().Value.Handle != 0)
                    {
                        CollectionsMarshal.GetValueRefOrAddDefault(_samplerReferences, elementSampler, out _) += run;
                    }
                    else
                    {
                        destroyed = true;
                    }
                }
'''

TA_REBUILD_SAMPLER_NEW = '''                if (elementSampler != null)
                {
                    if (elementSampler.GetUnsafe().Value.Handle != 0)
                    {
                        CollectionsMarshal.GetValueRefOrAddDefault(_samplerReferences, elementSampler, out bool seenSampler) += run;

                        // RewindBox (adapt_inline_helper_and_sampler_leases): a sampler counted now that was not a member enters below.
                        if (_leases && !seenSampler && (_samplerMembers == null || !_samplerMembers.ContainsKey(elementSampler)))
                        {
                            (_enteringSamplers ??= []).Add((elementSampler, SamplerHolderAt(i)));
                        }
                    }
                    else
                    {
                        destroyed = true;
                    }
                }
'''

TA_SYNC_MEMBERS_OLD = '''            if (_entering != null)
            {
                foreach ((Auto<DisposableImageView> member, TextureView owner) in _entering)
                {
                    EnterMember(member, owner);
                }

                _entering.Clear();
            }
        }
'''

TA_SYNC_MEMBERS_NEW = '''            if (_entering != null)
            {
                foreach ((Auto<DisposableImageView> member, TextureView owner) in _entering)
                {
                    EnterMember(member, owner);
                }

                _entering.Clear();
            }

            if (_samplerMembers != null && _samplerMembers.Count != 0)
            {
                List<Auto<DisposableSampler>> leavingSamplers = _leavingSamplers ??= [];

                foreach (Auto<DisposableSampler> member in _samplerMembers.Keys)
                {
                    if (!_samplerReferences.ContainsKey(member))
                    {
                        leavingSamplers.Add(member);
                    }
                }

                foreach (Auto<DisposableSampler> member in leavingSamplers)
                {
                    LeaveSamplerMember(member);
                }

                leavingSamplers.Clear();
            }

            if (_enteringSamplers != null)
            {
                foreach ((Auto<DisposableSampler> member, SamplerHolder owner) in _enteringSamplers)
                {
                    EnterSamplerMember(member, owner);
                }

                _enteringSamplers.Clear();
            }
        }
'''

TA_ON_DISPOSED_OLD = '''        internal void OnMemberViewDisposed(TextureView owner)
        {
            Auto<DisposableImageView> view = owner.GetImageView();

            if (!_leases || _viewMembers == null || !_viewMembers.ContainsKey(view))
            {
                return;
            }

            TakeByHolders(view);

            if (!(_disposedMembers ??= []).Contains(view))
            {
                _disposedMembers.Add(view);
            }
        }
'''

TA_ON_DISPOSED_NEW = '''        internal void OnMemberViewDisposed(TextureView owner)
        {
            Auto<DisposableImageView> view = owner.GetImageView();

            if (!_leases || _viewMembers == null || !_viewMembers.ContainsKey(view))
            {
                return;
            }

            TakeByHolders(view);

            if (!(_disposedMembers ??= []).Contains(view))
            {
                _disposedMembers.Add(view);
            }
        }

        // RewindBox (adapt_inline_helper_and_sampler_leases): sampler lease membership transitions and disposal hook.
        private void SwapSamplerMember(SamplerHolder previous, SamplerHolder current)
        {
            Auto<DisposableSampler> previousSampler = previous?.GetSampler();
            Auto<DisposableSampler> currentSampler = current?.GetSampler();

            if (ReferenceEquals(previousSampler, currentSampler))
            {
                return;
            }

            if (previousSampler != null)
            {
                ref int count = ref CollectionsMarshal.GetValueRefOrNullRef(_samplerReferences, previousSampler);

                if (!Unsafe.IsNullRef(ref count) && --count <= 0)
                {
                    _samplerReferences.Remove(previousSampler);
                    LeaveSamplerMember(previousSampler);
                }
            }

            if (currentSampler != null && ++CollectionsMarshal.GetValueRefOrAddDefault(_samplerReferences, currentSampler, out _) == 1)
            {
                EnterSamplerMember(currentSampler, current);
            }
        }

        private void EnterSamplerMember(Auto<DisposableSampler> sampler, SamplerHolder owner)
        {
            if (!(_samplerMembers ??= new Dictionary<Auto<DisposableSampler>, SamplerHolder>()).TryAdd(sampler, owner))
            {
                return;
            }

            owner?.NoteArrayMember(this, 1);

            if (owner == null || !owner.Valid)
            {
                TakeByHolders(sampler);
                (_disposedSamplers ??= []).Add(sampler);
            }
        }

        private void LeaveSamplerMember(Auto<DisposableSampler> sampler)
        {
            if (_samplerMembers == null || !_samplerMembers.Remove(sampler, out SamplerHolder owner))
            {
                return;
            }

            owner?.NoteArrayMember(this, -1);
            _disposedSamplers?.Remove(sampler);

            TakeByHolders(sampler);
        }

        private void TakeByHolders(Auto<DisposableSampler> sampler)
        {
            Auto<ArrayLease> lease = _lease;

            for (ulong mask = lease != null ? _leaseScopeMask : 0; mask != 0; mask &= mask - 1)
            {
                CommandBufferScoped scope = _leaseScopes[System.Numerics.BitOperations.TrailingZeroCount(mask)];

                if (lease.HasCommandBufferDependency(scope))
                {
                    sampler.Get(scope);
                    RenderDetail.ArrayLeaseTakes++;
                }
            }
        }

        internal void OnMemberSamplerDisposed(SamplerHolder owner)
        {
            Auto<DisposableSampler> sampler = owner.GetSampler();

            if (!_leases || _samplerMembers == null || !_samplerMembers.ContainsKey(sampler))
            {
                return;
            }

            TakeByHolders(sampler);

            if (!(_disposedSamplers ??= []).Contains(sampler))
            {
                _disposedSamplers.Add(sampler);
            }
        }
'''

TA_ADD_REFS_OLD = '''            bool destroyed = false;
            int referenced = _samplerReferences.Count;

            if (_leases)
            {
                // RewindBox (adapt_array_reference_leases): the lease, and the members disposed while counted.
                (_lease ??= new Auto<ArrayLease>(new ArrayLease())).Get(cbs);
                (_leaseScopes ??= new CommandBufferScoped[64])[cbs.CommandBufferIndex] = cbs;
                _leaseScopeMask |= 1UL << cbs.CommandBufferIndex;
                referenced++;

                if (_disposedMembers != null)
                {
                    foreach (Auto<DisposableImageView> view in _disposedMembers)
                    {
                        destroyed |= view.Get(cbs).Value.Handle == 0;
                    }

                    referenced += _disposedMembers.Count;
                }
            }
            else
            {
                foreach (Auto<DisposableImageView> view in _viewReferences.Keys)
                {
                    destroyed |= view.Get(cbs).Value.Handle == 0;
                }

                referenced += _viewReferences.Count;
            }

            foreach (Auto<DisposableSampler> sampler in _samplerReferences.Keys)
            {
                destroyed |= sampler.Get(cbs).Value.Handle == 0;
            }
'''

TA_ADD_REFS_NEW = '''            bool destroyed = false;
            int referenced = 0;

            if (_leases)
            {
                // RewindBox (adapt_array_reference_leases + adapt_inline_helper_and_sampler_leases): one lease covers
                // both live views and live samplers; only members disposed while counted are referenced directly.
                (_lease ??= new Auto<ArrayLease>(new ArrayLease())).Get(cbs);
                (_leaseScopes ??= new CommandBufferScoped[64])[cbs.CommandBufferIndex] = cbs;
                _leaseScopeMask |= 1UL << cbs.CommandBufferIndex;
                referenced++;

                if (_disposedMembers != null)
                {
                    foreach (Auto<DisposableImageView> view in _disposedMembers)
                    {
                        destroyed |= view.Get(cbs).Value.Handle == 0;
                    }

                    referenced += _disposedMembers.Count;
                }

                if (_disposedSamplers != null)
                {
                    foreach (Auto<DisposableSampler> sampler in _disposedSamplers)
                    {
                        destroyed |= sampler.Get(cbs).Value.Handle == 0;
                    }

                    referenced += _disposedSamplers.Count;
                }
            }
            else
            {
                foreach (Auto<DisposableImageView> view in _viewReferences.Keys)
                {
                    destroyed |= view.Get(cbs).Value.Handle == 0;
                }

                foreach (Auto<DisposableSampler> sampler in _samplerReferences.Keys)
                {
                    destroyed |= sampler.Get(cbs).Value.Handle == 0;
                }

                referenced += _viewReferences.Count + _samplerReferences.Count;
            }
'''

TA_ADD_NEW_REFS_OLD = '''            if (views > MaxNewReferences || samplers > MaxNewReferences)
            {
                return false;
            }

            long start = RenderStageTimer.Now();
'''

TA_ADD_NEW_REFS_NEW = '''            if (views > MaxNewReferences || samplers > MaxNewReferences)
            {
                return false;
            }

            if (_leases && views == 0 && samplers == 0)
            {
                _referencesSequence = _changeSequence;
                return true;
            }

            long start = RenderStageTimer.Now();
'''

TA_REFRESH_PAGED_OLD = '''                    TextureView[] vp = _viewPages[p];
                    Auto<DisposableSampler>[] sp = _samplerPages?[p];
                    DescriptorImageInfo[] tp = _texturePages[p];
'''

TA_REFRESH_PAGED_NEW = '''                    TextureView[] vp = _viewPages[p];
                    SamplerHolder[] sp = _samplerPages?[p];
                    DescriptorImageInfo[] tp = _texturePages[p];
'''

TA_REFRESH_ELEM_OLD = '''                        Auto<DisposableImageView> ev = vp?[j]?.GetImageView();
                        Auto<DisposableSampler> es = sp?[j];
'''

TA_REFRESH_ELEM_NEW = '''                        Auto<DisposableImageView> ev = vp?[j]?.GetImageView();
                        Auto<DisposableSampler> es = sp?[j]?.GetSampler();
'''

TA_RELEASE_OLD = '''            _disposedMembers?.Clear();
            _addedStorages?.Clear();
            _lease?.Dispose();
'''

TA_RELEASE_NEW = '''            if (_samplerMembers != null)
            {
                foreach (KeyValuePair<Auto<DisposableSampler>, SamplerHolder> member in _samplerMembers)
                {
                    TakeByHolders(member.Key);
                    member.Value?.NoteArrayMember(this, -1);
                }

                _samplerMembers.Clear();
            }

            _disposedMembers?.Clear();
            _disposedSamplers?.Clear();
            _addedStorages?.Clear();
            _lease?.Dispose();
'''

PAIRS = (
    (PIPELINE_FULL, PF_QUERIES_OLD, PF_QUERIES_NEW),
    (HELPER_SHADER, HS_BLIT_OLD, HS_BLIT_NEW),
    (HELPER_SHADER, HS_CLEAR_OLD, HS_CLEAR_NEW),
    (SAMPLER_HOLDER, SH_USING_OLD, SH_USING_NEW),
    (SAMPLER_HOLDER, SH_FIELDS_OLD, SH_FIELDS_NEW),
    (SAMPLER_HOLDER, SH_DISPOSE_OLD, SH_DISPOSE_NEW),
    (TEXTURE_ARRAY, TA_SAMPLER_STORE_OLD, TA_SAMPLER_STORE_NEW),
    (TEXTURE_ARRAY, TA_ENSURE_SAMPLER_OLD, TA_ENSURE_SAMPLER_NEW),
    (TEXTURE_ARRAY, TA_LEASE_FIELDS_OLD, TA_LEASE_FIELDS_NEW),
    (TEXTURE_ARRAY, TA_SETRANGE_SAMPLER_OLD, TA_SETRANGE_SAMPLER_NEW),
    (TEXTURE_ARRAY, TA_REBUILD_SAMPLER_OLD, TA_REBUILD_SAMPLER_NEW),
    (TEXTURE_ARRAY, TA_SYNC_MEMBERS_OLD, TA_SYNC_MEMBERS_NEW),
    (TEXTURE_ARRAY, TA_ON_DISPOSED_OLD, TA_ON_DISPOSED_NEW),
    (TEXTURE_ARRAY, TA_ADD_REFS_OLD, TA_ADD_REFS_NEW),
    (TEXTURE_ARRAY, TA_ADD_NEW_REFS_OLD, TA_ADD_NEW_REFS_NEW),
    (TEXTURE_ARRAY, TA_REFRESH_PAGED_OLD, TA_REFRESH_PAGED_NEW),
    (TEXTURE_ARRAY, TA_REFRESH_ELEM_OLD, TA_REFRESH_ELEM_NEW),
    (TEXTURE_ARRAY, TA_RELEASE_OLD, TA_RELEASE_NEW),
)

TOUCHED = (HELPER_SHADER, PIPELINE_FULL, TEXTURE_ARRAY, SAMPLER_HOLDER)


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return [source / name for name in TOUCHED]
