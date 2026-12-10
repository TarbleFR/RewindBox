"""Lot 41 (Axes C, B & D): Prebuild promotion of recorded initial warm-ups (C17),
eliminate 100%-timeout SkippableDrawWait render-thread sleep stalls (D18),
stop active-layout descriptor pool sawtooth churn (B13), and adaptive streaming
bypass on WrittenSetCache for Uniform Set 0 (D17).

Driven by physical Segment 14 capture of IPA 908 / Lot 40 on Hogwarts Legacy
(0100f7e00c70e000), PID 17631 (19 min across Cour de metamorphose, Hall central,
Entree du viaduc, Viaduc; all 19 finalized MP4 clips verified 0 visual defects,
0 crashes, 0 memoryWarnings, computePipelineBuild = 0.0 ms):
- Axis C (50.7 s gameplay compile stalls: LatePlanned 46 = 28.0 s + JoinedOther 25 = 22.7 s;
  Replays: built 24 in 153 ms, skipped 1,359 of 1,383 offered; cold graphics warm-ups still
  compiling 18.6 s in 2 calls at minute 17):
  * C17: PipelineVariantJournal loads 1,526 recorded variants of 771 proven hot programs
    (including K0 default states that stalled draws >= 100 ms), and offers them in playback
    priority order (launch window <= 30 s, then costliest stalls, then session count) to
    compile in _prebuildQueue ahead of 1,844 cold graphics warm-ups. Because every cached
    graphics program already registered _initialGraphicsWarmUpTask for K0 in
    _graphicsPipelineBackgroundQueue (queued in _lowPriorityQueue), ShaderCollection.Schedule
    returned null (ReplaySkipped = 1,359) without moving _initialPipelineCompileTask from
    _lowPriorityQueue to _prebuildQueue. Add PromotePipelineCompileToPrebuild (moves only
    _lowPriorityQueue -> _prebuildQueue, preserving demanded/highPriority and cancellation)
    and _promoteInitialWarmUpToPrebuild so matched initial warm-ups promote to _prebuildQueue
    in journal playback order with zero extra compiles or RAM.
- Axis D (descriptors 973.6-1,339.1 ms/5s = 81% of draw prepare, 97k-140k Uniform sets/5s;
  skippable draws waited briefly 0/200+ obtained in time wasting 83-146 ms/5s):
  * D17: Even after Lot 40's ShouldBypassPersistentUniform() bypassed PersistentSetCache,
    streaming Uniform Set 0 draws still ran HashDescriptorData + FindWrittenDescriptorSet +
    NoteWrittenDescriptorSet CopyTo on every draw (and retained 8 KiB WrittenSetCache.Data
    arrays in Gen2). Add lazy Data + adaptive streaming bypass (32 consecutive misses ->
    256-write bypass, releasing WrittenSetCache.Data and auto-reprobing every 256 draws) so
    pure streaming Uniform shaders skip hashing, probing, and copying while static/reused
    Uniform shaders retain 100% WrittenSetCache hits.
  * D18: Set SkippableDrawWait.CapMs = 0 to stop 100%-timeout task.Wait(1) OS sleep stalls
    on Metal pipeline compiles (150-1,000+ ms) while keeping SkippableDrawWait counters and
    critical offscreen target waits intact.
- Axis B & D (descriptor pools created 5,572, expanded 4,787, destroyed 4,068 in 14 min;
  TrimDescriptorSetsIfDue releasing 2,633-3,403 sets every 30 s while live cached stayed flat
  at 12,993-13,610):
  * B13: Align PipelineLayoutCache severePressure with AdaptiveCompileWorker
    (<= 3% device RAM or < 768 MiB headroom, matching Hogwarts' normal 4-5% / 2.1 GiB band)
    and pace active-layout _slotPeak decay to every 4 s (2 s under severe pressure) instead
    of -12.5%/-25% every 1 s, eliminating active CB-slot descriptor pool sawtooth churn
    while preserving immediate 100% reclamation and RetireCurrentPools() on idle layouts.
"""
import hashlib
from pathlib import Path
from adapt_session import once

SCHEDULER = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DESCRIPTOR_UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
LAYOUT_CACHE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCache.cs'
LAYOUT_ENTRY = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'

BASELINE = {
    SCHEDULER: '9f3aff9fa03b3280d2f68858b490652f80fc30b437f68919208023449ea2fe96',
    SHADER_COLLECTION: 'c07682f6e96d9cc89d234d3702c991274b59e203cba964b00822d8722a008d33',
    DESCRIPTOR_UPDATER: '42ca64e37aee6d2fd91a01ec0b9e054ce2db32295f761671f3a6c5709affe2b0',
    LAYOUT_CACHE: 'de17fe1216313b1434627f22688cbc9cb03dcf372c967996f5a5021db1bb3b52',
    LAYOUT_ENTRY: 'b9856b41e9a6e31e81a7abb16f7a7af62316314695445c38cea187e01508fe9b',
}

# --- 1. BackgroundCompilationScheduler.cs (C17 + D18) ---

SCHED_OLD_1 = '''        // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): Metal pipeline compiles average
        // ~200+ ms so 4 ms brief waits timed out 98% of the time on IPA 902 (148/151, 524 ms wasted). Trim to 1 ms
        // with slower recharge while keeping a brief peek for already-completing compiles.
        internal const int CapMs = 1;'''

SCHED_NEW_1 = '''        // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): Metal pipeline compiles
        // average 150-1000+ ms so 1 ms task.Wait(1) timed out 100% of the time on IPA 908 (0/200+ obtained,
        // 83-146 ms/5s wasted in OS wakeups). Skip brief sleeps on skippable draws while keeping critical waits.
        internal const int CapMs = 0;'''

SCHED_OLD_2 = '''        public void PromotePipelineCompile(Task task)
        {
            _pipelineQueue.Promote(task);
        }'''

SCHED_NEW_2 = '''        public void PromotePipelineCompile(Task task)
        {
            _pipelineQueue.Promote(task);
        }

        // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): promote a cached
        // program's initial warm-up from _lowPriorityQueue to _prebuildQueue when PipelineVariantJournal
        // confirms its default state caused gameplay stalls.
        public void PromotePipelineCompileToPrebuild(Task task)
        {
            _pipelineQueue.PromoteToPrebuild(task);
        }'''

SCHED_OLD_3 = '''                    item.Node.List.Remove(item.Node);

                    Enqueue(item, demanded: true, highPriority: true);

                    Monitor.PulseAll(_queueLock);
                }
            }'''

SCHED_NEW_3 = '''                    item.Node.List.Remove(item.Node);

                    Enqueue(item, demanded: true, highPriority: true);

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
                        !ReferenceEquals(item.Node.List, _lowPriorityQueue))
                    {
                        return;
                    }

                    item.Node.List.Remove(item.Node);

                    Enqueue(item, demanded: false, highPriority: false, prebuild: true);

                    Monitor.PulseAll(_queueLock);
                }
            }'''

# --- 2. ShaderCollection.cs (C17 + D17) ---

SHADER_OLD_1 = '''        private sealed class WrittenSetCache
        {
            public readonly Auto<DescriptorSetCollection>[] Sets;
            public readonly ulong[] Hashes;
            public readonly byte[] Data;
            public readonly byte[] PairVictim;
            public readonly int Stride;
            public readonly int PairMask;
            public long Generation;

            public WrittenSetCache(int capacity, int stride)
            {
                Sets = new Auto<DescriptorSetCollection>[capacity];
                Hashes = new ulong[capacity];
                Data = stride > 0 ? new byte[capacity * stride] : Array.Empty<byte>();
                int pairs = capacity >= 2 ? capacity >> 1 : 1;
                PairVictim = new byte[pairs];
                PairMask = pairs - 1;
                Stride = stride;
            }
        }'''

SHADER_NEW_1 = '''        private sealed class WrittenSetCache
        {
            public readonly Auto<DescriptorSetCollection>[] Sets;
            public readonly ulong[] Hashes;
            // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): lazy-allocated and
            // releasable when streaming Uniform shaders enter adaptive bypass.
            public byte[] Data;
            public readonly byte[] PairVictim;
            public readonly int Stride;
            public readonly int PairMask;
            public long Generation;
            public int ConsecutiveMisses;
            public int BypassRemaining;

            public WrittenSetCache(int capacity, int stride)
            {
                Sets = new Auto<DescriptorSetCollection>[capacity];
                Hashes = new ulong[capacity];
                Data = null;
                int pairs = capacity >= 2 ? capacity >> 1 : 1;
                PairVictim = new byte[pairs];
                PairMask = pairs - 1;
                Stride = stride;
            }
        }'''

SHADER_OLD_2 = '''        private bool _detachedWarmUp;
        private int _cancelUndemandedWarmUp;'''

SHADER_NEW_2 = '''        private bool _detachedWarmUp;
        private int _cancelUndemandedWarmUp;
        // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): set when a recorded
        // PipelineVariantJournal entry matches this program's initial warm-up key so it runs in _prebuildQueue.
        private int _promoteInitialWarmUpToPrebuild;'''

SHADER_OLD_3 = '''                bool highPriority = _highPriorityBackgroundCompilation || demanded;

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
                }, highPriority, demanded, preferWarmup: _cachedSlowComputeWarmup);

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
                }'''

SHADER_NEW_3 = '''                bool highPriority = _highPriorityBackgroundCompilation || demanded;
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
                }'''

SHADER_OLD_4 = '''            int[] colorSlots = slots[..colorCount].ToArray();
            PipelineUid key = state.Internal;
            long compileMs = -1;
            Task compile;

            lock (_pipelineCacheLock)
            {
                if (_disposed ||
                    (_graphicsPipelineCache != null && _graphicsPipelineCache.TryGetValue(ref key, out _)) ||
                    (_graphicsPipelineBackgroundQueue != null && _graphicsPipelineBackgroundQueue.TryGetValue(ref key, out _)) ||
                    (_graphicsPipelineBackgroundFailures != null && _graphicsPipelineBackgroundFailures.TryGetValue(ref key, out _)))
                {
                    state.Dispose();

                    return null;
                }

                // Registered under the lock, so its completion (which takes it) always finds the entry to remove.
                compile = RunBackgroundPipelineCompile(pipelineCache =>
                {
                    if (_disposed)
                    {
                        compileMs = -2;
                        return;
                    }

                    _gd.ThrowIfBackgroundPipelineFailed();

                    lock (_pipelineCacheLock)
                    {
                        if (_graphicsPipelineCache != null && _graphicsPipelineCache.TryGetValue(ref key, out _))
                        {
                            compileMs = -2; // a draw created it while this waited in the queue
                            return;
                        }
                    }

                    using DisposableRenderPass renderPass = state.CreateVariantRenderPass(_gd, _device, colorSlots);
                    long start = System.Diagnostics.Stopwatch.GetTimestamp();

                    Auto<DisposablePipeline> pipeline = state.CreateGraphicsPipeline(
                        _gd,
                        _device,
                        this,
                        pipelineCache,
                        renderPass.Value,
                        throwOnError: false,
                        cachePipelineFailure: false);

                    if (pipeline != null)
                    {
                        compileMs = (long)System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds;

                        lock (_replayedLock)
                        {
                            (_replayedUnused ??= new())[pipeline.GetUnsafe().Value.Handle] = record;
                            Volatile.Write(ref _replayedUnusedCount, _replayedUnused.Count);
                        }
                    }
                }, highPriority: false, prebuild: true); // RewindBox (adapt_render_thread_compile_relief): before the warm-ups

                (_graphicsPipelineBackgroundQueue ??= new()).Add(ref key, compile);
                (_variantTasks ??= new()).Add(compile);
            }'''

SHADER_NEW_4 = '''            int[] colorSlots = slots[..colorCount].ToArray();
            PipelineUid key = state.Internal;
            long compileMs = -1;
            Task compile = null;
            Task promoteInitial = null;
            bool skip = false;

            lock (_pipelineCacheLock)
            {
                Task queued = null;
                bool alreadyQueued = _graphicsPipelineBackgroundQueue != null &&
                    _graphicsPipelineBackgroundQueue.TryGetValue(ref key, out queued);

                if (_disposed ||
                    (_graphicsPipelineCache != null && _graphicsPipelineCache.TryGetValue(ref key, out _)) ||
                    alreadyQueued ||
                    (_graphicsPipelineBackgroundFailures != null && _graphicsPipelineBackgroundFailures.TryGetValue(ref key, out _)))
                {
                    // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): when a recorded
                    // variant canonicalizes to this program's already-queued initial warm-up, promote that warm-up from
                    // _lowPriorityQueue to _prebuildQueue in journal playback order instead of stranding it behind cold programs.
                    if (!_disposed && alreadyQueued && ReferenceEquals(queued, _initialGraphicsWarmUpTask) &&
                        Volatile.Read(ref _backgroundCompilationDemanded) == 0 &&
                        Volatile.Read(ref _cancelUndemandedWarmUp) == 0)
                    {
                        Volatile.Write(ref _promoteInitialWarmUpToPrebuild, 1);
                        promoteInitial = Volatile.Read(ref _initialPipelineCompileTask);
                    }

                    state.Dispose();
                    skip = true;
                }
                else
                {
                    // Registered under the lock, so its completion (which takes it) always finds the entry to remove.
                    compile = RunBackgroundPipelineCompile(pipelineCache =>
                    {
                        if (_disposed)
                        {
                            compileMs = -2;
                            return;
                        }

                        _gd.ThrowIfBackgroundPipelineFailed();

                        lock (_pipelineCacheLock)
                        {
                            if (_graphicsPipelineCache != null && _graphicsPipelineCache.TryGetValue(ref key, out _))
                            {
                                compileMs = -2; // a draw created it while this waited in the queue
                                return;
                            }
                        }

                        using DisposableRenderPass renderPass = state.CreateVariantRenderPass(_gd, _device, colorSlots);
                        long start = System.Diagnostics.Stopwatch.GetTimestamp();

                        Auto<DisposablePipeline> pipeline = state.CreateGraphicsPipeline(
                            _gd,
                            _device,
                            this,
                            pipelineCache,
                            renderPass.Value,
                            throwOnError: false,
                            cachePipelineFailure: false);

                        if (pipeline != null)
                        {
                            compileMs = (long)System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds;

                            lock (_replayedLock)
                            {
                                (_replayedUnused ??= new())[pipeline.GetUnsafe().Value.Handle] = record;
                                Volatile.Write(ref _replayedUnusedCount, _replayedUnused.Count);
                            }
                        }
                    }, highPriority: false, prebuild: true); // RewindBox (adapt_render_thread_compile_relief): before the warm-ups

                    (_graphicsPipelineBackgroundQueue ??= new()).Add(ref key, compile);
                    (_variantTasks ??= new()).Add(compile);
                }
            }

            if (skip)
            {
                if (promoteInitial != null)
                {
                    _gd.BackgroundCompilationScheduler.PromotePipelineCompileToPrebuild(promoteInitial);
                }

                return null;
            }'''

SHADER_OLD_5 = '''            int stride = cache.Stride;
            Auto<DescriptorSetCollection>[] sets = cache.Sets;
            ulong[] hashes = cache.Hashes;
            byte[] buffer = cache.Data;

            if (sets.Length == 1)
            {
                Auto<DescriptorSetCollection> single = sets[0];
                if (single != null && hashes[0] == hash && (stride == 0 || data.SequenceEqual(buffer.AsSpan(0, stride))))
                {
                    return single;
                }

                return null;
            }

            int baseSlot = ((int)(hash ^ (hash >> 32)) & cache.PairMask) << 1;

            Auto<DescriptorSetCollection> way0 = sets[baseSlot];
            if (way0 != null && hashes[baseSlot] == hash && data.SequenceEqual(buffer.AsSpan(baseSlot * stride, stride)))
            {
                return way0;
            }

            Auto<DescriptorSetCollection> way1 = sets[baseSlot + 1];
            if (way1 != null && hashes[baseSlot + 1] == hash && data.SequenceEqual(buffer.AsSpan((baseSlot + 1) * stride, stride)))
            {
                return way1;
            }

            return null;
        }

        /// <summary>
        /// RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): records the set just taken from
        /// the layout's cursor and written through the template with <paramref name="data"/> and precomputed <paramref name="hash"/>.
        /// </summary>
        public void NoteWrittenDescriptorSet(int setIndex, Auto<DescriptorSetCollection> set, ReadOnlySpan<byte> data, ulong hash)
        {
            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                return;
            }

            WrittenSetCache[] caches = _writtenCaches ??= new WrittenSetCache[Templates.Length];
            WrittenSetCache cache = caches[setIndex];

            if (cache == null || cache.Stride != data.Length)
            {
                caches[setIndex] = cache = new WrittenSetCache(WrittenSetSlotCapacity(data.Length), data.Length);
            }

            long generation = _plce.DescriptorSetGeneration;
            if (cache.Generation != generation)
            {
                cache.Generation = generation;
                Array.Clear(cache.Sets);
                Array.Clear(cache.PairVictim);
            }

            int slot;
            if (cache.Sets.Length == 1)
            {
                slot = 0;
            }
            else
            {
                int pair = (int)(hash ^ (hash >> 32)) & cache.PairMask;
                int baseSlot = pair << 1;

                if (cache.Sets[baseSlot] == null)
                {
                    slot = baseSlot;
                }
                else if (cache.Sets[baseSlot + 1] == null)
                {
                    slot = baseSlot + 1;
                }
                else
                {
                    byte victim = cache.PairVictim[pair];
                    cache.PairVictim[pair] = (byte)(victim ^ 1);
                    slot = baseSlot + victim;
                }
            }

            if (cache.Stride > 0)
            {
                data.CopyTo(cache.Data.AsSpan(slot * cache.Stride, cache.Stride));
            }

            cache.Hashes[slot] = hash;
            cache.Sets[slot] = set;
        }'''

SHADER_NEW_5 = '''            byte[] buffer = cache.Data;
            if (buffer == null)
            {
                return null;
            }

            int stride = cache.Stride;
            Auto<DescriptorSetCollection>[] sets = cache.Sets;
            ulong[] hashes = cache.Hashes;

            if (sets.Length == 1)
            {
                Auto<DescriptorSetCollection> single = sets[0];
                if (single != null && hashes[0] == hash && (stride == 0 || data.SequenceEqual(buffer.AsSpan(0, stride))))
                {
                    cache.ConsecutiveMisses = 0;
                    cache.BypassRemaining = 0;
                    return single;
                }

                return null;
            }

            int baseSlot = ((int)(hash ^ (hash >> 32)) & cache.PairMask) << 1;

            Auto<DescriptorSetCollection> way0 = sets[baseSlot];
            if (way0 != null && hashes[baseSlot] == hash && data.SequenceEqual(buffer.AsSpan(baseSlot * stride, stride)))
            {
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 0;
                return way0;
            }

            Auto<DescriptorSetCollection> way1 = sets[baseSlot + 1];
            if (way1 != null && hashes[baseSlot + 1] == hash && data.SequenceEqual(buffer.AsSpan((baseSlot + 1) * stride, stride)))
            {
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 0;
                return way1;
            }

            return null;
        }

        // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): skip HashDescriptorData,
        // WrittenSetCache probing, and CopyTo on streaming Uniform Set 0 shaders after 32 consecutive misses,
        // re-probing every 256 writes so shaders that reuse Uniform sets recover automatically.
        [System.Runtime.CompilerServices.MethodImpl(System.Runtime.CompilerServices.MethodImplOptions.AggressiveInlining)]
        internal bool ShouldBypassWrittenUniform()
        {
            WrittenSetCache[] caches = _writtenCaches;
            if (caches == null)
            {
                return false;
            }

            WrittenSetCache cache = caches[PipelineBase.UniformSetIndex];
            if (cache != null && cache.BypassRemaining > 0)
            {
                cache.BypassRemaining--;
                return true;
            }

            return false;
        }

        /// <summary>
        /// RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): records the set just taken from
        /// the layout's cursor and written through the template with <paramref name="data"/> and precomputed <paramref name="hash"/>.
        /// </summary>
        public void NoteWrittenDescriptorSet(int setIndex, Auto<DescriptorSetCollection> set, ReadOnlySpan<byte> data, ulong hash)
        {
            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                return;
            }

            WrittenSetCache[] caches = _writtenCaches ??= new WrittenSetCache[Templates.Length];
            WrittenSetCache cache = caches[setIndex];

            if (cache == null || cache.Stride != data.Length)
            {
                caches[setIndex] = cache = new WrittenSetCache(WrittenSetSlotCapacity(data.Length), data.Length);
            }

            if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 32)
            {
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 256;
                Array.Clear(cache.Sets);
                cache.Data = null;
                return;
            }

            long generation = _plce.DescriptorSetGeneration;
            if (cache.Generation != generation)
            {
                cache.Generation = generation;
                Array.Clear(cache.Sets);
                Array.Clear(cache.PairVictim);
            }

            int slot;
            if (cache.Sets.Length == 1)
            {
                slot = 0;
            }
            else
            {
                int pair = (int)(hash ^ (hash >> 32)) & cache.PairMask;
                int baseSlot = pair << 1;

                if (cache.Sets[baseSlot] == null)
                {
                    slot = baseSlot;
                }
                else if (cache.Sets[baseSlot + 1] == null)
                {
                    slot = baseSlot + 1;
                }
                else
                {
                    byte victim = cache.PairVictim[pair];
                    cache.PairVictim[pair] = (byte)(victim ^ 1);
                    slot = baseSlot + victim;
                }
            }

            byte[] buffer = cache.Data;
            if (buffer == null)
            {
                buffer = cache.Stride > 0 ? new byte[cache.Sets.Length * cache.Stride] : Array.Empty<byte>();
                cache.Data = buffer;
            }

            if (cache.Stride > 0)
            {
                data.CopyTo(buffer.AsSpan(slot * cache.Stride, cache.Stride));
            }

            cache.Hashes[slot] = hash;
            cache.Sets[slot] = set;
        }'''

# --- 3. DescriptorSetUpdater.cs (D17) ---

DESC_OLD_1 = '''            else
            {
                Auto<DescriptorSetCollection> written = program.FindWrittenDescriptorSet(setIndex, setData, out ulong setHash);

                if (written != null)
                {
                    sets = written.Get(cbs).GetSets();
                }
                else
                {
                    Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                    var dsc = taken.Get(cbs);

                    if (!program.HasMinimalLayout && isNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }

                    sets = dsc.GetSets();
                    WriteSetData(sets[0], template, setData);
                    program.NoteWrittenDescriptorSet(setIndex, taken, setData, setHash);

                    // RewindBox (adapt_same_program_descriptors): sets written and their descriptors, per window.
                    RenderDetail.DescriptorSetWrites[setIndex]++;
                    RenderDetail.DescriptorsWritten += descriptorsWritten;
                }
            }'''

DESC_NEW_1 = '''            else if (setIndex == PipelineBase.UniformSetIndex && program.ShouldBypassWrittenUniform())
            {
                // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): streaming Uniform
                // set bypassed WrittenSetCache (skip HashDescriptorData, cache lookup, and CopyTo).
                Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                var dsc = taken.Get(cbs);

                if (!program.HasMinimalLayout && isNew)
                {
                    Initialize(cbs, setIndex, dsc);
                }

                sets = dsc.GetSets();
                WriteSetData(sets[0], template, setData);

                RenderDetail.DescriptorSetWrites[setIndex]++;
                RenderDetail.DescriptorsWritten += descriptorsWritten;
            }
            else
            {
                Auto<DescriptorSetCollection> written = program.FindWrittenDescriptorSet(setIndex, setData, out ulong setHash);

                if (written != null)
                {
                    sets = written.Get(cbs).GetSets();
                }
                else
                {
                    Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                    var dsc = taken.Get(cbs);

                    if (!program.HasMinimalLayout && isNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }

                    sets = dsc.GetSets();
                    WriteSetData(sets[0], template, setData);
                    program.NoteWrittenDescriptorSet(setIndex, taken, setData, setHash);

                    // RewindBox (adapt_same_program_descriptors): sets written and their descriptors, per window.
                    RenderDetail.DescriptorSetWrites[setIndex]++;
                    RenderDetail.DescriptorsWritten += descriptorsWritten;
                }
            }'''

# --- 4. PipelineLayoutCache.cs (B13) ---

PLC_OLD_1 = '''            // RewindBox (adapt_demand_compile_relief_pool_hysteresis_and_bindless_sync): separate normal 5-10%
            // steady gameplay from genuine severe pressure (<= 4% device RAM or < 768 MiB process headroom) so
            // active descriptor pools and PersistentSetCaches do not thrash (2,105 pools / 11,413 sets per 30 s).
            bool severePressure = (device >= 0 && device <= 4) || (availableBytes > 0 && availableBytes < (768UL << 20));'''

PLC_NEW_1 = '''            // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): align severe-pressure
            // descriptor trim with AdaptiveCompileWorker (<= 3% device RAM or < 768 MiB process headroom) so
            // Hogwarts' normal 4-5% / 2.1 GiB operating band does not double peak decay and churn pools.
            bool severePressure = (device >= 0 && device <= AdaptiveCompileWorker.LowRamSpeculativePercent) ||
                (availableBytes > 0 && availableBytes < AdaptiveCompileWorker.LowRamSpeculativeAvailableBytes);'''

# --- 5. PipelineLayoutCacheEntry.cs (B13) ---

PLCE_OLD_1 = '''                        if (_slotPeak[peakIndex] > 0)
                        {
                            int decay = pressure ? Math.Max(1, _slotPeak[peakIndex] >> 2) : Math.Max(1, _slotPeak[peakIndex] >> 3);
                            _slotPeak[peakIndex] -= decay;
                        }'''

PLCE_NEW_1 = '''                        // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): pace
                        // active-layout slot peak decay to every 4 epochs (2 under severe pressure) instead of
                        // every 1 s so rotating CB slots do not dispose and reallocate descriptor pools every frame.
                        if (_slotPeak[peakIndex] > 0 && (idle || (pressure ? (epoch & 1) == 0 : (epoch & 3) == 0)))
                        {
                            int decay = Math.Max(1, _slotPeak[peakIndex] >> 3);
                            _slotPeak[peakIndex] -= decay;
                        }'''


def _check_baselines(source: Path):
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        assert actual == expected, f'{rel}: expected {expected}, got {actual}'


def apply(source: Path) -> list:
    _check_baselines(source)

    sched = source / SCHEDULER
    once(sched, SCHED_OLD_1, SCHED_NEW_1)
    once(sched, SCHED_OLD_2, SCHED_NEW_2)
    once(sched, SCHED_OLD_3, SCHED_NEW_3)

    sc = source / SHADER_COLLECTION
    once(sc, SHADER_OLD_1, SHADER_NEW_1)
    once(sc, SHADER_OLD_2, SHADER_NEW_2)
    once(sc, SHADER_OLD_3, SHADER_NEW_3)
    once(sc, SHADER_OLD_4, SHADER_NEW_4)
    once(sc, SHADER_OLD_5, SHADER_NEW_5)

    du = source / DESCRIPTOR_UPDATER
    once(du, DESC_OLD_1, DESC_NEW_1)

    plc = source / LAYOUT_CACHE
    once(plc, PLC_OLD_1, PLC_NEW_1)

    plce = source / LAYOUT_ENTRY
    once(plce, PLCE_OLD_1, PLCE_NEW_1)

    return [source / rel for rel in BASELINE]
