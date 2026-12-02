"""Skip play-time main pipeline cache checkpoints and ThreadPool queueing when iOS available memory is <= 12%.

AutoResearch Phase 15 (Axes 4, 6): guard both CheckpointMainIfDue and NotifyMainPipelineCreated with
MayCheckpointDuringPlay (blocking play-time pipeline cache rewrite/queueing under <= 12% device memory while
preserving unconstrained and shutdown persistence). No physical iPhone claim. Fail closed on drift.
"""
import hashlib

from adapt_session import once

BASELINE = {
    'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs': '534dff6a5b8fd6049f269db0625ca0b50fb68fe98f869487ae4b56e97138947a',
}

PATCHES = {
    'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs': (
        ('        }\n\n        // RewindBox (adapt_main_cache_checkpoint): on a worker thread after its pipeline, never on the render thread.\n        private void CheckpointMainIfDue()\n',
         '        }\n\n        internal const int PlayCheckpointMinimumDevicePercent = 12;\n\n        internal static bool MayCheckpointDuringPlay(bool constrained, int devicePercent)\n        {\n            return !constrained || devicePercent < 0 || devicePercent > PlayCheckpointMinimumDevicePercent;\n        }\n\n        // RewindBox (adapt_main_cache_checkpoint): on a worker thread after its pipeline, never on the render thread.\n        private void CheckpointMainIfDue()\n'),
        ('                Environment.TickCount64 - Interlocked.Read(ref _mainCheckpointTimestamp) < MainCheckpointIntervalMs ||\n                Interlocked.Read(ref main.Generation) == main.SavedGeneration)\n            {\n                return;\n',
         '                Environment.TickCount64 - Interlocked.Read(ref _mainCheckpointTimestamp) < MainCheckpointIntervalMs ||\n                Interlocked.Read(ref main.Generation) == main.SavedGeneration)\n            {\n                return;\n            }\n\n            if (!MayCheckpointDuringPlay(EncodingPolicy.IncrementalArrayDescriptors, PipelineVariantJournal.DeviceAvailablePercent()))\n            {\n                return;\n'),
        ('                Environment.TickCount64 - Interlocked.Read(ref _mainCheckpointTimestamp) >= MainCheckpointIntervalMs &&\n                Volatile.Read(ref _mainState.PipelineCount) - Volatile.Read(ref _mainCheckpointPipelineCount) >= MainCheckpointMinimumPipelines &&\n                Interlocked.CompareExchange(ref _mainCheckpointQueued, 1, 0) == 0)\n            {\n',
         '                Environment.TickCount64 - Interlocked.Read(ref _mainCheckpointTimestamp) >= MainCheckpointIntervalMs &&\n                Volatile.Read(ref _mainState.PipelineCount) - Volatile.Read(ref _mainCheckpointPipelineCount) >= MainCheckpointMinimumPipelines &&\n                MayCheckpointDuringPlay(EncodingPolicy.IncrementalArrayDescriptors, PipelineVariantJournal.DeviceAvailablePercent()) &&\n                Interlocked.CompareExchange(ref _mainCheckpointQueued, 1, 0) == 0)\n            {\n'),
    ),
}


def apply(source):
    for rel, digest in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == digest, (rel, actual, digest)
    touched = []
    for rel, pairs in PATCHES.items():
        path = source / rel
        for old, new in pairs:
            once(path, old, new)
        touched.append(path)
    return touched
