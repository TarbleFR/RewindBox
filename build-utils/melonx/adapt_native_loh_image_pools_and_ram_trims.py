"""Off-LOH native buffers, working iOS image pools, descriptor & cache RAM trims (MeloNX Lot 21).

Forensic RAM audit on Hogwarts Legacy (IPA 899, core 1964f0701, live session c6c448a3574b4f1684331d05eb7cbf2b):
- .NET LOH grew to 560 MiB committed with 353-381 MiB permanent dead holes (without reintroducing refuted mid-game
  LOH compaction): NsoExecutable.PrintRoSectionInfo allocated ~80-120 MiB UTF-16 string on LOH at boot;
  MemoryOwner<byte> (>= 85,000 B) overflowed LOH during texture sync bursts (160 MiB in W08, 345 MiB total);
  CircularSpanPool committed 32 MiB permanently on LOH; Texture._currentData held slow-conversion BCn copies on LOH;
  IFile.Write allocated new byte[size] per write.
- Vulkan/Metal MTLHeap waste (+88-103 MiB overhead on 7,669-9,520 dedicated image heaps): Lot 16's small-image pool
  in TextureStorage pooled 0 images on iOS because MoltenVK sets PrefersDedicatedAllocation=true as a hint even for
  placement-heap textures, and the 64 KiB / 16 KiB alignment / 4 MiB free-cap thresholds excluded most images.
- Descriptor pools held 6,254 cached sets (1,727 live Metal buffers = 51 MiB) under device short because
  PipelineLayoutCacheEntry.TrimDescriptorSets pinned Math.Max(4, peak >> 2) sets even when peak == 0, and
  _slotPeak -= _slotPeak >> 2 got permanently stuck at <= 3.
- PersistentFlushBuffer grew per-thread _flushStorage without shrinking; _textureStagingBuffer held 16 MiB permanent
  mapped VRAM on iOS (0 StagingFull events); BufferCache.EvictCold fixed 60 s age + never-evicted MultiRangeBuffers
  pinned physical buffers under 4-7% device RAM; GpuContext escalation waited 30 s at <= 5%; LightningJit._oldFuncs
  retained invalidated TranslatedFunction objects forever on the dual-mapped iOS arena.

All changes preserve stability, graphical fidelity, GPU synchronization, and fail closed on source drift.
Not measured on an iPhone until the next IPA test.
"""
import hashlib
from adapt_session import once

MEMORY_OWNER = 'src/Ryujinx.Common/Memory/MemoryOwner.cs'
CIRCULAR_SPAN_POOL = 'src/Ryujinx.Graphics.GAL/Multithreading/Model/CircularSpanPool.cs'
THREADED_RENDERER = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs'
NSO_EXECUTABLE = 'src/Ryujinx.HLE/Loaders/Executables/NsoExecutable.cs'
IFILE = 'src/Ryujinx.HLE/HOS/Services/Fs/FileSystemProxy/IFile.cs'
TEXTURE = 'src/Ryujinx.Graphics.Gpu/Image/Texture.cs'
TEXTURE_STORAGE = 'src/Ryujinx.Graphics.Vulkan/TextureStorage.cs'
MEMORY_ALLOCATOR = 'src/Ryujinx.Graphics.Vulkan/MemoryAllocator.cs'
MEMORY_ALLOCATOR_BLOCK_LIST = 'src/Ryujinx.Graphics.Vulkan/MemoryAllocatorBlockList.cs'
BUFFER_MANAGER_VK = 'src/Ryujinx.Graphics.Vulkan/BufferManager.cs'
STAGING_BUFFER = 'src/Ryujinx.Graphics.Vulkan/StagingBuffer.cs'
PERSISTENT_FLUSH_BUFFER = 'src/Ryujinx.Graphics.Vulkan/PersistentFlushBuffer.cs'
BUFFER_HOLDER = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
TEXTURE_VIEW = 'src/Ryujinx.Graphics.Vulkan/TextureView.cs'
PIPELINE_LAYOUT_CACHE_ENTRY = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
PIPELINE_LAYOUT_CACHE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCache.cs'
BUFFER_CACHE = 'src/Ryujinx.Graphics.Gpu/Memory/BufferCache.cs'
GPU_CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
JIT_TRANSLATOR = 'src/Ryujinx.Cpu/LightningJit/Translator.cs'

BASELINE = {
    MEMORY_OWNER: 'e1846beb623a046d82e5c0d242adc576219bbec47bb0bbfbc6a42c950f02e841',
    CIRCULAR_SPAN_POOL: 'c167894bb19e2b431d2f611838e64a2ecd7b0d55a65dc2fb112765231cafeb81',
    THREADED_RENDERER: '0f2be15575e7d8190cac10460f6ffe4569caa1fd2865aa5cf71587b0c42c1a08',
    NSO_EXECUTABLE: '2598cb895ad3f934297fae7767b86fdd0a226ddd151d77885cbc2917f28b9cb2',
    IFILE: '29546928df1d4b3217c0b9794a444e7f6b563af525d0910d89893ce7c8ce3a1b',
    TEXTURE: '95b0cf5f7a1de43f0322ab5e195c580bee972c0719a4f903bf77e1594559ce4f',
    TEXTURE_STORAGE: 'cbe19e6f2c1868357f414a2daefaa3359761ce9a34f3b89df46998ab420346b2',
    MEMORY_ALLOCATOR: '2a1ce4524fcfcf8730ddd0f63d2d3aeffaaa560bb17fe1af582bfee0bc1d6071',
    MEMORY_ALLOCATOR_BLOCK_LIST: '248bda7aa0c9af7706f8221d799d6eac2d39723f9849301b475ad8422faf204b',
    BUFFER_MANAGER_VK: '4044dfdde04092e200871039297af00e0a787451e690378a5edd2d1faa62bf44',
    STAGING_BUFFER: '9df664492142b5347b431b402ec0866300d8da68829ab716a929a54148798e0a',
    PERSISTENT_FLUSH_BUFFER: '1012eb3c77c5d3e471d2527e3b3ebc804f01c7f61b52f7e6dc37f9bb403b3200',
    BUFFER_HOLDER: '3c2259781f3bd91e42a4b94c420f47e65e0691cb3c76c9585e623c8d749b6e37',
    TEXTURE_VIEW: '50f5e50d99ddeae73fc28942aeb30ff3de00a60a1e6bb0d0a789924f962e8568',
    PIPELINE_LAYOUT_CACHE_ENTRY: '91f1c55fb66d1ef773c4df9d2267a3b4adb91a7d049bc7a381a33c83d357b165',
    PIPELINE_LAYOUT_CACHE: '0c82e02ec2720939ee2feae92005b419d45086ac4aa7e4ef3bc6909aa8bd18db',
    BUFFER_CACHE: '5f4a5f51c7c69c4e7e68d11bf0fa3407ae1fce82821660a6886344c71d8926b0',
    GPU_CONTEXT: 'ee9446322c4404910a3388988281b3a1b82090a9570217c25d6adb49fa50a245',
    JIT_TRANSLATOR: '0e88490156749843129e4f818e1e0d4dfb569ea2863a855668c50128eda0fcc8',
}


# ---------------------------------------------------------------------------
# 1. MemoryOwner.cs: off-LOH NativeMemory backing for unmanaged buffers >= 85 KB
# ---------------------------------------------------------------------------
MEMORY_OWNER_PAIRS = (
    ('''        }
        
        private readonly int _length;
        private ArrayPooling.Holder? _holder;

        /// <summary>
        /// Initializes a new instance of the <see cref="MemoryOwner{T}"/> class with the specified parameters.
        /// </summary>
        /// <param name="length">The length of the new memory buffer to use</param>
        private MemoryOwner(int length)
        {
            _length = length;
            _holder = ArrayPooling.Get(length);
        }

        /// <summary>
        /// Creates a new <see cref="MemoryOwner{T}"/> instance with the specified length.
        /// </summary>
        /// <param name="length">The length of the new memory buffer to use</param>
        /// <returns>A <see cref="MemoryOwner{T}"/> instance of the requested length</returns>
        /// <exception cref="ArgumentOutOfRangeException">Thrown when <paramref name="length"/> is not valid</exception>
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public static MemoryOwner<T> Rent(int length) => new(length);

        /// <summary>
        /// Creates a new <see cref="MemoryOwner{T}"/> instance with the specified length and the content cleared.
        /// </summary>
        /// <param name="length">The length of the new memory buffer to use</param>
        /// <returns>A <see cref="MemoryOwner{T}"/> instance of the requested length and the content cleared</returns>
        /// <exception cref="ArgumentOutOfRangeException">Thrown when <paramref name="length"/> is not valid</exception>
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public static MemoryOwner<T> RentCleared(int length)
        {
            MemoryOwner<T> result = new(length);

            result._holder!.Array.AsSpan(0, length).Clear();

            return result;
        }

        /// <summary>
        /// Creates a new <see cref="MemoryOwner{T}"/> instance with the content copied from the specified buffer.
        /// </summary>
        /// <param name="buffer">The buffer to copy</param>
        /// <returns>A <see cref="MemoryOwner{T}"/> instance with the same length and content as <paramref name="buffer"/></returns>
        public static MemoryOwner<T> RentCopy(ReadOnlySpan<T> buffer)
        {
            MemoryOwner<T> result = new(buffer.Length);

            buffer.CopyTo(result._holder!.Array);

            return result;
        }

        /// <summary>
        /// Gets the number of items in the current instance.
        /// </summary>
        public int Length
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => _length;
        }

        /// <inheritdoc/>
        public Memory<T> Memory
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get
            {
                T[]? array = _holder?.Array;

                if (array is null)
                {
                    ThrowObjectDisposedException();
                }

                return new(array, 0, _length);
            }
        }

        /// <summary>
        /// Gets a <see cref="Span{T}"/> wrapping the memory belonging to the current instance.
        /// </summary>
        /// <remarks>
        /// Uses a trick made possible by the .NET 6+ runtime array layout.
        /// </remarks>
        public Span<T> Span
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get
            {
                T[]? array = _holder?.Array;

                if (array is null)
                {
                    ThrowObjectDisposedException();
                }

                ref T firstElementRef = ref MemoryMarshal.GetArrayDataReference(array);

                return MemoryMarshal.CreateSpan(ref firstElementRef, _length);
            }
        }

        /// <inheritdoc/>
        public void Dispose()
        {
            ArrayPooling.Holder? holder = Interlocked.Exchange(ref _holder, null);

            if (holder is not null)
            {
                ArrayPooling.Return(holder);
            }
        }''',
     '''        }

        // RewindBox (adapt_native_loh_image_pools_and_ram_trims): unmanaged buffers at or above the .NET LOH
        // threshold (85,000 bytes) are backed by NativeMemory so bursts never fragment the managed LOH with
        // permanent dead holes; a small bounded pool (16 MiB, 5 s idle) absorbs upload bursts without vm_allocate
        // churn and returns pages to the OS as soon as a burst subsides.
        private sealed class NativeBufferManager : MemoryManager<T>
        {
            private nint _ptr;
            public readonly int Capacity;
            public readonly long ByteLength;
            public long Returned;
            public LinkedListNode<NativeBufferManager>? AgeNode;
            public LinkedListNode<NativeBufferManager>? SizeNode;
            private int _pinCount;
            private int _pendingFree;

            public unsafe NativeBufferManager(int capacity, long byteLength, bool zeroed)
            {
                Capacity = capacity;
                ByteLength = byteLength;
                void* p = zeroed ? NativeMemory.AllocZeroed((nuint)byteLength) : NativeMemory.Alloc((nuint)byteLength);
                _ptr = (nint)p;
            }

            ~NativeBufferManager()
            {
                FreeUnpinned();
            }

            public bool IsPinned => Volatile.Read(ref _pinCount) != 0;

            public void FreeNow()
            {
                Volatile.Write(ref _pendingFree, 1);

                if (Volatile.Read(ref _pinCount) == 0)
                {
                    FreeUnpinned();
                }
            }

            private unsafe void FreeUnpinned()
            {
                nint ptr = Interlocked.Exchange(ref _ptr, 0);

                if (ptr != 0)
                {
                    NativeMemory.Free((void*)ptr);
                    GC.SuppressFinalize(this);
                }
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public unsafe Span<T> GetSpan(int length)
            {
                nint ptr = Volatile.Read(ref _ptr);

                if (ptr == 0)
                {
                    ThrowObjectDisposedException();
                }

                return MemoryMarshal.CreateSpan(ref Unsafe.AsRef<T>((void*)ptr), length);
            }

            public override Span<T> GetSpan() => GetSpan(Capacity);

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public Memory<T> GetMemory(int length)
            {
                if (Volatile.Read(ref _ptr) == 0)
                {
                    ThrowObjectDisposedException();
                }

                return CreateMemory(length);
            }

            public override unsafe MemoryHandle Pin(int elementIndex = 0)
            {
                Interlocked.Increment(ref _pinCount);
                nint ptr = Volatile.Read(ref _ptr);

                if (ptr == 0)
                {
                    Unpin();
                    ThrowObjectDisposedException();
                }

                if ((uint)elementIndex > (uint)Capacity)
                {
                    Unpin();
                    throw new ArgumentOutOfRangeException(nameof(elementIndex));
                }

                return new MemoryHandle((byte*)ptr + (nuint)elementIndex * (nuint)Unsafe.SizeOf<T>(), pinnable: this);
            }

            public override void Unpin()
            {
                if (Interlocked.Decrement(ref _pinCount) == 0 && Volatile.Read(ref _pendingFree) != 0)
                {
                    FreeUnpinned();
                }
            }

            protected override void Dispose(bool disposing)
            {
            }
        }

        private static class NativePooling
        {
            private const long NativeThresholdBytes = 85000;
            private const long MaxSingleNativeBytes = 8L * 1024 * 1024;
            private const long MaxNativePoolBytes = 16L * 1024 * 1024;
            private const int NativeIdleMilliseconds = 5000;

            // ReSharper disable once StaticMemberInGenericType
            private static readonly bool s_enabled = !RuntimeHelpers.IsReferenceOrContainsReferences<T>();
            // ReSharper disable once StaticMemberInGenericType
            private static readonly Lock _lock = new();
            private static readonly LinkedList<NativeBufferManager> _age = new();
            private static readonly Dictionary<int, LinkedList<NativeBufferManager>> _byLength = new();
            private static readonly Stack<LinkedList<NativeBufferManager>> _lists = new();
            // ReSharper disable once StaticMemberInGenericType
            private static long _pooledBytes;
            // ReSharper disable once StaticMemberInGenericType
            private static Timer? _timer;

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public static bool ShouldUseNative(int length)
            {
                return s_enabled && length > 0 && (long)length * Unsafe.SizeOf<T>() >= NativeThresholdBytes;
            }

            private static int ClassLength(int length)
            {
                long step = (1L << System.Numerics.BitOperations.Log2((uint)length)) >> 2;
                if (step < 1)
                {
                    step = 1;
                }

                long rounded = ((long)length + step - 1) / step * step;

                return rounded <= Array.MaxLength ? (int)rounded : length;
            }

            public static NativeBufferManager Get(int minimumSize, bool zeroed)
            {
                int classLen = ClassLength(minimumSize);
                NativeBufferManager? reused = null;

                lock (_lock)
                {
                    if (_byLength.TryGetValue(classLen, out LinkedList<NativeBufferManager>? sameLength))
                    {
                        reused = sameLength.Last!.Value;
                        RemoveLocked(reused);
                    }
                }

                if (reused is not null)
                {
                    if (zeroed)
                    {
                        reused.GetSpan(minimumSize).Clear();
                    }

                    return reused;
                }

                long byteLength = (long)classLen * Unsafe.SizeOf<T>();
                return new NativeBufferManager(classLen, byteLength, zeroed);
            }

            public static void Return(NativeBufferManager buffer)
            {
                if (buffer.IsPinned || buffer.ByteLength > MaxSingleNativeBytes)
                {
                    buffer.FreeNow();
                    return;
                }

                List<NativeBufferManager>? evicted = null;

                lock (_lock)
                {
                    while (_pooledBytes + buffer.ByteLength > MaxNativePoolBytes && _age.First is { } oldest)
                    {
                        NativeBufferManager victim = oldest.Value;
                        RemoveLocked(victim);
                        (evicted ??= new()).Add(victim);
                    }

                    buffer.Returned = Environment.TickCount64;
                    buffer.AgeNode ??= new LinkedListNode<NativeBufferManager>(buffer);
                    _age.AddLast(buffer.AgeNode);

                    if (!_byLength.TryGetValue(buffer.Capacity, out LinkedList<NativeBufferManager>? sameLength))
                    {
                        sameLength = _lists.TryPop(out LinkedList<NativeBufferManager>? reusable) ? reusable : new();
                        _byLength[buffer.Capacity] = sameLength;
                    }

                    buffer.SizeNode ??= new LinkedListNode<NativeBufferManager>(buffer);
                    sameLength.AddLast(buffer.SizeNode);
                    _pooledBytes += buffer.ByteLength;

                    if (_age.Count == 1)
                    {
                        (_timer ??= new Timer(ReleaseIdle)).Change(NativeIdleMilliseconds, Timeout.Infinite);
                    }
                }

                if (evicted is not null)
                {
                    for (int i = 0; i < evicted.Count; i++)
                    {
                        evicted[i].FreeNow();
                    }
                }
            }

            private static void RemoveLocked(NativeBufferManager buffer)
            {
                LinkedList<NativeBufferManager> sameLength = buffer.SizeNode!.List!;
                _age.Remove(buffer.AgeNode!);
                sameLength.Remove(buffer.SizeNode);
                _pooledBytes -= buffer.ByteLength;

                if (sameLength.Count == 0)
                {
                    _byLength.Remove(buffer.Capacity);
                    _lists.Push(sameLength);
                }
            }

            private static void ReleaseIdle(object? state)
            {
                List<NativeBufferManager>? expired = null;

                lock (_lock)
                {
                    long now = Environment.TickCount64;

                    while (_age.First is { } oldest && now - oldest.Value.Returned >= NativeIdleMilliseconds)
                    {
                        NativeBufferManager victim = oldest.Value;
                        RemoveLocked(victim);
                        (expired ??= new()).Add(victim);
                    }

                    if (_age.First is { } next)
                    {
                        _timer!.Change(Math.Max(1, next.Value.Returned + NativeIdleMilliseconds - now), Timeout.Infinite);
                    }
                }

                if (expired is not null)
                {
                    for (int i = 0; i < expired.Count; i++)
                    {
                        expired[i].FreeNow();
                    }
                }
            }
        }
        
        private readonly int _length;
        private ArrayPooling.Holder? _holder;
        private NativeBufferManager? _native;

        /// <summary>
        /// Initializes a new instance of the <see cref="MemoryOwner{T}"/> class with the specified parameters.
        /// </summary>
        /// <param name="length">The length of the new memory buffer to use</param>
        private MemoryOwner(int length, bool zeroed = false)
        {
            _length = length;

            if (NativePooling.ShouldUseNative(length))
            {
                _native = NativePooling.Get(length, zeroed);
            }
            else
            {
                _holder = ArrayPooling.Get(length);
            }
        }

        /// <summary>
        /// Creates a new <see cref="MemoryOwner{T}"/> instance with the specified length.
        /// </summary>
        /// <param name="length">The length of the new memory buffer to use</param>
        /// <returns>A <see cref="MemoryOwner{T}"/> instance of the requested length</returns>
        /// <exception cref="ArgumentOutOfRangeException">Thrown when <paramref name="length"/> is not valid</exception>
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public static MemoryOwner<T> Rent(int length) => new(length);

        /// <summary>
        /// Creates a new <see cref="MemoryOwner{T}"/> instance with the specified length and the content cleared.
        /// </summary>
        /// <param name="length">The length of the new memory buffer to use</param>
        /// <returns>A <see cref="MemoryOwner{T}"/> instance of the requested length and the content cleared</returns>
        /// <exception cref="ArgumentOutOfRangeException">Thrown when <paramref name="length"/> is not valid</exception>
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public static MemoryOwner<T> RentCleared(int length)
        {
            MemoryOwner<T> result = new(length, zeroed: true);

            if (result._holder is not null)
            {
                result._holder.Array.AsSpan(0, length).Clear();
            }

            return result;
        }

        /// <summary>
        /// Creates a new <see cref="MemoryOwner{T}"/> instance with the content copied from the specified buffer.
        /// </summary>
        /// <param name="buffer">The buffer to copy</param>
        /// <returns>A <see cref="MemoryOwner{T}"/> instance with the same length and content as <paramref name="buffer"/></returns>
        public static MemoryOwner<T> RentCopy(ReadOnlySpan<T> buffer)
        {
            MemoryOwner<T> result = new(buffer.Length);

            buffer.CopyTo(result.Span);

            return result;
        }

        /// <summary>
        /// Gets the number of items in the current instance.
        /// </summary>
        public int Length
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => _length;
        }

        /// <inheritdoc/>
        public Memory<T> Memory
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get
            {
                NativeBufferManager? native = _native;

                if (native is not null)
                {
                    return native.GetMemory(_length);
                }

                T[]? array = _holder?.Array;

                if (array is null)
                {
                    ThrowObjectDisposedException();
                }

                return new(array, 0, _length);
            }
        }

        /// <summary>
        /// Gets a <see cref="Span{T}"/> wrapping the memory belonging to the current instance.
        /// </summary>
        /// <remarks>
        /// Uses a trick made possible by the .NET 6+ runtime array layout.
        /// </remarks>
        public Span<T> Span
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get
            {
                NativeBufferManager? native = _native;

                if (native is not null)
                {
                    return native.GetSpan(_length);
                }

                T[]? array = _holder?.Array;

                if (array is null)
                {
                    ThrowObjectDisposedException();
                }

                ref T firstElementRef = ref MemoryMarshal.GetArrayDataReference(array);

                return MemoryMarshal.CreateSpan(ref firstElementRef, _length);
            }
        }

        /// <inheritdoc/>
        public void Dispose()
        {
            NativeBufferManager? native = Interlocked.Exchange(ref _native, null);

            if (native is not null)
            {
                NativePooling.Return(native);
                return;
            }

            ArrayPooling.Holder? holder = Interlocked.Exchange(ref _holder, null);

            if (holder is not null)
            {
                ArrayPooling.Return(holder);
            }
        }'''),
)


# ---------------------------------------------------------------------------
# 2. CircularSpanPool.cs + ThreadedRenderer.cs: off-LOH 32 MiB native ring
# ---------------------------------------------------------------------------
CIRCULAR_SPAN_POOL_PAIRS = (
    ('''    class CircularSpanPool
    {
        private readonly ThreadedRenderer _renderer;
        private readonly byte[] _pool;
        private readonly int _size;

        private int _producerPtr;
        private int _producerSkipPosition = -1;
        private int _consumerPtr;

        public CircularSpanPool(ThreadedRenderer renderer, int size)
        {
            _renderer = renderer;
            _size = size;
            _pool = new byte[size];
        }''',
     '''    // RewindBox (adapt_native_loh_image_pools_and_ram_trims): back the 32 MiB circular span pool with
    // NativeMemory.AllocZeroed so it stays off the .NET LOH, faults only touched pages on Darwin, and returns
    // pages to the OS on renderer dispose.
    class CircularSpanPool : IDisposable
    {
        private readonly ThreadedRenderer _renderer;
        private nint _pool;
        private readonly int _size;

        private int _producerPtr;
        private int _producerSkipPosition = -1;
        private int _consumerPtr;

        public unsafe CircularSpanPool(ThreadedRenderer renderer, int size)
        {
            _renderer = renderer;
            _size = size;
            _pool = (nint)NativeMemory.AllocZeroed((nuint)size);
        }

        ~CircularSpanPool()
        {
            ReleasePool();
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private unsafe Span<byte> PoolSpan(int index, int size)
        {
            return new Span<byte>((byte*)_pool + index, size);
        }

        private unsafe void ReleasePool()
        {
            nint pool = Interlocked.Exchange(ref _pool, 0);

            if (pool != 0)
            {
                NativeMemory.Free((void*)pool);
                GC.SuppressFinalize(this);
            }
        }

        public void Dispose()
        {
            ReleasePool();
        }'''),
    ('''            data.CopyTo(MemoryMarshal.Cast<byte, T>(new Span<byte>(_pool).Slice(index, size)));''',
     '''            data.CopyTo(MemoryMarshal.Cast<byte, T>(PoolSpan(index, size)));'''),
    ('''            return MemoryMarshal.Cast<byte, T>(new Span<byte>(_pool).Slice(_consumerPtr, size));''',
     '''            return MemoryMarshal.Cast<byte, T>(PoolSpan(_consumerPtr, size));'''),
)

THREADED_RENDERER_PAIRS = (
    ('''            // Dispose the renderer.
            _baseRenderer.Dispose();

            // Dispose events.''',
     '''            // Dispose the renderer.
            _baseRenderer.Dispose();

            // RewindBox (adapt_native_loh_image_pools_and_ram_trims): release the native span pool once both
            // GPU producer and render consumer have exited.
            _spanPool.Dispose();

            // Dispose events.'''),
)


# ---------------------------------------------------------------------------
# 3. NsoExecutable.cs: zero-LOH streaming scan in PrintRoSectionInfo
# ---------------------------------------------------------------------------
NSO_EXECUTABLE_PAIRS = (
    ('''using System;
using System.Text;
using System.Text.RegularExpressions;''',
     '''using System;
using System.Collections.Generic;
using System.Text;
using System.Text.RegularExpressions;'''),
    ('''        private void PrintRoSectionInfo()
        {
            string rawTextBuffer = Encoding.ASCII.GetString(Ro);
            StringBuilder stringBuilder = new();

            string modulePath = null;

            if (BitConverter.ToInt32(Ro[..4]) == 0)
            {
                int length = BitConverter.ToInt32(Ro.Slice(4, 4));
                if (length > 0)
                {
                    modulePath = Encoding.UTF8.GetString(Ro.Slice(8, length));
                }
            }

            if (string.IsNullOrEmpty(modulePath))
            {
                Match moduleMatch = Patterns.Module.Match(rawTextBuffer);
                if (moduleMatch.Success)
                {
                    modulePath = moduleMatch.Value;
                }
            }

            stringBuilder.AppendLine($"    Module: {modulePath}");

            Match fsSdkMatch = Patterns.FsSdk.Match(rawTextBuffer);
            if (fsSdkMatch.Success)
            {
                stringBuilder.AppendLine($"    FS SDK Version: {fsSdkMatch.Value.Replace("sdk_version: ", string.Empty)}");
            }

            MatchCollection sdkMwMatches = Patterns.SdkMw.Matches(rawTextBuffer);
            if (sdkMwMatches.Count != 0)
            {
                string libHeader = "    SDK Libraries: ";
                string libContent = string.Join($"\\n{new string(' ', libHeader.Length)}", sdkMwMatches);

                stringBuilder.AppendLine($"{libHeader}{libContent}");
            }

            if (stringBuilder.Length > 0)
            {
                Logger.Info?.Print(LogClass.Loader, $"{Name}:\\n{stringBuilder.ToString().TrimEnd('\\r', '\\n')}");
            }
        }''',
     '''        private void PrintRoSectionInfo()
        {
            // RewindBox (adapt_native_loh_image_pools_and_ram_trims): scan Ro in 64 KiB SOH chunks instead of
            // decoding the entire RO section into a 2xRoSize UTF-16 LOH string (~80-120 MiB on large NSOs).
            if (Logger.Info == null)
            {
                return;
            }

            ReadOnlySpan<byte> ro = Ro;
            StringBuilder stringBuilder = new();

            string modulePath = null;

            if (ro.Length >= 8 && BitConverter.ToInt32(ro[..4]) == 0)
            {
                int length = BitConverter.ToInt32(ro.Slice(4, 4));
                if (length > 0 && length <= ro.Length - 8)
                {
                    modulePath = Encoding.UTF8.GetString(ro.Slice(8, length));
                }
            }

            const int chunkChars = 32 * 1024;
            const int overlap = 512;
            const int stride = chunkChars - overlap;
            char[] chunk = new char[Math.Min(chunkChars, Math.Max(1, ro.Length))];
            string fsSdk = null;
            List<string> sdkMwMatches = null;
            int lastSdkMwEnd = -1;

            for (int offset = 0; offset < ro.Length;)
            {
                int sliceLen = Math.Min(chunk.Length, ro.Length - offset);
                bool isLast = offset + sliceLen >= ro.Length;
                int chars = Encoding.ASCII.GetChars(ro.Slice(offset, sliceLen), chunk);
                ReadOnlySpan<char> span = chunk.AsSpan(0, chars);

                if (string.IsNullOrEmpty(modulePath))
                {
                    foreach (ValueMatch match in Patterns.Module.EnumerateMatches(span))
                    {
                        if (!isLast && match.Index + match.Length == chars)
                        {
                            continue;
                        }

                        modulePath = new string(span.Slice(match.Index, match.Length));
                        break;
                    }
                }

                if (fsSdk == null)
                {
                    foreach (ValueMatch match in Patterns.FsSdk.EnumerateMatches(span))
                    {
                        if (!isLast && match.Index + match.Length == chars)
                        {
                            continue;
                        }

                        fsSdk = new string(span.Slice(match.Index, match.Length)).Replace("sdk_version: ", string.Empty);
                        break;
                    }
                }

                foreach (ValueMatch match in Patterns.SdkMw.EnumerateMatches(span))
                {
                    if (!isLast && match.Index + match.Length == chars)
                    {
                        continue;
                    }

                    int absStart = offset + match.Index;
                    if (absStart < lastSdkMwEnd)
                    {
                        continue;
                    }

                    lastSdkMwEnd = absStart + match.Length;
                    (sdkMwMatches ??= new List<string>()).Add(new string(span.Slice(match.Index, match.Length)));
                }

                if (isLast)
                {
                    break;
                }

                offset += stride;
            }

            stringBuilder.AppendLine($"    Module: {modulePath}");

            if (fsSdk != null)
            {
                stringBuilder.AppendLine($"    FS SDK Version: {fsSdk}");
            }

            if (sdkMwMatches != null && sdkMwMatches.Count != 0)
            {
                string libHeader = "    SDK Libraries: ";
                string libContent = string.Join($"\\n{new string(' ', libHeader.Length)}", sdkMwMatches);

                stringBuilder.AppendLine($"{libHeader}{libContent}");
            }

            if (stringBuilder.Length > 0)
            {
                Logger.Info?.Print(LogClass.Loader, $"{Name}:\\n{stringBuilder.ToString().TrimEnd('\\r', '\\n')}");
            }
        }'''),
)


# ---------------------------------------------------------------------------
# 4. IFile.cs: rent MemoryOwner<byte> instead of new byte[] on Write
# ---------------------------------------------------------------------------
IFILE_PAIRS = (
    ('''using Ryujinx.Common;
using Ryujinx.Memory;''',
     '''using Ryujinx.Common;
using Ryujinx.Common.Memory;
using Ryujinx.Memory;
using System;'''),
    ('''            byte[] data = new byte[context.Request.SendBuff[0].Size];

            context.Memory.Read(position, data);

            return (ResultCode)_baseFile.Get.Write(offset, new InBuffer(data), size, writeOption).Value;''',
     '''            // RewindBox (adapt_native_loh_image_pools_and_ram_trims): rent pooled/native scratch memory instead of
            // allocating a fresh managed array on every guest file write.
            using MemoryOwner<byte> data = MemoryOwner<byte>.Rent((int)context.Request.SendBuff[0].Size);
            Span<byte> dataSpan = data.Span;

            context.Memory.Read(position, dataSpan);

            return (ResultCode)_baseFile.Get.Write(offset, new InBuffer(dataSpan), size, writeOption).Value;'''),
)


# ---------------------------------------------------------------------------
# 5. Texture.cs: move _currentData from managed byte[] to MemoryOwner<byte>
# ---------------------------------------------------------------------------
TEXTURE_PAIRS = (
    ('''        private int _updateCount;
        private byte[] _currentData;''',
     '''        private int _updateCount;
        private MemoryOwner<byte> _currentData; // RewindBox (adapt_native_loh_image_pools_and_ram_trims)'''),
    ('''                    bool dataMatches = _currentData != null && data.SequenceEqual(_currentData);
                    if (dataMatches)
                    {
                        return;
                    }

                    if (_currentData == null || _currentData.Length != data.Length)
                    {
                        _currentData = new byte[data.Length];
                    }

                    data.CopyTo(_currentData);''',
     '''                    bool dataMatches = _currentData != null && data.SequenceEqual(_currentData.Span);
                    if (dataMatches)
                    {
                        return;
                    }

                    if (_currentData == null || _currentData.Length != data.Length)
                    {
                        _currentData?.Dispose();
                        _currentData = MemoryOwner<byte>.Rent(data.Length);
                    }

                    data.CopyTo(_currentData.Span);'''),
    ('''            HostTexture.SetData(data, layer, level);

            _currentData = null;

            _hasData = true;''',
     '''            HostTexture.SetData(data, layer, level);

            _currentData?.Dispose();
            _currentData = null;

            _hasData = true;'''),
    ('''            HostTexture.SetData(data, layer, level, region);

            _currentData = null;

            _hasData = true;''',
     '''            HostTexture.SetData(data, layer, level, region);

            _currentData?.Dispose();
            _currentData = null;

            _hasData = true;'''),
    ('''            MoveInvalidatedSequence(); // RewindBox (adapt_array_sync_epochs)

            _currentData = null;
            HostTexture.Release();''',
     '''            MoveInvalidatedSequence(); // RewindBox (adapt_array_sync_epochs)

            _currentData?.Dispose();
            _currentData = null;
            HostTexture.Release();'''),
)


# ---------------------------------------------------------------------------
# 6. TextureStorage.cs + MemoryAllocator.cs + MemoryAllocatorBlockList.cs + BufferManager.cs
# ---------------------------------------------------------------------------
TEXTURE_STORAGE_PAIRS = (
    ('''                // RewindBox (adapt_descriptor_cache_image_pools_and_gpu_paths): pool small compressed non-attachment
                // textures on iOS into ForBuffer=false 1 MiB blocks so MoltenVK does not allocate one MTLHeap per
                // small BC/ASTC/ETC2 texture. Render targets, depth/stencil, MSAA, and uncompressed textures stay on
                // ordinary allocations; BindImageMemory failure falls back cleanly to a dedicated allocation.
                bool poolSmallImage = false;
                if (OperatingSystem.IsIOS() &&
                    (usage & (ImageUsageFlags.ColorAttachmentBit | ImageUsageFlags.DepthStencilAttachmentBit)) == 0 &&
                    info.Samples <= 1 &&
                    info.BlockWidth > 1 &&
                    requirements.Size > 0 &&
                    requirements.Size <= 64 * 1024 &&
                    requirements.Alignment > 0 &&
                    requirements.Alignment <= (ulong)Environment.SystemPageSize)
                {
                    MemoryDedicatedRequirements dedicated = new() { SType = StructureType.MemoryDedicatedRequirements };
                    MemoryRequirements2 requirements2 = new() { SType = StructureType.MemoryRequirements2, PNext = &dedicated };
                    ImageMemoryRequirementsInfo2 imageInfo = new()
                    {
                        SType = StructureType.ImageMemoryRequirementsInfo2,
                        Image = _image,
                    };
                    gd.Api.GetImageMemoryRequirements2(device, &imageInfo, &requirements2);
                    requirements = requirements2.MemoryRequirements;
                    poolSmallImage = !dedicated.RequiresDedicatedAllocation &&
                        !dedicated.PrefersDedicatedAllocation &&
                        requirements.Size > 0 &&
                        requirements.Size <= 64 * 1024 &&
                        requirements.Alignment > 0 &&
                        requirements.Alignment <= (ulong)Environment.SystemPageSize;
                }''',
     '''                // RewindBox (adapt_native_loh_image_pools_and_ram_trims): pool small non-depth/non-MSAA textures on
                // iOS into ForBuffer=false 2 MiB placement blocks so MoltenVK shares MTLHeaps instead of allocating
                // one MTLHeap per small texture (~88-103 MiB alignment/rounding overhead across ~8k textures).
                // MoltenVK hints PrefersDedicatedAllocation=true even on placement-capable images; only
                // RequiresDedicatedAllocation forbids sub-allocation, and BindImageMemory failure falls back cleanly
                // to a dedicated allocation below.
                bool poolSmallImage = false;
                bool isCompressed = info.BlockWidth > 1;
                ulong maxPoolImageSize = isCompressed ? 256UL * 1024 : 64UL * 1024;
                if (OperatingSystem.IsIOS() &&
                    (usage & ImageUsageFlags.DepthStencilAttachmentBit) == 0 &&
                    (!isCompressed || (usage & ImageUsageFlags.ColorAttachmentBit) == 0) &&
                    info.Samples <= 1 &&
                    requirements.Size > 0 &&
                    requirements.Size <= maxPoolImageSize &&
                    requirements.Alignment > 0 &&
                    requirements.Alignment <= 64UL * 1024)
                {
                    MemoryDedicatedRequirements dedicated = new() { SType = StructureType.MemoryDedicatedRequirements };
                    MemoryRequirements2 requirements2 = new() { SType = StructureType.MemoryRequirements2, PNext = &dedicated };
                    ImageMemoryRequirementsInfo2 imageInfo = new()
                    {
                        SType = StructureType.ImageMemoryRequirementsInfo2,
                        Image = _image,
                    };
                    gd.Api.GetImageMemoryRequirements2(device, &imageInfo, &requirements2);
                    requirements = requirements2.MemoryRequirements;
                    poolSmallImage = !dedicated.RequiresDedicatedAllocation &&
                        requirements.Size > 0 &&
                        requirements.Size <= maxPoolImageSize &&
                        requirements.Alignment > 0 &&
                        requirements.Alignment <= 64UL * 1024;
                }'''),
)

MEMORY_ALLOCATOR_PAIRS = (
    ('''                // RewindBox (adapt_small_buffer_pools): one list per memory type and pool; every pool has blocks of the
                // same size.
                MemoryAllocatorBlockList newBl = new(_api, _device, memoryTypeIndex,
                    pool != MemoryAllocatorBlockList.OrdinaryList ? MemoryAllocatorBlockList.PooledBlockSize : _poolBlockSize,
                    isBuffer, pool);''',
     '''                // RewindBox (adapt_small_buffer_pools + adapt_native_loh_image_pools_and_ram_trims): one list per
                // memory type and pool; image pools use 2 MiB blocks so textures up to 256 KiB pack efficiently.
                int listBlockSize = pool == MemoryAllocatorBlockList.OrdinaryList
                    ? _poolBlockSize
                    : isBuffer
                        ? MemoryAllocatorBlockList.PooledBlockSize
                        : MemoryAllocatorBlockList.PooledImageBlockSize;
                MemoryAllocatorBlockList newBl = new(_api, _device, memoryTypeIndex, listBlockSize, isBuffer, pool);'''),
)

MEMORY_ALLOCATOR_BLOCK_LIST_PAIRS = (
    ('''        internal const int PooledBlockSize = 1024 * 1024;

        // RewindBox (adapt_small_buffer_pools): the size of a pool follows its own free space. A request that no block can
        // hold adds a block only while the blocks hold at most this much free space; beyond it the pool is fragmented for
        // that size and the request gets memory of its own. A block with nothing left in it is released at once (Free).
        private const long MaxPooledFreeBytes = 4 * 1024 * 1024;
        private long _pooledFreeBytes;
        internal int Pool { get; }

        internal static int SizeClassPool(ulong size)
        {
            return size <= 4 * 1024 ? FirstSizeClassPool : size <= 16 * 1024 ? FirstSizeClassPool + 1 : FirstSizeClassPool + 2;
        }''',
     '''        internal const int PooledBlockSize = 1024 * 1024;
        internal const int PooledImageBlockSize = 2 * 1024 * 1024;

        // RewindBox (adapt_small_buffer_pools + adapt_native_loh_image_pools_and_ram_trims): the size of a pool
        // follows its own free space. Buffers cap pooled free bytes at 8 MiB and 2 MiB image pools at 16 MiB so
        // hundreds of 64-256 KiB textures do not spill back into per-texture MTLHeaps. Empty blocks are released at once.
        private long MaxPooledFreeBytes => ForBuffer ? 8L * 1024 * 1024 : 16L * 1024 * 1024;
        private long _pooledFreeBytes;
        internal int Pool { get; }

        internal static int SizeClassPool(ulong size)
        {
            return size <= 4 * 1024 ? FirstSizeClassPool
                : size <= 16 * 1024 ? FirstSizeClassPool + 1
                : size <= 64 * 1024 ? FirstSizeClassPool + 2
                : size <= 128 * 1024 ? FirstSizeClassPool + 3
                : FirstSizeClassPool + 4;
        }'''),
)

BUFFER_MANAGER_VK_PAIRS = (
    ('''            try
            {
                StagingBuffer staging = new(gd, this);

                if (staging.IsValid)''',
     '''            try
            {
                // RewindBox (adapt_native_loh_image_pools_and_ram_trims): 8 MiB texture staging ring on iOS saves
                // 8 MiB permanent mapped VRAM; uploads larger than 8 MiB already fall back to a temporary buffer.
                int stagingSize = OperatingSystem.IsIOS() ? 8 * 1024 * 1024 : StagingBuffer.BufferSize;
                StagingBuffer staging = new(gd, this, stagingSize);

                if (staging.IsValid)'''),
    ('''            bool poolSmallBuffer = false;
            if (!sparseCompatible && OperatingSystem.IsIOS() &&
                requirements.Size <= 64 * 1024 && requirements.Alignment <= (ulong)Environment.SystemPageSize)
            {
                MemoryDedicatedRequirements dedicated = new() { SType = StructureType.MemoryDedicatedRequirements };
                MemoryRequirements2 requirements2 = new() { SType = StructureType.MemoryRequirements2, PNext = &dedicated };
                BufferMemoryRequirementsInfo2 bufferInfo = new()
                {
                    SType = StructureType.BufferMemoryRequirementsInfo2,
                    Buffer = buffer,
                };
                gd.Api.GetBufferMemoryRequirements2(_device, &bufferInfo, &requirements2);
                requirements = requirements2.MemoryRequirements;
                poolSmallBuffer = !dedicated.RequiresDedicatedAllocation && !dedicated.PrefersDedicatedAllocation &&
                    requirements.Size <= 64 * 1024 && requirements.Alignment <= (ulong)Environment.SystemPageSize;
            }''',
     '''            bool poolSmallBuffer = false;
            if (!sparseCompatible && OperatingSystem.IsIOS() &&
                requirements.Size <= 128 * 1024 && requirements.Alignment <= 64UL * 1024)
            {
                MemoryDedicatedRequirements dedicated = new() { SType = StructureType.MemoryDedicatedRequirements };
                MemoryRequirements2 requirements2 = new() { SType = StructureType.MemoryRequirements2, PNext = &dedicated };
                BufferMemoryRequirementsInfo2 bufferInfo = new()
                {
                    SType = StructureType.BufferMemoryRequirementsInfo2,
                    Buffer = buffer,
                };
                gd.Api.GetBufferMemoryRequirements2(_device, &bufferInfo, &requirements2);
                requirements = requirements2.MemoryRequirements;
                poolSmallBuffer = !dedicated.RequiresDedicatedAllocation &&
                    requirements.Size <= 128 * 1024 && requirements.Alignment <= 64UL * 1024;
            }'''),
)


# ---------------------------------------------------------------------------
# 7. StagingBuffer.cs: configurable power-of-two bufferSize
# ---------------------------------------------------------------------------
STAGING_BUFFER_PAIRS = (
    ('''        private readonly VulkanRenderer _gd;
        private readonly BufferHolder _buffer;
        private readonly int _resourceAlignment;''',
     '''        private readonly VulkanRenderer _gd;
        private readonly BufferHolder _buffer;
        private readonly int _bufferSize;
        private readonly int _resourceAlignment;'''),
    ('''        public StagingBuffer(VulkanRenderer gd, BufferManager bufferManager)
        {
            _gd = gd;
            Handle = bufferManager.CreateWithHandle(gd, BufferSize, out _buffer);
            _pendingCopies = new Queue<PendingCopy>();
            _freeSize = BufferSize;
            _resourceAlignment = (int)gd.Capabilities.MinResourceAlignment;
        }''',
     '''        public StagingBuffer(VulkanRenderer gd, BufferManager bufferManager, int bufferSize = BufferSize)
        {
            Debug.Assert(bufferSize > 0 && (bufferSize & (bufferSize - 1)) == 0);
            _gd = gd;
            _bufferSize = bufferSize;
            Handle = bufferManager.CreateWithHandle(gd, _bufferSize, out _buffer);
            _pendingCopies = new Queue<PendingCopy>();
            _freeSize = _bufferSize;
            _resourceAlignment = (int)gd.Capabilities.MinResourceAlignment;
        }'''),
    ('''            int offset = _freeOffset;
            int capacity = BufferSize - offset;''',
     '''            int offset = _freeOffset;
            int capacity = _bufferSize - offset;'''),
    ('''            _freeOffset = (offset + data.Length) & (BufferSize - 1);''',
     '''            _freeOffset = (offset + data.Length) & (_bufferSize - 1);'''),
    ('''        public bool TryPushData(CommandBufferScoped cbs, Action endRenderPass, BufferHolder dst, int dstOffset, ReadOnlySpan<byte> data)
        {
            if (data.Length > BufferSize)''',
     '''        public bool TryPushData(CommandBufferScoped cbs, Action endRenderPass, BufferHolder dst, int dstOffset, ReadOnlySpan<byte> data)
        {
            if (data.Length > _bufferSize)'''),
    ('''            int capacity = Math.Min(_freeSize, BufferSize - offset);
            int reservedLength = size + padding;
            if (capacity < size)
            {
                offset = 0; // Place at start.
                reservedLength += capacity;
            }

            _freeOffset = (_freeOffset + reservedLength) & (BufferSize - 1);''',
     '''            int capacity = Math.Min(_freeSize, _bufferSize - offset);
            int reservedLength = size + padding;
            if (capacity < size)
            {
                offset = 0; // Place at start.
                reservedLength += capacity;
            }

            _freeOffset = (_freeOffset + reservedLength) & (_bufferSize - 1);'''),
    ('''            int endOffset = (_freeOffset + _freeSize) & (BufferSize - 1);

            return Math.Max(
                Math.Min(_freeSize - padding, BufferSize - alignedFreeOffset),''',
     '''            int endOffset = (_freeOffset + _freeSize) & (_bufferSize - 1);

            return Math.Max(
                Math.Min(_freeSize - padding, _bufferSize - alignedFreeOffset),'''),
    ('''        public unsafe StagingBufferReserved? TryReserveData(CommandBufferScoped cbs, int size, int alignment)
        {
            if (size > BufferSize)''',
     '''        public unsafe StagingBufferReserved? TryReserveData(CommandBufferScoped cbs, int size, int alignment)
        {
            if (size > _bufferSize)'''),
)


# ---------------------------------------------------------------------------
# 8. PersistentFlushBuffer.cs + BufferHolder.cs + TextureView.cs: cap persistent flush at 1 MiB
# ---------------------------------------------------------------------------
PERSISTENT_FLUSH_BUFFER_PAIRS = (
    ('''        private readonly VulkanRenderer _gd;

        private BufferHolder _flushStorage;''',
     '''        // RewindBox (adapt_native_loh_image_pools_and_ram_trims): cap the per-thread persistent flush buffer at
        // 1 MiB so infrequent large GPU readbacks do not permanently pin multi-MiB mapped VRAM per thread.
        private const int MaxPersistentFlushBytes = 1024 * 1024;

        private readonly VulkanRenderer _gd;

        private BufferHolder _flushStorage;'''),
    ('''            flushStorage.WaitForFences();
            srcBuffer?.DecrementReferenceCount();
            return flushStorage.GetDataStorage(0, size);
        }

        public Span<byte> GetTextureData(CommandBufferPool cbp, TextureView view, int size)''',
     '''            flushStorage.WaitForFences();
            srcBuffer?.DecrementReferenceCount();
            return flushStorage.GetDataStorage(0, size);
        }

        public PinnedSpan<byte> GetBufferDataPinned(CommandBufferPool cbp, BufferHolder buffer, int offset, int size)
        {
            BufferHolder transient = null;
            BufferHolder flushStorage = size > MaxPersistentFlushBytes
                ? (transient = _gd.BufferManager.Create(_gd, size, temporary: true))
                : ResizeIfNeeded(size);

            try
            {
                Auto<DisposableBuffer> srcBuffer;

                using (CommandBufferScoped cbs = cbp.Rent())
                {
                    srcBuffer = buffer.GetBuffer(cbs.CommandBuffer);
                    Auto<DisposableBuffer> dstBuffer = flushStorage.GetBuffer(cbs.CommandBuffer);

                    if (srcBuffer.TryIncrementReferenceCount())
                    {
                        BufferHolder.Copy(_gd, cbs, srcBuffer, dstBuffer, offset, 0, size, registerSrcUsage: false);
                    }
                    else
                    {
                        srcBuffer = null;
                    }
                }

                flushStorage.WaitForFences();
                srcBuffer?.DecrementReferenceCount();
                Span<byte> span = flushStorage.GetDataStorage(0, size);
                return transient != null
                    ? PinnedSpan<byte>.UnsafeFromSpan(span, transient.Dispose)
                    : PinnedSpan<byte>.UnsafeFromSpan(span);
            }
            catch
            {
                transient?.Dispose();
                throw;
            }
        }

        public Span<byte> GetTextureData(CommandBufferPool cbp, TextureView view, int size, out BufferHolder transient)
        {
            TextureCreateInfo info = view.Info;
            Auto<DisposableImage> imageAuto = AcquireImage(view);
            transient = null;
            BufferHolder flushStorage = size > MaxPersistentFlushBytes
                ? (transient = _gd.BufferManager.Create(_gd, size, temporary: true))
                : ResizeIfNeeded(size);

            try
            {
                try
                {
                    using (CommandBufferScoped cbs = cbp.Rent())
                    {
                        Buffer buffer = flushStorage.GetBuffer(cbs.CommandBuffer).Get(cbs).Value;
                        Image image = imageAuto.Get(cbs).Value;

                        view.CopyFromOrToBuffer(cbs.CommandBuffer, buffer, image, size, true, 0, 0, info.GetLayers(), info.Levels, singleSlice: false);
                    }
                }
                finally
                {
                    imageAuto.DecrementReferenceCount();
                }

                flushStorage.WaitForFences();
                return flushStorage.GetDataStorage(0, size);
            }
            catch
            {
                transient?.Dispose();
                transient = null;
                throw;
            }
        }

        public Span<byte> GetTextureData(CommandBufferPool cbp, TextureView view, int size, int layer, int level, out BufferHolder transient)
        {
            Auto<DisposableImage> imageAuto = AcquireImage(view);
            transient = null;
            BufferHolder flushStorage = size > MaxPersistentFlushBytes
                ? (transient = _gd.BufferManager.Create(_gd, size, temporary: true))
                : ResizeIfNeeded(size);

            try
            {
                try
                {
                    using (CommandBufferScoped cbs = cbp.Rent())
                    {
                        Buffer buffer = flushStorage.GetBuffer(cbs.CommandBuffer).Get(cbs).Value;
                        Image image = imageAuto.Get(cbs).Value;

                        view.CopyFromOrToBuffer(cbs.CommandBuffer, buffer, image, size, true, layer, level, 1, 1, singleSlice: true);
                    }
                }
                finally
                {
                    imageAuto.DecrementReferenceCount();
                }

                flushStorage.WaitForFences();
                return flushStorage.GetDataStorage(0, size);
            }
            catch
            {
                transient?.Dispose();
                transient = null;
                throw;
            }
        }

        public Span<byte> GetTextureData(CommandBufferPool cbp, TextureView view, int size)'''),
    ('''        public void Dispose()
        {
            _flushStorage.Dispose();
        }''',
     '''        public void Dispose()
        {
            _flushStorage?.Dispose();
        }'''),
)

BUFFER_HOLDER_PAIRS = (
    ('''            if (_gd.CommandBufferPool.OwnedByCurrentThread)
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.BufferRead; // RewindBox (adapt_submit_causes)
                _gd.FlushAllCommands();

                result = resource.GetFlushBuffer().GetBufferData(_gd.CommandBufferPool, this, offset, size);
            }
            else
            {
                result = resource.GetFlushBuffer().GetBufferData(resource.GetPool(), this, offset, size);
            }

            _flushLock.ExitReadLock();

            // Flush buffer is pinned until the next GetBufferData on the thread, which is fine for current uses.
            return PinnedSpan<byte>.UnsafeFromSpan(result);''',
     '''            PinnedSpan<byte> pinned;

            if (_gd.CommandBufferPool.OwnedByCurrentThread)
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.BufferRead; // RewindBox (adapt_submit_causes)
                _gd.FlushAllCommands();

                pinned = resource.GetFlushBuffer().GetBufferDataPinned(_gd.CommandBufferPool, this, offset, size);
            }
            else
            {
                pinned = resource.GetFlushBuffer().GetBufferDataPinned(resource.GetPool(), this, offset, size);
            }

            _flushLock.ExitReadLock();

            return pinned;'''),
)

TEXTURE_VIEW_PAIRS = (
    ('''        public PinnedSpan<byte> GetData()
        {
            BackgroundResource resources = _gd.BackgroundResources.Get();

            if (_gd.CommandBufferPool.OwnedByCurrentThread)
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.TextureRead; // RewindBox (adapt_submit_causes)
                _gd.FlushAllCommands();

                return PinnedSpan<byte>.UnsafeFromSpan(GetData(_gd.CommandBufferPool, resources.GetFlushBuffer()));
            }

            return PinnedSpan<byte>.UnsafeFromSpan(GetData(resources.GetPool(), resources.GetFlushBuffer()));
        }

        public PinnedSpan<byte> GetData(int layer, int level)
        {
            BackgroundResource resources = _gd.BackgroundResources.Get();

            if (_gd.CommandBufferPool.OwnedByCurrentThread)
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.TextureRead; // RewindBox (adapt_submit_causes)
                _gd.FlushAllCommands();

                return PinnedSpan<byte>.UnsafeFromSpan(GetData(_gd.CommandBufferPool, resources.GetFlushBuffer(), layer, level));
            }

            return PinnedSpan<byte>.UnsafeFromSpan(GetData(resources.GetPool(), resources.GetFlushBuffer(), layer, level));
        }''',
     '''        public PinnedSpan<byte> GetData()
        {
            BackgroundResource resources = _gd.BackgroundResources.Get();

            if (_gd.CommandBufferPool.OwnedByCurrentThread)
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.TextureRead; // RewindBox (adapt_submit_causes)
                _gd.FlushAllCommands();

                return GetDataPinned(_gd.CommandBufferPool, resources.GetFlushBuffer());
            }

            return GetDataPinned(resources.GetPool(), resources.GetFlushBuffer());
        }

        public PinnedSpan<byte> GetData(int layer, int level)
        {
            BackgroundResource resources = _gd.BackgroundResources.Get();

            if (_gd.CommandBufferPool.OwnedByCurrentThread)
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.TextureRead; // RewindBox (adapt_submit_causes)
                _gd.FlushAllCommands();

                return GetDataPinned(_gd.CommandBufferPool, resources.GetFlushBuffer(), layer, level);
            }

            return GetDataPinned(resources.GetPool(), resources.GetFlushBuffer(), layer, level);
        }'''),
    ('''        private ReadOnlySpan<byte> GetData(CommandBufferPool cbp, PersistentFlushBuffer flushBuffer)
        {
            int size = 0;

            for (int level = 0; level < Info.Levels; level++)
            {
                size += Info.GetMipSize(level);
            }

            size = GetBufferDataLength(size);

            Span<byte> result = flushBuffer.GetTextureData(cbp, this, size);
            return GetDataFromBuffer(result, size, result);
        }

        private ReadOnlySpan<byte> GetData(CommandBufferPool cbp, PersistentFlushBuffer flushBuffer, int layer, int level)
        {
            int size = GetBufferDataLength(Info.GetMipSize(level));

            Span<byte> result = flushBuffer.GetTextureData(cbp, this, size, layer, level);
            return GetDataFromBuffer(result, size, result);
        }''',
     '''        private PinnedSpan<byte> GetDataPinned(CommandBufferPool cbp, PersistentFlushBuffer flushBuffer)
        {
            int size = 0;

            for (int level = 0; level < Info.Levels; level++)
            {
                size += Info.GetMipSize(level);
            }

            size = GetBufferDataLength(size);

            Span<byte> result = flushBuffer.GetTextureData(cbp, this, size, out BufferHolder transient);
            try
            {
                ReadOnlySpan<byte> output = GetDataFromBuffer(result, size, result);
                return transient != null
                    ? PinnedSpan<byte>.UnsafeFromSpan(output, transient.Dispose)
                    : PinnedSpan<byte>.UnsafeFromSpan(output);
            }
            catch
            {
                transient?.Dispose();
                throw;
            }
        }

        private PinnedSpan<byte> GetDataPinned(CommandBufferPool cbp, PersistentFlushBuffer flushBuffer, int layer, int level)
        {
            int size = GetBufferDataLength(Info.GetMipSize(level));

            Span<byte> result = flushBuffer.GetTextureData(cbp, this, size, layer, level, out BufferHolder transient);
            try
            {
                ReadOnlySpan<byte> output = GetDataFromBuffer(result, size, result);
                return transient != null
                    ? PinnedSpan<byte>.UnsafeFromSpan(output, transient.Dispose)
                    : PinnedSpan<byte>.UnsafeFromSpan(output);
            }
            catch
            {
                transient?.Dispose();
                throw;
            }
        }'''),
)


# ---------------------------------------------------------------------------
# 9. PipelineLayoutCacheEntry.cs + PipelineLayoutCache.cs: fix descriptor set over-retention
# ---------------------------------------------------------------------------
PIPELINE_LAYOUT_CACHE_ENTRY_PAIRS = (
    ('''        internal int TrimDescriptorSets(int epoch, int idleEpochs, bool pressure, int budget, ref int idleLayouts)
        {
            if (SharedWithHelper || _cachedSets == 0 || budget <= 0)
            {
                return 0;
            }

            int sets = _dsCacheCursor.Length;
            bool idle = epoch - _lastUseEpoch >= idleEpochs;
            // The slot of the last command buffer that used this layout still records while its submission count is the one
            // seen then: its first sets (the cursors) may be bound in it.
            bool lastRecording = _gd.CommandBufferPool.GetSubmissionCount(_dsLastCbIndex) == _dsLastSubmissionCount;
            int released = 0;

            for (int cb = 0; cb < _dsCache.Length; cb++)
            {
                for (int set = 0; set < sets; set++)
                {
                    int peakIndex = cb * sets + set;
                    int peak = _slotPeak[peakIndex];
                    int inUse = 0;

                    if (cb == _dsLastCbIndex)
                    {
                        peak = Math.Max(peak, _dsCacheCursor[set]);
                        inUse = lastRecording ? _dsCacheCursor[set] : 0;
                    }

                    int keep = idle ? inUse : Math.Max(inUse, peak + (pressure ? Math.Max(4, peak >> 2) : Math.Max(8, peak >> 1)));
                    List<Auto<DescriptorSetCollection>> list = _dsCache[cb][set];
                    int count = Math.Min(list.Count - keep, budget - released);

                    if (count > 0)
                    {
                        int start = list.Count - count;

                        for (int index = start; index < list.Count; index++)
                        {
                            list[index].Dispose();
                        }

                        list.RemoveRange(start, count);
                        released += count;
                        _cachedSets -= count;
                    }

                    _slotPeak[peakIndex] -= _slotPeak[peakIndex] >> 2;
                }
            }

            if (idle && _cachedSets == 0)
            {
                // Nothing of this layout is listed any more: its open pools go once their issued sets have (texture array
                // sets keep their own references).
                _descriptorSetManager.RetireCurrentPools();
                idleLayouts++;
            }

            return released;
        }''',
     '''        internal int TrimDescriptorSets(int epoch, int idleEpochs, bool pressure, int budget, ref int idleLayouts)
        {
            if (SharedWithHelper || budget <= 0)
            {
                return 0;
            }

            bool idle = epoch - _lastUseEpoch >= idleEpochs;
            if (_cachedSets == 0 && !idle)
            {
                return 0;
            }

            int sets = _dsCacheCursor.Length;
            // The slot of the last command buffer that used this layout still records while its submission count is the one
            // seen then: its first sets (the cursors) may be bound in it.
            bool lastRecording = _gd.CommandBufferPool.GetSubmissionCount(_dsLastCbIndex) == _dsLastSubmissionCount;
            int released = 0;

            if (_cachedSets > 0)
            {
                for (int cb = 0; cb < _dsCache.Length; cb++)
                {
                    for (int set = 0; set < sets; set++)
                    {
                        int peakIndex = cb * sets + set;
                        int peak = _slotPeak[peakIndex];
                        int inUse = 0;

                        if (cb == _dsLastCbIndex)
                        {
                            peak = Math.Max(peak, _dsCacheCursor[set]);
                            inUse = lastRecording ? _dsCacheCursor[set] : 0;
                        }

                        // RewindBox (adapt_native_loh_image_pools_and_ram_trims): unused slots (peak == 0) pin no
                        // spare sets (TryBorrowDescriptorSet borrows in O(1) when needed); active slots keep a tight
                        // headroom and peaks decay down to 0 instead of sticking at <= 3.
                        int keep;
                        if (idle || peak == 0)
                        {
                            keep = inUse;
                        }
                        else
                        {
                            int margin = pressure ? Math.Max(1, peak >> 3) : Math.Max(2, peak >> 2);
                            keep = Math.Max(inUse, peak + margin);
                        }

                        List<Auto<DescriptorSetCollection>> list = _dsCache[cb][set];
                        int count = Math.Min(list.Count - keep, budget - released);

                        if (count > 0)
                        {
                            int start = list.Count - count;

                            for (int index = start; index < list.Count; index++)
                            {
                                list[index].Dispose();
                            }

                            list.RemoveRange(start, count);
                            released += count;
                            _cachedSets -= count;
                        }

                        if (_slotPeak[peakIndex] > 0)
                        {
                            int decay = pressure ? Math.Max(1, _slotPeak[peakIndex] >> 1) : Math.Max(1, _slotPeak[peakIndex] >> 2);
                            _slotPeak[peakIndex] -= decay;
                        }
                    }
                }
            }

            if (idle && _cachedSets == 0)
            {
                // RewindBox (adapt_native_loh_image_pools_and_ram_trims): drain completed fences and release any
                // manual descriptor set cache list whose every entry is unreferenced and idle (no live array or
                // pending command buffer can hold a cacheIndex into it).
                FreeCompletedManualDescriptorSets();

                for (int set = 0; set < _manualDsCache.Length; set++)
                {
                    List<ManualDescriptorSetEntry> manualList = _manualDsCache[set];
                    if (manualList == null || manualList.Count == 0)
                    {
                        continue;
                    }

                    bool allIdle = true;
                    for (int index = 0; index < manualList.Count; index++)
                    {
                        ManualDescriptorSetEntry entry = manualList[index];
                        if (entry.InUse || entry.CbRefMask != 0)
                        {
                            allIdle = false;
                            break;
                        }
                    }

                    if (allIdle)
                    {
                        for (int index = 0; index < manualList.Count; index++)
                        {
                            manualList[index].DescriptorSet.Dispose();
                        }

                        released += manualList.Count;
                        manualList.Clear();
                        _freeManualDsCacheEntries[set]?.Clear();
                    }
                }

                if (released > 0)
                {
                    // Nothing of this layout is listed any more: its open pools go once their issued sets have (texture array
                    // sets keep their own references).
                    _descriptorSetManager.RetireCurrentPools();
                    idleLayouts++;
                }
            }

            return released;
        }'''),
)

PIPELINE_LAYOUT_CACHE_PAIRS = (
    ('''            bool pressure = PipelineVariantJournal.DeviceAvailablePercent() <= DescriptorSetTrimPolicy.PressureDevicePercent;
            int budget = pressure ? 1024 : 256;
            int released = 0;
            long cached = 0;

            foreach (PipelineLayoutCacheEntry plce in _plces.Values)
            {
                if (released < budget)
                {
                    released += plce.TrimDescriptorSets(epoch, pressure ? 10 : 30, pressure, budget - released, ref _trimIdleLayouts);
                }''',
     '''            bool pressure = PipelineVariantJournal.DeviceAvailablePercent() <= DescriptorSetTrimPolicy.PressureDevicePercent;
            int budget = pressure ? 2048 : 512;
            int released = 0;
            long cached = 0;

            foreach (PipelineLayoutCacheEntry plce in _plces.Values)
            {
                if (released < budget)
                {
                    released += plce.TrimDescriptorSets(epoch, pressure ? 5 : 20, pressure, budget - released, ref _trimIdleLayouts);
                }'''),
)


# ---------------------------------------------------------------------------
# 10. BufferCache.cs + GpuContext.cs + Translator.cs: cold trim, multi-range & JIT cleanup
# ---------------------------------------------------------------------------
BUFFER_CACHE_PAIRS = (
    ('''        private readonly NonOverlappingRangeList<Buffer> _buffers;
        private readonly MultiRangeList<MultiRangeBuffer> _multiRangeBuffers;''',
     '''        private readonly NonOverlappingRangeList<Buffer> _buffers;
        private readonly MultiRangeList<MultiRangeBuffer> _multiRangeBuffers;
        // RewindBox (adapt_native_loh_image_pools_and_ram_trims): last play-second use of each MultiRangeBuffer
        // so cold read-only virtual buffers (and their pinned physical sub-buffers) can be reclaimed on !SupportsSparseBuffer.
        private readonly Dictionary<MultiRangeBuffer, int> _multiRangeLastUse;'''),
    ('''            _buffers = [];
            _multiRangeBuffers = [];
            _lruBuffers = [];''',
     '''            _buffers = [];
            _multiRangeBuffers = [];
            _multiRangeLastUse = new Dictionary<MultiRangeBuffer, int>();
            _lruBuffers = [];'''),
    ('''        private void EvictCold(ulong target)
        {
            if (_evictionSuppressDepth != 0)
            {
                return;
            }

            int epoch = PlaySeconds();
            ulong before = _cachedBufferBytes;
            int evicted = 0;
            LinkedListNode<Buffer> node = _lruBuffers.First;

            while (_cachedBufferBytes > target && node != null)
            {
                LinkedListNode<Buffer> next = node.Next;
                Buffer buffer = node.Value;

                // The list is in use order: every buffer after this one was used later.
                if (epoch - buffer.LastUseEpoch < ColdBufferAgeSeconds)
                {
                    break;
                }

                if (buffer.CanEvict())
                {
                    _buffers.Remove(buffer);
                    RemoveBufferTracking(buffer);
                    buffer.Dispose();
                    evicted++;
                }

                node = next;
            }

            if (evicted != 0)
            {
                _pruneCaches = true;
                NotifyBuffersModified?.Invoke();
            }''',
     '''        private bool EvictColdMultiRangeBuffers(int epoch, int coldAgeSeconds)
        {
            if (_context.Capabilities.SupportsSparseBuffer || _multiRangeLastUse.Count == 0)
            {
                return false;
            }

            List<MultiRangeBuffer> toEvict = null;

            foreach (KeyValuePair<MultiRangeBuffer, int> kv in _multiRangeLastUse)
            {
                // Only evict virtual buffers that were never GPU-written (zero dirty ranges to copy back).
                if (kv.Key.ModificationSequenceNumber == 0 && epoch - kv.Value >= coldAgeSeconds)
                {
                    (toEvict ??= new List<MultiRangeBuffer>()).Add(kv.Key);
                }
            }

            if (toEvict == null)
            {
                return false;
            }

            for (int i = 0; i < toEvict.Count; i++)
            {
                MultiRangeBuffer virtualBuffer = toEvict[i];
                _multiRangeBuffers.Remove(virtualBuffer);
                _multiRangeLastUse.Remove(virtualBuffer);
                virtualBuffer.Dispose();
            }

            return true;
        }

        private void EvictCold(ulong target)
        {
            if (_evictionSuppressDepth != 0)
            {
                return;
            }

            int epoch = PlaySeconds();
            int device = HostMemoryBudget.DeviceAvailablePercent;
            // RewindBox (adapt_native_loh_image_pools_and_ram_trims): shorten cold eviction age under tight
            // device RAM (4-8%) while keeping ColdBufferAgeSeconds (60 s) when unconstrained.
            int coldAge = device >= 0 && device <= 5
                ? 15
                : device >= 0 && device <= 8
                    ? 25
                    : ColdBufferAgeSeconds;
            bool evictedMultiRange = EvictColdMultiRangeBuffers(epoch, coldAge);
            ulong before = _cachedBufferBytes;
            int evicted = 0;
            LinkedListNode<Buffer> node = _lruBuffers.First;

            while (_cachedBufferBytes > target && node != null)
            {
                LinkedListNode<Buffer> next = node.Next;
                Buffer buffer = node.Value;

                // The list is in use order: every buffer after this one was used later.
                if (epoch - buffer.LastUseEpoch < coldAge)
                {
                    break;
                }

                if (buffer.CanEvict())
                {
                    _buffers.Remove(buffer);
                    RemoveBufferTracking(buffer);
                    buffer.Dispose();
                    evicted++;
                }

                node = next;
            }

            if (evicted != 0 || evictedMultiRange)
            {
                _pruneCaches = true;
                NotifyBuffersModified?.Invoke();
            }'''),
    ('''            LinkedListNode<Buffer> node = _lruBuffers.First;
            bool buffersEvicted = false;

            while (_cachedBufferBytes > target && node != null)''',
     '''            bool buffersEvicted = _cachedBufferBytes > target && EvictColdMultiRangeBuffers(PlaySeconds(), 5);
            LinkedListNode<Buffer> node = _lruBuffers.First;

            while (_cachedBufferBytes > target && node != null)'''),
    ('''            for (int index = 0; index < overlapCount; index++)
            {
                if (overlaps[index].Range.Contains(range))
                {
                    return;
                }
            }

            for (int index = 0; index < overlapCount; index++)
            {
                if (range.Contains(overlaps[index].Range))
                {
                    _multiRangeBuffers.Remove(overlaps[index]);
                    overlaps[index].Dispose();
                }
            }''',
     '''            for (int index = 0; index < overlapCount; index++)
            {
                if (overlaps[index].Range.Contains(range))
                {
                    _multiRangeLastUse[overlaps[index]] = UseEpoch();
                    return;
                }
            }

            for (int index = 0; index < overlapCount; index++)
            {
                if (range.Contains(overlaps[index].Range))
                {
                    _multiRangeBuffers.Remove(overlaps[index]);
                    _multiRangeLastUse.Remove(overlaps[index]);
                    overlaps[index].Dispose();
                }
            }'''),
    ('''            _multiRangeBuffers.Add(multiRangeBuffer);
        }''',
     '''            _multiRangeBuffers.Add(multiRangeBuffer);
            _multiRangeLastUse[multiRangeBuffer] = UseEpoch();
        }'''),
    ('''            for (int index = 0; index < overlapCount; index++)
            {
                _multiRangeBuffers.Remove(overlaps[index]);
                overlaps[index].Dispose();
            }''',
     '''            for (int index = 0; index < overlapCount; index++)
            {
                _multiRangeBuffers.Remove(overlaps[index]);
                _multiRangeLastUse.Remove(overlaps[index]);
                overlaps[index].Dispose();
            }'''),
    ('''            if (write && buffer != null && !_context.Capabilities.SupportsSparseBuffer)
            {
                buffer.AddModifiedRegion(range, ++_virtualModifiedSequenceNumber);
            }

            return buffer;''',
     '''            if (buffer == null)
            {
                CreateMultiRangeBuffer(range, stage);
                predicate = new(range);
                _multiRangeBuffers.TryFindOverlap(range, ref predicate, out buffer);

                if (predicate.Exhausted || buffer == null)
                {
                    MultiRangeBuffer[] overlaps = new MultiRangeBuffer[10];
                    int overlapCount = _multiRangeBuffers.FindOverlaps(range, ref overlaps);
                    buffer = null;

                    for (int i = 0; i < overlapCount; i++)
                    {
                        if (overlaps[i].Range.Contains(range))
                        {
                            buffer = overlaps[i];
                            break;
                        }
                    }
                }
            }

            if (buffer != null)
            {
                _multiRangeLastUse[buffer] = UseEpoch();

                if (write && !_context.Capabilities.SupportsSparseBuffer)
                {
                    buffer.AddModifiedRegion(range, ++_virtualModifiedSequenceNumber);
                }
            }

            return buffer;'''),
    ('''                _lruBuffers.Clear();
                _cachedBufferBytes = 0;''',
     '''                _multiRangeLastUse.Clear();
                _lruBuffers.Clear();
                _cachedBufferBytes = 0;'''),
)

GPU_CONTEXT_PAIRS = (
    ('''        private const int DeviceEscalationPercent = 5;
        private const int EscalationPlaySeconds = 30;''',
     '''        private const int DeviceEscalationPercent = 7;
        private const int EscalationPlaySeconds = 15;'''),
)

JIT_TRANSLATOR_PAIRS = (
    ('''        private void EnqueueForDeletion(ulong guestAddress, TranslatedFunction func)
        {
            _oldFuncs.Enqueue(new(guestAddress, func));
        }''',
     '''        private void EnqueueForDeletion(ulong guestAddress, TranslatedFunction func)
        {
            // RewindBox (adapt_native_loh_image_pools_and_ram_trims): ClearJitCache is never called when the
            // dual-mapped iOS arena owns JIT code, so enqueuing would retain invalidated TranslatedFunction
            // instances forever in Gen2.
            if (_dualMappedNoWxCache != null)
            {
                return;
            }

            _oldFuncs.Enqueue(new(guestAddress, func));
        }'''),
)


ALL_PAIRS = {
    MEMORY_OWNER: MEMORY_OWNER_PAIRS,
    CIRCULAR_SPAN_POOL: CIRCULAR_SPAN_POOL_PAIRS,
    THREADED_RENDERER: THREADED_RENDERER_PAIRS,
    NSO_EXECUTABLE: NSO_EXECUTABLE_PAIRS,
    IFILE: IFILE_PAIRS,
    TEXTURE: TEXTURE_PAIRS,
    TEXTURE_STORAGE: TEXTURE_STORAGE_PAIRS,
    MEMORY_ALLOCATOR: MEMORY_ALLOCATOR_PAIRS,
    MEMORY_ALLOCATOR_BLOCK_LIST: MEMORY_ALLOCATOR_BLOCK_LIST_PAIRS,
    BUFFER_MANAGER_VK: BUFFER_MANAGER_VK_PAIRS,
    STAGING_BUFFER: STAGING_BUFFER_PAIRS,
    PERSISTENT_FLUSH_BUFFER: PERSISTENT_FLUSH_BUFFER_PAIRS,
    BUFFER_HOLDER: BUFFER_HOLDER_PAIRS,
    TEXTURE_VIEW: TEXTURE_VIEW_PAIRS,
    PIPELINE_LAYOUT_CACHE_ENTRY: PIPELINE_LAYOUT_CACHE_ENTRY_PAIRS,
    PIPELINE_LAYOUT_CACHE: PIPELINE_LAYOUT_CACHE_PAIRS,
    BUFFER_CACHE: BUFFER_CACHE_PAIRS,
    GPU_CONTEXT: GPU_CONTEXT_PAIRS,
    JIT_TRANSLATOR: JIT_TRANSLATOR_PAIRS,
}


def apply(source):
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise SystemExit(f'{rel}: unexpected digest {actual} (expected {expected})')

    changed = []
    for rel, pairs in ALL_PAIRS.items():
        path = source / rel
        for old, new in pairs:
            once(path, old, new)
        changed.append(path)
    return changed
