// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Collections.Generic;
using System.Threading;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

internal static class MetalResourceEpoch
{
    private static long _textureEpoch = 1;
    private static long _textureBufferEpoch = 1;
    private static long _samplerEpoch = 1;
    private static long _resourceArrayMutationEpoch = 1;

    public static long TextureEpoch => Volatile.Read(ref _textureEpoch);
    public static long TextureBufferEpoch => Volatile.Read(ref _textureBufferEpoch);
    public static long AnyTextureEpoch => Volatile.Read(ref _textureEpoch) + Volatile.Read(ref _textureBufferEpoch);
    public static long SamplerEpoch => Volatile.Read(ref _samplerEpoch);
    public static long ResourceArrayMutationEpoch => Volatile.Read(ref _resourceArrayMutationEpoch);

    public static void BumpTexture() => Interlocked.Increment(ref _textureEpoch);
    public static void BumpTextureBuffer() => Interlocked.Increment(ref _textureBufferEpoch);
    public static void BumpSampler() => Interlocked.Increment(ref _samplerEpoch);
    public static void BumpResourceArrayMutation() => Interlocked.Increment(ref _resourceArrayMutationEpoch);
}

internal sealed class MetalTextureArray : ITextureArray, IArrayRangeWriter<ITexture>, IArrayRangeWriter<ISampler>
{
    private const int MaxPageEntries = 1024;

    private readonly ulong _device;
    private readonly int _size;
    private readonly bool _isBuffer;
    private readonly ITexture[] _textures;
    private readonly MetalSampler[] _samplers;
    private readonly ulong[] _textureHandles;
    private readonly ulong[] _samplerHandles;
    private readonly bool _trackedLarge;
    private readonly long _trackedBytes;
    private readonly object _sync = new();
    private ulong _nativeHandle;
    private bool _dirty;
    private int _dirtyFlag;
    private int _dirtyTexStart = int.MaxValue;
    private int _dirtyTexEnd = -1;
    private int _dirtySampStart = int.MaxValue;
    private int _dirtySampEnd = -1;
    private bool _disposed;
    private long _checkedTboEpoch = -1;
    private long _checkedSamplerEpoch = -1;
    private long _mutationVersion = 1;
    private int _maxPopulatedEnd;
    private readonly List<int> _tboSlotIndices = new();
    private readonly HashSet<int> _tboSlotSet = new();
    private int _tboSlotCount;

    public bool IsBuffer => _isBuffer;
    public int Length => _size;
    public long MutationVersion => Volatile.Read(ref _mutationVersion);
    public bool NeedsFlush =>
        Volatile.Read(ref _dirtyFlag) != 0 ||
        (Volatile.Read(ref _tboSlotCount) > 0 && MetalResourceEpoch.TextureBufferEpoch != Volatile.Read(ref _checkedTboEpoch)) ||
        (!_isBuffer && _samplers != null && MetalResourceEpoch.SamplerEpoch != Volatile.Read(ref _checkedSamplerEpoch));

    public MetalTextureArray(ulong device, int size, bool isBuffer)
    {
        _device = device;
        _size = Math.Max(0, size);
        _isBuffer = isBuffer;
        _textures = new ITexture[_size];
        _textureHandles = new ulong[_size];
        if (!isBuffer)
        {
            _samplers = new MetalSampler[_size];
            _samplerHandles = new ulong[_size];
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

            Volatile.Write(ref _dirtyFlag, 1);
            for (int i = 0; i < count; i++)
            {
                MetalSampler s = elements[i] as MetalSampler;
                _samplers[index + i] = s;
                _samplerHandles[index + i] = s?.NativeHandle ?? 0ul;
                if (s != null && index + i + 1 > _maxPopulatedEnd)
                {
                    _maxPopulatedEnd = index + i + 1;
                }
            }

            _dirtySampStart = Math.Min(_dirtySampStart, index);
            _dirtySampEnd = Math.Max(_dirtySampEnd, index + count);
            _dirty = true;
            Interlocked.Increment(ref _mutationVersion);
            MetalResourceEpoch.BumpResourceArrayMutation();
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

            Volatile.Write(ref _dirtyFlag, 1);
            for (int i = 0; i < count; i++)
            {
                int slot = index + i;
                ITexture tex = elements[i];
                _textures[slot] = tex;
                _textureHandles[slot] = GetTextureNativeHandle(tex);
                if (tex is MetalTextureBuffer)
                {
                    if (_tboSlotSet.Add(slot))
                    {
                        _tboSlotIndices.Add(slot);
                        Volatile.Write(ref _tboSlotCount, _tboSlotIndices.Count);
                    }
                }
                else if (_tboSlotSet.Remove(slot))
                {
                    int removeIdx = _tboSlotIndices.IndexOf(slot);
                    if (removeIdx >= 0)
                    {
                        int last = _tboSlotIndices.Count - 1;
                        _tboSlotIndices[removeIdx] = _tboSlotIndices[last];
                        _tboSlotIndices.RemoveAt(last);
                    }
                    Volatile.Write(ref _tboSlotCount, _tboSlotIndices.Count);
                }
                if (tex != null)
                {
                    if (tex is MetalTexture mt) mt.AsyncState.MarkInBindlessArray();
                    if (slot + 1 > _maxPopulatedEnd)
                    {
                        _maxPopulatedEnd = slot + 1;
                    }
                }
            }

            _dirtyTexStart = Math.Min(_dirtyTexStart, index);
            _dirtyTexEnd = Math.Max(_dirtyTexEnd, index + count);
            _dirty = true;
            Interlocked.Increment(ref _mutationVersion);
            MetalResourceEpoch.BumpResourceArrayMutation();
        }
    }

    private static ulong GetTextureNativeHandle(ITexture tex)
    {
        if (tex is MetalTexture mt) return mt.NativeHandle;
        if (tex is MetalTextureBuffer mtb)
        {
            mtb.EnsureNativeBufferViewSynced();
            return mtb.NativeHandle;
        }
        return 0ul;
    }

    public ulong GetTextureHandle(int index)
    {
        if ((uint)index >= (uint)_size) return 0ul;
        lock (_sync)
        {
            if (_disposed) return 0ul;
            ITexture tex = _textures[index];
            return tex != null ? GetTextureNativeHandle(tex) : _textureHandles[index];
        }
    }

    public ulong GetSamplerHandle(int index)
    {
        if (_samplers == null || (uint)index >= (uint)_size) return 0ul;
        lock (_sync)
        {
            if (_disposed) return 0ul;
            return _samplers[index]?.NativeHandle ?? _samplerHandles[index];
        }
    }

    public unsafe ulong FlushAndGetHandle()
    {
        if (!NeedsFlush && !_disposed)
        {
            ulong fastHandle = Volatile.Read(ref _nativeHandle);
            if (fastHandle != 0)
            {
                return fastHandle;
            }
        }

        lock (_sync)
        {
            if (_disposed || _nativeHandle == 0) return 0;

            long curTboEpoch = MetalResourceEpoch.TextureBufferEpoch;
            long curSampEpoch = MetalResourceEpoch.SamplerEpoch;
            bool checkTbo = _tboSlotIndices.Count > 0 && curTboEpoch != _checkedTboEpoch;
            bool checkSamp = !_isBuffer && _samplers != null && curSampEpoch != _checkedSamplerEpoch;
            if (checkTbo || checkSamp)
            {
                bool staleDetected = false;
                if (checkTbo)
                {
                    // Native TextureDestroy already scrubs destroyed MetalTextures in O(1);
                    // only check slots holding MetalTextureBuffer whose backing view can swap via SetStorage.
                    int writeIdx = 0;
                    for (int k = 0; k < _tboSlotIndices.Count; k++)
                    {
                        int slot = _tboSlotIndices[k];
                        if (!_tboSlotSet.Contains(slot)) continue;
                        ITexture tex = _textures[slot];
                        if (tex is not MetalTextureBuffer mtb)
                        {
                            _tboSlotSet.Remove(slot);
                            continue;
                        }
                        mtb.EnsureNativeBufferViewSynced();
                        ulong cur = mtb.NativeHandle;
                        if (cur != _textureHandles[slot])
                        {
                            _textureHandles[slot] = cur;
                            staleDetected = true;
                            ulong one = cur;
                            MetalRhiNative.ResourceArraySetTextures(_device, _nativeHandle, (uint)slot, 1u, &one);
                        }
                        if (cur == 0ul)
                        {
                            _textures[slot] = null;
                            _tboSlotSet.Remove(slot);
                            continue;
                        }
                        _tboSlotIndices[writeIdx++] = slot;
                    }
                    if (writeIdx < _tboSlotIndices.Count)
                    {
                        _tboSlotIndices.RemoveRange(writeIdx, _tboSlotIndices.Count - writeIdx);
                    }
                    Volatile.Write(ref _tboSlotCount, _tboSlotIndices.Count);
                    Volatile.Write(ref _checkedTboEpoch, curTboEpoch);
                }

                if (checkSamp)
                {
                    int scanLimit = Math.Min(_size, _maxPopulatedEnd);
                    for (int i = 0; i < scanLimit; i++)
                    {
                        MetalSampler samp = _samplers[i];
                        if (samp != null && samp.NativeHandle != _samplerHandles[i])
                        {
                            if (samp.NativeHandle == 0ul)
                            {
                                _samplers[i] = null;
                            }
                            _dirtySampStart = Math.Min(_dirtySampStart, i);
                            _dirtySampEnd = Math.Max(_dirtySampEnd, i + 1);
                            _dirty = true;
                            staleDetected = true;
                        }
                    }
                    Volatile.Write(ref _checkedSamplerEpoch, curSampEpoch);
                }

                if (staleDetected)
                {
                    Interlocked.Increment(ref _mutationVersion);
                    MetalResourceEpoch.BumpResourceArrayMutation();
                }
            }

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
                            ulong h = GetTextureNativeHandle(_textures[offset + i]);
                            _textureHandles[offset + i] = h;
                            page[i] = h;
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
                            ulong sh = _samplers[offset + i]?.NativeHandle ?? 0ul;
                            _samplerHandles[offset + i] = sh;
                            page[i] = sh;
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
            Volatile.Write(ref _dirtyFlag, 0);

            return _nativeHandle;
        }
    }

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;
            Volatile.Write(ref _dirtyFlag, 0);
            _tboSlotIndices.Clear();
            _tboSlotSet.Clear();
            Volatile.Write(ref _tboSlotCount, 0);
            Interlocked.Increment(ref _mutationVersion);
            MetalResourceEpoch.BumpResourceArrayMutation();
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
            if (_samplers != null) Array.Clear(_samplers);
            Array.Clear(_textureHandles);
            if (_samplerHandles != null) Array.Clear(_samplerHandles);
        }
    }
}

internal sealed class MetalImageArray : IImageArray, IArrayRangeWriter<ITexture>
{
    private const int MaxPageEntries = 1024;

    private readonly ulong _device;
    private readonly int _size;
    private readonly bool _isBuffer;
    private readonly ITexture[] _images;
    private readonly ulong[] _imageHandles;
    private readonly bool _trackedLarge;
    private readonly long _trackedBytes;
    private readonly object _sync = new();
    private ulong _nativeHandle;
    private bool _dirty;
    private int _dirtyFlag;
    private int _dirtyStart = int.MaxValue;
    private int _dirtyEnd = -1;
    private bool _disposed;
    private long _checkedTboEpoch = -1;
    private long _mutationVersion = 1;
    private int _maxPopulatedEnd;
    private readonly List<int> _tboSlotIndices = new();
    private readonly HashSet<int> _tboSlotSet = new();
    private int _tboSlotCount;

    public bool IsBuffer => _isBuffer;
    public int Length => _size;
    public long MutationVersion => Volatile.Read(ref _mutationVersion);
    public bool NeedsFlush =>
        Volatile.Read(ref _dirtyFlag) != 0 ||
        (Volatile.Read(ref _tboSlotCount) > 0 && MetalResourceEpoch.TextureBufferEpoch != Volatile.Read(ref _checkedTboEpoch));

    public MetalImageArray(ulong device, int size, bool isBuffer)
    {
        _device = device;
        _size = Math.Max(0, size);
        _isBuffer = isBuffer;
        _images = new ITexture[_size];
        _imageHandles = new ulong[_size];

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

            Volatile.Write(ref _dirtyFlag, 1);
            for (int i = 0; i < count; i++)
            {
                int slot = index + i;
                ITexture tex = elements[i];
                _images[slot] = tex;
                _imageHandles[slot] = GetImageNativeHandle(tex);
                if (tex is MetalTextureBuffer)
                {
                    if (_tboSlotSet.Add(slot))
                    {
                        _tboSlotIndices.Add(slot);
                        Volatile.Write(ref _tboSlotCount, _tboSlotIndices.Count);
                    }
                }
                else if (_tboSlotSet.Remove(slot))
                {
                    int removeIdx = _tboSlotIndices.IndexOf(slot);
                    if (removeIdx >= 0)
                    {
                        int last = _tboSlotIndices.Count - 1;
                        _tboSlotIndices[removeIdx] = _tboSlotIndices[last];
                        _tboSlotIndices.RemoveAt(last);
                    }
                    Volatile.Write(ref _tboSlotCount, _tboSlotIndices.Count);
                }
                if (tex != null)
                {
                    if (tex is MetalTexture mt) mt.AsyncState.MarkInBindlessArray();
                    if (slot + 1 > _maxPopulatedEnd)
                    {
                        _maxPopulatedEnd = slot + 1;
                    }
                }
            }

            _dirtyStart = Math.Min(_dirtyStart, index);
            _dirtyEnd = Math.Max(_dirtyEnd, index + count);
            _dirty = true;
            Interlocked.Increment(ref _mutationVersion);
            MetalResourceEpoch.BumpResourceArrayMutation();
        }
    }

    private static ulong GetImageNativeHandle(ITexture tex)
    {
        if (tex is MetalTexture mt) return mt.NativeHandle;
        if (tex is MetalTextureBuffer mtb)
        {
            mtb.EnsureNativeBufferViewSynced();
            return mtb.NativeHandle;
        }
        return 0ul;
    }

    public ulong GetTextureHandle(int index)
    {
        if ((uint)index >= (uint)_size) return 0ul;
        lock (_sync)
        {
            if (_disposed) return 0ul;
            ITexture tex = _images[index];
            if (tex is MetalTexture mt) return mt.NativeHandle;
            if (tex is MetalTextureBuffer mtb)
            {
                mtb.EnsureNativeBufferViewSynced();
                return mtb.NativeHandle;
            }
            return _imageHandles[index];
        }
    }

    public unsafe ulong FlushAndGetHandle()
    {
        if (!NeedsFlush && !_disposed)
        {
            ulong fastHandle = Volatile.Read(ref _nativeHandle);
            if (fastHandle != 0)
            {
                return fastHandle;
            }
        }

        lock (_sync)
        {
            if (_disposed || _nativeHandle == 0) return 0;

            long curTboEpoch = MetalResourceEpoch.TextureBufferEpoch;
            if (_tboSlotIndices.Count > 0 && curTboEpoch != _checkedTboEpoch)
            {
                bool staleDetected = false;
                int writeIdx = 0;
                for (int k = 0; k < _tboSlotIndices.Count; k++)
                {
                    int slot = _tboSlotIndices[k];
                    if (!_tboSlotSet.Contains(slot)) continue;
                    ITexture tex = _images[slot];
                    if (tex is not MetalTextureBuffer mtb)
                    {
                        _tboSlotSet.Remove(slot);
                        continue;
                    }
                    mtb.EnsureNativeBufferViewSynced();
                    ulong cur = mtb.NativeHandle;
                    if (cur != _imageHandles[slot])
                    {
                        _imageHandles[slot] = cur;
                        staleDetected = true;
                        ulong one = cur;
                        MetalRhiNative.ResourceArraySetTextures(_device, _nativeHandle, (uint)slot, 1u, &one);
                    }
                    if (cur == 0ul)
                    {
                        _images[slot] = null;
                        _tboSlotSet.Remove(slot);
                        continue;
                    }
                    _tboSlotIndices[writeIdx++] = slot;
                }
                if (writeIdx < _tboSlotIndices.Count)
                {
                    _tboSlotIndices.RemoveRange(writeIdx, _tboSlotIndices.Count - writeIdx);
                }
                Volatile.Write(ref _tboSlotCount, _tboSlotIndices.Count);
                if (staleDetected)
                {
                    Interlocked.Increment(ref _mutationVersion);
                    MetalResourceEpoch.BumpResourceArrayMutation();
                }
                Volatile.Write(ref _checkedTboEpoch, curTboEpoch);
            }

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
                        ulong h = GetImageNativeHandle(_images[offset + i]);
                        _imageHandles[offset + i] = h;
                        page[i] = h;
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
            Volatile.Write(ref _dirtyFlag, 0);

            return _nativeHandle;
        }
    }

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;
            Volatile.Write(ref _dirtyFlag, 0);
            _tboSlotIndices.Clear();
            _tboSlotSet.Clear();
            Volatile.Write(ref _tboSlotCount, 0);
            Interlocked.Increment(ref _mutationVersion);
            MetalResourceEpoch.BumpResourceArrayMutation();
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
            Array.Clear(_imageHandles);
        }
    }
}
