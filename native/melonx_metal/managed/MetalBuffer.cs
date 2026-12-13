// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Threading;

namespace Ryujinx.Library.Metal;

internal sealed class MetalBuffer : IDisposable
{
    private readonly ulong _device;
    private ulong _handle;

    public ulong SizeBytes { get; }
    public RbxMetalStorage Storage { get; }
    public bool IsUnifiedNoCopy => Storage == RbxMetalStorage.UnifiedNoCopy;
    public bool IsDemoted { get; internal set; }

    internal MetalBuffer(ulong device, ulong handle, ulong sizeBytes, RbxMetalStorage storage)
    {
        _device = device;
        _handle = handle;
        SizeBytes = sizeBytes;
        Storage = storage;
    }

    public unsafe bool TryWrite(ulong offset, ReadOnlySpan<byte> data)
    {
        ulong h = Volatile.Read(ref _handle);
        if (h == 0 || data.IsEmpty) return false;
        fixed (byte* ptr = data)
        {
            return MetalRhiNative.BufferWrite(_device, h, offset, (nint)ptr, (ulong)data.Length) == (int)RbxMetalStatus.Ok;
        }
    }

    public unsafe bool TryRead(ulong offset, Span<byte> destination)
    {
        ulong h = Volatile.Read(ref _handle);
        if (h == 0 || destination.IsEmpty) return false;
        fixed (byte* ptr = destination)
        {
            return MetalRhiNative.BufferRead(_device, h, offset, (nint)ptr, (ulong)destination.Length) == (int)RbxMetalStatus.Ok;
        }
    }

    public nint ContentsOrZero()
    {
        ulong h = Volatile.Read(ref _handle);
        if (h == 0) return nint.Zero;
        return MetalRhiNative.BufferContents(_device, h, out _);
    }

    public void Dispose()
    {
        ulong handle = Interlocked.Exchange(ref _handle, 0);
        if (handle != 0)
        {
            MetalRhiNative.BufferDestroy(_device, handle);
        }
    }
}
