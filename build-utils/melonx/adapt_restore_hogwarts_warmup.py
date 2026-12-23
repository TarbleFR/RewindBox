"""IPA 853: recover the verified 840 compilation/cache path and prevent replay starvation.

The three recent cache/scheduling experiments coincided with a collapse of replay coverage.
Restore their exact 840 source preimages without reverting pool, descriptor or fence changes.
Do not delete disk caches, change JIT, skip required draws/dispatches or raise memory budgets.
Fairness changes only the choice of speculative work. Physical validation is outstanding.
"""
import hashlib

from adapt_session import once
import adapt_pipeline_probe_contention as probe
import adapt_hogwarts_steady_path as steady
import adapt_cache_fence_efficiency as fence

MANAGER = probe.MANAGER
STATE = probe.STATE
SCHEDULER = "src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs"

PREIMAGES = {'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs': 'f8edb075d47dc0f58a424ebfe0a4c3f37d07b7aa96353a57fcf770b9b6e7502b', 'src/Ryujinx.Graphics.Vulkan/PipelineState.cs': '2d1442ee6d825ff56f4789bc817fa13ea7e6e711d970517c2a0dd510bd601011', 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs': '345b6fd3a444bfdc5f3e1f4184cf105b0d223a7ab43a45bb0b9f5ad2502ad2c2'}
# The files this adapter pins before it runs, under the name every other adapter uses (melonx_adapter_control,
# test/melonx_adapter_preimages.py and the composition of later fixtures read BASELINE).
BASELINE = PREIMAGES
RESTORED = {'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs': '0520e1157fa71a50fa064620f20d095b9f973dd0a2cb48cc088a5e562ff9a856', 'src/Ryujinx.Graphics.Vulkan/PipelineState.cs': '7ad152350e51618bf6bb0fae4778659068a212192fa06ee499ccd3dda4ccdbf7', 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs': '77c30aedcb3f058e0af27ef19ed1ff08e602ff7389c186379dcd9257bed54efc'}

FAIRNESS = (
    ('''            private bool _demandThreadWaiting;''',
     '''            private bool _demandThreadWaiting;
            // IPA 853: cached compute and other speculative high-priority warm-ups
            // starved the recorded graphics replays. Demand retains absolute priority.
            private int _highWarmupsSincePrebuild;
            private const int HighWarmupBurst = 4;'''),
    ('''                    _awaitedAtDraw = task;

                    if (_highPriorityQueue.First != null)''',
     '''                    _awaitedAtDraw = task;

                    // When the waiter names an actual queued worker task, put THAT exact
                    // pipeline ahead of other demanded jobs. Wrapped tasks keep the old path.
                    if (!_stopping && _scheduled.TryGetValue(task, out WorkItem waited) && waited.Node != null)
                    {
                        waited.Node.List.Remove(waited.Node);
                        waited.Demanded = true;
                        waited.Node = _demandQueue.AddFirst(waited);
                        Monitor.PulseAll(_queueLock);
                    }

                    if (_highPriorityQueue.First != null)'''),
    ('''                if (node == null && !demandOnly)
                {
                    node = _highPriorityQueue.First ?? _prebuildQueue.First ?? _lowPriorityQueue.First;
                }''',
     '''                if (node == null && !demandOnly)
                {
                    // A replay only uses this background lane when there is no eligible demanded job.
                    // Give it a turn after at most four speculative high-priority jobs.
                    node = _prebuildQueue.First != null &&
                        (_highPriorityQueue.First == null || _highWarmupsSincePrebuild >= HighWarmupBurst)
                        ? _prebuildQueue.First
                        : _highPriorityQueue.First ?? _prebuildQueue.First ?? _lowPriorityQueue.First;
                }'''),
    ('''                node.List.Remove(node);

                if (demandOnly && _demandQueue.First != null)''',
     '''                if (ReferenceEquals(node.List, _prebuildQueue))
                {
                    _highWarmupsSincePrebuild = 0;
                }
                else if (ReferenceEquals(node.List, _highPriorityQueue) && _prebuildQueue.First != null)
                {
                    _highWarmupsSincePrebuild = Math.Min(HighWarmupBurst, _highWarmupsSincePrebuild + 1);
                }

                node.List.Remove(node);

                if (demandOnly && _demandQueue.First != null)'''),
)


def apply(source):
    for name, expected in PREIMAGES.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name in PREIMAGES:
        path = source / name
        for module in (fence, steady):
            for old, new in reversed(module.PATCHES.get(name, ())):
                once(path, new, old)
        if name == MANAGER:
            once(path, probe.MANAGER_NEW, probe.MANAGER_OLD)
        elif name == STATE:
            for old, new in reversed(probe.STATE_PAIRS):
                once(path, new, old)
        assert hashlib.sha256(path.read_bytes()).hexdigest() == RESTORED[name], name
    for old, new in FAIRNESS:
        once(source / SCHEDULER, old, new)
    return [source / name for name in PREIMAGES]
