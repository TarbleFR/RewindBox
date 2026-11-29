"""IPA 854 (Hogwarts Legacy): a new texture's memory tracking allocates no closure or delegate per region handle.

tools/melonx/bindings_alloc_bench.py on the real engine (production TextureManager, pools, textures, BufferManager,
memory tracking on guest memory; a non-allocating GAL): a binding commit allocates nothing while its textures stay,
and about 2975 bytes when a bound pool entry gets a new texture (creation and first synchronisation). The runtime's
allocation ticks over 5000 such textures name, besides the texture, its group handle and its tracking handles, a
Func<ulong, ulong, VirtualRegion> and its closure created by every MemoryTracking.GetVirtualRegionsForHandle (the
lambda captured `this` and `guest`), and an Action created per region handle by TextureGroupHandle's method group
conversion of DirtyAction. Buffers create their region handles through the same tracking call.

Change (every title; same regions, same handles, same callbacks in the same order):
- MemoryTracking keeps one region factory per kind (host, guest) for its life and passes it to GetOrAddRegions.
- TextureGroupHandle converts DirtyAction once and registers that delegate with each of its region handles (removal by
  equality, as before).
Not measured on an iPhone.
"""
import hashlib

from adapt_session import once

TRACKING = 'src/Ryujinx.Memory/Tracking/MemoryTracking.cs'
GROUP_HANDLE = 'src/Ryujinx.Graphics.Gpu/Image/TextureGroupHandle.cs'
BASELINE = {
    TRACKING: '67a1b2e6daadc2dcc663428ddc3960222e848e62930967981e25bfed3fa6f433',
    GROUP_HANDLE: 'f09f38507f6db569cd657459c8e6ab402076b4463f5030057f72925a6865bf5a',
}

PATCHES = {
    TRACKING: (
        ('''        public MemoryTracking(
            IVirtualMemoryManager memoryManager,''',
         '''        // RewindBox (adapt_tracking_delegates): the region factories, created once (was a closure and a delegate per call).
        private readonly Func<ulong, ulong, VirtualRegion> _virtualRegionFactory;
        private readonly Func<ulong, ulong, VirtualRegion> _guestVirtualRegionFactory;

        public MemoryTracking(
            IVirtualMemoryManager memoryManager,'''),
        ('''            _virtualRegions = [];
            _guestVirtualRegions = [];
        }''', '''            _virtualRegions = [];
            _guestVirtualRegions = [];
            _virtualRegionFactory = (va, size) => new VirtualRegion(this, va, size, false);
            _guestVirtualRegionFactory = (va, size) => new VirtualRegion(this, va, size, true);
        }'''),
        ('''            regions.GetOrAddRegions(out List<VirtualRegion> result, va, size, (va, size) => new VirtualRegion(this, va, size, guest));''',
         '''            regions.GetOrAddRegions(out List<VirtualRegion> result, va, size, guest ? _guestVirtualRegionFactory : _virtualRegionFactory);'''),
    ),
    GROUP_HANDLE: (
        ('''            foreach (RegionHandle handle in handles)
            {
                handle.RegisterDirtyEvent(DirtyAction);
            }''', '''            // RewindBox (adapt_tracking_delegates): one delegate for all of this handle's region handles (a method group
            // conversion allocates a delegate each time).
            Action dirty = DirtyAction;

            foreach (RegionHandle handle in handles)
            {
                handle.RegisterDirtyEvent(dirty);
            }'''),
    ),
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, pairs in PATCHES.items():
        for old, new in pairs:
            once(source / name, old, new)
    return [source / name for name in PATCHES]
