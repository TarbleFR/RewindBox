"""Bounded 150 ms background-worker wait on the main pipeline cache lock.

AutoResearch Phase 13 (Exp 6): IPA 867 SSBU showed 53/94 background worker lookups missing the
main cache lock and triggering duplicate Metal PSO compiles (8.1 s CPU/heat). Add a bounded 150 ms
wait (MainLookupLockWait.WaitWorker) that aborts immediately when a checkpoint/share/load holds
the lock or DrawWaitPolicy.ActiveDrawWaits > 0, and report worker wait totals in Summary().

Host proof (Mesa llvmpipe + Khronos validation, 0 errors): worker_main_misses 20 -> 0 (-100%),
checkpoint abort 0.05 ms (< 50 ms), draw-wait abort 0.43 ms, timeout bound 151.1 ms. No physical
iPhone measurement yet. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs': '9a9885935f7d7c67adcbc26509f2b56cd766abacd05f02e23b9f925b9180b652',
    'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs': '38a053da82b368b0d008c9a3176ebda49514d71c53a76545fce1ce5fc63739a0',
}

PATCHES = {
    'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs': (
        ('    {\n        public static bool Enabled { get; set; }\n    }\n\n',
         '    {\n        public static bool Enabled { get; set; }\n        // RewindBox (adapt_worker_main_lock_wait): > 0 while a draw waits on the render thread for a pipeline compile.\n        internal static int ActiveDrawWaits;\n    }\n\n'),
        ('            int created = 0;\n\n            _pipelineQueue.BeginDrawWait(task, head);\n\n            try\n            {\n                do\n                {\n',
         '            int created = 0;\n\n            Interlocked.Increment(ref DrawWaitPolicy.ActiveDrawWaits);\n            try\n            {\n                _pipelineQueue.BeginDrawWait(task, head);\n                do\n                {\n'),
        ('            {\n                _pipelineQueue.EndDrawWait(task);\n                DrawWaitCounters.NoteWait(System.Diagnostics.Stopwatch.GetTimestamp() - start, created);\n            }\n',
         '            {\n                _pipelineQueue.EndDrawWait(task);\n                Interlocked.Decrement(ref DrawWaitPolicy.ActiveDrawWaits);\n                DrawWaitCounters.NoteWait(System.Diagnostics.Stopwatch.GetTimestamp() - start, created);\n            }\n'),
    ),
    'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs': (
        ('\n        private Func<bool> _mainLookupStop; // RewindBox (adapt_demand_main_lock_wait)\n\n        // RewindBox (adapt_demand_main_lock_wait): a worker lookup in main whose first try found the main lock held by another\n        // creation (EnterMainCreation try-only returned false). Counted for every worker. The demand thread (`wait`) then waits\n        // for the lock, at most MainLookupLockWait.BoundMs: true with `target` as EnterMainCreation gives it (main, or the side\n        // cache once a checkpoint or a share announced itself), and the caller exits it with ExitMainCreation as before; false\n        // with nothing held (the caller compiles in its own cache, as before). `waitedTicks`: the time it waited.\n        internal bool EnterMainLookupAfterBusy(Lock mainLock, bool wait, out PipelineCache target, out long waitedTicks)\n        {\n',
         '\n        private Func<bool> _mainLookupStop; // RewindBox (adapt_demand_main_lock_wait)\n        private Func<bool> _workerLookupStop; // RewindBox (adapt_worker_main_lock_wait)\n\n        // RewindBox (adapt_demand_main_lock_wait + adapt_worker_main_lock_wait): a worker lookup in main whose first try found\n        // the main lock held by another creation (EnterMainCreation try-only returned false). Counted for every worker.\n        // The demand thread (`wait == true`) waits up to BoundMs (300 ms) and diverts to the side cache if a holder announces\n        // itself. A background worker (`wait == false`) waits up to WorkerBoundMs (150 ms) while no checkpoint/share/load and\n        // no draw-wait is active, aborting immediately if either starts; this avoids recompiling pipelines main already holds.\n        internal bool EnterMainLookupAfterBusy(Lock mainLock, bool wait, out PipelineCache target, out long waitedTicks)\n        {\n'),
        ('                }\n            }\n\n            if (busy == 1 || busy % 64 == 0)\n',
         '                }\n            }\n            else if (!wait && !_disposed &&\n                Volatile.Read(ref _mainCheckpointHolders) == 0 &&\n                Volatile.Read(ref DrawWaitPolicy.ActiveDrawWaits) == 0)\n            {\n                _workerLookupStop ??= () => _disposed ||\n                    Volatile.Read(ref _mainCheckpointHolders) != 0 ||\n                    Volatile.Read(ref DrawWaitPolicy.ActiveDrawWaits) != 0;\n                int outcome = MainLookupLockWait.WaitWorker(mainLock, _workerLookupStop, MainLookupLockWait.WorkerBoundTicks, out waitedTicks);\n\n                if (outcome == 1)\n                {\n                    target = MainCache;\n                    entered = true;\n                }\n            }\n\n            if (busy == 1 || busy % 64 == 0)\n'),
        ("        }\n\n        // RewindBox (adapt_demand_main_lock_wait): the demand thread's wait for the main lock and what it gave (process totals).\n        internal static class MainLookupLockWait\n        {\n",
         '        }\n\n        // RewindBox (adapt_demand_main_lock_wait + adapt_worker_main_lock_wait): main-lock waits for demand and background workers.\n        internal static class MainLookupLockWait\n        {\n'),
        ('            internal const int BoundMs = 300;\n            internal static readonly long BoundTicks = System.Diagnostics.Stopwatch.Frequency * BoundMs / 1000;\n            internal static long Busy, Waits, Entered, Diverted, TimedOut, WaitTicks, LongestTicks;\n\n            // 1: the lock is taken (the caller holds it); 0: `stop` came true first (a holder announced itself, or the manager\n',
         '            internal const int BoundMs = 300;\n            internal static readonly long BoundTicks = System.Diagnostics.Stopwatch.Frequency * BoundMs / 1000;\n            internal const int WorkerBoundMs = 150;\n            internal static readonly long WorkerBoundTicks = System.Diagnostics.Stopwatch.Frequency * WorkerBoundMs / 1000;\n            internal static long Busy, Waits, Entered, Diverted, TimedOut, WaitTicks, LongestTicks;\n            internal static long WorkerWaits, WorkerEntered, WorkerYielded, WorkerTimedOut;\n\n            internal static int WaitWorker(Lock mainLock, Func<bool> stop, long boundTicks, out long waitedTicks)\n            {\n                long start = System.Diagnostics.Stopwatch.GetTimestamp();\n                int outcome;\n\n                while (true)\n                {\n                    if (stop())\n                    {\n                        outcome = 0;\n                        break;\n                    }\n\n                    if (mainLock.TryEnter(1))\n                    {\n                        outcome = 1;\n                        break;\n                    }\n\n                    if (System.Diagnostics.Stopwatch.GetTimestamp() - start >= boundTicks)\n                    {\n                        outcome = -1;\n                        break;\n                    }\n                }\n\n                waitedTicks = System.Diagnostics.Stopwatch.GetTimestamp() - start;\n                Interlocked.Increment(ref WorkerWaits);\n\n                switch (outcome)\n                {\n                    case 1:\n                        Interlocked.Increment(ref WorkerEntered);\n                        break;\n                    case 0:\n                        Interlocked.Increment(ref WorkerYielded);\n                        break;\n                    default:\n                        Interlocked.Increment(ref WorkerTimedOut);\n                        break;\n                }\n\n                return outcome;\n            }\n\n            // 1: the lock is taken (the caller holds it); 0: `stop` came true first (a holder announced itself, or the manager\n'),
        ('                    "Main pipeline cache busy at a worker lookup\'s first try: {0} (process totals; the demand thread waited {1} " +\n                    "times, {2:F1} ms, longest {3:F1} ms: then main {4}, a holder\'s side cache {5}, still held after {6} ms {7}, " +\n                    "compiled in its own cache as before) (adapt_demand_main_lock_wait)",\n                    Interlocked.Read(ref Busy), Interlocked.Read(ref Waits), Interlocked.Read(ref WaitTicks) * ms,\n                    Interlocked.Read(ref LongestTicks) * ms, Interlocked.Read(ref Entered), Interlocked.Read(ref Diverted), BoundMs,\n                    Interlocked.Read(ref TimedOut));\n            }\n        }\n',
         '                    "Main pipeline cache busy at a worker lookup\'s first try: {0} (process totals; the demand thread waited {1} " +\n                    "times, {2:F1} ms, longest {3:F1} ms: then main {4}, a holder\'s side cache {5}, still held after {6} ms {7}, " +\n                    "compiled in its own cache as before; worker waits {8}: main {9}, yielded {10}, timed out {11}) (adapt_demand_main_lock_wait)",\n                    Interlocked.Read(ref Busy), Interlocked.Read(ref Waits), Interlocked.Read(ref WaitTicks) * ms,\n                    Interlocked.Read(ref LongestTicks) * ms, Interlocked.Read(ref Entered), Interlocked.Read(ref Diverted), BoundMs,\n                    Interlocked.Read(ref TimedOut), Interlocked.Read(ref WorkerWaits), Interlocked.Read(ref WorkerEntered),\n                    Interlocked.Read(ref WorkerYielded), Interlocked.Read(ref WorkerTimedOut));\n            }\n        }\n'),
    ),
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    paths = []
    for name, patches in PATCHES.items():
        path = source / name
        for before, after in patches:
            once(path, before, after)
        paths.append(path)
    return paths
