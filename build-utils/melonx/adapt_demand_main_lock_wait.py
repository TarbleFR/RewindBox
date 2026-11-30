"""The demand thread waits for a busy main pipeline cache lock instead of compiling again what main holds (every title).

IPA 855 and 856 (Core bf244dc5, source 1621cc90), Hogwarts Legacy, private journals not in the repository (pids 1370,
4389; MoltenVK v1.4.2 statistics every 300 frames, engine journal):
- each session converts SPIR-V to MSL again 565 to 1031 times (853: 1031, 854: 719, 855: 632, 856: 565) and spends
  120 to 470 s (summed wall time) compiling MSL into Metal libraries; in 856 gameplay (after the first 300 frames) 529
  conversions and 780 library compiles summing 124.8 s, 250 to 580 ms per compile in the steady windows;
- 856: the demand compile thread's cache file grew to 4.96 MiB at 12:10:02 UTC and 7.38 MiB at 12:11:29 (the background
  worker's: 125.06 KiB), about 13 KiB per conversion of the session, while the main cache measured "+0,00 KiB" over its
  file at the 90 s play checkpoint (12:10:28): the session's conversions were in the demand cache, not in main; and the
  worker lookups that reached main found 2624 pipelines there and missed 5 (adapt_worker_main_cache_lookup);
- 855: the clean close merged both worker caches (551.58 KiB and 8.30 MiB) into main and saved main at 108.35 MiB, the
  size it had measured at the pause just before (+178.49 KiB over its file), then removed the worker files ("main's file
  holds it"). MoltenVK merges only the libraries main lacks (MVKShaderLibraryCache::merge, findShaderLibrary): the
  8.30 MiB the demand thread had converted and compiled were libraries main already held.

So nothing is lost between sessions (adapt_pipeline_snapshot_retire is right), but the demand thread compiles again,
every session, what main already holds. Mechanism (final preparation, PipelineState.TryCreateFromMainCache): a worker
first tries main with EnterMainCreation try-only. When another creation holds the main lock (the render thread's
creation or lookup in main, the background worker's lookup), the try returns PipelineCompileRequired at once, without
reaching MoltenVK and without being counted, and the worker creates the pipeline in its own cache: MoltenVK converts
every stage and compiles its MSL (a worker cache starts empty), then compiles the Metal pipeline. A creation in main
holds that lock for its whole vkCreate*Pipelines call, which includes the compilation of a library at its first use
(RewindBox lazy cache libraries: 98 ms on average for the 256 cold ones at 856's startup) and the Metal pipeline compile
(183 ms on average in 856's steady windows, after t = 85 s), so the demand thread, which compiles what a draw is
missing right when the render thread creates and looks up pipelines for the same new area, often finds it held.

Change (PipelineState.cs, PipelineCacheManager.cs):
- a worker lookup whose first try finds the main lock held by another creation is counted (every worker);
- the demand thread (its cache is the last worker cache, BackgroundCompilationScheduler) then waits for the lock, at
  most 300 ms (about one creation in main in 856 gameplay: a cold library and a pipeline compile; compiling again costs
  at least a conversion and a library compile, 250 to 580 ms each in the steady windows, before the same pipeline
  compile), trying it every millisecond and giving up at once when a checkpoint or a share announces itself (the
  lookup then goes to the side cache, as EnterMainCreation sends it) or when the manager is disposed. With the lock, the
  same lookup as before (VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED: MoltenVK compiles no library it lacks);
  when the bound passes, the creation goes to the demand cache as before. The background worker never waits;
- the wait is not a compilation: the build journal leaves it out, as the main cache's load wait;
- one line at the first busy try and every 64 ("Main pipeline cache busy at a worker lookup's first try"), and the
  same summary in the engine journal at each pause (pipelineCache mainLookupWaits).
Unchanged: the lock, the render thread's paths, the side cache and checkpoint protocol, the shares, the persistence.

Expected on the device (not measured on an iPhone; no frame rate claim): the demand cache file stays small and the
conversions and library compiles of a session drop by up to about 500, with them the work of MTLCompilerService (another
process, so it is not in the engine's CPU lines: heat, cores taken from the game) and the churn of the system Metal
cache. Cost: the demand thread waits for at most 300 ms where it compiled again; while it creates in main, the render
thread's try-only lookups find the lock held (its draw is skipped and demanded, as with any creation in main) and its
blocking creations wait for that one creation. The new line says how often the lock was busy and what the waits gave.
Not done: letting creations share main (main created without VK_PIPELINE_CACHE_CREATE_EXTERNALLY_SYNCHRONIZED_BIT,
MoltenVK locking its own lookups), which would take the compiles out of the lock: MVKShaderLibrary::getMTLFunction
updates _specializationVariants without a lock (MoltenVK v1.4.2), so two threads using one main library at once would
need a MoltenVK patch first.
Rollback: drop this adapter from prepare_embedded.py and ORDER. Fail closed on drift: both files must be the final
preparation's before it.
"""
import hashlib
from adapt_session import once

STATE = 'src/Ryujinx.Graphics.Vulkan/PipelineState.cs'
MANAGER = 'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs'
BASELINE = {
    STATE: 'e3454957e0bf676796e1ac42510f60bd5ca5fa301d1654f4724a2ef49c323556',
    MANAGER: '19698b362a9af0dff23435c942dd5c855ce99b90728811d07e5c29e7bc3d3eee',
}

LOOKUP_TAIL = '''
            gd.PipelineCacheManager.WaitForMainLoadOnWorker(); // RewindBox (adapt_pipeline_cache_background)
            NoteMainLoadWait(loadWaitStart); // RewindBox (adapt_build_journal_load_wait)

            if (!gd.PipelineCacheManager.SupportsNonBlockingPipelineCreation ||
                !gd.PipelineCacheManager.EnterMainCreation(gd.PipelineCreationLock, true, out PipelineCache target))
            {
                return Result.PipelineCompileRequired;
            }
'''
LOOKUP_TAIL_NEW = '''
            gd.PipelineCacheManager.WaitForMainLoadOnWorker(); // RewindBox (adapt_pipeline_cache_background)
            NoteMainLoadWait(loadWaitStart); // RewindBox (adapt_build_journal_load_wait)

            if (!gd.PipelineCacheManager.SupportsNonBlockingPipelineCreation)
            {
                return Result.PipelineCompileRequired;
            }

            // RewindBox (adapt_demand_main_lock_wait): the main lock held by another creation is counted; the demand thread then
            // waits for it (bounded) instead of converting and compiling again in its own cache what main already holds. The
            // wait is not a compilation: the build journal leaves it out, as the main load wait.
            if (!gd.PipelineCacheManager.EnterMainCreation(gd.PipelineCreationLock, true, out PipelineCache target))
            {
                bool entered = gd.PipelineCacheManager.EnterMainLookupAfterBusy(
                    gd.PipelineCreationLock, waitForMain, out target, out long lockWaitTicks);
                _mainLoadWaitTicks += lockWaitTicks;

                if (!entered)
                {
                    return Result.PipelineCompileRequired;
                }
            }
'''


def lookup_pair(info):
    signature = f'private static unsafe Result TryCreateFromMainCache(VulkanRenderer gd, Device device, {info}* info, Pipeline* handle)'
    head = '\n        {\n            long loadWaitStart = System.Diagnostics.Stopwatch.GetTimestamp(); // RewindBox (adapt_build_journal_load_wait)'
    new_signature = (f'private static unsafe Result TryCreateFromMainCache(VulkanRenderer gd, Device device, {info}* info, Pipeline* handle,\n'
                     '            bool waitForMain) // RewindBox (adapt_demand_main_lock_wait): the demand thread waits for a busy main lock')
    return (STATE, signature + head + LOOKUP_TAIL, new_signature + head + LOOKUP_TAIL_NEW)


def caller_pair(kind):
    old = f'''                    result = TryCreateFromMainCache(gd, device, &pipelineCreateInfo, &pipelineHandle);

                    if (result != Result.Success)
                    {{
                        result = gd.Api.Create{kind}Pipelines(device, cache, 1, &pipelineCreateInfo, null, &pipelineHandle);'''
    new = f'''                    result = TryCreateFromMainCache(gd, device, &pipelineCreateInfo, &pipelineHandle,
                        gd.PipelineCacheManager.IsDemandCache(cache)); // RewindBox (adapt_demand_main_lock_wait)

                    if (result != Result.Success)
                    {{
                        result = gd.Api.Create{kind}Pipelines(device, cache, 1, &pipelineCreateInfo, null, &pipelineHandle);'''
    return (STATE, old, new)


MAIN_OLD = '''        public bool IsMainCache(PipelineCache cache)
        {
            return cache.Handle == MainCache.Handle;
        }
'''
MAIN_NEW = '''        public bool IsMainCache(PipelineCache cache)
        {
            return cache.Handle == MainCache.Handle;
        }

        // RewindBox (adapt_demand_main_lock_wait): the demand thread compiles into the last worker cache (BackgroundCompilationScheduler:
        // "its demand thread has the last one").
        internal bool IsDemandCache(PipelineCache cache)
        {
            return _workerStates.Length != 0 && cache.Handle != 0 && cache.Handle == _workerStates[_workerStates.Length - 1].Cache.Handle;
        }

        private Func<bool> _mainLookupStop; // RewindBox (adapt_demand_main_lock_wait)

        // RewindBox (adapt_demand_main_lock_wait): a worker lookup in main whose first try found the main lock held by another
        // creation (EnterMainCreation try-only returned false). Counted for every worker. The demand thread (`wait`) then waits
        // for the lock, at most MainLookupLockWait.BoundMs: true with `target` as EnterMainCreation gives it (main, or the side
        // cache once a checkpoint or a share announced itself), and the caller exits it with ExitMainCreation as before; false
        // with nothing held (the caller compiles in its own cache, as before). `waitedTicks`: the time it waited.
        internal bool EnterMainLookupAfterBusy(Lock mainLock, bool wait, out PipelineCache target, out long waitedTicks)
        {
            target = default;
            waitedTicks = 0;
            bool entered = false;
            long busy = Interlocked.Increment(ref MainLookupLockWait.Busy);

            if (wait && !_disposed)
            {
                _mainLookupStop ??= () => _disposed || Volatile.Read(ref _mainCheckpointHolders) != 0;
                int outcome = MainLookupLockWait.Wait(mainLock, _mainLookupStop, MainLookupLockWait.BoundTicks, out waitedTicks);

                if (outcome == 1)
                {
                    target = MainCache;
                    entered = true;
                }
                else if (outcome == 0 && !_disposed)
                {
                    // A holder announced itself (checkpoint, share, load): the side cache, or main if it is free again.
                    entered = EnterMainCreation(mainLock, true, out target);
                }
            }

            if (busy == 1 || busy % 64 == 0)
            {
                Logger.Info?.PrintMsg(LogClass.Gpu, MainLookupLockWait.Summary());
            }

            return entered;
        }

        // RewindBox (adapt_demand_main_lock_wait): the demand thread's wait for the main lock and what it gave (process totals).
        internal static class MainLookupLockWait
        {
            // About one creation in main in IPA 856 gameplay: a library compiled at its first use while the Metal cache is cold
            // (98 ms on average, the 256 cold ones at startup) and a Metal pipeline compile (183 ms on average in the steady
            // windows, after t = 85 s). Compiling the pipeline again in the demand cache costs at least a conversion and a
            // library compile (250 to 580 ms each on average in the steady windows) before the same pipeline compile.
            internal const int BoundMs = 300;
            internal static readonly long BoundTicks = System.Diagnostics.Stopwatch.Frequency * BoundMs / 1000;
            internal static long Busy, Waits, Entered, Diverted, TimedOut, WaitTicks, LongestTicks;

            // 1: the lock is taken (the caller holds it); 0: `stop` came true first (a holder announced itself, or the manager
            // is disposed): nothing is held; -1: the lock was still held when the bound passed: nothing is held.
            internal static int Wait(Lock mainLock, Func<bool> stop, long boundTicks, out long waitedTicks)
            {
                long start = System.Diagnostics.Stopwatch.GetTimestamp();
                int outcome;

                while (true)
                {
                    if (stop())
                    {
                        outcome = 0;
                        break;
                    }

                    if (mainLock.TryEnter(1))
                    {
                        outcome = 1;
                        break;
                    }

                    if (System.Diagnostics.Stopwatch.GetTimestamp() - start >= boundTicks)
                    {
                        outcome = -1;
                        break;
                    }
                }

                waitedTicks = System.Diagnostics.Stopwatch.GetTimestamp() - start;
                Interlocked.Increment(ref Waits);
                Interlocked.Add(ref WaitTicks, waitedTicks);

                switch (outcome)
                {
                    case 1:
                        Interlocked.Increment(ref Entered);
                        break;
                    case 0:
                        Interlocked.Increment(ref Diverted);
                        break;
                    default:
                        Interlocked.Increment(ref TimedOut);
                        break;
                }

                long longest = Interlocked.Read(ref LongestTicks);

                while (waitedTicks > longest)
                {
                    long seen = Interlocked.CompareExchange(ref LongestTicks, waitedTicks, longest);

                    if (seen == longest)
                    {
                        break;
                    }

                    longest = seen;
                }

                return outcome;
            }

            internal static string Summary()
            {
                double ms = 1000.0 / System.Diagnostics.Stopwatch.Frequency;

                return string.Format(System.Globalization.CultureInfo.InvariantCulture,
                    "Main pipeline cache busy at a worker lookup's first try: {0} (process totals; the demand thread waited {1} " +
                    "times, {2:F1} ms, longest {3:F1} ms: then main {4}, a holder's side cache {5}, still held after {6} ms {7}, " +
                    "compiled in its own cache as before) (adapt_demand_main_lock_wait)",
                    Interlocked.Read(ref Busy), Interlocked.Read(ref Waits), Interlocked.Read(ref WaitTicks) * ms,
                    Interlocked.Read(ref LongestTicks) * ms, Interlocked.Read(ref Entered), Interlocked.Read(ref Diverted), BoundMs,
                    Interlocked.Read(ref TimedOut));
            }
        }
'''

PAUSE_OLD = '''            LogBuildSummaryOnPause(); // RewindBox (adapt_pipeline_build_journal)
'''
PAUSE_NEW = '''            LogBuildSummaryOnPause(); // RewindBox (adapt_pipeline_build_journal)
            Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("pipelineCache", "mainLookupWaits",
                detail: MainLookupLockWait.Summary()); // RewindBox (adapt_demand_main_lock_wait)
'''

PAIRS = (lookup_pair('GraphicsPipelineCreateInfo'), lookup_pair('ComputePipelineCreateInfo'),
         caller_pair('Compute'), caller_pair('Graphics'), (MANAGER, MAIN_OLD, MAIN_NEW), (MANAGER, PAUSE_OLD, PAUSE_NEW))


def apply(source):
    paths = {name: source / name for name in BASELINE}
    for name, expected in BASELINE.items():  # empty when the adapter control reverses this adapter
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return list(paths.values())
