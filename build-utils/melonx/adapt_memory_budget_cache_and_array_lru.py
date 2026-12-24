"""Cache HostMemoryBudget.DeviceAvailablePercent (250 ms) and prevent TextureBindingsArrayCache veryTight thrashing.

Evidence (IPA 971 / Core cf19be47c, Hogwarts Legacy 0100F7E00C70E000, Segment 68 Viaduc physical iPhone 16 Pro):
- Exact symbolicated [MeloNX:hot] #2 (t=101, 7.0 FPS) and #3 (t=121, 7.7 FPS) on GPU.MainThread:
  - 23/169 (13.6%) and 21/130 (16.2%) of ALL GPU.MainThread CPU samples are inside
    TextureBindingsArrayCache.RemoveLeastUsedEntries -> HostMemoryBudget.get_DeviceAvailablePercent -> SysctlByName
    (libsystem_kernel.dylib+0x5e90) because kern.memorystatus_level was queried uncached on every draw/bind.
- When avail=6% in Viaduc, adapt_ram_consolidation_gc_and_teardown's veryTight tier shrank TextureBindingsArrayCache
  to maxEntries=160 (minDelta=12000), smaller than Viaduc's active working set, causing 1,412 CreateTextureArray calls
  (255.1 ms / 5 s) while churning bindless arrays and dirtying residency.

Changes:
- HostMemoryBudget.cs: cache kern.memorystatus_level for 250 ms via Environment.TickCount64 with release/acquire
  Volatile ordering (value written before tick).
- TextureBindingsArrayCache.cs: relax veryTight trigger from device <= 6% (160 / 12000) to device <= 4% (384 / 20000)
  and tightDevice (device <= 10%) from (384 / 30000) to (768 / 45000).

Fail closed on drift against the post-adapt_ram_consolidation_gc_and_teardown digests. Writes UTF-8 with LF newlines.
"""
import hashlib
from pathlib import Path

HOST_MEMORY_BUDGET = 'src/Ryujinx.Memory/HostMemoryBudget.cs'
ARRAY_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'

BASELINE = {
    HOST_MEMORY_BUDGET: '8b3eb7295bb936ee96d4d97ba78adf41467855fb8900be089115ddd2139fd116',
    ARRAY_CACHE: '6844850fbb2d751166f2253b2d722d2c42eb3a9dcff85c66d0395fb28911e4a8',
}

HMB_OLD = '''        public static unsafe int DeviceAvailablePercent
        {
            get
            {
                if (!OperatingSystem.IsIOS())
                {
                    return -1;
                }

                try
                {
                    int level = 0;
                    nuint size = sizeof(int);

                    return SysctlByName("kern.memorystatus_level", &level, &size, null, 0) == 0 ? level : -1;
                }
                catch (EntryPointNotFoundException)
                {
                    return -1;
                }
            }
        }'''

HMB_NEW = '''        private const long DeviceAvailableCacheMs = 250;
        private static long _cachedDeviceAvailableTick = long.MinValue;
        private static int _cachedDeviceAvailablePercent = -1;

        public static unsafe int DeviceAvailablePercent
        {
            get
            {
                if (!OperatingSystem.IsIOS())
                {
                    return -1;
                }

                long now = Environment.TickCount64;
                long cachedTick = System.Threading.Volatile.Read(ref _cachedDeviceAvailableTick);
                if (cachedTick != long.MinValue && (ulong)(now - cachedTick) < (ulong)DeviceAvailableCacheMs)
                {
                    return System.Threading.Volatile.Read(ref _cachedDeviceAvailablePercent);
                }

                int result;
                try
                {
                    int level = 0;
                    nuint size = sizeof(int);

                    result = SysctlByName("kern.memorystatus_level", &level, &size, null, 0) == 0 ? level : -1;
                }
                catch (EntryPointNotFoundException)
                {
                    result = -1;
                }

                System.Threading.Volatile.Write(ref _cachedDeviceAvailablePercent, result);
                System.Threading.Volatile.Write(ref _cachedDeviceAvailableTick, now);
                return result;
            }
        }'''

TBAC_OLD = '''            bool tightDevice = device >= 0 && device <= 10;
            bool veryTight = device >= 0 && device <= 6;
            int maxEntries = veryTight ? 160 : (tightDevice ? 384 : MaxLruEntries);
            int minDelta = veryTight ? 12000 : (tightDevice ? 30000 : MinDeltaForRemoval);'''

TBAC_NEW = '''            // RewindBox (adapt_memory_budget_cache_and_array_lru): keep active Hogwarts Viaduc bindless sets
            // cached at 5-10% device RAM instead of thrashing 160 entries (1,412 CreateTextureArray / 5 s).
            bool tightDevice = device >= 0 && device <= 10;
            bool veryTight = device >= 0 && device <= 4;
            int maxEntries = veryTight ? 384 : (tightDevice ? 768 : MaxLruEntries);
            int minDelta = veryTight ? 20000 : (tightDevice ? 45000 : MinDeltaForRemoval);'''


def _once_lf(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding='utf-8').replace('\r\n', '\n')
    count = text.count(old)
    if count != 1:
        raise ValueError(f'{path}: expected 1 match for anchor, got {count}: {old[:80]!r}')
    updated = text.replace(old, new, 1)
    with path.open('w', encoding='utf-8', newline='\n') as handle:
        handle.write(updated)


def apply(source):
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise ValueError(f'adapt_memory_budget_cache_and_array_lru: unexpected digest for {rel}: {actual} != {expected}')

    _once_lf(source / HOST_MEMORY_BUDGET, HMB_OLD, HMB_NEW)
    _once_lf(source / ARRAY_CACHE, TBAC_OLD, TBAC_NEW)

    return [source / rel for rel in BASELINE]
