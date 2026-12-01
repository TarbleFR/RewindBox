"""Diagnostics: how many ids of each texture pool hold a texture, the highest, and how many pages of 1 024 ids they touch.

IPA 866 (private journals, Hogwarts Legacy, pid 9735, Core 01eb34f0; counts only): the game's texture pool has 524 288
ids; the bindless arrays built from it hold 30.1 MiB of delta state (4 entries) and 48.0 MiB of backend element arrays
(3 arrays), and each TexturePool keeps Items (8 bytes) and DescriptorCache (32 bytes) per id, 20 MiB a pool; a barrier
pass visits 5 585 distinct textures on average. Whether paging those arrays saves memory depends on where the ids in
use lie (clustered: most pages never written; spread: every page written), which no journal says.

Change (diagnostics only; TexturePool.cs, GpuContext.cs; every title): ScanColdTextures, which already walks every id of
every pool every 30 s for the "Host memory" report, also counts the ids holding a texture, the highest of them and the
distinct pages of 1 024 ids they fall in, and the pools' ids; the report line carries them.
Not changed: the scan's release decisions, its budgets, any texture.

Expected on the device (diagnostics only): the next journal says the share of 1 024-id pages in use, the figure that
decides paging Items, DescriptorCache and the backend arrays (adapt_bindless_delta_pages pages the delta state already).
Rollback: drop the adapter from prepare_embedded.py and the plan. Fail closed on drift.
"""
import hashlib

from adapt_session import once

CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
POOL = 'src/Ryujinx.Graphics.Gpu/Image/TexturePool.cs'
# The final preparation of Claude 4c5f70b7 with adapt_bindless_delta_pages (which leaves these two files as they were).
BASELINE = {
    CONTEXT: '77267e5c1f9d7193c85f7fa81652d1efb17bdd9f0c55caa08dbf273c078b0cb6',
    POOL: '50a61fbe658928195d9ce835b6892cac953d0efc7a90de2deadc936c7ed027ae',
}

PATCHES = {
    CONTEXT: (
        ('''            public int Released;
            public ulong ReleasedBytes;
        }''', '''            public int Released;
            public ulong ReleasedBytes;
            // RewindBox (adapt_pool_id_occupancy): ids holding a texture, the highest, the pages of 1 024 ids they touch,
            // and the pools' ids (all pools of the scan).
            public int UsedIds;
            public int HighestId;
            public int UsedPages;
            public long PoolIds;
        }'''),
        ('''                $"({_coldReleasedBytesTotal / TrimMiB} MiB), reloads {reloads}, pinned slots {pinned}; " +
                $"{System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds:F1} ms (adapt_cold_texture_release)");''',
         '''                $"({_coldReleasedBytesTotal / TrimMiB} MiB), reloads {reloads}, pinned slots {pinned}; " +
                $"pool ids holding a texture {pools.UsedIds} (highest {pools.HighestId}) in {pools.UsedPages} pages of 1024 of " +
                $"{pools.PoolIds} ids (adapt_pool_id_occupancy); " +
                $"{System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds:F1} ms (adapt_cold_texture_release)");'''),
    ),
    POOL: (
        ('''            for (int id = 0; id < items.Length; id++)
            {
                Texture texture = items[id];

                // Pool-only: this slot holds the one reference''', '''            // RewindBox (adapt_pool_id_occupancy): the ids holding a texture and the pages of 1 024 ids they touch.
            stats.PoolIds += items.Length;
            int lastPage = -1;

            for (int id = 0; id < items.Length; id++)
            {
                Texture texture = items[id];

                if (texture != null)
                {
                    stats.UsedIds++;
                    stats.HighestId = Math.Max(stats.HighestId, id);

                    if ((id >> 10) != lastPage)
                    {
                        lastPage = id >> 10;
                        stats.UsedPages++;
                    }
                }

                // Pool-only: this slot holds the one reference'''),
    ),
}


def apply(source):
    paths = []
    for name, patches in PATCHES.items():
        path = source / name
        assert hashlib.sha256(path.read_bytes()).hexdigest() == BASELINE[name], name
        for before, after in patches:
            once(path, before, after)
        paths.append(path)
    return paths
