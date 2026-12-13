// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Runtime.CompilerServices;
using System.Threading;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

internal sealed class MetalBuffer : IDisposable
{
    private readonly ulong _device;
    private ulong _handle;

    public ulong NativeHandle => Volatile.Read(ref _handle);
    public ulong SizeBytes { get; }
    public RbxMetalStorage Storage { get; }
    public bool IsUnifiedNoCopy => Storage == RbxMetalStorage.UnifiedNoCopy;
    public bool IsDemoted { get; internal set; }
    public ulong LastWrittenSync { get; set; }
    public ulong LastReadSync { get; set; }

    internal MetalBuffer(ulong device, ulong handle, ulong sizeBytes, RbxMetalStorage storage)
    {
        _device = device;
        _handle = handle;
        SizeBytes = sizeBytes;
        Storage = storage;
    }

    public static BufferHandle ToGalHandle(ulong id) => Unsafe.As<ulong, BufferHandle>(ref id);

    public static ulong FromGalHandle(BufferHandle handle) => Unsafe.As<BufferHandle, ulong>(ref handle);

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

    public bool TryFill(ulong offset, ulong size, uint value)
    {
        ulong h = Volatile.Read(ref _handle);
        if (h == 0 || size == 0) return false;
        return MetalRhiNative.BufferFill(_device, h, offset, size, value) == (int)RbxMetalStatus.Ok;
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
