// The prepared GuestFlushWaits (adapt_guest_flush_wait_attribution), from the built Ryujinx.Graphics.Gpu assembly: what a
// buffer or texture wait is attributed to, the window line, its bounds, the per-thread access, exact counts under
// concurrency. Diagnostics only: nothing here waits for a GPU.
using System;
using System.Collections.Generic;
using System.Reflection;
using System.Threading;

static class Program
{
    const BindingFlags Any = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static;
    static int checks;
    static readonly List<string> Failed = new();

    static void Check(bool ok, string message)
    {
        checks++;
        if (!ok) Failed.Add(message);
    }

    static Type waits, rangeType;
    static MethodInfo noteBuffer, note, take, setAccess, clearAccess;
    static long now = 1_000_000;

    static Array Ranges(params (ulong Address, ulong Size, ulong Sync)[] ranges)
    {
        Array array = Array.CreateInstance(rangeType, ranges.Length + 2);
        for (int i = 0; i < ranges.Length; i++)
        {
            array.SetValue(Activator.CreateInstance(rangeType, BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance, null,
                new object[] { ranges[i].Address, ranges[i].Size, ranges[i].Sync, null }, null), i);
        }
        return array;
    }

    static void Buffer(Array ranges, int count, ulong currentSync, ulong address, ulong size, long ticks) =>
        noteBuffer.Invoke(null, new object[] { null, ranges, count, currentSync, address, size, ticks });

    static string Take()
    {
        now += System.Diagnostics.Stopwatch.Frequency * 5;
        return (string)take.Invoke(null, new object[] { now });
    }

    static long Ms(double ms) => (long)(ms * System.Diagnostics.Stopwatch.Frequency / 1000);

    static void Main()
    {
        var assembly = typeof(Ryujinx.Graphics.Gpu.GpuContext).Assembly;
        waits = assembly.GetType("Ryujinx.Graphics.Gpu.Memory.GuestFlushWaits", true);
        rangeType = assembly.GetType("Ryujinx.Graphics.Gpu.Memory.BufferModifiedRange", true);
        noteBuffer = waits.GetMethod("NoteBuffer", Any);
        note = waits.GetMethod("Note", Any);
        take = waits.GetMethod("TakeWindow", Any);
        setAccess = waits.GetMethod("SetAccess", Any);
        clearAccess = waits.GetMethod("ClearAccess", Any);
        int Const(string field) => (int)waits.GetField(field, Any).GetRawConstantValue();
        int Lines() => (int)waits.GetProperty("Lines", Any).GetValue(null);
        FieldInfo window = waits.GetField("WindowTicks", Any);
        Check((long)window.GetValue(null) == System.Diagnostics.Stopwatch.Frequency * 5, "a window is 5 s");
        window.SetValue(null, long.MaxValue); // windows are taken by hand below, then by a wait at the end

        Check(Const("MaxSignatures") == 64 && Const("LoggedSignatures") == 4 && Const("MaxLines") == 240, "bounds: 64 signatures, 4 shown, 240 lines");
        Check((long)waits.GetField("ImmediateTicks", Any).GetValue(null) == System.Diagnostics.Stopwatch.Frequency / 20_000,
              "a wait under 50 us is an already signalled sync");

        // The first call opens the first window; an empty window prints nothing.
        Check(Take() == null, "the first window opens");
        Check(Take() == null, "a window without a wait has no line");

        // An already signalled sync: counted, not attributed.
        Buffer(Ranges((0x1000, 16, 9)), 1, 10, 0x1000, 0x4000, 1);
        string line = Take();
        Check(line != null && line.Contains(": 1 waits ") && line.Contains("(already signalled 1;") && !line.Contains(" ["),
              "an immediate wait is counted, not attributed");

        // True sharing: the bytes accessed are the ones the GPU wrote; the newest waited range is one sync behind.
        setAccess.Invoke(null, new object[] { 0x10040UL, 16UL });
        Buffer(Ranges((0x10040, 16, 9), (0x10100, 32, 7), (0x10200, 64, 10)), 3, 10, 0x10000, 0x4000, Ms(4));
        clearAccess.Invoke(null, null);
        line = Take();
        Check(line != null && line.Contains("buffers sharing only a tracked page with the access 0 0.0 ms") &&
              line.Contains("syncs behind 1/2/3+ 1/0/0"), "a wait on the bytes accessed is not page sharing; one sync behind");
        Check(line.Contains(" buffer 0x10040 size 224: 1 waits 4.0 ms, longest 4.0 ms, syncs behind 1, page sharing 0") &&
              line.Contains("last access +0 16 B, waited +0 224 B"),
              "the ranges of the current sync are left out; the waited extent and the access are relative to the resource");

        // Page sharing: the access misses every range waited for (same tracked page).
        setAccess.Invoke(null, new object[] { 0x20000UL, 16UL });
        Buffer(Ranges((0x20400, 64, 8)), 1, 10, 0x20000, 0x4000, Ms(6));
        clearAccess.Invoke(null, null);
        line = Take();
        Check(line != null && line.Contains("buffers sharing only a tracked page with the access 1 6.0 ms") &&
              line.Contains("syncs behind 1/2/3+ 0/1/0") && line.Contains("page sharing 1; last access -1024 16 B, waited +0 64 B"),
              "a wait whose ranges miss the access is page sharing; two syncs behind; offsets signed");

        // Without a recorded access the range asked for is the access (it covers the page: never page sharing).
        Buffer(Ranges((0x30400, 64, 5)), 1, 10, 0x30000, 0x4000, Ms(2));
        line = Take();
        Check(line != null && line.Contains("sharing only a tracked page with the access 0 ") && line.Contains("syncs behind 1/2/3+ 0/0/1"),
              "no recorded access: the range asked for; five syncs behind count as 3+");

        // The heaviest four signatures, by total time, in order.
        for (int i = 0; i < 6; i++)
        {
            Buffer(Ranges(((ulong)(0x40000 + i * 0x10000), 16, 9)), 1, 10, (ulong)(0x40000 + i * 0x10000), 16, Ms(1 + i));
        }
        line = Take();
        int a = line.IndexOf("buffer 0x90000"), b = line.IndexOf("buffer 0x80000"), c = line.IndexOf("buffer 0x70000"), d = line.IndexOf("buffer 0x60000");
        Check(a > 0 && a < b && b < c && c < d && !line.Contains("buffer 0x50000") && !line.Contains("buffer 0x40000"),
              "the four heaviest signatures, heaviest first");

        // The table holds 64 signatures a window; the rest is "other".
        for (int i = 0; i < 70; i++)
        {
            Buffer(Ranges(((ulong)(0x100000 + i * 0x1000), 16, 9)), 1, 10, (ulong)(0x100000 + i * 0x1000), 16, Ms(1));
        }
        line = Take();
        Check(line.Contains(": 70 waits ") && line.Contains("; other 6 6.0 ms)"), "past 64 signatures the waits count as other");

        // One signature per resource and thread.
        var first = new Thread(() => Buffer(Ranges((0x200000, 16, 9)), 1, 10, 0x200000, 16, Ms(3))) { Name = "<RenderThread_1>" };
        var second = new Thread(() => Buffer(Ranges((0x200000, 16, 9)), 1, 10, 0x200000, 16, Ms(5))) { Name = "<RHIThread>" };
        first.Start(); first.Join(); second.Start(); second.Join();
        line = Take();
        Check(line.Contains("[<RHIThread> buffer 0x200000 size 16: 1 waits 5.0 ms") &&
              line.Contains("[<RenderThread_1> buffer 0x200000 size 16: 1 waits 3.0 ms") &&
              line.IndexOf("<RHIThread>") < line.IndexOf("<RenderThread_1>"), "the same buffer from two threads: two signatures");

        // A texture wait (through Note: a texture needs a GPU context to exist).
        note.Invoke(null, new object[] { true, 0x300000UL, 4096UL, null, Ms(7), 1UL, false, 0x300000UL, 512UL, 0x300000UL, 512UL });
        line = Take();
        Check(line.Contains("; textures 1 7.0 ms;") && line.Contains(" texture  0x300000 size 4096: 1 waits 7.0 ms"),
              "a texture wait is counted and attributed apart");

        // The access is the thread's own.
        setAccess.Invoke(null, new object[] { 0x400000UL, 16UL });
        var other = new Thread(() => Buffer(Ranges((0x400400, 16, 9)), 1, 10, 0x400000, 0x4000, Ms(1)));
        other.Start(); other.Join();
        clearAccess.Invoke(null, null);
        line = Take();
        Check(line.Contains("sharing only a tracked page with the access 0 "), "another thread's access is not this wait's");

        // Exact counts under concurrency.
        var workers = new Thread[4];
        for (int t = 0; t < workers.Length; t++)
        {
            int index = t;
            workers[t] = new Thread(() =>
            {
                Array ranges = Ranges(((ulong)(0x500000 + index * 0x10000), 16, 9));
                for (int i = 0; i < 10_000; i++) Buffer(ranges, 1, 10, (ulong)(0x500000 + index * 0x10000), 16, Ms(0.1));
            }) { Name = "worker" + t };
            workers[t].Start();
        }
        foreach (Thread worker in workers) worker.Join();
        line = Take();
        Check(line.Contains(": 40000 waits ") && line.Contains(": 10000 waits "), "the counts are exact under concurrency");

        // A wait that ends a window takes its line (written through the engine's logger, absent here) and opens the next.
        int before = Lines();
        window.SetValue(null, 0L);
        Buffer(Ranges((0x700000, 16, 9)), 1, 10, 0x700000, 16, Ms(1));
        window.SetValue(null, long.MaxValue);
        Check(Lines() == before + 1 && Take() == null, "the wait that ends a window takes its line; the next window starts empty");

        // At most 240 lines a session.
        int lines = Lines();
        while (Lines() < 240)
        {
            Buffer(Ranges((0x600000, 16, 9)), 1, 10, 0x600000, 16, Ms(1));
            Check(Take() != null, "a line while within the budget");
            if (checks > 10_000) break;
        }
        Buffer(Ranges((0x600000, 16, 9)), 1, 10, 0x600000, 16, Ms(1));
        Check(Take() == null && Lines() == 240 && lines < 240, "no line past 240");

        Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { checks, failed = Failed }));
        Environment.Exit(Failed.Count == 0 ? 0 : 1);
    }
}
