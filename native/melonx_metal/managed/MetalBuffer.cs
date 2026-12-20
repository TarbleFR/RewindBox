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
    private int _refCount = 1;
    private int _disposed;
    private readonly Action _releaseAction;

    public ulong NativeHandle => Volatile.Read(ref _handle);
    public ulong SizeBytes { get; }
    public RbxMetalStorage Storage { get; }
    public nint HostPtr { get; }
    public Action ReleaseAction => _releaseAction;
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
        HostPtr = (handle != 0 && storage != RbxMetalStorage.Private)
            ? MetalRhiNative.BufferContents(device, handle, out _)
            : nint.Zero;
        _releaseAction = Release;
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

    public unsafe bool TryWriteEx(ulong offset, ReadOnlySpan<byte> data, out bool endedRenderPass)
    {
        endedRenderPass = false;
        ulong h = Volatile.Read(ref _handle);
        if (h == 0 || data.IsEmpty) return false;
        fixed (byte* ptr = data)
        {
            int st = MetalRhiNative.BufferWriteEx(_device, h, offset, (nint)ptr, (ulong)data.Length, out byte ended);
            endedRenderPass = ended != 0;
            return st == (int)RbxMetalStatus.Ok;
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
        return HostPtr != nint.Zero ? HostPtr : MetalRhiNative.BufferContents(_device, h, out _);
    }

    public bool TryAddRef()
    {
        while (true)
        {
            int current = Volatile.Read(ref _refCount);
            if (current <= 0) return false;
            if (Interlocked.CompareExchange(ref _refCount, current + 1, current) == current) return true;
        }
    }

    public void Release()
    {
        if (Interlocked.Decrement(ref _refCount) == 0)
        {
            ulong handle = Interlocked.Exchange(ref _handle, 0);
            if (handle != 0)
            {
                MetalRhiNative.BufferDestroy(_device, handle);
            }
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) == 0)
        {
            Release();
        }
    }
}
