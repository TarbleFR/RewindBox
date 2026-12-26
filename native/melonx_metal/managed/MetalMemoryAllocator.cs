// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

internal sealed class MetalMemoryAllocator : IDisposable
{
    private readonly ulong _device;
    private readonly MetalCapabilities _caps;
    private const int FastBufferSlots = 8192;
    private readonly MetalBuffer[] _fastBuffers = new MetalBuffer[FastBufferSlots];
    private readonly ConcurrentDictionary<ulong, MetalBuffer> _buffers = new();
    private readonly ConcurrentDictionary<long, (nint Address, ulong Size, Action OnReleased)> _preparedMappings = new();
    private long _nextToken = 1;

    public MetalMemoryAllocator(ulong device, MetalCapabilities caps)
    {
        _device = device;
        _caps = caps;
    }

    [UnmanagedCallersOnly(CallConvs = new[] { typeof(CallConvCdecl) })]
    private static void OnNativeUnifiedRelease(nint userCtx, nint hostPtr, ulong size)
    {
        if (userCtx == nint.Zero) return;
        GCHandle handle = GCHandle.FromIntPtr(userCtx);
        try
        {
            if (handle.Target is Action callback)
            {
                callback();
            }
        }
        catch
        {
        }
        finally
        {
            handle.Free();
        }
    }

    public bool TryGetBuffer(BufferHandle handle, out MetalBuffer buffer)
    {
        ulong id = MetalBuffer.FromGalHandle(handle);
        uint slot = (uint)id;
        if (slot < FastBufferSlots)
        {
            MetalBuffer fast = Volatile.Read(ref _fastBuffers[slot]);
            if (fast != null && fast.NativeHandle == id)
            {
                buffer = fast;
                return true;
            }
        }
        return _buffers.TryGetValue(id, out buffer);
    }

    public bool TryCreateBuffer(ulong sizeBytes, RbxMetalStorage storage, RbxMetalBufferUsage usage, bool allowHeapSuballoc, out MetalBuffer buffer)
    {
        buffer = null;
        int status = MetalRhiNative.BufferCreate(
            _device,
            Math.Max(16ul, sizeBytes),
            (uint)storage,
            (uint)usage,
            allowHeapSuballoc ? (byte)1 : (byte)0,
            out ulong handle);
        if (status != (int)RbxMetalStatus.Ok || handle == 0)
        {
            return false;
        }
        buffer = new MetalBuffer(_device, handle, Math.Max(16ul, sizeBytes), storage);
        _buffers[handle] = buffer;
        uint slot = (uint)handle;
        if (slot < FastBufferSlots)
        {
            Volatile.Write(ref _fastBuffers[slot], buffer);
        }
        return true;
    }

    public unsafe bool TryCreateUnifiedNoCopy(nint hostPtr, ulong sizeBytes, RbxMetalBufferUsage usage, Action onReleased, out MetalBuffer buffer)
    {
        buffer = null;
        if (!_caps.SupportsNoCopy16k || hostPtr == nint.Zero || sizeBytes == 0)
        {
            return false;
        }

        ulong page = _caps.PageSizeBytes != 0 ? _caps.PageSizeBytes : 16384u;
        if (((ulong)hostPtr % page) != 0 || (sizeBytes % page) != 0)
        {
            return false;
        }

        GCHandle releaseHandle = default;
        nint ctxPtr = nint.Zero;
        if (onReleased != null)
        {
            releaseHandle = GCHandle.Alloc(onReleased, GCHandleType.Normal);
            ctxPtr = GCHandle.ToIntPtr(releaseHandle);
        }

        int status = MetalRhiNative.BufferCreateUnifiedNoCopy(
            _device,
            hostPtr,
            sizeBytes,
            (uint)usage,
            &OnNativeUnifiedRelease,
            ctxPtr,
            out ulong handle);

        if (status != (int)RbxMetalStatus.Ok || handle == 0)
        {
            if (releaseHandle.IsAllocated)
            {
                releaseHandle.Free();
            }
            return false;
        }

        buffer = new MetalBuffer(_device, handle, sizeBytes, RbxMetalStorage.UnifiedNoCopy);
        _buffers[handle] = buffer;
        uint slot = (uint)handle;
        if (slot < FastBufferSlots)
        {
            Volatile.Write(ref _fastBuffers[slot], buffer);
        }
        return true;
    }

    public bool PrepareUnifiedBufferMapping(nint address, ulong size, Action onReleased, out long importToken)
    {
        importToken = 0;
        if (!_caps.SupportsNoCopy16k || address == 0 || size == 0)
        {
            return false;
        }

        ulong page = _caps.PageSizeBytes != 0 ? _caps.PageSizeBytes : 16384u;
        if (((ulong)address % page) != 0 || (size % page) != 0)
        {
            return false;
        }

        long token = Interlocked.Increment(ref _nextToken);
        _preparedMappings[token] = (address, size, onReleased);
        importToken = token;
        return true;
    }

    public MetalBuffer CreateSharedCopyBuffer(nint pointer, int size)
    {
        if (size <= 0) return null;
        const RbxMetalBufferUsage usage =
            RbxMetalBufferUsage.Uniform | RbxMetalBufferUsage.Vertex | RbxMetalBufferUsage.Index |
            RbxMetalBufferUsage.Storage | RbxMetalBufferUsage.Indirect;
        if (!TryCreateBuffer((ulong)Math.Max(16, size), RbxMetalStorage.Shared, usage, allowHeapSuballoc: size <= 512 * 1024, out var shared))
        {
            return null;
        }
        if (pointer != 0 && size > 0)
        {
            unsafe
            {
                shared.TryWrite(0, new ReadOnlySpan<byte>((void*)pointer, size));
            }
        }
        return shared;
    }

    public MetalBuffer CreateBufferFromImportToken(nint pointer, int size, long importToken, bool fullGpuUsage, bool requireUnified = false)
    {
        Action onReleased = null;
        if (importToken != 0 && _preparedMappings.TryRemove(importToken, out var mapping))
        {
            onReleased = mapping.OnReleased;
        }

        if (size <= 0)
        {
            onReleased?.Invoke();
            return null;
        }

        var usage = fullGpuUsage
            ? (RbxMetalBufferUsage.Uniform | RbxMetalBufferUsage.Vertex | RbxMetalBufferUsage.Index | RbxMetalBufferUsage.Storage | RbxMetalBufferUsage.Indirect)
            : RbxMetalBufferUsage.Staging;

        if (TryCreateUnifiedNoCopy(pointer, (ulong)size, usage, onReleased, out var unified))
        {
            return unified;
        }

        if (requireUnified)
        {
            onReleased?.Invoke();
            return null;
        }

        // Clean fallback for imported buffers: allocate shared Metal buffer, copy initial guest bytes, and fire release callback.
        TryCreateBuffer((ulong)Math.Max(16, size), RbxMetalStorage.Shared, usage, allowHeapSuballoc: size <= 512 * 1024, out var shared);
        if (shared != null && pointer != 0 && size > 0)
        {
            unsafe
            {
                shared.TryWrite(0, new ReadOnlySpan<byte>((void*)pointer, size));
            }
        }
        onReleased?.Invoke();
        return shared;
    }

    public void DestroyBuffer(BufferHandle handle)
    {
        ulong id = MetalBuffer.FromGalHandle(handle);
        if (id != 0)
        {
            uint slot = (uint)id;
            if (slot < FastBufferSlots)
            {
                MetalBuffer cur = Volatile.Read(ref _fastBuffers[slot]);
                if (cur != null && cur.NativeHandle == id)
                {
                    Volatile.Write(ref _fastBuffers[slot], null);
                }
            }
            if (_buffers.TryRemove(id, out var buf))
            {
                buf.Dispose();
            }
        }
    }

    public bool TryCreateTextureHandle(
        uint width,
        uint height,
        uint depthOrLayers,
        uint mipLevels,
        uint sampleCount,
        RbxMetalTextureType type,
        RbxMetalPixelFormat format,
        RbxMetalTextureUsage usage,
        RbxMetalStorage storageHint,
        bool allowHeapSuballoc,
        out ulong handle,
        out RbxMetalStorage effectiveStorage)
    {
        handle = 0;
        effectiveStorage = storageHint;
        var desc = new RbxMetalTextureDesc
        {
            Width = width,
            Height = height,
            DepthOrLayers = depthOrLayers,
            MipLevels = mipLevels,
            SampleCount = sampleCount,
            TextureType = (uint)type,
            PixelFormat = (uint)format,
            Usage = (uint)usage,
            StorageHint = (uint)storageHint,
            AllowHeapSuballoc = allowHeapSuballoc ? (byte)1 : (byte)0,
        };

        int status = MetalRhiNative.TextureCreate(_device, ref desc, out handle, out uint rawEffective);
        if (status != (int)RbxMetalStatus.Ok || handle == 0)
        {
            handle = 0;
            return false;
        }
        effectiveStorage = (RbxMetalStorage)rawEffective;
        return true;
    }

    public bool TryCreateTexture(
        uint width,
        uint height,
        uint depthOrLayers,
        uint mipLevels,
        uint sampleCount,
        RbxMetalTextureType type,
        RbxMetalPixelFormat format,
        RbxMetalTextureUsage usage,
        RbxMetalStorage storageHint,
        bool allowHeapSuballoc,
        out MetalTexture texture)
    {
        texture = null;
        if (!TryCreateTextureHandle(
                width, height, depthOrLayers, mipLevels, sampleCount,
                type, format, usage, storageHint, allowHeapSuballoc,
                out ulong handle, out RbxMetalStorage effectiveStorage))
        {
            return false;
        }

        texture = new MetalTexture(_device, handle, width, height, format, effectiveStorage);
        return true;
    }

    public ulong TrimIfConstrained(int deviceAvailablePercent)
    {
        if (MetalRhiNative.MemoryTrim(_device, deviceAvailablePercent, out ulong reclaimed) == (int)RbxMetalStatus.Ok)
        {
            return reclaimed;
        }
        return 0;
    }

    public bool TryGetStats(out RbxMetalMemoryStats stats) =>
        MetalRhiNative.GetMemoryStats(_device, out stats) == (int)RbxMetalStatus.Ok;

    public unsafe string FormatSummary()
    {
        byte* buffer = stackalloc byte[1280];
        int len = MetalRhiNative.FormatMemorySummary(_device, buffer, 1280);
        if (len <= 0)
        {
            return string.Empty;
        }
        int bounded = len < 1280 ? len : 1279;
        return Encoding.UTF8.GetString(buffer, bounded);
    }

    public void Dispose()
    {
        foreach (var kv in _preparedMappings)
        {
            if (_preparedMappings.TryRemove(kv.Key, out var pending))
            {
                pending.OnReleased?.Invoke();
            }
        }
        Array.Clear(_fastBuffers);
        foreach (var kv in _buffers)
        {
            if (_buffers.TryRemove(kv.Key, out var buf))
            {
                buf.Dispose();
            }
        }
    }
}
