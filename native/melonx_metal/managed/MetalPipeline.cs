// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Threading;
using Ryujinx.Common.Logging;
using Ryujinx.Graphics.GAL;
using Ryujinx.Graphics.Shader;

namespace Ryujinx.Library.Metal;

internal sealed class MetalPipeline : IPipeline, IDisposable
{
    private const int MaxColorTargets = 8;
    private const int MaxUniformSlots = 128;
    private const int MaxStorageSlots = 128;
    private const int MaxTextureSlots = 1024;
    private const int MaxImageSlots = 512;

    private static int _psoMismatchWarnCount;

    private readonly MetalRenderer _renderer;
    private readonly ulong _device;

    private MetalProgram _program;
    private readonly MetalTexture[] _colorTargets = new MetalTexture[MaxColorTargets];
    private MetalTexture _depthStencilTarget;
    private bool _renderPassActive;
    private bool _hasPendingReadbackCopy;
    private bool _hasPendingComputeWrite;
    private bool _hasPendingComputeWriteSync;
    private bool _hasPendingUnsignaledSync;
    private int _urgentFlushOnPassEnd;
    private bool _hasPendingBufferCopy;
    private int _frameDrawCount;
    private int _frameComputeCount;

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

    private readonly VertexAttribDescriptor[] _vertexAttribs = new VertexAttribDescriptor[32];
    private int _vertexAttribCount;
    private readonly VertexBufferDescriptor[] _vertexBuffers = new VertexBufferDescriptor[32];
    private int _vertexBufferCount;
    private readonly CompactVbBind[] _compactVbBinds = new CompactVbBind[32];
    private BufferRange _indexBuffer;
    private IndexType _indexType = IndexType.UShort;

    private readonly BufferRange[] _uniformBuffers = new BufferRange[MaxUniformSlots];
    private readonly BufferRange[] _storageBuffers = new BufferRange[MaxStorageSlots];
    private readonly (ITexture Texture, MetalSampler Sampler)[] _textures = new (ITexture, MetalSampler)[MaxTextureSlots];
    private readonly (ITexture Texture, MetalSampler Sampler)[] _computeTextures = new (ITexture, MetalSampler)[MaxTextureSlots];
    private readonly MetalTextureBuffer[] _bufferTextures = new MetalTextureBuffer[MaxTextureSlots];
    private readonly MetalTextureBuffer[] _computeBufferTextures = new MetalTextureBuffer[MaxTextureSlots];
    private readonly ITexture[] _images = new ITexture[MaxImageSlots];
    private readonly ITexture[] _computeImages = new ITexture[MaxImageSlots];
    private readonly MetalTextureBuffer[] _bufferImages = new MetalTextureBuffer[MaxImageSlots];
    private readonly MetalTextureBuffer[] _computeBufferImages = new MetalTextureBuffer[MaxImageSlots];
    private readonly MetalTextureArray[] _textureArrays = new MetalTextureArray[MaxTextureSlots];
    private readonly MetalTextureArray[] _computeTextureArrays = new MetalTextureArray[MaxTextureSlots];
    private readonly MetalTextureArray[] _bufferTextureArrays = new MetalTextureArray[MaxTextureSlots];
    private readonly MetalTextureArray[] _computeBufferTextureArrays = new MetalTextureArray[MaxTextureSlots];
    private readonly MetalImageArray[] _imageArrays = new MetalImageArray[MaxImageSlots];
    private readonly MetalImageArray[] _computeImageArrays = new MetalImageArray[MaxImageSlots];
    private readonly MetalImageArray[] _bufferImageArrays = new MetalImageArray[MaxImageSlots];
    private readonly MetalImageArray[] _computeBufferImageArrays = new MetalImageArray[MaxImageSlots];
    private readonly MetalTextureArray[] _separateTextureArrays = new MetalTextureArray[8];
    private readonly MetalTextureArray[] _computeSeparateTextureArrays = new MetalTextureArray[8];
    private readonly MetalImageArray[] _separateImageArrays = new MetalImageArray[8];
    private readonly MetalImageArray[] _computeSeparateImageArrays = new MetalImageArray[8];

    private uint _pendingColorClearMask;
    private readonly ColorF[] _pendingColorClearValues = new ColorF[MaxColorTargets];
    private bool _pendingDepthClear;
    private float _pendingDepthClearVal = 1.0f;
    private bool _pendingStencilClear;
    private uint _pendingStencilClearVal;
    private uint _pendingClearLayer;

    private bool _stateDirty = true;
    private bool _vertexBuffersDirty = true;
    private uint _boundVbFirstSlot = uint.MaxValue;
    private bool _depthStencilDirty = true;
    private bool _rasterizerDirty = true;
    private bool _viewportsDirty = true;
    private bool _viewportFlippedY;
    private bool _scissorsDirty = true;
    private bool _primaryScissorEmpty;
    private bool _blendColorDirty = true;
    private ColorF _blendColor;

    private const int ScratchRingCount = 4;
    private readonly ulong[] _scratchRingHandles = new ulong[ScratchRingCount];
    private readonly ulong[] _scratchRingCaps = new ulong[ScratchRingCount];
    private int _scratchRingIdx;
    private ulong _scratchRingOffset;
    private ulong _staticQuadIdxHandle;
    private int _staticQuadIdxVerts;
    private ulong _staticQuadStripIdxHandle;
    private int _staticQuadStripIdxVerts;
    private ulong _staticTriFanIdxHandle;
    private int _staticTriFanIdxVerts;
    private byte[] _scratchRawBytes;
    private uint[] _scratchSrcIdx;
    private uint[] _scratchExpIdx;
    private readonly object _activeCmdLock = new();
    private readonly HashSet<ulong> _activeCmdBuffers = new();
    private readonly HashSet<ulong> _activeCmdTextures = new();
    private int _activeCmdBufferCount;
    private int _activeCmdTextureCount;
    private bool _activeCmdBindlessFlag;
    private int _renderThreadId;
    private long _cmdEpoch = 1;
    private long _rtActiveEpoch = 1;
    private readonly HashSet<ulong> _rtActiveBuffers = new();
    private readonly HashSet<ulong> _rtActiveTextures = new();
    private readonly ulong[] _rtBufCache = new ulong[64];
    private readonly ulong[] _rtTexCache = new ulong[64];
    private bool _rtActiveBindless;
    private bool _rtFmtKeyDirty = true;
    private long _rtFmtCheckedTexEpoch = -1;
    private uint _cachedSampleCount = 1u;
    private uint _cachedColorCount;
    private RbxMetalPixelFormat _cachedDepthFmt;
    private RbxMetalPixelFormat _cachedStencilFmt;
    private ulong _cachedFmtHash;
    private bool _blendKeyDirty = true;
    private ulong _cachedBlendHash;
    private bool _vtxKeyDirty = true;
    private uint _cachedFirstVbSlot = uint.MaxValue;
    private bool _cachedUsesZeroSlot;
    private int _cachedMaxVbSlot = -1;
    private ulong _cachedVtxHash;
    private readonly int[] _cachedSlotMap = new int[32];
    private readonly uint[] _cachedAttribSlots = new uint[32];
    private long _externalUploadEpoch;
    private long _lastCheckedUploadEpoch;
    private long _lastCommitTicks;
    private long _stageResourcesVersion = 1;
    private long _uboVersion = 1;
    private long _ssboVersion = 1;
    private long _gfxTexVersion = 1;
    private long _cmpTexVersion = 1;
    private long _gfxImgVersion = 1;
    private long _cmpImgVersion = 1;
    private readonly long[] _uboSlotVersion = new long[MaxUniformSlots];
    private readonly long[] _ssboSlotVersion = new long[MaxStorageSlots];
    private readonly long[] _gfxTexSlotVersion = new long[MaxTextureSlots];
    private readonly long[] _cmpTexSlotVersion = new long[MaxTextureSlots];
    private readonly long[] _gfxImgSlotVersion = new long[MaxImageSlots];
    private readonly long[] _cmpImgSlotVersion = new long[MaxImageSlots];
    private readonly long[] _gfxExtraSetVersion = new long[8];
    private readonly long[] _cmpExtraSetVersion = new long[8];
    private readonly long[] _boundStageSetVersion = new long[36];
    private RbxMetalStageArgItem[] _stageBatchItems = new RbxMetalStageArgItem[256];
    private RbxMetalStageArgItem[] _vsStageBatchItems = new RbxMetalStageArgItem[256];
    private RbxMetalStageArgItem[] _fsStageBatchItems = new RbxMetalStageArgItem[256];
    private readonly uint[] _vsSsboSizesScratch = new uint[128];
    private readonly uint[] _fsSsboSizesScratch = new uint[128];
    private readonly uint[] _csSsboSizesScratch = new uint[128];
    private RbxMetalVbBind[] _vbBatchScratch = new RbxMetalVbBind[32];
    private long _renderPassEpoch = 1;
    private long _computePassEpoch = 1;
    private readonly ulong[] _boundStageShader = new ulong[3];
    private readonly long[] _boundStagePassEpoch = new long[3];
    private readonly long[] _boundStageResVersion = new long[3];
    private readonly long[] _boundStageTexEpoch = new long[3];
    private readonly long[] _boundStageTboEpoch = new long[3];
    private readonly long[] _boundStageSampEpoch = new long[3];
    private readonly long[] _boundStageArrMutEpoch = new long[3];
    private readonly ulong[] _boundStageSet2ArrDigest = new ulong[3];
    private readonly ulong[] _boundStageSet3ArrDigest = new ulong[3];
    private readonly ulong[] _boundStageExtraSetDigest = new ulong[3 * 8];
    private readonly ulong[] _boundStageSet2Digest = new ulong[3];
    private readonly ulong[] _boundStageSet3Digest = new ulong[3];
    private int _gfxSet2ArrCount;
    private int _gfxSet3ArrCount;
    private int _cmpSet2ArrCount;
    private int _cmpSet3ArrCount;
    private bool _activeCmdHasBindless;
    private double _frameCriticalHoldBudgetMs = 80.0;
    private double _frameAsyncGraceBudgetMs = 2.0;
    private int _disposed;
    private long _skipDrawCull;
    private long _skipDrawNoProg;
    private long _skipDrawProgWait;
    private long _skipDrawNoVs;
    private long _skipDrawRpOpen;
    private long _skipDrawNoPso;
    private long _skipDrawSetPso;
    private enum AsyncHeldReason : byte
    {
        None = 0,
        PresUncleared = 1,
        OffscreenUncleared = 2,
        SpecialTarget = 3,
        FullscreenOrState = 4,
        BoundedFirstFrame = 5,
    }

    private long _skipDrawRpRetry;
    private long _asyncHeldDraws;
    private long _asyncHeldPres;
    private long _asyncHeldUnclear;
    private long _asyncHeldSpecial;
    private long _asyncHeldState;
    private long _asyncHeldBounded;
    private uint _lastUnclearW;
    private uint _lastUnclearH;
    private uint _lastUnclearFmt;
    private uint _lastUnclearMeta; // bits 0..3: colorCount, bit 4: hasDepth, bits 5..8: c0 mask, bit 9: c0 blend, bit 10: dTest, bit 11: dWrite, bits 12..15: clamped drawCount (0..15)
    private uint _lastUnclearDiag; // bits 0..3: c0 clear delta, bits 4..7: depth clear delta, bits 8..11: c0 clear reject code, bits 12..15: depth clear reject code
    private long _drawSubmitSequence;
    private bool _currentPassHadDraw;
    private bool _currentPassHadSkippedDraw;

    internal long DrawSubmitSequence => Volatile.Read(ref _drawSubmitSequence);

    private void NoteDrawSubmitted() => Volatile.Write(ref _drawSubmitSequence, _drawSubmitSequence + 1);

    private void RecordAsyncHeld(AsyncHeldReason reason, uint drawCount = 0u)
    {
        _asyncHeldDraws++;
        switch (reason)
        {
            case AsyncHeldReason.PresUncleared: _asyncHeldPres++; break;
            case AsyncHeldReason.OffscreenUncleared:
                _asyncHeldUnclear++;
                CaptureLastUnclearSnapshot(drawCount);
                break;
            case AsyncHeldReason.SpecialTarget: _asyncHeldSpecial++; break;
            case AsyncHeldReason.FullscreenOrState: _asyncHeldState++; break;
            case AsyncHeldReason.BoundedFirstFrame: _asyncHeldBounded++; break;
        }
    }

    private void CaptureLastUnclearSnapshot(uint drawCount)
    {
        uint cCount = 0u;
        MetalTexture firstRt = null;
        int firstIdx = -1;
        for (int i = 0; i < MaxColorTargets; i++)
        {
            MetalTexture rt = _colorTargets[i];
            if (rt != null && rt.NativeHandle != 0)
            {
                if (firstRt == null) { firstRt = rt; firstIdx = i; }
                cCount++;
            }
        }
        bool hasDepth = _depthStencilTarget != null && _depthStencilTarget.NativeHandle != 0;
        MetalTexture rep = firstRt ?? (hasDepth ? _depthStencilTarget : null);
        uint mask = firstIdx >= 0 ? (_colorWriteMasks[firstIdx] & 0xFu) : 0u;
        uint blendBit = (firstIdx >= 0 && _blends[firstIdx].Enable) ? 1u : 0u;
        uint dTestBit = _depthTest.TestEnable ? 1u : 0u;
        uint dWriteBit = _depthTest.WriteEnable ? 1u : 0u;
        uint clampedCount = Math.Min(15u, drawCount);
        ulong frame = _renderer.AsyncFrame;
        uint cDelta = firstRt != null ? firstRt.AsyncState.GetClearFrameDelta(frame) : 15u;
        uint dDelta = hasDepth ? _depthStencilTarget.AsyncState.GetClearFrameDelta(frame) : 15u;
        uint cRej = firstRt != null ? firstRt.AsyncState.GetRecentClearRejectCode(frame) : 0u;
        uint dRej = hasDepth ? _depthStencilTarget.AsyncState.GetRecentClearRejectCode(frame) : 0u;
        Volatile.Write(ref _lastUnclearW, rep?.NativeWidth ?? 0u);
        Volatile.Write(ref _lastUnclearH, rep?.NativeHeight ?? 0u);
        Volatile.Write(ref _lastUnclearFmt, rep != null ? (uint)rep.Format : 0u);
        Volatile.Write(
            ref _lastUnclearMeta,
            (Math.Min(15u, cCount) & 0xFu) |
            ((hasDepth ? 1u : 0u) << 4) |
            (mask << 5) |
            (blendBit << 9) |
            (dTestBit << 10) |
            (dWriteBit << 11) |
            (clampedCount << 12));
        Volatile.Write(
            ref _lastUnclearDiag,
            (cDelta & 0xFu) |
            ((dDelta & 0xFu) << 4) |
            ((cRej & 0xFu) << 8) |
            ((dRej & 0xFu) << 12));
    }

    internal string FormatDrawSkipSummary()
    {
        long c = Volatile.Read(ref _skipDrawCull);
        long p = Volatile.Read(ref _skipDrawNoProg);
        long w = Volatile.Read(ref _skipDrawProgWait);
        long v = Volatile.Read(ref _skipDrawNoVs);
        long r = Volatile.Read(ref _skipDrawRpOpen);
        long o = Volatile.Read(ref _skipDrawNoPso);
        long s = Volatile.Read(ref _skipDrawSetPso);
        long b = Volatile.Read(ref _skipDrawRpRetry);
        long h = Volatile.Read(ref _asyncHeldDraws);
        long hp = Volatile.Read(ref _asyncHeldPres);
        long hu = Volatile.Read(ref _asyncHeldUnclear);
        long hs = Volatile.Read(ref _asyncHeldSpecial);
        long hf = Volatile.Read(ref _asyncHeldState);
        long hb = Volatile.Read(ref _asyncHeldBounded);
        if (hu > 0)
        {
            uint uw = Volatile.Read(ref _lastUnclearW);
            uint uh = Volatile.Read(ref _lastUnclearH);
            uint uf = Volatile.Read(ref _lastUnclearFmt);
            uint um = Volatile.Read(ref _lastUnclearMeta);
            uint ud = Volatile.Read(ref _lastUnclearDiag);
            return FormattableString.Invariant(
                $"skip={c}/{p}/{w}/{v}/{r}/{o}/{s}/{b} held={h} hby={hp}/{hu}/{hs}/{hf}/{hb} lastU={uw}x{uh}:f{uf}:c{um & 0xFu}d{(um >> 4) & 1u}m{(um >> 5) & 0xFu}b{(um >> 9) & 1u}dt{(um >> 10) & 1u}dw{(um >> 11) & 1u}v{(um >> 12) & 0xFu}:cd{ud & 0xFu}/{(ud >> 4) & 0xFu}r{(ud >> 8) & 0xFu}/{(ud >> 12) & 0xFu}");
        }
        return FormattableString.Invariant($"skip={c}/{p}/{w}/{v}/{r}/{o}/{s}/{b} held={h} hby={hp}/{hu}/{hs}/{hf}/{hb}");
    }

    private void CompleteCurrentPassAsyncState()
    {
        if (_currentPassHadDraw)
        {
            ulong asyncFrame = _renderer.AsyncFrame;
            for (int i = 0; i < MaxColorTargets; i++)
            {
                MetalTexture rt = _colorTargets[i];
                if (rt != null && rt.NativeHandle != 0)
                {
                    rt.AsyncState.NoteClearConsumed(asyncFrame);
                    if (!_currentPassHadSkippedDraw)
                    {
                        rt.AsyncState.MarkRenderPassComplete();
                    }
                }
            }
            if (_depthStencilTarget != null && _depthStencilTarget.NativeHandle != 0)
            {
                _depthStencilTarget.AsyncState.NoteClearConsumed(asyncFrame);
                if (!_currentPassHadSkippedDraw)
                {
                    _depthStencilTarget.AsyncState.MarkRenderPassComplete();
                }
            }
        }
        _currentPassHadDraw = false;
        _currentPassHadSkippedDraw = false;
    }

    private static bool IsNon2DAttachment(MetalTexture rt)
    {
        return rt.Info.Width > 0 &&
               rt.Info.Target != Target.Texture2D &&
               rt.Info.Target != Target.Texture2DMultisample;
    }

    private static bool IsSmall2DAttachment(MetalTexture rt)
    {
        return rt.NativeWidth <= 256u || rt.NativeHeight <= 256u;
    }

    private static bool IsAsyncOverwriteEligible2D(MetalTexture rt)
    {
        // Exclude non-2D (1D LUT, 3D volume, cube, array), square targets (shadow/RVT/atlas),
        // and tiny strips/LUTs (<128x72), while permitting 16:9 bloom/blur/DOF mips (e.g. 320x180, 160x90).
        return !IsNon2DAttachment(rt) &&
               rt.NativeWidth != rt.NativeHeight &&
               rt.NativeWidth >= 128u &&
               rt.NativeHeight >= 72u;
    }

    private bool IsFullTargetRect(MetalTexture rt)
    {
        return _scissors[0].X == 0u &&
               _scissors[0].Y == 0u &&
               _scissors[0].Width >= rt.NativeWidth &&
               _scissors[0].Height >= rt.NativeHeight &&
               _viewportCount > 0 &&
               _viewports[0].X <= 0.5f &&
               _viewports[0].Y <= 0.5f &&
               _viewports[0].Width >= rt.NativeWidth - 0.5f &&
               _viewports[0].Height >= rt.NativeHeight - 0.5f;
    }

    private bool IsFullOrDrsTargetRect(MetalTexture rt)
    {
        if (IsFullTargetRect(rt))
        {
            return true;
        }
        return !IsNon2DAttachment(rt) &&
               !IsSmall2DAttachment(rt) &&
               rt.NativeWidth != rt.NativeHeight &&
               _scissors[0].X == 0u &&
               _scissors[0].Y == 0u &&
               _scissors[0].Width * 2u >= rt.NativeWidth &&
               _scissors[0].Height * 2u >= rt.NativeHeight &&
               _viewportCount > 0 &&
               _viewports[0].X <= 0.5f &&
               _viewports[0].Y <= 0.5f &&
               _viewports[0].Width * 2f >= rt.NativeWidth - 0.5f &&
               _viewports[0].Height * 2f >= rt.NativeHeight - 0.5f;
    }

    private bool IsFullscreenCriticalDraw(uint count, uint instanceCount)
    {
        if (count == 0u || count > 6u || instanceCount != 1u)
        {
            return false;
        }
        if (_depthTest.TestEnable || _depthTest.WriteEnable)
        {
            return false;
        }
        // Only hold true fullscreen passes (fullscreen triangle or vertex-ID quad) on already-cleared
        // targets; uncleared targets are already protected by !anyClearedWhole, and 4/6-vertex opaque
        // UI cards / billboards on cleared targets do not overwrite the full screen.
        if (count != 3u && _vertexAttribCount > 0)
        {
            return false;
        }
        int activeColors = 0;
        int singleIdx = -1;
        MetalTexture singleRt = null;
        for (int i = 0; i < MaxColorTargets; i++)
        {
            MetalTexture rt = _colorTargets[i];
            if (rt != null && rt.NativeHandle != 0)
            {
                activeColors++;
                singleIdx = i;
                singleRt = rt;
            }
        }
        if (activeColors != 1 || _blends[singleIdx].Enable)
        {
            return false;
        }
        uint validMask = MetalFormatTable.GetValidColorChannelMask(singleRt.Format);
        return (_colorWriteMasks[singleIdx] & validMask) == validMask &&
               IsFullTargetRect(singleRt);
    }

    private void NoteFullscreenOpaqueOverwriteIfApplicable(uint count, uint instanceCount)
    {
        if (count == 0u || count > 6u || instanceCount != 1u ||
            _stencilTest.TestEnable || _multisample.AlphaToCoverageEnable)
        {
            return;
        }
        bool depthAlwaysPass = !_depthTest.TestEnable ||
                               _depthTest.Func is CompareOp.Always or CompareOp.AlwaysGl;
        if (!depthAlwaysPass)
        {
            return;
        }
        if (count != 3u && _vertexAttribCount != 0 && _currentPassHadDraw)
        {
            return;
        }
        if (_program == null || _program.FragmentMayDiscard)
        {
            return;
        }

        ulong frame = _renderer.AsyncFrame;
        int activeColors = 0;
        bool allColorsOverwrite = true;
        bool anyColorNeedsMark = false;
        for (int i = 0; i < MaxColorTargets; i++)
        {
            MetalTexture rt = _colorTargets[i];
            if (rt == null || rt.NativeHandle == 0) continue;
            activeColors++;
            uint validMask = MetalFormatTable.GetValidColorChannelMask(rt.Format);
            if (_blends[i].Enable ||
                (_colorWriteMasks[i] & validMask) != validMask ||
                !IsAsyncOverwriteEligible2D(rt) ||
                !IsFullOrDrsTargetRect(rt))
            {
                allColorsOverwrite = false;
                break;
            }
            if (!rt.AsyncState.AsyncClearedWholeIn(frame))
            {
                anyColorNeedsMark = true;
            }
        }

        if (activeColors > 0 && allColorsOverwrite && anyColorNeedsMark)
        {
            for (int i = 0; i < MaxColorTargets; i++)
            {
                MetalTexture rt = _colorTargets[i];
                if (rt != null && rt.NativeHandle != 0)
                {
                    rt.AsyncState.NoteAsyncFullClear(frame);
                }
            }
        }

        if (_depthTest.WriteEnable &&
            _depthStencilTarget != null &&
            _depthStencilTarget.NativeHandle != 0 &&
            !_depthStencilTarget.AsyncState.AsyncClearedWholeIn(frame) &&
            IsAsyncOverwriteEligible2D(_depthStencilTarget) &&
            IsFullOrDrsTargetRect(_depthStencilTarget))
        {
            _depthStencilTarget.AsyncState.NoteAsyncFullClear(frame);
        }
    }

    private bool ClassifyOffscreenFramebuffer(out bool isBoundedFirstFrameSceneRt, out AsyncHeldReason heldReason)
    {
        isBoundedFirstFrameSceneRt = false;
        heldReason = AsyncHeldReason.None;
        ulong frame = _renderer.AsyncFrame;
        bool anyAttachment = false;
        bool hasPresentationTarget = false;
        bool incomplete = false;
        bool allHadPrevPass = true;
        bool anyClearedWhole = false;
        bool anyClearedWholePipelined = false;
        bool allColorsClearedWhole = true;
        bool hasNon2D = false;
        bool hasSmall2D = false;
        bool hasSquareAttachment = false;
        int colorCount = 0;

        for (int i = 0; i < MaxColorTargets; i++)
        {
            MetalTexture rt = _colorTargets[i];
            if (rt == null || rt.NativeHandle == 0) continue;
            anyAttachment = true;
            colorCount++;
            MetalTextureAsyncState st = rt.AsyncState;
            if (st.IsPresentationTarget)
            {
                hasPresentationTarget = true;
            }
            if (!st.HasCompleteRenderPass)
            {
                incomplete = true;
            }
            if (!st.AsyncPassInPreviousFrame(frame))
            {
                allHadPrevPass = false;
            }
            bool rtNon2D = IsNon2DAttachment(rt);
            bool rtSmall2D = !rtNon2D && IsSmall2DAttachment(rt);
            bool rtSquare = rt.NativeWidth == rt.NativeHeight;
            if (st.AsyncClearedWholeIn(frame))
            {
                anyClearedWhole = true;
            }
            else
            {
                allColorsClearedWhole = false;
                if (!rtNon2D && !rtSmall2D && !rtSquare && st.AsyncClearedEveryFramePipelined(frame))
                {
                    anyClearedWholePipelined = true;
                }
            }
            if (rtNon2D)
            {
                hasNon2D = true;
            }
            else if (rtSmall2D)
            {
                hasSmall2D = true;
            }
            if (rtSquare)
            {
                hasSquareAttachment = true;
            }
        }

        bool hasDepthTarget = _depthStencilTarget != null && _depthStencilTarget.NativeHandle != 0;
        if (hasDepthTarget)
        {
            anyAttachment = true;
            MetalTextureAsyncState dst = _depthStencilTarget.AsyncState;
            if (!dst.HasCompleteRenderPass)
            {
                incomplete = true;
            }
            if (!dst.AsyncPassInPreviousFrame(frame))
            {
                allHadPrevPass = false;
            }
            bool dNon2D = IsNon2DAttachment(_depthStencilTarget);
            bool dSmall2D = !dNon2D && IsSmall2DAttachment(_depthStencilTarget);
            bool dSquare = _depthStencilTarget.NativeWidth == _depthStencilTarget.NativeHeight;
            if (dst.AsyncClearedWholeIn(frame))
            {
                anyClearedWhole = true;
            }
            else if (!dNon2D && !dSmall2D && !dSquare && dst.AsyncClearedEveryFramePipelined(frame))
            {
                anyClearedWholePipelined = true;
            }
            if (dNon2D)
            {
                hasNon2D = true;
            }
            else if (dSmall2D)
            {
                hasSmall2D = true;
            }
            if (dSquare)
            {
                hasSquareAttachment = true;
            }
        }

        // Presentation (swapchain) target: if NOT cleared/copied/overwritten whole this frame,
        // hold strictly so stale triple-buffered frames never ghost behind UI/effects.
        if (hasPresentationTarget)
        {
            if (!anyClearedWhole)
            {
                heldReason = AsyncHeldReason.PresUncleared;
                return true;
            }
            return false;
        }

        // Attachmentless (UAV/SSBO-only) and non-2D targets (1D LUT, 3D volume, cubemap, array)
        // must always compile synchronously so persistent cached LUTs/volumes never drop.
        if (!anyAttachment || hasNon2D)
        {
            heldReason = AsyncHeldReason.SpecialTarget;
            return true;
        }

        // Match Vulkan adapt_async_regenerated_targets: any offscreen target NOT cleared/overwritten
        // whole in this frame (or cleared every consecutive pipelined frame right before Present on
        // a large non-square 2D scene target) MUST compile synchronously.
        if (!anyClearedWhole && !anyClearedWholePipelined)
        {
            heldReason = AsyncHeldReason.OffscreenUncleared;
            return true;
        }

        // Square targets (reflection/shadow/RVT atlases, including square depth shadow maps),
        // incomplete small 2D targets (<=256px LUTs, bloom/exposure mips, minimaps), and depthless MRTs
        // stay strictly synchronous; whole-cleared complete non-square small 2D VFX targets (e.g.
        // sporadic explosion/Final Smash half-res buffers) degrade to bounded hold -> async.
        bool isDepthlessColorMrt = colorCount >= 2 && !hasDepthTarget;
        if ((hasSquareAttachment && (incomplete || !allHadPrevPass)) ||
            (hasSmall2D && incomplete) ||
            (isDepthlessColorMrt && (incomplete || !allHadPrevPass || !allColorsClearedWhole)))
        {
            heldReason = AsyncHeldReason.SpecialTarget;
            return true;
        }

        // Regenerated every-frame 2D targets (scene GBuffers, HDR SceneColor, character/stage
        // passes, dynamic shadows) that already completed a pass, ran on the previous frame,
        // and cleared/copied whole in this frame compile misses asynchronously with zero ghosting.
        if (!incomplete && allHadPrevPass)
        {
            return false;
        }

        // Whole-cleared non-square 2D scene/VFX RTs on their first or sporadic frame: hold within
        // the bounded per-frame budget so multi-hundred-shader VFX/level bursts never freeze.
        isBoundedFirstFrameSceneRt = true;
        heldReason = AsyncHeldReason.BoundedFirstFrame;
        return false;
    }

    public MetalPipeline(MetalRenderer renderer, ulong device)
    {
        _renderer = renderer;
        _device = device;
        Array.Fill(_colorWriteMasks, 0xFu);
        Array.Fill(_gfxExtraSetVersion, 1L);
        Array.Fill(_cmpExtraSetVersion, 1L);
        _viewports[0] = new RbxMetalViewport { X = 0f, Y = 0f, Width = 1280f, Height = 720f, ZNear = 0f, ZFar = 1f };
        _scissors[0] = new RbxMetalScissor { X = 0u, Y = 0u, Width = 16384u, Height = 16384u };
    }

    internal void BindRenderThread()
    {
        int tid = Environment.CurrentManagedThreadId;
        if (Volatile.Read(ref _renderThreadId) != tid)
        {
            Volatile.Write(ref _renderThreadId, tid);
        }
    }

    internal bool IsCurrentThreadRenderThread
    {
        get
        {
            int rt = Volatile.Read(ref _renderThreadId);
            return rt == 0 || Environment.CurrentManagedThreadId == rt;
        }
    }

    private void EnsureRenderThreadActiveTrackingCurrent()
    {
        BindRenderThread();
        long epoch = Volatile.Read(ref _cmdEpoch);
        if (_rtActiveEpoch != epoch)
        {
            _rtActiveBuffers.Clear();
            _rtActiveTextures.Clear();
            Array.Clear(_rtBufCache);
            Array.Clear(_rtTexCache);
            _rtActiveBindless = false;
            _rtActiveEpoch = epoch;
        }
    }

    private void TrackActiveBufferOnRt(ulong handle)
    {
        if (handle == 0) return;
        uint idx = (uint)handle & 63u;
        if (_rtBufCache[idx] == handle) return;
        _rtBufCache[idx] = handle;
        if (!_rtActiveBuffers.Add(handle)) return;
        lock (_activeCmdLock)
        {
            _activeCmdBuffers.Add(handle);
            Volatile.Write(ref _activeCmdBufferCount, _activeCmdBuffers.Count);
        }
    }

    private void TrackActiveTextureOnRt(ulong handle)
    {
        if (handle == 0) return;
        uint idx = (uint)handle & 63u;
        if (_rtTexCache[idx] == handle) return;
        _rtTexCache[idx] = handle;
        if (!_rtActiveTextures.Add(handle)) return;
        lock (_activeCmdLock)
        {
            _activeCmdTextures.Add(handle);
            Volatile.Write(ref _activeCmdTextureCount, _activeCmdTextures.Count);
        }
    }

    private void MarkActiveBindlessOnRt()
    {
        if (_rtActiveBindless) return;
        _rtActiveBindless = true;
        lock (_activeCmdLock)
        {
            _activeCmdHasBindless = true;
            Volatile.Write(ref _activeCmdBindlessFlag, true);
        }
    }

    private void TrackActiveBuffer(ulong handle)
    {
        if (handle == 0) return;
        EnsureRenderThreadActiveTrackingCurrent();
        TrackActiveBufferOnRt(handle);
    }

    private void TrackActiveTexture(ulong handle)
    {
        if (handle == 0) return;
        EnsureRenderThreadActiveTrackingCurrent();
        TrackActiveTextureOnRt(handle);
    }

    private void MarkActiveBindless()
    {
        EnsureRenderThreadActiveTrackingCurrent();
        MarkActiveBindlessOnRt();
    }

    internal void MarkExternalUpload()
    {
        Interlocked.Increment(ref _externalUploadEpoch);
    }

    internal void InvalidateComputeStageCache()
    {
        Interlocked.Increment(ref _computePassEpoch);
    }

    internal void InvalidateComputeStageCacheIfBlitClosesEncoder()
    {
        // In Metal 4, computeEnc4 is a unified compute+blit encoder and keeps its argument table
        // intact across blits/copies/uploads. In Metal 3, blits open a separate MTLBlitCommandEncoder
        // and terminate MTLComputeCommandEncoder, so compute stage bindings must be re-bound.
        if (!_renderer.MetalCaps.SupportsMetal4Queue)
        {
            Interlocked.Increment(ref _computePassEpoch);
        }
    }

    internal void ResetFrameCompileBudget()
    {
        // Keep a generous 80 ms per-frame hold budget during boot/title setup, but cap gameplay
        // bounded holds to 4 ms (<= 24% of a 60 FPS frame vs 16 ms = 96%) so warm/in-flight
        // compiles still land without blowing frame pacing on cold 25-80 ms MTLCompilerService misses.
        _frameCriticalHoldBudgetMs = _renderer.HasEnteredGameplay ? 4.0 : 80.0;
        _frameAsyncGraceBudgetMs = 2.0;
    }

    private void RecordSkippedDrawPsoHintIfNeeded(bool flipVertY)
    {
        if (!_program.HasPendingDrawStateHint)
        {
            var baseDesc = BuildCurrentRenderPipelineDesc(0u, out _, recordCompactBinds: false);
            _program.RecordPendingDrawStateHint(in baseDesc, _topology, flipVertY);
        }
    }

    private bool TryWaitAsyncProgramWithGrace(bool flipVertY)
    {
        RecordSkippedDrawPsoHintIfNeeded(flipVertY);
        if (_program.IsCompileInProgress && _frameAsyncGraceBudgetMs >= 0.5)
        {
            int graceMs = Math.Clamp((int)Math.Floor(_frameAsyncGraceBudgetMs), 1, 2);
            long gt0 = Stopwatch.GetTimestamp();
            bool ok = _program.TryWaitNativeReady(graceMs);
            double gElapsed = (Stopwatch.GetTimestamp() - gt0) * 1000.0 / Stopwatch.Frequency;
            _frameAsyncGraceBudgetMs = ok
                ? Math.Max(0.0, _frameAsyncGraceBudgetMs - gElapsed)
                : 0.0;
            return ok;
        }
        return _program.TryWaitNativeReady(0);
    }

    private ulong TryGetOrEnqueueAsyncPsoWithGrace(in RbxMetalRenderPipelineDesc desc, in MetalProgram.GraphicsPipelineKey key)
    {
        if (_program.IsGraphicsPipelineInProgress(in key) && _frameAsyncGraceBudgetMs >= 0.5)
        {
            int graceMs = Math.Clamp((int)Math.Floor(_frameAsyncGraceBudgetMs), 1, 2);
            long gt0 = Stopwatch.GetTimestamp();
            ulong pso = _program.TryGetOrEnqueueGraphicsPipeline(in desc, in key, graceMs);
            double gElapsed = (Stopwatch.GetTimestamp() - gt0) * 1000.0 / Stopwatch.Frequency;
            _frameAsyncGraceBudgetMs = pso != 0
                ? Math.Max(0.0, _frameAsyncGraceBudgetMs - gElapsed)
                : 0.0;
            return pso;
        }
        return _program.TryGetOrEnqueueGraphicsPipeline(in desc, in key, 0);
    }

    internal MetalProgram CurrentProgram => _program;
    internal bool IsRenderPassActive => Volatile.Read(ref _renderPassActive);
    internal bool HasPendingReadbackCopy => Volatile.Read(ref _hasPendingReadbackCopy);
    internal bool HasPendingComputeWrite => Volatile.Read(ref _hasPendingComputeWrite);
    internal void MarkPendingComputeWriteSync() => Volatile.Write(ref _hasPendingComputeWriteSync, true);
    internal void MarkPendingUnsignaledSync() => Volatile.Write(ref _hasPendingUnsignaledSync, true);
    internal void MarkUrgentFlushOnPassEnd() => Volatile.Write(ref _urgentFlushOnPassEnd, 1);
    internal bool HasPendingBufferCopy => Volatile.Read(ref _hasPendingBufferCopy);
    internal long LastCommitTicks => Volatile.Read(ref _lastCommitTicks);
    internal long CmdEpoch => Volatile.Read(ref _cmdEpoch);

    internal void TakeFrameActivityCounters(out int draws, out int computes)
    {
        draws = Interlocked.Exchange(ref _frameDrawCount, 0);
        computes = Interlocked.Exchange(ref _frameComputeCount, 0);
    }

    internal void MarkPendingReadbackCopy(ulong srcTex, ulong dstBuf)
    {
        if (srcTex != 0) TrackActiveTexture(srcTex);
        if (dstBuf != 0) TrackActiveBuffer(dstBuf);
        Volatile.Write(ref _hasPendingReadbackCopy, true);
    }

    internal void NotifyCommandBufferCommitted()
    {
        if (_renderPassActive)
        {
            CompleteCurrentPassAsyncState();
        }
        Volatile.Write(ref _renderPassActive, false);
        Volatile.Write(ref _hasPendingReadbackCopy, false);
        Volatile.Write(ref _hasPendingComputeWrite, false);
        Volatile.Write(ref _hasPendingComputeWriteSync, false);
        Volatile.Write(ref _hasPendingUnsignaledSync, false);
        Volatile.Write(ref _urgentFlushOnPassEnd, 0);
        Volatile.Write(ref _hasPendingBufferCopy, false);
        Volatile.Write(ref _lastCommitTicks, Stopwatch.GetTimestamp());
        _renderer?.NoteCommandBufferCommitted();
        Interlocked.Increment(ref _renderPassEpoch);
        Interlocked.Increment(ref _computePassEpoch);
        Interlocked.Increment(ref _cmdEpoch);
        _scratchRingIdx = (_scratchRingIdx + 1) & (ScratchRingCount - 1);
        _scratchRingOffset = 0ul;
        lock (_activeCmdLock)
        {
            _activeCmdBuffers.Clear();
            _activeCmdTextures.Clear();
            _activeCmdHasBindless = false;
            Volatile.Write(ref _activeCmdBufferCount, 0);
            Volatile.Write(ref _activeCmdTextureCount, 0);
            Volatile.Write(ref _activeCmdBindlessFlag, false);
        }
    }

    internal bool IsBufferUsedInActiveCmd(ulong handle)
    {
        if (handle == 0 || Volatile.Read(ref _activeCmdBufferCount) == 0) return false;
        if (Environment.CurrentManagedThreadId == Volatile.Read(ref _renderThreadId))
        {
            EnsureRenderThreadActiveTrackingCurrent();
            return _rtActiveBuffers.Contains(handle);
        }
        lock (_activeCmdLock)
        {
            return _activeCmdBuffers.Contains(handle);
        }
    }

    internal bool IsTextureUsedInActiveCmd(ulong handle, bool inBindlessArray = true)
    {
        if (handle == 0) return false;
        if (inBindlessArray && Volatile.Read(ref _activeCmdBindlessFlag)) return true;
        if (Volatile.Read(ref _activeCmdTextureCount) == 0) return false;
        if (Environment.CurrentManagedThreadId == Volatile.Read(ref _renderThreadId))
        {
            EnsureRenderThreadActiveTrackingCurrent();
            return _rtActiveTextures.Contains(handle);
        }
        lock (_activeCmdLock)
        {
            return (inBindlessArray && _activeCmdHasBindless) || _activeCmdTextures.Contains(handle);
        }
    }

    private bool HasPendingClears => _pendingColorClearMask != 0u || _pendingDepthClear || _pendingStencilClear;

    private void FlushPendingClears()
    {
        if (!HasPendingClears) return;
        if (_renderPassActive)
        {
            CompleteCurrentPassAsyncState();
            bool urgentFlush = Interlocked.Exchange(ref _urgentFlushOnPassEnd, 0) != 0;
            MetalRhiNative.CmdEndRenderPass(_device);
            _renderPassActive = false;
            if (urgentFlush)
            {
                MetalRhiNative.CmdFlush(_device, waitCompleted: 0);
                NotifyCommandBufferCommitted();
            }
        }
        BeginRenderPassInternal(allowAttachmentless: false, isClearOnlyPass: true);
        if (_renderPassActive)
        {
            bool urgentFlush = Interlocked.Exchange(ref _urgentFlushOnPassEnd, 0) != 0;
            MetalRhiNative.CmdEndRenderPass(_device);
            _renderPassActive = false;
            if (urgentFlush)
            {
                MetalRhiNative.CmdFlush(_device, waitCompleted: 0);
                NotifyCommandBufferCommitted();
            }
        }
    }

    private bool HasMemorylessActiveAttachment()
    {
        for (int i = 0; i < MaxColorTargets; i++)
        {
            MetalTexture rt = _colorTargets[i];
            if (rt != null && rt.NativeHandle != 0 && rt.IsMemoryless)
            {
                return true;
            }
        }
        return _depthStencilTarget != null &&
               _depthStencilTarget.NativeHandle != 0 &&
               _depthStencilTarget.IsMemoryless;
    }

    private bool FlushPendingGpuWorkBeforeBlockingCompile()
    {
        if (!_hasPendingComputeWrite &&
            !_hasPendingComputeWriteSync &&
            !_hasPendingReadbackCopy &&
            !_hasPendingBufferCopy &&
            !_hasPendingUnsignaledSync &&
            Volatile.Read(ref _urgentFlushOnPassEnd) == 0)
        {
            return false;
        }
        if (_renderPassActive)
        {
            if (HasMemorylessActiveAttachment())
            {
                // Never split an active render pass backed by memoryless attachments
                // (MTLStoreActionDontCare would discard prior draws in this pass).
                return false;
            }
            CompleteCurrentPassAsyncState();
            MetalRhiNative.CmdEndRenderPass(_device);
            MarkRenderPassClosedForRecovery();
        }
        MetalRhiNative.CmdFlush(_device, waitCompleted: 0);
        NotifyCommandBufferCommitted();
        return true;
    }

    public void EndActiveRenderPass()
    {
        if (_renderPassActive)
        {
            CompleteCurrentPassAsyncState();
            bool urgentFlush = Interlocked.Exchange(ref _urgentFlushOnPassEnd, 0) != 0;
            MetalRhiNative.CmdEndRenderPass(_device);
            _renderPassActive = false;
            _boundVbFirstSlot = uint.MaxValue;
            if (urgentFlush)
            {
                MetalRhiNative.CmdFlush(_device, waitCompleted: 0);
                NotifyCommandBufferCommitted();
            }
            InvalidateComputeStageCache();
            return;
        }
        if (_currentPassHadSkippedDraw || _currentPassHadDraw)
        {
            CompleteCurrentPassAsyncState();
        }
        FlushPendingClears();
    }

    internal void MarkRenderPassClosedFromNative()
    {
        if (_renderPassActive)
        {
            CompleteCurrentPassAsyncState();
        }
        MarkRenderPassClosedForRecovery();
        Interlocked.Increment(ref _renderPassEpoch);
        InvalidateComputeStageCache();
    }

    public void Barrier()
    {
        if (_renderPassActive)
        {
            CompleteCurrentPassAsyncState();
        }
        MetalRhiNative.CmdMemoryBarrier(_device, 3u);
        _renderPassActive = false;
        _boundVbFirstSlot = uint.MaxValue;
    }

    public void CommandBufferBarrier()
    {
        EndActiveRenderPass();
        MetalRhiNative.CmdMemoryBarrier(_device, 3u);
    }

    public void TextureBarrier()
    {
        if (_renderPassActive)
        {
            CompleteCurrentPassAsyncState();
        }
        MetalRhiNative.CmdMemoryBarrier(_device, 2u);
        _renderPassActive = false;
    }

    public void TextureBarrierTiled()
    {
        if (_renderPassActive)
        {
            CompleteCurrentPassAsyncState();
        }
        MetalRhiNative.CmdMemoryBarrier(_device, 2u);
        _renderPassActive = false;
    }

    public void BeginTransformFeedback(PrimitiveTopology topology) => _ = topology;
    public void EndTransformFeedback() { }
    public void SetTransformFeedbackBuffers(ReadOnlySpan<BufferRange> buffers) => _ = buffers;

    public void ClearBuffer(BufferHandle destination, int offset, int size, uint value)
    {
        EndActiveRenderPass();
        InvalidateComputeStageCacheIfBlitClosesEncoder();
        ulong buf = MetalBuffer.FromGalHandle(destination);
        if (buf == 0 || size <= 0) return;
        TrackActiveBuffer(buf);
        MetalRhiNative.BufferFill(_device, buf, (ulong)Math.Max(0, offset), (ulong)size, value);
    }

    public void CopyBuffer(BufferHandle source, BufferHandle destination, int srcOffset, int dstOffset, int size)
    {
        ulong src = MetalBuffer.FromGalHandle(source);
        ulong dst = MetalBuffer.FromGalHandle(destination);
        if (src == 0 || dst == 0 || size <= 0) return;
        int st = MetalRhiNative.BufferCopyEx(
            _device,
            src,
            (ulong)Math.Max(0, srcOffset),
            dst,
            (ulong)Math.Max(0, dstOffset),
            (ulong)size,
            out byte copyFlags);
        bool endedRp = (copyFlags & 1) != 0;
        bool cpuFastPath = (copyFlags & 2) != 0;
        if (endedRp)
        {
            MarkRenderPassClosedFromNative();
        }
        else if (!cpuFastPath && !_renderPassActive)
        {
            InvalidateComputeStageCacheIfBlitClosesEncoder();
        }
        if (st == (int)RbxMetalStatus.Ok && !cpuFastPath)
        {
            TrackActiveBuffer(src);
            TrackActiveBuffer(dst);
            Volatile.Write(ref _hasPendingBufferCopy, true);
        }
    }

    public void ClearRenderTargetColor(int index, int layer, int layerCount, uint componentMask, ColorF color)
    {
        uint mask4 = componentMask & 0xFu;
        if (mask4 == 0u || _primaryScissorEmpty)
        {
            return;
        }
        MetalTexture rt = (uint)index < MaxColorTargets ? _colorTargets[index] : null;
        if (rt == null || rt.NativeHandle == 0)
        {
            return;
        }

        int maxLayers = rt.Info.Target == Target.Texture3D ? Math.Max(1, rt.Info.Depth) : Math.Max(1, rt.Info.GetLayers());
        uint targetLayer = (uint)Math.Max(0, layer);
        int layers = Math.Clamp(layerCount, 1, Math.Max(1, maxLayers - (int)targetLayer));

        uint validMask = MetalFormatTable.GetValidColorChannelMask(rt.Format);
        bool fullMask = (mask4 & validMask) == validMask;
        bool fullScissor = _scissors[0].X == 0u &&
                           _scissors[0].Y == 0u &&
                           _scissors[0].Width >= rt.NativeWidth &&
                           _scissors[0].Height >= rt.NativeHeight;
        if ((!rt.IsMemoryless || (layers == 1 && _renderPassActive)) && (!fullMask || !fullScissor))
        {
            bool keepPassOpen = layers == 1 && _renderPassActive;
            if (!keepPassOpen)
            {
                EndActiveRenderPass();
                InvalidateComputeStageCache();
            }
            TrackActiveTexture(rt.NativeHandle);
            for (int l = 0; l < layers; l++)
            {
                MetalRhiNative.CmdClearColorRect(
                    _device,
                    rt.NativeHandle,
                    targetLayer + (uint)l,
                    _scissors[0].X,
                    _scissors[0].Y,
                    _scissors[0].Width,
                    _scissors[0].Height,
                    mask4,
                    color.Red,
                    color.Green,
                    color.Blue,
                    color.Alpha);
            }
            if (keepPassOpen && MetalRhiNative.CmdIsRenderPassActive(_device) == 0u)
            {
                MarkRenderPassClosedForRecovery();
            }
            // UE4 Dynamic Resolution Scaling (DRS) clears rectangular 2D scene/GBuffer RTs at origin
            // (0,0) over >=50% of both axes, leaving square RVT/atlas scratch RTs, sub-tile shadow
            // atlases, small (<=256px) and non-2D targets strictly held.
            bool drsClear = fullMask &&
                            targetLayer == 0u &&
                            layers >= maxLayers &&
                            !IsNon2DAttachment(rt) &&
                            !IsSmall2DAttachment(rt) &&
                            rt.NativeWidth != rt.NativeHeight &&
                            _scissors[0].X == 0u &&
                            _scissors[0].Y == 0u &&
                            _scissors[0].Width * 2u >= rt.NativeWidth &&
                            _scissors[0].Height * 2u >= rt.NativeHeight;
            if (drsClear)
            {
                rt.AsyncState.NoteAsyncFullClear(_renderer.AsyncFrame);
            }
            else
            {
                uint rej = !fullMask ? 1u : ((targetLayer != 0u || layers < maxLayers) ? 3u : 2u);
                rt.AsyncState.NoteClearRejected(_renderer.AsyncFrame, rej);
            }
            return;
        }

        // Reaching MTLLoadActionClear clears the entire surface (including memoryless RTs with sub-rect scissor).
        bool clearsWholeSurface = fullMask && (fullScissor || rt.IsMemoryless) && targetLayer == 0u && layers >= maxLayers;
        if (targetLayer > 0u || layers > 1)
        {
            EndActiveRenderPass();
            for (int l = 0; l < layers; l++)
            {
                _pendingClearLayer = targetLayer + (uint)l;
                _pendingColorClearMask |= 1u << index;
                _pendingColorClearValues[index] = color;
                FlushPendingClears();
            }
            if (clearsWholeSurface)
            {
                rt.AsyncState.NoteAsyncFullClear(_renderer.AsyncFrame);
            }
            else
            {
                uint rej = !fullMask ? 1u : ((targetLayer != 0u || layers < maxLayers) ? 3u : 2u);
                rt.AsyncState.NoteClearRejected(_renderer.AsyncFrame, rej);
            }
            return;
        }

        if (_renderPassActive || (HasPendingClears && _pendingClearLayer != 0u))
        {
            EndActiveRenderPass();
        }
        _pendingClearLayer = 0u;
        _pendingColorClearMask |= 1u << index;
        _pendingColorClearValues[index] = color;
        if (clearsWholeSurface)
        {
            rt.AsyncState.NoteAsyncFullClear(_renderer.AsyncFrame);
        }
        else
        {
            uint rej = !fullMask ? 1u : ((targetLayer != 0u || layers < maxLayers) ? 3u : 2u);
            rt.AsyncState.NoteClearRejected(_renderer.AsyncFrame, rej);
        }
    }

    public void ClearRenderTargetDepthStencil(
        int layer,
        int layerCount,
        float depthValue,
        bool depthMask,
        int stencilValue,
        int stencilMask)
    {
        if (_primaryScissorEmpty || _depthStencilTarget == null || _depthStencilTarget.NativeHandle == 0 || (!depthMask && stencilMask == 0))
        {
            return;
        }

        int maxLayers = _depthStencilTarget.Info.Target == Target.Texture3D
            ? Math.Max(1, _depthStencilTarget.Info.Depth)
            : Math.Max(1, _depthStencilTarget.Info.GetLayers());
        uint targetLayer = (uint)Math.Max(0, layer);
        int layers = Math.Clamp(layerCount, 1, Math.Max(1, maxLayers - (int)targetLayer));

        bool hasDepth = _depthStencilTarget.Format is RbxMetalPixelFormat.D16Unorm or RbxMetalPixelFormat.D32Float
            or RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8;
        bool hasStencil = _depthStencilTarget.Format is RbxMetalPixelFormat.S8Uint
            or RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8;
        uint sMask8 = (uint)stencilMask & 0xFFu;
        bool partialStencilMask = hasStencil && stencilMask != 0 && sMask8 != 0xFFu;
        bool fullScissor = _scissors[0].X == 0u &&
                           _scissors[0].Y == 0u &&
                           _scissors[0].Width >= _depthStencilTarget.NativeWidth &&
                           _scissors[0].Height >= _depthStencilTarget.NativeHeight;
        bool useRectClear = (!_depthStencilTarget.IsMemoryless || (layers == 1 && _renderPassActive)) && (partialStencilMask || !fullScissor);
        // Clearing 100% of the depth plane (full scissor, DRS >= 50% rect, or memoryless load clear)
        // regenerates depth for this frame even when a partial stencil mask routes through
        // CmdClearDepthStencilRect (matches stencilMask == 0 and Vulkan adapt_async_regenerated_targets).
        bool drsDepthRect = !IsNon2DAttachment(_depthStencilTarget) &&
                            !IsSmall2DAttachment(_depthStencilTarget) &&
                            _depthStencilTarget.NativeWidth != _depthStencilTarget.NativeHeight &&
                            _scissors[0].X == 0u &&
                            _scissors[0].Y == 0u &&
                            _scissors[0].Width * 2u >= _depthStencilTarget.NativeWidth &&
                            _scissors[0].Height * 2u >= _depthStencilTarget.NativeHeight;
        bool clearsWholeDepth = depthMask &&
                                hasDepth &&
                                targetLayer == 0u &&
                                layers >= maxLayers &&
                                (fullScissor || drsDepthRect || (_depthStencilTarget.IsMemoryless && !useRectClear));
        if (useRectClear)
        {
            bool keepPassOpen = layers == 1 && _renderPassActive;
            if (!keepPassOpen)
            {
                EndActiveRenderPass();
                InvalidateComputeStageCache();
            }
            TrackActiveTexture(_depthStencilTarget.NativeHandle);
            for (int l = 0; l < layers; l++)
            {
                MetalRhiNative.CmdClearDepthStencilRect(
                    _device,
                    _depthStencilTarget.NativeHandle,
                    targetLayer + (uint)l,
                    _scissors[0].X,
                    _scissors[0].Y,
                    _scissors[0].Width,
                    _scissors[0].Height,
                    depthMask ? (byte)1 : (byte)0,
                    depthValue,
                    stencilMask != 0 ? (byte)1 : (byte)0,
                    sMask8,
                    (uint)stencilValue);
            }
            if (keepPassOpen && MetalRhiNative.CmdIsRenderPassActive(_device) == 0u)
            {
                MarkRenderPassClosedForRecovery();
            }
            if (clearsWholeDepth)
            {
                _depthStencilTarget.AsyncState.NoteAsyncFullClear(_renderer.AsyncFrame);
            }
            else
            {
                uint rej = !(depthMask && hasDepth) ? 4u : ((targetLayer != 0u || layers < maxLayers) ? 6u : 5u);
                _depthStencilTarget.AsyncState.NoteClearRejected(_renderer.AsyncFrame, rej);
            }
            return;
        }

        if (targetLayer > 0u || layers > 1)
        {
            EndActiveRenderPass();
            for (int l = 0; l < layers; l++)
            {
                _pendingClearLayer = targetLayer + (uint)l;
                if (depthMask)
                {
                    _pendingDepthClear = true;
                    _pendingDepthClearVal = depthValue;
                }
                if (stencilMask != 0)
                {
                    _pendingStencilClear = true;
                    _pendingStencilClearVal = (uint)stencilValue;
                }
                FlushPendingClears();
            }
            if (clearsWholeDepth)
            {
                _depthStencilTarget.AsyncState.NoteAsyncFullClear(_renderer.AsyncFrame);
            }
            else
            {
                uint rej = !(depthMask && hasDepth) ? 4u : ((targetLayer != 0u || layers < maxLayers) ? 6u : 5u);
                _depthStencilTarget.AsyncState.NoteClearRejected(_renderer.AsyncFrame, rej);
            }
            return;
        }

        if (_renderPassActive || (HasPendingClears && _pendingClearLayer != 0u))
        {
            EndActiveRenderPass();
        }
        _pendingClearLayer = 0u;
        if (depthMask)
        {
            _pendingDepthClear = true;
            _pendingDepthClearVal = depthValue;
        }
        if (stencilMask != 0)
        {
            _pendingStencilClear = true;
            _pendingStencilClearVal = (uint)stencilValue;
        }
        if (clearsWholeDepth)
        {
            _depthStencilTarget.AsyncState.NoteAsyncFullClear(_renderer.AsyncFrame);
        }
        else
        {
            uint rej = !(depthMask && hasDepth) ? 4u : ((targetLayer != 0u || layers < maxLayers) ? 6u : 5u);
            _depthStencilTarget.AsyncState.NoteClearRejected(_renderer.AsyncFrame, rej);
        }
    }

    private void BeginRenderPassInternal(bool allowAttachmentless = false, bool isClearOnlyPass = false)
    {
        uint colorClearMask = _pendingColorClearMask;
        bool clearDepth = _pendingDepthClear;
        float depthVal = _pendingDepthClearVal;
        bool clearStencil = _pendingStencilClear;
        uint stencilVal = _pendingStencilClearVal;
        uint clearSlice = _pendingClearLayer;

        _pendingColorClearMask = 0u;
        _pendingDepthClear = false;
        _pendingStencilClear = false;
        _pendingClearLayer = 0u;

        uint maxW = 1u;
        uint maxH = 1u;
        int lastColor = -1;
        var pass = new RbxMetalRenderPassDesc
        {
            ClearDepth = depthVal,
            ClearStencil = stencilVal,
            VisibilityBufferEnabled = _renderer.CounterPool.HasActiveOcclusionQuery ? (byte)1 : (byte)0,
            Reserved0 = allowAttachmentless ? (byte)0 : (byte)1,
        };

        for (int i = 0; i < MaxColorTargets; i++)
        {
            MetalTexture rt = _colorTargets[i];
            if (rt == null || rt.NativeHandle == 0) continue;
            lastColor = i;
            maxW = Math.Max(maxW, rt.NativeWidth);
            maxH = Math.Max(maxH, rt.NativeHeight);

            bool doClear = (colorClearMask & (1u << i)) != 0u;
            ColorF cc = doClear ? _pendingColorClearValues[i] : default;

            // C-ABI contract (melonx_metal_rhi.h): load_action 0=Load, 1=Clear, 2=DontCare; store_action 0=Store, 1=DontCare.
            byte load = doClear ? (byte)1 : (rt.IsMemoryless ? (byte)2 : (byte)0);
            byte store = rt.IsMemoryless ? (byte)1 : (byte)0;

            RbxMetalDescHelpers.SetColorAttachment(ref pass, i, new RbxMetalColorAttachment
            {
                Texture = rt.NativeHandle,
                MipLevel = 0u,
                Slice = doClear ? clearSlice : 0u,
                ClearR = doClear ? cc.Red : 0f,
                ClearG = doClear ? cc.Green : 0f,
                ClearB = doClear ? cc.Blue : 0f,
                ClearA = doClear ? cc.Alpha : 1f,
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
                pass.DepthSlice = clearDepth ? clearSlice : 0u;
                pass.DepthLoadAction = clearDepth ? (byte)1 : (_depthStencilTarget.IsMemoryless ? (byte)2 : (byte)0);
                pass.DepthStoreAction = _depthStencilTarget.IsMemoryless ? (byte)1 : (byte)0;
            }
            if (hasStencil)
            {
                pass.StencilTexture = _depthStencilTarget.NativeHandle;
                pass.StencilSlice = clearStencil ? clearSlice : 0u;
                pass.StencilLoadAction = clearStencil ? (byte)1 : (_depthStencilTarget.IsMemoryless ? (byte)2 : (byte)0);
                pass.StencilStoreAction = _depthStencilTarget.IsMemoryless ? (byte)1 : (byte)0;
            }
        }

        if (pass.ColorCount == 0 && pass.DepthTexture == 0 && pass.StencilTexture == 0)
        {
            if (!allowAttachmentless)
            {
                return;
            }
            if (_viewportCount > 0)
            {
                maxW = (uint)Math.Clamp((int)Math.Ceiling(_viewports[0].X + _viewports[0].Width), 1, 16384);
                maxH = (uint)Math.Clamp((int)Math.Ceiling(_viewports[0].Y + _viewports[0].Height), 1, 16384);
            }
            else
            {
                maxW = 1280u;
                maxH = 720u;
            }
        }

        pass.RenderWidth = maxW;
        pass.RenderHeight = maxH;

        if (!_renderPassActive && Volatile.Read(ref _hasPendingComputeWriteSync))
        {
            // Flush coalesced non-strict Compute+StorageWrite syncs once right before the next 3D
            // render pass opens — waitCompleted=2 commits natively ONLY if the deferred compute CB
            // was not already committed cross-thread by rbx_metal_sync_wait or waiterNeedFlush,
            // preventing redundant tiny Metal 4 commits and extra cQ/rQ transitions.
            Volatile.Write(ref _hasPendingComputeWriteSync, false);
            if (MetalRhiNative.CmdFlush(_device, waitCompleted: 2) == (int)RbxMetalStatus.Ok)
            {
                NotifyCommandBufferCommitted();
            }
        }

        if (MetalRhiNative.CmdBeginRenderPass(_device, ref pass) == (int)RbxMetalStatus.Ok)
        {
            _renderPassActive = true;
            _lastCheckedUploadEpoch = Volatile.Read(ref _externalUploadEpoch);
            Interlocked.Increment(ref _renderPassEpoch);
            InvalidateComputeStageCache();
            _stateDirty = true;
            _vertexBuffersDirty = true;
            _boundVbFirstSlot = uint.MaxValue;
            _depthStencilDirty = true;
            _rasterizerDirty = true;
            _viewportsDirty = true;
            _scissorsDirty = true;
            _blendColorDirty = true;
            ulong asyncFrame = _renderer.AsyncFrame;
            bool markClearConsumed = !isClearOnlyPass;
            for (int i = 0; i <= lastColor; i++)
            {
                MetalTexture rt = _colorTargets[i];
                if (rt != null && rt.NativeHandle != 0)
                {
                    TrackActiveTexture(rt.NativeHandle);
                    rt.AsyncState.NoteAsyncPass(asyncFrame, markClearConsumed);
                }
            }
            if (_depthStencilTarget != null && _depthStencilTarget.NativeHandle != 0)
            {
                TrackActiveTexture(_depthStencilTarget.NativeHandle);
                _depthStencilTarget.AsyncState.NoteAsyncPass(asyncFrame, markClearConsumed);
            }
        }
    }

    public void DispatchCompute(int groupsX, int groupsY, int groupsZ)
    {
        if (groupsX <= 0 || groupsY <= 0 || groupsZ <= 0 || _program == null || !_program.IsCompute) return;
        Interlocked.Increment(ref _frameComputeCount);
        _program.MarkUsed(_renderer.CurrentFrame);
        if (!_program.IsNativeReady)
        {
            FlushPendingGpuWorkBeforeBlockingCompile();
            if (!_program.EnsureNativeReady(blocking: true))
            {
                return;
            }
        }

        ulong pso = _program.ComputePipelineHandle;
        if (pso == 0) return;

        EndActiveRenderPass();
        for (int attempt = 0; attempt < 2; attempt++)
        {
            if (MetalRhiNative.CmdSetComputePipeline(_device, pso) != (int)RbxMetalStatus.Ok)
            {
                return;
            }
            BindStageResources(
                ShaderStage.Compute,
                _program.ComputeShaderHandle,
                _program.ComputeBindings,
                _program.ComputeSetsMask,
                _program.ComputeTboSetsMask,
                _program.ComputeSetOffsets,
                _program.NeedsComputeBufferSizes,
                out bool computeEncActive);
            if (computeEncActive)
            {
                MetalRhiNative.CmdDispatchCompute(_device, (uint)groupsX, (uint)groupsY, (uint)groupsZ, 0u, 0u, 0u);
                if (_program.HasComputeStorageWrite)
                {
                    Volatile.Write(ref _hasPendingComputeWrite, true);
                }
                return;
            }
            InvalidateComputeStageCache();
        }
    }

    private static bool IsPointOrLineTopology(PrimitiveTopology topology) => topology is
        PrimitiveTopology.Points or PrimitiveTopology.Lines or PrimitiveTopology.LineLoop
        or PrimitiveTopology.LineStrip or PrimitiveTopology.LinesAdjacency or PrimitiveTopology.LineStripAdjacency;

    private bool ShouldSkipCulledDraw()
    {
        if (_scissorCount == 1 && _primaryScissorEmpty)
        {
            _skipDrawCull++;
            return true;
        }
        if (_cullEnable && _cullFace == Face.FrontAndBack && !IsPointOrLineTopology(_topology))
        {
            _skipDrawCull++;
            return true;
        }
        return false;
    }

    public void Draw(int vertexCount, int instanceCount, int firstVertex, int firstInstance)
    {
        if (vertexCount <= 0 || instanceCount <= 0 || ShouldSkipCulledDraw()) return;

        if (NeedsTopologyExpansion(_topology))
        {
            if (_topology is PrimitiveTopology.Quads or PrimitiveTopology.QuadStrip or PrimitiveTopology.TriangleFan or PrimitiveTopology.Polygon)
            {
                if (!EnsureStaticTopologyIndexBuffer(_topology, vertexCount, out ulong expBuf, out int expandedCount, out RbxMetalPrimitive expPrim))
                {
                    return;
                }
                SubmitGraphicsDraw(
                    isIndexed: true,
                    primitive: (uint)expPrim,
                    indexType: 1u,
                    indexBuffer: expBuf,
                    indexOffset: 0ul,
                    vertexStart: 0u,
                    count: (uint)expandedCount,
                    instanceCount: (uint)instanceCount,
                    baseVertex: firstVertex,
                    baseInstance: (uint)Math.Max(0, firstInstance));
                return;
            }

            EndActiveRenderPass();
            if (!EnsureExpandedNonIndexedBuffer(_topology, firstVertex, vertexCount, out ulong loopBuf, out ulong loopOffset, out int loopCount, out RbxMetalPrimitive loopPrim))
            {
                return;
            }
            SubmitGraphicsDraw(
                isIndexed: true,
                primitive: (uint)loopPrim,
                indexType: 1u,
                indexBuffer: loopBuf,
                indexOffset: loopOffset,
                vertexStart: 0u,
                count: (uint)loopCount,
                instanceCount: (uint)instanceCount,
                baseVertex: 0,
                baseInstance: (uint)Math.Max(0, firstInstance));
            return;
        }

        SubmitGraphicsDraw(
            isIndexed: false,
            primitive: (uint)ToMetalPrimitive(_topology),
            indexType: 0u,
            indexBuffer: 0ul,
            indexOffset: 0ul,
            vertexStart: (uint)Math.Max(0, firstVertex),
            count: (uint)vertexCount,
            instanceCount: (uint)instanceCount,
            baseVertex: 0,
            baseInstance: (uint)Math.Max(0, firstInstance));
    }

    public void DrawIndexed(int indexCount, int instanceCount, int firstIndex, int firstVertex, int firstInstance)
    {
        if (indexCount <= 0 || instanceCount <= 0 || _indexBuffer.Handle == BufferHandle.Null || ShouldSkipCulledDraw()) return;
        ulong ibHandle = MetalBuffer.FromGalHandle(_indexBuffer.Handle);
        if (ibHandle == 0) return;

        bool needsRestartRewrite = _primitiveRestart && (
            (_indexType == IndexType.UShort && ((uint)_primitiveRestartIndex & 0xFFFFu) != 0xFFFFu) ||
            (_indexType == IndexType.UInt && (uint)_primitiveRestartIndex != 0xFFFFFFFFu));
        if (_indexType == IndexType.UByte || NeedsTopologyExpansion(_topology) || needsRestartRewrite)
        {
            EndActiveRenderPass();
            if (!EnsureConvertedIndexBuffer(ibHandle, _indexBuffer.Offset, _indexType, _topology, firstIndex, indexCount, out ulong convBuf, out ulong convOffset, out int outCount, out RbxMetalPrimitive outPrim, out bool isUInt32))
            {
                return;
            }
            SubmitGraphicsDraw(
                isIndexed: true,
                primitive: (uint)outPrim,
                indexType: isUInt32 ? 1u : 0u,
                indexBuffer: convBuf,
                indexOffset: convOffset,
                vertexStart: 0u,
                count: (uint)outCount,
                instanceCount: (uint)instanceCount,
                baseVertex: firstVertex,
                baseInstance: (uint)Math.Max(0, firstInstance));
            return;
        }

        uint elemSize = _indexType == IndexType.UInt ? 4u : 2u;
        ulong offset = (ulong)Math.Max(0, _indexBuffer.Offset) + (ulong)Math.Max(0, firstIndex) * elemSize;
        SubmitGraphicsDraw(
            isIndexed: true,
            primitive: (uint)ToMetalPrimitive(_topology),
            indexType: _indexType == IndexType.UInt ? 1u : 0u,
            indexBuffer: ibHandle,
            indexOffset: offset,
            vertexStart: 0u,
            count: (uint)indexCount,
            instanceCount: (uint)instanceCount,
            baseVertex: firstVertex,
            baseInstance: (uint)Math.Max(0, firstInstance));
    }

    public void DrawIndirect(BufferRange indirectBuffer)
    {
        if (ShouldSkipCulledDraw()) return;
        ulong ind = MetalBuffer.FromGalHandle(indirectBuffer.Handle);
        if (ind == 0 || !PrepareGraphicsDraw(out _)) return;
        uint prim = (uint)ToMetalPrimitive(_topology);
        ulong indOff = (ulong)Math.Max(0, indirectBuffer.Offset);
        TrackActiveBuffer(ind);
        int indStatus = MetalRhiNative.CmdDrawIndirect(_device, prim, ind, indOff);
        if (indStatus == (int)RbxMetalStatus.Ok)
        {
            NoteDrawSubmitted();
        }
        else if (indStatus == (int)RbxMetalStatus.ErrPipeline)
        {
            MarkRenderPassClosedForRecovery();
            if (PrepareGraphicsDraw(out _))
            {
                TrackActiveBuffer(ind);
                if (MetalRhiNative.CmdDrawIndirect(_device, prim, ind, indOff) == (int)RbxMetalStatus.Ok)
                {
                    NoteDrawSubmitted();
                }
            }
        }
    }

    private int ReadIndirectCount(BufferRange parameterBuffer, int maxDrawCount)
    {
        int clampedMax = Math.Clamp(maxDrawCount, 0, 65536);
        if (clampedMax == 0 || parameterBuffer.Handle == BufferHandle.Null) return 0;
        PinnedSpan<byte> span = _renderer.GetBufferData(parameterBuffer.Handle, Math.Max(0, parameterBuffer.Offset), 4);
        try
        {
            ReadOnlySpan<byte> bytes = span.Get();
            if (bytes.Length < 4) return 0;
            uint raw = (uint)(bytes[0] | (bytes[1] << 8) | (bytes[2] << 16) | (bytes[3] << 24));
            return (int)Math.Min(raw, (uint)clampedMax);
        }
        finally
        {
            span.Dispose();
        }
    }

    public void DrawIndirectCount(BufferRange indirectBuffer, BufferRange parameterBuffer, int maxDrawCount, int stride)
    {
        int count = ReadIndirectCount(parameterBuffer, maxDrawCount);
        if (count <= 0 || ShouldSkipCulledDraw()) return;
        ulong ind = MetalBuffer.FromGalHandle(indirectBuffer.Handle);
        if (ind == 0 || !PrepareGraphicsDraw(out _)) return;
        TrackActiveBuffer(ind);
        uint prim = (uint)ToMetalPrimitive(_topology);
        ulong baseOff = (ulong)Math.Max(0, indirectBuffer.Offset);
        ulong step = (ulong)(stride > 0 ? stride : 16);
        for (int i = 0; i < count; i++)
        {
            ulong curOff = baseOff + (ulong)i * step;
            int indStatus = MetalRhiNative.CmdDrawIndirect(_device, prim, ind, curOff);
            if (indStatus == (int)RbxMetalStatus.Ok)
            {
                NoteDrawSubmitted();
            }
            else if (indStatus == (int)RbxMetalStatus.ErrPipeline)
            {
                MarkRenderPassClosedForRecovery();
                if (!PrepareGraphicsDraw(out _)) return;
                TrackActiveBuffer(ind);
                if (MetalRhiNative.CmdDrawIndirect(_device, prim, ind, curOff) == (int)RbxMetalStatus.Ok)
                {
                    NoteDrawSubmitted();
                }
            }
        }
    }

    public void DrawIndexedIndirect(BufferRange indirectBuffer)
    {
        if (ShouldSkipCulledDraw()) return;
        ulong ind = MetalBuffer.FromGalHandle(indirectBuffer.Handle);
        ulong ib = MetalBuffer.FromGalHandle(_indexBuffer.Handle);
        if (ind == 0 || ib == 0 || _indexType == IndexType.UByte || !PrepareGraphicsDraw(out _)) return;
        uint prim = (uint)ToMetalPrimitive(_topology);
        uint idxType = _indexType == IndexType.UInt ? 1u : 0u;
        ulong ibOff = (ulong)Math.Max(0, _indexBuffer.Offset);
        ulong indOff = (ulong)Math.Max(0, indirectBuffer.Offset);
        TrackActiveBuffer(ind);
        TrackActiveBuffer(ib);
        int idxIndStatus = MetalRhiNative.CmdDrawIndexedIndirect(_device, prim, idxType, ib, ibOff, ind, indOff);
        if (idxIndStatus == (int)RbxMetalStatus.Ok)
        {
            NoteDrawSubmitted();
        }
        else if (idxIndStatus == (int)RbxMetalStatus.ErrPipeline)
        {
            MarkRenderPassClosedForRecovery();
            if (PrepareGraphicsDraw(out _))
            {
                TrackActiveBuffer(ind);
                TrackActiveBuffer(ib);
                if (MetalRhiNative.CmdDrawIndexedIndirect(_device, prim, idxType, ib, ibOff, ind, indOff) == (int)RbxMetalStatus.Ok)
                {
                    NoteDrawSubmitted();
                }
            }
        }
    }

    public void DrawIndexedIndirectCount(BufferRange indirectBuffer, BufferRange parameterBuffer, int maxDrawCount, int stride)
    {
        int count = ReadIndirectCount(parameterBuffer, maxDrawCount);
        if (count <= 0 || ShouldSkipCulledDraw()) return;
        ulong ind = MetalBuffer.FromGalHandle(indirectBuffer.Handle);
        ulong ib = MetalBuffer.FromGalHandle(_indexBuffer.Handle);
        if (ind == 0 || ib == 0 || _indexType == IndexType.UByte || !PrepareGraphicsDraw(out _)) return;
        TrackActiveBuffer(ind);
        TrackActiveBuffer(ib);
        uint prim = (uint)ToMetalPrimitive(_topology);
        uint idxType = _indexType == IndexType.UInt ? 1u : 0u;
        ulong ibOff = (ulong)Math.Max(0, _indexBuffer.Offset);
        ulong baseOff = (ulong)Math.Max(0, indirectBuffer.Offset);
        ulong step = (ulong)(stride > 0 ? stride : 20);
        for (int i = 0; i < count; i++)
        {
            ulong curOff = baseOff + (ulong)i * step;
            int idxIndStatus = MetalRhiNative.CmdDrawIndexedIndirect(_device, prim, idxType, ib, ibOff, ind, curOff);
            if (idxIndStatus == (int)RbxMetalStatus.Ok)
            {
                NoteDrawSubmitted();
            }
            else if (idxIndStatus == (int)RbxMetalStatus.ErrPipeline)
            {
                MarkRenderPassClosedForRecovery();
                if (!PrepareGraphicsDraw(out _)) return;
                TrackActiveBuffer(ind);
                TrackActiveBuffer(ib);
                if (MetalRhiNative.CmdDrawIndexedIndirect(_device, prim, idxType, ib, ibOff, ind, curOff) == (int)RbxMetalStatus.Ok)
                {
                    NoteDrawSubmitted();
                }
            }
        }
    }

    public void DrawTexture(ITexture texture, ISampler sampler, Extents2DF srcRegion, Extents2DF dstRegion)
    {
        if (texture is not MetalTexture srcTex || srcTex.NativeHandle == 0 || srcTex.IsMemoryless) return;
        MetalTexture dstTex = _colorTargets[0];
        if (dstTex == null || dstTex.NativeHandle == 0 || dstTex.IsMemoryless) return;

        EndActiveRenderPass();
        InvalidateComputeStageCache();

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
            linearFilter: (sampler is MetalSampler ms && !ms.IsLinear) ? (byte)0 : (byte)1);

        if (!ReferenceEquals(srcTex, dstTex) &&
            dstTex.Info.Target is Target.Texture2D or Target.Texture2DMultisample &&
            dstTex.Info.GetLayers() <= 1)
        {
            float dMinX = Math.Min(dstRegion.X1, dstRegion.X2);
            float dMaxX = Math.Max(dstRegion.X1, dstRegion.X2);
            float dMinY = Math.Min(dstRegion.Y1, dstRegion.Y2);
            float dMaxY = Math.Max(dstRegion.Y1, dstRegion.Y2);
            bool coversFull = dMinX <= 0.5f && dMinY <= 0.5f &&
                              dMaxX >= dstTex.NativeWidth - 0.5f && dMaxY >= dstTex.NativeHeight - 0.5f;
            bool coversDrs = !IsSmall2DAttachment(dstTex) &&
                             dstTex.NativeWidth != dstTex.NativeHeight &&
                             dMinX <= 0.5f && dMinY <= 0.5f &&
                             dMaxX * 2f >= dstTex.NativeWidth - 0.5f && dMaxY * 2f >= dstTex.NativeHeight - 0.5f;
            if (coversFull || coversDrs)
            {
                ulong frame = _renderer.AsyncFrame;
                bool staticCpuBackdrop = srcTex.AsyncState.IsCpuUploadedStatic &&
                                         IsAsyncOverwriteEligible2D(dstTex);
                if (srcTex.AsyncState.AsyncClearedWholeIn(frame) || staticCpuBackdrop || dstTex.AsyncState.IsPresentationTarget)
                {
                    dstTex.AsyncState.NoteAsyncFullClear(frame);
                }
            }
        }
    }

    private struct StageBindPlan
    {
        public bool NeedsNativeBind;
        public uint StageId;
        public ulong ShaderHandle;
        public uint StageSetsMask;
        public uint DirtyMask;
        public int ItemCount;
        public uint MaxSsboIndex;
        public long PassEpoch;
        public long TexEpoch;
        public long TboEpoch;
        public long SampEpoch;
        public long ArrMutEpoch;
        public ulong Set2ArrDigest;
        public bool Set2ArrDigestComputed;
        public ulong Set3ArrDigest;
        public bool Set3ArrDigestComputed;
        public ulong Set2Digest;
        public bool Set2DigestComputed;
        public ulong Set3Digest;
        public bool Set3DigestComputed;
    }

    private static void EnsureBatchArrayCapacity(ref RbxMetalStageArgItem[] arr, int needed)
    {
        if (arr.Length < needed)
        {
            int next = arr.Length;
            while (next < needed) next *= 2;
            arr = new RbxMetalStageArgItem[next];
        }
    }

    private unsafe void PrepareStageBatchForSubmit(
        ShaderStage stage,
        ulong shaderHandle,
        RbxMetalShaderBinding[] bindings,
        uint stageSetsMask,
        uint tboSetsMask,
        int[] setOffsets,
        bool pushBufferSizes,
        ref RbxMetalStageArgItem[] itemBuffer,
        uint* ssboSizes,
        out StageBindPlan plan)
    {
        plan = default;
        if (shaderHandle == 0ul || bindings == null || bindings.Length == 0 || stageSetsMask == 0u)
        {
            return;
        }
        uint stageId = stage == ShaderStage.Vertex ? (uint)RbxMetalShaderStage.Vertex : (uint)RbxMetalShaderStage.Fragment;
        plan.StageId = stageId;
        plan.ShaderHandle = shaderHandle;
        plan.StageSetsMask = stageSetsMask;

        long passEpoch = Volatile.Read(ref _renderPassEpoch);
        long texEpoch = MetalResourceEpoch.TextureEpoch;
        long tboEpoch = MetalResourceEpoch.TextureBufferEpoch;
        long sampEpoch = MetalResourceEpoch.SamplerEpoch;
        long arrMutEpoch = MetalResourceEpoch.ResourceArrayMutationEpoch;
        ulong set2ArrDigest = _boundStageSet2ArrDigest[stageId];
        ulong set3ArrDigest = _boundStageSet3ArrDigest[stageId];
        bool set2ArrDigestComputed = false;
        bool set3ArrDigestComputed = false;
        ulong set2Digest = _boundStageSet2Digest[stageId];
        ulong set3Digest = _boundStageSet3Digest[stageId];
        bool set2DigestComputed = false;
        bool set3DigestComputed = false;
        uint dirtyMask = 0xFFFu;
        int stageSetBase = (int)stageId * 12;
        int stageExtraBase = (int)stageId * 8;

        if (_boundStageShader[stageId] == shaderHandle &&
            _boundStagePassEpoch[stageId] == passEpoch)
        {
            bool usesTexOrExtraSets = (stageSetsMask & 0xFFCu) != 0u;
            bool usesTbo = tboSetsMask != 0u;
            bool arrMutUnchanged = _boundStageArrMutEpoch[stageId] == arrMutEpoch &&
                                   _boundStageResVersion[stageId] == _stageResourcesVersion;
            if (arrMutUnchanged &&
                (!usesTexOrExtraSets ||
                 (_boundStageTexEpoch[stageId] == texEpoch &&
                  (!usesTbo || _boundStageTboEpoch[stageId] == tboEpoch) &&
                  _boundStageSampEpoch[stageId] == sampEpoch)))
            {
                return;
            }

            bool arrMutChanged = _boundStageArrMutEpoch[stageId] != arrMutEpoch;
            bool texEpochChanged = _boundStageTexEpoch[stageId] != texEpoch;
            bool tboEpochChanged = usesTbo && _boundStageTboEpoch[stageId] != tboEpoch;
            bool sampEpochChanged = _boundStageSampEpoch[stageId] != sampEpoch;
            dirtyMask = 0u;
            if ((stageSetsMask & (1u << 0)) != 0u &&
                _boundStageSetVersion[stageSetBase + 0] != _uboVersion &&
                HasUsedSlotChanged(bindings, setOffsets[0], setOffsets[1], _uboSlotVersion, MaxUniformSlots, _boundStageSetVersion[stageSetBase + 0]))
            {
                dirtyMask |= 1u << 0;
            }
            if ((stageSetsMask & (1u << 1)) != 0u &&
                _boundStageSetVersion[stageSetBase + 1] != _ssboVersion &&
                HasUsedSlotChanged(bindings, setOffsets[1], setOffsets[2], _ssboSlotVersion, MaxStorageSlots, _boundStageSetVersion[stageSetBase + 1]))
            {
                dirtyMask |= 1u << 1;
            }
            if ((stageSetsMask & (1u << 2)) != 0u)
            {
                bool set2SlotDirty = _boundStageSetVersion[stageSetBase + 2] != _gfxTexVersion &&
                                     HasUsedSlotChanged(bindings, setOffsets[2], setOffsets[3], _gfxTexSlotVersion, MaxTextureSlots, _boundStageSetVersion[stageSetBase + 2]);
                bool set2ArrChanged = false;
                if (!set2SlotDirty && _gfxSet2ArrCount > 0 && arrMutChanged)
                {
                    set2ArrDigest = ComputeDirectSetArrayDigest(bindings, setOffsets[2], setOffsets[3], isCompute: false, 2u);
                    set2ArrDigestComputed = true;
                    set2ArrChanged = set2ArrDigest != _boundStageSet2ArrDigest[stageId];
                }
                if (set2SlotDirty || set2ArrChanged)
                {
                    dirtyMask |= 1u << 2;
                }
                else if (texEpochChanged || sampEpochChanged || (tboEpochChanged && (tboSetsMask & (1u << 2)) != 0u))
                {
                    set2Digest = ComputeDirectSetHandleDigest(bindings, setOffsets[2], setOffsets[3], isCompute: false, 2u);
                    set2DigestComputed = true;
                    if (set2Digest != _boundStageSet2Digest[stageId])
                    {
                        dirtyMask |= 1u << 2;
                    }
                }
            }
            if ((stageSetsMask & (1u << 3)) != 0u)
            {
                bool set3SlotDirty = _boundStageSetVersion[stageSetBase + 3] != _gfxImgVersion &&
                                     HasUsedSlotChanged(bindings, setOffsets[3], setOffsets[4], _gfxImgSlotVersion, MaxImageSlots, _boundStageSetVersion[stageSetBase + 3]);
                bool set3ArrChanged = false;
                if (!set3SlotDirty && _gfxSet3ArrCount > 0 && arrMutChanged)
                {
                    set3ArrDigest = ComputeDirectSetArrayDigest(bindings, setOffsets[3], setOffsets[4], isCompute: false, 3u);
                    set3ArrDigestComputed = true;
                    set3ArrChanged = set3ArrDigest != _boundStageSet3ArrDigest[stageId];
                }
                if (set3SlotDirty || set3ArrChanged)
                {
                    dirtyMask |= 1u << 3;
                }
                else if (texEpochChanged || (tboEpochChanged && (tboSetsMask & (1u << 3)) != 0u))
                {
                    set3Digest = ComputeDirectSetHandleDigest(bindings, setOffsets[3], setOffsets[4], isCompute: false, 3u);
                    set3DigestComputed = true;
                    if (set3Digest != _boundStageSet3Digest[stageId])
                    {
                        dirtyMask |= 1u << 3;
                    }
                }
            }
            if ((stageSetsMask & 0xFF0u) != 0u)
            {
                for (int s = 4; s < 12; s++)
                {
                    if ((stageSetsMask & (1u << s)) == 0u) continue;
                    int extraIdx = s - 4;
                    if (_boundStageSetVersion[stageSetBase + s] != _gfxExtraSetVersion[extraIdx] ||
                        ((arrMutChanged || sampEpochChanged) &&
                         HasExtraSetChangedOrPendingFlush(bindings, setOffsets[s], setOffsets[s + 1], isCompute: false, s, _boundStageExtraSetDigest[stageExtraBase + extraIdx])))
                    {
                        dirtyMask |= 1u << s;
                    }
                }
            }
            if (dirtyMask == 0u)
            {
                _boundStageResVersion[stageId] = _stageResourcesVersion;
                _boundStageTexEpoch[stageId] = texEpoch;
                _boundStageTboEpoch[stageId] = tboEpoch;
                _boundStageSampEpoch[stageId] = sampEpoch;
                _boundStageArrMutEpoch[stageId] = arrMutEpoch;
                if (set2ArrDigestComputed) _boundStageSet2ArrDigest[stageId] = set2ArrDigest;
                if (set3ArrDigestComputed) _boundStageSet3ArrDigest[stageId] = set3ArrDigest;
                for (int s = 0; s < 12; s++)
                {
                    _boundStageSetVersion[stageSetBase + s] = GetSetVersion(isCompute: false, s);
                }
                return;
            }
        }

        int itemCount = 0;
        uint maxSsboIndex = 0;
        if (pushBufferSizes)
        {
            new Span<uint>(ssboSizes, 128).Clear();
        }
        bool trackSet2ArrDigestInline = (stageSetsMask & (1u << 2)) != 0u && (dirtyMask & (1u << 2)) != 0u && !set2ArrDigestComputed;
        bool trackSet3ArrDigestInline = (stageSetsMask & (1u << 3)) != 0u && (dirtyMask & (1u << 3)) != 0u && !set3ArrDigestComputed;
        if (trackSet2ArrDigestInline)
        {
            set2ArrDigest = 0x9E3779B97F4A7C15ul ^ 2u;
            set2ArrDigestComputed = true;
        }
        if (trackSet3ArrDigestInline)
        {
            set3ArrDigest = 0x9E3779B97F4A7C15ul ^ 3u;
            set3ArrDigestComputed = true;
        }
        bool trackSet2DigestInline = (stageSetsMask & (1u << 2)) != 0u && (dirtyMask & (1u << 2)) != 0u && !set2DigestComputed;
        bool trackSet3DigestInline = (stageSetsMask & (1u << 3)) != 0u && (dirtyMask & (1u << 3)) != 0u && !set3DigestComputed;
        if (trackSet2DigestInline)
        {
            set2Digest = 0x517CC1B727220A95ul ^ 2u;
            set2DigestComputed = true;
        }
        if (trackSet3DigestInline)
        {
            set3Digest = 0x517CC1B727220A95ul ^ 3u;
            set3DigestComputed = true;
        }

        uint activeDirty = dirtyMask & stageSetsMask;
        while (activeDirty != 0u)
        {
            int s = BitOperations.TrailingZeroCount(activeDirty);
            activeDirty &= activeDirty - 1u;
            int sliceStart = setOffsets[s];
            int sliceEnd = setOffsets[s + 1];
            for (int i = sliceStart; i < sliceEnd; i++)
            {
                ref readonly RbxMetalShaderBinding b = ref bindings[i];
                var kind = (RbxMetalBindingKind)b.Kind;
            if (kind == RbxMetalBindingKind.ArgBuffer)
            {
                ulong arrHandle = 0;
                if (b.Set >= 4u)
                {
                    int extraIdx = (int)(b.Set - 4u);
                    if ((uint)extraIdx < 8u)
                    {
                        MetalTextureArray sepTex = _separateTextureArrays[extraIdx];
                        MetalImageArray sepImg = _separateImageArrays[extraIdx];
                        if (b.Binding == 4u)
                        {
                            if (sepImg != null) { arrHandle = sepImg.FlushAndGetHandle(); MarkActiveBindlessOnRt(); }
                            else if (sepTex != null) { arrHandle = sepTex.FlushAndGetHandle(); MarkActiveBindlessOnRt(); }
                        }
                        else
                        {
                            if (sepTex != null) { arrHandle = sepTex.FlushAndGetHandle(); MarkActiveBindlessOnRt(); }
                            else if (sepImg != null) { arrHandle = sepImg.FlushAndGetHandle(); MarkActiveBindlessOnRt(); }
                        }
                    }
                }
                EnsureBatchArrayCapacity(ref itemBuffer, itemCount + 1);
                itemBuffer[itemCount++] = new RbxMetalStageArgItem
                {
                    Handle = arrHandle,
                    Offset = 0ul,
                    Set = b.Set,
                    ArgId = b.MslSlot,
                    Kind = 3u,
                    Reserved = 0u,
                };
                continue;
            }

            if (b.Set >= 4u) continue;
            uint count = Math.Max(1u, b.ArraySize);
            switch (kind)
            {
                case RbxMetalBindingKind.Ubo:
                {
                    EnsureBatchArrayCapacity(ref itemBuffer, itemCount + (int)count);
                    for (uint k = 0; k < count; k++)
                    {
                        uint slot = b.Binding + k;
                        BufferRange r = slot < MaxUniformSlots ? _uniformBuffers[slot] : default;
                        ulong h = MetalBuffer.FromGalHandle(r.Handle);
                        if (h != 0) TrackActiveBufferOnRt(h);
                        itemBuffer[itemCount++] = new RbxMetalStageArgItem
                        {
                            Handle = h,
                            Offset = (ulong)Math.Max(0, r.Offset),
                            Set = b.Set,
                            ArgId = b.MslSlot + k,
                            Kind = 0u,
                            Reserved = (uint)Math.Max(0, r.Size),
                        };
                    }
                    break;
                }
                case RbxMetalBindingKind.Ssbo:
                {
                    EnsureBatchArrayCapacity(ref itemBuffer, itemCount + (int)count);
                    for (uint k = 0; k < count; k++)
                    {
                        uint slot = b.Binding + k;
                        BufferRange r = slot < MaxStorageSlots ? _storageBuffers[slot] : default;
                        ulong h = MetalBuffer.FromGalHandle(r.Handle);
                        if (h != 0) TrackActiveBufferOnRt(h);
                        uint argId = b.MslSlot + k;
                        itemBuffer[itemCount++] = new RbxMetalStageArgItem
                        {
                            Handle = h,
                            Offset = (ulong)Math.Max(0, r.Offset),
                            Set = b.Set,
                            ArgId = argId,
                            Kind = 0u,
                            Reserved = (uint)Math.Max(0, r.Size),
                        };
                        if (pushBufferSizes && argId < 128u)
                        {
                            ssboSizes[argId] = (uint)Math.Max(0, r.Size);
                            maxSsboIndex = Math.Max(maxSsboIndex, argId + 1u);
                        }
                    }
                    break;
                }
                case RbxMetalBindingKind.BufferTexture:
                {
                    EnsureBatchArrayCapacity(ref itemBuffer, itemCount + (int)count);
                    if (b.Set == 3u)
                    {
                        MetalImageArray imgArr = b.Binding < MaxImageSlots ? _bufferImageArrays[b.Binding] : null;
                        if (imgArr != null && count == 1u && imgArr.Length != 1) imgArr = null;
                        if (imgArr != null) MarkActiveBindlessOnRt();
                        if (trackSet3ArrDigestInline)
                        {
                            long mv = imgArr != null ? imgArr.MutationVersion : -1;
                            set3ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set3ArrDigest << 6) + (set3ArrDigest >> 2);
                        }
                        for (uint k = 0; k < count; k++)
                        {
                            ulong th = imgArr != null
                                ? imgArr.GetTextureHandle((int)k)
                                : ((b.Binding + k) < MaxImageSlots ? GetTextureHandle(_bufferImages[b.Binding + k]) : 0ul);
                            if (trackSet3DigestInline)
                            {
                                set3Digest ^= th + 0x9E3779B97F4A7C15ul + (set3Digest << 6) + (set3Digest >> 2);
                            }
                            if (th != 0) TrackActiveTextureOnRt(th);
                            itemBuffer[itemCount++] = new RbxMetalStageArgItem
                            {
                                Handle = th,
                                Offset = 0ul,
                                Set = b.Set,
                                ArgId = b.MslSlot + k,
                                Kind = 1u,
                                Reserved = 0u,
                            };
                        }
                    }
                    else
                    {
                        MetalTextureArray texArr = b.Binding < MaxTextureSlots ? _bufferTextureArrays[b.Binding] : null;
                        if (texArr != null && count == 1u && texArr.Length != 1) texArr = null;
                        if (texArr != null) MarkActiveBindlessOnRt();
                        if (trackSet2ArrDigestInline && b.Set == 2u)
                        {
                            long mv = texArr != null ? texArr.MutationVersion : -1;
                            set2ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set2ArrDigest << 6) + (set2ArrDigest >> 2);
                        }
                        bool hashSet2 = trackSet2DigestInline && b.Set == 2u;
                        for (uint k = 0; k < count; k++)
                        {
                            ulong th = texArr != null
                                ? texArr.GetTextureHandle((int)k)
                                : ((b.Binding + k) < MaxTextureSlots ? GetTextureHandle(_bufferTextures[b.Binding + k]) : 0ul);
                            if (hashSet2)
                            {
                                set2Digest ^= th + 0x9E3779B97F4A7C15ul + (set2Digest << 6) + (set2Digest >> 2);
                            }
                            if (th != 0) TrackActiveTextureOnRt(th);
                            itemBuffer[itemCount++] = new RbxMetalStageArgItem
                            {
                                Handle = th,
                                Offset = 0ul,
                                Set = b.Set,
                                ArgId = b.MslSlot + k,
                                Kind = 1u,
                                Reserved = 0u,
                            };
                        }
                    }
                    break;
                }
                case RbxMetalBindingKind.Texture:
                {
                    EnsureBatchArrayCapacity(ref itemBuffer, itemCount + (int)count);
                    if (b.Set == 3u)
                    {
                        MetalImageArray imgArr = b.Binding < MaxImageSlots ? _imageArrays[b.Binding] : null;
                        if (imgArr != null && count == 1u && imgArr.Length != 1) imgArr = null;
                        if (imgArr != null) MarkActiveBindlessOnRt();
                        if (trackSet3ArrDigestInline)
                        {
                            long mv = imgArr != null ? imgArr.MutationVersion : -1;
                            set3ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set3ArrDigest << 6) + (set3ArrDigest >> 2);
                        }
                        for (uint k = 0; k < count; k++)
                        {
                            ulong th = imgArr != null
                                ? imgArr.GetTextureHandle((int)k)
                                : ((b.Binding + k) < MaxImageSlots ? GetTextureHandle(_images[b.Binding + k]) : 0ul);
                            if (trackSet3DigestInline)
                            {
                                set3Digest ^= th + 0x9E3779B97F4A7C15ul + (set3Digest << 6) + (set3Digest >> 2);
                            }
                            if (th != 0) TrackActiveTextureOnRt(th);
                            itemBuffer[itemCount++] = new RbxMetalStageArgItem
                            {
                                Handle = th,
                                Offset = 0ul,
                                Set = b.Set,
                                ArgId = b.MslSlot + k,
                                Kind = 1u,
                                Reserved = 0u,
                            };
                        }
                    }
                    else
                    {
                        MetalTextureArray texArr = b.Binding < MaxTextureSlots ? _textureArrays[b.Binding] : null;
                        if (texArr != null && count == 1u && texArr.Length != 1) texArr = null;
                        if (texArr != null) MarkActiveBindlessOnRt();
                        if (trackSet2ArrDigestInline && b.Set == 2u)
                        {
                            long mv = texArr != null ? texArr.MutationVersion : -1;
                            set2ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set2ArrDigest << 6) + (set2ArrDigest >> 2);
                        }
                        bool hashSet2 = trackSet2DigestInline && b.Set == 2u;
                        for (uint k = 0; k < count; k++)
                        {
                            ulong th = texArr != null
                                ? texArr.GetTextureHandle((int)k)
                                : ((b.Binding + k) < MaxTextureSlots ? GetTextureHandle(_textures[b.Binding + k].Texture) : 0ul);
                            if (hashSet2)
                            {
                                set2Digest ^= th + 0x9E3779B97F4A7C15ul + (set2Digest << 6) + (set2Digest >> 2);
                            }
                            if (th != 0) TrackActiveTextureOnRt(th);
                            itemBuffer[itemCount++] = new RbxMetalStageArgItem
                            {
                                Handle = th,
                                Offset = 0ul,
                                Set = b.Set,
                                ArgId = b.MslSlot + k,
                                Kind = 1u,
                                Reserved = 0u,
                            };
                        }
                    }
                    break;
                }
                case RbxMetalBindingKind.Sampler:
                {
                    EnsureBatchArrayCapacity(ref itemBuffer, itemCount + (int)count);
                    MetalTextureArray texArr = b.Binding < MaxTextureSlots ? _textureArrays[b.Binding] : null;
                    if (texArr != null && count == 1u && texArr.Length != 1) texArr = null;
                    if (trackSet2ArrDigestInline && b.Set == 2u)
                    {
                        long mv = texArr != null ? texArr.MutationVersion : -1;
                        set2ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set2ArrDigest << 6) + (set2ArrDigest >> 2);
                    }
                    bool hashSet2 = trackSet2DigestInline && b.Set == 2u;
                    for (uint k = 0; k < count; k++)
                    {
                        ulong sh = texArr != null
                            ? texArr.GetSamplerHandle((int)k)
                            : ((b.Binding + k) < MaxTextureSlots ? _textures[b.Binding + k].Sampler?.NativeHandle ?? 0ul : 0ul);
                        if (hashSet2)
                        {
                            set2Digest ^= sh + 0x9E3779B97F4A7C15ul + (set2Digest << 6) + (set2Digest >> 2);
                        }
                        itemBuffer[itemCount++] = new RbxMetalStageArgItem
                        {
                            Handle = sh,
                            Offset = 0ul,
                            Set = b.Set,
                            ArgId = b.MslSlot + k,
                            Kind = 2u,
                            Reserved = 0u,
                        };
                    }
                    break;
                }
                case RbxMetalBindingKind.SampledImage:
                {
                    int factor = b.MslSecondarySlot != uint.MaxValue ? 2 : 1;
                    EnsureBatchArrayCapacity(ref itemBuffer, itemCount + (int)count * factor);
                    MetalTextureArray texArr = b.Binding < MaxTextureSlots ? _textureArrays[b.Binding] : null;
                    if (texArr != null && count == 1u && texArr.Length != 1) texArr = null;
                    if (texArr != null) MarkActiveBindlessOnRt();
                    if (trackSet2ArrDigestInline && b.Set == 2u)
                    {
                        long mv = texArr != null ? texArr.MutationVersion : -1;
                        set2ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set2ArrDigest << 6) + (set2ArrDigest >> 2);
                    }
                    bool hashSet2 = trackSet2DigestInline && b.Set == 2u;
                    for (uint k = 0; k < count; k++)
                    {
                        ulong th;
                        ulong sh;
                        if (texArr != null)
                        {
                            th = texArr.GetTextureHandle((int)k);
                            sh = texArr.GetSamplerHandle((int)k);
                        }
                        else if ((b.Binding + k) < MaxTextureSlots)
                        {
                            var entry = _textures[b.Binding + k];
                            th = GetTextureHandle(entry.Texture);
                            sh = entry.Sampler?.NativeHandle ?? 0ul;
                        }
                        else
                        {
                            th = 0ul;
                            sh = 0ul;
                        }
                        if (hashSet2)
                        {
                            set2Digest ^= th + 0x9E3779B97F4A7C15ul + (set2Digest << 6) + (set2Digest >> 2);
                            if (b.MslSecondarySlot != uint.MaxValue)
                            {
                                set2Digest ^= sh + 0x9E3779B97F4A7C15ul + (set2Digest << 6) + (set2Digest >> 2);
                            }
                        }
                        if (th != 0) TrackActiveTextureOnRt(th);
                        itemBuffer[itemCount++] = new RbxMetalStageArgItem
                        {
                            Handle = th,
                            Offset = 0ul,
                            Set = b.Set,
                            ArgId = b.MslSlot + k,
                            Kind = 1u,
                            Reserved = 0u,
                        };
                        if (b.MslSecondarySlot != uint.MaxValue)
                        {
                            itemBuffer[itemCount++] = new RbxMetalStageArgItem
                            {
                                Handle = sh,
                                Offset = 0ul,
                                Set = b.Set,
                                ArgId = b.MslSecondarySlot + k,
                                Kind = 2u,
                                Reserved = 0u,
                            };
                        }
                    }
                    break;
                }
                case RbxMetalBindingKind.Image:
                {
                    EnsureBatchArrayCapacity(ref itemBuffer, itemCount + (int)count);
                    MetalImageArray imgArr = b.Binding < MaxImageSlots ? _imageArrays[b.Binding] : null;
                    if (imgArr != null && count == 1u && imgArr.Length != 1) imgArr = null;
                    if (imgArr != null) MarkActiveBindlessOnRt();
                    if (trackSet3ArrDigestInline && b.Set == 3u)
                    {
                        long mv = imgArr != null ? imgArr.MutationVersion : -1;
                        set3ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set3ArrDigest << 6) + (set3ArrDigest >> 2);
                    }
                    bool hashSet3 = trackSet3DigestInline && b.Set == 3u;
                    for (uint k = 0; k < count; k++)
                    {
                        ulong ih = imgArr != null
                            ? imgArr.GetTextureHandle((int)k)
                            : ((b.Binding + k) < MaxImageSlots ? GetTextureHandle(_images[b.Binding + k]) : 0ul);
                        if (hashSet3)
                        {
                            set3Digest ^= ih + 0x9E3779B97F4A7C15ul + (set3Digest << 6) + (set3Digest >> 2);
                        }
                        if (ih != 0) TrackActiveTextureOnRt(ih);
                        itemBuffer[itemCount++] = new RbxMetalStageArgItem
                        {
                            Handle = ih,
                            Offset = 0ul,
                            Set = b.Set,
                            ArgId = b.MslSlot + k,
                            Kind = 1u,
                            Reserved = 0u,
                        };
                    }
                    break;
                }
            }
            }
        }

        plan.NeedsNativeBind = true;
        plan.DirtyMask = dirtyMask;
        plan.ItemCount = itemCount;
        plan.MaxSsboIndex = pushBufferSizes ? maxSsboIndex : 0u;
        plan.PassEpoch = passEpoch;
        plan.TexEpoch = texEpoch;
        plan.TboEpoch = tboEpoch;
        plan.SampEpoch = sampEpoch;
        plan.ArrMutEpoch = arrMutEpoch;
        plan.Set2ArrDigest = set2ArrDigest;
        plan.Set2ArrDigestComputed = set2ArrDigestComputed;
        plan.Set3ArrDigest = set3ArrDigest;
        plan.Set3ArrDigestComputed = set3ArrDigestComputed;
        plan.Set2Digest = set2Digest;
        plan.Set2DigestComputed = set2DigestComputed;
        plan.Set3Digest = set3Digest;
        plan.Set3DigestComputed = set3DigestComputed;
    }

    private void CommitStageBindPlan(in StageBindPlan plan, RbxMetalShaderBinding[] bindings, int[] setOffsets)
    {
        if (!plan.NeedsNativeBind) return;
        uint stageId = plan.StageId;
        ulong set2ArrDigest = plan.Set2ArrDigest;
        if ((plan.StageSetsMask & (1u << 2)) != 0u && (plan.DirtyMask & (1u << 2)) != 0u && !plan.Set2ArrDigestComputed)
        {
            set2ArrDigest = ComputeDirectSetArrayDigest(bindings, setOffsets[2], setOffsets[3], isCompute: false, 2u);
        }
        ulong set3ArrDigest = plan.Set3ArrDigest;
        if ((plan.StageSetsMask & (1u << 3)) != 0u && (plan.DirtyMask & (1u << 3)) != 0u && !plan.Set3ArrDigestComputed)
        {
            set3ArrDigest = ComputeDirectSetArrayDigest(bindings, setOffsets[3], setOffsets[4], isCompute: false, 3u);
        }
        ulong set2Digest = plan.Set2Digest;
        if ((plan.StageSetsMask & (1u << 2)) != 0u && (plan.DirtyMask & (1u << 2)) != 0u && !plan.Set2DigestComputed)
        {
            set2Digest = ComputeDirectSetHandleDigest(bindings, setOffsets[2], setOffsets[3], isCompute: false, 2u);
        }
        ulong set3Digest = plan.Set3Digest;
        if ((plan.StageSetsMask & (1u << 3)) != 0u && (plan.DirtyMask & (1u << 3)) != 0u && !plan.Set3DigestComputed)
        {
            set3Digest = ComputeDirectSetHandleDigest(bindings, setOffsets[3], setOffsets[4], isCompute: false, 3u);
        }
        _boundStageShader[stageId] = plan.ShaderHandle;
        _boundStagePassEpoch[stageId] = plan.PassEpoch;
        _boundStageResVersion[stageId] = _stageResourcesVersion;
        _boundStageTexEpoch[stageId] = plan.TexEpoch;
        _boundStageTboEpoch[stageId] = plan.TboEpoch;
        _boundStageSampEpoch[stageId] = plan.SampEpoch;
        _boundStageArrMutEpoch[stageId] = plan.ArrMutEpoch;
        if ((plan.DirtyMask & (1u << 2)) != 0u || plan.Set2ArrDigestComputed)
        {
            _boundStageSet2ArrDigest[stageId] = set2ArrDigest;
        }
        if ((plan.DirtyMask & (1u << 3)) != 0u || plan.Set3ArrDigestComputed)
        {
            _boundStageSet3ArrDigest[stageId] = set3ArrDigest;
        }
        if ((plan.DirtyMask & (1u << 2)) != 0u || plan.Set2DigestComputed)
        {
            _boundStageSet2Digest[stageId] = set2Digest;
        }
        if ((plan.DirtyMask & (1u << 3)) != 0u || plan.Set3DigestComputed)
        {
            _boundStageSet3Digest[stageId] = set3Digest;
        }
        if ((plan.StageSetsMask & 0xFF0u) != 0u && (plan.DirtyMask & 0xFF0u) != 0u)
        {
            int stageExtraBase = (int)stageId * 8;
            for (int s = 4; s < 12; s++)
            {
                if ((plan.StageSetsMask & (1u << s)) != 0u && (plan.DirtyMask & (1u << s)) != 0u)
                {
                    _boundStageExtraSetDigest[stageExtraBase + (s - 4)] = ComputeExtraSetDigest(bindings, setOffsets[s], setOffsets[s + 1], isCompute: false, s);
                }
            }
        }
        int stageSetBase = (int)stageId * 12;
        for (int s = 0; s < 12; s++)
        {
            _boundStageSetVersion[stageSetBase + s] = GetSetVersion(isCompute: false, s);
        }
    }

    private unsafe void SubmitGraphicsDraw(
        bool isIndexed,
        uint primitive,
        uint indexType,
        ulong indexBuffer,
        ulong indexOffset,
        uint vertexStart,
        uint count,
        uint instanceCount,
        int baseVertex,
        uint baseInstance)
    {
        if (_program == null || _program.IsCompute)
        {
            _skipDrawNoProg++;
            return;
        }
        Interlocked.Increment(ref _frameDrawCount);
        EnsureRenderThreadActiveTrackingCurrent();
        bool flipVertY = !_viewportFlippedY;
        _program.HintPreferredFlipVertY(flipVertY);
        _program.HintPreferredPointTopology(_topology == PrimitiveTopology.Points);
        _program.MarkUsed(_renderer.CurrentFrame);
        bool classified = false;
        bool strictHold = false;
        bool boundedHoldCandidate = false;
        AsyncHeldReason heldReason = AsyncHeldReason.None;
        void EnsureFramebufferClassified(out bool useBoundedHold, out bool canSkipAsync)
        {
            if (!classified)
            {
                classified = true;
                if (_rasterizerDiscard ||
                    _renderer.CounterPool.HasActiveOcclusionQuery ||
                    IsFullscreenCriticalDraw(count, instanceCount))
                {
                    strictHold = true;
                    boundedHoldCandidate = false;
                    heldReason = AsyncHeldReason.FullscreenOrState;
                }
                else
                {
                    strictHold = ClassifyOffscreenFramebuffer(out boundedHoldCandidate, out heldReason);
                }
            }
            useBoundedHold = !strictHold && boundedHoldCandidate && _frameCriticalHoldBudgetMs > 0.5;
            bool requiresCompletePipeline = strictHold || useBoundedHold;
            canSkipAsync = _program.IsAsyncCompileEnabled && !requiresCompletePipeline;
        }

        if (!_program.IsNativeReady)
        {
            if (_program.IsNativeFailed)
            {
                _skipDrawProgWait++;
                return;
            }
            EnsureFramebufferClassified(out bool useBoundedHold, out bool canSkipAsync);
            if (canSkipAsync)
            {
                // Capture exact live PSO descriptor for single-shot worker completion, and allow
                // a bounded <=2 ms per-frame grace only when this shader is already compiling.
                if (!TryWaitAsyncProgramWithGrace(flipVertY))
                {
                    _currentPassHadSkippedDraw = true;
                    _skipDrawProgWait++;
                    return;
                }
            }
            else if (useBoundedHold && _program.IsAsyncCompileEnabled)
            {
                RecordSkippedDrawPsoHintIfNeeded(flipVertY);
                if (_program.AreDemandWorkersSaturated && !_program.IsCompileInProgress)
                {
                    if (!_program.TryWaitNativeReady(0))
                    {
                        _frameCriticalHoldBudgetMs = 0.0;
                        _currentPassHadSkippedDraw = true;
                        _skipDrawProgWait++;
                        return;
                    }
                }
                else
                {
                    int remMs = Math.Clamp((int)Math.Ceiling(_frameCriticalHoldBudgetMs), 1, 80);
                    RecordAsyncHeld(heldReason, count);
                    if (remMs >= 2)
                    {
                        FlushPendingGpuWorkBeforeBlockingCompile();
                    }
                    long ht0 = Stopwatch.GetTimestamp();
                    bool ok = _program.TryWaitNativeReady(remMs);
                    double hElapsed = (Stopwatch.GetTimestamp() - ht0) * 1000.0 / Stopwatch.Frequency;
                    _frameCriticalHoldBudgetMs = ok
                        ? Math.Max(0.0, _frameCriticalHoldBudgetMs - hElapsed)
                        : 0.0;
                    if (!ok)
                    {
                        _currentPassHadSkippedDraw = true;
                        _skipDrawProgWait++;
                        return;
                    }
                }
            }
            else
            {
                if (_program.IsAsyncCompileEnabled)
                {
                    RecordAsyncHeld(heldReason, count);
                }
                FlushPendingGpuWorkBeforeBlockingCompile();
                if (!_program.EnsureNativeReady(blocking: true))
                {
                    _currentPassHadSkippedDraw = true;
                    _skipDrawProgWait++;
                    return;
                }
            }
        }

        ulong vsHandle = _program.TryGetFastVertexShader(
            _topology,
            flipVertY,
            out RbxMetalShaderBinding[] vsBindings,
            out uint vsSetsMask,
            out uint vsTboSetsMask,
            out int[] vsSetOffsets,
            out uint firstVbSlot,
            out bool vsNeedsSizes);
        if (vsHandle == 0)
        {
            EnsureFramebufferClassified(out bool useBoundedHold, out bool canSkipAsync);
            if (!canSkipAsync && useBoundedHold && _program.IsAsyncCompileEnabled)
            {
                int remMs = _frameCriticalHoldBudgetMs > 0.5
                    ? Math.Clamp((int)Math.Ceiling(_frameCriticalHoldBudgetMs), 1, 80)
                    : 0;
                if (remMs >= 2)
                {
                    FlushPendingGpuWorkBeforeBlockingCompile();
                }
                long vst0 = Stopwatch.GetTimestamp();
                vsHandle = _program.GetVertexShaderForState(
                    _topology,
                    flipVertY,
                    out vsBindings,
                    out vsSetsMask,
                    out vsTboSetsMask,
                    out vsSetOffsets,
                    out firstVbSlot,
                    out vsNeedsSizes,
                    allowBlocking: false,
                    asyncWaitMs: remMs);
                double vsElapsed = (Stopwatch.GetTimestamp() - vst0) * 1000.0 / Stopwatch.Frequency;
                if (vsElapsed > 0.1)
                {
                    _frameCriticalHoldBudgetMs = Math.Max(0.0, _frameCriticalHoldBudgetMs - vsElapsed);
                }
            }
            else
            {
                if (!canSkipAsync)
                {
                    FlushPendingGpuWorkBeforeBlockingCompile();
                }
                vsHandle = _program.GetVertexShaderForState(
                    _topology,
                    flipVertY,
                    out vsBindings,
                    out vsSetsMask,
                    out vsTboSetsMask,
                    out vsSetOffsets,
                    out firstVbSlot,
                    out vsNeedsSizes,
                    allowBlocking: !canSkipAsync,
                    asyncWaitMs: 0);
            }
            if (vsHandle == 0)
            {
                _currentPassHadSkippedDraw = true;
                _skipDrawNoVs++;
                return;
            }
        }

        ulong fsHandle = _program.FragmentShaderHandle;
        RbxMetalShaderBinding[] fsBindings = _program.FragmentBindings;
        uint fsSetsMask = _program.FragmentSetsMask;
        uint fsTboSetsMask = _program.FragmentTboSetsMask;
        int[] fsSetOffsets = _program.FragmentSetOffsets;
        bool fsNeedsSizes = _program.NeedsFragmentBufferSizes;

        fixed (uint* vsSsboSizes = vsNeedsSizes ? _vsSsboSizesScratch : null)
        fixed (uint* fsSsboSizes = fsNeedsSizes ? _fsSsboSizesScratch : null)
        {
        ulong exactPsoOverride = 0;
        MetalProgram.GraphicsPipelineKey exactKeyOverride = default;
        for (int attempt = 0; attempt < 4; attempt++)
        {
            if (_renderPassActive)
            {
                long upEpoch = Volatile.Read(ref _externalUploadEpoch);
                if (upEpoch != _lastCheckedUploadEpoch)
                {
                    _lastCheckedUploadEpoch = upEpoch;
                    if (MetalRhiNative.CmdIsRenderPassActive(_device) == 0u)
                    {
                        MarkRenderPassClosedForRecovery();
                    }
                }
            }
            bool needPso = _stateDirty || !_renderPassActive;
            MetalProgram.GraphicsPipelineKey psoKey = default;
            ulong pso = 0;

            // Resolve the graphics PSO BEFORE opening a Metal render pass so async-skipped first
            // draws never open empty passes / burn m4BarRenQ barriers, and blocking compiles flush
            // pending GPU work before BeginRenderPassInternal (including on memoryless RTs).
            if (needPso)
            {
                if (exactPsoOverride != 0)
                {
                    psoKey = exactKeyOverride;
                    pso = exactPsoOverride;
                    exactPsoOverride = 0;
                }
                else
                {
                    psoKey = BuildCurrentPipelineKeyFast(firstVbSlot, flipVertY);
                    if (!_program.TryGetCachedGraphicsPipeline(in psoKey, out pso))
                    {
                        EnsureFramebufferClassified(out bool useBoundedHold, out bool canSkipAsync);
                        bool psoRunning = _program.IsGraphicsPipelineInProgress(in psoKey);
                        bool allowGraceWait = canSkipAsync && psoRunning && _frameAsyncGraceBudgetMs >= 0.5;
                        bool skipPending = !allowGraceWait &&
                                           (canSkipAsync || (useBoundedHold && _program.AreDemandWorkersSaturated && !psoRunning)) &&
                                           _program.ShouldSkipPendingGraphicsPipeline(in psoKey);
                        if (skipPending)
                        {
                            if (useBoundedHold)
                            {
                                _frameCriticalHoldBudgetMs = 0.0;
                            }
                            _currentPassHadSkippedDraw = true;
                            _skipDrawNoPso++;
                            return;
                        }
                        var desc = BuildCurrentRenderPipelineDesc(firstVbSlot, out _);
                        if (canSkipAsync)
                        {
                            // Synchronous archive_only_fast_lookup (<0.1 ms) runs inside TryGetOrEnqueueGraphicsPipeline;
                            // on miss, allow <=2 ms per-frame grace only if this PSO is already compiling.
                            pso = TryGetOrEnqueueAsyncPsoWithGrace(in desc, in psoKey);
                        }
                        else if (useBoundedHold && _program.IsAsyncCompileEnabled)
                        {
                            if (_program.TryGetArchivedGraphicsPipelineFast(in desc, in psoKey, out pso))
                            {
                            }
                            else if (_program.AreDemandWorkersSaturated && !psoRunning)
                            {
                                pso = _program.TryGetOrEnqueueGraphicsPipeline(in desc, in psoKey, 0);
                                if (pso == 0)
                                {
                                    _frameCriticalHoldBudgetMs = 0.0;
                                }
                            }
                            else
                            {
                                int remMs = _frameCriticalHoldBudgetMs > 0.5
                                    ? Math.Clamp((int)Math.Ceiling(_frameCriticalHoldBudgetMs), 1, 80)
                                    : 0;
                                RecordAsyncHeld(heldReason, count);
                                bool wasRenderPassActive = _renderPassActive;
                                bool flushedBeforePso = remMs >= 2 && attempt < 3 && FlushPendingGpuWorkBeforeBlockingCompile();
                                long pt0 = Stopwatch.GetTimestamp();
                                pso = _program.TryGetOrEnqueueGraphicsPipeline(in desc, in psoKey, remMs);
                                double pElapsedMs = (Stopwatch.GetTimestamp() - pt0) * 1000.0 / Stopwatch.Frequency;
                                if (pso == 0)
                                {
                                    _frameCriticalHoldBudgetMs = 0.0;
                                }
                                else if (pElapsedMs > 0.1)
                                {
                                    _frameCriticalHoldBudgetMs = Math.Max(0.0, _frameCriticalHoldBudgetMs - pElapsedMs);
                                }
                                if (flushedBeforePso && wasRenderPassActive && pso != 0)
                                {
                                    exactKeyOverride = psoKey;
                                    exactPsoOverride = pso;
                                    continue;
                                }
                            }
                        }
                        else
                        {
                            if (!_program.TryGetArchivedGraphicsPipelineFast(in desc, in psoKey, out pso))
                            {
                                if (_program.IsAsyncCompileEnabled)
                                {
                                    RecordAsyncHeld(heldReason, count);
                                }
                                bool wasRenderPassActive = _renderPassActive;
                                bool flushedBeforePso = attempt < 3 && FlushPendingGpuWorkBeforeBlockingCompile();
                                pso = _program.GetOrCreateGraphicsPipeline(in desc, in psoKey);
                                if (flushedBeforePso && wasRenderPassActive)
                                {
                                    if (pso == 0)
                                    {
                                        _currentPassHadSkippedDraw = true;
                                        _skipDrawNoPso++;
                                        return;
                                    }
                                    exactKeyOverride = psoKey;
                                    exactPsoOverride = pso;
                                    continue;
                                }
                            }
                        }
                    }
                }
                if (pso == 0)
                {
                    _currentPassHadSkippedDraw = true;
                    _skipDrawNoPso++;
                    return;
                }
            }

            if (!_renderPassActive)
            {
                BeginRenderPassInternal(allowAttachmentless: true);
                if (!_renderPassActive)
                {
                    _currentPassHadSkippedDraw = true;
                    _skipDrawRpOpen++;
                    return;
                }
            }

            RbxMetalDrawSubmit submit = default;
            uint submitFlags = RbxMetalDrawFlags.DoDraw | (isIndexed ? RbxMetalDrawFlags.Indexed : 0u);
            bool submittedPso = false;
            bool submittedVbs = false;
            bool submittedDs = false;
            bool submittedRaster = false;
            bool submittedBlendCol = false;
            bool submittedViewports = false;
            bool submittedScissors = false;
            int vbBindCount = 0;

            if (needPso)
            {
                submit.Pipeline = pso;
                submitFlags |= RbxMetalDrawFlags.SetPso;
                submittedPso = true;
                if (_vertexBuffersDirty || _boundVbFirstSlot != firstVbSlot)
                {
                    vbBindCount = PackCompactedVertexBuffers(firstVbSlot);
                    if (vbBindCount > 0)
                    {
                        submit.VbCount = (uint)vbBindCount;
                        submitFlags |= RbxMetalDrawFlags.SetVbs;
                    }
                    submittedVbs = true;
                }
            }
            else if (_vertexBuffersDirty || _boundVbFirstSlot != firstVbSlot)
            {
                vbBindCount = PackCompactedVertexBuffers(firstVbSlot);
                if (vbBindCount > 0)
                {
                    submit.VbCount = (uint)vbBindCount;
                    submitFlags |= RbxMetalDrawFlags.SetVbs;
                }
                submittedVbs = true;
            }

            if (_depthStencilDirty)
            {
                submit.DepthStencil = BuildDepthStencilDesc();
                submit.FrontStencilRef = (uint)(_stencilTest.FrontFuncRef & 0xFF);
                submit.BackStencilRef = (uint)(_stencilTest.BackFuncRef & 0xFF);
                submitFlags |= RbxMetalDrawFlags.SetDs;
                submittedDs = true;
            }

            if (_rasterizerDirty)
            {
                submit.CullMode = _cullEnable ? _cullFace switch
                {
                    Face.Front => 1u,
                    Face.Back => 2u,
                    _ => 2u,
                } : 0u;
                submit.FrontFace = _frontFace == FrontFace.Clockwise ? 1u : 0u;
                submit.DepthClipMode = _depthClamp ? 1u : 0u;
                submit.FillMode = _polygonMode == PolygonMode.Line ? 1u : 0u;
                submit.BiasSlope = _biasMask != 0 ? _biasFactor : 0f;
                submit.BiasUnits = _biasMask != 0 ? _biasUnits : 0f;
                submit.BiasClamp = _biasMask != 0 ? _biasClamp : 0f;
                submitFlags |= RbxMetalDrawFlags.SetRaster;
                submittedRaster = true;
            }

            if (_blendColorDirty)
            {
                submit.BlendR = _blendColor.Red;
                submit.BlendG = _blendColor.Green;
                submit.BlendB = _blendColor.Blue;
                submit.BlendA = _blendColor.Alpha;
                submitFlags |= RbxMetalDrawFlags.SetBlendCol;
                submittedBlendCol = true;
            }

            if (_viewportsDirty)
            {
                submit.ViewportCount = (uint)Math.Max(1, _viewportCount);
                submitFlags |= RbxMetalDrawFlags.SetViewports;
                submittedViewports = true;
            }

            if (_scissorsDirty)
            {
                submit.ScissorCount = (uint)Math.Max(1, _scissorCount);
                submitFlags |= RbxMetalDrawFlags.SetScissors;
                submittedScissors = true;
            }

            PrepareStageBatchForSubmit(
                ShaderStage.Vertex,
                vsHandle,
                vsBindings,
                vsSetsMask,
                vsTboSetsMask,
                vsSetOffsets,
                vsNeedsSizes,
                ref _vsStageBatchItems,
                vsSsboSizes,
                out StageBindPlan vsPlan);
            if (vsPlan.NeedsNativeBind)
            {
                submit.VsShader = vsHandle;
                submit.VsDirtyMask = vsPlan.DirtyMask;
                submit.VsItemCount = (uint)vsPlan.ItemCount;
                submit.VsBufferSizeCount = vsPlan.MaxSsboIndex;
                submitFlags |= RbxMetalDrawFlags.BindVs;
            }

            PrepareStageBatchForSubmit(
                ShaderStage.Fragment,
                fsHandle,
                fsBindings,
                fsSetsMask,
                fsTboSetsMask,
                fsSetOffsets,
                fsNeedsSizes,
                ref _fsStageBatchItems,
                fsSsboSizes,
                out StageBindPlan fsPlan);
            if (fsPlan.NeedsNativeBind)
            {
                submit.FsShader = fsHandle;
                submit.FsDirtyMask = fsPlan.DirtyMask;
                submit.FsItemCount = (uint)fsPlan.ItemCount;
                submit.FsBufferSizeCount = fsPlan.MaxSsboIndex;
                submitFlags |= RbxMetalDrawFlags.BindFs;
            }

            if (isIndexed && indexBuffer != 0)
            {
                TrackActiveBufferOnRt(indexBuffer);
            }

            submit.Flags = submitFlags;
            submit.PrimitiveType = primitive;
            submit.IndexType = indexType;
            submit.IndexBuffer = indexBuffer;
            submit.IndexOffset = indexOffset;
            submit.VertexOrIndexStart = vertexStart;
            submit.Count = count;
            submit.InstanceCount = instanceCount;
            submit.BaseVertex = baseVertex;
            submit.BaseInstance = baseInstance;

            int status;
            uint stageFlags;
            fixed (RbxMetalVbBind* vbPtr = _vbBatchScratch)
            fixed (RbxMetalViewport* vpPtr = _viewports)
            fixed (RbxMetalScissor* scPtr = _scissors)
            fixed (RbxMetalStageArgItem* vsItemsPtr = _vsStageBatchItems)
            fixed (RbxMetalStageArgItem* fsItemsPtr = _fsStageBatchItems)
            {
                if (vbBindCount > 0) submit.VbBinds = vbPtr;
                if (submittedViewports) submit.Viewports = vpPtr;
                if (submittedScissors) submit.Scissors = scPtr;
                if (vsPlan.NeedsNativeBind)
                {
                    submit.VsItems = vsPlan.ItemCount > 0 ? vsItemsPtr : null;
                    submit.VsBufferSizes = vsPlan.MaxSsboIndex > 0 ? vsSsboSizes : null;
                }
                if (fsPlan.NeedsNativeBind)
                {
                    submit.FsItems = fsPlan.ItemCount > 0 ? fsItemsPtr : null;
                    submit.FsBufferSizes = fsPlan.MaxSsboIndex > 0 ? fsSsboSizes : null;
                }
                status = MetalRhiNative.CmdSubmitGraphicsDraw(_device, ref submit, out stageFlags);
            }

            bool rpActiveAfter = (stageFlags & 1u) != 0u;
            bool psoFailed = (stageFlags & 2u) != 0u;
            if (status == (int)RbxMetalStatus.Ok && rpActiveAfter)
            {
                if (submittedPso) _stateDirty = false;
                if (submittedVbs)
                {
                    _vertexBuffersDirty = false;
                    _boundVbFirstSlot = firstVbSlot;
                }
                if (submittedDs) _depthStencilDirty = false;
                if (submittedRaster) _rasterizerDirty = false;
                if (submittedBlendCol) _blendColorDirty = false;
                if (submittedViewports) _viewportsDirty = false;
                if (submittedScissors) _scissorsDirty = false;
                if ((stageFlags & 4u) != 0u) CommitStageBindPlan(in vsPlan, vsBindings, vsSetOffsets);
                if ((stageFlags & 8u) != 0u) CommitStageBindPlan(in fsPlan, fsBindings, fsSetOffsets);
                NoteFullscreenOpaqueOverwriteIfApplicable(count, instanceCount);
                _currentPassHadDraw = true;
                NoteDrawSubmitted();
                return;
            }

            if (psoFailed)
            {
                if (_program.IsDisposed)
                {
                    _skipDrawSetPso++;
                    return;
                }
                if ((status == (int)RbxMetalStatus.ErrInvalidArg || status == (int)RbxMetalStatus.ErrPipeline) && attempt < 3)
                {
                    if (!rpActiveAfter)
                    {
                        MarkRenderPassClosedForRecovery();
                        continue;
                    }
                    _program.InvalidatePipelineHandle(in psoKey, pso);
                    if (status == (int)RbxMetalStatus.ErrPipeline)
                    {
                        var exactDesc = BuildCurrentRenderPipelineDesc(firstVbSlot, out _);
                        exactKeyOverride = MetalProgram.BuildKeyFromDesc(in exactDesc, _topology, flipVertY, isMetal4: false);
                        exactPsoOverride = _program.GetOrCreateGraphicsPipeline(in exactDesc, in exactKeyOverride);
                    }
                    _stateDirty = true;
                    continue;
                }
                if (Interlocked.Increment(ref _psoMismatchWarnCount) <= 16)
                {
                    Logger.Warning?.Print(
                        LogClass.Gpu,
                        $"Metal CmdSubmitGraphicsDraw rejected PSO (status={status}, samples={psoKey.SampleCount}, depth={psoKey.DepthFormat}, stencil={psoKey.StencilFormat}, colors={psoKey.ColorCount}).");
                }
                _skipDrawSetPso++;
                return;
            }

            if (status == (int)RbxMetalStatus.ErrPipeline || !rpActiveAfter)
            {
                MarkRenderPassClosedForRecovery();
                continue;
            }
            return;
        }
        }
        _currentPassHadSkippedDraw = true;
        _skipDrawRpRetry++;
    }

    private void MarkRenderPassClosedForRecovery()
    {
        Volatile.Write(ref _urgentFlushOnPassEnd, 0);
        _renderPassActive = false;
        _stateDirty = true;
        _vertexBuffersDirty = true;
        _boundVbFirstSlot = uint.MaxValue;
        _depthStencilDirty = true;
        _rasterizerDirty = true;
        _viewportsDirty = true;
        _scissorsDirty = true;
        _blendColorDirty = true;
    }

    private bool PrepareGraphicsDraw(out uint firstVbSlot)
    {
        firstVbSlot = 0;
        if (_program == null || _program.IsCompute)
        {
            _skipDrawNoProg++;
            return false;
        }
        EnsureRenderThreadActiveTrackingCurrent();
        bool flipVertY = !_viewportFlippedY;
        _program.HintPreferredFlipVertY(flipVertY);
        _program.HintPreferredPointTopology(_topology == PrimitiveTopology.Points);
        _program.MarkUsed(_renderer.CurrentFrame);
        bool classified = false;
        bool strictHold = false;
        bool boundedHoldCandidate = false;
        AsyncHeldReason heldReason = AsyncHeldReason.None;
        void EnsureFramebufferClassified(out bool useBoundedHold, out bool canSkipAsync)
        {
            if (!classified)
            {
                classified = true;
                if (_rasterizerDiscard || _renderer.CounterPool.HasActiveOcclusionQuery)
                {
                    strictHold = true;
                    boundedHoldCandidate = false;
                    heldReason = AsyncHeldReason.FullscreenOrState;
                }
                else
                {
                    strictHold = ClassifyOffscreenFramebuffer(out boundedHoldCandidate, out heldReason);
                }
            }
            useBoundedHold = !strictHold && boundedHoldCandidate && _frameCriticalHoldBudgetMs > 0.5;
            bool requiresCompletePipeline = strictHold || useBoundedHold;
            canSkipAsync = _program.IsAsyncCompileEnabled && !requiresCompletePipeline;
        }

        if (!_program.IsNativeReady)
        {
            if (_program.IsNativeFailed)
            {
                _skipDrawProgWait++;
                return false;
            }
            EnsureFramebufferClassified(out bool useBoundedHold, out bool canSkipAsync);
            if (canSkipAsync)
            {
                if (!TryWaitAsyncProgramWithGrace(flipVertY))
                {
                    _currentPassHadSkippedDraw = true;
                    _skipDrawProgWait++;
                    return false;
                }
            }
            else if (useBoundedHold && _program.IsAsyncCompileEnabled)
            {
                RecordSkippedDrawPsoHintIfNeeded(flipVertY);
                if (_program.AreDemandWorkersSaturated && !_program.IsCompileInProgress)
                {
                    if (!_program.TryWaitNativeReady(0))
                    {
                        _frameCriticalHoldBudgetMs = 0.0;
                        _currentPassHadSkippedDraw = true;
                        _skipDrawProgWait++;
                        return false;
                    }
                }
                else
                {
                    int remMs = Math.Clamp((int)Math.Ceiling(_frameCriticalHoldBudgetMs), 1, 80);
                    RecordAsyncHeld(heldReason);
                    if (remMs >= 2)
                    {
                        FlushPendingGpuWorkBeforeBlockingCompile();
                    }
                    long ht0 = Stopwatch.GetTimestamp();
                    bool ok = _program.TryWaitNativeReady(remMs);
                    double hElapsed = (Stopwatch.GetTimestamp() - ht0) * 1000.0 / Stopwatch.Frequency;
                    _frameCriticalHoldBudgetMs = ok
                        ? Math.Max(0.0, _frameCriticalHoldBudgetMs - hElapsed)
                        : 0.0;
                    if (!ok)
                    {
                        _currentPassHadSkippedDraw = true;
                        _skipDrawProgWait++;
                        return false;
                    }
                }
            }
            else
            {
                if (_program.IsAsyncCompileEnabled)
                {
                    RecordAsyncHeld(heldReason);
                }
                FlushPendingGpuWorkBeforeBlockingCompile();
                if (!_program.EnsureNativeReady(blocking: true))
                {
                    _currentPassHadSkippedDraw = true;
                    _skipDrawProgWait++;
                    return false;
                }
            }
        }

        ulong vsHandle = _program.TryGetFastVertexShader(
            _topology,
            flipVertY,
            out RbxMetalShaderBinding[] vsBindings,
            out uint vsSetsMask,
            out uint vsTboSetsMask,
            out int[] vsSetOffsets,
            out firstVbSlot,
            out bool vsNeedsSizes);
        if (vsHandle == 0)
        {
            EnsureFramebufferClassified(out bool useBoundedHold, out bool canSkipAsync);
            if (!canSkipAsync && useBoundedHold && _program.IsAsyncCompileEnabled)
            {
                int remMs = _frameCriticalHoldBudgetMs > 0.5
                    ? Math.Clamp((int)Math.Ceiling(_frameCriticalHoldBudgetMs), 1, 80)
                    : 0;
                if (remMs >= 2)
                {
                    FlushPendingGpuWorkBeforeBlockingCompile();
                }
                long vst0 = Stopwatch.GetTimestamp();
                vsHandle = _program.GetVertexShaderForState(
                    _topology,
                    flipVertY,
                    out vsBindings,
                    out vsSetsMask,
                    out vsTboSetsMask,
                    out vsSetOffsets,
                    out firstVbSlot,
                    out vsNeedsSizes,
                    allowBlocking: false,
                    asyncWaitMs: remMs);
                double vsElapsed = (Stopwatch.GetTimestamp() - vst0) * 1000.0 / Stopwatch.Frequency;
                if (vsElapsed > 0.1)
                {
                    _frameCriticalHoldBudgetMs = Math.Max(0.0, _frameCriticalHoldBudgetMs - vsElapsed);
                }
            }
            else
            {
                if (!canSkipAsync)
                {
                    FlushPendingGpuWorkBeforeBlockingCompile();
                }
                vsHandle = _program.GetVertexShaderForState(
                    _topology,
                    flipVertY,
                    out vsBindings,
                    out vsSetsMask,
                    out vsTboSetsMask,
                    out vsSetOffsets,
                    out firstVbSlot,
                    out vsNeedsSizes,
                    allowBlocking: !canSkipAsync,
                    asyncWaitMs: 0);
            }
            if (vsHandle == 0)
            {
                _currentPassHadSkippedDraw = true;
                _skipDrawNoVs++;
                return false;
            }
        }

        ulong exactPsoOverride = 0;
        MetalProgram.GraphicsPipelineKey exactKeyOverride = default;
        for (int attempt = 0; attempt < 4; attempt++)
        {
            if (_renderPassActive)
            {
                long upEpoch = Volatile.Read(ref _externalUploadEpoch);
                if (upEpoch != _lastCheckedUploadEpoch)
                {
                    _lastCheckedUploadEpoch = upEpoch;
                    if (MetalRhiNative.CmdIsRenderPassActive(_device) == 0u)
                    {
                        MarkRenderPassClosedForRecovery();
                    }
                }
            }
            bool needPso = _stateDirty || !_renderPassActive;
            MetalProgram.GraphicsPipelineKey key = default;
            ulong pso = 0;

            if (needPso)
            {
                if (exactPsoOverride != 0)
                {
                    key = exactKeyOverride;
                    pso = exactPsoOverride;
                    exactPsoOverride = 0;
                }
                else
                {
                    key = BuildCurrentPipelineKeyFast(firstVbSlot, flipVertY);
                    if (!_program.TryGetCachedGraphicsPipeline(in key, out pso))
                    {
                        EnsureFramebufferClassified(out bool useBoundedHold, out bool canSkipAsync);
                        bool psoRunning = _program.IsGraphicsPipelineInProgress(in key);
                        bool allowGraceWait = canSkipAsync && psoRunning && _frameAsyncGraceBudgetMs >= 0.5;
                        bool skipPending = !allowGraceWait &&
                                           (canSkipAsync || (useBoundedHold && _program.AreDemandWorkersSaturated && !psoRunning)) &&
                                           _program.ShouldSkipPendingGraphicsPipeline(in key);
                        if (skipPending)
                        {
                            if (useBoundedHold)
                            {
                                _frameCriticalHoldBudgetMs = 0.0;
                            }
                            _currentPassHadSkippedDraw = true;
                            _skipDrawNoPso++;
                            return false;
                        }
                        var desc = BuildCurrentRenderPipelineDesc(firstVbSlot, out _);
                        if (canSkipAsync)
                        {
                            pso = TryGetOrEnqueueAsyncPsoWithGrace(in desc, in key);
                        }
                        else if (useBoundedHold && _program.IsAsyncCompileEnabled)
                        {
                            if (_program.TryGetArchivedGraphicsPipelineFast(in desc, in key, out pso))
                            {
                            }
                            else if (_program.AreDemandWorkersSaturated && !psoRunning)
                            {
                                pso = _program.TryGetOrEnqueueGraphicsPipeline(in desc, in key, 0);
                                if (pso == 0)
                                {
                                    _frameCriticalHoldBudgetMs = 0.0;
                                }
                            }
                            else
                            {
                                int remMs = _frameCriticalHoldBudgetMs > 0.5
                                    ? Math.Clamp((int)Math.Ceiling(_frameCriticalHoldBudgetMs), 1, 80)
                                    : 0;
                                RecordAsyncHeld(heldReason);
                                bool wasRenderPassActive = _renderPassActive;
                                bool flushedBeforePso = remMs >= 2 && attempt < 3 && FlushPendingGpuWorkBeforeBlockingCompile();
                                long pt0 = Stopwatch.GetTimestamp();
                                pso = _program.TryGetOrEnqueueGraphicsPipeline(in desc, in key, remMs);
                                double pElapsedMs = (Stopwatch.GetTimestamp() - pt0) * 1000.0 / Stopwatch.Frequency;
                                if (pso == 0)
                                {
                                    _frameCriticalHoldBudgetMs = 0.0;
                                }
                                else if (pElapsedMs > 0.1)
                                {
                                    _frameCriticalHoldBudgetMs = Math.Max(0.0, _frameCriticalHoldBudgetMs - pElapsedMs);
                                }
                                if (flushedBeforePso && wasRenderPassActive && pso != 0)
                                {
                                    exactKeyOverride = key;
                                    exactPsoOverride = pso;
                                    continue;
                                }
                            }
                        }
                        else
                        {
                            if (!_program.TryGetArchivedGraphicsPipelineFast(in desc, in key, out pso))
                            {
                                if (_program.IsAsyncCompileEnabled)
                                {
                                    RecordAsyncHeld(heldReason);
                                }
                                bool wasRenderPassActive = _renderPassActive;
                                bool flushedBeforePso = attempt < 3 && FlushPendingGpuWorkBeforeBlockingCompile();
                                pso = _program.GetOrCreateGraphicsPipeline(in desc, in key);
                                if (flushedBeforePso && wasRenderPassActive)
                                {
                                    if (pso == 0)
                                    {
                                        _currentPassHadSkippedDraw = true;
                                        _skipDrawNoPso++;
                                        return false;
                                    }
                                    exactKeyOverride = key;
                                    exactPsoOverride = pso;
                                    continue;
                                }
                            }
                        }
                    }
                }
                if (pso == 0)
                {
                    _currentPassHadSkippedDraw = true;
                    _skipDrawNoPso++;
                    return false;
                }
            }

            if (!_renderPassActive)
            {
                BeginRenderPassInternal(allowAttachmentless: true);
                if (!_renderPassActive)
                {
                    _currentPassHadSkippedDraw = true;
                    _skipDrawRpOpen++;
                    return false;
                }
            }

            if (needPso)
            {
                int setSt = MetalRhiNative.CmdSetRenderPipeline(_device, pso);
                if (setSt != (int)RbxMetalStatus.Ok)
                {
                    if (_program.IsDisposed)
                    {
                        _skipDrawSetPso++;
                        return false;
                    }
                    if ((setSt == (int)RbxMetalStatus.ErrInvalidArg || setSt == (int)RbxMetalStatus.ErrPipeline) && attempt < 3)
                    {
                        if (MetalRhiNative.CmdIsRenderPassActive(_device) == 0u)
                        {
                            MarkRenderPassClosedForRecovery();
                            continue;
                        }

                        _program.InvalidatePipelineHandle(in key, pso);
                        if (setSt == (int)RbxMetalStatus.ErrPipeline)
                        {
                            var exactDesc = BuildCurrentRenderPipelineDesc(firstVbSlot, out _);
                            exactKeyOverride = MetalProgram.BuildKeyFromDesc(in exactDesc, _topology, flipVertY, isMetal4: false);
                            exactPsoOverride = _program.GetOrCreateGraphicsPipeline(in exactDesc, in exactKeyOverride);
                        }
                        _stateDirty = true;
                        continue;
                    }
                    if (Interlocked.Increment(ref _psoMismatchWarnCount) <= 16)
                    {
                        Logger.Warning?.Print(
                            LogClass.Gpu,
                            $"Metal CmdSetRenderPipeline rejected draw (status={setSt}, samples={key.SampleCount}, depth={key.DepthFormat}, stencil={key.StencilFormat}, colors={key.ColorCount}).");
                    }
                    _skipDrawSetPso++;
                    return false;
                }
                if (_vertexBuffersDirty || _boundVbFirstSlot != firstVbSlot)
                {
                    int vbBindCount = PackCompactedVertexBuffers(firstVbSlot);
                    if (vbBindCount > 0)
                    {
                        int vbStatus;
                        unsafe
                        {
                            fixed (RbxMetalVbBind* vbPtr = _vbBatchScratch)
                            {
                                vbStatus = MetalRhiNative.CmdBindVertexBuffersBatch(_device, vbPtr, (uint)vbBindCount);
                            }
                        }
                        if (vbStatus == (int)RbxMetalStatus.ErrPipeline)
                        {
                            MarkRenderPassClosedForRecovery();
                            continue;
                        }
                    }
                    _vertexBuffersDirty = false;
                    _boundVbFirstSlot = firstVbSlot;
                }
                _stateDirty = false;
            }
            else if (_vertexBuffersDirty || _boundVbFirstSlot != firstVbSlot)
            {
                if (BindCompactedVertexBuffers(firstVbSlot) == (int)RbxMetalStatus.ErrPipeline)
                {
                    MarkRenderPassClosedForRecovery();
                    continue;
                }
                _vertexBuffersDirty = false;
                _boundVbFirstSlot = firstVbSlot;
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

            BindStageResources(ShaderStage.Vertex, vsHandle, vsBindings, vsSetsMask, vsTboSetsMask, vsSetOffsets, vsNeedsSizes, out bool vsRpActive);
            bool fsRpActive = false;
            if (vsRpActive)
            {
                BindStageResources(ShaderStage.Fragment, _program.FragmentShaderHandle, _program.FragmentBindings, _program.FragmentSetsMask, _program.FragmentTboSetsMask, _program.FragmentSetOffsets, _program.NeedsFragmentBufferSizes, out fsRpActive);
            }

            if (vsRpActive && fsRpActive)
            {
                _currentPassHadDraw = true;
                return true;
            }

            MarkRenderPassClosedForRecovery();
        }
        _currentPassHadSkippedDraw = true;
        _skipDrawRpRetry++;
        return false;
    }

    private static ulong GetTextureHandle(ITexture tex)
    {
        if (tex is MetalTexture mt) return mt.NativeHandle;
        if (tex is MetalTextureBuffer mtb)
        {
            mtb.EnsureNativeBufferViewSynced();
            return mtb.NativeHandle;
        }
        return 0ul;
    }

    private ulong ComputeDirectSetArrayDigest(RbxMetalShaderBinding[] bindings, int start, int end, bool isCompute, uint targetSet)
    {
        ulong digest = 0x9E3779B97F4A7C15ul ^ targetSet;
        if (targetSet == 3u)
        {
            var imgArrSlots = isCompute ? _computeImageArrays : _imageArrays;
            var bufImgArrSlots = isCompute ? _computeBufferImageArrays : _bufferImageArrays;
            for (int i = start; i < end; i++)
            {
                ref readonly RbxMetalShaderBinding b = ref bindings[i];
                var kind = (RbxMetalBindingKind)b.Kind;
                if (kind is not (RbxMetalBindingKind.Texture or RbxMetalBindingKind.BufferTexture or RbxMetalBindingKind.Image))
                {
                    continue;
                }
                uint count = Math.Max(1u, b.ArraySize);
                var slots = kind == RbxMetalBindingKind.BufferTexture ? bufImgArrSlots : imgArrSlots;
                MetalImageArray imgArr = b.Binding < MaxImageSlots ? slots[b.Binding] : null;
                if (imgArr != null && count == 1u && imgArr.Length != 1) imgArr = null;
                long mv = imgArr != null ? imgArr.MutationVersion : -1;
                digest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (digest << 6) + (digest >> 2);
            }
            return digest;
        }

        var texArrSlots = isCompute ? _computeTextureArrays : _textureArrays;
        var bufTexArrSlots = isCompute ? _computeBufferTextureArrays : _bufferTextureArrays;
        for (int i = start; i < end; i++)
        {
            ref readonly RbxMetalShaderBinding b = ref bindings[i];
            var kind = (RbxMetalBindingKind)b.Kind;
            if (kind is not (RbxMetalBindingKind.Texture or RbxMetalBindingKind.BufferTexture or RbxMetalBindingKind.Sampler or RbxMetalBindingKind.SampledImage))
            {
                continue;
            }
            uint count = Math.Max(1u, b.ArraySize);
            var slots = kind == RbxMetalBindingKind.BufferTexture ? bufTexArrSlots : texArrSlots;
            MetalTextureArray texArr = b.Binding < MaxTextureSlots ? slots[b.Binding] : null;
            if (texArr != null && count == 1u && texArr.Length != 1) texArr = null;
            long mv = texArr != null ? texArr.MutationVersion : -1;
            digest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (digest << 6) + (digest >> 2);
        }
        return digest;
    }

    private ulong ComputeExtraSetDigest(RbxMetalShaderBinding[] bindings, int start, int end, bool isCompute, int setIdx)
    {
        int extraIdx = setIdx - 4;
        if ((uint)extraIdx >= 8u) return 0ul;
        var sepTexSlots = isCompute ? _computeSeparateTextureArrays : _separateTextureArrays;
        var sepImgSlots = isCompute ? _computeSeparateImageArrays : _separateImageArrays;
        MetalTextureArray sepTex = sepTexSlots[extraIdx];
        MetalImageArray sepImg = sepImgSlots[extraIdx];
        ulong digest = 0x9E3779B97F4A7C15ul ^ (uint)setIdx;
        for (int i = start; i < end; i++)
        {
            ref readonly RbxMetalShaderBinding b = ref bindings[i];
            if ((RbxMetalBindingKind)b.Kind != RbxMetalBindingKind.ArgBuffer) continue;
            long mv = b.Binding == 4u
                ? (sepImg != null ? sepImg.MutationVersion : (sepTex != null ? sepTex.MutationVersion : -1L))
                : (sepTex != null ? sepTex.MutationVersion : (sepImg != null ? sepImg.MutationVersion : -1L));
            digest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (digest << 6) + (digest >> 2);
        }
        return digest;
    }

    private void EnsureStageBatchCapacity(int needed)
    {
        if (_stageBatchItems.Length < needed)
        {
            int next = _stageBatchItems.Length;
            while (next < needed) next *= 2;
            _stageBatchItems = new RbxMetalStageArgItem[next];
        }
    }

    private long GetSetVersion(bool isCompute, int setIdx) => setIdx switch
    {
        0 => _uboVersion,
        1 => _ssboVersion,
        2 => isCompute ? _cmpTexVersion : _gfxTexVersion,
        3 => isCompute ? _cmpImgVersion : _gfxImgVersion,
        >= 4 and < 12 => (isCompute ? _cmpExtraSetVersion : _gfxExtraSetVersion)[setIdx - 4],
        _ => 0L,
    };

    private bool HasExtraSetChangedOrPendingFlush(RbxMetalShaderBinding[] bindings, int start, int end, bool isCompute, int setIdx, ulong boundDigest)
    {
        int extraIdx = setIdx - 4;
        if ((uint)extraIdx >= 8u) return false;
        var sepTexSlots = isCompute ? _computeSeparateTextureArrays : _separateTextureArrays;
        var sepImgSlots = isCompute ? _computeSeparateImageArrays : _separateImageArrays;
        MetalTextureArray sepTex = sepTexSlots[extraIdx];
        MetalImageArray sepImg = sepImgSlots[extraIdx];
        ulong digest = 0x9E3779B97F4A7C15ul ^ (uint)setIdx;
        for (int i = start; i < end; i++)
        {
            ref readonly RbxMetalShaderBinding b = ref bindings[i];
            if ((RbxMetalBindingKind)b.Kind != RbxMetalBindingKind.ArgBuffer) continue;
            long mv;
            if (b.Binding == 4u)
            {
                if (sepImg != null) { if (sepImg.NeedsFlush) return true; mv = sepImg.MutationVersion; }
                else if (sepTex != null) { if (sepTex.NeedsFlush) return true; mv = sepTex.MutationVersion; }
                else mv = -1L;
            }
            else
            {
                if (sepTex != null) { if (sepTex.NeedsFlush) return true; mv = sepTex.MutationVersion; }
                else if (sepImg != null) { if (sepImg.NeedsFlush) return true; mv = sepImg.MutationVersion; }
                else mv = -1L;
            }
            digest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (digest << 6) + (digest >> 2);
        }
        return digest != boundDigest;
    }

    private static bool HasUsedSlotChanged(
        RbxMetalShaderBinding[] bindings,
        int start,
        int end,
        long[] slotVersions,
        int maxSlots,
        long boundVersion)
    {
        for (int i = start; i < end; i++)
        {
            ref readonly RbxMetalShaderBinding b = ref bindings[i];
            uint count = Math.Max(1u, b.ArraySize);
            uint slotStart = b.Binding;
            if (slotStart >= (uint)maxSlots || slotStart + count > (uint)maxSlots)
            {
                return true;
            }
            for (uint k = 0; k < count; k++)
            {
                if (slotVersions[slotStart + k] > boundVersion)
                {
                    return true;
                }
            }
        }
        return false;
    }

    private ulong ComputeDirectSetHandleDigest(RbxMetalShaderBinding[] bindings, int start, int end, bool isCompute, uint targetSet)
    {
        ulong digest = 0x517CC1B727220A95ul ^ targetSet;
        if (targetSet == 3u)
        {
            var imgArrSlots = isCompute ? _computeImageArrays : _imageArrays;
            var bufImgArrSlots = isCompute ? _computeBufferImageArrays : _bufferImageArrays;
            var imgSlots = isCompute ? _computeImages : _images;
            var bufImgSlots = isCompute ? _computeBufferImages : _bufferImages;
            for (int i = start; i < end; i++)
            {
                ref readonly RbxMetalShaderBinding b = ref bindings[i];
                var kind = (RbxMetalBindingKind)b.Kind;
                if (kind is not (RbxMetalBindingKind.Texture or RbxMetalBindingKind.BufferTexture or RbxMetalBindingKind.Image))
                {
                    continue;
                }
                uint count = Math.Max(1u, b.ArraySize);
                bool isBufTex = kind == RbxMetalBindingKind.BufferTexture;
                MetalImageArray imgArr = b.Binding < MaxImageSlots ? (isBufTex ? bufImgArrSlots : imgArrSlots)[b.Binding] : null;
                if (imgArr != null && count == 1u && imgArr.Length != 1) imgArr = null;
                for (uint k = 0; k < count; k++)
                {
                    ulong h = imgArr != null
                        ? imgArr.GetTextureHandle((int)k)
                        : ((b.Binding + k) < MaxImageSlots ? GetTextureHandle(isBufTex ? bufImgSlots[b.Binding + k] : imgSlots[b.Binding + k]) : 0ul);
                    digest ^= h + 0x9E3779B97F4A7C15ul + (digest << 6) + (digest >> 2);
                }
            }
            return digest;
        }

        var texArrSlots = isCompute ? _computeTextureArrays : _textureArrays;
        var bufTexArrSlots = isCompute ? _computeBufferTextureArrays : _bufferTextureArrays;
        var texSlots = isCompute ? _computeTextures : _textures;
        var bufTexSlots = isCompute ? _computeBufferTextures : _bufferTextures;
        for (int i = start; i < end; i++)
        {
            ref readonly RbxMetalShaderBinding b = ref bindings[i];
            var kind = (RbxMetalBindingKind)b.Kind;
            uint count = Math.Max(1u, b.ArraySize);
            if (kind == RbxMetalBindingKind.BufferTexture)
            {
                MetalTextureArray bufArr = b.Binding < MaxTextureSlots ? bufTexArrSlots[b.Binding] : null;
                if (bufArr != null && count == 1u && bufArr.Length != 1) bufArr = null;
                for (uint k = 0; k < count; k++)
                {
                    ulong h = bufArr != null
                        ? bufArr.GetTextureHandle((int)k)
                        : ((b.Binding + k) < MaxTextureSlots ? GetTextureHandle(bufTexSlots[b.Binding + k]) : 0ul);
                    digest ^= h + 0x9E3779B97F4A7C15ul + (digest << 6) + (digest >> 2);
                }
                continue;
            }
            MetalTextureArray texArr = b.Binding < MaxTextureSlots ? texArrSlots[b.Binding] : null;
            if (texArr != null && count == 1u && texArr.Length != 1) texArr = null;
            if (kind == RbxMetalBindingKind.Texture)
            {
                for (uint k = 0; k < count; k++)
                {
                    ulong h = texArr != null
                        ? texArr.GetTextureHandle((int)k)
                        : ((b.Binding + k) < MaxTextureSlots ? GetTextureHandle(texSlots[b.Binding + k].Texture) : 0ul);
                    digest ^= h + 0x9E3779B97F4A7C15ul + (digest << 6) + (digest >> 2);
                }
            }
            else if (kind == RbxMetalBindingKind.Sampler)
            {
                for (uint k = 0; k < count; k++)
                {
                    ulong sh = texArr != null
                        ? texArr.GetSamplerHandle((int)k)
                        : ((b.Binding + k) < MaxTextureSlots ? texSlots[b.Binding + k].Sampler?.NativeHandle ?? 0ul : 0ul);
                    digest ^= sh + 0x9E3779B97F4A7C15ul + (digest << 6) + (digest >> 2);
                }
            }
            else if (kind == RbxMetalBindingKind.SampledImage)
            {
                for (uint k = 0; k < count; k++)
                {
                    ulong th;
                    ulong sh;
                    if (texArr != null)
                    {
                        th = texArr.GetTextureHandle((int)k);
                        sh = texArr.GetSamplerHandle((int)k);
                    }
                    else if ((b.Binding + k) < MaxTextureSlots)
                    {
                        var entry = texSlots[b.Binding + k];
                        th = GetTextureHandle(entry.Texture);
                        sh = entry.Sampler?.NativeHandle ?? 0ul;
                    }
                    else
                    {
                        th = 0ul;
                        sh = 0ul;
                    }
                    digest ^= th + 0x9E3779B97F4A7C15ul + (digest << 6) + (digest >> 2);
                    if (b.MslSecondarySlot != uint.MaxValue)
                    {
                        digest ^= sh + 0x9E3779B97F4A7C15ul + (digest << 6) + (digest >> 2);
                    }
                }
            }
        }
        return digest;
    }

    private unsafe void BindStageResources(ShaderStage stage, ulong shaderHandle, RbxMetalShaderBinding[] bindings, uint stageSetsMask, uint tboSetsMask, int[] setOffsets, bool pushBufferSizes, out bool renderPassActive)
    {
        bool isCompute = stage == ShaderStage.Compute;
        if (shaderHandle == 0ul || bindings == null || bindings.Length == 0 || stageSetsMask == 0u)
        {
            renderPassActive = isCompute || _renderPassActive;
            return;
        }
        EnsureRenderThreadActiveTrackingCurrent();
        uint stageId = stage switch
        {
            ShaderStage.Vertex => (uint)RbxMetalShaderStage.Vertex,
            ShaderStage.Fragment => (uint)RbxMetalShaderStage.Fragment,
            _ => (uint)RbxMetalShaderStage.Compute,
        };

        bool cacheEligible = isCompute || _renderPassActive;
        long passEpoch = 0;
        long texEpoch = 0;
        long tboEpoch = 0;
        long sampEpoch = 0;
        long arrMutEpoch = 0;
        ulong set2ArrDigest = _boundStageSet2ArrDigest[stageId];
        ulong set3ArrDigest = _boundStageSet3ArrDigest[stageId];
        bool set2ArrDigestComputed = false;
        bool set3ArrDigestComputed = false;
        ulong set2Digest = _boundStageSet2Digest[stageId];
        ulong set3Digest = _boundStageSet3Digest[stageId];
        bool set2DigestComputed = false;
        bool set3DigestComputed = false;
        uint dirtyMask = 0xFFFu;
        int stageSetBase = (int)stageId * 12;
        int stageExtraBase = (int)stageId * 8;

        if (cacheEligible)
        {
            passEpoch = isCompute ? Volatile.Read(ref _computePassEpoch) : Volatile.Read(ref _renderPassEpoch);
            texEpoch = MetalResourceEpoch.TextureEpoch;
            tboEpoch = MetalResourceEpoch.TextureBufferEpoch;
            sampEpoch = MetalResourceEpoch.SamplerEpoch;
            arrMutEpoch = MetalResourceEpoch.ResourceArrayMutationEpoch;
            if (_boundStageShader[stageId] == shaderHandle &&
                _boundStagePassEpoch[stageId] == passEpoch)
            {
                bool usesTexOrExtraSets = (stageSetsMask & 0xFFCu) != 0u;
                bool usesTbo = tboSetsMask != 0u;
                bool arrMutUnchanged = _boundStageArrMutEpoch[stageId] == arrMutEpoch &&
                                       _boundStageResVersion[stageId] == _stageResourcesVersion;
                if (arrMutUnchanged &&
                    (!usesTexOrExtraSets ||
                     (_boundStageTexEpoch[stageId] == texEpoch &&
                      (!usesTbo || _boundStageTboEpoch[stageId] == tboEpoch) &&
                      _boundStageSampEpoch[stageId] == sampEpoch)))
                {
                    renderPassActive = isCompute || _renderPassActive;
                    return;
                }

                long curTexVersion = isCompute ? _cmpTexVersion : _gfxTexVersion;
                long curImgVersion = isCompute ? _cmpImgVersion : _gfxImgVersion;
                long[] curExtraSetVersion = isCompute ? _cmpExtraSetVersion : _gfxExtraSetVersion;
                int curSet2ArrCount = isCompute ? _cmpSet2ArrCount : _gfxSet2ArrCount;
                int curSet3ArrCount = isCompute ? _cmpSet3ArrCount : _gfxSet3ArrCount;
                bool arrMutChanged = _boundStageArrMutEpoch[stageId] != arrMutEpoch;
                bool texEpochChanged = _boundStageTexEpoch[stageId] != texEpoch;
                bool tboEpochChanged = usesTbo && _boundStageTboEpoch[stageId] != tboEpoch;
                bool sampEpochChanged = _boundStageSampEpoch[stageId] != sampEpoch;
                long[] curTexSlotVersions = isCompute ? _cmpTexSlotVersion : _gfxTexSlotVersion;
                long[] curImgSlotVersions = isCompute ? _cmpImgSlotVersion : _gfxImgSlotVersion;
                dirtyMask = 0u;
                if ((stageSetsMask & (1u << 0)) != 0u &&
                    _boundStageSetVersion[stageSetBase + 0] != _uboVersion &&
                    HasUsedSlotChanged(bindings, setOffsets[0], setOffsets[1], _uboSlotVersion, MaxUniformSlots, _boundStageSetVersion[stageSetBase + 0]))
                {
                    dirtyMask |= 1u << 0;
                }
                if ((stageSetsMask & (1u << 1)) != 0u &&
                    _boundStageSetVersion[stageSetBase + 1] != _ssboVersion &&
                    HasUsedSlotChanged(bindings, setOffsets[1], setOffsets[2], _ssboSlotVersion, MaxStorageSlots, _boundStageSetVersion[stageSetBase + 1]))
                {
                    dirtyMask |= 1u << 1;
                }
                if ((stageSetsMask & (1u << 2)) != 0u)
                {
                    bool set2SlotDirty = _boundStageSetVersion[stageSetBase + 2] != curTexVersion &&
                                         HasUsedSlotChanged(bindings, setOffsets[2], setOffsets[3], curTexSlotVersions, MaxTextureSlots, _boundStageSetVersion[stageSetBase + 2]);
                    bool set2ArrChanged = false;
                    if (!set2SlotDirty && curSet2ArrCount > 0 && arrMutChanged)
                    {
                        set2ArrDigest = ComputeDirectSetArrayDigest(bindings, setOffsets[2], setOffsets[3], isCompute, 2u);
                        set2ArrDigestComputed = true;
                        set2ArrChanged = set2ArrDigest != _boundStageSet2ArrDigest[stageId];
                    }
                    if (set2SlotDirty || set2ArrChanged)
                    {
                        dirtyMask |= 1u << 2;
                    }
                    else if (texEpochChanged || sampEpochChanged || (tboEpochChanged && (tboSetsMask & (1u << 2)) != 0u))
                    {
                        set2Digest = ComputeDirectSetHandleDigest(bindings, setOffsets[2], setOffsets[3], isCompute, 2u);
                        set2DigestComputed = true;
                        if (set2Digest != _boundStageSet2Digest[stageId])
                        {
                            dirtyMask |= 1u << 2;
                        }
                    }
                }
                if ((stageSetsMask & (1u << 3)) != 0u)
                {
                    bool set3SlotDirty = _boundStageSetVersion[stageSetBase + 3] != curImgVersion &&
                                         HasUsedSlotChanged(bindings, setOffsets[3], setOffsets[4], curImgSlotVersions, MaxImageSlots, _boundStageSetVersion[stageSetBase + 3]);
                    bool set3ArrChanged = false;
                    if (!set3SlotDirty && curSet3ArrCount > 0 && arrMutChanged)
                    {
                        set3ArrDigest = ComputeDirectSetArrayDigest(bindings, setOffsets[3], setOffsets[4], isCompute, 3u);
                        set3ArrDigestComputed = true;
                        set3ArrChanged = set3ArrDigest != _boundStageSet3ArrDigest[stageId];
                    }
                    if (set3SlotDirty || set3ArrChanged)
                    {
                        dirtyMask |= 1u << 3;
                    }
                    else if (texEpochChanged || (tboEpochChanged && (tboSetsMask & (1u << 3)) != 0u))
                    {
                        set3Digest = ComputeDirectSetHandleDigest(bindings, setOffsets[3], setOffsets[4], isCompute, 3u);
                        set3DigestComputed = true;
                        if (set3Digest != _boundStageSet3Digest[stageId])
                        {
                            dirtyMask |= 1u << 3;
                        }
                    }
                }
                if ((stageSetsMask & 0xFF0u) != 0u)
                {
                    for (int s = 4; s < 12; s++)
                    {
                        if ((stageSetsMask & (1u << s)) == 0u) continue;
                        int extraIdx = s - 4;
                        if (_boundStageSetVersion[stageSetBase + s] != curExtraSetVersion[extraIdx] ||
                            ((arrMutChanged || sampEpochChanged) &&
                             HasExtraSetChangedOrPendingFlush(bindings, setOffsets[s], setOffsets[s + 1], isCompute, s, _boundStageExtraSetDigest[stageExtraBase + extraIdx])))
                        {
                            dirtyMask |= 1u << s;
                        }
                    }
                }
                if (dirtyMask == 0u)
                {
                    _boundStageResVersion[stageId] = _stageResourcesVersion;
                    _boundStageTexEpoch[stageId] = texEpoch;
                    _boundStageTboEpoch[stageId] = tboEpoch;
                    _boundStageSampEpoch[stageId] = sampEpoch;
                    _boundStageArrMutEpoch[stageId] = arrMutEpoch;
                    if (set2ArrDigestComputed) _boundStageSet2ArrDigest[stageId] = set2ArrDigest;
                    if (set3ArrDigestComputed) _boundStageSet3ArrDigest[stageId] = set3ArrDigest;
                    for (int s = 0; s < 12; s++)
                    {
                        _boundStageSetVersion[stageSetBase + s] = GetSetVersion(isCompute, s);
                    }
                    renderPassActive = isCompute || _renderPassActive;
                    return;
                }
            }
        }

        fixed (uint* ssboSizes = pushBufferSizes ? _csSsboSizesScratch : null)
        for (int attempt = 0; attempt < 2; attempt++)
        {
            int itemCount = 0;
            if (pushBufferSizes)
            {
                new Span<uint>(ssboSizes, 128).Clear();
            }
            uint maxSsboIndex = 0;
            bool trackSet2ArrDigestInline = (stageSetsMask & (1u << 2)) != 0u && (dirtyMask & (1u << 2)) != 0u && !set2ArrDigestComputed;
            bool trackSet3ArrDigestInline = (stageSetsMask & (1u << 3)) != 0u && (dirtyMask & (1u << 3)) != 0u && !set3ArrDigestComputed;
            if (trackSet2ArrDigestInline)
            {
                set2ArrDigest = 0x9E3779B97F4A7C15ul ^ 2u;
                set2ArrDigestComputed = true;
            }
            if (trackSet3ArrDigestInline)
            {
                set3ArrDigest = 0x9E3779B97F4A7C15ul ^ 3u;
                set3ArrDigestComputed = true;
            }
            bool trackSet2DigestInline = (stageSetsMask & (1u << 2)) != 0u && (dirtyMask & (1u << 2)) != 0u && !set2DigestComputed;
            bool trackSet3DigestInline = (stageSetsMask & (1u << 3)) != 0u && (dirtyMask & (1u << 3)) != 0u && !set3DigestComputed;
            if (trackSet2DigestInline)
            {
                set2Digest = 0x517CC1B727220A95ul ^ 2u;
                set2DigestComputed = true;
            }
            if (trackSet3DigestInline)
            {
                set3Digest = 0x517CC1B727220A95ul ^ 3u;
                set3DigestComputed = true;
            }

            uint activeDirty = dirtyMask & stageSetsMask;
            while (activeDirty != 0u)
            {
                int s = BitOperations.TrailingZeroCount(activeDirty);
                activeDirty &= activeDirty - 1u;
                int sliceStart = setOffsets[s];
                int sliceEnd = setOffsets[s + 1];
                for (int i = sliceStart; i < sliceEnd; i++)
                {
                    ref readonly RbxMetalShaderBinding b = ref bindings[i];
                    var kind = (RbxMetalBindingKind)b.Kind;
            if (kind == RbxMetalBindingKind.ArgBuffer)
            {
                ulong arrHandle = 0;
                if (b.Set >= 4u)
                {
                    int extraIdx = (int)(b.Set - 4u);
                    if ((uint)extraIdx < 8u)
                    {
                        MetalTextureArray sepTex = isCompute ? _computeSeparateTextureArrays[extraIdx] : _separateTextureArrays[extraIdx];
                        MetalImageArray sepImg = isCompute ? _computeSeparateImageArrays[extraIdx] : _separateImageArrays[extraIdx];
                        if (b.Binding == 4u)
                        {
                            if (sepImg != null)
                            {
                                arrHandle = sepImg.FlushAndGetHandle();
                                MarkActiveBindlessOnRt();
                            }
                            else if (sepTex != null)
                            {
                                arrHandle = sepTex.FlushAndGetHandle();
                                MarkActiveBindlessOnRt();
                            }
                        }
                        else
                        {
                            if (sepTex != null)
                            {
                                arrHandle = sepTex.FlushAndGetHandle();
                                MarkActiveBindlessOnRt();
                            }
                            else if (sepImg != null)
                            {
                                arrHandle = sepImg.FlushAndGetHandle();
                                MarkActiveBindlessOnRt();
                            }
                        }
                    }
                }
                EnsureStageBatchCapacity(itemCount + 1);
                _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                {
                    Handle = arrHandle,
                    Offset = 0ul,
                    Set = b.Set,
                    ArgId = b.MslSlot,
                    Kind = 3u,
                    Reserved = 0u,
                };
                continue;
            }

            if (b.Set >= 4u) continue;
            uint count = Math.Max(1u, b.ArraySize);

            switch (kind)
            {
                case RbxMetalBindingKind.Ubo:
                {
                    EnsureStageBatchCapacity(itemCount + (int)count);
                    for (uint k = 0; k < count; k++)
                    {
                        uint slot = b.Binding + k;
                        BufferRange r = slot < MaxUniformSlots ? _uniformBuffers[slot] : default;
                        ulong h = MetalBuffer.FromGalHandle(r.Handle);
                        if (h != 0) TrackActiveBufferOnRt(h);
                        _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                        {
                            Handle = h,
                            Offset = (ulong)Math.Max(0, r.Offset),
                            Set = b.Set,
                            ArgId = b.MslSlot + k,
                            Kind = 0u,
                            Reserved = (uint)Math.Max(0, r.Size),
                        };
                    }
                    break;
                }
                case RbxMetalBindingKind.Ssbo:
                {
                    EnsureStageBatchCapacity(itemCount + (int)count);
                    for (uint k = 0; k < count; k++)
                    {
                        uint slot = b.Binding + k;
                        BufferRange r = slot < MaxStorageSlots ? _storageBuffers[slot] : default;
                        ulong h = MetalBuffer.FromGalHandle(r.Handle);
                        if (h != 0) TrackActiveBufferOnRt(h);
                        uint argId = b.MslSlot + k;
                        _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                        {
                            Handle = h,
                            Offset = (ulong)Math.Max(0, r.Offset),
                            Set = b.Set,
                            ArgId = argId,
                            Kind = 0u,
                            Reserved = (uint)Math.Max(0, r.Size),
                        };
                        if (pushBufferSizes && argId < 128u)
                        {
                            ssboSizes[argId] = (uint)Math.Max(0, r.Size);
                            maxSsboIndex = Math.Max(maxSsboIndex, argId + 1u);
                        }
                    }
                    break;
                }
                case RbxMetalBindingKind.BufferTexture:
                {
                    EnsureStageBatchCapacity(itemCount + (int)count);
                    if (b.Set == 3u)
                    {
                        var imgArrSlots = isCompute ? _computeBufferImageArrays : _bufferImageArrays;
                        var imgSlots = isCompute ? _computeBufferImages : _bufferImages;
                        MetalImageArray imgArr = b.Binding < MaxImageSlots ? imgArrSlots[b.Binding] : null;
                        if (imgArr != null && count == 1u && imgArr.Length != 1) imgArr = null;
                        if (imgArr != null) MarkActiveBindlessOnRt();
                        if (trackSet3ArrDigestInline)
                        {
                            long mv = imgArr != null ? imgArr.MutationVersion : -1;
                            set3ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set3ArrDigest << 6) + (set3ArrDigest >> 2);
                        }
                        for (uint k = 0; k < count; k++)
                        {
                            ulong th = imgArr != null
                                ? imgArr.GetTextureHandle((int)k)
                                : ((b.Binding + k) < MaxImageSlots ? GetTextureHandle(imgSlots[b.Binding + k]) : 0ul);
                            if (trackSet3DigestInline)
                            {
                                set3Digest ^= th + 0x9E3779B97F4A7C15ul + (set3Digest << 6) + (set3Digest >> 2);
                            }
                            if (th != 0) TrackActiveTextureOnRt(th);
                            _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                            {
                                Handle = th,
                                Offset = 0ul,
                                Set = b.Set,
                                ArgId = b.MslSlot + k,
                                Kind = 1u,
                                Reserved = 0u,
                            };
                        }
                    }
                    else
                    {
                        var texArrSlots = isCompute ? _computeBufferTextureArrays : _bufferTextureArrays;
                        var texSlots = isCompute ? _computeBufferTextures : _bufferTextures;
                        MetalTextureArray texArr = b.Binding < MaxTextureSlots ? texArrSlots[b.Binding] : null;
                        if (texArr != null && count == 1u && texArr.Length != 1) texArr = null;
                        if (texArr != null) MarkActiveBindlessOnRt();
                        if (trackSet2ArrDigestInline && b.Set == 2u)
                        {
                            long mv = texArr != null ? texArr.MutationVersion : -1;
                            set2ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set2ArrDigest << 6) + (set2ArrDigest >> 2);
                        }
                        bool hashSet2 = trackSet2DigestInline && b.Set == 2u;
                        for (uint k = 0; k < count; k++)
                        {
                            ulong th = texArr != null
                                ? texArr.GetTextureHandle((int)k)
                                : ((b.Binding + k) < MaxTextureSlots ? GetTextureHandle(texSlots[b.Binding + k]) : 0ul);
                            if (hashSet2)
                            {
                                set2Digest ^= th + 0x9E3779B97F4A7C15ul + (set2Digest << 6) + (set2Digest >> 2);
                            }
                            if (th != 0) TrackActiveTextureOnRt(th);
                            _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                            {
                                Handle = th,
                                Offset = 0ul,
                                Set = b.Set,
                                ArgId = b.MslSlot + k,
                                Kind = 1u,
                                Reserved = 0u,
                            };
                        }
                    }
                    break;
                }
                case RbxMetalBindingKind.Texture:
                {
                    EnsureStageBatchCapacity(itemCount + (int)count);
                    if (b.Set == 3u)
                    {
                        var imgArrSlots = isCompute ? _computeImageArrays : _imageArrays;
                        var imgSlots = isCompute ? _computeImages : _images;
                        MetalImageArray imgArr = b.Binding < MaxImageSlots ? imgArrSlots[b.Binding] : null;
                        if (imgArr != null && count == 1u && imgArr.Length != 1) imgArr = null;
                        if (imgArr != null) MarkActiveBindlessOnRt();
                        if (trackSet3ArrDigestInline)
                        {
                            long mv = imgArr != null ? imgArr.MutationVersion : -1;
                            set3ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set3ArrDigest << 6) + (set3ArrDigest >> 2);
                        }
                        for (uint k = 0; k < count; k++)
                        {
                            ulong th = imgArr != null
                                ? imgArr.GetTextureHandle((int)k)
                                : ((b.Binding + k) < MaxImageSlots ? GetTextureHandle(imgSlots[b.Binding + k]) : 0ul);
                            if (trackSet3DigestInline)
                            {
                                set3Digest ^= th + 0x9E3779B97F4A7C15ul + (set3Digest << 6) + (set3Digest >> 2);
                            }
                            if (th != 0) TrackActiveTextureOnRt(th);
                            _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                            {
                                Handle = th,
                                Offset = 0ul,
                                Set = b.Set,
                                ArgId = b.MslSlot + k,
                                Kind = 1u,
                                Reserved = 0u,
                            };
                        }
                    }
                    else
                    {
                        var texArrSlots = isCompute ? _computeTextureArrays : _textureArrays;
                        var texSlots = isCompute ? _computeTextures : _textures;
                        MetalTextureArray texArr = b.Binding < MaxTextureSlots ? texArrSlots[b.Binding] : null;
                        if (texArr != null && count == 1u && texArr.Length != 1) texArr = null;
                        if (texArr != null) MarkActiveBindlessOnRt();
                        if (trackSet2ArrDigestInline && b.Set == 2u)
                        {
                            long mv = texArr != null ? texArr.MutationVersion : -1;
                            set2ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set2ArrDigest << 6) + (set2ArrDigest >> 2);
                        }
                        bool hashSet2 = trackSet2DigestInline && b.Set == 2u;
                        for (uint k = 0; k < count; k++)
                        {
                            ulong th = texArr != null
                                ? texArr.GetTextureHandle((int)k)
                                : ((b.Binding + k) < MaxTextureSlots ? GetTextureHandle(texSlots[b.Binding + k].Texture) : 0ul);
                            if (hashSet2)
                            {
                                set2Digest ^= th + 0x9E3779B97F4A7C15ul + (set2Digest << 6) + (set2Digest >> 2);
                            }
                            if (th != 0) TrackActiveTextureOnRt(th);
                            _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                            {
                                Handle = th,
                                Offset = 0ul,
                                Set = b.Set,
                                ArgId = b.MslSlot + k,
                                Kind = 1u,
                                Reserved = 0u,
                            };
                        }
                    }
                    break;
                }
                case RbxMetalBindingKind.Sampler:
                {
                    EnsureStageBatchCapacity(itemCount + (int)count);
                    var texArrSlots = isCompute ? _computeTextureArrays : _textureArrays;
                    var texSlots = isCompute ? _computeTextures : _textures;
                    MetalTextureArray texArr = b.Binding < MaxTextureSlots ? texArrSlots[b.Binding] : null;
                    if (texArr != null && count == 1u && texArr.Length != 1) texArr = null;
                    if (trackSet2ArrDigestInline && b.Set == 2u)
                    {
                        long mv = texArr != null ? texArr.MutationVersion : -1;
                        set2ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set2ArrDigest << 6) + (set2ArrDigest >> 2);
                    }
                    bool hashSet2 = trackSet2DigestInline && b.Set == 2u;
                    for (uint k = 0; k < count; k++)
                    {
                        ulong sh = texArr != null
                            ? texArr.GetSamplerHandle((int)k)
                            : ((b.Binding + k) < MaxTextureSlots ? texSlots[b.Binding + k].Sampler?.NativeHandle ?? 0ul : 0ul);
                        if (hashSet2)
                        {
                            set2Digest ^= sh + 0x9E3779B97F4A7C15ul + (set2Digest << 6) + (set2Digest >> 2);
                        }
                        _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                        {
                            Handle = sh,
                            Offset = 0ul,
                            Set = b.Set,
                            ArgId = b.MslSlot + k,
                            Kind = 2u,
                            Reserved = 0u,
                        };
                    }
                    break;
                }
                case RbxMetalBindingKind.SampledImage:
                {
                    int factor = b.MslSecondarySlot != uint.MaxValue ? 2 : 1;
                    EnsureStageBatchCapacity(itemCount + (int)count * factor);
                    var texArrSlots = isCompute ? _computeTextureArrays : _textureArrays;
                    var texSlots = isCompute ? _computeTextures : _textures;
                    MetalTextureArray texArr = b.Binding < MaxTextureSlots ? texArrSlots[b.Binding] : null;
                    if (texArr != null && count == 1u && texArr.Length != 1) texArr = null;
                    if (texArr != null) MarkActiveBindlessOnRt();
                    if (trackSet2ArrDigestInline && b.Set == 2u)
                    {
                        long mv = texArr != null ? texArr.MutationVersion : -1;
                        set2ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set2ArrDigest << 6) + (set2ArrDigest >> 2);
                    }
                    bool hashSet2 = trackSet2DigestInline && b.Set == 2u;
                    for (uint k = 0; k < count; k++)
                    {
                        ulong th;
                        ulong sh;
                        if (texArr != null)
                        {
                            th = texArr.GetTextureHandle((int)k);
                            sh = texArr.GetSamplerHandle((int)k);
                        }
                        else if ((b.Binding + k) < MaxTextureSlots)
                        {
                            var entry = texSlots[b.Binding + k];
                            th = GetTextureHandle(entry.Texture);
                            sh = entry.Sampler?.NativeHandle ?? 0ul;
                        }
                        else
                        {
                            th = 0ul;
                            sh = 0ul;
                        }
                        if (hashSet2)
                        {
                            set2Digest ^= th + 0x9E3779B97F4A7C15ul + (set2Digest << 6) + (set2Digest >> 2);
                            if (b.MslSecondarySlot != uint.MaxValue)
                            {
                                set2Digest ^= sh + 0x9E3779B97F4A7C15ul + (set2Digest << 6) + (set2Digest >> 2);
                            }
                        }
                        if (th != 0) TrackActiveTextureOnRt(th);
                        _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                        {
                            Handle = th,
                            Offset = 0ul,
                            Set = b.Set,
                            ArgId = b.MslSlot + k,
                            Kind = 1u,
                            Reserved = 0u,
                        };
                        if (b.MslSecondarySlot != uint.MaxValue)
                        {
                            _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                            {
                                Handle = sh,
                                Offset = 0ul,
                                Set = b.Set,
                                ArgId = b.MslSecondarySlot + k,
                                Kind = 2u,
                                Reserved = 0u,
                            };
                        }
                    }
                    break;
                }
                case RbxMetalBindingKind.Image:
                {
                    EnsureStageBatchCapacity(itemCount + (int)count);
                    var imgArrSlots = isCompute ? _computeImageArrays : _imageArrays;
                    var imgSlots = isCompute ? _computeImages : _images;
                    MetalImageArray imgArr = b.Binding < MaxImageSlots ? imgArrSlots[b.Binding] : null;
                    if (imgArr != null && count == 1u && imgArr.Length != 1) imgArr = null;
                    if (imgArr != null) MarkActiveBindlessOnRt();
                    if (trackSet3ArrDigestInline && b.Set == 3u)
                    {
                        long mv = imgArr != null ? imgArr.MutationVersion : -1;
                        set3ArrDigest ^= unchecked((ulong)mv) + 0x9E3779B97F4A7C15ul + (set3ArrDigest << 6) + (set3ArrDigest >> 2);
                    }
                    bool hashSet3 = trackSet3DigestInline && b.Set == 3u;
                    for (uint k = 0; k < count; k++)
                    {
                        ulong ih = imgArr != null
                            ? imgArr.GetTextureHandle((int)k)
                            : ((b.Binding + k) < MaxImageSlots ? GetTextureHandle(imgSlots[b.Binding + k]) : 0ul);
                        if (hashSet3)
                        {
                            set3Digest ^= ih + 0x9E3779B97F4A7C15ul + (set3Digest << 6) + (set3Digest >> 2);
                        }
                        if (ih != 0) TrackActiveTextureOnRt(ih);
                        _stageBatchItems[itemCount++] = new RbxMetalStageArgItem
                        {
                            Handle = ih,
                            Offset = 0ul,
                            Set = b.Set,
                            ArgId = b.MslSlot + k,
                            Kind = 1u,
                            Reserved = 0u,
                        };
                    }
                    break;
                }
            }
            }
        }

            uint rpActive;
            int bindStatus;
            fixed (RbxMetalStageArgItem* itemsPtr = _stageBatchItems)
            {
                bindStatus = MetalRhiNative.CmdBindStageBatch(
                    _device,
                    stageId,
                    shaderHandle,
                    dirtyMask,
                    itemCount > 0 ? itemsPtr : null,
                    (uint)itemCount,
                    (pushBufferSizes && maxSsboIndex > 0) ? ssboSizes : null,
                    (pushBufferSizes && maxSsboIndex > 0) ? maxSsboIndex : 0u,
                    out rpActive);
            }
            if (bindStatus == (int)RbxMetalStatus.ErrPipeline && isCompute && dirtyMask != 0xFFFu && attempt == 0)
            {
                _boundStageShader[stageId] = 0;
                dirtyMask = 0xFFFu;
                set2ArrDigestComputed = false;
                set3ArrDigestComputed = false;
                set2DigestComputed = false;
                set3DigestComputed = false;
                continue;
            }
            bool encoderActive = rpActive != 0u;
            renderPassActive = bindStatus == (int)RbxMetalStatus.Ok && encoderActive;
            if (bindStatus == (int)RbxMetalStatus.Ok && cacheEligible && encoderActive)
            {
                if ((stageSetsMask & (1u << 2)) != 0u && (dirtyMask & (1u << 2)) != 0u && !set2ArrDigestComputed)
                {
                    set2ArrDigest = ComputeDirectSetArrayDigest(bindings, setOffsets[2], setOffsets[3], isCompute, 2u);
                }
                if ((stageSetsMask & (1u << 3)) != 0u && (dirtyMask & (1u << 3)) != 0u && !set3ArrDigestComputed)
                {
                    set3ArrDigest = ComputeDirectSetArrayDigest(bindings, setOffsets[3], setOffsets[4], isCompute, 3u);
                }
                if ((stageSetsMask & (1u << 2)) != 0u && (dirtyMask & (1u << 2)) != 0u && !set2DigestComputed)
                {
                    set2Digest = ComputeDirectSetHandleDigest(bindings, setOffsets[2], setOffsets[3], isCompute, 2u);
                }
                if ((stageSetsMask & (1u << 3)) != 0u && (dirtyMask & (1u << 3)) != 0u && !set3DigestComputed)
                {
                    set3Digest = ComputeDirectSetHandleDigest(bindings, setOffsets[3], setOffsets[4], isCompute, 3u);
                }
                _boundStageShader[stageId] = shaderHandle;
                _boundStagePassEpoch[stageId] = passEpoch;
                _boundStageResVersion[stageId] = _stageResourcesVersion;
                _boundStageTexEpoch[stageId] = texEpoch;
                _boundStageTboEpoch[stageId] = tboEpoch;
                _boundStageSampEpoch[stageId] = sampEpoch;
                _boundStageArrMutEpoch[stageId] = arrMutEpoch;
                if ((dirtyMask & (1u << 2)) != 0u || set2ArrDigestComputed)
                {
                    _boundStageSet2ArrDigest[stageId] = set2ArrDigest;
                }
                if ((dirtyMask & (1u << 3)) != 0u || set3ArrDigestComputed)
                {
                    _boundStageSet3ArrDigest[stageId] = set3ArrDigest;
                }
                if ((dirtyMask & (1u << 2)) != 0u || set2DigestComputed)
                {
                    _boundStageSet2Digest[stageId] = set2Digest;
                }
                if ((dirtyMask & (1u << 3)) != 0u || set3DigestComputed)
                {
                    _boundStageSet3Digest[stageId] = set3Digest;
                }
                if ((stageSetsMask & 0xFF0u) != 0u && (dirtyMask & 0xFF0u) != 0u)
                {
                    for (int s = 4; s < 12; s++)
                    {
                        if ((stageSetsMask & (1u << s)) != 0u && (dirtyMask & (1u << s)) != 0u)
                        {
                            _boundStageExtraSetDigest[stageExtraBase + (s - 4)] = ComputeExtraSetDigest(bindings, setOffsets[s], setOffsets[s + 1], isCompute, s);
                        }
                    }
                }
                for (int s = 0; s < 12; s++)
                {
                    _boundStageSetVersion[stageSetBase + s] = GetSetVersion(isCompute, s);
                }
            }
            return;
        }
        renderPassActive = false;
    }

    private struct CompactVbBind
    {
        public uint Slot;
        public ulong Buffer;
        public ulong Offset;
        public uint Size;
    }

    private static int GetEffectiveAttachmentSamples(MetalTexture tex)
    {
        if (tex == null || tex.Info.Width <= 0) return 1;
        int samples = Math.Max(1, tex.Info.Samples);
        if (samples <= 1) return 1;
        if (MetalFormatTable.IsCompressed(tex.Format) ||
            tex.Format == RbxMetalPixelFormat.Rgb9E5Float ||
            tex.Info.Target is Target.Texture1D or Target.Texture1DArray or Target.Texture3D or Target.Cubemap or Target.CubemapArray or Target.TextureBuffer)
        {
            return 1;
        }
        if ((OperatingSystem.IsIOS() || OperatingSystem.IsTvOS()) &&
            tex.Format is RbxMetalPixelFormat.R32Float or RbxMetalPixelFormat.R32Uint or RbxMetalPixelFormat.R32Sint
                or RbxMetalPixelFormat.Rg32Float or RbxMetalPixelFormat.Rg32Uint or RbxMetalPixelFormat.Rg32Sint
                or RbxMetalPixelFormat.Rgba32Float or RbxMetalPixelFormat.Rgba32Uint or RbxMetalPixelFormat.Rgba32Sint)
        {
            return 1;
        }
        return samples;
    }

    private static bool IsColorAttachmentEligible(MetalTexture rt)
    {
        if (rt == null || rt.NativeHandle == 0) return false;
        if (MetalFormatTable.IsCompressed(rt.Format) ||
            MetalFormatTable.IsDepthOrStencil(rt.Format) ||
            rt.Format == RbxMetalPixelFormat.Rgb9E5Float)
        {
            return false;
        }
        if (rt.Info.Width > 0 &&
            rt.Info.Target is Target.TextureBuffer or Target.Texture1D or Target.Texture1DArray)
        {
            return false;
        }
        return true;
    }

    private static bool IsDepthStencilAttachmentEligible(MetalTexture ds)
    {
        if (ds == null || ds.NativeHandle == 0) return false;
        if (ds.Info.Width > 0 &&
            ds.Info.Target is Target.Texture3D or Target.TextureBuffer or Target.Texture1D or Target.Texture1DArray)
        {
            return false;
        }
        return true;
    }

    private void EnsureVertexKeyCached(uint firstVbSlot)
    {
        if (!_vtxKeyDirty && _cachedFirstVbSlot == firstVbSlot)
        {
            return;
        }
        Array.Fill(_cachedSlotMap, -1);
        uint nextCompactSlot = firstVbSlot + 1u;
        bool usesZeroSlot = false;
        int maxVbSlot = -1;
        int attribCount = Math.Min(_vertexAttribCount, 32);
        for (int i = 0; i < attribCount; i++)
        {
            VertexAttribDescriptor va = _vertexAttribs[i];
            if (va.IsZero)
            {
                _cachedAttribSlots[i] = firstVbSlot;
                usesZeroSlot = true;
            }
            else
            {
                int idx = Math.Clamp(va.BufferIndex, 0, 31);
                if (idx > maxVbSlot) maxVbSlot = idx;
                if (_cachedSlotMap[idx] < 0)
                {
                    _cachedSlotMap[idx] = (int)Math.Min(28u, nextCompactSlot++);
                }
                _cachedAttribSlots[i] = (uint)_cachedSlotMap[idx];
            }
        }

        uint layoutCount = usesZeroSlot ? 1u : 0u;
        for (int i = 0; i <= maxVbSlot && layoutCount < 32u; i++)
        {
            if (_cachedSlotMap[i] >= 0) layoutCount++;
        }

        ulong vtxHash = 14695981039346656037ul;
        vtxHash = (vtxHash ^ (uint)attribCount) * 1099511628211ul;
        vtxHash = (vtxHash ^ layoutCount) * 1099511628211ul;
        for (int i = 0; i < attribCount; i++)
        {
            VertexAttribDescriptor va = _vertexAttribs[i];
            ulong p = (uint)i
                    | ((ulong)_cachedAttribSlots[i] << 8)
                    | ((ulong)(uint)Math.Max(0, va.Offset) << 16)
                    | ((ulong)(uint)MetalFormatTable.ToVertexFormat(va.Format) << 40);
            vtxHash = (vtxHash ^ p) * 1099511628211ul;
        }
        uint emitted = 0u;
        if (usesZeroSlot)
        {
            ulong p = firstVbSlot | (16ul << 8) | (2ul << 40);
            vtxHash = (vtxHash ^ p) * 1099511628211ul;
            emitted++;
        }
        int vbLimit = Math.Min(_vertexBufferCount, 32);
        for (int i = 0; i <= maxVbSlot && emitted < 32u; i++)
        {
            if (_cachedSlotMap[i] < 0) continue;
            VertexBufferDescriptor vb = i < vbLimit ? _vertexBuffers[i] : default;
            uint stride = (uint)Math.Max(0, vb.Stride);
            uint stepFn = vb.Divisor > 0 ? 1u : (stride == 0u ? 2u : 0u);
            uint stepRate = vb.Divisor > 0 ? (uint)vb.Divisor : (stepFn == 2u ? 0u : 1u);
            ulong p = (uint)_cachedSlotMap[i]
                    | ((ulong)stride << 8)
                    | ((ulong)stepFn << 40)
                    | ((ulong)stepRate << 48);
            vtxHash = (vtxHash ^ p) * 1099511628211ul;
            emitted++;
        }

        _cachedFirstVbSlot = firstVbSlot;
        _cachedUsesZeroSlot = usesZeroSlot;
        _cachedMaxVbSlot = maxVbSlot;
        _cachedVtxHash = vtxHash;
        _vtxKeyDirty = false;
    }

    private MetalProgram.GraphicsPipelineKey BuildCurrentPipelineKeyFast(uint firstVbSlot, bool flipVertY)
    {
        long curTexEpoch = MetalResourceEpoch.TextureEpoch;
        if (_rtFmtKeyDirty || _rtFmtCheckedTexEpoch != curTexEpoch)
        {
            int passSampleCount = 0;
            int lastColor = -1;
            ulong fmtHash = 14695981039346656037ul;
            for (int i = 0; i < MaxColorTargets; i++)
            {
                MetalTexture rt = _colorTargets[i];
                uint cf = 0u;
                if (IsColorAttachmentEligible(rt))
                {
                    int cSamples = GetEffectiveAttachmentSamples(rt);
                    if (passSampleCount == 0) passSampleCount = cSamples;
                    if (cSamples == passSampleCount)
                    {
                        lastColor = i;
                        cf = (uint)rt.Format;
                    }
                }
                fmtHash = (fmtHash ^ cf) * 1099511628211ul;
            }
            RbxMetalPixelFormat depthFmt = RbxMetalPixelFormat.Invalid;
            RbxMetalPixelFormat stencilFmt = RbxMetalPixelFormat.Invalid;
            if (IsDepthStencilAttachmentEligible(_depthStencilTarget))
            {
                int dSamples = GetEffectiveAttachmentSamples(_depthStencilTarget);
                if (_depthStencilTarget.Format is RbxMetalPixelFormat.D16Unorm or RbxMetalPixelFormat.D32Float
                    or RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8)
                {
                    if (passSampleCount == 0) passSampleCount = dSamples;
                    if (dSamples == passSampleCount)
                    {
                        depthFmt = _depthStencilTarget.Format;
                    }
                }
                if (_depthStencilTarget.Format is RbxMetalPixelFormat.S8Uint or RbxMetalPixelFormat.D24UnormS8
                    or RbxMetalPixelFormat.D32FloatS8)
                {
                    if (passSampleCount == 0) passSampleCount = dSamples;
                    if (dSamples == passSampleCount)
                    {
                        stencilFmt = _depthStencilTarget.Format;
                    }
                }
            }
            uint newColorCount = (uint)(lastColor + 1);
            if (newColorCount != _cachedColorCount)
            {
                _blendKeyDirty = true;
            }
            _cachedSampleCount = (uint)(passSampleCount > 0 ? passSampleCount : 1);
            _cachedColorCount = newColorCount;
            _cachedDepthFmt = depthFmt;
            _cachedStencilFmt = stencilFmt;
            _cachedFmtHash = fmtHash;
            _rtFmtCheckedTexEpoch = curTexEpoch;
            _rtFmtKeyDirty = false;
        }

        if (_blendKeyDirty)
        {
            ulong blendHash = 14695981039346656037ul;
            int cc = Math.Min((int)_cachedColorCount, MaxColorTargets);
            for (int i = 0; i < cc; i++)
            {
                BlendDescriptor b = _blends[i];
                ulong bp = (b.Enable ? 1ul : 0ul)
                         | ((ulong)(_colorWriteMasks[i] & 0xFu) << 8)
                         | ((ulong)MetalFormatTable.ConvertBlendOp(b.ColorOp) << 16)
                         | ((ulong)MetalFormatTable.ConvertBlendOp(b.AlphaOp) << 24)
                         | ((ulong)MetalFormatTable.ConvertBlendFactor(b.ColorSrcFactor) << 32)
                         | ((ulong)MetalFormatTable.ConvertBlendFactor(b.ColorDstFactor) << 40)
                         | ((ulong)MetalFormatTable.ConvertBlendFactor(b.AlphaSrcFactor) << 48)
                         | ((ulong)MetalFormatTable.ConvertBlendFactor(b.AlphaDstFactor) << 56);
                blendHash = (blendHash ^ bp) * 1099511628211ul;
            }
            _cachedBlendHash = blendHash;
            _blendKeyDirty = false;
        }

        EnsureVertexKeyCached(firstVbSlot);

        bool isMetal4 = _renderer.MetalCaps.SupportsMetal4Queue;
        return new MetalProgram.GraphicsPipelineKey(
            _cachedSampleCount,
            _cachedColorCount,
            isMetal4 ? RbxMetalPixelFormat.Invalid : _cachedDepthFmt,
            isMetal4 ? RbxMetalPixelFormat.Invalid : _cachedStencilFmt,
            _cachedFmtHash,
            _cachedBlendHash,
            _cachedVtxHash,
            MetalProgram.ToTopologyClass(_topology),
            _multisample.AlphaToCoverageEnable ? (byte)1 : (byte)0,
            _multisample.AlphaToOneEnable ? (byte)1 : (byte)0,
            _rasterizerDiscard ? (byte)0 : (byte)1,
            flipVertY ? (byte)1 : (byte)0);
    }

    private int PackCompactedVertexBuffers(uint firstVbSlot)
    {
        EnsureVertexKeyCached(firstVbSlot);
        int bindCount = 0;
        if (_cachedUsesZeroSlot)
        {
            _vbBatchScratch[bindCount++] = new RbxMetalVbBind
            {
                Buffer = 0ul,
                Offset = 0ul,
                Slot = firstVbSlot,
                Reserved = 0u,
            };
        }

        int vbLimit = Math.Min(_vertexBufferCount, 32);
        int maxSlot = _cachedMaxVbSlot;
        for (int i = 0; i <= maxSlot && bindCount < 32; i++)
        {
            int mslSlot = _cachedSlotMap[i];
            if (mslSlot < 0) continue;
            VertexBufferDescriptor vb = i < vbLimit ? _vertexBuffers[i] : default;
            ulong bufH = i < vbLimit ? MetalBuffer.FromGalHandle(vb.Buffer.Handle) : 0ul;
            ulong off = i < vbLimit ? (ulong)Math.Max(0, vb.Buffer.Offset) : 0ul;
            uint vbSize = i < vbLimit ? (uint)Math.Max(0, vb.Buffer.Size) : 0u;
            if (bufH != 0) TrackActiveBufferOnRt(bufH);
            _vbBatchScratch[bindCount++] = new RbxMetalVbBind
            {
                Buffer = bufH,
                Offset = off,
                Slot = (uint)mslSlot,
                Reserved = vbSize,
            };
        }
        return bindCount;
    }

    private unsafe RbxMetalRenderPipelineDesc BuildCurrentRenderPipelineDesc(
        uint firstVbSlot,
        out int bindCount,
        bool recordCompactBinds = true)
    {
        bindCount = 0;

        // Match rbx_metal_cmd_begin_render_pass exact sampleCount & eligibility rules so PSO matches RP formats/samples 1:1.
        int passSampleCount = 0;
        var desc = new RbxMetalRenderPipelineDesc
        {
            TopologyClass = (uint)MetalProgram.ToTopologyClass(_topology),
            AlphaToCoverage = _multisample.AlphaToCoverageEnable ? (byte)1 : (byte)0,
            AlphaToOne = _multisample.AlphaToOneEnable ? (byte)1 : (byte)0,
            RasterizationEnabled = _rasterizerDiscard ? (byte)0 : (byte)1,
        };

        int lastColor = -1;
        for (int i = 0; i < MaxColorTargets; i++)
        {
            MetalTexture rt = _colorTargets[i];
            if (IsColorAttachmentEligible(rt))
            {
                int cSamples = GetEffectiveAttachmentSamples(rt);
                if (passSampleCount == 0) passSampleCount = cSamples;
                if (cSamples == passSampleCount)
                {
                    lastColor = i;
                    desc.ColorFormats[i] = (uint)rt.Format;
                }
                else
                {
                    desc.ColorFormats[i] = 0u;
                }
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

        if (IsDepthStencilAttachmentEligible(_depthStencilTarget))
        {
            int dSamples = GetEffectiveAttachmentSamples(_depthStencilTarget);
            if (_depthStencilTarget.Format is RbxMetalPixelFormat.D16Unorm or RbxMetalPixelFormat.D32Float
                or RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8)
            {
                if (passSampleCount == 0) passSampleCount = dSamples;
                if (dSamples == passSampleCount)
                {
                    desc.DepthFormat = (uint)_depthStencilTarget.Format;
                }
            }
            if (_depthStencilTarget.Format is RbxMetalPixelFormat.S8Uint or RbxMetalPixelFormat.D24UnormS8
                or RbxMetalPixelFormat.D32FloatS8)
            {
                if (passSampleCount == 0) passSampleCount = dSamples;
                if (dSamples == passSampleCount)
                {
                    desc.StencilFormat = (uint)_depthStencilTarget.Format;
                }
            }
        }
        desc.SampleCount = (uint)(passSampleCount > 0 ? passSampleCount : 1);

        Span<int> slotMap = stackalloc int[32];
        slotMap.Fill(-1);
        uint nextCompactSlot = firstVbSlot + 1u;
        bool usesZeroSlot = false;

        int attribCount = Math.Min(_vertexAttribCount, 32);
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
                    slotMap[idx] = (int)Math.Min(28u, nextCompactSlot++);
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
            if (recordCompactBinds)
            {
                _compactVbBinds[bindCount++] = new CompactVbBind { Slot = firstVbSlot, Buffer = 0ul, Offset = 0ul };
            }
        }

        int vbLimit = Math.Min(_vertexBufferCount, 32);
        for (int i = 0; i < 32 && layoutCount < 32u; i++)
        {
            if (slotMap[i] < 0) continue;
            VertexBufferDescriptor vb = i < vbLimit ? _vertexBuffers[i] : default;
            uint stride = (uint)Math.Max(0, vb.Stride);
            uint stepFn = vb.Divisor > 0 ? 1u : (stride == 0u ? 2u : 0u);
            uint stepRate = vb.Divisor > 0 ? (uint)vb.Divisor : (stepFn == 2u ? 0u : 1u);
            RbxMetalDescHelpers.SetVbLayout(ref desc, (int)layoutCount++, new RbxMetalVertexBufferLayout
            {
                Slot = (uint)slotMap[i],
                Stride = stride,
                StepFunction = stepFn,
                StepRate = stepRate,
            });
            if (recordCompactBinds)
            {
                _compactVbBinds[bindCount++] = new CompactVbBind
                {
                    Slot = (uint)slotMap[i],
                    Buffer = i < vbLimit ? MetalBuffer.FromGalHandle(vb.Buffer.Handle) : 0ul,
                    Offset = i < vbLimit ? (ulong)Math.Max(0, vb.Buffer.Offset) : 0ul,
                    Size = i < vbLimit ? (uint)Math.Max(0, vb.Buffer.Size) : 0u,
                };
            }
        }
        desc.VbLayoutCount = layoutCount;
        return desc;
    }

    private int BindCompactedVertexBuffers(uint firstVbSlot)
    {
        EnsureRenderThreadActiveTrackingCurrent();
        int bindCount = PackCompactedVertexBuffers(firstVbSlot);

        if (bindCount > 0)
        {
            unsafe
            {
                fixed (RbxMetalVbBind* vbPtr = _vbBatchScratch)
                {
                    return MetalRhiNative.CmdBindVertexBuffersBatch(_device, vbPtr, (uint)bindCount);
                }
            }
        }
        return (int)RbxMetalStatus.Ok;
    }

    private RbxMetalDepthStencilDesc BuildDepthStencilDesc() => new()
    {
        DepthTestEnable = _depthTest.TestEnable ? (byte)1 : (byte)0,
        DepthWriteEnable = (_depthTest.TestEnable && _depthTest.WriteEnable) ? (byte)1 : (byte)0,
        DepthCompare = MetalFormatTable.ConvertCompareOp(_depthTest.Func),
        StencilEnable = _stencilTest.TestEnable ? (byte)1 : (byte)0,
        FrontCompare = _stencilTest.TestEnable ? MetalFormatTable.ConvertCompareOp(_stencilTest.FrontFunc) : (byte)0,
        FrontFailOp = _stencilTest.TestEnable ? MetalFormatTable.ConvertStencilOp(_stencilTest.FrontSFail) : (byte)0,
        FrontDepthFailOp = _stencilTest.TestEnable ? MetalFormatTable.ConvertStencilOp(_stencilTest.FrontDpFail) : (byte)0,
        FrontPassOp = _stencilTest.TestEnable ? MetalFormatTable.ConvertStencilOp(_stencilTest.FrontDpPass) : (byte)0,
        BackCompare = _stencilTest.TestEnable ? MetalFormatTable.ConvertCompareOp(_stencilTest.BackFunc) : (byte)0,
        BackFailOp = _stencilTest.TestEnable ? MetalFormatTable.ConvertStencilOp(_stencilTest.BackSFail) : (byte)0,
        BackDepthFailOp = _stencilTest.TestEnable ? MetalFormatTable.ConvertStencilOp(_stencilTest.BackDpFail) : (byte)0,
        BackPassOp = _stencilTest.TestEnable ? MetalFormatTable.ConvertStencilOp(_stencilTest.BackDpPass) : (byte)0,
        FrontReadMask = _stencilTest.TestEnable ? (uint)_stencilTest.FrontFuncMask : 0u,
        FrontWriteMask = _stencilTest.TestEnable ? (uint)_stencilTest.FrontMask : 0u,
        BackReadMask = _stencilTest.TestEnable ? (uint)_stencilTest.BackFuncMask : 0u,
        BackWriteMask = _stencilTest.TestEnable ? (uint)_stencilTest.BackMask : 0u,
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

    private bool AllocScratchIndexSlice(ulong bytes, out ulong bufHandle, out ulong byteOffset)
    {
        ulong alignedBytes = Math.Max(16ul, (bytes + 15ul) & ~15ul);
        int idx = _scratchRingIdx;
        if (_scratchRingHandles[idx] == 0 ||
            (_scratchRingOffset > 0 && _scratchRingOffset + alignedBytes > _scratchRingCaps[idx]))
        {
            if (_scratchRingHandles[idx] != 0 && _scratchRingOffset > 0)
            {
                idx = (idx + 1) & (ScratchRingCount - 1);
                _scratchRingIdx = idx;
                _scratchRingOffset = 0ul;
            }
        }
        if (_scratchRingHandles[idx] == 0 || _scratchRingOffset + alignedBytes > _scratchRingCaps[idx])
        {
            if (_scratchRingHandles[idx] != 0)
            {
                MetalRhiNative.BufferDestroy(_device, _scratchRingHandles[idx]);
                _scratchRingHandles[idx] = 0;
                _scratchRingCaps[idx] = 0;
            }
            ulong alloc = Math.Max(256ul * 1024ul, alignedBytes);
            if (MetalRhiNative.BufferCreate(_device, alloc, (uint)RbxMetalStorage.Shared, (uint)RbxMetalBufferUsage.Index, 0, out ulong h) != (int)RbxMetalStatus.Ok || h == 0)
            {
                bufHandle = 0;
                byteOffset = 0;
                return false;
            }
            _scratchRingHandles[idx] = h;
            _scratchRingCaps[idx] = alloc;
            _scratchRingOffset = 0ul;
        }
        bufHandle = _scratchRingHandles[idx];
        byteOffset = _scratchRingOffset;
        _scratchRingOffset += alignedBytes;
        return true;
    }

    private byte[] EnsureScratchRaw(int minBytes)
    {
        if (_scratchRawBytes == null || _scratchRawBytes.Length < minBytes)
        {
            _scratchRawBytes = new byte[minBytes];
        }
        else if (_scratchRawBytes.Length > 65536 && minBytes <= 16384)
        {
            // Release oversized LOH scratch buffer once a smaller draw arrives.
            _scratchRawBytes = new byte[minBytes];
        }
        return _scratchRawBytes;
    }

    private uint[] EnsureScratchSrc(int minCount)
    {
        if (_scratchSrcIdx == null || _scratchSrcIdx.Length < minCount)
        {
            _scratchSrcIdx = new uint[minCount];
        }
        else if (_scratchSrcIdx.Length > 16384 && minCount <= 4096)
        {
            _scratchSrcIdx = new uint[minCount];
        }
        return _scratchSrcIdx;
    }

    private uint[] EnsureScratchExp(int minCount)
    {
        if (_scratchExpIdx == null || _scratchExpIdx.Length < minCount)
        {
            _scratchExpIdx = new uint[minCount];
        }
        else if (_scratchExpIdx.Length > 16384 && minCount <= 4096)
        {
            _scratchExpIdx = new uint[minCount];
        }
        return _scratchExpIdx;
    }

    private unsafe bool EnsureStaticTopologyIndexBuffer(
        PrimitiveTopology topology,
        int vertexCount,
        out ulong outBuffer,
        out int outCount,
        out RbxMetalPrimitive outPrim)
    {
        outBuffer = 0;
        outPrim = RbxMetalPrimitive.Triangle;
        outCount = GetExpandedIndexCount(topology, vertexCount);
        if (outCount <= 0) return false;

        ref ulong cacheHandle = ref (topology == PrimitiveTopology.Quads
            ? ref _staticQuadIdxHandle
            : ref (topology == PrimitiveTopology.QuadStrip
                ? ref _staticQuadStripIdxHandle
                : ref _staticTriFanIdxHandle));
        ref int cacheVerts = ref (topology == PrimitiveTopology.Quads
            ? ref _staticQuadIdxVerts
            : ref (topology == PrimitiveTopology.QuadStrip
                ? ref _staticQuadStripIdxVerts
                : ref _staticTriFanIdxVerts));

        if (cacheHandle != 0 && cacheVerts >= vertexCount)
        {
            outBuffer = cacheHandle;
            return true;
        }

        uint pow2 = 1024u;
        uint targetVerts = (uint)Math.Max(1024, vertexCount);
        while (pow2 < targetVerts && pow2 < (1u << 28))
        {
            pow2 <<= 1;
        }
        int newCapVerts = (int)Math.Max(pow2, targetVerts);
        int maxExpCount = GetExpandedIndexCount(topology, newCapVerts);
        if (maxExpCount <= 0) return false;

        ulong allocBytes = (ulong)maxExpCount * 4ul;
        if (MetalRhiNative.BufferCreate(
                _device,
                allocBytes,
                (uint)RbxMetalStorage.Shared,
                (uint)RbxMetalBufferUsage.Index,
                0,
                out ulong newHandle) != (int)RbxMetalStatus.Ok || newHandle == 0)
        {
            return false;
        }

        uint[] expanded = EnsureScratchExp(maxExpCount);
        int written = FillExpandedIndices(topology, null, 0, newCapVerts, false, 0u, expanded);
        if (written <= 0)
        {
            MetalRhiNative.BufferDestroy(_device, newHandle);
            return false;
        }

        EndActiveRenderPass();
        InvalidateComputeStageCache();
        fixed (uint* p = expanded)
        {
            if (MetalRhiNative.BufferWrite(_device, newHandle, 0ul, (nint)p, (ulong)written * 4ul) != (int)RbxMetalStatus.Ok)
            {
                MetalRhiNative.BufferDestroy(_device, newHandle);
                return false;
            }
        }

        if (cacheHandle != 0)
        {
            MetalRhiNative.BufferDestroy(_device, cacheHandle);
        }
        cacheHandle = newHandle;
        cacheVerts = newCapVerts;
        outBuffer = newHandle;
        return true;
    }

    private unsafe bool EnsureExpandedNonIndexedBuffer(
        PrimitiveTopology topology,
        int firstVertex,
        int vertexCount,
        out ulong outBuffer,
        out ulong outOffset,
        out int outCount,
        out RbxMetalPrimitive outPrim)
    {
        outBuffer = 0;
        outOffset = 0;
        outPrim = topology == PrimitiveTopology.LineLoop ? RbxMetalPrimitive.Line : RbxMetalPrimitive.Triangle;
        int maxCount = GetExpandedIndexCount(topology, vertexCount);
        outCount = 0;
        if (maxCount <= 0) return false;

        uint[] indices = EnsureScratchExp(maxCount);
        outCount = FillExpandedIndices(topology, null, firstVertex, vertexCount, false, 0u, indices);
        if (outCount <= 0) return false;

        ulong bytes = (ulong)outCount * 4ul;
        if (!AllocScratchIndexSlice(bytes, out ulong dstBuf, out ulong dstOff)) return false;
        fixed (uint* p = indices)
        {
            MetalRhiNative.BufferWrite(_device, dstBuf, dstOff, (nint)p, bytes);
        }
        outBuffer = dstBuf;
        outOffset = dstOff;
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
        out ulong outOffset,
        out int outCount,
        out RbxMetalPrimitive outPrim,
        out bool isUInt32)
    {
        outBuffer = 0;
        outOffset = 0;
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
        bool hasRestart = _primitiveRestart;
        bool nativeRestartCompatible = !hasRestart || (!NeedsTopologyExpansion(topology) && (
            (srcType == IndexType.UShort && ((uint)_primitiveRestartIndex & 0xFFFFu) == 0xFFFFu) ||
            (srcType == IndexType.UInt && (uint)_primitiveRestartIndex == 0xFFFFFFFFu)));

        // GPU compute fast path when restart semantics do not require rewriting (avoids synchronous BufferRead stall)
        if (nativeRestartCompatible && srcBuffer != 0 && indexCount > 0)
        {
            uint topoMode = NeedsTopologyExpansion(topology)
                ? topology switch
                {
                    PrimitiveTopology.Quads => 1u,
                    PrimitiveTopology.QuadStrip => 2u,
                    PrimitiveTopology.TriangleFan or PrimitiveTopology.Polygon => 3u,
                    PrimitiveTopology.LineLoop => 4u,
                    _ => uint.MaxValue,
                }
                : 0u;
            if (topoMode <= 4u)
            {
                int gpuOutCount = topoMode == 0u ? indexCount : GetExpandedIndexCount(topology, indexCount);
                if (gpuOutCount <= 0) return false;
                bool gpuUInt32 = topoMode != 0u;
                ulong gpuBytes = (ulong)gpuOutCount * (gpuUInt32 ? 4ul : 2ul);
                if (AllocScratchIndexSlice(gpuBytes, out ulong dstBuf, out ulong dstOff))
                {
                    uint srcCode = srcType switch
                    {
                        IndexType.UByte => 0u,
                        IndexType.UShort => 1u,
                        _ => 2u,
                    };
                    uint convMode = srcCode | (topoMode << 2);
                    if (MetalRhiNative.BufferConvertIndices(
                            _device,
                            srcBuffer,
                            srcByteOffset,
                            dstBuf,
                            dstOff,
                            (uint)indexCount,
                            convMode) == (int)RbxMetalStatus.Ok)
                    {
                        outCount = gpuOutCount;
                        outPrim = !NeedsTopologyExpansion(topology)
                            ? ToMetalPrimitive(topology)
                            : (topology == PrimitiveTopology.LineLoop ? RbxMetalPrimitive.Line : RbxMetalPrimitive.Triangle);
                        isUInt32 = gpuUInt32;
                        outBuffer = dstBuf;
                        outOffset = dstOff;
                        TrackActiveBuffer(srcBuffer);
                        TrackActiveBuffer(dstBuf);
                        // BufferConvertIndices dispatches an internal compute kernel that overwrites
                        // Metal 4 csArgTable4 slots; force compute stage rebind unconditionally.
                        InvalidateComputeStageCache();
                        return true;
                    }
                }
            }
        }

        bool flushedInRead = IsBufferUsedInActiveCmd(srcBuffer);
        byte[] raw = EnsureScratchRaw((int)srcBytes);
        fixed (byte* rp = raw)
        {
            if (MetalRhiNative.BufferRead(_device, srcBuffer, srcByteOffset, (nint)rp, srcBytes) != (int)RbxMetalStatus.Ok)
            {
                return false;
            }
            if (flushedInRead)
            {
                NotifyCommandBufferCommitted();
            }
        }

        uint restartKey = srcType switch
        {
            IndexType.UByte => (uint)_primitiveRestartIndex & 0xFFu,
            IndexType.UShort => (uint)_primitiveRestartIndex & 0xFFFFu,
            _ => (uint)_primitiveRestartIndex,
        };

        uint[] srcIdx = EnsureScratchSrc(indexCount);
        for (int i = 0; i < indexCount; i++)
        {
            uint val = srcType switch
            {
                IndexType.UByte => raw[i],
                IndexType.UShort => BitConverter.ToUInt16(raw, i * 2),
                _ => BitConverter.ToUInt32(raw, i * 4),
            };
            if (hasRestart && !NeedsTopologyExpansion(topology) && val == restartKey)
            {
                val = 0xFFFFFFFFu;
            }
            srcIdx[i] = val;
        }

        if (!NeedsTopologyExpansion(topology))
        {
            outCount = indexCount;
            ulong bytes = (ulong)outCount * 4ul;
            if (!AllocScratchIndexSlice(bytes, out ulong dstBuf, out ulong dstOff)) return false;
            fixed (uint* p = srcIdx)
            {
                MetalRhiNative.BufferWrite(_device, dstBuf, dstOff, (nint)p, bytes);
            }
            TrackActiveBuffer(dstBuf);
            outBuffer = dstBuf;
            outOffset = dstOff;
            return true;
        }

        outPrim = topology == PrimitiveTopology.LineLoop ? RbxMetalPrimitive.Line : RbxMetalPrimitive.Triangle;
        int maxCount = GetExpandedIndexCount(topology, indexCount);
        if (maxCount <= 0) return false;
        uint[] expanded = EnsureScratchExp(maxCount);
        outCount = FillExpandedIndices(topology, srcIdx, 0, indexCount, hasRestart, restartKey, expanded);
        if (outCount <= 0) return false;

        ulong expBytes = (ulong)outCount * 4ul;
        if (!AllocScratchIndexSlice(expBytes, out ulong expDstBuf, out ulong expDstOff)) return false;
        fixed (uint* p = expanded)
        {
            MetalRhiNative.BufferWrite(_device, expDstBuf, expDstOff, (nint)p, expBytes);
        }
        TrackActiveBuffer(expDstBuf);
        outBuffer = expDstBuf;
        outOffset = expDstOff;
        return true;
    }

    private static int FillExpandedIndices(
        PrimitiveTopology topology,
        uint[] src,
        int baseVertex,
        int count,
        bool hasRestart,
        uint restartKey,
        uint[] dst)
    {
        int w = 0;

        if (!hasRestart || src == null)
        {
            EmitExpandedSegment(topology, src, baseVertex, 0, count, dst, ref w);
            return w;
        }

        int segStart = 0;
        while (segStart < count)
        {
            while (segStart < count && src[segStart] == restartKey)
            {
                segStart++;
            }
            if (segStart >= count) break;
            int segEnd = segStart;
            while (segEnd < count && src[segEnd] != restartKey)
            {
                segEnd++;
            }
            EmitExpandedSegment(topology, src, baseVertex, segStart, segEnd - segStart, dst, ref w);
            segStart = segEnd + 1;
        }
        return w;

        static void EmitExpandedSegment(PrimitiveTopology topo, uint[] srcArr, int baseV, int segStart, int segLen, uint[] outArr, ref int writePos)
        {
            uint SegAt(int localIdx) => srcArr != null ? srcArr[segStart + localIdx] : (uint)(baseV + segStart + localIdx);
            switch (topo)
            {
                case PrimitiveTopology.Quads:
                    for (int i = 0; i + 3 < segLen && writePos + 6 <= outArr.Length; i += 4)
                    {
                        outArr[writePos++] = SegAt(i); outArr[writePos++] = SegAt(i + 1); outArr[writePos++] = SegAt(i + 2);
                        outArr[writePos++] = SegAt(i); outArr[writePos++] = SegAt(i + 2); outArr[writePos++] = SegAt(i + 3);
                    }
                    break;
                case PrimitiveTopology.QuadStrip:
                    for (int i = 0; i + 3 < segLen && writePos + 6 <= outArr.Length; i += 2)
                    {
                        outArr[writePos++] = SegAt(i); outArr[writePos++] = SegAt(i + 1); outArr[writePos++] = SegAt(i + 3);
                        outArr[writePos++] = SegAt(i); outArr[writePos++] = SegAt(i + 3); outArr[writePos++] = SegAt(i + 2);
                    }
                    break;
                case PrimitiveTopology.TriangleFan:
                case PrimitiveTopology.Polygon:
                    for (int i = 1; i + 1 < segLen && writePos + 3 <= outArr.Length; i++)
                    {
                        outArr[writePos++] = SegAt(0); outArr[writePos++] = SegAt(i); outArr[writePos++] = SegAt(i + 1);
                    }
                    break;
                case PrimitiveTopology.LineLoop:
                    if (segLen > 1)
                    {
                        for (int i = 0; i < segLen && writePos + 2 <= outArr.Length; i++)
                        {
                            outArr[writePos++] = SegAt(i);
                            outArr[writePos++] = SegAt((i + 1) % segLen);
                        }
                    }
                    break;
            }
        }
    }

    public void SetAlphaTest(bool enable, float reference, CompareOp op) { _ = enable; _ = reference; _ = op; }
    public void SetBlendState(AdvancedBlendDescriptor blend) => _ = blend;

    public void SetBlendState(int index, BlendDescriptor blend)
    {
        if ((uint)index >= MaxColorTargets) return;
        ref BlendDescriptor prev = ref _blends[index];
        bool pipeChanged = prev.Enable != blend.Enable ||
                           prev.ColorOp != blend.ColorOp ||
                           prev.ColorSrcFactor != blend.ColorSrcFactor ||
                           prev.ColorDstFactor != blend.ColorDstFactor ||
                           prev.AlphaOp != blend.AlphaOp ||
                           prev.AlphaSrcFactor != blend.AlphaSrcFactor ||
                           prev.AlphaDstFactor != blend.AlphaDstFactor;
        if (pipeChanged)
        {
            prev = blend;
            _stateDirty = true;
            _blendKeyDirty = true;
        }
        static bool UsesConstantBlendFactor(BlendFactor f) =>
            f is BlendFactor.ConstantColor or BlendFactor.OneMinusConstantColor
              or BlendFactor.ConstantAlpha or BlendFactor.OneMinusConstantAlpha;
        static bool UsesConstantBlend(in BlendDescriptor b) =>
            b.Enable &&
            (UsesConstantBlendFactor(b.ColorSrcFactor) ||
             UsesConstantBlendFactor(b.ColorDstFactor) ||
             UsesConstantBlendFactor(b.AlphaSrcFactor) ||
             UsesConstantBlendFactor(b.AlphaDstFactor));
        bool updateBlendColor = UsesConstantBlend(in blend);
        if (!updateBlendColor && index == 0)
        {
            bool otherUsesConst = false;
            for (int i = 1; i < MaxColorTargets; i++)
            {
                if (UsesConstantBlend(in _blends[i]))
                {
                    otherUsesConst = true;
                    break;
                }
            }
            updateBlendColor = !otherUsesConst;
        }
        if (updateBlendColor)
        {
            ColorF c = blend.BlendConstant;
            if (_blendColor.Red != c.Red || _blendColor.Green != c.Green ||
                _blendColor.Blue != c.Blue || _blendColor.Alpha != c.Alpha)
            {
                _blendColor = c;
                _blendColorDirty = true;
            }
        }
    }

    public void SetDepthBias(PolygonModeMask enables, float factor, float units, float clamp)
    {
        if (_biasMask == enables && _biasFactor == factor && _biasUnits == units && _biasClamp == clamp)
        {
            return;
        }
        _biasMask = enables;
        _biasFactor = factor;
        _biasUnits = units;
        _biasClamp = clamp;
        _rasterizerDirty = true;
    }

    public void SetDepthClamp(bool clamp)
    {
        if (_depthClamp == clamp) return;
        _depthClamp = clamp;
        _rasterizerDirty = true;
    }

    public void SetDepthMode(DepthMode mode) => _ = mode;

    public void SetDepthTest(DepthTestDescriptor depthTest)
    {
        if (_depthTest.TestEnable == depthTest.TestEnable &&
            _depthTest.WriteEnable == depthTest.WriteEnable &&
            _depthTest.Func == depthTest.Func)
        {
            return;
        }
        _depthTest = depthTest;
        _depthStencilDirty = true;
    }

    public void SetFaceCulling(bool enable, Face face)
    {
        if (_cullEnable == enable && (!enable || _cullFace == face))
        {
            return;
        }
        _cullEnable = enable;
        _cullFace = face;
        _rasterizerDirty = true;
    }

    public void SetFrontFace(FrontFace frontFace)
    {
        if (_frontFace == frontFace) return;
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
        if ((uint)binding < MaxImageSlots)
        {
            bool isCompute = stage == ShaderStage.Compute;
            var imgSlots = isCompute ? _computeImages : _images;
            var imgArrSlots = isCompute ? _computeImageArrays : _imageArrays;
            var bufImgSlots = isCompute ? _computeBufferImages : _bufferImages;
            var bufImgArrSlots = isCompute ? _computeBufferImageArrays : _bufferImageArrays;
            bool changed = false;

            if (texture is MetalTextureBuffer mtb)
            {
                MetalTextureBuffer prevBuf = bufImgSlots[binding];
                MetalImageArray prevBufArr = bufImgArrSlots[binding];
                if (ReferenceEquals(prevBuf, mtb) && prevBufArr == null)
                {
                    return;
                }
                if (!ReferenceEquals(prevBuf, mtb))
                {
                    prevBuf?.RemoveDirectBindRef();
                    mtb.AddDirectBindRef();
                }
                if (prevBufArr != null)
                {
                    if (isCompute) _cmpSet3ArrCount = Math.Max(0, _cmpSet3ArrCount - 1);
                    else _gfxSet3ArrCount = Math.Max(0, _gfxSet3ArrCount - 1);
                }
                bufImgSlots[binding] = mtb;
                bufImgArrSlots[binding] = null;
                changed = true;
            }
            else if (texture != null)
            {
                ITexture prevTex = imgSlots[binding];
                MetalImageArray prevArr = imgArrSlots[binding];
                if (ReferenceEquals(prevTex, texture) && prevArr == null)
                {
                    return;
                }
                if (prevArr != null)
                {
                    if (isCompute) _cmpSet3ArrCount = Math.Max(0, _cmpSet3ArrCount - 1);
                    else _gfxSet3ArrCount = Math.Max(0, _gfxSet3ArrCount - 1);
                }
                imgSlots[binding] = texture;
                imgArrSlots[binding] = null;
                changed = true;
            }
            else
            {
                if (imgSlots[binding] != null || imgArrSlots[binding] != null)
                {
                    if (imgArrSlots[binding] != null)
                    {
                        if (isCompute) _cmpSet3ArrCount = Math.Max(0, _cmpSet3ArrCount - 1);
                        else _gfxSet3ArrCount = Math.Max(0, _gfxSet3ArrCount - 1);
                    }
                    imgSlots[binding] = null;
                    imgArrSlots[binding] = null;
                    changed = true;
                }
                MetalTextureBuffer prevBuf = bufImgSlots[binding];
                if (prevBuf != null || bufImgArrSlots[binding] != null)
                {
                    prevBuf?.RemoveDirectBindRef();
                    if (bufImgArrSlots[binding] != null)
                    {
                        if (isCompute) _cmpSet3ArrCount = Math.Max(0, _cmpSet3ArrCount - 1);
                        else _gfxSet3ArrCount = Math.Max(0, _gfxSet3ArrCount - 1);
                    }
                    bufImgSlots[binding] = null;
                    bufImgArrSlots[binding] = null;
                    changed = true;
                }
            }

            if (changed)
            {
                if (isCompute) _cmpImgSlotVersion[binding] = ++_cmpImgVersion;
                else _gfxImgSlotVersion[binding] = ++_gfxImgVersion;
                _stageResourcesVersion++;
            }
        }
    }

    public void SetImageArray(ShaderStage stage, int binding, IImageArray array)
    {
        if ((uint)binding < MaxImageSlots)
        {
            var typed = array as MetalImageArray;
            bool isCompute = stage == ShaderStage.Compute;
            var imgArrSlots = isCompute ? _computeImageArrays : _imageArrays;
            var bufImgArrSlots = isCompute ? _computeBufferImageArrays : _bufferImageArrays;
            bool changed = false;

            if (typed != null && typed.IsBuffer)
            {
                MetalImageArray prev = bufImgArrSlots[binding];
                if (ReferenceEquals(prev, typed)) return;
                if (prev == null)
                {
                    if (isCompute) _cmpSet3ArrCount++;
                    else _gfxSet3ArrCount++;
                }
                bufImgArrSlots[binding] = typed;
                changed = true;
            }
            else if (typed != null)
            {
                MetalImageArray prev = imgArrSlots[binding];
                if (ReferenceEquals(prev, typed)) return;
                if (prev == null)
                {
                    if (isCompute) _cmpSet3ArrCount++;
                    else _gfxSet3ArrCount++;
                }
                imgArrSlots[binding] = typed;
                changed = true;
            }
            else
            {
                if (imgArrSlots[binding] != null)
                {
                    imgArrSlots[binding] = null;
                    if (isCompute) _cmpSet3ArrCount = Math.Max(0, _cmpSet3ArrCount - 1);
                    else _gfxSet3ArrCount = Math.Max(0, _gfxSet3ArrCount - 1);
                    changed = true;
                }
                if (bufImgArrSlots[binding] != null)
                {
                    bufImgArrSlots[binding] = null;
                    if (isCompute) _cmpSet3ArrCount = Math.Max(0, _cmpSet3ArrCount - 1);
                    else _gfxSet3ArrCount = Math.Max(0, _gfxSet3ArrCount - 1);
                    changed = true;
                }
            }

            if (changed)
            {
                if (isCompute) _cmpImgSlotVersion[binding] = ++_cmpImgVersion;
                else _gfxImgSlotVersion[binding] = ++_gfxImgVersion;
                _stageResourcesVersion++;
            }
        }
    }

    public void SetImageArraySeparate(ShaderStage stage, int setIndex, IImageArray array)
    {
        if (setIndex < 4) return;
        int slot = setIndex - 4;
        if ((uint)slot < 8u)
        {
            var typed = array as MetalImageArray;
            if (stage == ShaderStage.Compute)
            {
                if (ReferenceEquals(_computeSeparateImageArrays[slot], typed)) return;
                _computeSeparateImageArrays[slot] = typed;
                _cmpExtraSetVersion[slot]++;
            }
            else
            {
                if (ReferenceEquals(_separateImageArrays[slot], typed)) return;
                _separateImageArrays[slot] = typed;
                _gfxExtraSetVersion[slot]++;
            }
            _stageResourcesVersion++;
        }
    }

    public void SetLineParameters(float width, bool smooth) { _ = width; _ = smooth; }
    public void SetLogicOpState(bool enable, LogicalOp op) { _ = enable; _ = op; }

    public void SetMultisampleState(MultisampleDescriptor multisample)
    {
        if (_multisample.AlphaToCoverageEnable == multisample.AlphaToCoverageEnable &&
            _multisample.AlphaToOneEnable == multisample.AlphaToOneEnable)
        {
            return;
        }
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
        if (_polygonMode == frontMode) return;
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
        if (ReferenceEquals(_program, program)) return;
        _program = program as MetalProgram;
        if (_program != null)
        {
            _program.HintPreferredFlipVertY(!_viewportFlippedY);
            _program.HintPreferredPointTopology(_topology == PrimitiveTopology.Points);
            _program.MarkUsed(_renderer.CurrentFrame);
            // Promote deferred-cache shaders immediately on SetProgram (warm_bump) so
            // compilation overlaps with CPU state setup before DrawIndexed / DispatchCompute.
            if (_program.IsAsyncCompileEnabled || (_program.IsDeferredCache && !_program.IsNativeReady))
            {
                _program.EnsureNativeReady(blocking: false);
            }
        }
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
                _blendKeyDirty = true;
            }
        }
        for (int i = n; i < MaxColorTargets; i++)
        {
            if (_colorWriteMasks[i] != 0xFu)
            {
                _colorWriteMasks[i] = 0xFu;
                _stateDirty = true;
                _blendKeyDirty = true;
            }
        }
    }

    public void SetRenderTargets(Span<ITexture> colors, ITexture depthStencil)
    {
        if (HasPendingClears)
        {
            FlushPendingClears();
        }
        bool changed = !ReferenceEquals(_depthStencilTarget, depthStencil);
        if (!changed)
        {
            for (int i = 0; i < MaxColorTargets; i++)
            {
                MetalTexture next = i < colors.Length ? colors[i] as MetalTexture : null;
                if (!ReferenceEquals(_colorTargets[i], next))
                {
                    changed = true;
                    break;
                }
            }
        }

        if (changed)
        {
            // Close the active pass BEFORE replacing _colorTargets/_depthStencilTarget so
            // CompleteCurrentPassAsyncState marks the previous pass's attachments, not the new ones.
            EndActiveRenderPass();
            for (int i = 0; i < MaxColorTargets; i++)
            {
                _colorTargets[i] = i < colors.Length ? colors[i] as MetalTexture : null;
            }
            _depthStencilTarget = depthStencil as MetalTexture;
            _stateDirty = true;
            _rtFmtKeyDirty = true;
        }
    }

    public void SetScissors(ReadOnlySpan<Rectangle<int>> regions)
    {
        int n = Math.Min(regions.Length, _scissors.Length);
        if (n <= 0) return;
        bool changed = n != _scissorCount;
        for (int i = 0; i < n; i++)
        {
            int x = regions[i].X;
            int y = regions[i].Y;
            int w = regions[i].Width;
            int h = regions[i].Height;
            if (x < 0)
            {
                w += x;
                x = 0;
            }
            if (y < 0)
            {
                h += y;
                y = 0;
            }
            var next = new RbxMetalScissor
            {
                X = (uint)x,
                Y = (uint)y,
                Width = (uint)Math.Max(0, w),
                Height = (uint)Math.Max(0, h),
            };
            ref RbxMetalScissor prev = ref _scissors[i];
            if (prev.X != next.X || prev.Y != next.Y || prev.Width != next.Width || prev.Height != next.Height)
            {
                prev = next;
                changed = true;
            }
        }
        if (!changed) return;
        _scissorCount = n;
        _primaryScissorEmpty = _scissors[0].Width == 0u || _scissors[0].Height == 0u;
        _scissorsDirty = true;
    }

    public void SetStencilTest(StencilTestDescriptor stencilTest)
    {
        if (_stencilTest.TestEnable == stencilTest.TestEnable &&
            (!stencilTest.TestEnable ||
             (_stencilTest.FrontFunc == stencilTest.FrontFunc &&
              _stencilTest.FrontSFail == stencilTest.FrontSFail &&
              _stencilTest.FrontDpFail == stencilTest.FrontDpFail &&
              _stencilTest.FrontDpPass == stencilTest.FrontDpPass &&
              _stencilTest.FrontFuncMask == stencilTest.FrontFuncMask &&
              _stencilTest.FrontMask == stencilTest.FrontMask &&
              _stencilTest.FrontFuncRef == stencilTest.FrontFuncRef &&
              _stencilTest.BackFunc == stencilTest.BackFunc &&
              _stencilTest.BackSFail == stencilTest.BackSFail &&
              _stencilTest.BackDpFail == stencilTest.BackDpFail &&
              _stencilTest.BackDpPass == stencilTest.BackDpPass &&
              _stencilTest.BackFuncMask == stencilTest.BackFuncMask &&
              _stencilTest.BackMask == stencilTest.BackMask &&
              _stencilTest.BackFuncRef == stencilTest.BackFuncRef)))
        {
            return;
        }
        _stencilTest = stencilTest;
        _depthStencilDirty = true;
    }

    public void SetStorageBuffers(ReadOnlySpan<BufferAssignment> buffers)
    {
        long nextVer = _ssboVersion + 1;
        bool dirty = false;
        for (int i = 0; i < buffers.Length; i++)
        {
            int binding = buffers[i].Binding;
            if ((uint)binding < MaxStorageSlots)
            {
                BufferRange next = buffers[i].Range;
                ref BufferRange prev = ref _storageBuffers[binding];
                if (prev.Handle != next.Handle || prev.Offset != next.Offset || prev.Size != next.Size)
                {
                    prev = next;
                    _ssboSlotVersion[binding] = nextVer;
                    dirty = true;
                }
            }
        }
        if (dirty)
        {
            _ssboVersion = nextVer;
            _stageResourcesVersion++;
        }
    }

    public void SetTextureAndSampler(ShaderStage stage, int binding, ITexture texture, ISampler sampler)
    {
        if ((uint)binding < MaxTextureSlots)
        {
            var ms = sampler as MetalSampler;
            bool isCompute = stage == ShaderStage.Compute;
            var texSlots = isCompute ? _computeTextures : _textures;
            var texArrSlots = isCompute ? _computeTextureArrays : _textureArrays;
            var bufTexSlots = isCompute ? _computeBufferTextures : _bufferTextures;
            var bufTexArrSlots = isCompute ? _computeBufferTextureArrays : _bufferTextureArrays;
            bool changed = false;

            if (texture is MetalTextureBuffer mtb)
            {
                MetalTextureBuffer prevBuf = bufTexSlots[binding];
                MetalTextureArray prevBufArr = bufTexArrSlots[binding];
                if (ReferenceEquals(prevBuf, mtb) && prevBufArr == null)
                {
                    return;
                }
                if (!ReferenceEquals(prevBuf, mtb))
                {
                    prevBuf?.RemoveDirectBindRef();
                    mtb.AddDirectBindRef();
                }
                if (prevBufArr != null)
                {
                    if (isCompute) _cmpSet2ArrCount = Math.Max(0, _cmpSet2ArrCount - 1);
                    else _gfxSet2ArrCount = Math.Max(0, _gfxSet2ArrCount - 1);
                }
                bufTexSlots[binding] = mtb;
                bufTexArrSlots[binding] = null;
                changed = true;
            }
            else if (texture != null || ms != null)
            {
                var prev = texSlots[binding];
                MetalTextureArray prevArr = texArrSlots[binding];
                if (ReferenceEquals(prev.Texture, texture) && ReferenceEquals(prev.Sampler, ms) && prevArr == null)
                {
                    return;
                }
                if (prevArr != null)
                {
                    if (isCompute) _cmpSet2ArrCount = Math.Max(0, _cmpSet2ArrCount - 1);
                    else _gfxSet2ArrCount = Math.Max(0, _gfxSet2ArrCount - 1);
                }
                texSlots[binding] = (texture, ms);
                texArrSlots[binding] = null;
                changed = true;
            }
            else
            {
                var prev = texSlots[binding];
                MetalTextureArray prevArr = texArrSlots[binding];
                if (prev.Texture != null || prev.Sampler != null || prevArr != null)
                {
                    if (prevArr != null)
                    {
                        if (isCompute) _cmpSet2ArrCount = Math.Max(0, _cmpSet2ArrCount - 1);
                        else _gfxSet2ArrCount = Math.Max(0, _gfxSet2ArrCount - 1);
                    }
                    texSlots[binding] = default;
                    texArrSlots[binding] = null;
                    changed = true;
                }
                MetalTextureBuffer prevBuf = bufTexSlots[binding];
                MetalTextureArray prevBufArr = bufTexArrSlots[binding];
                if (prevBuf != null || prevBufArr != null)
                {
                    prevBuf?.RemoveDirectBindRef();
                    if (prevBufArr != null)
                    {
                        if (isCompute) _cmpSet2ArrCount = Math.Max(0, _cmpSet2ArrCount - 1);
                        else _gfxSet2ArrCount = Math.Max(0, _gfxSet2ArrCount - 1);
                    }
                    bufTexSlots[binding] = null;
                    bufTexArrSlots[binding] = null;
                    changed = true;
                }
            }

            if (changed)
            {
                if (isCompute) _cmpTexSlotVersion[binding] = ++_cmpTexVersion;
                else _gfxTexSlotVersion[binding] = ++_gfxTexVersion;
                _stageResourcesVersion++;
            }
        }
    }

    public void SetTextureArray(ShaderStage stage, int binding, ITextureArray array)
    {
        if ((uint)binding < MaxTextureSlots)
        {
            var typed = array as MetalTextureArray;
            bool isCompute = stage == ShaderStage.Compute;
            var texArrSlots = isCompute ? _computeTextureArrays : _textureArrays;
            var bufTexArrSlots = isCompute ? _computeBufferTextureArrays : _bufferTextureArrays;
            bool changed = false;

            if (typed != null && typed.IsBuffer)
            {
                MetalTextureArray prev = bufTexArrSlots[binding];
                if (ReferenceEquals(prev, typed)) return;
                if (prev == null)
                {
                    if (isCompute) _cmpSet2ArrCount++;
                    else _gfxSet2ArrCount++;
                }
                bufTexArrSlots[binding] = typed;
                changed = true;
            }
            else if (typed != null)
            {
                MetalTextureArray prev = texArrSlots[binding];
                if (ReferenceEquals(prev, typed)) return;
                if (prev == null)
                {
                    if (isCompute) _cmpSet2ArrCount++;
                    else _gfxSet2ArrCount++;
                }
                texArrSlots[binding] = typed;
                changed = true;
            }
            else
            {
                if (texArrSlots[binding] != null)
                {
                    texArrSlots[binding] = null;
                    if (isCompute) _cmpSet2ArrCount = Math.Max(0, _cmpSet2ArrCount - 1);
                    else _gfxSet2ArrCount = Math.Max(0, _gfxSet2ArrCount - 1);
                    changed = true;
                }
                if (bufTexArrSlots[binding] != null)
                {
                    bufTexArrSlots[binding] = null;
                    if (isCompute) _cmpSet2ArrCount = Math.Max(0, _cmpSet2ArrCount - 1);
                    else _gfxSet2ArrCount = Math.Max(0, _gfxSet2ArrCount - 1);
                    changed = true;
                }
            }

            if (changed)
            {
                if (isCompute) _cmpTexSlotVersion[binding] = ++_cmpTexVersion;
                else _gfxTexSlotVersion[binding] = ++_gfxTexVersion;
                _stageResourcesVersion++;
            }
        }
    }

    public void SetTextureArraySeparate(ShaderStage stage, int setIndex, ITextureArray array)
    {
        if (setIndex < 4) return;
        int slot = setIndex - 4;
        if ((uint)slot < 8u)
        {
            var typed = array as MetalTextureArray;
            if (stage == ShaderStage.Compute)
            {
                if (ReferenceEquals(_computeSeparateTextureArrays[slot], typed)) return;
                _computeSeparateTextureArrays[slot] = typed;
                _cmpExtraSetVersion[slot]++;
            }
            else
            {
                if (ReferenceEquals(_separateTextureArrays[slot], typed)) return;
                _separateTextureArrays[slot] = typed;
                _gfxExtraSetVersion[slot]++;
            }
            _stageResourcesVersion++;
        }
    }

    public void SetUniformBuffers(ReadOnlySpan<BufferAssignment> buffers)
    {
        long nextVer = _uboVersion + 1;
        bool dirty = false;
        for (int i = 0; i < buffers.Length; i++)
        {
            int binding = buffers[i].Binding;
            if ((uint)binding < MaxUniformSlots)
            {
                BufferRange next = buffers[i].Range;
                ref BufferRange prev = ref _uniformBuffers[binding];
                if (prev.Handle != next.Handle || prev.Offset != next.Offset || prev.Size != next.Size)
                {
                    prev = next;
                    _uboSlotVersion[binding] = nextVer;
                    dirty = true;
                }
            }
        }
        if (dirty)
        {
            _uboVersion = nextVer;
            _stageResourcesVersion++;
        }
    }

    public void SetUserClipDistance(int index, bool enableClip) { _ = index; _ = enableClip; }

    public void SetVertexAttribs(ReadOnlySpan<VertexAttribDescriptor> vertexAttribs)
    {
        int n = Math.Min(vertexAttribs.Length, _vertexAttribs.Length);
        bool changed = n != _vertexAttribCount;
        bool slotsChanged = changed;
        if (!changed)
        {
            for (int i = 0; i < n; i++)
            {
                ref readonly VertexAttribDescriptor a = ref vertexAttribs[i];
                ref readonly VertexAttribDescriptor b = ref _vertexAttribs[i];
                if (a.BufferIndex != b.BufferIndex || a.IsZero != b.IsZero)
                {
                    changed = true;
                    slotsChanged = true;
                    break;
                }
                if (a.Offset != b.Offset || a.Format != b.Format)
                {
                    changed = true;
                }
            }
        }
        if (!changed) return;

        for (int i = 0; i < n; i++)
        {
            _vertexAttribs[i] = vertexAttribs[i];
        }
        _vertexAttribCount = n;
        _stateDirty = true;
        _vtxKeyDirty = true;
        if (slotsChanged) _vertexBuffersDirty = true;
    }

    public void SetVertexBuffers(ReadOnlySpan<VertexBufferDescriptor> vertexBuffers)
    {
        int n = Math.Min(vertexBuffers.Length, _vertexBuffers.Length);
        bool layoutChanged = n != _vertexBufferCount;
        bool bindingChanged = layoutChanged;

        int overlap = Math.Min(n, _vertexBufferCount);
        for (int i = 0; i < overlap; i++)
        {
            ref readonly VertexBufferDescriptor next = ref vertexBuffers[i];
            ref readonly VertexBufferDescriptor prev = ref _vertexBuffers[i];
            if (next.Stride != prev.Stride || next.Divisor != prev.Divisor)
            {
                layoutChanged = true;
                bindingChanged = true;
            }
            else if (next.Buffer.Handle != prev.Buffer.Handle || next.Buffer.Offset != prev.Buffer.Offset)
            {
                bindingChanged = true;
            }
        }
        for (int i = 0; i < n; i++)
        {
            _vertexBuffers[i] = vertexBuffers[i];
        }
        _vertexBufferCount = n;
        if (layoutChanged)
        {
            _stateDirty = true;
            _vtxKeyDirty = true;
        }
        if (bindingChanged) _vertexBuffersDirty = true;
    }

    public void SetViewports(ReadOnlySpan<Viewport> viewports)
    {
        int n = Math.Min(viewports.Length, _viewports.Length);
        if (n <= 0) return;
        bool flippedY = viewports[0].Region.Height < 0f;
        if (flippedY != _viewportFlippedY)
        {
            _viewportFlippedY = flippedY;
            _stateDirty = true;
        }
        bool changed = n != _viewportCount;
        for (int i = 0; i < n; i++)
        {
            var r = viewports[i].Region;
            float vx = r.Width < 0f ? r.X + r.Width : r.X;
            float vy = r.Height < 0f ? r.Y + r.Height : r.Y;
            var next = new RbxMetalViewport
            {
                X = vx,
                Y = vy,
                Width = Math.Max(1f, Math.Abs(r.Width)),
                Height = Math.Max(1f, Math.Abs(r.Height)),
                ZNear = viewports[i].DepthNear,
                ZFar = viewports[i].DepthFar,
            };
            ref RbxMetalViewport prev = ref _viewports[i];
            if (prev.X != next.X || prev.Y != next.Y || prev.Width != next.Width ||
                prev.Height != next.Height || prev.ZNear != next.ZNear || prev.ZFar != next.ZFar)
            {
                prev = next;
                changed = true;
            }
        }
        if (!changed) return;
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
        for (int i = 0; i < MaxTextureSlots; i++)
        {
            _textures[i] = default;
            _computeTextures[i] = default;
            _bufferTextures[i]?.RemoveDirectBindRef();
            _bufferTextures[i] = null;
            _computeBufferTextures[i]?.RemoveDirectBindRef();
            _computeBufferTextures[i] = null;
            _textureArrays[i] = null;
            _computeTextureArrays[i] = null;
            _bufferTextureArrays[i] = null;
            _computeBufferTextureArrays[i] = null;
        }
        for (int i = 0; i < MaxImageSlots; i++)
        {
            _images[i] = null;
            _computeImages[i] = null;
            _bufferImages[i]?.RemoveDirectBindRef();
            _bufferImages[i] = null;
            _computeBufferImages[i]?.RemoveDirectBindRef();
            _computeBufferImages[i] = null;
            _imageArrays[i] = null;
            _computeImageArrays[i] = null;
            _bufferImageArrays[i] = null;
            _computeBufferImageArrays[i] = null;
        }
        _gfxSet2ArrCount = 0;
        _gfxSet3ArrCount = 0;
        _cmpSet2ArrCount = 0;
        _cmpSet3ArrCount = 0;
        for (int i = 0; i < ScratchRingCount; i++)
        {
            ulong scratch = Interlocked.Exchange(ref _scratchRingHandles[i], 0);
            _scratchRingCaps[i] = 0;
            if (scratch != 0)
            {
                MetalRhiNative.BufferDestroy(_device, scratch);
            }
        }
        ulong quadBuf = Interlocked.Exchange(ref _staticQuadIdxHandle, 0);
        if (quadBuf != 0)
        {
            MetalRhiNative.BufferDestroy(_device, quadBuf);
        }
        ulong quadStripBuf = Interlocked.Exchange(ref _staticQuadStripIdxHandle, 0);
        if (quadStripBuf != 0)
        {
            MetalRhiNative.BufferDestroy(_device, quadStripBuf);
        }
        ulong triFanBuf = Interlocked.Exchange(ref _staticTriFanIdxHandle, 0);
        if (triFanBuf != 0)
        {
            MetalRhiNative.BufferDestroy(_device, triFanBuf);
        }
    }
}
