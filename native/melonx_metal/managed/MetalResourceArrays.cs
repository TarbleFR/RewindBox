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

internal interface ITboArraySubscriber
{
    void NotifyTboSlotDirty(int slot, MetalTextureBuffer sender);
}

internal sealed class DirtySpanTracker
{
    private const int MergeGap = 16;
    private const int MaxSpans = 64;

    private readonly List<(int Start, int End)> _spans = new();

    public int Count => _spans.Count;
    public bool HasSpans => _spans.Count > 0;
    public (int Start, int End) this[int index] => _spans[index];

    public void Clear() => _spans.Clear();

    public bool Contains(int slot)
    {
        int lo = 0;
        int hi = _spans.Count - 1;
        while (lo <= hi)
        {
            int mid = lo + ((hi - lo) >> 1);
            var span = _spans[mid];
            if (slot < span.Start)
            {
                hi = mid - 1;
            }
            else if (slot >= span.End)
            {
                lo = mid + 1;
            }
            else
            {
                return true;
            }
        }
        return false;
    }

    public void Add(int start, int end)
    {
        if (start >= end) return;

        int n = _spans.Count;
        if (n == 0)
        {
            _spans.Add((start, end));
            return;
        }

        // Fast path: extend or append at tail.
        var last = _spans[n - 1];
        if (start > last.End + MergeGap)
        {
            _spans.Add((start, end));
            if (_spans.Count > MaxSpans)
            {
                CoalesceClosestPair();
            }
            return;
        }
        if (start >= last.Start)
        {
            if (end > last.End)
            {
                _spans[n - 1] = (last.Start, end);
            }
            return;
        }

        // General sorted insert/merge.
        int insertAt = 0;
        while (insertAt < n && _spans[insertAt].End + MergeGap < start)
        {
            insertAt++;
        }

        int mergedStart = start;
        int mergedEnd = end;
        int mergeEndIdx = insertAt;
        while (mergeEndIdx < n && _spans[mergeEndIdx].Start <= mergedEnd + MergeGap)
        {
            if (_spans[mergeEndIdx].Start < mergedStart) mergedStart = _spans[mergeEndIdx].Start;
            if (_spans[mergeEndIdx].End > mergedEnd) mergedEnd = _spans[mergeEndIdx].End;
            mergeEndIdx++;
        }

        if (mergeEndIdx == insertAt)
        {
            _spans.Insert(insertAt, (mergedStart, mergedEnd));
            if (_spans.Count > MaxSpans)
            {
                CoalesceClosestPair();
            }
        }
        else
        {
            _spans[insertAt] = (mergedStart, mergedEnd);
            int removeCount = mergeEndIdx - insertAt - 1;
            if (removeCount > 0)
            {
                _spans.RemoveRange(insertAt + 1, removeCount);
            }
        }
    }

    private void CoalesceClosestPair()
    {
        while (_spans.Count > MaxSpans)
        {
            int bestIdx = 0;
            int bestGap = int.MaxValue;
            for (int i = 0; i < _spans.Count - 1; i++)
            {
                int gap = _spans[i + 1].Start - _spans[i].End;
                if (gap < bestGap)
                {
                    bestGap = gap;
                    bestIdx = i;
                }
            }
            _spans[bestIdx] = (_spans[bestIdx].Start, _spans[bestIdx + 1].End);
            _spans.RemoveAt(bestIdx + 1);
        }
    }
}

internal sealed class MetalTextureArray : ITextureArray, IArrayRangeWriter<ITexture>, IArrayRangeWriter<ISampler>, ITboArraySubscriber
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
    private readonly DirtySpanTracker _dirtyTexSpans = new();
    private readonly DirtySpanTracker _dirtySampSpans = new();
    private bool _disposed;
    private long _checkedSamplerEpoch = -1;
    private long _mutationVersion = 1;
    private int _maxPopulatedEnd;
    private readonly List<int> _dirtyTboSlots = new();
    private readonly HashSet<int> _dirtyTboSlotSet = new();
    private int _subscribedTboCount;

    public bool IsBuffer => _isBuffer;
    public int Length => _size;
    public long MutationVersion => Volatile.Read(ref _mutationVersion);
    public bool NeedsFlush =>
        Volatile.Read(ref _dirtyFlag) != 0 ||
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

            bool anyChanged = false;
            int runStart = -1;
            for (int i = 0; i < count; i++)
            {
                int slot = index + i;
                MetalSampler prev = _samplers[slot];
                MetalSampler s = elements[i] as MetalSampler;
                ulong newHandle = s?.NativeHandle ?? 0ul;
                bool changed = !ReferenceEquals(prev, s) || newHandle != _samplerHandles[slot];
                _samplers[slot] = s;
                _samplerHandles[slot] = newHandle;
                if (s != null && slot + 1 > _maxPopulatedEnd)
                {
                    _maxPopulatedEnd = slot + 1;
                }
                if (changed)
                {
                    anyChanged = true;
                    if (runStart < 0) runStart = slot;
                }
                else if (runStart >= 0)
                {
                    _dirtySampSpans.Add(runStart, slot);
                    runStart = -1;
                }
            }
            if (runStart >= 0)
            {
                _dirtySampSpans.Add(runStart, index + count);
            }

            if (anyChanged)
            {
                _dirty = true;
                Volatile.Write(ref _dirtyFlag, 1);
                Interlocked.Increment(ref _mutationVersion);
                MetalResourceEpoch.BumpResourceArrayMutation();
            }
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

            bool anyChanged = false;
            int runStart = -1;
            for (int i = 0; i < count; i++)
            {
                int slot = index + i;
                ITexture prevTex = _textures[slot];
                ITexture tex = elements[i];
                bool refChanged = !ReferenceEquals(prevTex, tex);
                if (refChanged)
                {
                    if (prevTex is MetalTextureBuffer oldMtb)
                    {
                        oldMtb.RemoveSubscriber(this, slot);
                        _subscribedTboCount = Math.Max(0, _subscribedTboCount - 1);
                    }
                    if (tex is MetalTextureBuffer newMtb)
                    {
                        newMtb.AddSubscriber(this, slot);
                        _subscribedTboCount++;
                    }
                }
                ulong newHandle = GetTextureNativeHandle(tex);
                bool changed = refChanged || newHandle != _textureHandles[slot];
                _textures[slot] = tex;
                _textureHandles[slot] = newHandle;
                if (tex != null)
                {
                    if (refChanged && tex is MetalTexture mt) mt.AsyncState.MarkInBindlessArray();
                    if (slot + 1 > _maxPopulatedEnd)
                    {
                        _maxPopulatedEnd = slot + 1;
                    }
                }
                if (changed)
                {
                    anyChanged = true;
                    if (runStart < 0) runStart = slot;
                }
                else if (runStart >= 0)
                {
                    _dirtyTexSpans.Add(runStart, slot);
                    runStart = -1;
                }
            }
            if (runStart >= 0)
            {
                _dirtyTexSpans.Add(runStart, index + count);
            }

            if (anyChanged)
            {
                _dirty = true;
                Volatile.Write(ref _dirtyFlag, 1);
                Interlocked.Increment(ref _mutationVersion);
                MetalResourceEpoch.BumpResourceArrayMutation();
            }
        }
    }

    public void NotifyTboSlotDirty(int slot, MetalTextureBuffer sender)
    {
        if (_disposed || (uint)slot >= (uint)_size) return;
        lock (_sync)
        {
            if (_disposed || !ReferenceEquals(_textures[slot], sender)) return;
            if (_dirtyTboSlotSet.Add(slot))
            {
                _dirtyTboSlots.Add(slot);
            }
            Volatile.Write(ref _dirtyFlag, 1);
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

            long curSampEpoch = MetalResourceEpoch.SamplerEpoch;
            bool checkSamp = !_isBuffer && _samplers != null && curSampEpoch != _checkedSamplerEpoch;
            if (_dirtyTboSlots.Count > 0)
            {
                for (int k = 0; k < _dirtyTboSlots.Count; k++)
                {
                    int slot = _dirtyTboSlots[k];
                    if (_dirty && _dirtyTexSpans.Contains(slot))
                    {
                        continue;
                    }
                    ITexture tex = _textures[slot];
                    ulong cur = GetTextureNativeHandle(tex);
                    if (cur != _textureHandles[slot])
                    {
                        _textureHandles[slot] = cur;
                        ulong one = cur;
                        MetalRhiNative.ResourceArraySetTextures(_device, _nativeHandle, (uint)slot, 1u, &one);
                    }
                    if (cur == 0ul && tex is MetalTextureBuffer deadMtb && deadMtb.IsReleased)
                    {
                        deadMtb.RemoveSubscriber(this, slot);
                        _textures[slot] = null;
                        _subscribedTboCount = Math.Max(0, _subscribedTboCount - 1);
                    }
                }
                _dirtyTboSlots.Clear();
                _dirtyTboSlotSet.Clear();
            }

            if (checkSamp)
            {
                bool staleDetected = false;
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
                        _dirtySampSpans.Add(i, i + 1);
                        _dirty = true;
                        staleDetected = true;
                    }
                }
                Volatile.Write(ref _checkedSamplerEpoch, curSampEpoch);
                if (staleDetected)
                {
                    Interlocked.Increment(ref _mutationVersion);
                    MetalResourceEpoch.BumpResourceArrayMutation();
                }
            }

            if (_dirty)
            {
                if (_dirtyTexSpans.HasSpans)
                {
                    Span<ulong> page = stackalloc ulong[MaxPageEntries];
                    for (int s = 0; s < _dirtyTexSpans.Count; s++)
                    {
                        (int start, int end) = _dirtyTexSpans[s];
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
                    }
                    _dirtyTexSpans.Clear();
                }

                if (!_isBuffer && _dirtySampSpans.HasSpans)
                {
                    Span<ulong> page = stackalloc ulong[MaxPageEntries];
                    for (int s = 0; s < _dirtySampSpans.Count; s++)
                    {
                        (int start, int end) = _dirtySampSpans[s];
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
                    }
                    _dirtySampSpans.Clear();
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
            if (_subscribedTboCount > 0 && _textures != null)
            {
                int scanLimit = Math.Min(_size, _maxPopulatedEnd);
                for (int i = 0; i < scanLimit; i++)
                {
                    if (_textures[i] is MetalTextureBuffer mtb)
                    {
                        mtb.RemoveSubscriber(this, i);
                    }
                }
                _subscribedTboCount = 0;
            }
            _dirtyTboSlots.Clear();
            _dirtyTboSlotSet.Clear();
            _dirtyTexSpans.Clear();
            _dirtySampSpans.Clear();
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

internal sealed class MetalImageArray : IImageArray, IArrayRangeWriter<ITexture>, ITboArraySubscriber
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
    private readonly DirtySpanTracker _dirtySpans = new();
    private bool _disposed;
    private long _mutationVersion = 1;
    private int _maxPopulatedEnd;
    private readonly List<int> _dirtyTboSlots = new();
    private readonly HashSet<int> _dirtyTboSlotSet = new();
    private int _subscribedTboCount;

    public bool IsBuffer => _isBuffer;
    public int Length => _size;
    public long MutationVersion => Volatile.Read(ref _mutationVersion);
    public bool NeedsFlush => Volatile.Read(ref _dirtyFlag) != 0;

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

            bool anyChanged = false;
            int runStart = -1;
            for (int i = 0; i < count; i++)
            {
                int slot = index + i;
                ITexture prevTex = _images[slot];
                ITexture tex = elements[i];
                bool refChanged = !ReferenceEquals(prevTex, tex);
                if (refChanged)
                {
                    if (prevTex is MetalTextureBuffer oldMtb)
                    {
                        oldMtb.RemoveSubscriber(this, slot);
                        _subscribedTboCount = Math.Max(0, _subscribedTboCount - 1);
                    }
                    if (tex is MetalTextureBuffer newMtb)
                    {
                        newMtb.AddSubscriber(this, slot);
                        _subscribedTboCount++;
                    }
                }
                ulong newHandle = GetImageNativeHandle(tex);
                bool changed = refChanged || newHandle != _imageHandles[slot];
                _images[slot] = tex;
                _imageHandles[slot] = newHandle;
                if (tex != null)
                {
                    if (refChanged && tex is MetalTexture mt) mt.AsyncState.MarkInBindlessArray();
                    if (slot + 1 > _maxPopulatedEnd)
                    {
                        _maxPopulatedEnd = slot + 1;
                    }
                }
                if (changed)
                {
                    anyChanged = true;
                    if (runStart < 0) runStart = slot;
                }
                else if (runStart >= 0)
                {
                    _dirtySpans.Add(runStart, slot);
                    runStart = -1;
                }
            }
            if (runStart >= 0)
            {
                _dirtySpans.Add(runStart, index + count);
            }

            if (anyChanged)
            {
                _dirty = true;
                Volatile.Write(ref _dirtyFlag, 1);
                Interlocked.Increment(ref _mutationVersion);
                MetalResourceEpoch.BumpResourceArrayMutation();
            }
        }
    }

    public void NotifyTboSlotDirty(int slot, MetalTextureBuffer sender)
    {
        if (_disposed || (uint)slot >= (uint)_size) return;
        lock (_sync)
        {
            if (_disposed || !ReferenceEquals(_images[slot], sender)) return;
            if (_dirtyTboSlotSet.Add(slot))
            {
                _dirtyTboSlots.Add(slot);
            }
            Volatile.Write(ref _dirtyFlag, 1);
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

            if (_dirtyTboSlots.Count > 0)
            {
                for (int k = 0; k < _dirtyTboSlots.Count; k++)
                {
                    int slot = _dirtyTboSlots[k];
                    if (_dirty && _dirtySpans.Contains(slot))
                    {
                        continue;
                    }
                    ITexture tex = _images[slot];
                    ulong cur = GetImageNativeHandle(tex);
                    if (cur != _imageHandles[slot])
                    {
                        _imageHandles[slot] = cur;
                        ulong one = cur;
                        MetalRhiNative.ResourceArraySetTextures(_device, _nativeHandle, (uint)slot, 1u, &one);
                    }
                    if (cur == 0ul && tex is MetalTextureBuffer deadMtb && deadMtb.IsReleased)
                    {
                        deadMtb.RemoveSubscriber(this, slot);
                        _images[slot] = null;
                        _subscribedTboCount = Math.Max(0, _subscribedTboCount - 1);
                    }
                }
                _dirtyTboSlots.Clear();
                _dirtyTboSlotSet.Clear();
            }

            if (_dirty && _dirtySpans.HasSpans)
            {
                Span<ulong> page = stackalloc ulong[MaxPageEntries];
                for (int s = 0; s < _dirtySpans.Count; s++)
                {
                    (int start, int end) = _dirtySpans[s];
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
                }

                _dirtySpans.Clear();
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
            if (_subscribedTboCount > 0 && _images != null)
            {
                int scanLimit = Math.Min(_size, _maxPopulatedEnd);
                for (int i = 0; i < scanLimit; i++)
                {
                    if (_images[i] is MetalTextureBuffer mtb)
                    {
                        mtb.RemoveSubscriber(this, i);
                    }
                }
                _subscribedTboCount = 0;
            }
            _dirtyTboSlots.Clear();
            _dirtyTboSlotSet.Clear();
            _dirtySpans.Clear();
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
