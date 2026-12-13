// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Collections.Generic;
using System.Threading;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

internal sealed class MetalCounterEvent : ICounterEvent
{
    private readonly MetalCounterPool _pool;
    private readonly ulong _device;
    private readonly CounterType _type;
    private readonly EventHandler<ulong> _resultHandler;
    private readonly double _divisor;
    private ulong _queryHandle;
    private bool _hostReserved;
    private bool _ended;
    private bool _consumed;
    private int _disposed;

    public bool Invalid { get; set; }
    public CounterType Type => _type;
    public ulong NativeQueryHandle => Volatile.Read(ref _queryHandle);
    internal bool ClearRequested { get; set; }

    internal MetalCounterEvent(
        MetalCounterPool pool,
        ulong device,
        CounterType type,
        EventHandler<ulong> resultHandler,
        double divisor,
        bool hostReserved,
        ulong queryHandle)
    {
        _pool = pool;
        _device = device;
        _type = type;
        _resultHandler = resultHandler;
        _divisor = divisor <= 0.0 ? 1.0 : divisor;
        _hostReserved = hostReserved;
        _queryHandle = queryHandle;
    }

    public bool ReserveForHostAccess()
    {
        if (Volatile.Read(ref _disposed) != 0) return false;
        _hostReserved = true;
        return true;
    }

    public void Flush()
    {
        if (Volatile.Read(ref _disposed) != 0 || _consumed) return;
        _pool.FlushEvent(this);
    }

    internal void MarkEnded()
    {
        if (_ended) return;
        _ended = true;
        ulong qh = Volatile.Read(ref _queryHandle);
        if (qh != 0)
        {
            MetalRhiNative.QueryEnd(_device, qh);
        }
    }

    internal bool TryConsume(ref ulong accumulator, bool waitReady)
    {
        if (_consumed || Volatile.Read(ref _disposed) != 0) return true;

        if (ClearRequested)
        {
            accumulator = 0;
        }

        ulong delta = 0;
        ulong qh = Volatile.Read(ref _queryHandle);
        if (qh != 0 && _type == CounterType.SamplesPassed)
        {
            if (MetalRhiNative.QueryRead(_device, qh, waitReady ? (byte)1 : (byte)0, out ulong rawValue, out byte ready) != (int)RbxMetalStatus.Ok)
            {
                return false;
            }
            if (ready == 0)
            {
                return false;
            }
            delta = rawValue;
        }

        if (_divisor > 1.0 && delta != 0)
        {
            accumulator += (ulong)Math.Ceiling(delta / _divisor);
        }
        else
        {
            accumulator += delta;
        }

        _consumed = true;
        _resultHandler?.Invoke(this, Invalid ? 0ul : accumulator);

        if (!_hostReserved)
        {
            ReleaseQueryHandle();
        }
        return true;
    }

    internal void ReleaseQueryHandle()
    {
        ulong qh = Interlocked.Exchange(ref _queryHandle, 0);
        if (qh != 0)
        {
            MetalRhiNative.QueryDestroy(_device, qh);
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0) return;
        _pool.OnEventDisposed(this);
        ReleaseQueryHandle();
    }
}

internal sealed class MetalCounterPool : IDisposable
{
    private readonly ulong _device;
    private readonly object _sync = new();
    private readonly Dictionary<CounterType, ulong> _accumulators = new();
    private readonly List<MetalCounterEvent> _pending = new();
    private readonly HashSet<CounterType> _pendingResets = new();
    private readonly Dictionary<CounterType, MetalCounterEvent> _activeByType = new();
    private bool _disposed;

    public MetalCounterPool(ulong device)
    {
        _device = device;
        _accumulators[CounterType.SamplesPassed] = 0;
        _accumulators[CounterType.PrimitivesGenerated] = 0;
        _accumulators[CounterType.TransformFeedbackPrimitivesWritten] = 0;
    }

    public bool HasActiveOcclusionQuery
    {
        get
        {
            lock (_sync)
            {
                return _activeByType.TryGetValue(CounterType.SamplesPassed, out var evt) && evt.NativeQueryHandle != 0;
            }
        }
    }

    public ICounterEvent Report(CounterType type, EventHandler<ulong> resultHandler, float divisor, bool hostReserved)
    {
        lock (_sync)
        {
            if (_disposed)
            {
                return new MetalCounterEvent(this, _device, type, resultHandler, divisor, hostReserved, 0);
            }

            if (_activeByType.TryGetValue(type, out MetalCounterEvent previous))
            {
                previous.MarkEnded();
            }

            ulong qh = 0;
            if (type == CounterType.SamplesPassed &&
                MetalRhiNative.QueryCreate(_device, out ulong created) == (int)RbxMetalStatus.Ok)
            {
                qh = created;
                MetalRhiNative.QueryBegin(_device, qh);
            }

            var evt = new MetalCounterEvent(this, _device, type, resultHandler, divisor, hostReserved, qh);
            if (_pendingResets.Remove(type))
            {
                evt.ClearRequested = true;
            }

            _activeByType[type] = evt;
            _pending.Add(evt);
            return evt;
        }
    }

    public void Reset(CounterType type)
    {
        lock (_sync)
        {
            _accumulators[type] = 0;
            _pendingResets.Add(type);
            if (_activeByType.TryGetValue(type, out var evt))
            {
                evt.MarkEnded();
                _activeByType.Remove(type);
            }
        }
    }

    public void FlushEvent(MetalCounterEvent target)
    {
        lock (_sync)
        {
            target.MarkEnded();
        }
        MetalRhiNative.CmdFlush(_device, waitCompleted: 1);
        Update(waitAll: true);
    }

    public void OnEventDisposed(MetalCounterEvent evt)
    {
        lock (_sync)
        {
            if (_activeByType.TryGetValue(evt.Type, out var current) && ReferenceEquals(current, evt))
            {
                _activeByType.Remove(evt.Type);
            }
        }
    }

    public void Update(bool waitAll = false)
    {
        lock (_sync)
        {
            if (_disposed || _pending.Count == 0) return;

            for (int i = 0; i < _pending.Count;)
            {
                MetalCounterEvent evt = _pending[i];
                evt.MarkEnded();
                ulong accum = _accumulators.GetValueOrDefault(evt.Type, 0ul);
                if (evt.TryConsume(ref accum, waitReady: waitAll))
                {
                    _accumulators[evt.Type] = accum;
                    _pending.RemoveAt(i);
                    if (_activeByType.TryGetValue(evt.Type, out var cur) && ReferenceEquals(cur, evt))
                    {
                        _activeByType.Remove(evt.Type);
                    }
                }
                else
                {
                    i++;
                }
            }
        }
    }

    public void Dispose()
    {
        lock (_sync)
        {
            if (_disposed) return;
            _disposed = true;
            foreach (var evt in _pending)
            {
                evt.ReleaseQueryHandle();
            }
            _pending.Clear();
            _activeByType.Clear();
        }
    }
}
