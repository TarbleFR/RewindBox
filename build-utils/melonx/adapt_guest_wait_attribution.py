"""Diagnostics: where the game's threads wait, by kernel cause and by thread, and what guest memory tracking costs them.

IPA 866 (private journals, Hogwarts Legacy, pid 9735, Core 01eb34f0; counts only): in the heavy area the GPU thread waits
for the game's commands 49-69 % of the time, and the hot profiles show the game's <MainThread> running 190 of 300 samples
(167 in JIT code) and waiting the rest, <RenderThread_1> waiting 183 and <RHIThread> 228 of 300. What those threads wait
for is not in the journals: the game's flush waits (140-200 ms/s) are counted, its waits on IPC replies to the HLE
services, on mutexes, condition variables and addresses, and the cost of the write faults of guest memory tracking
(HostMappedUnsafe protects the pages the GPU uses; vm= counts 9 000-20 000 faults a second, of which 5 000-12 000 are
decompressions) are not. The core performance windows' counters have 16 thread slots, fewer than the game's threads.

Change (diagnostics only; EmbeddedPerformanceDiagnostics.cs, Syscall.cs, MemoryTracking.cs; every title):
- EmbeddedPerformanceDiagnostics.GuestWaits: per cause, calls and wall time counted by each thread in its own slot (one
  dictionary lookup per thread and window, no shared cache line on the hot path; any number of threads), written into
  each core performance window as "guestWaits": per cause [calls, ms] summed over the threads, the four threads that
  waited longest with their ms per cause and their allocations, and the six threads that allocated most (each thread's
  GC.GetAllocatedBytesForCurrentThread at its first and last call of the window: IPA 866 allocates 16.5 MiB/s in the
  heavy area, of which the GPU and render threads 8.2; the rest, which sets how often the 30-77 ms collections come, has
  no owner in the journals);
- causes: ipc (svcSendSyncRequest, until the reply), waitSync (svcWaitSynchronization), mutex (svcArbitrateLock), condVar
  (svcWaitProcessWideKeyAtomic), address (svcWaitForAddress), sleep (svcSleepThread, yields included), service (an HLE
  server's ReplyAndReceive, and any of these waits made by a thread of a process other than the application: the
  services' waits for work, left out of the ranking), tracking (a guest
  write or read caught by memory tracking, the whole handler) and trackingLock (that handler's wait for TrackingLock,
  which the GPU thread also takes);
- each system call keeps its name, signature and [Svc] attribute; its body moves unchanged into a private ...Core method;
- a wait counts in the window it ends in; the section is written last and only if the sample stays under the
  collector's 4000 bytes (866 samples: 2 119 bytes median, 2 163 at most), else its per-cause totals alone ("trimmed"),
  else nothing: the rest of the sample is never dropped for it.
Not changed: what any call does or returns, the kernel, the tracking, the GPU and render threads.

Expected on the device (diagnostics only): the next journal says what share of the game's threads is spent waiting on
IPC, GPU syncs, other threads or tracking, per thread; cost a few tens of nanoseconds per system call.
Rollback: drop the adapter from prepare_embedded.py and the plan. Fail closed on drift.
"""
import hashlib

from adapt_session import once

DIAGNOSTICS = 'src/Ryujinx.Common/EmbeddedPerformanceDiagnostics.cs'
SYSCALL = 'src/Ryujinx.HLE/HOS/Kernel/SupervisorCall/Syscall.cs'
TRACKING = 'src/Ryujinx.Memory/Tracking/MemoryTracking.cs'
# The final preparation of Claude 0a1cbe06 with adapt_host_constraint_adaptive (which leaves these three files as they were).
BASELINE = {
    DIAGNOSTICS: 'be3eb8676cd16e081a0a2938fa17bb95ca92f0ef95ea54394cb2c4b11f9227fd',
    SYSCALL: '6b6b712ebf048abca8f63b03fd077a3db5cc827a784561e612fd29bf871159ce',
    TRACKING: '506d856907e26fb0f938f659dbe8507f9580eb51f7440e42526a321529a0657a',
}

GUEST_WAITS = '''
    /// <summary>
    /// RewindBox (adapt_guest_wait_attribution): time the game's threads spend blocked in the kernel's waits, by cause, and
    /// in guest memory tracking events. Each thread counts into its own slot (no shared cache line on the hot path); the
    /// window's writer swaps the slots and sums them.
    /// </summary>
    public static class GuestWaits
    {
        public enum Kind { Ipc, WaitSync, Mutex, CondVar, Address, Sleep, Service, Tracking, TrackingLock, Count }
        private static readonly string[] KindNames = { "ipc", "waitSync", "mutex", "condVar", "address", "sleep", "service", "tracking", "trackingLock" };
        // ticks and calls per cause, then the thread's allocated bytes at its first and last call of the window and its
        // managed id, then padding to keep two slots off one cache line.
        private const int AllocFirst = 2 * (int)Kind.Count, AllocLast = AllocFirst + 1, Owner = AllocFirst + 2;
        private const int SlotLength = Owner + 9;
        private static System.Collections.Concurrent.ConcurrentDictionary<string, long[]> _threads = new();
        private static int _generation = 1;
        [ThreadStatic] private static long[] t_slot;
        [ThreadStatic] private static int t_generation;
        private static volatile bool _enabled = true;

        public static bool Enabled
        {
            get => _enabled;
            set => _enabled = value;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public static long Begin()
        {
            return _enabled ? Stopwatch.GetTimestamp() : 0;
        }

        public static void End(Kind kind, long start)
        {
            if (start != 0)
            {
                Add(kind, Stopwatch.GetTimestamp() - start);
            }
        }

        public static void Add(Kind kind, long ticks)
        {
            long[] slot = t_slot;
            int generation = Volatile.Read(ref _generation);
            long allocated = GC.GetAllocatedBytesForCurrentThread();
            if (slot == null || t_generation != generation)
            {
                // One lookup per thread and window; a call racing the window's swap lands in the previous window.
                long[] fresh = new long[SlotLength];
                fresh[AllocFirst] = allocated;
                fresh[Owner] = Environment.CurrentManagedThreadId;
                slot = _threads.GetOrAdd(Thread.CurrentThread.Name ?? "?", fresh);
                t_slot = slot;
                t_generation = generation;
            }

            // Uncontended unless two threads share a name (their allocations are then left out).
            Interlocked.Add(ref slot[(int)kind], ticks);
            Interlocked.Increment(ref slot[(int)Kind.Count + (int)kind]);
            if (slot[Owner] == Environment.CurrentManagedThreadId)
            {
                Volatile.Write(ref slot[AllocLast], allocated);
            }
        }

        // The collector drops a sample longer than this whole (Capture): the section is written apart, last, and inserted only
        // if the sample stays under it (the full section, else the totals alone with "trimmed", else nothing).
        private const int SampleLimit = 4000;

        internal static void Write(Utf8JsonWriter json, System.IO.MemoryStream stream)
        {
            // The swap first, then the generation: a thread that takes a fresh slot in between adds it to the new window.
            var threads = Interlocked.Exchange(ref _threads, new System.Collections.Concurrent.ConcurrentDictionary<string, long[]>());
            Interlocked.Increment(ref _generation);
            // An atomic snapshot (a thread that read the field before the swap may still add to this dictionary), then each
            // slot's values once: a thread may still be adding to its slot, and nothing below reads it again.
            var entries = threads.ToArray();
            int count = entries.Length;
            string[] names = new string[count];
            long[][] values = new long[count][];
            long[] waited = new long[count], allocatedBytes = new long[count];
            Span<long> ticks = stackalloc long[(int)Kind.Count];
            Span<long> calls = stackalloc long[(int)Kind.Count];
            for (int t = 0; t < count; t++)
            {
                long[] slot = entries[t].Value, copy = new long[(int)Kind.Count];
                for (int i = 0; i < (int)Kind.Count; i++)
                {
                    copy[i] = Volatile.Read(ref slot[i]);
                    ticks[i] += copy[i];
                    calls[i] += Volatile.Read(ref slot[(int)Kind.Count + i]);
                    waited[t] += i == (int)Kind.Service || i == (int)Kind.TrackingLock ? 0 : copy[i];
                }

                long last = Volatile.Read(ref slot[AllocLast]);
                allocatedBytes[t] = last == 0 ? 0 : Math.Max(0, last - Volatile.Read(ref slot[AllocFirst]));
                names[t] = ShortName(entries[t].Key);
                values[t] = copy;
            }

            json.Flush();
            long room = SampleLimit - stream.Length - 32; // the property name, the closing brace and a margin
            var buffer = new System.Buffers.ArrayBufferWriter<byte>(2048);
            WriteSection(buffer, names, values, waited, allocatedBytes, ticks, calls, full: true);
            bool fits = buffer.WrittenCount <= room;
            if (!fits)
            {
                buffer.Clear();
                WriteSection(buffer, names, values, waited, allocatedBytes, ticks, calls, full: false);
                fits = buffer.WrittenCount <= room;
            }

            if (fits)
            {
                json.WritePropertyName("guestWaits");
                json.WriteRawValue(buffer.WrittenSpan, skipInputValidation: true);
            }
        }

        private static void WriteSection(System.Buffers.ArrayBufferWriter<byte> buffer, string[] names, long[][] values, long[] waited,
            long[] allocatedBytes, ReadOnlySpan<long> ticks, ReadOnlySpan<long> calls, bool full)
        {
            using var json = new Utf8JsonWriter(buffer);
            json.WriteStartObject();
            for (int i = 0; i < (int)Kind.Count; i++)
            {
                json.WriteStartArray(KindNames[i]);
                json.WriteNumberValue(calls[i]);
                json.WriteNumberValue(Math.Round(ticks[i] * 1000.0 / Stopwatch.Frequency, 1));
                json.WriteEndArray();
            }

            if (full)
            {
                // The four threads that waited longest outside the services' waits, then the six that allocated most.
                json.WriteStartObject("threads");
                var written = new System.Collections.Generic.List<string>(6);
                foreach (int t in Top(waited, 4))
                {
                    json.WriteStartObject(Unique(names[t], written));
                    for (int i = 0; i < (int)Kind.Count; i++)
                    {
                        if (values[t][i] != 0)
                        {
                            json.WriteNumber(KindNames[i], Math.Round(values[t][i] * 1000.0 / Stopwatch.Frequency, 1));
                        }
                    }
                    json.WriteNumber("allocKiB", allocatedBytes[t] >> 10);
                    json.WriteEndObject();
                }
                json.WriteEndObject();
                json.WriteStartObject("allocKiB");
                written.Clear();
                foreach (int t in Top(allocatedBytes, 6))
                {
                    json.WriteNumber(Unique(names[t], written), allocatedBytes[t] >> 10);
                }
                json.WriteEndObject();
                json.WriteString("columns", "calls,ms; threads: ms by cause; allocKiB: first to last call");
            }
            else
            {
                json.WriteBoolean("trimmed", true);
            }

            json.WriteEndObject();
        }

        // The indices of the n largest values, largest first (values are a snapshot: the order is consistent).
        private static int[] Top(long[] values, int n)
        {
            int[] order = new int[values.Length];
            long[] keys = new long[values.Length];
            for (int t = 0; t < values.Length; t++)
            {
                order[t] = t;
                keys[t] = -values[t];
            }

            Array.Sort(keys, order);
            return order.AsSpan(0, Math.Min(n, order.Length)).ToArray();
        }

        // Thread names without the angle brackets the writer would escape, at most 24 characters.
        private static string ShortName(string name)
        {
            name = name.Replace("<", "").Replace(">", "");
            return name.Length > 24 ? name[..24] : name;
        }

        private static string Unique(string name, System.Collections.Generic.List<string> written)
        {
            string unique = name;
            for (int k = 2; written.Contains(unique); k++)
            {
                unique = name + "#" + k;
            }

            written.Add(unique);
            return unique;
        }
    }
'''

# The collector's edits (insertions only), in order; the DMA contract test replays them on the native collector.
COLLECTOR_EDITS = [
    ('''public static partial class EmbeddedPerformanceDiagnostics
{''', '''public static partial class EmbeddedPerformanceDiagnostics
{''' + GUEST_WAITS),
    ('''            json.WriteEndArray(); json.WriteEndObject(); json.WriteEndObject();
        }
        // Strings pass through''', '''            json.WriteEndArray(); json.WriteEndObject();
            GuestWaits.Write(json, stream); // RewindBox (adapt_guest_wait_attribution): last, within the sample's 4000 bytes
            json.WriteEndObject();
        }
        // Strings pass through'''),
]

# (header of the [Svc] method, its call to the Core body, the cause, the return kind)
WRAPPED = [
    ('''        [Svc(0x21)]
        public Result SendSyncRequest(int handle)
        {''', 'SendSyncRequest', 'Ipc', 'Result', 'int handle', 'handle'),
    ('''        [Svc(0x1a)]
        public Result ArbitrateLock(int ownerHandle, [PointerSized] ulong mutexAddress, int requesterHandle)
        {''', 'ArbitrateLock', 'Mutex', 'Result', 'int ownerHandle, ulong mutexAddress, int requesterHandle',
     'ownerHandle, mutexAddress, requesterHandle'),
    ('''        [Svc(0x1c)]
        public Result WaitProcessWideKeyAtomic(
            [PointerSized] ulong mutexAddress,
            [PointerSized] ulong condVarAddress,
            int handle,
            long timeout)
        {''', 'WaitProcessWideKeyAtomic', 'CondVar', 'Result',
     'ulong mutexAddress, ulong condVarAddress, int handle, long timeout', 'mutexAddress, condVarAddress, handle, timeout'),
    ('''        [Svc(0x34)]
        public Result WaitForAddress([PointerSized] ulong address, ArbitrationType type, int value, long timeout)
        {''', 'WaitForAddress', 'Address', 'Result', 'ulong address, ArbitrationType type, int value, long timeout',
     'address, type, value, timeout'),
    ('''        [Svc(0xb)]
        public void SleepThread(long timeout)
        {''', 'SleepThread', 'Sleep', 'void', 'long timeout', 'timeout'),
]


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name

    diagnostics = source / DIAGNOSTICS
    for before, after in COLLECTOR_EDITS:
        once(diagnostics, before, after)

    syscall = source / SYSCALL
    for header, name, kind, returns, parameters, arguments in WRAPPED:
        svc = header.split('\n')[0]
        call = f'{name}Core({arguments})'
        body = (f'return {call};' if returns != 'void' else f'{call};')
        once(syscall, header, f'''{svc}
        public {returns} {name}({_signature(header)})
        {{
            // RewindBox (adapt_guest_wait_attribution): the wait is timed; the call is the one below, unchanged.
            long rbWaitStart = Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Begin();

            try
            {{
                {body}
            }}
            finally
            {{
                Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.End(RbWaitKind(Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Kind.{kind}), rbWaitStart);
            }}
        }}

        private {returns} {name}Core({parameters})
        {{''')
    once(syscall, '''        [Svc(0x21)]
        public Result SendSyncRequest(int handle)
        {''', '''        // RewindBox (adapt_guest_wait_attribution): the waits of a thread of an HLE service's process (not the application)
        // are that service's waits for work (the Horizon services wait through WaitSynchronization), counted apart.
        private static Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Kind RbWaitKind(Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Kind kind)
        {
            return KernelStatic.GetCurrentThread()?.Owner is { IsApplication: false } ? Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Kind.Service : kind;
        }

        [Svc(0x21)]
        public Result SendSyncRequest(int handle)
        {''')
    once(syscall, '''        public Result ReplyAndReceive(out int handleIndex, ReadOnlySpan<int> handles, int replyTargetHandle, long timeout)
        {''', '''        public Result ReplyAndReceive(out int handleIndex, ReadOnlySpan<int> handles, int replyTargetHandle, long timeout)
        {
            // RewindBox (adapt_guest_wait_attribution): an HLE server's wait for requests is timed; the call is unchanged.
            long rbWaitStart = Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Begin();

            try
            {
                return ReplyAndReceiveCore(out handleIndex, handles, replyTargetHandle, timeout);
            }
            finally
            {
                Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.End(Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Kind.Service, rbWaitStart);
            }
        }

        private Result ReplyAndReceiveCore(out int handleIndex, ReadOnlySpan<int> handles, int replyTargetHandle, long timeout)
        {''')
    once(syscall, '''        public Result WaitSynchronization(out int handleIndex, ReadOnlySpan<int> handles, long timeout)
        {''', '''        public Result WaitSynchronization(out int handleIndex, ReadOnlySpan<int> handles, long timeout)
        {
            // RewindBox (adapt_guest_wait_attribution): the wait is timed; the call is the one below, unchanged.
            long rbWaitStart = Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Begin();

            try
            {
                return WaitSynchronizationCore(out handleIndex, handles, timeout);
            }
            finally
            {
                Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.End(RbWaitKind(Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Kind.WaitSync), rbWaitStart);
            }
        }

        private Result WaitSynchronizationCore(out int handleIndex, ReadOnlySpan<int> handles, long timeout)
        {''')

    tracking = source / TRACKING
    once(tracking, '''        public bool VirtualMemoryEvent(ulong address, ulong size, bool write, bool precise, int? exemptId = null, bool guest = false)
        {
            CurrentAccessWrite = write; // RewindBox (adapt_guest_flush_access_kind)
''', '''        public bool VirtualMemoryEvent(ulong address, ulong size, bool write, bool precise, int? exemptId = null, bool guest = false)
        {
            // RewindBox (adapt_guest_wait_attribution): a guest event is timed, and its wait for TrackingLock.
            if (!guest)
            {
                return VirtualMemoryEventCore(address, size, write, precise, exemptId, guest);
            }

            long rbStart = Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Begin();
            t_rbEventStart = rbStart;

            try
            {
                return VirtualMemoryEventCore(address, size, write, precise, exemptId, guest);
            }
            finally
            {
                t_rbEventStart = 0;
                Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.End(Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Kind.Tracking, rbStart);
            }
        }

        [ThreadStatic] private static long t_rbEventStart;

        private bool VirtualMemoryEventCore(ulong address, ulong size, bool write, bool precise, int? exemptId, bool guest)
        {
            CurrentAccessWrite = write; // RewindBox (adapt_guest_flush_access_kind)
''')
    once(tracking, '''            bool shouldThrow = false;

            lock (TrackingLock)
            {
                NonOverlappingRangeList<VirtualRegion> regions = guest ? _guestVirtualRegions : _virtualRegions;''',
         '''            bool shouldThrow = false;

            lock (TrackingLock)
            {
                long rbEventStart = t_rbEventStart;
                if (rbEventStart != 0)
                {
                    // RewindBox (adapt_guest_wait_attribution): the time from the event's start to the lock, once per event (a
                    // nested event on this thread is not timed again).
                    t_rbEventStart = 0;
                    Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Add(
                        Ryujinx.Common.EmbeddedPerformanceDiagnostics.GuestWaits.Kind.TrackingLock,
                        System.Diagnostics.Stopwatch.GetTimestamp() - rbEventStart);
                }

                NonOverlappingRangeList<VirtualRegion> regions = guest ? _guestVirtualRegions : _virtualRegions;''')
    return [diagnostics, syscall, tracking]


def _signature(header):
    # The parameter list of the [Svc] method, attributes included, as written in the header.
    start = header.index('(', header.index('public'))
    end = header.rindex(')')
    return header[start + 1:end]
