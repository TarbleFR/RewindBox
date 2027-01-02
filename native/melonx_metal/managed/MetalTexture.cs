// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Threading;
using Ryujinx.Common.Logging;
using Ryujinx.Common.Memory;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

internal sealed class MetalTextureAsyncState
{
    // Render thread only (matches Vulkan TextureStorage async regeneration tracking).
    // Frame 0 means "never".
    private bool _hasCompleteRenderPass;
    private bool _isPresentationTarget;
    private ulong _asyncPassFrame;
    private bool _asyncPassPrevious;
    private ulong _asyncClearFrame;
    private bool _asyncClearPrevious;
    private bool _isPipelinedRegenerated;
    private ulong _clearConsumedFrame;
    private ulong _lastRejectedClearFrame;
    private uint _lastRejectedClearCode;
    private int _inBindlessArray;
    private int _hasCpuFullUpload;

    internal bool HasCompleteRenderPass => _hasCompleteRenderPass;
    internal bool IsPresentationTarget => _isPresentationTarget;
    internal bool InBindlessArray => Volatile.Read(ref _inBindlessArray) != 0;
    internal bool IsCpuUploadedStatic => Volatile.Read(ref _hasCpuFullUpload) != 0 && !_hasCompleteRenderPass && _asyncPassFrame == 0;

    internal void MarkPresentationTarget() => _isPresentationTarget = true;
    internal void MarkRenderPassComplete() => _hasCompleteRenderPass = true;
    internal void MarkInBindlessArray() => Volatile.Write(ref _inBindlessArray, 1);
    internal void NoteCpuFullUpload() => Volatile.Write(ref _hasCpuFullUpload, 1);

    internal void NoteClearConsumed(ulong frame)
    {
        if (_clearConsumedFrame == 0)
        {
            _clearConsumedFrame = frame;
        }
    }

    internal void NoteAsyncPass(ulong frame, bool markClearConsumed = true)
    {
        Volatile.Write(ref _hasCpuFullUpload, 0);
        if (markClearConsumed && _clearConsumedFrame == 0)
        {
            _clearConsumedFrame = frame;
        }
        if (_asyncPassFrame != frame)
        {
            _asyncPassPrevious = _asyncPassFrame != 0 && _asyncPassFrame + 1 == frame;
            _asyncPassFrame = frame;
        }
    }

    internal void NoteAsyncFullClear(ulong frame)
    {
        Volatile.Write(ref _hasCpuFullUpload, 0);
        _clearConsumedFrame = 0;
        if (_asyncClearFrame != frame)
        {
            bool consecutive = _asyncClearFrame != 0 && _asyncClearFrame + 1 == frame;
            _asyncClearPrevious = consecutive;
            if (consecutive)
            {
                _isPipelinedRegenerated = true;
            }
            _asyncClearFrame = frame;
        }
    }

    internal void NoteClearRejected(ulong frame, uint reasonCode)
    {
        _lastRejectedClearFrame = frame;
        _lastRejectedClearCode = reasonCode;
    }

    internal bool AsyncPassInPreviousFrame(ulong frame)
    {
        return _asyncPassFrame == frame
            ? _asyncPassPrevious
            : (_asyncPassFrame != 0 && _asyncPassFrame + 1 == frame);
    }

    internal bool AsyncClearedWholeIn(ulong frame)
    {
        return frame != 0 && _asyncClearFrame == frame;
    }

    internal bool AsyncClearedEveryFramePipelined(ulong frame)
    {
        // Double-buffered engines (e.g. SSBU) clear Frame N+1's offscreen scene color/depth and
        // often start its first opaque pass before Window.Present(Frame N) increments AsyncFrame,
        // leaving _asyncClearFrame == frame - 1 with _clearConsumedFrame == frame - 1 (or
        // _asyncClearFrame == frame - 2 when two queued presents drain back-to-back during an
        // Assist Trophy / Final Smash summon freeze-frame after the opaque pass already stamped
        // _clearConsumedFrame).
        // - For delta == 1: proven consecutive per-frame clearing (_asyncClearPrevious ||
        //   _isPipelinedRegenerated) unblocks both steady gameplay and post-cut-in transitions
        //   while keeping one-shot caches and periodic bakes strictly held.
        // - For delta == 2: _isPipelinedRegenerated is already gated in ClassifyOffscreenFramebuffer
        //   to large non-square 2D non-swapchain targets proven cleared every frame; do not require
        //   _clearConsumedFrame == 0/frame (which forced 31 Lyn VFX shaders into a 3.66 s strict
        //   sync hold on cd8/2). Real pauses (delta >= 3), swapchains, square shadows, bloom/tonemap
        //   feedback (_isPipelinedRegenerated == false), and small/non-2D targets stay strict.
        if (frame <= 1 || _asyncClearFrame == 0 || frame <= _asyncClearFrame)
        {
            return false;
        }
        ulong delta = frame - _asyncClearFrame;
        if (delta == 1ul)
        {
            return _asyncClearPrevious || _isPipelinedRegenerated;
        }
        if (delta == 2ul)
        {
            return _isPipelinedRegenerated;
        }
        return false;
    }

    internal uint GetClearFrameDelta(ulong frame)
    {
        if (_asyncClearFrame == 0) return 9u;
        if (frame >= _asyncClearFrame)
        {
            ulong delta = frame - _asyncClearFrame;
            return delta <= 7ul ? (uint)delta : 8u;
        }
        return 8u;
    }

    internal uint GetRecentClearRejectCode(ulong frame)
    {
        if (_lastRejectedClearFrame == 0) return 0u;
        return frame >= _lastRejectedClearFrame && (frame - _lastRejectedClearFrame) <= 1ul
            ? _lastRejectedClearCode
            : 0u;
    }
}

internal sealed class MetalTexture : ITexture, IDisposable
{
    private static int _viewFallbackWarnCount;
    private static int _readbackWarnCount;

    private readonly MetalRenderer _renderer;
    private readonly ulong _device;
    private ulong _handle;
    private ulong _backingHandle;
    private readonly bool _isAlias;
    private bool _released;
    private int _disposed;

    internal MetalTextureAsyncState AsyncState { get; }

    public uint NativeWidth { get; }
    public uint NativeHeight { get; }
    public RbxMetalPixelFormat Format { get; }
    public RbxMetalStorage EffectiveStorage { get; }
    public bool IsMemoryless => EffectiveStorage == RbxMetalStorage.Memoryless;
    public TextureCreateInfo Info { get; }

    public int Width => (int)NativeWidth;
    public int Height => (int)NativeHeight;
    public ulong NativeHandle => Volatile.Read(ref _handle);

    internal MetalTexture(
        ulong device,
        ulong handle,
        uint width,
        uint height,
        RbxMetalPixelFormat format,
        RbxMetalStorage effectiveStorage)
        : this(null, device, handle, width, height, format, effectiveStorage)
    {
    }

    internal MetalTexture(
        MetalRenderer renderer,
        ulong device,
        ulong handle,
        uint width,
        uint height,
        RbxMetalPixelFormat format,
        RbxMetalStorage effectiveStorage)
    {
        _renderer = renderer;
        _device = device;
        _handle = handle;
        NativeWidth = width;
        NativeHeight = height;
        Format = format;
        EffectiveStorage = effectiveStorage;
        AsyncState = new MetalTextureAsyncState();
    }

    internal MetalTexture(
        MetalRenderer renderer,
        ulong device,
        ulong handle,
        TextureCreateInfo info,
        RbxMetalPixelFormat format,
        RbxMetalStorage effectiveStorage,
        bool isAlias = false,
        ulong backingHandle = 0,
        MetalTextureAsyncState asyncState = null)
    {
        _renderer = renderer;
        _device = device;
        _handle = handle;
        _backingHandle = backingHandle;
        Info = info;
        NativeWidth = (uint)Math.Max(1, info.Width);
        NativeHeight = (uint)Math.Max(1, info.Height);
        Format = format;
        EffectiveStorage = effectiveStorage;
        _isAlias = isAlias;
        AsyncState = asyncState ?? new MetalTextureAsyncState();
    }

    public unsafe bool TryUpload2D(uint mipLevel, uint slice, uint x, uint y, uint width, uint height, uint bytesPerRow, ReadOnlySpan<byte> pixels)
    {
        ulong h = Volatile.Read(ref _handle);
        if (h == 0 || IsMemoryless || pixels.IsEmpty) return false;
        bool needsGpuBcTranscode = _renderer != null && !_renderer.MetalCaps.SupportsBcFormats && MetalFormatTable.IsBcFormat(Format);
        if (_renderer != null)
        {
            var pipe = _renderer.PipelineImpl;
            if (pipe.IsCurrentThreadRenderThread &&
                ((needsGpuBcTranscode && !_renderer.MetalCaps.SupportsMetal4Queue) ||
                 pipe.IsTextureUsedInActiveCmd(h, AsyncState.InBindlessArray)))
            {
                pipe.EndActiveRenderPass();
            }
        }
        fixed (byte* ptr = pixels)
        {
            bool ok = MetalRhiNative.TextureUpload2D(_device, h, mipLevel, slice, x, y, width, height, bytesPerRow, (nint)ptr, (ulong)pixels.Length) == (int)RbxMetalStatus.Ok;
            if (ok)
            {
                if (mipLevel == 0u && slice == 0u && x == 0u && y == 0u && width >= NativeWidth && height >= NativeHeight)
                {
                    AsyncState.NoteCpuFullUpload();
                }
                if (_renderer != null)
                {
                    var pipe = _renderer.PipelineImpl;
                    if (!pipe.IsCurrentThreadRenderThread || pipe.IsRenderPassActive)
                    {
                        pipe.MarkExternalUpload();
                    }
                    if (needsGpuBcTranscode && (!pipe.IsRenderPassActive || MetalRhiNative.CmdIsRenderPassActive(_device) == 0u))
                    {
                        pipe.InvalidateComputeStageCache();
                    }
                }
            }
            return ok;
        }
    }

    private void NoteWholeSurfaceCopyIfSafe(MetalTexture dstTex, bool coversWholeDst)
    {
        if (!coversWholeDst || ReferenceEquals(this, dstTex) || _renderer == null)
        {
            return;
        }
        if (dstTex.Info.Target is not (Target.Texture2D or Target.Texture2DMultisample))
        {
            return;
        }
        ulong frame = _renderer.AsyncFrame;
        bool staticCpuBackdrop = AsyncState.IsCpuUploadedStatic &&
                                 dstTex.NativeWidth != dstTex.NativeHeight &&
                                 dstTex.NativeWidth >= 128u &&
                                 dstTex.NativeHeight >= 72u;
        if (AsyncState.AsyncClearedWholeIn(frame) || staticCpuBackdrop || dstTex.AsyncState.IsPresentationTarget)
        {
            dstTex.AsyncState.NoteAsyncFullClear(frame);
        }
    }

    public void CopyTo(ITexture destination, int firstLayer, int firstLevel)
    {
        CopyTo(destination, firstLayer, 0, firstLevel, 0);
    }

    public void CopyTo(ITexture destination, int srcLayer, int dstLayer, int srcLevel, int dstLevel)
    {
        if (destination is not MetalTexture dstTex) return;
        ulong srcH = NativeHandle;
        ulong dstH = dstTex.NativeHandle;
        if (srcH == 0 || dstH == 0 || IsMemoryless || dstTex.IsMemoryless) return;
        _renderer?.PipelineImpl.EndActiveRenderPass();
        _renderer?.PipelineImpl.InvalidateComputeStageCache();

        int levels = Math.Min(Math.Max(1, Info.Levels - srcLevel), Math.Max(1, dstTex.Info.Levels - dstLevel));
        bool srcIs3D = Info.Target == Target.Texture3D;
        bool dstIs3D = dstTex.Info.Target == Target.Texture3D;
        bool both3D = srcIs3D && dstIs3D;
        int srcAvailLayers = srcIs3D
            ? Math.Max(1, (Info.Depth >> srcLevel) - srcLayer)
            : Math.Max(1, Info.GetLayers() - srcLayer);
        int dstAvailLayers = dstIs3D
            ? Math.Max(1, (dstTex.Info.Depth >> dstLevel) - dstLayer)
            : Math.Max(1, dstTex.Info.GetLayers() - dstLayer);
        int layers = Math.Min(srcAvailLayers, dstAvailLayers);

        bool compatibleBlocks = Format == dstTex.Format ||
            (Info.BytesPerPixel > 0 &&
             Info.BytesPerPixel == dstTex.Info.BytesPerPixel &&
             !MetalFormatTable.IsDepthOrStencil(Format) &&
             !MetalFormatTable.IsDepthOrStencil(dstTex.Format));

        if (Info.Samples == dstTex.Info.Samples && compatibleBlocks)
        {
            bool rawCopyOk = true;
            for (int lvl = 0; lvl < levels && rawCopyOk; lvl++)
            {
                int srcMipW = Math.Max(1, Info.Width >> (srcLevel + lvl));
                int srcMipH = Math.Max(1, Info.Height >> (srcLevel + lvl));
                int dstMipW = Math.Max(1, dstTex.Info.Width >> (dstLevel + lvl));
                int dstMipH = Math.Max(1, dstTex.Info.Height >> (dstLevel + lvl));

                int w;
                int h;
                if (Info.IsCompressed && !dstTex.Info.IsCompressed)
                {
                    int bw = Math.Max(1, Info.BlockWidth);
                    int bh = Math.Max(1, Info.BlockHeight);
                    w = Math.Min(srcMipW, dstMipW * bw);
                    h = Math.Min(srcMipH, dstMipH * bh);
                }
                else if (!Info.IsCompressed && dstTex.Info.IsCompressed)
                {
                    int bw = Math.Max(1, dstTex.Info.BlockWidth);
                    int bh = Math.Max(1, dstTex.Info.BlockHeight);
                    int dstBlocksW = (dstMipW + bw - 1) / bw;
                    int dstBlocksH = (dstMipH + bh - 1) / bh;
                    w = Math.Min(srcMipW, dstBlocksW);
                    h = Math.Min(srcMipH, dstBlocksH);
                }
                else
                {
                    w = Math.Min(srcMipW, dstMipW);
                    h = Math.Min(srcMipH, dstMipH);
                }

                int d = both3D
                    ? Math.Max(1, Math.Min((Info.Depth >> (srcLevel + lvl)) - (lvl == 0 ? srcLayer : 0),
                                           (dstTex.Info.Depth >> (dstLevel + lvl)) - (lvl == 0 ? dstLayer : 0)))
                    : 1;
                int layerIter = both3D ? 1 : layers;
                for (int lyr = 0; lyr < layerIter; lyr++)
                {
                    uint sSlice = (uint)(srcIs3D ? 0 : srcLayer + lyr);
                    uint sZ = (uint)(srcIs3D ? (lvl == 0 ? srcLayer + lyr : 0) : 0);
                    uint dSlice = (uint)(dstIs3D ? 0 : dstLayer + lyr);
                    uint dZ = (uint)(dstIs3D ? (lvl == 0 ? dstLayer + lyr : 0) : 0);
                    int st = MetalRhiNative.TextureCopy(
                        _device,
                        srcH, sSlice, (uint)(srcLevel + lvl), 0, 0, sZ,
                        dstH, dSlice, (uint)(dstLevel + lvl), 0, 0, dZ,
                        (uint)w, (uint)h, (uint)d);
                    if (st != (int)RbxMetalStatus.Ok)
                    {
                        rawCopyOk = false;
                        break;
                    }
                }
            }
            if (rawCopyOk)
            {
                int dstTotalLayers = dstIs3D ? Math.Max(1, dstTex.Info.Depth) : Math.Max(1, dstTex.Info.GetLayers());
                bool coversWhole = !dstIs3D &&
                                   dstLevel == 0 &&
                                   dstLayer == 0 &&
                                   layers >= dstTotalLayers &&
                                   !Info.IsCompressed &&
                                   !dstTex.Info.IsCompressed &&
                                   Math.Max(1, Info.Width >> srcLevel) >= dstTex.Width &&
                                   Math.Max(1, Info.Height >> srcLevel) >= dstTex.Height;
                NoteWholeSurfaceCopyIfSafe(dstTex, coversWhole);
                return;
            }
        }

        if (!srcIs3D && !dstIs3D)
        {
            for (int lvl = 0; lvl < levels; lvl++)
            {
                for (int lyr = 0; lyr < layers; lyr++)
                {
                    MetalRhiNative.TextureBlitScaled(
                        _device,
                        srcH, (uint)(srcLayer + lyr), (uint)(srcLevel + lvl),
                        0f, 0f, 1f, 1f,
                        dstH, (uint)(dstLayer + lyr), (uint)(dstLevel + lvl),
                        0f, 0f, 1f, 1f,
                        linearFilter: 0);
                }
            }
            int dstTotalLayers = Math.Max(1, dstTex.Info.GetLayers());
            bool coversWhole = dstLevel == 0 && dstLayer == 0 && layers >= dstTotalLayers;
            NoteWholeSurfaceCopyIfSafe(dstTex, coversWhole);
        }
    }

    public void CopyTo(ITexture destination, Extents2D srcRegion, Extents2D dstRegion, bool linearFilter)
    {
        if (destination is not MetalTexture dstTex) return;
        ulong srcH = NativeHandle;
        ulong dstH = dstTex.NativeHandle;
        if (srcH == 0 || dstH == 0 || IsMemoryless || dstTex.IsMemoryless) return;
        _renderer?.PipelineImpl.EndActiveRenderPass();
        _renderer?.PipelineImpl.InvalidateComputeStageCache();

        int srcX = srcRegion.X1;
        int srcY = srcRegion.Y1;
        int srcW = srcRegion.X2 - srcRegion.X1;
        int srcHReg = srcRegion.Y2 - srcRegion.Y1;
        int dstX = dstRegion.X1;
        int dstY = dstRegion.Y1;
        int dstW = dstRegion.X2 - dstRegion.X1;
        int dstHReg = dstRegion.Y2 - dstRegion.Y1;

        bool unflippedInBounds =
            Info.Target != Target.Texture3D && dstTex.Info.Target != Target.Texture3D &&
            srcX >= 0 && srcY >= 0 && srcW > 0 && srcHReg > 0 &&
            dstX >= 0 && dstY >= 0 && dstW > 0 && dstHReg > 0 &&
            srcRegion.X2 <= Width && srcRegion.Y2 <= Height &&
            dstRegion.X2 <= dstTex.Width && dstRegion.Y2 <= dstTex.Height;

        if (unflippedInBounds && Info.Samples == dstTex.Info.Samples)
        {
            bool srcComp = Info.IsCompressed;
            bool dstComp = dstTex.Info.IsCompressed;
            bool sameSwizzle =
                Info.SwizzleR == dstTex.Info.SwizzleR &&
                Info.SwizzleG == dstTex.Info.SwizzleG &&
                Info.SwizzleB == dstTex.Info.SwizzleB &&
                Info.SwizzleA == dstTex.Info.SwizzleA;

            bool tryRawCopy = false;
            int copyW = 0;
            int copyH = 0;

            if (!srcComp && !dstComp)
            {
                if (Format == dstTex.Format && sameSwizzle && srcW == dstW && srcHReg == dstHReg)
                {
                    tryRawCopy = true;
                    copyW = srcW;
                    copyH = srcHReg;
                }
            }
            else
            {
                bool compatibleBlocks = Format == dstTex.Format ||
                    (Info.BytesPerPixel > 0 &&
                     Info.BytesPerPixel == dstTex.Info.BytesPerPixel &&
                     !MetalFormatTable.IsDepthOrStencil(Format) &&
                     !MetalFormatTable.IsDepthOrStencil(dstTex.Format));

                if (compatibleBlocks)
                {
                    int sBW = Math.Max(1, Info.BlockWidth);
                    int sBH = Math.Max(1, Info.BlockHeight);
                    int dBW = Math.Max(1, dstTex.Info.BlockWidth);
                    int dBH = Math.Max(1, dstTex.Info.BlockHeight);

                    if (!srcComp && dstComp)
                    {
                        int dstBlocksW = (dstW + dBW - 1) / dBW;
                        int dstBlocksH = (dstHReg + dBH - 1) / dBH;
                        bool dstAligned =
                            (dstX % dBW) == 0 && (dstY % dBH) == 0 &&
                            ((dstW % dBW) == 0 || dstX + dstW == dstTex.Width) &&
                            ((dstHReg % dBH) == 0 || dstY + dstHReg == dstTex.Height);
                        if (dstAligned && srcW == dstBlocksW && srcHReg == dstBlocksH)
                        {
                            tryRawCopy = true;
                            copyW = srcW;
                            copyH = srcHReg;
                        }
                    }
                    else if (srcComp && !dstComp)
                    {
                        int srcBlocksW = (srcW + sBW - 1) / sBW;
                        int srcBlocksH = (srcHReg + sBH - 1) / sBH;
                        bool srcAligned =
                            (srcX % sBW) == 0 && (srcY % sBH) == 0 &&
                            ((srcW % sBW) == 0 || srcX + srcW == Width) &&
                            ((srcHReg % sBH) == 0 || srcY + srcHReg == Height);
                        if (srcAligned && dstW == srcBlocksW && dstHReg == srcBlocksH)
                        {
                            tryRawCopy = true;
                            copyW = srcW;
                            copyH = srcHReg;
                        }
                    }
                    else
                    {
                        bool bothAligned =
                            sBW == dBW && sBH == dBH &&
                            srcW == dstW && srcHReg == dstHReg &&
                            (srcX % sBW) == 0 && (srcY % sBH) == 0 &&
                            (dstX % dBW) == 0 && (dstY % dBH) == 0 &&
                            ((srcW % sBW) == 0 || srcX + srcW == Width || dstX + dstW == dstTex.Width) &&
                            ((srcHReg % sBH) == 0 || srcY + srcHReg == Height || dstY + dstHReg == dstTex.Height);
                        if (bothAligned)
                        {
                            tryRawCopy = true;
                            copyW = srcW;
                            copyH = srcHReg;
                        }
                    }
                }
            }

            if (tryRawCopy && copyW > 0 && copyH > 0)
            {
                int st = MetalRhiNative.TextureCopy(
                    _device,
                    srcH, 0u, 0u, (uint)srcX, (uint)srcY, 0u,
                    dstH, 0u, 0u, (uint)dstX, (uint)dstY, 0u,
                    (uint)copyW, (uint)copyH, 1u);
                if (st == (int)RbxMetalStatus.Ok)
                {
                    bool dstLargeRect2D = dstTex.NativeWidth > 256u &&
                                          dstTex.NativeHeight > 256u &&
                                          dstTex.NativeWidth != dstTex.NativeHeight;
                    bool coversWhole = dstTex.Info.GetLayers() <= 1 &&
                                       !Info.IsCompressed &&
                                       !dstTex.Info.IsCompressed &&
                                       dstX == 0 && dstY == 0 &&
                                       ((copyW >= dstTex.Width && copyH >= dstTex.Height) ||
                                        (dstLargeRect2D && copyW * 2 >= dstTex.Width && copyH * 2 >= dstTex.Height));
                    NoteWholeSurfaceCopyIfSafe(dstTex, coversWhole);
                    return;
                }
            }
        }

        float sw = Math.Max(1f, Width);
        float sh = Math.Max(1f, Height);
        float dw = Math.Max(1f, dstTex.Width);
        float dh = Math.Max(1f, dstTex.Height);

        MetalRhiNative.TextureBlitScaled(
            _device,
            srcH, 0, 0,
            srcRegion.X1 / sw, srcRegion.Y1 / sh, srcRegion.X2 / sw, srcRegion.Y2 / sh,
            dstH, 0, 0,
            dstRegion.X1 / dw, dstRegion.Y1 / dh, dstRegion.X2 / dw, dstRegion.Y2 / dh,
            linearFilter ? (byte)1 : (byte)0);
        int dstMinX = Math.Min(dstRegion.X1, dstRegion.X2);
        int dstMaxX = Math.Max(dstRegion.X1, dstRegion.X2);
        int dstMinY = Math.Min(dstRegion.Y1, dstRegion.Y2);
        int dstMaxY = Math.Max(dstRegion.Y1, dstRegion.Y2);
        bool blitLargeRect2D = dstTex.NativeWidth > 256u &&
                               dstTex.NativeHeight > 256u &&
                               dstTex.NativeWidth != dstTex.NativeHeight;
        bool blitCoversWhole = dstTex.Info.GetLayers() <= 1 &&
                               dstMinX <= 0 && dstMinY <= 0 &&
                               ((dstMaxX >= dstTex.Width && dstMaxY >= dstTex.Height) ||
                                (blitLargeRect2D && dstMaxX * 2 >= dstTex.Width && dstMaxY * 2 >= dstTex.Height));
        NoteWholeSurfaceCopyIfSafe(dstTex, blitCoversWhole);
    }

    public void CopyTo(BufferRange range, int layer, int level, int stride)
    {
        ulong srcH = NativeHandle;
        ulong bufH = MetalBuffer.FromGalHandle(range.Handle);
        if (srcH == 0 || bufH == 0 || IsMemoryless) return;
        _renderer?.PipelineImpl.EndActiveRenderPass();
        RbxMetalPixelFormat srcFmt = MetalFormatTable.ToPixelFormat(Info.Format);
        if (srcFmt is RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8)
        {
            // Native D24S8/D32S8 pack dispatches an internal compute kernel that overwrites
            // Metal 4 csArgTable4 slots 0/1; force rebind even on unified Metal 4 encoders.
            _renderer?.PipelineImpl.InvalidateComputeStageCache();
        }
        else
        {
            _renderer?.PipelineImpl.InvalidateComputeStageCacheIfBlitClosesEncoder();
        }
        _renderer?.PipelineImpl.MarkPendingReadbackCopy(srcH, bufH);
        uint w = (uint)Math.Max(1, Info.Width >> level);
        uint h = (uint)Math.Max(1, Info.Height >> level);
        uint bpr = stride > 0 ? (uint)stride : (uint)Math.Max(4, Info.GetMipStride(level));
        MetalRhiNative.TextureCopyToBuffer(_device, srcH, (uint)layer, (uint)level, w, h, bpr, bufH, (ulong)range.Offset);
    }

    public ITexture CreateView(TextureCreateInfo info, int firstLayer, int firstLevel)
    {
        ulong backingH = Volatile.Read(ref _backingHandle);
        ulong srcH = (backingH != 0 && info.DepthStencilMode != DepthStencilMode.Stencil) ? backingH : NativeHandle;
        if (srcH == 0) throw new TextureReleasedException();

        RbxMetalPixelFormat viewFmt = MetalFormatTable.ToPixelFormat(info.Format);
        if (info.DepthStencilMode == DepthStencilMode.Stencil &&
            viewFmt is RbxMetalPixelFormat.D24UnormS8 or RbxMetalPixelFormat.D32FloatS8)
        {
            viewFmt = RbxMetalPixelFormat.X32S8;
        }
        SwizzleComponent swizzleR = info.SwizzleR;
        SwizzleComponent swizzleG = info.SwizzleG;
        SwizzleComponent swizzleB = info.SwizzleB;
        SwizzleComponent swizzleA = info.SwizzleA;
        MetalFormatTable.ApplyPackedFormatSwizzle(info.Format, ref swizzleR, ref swizzleG, ref swizzleB, ref swizzleA);

        var viewDesc = new RbxMetalTextureViewDesc
        {
            SourceTexture = srcH,
            TextureType = (uint)MetalFormatTable.ToTextureType(info.Target),
            PixelFormat = (uint)viewFmt,
            FirstLevel = (uint)Math.Max(0, firstLevel),
            LevelCount = (uint)Math.Max(1, info.Levels),
            FirstLayer = (uint)Math.Max(0, firstLayer),
            LayerCount = info.Target == Target.Texture3D ? 1u : (uint)Math.Max(1, info.GetLayers()),
            Swizzle = new RbxMetalSwizzle
            {
                R = MetalFormatTable.ToSwizzle(swizzleR),
                G = MetalFormatTable.ToSwizzle(swizzleG),
                B = MetalFormatTable.ToSwizzle(swizzleB),
                A = MetalFormatTable.ToSwizzle(swizzleA),
            },
        };

        int viewStatus = MetalRhiNative.TextureCreateView(_device, ref viewDesc, out ulong viewHandle);
        if (viewStatus == (int)RbxMetalStatus.Ok && viewHandle != 0)
        {
            RbxMetalPixelFormat effectiveFormat = viewFmt;
            if ((Format is RbxMetalPixelFormat.Bgra8Unorm or RbxMetalPixelFormat.Bgra8Srgb) &&
                viewFmt is RbxMetalPixelFormat.Rgba8Unorm or RbxMetalPixelFormat.Rgba8Srgb)
            {
                effectiveFormat = viewFmt == RbxMetalPixelFormat.Rgba8Srgb
                    ? RbxMetalPixelFormat.Bgra8Srgb
                    : RbxMetalPixelFormat.Bgra8Unorm;
            }
            else if ((Format is RbxMetalPixelFormat.Rgba8Unorm or RbxMetalPixelFormat.Rgba8Srgb) &&
                     viewFmt is RbxMetalPixelFormat.Bgra8Unorm or RbxMetalPixelFormat.Bgra8Srgb)
            {
                effectiveFormat = viewFmt == RbxMetalPixelFormat.Bgra8Srgb
                    ? RbxMetalPixelFormat.Rgba8Srgb
                    : RbxMetalPixelFormat.Rgba8Unorm;
            }
            var view = new MetalTexture(_renderer, _device, viewHandle, info, effectiveFormat, EffectiveStorage, isAlias: true, asyncState: AsyncState);
            _renderer?.RegisterTexture(view);
            return view;
        }

        if (Interlocked.Increment(ref _viewFallbackWarnCount) <= 16)
        {
            Logger.Warning?.Print(
                LogClass.Gpu,
                $"Metal TextureCreateView failed (status={viewStatus}, src={Format}, view={viewFmt}, target={info.Target}, layers={firstLayer}+{info.GetLayers()}, levels={firstLevel}+{info.Levels}); falling back to standalone texture.");
        }

        // Fallback standalone texture if Metal rejects incompatible view cast (never return `this` or caller double-releases parent).
        if (_renderer != null)
        {
            return _renderer.CreateTexture(info);
        }
        return new MetalTexture(_device, 0ul, 1u, 1u, viewFmt, EffectiveStorage);
    }

    public unsafe PinnedSpan<byte> GetData()
    {
        ulong h = NativeHandle;
        if (_released || h == 0)
        {
            throw new TextureReleasedException();
        }

        int layers = Info.Width > 0 ? Math.Max(1, Info.GetLayers()) : 1;
        int levels = Info.Width > 0 ? Math.Max(1, Info.Levels) : 1;
        bool is3D = Info.Width > 0 && Info.Target == Target.Texture3D;
        if (Info.Width <= 0 || (layers == 1 && levels == 1 && (!is3D || Info.Depth <= 1)))
        {
            return GetData(0, 0);
        }

        int totalBytes = 0;
        for (int level = 0; level < levels; level++)
        {
            int d = is3D ? Math.Max(1, Info.Depth >> level) : 1;
            int sliceSize = Math.Max(4, Info.GetMipSize2D(level));
            totalBytes += layers * sliceSize * d;
        }
        totalBytes = Math.Max(4, totalBytes);

        nint raw = Marshal.AllocHGlobal(totalBytes);
        new Span<byte>((void*)raw, totalBytes).Clear();

        if (!IsMemoryless)
        {
            int offset = 0;
            for (int level = 0; level < levels; level++)
            {
                uint w = (uint)Math.Max(1, Info.Width >> level);
                uint hPx = (uint)Math.Max(1, Info.Height >> level);
                int d = is3D ? Math.Max(1, Info.Depth >> level) : 1;
                uint bpr = (uint)Math.Max(4, Info.GetMipStride(level));
                int sliceSize = Math.Max(4, Info.GetMipSize2D(level));
                for (int layer = 0; layer < layers; layer++)
                {
                    for (int z = 0; z < d; z++)
                    {
                        if (offset + sliceSize > totalBytes) break;
                        uint slice = is3D ? (uint)z : (uint)layer;
                        int status = MetalRhiNative.TextureReadback2D(_device, h, (uint)level, slice, w, hPx, bpr, raw + offset, (ulong)sliceSize);
                        _renderer?.PipelineImpl?.MarkExternalUpload();
                        _renderer?.PipelineImpl?.InvalidateComputeStageCache();
                        if (status == (int)RbxMetalStatus.ErrInvalidArg)
                        {
                            Marshal.FreeHGlobal(raw);
                            throw new TextureReleasedException();
                        }
                        if (status != (int)RbxMetalStatus.Ok && Interlocked.Increment(ref _readbackWarnCount) <= 16)
                        {
                            Logger.Warning?.Print(
                                LogClass.Gpu,
                                $"Metal texture GetData() slice readback failed (status={status}, fmt={Format}, target={Info.Target}, level={level}, slice={slice}).");
                        }
                        offset += sliceSize;
                    }
                }
            }
        }

        return new PinnedSpan<byte>((void*)raw, totalBytes, () => Marshal.FreeHGlobal(raw));
    }

    public unsafe PinnedSpan<byte> GetData(int layer, int level)
    {
        ulong h = NativeHandle;
        if (_released || h == 0)
        {
            throw new TextureReleasedException();
        }

        uint w = (uint)Math.Max(1, Width >> level);
        uint hPx = (uint)Math.Max(1, Height >> level);
        int bpp = Info.BytesPerPixel > 0 ? Info.BytesPerPixel : 4;
        uint bpr = Info.Width > 0 ? (uint)Math.Max(1, Info.GetMipStride(level)) : w * (uint)bpp;
        uint rows = Info.BlockHeight > 1 ? (uint)Math.Max(1, (hPx + Info.BlockHeight - 1) / Info.BlockHeight) : hPx;
        int mipSize2D = Info.Width > 0 ? Info.GetMipSize2D(level) : 0;
        int totalBytes = mipSize2D > 0 ? Math.Max(4, mipSize2D) : Math.Max(4, (int)(bpr * rows));

        nint raw = Marshal.AllocHGlobal(totalBytes);
        new Span<byte>((void*)raw, totalBytes).Clear();

        if (!IsMemoryless)
        {
            int status = MetalRhiNative.TextureReadback2D(_device, h, (uint)level, (uint)Math.Max(0, layer), w, hPx, bpr, raw, (ulong)totalBytes);
            _renderer?.PipelineImpl?.MarkExternalUpload();
            _renderer?.PipelineImpl?.InvalidateComputeStageCache();
            if (status == (int)RbxMetalStatus.ErrInvalidArg)
            {
                Marshal.FreeHGlobal(raw);
                throw new TextureReleasedException();
            }
            if (status != (int)RbxMetalStatus.Ok && Interlocked.Increment(ref _readbackWarnCount) <= 16)
            {
                Logger.Warning?.Print(
                    LogClass.Gpu,
                    $"Metal texture GetData({layer},{level}) readback failed (status={status}, fmt={Format}, target={Info.Target}, w={w}, h={hPx}).");
            }
        }

        return new PinnedSpan<byte>((void*)raw, totalBytes, () => Marshal.FreeHGlobal(raw));
    }

    public void SetData(MemoryOwner<byte> data)
    {
        try
        {
            if (IsMemoryless || NativeHandle == 0 || data.Length == 0) return;
            int offset = 0;
            bool is3D = Info.Target == Target.Texture3D;
            int layers = Math.Max(1, Info.GetLayers());
            int levels = Math.Max(1, Info.Levels);
            for (int level = 0; level < levels; level++)
            {
                int w = Math.Max(1, Info.Width >> level);
                int h = Math.Max(1, Info.Height >> level);
                int d = is3D ? Math.Max(1, Info.Depth >> level) : 1;
                int bpr = Info.Width > 0 ? Info.GetMipStride(level) : w * 4;
                int sliceSize = Info.Width > 0 ? Info.GetMipSize2D(level) : bpr * h;

                for (int layer = 0; layer < layers; layer++)
                {
                    int chunk = sliceSize * d;
                    if (offset + chunk > data.Length) chunk = data.Length - offset;
                    if (chunk <= 0) return;
                    SetRegionSpan(data.Span.Slice(offset, chunk), is3D ? 0 : layer, level, 0, 0, 0, w, h, d, bpr, sliceSize);
                    offset += chunk;
                }
            }
        }
        finally
        {
            data.Dispose();
        }
    }

    public void SetData(MemoryOwner<byte> data, int layer, int level)
    {
        try
        {
            if (IsMemoryless || NativeHandle == 0 || data.Length == 0) return;
            bool is3D = Info.Target == Target.Texture3D;
            int w = Math.Max(1, Info.Width >> level);
            int h = Math.Max(1, Info.Height >> level);
            int bpr = Info.Width > 0 ? Info.GetMipStride(level) : w * 4;
            int bpi = Info.Width > 0 ? Info.GetMipSize2D(level) : bpr * h;
            int d = 1;
            if (is3D)
            {
                int mipD = Math.Max(1, Info.Depth >> level);
                int availD = Math.Max(1, mipD - Math.Max(0, layer));
                int dataSlices = bpi > 0 ? Math.Max(1, data.Length / bpi) : 1;
                d = Math.Min(availD, dataSlices);
            }
            SetRegionSpan(data.Span, is3D ? 0 : layer, level, 0, 0, is3D ? Math.Max(0, layer) : 0, w, h, d, bpr, bpi);
        }
        finally
        {
            data.Dispose();
        }
    }

    public void SetData(MemoryOwner<byte> data, int layer, int level, Rectangle<int> region)
    {
        try
        {
            if (IsMemoryless || NativeHandle == 0 || data.Length == 0) return;
            bool is3D = Info.Target == Target.Texture3D;
            int w = Math.Max(1, region.Width);
            int h = Math.Max(1, region.Height);
            int bpp = Info.BytesPerPixel > 0 ? Info.BytesPerPixel : 4;
            int rowBlocks = Info.BlockWidth > 1 ? Math.Max(1, (w + Info.BlockWidth - 1) / Info.BlockWidth) : w;
            int rows = Info.BlockHeight > 1 ? Math.Max(1, (h + Info.BlockHeight - 1) / Info.BlockHeight) : h;
            int bpr = Math.Max(1, rowBlocks * bpp);
            if (data.Length < bpr * rows && rows > 0)
            {
                bpr = Math.Max(1, data.Length / rows);
            }
            SetRegionSpan(data.Span, is3D ? 0 : layer, level, region.X, region.Y, is3D ? Math.Max(0, layer) : 0, w, h, 1, bpr, data.Length);
        }
        finally
        {
            data.Dispose();
        }
    }

    private unsafe void SetRegionSpan(
        ReadOnlySpan<byte> pixels,
        int layer,
        int level,
        int x,
        int y,
        int z,
        int w,
        int h,
        int d,
        int bpr,
        int bpi)
    {
        ulong texH = NativeHandle;
        if (texH == 0 || pixels.IsEmpty) return;
        bool needsGpuBcTranscode = _renderer != null && !_renderer.MetalCaps.SupportsBcFormats && MetalFormatTable.IsBcFormat(Format);
        if (_renderer != null)
        {
            var pipe = _renderer.PipelineImpl;
            if (pipe.IsCurrentThreadRenderThread &&
                ((needsGpuBcTranscode && !_renderer.MetalCaps.SupportsMetal4Queue) ||
                 pipe.IsTextureUsedInActiveCmd(texH, AsyncState.InBindlessArray)))
            {
                pipe.EndActiveRenderPass();
            }
        }
        fixed (byte* ptr = pixels)
        {
            if (MetalRhiNative.TextureUploadRegion(
                _device,
                texH,
                (uint)level,
                (uint)layer,
                (uint)x,
                (uint)y,
                (uint)z,
                (uint)w,
                (uint)h,
                (uint)d,
                (uint)Math.Max(1, bpr),
                (uint)Math.Max(1, bpi),
                (nint)ptr,
                (ulong)pixels.Length) == (int)RbxMetalStatus.Ok)
            {
                if (level == 0 && layer == 0 && x == 0 && y == 0 && z == 0 && w >= Width && h >= Height)
                {
                    AsyncState.NoteCpuFullUpload();
                }
                if (_renderer != null)
                {
                    var pipe = _renderer.PipelineImpl;
                    if (!pipe.IsCurrentThreadRenderThread || pipe.IsRenderPassActive)
                    {
                        pipe.MarkExternalUpload();
                    }
                    if (needsGpuBcTranscode)
                    {
                        if (!pipe.IsRenderPassActive || MetalRhiNative.CmdIsRenderPassActive(_device) == 0u)
                        {
                            pipe.InvalidateComputeStageCache();
                        }
                    }
                    else
                    {
                        pipe.InvalidateComputeStageCacheIfBlitClosesEncoder();
                    }
                }
            }
        }
    }

    public void SetStorage(BufferRange buffer)
    {
        // Only meaningful for TextureBuffer; regular MetalTexture ignores or uses SetData.
        _ = buffer;
    }

    public void Release()
    {
        _released = true;
        Dispose();
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        _renderer?.UnregisterTexture(this);
        ulong handle = Interlocked.Exchange(ref _handle, 0);
        if (handle != 0)
        {
            MetalRhiNative.TextureDestroy(_device, handle);
        }
        ulong backingHandle = Interlocked.Exchange(ref _backingHandle, 0);
        if (backingHandle != 0)
        {
            MetalRhiNative.TextureDestroy(_device, backingHandle);
        }
        if (handle != 0 || backingHandle != 0)
        {
            MetalResourceEpoch.BumpTexture();
        }
    }
}

internal sealed class MetalTextureBuffer : ITexture, IDisposable
{
    private const int InitialStorageCacheCapacity = 4;
    private const int StorageCacheCapacity = 4;

    private struct StorageCacheEntry
    {
        public ulong BufNative;
        public int Offset;
        public int Size;
        public ulong Handle;
        public uint Stamp;
    }

    private struct TboSubscriberEntry
    {
        public ITboArraySubscriber Array;
        public int Slot;
    }

    private readonly MetalRenderer _renderer;
    private readonly ulong _device;
    private readonly TextureCreateInfo _info;
    private readonly RbxMetalPixelFormat _pixelFormat;
    private StorageCacheEntry[] _storageCache;
    private int _storageCacheUsed;
    private uint _storageCacheClock;
    private BufferHandle _bufferHandle;
    private ulong _activeBufNative;
    private int _offset;
    private int _size;
    private ulong _textureHandle;
    private bool _released;
    private int _disposed;
    private int _directBoundCount;
    private readonly object _subLock = new();
    private TboSubscriberEntry _sub0;
    private TboSubscriberEntry _sub1;
    private List<TboSubscriberEntry> _extraSubs;
    private TboSubscriberEntry[] _extraSubsScratch;
    private int _subCount;

    public int Width => _info.Width;
    public int Height => _info.Height;
    public ulong NativeHandle => Volatile.Read(ref _textureHandle);
    public ulong NativeTextureHandle => Volatile.Read(ref _textureHandle);
    internal bool IsReleased => Volatile.Read(ref _released);

    internal void AddDirectBindRef() => Interlocked.Increment(ref _directBoundCount);
    internal void RemoveDirectBindRef() => Interlocked.Decrement(ref _directBoundCount);

    internal void AddSubscriber(ITboArraySubscriber array, int slot)
    {
        if (array == null) return;
        lock (_subLock)
        {
            if (_sub0.Array != null && ReferenceEquals(_sub0.Array, array) && _sub0.Slot == slot) return;
            if (_sub1.Array != null && ReferenceEquals(_sub1.Array, array) && _sub1.Slot == slot) return;
            if (_extraSubs != null)
            {
                for (int i = 0; i < _extraSubs.Count; i++)
                {
                    if (ReferenceEquals(_extraSubs[i].Array, array) && _extraSubs[i].Slot == slot) return;
                }
            }
            if (_sub0.Array == null)
            {
                _sub0 = new TboSubscriberEntry { Array = array, Slot = slot };
            }
            else if (_sub1.Array == null)
            {
                _sub1 = new TboSubscriberEntry { Array = array, Slot = slot };
            }
            else
            {
                _extraSubs ??= new List<TboSubscriberEntry>(4);
                _extraSubs.Add(new TboSubscriberEntry { Array = array, Slot = slot });
            }
            Volatile.Write(ref _subCount, _subCount + 1);
        }
    }

    internal void RemoveSubscriber(ITboArraySubscriber array, int slot)
    {
        if (array == null || Volatile.Read(ref _subCount) == 0) return;
        lock (_subLock)
        {
            if (_sub0.Array != null && ReferenceEquals(_sub0.Array, array) && _sub0.Slot == slot)
            {
                _sub0 = default;
                Volatile.Write(ref _subCount, Math.Max(0, _subCount - 1));
                return;
            }
            if (_sub1.Array != null && ReferenceEquals(_sub1.Array, array) && _sub1.Slot == slot)
            {
                _sub1 = default;
                Volatile.Write(ref _subCount, Math.Max(0, _subCount - 1));
                return;
            }
            if (_extraSubs != null)
            {
                for (int i = 0; i < _extraSubs.Count; i++)
                {
                    if (ReferenceEquals(_extraSubs[i].Array, array) && _extraSubs[i].Slot == slot)
                    {
                        int last = _extraSubs.Count - 1;
                        _extraSubs[i] = _extraSubs[last];
                        _extraSubs.RemoveAt(last);
                        Volatile.Write(ref _subCount, Math.Max(0, _subCount - 1));
                        return;
                    }
                }
            }
        }
    }

    private void NotifyStorageHandleChanged(bool clearSubscribers = false)
    {
        if (Volatile.Read(ref _directBoundCount) > 0)
        {
            MetalResourceEpoch.BumpTextureBuffer();
        }
        if (Volatile.Read(ref _subCount) == 0) return;

        TboSubscriberEntry s0;
        TboSubscriberEntry s1;
        TboSubscriberEntry[] extras = null;
        int extraCount = 0;
        lock (_subLock)
        {
            s0 = _sub0;
            s1 = _sub1;
            if (_extraSubs != null && _extraSubs.Count > 0)
            {
                extraCount = _extraSubs.Count;
                TboSubscriberEntry[] scratch = Interlocked.Exchange(ref _extraSubsScratch, null);
                if (scratch == null || scratch.Length < extraCount)
                {
                    scratch = new TboSubscriberEntry[Math.Max(4, extraCount)];
                }
                _extraSubs.CopyTo(0, scratch, 0, extraCount);
                extras = scratch;
            }
            if (clearSubscribers)
            {
                _sub0 = default;
                _sub1 = default;
                _extraSubs?.Clear();
                Volatile.Write(ref _subCount, 0);
            }
        }
        s0.Array?.NotifyTboSlotDirty(s0.Slot, this);
        s1.Array?.NotifyTboSlotDirty(s1.Slot, this);
        if (extras != null)
        {
            try
            {
                for (int i = 0; i < extraCount; i++)
                {
                    extras[i].Array?.NotifyTboSlotDirty(extras[i].Slot, this);
                }
            }
            finally
            {
                Array.Clear(extras, 0, extraCount);
                Interlocked.CompareExchange(ref _extraSubsScratch, extras, null);
            }
        }
    }

    public void EnsureNativeBufferViewSynced()
    {
    }

    public MetalTextureBuffer(MetalRenderer renderer, ulong device, TextureCreateInfo info)
    {
        _renderer = renderer;
        _device = device;
        _info = info;
        _pixelFormat = MetalFormatTable.ToPixelFormat(info.Format);
    }

    public void CopyTo(ITexture destination, int firstLayer, int firstLevel) => throw new NotSupportedException();
    public void CopyTo(ITexture destination, int srcLayer, int dstLayer, int srcLevel, int dstLevel) => throw new NotSupportedException();
    public void CopyTo(ITexture destination, Extents2D srcRegion, Extents2D dstRegion, bool linearFilter) => throw new NotSupportedException();
    public void CopyTo(BufferRange range, int layer, int level, int stride) => throw new NotImplementedException();
    public ITexture CreateView(TextureCreateInfo info, int firstLayer, int firstLevel) => throw new NotSupportedException();

    public unsafe PinnedSpan<byte> GetData()
    {
        if (_released) throw new TextureReleasedException();
        if (_bufferHandle != BufferHandle.Null && _size > 0)
        {
            PinnedSpan<byte> res = _renderer.GetBufferData(_bufferHandle, _offset, _size);
            if (!res.Get().IsEmpty)
            {
                return res;
            }
            res.Dispose();
        }
        int fallbackSize = Math.Max(4, _size > 0 ? _size : (_info.Width > 0 ? _info.GetMipSize2D(0) : 4));
        nint raw = Marshal.AllocHGlobal(fallbackSize);
        new Span<byte>((void*)raw, fallbackSize).Clear();
        return new PinnedSpan<byte>((void*)raw, fallbackSize, () => Marshal.FreeHGlobal(raw));
    }

    public PinnedSpan<byte> GetData(int layer, int level) => GetData();

    public void SetData(MemoryOwner<byte> data)
    {
        try
        {
            if (!_released && _bufferHandle != BufferHandle.Null)
            {
                _renderer.SetBufferData(_bufferHandle, _offset, data.Span);
            }
        }
        finally
        {
            data.Dispose();
        }
    }

    public void SetData(MemoryOwner<byte> data, int layer, int level)
    {
        data.Dispose();
        throw new NotSupportedException();
    }

    public void SetData(MemoryOwner<byte> data, int layer, int level, Rectangle<int> region)
    {
        data.Dispose();
        throw new NotSupportedException();
    }

    private bool ReferencesBuffer(ulong bufNative)
    {
        if (bufNative == 0) return false;
        if (_bufferHandle != BufferHandle.Null && MetalBuffer.FromGalHandle(_bufferHandle) == bufNative)
        {
            return true;
        }
        StorageCacheEntry[] cache = _storageCache;
        if (cache == null) return false;
        int used = _storageCacheUsed;
        for (int i = 0; i < used; i++)
        {
            if (cache[i].BufNative == bufNative)
            {
                return true;
            }
        }
        return false;
    }

    public void SetStorage(BufferRange buffer)
    {
        if (_released) return;
        if (_bufferHandle == buffer.Handle && _offset == buffer.Offset && _size == buffer.Size && _textureHandle != 0)
        {
            return;
        }

        ulong prevActiveBuf = _activeBufNative;
        ulong prevHandle = Volatile.Read(ref _textureHandle);
        _bufferHandle = buffer.Handle;
        _offset = buffer.Offset;
        _size = buffer.Size;

        ulong bufNative = MetalBuffer.FromGalHandle(buffer.Handle);
        _activeBufNative = bufNative;
        if (bufNative == 0 || buffer.Size <= 0)
        {
            _bufferHandle = BufferHandle.Null;
            _activeBufNative = 0ul;
            _offset = 0;
            _size = 0;
            if (prevActiveBuf != 0 && !ReferencesBuffer(prevActiveBuf))
            {
                _renderer?.UntrackTextureBufferRef(prevActiveBuf, this);
            }
            if (Interlocked.Exchange(ref _textureHandle, 0) != 0)
            {
                NotifyStorageHandleChanged();
            }
            return;
        }

        int used = _storageCacheUsed;
        if (_storageCache != null)
        {
            for (int i = 0; i < used; i++)
            {
                if (_storageCache[i].Handle != 0 &&
                    _storageCache[i].BufNative == bufNative &&
                    _storageCache[i].Offset == buffer.Offset &&
                    _storageCache[i].Size == buffer.Size)
                {
                    StorageCacheEntry hitEntry = _storageCache[i];
                    hitEntry.Stamp = ++_storageCacheClock;
                    if (i > 0)
                    {
                        // Move-to-front so active TBO ranges hit in O(1) without scanning up to 64 entries.
                        _storageCache[i] = _storageCache[0];
                        _storageCache[0] = hitEntry;
                    }
                    else
                    {
                        _storageCache[0] = hitEntry;
                    }
                    ulong hitHandle = hitEntry.Handle;
                    Volatile.Write(ref _textureHandle, hitHandle);
                    if (prevHandle != hitHandle)
                    {
                        NotifyStorageHandleChanged();
                    }
                    return;
                }
            }
        }

        uint bpp = Math.Max(1u, MetalFormatTable.GetBitsPerPixelApprox(_pixelFormat) / 8u);
        uint rangeTexels = (buffer.Size > 0 && bpp > 0) ? (uint)Math.Max(1, buffer.Size / (int)bpp) : 0u;
        uint w = rangeTexels > 0u ? rangeTexels : (uint)Math.Max(1, _info.Width);
        uint bpr = Math.Max(16u, (uint)((w * bpp + 15u) & ~15u));
        if (MetalRhiNative.TextureCreateFromBuffer(
                _device,
                bufNative,
                (ulong)Math.Max(0, buffer.Offset),
                w,
                (uint)Math.Max(1, _info.Height),
                bpr,
                (uint)_pixelFormat,
                out ulong newTex) == (int)RbxMetalStatus.Ok && newTex != 0)
        {
            int targetIdx = -1;
            uint oldestStamp = uint.MaxValue;
            _storageCache ??= new StorageCacheEntry[InitialStorageCacheCapacity];
            if (used < StorageCacheCapacity)
            {
                for (int i = 0; i < used; i++)
                {
                    if (_storageCache[i].Handle == 0)
                    {
                        targetIdx = i;
                        break;
                    }
                }
                if (targetIdx < 0)
                {
                    if (used >= _storageCache.Length)
                    {
                        Array.Resize(ref _storageCache, StorageCacheCapacity);
                    }
                    targetIdx = used;
                    _storageCacheUsed = used + 1;
                }
            }
            else
            {
                for (int i = 0; i < StorageCacheCapacity; i++)
                {
                    if (_storageCache[i].Handle == 0)
                    {
                        targetIdx = i;
                        break;
                    }
                    if (_storageCache[i].Stamp < oldestStamp)
                    {
                        oldestStamp = _storageCache[i].Stamp;
                        targetIdx = i;
                    }
                }
            }
            ulong evictedBuf = 0;
            bool evictedDifferent = false;
            if (targetIdx >= 0)
            {
                evictedBuf = _storageCache[targetIdx].BufNative;
                ulong evicted = _storageCache[targetIdx].Handle;
                evictedDifferent = evicted != 0 && evicted != newTex;
                if (evictedDifferent)
                {
                    MetalRhiNative.TextureDestroy(_device, evicted);
                }
                _storageCache[targetIdx] = new StorageCacheEntry
                {
                    BufNative = bufNative,
                    Offset = buffer.Offset,
                    Size = buffer.Size,
                    Handle = newTex,
                    Stamp = ++_storageCacheClock,
                };
            }
            _renderer?.TrackTextureBufferRef(bufNative, this);
            // On Metal 4, TextureCreateFromBuffer and TextureDestroy never close computeEnc4,
            // and NotifyStorageHandleChanged() dirties only exact bound slots/arrays.
            _renderer?.PipelineImpl?.InvalidateComputeStageCacheIfBlitClosesEncoder();
            if (evictedBuf != 0 && evictedBuf != bufNative && !ReferencesBuffer(evictedBuf))
            {
                _renderer?.UntrackTextureBufferRef(evictedBuf, this);
            }
            if (prevActiveBuf != 0 && prevActiveBuf != bufNative && prevActiveBuf != evictedBuf && !ReferencesBuffer(prevActiveBuf))
            {
                _renderer?.UntrackTextureBufferRef(prevActiveBuf, this);
            }
            Volatile.Write(ref _textureHandle, newTex);
            if (prevHandle != newTex || evictedDifferent)
            {
                NotifyStorageHandleChanged();
            }
        }
        else
        {
            _bufferHandle = BufferHandle.Null;
            _activeBufNative = 0ul;
            _offset = 0;
            _size = 0;
            if (prevActiveBuf != 0 && !ReferencesBuffer(prevActiveBuf))
            {
                _renderer?.UntrackTextureBufferRef(prevActiveBuf, this);
            }
            if (Interlocked.Exchange(ref _textureHandle, 0) != 0)
            {
                NotifyStorageHandleChanged();
            }
        }
    }

    internal int TrimStorageCache()
    {
        if (_released)
        {
            return 0;
        }
        if (_storageCache == null) return 0;
        ulong active = Volatile.Read(ref _textureHandle);
        int freed = 0;
        int used = _storageCacheUsed;
        for (int i = 0; i < used; i++)
        {
            ulong cur = _storageCache[i].Handle;
            if (cur == 0 || cur == active)
            {
                continue;
            }
            ulong ch = Interlocked.Exchange(ref _storageCache[i].Handle, 0);
            if (ch == 0)
            {
                continue;
            }
            ulong evictedBuf = _storageCache[i].BufNative;
            _storageCache[i].BufNative = 0;
            _storageCache[i].Offset = 0;
            _storageCache[i].Size = 0;
            _storageCache[i].Stamp = 0;
            MetalRhiNative.TextureDestroy(_device, ch);
            if (evictedBuf != 0 && !ReferencesBuffer(evictedBuf))
            {
                _renderer?.UntrackTextureBufferRef(evictedBuf, this);
            }
            freed++;
        }
        if (freed > 0)
        {
            _renderer?.PipelineImpl?.InvalidateComputeStageCacheIfBlitClosesEncoder();
        }
        return freed;
    }

    public void Release()
    {
        Volatile.Write(ref _released, true);
        Dispose();
    }

    internal void EvictBuffer(ulong bufNative)
    {
        if (bufNative == 0 || _released)
        {
            return;
        }
        bool evictedAny = false;
        if (_storageCache != null)
        {
            int used = _storageCacheUsed;
            for (int i = 0; i < used; i++)
            {
                if (_storageCache[i].BufNative == bufNative)
                {
                    _storageCache[i].BufNative = 0;
                    _storageCache[i].Offset = 0;
                    _storageCache[i].Size = 0;
                    _storageCache[i].Stamp = 0;
                    ulong h = Interlocked.Exchange(ref _storageCache[i].Handle, 0);
                    if (h != 0)
                    {
                        if (Volatile.Read(ref _textureHandle) == h)
                        {
                            Interlocked.CompareExchange(ref _textureHandle, 0, h);
                        }
                        MetalRhiNative.TextureDestroy(_device, h);
                        evictedAny = true;
                    }
                }
            }
        }
        if (_bufferHandle != BufferHandle.Null && (_activeBufNative == bufNative || MetalBuffer.FromGalHandle(_bufferHandle) == bufNative))
        {
            _bufferHandle = BufferHandle.Null;
            _activeBufNative = 0ul;
            _offset = 0;
            _size = 0;
        }
        if (evictedAny)
        {
            NotifyStorageHandleChanged();
            _renderer?.PipelineImpl?.InvalidateComputeStageCache();
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        Volatile.Write(ref _released, true);
        _renderer?.UnregisterTexture(this);
        ulong activeBuf = _activeBufNative != 0ul ? _activeBufNative : (_bufferHandle != BufferHandle.Null ? MetalBuffer.FromGalHandle(_bufferHandle) : 0ul);
        _bufferHandle = BufferHandle.Null;
        _activeBufNative = 0ul;
        _offset = 0;
        _size = 0;
        bool destroyedAny = false;
        ulong cur = Interlocked.Exchange(ref _textureHandle, 0);
        int used = _storageCacheUsed;
        _storageCacheUsed = 0;
        if (_storageCache != null)
        {
            for (int i = 0; i < used; i++)
            {
                ulong slotBuf = _storageCache[i].BufNative;
                _storageCache[i].BufNative = 0;
                _storageCache[i].Offset = 0;
                _storageCache[i].Size = 0;
                _storageCache[i].Stamp = 0;
                if (slotBuf != 0)
                {
                    _renderer?.UntrackTextureBufferRef(slotBuf, this);
                }
                ulong ch = Interlocked.Exchange(ref _storageCache[i].Handle, 0);
                if (ch != 0)
                {
                    if (ch == cur) cur = 0;
                    MetalRhiNative.TextureDestroy(_device, ch);
                    destroyedAny = true;
                }
            }
        }
        if (activeBuf != 0)
        {
            _renderer?.UntrackTextureBufferRef(activeBuf, this);
        }
        if (cur != 0)
        {
            MetalRhiNative.TextureDestroy(_device, cur);
            destroyedAny = true;
        }
        if (destroyedAny)
        {
            NotifyStorageHandleChanged(clearSubscribers: true);
            _renderer?.PipelineImpl?.InvalidateComputeStageCache();
        }
        else if (Volatile.Read(ref _subCount) > 0)
        {
            NotifyStorageHandleChanged(clearSubscribers: true);
        }
    }
}
