// Fixture of test/melonx_donor_kernel_zero_test.py: the production donated-memory allocator and private memory allocator
// against the fixture's kernel (Stubs.cs). Prints one "key=value" line per observation; the test holds the expected
// values of the candidate (CANDIDATE defined) and of the control (the adapter reversed). No iPhone measurement.
using Ryujinx.Common.Logging;
using Ryujinx.Cpu;
using Ryujinx.Memory;
using System;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using System.Threading;
using Kernel = Ryujinx.Memory.MemoryManagerUnixHelper;

static unsafe class Program
{
    private const ulong KiB = 1024;
    private const ulong MiB = 1024 * 1024;
    private const ulong Page = 16 * KiB;
    private const ulong RegionSize = 64 * MiB;

    private static nint _region;

    private static void Put(string key, object value) => Console.WriteLine($"{key}={value}");

    private static void Require(bool condition, string what)
    {
        if (!condition)
        {
            throw new InvalidOperationException(what);
        }
    }

    // The kernel requests since the last call: advice@offset+size in KiB, "!" when refused.
    private static string Requests()
    {
        lock (Kernel.Requests)
        {
            string text = string.Join(",", Kernel.Requests.Select(r => $"{r.Advice}@{r.Offset / 1024}+{r.Size / 1024}{(r.Result == 0 ? "" : "!")}"));

            Kernel.Requests.Clear();

            return text.Length == 0 ? "none" : text;
        }
    }

    // The journal lines since the last call, the time spent in the kernel replaced by "T".
    private static string Lines()
    {
        lock (Logger.Lines)
        {
            string text = string.Join(" | ", Logger.Lines.Select(line => Regex.Replace(line, @", \d+\.\d ms;", ", T ms;")));

            Logger.Lines.Clear();

            return text.Length == 0 ? "none" : text;
        }
    }

    private static ulong NonZero(nint address, ulong size)
    {
        ulong count = 0;
        byte* bytes = (byte*)address;

        for (ulong i = 0; i < size; i++)
        {
            if (bytes[i] != 0)
            {
                count++;
            }
        }

        return count;
    }

    private static void Fill(nint address, ulong size, byte value) => new Span<byte>((void*)address, checked((int)size)).Fill(value);

    private static long Offset(nint address) => (long)(address - _region) / 1024;

    private static void Offer(int zeroMode = Kernel.Zeroes)
    {
        NativeMemory.Clear((void*)_region, (nuint)RegionSize);
        Kernel.ZeroMode = zeroMode;
        Kernel.SparedOffset = -1;
        Requests();
        Lines();
        Require(DonatedMemory.TryOffer(_region, RegionSize), "the region is offered");
    }

    private static void Withdraw(string key)
    {
        Kernel.ZeroMode = Kernel.Zeroes;
        Lines();
        Require(DonatedMemory.TryWithdraw(), "the lease is withdrawn");
        Put(key + ".withdrawn", Lines());
        Requests();
    }

    private static nint Allocate(ulong size)
    {
        Require(DonatedMemory.TryAllocate(size, out nint address), "the region has room");

        return address;
    }

    private static void Main()
    {
        _region = (nint)NativeMemory.AlignedAlloc((nuint)RegionSize, (nuint)Page);
        Kernel.RegionBase = _region;

        try
        {
            Probe();
            LargeBlock();
            SmallBlock();
            RefusedFree();
            UnverifiedFree();
            UnzeroedReuse();
            CoalescedRun();
            Placement();
            Parts();
            Allocator();
            AllocatorUnzeroedReuse();
            WithdrawGuards();
            Report();
            Parallel();
        }
        finally
        {
            NativeMemory.AlignedFree((void*)_region);
        }
    }

    // The offer asks the kernel once whether it zeroes these mappings.
    private static void Probe()
    {
        foreach ((string name, int mode, bool darwin) in new[]
        {
            ("available", Kernel.Zeroes, true),
            ("refused", Kernel.Refuses, true),
            ("unzeroed", Kernel.AcceptsWithoutZeroing, true),
            ("notDarwin", Kernel.Zeroes, false),
        })
        {
            Ryujinx.OperatingSystem.Darwin = darwin;
            Offer(mode);
            Put($"probe.{name}.requests", Requests());
            Put($"probe.{name}.offered", Lines());
            Put($"probe.{name}.firstPageNonZero", NonZero(_region, Page));
            Require(DonatedMemory.TryWithdraw(), "the lease is withdrawn");
            Ryujinx.OperatingSystem.Darwin = true;
        }

        Lines();
        Requests();
    }

    // A block of 20 MiB written, freed and allocated again. One byte written through a stale pointer after the free, and
    // one byte the fixture's kernel spares.
    private static void LargeBlock()
    {
        Offer();
        Requests();

        nint block = Allocate(20 * MiB);

        Fill(block, 20 * MiB, 0x77);
        Put("block.allocate.requests", Requests());
        Require(DonatedMemory.Free(block), "the block is freed");
        Put("block.free.requests", Requests());
        Put("block.free.nonZero", NonZero(block, 20 * MiB));

        *(byte*)(block + (nint)(5 * MiB)) = 0x99;
        *(byte*)(block + (nint)(6 * MiB)) = 0x42;
        Kernel.SparedOffset = (long)(block - _region) + (long)(6 * MiB);

        nint again = Allocate(20 * MiB);

        Put("block.reuse.sameAddress", again == block);
        Put("block.reuse.requests", Requests());
        Put("block.reuse.staleByte", *(byte*)(again + (nint)(5 * MiB)));
        Put("block.reuse.sparedByte", *(byte*)(again + (nint)(6 * MiB)));
        Put("block.reuse.nonZero", NonZero(again, 20 * MiB));

        Kernel.SparedOffset = -1;
        Require(DonatedMemory.Free(again), "the block is freed");
        Withdraw("block");
    }

    // Below 256 KiB a freed block stays stale and is cleared here when it is used again.
    private static void SmallBlock()
    {
        Offer();
        Requests();

        nint block = Allocate(64 * KiB);

        Fill(block, 64 * KiB, 0x21);
        Require(DonatedMemory.Free(block), "the block is freed");
        Put("small.free.requests", Requests());
        Put("small.free.nonZero", NonZero(block, 64 * KiB));

        nint again = Allocate(64 * KiB);

        Put("small.reuse.sameAddress", again == block);
        Put("small.reuse.requests", Requests());
        Put("small.reuse.nonZero", NonZero(again, 64 * KiB));
        Require(DonatedMemory.Free(again), "the block is freed");
        Withdraw("small");
    }

    // The kernel refuses one request after the probe: that range is stale, the next ones are asked again.
    private static void RefusedFree()
    {
        Offer();
        Requests();

        nint block = Allocate(MiB);

        Fill(block, MiB, 0x33);
        Kernel.ZeroMode = Kernel.Refuses;
        Require(DonatedMemory.Free(block), "the block is freed");
        Put("refused.free.requests", Requests());
        Put("refused.free.nonZero", NonZero(block, MiB));
        Kernel.ZeroMode = Kernel.Zeroes;

        nint again = Allocate(MiB);

        Put("refused.reuse.sameAddress", again == block);
        Put("refused.reuse.requests", Requests());
        Put("refused.reuse.nonZero", NonZero(again, MiB));
        Require(DonatedMemory.Free(again), "the block is freed");
        Put("refused.nextFree.requests", Requests());
        Withdraw("refused");
    }

    // A freed range is not read back: a kernel that accepted the request and zeroed nothing is found out when the range
    // is handed out again, by the kernel zeroing it then.
    private static void UnverifiedFree()
    {
        Offer();
        Requests();

        nint block = Allocate(MiB);

        Fill(block, MiB, 0x44);
        Kernel.ZeroMode = Kernel.AcceptsWithoutZeroing;
        Require(DonatedMemory.Free(block), "the block is freed");
        Put("unverifiedFree.free.requests", Requests());
        Put("unverifiedFree.free.nonZero", NonZero(block, MiB));
        Kernel.ZeroMode = Kernel.Zeroes;

        nint again = Allocate(MiB);

        Put("unverifiedFree.reuse.sameAddress", again == block);
        Put("unverifiedFree.reuse.requests", Requests());
        Put("unverifiedFree.reuse.nonZero", NonZero(again, MiB));
        Require(DonatedMemory.Free(again), "the block is freed");
        Withdraw("unverifiedFree");
    }

    // A range handed out again is verified. Its first and last pages are zero before the request and a stale byte lies
    // in its middle: only the bytes written before the request tell a kernel that zeroed nothing.
    private static void UnzeroedReuse()
    {
        Offer();
        Requests();

        nint block = Allocate(MiB);

        Fill(block + (nint)Page, MiB - 2 * Page, 0x55);
        Require(DonatedMemory.Free(block), "the block is freed");
        Put("unzeroedReuse.free.nonZero", NonZero(block, MiB));
        Requests();
        *(byte*)(block + (nint)(512 * KiB)) = 0x99;
        Kernel.ZeroMode = Kernel.AcceptsWithoutZeroing;

        nint again = Allocate(MiB);

        Put("unzeroedReuse.reuse.sameAddress", again == block);
        Put("unzeroedReuse.reuse.requests", Requests());
        Put("unzeroedReuse.reuse.nonZero", NonZero(again, MiB));
        Kernel.ZeroMode = Kernel.Zeroes;
        Fill(again, MiB, 0x56);
        Require(DonatedMemory.Free(again), "the block is freed");
        Put("unzeroedReuse.nextFree.requests", Requests());
        Put("unzeroedReuse.nextFree.nonZero", NonZero(again, MiB));

        nint third = Allocate(MiB);

        Put("unzeroedReuse.nextReuse.requests", Requests());
        Put("unzeroedReuse.nextReuse.nonZero", NonZero(third, MiB));
        Require(DonatedMemory.Free(third), "the block is freed");
        Withdraw("unzeroedReuse");
    }

    // Three adjacent free ranges of different kinds serve one allocation none of them could.
    private static void CoalescedRun()
    {
        Offer();
        Requests();

        nint a = Allocate(MiB);
        nint b = Allocate(MiB);
        nint c = Allocate(MiB);
        nint rest = Allocate(RegionSize - 3 * MiB);

        Fill(a, MiB, 0x11);
        Fill(b, MiB, 0x22);
        Fill(c, MiB, 0x33);
        Require(DonatedMemory.Free(a), "a is freed");
        Kernel.ZeroMode = Kernel.Refuses;
        Require(DonatedMemory.Free(b), "b is freed");
        Kernel.ZeroMode = Kernel.Zeroes;
        Require(DonatedMemory.Free(c), "c is freed");
        Put("coalesced.free.requests", Requests());
        Put("coalesced.free.nonZero", NonZero(a, 3 * MiB));

        nint run = Allocate(3 * MiB);

        Put("coalesced.reuse.offset", Offset(run));
        Put("coalesced.reuse.requests", Requests());
        Put("coalesced.reuse.nonZero", NonZero(run, 3 * MiB));
        Require(DonatedMemory.Free(run) && DonatedMemory.Free(rest), "the blocks are freed");
        Withdraw("coalesced");
    }

    // Which free range serves an allocation: a stale one first, then the freed block (given back to the kernel), and the
    // never used MiB at the end of the region last, although it fits the request exactly.
    private static void Placement()
    {
        Offer();
        Requests();

        nint block = Allocate(4 * MiB);
        nint small = Allocate(64 * KiB);
        nint rest = Allocate(RegionSize - 5 * MiB - 64 * KiB);

        Fill(block, 4 * MiB, 0x44);
        Fill(small, 64 * KiB, 0x55);
        Require(DonatedMemory.Free(block) && DonatedMemory.Free(small), "the blocks are freed");
        Requests();

        nint stale = Allocate(64 * KiB);

        Put("placement.stale.offset", Offset(stale));
        Put("placement.stale.requests", Requests());
        Put("placement.stale.nonZero", NonZero(stale, 64 * KiB));

        nint first = Allocate(MiB);

        Put("placement.freed.offset", Offset(first));
        Put("placement.freed.requests", Requests());
        Put("placement.freed.nonZero", NonZero(first, MiB));

        nint second = Allocate(3 * MiB);

        Put("placement.freedRest.offset", Offset(second));
        Put("placement.freedRest.requests", Requests());
        Put("placement.freedRest.nonZero", NonZero(second, 3 * MiB));

        nint last = Allocate(MiB);

        Put("placement.neverUsed.offset", Offset(last));
        Put("placement.neverUsed.requests", Requests());
        Put("placement.neverUsed.nonZero", NonZero(last, MiB));
        Require(DonatedMemory.Free(stale) && DonatedMemory.Free(first) && DonatedMemory.Free(second) &&
                DonatedMemory.Free(last) && DonatedMemory.Free(rest), "the blocks are freed");
        Withdraw("placement");
    }

    // DonatedMemory.TryKernelZero: a page-aligned part of a live allocation only.
    private static void Parts()
    {
#if CANDIDATE
        Put("parts.noLease", DonatedMemory.TryKernelZero(_region, 0, Page, false));
        Offer();
        Requests();

        nint block = Allocate(MiB);

        Fill(block, MiB, 0x66);
        Put("parts.notAllocationBase", DonatedMemory.TryKernelZero(block + (nint)Page, 0, Page, false));
        Put("parts.unalignedOffset", DonatedMemory.TryKernelZero(block, 4 * KiB, Page, false));
        Put("parts.unalignedSize", DonatedMemory.TryKernelZero(block, 0, 4 * KiB, false));
        Put("parts.empty", DonatedMemory.TryKernelZero(block, 0, 0, false));
        Put("parts.pastTheEnd", DonatedMemory.TryKernelZero(block, MiB - Page, 2 * Page, false));
        Put("parts.offsetPastTheEnd", DonatedMemory.TryKernelZero(block, 2 * MiB, Page, false));
        Put("parts.refusals.requests", Requests());
        Put("parts.refusals.nonZero", NonZero(block, MiB));

        Put("parts.freed", DonatedMemory.TryKernelZero(block, 64 * KiB, 128 * KiB, false));
        Put("parts.freed.requests", Requests());
        Put("parts.freed.before", NonZero(block, 64 * KiB));
        Put("parts.freed.part", NonZero(block + (nint)(64 * KiB), 128 * KiB));
        Put("parts.freed.after", NonZero(block + (nint)(192 * KiB), MiB - 192 * KiB));

        Kernel.ZeroMode = Kernel.AcceptsWithoutZeroing;
        Put("parts.freedUnverified", DonatedMemory.TryKernelZero(block, 256 * KiB, 64 * KiB, false));
        Put("parts.freedUnverified.part", NonZero(block + (nint)(256 * KiB), 64 * KiB));
        Put("parts.freedUnverified.requests", Requests());
        Kernel.ZeroMode = Kernel.Zeroes;
        Put("parts.reuse", DonatedMemory.TryKernelZero(block, 256 * KiB, 64 * KiB, true));
        Put("parts.reuse.part", NonZero(block + (nint)(256 * KiB), 64 * KiB));
        Put("parts.reuse.requests", Requests());

        Kernel.ZeroMode = Kernel.AcceptsWithoutZeroing;
        Put("parts.unzeroedReuse", DonatedMemory.TryKernelZero(block, 320 * KiB, 64 * KiB, true));
        Put("parts.unzeroedReuse.requests", Requests());
        Kernel.ZeroMode = Kernel.Zeroes;
        Put("parts.afterUnzeroedReuse", DonatedMemory.TryKernelZero(block, 64 * KiB, 128 * KiB, false));
        Put("parts.afterUnzeroedReuse.requests", Requests());
        Require(DonatedMemory.Free(block), "the block is freed");
        Withdraw("parts");
        Put("parts.afterWithdraw", DonatedMemory.TryKernelZero(block, 0, Page, false));
#endif
    }

    private static nint Address(PrivateMemoryAllocation allocation) => allocation.Memory.GetPointer(allocation.Offset, allocation.Size);

    // The private memory allocator of an address space partition (1 MiB blocks of mirrorable memory).
    private static void Allocator()
    {
        Offer();
        Requests();

        PrivateMemoryAllocator allocator = new(MiB, MemoryAllocationFlags.Mirrorable);
        PrivateMemoryAllocation x = allocator.Allocate(64 * KiB, Page);
        PrivateMemoryAllocation y = allocator.Allocate(128 * KiB, Page);
        PrivateMemoryAllocation z = allocator.Allocate(32 * KiB, Page);
        nint block = x.Memory.Pointer;

        Put("allocator.offsets", $"{x.Offset / 1024},{y.Offset / 1024},{z.Offset / 1024}");
        Put("allocator.block", Offset(block));
        Fill(Address(x), x.Size, 0xA1);
        Fill(Address(y), y.Size, 0xA2);
        Fill(Address(z), z.Size, 0xA3);
        Put("allocator.first.requests", Requests());

        // A range freed inside the block.
        nint freed = Address(y);

        y.Dispose();
        Put("allocator.partFree.requests", Requests());
        Put("allocator.partFree.part", NonZero(freed, 128 * KiB));
        Put("allocator.partFree.neighbours", NonZero(Address(x), x.Size) + NonZero(Address(z), z.Size));

        // The same range handed out again, with a byte written through a stale pointer since.
        *(byte*)(freed + (nint)(48 * KiB)) = 0x99;

        PrivateMemoryAllocation w = allocator.Allocate(128 * KiB, Page);

        Put("allocator.partReuse.offset", w.Offset / 1024);
        Put("allocator.partReuse.requests", Requests());
        Put("allocator.partReuse.nonZero", NonZero(Address(w), w.Size));

        // A never used range of a block in which a range was given back.
        PrivateMemoryAllocation v = allocator.Allocate(64 * KiB, Page);

        Put("allocator.freshReuse.offset", v.Offset / 1024);
        Put("allocator.freshReuse.requests", Requests());
        Put("allocator.freshReuse.nonZero", NonZero(Address(v), v.Size));

        // The kernel refuses the next freed range: the previous path runs for it and for the block from then on.
        Fill(Address(w), w.Size, 0xB4);
        Fill(Address(v), v.Size, 0xB5);
        Kernel.ZeroMode = Kernel.Refuses;
        w.Dispose();
        Kernel.ZeroMode = Kernel.Zeroes;
        Put("allocator.refusedPartFree.requests", Requests());
        Put("allocator.refusedPartFree.part", NonZero(freed, 128 * KiB));

        PrivateMemoryAllocation u = allocator.Allocate(128 * KiB, Page);

        Put("allocator.afterRefusal.offset", u.Offset / 1024);
        Put("allocator.afterRefusal.requests", Requests());
        Put("allocator.afterRefusal.nonZero", NonZero(Address(u), u.Size));

        // The rest of the block is freed; the last free leaves it empty and releases it.
        x.Dispose();
        z.Dispose();
        v.Dispose();
        Put("allocator.otherFrees.requests", Requests());
        u.Dispose();
        Put("allocator.blockFree.requests", Requests());
        Put("allocator.blockFree.owned", DonatedMemory.Owns(block));

        // The allocator is disposed while it holds a block: the address space is going away.
        PrivateMemoryAllocation p = allocator.Allocate(2 * MiB, Page);
        nint held = Address(p);

        Put("allocator.held.offset", Offset(held));
        Fill(held, 2 * MiB, 0xC5);
        Requests();
        allocator.Dispose();
        Put("allocator.dispose.requests", Requests());
        Put("allocator.dispose.nonZero", NonZero(held, 2 * MiB));
        Put("allocator.dispose.owned", DonatedMemory.Owns(held));

        // That range is stale: cleared here when it is used again.
        nint again = Allocate(2 * MiB);

        Put("allocator.afterDispose.offset", Offset(again));
        Put("allocator.afterDispose.requests", Requests());
        Put("allocator.afterDispose.nonZero", NonZero(again, 2 * MiB));
        Require(DonatedMemory.Free(again), "the block is freed");
        Put("allocator.afterDispose.free.requests", Requests());
        Withdraw("allocator");
    }

    // A kernel that accepts the request and zeroes nothing when a range of the block is handed out again.
    private static void AllocatorUnzeroedReuse()
    {
        Offer();
        Requests();

        PrivateMemoryAllocator allocator = new(MiB, MemoryAllocationFlags.Mirrorable);
        PrivateMemoryAllocation x = allocator.Allocate(64 * KiB, Page);
        PrivateMemoryAllocation y = allocator.Allocate(64 * KiB, Page);
        PrivateMemoryAllocation z = allocator.Allocate(64 * KiB, Page);
        nint freed = Address(y);

        Fill(Address(x), x.Size, 0xD1);
        Fill(Address(z), z.Size, 0xD3);
        y.Dispose();
        Requests();
        *(byte*)(freed + (nint)(32 * KiB)) = 0x99;
        Kernel.ZeroMode = Kernel.AcceptsWithoutZeroing;

        PrivateMemoryAllocation w = allocator.Allocate(64 * KiB, Page);

        Kernel.ZeroMode = Kernel.Zeroes;
        Put("allocatorUnzeroed.reuse.offset", w.Offset / 1024);
        Put("allocatorUnzeroed.reuse.requests", Requests());
        Put("allocatorUnzeroed.reuse.nonZero", NonZero(Address(w), w.Size));
        Put("allocatorUnzeroed.neighbours", NonZero(Address(x), x.Size) + NonZero(Address(z), z.Size));
        z.Dispose();
        Put("allocatorUnzeroed.nextPartFree.requests", Requests());
        x.Dispose();
        w.Dispose();
        Requests();
        allocator.Dispose();
        Withdraw("allocatorUnzeroed");
    }

    // The lease cannot be withdrawn while an allocation is live; its last counts are journaled once.
    private static void WithdrawGuards()
    {
        Offer();
        Lines();

        nint block = Allocate(MiB);

        Put("withdraw.whileLive", DonatedMemory.TryWithdraw());
        Put("withdraw.whileLive.lines", Lines());
        Require(DonatedMemory.Free(block), "the block is freed");
        Put("withdraw.afterFree", DonatedMemory.TryWithdraw());
        Put("withdraw.again", DonatedMemory.TryWithdraw());
        Put("withdraw.lines", Lines());
        Put("withdraw.allocateAfter", DonatedMemory.TryAllocate(Page, out _));
        Requests();
    }

    // The line journaled after a change (the engine arms a 30 s timer; the fixture calls its callback).
    private static void Report()
    {
#if CANDIDATE
        MethodInfo report = typeof(DonatedMemory).GetMethod("ReportChange", BindingFlags.NonPublic | BindingFlags.Static);

        Offer();
        Lines();
        report.Invoke(null, null);
        Put("report.unchanged", Lines());

        nint block = Allocate(MiB);

        report.Invoke(null, null);
        Put("report.afterAllocation", Lines());
        report.Invoke(null, null);
        Put("report.again", Lines());
        Fill(block, MiB, 0x70);
        Require(DonatedMemory.Free(block), "the block is freed");
        report.Invoke(null, null);
        Put("report.afterFree", Lines());
        Withdraw("report");
        report.Invoke(null, null);
        Put("report.afterWithdraw", Lines());
#endif
    }

    // Four threads allocate, write, free and reuse blocks at once: every block handed out reads as zero.
    private static void Parallel()
    {
        Offer();

        int dirty = 0;
        int failed = 0;
        Thread[] threads = new Thread[4];

        for (int t = 0; t < threads.Length; t++)
        {
            int seed = t;

            threads[t] = new Thread(() =>
            {
                for (int i = 0; i < 150; i++)
                {
                    ulong size = (ulong)(1 + (i + seed) % 3) * 512 * KiB;

                    if (!DonatedMemory.TryAllocate(size, out nint block))
                    {
                        Interlocked.Increment(ref failed);
                        continue;
                    }

                    if (NonZero(block, size) != 0)
                    {
                        Interlocked.Increment(ref dirty);
                    }

                    Fill(block, size, (byte)(0x80 + seed));

                    if (!DonatedMemory.Free(block))
                    {
                        Interlocked.Increment(ref failed);
                    }
                }
            });
            threads[t].Start();
        }

        foreach (Thread thread in threads)
        {
            thread.Join();
        }

        Put("parallel.dirtyAllocations", dirty);
        Put("parallel.failures", failed);
        DonatedMemory.Snapshot(out ulong offered, out ulong used, out ulong allocations);
        Put("parallel.snapshot", $"{offered / MiB},{used},{allocations}");
        Requests();
        Lines();
        Put("parallel.withdrawn", DonatedMemory.TryWithdraw());
        Lines();
    }
}
