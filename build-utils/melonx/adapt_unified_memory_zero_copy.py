"""True UMA zero-copy unified memory on Apple Silicon / MoltenVK v1.4.2+ (MeloNX Lot 22).

Unifies CPU and GPU memory across every layer that Apple Metal and Switch guest invariants permit,
without breaking graphical fidelity, GPU synchronization, or unmap/teardown lifetimes:

1. Safe VK_EXT_external_memory_host ([MTLDevice newBufferWithBytesNoCopy:]) on MoltenVK v1.4.2+ (iOS):
   - Removes the legacy Build 529 iOS mask (KhronosGroup/MoltenVK#2619 was fixed in MoltenVK PR #2622 / v1.4.1+).
   - Performs a live one-page self-probe (NativeMemory.AlignedAlloc + vkCreateBuffer +
     vkGetMemoryHostPointerPropertiesEXT + vkAllocateMemory + vkBindBufferMemory) during VulkanRenderer.LoadFeatures
     for both transfer-only and full GPU buffer usage flags; fails closed to normal allocations if refused on any
     device or iOS Simulator GPU.
   - Immediately activates upstream zero-copy TextureGroup.FlushIntoBuffer (with MemoryBlock range-pinning safety).

2. Zero-copy unified GPU buffers (BufferCache / Buffer / HostMemoryAllocator / BufferManager / BufferHolder):
   - Contiguous guest RAM buffers >= 16 KiB (up to 64 MiB, non-sparse, non-Internal/non-Stream) directly alias
     guest RAM pages via VK_EXT_external_memory_host (zero duplicate Metal RAM, zero CPU->GPU SetBufferData copy,
     zero CircularSpanPool traffic, zero GPU->CPU FlushImpl memcpy when no virtual MultiRangeBuffer depends on them).
   - Lifetime safety: MemoryBlock range-pinning (TryPinRange / UnpinRange / IsRangePinned) + deferred
     PrivateMemoryAllocator free/discard/destroy prevents vm_deallocate, DonatedMemory.Free, MADV_ZERO, or range
     reuse while any Metal buffer or in-flight GPU command buffer still references those pages; HostMemoryAllocator
     invokes release callbacks strictly after vkFreeMemory.
   - CPU/GPU coherence: RegionHandle.RegisterWritePreAction intercepts CPU writes BEFORE the CPU store executes
     (keeping MemoryPermission.Read so CPU reads never fault, and running outside TrackingLock); if the GPU has used
     the unified buffer, EnsureUnifiedBufferIdle drains queued ThreadedRenderer commands, flushes any open command
     buffer referencing it, waits for its range fences, and marks the buffer for one-shot demotion to a private
     mirrored BufferHolder so dynamic/ring buffers never stall again while static geometry/mesh/asset buffers stay
     100% zero-copy unified. ConstantBufferUpdater and PreciseAction/CopyBuffer/ClearBuffer maintain full ordering.
   - Zero-alloc HostMemoryAllocator lookups, fixed imported BufferHolder _decrementReferenceCount, non-throwing
     CreateHostImported fallback, and unmapped unified buffer pruning.

3. Zero-copy texture upload path (MemoryOwner + TextureView.SetData):
   - NativeBufferManager (>= 85 KB on iOS/macOS) allocates 16 KiB page-aligned native buffers via
     NativeMemory.AlignedAlloc / AlignedFree and supports ownership detachment (TryDetachPageAlignedNative).
   - TextureView.SetData imports detached page-aligned uploads directly via transient VK_EXT_external_memory_host
     buffers (zero staging copy, zero temporary MTLHeap), returning the native buffer to NativePooling strictly after
     Metal finishes the vkCmdCopyBufferToImage fence.
   - Shrinks permanent iOS staging rings now freed from large traffic: StagingBuffer 16 -> 8 MiB,
     _textureStagingBuffer 8 -> 2 MiB, CircularSpanPool 32 -> 16 MiB.

4. Extended unified MTLHeap placement pools for remaining non-unifiable Metal resources (Tegra Block-Linear / BCn
   textures and small/demoted dynamic buffers):
   - Extends iOS image placement pooling to compressed <= 1 MiB (4 MiB blocks) and uncompressed non-attachment
     <= 256 KiB (2 MiB blocks), and non-unified buffer placement pooling up to 512 KiB (2 MiB blocks).

All changes fail closed on source drift. Physical iPhone RAM/FPS/visual gains are unmeasured until tested in an IPA.
"""
import hashlib
from adapt_session import once

MEMORY_BLOCK = 'src/Ryujinx.Memory/MemoryBlock.cs'
IVIRTUAL_MEMORY = 'src/Ryujinx.Memory/IVirtualMemoryManager.cs'
REGION_HANDLE = 'src/Ryujinx.Memory/Tracking/RegionHandle.cs'
MULTI_REGION_HANDLE = 'src/Ryujinx.Memory/Tracking/MultiRegionHandle.cs'
PRIVATE_ALLOCATOR = 'src/Ryujinx.Cpu/PrivateMemoryAllocator.cs'
HOST_TRACKED_MM = 'src/Ryujinx.Cpu/Jit/MemoryManagerHostTracked.cs'
MEMORY_OWNER = 'src/Ryujinx.Common/Memory/MemoryOwner.cs'
IRENDERER = 'src/Ryujinx.Graphics.GAL/IRenderer.cs'
THREADED_RENDERER = 'src/Ryujinx.Graphics.GAL/Multithreading/ThreadedRenderer.cs'
CREATE_HOST_BUFFER_CMD = 'src/Ryujinx.Graphics.GAL/Multithreading/Commands/Renderer/CreateHostBufferCommand.cs'
PHYSICAL_MEMORY = 'src/Ryujinx.Graphics.Gpu/Memory/PhysicalMemory.cs'
GPU_BUFFER = 'src/Ryujinx.Graphics.Gpu/Memory/Buffer.cs'
BUFFER_CACHE = 'src/Ryujinx.Graphics.Gpu/Memory/BufferCache.cs'
CB_UPDATER = 'src/Ryujinx.Graphics.Gpu/Engine/Threed/ConstantBufferUpdater.cs'
TEXTURE_GROUP = 'src/Ryujinx.Graphics.Gpu/Image/TextureGroup.cs'
VULKAN_INIT = 'src/Ryujinx.Graphics.Vulkan/VulkanInitialization.cs'
VULKAN_RENDERER = 'src/Ryujinx.Graphics.Vulkan/VulkanRenderer.cs'
HOST_MEMORY_ALLOCATOR = 'src/Ryujinx.Graphics.Vulkan/HostMemoryAllocator.cs'
BUFFER_MANAGER_VK = 'src/Ryujinx.Graphics.Vulkan/BufferManager.cs'
BUFFER_HOLDER = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
TEXTURE_VIEW = 'src/Ryujinx.Graphics.Vulkan/TextureView.cs'
TEXTURE_STORAGE = 'src/Ryujinx.Graphics.Vulkan/TextureStorage.cs'
MEMORY_ALLOCATOR = 'src/Ryujinx.Graphics.Vulkan/MemoryAllocator.cs'
MEMORY_ALLOCATOR_BLOCK_LIST = 'src/Ryujinx.Graphics.Vulkan/MemoryAllocatorBlockList.cs'

NEW_UPSTREAM_GPU = (
    MEMORY_BLOCK,
    MULTI_REGION_HANDLE,
    CREATE_HOST_BUFFER_CMD,
    HOST_MEMORY_ALLOCATOR,
)

NEW_FROM_PREPARED_GPU = (
    IVIRTUAL_MEMORY,
    REGION_HANDLE,
    HOST_TRACKED_MM,
    CB_UPDATER,
)

BASELINE = {
    MEMORY_BLOCK: 'de71b710d0717c292aec5e5316baaaa015d83ba56dd47326eed257abe4f300e6',
    IVIRTUAL_MEMORY: 'e5780e075bb2f8c03e3f3ec7196e567a7d8956e3feabf9902781a0c7e554f16a',
    REGION_HANDLE: 'b93734e1c0b4156f41f16553a28ca4021c79a99e4ff697bed42bff4cc49ee6bb',
    MULTI_REGION_HANDLE: '09f5b6505c83f2e3e8823c97d6ef26d0df57ccbe98ea88caf22d3e564def9289',
    PRIVATE_ALLOCATOR: 'eb8c60a52736ccee9269f9dd72dfe6d947977c92eff8d3d86bff49e7cb3b9bc9',
    HOST_TRACKED_MM: 'ffd48399d30caa34fec2088122ec6eb78c39c8d4e8305b55ca7e0f5c263bdea6',
    MEMORY_OWNER: 'ff3b4939783e8a2f18a18b8587f32530851d3a28c15bfc58a803ee44e3db2afc',
    IRENDERER: 'd6c1355eeae0cd421788957ff298f4f9f1e31ce8d82cf61f30bb26905256192d',
    THREADED_RENDERER: 'a22b1229952a55f7ba34fc875d158a7b5b2a3ab31c5e5ae5ef3c58883f4a0787',
    CREATE_HOST_BUFFER_CMD: '55209ea7b7d2579262effad825dfc656f8b55491c6aedb4e3c9a30a663814bfa',
    PHYSICAL_MEMORY: '5a282fab614079aede951b0be680e77e00b03ed70403ea7fb1519887b7a16768',
    GPU_BUFFER: '47ad74540683214de4c086a73dd04cd63ddaf0fd0fae40d5d8a9d1dd36800a17',
    BUFFER_CACHE: '5dbe550f4cc29f975a286810c25765c2101053b5da728dafeaad8f8ac1e5c2cc',
    CB_UPDATER: '57b882f6c7797b21bc1c796df613745bca768bc7461a1b6b15fe2e6945867555',
    TEXTURE_GROUP: '9215e21a0e84350d0a15c3ac3ed8b861996cc4c1b52cab9c970405599b24b2b3',
    VULKAN_INIT: 'f61d2a8ce60379c611a881e9bf69f6915da0bf006316bd28969bc9aa420c3557',
    VULKAN_RENDERER: '5a85ef9aefc8c29474f519a3c44b831db0116299992e7cda4cb525c7232e0141',
    HOST_MEMORY_ALLOCATOR: '21a3b7d1d34497323f92c8fb3ccff5bb36a32bc6fcc45b0702f0c7537dabd159',
    BUFFER_MANAGER_VK: 'ef823433f95233293b2b56cf62826311c59ffe78b8682105481d4462c81a9066',
    BUFFER_HOLDER: '954d44777a0f86678ae3c56792d31546d2e4f487b86cf569c3e6e9002eb60d34',
    TEXTURE_VIEW: 'ec63a0d8912425bfd74db00905ba9b77e608def0484a207e31132d8910f35773',
    TEXTURE_STORAGE: '448a370f2178e5f3b46d02b82a57d38951337e1eb9443f4db1998eaa6314c34f',
    MEMORY_ALLOCATOR: 'f404fb01640788b854a50ae23d99e352d9236a46610cf1af61df6cbee87c706e',
    MEMORY_ALLOCATOR_BLOCK_LIST: '46b7d5385ea176140b655c58b4076af91b8c8ea61822a8f1f2997e57ad8d7b1f',
}


# ---------------------------------------------------------------------------
# 1. MemoryBlock.cs: range-based external GPU host-import pinning + deferred free
# ---------------------------------------------------------------------------
MEMORY_BLOCK_PAIRS = (
    ('''using System;
using System.Runtime.CompilerServices;
using System.Threading;''',
     '''using System;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Threading;'''),
    ('''        private nint _sharedMemory;
        private nint _pointer;
        private IntPtr _rxPointer;

        /// <summary>
        /// Pointer to the memory block data.
        /// </summary>''',
     '''        private nint _sharedMemory;
        private nint _pointer;
        private IntPtr _rxPointer;

        // RewindBox (adapt_unified_memory_zero_copy): external GPU host-import pins keep underlying
        // pages valid until every Metal/Vulkan zero-copy buffer referencing them is released.
        private readonly object _externalPinLock = new();
        private List<(ulong Start, ulong End)> _pinnedRanges;
        private int _externalPinCount;
        private int _deferredFree;

        public bool HasExternalPins => Volatile.Read(ref _externalPinCount) != 0;

        public bool TryPinRange(ulong offset, ulong size)
        {
            if (size == 0 || offset > Size || size > Size - offset)
            {
                return false;
            }

            lock (_externalPinLock)
            {
                if (Volatile.Read(ref _pointer) == nint.Zero || Volatile.Read(ref _deferredFree) != 0)
                {
                    return false;
                }

                (_pinnedRanges ??= new List<(ulong Start, ulong End)>(4)).Add((offset, offset + size));
                Interlocked.Increment(ref _externalPinCount);
                return true;
            }
        }

        public void UnpinRange(ulong offset, ulong size)
        {
            ulong end = offset + size;
            bool freeNow = false;

            lock (_externalPinLock)
            {
                if (_pinnedRanges != null)
                {
                    for (int i = _pinnedRanges.Count - 1; i >= 0; i--)
                    {
                        if (_pinnedRanges[i].Start == offset && _pinnedRanges[i].End == end)
                        {
                            _pinnedRanges.RemoveAt(i);
                            break;
                        }
                    }
                }

                if (Interlocked.Decrement(ref _externalPinCount) == 0 && Volatile.Read(ref _deferredFree) != 0)
                {
                    freeNow = true;
                }
            }

            if (freeNow)
            {
                FreeMemoryNow();
            }
        }

        public bool IsRangePinned(ulong offset, ulong size)
        {
            if (Volatile.Read(ref _externalPinCount) == 0 || size == 0)
            {
                return false;
            }

            ulong end = offset + size;

            lock (_externalPinLock)
            {
                if (_pinnedRanges == null)
                {
                    return false;
                }

                for (int i = 0; i < _pinnedRanges.Count; i++)
                {
                    (ulong pinStart, ulong pinEnd) = _pinnedRanges[i];
                    if (pinStart < end && offset < pinEnd)
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        /// <summary>
        /// Pointer to the memory block data.
        /// </summary>'''),
    ('''        private void FreeMemory()
        {
            nint ptr = Interlocked.Exchange(ref _pointer, nint.Zero);''',
     '''        private void FreeMemory()
        {
            lock (_externalPinLock)
            {
                Volatile.Write(ref _deferredFree, 1);
                if (Volatile.Read(ref _externalPinCount) != 0)
                {
                    return;
                }
            }

            FreeMemoryNow();
        }

        private void FreeMemoryNow()
        {
            nint ptr = Interlocked.Exchange(ref _pointer, nint.Zero);'''),
)


# ---------------------------------------------------------------------------
# 2. IVirtualMemoryManager.cs: zero-alloc contiguous MemoryBlock lookup
# ---------------------------------------------------------------------------
IVIRTUAL_MEMORY_PAIRS = (
    ('''        /// <summary>
        /// Gets the host regions that make up the given virtual address region.
        /// If any part of the virtual region is unmapped, null is returned.
        /// </summary>''',
     '''        /// <summary>
        /// RewindBox (adapt_unified_memory_zero_copy): returns the single contiguous backing MemoryBlock and
        /// byte offset for a guest range when available, without allocating or triggering tracking.
        /// </summary>
        bool TryGetContiguousHostBlock(ulong va, ulong size, out MemoryBlock memory, out ulong offset)
        {
            memory = null;
            offset = 0;
            return false;
        }

        /// <summary>
        /// Gets the host regions that make up the given virtual address region.
        /// If any part of the virtual region is unmapped, null is returned.
        /// </summary>'''),
)


# ---------------------------------------------------------------------------
# 3. RegionHandle.cs & MultiRegionHandle.cs: write-only pre-action (PROT_READ kept)
# ---------------------------------------------------------------------------
REGION_HANDLE_PAIRS = (
    ('''        private readonly Lock _preActionLock = new();
        private RegionSignal _preAction; // Action to perform before a read or write. This will block the memory access.
        private PreciseRegionSignal _preciseAction; // Action to perform on a precise read or write.''',
     '''        private readonly Lock _preActionLock = new();
        private RegionSignal _preAction; // Action to perform before a read or write. This will block the memory access.
        private RegionSignal _writePreAction; // RewindBox (adapt_unified_memory_zero_copy): runs before CPU write only, keeping PROT_READ.
        private PreciseRegionSignal _preciseAction; // Action to perform on a precise read or write.'''),
    ('''        internal void Signal(ulong address, ulong size, bool write, ref RegionHandleSnapshot handleIterable)''',
     '''        internal void Signal(ulong address, ulong size, bool write, ref RegionHandleSnapshot handleIterable, bool runWritePreAction = true)'''),
    ('''            if (write)
            {
                bool oldDirty = Dirty;
                Dirty = true;
                if (!oldDirty)
                {
                    OnDirty?.Invoke();
                }

                Parent?.SignalWrite();
            }''',
     '''            if (write)
            {
                if (runWritePreAction)
                {
                    InvokeWritePreAction(address, size, ref handleIterable);
                }

                bool oldDirty = Dirty;
                Dirty = true;
                if (!oldDirty)
                {
                    OnDirty?.Invoke();
                }

                Parent?.SignalWrite();
            }'''),
    ('''        internal bool SignalPrecise(ulong address, ulong size, bool write, ref RegionHandleSnapshot handleIterable)
        {
            if (!Unmapped && _preciseAction != null && _preciseAction(address, size, write))
            {
                return true;
            }

            Signal(address, size, write, ref handleIterable);

            return false;
        }''',
     '''        private void InvokeWritePreAction(ulong address, ulong size, ref RegionHandleSnapshot handleIterable)
        {
            RegionSignal writePreAction = Volatile.Read(ref _writePreAction);
            if (writePreAction == null)
            {
                return;
            }

            ulong maxAddress = Math.Max(address, RealAddress);
            ulong minEndAddress = Math.Min(address + size, RealAddress + RealSize);

            if (maxAddress < minEndAddress)
            {
                handleIterable.Snapshot();
                Monitor.Exit(_tracking.TrackingLock);

                try
                {
                    writePreAction(maxAddress, minEndAddress - maxAddress);
                }
                finally
                {
                    Monitor.Enter(_tracking.TrackingLock);
                }
            }
        }

        internal bool SignalPrecise(ulong address, ulong size, bool write, ref RegionHandleSnapshot handleIterable)
        {
            bool ranWritePreAction = false;
            if (!Unmapped && _preciseAction != null)
            {
                if (write)
                {
                    InvokeWritePreAction(address, size, ref handleIterable);
                    ranWritePreAction = true;
                }

                if (!Unmapped && _preciseAction(address, size, write))
                {
                    return true;
                }
            }

            Signal(address, size, write, ref handleIterable, runWritePreAction: !ranWritePreAction);

            return false;
        }'''),
    ('''                    if (++_volatileCount >= VolatileThreshold && _preAction == null)''',
     '''                    if (++_volatileCount >= VolatileThreshold && _preAction == null && Volatile.Read(ref _writePreAction) == null)'''),
    ('''        public void RegisterPreciseAction(PreciseRegionSignal action)
        {
            _preciseAction = action;
        }''',
     '''        public void RegisterPreciseAction(PreciseRegionSignal action)
        {
            _preciseAction = action;
        }

        /// <summary>
        /// RewindBox (adapt_unified_memory_zero_copy): registers an action invoked outside TrackingLock before a CPU
        /// write commits, while keeping read permission intact so CPU reads never fault.
        /// </summary>
        public void RegisterWritePreAction(RegionSignal action)
        {
            if (action != null)
            {
                ClearVolatile();
            }

            Volatile.Write(ref _writePreAction, action);
        }'''),
)

MULTI_REGION_HANDLE_PAIRS = (
    ('''        public void RegisterPreciseAction(ulong address, ulong size, PreciseRegionSignal action)
        {
            int startHandle = (int)((address - Address) / Granularity);
            int lastHandle = (int)((address + (size - 1) - Address) / Granularity);

            for (int i = startHandle; i <= lastHandle; i++)
            {
                _handles[i].RegisterPreciseAction(action);
            }
        }''',
     '''        public void RegisterPreciseAction(ulong address, ulong size, PreciseRegionSignal action)
        {
            int startHandle = (int)((address - Address) / Granularity);
            int lastHandle = (int)((address + (size - 1) - Address) / Granularity);

            for (int i = startHandle; i <= lastHandle; i++)
            {
                _handles[i].RegisterPreciseAction(action);
            }
        }

        public void RegisterWritePreAction(RegionSignal action)
        {
            for (int i = 0; i < _handles.Length; i++)
            {
                _handles[i].RegisterWritePreAction(action);
            }
        }'''),
)


# ---------------------------------------------------------------------------
# 4. PrivateMemoryAllocator.cs: defer Free/Discard/Destroy on GPU-pinned ranges
# ---------------------------------------------------------------------------
PRIVATE_ALLOCATOR_PAIRS = (
    ('''        private readonly List<T> _blocks;

        private readonly ulong _blockAlignment;''',
     '''        private readonly List<T> _blocks;
        // RewindBox (adapt_unified_memory_zero_copy): ranges still pinned by zero-copy GPU host imports wait here
        // before being recycled, MADV_ZEROed, or destroyed; drained on subsequent Allocate/Free calls under _treeLock.
        private List<(PrivateMemoryAllocator.Block Block, ulong Offset, ulong Size)> _deferredFrees;

        private readonly ulong _blockAlignment;'''),
    ('''        protected Allocation Allocate(ulong size, ulong alignment, Func<MemoryBlock, ulong, T> createBlock)
        {
            // Ensure we have a sane alignment value.''',
     '''        private void DrainDeferredFrees()
        {
            if (_deferredFrees == null || _deferredFrees.Count == 0)
            {
                return;
            }

            for (int i = _deferredFrees.Count - 1; i >= 0; i--)
            {
                (PrivateMemoryAllocator.Block deferredBlock, ulong deferredOffset, ulong deferredSize) = _deferredFrees[i];
                if (deferredBlock.Memory == null || !deferredBlock.Memory.IsRangePinned(deferredOffset, deferredSize))
                {
                    _deferredFrees.RemoveAt(i);
                    FreeImmediate(deferredBlock, deferredOffset, deferredSize);
                }
            }
        }

        protected Allocation Allocate(ulong size, ulong alignment, Func<MemoryBlock, ulong, T> createBlock)
        {
            DrainDeferredFrees();

            // Ensure we have a sane alignment value.'''),
    ('''        public void Free(PrivateMemoryAllocator.Block block, ulong offset, ulong size)
        {
            block.Free(offset, size);

            if (block.IsTotallyFree())
            {
                for (int i = 0; i < _blocks.Count; i++)
                {
                    if (_blocks[i] == block)
                    {
                        _blocks.RemoveAt(i);
                        break;
                    }
                }

                block.Destroy();
            }
            else if (_ownsBackingMemory && MemoryReclaim.PrivateAllocatorEnabled)
            {
                block.Discard(offset, size);
            }
        }''',
     '''        public void Free(PrivateMemoryAllocator.Block block, ulong offset, ulong size)
        {
            DrainDeferredFrees();

            if (block.Memory != null && block.Memory.IsRangePinned(offset, size))
            {
                (_deferredFrees ??= new()).Add((block, offset, size));
                return;
            }

            FreeImmediate(block, offset, size);
        }

        private void FreeImmediate(PrivateMemoryAllocator.Block block, ulong offset, ulong size)
        {
            block.Free(offset, size);

            if (block.IsTotallyFree())
            {
                for (int i = 0; i < _blocks.Count; i++)
                {
                    if (_blocks[i] == block)
                    {
                        _blocks.RemoveAt(i);
                        break;
                    }
                }

                block.Destroy();
            }
            else if (_ownsBackingMemory && MemoryReclaim.PrivateAllocatorEnabled)
            {
                block.Discard(offset, size);
            }
        }'''),
    ('''            _blocks.Clear();
        }''',
     '''            _deferredFrees?.Clear();
            _blocks.Clear();
        }'''),
)


# ---------------------------------------------------------------------------
# 5. MemoryManagerHostTracked.cs: expose zero-alloc contiguous MemoryBlock lookup
# ---------------------------------------------------------------------------
HOST_TRACKED_MM_PAIRS = (
    ('''        public IEnumerable<HostMemoryRange> GetHostRegions(ulong va, ulong size)''',
     '''        public bool TryGetContiguousHostBlock(ulong va, ulong size, out MemoryBlock memory, out ulong offset)
        {
            if (size == 0 || size > int.MaxValue || !ValidateAddressAndSize(va, size) || !_pages.IsRangeMapped(va, size))
            {
                memory = null;
                offset = 0;
                return false;
            }

            try
            {
                return TryGetVirtualContiguous(va, (int)size, out memory, out offset);
            }
            catch (InvalidMemoryRegionException)
            {
                memory = null;
                offset = 0;
                return false;
            }
        }

        public IEnumerable<HostMemoryRange> GetHostRegions(ulong va, ulong size)'''),
)


# ---------------------------------------------------------------------------
# 6. MemoryOwner.cs: page-aligned NativeBufferManager + zero-copy detach for GPU upload
# ---------------------------------------------------------------------------
MEMORY_OWNER_PAIRS = (
    ('''            private nint _ptr;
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
            }''',
     '''            private nint _ptr;
            public readonly int Capacity;
            public readonly long ByteLength;
            public readonly long AlignedByteLength;
            public readonly bool IsPageAligned;
            public long Returned;
            public LinkedListNode<NativeBufferManager>? AgeNode;
            public LinkedListNode<NativeBufferManager>? SizeNode;
            private int _pinCount;
            private int _pendingFree;

            public nint RawPointer => Volatile.Read(ref _ptr);

            public unsafe NativeBufferManager(int capacity, long byteLength, bool zeroed)
            {
                Capacity = capacity;
                ByteLength = byteLength;

                // RewindBox (adapt_unified_memory_zero_copy): align large native buffers to the Apple host page
                // (16 KiB) so TextureView.SetData can import them zero-copy via VK_EXT_external_memory_host.
                long pageSize = Environment.SystemPageSize;
                if ((OperatingSystem.IsIOS() || OperatingSystem.IsMacOS()) && pageSize > 0 && (pageSize & (pageSize - 1)) == 0)
                {
                    long aligned = (byteLength + pageSize - 1) & ~(pageSize - 1);
                    AlignedByteLength = aligned;
                    IsPageAligned = true;
                    void* p = NativeMemory.AlignedAlloc((nuint)aligned, (nuint)pageSize);
                    if (zeroed)
                    {
                        NativeMemory.Clear(p, (nuint)aligned);
                    }
                    _ptr = (nint)p;
                }
                else
                {
                    AlignedByteLength = byteLength;
                    IsPageAligned = false;
                    void* p = zeroed ? NativeMemory.AllocZeroed((nuint)byteLength) : NativeMemory.Alloc((nuint)byteLength);
                    _ptr = (nint)p;
                }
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
                    if (IsPageAligned)
                    {
                        NativeMemory.AlignedFree((void*)ptr);
                    }
                    else
                    {
                        NativeMemory.Free((void*)ptr);
                    }
                    GC.SuppressFinalize(this);
                }
            }'''),
    ('''        /// <inheritdoc/>
        public void Dispose()''',
     '''        /// <summary>
        /// RewindBox (adapt_unified_memory_zero_copy): transfers exclusive ownership of a page-aligned native buffer
        /// to a zero-copy GPU upload; invoking release returns the buffer to NativePooling once the GPU fence completes.
        /// </summary>
        public bool TryDetachPageAlignedNative(out nint pointer, out ulong alignedByteLength, out Action? release)
        {
            NativeBufferManager? native = _native;
            if (native is null || !native.IsPageAligned)
            {
                pointer = 0;
                alignedByteLength = 0;
                release = null;
                return false;
            }

            nint ptr = native.RawPointer;
            if (ptr == 0 || native.AlignedByteLength <= 0 || native.IsPinned)
            {
                pointer = 0;
                alignedByteLength = 0;
                release = null;
                return false;
            }

            if (Interlocked.CompareExchange(ref _native, null, native) != native)
            {
                pointer = 0;
                alignedByteLength = 0;
                release = null;
                return false;
            }

            pointer = ptr;
            alignedByteLength = (ulong)native.AlignedByteLength;
            release = () => NativePooling.Return(native);
            return true;
        }

        /// <inheritdoc/>
        public void Dispose()'''),
)


# ---------------------------------------------------------------------------
# 7. IRenderer.cs, ThreadedRenderer.cs, CreateHostBufferCommand.cs
# ---------------------------------------------------------------------------
IRENDERER_PAIRS = (
    ('''        bool PrepareHostMapping(nint address, ulong size);''',
     '''        bool PrepareHostMapping(nint address, ulong size);

        // RewindBox (adapt_unified_memory_zero_copy): zero-copy unified GPU buffers backed directly by guest RAM.
        bool SupportsUnifiedGpuBuffers => false;
        bool PrepareUnifiedBufferMapping(nint address, ulong size, Action onReleased, out long importToken, bool fullGpuUsage = true)
        {
            importToken = 0;
            return false;
        }
        BufferHandle CreateUnifiedBuffer(nint pointer, int size, long importToken) => CreateBuffer(pointer, size);
        BufferHandle CreateImportedBuffer(nint pointer, int size, long importToken) => CreateBuffer(pointer, size);
        void EnsureUnifiedBufferIdle(BufferHandle buffer, int offset, int size) { }'''),
)

CREATE_HOST_BUFFER_CMD_PAIRS = (
    ('''        private nint _pointer;
        private int _size;

        public void Set(BufferHandle threadedHandle, nint pointer, int size)
        {
            _threadedHandle = threadedHandle;
            _pointer = pointer;
            _size = size;
        }

        public static void Run(ref CreateHostBufferCommand command, ThreadedRenderer threaded, IRenderer renderer)
        {
            threaded.Buffers.AssignBuffer(command._threadedHandle, renderer.CreateBuffer(command._pointer, command._size));
        }''',
     '''        private nint _pointer;
        private int _size;
        private bool _unified;
        private long _importToken;

        public void Set(BufferHandle threadedHandle, nint pointer, int size, bool unified = false, long importToken = 0)
        {
            _threadedHandle = threadedHandle;
            _pointer = pointer;
            _size = size;
            _unified = unified;
            _importToken = importToken;
        }

        public static void Run(ref CreateHostBufferCommand command, ThreadedRenderer threaded, IRenderer renderer)
        {
            BufferHandle real = command._unified
                ? renderer.CreateUnifiedBuffer(command._pointer, command._size, command._importToken)
                : command._importToken != 0
                    ? renderer.CreateImportedBuffer(command._pointer, command._size, command._importToken)
                    : renderer.CreateBuffer(command._pointer, command._size);
            threaded.Buffers.AssignBuffer(command._threadedHandle, real);
        }'''),
)

THREADED_RENDERER_PAIRS = (
    ('''        // RewindBox (adapt_forced_syncpoint_wait): commands the render thread has completed, read by the forced CPU-side
        // syncpoint wait as progress while the GPU thread waits on the render thread.
        private long _completedCommands;
        public long CompletedCommands => Volatile.Read(ref _completedCommands);''',
     '''        // RewindBox (adapt_forced_syncpoint_wait): commands the render thread has completed, read by the forced CPU-side
        // syncpoint wait as progress while the GPU thread waits on the render thread.
        private long _completedCommands;
        private long _producedCommands;
        public long CompletedCommands => Volatile.Read(ref _completedCommands);'''),
    ('''            _spanPool = new CircularSpanPool(this, SpanPoolBytes);''',
     '''            // RewindBox (adapt_unified_memory_zero_copy): unified zero-copy GPU buffers bypass SetBufferData span copies;
            // 16 MiB on iOS halves permanent native span pool footprint while retaining automatic overflow fallback.
            int spanPoolBytes = OperatingSystem.IsIOS() ? 16 * 1024 * 1024 : SpanPoolBytes;
            _spanPool = new CircularSpanPool(this, spanPoolBytes);'''),
    ('''        internal void QueueCommand()
        {
            ThrowIfFailed();
            int result = Interlocked.Increment(ref _commandCount);''',
     '''        internal void QueueCommand()
        {
            ThrowIfFailed();
            Interlocked.Increment(ref _producedCommands);
            int result = Interlocked.Increment(ref _commandCount);'''),
    ('''        public bool PrepareHostMapping(nint address, ulong size)
        {
            return _baseRenderer.PrepareHostMapping(address, size);
        }''',
     '''        public bool PrepareHostMapping(nint address, ulong size)
        {
            return _baseRenderer.PrepareHostMapping(address, size);
        }

        public bool SupportsUnifiedGpuBuffers => _baseRenderer.SupportsUnifiedGpuBuffers;

        public bool PrepareUnifiedBufferMapping(nint address, ulong size, Action onReleased, out long importToken, bool fullGpuUsage = true)
        {
            return _baseRenderer.PrepareUnifiedBufferMapping(address, size, onReleased, out importToken, fullGpuUsage);
        }

        public unsafe BufferHandle CreateUnifiedBuffer(nint pointer, int size, long importToken)
        {
            BufferHandle handle = Buffers.CreateBufferHandle();
            New<CreateHostBufferCommand>()->Set(handle, pointer, size, unified: true, importToken: importToken);
            QueueCommand();

            return handle;
        }

        public unsafe BufferHandle CreateImportedBuffer(nint pointer, int size, long importToken)
        {
            BufferHandle handle = Buffers.CreateBufferHandle();
            New<CreateHostBufferCommand>()->Set(handle, pointer, size, unified: false, importToken: importToken);
            QueueCommand();

            return handle;
        }

        public void EnsureUnifiedBufferIdle(BufferHandle buffer, int offset, int size)
        {
            if (!Volatile.Read(ref _running))
            {
                return;
            }

            long snapshot = Volatile.Read(ref _producedCommands);
            if (Volatile.Read(ref _completedCommands) < snapshot)
            {
                WakeRenderThread();
                _galWorkAvailable.Set();
                SpinWait spin = new();
                while (Volatile.Read(ref _running) && Volatile.Read(ref _completedCommands) < snapshot)
                {
                    ThrowIfFailed();
                    spin.SpinOnce();
                }
            }

            if (!Volatile.Read(ref _running))
            {
                return;
            }

            BufferHandle realHandle = Buffers.MapBuffer(buffer);
            if (realHandle != BufferHandle.Null)
            {
                _baseRenderer.EnsureUnifiedBufferIdle(realHandle, offset, size);
            }
        }'''),
)


# ---------------------------------------------------------------------------
# 8. PhysicalMemory.cs: zero-alloc TryPinHostRange for guest RAM host imports
# ---------------------------------------------------------------------------
PHYSICAL_MEMORY_PAIRS = (
    ('''        public nint GetHostPointer(MultiRange range)''',
     '''        /// <summary>
        /// RewindBox (adapt_unified_memory_zero_copy): resolves a single contiguous guest range to its backing
        /// MemoryBlock and pins the aligned host page range so Metal/Vulkan can import it zero-copy safely.
        /// </summary>
        public bool TryPinHostRange(ulong address, ulong size, out nint hostPointer, out Action releasePin)
        {
            hostPointer = 0;
            releasePin = null;

            if (size == 0 || !_cpuMemory.TryGetContiguousHostBlock(address, size, out MemoryBlock memory, out ulong offset))
            {
                return false;
            }

            ulong pageSize = MemoryBlock.GetPageSize();
            ulong pageMask = pageSize - 1;
            ulong alignedOffset = offset & ~pageMask;
            ulong endOffset = offset + size;
            if (endOffset < offset)
            {
                return false;
            }

            ulong alignedEnd = (endOffset + pageMask) & ~pageMask;
            if (alignedEnd < endOffset || alignedEnd > memory.Size)
            {
                return false;
            }

            ulong alignedSize = alignedEnd - alignedOffset;
            if (!memory.TryPinRange(alignedOffset, alignedSize))
            {
                return false;
            }

            try
            {
                hostPointer = memory.GetPointer(offset, size);
                if (hostPointer == 0)
                {
                    memory.UnpinRange(alignedOffset, alignedSize);
                    return false;
                }
            }
            catch
            {
                memory.UnpinRange(alignedOffset, alignedSize);
                return false;
            }

            releasePin = () => memory.UnpinRange(alignedOffset, alignedSize);
            return true;
        }

        public bool TryPinHostRange(MultiRange range, out nint hostPointer, out Action releasePin)
        {
            if (range.Count == 1)
            {
                MemoryRange singleRange = range.GetSubRange(0);
                if (singleRange.Address != MemoryManager.PteUnmapped)
                {
                    return TryPinHostRange(singleRange.Address, singleRange.Size, out hostPointer, out releasePin);
                }
            }

            hostPointer = 0;
            releasePin = null;
            return false;
        }

        public nint GetHostPointer(MultiRange range)'''),
)


# ---------------------------------------------------------------------------
# 9. Buffer.cs: zero-copy unified GPU buffers + fence-safe CPU-write demotion
# ---------------------------------------------------------------------------
GPU_BUFFER_PAIRS = (
    ('''        private const ulong GranularBufferThreshold = 4096;''',
     '''        private const ulong GranularBufferThreshold = 4096;
        // RewindBox (adapt_unified_memory_zero_copy): guest buffers >= 16 KiB (1 iOS page) share guest RAM
        // zero-copy via VK_EXT_external_memory_host; dynamic CPU-rewritten buffers demote once to a private mirror copy.
        private const ulong UnifiedBufferMinSize = 16 * 1024;
        private const ulong UnifiedBufferMaxSize = 64 * 1024 * 1024;'''),
    ('''        /// RewindBox (adapt_cold_buffer_trim): the buffer cache's use epoch (seconds of play) when it last returned or
        /// added this buffer.
        /// </summary>
        public int LastUseEpoch;''',
     '''        /// RewindBox (adapt_cold_buffer_trim): the buffer cache's use epoch (seconds of play) when it last returned or
        /// added this buffer.
        /// </summary>
        public int LastUseEpoch;

        // RewindBox (adapt_unified_memory_zero_copy): whether this buffer directly aliases guest RAM (zero Metal RAM).
        private bool _isHostUnified;
        private int _usedByGpu;
        private int _demoteRequested;
        private int _unmappedUnified;
        internal bool CountedInCacheBytes;
        private readonly RegionSignal _unifiedWritePreAction;

        public bool IsHostUnified => _isHostUnified;'''),
    ('''            BufferAccess access = BackingState.SwitchAccess(this);

            Handle = context.Renderer.CreateBuffer((int)size, access);''',
     '''            BufferAccess access = BackingState.SwitchAccess(this);

            bool hasNonUnifiedGpuWrites = false;
            for (int i = 0; i < baseBuffers.Length; i++)
            {
                if (!baseBuffers[i]._isHostUnified && baseBuffers[i]._modifiedRanges is { HasRanges: true })
                {
                    hasNonUnifiedGpuWrites = true;
                    break;
                }
            }

            bool tryUnified = !sparseCompatible &&
                !hasNonUnifiedGpuWrites &&
                stage != BufferStage.Internal &&
                !access.HasFlag(BufferAccess.Stream) &&
                size >= UnifiedBufferMinSize &&
                size <= UnifiedBufferMaxSize &&
                context.Renderer.SupportsUnifiedGpuBuffers;

            if (tryUnified && physicalMemory.TryPinHostRange(address, size, out nint hostPtr, out Action releasePin))
            {
                if (context.Renderer.PrepareUnifiedBufferMapping(hostPtr, size, releasePin, out long importToken, fullGpuUsage: true))
                {
                    Handle = context.Renderer.CreateUnifiedBuffer(hostPtr, (int)size, importToken);
                    _isHostUnified = true;
                }
                else
                {
                    releasePin();
                }
            }

            if (!_isHostUnified)
            {
                Handle = context.Renderer.CreateBuffer((int)size, access);
            }'''),
    ('''            _externalFlushDelegate = ExternalFlush;
            _loadDelegate = LoadRegion;
            _modifiedDelegate = RegionModified;''',
     '''            _externalFlushDelegate = ExternalFlush;
            _loadDelegate = LoadRegion;
            _modifiedDelegate = RegionModified;
            _unifiedWritePreAction = OnUnifiedCpuWrite;

            // Always overwrite inherited tracking handles so a non-unified merged buffer never keeps a stale write pre-action.
            RegisterUnifiedWritePreAction(_isHostUnified ? _unifiedWritePreAction : null);'''),
    ('''        public BufferRange GetRangeAligned(ulong address, ulong size, bool write)
        {
            ulong end = ((address + size + MemoryManager.PageMask) & ~MemoryManager.PageMask) - Address;
            ulong offset = address - Address;

            return new BufferRange(Handle, (int)offset, (int)(end - offset), write);
        }''',
     '''        private void RegisterUnifiedWritePreAction(RegionSignal action)
        {
            if (_useGranular)
            {
                _memoryTrackingGranular?.RegisterWritePreAction(action);
            }
            else
            {
                _memoryTracking?.RegisterWritePreAction(action);
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void NoteGpuUse()
        {
            if (_isHostUnified && Volatile.Read(ref _usedByGpu) == 0)
            {
                Volatile.Write(ref _usedByGpu, 1);
            }
        }

        private void OnUnifiedCpuWrite(ulong address, ulong size)
        {
            if (!_isHostUnified || Volatile.Read(ref _demoteRequested) != 0)
            {
                return;
            }

            if (Volatile.Read(ref _usedByGpu) == 0)
            {
                return;
            }

            ulong maxAddress = Math.Max(address, Address);
            ulong minEndAddress = Math.Min(address + size, EndAddress);
            if (maxAddress >= minEndAddress)
            {
                return;
            }

            int offset = (int)(maxAddress - Address);
            int writeSize = (int)(minEndAddress - maxAddress);

            _context.Renderer.EnsureUnifiedBufferIdle(Handle, offset, writeSize);
            Volatile.Write(ref _demoteRequested, 1);
        }

        public void EnsureCpuWriteSafeAndDemote(ulong address, ulong size)
        {
            if (!_isHostUnified || Volatile.Read(ref _usedByGpu) == 0)
            {
                return;
            }

            OnUnifiedCpuWrite(address, size);
            DemoteFromHostUnified();
        }

        private void DemoteFromHostUnified()
        {
            if (!_isHostUnified)
            {
                return;
            }

            _isHostUnified = false;
            Volatile.Write(ref _demoteRequested, 0);
            RegisterUnifiedWritePreAction(null);

            BufferAccess access = BackingState.SwitchAccess(this);
            BufferHandle oldHandle = Handle;
            BufferHandle newHandle = _context.Renderer.CreateBuffer((int)Size, access);

            if (_modifiedRanges is { HasRanges: true })
            {
                _context.Renderer.Pipeline.CopyBuffer(oldHandle, newHandle, 0, 0, (int)Size);
                _modifiedRanges.SelfMigration();
                Handle = newHandle;
            }
            else
            {
                using (ReadOnlyRegion region = _physicalMemory.GetReadOnlyRegion(Address, (int)Size))
                {
                    _context.Renderer.SetBufferData(newHandle, 0, region.Span);
                }

                Handle = newHandle;
                _context.Renderer.DeleteBuffer(oldHandle);
            }

            _physicalMemory.BufferCache.BufferBackingChanged(this);
        }

        public BufferRange GetRangeAligned(ulong address, ulong size, bool write)
        {
            NoteGpuUse();
            ulong end = ((address + size + MemoryManager.PageMask) & ~MemoryManager.PageMask) - Address;
            ulong offset = address - Address;

            return new BufferRange(Handle, (int)offset, (int)(end - offset), write);
        }'''),
    ('''        public BufferRange GetRange(ulong address, ulong size, bool write)
        {
            int offset = (int)(address - Address);

            return new BufferRange(Handle, offset, (int)size, write);
        }''',
     '''        public BufferRange GetRange(ulong address, ulong size, bool write)
        {
            NoteGpuUse();
            int offset = (int)(address - Address);

            return new BufferRange(Handle, offset, (int)size, write);
        }'''),
    ('''        public void SynchronizeMemory(ulong address, ulong size)
        {
            if (_useGranular)''',
     '''        public void SynchronizeMemory(ulong address, ulong size)
        {
            if (_isHostUnified && Volatile.Read(ref _demoteRequested) != 0)
            {
                DemoteFromHostUnified();
            }

            if (_useGranular)'''),
    ('''                    else
                    {
                        BackingState.RecordSet();
                        using (ReadOnlyRegion region = _physicalMemory.GetReadOnlyRegion(Address, (int)Size))
                        {
                            _context.Renderer.SetBufferData(Handle, 0, region.Span);
                        }
                        CopyToDependantVirtualBuffers();
                    }''',
     '''                    else
                    {
                        if (!_isHostUnified)
                        {
                            BackingState.RecordSet();
                            using (ReadOnlyRegion region = _physicalMemory.GetReadOnlyRegion(Address, (int)Size))
                            {
                                _context.Renderer.SetBufferData(Handle, 0, region.Span);
                            }
                        }
                        CopyToDependantVirtualBuffers();
                    }'''),
    ('''        private void TryQueueBackingChange(BufferStage stage)
        {
            if (BackingState.ShouldChangeBacking(stage))''',
     '''        private void TryQueueBackingChange(BufferStage stage)
        {
            if (_isHostUnified)
            {
                return;
            }

            if (BackingState.ShouldChangeBacking(stage))'''),
    ('''        public void SignalModified(ulong address, ulong size, BufferStage stage)
        {
            EnsureRangeList();''',
     '''        public void SignalModified(ulong address, ulong size, BufferStage stage)
        {
            NoteGpuUse();
            EnsureRangeList();'''),
    ('''            if (BackingState.ShouldChangeBacking())
            {
                ChangeBacking();
            }''',
     '''            if (_isHostUnified)
            {
                return false;
            }

            if (BackingState.ShouldChangeBacking())
            {
                ChangeBacking();
            }'''),
    ('''        private void LoadRegion(ulong mAddress, ulong mSize)
        {
            using var gpuWork = PD.Track(PD.Work.BufferLoad);
            BackingState.RecordSet();

            int offset = (int)(mAddress - Address);

            using (ReadOnlyRegion region = _physicalMemory.GetReadOnlyRegion(mAddress, (int)mSize))
            {
                _context.Renderer.SetBufferData(Handle, offset, region.Span);
            }

            CopyToDependantVirtualBuffers(mAddress, mSize);
        }''',
     '''        private void LoadRegion(ulong mAddress, ulong mSize)
        {
            if (_isHostUnified)
            {
                CopyToDependantVirtualBuffers(mAddress, mSize);
                return;
            }

            using var gpuWork = PD.Track(PD.Work.BufferLoad);
            BackingState.RecordSet();

            int offset = (int)(mAddress - Address);

            using (ReadOnlyRegion region = _physicalMemory.GetReadOnlyRegion(mAddress, (int)mSize))
            {
                _context.Renderer.SetBufferData(Handle, offset, region.Span);
            }

            CopyToDependantVirtualBuffers(mAddress, mSize);
        }'''),
    ('''        public void CopyTo(Buffer destination, int dstOffset)
        {
            CopyFromDependantVirtualBuffers();
            _context.Renderer.Pipeline.CopyBuffer(Handle, destination.Handle, 0, dstOffset, (int)Size);
        }''',
     '''        public void CopyTo(Buffer destination, int dstOffset)
        {
            CopyFromDependantVirtualBuffers();

            if (_isHostUnified && destination._isHostUnified)
            {
                // Both buffers alias the same guest RAM pages: avoid overlapping vkCmdCopyBuffer UB.
                if (_modifiedRanges is { HasRanges: true })
                {
                    _context.Renderer.Pipeline.Barrier();
                }
                return;
            }

            if (destination._isHostUnified && _modifiedRanges is not { HasRanges: true })
            {
                return;
            }

            NoteGpuUse();
            destination.NoteGpuUse();
            _context.Renderer.Pipeline.CopyBuffer(Handle, destination.Handle, 0, dstOffset, (int)Size);
        }'''),
    ('''        private void FlushImpl(BufferHandle handle, ulong address, ulong size)
        {
            int offset = (int)(address - Address);''',
     '''        private void FlushImpl(BufferHandle handle, ulong address, ulong size)
        {
            if (_isHostUnified && handle == Handle)
            {
                // GPU wrote directly into guest RAM via unified zero-copy buffer and WaitForAndFlushRanges
                // already waited for the GPU syncpoint; skip readback + memcpy when no virtual buffer overlays it.
                _virtualDependenciesLock.EnterReadLock();
                bool hasVirtual = _virtualDependencies != null;
                _virtualDependenciesLock.ExitReadLock();

                if (!hasVirtual)
                {
                    return;
                }
            }

            int offset = (int)(address - Address);'''),
    ('''        public void Unmapped(ulong address, ulong size)
        {
            BufferModifiedRangeList modifiedRanges = _modifiedRanges;

            modifiedRanges?.Clear(address, size);

            UnmappedSequence++;
        }''',
     '''        public void Unmapped(ulong address, ulong size)
        {
            BufferModifiedRangeList modifiedRanges = _modifiedRanges;

            modifiedRanges?.Clear(address, size);

            if (_isHostUnified && Interlocked.Exchange(ref _unmappedUnified, 1) == 0)
            {
                _physicalMemory.BufferCache.NotifyUnifiedBufferUnmapped(this);
            }

            UnmappedSequence++;
        }'''),
    ('''        public void DisposeData()
        {
            _modifiedRanges?.Clear();

            _context.Renderer.DeleteBuffer(Handle);''',
     '''        public void DisposeData()
        {
            if (_isHostUnified)
            {
                _isHostUnified = false;
                if (!_bufferInherited)
                {
                    RegisterUnifiedWritePreAction(null);
                }
            }

            _modifiedRanges?.Clear();

            _context.Renderer.DeleteBuffer(Handle);'''),
)


# ---------------------------------------------------------------------------
# 10. BufferCache.cs: unified accounting, unmapped pruning, direct-write guard, GPU-ordered copy/clear
# ---------------------------------------------------------------------------
BUFFER_CACHE_PAIRS = (
    ('''using System;
using System.Collections.Generic;
using System.Runtime.CompilerServices;''',
     '''using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Threading;'''),
    ('''        private ulong _maxCachedBufferBytes = DefaultMaxCachedBufferBytes;
        private ulong _cachedBufferBytes;''',
     '''        private ulong _maxCachedBufferBytes = DefaultMaxCachedBufferBytes;
        private ulong _cachedBufferBytes;
        private readonly ConcurrentQueue<Buffer> _unmappedUnifiedBuffers = new();
        private int _unmappedUnifiedCount;'''),
    ('''            _buffers.Add(buffer);
            _cachedBufferBytes += buffer.Size;
            buffer.LastUseEpoch = UseEpoch(); // RewindBox (adapt_cold_buffer_trim)
            buffer.CacheNode = _lruBuffers.AddLast(buffer);

            EnforceCapacity(buffer);''',
     '''            _buffers.Add(buffer);
            if (!buffer.IsHostUnified)
            {
                buffer.CountedInCacheBytes = true;
                _cachedBufferBytes += buffer.Size;
            }
            buffer.LastUseEpoch = UseEpoch(); // RewindBox (adapt_cold_buffer_trim)
            buffer.CacheNode = _lruBuffers.AddLast(buffer);

            PruneUnmappedUnified();
            EnforceCapacity(buffer);'''),
    ('''            if (buffer.CacheNode != null)
            {
                _lruBuffers.Remove(buffer.CacheNode);
                buffer.CacheNode = null;
                _cachedBufferBytes -= buffer.Size;
            }''',
     '''            if (buffer.CacheNode != null)
            {
                _lruBuffers.Remove(buffer.CacheNode);
                buffer.CacheNode = null;
                if (buffer.CountedInCacheBytes)
                {
                    buffer.CountedInCacheBytes = false;
                    _cachedBufferBytes -= buffer.Size;
                }
            }'''),
    ('''        public ulong Trim(MemoryPressureLevel level, bool byCapacity = false)
        {
            if (!GraphicsConfig.EnableHostMemoryBudgetTracking)
            {
                return 0;
            }''',
     '''        public void NotifyUnifiedBufferUnmapped(Buffer buffer)
        {
            _unmappedUnifiedBuffers.Enqueue(buffer);
            Interlocked.Increment(ref _unmappedUnifiedCount);
        }

        private void PruneUnmappedUnified()
        {
            int pending = Volatile.Read(ref _unmappedUnifiedCount);
            if (_evictionSuppressDepth != 0 || pending == 0)
            {
                return;
            }

            bool evicted = false;
            for (int i = 0; i < pending && _unmappedUnifiedBuffers.TryDequeue(out Buffer buffer); i++)
            {
                Interlocked.Decrement(ref _unmappedUnifiedCount);

                if (buffer.CacheNode == null || !buffer.IsHostUnified)
                {
                    continue;
                }

                if (buffer.CanEvict())
                {
                    _buffers.Remove(buffer);
                    RemoveBufferTracking(buffer);
                    buffer.Dispose();
                    evicted = true;
                }
                else
                {
                    _unmappedUnifiedBuffers.Enqueue(buffer);
                    Interlocked.Increment(ref _unmappedUnifiedCount);
                }
            }

            if (evicted)
            {
                _pruneCaches = true;
                NotifyBuffersModified?.Invoke();
            }
        }

        public void PrepareForDirectCpuWrite(ulong address, ulong size)
        {
            if (address == MemoryManager.PteUnmapped || size == 0 || address > ulong.MaxValue - size || !_context.Renderer.SupportsUnifiedGpuBuffers)
            {
                return;
            }

            Buffer hit = FindBufferHit(address, size);
            if (hit != null)
            {
                if (hit.IsHostUnified)
                {
                    hit.EnsureCpuWriteSafeAndDemote(address, size);
                }
                return;
            }

            ReadOnlySpan<Buffer> overlaps = _buffers.FindOverlapsAsSpan(address, size);
            if (overlaps.Length == 0)
            {
                return;
            }

            if (overlaps.Length == 1)
            {
                Buffer single = overlaps[0];
                if (single.IsHostUnified)
                {
                    single.EnsureCpuWriteSafeAndDemote(address, size);
                }
                return;
            }

            Buffer[] copy = overlaps.ToArray();
            for (int i = 0; i < copy.Length; i++)
            {
                if (copy[i].IsHostUnified)
                {
                    copy[i].EnsureCpuWriteSafeAndDemote(address, size);
                }
            }
        }

        public ulong Trim(MemoryPressureLevel level, bool byCapacity = false)
        {
            PruneUnmappedUnified();

            if (!GraphicsConfig.EnableHostMemoryBudgetTracking)
            {
                return 0;
            }'''),
    ('''                if (buffer.CanEvict())
                {
                    _buffers.Remove(buffer);
                    RemoveBufferTracking(buffer);
                    buffer.Dispose();
                    evicted++;
                }''',
     '''                if (!buffer.IsHostUnified && buffer.CanEvict())
                {
                    _buffers.Remove(buffer);
                    RemoveBufferTracking(buffer);
                    buffer.Dispose();
                    evicted++;
                }'''),
    ('''                if (buffer != protectedBuffer && buffer.CanEvict())
                {
                    _buffers.Remove(buffer);
                    RemoveBufferTracking(buffer);
                    buffer.Dispose();
                    buffersEvicted = true;
                }''',
     '''                // Do not evict active unified zero-copy buffers during capacity trims: they hold 0 duplicate Metal bytes.
                if (buffer != protectedBuffer && !buffer.IsHostUnified && buffer.CanEvict())
                {
                    _buffers.Remove(buffer);
                    RemoveBufferTracking(buffer);
                    buffer.Dispose();
                    buffersEvicted = true;
                }'''),
    ('''            _context.Renderer.Pipeline.CopyBuffer(
                srcBuffer.Handle,
                dstBuffer.Handle,
                srcOffset,
                dstOffset,
                (int)size);

            if (srcBuffer.IsModified(srcAddress, size))
            {
                dstBuffer.SignalModified(dstAddress, size, BufferStage.Copy);
            }
            else
            {
                // Optimization: If the data being copied is already in memory, then copy it directly instead of flushing from GPU.

                dstBuffer.ClearModified(dstAddress, size);
                using (ReadOnlyRegion source = memoryManager.Physical.GetReadOnlyRegion(srcAddress, (int)size))
                {
                    memoryManager.Physical.WriteTrackedResource(dstAddress, source.Span, ResourceKind.Buffer);
                }
            }''',
     '''            srcBuffer.NoteGpuUse();
            dstBuffer.NoteGpuUse();
            _context.Renderer.Pipeline.CopyBuffer(
                srcBuffer.Handle,
                dstBuffer.Handle,
                srcOffset,
                dstOffset,
                (int)size);

            if (dstBuffer.IsHostUnified)
            {
                // Keep GPU ordering without racing a concurrent CPU write into the same unified guest RAM pages.
                dstBuffer.SignalModified(dstAddress, size, BufferStage.Copy);
                memoryManager.Physical.SignalTextureWrite(dstAddress, size);
            }
            else if (srcBuffer.IsModified(srcAddress, size))
            {
                dstBuffer.SignalModified(dstAddress, size, BufferStage.Copy);
            }
            else
            {
                // Optimization: If the data being copied is already in memory, then copy it directly instead of flushing from GPU.

                dstBuffer.ClearModified(dstAddress, size);
                using (ReadOnlyRegion source = memoryManager.Physical.GetReadOnlyRegion(srcAddress, (int)size))
                {
                    memoryManager.Physical.WriteTrackedResource(dstAddress, source.Span, ResourceKind.Buffer);
                }
            }'''),
    ('''                _context.Renderer.Pipeline.ClearBuffer(buffer.Handle, offset, (int)subRange.Size, value);

                memoryManager.Physical.FillTrackedResource(subRange.Address, subRange.Size, value, ResourceKind.Buffer);''',
     '''                buffer.NoteGpuUse();
                _context.Renderer.Pipeline.ClearBuffer(buffer.Handle, offset, (int)subRange.Size, value);

                if (buffer.IsHostUnified)
                {
                    buffer.SignalModified(subRange.Address, subRange.Size, BufferStage.Copy);
                    memoryManager.Physical.SignalTextureWrite(subRange.Address, subRange.Size);
                }
                else
                {
                    memoryManager.Physical.FillTrackedResource(subRange.Address, subRange.Size, value, ResourceKind.Buffer);
                }'''),
    ('''        public void BufferBackingChanged(Buffer buffer)
        {
            Touch(buffer);
            NotifyBuffersModified?.Invoke();

            RecreateMultiRangeBuffers(buffer.Address, buffer.Size);
        }''',
     '''        public void BufferBackingChanged(Buffer buffer)
        {
            if (buffer.CacheNode != null && !buffer.IsHostUnified && !buffer.CountedInCacheBytes)
            {
                buffer.CountedInCacheBytes = true;
                _cachedBufferBytes += buffer.Size;
            }

            Touch(buffer);
            NotifyBuffersModified?.Invoke();

            RecreateMultiRangeBuffers(buffer.Address, buffer.Size);
        }'''),
)


# ---------------------------------------------------------------------------
# 11. ConstantBufferUpdater.cs: guard unified buffers before inline UBO write
# ---------------------------------------------------------------------------
CB_UPDATER_PAIRS = (
    ('''                if (memoryManager.Physical.WriteWithRedundancyCheck(_ubBeginCpuAddress, data))''',
     '''                memoryManager.Physical.BufferCache.PrepareForDirectCpuWrite(_ubBeginCpuAddress, _ubByteCount);
                if (memoryManager.Physical.WriteWithRedundancyCheck(_ubBeginCpuAddress, data))'''),
)


# ---------------------------------------------------------------------------
# 12. TextureGroup.cs: pin guest RAM before zero-copy linear texture flush import
# ---------------------------------------------------------------------------
TEXTURE_GROUP_PAIRS = (
    ('''                bool canImport = Storage.Info.IsLinear && Storage.Info.Stride >= Storage.Info.Width * Storage.Info.FormatInfo.BytesPerPixel;

                nint hostPointer = canImport ? _physicalMemory.GetHostPointer(Storage.Range) : 0;

                if (hostPointer != 0 && _context.Renderer.PrepareHostMapping(hostPointer, Storage.Size))
                {
                    _flushBuffer = _context.Renderer.CreateBuffer(hostPointer, (int)Storage.Size);
                    _flushBufferImported = true;
                }
                else
                {
                    _flushBuffer = _context.Renderer.CreateBuffer((int)Storage.Size, BufferAccess.HostMemory);
                    _flushBufferImported = false;
                }''',
     '''                bool canImport = Storage.Info.IsLinear && Storage.Info.Stride >= Storage.Info.Width * Storage.Info.FormatInfo.BytesPerPixel;

                _flushBufferImported = false;
                if (canImport && _physicalMemory.TryPinHostRange(Storage.Range, out nint pinnedPtr, out Action releasePin))
                {
                    if (_context.Renderer.PrepareUnifiedBufferMapping(pinnedPtr, Storage.Size, releasePin, out long importToken, fullGpuUsage: false))
                    {
                        _flushBuffer = _context.Renderer.CreateImportedBuffer(pinnedPtr, (int)Storage.Size, importToken);
                        _flushBufferImported = true;
                    }
                    else
                    {
                        releasePin();
                    }
                }
                else if (canImport && !OperatingSystem.IsIOS())
                {
                    nint hostPointer = _physicalMemory.GetHostPointer(Storage.Range);
                    if (hostPointer != 0 && _context.Renderer.PrepareHostMapping(hostPointer, Storage.Size))
                    {
                        _flushBuffer = _context.Renderer.CreateBuffer(hostPointer, (int)Storage.Size);
                        _flushBufferImported = true;
                    }
                }

                if (!_flushBufferImported)
                {
                    _flushBuffer = _context.Renderer.CreateBuffer((int)Storage.Size, BufferAccess.HostMemory);
                }'''),
)


# ---------------------------------------------------------------------------
# 13. VulkanInitialization.cs: enable VK_EXT_external_memory_host on iOS (MoltenVK v1.4.2+)
# ---------------------------------------------------------------------------
VULKAN_INIT_PAIRS = (
    ('''            string[] enabledExtensions = _requiredExtensions.Union(
                _desirableExtensions.Intersect(physicalDevice.DeviceExtensions)
                    .Where(extension => !OperatingSystem.IsIOS() || extension != ExtExternalMemoryHost.ExtensionName)).ToArray();''',
     '''            // RewindBox (adapt_unified_memory_zero_copy): MoltenVK v1.4.2 fixes KhronosGroup/MoltenVK#2619;
            // enable VK_EXT_external_memory_host on iOS and verify via live self-probe in VulkanRenderer.
            string[] enabledExtensions = _requiredExtensions.Union(
                _desirableExtensions.Intersect(physicalDevice.DeviceExtensions)).ToArray();'''),
)


# ---------------------------------------------------------------------------
# 14. VulkanRenderer.cs: live self-probe + unified buffer wiring
# ---------------------------------------------------------------------------
VULKAN_RENDERER_PAIRS = (
    ('''        internal bool IsSharedMemory { get; private set; }''',
     '''        internal bool IsSharedMemory { get; private set; }
        public bool SupportsUnifiedGpuBuffers { get; private set; }
        internal ulong MinImportedHostPointerAlignment { get; private set; } = (ulong)Environment.SystemPageSize;'''),
    ('''            bool supportsExtendedDynamicState = Environment.GetEnvironmentVariable("MVK_SUPPORTS_EXT_DYN_STATE") != "0" && _physicalDevice.IsDeviceExtensionPresent(ExtExtendedDynamicState.ExtensionName);

            Capabilities = new HardwareCapabilities(''',
     '''            bool supportsExtendedDynamicState = Environment.GetEnvironmentVariable("MVK_SUPPORTS_EXT_DYN_STATE") != "0" && _physicalDevice.IsDeviceExtensionPresent(ExtExtendedDynamicState.ExtensionName);

            Api.TryGetDeviceExtension(_instance.Instance, _device, out ExtExternalMemoryHost hostMemoryApi);
            bool hasHostImportExt = hostMemoryApi != null &&
                _physicalDevice.IsDeviceExtensionPresent(ExtExternalMemoryHost.ExtensionName) &&
                (!IsMoltenVk || properties.DriverVersion >= 10401);
            bool supportsHostImportedMemory = false;
            bool supportsUnifiedGpuBuffers = false;
            ulong minHostAlignment = (ulong)Environment.SystemPageSize;

            if (hasHostImportExt)
            {
                if (OperatingSystem.IsIOS() || IsMoltenVk)
                {
                    ProbeHostMemoryImport(
                        hostMemoryApi,
                        _physicalDevice.IsDeviceExtensionPresent(KhrDrawIndirectCount.ExtensionName),
                        out supportsHostImportedMemory,
                        out supportsUnifiedGpuBuffers,
                        out minHostAlignment);
                }
                else
                {
                    supportsHostImportedMemory = true;
                }
            }

            MinImportedHostPointerAlignment = minHostAlignment;

            Capabilities = new HardwareCapabilities('''),
    ('''                !OperatingSystem.IsIOS() && _physicalDevice.IsDeviceExtensionPresent(ExtExternalMemoryHost.ExtensionName),''',
     '''                supportsHostImportedMemory,'''),
    ('''            IsSharedMemory = MemoryAllocator.IsDeviceMemoryShared(_physicalDevice);

            MemoryAllocator = new MemoryAllocator(Api, _physicalDevice, _device);
            // RewindBox (adapt_vulkan_memory_journal): the render stage window journals what the allocator holds.
            MemoryAllocator allocator = MemoryAllocator;
            RenderStageTimer.MemoryUsage = allocator.UsageText;

            Api.TryGetDeviceExtension(_instance.Instance, _device, out ExtExternalMemoryHost hostMemoryApi);
            HostMemoryAllocator = new HostMemoryAllocator(MemoryAllocator, Api, hostMemoryApi, _device);''',
     '''            IsSharedMemory = MemoryAllocator.IsDeviceMemoryShared(_physicalDevice);
            SupportsUnifiedGpuBuffers = supportsUnifiedGpuBuffers && IsSharedMemory;

            if (IsMoltenVk || OperatingSystem.IsIOS())
            {
                Logger.Info?.Print(LogClass.Gpu,
                    $"Unified host memory (VK_EXT_external_memory_host): transfer={supportsHostImportedMemory}, " +
                    $"gpuBuffers={SupportsUnifiedGpuBuffers}, sharedMemory={IsSharedMemory}, minAlign={MinImportedHostPointerAlignment} " +
                    "(adapt_unified_memory_zero_copy)");
            }

            MemoryAllocator = new MemoryAllocator(Api, _physicalDevice, _device);
            // RewindBox (adapt_vulkan_memory_journal): the render stage window journals what the allocator holds.
            MemoryAllocator allocator = MemoryAllocator;
            RenderStageTimer.MemoryUsage = allocator.UsageText;

            HostMemoryAllocator = new HostMemoryAllocator(MemoryAllocator, Api, hostMemoryApi, _device, MinImportedHostPointerAlignment);'''),
    ('''            DonatedBufferAllocator.Dispose();

            SurfaceApi.DestroySurface(_instance.Instance, _surface, null);''',
     '''            DonatedBufferAllocator.Dispose();
            HostMemoryAllocator.Dispose();

            SurfaceApi.DestroySurface(_instance.Instance, _surface, null);'''),
    ('''        public bool PrepareHostMapping(nint address, ulong size)
        {
            return Capabilities.SupportsHostImportedMemory &&
                HostMemoryAllocator.TryImport(BufferManager.HostImportedBufferMemoryRequirements, BufferManager.DefaultBufferMemoryFlags, address, size);
        }''',
     '''        private unsafe void ProbeHostMemoryImport(
            ExtExternalMemoryHost hostMemoryApi,
            bool supportsIndirect,
            out bool supportsTransfer,
            out bool supportsFullGpu,
            out ulong minAlignment)
        {
            supportsTransfer = false;
            supportsFullGpu = false;
            minAlignment = (ulong)Environment.SystemPageSize;

            try
            {
                PhysicalDeviceExternalMemoryHostPropertiesEXT hostProps = new()
                {
                    SType = StructureType.PhysicalDeviceExternalMemoryHostPropertiesExt,
                };
                PhysicalDeviceProperties2 props2 = new()
                {
                    SType = StructureType.PhysicalDeviceProperties2,
                    PNext = &hostProps,
                };
                Api.GetPhysicalDeviceProperties2(_physicalDevice.PhysicalDevice, &props2);

                ulong alignment = hostProps.MinImportedHostPointerAlignment;
                if (alignment == 0 || (alignment & (alignment - 1)) != 0 || alignment > (ulong)Environment.SystemPageSize)
                {
                    return;
                }

                minAlignment = Math.Max((ulong)Environment.SystemPageSize, alignment);
                Silk.NET.Vulkan.BufferUsageFlags transferUsage = Silk.NET.Vulkan.BufferUsageFlags.TransferSrcBit | Silk.NET.Vulkan.BufferUsageFlags.TransferDstBit;
                Silk.NET.Vulkan.BufferUsageFlags fullUsage = BufferManager.GetFullUnifiedBufferUsage(supportsIndirect);

                bool transferPropOk = SupportsExternalHostUsage(transferUsage);
                bool fullPropOk = SupportsExternalHostUsage(fullUsage);
                if (!transferPropOk && !fullPropOk)
                {
                    return;
                }

                void* probePtr = NativeMemory.AlignedAlloc((nuint)minAlignment, (nuint)minAlignment);
                if (probePtr == null)
                {
                    return;
                }

                try
                {
                    if (transferPropOk)
                    {
                        supportsTransfer = TestSingleHostImport(hostMemoryApi, probePtr, minAlignment, transferUsage);
                    }

                    if (fullPropOk)
                    {
                        supportsFullGpu = TestSingleHostImport(hostMemoryApi, probePtr, minAlignment, fullUsage);
                    }
                }
                finally
                {
                    NativeMemory.AlignedFree(probePtr);
                }
            }
            catch (Exception ex)
            {
                Logger.Warning?.Print(LogClass.Gpu, $"Unified host memory probe failed: {ex.Message} (adapt_unified_memory_zero_copy)");
                supportsTransfer = false;
                supportsFullGpu = false;
            }
        }

        private unsafe bool SupportsExternalHostUsage(Silk.NET.Vulkan.BufferUsageFlags usage)
        {
            PhysicalDeviceExternalBufferInfo info = new()
            {
                SType = StructureType.PhysicalDeviceExternalBufferInfo,
                Usage = usage,
                HandleType = ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
            };
            ExternalBufferProperties props = new()
            {
                SType = StructureType.ExternalBufferProperties,
            };
            Api.GetPhysicalDeviceExternalBufferProperties(_physicalDevice.PhysicalDevice, &info, &props);
            ExternalMemoryProperties mem = props.ExternalMemoryProperties;
            return mem.ExternalMemoryFeatures.HasFlag(ExternalMemoryFeatureFlags.ImportableBit) &&
                !mem.ExternalMemoryFeatures.HasFlag(ExternalMemoryFeatureFlags.DedicatedOnlyBit) &&
                mem.CompatibleHandleTypes.HasFlag(ExternalMemoryHandleTypeFlags.HostAllocationBitExt);
        }

        private unsafe bool TestSingleHostImport(ExtExternalMemoryHost hostMemoryApi, void* ptr, ulong size, Silk.NET.Vulkan.BufferUsageFlags usage)
        {
            ExternalMemoryBufferCreateInfo extInfo = new()
            {
                SType = StructureType.ExternalMemoryBufferCreateInfo,
                HandleTypes = ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
            };
            BufferCreateInfo createInfo = new()
            {
                SType = StructureType.BufferCreateInfo,
                PNext = &extInfo,
                Size = size,
                Usage = usage,
                SharingMode = SharingMode.Exclusive,
            };

            if (Api.CreateBuffer(_device, in createInfo, null, out Silk.NET.Vulkan.Buffer buffer) != Silk.NET.Vulkan.Result.Success)
            {
                return false;
            }

            DeviceMemory memory = default;
            try
            {
                Api.GetBufferMemoryRequirements(_device, buffer, out MemoryRequirements reqs);
                if (reqs.Size > size || reqs.Alignment > size || (reqs.Alignment != 0 && (reqs.Alignment & (reqs.Alignment - 1)) != 0))
                {
                    return false;
                }

                MemoryHostPointerPropertiesEXT hostProps = new()
                {
                    SType = StructureType.MemoryHostPointerPropertiesExt,
                };
                if (hostMemoryApi.GetMemoryHostPointerProperties(_device, ExternalMemoryHandleTypeFlags.HostAllocationBitExt, ptr, &hostProps) != Silk.NET.Vulkan.Result.Success)
                {
                    return false;
                }

                uint typeBits = reqs.MemoryTypeBits & hostProps.MemoryTypeBits;
                int memType = FindProbeMemoryType(typeBits, BufferManager.DefaultBufferMemoryFlags);
                if (memType < 0)
                {
                    memType = FindProbeMemoryType(typeBits, MemoryPropertyFlags.HostVisibleBit | MemoryPropertyFlags.HostCoherentBit);
                }
                if (memType < 0)
                {
                    return false;
                }

                ImportMemoryHostPointerInfoEXT importInfo = new()
                {
                    SType = StructureType.ImportMemoryHostPointerInfoExt,
                    HandleType = ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
                    PHostPointer = ptr,
                };
                MemoryAllocateInfo allocInfo = new()
                {
                    SType = StructureType.MemoryAllocateInfo,
                    PNext = &importInfo,
                    AllocationSize = size,
                    MemoryTypeIndex = (uint)memType,
                };

                if (Api.AllocateMemory(_device, in allocInfo, null, out memory) != Silk.NET.Vulkan.Result.Success)
                {
                    return false;
                }

                return Api.BindBufferMemory(_device, buffer, memory, 0) == Silk.NET.Vulkan.Result.Success;
            }
            finally
            {
                Api.DestroyBuffer(_device, buffer, null);
                if (memory.Handle != 0)
                {
                    Api.FreeMemory(_device, memory, null);
                }
            }
        }

        private int FindProbeMemoryType(uint memoryTypeBits, MemoryPropertyFlags flags)
        {
            for (int i = 0; i < _physicalDevice.PhysicalDeviceMemoryProperties.MemoryTypeCount; i++)
            {
                if ((memoryTypeBits & (1u << i)) != 0 &&
                    _physicalDevice.PhysicalDeviceMemoryProperties.MemoryTypes[i].PropertyFlags.HasFlag(flags))
                {
                    return i;
                }
            }

            return -1;
        }

        public bool PrepareHostMapping(nint address, ulong size)
        {
            return Capabilities.SupportsHostImportedMemory &&
                HostMemoryAllocator.TryImport(BufferManager.HostImportedBufferMemoryRequirements, BufferManager.DefaultBufferMemoryFlags, address, size);
        }

        public bool PrepareUnifiedBufferMapping(nint address, ulong size, Action onReleased, out long importToken, bool fullGpuUsage = true)
        {
            importToken = 0;
            if (!Capabilities.SupportsHostImportedMemory || address == 0 || size == 0)
            {
                return false;
            }

            if (fullGpuUsage && !SupportsUnifiedGpuBuffers)
            {
                return false;
            }

            MemoryRequirements reqs = fullGpuUsage
                ? BufferManager.UnifiedBufferMemoryRequirements
                : BufferManager.HostImportedBufferMemoryRequirements;
            // RewindBox (adapt_unified_memory_zero_copy): host-imported VkBuffers expose _deviceMemoryOffset directly
            // to Metal (no MTLHeap wrapper), so full-GPU buffers must honor texel/uniform/storage offset alignment
            // (>= 256 B) in addition to VkMemoryRequirements.alignment to prevent nil MTLTexture in MVKBufferView.
            ulong reqAlign = fullGpuUsage
                ? Math.Max(Math.Max(1UL, reqs.Alignment), Math.Max(Capabilities.MinResourceAlignment, 256UL))
                : Math.Max(1UL, reqs.Alignment);
            if (reqAlign > MinImportedHostPointerAlignment ||
                (reqAlign & (reqAlign - 1)) != 0 ||
                ((ulong)address & (reqAlign - 1)) != 0)
            {
                return false;
            }

            return HostMemoryAllocator.TryImport(
                reqs,
                BufferManager.DefaultBufferMemoryFlags,
                address,
                size,
                onReleased,
                out importToken);
        }

        public BufferHandle CreateUnifiedBuffer(nint pointer, int size, long importToken)
        {
            return BufferManager.CreateHostImported(this, pointer, size, fullGpuUsage: true, importToken: importToken);
        }

        public BufferHandle CreateImportedBuffer(nint pointer, int size, long importToken)
        {
            return BufferManager.CreateHostImported(this, pointer, size, fullGpuUsage: false, importToken: importToken);
        }

        public void EnsureUnifiedBufferIdle(BufferHandle buffer, int offset, int size)
        {
            BufferManager.EnsureBufferIdle(this, buffer, offset, size);
        }'''),
)


# ---------------------------------------------------------------------------
# 15. HostMemoryAllocator.cs: zero-alloc lookups, release callbacks after vkFreeMemory, transient import
# ---------------------------------------------------------------------------
HOST_MEMORY_ALLOCATOR_PAIRS = (
    ('''        private readonly struct HostMemoryAllocation
        {
            public readonly Auto<MemoryAllocation> Allocation;
            public readonly nint Pointer;
            public readonly ulong Size;

            public ulong Start => (ulong)Pointer;
            public ulong End => (ulong)Pointer + Size;

            public HostMemoryAllocation(Auto<MemoryAllocation> allocation, nint pointer, ulong size)
            {
                Allocation = allocation;
                Pointer = pointer;
                Size = size;
            }
        }''',
     '''        private readonly struct HostMemoryAllocation
        {
            public readonly Auto<MemoryAllocation> Allocation;
            public readonly nint Pointer;
            public readonly ulong Size;
            public readonly int MemoryTypeIndex;
            public readonly bool IsPinned;

            public ulong Start => (ulong)Pointer;
            public ulong End => (ulong)Pointer + Size;

            public HostMemoryAllocation(Auto<MemoryAllocation> allocation, nint pointer, ulong size, int memoryTypeIndex, bool isPinned)
            {
                Allocation = allocation;
                Pointer = pointer;
                Size = size;
                MemoryTypeIndex = memoryTypeIndex;
                IsPinned = isPinned;
            }
        }'''),
    ('''        private readonly List<HostMemoryAllocation> _allocations;
        private readonly IntervalTree<ulong, HostMemoryAllocation> _allocationTree;

        public HostMemoryAllocator(MemoryAllocator allocator, Vk api, ExtExternalMemoryHost hostMemoryApi, Device device)
        {
            _allocator = allocator;
            _api = api;
            _hostMemoryApi = hostMemoryApi;
            _device = device;

            _allocations = [];
            _allocationTree = new IntervalTree<ulong, HostMemoryAllocation>();
        }

        public unsafe bool TryImport(
            MemoryRequirements requirements,
            MemoryPropertyFlags flags,
            nint pointer,
            ulong size)
        {
            lock (_lock)
            {
                // Does a compatible allocation exist in the tree?
                HostMemoryAllocation[] allocations = new HostMemoryAllocation[10];

                ulong start = (ulong)pointer;
                ulong end = start + size;

                int count = _allocationTree.Get(start, end, ref allocations);

                // A compatible range is one that where the start and end completely cover the requested range.
                for (int i = 0; i < count; i++)
                {
                    HostMemoryAllocation existing = allocations[i];

                    if (start >= existing.Start && end <= existing.End)
                    {
                        try
                        {
                            existing.Allocation.IncrementReferenceCount();

                            return true;
                        }
                        catch (InvalidOperationException)
                        {
                            // Can throw if the allocation has been disposed.
                            // Just continue the search if this happens.
                        }
                    }
                }

                nint pageAlignedPointer = BitUtils.AlignDown(pointer, Environment.SystemPageSize);
                nint pageAlignedEnd = BitUtils.AlignUp((nint)((ulong)pointer + size), Environment.SystemPageSize);
                ulong pageAlignedSize = (ulong)(pageAlignedEnd - pageAlignedPointer);

                Result getResult = _hostMemoryApi.GetMemoryHostPointerProperties(_device, ExternalMemoryHandleTypeFlags.HostAllocationBitExt, (void*)pageAlignedPointer, out MemoryHostPointerPropertiesEXT properties);
                if (getResult < Result.Success)
                {
                    return false;
                }

                int memoryTypeIndex = _allocator.FindSuitableMemoryTypeIndex(properties.MemoryTypeBits & requirements.MemoryTypeBits, flags);
                if (memoryTypeIndex < 0)
                {
                    return false;
                }

                ImportMemoryHostPointerInfoEXT importInfo = new()
                {
                    SType = StructureType.ImportMemoryHostPointerInfoExt,
                    HandleType = ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
                    PHostPointer = (void*)pageAlignedPointer,
                };

                MemoryAllocateInfo memoryAllocateInfo = new()
                {
                    SType = StructureType.MemoryAllocateInfo,
                    AllocationSize = pageAlignedSize,
                    MemoryTypeIndex = (uint)memoryTypeIndex,
                    PNext = &importInfo,
                };

                Result result = _api.AllocateMemory(_device, in memoryAllocateInfo, null, out DeviceMemory deviceMemory);

                if (result < Result.Success)
                {
                    Logger.Debug?.PrintMsg(LogClass.Gpu, $"Host mapping import 0x{pageAlignedPointer:x16} 0x{pageAlignedSize:x8} failed.");
                    return false;
                }

                MemoryAllocation allocation = new(this, deviceMemory, pageAlignedPointer, 0, pageAlignedSize);
                Auto<MemoryAllocation> allocAuto = new(allocation);
                HostMemoryAllocation hostAlloc = new(allocAuto, pageAlignedPointer, pageAlignedSize);

                allocAuto.IncrementReferenceCount();
                allocAuto.Dispose(); // Kept alive by ref count only.

                // Register this mapping for future use.

                _allocationTree.Add(hostAlloc.Start, hostAlloc.End, hostAlloc);
                _allocations.Add(hostAlloc);
            }

            return true;
        }

        public (Auto<MemoryAllocation>, ulong) GetExistingAllocation(nint pointer, ulong size)
        {
            lock (_lock)
            {
                // Does a compatible allocation exist in the tree?
                HostMemoryAllocation[] allocations = new HostMemoryAllocation[10];

                ulong start = (ulong)pointer;
                ulong end = start + size;

                int count = _allocationTree.Get(start, end, ref allocations);

                // A compatible range is one that where the start and end completely cover the requested range.
                for (int i = 0; i < count; i++)
                {
                    HostMemoryAllocation existing = allocations[i];

                    if (start >= existing.Start && end <= existing.End)
                    {
                        return (existing.Allocation, start - existing.Start);
                    }
                }

                throw new InvalidOperationException($"No host allocation was prepared for requested range 0x{pointer:x16}:0x{size:x16}.");
            }
        }

        public void Free(DeviceMemory memory, ulong offset, ulong size)
        {
            lock (_lock)
            {
                _allocations.RemoveAll(allocation =>
                {
                    if (allocation.Allocation.GetUnsafe().Memory.Handle == memory.Handle)
                    {
                        _allocationTree.Remove(allocation.Start, allocation);
                        return true;
                    }

                    return false;
                });
            }

            _api.FreeMemory(_device, memory, ReadOnlySpan<AllocationCallbacks>.Empty);
        }''',
     '''        private readonly List<HostMemoryAllocation> _allocations;
        private readonly IntervalTree<ulong, HostMemoryAllocation> _allocationTree;
        private readonly Dictionary<ulong, Action> _releaseCallbacks;
        // RewindBox (adapt_unified_memory_zero_copy): exact prepared-import token table prevents overlapping
        // allocations from stealing each other's reference counts when CreateHostImported runs asynchronously.
        private readonly Dictionary<long, (Auto<MemoryAllocation> Allocation, ulong Offset)> _preparedImports;
        private readonly ulong _alignment;
        private HostMemoryAllocation[] _scratch;
        private long _nextImportToken;

        public HostMemoryAllocator(
            MemoryAllocator allocator,
            Vk api,
            ExtExternalMemoryHost hostMemoryApi,
            Device device,
            ulong minAlignment = 0)
        {
            _allocator = allocator;
            _api = api;
            _hostMemoryApi = hostMemoryApi;
            _device = device;
            _alignment = Math.Max((ulong)Environment.SystemPageSize, minAlignment);

            _allocations = [];
            _allocationTree = new IntervalTree<ulong, HostMemoryAllocation>();
            _releaseCallbacks = new Dictionary<ulong, Action>();
            _preparedImports = new Dictionary<long, (Auto<MemoryAllocation> Allocation, ulong Offset)>();
            _scratch = new HostMemoryAllocation[16];
        }

        public bool TryImport(
            MemoryRequirements requirements,
            MemoryPropertyFlags flags,
            nint pointer,
            ulong size)
        {
            return TryImportCore(requirements, flags, pointer, size, onReleased: null, registerPrepared: false, out _);
        }

        public bool TryImport(
            MemoryRequirements requirements,
            MemoryPropertyFlags flags,
            nint pointer,
            ulong size,
            Action onReleased,
            out long importToken)
        {
            return TryImportCore(requirements, flags, pointer, size, onReleased, registerPrepared: true, out importToken);
        }

        private unsafe bool TryImportCore(
            MemoryRequirements requirements,
            MemoryPropertyFlags flags,
            nint pointer,
            ulong size,
            Action onReleased,
            bool registerPrepared,
            out long importToken)
        {
            importToken = 0;
            if (_hostMemoryApi == null || pointer == 0 || size == 0)
            {
                return false;
            }

            Action redundantRelease = null;
            bool reused = false;

            lock (_lock)
            {
                ulong start = (ulong)pointer;
                ulong end = start + size;
                if (end < start)
                {
                    return false;
                }

                int count = _allocationTree.Get(start, end, ref _scratch);

                // A compatible range covers start..end, matches required memory type bits, and carries a pin if needed.
                for (int i = 0; i < count; i++)
                {
                    HostMemoryAllocation existing = _scratch[i];

                    if (start >= existing.Start &&
                        end <= existing.End &&
                        (onReleased == null || existing.IsPinned) &&
                        (requirements.MemoryTypeBits & (1u << existing.MemoryTypeIndex)) != 0 &&
                        existing.Allocation.TryIncrementReferenceCount())
                    {
                        if (registerPrepared)
                        {
                            importToken = ++_nextImportToken;
                            _preparedImports.Add(importToken, (existing.Allocation, start - existing.Start));
                        }

                        // Existing allocation already pins the enclosing host range until its own release.
                        reused = true;
                        redundantRelease = onReleased;
                        break;
                    }
                }

                if (!reused)
                {
                    ulong alignMask = _alignment - 1;
                    ulong alignedStart = start & ~alignMask;
                    ulong alignedEnd = (end + alignMask) & ~alignMask;
                    if (alignedEnd < end)
                    {
                        return false;
                    }

                    nint pageAlignedPointer = (nint)alignedStart;
                    ulong pageAlignedSize = alignedEnd - alignedStart;

                    Result getResult = _hostMemoryApi.GetMemoryHostPointerProperties(_device, ExternalMemoryHandleTypeFlags.HostAllocationBitExt, (void*)pageAlignedPointer, out MemoryHostPointerPropertiesEXT properties);
                    if (getResult < Result.Success)
                    {
                        return false;
                    }

                    uint typeBits = properties.MemoryTypeBits & requirements.MemoryTypeBits;
                    int memoryTypeIndex = _allocator.FindSuitableMemoryTypeIndex(typeBits, flags);
                    if (memoryTypeIndex < 0)
                    {
                        memoryTypeIndex = _allocator.FindSuitableMemoryTypeIndex(typeBits, MemoryPropertyFlags.HostVisibleBit | MemoryPropertyFlags.HostCoherentBit);
                    }
                    if (memoryTypeIndex < 0)
                    {
                        return false;
                    }

                    ImportMemoryHostPointerInfoEXT importInfo = new()
                    {
                        SType = StructureType.ImportMemoryHostPointerInfoExt,
                        HandleType = ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
                        PHostPointer = (void*)pageAlignedPointer,
                    };

                    MemoryAllocateInfo memoryAllocateInfo = new()
                    {
                        SType = StructureType.MemoryAllocateInfo,
                        AllocationSize = pageAlignedSize,
                        MemoryTypeIndex = (uint)memoryTypeIndex,
                        PNext = &importInfo,
                    };

                    Result result = _api.AllocateMemory(_device, in memoryAllocateInfo, null, out DeviceMemory deviceMemory);

                    if (result < Result.Success)
                    {
                        Logger.Debug?.PrintMsg(LogClass.Gpu, $"Host mapping import 0x{pageAlignedPointer:x16} 0x{pageAlignedSize:x8} failed ({result}).");
                        return false;
                    }

                    if (onReleased != null)
                    {
                        _releaseCallbacks[deviceMemory.Handle] = onReleased;
                    }

                    MemoryAllocation allocation = new(this, deviceMemory, pageAlignedPointer, 0, pageAlignedSize);
                    Auto<MemoryAllocation> allocAuto = new(allocation);
                    HostMemoryAllocation hostAlloc = new(allocAuto, pageAlignedPointer, pageAlignedSize, memoryTypeIndex, onReleased != null);

                    allocAuto.IncrementReferenceCount();
                    allocAuto.Dispose(); // Kept alive by ref count only.

                    _allocationTree.Add(hostAlloc.Start, hostAlloc.End, hostAlloc);
                    _allocations.Add(hostAlloc);

                    if (registerPrepared)
                    {
                        importToken = ++_nextImportToken;
                        _preparedImports.Add(importToken, (allocAuto, start - hostAlloc.Start));
                    }

                    return true;
                }
            }

            redundantRelease?.Invoke();
            return true;
        }

        public bool TryTakePreparedAllocation(long importToken, out Auto<MemoryAllocation> allocation, out ulong offset)
        {
            if (importToken != 0)
            {
                lock (_lock)
                {
                    if (_preparedImports.Remove(importToken, out (Auto<MemoryAllocation> Allocation, ulong Offset) entry))
                    {
                        allocation = entry.Allocation;
                        offset = entry.Offset;
                        return true;
                    }
                }
            }

            allocation = null;
            offset = 0;
            return false;
        }

        public void Dispose()
        {
            List<Auto<MemoryAllocation>> orphaned = null;

            lock (_lock)
            {
                if (_preparedImports.Count > 0)
                {
                    orphaned = new List<Auto<MemoryAllocation>>(_preparedImports.Count);
                    foreach ((Auto<MemoryAllocation> alloc, _) in _preparedImports.Values)
                    {
                        orphaned.Add(alloc);
                    }

                    _preparedImports.Clear();
                }
            }

            if (orphaned != null)
            {
                for (int i = 0; i < orphaned.Count; i++)
                {
                    orphaned[i].DecrementReferenceCount();
                }
            }
        }

        public unsafe bool TryCreateTransient(
            nint pageAlignedPointer,
            ulong pageAlignedSize,
            MemoryRequirements requirements,
            MemoryPropertyFlags flags,
            out Auto<MemoryAllocation> allocationAuto)
        {
            allocationAuto = null;
            if (_hostMemoryApi == null || pageAlignedPointer == 0 || pageAlignedSize == 0 ||
                ((ulong)pageAlignedPointer & (_alignment - 1)) != 0 ||
                (pageAlignedSize & (_alignment - 1)) != 0 ||
                requirements.Size > pageAlignedSize)
            {
                return false;
            }

            Result getResult = _hostMemoryApi.GetMemoryHostPointerProperties(
                _device,
                ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
                (void*)pageAlignedPointer,
                out MemoryHostPointerPropertiesEXT properties);
            if (getResult < Result.Success)
            {
                return false;
            }

            uint typeBits = properties.MemoryTypeBits & requirements.MemoryTypeBits;
            int memoryTypeIndex = _allocator.FindSuitableMemoryTypeIndex(typeBits, flags);
            if (memoryTypeIndex < 0)
            {
                memoryTypeIndex = _allocator.FindSuitableMemoryTypeIndex(typeBits, MemoryPropertyFlags.HostVisibleBit | MemoryPropertyFlags.HostCoherentBit);
            }
            if (memoryTypeIndex < 0)
            {
                return false;
            }

            ImportMemoryHostPointerInfoEXT importInfo = new()
            {
                SType = StructureType.ImportMemoryHostPointerInfoExt,
                HandleType = ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
                PHostPointer = (void*)pageAlignedPointer,
            };
            MemoryAllocateInfo allocInfo = new()
            {
                SType = StructureType.MemoryAllocateInfo,
                AllocationSize = pageAlignedSize,
                MemoryTypeIndex = (uint)memoryTypeIndex,
                PNext = &importInfo,
            };

            Result result = _api.AllocateMemory(_device, in allocInfo, null, out DeviceMemory deviceMemory);
            if (result < Result.Success)
            {
                return false;
            }

            MemoryAllocation allocation = new(this, deviceMemory, pageAlignedPointer, 0, pageAlignedSize);
            allocationAuto = new Auto<MemoryAllocation>(allocation);
            return true;
        }

        public void AttachReleaseCallback(DeviceMemory memory, Action onReleased)
        {
            if (onReleased == null || memory.Handle == 0)
            {
                return;
            }

            lock (_lock)
            {
                _releaseCallbacks[memory.Handle] = onReleased;
            }
        }

        public bool TryGetExistingAllocation(nint pointer, ulong size, out Auto<MemoryAllocation> allocation, out ulong offset)
        {
            lock (_lock)
            {
                ulong start = (ulong)pointer;
                ulong end = start + size;

                int count = _allocationTree.Get(start, end, ref _scratch);

                for (int i = 0; i < count; i++)
                {
                    HostMemoryAllocation existing = _scratch[i];

                    if (start >= existing.Start && end <= existing.End)
                    {
                        allocation = existing.Allocation;
                        offset = start - existing.Start;
                        return true;
                    }
                }
            }

            allocation = null;
            offset = 0;
            return false;
        }

        public (Auto<MemoryAllocation>, ulong) GetExistingAllocation(nint pointer, ulong size)
        {
            if (TryGetExistingAllocation(pointer, size, out Auto<MemoryAllocation> allocation, out ulong offset))
            {
                return (allocation, offset);
            }

            throw new InvalidOperationException($"No host allocation was prepared for requested range 0x{pointer:x16}:0x{size:x16}.");
        }

        public void Free(DeviceMemory memory, ulong offset, ulong size)
        {
            Action onReleased;

            lock (_lock)
            {
                _releaseCallbacks.Remove(memory.Handle, out onReleased);

                for (int i = _allocations.Count - 1; i >= 0; i--)
                {
                    if (_allocations[i].Allocation.GetUnsafe().Memory.Handle == memory.Handle)
                    {
                        _allocationTree.Remove(_allocations[i].Start, _allocations[i]);
                        _allocations.RemoveAt(i);
                        break;
                    }
                }
            }

            _api.FreeMemory(_device, memory, ReadOnlySpan<AllocationCallbacks>.Empty);
            onReleased?.Invoke();
        }'''),
)


# ---------------------------------------------------------------------------
# 16. BufferManager.cs: unified GPU buffer creation + transient upload import + tighter iOS staging + 512 KiB pools
# ---------------------------------------------------------------------------
BUFFER_MANAGER_VK_PAIRS = (
    ('''        public MemoryRequirements HostImportedBufferMemoryRequirements { get; }

        public BufferManager(VulkanRenderer gd, Device device)
        {
            _device = device;
            _buffers = new IdList<BufferHolder>();
            StagingBuffer = new StagingBuffer(gd, this);

            HostImportedBufferMemoryRequirements = GetHostImportedUsageRequirements(gd);
        }''',
     '''        public MemoryRequirements HostImportedBufferMemoryRequirements { get; }
        public MemoryRequirements UnifiedBufferMemoryRequirements { get; }

        internal static BufferUsageFlags GetFullUnifiedBufferUsage(bool supportsIndirect)
        {
            BufferUsageFlags usage = DefaultBufferUsageFlags;
            if (supportsIndirect)
            {
                usage |= BufferUsageFlags.IndirectBufferBit;
            }
            return usage;
        }

        public BufferManager(VulkanRenderer gd, Device device)
        {
            _device = device;
            _buffers = new IdList<BufferHolder>();
            // RewindBox (adapt_unified_memory_zero_copy): 8 MiB main staging ring on iOS saves 8 MiB permanent VRAM
            // now that large GPU buffers are unified zero-copy; PushData chunks and TryReserveData falls back safely.
            int mainStagingSize = OperatingSystem.IsIOS() ? 8 * 1024 * 1024 : StagingBuffer.BufferSize;
            StagingBuffer = new StagingBuffer(gd, this, mainStagingSize);

            HostImportedBufferMemoryRequirements = GetHostImportedUsageRequirements(gd, fullGpuUsage: false);
            UnifiedBufferMemoryRequirements = GetHostImportedUsageRequirements(gd, fullGpuUsage: true);
        }'''),
    ('''                // RewindBox (adapt_native_loh_image_pools_and_ram_trims): 8 MiB texture staging ring on iOS saves
                // 8 MiB permanent mapped VRAM; uploads larger than 8 MiB already fall back to a temporary buffer.
                int stagingSize = OperatingSystem.IsIOS() ? 8 * 1024 * 1024 : StagingBuffer.BufferSize;''',
     '''                // RewindBox (adapt_unified_memory_zero_copy): 2 MiB texture staging ring on iOS saves 6 MiB more
                // permanent VRAM because uploads >= 85 KB import directly zero-copy from page-aligned NativeMemory.
                int stagingSize = OperatingSystem.IsIOS() ? 2 * 1024 * 1024 : StagingBuffer.BufferSize;'''),
    ('''        public unsafe BufferHandle CreateHostImported(VulkanRenderer gd, nint pointer, int size)
        {
            BufferUsageFlags usage = HostImportedBufferUsageFlags;

            if (gd.Capabilities.SupportsIndirectParameters)
            {
                usage |= BufferUsageFlags.IndirectBufferBit;
            }

            ExternalMemoryBufferCreateInfo externalMemoryBuffer = new()
            {
                SType = StructureType.ExternalMemoryBufferCreateInfo,
                HandleTypes = ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
            };

            BufferCreateInfo bufferCreateInfo = new()
            {
                SType = StructureType.BufferCreateInfo,
                Size = (ulong)size,
                Usage = usage,
                SharingMode = SharingMode.Exclusive,
                PNext = &externalMemoryBuffer,
            };

            gd.Api.CreateBuffer(_device, in bufferCreateInfo, null, out VkBuffer buffer).ThrowOnError();

            (Auto<MemoryAllocation> allocation, ulong offset) = gd.HostMemoryAllocator.GetExistingAllocation(pointer, (ulong)size);

            gd.Api.BindBufferMemory(_device, buffer, allocation.GetUnsafe().Memory, allocation.GetUnsafe().Offset + offset);

            BufferHolder holder = new(gd, _device, buffer, allocation, size, BufferAllocationType.HostMapped, BufferAllocationType.HostMapped, (int)offset);

            BufferCount++;

            ulong handle64 = (uint)_buffers.Add(holder);

            return Unsafe.As<ulong, BufferHandle>(ref handle64);
        }''',
     '''        public unsafe BufferHandle CreateHostImported(VulkanRenderer gd, nint pointer, int size, bool fullGpuUsage = false, long importToken = 0)
        {
            Auto<MemoryAllocation> allocation;
            ulong offset;
            if (importToken != 0)
            {
                if (!gd.HostMemoryAllocator.TryTakePreparedAllocation(importToken, out allocation, out offset))
                {
                    return CreateFallbackCopiedBuffer(gd, pointer, size);
                }
            }
            else if (!gd.HostMemoryAllocator.TryGetExistingAllocation(pointer, (ulong)size, out allocation, out offset))
            {
                return CreateFallbackCopiedBuffer(gd, pointer, size);
            }

            BufferUsageFlags usage = fullGpuUsage
                ? GetFullUnifiedBufferUsage(gd.Capabilities.SupportsIndirectParameters)
                : HostImportedBufferUsageFlags | (gd.Capabilities.SupportsIndirectParameters ? BufferUsageFlags.IndirectBufferBit : 0);

            ExternalMemoryBufferCreateInfo externalMemoryBuffer = new()
            {
                SType = StructureType.ExternalMemoryBufferCreateInfo,
                HandleTypes = ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
            };

            BufferCreateInfo bufferCreateInfo = new()
            {
                SType = StructureType.BufferCreateInfo,
                Size = (ulong)size,
                Usage = usage,
                SharingMode = SharingMode.Exclusive,
                PNext = &externalMemoryBuffer,
            };

            VkBuffer buffer = default;
            if (gd.Api.CreateBuffer(_device, in bufferCreateInfo, null, out buffer) != Result.Success)
            {
                BufferHandle fallback = CreateFallbackCopiedBuffer(gd, pointer, size);
                allocation.DecrementReferenceCount();
                return fallback;
            }

            MemoryAllocation rawAlloc = allocation.GetUnsafe();
            ulong bindOffset = rawAlloc.Offset + offset;
            gd.Api.GetBufferMemoryRequirements(_device, buffer, out MemoryRequirements reqs);

            ulong requiredAlign = fullGpuUsage
                ? Math.Max(Math.Max(1UL, reqs.Alignment), Math.Max(gd.Capabilities.MinResourceAlignment, 256UL))
                : Math.Max(1UL, reqs.Alignment);

            if ((requiredAlign > 1 && (bindOffset % requiredAlign) != 0) ||
                bindOffset + reqs.Size > rawAlloc.Offset + rawAlloc.Size ||
                gd.Api.BindBufferMemory(_device, buffer, rawAlloc.Memory, bindOffset) != Result.Success)
            {
                gd.Api.DestroyBuffer(_device, buffer, null);
                BufferHandle fallback = CreateFallbackCopiedBuffer(gd, pointer, size);
                allocation.DecrementReferenceCount();
                return fallback;
            }

            BufferHolder holder = new(gd, _device, buffer, allocation, size, BufferAllocationType.HostMapped, BufferAllocationType.HostMapped, (int)offset);

            BufferCount++;

            ulong handle64 = (uint)_buffers.Add(holder);

            return Unsafe.As<ulong, BufferHandle>(ref handle64);
        }

        private unsafe BufferHandle CreateFallbackCopiedBuffer(VulkanRenderer gd, nint pointer, int size)
        {
            BufferHandle handle = CreateWithHandle(gd, size, out BufferHolder holder);
            if (holder != null && pointer != 0 && size > 0)
            {
                holder.SetDataUnchecked(0, new ReadOnlySpan<byte>((void*)pointer, size));
            }
            return handle;
        }

        public unsafe bool TryCreateTransientHostImported(
            VulkanRenderer gd,
            nint pageAlignedPtr,
            int dataSize,
            ulong alignedSize,
            Action onReleased,
            out Auto<DisposableBuffer> bufferAuto)
        {
            bufferAuto = null;

            if (!gd.Capabilities.SupportsHostImportedMemory || pageAlignedPtr == 0 || dataSize <= 0 || alignedSize < (ulong)dataSize)
            {
                return false;
            }

            ExternalMemoryBufferCreateInfo extInfo = new()
            {
                SType = StructureType.ExternalMemoryBufferCreateInfo,
                HandleTypes = ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
            };
            BufferCreateInfo createInfo = new()
            {
                SType = StructureType.BufferCreateInfo,
                PNext = &extInfo,
                Size = (ulong)dataSize,
                Usage = BufferUsageFlags.TransferSrcBit,
                SharingMode = SharingMode.Exclusive,
            };

            if (gd.Api.CreateBuffer(_device, in createInfo, null, out VkBuffer buffer) != Result.Success)
            {
                return false;
            }

            gd.Api.GetBufferMemoryRequirements(_device, buffer, out MemoryRequirements reqs);
            if (!gd.HostMemoryAllocator.TryCreateTransient(pageAlignedPtr, alignedSize, reqs, DefaultBufferMemoryFlags, out Auto<MemoryAllocation> allocAuto))
            {
                gd.Api.DestroyBuffer(_device, buffer, null);
                return false;
            }

            if (gd.Api.BindBufferMemory(_device, buffer, allocAuto.GetUnsafe().Memory, 0) != Result.Success)
            {
                gd.Api.DestroyBuffer(_device, buffer, null);
                allocAuto.Dispose();
                return false;
            }

            gd.HostMemoryAllocator.AttachReleaseCallback(allocAuto.GetUnsafe().Memory, onReleased);
            bufferAuto = new Auto<DisposableBuffer>(new DisposableBuffer(gd.Api, _device, buffer), null, allocAuto);
            allocAuto.Dispose();
            return true;
        }

        public void EnsureBufferIdle(VulkanRenderer gd, BufferHandle handle, int offset, int size)
        {
            BufferHolder holder = null;
            Auto<DisposableBuffer> pinnedBuffer = null;
            int clampedSize = 0;

            void InspectOnRenderThread()
            {
                if (!TryGetBuffer(handle, out BufferHolder found) || offset < 0 || size <= 0 || offset >= found.Size)
                {
                    return;
                }

                int clamped = Math.Min(size, found.Size - offset);
                if (!found.HasAnyCommandBufferDependency() || !found.IsRangeInUse(offset, clamped))
                {
                    return;
                }

                if (found.AreAllFencesSignaledNow())
                {
                    return;
                }

                if (found.HasRangeOnRentedCommandBuffer(offset, clamped))
                {
                    gd.FlushAllCommands();
                }

                Auto<DisposableBuffer> buf = found.GetBuffer();
                if (buf.TryIncrementReferenceCount())
                {
                    holder = found;
                    pinnedBuffer = buf;
                    clampedSize = clamped;
                }
            }

            if (gd.CommandBufferPool.OwnedByCurrentThread)
            {
                InspectOnRenderThread();
            }
            else if (gd.InterruptAction != null)
            {
                gd.InterruptAction(InspectOnRenderThread);
            }

            if (pinnedBuffer != null)
            {
                try
                {
                    holder.WaitForFences(offset, clampedSize);
                }
                finally
                {
                    pinnedBuffer.DecrementReferenceCount();
                }
            }
        }'''),
    ('''        public unsafe MemoryRequirements GetHostImportedUsageRequirements(VulkanRenderer gd)
        {
            BufferUsageFlags usage = HostImportedBufferUsageFlags;

            if (gd.Capabilities.SupportsIndirectParameters)
            {
                usage |= BufferUsageFlags.IndirectBufferBit;
            }

            BufferCreateInfo bufferCreateInfo = new()
            {
                SType = StructureType.BufferCreateInfo,
                Size = (ulong)Environment.SystemPageSize,
                Usage = usage,
                SharingMode = SharingMode.Exclusive,
            };

            gd.Api.CreateBuffer(_device, in bufferCreateInfo, null, out VkBuffer buffer).ThrowOnError();

            gd.Api.GetBufferMemoryRequirements(_device, buffer, out MemoryRequirements requirements);

            gd.Api.DestroyBuffer(_device, buffer, null);

            return requirements;
        }''',
     '''        public unsafe MemoryRequirements GetHostImportedUsageRequirements(VulkanRenderer gd, bool fullGpuUsage = false)
        {
            BufferUsageFlags usage = fullGpuUsage
                ? GetFullUnifiedBufferUsage(gd.Capabilities.SupportsIndirectParameters)
                : HostImportedBufferUsageFlags | (gd.Capabilities.SupportsIndirectParameters ? BufferUsageFlags.IndirectBufferBit : 0);

            ExternalMemoryBufferCreateInfo extInfo = new()
            {
                SType = StructureType.ExternalMemoryBufferCreateInfo,
                HandleTypes = ExternalMemoryHandleTypeFlags.HostAllocationBitExt,
            };

            BufferCreateInfo bufferCreateInfo = new()
            {
                SType = StructureType.BufferCreateInfo,
                Size = (ulong)Environment.SystemPageSize,
                Usage = usage,
                SharingMode = SharingMode.Exclusive,
                PNext = gd.Capabilities.SupportsHostImportedMemory ? &extInfo : null,
            };

            if (gd.Api.CreateBuffer(_device, in bufferCreateInfo, null, out VkBuffer buffer) != Result.Success)
            {
                bufferCreateInfo.PNext = null;
                gd.Api.CreateBuffer(_device, in bufferCreateInfo, null, out buffer).ThrowOnError();
            }

            gd.Api.GetBufferMemoryRequirements(_device, buffer, out MemoryRequirements requirements);

            gd.Api.DestroyBuffer(_device, buffer, null);

            return requirements;
        }'''),
    ('''            bool poolSmallBuffer = false;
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
            }''',
     '''            bool poolSmallBuffer = false;
            if (!sparseCompatible && OperatingSystem.IsIOS() &&
                requirements.Size <= 512 * 1024 && requirements.Alignment <= 64UL * 1024)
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
                    requirements.Size <= 512 * 1024 && requirements.Alignment <= 64UL * 1024;
            }'''),
)


# ---------------------------------------------------------------------------
# 17. BufferHolder.cs: fix imported _decrementReferenceCount + EnsureIdleForExternalCpuWrite
# ---------------------------------------------------------------------------
BUFFER_HOLDER_PAIRS = (
    ('''            _baseType = type;
            _activeType = currentType;

            _flushLock = new ReaderWriterLockSlim();
        }''',
     '''            _baseType = type;
            _activeType = currentType;

            _flushLock = new ReaderWriterLockSlim();
            _decrementReferenceCount = _buffer.DecrementReferenceCount;
        }'''),
    ('''        public void WaitForFences(int offset, int size)
        {
            long start = RenderStageTimer.Now();
            using (PD.Measure(PD.Phase.BufferReadback)) _waitable.WaitForFences(_gd.Api, _device, offset, size);
            RenderStageTimer.NoteFenceWait(_gd.CommandBufferPool?.OwnedByCurrentThread == true, write: true, start);
        }''',
     '''        public void WaitForFences(int offset, int size)
        {
            long start = RenderStageTimer.Now();
            using (PD.Measure(PD.Phase.BufferReadback)) _waitable.WaitForFences(_gd.Api, _device, offset, size);
            RenderStageTimer.NoteFenceWait(_gd.CommandBufferPool?.OwnedByCurrentThread == true, write: true, start);
        }

        // RewindBox (adapt_unified_memory_zero_copy): helpers queried on the render thread before waiting outside
        // InterruptAction for GPU fences covering a unified buffer range about to be written by the CPU.
        internal bool HasAnyCommandBufferDependency() => _buffer.HasRentedCommandBufferDependency(_gd.CommandBufferPool);
        internal bool IsRangeInUse(int offset, int size) => _waitable.IsBufferRangeInUse(offset, size, false);
        internal bool AreAllFencesSignaledNow() => _waitable.WaitForFences(_gd.Api, _device, 0UL);
        internal bool HasRangeOnRentedCommandBuffer(int offset, int size) => _gd.CommandBufferPool.HasWaitableOnRentedCommandBuffer(_waitable, offset, size);'''),
)


# ---------------------------------------------------------------------------
# 18. TextureView.cs: zero-copy texture upload from page-aligned NativeBufferManager
# ---------------------------------------------------------------------------
TEXTURE_VIEW_PAIRS = (
    ('''        /// <inheritdoc/>
        public void SetData(MemoryOwner<byte> data)
        {
            SetData(data.Span, 0, 0, Info.GetLayers(), Info.Levels, singleSlice: false);
            data.Dispose();
        }

        /// <inheritdoc/>
        public void SetData(MemoryOwner<byte> data, int layer, int level)
        {
            SetData(data.Span, layer, level, 1, 1, singleSlice: true);
            data.Dispose();
        }

        /// <inheritdoc/>
        public void SetData(MemoryOwner<byte> data, int layer, int level, Rectangle<int> region)
        {
            SetData(data.Span, layer, level, 1, 1, singleSlice: true, region);
            data.Dispose();
        }''',
     '''        /// <inheritdoc/>
        public void SetData(MemoryOwner<byte> data)
        {
            SetDataOwner(data, 0, 0, Info.GetLayers(), Info.Levels, singleSlice: false);
        }

        /// <inheritdoc/>
        public void SetData(MemoryOwner<byte> data, int layer, int level)
        {
            SetDataOwner(data, layer, level, 1, 1, singleSlice: true);
        }

        /// <inheritdoc/>
        public void SetData(MemoryOwner<byte> data, int layer, int level, Rectangle<int> region)
        {
            SetDataOwner(data, layer, level, 1, 1, singleSlice: true, region);
        }

        // RewindBox (adapt_unified_memory_zero_copy): import detached page-aligned native uploads directly via
        // VK_EXT_external_memory_host so Metal copies straight from the decoded/unswizzled buffer with 0 staging copy.
        private unsafe void SetDataOwner(MemoryOwner<byte> data, int layer, int level, int layers, int levels, bool singleSlice, Rectangle<int>? region = null)
        {
            int dataLength = data.Length;
            if (_gd.Capabilities.SupportsHostImportedMemory &&
                !NeedsD24S8Conversion() &&
                dataLength > 0 &&
                data.TryDetachPageAlignedNative(out nint nativePtr, out ulong alignedSize, out Action releaseNative))
            {
                if (_gd.BufferManager.TryCreateTransientHostImported(
                    _gd,
                    nativePtr,
                    dataLength,
                    alignedSize,
                    releaseNative,
                    out Auto<DisposableBuffer> importedBuffer))
                {
                    try
                    {
                        Auto<DisposableImage> imageAuto = GetImage();
                        bool loadInline = Storage.HasCommandBufferDependency(_gd.PipelineInternal.CurrentCommandBuffer);
                        CommandBufferScoped cbs = loadInline ? _gd.PipelineInternal.CurrentCommandBuffer : _gd.PipelineInternal.GetPreloadCommandBuffer();

                        if (loadInline)
                        {
                            _gd.PipelineInternal.EndRenderPass();
                        }

                        VkBuffer buffer = importedBuffer.Get(cbs).Value;
                        Image image = imageAuto.Get(cbs).Value;

                        if (region.HasValue)
                        {
                            CopyFromOrToBuffer(
                                cbs.CommandBuffer,
                                buffer,
                                image,
                                dataLength,
                                false,
                                layer,
                                level,
                                region.Value.X,
                                region.Value.Y,
                                region.Value.Width,
                                region.Value.Height,
                                0);
                        }
                        else
                        {
                            CopyFromOrToBuffer(cbs.CommandBuffer, buffer, image, dataLength, false, layer, level, layers, levels, singleSlice, 0);
                        }
                    }
                    finally
                    {
                        importedBuffer.Dispose();
                    }

                    return;
                }

                try
                {
                    SetData(new ReadOnlySpan<byte>((void*)nativePtr, dataLength), layer, level, layers, levels, singleSlice, region);
                }
                finally
                {
                    releaseNative?.Invoke();
                }

                return;
            }

            try
            {
                SetData(data.Span, layer, level, layers, levels, singleSlice, region);
            }
            finally
            {
                data.Dispose();
            }
        }'''),
)


# ---------------------------------------------------------------------------
# 19-21. TextureStorage.cs, MemoryAllocator.cs, MemoryAllocatorBlockList.cs: extended placement pools
# ---------------------------------------------------------------------------
TEXTURE_STORAGE_PAIRS = (
    ('''                bool poolSmallImage = false;
                bool isCompressed = info.BlockWidth > 1;
                ulong maxPoolImageSize = isCompressed ? 256UL * 1024 : 64UL * 1024;''',
     '''                // RewindBox (adapt_unified_memory_zero_copy): extend iOS placement heap pooling up to 1 MiB
                // compressed (4 MiB heaps) and 256 KiB uncompressed non-attachment textures (2 MiB heaps).
                bool poolSmallImage = false;
                bool isCompressed = info.BlockWidth > 1;
                ulong maxPoolImageSize = isCompressed ? 1024UL * 1024 : 256UL * 1024;'''),
)

MEMORY_ALLOCATOR_PAIRS = (
    ('''                // RewindBox (adapt_small_buffer_pools + adapt_native_loh_image_pools_and_ram_trims): one list per
                // memory type and pool; image pools use 2 MiB blocks so textures up to 256 KiB pack efficiently.
                int listBlockSize = pool == MemoryAllocatorBlockList.OrdinaryList
                    ? _poolBlockSize
                    : isBuffer
                        ? MemoryAllocatorBlockList.PooledBlockSize
                        : MemoryAllocatorBlockList.PooledImageBlockSize;''',
     '''                // RewindBox (adapt_unified_memory_zero_copy): size placement heap blocks by size class
                // (1/2 MiB for buffers up to 512 KiB; 2/4 MiB for images up to 1 MiB) so MoltenVK shares MTLHeaps.
                int listBlockSize = pool == MemoryAllocatorBlockList.OrdinaryList
                    ? _poolBlockSize
                    : MemoryAllocatorBlockList.BlockSizeForPool(isBuffer, pool);'''),
)

MEMORY_ALLOCATOR_BLOCK_LIST_PAIRS = (
    ('''        internal const int PooledBlockSize = 1024 * 1024;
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
        }''',
     '''        internal const int PooledBlockSize = 1024 * 1024;
        internal const int PooledLargeBufferBlockSize = 2 * 1024 * 1024;
        internal const int PooledImageBlockSize = 2 * 1024 * 1024;
        internal const int PooledLargeImageBlockSize = 4 * 1024 * 1024;

        // RewindBox (adapt_unified_memory_zero_copy): buffers cap pooled free bytes at 8 MiB and image placement
        // pools at 16 MiB; empty blocks are released immediately.
        private long MaxPooledFreeBytes => ForBuffer ? 8L * 1024 * 1024 : 16L * 1024 * 1024;
        private long _pooledFreeBytes;
        internal int Pool { get; }

        internal static int SizeClassPool(ulong size)
        {
            return size <= 4 * 1024 ? FirstSizeClassPool
                : size <= 16 * 1024 ? FirstSizeClassPool + 1
                : size <= 64 * 1024 ? FirstSizeClassPool + 2
                : size <= 128 * 1024 ? FirstSizeClassPool + 3
                : size <= 256 * 1024 ? FirstSizeClassPool + 4
                : size <= 512 * 1024 ? FirstSizeClassPool + 5
                : FirstSizeClassPool + 6;
        }

        internal static int BlockSizeForPool(bool isBuffer, int pool)
        {
            if (isBuffer)
            {
                return pool >= FirstSizeClassPool + 4 ? PooledLargeBufferBlockSize : PooledBlockSize;
            }

            return pool >= FirstSizeClassPool + 5 ? PooledLargeImageBlockSize : PooledImageBlockSize;
        }'''),
)


FILE_PAIRS = (
    (MEMORY_BLOCK, MEMORY_BLOCK_PAIRS),
    (IVIRTUAL_MEMORY, IVIRTUAL_MEMORY_PAIRS),
    (REGION_HANDLE, REGION_HANDLE_PAIRS),
    (MULTI_REGION_HANDLE, MULTI_REGION_HANDLE_PAIRS),
    (PRIVATE_ALLOCATOR, PRIVATE_ALLOCATOR_PAIRS),
    (HOST_TRACKED_MM, HOST_TRACKED_MM_PAIRS),
    (MEMORY_OWNER, MEMORY_OWNER_PAIRS),
    (IRENDERER, IRENDERER_PAIRS),
    (THREADED_RENDERER, THREADED_RENDERER_PAIRS),
    (CREATE_HOST_BUFFER_CMD, CREATE_HOST_BUFFER_CMD_PAIRS),
    (PHYSICAL_MEMORY, PHYSICAL_MEMORY_PAIRS),
    (GPU_BUFFER, GPU_BUFFER_PAIRS),
    (BUFFER_CACHE, BUFFER_CACHE_PAIRS),
    (CB_UPDATER, CB_UPDATER_PAIRS),
    (TEXTURE_GROUP, TEXTURE_GROUP_PAIRS),
    (VULKAN_INIT, VULKAN_INIT_PAIRS),
    (VULKAN_RENDERER, VULKAN_RENDERER_PAIRS),
    (HOST_MEMORY_ALLOCATOR, HOST_MEMORY_ALLOCATOR_PAIRS),
    (BUFFER_MANAGER_VK, BUFFER_MANAGER_VK_PAIRS),
    (BUFFER_HOLDER, BUFFER_HOLDER_PAIRS),
    (TEXTURE_VIEW, TEXTURE_VIEW_PAIRS),
    (TEXTURE_STORAGE, TEXTURE_STORAGE_PAIRS),
    (MEMORY_ALLOCATOR, MEMORY_ALLOCATOR_PAIRS),
    (MEMORY_ALLOCATOR_BLOCK_LIST, MEMORY_ALLOCATOR_BLOCK_LIST_PAIRS),
)


def apply(source):
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == expected, f'{rel} drifted from pinned Lot 21 bytes: {actual} != {expected}'

    for rel, pairs in FILE_PAIRS:
        path = source / rel
        for old, new in pairs:
            once(path, old, new)

    return [source / rel for rel in BASELINE]
