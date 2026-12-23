"""The GC keep-alive requests no background gen2 any more: the collector keeps its thread by its own flag (every title).

Measured (the maintainer's reading of the IPA 895 capture 8df1c7cb, Hogwarts Legacy, no new counter): a background
gen2 about every 15 s that lasts about 4 s, frames falling from 28-30 to about 24 FPS while it runs, 35 to 66 MiB/s
decompressed by the kernel during the collections. In that capture the engine itself asks for a background gen2 12 to
16 s after the previous one (BackgroundGcKeepAlive, adapt_bgc_keepalive): a full mark and sweep of the managed heap,
whose pages are largely in the compressor while the device is short of memory, made only so that the workstation
collector's thread does not leave on its 20 s idle wait (a thread created again by a later gen2 can lose the NativeAOT
10.0.0 start race, and that gen2 then runs blocking: IPA 690/691, 739/740). The runtime's own background gen2s came
14 to 22 s apart in streaming (IPA 739/740) and one to three minutes apart elsewhere.

What the code shows (EmbeddedSession.cs, BackgroundGcKeepAlive.Loop): every request is GC.Collect(2, Forced, blocking:
false, compacting: false) in a 12-16 s window opened by the last background record; the fragmentation guard, the
dormancy lines, the small-heap rule and the alignment on ephemeral collections only decide when that request is made.

Change (EmbeddedSession.cs, BackgroundGcKeepAlive.Loop only; every title): adapt_bgc_thread_kept (previous adapter)
keeps the collector's keep_bgc_threads_p set outside background collections, at every sched_yield of the Core, so its
thread waits again instead of leaving. The loop therefore makes no request any more, and yields once a poll
(Thread.Yield is the runtime's PalSwitchToThread, the Core's sched_yield), so the flag is set again within a poll of
each collection's end even when nothing else in the process yields. Background gen2s run when the runtime's own budgets
call for them. The loop's other work is unchanged: the collection class release, the stall compaction poll, the
ephemeral pause journal and the count of background records. The run's request counters and the class's Requests
property go (nothing else read them; left unassigned they would be compiler warnings), and the gcKeepAlive summary says
"background gen2 requests 0" and the background records seen.

What stays: the class's policy members (Decide, RequestNow, FragmentationOf, the constants and seams) for the gates
that test them, KeepAliveMemoryHold (unused since adapt_keepalive_hold_off), Start, Stop and their other journal lines,
the poll period, every GC setting.

Not measured: no iPhone has run this code. Expected: background gen2s at the runtime's own pace (fewer than one every
12-16 s in play; gcKeepAlive summary "background gen2 requests 0" and its background records), no in-play blocking
gen2 flagged fellBackFromBackground after the session's first background collection, and less kernel decompression
outside the remaining collections. Not a claim: frame rate and decompression are to be read on a capture.

Fail closed: the session file must be the one adapt_keepalive_after_ephemeral leaves. Rollback: drop this adapter and
adapt_bgc_thread_kept from prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

SESSION = 'src/Ryujinx.Library/EmbeddedSession.cs'
# The preparation of Core 93da4057e: the file as adapt_keepalive_after_ephemeral leaves it.
BASELINE = {
    SESSION: '8bee782112d4098b95bb47fcfcf800abb9c32f5d9752a6734e89e67e5aca077c',
}

RUN_OLD = '''        public long Requests, Missed, SmallHeap, Changes;
        public long Fragmented, Elevated; // RewindBox (adapt_bgc_fragmentation_guard)
        public long Dormant; // RewindBox (adapt_gc_keepalive_dormant): windows closed dormant after a fragmented skip
        public long AfterEphemeral, AtLatest; // RewindBox (adapt_keepalive_after_ephemeral): the requests, by what allowed them
'''
RUN_NEW = '''        public long Changes; // RewindBox (adapt_keepalive_no_collection): background records seen; no request is made
'''

REQUESTS_OLD = '''    public static long Requests => System.Threading.Volatile.Read(ref _current)?.Requests ?? 0;

    public static void Start(long generation)
'''
REQUESTS_NEW = '''    // RewindBox (adapt_keepalive_no_collection): no request count any more (nothing read it outside this class).
    public static void Start(long generation)
'''

SUMMARY_OLD = '''            EmbeddedLaunchDiagnostics.Record("gcKeepAlive", "summary", detail:
                $"background gen2 requests {run.Requests}, windows missed {run.Missed}, small-heap skips {run.SmallHeap}, " +
                $"background records seen {run.Changes}, fragmented skips {run.Fragmented}, requests run blocking {run.Elevated}, " +
                $"dormant after a fragmented skip {run.Dormant}, requests right after an ephemeral collection {run.AfterEphemeral}, " +
                $"at {LatestRequestMs} ms without one {run.AtLatest} " +
                "(adapt_bgc_keepalive, adapt_bgc_fragmentation_guard, adapt_gc_keepalive_dormant, adapt_keepalive_after_ephemeral)");
'''
SUMMARY_NEW = '''            EmbeddedLaunchDiagnostics.Record("gcKeepAlive", "summary", detail:
                $"background gen2 requests 0, background records seen {run.Changes}: the collector keeps its thread by its own " +
                "flag (adapt_bgc_keepalive, adapt_bgc_thread_kept, adapt_keepalive_no_collection)");
'''

STATE_OLD = '''            long lastChange = -1;
            bool counted = false;
            bool refusedThisWindow = false; // RewindBox (adapt_gc_keepalive_dormant)

            while (System.Threading.Volatile.Read(ref run.Stop) == 0)
'''
STATE_NEW = '''            // RewindBox (adapt_keepalive_no_collection): no request window, so no window state.
            while (System.Threading.Volatile.Read(ref run.Stop) == 0)
'''

CLOCK_OLD = '''                EmbeddedHeapCompaction.OnPoll();
                long now = ReadMilliseconds();
                bool ephemeralEnded = false; // RewindBox (adapt_keepalive_after_ephemeral): set by this poll's read below
'''
CLOCK_NEW = '''                EmbeddedHeapCompaction.OnPoll();
                // RewindBox (adapt_keepalive_no_collection): no clock read; nothing is timed any more.
'''

EPHEMERAL_OLD = '''                        lastEphemeral = ephemeral.Index;
                        ephemeralEnded = true; // RewindBox (adapt_keepalive_after_ephemeral)
                        NoteEphemeral(run, ephemeral);
'''
EPHEMERAL_NEW = '''                        lastEphemeral = ephemeral.Index;
                        NoteEphemeral(run, ephemeral);
'''

WINDOW_OLD = '''                if (index != lastIndex)
                {
                    lastIndex = index;
                    lastChange = now;
                    counted = false;
                    refusedThisWindow = false; // RewindBox (adapt_gc_keepalive_dormant)
                    run.Changes++;
                    continue;
                }

                double fragmentation = ReadFragmentation(); // RewindBox (adapt_bgc_fragmentation_guard)
                // RewindBox (adapt_keepalive_hold_off): the keep-alive's own decision, short of memory too. Holding the
                // request (adapt_keepalive_memory_hold) let the BGC thread leave, and the runtime's next gen2 ran blocking.
                switch (Decide(lastChange < 0 ? -1 : now - lastChange, ReadHeapBytes(), fragmentation))
                {
                    case Decision.Fragmented:
                        if (!counted) { run.Fragmented++; counted = true; }
                        refusedThisWindow = true; // RewindBox (adapt_gc_keepalive_dormant)
                        break;
                    case Decision.Induce:
                        // RewindBox (adapt_keepalive_after_ephemeral): right after an ephemeral collection ended, or from
                        // LatestRequestMs on; otherwise nothing at this poll, and the next one decides again.
                        if (!RequestNow(now - lastChange, ephemeralEnded)) break;
                        long blockingBefore = ReadBlockingIndex();
                        long requestStart = ReadMilliseconds();
                        RequestBackgroundCollection();
                        if (ReadBlockingIndex() != blockingBefore && ++run.Elevated <= MaxElevatedLines)
                        {
                            EmbeddedLaunchDiagnostics.Record("gcKeepAlive", "elevated", detail:
                                $"a requested background gen2 ran blocking: {ReadMilliseconds() - requestStart} ms in the call, " +
                                $"fragmentation {fragmentation:F3} (limit {FragmentationLimit:F2}) (adapt_bgc_fragmentation_guard)");
                        }
                        // The next attempt waits a whole window again unless the record changes first.
                        lastChange = now;
                        refusedThisWindow = false; // RewindBox (adapt_gc_keepalive_dormant)
                        if (ephemeralEnded) run.AfterEphemeral++; else run.AtLatest++; // RewindBox (adapt_keepalive_after_ephemeral)
                        if (++run.Requests == 1)
                        {
                            EmbeddedLaunchDiagnostics.Record("gcKeepAlive", "started", detail:
                                "background gen2 requested 12-16 s after the previous one (adapt_bgc_keepalive)");
                        }
                        break;
                    case Decision.Missed:
                        // RewindBox (adapt_gc_keepalive_dormant): every poll of the window was refused for fragmentation; no
                        // request now until the runtime's next background gen2 changes the record. Said once per window.
                        if (refusedThisWindow)
                        {
                            refusedThisWindow = false;
                            if (++run.Dormant <= MaxDormantLines)
                            {
                                EmbeddedLaunchDiagnostics.Record("gcKeepAlive", "dormant", detail:
                                    $"window closed with gen2 + LOH fragmentation {fragmentation:F3} above {FragmentationLimit:F2}: " +
                                    "no request until the runtime's next background gen2 (adapt_gc_keepalive_dormant)");
                            }
                        }
                        if (!counted) { run.Missed++; counted = true; }
                        break;
                    case Decision.SmallHeap:
                        if (!counted) { run.SmallHeap++; counted = true; }
                        break;
                }
'''
WINDOW_NEW = '''                if (index != lastIndex)
                {
                    lastIndex = index;
                    run.Changes++;
                }

                // RewindBox (adapt_keepalive_no_collection): no request window any more (its fragmentation guard, dormancy,
                // heap size and alignment on ephemeral collections only decided when to request): a background gen2 starts
                // when the runtime's own budgets call for one. The background records are still counted for the summary.
                // The collector keeps its thread by its own flag, which the Core's sched_yield sets again after each
                // background collection (adapt_bgc_thread_kept); one yield a poll makes sure that happens within a poll.
                System.Threading.Thread.Yield();
'''

PAIRS = ((RUN_OLD, RUN_NEW), (REQUESTS_OLD, REQUESTS_NEW), (SUMMARY_OLD, SUMMARY_NEW), (STATE_OLD, STATE_NEW),
         (CLOCK_OLD, CLOCK_NEW), (EPHEMERAL_OLD, EPHEMERAL_NEW), (WINDOW_OLD, WINDOW_NEW))


def apply(source):
    path = source / SESSION
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for old, new in PAIRS:
        once(path, old, new)
    return [path]
