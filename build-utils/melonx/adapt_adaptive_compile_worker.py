"""IPA 854 phase 2, experimental: a second background pipeline compile worker, off unless the session enables it.

The A18 Pro has six cores: BackgroundCompilationScheduler gives the pipeline queue one background worker (Math.Max(1,
Math.Min(2, cores / 4))) beside its demand thread, and the replays, warm-ups and recorded states wait for that worker
(IPA 854: 33 735 encodes; replays throughput-bound in tools/melonx/replay_bench's calibrated scenario). A second worker
is worth it only while it does not slow the compiles a draw waits for and the device has thermal and memory room: the
bench (contention model, see tools/melonx/replay_bench.py) gives it -54 % of the render-thread stall when two compiles
do not slow each other, and makes it harmful when they halve each other's speed.

Change (BackgroundCompilationScheduler.cs, PipelineCacheManager.cs, Library.cs; native/melonx/EmbeddedGraphicsSettings.cs
adds the "secondCompileWorker" option, false by default):
- AdaptiveCompileWorker.Enabled, set before the renderer is initialized (Hogwarts Legacy only, the launched content's own
  identity; every other title and a configuration without the option: false). Off, nothing changes: one background
  worker, two pipeline caches, as delivered.
- On, with one background worker by default: the pipeline queue gets a second one (and a third worker pipeline cache;
  the worker caches share their budget as before, 256 MiB in all). It takes a job only when admitted (below), while the
  first worker is busy (it never takes a job the first would take at once), while no demanded compile runs or waits (it
  never starts beside a compile a draw waits for, and never takes one: those stay with the demand thread and the first
  worker), and while the queues hold a backlog: from 8 waiting jobs until 2 or fewer are left. Same thread priority and
  QoS as the first worker, below the render, GPU and audio threads.
- Replay bench (paired medians of the render-thread stall against one worker, 5 seeds, calibrated scenario; c is the
  modelled contention: n compiles at once each run at 1 / (1 + c(n - 1))): -47 % at c = 0 (+4 % compile CPU time), -28 %
  at 0.3, -18 % at 0.6, +1 % at 1.0 (without the backlog rule +33 %), -7 % with wider cost spread (without it +10 %),
  -1 % with a slow worker (without it +7 %). Whether the A18 Pro is near 0 or near 1 is what a device session must show.
- Admission, checked at most once a second: suspended in the serious or critical thermal state (NSProcessInfo) or with
  less than 1 GiB to the process's memory limit (os_proc_available_memory); resumed after 60 s in the nominal or fair
  state with 1.5 GiB or more. Unknown signals (another platform) do not suspend it.
- Lifecycle: it parks under the queue's lock (re-checking each second, woken by new work), stops with the queue
  (CancelPending, Dispose joins it like the others).
- Counters (jobs, busy time, admitted time, suspensions and resumptions by cause, last signals): a "compileWorkers"
  summary line beside each pipeline summary while the experiment is on.
Not measured on an iPhone: keep it off until a device session shows the thermal and frame-time effect.
"""
import hashlib

from adapt_session import once

SCHEDULER = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'
MANAGER = 'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
BASELINE = {
    SCHEDULER: '92a77700adcc4ebbbb089292af0e4ecd58b60c0bcdddf7f1bb67871fc63fdcf7',
    MANAGER: '18ccad556282982a48a598a24e17d2fb4bf6003544db5691002f6af595b02186',
    LIBRARY: '7ee2fb60d82347e794ce8a975e1822e98b551b5d0d59d7d35c4fc85d63b84a35',
}

POLICY = '''    // RewindBox (adapt_adaptive_compile_worker): an experimental second background pipeline compile worker, off unless the
    // session enables it before the renderer is initialized. It takes a job only when admitted, while the first worker is
    // busy and while no demanded compile runs or waits; suspended in the serious or critical thermal state or with less
    // than SuspendAvailableBytes to the process's memory limit, resumed after ResumeAfterMs with room again.
    public static partial class AdaptiveCompileWorker
    {
        public static bool Enabled { get; set; }

        // Headroom to the process's memory limit in bytes (os_proc_available_memory, set by the embedding layer); 0: unknown.
        public static Func<ulong> AvailableBytes { get; set; } = static () => 0;

        // NSProcessInfo.thermalState: 0 nominal, 1 fair, 2 serious, 3 critical; -1 unknown. Tests replace it and the clock.
        internal static Func<int> ThermalState = ReadThermalState;
        internal static Func<long> Clock = static () => Environment.TickCount64;

        internal const int SuspendThermalState = 2;
        internal const ulong SuspendAvailableBytes = 1024UL << 20;
        internal const ulong ResumeAvailableBytes = 1536UL << 20;
        internal const long ResumeAfterMs = 60_000;
        internal const int RecheckMs = 1000;
        // The load rule: it starts once StartBacklog jobs or more wait in the high, prebuild and low queues and stops once
        // StopBacklog or fewer do (replay bench: the same gain as without it while two compiles barely slow each other,
        // no loss where they halve each other's speed).
        internal const int StartBacklog = 8;
        internal const int StopBacklog = 2;

        private static readonly object _lock = new();
        private static bool _admitted;
        private static long _checkedAt = long.MinValue, _goodSince = -1, _admittedSince, _admittedMs, _startedAt, _busyTicks;
        private static int _jobs, _thermalSuspensions, _memorySuspensions, _resumes, _lastThermal = -1;
        private static ulong _lastAvailable;

        // A new pipeline queue with this worker: the session's counters start again, admitted when its signals allow it.
        internal static void Reset()
        {
            lock (_lock)
            {
                _startedAt = Clock();
                _checkedAt = long.MinValue;
                _goodSince = -1;
                _admittedMs = 0;
                _busyTicks = 0;
                _jobs = _thermalSuspensions = _memorySuspensions = _resumes = 0;
                _admitted = Good(out _, out _);
                _admittedSince = _startedAt;
                _checkedAt = _startedAt;
            }
        }

        private static bool Good(out bool thermalBad, out bool memoryBad)
        {
            int thermal = ThermalState();
            ulong available = AvailableBytes();
            _lastThermal = thermal;
            _lastAvailable = available;
            thermalBad = thermal >= SuspendThermalState;
            memoryBad = available != 0 && available < SuspendAvailableBytes;

            return !thermalBad && !memoryBad;
        }

        internal static bool Admitted()
        {
            lock (_lock)
            {
                long now = Clock();

                if (now - _checkedAt < RecheckMs)
                {
                    return _admitted;
                }

                _checkedAt = now;
                bool good = Good(out bool thermalBad, out bool memoryBad);
                bool roomy = _lastAvailable == 0 || _lastAvailable >= ResumeAvailableBytes;

                if (_admitted && !good)
                {
                    _admitted = false;
                    _admittedMs += now - _admittedSince;
                    _goodSince = -1;
                    _thermalSuspensions += thermalBad ? 1 : 0;
                    _memorySuspensions += memoryBad ? 1 : 0;
                }
                else if (!_admitted)
                {
                    if (!good || !roomy)
                    {
                        _goodSince = -1;
                    }
                    else if (_goodSince < 0)
                    {
                        _goodSince = now;
                    }
                    else if (now - _goodSince >= ResumeAfterMs)
                    {
                        _admitted = true;
                        _admittedSince = now;
                        _resumes++;
                    }
                }

                return _admitted;
            }
        }

        internal static void NoteJob(long ticks)
        {
            lock (_lock)
            {
                _jobs++;
                _busyTicks += ticks;
            }
        }

        public static string Summary()
        {
            lock (_lock)
            {
                long now = Clock();
                long admitted = _admittedMs + (_admitted ? now - _admittedSince : 0);

                return $"Second compile worker (experimental): jobs {_jobs} ({_busyTicks * 1000 / System.Diagnostics.Stopwatch.Frequency} ms busy), " +
                    $"admitted {admitted} of {now - _startedAt} ms, suspended {_thermalSuspensions} times for the thermal state and " +
                    $"{_memorySuspensions} for memory, resumed {_resumes} times; now {(_admitted ? "admitted" : "suspended")}, thermal state " +
                    $"{_lastThermal}, {(_lastAvailable == 0 ? "memory headroom unknown" : $"{_lastAvailable >> 20} MiB to the memory limit")} " +
                    "(adapt_adaptive_compile_worker).";
            }
        }

        private const string ObjC = "/usr/lib/libobjc.A.dylib";

        [System.Runtime.InteropServices.LibraryImport(ObjC, EntryPoint = "objc_getClass",
            StringMarshalling = System.Runtime.InteropServices.StringMarshalling.Utf8)]
        private static partial nint GetClass(string name);

        [System.Runtime.InteropServices.LibraryImport(ObjC, EntryPoint = "sel_registerName",
            StringMarshalling = System.Runtime.InteropServices.StringMarshalling.Utf8)]
        private static partial nint Selector(string name);

        [System.Runtime.InteropServices.LibraryImport(ObjC, EntryPoint = "objc_msgSend")]
        private static partial nint Send(nint receiver, nint selector);

        private static nint _processInfo, _thermalStateSelector;

        private static int ReadThermalState()
        {
            if (!OperatingSystem.IsIOS() && !OperatingSystem.IsMacOS() && !OperatingSystem.IsMacCatalyst())
            {
                return -1;
            }

            try
            {
                if (_processInfo == 0)
                {
                    _thermalStateSelector = Selector("thermalState");
                    _processInfo = Send(GetClass("NSProcessInfo"), Selector("processInfo")); // a shared instance
                }

                return _processInfo == 0 ? -1 : (int)Send(_processInfo, _thermalStateSelector);
            }
            catch (Exception)
            {
                return -1;
            }
        }
    }

    sealed class BackgroundCompilationScheduler : IDisposable'''

PATCHES = {
    SCHEDULER: (
        ('''    sealed class BackgroundCompilationScheduler : IDisposable''', POLICY),
        ('''        public static int PipelineWorkerCount => GetBackgroundCompileThreadCount();''',
         '''        // RewindBox (adapt_adaptive_compile_worker): one more background worker while the experiment is on, on a device
        // given one by default.
        public static int PipelineWorkerCount => GetBackgroundCompileThreadCount() +
            (AdaptiveCompileWorker.Enabled && GetBackgroundCompileThreadCount() == 1 ? 1 : 0);'''),
        ('''            _pipelineQueue = new("Pipeline", PipelineWorkerCount);''',
         '''            // RewindBox (adapt_adaptive_compile_worker): as many background workers as the cache manager has worker caches
            // for (its demand thread has the last one); the one beyond the default count is the adaptive worker.
            int pipelineWorkers = pipelineCacheManager.WorkerCacheCount - 1;
            _pipelineQueue = new("Pipeline", pipelineWorkers, adaptive: pipelineWorkers > GetBackgroundCompileThreadCount());'''),
        ('''            public WorkerQueue(string name, int workerCount)
            {
                _name = name;
                _threads = new Thread[workerCount + 1];
''', '''            // RewindBox (adapt_adaptive_compile_worker): the adaptive worker's index (the last background worker), or -1; the
            // first worker and the demand thread are running a job (under _queueLock).
            private readonly int _adaptiveWorker = -1;
            private bool _primaryBusy, _demandRunning, _backlogged;

            // RewindBox (adapt_adaptive_compile_worker): the load rule, with its hysteresis (under _queueLock).
            private bool Backlogged()
            {
                int waiting = _highPriorityQueue.Count + _prebuildQueue.Count + _lowPriorityQueue.Count;
                _backlogged = waiting >= AdaptiveCompileWorker.StartBacklog || (_backlogged && waiting > AdaptiveCompileWorker.StopBacklog);

                return _backlogged;
            }

            public WorkerQueue(string name, int workerCount, bool adaptive = false)
            {
                _name = name;
                _threads = new Thread[workerCount + 1];

                if (adaptive && workerCount > 1)
                {
                    _adaptiveWorker = workerCount - 1;
                    AdaptiveCompileWorker.Reset();
                }
'''),
        ('''                while (true)
                {
                    WorkItem item;

                    lock (_queueLock)
                    {
                        while ((item = TryTake(demandOnly)) == null)
                        {
                            if (_stopping)
                            {
                                return;
                            }

                            Monitor.Wait(_queueLock);
                        }
                    }

                    item.Execute(workerIndex);

                    lock (_queueLock)
                    {
                        _scheduled.Remove(item.Completion.Task);
                    }
                }''', '''                bool adaptive = workerIndex == _adaptiveWorker && !demandOnly;

                while (true)
                {
                    WorkItem item;

                    lock (_queueLock)
                    {
                        while (true)
                        {
                            // RewindBox (adapt_adaptive_compile_worker): the adaptive worker parks while it is not admitted, while
                            // the first worker is free to take the next job itself, while a demanded compile runs or waits, and
                            // while too few jobs wait.
                            if (adaptive && (_stopping || !AdaptiveCompileWorker.Admitted() || !_primaryBusy || _demandRunning ||
                                _demandQueue.First != null || !Backlogged()))
                            {
                                if (_stopping)
                                {
                                    return;
                                }

                                Monitor.Wait(_queueLock, AdaptiveCompileWorker.RecheckMs);

                                continue;
                            }

                            if ((item = TryTake(demandOnly)) != null)
                            {
                                break;
                            }

                            if (_stopping)
                            {
                                return;
                            }

                            Monitor.Wait(_queueLock);
                        }

                        if (_adaptiveWorker > 0)
                        {
                            _primaryBusy |= workerIndex == 0;
                            _demandRunning |= demandOnly;

                            // The first worker is busy now: the adaptive one may take what is left.
                            if (workerIndex == 0 && Backlogged())
                            {
                                Monitor.PulseAll(_queueLock);
                            }
                        }
                    }

                    long started = adaptive ? System.Diagnostics.Stopwatch.GetTimestamp() : 0;

                    item.Execute(workerIndex);

                    if (adaptive)
                    {
                        AdaptiveCompileWorker.NoteJob(System.Diagnostics.Stopwatch.GetTimestamp() - started);
                    }

                    lock (_queueLock)
                    {
                        _scheduled.Remove(item.Completion.Task);

                        if (_adaptiveWorker > 0)
                        {
                            _primaryBusy &= workerIndex != 0;

                            // A demanded compile ended: the adaptive worker may start again.
                            if (demandOnly)
                            {
                                _demandRunning = false;
                                Monitor.PulseAll(_queueLock);
                            }
                        }
                    }
                }'''),
    ),
    MANAGER: (
        ('''        public PipelineCache GetWorkerCache(int workerIndex)
        {
            return _workerStates[workerIndex].Cache;
        }''', '''        public PipelineCache GetWorkerCache(int workerIndex)
        {
            return _workerStates[workerIndex].Cache;
        }

        // RewindBox (adapt_adaptive_compile_worker): the background workers and the demand thread have one each.
        internal int WorkerCacheCount => _workerStates.Length;'''),
        ('''                Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("pipelineVariants", "summary", detail: Variants?.Summary("session")); // adapt_pipeline_variant_replay
''', '''                Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("pipelineVariants", "summary", detail: Variants?.Summary("session")); // adapt_pipeline_variant_replay
                if (AdaptiveCompileWorker.Enabled)
                {
                    Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("compileWorkers", "summary", detail: AdaptiveCompileWorker.Summary()); // adapt_adaptive_compile_worker
                }
'''),
    ),
    LIBRARY: (
        ('''            Ryujinx.Graphics.Vulkan.MoltenVkPolicy.MeasureGpu = hogwarts;
''', '''            Ryujinx.Graphics.Vulkan.MoltenVkPolicy.MeasureGpu = hogwarts;
            // RewindBox (adapt_adaptive_compile_worker): the experimental second pipeline compile worker ("secondCompileWorker",
            // off by default), admitted by the thermal state, the memory headroom and the queue's load.
            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.Enabled = EmbeddedGraphics.SecondCompileWorker && hogwarts;
            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.AvailableBytes = static () => Ryujinx.Memory.HostMemoryBudget.AvailableBytes;
'''),
    ),
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, pairs in PATCHES.items():
        for old, new in pairs:
            once(source / name, old, new)
    return [source / name for name in PATCHES]
