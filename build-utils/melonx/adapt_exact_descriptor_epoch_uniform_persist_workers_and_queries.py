"""Lot 38 (Axes D, C, B & E): Exact-handle 4096-entry block-indexed DescriptorResourceEpoch (D11),
non-mirrored Set 0 Uniform persistence + expanded PersistentSetSlotCapacity (D12), universal guarded
second compile worker + 2-thread Normal Vulkan shader-module queue + 64-slot validation window (C10/C11),
CounterQueue 384 initial pool + 32-query batch growth + accurate unreset scan (D13), and load-scoped
ArrayPool<byte> for Vulkan disk-cache hostCode (B10).

Driven by physical Segment 10 capture of IPA 905 / Lot 37 on Hogwarts Legacy (0100f7e00c70e000),
PID 10957 (243 s, thermal nominal 100% of session, 0 crashes, 0 visual defects):
- Descriptor updates consumed 839-1,058.9 ms per 5 s (~33% of all Render thread CPU), writing up to
  174,224 descriptor sets / 6.29M descriptors per 5 s (123.6k Set 0 Uniform, 13.6k Set 1 Storage,
  66.9k Set 2 Texture, 3.5k Set 3 Image):
  * DescriptorResourceEpoch had RingSize=256 while TextureRelease fired 3,515-5,616 times / 5 s
    (800-1,100/s), wrapping the ring 3-4x/s, and its 64-bit bloom mask collided ~99.99% on 12-40
    texture UE4 materials -> persistent Sets 1/2/3 suffered near-total false invalidation.
  * Set 0 (Uniform) represented >60% of all descriptor writes because it stayed on the per-CB ring
    wiped every ~6.5 ms submission.
- MoltenVK compiled 1,367 lazy MTLLibraries (avg 247.91 ms, max 5,064.25 ms, 338.9 s total CPU)
  behind a single BelowNormal thread because AdaptiveCompileWorker was disabled by default and
  title-gated, leaving >1,000 libraries uncompiled on 3D entry -> 28.2 s sequential freeze (C462)
  on 54 non-skippable offscreen draws while thermal remained 100% nominal.
- Boot ProgramCheckLink caused 1,526 synchronous GPU->Render InvokeCommand waits (1,356.7 ms)
  because _shaderQueue (pure CPU SPIR-V vkCreateShaderModule copy) ran on 1 BelowNormal thread
  behind a 32-slot ProgramQueue/validation window (impacts Hogwarts & SSBU boot).
- ReportCounter still split active render passes 93-370 times / 5 s (C464: 370) because
  QueryPoolInitialSize=256 exhausted under ~68 queries/frame x 4-5 in-flight frames, GetQueryObject
  grew 1-by-1, and ResetFutureCounters(cmd, count) decremented remaining on already-reset front
  queries before reaching newly returned unreset queries at the back of the FIFO queue.
- Boot LOH buffers returned to ArrayPool<byte>.Shared survived firstFrame compaction (memLoad 70.7%
  < 90%) for ~80 s until Gen2 #185 crossed 90% MemoryPressure.High, then evicted in a non-compacting
  background Gen2 leaving permanent LOH holes.

Changes (10 already-tracked files, zero new upstream files, zero title hardcoding):
1. Auto.cs (D11):
   - Upgrade DescriptorResourceEpoch to RingSize=4096 (64 blocks x 64 entries) storing exact
     destroyed ulong handles alongside 64-entry block OR-masks. On any bucket collision, perform
     SIMD-vectorized exact handle verification against slotData (zero false negatives, ~0% false
     positives; empty slotData fails safe to bucket mask).
2. ShaderCollection.cs & DescriptorSetUpdater.cs (D11 + D12):
   - Pass slotData to DescriptorResourceEpoch.IsUnchanged and check Valid + Hash before walking the
     epoch ring (always validating before hit so handle reuse is caught).
   - Enable cross-CB PersistentSetCache for non-mirrored Set 0 (Uniform, isBuffer=true) and skip
     persistent caching when any Uniform/Storage binding uses a transient staging mirror so stable
     persistent slots are never evicted by staging offsets.
   - Expand PersistentSetSlotCapacity to match WrittenSetSlotCapacity (<=512:32 .. <=8192:2, else 1;
     bounded <= 16 KiB SOH per cache and trimmed by TrimDescriptorSets).
3. Library.cs, BackgroundCompilationScheduler.cs, ProgramQueue.cs, ParallelDiskCacheLoader.cs (C10/C11):
   - Enable AdaptiveCompileWorker universally (retaining its Serious thermal, 1 GiB/1.5 GiB memory
     headroom, 8/2 backlog, and demand-yield guards; both background pipeline workers stay BelowNormal
     on E-cores so P-cores remain dedicated to Guest/Render/GPU).
   - Give _shaderQueue Math.Clamp(Environment.ProcessorCount / 2, 1, 2) Normal-priority workers
     (2 on 6-core Apple Silicon) and raise ProgramQueue.MaxConcurrentCompilations & Vulkan
     _backendParallelCompileThreads 32 -> 64 (_vulkanMinInFlightValidation 8 -> 16).
4. BufferedQuery.cs & CounterQueue.cs (D13):
   - Return bool from BufferedQuery.PoolReset (true iff CmdResetQueryPool emitted); CounterQueue
     raises QueryPoolInitialSize 256 -> 384, batch-grows by 32 when empty, and only decrements
     remaining on actual resets while accurately clearing _unresetPoolCount.
5. DiskCacheHostStorage.cs & ParallelDiskCacheLoader.cs (B10):
   - Replace ArrayPool<byte>.Shared for boot Vulkan hostCode with a load-scoped ArrayPool<byte>
     (max 2 MiB, max 6 arrays/bucket) owned by ParallelDiskCacheLoader and dropped to null in
     LoadShaders()'s finally block (6 s before firstFrame compaction).
"""
import hashlib
from pathlib import Path
from adapt_session import once

AUTO = 'src/Ryujinx.Graphics.Vulkan/Auto.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DESCRIPTOR_UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
SCHEDULER = 'src/Ryujinx.Graphics.Vulkan/BackgroundCompilationScheduler.cs'
LIBRARY = 'src/Ryujinx.Library/Library.cs'
PROGRAM_QUEUE = 'src/Ryujinx.Graphics.GAL/Multithreading/Resources/ProgramQueue.cs'
BUFFERED_QUERY = 'src/Ryujinx.Graphics.Vulkan/Queries/BufferedQuery.cs'
COUNTER_QUEUE = 'src/Ryujinx.Graphics.Vulkan/Queries/CounterQueue.cs'
HOST_STORAGE = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/DiskCacheHostStorage.cs'
DISK_LOADER = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs'

BASELINE = {
    AUTO: 'aea589ed34d7fccaa7966bf65764d361fd2cc771622558ceda2b16ca9f7f0e44',
    SHADER_COLLECTION: 'd99315d93404d4c8fa307f72041bed267bd1a9dde3edaaa419876f08cc5006cb',
    DESCRIPTOR_UPDATER: '87fd734d004cfca732e8b20031555e8427c9cb5bee4f642bff9c407c39e92868',
    SCHEDULER: '28d8c4c274f2b0d2b6632567d31d53101e601ec5f4868c9e23ef5eb65feb6818',
    LIBRARY: '51d6f7d235c8ae0d9e86897e5590d14a3b18be76ff3310415a25455061fa93ac',
    PROGRAM_QUEUE: '485cfdeb50cb403e4b474b6f4b953fed20c188fb513b9cb38353f28a0840906f',
    BUFFERED_QUERY: '76ddd8f6efb9b7598d77bc8d8a9cf1f8152219462d247c244ef841cfe38e4c24',
    COUNTER_QUEUE: '4a2c9a13fd1df6df94d78aba46cb39ac055929a5726ad7c4f9caebba3b44bd91',
    HOST_STORAGE: '9f9f1671277d7f665825a4fac4efcb8bb168efab4c2442bf3c94d404fdf62d5f',
    DISK_LOADER: 'd2005edaf7e475aae61b5e44eb81cea7ec8c5cda31db954bc8058736e6497246',
}


def apply(source: Path) -> list:
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == expected, f'{rel}: expected {expected}, got {actual}'

    # 1. Auto.cs (D11: 4096-entry block-indexed exact-handle DescriptorResourceEpoch)
    auto_file = source / AUTO
    once(
        auto_file,
        """    // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): 64-bucket handle-hashed seqlock
    // ring invalidated before underlying Vulkan handles are destroyed. Unrelated TextureRelease/BufferDispose
    // calls only invalidate persistent descriptor cache slots whose 64-bit handle mask collides with the freed
    // handle, eliminating global per-frame persistent descriptor wipes with zero locks on the hot read path.
    internal static class DescriptorResourceEpoch
    {
        private const int RingSize = 256;
        private const int RingMask = RingSize - 1;

        private sealed class Ring
        {
            public readonly Lock WriteLock = new();
            public long Epoch = 1;
            public readonly long[] EntryEpochs = new long[RingSize];
            public readonly ulong[] EntryMasks = new ulong[RingSize];
        }

        private static readonly Ring _imageRing = new();
        private static readonly Ring _bufferRing = new();

        internal static long CurrentImageEpoch
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => Volatile.Read(ref _imageRing.Epoch);
        }

        internal static long CurrentBufferEpoch
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => Volatile.Read(ref _bufferRing.Epoch);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        internal static ulong BucketBit(ulong handle)
        {
            if (handle == 0)
            {
                return 0;
            }

            ulong mixed = (handle >> 4) ^ (handle >> 12) ^ (handle >> 22);
            return 1UL << ((int)mixed & 63);
        }

        internal static void NoteImageDestroyed(ulong handle) => NoteDestroyed(_imageRing, handle);
        internal static void NoteBufferDestroyed(ulong handle) => NoteDestroyed(_bufferRing, handle);

        private static void NoteDestroyed(Ring ring, ulong handle)
        {
            ulong bit = handle != 0 ? BucketBit(handle) : ulong.MaxValue;
            lock (ring.WriteLock)
            {
                long next = ring.Epoch + 1;
                int idx = (int)next & RingMask;
                Volatile.Write(ref ring.EntryEpochs[idx], 0);
                Thread.MemoryBarrier();
                Volatile.Write(ref ring.EntryMasks[idx], bit);
                Volatile.Write(ref ring.EntryEpochs[idx], next);
                Volatile.Write(ref ring.Epoch, next);
            }
        }

        internal static bool IsUnchanged(bool isBuffer, long slotEpoch, ulong slotMask, long currentEpoch)
        {
            if (slotEpoch == currentEpoch)
            {
                return true;
            }

            long delta = currentEpoch - slotEpoch;
            if ((ulong)delta > RingSize)
            {
                return false;
            }

            Ring ring = isBuffer ? _bufferRing : _imageRing;

            for (long seq = slotEpoch + 1; seq <= currentEpoch; seq++)
            {
                int idx = (int)seq & RingMask;
                long e1 = Volatile.Read(ref ring.EntryEpochs[idx]);
                if (e1 != seq)
                {
                    return false;
                }

                ulong m = Volatile.Read(ref ring.EntryMasks[idx]);
                Thread.MemoryBarrier();
                long e2 = Volatile.Read(ref ring.EntryEpochs[idx]);
                if (e2 != seq || (m & slotMask) != 0)
                {
                    return false;
                }
            }

            return true;
        }
    }""",
        """    // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): 4096-entry (64x64)
    // block-indexed lock-free exact-handle seqlock ring invalidated before Vulkan handles are destroyed.
    // Eliminates both ring wraparound (~1,000 TextureReleases/s -> ~4-5 s window) and 64-bit bloom false
    // positives via SIMD-vectorized exact handle lookup in slotData with zero false negatives.
    internal static class DescriptorResourceEpoch
    {
        private const int RingSize = 4096;
        private const int RingMask = RingSize - 1;
        private const int BlockShift = 6;
        private const int BlockSize = 1 << BlockShift;
        private const int BlockMask = BlockSize - 1;
        private const int BlockCount = RingSize >> BlockShift;

        private sealed class Ring
        {
            public readonly Lock WriteLock = new();
            public long Epoch = 1;
            public readonly long[] EntryEpochs = new long[RingSize];
            public readonly ulong[] EntryHandles = new ulong[RingSize];
            public readonly ulong[] EntryMasks = new ulong[RingSize];
            public readonly long[] BlockEpochs = new long[BlockCount];
            public readonly ulong[] BlockMasks = new ulong[BlockCount];
        }

        private static readonly Ring _imageRing = new();
        private static readonly Ring _bufferRing = new();

        internal static long CurrentImageEpoch
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => Volatile.Read(ref _imageRing.Epoch);
        }

        internal static long CurrentBufferEpoch
        {
            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            get => Volatile.Read(ref _bufferRing.Epoch);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        internal static ulong BucketBit(ulong handle)
        {
            if (handle == 0)
            {
                return 0;
            }

            ulong mixed = (handle >> 4) ^ (handle >> 12) ^ (handle >> 22);
            return 1UL << ((int)mixed & 63);
        }

        internal static void NoteImageDestroyed(ulong handle) => NoteDestroyed(_imageRing, handle);
        internal static void NoteBufferDestroyed(ulong handle) => NoteDestroyed(_bufferRing, handle);

        private static void NoteDestroyed(Ring ring, ulong handle)
        {
            ulong bit = handle != 0 ? BucketBit(handle) : ulong.MaxValue;
            lock (ring.WriteLock)
            {
                long next = ring.Epoch + 1;
                int idx = (int)next & RingMask;
                int block = idx >> BlockShift;
                int inBlock = idx & BlockMask;

                if (inBlock == 0)
                {
                    Volatile.Write(ref ring.BlockEpochs[block], 0);
                    Thread.MemoryBarrier();
                }

                Volatile.Write(ref ring.EntryEpochs[idx], 0);
                Thread.MemoryBarrier();
                Volatile.Write(ref ring.EntryHandles[idx], handle);
                Volatile.Write(ref ring.EntryMasks[idx], bit);
                Volatile.Write(ref ring.EntryEpochs[idx], next);

                if (inBlock == BlockMask)
                {
                    int blockStart = block << BlockShift;
                    ulong blockMask = 0;
                    for (int i = 0; i < BlockSize; i++)
                    {
                        blockMask |= ring.EntryMasks[blockStart + i];
                    }

                    Volatile.Write(ref ring.BlockMasks[block], blockMask);
                    Thread.MemoryBarrier();
                    Volatile.Write(ref ring.BlockEpochs[block], next);
                }

                Volatile.Write(ref ring.Epoch, next);
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private static bool ContainsHandle(ReadOnlySpan<byte> slotData, ulong handle)
        {
            if (slotData.IsEmpty)
            {
                return true;
            }

            return System.Runtime.InteropServices.MemoryMarshal.Cast<byte, ulong>(slotData).IndexOf(handle) >= 0;
        }

        internal static bool IsUnchanged(bool isBuffer, long slotEpoch, ulong slotMask, ReadOnlySpan<byte> slotData, long currentEpoch)
        {
            if (slotEpoch == currentEpoch)
            {
                return true;
            }

            long delta = currentEpoch - slotEpoch;
            if ((ulong)delta > RingSize)
            {
                return false;
            }

            Ring ring = isBuffer ? _bufferRing : _imageRing;

            for (long seq = slotEpoch + 1; seq <= currentEpoch;)
            {
                int idx = (int)seq & RingMask;

                if ((idx & BlockMask) == 0 && seq + BlockMask <= currentEpoch)
                {
                    int block = idx >> BlockShift;
                    long blockEnd = seq + BlockMask;
                    long be1 = Volatile.Read(ref ring.BlockEpochs[block]);
                    if (be1 == blockEnd)
                    {
                        ulong bm = Volatile.Read(ref ring.BlockMasks[block]);
                        Thread.MemoryBarrier();
                        long be2 = Volatile.Read(ref ring.BlockEpochs[block]);
                        if (be2 == blockEnd && (bm & slotMask) == 0)
                        {
                            seq += BlockSize;
                            continue;
                        }
                    }
                }

                long e1 = Volatile.Read(ref ring.EntryEpochs[idx]);
                if (e1 != seq)
                {
                    return false;
                }

                ulong m = Volatile.Read(ref ring.EntryMasks[idx]);
                ulong h = (m & slotMask) != 0 ? Volatile.Read(ref ring.EntryHandles[idx]) : 0;
                Thread.MemoryBarrier();
                long e2 = Volatile.Read(ref ring.EntryEpochs[idx]);
                if (e2 != seq)
                {
                    return false;
                }

                if ((m & slotMask) != 0 && (h == 0 || ContainsHandle(slotData, h)))
                {
                    return false;
                }

                seq++;
            }

            return true;
        }
    }""",
    )

    # 2. ShaderCollection.cs (D11 + D12: exact handle check, Set 0 buffer epoch, larger persistent slot capacity)
    sc_file = source / SHADER_COLLECTION
    once(
        sc_file,
        """        private static bool IsPersistentSlotValid(PersistentSetCache cache, int idx, bool isBuffer, long currentEpoch)
        {
            if (cache.Valid[idx] == 0 || cache.Sets[idx] == null)
            {
                return false;
            }

            long slotEpoch = cache.SlotEpochs[idx];
            if (slotEpoch == currentEpoch)
            {
                return true;
            }

            if (DescriptorResourceEpoch.IsUnchanged(isBuffer, slotEpoch, cache.SlotBucketMasks[idx], currentEpoch))
            {
                cache.SlotEpochs[idx] = currentEpoch;
                return true;
            }

            cache.Valid[idx] = 0;
            return false;
        }""",
        """        private static bool IsPersistentSlotValid(PersistentSetCache cache, int idx, bool isBuffer, long currentEpoch)
        {
            if (cache.Valid[idx] == 0 || cache.Sets[idx] == null)
            {
                return false;
            }

            long slotEpoch = cache.SlotEpochs[idx];
            if (slotEpoch == currentEpoch)
            {
                return true;
            }

            if (DescriptorResourceEpoch.IsUnchanged(
                isBuffer,
                slotEpoch,
                cache.SlotBucketMasks[idx],
                cache.Data.AsSpan(idx * cache.Stride, cache.Stride),
                currentEpoch))
            {
                cache.SlotEpochs[idx] = currentEpoch;
                return true;
            }

            cache.Valid[idx] = 0;
            return false;
        }""",
    )
    once(
        sc_file,
        """            bool isBuffer = setIndex == PipelineBase.StorageSetIndex;""",
        """            bool isBuffer = setIndex is PipelineBase.UniformSetIndex or PipelineBase.StorageSetIndex;""",
    )
    once(
        sc_file,
        """            if (sets.Length == 1)
            {
                Auto<DescriptorSetCollection> single = sets[0];
                if (IsPersistentSlotValid(cache, 0, isBuffer, epoch) && hashes[0] == hash &&
                    data.SequenceEqual(buffer.AsSpan(0, stride)))
                {
                    cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                    hit = true;
                    return single;
                }""",
        """            if (sets.Length == 1)
            {
                Auto<DescriptorSetCollection> single = sets[0];
                if (valid[0] != 0 && hashes[0] == hash &&
                    IsPersistentSlotValid(cache, 0, isBuffer, epoch) &&
                    data.SequenceEqual(buffer.AsSpan(0, stride)))
                {
                    cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                    hit = true;
                    return single;
                }""",
    )
    once(
        sc_file,
        """            Auto<DescriptorSetCollection> way0 = sets[baseSlot];
            if (IsPersistentSlotValid(cache, baseSlot, isBuffer, epoch) && hashes[baseSlot] == hash &&
                data.SequenceEqual(buffer.AsSpan(baseSlot * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way0;
            }

            Auto<DescriptorSetCollection> way1 = sets[baseSlot + 1];
            if (IsPersistentSlotValid(cache, baseSlot + 1, isBuffer, epoch) && hashes[baseSlot + 1] == hash &&
                data.SequenceEqual(buffer.AsSpan((baseSlot + 1) * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way1;
            }""",
        """            Auto<DescriptorSetCollection> way0 = sets[baseSlot];
            if (valid[baseSlot] != 0 && hashes[baseSlot] == hash &&
                IsPersistentSlotValid(cache, baseSlot, isBuffer, epoch) &&
                data.SequenceEqual(buffer.AsSpan(baseSlot * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way0;
            }

            Auto<DescriptorSetCollection> way1 = sets[baseSlot + 1];
            if (valid[baseSlot + 1] != 0 && hashes[baseSlot + 1] == hash &&
                IsPersistentSlotValid(cache, baseSlot + 1, isBuffer, epoch) &&
                data.SequenceEqual(buffer.AsSpan((baseSlot + 1) * stride, stride)))
            {
                cache.LastUseEpoch = DescriptorSetTrimPolicy.Epoch;
                hit = true;
                return way1;
            }""",
    )
    once(
        sc_file,
        """        private static int PersistentSetSlotCapacity(int length)
        {
            if (length <= 512)
            {
                return 16;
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
        }""",
        """        private static int PersistentSetSlotCapacity(int length)
        {
            if (length <= 512)
            {
                return 32;
            }

            if (length <= 1024)
            {
                return 16;
            }

            if (length <= 2048)
            {
                return 8;
            }

            if (length <= 4096)
            {
                return 4;
            }

            if (length <= 8192)
            {
                return 2;
            }

            return 1;
        }""",
    )

    # 3. DescriptorSetUpdater.cs (D12: enable non-mirrored Set 0 Uniform persistent caching, guard mirrored Storage)
    dsu_file = source / DESCRIPTOR_UPDATER
    once(
        dsu_file,
        """            long descriptorsWritten = 0;
            ulong bucketMask = 0;

            foreach (ResourceBindingSegment segment in bindingSegments)
            {
                int binding = segment.Binding;
                int count = segment.Count;
                descriptorsWritten += count;

                if (setIndex == PipelineBase.UniformSetIndex)
                {
                    for (int i = 0; i < count; i++)
                    {
                        int index = binding + i;

                        if (_uniformSet.Set(index))
                        {
                            ref BufferRef buffer = ref _uniformBufferRefs[index];

                            bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, dummyBuffer, true);

                            _uniformMirrored.Set(index, mirrored);
                        }
                    }

                    ReadOnlySpan<DescriptorBufferInfo> uniformBuffers = _uniformBuffers;

                    tu.Push(uniformBuffers.Slice(binding, count));
                }
                else if (setIndex == PipelineBase.StorageSetIndex)
                {
                    for (int i = 0; i < count; i++)
                    {
                        int index = binding + i;

                        ref BufferRef buffer = ref _storageBufferRefs[index];

                        if (_storageSet.Set(index))
                        {
                            ref var info = ref _storageBuffers[index];

                            bool mirrored = UpdateBuffer(cbs,
                                ref info,
                                ref _storageBufferRefs[index],
                                dummyBuffer,
                                !buffer.Write && info.Range <= StorageBufferMaxMirrorable);

                            _storageMirrored.Set(index, mirrored);
                        }
                    }

                    ReadOnlySpan<DescriptorBufferInfo> storageBuffers = _storageBuffers.AsSpan(binding, count);

                    for (int i = 0; i < storageBuffers.Length; i++)
                    {
                        bucketMask |= DescriptorResourceEpoch.BucketBit(storageBuffers[i].Buffer.Handle);
                    }

                    tu.Push(storageBuffers);
                }""",
        """            long descriptorsWritten = 0;
            ulong bucketMask = 0;
            bool allowPersistent = true;

            foreach (ResourceBindingSegment segment in bindingSegments)
            {
                int binding = segment.Binding;
                int count = segment.Count;
                descriptorsWritten += count;

                if (setIndex == PipelineBase.UniformSetIndex)
                {
                    for (int i = 0; i < count; i++)
                    {
                        int index = binding + i;

                        if (_uniformSet.Set(index))
                        {
                            ref BufferRef buffer = ref _uniformBufferRefs[index];

                            bool mirrored = UpdateBuffer(cbs, ref _uniformBuffers[index], ref buffer, dummyBuffer, true);

                            _uniformMirrored.Set(index, mirrored);
                        }

                        if (_uniformMirrored.IsSet(index))
                        {
                            allowPersistent = false;
                        }
                    }

                    ReadOnlySpan<DescriptorBufferInfo> uniformBuffers = _uniformBuffers.AsSpan(binding, count);

                    if (allowPersistent)
                    {
                        for (int i = 0; i < uniformBuffers.Length; i++)
                        {
                            bucketMask |= DescriptorResourceEpoch.BucketBit(uniformBuffers[i].Buffer.Handle);
                        }
                    }

                    tu.Push(uniformBuffers);
                }
                else if (setIndex == PipelineBase.StorageSetIndex)
                {
                    for (int i = 0; i < count; i++)
                    {
                        int index = binding + i;

                        ref BufferRef buffer = ref _storageBufferRefs[index];

                        if (_storageSet.Set(index))
                        {
                            ref var info = ref _storageBuffers[index];

                            bool mirrored = UpdateBuffer(cbs,
                                ref info,
                                ref _storageBufferRefs[index],
                                dummyBuffer,
                                !buffer.Write && info.Range <= StorageBufferMaxMirrorable);

                            _storageMirrored.Set(index, mirrored);
                        }

                        if (_storageMirrored.IsSet(index))
                        {
                            allowPersistent = false;
                        }
                    }

                    ReadOnlySpan<DescriptorBufferInfo> storageBuffers = _storageBuffers.AsSpan(binding, count);

                    if (allowPersistent)
                    {
                        for (int i = 0; i < storageBuffers.Length; i++)
                        {
                            bucketMask |= DescriptorResourceEpoch.BucketBit(storageBuffers[i].Buffer.Handle);
                        }
                    }

                    tu.Push(storageBuffers);
                }""",
    )
    once(
        dsu_file,
        """            // RewindBox (adapt_descriptor_persistence_aligned_vb_and_sync_pacing): Sets 1 (Storage), 2 (Texture),
            // and 3 (Image) use bounded cross-CB persistent descriptor sets validated by DescriptorResourceEpoch,
            // eliminating redundant vkUpdateDescriptorSetWithTemplate writes across CB boundaries. Set 0 (Uniform)
            // and in-flight overflow stay on the per-CB ring.
            DescriptorSet[] sets;

            if (setIndex is PipelineBase.StorageSetIndex or PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex)""",
        """            // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): Sets 0 (non-mirrored
            // Uniform), 1 (non-mirrored Storage), 2 (Texture), and 3 (Image) use bounded cross-CB persistent
            // descriptor sets validated by exact-handle DescriptorResourceEpoch. Mirrored staging offsets and
            // in-flight overflow stay on the per-CB ring so transient offsets never evict stable persistent sets.
            DescriptorSet[] sets;

            if (allowPersistent &&
                setIndex is PipelineBase.UniformSetIndex or PipelineBase.StorageSetIndex or PipelineBase.TextureSetIndex or PipelineBase.ImageSetIndex)""",
    )

    # 4. Library.cs (C10: universally enable guarded AdaptiveCompileWorker on all titles)
    lib_file = source / LIBRARY
    once(
        lib_file,
        """            // RewindBox (adapt_adaptive_compile_worker): the experimental second pipeline compile worker ("secondCompileWorker",
            // off by default), admitted by the thermal state, the memory headroom and the queue's load.
            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.Enabled = EmbeddedGraphics.SecondCompileWorker && hogwarts;""",
        """            // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): enable the guarded
            // second background pipeline compile worker universally (all titles; keeps Serious thermal, 1 GiB/1.5 GiB
            // memory headroom, 8/2 backlog, and demand-yield guards; pairs with concurrent MainCache).
            Ryujinx.Graphics.Vulkan.AdaptiveCompileWorker.Enabled = true;""",
    )

    # 5. BackgroundCompilationScheduler.cs (C11: 2 Normal-priority workers for CPU-only SPIR-V _shaderQueue)
    sched_file = source / SCHEDULER
    once(
        sched_file,
        """        public BackgroundCompilationScheduler(PipelineCacheManager pipelineCacheManager)
        {
            _pipelineCacheManager = pipelineCacheManager;
            _shaderQueue = new("Shader", GetBackgroundCompileThreadCount());
            // RewindBox (adapt_adaptive_compile_worker): as many background workers as the cache manager has worker caches
            // for (its demand thread has the last one); the one beyond the default count is the adaptive worker.
            int pipelineWorkers = pipelineCacheManager.WorkerCacheCount - 1;
            _pipelineQueue = new("Pipeline", pipelineWorkers, adaptive: pipelineWorkers > GetBackgroundCompileThreadCount(), thermalThrottleSpeculative: true);
        }""",
        """        public BackgroundCompilationScheduler(PipelineCacheManager pipelineCacheManager)
        {
            _pipelineCacheManager = pipelineCacheManager;
            // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): vkCreateShaderModule only
            // copies SPIR-V on CPU (zero Metal compile); 2 Normal-priority workers eliminate the 1-thread BelowNormal
            // bottleneck behind boot ProgramCheckLink sync waits while _pipelineQueue keeps BelowNormal on E-cores.
            _shaderQueue = new("Shader", Math.Clamp(Environment.ProcessorCount / 2, 1, 2), priority: ThreadPriority.Normal);
            // RewindBox (adapt_adaptive_compile_worker): as many background workers as the cache manager has worker caches
            // for (its demand thread has the last one); the one beyond the default count is the adaptive worker.
            int pipelineWorkers = pipelineCacheManager.WorkerCacheCount - 1;
            _pipelineQueue = new("Pipeline", pipelineWorkers, adaptive: pipelineWorkers > GetBackgroundCompileThreadCount(), thermalThrottleSpeculative: true);
        }""",
    )
    once(
        sched_file,
        """            public WorkerQueue(string name, int workerCount, bool adaptive = false, bool thermalThrottleSpeculative = false)
            {
                _name = name;
                _thermalThrottleSpeculative = thermalThrottleSpeculative;
                _threads = new Thread[workerCount + 1];

                if (adaptive && workerCount > 1)
                {
                    _adaptiveWorker = workerCount - 1;
                    AdaptiveCompileWorker.Reset();
                }

                for (int index = 0; index < workerCount; index++)
                {
                    int workerIndex = index;

                    _threads[index] = new Thread(() => WorkerLoop(workerIndex, demandOnly: false))
                    {
                        IsBackground = true,
                        Name = $"Vulkan {name} Compile {index}",
                        Priority = ThreadPriority.BelowNormal,
                    };
                }""",
        """            public WorkerQueue(
                string name,
                int workerCount,
                bool adaptive = false,
                bool thermalThrottleSpeculative = false,
                ThreadPriority priority = ThreadPriority.BelowNormal)
            {
                _name = name;
                _thermalThrottleSpeculative = thermalThrottleSpeculative;
                _threads = new Thread[workerCount + 1];

                if (adaptive && workerCount > 1)
                {
                    _adaptiveWorker = workerCount - 1;
                    AdaptiveCompileWorker.Reset();
                }

                for (int index = 0; index < workerCount; index++)
                {
                    int workerIndex = index;

                    _threads[index] = new Thread(() => WorkerLoop(workerIndex, demandOnly: false))
                    {
                        IsBackground = true,
                        Name = $"Vulkan {name} Compile {index}",
                        Priority = priority,
                    };
                }""",
    )

    # 6. ProgramQueue.cs (C11: 64-slot concurrent launch program queue)
    pq_file = source / PROGRAM_QUEUE
    once(
        pq_file,
        """        // RewindBox (adapt_vertex_attr_mask_replay_priority_and_cache_launch): match Vulkan's 32-slot
        // ParallelDiskCacheLoader queue so launch shader validation is not throttled to 8 programs at a time.
        private const int MaxConcurrentCompilations = 32;""",
        """        // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): match Vulkan's 64-slot
        // ParallelDiskCacheLoader queue so 2 shader-module workers stay pipelined with minimal sync ProgramCheckLink waits.
        private const int MaxConcurrentCompilations = 64;""",
    )

    # 7. BufferedQuery.cs (D13: PoolReset returns true iff a Vulkan reset command was emitted)
    bq_file = source / BUFFERED_QUERY
    once(
        bq_file,
        """        public void PoolReset(CommandBuffer cmd, int resetSequence)
        {
            // RewindBox (adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable): skip queries
            // already reset for this sequence so opportunistic pass-end pre-resets never emit duplicate resets.
            if (_resetSequence != null && _resetSequence.Value == resetSequence)
            {
                return;
            }

            if (_isSupported)
            {
                _api.CmdResetQueryPool(cmd, _queryPool, 0, 1);
            }

            _resetSequence = resetSequence;
        }""",
        """        public bool PoolReset(CommandBuffer cmd, int resetSequence)
        {
            // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): return whether a reset was
            // actually needed so CounterQueue skips already-reset front entries and reaches unreset tail entries.
            if (_resetSequence != null && _resetSequence.Value == resetSequence)
            {
                return false;
            }

            if (_isSupported)
            {
                _api.CmdResetQueryPool(cmd, _queryPool, 0, 1);
            }

            _resetSequence = resetSequence;
            return true;
        }""",
    )

    # 8. CounterQueue.cs (D13: 384 initial pool, batch-32 growth, accurate unreset scan)
    cq_file = source / COUNTER_QUEUE
    once(
        cq_file,
        """        private const int QueryPoolInitialSize = 256;""",
        """        private const int QueryPoolInitialSize = 384;
        private const int QueryPoolGrowBatch = 32;""",
    )
    once(
        cq_file,
        """                int remaining = Math.Min(count, poolCount);
                int resetSeq = ResetSequence;

                foreach (BufferedQuery query in _queryPool)
                {
                    query.PoolReset(cmd, resetSeq);

                    if (--remaining == 0)
                    {
                        break;
                    }
                }

                if (count >= poolCount)
                {
                    Volatile.Write(ref _unresetPoolCount, 0);
                }""",
        """                int remaining = Math.Min(count, poolCount);
                int resetSeq = ResetSequence;
                int resetNow = 0;
                bool scannedAll = true;

                foreach (BufferedQuery query in _queryPool)
                {
                    if (query.PoolReset(cmd, resetSeq))
                    {
                        resetNow++;

                        if (--remaining == 0)
                        {
                            scannedAll = false;
                            break;
                        }
                    }
                }

                if (scannedAll || count >= poolCount)
                {
                    Volatile.Write(ref _unresetPoolCount, 0);
                }
                else if (resetNow > 0)
                {
                    Volatile.Write(ref _unresetPoolCount, Math.Max(0, _unresetPoolCount - resetNow));
                }""",
    )
    once(
        cq_file,
        """                return new BufferedQuery(_gd, _device, _pipeline, Type, _gd.IsAmdWindows);
            }
        }""",
        """                // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): batch-grow by 32
                // so BeginQuery's single pass-end ResetFutureCounters pre-resets the next 31 queries in one pass.
                for (int i = 1; i < QueryPoolGrowBatch; i++)
                {
                    _queryPool.Enqueue(new BufferedQuery(_gd, _device, _pipeline, Type, _gd.IsAmdWindows));
                }

                Volatile.Write(ref _unresetPoolCount, _unresetPoolCount + (QueryPoolGrowBatch - 1));
                return new BufferedQuery(_gd, _device, _pipeline, Type, _gd.IsAmdWindows);
            }
        }""",
    )

    # 9. ParallelDiskCacheLoader.cs (C11: 64-slot Vulkan validation window + B10: load-scoped HostCodePool)
    loader_file = source / DISK_LOADER
    once(
        loader_file,
        """        private readonly int _backendParallelCompileThreads;
        private readonly int _vulkanMinInFlightValidation;
        private int _compiledCount;""",
        """        private readonly int _backendParallelCompileThreads;
        private readonly int _vulkanMinInFlightValidation;
        internal System.Buffers.ArrayPool<byte> HostCodePool;
        private int _compiledCount;""",
    )
    once(
        loader_file,
        """            // RewindBox (adapt_shader_fixes_lean_compute_priority_and_launch_speed): on Vulkan, CheckProgramLink
            // completes once vkCreateShaderModule finishes (initial pipelines warm up detached), without the NVIDIA
            // OpenGL in-flight cap. A 32-program window with an 8-program non-blocking cushion lets ProgramQueue
            // publish final statuses before CheckCompilation/EnqueueForValidation inspect them, avoiding sync waits.
            bool isVulkan = _context.Capabilities.Api == TargetApi.Vulkan;
            _backendParallelCompileThreads = isVulkan ? 32 : Math.Min(Environment.ProcessorCount, 8);
            _vulkanMinInFlightValidation = isVulkan ? 8 : 0;""",
        """            // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): 64-program Vulkan window
            // (16 non-blocking cushion) pairs with 2 Normal shader-module workers to minimize boot sync waits;
            // load-scoped HostCodePool avoids retaining LOH hostCode arrays in ArrayPool<byte>.Shared past boot.
            bool isVulkan = _context.Capabilities.Api == TargetApi.Vulkan;
            _backendParallelCompileThreads = isVulkan ? 64 : Math.Min(Environment.ProcessorCount, 8);
            _vulkanMinInFlightValidation = isVulkan ? 16 : 0;
            HostCodePool = isVulkan ? System.Buffers.ArrayPool<byte>.Create(2 * 1024 * 1024, 6) : null;""",
    )
    once(
        loader_file,
        """            try
            {
                LoadShadersThenRegister();
            }
            finally
            {
                RegisterLoadedPrograms();
            }""",
        """            try
            {
                LoadShadersThenRegister();
            }
            finally
            {
                HostCodePool = null;
                RegisterLoadedPrograms();
            }""",
    )
    once(
        loader_file,
        """            // RewindBox (adapt_query_prereset_tbdr_flush_pooled_hostcode_and_parallel_codetable): result == Success
            // guarantees every Shader.Compile() task finished vkCreateShaderModule; return pooled hostCode immediately
            // (slashing SSBU 930 MiB / Hogwarts 284 MiB boot LOH allocations to ~2-4 MiB).
            if (entry.PooledBinary && entry.BinaryCode != null && result == ProgramLinkStatus.Success)
            {
                System.Buffers.ArrayPool<byte>.Shared.Return(entry.BinaryCode);
            }""",
        """            // RewindBox (adapt_exact_descriptor_epoch_uniform_persist_workers_and_queries): return pooled hostCode
            // to the load-scoped HostCodePool once Shader.Compile() finished vkCreateShaderModule (dropped after load).
            if (entry.PooledBinary && entry.BinaryCode != null && result == ProgramLinkStatus.Success)
            {
                HostCodePool?.Return(entry.BinaryCode);
            }""",
    )

    # 10. DiskCacheHostStorage.cs (B10: route hostCode pooling through loader's load-scoped HostCodePool)
    host_file = source / HOST_STORAGE
    once(
        host_file,
        """                        (hostCode, hostCodeLength, pooledHostCode, shaders) = _storage.ReadHostCode(
                            _load.Context,
                            ref _hostTocFileStream,
                            ref _hostDataFileStream,
                            guestShaders,
                            programIndex,
                            _load.Timestamp,
                            maximumHostCodeSize,
                            poolHostCode: _load.Context.Capabilities.Api == TargetApi.Vulkan);""",
        """                        (hostCode, hostCodeLength, pooledHostCode, shaders) = _storage.ReadHostCode(
                            _load.Context,
                            ref _hostTocFileStream,
                            ref _hostDataFileStream,
                            guestShaders,
                            programIndex,
                            _load.Timestamp,
                            maximumHostCodeSize,
                            hostCodePool: _load.HostCodePool);""",
    )
    once(
        host_file,
        """            public readonly GpuContext Context;
            public readonly bool LoadHostCache;
            public readonly ulong Timestamp;
            public readonly long FirstEntry;""",
        """            public readonly GpuContext Context;
            public readonly System.Buffers.ArrayPool<byte> HostCodePool;
            public readonly bool LoadHostCache;
            public readonly ulong Timestamp;
            public readonly long FirstEntry;""",
    )
    once(
        host_file,
        """            public ProgramReadAhead(
                DiskCacheHostStorage storage,
                GpuContext context,
                bool loadHostCache,
                ulong timestamp,
                Stream tocFileStream,
                Stream dataFileStream,
                Stream guestTocFileStream,
                Stream guestDataFileStream,
                int entries)
            {
                _storage = storage;
                Context = context;
                LoadHostCache = loadHostCache;""",
        """            public ProgramReadAhead(
                DiskCacheHostStorage storage,
                GpuContext context,
                System.Buffers.ArrayPool<byte> hostCodePool,
                bool loadHostCache,
                ulong timestamp,
                Stream tocFileStream,
                Stream dataFileStream,
                Stream guestTocFileStream,
                Stream guestDataFileStream,
                int entries)
            {
                _storage = storage;
                Context = context;
                HostCodePool = hostCodePool;
                LoadHostCache = loadHostCache;""",
    )
    once(
        host_file,
        """                    if (leftover != null && leftover.PooledHostCode && leftover.HostCode != null)
                    {
                        System.Buffers.ArrayPool<byte>.Shared.Return(leftover.HostCode);
                    }""",
        """                    if (leftover != null && leftover.PooledHostCode && leftover.HostCode != null)
                    {
                        HostCodePool?.Return(leftover.HostCode);
                    }""",
    )
    once(
        host_file,
        """                readAhead = new ProgramReadAhead(
                    this,
                    context,
                    loadHostCache,
                    header.Timestamp,
                    tocFileStream,
                    dataFileStream,
                    guestTocFileStream,
                    guestDataFileStream,
                    entries);""",
        """                readAhead = new ProgramReadAhead(
                    this,
                    context,
                    loader.HostCodePool,
                    loadHostCache,
                    header.Timestamp,
                    tocFileStream,
                    dataFileStream,
                    guestTocFileStream,
                    guestDataFileStream,
                    entries);""",
    )
    once(
        host_file,
        """                            if (read.PooledHostCode)
                            {
                                System.Buffers.ArrayPool<byte>.Shared.Return(hostCode);
                            }""",
        """                            if (read.PooledHostCode)
                            {
                                loader.HostCodePool?.Return(hostCode);
                            }""",
    )
    once(
        host_file,
        """            uint maximumSize = uint.MaxValue,
            bool poolHostCode = false)""",
        """            uint maximumSize = uint.MaxValue,
            System.Buffers.ArrayPool<byte> hostCodePool = null)""",
    )
    once(
        host_file,
        """            int uncompressedLength = (int)offsetAndSize.UncompressedSize;
            bool pooled = poolHostCode && uncompressedLength > 0 && uncompressedLength <= (int)ProgramReadAhead.MaximumHostCodeSize;
            byte[] hostCode = pooled
                ? System.Buffers.ArrayPool<byte>.Shared.Rent(uncompressedLength)
                : GC.AllocateUninitializedArray<byte>(uncompressedLength);""",
        """            int uncompressedLength = (int)offsetAndSize.UncompressedSize;
            bool pooled = hostCodePool != null && uncompressedLength > 0 && uncompressedLength <= (int)ProgramReadAhead.MaximumHostCodeSize;
            byte[] hostCode = pooled
                ? hostCodePool.Rent(uncompressedLength)
                : GC.AllocateUninitializedArray<byte>(uncompressedLength);""",
    )
    once(
        host_file,
        """                if (pooled)
                {
                    System.Buffers.ArrayPool<byte>.Shared.Return(hostCode);
                }""",
        """                if (pooled)
                {
                    hostCodePool.Return(hostCode);
                }""",
    )

    return [source / rel for rel in BASELINE]
