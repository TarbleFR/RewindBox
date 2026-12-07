"""Freed donated guest memory is zeroed by the kernel, which gives its compressed pages back at once; until now a freed
range kept every page, resident or compressed, until it was used again (every title, iOS).

Evidence.
- IPA 895 / Core 866451b57, Hogwarts Legacy, iPhone 16 Pro Max (A18 Pro, 8 GB), private journals of 7 December 2026
  (counts only): both sessions map a 4 GiB lease on 2 donors and never exhaust it (no "Donated memory is full"); the
  device stays at 4-8 % of available memory from t = 60 s; at t = 450 s the process's anonymous memory seen by its
  ledgers, the donated pages included, is 1 289 MiB resident and 5 454 MiB compressed. The lease's own state is not
  journaled (used bytes are shown on the overlay only), so how much the title frees is not measured.
- What the code shows. DonatedMemory.Free (ranges of 256 KiB and more) and PrivateMemoryAllocator.Block.Discard (a
  range freed inside a block, one host page and more) called madvise(MADV_FREE_REUSABLE) and recorded the range as
  discarded. On donated memory that request does nothing and reports success: the donors' objects are purgeable
  (mach_vm_allocate with VM_FLAGS_PURGABLE), so the entries that map them in this process have no pmap accounting
  (XNU vm_map_enter: "purgeable (or tagged) objects have their own ledgers"; vm_map_remap_extract keeps it for a
  shared remap), and vm_map_reusable_pages kills no page of such an entry and returns KERN_SUCCESS (same code in
  xnu-10063, 11215, 11417 and 12377, iOS 17.4 to 26). The freed range therefore kept its pages, resident or
  compressed, on the donors until it was allocated again, when every byte was cleared here: compressed pages came
  back in only to be overwritten and the whole allocation became resident. MemoryReclaim counted those bytes as
  given back. This was the candidate left open by the audit of 17 November (docs/melonx-ram-donor-shader-audit-
  2026-11-17.md, section 1).
- madvise(MADV_ZERO) (11, "zero pages without faulting in additional pages", xnu-10063 and later: iOS 17.4) acts on
  these entries: vm_map_zero requires a writable, non-executable, non-JIT entry that is neither copy-on-write nor a
  submap, and an internal object without shadow or copy object; vm_object_zero then drops each compressed page
  (vm_object_compressor_pager_state_clr, which also credits the owner's ledger of a purgeable object: the donor's
  footprint) and zeroes each resident page in place (pmap_zero_page), waiting for a busy one. A donated range meets
  those conditions (read from the sources; not run on an iPhone here).

Change (DonatedMemory.cs, PrivateMemoryAllocator.cs).
- Offer: one probe on the first page of the region (a nonzero byte written at each end of the page, the kernel asked
  to zero it, the page read back). The kernel's zeroing is used for this lease only if the request is accepted and
  the page reads zero; otherwise the page is cleared here and every path below behaves as it did when a discard
  failed.
- DonatedMemory.Free, 256 KiB and more: the kernel is asked to zero the range, in pieces of 8 MiB (one request holds
  the lock of the donor's memory object for its whole range, and a fault on that donor's memory waits for it: XNU
  vm_object_zero; the process's memory map is only held while the range is looked up). Accepted: the range is
  recorded as Zeroed. It is not read back: reading a page the kernel dropped would bring a zero page in. Refused:
  recorded as Dirty, cleared here when it is allocated again. The MADV_FREE_REUSABLE request is no longer made on
  donated memory.
- DonatedMemory.TryAllocate: a Zeroed range handed out again is zeroed by the kernel once more and verified: a
  nonzero byte is written in its first and in its last page before the request and both pages are read back after
  it (what a stale pointer may have written since the free is wiped; only those two pages are brought in). Refused,
  or not zero: cleared here; a range that does not read zero also ends the use of the kernel's zeroing for the
  lease. Dirty ranges are cleared here as before. A Zeroed range is chosen where a discarded one was: after the
  stale ranges and before a never used one (the pages of it that were resident still are, so using it first brings
  no new page in).
- PrivateMemoryAllocator.Block: a range freed inside a block of donated memory is zeroed by the kernel
  (DonatedMemory.TryKernelZero: the range must be a page-aligned part of a live allocation of the region; no view of
  it is mapped any more) and the block remembers it; an allocation from such a block is zeroed by the kernel again,
  and verified, before it is returned. When the kernel's zeroing is not available, refused or not verified, the
  previous path runs unchanged (TryDiscard, then every later allocation of the block cleared by Reinstate). The
  guest-visible rule is the one in force: an allocation from a block in which a range was given back reads as zero.
- PrivateMemoryAllocatorImpl.Dispose (the address space of a guest process that ended): the blocks it still holds
  are released without a kernel request (DonatedMemory.BeginAddressSpaceEnd, for the calling thread): the lease is
  withdrawn next and its donors are released, so zeroing several GiB first would only delay the end of the session.
  If the lease lives on, those ranges are stale and cleared here when they are used again, as before.
- DetailedSnapshot (no caller) counts the Zeroed free bytes with the discarded ones, so its sums still hold.
- Journal: one Info line when the lease is offered and when it is withdrawn, and at most one per 30 s after a
  change: used, peak and free bytes by kind, ranges, the kernel requests by purpose (freed blocks, freed parts,
  reuse) with their bytes, refusals, ranges that did not read zero, the time spent in the requests, bytes cleared
  here at reuse, allocations and frees. Counts only.
Guest-visible behaviour: unchanged. Memory handed to the guest reads as zero exactly where it did (a never used
range, a range zeroed when it is handed out); a freed range is not readable by the guest.

Bounds and limits. The gain is the memory the title frees while it runs, which is not measured (the new line
measures it). Of a freed range the compressed pages are given back at once; the resident ones are zeroed in place
and stay resident until the kernel takes them. One kernel request per 8 MiB of a freed range and of a reused zeroed
range, where one MADV_FREE_REUSABLE or MADV_FREE_REUSE request was made before; a request on N resident pages
zeroes N pages, as the clear it replaces did. Not run on an iPhone: the simulator and host sessions have no donor,
and the fixture replaces the kernel (test/melonx_donor_kernel_zero_test.py); on a real XNU the two kernel facts are
probed by test/melonx_donor_kernel_probe.py. No FPS or memory gain is claimed.

Expected on the device: "Donated memory offered: ... kernel zero available" at each launch; then lines whose "freed
blocks" and "freed parts" counts and bytes tell how much the title gives back, with "refused 0, not zero 0" and
"cleared here at reuse" limited to small ranges and to the blocks of an ended address space. "kernel zero refused
(errno N)" or "not verified" means this device's kernel does not zero these mappings: behaviour is then the
previous one. Runs after every adapter of Core 2cf933824 (its post-image of DonatedMemory.cs; PrivateMemoryAllocator.cs
is the upstream file). Rollback: drop this adapter from prepare_embedded.py and ORDER. Fail closed on drift.
"""
import hashlib
from adapt_session import once

DONATED = 'src/Ryujinx.Memory/DonatedMemory.cs'
ALLOCATOR = 'src/Ryujinx.Cpu/PrivateMemoryAllocator.cs'

BASELINE = {
    DONATED: '6899682fb0a0ebc9f7645ca4ea99a29444d2b2b981c64e06baac0736f9eb63de',  # Core 2cf933824 (adapt_uma_donor_and_diskcache_p20)
    ALLOCATOR: '09c2e1a991ad39c91aee25ba5532fc28b9ec188f8aa74837c56636f6790d3fa1',  # MeloNX 13700519 (upstream)
}

# --- DonatedMemory.cs ---
USING_OLD = '''using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
'''
USING_NEW = '''using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Threading;
'''

STATE_OLD = '''        private const ulong DiscardThresholdBytes = 256 * 1024;

        private enum RangeState : byte
        {
            Clean = 0,
            Dirty = 1,
            Discarded = 2,
        }
'''
STATE_NEW = '''        private const ulong DiscardThresholdBytes = 256 * 1024;

        // RewindBox (adapt_donor_kernel_zero): madvise(MADV_ZERO) of <sys/mman.h>, "zero pages without faulting in additional
        // pages": the kernel drops the compressed pages of the range and zeroes its resident ones in place (XNU vm_map_zero,
        // vm_object_zero; iOS 17.4 and later). MADV_FREE_REUSABLE, asked before, does nothing on donated memory and reports
        // success (XNU vm_map_reusable_pages: the donors' objects are purgeable, so the entries that map them here have no
        // pmap accounting).
        private const int MadvZeroDarwin = 11;

        // RewindBox (adapt_donor_kernel_zero): one request holds the lock of the donor's memory object for its whole range
        // (XNU vm_object_zero; a fault on that donor's memory waits for it); a larger range is zeroed in pieces of this size.
        private const ulong KernelZeroSliceBytes = 8UL * 1024 * 1024;

        // RewindBox (adapt_donor_kernel_zero): a change of the lease is journaled within this delay, once per delay.
        private const int ReportDelayMs = 30_000;

        // RewindBox (adapt_donor_kernel_zero): what a kernel request was for (the index of its counters).
        private const int ZeroFreedBlock = 0;
        private const int ZeroFreedPart = 1;
        private const int ZeroReuse = 2;

        // RewindBox (adapt_donor_kernel_zero): the kernel's zeroing for this lease.
        private const int KernelZeroAvailable = 1;    // probed at the offer: accepted, and the page read zero
        private const int KernelZeroNoLease = 0;
        private const int KernelZeroRefused = -1;     // the probe was refused (errno kept)
        private const int KernelZeroNotVerified = -2; // a verified request was accepted and its range did not read zero
        private const int KernelZeroNotAsked = -3;    // not a Darwin kernel

        private enum RangeState : byte
        {
            Clean = 0,
            Dirty = 1,
            Discarded = 2,
            // RewindBox (adapt_donor_kernel_zero): freed, and the kernel accepted to zero it; zeroed by the kernel again, and
            // verified, when it is handed out.
            Zeroed = 3,
        }
'''

RANGE_OLD = '''            public bool Dirty => State != RangeState.Clean;
            public bool Discarded => State == RangeState.Discarded;
            public ulong EndOffset => Offset + Size;
'''
RANGE_NEW = '''            public bool Dirty => State != RangeState.Clean;
            public bool Discarded => State == RangeState.Discarded;
            public bool Zeroed => State == RangeState.Zeroed; // RewindBox (adapt_donor_kernel_zero)
            public ulong EndOffset => Offset + Size;
'''

SLICE_OLD = '''            public readonly bool Discarded;

            public ClearSlice(ulong offset, ulong size, bool discarded)
            {
                Offset = offset;
                Size = size;
                Discarded = discarded;
            }
'''
SLICE_NEW = '''            public readonly bool Discarded;
            public readonly bool Zeroed; // RewindBox (adapt_donor_kernel_zero)

            public ClearSlice(ulong offset, ulong size, bool discarded, bool zeroed)
            {
                Offset = offset;
                Size = size;
                Discarded = discarded;
                Zeroed = zeroed;
            }
'''

FIELDS_OLD = '''        private static int _pendingFreeOps;
        private static bool _exhaustionReported;
'''
FIELDS_NEW = '''        private static int _pendingFreeOps;
        private static bool _exhaustionReported;

        // RewindBox (adapt_donor_kernel_zero): the kernel's zeroing for this lease (KernelZero* above), the errno of its last
        // refusal and the lease's counts (requests and bytes by purpose).
        private static int _kernelZeroState;
        private static int _kernelZeroErrno;
        private static ulong _zeroedFreeBytes;
        private static readonly ulong[] _kernelZeroRequests = new ulong[3];
        private static readonly ulong[] _kernelZeroBytes = new ulong[3];
        private static ulong _kernelZeroRefusals;
        private static ulong _kernelZeroMismatches;
        private static long _kernelZeroTicks;
        private static ulong _clearedAtReuseBytes;
        private static ulong _allocationsTotal;
        private static ulong _freesTotal;
        private static ulong _freesAtAddressSpaceEnd;
        private static bool _reportPending;
        private static bool _reportArmed;
        private static Timer _reportTimer;

        // RewindBox (adapt_donor_kernel_zero): set by a thread while it releases the blocks of an address space that is going
        // away (PrivateMemoryAllocatorImpl.Dispose, when the guest process ends). The lease is withdrawn next and its donors
        // are released, so that memory is not zeroed first; if the lease lives on, those ranges are stale and cleared here
        // when they are used again.
        [ThreadStatic]
        private static int _addressSpaceEnding;

        public static void BeginAddressSpaceEnd() => _addressSpaceEnding++;

        public static void EndAddressSpaceEnd() => _addressSpaceEnding--;
'''

OFFER_HEAD_OLD = '''        public static bool TryOffer(nint baseAddress, ulong size)
        {
            lock (_lock)
            {
'''
OFFER_HEAD_NEW = '''        public static bool TryOffer(nint baseAddress, ulong size)
        {
            string report; // RewindBox (adapt_donor_kernel_zero)

            lock (_lock)
            {
'''

OFFER_TAIL_OLD = '''                _freeRanges.Add(new FreeRange(0, _size, RangeState.Clean));
                _cleanFreeBytes = _size;
                return true;
            }
        }
'''
OFFER_TAIL_NEW = '''                _freeRanges.Add(new FreeRange(0, _size, RangeState.Clean));
                _cleanFreeBytes = _size;

                // RewindBox (adapt_donor_kernel_zero): whether this device's kernel zeroes these mappings, asked once.
                ProbeKernelZeroLocked();
                report = DescribeLocked("offered");
            }

            Logger.Info?.Print(LogClass.Cpu, report);

            return true;
        }
'''

WITHDRAW_OLD = '''        public static bool TryWithdraw()
        {
            lock (_lock)
            {
                if (_liveAllocations.Count != 0 || _pendingFreeOps != 0) return false;
                Reset();
                return true;
            }
        }
'''
WITHDRAW_NEW = '''        public static bool TryWithdraw()
        {
            string report; // RewindBox (adapt_donor_kernel_zero): the lease's last counts, journaled before they are reset

            lock (_lock)
            {
                if (_liveAllocations.Count != 0 || _pendingFreeOps != 0) return false;
                report = _base != nint.Zero ? DescribeLocked("withdrawn") : null;
                Reset();
            }

            if (report != null)
            {
                Logger.Info?.Print(LogClass.Cpu, report);
            }

            return true;
        }
'''

SNAPSHOT_OLD = '''                discarded = _discardedBytes;
'''
SNAPSHOT_NEW = '''                discarded = _discardedBytes + _zeroedFreeBytes; // RewindBox (adapt_donor_kernel_zero): asked of the kernel
'''

RESET_OLD = '''            _discardedBytes = 0;
            _exhaustionReported = false;
            _freeRanges.Clear();
            _liveAllocations.Clear();
        }
'''
RESET_NEW = '''            _discardedBytes = 0;
            _exhaustionReported = false;
            _freeRanges.Clear();
            _liveAllocations.Clear();

            // RewindBox (adapt_donor_kernel_zero)
            _kernelZeroState = KernelZeroNoLease;
            _kernelZeroErrno = 0;
            _zeroedFreeBytes = 0;
            Array.Clear(_kernelZeroRequests);
            Array.Clear(_kernelZeroBytes);
            _kernelZeroRefusals = 0;
            _kernelZeroMismatches = 0;
            _kernelZeroTicks = 0;
            _clearedAtReuseBytes = 0;
            _allocationsTotal = 0;
            _freesTotal = 0;
            _freesAtAddressSpaceEnd = 0;
            _reportPending = false;
        }
'''

ACCOUNT_OLD = '''            else if (state == RangeState.Dirty)
            {
                _dirtyFreeBytes = (ulong)((long)_dirtyFreeBytes + deltaBytes);
            }
            else
            {
'''
ACCOUNT_NEW = '''            else if (state == RangeState.Dirty)
            {
                _dirtyFreeBytes = (ulong)((long)_dirtyFreeBytes + deltaBytes);
            }
            else if (state == RangeState.Zeroed) // RewindBox (adapt_donor_kernel_zero)
            {
                _zeroedFreeBytes = (ulong)((long)_zeroedFreeBytes + deltaBytes);
            }
            else
            {
'''

PREFER_LOCALS_OLD = '''                    int bestCleanIdx = -1;
                    ulong bestCleanSz = ulong.MaxValue;
'''
PREFER_LOCALS_NEW = '''                    int bestCleanIdx = -1;
                    ulong bestCleanSz = ulong.MaxValue;
                    int bestZeroedIdx = -1; // RewindBox (adapt_donor_kernel_zero)
                    ulong bestZeroedSz = ulong.MaxValue;
'''

PREFER_OLD = '''                        else
                        {
                            if (rangeSize < bestCleanSz)
                            {
                                bestCleanIdx = i;
                                bestCleanSz = rangeSize;
                            }
                        }
                    }

                    bestIndex = bestDirtyIdx >= 0 ? bestDirtyIdx : (bestDiscIdx >= 0 ? bestDiscIdx : bestCleanIdx);
'''
PREFER_NEW = '''                        else if (candidate.State == RangeState.Zeroed)
                        {
                            // RewindBox (adapt_donor_kernel_zero): a range the kernel zeroed is chosen where a discarded
                            // one was: the pages of it that were resident still are, so it goes before a never used range.
                            if (rangeSize < bestZeroedSz)
                            {
                                bestZeroedIdx = i;
                                bestZeroedSz = rangeSize;
                            }
                        }
                        else
                        {
                            if (rangeSize < bestCleanSz)
                            {
                                bestCleanIdx = i;
                                bestCleanSz = rangeSize;
                            }
                        }
                    }

                    bestIndex = bestDirtyIdx >= 0 ? bestDirtyIdx
                        : bestDiscIdx >= 0 ? bestDiscIdx
                        : bestZeroedIdx >= 0 ? bestZeroedIdx // RewindBox (adapt_donor_kernel_zero)
                        : bestCleanIdx;
'''

LOCALS_OLD = '''            bool needsUndiscard = false;
            List<ClearSlice> coalescedClears = null;
'''
LOCALS_NEW = '''            bool needsUndiscard = false;
            bool needsKernelZero = false; // RewindBox (adapt_donor_kernel_zero)
            List<ClearSlice> coalescedClears = null;
'''

PICK_OLD = '''                    needsClear = range.Dirty;
                    needsUndiscard = range.Discarded;
'''
PICK_NEW = '''                    needsClear = range.Dirty;
                    needsUndiscard = range.Discarded;
                    needsKernelZero = range.Zeroed; // RewindBox (adapt_donor_kernel_zero)
'''

REUSE_OLD = '''                if (_usedBytes > _peakUsedBytes)
                {
                    _peakUsedBytes = _usedBytes;
                }
            }

            // Perform undiscard and zeroing outside _lock so other threads are never blocked by large memsets.
            if (coalescedClears != null)
            {
                for (int i = 0; i < coalescedClears.Count; i++)
                {
                    ClearSlice slice = coalescedClears[i];
                    nint sliceAddr = regionBase + (nint)slice.Offset;
                    if (slice.Discarded)
                    {
                        MemoryManagement.TryUndiscard(sliceAddr, slice.Size);
                    }

                    NativeMemory.Clear((void*)sliceAddr, (nuint)slice.Size);
                }
            }
            else if (needsClear)
            {
                if (needsUndiscard)
                {
                    MemoryManagement.TryUndiscard(baseAddress, alignedSize);
                }

                NativeMemory.Clear((void*)baseAddress, (nuint)alignedSize);
            }

            return true;
        }
'''
REUSE_NEW = '''                if (_usedBytes > _peakUsedBytes)
                {
                    _peakUsedBytes = _usedBytes;
                }

                _allocationsTotal++; // RewindBox (adapt_donor_kernel_zero)
            }

            // Perform undiscard and zeroing outside _lock so other threads are never blocked by large memsets.
            // RewindBox (adapt_donor_kernel_zero): a range the kernel zeroed when it was freed is zeroed by the kernel again
            // and verified (what a stale pointer may have written since is wiped; only its first and last pages are brought
            // in); a stale range, and a range the kernel does not zero, is cleared here as before.
            ulong clearedHere = 0;

            if (coalescedClears != null)
            {
                for (int i = 0; i < coalescedClears.Count; i++)
                {
                    ClearSlice slice = coalescedClears[i];
                    nint sliceAddr = regionBase + (nint)slice.Offset;
                    if (slice.Zeroed && KernelZero(sliceAddr, slice.Size, ZeroReuse))
                    {
                        continue;
                    }

                    if (slice.Discarded)
                    {
                        MemoryManagement.TryUndiscard(sliceAddr, slice.Size);
                    }

                    NativeMemory.Clear((void*)sliceAddr, (nuint)slice.Size);
                    clearedHere += slice.Size;
                }
            }
            else if (needsClear && !(needsKernelZero && KernelZero(baseAddress, alignedSize, ZeroReuse)))
            {
                if (needsUndiscard)
                {
                    MemoryManagement.TryUndiscard(baseAddress, alignedSize);
                }

                NativeMemory.Clear((void*)baseAddress, (nuint)alignedSize);
                clearedHere = alignedSize;
            }

            NoteChange(clearedHere);

            return true;
        }
'''

COALESCED_OLD = '''                    clears.Add(new ClearSlice(r.Offset, take, r.Discarded));
'''
COALESCED_NEW = '''                    clears.Add(new ClearSlice(r.Offset, take, r.Discarded, r.Zeroed)); // RewindBox (adapt_donor_kernel_zero)
'''

FREE_OLD = '''                _usedBytes -= size;
                offset = (ulong)(address - _base);
                shouldDiscard = (OperatingSystem.IsIOS() || OperatingSystem.IsMacOS()) && size >= DiscardThresholdBytes;

                if (!shouldDiscard)
                {
                    InsertFreeLocked(offset, size, RangeState.Dirty);
                    return true;
                }

                // Keep TryWithdraw() blocked until the out-of-lock discard syscall completes.
                _pendingFreeOps++;
            }

            bool discarded = false;
            try
            {
                discarded = MemoryManagement.TryDiscard(address, size);
            }
            finally
            {
                lock (_lock)
                {
                    _pendingFreeOps--;
                    if (_base != nint.Zero)
                    {
                        InsertFreeLocked(offset, size, discarded ? RangeState.Discarded : RangeState.Dirty);
                    }
                }
            }

            return true;
        }
'''
FREE_NEW = '''                _usedBytes -= size;
                offset = (ulong)(address - _base);
                _freesTotal++; // RewindBox (adapt_donor_kernel_zero)

                // RewindBox (adapt_donor_kernel_zero): the kernel zeroes the freed range: its compressed pages are given
                // back at once and its resident pages no longer hold anything. MADV_FREE_REUSABLE did nothing on donated
                // memory: the range kept every page until it was used again. Where the kernel does not zero these mappings
                // the range is stale, like a small one; so is a block released while its address space ends (the lease is
                // withdrawn next).
                bool addressSpaceEnding = _addressSpaceEnding != 0;

                if (addressSpaceEnding)
                {
                    _freesAtAddressSpaceEnd++;
                }

                shouldDiscard = _kernelZeroState == KernelZeroAvailable && size >= DiscardThresholdBytes && !addressSpaceEnding;

                if (!shouldDiscard)
                {
                    InsertFreeLocked(offset, size, RangeState.Dirty);
                    NoteChangeLocked();
                    return true;
                }

                // Keep TryWithdraw() blocked until the out-of-lock discard syscall completes.
                _pendingFreeOps++;
            }

            bool discarded = false;
            try
            {
                discarded = KernelZero(address, size, ZeroFreedBlock);
            }
            finally
            {
                lock (_lock)
                {
                    _pendingFreeOps--;
                    if (_base != nint.Zero)
                    {
                        InsertFreeLocked(offset, size, discarded ? RangeState.Zeroed : RangeState.Dirty);
                    }

                    NoteChangeLocked();
                }
            }

            return true;
        }

        /// <summary>
        /// RewindBox (adapt_donor_kernel_zero): has the kernel zero a page-aligned part of a live allocation of the donated
        /// region (a range freed inside a private allocator block, or handed out again from it): its compressed pages are
        /// dropped and its resident pages zeroed in place. No view of the part may be in use.
        /// </summary>
        /// <param name="allocationBase">Base of the live allocation, as TryAllocate returned it</param>
        /// <param name="offset">Offset of the part inside the allocation</param>
        /// <param name="size">Size of the part</param>
        /// <param name="reuse">True when the part is being handed out again (verified), false when it was just freed</param>
        /// <returns>
        /// True if the kernel accepted to zero the part and, when it is handed out again, the part reads as zero; false if
        /// the caller must treat it as stale
        /// </returns>
        public static bool TryKernelZero(nint allocationBase, ulong offset, ulong size, bool reuse)
        {
            lock (_lock)
            {
                ulong granularity = Granularity;

                if (_base == nint.Zero || _kernelZeroState != KernelZeroAvailable || size == 0 ||
                    ((offset | size) & (granularity - 1)) != 0 ||
                    !_liveAllocations.TryGetValue(allocationBase, out ulong allocationSize) ||
                    offset > allocationSize || size > allocationSize - offset)
                {
                    return false;
                }
            }

            // The caller owns the allocation: it cannot be freed, nor the lease withdrawn, while the request runs.
            bool zeroed = KernelZero(allocationBase + (nint)offset, size, reuse ? ZeroReuse : ZeroFreedPart);

            NoteChange(0);

            return zeroed;
        }

        // RewindBox (adapt_donor_kernel_zero): whether this device's kernel zeroes these mappings, on the first page of the
        // region: a nonzero byte is written at each end of the page, the kernel is asked to zero it and the page is read
        // back. On any other outcome the page is cleared here, so the region is zeroed as recorded.
        private static void ProbeKernelZeroLocked()
        {
            _kernelZeroErrno = 0;

            if (!(OperatingSystem.IsIOS() || OperatingSystem.IsMacOS()))
            {
                _kernelZeroState = KernelZeroNotAsked;
                return;
            }

            ulong page = Granularity;

            MarkEnds(_base, page);

            if (MemoryManagerUnixHelper.madvise(_base, page, MadvZeroDarwin) != 0)
            {
                _kernelZeroErrno = Marshal.GetLastPInvokeError();
                _kernelZeroState = KernelZeroRefused;
            }
            else if (ReadsZero(_base, page))
            {
                _kernelZeroState = KernelZeroAvailable;
                return;
            }
            else
            {
                _kernelZeroMismatches++;
                _kernelZeroState = KernelZeroNotVerified;
            }

            NativeMemory.Clear((void*)_base, (nuint)page);
        }

        // RewindBox (adapt_donor_kernel_zero): asks the kernel to zero a page-aligned range of the region, outside _lock.
        // A range that was just freed is not read back: reading a page the kernel dropped would bring a zero page in. A
        // range handed out again is verified: a nonzero byte is written in its first and in its last page before the
        // request, and both pages are read back after it. False when the kernel's zeroing is not in use for this lease,
        // when a request is refused, or when a verified range does not read zero (which ends its use for the lease): the
        // caller then treats the range as stale.
        private static bool KernelZero(nint address, ulong size, int purpose)
        {
            lock (_lock)
            {
                if (_kernelZeroState != KernelZeroAvailable)
                {
                    return false;
                }
            }

            bool verified = purpose == ZeroReuse;
            long started = Stopwatch.GetTimestamp();

            if (verified)
            {
                MarkEnds(address, size);
            }

            int errno = 0;
            bool accepted = true;

            for (ulong done = 0; done < size && accepted; done += KernelZeroSliceBytes)
            {
                ulong slice = Math.Min(KernelZeroSliceBytes, size - done);

                if (MemoryManagerUnixHelper.madvise(address + (nint)done, slice, MadvZeroDarwin) != 0)
                {
                    errno = Marshal.GetLastPInvokeError();
                    accepted = false;
                }
            }

            bool zero = accepted && (!verified || ReadsZero(address, size));
            long elapsed = Stopwatch.GetTimestamp() - started;

            lock (_lock)
            {
                _kernelZeroTicks += elapsed;

                if (!accepted)
                {
                    _kernelZeroRefusals++;
                    _kernelZeroErrno = errno;
                }
                else if (!zero)
                {
                    _kernelZeroMismatches++;

                    if (_kernelZeroState == KernelZeroAvailable)
                    {
                        _kernelZeroState = KernelZeroNotVerified;
                    }
                }
                else
                {
                    _kernelZeroRequests[purpose]++;
                    _kernelZeroBytes[purpose] += size;
                }
            }

            return zero;
        }

        // RewindBox (adapt_donor_kernel_zero): a nonzero byte in the first and in the last page of a range the kernel is
        // about to zero: a request that left the range as it was cannot pass for one that zeroed it.
        private static void MarkEnds(nint address, ulong size)
        {
            ((byte*)address)[0] = 0xA5;
            ((byte*)address)[size - 1] = 0x5A;
        }

        // RewindBox (adapt_donor_kernel_zero): the first and the last page of a range, read back.
        private static bool ReadsZero(nint address, ulong size)
        {
            ulong page = Math.Min(Granularity, size);

            return new ReadOnlySpan<byte>((void*)address, (int)page).IndexOfAnyExcept((byte)0) < 0 &&
                new ReadOnlySpan<byte>((byte*)address + (size - page), (int)page).IndexOfAnyExcept((byte)0) < 0;
        }

        // RewindBox (adapt_donor_kernel_zero): the lease in one line of counts (no address, no content).
        private static string DescribeLocked(string when)
        {
            static string Mb(ulong bytes) => (bytes / (1024.0 * 1024.0)).ToString("0.0", CultureInfo.InvariantCulture);

            string kernelMs = (_kernelZeroTicks * 1000.0 / Stopwatch.Frequency).ToString("0.0", CultureInfo.InvariantCulture);

            string kernel = _kernelZeroState switch
            {
                KernelZeroAvailable => "available",
                KernelZeroRefused => $"refused (errno {_kernelZeroErrno})",
                KernelZeroNotVerified => "not verified",
                KernelZeroNotAsked => "not asked",
                _ => "not probed",
            };

            return $"Donated memory {when}: {Mb(_usedBytes)} MB of {Mb(_size)} MB in use (peak {Mb(_peakUsedBytes)} MB) in " +
                $"{_liveAllocations.Count} blocks; free: {Mb(_cleanFreeBytes)} MB never used, {Mb(_zeroedFreeBytes)} MB zeroed " +
                $"by the kernel, {Mb(_dirtyFreeBytes + _discardedBytes)} MB stale, in {_freeRanges.Count} ranges; kernel zero " +
                $"{kernel}: freed blocks {_kernelZeroRequests[ZeroFreedBlock]} ({Mb(_kernelZeroBytes[ZeroFreedBlock])} MB), " +
                $"freed parts {_kernelZeroRequests[ZeroFreedPart]} ({Mb(_kernelZeroBytes[ZeroFreedPart])} MB), reuse " +
                $"{_kernelZeroRequests[ZeroReuse]} ({Mb(_kernelZeroBytes[ZeroReuse])} MB), refused {_kernelZeroRefusals} " +
                $"(last errno {_kernelZeroErrno}), not zero {_kernelZeroMismatches}, {kernelMs} ms; cleared here at reuse " +
                $"{Mb(_clearedAtReuseBytes)} MB; {_allocationsTotal} allocations, {_freesTotal} frees " +
                $"({_freesAtAddressSpaceEnd} at an address space's end).";
        }

        // RewindBox (adapt_donor_kernel_zero): a change of the lease is journaled within ReportDelayMs, once per delay.
        private static void NoteChange(ulong clearedHere)
        {
            lock (_lock)
            {
                _clearedAtReuseBytes += clearedHere;
                NoteChangeLocked();
            }
        }

        private static void NoteChangeLocked()
        {
            _reportPending = true;

            if (!_reportArmed)
            {
                _reportArmed = true;
                _reportTimer ??= new Timer(static _ => ReportChange(), null, Timeout.Infinite, Timeout.Infinite);
                _reportTimer.Change(ReportDelayMs, Timeout.Infinite);
            }
        }

        private static void ReportChange()
        {
            string report = null;

            lock (_lock)
            {
                _reportArmed = false;

                if (_reportPending && _base != nint.Zero)
                {
                    _reportPending = false;
                    report = DescribeLocked("in use");
                }
            }

            if (report != null)
            {
                Logger.Info?.Print(LogClass.Cpu, report);
            }
        }
'''

# --- PrivateMemoryAllocator.cs ---
BLOCK_FIELD_OLD = '''            private readonly List<Range> _freeRanges;
            private bool _hasDiscardedRanges;
'''
BLOCK_FIELD_NEW = '''            private readonly List<Range> _freeRanges;
            private bool _hasDiscardedRanges;

            // RewindBox (adapt_donor_kernel_zero): a range freed inside this block of donated memory was zeroed by the kernel.
            // An allocation from the block is then zeroed by the kernel again before it is returned (Allocate).
            private bool _hasKernelZeroedRanges;
'''

BLOCK_ALLOCATE_OLD = '''                        if (_hasDiscardedRanges)
                        {
                            Reinstate(alignedOffset, size);
                        }
'''
BLOCK_ALLOCATE_NEW = '''                        if (_hasDiscardedRanges)
                        {
                            Reinstate(alignedOffset, size);
                        }
                        else if (_hasKernelZeroedRanges && !KernelZero(alignedOffset, size, reuse: true))
                        {
                            // RewindBox (adapt_donor_kernel_zero): the kernel did not zero it; cleared here as a discarded
                            // range is.
                            Reinstate(alignedOffset, size);
                        }
'''

BLOCK_DISCARD_OLD = '''                if (Memory == null || !Memory.TryDiscard(offset, alignedSize))
                {
                    return 0;
                }

                _hasDiscardedRanges = true;
'''
BLOCK_DISCARD_NEW = '''                // RewindBox (adapt_donor_kernel_zero): on donated memory the kernel zeroes the range, which gives its pages back
                // to the device; MADV_FREE_REUSABLE (TryDiscard) does nothing there and reports success. Where the kernel's
                // zeroing is not available the previous path runs.
                if (KernelZero(offset, alignedSize, reuse: false))
                {
                    _hasKernelZeroedRanges = true;

                    MemoryReclaim.AddPrivateAllocatorBytes(alignedSize);

                    return alignedSize;
                }

                if (Memory == null || !Memory.TryDiscard(offset, alignedSize))
                {
                    return 0;
                }

                _hasDiscardedRanges = true;
'''

BLOCK_REINSTATE_OLD = '''            private void Reinstate(ulong offset, ulong size)
            {
'''
BLOCK_REINSTATE_NEW = '''            // RewindBox (adapt_donor_kernel_zero): a page-aligned range of this block, when the block is a live allocation of
            // the donated region whose kernel zeroes it (DonatedMemory.TryKernelZero); false otherwise.
            private bool KernelZero(ulong offset, ulong size, bool reuse)
            {
                return OperatingSystem.IsIOS() && Memory != null && DonatedMemory.TryKernelZero(Memory.Pointer, offset, size, reuse);
            }

            private void Reinstate(ulong offset, ulong size)
            {
'''

DISPOSE_OLD = '''        public void Dispose()
        {
            for (int i = 0; i < _blocks.Count; i++)
            {
                _blocks[i].Destroy();
            }

            _blocks.Clear();
        }
'''
DISPOSE_NEW = '''        public void Dispose()
        {
            // RewindBox (adapt_donor_kernel_zero): the address space is going away (its guest process ended); the blocks of
            // donated memory it still holds are released without being zeroed first (DonatedMemory.BeginAddressSpaceEnd).
            bool donated = OperatingSystem.IsIOS();

            if (donated)
            {
                DonatedMemory.BeginAddressSpaceEnd();
            }

            try
            {
                for (int i = 0; i < _blocks.Count; i++)
                {
                    _blocks[i].Destroy();
                }
            }
            finally
            {
                if (donated)
                {
                    DonatedMemory.EndAddressSpaceEnd();
                }
            }

            _blocks.Clear();
        }
'''

EDITS = {
    DONATED: ((USING_OLD, USING_NEW), (STATE_OLD, STATE_NEW), (RANGE_OLD, RANGE_NEW), (SLICE_OLD, SLICE_NEW),
              (FIELDS_OLD, FIELDS_NEW), (OFFER_HEAD_OLD, OFFER_HEAD_NEW), (OFFER_TAIL_OLD, OFFER_TAIL_NEW),
              (WITHDRAW_OLD, WITHDRAW_NEW), (SNAPSHOT_OLD, SNAPSHOT_NEW), (RESET_OLD, RESET_NEW), (ACCOUNT_OLD, ACCOUNT_NEW),
              (PREFER_LOCALS_OLD, PREFER_LOCALS_NEW), (PREFER_OLD, PREFER_NEW), (LOCALS_OLD, LOCALS_NEW),
              (PICK_OLD, PICK_NEW), (REUSE_OLD, REUSE_NEW), (COALESCED_OLD, COALESCED_NEW), (FREE_OLD, FREE_NEW)),
    ALLOCATOR: ((BLOCK_FIELD_OLD, BLOCK_FIELD_NEW), (BLOCK_ALLOCATE_OLD, BLOCK_ALLOCATE_NEW),
                (BLOCK_DISCARD_OLD, BLOCK_DISCARD_NEW), (BLOCK_REINSTATE_OLD, BLOCK_REINSTATE_NEW),
                (DISPOSE_OLD, DISPOSE_NEW)),
}


def apply(source):
    paths = {name: source / name for name in BASELINE}
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256(paths[name].read_bytes()).hexdigest() == expected, name
    for name, pairs in EDITS.items():
        for old, new in pairs:
            once(paths[name], old, new)
    return list(paths.values())
