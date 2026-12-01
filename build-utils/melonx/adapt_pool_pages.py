"""The texture and sampler pools keep their items and descriptor copies in pages allocated where an id is used.

IPA 866 (private journals, Hogwarts Legacy, pid 9735, Core 01eb34f0; counts only): the game's texture pool has 524 288 ids
and a barrier pass visits 5 585 distinct textures on average (about 1 % of the ids). Pool<T1, T2> allocates Items (8 bytes
an id) and DescriptorCache (32 bytes for a texture descriptor) at the pool's full length: 20 MiB a texture pool in the
large object heap, recreated whenever the pool cache replaces a pool. DescriptorCache is written only when an item is
created at an id and read only for an id that had one; Items is null for every id without a texture. ScanColdTextures, every
30 s and at each cold release pass, walks every id.

Change (Pool.cs, TexturePool.cs; SamplerPool.cs compiles unchanged; every title; same items, same descriptors, same results):
- PoolPages<T>: pages of 1 024 ids behind a page table, published with Interlocked.CompareExchange (items are removed from
  other threads); reading an id of an absent page gives default (null, a zeroed descriptor) as a new array did, writing
  default into an absent page allocates nothing; Ref(id), for Interlocked and ref reads, allocates the page; a page, once
  allocated, keeps its exact values for the pool's life;
- Items is a PoolPages (the four Interlocked sites use Ref); DescriptorCache a PoolRefPages, whose indexer returns a
  reference as the array element did (its page allocated on first access: pools touch a descriptor copy only for an id
  that has or had an item); ScanColdTextures skips absent pages (no texture in them), in the same ascending order.
Not changed: the pools' lookups, invalidation, the dereference queue, the cold release decisions, disposal.

Expected on the device (not measured): with the used ids in a few thousand low ids, a few hundred KiB instead of 20 MiB a
texture pool, out of the large object heap; with ids spread over the pool, the same memory plus the page table (0.1 %).
adapt_pool_id_occupancy's journal figure says which. Rollback: drop the adapter from prepare_embedded.py and the plan.
Fail closed on drift.
"""
import hashlib

from adapt_session import once

POOL = 'src/Ryujinx.Graphics.Gpu/Image/Pool.cs'
TEXTURE_POOL = 'src/Ryujinx.Graphics.Gpu/Image/TexturePool.cs'
# The final preparation of Claude 8e622d59 (phase 11).
BASELINE = {
    POOL: 'c747ddf3a27620f8c38c026effea7ac4e0b1e8ea56eaf2b93ed56be3a013766b',
    TEXTURE_POOL: '43ab5f143909c092f17af2d38b3e84e919cd01ef3d4e9813b85ef9be87cb7111',
}

PAGES = '''namespace Ryujinx.Graphics.Gpu.Image
{
    /// <summary>
    /// RewindBox (adapt_pool_pages): the per-id array of a pool, in pages of <see cref="PageSize"/> ids allocated at the first
    /// non-default value or the first <see cref="Ref"/>. An id of a page never allocated reads default, as in a new array.
    /// Pages are published with Interlocked.CompareExchange: an item may be removed from another thread.
    /// </summary>
    sealed class PoolPages<T>
    {
        public const int PageShift = 10;
        public const int PageSize = 1 << PageShift;
        public const int PageMask = PageSize - 1;

        private readonly T[][] _pages;

        public PoolPages(int length)
        {
            // A negative length (an unchecked guest maximum id) fails here, as the array allocation did.
            ArgumentOutOfRangeException.ThrowIfNegative(length);
            Length = length;
            _pages = new T[(length + PageMask) >> PageShift][];
        }

        public int Length { get; }

        /// <summary>The page of ids [index * PageSize, ...), or null if none of them was ever set.</summary>
        public T[] Page(int index) => System.Threading.Volatile.Read(ref _pages[index]);

        public T this[int id]
        {
            get
            {
                if ((uint)id >= (uint)Length)
                {
                    throw new IndexOutOfRangeException();
                }

                T[] page = System.Threading.Volatile.Read(ref _pages[id >> PageShift]);

                return page == null ? default : page[id & PageMask];
            }
            set
            {
                if ((uint)id >= (uint)Length)
                {
                    throw new IndexOutOfRangeException();
                }

                T[] page = System.Threading.Volatile.Read(ref _pages[id >> PageShift]);

                if (page == null)
                {
                    if (System.Collections.Generic.EqualityComparer<T>.Default.Equals(value, default))
                    {
                        return;
                    }

                    page = Allocate(id >> PageShift);
                }

                page[id & PageMask] = value;
            }
        }

        /// <summary>A reference to the id's element, its page allocated if it was not.</summary>
        public ref T Ref(int id)
        {
            if ((uint)id >= (uint)Length)
            {
                throw new IndexOutOfRangeException();
            }

            T[] page = System.Threading.Volatile.Read(ref _pages[id >> PageShift]) ?? Allocate(id >> PageShift);

            return ref page[id & PageMask];
        }

        private T[] Allocate(int pageIndex)
        {
            T[] page = new T[Math.Min(PageSize, Length - (pageIndex << PageShift))];

            return System.Threading.Interlocked.CompareExchange(ref _pages[pageIndex], page, null) ?? page;
        }
    }

    /// <summary>
    /// RewindBox (adapt_pool_pages): a pool's descriptor copies, in pages of <see cref="PoolPages{T}.PageSize"/> ids; the
    /// indexer returns a reference, its page allocated on first access, as the array element was. Pools read and write a
    /// descriptor copy only for an id that has, or had, an item.
    /// </summary>
    sealed class PoolRefPages<T>
    {
        private readonly PoolPages<T> _pages;

        public PoolRefPages(int length)
        {
            _pages = new PoolPages<T>(length);
        }

        public int Length => _pages.Length;

        public ref T this[int id] => ref _pages.Ref(id);
    }

'''

PATCHES = {
    POOL: (
        ('''namespace Ryujinx.Graphics.Gpu.Image
{
''', PAGES),
        ('''        protected T1[] Items;
        protected T2[] DescriptorCache;''', '''        // RewindBox (adapt_pool_pages): in pages allocated where an id is used.
        protected PoolPages<T1> Items;
        protected PoolRefPages<T2> DescriptorCache;'''),
        ('''            Items = new T1[count];
            DescriptorCache = new T2[count];''', '''            Items = new PoolPages<T1>(count); // RewindBox (adapt_pool_pages)
            DescriptorCache = new PoolRefPages<T2>(count);'''),
    ),
    TEXTURE_POOL: (
        ('''            Texture previous = Interlocked.Exchange(ref Items[id], null);''',
         '''            Texture previous = Interlocked.Exchange(ref Items.Ref(id), null); // RewindBox (adapt_pool_pages)'''),
        ('''            bool queued = Interlocked.Exchange(ref Items[id], null) == texture;''',
         '''            bool queued = Interlocked.Exchange(ref Items.Ref(id), null) == texture; // RewindBox (adapt_pool_pages)'''),
        ('''                            if (Interlocked.Exchange(ref Items[request.ID], null) != null)''',
         '''                            if (Interlocked.Exchange(ref Items.Ref(request.ID), null) != null) // RewindBox (adapt_pool_pages)'''),
        ('''                    if (Interlocked.Exchange(ref Items[id], null) != null)''',
         '''                    if (Interlocked.Exchange(ref Items.Ref(id), null) != null) // RewindBox (adapt_pool_pages)'''),
        ('''            Texture[] items = Items;

            if (items == null)
            {
                return;
            }

            // RewindBox (adapt_pool_id_occupancy): the ids holding a texture and the pages of 1 024 ids they touch.
            stats.PoolIds += items.Length;
            int lastPage = -1;

            for (int id = 0; id < items.Length; id++)
            {
                Texture texture = items[id];
''', '''            PoolPages<Texture> items = Items;

            if (items == null)
            {
                return;
            }

            // RewindBox (adapt_pool_id_occupancy): the ids holding a texture and the pages of 1 024 ids they touch.
            stats.PoolIds += items.Length;
            int lastPage = -1;

            for (int id = 0; id < items.Length; id++)
            {
                // RewindBox (adapt_pool_pages): a page never allocated holds no texture: its ids are skipped.
                if ((id & PoolPages<Texture>.PageMask) == 0 && items.Page(id >> PoolPages<Texture>.PageShift) == null)
                {
                    id += PoolPages<Texture>.PageSize - 1;
                    continue;
                }

                Texture texture = items[id];
'''),
        ('''                if (Interlocked.CompareExchange(ref items[id], null, texture) != texture)''',
         '''                if (Interlocked.CompareExchange(ref items.Ref(id), null, texture) != texture) // RewindBox (adapt_pool_pages)'''),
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
