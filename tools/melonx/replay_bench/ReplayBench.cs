// Deterministic replay bench of MeloNX's PipelineVariantJournal (tools/melonx/replay_bench.py builds and runs it).
//
// The journal is the production class of the tree under test (Ryujinx.Graphics.Vulkan, reached by reflection: it is
// internal). Everything around it is a discrete-event model in virtual time, the same for every tree: the render thread
// meets recorded states in this session's order, one background compile worker (QoS factor) and one demand thread take
// the scheduler's queues in the production order (demanded, then prebuild/high with its 4:1 fairness, then low),
// Metal libraries are compiled once per program and library key, and a pipeline state is compiled per state. The
// journal's thread-pool work (its file appends, and the Pump a tree may queue) runs on a single pool thread that the
// bench lets drain after every call, so a run is a pure function of its arguments (the driver checks it).
// Figures are those of the model, not of an iPhone: they rank two journals under the same workload.
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

public class TargetProxy : DispatchProxy
{
    public Func<object, Task<long>> OnSchedule;

    protected override object Invoke(MethodInfo targetMethod, object[] args) => OnSchedule(args[0]);
}

public static class ReplayBench
{
    // ---- workload ------------------------------------------------------------------------------------------------
    sealed class Program
    {
        public int Index;
        public ulong Hash;
        public double RecordedStart;   // ms, first met in the recorded sessions
        public double SessionStart;    // ms, first drawn this session (NaN: not visited)
        public bool[] Libraries = new bool[8]; // library keys compiled this session (0-3 vertex, 4-7 fragment)
        public bool WarmupDone;
        public Item Warmup;
        public object Target;           // the ITarget proxy offered for it
    }

    sealed class Variant
    {
        public Program Program;
        public byte[] Bytes;
        public ulong Id;
        public double SessionUse = double.NaN; // ms, first draw this session
        public int Vertex, Fragment;    // library keys
        public double StateMs, VertexMs, FragmentMs;
        public bool Recorded = true;
        public object Record;           // the journal's Record once scheduled
        public bool Created;            // a pipeline exists (late creation or replay)
        public bool ByReplay, UsedReplay;
        public double ReplayMs;
        public Item Queued;             // its replay in the scheduler queues
    }

    enum Kind { Replay, ComputeWarmup, GraphicsWarmup }
    enum Lane { Demand, High, Prebuild, Low }

    sealed class Item
    {
        public Kind Kind;
        public Variant Variant;
        public Program Program;
        public double ComputeMs;
        public Lane Lane;
        public bool Started, Done;
        public double DoneAt, CostMs, StartedAt;
        public double Work, UpdatedAt; // contention > 0: own work left (ms at full speed) as of UpdatedAt
        public int Worker = -1;
        public LinkedListNode<Item> Node;
        public TaskCompletionSource<long> Source;
    }

    // ---- reflection --------------------------------------------------------------------------------------------
    static Type _journalType, _recordType, _targetType, _stateType;
    static object _journal;
    static MethodInfo _offer, _pump, _completed, _noteLate, _noteReplayUsed, _summary;

    static object Field(object o, string name) => o.GetType().GetField(name, BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic).GetValue(o);
    static void SetField(object o, string name, object v) => o.GetType().GetField(name, BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic).SetValue(o, v);
    static long JournalLong(string name) { var f = _journalType.GetField(name, BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic); return f == null ? -1 : Convert.ToInt64(f.GetValue(_journal)); }

    static ulong Fnv(ReadOnlySpan<byte> data)
    {
        ulong hash = 0xCBF29CE484222325UL;
        foreach (byte b in data) hash = (hash ^ b) * 0x100000001B3UL;
        return hash;
    }

    static uint Checksum(ReadOnlySpan<byte> data) { ulong h = Fnv(data); return (uint)h ^ (uint)(h >> 32); }

    static byte[] Line(ulong program, ulong id, uint lastSession, ushort sessions, uint firstSeen, uint cost, byte[] variant)
    {
        // The layout of PipelineVariantJournal.Encode (kind 1), checked against the tree by its own Load.
        int body = 1 + 8 + 8 + 4 + 2 + 4 + 4 + 2 + variant.Length;
        byte[] line = new byte[2 + body + 4];
        var s = line.AsSpan(2, body);
        BitConverter.TryWriteBytes(line.AsSpan(0, 2), (ushort)body);
        s[0] = 1;
        BitConverter.TryWriteBytes(s.Slice(1, 8), program);
        BitConverter.TryWriteBytes(s.Slice(9, 8), id);
        BitConverter.TryWriteBytes(s.Slice(17, 4), lastSession);
        BitConverter.TryWriteBytes(s.Slice(21, 2), sessions);
        BitConverter.TryWriteBytes(s.Slice(23, 4), firstSeen);
        BitConverter.TryWriteBytes(s.Slice(27, 4), cost);
        BitConverter.TryWriteBytes(s.Slice(31, 2), (ushort)variant.Length);
        variant.CopyTo(s[33..]);
        BitConverter.TryWriteBytes(line.AsSpan(2 + body, 4), Checksum(s));
        return line;
    }

    // Lets the single pool thread finish what the last journal call queued (appends, a queued Pump): a sentinel queued
    // after them runs once they are done (one pool thread, global FIFO queue).
    static readonly ManualResetEventSlim _sentinel = new();
    static void Drain()
    {
        _sentinel.Reset();
        ThreadPool.UnsafeQueueUserWorkItem(_ => _sentinel.Set(), null);
        _sentinel.Wait();
        lock (_scheduleLock) { }
    }

    // ---- model state --------------------------------------------------------------------------------------------
    static readonly object _scheduleLock = new();
    static double _now;
    static readonly LinkedList<Item> _demandQ = new(), _highQ = new(), _prebuildQ = new(), _lowQ = new();
    static int _highSincePrebuild;
    // The tree's own scheduler rule, read from its constants: WorkerQueue.PrebuildBurst (adapt_replay_budget_accounting) when
    // present, the low priority queue's turn after that many prebuild jobs in a row; absent, 0 (no such turn).
    static int _prebuildBurst, _prebuildSinceLow;
    static bool _demandWaiting = true;
    static Item _demandItem;
    static double _demandFree;
    static Item[] _workerItems = new Item[1];
    static double[] _workerFrees = new double[1];
    static double _bg;
    // Model-only options (no production counterpart unless a tree implements it): activeHigh routes a replay whose
    // record is Active (adapt_replay_active_programs) to the high priority queue; workers is the background worker count;
    // boost lets a draw waiting for a compile a background worker runs finish it at the demand thread's speed.
    static bool _activeHigh, _boost;
    static int _workerCount = 1;
    // Model-only, a second background worker (workers=2) and what it costs the others:
    // contention=c: n compiles running at once (background workers and the demand thread) each progress at 1 / (1 + c(n - 1))
    //   of their speed (the cores and the Metal compiler service they share); 0: independent (as before).
    // second=busy: a worker after the first takes a job only while the first is busy (it never takes work the first would
    //   take at once); yield: also only while no demanded compile runs or waits (it never slows an awaited compile by
    //   starting beside it); always (default): as any worker. secondUntil=s: it takes no job after s seconds (a suspension).
    //   backlog=H/L: it starts taking jobs once H or more wait in the high, prebuild and low queues and stops once L or
    //   fewer do (load admission with hysteresis; H alone: L = H - 1).
    // sigma=k: the spread of the states' and libraries' compile costs (log-normal sigma) times k (1: the IPA 854 lot).
    static double _contention, _secondUntilMs = double.PositiveInfinity;
    static bool _secondWhenBusy, _secondYields, _backlogOn;
    static int _backlogHigh, _backlogLow = -1;
    static double _bothBusyMs, _lastConcurrencyAt; static int _peakRunning;
    static double _readyAt;
    static readonly Dictionary<object, Variant> _byRecord = new(ReferenceEqualityComparer.Instance);
    static Dictionary<ulong, Variant> _byId;
    static readonly List<Item> _replays = new();
    static double _replayBusyMs, _computeBusyMs, _warmupBusyMs, _demandBusyMs;
    static int _warmupJoins; static double _warmupJoinMs;

    // Host time of the journal's own code per call, the model's callbacks (Schedule) excluded: the journal holds its lock
    // for most of it (Offer sorts the ready list, Pump removes its first entry, a first draw's Activate scans it). Host
    // microseconds of this machine, single-threaded: an order of magnitude for the iPhone's, not a measurement of it.
    static readonly Dictionary<string, List<double>> _hostUs = new();
    static long _modelTicks;
    static ulong _scheduleDigest = 14695981039346656037UL;

    // A call during which the host collected garbage is counted apart (gcCalls), its time left out of the figures: the
    // bench's own allocations trigger those collections. So are the first WarmupCalls calls of each method: they run its
    // paths' callees for the first time (JIT; the journal's own methods are compiled before the run), slow on the host
    // only (the iPhone's build is AOT): calls 1, 2, 4 and 7 of NoteLate took 0.4 to 2.2 ms, none after.
    static readonly Dictionary<string, int> _gcCalls = new(), _warmupCalls = new();
    const int WarmupCalls = 8;

    static object Call(string name, MethodInfo method, object[] args)
    {
        int collections = GC.CollectionCount(0);
        long model = _modelTicks, start = System.Diagnostics.Stopwatch.GetTimestamp();
        object result = method.Invoke(_journal, args);
        long ticks = System.Diagnostics.Stopwatch.GetTimestamp() - start - (_modelTicks - model);
        if (GC.CollectionCount(0) != collections)
        {
            _gcCalls[name] = _gcCalls.GetValueOrDefault(name) + 1;
            return result;
        }
        if (_warmupCalls.GetValueOrDefault(name) < WarmupCalls)
        {
            _warmupCalls[name] = _warmupCalls.GetValueOrDefault(name) + 1;
            return result;
        }
        if (!_hostUs.TryGetValue(name, out List<double> list)) _hostUs[name] = list = new List<double>();
        list.Add(ticks * 1e6 / System.Diagnostics.Stopwatch.Frequency);
        return result;
    }

    static Dictionary<string, object> HostUs()
    {
        var report = new Dictionary<string, object>();
        foreach ((string name, List<double> list) in _hostUs.OrderBy(p => p.Key))
        {
            list.Sort();
            double Q(double q) => list[Math.Min(list.Count - 1, (int)Math.Ceiling(q * list.Count) - 1)];
            report[name] = new Dictionary<string, object>
            {
                ["calls"] = list.Count, ["gcCalls"] = _gcCalls.GetValueOrDefault(name), ["warmupCalls"] = _warmupCalls.GetValueOrDefault(name),
                ["totalMs"] = Math.Round(list.Sum() / 1000, 2), ["p50"] = Math.Round(Q(0.5), 2), ["p95"] = Math.Round(Q(0.95), 2),
                ["p99"] = Math.Round(Q(0.99), 2), ["max"] = Math.Round(list[^1], 2),
            };
        }
        return report;
    }

    static Task<long> Schedule(object record)
    {
        long start = System.Diagnostics.Stopwatch.GetTimestamp();
        try { return ScheduleModel(record); }
        finally { _modelTicks += System.Diagnostics.Stopwatch.GetTimestamp() - start; }
    }

    static Task<long> ScheduleModel(object record)
    {
        lock (_scheduleLock)
        {
            ulong id = (ulong)Field(record, "Id");
            if (!_byId.TryGetValue(id, out Variant v) || v.Created || v.Queued != null)
            {
                return null; // present, or already queued: ShaderCollection returns null
            }
            v.Record = record;
            _byRecord[record] = v;
            _scheduleDigest = (_scheduleDigest ^ id) * 1099511628211UL; // the order the journal schedules its states in
            bool high = _activeHigh && record.GetType().GetField("Active") is FieldInfo active && (bool)active.GetValue(record);
            var item = new Item { Kind = Kind.Replay, Variant = v, Program = v.Program, Lane = high ? Lane.High : Lane.Prebuild, Source = new() };
            v.Queued = item;
            item.Node = high ? _highQ.AddLast(item) : _prebuildQ.AddLast(item);
            _replays.Add(item);
            return item.Source.Task; // never completed: the bench calls Completed itself, in virtual time
        }
    }

    // The production BackgroundCompilationScheduler.WorkerQueue.TryTake order.
    static Item TryTake(bool demandOnly)
    {
        LinkedListNode<Item> node = demandOnly || !_demandWaiting ? _demandQ.First : _demandQ.First?.Next;
        if (node == null && !demandOnly)
        {
            node = _prebuildQ.First != null && (_highQ.First == null || _highSincePrebuild >= 4)
                ? _prebuildQ.First
                : _highQ.First ?? _prebuildQ.First ?? _lowQ.First;
            if (_prebuildBurst > 0 && node != null && node.List == _prebuildQ && _lowQ.First != null && _prebuildSinceLow >= _prebuildBurst)
                node = _lowQ.First;
        }
        if (demandOnly) _demandWaiting = node == null;
        if (node == null) return null;
        if (node.List == _prebuildQ) { _highSincePrebuild = 0; _prebuildSinceLow = Math.Min(Math.Max(1, _prebuildBurst), _prebuildSinceLow + 1); }
        else if (node.List == _lowQ) _prebuildSinceLow = 0;
        else if (node.List == _highQ && _prebuildQ.First != null) _highSincePrebuild = Math.Min(4, _highSincePrebuild + 1);
        node.List.Remove(node);
        node.Value.Node = null;
        return node.Value;
    }

    static double LibraryCost(Program p, int key, double ms)
    {
        if (p.Libraries[key]) return 0;
        p.Libraries[key] = true;
        return ms;
    }

    // Own time of a compile started now on a thread with the given factor (libraries become compiled at its start:
    // a second compile of the same library meanwhile is not modelled).
    static double CostOf(Item item, double factor)
    {
        switch (item.Kind)
        {
            case Kind.ComputeWarmup:
                return item.ComputeMs * factor / _bg; // ComputeMs is the worker's own time
            case Kind.GraphicsWarmup:
            {
                Program p = item.Program;
                double ms = LibraryCost(p, 0, 45) + LibraryCost(p, 4, 55) + 10;
                return ms * factor;
            }
            default:
            {
                Variant v = item.Variant;
                double ms = LibraryCost(v.Program, v.Vertex, v.VertexMs) + LibraryCost(v.Program, 4 + v.Fragment, v.FragmentMs) + v.StateMs;
                return ms * factor;
            }
        }
    }

    static void StartThreads()
    {
        if (_demandItem == null && _demandFree <= _now)
        {
            Item item = TryTake(true);
            if (item != null) Start(item, demand: true);
        }
        for (int w = 0; w < _workerItems.Length; w++)
        {
            if (_workerItems[w] == null && _workerFrees[w] <= _now)
            {
                if (w > 0 && _backlogHigh > 0)
                {
                    int waiting = _highQ.Count + _prebuildQ.Count + _lowQ.Count;
                    _backlogOn = waiting >= _backlogHigh || (_backlogOn && waiting > _backlogLow);
                    if (!_backlogOn) continue;
                }
                if (w > 0 && (_now >= _secondUntilMs || (_secondWhenBusy && _workerItems[0] == null) ||
                    (_secondYields && (_demandItem != null || _demandQ.First != null)))) continue;
                Item item = TryTake(false);
                if (item != null) Start(item, demand: false, w);
            }
        }
    }

    static void Start(Item item, bool demand, int worker = -1)
    {
        item.Started = true;
        item.StartedAt = _now;
        item.Worker = demand ? -1 : worker;
        if (item.Kind == Kind.Replay && item.Variant.Created)
        {
            // A draw created it while this waited: the replay returns at once (compileMs = -2).
            item.DoneAt = _now;
            Finish(item, -2);
            return;
        }
        double cost = CostOf(item, demand ? 1 : _bg);
        NoteConcurrency();
        item.CostMs = cost;
        item.DoneAt = _now + cost;
        if (_contention > 0) { Advance(); item.Work = cost; item.UpdatedAt = _now; }
        if (demand) { _demandItem = item; _demandFree = item.DoneAt; if (_contention == 0) _demandBusyMs += cost; }
        else
        {
            _workerItems[worker] = item; _workerFrees[worker] = item.DoneAt;
            if (_contention == 0) { if (item.Kind == Kind.Replay) _replayBusyMs += cost; else if (item.Kind == Kind.ComputeWarmup) _computeBusyMs += cost; else _warmupBusyMs += cost; }
        }
        if (_contention > 0) Reschedule();
        _peakRunning = Math.Max(_peakRunning, Running().Count());
    }

    static IEnumerable<Item> Running()
    {
        foreach (Item w in _workerItems) if (w != null) yield return w;
        if (_demandItem != null) yield return _demandItem;
    }

    // Time with two background workers or more running (workers=2).
    static void NoteConcurrency()
    {
        if (_workerItems.Count(w => w != null) >= 2) _bothBusyMs += _now - _lastConcurrencyAt;
        _lastConcurrencyAt = _now;
    }

    // contention > 0: the running compiles' work done since their last update, at the rate their number gave.
    static void Advance()
    {
        int n = Running().Count();
        double rate = 1 / (1 + _contention * Math.Max(0, n - 1));
        foreach (Item item in Running())
        {
            item.Work = Math.Max(0, item.Work - (_now - item.UpdatedAt) * rate);
            item.UpdatedAt = _now;
        }
    }

    // contention > 0: completion times at the rate the current number of running compiles gives.
    static void Reschedule()
    {
        int n = Running().Count();
        double rate = 1 / (1 + _contention * Math.Max(0, n - 1));
        foreach (Item item in Running())
        {
            item.DoneAt = _now + item.Work / rate;
            item.CostMs = item.DoneAt - item.StartedAt;
            if (item == _demandItem) _demandFree = item.DoneAt;
            else _workerFrees[item.Worker] = item.DoneAt;
        }
    }

    static void Finish(Item item, long compileMs)
    {
        item.Done = true;
        NoteConcurrency();
        if (_contention > 0 && item.Started)
        {
            Advance();
            double elapsed = _now - item.StartedAt;
            if (item == _demandItem) _demandBusyMs += elapsed;
            else if (item.Kind == Kind.Replay) _replayBusyMs += elapsed; else if (item.Kind == Kind.ComputeWarmup) _computeBusyMs += elapsed; else _warmupBusyMs += elapsed;
        }
        for (int w = 0; w < _workerItems.Length; w++) if (_workerItems[w] == item) _workerItems[w] = null;
        if (_demandItem == item) _demandItem = null;
        if (_contention > 0) Reschedule();
        if (item.Kind == Kind.GraphicsWarmup) { item.Program.WarmupDone = true; return; }
        if (item.Kind != Kind.Replay) return;
        Variant v = item.Variant;
        v.Queued = null;
        if (compileMs >= 0) { v.Created = true; v.ByReplay = true; v.ReplayMs = compileMs; }
        Call("Completed", _completed, new object[] { v.Record, Task.FromResult(compileMs), Environment.TickCount64 });
        Drain();
    }

    // Model-only (boost=1): the waited compile a background worker runs finishes its remaining work at the demand thread's
    // speed (a QoS override of that worker for the wait, assumed to reach the Metal compiler service fully).
    static void Boost(Item item)
    {
        if (!_boost || item.Worker < 0 || item.Done) return;
        double remaining = (item.DoneAt - _now) / _bg;
        item.DoneAt = _now + remaining;
        item.CostMs = item.DoneAt - item.StartedAt;
        _workerFrees[item.Worker] = item.DoneAt;
    }

    static double NextThreadEvent()
    {
        double t = double.PositiveInfinity;
        foreach (Item w in _workerItems) if (w != null) t = Math.Min(t, w.DoneAt);
        if (_demandItem != null) t = Math.Min(t, _demandItem.DoneAt);
        return t;
    }

    // Advances the compile threads to `until` (completions in time order).
    static void RunThreadsUntil(double until)
    {
        while (true)
        {
            StartThreads();
            double t = NextThreadEvent();
            if (t > until) { _now = Math.Max(_now, until); StartThreads(); return; }
            _now = t;
            Item done = _demandItem != null && _demandItem.DoneAt == t ? _demandItem : _workerItems.First(w => w != null && w.DoneAt == t);
            Finish(done, (long)Math.Round(done.CostMs));
        }
    }

    // mode=queue-order: the tree's own BackgroundCompilationScheduler.WorkerQueue (one background worker and its demand
    // thread) runs a first job that holds the worker while ten prebuild jobs (P) and three low priority jobs (L) are queued,
    // then releases it; prints the order the worker took them in. The production TryTake, not the model's copy of it.
    static int QueueOrder(Assembly vulkan)
    {
        const BindingFlags all = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
        Type type = vulkan.GetType("Ryujinx.Graphics.Vulkan.BackgroundCompilationScheduler", true).GetNestedType("WorkerQueue", all);
        object queue = NewQueue(type, 1, false);
        MethodInfo schedule = type.GetMethod("Schedule", all);
        var order = new List<string>();
        using var started = new ManualResetEventSlim(false);
        using var release = new ManualResetEventSlim(false);
        Task Queue(string label, bool high, bool prebuild, Action<int> action = null) => (Task)schedule.Invoke(queue,
            new object[] { action ?? (_ => { lock (order) order.Add(label); }), high, false, null, prebuild, false });
        var tasks = new List<Task> { Queue("H", true, false, _ => { started.Set(); release.Wait(); lock (order) order.Add("H"); }) };
        started.Wait();
        for (int i = 1; i <= 10; i++) tasks.Add(Queue("P" + i, false, true));
        for (int i = 1; i <= 3; i++) tasks.Add(Queue("L" + i, false, false));
        release.Set();
        bool done = Task.WaitAll(tasks.ToArray(), 60_000);
        ((IDisposable)queue).Dispose();
        Console.WriteLine(JsonSerializer.Serialize(new Dictionary<string, object> { ["order"] = string.Join(",", order), ["completed"] = done }));
        return done ? 0 : 1;
    }

    // A WorkerQueue(name, workerCount[, adaptive]) of the tree (adapt_adaptive_compile_worker adds the last parameter).
    static object NewQueue(Type type, int workers, bool adaptive)
    {
        const BindingFlags all = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
        ConstructorInfo ctor = type.GetConstructors(all).Single();
        object[] values = ctor.GetParameters().Select((p, i) => i == 0 ? "bench" : i == 1 ? workers : i == 2 ? (object)adaptive : p.DefaultValue).ToArray();
        if (adaptive && values.Length < 3) throw new InvalidOperationException("this tree has no adaptive worker");
        return ctor.Invoke(values);
    }

    // mode=adaptive-worker: the tree's AdaptiveCompileWorker and WorkerQueue (adapt_adaptive_compile_worker) in real
    // threads, its signals and clock replaced: who runs which job while the first worker, the demand thread or the
    // admission hold it back, how its suspensions and resumptions follow the thermal state and the memory headroom, and
    // that a parked worker stops with the queue. Prints the observations; tools' callers judge them.
    static int AdaptiveStart(Type policy) => (int)policy.GetField("StartBacklog", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public).GetValue(null);
    static int AdaptiveStop(Type policy) => (int)policy.GetField("StopBacklog", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public).GetValue(null);

    static int AdaptiveWorker(Assembly vulkan)
    {
        const BindingFlags all = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
        Type scheduler = vulkan.GetType("Ryujinx.Graphics.Vulkan.BackgroundCompilationScheduler", true);
        Type type = scheduler.GetNestedType("WorkerQueue", all);
        Type policy = vulkan.GetType("Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker", true);
        PropertyInfo enabled = policy.GetProperty("Enabled", all), available = policy.GetProperty("AvailableBytes", all);
        FieldInfo thermalField = policy.GetField("ThermalState", all), clockField = policy.GetField("Clock", all);
        MethodInfo summary = policy.GetMethod("Summary", all);
        var report = new Dictionary<string, object>();
        int Count() => (int)scheduler.GetProperty("PipelineWorkerCount", all).GetValue(null);
        int baseCount = Math.Max(1, Math.Min(2, Environment.ProcessorCount / 4));
        enabled.SetValue(null, false);
        report["workersOff"] = Count();
        enabled.SetValue(null, true);
        report["workersOn"] = Count();
        report["defaultWorkers"] = baseCount;
        enabled.SetValue(null, false);

        int thermal = 0; ulong memory = 0; long clock = 1_000_000;
        thermalField.SetValue(null, (Func<int>)(() => Volatile.Read(ref thermal)));
        available.SetValue(null, (Func<ulong>)(() => Volatile.Read(ref memory)));
        clockField.SetValue(null, (Func<long>)(() => Interlocked.Read(ref clock)));
        MethodInfo schedule = type.GetMethod("Schedule", all);
        object queue = NewQueue(type, 2, true);
        var runs = new System.Collections.Concurrent.ConcurrentQueue<(string Label, int Worker)>();
        Task Queue(string label, bool high, bool demanded, bool prebuild, ManualResetEventSlim hold = null, ManualResetEventSlim started = null) =>
            (Task)schedule.Invoke(queue, new object[] { (Action<int>)(worker => { started?.Set(); hold?.Wait(); runs.Enqueue((label, worker)); }),
                high, demanded, null, prebuild, false });
        string Ran(string prefix) => string.Join(",", runs.Where(r => r.Label.StartsWith(prefix)).Select(r => r.Label + "@" + r.Worker));
        bool WaitAll(IEnumerable<Task> tasks, int ms) => Task.WaitAll(tasks.ToArray(), ms);

        // While the first worker holds a job, `count` prebuild jobs are queued: until `release`, the adaptive worker (index
        // 1) runs those the rules let it take, and the first worker runs the rest once released. `between` runs while
        // the first worker is held, before the wait for the adaptive worker's share.
        int start = AdaptiveStart(policy), stop = AdaptiveStop(policy);
        string Held(string prefix, int count, Action between = null, int expectAdaptive = -1, Action before = null)
        {
            var hold = new ManualResetEventSlim(false); var started = new ManualResetEventSlim(false);
            Task first = Queue("H" + prefix, true, false, false, hold, started);
            started.Wait(10_000);
            before?.Invoke();
            var tasks = Enumerable.Range(1, count).Select(i => Queue(prefix + i, false, false, true)).ToList();
            between?.Invoke();
            var watch = System.Diagnostics.Stopwatch.StartNew();
            while (expectAdaptive > 0 && runs.Count(r => r.Label.StartsWith(prefix)) < expectAdaptive && watch.ElapsedMilliseconds < 10_000) Thread.Sleep(10);
            Thread.Sleep(200);
            string share = Ran(prefix);
            hold.Set(); first.Wait(10_000);
            report[prefix + "Done"] = WaitAll(tasks, 10_000);
            report[prefix + "All"] = Ran(prefix);
            return share;
        }
        report["startBacklog"] = start; report["stopBacklog"] = stop;

        // 1. Admitted: ten jobs wait (StartBacklog 8) with the first worker held: the adaptive worker runs them until
        // StopBacklog are left; a backlog below StartBacklog it leaves to the first worker.
        report["heldFirst"] = Held("A", 10, expectAdaptive: 10 - stop);
        report["heldFirstSmall"] = Held("S", start - 1);

        // 2. The first worker free: one job at a time, each taken by it (index 0). The next is queued once the first worker
        // is waiting again (a job's task completes just before its worker marks itself free).
        for (int i = 1; i <= 5; i++) { Queue("B" + i, false, false, true).Wait(10_000); Thread.Sleep(50); }
        report["freeFirst"] = Ran("B");

        // 3. A demanded compile running on the demand thread (index 2): the adaptive worker starts nothing beside it, and
        // goes on once it ends.
        var holdDemand = new ManualResetEventSlim(false); var demandStarted = new ManualResetEventSlim(false);
        Task d = null;
        report["afterDemandEnds"] = Held("C", 10, before: () =>
        {
            d = Queue("D1", true, true, false, holdDemand, demandStarted);
            demandStarted.Wait(10_000);
        }, between: () =>
        {
            Thread.Sleep(1500);
            report["whileDemandRuns"] = Ran("C");
            holdDemand.Set(); d.Wait(10_000);
        }, expectAdaptive: 10 - stop);
        report["demandRanOn"] = Ran("D");

        // 4. Thermal state serious: suspended; fair again: resumed only after ResumeAfterMs (60 s of the clock).
        long recheck = Convert.ToInt64(policy.GetField("RecheckMs", all).GetValue(null)), resume = (long)policy.GetField("ResumeAfterMs", all).GetValue(null);
        Volatile.Write(ref thermal, 2); Interlocked.Add(ref clock, recheck);
        report["afterResume"] = Held("T", 10, between: () =>
        {
            Thread.Sleep(2500);
            report["whileSerious"] = Ran("T");
            Volatile.Write(ref thermal, 1); Interlocked.Add(ref clock, recheck);
            Thread.Sleep(2500);
            report["fairBeforeResume"] = Ran("T");
            Interlocked.Add(ref clock, resume);
        }, expectAdaptive: 10 - stop);

        // 5. Memory headroom: 512 MiB suspends; 1.2 GiB (between the bounds) does not resume; 2 GiB does after the dwell.
        Volatile.Write(ref memory, 512UL << 20); Interlocked.Add(ref clock, recheck);
        report["roomy"] = Held("M", 10, between: () =>
        {
            Thread.Sleep(2500);
            report["whileShort"] = Ran("M");
            Volatile.Write(ref memory, 1200UL << 20); Interlocked.Add(ref clock, recheck + resume);
            Thread.Sleep(2500);
            report["betweenBounds"] = Ran("M");
            Volatile.Write(ref memory, 2048UL << 20); Interlocked.Add(ref clock, recheck);
            Thread.Sleep(1500);
            report["roomyBeforeDwell"] = Ran("M");
            Interlocked.Add(ref clock, resume);
        }, expectAdaptive: 10 - stop);
        report["summary"] = (string)summary.Invoke(null, null);

        // 6. Parked (thermal state critical), then the queue stops: Dispose joins every thread.
        Volatile.Write(ref thermal, 3); Interlocked.Add(ref clock, recheck);
        Queue("E1", false, false, true).Wait(10_000);
        Thread.Sleep(1500);
        var watch = System.Diagnostics.Stopwatch.StartNew();
        ((IDisposable)queue).Dispose();
        report["disposeMs"] = watch.ElapsedMilliseconds;
        report["summaryAfter"] = (string)summary.Invoke(null, null);
        Console.WriteLine(JsonSerializer.Serialize(report));
        return 0;
    }

    public static int Main(string[] args)
    {
        var a = args.Select(x => x.Split('=', 2)).ToDictionary(x => x[0], x => x[1]);
        string dll = a["vulkan"];
        if (a.GetValueOrDefault("mode") == "queue-order")
        {
            return QueueOrder(Assembly.LoadFrom(dll));
        }
        if (a.GetValueOrDefault("mode") == "adaptive-worker")
        {
            return AdaptiveWorker(Assembly.LoadFrom(dll));
        }
        int seed = int.Parse(a["seed"]);
        _bg = double.Parse(a.GetValueOrDefault("bg", "2"), System.Globalization.CultureInfo.InvariantCulture);
        _readyAt = double.Parse(a.GetValueOrDefault("ready", "0"), System.Globalization.CultureInfo.InvariantCulture) * 1000;
        double sessionMs = double.Parse(a.GetValueOrDefault("session", "235"), System.Globalization.CultureInfo.InvariantCulture) * 1000;
        double horizonMs = double.Parse(a.GetValueOrDefault("horizon", "900"), System.Globalization.CultureInfo.InvariantCulture) * 1000;
        double visit = double.Parse(a.GetValueOrDefault("visit", "0.6"), System.Globalization.CultureInfo.InvariantCulture);
        double use = double.Parse(a.GetValueOrDefault("use", "0.75"), System.Globalization.CultureInfo.InvariantCulture);
        double spreadMs = double.Parse(a.GetValueOrDefault("spread", "8"), System.Globalization.CultureInfo.InvariantCulture) * 1000;
        double driftMs = double.Parse(a.GetValueOrDefault("drift", "20"), System.Globalization.CultureInfo.InvariantCulture) * 1000;
        int programs = int.Parse(a.GetValueOrDefault("programs", "735"));
        int states = int.Parse(a.GetValueOrDefault("states", "3235"));
        int computes = int.Parse(a.GetValueOrDefault("computes", "570"));
        int newStates = int.Parse(a.GetValueOrDefault("new", "16"));
        // Boot: gameplay draws start after it; the launch programs (menus, the saved game's area) are met in the first
        // 30 s of every recorded session and again in this one; compute warm-ups cost cmed ms (median) on the worker.
        double bootMs = double.Parse(a.GetValueOrDefault("boot", "40"), System.Globalization.CultureInfo.InvariantCulture) * 1000;
        int launch = int.Parse(a.GetValueOrDefault("launch", "40"));
        double cmed = double.Parse(a.GetValueOrDefault("cmed", "111"), System.Globalization.CultureInfo.InvariantCulture);
        // warmups=done: the cached graphics programs' own warm-up state is built while the disk cache loads (IPA 854: 2
        // joins of another queued compile, 2436 ms); queued: low priority from t = 0, joined by the program's first draw.
        bool warmupsQueued = a.GetValueOrDefault("warmups", "done") == "queued";

        double corr = double.Parse(a.GetValueOrDefault("corr", "1"), System.Globalization.CultureInfo.InvariantCulture);
        _activeHigh = a.GetValueOrDefault("activeHigh", "0") == "1";
        _boost = a.GetValueOrDefault("boost", "0") == "1";
        _workerCount = int.Parse(a.GetValueOrDefault("workers", "1"));
        _contention = double.Parse(a.GetValueOrDefault("contention", "0"), System.Globalization.CultureInfo.InvariantCulture);
        _secondWhenBusy = a.GetValueOrDefault("second", "always") is "busy" or "yield";
        _secondYields = a.GetValueOrDefault("second", "always") == "yield";
        if (a.TryGetValue("backlog", out string backlog))
        {
            string[] bounds = backlog.Split('/');
            _backlogHigh = int.Parse(bounds[0]);
            _backlogLow = bounds.Length > 1 ? int.Parse(bounds[1]) : _backlogHigh - 1;
        }
        if (a.TryGetValue("secondUntil", out string until)) _secondUntilMs = double.Parse(until, System.Globalization.CultureInfo.InvariantCulture) * 1000;
        double sigmaScale = double.Parse(a.GetValueOrDefault("sigma", "1"), System.Globalization.CultureInfo.InvariantCulture);
        if (_contention > 0 && _boost) { Console.Error.WriteLine("boost=1 is not modelled with contention"); return 2; }
        _workerItems = new Item[_workerCount];
        _workerFrees = new double[_workerCount];
        if (Environment.ProcessorCount != 1 || !ThreadPool.SetMinThreads(1, 1) || !ThreadPool.SetMaxThreads(1, 1))
        {
            Console.Error.WriteLine("run with DOTNET_PROCESSOR_COUNT=1 (one pool thread)");
            return 2;
        }

        Assembly vulkan = Assembly.LoadFrom(dll);
        _journalType = vulkan.GetType("Ryujinx.Graphics.Vulkan.PipelineVariantJournal", true);
        _recordType = _journalType.GetNestedType("Record", BindingFlags.NonPublic | BindingFlags.Public);
        _targetType = _journalType.GetNestedType("ITarget", BindingFlags.NonPublic | BindingFlags.Public);
        _stateType = _journalType.GetNestedType("State", BindingFlags.NonPublic | BindingFlags.Public);
        const BindingFlags all = BindingFlags.Instance | BindingFlags.Static | BindingFlags.Public | BindingFlags.NonPublic;
        _offer = _journalType.GetMethod("Offer", all);
        _pump = _journalType.GetMethod("Pump", all);
        _completed = _journalType.GetMethod("Completed", all);
        _noteLate = _journalType.GetMethod("NoteLate", all);
        _noteReplayUsed = _journalType.GetMethod("NoteReplayUsed", all);
        _summary = _journalType.GetMethod("Summary", all);
        // The journal's methods are compiled before the run, so its host times hold no JIT (the iPhone's build is AOT).
        foreach (Type type in new[] { _journalType }.Concat(_journalType.GetNestedTypes(all)))
            foreach (MethodInfo method in type.GetMethods(all | BindingFlags.DeclaredOnly))
                if (!method.IsAbstract && !method.ContainsGenericParameters)
                    System.Runtime.CompilerServices.RuntimeHelpers.PrepareMethod(method.MethodHandle);
        Type queue = vulkan.GetType("Ryujinx.Graphics.Vulkan.BackgroundCompilationScheduler", true)
            .GetNestedType("WorkerQueue", BindingFlags.NonPublic | BindingFlags.Public);
        _prebuildBurst = queue?.GetField("PrebuildBurst", BindingFlags.Static | BindingFlags.NonPublic | BindingFlags.Public) is FieldInfo burst
            ? (int)burst.GetValue(null) : 0;
        Type policy = vulkan.GetType("Ryujinx.Graphics.Vulkan.EncodingPolicy", true);
        policy.GetProperty("IncrementalArrayDescriptors").SetValue(null, true); // Hogwarts Legacy's policy
        ulong schema = (ulong)_journalType.GetProperty("Schema", all).GetValue(null);
        uint magic = (uint)_journalType.GetField("Magic", all).GetValue(null);
        uint version = (uint)_journalType.GetField("Version", all).GetValue(null);

        // ---- the recorded journal and this session's draws, from the seed ---------------------------------------
        var random = new Random(seed);
        double Exp(double mean) => -mean * Math.Log(1 - random.NextDouble());
        double LogNormal(double median, double sigma)
        {
            double u1 = 1 - random.NextDouble(), u2 = random.NextDouble();
            return median * Math.Exp(sigma * Math.Sqrt(-2 * Math.Log(u1)) * Math.Cos(2 * Math.PI * u2));
        }
        var progs = new List<Program>();
        var vars = new List<Variant>();
        int[] counts = new int[programs];
        for (int i = 0; i < programs; i++) counts[i] = 1;
        for (int left = states - programs; left > 0; left--)
        {
            // Preferential attachment: a few programs with many states, most with one or two (mean states/programs).
            int pick = random.NextDouble() < 0.5 ? random.Next(programs) : PickWeighted(counts, random);
            counts[pick]++;
        }
        for (int i = 0; i < programs; i++)
        {
            bool launchProgram = i < launch;
            var p = new Program { Index = i, Hash = 0x9E3779B97F4A7C15UL * (ulong)(i + 1),
                RecordedStart = launchProgram ? random.NextDouble() * 30_000 : bootMs + random.NextDouble() * horizonMs };
            double sessionStart = launchProgram ? p.RecordedStart * (0.8 + 0.4 * random.NextDouble()) + bootMs * 0.5
                : p.RecordedStart + (random.NextDouble() * 2 - 1) * driftMs;
            double visitProbability = launchProgram ? 0.95 : visit;
            p.SessionStart = random.NextDouble() < visitProbability && sessionStart >= 0 && sessionStart < sessionMs ? sessionStart : double.NaN;
            progs.Add(p);
            int vertexKeys = 1 + (random.NextDouble() < 0.25 ? 1 : 0);
            int fragmentKeys = 1 + random.Next(3);
            for (int j = 0; j < counts[i]; j++)
            {
                var v = new Variant { Program = p, Bytes = new byte[24] };
                BitConverter.TryWriteBytes(v.Bytes.AsSpan(0, 8), p.Hash);
                BitConverter.TryWriteBytes(v.Bytes.AsSpan(8, 4), j);
                BitConverter.TryWriteBytes(v.Bytes.AsSpan(12, 4), seed);
                v.Id = Fnv(v.Bytes);
                v.Vertex = random.Next(vertexKeys);
                v.Fragment = random.Next(fragmentKeys);
                v.VertexMs = Math.Min(4400, LogNormal(40, 0.85 * sigmaScale));
                v.FragmentMs = Math.Min(4400, LogNormal(50, 0.85 * sigmaScale));
                v.StateMs = Math.Min(400, LogNormal(10, 0.8 * sigmaScale));
                if (!double.IsNaN(p.SessionStart) && random.NextDouble() < use)
                {
                    double t = p.SessionStart + Exp(spreadMs);
                    if (t < sessionMs) v.SessionUse = t;
                }
                vars.Add(v);
            }
        }
        // States no earlier session met (created late as new).
        for (int k = 0; k < newStates; k++)
        {
            Program p = progs[random.Next(programs)];
            var v = new Variant { Program = p, Bytes = new byte[24], Recorded = false };
            BitConverter.TryWriteBytes(v.Bytes.AsSpan(0, 8), p.Hash);
            BitConverter.TryWriteBytes(v.Bytes.AsSpan(8, 4), 100000 + k);
            BitConverter.TryWriteBytes(v.Bytes.AsSpan(12, 4), seed);
            v.Id = Fnv(v.Bytes);
            v.VertexMs = LogNormal(40, 0.85 * sigmaScale); v.FragmentMs = LogNormal(50, 0.85 * sigmaScale); v.StateMs = LogNormal(10, 0.8 * sigmaScale);
            v.Vertex = 0; v.Fragment = random.Next(3);
            v.SessionUse = bootMs + random.NextDouble() * (sessionMs - bootMs);
            vars.Add(v);
        }
        _byId = vars.ToDictionary(v => v.Id);

        string dir = Path.Combine(Path.GetTempPath(), $"replay-bench-{Environment.ProcessId}-{seed}");
        Directory.CreateDirectory(dir);
        string path = Path.Combine(dir, "pipeline-bench.variants");
        using (var file = File.Create(path))
        {
            Span<byte> header = stackalloc byte[16];
            BitConverter.TryWriteBytes(header[..4], magic);
            BitConverter.TryWriteBytes(header.Slice(4, 4), version);
            BitConverter.TryWriteBytes(header.Slice(8, 8), schema);
            file.Write(header);
            foreach (Variant v in vars.Where(v => v.Recorded))
            {
                Program p = v.Program;
                uint first = (uint)Math.Max(0, p.RecordedStart + Exp(spreadMs));
                // corr 1: states met early in a session were met in more of the last 8 sessions; 0: unrelated.
                double early = Math.Exp(-p.RecordedStart / (horizonMs / 3));
                double share = corr * early * (0.5 + 0.5 * random.NextDouble()) + (1 - corr) * random.NextDouble();
                ushort sessions = (ushort)Math.Clamp(1 + (int)(7 * share + 0.5), 1, 8);
                uint lastSession = (uint)(8 - random.Next(sessions));
                uint cost = (uint)Math.Min(4000, LogNormal(30, 1.1));
                file.Write(Line(p.Hash, v.Id, lastSession, sessions, first, cost, v.Bytes));
            }
        }

        // ---- the run ---------------------------------------------------------------------------------------------
        Func<int> devicePercent = () => 40;
        Func<bool> primaryReady = () => _now >= _readyAt;
        _journal = Activator.CreateInstance(_journalType, all, null, new object[] { path, schema, devicePercent, false, primaryReady }, null);
        Drain();

        foreach (Program p in progs)
        {
            object proxy = DispatchProxy.Create(_targetType, typeof(TargetProxy));
            ((TargetProxy)proxy).OnSchedule = Schedule;
            p.Target = proxy;
        }
        // Cached compute programs: one warm-up each, high priority; cached graphics programs: their warm-up, low priority.
        for (int c = 0; c < computes; c++)
        {
            var item = new Item { Kind = Kind.ComputeWarmup, ComputeMs = Math.Min(4400, LogNormal(cmed, 0.9)), Lane = Lane.High };
            item.Node = _highQ.AddLast(item);
        }
        foreach (Program p in progs)
        {
            var item = new Item { Kind = Kind.GraphicsWarmup, Program = p, Lane = Lane.Low };
            p.Warmup = item;
            if (warmupsQueued)
            {
                item.Node = _lowQ.AddLast(item);
            }
            else
            {
                CostOf(item, 1); // its libraries are compiled
                item.Started = item.Done = true;
                p.WarmupDone = true;
            }
        }
        _now = 0;
        foreach (Program p in progs)
        {
            Call("Offer", _offer, new object[] { p.Hash, p.Target });
            Drain();
        }
        bool pumpedAtReady = _readyAt <= 0;

        var draws = new List<(double T, Variant V, Program P)>();
        foreach (Program p in progs) if (!double.IsNaN(p.SessionStart)) draws.Add((p.SessionStart, null, p));
        foreach (Variant v in vars) if (!double.IsNaN(v.SessionUse)) draws.Add((Math.Max(v.SessionUse, v.Program.SessionStart is double s && !double.IsNaN(s) ? s : 0), v, v.Program));
        draws.Sort((x, y) => x.T != y.T ? x.T.CompareTo(y.T) : (x.V == null ? 0 : 1).CompareTo(y.V == null ? 0 : 1));

        double renderFree = 0, stallMs = 0, lateMs = 0, joinMs = 0;
        int stalls33 = 0, stalls100 = 0, readyUsed = 0;
        var stallList = new List<double>();
        foreach (var draw in draws)
        {
            double t = Math.Max(draw.T, renderFree);
            if (!pumpedAtReady && t >= _readyAt)
            {
                RunThreadsUntil(_readyAt);
                pumpedAtReady = true;
                Call("Pump", _pump, null); // PipelineCacheManager.PublishPrimaryCacheReady
                Drain();
            }
            RunThreadsUntil(t);
            double stall = 0;
            if (draw.V == null)
            {
                // The program's first draw needs its warm-up state: joined (demanded) when not built yet.
                Item w = draw.P.Warmup;
                if (!w.Done)
                {
                    if (!w.Started) { w.Node.List.Remove(w.Node); w.Node = null; w.Lane = Lane.Demand; w.Node = _demandQ.AddFirst(w); }
                    while (!w.Done) { StartThreads(); RunThreadsUntil(NextThreadEvent()); }
                    stall = w.DoneAt - t;
                    _warmupJoins++; _warmupJoinMs += stall;
                }
            }
            else
            {
                Variant v = draw.V;
                if (v.Created)
                {
                    if (v.ByReplay && !v.UsedReplay)
                    {
                        v.UsedReplay = true; readyUsed++;
                        Call("NoteReplayUsed", _noteReplayUsed, new[] { v.Record });
                        Drain();
                    }
                }
                else if (v.Queued != null)
                {
                    // The draw joins the queued replay (demanded, ahead of other demanded work) and waits for it.
                    Item item = v.Queued;
                    if (!item.Started) { item.Node.List.Remove(item.Node); item.Lane = Lane.Demand; item.Node = _demandQ.AddFirst(item); }
                    else Boost(item);
                    while (!item.Done) { StartThreads(); RunThreadsUntil(NextThreadEvent()); }
                    stall = item.DoneAt - t;
                    joinMs += stall;
                    v.UsedReplay = true;
                    Call("NoteLate", _noteLate, new object[] { v.Program.Hash, v.Bytes, (long)Math.Round(stall), true, true, false, false });
                    Drain();
                }
                else
                {
                    // Created on the render thread at its own QoS.
                    double cost = LibraryCost(v.Program, v.Vertex, v.VertexMs) + LibraryCost(v.Program, 4 + v.Fragment, v.FragmentMs) + v.StateMs;
                    v.Created = true;
                    stall = cost;
                    lateMs += cost;
                    Call("NoteLate", _noteLate, new object[] { v.Program.Hash, v.Bytes, (long)Math.Round(cost), false, false, false, false });
                    Drain();
                }
            }
            if (stall > 0)
            {
                stallMs += stall; stallList.Add(stall);
                if (stall > 33.3) stalls33++;
                if (stall > 100) stalls100++;
            }
            renderFree = t + stall;
        }
        RunThreadsUntil(sessionMs);

        double replayUnusedMs = 0, replayUsedMs = 0; int replayUnused = 0;
        foreach (Variant v in vars)
        {
            if (!v.ByReplay) continue;
            if (v.UsedReplay) replayUsedMs += v.ReplayMs; else { replayUnused++; replayUnusedMs += v.ReplayMs; }
        }
        // Conservation: every planned state is built, refused, temporarily failed, cancelled, skipped, in flight or still
        // planned (none lost, none counted twice), and no state was scheduled twice.
        string text = (string)_summary.Invoke(_journal, new object[] { "bench" });
        var match = System.Text.RegularExpressions.Regex.Match(text, @"in flight (\d+), still planned (\d+) of (\d+)");
        long inFlight = long.Parse(match.Groups[1].Value), stillPlanned = long.Parse(match.Groups[2].Value), planned = long.Parse(match.Groups[3].Value);
        long accounted = JournalLong("Replayed") + JournalLong("ReplayFailed") + JournalLong("ReplayTemporary") +
            JournalLong("ReplayCancelled") + JournalLong("ReplaySkipped") + inFlight + stillPlanned;
        bool conserved = accounted == planned && _replays.Select(r => r.Variant.Id).Distinct().Count() == _replays.Count;
        stallList.Sort();
        double P(double q) => stallList.Count == 0 ? 0 : stallList[Math.Min(stallList.Count - 1, (int)Math.Ceiling(q * stallList.Count) - 1)];
        var result = new Dictionary<string, object>
        {
            ["seed"] = seed,
            ["replayed"] = JournalLong("Replayed"),
            ["replayMs"] = JournalLong("_replayMs"),
            ["skipped"] = JournalLong("ReplaySkipped"),
            ["readyBeforeUse"] = JournalLong("ReadyBeforeUse"),
            ["joinedReplay"] = JournalLong("JoinedReplay"),
            ["joinedReplayMs"] = JournalLong("JoinedReplayMs"),
            ["lateNew"] = JournalLong("LateNew"),
            ["latePlanned"] = JournalLong("LatePlanned"),
            ["lateMs"] = JournalLong("LateMs"),
            ["memoryHolds"] = JournalLong("MemoryHolds"),
            ["activePrograms"] = JournalLong("ActivePrograms"),
            ["creditedReplays"] = JournalLong("CreditedReplays"),
            ["prebuildBurst"] = _prebuildBurst,
            ["workers"] = _workerCount,
            ["bothBusyMs"] = Math.Round(_bothBusyMs),
            ["peakRunning"] = _peakRunning,
            ["compileBusyMs"] = Math.Round(_replayBusyMs + _computeBusyMs + _warmupBusyMs + _demandBusyMs),
            ["scheduleDigest"] = _scheduleDigest.ToString("x16"),
            ["renderStallMs"] = Math.Round(stallMs),
            ["renderStalls33"] = stalls33,
            ["renderStalls100"] = stalls100,
            ["stallP95"] = Math.Round(P(0.95), 1),
            ["warmupJoins"] = _warmupJoins,
            ["warmupJoinMs"] = Math.Round(_warmupJoinMs),
            ["replaysUnused"] = replayUnused,
            ["replayUnusedMs"] = Math.Round(replayUnusedMs),
            ["replayUsedMs"] = Math.Round(replayUsedMs),
            ["workerReplayMs"] = Math.Round(_replayBusyMs),
            ["workerComputeMs"] = Math.Round(_computeBusyMs),
            ["workerWarmupMs"] = Math.Round(_warmupBusyMs),
            ["demandMs"] = Math.Round(_demandBusyMs),
            ["drawsUsed"] = vars.Count(v => !double.IsNaN(v.SessionUse)),
            ["conserved"] = conserved,
            ["planned"] = planned,
            ["summary"] = text,
            ["hostUs"] = HostUs(),
        };
        Console.WriteLine(JsonSerializer.Serialize(result));
        try { Directory.Delete(dir, true); } catch { }
        Environment.Exit(0);
        return 0;
    }

    static int PickWeighted(int[] counts, Random random)
    {
        long total = 0;
        foreach (int c in counts) total += c;
        long r = (long)(random.NextDouble() * total);
        for (int i = 0; i < counts.Length; i++) { r -= counts[i]; if (r < 0) return i; }
        return counts.Length - 1;
    }
}
