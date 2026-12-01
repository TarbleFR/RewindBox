"""GetMappedSize and IsContiguous read the GPU page table one second-level table at a time, not one 4 KiB page at a time.

IPA 866 (private journals, Hogwarts Legacy, pid 9735, Core 01eb34f0; counts only): in the 95 s of the heavy area the GPU
thread runs 1 195 compute dispatches a second at 57 us each (the "compute" work of the core performance windows, 6.6 % of
the thread), while the bindings of a dispatch cost under 1 us in the host bench. SendSignalingPcasB (and StateUpdater for
the graphics storage buffers) asks GetMappedSize(address, Constants.MaxUnknownStorageSize) for each storage buffer whose
size is not read from slot 0: 16 MiB, that is 4 096 GetPte calls, one per 4 KiB page, at every dispatch or storage update;
binding that range then translates it (BufferCache.TranslateAndCreateMultiBuffers -> GetPhysicalRegions -> IsContiguous),
4 096 GetPte calls more whenever the address or size is not the one VirtualRangeCache kept.

Host bench (the production Ryujinx.Graphics.Gpu MemoryManager on a mapped GPU range, TieredCompilation off): 16 MiB
6.5-7.2 -> 0.84-1.11 us per call (-85 to -88 %), 1 MiB 0.41 -> 0.07 us; GetPhysicalRegions over 16 MiB 7.6-9.6 -> 0.86-0.91 us
(-88 %). Differential checks against the original loops: GetMappedSize, 300 random tables with holes, 120 000 queries
(through IsMapped), 0 differences, a deliberately wrong copy 27 918; GetPhysicalRegions, 300 tables with holes and
non-contiguous remaps, 119 068 queries (through Translate), 0 differences, a copy that skips the last entry 21.

Change (MemoryManager.cs only; every title): the same entries, the same masks as GetPte, read over the part of each
second-level table the range covers; a missing table is unmapped at its first page.
- GetMappedSize: a vectorised IndexOf of PteUnmapped. Result unchanged: 0 when the first page is unmapped, the start of the
  first unmapped page after it, maxSize when every page of the range is mapped (0 for maxSize 0, as before);
- IsContiguous: above 16 pages, the entries after the first compared with pte + k * PageSize (Vector<ulong>, then the
  tail), none unmapped, the last page's address validated; 16 pages or fewer keep the original loop (as fast: 4 KiB 7.9 ns,
  16 KiB 12.8 ns either way; 64 KiB 34.5 -> 17.2 ns). Result unchanged, wrap-around included.
Not changed: the callers, the 16 MiB bound, VirtualRangeCache, the page table, locking.

Expected on the device (not measured): 15-25 us less per untrusted storage buffer per dispatch on the GPU thread, as much
again when its range is translated anew, up to 2-8 % of that thread in the heavy area; nothing else changes. Refuted if the
compute work per dispatch of the core performance windows does not fall. Rollback: drop the adapter from prepare_embedded.py and the plan. Fail closed on drift.
"""
import hashlib

from adapt_session import once

MANAGER = 'src/Ryujinx.Graphics.Gpu/Memory/MemoryManager.cs'
# The final preparation of Core 01eb34f0 (adapt_render_wake_batching and the adapters before it).
BASELINE = {
    MANAGER: '3db0afeb682306d66703377223d3b61f006e2be1795089584cb9312f3bba604f',
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name

    manager = source / MANAGER
    once(manager, '''            ulong startVa = va;
            ulong endVa = (maxSize > ulong.MaxValue - va) ? ulong.MaxValue : va + maxSize;

            ulong pte = GetPte(va);

            while (pte != PteUnmapped && va < endVa)
            {
                va += PageSize - (va & PageMask);
                pte = GetPte(va);
            }

            return Math.Min(maxSize, va - startVa);
        }''', '''            ulong startVa = va;
            ulong endVa = (maxSize > ulong.MaxValue - va) ? ulong.MaxValue : va + maxSize;

            if (endVa == va)
            {
                return 0;
            }

            // RewindBox (adapt_mapped_size_scan): the first unmapped entry is searched for in each second-level table at
            // once (a vectorised IndexOf) instead of one GetPte per 4 KiB page: a storage buffer of untrusted size asks
            // for 16 MiB, 4 096 entries, at every dispatch or storage update. Same entries and masks as GetPte, same
            // result: 0 if the first page is unmapped, the start of the first unmapped page after it, else maxSize.
            ulong firstPage = va >> PtPageBits;
            ulong lastPage = (endVa - 1) >> PtPageBits;
            ulong page = firstPage;

            while (true)
            {
                ulong[] table = _pageTable[(page >> PtLvl1Bits) & PtLvl0Mask];
                int index = (int)(page & PtLvl1Mask);
                ulong remaining = lastPage - page + 1;
                int count = (int)Math.Min(PtLvl1Size - (ulong)index, remaining);
                int unmapped = table == null ? 0 : table.AsSpan(index, count).IndexOf(PteUnmapped);

                if (unmapped >= 0)
                {
                    ulong unmappedPage = page + (ulong)unmapped;

                    return unmappedPage == firstPage ? 0 : Math.Min(maxSize, (unmappedPage << PtPageBits) - startVa);
                }

                if ((ulong)count == remaining)
                {
                    return maxSize;
                }

                page += (ulong)count;
            }
        }''')
    once(manager, '''            ulong currentPte = GetPte(va);

            if (currentPte == PteUnmapped)
            {
                return false;
            }

            ulong endVa = (va + (ulong)size + PageMask) & ~PageMask;

            va &= ~PageMask;

            int pages = (int)((endVa - va) / PageSize);

            for (int page = 0; page < pages - 1; page++)
            {
                ulong nextPte = GetPte(va + PageSize);

                if (!ValidateAddress(va + PageSize) || nextPte == PteUnmapped)
                {
                    return false;
                }

                if (currentPte + PageSize != nextPte)
                {
                    return false;
                }

                currentPte = nextPte;
                va += PageSize;
            }

            return true;
        }''', '''            ulong currentPte = GetPte(va);

            if (currentPte == PteUnmapped)
            {
                return false;
            }

            ulong endVa = (va + (ulong)size + PageMask) & ~PageMask;

            va &= ~PageMask;

            int pages = (int)((endVa - va) / PageSize);

            if (pages <= ShortContiguousPages)
            {
                // A short range keeps the original loop (it is faster below about 16 pages).
                for (int step = 0; step < pages - 1; step++)
                {
                    ulong nextPte = GetPte(va + PageSize);

                    if (!ValidateAddress(va + PageSize) || nextPte == PteUnmapped)
                    {
                        return false;
                    }

                    if (currentPte + PageSize != nextPte)
                    {
                        return false;
                    }

                    currentPte = nextPte;
                    va += PageSize;
                }

                return true;
            }

            // RewindBox (adapt_mapped_size_scan): every page after the first must be valid, mapped and follow the previous
            // one (pte + PageSize); the entries are compared with that sequence a second-level table at a time (vectorised)
            // instead of one GetPte per 4 KiB page. Same entries, masks and wrap-around as the loop it replaces.
            if (!ValidateAddress(va + (ulong)(pages - 1) * PageSize))
            {
                return false;
            }

            ulong page = (va >> PtPageBits) + 1;
            ulong expected = currentPte + PageSize;
            int left = pages - 1;

            while (left > 0)
            {
                ulong[] table = _pageTable[(page >> PtLvl1Bits) & PtLvl0Mask];

                if (table == null)
                {
                    return false;
                }

                int index = (int)(page & PtLvl1Mask);
                int count = (int)Math.Min(PtLvl1Size - (ulong)index, (ulong)left);

                if (!FollowsPageSequence(table.AsSpan(index, count), expected))
                {
                    return false;
                }

                page += (ulong)count;
                expected += (ulong)count * PageSize;
                left -= count;
            }

            return true;
        }

        // RewindBox (adapt_mapped_size_scan): ranges of at most this many pages keep IsContiguous's original loop.
        private const int ShortContiguousPages = 16;

        // RewindBox (adapt_mapped_size_scan): true if ptes[i] == start + i * PageSize and none is PteUnmapped.
        private static bool FollowsPageSequence(ReadOnlySpan<ulong> ptes, ulong start)
        {
            int i = 0;
            int lanes = System.Numerics.Vector<ulong>.Count;

            if (System.Numerics.Vector.IsHardwareAccelerated && ptes.Length >= lanes)
            {
                Span<ulong> steps = stackalloc ulong[lanes];

                for (int lane = 0; lane < lanes; lane++)
                {
                    steps[lane] = (ulong)lane * PageSize;
                }

                System.Numerics.Vector<ulong> sequence = new System.Numerics.Vector<ulong>(start) + new System.Numerics.Vector<ulong>(steps);
                System.Numerics.Vector<ulong> advance = new((ulong)lanes * PageSize);
                System.Numerics.Vector<ulong> unmapped = new(PteUnmapped);

                for (; i <= ptes.Length - lanes; i += lanes)
                {
                    System.Numerics.Vector<ulong> entries = new(ptes.Slice(i, lanes));

                    if (!System.Numerics.Vector.EqualsAll(entries, sequence) || System.Numerics.Vector.EqualsAny(entries, unmapped))
                    {
                        return false;
                    }

                    sequence += advance;
                }
            }

            for (; i < ptes.Length; i++)
            {
                if (ptes[i] != start + (ulong)i * PageSize || ptes[i] == PteUnmapped)
                {
                    return false;
                }
            }

            return true;
        }''')
    return [manager]
