"""GPU counter reports, the cached shader code check and syncpoint increments without per-call allocations (every title).

Measured (IPA 895 capture 8df1c7cb, Hogwarts Legacy, core 866451b57; the engine's performance lines already received,
no new counter): from the eleventh window on the process allocates 11.76 MiB/s of managed memory, 3.74 MiB/s of it on
the GPU thread, and background gen2 collections follow every 10 to 20 s; the GPU thread makes about 3,160 counter
reports a second, and 5 to 7 % of compute dispatches copy a fragmented range (readCopies).

What the code shows:
- SemaphoreUpdater.ReportCounter: the result handler is a local function capturing the address, the timestamp, the
  counter and the updater, so every report allocates a closure on entry (Payload and the types it ignores included) and
  a delegate for the three counter types. Hogwarts synchronises its occlusion reports (occlusionQuerySync, default on
  for the title): each SamplesPassed report also allocates a second closure, the publication lambda, a delegate for
  PhysicalMemory.DecrementReferenceCount and one for DeferredCounterReport.Complete (two closures, three delegates,
  about 280 bytes on a 64-bit runtime, estimated from the object layouts).
- Vulkan CounterQueueEvent: every report's event allocates a Lock object that only TryConsume takes, whose sole caller
  is the queue's consumer thread.
- ShaderCache.IsShaderEqual runs for every cached program lookup (each dispatch, each graphics program change) and
  reads the code with GetSpanMapped: a range that is not contiguous on the GPU, or not on the host (16 KiB host pages,
  MemoryManagerHostTracked), is copied into a new array, then compared.
- MemoryManager.Read<T> copies a fragmented value through a new array.
- Syncpoint.Increment removes its expired waiters with RemoveAll and a lambda capturing three locals: a closure and a
  delegate per increment.

Change:
- SemaphoreUpdater.cs: a pooled relay (256 kept at most) carries the backend result to the same write the closure made
  (CounterData at the same address, skipped when the returned counter is invalid, the channel's memory manager read at
  that time) or to the deferred report's Complete. A relay goes back to the pool once both the GPU thread (after the
  renderer returned the counter) and its handler are done with it; a relay whose result never comes is left to the
  collector. A Payload report is written at once, as the handler did with no counter. No closure remains.
- DeferredCounterReport.cs and MemoryManager.cs: the report keeps the memory manager that began it, its physical memory,
  the address and the timestamp, publishes the same CounterData through WriteCounterReport and drops the physical
  memory reference itself, exactly once; _memory has _publish's role (null once published or cancelled).
- CounterQueueEvent.cs: TryConsume locks the event itself; nothing else locks it.
- MemoryManager.MappedSequenceEqual (ShaderCache.cs uses it): GetSpanMapped's walk (an unmapped page shortens the span,
  so the result is false), then the same bytes compared in place: borrowed, or read into a pooled snapshot, for a range
  contiguous on the GPU; page by page, as ReadImpl reads them, otherwise. Untracked, like GetSpanMapped's default.
- MemoryManager.Read<T>: the value itself receives the bytes ReadImpl reads.
- Syncpoint.cs: RemoveAll's single ordered pass, written as a loop (same order of expired waiters, the others kept in
  order).

Not measured: no iPhone has run this code; the share of each report type and of fragmented code checks is not in the
capture, so the bytes saved are an estimate (at most about 0.9 MiB/s if every report is a synchronised occlusion
report). Fidelity: the same values are written at the same addresses, the same shader code comparison decides; graphical
fidelity is not validated on device.

Fail closed: the files must be the ones the previous preparation leaves (Syncpoint.cs as upstream ships it). Rollback:
drop this adapter from prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

UPDATER = 'src/Ryujinx.Graphics.Gpu/Engine/Threed/SemaphoreUpdater.cs'
REPORT = 'src/Ryujinx.Graphics.Gpu/Memory/DeferredCounterReport.cs'
MEMORY = 'src/Ryujinx.Graphics.Gpu/Memory/MemoryManager.cs'
SHADERS = 'src/Ryujinx.Graphics.Gpu/Shader/ShaderCache.cs'
SYNCPOINT = 'src/Ryujinx.Graphics.Gpu/Synchronization/Syncpoint.cs'
EVENT = 'src/Ryujinx.Graphics.Vulkan/Queries/CounterQueueEvent.cs'
# The preparation of Core 270f26abf: the files as the previous adapters leave them (Syncpoint.cs unchanged upstream).
BASELINE = {
    UPDATER: '008d508cee294b027c37a59973b6ea5fd44724ddcb83763ba16d6876d73f5446',
    REPORT: '9ce3fbad3e5d7724ccddd6361f697b75ac1174436ec0906f8e609aaac4507c97',
    MEMORY: 'a0ecc351ef8ba2822376128bd73151eeb63678de4f840b6c16d4e415a9eeefb0',
    SHADERS: '472c8bff47be41e236e2b05dde07d83222c5b45cbab61f53dbeac443aebf1e21',
    SYNCPOINT: 'e1317b9563024fc8744ca3b71f5c8bfa48ae8cef41806c3b143df3ce106961e6',
    EVENT: 'ac92c02419acbeaa497fcba89d9e1a8b3a0195af12fd4a55a1f4512560863ef8',
}

UPDATER_USING_OLD = '''using Ryujinx.Graphics.GAL;

namespace Ryujinx.Graphics.Gpu.Engine.Threed
'''
UPDATER_USING_NEW = '''using Ryujinx.Graphics.GAL;
using System;
using System.Threading;

namespace Ryujinx.Graphics.Gpu.Engine.Threed
'''

UPDATER_REPORT_OLD = '''            if (_context.SynchronizeOcclusionReports && type == ReportCounterType.SamplesPassed)
            {
                var memory = _channel.MemoryManager;
                var cache = memory.CounterCache;
                if (cache.PendingReportCount >= 1024) _context.FlushCounterReports();
                Ryujinx.Graphics.Gpu.Memory.DeferredCounterReport report = null;
                report = memory.BeginCounterReport(gpuVa, result => memory.WriteCounterReport(report, gpuVa,
                    new CounterData { Counter = result, Timestamp = ticks }));
                _context.TrackCounterReports(cache);
                float scale = _channel.TextureManager.RenderTargetScale;
                try { report.Attach(_context.Renderer.ReportCounter(CounterType.SamplesPassed, report.Complete, scale * scale, false)); }
                catch { report.Invalid = true; throw; }
                return;
            }

            ICounterEvent counter = null;

            void resultHandler(object evt, ulong result)
            {
                CounterData counterData = new()
                {
                    Counter = result,
                    Timestamp = ticks,
                };

                if (counter?.Invalid != true)
                {
                    _channel.MemoryManager.Write(gpuVa, counterData);
                }
            }

            switch (type)
            {
                case ReportCounterType.Payload:
                    resultHandler(null, (ulong)_state.State.SemaphorePayload);
                    break;
                case ReportCounterType.SamplesPassed:
                    float scale = _channel.TextureManager.RenderTargetScale;
                    float divisor = scale * scale;
                    counter = _context.Renderer.ReportCounter(CounterType.SamplesPassed, resultHandler, divisor, false);
                    break;
                case ReportCounterType.PrimitivesGenerated:
                    counter = _context.Renderer.ReportCounter(CounterType.PrimitivesGenerated, resultHandler, 1f, false);
                    break;
                case ReportCounterType.TransformFeedbackPrimitivesWritten:
                    counter = _context.Renderer.ReportCounter(CounterType.TransformFeedbackPrimitivesWritten, resultHandler, 1f, false);
                    break;
            }

            _channel.MemoryManager.CounterCache.AddOrUpdate(gpuVa, counter);
        }
    }
}
'''
UPDATER_REPORT_NEW = '''            if (_context.SynchronizeOcclusionReports && type == ReportCounterType.SamplesPassed)
            {
                var memory = _channel.MemoryManager;
                var cache = memory.CounterCache;
                if (cache.PendingReportCount >= 1024) _context.FlushCounterReports();
                // RewindBox (adapt_gpu_residual_allocations): the report keeps the address and the timestamp it publishes
                // and a pooled relay hands the backend's result to its Complete: no closure or delegate per report.
                Ryujinx.Graphics.Gpu.Memory.DeferredCounterReport report = memory.BeginCounterReport(gpuVa, ticks);
                _context.TrackCounterReports(cache);
                float scale = _channel.TextureManager.RenderTargetScale;
                ResultRelay completion = ResultRelay.Rent(null, report, 0, 0);
                try { report.Attach(_context.Renderer.ReportCounter(CounterType.SamplesPassed, completion.Handler, scale * scale, false)); }
                catch { report.Invalid = true; throw; }
                completion.Attach(null);
                return;
            }

            ICounterEvent counter = null;
            ResultRelay relay = null;

            switch (type)
            {
                case ReportCounterType.Payload:
                    // RewindBox (adapt_gpu_residual_allocations): written at once, as the handler did with no counter.
                    _channel.MemoryManager.Write(gpuVa, new CounterData
                    {
                        Counter = (ulong)_state.State.SemaphorePayload,
                        Timestamp = ticks,
                    });
                    break;
                case ReportCounterType.SamplesPassed:
                    float scale = _channel.TextureManager.RenderTargetScale;
                    float divisor = scale * scale;
                    relay = ResultRelay.Rent(_channel, null, gpuVa, ticks);
                    counter = _context.Renderer.ReportCounter(CounterType.SamplesPassed, relay.Handler, divisor, false);
                    break;
                case ReportCounterType.PrimitivesGenerated:
                    relay = ResultRelay.Rent(_channel, null, gpuVa, ticks);
                    counter = _context.Renderer.ReportCounter(CounterType.PrimitivesGenerated, relay.Handler, 1f, false);
                    break;
                case ReportCounterType.TransformFeedbackPrimitivesWritten:
                    relay = ResultRelay.Rent(_channel, null, gpuVa, ticks);
                    counter = _context.Renderer.ReportCounter(CounterType.TransformFeedbackPrimitivesWritten, relay.Handler, 1f, false);
                    break;
            }

            relay?.Attach(counter);

            _channel.MemoryManager.CounterCache.AddOrUpdate(gpuVa, counter);
        }

        /// <summary>
        /// RewindBox (adapt_gpu_residual_allocations): hands a backend counter result to the write the per-report closure
        /// made (the same CounterData at the same address, skipped when the counter the renderer returned is invalid) or to
        /// a deferred report's Complete. Relays are pooled: a counter report no longer allocates a closure and a delegate on
        /// the GPU thread. A relay goes back to the pool once both the GPU thread (after the renderer returned the counter)
        /// and its result handler are done with it; a relay whose result never comes is left to the collector.
        /// </summary>
        private sealed class ResultRelay
        {
            private const int PoolCapacity = 256;

            private static readonly Lock _poolLock = new();
            private static readonly ResultRelay[] _pool = new ResultRelay[PoolCapacity];
            private static int _pooled;

            public readonly EventHandler<ulong> Handler;

            private GpuChannel _channel;
            private Ryujinx.Graphics.Gpu.Memory.DeferredCounterReport _report;
            private ICounterEvent _counter;
            private ulong _gpuVa;
            private ulong _ticks;
            private int _holders;

            private ResultRelay()
            {
                Handler = OnResult;
            }

            public static ResultRelay Rent(GpuChannel channel, Ryujinx.Graphics.Gpu.Memory.DeferredCounterReport report, ulong gpuVa, ulong ticks)
            {
                ResultRelay relay = null;

                lock (_poolLock)
                {
                    if (_pooled != 0)
                    {
                        relay = _pool[--_pooled];
                        _pool[_pooled] = null;
                    }
                }

                relay ??= new ResultRelay();
                relay._channel = channel;
                relay._report = report;
                relay._counter = null;
                relay._gpuVa = gpuVa;
                relay._ticks = ticks;
                relay._holders = 2;

                return relay;
            }

            /// <summary>
            /// The GPU thread is done with the relay: the handler checks the counter the renderer returned, as the
            /// closure checked the variable it captured.
            /// </summary>
            public void Attach(ICounterEvent counter)
            {
                Volatile.Write(ref _counter, counter);
                Release();
            }

            private void OnResult(object sender, ulong result)
            {
                Ryujinx.Graphics.Gpu.Memory.DeferredCounterReport report = _report;

                if (report != null)
                {
                    report.Complete(sender, result);
                }
                else
                {
                    CounterData counterData = new()
                    {
                        Counter = result,
                        Timestamp = _ticks,
                    };

                    if (Volatile.Read(ref _counter)?.Invalid != true)
                    {
                        _channel.MemoryManager.Write(_gpuVa, counterData);
                    }
                }

                Release();
            }

            private void Release()
            {
                if (Interlocked.Decrement(ref _holders) != 0)
                {
                    return;
                }

                _channel = null;
                _report = null;
                _counter = null;

                lock (_poolLock)
                {
                    if (_pooled != PoolCapacity)
                    {
                        _pool[_pooled++] = this;
                    }
                }
            }
        }
    }
}
'''

REPORT_FIELDS_OLD = '''        private ICounterEvent _counter;
        private Action<ulong> _publish;
        private Action _release;
        private ulong _value;
'''
REPORT_FIELDS_NEW = '''        private ICounterEvent _counter;
        // RewindBox (adapt_gpu_residual_allocations): the report writes its own CounterData (address, timestamp) through
        // the memory manager that began it and drops the physical memory reference itself, exactly once, instead of a
        // publication closure and two delegates per occlusion report. _memory is null once published or cancelled, as
        // _publish was.
        private MemoryManager _memory;
        private PhysicalMemory _physical;
        private readonly ulong _va;
        private readonly ulong _ticks;
        private ulong _value;
'''
REPORT_INVALID_OLD = '''            set { if (value) { Volatile.Write(ref _invalid, 1); _publish = null; Release(); } }'''
REPORT_INVALID_NEW = '''            set { if (value) { Volatile.Write(ref _invalid, 1); _memory = null; Release(); } }'''
REPORT_CTOR_OLD = '''        public DeferredCounterReport(Action<ulong> publish, Action release) { _publish = publish; _release = release; }'''
REPORT_CTOR_NEW = '''        public DeferredCounterReport(MemoryManager memory, PhysicalMemory physical, ulong va, ulong ticks)
        {
            _memory = memory;
            _physical = physical;
            _va = va;
            _ticks = ticks;
        }'''
REPORT_READY_OLD = '''        internal bool IsReady => Invalid || _publish == null || Volatile.Read(ref _ready) != 0;'''
REPORT_READY_NEW = '''        internal bool IsReady => Invalid || _memory == null || Volatile.Read(ref _ready) != 0;'''
REPORT_AWAITS_OLD = '''        internal bool AwaitsPublication => !Invalid && _publish != null;'''
REPORT_AWAITS_NEW = '''        internal bool AwaitsPublication => !Invalid && _memory != null;'''
REPORT_RELEASE_OLD = '''        private void Release() => Interlocked.Exchange(ref _release, null)?.Invoke();'''
REPORT_RELEASE_NEW = '''        private void Release() => Interlocked.Exchange(ref _physical, null)?.DecrementReferenceCount();'''
REPORT_FLUSH_OLD = '''            if (Invalid || _publish == null) return;'''
REPORT_FLUSH_NEW = '''            if (Invalid || _memory == null) return;'''
REPORT_PUBLISH_OLD = '''            var publish = _publish;
            try { publish?.Invoke(_value); }
            finally { _publish = null; Release(); }
        }
    }
}
'''
REPORT_PUBLISH_NEW = '''            var memory = _memory;
            try { memory?.WriteCounterReport(this, _va, new CounterData { Counter = _value, Timestamp = _ticks }); }
            finally { _memory = null; Release(); }
        }

        // The layout SemaphoreUpdater writes: the counter, then the GPU timestamp.
        private struct CounterData
        {
            public ulong Counter;
            public ulong Timestamp;
        }
    }
}
'''

MEMORY_BEGIN_OLD = '''        internal DeferredCounterReport BeginCounterReport(ulong va, System.Action<ulong> publish)
        {
            lock (_pageTable)
            {
                Physical.IncrementReferenceCount();
                var report = new DeferredCounterReport(publish, Physical.DecrementReferenceCount);
'''
MEMORY_BEGIN_NEW = '''        internal DeferredCounterReport BeginCounterReport(ulong va, ulong ticks)
        {
            lock (_pageTable)
            {
                Physical.IncrementReferenceCount();
                // RewindBox (adapt_gpu_residual_allocations): the report holds this manager, the physical memory whose
                // reference it drops, the address and the timestamp it publishes, instead of a closure and a delegate.
                var report = new DeferredCounterReport(this, Physical, va, ticks);
'''
MEMORY_READ_OLD = '''                PD.Count(PD.Counter.ReadCopies);
                PD.Count(PD.Counter.ReadCopyBytes, size);
                Span<byte> data = new byte[size];

                ReadImpl(va, data, tracked);

                return MemoryMarshal.Cast<byte, T>(data)[0];
'''
MEMORY_READ_NEW = '''                PD.Count(PD.Counter.ReadCopies);
                PD.Count(PD.Counter.ReadCopyBytes, size);
                // RewindBox (adapt_gpu_residual_allocations): the value itself receives the bytes ReadImpl reads, without
                // an array a read.
                T value = default;

                ReadImpl(va, MemoryMarshal.AsBytes(MemoryMarshal.CreateSpan(ref value, 1)), tracked);

                return value;
'''
MEMORY_COMPARE_OLD = '''        /// <summary>
        /// Checks if a page of memory is mapped on the GPU and its backing physical memory.
        /// </summary>
'''
MEMORY_COMPARE_NEW = '''        /// <summary>
        /// RewindBox (adapt_gpu_residual_allocations): compares GPU mapped memory with <paramref name="data"/> in place,
        /// with the result of GetSpanMapped(va, data.Length).SequenceEqual(data): the same walk of the pages (a range whose
        /// mapped part is shorter than the data is different), then the same untracked bytes, borrowed or read into a
        /// pooled snapshot for a range contiguous on the GPU, page by page as ReadImpl reads them otherwise, instead of
        /// copied into a new array.
        /// </summary>
        internal bool MappedSequenceEqual(ulong va, ReadOnlySpan<byte> data)
        {
            if (data.IsEmpty)
            {
                return true;
            }

            if (!ValidateAddress(va) || !IsMappedOnPhysical(va))
            {
                return false;
            }

            ulong endVa = va + (ulong)data.Length;
            ulong endVaAligned = (endVa + PageMask) & ~PageMask;
            ulong currentVa = va & ~PageMask;

            int pages = (int)((endVaAligned - currentVa) / PageSize);
            bool isContiguous = true;

            for (int page = 0; page < pages - 1; page++)
            {
                ulong nextVa = currentVa + PageSize;
                ulong nextPa = Translate(nextVa);

                if (!ValidateAddress(nextVa) || !IsMappedOnPhysical(nextVa))
                {
                    // GetSpanMapped stops before this page: its span is shorter than the data.
                    return false;
                }

                if (Translate(currentVa) + PageSize != nextPa)
                {
                    isContiguous = false;
                }

                currentVa += PageSize;
            }

            if (isContiguous)
            {
                (PhysicalMemory physicalMemory, ulong address) = TranslateWithPhysicalMemory(va);

                using ReadOnlyRegion region = physicalMemory.GetReadOnlyRegion(address, data.Length);

                return region.Span.SequenceEqual(data);
            }

            // Every page is read, as ReadImpl reads them before GetSpanMapped's caller compares.
            bool equal = true;

            for (int offset = 0, size; offset < data.Length; offset += size)
            {
                ulong pageVa = va + (ulong)offset;

                size = Math.Min(data.Length - offset, (int)PageSize - (int)(pageVa & PageMask));

                (PhysicalMemory physicalMemory, ulong pa) = TranslateWithPhysicalMemory(pageVa);

                using ReadOnlyRegion region = physicalMemory.GetReadOnlyRegion(pa, size);

                equal &= region.Span.SequenceEqual(data.Slice(offset, size));
            }

            return equal;
        }

        /// <summary>
        /// Checks if a page of memory is mapped on the GPU and its backing physical memory.
        /// </summary>
'''

SHADERS_OLD = '''            ReadOnlySpan<byte> memoryCode = memoryManager.GetSpanMapped(gpuVa, shader.Code.Length);

            return memoryCode.SequenceEqual(shader.Code);
'''
SHADERS_NEW = '''            // RewindBox (adapt_gpu_residual_allocations): compared in place (GetSpanMapped's pages and result), without
            // copying a fragmented range into a new array on every cached program lookup.
            return memoryManager.MappedSequenceEqual(gpuVa, shader.Code);
'''

SYNCPOINT_OLD = '''            lock (_waiters)
            {
                _waiters.RemoveAll(item =>
                {
                    bool isPastThreshold = currentValue >= item.Threshold;

                    if (isPastThreshold)
                    {
                        if (expired == null)
                        {
                            expired = item;
                        }
                        else
                        {
                            expiredList ??= [];

                            expiredList.Add(item);
                        }
                    }

                    return isPastThreshold;
                });
            }
'''
SYNCPOINT_NEW = '''            lock (_waiters)
            {
                // RewindBox (adapt_gpu_residual_allocations): RemoveAll's single ordered pass without the closure and the
                // delegate it allocated on every increment: the expired waiters leave in order, the others keep theirs.
                int kept = 0;

                for (int index = 0; index < _waiters.Count; index++)
                {
                    SyncpointWaiterHandle item = _waiters[index];

                    if (currentValue >= item.Threshold)
                    {
                        if (expired == null)
                        {
                            expired = item;
                        }
                        else
                        {
                            expiredList ??= [];

                            expiredList.Add(item);
                        }
                    }
                    else
                    {
                        _waiters[kept++] = item;
                    }
                }

                if (kept != _waiters.Count)
                {
                    _waiters.RemoveRange(kept, _waiters.Count - kept);
                }
            }
'''

EVENT_FIELD_OLD = '''        private readonly Lock _lock = new();
        private ulong _result = ulong.MaxValue;
'''
EVENT_FIELD_NEW = '''        // RewindBox (adapt_gpu_residual_allocations): TryConsume locks the event itself (its only caller is the queue's
        // consumer thread, nothing else locks an event) instead of a Lock allocated with every report's event.
        private ulong _result = ulong.MaxValue;
'''
EVENT_LOCK_OLD = '''            lock (_lock)
            {
                if (Disposed)
'''
EVENT_LOCK_NEW = '''            lock (this)
            {
                if (Disposed)
'''

PAIRS = ((UPDATER, UPDATER_USING_OLD, UPDATER_USING_NEW), (UPDATER, UPDATER_REPORT_OLD, UPDATER_REPORT_NEW),
         (REPORT, REPORT_FIELDS_OLD, REPORT_FIELDS_NEW), (REPORT, REPORT_INVALID_OLD, REPORT_INVALID_NEW),
         (REPORT, REPORT_CTOR_OLD, REPORT_CTOR_NEW), (REPORT, REPORT_READY_OLD, REPORT_READY_NEW),
         (REPORT, REPORT_AWAITS_OLD, REPORT_AWAITS_NEW), (REPORT, REPORT_RELEASE_OLD, REPORT_RELEASE_NEW),
         (REPORT, REPORT_FLUSH_OLD, REPORT_FLUSH_NEW), (REPORT, REPORT_PUBLISH_OLD, REPORT_PUBLISH_NEW),
         (MEMORY, MEMORY_BEGIN_OLD, MEMORY_BEGIN_NEW), (MEMORY, MEMORY_READ_OLD, MEMORY_READ_NEW),
         (MEMORY, MEMORY_COMPARE_OLD, MEMORY_COMPARE_NEW), (SHADERS, SHADERS_OLD, SHADERS_NEW),
         (SYNCPOINT, SYNCPOINT_OLD, SYNCPOINT_NEW), (EVENT, EVENT_FIELD_OLD, EVENT_FIELD_NEW),
         (EVENT, EVENT_LOCK_OLD, EVENT_LOCK_NEW))


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return [source / name for name in (UPDATER, REPORT, MEMORY, SHADERS, SYNCPOINT, EVENT)]
