"""Give the collector's free space back to iOS in play when the device itself is short of memory (every title).

IPA 892 / Core e65684fc (source 2cf93382), Hogwarts Legacy, live capture of 6 December 2026 (private journals, not in
the repository; pids 8421 and 9645, both ended in play, in the foreground, with no fatal signal and no stop of the
engine's own in the journals: what ended them is not established):
- the device (kern.memorystatus_level) falls to 4 to 10 % of its memory available within a minute of play and stays
  there; six and two memory warnings, the last one 6 s before the second end;
- this process 1.9 to 2.5 GiB under its own limit all along (os_proc_available_memory): the guest's 4 GiB are charged
  to the memory helpers, so the process's headroom no longer says anything about the device;
- the first loading fills the large object heap (411 MiB occupied 15 s after the first frame of pid 8421); from then on
  every journaled background collection finds it at 409 to 446 MiB with 155 to 277 MiB (pid 8421, 11 of 12; 47 once)
  and 189 to 253 MiB (pid 9645, the last five; 116 and 96 in the two that follow a loading) still free BEFORE it
  runs, and leaves 195 to 285 MiB free (once 139): the space is a loading's leftover, not working room the next
  allocations reuse; gen2 keeps up to 128 MiB free (58 to 128 in the last three minutes of pid 8421). Committed,
  touched, and compressed by the kernel with the rest (7.5 GiB compressed in the first 86 s of play of pid 8421,
  26.3 GiB in the next 100 s, 1.67 million pages decompressed);
- the only compaction of each session is the first frame's: committed 806 -> 471 and 812 -> 471 MiB (LOH 506 -> 265
  and 497 -> 264 MiB), the process footprint 2725 -> 2479 and 2695 -> 2442 MiB (246 and 253 MiB given back to iOS,
  about three quarters of the committed bytes), pause 111 and 108 ms;
- from 56 and 60 s after the first frame the device is at 8 % available or less in 91 of the 95 journaled seconds of
  the two sessions.
Read in the final preparation (EmbeddedMemory.cs): in play the heap is compacted only by the stall rule
(adapt_stall_compaction), which asks for 700 ms without a frame AND a process headroom of 256 MiB or less
(MayCompactInGap). With the helpers that headroom never falls, so the rule cannot run on this device; the pause rule
needs a host pause. adapt_loh_compaction_request only sets CompactOnce for a blocking gen2 the collector never runs in
play (every gen2 of the two sessions is a background one).

Change (EmbeddedMemory.cs, EmbeddedSession.cs; nothing in the GC configuration, rendering or emulation):
- EmbeddedHeapCompaction.OnDevicePoll, called by the keep-alive's loop (every 250 ms, its own thread) before its sleep:
  when the device has 8 % or less available, the last collection left 128 MiB or more free in gen2 and the LOH
  (StallReclaimableBytes), the session's first frame is 10 s old and no compaction ran in the last 60 s, the same
  blocking compaction as the other rules (Compact, behind its gate) is run
  - inside a hitch already in progress (no frame for 100 ms: the pause lengthens a stutter the player already sees),
  - or at the next poll once the rule has held for 10 s without such a hitch,
  never while the render thread is held in one drain for 350 ms or more (a compile freeze: the drain guard's case),
  in a host pause, after a stop request, or before a session presents.
- At most 8 a session; a compaction that gave back less than 64 MiB of committed heap (the free space was the
  collector's working room, not a leftover peak) or whose pause passed 400 ms (a freeze the player must not get every
  minute) is followed by 5 min without one.
- The device's level is read once a second while the rule does not hold (one sysctl); the collector's figures only
  when the device is short.
The journal line is Compact's ("memory heapCompacted devicePressure ...: footprint, committed, LOH and gen2 before and
after, pause"), so each compaction states what it gave back and what it cost.

Expected on the device (not measured; no frame rate claim): at the last journaled collections of the two sessions
266 + 128 and 259 + 50 MiB were free in the large object heap and gen2, so one compaction would decommit about 310 to
390 MiB there; at the first frames' ratio that is 230 to 290 MiB of footprint given back to iOS (about 3 points of
kern.memorystatus_level on an 8 GiB iPhone), for one pause per compaction. The first-frame compactions took 108 to
111 ms on a 0.8 GiB heap with nothing compressed; in play under pressure part of the heap must be decompressed first,
so the pause is expected longer. Other journals: 158 ms for 355 MiB given back (IPA 771, Hogwarts Legacy), 345 to
346 ms (IPA 748-751, SSBU), and 675 ms for a blocking gen2 of the collector's own with the device short, 34 967 pages
decompressed inside it (IPA 767, SSBU; docs/melonx-ipa767-journals-2026-11-17.md). The large object heap grows back
when a later loading allocates at once (the collections with 47, 116 and 96 MiB free above); the rule then holds again
and the next compaction, 60 s later at the earliest (5 min after a pause over 400 ms), gives that back. The journal
line says what each compaction really gave and cost. Whether this keeps a session from ending is not known: what
ended the two sessions is not established (no report of the end was available).
History: an adapter of this name shipped in IPA 824 (fcea4ea2d, from an IPA 822 journal that read the same state:
115 to 250 MiB free in the large object heap after each background collection, the device at 7 to 10 % available, the
process 2.2 to 2.35 GB under its limit) and left with the return to IPA 822's engine (e776bfd45). Hogwarts Legacy then
ended before play, on cold Metal compiles, so that rule was never observed in play; nothing of it was refuted or
measured. This one is written anew from the IPA 892 capture: it does not need a 250 ms gap (it waits 10 s for a hitch,
then runs), predicts no pause, and rests after a long or a poor compaction instead of closing for the session.
Phase 6 (IPA 857; docs/evidence/melonx-854-proxy-loop-2026-11-29.md, 9.4 and 9.6) examined the same lever and left
it: a 650 ms pause under pressure, and a large object heap filled again 15 to 20 s after the first frame's compaction.
What the IPA 892 collections add: in play that space stays free (16 of the 19 journaled background collections of the
two sessions, 5 and 2.5 min long, find 155 MiB or more of it unused); and the cost is bounded here (inside a hitch
when there is one, 60 s apart, 5 min after a long pause, 8 a session). The maintainer asked for it after the two ends.
Rollback: drop this adapter from prepare_embedded.py and ORDER. Fail closed on drift: both files must be the final
preparation's before it.
"""
import hashlib
from adapt_session import once

MEMORY = 'src/Ryujinx.Library/EmbeddedMemory.cs'
SESSION = 'src/Ryujinx.Library/EmbeddedSession.cs'
BASELINE = {
    MEMORY: '7b2185f7752332af56e8710ba09911b1c6239cef70150706c64b71c76dda8cd9',
    SESSION: '8bee782112d4098b95bb47fcfcf800abb9c32f5d9752a6734e89e67e5aca077c',
}

RULE_ANCHOR = '''    // RewindBox (adapt_stall_compaction_drain_guard) end

    private static void Compact(string reason, int generation = -1, long presentStamp = -1)
'''
RULE = '''    // RewindBox (adapt_stall_compaction_drain_guard) end

    // RewindBox (adapt_device_pressure_compaction) begin
    // IPA 892, Hogwarts Legacy (two sessions that ended in play, cause not established): the device at 4 to 8 % of its
    // memory available with memory warnings, while this process kept 1.9 to 2.5 GiB of headroom to its own limit (the
    // guest's memory is charged to the memory helpers) and every background collection left 150 to 300 MiB free in the
    // large object heap. Neither rule above could run: the pause rule needs a host pause, the stall rule 700 ms without
    // a frame and a process headroom of 256 MiB or less. This rule answers the device itself.
    internal const int DevicePressurePercent = 8;
    internal const long DevicePressureCheckMs = 1000;
    internal const long DevicePressureIntervalMs = 60_000;
    internal const long DevicePressureQuietMs = 300_000;
    internal const int DevicePressureHitchMs = 100;
    internal const long DevicePressureWaitMs = 10_000;
    internal const int DevicePressureMaxPerSession = 8;
    internal const double DevicePressureLongPauseMs = 400;

    private static long _deviceSession;   // the first-frame stamp of the session the fields below belong to
    private static int _deviceCompactions;
    private static long _deviceChecked;   // the last read of the device's level while the rule did not hold
    private static long _deviceHeldSince; // 0: the rule does not hold
    private static long _deviceNotBefore; // after a compaction that gave little back or paused for long

    internal static int DeviceCompactions => System.Threading.Volatile.Read(ref _deviceCompactions);

    // The rule: enough free space to give back, the device short, the session past its first loading, not too often.
    internal static bool ShouldCompactForDevice(long reclaimable, int devicePercent, long sinceFirstFrameMs,
        long sinceLastCompactionMs, int done) =>
        reclaimable >= StallReclaimableBytes && devicePercent >= 0 && devicePercent <= DevicePressurePercent &&
        sinceFirstFrameMs >= StallAfterFirstFrameMs && sinceLastCompactionMs >= DevicePressureIntervalMs &&
        done >= 0 && done < DevicePressureMaxPerSession;

    // The moment, once the rule holds: inside a hitch already in progress (no frame for DevicePressureHitchMs), so that
    // the pause lengthens a stutter the player already sees instead of adding one; after DevicePressureWaitMs without
    // such a hitch, the next poll (the device stays short meanwhile).
    internal static bool DevicePressureMoment(long sinceLastPresentMs, long heldForMs) =>
        sinceLastPresentMs >= DevicePressureHitchMs || heldForMs >= DevicePressureWaitMs;

    // The wait after a compaction, from what it gave back and what it cost: little given back means the free space
    // was the collector's working room between two background collections, not what a loading left behind; a pause
    // over DevicePressureLongPauseMs is a freeze the player must not get every minute.
    internal static long DevicePressureRestMs(long committedBefore, long committedAfter, double pauseMs) =>
        committedBefore - committedAfter >= MinimumReclaimableBytes && pauseMs <= DevicePressureLongPauseMs
            ? DevicePressureIntervalMs : DevicePressureQuietMs;

    // The keep-alive's loop (every 250 ms, on its thread), before its sleep.
    internal static void OnDevicePoll()
    {
        try
        {
            long first = System.Threading.Volatile.Read(ref _firstPresent);

            if (first == 0 || System.Threading.Volatile.Read(ref _hostPaused) || !Ryujinx.Memory.HostMemoryBudget.IsConstrained)
            {
                return;
            }

            long now = System.Environment.TickCount64;

            if (System.Threading.Volatile.Read(ref _deviceSession) != first)
            {
                // Another session (its first frame): its own count, nothing held over.
                System.Threading.Volatile.Write(ref _deviceSession, first);
                System.Threading.Volatile.Write(ref _deviceCompactions, 0);
                System.Threading.Volatile.Write(ref _deviceChecked, 0);
                System.Threading.Volatile.Write(ref _deviceHeldSince, 0);
                System.Threading.Volatile.Write(ref _deviceNotBefore, 0);
            }

            int done = System.Threading.Volatile.Read(ref _deviceCompactions);
            long held = System.Threading.Volatile.Read(ref _deviceHeldSince);

            // While the rule does not hold the device's level is read once a second; while it holds, at every poll
            // (the poll is what sees a hitch).
            if (done >= DevicePressureMaxPerSession || now < System.Threading.Volatile.Read(ref _deviceNotBefore) ||
                (held == 0 && now - System.Threading.Volatile.Read(ref _deviceChecked) < DevicePressureCheckMs))
            {
                return;
            }

            System.Threading.Volatile.Write(ref _deviceChecked, now);

            int device = Ryujinx.Memory.HostMemoryBudget.DeviceAvailablePercent;
            long last = System.Threading.Interlocked.Read(ref _lastCompaction);

            if (device < 0 || device > DevicePressurePercent ||
                !ShouldCompactForDevice(ReclaimableBytes(System.GC.GetGCMemoryInfo()), device, now - first,
                    last == 0 ? long.MaxValue : now - last, done))
            {
                System.Threading.Volatile.Write(ref _deviceHeldSince, 0);
                return;
            }

            if (held == 0)
            {
                held = now;
                System.Threading.Volatile.Write(ref _deviceHeldSince, now);
            }

            long gap = now - System.Threading.Volatile.Read(ref _lastPresent);

            // Not in a compile freeze (the render thread held in one drain: adapt_stall_compaction_drain_guard's case).
            if (!DevicePressureMoment(gap, now - held) ||
                Ryujinx.Common.EmbeddedPerformanceDiagnostics.RenderDrainInFlightMs() >= StallDrainMs)
            {
                return;
            }

            System.Func<bool> stopRequested = System.Threading.Volatile.Read(ref _stopping);

            if (stopRequested != null && stopRequested())
            {
                return;
            }

            int before = System.Threading.Volatile.Read(ref Compactions);
            long committedBefore = System.GC.GetGCMemoryInfo().TotalCommittedBytes;

            Compact(string.Create(System.Globalization.CultureInfo.InvariantCulture,
                $"devicePressure {device} % available, no frame for {gap} ms, rule held {now - held} ms (adapt_device_pressure_compaction)"));

            if (System.Threading.Volatile.Read(ref Compactions) != before)
            {
                System.GCMemoryInfo after = System.GC.GetGCMemoryInfo(System.GCKind.FullBlocking);

                System.Threading.Volatile.Write(ref _deviceCompactions, done + 1);
                System.Threading.Volatile.Write(ref _deviceHeldSince, 0);
                System.Threading.Volatile.Write(ref _deviceNotBefore, System.Environment.TickCount64 +
                    DevicePressureRestMs(committedBefore, after.TotalCommittedBytes, after.PauseDurations[0].TotalMilliseconds));
            }
        }
        catch (System.Exception error)
        {
            Ryujinx.Common.EmbeddedLaunchDiagnostics.Record("memory", "heapCompactionFailed", detail: "devicePressure: " + error.GetType().Name);
        }
    }
    // RewindBox (adapt_device_pressure_compaction) end

    private static void Compact(string reason, int generation = -1, long presentStamp = -1)
'''

# At the top of the keep-alive's loop, before its sleep: the lines after the sleep belong to earlier adapters
# (adapt_collection_class, adapt_stall_compaction), whose own gates find their texts whole in the final preparation.
POLL_OLD = '''            while (System.Threading.Volatile.Read(ref run.Stop) == 0)
            {
                System.Threading.Thread.Sleep(PollMs);
'''
POLL_NEW = '''            while (System.Threading.Volatile.Read(ref run.Stop) == 0)
            {
                // RewindBox (adapt_device_pressure_compaction): in play, when the device itself is short of memory.
                EmbeddedHeapCompaction.OnDevicePoll();
                System.Threading.Thread.Sleep(PollMs);
'''

PAIRS = ((MEMORY, RULE_ANCHOR, RULE), (SESSION, POLL_OLD, POLL_NEW))


def apply(source):
    paths = {name: source / name for name in BASELINE}
    for name, expected in BASELINE.items():  # empty when the adapter control reverses this adapter
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return list(paths.values())
