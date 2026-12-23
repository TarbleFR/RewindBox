"""IPA 854 follow-up: replays in flight counted in the budget, a turn for the warm-ups behind the replays, ranked merges.

Counter-review of adapt_replay_active_programs (maintainer, phase 2), tools/melonx/replay_bench.py (6 scenarios, 5 seeds,
paired against the final preparation without this adapter):
- Pump admitted a replay without the cost of those already in flight: the speculative budget (replay time no draw used,
  ReplayWorkBudgetMs) was overshot by up to MaxInFlight replays. They now count at the built replays' average cost.
- In the scenario whose cached graphics warm-ups are still queued (low priority), the longer replay held them back: the
  background worker takes the low priority queue only once the prebuild queue is empty, so the programs' first draws
  joined their warm-ups on the render thread (+6 render-thread stalls over 100 ms against fe002c79, paired median, IPA
  854 lot). A low priority job now gets a turn after PrebuildBurst (2) prebuild jobs in a row (demanded first and the
  4:1 high/prebuild fairness unchanged). Against the IPA 854 lot: -13 stalls over 100 ms, -12 over 33 ms, -594 ms of
  stall time, -27 warm-up joins, 61 s less replay work no draw used; against fe002c79: -7 stalls over 100 ms (every
  seed, -12 to -1), -2470 ms. Every scenario without queued warm-ups unchanged. Swept: a turn after 1, 2, 3 or 4 replays
  gave -12/-7/-5/+1 stalls over 100 ms and -2022/-2470/-2431/-1859 ms against fe002c79; 1 starves the replay (+39
  states ready before use instead of +84).
- Offer sorted the whole ready list again, under the journal's lock, for each program created from the cache (735 at a
  launch of the bench's workload; host: 254 ms in all, 322 us median per call, 95 % of the journal's own time). The
  program's states are now sorted alone and merged into the ranked list: 34 ms, 39 us (same order, same results).
- A program's first draw (NoteLate, NoteReplayUsed: the render thread) moved its ready states first by reading every
  ready record (Activate, adapt_replay_active_programs): a cache miss per entry, 0.2 to 1.4 ms with 3 200 ready states
  (host, the slow late notes). The entries are now matched by their target (one per program, kept with the ready list),
  and a program with nothing ready returns at once.
Rejected after measurement: a total replay budget (all replay time, used or not, against half of the session's time)
never held in any scenario (0 of 30 runs), and a used replay's compile is the one its draw would otherwise have run on
the render thread: the energy no draw used stays bounded by ReplayWorkBudgetMs.
Not measured on an iPhone. tools/melonx/replay_bench.py drives the exact journal and mirrors the scheduler rule read from
the tree's constants.
"""
import hashlib

from adapt_session import once

MANAGER = 'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs'
SCHEDULER = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'
BASELINE = {
    MANAGER: '20093e91b02566db5beedf0db17bb63208d55af636163d9477c80f9972526591',
    SCHEDULER: '581ea99edbad6295cc29fa4d2748287337d85e8ec3a9592d449028a747f912d3',
}

PATCHES = {
    MANAGER: (
        ('''                if (!QueueReady(program, target))
                {
                    return;
                }

                _ready.Sort((a, b) => CompareForPlayback(a.Record, b.Record));
            }

            Pump();
        }''', '''                int ranked = _ready.Count;

                if (!QueueReady(program, target))
                {
                    return;
                }

                // RewindBox (adapt_replay_budget_accounting): the program's states are merged into the ranked list (was:
                // the whole list sorted again under _lock, for each of the hundreds of programs a launch creates).
                MergeReady(ranked);
            }

            Pump();
        }

        // RewindBox (adapt_replay_budget_accounting): the ready list is ranked up to `ranked`; the entries after it are sorted,
        // then merged in (an equal entry stays after the ranked ones). Under _lock.
        private static readonly IComparer<(Record Record, ITarget Target)> PlaybackOrder =
            Comparer<(Record Record, ITarget Target)>.Create(static (a, b) => CompareForPlayback(a.Record, b.Record));
        private readonly List<(Record Record, ITarget Target)> _merging = new();
        // RewindBox (adapt_replay_budget_accounting): the target of each program with states queued in the ready list (one
        // per program: QueueReady takes a program's plan once), for Activate.
        private readonly Dictionary<ulong, ITarget> _readyTargets = new();

        private void MergeReady(int ranked)
        {
            int added = _ready.Count - ranked;

            if (added == 0)
            {
                return;
            }

            _ready.Sort(ranked, added, PlaybackOrder);

            if (ranked == 0 || PlaybackOrder.Compare(_ready[ranked - 1], _ready[ranked]) <= 0)
            {
                return;
            }

            for (int i = ranked; i < _ready.Count; i++)
            {
                _merging.Add(_ready[i]);
            }

            int left = ranked - 1, right = added - 1, write = _ready.Count - 1;

            while (right >= 0)
            {
                _ready[write--] = left >= 0 && PlaybackOrder.Compare(_ready[left], _merging[right]) > 0
                    ? _ready[left--]
                    : _merging[right--];
            }

            _merging.Clear();
        }'''),
        ('''                else
                {
                    _ready.Add((record, target));
                }
            }
            return true;
        }''', '''                else
                {
                    _ready.Add((record, target));
                }
            }

            // RewindBox (adapt_replay_budget_accounting): Activate finds this program's ready states by their target.
            if (!active && records.Count != 0)
            {
                _readyTargets[program] = target;
            }

            return true;
        }'''),
        ('''            ActivePrograms++;
            int kept = 0;

            for (int i = 0; i < _ready.Count; i++)
            {
                (Record Record, ITarget Target) entry = _ready[i];

                if (entry.Record.Program == program)
                {''', '''            ActivePrograms++;

            // RewindBox (adapt_replay_budget_accounting): matched by their target, without reading each ready record (the
            // render thread: a cache miss per entry); nothing of this program queued, nothing to scan.
            if (!_readyTargets.Remove(program, out ITarget target))
            {
                return false;
            }

            int kept = 0;

            for (int i = 0; i < _ready.Count; i++)
            {
                (Record Record, ITarget Target) entry = _ready[i];

                if (ReferenceEquals(entry.Target, target))
                {'''),
        ('''                _stopped = true;
                _ready.Clear();
                _active.Clear(); // RewindBox (adapt_replay_active_programs)''', '''                _stopped = true;
                _ready.Clear();
                _active.Clear(); // RewindBox (adapt_replay_active_programs)
                _readyTargets.Clear(); // RewindBox (adapt_replay_budget_accounting)'''),
        ('''                    // RewindBox (adapt_replay_active_programs): the budget bounds the replay time no draw used.
                    if (_stopped || (_ready.Count == 0 && _active.Count == 0) || _inFlight >= limit ||
                        Replayed + ReplayFailed + _inFlight >= MaxReplaysPerSession ||
                        _replayMs - _usedReplayMs >= ReplayWorkBudgetMs || _primaryCacheReady?.Invoke() == false)''',
         '''                    // RewindBox (adapt_replay_active_programs): the budget bounds the replay time no draw used.
                    // RewindBox (adapt_replay_budget_accounting): the replays in flight count at the built ones' average cost.
                    long inFlightMs = Replayed > 0 ? _inFlight * (_replayMs / Replayed) : 0;

                    if (_stopped || (_ready.Count == 0 && _active.Count == 0) || _inFlight >= limit ||
                        Replayed + ReplayFailed + _inFlight >= MaxReplaysPerSession ||
                        _replayMs - _usedReplayMs + inFlightMs >= ReplayWorkBudgetMs || _primaryCacheReady?.Invoke() == false)'''),
        ('''                    "(adapt_pipeline_variant_replay, adapt_variant_journal_room, adapt_replay_active_programs).";''',
         '''                    "(adapt_pipeline_variant_replay, adapt_variant_journal_room, adapt_replay_active_programs, " +
                    "adapt_replay_budget_accounting).";'''),
    ),
    SCHEDULER: (
        ('''            private int _highWarmupsSincePrebuild;
            private const int HighWarmupBurst = 4;''', '''            private int _highWarmupsSincePrebuild;
            private const int HighWarmupBurst = 4;
            // RewindBox (adapt_replay_budget_accounting): a low priority job's turn after PrebuildBurst prebuild jobs in a row.
            private int _prebuildSinceLow;
            internal const int PrebuildBurst = 2;'''),
        ('''                        ? _prebuildQueue.First
                        : _highPriorityQueue.First ?? _prebuildQueue.First ?? _lowPriorityQueue.First;
                }''', '''                        ? _prebuildQueue.First
                        : _highPriorityQueue.First ?? _prebuildQueue.First ?? _lowPriorityQueue.First;

                    // RewindBox (adapt_replay_budget_accounting): a cached graphics program's own warm-up waited for the whole
                    // replay; it now gets a turn after PrebuildBurst replays in a row.
                    if (node != null && ReferenceEquals(node.List, _prebuildQueue) && _lowPriorityQueue.First != null &&
                        _prebuildSinceLow >= PrebuildBurst)
                    {
                        node = _lowPriorityQueue.First;
                    }
                }'''),
        ('''                if (ReferenceEquals(node.List, _prebuildQueue))
                {
                    _highWarmupsSincePrebuild = 0;
                }''', '''                if (ReferenceEquals(node.List, _prebuildQueue))
                {
                    _highWarmupsSincePrebuild = 0;
                    _prebuildSinceLow = Math.Min(PrebuildBurst, _prebuildSinceLow + 1);
                }
                else if (ReferenceEquals(node.List, _lowPriorityQueue))
                {
                    _prebuildSinceLow = 0;
                }'''),
    ),
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, pairs in PATCHES.items():
        for old, new in pairs:
            once(source / name, old, new)
    return [source / name for name in PATCHES]
