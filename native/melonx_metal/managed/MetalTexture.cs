// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Threading;

namespace Ryujinx.Library.Metal;

internal sealed class MetalTexture : IDisposable
{
    private readonly ulong _device;
    private ulong _handle;

    public uint Width { get; }
    public uint Height { get; }
    public RbxMetalPixelFormat Format { get; }
    public RbxMetalStorage EffectiveStorage { get; }
    public bool IsMemoryless => EffectiveStorage == RbxMetalStorage.Memoryless;

    internal MetalTexture(ulong device, ulong handle, uint width, uint height, RbxMetalPixelFormat format, RbxMetalStorage effectiveStorage)
    {
        _device = device;
        _handle = handle;
        Width = width;
        Height = height;
        Format = format;
        EffectiveStorage = effectiveStorage;
    }

    public unsafe bool TryUpload2D(uint mipLevel, uint slice, uint x, uint y, uint width, uint height, uint bytesPerRow, ReadOnlySpan<byte> pixels)
    {
        ulong h = Volatile.Read(ref _handle);
        if (h == 0 || IsMemoryless || pixels.IsEmpty) return false;
        fixed (byte* ptr = pixels)
        {
            return MetalRhiNative.TextureUpload2D(_device, h, mipLevel, slice, x, y, width, height, bytesPerRow, (nint)ptr, (ulong)pixels.Length) == (int)RbxMetalStatus.Ok;
        }
    }

    public void Dispose()
    {
        ulong handle = Interlocked.Exchange(ref _handle, 0);
        if (handle != 0)
        {
            MetalRhiNative.TextureDestroy(_device, handle);
        }
    }
}
