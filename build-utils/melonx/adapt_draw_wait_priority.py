"""Hogwarts Legacy: the compile a draw waits for runs next, alone, and at the demand thread's QoS.

IPA 858 (private journals, Hogwarts Legacy, pid 6707, Core ad4bc65a; counts, durations and symbolized thread states
only). Freeze F2 (no frame for 6.1 s): the render thread waits in BackgroundCompilationScheduler.WaitForPipelineAtDraw
(ShaderCollection.TryWaitForBackgroundGraphicsPipeline, PipelineBase.CreatePipeline: a draw into a target the frame does
not regenerate, which cannot skip, adapt_async_regenerated_targets), the pipeline worker (default QoS, priority 31)
waits for Metal inside PipelineState.TryCreateFromMainCache, the demand thread waits for the main cache's lock, the GPU
thread sleeps on the full command queue and the game's threads wait for the GPU. Late in the session single worker
compilations took 1 to 16 s (13 in 12.2 s in one minute) under 5 % of free device memory.

What the code did (BackgroundCompilationScheduler, ShaderCollection):
- the task a draw finds for its key is the scheduler's own only for a variant replay; a skipped draw's compile
  (CompileQueuedGraphicsPipeline) and a program's warm-up register an async wrapper. BeginDrawWait moves the awaited item
  to the head of the demand queue only when it finds it among the scheduled items: for a wrapper it did nothing, and the
  compile kept its FIFO place behind every demanded compile queued before it (each one of the skipped draws), however
  long those take;
- while a draw waited, the background worker went on taking warm-ups and replays after its current compile, and the
  demand thread could start a high priority warm-up ahead ("started ahead", adapt_draw_wait_lanes): the device's Metal
  compiler served them together with the awaited compile;
- a background worker that took a demanded compile (the demand thread busy) ran it, and asked Metal for it, at the
  worker's default QoS, below the guest's and the host threads' user-interactive work.

Change, under DrawWaitPolicy.Enabled (Hogwarts Legacy, graphics key "drawWaitPriority", true by
default; false gives the previous scheduling on the same binary):
- ShaderCollection resolves the scheduler task behind the wrapper a draw waits for: the queued compile's (registered by
  key when QueueBackgroundGraphicsPipeline queues it, removed when it leaves the queue) or the warm-up's pipeline compile
  (once its shader modules are ready); BeginDrawWait moves that item to the head of the demand queue and promotes it.
  A replay's task is the scheduler's own, as before;
- while a draw waits for an item the scheduler holds (queued first in demand or running), the background workers take
  only demanded compiles and the demand thread starts nothing ahead; EndDrawWait wakes them. A wait whose compile is not
  resolvable yet (a warm-up whose modules still compile) holds nothing, so no wait can depend on a held compile;
- a background worker that runs a demanded compile raises itself to user-interactive QoS for that compile (Metal's
  compiler service is asked at that QoS, as by the demand thread) and returns to the default QoS after it.
The draw-wait counters of the render-stage line add "awaited compiles moved first", "worker turns held for a draw" and
"worker compiles raised". Not changed: what is compiled, the caches and their lock, the skippable draws' short waits,
the replay pacing, compute dispatches (their warm-up is promoted as before), every other title.

Expected on the device (not measured): a draw that must wait for its pipeline waits for that one compile, not for the
queue in front of it; fewer and shorter freezes in exploration and after actions, "draws that waited for a compile" with
lower milliseconds per wait. Refuted if those waits do not shorten or if the replays and warm-ups finish later in a way
that adds late creations. Rollback: "drawWaitPriority": false, or drop the adapter from prepare_embedded.py and the plan.
Fail closed on drift.
"""
import hashlib

from adapt_session import once

SCHEDULER = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'
SHADERS = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
# After adapt_extended_dynamic_state (ShaderCollection.cs, Library.cs); the scheduler as the earlier adapters leave it.
BASELINE = {
    SCHEDULER: 'c2b10bd4fd2dbbe976e939a4cb7771e5ad3642f575e5005d7e66d4b76b130195',
    SHADERS: '15736bac252950a5f7a28c672dc70c048fcb4bd0e47355a123bb10512455c0f0',
    LIBRARY: 'a7dfddc86ac505f2c357ee30eb457791468e78c1a8a2c06912a16589c9e68ddd',
}

COUNTERS_OLD = '''        private static long _waits, _waitTicks, _created, _startedAhead;
'''
COUNTERS_NEW = '''        private static long _waits, _waitTicks, _created, _startedAhead;
        // RewindBox (adapt_draw_wait_priority): awaited items moved to the head of the demand queue, the turns in which a worker
        // left the speculative queues while a draw waited, demanded compiles a background worker ran at user-interactive QoS.
        private static long _movedFirst, _held, _raised;

        public static void NoteMovedFirst()
        {
            Interlocked.Increment(ref _movedFirst);
        }

        public static void NoteHeld()
        {
            Interlocked.Increment(ref _held);
        }

        public static void NoteRaised()
        {
            Interlocked.Increment(ref _raised);
        }
'''

COUNTERS_TEXT_OLD = '''                ", compiles started ahead " + Interlocked.Exchange(ref _startedAhead, 0) + ")";
'''
COUNTERS_TEXT_NEW = '''                ", compiles started ahead " + Interlocked.Exchange(ref _startedAhead, 0) +
                ", awaited compiles moved first " + Interlocked.Exchange(ref _movedFirst, 0) +
                ", worker turns held for a draw " + Interlocked.Exchange(ref _held, 0) +
                ", worker compiles raised " + Interlocked.Exchange(ref _raised, 0) + ")";
'''

QOS_OLD = '''    sealed class BackgroundCompilationScheduler : IDisposable
    {
'''
QOS_NEW = '''    /// <summary>
    /// RewindBox (adapt_draw_wait_priority): a background compile worker's QoS for one demanded compile, on Apple platforms:
    /// user-interactive while it runs (the Metal compiler service is asked at the requesting thread's QoS), then the default
    /// QoS the workers start with. Elsewhere, or if the call is unavailable, nothing changes.
    /// </summary>
    static class CompileThreadQos
    {
        private const uint UserInteractive = 0x21;
        private const uint Default = 0x15;

        [System.Runtime.InteropServices.DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "pthread_set_qos_class_self_np")]
        private static extern int SetQosClassSelf(uint qosClass, int relativePriority);

        public static bool Raise()
        {
            return Set(UserInteractive);
        }

        public static void Restore()
        {
            Set(Default);
        }

        private static bool Set(uint qosClass)
        {
            if (!OperatingSystem.IsIOS() && !OperatingSystem.IsMacOS() && !OperatingSystem.IsMacCatalyst())
            {
                return false;
            }

            try
            {
                return SetQosClassSelf(qosClass, 0) == 0;
            }
            catch (DllNotFoundException)
            {
                return false;
            }
            catch (EntryPointNotFoundException)
            {
                return false;
            }
        }
    }

    /// <summary>
    /// RewindBox (adapt_draw_wait_priority): the compile a draw waits for is moved first even behind a wrapper (resolved by
    /// the caller), nothing speculative starts while it runs, and a background worker runs a demanded compile at
    /// user-interactive QoS (BackgroundCompilationScheduler, ShaderCollection). Off: the scheduling as delivered. Set by the
    /// embedding layer before the renderer starts.
    /// </summary>
    public static class DrawWaitPolicy
    {
        public static bool Enabled { get; set; }
    }

    sealed class BackgroundCompilationScheduler : IDisposable
    {
'''

WAIT_OLD = '''        public void WaitForPipelineAtDraw(Task task)
        {
'''
WAIT_NEW = '''        // RewindBox (adapt_draw_wait_priority): `head`, when given, is the scheduler's task behind the wrapper `task`.
        public void WaitForPipelineAtDraw(Task task, Task head = null)
        {
'''

WAIT_BEGIN_OLD = '''            _pipelineQueue.BeginDrawWait(task);

            try
'''
WAIT_BEGIN_NEW = '''            _pipelineQueue.BeginDrawWait(task, head);

            try
'''

FIELDS_OLD = '''            private Task _awaitedAtDraw;
            private WorkItem _promotedInFlight;
'''
FIELDS_NEW = '''            private Task _awaitedAtDraw;
            private WorkItem _promotedInFlight;
            // RewindBox (adapt_draw_wait_priority): the item behind the draw's wait when the scheduler holds it (queued first in
            // demand, or running), from BeginDrawWait to EndDrawWait (under _queueLock).
            private WorkItem _awaitedItem;
'''

BEGIN_OLD = '''            public void BeginDrawWait(Task task)
            {
                lock (_queueLock)
                {
                    _awaitedAtDraw = task;

                    // When the waiter names an actual queued worker task, put THAT exact
                    // pipeline ahead of other demanded jobs. Wrapped tasks keep the old path.
                    if (!_stopping && _scheduled.TryGetValue(task, out WorkItem waited) && waited.Node != null)
                    {
                        waited.Node.List.Remove(waited.Node);
                        waited.Demanded = true;
                        waited.Node = _demandQueue.AddFirst(waited);
                        Monitor.PulseAll(_queueLock);
                    }
'''
BEGIN_NEW = '''            public void BeginDrawWait(Task task, Task head = null)
            {
                lock (_queueLock)
                {
                    _awaitedAtDraw = task;

                    // RewindBox (adapt_draw_wait_priority): a wrapper's own compile, resolved by the caller.
                    Task scheduled = DrawWaitPolicy.Enabled && head != null ? head : task;

                    // When the waiter names an actual queued worker task, put THAT exact
                    // pipeline ahead of other demanded jobs. Wrapped tasks keep the old path.
                    if (!_stopping && _scheduled.TryGetValue(scheduled, out WorkItem waited) && waited.Node != null)
                    {
                        waited.Node.List.Remove(waited.Node);
                        waited.Demanded = true;
                        waited.Node = _demandQueue.AddFirst(waited);
                        Monitor.PulseAll(_queueLock);

                        if (DrawWaitPolicy.Enabled)
                        {
                            DrawWaitCounters.NoteMovedFirst();
                        }
                    }

                    // RewindBox (adapt_draw_wait_priority): held, queued first or running: nothing speculative starts meanwhile.
                    _awaitedItem = DrawWaitPolicy.Enabled && !_stopping && _scheduled.TryGetValue(scheduled, out WorkItem awaited)
                        ? awaited
                        : null;
'''

END_OLD = '''                    if (ReferenceEquals(_awaitedAtDraw, task))
                    {
                        _awaitedAtDraw = null;
                    }

                    _promotedInFlight = null;
'''
END_NEW = '''                    if (ReferenceEquals(_awaitedAtDraw, task))
                    {
                        _awaitedAtDraw = null;
                    }

                    _promotedInFlight = null;

                    // RewindBox (adapt_draw_wait_priority): the workers held back by this wait take their queues again.
                    if (_awaitedItem != null)
                    {
                        _awaitedItem = null;
                        Monitor.PulseAll(_queueLock);
                    }
'''

TAKE_OLD = '''                if (node == null && !demandOnly)
                {
                    // A replay only uses this background lane when there is no eligible demanded job.
'''
TAKE_NEW = '''                // RewindBox (adapt_draw_wait_priority): while a draw waits for an item held here, the workers take only demanded
                // compiles, so the device's Metal compiler serves the awaited one without the speculative ones beside it.
                bool heldForDraw = _awaitedItem != null && !_awaitedItem.Completion.Task.IsCompleted;

                if (node == null && !demandOnly && heldForDraw &&
                    (_highPriorityQueue.First != null || _prebuildQueue.First != null || _lowPriorityQueue.First != null))
                {
                    DrawWaitCounters.NoteHeld();
                }

                if (node == null && !demandOnly && !heldForDraw)
                {
                    // A replay only uses this background lane when there is no eligible demanded job.
'''

AHEAD_OLD = '''                if (node == null && demandOnly && _awaitedAtDraw is { IsCompleted: false } &&
'''
AHEAD_NEW = '''                if (node == null && demandOnly && !heldForDraw && _awaitedAtDraw is { IsCompleted: false } &&
'''

EXECUTE_OLD = '''                    long started = adaptive ? System.Diagnostics.Stopwatch.GetTimestamp() : 0;

                    item.Execute(workerIndex);
'''
EXECUTE_NEW = '''                    long started = adaptive ? System.Diagnostics.Stopwatch.GetTimestamp() : 0;

                    // RewindBox (adapt_draw_wait_priority): a demanded compile (a draw waits for it or needs it next) taken by a
                    // background worker runs at the demand thread's user-interactive QoS, which its Metal request carries.
                    bool raised = DrawWaitPolicy.Enabled && !demandOnly && item.Demanded && CompileThreadQos.Raise();

                    if (raised)
                    {
                        DrawWaitCounters.NoteRaised();
                    }

                    try
                    {
                        item.Execute(workerIndex);
                    }
                    finally
                    {
                        if (raised)
                        {
                            CompileThreadQos.Restore();
                        }
                    }
'''

SC_FIELDS_OLD = '''        private HashTableSlim<PipelineUid, Task> _graphicsPipelineBackgroundQueue;
'''
SC_FIELDS_NEW = '''        private HashTableSlim<PipelineUid, Task> _graphicsPipelineBackgroundQueue;
        // RewindBox (adapt_draw_wait_priority): the scheduler's task behind each queued compile's wrapper (same lifetime, under
        // _pipelineCacheLock), and the warm-up's wrapper registered for the initial key.
        private HashTableSlim<PipelineUid, Task> _graphicsPipelineScheduledCompiles;
        private Task _initialGraphicsWarmUpTask;
        [ThreadStatic]
        private static Task _lastScheduledPipelineCompile;
'''

SC_REGISTER_OLD = '''                    PipelineUid key = GetInitialGraphicsPipelineKey();

                    _graphicsPipelineBackgroundQueue ??= new();

                    if (!_graphicsPipelineBackgroundQueue.TryGetValue(ref key, out _))
                    {
                        _graphicsPipelineBackgroundQueue.Add(ref key, task);
                    }
'''
SC_REGISTER_NEW = '''                    PipelineUid key = GetInitialGraphicsPipelineKey();

                    _graphicsPipelineBackgroundQueue ??= new();

                    if (!_graphicsPipelineBackgroundQueue.TryGetValue(ref key, out _))
                    {
                        _graphicsPipelineBackgroundQueue.Add(ref key, task);
                        _initialGraphicsWarmUpTask = task; // RewindBox (adapt_draw_wait_priority)
                    }
'''

SC_RUN_OLD = '''        private Task RunBackgroundPipelineCompile(Action<PipelineCache> compileAction, bool highPriority, bool demanded = false,
            bool prebuild = false, bool preferWarmup = false)
        {
            return _gd.BackgroundCompilationScheduler.SchedulePipelineCompile(compileAction, highPriority, demanded, prebuild, preferWarmup);
        }
'''
SC_RUN_NEW = '''        private Task RunBackgroundPipelineCompile(Action<PipelineCache> compileAction, bool highPriority, bool demanded = false,
            bool prebuild = false, bool preferWarmup = false)
        {
            // RewindBox (adapt_draw_wait_priority): the scheduler's task, read back by the caller of an async wrapper on the
            // same thread (the wrapper schedules synchronously before its first await).
            return _lastScheduledPipelineCompile =
                _gd.BackgroundCompilationScheduler.SchedulePipelineCompile(compileAction, highPriority, demanded, prebuild, preferWarmup);
        }

        // RewindBox (adapt_draw_wait_priority): the scheduler's task behind the wrapper a draw found for `key` (the task itself
        // for a replay; null while a warm-up's shader modules still compile).
        private Task ResolveScheduledCompile(ref PipelineUid key, Task task)
        {
            if (!DrawWaitPolicy.Enabled || task == null)
            {
                return null;
            }

            lock (_pipelineCacheLock)
            {
                if (_graphicsPipelineScheduledCompiles != null &&
                    _graphicsPipelineScheduledCompiles.TryGetValue(ref key, out Task scheduled) &&
                    scheduled != null)
                {
                    return scheduled;
                }

                if (ReferenceEquals(task, _initialGraphicsWarmUpTask))
                {
                    return Volatile.Read(ref _initialPipelineCompileTask);
                }
            }

            return task;
        }
'''

SC_QUEUE_OLD = '''                task = CompileQueuedGraphicsPipeline(state.Clone(), renderPass, key, colorSlots);
                (_graphicsPipelineBackgroundQueue ??= new()).Add(ref key, task);
'''
SC_QUEUE_NEW = '''                _lastScheduledPipelineCompile = null; // RewindBox (adapt_draw_wait_priority)
                task = CompileQueuedGraphicsPipeline(state.Clone(), renderPass, key, colorSlots);
                (_graphicsPipelineBackgroundQueue ??= new()).Add(ref key, task);

                // RewindBox (adapt_draw_wait_priority): its scheduler task, while the wrapper is queued (a compile that ended at
                // once has removed its entries already).
                if (DrawWaitPolicy.Enabled && _lastScheduledPipelineCompile != null && !task.IsCompleted)
                {
                    _graphicsPipelineScheduledCompiles ??= new();
                    _graphicsPipelineScheduledCompiles.Remove(ref key);
                    _graphicsPipelineScheduledCompiles.Add(ref key, _lastScheduledPipelineCompile);
                }

                _lastScheduledPipelineCompile = null;
'''

SC_FINALLY_OLD = '''                lock (_pipelineCacheLock)
                {
                    _graphicsPipelineBackgroundQueue?.Remove(ref key);
                    _queuedForRecord?.Remove(ref key); // RewindBox (adapt_queued_variant_record)
                }
'''
SC_FINALLY_NEW = '''                lock (_pipelineCacheLock)
                {
                    _graphicsPipelineBackgroundQueue?.Remove(ref key);
                    _queuedForRecord?.Remove(ref key); // RewindBox (adapt_queued_variant_record)
                    _graphicsPipelineScheduledCompiles?.Remove(ref key); // RewindBox (adapt_draw_wait_priority)
                }
'''

SC_WAIT_OLD = '''            if (task != null && !task.IsCompleted)
            {
                PromoteBackgroundCompilation();
                _gd.BackgroundCompilationScheduler.PromotePipelineCompile(task); // RewindBox (adapt_pipeline_variant_replay)

                try
                {
                    // RewindBox (adapt_draw_wait_lanes): a draw's wait (every caller's: no bound) creates the programs
                    // queued behind it and lets the demand thread start the next compile.
                    if (timeoutMs == Timeout.Infinite)
                    {
                        _gd.BackgroundCompilationScheduler.WaitForPipelineAtDraw(task);
                    }
'''
SC_WAIT_NEW = '''            if (task != null && !task.IsCompleted)
            {
                PromoteBackgroundCompilation();
                _gd.BackgroundCompilationScheduler.PromotePipelineCompile(task); // RewindBox (adapt_pipeline_variant_replay)

                // RewindBox (adapt_draw_wait_priority): the compile behind a wrapper, promoted and moved first by the wait.
                Task head = ResolveScheduledCompile(ref key, task);

                if (head != null && !ReferenceEquals(head, task))
                {
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompile(head);
                }

                try
                {
                    // RewindBox (adapt_draw_wait_lanes): a draw's wait (every caller's: no bound) creates the programs
                    // queued behind it and lets the demand thread start the next compile.
                    if (timeoutMs == Timeout.Infinite)
                    {
                        _gd.BackgroundCompilationScheduler.WaitForPipelineAtDraw(task, head);
                    }
'''

LIBRARY_OLD = '''            Ryujinx.Graphics.Vulkan.EncodingPolicy.ExtendedDynamicState = EmbeddedGraphics.ExtendedDynamicState && hogwarts;
'''
LIBRARY_NEW = '''            Ryujinx.Graphics.Vulkan.EncodingPolicy.ExtendedDynamicState = EmbeddedGraphics.ExtendedDynamicState && hogwarts;
            // RewindBox (adapt_draw_wait_priority): the compile a draw waits for runs next, alone, at user-interactive QoS
            // ("drawWaitPriority", on by default for this title).
            Ryujinx.Graphics.Vulkan.DrawWaitPolicy.Enabled = EmbeddedGraphics.DrawWaitPriority && hogwarts;
'''

PAIRS = (
    (SCHEDULER, COUNTERS_OLD, COUNTERS_NEW),
    (SCHEDULER, COUNTERS_TEXT_OLD, COUNTERS_TEXT_NEW),
    (SCHEDULER, QOS_OLD, QOS_NEW),
    (SCHEDULER, WAIT_OLD, WAIT_NEW),
    (SCHEDULER, WAIT_BEGIN_OLD, WAIT_BEGIN_NEW),
    (SCHEDULER, FIELDS_OLD, FIELDS_NEW),
    (SCHEDULER, BEGIN_OLD, BEGIN_NEW),
    (SCHEDULER, END_OLD, END_NEW),
    (SCHEDULER, TAKE_OLD, TAKE_NEW),
    (SCHEDULER, AHEAD_OLD, AHEAD_NEW),
    (SCHEDULER, EXECUTE_OLD, EXECUTE_NEW),
    (SHADERS, SC_FIELDS_OLD, SC_FIELDS_NEW),
    (SHADERS, SC_REGISTER_OLD, SC_REGISTER_NEW),
    (SHADERS, SC_RUN_OLD, SC_RUN_NEW),
    (SHADERS, SC_QUEUE_OLD, SC_QUEUE_NEW),
    (SHADERS, SC_FINALLY_OLD, SC_FINALLY_NEW),
    (SHADERS, SC_WAIT_OLD, SC_WAIT_NEW),
    (LIBRARY, LIBRARY_OLD, LIBRARY_NEW),
)


def apply(source):
    paths = {name: source / name for name in BASELINE}
    for name, expected in BASELINE.items():  # empty when the adapter control reverses this adapter
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return list(paths.values())
