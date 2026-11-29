    // Scenarios of adapt_readback_fence_queue: the Main of the queued syncpoint fixture's Program class, whose helpers
    // (Session, Report, Scenario, Check, InOrder) the test splices around it unchanged.
    static Session On(bool threaded = false)
    {
        GpuContext.QueueSyncpointsBehindReadBacks = true;
        GpuContext.PaceStrictHostSyncs = false;
        lock (Logger.Warning.Lines) Logger.Warning.Lines.Clear();
        return new Session(policy: true, threaded: threaded);
    }

    static void Pending(Session s, ulong sync) { lock (s.Context.Renderer.Unsignaled) s.Context.Renderer.Unsignaled.Add(sync); }
    static void Completed(Session s, ulong sync) { lock (s.Context.Renderer.Unsignaled) s.Context.Renderer.Unsignaled.Remove(sync); }

    // Processes the FIFO as the GPU thread does between GPFIFO entries, until an increment count or a time bound.
    static double ProcessUntil(Session s, int increments, int boundMs)
    {
        var watch = Stopwatch.StartNew();
        while (Count("inc:") < increments && watch.ElapsedMilliseconds < boundMs)
        {
            s.Context.ProcessQueuedSyncpoints();
            Thread.Sleep(1);
        }
        return watch.Elapsed.TotalMilliseconds;
    }

    static void Main(string[] args)
    {
        Scenario("off: the delivered increment, the host is not asked", () =>
        {
            GpuContext.QueueSyncpointsBehindReadBacks = false;
            using var s = new Session(policy: true);
            Pending(s, 40);
            s.Context.NoteBufferReadBack(40);
            s.Threed.Increment(1);
            Check(Increments().SequenceEqual(new uint[] { 1 }) && QueueLength(s.Context) == 0, "incremented at once");
            Check(s.Context.Renderer.Polls == 0, "no question to the host");
            Check(s.Context.HostSyncs.SequenceEqual(new[] { HostSyncFlags.StrictSyncpoint }), "the site's own strict sync");
            var a = s.Add(900);
            s.Threed.Increment(2);
            a.Complete();
            s.Context.ProcessQueuedSyncpoints();
            s.DisposeContext();
            Check(Logger.Info.Lines.Count(line => line.StartsWith("Queued syncpoints (Hogwarts policy): 1 queued", StringComparison.Ordinal)) == 1 &&
                  !Logger.Info.Lines.Any(line => line.Contains("read-back")), "off: the journal line is the delivered one");
        });

        Scenario("report queue off: the read-back is not noted either", () =>
        {
            GpuContext.QueueSyncpointsBehindReadBacks = true;
            using var s = new Session(policy: false);
            Pending(s, 40);
            s.Context.NoteBufferReadBack(40);
            s.Threed.Increment(1);
            Check(Increments().SequenceEqual(new uint[] { 1 }) && QueueLength(s.Context) == 0 && s.Context.Renderer.Polls == 0, "the delivered path");
        });

        foreach (bool threaded in new[] { false, true })
        {
            string mode = threaded ? " (threaded renderer)" : " (direct renderer)";

            Scenario("the increment after a read-back waits for it, without waiting" + mode, () =>
            {
                using var s = On(threaded);
                Pending(s, 40);
                s.Context.NoteBufferReadBack(40);
                s.Threed.Increment(2);
                Check(QueueLength(s.Context) == 1 && Count("inc:") == 0, "queued, not incremented");
                Check(s.Context.HostSyncs.Last() == (HostSyncFlags.StrictSyncpoint | HostSyncFlags.Force), "submitted at once (forced, strict)");
                Check(s.Context.HostSyncCallers.Last() == "QueueSyncpointBehindReports", "counted as a queued syncpoint's sync");
                for (int i = 0; i < 10; i++)
                {
                    s.Context.ProcessQueuedSyncpoints();
                    Thread.Sleep(1);
                }
                Check(Count("inc:") == 0, "not published while the host GPU holds the copy");
                Check(!s.Device.WaitForCommands() && s.Device._event.Timeouts.Last() == 1, "1 ms FIFO wait while it is queued");
                Check(s.Context.Renderer.Drains == 0, "no renderer barrier: the GPU thread never waits");
                Completed(s, 40);
                Thread.Sleep(1);
                s.Context.ProcessQueuedSyncpoints();
                Check(Increments().SequenceEqual(new uint[] { 2 }) && QueueLength(s.Context) == 0, "published once the read-back completed");
                Check(Counter(s.Context, "_syncpointsBehindReadBack") == 1 && Counter(s.Context, "_readBackSyncpointsCompleted") == 1 &&
                      Counter(s.Context, "_readBackSyncpointsByAge") == 0 && Counter(s.Context, "_syncpointsReady") == 1, "counted");
                double delay = Field<double>(s.Context, "_longestReadBackDelayMs");
                Check(delay >= 8 && delay < 50, "its delay is recorded (" + delay.ToString("F1") + " ms)");
                Check(s.Device.WaitForCommands() == false && s.Device._event.Timeouts.Last() == 8, "8 ms FIFO wait once empty");
            });

            Scenario("a read-back already completed changes nothing" + mode, () =>
            {
                using var s = On(threaded);
                s.Context.NoteBufferReadBack(41);
                s.Threed.Increment(3);
                Check(Increments().SequenceEqual(new uint[] { 3 }) && QueueLength(s.Context) == 0, "incremented at once");
                Check(s.Context.Renderer.Polls == 1 && s.Context.HostSyncs.SequenceEqual(new[] { HostSyncFlags.StrictSyncpoint }),
                      "asked once, the site's own strict sync");
                Check(Counter(s.Context, "_syncpointsBehindReadBack") == 0, "not counted");
            });

            Scenario("order: later increments stay behind, both increment sites" + mode, () =>
            {
                using var s = On(threaded);
                Pending(s, 42);
                s.Context.NoteBufferReadBack(42);
                s.Fifo.Increment(4);
                s.Threed.Increment(5);
                s.Fifo.Increment(6);
                Check(QueueLength(s.Context) == 3 && Count("inc:") == 0, "three queued in command order");
                s.Context.ProcessQueuedSyncpoints();
                Check(Count("inc:") == 0, "none overtakes the head");
                Completed(s, 42);
                Thread.Sleep(1);
                s.Context.ProcessQueuedSyncpoints();
                Check(Increments().SequenceEqual(new uint[] { 4, 5, 6 }), "published in command order");
                Check(Counter(s.Context, "_syncpointsBehindReadBack") == 1, "only the first increment after the read-back waits for it");
            });

            Scenario("reports and read-back: both before the increment" + mode, () =>
            {
                using var s = On(threaded);
                var a = s.Add(500);
                Pending(s, 43);
                s.Context.NoteBufferReadBack(43);
                s.Threed.Increment(7);
                Check(s.Context.HostSyncs.Count == 1 && s.Context.HostSyncs[0] == (HostSyncFlags.StrictSyncpoint | HostSyncFlags.Force),
                      "one forced submission for both");
                a.Complete();
                Thread.Sleep(1);
                s.Context.ProcessQueuedSyncpoints();
                Check(Count("inc:") == 0 && a.Publishes == 0, "reports complete, copy pending: not published");
                Completed(s, 43);
                Thread.Sleep(1);
                s.Context.ProcessQueuedSyncpoints();
                Check(InOrder("publish:500", "inc:7"), "report published before its increment");
                var b = s.Add(501);
                Pending(s, 44);
                s.Context.NoteBufferReadBack(44);
                s.Threed.Increment(8);
                Completed(s, 44);
                Thread.Sleep(1);
                s.Context.ProcessQueuedSyncpoints();
                Check(Count("inc:8") == 0, "copy complete, reports pending: not published");
                b.Complete();
                s.Context.ProcessQueuedSyncpoints();
                Check(InOrder("publish:501", "inc:8") && s.Leases == 0, "published once both are complete");
            });

            Scenario("a GPU-side syncpoint wait drains without waiting for the read-back" + mode, () =>
            {
                using var s = On(threaded);
                Pending(s, 45);
                s.Context.NoteBufferReadBack(45);
                s.Threed.Increment(20);
                int polls = s.Context.Renderer.Polls;
                s.Fifo.Wait(20, 0);
                Check(InOrder("inc:20", "wait:20") && QueueLength(s.Context) == 0, "published before the wait");
                Check(s.Context.Renderer.Polls == polls && s.Context.Renderer.Drains == 0, "neither asked nor waited for");
                Check(Counter(s.Context, "_readBackSyncpointsDrained") == 1 && Counter(s.Context, "_readBackSyncpointsByAge") == 0, "counted as drained");
            });
        }

        Scenario("age bound: published as before the adapter after 50 ms", () =>
        {
            using var s = On();
            Pending(s, 46);
            s.Context.NoteBufferReadBack(46);
            s.Threed.Increment(9);
            double waited = ProcessUntil(s, 1, 2000);
            Check(Increments().SequenceEqual(new uint[] { 9 }) && waited >= 45 && waited < 500, "published at the bound (" + waited.ToString("F0") + " ms)");
            Check(Counter(s.Context, "_readBackSyncpointsByAge") == 1 && Counter(s.Context, "_readBackSyncpointsCompleted") == 0, "counted by age");
            Check(Counter(s.Context, "_syncpointsReady") == 1 && Counter(s.Context, "_syncpointsByAge") == 0, "its reports were not late");
            Check(s.Context.Renderer.Drains == 0 && !Field<bool>(s.Context, "_readBackStoodDown"), "no barrier, no stand-down for one");
        });

        Scenario("the latest read-back before the increment is the one waited for", () =>
        {
            using var s = On();
            Pending(s, 50);
            Pending(s, 51);
            s.Context.NoteBufferReadBack(50);
            s.Context.NoteBufferReadBack(51);
            s.Threed.Increment(30);
            s.Threed.Increment(31);
            Completed(s, 50);
            Thread.Sleep(1);
            s.Context.ProcessQueuedSyncpoints();
            Check(Count("inc:") == 0, "the earlier sync alone does not publish");
            Completed(s, 51);
            Thread.Sleep(1);
            s.Context.ProcessQueuedSyncpoints();
            Check(Increments().SequenceEqual(new uint[] { 30, 31 }) && Counter(s.Context, "_syncpointsBehindReadBack") == 1, "published after the later one");
        });

        Scenario("the host is asked at most every 0.1 ms for the same sync", () =>
        {
            using var s = On();
            Pending(s, 52);
            s.Context.NoteBufferReadBack(52);
            s.Threed.Increment(32);
            int before = s.Context.Renderer.Polls, calls = 0;
            var watch = Stopwatch.StartNew();
            while (watch.Elapsed.TotalMilliseconds < 10)
            {
                s.Context.ProcessQueuedSyncpoints();
                calls++;
            }
            int polls = s.Context.Renderer.Polls - before;
            Check(calls >= 1000 && polls <= 10 / 0.1 + 2 && polls >= 2, calls + " passes, " + polls + " questions in 10 ms");
            Completed(s, 52);
            Thread.Sleep(1);
            s.Context.ProcessQueuedSyncpoints();
            Check(Increments().SequenceEqual(new uint[] { 32 }), "then published");
        });

        Scenario("submission: forced now, or within the report interval after a recent strict sync", () =>
        {
            using var s = On();
            GpuContext.PaceStrictHostSyncs = true;
            typeof(GpuContext).GetField("_lastStrictSubmission", BindingFlags.NonPublic | BindingFlags.Instance).SetValue(s.Context, Stopwatch.GetTimestamp());
            Pending(s, 60);
            s.Context.NoteBufferReadBack(60);
            s.Threed.Increment(40);
            Check(s.Context.HostSyncs.SequenceEqual(new[] { HostSyncFlags.Syncpoint | HostSyncFlags.Force }), "created on the open command buffer (a strict sync was just submitted)");
            s.Context.ProcessQueuedSyncpoints();
            Check(s.Context.HostSyncs.Count == 1, "not submitted again at once");
            Thread.Sleep(6);
            s.Context.ProcessQueuedSyncpoints();
            Check(s.Context.HostSyncs.Count >= 2 && s.Context.HostSyncs[1] == (HostSyncFlags.StrictSyncpoint | HostSyncFlags.Force),
                  "submitted (forced, strict) once the report interval has passed");
            GpuContext.PaceStrictHostSyncs = false;
            Completed(s, 60);
            Thread.Sleep(1);
            s.Context.ProcessQueuedSyncpoints();
            Check(Increments().SequenceEqual(new uint[] { 40 }), "then published");
        });

        Scenario("stand-down: 8 in a row by age turn the wait off for a while, a completed one resets the row", () =>
        {
            using var s = On();
            double standDownMs = GpuContext.ReadBackStandDownMs;
            Check(standDownMs == 30_000, "30 s in production");
            GpuContext.ReadBackStandDownMs = 150;
            for (uint i = 0; i < GpuContext.ReadBackStandDownAfter - 1; i++)
            {
                Pending(s, 100 + i);
                s.Context.NoteBufferReadBack(100 + i);
                s.Threed.Increment(i);
                ProcessUntil(s, (int)i + 1, 2000);
            }
            Check(Counter(s.Context, "_readBackSyncpointsByAge") == 7 && !Field<bool>(s.Context, "_readBackStoodDown"), "7 by age: still on");
            Pending(s, 200);
            s.Context.NoteBufferReadBack(200);
            s.Threed.Increment(50);
            Completed(s, 200);
            ProcessUntil(s, 8, 2000);
            Check(Counter(s.Context, "_readBackSyncpointsCompleted") == 1, "one completed in time");
            for (uint i = 0; i < GpuContext.ReadBackStandDownAfter; i++)
            {
                Check(!Field<bool>(s.Context, "_readBackStoodDown"), "on before the 8th in a row");
                Pending(s, 300 + i);
                s.Context.NoteBufferReadBack(300 + i);
                s.Threed.Increment(60 + i);
                ProcessUntil(s, 9 + (int)i, 2000);
            }
            Check(Field<bool>(s.Context, "_readBackStoodDown") && Count("inc:") == 16, "stood down after 8 in a row, every increment published");
            Check(Logger.Warning.Lines.Count(line => line.StartsWith("Syncpoints behind read-backs stood down", StringComparison.Ordinal)) == 1, "one journal line");
            int polls = s.Context.Renderer.Polls;
            Pending(s, 400);
            s.Context.NoteBufferReadBack(400);
            s.Threed.Increment(90);
            Check(Count("inc:90") == 1 && QueueLength(s.Context) == 0 && s.Context.Renderer.Polls == polls, "meanwhile: the delivered increment");
            Thread.Sleep(170);
            Pending(s, 401);
            s.Context.NoteBufferReadBack(401);
            s.Threed.Increment(91);
            Check(QueueLength(s.Context) == 1 && !Field<bool>(s.Context, "_readBackStoodDown"), "tried again once the stand-down has lasted");
            Completed(s, 401);
            ProcessUntil(s, 18, 2000);
            Check(Count("inc:91") == 1 && Counter(s.Context, "_readBackStandDowns") == 1 && Counter(s.Context, "_readBackSyncpointsCompleted") == 2,
                  "and it works again");
            GpuContext.ReadBackStandDownMs = standDownMs;
        });

        Scenario("disposal publishes what is left; the journal line names the read-backs before \"oldest\"", () =>
        {
            using var s = On();
            Pending(s, 70);
            s.Context.NoteBufferReadBack(70);
            s.Threed.Increment(80);
            Completed(s, 70);
            Thread.Sleep(2);
            s.Context.ProcessQueuedSyncpoints();
            Pending(s, 71);
            s.Context.NoteBufferReadBack(71);
            s.Threed.Increment(81);
            s.DisposeContext();
            Check(Increments().SequenceEqual(new uint[] { 80, 81 }), "the queued increment is released at disposal");
            string line = Logger.Info.Lines.Single(text => text.StartsWith("Queued syncpoints (Hogwarts policy): 2 queued", StringComparison.Ordinal));
            Check(line.Contains("deepest 1, behind a read-back 2 (published once it completed 1, mean ") &&
                  line.Contains(" ms; by age 0, drained 0; stood down 0), oldest ") && line.EndsWith(" ms", StringComparison.Ordinal), line);
        });

        Scenario("host waiters: the frame fence behind a read-back keeps its instant, the guest waits", () =>
        {
            using var s = On();
            Pending(s, 80);
            s.Context.NoteBufferReadBack(80);
            s.Threed.Increment(1);          // the read-back's fence
            s.Threed.Increment(2);          // a later increment of the frame (its presentation fence)
            var late = s.Add(700);
            s.Threed.Increment(3);          // behind reports that are not complete
            s.Threed.Increment(4);
            Check(InOrder("hold:1", "hold:2") && Count("hold:") == 2 && Count("inc:") == 0,
                  "at once, the host counts the increments the delivered queue would have published; the guest sees none");
            Check(s.Context.Synchronization.Held == 2, "two held");
            s.Context.ProcessQueuedSyncpoints();
            s.Context.ProcessQueuedSyncpoints();
            Check(Count("hold:") == 2 && Count("inc:") == 0, "counted once, whatever the passes");
            late.Complete();
            s.Context.ProcessQueuedSyncpoints();
            Check(InOrder("hold:1", "hold:2", "hold:3", "hold:4") && Count("inc:") == 0, "then those behind the completed reports, in order");
            Completed(s, 80);
            Thread.Sleep(1);
            s.Context.ProcessQueuedSyncpoints();
            Check(Increments().SequenceEqual(new uint[] { 1, 2, 3, 4 }) && Count("held-inc:") == 4 && s.Context.Synchronization.Held == 0,
                  "published in order as held increments: the host does not count them twice");
            Check(InOrder("publish:700", "inc:3"), "the report before its increment");
        });

        Scenario("host waiters: held increments leave by every way out of the FIFO", () =>
        {
            using var s = On();
            Pending(s, 81);
            s.Context.NoteBufferReadBack(81);
            s.Threed.Increment(5);
            s.Threed.Increment(6);
            s.Context.ProcessQueuedSyncpoints();
            Check(s.Context.Synchronization.Held == 2, "two held");
            s.Fifo.Wait(6, 0);
            Check(Count("held-inc:") == 2 && s.Context.Synchronization.Held == 0 && InOrder("inc:5", "inc:6", "wait:6"), "drained as held");
            Pending(s, 82);
            s.Context.NoteBufferReadBack(82);
            s.Threed.Increment(7);
            s.Add(701);
            s.Threed.Increment(8);          // behind reports that are not complete: not counted by the host
            s.Context.ProcessQueuedSyncpoints();
            Check(s.Context.Synchronization.Held == 1, "one held, one not");
            s.DisposeContext();
            Check(Count("held-inc:") == 3 && s.Context.Synchronization.Held == 0 && Increments().SequenceEqual(new uint[] { 5, 6, 7, 8 }),
                  "released at disposal: the held one as held, the other plainly");
            using var aged = On();
            Pending(aged, 83);
            aged.Context.NoteBufferReadBack(83);
            aged.Threed.Increment(9);
            ProcessUntil(aged, 1, 2000);
            Check(Count("held-inc:9") == 1 && aged.Context.Synchronization.Held == 0, "aged out as held");
        });

        Scenario("compositor: the blocks written into SurfaceFlinger ask as the host", () =>
        {
            using var s = On();
            var probe = new Ryujinx.HLE.HOS.Services.SurfaceFlinger.CompositorProbe(s.Context);
            var item = new Ryujinx.HLE.HOS.Services.SurfaceFlinger.BufferItem { Fence = Ryujinx.HLE.HOS.Services.SurfaceFlinger.AndroidFence.NoFence };
            item.Fence.AddFence(new Ryujinx.HLE.HOS.Services.Nv.Types.NvFence { Id = 12, Value = 345 });
            probe.PostFrameFence(item);
            Check(InOrder("host-callback:12:345", "frame-ready", "fifo-interrupt"), "the frame fence registers a host callback, which signals the frame");
            probe.Acquire(item);
            Check(Count("host-wait:12:345") == 1 && Count("wait:") == 0 && Count("guest-view-") == 0,
                  "the frame acquired at presentation waits on the host view; the guest's view is never asked");
            item.Fence.RegisterCallback(s.Context, _ => { });
            item.Fence.WaitForever(s.Context);
            Check(Count("guest-view-callback:12:345") == 1 && Count("guest-view-wait:12:345") == 1,
                  "AndroidFence itself is the upstream one (guest view): the compositor no longer goes through it");
            var invalid = new Ryujinx.HLE.HOS.Services.SurfaceFlinger.BufferItem { Fence = Ryujinx.HLE.HOS.Services.SurfaceFlinger.AndroidFence.NoFence };
            invalid.Fence.FenceCount = 1;
            FixtureTrace.Reset();
            probe.PostFrameFence(invalid);
            probe.Acquire(invalid);
            Check(InOrder("frame-ready", "fifo-interrupt") && Count("host-callback:") == 0 && Count("host-wait:") == 0,
                  "an invalid fence signals the frame at once and is not waited for, as AndroidFence does");
        });

        GpuContext.QueueSyncpointsBehindReadBacks = false;
        Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { checks, scenarios, passed = Passed, failed = Failed }));
        Environment.Exit(Failed.Count == 0 ? 0 : 1);
    }
