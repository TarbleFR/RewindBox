"""The per-element delta state of a bindless pool array is kept in pages allocated at their first non-default element.

IPA 866 (private journals, Hogwarts Legacy, pid 9735, Core 01eb34f0; counts only): the bindless pool arrays hold "per-element
delta state 30.1 MiB" in 4 entries and the backend 48.0 MiB in 3 texture arrays of 524 288 elements (the size of the
game's texture pool), while a barrier pass visits 5 585 distinct textures on average (625 552 over 112 passes): about 1 %
of the elements name a texture, the others are empty. CacheEntry allocates DeltaTextures, DeltaHosts (8 bytes each),
DeltaSequences (4) and, for sampler arrays, DeltaSamplers and DeltaHostSamplers at the pool's full length, in the large
object heap; every array of references of 4 MiB is marked by each background collection and its written cards scanned
by the ephemeral ones. AppendStaleElements, run by a delta pass whenever a bound texture was invalidated and by each
repair round, walks all 524 288 elements of two of them (6 MiB read): the "arrayDelta" work of 866 takes 0.5 ms a call
on average (6 155 calls, 3 090 ms in 94.6 s of the heavy area).

Change (TextureBindingsArrayCache.cs; every title; same elements, same results):
- DeltaPages<T>: the five arrays become pages of 1 024 elements behind a page table; an element of a page never written
  reads default (null, 0), as a new array; writing the default into an absent page allocates nothing; a page, once
  allocated, stays for the array's life (exact values, null included), as the array did;
- the inventory (TextureArrayInventory.PoolEntryBytes, the "per-element delta state" journal figure) counts the page
  tables and the pages allocated: on the device it now says how many pages the game's ids use;
- AppendStaleElements visits the allocated pages only (an absent page has no texture: nothing in it can be stale), in
  the same ascending order; RecordPoolItem copies its page from the paged textures.
Not changed: the delta algorithm, the full rebuild, the pools, the backend arrays, what any element holds.

Expected on the device (not measured): with the ids of the 5 600 textures in a few thousand low ids, a few hundred KiB
instead of 30 MiB of large arrays, and a stale walk over those pages instead of 524 288 elements; with ids spread over
the whole pool, the same memory as before plus the page tables (0.1 %). Measured on the host: see the commit.
Rollback: drop the adapter from prepare_embedded.py and the plan. Fail closed on drift.
"""
import hashlib

from adapt_session import once

CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
# The final preparation of Claude fc293b82 (phase 10).
BASELINE = {CACHE: '521ff3e475da37c79cbdc33a341bb2aac5fb0e12a2d1bf52a28d595d364e38f2'}

PAGES = '''namespace Ryujinx.Graphics.Gpu.Image
{
    /// <summary>
    /// RewindBox (adapt_bindless_delta_pages): a per-element array of a bindless pool array's delta state, in pages of
    /// <see cref="PageSize"/> elements allocated at their first non-default element. An element of a page never written
    /// reads default, as in a new array; a page once allocated keeps its exact values for the array's life. Its bytes are
    /// counted in TextureArrayInventory.PoolEntryBytes as they are allocated.
    /// </summary>
    internal sealed class DeltaPages<T>
    {
        public const int PageShift = 10;
        public const int PageSize = 1 << PageShift;
        private const int PageMask = PageSize - 1;

        private readonly T[][] _pages;
        private readonly int _elementSize;
        private long _bytes;

        public DeltaPages(int length, int elementSize)
        {
            Length = length;
            _elementSize = elementSize;
            _pages = new T[(length + PageMask) >> PageShift][];
            _bytes = (long)_pages.Length * IntPtr.Size;
        }

        public int Length { get; }

        public int PageCount => _pages.Length;

        /// <summary>The page table and the pages allocated, in bytes.</summary>
        public long Bytes => _bytes;

        /// <summary>The page of elements [index * PageSize, ...), or null if none of them was ever set.</summary>
        public T[] Page(int index) => _pages[index];

        public T this[int index]
        {
            get
            {
                if ((uint)index >= (uint)Length)
                {
                    throw new IndexOutOfRangeException();
                }

                T[] page = _pages[index >> PageShift];

                return page == null ? default : page[index & PageMask];
            }
            set
            {
                if ((uint)index >= (uint)Length)
                {
                    throw new IndexOutOfRangeException();
                }

                T[] page = _pages[index >> PageShift];

                if (page == null)
                {
                    if (EqualityComparer<T>.Default.Equals(value, default))
                    {
                        return;
                    }

                    page = new T[Math.Min(PageSize, Length - (index & ~PageMask))];
                    _pages[index >> PageShift] = page;
                    long bytes = (long)page.Length * _elementSize;
                    _bytes += bytes;
                    Interlocked.Add(ref TextureArrayInventory.PoolEntryBytes, bytes);
                }

                page[index & PageMask] = value;
            }
        }

        /// <summary>Copies <paramref name="count"/> elements from <paramref name="start"/> into <paramref name="destination"/>.</summary>
        public void CopyTo(int start, T[] destination, int count)
        {
            for (int i = 0; i < count; i++)
            {
                destination[i] = this[start + i];
            }
        }
    }

'''

PATCHES = (
    ('''namespace Ryujinx.Graphics.Gpu.Image
{
''', PAGES),
    ('''                return page == null ? DeltaTextures[index] : page[index % ItemPageSize];''',
     '''                return page == null ? DeltaTextures[index] : page[index % ItemPageSize]; // RewindBox (adapt_bindless_delta_pages)'''),
    ('''                    Array.Copy(DeltaTextures, start, page, 0, page.Length);''',
     '''                    DeltaTextures.CopyTo(start, page, page.Length); // RewindBox (adapt_bindless_delta_pages)'''),
    ('''            public Texture[] DeltaTextures;
            public int[] DeltaSequences;
            public ITexture[] DeltaHosts;
            public Sampler[] DeltaSamplers;
            public ISampler[] DeltaHostSamplers;''',
     '''            // RewindBox (adapt_bindless_delta_pages): paged, allocated at their first non-default element.
            public DeltaPages<Texture> DeltaTextures;
            public DeltaPages<int> DeltaSequences;
            public DeltaPages<ITexture> DeltaHosts;
            public DeltaPages<Sampler> DeltaSamplers;
            public DeltaPages<ISampler> DeltaHostSamplers;'''),
    ('''                return ((long)_itemSlots + (DeltaTextures?.Length ?? 0) + (DeltaHosts?.Length ?? 0) +
                        (DeltaSamplers?.Length ?? 0) + (DeltaHostSamplers?.Length ?? 0)) * IntPtr.Size +
                       (long)(DeltaSequences?.Length ?? 0) * sizeof(int);''',
     '''                // RewindBox (adapt_bindless_delta_pages): the page tables and the pages allocated.
                return (long)_itemSlots * IntPtr.Size + (DeltaTextures?.Bytes ?? 0) + (DeltaHosts?.Bytes ?? 0) +
                       (DeltaSamplers?.Bytes ?? 0) + (DeltaHostSamplers?.Bytes ?? 0) + (DeltaSequences?.Bytes ?? 0);'''),
    ('''                        DeltaSamplers = new Sampler[length];
                        DeltaHostSamplers = new ISampler[length];''',
     '''                        DeltaSamplers = new DeltaPages<Sampler>(length, IntPtr.Size);
                        DeltaHostSamplers = new DeltaPages<ISampler>(length, IntPtr.Size);'''),
    ('''                        DeltaTextures = new Texture[length];
                        DeltaSequences = new int[length];
                        DeltaHosts = new ITexture[length];''',
     '''                        DeltaTextures = new DeltaPages<Texture>(length, IntPtr.Size);
                        DeltaSequences = new DeltaPages<int>(length, sizeof(int));
                        DeltaHosts = new DeltaPages<ITexture>(length, IntPtr.Size);'''),
    ('''            Texture[] textures = entry.DeltaTextures;

            if (textures == null)
            {
                return true;
            }

            int[] sequences = entry.DeltaSequences;
            int length = Math.Min(entry.DeltaLength, textures.Length);

            for (int index = 0; index < length; index++)
            {
                Texture texture = textures[index];

                if (texture != null && texture.InvalidatedSequence != sequences[index])
                {
                    if (count == destination.Length)
                    {
                        return false;
                    }

                    destination[count++] = index;
                }
            }

            return true;''',
     '''            DeltaPages<Texture> textures = entry.DeltaTextures;

            if (textures == null)
            {
                return true;
            }

            DeltaPages<int> sequences = entry.DeltaSequences;
            int length = Math.Min(entry.DeltaLength, textures.Length);

            // RewindBox (adapt_bindless_delta_pages): the allocated pages only, in ascending order; a page never written
            // holds no texture, so none of its elements can be stale.
            for (int pageIndex = 0; pageIndex < textures.PageCount; pageIndex++)
            {
                Texture[] page = textures.Page(pageIndex);

                if (page == null)
                {
                    continue;
                }

                int start = pageIndex << DeltaPages<Texture>.PageShift;
                int end = Math.Min(length, start + page.Length);
                int[] sequencePage = sequences.Page(pageIndex);

                for (int index = start; index < end; index++)
                {
                    Texture texture = page[index - start];

                    if (texture != null && texture.InvalidatedSequence != (sequencePage == null ? 0 : sequencePage[index - start]))
                    {
                        if (count == destination.Length)
                        {
                            return false;
                        }

                        destination[count++] = index;
                    }
                }
            }

            return true;'''),
)


def apply(source):
    path = source / CACHE
    assert hashlib.sha256(path.read_bytes()).hexdigest() == BASELINE[CACHE], CACHE
    for before, after in PATCHES:
        once(path, before, after)
    return [path]
