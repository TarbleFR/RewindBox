"""Every title, diagnostics only: the guest flush wait line tells reads from writes and names the buffer's last GPU writer.

IPA 858 (private journals, Hogwarts Legacy, pid 6707, Core ad4bc65a). In the heavy areas the game's <RenderThread 1>
waits 1.0 to 3.5 s per 5 s window in BufferModifiedRangeList.WaitForAndFlushRanges (about 10-20 ms a frame, 3 to 4
real waits a frame of 5 to 25 ms each, 92 % of the checks already signalled): the ranges waited for share the 4 KiB
guest page of the access, mostly the latest GPU work (syncs behind 1 to 4), in the same few buffers every frame
(0x1f460f4000 180 KiB, 0x1f3dd2f000 136 KiB, 0x1f549a1000 244 KiB; 288 B to 14 400 B waited). The line
(adapt_guest_flush_wait_attribution) does not say whether the faulting access was a read, a read-back of GPU output that
needs those bytes, or a write into the same page (a dynamic ring the CPU refills beside GPU output), which only shares
the page; nor what wrote the buffer. The next lever depends on it: a read is the GPU's latency, a write may not need
the GPU's bytes at all.

Change (diagnostics only, every title; no wait, flush, range, sync or protection changes):
- MemoryTracking.VirtualMemoryEvent records, per thread, whether the access it signals is a write (CurrentAccessWrite);
- Buffer.SignalModified keeps the stage of the buffer's last GPU modification (LastModifiedStage: copy, compute,
  fragment, transform feedback, with the storage write bits); Buffer.ExternalFlush hands the access kind to the
  attribution with the access range;
- GuestFlushWaits counts the buffer waits by access kind ("buffer accesses written/read W/R (ms/ms)") and each of the
  four heaviest buffer signatures adds "written/read W/R, last GPU writer <stage>".
Same window, same signature limits, same pool-thread write; the per-wait cost is two thread-static reads.

Expected on the device: the Hogwarts heavy windows show whether the 10-20 ms a frame are reads (GPU read-backs:
latency of the host chain) or writes beside GPU output (page sharing: the case for not waiting). Rollback: drop the
adapter from prepare_embedded.py and the plan. Fail closed on drift.
"""
import hashlib

from adapt_session import once

TRACKING = 'src/Ryujinx.Memory/Tracking/MemoryTracking.cs'
BUFFER = 'src/Ryujinx.Graphics.Gpu/Memory/Buffer.cs'
RANGES = 'src/Ryujinx.Graphics.Gpu/Memory/BufferModifiedRangeList.cs'
# The final preparation of Claude dde7f046 (with adapt_draw_wait_priority): the files as the earlier adapters leave them.
BASELINE = {
    TRACKING: '7bc3723e2a7e9b0f56e221b7af77ae54ed29735f488e940c8645466c9f6735cd',
    BUFFER: 'c330e4582f608d8db4228e60c958b3bca3371f958947eac2aa62d738ab059125',
    RANGES: '5ab8210332288574414a7b5e1ac3f91f120edc6de9be954d51dc6cbfc5e00a74',
}

TRACKING_FIELD_OLD = '''    public class MemoryTracking
    {
'''
TRACKING_FIELD_NEW = '''    public class MemoryTracking
    {
        // RewindBox (adapt_guest_flush_access_kind): whether the access this thread signals now is a write (diagnostics: the
        // guest flush wait attribution reads it in Buffer.ExternalFlush).
        [System.ThreadStatic]
        public static bool CurrentAccessWrite;

'''

TRACKING_EVENT_OLD = '''        public bool VirtualMemoryEvent(ulong address, ulong size, bool write, bool precise, int? exemptId = null, bool guest = false)
        {
'''
TRACKING_EVENT_NEW = '''        public bool VirtualMemoryEvent(ulong address, ulong size, bool write, bool precise, int? exemptId = null, bool guest = false)
        {
            CurrentAccessWrite = write; // RewindBox (adapt_guest_flush_access_kind)

'''

BUFFER_STAGE_OLD = '''            TryQueueBackingChange(stage);

            _modifiedRanges.SignalModified(address, size);
'''
BUFFER_STAGE_NEW = '''            TryQueueBackingChange(stage);

            LastModifiedStage = stage; // RewindBox (adapt_guest_flush_access_kind)

            _modifiedRanges.SignalModified(address, size);
'''

BUFFER_FLUSH_OLD = '''            address = maxAddress;
            size = minEndAddress - address;

            _context.Renderer.BackgroundContextAction(() =>
'''
BUFFER_FLUSH_NEW = '''            address = maxAddress;
            size = minEndAddress - address;

            // RewindBox (adapt_guest_flush_access_kind): the kind of the access that called this flush (the tracking's thread).
            bool write = Ryujinx.Memory.Tracking.MemoryTracking.CurrentAccessWrite;

            _context.Renderer.BackgroundContextAction(() =>
'''

BUFFER_SET_OLD = '''                    GuestFlushWaits.SetAccess(address, size);
'''
BUFFER_SET_NEW = '''                    GuestFlushWaits.SetAccess(address, size, write);
'''

BUFFER_FIELD_OLD = '''        private bool _syncActionRegistered;
'''
BUFFER_FIELD_NEW = '''        private bool _syncActionRegistered;
        // RewindBox (adapt_guest_flush_access_kind): the stage of the last GPU modification signalled on this buffer.
        internal BufferStage LastModifiedStage = BufferStage.None;
'''

RANGES_STATE_OLD = '''        [ThreadStatic]
        private static ulong _accessSize;
'''
RANGES_STATE_NEW = '''        [ThreadStatic]
        private static ulong _accessSize;
        // RewindBox (adapt_guest_flush_access_kind): that access was a write.
        [ThreadStatic]
        private static bool _accessWrite;
'''

RANGES_SIGNATURE_OLD = '''            public ulong WaitedOffset;
            public ulong WaitedSize;
        }
'''
RANGES_SIGNATURE_NEW = '''            public ulong WaitedOffset;
            public ulong WaitedSize;
            // RewindBox (adapt_guest_flush_access_kind): buffer waits by access kind, and the buffer's last GPU writer.
            public long Written;
            public long Read;
            public BufferStage Stage;
        }
'''

RANGES_COUNTERS_OLD = '''        private static long _other, _otherTicks, _windowStart;
'''
RANGES_COUNTERS_NEW = '''        private static long _other, _otherTicks, _windowStart;
        // RewindBox (adapt_guest_flush_access_kind): the buffer waits whose access kind is known.
        private static long _written, _writtenTicks, _read, _readTicks;
'''

RANGES_SET_OLD = '''        internal static void SetAccess(ulong address, ulong size)
        {
            _accessAddress = address;
            _accessSize = size;
        }

        internal static void ClearAccess()
        {
            _accessAddress = 0;
            _accessSize = 0;
        }
'''
RANGES_SET_NEW = '''        internal static void SetAccess(ulong address, ulong size, bool write = false)
        {
            _accessAddress = address;
            _accessSize = size;
            _accessWrite = write;
        }

        internal static void ClearAccess()
        {
            _accessAddress = 0;
            _accessSize = 0;
            _accessWrite = false;
        }
'''

RANGES_NOTE_BUFFER_OLD = '''            Note(false, bufferAddress, bufferSize, null, ticks, behind, !touched, accessStart, accessEnd - accessStart,
                 waitedStart, waitedEnd - waitedStart);
'''
RANGES_NOTE_BUFFER_NEW = '''            // RewindBox (adapt_guest_flush_access_kind): 1 read, 2 write, 0 unknown (no access recorded by ExternalFlush).
            int kind = _accessSize != 0 ? (_accessWrite ? 2 : 1) : 0;

            Note(false, bufferAddress, bufferSize, null, ticks, behind, !touched, accessStart, accessEnd - accessStart,
                 waitedStart, waitedEnd - waitedStart, kind, buffer?.LastModifiedStage ?? BufferStage.None);
'''

RANGES_NOTE_OLD = '''        private static void Note(bool texture, ulong address, ulong size, global::Ryujinx.Graphics.Gpu.Image.Texture storage, long ticks, ulong behind,
                                 bool pageSharing, ulong accessStart, ulong accessSize, ulong waitedStart, ulong waitedSize)
        {
'''
RANGES_NOTE_NEW = '''        private static void Note(bool texture, ulong address, ulong size, global::Ryujinx.Graphics.Gpu.Image.Texture storage, long ticks, ulong behind,
                                 bool pageSharing, ulong accessStart, ulong accessSize, ulong waitedStart, ulong waitedSize,
                                 int kind = 0, BufferStage stage = BufferStage.None)
        {
'''

RANGES_RECORD_CALL_OLD = '''                Record(texture, address, size, storage, ticks, behind, pageSharing, accessStart, accessSize, waitedStart,
                       waitedSize, thread);
'''
RANGES_RECORD_CALL_NEW = '''                Record(texture, address, size, storage, ticks, behind, pageSharing, accessStart, accessSize, waitedStart,
                       waitedSize, thread, kind, stage);
'''

RANGES_RECORD_OLD = '''                                   ulong waitedStart, ulong waitedSize, string thread)
        {
            _waits++;
            _ticks += ticks;

            if (ticks < ImmediateTicks)
            {
                _immediate++;

                return;
            }
'''
RANGES_RECORD_NEW = '''                                   ulong waitedStart, ulong waitedSize, string thread, int kind = 0,
                                   BufferStage stage = BufferStage.None)
        {
            _waits++;
            _ticks += ticks;

            if (ticks < ImmediateTicks)
            {
                _immediate++;

                return;
            }

            // RewindBox (adapt_guest_flush_access_kind): the buffer waits by access kind.
            if (kind == 2)
            {
                _written++;
                _writtenTicks += ticks;
            }
            else if (kind == 1)
            {
                _read++;
                _readTicks += ticks;
            }
'''

RANGES_RECORD_TAIL_OLD = '''            signature.WaitedOffset = waitedStart - address;
            signature.WaitedSize = waitedSize;
        }
'''
RANGES_RECORD_TAIL_NEW = '''            signature.WaitedOffset = waitedStart - address;
            signature.WaitedSize = waitedSize;
            signature.Written += kind == 2 ? 1 : 0; // RewindBox (adapt_guest_flush_access_kind)
            signature.Read += kind == 1 ? 1 : 0;
            signature.Stage = stage;
        }

        // RewindBox (adapt_guest_flush_access_kind): the stage name, with the storage access bits.
        private static string StageName(BufferStage stage)
        {
            BufferStage storage = stage & BufferStage.StorageMask;
            string name = (stage & BufferStage.StageMask).ToString();

            return storage == 0 ? name : name + "+" + storage;
        }
'''

RANGES_HEADER_OLD = '''                    .Append(_behind[2]).Append("; other ").Append(_other).Append(' ').Append(Ms(_otherTicks)).Append(" ms); top:");
'''
RANGES_HEADER_NEW = '''                    .Append(_behind[2]).Append("; buffer accesses written/read ").Append(_written).Append('/').Append(_read)
                    .Append(' ').Append(Ms(_writtenTicks)).Append('/').Append(Ms(_readTicks)).Append(" ms") // adapt_guest_flush_access_kind
                    .Append("; other ").Append(_other).Append(' ').Append(Ms(_otherTicks)).Append(" ms); top:");
'''

RANGES_SIGNATURE_TEXT_OLD = '''                        .Append(" ms, syncs behind ").Append(s.Behind).Append(", page sharing ").Append(s.PageSharing)
                        .Append("; last access ")'''
RANGES_SIGNATURE_TEXT_NEW = '''                        .Append(" ms, syncs behind ").Append(s.Behind).Append(", page sharing ").Append(s.PageSharing)
                        .Append(s.Texture ? "" : ", written/read " + s.Written + "/" + s.Read + ", last GPU writer " + StageName(s.Stage))
                        .Append("; last access ")'''

RANGES_RESET_OLD = '''            _other = _otherTicks = 0;
        }
'''
RANGES_RESET_NEW = '''            _other = _otherTicks = 0;
            _written = _writtenTicks = _read = _readTicks = 0; // RewindBox (adapt_guest_flush_access_kind)
        }
'''

RANGES_SUFFIX_OLD = '''                text.Append(" (adapt_guest_flush_wait_attribution)");
'''
RANGES_SUFFIX_NEW = '''                text.Append(" (adapt_guest_flush_wait_attribution, adapt_guest_flush_access_kind)");
'''

PAIRS = (
    (TRACKING, TRACKING_FIELD_OLD, TRACKING_FIELD_NEW),
    (TRACKING, TRACKING_EVENT_OLD, TRACKING_EVENT_NEW),
    (BUFFER, BUFFER_STAGE_OLD, BUFFER_STAGE_NEW),
    (BUFFER, BUFFER_FLUSH_OLD, BUFFER_FLUSH_NEW),
    (BUFFER, BUFFER_SET_OLD, BUFFER_SET_NEW),
    (BUFFER, BUFFER_FIELD_OLD, BUFFER_FIELD_NEW),
    (RANGES, RANGES_STATE_OLD, RANGES_STATE_NEW),
    (RANGES, RANGES_SIGNATURE_OLD, RANGES_SIGNATURE_NEW),
    (RANGES, RANGES_COUNTERS_OLD, RANGES_COUNTERS_NEW),
    (RANGES, RANGES_SET_OLD, RANGES_SET_NEW),
    (RANGES, RANGES_NOTE_BUFFER_OLD, RANGES_NOTE_BUFFER_NEW),
    (RANGES, RANGES_NOTE_OLD, RANGES_NOTE_NEW),
    (RANGES, RANGES_RECORD_CALL_OLD, RANGES_RECORD_CALL_NEW),
    (RANGES, RANGES_RECORD_OLD, RANGES_RECORD_NEW),
    (RANGES, RANGES_RECORD_TAIL_OLD, RANGES_RECORD_TAIL_NEW),
    (RANGES, RANGES_HEADER_OLD, RANGES_HEADER_NEW),
    (RANGES, RANGES_SIGNATURE_TEXT_OLD, RANGES_SIGNATURE_TEXT_NEW),
    (RANGES, RANGES_RESET_OLD, RANGES_RESET_NEW),
    (RANGES, RANGES_SUFFIX_OLD, RANGES_SUFFIX_NEW),
)


def apply(source):
    paths = {name: source / name for name in BASELINE}
    for name, expected in BASELINE.items():  # empty when the adapter control reverses this adapter
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return list(paths.values())
