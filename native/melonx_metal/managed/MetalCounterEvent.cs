// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Threading;
using Ryujinx.Graphics.GAL;

namespace Ryujinx.Library.Metal;

internal sealed class MetalCounterEvent : ICounterEvent
{
    private readonly MetalCounterPool _pool;
    private readonly ulong _device;
    private CounterType _type;
    private EventHandler<ulong> _resultHandler;
    private double _divisor;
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
    internal long EndedCmdEpoch { get; private set; } = -1L;
    internal bool IsConsumed => Volatile.Read(ref _consumed);
    internal int CallbackQueued;
    internal bool ReturnRequested;

    internal MetalCounterEvent(
        MetalCounterPool pool,
        ulong device,
        CounterType type,
        EventHandler<ulong> resultHandler,
        double divisor,
        bool hostReserved,
        ulong queryHandle,
        bool alreadyEnded = false,
        long endedCmdEpoch = -1L)
    {
        _pool = pool;
        _device = device;
        Reset(type, resultHandler, divisor, hostReserved, queryHandle, alreadyEnded, endedCmdEpoch);
    }

    internal void Reset(
        CounterType type,
        EventHandler<ulong> resultHandler,
        double divisor,
        bool hostReserved,
        ulong queryHandle,
        bool alreadyEnded,
        long endedCmdEpoch)
    {
        _type = type;
        _resultHandler = resultHandler;
        _divisor = divisor <= 0.0 ? 1.0 : divisor;
        _hostReserved = hostReserved;
        _queryHandle = queryHandle;
        _ended = alreadyEnded;
        _consumed = false;
        Invalid = false;
        ClearRequested = false;
        CallbackQueued = 0;
        ReturnRequested = false;
        EndedCmdEpoch = endedCmdEpoch;
        Volatile.Write(ref _disposed, 0);
    }

    internal void ClearForPool()
    {
        _resultHandler = null;
        _queryHandle = 0;
        Invalid = false;
        ClearRequested = false;
        CallbackQueued = 0;
        ReturnRequested = false;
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

    internal void MarkEnded(long cmdEpoch = -1L)
    {
        if (_ended) return;
        _ended = true;
        EndedCmdEpoch = cmdEpoch;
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
        EventHandler<ulong> handler = _resultHandler;
        if (Volatile.Read(ref _disposed) == 0)
        {
            handler?.Invoke(this, value);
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
        ReleaseQueryHandle();
        _pool.OnEventDisposedAndMaybeReturn(this);
    }
}

internal sealed class MetalCounterPool : IDisposable
{
    private const int MaxPooledEvents = 512;
    private readonly MetalRenderer _renderer;
    private readonly ulong _device;
    private readonly object _sync = new();
    private readonly Dictionary<CounterType, ulong> _accumulators = new();
    private readonly List<MetalCounterEvent> _pending = new();
    private readonly Stack<MetalCounterEvent> _eventPool = new(64);
    private readonly HashSet<CounterType> _pendingResets = new();
    private List<(MetalCounterEvent Evt, ulong Value)> _readyCallbacks = new(8);
    private List<(MetalCounterEvent Evt, ulong Value)> _spareCallbacks = new(8);
    private ulong _openSamplesQuery;
    private long _openSamplesQueryDrawSeq;
    private int _pendingCount;
    private int _unflushedQueryCount;
    private long _oldestUnflushedQueryTicks;
    private bool _disposed;

    internal bool HasPending => Volatile.Read(ref _pendingCount) > 0;
    internal bool HasUnflushedQueries => Volatile.Read(ref _unflushedQueryCount) > 0;

    internal bool HasAgedUnflushedQueries(long minAgeTicks)
    {
        if (Volatile.Read(ref _unflushedQueryCount) <= 0) return false;
        long oldest = Volatile.Read(ref _oldestUnflushedQueryTicks);
        return oldest != 0L && (Stopwatch.GetTimestamp() - oldest) >= minAgeTicks;
    }

    internal void NoteCommandBufferCommitted()
    {
        Interlocked.Exchange(ref _unflushedQueryCount, 0);
        Volatile.Write(ref _oldestUnflushedQueryTicks, 0L);
    }

    private MetalCounterEvent RentEventLocked(
        CounterType type,
        EventHandler<ulong> resultHandler,
        double divisor,
        bool hostReserved,
        ulong queryHandle,
        bool alreadyEnded,
        long endedCmdEpoch)
    {
        if (_eventPool.Count > 0)
        {
            MetalCounterEvent reused = _eventPool.Pop();
            reused.Reset(type, resultHandler, divisor, hostReserved, queryHandle, alreadyEnded, endedCmdEpoch);
            return reused;
        }
        return new MetalCounterEvent(this, _device, type, resultHandler, divisor, hostReserved, queryHandle, alreadyEnded, endedCmdEpoch);
    }

    internal void OnEventDisposedAndMaybeReturn(MetalCounterEvent evt)
    {
        if (evt == null) return;
        lock (_sync)
        {
            if (!_disposed)
            {
                _pending.Remove(evt);
                Volatile.Write(ref _pendingCount, _pending.Count);
                if (evt.CallbackQueued > 0)
                {
                    evt.ReturnRequested = true;
                }
                else
                {
                    evt.ClearForPool();
                    if (_eventPool.Count < MaxPooledEvents)
                    {
                        _eventPool.Push(evt);
                    }
                }
            }
        }
    }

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
                    var emptyEvt = RentEventLocked(type, resultHandler, divisor, hostReserved, 0, alreadyEnded: true, endedCmdEpoch: -1L);
                    if (_pendingResets.Remove(type))
                    {
                        emptyEvt.ClearRequested = true;
                    }
                    _pending.Add(emptyEvt);
                    Volatile.Write(ref _pendingCount, _pending.Count);
                    return emptyEvt;
                }
                if (_openSamplesQuery != 0)
                {
                    MetalRhiNative.QueryEnd(_device, _openSamplesQuery);
                    qh = _openSamplesQuery;
                    _openSamplesQuery = 0;
                    Interlocked.Increment(ref _unflushedQueryCount);
                    if (Volatile.Read(ref _oldestUnflushedQueryTicks) == 0L)
                    {
                        Interlocked.CompareExchange(ref _oldestUnflushedQueryTicks, Stopwatch.GetTimestamp(), 0L);
                    }
                }
                // Re-open continuously so subsequent draws continue accumulating samples until Reset or another Report.
                EnsureOpenSamplesQueryLocked();
            }

            var evt = RentEventLocked(
                type,
                resultHandler,
                divisor,
                hostReserved,
                qh,
                alreadyEnded: qh != 0,
                endedCmdEpoch: (qh != 0 && _renderer != null) ? _renderer.PipelineImpl.CmdEpoch : -1L);
            if (_pendingResets.Remove(type))
            {
                evt.ClearRequested = true;
            }

            _pending.Add(evt);
            Volatile.Write(ref _pendingCount, _pending.Count);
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
        if (target == null) return;
        // Fast-path: drain any already-completed queries without touching encoders or GPU queues.
        Update(waitAll: false);

        List<ulong> liveHandles = null;
        bool needsUncommittedFlush = false;
        long currentCmdEpoch = _renderer != null ? _renderer.PipelineImpl.CmdEpoch : -1L;

        lock (_sync)
        {
            if (_disposed || target.IsConsumed) return;
            int targetIdx = _pending.IndexOf(target);
            if (targetIdx < 0) return;

            for (int i = 0; i <= targetIdx; i++)
            {
                MetalCounterEvent evt = _pending[i];
                evt.MarkEnded(currentCmdEpoch);
                ulong qh = evt.NativeQueryHandle;
                if (qh != 0 && evt.Type == CounterType.SamplesPassed)
                {
                    liveHandles ??= new List<ulong>(4);
                    liveHandles.Add(qh);
                    if (evt.EndedCmdEpoch >= 0 && evt.EndedCmdEpoch == currentCmdEpoch)
                    {
                        needsUncommittedFlush = true;
                    }
                }
            }
        }

        if (liveHandles == null || liveHandles.Count == 0)
        {
            // Zero-draw SamplesPassed or non-SamplesPassed counters need zero GPU flush or wait.
            ConsumeUpTo(target, waitReady: false);
            return;
        }

        if (needsUncommittedFlush)
        {
            // Submit non-blockingly only when a required query lives inside the uncommitted command buffer.
            _renderer?.PipelineImpl.EndActiveRenderPass();
            MetalRhiNative.CmdFlush(_device, waitCompleted: 0);
            _renderer?.PipelineImpl.NotifyCommandBufferCommitted();
        }

        // Wait strictly for each required query's own submitM4Tick/submitSeq outside _sync.
        for (int i = 0; i < liveHandles.Count; i++)
        {
            MetalRhiNative.QueryRead(_device, liveHandles[i], waitReady: 1, out _, out _);
        }

        ConsumeUpTo(target, waitReady: true);
    }

    private void ConsumeUpTo(MetalCounterEvent target, bool waitReady)
    {
        List<(MetalCounterEvent Evt, ulong Value)> readyCallbacks = null;
        lock (_sync)
        {
            if (_disposed || _pending.Count == 0) return;

            for (int i = 0; i < _pending.Count;)
            {
                MetalCounterEvent evt = _pending[i];
                bool isTarget = ReferenceEquals(evt, target);
                ulong accum = _accumulators.GetValueOrDefault(evt.Type, 0ul);
                if (evt.TryConsumeNoCallback(ref accum, waitReady: waitReady, out ulong resultVal, out bool shouldInvoke))
                {
                    _accumulators[evt.Type] = accum;
                    _pending.RemoveAt(i);
                    if (shouldInvoke)
                    {
                        evt.CallbackQueued++;
                        _readyCallbacks.Add((evt, resultVal));
                    }
                    if (isTarget)
                    {
                        break;
                    }
                }
                else
                {
                    break;
                }
            }
            Volatile.Write(ref _pendingCount, _pending.Count);

            if (_readyCallbacks.Count > 0)
            {
                readyCallbacks = _readyCallbacks;
                _readyCallbacks = _spareCallbacks ?? new List<(MetalCounterEvent, ulong)>(8);
                _spareCallbacks = null;
                _readyCallbacks.Clear();
            }
        }

        InvokeReadyCallbacks(readyCallbacks);
    }

    private void InvokeReadyCallbacks(List<(MetalCounterEvent Evt, ulong Value)> readyCallbacks)
    {
        if (readyCallbacks == null) return;
        try
        {
            for (int i = 0; i < readyCallbacks.Count; i++)
            {
                readyCallbacks[i].Evt.InvokeResult(readyCallbacks[i].Value);
            }
        }
        finally
        {
            lock (_sync)
            {
                for (int i = 0; i < readyCallbacks.Count; i++)
                {
                    MetalCounterEvent evt = readyCallbacks[i].Evt;
                    if (evt.CallbackQueued > 0) evt.CallbackQueued--;
                    if (!_disposed && evt.CallbackQueued == 0 && evt.ReturnRequested)
                    {
                        evt.ClearForPool();
                        if (_eventPool.Count < MaxPooledEvents)
                        {
                            _eventPool.Push(evt);
                        }
                    }
                }
                readyCallbacks.Clear();
                if (_spareCallbacks == null)
                {
                    _spareCallbacks = readyCallbacks;
                }
            }
        }
    }

    public void Update(bool waitAll = false)
    {
        if (!waitAll && Volatile.Read(ref _pendingCount) == 0) return;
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
                        evt.CallbackQueued++;
                        _readyCallbacks.Add((evt, resultVal));
                    }
                }
                else
                {
                    break;
                }
            }
            Volatile.Write(ref _pendingCount, _pending.Count);

            if (_readyCallbacks.Count > 0)
            {
                readyCallbacks = _readyCallbacks;
                _readyCallbacks = _spareCallbacks ?? new List<(MetalCounterEvent, ulong)>(8);
                _spareCallbacks = null;
                _readyCallbacks.Clear();
            }
        }

        InvokeReadyCallbacks(readyCallbacks);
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
            Volatile.Write(ref _pendingCount, 0);
            Interlocked.Exchange(ref _unflushedQueryCount, 0);
            Volatile.Write(ref _oldestUnflushedQueryTicks, 0L);
            _eventPool.Clear();
        }
    }
}
