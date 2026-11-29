"""IPA 854 (Hogwarts Legacy, PID 5211): bindless delta runs share reference-counted slabs instead of one array each.

IPA 854 core-performance windows (given by the maintainer): the "arrayDelta" scope allocated 458.8 MiB over 10 853
passes, about 44 KB a pass, on the GPU thread. A delta pass sends each run of consecutive changed elements to the
threaded array (ThreadedTextureArray/ThreadedImageArray.SetRange), which snapshots it with ThreadedArrayPool.Copy: eight
slots matched by exact length. tools/melonx/array_delta_alloc_bench.py (production cache, producers and commands):
3.1-19.5 KB a pass, about 54 bytes per run of four elements. Rejected first: power-of-two classes with four free arrays
each saved nothing (-20 % to +8 %), as a pass queues hundreds of runs before the render thread gives any back; with
unbounded classes the passes fell to about 0.1 KB, which located the cost.

Change (every title; same elements, same order, same backend calls and their count, same barriers and descriptor sets):
- ThreadedArrayPool: a run of 2 to 4096 elements is copied into the region of a slab of 8192 references (64 KiB, below
  the large object heap threshold). The producer holds a reference to the current slab and every queued command one to
  its own; the last release recycles the slab, every region already cleared; at most eight free slabs per element type
  (512 KiB). Longer arrays keep their exact-length snapshot (Copy and Return unchanged).
- The three set commands carry the slab, the region offset and the count; Run converts that region, hands it to a
  backend that writes ranges (IArrayRangeWriter) or an exact copy to another one, then releases it.
- The Vulkan TextureArray (textures and samplers) and ImageArray write ranges; SetTextures, SetSamplers and SetImages run
  the same bodies over the whole array.
Not measured on an iPhone.
"""
import hashlib

from adapt_session import once

POOL = 'src/Ryujinx.Graphics.GAL/Multithreading/Model/ThreadedArrayPool.cs'
TEXTURES = 'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedTextureArray.cs'
IMAGES = 'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ThreadedImageArray.cs'
SET_TEXTURES = 'src/Ryujinx.Graphics.GAL/Multithreading/Commands/TextureArray/TextureArraySetTexturesCommand.cs'
SET_SAMPLERS = 'src/Ryujinx.Graphics.GAL/Multithreading/Commands/TextureArray/TextureArraySetSamplersCommand.cs'
SET_IMAGES = 'src/Ryujinx.Graphics.GAL/Multithreading/Commands/ImageArray/ImageArraySetImagesCommand.cs'
VK_TEXTURES = 'src/Ryujinx.Graphics.Vulkan/TextureArray.cs'
VK_IMAGES = 'src/Ryujinx.Graphics.Vulkan/ImageArray.cs'
BASELINE = {
    POOL: 'ae8dc66ec548f6190d2785bb72b8abef090712273eb86525943fb032dd10a5a2',
    TEXTURES: 'b148489affccacf925381f67448f6ad6aeb7b7b301c14c5b5c621a5e2f9e8097',
    IMAGES: '8072c498479204a86a40d8f20b9a15e4a4d045dfc45fa1c61ea927f5336e7909',
    SET_TEXTURES: 'b2be1fafb698eb603eb4d540815abdac646c7ef387a48073c1d6bb5dad69e9c8',
    SET_SAMPLERS: '1d84607a4098f775bcb912353c825263af938d6f35485d3447f9d3d5fa965903',
    SET_IMAGES: 'b7afc71a94426cc33def157caa6bb3cab4b13862cb6ed742ecf80496fa3eef31',
    VK_TEXTURES: '0156872534b7fc59f8b456a50c8581fc7e41fa958c67077f085df1c905046582',
    VK_IMAGES: '831986501847bc7d8bc98bada795e7a9d9f55b9399bd64f48303f334cc74b4b1',
}

POOL_OLD = '''    static class ThreadedArrayPool<T> where T : class
    {'''
POOL_NEW = '''    // RewindBox (adapt_array_snapshot_classes): a slab of run snapshots. Runs are copied side by side into Items; each queued
    // command holds one reference, and the producer one while the slab is current; the last release recycles it, cleared.
    // Exact wraps one exact-length snapshot (longer than ThreadedArrayPool.MaximumLength) instead.
    sealed class ArraySlab<T> where T : class
    {
        public T[] Items;
        public int References;
        public bool Exact;
    }

    static class ThreadedArrayPool<T> where T : class
    {
        // RewindBox (adapt_array_snapshot_classes): runs of 2 to 4096 elements share slabs of SlabLength references (64 KiB,
        // below the large object heap threshold); at most FreeSlabs cleared slabs are kept (512 KiB per element type).
        private const int SlabLength = 8192;
        private const int FreeSlabs = 8;
        private static readonly ArraySlab<T>[] _freeSlabs = new ArraySlab<T>[FreeSlabs];
        private static int _freeSlabCount;
        private static ArraySlab<T> _currentSlab;
        private static int _slabOffset;

        // The snapshot of `source` for one command: a region of the current slab (2 to 4096 elements), or an exact copy.
        public static ArraySlab<T> Take(ReadOnlySpan<T> source, out int offset)
        {
            int length = source.Length;

            if (length <= 1 || length > MaximumLength)
            {
                offset = 0;
                return new ArraySlab<T> { Items = Copy(source), References = 1, Exact = true };
            }

            ArraySlab<T> slab;

            lock (Cache)
            {
                if (_currentSlab == null || _slabOffset + length > SlabLength)
                {
                    ArraySlab<T> previous = _currentSlab;

                    if (_freeSlabCount != 0)
                    {
                        _currentSlab = _freeSlabs[--_freeSlabCount];
                        _freeSlabs[_freeSlabCount] = null;
                    }
                    else
                    {
                        _currentSlab = new ArraySlab<T> { Items = new T[SlabLength] };
                    }

                    _currentSlab.References = 1; // the producer's, while it is current
                    _slabOffset = 0;

                    if (previous != null && --previous.References == 0)
                    {
                        RecycleLocked(previous);
                    }
                }

                slab = _currentSlab;
                offset = _slabOffset;
                _slabOffset += length;
                slab.References++;
            }

            // The region is this command's alone; it is written before the command is queued (the queue publishes it).
            source.CopyTo(slab.Items.AsSpan(offset, length));

            return slab;
        }

        // Gives back a command's snapshot once the backend consumed it: its region cleared (no backend resource rooted).
        public static void Release(ArraySlab<T> slab, int offset, int count)
        {
            if (slab.Exact)
            {
                Return(slab.Items);
                return;
            }

            Array.Clear(slab.Items, offset, count);

            lock (Cache)
            {
                if (--slab.References == 0)
                {
                    RecycleLocked(slab);
                }
            }
        }

        // Under the lock: every region of the slab was released, so it is all null again.
        private static void RecycleLocked(ArraySlab<T> slab)
        {
            if (_freeSlabCount < FreeSlabs)
            {
                _freeSlabs[_freeSlabCount++] = slab;
            }
        }
'''


def command(array_type, array, field, element, wrapper, call):
    """The edits of one set command: its snapshot field, Set and the multi-element part of Run."""
    return (
        (f'''        private TableRef<{element}[]> _{field};''',
         f'''        private TableRef<ArraySlab<{element}>> _{field}; // RewindBox (adapt_array_snapshot_classes): a slab region
        private int _offset, _count;'''),
        (f'''        public void Set(TableRef<{array_type}> {array}, int index, TableRef<{element}[]> {field})
        {{
            _{array} = {array};
            _index = index;
            _{field} = {field};
            _single = false;
        }}''', f'''        public void Set(TableRef<{array_type}> {array}, int index, TableRef<ArraySlab<{element}>> {field}, int offset, int count)
        {{
            _{array} = {array};
            _index = index;
            _{field} = {field};
            _offset = offset;
            _count = count;
            _single = false;
        }}'''),
        (f'''            // The producer owns this exact-length snapshot until this command runs.
            {element}[] {field} = command._{field}.Get(threaded);

            try
            {{
                for (int i = 0; i < {field}.Length; i++)
                {{
                    {field}[i] = (({wrapper}){field}[i])?.Base;
                }}

                {array}.Base.{call}(command._index, {field});
            }}
            finally
            {{
                ThreadedArrayPool<{element}>.Return({field});
            }}''', f'''            // The producer owns this region until this command runs. RewindBox (adapt_array_snapshot_classes): a backend that
            // writes ranges takes it in place, another an exact copy.
            ArraySlab<{element}> slab = command._{field}.Get(threaded);
            {element}[] items = slab.Items;
            int offset = command._offset;
            int count = command._count;

            try
            {{
                for (int i = offset; i < offset + count; i++)
                {{
                    items[i] = (({wrapper})items[i])?.Base;
                }}

                if ({array}.Base is IArrayRangeWriter<{element}> writer)
                {{
                    writer.SetRange(command._index, new System.ReadOnlySpan<{element}>(items, offset, count));
                }}
                else
                {{
                    {array}.Base.{call}(command._index, offset == 0 && count == items.Length ? items : items[offset..(offset + count)]);
                }}
            }}
            finally
            {{
                ThreadedArrayPool<{element}>.Release(slab, offset, count);
            }}'''),
    )


PATCHES = {
    POOL: ((POOL_OLD, POOL_NEW),),
    TEXTURES: (
        ('''            ISampler[] snapshot = ThreadedArrayPool<ISampler>.Copy(samplers);
            _renderer.New<TextureArraySetSamplersCommand>()->Set(Ref(this), index, Ref(snapshot));''',
         '''            // RewindBox (adapt_array_snapshot_classes): a slab region; the command carries its offset and count.
            ArraySlab<ISampler> snapshot = ThreadedArrayPool<ISampler>.Take(samplers, out int offset);
            _renderer.New<TextureArraySetSamplersCommand>()->Set(Ref(this), index, Ref(snapshot), offset, samplers.Length);'''),
        ('''            ITexture[] snapshot = ThreadedArrayPool<ITexture>.Copy(textures);
            _renderer.New<TextureArraySetTexturesCommand>()->Set(Ref(this), index, Ref(snapshot));''',
         '''            // RewindBox (adapt_array_snapshot_classes): a slab region; the command carries its offset and count.
            ArraySlab<ITexture> snapshot = ThreadedArrayPool<ITexture>.Take(textures, out int offset);
            _renderer.New<TextureArraySetTexturesCommand>()->Set(Ref(this), index, Ref(snapshot), offset, textures.Length);'''),
    ),
    IMAGES: (
        ('''            ITexture[] snapshot = ThreadedArrayPool<ITexture>.Copy(images);
            _renderer.New<ImageArraySetImagesCommand>()->Set(Ref(this), index, Ref(snapshot));''',
         '''            // RewindBox (adapt_array_snapshot_classes): a slab region; the command carries its offset and count.
            ArraySlab<ITexture> snapshot = ThreadedArrayPool<ITexture>.Take(images, out int offset);
            _renderer.New<ImageArraySetImagesCommand>()->Set(Ref(this), index, Ref(snapshot), offset, images.Length);'''),
    ),
    SET_TEXTURES: command('ThreadedTextureArray', 'textureArray', 'textures', 'ITexture', 'ThreadedTexture', 'SetTextures'),
    SET_SAMPLERS: command('ThreadedTextureArray', 'textureArray', 'samplers', 'ISampler', 'ThreadedSampler', 'SetSamplers'),
    SET_IMAGES: command('ThreadedImageArray', 'imageArray', 'images', 'ITexture', 'ThreadedTexture', 'SetImages'),
    VK_TEXTURES: (
        ('''    class TextureArray : ResourceArray, ITextureArray''',
         '''    class TextureArray : ResourceArray, ITextureArray, IArrayRangeWriter<ITexture>, IArrayRangeWriter<ISampler>'''),
        ('''        public void SetSamplers(int index, ISampler[] samplers)
        {''', '''        public void SetSamplers(int index, ISampler[] samplers) => SetRange(index, new ReadOnlySpan<ISampler>(samplers));

        // RewindBox (adapt_array_snapshot_classes): the elements of a run, from the threaded command's slab region.
        public void SetRange(int index, ReadOnlySpan<ISampler> samplers)
        {'''),
        ('''        public void SetTextures(int index, ITexture[] textures)
        {''', '''        public void SetTextures(int index, ITexture[] textures) => SetRange(index, new ReadOnlySpan<ITexture>(textures));

        // RewindBox (adapt_array_snapshot_classes): the elements of a run, from the threaded command's slab region.
        public void SetRange(int index, ReadOnlySpan<ITexture> textures)
        {'''),
    ),
    VK_IMAGES: (
        ('''    class ImageArray : ResourceArray, IImageArray''',
         '''    class ImageArray : ResourceArray, IImageArray, IArrayRangeWriter<ITexture>'''),
        ('''        public void SetImages(int index, ITexture[] images)
        {''', '''        public void SetImages(int index, ITexture[] images) => SetRange(index, new ReadOnlySpan<ITexture>(images));

        // RewindBox (adapt_array_snapshot_classes): the elements of a run, from the threaded command's slab region.
        public void SetRange(int index, ReadOnlySpan<ITexture> images)
        {'''),
    ),
}


def apply(source):
    for name, expected in BASELINE.items():
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, pairs in PATCHES.items():
        for old, new in pairs:
            once(source / name, old, new)
    return [source / name for name in PATCHES]
