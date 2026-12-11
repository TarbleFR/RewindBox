"""MeloNX Lot 49 (IPA 915 / Lot 48 Segment 22 physical Deep Optimization, Hogwarts Legacy 0100F7E00C70E000):

- Preserve Lot 47/48 verified visual rendering, NanScrubCodeGenVersionStep (0x0002_0000), StrictSyncPacer, and
  shader/Metal caches untouched (zero cache invalidation, zero compaction under gameplay pressure).
- Axis F1 (P0 Freezes — PipelineCacheManager.cs, BackgroundCompilationScheduler.cs, ShaderCollection.cs,
  PipelineBase.cs):
  * PipelineCacheManager: offload CheckpointMainIfDue() off compile workers (QueueCheckpointMainIfDue via ThreadPool)
    so Vulkan Pipeline Demand Compile never blocks on a 240 MiB mmap write (1,579 ms stall + VM storm observed in
    Segment 22 C79/S186/C84). Keep pause/close persistence and 5-7 ms worker sidecars intact while gating active-play
    rewrites of > 128 MiB caches (especially under <= 12% device RAM).
  * PipelineBase + ShaderCollection + BackgroundCompilationScheduler: keep Vulkan Pipeline Demand Compile and
    _demandQueue strictly reserved for blocking DispatchCompute and critical-target Draw (requiresCompletePipeline /
    waitForBackgroundGraphicsPipeline). Skippable graphics draws promote/queue to _highPriorityQueue via
    PromoteBackgroundCompilationToHighPriority / PromotePipelineCompileToHighPriority instead of hijacking _demandQueue
    (35 raised worker compiles + 21/25 awaited compiles moved first observed in Segment 22).
  * BackgroundCompilationScheduler + ShaderCollection: route journal-confirmed initial graphics warm-up promotions to
    _lowPriorityQueue PreferWarmup instead of dumping 172 items unbounded into _prebuildQueue (eliminating the
    104,778 ms replay queue wait), and balance PrebuildBurst 8 -> 2 so proven-slow blocking _cachedSlowComputeWarmup
    shaders (15,065 ms compute freezes in Segment 22) drain alongside true replays.
- Axis M1 (P0 Memory Pressure — BufferCache.cs, TextureBindingsArrayCache.cs, ParallelDiskCacheLoader.cs):
  * BufferCache: extend tight-RAM EvictCold age curve to 9-10% device RAM (<=5%: 15 s, <=8%: 20 s, <=10%: 30 s, else
    60 s) and lower the strictly-cold Trim floor to _maxCachedBufferBytes / 16 under device <= 10% (never evicting
    active buffers).
  * TextureBindingsArrayCache: tighten buffer-backed bindless LRU under device <= 10% (512 entries / 40,000 touches
    vs 1,024 / 120,000 when unconstrained) so departed-zone material arrays release bindless texture memberships.
  * ParallelDiskCacheLoader: reduce boot Vulkan validation window (64 -> 24, cushion 16 -> 8) and load-scoped
    HostCodePool retention (32 -> 8 per bucket) to curb the 256 MiB / 184 MiB-free boot LOH fragmentation at source.
- Axis C1 (Steady-state CPU submits — AutoFlushCounter.cs):
  * Raise voluntary paced auto-flush timers under SubmitPacing.Paced (_pacedFramebufferFlushTimer 6 -> 10 ms,
    _pacedDrawFlushTimer 12 -> 16 ms) while leaving StrictSyncPacer and real SyncManager waits untouched.

No physical iPhone visual, FPS, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path


PCM = 'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs'
BCS = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'
SC = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
PB = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
AFC = 'src/Ryujinx.Graphics.Vulkan/AutoFlushCounter.cs'
BC = 'src/Ryujinx.Graphics.Gpu/Memory/BufferCache.cs'
TBAC = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
PDCL = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs'

BASELINE = {
    PCM: '6c7d68ec68e9fbd23e290cf99de1c8a5560be8870998e0ce7f85a78b693fe18c',
    BCS: 'f3b73742e07122eb792259fecac6314933b33aa6f996fc2cdb1f4fc73c73bf57',
    SC: 'c826059e6b8c16442e07a83bea777c8a432867250b8c6cdb908a222a1bf05623',
    PB: 'af9ef12e786330e4b342e6812b53a4a5912b10cb5d41ea6c1cf7f8dce081fa9b',
    AFC: '86a709e7088049baa819ceddffd605489cfd9b5a983a1b75a862f40501fdbf2d',
    BC: '438b06db10122e50f7d2a731d8c95bfea6c350a586700e4538622fd4440febee',
    TBAC: 'b1f3b9988169669222326cc4900e4dbd7503d732235bcf2b349717698e68a2ed',
    PDCL: '9f1eaa8ad276ea0d66ca872ce51550e8af413c55043aa6d26f4ae39d4c17f8cd',
}

# 1. PipelineCacheManager.cs: offload CheckpointMainIfDue off compile workers + guard >128 MiB active-play rewrites
PCM_NOTIFY_OLD = """            Maintain(state, force: false);
            ShareWithMain(state); // RewindBox (adapt_worker_library_share)
            CheckpointMainIfDue();
        }"""

PCM_NOTIFY_NEW = """            Maintain(state, force: false);
            ShareWithMain(state); // RewindBox (adapt_worker_library_share)
            QueueCheckpointMainIfDue();
        }

        // RewindBox (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): never block a compile worker
        // (especially Vulkan Pipeline Demand Compile) on a synchronous multi-hundred-MiB main cache rewrite.
        private void QueueCheckpointMainIfDue()
        {
            CacheState main = _mainState;

            if (_disposed || main.Frozen || string.IsNullOrEmpty(main.Path) ||
                Volatile.Read(ref _mainCheckpointHolders) != 0 ||
                Environment.TickCount64 - Interlocked.Read(ref _mainCheckpointTimestamp) < MainCheckpointIntervalMs ||
                Interlocked.Read(ref main.Generation) == main.SavedGeneration)
            {
                return;
            }

            bool merged = Interlocked.Read(ref main.Generation) - Interlocked.Read(ref _mainCheckpointGeneration) >
                Volatile.Read(ref main.PipelineCount) - Volatile.Read(ref _mainCheckpointPipelineCount);

            if (!merged && Volatile.Read(ref main.PipelineCount) - Volatile.Read(ref _mainCheckpointPipelineCount) < MainCheckpointMinimumPipelines)
            {
                return;
            }

            if (Interlocked.CompareExchange(ref _mainCheckpointQueued, 1, 0) == 0)
            {
                ThreadPool.UnsafeQueueUserWorkItem(_ =>
                {
                    try
                    {
                        CheckpointMainIfDue();
                    }
                    finally
                    {
                        Volatile.Write(ref _mainCheckpointQueued, 0);
                    }
                }, null);
            }
        }"""

PCM_GROWTH_OLD = """            long minGrowth = size <= 256L * 1024 * 1024
                ? 2L * 1024 * 1024
                : (size <= 512L * 1024 * 1024 ? 4L * 1024 * 1024 : MainCheckpointMinimumGrowthBytes);
            long staleMs = size <= 256L * 1024 * 1024 ? 240_000L : MainCheckpointStaleMs;
            long stalePlayGrowth = size <= 256L * 1024 * 1024 ? 512L * 1024 : 1L;
            bool smallPauseGrowth = size <= 320L * 1024 * 1024 && grown >= 512L * 1024 && sinceMs >= 120_000;
            bool write = pause
                ? grown >= minGrowth || smallPauseGrowth
                : grown >= minGrowth || (grown >= stalePlayGrowth && sinceMs >= staleMs);"""

PCM_GROWTH_NEW = """            long pauseMinGrowth = size <= 256L * 1024 * 1024
                ? 2L * 1024 * 1024
                : (size <= 512L * 1024 * 1024 ? 4L * 1024 * 1024 : MainCheckpointMinimumGrowthBytes);
            bool smallPauseGrowth = size <= 320L * 1024 * 1024 && grown >= 512L * 1024 && sinceMs >= 120_000;
            // RewindBox (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): keep pause/close persistence
            // intact while avoiding 240 MiB active-play mmap rewrites (+2 MiB growth -> VM compressor storm at 8-12% RAM);
            // worker sidecars already persist incremental compiles in 5-7 ms during play.
            bool playWrite;
            if (size <= 128L * 1024 * 1024)
            {
                playWrite = grown >= 2L * 1024 * 1024 || (grown >= 512L * 1024 && sinceMs >= 240_000L);
            }
            else
            {
                int devicePct = AdaptiveCompileWorker.DeviceAvailablePercent?.Invoke() ?? -1;
                if (devicePct >= 0 && devicePct <= 12)
                {
                    playWrite = grown >= 16L * 1024 * 1024;
                }
                else
                {
                    playWrite = grown >= MainCheckpointMinimumGrowthBytes ||
                        (grown >= 2L * 1024 * 1024 && sinceMs >= MainCheckpointStaleMs);
                }
            }
            bool write = pause
                ? grown >= pauseMinGrowth || smallPauseGrowth
                : playWrite;"""

# 2. BackgroundCompilationScheduler.cs: high-priority lane for skippable draws, PreferWarmup for promoted initial
#    warm-ups (unclogging _prebuildQueue), and PrebuildBurst 8 -> 2 so slow blocking compute warm-ups drain.
BCS_API_OLD = """        // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): promote a cached
        // program's initial warm-up from _lowPriorityQueue to _prebuildQueue when PipelineVariantJournal
        // confirms its default state caused gameplay stalls.
        public void PromotePipelineCompileToPrebuild(Task task)
        {
            _pipelineQueue.PromoteToPrebuild(task);
        }"""

BCS_API_NEW = """        // RewindBox (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): promote a skippable graphics
        // draw's pipeline to _highPriorityQueue without occupying _demandQueue (reserved for awaited compiles).
        public void PromotePipelineCompileToHighPriority(Task task)
        {
            _pipelineQueue.PromoteToHighPriority(task);
        }

        // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass,
        // adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): promote a cached program's initial warm-up
        // to the PreferWarmup front of _lowPriorityQueue so _prebuildQueue stays bounded by MaxInFlight.
        public void PromotePipelineCompileToPrebuild(Task task)
        {
            _pipelineQueue.PromoteToPrebuild(task);
        }"""

BCS_BURST_OLD = """            private int _prebuildSinceLow;
            internal const int PrebuildBurst = 8;"""

BCS_BURST_NEW = """            private int _prebuildSinceLow;
            // RewindBox (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): interleave 2 true replays
            // with 1 PreferWarmup compile so proven-slow blocking compute warm-ups drain before new zones.
            internal const int PrebuildBurst = 2;"""

BCS_PROMOTE_OLD = """            public void PromoteToPrebuild(Task task)
            {
                if (task == null)
                {
                    return;
                }

                lock (_queueLock)
                {
                    if (_stopping ||
                        !_scheduled.TryGetValue(task, out WorkItem item) ||
                        item.Demanded ||
                        item.Node == null ||
                        !ReferenceEquals(item.Node.List, _lowPriorityQueue))
                    {
                        return;
                    }

                    item.Node.List.Remove(item.Node);

                    Enqueue(item, demanded: false, highPriority: false, prebuild: true);

                    Monitor.PulseAll(_queueLock);
                }
            }"""

BCS_PROMOTE_NEW = """            public void PromoteToHighPriority(Task task)
            {
                if (task == null)
                {
                    return;
                }

                lock (_queueLock)
                {
                    if (_stopping ||
                        !_scheduled.TryGetValue(task, out WorkItem item) ||
                        item.Demanded ||
                        item.Node == null ||
                        ReferenceEquals(item.Node.List, _highPriorityQueue))
                    {
                        return;
                    }

                    item.Node.List.Remove(item.Node);

                    Enqueue(item, demanded: false, highPriority: true);

                    Monitor.PulseAll(_queueLock);
                }
            }

            public void PromoteToPrebuild(Task task)
            {
                if (task == null)
                {
                    return;
                }

                lock (_queueLock)
                {
                    if (_stopping ||
                        !_scheduled.TryGetValue(task, out WorkItem item) ||
                        item.Demanded ||
                        item.Node == null ||
                        !ReferenceEquals(item.Node.List, _lowPriorityQueue) ||
                        item.PreferWarmup)
                    {
                        return;
                    }

                    item.Node.List.Remove(item.Node);

                    Enqueue(item, demanded: false, highPriority: false, prebuild: false, preferWarmup: true);

                    Monitor.PulseAll(_queueLock);
                }
            }"""

# 3. ShaderCollection.cs: non-demanded high-priority path for skippable draws + PreferWarmup routing for initial warm-ups
SC_FIELD_OLD = """        private Task _initialPipelineCompileTask;
        private int _backgroundCompilationDemanded;"""

SC_FIELD_NEW = """        private Task _initialPipelineCompileTask;
        private int _backgroundCompilationDemanded;
        private int _backgroundCompilationHighPriority;"""

SC_BG_OLD = """                bool highPriority = _highPriorityBackgroundCompilation || demanded;
                bool prebuild = !highPriority && Volatile.Read(ref _promoteInitialWarmUpToPrebuild) != 0;

                Task pipelineCompileTask = RunBackgroundPipelineCompile(pipelineCache =>
                {
                    _gd.ThrowIfBackgroundPipelineFailed();

                    if (IsCompute)
                    {
                        CreateBackgroundComputePipeline(pipelineCache);
                    }
                    else
                    {
                        CreateBackgroundGraphicsPipeline(pipelineCache);
                    }
                }, highPriority, demanded, prebuild: prebuild, preferWarmup: _cachedSlowComputeWarmup);

                Volatile.Write(ref _initialPipelineCompileTask, pipelineCompileTask);

                if (Volatile.Read(ref _cancelUndemandedWarmUp) != 0)
                {
                    // Close may have begun between the check and enqueue. The
                    // scheduler refuses cancellation after demand promotion or take.
                    _gd.BackgroundCompilationScheduler.TryCancelPipelineCompile(pipelineCompileTask);
                }

                if (Volatile.Read(ref _backgroundCompilationDemanded) != 0)
                {
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompile(pipelineCompileTask);
                }
                else if (Volatile.Read(ref _promoteInitialWarmUpToPrebuild) != 0)
                {
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompileToPrebuild(pipelineCompileTask);
                }"""

SC_BG_NEW = """                bool highPriority = _highPriorityBackgroundCompilation || demanded ||
                    Volatile.Read(ref _backgroundCompilationHighPriority) != 0;
                bool promoteWarmup = !highPriority && Volatile.Read(ref _promoteInitialWarmUpToPrebuild) != 0;

                Task pipelineCompileTask = RunBackgroundPipelineCompile(pipelineCache =>
                {
                    _gd.ThrowIfBackgroundPipelineFailed();

                    if (IsCompute)
                    {
                        CreateBackgroundComputePipeline(pipelineCache);
                    }
                    else
                    {
                        CreateBackgroundGraphicsPipeline(pipelineCache);
                    }
                }, highPriority, demanded, prebuild: false, preferWarmup: _cachedSlowComputeWarmup || promoteWarmup);

                Volatile.Write(ref _initialPipelineCompileTask, pipelineCompileTask);

                if (Volatile.Read(ref _cancelUndemandedWarmUp) != 0)
                {
                    // Close may have begun between the check and enqueue. The
                    // scheduler refuses cancellation after demand promotion or take.
                    _gd.BackgroundCompilationScheduler.TryCancelPipelineCompile(pipelineCompileTask);
                }

                if (Volatile.Read(ref _backgroundCompilationDemanded) != 0)
                {
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompile(pipelineCompileTask);
                }
                else if (Volatile.Read(ref _backgroundCompilationHighPriority) != 0)
                {
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompileToHighPriority(pipelineCompileTask);
                }
                else if (Volatile.Read(ref _promoteInitialWarmUpToPrebuild) != 0)
                {
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompileToPrebuild(pipelineCompileTask);
                }"""

SC_PROMOTE_OLD = """            if (pipelineCompileTask != null)
            {
                _gd.BackgroundCompilationScheduler.PromotePipelineCompile(pipelineCompileTask);
            }
        }"""

SC_PROMOTE_NEW = """            if (pipelineCompileTask != null)
            {
                _gd.BackgroundCompilationScheduler.PromotePipelineCompile(pipelineCompileTask);
            }
        }

        // RewindBox (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): promote CPU shader modules
        // immediately and lift the initial pipeline warm-up to _highPriorityQueue for skippable draws without
        // occupying _demandQueue or blocking teardown cancellation.
        public void PromoteBackgroundCompilationToHighPriority()
        {
            if (!CompilesInBackground ||
                Volatile.Read(ref _backgroundCompilationDemanded) != 0 ||
                Interlocked.Exchange(ref _backgroundCompilationHighPriority, 1) != 0)
            {
                return;
            }

            foreach (Shader shader in _shaders)
            {
                shader.PromoteCompilation();
            }

            Task pipelineCompileTask = Volatile.Read(ref _initialPipelineCompileTask);

            if (pipelineCompileTask != null)
            {
                _gd.BackgroundCompilationScheduler.PromotePipelineCompileToHighPriority(pipelineCompileTask);
            }
        }"""

SC_QUEUE_OLD = """        public bool QueueBackgroundGraphicsPipeline(
            ref PipelineState state,
            Auto<DisposableRenderPass> renderPass,
            FramebufferParams recordFor = null)
        {
            if (!CompilesInBackground || !AllowAsyncCompileSkip)
            {
                return false;
            }

            PipelineUid key = state.Internal;
            Task task;

            lock (_pipelineCacheLock)
            {
                if (_disposed ||
                    (_graphicsPipelineCache != null && _graphicsPipelineCache.TryGetValue(ref key, out _)) ||
                    (_graphicsPipelineBackgroundFailures != null && _graphicsPipelineBackgroundFailures.TryGetValue(ref key, out _)))
                {
                    return false;
                }

                if (_graphicsPipelineBackgroundQueue != null &&
                    _graphicsPipelineBackgroundQueue.TryGetValue(ref key, out Task queued))
                {
                    PromoteBackgroundCompilation();
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompile(queued); // RewindBox (adapt_pipeline_variant_replay)

                    // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): also promote the underlying
                    // scheduler task when `queued` is an async wrapper (warm-up or CompileQueuedGraphicsPipeline),
                    // symmetric with QueueBackgroundComputePipeline.
                    if (DrawWaitPolicy.Enabled)
                    {
                        Task scheduled = null;

                        if (_graphicsPipelineScheduledCompiles != null &&
                            _graphicsPipelineScheduledCompiles.TryGetValue(ref key, out Task mapped))
                        {
                            scheduled = mapped;
                        }
                        else if (ReferenceEquals(queued, _initialGraphicsWarmUpTask))
                        {
                            scheduled = Volatile.Read(ref _initialPipelineCompileTask);
                        }

                        if (scheduled != null && !ReferenceEquals(scheduled, queued))
                        {
                            _gd.BackgroundCompilationScheduler.PromotePipelineCompile(scheduled);
                        }
                    }

                    return true;
                }

                if (!renderPass.TryIncrementReferenceCount())
                {
                    return false;
                }

                // RewindBox (adapt_queued_variant_record): the colour slots of the draw that skips (none: not recorded), its
                // key registered before the compile starts (a compile that ends at once removes it as it leaves the queue).
                int[] colorSlots = recordFor != null && _recordsVariants
                    ? recordFor.AttachmentIndices.AsSpan(0, recordFor.ColorAttachmentsCount).ToArray()
                    : null;

                if (colorSlots != null)
                {
                    (_queuedForRecord ??= new()).Add(ref key, 0);
                }

                _lastScheduledPipelineCompile = null; // RewindBox (adapt_draw_wait_priority)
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
            }

            return true;
        }

        private async Task CompileQueuedGraphicsPipeline(
            PipelineState state,
            Auto<DisposableRenderPass> renderPass,
            PipelineUid key,
            int[] colorSlots = null)
        {
            Auto<DisposablePipeline> pipeline = null;
            long compileTicks = 0; // RewindBox (adapt_queued_variant_record)

            try
            {
                await RunBackgroundPipelineCompile(pipelineCache =>
                {
                    // RewindBox (adapt_queued_variant_record): the creation's time on this worker, without its wait for the
                    // main cache's background load (not a compilation: adapt_build_journal_load_wait leaves it out too).
                    long loadWait = PipelineCacheManager.WorkerLoadWaitTicks;
                    long compileStart = System.Diagnostics.Stopwatch.GetTimestamp();
                    pipeline = state.CreateGraphicsPipeline(
                        _gd,
                        _device,
                        this,
                        pipelineCache,
                        renderPass.GetUnsafe().Value,
                        throwOnError: false,
                        cachePipelineFailure: false);
                    compileTicks = System.Diagnostics.Stopwatch.GetTimestamp() - compileStart -
                        (PipelineCacheManager.WorkerLoadWaitTicks - loadWait);
                }, highPriority: true, demanded: true);"""

SC_QUEUE_NEW = """        public bool QueueBackgroundGraphicsPipeline(
            ref PipelineState state,
            Auto<DisposableRenderPass> renderPass,
            FramebufferParams recordFor = null,
            bool demanded = true)
        {
            if (!CompilesInBackground || !AllowAsyncCompileSkip)
            {
                return false;
            }

            PipelineUid key = state.Internal;
            Task task;

            lock (_pipelineCacheLock)
            {
                if (_disposed ||
                    (_graphicsPipelineCache != null && _graphicsPipelineCache.TryGetValue(ref key, out _)) ||
                    (_graphicsPipelineBackgroundFailures != null && _graphicsPipelineBackgroundFailures.TryGetValue(ref key, out _)))
                {
                    return false;
                }

                if (_graphicsPipelineBackgroundQueue != null &&
                    _graphicsPipelineBackgroundQueue.TryGetValue(ref key, out Task queued))
                {
                    if (demanded)
                    {
                        PromoteBackgroundCompilation();
                        _gd.BackgroundCompilationScheduler.PromotePipelineCompile(queued); // RewindBox (adapt_pipeline_variant_replay)
                    }
                    else
                    {
                        PromoteBackgroundCompilationToHighPriority();
                        _gd.BackgroundCompilationScheduler.PromotePipelineCompileToHighPriority(queued);
                    }

                    // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch,
                    // adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): also promote the underlying
                    // scheduler task into the matching lane (demand only for awaited draws, high-priority for skips).
                    if (DrawWaitPolicy.Enabled)
                    {
                        Task scheduled = null;

                        if (_graphicsPipelineScheduledCompiles != null &&
                            _graphicsPipelineScheduledCompiles.TryGetValue(ref key, out Task mapped))
                        {
                            scheduled = mapped;
                        }
                        else if (ReferenceEquals(queued, _initialGraphicsWarmUpTask))
                        {
                            scheduled = Volatile.Read(ref _initialPipelineCompileTask);
                        }

                        if (scheduled != null && !ReferenceEquals(scheduled, queued))
                        {
                            if (demanded)
                            {
                                _gd.BackgroundCompilationScheduler.PromotePipelineCompile(scheduled);
                            }
                            else
                            {
                                _gd.BackgroundCompilationScheduler.PromotePipelineCompileToHighPriority(scheduled);
                            }
                        }
                    }

                    return true;
                }

                if (!renderPass.TryIncrementReferenceCount())
                {
                    return false;
                }

                // RewindBox (adapt_queued_variant_record): the colour slots of the draw that skips (none: not recorded), its
                // key registered before the compile starts (a compile that ends at once removes it as it leaves the queue).
                int[] colorSlots = recordFor != null && _recordsVariants
                    ? recordFor.AttachmentIndices.AsSpan(0, recordFor.ColorAttachmentsCount).ToArray()
                    : null;

                if (colorSlots != null)
                {
                    (_queuedForRecord ??= new()).Add(ref key, 0);
                }

                _lastScheduledPipelineCompile = null; // RewindBox (adapt_draw_wait_priority)
                task = CompileQueuedGraphicsPipeline(state.Clone(), renderPass, key, colorSlots, demanded);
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
            }

            return true;
        }

        private async Task CompileQueuedGraphicsPipeline(
            PipelineState state,
            Auto<DisposableRenderPass> renderPass,
            PipelineUid key,
            int[] colorSlots = null,
            bool demanded = true)
        {
            Auto<DisposablePipeline> pipeline = null;
            long compileTicks = 0; // RewindBox (adapt_queued_variant_record)

            try
            {
                await RunBackgroundPipelineCompile(pipelineCache =>
                {
                    // RewindBox (adapt_queued_variant_record): the creation's time on this worker, without its wait for the
                    // main cache's background load (not a compilation: adapt_build_journal_load_wait leaves it out too).
                    long loadWait = PipelineCacheManager.WorkerLoadWaitTicks;
                    long compileStart = System.Diagnostics.Stopwatch.GetTimestamp();
                    pipeline = state.CreateGraphicsPipeline(
                        _gd,
                        _device,
                        this,
                        pipelineCache,
                        renderPass.GetUnsafe().Value,
                        throwOnError: false,
                        cachePipelineFailure: false);
                    compileTicks = System.Diagnostics.Stopwatch.GetTimestamp() - compileStart -
                        (PipelineCacheManager.WorkerLoadWaitTicks - loadWait);
                }, highPriority: true, demanded: demanded);"""

# 4. PipelineBase.cs: keep skippable graphics draws out of _demandQueue in both PrepareGraphicsDraw and UpdatePipeline
PB_PREPARE_OLD = """            if (canSkipForBackgroundCompile)
            {
                _program.PromoteBackgroundCompilation();
            }"""

PB_PREPARE_NEW = """            if (canSkipForBackgroundCompile)
            {
                // RewindBox (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): only critical draws that
                // block the render thread enter _demandQueue; skippable draws promote to _highPriorityQueue.
                if (requiresCompletePipeline)
                {
                    _program.PromoteBackgroundCompilation();
                }
                else
                {
                    _program.PromoteBackgroundCompilationToHighPriority();
                }
            }"""

PB_QUEUE_OLD = """                            _program.QueueBackgroundGraphicsPipeline(
                                ref canonicalState, renderPass, waitForBackgroundGraphicsPipeline ? null : FramebufferParams))"""

PB_QUEUE_NEW = """                            _program.QueueBackgroundGraphicsPipeline(
                                ref canonicalState,
                                renderPass,
                                waitForBackgroundGraphicsPipeline ? null : FramebufferParams,
                                demanded: waitForBackgroundGraphicsPipeline))"""

# 5. AutoFlushCounter.cs: pace voluntary auto-flushes (10 / 16 ms) under SubmitPacing.Paced
AFC_TIMERS_OLD = """        private readonly static long _pacedFramebufferFlushTimer = Stopwatch.Frequency * 6 / 1000;
        private readonly static long _pacedDrawFlushTimer = Stopwatch.Frequency * 12 / 1000;"""

AFC_TIMERS_NEW = """        // RewindBox (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): relax voluntary paced auto-flush
        // timers (10 / 16 ms) to curb attachment/draw auto-flush churn while keeping StrictSyncPacer & real waits intact.
        private readonly static long _pacedFramebufferFlushTimer = Stopwatch.Frequency * 10 / 1000;
        private readonly static long _pacedDrawFlushTimer = Stopwatch.Frequency * 16 / 1000;"""

# 6. BufferCache.cs: cover 9-10% tight device RAM in EvictCold + allow strictly-cold trims down to 1/16 floor
BC_TRIM_OLD = """            ulong target = level switch
            {
                MemoryPressureLevel.Critical => _cachedBufferBytes / 2,
                MemoryPressureLevel.Warning => _cachedBufferBytes - (_cachedBufferBytes / 4),
                _ => _maxCachedBufferBytes,
            };

            target = Math.Max(target, _maxCachedBufferBytes / TrimFloorDivisor);

            if (target >= _cachedBufferBytes)
            {
                return 0;
            }

            ulong before = _cachedBufferBytes;

            // RewindBox (adapt_cold_buffer_trim): with this headroom GpuContext.TrimCaches runs only because the device is
            // short; the buffers used within the last minute of play stay.
            // RewindBox (adapt_device_critical_trim): a trim that frees for real evicts by capacity, as this process's own pressure.
            if (!byCapacity && HostMemoryBudget.AvailableBytes >= DeviceShortOnlyHeadroomBytes)
            {
                EvictCold(target);
            }"""

BC_TRIM_NEW = """            bool coldOnly = !byCapacity && HostMemoryBudget.AvailableBytes >= DeviceShortOnlyHeadroomBytes;
            int device = Ryujinx.Memory.HostMemoryBudget.DeviceAvailablePercent;
            bool tightCold = coldOnly && device >= 0 && device <= 10;

            ulong target = level switch
            {
                MemoryPressureLevel.Critical => _cachedBufferBytes / 2,
                MemoryPressureLevel.Warning => tightCold ? _cachedBufferBytes / 2 : _cachedBufferBytes - (_cachedBufferBytes / 4),
                _ => _maxCachedBufferBytes,
            };

            // RewindBox (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): under <= 10% device RAM, allow
            // strictly-cold evictions (EvictCold breaks before any recent buffer) to reach a 1/16 floor (~34 MiB).
            target = Math.Max(target, _maxCachedBufferBytes / (tightCold ? TrimFloorDivisor * 2 : TrimFloorDivisor));

            if (target >= _cachedBufferBytes)
            {
                return 0;
            }

            ulong before = _cachedBufferBytes;

            // RewindBox (adapt_cold_buffer_trim): with this headroom GpuContext.TrimCaches runs only because the device is
            // short; the buffers used within the last minute of play stay.
            // RewindBox (adapt_device_critical_trim): a trim that frees for real evicts by capacity, as this process's own pressure.
            if (coldOnly)
            {
                EvictCold(target);
            }"""

BC_COLD_AGE_OLD = """            // RewindBox (adapt_native_loh_image_pools_and_ram_trims): shorten cold eviction age under tight
            // device RAM (4-8%) while keeping ColdBufferAgeSeconds (60 s) when unconstrained.
            int coldAge = device >= 0 && device <= 5
                ? 15
                : device >= 0 && device <= 8
                    ? 25
                    : ColdBufferAgeSeconds;"""

BC_COLD_AGE_NEW = """            // RewindBox (adapt_native_loh_image_pools_and_ram_trims,
            // adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): extend shortened cold eviction age to the
            // observed 9-10% device RAM pressure band while keeping ColdBufferAgeSeconds (60 s) when unconstrained.
            int coldAge = device >= 0 && device <= 5
                ? 15
                : device >= 0 && device <= 8
                    ? 20
                    : device >= 0 && device <= 10
                        ? 30
                        : ColdBufferAgeSeconds;"""

# 7. TextureBindingsArrayCache.cs: tighten buffer-backed bindless LRU under <= 10% device RAM
TBAC_LRU_OLD = """        private void RemoveLeastUsedEntries()
        {
            LinkedListNode<CacheEntryFromBuffer> nextNode = _lruCache.First;
            bool removedAny = false;

            while (nextNode != null && (_lruCache.Count > MaxLruEntries || _currentTimestamp - nextNode.Value.CacheTimestamp >= MinDeltaForRemoval))"""

TBAC_LRU_NEW = """        private void RemoveLeastUsedEntries()
        {
            LinkedListNode<CacheEntryFromBuffer> nextNode = _lruCache.First;
            bool removedAny = false;
            // RewindBox (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): tighten departed-zone
            // buffer-backed bindless array retention under <= 10% device RAM so unused textures drop memberships sooner.
            int device = Ryujinx.Memory.HostMemoryBudget.DeviceAvailablePercent;
            bool tightDevice = device >= 0 && device <= 10;
            int maxEntries = tightDevice ? 512 : MaxLruEntries;
            int minDelta = tightDevice ? 40000 : MinDeltaForRemoval;

            while (nextNode != null && (_lruCache.Count > maxEntries || _currentTimestamp - nextNode.Value.CacheTimestamp >= minDelta))"""

# 8. ParallelDiskCacheLoader.cs: bound boot Vulkan validation window and HostCodePool LOH retention
PDCL_POOL_OLD = """            bool isVulkan = _context.Capabilities.Api == TargetApi.Vulkan;
            _backendParallelCompileThreads = isVulkan ? 64 : Math.Min(Environment.ProcessorCount, 8);
            _vulkanMinInFlightValidation = isVulkan ? 16 : 0;
            // RewindBox (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable): size per-bucket pool
            // retention to match parallel read-ahead + in-flight validation (pool is nulled in finally after load).
            HostCodePool = isVulkan ? System.Buffers.ArrayPool<byte>.Create(2 * 1024 * 1024, 32) : null;"""

PDCL_POOL_NEW = """            bool isVulkan = _context.Capabilities.Api == TargetApi.Vulkan;
            // RewindBox (adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing): keep the 2 shader-module
            // workers saturated with a 24-program window (8 cushion) and 8-per-bucket HostCodePool to curb boot LOH
            // fragmentation (256 MiB / 184 MiB free observed on Hogwarts Segment 22).
            _backendParallelCompileThreads = isVulkan ? 24 : Math.Min(Environment.ProcessorCount, 8);
            _vulkanMinInFlightValidation = isVulkan ? 8 : 0;
            HostCodePool = isVulkan ? System.Buffers.ArrayPool<byte>.Create(2 * 1024 * 1024, 8) : null;"""


PATCHES = {
    PCM: [
        (PCM_NOTIFY_OLD, PCM_NOTIFY_NEW),
        (PCM_GROWTH_OLD, PCM_GROWTH_NEW),
    ],
    BCS: [
        (BCS_API_OLD, BCS_API_NEW),
        (BCS_BURST_OLD, BCS_BURST_NEW),
        (BCS_PROMOTE_OLD, BCS_PROMOTE_NEW),
    ],
    SC: [
        (SC_FIELD_OLD, SC_FIELD_NEW),
        (SC_BG_OLD, SC_BG_NEW),
        (SC_PROMOTE_OLD, SC_PROMOTE_NEW),
        (SC_QUEUE_OLD, SC_QUEUE_NEW),
    ],
    PB: [
        (PB_PREPARE_OLD, PB_PREPARE_NEW),
        (PB_QUEUE_OLD, PB_QUEUE_NEW),
    ],
    AFC: [
        (AFC_TIMERS_OLD, AFC_TIMERS_NEW),
    ],
    BC: [
        (BC_TRIM_OLD, BC_TRIM_NEW),
        (BC_COLD_AGE_OLD, BC_COLD_AGE_NEW),
    ],
    TBAC: [
        (TBAC_LRU_OLD, TBAC_LRU_NEW),
    ],
    PDCL: [
        (PDCL_POOL_OLD, PDCL_POOL_NEW),
    ],
}


def once(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding='utf-8-sig')
    count = text.count(old)
    if count != 1:
        raise RuntimeError(
            f'adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing: {path}: expected 1 match, found {count}'
        )
    path.write_text(text.replace(old, new, 1), encoding='utf-8', newline='\n')


def apply(source):
    source = Path(source)
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(
                f'adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing: baseline drift in {rel}: '
                f'expected {expected}, got {actual}'
            )
    for rel, edits in PATCHES.items():
        path = source / rel
        for old, new in edits:
            once(path, old, new)
    return [source / rel for rel in BASELINE]


def _reverse(source):
    source = Path(source)
    for rel, edits in PATCHES.items():
        path = source / rel
        for old, new in reversed(edits):
            once(path, new, old)
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise RuntimeError(
                f'adapt_freeze_relief_async_checkpoint_memory_bounds_and_pacing: reverse drift in {rel}: '
                f'expected {expected}, got {actual}'
            )
    return [source / rel for rel in BASELINE]
