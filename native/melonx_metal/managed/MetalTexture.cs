// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Runtime.InteropServices;
using System.Threading;
using Ryujinx.Common.Logging;
using Ryujinx.Common.Memory;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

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
    {
        _device = device;
        _handle = handle;
        NativeWidth = width;
        NativeHeight = height;
        Format = format;
        EffectiveStorage = effectiveStorage;
    }

    internal MetalTexture(
        MetalRenderer renderer,
        ulong device,
        ulong handle,
        TextureCreateInfo info,
        RbxMetalPixelFormat format,
        RbxMetalStorage effectiveStorage,
        bool isAlias = false,
        ulong backingHandle = 0)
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
    }

    public unsafe bool TryUpload2D(uint mipLevel, uint slice, uint x, uint y, uint width, uint height, uint bytesPerRow, ReadOnlySpan<byte> pixels)
    {
        ulong h = Volatile.Read(ref _handle);
        if (h == 0 || IsMemoryless || pixels.IsEmpty) return false;
        if (_renderer != null && _renderer.PipelineImpl.IsTextureUsedInActiveCmd(h))
        {
            _renderer.PipelineImpl.EndActiveRenderPass();
        }
        fixed (byte* ptr = pixels)
        {
            return MetalRhiNative.TextureUpload2D(_device, h, mipLevel, slice, x, y, width, height, bytesPerRow, (nint)ptr, (ulong)pixels.Length) == (int)RbxMetalStatus.Ok;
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

        int levels = Math.Min(Math.Max(1, Info.Levels - srcLevel), Math.Max(1, dstTex.Info.Levels - dstLevel));
        int layers = Math.Min(Math.Max(1, Info.GetLayers() - srcLayer), Math.Max(1, dstTex.Info.GetLayers() - dstLayer));
        bool is3D = Info.Target == Target.Texture3D && dstTex.Info.Target == Target.Texture3D;

        if (Format == dstTex.Format)
        {
            for (int lvl = 0; lvl < levels; lvl++)
            {
                int w = Math.Max(1, Math.Min(Info.Width >> (srcLevel + lvl), dstTex.Info.Width >> (dstLevel + lvl)));
                int h = Math.Max(1, Math.Min(Info.Height >> (srcLevel + lvl), dstTex.Info.Height >> (dstLevel + lvl)));
                int d = is3D ? Math.Max(1, Math.Min(Info.Depth >> (srcLevel + lvl), dstTex.Info.Depth >> (dstLevel + lvl))) : 1;
                int layerIter = is3D ? 1 : layers;
                for (int lyr = 0; lyr < layerIter; lyr++)
                {
                    MetalRhiNative.TextureCopy(
                        _device,
                        srcH, (uint)(is3D ? 0 : srcLayer + lyr), (uint)(srcLevel + lvl), 0, 0, 0,
                        dstH, (uint)(is3D ? 0 : dstLayer + lyr), (uint)(dstLevel + lvl), 0, 0, 0,
                        (uint)w, (uint)h, (uint)d);
                }
            }
        }
        else
        {
            CopyTo(
                destination,
                new Extents2D(0, 0, Width, Height),
                new Extents2D(0, 0, dstTex.Width, dstTex.Height),
                linearFilter: false);
        }
    }

    public void CopyTo(ITexture destination, Extents2D srcRegion, Extents2D dstRegion, bool linearFilter)
    {
        if (destination is not MetalTexture dstTex) return;
        ulong srcH = NativeHandle;
        ulong dstH = dstTex.NativeHandle;
        if (srcH == 0 || dstH == 0 || IsMemoryless || dstTex.IsMemoryless) return;
        _renderer?.PipelineImpl.EndActiveRenderPass();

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
    }

    public void CopyTo(BufferRange range, int layer, int level, int stride)
    {
        ulong srcH = NativeHandle;
        ulong bufH = MetalBuffer.FromGalHandle(range.Handle);
        if (srcH == 0 || bufH == 0 || IsMemoryless) return;
        _renderer?.PipelineImpl.EndActiveRenderPass();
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
        var viewDesc = new RbxMetalTextureViewDesc
        {
            SourceTexture = srcH,
            TextureType = (uint)MetalFormatTable.ToTextureType(info.Target),
            PixelFormat = (uint)viewFmt,
            FirstLevel = (uint)Math.Max(0, firstLevel),
            LevelCount = (uint)Math.Max(1, info.Levels),
            FirstLayer = (uint)Math.Max(0, firstLayer),
            LayerCount = (uint)Math.Max(1, info.GetLayers()),
            Swizzle = new RbxMetalSwizzle
            {
                R = MetalFormatTable.ToSwizzle(info.SwizzleR),
                G = MetalFormatTable.ToSwizzle(info.SwizzleG),
                B = MetalFormatTable.ToSwizzle(info.SwizzleB),
                A = MetalFormatTable.ToSwizzle(info.SwizzleA),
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
            var view = new MetalTexture(_renderer, _device, viewHandle, info, effectiveFormat, EffectiveStorage, isAlias: true);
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
        for (int layer = 0; layer < layers; layer++)
        {
            for (int level = 0; level < levels; level++)
            {
                int d = is3D ? Math.Max(1, Info.Depth >> level) : 1;
                int sliceSize = Math.Max(4, Info.GetMipSize2D(level));
                totalBytes += sliceSize * d;
            }
        }
        totalBytes = Math.Max(4, totalBytes);

        nint raw = Marshal.AllocHGlobal(totalBytes);
        new Span<byte>((void*)raw, totalBytes).Clear();

        if (!IsMemoryless)
        {
            int offset = 0;
            for (int layer = 0; layer < layers; layer++)
            {
                for (int level = 0; level < levels; level++)
                {
                    uint w = (uint)Math.Max(1, Info.Width >> level);
                    uint hPx = (uint)Math.Max(1, Info.Height >> level);
                    int d = is3D ? Math.Max(1, Info.Depth >> level) : 1;
                    uint bpr = (uint)Math.Max(4, Info.GetMipStride(level));
                    int sliceSize = Math.Max(4, Info.GetMipSize2D(level));
                    for (int z = 0; z < d; z++)
                    {
                        if (offset + sliceSize > totalBytes) break;
                        uint slice = is3D ? (uint)z : (uint)layer;
                        int status = MetalRhiNative.TextureReadback2D(_device, h, (uint)level, slice, w, hPx, bpr, raw + offset, (ulong)sliceSize);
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
            int layers = Math.Max(1, Info.GetLayers());
            int levels = Math.Max(1, Info.Levels);
            for (int layer = 0; layer < layers; layer++)
            {
                for (int level = 0; level < levels; level++)
                {
                    int w = Math.Max(1, Info.Width >> level);
                    int h = Math.Max(1, Info.Height >> level);
                    int d = Info.Target == Target.Texture3D ? Math.Max(1, Info.Depth >> level) : 1;
                    int bpr = Info.Width > 0 ? Info.GetMipStride(level) : w * 4;
                    int sliceSize = Info.Width > 0 ? Info.GetMipSize2D(level) : bpr * h;

                    int chunk = sliceSize * d;
                    if (offset + chunk > data.Length) chunk = data.Length - offset;
                    if (chunk <= 0) return;
                    SetRegionSpan(data.Span.Slice(offset, chunk), layer, level, 0, 0, 0, w, h, d, bpr, sliceSize);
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
            int w = Math.Max(1, Info.Width >> level);
            int h = Math.Max(1, Info.Height >> level);
            int d = Info.Target == Target.Texture3D ? Math.Max(1, Info.Depth >> level) : 1;
            int bpr = Info.Width > 0 ? Info.GetMipStride(level) : w * 4;
            int bpi = Info.Width > 0 ? Info.GetMipSize2D(level) : bpr * h;
            SetRegionSpan(data.Span, layer, level, 0, 0, 0, w, h, d, bpr, bpi);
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
            SetRegionSpan(data.Span, layer, level, region.X, region.Y, 0, w, h, 1, bpr, data.Length);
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
        if (_renderer != null && _renderer.PipelineImpl.IsTextureUsedInActiveCmd(texH))
        {
            _renderer.PipelineImpl.EndActiveRenderPass();
        }
        fixed (byte* ptr = pixels)
        {
            MetalRhiNative.TextureUploadRegion(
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
                (ulong)pixels.Length);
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
        _renderer?.UnregisterTexture(this);
        Dispose();
    }

    public void Dispose()
    {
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
    }
}

internal sealed class MetalTextureBuffer : ITexture, IDisposable
{
    private readonly MetalRenderer _renderer;
    private readonly ulong _device;
    private readonly TextureCreateInfo _info;
    private readonly RbxMetalPixelFormat _pixelFormat;
    private BufferHandle _bufferHandle;
    private int _offset;
    private int _size;
    private ulong _textureHandle;
    private bool _released;

    public int Width => _info.Width;
    public int Height => _info.Height;
    public ulong NativeHandle => Volatile.Read(ref _textureHandle);
    public ulong NativeTextureHandle => Volatile.Read(ref _textureHandle);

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

    public void SetStorage(BufferRange buffer)
    {
        if (_released) return;
        if (_bufferHandle == buffer.Handle && _offset == buffer.Offset && _size == buffer.Size && _textureHandle != 0)
        {
            return;
        }
        _renderer.PipelineImpl.EndActiveRenderPass();

        ulong old = Interlocked.Exchange(ref _textureHandle, 0);
        if (old != 0)
        {
            MetalRhiNative.TextureDestroy(_device, old);
        }

        _bufferHandle = buffer.Handle;
        _offset = buffer.Offset;
        _size = buffer.Size;

        ulong bufNative = MetalBuffer.FromGalHandle(buffer.Handle);
        if (bufNative == 0 || buffer.Size <= 0) return;

        uint bpp = Math.Max(1u, MetalFormatTable.GetBitsPerPixelApprox(_pixelFormat) / 8u);
        uint w = (uint)Math.Max(1, _info.Width);
        uint bpr = Math.Max(16u, (uint)((w * bpp + 15u) & ~15u));
        if (MetalRhiNative.TextureCreateFromBuffer(
                _device,
                bufNative,
                (ulong)Math.Max(0, buffer.Offset),
                w,
                (uint)Math.Max(1, _info.Height),
                bpr,
                (uint)_pixelFormat,
                out ulong newTex) == (int)RbxMetalStatus.Ok)
        {
            _textureHandle = newTex;
        }
    }

    public void Release()
    {
        _released = true;
        _renderer.UnregisterTexture(this);
        Dispose();
    }

    public void Dispose()
    {
        ulong h = Interlocked.Exchange(ref _textureHandle, 0);
        if (h != 0)
        {
            MetalRhiNative.TextureDestroy(_device, h);
        }
    }
}
