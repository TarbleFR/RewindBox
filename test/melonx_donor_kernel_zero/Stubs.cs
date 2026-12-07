// Fixture of test/melonx_donor_kernel_zero_test.py. The production DonatedMemory.cs, PrivateMemoryAllocator.cs,
// PrivateMemoryAllocation.cs, MemoryReclaim.cs, MemoryAllocationFlags.cs and BitUtils.cs are compiled against these
// doubles. The kernel is replaced: nothing here measures what an iPhone does.
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace Ryujinx
{
    // Shadows System.OperatingSystem inside the Ryujinx namespaces: the production files then take their Darwin paths.
    static class OperatingSystem
    {
        public static bool Darwin = true;

        public static bool IsIOS() => Darwin;
        public static bool IsMacOS() => false;
        public static bool IsLinux() => !Darwin;
        public static bool IsWindows() => false;
    }
}

namespace Ryujinx.Common.Logging
{
    enum LogClass { Cpu }

    class Log
    {
        public void Print(LogClass logClass, string message)
        {
            lock (Logger.Lines)
            {
                Logger.Lines.Add(message);
            }
        }
    }

    static class Logger
    {
        public static readonly List<string> Lines = new();
        public static Log Info = new();
        public static Log Warning = new();
    }
}

namespace Ryujinx.Memory
{
    // The fixture's kernel. On a mapping of a donor's purgeable object, XNU accepts MADV_FREE_REUSABLE (7) and
    // MADV_FREE_REUSE (8) and does nothing (vm_map_reusable_pages, vm_map_reuse_pages); MADV_ZERO (11) zeroes the range
    // (vm_map_zero). ZeroMode replaces that last behaviour by a refusal or by an acceptance that zeroes nothing.
    public static unsafe class MemoryManagerUnixHelper
    {
        public const int Zeroes = 0;
        public const int Refuses = 1;
        public const int AcceptsWithoutZeroing = 2;

        public readonly record struct Request(int Advice, long Offset, ulong Size, int Result);

        public static readonly List<Request> Requests = new();
        public static nint RegionBase;
        public static int ZeroMode;

        // One byte of the region this kernel leaves as it is when it zeroes a range (-1: none). A byte still there after
        // an allocation shows that the engine did not clear that range itself.
        public static long SparedOffset = -1;

        public static int madvise(nint address, ulong size, int advice)
        {
            lock (Requests)
            {
                int result = 0;

                if (advice == 11)
                {
                    if (ZeroMode == Refuses)
                    {
                        Marshal.SetLastPInvokeError(1); // EPERM
                        result = -1;
                    }
                    else if (ZeroMode == Zeroes)
                    {
                        long spared = SparedOffset - (long)(address - RegionBase);
                        byte kept = spared >= 0 && (ulong)spared < size ? ((byte*)address)[spared] : (byte)0;

                        NativeMemory.Clear((void*)address, (nuint)size);

                        if (kept != 0)
                        {
                            ((byte*)address)[spared] = kept;
                        }
                    }
                }

                Requests.Add(new Request(advice, (long)(address - RegionBase), size, result));

                return result;
            }
        }
    }

    // What MemoryManagement does on Darwin (MemoryManagementUnix.DiscardPages, TryReuseDiscardedPages).
    static class MemoryManagement
    {
        public static bool TryDiscard(nint address, ulong size) => MemoryManagerUnixHelper.madvise(address, size, 7) == 0;

        public static bool TryUndiscard(nint address, ulong size) => MemoryManagerUnixHelper.madvise(address, size, 8) == 0;
    }

    // A mirrorable block as MemoryBlock makes it on iOS: its pointer is the shared memory itself (MachJitWorkaround.
    // AllocateSharedMemory: donated memory first), released with DonatedMemory.Free.
    public sealed unsafe class MemoryBlock : IDisposable
    {
        private nint _pointer;

        public nint Pointer => _pointer;
        public ulong Size { get; }

        public MemoryBlock(ulong size, MemoryAllocationFlags flags = MemoryAllocationFlags.None)
        {
            if (!flags.HasFlag(MemoryAllocationFlags.Mirrorable) || !DonatedMemory.TryAllocate(size, out _pointer))
            {
                throw new InvalidOperationException("the fixture only makes blocks of donated memory");
            }

            Size = size;
        }

        public static ulong GetPageSize() => 16384;

        public nint GetPointer(ulong offset, ulong size)
        {
            if (_pointer == nint.Zero || offset > Size || size > Size - offset)
            {
                throw new InvalidOperationException("out of the block");
            }

            return _pointer + (nint)offset;
        }

        public Span<byte> GetSpan(ulong offset, int size) => new((void*)GetPointer(offset, (ulong)size), size);

        public bool TryDiscard(ulong offset, ulong size) => MemoryManagement.TryDiscard(GetPointer(offset, size), size);

        public bool TryUndiscard(ulong offset, ulong size) => MemoryManagement.TryUndiscard(GetPointer(offset, size), size);

        public void Dispose()
        {
            nint pointer = _pointer;
            _pointer = nint.Zero;

            if (pointer != nint.Zero && !DonatedMemory.Free(pointer))
            {
                throw new InvalidOperationException("the block was not donated memory");
            }
        }
    }
}
