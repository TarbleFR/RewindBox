// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Threading;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

internal sealed class MetalTextureArray : ITextureArray, IArrayRangeWriter<ITexture>, IArrayRangeWriter<ISampler>
{
    private const int MaxPageEntries = 1024;

    private readonly ulong _device;
    private readonly int _size;
    private readonly bool _isBuffer;
    private readonly MetalTexture[] _textures;
    private readonly MetalTextureBuffer[] _bufferTextures;
    private readonly MetalSampler[] _samplers;
    private readonly bool _trackedLarge;
    private readonly long _trackedBytes;
    private readonly object _sync = new();
    private ulong _nativeHandle;
    private bool _dirty;
    private int _dirtyTexStart = int.MaxValue;
    private int _dirtyTexEnd = -1;
    private int _dirtySampStart = int.MaxValue;
    private int _dirtySampEnd = -1;
    private bool _disposed;

    public bool IsBuffer => _isBuffer;
    public int Length => _size;

    public MetalTextureArray(ulong device, int size, bool isBuffer)
    {
        _device = device;
        _size = Math.Max(0, size);
        _isBuffer = isBuffer;
        if (isBuffer)
        {
            _bufferTextures = new MetalTextureBuffer[_size];
        }
        else
        {
            _textures = new MetalTexture[_size];
            _samplers = new MetalSampler[_size];
        }

        if (_size > TextureArrayInventory.LargeLength)
        {
            _trackedLarge = true;
            _trackedBytes = (long)_size * (isBuffer ? nint.Size : nint.Size * 2);
            Interlocked.Increment(ref TextureArrayInventory.LargeBackendArrays);
            Interlocked.Add(ref TextureArrayInventory.LargeBackendBytes, _trackedBytes);
        }

        if (_size > 0 && MetalRhiNative.ResourceArrayCreate(
                device,
                (uint)_size,
                isImage: 0,
                isBuffer: isBuffer ? (byte)1 : (byte)0,
                out ulong handle) == (int)RbxMetalStatus.Ok)
        {
            _nativeHandle = handle;
        }
    }

    public void SetSamplers(int index, ISampler[] samplers)
    {
        if (samplers == null) return;
        SetRange(index, samplers.AsSpan());
    }

    public void SetRange(int index, ReadOnlySpan<ISampler> elements)
    {
        if (_isBuffer || elements.IsEmpty || _samplers == null || _disposed) return;

        lock (_sync)
        {
            if (_disposed) return;
            int count = Math.Min(elements.Length, _size - index);
            if (index < 0 || count <= 0) return;

            for (int i = 0; i < count; i++)
            {
                _samplers[index + i] = elements[i] as MetalSampler;
            }

            _dirtySampStart = Math.Min(_dirtySampStart, index);
            _dirtySampEnd = Math.Max(_dirtySampEnd, index + count);
            _dirty = true;
        }
    }

    public void SetTextures(int index, ITexture[] textures)
    {
        if (textures == null) return;
        SetRange(index, textures.AsSpan());
    }

    public void SetRange(int index, ReadOnlySpan<ITexture> elements)
    {
        if (elements.IsEmpty || _disposed) return;

        lock (_sync)
        {
            if (_disposed) return;
            int count = Math.Min(elements.Length, _size - index);
            if (index < 0 || count <= 0) return;

            if (_isBuffer)
            {
                for (int i = 0; i < count; i++)
                {
                    _bufferTextures[index + i] = elements[i] as MetalTextureBuffer;
                }
            }
            else
            {
                for (int i = 0; i < count; i++)
                {
                    _textures[index + i] = elements[i] as MetalTexture;
                }
            }

            _dirtyTexStart = Math.Min(_dirtyTexStart, index);
            _dirtyTexEnd = Math.Max(_dirtyTexEnd, index + count);
            _dirty = true;
        }
    }

    public unsafe ulong FlushAndGetHandle()
    {
        lock (_sync)
        {
            if (_disposed || _nativeHandle == 0) return 0;

            if (_dirty)
            {
                if (_dirtyTexEnd > _dirtyTexStart)
                {
                    int start = _dirtyTexStart;
                    int end = _dirtyTexEnd;
                    Span<ulong> page = stackalloc ulong[MaxPageEntries];
                    int offset = start;
                    while (offset < end)
                    {
                        int chunk = Math.Min(MaxPageEntries, end - offset);
                        for (int i = 0; i < chunk; i++)
                        {
                            if (_isBuffer)
                            {
                                _bufferTextures[offset + i]?.EnsureNativeBufferViewSynced();
                                page[i] = _bufferTextures[offset + i]?.NativeHandle ?? 0;
                            }
                            else
                            {
                                page[i] = _textures[offset + i]?.NativeHandle ?? 0;
                            }
                        }

                        fixed (ulong* ptr = page)
                        {
                            MetalRhiNative.ResourceArraySetTextures(_device, _nativeHandle, (uint)offset, (uint)chunk, ptr);
                        }
                        offset += chunk;
                    }
                    _dirtyTexStart = int.MaxValue;
                    _dirtyTexEnd = -1;
                }

                if (!_isBuffer && _dirtySampEnd > _dirtySampStart)
                {
                    int start = _dirtySampStart;
                    int end = _dirtySampEnd;
                    Span<ulong> page = stackalloc ulong[MaxPageEntries];
                    int offset = start;
                    while (offset < end)
                    {
                        int chunk = Math.Min(MaxPageEntries, end - offset);
                        for (int i = 0; i < chunk; i++)
                        {
                            page[i] = _samplers[offset + i]?.NativeHandle ?? 0;
                        }

                        fixed (ulong* ptr = page)
                        {
                            MetalRhiNative.ResourceArraySetSamplers(_device, _nativeHandle, (uint)offset, (uint)chunk, ptr);
                        }
                        offset += chunk;
                    }
                    _dirtySampStart = int.MaxValue;
                    _dirtySampEnd = -1;
                }

                _dirty = false;
            }

            return _nativeHandle;
        }
    }

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;
            if (_trackedLarge)
            {
                Interlocked.Decrement(ref TextureArrayInventory.LargeBackendArrays);
                Interlocked.Add(ref TextureArrayInventory.LargeBackendBytes, -_trackedBytes);
            }
            ulong handle = Interlocked.Exchange(ref _nativeHandle, 0);
            if (handle != 0)
            {
                MetalRhiNative.ResourceArrayDestroy(_device, handle);
            }
            if (_textures != null) Array.Clear(_textures);
            if (_bufferTextures != null) Array.Clear(_bufferTextures);
            if (_samplers != null) Array.Clear(_samplers);
        }
    }
}

internal sealed class MetalImageArray : IImageArray, IArrayRangeWriter<ITexture>
{
    private const int MaxPageEntries = 1024;

    private readonly ulong _device;
    private readonly int _size;
    private readonly bool _isBuffer;
    private readonly MetalTexture[] _images;
    private readonly MetalTextureBuffer[] _bufferImages;
    private readonly bool _trackedLarge;
    private readonly long _trackedBytes;
    private readonly object _sync = new();
    private ulong _nativeHandle;
    private bool _dirty;
    private int _dirtyStart = int.MaxValue;
    private int _dirtyEnd = -1;
    private bool _disposed;

    public bool IsBuffer => _isBuffer;
    public int Length => _size;

    public MetalImageArray(ulong device, int size, bool isBuffer)
    {
        _device = device;
        _size = Math.Max(0, size);
        _isBuffer = isBuffer;
        if (isBuffer)
        {
            _bufferImages = new MetalTextureBuffer[_size];
        }
        else
        {
            _images = new MetalTexture[_size];
        }

        if (_size > TextureArrayInventory.LargeLength)
        {
            _trackedLarge = true;
            _trackedBytes = (long)_size * nint.Size;
            Interlocked.Increment(ref TextureArrayInventory.LargeBackendArrays);
            Interlocked.Add(ref TextureArrayInventory.LargeBackendBytes, _trackedBytes);
        }

        if (_size > 0 && MetalRhiNative.ResourceArrayCreate(
                device,
                (uint)_size,
                isImage: 1,
                isBuffer: isBuffer ? (byte)1 : (byte)0,
                out ulong handle) == (int)RbxMetalStatus.Ok)
        {
            _nativeHandle = handle;
        }
    }

    public void SetImages(int index, ITexture[] images)
    {
        if (images == null) return;
        SetRange(index, images.AsSpan());
    }

    public void SetRange(int index, ReadOnlySpan<ITexture> elements)
    {
        if (elements.IsEmpty || _disposed) return;

        lock (_sync)
        {
            if (_disposed) return;
            int count = Math.Min(elements.Length, _size - index);
            if (index < 0 || count <= 0) return;

            if (_isBuffer)
            {
                for (int i = 0; i < count; i++)
                {
                    _bufferImages[index + i] = elements[i] as MetalTextureBuffer;
                }
            }
            else
            {
                for (int i = 0; i < count; i++)
                {
                    _images[index + i] = elements[i] as MetalTexture;
                }
            }

            _dirtyStart = Math.Min(_dirtyStart, index);
            _dirtyEnd = Math.Max(_dirtyEnd, index + count);
            _dirty = true;
        }
    }

    public unsafe ulong FlushAndGetHandle()
    {
        lock (_sync)
        {
            if (_disposed || _nativeHandle == 0) return 0;

            if (_dirty && _dirtyEnd > _dirtyStart)
            {
                int start = _dirtyStart;
                int end = _dirtyEnd;
                Span<ulong> page = stackalloc ulong[MaxPageEntries];
                int offset = start;
                while (offset < end)
                {
                    int chunk = Math.Min(MaxPageEntries, end - offset);
                    for (int i = 0; i < chunk; i++)
                    {
                        if (_isBuffer)
                        {
                            _bufferImages[offset + i]?.EnsureNativeBufferViewSynced();
                            page[i] = _bufferImages[offset + i]?.NativeHandle ?? 0;
                        }
                        else
                        {
                            page[i] = _images[offset + i]?.NativeHandle ?? 0;
                        }
                    }

                    fixed (ulong* ptr = page)
                    {
                        MetalRhiNative.ResourceArraySetTextures(_device, _nativeHandle, (uint)offset, (uint)chunk, ptr);
                    }
                    offset += chunk;
                }

                _dirtyStart = int.MaxValue;
                _dirtyEnd = -1;
                _dirty = false;
            }

            return _nativeHandle;
        }
    }

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;
            if (_trackedLarge)
            {
                Interlocked.Decrement(ref TextureArrayInventory.LargeBackendArrays);
                Interlocked.Add(ref TextureArrayInventory.LargeBackendBytes, -_trackedBytes);
            }
            ulong handle = Interlocked.Exchange(ref _nativeHandle, 0);
            if (handle != 0)
            {
                MetalRhiNative.ResourceArrayDestroy(_device, handle);
            }
            if (_images != null) Array.Clear(_images);
            if (_bufferImages != null) Array.Clear(_bufferImages);
        }
    }
}
