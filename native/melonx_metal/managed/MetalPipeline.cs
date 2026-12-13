// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Threading;
using Ryujinx.Graphics.GAL;
using Ryujinx.Graphics.Shader;

namespace Ryujinx.Library.Metal;

internal sealed class MetalPipeline : IPipeline, IDisposable
{
    private const int MaxColorTargets = 8;
    private const int MaxUniformSlots = 64;
    private const int MaxStorageSlots = 64;
    private const int MaxStageResources = 64;

    private readonly MetalRenderer _renderer;
    private readonly ulong _device;

    private MetalProgram _program;
    private readonly MetalTexture[] _colorTargets = new MetalTexture[MaxColorTargets];
    private MetalTexture _depthStencilTarget;
    private bool _renderPassActive;

    private readonly uint[] _colorWriteMasks = new uint[MaxColorTargets];
    private readonly BlendDescriptor[] _blends = new BlendDescriptor[MaxColorTargets];
    private readonly RbxMetalViewport[] _viewports = new RbxMetalViewport[16];
    private int _viewportCount = 1;
    private readonly RbxMetalScissor[] _scissors = new RbxMetalScissor[16];
    private int _scissorCount = 1;

    private DepthTestDescriptor _depthTest = new(false, false, CompareOp.Always);
    private StencilTestDescriptor _stencilTest;
    private bool _cullEnable;
    private Face _cullFace = Face.Back;
    private FrontFace _frontFace = FrontFace.Clockwise;
    private bool _depthClamp;
    private PolygonModeMask _biasMask;
    private float _biasFactor;
    private float _biasUnits;
    private float _biasClamp;
    private PolygonMode _polygonMode = PolygonMode.Fill;
    private bool _rasterizerDiscard;
    private MultisampleDescriptor _multisample;
    private PrimitiveTopology _topology = PrimitiveTopology.Triangles;
    private bool _primitiveRestart;
    private int _primitiveRestartIndex;

    private VertexAttribDescriptor[] _vertexAttribs = Array.Empty<VertexAttribDescriptor>();
    private readonly VertexBufferDescriptor[] _vertexBuffers = new VertexBufferDescriptor[32];
    private int _vertexBufferCount;
    private BufferRange _indexBuffer;
    private IndexType _indexType = IndexType.UShort;

    private readonly BufferRange[] _uniformBuffers = new BufferRange[MaxUniformSlots];
    private readonly BufferRange[] _storageBuffers = new BufferRange[MaxStorageSlots];
    private readonly (MetalTexture Texture, MetalSampler Sampler)[,] _textures = new (MetalTexture, MetalSampler)[(int)ShaderStage.Count, MaxStageResources];
    private readonly MetalTexture[,] _images = new MetalTexture[(int)ShaderStage.Count, MaxStageResources];
    private readonly MetalTextureArray[,] _textureArrays = new MetalTextureArray[(int)ShaderStage.Count, MaxStageResources];
    private readonly MetalImageArray[,] _imageArrays = new MetalImageArray[(int)ShaderStage.Count, MaxStageResources];
    private readonly MetalTextureArray[,] _separateTextureArrays = new MetalTextureArray[(int)ShaderStage.Count, 8];
    private readonly MetalImageArray[,] _separateImageArrays = new MetalImageArray[(int)ShaderStage.Count, 8];

    private bool _stateDirty = true;
    private bool _depthStencilDirty = true;
    private bool _rasterizerDirty = true;
    private bool _viewportsDirty = true;
    private bool _scissorsDirty = true;
    private bool _blendColorDirty = true;
    private ColorF _blendColor;

    private ulong _scratchIndexHandle;
    private ulong _scratchIndexCapacity;
    private int _disposed;

    public MetalPipeline(MetalRenderer renderer, ulong device)
    {
        _renderer = renderer;
        _device = device;
        Array.Fill(_colorWriteMasks, 0xFu);
        _viewports[0] = new RbxMetalViewport { X = 0f, Y = 0f, Width = 1280f, Height = 720f, ZNear = 0f, ZFar = 1f };
        _scissors[0] = new RbxMetalScissor { X = 0u, Y = 0u, Width = 16384u, Height = 16384u };
    }

    public void EndActiveRenderPass()
    {
        if (!_renderPassActive) return;
        MetalRhiNative.CmdEndRenderPass(_device);
        _renderPassActive = false;
    }

    public void Barrier()
    {
        MetalRhiNative.CmdMemoryBarrier(_device, 3u);
    }

    public void CommandBufferBarrier()
    {
        EndActiveRenderPass();
        MetalRhiNative.CmdMemoryBarrier(_device, 3u);
    }

    public void TextureBarrier()
    {
        MetalRhiNative.CmdMemoryBarrier(_device, 2u);
    }

    public void TextureBarrierTiled()
    {
        MetalRhiNative.CmdMemoryBarrier(_device, 2u);
    }

    public void BeginTransformFeedback(PrimitiveTopology topology) => _ = topology;
    public void EndTransformFeedback() { }
    public void SetTransformFeedbackBuffers(ReadOnlySpan<BufferRange> buffers) => _ = buffers;

    public void ClearBuffer(BufferHandle destination, int offset, int size, uint value)
    {
        EndActiveRenderPass();
        ulong buf = MetalBuffer.FromGalHandle(destination);
        if (buf == 0 || size <= 0) return;
        MetalRhiNative.BufferFill(_device, buf, (ulong)Math.Max(0, offset), (ulong)size, value);
    }

    public void CopyBuffer(BufferHandle source, BufferHandle destination, int srcOffset, int dstOffset, int size)
    {
        EndActiveRenderPass();
        ulong src = MetalBuffer.FromGalHandle(source);
        ulong dst = MetalBuffer.FromGalHandle(destination);
        if (src == 0 || dst == 0 || size <= 0) return;
        MetalRhiNative.BufferCopy(_device, src, (ulong)Math.Max(0, srcOffset), dst, (ulong)Math.Max(0, dstOffset), (ulong)size);
    }

    public void ClearRenderTargetColor(int index, int layer, int layerCount, uint componentMask, ColorF color)
    {
        _ = layer;
        _ = layerCount;
        _ = componentMask;
        if ((uint)index >= MaxColorTargets || _colorTargets[index] == null || _colorTargets[index].NativeHandle == 0)
        {
            return;
        }

        EndActiveRenderPass();
        BeginRenderPassInternal(clearColorIndex: index, clearColor: color, clearDepth: false, 1.0f, clearStencil: false, 0u);
    }

    public void ClearRenderTargetDepthStencil(
        int layer,
        int layerCount,
        float depthValue,
        bool depthMask,
        int stencilValue,
        int stencilMask)
    {
        _ = layer;
        _ = layerCount;
        if (_depthStencilTarget == null || _depthStencilTarget.NativeHandle == 0)
        {
            return;
        }

        EndActiveRenderPass();
        BeginRenderPassInternal(
            clearColorIndex: -1,
            clearColor: default,
            clearDepth: depthMask,
            depthVal: depthValue,
            clearStencil: stencilMask != 0,
            stencilVal: (uint)stencilValue);
    }

    private void BeginRenderPassInternal(
        int clearColorIndex,
        ColorF clearColor,
        bool clearDepth,
        float depthVal,
        bool clearStencil,
        uint stencilVal)
    {
        uint maxW = 1u;
        uint maxH = 1u;
        int lastColor = -1;
        var pass = new RbxMetalRenderPassDesc
        {
            ClearDepth = depthVal,
            ClearStencil = stencilVal,
            VisibilityBufferEnabled = _renderer.CounterPool.HasActiveOcclusionQuery ? (byte)1 : (byte)0,
        };

        for (int i = 0; i < MaxColorTargets; i++)
        {
            MetalTexture rt = _colorTargets[i];
            if (rt == null || rt.NativeHandle == 0) continue;
            lastColor = i;
            maxW = Math.Max(maxW, rt.NativeWidth);
            maxH = Math.Max(maxH, rt.NativeHeight);

            // C-ABI contract (melonx_metal_rhi.h): load_action 0=Load, 1=Clear, 2=DontCare; store_action 0=Store, 1=DontCare.
            byte load = (clearColorIndex == i) ? (byte)1 : (rt.IsMemoryless ? (byte)2 : (byte)0);
            byte store = rt.IsMemoryless ? (byte)1 : (byte)0;

            RbxMetalDescHelpers.SetColorAttachment(ref pass, i, new RbxMetalColorAttachment
            {
                Texture = rt.NativeHandle,
                MipLevel = 0u,
                Slice = 0u,
                ClearR = clearColorIndex == i ? clearColor.Red : 0f,
                ClearG = clearColorIndex == i ? clearColor.Green : 0f,
                ClearB = clearColorIndex == i ? clearColor.Blue : 0f,
                ClearA = clearColorIndex == i ? clearColor.Alpha : 1f,
                LoadAction = load,
                StoreAction = store,
            });
        }

        pass.ColorCount = (uint)(lastColor + 1);

        if (_depthStencilTarget != null && _depthStencilTarget.NativeHandle != 0)
        {
            maxW = Math.Max(maxW, _depthStencilTarget.NativeWidth);
            maxH = Math.Max(maxH, _depthStencilTarget.NativeHeight);
            bool hasDepth = _depthStencilTarget.Format is RbxMetalPixelFormat.D16Unorm or RbxMetalPixelFormat.D32Float
                or RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8;
            bool hasStencil = _depthStencilTarget.Format is RbxMetalPixelFormat.S8Uint
                or RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8;

            if (hasDepth)
            {
                pass.DepthTexture = _depthStencilTarget.NativeHandle;
                pass.DepthLoadAction = clearDepth ? (byte)1 : (_depthStencilTarget.IsMemoryless ? (byte)2 : (byte)0);
                pass.DepthStoreAction = _depthStencilTarget.IsMemoryless ? (byte)1 : (byte)0;
            }
            if (hasStencil)
            {
                pass.StencilTexture = _depthStencilTarget.NativeHandle;
                pass.StencilLoadAction = clearStencil ? (byte)1 : (_depthStencilTarget.IsMemoryless ? (byte)2 : (byte)0);
                pass.StencilStoreAction = _depthStencilTarget.IsMemoryless ? (byte)1 : (byte)0;
            }
        }

        if (pass.ColorCount == 0 && pass.DepthTexture == 0 && pass.StencilTexture == 0)
        {
            return;
        }

        pass.RenderWidth = maxW;
        pass.RenderHeight = maxH;

        if (MetalRhiNative.CmdBeginRenderPass(_device, ref pass) == (int)RbxMetalStatus.Ok)
        {
            _renderPassActive = true;
            _stateDirty = true;
            _depthStencilDirty = true;
            _rasterizerDirty = true;
            _viewportsDirty = true;
            _scissorsDirty = true;
            _blendColorDirty = true;
        }
    }

    public void DispatchCompute(int groupsX, int groupsY, int groupsZ)
    {
        if (groupsX <= 0 || groupsY <= 0 || groupsZ <= 0 || _program == null || !_program.IsCompute) return;
        if (_program.CheckProgramLink(blocking: true) != ProgramLinkStatus.Success) return;

        ulong pso = _program.ComputePipelineHandle;
        if (pso == 0) return;

        EndActiveRenderPass();
        if (MetalRhiNative.CmdSetComputePipeline(_device, pso) != (int)RbxMetalStatus.Ok) return;

        BindStageResources(ShaderStage.Compute, _program.ComputeBindings, _program.NeedsComputeBufferSizes);
        MetalRhiNative.CmdDispatchCompute(_device, (uint)groupsX, (uint)groupsY, (uint)groupsZ, 0u, 0u, 0u);
    }

    public void Draw(int vertexCount, int instanceCount, int firstVertex, int firstInstance)
    {
        if (vertexCount <= 0 || instanceCount <= 0) return;
        if (!PrepareGraphicsDraw(out uint firstVbSlot)) return;

        if (NeedsTopologyExpansion(_topology))
        {
            int expandedCount = GetExpandedIndexCount(_topology, vertexCount);
            if (expandedCount > 0 && EnsureExpandedNonIndexedBuffer(_topology, firstVertex, vertexCount, out ulong expBuf))
            {
                MetalRhiNative.CmdDrawIndexed(
                    _device,
                    (uint)RbxMetalPrimitive.Triangle,
                    1u,
                    expBuf,
                    0ul,
                    (uint)expandedCount,
                    (uint)instanceCount,
                    0,
                    (uint)Math.Max(0, firstInstance));
            }
            _ = firstVbSlot;
            return;
        }

        MetalRhiNative.CmdDraw(
            _device,
            (uint)ToMetalPrimitive(_topology),
            (uint)Math.Max(0, firstVertex),
            (uint)vertexCount,
            (uint)instanceCount,
            (uint)Math.Max(0, firstInstance));
    }

    public void DrawIndexed(int indexCount, int instanceCount, int firstIndex, int firstVertex, int firstInstance)
    {
        if (indexCount <= 0 || instanceCount <= 0 || _indexBuffer.Handle == BufferHandle.Null) return;
        ulong ibHandle = MetalBuffer.FromGalHandle(_indexBuffer.Handle);
        if (ibHandle == 0) return;
        if (!PrepareGraphicsDraw(out _)) return;

        if (_indexType == IndexType.UByte || NeedsTopologyExpansion(_topology))
        {
            if (EnsureConvertedIndexBuffer(ibHandle, _indexBuffer.Offset, _indexType, _topology, firstIndex, indexCount, out ulong convBuf, out int outCount, out RbxMetalPrimitive outPrim, out bool isUInt32))
            {
                MetalRhiNative.CmdDrawIndexed(
                    _device,
                    (uint)outPrim,
                    isUInt32 ? 1u : 0u,
                    convBuf,
                    0ul,
                    (uint)outCount,
                    (uint)instanceCount,
                    firstVertex,
                    (uint)Math.Max(0, firstInstance));
            }
            return;
        }

        uint elemSize = _indexType == IndexType.UInt ? 4u : 2u;
        ulong offset = (ulong)Math.Max(0, _indexBuffer.Offset) + (ulong)Math.Max(0, firstIndex) * elemSize;
        MetalRhiNative.CmdDrawIndexed(
            _device,
            (uint)ToMetalPrimitive(_topology),
            _indexType == IndexType.UInt ? 1u : 0u,
            ibHandle,
            offset,
            (uint)indexCount,
            (uint)instanceCount,
            firstVertex,
            (uint)Math.Max(0, firstInstance));
    }

    public void DrawIndirect(BufferRange indirectBuffer)
    {
        ulong ind = MetalBuffer.FromGalHandle(indirectBuffer.Handle);
        if (ind == 0 || !PrepareGraphicsDraw(out _)) return;
        MetalRhiNative.CmdDrawIndirect(_device, (uint)ToMetalPrimitive(_topology), ind, (ulong)Math.Max(0, indirectBuffer.Offset));
    }

    public void DrawIndirectCount(BufferRange indirectBuffer, BufferRange parameterBuffer, int maxDrawCount, int stride)
    {
        _ = parameterBuffer;
        _ = maxDrawCount;
        _ = stride;
        DrawIndirect(indirectBuffer);
    }

    public void DrawIndexedIndirect(BufferRange indirectBuffer)
    {
        ulong ind = MetalBuffer.FromGalHandle(indirectBuffer.Handle);
        ulong ib = MetalBuffer.FromGalHandle(_indexBuffer.Handle);
        if (ind == 0 || ib == 0 || _indexType == IndexType.UByte || !PrepareGraphicsDraw(out _)) return;
        MetalRhiNative.CmdDrawIndexedIndirect(
            _device,
            (uint)ToMetalPrimitive(_topology),
            _indexType == IndexType.UInt ? 1u : 0u,
            ib,
            (ulong)Math.Max(0, _indexBuffer.Offset),
            ind,
            (ulong)Math.Max(0, indirectBuffer.Offset));
    }

    public void DrawIndexedIndirectCount(BufferRange indirectBuffer, BufferRange parameterBuffer, int maxDrawCount, int stride)
    {
        _ = parameterBuffer;
        _ = maxDrawCount;
        _ = stride;
        DrawIndexedIndirect(indirectBuffer);
    }

    public void DrawTexture(ITexture texture, ISampler sampler, Extents2DF srcRegion, Extents2DF dstRegion)
    {
        _ = sampler;
        if (texture is not MetalTexture srcTex || srcTex.NativeHandle == 0 || srcTex.IsMemoryless) return;
        MetalTexture dstTex = _colorTargets[0];
        if (dstTex == null || dstTex.NativeHandle == 0 || dstTex.IsMemoryless) return;

        EndActiveRenderPass();

        float sw = Math.Max(1f, srcTex.Width);
        float sh = Math.Max(1f, srcTex.Height);
        float dw = Math.Max(1f, dstTex.Width);
        float dh = Math.Max(1f, dstTex.Height);

        MetalRhiNative.TextureBlitScaled(
            _device,
            srcTex.NativeHandle, 0u, 0u,
            srcRegion.X1 / sw, srcRegion.Y1 / sh, srcRegion.X2 / sw, srcRegion.Y2 / sh,
            dstTex.NativeHandle, 0u, 0u,
            dstRegion.X1 / dw, dstRegion.Y1 / dh, dstRegion.X2 / dw, dstRegion.Y2 / dh,
            linearFilter: 1);
    }

    private bool PrepareGraphicsDraw(out uint firstVbSlot)
    {
        firstVbSlot = 0;
        if (_program == null || _program.IsCompute) return false;
        if (_program.CheckProgramLink(blocking: true) != ProgramLinkStatus.Success) return false;

        firstVbSlot = _program.FirstVbSlot;
        if (!_renderPassActive)
        {
            BeginRenderPassInternal(-1, default, false, 1.0f, false, 0u);
            if (!_renderPassActive) return false;
        }

        if (_stateDirty)
        {
            var desc = BuildCurrentRenderPipelineDesc(firstVbSlot, out var vbBindings, out int vbBindCount);
            var key = MetalProgram.BuildKeyFromDesc(in desc, _topology);
            ulong pso = _program.GetOrCreateGraphicsPipeline(in desc, in key);
            if (pso == 0) return false;

            if (MetalRhiNative.CmdSetRenderPipeline(_device, pso) != (int)RbxMetalStatus.Ok) return false;
            for (int i = 0; i < vbBindCount; i++)
            {
                var b = vbBindings[i];
                MetalRhiNative.CmdBindVertexBuffer(_device, b.Slot, b.Buffer, b.Offset);
            }
            _stateDirty = false;
        }
        else
        {
            BindCompactedVertexBuffers(firstVbSlot);
        }

        if (_depthStencilDirty)
        {
            var ds = BuildDepthStencilDesc();
            MetalRhiNative.CmdSetDepthStencilState(
                _device,
                ref ds,
                (uint)(_stencilTest.FrontFuncRef & 0xFF),
                (uint)(_stencilTest.BackFuncRef & 0xFF));
            _depthStencilDirty = false;
        }

        if (_rasterizerDirty)
        {
            uint cull = _cullEnable ? _cullFace switch
            {
                Face.Front => 1u,
                Face.Back => 2u,
                _ => 2u,
            } : 0u;
            uint front = _frontFace == FrontFace.Clockwise ? 1u : 0u; // Flipped for Y origin like Vulkan EnumConversion.
            uint clip = _depthClamp ? 1u : 0u;
            uint fill = _polygonMode == PolygonMode.Line ? 1u : 0u;
            float slope = _biasMask != 0 ? _biasFactor : 0f;
            float units = _biasMask != 0 ? _biasUnits : 0f;
            float clamp = _biasMask != 0 ? _biasClamp : 0f;
            MetalRhiNative.CmdSetRasterizerState(_device, cull, front, clip, fill, slope, units, clamp);
            _rasterizerDirty = false;
        }

        if (_blendColorDirty)
        {
            MetalRhiNative.CmdSetBlendColor(_device, _blendColor.Red, _blendColor.Green, _blendColor.Blue, _blendColor.Alpha);
            _blendColorDirty = false;
        }

        if (_viewportsDirty)
        {
            unsafe
            {
                fixed (RbxMetalViewport* vpPtr = _viewports)
                {
                    MetalRhiNative.CmdSetViewports(_device, vpPtr, (uint)Math.Max(1, _viewportCount));
                }
            }
            _viewportsDirty = false;
        }

        if (_scissorsDirty)
        {
            unsafe
            {
                fixed (RbxMetalScissor* scPtr = _scissors)
                {
                    MetalRhiNative.CmdSetScissors(_device, scPtr, (uint)Math.Max(1, _scissorCount));
                }
            }
            _scissorsDirty = false;
        }

        BindStageResources(ShaderStage.Vertex, _program.VertexBindings, _program.NeedsVertexBufferSizes);
        BindStageResources(ShaderStage.Fragment, _program.FragmentBindings, _program.NeedsFragmentBufferSizes);
        return true;
    }

    private unsafe void BindStageResources(ShaderStage stage, RbxMetalShaderBinding[] bindings, bool pushBufferSizes)
    {
        if (bindings == null || bindings.Length == 0) return;
        uint stageId = stage switch
        {
            ShaderStage.Vertex => (uint)RbxMetalShaderStage.Vertex,
            ShaderStage.Fragment => (uint)RbxMetalShaderStage.Fragment,
            _ => (uint)RbxMetalShaderStage.Compute,
        };
        int stIdx = (int)stage;

        uint* ssboSizes = stackalloc uint[32];
        uint maxSsboIndex = 0;

        for (int i = 0; i < bindings.Length; i++)
        {
            ref readonly RbxMetalShaderBinding b = ref bindings[i];
            var kind = (RbxMetalBindingKind)b.Kind;
            switch (kind)
            {
                case RbxMetalBindingKind.Ubo:
                {
                    BufferRange r = b.Binding < MaxUniformSlots ? _uniformBuffers[b.Binding] : default;
                    ulong h = MetalBuffer.FromGalHandle(r.Handle);
                    MetalRhiNative.CmdBindBuffer(_device, stageId, b.MslSlot, h, (ulong)Math.Max(0, r.Offset), (ulong)Math.Max(0, r.Size));
                    break;
                }
                case RbxMetalBindingKind.Ssbo:
                {
                    BufferRange r = b.Binding < MaxStorageSlots ? _storageBuffers[b.Binding] : default;
                    ulong h = MetalBuffer.FromGalHandle(r.Handle);
                    MetalRhiNative.CmdBindBuffer(_device, stageId, b.MslSlot, h, (ulong)Math.Max(0, r.Offset), (ulong)Math.Max(0, r.Size));
                    if (b.Binding < 32u)
                    {
                        ssboSizes[b.Binding] = (uint)Math.Max(0, r.Size);
                        maxSsboIndex = Math.Max(maxSsboIndex, b.Binding + 1u);
                    }
                    break;
                }
                case RbxMetalBindingKind.Texture:
                case RbxMetalBindingKind.BufferTexture:
                {
                    ulong th = b.Binding < MaxStageResources ? _textures[stIdx, b.Binding].Texture?.NativeHandle ?? 0ul : 0ul;
                    MetalRhiNative.CmdBindTexture(_device, stageId, b.MslSlot, th);
                    break;
                }
                case RbxMetalBindingKind.Sampler:
                {
                    ulong sh = b.Binding < MaxStageResources ? _textures[stIdx, b.Binding].Sampler?.NativeHandle ?? 0ul : 0ul;
                    MetalRhiNative.CmdBindSampler(_device, stageId, b.MslSlot, sh);
                    break;
                }
                case RbxMetalBindingKind.SampledImage:
                {
                    var entry = b.Binding < MaxStageResources ? _textures[stIdx, b.Binding] : default;
                    MetalRhiNative.CmdBindTexture(_device, stageId, b.MslSlot, entry.Texture?.NativeHandle ?? 0ul);
                    if (b.MslSecondarySlot != uint.MaxValue)
                    {
                        MetalRhiNative.CmdBindSampler(_device, stageId, b.MslSecondarySlot, entry.Sampler?.NativeHandle ?? 0ul);
                    }
                    break;
                }
                case RbxMetalBindingKind.Image:
                {
                    ulong ih = b.Binding < MaxStageResources ? _images[stIdx, b.Binding]?.NativeHandle ?? 0ul : 0ul;
                    MetalRhiNative.CmdBindTexture(_device, stageId, b.MslSlot, ih);
                    break;
                }
                case RbxMetalBindingKind.ArgBuffer:
                {
                    ulong arrHandle = 0;
                    if (b.Set >= 4u)
                    {
                        int extraIdx = (int)(b.Set - 4u);
                        if (extraIdx < 8)
                        {
                            MetalTextureArray sepTex = _separateTextureArrays[stIdx, extraIdx];
                            MetalImageArray sepImg = _separateImageArrays[stIdx, extraIdx];
                            if (sepTex != null) arrHandle = sepTex.FlushAndGetHandle();
                            else if (sepImg != null) arrHandle = sepImg.FlushAndGetHandle();
                        }
                    }
                    else if (b.Binding < MaxStageResources)
                    {
                        MetalTextureArray texArr = _textureArrays[stIdx, b.Binding];
                        MetalImageArray imgArr = _imageArrays[stIdx, b.Binding];
                        if (texArr != null) arrHandle = texArr.FlushAndGetHandle();
                        else if (imgArr != null) arrHandle = imgArr.FlushAndGetHandle();
                    }
                    MetalRhiNative.CmdBindResourceArray(_device, stageId, b.MslSlot, arrHandle);
                    break;
                }
            }
        }

        if (pushBufferSizes && maxSsboIndex > 0)
        {
            MetalRhiNative.CmdPushBufferSizes(_device, stageId, ssboSizes, maxSsboIndex);
        }
    }

    private struct CompactVbBind
    {
        public uint Slot;
        public ulong Buffer;
        public ulong Offset;
    }

    private unsafe RbxMetalRenderPipelineDesc BuildCurrentRenderPipelineDesc(
        uint firstVbSlot,
        out CompactVbBind[] bindsOut,
        out int bindCount)
    {
        var tempBinds = new CompactVbBind[32];
        bindCount = 0;

        int maxSample = 1;
        uint depthFmt = 0u;
        uint stencilFmt = 0u;
        if (_depthStencilTarget != null && _depthStencilTarget.NativeHandle != 0)
        {
            maxSample = Math.Max(maxSample, _depthStencilTarget.Info.Samples);
            if (_depthStencilTarget.Format is RbxMetalPixelFormat.D16Unorm or RbxMetalPixelFormat.D32Float
                or RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8)
            {
                depthFmt = (uint)_depthStencilTarget.Format;
            }
            if (_depthStencilTarget.Format is RbxMetalPixelFormat.S8Uint or RbxMetalPixelFormat.D24UnormS8
                or RbxMetalPixelFormat.D32FloatS8)
            {
                stencilFmt = (uint)_depthStencilTarget.Format;
            }
        }

        var desc = new RbxMetalRenderPipelineDesc
        {
            DepthFormat = depthFmt,
            StencilFormat = stencilFmt,
            TopologyClass = (uint)MetalProgram.ToTopologyClass(_topology),
            AlphaToCoverage = _multisample.AlphaToCoverageEnable ? (byte)1 : (byte)0,
            AlphaToOne = _multisample.AlphaToOneEnable ? (byte)1 : (byte)0,
            RasterizationEnabled = _rasterizerDiscard ? (byte)0 : (byte)1,
        };

        int lastColor = -1;
        for (int i = 0; i < MaxColorTargets; i++)
        {
            MetalTexture rt = _colorTargets[i];
            if (rt != null && rt.NativeHandle != 0)
            {
                lastColor = i;
                desc.ColorFormats[i] = (uint)rt.Format;
                maxSample = Math.Max(maxSample, rt.Info.Samples);
            }
            else
            {
                desc.ColorFormats[i] = 0u;
            }

            BlendDescriptor b = _blends[i];
            RbxMetalDescHelpers.SetBlend(ref desc, i, new RbxMetalBlendAttachment
            {
                Enable = b.Enable ? (byte)1 : (byte)0,
                WriteMask = (byte)(_colorWriteMasks[i] & 0xFu),
                RgbOp = MetalFormatTable.ConvertBlendOp(b.ColorOp),
                AlphaOp = MetalFormatTable.ConvertBlendOp(b.AlphaOp),
                SrcRgb = MetalFormatTable.ConvertBlendFactor(b.ColorSrcFactor),
                DstRgb = MetalFormatTable.ConvertBlendFactor(b.ColorDstFactor),
                SrcAlpha = MetalFormatTable.ConvertBlendFactor(b.AlphaSrcFactor),
                DstAlpha = MetalFormatTable.ConvertBlendFactor(b.AlphaDstFactor),
            });
        }
        desc.ColorCount = (uint)(lastColor + 1);
        desc.SampleCount = (uint)Math.Max(1, maxSample);

        Span<int> slotMap = stackalloc int[32];
        slotMap.Fill(-1);
        uint nextCompactSlot = firstVbSlot + 1u;
        bool usesZeroSlot = false;

        int attribCount = Math.Min(_vertexAttribs.Length, 32);
        for (int i = 0; i < attribCount; i++)
        {
            VertexAttribDescriptor va = _vertexAttribs[i];
            uint mslSlot;
            if (va.IsZero)
            {
                mslSlot = firstVbSlot;
                usesZeroSlot = true;
            }
            else
            {
                int idx = Math.Clamp(va.BufferIndex, 0, 31);
                if (slotMap[idx] < 0)
                {
                    slotMap[idx] = (int)Math.Min(30u, nextCompactSlot++);
                }
                mslSlot = (uint)slotMap[idx];
            }

            RbxMetalDescHelpers.SetAttrib(ref desc, i, new RbxMetalVertexAttrib
            {
                Location = (uint)i,
                BufferSlot = mslSlot,
                Offset = (uint)Math.Max(0, va.Offset),
                VertexFormat = (uint)MetalFormatTable.ToVertexFormat(va.Format),
            });
        }
        desc.AttribCount = (uint)attribCount;

        uint layoutCount = 0;
        if (usesZeroSlot)
        {
            RbxMetalDescHelpers.SetVbLayout(ref desc, (int)layoutCount++, new RbxMetalVertexBufferLayout
            {
                Slot = firstVbSlot,
                Stride = 16u,
                StepFunction = 2u,
                StepRate = 0u,
            });
            tempBinds[bindCount++] = new CompactVbBind { Slot = firstVbSlot, Buffer = 0ul, Offset = 0ul };
        }

        int vbLimit = Math.Min(_vertexBufferCount, 32);
        for (int i = 0; i < vbLimit && layoutCount < 32u; i++)
        {
            if (slotMap[i] < 0) continue;
            VertexBufferDescriptor vb = _vertexBuffers[i];
            RbxMetalDescHelpers.SetVbLayout(ref desc, (int)layoutCount++, new RbxMetalVertexBufferLayout
            {
                Slot = (uint)slotMap[i],
                Stride = (uint)Math.Max(0, vb.Stride),
                StepFunction = vb.Divisor > 0 ? 1u : 0u,
                StepRate = vb.Divisor > 0 ? (uint)vb.Divisor : 1u,
            });
            tempBinds[bindCount++] = new CompactVbBind
            {
                Slot = (uint)slotMap[i],
                Buffer = MetalBuffer.FromGalHandle(vb.Buffer.Handle),
                Offset = (ulong)Math.Max(0, vb.Buffer.Offset),
            };
        }
        desc.VbLayoutCount = layoutCount;
        bindsOut = tempBinds;
        return desc;
    }

    private void BindCompactedVertexBuffers(uint firstVbSlot)
    {
        Span<int> slotMap = stackalloc int[32];
        slotMap.Fill(-1);
        uint nextCompactSlot = firstVbSlot + 1u;
        bool usesZeroSlot = false;

        int attribCount = Math.Min(_vertexAttribs.Length, 32);
        for (int i = 0; i < attribCount; i++)
        {
            VertexAttribDescriptor va = _vertexAttribs[i];
            if (va.IsZero)
            {
                usesZeroSlot = true;
            }
            else
            {
                int idx = Math.Clamp(va.BufferIndex, 0, 31);
                if (slotMap[idx] < 0)
                {
                    slotMap[idx] = (int)Math.Min(30u, nextCompactSlot++);
                }
            }
        }

        if (usesZeroSlot)
        {
            MetalRhiNative.CmdBindVertexBuffer(_device, firstVbSlot, 0ul, 0ul);
        }

        int vbLimit = Math.Min(_vertexBufferCount, 32);
        for (int i = 0; i < vbLimit; i++)
        {
            if (slotMap[i] < 0) continue;
            VertexBufferDescriptor vb = _vertexBuffers[i];
            MetalRhiNative.CmdBindVertexBuffer(_device, (uint)slotMap[i], MetalBuffer.FromGalHandle(vb.Buffer.Handle), (ulong)Math.Max(0, vb.Buffer.Offset));
        }
    }

    private RbxMetalDepthStencilDesc BuildDepthStencilDesc() => new()
    {
        DepthTestEnable = _depthTest.TestEnable ? (byte)1 : (byte)0,
        DepthWriteEnable = _depthTest.WriteEnable ? (byte)1 : (byte)0,
        DepthCompare = MetalFormatTable.ConvertCompareOp(_depthTest.Func),
        StencilEnable = _stencilTest.TestEnable ? (byte)1 : (byte)0,
        FrontCompare = MetalFormatTable.ConvertCompareOp(_stencilTest.FrontFunc),
        FrontFailOp = MetalFormatTable.ConvertStencilOp(_stencilTest.FrontSFail),
        FrontDepthFailOp = MetalFormatTable.ConvertStencilOp(_stencilTest.FrontDpFail),
        FrontPassOp = MetalFormatTable.ConvertStencilOp(_stencilTest.FrontDpPass),
        BackCompare = MetalFormatTable.ConvertCompareOp(_stencilTest.BackFunc),
        BackFailOp = MetalFormatTable.ConvertStencilOp(_stencilTest.BackSFail),
        BackDepthFailOp = MetalFormatTable.ConvertStencilOp(_stencilTest.BackDpFail),
        BackPassOp = MetalFormatTable.ConvertStencilOp(_stencilTest.BackDpPass),
        FrontReadMask = (uint)_stencilTest.FrontFuncMask,
        FrontWriteMask = (uint)_stencilTest.FrontMask,
        BackReadMask = (uint)_stencilTest.BackFuncMask,
        BackWriteMask = (uint)_stencilTest.BackMask,
    };

    private static bool NeedsTopologyExpansion(PrimitiveTopology topology) => topology is
        PrimitiveTopology.Quads or PrimitiveTopology.QuadStrip or PrimitiveTopology.TriangleFan
        or PrimitiveTopology.LineLoop or PrimitiveTopology.Polygon;

    private static int GetExpandedIndexCount(PrimitiveTopology topology, int srcCount) => topology switch
    {
        PrimitiveTopology.Quads => (srcCount / 4) * 6,
        PrimitiveTopology.QuadStrip => Math.Max(0, (srcCount - 2) / 2) * 6,
        PrimitiveTopology.TriangleFan or PrimitiveTopology.Polygon => Math.Max(0, srcCount - 2) * 3,
        PrimitiveTopology.LineLoop => srcCount > 1 ? srcCount * 2 : 0,
        _ => srcCount,
    };

    private static RbxMetalPrimitive ToMetalPrimitive(PrimitiveTopology topology) => topology switch
    {
        PrimitiveTopology.Points => RbxMetalPrimitive.Point,
        PrimitiveTopology.Lines or PrimitiveTopology.LinesAdjacency => RbxMetalPrimitive.Line,
        PrimitiveTopology.LineStrip or PrimitiveTopology.LineStripAdjacency => RbxMetalPrimitive.LineStrip,
        PrimitiveTopology.TriangleStrip or PrimitiveTopology.TriangleStripAdjacency => RbxMetalPrimitive.TriangleStrip,
        _ => RbxMetalPrimitive.Triangle,
    };

    private bool EnsureScratchIndexBuffer(ulong bytes)
    {
        if (_scratchIndexHandle != 0 && _scratchIndexCapacity >= bytes) return true;
        if (_scratchIndexHandle != 0)
        {
            MetalRhiNative.BufferDestroy(_device, _scratchIndexHandle);
            _scratchIndexHandle = 0;
        }
        ulong alloc = Math.Max(4096ul, bytes);
        if (MetalRhiNative.BufferCreate(_device, alloc, (uint)RbxMetalStorage.Shared, (uint)RbxMetalBufferUsage.Index, 0, out ulong h) == (int)RbxMetalStatus.Ok)
        {
            _scratchIndexHandle = h;
            _scratchIndexCapacity = alloc;
            return true;
        }
        return false;
    }

    private unsafe bool EnsureExpandedNonIndexedBuffer(PrimitiveTopology topology, int firstVertex, int vertexCount, out ulong outBuffer)
    {
        outBuffer = 0;
        int outCount = GetExpandedIndexCount(topology, vertexCount);
        if (outCount <= 0) return false;
        ulong bytes = (ulong)outCount * 4ul;
        if (!EnsureScratchIndexBuffer(bytes)) return false;

        uint[] indices = new uint[outCount];
        FillExpandedIndices(topology, null, firstVertex, vertexCount, indices);
        fixed (uint* p = indices)
        {
            MetalRhiNative.BufferWrite(_device, _scratchIndexHandle, 0ul, (nint)p, bytes);
        }
        outBuffer = _scratchIndexHandle;
        return true;
    }

    private unsafe bool EnsureConvertedIndexBuffer(
        ulong srcBuffer,
        int baseOffset,
        IndexType srcType,
        PrimitiveTopology topology,
        int firstIndex,
        int indexCount,
        out ulong outBuffer,
        out int outCount,
        out RbxMetalPrimitive outPrim,
        out bool isUInt32)
    {
        outBuffer = 0;
        outCount = 0;
        outPrim = ToMetalPrimitive(topology);
        isUInt32 = true;

        uint srcElemSize = srcType switch
        {
            IndexType.UByte => 1u,
            IndexType.UShort => 2u,
            _ => 4u,
        };
        ulong srcByteOffset = (ulong)Math.Max(0, baseOffset) + (ulong)Math.Max(0, firstIndex) * srcElemSize;
        ulong srcBytes = (ulong)indexCount * srcElemSize;
        byte[] raw = new byte[srcBytes];
        fixed (byte* rp = raw)
        {
            if (MetalRhiNative.BufferRead(_device, srcBuffer, srcByteOffset, (nint)rp, srcBytes) != (int)RbxMetalStatus.Ok)
            {
                return false;
            }
        }

        uint[] srcIdx = new uint[indexCount];
        for (int i = 0; i < indexCount; i++)
        {
            srcIdx[i] = srcType switch
            {
                IndexType.UByte => raw[i],
                IndexType.UShort => BitConverter.ToUInt16(raw, i * 2),
                _ => BitConverter.ToUInt32(raw, i * 4),
            };
        }

        if (!NeedsTopologyExpansion(topology))
        {
            outCount = indexCount;
            ulong bytes = (ulong)outCount * 4ul;
            if (!EnsureScratchIndexBuffer(bytes)) return false;
            fixed (uint* p = srcIdx)
            {
                MetalRhiNative.BufferWrite(_device, _scratchIndexHandle, 0ul, (nint)p, bytes);
            }
            outBuffer = _scratchIndexHandle;
            return true;
        }

        outPrim = topology == PrimitiveTopology.LineLoop ? RbxMetalPrimitive.Line : RbxMetalPrimitive.Triangle;
        outCount = GetExpandedIndexCount(topology, indexCount);
        if (outCount <= 0) return false;
        ulong expBytes = (ulong)outCount * 4ul;
        if (!EnsureScratchIndexBuffer(expBytes)) return false;

        uint[] expanded = new uint[outCount];
        FillExpandedIndices(topology, srcIdx, 0, indexCount, expanded);
        fixed (uint* p = expanded)
        {
            MetalRhiNative.BufferWrite(_device, _scratchIndexHandle, 0ul, (nint)p, expBytes);
        }
        outBuffer = _scratchIndexHandle;
        return true;
    }

    private static void FillExpandedIndices(PrimitiveTopology topology, uint[] src, int baseVertex, int count, uint[] dst)
    {
        uint At(int idx) => src != null ? src[idx] : (uint)(baseVertex + idx);
        int w = 0;
        switch (topology)
        {
            case PrimitiveTopology.Quads:
                for (int i = 0; i + 3 < count; i += 4)
                {
                    dst[w++] = At(i); dst[w++] = At(i + 1); dst[w++] = At(i + 2);
                    dst[w++] = At(i); dst[w++] = At(i + 2); dst[w++] = At(i + 3);
                }
                break;
            case PrimitiveTopology.QuadStrip:
                for (int i = 0; i + 3 < count; i += 2)
                {
                    dst[w++] = At(i); dst[w++] = At(i + 1); dst[w++] = At(i + 3);
                    dst[w++] = At(i); dst[w++] = At(i + 3); dst[w++] = At(i + 2);
                }
                break;
            case PrimitiveTopology.TriangleFan:
            case PrimitiveTopology.Polygon:
                for (int i = 1; i + 1 < count; i++)
                {
                    dst[w++] = At(0); dst[w++] = At(i); dst[w++] = At(i + 1);
                }
                break;
            case PrimitiveTopology.LineLoop:
                for (int i = 0; i < count; i++)
                {
                    dst[w++] = At(i);
                    dst[w++] = At((i + 1) % count);
                }
                break;
        }
    }

    public void SetAlphaTest(bool enable, float reference, CompareOp op) { _ = enable; _ = reference; _ = op; }
    public void SetBlendState(AdvancedBlendDescriptor blend) => _ = blend;

    public void SetBlendState(int index, BlendDescriptor blend)
    {
        if ((uint)index >= MaxColorTargets) return;
        _blends[index] = blend;
        _blendColor = blend.BlendConstant;
        _stateDirty = true;
        _blendColorDirty = true;
    }

    public void SetDepthBias(PolygonModeMask enables, float factor, float units, float clamp)
    {
        _biasMask = enables;
        _biasFactor = factor;
        _biasUnits = units;
        _biasClamp = clamp;
        _rasterizerDirty = true;
    }

    public void SetDepthClamp(bool clamp) { _depthClamp = clamp; _rasterizerDirty = true; }
    public void SetDepthMode(DepthMode mode) => _ = mode;

    public void SetDepthTest(DepthTestDescriptor depthTest)
    {
        _depthTest = depthTest;
        _depthStencilDirty = true;
    }

    public void SetFaceCulling(bool enable, Face face)
    {
        _cullEnable = enable;
        _cullFace = face;
        _rasterizerDirty = true;
    }

    public void SetFrontFace(FrontFace frontFace)
    {
        _frontFace = frontFace;
        _rasterizerDirty = true;
    }

    public void SetIndexBuffer(BufferRange buffer, IndexType type)
    {
        _indexBuffer = buffer;
        _indexType = type;
    }

    public void SetImage(ShaderStage stage, int binding, ITexture texture)
    {
        if ((uint)binding < MaxStageResources && (uint)stage < (uint)ShaderStage.Count)
        {
            _images[(int)stage, binding] = texture as MetalTexture;
        }
    }

    public void SetImageArray(ShaderStage stage, int binding, IImageArray array)
    {
        if ((uint)binding < MaxStageResources && (uint)stage < (uint)ShaderStage.Count)
        {
            _imageArrays[(int)stage, binding] = array as MetalImageArray;
        }
    }

    public void SetImageArraySeparate(ShaderStage stage, int setIndex, IImageArray array)
    {
        int slot = setIndex >= 4 ? setIndex - 4 : setIndex;
        if ((uint)slot < 8u && (uint)stage < (uint)ShaderStage.Count)
        {
            _separateImageArrays[(int)stage, slot] = array as MetalImageArray;
        }
    }

    public void SetLineParameters(float width, bool smooth) { _ = width; _ = smooth; }
    public void SetLogicOpState(bool enable, LogicalOp op) { _ = enable; _ = op; }

    public void SetMultisampleState(MultisampleDescriptor multisample)
    {
        _multisample = multisample;
        _stateDirty = true;
    }

    public void SetPatchParameters(int vertices, ReadOnlySpan<float> defaultOuterLevel, ReadOnlySpan<float> defaultInnerLevel)
    {
        _ = vertices;
        _ = defaultOuterLevel;
        _ = defaultInnerLevel;
    }

    public void SetPointParameters(float size, bool isProgramPointSize, bool enablePointSprite, Origin origin)
    {
        _ = size; _ = isProgramPointSize; _ = enablePointSprite; _ = origin;
    }

    public void SetPolygonMode(PolygonMode frontMode, PolygonMode backMode)
    {
        _ = backMode;
        _polygonMode = frontMode;
        _rasterizerDirty = true;
    }

    public void SetPrimitiveRestart(bool enable, int index)
    {
        _primitiveRestart = enable;
        _primitiveRestartIndex = index;
    }

    public void SetPrimitiveTopology(PrimitiveTopology topology)
    {
        if (_topology != topology)
        {
            _topology = topology;
            _stateDirty = true;
        }
    }

    public void SetProgram(IProgram program)
    {
        _program = program as MetalProgram;
        _stateDirty = true;
    }

    public void SetRasterizerDiscard(bool discard)
    {
        if (_rasterizerDiscard != discard)
        {
            _rasterizerDiscard = discard;
            _stateDirty = true;
        }
    }

    public void SetRenderTargetColorMasks(ReadOnlySpan<uint> componentMask)
    {
        int n = Math.Min(componentMask.Length, MaxColorTargets);
        for (int i = 0; i < n; i++)
        {
            if (_colorWriteMasks[i] != componentMask[i])
            {
                _colorWriteMasks[i] = componentMask[i];
                _stateDirty = true;
            }
        }
    }

    public void SetRenderTargets(Span<ITexture> colors, ITexture depthStencil)
    {
        bool changed = !ReferenceEquals(_depthStencilTarget, depthStencil);
        for (int i = 0; i < MaxColorTargets; i++)
        {
            MetalTexture next = i < colors.Length ? colors[i] as MetalTexture : null;
            if (!ReferenceEquals(_colorTargets[i], next))
            {
                changed = true;
                _colorTargets[i] = next;
            }
        }
        _depthStencilTarget = depthStencil as MetalTexture;

        if (changed)
        {
            EndActiveRenderPass();
            _stateDirty = true;
        }
    }

    public void SetScissors(ReadOnlySpan<Rectangle<int>> regions)
    {
        int n = Math.Min(regions.Length, _scissors.Length);
        if (n <= 0) return;
        for (int i = 0; i < n; i++)
        {
            _scissors[i] = new RbxMetalScissor
            {
                X = (uint)Math.Max(0, regions[i].X),
                Y = (uint)Math.Max(0, regions[i].Y),
                Width = (uint)Math.Max(1, regions[i].Width),
                Height = (uint)Math.Max(1, regions[i].Height),
            };
        }
        _scissorCount = n;
        _scissorsDirty = true;
    }

    public void SetStencilTest(StencilTestDescriptor stencilTest)
    {
        _stencilTest = stencilTest;
        _depthStencilDirty = true;
    }

    public void SetStorageBuffers(ReadOnlySpan<BufferAssignment> buffers)
    {
        for (int i = 0; i < buffers.Length; i++)
        {
            if ((uint)buffers[i].Binding < MaxStorageSlots)
            {
                _storageBuffers[buffers[i].Binding] = buffers[i].Range;
            }
        }
    }

    public void SetTextureAndSampler(ShaderStage stage, int binding, ITexture texture, ISampler sampler)
    {
        if ((uint)binding < MaxStageResources && (uint)stage < (uint)ShaderStage.Count)
        {
            _textures[(int)stage, binding] = (texture as MetalTexture, sampler as MetalSampler);
        }
    }

    public void SetTextureArray(ShaderStage stage, int binding, ITextureArray array)
    {
        if ((uint)binding < MaxStageResources && (uint)stage < (uint)ShaderStage.Count)
        {
            _textureArrays[(int)stage, binding] = array as MetalTextureArray;
        }
    }

    public void SetTextureArraySeparate(ShaderStage stage, int setIndex, ITextureArray array)
    {
        int slot = setIndex >= 4 ? setIndex - 4 : setIndex;
        if ((uint)slot < 8u && (uint)stage < (uint)ShaderStage.Count)
        {
            _separateTextureArrays[(int)stage, slot] = array as MetalTextureArray;
        }
    }

    public void SetUniformBuffers(ReadOnlySpan<BufferAssignment> buffers)
    {
        for (int i = 0; i < buffers.Length; i++)
        {
            if ((uint)buffers[i].Binding < MaxUniformSlots)
            {
                _uniformBuffers[buffers[i].Binding] = buffers[i].Range;
            }
        }
    }

    public void SetUserClipDistance(int index, bool enableClip) { _ = index; _ = enableClip; }

    public void SetVertexAttribs(ReadOnlySpan<VertexAttribDescriptor> vertexAttribs)
    {
        _vertexAttribs = vertexAttribs.ToArray();
        _stateDirty = true;
    }

    public void SetVertexBuffers(ReadOnlySpan<VertexBufferDescriptor> vertexBuffers)
    {
        int n = Math.Min(vertexBuffers.Length, _vertexBuffers.Length);
        for (int i = 0; i < n; i++)
        {
            _vertexBuffers[i] = vertexBuffers[i];
        }
        _vertexBufferCount = n;
        _stateDirty = true;
    }

    public void SetViewports(ReadOnlySpan<Viewport> viewports)
    {
        int n = Math.Min(viewports.Length, _viewports.Length);
        if (n <= 0) return;
        for (int i = 0; i < n; i++)
        {
            var r = viewports[i].Region;
            _viewports[i] = new RbxMetalViewport
            {
                X = r.X,
                Y = r.Y,
                Width = Math.Max(1f, Math.Abs(r.Width)),
                Height = Math.Max(1f, Math.Abs(r.Height)),
                ZNear = viewports[i].DepthNear,
                ZFar = viewports[i].DepthFar,
            };
        }
        _viewportCount = n;
        _viewportsDirty = true;
    }

    public bool TryHostConditionalRendering(ICounterEvent value, ulong compare, bool isEqual)
    {
        _ = value; _ = compare; _ = isEqual;
        return false;
    }

    public bool TryHostConditionalRendering(ICounterEvent value, ICounterEvent compare, bool isEqual)
    {
        _ = value; _ = compare; _ = isEqual;
        return false;
    }

    public void EndHostConditionalRendering() { }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        EndActiveRenderPass();
        ulong scratch = Interlocked.Exchange(ref _scratchIndexHandle, 0);
        if (scratch != 0)
        {
            MetalRhiNative.BufferDestroy(_device, scratch);
        }
    }
}
