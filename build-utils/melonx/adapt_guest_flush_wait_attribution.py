"""Attribution of the waits a thread makes for the GPU before reading back what the GPU wrote (every title).

IPA 856 / Core bf244dc5 (source 1621cc90), Hogwarts Legacy, private journals, pid 4389, heavy gameplay (t >= 55 s,
20.5 FPS median per 5 s window): the two host GPU threads wait for the guest half of the time
(GPU.MainThread in GPFifoDevice.WaitForCommands 55-60 % of the [MeloNX:hot] samples, the render thread idle 46 %),
and the game's own threads wait for each other and for the GPU: <RenderThread_1> spends 13 % of its time in
MultiFenceHolder.WaitForFencesImpl (profile at t = 136 s). The "Vulkan render stages" lines count those host waits:
"sync waits" 8.9 ms per frame (median of 32 gameplay windows; 12.1 ms on IPA 855, 25 windows), the largest stall left
on the frame's critical path (GPU busy 17.6-24.8 ms per frame, 38-51 % of the time). adapt_readback_fence_queue
(phase 3) delayed the guest's syncpoint behind one kind of read-back and took 3 ms of it away without moving the frame
rate; it was withdrawn. What the rest is made of is not in any journal: the waits are BufferModifiedRangeList.
WaitForAndFlushRanges (a guest access to a buffer the GPU modified: Buffer.ExternalFlush, through the memory
tracking) and TextureGroupHandle.Sync (the same for a texture), and they are counted only as a total.

One fact of the path matters here: ExternalFlush aligns the access to the tracking page before it asks for the ranges
(PageAlign), and an iPhone's pages are 16 KiB. A guest access to bytes the GPU never wrote waits for the GPU all the
same when a range the GPU modified shares its page (IPA 856 already printed one such case for a texture: a DMA write
at +1024 of a 512-byte texture, adapt_gpu_flush_attribution).

Change (diagnostics only; no wait, flush, range or sync is changed):
- Buffer.ExternalFlush records, for the thread, the access as the tracking handed it (before PageAlign); cleared in a
  finally.
- BufferModifiedRangeList.WaitForAndFlushRanges times WaitSync and attributes it: the buffer (address, size), the
  waiting thread (its name), the ranges waited for (those modified before the current sync, which the flush then
  copies), how many syncs behind the newest of them is, and whether any of them overlaps the bytes accessed ("page
  sharing" when none does: the wait was paid for a neighbour in the same tracked page).
- TextureGroupHandle.Sync times its WaitSync and attributes it to the texture (format, size, handle offset and size).
- One line per window of about 5 s, taken by the thread whose wait ends the window (after its wait) and written to
  the engine journal by a pool thread (the journal writes its file under its own lock; the waiting thread may still
  hold its buffer's range-list lock): "Guest flush waits over N ms": waits and time, those that found the sync already signalled (under 50 us, not
  attributed), buffer waits on page sharing alone (count, ms), texture waits, syncs behind 1/2/3+, then the four
  signatures (kind, thread, resource) with the most time: waits, ms, longest, fewest syncs behind, page-sharing
  waits, the last access and waited range relative to the resource, and its offset in the tracked page. At most 64
  signatures a window (the rest counted as "other"), at most 240 lines a session.
Cost: two timestamps per wait and a short lock when it is recorded (tens of waits per frame); no allocation but a
signature's first record in a window and the line.

Expected on the device: the lines say which buffers and threads hold the 9-12 ms per frame, whether page sharing is a
large part of it (then a page-aware fix: keeping GPU-written ranges out of pages the guest touches, or flushing them
ahead), and how far behind the waited syncs are (1: the GPU's latest work). Not measured on an iPhone; no frame rate
claim. GpuContext.cs is left alone (adapt_device_critical_trim's gates require that no later adapter edits it).
Rollback: drop this adapter from prepare_embedded.py and ORDER. Fail closed on drift: the three files must be the final
preparation's before it.
"""
import hashlib
from adapt_session import once

BUFFER = 'src/Ryujinx.Graphics.Gpu/Memory/Buffer.cs'
RANGES = 'src/Ryujinx.Graphics.Gpu/Memory/BufferModifiedRangeList.cs'
HANDLE = 'src/Ryujinx.Graphics.Gpu/Image/TextureGroupHandle.cs'
BASELINE = {
    BUFFER: '1ae999b1f6e7ecd724d8ec10c20cf2aa59b2c57709a6c638704f58c4c96874ef',
    RANGES: '94129cf9cdcb552e5e614f4aaf75914f1cbd7e222448e9474025ace69ea36580',
    HANDLE: '815ea44e3263b8c7d49aee6dace4b629f30eb5a0d00d5d4d1bd350ed2e479853',
}

ACCESS_OLD = '''                if (ranges != null)
                {
                    (address, size) = PageAlign(address, size);
                    ranges.WaitForAndFlushRanges(address, size);
                }
'''
ACCESS_NEW = '''                if (ranges != null)
                {
                    // RewindBox (adapt_guest_flush_wait_attribution): the access as the tracking gave it, before the
                    // alignment to the tracking page, for the attribution of a wait below.
                    GuestFlushWaits.SetAccess(address, size);

                    try
                    {
                        (address, size) = PageAlign(address, size);
                        ranges.WaitForAndFlushRanges(address, size);
                    }
                    finally
                    {
                        GuestFlushWaits.ClearAccess();
                    }
                }
'''

WAIT_OLD = '''                _context.Renderer.WaitSync(currentSync + (ulong)highestDiff);
                RemoveRangesAndFlush(overlaps, rangeCount, highestDiff, currentSync, address, endAddress);
'''
WAIT_NEW = '''                // RewindBox (adapt_guest_flush_wait_attribution): the wait, timed and attributed (diagnostics only).
                long waitStart = System.Diagnostics.Stopwatch.GetTimestamp();
                _context.Renderer.WaitSync(currentSync + (ulong)highestDiff);
                GuestFlushWaits.NoteBuffer(_parent, overlaps, rangeCount, currentSync, address, size,
                                           System.Diagnostics.Stopwatch.GetTimestamp() - waitStart);
                RemoveRangesAndFlush(overlaps, rangeCount, highestDiff, currentSync, address, endAddress);
'''

CLASS_ANCHOR = '''            Lock.ExitWriteLock();
        }
    }
}
'''
CLASS_NEW = '''            Lock.ExitWriteLock();
        }
    }

    /// <summary>
    /// RewindBox (adapt_guest_flush_wait_attribution): the waits a thread made for the GPU before reading back what the
    /// GPU wrote (buffers: BufferModifiedRangeList.WaitForAndFlushRanges; textures: TextureGroupHandle.Sync), timed and
    /// attributed per resource and thread; one line per window of about 5 s, taken by the thread whose wait ends the
    /// window and written by a pool thread. Diagnostics only.
    /// </summary>
    static class GuestFlushWaits
    {
        internal const int MaxSignatures = 64;
        internal const int LoggedSignatures = 4;
        internal const int MaxLines = 240;

        // The window a line covers (settable by the host test only).
        internal static long WindowTicks = System.Diagnostics.Stopwatch.Frequency * 5;

        // A wait shorter than this found its sync already signalled: counted, not attributed.
        internal static readonly long ImmediateTicks = System.Diagnostics.Stopwatch.Frequency / 20_000;

        // The access of the thread's current Buffer.ExternalFlush, as the tracking handed it (size 0: none).
        [ThreadStatic]
        private static ulong _accessAddress;
        [ThreadStatic]
        private static ulong _accessSize;

        internal struct Signature
        {
            public bool Texture;
            public ulong Address;
            public ulong Size;
            public string Thread;
            public string Detail;
            public long Count;
            public long Ticks;
            public long MaxTicks;
            public long PageSharing;
            public ulong Behind;
            public ulong AccessOffset;
            public ulong AccessSize;
            public ulong WaitedOffset;
            public ulong WaitedSize;
        }

        private static readonly object _lock = new();
        private static readonly Signature[] _signatures = new Signature[MaxSignatures];
        private static readonly long[] _behind = new long[3];
        private static int _count;
        private static long _waits, _ticks, _immediate, _pageSharing, _pageSharingTicks, _textures, _textureTicks;
        private static long _other, _otherTicks, _windowStart;
        private static int _lines;

        internal static int Lines => _lines;

        internal static void SetAccess(ulong address, ulong size)
        {
            _accessAddress = address;
            _accessSize = size;
        }

        internal static void ClearAccess()
        {
            _accessAddress = 0;
            _accessSize = 0;
        }

        /// <summary>
        /// A buffer wait: the ranges waited for are those modified before the current sync (the flush that follows copies
        /// them all); the access is the one recorded by ExternalFlush, else the range asked for.
        /// </summary>
        internal static void NoteBuffer(Buffer buffer, BufferModifiedRange[] ranges, int rangeCount, ulong currentSync,
                                        ulong address, ulong size, long ticks)
        {
            ulong accessStart = _accessSize != 0 ? _accessAddress : address;
            ulong accessEnd = accessStart + (_accessSize != 0 ? _accessSize : size);
            ulong waitedStart = ulong.MaxValue, waitedEnd = 0, behind = ulong.MaxValue;
            bool touched = false;

            for (int i = 0; i < rangeCount; i++)
            {
                BufferModifiedRange range = ranges[i];
                long diff = (long)(range.SyncNumber - currentSync);

                if (diff >= 0)
                {
                    continue;
                }

                waitedStart = Math.Min(waitedStart, range.Address);
                waitedEnd = Math.Max(waitedEnd, range.EndAddress);
                behind = Math.Min(behind, (ulong)-diff);
                touched |= range.Address < accessEnd && accessStart < range.EndAddress;
            }

            if (waitedEnd == 0)
            {
                return;
            }

            ulong bufferAddress = buffer?.Address ?? waitedStart;
            ulong bufferSize = buffer?.Size ?? waitedEnd - waitedStart;

            Note(false, bufferAddress, bufferSize, null, ticks, behind, !touched, accessStart, accessEnd - accessStart,
                 waitedStart, waitedEnd - waitedStart);
        }

        /// <summary>
        /// A texture wait (TextureGroupHandle.Sync): attributed to the texture, its handle's bytes as the range waited for.
        /// </summary>
        internal static void NoteTexture(global::Ryujinx.Graphics.Gpu.Image.Texture storage, int handleOffset, int handleSize, ulong behind, long ticks)
        {
            ulong address = storage.Range.Count != 0 ? storage.Range.GetSubRange(0).Address : 0;

            Note(true, address, storage.Size, storage, ticks, behind, false, address + (ulong)handleOffset, (ulong)handleSize,
                 address + (ulong)handleOffset, (ulong)handleSize);
        }

        private static void Note(bool texture, ulong address, ulong size, global::Ryujinx.Graphics.Gpu.Image.Texture storage, long ticks, ulong behind,
                                 bool pageSharing, ulong accessStart, ulong accessSize, ulong waitedStart, ulong waitedSize)
        {
            string thread = System.Threading.Thread.CurrentThread.Name ?? "unnamed";
            long stamp = System.Diagnostics.Stopwatch.GetTimestamp();
            string line = null;

            lock (_lock)
            {
                Record(texture, address, size, storage, ticks, behind, pageSharing, accessStart, accessSize, waitedStart,
                       waitedSize, thread);

                if (_windowStart == 0)
                {
                    _windowStart = stamp;
                }
                else if (stamp - _windowStart >= WindowTicks)
                {
                    // This wait ends the window: its line is taken here, under the lock, and written below.
                    line = TakeWindow(stamp);
                }
            }

            NoteGuestFlushWaits(line);
        }

        // The engine journal writes its file synchronously, under its own lock: the line is written by a pool thread,
        // not by the waiting thread, which may still hold the lock of a buffer's range list.
        private static void NoteGuestFlushWaits(string line)
        {
            if (line != null)
            {
                System.Threading.ThreadPool.UnsafeQueueUserWorkItem(
                    static text => Ryujinx.Common.Logging.Logger.Warning?.Print(Ryujinx.Common.Logging.LogClass.Gpu, text),
                    line, preferLocal: false);
            }
        }

        // Under _lock.
        private static void Record(bool texture, ulong address, ulong size, global::Ryujinx.Graphics.Gpu.Image.Texture storage,
                                   long ticks, ulong behind, bool pageSharing, ulong accessStart, ulong accessSize,
                                   ulong waitedStart, ulong waitedSize, string thread)
        {
            _waits++;
            _ticks += ticks;

            if (ticks < ImmediateTicks)
            {
                _immediate++;

                return;
            }

            _behind[behind >= 3 ? 2 : (int)Math.Max(behind, 1) - 1]++;

            if (texture)
            {
                _textures++;
                _textureTicks += ticks;
            }
            else if (pageSharing)
            {
                _pageSharing++;
                _pageSharingTicks += ticks;
            }

            int index = -1;

            for (int i = 0; i < _count; i++)
            {
                ref Signature known = ref _signatures[i];

                if (known.Texture == texture && known.Address == address && known.Size == size &&
                    (ReferenceEquals(known.Thread, thread) || known.Thread == thread))
                {
                    index = i;
                    break;
                }
            }

            if (index < 0)
            {
                if (_count == MaxSignatures)
                {
                    _other++;
                    _otherTicks += ticks;

                    return;
                }

                index = _count++;
                _signatures[index] = new Signature
                {
                    Texture = texture,
                    Address = address,
                    Size = size,
                    Thread = thread,
                    Detail = storage == null ? null : Describe(storage),
                    Behind = ulong.MaxValue,
                };
            }

            ref Signature signature = ref _signatures[index];
            signature.Count++;
            signature.Ticks += ticks;
            signature.MaxTicks = Math.Max(signature.MaxTicks, ticks);
            signature.Behind = Math.Min(signature.Behind, behind);
            signature.PageSharing += pageSharing ? 1 : 0;
            signature.AccessOffset = accessStart - address;
            signature.AccessSize = accessSize;
            signature.WaitedOffset = waitedStart - address;
            signature.WaitedSize = waitedSize;
        }

        private static string Describe(global::Ryujinx.Graphics.Gpu.Image.Texture storage)
        {
            global::Ryujinx.Graphics.Gpu.Image.TextureInfo info = storage.Info;

            return $"{info.FormatInfo.Format} {info.Target} {info.Width}x{info.Height}x{info.DepthOrLayers}";
        }

        // An offset relative to the resource, signed (an access may start before the ranges it is compared with).
        private static string Signed(ulong offset) => (long)offset < 0 ? "-" + (0 - offset) : "+" + offset;

        private static string Ms(long ticks) => (ticks * 1000.0 / System.Diagnostics.Stopwatch.Frequency).ToString("F1",
            System.Globalization.CultureInfo.InvariantCulture);

        /// <summary>
        /// The line of the window that ends now, and a new window from now: nothing for the first window, a window without
        /// a wait or past the session's lines.
        /// </summary>
        internal static string TakeWindow(long now)
        {
            lock (_lock)
            {
                long start = _windowStart;
                _windowStart = now;

                if (start == 0 || _waits == 0 || _lines >= MaxLines)
                {
                    Reset();

                    return null;
                }

                _lines++;
                System.Text.StringBuilder text = new("Guest flush waits over ");
                text.Append((now - start) * 1000 / System.Diagnostics.Stopwatch.Frequency).Append(" ms: ").Append(_waits)
                    .Append(" waits ").Append(Ms(_ticks)).Append(" ms (already signalled ").Append(_immediate)
                    .Append("; buffers sharing only a tracked page with the access ").Append(_pageSharing).Append(' ')
                    .Append(Ms(_pageSharingTicks)).Append(" ms; textures ").Append(_textures).Append(' ').Append(Ms(_textureTicks))
                    .Append(" ms; syncs behind 1/2/3+ ").Append(_behind[0]).Append('/').Append(_behind[1]).Append('/')
                    .Append(_behind[2]).Append("; other ").Append(_other).Append(' ').Append(Ms(_otherTicks)).Append(" ms); top:");

                long page = Math.Max(1, Environment.SystemPageSize);
                Span<int> top = stackalloc int[LoggedSignatures];
                int shown = 0;

                for (int i = 0; i < _count; i++)
                {
                    int at = shown;

                    while (at > 0 && _signatures[top[at - 1]].Ticks < _signatures[i].Ticks)
                    {
                        if (at < LoggedSignatures)
                        {
                            top[at] = top[at - 1];
                        }

                        at--;
                    }

                    if (at < LoggedSignatures)
                    {
                        top[at] = i;
                        shown = Math.Min(LoggedSignatures, shown + 1);
                    }
                }

                for (int i = 0; i < shown; i++)
                {
                    ref Signature s = ref _signatures[top[i]];
                    text.Append(" [").Append(s.Thread).Append(s.Texture ? " texture " + s.Detail : " buffer").Append(" 0x")
                        .Append(s.Address.ToString("x")).Append(" size ").Append(s.Size).Append(": ").Append(s.Count)
                        .Append(" waits ").Append(Ms(s.Ticks)).Append(" ms, longest ").Append(Ms(s.MaxTicks))
                        .Append(" ms, syncs behind ").Append(s.Behind).Append(", page sharing ").Append(s.PageSharing)
                        .Append("; last access ").Append(Signed(s.AccessOffset)).Append(' ').Append(s.AccessSize).Append(" B, waited ")
                        .Append(Signed(s.WaitedOffset)).Append(' ').Append(s.WaitedSize).Append(" B, page offset ")
                        .Append((long)((s.Address + s.AccessOffset) % (ulong)page)).Append(']');
                }

                text.Append(" (adapt_guest_flush_wait_attribution)");
                Reset();

                return text.ToString();
            }
        }

        private static void Reset()
        {
            Array.Clear(_signatures, 0, _count);
            Array.Clear(_behind);
            _count = 0;
            _waits = _ticks = _immediate = _pageSharing = _pageSharingTicks = _textures = _textureTicks = 0;
            _other = _otherTicks = 0;
        }
    }
}
'''

SYNC_OLD = '''            if (diff > 0)
            {
                context.Renderer.WaitSync(sync);
'''
SYNC_NEW = '''            if (diff > 0)
            {
                long waitStart = System.Diagnostics.Stopwatch.GetTimestamp(); // RewindBox (adapt_guest_flush_wait_attribution)
                context.Renderer.WaitSync(sync);
                global::Ryujinx.Graphics.Gpu.Memory.GuestFlushWaits.NoteTexture(_group.Storage, Offset, Size, (ulong)diff,
                    System.Diagnostics.Stopwatch.GetTimestamp() - waitStart);
'''

PAIRS = ((BUFFER, ACCESS_OLD, ACCESS_NEW), (RANGES, WAIT_OLD, WAIT_NEW), (RANGES, CLASS_ANCHOR, CLASS_NEW),
         (HANDLE, SYNC_OLD, SYNC_NEW))


def apply(source):
    paths = {name: source / name for name in BASELINE}
    for name, expected in BASELINE.items():  # empty when the adapter control reverses this adapter
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return list(paths.values())
