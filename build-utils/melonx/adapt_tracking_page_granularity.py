"""Granular memory tracking of a page-aligned region uses one handle per tracking page instead of four duplicates.

On iOS the guest memory of MemoryManagerHostMapped (HostMappedUnsafe) is tracked with the host page size,
Environment.SystemPageSize = 16 KiB. Buffers over 4 KiB and texture/sampler pools ask PhysicalMemory.BeginGranularTracking for
4 KiB granularity: each 4 KiB handle is page-aligned by BeginTracking, so the four handles of a page all cover the same
16 KiB and are signalled, protected and queried together. Host bench (production Ryujinx.Memory, 16 KiB pages, 256 MiB of
buffers, not committed per AGENTS.md): 34.3-34.5 MiB of managed tracking (548-552 bytes per 4 KiB) against 12.5-12.7 MiB
(200-204) with one handle per page; a fault on every page 14.5-50.8 ms against 4.4-4.5 ms; the modified-range query
8.9-18.1 ms against 1.1-1.3 ms; the same modified ranges and bytes, for faults and for precise 64-byte writes. A handle at
4 KiB on a 16 KiB tracker covers [page, +16 KiB): no write is tracked more finely than its page (host test: 0 of 32 writes
missed either way, the merged set's handles all page-sized).

Change (MemoryTracking.cs; every title; only where the tracking page is larger than the granularity asked): a granular
tracking of a region whose address and size are page-aligned and that inherits no handles uses the tracking page as its
granularity. A region that is not page-aligned, or that inherits handles (a buffer merging others), keeps the granularity
asked: the inheritance code places inherited handles by their page-aligned RealAddress, and duplicates of one page must
not be spread over consecutive pages of a page-sized grid. On a host whose tracking page is 4 KiB nothing changes.
Not changed: what a handle covers and protects, the modified ranges, the actions, SmartMultiRegionHandle.

A/B on the host (production Ryujinx.Memory of both preparations, 16 KiB pages, 4 KiB asked): page-aligned 256 KiB and 16 MiB
buffers 65 536 -> 16 384 handles, 34.3-34.5 -> 12.5-12.7 MiB managed, query 8.1-20.5 -> 2.7-3.5 ms, same 256 MiB modified;
4 KiB-aligned buffers unchanged (65 520 handles). A seeded sequence of 20 000 operations (precise writes, faults, 1 866
merges with inheritance, partial queries) against a ground truth of the pages written since each set last reported them:
0 missed writes for control and candidate; over-reports 883 -> 687 (a page cleaned once instead of four duplicates).
Negative control: the same change applied to inheriting regions crashes the merge (IndexOutOfRange in MultiRegionHandle).

Expected on the device (not measured): for the page-aligned buffers and pools, a quarter of the handles, their managed
memory and the work of every fault and synchronisation on them. Rollback: drop the adapter from prepare_embedded.py and the
plan. Fail closed on drift.
"""
import hashlib

from adapt_session import once

TRACKING = 'src/Ryujinx.Memory/Tracking/MemoryTracking.cs'
# The final preparation of Claude 4c5f70b7 with adapt_pool_id_occupancy (which leaves this file as it was).
BASELINE = {TRACKING: 'ff9e0bc66a8665710c1de63fb357296fc556ea597b6af6ea025c153c60740286'}


def apply(source):
    path = source / TRACKING
    assert hashlib.sha256(path.read_bytes()).hexdigest() == BASELINE[TRACKING], TRACKING
    once(path, '''        public MultiRegionHandle BeginGranularTracking(ulong address, ulong size, IEnumerable<IRegionHandle> handles, ulong granularity, int id, RegionFlags flags = RegionFlags.None)
        {
            return new MultiRegionHandle(this, address, size, handles, granularity, id, flags);
        }''', '''        public MultiRegionHandle BeginGranularTracking(ulong address, ulong size, IEnumerable<IRegionHandle> handles, ulong granularity, int id, RegionFlags flags = RegionFlags.None)
        {
            // RewindBox (adapt_tracking_page_granularity): finer than the tracking page, a handle covers its whole page
            // anyway; a page-aligned region that inherits nothing takes one handle per page instead of duplicates.
            ulong pageMask = (ulong)_pageSize - 1;

            if (granularity < (ulong)_pageSize && handles == null && (address & pageMask) == 0 && (size & pageMask) == 0)
            {
                granularity = (ulong)_pageSize;
            }

            return new MultiRegionHandle(this, address, size, handles, granularity, id, flags);
        }''')
    return [path]
