// The prepared demand-thread wait for a busy main pipeline cache lock (adapt_demand_main_lock_wait), from the built
// Ryujinx.Graphics.Vulkan assembly: PipelineCacheManager.MainLookupLockWait.Wait with a real System.Threading.Lock held
// by other threads, and the manager's glue (IsDemandCache, EnterMainLookupAfterBusy, ExitMainCreation) on an instance
// without a Vulkan device (its caches are plain handles; nothing here calls Vulkan).
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Threading;
using Silk.NET.Vulkan;

static class Program
{
    const BindingFlags Any = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.Instance;
    static int checks;
    static readonly List<string> Failed = new();

    static void Check(bool ok, string message)
    {
        checks++;
        if (!ok) Failed.Add(message);
    }

    static double Ms(long ticks) => ticks * 1000.0 / Stopwatch.Frequency;
    static long Ticks(double ms) => (long)(ms * Stopwatch.Frequency / 1000);

    static Type waitType, managerType, stateType;
    static MethodInfo wait;

    static long Counter(string name) => (long)waitType.GetField(name, Any).GetValue(null);

    // Holds `l` on another thread from now for `ms`, then releases it; returns once it holds it.
    static Thread Hold(Lock l, int ms, Action whileHeld = null)
    {
        var held = new ManualResetEventSlim();
        var thread = new Thread(() =>
        {
            l.Enter();
            held.Set();
            whileHeld?.Invoke();
            Thread.Sleep(ms);
            l.Exit();
        });
        thread.Start();
        held.Wait();
        return thread;
    }

    static int Wait(Lock l, Func<bool> stop, long bound, out long waited)
    {
        object[] args = { l, stop, bound, 0L };
        int outcome = (int)wait.Invoke(null, args);
        waited = (long)args[3];
        return outcome;
    }

    static object State(ulong handle)
    {
        return Activator.CreateInstance(stateType, Any, null,
            new object[] { new PipelineCache { Handle = handle }, null, "probe " + handle, 1L << 30, 0L, false }, null);
    }

    static void Main()
    {
        var assembly = typeof(Ryujinx.Graphics.Vulkan.VulkanRenderer).Assembly;
        managerType = assembly.GetType("Ryujinx.Graphics.Vulkan.PipelineCacheManager", true);
        waitType = managerType.GetNestedType("MainLookupLockWait", BindingFlags.NonPublic);
        stateType = managerType.GetNestedType("CacheState", BindingFlags.NonPublic);
        wait = waitType.GetMethod("Wait", Any);

        Check((int)waitType.GetField("BoundMs", Any).GetRawConstantValue() == 300, "the bound is 300 ms");
        Check((long)waitType.GetField("BoundTicks", Any).GetValue(null) == Stopwatch.Frequency * 300 / 1000, "the bound in ticks");

        // --- Wait, with a real Lock ---
        var l = new Lock();
        long waits = Counter("Waits");

        int outcome = Wait(l, () => false, Ticks(300), out long waited);
        Check(outcome == 1 && l.IsHeldByCurrentThread && Ms(waited) < 50, "a free lock is taken at once");
        l.Exit();

        Thread holder = Hold(l, 80);
        outcome = Wait(l, () => false, Ticks(300), out waited);
        Check(outcome == 1 && l.IsHeldByCurrentThread && Ms(waited) >= 60 && Ms(waited) < 300,
              $"a lock released after 80 ms is taken then ({Ms(waited):F1} ms)");
        l.Exit();
        holder.Join();

        holder = Hold(l, 600);
        outcome = Wait(l, () => false, Ticks(100), out waited);
        Check(outcome == -1 && !l.IsHeldByCurrentThread && Ms(waited) >= 95 && Ms(waited) < 300,
              $"a lock still held when the bound passes is not taken ({Ms(waited):F1} ms)");
        holder.Join();

        outcome = Wait(l, () => true, Ticks(300), out waited);
        Check(outcome == 0 && !l.IsHeldByCurrentThread && Ms(waited) < 20, "a holder already announced: no wait");

        int announced = 0;
        holder = Hold(l, 400, () => new Thread(() => { Thread.Sleep(50); Volatile.Write(ref announced, 1); }).Start());
        outcome = Wait(l, () => Volatile.Read(ref announced) != 0, Ticks(300), out waited);
        Check(outcome == 0 && !l.IsHeldByCurrentThread && Ms(waited) >= 40 && Ms(waited) < 250,
              $"a holder announced while waiting ends the wait ({Ms(waited):F1} ms)");
        holder.Join();

        Check(Counter("Waits") == waits + 5 && Counter("Entered") == 2 && Counter("Diverted") == 2 && Counter("TimedOut") == 1,
              "each outcome counted once");
        Check(Ms(Counter("LongestTicks")) >= 95, "the longest wait kept");
        string summary = (string)waitType.GetMethod("Summary", Any).Invoke(null, null);
        Check(summary.StartsWith("Main pipeline cache busy at a worker lookup's first try: ") &&
              summary.Contains("the demand thread waited 5 times") && summary.Contains("then main 2, a holder's side cache 2, still held after 300 ms 1") &&
              summary.EndsWith("(adapt_demand_main_lock_wait)"), "the summary line: " + summary);

        // --- The manager's glue, on an instance without a device ---
        object manager = RuntimeHelpers.GetUninitializedObject(managerType);
        void Set(string field, object value) => managerType.GetField(field, Any).SetValue(manager, value);
        object Get(string field) => managerType.GetField(field, Any).GetValue(manager);
        var main = new Lock();
        Array workers = Array.CreateInstance(stateType, 2);
        workers.SetValue(State(2), 0);
        workers.SetValue(State(3), 1);
        Set("_mainState", State(1));
        Set("_workerStates", workers);
        Set("_mainCacheLock", main);
        Set("_sideCacheLock", new Lock());
        Set("_sideCache", new PipelineCache { Handle = 9 });
        MethodInfo isDemand = managerType.GetMethod("IsDemandCache", Any);
        MethodInfo after = managerType.GetMethod("EnterMainLookupAfterBusy", Any);
        MethodInfo exit = managerType.GetMethod("ExitMainCreation", Any);
        bool Demand(ulong handle) => (bool)isDemand.Invoke(manager, new object[] { new PipelineCache { Handle = handle } });
        Check(Demand(3) && !Demand(2) && !Demand(1) && !Demand(0), "the demand cache is the last worker cache only");

        (bool entered, ulong target, long waitedTicks) After(bool demand)
        {
            object[] args = { main, demand, default(PipelineCache), 0L };
            bool result = (bool)after.Invoke(manager, args);
            return (result, ((PipelineCache)args[2]).Handle, (long)args[3]);
        }

        long busy = Counter("Busy");
        holder = Hold(main, 400);
        var r = After(false);
        Check(!r.entered && r.target == 0 && r.waitedTicks == 0 && !main.IsHeldByCurrentThread && Counter("Busy") == busy + 1,
              "a background worker is counted and never waits");
        holder.Join();

        holder = Hold(main, 60);
        r = After(true);
        Check(r.entered && r.target == 1 && main.IsHeldByCurrentThread && Ms(r.waitedTicks) >= 40,
              $"the demand thread waits for the creation in main, then holds main ({Ms(r.waitedTicks):F1} ms)");
        exit.Invoke(manager, new object[] { main, new PipelineCache { Handle = r.target } });
        Check(!main.IsHeldByCurrentThread, "ExitMainCreation releases main as before");
        holder.Join();

        holder = Hold(main, 400, () => Set("_mainCheckpointHolders", 1));
        r = After(true);
        Check(r.entered && r.target == 9 && !main.IsHeldByCurrentThread && Ms(r.waitedTicks) < 50,
              "an announced holder sends the lookup to the side cache, as EnterMainCreation does");
        exit.Invoke(manager, new object[] { main, new PipelineCache { Handle = r.target } });
        Check((int)Get("_sidePipelineCount") == 1, "the side cache's lock released by ExitMainCreation as before");
        holder.Join();
        Set("_mainCheckpointHolders", 0);

        holder = Hold(main, 700);
        r = After(true);
        Check(!r.entered && r.target == 0 && !main.IsHeldByCurrentThread && Ms(r.waitedTicks) >= 290 && Ms(r.waitedTicks) < 600,
              $"past 300 ms the demand thread compiles in its own cache, as before ({Ms(r.waitedTicks):F1} ms)");
        holder.Join();

        Set("_disposed", true);
        holder = Hold(main, 200);
        r = After(true);
        Check(!r.entered && r.waitedTicks == 0, "a disposed manager never waits");
        holder.Join();

        Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { checks, failed = Failed }));
        Environment.Exit(Failed.Count == 0 ? 0 : 1);
    }
}
