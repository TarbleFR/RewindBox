"""The syncpoint increment that follows a read-back into a buffer waits for that read-back (Hogwarts Legacy).

IPA 855 / Core 3821e2cd (source e335f9f1), Hogwarts Legacy (private journals, pid 1370; the same in IPA 854 pid 5211
and IPA 853 pid 4069). In open-world gameplay, every 5 s window of "Vulkan render stages": guest threads wait for a host
sync ("sync waits") 9 to 18 ms per presented frame in 855 (854: 7 to 22, 853: 4 to 17), and 0.4 to 0.9 command buffer
per frame is submitted for a waiting reader ("sync wait" submits: 27-90 per window); in the menus both are 0. The
symbolized hot profile of 855 (t=102 s, 300 samples 10 ms apart) finds the guest's <RenderThread_1> in
MultiFenceHolder.WaitForFencesImpl in 46-48 samples (16 % of the wall clock, about 7 ms per frame) and <RHIThread> in 15;
the stall snapshots give the chain: tracked guest read -> RegionHandle.Signal -> BufferModifiedRangeList.
WaitForAndFlushRanges -> SyncManager.Wait. The buffer is the destination of the game's 16-byte exposure read-back
(R32G32B32A32Float 1x1, once per frame: "DMA buffer read-back" 62-135 per window), which adapt_hogwarts_dma_copies
copies on the GPU and seals with a forced host sync.

Cause. On the console a fence placed after the copy signals once the GPU has executed it, and the game polls that fence
before it reads (Unreal's FRHIGPUTextureReadback: IsReady, then Lock, then the next copy). Here the increment is
published as soon as the GPU thread has processed it (or once the occlusion reports before it are complete), so the
poll succeeds while the host GPU still holds the frame's work, and the read then blocks for it: three times out of four
before the command buffer is even submitted (the "sync wait" submits).

Change (Hogwarts policy only: QueueSyncpointsBehindReports && SynchronizeOcclusionReports, and
GpuContext.QueueSyncpointsBehindReadBacks, which the Library sets from the launched title and the "readBackFences"
graphics option, true unless the configuration says false):
(a) DmaClass.TryReadBackIntoBuffer names the host sync that seals its copy (GpuContext.NoteBufferReadBack).
(b) The next syncpoint increment of the command stream (QueueSyncpointBehindReports, both increment sites) joins the
    FIFO with that host sync, unless the sync has already signaled (then nothing changes). Its submission is the one the
    queue already gives pending reports: forced, strict unless a strict sync was submitted less than 4 ms ago, and then
    within 4 ms (SubmitDeferredReports).
(c) ProcessQueuedSyncpoints publishes the head once its reports are complete and its read-back's sync has signaled,
    which IRenderer.IsSyncSignaled answers without waiting (asked at most every 0.1 ms); at QueuedSyncpointMaxAgeMs
    (50 ms) the increment is published as before this adapter and a reader waits as before. Every drain (GPU-side
    syncpoint wait, replaced report, retired channel, disposal) publishes without that wait, as before.
(d) IRenderer.IsSyncSignaled (true by default: no renderer delays anything unless it answers), ThreadedRenderer (the
    backend's answer, as GetCurrentSync), VulkanRenderer -> SyncManager.IsSignaled: the handle's state under
    Monitor.TryEnter (a reader waiting for it holds it: not known, false), false while it is not created or its command
    buffer not submitted, then MultiFenceHolder.IsSignaledNoWait / FenceHolder.IsSignaledNoWait, which take a reference
    and, where one wait at a time is allowed (MoltenVK), try the holder's lock instead of spinning for it.
(e) The host's own waiters keep their instant. Every increment of the command stream after the read-back is on the
    same counter, so it stays behind in the FIFO, the frame's presentation fence included; held for the read-back, the
    compositor would learn that a frame is ready only when the host GPU has finished it, later than today. So while
    the head waits for its read-back only, the increments the delivered queue would have published by now (reports
    complete, in order) are counted for the host's waiters at once, when they are queued or at the next pass
    (ReleaseQueuedSyncpointsToHost -> SynchronizationManager.HoldSyncpointIncrement), and the compositor asks as the
    host, in SurfaceFlinger.cs (AndroidFence itself is untouched; these are its only two uses there):
    PostFrameBuffer's frame fence registers RegisterHostCallbackOnSyncpoint (value plus held increments) and
    AcquireBuffer, which Window.Present calls on the GPU thread, waits with WaitOnSyncpointForHost (the delivered
    wait, 3 s then 1 s slices, on that view). Without the second, the GPU thread would wait at each presentation for
    increments that only it publishes. Guest waiters and syncpoint reads see an increment only when it is published
    (IncrementHeldSyncpoint, for every way out of the FIFO: published, aged, drained, released at disposal).
(f) Stand-down: 8 increments in a row published by age with their read-back still not signaled turn the wait off for
    30 s (one journal line each time), then it is tried again: a host that never answers costs 8 delays per 30 s at
    most, and a rough passage (world load, compilation) does not turn it off for the session.
(g) The queue's journal line names, before "oldest" (which still ends it), the increments queued behind a read-back:
    published once it completed (mean and longest delay), by age, drained, and the stand-downs. Unchanged when off.

Order and visibility: unchanged rules of the queue (adapt_queued_syncpoints, adapt_queued_3d_syncpoints): increments in
command order from the FIFO's head, every report before its increment, bounded age. An increment is only ever delayed,
by at most the age bound, and only while the host GPU has not executed a copy the guest asked for before it.

Expected on the device (same save and route, IPA 855 as reference): "sync waits" and "sync wait" submits per window
near 0 in gameplay; the queue's line shows the increments behind a read-back published once it completed with a delay
of the order of the frame's GPU time, "by age" rare, no stand-down; read-backs about every second frame when the host
is more than a frame behind. Refuted, and the adapter removed (or "readBackFences": false), if frames per window do not
rise while gpuFifoWait grows, if "by age" is frequent, or if the exposure visibly lags. Not measured on an iPhone.
Applied at the end of ORDER. Rollback: drop this adapter from prepare_embedded.py and ORDER. Fail closed on drift.
"""
import hashlib
from adapt_session import once

CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
DMA = 'src/Ryujinx.Graphics.Gpu/Engine/Dma/DmaClass.cs'
IRENDERER = 'src/Ryujinx.Graphics.GAL/IRenderer.cs'
THREADED = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs'
VULKAN = 'src/Ryujinx.Graphics.Vulkan/VulkanRenderer.cs'
SYNC = 'src/Ryujinx.Graphics.Vulkan/SyncManager.cs'
MULTI = 'src/Ryujinx.Graphics.Vulkan/MultiFenceHolder.cs'
FENCE = 'src/Ryujinx.Graphics.Vulkan/FenceHolder.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
MANAGER = 'src/Ryujinx.Graphics.Gpu/Synchronization/SynchronizationManager.cs'
SURFACE = 'src/Ryujinx.HLE/HOS/Services/SurfaceFlinger/SurfaceFlinger.cs'
BASELINE = {
    CONTEXT: '2c732d8b52eea1a836a78362293bf8421fa1407b820e5acd0d1f2e0d3361379c',
    DMA: 'aad588c48efa33612b3b75dbd283fdf73d8b6fe356a9fc636b611749c1724667',
    IRENDERER: 'd6c1355eeae0cd421788957ff298f4f9f1e31ce8d82cf61f30bb26905256192d',
    THREADED: 'cc9fc4fa94429459eff6f8f5e6f152095581bef0e97d8e00c005aed2467a44d3',
    VULKAN: '55ae806d5f2ff5edf51ac4a3de4d146bfee4c43c78650efbe4b5dfbfae0597c1',
    SYNC: '67086a58125c6bb21815a41e6461d07632cf8895aa18ac79180e87f30d2a46e0',
    MULTI: 'e4d075daa0ef0c329caffff9c7383aabd284095e4235ac2ac58bb469c62be10c',
    FENCE: 'c6c791a5cd137fa3db9ce0abab7ce36615eb695bf5a18ef5d1eec67168d7c96f',
    LIBRARY: 'c8a121d611088e287d976df52cd29f25b64b1f7fa65412f6182dbec271ad2c52',
    MANAGER: 'cc1e648c9611f537d5fb01a54ae88b895ea20f421cc072abd0a4eddfb1a6f955',
    SURFACE: '0f22da6f9b33d918828c937520ad06697fbb428ccb62ab81a17231b9741feb41',
}

# The queue's entry also names the host sync it waits for (NoHostSync: none).
FIELDS_OLD = '''        private readonly Queue<(uint Syncpoint, DeferredCounterReport[] Reports, long Timestamp)> _queuedSyncpoints = new();
'''
FIELDS_NEW = '''        private readonly Queue<(uint Syncpoint, DeferredCounterReport[] Reports, long Timestamp, ulong HostSync)> _queuedSyncpoints = new();
        // RewindBox (adapt_readback_fence_queue): the increment that follows a DMA read-back into a buffer is published once
        // the host GPU has executed that copy, as the console's fence signals, so the game's poll of the fence succeeds
        // when its read no longer waits. Set per session from the launched title (Hogwarts Legacy) and "readBackFences".
        public static bool QueueSyncpointsBehindReadBacks { get; set; }
        internal const ulong NoHostSync = ulong.MaxValue;
        internal const int ReadBackStandDownAfter = 8;
        internal static double ReadBackStandDownMs = 30_000; // then it is tried again
        internal const double ReadBackPollIntervalMs = 0.1;
        private ulong _readBackSync = NoHostSync; // sealed the latest read-back; taken by the next increment
        private ulong _readBackPolledSync = NoHostSync;
        private ulong _readBackCompletedSync = NoHostSync; // the latest sync the host answered signaled (it stays so)
        private long _readBackPollTimestamp;
        private int _readBackAgedInARow;
        private bool _readBackStoodDown;
        private long _readBackStoodDownAt, _readBackStandDowns;
        private long _syncpointsBehindReadBack, _readBackSyncpointsCompleted, _readBackSyncpointsByAge, _readBackSyncpointsDrained;
        private int _hostReleasedSyncpoints; // entries from the FIFO's head that the host's own waiters already count
        private double _readBackDelayMs, _longestReadBackDelayMs;

        // The host sync that seals a read-back into a buffer (DmaClass.TryReadBackIntoBuffer, GPU thread).
        internal void NoteBufferReadBack(ulong hostSync)
        {
            if (!QueueSyncpointsBehindReadBacks || !QueueSyncpointsBehindReports || !SynchronizeOcclusionReports) return;
            if (_readBackStoodDown)
            {
                if (System.Diagnostics.Stopwatch.GetElapsedTime(_readBackStoodDownAt).TotalMilliseconds < ReadBackStandDownMs) return;
                _readBackStoodDown = false;
                _readBackAgedInARow = 0;
            }
            _readBackSync = hostSync;
        }

        // Whether the read-back before a queued increment has completed, asked without waiting and, unless final, at
        // most every ReadBackPollIntervalMs for the same sync (the FIFO is processed after each GPFIFO entry).
        private bool ReadBackCompleted(ulong hostSync, bool final)
        {
            if (hostSync == NoHostSync || hostSync == _readBackCompletedSync) return true;
            long now = System.Diagnostics.Stopwatch.GetTimestamp();
            if (!final && hostSync == _readBackPolledSync &&
                System.Diagnostics.Stopwatch.GetElapsedTime(_readBackPollTimestamp, now).TotalMilliseconds < ReadBackPollIntervalMs)
            {
                return false;
            }
            _readBackPolledSync = hostSync;
            _readBackPollTimestamp = now;
            if (!Renderer.IsSyncSignaled(hostSync)) return false;
            _readBackCompletedSync = hostSync;
            return true;
        }

        // While the head waits for its read-back only, the increments the delivered queue would have published by now
        // (reports complete, in order) are counted for the host's own waiters at once: the compositor's frame fence
        // (AndroidFence.RegisterCallback) keeps its instant; the guest sees each increment when it is published.
        private void ReleaseQueuedSyncpointsToHost()
        {
            if (_hostReleasedSyncpoints == _queuedSyncpoints.Count) return;
            int index = 0;
            foreach (var entry in _queuedSyncpoints)
            {
                if (index++ < _hostReleasedSyncpoints) continue;
                if (!Array.TrueForAll(entry.Reports, static report => report.IsReady)) break;
                Synchronization.HoldSyncpointIncrement(entry.Syncpoint);
                _hostReleasedSyncpoints++;
            }
        }

        // The head's increment, which the host's waiters may have counted already.
        private void IncrementQueuedSyncpoint(uint syncpoint)
        {
            if (_hostReleasedSyncpoints > 0)
            {
                _hostReleasedSyncpoints--;
                Synchronization.IncrementHeldSyncpoint(syncpoint);
            }
            else
            {
                Synchronization.IncrementSyncpoint(syncpoint);
            }
        }

        // The queue's journal line names what waited for a read-back, before "oldest" (which still ends the line).
        private string ReadBackSummary() => !QueueSyncpointsBehindReadBacks ? "" :
            $"behind a read-back {_syncpointsBehindReadBack} (published once it completed {_readBackSyncpointsCompleted}, " +
            $"mean {(_readBackSyncpointsCompleted != 0 ? _readBackDelayMs / _readBackSyncpointsCompleted : 0):F1} ms, " +
            $"longest {_longestReadBackDelayMs:F1} ms; by age {_readBackSyncpointsByAge}, drained {_readBackSyncpointsDrained}" +
            $"; stood down {_readBackStandDowns}), ";

        private void NoteReadBackPublication(ulong hostSync, bool completed, double age)
        {
            if (hostSync == NoHostSync) return;
            if (completed)
            {
                _readBackSyncpointsCompleted++;
                _readBackDelayMs += age;
                _longestReadBackDelayMs = Math.Max(_longestReadBackDelayMs, age);
                _readBackAgedInARow = 0;
                return;
            }
            _readBackSyncpointsByAge++;
            if (++_readBackAgedInARow >= ReadBackStandDownAfter && !_readBackStoodDown)
            {
                // The host did not answer in time: the increments are published as before this adapter for a while.
                _readBackStoodDown = true;
                _readBackStoodDownAt = System.Diagnostics.Stopwatch.GetTimestamp();
                _readBackStandDowns++;
                _readBackSync = NoHostSync;
                Ryujinx.Common.Logging.Logger.Warning?.PrintMsg(Ryujinx.Common.Logging.LogClass.Gpu,
                    $"Syncpoints behind read-backs stood down for {ReadBackStandDownMs / 1000:F0} s: {ReadBackStandDownAfter} in a row " +
                    $"published by age, {_readBackStandDowns} time(s) (adapt_readback_fence_queue)");
            }
        }
'''

QUEUE_OLD = '''            if (!pending && _queuedSyncpoints.Count == 0) return false;
            if (pending)
            {
'''
QUEUE_NEW = '''            // RewindBox (adapt_readback_fence_queue): the read-back sealed before this increment, unless it has completed.
            ulong hostSync = _readBackSync;
            _readBackSync = NoHostSync;
            if (hostSync != NoHostSync && Renderer.IsSyncSignaled(hostSync)) hostSync = NoHostSync;
            bool readBack = hostSync != NoHostSync;
            if (!pending && !readBack && _queuedSyncpoints.Count == 0) return false;
            if (pending || readBack)
            {
'''

ENQUEUE_OLD = '''            _queuedSyncpoints.Enqueue((syncpoint, multipleBatches?.ToArray() ?? reports,
                System.Diagnostics.Stopwatch.GetTimestamp()));
            _syncpointsQueued++;
'''
ENQUEUE_NEW = '''            _queuedSyncpoints.Enqueue((syncpoint, multipleBatches?.ToArray() ?? reports,
                System.Diagnostics.Stopwatch.GetTimestamp(), hostSync));
            _syncpointsQueued++;
            if (readBack) _syncpointsBehindReadBack++;
            // The host's waiters count it now if the delivered queue would have published it now.
            if (readBack || _hostReleasedSyncpoints != 0) ReleaseQueuedSyncpointsToHost();
'''

PROCESS_OLD = '''                bool ready = Array.TrueForAll(head.Reports, static report => report.IsReady);
                if (!ready && age < QueuedSyncpointMaxAgeMs) return;
                if (!ready) AwaitQueuedSubmissions(ref submitted);
                PublishAndIncrement(head, age);
                _queuedSyncpoints.Dequeue();
                if (ready) _syncpointsReady++; else _syncpointsByAge++;
'''
PROCESS_NEW = '''                bool ready = Array.TrueForAll(head.Reports, static report => report.IsReady);
                // RewindBox (adapt_readback_fence_queue): and the read-back before it has completed on the host GPU, asked
                // without waiting. At the age bound it is published as before this adapter (a reader then waits for it).
                bool completed = ReadBackCompleted(head.HostSync, final: age >= QueuedSyncpointMaxAgeMs);
                if (!(ready && completed) && age < QueuedSyncpointMaxAgeMs)
                {
                    if (ready) ReleaseQueuedSyncpointsToHost();
                    return;
                }
                if (!ready) AwaitQueuedSubmissions(ref submitted);
                PublishAndIncrement(head, age);
                _queuedSyncpoints.Dequeue();
                if (ready) _syncpointsReady++; else _syncpointsByAge++;
                NoteReadBackPublication(head.HostSync, completed, age);
'''

DRAIN_OLD = '''                _queuedSyncpoints.Dequeue();
                if (byIncrement) _syncpointsByIncrement++; else _syncpointsByWait++;
'''
DRAIN_NEW = '''                _queuedSyncpoints.Dequeue();
                if (byIncrement) _syncpointsByIncrement++; else _syncpointsByWait++;
                if (head.HostSync != NoHostSync) _readBackSyncpointsDrained++; // RewindBox (adapt_readback_fence_queue)
'''

PUBLISH_OLD = '''        private void PublishAndIncrement((uint Syncpoint, DeferredCounterReport[] Reports, long Timestamp) entry, double age)
'''
PUBLISH_NEW = '''        private void PublishAndIncrement((uint Syncpoint, DeferredCounterReport[] Reports, long Timestamp, ulong HostSync) entry, double age)
'''

INCREMENT_OLD = '''            foreach (var report in entry.Reports) report.Flush();
            Synchronization.IncrementSyncpoint(entry.Syncpoint);
'''
INCREMENT_NEW = '''            foreach (var report in entry.Reports) report.Flush();
            IncrementQueuedSyncpoint(entry.Syncpoint); // RewindBox (adapt_readback_fence_queue)
'''

RELEASE_OLD = '''                foreach (var report in entry.Reports) report.Invalid = true;
                Synchronization.IncrementSyncpoint(entry.Syncpoint);
'''
RELEASE_NEW = '''                foreach (var report in entry.Reports) report.Invalid = true;
                IncrementQueuedSyncpoint(entry.Syncpoint); // RewindBox (adapt_readback_fence_queue)
'''

LOG_OLD = '''            $"deepest {_deepestSyncpointQueue}, " +
            $"oldest {_oldestQueuedSyncpointMs:F1} ms");
'''
LOG_NEW = '''            $"deepest {_deepestSyncpointQueue}, " + ReadBackSummary() +
            $"oldest {_oldestQueuedSyncpointMs:F1} ms");
'''

DMA_OLD = '''
            _context.CreateHostSyncIfNeeded(Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Force);
            _gpuReadBacks++;
            _bufferReadBacks++;
'''
DMA_NEW = '''
            // RewindBox (adapt_readback_fence_queue): the sync created here seals the copy; the next syncpoint increment
            // of the command stream waits for it (GpuContext.NoteBufferReadBack).
            ulong readBackSync = _context.SyncNumber;
            _context.CreateHostSyncIfNeeded(Ryujinx.Graphics.Gpu.Synchronization.HostSyncFlags.Force);
            if (_context.SyncNumber != readBackSync)
            {
                _context.NoteBufferReadBack(readBackSync);
            }
            _gpuReadBacks++;
            _bufferReadBacks++;
'''

IRENDERER_OLD = '''        ulong GetCurrentSync();
        HardwareInfo GetHardwareInfo();
'''
IRENDERER_NEW = '''        ulong GetCurrentSync();

        /// <summary>
        /// RewindBox (adapt_readback_fence_queue): whether the host sync has signaled, answered without waiting: false
        /// while it is not known (not created yet, not submitted, or held by a waiting reader). True for a renderer that
        /// cannot tell, so nothing is ever delayed for it.
        /// </summary>
        bool IsSyncSignaled(ulong id) => true;
        HardwareInfo GetHardwareInfo();
'''

THREADED_OLD = '''        public ulong GetCurrentSync()
        {
            return _baseRenderer.GetCurrentSync();
        }
'''
THREADED_NEW = '''        public ulong GetCurrentSync()
        {
            return _baseRenderer.GetCurrentSync();
        }

        // RewindBox (adapt_readback_fence_queue): the backend's answer, as GetCurrentSync; a sync whose CreateSync command
        // the backend thread has not run yet is not known to it, so not signaled.
        public bool IsSyncSignaled(ulong id)
        {
            return _baseRenderer.IsSyncSignaled(id);
        }
'''

VULKAN_OLD = '''        public ulong GetCurrentSync()
        {
            return SyncManager.GetCurrent();
        }
'''
VULKAN_NEW = '''        public ulong GetCurrentSync()
        {
            return SyncManager.GetCurrent();
        }

        public bool IsSyncSignaled(ulong id) // RewindBox (adapt_readback_fence_queue)
        {
            return SyncManager.IsSignaled(id);
        }
'''

SYNC_OLD = '''        public void Wait(ulong id)
        {
            SyncHandle result = null;
'''
SYNC_NEW = '''        // RewindBox (adapt_readback_fence_queue): whether the sync has signaled, without waiting for a fence, for a
        // waiting reader's hold on the handle (Wait keeps it for its whole wait) nor for a fence holder's lock. False
        // while that is not known: not created yet, its command buffer not submitted, or held.
        public bool IsSignaled(ulong id)
        {
            SyncHandle handle;

            lock (_handles)
            {
                if ((long)(_firstHandle - id) > 0)
                {
                    return true; // Signalled and deleted.
                }

                if (!_handlesById.TryGetValue(id, out handle))
                {
                    return false;
                }
            }

            if (!System.Threading.Monitor.TryEnter(handle))
            {
                return false;
            }

            try
            {
                if (handle.Waitable == null || handle.Signalled)
                {
                    return true;
                }

                if (handle.NeedsFlush(System.Threading.Volatile.Read(ref _flushId)) || !handle.Waitable.IsSignaledNoWait())
                {
                    return false;
                }

                handle.Signalled = true;

                return true;
            }
            finally
            {
                System.Threading.Monitor.Exit(handle);
            }
        }

        public void Wait(ulong id)
        {
            SyncHandle result = null;
'''

MULTI_OLD = '''        /// <summary>
        /// Gets fences to wait for.
        /// </summary>
'''
MULTI_NEW = '''        /// <summary>
        /// RewindBox (adapt_readback_fence_queue): whether every fence of the holder has signaled, never waiting for a
        /// fence nor for a holder that a waiter has taken (then false). The caller keeps the fence array from its pool
        /// (SyncManager: the handle's monitor).
        /// </summary>
        public bool IsSignaledNoWait()
        {
            for (int i = 0; i < Fences.Length; i++)
            {
                FenceHolder fence = Fences[i];

                if (fence != null && !fence.IsSignaledNoWait())
                {
                    return false;
                }
            }

            return true;
        }

        /// <summary>
        /// Gets fences to wait for.
        /// </summary>
'''

FENCE_OLD = '''        // RewindBox (adapt_fence_status): the fence's state, as a zero-timeout vkWaitForFences answers it, without the
'''
FENCE_NEW = '''        // RewindBox (adapt_readback_fence_queue): the fence's state from any thread, never waiting. A reference keeps the
        // fence while it is read (none left: its command buffer was consumed, so it has signaled). Where one wait at a
        // time is allowed (MoltenVK) the lock is tried, not spun for: a fence a waiter holds answers not signaled, as
        // IsSignaled does.
        internal bool IsSignaledNoWait()
        {
            if (Volatile.Read(ref _knownSignaled) != 0)
            {
                return true;
            }

            int lastValue;

            do
            {
                lastValue = _referenceCount;

                if (lastValue == 0)
                {
                    return true;
                }
            }
            while (Interlocked.CompareExchange(ref _referenceCount, lastValue + 1, lastValue) != lastValue);

            try
            {
                if (!_concurrentWaitUnsupported)
                {
                    return ReadStatusLocked();
                }

                if (!TryAcquireLock())
                {
                    return false;
                }

                try
                {
                    return ReadStatusLocked();
                }
                finally
                {
                    ReleaseLock();
                }
            }
            finally
            {
                Put();
            }
        }

        // RewindBox (adapt_fence_status): the fence's state, as a zero-timeout vkWaitForFences answers it, without the
'''

FIELDS_MANAGER_OLD = '''        /// <summary>
        /// Array containing all hardware syncpoints.
        /// </summary>
        private readonly Syncpoint[] _syncpoints;
'''
FIELDS_MANAGER_NEW = '''        /// <summary>
        /// Array containing all hardware syncpoints.
        /// </summary>
        private readonly Syncpoint[] _syncpoints;

        // RewindBox (adapt_readback_fence_queue): increments of the command stream that the GPU thread holds only until the
        // host GPU has executed a read-back (GpuContext's FIFO). The guest sees each once it is published (the syncpoint's
        // value); the host's own waiters (the compositor's frame fence) count them at once, as before that adapter.
        private readonly object _hostGate = new();
        private readonly int[] _heldIncrements = new int[MaxHardwareSyncpoints];
        private readonly System.Collections.Generic.List<SyncpointWaiterHandle>[] _hostWaiters =
            new System.Collections.Generic.List<SyncpointWaiterHandle>[MaxHardwareSyncpoints];
        private int _hostWaiterCount; // under the gate (diagnostics: the waiters still registered)
'''

INCREMENT_MANAGER_OLD = '''            return _syncpoints[id].Increment();
'''
INCREMENT_MANAGER_NEW = '''            uint value = _syncpoints[id].Increment();

            CallHostWaiters(id); // RewindBox (adapt_readback_fence_queue)

            return value;
'''

MANAGER_OLD = '''        /// <summary>
        /// Unregister a callback on a given syncpoint.
        /// </summary>
'''
MANAGER_NEW = '''        /// <summary>
        /// RewindBox (adapt_readback_fence_queue): a callback of the host itself (the compositor's frame fence), which also
        /// counts the increments the GPU thread holds until a read-back completes; the guest's callbacks do not.
        /// Called once the threshold is reached (at once, null handle, when it already is) and then unregistered.
        /// </summary>
        public SyncpointWaiterHandle RegisterHostCallbackOnSyncpoint(uint id, uint threshold, Action<SyncpointWaiterHandle> callback)
        {
            ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(id, (uint)MaxHardwareSyncpoints);

            lock (_hostGate)
            {
                if (_syncpoints[id].Value + (uint)_heldIncrements[id] < threshold)
                {
                    SyncpointWaiterHandle waiterInformation = new()
                    {
                        Threshold = threshold,
                        Callback = callback,
                    };

                    (_hostWaiters[id] ??= new()).Add(waiterInformation);
                    _hostWaiterCount++;

                    return waiterInformation;
                }
            }

            callback(null);

            return null;
        }

        // RewindBox (adapt_readback_fence_queue): GpuContext's FIFO, GPU thread (ids already taken by IncrementSyncpoint).
        // One more increment is held: the host waiters it satisfies are called.
        internal void HoldSyncpointIncrement(uint id)
        {
            lock (_hostGate)
            {
                _heldIncrements[id]++;
            }

            CallHostWaiters(id);
        }

        // Publishes one held increment: the guest's waiters see it now, the host's counted it when it was held.
        internal uint IncrementHeldSyncpoint(uint id)
        {
            lock (_hostGate)
            {
                _heldIncrements[id]--;
            }

            return IncrementSyncpoint(id);
        }

        // The host waiters of a syncpoint whose threshold its value and its held increments reach, called outside the gate.
        // Always under the gate (an uncontended lock per increment, as Syncpoint.Increment takes its own): a registration
        // reads the value under it, so it either sees this increment or is seen by this pass; an unlocked early-out on
        // the waiter count could lose that waiter until the syncpoint's next increment.
        private void CallHostWaiters(uint id)
        {
            System.Collections.Generic.List<SyncpointWaiterHandle> expired = null;

            lock (_hostGate)
            {
                System.Collections.Generic.List<SyncpointWaiterHandle> waiters = _hostWaiters[id];

                if (waiters == null || waiters.Count == 0)
                {
                    return;
                }

                uint visible = _syncpoints[id].Value + (uint)_heldIncrements[id];

                for (int i = waiters.Count - 1; i >= 0; i--)
                {
                    if (visible >= waiters[i].Threshold)
                    {
                        (expired ??= new()).Add(waiters[i]);
                        waiters.RemoveAt(i);
                        _hostWaiterCount--;
                    }
                }
            }

            if (expired != null)
            {
                for (int i = expired.Count - 1; i >= 0; i--)
                {
                    expired[i].Callback(expired[i]);
                }
            }
        }

        /// <summary>
        /// Unregister a callback on a given syncpoint.
        /// </summary>
'''

UNREGISTER_OLD = '''            _syncpoints[id].UnregisterCallback(waiterInformation);
'''
UNREGISTER_NEW = '''            _syncpoints[id].UnregisterCallback(waiterInformation);

            // RewindBox (adapt_readback_fence_queue): a host callback is in the manager's own list.
            if (waiterInformation != null)
            {
                lock (_hostGate)
                {
                    if (_hostWaiters[id] != null && _hostWaiters[id].Remove(waiterInformation))
                    {
                        _hostWaiterCount--;
                    }
                }
            }
'''

WAIT_OLD = '''        /// <inheritdoc/>
        public bool WaitOnSyncpoint(uint id, uint threshold, TimeSpan timeout)
        {
            ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(id, (uint)MaxHardwareSyncpoints);

            // TODO: Remove this when GPU channel scheduling will be implemented.
'''
WAIT_NEW = '''        /// <inheritdoc/>
        public bool WaitOnSyncpoint(uint id, uint threshold, TimeSpan timeout)
        {
            return WaitOnSyncpoint(id, threshold, timeout, host: false);
        }

        /// <summary>
        /// RewindBox (adapt_readback_fence_queue): the same wait for the host itself (the compositor acquiring a frame), which
        /// also counts the increments held until a read-back completes. The GPU thread presents inside it: waiting there
        /// for the guest's view would wait for what only that thread publishes.
        /// </summary>
        public bool WaitOnSyncpointForHost(uint id, uint threshold, TimeSpan timeout)
        {
            return WaitOnSyncpoint(id, threshold, timeout, host: true);
        }

        private bool WaitOnSyncpoint(uint id, uint threshold, TimeSpan timeout, bool host)
        {
            ArgumentOutOfRangeException.ThrowIfGreaterThanOrEqual(id, (uint)MaxHardwareSyncpoints);

            // TODO: Remove this when GPU channel scheduling will be implemented.
'''

WAITER_OLD = '''            SyncpointWaiterHandle info = _syncpoints[id].RegisterCallback(threshold, _ => waitEvent.Set());
'''
WAITER_NEW = '''            SyncpointWaiterHandle info = host
                ? RegisterHostCallbackOnSyncpoint(id, threshold, _ => waitEvent.Set())
                : _syncpoints[id].RegisterCallback(threshold, _ => waitEvent.Set());
'''

# The wait's two withdrawals go through the manager, which knows both lists.
WITHDRAW_LOAD_OLD = '''            if (duringShaderLoad && !WaitWhileShaderCacheLoads(id, threshold, waitEvent))
            {
                _syncpoints[id].UnregisterCallback(info);
'''
WITHDRAW_LOAD_NEW = '''            if (duringShaderLoad && !WaitWhileShaderCacheLoads(id, threshold, waitEvent))
            {
                UnregisterCallback(id, info);
'''

WITHDRAW_TIMEOUT_OLD = '''took more than {timeout.TotalMilliseconds}ms, resuming execution...");

                _syncpoints[id].UnregisterCallback(info);
'''
WITHDRAW_TIMEOUT_NEW = '''took more than {timeout.TotalMilliseconds}ms, resuming execution...");

                UnregisterCallback(id, info);
'''

FRAME_FENCE_OLD = '''                    item.Fence.RegisterCallback(_device.Gpu, (x) =>
                    {
                        _device.Gpu.Window.SignalFrameReady();
                        _device.Gpu.GPFifo.Interrupt();
                    });
'''
FRAME_FENCE_NEW = '''                    // RewindBox (adapt_readback_fence_queue): AndroidFence.RegisterCallback as the host: the compositor also
                    // counts the increments the GPU thread holds for a read-back, so a frame is ready when it was before.
                    Ryujinx.HLE.HOS.Services.Nv.Types.NvFence frameFence = item.Fence.NvFences[item.Fence.FenceCount - 1];
                    Action<Ryujinx.Graphics.Gpu.Synchronization.SyncpointWaiterHandle> frameReady = (x) =>
                    {
                        _device.Gpu.Window.SignalFrameReady();
                        _device.Gpu.GPFifo.Interrupt();
                    };

                    if (frameFence.IsValid())
                    {
                        _device.Gpu.Synchronization.RegisterHostCallbackOnSyncpoint(frameFence.Id, frameFence.Value, frameReady);
                    }
                    else
                    {
                        frameReady(null);
                    }
'''

ACQUIRE_OLD = '''        private void AcquireBuffer(TextureCallbackInformation information)
        {
            information.Item.Fence.WaitForever(_device.Gpu);
        }
'''
ACQUIRE_NEW = '''        private void AcquireBuffer(TextureCallbackInformation information)
        {
            // RewindBox (adapt_readback_fence_queue): AndroidFence.WaitForever as the host. Window.Present calls this on the
            // GPU thread: waiting for the guest's view would wait for increments that only that thread publishes.
            if (WaitFrameFence(information.Item, TimeSpan.FromMilliseconds(3000)))
            {
                Logger.Error?.Print(LogClass.SurfaceFlinger, "Android fence didn't signal in 3000 ms");
                WaitFrameFence(information.Item, Timeout.InfiniteTimeSpan);
            }
        }

        // AndroidFence.Wait on the host's view: true when a fence was not reached in time.
        private bool WaitFrameFence(BufferItem item, TimeSpan timeout)
        {
            for (int i = 0; i < item.Fence.FenceCount; i++)
            {
                Ryujinx.HLE.HOS.Services.Nv.Types.NvFence fence = item.Fence.NvFences[i];

                if (fence.IsValid() && _device.Gpu.Synchronization.WaitOnSyncpointForHost(fence.Id, fence.Value, timeout))
                {
                    return true;
                }
            }

            return false;
        }
'''

LIBRARY_OLD = '''            Ryujinx.Graphics.Gpu.GpuContext.QueueSyncpointsBehindReports = hogwarts;
'''
LIBRARY_NEW = '''            Ryujinx.Graphics.Gpu.GpuContext.QueueSyncpointsBehindReports = hogwarts;
            // RewindBox (adapt_readback_fence_queue): and behind the read-back into a buffer that precedes them
            // ("readBackFences", true unless the configuration says false).
            Ryujinx.Graphics.Gpu.GpuContext.QueueSyncpointsBehindReadBacks = hogwarts && EmbeddedGraphics.ReadBackFences;
'''

PAIRS = ((CONTEXT, FIELDS_OLD, FIELDS_NEW), (CONTEXT, QUEUE_OLD, QUEUE_NEW), (CONTEXT, ENQUEUE_OLD, ENQUEUE_NEW),
         (CONTEXT, PROCESS_OLD, PROCESS_NEW), (CONTEXT, DRAIN_OLD, DRAIN_NEW), (CONTEXT, PUBLISH_OLD, PUBLISH_NEW),
         (CONTEXT, INCREMENT_OLD, INCREMENT_NEW), (CONTEXT, RELEASE_OLD, RELEASE_NEW),
         (CONTEXT, LOG_OLD, LOG_NEW), (DMA, DMA_OLD, DMA_NEW), (IRENDERER, IRENDERER_OLD, IRENDERER_NEW),
         (THREADED, THREADED_OLD, THREADED_NEW), (VULKAN, VULKAN_OLD, VULKAN_NEW), (SYNC, SYNC_OLD, SYNC_NEW),
         (MULTI, MULTI_OLD, MULTI_NEW), (FENCE, FENCE_OLD, FENCE_NEW), (LIBRARY, LIBRARY_OLD, LIBRARY_NEW),
         (MANAGER, FIELDS_MANAGER_OLD, FIELDS_MANAGER_NEW), (MANAGER, INCREMENT_MANAGER_OLD, INCREMENT_MANAGER_NEW),
         (MANAGER, UNREGISTER_OLD, UNREGISTER_NEW), (MANAGER, MANAGER_OLD, MANAGER_NEW), (MANAGER, WAIT_OLD, WAIT_NEW),
         (MANAGER, WAITER_OLD, WAITER_NEW), (MANAGER, WITHDRAW_LOAD_OLD, WITHDRAW_LOAD_NEW),
         (MANAGER, WITHDRAW_TIMEOUT_OLD, WITHDRAW_TIMEOUT_NEW), (SURFACE, FRAME_FENCE_OLD, FRAME_FENCE_NEW),
         (SURFACE, ACQUIRE_OLD, ACQUIRE_NEW))


def apply(source):
    paths = {name: source / name for name in BASELINE}
    for name, expected in BASELINE.items():  # empty when the adapter control reverses this adapter
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return list(paths.values())
