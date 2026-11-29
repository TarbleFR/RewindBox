"""Avoid checkpoint contention for optional pipeline-cache probes.

A worker falls back to its own pipeline cache. Mandatory creation, draw/dispatch
semantics, persistence and synchronization remain unchanged. Apple driver
compilation itself is not guaranteed non-blocking.
"""
import hashlib

from adapt_session import once

MANAGER = 'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs'
STATE = 'src/Ryujinx.Graphics.Vulkan/PipelineState.cs'
BASELINE = {'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs': '0520e1157fa71a50fa064620f20d095b9f973dd0a2cb48cc088a5e562ff9a856', 'src/Ryujinx.Graphics.Vulkan/PipelineState.cs': '7ad152350e51618bf6bb0fae4778659068a212192fa06ee499ccd3dda4ccdbf7'}

MANAGER_OLD = '''        // Takes the lock of the cache a main-cache creation goes into and returns that cache: the main cache, or the side
        // cache while a play-time checkpoint holds the main lock (never waiting for the checkpoint). Returns false only
        // for a try-only creation when another creation holds the main lock.
        public bool EnterMainCreation(Lock mainLock, bool tryOnly, out PipelineCache target)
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
'''
MANAGER_NEW = '''        // Optional main-cache probes never wait for the checkpoint side cache or create one.
        // Mandatory creations retain the side-cache route and its existing synchronization.
        public bool EnterMainCreation(Lock mainLock, bool tryOnly, out PipelineCache target)
        {
            while (true)
            {
                if (mainLock.TryEnter(tryOnly ? 0 : 2))
                {
                    target = MainCache;
                    return true;
                }

                if (tryOnly)
                {
                    target = default;
                    return false;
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

            }
        }
'''
STATE_PAIRS = (
    ('''        private static unsafe Result TryCreateFromMainCache(VulkanRenderer gd, Device device, GraphicsPipelineCreateInfo* info, Pipeline* handle)
        {
            long loadWaitStart = System.Diagnostics.Stopwatch.GetTimestamp(); // RewindBox (adapt_build_journal_load_wait)
            gd.PipelineCacheManager.WaitForMainLoadOnWorker(); // RewindBox (adapt_pipeline_cache_background)
            NoteMainLoadWait(loadWaitStart); // RewindBox (adapt_build_journal_load_wait)

            if (!gd.PipelineCacheManager.SupportsNonBlockingPipelineCreation ||
                !gd.PipelineCacheManager.EnterMainCreation(gd.PipelineCreationLock, true, out PipelineCache target))''',
     '''        private static unsafe Result TryCreateFromMainCache(VulkanRenderer gd, Device device, GraphicsPipelineCreateInfo* info, Pipeline* handle)
        {
            // Without cache-control support no main-cache probe can succeed: do not wait for its load.
            if (!gd.PipelineCacheManager.SupportsNonBlockingPipelineCreation)
            {
                return Result.PipelineCompileRequired;
            }

            long loadWaitStart = System.Diagnostics.Stopwatch.GetTimestamp(); // RewindBox (adapt_build_journal_load_wait)
            gd.PipelineCacheManager.WaitForMainLoadOnWorker(); // RewindBox (adapt_pipeline_cache_background)
            NoteMainLoadWait(loadWaitStart); // RewindBox (adapt_build_journal_load_wait)

            if (!gd.PipelineCacheManager.EnterMainCreation(gd.PipelineCreationLock, true, out PipelineCache target))'''),
    ('''        private static unsafe Result TryCreateFromMainCache(VulkanRenderer gd, Device device, ComputePipelineCreateInfo* info, Pipeline* handle)
        {
            long loadWaitStart = System.Diagnostics.Stopwatch.GetTimestamp(); // RewindBox (adapt_build_journal_load_wait)
            gd.PipelineCacheManager.WaitForMainLoadOnWorker(); // RewindBox (adapt_pipeline_cache_background)
            NoteMainLoadWait(loadWaitStart); // RewindBox (adapt_build_journal_load_wait)

            if (!gd.PipelineCacheManager.SupportsNonBlockingPipelineCreation ||
                !gd.PipelineCacheManager.EnterMainCreation(gd.PipelineCreationLock, true, out PipelineCache target))''',
     '''        private static unsafe Result TryCreateFromMainCache(VulkanRenderer gd, Device device, ComputePipelineCreateInfo* info, Pipeline* handle)
        {
            // Without cache-control support no main-cache probe can succeed: do not wait for its load.
            if (!gd.PipelineCacheManager.SupportsNonBlockingPipelineCreation)
            {
                return Result.PipelineCompileRequired;
            }

            long loadWaitStart = System.Diagnostics.Stopwatch.GetTimestamp(); // RewindBox (adapt_build_journal_load_wait)
            gd.PipelineCacheManager.WaitForMainLoadOnWorker(); // RewindBox (adapt_pipeline_cache_background)
            NoteMainLoadWait(loadWaitStart); // RewindBox (adapt_build_journal_load_wait)

            if (!gd.PipelineCacheManager.EnterMainCreation(gd.PipelineCreationLock, true, out PipelineCache target))'''),
)

def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    manager = source / MANAGER
    state = source / STATE
    once(manager, MANAGER_OLD, MANAGER_NEW)
    for old, new in STATE_PAIRS:
        once(state, old, new)
    return [manager, state]
