"""Lot 36 (Axes C, D & B): Concurrent MainCache pipeline creation (Flags=0 + ReaderWriterLockSlim),
detached play-time SetProgram warm-up + immediate compute promotion, non-blocking disk-cache validation
drain, 64-bucket handle-hashed DescriptorResourceEpoch ring + 32-set rollover descriptor pools,
query-safe inline HelperShader Clear/Blit, VulkanRenderer/HostMemoryAllocator teardown ordering,
and 128 MiB LOH compaction threshold.

Driven by physical Segment 9 capture of IPA 904 / Lot 35 on Hogwarts Legacy (0100f7e00c70e000) and
Super Smash Bros. Ultimate (01006a800016e000), PID 9603:
- Main pipeline cache busy at worker lookup first try: 139 (demand waited 96 times, 19,855.1 ms,
  54 timeouts after 300 ms -> compiled cold in own cache -> 25 duplicate compiles / 17,036 ms;
  131 late creations / 62,142 ms on Hogwarts, 57 joined queued compiles / 10,809 ms on SSBU).
  Root cause: MainCache had ExternallySynchronizedBitExt and held an exclusive C# Lock across
  entire vkCreateGraphicsPipelines/vkCreateComputePipelines calls (including 100-1000 ms Metal
  lazy-library & PSO compilation), even though MoltenVK only takes _shaderCacheLock during
  getShaderLibraryImpl (~0.01 ms on HIT) and MVKShaderLibrary::ensureCompiled/rbSharedStates are
  internally synchronized.
- SetProgram blocked 3,508.4 ms across 198 calls on Hogwarts: under EnableAsyncCompile=true,
  playTimeWarmUp was false so newly translated compute/non-skippable programs left _detachedWarmUp
  false and stalled SetProgram waiting for the speculative warm-up pipeline before draw/dispatch.
- ProgramCheckLink blocked 5,624 sync waits (2,363 ms) on SSBU and 1,063 sync waits (1,402 ms) on
  Hogwarts during shader cache load because EnqueueForValidation & CheckCompilationBlocking still
  called synchronous CheckProgramLink(true) without draining PeekLinkStatus() first.
- Persistent descriptor sets (Sets 1/2/3) still rewrote 61,594 texture sets / 5 s on Hogwarts and
  created 1,873 descriptor pools (1,622 expanded) because global DescriptorResourceEpoch.ImageEpoch
  wiped every shader's PersistentSetCache on any unrelated TextureRelease, and MaxSets=8 rolled
  over hot non-UAB pools every 8 sets (~2 KiB inside a 16 KiB Metal page).
- SSBU ClearRenderTargetDepthStencil spent 1,521.5 ms across 1,781 calls with 871 helper submits
  (1,258.0 ms queue stall / 5 s) because CanInlineHelperDraw bailed out whenever HasActiveQueries
  was true, forcing FlushAllCommands() + rented CB submit even though SubmitCommands() already
  pauses/resets/resumes active queries identically.
- MoltenVK reported 317 MB (Hogwarts) / 304 MB (SSBU) GPU memory still allocated at DestroyDevice
  (VulkanRenderer.Dispose freed MemoryAllocator before releasing Textures/Samplers and
  HostMemoryAllocator.Dispose left any remaining _allocations unfreed); Hogwarts LOH retained
  195.4 MiB free fragmentation under 8-10% device memory, just below MinimumFreeBytes=256 MiB.

Changes (11 already-tracked upstream files, zero title-specific hardcoding, zero draw omissions):
1. PipelineCacheManager.cs (C6):
   Create MainCache with Flags=0 (externallySynchronized: false) and add internal ReaderWriterLockSlim
   _mainConcurrentLock (keeping Lock PipelineCreationLock & all method signatures intact for legacy
   probes): shared ReadLock for concurrent MainCache creations/lookups, exclusive WriteLock only for
   merges/checkpoints/recycle/dispose.
2. ShaderCollection.cs (C7 + D7a):
   - C7: Promote play-time compute warm-ups immediately at construction (!fromCache), detach initial
     warm-up from SetProgram for all compileInBackground programs (_detachedWarmUp = warmUpInitialPipeline),
     and promote shader modules on blocking CheckProgramLink.
   - D7a: Per-slot SlotEpochs + SlotBucketMasks in PersistentSetCache validated via lock-free-read
     DescriptorResourceEpoch.IsUnchanged (eliminating global wipes on unrelated TextureRelease), plus
     bounded 16/8/4/2/1 slot capacity (<= 8 KiB SOH, still trimmed by TrimDescriptorSets).
3. ParallelDiskCacheLoader.cs (C8):
   Drain already-linked programs via PeekLinkStatus() in EnqueueForValidation & CheckCompilationBlocking
   before ever invoking synchronous CheckProgramLink(true).
4. Auto.cs + DescriptorSetUpdater.cs (D7a):
   256-entry seqlock ring in DescriptorResourceEpoch keyed by 64-bit Vulkan handle BucketBit, updated
   before handle disposal in Auto<T>.DecrementReferenceCount() and checked per persistent cache slot.
5. DescriptorSetManager.cs (D7b):
   Keep first pool at MaxSets=8; scale hot replacement pools (replacing && !updateAfterBind &&
   descriptorsCount <= 64) to RolloverMaxSets=32 (fits in the same 16 KiB Metal page) with OOM fallback.
6. PipelineFull.cs + HelperShader.cs (D8):
   Add _queriesPaused + PauseActiveQueries()/ResumeActiveQueries() on PipelineFull, guard depth-only
   stencil clears from invoking HelperShader.Clear, and allow inline HelperShader Blit/Clear while
   queries are active.
7. VulkanRenderer.cs + HostMemoryAllocator.cs (B6):
   Snapshot and release Textures & Samplers before allocator disposal in VulkanRenderer.Dispose(),
   and free any remaining _allocations / _releaseCallbacks in HostMemoryAllocator.Dispose().
8. Switch.cs (B8):
   Lower LargeObjectHeapRequest.MinimumFreeBytes from 256 MiB to 128 MiB (still CompactOnce only on
   the runtime's own next blocking Gen2 under devicePercent <= 15; never forces GC.Collect).
"""
import hashlib
from pathlib import Path
from adapt_session import once

PIPELINE_CACHE = 'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DISK_LOADER = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs'
AUTO = 'src/Ryujinx.Graphics.Vulkan/Auto.cs'
DS_UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
DS_MANAGER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetManager.cs'
PIPELINE_FULL = 'src/Ryujinx.Graphics.Vulkan/PipelineFull.cs'
HELPER_SHADER = 'src/Ryujinx.Graphics.Vulkan/HelperShader.cs'
VULKAN_RENDERER = 'src/Ryujinx.Graphics.Vulkan/VulkanRenderer.cs'
HOST_ALLOCATOR = 'src/Ryujinx.Graphics.Vulkan/HostMemoryAllocator.cs'
SWITCH = 'src/Ryujinx.HLE/Switch.cs'

BASELINE = {
    PIPELINE_CACHE: 'b4d16e07c52fc5fb22e6bd5f525c7e1a8e0e288953e3b79a2e39ecfba48a5d73',
    SHADER_COLLECTION: 'b9f837f713d03099fbf0da544f932030be13474b17c9d6091b65b13004ad94d5',
    DISK_LOADER: '54770968b1c2475b627e8c0fa68bfdfbfeed57e2a428bb7df735a610bc26bd2d',
    AUTO: '82f8f355eec8144669e0fbe3cbbe0959972b1ca95a3577d9089a121f33d70944',
    DS_UPDATER: 'c117040a535c5ae3178e79941f407a577e6db77a6aecd546094c0fbbe5d46f6e',
    DS_MANAGER: 'f4ff1414a6f5f73af5c3c4f5f9811e6e8b5566a7f12066c68b42c8ec3d5c663c',
    PIPELINE_FULL: '1886e466f786ca9426c1cd0f814a4774786f7202be9b4fb1f3be03852d87e28b',
    HELPER_SHADER: '7f65520f341351d199b6a3f5b83ce10e52dd793f9ef3140980d6ef5b15adeef0',
    VULKAN_RENDERER: '0de8775ca2bdf82842b442d45800707abdefd1c98fc8566e853419f542165089',
    HOST_ALLOCATOR: '903bd502e872bfca6918bb4d27a11cd11ce5249c2b2c04473e1e3298480a9582',
    SWITCH: 'd11cda3b29de2cbff95cddef3a3def089ac52828e42944a24e57fe1b2e9c14df',
}


def apply(source: Path) -> list:
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == expected, f'{rel}: expected {expected}, got {actual}'

    # 1. PipelineCacheManager.cs (C6: concurrent MainCache creations via Flags=0 + ReaderWriterLockSlim)
    pcm_file = source / PIPELINE_CACHE
    once(
        pcm_file,
        """        private readonly Vk _api;
        private readonly Device _device;
        private readonly Lock _mainCacheLock;""",
        """        private readonly Vk _api;
        private readonly Device _device;
        private readonly Lock _mainCacheLock;
        // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): MainCache is created without
        // ExternallySynchronizedBitExt so MoltenVK only holds _shaderCacheLock during library lookup and compiles
        // Metal shader libraries & PSOs concurrently across threads. Shared ReadLock guards concurrent creations;
        // exclusive WriteLock guards merges, checkpoints, recycles, and disposal (null only in reflection probes).
        private readonly ReaderWriterLockSlim _mainConcurrentLock;

        private void EnterMainWriteLock()
        {
            if (_mainConcurrentLock != null)
            {
                _mainConcurrentLock.EnterWriteLock();
            }
            else
            {
                _mainCacheLock.Enter();
            }
        }

        private bool TryEnterMainWriteLock()
        {
            return _mainConcurrentLock != null
                ? _mainConcurrentLock.TryEnterWriteLock(0)
                : _mainCacheLock.TryEnter();
        }

        private void ExitMainWriteLock()
        {
            if (_mainConcurrentLock != null)
            {
                _mainConcurrentLock.ExitWriteLock();
            }
            else
            {
                _mainCacheLock.Exit();
            }
        }""",
    )
    once(
        pcm_file,
        """        public bool EnterMainCreation(Lock mainLock, bool tryOnly, out PipelineCache target)
        {
            while (true)
            {
                if (mainLock.TryEnter(tryOnly ? 0 : 2))
                {
                    target = MainCache;
                    return true;
                }

                if (Volatile.Read(ref _mainCheckpointHolders) != 0) // RewindBox (adapt_worker_library_share)
                {
                    _sideCacheLock.Enter();

                    if (_sideCache.Handle == 0)
                    {
                        _sideCache = CreateCache(null, "side");
                    }

                    target = _sideCache;
                    return true;
                }

                if (tryOnly)
                {
                    target = default;
                    return false;
                }
            }
        }

        public void ExitMainCreation(Lock mainLock, PipelineCache target)
        {
            if (target.Handle == MainCache.Handle)
            {
                mainLock.Exit();
            }
            else
            {
                _sidePipelineCount++;
                _sideCacheLock.Exit();
            }
        }""",
        """        public bool EnterMainCreation(Lock mainLock, bool tryOnly, out PipelineCache target)
        {
            int timeoutMs = tryOnly ? 0 : 2;
            ReaderWriterLockSlim rwLock = _mainConcurrentLock;

            while (true)
            {
                bool acquired = rwLock != null
                    ? rwLock.TryEnterReadLock(timeoutMs)
                    : mainLock.TryEnter(timeoutMs);

                if (acquired)
                {
                    target = MainCache;
                    return true;
                }

                if (Volatile.Read(ref _mainCheckpointHolders) != 0) // RewindBox (adapt_worker_library_share)
                {
                    _sideCacheLock.Enter();

                    if (_sideCache.Handle == 0)
                    {
                        _sideCache = CreateCache(null, "side");
                    }

                    target = _sideCache;
                    return true;
                }

                if (tryOnly)
                {
                    target = default;
                    return false;
                }
            }
        }

        public void ExitMainCreation(Lock mainLock, PipelineCache target)
        {
            if (target.Handle == MainCache.Handle)
            {
                if (_mainConcurrentLock != null)
                {
                    _mainConcurrentLock.ExitReadLock();
                }
                else
                {
                    mainLock.Exit();
                }
            }
            else
            {
                _sidePipelineCount++;
                _sideCacheLock.Exit();
            }
        }""",
    )
    once(
        pcm_file,
        """                // Publish the primary snapshot as soon as it can serve lookups. Keep
                // checkpointing frozen until the secondary snapshots are accounted for.
                if (accepted && staging.Handle != 0)
                {
                    Interlocked.Increment(ref _mainCheckpointHolders);
                    _mainCacheLock.Enter();
                    try
                    {
                        if (_disposed)
                        {
                            accepted = false;
                        }
                        else
                        {
                            ReadOnlySpan<PipelineCache> primary = stackalloc PipelineCache[] { staging };
                            accepted = MergeInto(_mainState.Cache, primary);
                            failed = !accepted;
                            if (accepted)
                            {
                                _mainState.HasUsableSnapshot = true;
                            }
                        }
                    }
                    finally
                    {
                        _mainCacheLock.Exit();
                        Interlocked.Decrement(ref _mainCheckpointHolders);
                    }""",
        """                // Publish the primary snapshot as soon as it can serve lookups. Keep
                // checkpointing frozen until the secondary snapshots are accounted for.
                if (accepted && staging.Handle != 0)
                {
                    Interlocked.Increment(ref _mainCheckpointHolders);
                    EnterMainWriteLock();
                    try
                    {
                        if (_disposed)
                        {
                            accepted = false;
                        }
                        else
                        {
                            ReadOnlySpan<PipelineCache> primary = stackalloc PipelineCache[] { staging };
                            accepted = MergeInto(_mainState.Cache, primary);
                            failed = !accepted;
                            if (accepted)
                            {
                                _mainState.HasUsableSnapshot = true;
                            }
                        }
                    }
                    finally
                    {
                        ExitMainWriteLock();
                        Interlocked.Decrement(ref _mainCheckpointHolders);
                    }""",
    )
    once(
        pcm_file,
        """                // The checkpoint protocol: render-thread creations go to the side cache while the main lock is held.
                Interlocked.Increment(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)
                _mainCacheLock.Enter();""",
        """                // The checkpoint protocol: render-thread creations go to the side cache while the main lock is held.
                Interlocked.Increment(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)
                EnterMainWriteLock();""",
    )
    once(
        pcm_file,
        """                finally
                {
                    _mainCacheLock.Exit();
                    Interlocked.Decrement(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)
                }
            }
            catch (Exception exception)
            {
                Logger.Warning?.PrintMsg(LogClass.Gpu, $"Vulkan main pipeline cache background load failed: {exception.Message}");
            }
            finally
            {
                // RewindBox (adapt_pipeline_cache_mapped_data): the driver accepted the snapshot, so main may reference its
                // data from here on: it stays mapped until main is destroyed (DisposeLocked), or is released now if the close
                // already destroyed main. Whatever path the load took (merged, merge failed, exception), never earlier.
                if (referenced)
                {
                    lock (_mainCacheLock)
                    {
                        if (_disposed)
                        {
                            snapshot.Dispose();
                        }
                        else
                        {
                            _mainDataSnapshot = snapshot;
                            Ryujinx.Common.EmbeddedLaunchDiagnostics.Record(
                                "pipelineCache", "mainDataMapped", detail: $"main {FormatSize(length)} referenced in its mapped file, " +
                                "not copied into memory (adapt_pipeline_cache_mapped_data)");
                        }
                    }""",
        """                finally
                {
                    ExitMainWriteLock();
                    Interlocked.Decrement(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)
                }
            }
            catch (Exception exception)
            {
                Logger.Warning?.PrintMsg(LogClass.Gpu, $"Vulkan main pipeline cache background load failed: {exception.Message}");
            }
            finally
            {
                // RewindBox (adapt_pipeline_cache_mapped_data): the driver accepted the snapshot, so main may reference its
                // data from here on: it stays mapped until main is destroyed (DisposeLocked), or is released now if the close
                // already destroyed main. Whatever path the load took (merged, merge failed, exception), never earlier.
                if (referenced)
                {
                    EnterMainWriteLock();
                    try
                    {
                        if (_disposed)
                        {
                            snapshot.Dispose();
                        }
                        else
                        {
                            _mainDataSnapshot = snapshot;
                            Ryujinx.Common.EmbeddedLaunchDiagnostics.Record(
                                "pipelineCache", "mainDataMapped", detail: $"main {FormatSize(length)} referenced in its mapped file, " +
                                "not copied into memory (adapt_pipeline_cache_mapped_data)");
                        }
                    }
                    finally
                    {
                        ExitMainWriteLock();
                    }""",
    )
    once(
        pcm_file,
        """            _api = api;
            _device = device;
            _mainCacheLock = mainCacheLock;""",
        """            _api = api;
            _device = device;
            _mainCacheLock = mainCacheLock;
            _mainConcurrentLock = new ReaderWriterLockSlim(LockRecursionPolicy.NoRecursion);""",
    )
    once(
        pcm_file,
        """                _pendingMainSnapshot = OpenSnapshot(mainCachePath, MainCacheBudget);
                mainSnapshotBytes = _pendingMainSnapshot?.Length ?? 0;
                mainCache = CreateCache(null, "main");""",
        """                _pendingMainSnapshot = OpenSnapshot(mainCachePath, MainCacheBudget);
                mainSnapshotBytes = _pendingMainSnapshot?.Length ?? 0;
                mainCache = CreateCache(null, "main", externallySynchronized: false);""",
    )
    once(
        pcm_file,
        """                if (wait)
                {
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
                else
                {
                    // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): non-demand background workers
                    // previously waited 0 ms on brief main-lock contention and immediately recompiled in their own cache.
                    // Bound the retry to 100 ms, aborting immediately on a checkpoint/share/dispose, without altering
                    // demand-thread MainLookupLockWait counters.
                    long start = System.Diagnostics.Stopwatch.GetTimestamp();
                    int outcome;

                    while (true)
                    {
                        if (_mainLookupStop())
                        {
                            outcome = 0;
                            break;
                        }

                        if (mainLock.TryEnter(1))
                        {
                            outcome = 1;
                            break;
                        }

                        if (System.Diagnostics.Stopwatch.GetTimestamp() - start >= MainLookupLockWait.WorkerBoundTicks)
                        {
                            outcome = -1;
                            break;
                        }
                    }""",
        """                ReaderWriterLockSlim rwLock = _mainConcurrentLock;

                if (wait)
                {
                    int outcome = rwLock != null
                        ? MainLookupLockWait.WaitRead(rwLock, _mainLookupStop, MainLookupLockWait.BoundTicks, out waitedTicks)
                        : MainLookupLockWait.Wait(mainLock, _mainLookupStop, MainLookupLockWait.BoundTicks, out waitedTicks);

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
                else
                {
                    // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): non-demand background workers
                    // previously waited 0 ms on brief main-lock contention and immediately recompiled in their own cache.
                    // Bound the retry to 100 ms, aborting immediately on a checkpoint/share/dispose, without altering
                    // demand-thread MainLookupLockWait counters.
                    long start = System.Diagnostics.Stopwatch.GetTimestamp();
                    int outcome;

                    while (true)
                    {
                        if (_mainLookupStop())
                        {
                            outcome = 0;
                            break;
                        }

                        bool acquired = rwLock != null
                            ? rwLock.TryEnterReadLock(1)
                            : mainLock.TryEnter(1);

                        if (acquired)
                        {
                            outcome = 1;
                            break;
                        }

                        if (System.Diagnostics.Stopwatch.GetTimestamp() - start >= MainLookupLockWait.WorkerBoundTicks)
                        {
                            outcome = -1;
                            break;
                        }
                    }""",
    )
    once(
        pcm_file,
        """                return outcome;
            }

            internal static string Summary()""",
        """                return outcome;
            }

            internal static int WaitRead(ReaderWriterLockSlim rwLock, Func<bool> stop, long boundTicks, out long waitedTicks)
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

                    if (rwLock.TryEnterReadLock(1))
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

            internal static string Summary()""",
    )
    once(
        pcm_file,
        """            Interlocked.Increment(ref _mainCheckpointHolders);

            if (!_mainCacheLock.TryEnter())
            {
                Interlocked.Decrement(ref _mainCheckpointHolders);
                Interlocked.Increment(ref _sharesBusy);
                return;
            }""",
        """            Interlocked.Increment(ref _mainCheckpointHolders);

            if (!TryEnterMainWriteLock())
            {
                Interlocked.Decrement(ref _mainCheckpointHolders);
                Interlocked.Increment(ref _sharesBusy);
                return;
            }""",
    )
    once(
        pcm_file,
        """            finally
            {
                MergeSideCache();
                _mainCacheLock.Exit();
                Interlocked.Decrement(ref _mainCheckpointHolders);
            }

            if (line != null)""",
        """            finally
            {
                MergeSideCache();
                ExitMainWriteLock();
                Interlocked.Decrement(ref _mainCheckpointHolders);
            }

            if (line != null)""",
    )
    once(
        pcm_file,
        """            Interlocked.Increment(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)

            if (!_mainCacheLock.TryEnter())
            {
                Interlocked.Decrement(ref _mainCheckpointHolders);
                return;
            }""",
        """            Interlocked.Increment(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)

            if (!TryEnterMainWriteLock())
            {
                Interlocked.Decrement(ref _mainCheckpointHolders);
                return;
            }""",
    )
    once(
        pcm_file,
        """            finally
            {
                // RewindBox (adapt_checkpoint_side_cache): the side cache joins main before the main lock is released.
                MergeSideCache();
                _mainCacheLock.Exit();
                Interlocked.Decrement(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)
            }""",
        """            finally
            {
                // RewindBox (adapt_checkpoint_side_cache): the side cache joins main before the main lock is released.
                MergeSideCache();
                ExitMainWriteLock();
                Interlocked.Decrement(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)
            }""",
    )
    once(
        pcm_file,
        """            Interlocked.Increment(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)
            _mainCacheLock.Enter();

            try
            {
                if (_disposed || Interlocked.Read(ref main.Generation) == main.SavedGeneration)""",
        """            Interlocked.Increment(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)
            EnterMainWriteLock();

            try
            {
                if (_disposed || Interlocked.Read(ref main.Generation) == main.SavedGeneration)""",
    )
    once(
        pcm_file,
        """            finally
            {
                MergeSideCache();
                _mainCacheLock.Exit();
                Interlocked.Decrement(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)
            }
        }

        // RewindBox (adapt_pipeline_cache_compact):""",
        """            finally
            {
                MergeSideCache();
                ExitMainWriteLock();
                Interlocked.Decrement(ref _mainCheckpointHolders); // RewindBox (adapt_worker_library_share)
            }
        }

        // RewindBox (adapt_pipeline_cache_compact):""",
    )
    once(
        pcm_file,
        """            bool mainFileHoldsWorkers = false; // RewindBox (adapt_pipeline_snapshot_retire)

            lock (_mainCacheLock)
            {
                Logger.Info?.PrintMsg(LogClass.Gpu, ShareSummaryLocked("session, at close")); // RewindBox (adapt_worker_library_share)""",
        """            bool mainFileHoldsWorkers = false; // RewindBox (adapt_pipeline_snapshot_retire)

            EnterMainWriteLock();
            try
            {
                Logger.Info?.PrintMsg(LogClass.Gpu, ShareSummaryLocked("session, at close")); // RewindBox (adapt_worker_library_share)""",
    )
    once(
        pcm_file,
        """                    // Main's file holds main's content (written now or before), so every worker's and their merged files'.
                    mainFileHoldsWorkers = !_mainState.Frozen && !string.IsNullOrEmpty(_mainState.Path) &&
                        Interlocked.Read(ref _mainState.Generation) == Interlocked.Read(ref _mainState.SavedGeneration);
                }
            }

            foreach (CacheState state in _workerStates)""",
        """                    // Main's file holds main's content (written now or before), so every worker's and their merged files'.
                    mainFileHoldsWorkers = !_mainState.Frozen && !string.IsNullOrEmpty(_mainState.Path) &&
                        Interlocked.Read(ref _mainState.Generation) == Interlocked.Read(ref _mainState.SavedGeneration);
                }
            }
            finally
            {
                ExitMainWriteLock();
            }

            foreach (CacheState state in _workerStates)""",
    )
    once(
        pcm_file,
        """            try
            {
                replacement = CreateCache(null, state.Description);
            }""",
        """            try
            {
                replacement = CreateCache(null, state.Description, externallySynchronized: !ReferenceEquals(state, _mainState));
            }""",
    )
    once(
        pcm_file,
        """            if (ReferenceEquals(worker, _mainState) || size <= 0 || size > _mainState.Budget)
            {
                return;
            }

            lock (_mainCacheLock)
            {
                // Main pipeline creation uses this same lock. The worker that""",
        """            if (ReferenceEquals(worker, _mainState) || size <= 0 || size > _mainState.Budget)
            {
                return;
            }

            Interlocked.Increment(ref _mainCheckpointHolders);
            EnterMainWriteLock();
            try
            {
                // Main pipeline creation uses this same lock. The worker that""",
    )
    once(
        pcm_file,
        """                    if (mergedSize >= 0)
                    {
                        _mainState.OnMeasured(mergedSize);
                    }
                }
            }
        }""",
        """                    if (mergedSize >= 0)
                    {
                        _mainState.OnMeasured(mergedSize);
                    }
                }
            }
            finally
            {
                MergeSideCache();
                ExitMainWriteLock();
                Interlocked.Decrement(ref _mainCheckpointHolders);
            }
        }""",
    )
    once(
        pcm_file,
        """        private PipelineCache CreateCache(MappedSnapshot snapshot, string description)
        {
            return CreateCache(snapshot, description, out _);
        }

        private unsafe PipelineCache CreateCache(MappedSnapshot snapshot, string description, out bool snapshotAccepted,
            bool referenceData = false)
        {
            snapshotAccepted = false;
            PipelineCache pipelineCache;
            // RewindBox (adapt_pipeline_cache_mapped_data): asks the driver to reference the snapshot's data, not copy it.
            MappedCacheDataInfo referenceInfo = new() { SType = (StructureType)MappedCacheDataSType };
            PipelineCacheCreateInfo createInfo = new()
            {
                SType = StructureType.PipelineCacheCreateInfo,
                PNext = referenceData && snapshot != null ? &referenceInfo : null,
                Flags = _createFlags,""",
        """        private PipelineCache CreateCache(MappedSnapshot snapshot, string description, bool externallySynchronized = true)
        {
            return CreateCache(snapshot, description, out _, externallySynchronized: externallySynchronized);
        }

        private unsafe PipelineCache CreateCache(MappedSnapshot snapshot, string description, out bool snapshotAccepted,
            bool referenceData = false, bool externallySynchronized = true)
        {
            snapshotAccepted = false;
            PipelineCache pipelineCache;
            // RewindBox (adapt_pipeline_cache_mapped_data): asks the driver to reference the snapshot's data, not copy it.
            MappedCacheDataInfo referenceInfo = new() { SType = (StructureType)MappedCacheDataSType };
            PipelineCacheCreateInfo createInfo = new()
            {
                SType = StructureType.PipelineCacheCreateInfo,
                PNext = referenceData && snapshot != null ? &referenceInfo : null,
                Flags = externallySynchronized ? _createFlags : 0,""",
    )
    once(
        pcm_file,
        """        public unsafe void Dispose()
        {
            // RewindBox (adapt_pipeline_cache_persist): a pause checkpoint in flight finishes before the caches are destroyed.
            lock (_mainCacheLock)
            {
                DisposeLocked();
            }
        }""",
        """        public unsafe void Dispose()
        {
            // RewindBox (adapt_pipeline_cache_persist): a pause checkpoint in flight finishes before the caches are destroyed.
            EnterMainWriteLock();
            try
            {
                DisposeLocked();
            }
            finally
            {
                ExitMainWriteLock();
            }
        }""",
    )

    # 2. Auto.cs (D7a: 256-entry lock-free-read seqlock ring hashed by 64-bit handle)
    auto_file = source / AUTO
    once(
        auto_file,
        """    // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): monotonic epochs incremented before
    // underlying Vulkan resource handles are destroyed, guaranteeing cross-CB persistent descriptor sets never
    // match stale or recycled handles.
    internal static class DescriptorResourceEpoch
    {
        internal static long ImageEpoch = 1;
        internal static long BufferEpoch = 1;
    }""",
        """    // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): 64-bucket handle-hashed seqlock
    // ring invalidated before underlying Vulkan handles are destroyed. Unrelated TextureRelease/BufferDispose
    // calls only invalidate persistent descriptor cache slots whose 64-bit handle mask collides with the freed
    // handle, eliminating global per-frame persistent descriptor wipes with zero locks on the hot read path.
    internal static class DescriptorResourceEpoch
    {
        private const int RingSize = 256;
        private const int RingMask = RingSize - 1;

        private sealed class Ring
        {
            public readonly Lock WriteLock = new();
            public long Epoch = 1;
            public readonly long[] EntryEpochs = new long[RingSize];
            public readonly ulong[] EntryMasks = new ulong[RingSize];
        }

        private static readonly Ring _imageRing = new();
        private static readonly Ring _bufferRing = new();

        internal static long CurrentImageEpoch
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => Volatile.Read(ref _imageRing.Epoch);
        }

        internal static long CurrentBufferEpoch
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => Volatile.Read(ref _bufferRing.Epoch);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        internal static ulong BucketBit(ulong handle)
        {
            if (handle == 0)
            {
                return 0;
            }

            ulong mixed = (handle >> 4) ^ (handle >> 12) ^ (handle >> 22);
            return 1UL << ((int)mixed & 63);
        }

        internal static void NoteImageDestroyed(ulong handle) => NoteDestroyed(_imageRing, handle);
        internal static void NoteBufferDestroyed(ulong handle) => NoteDestroyed(_bufferRing, handle);

        private static void NoteDestroyed(Ring ring, ulong handle)
        {
            ulong bit = handle != 0 ? BucketBit(handle) : ulong.MaxValue;
            lock (ring.WriteLock)
            {
                long next = ring.Epoch + 1;
                int idx = (int)next & RingMask;
                Volatile.Write(ref ring.EntryEpochs[idx], 0);
                Thread.MemoryBarrier();
                Volatile.Write(ref ring.EntryMasks[idx], bit);
                Volatile.Write(ref ring.EntryEpochs[idx], next);
                Volatile.Write(ref ring.Epoch, next);
            }
        }

        internal static bool IsUnchanged(bool isBuffer, long slotEpoch, ulong slotMask, long currentEpoch)
        {
            if (slotEpoch == currentEpoch)
            {
                return true;
            }

            long delta = currentEpoch - slotEpoch;
            if ((ulong)delta > RingSize)
            {
                return false;
            }

            Ring ring = isBuffer ? _bufferRing : _imageRing;

            for (long seq = slotEpoch + 1; seq <= currentEpoch; seq++)
            {
                int idx = (int)seq & RingMask;
                long e1 = Volatile.Read(ref ring.EntryEpochs[idx]);
                if (e1 != seq)
                {
                    return false;
                }

                ulong m = Volatile.Read(ref ring.EntryMasks[idx]);
                Thread.MemoryBarrier();
                long e2 = Volatile.Read(ref ring.EntryEpochs[idx]);
                if (e2 != seq || (m & slotMask) != 0)
                {
                    return false;
                }
            }

            return true;
        }
    }""",
    )
    once(
        auto_file,
        """                // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): compile-time folded per
                // generic specialization; invalidates persistent descriptor caches before the Vulkan handle frees.
                if (typeof(T) == typeof(DisposableImageView) ||
                    typeof(T) == typeof(DisposableSampler) ||
                    typeof(T) == typeof(DisposableBufferView))
                {
                    Interlocked.Increment(ref DescriptorResourceEpoch.ImageEpoch);
                }
                else if (typeof(T) == typeof(DisposableBuffer))
                {
                    Interlocked.Increment(ref DescriptorResourceEpoch.BufferEpoch);
                }""",
        """                // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): compile-time folded per
                // generic specialization; records the destroyed Vulkan handle bucket before the handle frees.
                if (typeof(T) == typeof(DisposableImageView))
                {
                    DescriptorResourceEpoch.NoteImageDestroyed(Unsafe.As<T, DisposableImageView>(ref _value).Value.Handle);
                }
                else if (typeof(T) == typeof(DisposableSampler))
                {
                    DescriptorResourceEpoch.NoteImageDestroyed(Unsafe.As<T, DisposableSampler>(ref _value).Value.Handle);
                }
                else if (typeof(T) == typeof(DisposableBufferView))
                {
                    DescriptorResourceEpoch.NoteImageDestroyed(Unsafe.As<T, DisposableBufferView>(ref _value).Value.Handle);
                }
                else if (typeof(T) == typeof(DisposableBuffer))
                {
                    DescriptorResourceEpoch.NoteBufferDestroyed(Unsafe.As<T, DisposableBuffer>(ref _value).Value.Handle);
                }""",
    )

    # 3. ShaderCollection.cs (C7: detached play-time warm-up & compute promotion + D7a: per-slot bucket epoch validation)
    sc_file = source / SHADER_COLLECTION
    once(
        sc_file,
        """            public readonly Auto<DescriptorSetCollection>[] Sets;
            public readonly ulong[] Hashes;
            public readonly byte[] Valid;
            public readonly byte[] Data;
            public readonly byte[] PairVictim;
            public readonly int Stride;
            public readonly int PairMask;
            public long Epoch;
            public int LastUseEpoch;

            public PersistentSetCache(int capacity, int stride, long epoch)
            {
                Sets = new Auto<DescriptorSetCollection>[capacity];
                Hashes = new ulong[capacity];
                Valid = new byte[capacity];
                Data = stride > 0 ? new byte[capacity * stride] : Array.Empty<byte>();
                int pairs = capacity >= 2 ? capacity >> 1 : 1;
                PairVictim = new byte[pairs];
                PairMask = pairs - 1;
                Stride = stride;
                Epoch = epoch;
                LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
            }""",
        """            public readonly Auto<DescriptorSetCollection>[] Sets;
            public readonly ulong[] Hashes;
            public readonly long[] SlotEpochs;
            public readonly ulong[] SlotBucketMasks;
            public readonly byte[] Valid;
            public readonly byte[] Data;
            public readonly byte[] PairVictim;
            public readonly int Stride;
            public readonly int PairMask;
            public int LastUseEpoch;

            public PersistentSetCache(int capacity, int stride)
            {
                Sets = new Auto<DescriptorSetCollection>[capacity];
                Hashes = new ulong[capacity];
                SlotEpochs = new long[capacity];
                SlotBucketMasks = new ulong[capacity];
                Valid = new byte[capacity];
                Data = stride > 0 ? new byte[capacity * stride] : Array.Empty<byte>();
                int pairs = capacity >= 2 ? capacity >> 1 : 1;
                PairVictim = new byte[pairs];
                PairMask = pairs - 1;
                Stride = stride;
                LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
            }""",
    )
    once(
        sc_file,
        """            if (IsCompute && playTimeWarmUp && compileInBackground)
            {
                PromoteBackgroundCompilation();
            }""",
        """            if (IsCompute && !fromCache && compileInBackground)
            {
                PromoteBackgroundCompilation();
            }""",
    )
    once(
        sc_file,
        """            _playTimeWarmUp = playTimeWarmUp && warmUpInitialPipeline;
            _detachedWarmUp = (fromCache || _playTimeWarmUp) && warmUpInitialPipeline;
            _firstBackgroundUse = !fromCache;""",
        """            _playTimeWarmUp = playTimeWarmUp && warmUpInitialPipeline;
            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): detach initial pipeline warm-up
            // from SetProgram for all background-compiled programs so SetProgram never stalls waiting for a speculative
            // warm-up before a draw/dispatch demands the exact pipeline (zero draw/dispatch omissions).
            _detachedWarmUp = warmUpInitialPipeline;
            _firstBackgroundUse = !fromCache;""",
    )
    once(
        sc_file,
        """            if (blocking && _playTimeWarmUp)
            {
                foreach (Shader shader in _shaders)
                {
                    shader.PromoteCompilation();
                }
            }""",
        """            if (blocking && (_playTimeWarmUp || _detachedWarmUp))
            {
                foreach (Shader shader in _shaders)
                {
                    shader.PromoteCompilation();
                }
            }""",
    )
    once(
        sc_file,
        """        internal Auto<DescriptorSetCollection> TryGetPersistentDescriptorSet(
            int setIndex,
            ReadOnlySpan<byte> data,
            out ulong hash,
            out bool hit,
            out bool isNew,
            out int slot)
        {
            hit = false;
            isNew = false;
            slot = -1;

            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                hash = 0;
                return null;
            }

            hash = HashDescriptorData(data);

            if (data.Length <= 0 ||
                (uint)setIndex >= (uint)_plce.DescriptorSetLayoutsUpdateAfterBind.Length ||
                _plce.DescriptorSetLayoutsUpdateAfterBind[setIndex])
            {
                return null;
            }

            long epoch = setIndex == PipelineBase.StorageSetIndex
                ? Volatile.Read(ref DescriptorResourceEpoch.BufferEpoch)
                : Volatile.Read(ref DescriptorResourceEpoch.ImageEpoch);

            PersistentSetCache[] caches = _persistentCaches ??= new PersistentSetCache[Templates.Length];
            PersistentSetCache cache = caches[setIndex];

            if (cache == null || cache.Stride != data.Length)
            {
                if (cache != null)
                {
                    _plce.UnregisterPersistentCache(cache);
                }

                cache = new PersistentSetCache(PersistentSetSlotCapacity(data.Length), data.Length, epoch);
                caches[setIndex] = cache;
                _plce.RegisterPersistentCache(cache);
            }
            else if (cache.Epoch != epoch)
            {
                // Keep allocated Vulkan sets for zero-pool-churn in-place rewrite once idle.
                cache.Epoch = epoch;
                Array.Clear(cache.Valid);
            }

            int stride = cache.Stride;
            Auto<DescriptorSetCollection>[] sets = cache.Sets;
            ulong[] hashes = cache.Hashes;
            byte[] valid = cache.Valid;
            byte[] buffer = cache.Data;
            CommandBufferPool cbp = _gd.CommandBufferPool;

            if (sets.Length == 1)
            {
                Auto<DescriptorSetCollection> single = sets[0];
                if (valid[0] != 0 && single != null && hashes[0] == hash &&
                    data.SequenceEqual(buffer.AsSpan(0, stride)))
                {
                    cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                    hit = true;
                    return single;
                }

                if (single == null)
                {
                    single = _plce.AllocatePersistentDescriptorSet(setIndex);
                    sets[0] = single;
                    valid[0] = 0;
                    isNew = true;
                    slot = 0;
                    return single;
                }

                if (!single.HasRentedCommandBufferDependency(cbp))
                {
                    valid[0] = 0;
                    slot = 0;
                    return single;
                }

                return null;
            }

            int pair = (int)(hash ^ (hash >> 32)) & cache.PairMask;
            int baseSlot = pair << 1;

            Auto<DescriptorSetCollection> way0 = sets[baseSlot];
            if (valid[baseSlot] != 0 && way0 != null && hashes[baseSlot] == hash &&
                data.SequenceEqual(buffer.AsSpan(baseSlot * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way0;
            }

            Auto<DescriptorSetCollection> way1 = sets[baseSlot + 1];
            if (valid[baseSlot + 1] != 0 && way1 != null && hashes[baseSlot + 1] == hash &&
                data.SequenceEqual(buffer.AsSpan((baseSlot + 1) * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way1;
            }

            // Pick a target slot that is either unallocated or idle (not referenced by any in-flight CB).
            int target = -1;
            if (valid[baseSlot] == 0 && (way0 == null || !way0.HasRentedCommandBufferDependency(cbp)))
            {
                target = baseSlot;
            }
            else if (valid[baseSlot + 1] == 0 && (way1 == null || !way1.HasRentedCommandBufferDependency(cbp)))
            {
                target = baseSlot + 1;
            }
            else
            {
                int victimOffset = cache.PairVictim[pair];
                int first = baseSlot + victimOffset;
                int second = baseSlot + (victimOffset ^ 1);
                Auto<DescriptorSetCollection> firstSet = sets[first];
                Auto<DescriptorSetCollection> secondSet = sets[second];

                if (firstSet == null || !firstSet.HasRentedCommandBufferDependency(cbp))
                {
                    target = first;
                    cache.PairVictim[pair] = (byte)(victimOffset ^ 1);
                }
                else if (secondSet == null || !secondSet.HasRentedCommandBufferDependency(cbp))
                {
                    target = second;
                    cache.PairVictim[pair] = (byte)victimOffset;
                }
            }

            if (target < 0)
            {
                // Both persistent slots in this pair are still in flight: fall back to per-CB cache.
                return null;
            }

            Auto<DescriptorSetCollection> chosen = sets[target];
            if (chosen == null)
            {
                chosen = _plce.AllocatePersistentDescriptorSet(setIndex);
                sets[target] = chosen;
                isNew = true;
            }

            valid[target] = 0;
            slot = target;
            return chosen;
        }

        internal void CommitPersistentDescriptorSet(int setIndex, int slot, ReadOnlySpan<byte> data, ulong hash)
        {
            PersistentSetCache cache = _persistentCaches?[setIndex];
            if (cache == null || (uint)slot >= (uint)cache.Sets.Length || cache.Stride != data.Length)
            {
                return;
            }

            data.CopyTo(cache.Data.AsSpan(slot * cache.Stride, cache.Stride));
            cache.Hashes[slot] = hash;
            cache.Valid[slot] = 1;
            cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
        }

        private static int PersistentSetSlotCapacity(int length)
        {
            if (length <= 256)
            {
                return 8;
            }

            if (length <= 1024)
            {
                return 4;
            }

            if (length <= 4096)
            {
                return 2;
            }

            return 1;
        }""",
        """        private static bool IsPersistentSlotValid(PersistentSetCache cache, int idx, bool isBuffer, long currentEpoch)
        {
            if (cache.Valid[idx] == 0 || cache.Sets[idx] == null)
            {
                return false;
            }

            long slotEpoch = cache.SlotEpochs[idx];
            if (slotEpoch == currentEpoch)
            {
                return true;
            }

            if (DescriptorResourceEpoch.IsUnchanged(isBuffer, slotEpoch, cache.SlotBucketMasks[idx], currentEpoch))
            {
                cache.SlotEpochs[idx] = currentEpoch;
                return true;
            }

            cache.Valid[idx] = 0;
            return false;
        }

        internal Auto<DescriptorSetCollection> TryGetPersistentDescriptorSet(
            int setIndex,
            ReadOnlySpan<byte> data,
            out ulong hash,
            out long lookupEpoch,
            out bool hit,
            out bool isNew,
            out int slot)
        {
            hit = false;
            isNew = false;
            slot = -1;
            lookupEpoch = 0;

            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                hash = 0;
                return null;
            }

            hash = HashDescriptorData(data);

            if (data.Length <= 0 ||
                (uint)setIndex >= (uint)_plce.DescriptorSetLayoutsUpdateAfterBind.Length ||
                _plce.DescriptorSetLayoutsUpdateAfterBind[setIndex])
            {
                return null;
            }

            bool isBuffer = setIndex == PipelineBase.StorageSetIndex;
            long epoch = isBuffer
                ? DescriptorResourceEpoch.CurrentBufferEpoch
                : DescriptorResourceEpoch.CurrentImageEpoch;
            lookupEpoch = epoch;

            PersistentSetCache[] caches = _persistentCaches ??= new PersistentSetCache[Templates.Length];
            PersistentSetCache cache = caches[setIndex];

            if (cache == null || cache.Stride != data.Length)
            {
                if (cache != null)
                {
                    _plce.UnregisterPersistentCache(cache);
                }

                cache = new PersistentSetCache(PersistentSetSlotCapacity(data.Length), data.Length);
                caches[setIndex] = cache;
                _plce.RegisterPersistentCache(cache);
            }

            int stride = cache.Stride;
            Auto<DescriptorSetCollection>[] sets = cache.Sets;
            ulong[] hashes = cache.Hashes;
            byte[] valid = cache.Valid;
            byte[] buffer = cache.Data;
            CommandBufferPool cbp = _gd.CommandBufferPool;

            if (sets.Length == 1)
            {
                Auto<DescriptorSetCollection> single = sets[0];
                if (IsPersistentSlotValid(cache, 0, isBuffer, epoch) && hashes[0] == hash &&
                    data.SequenceEqual(buffer.AsSpan(0, stride)))
                {
                    cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                    hit = true;
                    return single;
                }

                if (single == null)
                {
                    single = _plce.AllocatePersistentDescriptorSet(setIndex);
                    sets[0] = single;
                    valid[0] = 0;
                    isNew = true;
                    slot = 0;
                    return single;
                }

                if (!single.HasRentedCommandBufferDependency(cbp))
                {
                    valid[0] = 0;
                    slot = 0;
                    return single;
                }

                return null;
            }

            int pair = (int)(hash ^ (hash >> 32)) & cache.PairMask;
            int baseSlot = pair << 1;

            Auto<DescriptorSetCollection> way0 = sets[baseSlot];
            if (IsPersistentSlotValid(cache, baseSlot, isBuffer, epoch) && hashes[baseSlot] == hash &&
                data.SequenceEqual(buffer.AsSpan(baseSlot * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way0;
            }

            Auto<DescriptorSetCollection> way1 = sets[baseSlot + 1];
            if (IsPersistentSlotValid(cache, baseSlot + 1, isBuffer, epoch) && hashes[baseSlot + 1] == hash &&
                data.SequenceEqual(buffer.AsSpan((baseSlot + 1) * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way1;
            }

            // Pick a target slot that is either unallocated/invalidated or idle (not referenced by any in-flight CB).
            int target = -1;
            if (valid[baseSlot] == 0 && (way0 == null || !way0.HasRentedCommandBufferDependency(cbp)))
            {
                target = baseSlot;
            }
            else if (valid[baseSlot + 1] == 0 && (way1 == null || !way1.HasRentedCommandBufferDependency(cbp)))
            {
                target = baseSlot + 1;
            }
            else
            {
                int victimOffset = cache.PairVictim[pair];
                int first = baseSlot + victimOffset;
                int second = baseSlot + (victimOffset ^ 1);
                Auto<DescriptorSetCollection> firstSet = sets[first];
                Auto<DescriptorSetCollection> secondSet = sets[second];

                if (firstSet == null || !firstSet.HasRentedCommandBufferDependency(cbp))
                {
                    target = first;
                    cache.PairVictim[pair] = (byte)(victimOffset ^ 1);
                }
                else if (secondSet == null || !secondSet.HasRentedCommandBufferDependency(cbp))
                {
                    target = second;
                    cache.PairVictim[pair] = (byte)victimOffset;
                }
            }

            if (target < 0)
            {
                // Both persistent slots in this pair are still in flight: fall back to per-CB cache.
                return null;
            }

            Auto<DescriptorSetCollection> chosen = sets[target];
            if (chosen == null)
            {
                chosen = _plce.AllocatePersistentDescriptorSet(setIndex);
                sets[target] = chosen;
                isNew = true;
            }

            valid[target] = 0;
            slot = target;
            return chosen;
        }

        internal void CommitPersistentDescriptorSet(
            int setIndex,
            int slot,
            ReadOnlySpan<byte> data,
            ulong hash,
            long epoch,
            ulong bucketMask)
        {
            PersistentSetCache cache = _persistentCaches?[setIndex];
            if (cache == null || (uint)slot >= (uint)cache.Sets.Length || cache.Stride != data.Length)
            {
                return;
            }

            data.CopyTo(cache.Data.AsSpan(slot * cache.Stride, cache.Stride));
            cache.Hashes[slot] = hash;
            cache.SlotEpochs[slot] = epoch;
            cache.SlotBucketMasks[slot] = bucketMask;
            cache.Valid[slot] = 1;
            cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
        }

        private static int PersistentSetSlotCapacity(int length)
        {
            if (length <= 512)
            {
                return 16;
            }

            if (length <= 1024)
            {
                return 8;
            }

            if (length <= 2048)
            {
                return 4;
            }

            if (length <= 4096)
            {
                return 2;
            }

            return 1;
        }""",
    )

    # 4. DescriptorSetUpdater.cs (D7a: accumulate handle bucketMask for Sets 1/2/3 persistent cache commits)
    dsu_file = source / DS_UPDATER
    once(
        dsu_file,
        """            Span<byte> setData = _setData.AsSpan(0, template.Size);
            TemplateDataWriter tu = new(setData);
            long descriptorsWritten = 0;""",
        """            Span<byte> setData = _setData.AsSpan(0, template.Size);
            TemplateDataWriter tu = new(setData);
            long descriptorsWritten = 0;
            ulong bucketMask = 0;""",
    )
    once(
        dsu_file,
        """                    ReadOnlySpan<DescriptorBufferInfo> storageBuffers = _storageBuffers;

                    tu.Push(storageBuffers.Slice(binding, count));""",
        """                    ReadOnlySpan<DescriptorBufferInfo> storageBuffers = _storageBuffers.AsSpan(binding, count);

                    for (int i = 0; i < storageBuffers.Length; i++)
                    {
                        bucketMask |= DescriptorResourceEpoch.BucketBit(storageBuffers[i].Buffer.Handle);
                    }

                    tu.Push(storageBuffers);""",
    )
    once(
        dsu_file,
        """                                dst[i] = new DescriptorImageInfo
                                {
                                    Sampler = sampler,
                                    ImageView = imageView,
                                    ImageLayout = ImageLayout.General,
                                };
                            }
                        }
                        else
                        {
                            Span<BufferView> dst = tu.Reserve<BufferView>(count);

                            for (int i = 0; i < count; i++)
                            {
                                dst[i] = _bufferTextureRefs[binding + i]?.GetBufferView(cbs, false) ?? default;
                            }
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            tu.Push(_textureArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture, _dummySampler));
                        }
                        else
                        {
                            tu.Push(_textureArrayRefs[binding].Array.GetBufferViews(cbs));
                        }
                    }
                }
                else if (setIndex == PipelineBase.ImageSetIndex)
                {
                    if (!segment.IsArray)
                    {
                        int scratchLimit = EncodingPolicy.BindingSizedDescriptorScratch ? _images.Length : Constants.MaxImagesPerStage;
                        if ((uint)binding > (uint)scratchLimit || (uint)(binding + count) > (uint)scratchLimit)
                        {
                            throw new IndexOutOfRangeException();
                        }

                        if (segment.Type != ResourceType.BufferImage)
                        {
                            Span<DescriptorImageInfo> dst = tu.Reserve<DescriptorImageInfo>(count);

                            for (int i = 0; i < count; i++)
                            {
                                Auto<DisposableImageView> imageAuto = _imageRefs[binding + i].ImageView;
                                ImageView imageView;
                                if (imageAuto != null)
                                {
                                    imageView = imageAuto.Get(cbs).Value;
                                }
                                else
                                {
                                    EnsureDummyReferenced(cbs);
                                    imageView = _dummyImageViewValue;
                                }

                                dst[i] = new DescriptorImageInfo
                                {
                                    ImageView = imageView,
                                    ImageLayout = ImageLayout.General,
                                };
                            }
                        }
                        else
                        {
                            Span<BufferView> dst = tu.Reserve<BufferView>(count);

                            for (int i = 0; i < count; i++)
                            {
                                dst[i] = _bufferImageRefs[binding + i]?.GetBufferView(cbs, true) ?? default;
                            }
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            tu.Push(_imageArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture));
                        }
                        else
                        {
                            tu.Push(_imageArrayRefs[binding].Array.GetBufferViews(cbs));
                        }
                    }
                }
            }

            // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): Sets 1 (Storage), 2 (Texture),
            // and 3 (Image) use bounded cross-CB persistent descriptor sets validated by DescriptorResourceEpoch,
            // eliminating redundant vkUpdateDescriptorSetWithTemplate writes across CB boundaries. Set 0 (Uniform)
            // and in-flight overflow stay on the per-CB ring.
            DescriptorSet[] sets;

            if (setIndex is PipelineBase.StorageSetIndex or PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex)
            {
                Auto<DescriptorSetCollection> persistent = program.TryGetPersistentDescriptorSet(
                    setIndex,
                    setData,
                    out ulong setHash,
                    out bool persistentHit,
                    out bool persistentIsNew,
                    out int persistentSlot);

                if (persistentHit)
                {
                    sets = persistent.Get(cbs).GetSets();
                }
                else if (persistent != null)
                {
                    var dsc = persistent.Get(cbs);
                    if (!program.HasMinimalLayout && persistentIsNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }

                    sets = dsc.GetSets();
                    WriteSetData(sets[0], template, setData);
                    program.CommitPersistentDescriptorSet(setIndex, persistentSlot, setData, setHash);""",
        """                                bucketMask |= DescriptorResourceEpoch.BucketBit(imageView.Handle) |
                                              DescriptorResourceEpoch.BucketBit(sampler.Handle);
                                dst[i] = new DescriptorImageInfo
                                {
                                    Sampler = sampler,
                                    ImageView = imageView,
                                    ImageLayout = ImageLayout.General,
                                };
                            }
                        }
                        else
                        {
                            Span<BufferView> dst = tu.Reserve<BufferView>(count);

                            for (int i = 0; i < count; i++)
                            {
                                BufferView bv = _bufferTextureRefs[binding + i]?.GetBufferView(cbs, false) ?? default;
                                bucketMask |= DescriptorResourceEpoch.BucketBit(bv.Handle);
                                dst[i] = bv;
                            }
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            ReadOnlySpan<DescriptorImageInfo> infos = _textureArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture, _dummySampler);
                            for (int i = 0; i < infos.Length; i++)
                            {
                                bucketMask |= DescriptorResourceEpoch.BucketBit(infos[i].ImageView.Handle) |
                                              DescriptorResourceEpoch.BucketBit(infos[i].Sampler.Handle);
                            }

                            tu.Push(infos);
                        }
                        else
                        {
                            ReadOnlySpan<BufferView> views = _textureArrayRefs[binding].Array.GetBufferViews(cbs);
                            for (int i = 0; i < views.Length; i++)
                            {
                                bucketMask |= DescriptorResourceEpoch.BucketBit(views[i].Handle);
                            }

                            tu.Push(views);
                        }
                    }
                }
                else if (setIndex == PipelineBase.ImageSetIndex)
                {
                    if (!segment.IsArray)
                    {
                        int scratchLimit = EncodingPolicy.BindingSizedDescriptorScratch ? _images.Length : Constants.MaxImagesPerStage;
                        if ((uint)binding > (uint)scratchLimit || (uint)(binding + count) > (uint)scratchLimit)
                        {
                            throw new IndexOutOfRangeException();
                        }

                        if (segment.Type != ResourceType.BufferImage)
                        {
                            Span<DescriptorImageInfo> dst = tu.Reserve<DescriptorImageInfo>(count);

                            for (int i = 0; i < count; i++)
                            {
                                Auto<DisposableImageView> imageAuto = _imageRefs[binding + i].ImageView;
                                ImageView imageView;
                                if (imageAuto != null)
                                {
                                    imageView = imageAuto.Get(cbs).Value;
                                }
                                else
                                {
                                    EnsureDummyReferenced(cbs);
                                    imageView = _dummyImageViewValue;
                                }

                                bucketMask |= DescriptorResourceEpoch.BucketBit(imageView.Handle);
                                dst[i] = new DescriptorImageInfo
                                {
                                    ImageView = imageView,
                                    ImageLayout = ImageLayout.General,
                                };
                            }
                        }
                        else
                        {
                            Span<BufferView> dst = tu.Reserve<BufferView>(count);

                            for (int i = 0; i < count; i++)
                            {
                                BufferView bv = _bufferImageRefs[binding + i]?.GetBufferView(cbs, true) ?? default;
                                bucketMask |= DescriptorResourceEpoch.BucketBit(bv.Handle);
                                dst[i] = bv;
                            }
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            ReadOnlySpan<DescriptorImageInfo> infos = _imageArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture);
                            for (int i = 0; i < infos.Length; i++)
                            {
                                bucketMask |= DescriptorResourceEpoch.BucketBit(infos[i].ImageView.Handle);
                            }

                            tu.Push(infos);
                        }
                        else
                        {
                            ReadOnlySpan<BufferView> views = _imageArrayRefs[binding].Array.GetBufferViews(cbs);
                            for (int i = 0; i < views.Length; i++)
                            {
                                bucketMask |= DescriptorResourceEpoch.BucketBit(views[i].Handle);
                            }

                            tu.Push(views);
                        }
                    }
                }
            }

            // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): Sets 1 (Storage), 2 (Texture),
            // and 3 (Image) use bounded cross-CB persistent descriptor sets validated by DescriptorResourceEpoch,
            // eliminating redundant vkUpdateDescriptorSetWithTemplate writes across CB boundaries. Set 0 (Uniform)
            // and in-flight overflow stay on the per-CB ring.
            DescriptorSet[] sets;

            if (setIndex is PipelineBase.StorageSetIndex or PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex)
            {
                Auto<DescriptorSetCollection> persistent = program.TryGetPersistentDescriptorSet(
                    setIndex,
                    setData,
                    out ulong setHash,
                    out long persistentEpoch,
                    out bool persistentHit,
                    out bool persistentIsNew,
                    out int persistentSlot);

                if (persistentHit)
                {
                    sets = persistent.Get(cbs).GetSets();
                }
                else if (persistent != null)
                {
                    var dsc = persistent.Get(cbs);
                    if (!program.HasMinimalLayout && persistentIsNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }

                    sets = dsc.GetSets();
                    WriteSetData(sets[0], template, setData);
                    program.CommitPersistentDescriptorSet(setIndex, persistentSlot, setData, setHash, persistentEpoch, bucketMask);""",
    )

    # 5. ParallelDiskCacheLoader.cs (C8: non-blocking PeekLinkStatus drain in validation paths)
    loader_file = source / DISK_LOADER
    once(
        loader_file,
        """        private void CheckCompilationBlocking()
        {
            ProcessCompilationQueue();

            while (_validationQueue.TryDequeue(out ProgramEntry entry) && Active)
            {
                ProcessCompiledProgram(ref entry, entry.CachedProgram.HostProgram.CheckProgramLink(true), asyncCompile: false);
            }
        }""",
        """        private void CheckCompilationBlocking()
        {
            ProcessCompilationQueue();

            while (_validationQueue.TryDequeue(out ProgramEntry entry) && Active)
            {
                // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): skip synchronous render-thread
                // InvokeCommand round-trips for programs whose background compile has already completed.
                ProgramLinkStatus status = entry.CachedProgram.HostProgram.PeekLinkStatus();
                if (status == ProgramLinkStatus.Incomplete)
                {
                    status = entry.CachedProgram.HostProgram.CheckProgramLink(true);
                }

                ProcessCompiledProgram(ref entry, status, asyncCompile: false);
            }
        }""",
    )
    once(
        loader_file,
        """        private void EnqueueForValidation(ProgramEntry newEntry)
        {
            _validationQueue.Enqueue(newEntry);

            // Do not allow more than N shader compilation in-flight, where N is the maximum number of threads
            // the driver will be using for parallel compilation.
            // Submitting more seems to cause NVIDIA OpenGL driver to crash.
            if (_validationQueue.Count >= _backendParallelCompileThreads && _validationQueue.TryDequeue(out ProgramEntry entry))
            {
                ProcessCompiledProgram(ref entry, entry.CachedProgram.HostProgram.CheckProgramLink(true), asyncCompile: false);
            }
        }""",
        """        private void EnqueueForValidation(ProgramEntry newEntry)
        {
            _validationQueue.Enqueue(newEntry);

            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): drain completed programs via
            // lock-free PeekLinkStatus() first instead of forcing synchronous render-thread ProgramCheckLink waits.
            while (_validationQueue.TryPeek(out ProgramEntry readyEntry))
            {
                ProgramLinkStatus readyStatus = readyEntry.CachedProgram.HostProgram.PeekLinkStatus();
                if (readyStatus == ProgramLinkStatus.Incomplete)
                {
                    break;
                }

                _validationQueue.Dequeue();
                ProcessCompiledProgram(ref readyEntry, readyStatus, asyncCompile: false);
            }

            // Do not allow more than N shader compilation in-flight, where N is the maximum number of threads
            // the driver will be using for parallel compilation.
            // Submitting more seems to cause NVIDIA OpenGL driver to crash.
            if (_validationQueue.Count >= _backendParallelCompileThreads && _validationQueue.TryDequeue(out ProgramEntry entry))
            {
                ProgramLinkStatus status = entry.CachedProgram.HostProgram.PeekLinkStatus();
                if (status == ProgramLinkStatus.Incomplete)
                {
                    status = entry.CachedProgram.HostProgram.CheckProgramLink(true);
                }

                ProcessCompiledProgram(ref entry, status, asyncCompile: false);
            }
        }""",
    )

    # 6. DescriptorSetManager.cs (D7b: 32-set rollover pools for hot small non-UAB layouts inside 16 KiB Metal page)
    dsm_file = source / DS_MANAGER
    once(
        dsm_file,
        """        public const uint MaxSets = 8;

        public class DescriptorPoolHolder : IDisposable
        {
            public Vk Api { get; }
            public Device Device { get; }

            private readonly DescriptorPool _pool;
            private int _freeDescriptors;
            private int _totalSets;
            // One reference for the manager plus one per allocated descriptor set.
            // A command buffer may release its last set concurrently with pool retirement.
            private int _references = 1;
            private int _retired;

            public unsafe DescriptorPoolHolder(Vk api, Device device, ReadOnlySpan<DescriptorPoolSize> poolSizes, bool updateAfterBind)
            {
                Api = api;
                Device = device;

                foreach (DescriptorPoolSize poolSize in poolSizes)
                {
                    _freeDescriptors += (int)poolSize.DescriptorCount;
                }

                fixed (DescriptorPoolSize* pPoolsSize = poolSizes)
                {
                    DescriptorPoolCreateInfo descriptorPoolCreateInfo = new()
                    {
                        SType = StructureType.DescriptorPoolCreateInfo,
                        Flags = updateAfterBind ? DescriptorPoolCreateFlags.UpdateAfterBindBit : DescriptorPoolCreateFlags.None,
                        MaxSets = MaxSets,""",
        """        public const uint MaxSets = 8;
        public const uint RolloverMultiplier = 4;
        public const uint RolloverMaxSets = MaxSets * RolloverMultiplier;

        public class DescriptorPoolHolder : IDisposable
        {
            public Vk Api { get; }
            public Device Device { get; }

            private readonly DescriptorPool _pool;
            private readonly int _maxSets;
            private int _freeDescriptors;
            private int _totalSets;
            // One reference for the manager plus one per allocated descriptor set.
            // A command buffer may release its last set concurrently with pool retirement.
            private int _references = 1;
            private int _retired;

            public unsafe DescriptorPoolHolder(
                Vk api,
                Device device,
                ReadOnlySpan<DescriptorPoolSize> poolSizes,
                bool updateAfterBind,
                uint maxSets = MaxSets)
            {
                Api = api;
                Device = device;
                _maxSets = (int)maxSets;

                foreach (DescriptorPoolSize poolSize in poolSizes)
                {
                    _freeDescriptors += (int)poolSize.DescriptorCount;
                }

                fixed (DescriptorPoolSize* pPoolsSize = poolSizes)
                {
                    DescriptorPoolCreateInfo descriptorPoolCreateInfo = new()
                    {
                        SType = StructureType.DescriptorPoolCreateInfo,
                        Flags = updateAfterBind ? DescriptorPoolCreateFlags.UpdateAfterBindBit : DescriptorPoolCreateFlags.None,
                        MaxSets = maxSets,""",
    )
    once(
        dsm_file,
        """                if (_totalSets + setsCount <= MaxSets && _freeDescriptors >= descriptorsCount)""",
        """                if (_totalSets + setsCount <= _maxSets && _freeDescriptors >= descriptorsCount)""",
    )
    once(
        dsm_file,
        """            // RewindBox (adapt_descriptor_first_pool): the first pool of a set takes the exact sizes for MaxSets sets too, instead of
            // the budget that counts the first binding of each type once (about one set).
            if (!updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 128 && !rolloverPoolSizes.IsEmpty)
            {""",
        """            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): hot non-UAB layouts that already
            // overflowed their initial 8-set pool roll over to 32 sets (<= 16 KiB Metal argument buffer page), slashing
            // vkCreateDescriptorPool/MTLBuffer churn ~4x without inflating one-shot layouts.
            if (replacing && !updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 64 &&
                !rolloverPoolSizes.IsEmpty && rolloverPoolSizes.Length <= 8)
            {
                Span<DescriptorPoolSize> scaled = stackalloc DescriptorPoolSize[rolloverPoolSizes.Length];
                rolloverPoolSizes.CopyTo(scaled);
                for (int i = 0; i < scaled.Length; i++)
                {
                    scaled[i].DescriptorCount *= RolloverMultiplier;
                }

                try
                {
                    var pool = new DescriptorPoolHolder(api, _device, scaled, updateAfterBind, RolloverMaxSets);
                    Interlocked.Increment(ref _expandedPools);
                    return pool;
                }
                catch (VulkanException e) when (e.ResultCode is Result.ErrorOutOfHostMemory or Result.ErrorOutOfDeviceMemory)
                {
                    // Fall through to the standard 8-set pool under memory pressure.
                }
            }

            // RewindBox (adapt_descriptor_first_pool): the first pool of a set takes the exact sizes for MaxSets sets too, instead of
            // the budget that counts the first binding of each type once (about one set).
            if (!updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 128 && !rolloverPoolSizes.IsEmpty)
            {""",
    )

    # 7. PipelineFull.cs + HelperShader.cs (D8: query-safe inline HelperShader Clear/Blit + depth-only stencil guard)
    pf_file = source / PIPELINE_FULL
    once(
        pf_file,
        """        private readonly List<(QueryPool, bool)> _activeQueries;
        private CounterQueueEvent _activeConditionalRender;""",
        """        private readonly List<(QueryPool, bool)> _activeQueries;
        private bool _queriesPaused;
        private CounterQueueEvent _activeConditionalRender;""",
    )
    once(
        pf_file,
        """            if ((stencilMask != 0 && stencilMask != 0xff) || Gd.IsQualcommProprietary)""",
        """            if ((stencilMask != 0 && stencilMask != 0xff &&
                (FramebufferParams.GetDepthStencilAspectFlags() & ImageAspectFlags.StencilBit) != 0) ||
                Gd.IsQualcommProprietary)""",
    )
    once(
        pf_file,
        """            foreach ((QueryPool queryPool, _) in _activeQueries)
            {
                Gd.Api.CmdEndQuery(CommandBuffer, queryPool, 0);
            }""",
        """            if (!_queriesPaused)
            {
                foreach ((QueryPool queryPool, _) in _activeQueries)
                {
                    Gd.Api.CmdEndQuery(CommandBuffer, queryPool, 0);
                }
            }""",
    )
    once(
        pf_file,
        """            foreach ((QueryPool queryPool, bool isOcclusion) in _activeQueries)
            {
                bool isPrecise = Gd.Capabilities.SupportsPreciseOcclusionQueries && isOcclusion;

                Gd.Api.CmdResetQueryPool(CommandBuffer, queryPool, 0, 1);
                Gd.Api.CmdBeginQuery(CommandBuffer, queryPool, 0, isPrecise ? QueryControlFlags.PreciseBit : 0);
            }""",
        """            if (!_queriesPaused)
            {
                foreach ((QueryPool queryPool, bool isOcclusion) in _activeQueries)
                {
                    bool isPrecise = Gd.Capabilities.SupportsPreciseOcclusionQueries && isOcclusion;

                    Gd.Api.CmdResetQueryPool(CommandBuffer, queryPool, 0, 1);
                    Gd.Api.CmdBeginQuery(CommandBuffer, queryPool, 0, isPrecise ? QueryControlFlags.PreciseBit : 0);
                }
            }""",
    )
    once(
        pf_file,
        """        // RewindBox (adapt_inline_helper_and_sampler_leases): helper graphics draws must not record inline while a
        // guest occlusion or primitive query is active on the main command buffer.
        internal bool HasActiveQueries => _activeQueries.Count > 0;""",
        """        // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): pause/resume active guest queries
        // around inline HelperShader Clear/Blit on the active main command buffer, preserving exact SubmitCommands()
        // query semantics without flushing and submitting a separate command buffer (SSBU: 871 helper submits / 5 s).
        internal bool HasActiveQueries => _activeQueries.Count > 0;

        internal bool PauseActiveQueries()
        {
            if (_queriesPaused || _activeQueries.Count == 0)
            {
                return false;
            }

            EndRenderPass();

            foreach ((QueryPool queryPool, _) in _activeQueries)
            {
                Gd.Api.CmdEndQuery(CommandBuffer, queryPool, 0);
            }

            _queriesPaused = true;
            return true;
        }

        internal void ResumeActiveQueries()
        {
            if (!_queriesPaused)
            {
                return;
            }

            _queriesPaused = false;

            if (_activeQueries.Count == 0)
            {
                return;
            }

            EndRenderPass();

            foreach ((QueryPool queryPool, bool isOcclusion) in _activeQueries)
            {
                bool isPrecise = Gd.Capabilities.SupportsPreciseOcclusionQueries && isOcclusion;

                Gd.Api.CmdResetQueryPool(CommandBuffer, queryPool, 0, 1);
                Gd.Api.CmdBeginQuery(CommandBuffer, queryPool, 0, isPrecise ? QueryControlFlags.PreciseBit : 0);
            }
        }""",
    )

    hs_file = source / HELPER_SHADER
    once(
        hs_file,
        """        private static bool CanInlineHelperDraw(VulkanRenderer gd)
        {
            return gd.CommandBufferPool.OwnedByCurrentThread &&
                gd.PipelineInternal != null &&
                !gd.PipelineInternal.HasActiveQueries &&
                gd.PipelineInternal.CurrentCommandBuffer.CommandBuffer.Handle != 0;
        }""",
        """        private static bool CanInlineHelperDraw(VulkanRenderer gd)
        {
            return gd.CommandBufferPool.OwnedByCurrentThread &&
                gd.PipelineInternal != null &&
                gd.PipelineInternal.CurrentCommandBuffer.CommandBuffer.Handle != 0;
        }""",
    )
    once(
        hs_file,
        """            bool inline = CanInlineHelperDraw(gd);
            CommandBufferScoped cbs;

            if (inline)
            {
                gd.PipelineInternal.EndRenderPass();
                cbs = gd.PipelineInternal.CurrentCommandBuffer;
            }
            else
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
                gd.FlushAllCommands();
                cbs = gd.CommandBufferPool.Rent();
            }

            try
            {
                for (int l = 0; l < levels; l++)""",
        """            bool inline = CanInlineHelperDraw(gd);
            bool pausedQueries = false;
            CommandBufferScoped cbs;

            if (inline)
            {
                gd.PipelineInternal.EndRenderPass();
                pausedQueries = gd.PipelineInternal.PauseActiveQueries();
                cbs = gd.PipelineInternal.CurrentCommandBuffer;
            }
            else
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
                gd.FlushAllCommands();
                cbs = gd.CommandBufferPool.Rent();
            }

            try
            {
                for (int l = 0; l < levels; l++)""",
    )
    once(
        hs_file,
        """                        if (dstView != dst)
                        {
                            dstView.Release();
                        }
                    }
                }
            }
            finally
            {
                if (!inline)
                {
                    cbs.Dispose();
                }
            }""",
        """                        if (dstView != dst)
                        {
                            dstView.Release();
                        }
                    }
                }
            }
            finally
            {
                if (!inline)
                {
                    cbs.Dispose();
                }
                else if (pausedQueries)
                {
                    _pipeline.Finish();
                    gd.PipelineInternal.ResumeActiveQueries();
                }
            }""",
    )
    once(
        hs_file,
        """            // RewindBox (adapt_inline_helper_and_sampler_leases): record masked Clear inline when no query is active.
            bool inline = CanInlineHelperDraw(gd);
            CommandBufferScoped cbs;

            if (inline)
            {
                gd.PipelineInternal.EndRenderPass();
                cbs = gd.PipelineInternal.CurrentCommandBuffer;
            }
            else
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
                gd.FlushAllCommands();
                cbs = gd.CommandBufferPool.Rent();
            }

            try
            {
                _pipeline.SetCommandBuffer(cbs);

                using ScopedTemporaryBuffer buffer = gd.BufferManager.ReserveOrCreate(gd, cbs, ClearColorBufferSize);

                buffer.Holder.SetDataUnchecked(buffer.Offset, clearColor);""",
        """            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): record masked Clear inline, pausing queries if active.
            bool inline = CanInlineHelperDraw(gd);
            bool pausedQueries = false;
            CommandBufferScoped cbs;

            if (inline)
            {
                gd.PipelineInternal.EndRenderPass();
                pausedQueries = gd.PipelineInternal.PauseActiveQueries();
                cbs = gd.PipelineInternal.CurrentCommandBuffer;
            }
            else
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
                gd.FlushAllCommands();
                cbs = gd.CommandBufferPool.Rent();
            }

            try
            {
                _pipeline.SetCommandBuffer(cbs);

                using ScopedTemporaryBuffer buffer = gd.BufferManager.ReserveOrCreate(gd, cbs, ClearColorBufferSize);

                buffer.Holder.SetDataUnchecked(buffer.Offset, clearColor);""",
    )
    once(
        hs_file,
        """                _pipeline.SetScissors([scissor]);
                _pipeline.SetPrimitiveTopology(PrimitiveTopology.TriangleStrip);
                _pipeline.Draw(4, 1, 0, 0);
                _pipeline.Finish(gd, cbs);
            }
            finally
            {
                if (!inline)
                {
                    cbs.Dispose();
                }
            }""",
        """                _pipeline.SetScissors([scissor]);
                _pipeline.SetPrimitiveTopology(PrimitiveTopology.TriangleStrip);
                _pipeline.Draw(4, 1, 0, 0);
                _pipeline.Finish(gd, cbs);
            }
            finally
            {
                if (!inline)
                {
                    cbs.Dispose();
                }
                else if (pausedQueries)
                {
                    _pipeline.Finish();
                    gd.PipelineInternal.ResumeActiveQueries();
                }
            }""",
    )
    once(
        hs_file,
        """            // RewindBox (adapt_inline_helper_and_sampler_leases): record masked depth/stencil Clear inline when no query is active.
            bool inline = CanInlineHelperDraw(gd);
            CommandBufferScoped cbs;

            if (inline)
            {
                gd.PipelineInternal.EndRenderPass();
                cbs = gd.PipelineInternal.CurrentCommandBuffer;
            }
            else
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
                gd.FlushAllCommands();
                cbs = gd.CommandBufferPool.Rent();
            }

            try
            {
                _pipeline.SetCommandBuffer(cbs);

                using ScopedTemporaryBuffer buffer = gd.BufferManager.ReserveOrCreate(gd, cbs, ClearColorBufferSize);

                buffer.Holder.SetDataUnchecked<float>(buffer.Offset, [depthValue]);""",
        """            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): record masked depth/stencil Clear inline, pausing queries if active.
            bool inline = CanInlineHelperDraw(gd);
            bool pausedQueries = false;
            CommandBufferScoped cbs;

            if (inline)
            {
                gd.PipelineInternal.EndRenderPass();
                pausedQueries = gd.PipelineInternal.PauseActiveQueries();
                cbs = gd.PipelineInternal.CurrentCommandBuffer;
            }
            else
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.Helper; // RewindBox (adapt_submit_causes)
                gd.FlushAllCommands();
                cbs = gd.CommandBufferPool.Rent();
            }

            try
            {
                _pipeline.SetCommandBuffer(cbs);

                using ScopedTemporaryBuffer buffer = gd.BufferManager.ReserveOrCreate(gd, cbs, ClearColorBufferSize);

                buffer.Holder.SetDataUnchecked<float>(buffer.Offset, [depthValue]);""",
    )
    once(
        hs_file,
        """                _pipeline.SetStencilTest(CreateStencilTestDescriptor(stencilMask != 0, stencilValue, 0xff, stencilMask));
                _pipeline.Draw(4, 1, 0, 0);
                _pipeline.Finish(gd, cbs);
            }
            finally
            {
                if (!inline)
                {
                    cbs.Dispose();
                }
            }""",
        """                _pipeline.SetStencilTest(CreateStencilTestDescriptor(stencilMask != 0, stencilValue, 0xff, stencilMask));
                _pipeline.Draw(4, 1, 0, 0);
                _pipeline.Finish(gd, cbs);
            }
            finally
            {
                if (!inline)
                {
                    cbs.Dispose();
                }
                else if (pausedQueries)
                {
                    _pipeline.Finish();
                    gd.PipelineInternal.ResumeActiveQueries();
                }
            }""",
    )

    # 8. VulkanRenderer.cs + HostMemoryAllocator.cs (B6: release Textures/Samplers before allocators & free remaining host imports)
    vr_file = source / VULKAN_RENDERER
    once(
        vr_file,
        """            MemoryAllocator.Dispose();

            foreach (ShaderCollection shader in shaders)
            {
                shader.Dispose();
            }

            PipelineCacheManager.Dispose();

            _presentationStorages.Clear();

            foreach (ITexture texture in Textures)
            {
                texture.Release();
            }

            foreach (SamplerHolder sampler in Samplers)
            {
                sampler.Dispose();
            }

            DonatedBufferAllocator.Dispose();
            HostMemoryAllocator.Dispose();""",
        """            foreach (ShaderCollection shader in shaders)
            {
                shader.Dispose();
            }

            PipelineCacheManager.Dispose();

            _presentationStorages.Clear();

            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): snapshot and release all textures
            // and samplers BEFORE tearing down MemoryAllocator/DonatedBufferAllocator/HostMemoryAllocator so Vulkan
            // images/views are destroyed before their backing VkDeviceMemory/MTLHeaps and HashSet iteration never mutates.
            ITexture[] textures = new ITexture[Textures.Count];
            Textures.CopyTo(textures);
            foreach (ITexture texture in textures)
            {
                texture.Release();
            }

            SamplerHolder[] samplers = new SamplerHolder[Samplers.Count];
            Samplers.CopyTo(samplers);
            foreach (SamplerHolder sampler in samplers)
            {
                sampler.Dispose();
            }

            MemoryAllocator.Dispose();
            DonatedBufferAllocator.Dispose();
            HostMemoryAllocator.Dispose();""",
    )

    hma_file = source / HOST_ALLOCATOR
    once(
        hma_file,
        """            if (orphaned != null)
            {
                for (int i = 0; i < orphaned.Count; i++)
                {
                    orphaned[i].DecrementReferenceCount();
                }
            }
        }""",
        """            if (orphaned != null)
            {
                for (int i = 0; i < orphaned.Count; i++)
                {
                    orphaned[i].DecrementReferenceCount();
                }
            }

            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): free any remaining host-imported
            // VkDeviceMemory allocations still tracked at device teardown so zero imported GPU memory survives DestroyDevice.
            List<DeviceMemory> leakedMemories = null;
            List<Action> leakedCallbacks = null;

            lock (_lock)
            {
                if (_allocations.Count > 0)
                {
                    leakedMemories = new List<DeviceMemory>(_allocations.Count);
                    for (int i = _allocations.Count - 1; i >= 0; i--)
                    {
                        HostMemoryAllocation entry = _allocations[i];
                        _allocationTree.Remove(entry.Start, entry);
                        DeviceMemory mem = entry.Allocation.GetUnsafe().Memory;
                        if (mem.Handle != 0)
                        {
                            leakedMemories.Add(mem);
                            if (_releaseCallbacks.Remove(mem.Handle, out Action cb) && cb != null)
                            {
                                (leakedCallbacks ??= []).Add(cb);
                            }
                        }
                    }

                    _allocations.Clear();
                }

                if (_releaseCallbacks.Count > 0)
                {
                    leakedCallbacks ??= new List<Action>(_releaseCallbacks.Count);
                    foreach (Action cb in _releaseCallbacks.Values)
                    {
                        if (cb != null)
                        {
                            leakedCallbacks.Add(cb);
                        }
                    }

                    _releaseCallbacks.Clear();
                }
            }

            if (leakedMemories != null)
            {
                for (int i = 0; i < leakedMemories.Count; i++)
                {
                    _api.FreeMemory(_device, leakedMemories[i], ReadOnlySpan<AllocationCallbacks>.Empty);
                }
            }

            if (leakedCallbacks != null)
            {
                for (int i = 0; i < leakedCallbacks.Count; i++)
                {
                    leakedCallbacks[i]();
                }
            }
        }""",
    )

    # 9. Switch.cs (B8: lower LOH CompactOnce request threshold 256 MiB -> 128 MiB under <=15% device memory)
    sw_file = source / SWITCH
    once(
        sw_file,
        """        internal const long MinimumFreeBytes = 256L * 1024 * 1024;""",
        """        internal const long MinimumFreeBytes = 128L * 1024 * 1024;""",
    )

    return [source / rel for rel in BASELINE]
