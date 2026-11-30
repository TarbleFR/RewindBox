// The prepared TextureGroup's attribution of GPU-thread flushes (adapt_gpu_flush_attribution), from the built
// Ryujinx.Graphics.Gpu assembly: access names, the signature budget, the counters, the per-thread access site.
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

    static void Main()
    {
        Type group = typeof(Ryujinx.Graphics.Gpu.GpuContext).Assembly.GetType("Ryujinx.Graphics.Gpu.Image.TextureGroup", true);
        MethodInfo name = group.GetMethod("GuestAccessName", Any);
        MethodInfo add = group.GetMethod("AddGpuThreadFlushSignature", Any);
        MethodInfo count = group.GetMethod("CountGpuThreadFlush", Any);
        FieldInfo site = group.GetField("GuestAccessSite", Any);
        long Read(string field) => (long)group.GetField(field, Any).GetValue(null);
        int Const(string field) => (int)group.GetField(field, Any).GetRawConstantValue();

        string[] expected = { "outside DMA", "DMA source read", "DMA destination read", "DMA destination write", "DMA line copy",
                              "DMA fill", "DMA (other)" };
        string[] constants = { "GuestAccessNone", "GuestAccessSourceRead", "GuestAccessDestinationRead", "GuestAccessDestinationWrite",
                               "GuestAccessLineCopy", "GuestAccessFill", "GuestAccessDmaOther" };
        for (int i = 0; i < expected.Length; i++)
        {
            Check(Const(constants[i]) == i && (string)name.Invoke(null, new object[] { i }) == expected[i], "access " + i + " is " + expected[i]);
        }
        Check((string)name.Invoke(null, new object[] { 99 }) == "outside DMA", "an unknown site reads as outside DMA");

        int limit = Const("GpuThreadFlushSignatureLimit");
        Check(limit == 8, "8 signatures at most");
        int Add(int s, int format, bool readBack) => (int)add.Invoke(null, new object[] { s, format, 1, 4, 4, 2, readBack });
        for (int i = 0; i < limit; i++)
        {
            Check(Add(2, 100 + i, false) == i + 1, "new signature " + (i + 1) + " numbered");
            Check(Add(2, 100 + i, false) == 0, "a repeated signature is not logged again");
        }
        Check(Add(3, 999, true) == 0, "past the budget nothing is logged");

        long frequency = System.Diagnostics.Stopwatch.Frequency;
        count.Invoke(null, new object[] { frequency / 100 });
        count.Invoke(null, new object[] { frequency / 1000 });
        Check(Read("GpuThreadFlushes") == 2 && Read("GpuThreadFlushTicks") == frequency / 100 + frequency / 1000 &&
              Read("GpuThreadFlushMaxTicks") == frequency / 100, "counted, summed, longest kept");
        var workers = new Thread[4];
        for (int t = 0; t < workers.Length; t++)
        {
            workers[t] = new Thread(() => { for (int i = 0; i < 10_000; i++) count.Invoke(null, new object[] { 1L }); });
            workers[t].Start();
        }
        foreach (Thread worker in workers) worker.Join();
        Check(Read("GpuThreadFlushes") == 40_002 && Read("GpuThreadFlushTicks") == frequency / 100 + frequency / 1000 + 40_000,
              "the counters are exact under concurrency");

        site.SetValue(null, 2);
        int other = -1;
        var reader = new Thread(() => other = (int)site.GetValue(null));
        reader.Start();
        reader.Join();
        Check((int)site.GetValue(null) == 2 && other == 0, "the access site is per thread (the GPU thread's own)");

        Console.WriteLine(System.Text.Json.JsonSerializer.Serialize(new { checks, failed = Failed }));
        Environment.Exit(Failed.Count == 0 ? 0 : 1);
    }
}
