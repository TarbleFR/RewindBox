"""Pending mirror ranges that no command buffer uses any more are written to the buffer itself (every title).

Measured (the IPA 895 capture 8df1c7cb, Hogwarts Legacy, segment 4; the engine's own bufferMirrors lines, no new
counter): the managed backing of mirror data grows with play time: 16.0 MiB in 704 buffers (9.4 MiB in 27 copies on
the large object heap) at 08:37:57, 32.0 MiB in 1 335 buffers (19.8 MiB in 35) at 08:38:20, 48.0 MiB in 1 661 buffers
(30.5 MiB in 56) at 08:40:30. adapt_mirror_copy_journal was added for that figure; adapt_mirror_pending_pages (not
wired) had named the step it lacked: settle the pending ranges no command buffer uses any more by writing them to the
mapped buffer, which also removes the mirror copies of those ranges at their next binding.

What the code shows (BufferHolder.cs): on a tile-based GPU every host-mapped buffer uses mirrors. A write to a range a
command buffer still uses becomes pending (SetData), and each binding of an overlapping range copies the whole binding
range, read from the mapped buffer and overlaid with the pending bytes, to a staging mirror (TryGetMirror, FillMirror),
again in each command buffer that binds it: mirrors are dropped at every switch (ClearMirrors). A pending range leaves
the list only when that range is written again outside the mirror path, or when a non-mirrored use of the buffer
uploads it (Auto.Get), so it stays pending and is copied again long after the command buffer that used it completed.
Under the Hogwarts Legacy policy (IncrementalArrayDescriptors) the window holding the pending bytes moves only when
nothing is pending and doubles otherwise (PendingWriteSpan), and a large copy is released only at a switch with nothing
pending.

Change (BufferHolder.cs only; Vulkan backend, every title):
- SettleIdleRanges: each pending range that no command buffer still pending uses (nothing in the buffer's usage bitmap,
  which a command buffer clears once it has completed: the condition under which SetData writes the mapped buffer
  directly) is written to the mapped buffer and dropped, at most 32 per call; the converted copies of what was written
  are dropped as after a direct write (SignalWrite), after the loop. What a binding reads does not change.
- at the command buffer switch (ClearMirrors), each buffer that had a mirror or a pending write in that command buffer
  settles its ranges: a pending write now puts the buffer on the pipeline's mirror list (RegisterActiveMirror);
- before a binding builds a mirror (TryGetMirror), the ranges it overlaps are settled; with none left in the range the
  buffer itself is bound, without a staging copy;
- the release of a large copy (Hogwarts Legacy policy, 85 000 bytes or more, nothing pending, no mirror) is shared by
  the switch and that binding (ReleaseSettledCopy);
- a disposed buffer drops its pending ranges, so a settle never writes to released memory (the buffer can stay on the
  mirror list until the switch);
- a settle reads the range list by index (BufferMirrorRangeList.All() is the list itself) from a binary search of the
  first range that ends after the offset, so it walks the ranges without allocating.

What stays: the mirror path (a write to a range in use still becomes pending and is read through mirrors), the upload
of a range in use for write, the windows (PendingWriteSpan, the write and fallback blocks of SetData unchanged), the
small copies (kept for the buffer's life), the release rule (policy and size), MirrorCopyJournal and its lines, the
copy sizes of the other titles.

Not measured: no iPhone has run this code. Expected: the bufferMirrors wholeCopies lines no longer climb with play time
in Hogwarts Legacy (fewer and smaller large-object-heap copies), fewer staging copies and reservations per command
buffer in every title. Graphics fidelity is not validated on a device.

Fail closed: the file must be the one the previous preparation leaves. Rollback: drop this adapter from
prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

HOLDER = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
# The preparation of Core 2ff887839: the file as adapt_hogwarts_frame_budget leaves it.
BASELINE = {
    HOLDER: '2d8ac5a5b2ca707123dabe857a6fe37f0069e36ab86b6e094ec61f21c4b209ea',
}

BIND_OLD = '''            // Is this mirror allowed to exist? Can't be used for write in any in-flight write.
            if (_waitable.IsBufferRangeInUse(offset, size, true))
            {
                // Some of the data is not mirrorable, so upload the whole range.
                ClearMirrors(cbs, offset, size);

                buffer = null;
                return false;
            }

'''
BIND_NEW = '''            // Is this mirror allowed to exist? Can't be used for write in any in-flight write.
            if (_waitable.IsBufferRangeInUse(offset, size, true))
            {
                // Some of the data is not mirrorable, so upload the whole range.
                ClearMirrors(cbs, offset, size);

                buffer = null;
                return false;
            }

            // RewindBox (adapt_mirror_settle): the pending ranges of this binding that no command buffer still pending
            // uses go to the buffer itself first (SetData's direct write). With none left in the range, the buffer is
            // bound as it is: no staging copy of the range in this command buffer, nor in the next ones.
            SettleIdleRanges(offset, size);

            if (!_pendingDataRanges.OverlapsWith(offset, size))
            {
                ReleaseSettledCopy();

                buffer = null;
                return false;
            }

'''

SWITCH_OLD = '''            if (_pendingData != null)
            {
                _mirrors.Clear();
                // The command buffer has switched. Release a large backing array only
                // once staging references and dirty ranges are both gone.
                if (EncodingPolicy.IncrementalArrayDescriptors && _pendingData.Length >= 85000 &&
                    _pendingDataRanges.Count() == 0)
                {
                    if (!_mirrorCopyCountedOut)
                    {
                        MirrorCopyJournal.Removed(_pendingData.Length);
                    }
                    _pendingData = null;
                    _pendingDataOffset = 0;
                }
            }
        }
'''
SWITCH_NEW = '''            if (_pendingData != null)
            {
                _mirrors.Clear();
                // RewindBox (adapt_mirror_settle): the command buffer has switched. The ranges no command buffer still
                // pending uses go to the buffer itself, so the next command buffer binds it without a mirror.
                SettleIdleRanges(0, Size);
                ReleaseSettledCopy();
            }
        }

        /// <summary>
        /// RewindBox (adapt_mirror_settle): the most pending ranges one settle writes to the buffer (their bounds wait on
        /// the stack until their converted copies are dropped); the others wait for the next settle.
        /// </summary>
        private const int MaxSettledRanges = 32;

        /// <summary>
        /// RewindBox (adapt_mirror_settle): writes to the mapped buffer each pending range overlapping offset/size that no
        /// command buffer still pending uses (no use of any kind in the buffer's usage bitmap, which a command buffer
        /// clears once it has completed: the condition under which SetData writes the mapped buffer directly), and drops
        /// it. What a binding reads does not change: those bytes were read through mirrors, they are read from the buffer
        /// itself from now on. A range still in use stays pending.
        /// </summary>
        private unsafe void SettleIdleRanges(int offset, int size)
        {
            // All() is the range list itself, in offset order and without overlaps: read by index, it is walked without
            // allocating.
            if (_pendingData == null || _map == nint.Zero ||
                _pendingDataRanges.All() is not List<BufferMirrorRangeList.Range> ranges || ranges.Count == 0)
            {
                return;
            }

            Span<ulong> settled = stackalloc ulong[MaxSettledRanges];
            int count = 0;
            int end = offset + size;

            // The first range that ends after offset (the ends are in order too): the first one that can overlap.
            int index = 0;
            for (int right = ranges.Count; index < right;)
            {
                int middle = (index + right) >> 1;
                if (ranges[middle].End <= offset)
                {
                    index = middle + 1;
                }
                else
                {
                    right = middle;
                }
            }

            while (index < ranges.Count && count < MaxSettledRanges)
            {
                BufferMirrorRangeList.Range range = ranges[index];

                if (range.Offset >= end)
                {
                    break;
                }

                if (_waitable.IsBufferRangeInUse(range.Offset, range.Size, false))
                {
                    index++;
                    continue;
                }

                // Every pending byte is inside the window.
                _pendingData.AsSpan(range.Offset - _pendingDataOffset, range.Size)
                    .CopyTo(new Span<byte>((void*)(_map + range.Offset), range.Size));
                // The ranges do not overlap: this removes the one at index, and the next one takes its place.
                _pendingDataRanges.Remove(range.Offset, range.Size);
                settled[count++] = ToMirrorKey(range.Offset, range.Size);
            }

            // The converted copies of what was written are dropped, as after SetData's direct write. Last, since dropping
            // one can submit the command buffer (FlushCommandsIfWeightExceeding).
            for (int written = 0; written < count; written++)
            {
                (int settledOffset, int settledSize) = FromMirrorKey(settled[written]);
                SignalWrite(settledOffset, settledSize);
            }
        }

        /// <summary>
        /// The command buffer has switched, or a binding's pending ranges were settled (adapt_mirror_settle). Release a
        /// large backing array only once staging references and dirty ranges are both gone.
        /// </summary>
        private void ReleaseSettledCopy()
        {
            if (_pendingData != null && EncodingPolicy.IncrementalArrayDescriptors && _pendingData.Length >= 85000 &&
                _pendingDataRanges.Count() == 0 && _mirrors.Count == 0)
            {
                if (!_mirrorCopyCountedOut)
                {
                    MirrorCopyJournal.Removed(_pendingData.Length);
                }
                _pendingData = null;
                _pendingDataOffset = 0;
            }
        }
'''

WRITE_OLD = '''                // Tell the graphics device to rebind any constant buffer that overlaps the newly modified range, as it should access a mirror.
                _gd.PipelineInternal.Rebind(_buffer, offset, dataSize);

                return;
'''
WRITE_NEW = '''                // Tell the graphics device to rebind any constant buffer that overlaps the newly modified range, as it should access a mirror.
                _gd.PipelineInternal.Rebind(_buffer, offset, dataSize);

                // RewindBox (adapt_mirror_settle): settled at the end of this command buffer if no command buffer uses the
                // range any more by then, even when nothing binds it before.
                _gd.PipelineInternal.RegisterActiveMirror(this);

                return;
'''

DISPOSE_OLD = '''            if (_pendingData != null && !_mirrorCopyCountedOut)
            {
                _mirrorCopyCountedOut = true;
                MirrorCopyJournal.Removed(_pendingData.Length);
            }

'''
DISPOSE_NEW = '''            if (_pendingData != null && !_mirrorCopyCountedOut)
            {
                _mirrorCopyCountedOut = true;
                MirrorCopyJournal.Removed(_pendingData.Length);
            }

            // RewindBox (adapt_mirror_settle): nothing stays pending in a disposed buffer, so a settle at the command buffer
            // switch (the buffer may still be on the pipeline's mirror list) never writes to released memory.
            _pendingDataRanges.Clear();

'''

PAIRS = (
    (HOLDER, BIND_OLD, BIND_NEW),
    (HOLDER, SWITCH_OLD, SWITCH_NEW),
    (HOLDER, WRITE_OLD, WRITE_NEW),
    (HOLDER, DISPOSE_OLD, DISPOSE_NEW),
)


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return [source / HOLDER]
