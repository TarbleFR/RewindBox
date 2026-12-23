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
    internal bool IsHostReserved => _hostReserved;

    internal MetalCounterEvent(
        MetalCounterPool pool,
        ulong device,
        CounterType type,
        EventHandler<ulong> resultHandler,
        double divisor,
        bool hostReserved,
        ulong queryHandle,
        bool alreadyEnded = false)
    {
        _pool = pool;
        _device = device;
        _type = type;
        _resultHandler = resultHandler;
        _divisor = divisor <= 0.0 ? 1.0 : divisor;
        _hostReserved = hostReserved;
        _queryHandle = queryHandle;
        _ended = alreadyEnded;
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

    internal bool TryConsumeNoCallback(ref ulong accumulator, bool waitReady, out ulong resultValue, out bool shouldInvoke)
    {
        resultValue = 0;
        shouldInvoke = false;
        if (_consumed || Volatile.Read(ref _disposed) != 0)
        {
            return true;
        }

        if (ClearRequested)
        {
            accumulator = 0;
        }

        ulong delta = 0;
        ulong qh = Volatile.Read(ref _queryHandle);
        if (qh != 0 && _type == CounterType.SamplesPassed)
        {
            int status = MetalRhiNative.QueryRead(_device, qh, waitReady ? (byte)1 : (byte)0, out ulong rawValue, out byte ready);
            if (status != (int)RbxMetalStatus.Ok)
            {
                if (!waitReady)
                {
                    return false;
                }
            }
            else if (ready == 0)
            {
                if (!waitReady)
                {
                    return false;
                }
            }
            else
            {
                delta = rawValue;
            }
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
        resultValue = Invalid ? 0ul : accumulator;
        shouldInvoke = true;

        if (!_hostReserved)
        {
            ReleaseQueryHandle();
        }
        return true;
    }

    internal void InvokeResult(ulong value)
    {
        if (Volatile.Read(ref _disposed) == 0)
        {
            _resultHandler?.Invoke(this, value);
        }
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
    private readonly MetalRenderer _renderer;
    private readonly ulong _device;
    private readonly object _sync = new();
    private readonly Dictionary<CounterType, ulong> _accumulators = new();
    private readonly List<MetalCounterEvent> _pending = new();
    private readonly HashSet<CounterType> _pendingResets = new();
    private List<(MetalCounterEvent Evt, ulong Value)> _readyCallbacks = new(8);
    private List<(MetalCounterEvent Evt, ulong Value)> _spareCallbacks = new(8);
    private ulong _openSamplesQuery;
    private long _openSamplesQueryDrawSeq;
    private bool _disposed;

    public MetalCounterPool(MetalRenderer renderer, ulong device)
    {
        _renderer = renderer;
        _device = device;
        _accumulators[CounterType.SamplesPassed] = 0;
        _accumulators[CounterType.PrimitivesGenerated] = 0;
        _accumulators[CounterType.TransformFeedbackPrimitivesWritten] = 0;
    }

    private void EnsureOpenSamplesQueryLocked()
    {
        if (_disposed || _openSamplesQuery != 0) return;
        if (MetalRhiNative.QueryCreate(_device, out ulong created) == (int)RbxMetalStatus.Ok && created != 0)
        {
            _openSamplesQuery = created;
            MetalRhiNative.QueryBegin(_device, created);
            _openSamplesQueryDrawSeq = _renderer != null ? _renderer.PipelineImpl.DrawSubmitSequence : -1L;
        }
    }

    public bool HasActiveOcclusionQuery
    {
        get
        {
            lock (_sync)
            {
                return _openSamplesQuery != 0;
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

            ulong qh = 0;
            if (type == CounterType.SamplesPassed)
            {
                if (_openSamplesQuery != 0 &&
                    _renderer != null &&
                    _renderer.PipelineImpl.DrawSubmitSequence == _openSamplesQueryDrawSeq)
                {
                    var emptyEvt = new MetalCounterEvent(this, _device, type, resultHandler, divisor, hostReserved, 0, alreadyEnded: true);
                    if (_pendingResets.Remove(type))
                    {
                        emptyEvt.ClearRequested = true;
                    }
                    _pending.Add(emptyEvt);
                    return emptyEvt;
                }
                if (_openSamplesQuery != 0)
                {
                    MetalRhiNative.QueryEnd(_device, _openSamplesQuery);
                    qh = _openSamplesQuery;
                    _openSamplesQuery = 0;
                }
                // Re-open continuously so subsequent draws continue accumulating samples until Reset or another Report.
                EnsureOpenSamplesQueryLocked();
            }

            var evt = new MetalCounterEvent(this, _device, type, resultHandler, divisor, hostReserved, qh, alreadyEnded: qh != 0);
            if (_pendingResets.Remove(type))
            {
                evt.ClearRequested = true;
            }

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
            if (type == CounterType.SamplesPassed)
            {
                if (_openSamplesQuery != 0 &&
                    _renderer != null &&
                    _renderer.PipelineImpl.DrawSubmitSequence == _openSamplesQueryDrawSeq)
                {
                    return;
                }
                if (_openSamplesQuery != 0)
                {
                    MetalRhiNative.QueryEnd(_device, _openSamplesQuery);
                    MetalRhiNative.QueryDestroy(_device, _openSamplesQuery);
                    _openSamplesQuery = 0;
                }
                EnsureOpenSamplesQueryLocked();
            }
        }
    }

    public void FlushEvent(MetalCounterEvent target)
    {
        bool relax = _renderer != null && _renderer.RelaxQueryFlushing && target.Type != CounterType.SamplesPassed;
        if (!relax)
        {
            _renderer?.PipelineImpl.EndActiveRenderPass();
        }
        lock (_sync)
        {
            target.MarkEnded();
        }
        MetalRhiNative.CmdFlush(_device, waitCompleted: relax ? (byte)0 : (byte)1);
        _renderer?.PipelineImpl.NotifyCommandBufferCommitted();
        Update(waitAll: !relax);
    }

    public void OnEventDisposed(MetalCounterEvent evt)
    {
        if (evt == null) return;
        lock (_sync)
        {
            if (!_disposed)
            {
                _pending.Remove(evt);
            }
        }
    }

    public void Update(bool waitAll = false)
    {
        List<(MetalCounterEvent Evt, ulong Value)> readyCallbacks = null;
        lock (_sync)
        {
            if (_disposed || _pending.Count == 0) return;

            for (int i = 0; i < _pending.Count;)
            {
                MetalCounterEvent evt = _pending[i];
                ulong accum = _accumulators.GetValueOrDefault(evt.Type, 0ul);
                if (evt.TryConsumeNoCallback(ref accum, waitReady: waitAll, out ulong resultVal, out bool shouldInvoke))
                {
                    _accumulators[evt.Type] = accum;
                    _pending.RemoveAt(i);
                    if (shouldInvoke)
                    {
                        _readyCallbacks.Add((evt, resultVal));
                    }
                }
                else
                {
                    break;
                }
            }

            if (_readyCallbacks.Count > 0)
            {
                readyCallbacks = _readyCallbacks;
                _readyCallbacks = _spareCallbacks ?? new List<(MetalCounterEvent, ulong)>(8);
                _spareCallbacks = null;
                _readyCallbacks.Clear();
            }
        }

        if (readyCallbacks != null)
        {
            try
            {
                for (int i = 0; i < readyCallbacks.Count; i++)
                {
                    readyCallbacks[i].Evt.InvokeResult(readyCallbacks[i].Value);
                }
            }
            finally
            {
                readyCallbacks.Clear();
                lock (_sync)
                {
                    if (_spareCallbacks == null)
                    {
                        _spareCallbacks = readyCallbacks;
                    }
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
            if (_openSamplesQuery != 0)
            {
                MetalRhiNative.QueryEnd(_device, _openSamplesQuery);
                MetalRhiNative.QueryDestroy(_device, _openSamplesQuery);
                _openSamplesQuery = 0;
            }
            foreach (var evt in _pending)
            {
                evt.ReleaseQueryHandle();
            }
            _pending.Clear();
        }
    }
}
