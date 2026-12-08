"""Lot 15: paged SOH buffer mirror storage, incremental texture-array attachments, compute binding persistence, and pass-preserving buffer ops.

Scope: every title; no policy flag, no new counter or telemetry.

Observed in IPA 898 live capture c6c448a3574b4f1684331d05eb7cbf2b (Hogwarts Legacy, Core 6e8ce0f6a, iPhone 16 Pro Max):
1. BufferHolder._pendingData LOH churn storm (regression from adapt_mirror_settle releasing >= 85 KB contiguous backing
   on every command-buffer switch): renderDrain jumped ~20x from ~2.3 MiB/s (IPA 895) to 22-48.4 MiB/s (up to 563 MiB in
   11.6 s), LOH grew to 694 MiB with 375-446 MiB of dead LOH fragmentation, managed committed RAM reached 1,053 MiB,
   driving 1-3 background Gen2 GCs every 5 s (gcPause up to 366.7 ms/5s, 1,417 ms stall at t=100s, memoryWarning at 4%
   free device RAM). Hot dynamic buffers allocate a 16 KiB window, double onto LOH (128 KiB -> 3.6 MiB) for sparse
   distant pending ranges, and discard the whole LOH array 5 ms later on CB switch.
2. TextureArray.MoveStorage: clears _attachmentMembers and resets _attachmentMark = -1 on every single bindless pool
   element edit, forcing 262-1,331 full ~3,500-storage HashSet passes per 5 s (921k-997k storages visited, 130-147 ms/5s)
   even though attachment-member passes visit only ~0.05 storages/pass.
3. TextureManager.CommitComputeBindings: unconditionally calls _cpBindingsManager.RebindHost(),
   _context.ExtraArrayBindings.Clear(), and _gpBindingsManager.RebindHost() on every compute dispatch, even during
   consecutive compute bursts (8,333-11,527 dispatches/5s vs ~531 render->compute switches, ~21 dispatches per burst).
4. Render pass restarts on the same framebuffer: 1,630-2,500 per 5 s (1,107-2,417 after DrawIndexed, 92-697 after
   CopyBuffer, 80-150 after ClearBuffer). Read-only SSBOs > 8 KiB (StorageBufferMaxMirrorable = 0x2000, vs 0x20000 for
   vertex/index buffers) fall back to Auto.Get -> ClearMirrors -> EndRenderPass inside DrawIndexed; ClearMirrors did not
   settle idle ranges before UploadPendingData; CopyBuffer and ClearBuffer unconditionally called EndRenderPass even
   when neither buffer range was used or mirrored in the active command buffer.

Changes:
- BufferHolder.cs: store pending mirror writes in 16 KiB SOH chunks rented from ArrayPool<byte>.Shared (allocated only
  for touched pages, tracked by [firstPage..lastPage], returned on settle with an upload-depth guard during
  UploadPendingData). Eliminates all LOH allocations and doubling copies for mirror data while keeping MirrorCopyJournal
  balanced. Settle idle ranges in ClearMirrors(cbs, offset, size) before uploading. Add internal IsRangeUsedIn and
  HasPendingOrMirrors queries.
- TextureArray.cs: maintain _attachmentMembers incrementally across MoveStorage via a small _addedStorages list; flush
  newly entered storages on the attachment-member fast path (applying _quietStages to non-attachments and stageFlags to
  attachments) without walking unchanged non-attachment storages.
- GpuContext.cs, TextureManager.cs, TextureBindingsManager.cs: track LastTextureBindingsManager on GpuContext so
  consecutive compute dispatches (or graphics draws) on the same channel skip redundant RebindHost() and
  ExtraArrayBindings.Clear(), rebinding only on pipeline or channel switches and Rebind(). Also clear cached host
  texture/sampler slots when a TextureBuffer overwrites a binding slot so returning to a regular texture always rebinds.
- DescriptorSetUpdater.cs, PipelineBase.cs: raise read-only StorageBufferMaxMirrorable from 0x2000 (8 KiB) to 0x20000
  (128 KiB, matching vertex/index buffers and aligned via StagingBuffer._resourceAlignment with full ClearMirrors
  fallback). In ClearBuffer and CopyBuffer, when IsMainPipeline && RenderPassActive and the affected buffer range(s)
  have no usage in Cbs and no pending/mirrored ranges, record onto GetPreloadCommandBuffer() instead of EndRenderPass().

Not measured on iPhone; no gain claimed; graphical fidelity not validated on device.
Fail closed: all 7 target files must match Core 6e8ce0f6a prepared bytes. Rollback: drop this adapter from
prepare_embedded.py and ORDER.
"""
import hashlib

from adapt_session import once

BUFFER_HOLDER = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
TEXTURE_ARRAY = 'src/Ryujinx.Graphics.Vulkan/TextureArray.cs'
GPU_CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
TEXTURE_MANAGER = 'src/Ryujinx.Graphics.Gpu/Image/TextureManager.cs'
TEXTURE_BINDINGS = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsManager.cs'
DESCRIPTOR_UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
PIPELINE_BASE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'

# Core 6e8ce0f6a prepared digests.
BASELINE = {
    BUFFER_HOLDER: 'e137d77a372751f70ccafdcd6efdd1842834f54da5b97e94140e943887a2c2fa',
    TEXTURE_ARRAY: '872db274a6b91e66ea0344f9a39d8ba77fde1ab61ee93f85d4bcec8350c96d75',
    GPU_CONTEXT: 'b2b9d0c9df6a31cffe7c0e9195aee6c9352c222a81db722f0edccceb5f99d7de',
    TEXTURE_MANAGER: '1d381655add2765d8fe2520e3caf3adbde4304fb06db2151eaa92644d8897e8e',
    TEXTURE_BINDINGS: '1dda6c3dc770bff14443371c82c9d18e2c0a47deb7b843d691fb9926a5c6e6de',
    DESCRIPTOR_UPDATER: 'a916c46217c78a842ee3aeda11e5542fd66b2e11ec73a4ed317b01e0e374529e',
    PIPELINE_BASE: '3ef73549d1f7177510fbed5dd212155911eaae4462cd79d21c7a08cd821c9d81',
}

# --- 1. BufferHolder.cs: 16 KiB SOH pooled pending pages + settle in ClearMirrors + range queries ---

BH_USING_OLD = '''using Silk.NET.Vulkan;
using System;
using System.Collections.Generic;
'''

BH_USING_NEW = '''using Silk.NET.Vulkan;
using System;
using System.Buffers;
using System.Collections.Generic;
'''

BH_FIELDS_OLD = '''        // Small edits to a large, in-flight buffer initially keep just one movable window.
        // Promote once if simultaneously pending writes cannot fit. Uploads still use contiguous spans.
        private const int MirrorWindowBytes = 16 * 1024;
        private byte[] _pendingData;
        private int _pendingDataOffset;
        private bool _mirrorCopyCountedOut; // RewindBox (adapt_mirror_copy_journal)
        private BufferMirrorRangeList _pendingDataRanges;
        private Dictionary<ulong, StagingBufferReserved> _mirrors;
        private bool _useMirrors;
'''

BH_FIELDS_NEW = '''        // RewindBox (adapt_mirror_pages_and_pass_paths): pending writes for in-flight buffers live in 16 KiB SOH
        // chunks rented from ArrayPool<byte>.Shared, allocated only for touched pages and returned when settled.
        // Eliminates LOH mirror backing arrays and doubling copies while keeping MirrorCopyJournal accounting.
        private const int PendingPageShift = 14;
        private const int PendingPageSize = 1 << PendingPageShift;
        private const int PendingPageMask = PendingPageSize - 1;
        private byte[][] _pendingPages;
        private int _pendingPageCount;
        private int _pendingFirstPage = int.MaxValue;
        private int _pendingLastPage = -1;
        private int _pendingUploadDepth;
        private bool _mirrorCopyCountedOut; // RewindBox (adapt_mirror_copy_journal)
        private BufferMirrorRangeList _pendingDataRanges;
        private Dictionary<ulong, StagingBufferReserved> _mirrors;
        private bool _useMirrors;
'''

BH_PENDING_METHODS_OLD = '''        private Span<byte> PendingWriteSpan(int offset, int length)
        {
            if (_pendingData == null)
            {
                int capacity = EncodingPolicy.IncrementalArrayDescriptors && Size >= 85000
                    ? Math.Min(Size, Math.Max(length, MirrorWindowBytes))
                    : Size >= 85000 && length <= MirrorWindowBytes ? MirrorWindowBytes : Size;
                _pendingData = new byte[capacity];
                _pendingDataOffset = capacity == Size ? 0 : Math.Min(offset, Size - capacity);
                _mirrors ??= new Dictionary<ulong, StagingBufferReserved>();
                MirrorCopyJournal.Added(capacity);
            }
            else if (offset < _pendingDataOffset || offset - _pendingDataOffset > _pendingData.Length - length)
            {
                if (length <= _pendingData.Length && _pendingDataRanges.Count() == 0)
                {
                    _pendingDataOffset = Math.Min(offset, Size - _pendingData.Length);
                }
                else
                {
                    byte[] previous = _pendingData;
                    int start = 0;
                    int capacity = Size;
                    if (EncodingPolicy.IncrementalArrayDescriptors)
                    {
                        int end = Math.Max(offset + length, _pendingDataOffset + previous.Length);
                        start = Math.Min(offset, _pendingDataOffset);
                        capacity = (int)Math.Min(Size, Math.Max(end - start, previous.Length * 2L));
                        start = Math.Min(start, Size - capacity);
                    }

                    byte[] expanded = new byte[capacity];
                    previous.AsSpan().CopyTo(expanded.AsSpan(_pendingDataOffset - start));
                    _pendingData = expanded;
                    _pendingDataOffset = start;
                    MirrorCopyJournal.Added(expanded.Length, previous.Length);
                }
            }

            return _pendingData.AsSpan(offset - _pendingDataOffset, length);
        }

        // TryGetMirror has already checked both a dirty overlap and the GPU write fence.
        // Every dirty byte is inside the window. Read only clean bytes from the mapped buffer.
        private void FillMirror(Span<byte> mapped, int offset, Span<byte> target)
        {
            int start = Math.Max(offset, _pendingDataOffset);
            int end = Math.Min(offset + target.Length, _pendingDataOffset + _pendingData.Length);
            int prefix = start - offset;
            int length = end - start;
            mapped[..prefix].CopyTo(target);
            _pendingDataRanges.FillData(mapped.Slice(prefix, length),
                _pendingData.AsSpan(start - _pendingDataOffset, length), start, target.Slice(prefix, length));
            mapped[(end - offset)..].CopyTo(target[(end - offset)..]);
        }
'''

BH_PENDING_METHODS_NEW = '''        private void WritePendingData(int offset, ReadOnlySpan<byte> data)
        {
            if (_pendingPages == null)
            {
                int totalPages = (int)(((long)Size + PendingPageSize - 1) >> PendingPageShift);
                _pendingPages = new byte[totalPages][];
                _mirrors ??= new Dictionary<ulong, StagingBufferReserved>();
            }

            int remaining = data.Length;
            int srcPos = 0;
            int dstPos = offset;
            int previousBytes = _pendingPageCount * PendingPageSize;
            int newlyRentedBytes = 0;

            while (remaining > 0)
            {
                int pageIndex = dstPos >> PendingPageShift;
                int pageOffset = dstPos & PendingPageMask;
                int chunk = Math.Min(remaining, PendingPageSize - pageOffset);

                byte[] page = _pendingPages[pageIndex];
                if (page == null)
                {
                    page = ArrayPool<byte>.Shared.Rent(PendingPageSize);
                    _pendingPages[pageIndex] = page;
                    _pendingPageCount++;
                    newlyRentedBytes += PendingPageSize;

                    if (pageIndex < _pendingFirstPage)
                    {
                        _pendingFirstPage = pageIndex;
                    }

                    if (pageIndex > _pendingLastPage)
                    {
                        _pendingLastPage = pageIndex;
                    }
                }

                data.Slice(srcPos, chunk).CopyTo(page.AsSpan(pageOffset, chunk));

                srcPos += chunk;
                dstPos += chunk;
                remaining -= chunk;
            }

            if (newlyRentedBytes > 0)
            {
                _mirrorCopyCountedOut = false;
                MirrorCopyJournal.Added(previousBytes + newlyRentedBytes, previousBytes);
            }
        }

        private void CopyPendingTo(int offset, Span<byte> destination)
        {
            int remaining = destination.Length;
            int srcPos = offset;
            int dstPos = 0;

            while (remaining > 0)
            {
                int pageIndex = srcPos >> PendingPageShift;
                int pageOffset = srcPos & PendingPageMask;
                int chunk = Math.Min(remaining, PendingPageSize - pageOffset);

                _pendingPages[pageIndex].AsSpan(pageOffset, chunk).CopyTo(destination.Slice(dstPos, chunk));

                srcPos += chunk;
                dstPos += chunk;
                remaining -= chunk;
            }
        }

        private void ReleasePendingPages()
        {
            if (_pendingPages == null || _pendingPageCount == 0)
            {
                return;
            }

            int heldBytes = _pendingPageCount * PendingPageSize;
            int first = _pendingFirstPage;
            int last = _pendingLastPage;

            for (int i = first; i <= last; i++)
            {
                byte[] page = _pendingPages[i];
                if (page != null)
                {
                    _pendingPages[i] = null;
                    ArrayPool<byte>.Shared.Return(page);
                }
            }

            _pendingPageCount = 0;
            _pendingFirstPage = int.MaxValue;
            _pendingLastPage = -1;

            if (!_mirrorCopyCountedOut)
            {
                _mirrorCopyCountedOut = true;
                MirrorCopyJournal.Removed(heldBytes);
            }
        }

        // TryGetMirror has already checked both a dirty overlap and the GPU write fence.
        // Read clean bytes from the mapped buffer and dirty ranges from the rented SOH pages.
        private void FillMirror(Span<byte> mapped, int offset, Span<byte> target)
        {
            int size = target.Length;
            int endOffset = offset + size;

            if (_pendingDataRanges.All() is not List<BufferMirrorRangeList.Range> ranges || ranges.Count == 0)
            {
                mapped.CopyTo(target);
                return;
            }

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

            int srcOffset = offset;
            int dstOffset = 0;

            for (; index < ranges.Count; index++)
            {
                BufferMirrorRangeList.Range range = ranges[index];
                if (range.Offset >= endOffset)
                {
                    break;
                }

                int baseSize = range.Offset - srcOffset;
                if (baseSize > 0)
                {
                    mapped.Slice(dstOffset, baseSize).CopyTo(target.Slice(dstOffset, baseSize));
                    srcOffset += baseSize;
                    dstOffset += baseSize;
                }

                int modSize = Math.Min(range.End - srcOffset, endOffset - srcOffset);
                if (modSize > 0)
                {
                    CopyPendingTo(srcOffset, target.Slice(dstOffset, modSize));
                    srcOffset += modSize;
                    dstOffset += modSize;
                }
            }

            int baseSizeEnd = endOffset - srcOffset;
            if (baseSizeEnd > 0)
            {
                mapped.Slice(dstOffset, baseSizeEnd).CopyTo(target.Slice(dstOffset, baseSizeEnd));
            }
        }
'''

BH_MIRRORABLE_OLD = '''        public Auto<DisposableBuffer> GetMirrorable(CommandBufferScoped cbs, ref int offset, int size, out bool mirrored)
        {
            if (_pendingData != null && TryGetMirror(cbs, ref offset, size, out Auto<DisposableBuffer> result))
            {
                mirrored = true;
                return result;
            }

            mirrored = false;
            return _buffer;
        }
'''

BH_MIRRORABLE_NEW = '''        public Auto<DisposableBuffer> GetMirrorable(CommandBufferScoped cbs, ref int offset, int size, out bool mirrored)
        {
            if (_pendingPageCount > 0 && TryGetMirror(cbs, ref offset, size, out Auto<DisposableBuffer> result))
            {
                mirrored = true;
                return result;
            }

            mirrored = false;
            return _buffer;
        }
'''

BH_CLEAR_AND_SETTLE_OLD = '''        public void ClearMirrors()
        {
            // Clear mirrors without forcing a flush. This happens when the command buffer is switched,
            // as all reserved areas on the staging buffer are released.

            if (_pendingData != null)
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

        public void ClearMirrors(CommandBufferScoped cbs, int offset, int size)
        {
            // Clear mirrors in the given range, and submit overlapping pending data.

            if (_pendingData != null)
            {
                bool hadMirrors = _mirrors.Count > 0 && RemoveOverlappingMirrors(offset, size);

                if (_pendingDataRanges.Count() != 0)
                {
                    UploadPendingData(cbs, offset, size);
                }

                if (hadMirrors)
                {
                    _gd.PipelineInternal.Rebind(_buffer, offset, size);
                }
            }
        }

        public void UseMirrors()
        {
            _useMirrors = true;
        }

        private void UploadPendingData(CommandBufferScoped cbs, int offset, int size)
        {
            List<BufferMirrorRangeList.Range> ranges = _pendingDataRanges.FindOverlaps(offset, size);

            if (ranges != null)
            {
                // A nested render-pass submission may clear the mirrors while
                // uploading. Keep the data and origin alive for this whole batch.
                byte[] pending = _pendingData;
                int pendingOffset = _pendingDataOffset;
                _pendingDataRanges.Remove(offset, size);

                foreach (BufferMirrorRangeList.Range range in ranges)
                {
                    int rangeOffset = Math.Max(offset, range.Offset);
                    int rangeSize = Math.Min(offset + size, range.End) - rangeOffset;

                    if (_gd.PipelineInternal.CurrentCommandBuffer.CommandBuffer.Handle == cbs.CommandBuffer.Handle)
                    {
                        SetData(rangeOffset, pending.AsSpan(rangeOffset - pendingOffset, rangeSize), cbs, _gd.PipelineInternal.EndRenderPassDelegate, false);
                    }
                    else
                    {
                        SetData(rangeOffset, pending.AsSpan(rangeOffset - pendingOffset, rangeSize), cbs, null, false);
                    }
                }
            }
        }
'''

BH_CLEAR_AND_SETTLE_NEW = '''        public void ClearMirrors()
        {
            // Clear mirrors without forcing a flush. This happens when the command buffer is switched,
            // as all reserved areas on the staging buffer are released.

            if (_pendingPages != null)
            {
                _mirrors.Clear();
                if (_pendingPageCount > 0)
                {
                    // RewindBox (adapt_mirror_settle): the command buffer has switched. The ranges no command buffer still
                    // pending uses go to the buffer itself, so the next command buffer binds it without a mirror.
                    SettleIdleRanges(0, Size);
                    ReleaseSettledCopy();
                }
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
            if (_pendingPageCount == 0 || _map == nint.Zero ||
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

                CopyPendingTo(range.Offset, new Span<byte>((void*)(_map + range.Offset), range.Size));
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
        /// Return rented pending SOH pages to ArrayPool once staging references, dirty ranges, and active uploads are gone.
        /// </summary>
        private void ReleaseSettledCopy()
        {
            if (_pendingPageCount > 0 && _pendingUploadDepth == 0 &&
                _pendingDataRanges.Count() == 0 && _mirrors.Count == 0)
            {
                ReleasePendingPages();
            }
        }

        public void ClearMirrors(CommandBufferScoped cbs, int offset, int size)
        {
            // Clear mirrors in the given range, and submit overlapping pending data.

            if (_pendingPages != null)
            {
                bool hadMirrors = _mirrors.Count > 0 && RemoveOverlappingMirrors(offset, size);

                if (_pendingDataRanges.Count() != 0)
                {
                    // RewindBox (adapt_mirror_pages_and_pass_paths): settle idle ranges directly to the mapped buffer
                    // before falling back to GPU uploads that may end the active render pass.
                    SettleIdleRanges(offset, size);

                    if (_pendingDataRanges.Count() != 0)
                    {
                        UploadPendingData(cbs, offset, size);
                    }

                    ReleaseSettledCopy();
                }

                if (hadMirrors)
                {
                    _gd.PipelineInternal.Rebind(_buffer, offset, size);
                }
            }
        }

        public void UseMirrors()
        {
            _useMirrors = true;
        }

        internal bool IsRangeUsedIn(CommandBufferScoped cbs, int offset, int size)
        {
            if (offset >= Size || size <= 0)
            {
                return false;
            }

            int clampedSize = Math.Min(size, Size - offset);
            return _buffer.HasCommandBufferDependency(cbs) &&
                _waitable.IsBufferRangeInUse(cbs.CommandBufferIndex, offset, clampedSize);
        }

        internal bool HasPendingOrMirrors(int offset, int size)
        {
            return _pendingPages != null &&
                (_pendingDataRanges.OverlapsWith(offset, size) || _mirrors.Count > 0);
        }

        private void UploadPendingData(CommandBufferScoped cbs, int offset, int size)
        {
            List<BufferMirrorRangeList.Range> ranges = _pendingDataRanges.FindOverlaps(offset, size);

            if (ranges != null)
            {
                // A nested render-pass submission may clear the mirrors while
                // uploading. Keep the rented pages alive for this whole batch.
                _pendingDataRanges.Remove(offset, size);
                _pendingUploadDepth++;
                byte[] scratch = null;

                try
                {
                    foreach (BufferMirrorRangeList.Range range in ranges)
                    {
                        int rangeOffset = Math.Max(offset, range.Offset);
                        int rangeSize = Math.Min(offset + size, range.End) - rangeOffset;

                        if (rangeSize <= 0)
                        {
                            continue;
                        }

                        int startPage = rangeOffset >> PendingPageShift;
                        int endPage = (rangeOffset + rangeSize - 1) >> PendingPageShift;
                        ReadOnlySpan<byte> span;

                        if (startPage == endPage)
                        {
                            span = _pendingPages[startPage].AsSpan(rangeOffset & PendingPageMask, rangeSize);
                        }
                        else
                        {
                            if (scratch == null || scratch.Length < rangeSize)
                            {
                                if (scratch != null)
                                {
                                    ArrayPool<byte>.Shared.Return(scratch);
                                }

                                scratch = ArrayPool<byte>.Shared.Rent(rangeSize);
                            }

                            CopyPendingTo(rangeOffset, scratch.AsSpan(0, rangeSize));
                            span = scratch.AsSpan(0, rangeSize);
                        }

                        if (_gd.PipelineInternal.CurrentCommandBuffer.CommandBuffer.Handle == cbs.CommandBuffer.Handle)
                        {
                            SetData(rangeOffset, span, cbs, _gd.PipelineInternal.EndRenderPassDelegate, false);
                        }
                        else
                        {
                            SetData(rangeOffset, span, cbs, null, false);
                        }
                    }
                }
                finally
                {
                    if (scratch != null)
                    {
                        ArrayPool<byte>.Shared.Return(scratch);
                    }

                    _pendingUploadDepth--;
                }
            }
        }
'''

BH_SETDATA_OLD = '''                    if (_pendingData != null)
                    {
                        bool removed = _pendingDataRanges.Remove(offset, dataSize);
                        if (RemoveOverlappingMirrors(offset, dataSize) || removed)
                        {
                            // If any mirrors were removed, rebind the buffer range.
                            _gd.PipelineInternal.Rebind(_buffer, offset, dataSize);
                        }
                    }

                    SignalWrite(offset, dataSize);

                    return;
                }
            }

            // If the buffer does not have an in-flight write (including an inline update), then upload data to a pendingCopy.
            if (allowMirror && !_waitable.IsBufferRangeInUse(offset, dataSize, true))
            {
                data[..dataSize].CopyTo(PendingWriteSpan(offset, dataSize));
                _pendingDataRanges.Add(offset, dataSize);

                // Remove any overlapping mirrors.
                RemoveOverlappingMirrors(offset, dataSize);

                // Tell the graphics device to rebind any constant buffer that overlaps the newly modified range, as it should access a mirror.
                _gd.PipelineInternal.Rebind(_buffer, offset, dataSize);

                // RewindBox (adapt_mirror_settle): settled at the end of this command buffer if no command buffer uses the
                // range any more by then, even when nothing binds it before.
                _gd.PipelineInternal.RegisterActiveMirror(this);

                return;
            }

            if (_pendingData != null)
            {
                _pendingDataRanges.Remove(offset, dataSize);
                if (RemoveOverlappingMirrors(offset, dataSize))
                {
                    _gd.PipelineInternal.Rebind(_buffer, offset, dataSize);
                }
            }
'''

BH_SETDATA_NEW = '''                    if (_pendingPages != null)
                    {
                        bool removed = _pendingDataRanges.Remove(offset, dataSize);
                        if (RemoveOverlappingMirrors(offset, dataSize) || removed)
                        {
                            // If any mirrors were removed, rebind the buffer range.
                            _gd.PipelineInternal.Rebind(_buffer, offset, dataSize);
                        }

                        if (removed)
                        {
                            ReleaseSettledCopy();
                        }
                    }

                    SignalWrite(offset, dataSize);

                    return;
                }
            }

            // If the buffer does not have an in-flight write (including an inline update), then upload data to a pendingCopy.
            if (allowMirror && !_waitable.IsBufferRangeInUse(offset, dataSize, true))
            {
                WritePendingData(offset, data[..dataSize]);
                _pendingDataRanges.Add(offset, dataSize);

                // Remove any overlapping mirrors.
                RemoveOverlappingMirrors(offset, dataSize);

                // Tell the graphics device to rebind any constant buffer that overlaps the newly modified range, as it should access a mirror.
                _gd.PipelineInternal.Rebind(_buffer, offset, dataSize);

                // RewindBox (adapt_mirror_settle): settled at the end of this command buffer if no command buffer uses the
                // range any more by then, even when nothing binds it before.
                _gd.PipelineInternal.RegisterActiveMirror(this);

                return;
            }

            if (_pendingPages != null)
            {
                bool removed = _pendingDataRanges.Remove(offset, dataSize);
                if (RemoveOverlappingMirrors(offset, dataSize))
                {
                    _gd.PipelineInternal.Rebind(_buffer, offset, dataSize);
                }

                if (removed)
                {
                    ReleaseSettledCopy();
                }
            }
'''

BH_DISPOSE_OLD = '''        public void Dispose()
        {
            // RewindBox (adapt_mirror_copy_journal): this buffer's managed copy, if it has one, is counted out once.
            if (_pendingData != null && !_mirrorCopyCountedOut)
            {
                _mirrorCopyCountedOut = true;
                MirrorCopyJournal.Removed(_pendingData.Length);
            }

            // RewindBox (adapt_mirror_settle): nothing stays pending in a disposed buffer, so a settle at the command buffer
            // switch (the buffer may still be on the pipeline's mirror list) never writes to released memory.
            _pendingDataRanges.Clear();
'''

BH_DISPOSE_NEW = '''        public void Dispose()
        {
            // RewindBox (adapt_mirror_pages_and_pass_paths): return any rented SOH mirror pages and count them out once.
            ReleasePendingPages();
            _pendingPages = null;

            // RewindBox (adapt_mirror_settle): nothing stays pending in a disposed buffer, so a settle at the command buffer
            // switch (the buffer may still be on the pipeline's mirror list) never writes to released memory.
            _pendingDataRanges.Clear();
'''

# --- 2. TextureArray.cs: incremental _attachmentMembers across MoveStorage ---

TA_FIELD_OLD = '''        private List<TextureStorage> _attachmentMembers;
        private long _attachmentMark = -1;
'''

TA_FIELD_NEW = '''        private List<TextureStorage> _attachmentMembers;
        private List<TextureStorage> _addedStorages;
        private long _attachmentMark = -1;
'''

TA_MOVE_AND_DIRTY_OLD = '''        // RewindBox (adapt_array_storage_counts): one element moved from `previous` to `current` (either may be null).
        private void MoveStorage(TextureStorage previous, TextureStorage current)
        {
            // RewindBox (adapt_array_attachment_members): the set changes; the next pass is a full one.
            _attachmentMembers?.Clear();
            _attachmentMark = -1;

            if (previous != null && _storageCounts.TryGetValue(previous, out int count))
            {
                if (count <= 1)
                {
                    _storageCounts.Remove(previous);
                    _storages.Remove(previous);
                }
                else
                {
                    _storageCounts[previous] = count - 1;
                }
            }

            if (current != null)
            {
                ref int slot = ref CollectionsMarshal.GetValueRefOrAddDefault(_storageCounts, current, out bool exists);
                slot++;

                if (!exists)
                {
                    _storages.Add(current);
                }
            }
        }

        private void SetDirty(bool storageChanged)
        {
            _cachedCommandBufferIndex = -1;

            if (storageChanged)
            {
                // Drop removed resources now, even if no further draw follows.
                // Retain only the set's bounded capacity for the next update.
                _storages?.Clear();
                _storagesDirty = true;
                _storageCountsValid = false; // RewindBox (adapt_array_storage_counts)
                _attachmentMembers?.Clear(); // RewindBox (adapt_array_attachment_members): the next pass is a full one
                _attachmentMark = -1;
            }

            SetDirty(_gd, isImage: false);
        }
'''

TA_MOVE_AND_DIRTY_NEW = '''        // RewindBox (adapt_array_storage_counts, adapt_mirror_pages_and_pass_paths): one element moved from
        // `previous` to `current` (either may be null). Keep _attachmentMembers incremental so a small bindless edit
        // does not force walking every unchanged non-attachment storage on the next barrier pass.
        private void MoveStorage(TextureStorage previous, TextureStorage current)
        {
            bool trackAttachments = _attachmentMembers != null && _attachmentMark >= 0;

            if (previous != null && _storageCounts.TryGetValue(previous, out int count))
            {
                if (count <= 1)
                {
                    _storageCounts.Remove(previous);
                    _storages.Remove(previous);

                    if (trackAttachments)
                    {
                        if (previous.AttachmentUsed)
                        {
                            _attachmentMembers.Remove(previous);
                        }

                        if (_addedStorages != null && _addedStorages.Count > 0)
                        {
                            _addedStorages.Remove(previous);
                        }
                    }
                }
                else
                {
                    _storageCounts[previous] = count - 1;
                }
            }

            if (current != null)
            {
                ref int slot = ref CollectionsMarshal.GetValueRefOrAddDefault(_storageCounts, current, out bool exists);
                slot++;

                if (!exists)
                {
                    _storages.Add(current);

                    if (trackAttachments)
                    {
                        (_addedStorages ??= []).Add(current);
                    }
                }
            }
        }

        private void SetDirty(bool storageChanged)
        {
            _cachedCommandBufferIndex = -1;

            if (storageChanged)
            {
                // Drop removed resources now, even if no further draw follows.
                // Retain only the set's bounded capacity for the next update.
                _storages?.Clear();
                _storagesDirty = true;
                _storageCountsValid = false; // RewindBox (adapt_array_storage_counts)
                _attachmentMembers?.Clear(); // RewindBox (adapt_array_attachment_members): the next pass is a full one
                _addedStorages?.Clear();
                _attachmentMark = -1;
            }

            SetDirty(_gd, isImage: false);
        }
'''

TA_BARRIERS_OLD = '''            // RewindBox (adapt_array_attachment_members): a storage never stored or loaded as an attachment has no
            // modification and no covered read, and the full passes over this unchanged set gave it these stages: its call
            // would change nothing. The storages that were attachments at the last full pass are called alone, in the set's
            // order, while none of the set's storages has become an attachment since.
            if (sameSet && (stageFlags & ~_quietStages) == 0 && MembersUnpromoted())
            {
                List<TextureStorage> members = _attachmentMembers;

                for (int i = 0; i < members.Count; i++)
                {
                    members[i].QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                }

                _barrierStages = epoch == _barrierEpoch ? _barrierStages | stageFlags : stageFlags;
                _barrierEpoch = epoch;
                _memberPasses++;
                _memberStorages += members.Count;
                _barrierTicks += System.Diagnostics.Stopwatch.GetTimestamp() - passStart;
                return;
            }
'''

TA_BARRIERS_NEW = '''            // RewindBox (adapt_array_attachment_members, adapt_mirror_pages_and_pass_paths): a storage never stored or
            // loaded as an attachment has no modification and no covered read, and the full passes gave it _quietStages.
            // Incremental MoveStorage additions are brought up to date here (attachments get stageFlags and join
            // _attachmentMembers; non-attachments record _quietStages) without walking unchanged non-attachments.
            if (_storages != null && !_storagesDirty && (stageFlags & ~_quietStages) == 0 &&
                (_addedStorages == null || _addedStorages.Count == 0 || _addedStorages.Count < _storages.Count) && MembersUnpromoted())
            {
                List<TextureStorage> members = _attachmentMembers;
                int existingCount = members.Count;
                int visited = existingCount;

                for (int i = 0; i < existingCount; i++)
                {
                    members[i].QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                }

                if (_addedStorages != null && _addedStorages.Count > 0)
                {
                    int addedCount = _addedStorages.Count;
                    visited += addedCount;

                    for (int i = 0; i < addedCount; i++)
                    {
                        TextureStorage added = _addedStorages[i];

                        if (added.AttachmentUsed)
                        {
                            added.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                            members.Add(added);
                        }
                        else
                        {
                            added.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, _quietStages);
                        }
                    }

                    _addedStorages.Clear();
                }

                _barrierStages = sameSet && epoch == _barrierEpoch ? _barrierStages | stageFlags : stageFlags;
                _barrierEpoch = epoch;
                _storageSetChanged = false;
                _memberPasses++;
                _memberStorages += visited;
                _barrierTicks += System.Diagnostics.Stopwatch.GetTimestamp() - passStart;
                return;
            }
'''

TA_FULLPASS_CLEAR_OLD = '''            // RewindBox (adapt_array_attachment_members): the storages that were attachments, in the set's order.
            List<TextureStorage> attachmentMembers = _attachmentMembers ??= [];
            attachmentMembers.Clear();
'''

TA_FULLPASS_CLEAR_NEW = '''            // RewindBox (adapt_array_attachment_members): the storages that were attachments, in the set's order.
            List<TextureStorage> attachmentMembers = _attachmentMembers ??= [];
            attachmentMembers.Clear();
            _addedStorages?.Clear();
'''

TA_RELEASE_OLD = '''            _disposedMembers?.Clear();
            _lease?.Dispose();
'''

TA_RELEASE_NEW = '''            _disposedMembers?.Clear();
            _addedStorages?.Clear();
            _lease?.Dispose();
'''

# --- 3. GpuContext.cs, TextureManager.cs, TextureBindingsManager.cs: compute/graphics binding persistence ---

GC_OWNER_OLD = '''        // RewindBox (adapt_array_bind_dedup): what each extra set slot of the backend holds.
        internal readonly Image.ExtraArrayBindingTable ExtraArrayBindings = new();
'''

GC_OWNER_NEW = '''        // RewindBox (adapt_array_bind_dedup): what each extra set slot of the backend holds.
        internal readonly Image.ExtraArrayBindingTable ExtraArrayBindings = new();

        // RewindBox (adapt_mirror_pages_and_pass_paths): the bindings manager (pipeline and channel) that last
        // populated texture, image and extra-array slots on the single host pipeline.
        internal Image.TextureBindingsManager LastTextureBindingsManager;
'''

TM_COMMIT_OLD = '''        public bool CommitComputeBindings(ShaderSpecializationState specState)
        {
            using var gpuWork = PD.Track(PD.Work.Bindings);
            // Every time we switch between graphics and compute work,
            // we must rebind everything.
            // Since compute work happens less often, we always do that
            // before and after the compute dispatch.

            _texturePoolCache.Tick();
            _samplerPoolCache.Tick();

            // RewindBox (adapt_compute_switch_bindings): the other pipeline overwrote the backend's binding slots; the
            // resolved bindings stay valid and are re-sent, not looked up again.
            _cpBindingsManager.RebindHost();
            _context.ExtraArrayBindings.Clear();
            bool result = _cpBindingsManager.CommitBindings(specState);
            _gpBindingsManager.RebindHost();
            _context.ExtraArrayBindings.Clear();

            return result;
        }

        /// <summary>
        /// Commits bindings on the graphics pipeline.
        /// </summary>
        /// <param name="specState">Specialization state for the bound shader</param>
        /// <param name="scaleMismatch">True if there is a scale mismatch in the render targets, indicating they must be re-evaluated</param>
        /// <returns>True if all bound textures match the current shader specialization state, false otherwise</returns>
        public bool CommitGraphicsBindings(ShaderSpecializationState specState, out bool scaleMismatch)
        {
            using var gpuWork = PD.Track(PD.Work.Bindings);
            _texturePoolCache.Tick();
            _samplerPoolCache.Tick();

            bool result = _gpBindingsManager.CommitBindings(specState);

            scaleMismatch = UpdateRenderTargets();

            return result;
        }
'''

TM_COMMIT_NEW = '''        public bool CommitComputeBindings(ShaderSpecializationState specState)
        {
            using var gpuWork = PD.Track(PD.Work.Bindings);
            _texturePoolCache.Tick();
            _samplerPoolCache.Tick();

            // RewindBox (adapt_mirror_pages_and_pass_paths): consecutive compute dispatches on the same channel keep
            // their host texture, image and extra-array slots; only a pipeline or channel switch overwrote them.
            if (!ReferenceEquals(_context.LastTextureBindingsManager, _cpBindingsManager))
            {
                _cpBindingsManager.RebindHost();
                _context.ExtraArrayBindings.Clear();
                _context.LastTextureBindingsManager = _cpBindingsManager;
            }

            return _cpBindingsManager.CommitBindings(specState);
        }

        /// <summary>
        /// Commits bindings on the graphics pipeline.
        /// </summary>
        /// <param name="specState">Specialization state for the bound shader</param>
        /// <param name="scaleMismatch">True if there is a scale mismatch in the render targets, indicating they must be re-evaluated</param>
        /// <returns>True if all bound textures match the current shader specialization state, false otherwise</returns>
        public bool CommitGraphicsBindings(ShaderSpecializationState specState, out bool scaleMismatch)
        {
            using var gpuWork = PD.Track(PD.Work.Bindings);
            _texturePoolCache.Tick();
            _samplerPoolCache.Tick();

            if (!ReferenceEquals(_context.LastTextureBindingsManager, _gpBindingsManager))
            {
                _gpBindingsManager.RebindHost();
                _context.ExtraArrayBindings.Clear();
                _context.LastTextureBindingsManager = _gpBindingsManager;
            }

            bool result = _gpBindingsManager.CommitBindings(specState);

            scaleMismatch = UpdateRenderTargets();

            return result;
        }
'''

TM_REBIND_OLD = '''        public void Rebind()
        {
            _gpBindingsManager.Rebind();
            _context.ExtraArrayBindings.Clear();
'''

TM_REBIND_NEW = '''        public void Rebind()
        {
            _gpBindingsManager.Rebind();
            _cpBindingsManager.RebindHost();
            _context.ExtraArrayBindings.Clear();
            _context.LastTextureBindingsManager = null;
'''

TBM_TEXBUF_OLD = '''                    _channel.BufferManager.SetBufferTextureStorage(stage, hostTexture, texture.Range, bindingInfo, false);

                    // Cache is not used for buffer texture, it must always rebind.
                    state.CachedTexture = null;
'''

TBM_TEXBUF_NEW = '''                    _channel.BufferManager.SetBufferTextureStorage(stage, hostTexture, texture.Range, bindingInfo, false);

                    // Cache is not used for buffer texture, it must always rebind (and clear the cached host slot so a
                    // subsequent regular texture on the same binding re-sends to the backend).
                    state.CachedTexture = null;
                    state.Texture = null;
                    state.Sampler = null;
'''

TBM_IMGBUF_OLD = '''                    _channel.BufferManager.SetBufferTextureStorage(stage, hostTexture, texture.Range, bindingInfo, true);

                    // Cache is not used for buffer texture, it must always rebind.
                    state.CachedTexture = null;
'''

TBM_IMGBUF_NEW = '''                    _channel.BufferManager.SetBufferTextureStorage(stage, hostTexture, texture.Range, bindingInfo, true);

                    // Cache is not used for buffer texture, it must always rebind (and clear the cached host slot so a
                    // subsequent regular image on the same binding re-sends to the backend).
                    state.CachedTexture = null;
                    state.Texture = null;
'''

# --- 4. DescriptorSetUpdater.cs + PipelineBase.cs: read-only SSBO mirror limit & preload ClearBuffer/CopyBuffer ---

DSU_MIRROR_OLD = '''        private const ulong StorageBufferMaxMirrorable = 0x2000;
'''

DSU_MIRROR_NEW = '''        // RewindBox (adapt_mirror_pages_and_pass_paths): match VertexBufferMaxMirrorable / IndexBufferMaxMirrorable
        // (128 KiB) for read-only SSBOs so pending writes mirror into StagingBuffer instead of ending the render pass.
        private const ulong StorageBufferMaxMirrorable = 0x20000;
'''

PB_CLEARBUF_OLD = '''        public void ClearBuffer(BufferHandle destination, int offset, int size, uint value)
        {
            EndRenderPass();

            Buffer dst = Gd.BufferManager.GetBuffer(CommandBuffer, destination, offset, size, true).Get(Cbs, offset, size, true).Value;

            BufferHolder.InsertBufferBarrier(
                Gd,
                Cbs.CommandBuffer,
                dst,
                BufferHolder.DefaultAccessFlags,
                AccessFlags.TransferWriteBit,
                PipelineStageFlags.AllCommandsBit,
                PipelineStageFlags.TransferBit,
                offset,
                size);

            Gd.Api.CmdFillBuffer(CommandBuffer, dst, (ulong)offset, (ulong)size, value);

            BufferHolder.InsertBufferBarrier(
                Gd,
                Cbs.CommandBuffer,
                dst,
                AccessFlags.TransferWriteBit,
                BufferHolder.DefaultAccessFlags,
                PipelineStageFlags.TransferBit,
                PipelineStageFlags.AllCommandsBit,
                offset,
                size);
        }
'''

PB_CLEARBUF_NEW = '''        public void ClearBuffer(BufferHandle destination, int offset, int size, uint value)
        {
            CommandBufferScoped targetCbs = Cbs;
            BufferHolder dstHolder = IsMainPipeline && RenderPassActive && Gd.PipelineInternal != null
                ? Gd.BufferManager.GetBufferIdentity(destination)
                : null;

            // RewindBox (adapt_mirror_pages_and_pass_paths): if the destination range has not been used or mirrored in
            // the current command buffer, record the fill on the preload command buffer (submitted before Cbs) instead
            // of ending and restarting the active render pass.
            if (dstHolder != null &&
                !dstHolder.IsRangeUsedIn(Cbs, offset, size) &&
                !dstHolder.HasPendingOrMirrors(offset, size))
            {
                targetCbs = Gd.PipelineInternal.GetPreloadCommandBuffer();
            }
            else
            {
                EndRenderPass();
            }

            Buffer dst = Gd.BufferManager.GetBuffer(targetCbs.CommandBuffer, destination, offset, size, true).Get(targetCbs, offset, size, true).Value;

            BufferHolder.InsertBufferBarrier(
                Gd,
                targetCbs.CommandBuffer,
                dst,
                BufferHolder.DefaultAccessFlags,
                AccessFlags.TransferWriteBit,
                PipelineStageFlags.AllCommandsBit,
                PipelineStageFlags.TransferBit,
                offset,
                size);

            Gd.Api.CmdFillBuffer(targetCbs.CommandBuffer, dst, (ulong)offset, (ulong)size, value);

            BufferHolder.InsertBufferBarrier(
                Gd,
                targetCbs.CommandBuffer,
                dst,
                AccessFlags.TransferWriteBit,
                BufferHolder.DefaultAccessFlags,
                PipelineStageFlags.TransferBit,
                PipelineStageFlags.AllCommandsBit,
                offset,
                size);
        }
'''

PB_COPYBUF_OLD = '''        public void CopyBuffer(BufferHandle source, BufferHandle destination, int srcOffset, int dstOffset, int size)
        {
            EndRenderPass();

            Auto<DisposableBuffer> src = Gd.BufferManager.GetBuffer(CommandBuffer, source, srcOffset, size, false);
            Auto<DisposableBuffer> dst = Gd.BufferManager.GetBuffer(CommandBuffer, destination, dstOffset, size, true);

            BufferHolder.Copy(Gd, Cbs, src, dst, srcOffset, dstOffset, size);
        }
'''

PB_COPYBUF_NEW = '''        public void CopyBuffer(BufferHandle source, BufferHandle destination, int srcOffset, int dstOffset, int size)
        {
            CommandBufferScoped targetCbs = Cbs;

            // RewindBox (adapt_mirror_pages_and_pass_paths): when neither source nor destination range has been used or
            // mirrored in Cbs, record the buffer copy on the preload command buffer (submitted before Cbs) to preserve
            // the active render pass.
            if (IsMainPipeline && RenderPassActive && Gd.PipelineInternal != null)
            {
                BufferHolder srcHolder = Gd.BufferManager.GetBufferIdentity(source);
                BufferHolder dstHolder = Gd.BufferManager.GetBufferIdentity(destination);

                if (srcHolder != null &&
                    dstHolder != null &&
                    !srcHolder.IsRangeUsedIn(Cbs, srcOffset, size) &&
                    !dstHolder.IsRangeUsedIn(Cbs, dstOffset, size) &&
                    !srcHolder.HasPendingOrMirrors(srcOffset, size) &&
                    !dstHolder.HasPendingOrMirrors(dstOffset, size))
                {
                    targetCbs = Gd.PipelineInternal.GetPreloadCommandBuffer();
                }
                else
                {
                    EndRenderPass();
                }
            }
            else
            {
                EndRenderPass();
            }

            Auto<DisposableBuffer> src = Gd.BufferManager.GetBuffer(targetCbs.CommandBuffer, source, srcOffset, size, false);
            Auto<DisposableBuffer> dst = Gd.BufferManager.GetBuffer(targetCbs.CommandBuffer, destination, dstOffset, size, true);

            BufferHolder.Copy(Gd, targetCbs, src, dst, srcOffset, dstOffset, size);
        }
'''

PAIRS = (
    (BUFFER_HOLDER, BH_USING_OLD, BH_USING_NEW),
    (BUFFER_HOLDER, BH_FIELDS_OLD, BH_FIELDS_NEW),
    (BUFFER_HOLDER, BH_PENDING_METHODS_OLD, BH_PENDING_METHODS_NEW),
    (BUFFER_HOLDER, BH_MIRRORABLE_OLD, BH_MIRRORABLE_NEW),
    (BUFFER_HOLDER, BH_CLEAR_AND_SETTLE_OLD, BH_CLEAR_AND_SETTLE_NEW),
    (BUFFER_HOLDER, BH_SETDATA_OLD, BH_SETDATA_NEW),
    (BUFFER_HOLDER, BH_DISPOSE_OLD, BH_DISPOSE_NEW),
    (TEXTURE_ARRAY, TA_FIELD_OLD, TA_FIELD_NEW),
    (TEXTURE_ARRAY, TA_MOVE_AND_DIRTY_OLD, TA_MOVE_AND_DIRTY_NEW),
    (TEXTURE_ARRAY, TA_BARRIERS_OLD, TA_BARRIERS_NEW),
    (TEXTURE_ARRAY, TA_FULLPASS_CLEAR_OLD, TA_FULLPASS_CLEAR_NEW),
    (TEXTURE_ARRAY, TA_RELEASE_OLD, TA_RELEASE_NEW),
    (GPU_CONTEXT, GC_OWNER_OLD, GC_OWNER_NEW),
    (TEXTURE_MANAGER, TM_COMMIT_OLD, TM_COMMIT_NEW),
    (TEXTURE_MANAGER, TM_REBIND_OLD, TM_REBIND_NEW),
    (TEXTURE_BINDINGS, TBM_TEXBUF_OLD, TBM_TEXBUF_NEW),
    (TEXTURE_BINDINGS, TBM_IMGBUF_OLD, TBM_IMGBUF_NEW),
    (DESCRIPTOR_UPDATER, DSU_MIRROR_OLD, DSU_MIRROR_NEW),
    (PIPELINE_BASE, PB_CLEARBUF_OLD, PB_CLEARBUF_NEW),
    (PIPELINE_BASE, PB_COPYBUF_OLD, PB_COPYBUF_NEW),
)


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return [source / name for name in BASELINE]
