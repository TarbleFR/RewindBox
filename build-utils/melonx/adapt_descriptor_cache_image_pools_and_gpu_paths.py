"""Lot 16: multi-slot associative descriptor set reuse cache, small compressed non-attachment image pooling on iOS,
precise write tracking for GPU-thread semaphore/counter reports, pooled ReadOnlyRegion reads for constant-buffer
texture handles, and targeted graphics buffer dirtying after compute (Vulkan + GPU backends, every title).

Observed in IPA 898 live capture (Hogwarts Legacy, core 6e8ce0f6a, segment 2):
- draw prepare descriptors: 750-998 ms/5 s + compute descriptors: 110-160 ms/5 s (~38% of render-thread busy time),
  writing 4.0M-7.67M descriptors/5 s. adapt_descriptor_set_reuse cached only the single last-written set per
  (program, setIndex), getting 0% hits on A-B-A-B material/slice alternation within the same command buffer.
- Vulkan device memory: type 0 images 8,060 blocks / 383 MiB (all dedicated, ~48 KiB avg) -> MoltenVK 8,315 Metal
  heaps (797 MiB, +159 MiB padding overhead over Vulkan's 638 MiB).
- GPU.MainThread write 16 B at +90112 waited 139.1 ms on GPU write at +93952 (page sharing 29); 2,010-2,525 guest
  flush waits (761-1,422 ms/5 s). Semaphore/counter reports on GPU.MainThread called MemoryManager.Write (imprecise
  tracking -> Buffer.ExternalFlush -> 4 KiB PageAlign) instead of WriteTrackedResource (precise tracking ->
  Buffer.PreciseAction).
- gpuWork.bindings: 945-1,255 ms / 24-115 MiB; gpuWork.compute: 690-1,144 ms / 20-103 MiB. The three remaining
  PhysicalMemory.GetSpan(MultiRange) callers allocated new byte[size] on every fragmented constant buffer read instead
  of using the existing pooled PhysicalMemory.GetReadOnlyRegion(MultiRange).
- BufferManager.CommitComputeBindings() called Rebind(), needlessly rebinding graphics vertex buffers, index buffer,
  and native transform feedback buffers on every compute-to-graphics transition even though compute only overwrites
  uniform/storage buffer slots (and emulated TFB slots when SupportsTransformFeedback is false).

Changes:
1. ShaderCollection.cs: replace single-entry _writtenSets/_writtenData/_writtenGenerations with a per-set
   WrittenSetCache holding a flat SOH byte[] buffer (8 slots for <=1 KiB, 4 for <=2 KiB, 2 for <=4 KiB, 1 for
   <=16 KiB; max 8 KiB for <=4 KiB templates, max 16 KiB overall), a 64-bit FNV-1a hash array checked before
   SequenceEqual, O(1) generation reset (clearing set references so trimmed sets are collectable), round-robin
   eviction, and _writtenCaches = null in Dispose(bool). Public signatures of FindWrittenDescriptorSet and
   NoteWrittenDescriptorSet are unchanged.
2. TextureStorage.cs + MemoryAllocator.cs: on iOS, pool small (<=64 KiB, alignment <= SystemPageSize) compressed
   non-attachment sampled textures ((usage & (ColorAttachmentBit | DepthStencilAttachmentBit)) == 0, Samples <= 1,
   BlockWidth > 1) when vkGetImageMemoryRequirements2 reports !RequiresDedicatedAllocation and
   !PrefersDedicatedAllocation, using existing ForBuffer=false MemoryAllocatorBlockList size-class pools (1 MiB
   blocks, MaxPooledFreeBytes = 4 MiB, empty blocks freed immediately), with fail-safe dedicated fallback if
   vkBindImageMemory != Result.Success.
3. MemoryManager.cs + SemaphoreUpdater.cs + DmaClass.cs + GPFifoClass.cs: add WriteTrackedResource<T> on
   MemoryManager and use it from GPU.MainThread-only counter/semaphore write sites (WriteCounterReport,
   SemaphoreUpdater.ReleaseSemaphore, SemaphoreUpdater.ReportCounter Payload, DmaClass.ReleaseSemaphore,
   GPFifoClass.Semaphored). ResultRelay.OnResult (counter consumer thread) stays on Write(...).
4. TextureBindingsManager.cs + TextureBindingsArrayCache.cs + ShaderSpecializationState.cs: replace
   Physical.GetSpan(bounds.Range) with Physical.GetReadOnlyRegion(bounds.Range) (returning default for 0-byte
   unbound ranges), holding ref ReadOnlyRegion slots with try/finally disposal and resetting cachedSamplerBufferIndex
   when samplerBufferIndex == textureBufferIndex so no stale slot or double-dispose is possible.
5. Ryujinx.Graphics.Gpu/Memory/BufferManager.cs (joins from upstream): in CommitComputeBindings(), dirty
   _gpStorageBuffersDirty, _gpUniformBuffersDirty (and _transformFeedbackBuffersDirty when !SupportsTransformFeedback)
   instead of full Rebind(). BufferCache.NotifyBuffersModified still triggers full Rebind() on any buffer merge,
   resize, or backing migration.

Fail closed: all 11 files must match their exact Lot 15 (95eee4eda) preparation SHA-256 digests.
Rollback: drop this adapter from prepare_embedded.py, ORDER, and the contract/plan files.
"""
import hashlib

from adapt_session import once

SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
TEXTURE_STORAGE = 'src/Ryujinx.Graphics.Vulkan/TextureStorage.cs'
MEMORY_ALLOCATOR = 'src/Ryujinx.Graphics.Vulkan/MemoryAllocator.cs'
MEMORY_MANAGER = 'src/Ryujinx.Graphics.Gpu/Memory/MemoryManager.cs'
SEMAPHORE_UPDATER = 'src/Ryujinx.Graphics.Gpu/Engine/Threed/SemaphoreUpdater.cs'
DMA_CLASS = 'src/Ryujinx.Graphics.Gpu/Engine/Dma/DmaClass.cs'
GPFIFO_CLASS = 'src/Ryujinx.Graphics.Gpu/Engine/GPFifo/GPFifoClass.cs'
TEXTURE_BINDINGS = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsManager.cs'
ARRAY_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
SHADER_SPEC = 'src/Ryujinx.Graphics.Gpu/Shader/ShaderSpecializationState.cs'
BUFFER_MANAGER = 'src/Ryujinx.Graphics.Gpu/Memory/BufferManager.cs'

# The preparation of Core 95eee4eda (Lot 15): all 11 files as the previous 205 adapters leave them
# (Ryujinx.Graphics.Gpu/Memory/BufferManager.cs unchanged from upstream).
BASELINE = {
    SHADER_COLLECTION: '7ad3ced313c5ede3fbb3d4a30d3ef4af0c1e284711a554368161002635de18b7',
    TEXTURE_STORAGE: 'cf844290c337023ec443a5bfcd810cc9a7848693ba5a7dd71d524141daef75b1',
    MEMORY_ALLOCATOR: 'e047ef56b51074102ae8010a2c3219286b562279f3dae4eb07f9f9686690c82e',
    MEMORY_MANAGER: 'ae7d3fbddf20ca2ff9a6672ad4dc2f66bc17e265cd8ad26b743f7e6ffab913ef',
    SEMAPHORE_UPDATER: '6b0f30de252ddae793d717986a012ae5010fe082a73f4ec8908138df94d7820f',
    DMA_CLASS: '45f580a132cad63a06a49553c2e6d6837d7c5ad2f4b84271a66c7e73be894be0',
    GPFIFO_CLASS: 'f4497959cb87edc39dee54d18c1f18ec3f497d6566ce284c2f31eb918551f38e',
    TEXTURE_BINDINGS: '32aa174c0013ed5a472c7ba110f1f9e08d9f79ed120db71078084cf14469d2f4',
    ARRAY_CACHE: '4d3898c77bf171e11345c6b1ebd6749f416d0c8d14950fc1f5b08e2f044424b0',
    SHADER_SPEC: '21365f362b3e27fe75eb79cbc333600c035341087f9aae17083141a001666705',
    BUFFER_MANAGER: 'ff4806b498b540a78bc1fee4793d0ddeb297e0b18b560fffe2d078230ba8540a',
}

# --- 1. ShaderCollection.cs: multi-slot associative descriptor set reuse cache ---

SC_FIELDS_OLD = '''        // RewindBox (adapt_descriptor_set_reuse): per set index written through its template, the set this program wrote
        // last, the bytes written to it and its layout's set generation then (created at the first such write).
        private const int MaxWrittenDescriptorData = 16 * 1024;
        private Auto<DescriptorSetCollection>[] _writtenSets;
        private byte[][] _writtenData;
        private long[] _writtenGenerations;
'''

SC_FIELDS_NEW = '''        // RewindBox (adapt_descriptor_cache_image_pools_and_gpu_paths): per set index written through its template, a
        // small associative cache of the sets this program wrote in the current layout generation, stored in one flat
        // SOH byte buffer with a 64-bit hash filter checked before SequenceEqual.
        private const int MaxWrittenDescriptorData = 16 * 1024;
        private WrittenSetCache[] _writtenCaches;

        private sealed class WrittenSetCache
        {
            public readonly Auto<DescriptorSetCollection>[] Sets;
            public readonly ulong[] Hashes;
            public readonly byte[] Data;
            public readonly int Stride;
            public int Count;
            public int NextSlot;
            public long Generation;

            public WrittenSetCache(int capacity, int stride)
            {
                Sets = new Auto<DescriptorSetCollection>[capacity];
                Hashes = new ulong[capacity];
                Data = stride > 0 ? new byte[capacity * stride] : Array.Empty<byte>();
                Stride = stride;
            }
        }
'''

SC_METHODS_OLD = '''        public Auto<DescriptorSetCollection> FindWrittenDescriptorSet(int setIndex, ReadOnlySpan<byte> data)
        {
            long[] generations = _writtenGenerations;

            if (generations == null || generations[setIndex] != _plce.DescriptorSetGeneration || _plce.SharedWithHelper)
            {
                return null;
            }

            return data.SequenceEqual(_writtenData[setIndex]) ? _writtenSets[setIndex] : null;
        }

        /// <summary>
        /// RewindBox (adapt_descriptor_set_reuse): records the set just taken from the layout's cursor and written through
        /// the template with <paramref name="data"/>, the last one this program wrote at <paramref name="setIndex"/>.
        /// </summary>
        public void NoteWrittenDescriptorSet(int setIndex, Auto<DescriptorSetCollection> set, ReadOnlySpan<byte> data)
        {
            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                return;
            }

            if (_writtenGenerations == null)
            {
                _writtenSets = new Auto<DescriptorSetCollection>[Templates.Length];
                _writtenData = new byte[Templates.Length][];
                _writtenGenerations = new long[Templates.Length];
            }

            byte[] written = _writtenData[setIndex];

            if (written == null || written.Length != data.Length)
            {
                _writtenData[setIndex] = written = new byte[data.Length];
            }

            data.CopyTo(written);
            _writtenSets[setIndex] = set;
            _writtenGenerations[setIndex] = _plce.DescriptorSetGeneration;
        }
'''

SC_METHODS_NEW = '''        public Auto<DescriptorSetCollection> FindWrittenDescriptorSet(int setIndex, ReadOnlySpan<byte> data)
        {
            WrittenSetCache[] caches = _writtenCaches;

            if (caches == null || _plce.SharedWithHelper)
            {
                return null;
            }

            WrittenSetCache cache = caches[setIndex];

            if (cache == null || cache.Generation != _plce.DescriptorSetGeneration || cache.Count == 0 || cache.Stride != data.Length)
            {
                return null;
            }

            ulong hash = HashDescriptorData(data);
            int count = cache.Count;
            int stride = cache.Stride;
            ulong[] hashes = cache.Hashes;
            byte[] buffer = cache.Data;

            for (int i = 0; i < count; i++)
            {
                if (hashes[i] == hash && data.SequenceEqual(buffer.AsSpan(i * stride, stride)))
                {
                    return cache.Sets[i];
                }
            }

            return null;
        }

        /// <summary>
        /// RewindBox (adapt_descriptor_cache_image_pools_and_gpu_paths): records the set just taken from the layout's
        /// cursor and written through the template with <paramref name="data"/> in this set index's associative cache.
        /// </summary>
        public void NoteWrittenDescriptorSet(int setIndex, Auto<DescriptorSetCollection> set, ReadOnlySpan<byte> data)
        {
            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                return;
            }

            WrittenSetCache[] caches = _writtenCaches ??= new WrittenSetCache[Templates.Length];
            WrittenSetCache cache = caches[setIndex];

            if (cache == null || cache.Stride != data.Length)
            {
                caches[setIndex] = cache = new WrittenSetCache(WrittenSetSlotCapacity(data.Length), data.Length);
            }

            long generation = _plce.DescriptorSetGeneration;
            if (cache.Generation != generation)
            {
                cache.Generation = generation;
                cache.Count = 0;
                cache.NextSlot = 0;
                Array.Clear(cache.Sets);
            }

            int slot = cache.NextSlot;
            if (cache.Stride > 0)
            {
                data.CopyTo(cache.Data.AsSpan(slot * cache.Stride, cache.Stride));
            }

            cache.Hashes[slot] = HashDescriptorData(data);
            cache.Sets[slot] = set;
            cache.NextSlot = (slot + 1) % cache.Sets.Length;

            if (cache.Count < cache.Sets.Length)
            {
                cache.Count++;
            }
        }

        private static int WrittenSetSlotCapacity(int length)
        {
            if (length <= 0)
            {
                return 1;
            }

            if (length <= 1024)
            {
                return 8;
            }

            if (length <= 2048)
            {
                return 4;
            }

            if (length <= 4096)
            {
                return 2;
            }

            return 1;
        }

        private static ulong HashDescriptorData(ReadOnlySpan<byte> data)
        {
            ulong hash = 14695981039346656037UL ^ (ulong)(uint)data.Length;
            ReadOnlySpan<ulong> words = System.Runtime.InteropServices.MemoryMarshal.Cast<byte, ulong>(data);

            for (int i = 0; i < words.Length; i++)
            {
                hash = (hash ^ words[i]) * 1099511628211UL;
            }

            int tailStart = words.Length * sizeof(ulong);
            for (int i = tailStart; i < data.Length; i++)
            {
                hash = (hash ^ data[i]) * 1099511628211UL;
            }

            return hash;
        }
'''

SC_DISPOSE_OLD = '''                _disposed = true;

                _siblings?.Leave(this); // RewindBox (adapt_sibling_pipelines): lends nothing from here on
'''

SC_DISPOSE_NEW = '''                _disposed = true;
                _writtenCaches = null;

                _siblings?.Leave(this); // RewindBox (adapt_sibling_pipelines): lends nothing from here on
'''

# --- 2. TextureStorage.cs + MemoryAllocator.cs: small compressed non-attachment image pooling on iOS ---

TS_ALLOC_OLD = '''            if (foreignAllocation == null)
            {
                gd.Api.GetImageMemoryRequirements(device, _image, out MemoryRequirements requirements);
                MemoryAllocation allocation = gd.MemoryAllocator.AllocateDeviceMemory(requirements, DefaultImageMemoryFlags);

                if (allocation.Memory.Handle == 0UL)
                {
                    gd.Api.DestroyImage(device, _image, null);
                    throw new Exception("Image initialization failed.");
                }

                _size = requirements.Size;

                gd.Api.BindImageMemory(device, _image, allocation.Memory, allocation.Offset).ThrowOnError();

                _allocationAuto = new Auto<MemoryAllocation>(allocation);
                _imageAuto = new Auto<DisposableImage>(new DisposableImage(_gd.Api, device, _image), null, _allocationAuto);

                InitialTransition(ImageLayout.Undefined, ImageLayout.General);
            }
'''

TS_ALLOC_NEW = '''            if (foreignAllocation == null)
            {
                gd.Api.GetImageMemoryRequirements(device, _image, out MemoryRequirements requirements);

                // RewindBox (adapt_descriptor_cache_image_pools_and_gpu_paths): pool small compressed non-attachment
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
                }

                MemoryAllocation allocation = gd.MemoryAllocator.AllocateDeviceMemory(
                    requirements,
                    DefaultImageMemoryFlags,
                    isBuffer: false,
                    poolSmallBuffer: poolSmallImage);

                if (allocation.Memory.Handle == 0UL)
                {
                    gd.Api.DestroyImage(device, _image, null);
                    throw new Exception("Image initialization failed.");
                }

                _size = requirements.Size;

                Result bound = gd.Api.BindImageMemory(device, _image, allocation.Memory, allocation.Offset);
                if (poolSmallImage && bound != Result.Success)
                {
                    allocation.Dispose();
                    allocation = gd.MemoryAllocator.AllocateDeviceMemory(requirements, DefaultImageMemoryFlags);

                    if (allocation.Memory.Handle == 0UL)
                    {
                        gd.Api.DestroyImage(device, _image, null);
                        throw new Exception("Image initialization failed.");
                    }

                    bound = gd.Api.BindImageMemory(device, _image, allocation.Memory, allocation.Offset);
                    if (bound != Result.Success)
                    {
                        allocation.Dispose();
                        gd.Api.DestroyImage(device, _image, null);
                        bound.ThrowOnError();
                    }
                }
                else if (bound != Result.Success)
                {
                    allocation.Dispose();
                    gd.Api.DestroyImage(device, _image, null);
                    bound.ThrowOnError();
                }

                _allocationAuto = new Auto<MemoryAllocation>(allocation);
                _imageAuto = new Auto<DisposableImage>(new DisposableImage(_gd.Api, device, _image), null, _allocationAuto);

                InitialTransition(ImageLayout.Undefined, ImageLayout.General);
            }
'''

MA_ALLOC_OLD = '''            bool map = flags.HasFlag(MemoryPropertyFlags.HostVisibleBit);
            if (poolSmallBuffer && map && flags.HasFlag(MemoryPropertyFlags.HostCoherentBit))
            {
                try
                {
                    // RewindBox (adapt_small_buffer_pools): a temporary buffer keeps a pool of its own, whose blocks empty out
                    // together; any other small buffer joins the pool of its size class.
                    return Allocate(memoryTypeIndex, requirements.Size, requirements.Alignment, map, isBuffer,
                        temporary ? MemoryAllocatorBlockList.TemporaryPool : MemoryAllocatorBlockList.SizeClassPool(requirements.Size));
                }
                catch (VulkanException)
                {
                    // Try the ordinary allocation of the same memory type first.
                }
            }
'''

MA_ALLOC_NEW = '''            bool map = flags.HasFlag(MemoryPropertyFlags.HostVisibleBit);
            if (poolSmallBuffer &&
                ((isBuffer && map && flags.HasFlag(MemoryPropertyFlags.HostCoherentBit)) ||
                 (!isBuffer && !map && flags.HasFlag(MemoryPropertyFlags.DeviceLocalBit))))
            {
                try
                {
                    // RewindBox (adapt_small_buffer_pools + adapt_descriptor_cache_image_pools_and_gpu_paths): a
                    // temporary buffer keeps a pool of its own, whose blocks empty out together; any other small
                    // mapped buffer or small compressed non-attachment image joins the ForBuffer-separated pool of its
                    // size class.
                    return Allocate(memoryTypeIndex, requirements.Size, requirements.Alignment, map, isBuffer,
                        (isBuffer && temporary) ? MemoryAllocatorBlockList.TemporaryPool : MemoryAllocatorBlockList.SizeClassPool(requirements.Size));
                }
                catch (VulkanException)
                {
                    // Try the ordinary allocation of the same memory type first.
                }
            }
'''

# --- 3. Precise write tracking for GPU.MainThread semaphore & counter reports ---

MM_WRITE_OLD = '''        internal void WriteCounterReport<T>(DeferredCounterReport report, ulong va, T value) where T : unmanaged
        {
            lock (_pageTable)
            {
                if (report.Invalid || !IsMapped(va) || !IsMapped(va + 15) ||
                    !IsMappedOnPhysical(va) || !IsMappedOnPhysical(va + 15)) return;
                // Unmap/remap handlers invalidate the report under this same
                // page-table lock before changing any PTE.
                Write(va, value);
            }
        }

        public void Write<T>(ulong va, T value) where T : unmanaged
        {
            Write(va, MemoryMarshal.Cast<T, byte>(MemoryMarshal.CreateSpan(ref value, 1)));
        }
'''

MM_WRITE_NEW = '''        internal void WriteCounterReport<T>(DeferredCounterReport report, ulong va, T value) where T : unmanaged
        {
            lock (_pageTable)
            {
                if (report.Invalid || !IsMapped(va) || !IsMapped(va + 15) ||
                    !IsMappedOnPhysical(va) || !IsMappedOnPhysical(va + 15)) return;
                // Unmap/remap handlers invalidate the report under this same
                // page-table lock before changing any PTE.
                // RewindBox (adapt_descriptor_cache_image_pools_and_gpu_paths): GPU-thread write uses precise tracking
                // so unrelated GPU writes sharing the same 4 KiB/16 KiB guest page do not trigger ExternalFlush stalls.
                WriteTrackedResource(va, value);
            }
        }

        public void Write<T>(ulong va, T value) where T : unmanaged
        {
            Write(va, MemoryMarshal.Cast<T, byte>(MemoryMarshal.CreateSpan(ref value, 1)));
        }

        /// <summary>
        /// RewindBox (adapt_descriptor_cache_image_pools_and_gpu_paths): writes a GPU-thread scalar/struct value with
        /// precise tracking (Buffer.PreciseAction) to avoid false page-sharing GPU flushes on semaphore/counter reports.
        /// </summary>
        public void WriteTrackedResource<T>(ulong va, T value) where T : unmanaged
        {
            WriteTrackedResource(va, MemoryMarshal.Cast<T, byte>(MemoryMarshal.CreateSpan(ref value, 1)));
        }
'''

SU_RELEASE_OLD = '''        private void ReleaseSemaphore()
        {
            _channel.MemoryManager.Write(_state.State.SemaphoreAddress.Pack(), _state.State.SemaphorePayload);

            _context.AdvanceSequence();
        }
'''

SU_RELEASE_NEW = '''        private void ReleaseSemaphore()
        {
            _channel.MemoryManager.WriteTrackedResource(_state.State.SemaphoreAddress.Pack(), _state.State.SemaphorePayload);

            _context.AdvanceSequence();
        }
'''

SU_PAYLOAD_OLD = '''                case ReportCounterType.Payload:
                    // RewindBox (adapt_gpu_residual_allocations): written at once, as the handler did with no counter.
                    _channel.MemoryManager.Write(gpuVa, new CounterData
                    {
                        Counter = (ulong)_state.State.SemaphorePayload,
                        Timestamp = ticks,
                    });
                    break;
'''

SU_PAYLOAD_NEW = '''                case ReportCounterType.Payload:
                    // RewindBox (adapt_gpu_residual_allocations + adapt_descriptor_cache_image_pools_and_gpu_paths):
                    // written at once on GPU.MainThread with precise tracking to avoid page-sharing ExternalFlush stalls.
                    _channel.MemoryManager.WriteTrackedResource(gpuVa, new CounterData
                    {
                        Counter = (ulong)_state.State.SemaphorePayload,
                        Timestamp = ticks,
                    });
                    break;
'''

DMA_SEM_OLD = '''                if (type == LaunchDmaSemaphoreType.ReleaseOneWordSemaphore)
                {
                    _channel.MemoryManager.Write(address, _state.State.SetSemaphorePayload);
                }
                else /* if (type == LaunchDmaSemaphoreType.ReleaseFourWordSemaphore) */
                {
                    _channel.MemoryManager.Write(address + 8, _context.GetTimestamp());
                    _channel.MemoryManager.Write(address, (ulong)_state.State.SetSemaphorePayload);
                }
'''

DMA_SEM_NEW = '''                if (type == LaunchDmaSemaphoreType.ReleaseOneWordSemaphore)
                {
                    _channel.MemoryManager.WriteTrackedResource(address, _state.State.SetSemaphorePayload);
                }
                else /* if (type == LaunchDmaSemaphoreType.ReleaseFourWordSemaphore) */
                {
                    _channel.MemoryManager.WriteTrackedResource(address + 8, _context.GetTimestamp());
                    _channel.MemoryManager.WriteTrackedResource(address, (ulong)_state.State.SetSemaphorePayload);
                }
'''

GPFIFO_SEM_OLD = '''            if (_state.State.SemaphoredReleaseSize == SemaphoredReleaseSize.SixteenBytes)
            {
                _parent.MemoryManager.Write(address + 4, 0);
                _parent.MemoryManager.Write(address + 8, _context.GetTimestamp());
            }

            // TODO: Acquire operations (Wait), interrupts for invalid combinations.
            if (operation == SemaphoredOperation.Release)
            {
                _parent.MemoryManager.Write(address, value);
            }
            else if (operation == SemaphoredOperation.Reduction)
            {
                bool signed = _state.State.SemaphoredFormat == SemaphoredFormat.Signed;

                int mem = _parent.MemoryManager.Read<int>(address);

                switch (_state.State.SemaphoredReduction)
                {
                    case SemaphoredReduction.Min:
                        value = signed ? Math.Min(mem, value) : (int)Math.Min((uint)mem, (uint)value);
                        break;
                    case SemaphoredReduction.Max:
                        value = signed ? Math.Max(mem, value) : (int)Math.Max((uint)mem, (uint)value);
                        break;
                    case SemaphoredReduction.Xor:
                        value ^= mem;
                        break;
                    case SemaphoredReduction.And:
                        value &= mem;
                        break;
                    case SemaphoredReduction.Or:
                        value |= mem;
                        break;
                    case SemaphoredReduction.Add:
                        value += mem;
                        break;
                    case SemaphoredReduction.Inc:
                        value = (uint)mem < (uint)value ? mem + 1 : 0;
                        break;
                    case SemaphoredReduction.Dec:
                        value = (uint)mem > 0 && (uint)mem <= (uint)value ? mem - 1 : value;
                        break;
                }

                _parent.MemoryManager.Write(address, value);
            }
'''

GPFIFO_SEM_NEW = '''            if (_state.State.SemaphoredReleaseSize == SemaphoredReleaseSize.SixteenBytes)
            {
                _parent.MemoryManager.WriteTrackedResource(address + 4, 0);
                _parent.MemoryManager.WriteTrackedResource(address + 8, _context.GetTimestamp());
            }

            // TODO: Acquire operations (Wait), interrupts for invalid combinations.
            if (operation == SemaphoredOperation.Release)
            {
                _parent.MemoryManager.WriteTrackedResource(address, value);
            }
            else if (operation == SemaphoredOperation.Reduction)
            {
                bool signed = _state.State.SemaphoredFormat == SemaphoredFormat.Signed;

                int mem = _parent.MemoryManager.Read<int>(address);

                switch (_state.State.SemaphoredReduction)
                {
                    case SemaphoredReduction.Min:
                        value = signed ? Math.Min(mem, value) : (int)Math.Min((uint)mem, (uint)value);
                        break;
                    case SemaphoredReduction.Max:
                        value = signed ? Math.Max(mem, value) : (int)Math.Max((uint)mem, (uint)value);
                        break;
                    case SemaphoredReduction.Xor:
                        value ^= mem;
                        break;
                    case SemaphoredReduction.And:
                        value &= mem;
                        break;
                    case SemaphoredReduction.Or:
                        value |= mem;
                        break;
                    case SemaphoredReduction.Add:
                        value += mem;
                        break;
                    case SemaphoredReduction.Inc:
                        value = (uint)mem < (uint)value ? mem + 1 : 0;
                        break;
                    case SemaphoredReduction.Dec:
                        value = (uint)mem > 0 && (uint)mem <= (uint)value ? mem - 1 : value;
                        break;
                }

                _parent.MemoryManager.WriteTrackedResource(address, value);
            }
'''

# --- 4. Pooled ReadOnlyRegion reads for constant-buffer texture handles ---

TBM_UPDATE_OLD = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void UpdateCachedBuffer(
            int stageIndex,
            scoped ref int cachedTextureBufferIndex,
            scoped ref int cachedSamplerBufferIndex,
            scoped ref ReadOnlySpan<int> cachedTextureBuffer,
            scoped ref ReadOnlySpan<int> cachedSamplerBuffer,
            int textureBufferIndex,
            int samplerBufferIndex)
        {
            if (textureBufferIndex != cachedTextureBufferIndex)
            {
                ref BufferBounds bounds = ref _channel.BufferManager.GetUniformBufferBounds(_isCompute, stageIndex, textureBufferIndex);

                cachedTextureBuffer = MemoryMarshal.Cast<byte, int>(_channel.MemoryManager.Physical.GetSpan(bounds.Range));
                cachedTextureBufferIndex = textureBufferIndex;

                if (samplerBufferIndex == textureBufferIndex)
                {
                    cachedSamplerBuffer = cachedTextureBuffer;
                    cachedSamplerBufferIndex = samplerBufferIndex;
                }
            }

            if (samplerBufferIndex != cachedSamplerBufferIndex)
            {
                ref BufferBounds bounds = ref _channel.BufferManager.GetUniformBufferBounds(_isCompute, stageIndex, samplerBufferIndex);

                cachedSamplerBuffer = MemoryMarshal.Cast<byte, int>(_channel.MemoryManager.Physical.GetSpan(bounds.Range));
                cachedSamplerBufferIndex = samplerBufferIndex;
            }
        }
'''

TBM_UPDATE_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void UpdateCachedBuffer(
            int stageIndex,
            scoped ref int cachedTextureBufferIndex,
            scoped ref int cachedSamplerBufferIndex,
            scoped ref ReadOnlyRegion cachedTextureRegion,
            scoped ref ReadOnlyRegion cachedSamplerRegion,
            int textureBufferIndex,
            int samplerBufferIndex)
        {
            if (textureBufferIndex != cachedTextureBufferIndex)
            {
                cachedTextureRegion.Dispose();
                cachedTextureRegion = default;
                cachedTextureBufferIndex = -1;

                ref BufferBounds bounds = ref _channel.BufferManager.GetUniformBufferBounds(_isCompute, stageIndex, textureBufferIndex);

                cachedTextureRegion = bounds.Range.GetSize() == 0
                    ? default(ReadOnlyRegion)
                    : _channel.MemoryManager.Physical.GetReadOnlyRegion(bounds.Range);
                cachedTextureBufferIndex = textureBufferIndex;
            }

            if (samplerBufferIndex == textureBufferIndex)
            {
                if (cachedSamplerBufferIndex != -1)
                {
                    cachedSamplerRegion.Dispose();
                    cachedSamplerRegion = default;
                    cachedSamplerBufferIndex = -1;
                }
            }
            else if (samplerBufferIndex != cachedSamplerBufferIndex)
            {
                cachedSamplerRegion.Dispose();
                cachedSamplerRegion = default;
                cachedSamplerBufferIndex = -1;

                ref BufferBounds bounds = ref _channel.BufferManager.GetUniformBufferBounds(_isCompute, stageIndex, samplerBufferIndex);

                cachedSamplerRegion = bounds.Range.GetSize() == 0
                    ? default(ReadOnlyRegion)
                    : _channel.MemoryManager.Physical.GetReadOnlyRegion(bounds.Range);
                cachedSamplerBufferIndex = samplerBufferIndex;
            }
        }
'''

TBM_TEX_START_OLD = '''            int cachedTextureBufferIndex = -1;
            int cachedSamplerBufferIndex = -1;
            ReadOnlySpan<int> cachedTextureBuffer = Span<int>.Empty;
            ReadOnlySpan<int> cachedSamplerBuffer = Span<int>.Empty;

            for (int index = 0; index < textureCount; index++)
            {
                TextureBindingInfo bindingInfo = _textureBindings[stageIndex][index];
                TextureUsageFlags usageFlags = bindingInfo.Flags;

                if (bindingInfo.ArrayLength > 1)
                {
                    _bindingsArrayCache.UpdateTextureArray(texturePool, samplerPool, stage, stageIndex, _textureBufferIndex, _samplerIndex, bindingInfo);

                    continue;
                }

                (int textureBufferIndex, int samplerBufferIndex) = TextureHandle.UnpackSlots(bindingInfo.CbufSlot, _textureBufferIndex);

                UpdateCachedBuffer(stageIndex, ref cachedTextureBufferIndex, ref cachedSamplerBufferIndex, ref cachedTextureBuffer, ref cachedSamplerBuffer, textureBufferIndex, samplerBufferIndex);

                int packedId = TextureHandle.ReadPackedId(bindingInfo.Handle, cachedTextureBuffer, cachedSamplerBuffer);
'''

TBM_TEX_START_NEW = '''            int cachedTextureBufferIndex = -1;
            int cachedSamplerBufferIndex = -1;
            ReadOnlyRegion cachedTextureRegion = default;
            ReadOnlyRegion cachedSamplerRegion = default;

            try
            {
            for (int index = 0; index < textureCount; index++)
            {
                TextureBindingInfo bindingInfo = _textureBindings[stageIndex][index];
                TextureUsageFlags usageFlags = bindingInfo.Flags;

                if (bindingInfo.ArrayLength > 1)
                {
                    _bindingsArrayCache.UpdateTextureArray(texturePool, samplerPool, stage, stageIndex, _textureBufferIndex, _samplerIndex, bindingInfo);

                    continue;
                }

                (int textureBufferIndex, int samplerBufferIndex) = TextureHandle.UnpackSlots(bindingInfo.CbufSlot, _textureBufferIndex);

                UpdateCachedBuffer(stageIndex, ref cachedTextureBufferIndex, ref cachedSamplerBufferIndex, ref cachedTextureRegion, ref cachedSamplerRegion, textureBufferIndex, samplerBufferIndex);

                ReadOnlySpan<int> cachedTextureBuffer = MemoryMarshal.Cast<byte, int>(cachedTextureRegion.Span);
                ReadOnlySpan<int> cachedSamplerBuffer = samplerBufferIndex == textureBufferIndex
                    ? cachedTextureBuffer
                    : MemoryMarshal.Cast<byte, int>(cachedSamplerRegion.Span);

                int packedId = TextureHandle.ReadPackedId(bindingInfo.Handle, cachedTextureBuffer, cachedSamplerBuffer);
'''

TBM_TEX_END_OLD = '''                    state.CachedTexture = texture;
                    state.CachedSampler = sampler;
                    state.InvalidatedSequence = texture?.InvalidatedSequence ?? 0;
                }
            }

            return specStateMatches;
        }
'''

TBM_TEX_END_NEW = '''                    state.CachedTexture = texture;
                    state.CachedSampler = sampler;
                    state.InvalidatedSequence = texture?.InvalidatedSequence ?? 0;
                }
            }
            }
            finally
            {
                cachedTextureRegion.Dispose();
                cachedSamplerRegion.Dispose();
            }

            return specStateMatches;
        }
'''

TBM_IMG_START_OLD = '''            int cachedTextureBufferIndex = -1;
            int cachedSamplerBufferIndex = -1;
            ReadOnlySpan<int> cachedTextureBuffer = Span<int>.Empty;
            ReadOnlySpan<int> cachedSamplerBuffer = Span<int>.Empty;

            bool specStateMatches = true;

            for (int index = 0; index < imageCount; index++)
            {
                TextureBindingInfo bindingInfo = _imageBindings[stageIndex][index];
                TextureUsageFlags usageFlags = bindingInfo.Flags;

                if (bindingInfo.ArrayLength > 1)
                {
                    _bindingsArrayCache.UpdateImageArray(pool, stage, stageIndex, _textureBufferIndex, bindingInfo);

                    continue;
                }

                int scaleIndex = baseScaleIndex + index;

                (int textureBufferIndex, int samplerBufferIndex) = TextureHandle.UnpackSlots(bindingInfo.CbufSlot, _textureBufferIndex);

                UpdateCachedBuffer(stageIndex, ref cachedTextureBufferIndex, ref cachedSamplerBufferIndex, ref cachedTextureBuffer, ref cachedSamplerBuffer, textureBufferIndex, samplerBufferIndex);

                int packedId = TextureHandle.ReadPackedId(bindingInfo.Handle, cachedTextureBuffer, cachedSamplerBuffer);
'''

TBM_IMG_START_NEW = '''            int cachedTextureBufferIndex = -1;
            int cachedSamplerBufferIndex = -1;
            ReadOnlyRegion cachedTextureRegion = default;
            ReadOnlyRegion cachedSamplerRegion = default;

            bool specStateMatches = true;

            try
            {
            for (int index = 0; index < imageCount; index++)
            {
                TextureBindingInfo bindingInfo = _imageBindings[stageIndex][index];
                TextureUsageFlags usageFlags = bindingInfo.Flags;

                if (bindingInfo.ArrayLength > 1)
                {
                    _bindingsArrayCache.UpdateImageArray(pool, stage, stageIndex, _textureBufferIndex, bindingInfo);

                    continue;
                }

                int scaleIndex = baseScaleIndex + index;

                (int textureBufferIndex, int samplerBufferIndex) = TextureHandle.UnpackSlots(bindingInfo.CbufSlot, _textureBufferIndex);

                UpdateCachedBuffer(stageIndex, ref cachedTextureBufferIndex, ref cachedSamplerBufferIndex, ref cachedTextureRegion, ref cachedSamplerRegion, textureBufferIndex, samplerBufferIndex);

                ReadOnlySpan<int> cachedTextureBuffer = MemoryMarshal.Cast<byte, int>(cachedTextureRegion.Span);
                ReadOnlySpan<int> cachedSamplerBuffer = samplerBufferIndex == textureBufferIndex
                    ? cachedTextureBuffer
                    : MemoryMarshal.Cast<byte, int>(cachedSamplerRegion.Span);

                int packedId = TextureHandle.ReadPackedId(bindingInfo.Handle, cachedTextureBuffer, cachedSamplerBuffer);
'''

TBM_IMG_END_OLD = '''                    state.CachedTexture = texture;
                    state.InvalidatedSequence = texture?.InvalidatedSequence ?? 0;
                }
            }

            return specStateMatches;
        }
'''

TBM_IMG_END_NEW = '''                    state.CachedTexture = texture;
                    state.InvalidatedSequence = texture?.InvalidatedSequence ?? 0;
                }
            }
            }
            finally
            {
                cachedTextureRegion.Dispose();
                cachedSamplerRegion.Dispose();
            }

            return specStateMatches;
        }
'''

AC_START_OLD = '''            ReadOnlySpan<int> cachedTextureBuffer;
            ReadOnlySpan<int> cachedSamplerBuffer;

            if (!poolsModified && !isNewEntry && entry.ValidateTextures())
            {
                if (entry.MatchesSequenceNumber(_context.SequenceNumber))
                {
                    entry.SynchronizeMemory(isStore, resScaleUnsupported);

                    if (isImage)
                    {
                        SetImageArray(stage, bindingInfo, entry.ImageArray);
                    }
                    else
                    {
                        SetTextureArray(stage, bindingInfo, entry.TextureArray);
                    }

                    return;
                }

                cachedTextureBuffer = MemoryMarshal.Cast<byte, int>(_channel.MemoryManager.Physical.GetSpan(textureBufferBounds.Range));

                if (separateSamplerBuffer)
                {
                    cachedSamplerBuffer = MemoryMarshal.Cast<byte, int>(_channel.MemoryManager.Physical.GetSpan(samplerBufferBounds.Range));
                }
                else
                {
                    cachedSamplerBuffer = cachedTextureBuffer;
                }

                (_, int samplerWordOffset, _) = TextureHandle.UnpackOffsets(bindingInfo.Handle);

                if (entry.MatchesBufferData(cachedTextureBuffer, cachedSamplerBuffer, separateSamplerBuffer, samplerWordOffset))
                {
                    entry.SynchronizeMemory(isStore, resScaleUnsupported);

                    if (isImage)
                    {
                        SetImageArray(stage, bindingInfo, entry.ImageArray);
                    }
                    else
                    {
                        SetTextureArray(stage, bindingInfo, entry.TextureArray);
                    }

                    return;
                }
            }
            else
            {
                cachedTextureBuffer = MemoryMarshal.Cast<byte, int>(_channel.MemoryManager.Physical.GetSpan(textureBufferBounds.Range));

                if (separateSamplerBuffer)
                {
                    cachedSamplerBuffer = MemoryMarshal.Cast<byte, int>(_channel.MemoryManager.Physical.GetSpan(samplerBufferBounds.Range));
                }
                else
                {
                    cachedSamplerBuffer = cachedTextureBuffer;
                }
            }
'''

AC_START_NEW = '''            ReadOnlyRegion cachedTextureRegion = default;
            ReadOnlyRegion cachedSamplerRegion = default;

            try
            {
            ReadOnlySpan<int> cachedTextureBuffer;
            ReadOnlySpan<int> cachedSamplerBuffer;

            if (!poolsModified && !isNewEntry && entry.ValidateTextures())
            {
                if (entry.MatchesSequenceNumber(_context.SequenceNumber))
                {
                    entry.SynchronizeMemory(isStore, resScaleUnsupported);

                    if (isImage)
                    {
                        SetImageArray(stage, bindingInfo, entry.ImageArray);
                    }
                    else
                    {
                        SetTextureArray(stage, bindingInfo, entry.TextureArray);
                    }

                    return;
                }

                cachedTextureRegion = textureBufferBounds.Range.GetSize() == 0
                    ? default(ReadOnlyRegion)
                    : _channel.MemoryManager.Physical.GetReadOnlyRegion(textureBufferBounds.Range);
                cachedTextureBuffer = MemoryMarshal.Cast<byte, int>(cachedTextureRegion.Span);

                if (separateSamplerBuffer)
                {
                    cachedSamplerRegion = samplerBufferBounds.Range.GetSize() == 0
                        ? default(ReadOnlyRegion)
                        : _channel.MemoryManager.Physical.GetReadOnlyRegion(samplerBufferBounds.Range);
                    cachedSamplerBuffer = MemoryMarshal.Cast<byte, int>(cachedSamplerRegion.Span);
                }
                else
                {
                    cachedSamplerBuffer = cachedTextureBuffer;
                }

                (_, int samplerWordOffset, _) = TextureHandle.UnpackOffsets(bindingInfo.Handle);

                if (entry.MatchesBufferData(cachedTextureBuffer, cachedSamplerBuffer, separateSamplerBuffer, samplerWordOffset))
                {
                    entry.SynchronizeMemory(isStore, resScaleUnsupported);

                    if (isImage)
                    {
                        SetImageArray(stage, bindingInfo, entry.ImageArray);
                    }
                    else
                    {
                        SetTextureArray(stage, bindingInfo, entry.TextureArray);
                    }

                    return;
                }
            }
            else
            {
                cachedTextureRegion = textureBufferBounds.Range.GetSize() == 0
                    ? default(ReadOnlyRegion)
                    : _channel.MemoryManager.Physical.GetReadOnlyRegion(textureBufferBounds.Range);
                cachedTextureBuffer = MemoryMarshal.Cast<byte, int>(cachedTextureRegion.Span);

                if (separateSamplerBuffer)
                {
                    cachedSamplerRegion = samplerBufferBounds.Range.GetSize() == 0
                        ? default(ReadOnlyRegion)
                        : _channel.MemoryManager.Physical.GetReadOnlyRegion(samplerBufferBounds.Range);
                    cachedSamplerBuffer = MemoryMarshal.Cast<byte, int>(cachedSamplerRegion.Span);
                }
                else
                {
                    cachedSamplerBuffer = cachedTextureBuffer;
                }
            }
'''

AC_END_OLD = '''                if (isImage)
                {
                    entry.ImageArray.SetImages(0, textures);

                    SetImageArray(stage, bindingInfo, entry.ImageArray);
                }
                else
                {
                    entry.TextureArray.SetSamplers(0, samplers);
                    entry.TextureArray.SetTextures(0, textures);

                    SetTextureArray(stage, bindingInfo, entry.TextureArray);
                }
            }
            finally
            {
                // Direct backends have consumed these; threaded backends own a private copy.
                ReturnRebuildScratch(_textureBindingScratch, _largeTextureBindingScratch, textures, ref _nextTextureBindingScratch);
                ReturnRebuildScratch(_samplerBindingScratch, _largeSamplerBindingScratch, samplers, ref _nextSamplerBindingScratch);
            }
        }
'''

AC_END_NEW = '''                if (isImage)
                {
                    entry.ImageArray.SetImages(0, textures);

                    SetImageArray(stage, bindingInfo, entry.ImageArray);
                }
                else
                {
                    entry.TextureArray.SetSamplers(0, samplers);
                    entry.TextureArray.SetTextures(0, textures);

                    SetTextureArray(stage, bindingInfo, entry.TextureArray);
                }
            }
            finally
            {
                // Direct backends have consumed these; threaded backends own a private copy.
                ReturnRebuildScratch(_textureBindingScratch, _largeTextureBindingScratch, textures, ref _nextTextureBindingScratch);
                ReturnRebuildScratch(_samplerBindingScratch, _largeSamplerBindingScratch, samplers, ref _nextSamplerBindingScratch);
            }
            }
            finally
            {
                cachedTextureRegion.Dispose();
                cachedSamplerRegion.Dispose();
            }
        }
'''

SPEC_UPDATE_OLD = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private static void UpdateCachedBuffer(
            GpuChannel channel,
            bool isCompute,
            scoped ref int cachedTextureBufferIndex,
            scoped ref int cachedSamplerBufferIndex,
            scoped ref ReadOnlySpan<int> cachedTextureBuffer,
            scoped ref ReadOnlySpan<int> cachedSamplerBuffer,
            scoped ref int cachedStageIndex,
            int textureBufferIndex,
            int samplerBufferIndex,
            int stageIndex)
        {
            bool stageChange = stageIndex != cachedStageIndex;

            if (stageChange || textureBufferIndex != cachedTextureBufferIndex)
            {
                ref BufferBounds bounds = ref channel.BufferManager.GetUniformBufferBounds(isCompute, stageIndex, textureBufferIndex);

                cachedTextureBuffer = MemoryMarshal.Cast<byte, int>(channel.MemoryManager.Physical.GetSpan(bounds.Range));
                cachedTextureBufferIndex = textureBufferIndex;

                if (samplerBufferIndex == textureBufferIndex)
                {
                    cachedSamplerBuffer = cachedTextureBuffer;
                    cachedSamplerBufferIndex = samplerBufferIndex;
                }
            }

            if (stageChange || samplerBufferIndex != cachedSamplerBufferIndex)
            {
                ref BufferBounds bounds = ref channel.BufferManager.GetUniformBufferBounds(isCompute, stageIndex, samplerBufferIndex);

                cachedSamplerBuffer = MemoryMarshal.Cast<byte, int>(channel.MemoryManager.Physical.GetSpan(bounds.Range));
                cachedSamplerBufferIndex = samplerBufferIndex;
            }

            cachedStageIndex = stageIndex;
        }
'''

SPEC_UPDATE_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private static void UpdateCachedBuffer(
            GpuChannel channel,
            bool isCompute,
            scoped ref int cachedTextureBufferIndex,
            scoped ref int cachedSamplerBufferIndex,
            scoped ref ReadOnlyRegion cachedTextureRegion,
            scoped ref ReadOnlyRegion cachedSamplerRegion,
            scoped ref int cachedStageIndex,
            int textureBufferIndex,
            int samplerBufferIndex,
            int stageIndex)
        {
            bool stageChange = stageIndex != cachedStageIndex;

            if (stageChange || textureBufferIndex != cachedTextureBufferIndex)
            {
                cachedTextureRegion.Dispose();
                cachedTextureRegion = default;
                cachedTextureBufferIndex = -1;

                ref BufferBounds bounds = ref channel.BufferManager.GetUniformBufferBounds(isCompute, stageIndex, textureBufferIndex);

                cachedTextureRegion = bounds.Range.GetSize() == 0
                    ? default(ReadOnlyRegion)
                    : channel.MemoryManager.Physical.GetReadOnlyRegion(bounds.Range);
                cachedTextureBufferIndex = textureBufferIndex;
            }

            if (samplerBufferIndex == textureBufferIndex)
            {
                if (cachedSamplerBufferIndex != -1)
                {
                    cachedSamplerRegion.Dispose();
                    cachedSamplerRegion = default;
                    cachedSamplerBufferIndex = -1;
                }
            }
            else if (stageChange || samplerBufferIndex != cachedSamplerBufferIndex)
            {
                cachedSamplerRegion.Dispose();
                cachedSamplerRegion = default;
                cachedSamplerBufferIndex = -1;

                ref BufferBounds bounds = ref channel.BufferManager.GetUniformBufferBounds(isCompute, stageIndex, samplerBufferIndex);

                cachedSamplerRegion = bounds.Range.GetSize() == 0
                    ? default(ReadOnlyRegion)
                    : channel.MemoryManager.Physical.GetReadOnlyRegion(bounds.Range);
                cachedSamplerBufferIndex = samplerBufferIndex;
            }

            cachedStageIndex = stageIndex;
        }
'''

SPEC_MATCHES_OLD = '''                int cachedTextureBufferIndex = -1;
                int cachedSamplerBufferIndex = -1;
                int cachedStageIndex = -1;
                ReadOnlySpan<int> cachedTextureBuffer = Span<int>.Empty;
                ReadOnlySpan<int> cachedSamplerBuffer = Span<int>.Empty;

                foreach (KeyValuePair<TextureKey, Box<TextureSpecializationState>> kv in _allTextures)
                {
                    TextureKey textureKey = kv.Key;

                    (int textureBufferIndex, int samplerBufferIndex) = TextureHandle.UnpackSlots(textureKey.CbufSlot, poolState.TextureBufferIndex);

                    UpdateCachedBuffer(channel,
                        isCompute,
                        ref cachedTextureBufferIndex,
                        ref cachedSamplerBufferIndex,
                        ref cachedTextureBuffer,
                        ref cachedSamplerBuffer,
                        ref cachedStageIndex,
                        textureBufferIndex,
                        samplerBufferIndex,
                        textureKey.StageIndex);

                    int packedId = TextureHandle.ReadPackedId(textureKey.Handle, cachedTextureBuffer, cachedSamplerBuffer);
                    int textureId = TextureHandle.UnpackTextureId(packedId);

                    if (pool.IsValidId(textureId))
                    {
                        ref readonly Image.TextureDescriptor descriptor = ref pool.GetDescriptorRef(textureId);

                        if (!MatchesTexture(kv.Value, descriptor))
                        {
                            return false;
                        }
                    }
                }
'''

SPEC_MATCHES_NEW = '''                int cachedTextureBufferIndex = -1;
                int cachedSamplerBufferIndex = -1;
                int cachedStageIndex = -1;
                ReadOnlyRegion cachedTextureRegion = default;
                ReadOnlyRegion cachedSamplerRegion = default;

                try
                {
                    foreach (KeyValuePair<TextureKey, Box<TextureSpecializationState>> kv in _allTextures)
                    {
                        TextureKey textureKey = kv.Key;

                        (int textureBufferIndex, int samplerBufferIndex) = TextureHandle.UnpackSlots(textureKey.CbufSlot, poolState.TextureBufferIndex);

                        UpdateCachedBuffer(channel,
                            isCompute,
                            ref cachedTextureBufferIndex,
                            ref cachedSamplerBufferIndex,
                            ref cachedTextureRegion,
                            ref cachedSamplerRegion,
                            ref cachedStageIndex,
                            textureBufferIndex,
                            samplerBufferIndex,
                            textureKey.StageIndex);

                        ReadOnlySpan<int> cachedTextureBuffer = MemoryMarshal.Cast<byte, int>(cachedTextureRegion.Span);
                        ReadOnlySpan<int> cachedSamplerBuffer = samplerBufferIndex == textureBufferIndex
                            ? cachedTextureBuffer
                            : MemoryMarshal.Cast<byte, int>(cachedSamplerRegion.Span);

                        int packedId = TextureHandle.ReadPackedId(textureKey.Handle, cachedTextureBuffer, cachedSamplerBuffer);
                        int textureId = TextureHandle.UnpackTextureId(packedId);

                        if (pool.IsValidId(textureId))
                        {
                            ref readonly Image.TextureDescriptor descriptor = ref pool.GetDescriptorRef(textureId);

                            if (!MatchesTexture(kv.Value, descriptor))
                            {
                                return false;
                            }
                        }
                    }
                }
                finally
                {
                    cachedTextureRegion.Dispose();
                    cachedSamplerRegion.Dispose();
                }
'''

# --- 5. Gpu/Memory/BufferManager.cs: targeted graphics buffer dirtying after compute ---

BM_COMPUTE_OLD = '''            // Force rebind after doing compute work.
            Rebind();
'''

BM_COMPUTE_NEW = '''            // RewindBox (adapt_descriptor_cache_image_pools_and_gpu_paths): compute only overwrites uniform and
            // storage buffer slots (and emulated transform feedback slots when native transform feedback is
            // unsupported); graphics vertex and index buffer bindings remain intact on the host pipeline.
            _gpStorageBuffersDirty = true;
            _gpUniformBuffersDirty = true;

            if (!_context.Capabilities.SupportsTransformFeedback)
            {
                _transformFeedbackBuffersDirty = true;
            }
'''

PAIRS = (
    (SHADER_COLLECTION, SC_FIELDS_OLD, SC_FIELDS_NEW),
    (SHADER_COLLECTION, SC_METHODS_OLD, SC_METHODS_NEW),
    (SHADER_COLLECTION, SC_DISPOSE_OLD, SC_DISPOSE_NEW),
    (TEXTURE_STORAGE, TS_ALLOC_OLD, TS_ALLOC_NEW),
    (MEMORY_ALLOCATOR, MA_ALLOC_OLD, MA_ALLOC_NEW),
    (MEMORY_MANAGER, MM_WRITE_OLD, MM_WRITE_NEW),
    (SEMAPHORE_UPDATER, SU_RELEASE_OLD, SU_RELEASE_NEW),
    (SEMAPHORE_UPDATER, SU_PAYLOAD_OLD, SU_PAYLOAD_NEW),
    (DMA_CLASS, DMA_SEM_OLD, DMA_SEM_NEW),
    (GPFIFO_CLASS, GPFIFO_SEM_OLD, GPFIFO_SEM_NEW),
    (TEXTURE_BINDINGS, TBM_UPDATE_OLD, TBM_UPDATE_NEW),
    (TEXTURE_BINDINGS, TBM_TEX_START_OLD, TBM_TEX_START_NEW),
    (TEXTURE_BINDINGS, TBM_TEX_END_OLD, TBM_TEX_END_NEW),
    (TEXTURE_BINDINGS, TBM_IMG_START_OLD, TBM_IMG_START_NEW),
    (TEXTURE_BINDINGS, TBM_IMG_END_OLD, TBM_IMG_END_NEW),
    (ARRAY_CACHE, AC_START_OLD, AC_START_NEW),
    (ARRAY_CACHE, AC_END_OLD, AC_END_NEW),
    (SHADER_SPEC, SPEC_UPDATE_OLD, SPEC_UPDATE_NEW),
    (SHADER_SPEC, SPEC_MATCHES_OLD, SPEC_MATCHES_NEW),
    (BUFFER_MANAGER, BM_COMPUTE_OLD, BM_COMPUTE_NEW),
)

TOUCHED = (
    SHADER_COLLECTION,
    TEXTURE_STORAGE,
    MEMORY_ALLOCATOR,
    MEMORY_MANAGER,
    SEMAPHORE_UPDATER,
    DMA_CLASS,
    GPFIFO_CLASS,
    TEXTURE_BINDINGS,
    ARRAY_CACHE,
    SHADER_SPEC,
    BUFFER_MANAGER,
)


def apply(source):
    digests = list(BASELINE.items())  # empty when the adapter control reverses this adapter
    for name, expected in digests:
        assert hashlib.sha256((source / name).read_bytes()).hexdigest() == expected, name
    for name, old, new in PAIRS:
        once(source / name, old, new)
    return [source / name for name in TOUCHED]
