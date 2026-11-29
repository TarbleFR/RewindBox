"""IPA 854 (Hogwarts Legacy, PID 5211): replays of the programs being drawn go first; a used replay is not speculative.

IPA 854 journal (counts given by the maintainer, 29 November 2026): 3235 recorded states of 735 programs planned; at the
close 168 replays built, 115 skipped, 5 memory holds, 2952 still planned; 114 replays were ready before their first draw,
and 238 states were created late by the render thread (10867 ms), 222 of them recorded and planned but not built yet.

In PipelineVariantJournal the order of the ready list is fixed at load (launch window, costly states, sessions, first
seen); a draw that creates a planned state late changes nothing for the other recorded states of the same program, which
keep their rank among thousands, although that program is now drawn. And ReplayWorkBudgetMs (120 s of replay compile
time per session) charges every replay, including those a draw then used: a replay that was ready before its first draw
spent no speculative work, yet it shortens the budget for the next ones.

Change (PipelineCacheManager.cs only, every title; nothing skipped, no new compile, no cache deleted):
- Active programs: the first note of a program a draw used this session (a state created late, a joined compile, a
  replay used, a state built for a skipped draw) moves that program's states still waiting in the ready list to an active
  list, which Pump takes before the ranked list (in the ranked order within a program, programs in the order the draws
  met them). A program offered after its activation goes there directly. Once per program and session; one pass over
  the ready list under the journal lock (at most MaxRecords entries). While replays average CostlyReplayMs (300 ms) or
  more, the ranked list goes first again: on a slow worker a draw would wait for a replay of its program in progress at
  that worker's QoS (replay bench, bg 8: render-thread stall +7 % without this guard).
- Budget: a replay's own compile time is kept with its record; when a draw uses that pipeline, the time is credited
  back. ReplayWorkBudgetMs then bounds the replay time no draw has used (speculative work), as before for replays never
  used. When a credit or an activation can schedule again while nothing is in flight, Pump runs on the thread pool.
- Unchanged: the in-flight bound (two, one once replays average 300 ms), MaxReplaysPerSession, the memory hold at 8 %,
  the primary cache gate, the prebuild queue and its fairness, strikes, evictions, recording and every pipeline key.
- Summary line: active programs, states moved, credited replays and their time.

Not measured on an iPhone. Proxy: tools/melonx/replay_bench.py drives the exact production journal of both trees.
"""
import hashlib

from adapt_session import once

MANAGER = 'src/Ryujinx.Graphics.Vulkan/PipelineCacheManager.cs'
BASELINE = {MANAGER: 'b9583a80c0b66456e24579bdb690f78f62c05737826763e8dac554b87b495438'}

PATCHES = (
    ('''            public uint CostMs;
            public byte[] Variant;
            public State Status;
        }
''', '''            public uint CostMs;
            public byte[] Variant;
            public State Status;
            // RewindBox (adapt_replay_active_programs): this session's replay compile time (ms), credited back to the
            // speculative budget once a draw uses the pipeline (0: nothing owed; -1: used before its completion was counted);
            // Active: queued first because its program is drawn.
            public long ReplayMs;
            public bool Active;
        }
'''),
    ('''        private long _replayMs;
        private long _replayTicksStarted;
''', '''        private long _replayMs;
        private long _replayTicksStarted;
        // RewindBox (adapt_replay_active_programs): the ready states of programs a draw used this session (taken first), those
        // programs, and the compile time of the replays a draw used (not counted against ReplayWorkBudgetMs).
        private readonly List<(Record Record, ITarget Target)> _active = new();
        private readonly HashSet<ulong> _activePrograms = new();
        private long _usedReplayMs;
        internal int ActivePrograms, ActiveReplays, CreditedReplays;
'''),
    ('''            foreach (Record record in records)
            {
                _ready.Add((record, target));
            }
            return true;
        }
''', '''            bool active = _activePrograms.Contains(program); // RewindBox (adapt_replay_active_programs)

            foreach (Record record in records)
            {
                if (active)
                {
                    record.Active = true;
                    _active.Add((record, target));
                    ActiveReplays++;
                }
                else
                {
                    _ready.Add((record, target));
                }
            }
            return true;
        }

        // RewindBox (adapt_replay_active_programs): a draw used `program` this session. Its states still waiting in the ready
        // list move to the active list (Pump takes it first), in their ranked order. Once per program and session, under
        // _lock. True when a replay can start now and nothing in flight would pump.
        private bool Activate(ulong program)
        {
            if (_stopped || !_loaded || !_activePrograms.Add(program))
            {
                return false;
            }

            ActivePrograms++;
            int kept = 0;

            for (int i = 0; i < _ready.Count; i++)
            {
                (Record Record, ITarget Target) entry = _ready[i];

                if (entry.Record.Program == program)
                {
                    entry.Record.Active = true;
                    _active.Add(entry);
                }
                else
                {
                    _ready[kept++] = entry;
                }
            }

            int moved = _ready.Count - kept;

            if (moved == 0)
            {
                return false;
            }

            _ready.RemoveRange(kept, moved);
            ActiveReplays += moved;

            return _inFlight == 0;
        }
'''),
    ('''                    if (_stopped || _ready.Count == 0 || _inFlight >= limit || Replayed + ReplayFailed + _inFlight >= MaxReplaysPerSession ||
                        _replayMs >= ReplayWorkBudgetMs || _primaryCacheReady?.Invoke() == false)''',
     '''                    // RewindBox (adapt_replay_active_programs): the budget bounds the replay time no draw used.
                    if (_stopped || (_ready.Count == 0 && _active.Count == 0) || _inFlight >= limit ||
                        Replayed + ReplayFailed + _inFlight >= MaxReplaysPerSession ||
                        _replayMs - _usedReplayMs >= ReplayWorkBudgetMs || _primaryCacheReady?.Invoke() == false)'''),
    ('''                    (record, target) = _ready[0];
                    _ready.RemoveAt(0);''',
     '''                    // RewindBox (adapt_replay_active_programs): the states of programs being drawn first, unless replays average
                    // CostlyReplayMs or more (a slow worker: a draw would then wait for a replay it could create sooner itself).
                    if (_active.Count != 0 && (_ready.Count == 0 || Replayed == 0 || _replayMs / Replayed < CostlyReplayMs))
                    {
                        (record, target) = _active[0];
                        _active.RemoveAt(0);
                    }
                    else
                    {
                        (record, target) = _ready[0];
                        _ready.RemoveAt(0);
                    }'''),
    ('''                    Replayed++;
                    _replayMs += compileMs;''',
     '''                    Replayed++;
                    _replayMs += compileMs;

                    // RewindBox (adapt_replay_active_programs): owed until a draw uses it; credited now when a draw bound the
                    // pipeline before this completion was counted (the compile publishes the pipeline before its task ends).
                    if (record.ReplayMs < 0)
                    {
                        _usedReplayMs += compileMs;
                        CreditedReplays++;
                        record.ReplayMs = 0;
                    }
                    else
                    {
                        record.ReplayMs = compileMs;
                    }'''),
    ('''                    else if (record.Status == State.Failed)
                    {
                        LateAfterFailed++; // its replay failed this session
                    }
                }
''', '''                    else if (record.Status == State.Failed)
                    {
                        LateAfterFailed++; // its replay failed this session
                    }
                }

                // RewindBox (adapt_replay_active_programs): this program is drawn now; its other recorded states go first.
                if (firstNote && Activate(program))
                {
                    ThreadPool.UnsafeQueueUserWorkItem(_ => Pump(), null);
                }
'''),
    ('''            lock (_lock)
            {
                ReadyBeforeUse++;
''', '''            lock (_lock)
            {
                ReadyBeforeUse++;

                // RewindBox (adapt_replay_active_programs): a replay a draw used was not speculative work: its compile time is
                // credited back to the budget, and its program's other recorded states go first.
                bool resume = false;

                if (record.ReplayMs > 0)
                {
                    bool spent = _replayMs - _usedReplayMs >= ReplayWorkBudgetMs;
                    _usedReplayMs += record.ReplayMs;
                    record.ReplayMs = 0;
                    CreditedReplays++;
                    resume = spent && _replayMs - _usedReplayMs < ReplayWorkBudgetMs && _inFlight == 0;
                }
                else if (record.Status == State.Scheduled)
                {
                    record.ReplayMs = -1; // used before its completion is counted: credited there
                }

                if ((Activate(record.Program) || resume) && !_stopped)
                {
                    ThreadPool.UnsafeQueueUserWorkItem(_ => Pump(), null);
                }
'''),
    ('''                _stopped = true;
                _ready.Clear();''',
     '''                _stopped = true;
                _ready.Clear();
                _active.Clear(); // RewindBox (adapt_replay_active_programs)'''),
    ('''                int planned = _ready.Count;
''', '''                int planned = _ready.Count + _active.Count; // RewindBox (adapt_replay_active_programs)
'''),
    ('''                    $"lines not written {LinesNotWritten} (adapt_pipeline_variant_replay, adapt_variant_journal_room).";''',
     '''                    $"lines not written {LinesNotWritten}. Active programs {ActivePrograms} ({ActiveReplays} states moved first, " +
                    $"{_active.Count} waiting), used replays credited {CreditedReplays} ({_usedReplayMs} ms) " +
                    "(adapt_pipeline_variant_replay, adapt_variant_journal_room, adapt_replay_active_programs).";'''),
)


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    path = source / MANAGER
    for old, new in PATCHES:
        once(path, old, new)
    return [path]
