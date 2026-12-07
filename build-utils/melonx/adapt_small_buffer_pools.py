"""Small Vulkan buffers share blocks of mapped memory, for every title, instead of one device memory each.

Measured (iPhone 16 Pro Max, IPA 895, Core 866451b57, Hogwarts Legacy, capture 8df1c7cb segment 4, the Vulkan memory
journal and the MoltenVK census of the process, read at the end of 441 s of play):

- "13173 blocks 833 MiB (dedicated 833 MiB, mapped 445 MiB, pooled free 0 MiB) in 3 lists; type 1 buffers: 7057 blocks
  445 MiB (mapped)": every allocation is a device memory of its own, the mapped buffers alone are 7 057 of them, and the
  pool of temporary buffers (adapt_hogwarts_frame_budget) was never created in that session;
- MoltenVK: "heaps 15176 (1068 MiB, 92747 added) ... aliases 32442 (5527 MiB, 312576 added)": about 190 Metal heaps and
  640 placed Metal buffers created per second of play.

What the code shows.

- MemoryAllocator: MoltenVK reports a very large maxMemoryAllocationCount, so the block size of the ordinary lists is a
  few bytes and MemoryAllocatorBlockList.Allocate takes every request as dedicated (size >= block size / 2): one
  vkAllocateMemory, one vkMapMemory and, when the buffer goes, one vkUnmapMemory and one vkFreeMemory per buffer.
- MoltenVK 1.4.2 (MVKDeviceMemory.mm, MVKBuffer.mm): each such memory is a placement MTLHeap of its own plus a
  whole-range MTLBuffer on it (the mapping), and the VkBuffer is a second MTLBuffer placed on that heap. A memory that
  several buffers are bound to keeps one heap and one whole-range buffer for all of them (MVKDeviceMemory::addBuffer,
  MVKBuffer::getMTLBuffer places each VkBuffer at its own offset): the usual arrangement of a Vulkan program that
  suballocates.
- Only the temporary buffers of one title (BufferManager.ReserveOrCreate when the staging buffer is full,
  EncodingPolicy.IncrementalArrayDescriptors) were pooled, in at most two blocks of 1 MiB. DonatedBufferAllocator only
  serves buffers of 64 KiB and more, so every smaller buffer of every title took the dedicated path.

Change (BufferManager.cs, MemoryAllocator.cs, MemoryAllocatorBlockList.cs), iOS only.

- BufferManager.CreateBacking: any buffer that is not sparse-compatible, needs at most 64 KiB aligned to at most a page,
  and for which the driver neither requires nor prefers a dedicated allocation (vkGetBufferMemoryRequirements2, as
  before) asks for pooled memory, for every title. Mapped, host-coherent memory only (MemoryAllocator), as before: the
  nine device-local buffers of the capture keep their own memory, and so do images.
- MemoryAllocator: a temporary buffer keeps a pool of its own (its blocks empty out together); any other buffer joins the
  pool of its size class: up to 4 KiB, up to 16 KiB, up to 64 KiB. Three classes keep a freed range usable by the next
  request of its class, whatever sizes the driver reports. One list per memory type and pool, blocks of 1 MiB (the size
  the temporary pool already had).
- MemoryAllocatorBlockList: the pools are sized by their own free space instead of a count of blocks. A request that no
  block of its pool can hold adds a block only while the pool's blocks hold at most 4 MiB of free space; beyond that the
  pool is fragmented for this size, it does not grow, and the buffer gets memory of its own that goes back to the system
  with it (the path every buffer took before). A block with nothing left in it is released at once, as before, so a pool
  keeps no empty block. The temporary pool follows the same rule in place of its limit of two blocks: a burst of
  temporary buffers fills blocks instead of falling back to one memory each after 2 MiB, and those blocks go when the
  burst's command buffers complete.

What stays as it was: the first-fit search inside a block and its range bookkeeping (adapt_allocator_blocks,
adapt_allocator_range_updates), the fallback to an ordinary allocation when pooled memory cannot be allocated or bound,
the lifetime rules of a buffer (its memory is released when the last command buffer that uses it completes), every
buffer of more than 64 KiB, every image, the donated arena, and the journal line (its "pooled free" figure is the
retained free space of these pools).

Not measured: nothing here has run on a device. The number of Metal heaps and placed buffers created per second, the
footprint and the frame time must be read from a capture of a build that contains this Core; a tracked Metal heap is one
unit of hazard tracking for the buffers placed on it, which a capture must also judge. Graphics fidelity is not
validated on a device.

Runs after every adapter of Core 6f73a90ee. Rollback: drop this adapter from prepare_embedded.py and ORDER. Fail closed
on drift.
"""
import hashlib
from adapt_session import once

MANAGER = 'src/Ryujinx.Graphics.Vulkan/BufferManager.cs'
ALLOCATOR = 'src/Ryujinx.Graphics.Vulkan/MemoryAllocator.cs'
BLOCKS = 'src/Ryujinx.Graphics.Vulkan/MemoryAllocatorBlockList.cs'

BASELINE = {
    MANAGER: '06fe2224a972eed90da0490e996427d8ef499f9063b88152d011382b9f37c13f',    # Core 6f73a90ee (adapt_hogwarts_frame_budget)
    ALLOCATOR: '5fa94e7ed7e98a6b7a13fab0e527d75c2f6a05ec895dfa5cadbf1d9d092cd2f9',  # Core 6f73a90ee (adapt_descriptor_pool_capacity)
    BLOCKS: 'c0b2d68a19b360ce9cfe142fce51dee72a918c0544cc7086c92535dd612ac65b',     # Core 6f73a90ee (adapt_hogwarts_frame_budget)
}

# --- BufferManager.cs ---
CANDIDATE_OLD = '''            bool poolSmallBuffer = false;
            if (temporary && !sparseCompatible && OperatingSystem.IsIOS() && EncodingPolicy.IncrementalArrayDescriptors &&
                requirements.Size <= 64 * 1024 && requirements.Alignment <= (ulong)Environment.SystemPageSize)
            {
'''
CANDIDATE_NEW = '''            // RewindBox (adapt_small_buffer_pools): every small buffer of every title shares blocks of mapped memory with
            // the others of its kind (MemoryAllocatorBlockList), not only the temporary buffers of one title. MoltenVK
            // otherwise makes a Metal heap and a whole-range Metal buffer for each of them.
            bool poolSmallBuffer = false;
            if (!sparseCompatible && OperatingSystem.IsIOS() &&
                requirements.Size <= 64 * 1024 && requirements.Alignment <= (ulong)Environment.SystemPageSize)
            {
'''

REQUEST_OLD = '''                    allocation = gd.MemoryAllocator.AllocateDeviceMemory(requirements, allocateFlags, true, poolSmallBuffer);
'''
REQUEST_NEW = '''                    allocation = gd.MemoryAllocator.AllocateDeviceMemory(requirements, allocateFlags, true, poolSmallBuffer, temporary);
'''

# --- MemoryAllocator.cs ---
SIGNATURE_OLD = '''            bool isBuffer = false,
            bool poolSmallBuffer = false)
        {
'''
SIGNATURE_NEW = '''            bool isBuffer = false,
            bool poolSmallBuffer = false,
            bool temporary = false)
        {
'''

POOLED_OLD = '''                    return Allocate(memoryTypeIndex, requirements.Size, requirements.Alignment, map, isBuffer, pooledTemporary: true);
'''
POOLED_NEW = '''                    // RewindBox (adapt_small_buffer_pools): a temporary buffer keeps a pool of its own, whose blocks empty out
                    // together; any other small buffer joins the pool of its size class.
                    return Allocate(memoryTypeIndex, requirements.Size, requirements.Alignment, map, isBuffer,
                        temporary ? MemoryAllocatorBlockList.TemporaryPool : MemoryAllocatorBlockList.SizeClassPool(requirements.Size));
'''

LISTS_OLD = '''        private MemoryAllocation Allocate(int memoryTypeIndex, ulong size, ulong alignment, bool map, bool isBuffer,
            bool pooledTemporary = false)
        {
            _lock.EnterReadLock();

            try
            {
                for (int i = 0; i < _blockLists.Count; i++)
                {
                    MemoryAllocatorBlockList bl = _blockLists[i];
                    if (bl.MemoryTypeIndex == memoryTypeIndex && bl.ForBuffer == isBuffer &&
                        bl.PooledTemporary == pooledTemporary)
                    {
                        return bl.Allocate(size, alignment, map);
                    }
                }
            }
            finally
            {
                _lock.ExitReadLock();
            }

            _lock.EnterWriteLock();

            try
            {
                for (int i = 0; i < _blockLists.Count; i++)
                {
                    MemoryAllocatorBlockList bl = _blockLists[i];
                    if (bl.MemoryTypeIndex == memoryTypeIndex && bl.ForBuffer == isBuffer &&
                        bl.PooledTemporary == pooledTemporary)
                    {
                        return bl.Allocate(size, alignment, map);
                    }
                }

                const int TemporaryBlockSize = 1024 * 1024;
                MemoryAllocatorBlockList newBl = new(_api, _device, memoryTypeIndex,
                    pooledTemporary ? TemporaryBlockSize : _poolBlockSize, isBuffer, pooledTemporary);
'''
LISTS_NEW = '''        private MemoryAllocation Allocate(int memoryTypeIndex, ulong size, ulong alignment, bool map, bool isBuffer,
            int pool = MemoryAllocatorBlockList.OrdinaryList)
        {
            _lock.EnterReadLock();

            try
            {
                for (int i = 0; i < _blockLists.Count; i++)
                {
                    MemoryAllocatorBlockList bl = _blockLists[i];
                    if (bl.MemoryTypeIndex == memoryTypeIndex && bl.ForBuffer == isBuffer && bl.Pool == pool)
                    {
                        return bl.Allocate(size, alignment, map);
                    }
                }
            }
            finally
            {
                _lock.ExitReadLock();
            }

            _lock.EnterWriteLock();

            try
            {
                for (int i = 0; i < _blockLists.Count; i++)
                {
                    MemoryAllocatorBlockList bl = _blockLists[i];
                    if (bl.MemoryTypeIndex == memoryTypeIndex && bl.ForBuffer == isBuffer && bl.Pool == pool)
                    {
                        return bl.Allocate(size, alignment, map);
                    }
                }

                // RewindBox (adapt_small_buffer_pools): one list per memory type and pool; every pool has blocks of the
                // same size.
                MemoryAllocatorBlockList newBl = new(_api, _device, memoryTypeIndex,
                    pool != MemoryAllocatorBlockList.OrdinaryList ? MemoryAllocatorBlockList.PooledBlockSize : _poolBlockSize,
                    isBuffer, pool);
'''

# --- MemoryAllocatorBlockList.cs ---
POOL_OLD = '''        private const int MaxTemporaryBlocks = 2;
        private int _temporaryBlocks;
        internal bool PooledTemporary { get; }

        public MemoryAllocatorBlockList(Vk api, Device device, int memoryTypeIndex, int poolBlockSize, bool forBuffer,
            bool pooledTemporary = false)
        {
            PooledTemporary = pooledTemporary;
'''
POOL_NEW = '''        // RewindBox (adapt_small_buffer_pools): which requests a list serves. An ordinary list is the upstream one (on
        // MoltenVK every request there is a device memory of its own). A pool shares blocks of PooledBlockSize between
        // small mapped buffers: the temporary ones in one pool, the others by size class, so that a freed range fits the
        // next request of its class.
        internal const int OrdinaryList = 0;
        internal const int TemporaryPool = 1;
        private const int FirstSizeClassPool = 2;
        internal const int PooledBlockSize = 1024 * 1024;

        // RewindBox (adapt_small_buffer_pools): the size of a pool follows its own free space. A request that no block can
        // hold adds a block only while the blocks hold at most this much free space; beyond it the pool is fragmented for
        // that size and the request gets memory of its own. A block with nothing left in it is released at once (Free).
        private const long MaxPooledFreeBytes = 4 * 1024 * 1024;
        private long _pooledFreeBytes;
        internal int Pool { get; }

        internal static int SizeClassPool(ulong size)
        {
            return size <= 4 * 1024 ? FirstSizeClassPool : size <= 16 * 1024 ? FirstSizeClassPool + 1 : FirstSizeClassPool + 2;
        }

        public MemoryAllocatorBlockList(Vk api, Device device, int memoryTypeIndex, int poolBlockSize, bool forBuffer,
            int pool = OrdinaryList)
        {
            Pool = pool;
'''

TAKEN_OLD = '''                            ulong offset = block.Allocate(size, alignment);
                            if (offset != InvalidOffset)
                            {
                                return new MemoryAllocation(this, block, block.Memory, GetHostPointer(block, offset), offset, size);
'''
TAKEN_NEW = '''                            ulong offset = block.Allocate(size, alignment);
                            if (offset != InvalidOffset)
                            {
                                if (Pool != OrdinaryList)
                                {
                                    Interlocked.Add(ref _pooledFreeBytes, -(long)size);
                                }

                                return new MemoryAllocation(this, block, block.Memory, GetHostPointer(block, offset), offset, size);
'''

GROW_OLD = '''            bool reserveTemporary = PooledTemporary && !dedicated;
            if (reserveTemporary && Interlocked.Increment(ref _temporaryBlocks) > MaxTemporaryBlocks)
            {
                Interlocked.Decrement(ref _temporaryBlocks);
                reserveTemporary = false;
                dedicated = true;
            }
'''
GROW_NEW = '''            // RewindBox (adapt_small_buffer_pools): no block of this pool can hold the request. The pool grows by one block
            // unless its blocks already hold more free space than the bound: the buffer then gets memory of its own, which
            // goes back to the system with it.
            bool pooledBlock = Pool != OrdinaryList && !dedicated;
            if (pooledBlock && Interlocked.Read(ref _pooledFreeBytes) > MaxPooledFreeBytes)
            {
                pooledBlock = false;
                dedicated = true;
            }
'''

PUBLISHED_OLD = '''                    InsertBlock(newBlock);
                    published = true;
'''
PUBLISHED_NEW = '''                    InsertBlock(newBlock);
                    published = true;
                    if (pooledBlock)
                    {
                        // RewindBox (adapt_small_buffer_pools): the rest of the new block is free space of the pool.
                        Interlocked.Add(ref _pooledFreeBytes, (long)(blockSize - size));
                    }
'''

UNPUBLISHED_OLD = '''            finally
            {
                if (!published && reserveTemporary)
                {
                    Interlocked.Decrement(ref _temporaryBlocks);
                }
                if (!published && deviceMemory.Handle != 0)
'''
UNPUBLISHED_NEW = '''            finally
            {
                // RewindBox (adapt_small_buffer_pools): a block that was not published never joined the pool's free space.
                if (!published && deviceMemory.Handle != 0)
'''

FREED_OLD = '''        public void Free(Block block, ulong offset, ulong size)
        {
            block.Free(offset, size);

            if (_fixedCapacity || !block.IsTotallyFree())
'''
FREED_NEW = '''        public void Free(Block block, ulong offset, ulong size)
        {
            block.Free(offset, size);

            // RewindBox (adapt_small_buffer_pools): the range is free space of its pool again.
            bool pooledBlock = Pool != OrdinaryList && !block.Dedicated;
            if (pooledBlock)
            {
                Interlocked.Add(ref _pooledFreeBytes, (long)size);
            }

            if (_fixedCapacity || !block.IsTotallyFree())
'''

RELEASED_OLD = '''                block.Destroy(_api, _device);
                if (PooledTemporary && !block.Dedicated)
                {
                    Interlocked.Decrement(ref _temporaryBlocks);
                }
'''
RELEASED_NEW = '''                ulong blockSize = block.Size;
                block.Destroy(_api, _device);
                if (pooledBlock)
                {
                    // RewindBox (adapt_small_buffer_pools): the released block no longer counts in the pool's free space.
                    Interlocked.Add(ref _pooledFreeBytes, -(long)blockSize);
                }
'''

EDITS = {
    MANAGER: ((CANDIDATE_OLD, CANDIDATE_NEW), (REQUEST_OLD, REQUEST_NEW)),
    ALLOCATOR: ((SIGNATURE_OLD, SIGNATURE_NEW), (POOLED_OLD, POOLED_NEW), (LISTS_OLD, LISTS_NEW)),
    BLOCKS: ((POOL_OLD, POOL_NEW), (TAKEN_OLD, TAKEN_NEW), (GROW_OLD, GROW_NEW), (PUBLISHED_OLD, PUBLISHED_NEW),
             (UNPUBLISHED_OLD, UNPUBLISHED_NEW), (FREED_OLD, FREED_NEW), (RELEASED_OLD, RELEASED_NEW)),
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
