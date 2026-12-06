// The production EmbeddedHeapCompaction class (the candidate EmbeddedMemory.cs, between its markers, unchanged) next to
// four doubles: HostMemoryBudget (device share, process headroom and constraint set by the fixture; footprint = this
// process's resident bytes), the launch journal, the render-drain age and the Library's retention note.
// "policy": adapt_device_pressure_compaction's rule, moment and rest at their limits.
// "live": OnDevicePoll against the real collector, polled as the keep-alive does. A session's first frame is aged by
// writing the class's own stamps (no clock is injected in production code), frames are stamped by NotePresented.
using System;
using System.Collections.Generic;
using System.Reflection;
using System.Text.Json;
using System.Threading;
using Ryujinx.Library;

namespace Ryujinx.Memory
{
    public static class HostMemoryBudget
    {
        public static bool Constrained = true;
        public static bool IsConstrained => Constrained;
        public static int Device = 20;
        public static int DeviceAvailablePercent => Device;
        public static ulong Headroom = 2048UL << 20; // IPA 892: 1.9 to 2.5 GiB all along
        public static ulong AvailableBytes => Headroom;
        public static ulong FootprintBytes => (ulong)Environment.WorkingSet;
    }
}

namespace Ryujinx.Common
{
    public static class EmbeddedLaunchDiagnostics
    {
        public static readonly List<string> Lines = new();
        public static void Record(string stage, string status, int code = 0, string detail = "", long performanceGeneration = 0)
        {
            lock (Lines) Lines.Add(stage + " " + status + ": " + detail);
        }
    }

    public static class EmbeddedPerformanceDiagnostics
    {
        public static long Drain = -1;
        public static long RenderDrainInFlightMs() => Volatile.Read(ref Drain);
    }
}

namespace Ryujinx.Library
{
    internal static class Library
    {
        internal static void RecordRetentionChain(string moment) { }
    }
}

static class Fixture
{
    const BindingFlags Private = BindingFlags.NonPublic | BindingFlags.Static;
    const long MiB = 1024 * 1024;
    static readonly List<string> Failed = new();
    static int checks;
    static readonly List<byte[]> Live = new();

    static void Check(bool ok, string message)
    {
        checks++;
        if (!ok) Failed.Add(message);
    }

    static FieldInfo Field(string name) => typeof(EmbeddedHeapCompaction).GetField(name, Private) ?? throw new MissingFieldException(name);
    static long Get(string name) => Convert.ToInt64(Field(name).GetValue(null));
    static void Set(string name, object value) => Field(name).SetValue(null, value);
    static int Compactions => Volatile.Read(ref EmbeddedHeapCompaction.Compactions);
    static long Reclaimable() => EmbeddedHeapCompaction.ReclaimableBytes(GC.GetGCMemoryInfo());
    static int Journal(string text) { lock (Ryujinx.Common.EmbeddedLaunchDiagnostics.Lines) return Ryujinx.Common.EmbeddedLaunchDiagnostics.Lines.FindAll(l => l.Contains(text)).Count; }

    // The "rule held N ms" figure of the last compaction's journal line (-1 without one).
    static long LastHeld()
    {
        lock (Ryujinx.Common.EmbeddedLaunchDiagnostics.Lines)
        {
            string line = Ryujinx.Common.EmbeddedLaunchDiagnostics.Lines.FindLast(l => l.Contains("heapCompacted: devicePressure"));
            if (line == null) return -1;
            int at = line.IndexOf("rule held ", StringComparison.Ordinal) + 10;
            return long.Parse(line.AsSpan(at, line.IndexOf(" ms", at, StringComparison.Ordinal) - at));
        }
    }

    // A loading's large objects: `total` bytes allocated, one array in four kept, then a collection that sweeps the rest
    // (free space the large object heap keeps committed).
    static void LoadingBurst(int seed, long total)
    {
        var random = new Random(seed);
        var all = new List<byte[]>();
        for (long done = 0; done < total;)
        {
            var block = new byte[random.Next(256 * 1024, 4 * 1024 * 1024)];
            Array.Fill(block, (byte)1);
            all.Add(block);
            done += block.Length;
        }
        for (int i = 0; i < all.Count; i += 4) Live.Add(all[i]);
        all.Clear();
        GC.Collect(2, GCCollectionMode.Forced, blocking: true, compacting: false);
    }

    // The session's first frame `ageMs` ago, the last frame `gapMs` ago, the rule's own state cleared.
    static void Session(long ageMs, long gapMs)
    {
        long now = Environment.TickCount64;
        Set("_firstPresent", now - ageMs);
        Set("_lastPresent", now - gapMs);
        Set("_hostPaused", false);
        Set("_stopping", null);
    }

    static void Frame() => Set("_lastPresent", Environment.TickCount64);
    static void LastFrame(long gapMs) => Set("_lastPresent", Environment.TickCount64 - gapMs);

    static object Policy()
    {
        long need = EmbeddedHeapCompaction.StallReclaimableBytes;
        int pct = EmbeddedHeapCompaction.DevicePressurePercent;
        long age = EmbeddedHeapCompaction.StallAfterFirstFrameMs, every = EmbeddedHeapCompaction.DevicePressureIntervalMs;
        int max = EmbeddedHeapCompaction.DevicePressureMaxPerSession;
        Check(pct == 8 && every == 60_000 && max == 8 && EmbeddedHeapCompaction.DevicePressureHitchMs == 100 &&
              EmbeddedHeapCompaction.DevicePressureWaitMs == 10_000 && EmbeddedHeapCompaction.DevicePressureQuietMs == 300_000 &&
              EmbeddedHeapCompaction.DevicePressureCheckMs == 1000, "the bounds: 8 %, 60 s, 8 a session, hitch 100 ms, wait 10 s, quiet 5 min");
        Check(EmbeddedHeapCompaction.ShouldCompactForDevice(need, pct, age, every, 0), "the rule holds at each of its limits");
        Check(!EmbeddedHeapCompaction.ShouldCompactForDevice(need - 1, pct, age, every, 0), "not for less than 128 MiB free");
        Check(!EmbeddedHeapCompaction.ShouldCompactForDevice(need, pct + 1, age, every, 0), "not above 8 % of the device available");
        Check(!EmbeddedHeapCompaction.ShouldCompactForDevice(need, -1, age, every, 0), "not when the device's level cannot be read");
        Check(EmbeddedHeapCompaction.ShouldCompactForDevice(need, 0, age, every, 0), "at 0 %");
        Check(!EmbeddedHeapCompaction.ShouldCompactForDevice(need, pct, age - 1, every, 0), "not in the session's first 10 s");
        Check(!EmbeddedHeapCompaction.ShouldCompactForDevice(need, pct, age, every - 1, 0), "not within 60 s of a compaction");
        Check(EmbeddedHeapCompaction.ShouldCompactForDevice(need, pct, age, long.MaxValue, max - 1), "the eighth of a session");
        Check(!EmbeddedHeapCompaction.ShouldCompactForDevice(need, pct, age, long.MaxValue, max), "no ninth");
        Check(!EmbeddedHeapCompaction.ShouldCompactForDevice(need, pct, age, every, -1), "a negative count refuses");
        // IPA 892: 2 GiB of process headroom never mattered to this rule (the stall rule's gate would refuse).
        Check(!EmbeddedHeapCompaction.MayCompactInGap(2048UL << 20), "the stall rule refuses at the 892 headroom (unchanged)");
        Check(!EmbeddedHeapCompaction.DevicePressureMoment(99, 9_999), "no moment: frames are presented and the rule is recent");
        Check(EmbeddedHeapCompaction.DevicePressureMoment(100, 0), "a hitch of 100 ms is a moment");
        Check(EmbeddedHeapCompaction.DevicePressureMoment(33, 10_000), "10 s without a hitch is a moment");
        Check(EmbeddedHeapCompaction.DevicePressureLongPauseMs == 400, "a pause over 400 ms is a long one");
        Check(EmbeddedHeapCompaction.DevicePressureRestMs(900 * MiB, 836 * MiB, 110) == 60_000, "64 MiB given back in 110 ms: the 60 s interval");
        Check(EmbeddedHeapCompaction.DevicePressureRestMs(900 * MiB, 836 * MiB + 1, 110) == 300_000, "less: 5 min of rest");
        Check(EmbeddedHeapCompaction.DevicePressureRestMs(900 * MiB, 950 * MiB, 110) == 300_000, "a heap that grew: 5 min of rest");
        Check(EmbeddedHeapCompaction.DevicePressureRestMs(900 * MiB, 600 * MiB, 400) == 60_000, "300 MiB given back in 400 ms: the 60 s interval");
        Check(EmbeddedHeapCompaction.DevicePressureRestMs(900 * MiB, 600 * MiB, 400.1) == 300_000, "a longer pause: 5 min of rest, whatever it gave back");
        return new { checks, failed = Failed };
    }

    static object LiveRun()
    {
        var steps = new List<object>();

        // No session presents: nothing, whatever the device says.
        LoadingBurst(1, 420 * MiB);
        long free0 = Reclaimable();
        Check(free0 >= EmbeddedHeapCompaction.StallReclaimableBytes, $"the fixture's heap has free space to give back ({free0 / MiB} MiB)");
        Ryujinx.Memory.HostMemoryBudget.Device = 5;
        Set("_firstPresent", 0L);
        for (int i = 0; i < 8; i++) EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 0, "no session presents: no compaction");

        // A session in its first 10 s: nothing.
        Session(ageMs: 5_000, gapMs: 400);
        for (int i = 0; i < 6; i++) { EmbeddedHeapCompaction.OnDevicePoll(); Thread.Sleep(20); }
        Check(Compactions == 0, "the session's first 10 s: no compaction, even in a hitch");

        // Past 10 s, the device not short: nothing, and the level is read once a second only.
        Session(ageMs: 30_000, gapMs: 400);
        Ryujinx.Memory.HostMemoryBudget.Device = 9;
        EmbeddedHeapCompaction.OnDevicePoll();
        long checkedAt = Get("_deviceChecked");
        Check(Compactions == 0 && Get("_deviceHeldSince") == 0 && checkedAt != 0, "the device at 9 %: the rule does not hold");
        Ryujinx.Memory.HostMemoryBudget.Device = 5;
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 0 && Get("_deviceChecked") == checkedAt, "the level is not read again within the second");

        // The device short, frames presented (no hitch): the rule holds and waits.
        Thread.Sleep(1050);
        Frame();
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 0 && Get("_deviceHeldSince") != 0, "the device at 5 %, frames presented: the rule holds, no compaction yet");
        for (int i = 0; i < 8; i++) { Frame(); EmbeddedHeapCompaction.OnDevicePoll(); Thread.Sleep(30); }
        Check(Compactions == 0, "300 ms of frames every 30 ms: still none");

        // A compile freeze (the render thread held in one drain): not now.
        LastFrame(400);
        Volatile.Write(ref Ryujinx.Common.EmbeddedPerformanceDiagnostics.Drain, 400);
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 0, "a hitch with the render thread held in one drain for 400 ms: no compaction");
        Volatile.Write(ref Ryujinx.Common.EmbeddedPerformanceDiagnostics.Drain, 200);

        // A stop request: not now.
        Set("_stopping", (Func<bool>)(() => true));
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 0, "a stop was requested: no compaction");
        Set("_stopping", (Func<bool>)(() => false));

        // A host pause: its own rule.
        Set("_hostPaused", true);
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 0, "a host pause: no compaction from this rule");
        Set("_hostPaused", false);

        // An unconstrained host: nothing.
        Ryujinx.Memory.HostMemoryBudget.Constrained = false;
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 0, "an unconstrained host: no compaction");
        Ryujinx.Memory.HostMemoryBudget.Constrained = true;

        // A hitch of 120 ms with a drain under half the stall gap: the compaction, the free space given back.
        long committedBefore = GC.GetGCMemoryInfo().TotalCommittedBytes;
        LastFrame(120);
        EmbeddedHeapCompaction.OnDevicePoll();
        long committedAfter = GC.GetGCMemoryInfo(GCKind.FullBlocking).TotalCommittedBytes;
        long free1 = Reclaimable();
        Check(Compactions == 1 && EmbeddedHeapCompaction.DeviceCompactions == 1, "a hitch of 120 ms while the rule holds: one compaction");
        Check(free1 < free0 / 4 && committedBefore - committedAfter >= 100 * MiB,
              $"the free space is given back (free {free0 / MiB} -> {free1 / MiB} MiB, committed {committedBefore / MiB} -> {committedAfter / MiB} MiB)");
        Check(Journal("heapCompacted: devicePressure 5 % available, no frame for 1") == 1 && Journal("(adapt_device_pressure_compaction)") == 1,
              "the journal line names the rule, the device's level and the hitch");
        Check(Get("_deviceHeldSince") == 0 && Get("_deviceNotBefore") - Environment.TickCount64 is > 55_000 and <= 60_000,
              "a compaction that gave back 64 MiB or more: the next one 60 s later at the earliest");
        Check(LastHeld() is >= 0 and < 10_000, "the first compaction came from a hitch, not from the 10 s wait");
        steps.Add(new { freeBeforeMiB = free0 / MiB, freeAfterMiB = free1 / MiB, committedBeforeMiB = committedBefore / MiB, committedAfterMiB = committedAfter / MiB });

        // New free space right after: nothing within the interval (the rest and the rule's own 60 s).
        LoadingBurst(2, 420 * MiB);
        LastFrame(400);
        for (int i = 0; i < 6; i++) { EmbeddedHeapCompaction.OnDevicePoll(); Thread.Sleep(20); }
        Check(Compactions == 1 && Reclaimable() >= EmbeddedHeapCompaction.StallReclaimableBytes, "new free space within the minute: no second compaction");

        // A rest still running (the 5 min after a compaction that gave little back) outlasts the rule's own 60 s.
        Set("_deviceNotBefore", Environment.TickCount64 + 200_000);
        Set("_deviceChecked", 0L);
        Set("_lastCompaction", Environment.TickCount64 - 61_000);
        LastFrame(400);
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 1 && Get("_deviceChecked") == 0, "a rest still running, 61 s after the last compaction: no compaction, the device not even read");

        // The rest over, the last compaction 61 s old, no hitch: after 10 s of the rule holding, the next poll compacts.
        Set("_deviceNotBefore", 0L);
        Set("_deviceChecked", 0L);
        Set("_lastCompaction", Environment.TickCount64 - 61_000);
        Frame();
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 1 && Get("_deviceHeldSince") != 0, "the rule holds again, frames presented: it waits for a hitch");
        Set("_deviceHeldSince", Environment.TickCount64 - 10_001);
        Frame();
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 2 && EmbeddedHeapCompaction.DeviceCompactions == 2, "10 s without a hitch: the compaction at the next poll");
        Check(LastHeld() >= 10_000, "the line says how long the rule held");

        // No new garbage: the heap has nothing to give; the rule itself refuses (under 128 MiB free).
        Set("_deviceNotBefore", 0L);
        Set("_deviceChecked", 0L);
        Set("_lastCompaction", Environment.TickCount64 - 61_000);
        LastFrame(400);
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 2, "nothing to give back: the rule refuses");

        // The session's eighth, then no more.
        Set("_deviceCompactions", EmbeddedHeapCompaction.DevicePressureMaxPerSession);
        LoadingBurst(3, 420 * MiB);
        Set("_deviceChecked", 0L);
        LastFrame(400);
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 2 && Get("_deviceChecked") == 0, "eight compactions in the session: no more, the device not even read");

        // Another session (another first frame): its own count.
        Session(ageMs: 30_000 + 7, gapMs: 400);
        Set("_lastCompaction", Environment.TickCount64 - 61_000);
        EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 3 && EmbeddedHeapCompaction.DeviceCompactions == 1, "another session starts its own count and compacts");

        // After the session's end: nothing.
        EmbeddedHeapCompaction.OnSessionEnd();
        LoadingBurst(4, 420 * MiB);
        Set("_lastCompaction", Environment.TickCount64 - 61_000);
        for (int i = 0; i < 4; i++) EmbeddedHeapCompaction.OnDevicePoll();
        Check(Compactions == 3, "after the session's end: no compaction");

        // The stall rule is untouched: at 2 GiB of headroom a 900 ms gap compacts nothing (the situation of IPA 892).
        Session(ageMs: 30_000 + 11, gapMs: 900);
        Set("_deviceCompactions", EmbeddedHeapCompaction.DevicePressureMaxPerSession);
        Set("_deviceSession", Get("_firstPresent"));
        Set("_lastCompaction", Environment.TickCount64 - 61_000);
        EmbeddedHeapCompaction.OnPoll();
        Check(Compactions == 3, "OnPoll alone at 2 GiB of headroom: nothing, as in the IPA 892 sessions");

        return new { checks, failed = Failed, steps };
    }

    static int Main(string[] arguments)
    {
        object result = arguments.Length > 0 && arguments[0] == "live" ? LiveRun() : Policy();
        Console.WriteLine(JsonSerializer.Serialize(result));
        return Failed.Count == 0 ? 0 : 1;
    }
}
