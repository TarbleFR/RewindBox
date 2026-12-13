// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;

namespace Ryujinx.Library.Metal;

internal sealed class MetalMemoryAllocator
{
    private readonly ulong _device;
    private readonly MetalCapabilities _caps;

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
        finally
        {
            handle.Free();
        }
    }

    public bool TryCreateBuffer(ulong sizeBytes, RbxMetalStorage storage, RbxMetalBufferUsage usage, bool allowHeapSuballoc, out MetalBuffer buffer)
    {
        buffer = null;
        int status = MetalRhiNative.BufferCreate(
            _device,
            sizeBytes,
            (uint)storage,
            (uint)usage,
            allowHeapSuballoc ? (byte)1 : (byte)0,
            out ulong handle);
        if (status != (int)RbxMetalStatus.Ok || handle == 0)
        {
            return false;
        }
        buffer = new MetalBuffer(_device, handle, sizeBytes, storage);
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

        int status = MetalRhiNative.TextureCreate(_device, ref desc, out ulong handle, out uint effectiveStorage);
        if (status != (int)RbxMetalStatus.Ok || handle == 0)
        {
            return false;
        }

        texture = new MetalTexture(_device, handle, width, height, format, (RbxMetalStorage)effectiveStorage);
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
        byte* buffer = stackalloc byte[512];
        int len = MetalRhiNative.FormatMemorySummary(_device, buffer, 512);
        if (len <= 0)
        {
            return string.Empty;
        }
        int bounded = len < 512 ? len : 511;
        return Encoding.UTF8.GetString(buffer, bounded);
    }
}
