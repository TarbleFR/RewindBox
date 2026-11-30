// The prepared SynchronizationManager (Ryujinx.Graphics.Gpu assembly): what the host's waiters and the guest's see of the
// increments GpuContext holds for a read-back (adapt_readback_fence_queue). Internal members by reflection.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Reflection;
using System.Threading;
using Ryujinx.Graphics.Gpu.Synchronization;

static class ManagerProbe
{
    const BindingFlags Any = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance;
    public static int Checks;
    public static readonly List<string> Failed = new();

    static void Check(bool ok, string message)
    {
        Checks++;
        if (!ok) Failed.Add(message);
    }

    public static void Run()
    {
        var manager = new SynchronizationManager();
        MethodInfo hold = typeof(SynchronizationManager).GetMethod("HoldSyncpointIncrement", Any);
        MethodInfo publish = typeof(SynchronizationManager).GetMethod("IncrementHeldSyncpoint", Any);
        void Hold(uint id) => hold.Invoke(manager, new object[] { id });
        uint Publish(uint id) => (uint)publish.Invoke(manager, new object[] { id });
        const uint Id = 7;
        var seen = new List<string>();

        manager.RegisterCallbackOnSyncpoint(Id, 1, _ => seen.Add("guest1"));
        Check(manager.RegisterHostCallbackOnSyncpoint(Id, 1, _ => seen.Add("host1")) != null, "a host callback below its threshold is registered");
        manager.RegisterHostCallbackOnSyncpoint(Id, 2, _ => seen.Add("host2"));
        SyncpointWaiterHandle cancelled = manager.RegisterHostCallbackOnSyncpoint(Id, 2, _ => seen.Add("cancelled"));
        manager.UnregisterCallback(Id, cancelled);
        manager.RegisterHostCallbackOnSyncpoint(8, 1, _ => seen.Add("other-syncpoint"));
        Hold(Id);
        Check(seen.SequenceEqual(new[] { "host1" }) && manager.GetSyncpointValue(Id) == 0,
              "held: the host's callback only; the value the guest reads is unchanged");
        Check(manager.RegisterHostCallbackOnSyncpoint(Id, 1, _ => seen.Add("host1-late")) == null && seen.Last() == "host1-late",
              "a host callback registered after the hold is called at once");
        int guestCalls = 0;
        manager.RegisterCallbackOnSyncpoint(Id, 1, _ => guestCalls++);
        Check(guestCalls == 0, "a guest callback registered after the hold waits");
        Check(manager.WaitOnSyncpoint(Id, 1, TimeSpan.FromMilliseconds(20)), "a guest wait on a held increment times out");
        Check(!manager.WaitOnSyncpointForHost(Id, 1, TimeSpan.FromMilliseconds(20)), "the host's wait is satisfied by it");
        var watch = Stopwatch.StartNew();
        Check(manager.WaitOnSyncpointForHost(Id, 2, TimeSpan.FromMilliseconds(30)) && watch.ElapsedMilliseconds >= 25,
              "the host's wait beyond the held increments times out");
        Check(Publish(Id) == 1 && manager.GetSyncpointValue(Id) == 1, "published: the value moves");
        Check(seen.Contains("guest1") && guestCalls == 1 && seen.Count(name => name == "host1") == 1, "the guest's callbacks now; the host's not again");
        Check(!seen.Contains("host2"), "publishing a held increment reaches no further host threshold");
        manager.IncrementSyncpoint(Id);
        Check(seen.Contains("host2") && !seen.Contains("cancelled") && manager.GetSyncpointValue(Id) == 2,
              "a plain increment reaches host callbacks too; an unregistered one never; a timed-out host wait left none behind");
        Check(!seen.Contains("other-syncpoint"), "another syncpoint's host callback is untouched");
        Hold(Id);
        Hold(Id);
        int host4 = 0, host5 = 0;
        manager.RegisterHostCallbackOnSyncpoint(Id, 4, _ => host4++);
        manager.RegisterHostCallbackOnSyncpoint(Id, 5, _ => host5++);
        Check(host4 == 1 && host5 == 0, "two held on a value of 2: threshold 4 reached, 5 not");
        Publish(Id);
        Publish(Id);
        Check(host5 == 0 && manager.GetSyncpointValue(Id) == 4, "publishing held increments reaches no new host threshold");
        manager.IncrementSyncpoint(Id);
        Check(host5 == 1 && manager.GetSyncpointValue(Id) == 5, "the next plain increment does");

        // A host wait released from another thread by a hold (the compositor acquiring while the GPU thread queues).
        bool timedOut = true;
        var waiter = new Thread(() => timedOut = manager.WaitOnSyncpointForHost(Id, 6, TimeSpan.FromSeconds(5)));
        waiter.Start();
        Thread.Sleep(20);
        Hold(Id);
        Check(waiter.Join(2000) && !timedOut, "a blocked host wait ends when the increment is held");
        Publish(Id);
        Check(manager.GetSyncpointValue(Id) == 6, "and the guest sees it once published");
        // No lost wake-up: a host callback registered while another thread increments the syncpoint is called by that
        // increment or at its registration, never left for a later increment (the compositor's frame fence).
        const uint Race = 9;
        int lost = 0;
        for (int round = 0; round < 50_000; round++)
        {
            uint threshold = manager.GetSyncpointValue(Race) + 1;
            int called = 0;
            using var go = new ManualResetEventSlim();
            var incrementer = new Thread(() => { go.Wait(); manager.IncrementSyncpoint(Race); });
            incrementer.Start();
            go.Set();
            manager.RegisterHostCallbackOnSyncpoint(Race, threshold, _ => Interlocked.Increment(ref called));
            incrementer.Join();
            if (Volatile.Read(ref called) != 1) lost++;
        }
        Check(lost == 0, "no host callback lost to a concurrent increment (" + lost + " of 50 000)");
        int held = ((int[])typeof(SynchronizationManager).GetField("_heldIncrements", Any).GetValue(manager))[Id];
        int waiting = (int)typeof(SynchronizationManager).GetField("_hostWaiterCount", Any).GetValue(manager);
        Check(held == 0 && waiting == 1, "nothing left held; only the other syncpoint's host callback still waits");
    }
}
