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
    private const int PageShift = 10;
    private const int PageSize = 1 << PageShift; // 1024 entries = 8 KiB/page (SOH, never LOH)
    private const int PageMask = PageSize - 1;

    private readonly ulong _device;
    private readonly int _size;
    private readonly int _pageCount;
    private readonly bool _isBuffer;
    private readonly ITexture[][] _texturePages;
    private readonly ulong[][] _textureHandlePages;
    private MetalSampler[][] _samplerPages;
    private ulong[][] _samplerHandlePages;
    private readonly bool _trackedLarge;
    private long _trackedBytes;
    private readonly object _sync = new();
    private ulong _nativeHandle;
    private bool _dirty;
    private int _dirtyFlag;
    private int _hasAnySampler;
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
        (!_isBuffer && Volatile.Read(ref _hasAnySampler) != 0 &&
         MetalResourceEpoch.SamplerEpoch != Volatile.Read(ref _checkedSamplerEpoch));

    public MetalTextureArray(ulong device, int size, bool isBuffer)
    {
        _device = device;
        _size = Math.Max(0, size);
        _pageCount = _size > 0 ? ((_size + PageSize - 1) >> PageShift) : 0;
        _isBuffer = isBuffer;
        _texturePages = _pageCount > 0 ? new ITexture[_pageCount][] : Array.Empty<ITexture[]>();
        _textureHandlePages = _pageCount > 0 ? new ulong[_pageCount][] : Array.Empty<ulong[]>();

        if (_size > TextureArrayInventory.LargeLength)
        {
            _trackedLarge = true;
            _trackedBytes = (long)_pageCount * nint.Size * 2;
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

    private int GetPageLength(int pageIndex) => Math.Min(PageSize, _size - (pageIndex << PageShift));

    private void AddTrackedBytesLocked(long delta)
    {
        if (_trackedLarge && delta != 0)
        {
            _trackedBytes += delta;
            Interlocked.Add(ref TextureArrayInventory.LargeBackendBytes, delta);
        }
    }

    private ITexture[] EnsureTexturePageLocked(int pageIndex)
    {
        ITexture[] page = _texturePages[pageIndex];
        if (page == null)
        {
            int len = GetPageLength(pageIndex);
            page = new ITexture[len];
            _texturePages[pageIndex] = page;
            _textureHandlePages[pageIndex] = new ulong[len];
            AddTrackedBytesLocked((long)len * (nint.Size + sizeof(ulong)));
        }
        return page;
    }

    private MetalSampler[] EnsureSamplerPageLocked(int pageIndex)
    {
        if (_samplerPages == null)
        {
            _samplerPages = new MetalSampler[_pageCount][];
            _samplerHandlePages = new ulong[_pageCount][];
            AddTrackedBytesLocked((long)_pageCount * nint.Size * 2);
        }
        MetalSampler[] page = _samplerPages[pageIndex];
        if (page == null)
        {
            int len = GetPageLength(pageIndex);
            page = new MetalSampler[len];
            _samplerPages[pageIndex] = page;
            _samplerHandlePages[pageIndex] = new ulong[len];
            AddTrackedBytesLocked((long)len * (nint.Size + sizeof(ulong)));
        }
        return page;
    }

    public void SetSamplers(int index, ISampler[] samplers)
    {
        if (samplers == null) return;
        SetRange(index, samplers.AsSpan());
    }

    public void SetRange(int index, ReadOnlySpan<ISampler> elements)
    {
        if (_isBuffer || elements.IsEmpty || _disposed) return;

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
                int p = slot >> PageShift;
                int o = slot & PageMask;
                MetalSampler s = elements[i] as MetalSampler;
                MetalSampler[] sp = _samplerPages != null ? _samplerPages[p] : null;
                if (s == null && sp == null)
                {
                    if (runStart >= 0)
                    {
                        _dirtySampSpans.Add(runStart, slot);
                        runStart = -1;
                    }
                    continue;
                }
                if (sp == null)
                {
                    sp = EnsureSamplerPageLocked(p);
                }
                ulong[] shp = _samplerHandlePages[p];
                MetalSampler prev = sp[o];
                ulong newHandle = s?.NativeHandle ?? 0ul;
                bool changed = !ReferenceEquals(prev, s) || newHandle != shp[o];
                sp[o] = s;
                shp[o] = newHandle;
                if (s != null)
                {
                    Volatile.Write(ref _hasAnySampler, 1);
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
                int p = slot >> PageShift;
                int o = slot & PageMask;
                ITexture tex = elements[i];
                ITexture[] tp = _texturePages[p];
                if (tex == null && tp == null)
                {
                    if (runStart >= 0)
                    {
                        _dirtyTexSpans.Add(runStart, slot);
                        runStart = -1;
                    }
                    continue;
                }
                if (tp == null)
                {
                    tp = EnsureTexturePageLocked(p);
                }
                ulong[] thp = _textureHandlePages[p];
                ITexture prevTex = tp[o];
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
                bool changed = refChanged || newHandle != thp[o];
                tp[o] = tex;
                thp[o] = newHandle;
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
            if (_disposed) return;
            ITexture[] tp = _texturePages[slot >> PageShift];
            if (tp == null || !ReferenceEquals(tp[slot & PageMask], sender)) return;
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
            int p = index >> PageShift;
            ITexture[] tp = _texturePages[p];
            if (tp == null) return 0ul;
            int o = index & PageMask;
            ITexture tex = tp[o];
            return tex != null ? GetTextureNativeHandle(tex) : _textureHandlePages[p][o];
        }
    }

    public ulong GetSamplerHandle(int index)
    {
        if (_isBuffer || (uint)index >= (uint)_size) return 0ul;
        lock (_sync)
        {
            if (_disposed || _samplerPages == null) return 0ul;
            int p = index >> PageShift;
            MetalSampler[] sp = _samplerPages[p];
            if (sp == null) return 0ul;
            int o = index & PageMask;
            return sp[o]?.NativeHandle ?? _samplerHandlePages[p][o];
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
            bool checkSamp = !_isBuffer && _samplerPages != null && curSampEpoch != _checkedSamplerEpoch;
            if (_dirtyTboSlots.Count > 0)
            {
                for (int k = 0; k < _dirtyTboSlots.Count; k++)
                {
                    int slot = _dirtyTboSlots[k];
                    if (_dirty && _dirtyTexSpans.Contains(slot))
                    {
                        continue;
                    }
                    int p = slot >> PageShift;
                    ITexture[] tp = _texturePages[p];
                    if (tp == null) continue;
                    int o = slot & PageMask;
                    ITexture tex = tp[o];
                    ulong cur = GetTextureNativeHandle(tex);
                    ulong[] thp = _textureHandlePages[p];
                    if (cur != thp[o])
                    {
                        thp[o] = cur;
                        ulong one = cur;
                        MetalRhiNative.ResourceArraySetTextures(_device, _nativeHandle, (uint)slot, 1u, &one);
                    }
                    if (cur == 0ul && tex is MetalTextureBuffer deadMtb && deadMtb.IsReleased)
                    {
                        deadMtb.RemoveSubscriber(this, slot);
                        tp[o] = null;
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
                int maxPage = (scanLimit + PageSize - 1) >> PageShift;
                for (int p = 0; p < maxPage; p++)
                {
                    MetalSampler[] sp = _samplerPages[p];
                    if (sp == null) continue;
                    ulong[] shp = _samplerHandlePages[p];
                    int baseIdx = p << PageShift;
                    int endO = Math.Min(sp.Length, scanLimit - baseIdx);
                    for (int o = 0; o < endO; o++)
                    {
                        MetalSampler samp = sp[o];
                        if (samp != null && samp.NativeHandle != shp[o])
                        {
                            if (samp.NativeHandle == 0ul)
                            {
                                sp[o] = null;
                            }
                            int slot = baseIdx + o;
                            _dirtySampSpans.Add(slot, slot + 1);
                            _dirty = true;
                            staleDetected = true;
                        }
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
                                int slot = offset + i;
                                int p = slot >> PageShift;
                                ITexture[] tp = _texturePages[p];
                                if (tp == null)
                                {
                                    page[i] = 0ul;
                                }
                                else
                                {
                                    int o = slot & PageMask;
                                    ulong h = GetTextureNativeHandle(tp[o]);
                                    _textureHandlePages[p][o] = h;
                                    page[i] = h;
                                }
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
                                int slot = offset + i;
                                int p = slot >> PageShift;
                                MetalSampler[] sp = _samplerPages != null ? _samplerPages[p] : null;
                                if (sp == null)
                                {
                                    page[i] = 0ul;
                                }
                                else
                                {
                                    int o = slot & PageMask;
                                    ulong sh = sp[o]?.NativeHandle ?? 0ul;
                                    _samplerHandlePages[p][o] = sh;
                                    page[i] = sh;
                                }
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
            Volatile.Write(ref _hasAnySampler, 0);
            if (_subscribedTboCount > 0)
            {
                int scanLimit = Math.Min(_size, _maxPopulatedEnd);
                int maxPage = (scanLimit + PageSize - 1) >> PageShift;
                for (int p = 0; p < maxPage; p++)
                {
                    ITexture[] tp = _texturePages[p];
                    if (tp == null) continue;
                    int baseIdx = p << PageShift;
                    int endO = Math.Min(tp.Length, scanLimit - baseIdx);
                    for (int o = 0; o < endO; o++)
                    {
                        if (tp[o] is MetalTextureBuffer mtb)
                        {
                            mtb.RemoveSubscriber(this, baseIdx + o);
                        }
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
                long prevTracked = _trackedBytes;
                _trackedBytes = 0;
                if (prevTracked != 0)
                {
                    Interlocked.Add(ref TextureArrayInventory.LargeBackendBytes, -prevTracked);
                }
            }
            ulong handle = Interlocked.Exchange(ref _nativeHandle, 0);
            if (handle != 0)
            {
                MetalRhiNative.ResourceArrayDestroy(_device, handle);
            }
            Array.Clear(_texturePages);
            Array.Clear(_textureHandlePages);
            _samplerPages = null;
            _samplerHandlePages = null;
        }
    }
}

internal sealed class MetalImageArray : IImageArray, IArrayRangeWriter<ITexture>, ITboArraySubscriber
{
    private const int MaxPageEntries = 1024;
    private const int PageShift = 10;
    private const int PageSize = 1 << PageShift; // 1024 entries = 8 KiB/page (SOH, never LOH)
    private const int PageMask = PageSize - 1;

    private readonly ulong _device;
    private readonly int _size;
    private readonly int _pageCount;
    private readonly bool _isBuffer;
    private readonly ITexture[][] _imagePages;
    private readonly ulong[][] _imageHandlePages;
    private readonly bool _trackedLarge;
    private long _trackedBytes;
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
        _pageCount = _size > 0 ? ((_size + PageSize - 1) >> PageShift) : 0;
        _isBuffer = isBuffer;
        _imagePages = _pageCount > 0 ? new ITexture[_pageCount][] : Array.Empty<ITexture[]>();
        _imageHandlePages = _pageCount > 0 ? new ulong[_pageCount][] : Array.Empty<ulong[]>();

        if (_size > TextureArrayInventory.LargeLength)
        {
            _trackedLarge = true;
            _trackedBytes = (long)_pageCount * nint.Size * 2;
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

    private int GetPageLength(int pageIndex) => Math.Min(PageSize, _size - (pageIndex << PageShift));

    private ITexture[] EnsureImagePageLocked(int pageIndex)
    {
        ITexture[] page = _imagePages[pageIndex];
        if (page == null)
        {
            int len = GetPageLength(pageIndex);
            page = new ITexture[len];
            _imagePages[pageIndex] = page;
            _imageHandlePages[pageIndex] = new ulong[len];
            if (_trackedLarge)
            {
                long delta = (long)len * (nint.Size + sizeof(ulong));
                _trackedBytes += delta;
                Interlocked.Add(ref TextureArrayInventory.LargeBackendBytes, delta);
            }
        }
        return page;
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
                int p = slot >> PageShift;
                int o = slot & PageMask;
                ITexture tex = elements[i];
                ITexture[] ip = _imagePages[p];
                if (tex == null && ip == null)
                {
                    if (runStart >= 0)
                    {
                        _dirtySpans.Add(runStart, slot);
                        runStart = -1;
                    }
                    continue;
                }
                if (ip == null)
                {
                    ip = EnsureImagePageLocked(p);
                }
                ulong[] ihp = _imageHandlePages[p];
                ITexture prevTex = ip[o];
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
                bool changed = refChanged || newHandle != ihp[o];
                ip[o] = tex;
                ihp[o] = newHandle;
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
            if (_disposed) return;
            ITexture[] ip = _imagePages[slot >> PageShift];
            if (ip == null || !ReferenceEquals(ip[slot & PageMask], sender)) return;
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
            int p = index >> PageShift;
            ITexture[] ip = _imagePages[p];
            if (ip == null) return 0ul;
            int o = index & PageMask;
            ITexture tex = ip[o];
            if (tex is MetalTexture mt) return mt.NativeHandle;
            if (tex is MetalTextureBuffer mtb)
            {
                mtb.EnsureNativeBufferViewSynced();
                return mtb.NativeHandle;
            }
            return _imageHandlePages[p][o];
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
                    int p = slot >> PageShift;
                    ITexture[] ip = _imagePages[p];
                    if (ip == null) continue;
                    int o = slot & PageMask;
                    ITexture tex = ip[o];
                    ulong cur = GetImageNativeHandle(tex);
                    ulong[] ihp = _imageHandlePages[p];
                    if (cur != ihp[o])
                    {
                        ihp[o] = cur;
                        ulong one = cur;
                        MetalRhiNative.ResourceArraySetTextures(_device, _nativeHandle, (uint)slot, 1u, &one);
                    }
                    if (cur == 0ul && tex is MetalTextureBuffer deadMtb && deadMtb.IsReleased)
                    {
                        deadMtb.RemoveSubscriber(this, slot);
                        ip[o] = null;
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
                            int slot = offset + i;
                            int p = slot >> PageShift;
                            ITexture[] ip = _imagePages[p];
                            if (ip == null)
                            {
                                page[i] = 0ul;
                            }
                            else
                            {
                                int o = slot & PageMask;
                                ulong h = GetImageNativeHandle(ip[o]);
                                _imageHandlePages[p][o] = h;
                                page[i] = h;
                            }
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
            if (_subscribedTboCount > 0)
            {
                int scanLimit = Math.Min(_size, _maxPopulatedEnd);
                int maxPage = (scanLimit + PageSize - 1) >> PageShift;
                for (int p = 0; p < maxPage; p++)
                {
                    ITexture[] ip = _imagePages[p];
                    if (ip == null) continue;
                    int baseIdx = p << PageShift;
                    int endO = Math.Min(ip.Length, scanLimit - baseIdx);
                    for (int o = 0; o < endO; o++)
                    {
                        if (ip[o] is MetalTextureBuffer mtb)
                        {
                            mtb.RemoveSubscriber(this, baseIdx + o);
                        }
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
                long prevTracked = _trackedBytes;
                _trackedBytes = 0;
                if (prevTracked != 0)
                {
                    Interlocked.Add(ref TextureArrayInventory.LargeBackendBytes, -prevTracked);
                }
            }
            ulong handle = Interlocked.Exchange(ref _nativeHandle, 0);
            if (handle != 0)
            {
                MetalRhiNative.ResourceArrayDestroy(_device, handle);
            }
            Array.Clear(_imagePages);
            Array.Clear(_imageHandlePages);
        }
    }
}
