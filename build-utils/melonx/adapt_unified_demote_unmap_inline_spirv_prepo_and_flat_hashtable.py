"""Lot 42 (Axes A, C, B & D): Safe unified buffer demotion on unmapped guest VA (A1),
inline pre-compiled SPIR-V VkShaderModule creation + HostCodePool sizing (C18 + B14),
flat-chained PartitionHashTable eliminating Gen2 List<Entry> churn (B15 + C19), and
PrepoService PlayReport stderr/allocation/thread trim (D19).

Driven by physical Segment 15 capture of IPA 908 / Lot 40 on Super Smash Bros. Ultimate
(01006a800016e000), PID 20032 (257 s, 10/10 finalized MP4 clips reviewed, 0 visual defects
observed on examined gameplay frames, 1 fatal crash at match end "TEMPS ECOULE !"):
- Axis A (P0 CRITICAL CRASH -> MeloNX quarantine "RSwitch n'a pas confirme un arret sur"):
  * A1: At match end (13:38:14.309Z), SSBU unmapped va=0x000000117A6C0000 inside a larger
    unified Buffer's [Address, Address+Size). Buffer.DemoteFromHostUnified() called
    PhysicalMemory.GetReadOnlyRegion(Address, (int)Size) across the entire VA range,
    throwing InvalidMemoryRegionException on the render/GPU path, poisoning ThreadedRenderer,
    breaking GpuContext.Dispose(), and quarantining the process.
    Fix: Add PhysicalMemory.TryGetMappedContiguousSpan() backed by TryGetContiguousHostBlock()
    (checks _pages.IsRangeMapped and catches InvalidMemoryRegionException). In
    Buffer.DemoteFromHostUnified(), use SetBufferData only when _unmappedUnified == 0 and the
    entire range is still mapped contiguously; otherwise fall back to GPU Pipeline.CopyBuffer
    from the pinned oldHandle to newHandle before DeleteBuffer(oldHandle). Also demote
    immediately in SynchronizeMemory() / EnsureCpuWriteSafeAndDemote() when _unmappedUnified != 0
    so a partially unmapped/remapped unified buffer never keeps a stale physical alias.
- Axis C & B (SSBU slow launch: 12 s to first frame; shaderCache/read 5,135 ms with 9,416 sync
  waits / 3,708 ms and 1.55 GB boot allocs / 1,020 ms GC pauses):
  * C18: MoltenVK's "Hash shader SPIR-V code" proves all 27,030 vkCreateShaderModule calls cost
    0.015 ms avg (~405 ms total), yet Shader.cs scheduled every binary SPIR-V module onto
    BackgroundCompilationScheduler._shaderQueue (27k Task/closure allocs + single-thread
    Vulkan_Shader_Demand_Com 55-60% serialization + 19,085 ProgramCheckLink / 9,416 sync waits).
    Compile pre-compiled SPIR-V (BinarySegment.Array != null) inline inside Shader(), keeping
    GLSL/shaderc async on _shaderQueue. Move ShaderCollection.OfferRecordedVariants() after
    BackgroundCompilation(), RegisterInitialBackgroundPipelineTask(), and _detachedWarmUp so
    synchronous shader-module readiness preserves Lot 41 C17's initial warm-up promotion.
  * B14: Increase ParallelDiskCacheLoader.HostCodePool maxArraysPerBucket from 6 to 32 (dropped
    in finally after load) to eliminate ~90% pool misses during parallel disk-cache read-ahead.
- Axis B & C (shaderCache/codeTable 1,990 ms on SSBU, .NET_BGC 56%/33%, +262 MiB footprint jump):
  * B15/C19: PartitionHashTable<T> stored 32-byte Bucket structs with per-collision List<Entry>
    allocations at load factor 1.0-2.0, allocating hundreds of thousands of Gen0/Gen2 objects
    and LOH Bucket[] arrays during Reserve()/TrimExcess(). Replace with flat chaining
    (int[] _buckets + Entry[] _entries with int Next, keeping Entry 24 B for T=int) — zero
    List<Entry> allocations, 8x smaller _buckets with zero GC references, in-place bucket
    relinking, and linear FillPartials().
- Axis D (SSBU boot RewindBox.MeloNX.Stderr 64-99% CPU burn, Freeze #2 143.3 ms, 5 MiB stderr
  rotation; 625,316 of 639,194 bytes = 97.8% of stderr from one PlayReport dump):
  * D19: Short-circuit HorizonStatic.HandlePlayReport() when PlayReport == null (eliminating
    unused HLE.PlayReportEvent AboveNormal OS thread spawns) and skip MessagePack unpack +
    MessagePackObjectFormatter.Format() in PrepoService.ProcessPlayReport() unless a PlayReport
    handler or Logger.Debug is active, emitting a concise 1-line Logger.Info summary while
    preserving all HLE validation and _arp result codes verbatim.
"""
import hashlib
from pathlib import Path
from adapt_session import once

PHYSICAL_MEMORY = 'src/Ryujinx.Graphics.Gpu/Memory/PhysicalMemory.cs'
BUFFER = 'src/Ryujinx.Graphics.Gpu/Memory/Buffer.cs'
SHADER = 'src/Ryujinx.Graphics.Vulkan/Shader.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DISK_CACHE_LOADER = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs'
PARTITION_HASH_TABLE = 'src/Ryujinx.Graphics.Gpu/Shader/HashTable/PartitionHashTable.cs'
HORIZON_STATIC = 'src/Ryujinx.Horizon/HorizonStatic.cs'
PREPO_SERVICE = 'src/Ryujinx.Horizon/Prepo/Ipc/PrepoService.cs'

NEW_UPSTREAM_HORIZON = (HORIZON_STATIC, PREPO_SERVICE)
HORIZON_POSTIMAGES = (HORIZON_STATIC, PREPO_SERVICE)

BASELINE = {
    PHYSICAL_MEMORY: '4a9387225db1576f240b9488fa89d581310c2c4fbd558f2a75e701061d88e5b0',
    BUFFER: '8456297e5ca9894425edeafa7d7978a01eb40cc1d72a9ec50339612fe21fbb65',
    SHADER: 'f5128b2400e7de0023b80dae46b05b2bf0b9cbb5d8e3384911d7b87ef21f7410',
    SHADER_COLLECTION: 'fb52af45cfaab0dd76029747a3f84e349b40bfba6e1f8120bfec273dcaaf61cc',
    DISK_CACHE_LOADER: '34162aa8bd3631d2977e45d0ed95287bf37b9a5e5a1f84e745bf44204373dfa5',
    PARTITION_HASH_TABLE: '6a54bada8cf2cbc33d9ebf0f5792b8d76c08936b5002f1263682ca0d57288b3f',
    HORIZON_STATIC: 'b2fbe67d1e045b1156b26dd26f39fc085e116447b8c60e8ce79078551274731c',
    PREPO_SERVICE: 'bc3be9c7b69dab9d746a528ede870ff1de26667bb2892b075ecf487196441a1d',
}

# --- 1. PhysicalMemory.cs (A1) ---

PM_OLD_1 = '''        public ReadOnlySpan<byte> GetSpan(ulong address, int size, bool tracked = false)
        {
            return _cpuMemory.GetSpan(address, size, tracked);
        }'''

PM_NEW_1 = '''        public ReadOnlySpan<byte> GetSpan(ulong address, int size, bool tracked = false)
        {
            return _cpuMemory.GetSpan(address, size, tracked);
        }

        /// <summary>
        /// RewindBox (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable): returns a contiguous
        /// mapped host span without throwing InvalidMemoryRegionException when a unified buffer was partially unmapped.
        /// </summary>
        internal bool TryGetMappedContiguousSpan(ulong address, int size, out ReadOnlySpan<byte> span)
        {
            if (size <= 0)
            {
                span = ReadOnlySpan<byte>.Empty;
                return true;
            }

            if (_cpuMemory.TryGetContiguousHostBlock(address, (ulong)size, out MemoryBlock memory, out ulong offset))
            {
                span = memory.GetSpan(offset, size);
                return true;
            }

            span = default;
            return false;
        }'''

# --- 2. Buffer.cs (A1) ---

BUF_OLD_1 = '''        public void EnsureCpuWriteSafeAndDemote(ulong address, ulong size)
        {
            if (!_isHostUnified || Volatile.Read(ref _usedByGpu) == 0)
            {
                return;
            }

            OnUnifiedCpuWrite(address, size);
            if (Volatile.Read(ref _demoteRequested) != 0)
            {
                DemoteFromHostUnified();
            }
        }

        private void DemoteFromHostUnified()
        {
            if (!_isHostUnified)
            {
                return;
            }

            _isHostUnified = false;
            _wasDemoted = true;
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
        }'''

BUF_NEW_1 = '''        public void EnsureCpuWriteSafeAndDemote(ulong address, ulong size)
        {
            if (!_isHostUnified)
            {
                return;
            }

            if (Volatile.Read(ref _unmappedUnified) != 0)
            {
                DemoteFromHostUnified();
                return;
            }

            if (Volatile.Read(ref _usedByGpu) == 0)
            {
                return;
            }

            OnUnifiedCpuWrite(address, size);
            if (Volatile.Read(ref _demoteRequested) != 0 || Volatile.Read(ref _unmappedUnified) != 0)
            {
                DemoteFromHostUnified();
            }
        }

        private void DemoteFromHostUnified()
        {
            if (!_isHostUnified)
            {
                return;
            }

            bool wasUnmapped = Volatile.Read(ref _unmappedUnified) != 0;
            _isHostUnified = false;
            _wasDemoted = true;
            Volatile.Write(ref _demoteRequested, 0);
            Volatile.Write(ref _unmappedUnified, 0);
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
            else if (!wasUnmapped && _physicalMemory.TryGetMappedContiguousSpan(Address, (int)Size, out ReadOnlySpan<byte> mappedSpan))
            {
                // RewindBox (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable): fast CPU copy when
                // the entire unified range is still mapped contiguously in the pinned backing MemoryBlock.
                _context.Renderer.SetBufferData(newHandle, 0, mappedSpan);
                Handle = newHandle;
                _context.Renderer.DeleteBuffer(oldHandle);
            }
            else
            {
                // Partially unmapped or non-contiguous guest VA: copy on the GPU from the pinned oldHandle
                // (retaining its pin until the copy completes) instead of faulting on unmapped guest VA pages.
                _context.Renderer.Pipeline.CopyBuffer(oldHandle, newHandle, 0, 0, (int)Size);
                Handle = newHandle;
                _context.Renderer.DeleteBuffer(oldHandle);
            }

            _physicalMemory.BufferCache.BufferBackingChanged(this);
        }'''

BUF_OLD_2 = '''        public void SynchronizeMemory(ulong address, ulong size)
        {
            if (_isHostUnified && Volatile.Read(ref _demoteRequested) != 0)
            {
                DemoteFromHostUnified();
            }'''

BUF_NEW_2 = '''        public void SynchronizeMemory(ulong address, ulong size)
        {
            if (_isHostUnified && (Volatile.Read(ref _demoteRequested) != 0 || Volatile.Read(ref _unmappedUnified) != 0))
            {
                DemoteFromHostUnified();
            }'''

# --- 3. Shader.cs (C18) ---

SHADER_OLD_1 = '''            if (compileAsync)
            {
                CompileTask = _gd.BackgroundCompilationScheduler.ScheduleShaderCompile(() => Compile(shaderSource), highPriorityBackgroundCompilation);
            }
            else
            {
                Compile(shaderSource);
                CompileTask = Task.CompletedTask;
            }'''

SHADER_NEW_1 = '''            // RewindBox (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable): pre-compiled SPIR-V
            // only invokes vkCreateShaderModule (~0.015 ms on MoltenVK, no shaderc compile). Execute inline to
            // eliminate per-module Task allocations, single-thread demand serialization, and boot sync link waits.
            if (compileAsync && shaderSource.BinarySegment.Array == null)
            {
                CompileTask = _gd.BackgroundCompilationScheduler.ScheduleShaderCompile(() => Compile(shaderSource), highPriorityBackgroundCompilation);
            }
            else
            {
                Compile(shaderSource);
                CompileTask = Task.CompletedTask;
            }'''

# --- 4. ShaderCollection.cs (C18 constructor ordering with Lot 41 C17) ---

SC_OLD_1 = '''            if (fromCache && !IsCompute && compileInBackground)
            {
                _ = OfferRecordedVariants();
            }

            if (!compileInBackground)
            {
                _compileTask = BackgroundCompilation();
                _firstBackgroundUse = !fromCache;
                return;
            }

            bool warmUpInitialPipeline = compileInBackground;

            _compileTask = compileInBackground
                ? warmUpInitialPipeline
                    ? BackgroundCompilation()
                    : BackgroundShaderModuleCompilation()
                : Task.CompletedTask;

            if (warmUpInitialPipeline)
            {
                RegisterInitialBackgroundPipelineTask(_compileTask);

                if (_compileTask.IsCompleted)
                {
                    ClearInitialBackgroundPipelineTask();
                }
            }

            _playTimeWarmUp = playTimeWarmUp && warmUpInitialPipeline;
            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): detach initial pipeline warm-up
            // from SetProgram for all background-compiled programs so SetProgram never stalls waiting for a speculative
            // warm-up before a draw/dispatch demands the exact pipeline (zero draw/dispatch omissions).
            _detachedWarmUp = warmUpInitialPipeline;
            _firstBackgroundUse = !fromCache;'''

SC_NEW_1 = '''            if (!compileInBackground)
            {
                _compileTask = BackgroundCompilation();
                _firstBackgroundUse = !fromCache;
                return;
            }

            bool warmUpInitialPipeline = compileInBackground;

            _compileTask = compileInBackground
                ? warmUpInitialPipeline
                    ? BackgroundCompilation()
                    : BackgroundShaderModuleCompilation()
                : Task.CompletedTask;

            if (warmUpInitialPipeline)
            {
                RegisterInitialBackgroundPipelineTask(_compileTask);

                if (_compileTask.IsCompleted)
                {
                    ClearInitialBackgroundPipelineTask();
                }
            }

            _playTimeWarmUp = playTimeWarmUp && warmUpInitialPipeline;
            // RewindBox (adapt_concurrent_main_cache_setprogram_epoch_and_teardown): detach initial pipeline warm-up
            // from SetProgram for all background-compiled programs so SetProgram never stalls waiting for a speculative
            // warm-up before a draw/dispatch demands the exact pipeline (zero draw/dispatch omissions).
            _detachedWarmUp = warmUpInitialPipeline;
            _firstBackgroundUse = !fromCache;

            // RewindBox (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable): offer recorded variants
            // after RegisterInitialBackgroundPipelineTask so inline SPIR-V module readiness sees _initialGraphicsWarmUpTask
            // and _initialPipelineCompileTask registered for Lot 41 prebuild promotion.
            if (fromCache && !IsCompute && compileInBackground)
            {
                _ = OfferRecordedVariants();
            }'''

# --- 5. ParallelDiskCacheLoader.cs (B14) ---

DCL_OLD_1 = '''            _backendParallelCompileThreads = isVulkan ? 64 : Math.Min(Environment.ProcessorCount, 8);
            _vulkanMinInFlightValidation = isVulkan ? 16 : 0;
            HostCodePool = isVulkan ? System.Buffers.ArrayPool<byte>.Create(2 * 1024 * 1024, 6) : null;'''

DCL_NEW_1 = '''            _backendParallelCompileThreads = isVulkan ? 64 : Math.Min(Environment.ProcessorCount, 8);
            _vulkanMinInFlightValidation = isVulkan ? 16 : 0;
            // RewindBox (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable): size per-bucket pool
            // retention to match parallel read-ahead + in-flight validation (pool is nulled in finally after load).
            HostCodePool = isVulkan ? System.Buffers.ArrayPool<byte>.Create(2 * 1024 * 1024, 32) : null;'''

# --- 6. PartitionHashTable.cs (B15 + C19) ---

PHT_OLD_1 = '''            /// <summary>
            /// Item associated with this entry.
            /// </summary>
            public T Item;

            /// <summary>
            /// Indicates if the entry is partial, which means that this entry is only for a sub-region of the data.
            /// </summary>
            /// <remarks>
            /// Partial entries have no items associated with them. They just indicates that the data might be present on
            /// the table, and one must keep looking for the full entry on other tables of larger data size.
            /// </remarks>
            public readonly bool IsPartial => OwnSize != 0;

            /// <summary>
            /// Creates a new partial hash table entry.
            /// </summary>
            /// <param name="hash">Hash of the data</param>
            /// <param name="ownerData">Full data</param>
            /// <param name="ownSize">Size of the sub-region of data that belongs to this entry</param>
            public Entry(uint hash, byte[] ownerData, int ownSize)
            {
                Hash = hash;
                OwnSize = ownSize;
                Data = ownerData;
                Item = default;
            }

            /// <summary>
            /// Creates a new full hash table entry.
            /// </summary>
            /// <param name="hash">Hash of the data</param>
            /// <param name="data">Data</param>
            /// <param name="item">Item associated with this entry</param>
            public Entry(uint hash, byte[] data, T item)
            {
                Hash = hash;
                OwnSize = 0;
                Data = data;
                Item = item;
            }

            /// <summary>
            /// Gets the data for this entry, either full or partial.
            /// </summary>
            /// <returns>Data sub-region</returns>
            public readonly ReadOnlySpan<byte> GetData()
            {
                if (OwnSize != 0)
                {
                    return new ReadOnlySpan<byte>(Data)[..OwnSize];
                }

                return Data;
            }
        }

        /// <summary>
        /// Hash table bucket.
        /// </summary>
        private struct Bucket
        {
            /// <summary>
            /// Inline entry, to avoid allocations for the common single entry case.
            /// </summary>
            public Entry InlineEntry;

            /// <summary>
            /// List of additional entries for the not-so-common multiple entries case.
            /// </summary>
            public List<Entry> MoreEntries;
        }

        private Bucket[] _buckets;
        private int _count;

        /// <summary>
        /// Total amount of entries on the hash table.
        /// </summary>
        public int Count => _count;

        /// <summary>
        /// Creates a new instance of the partitioned hash table.
        /// </summary>
        public PartitionHashTable()
        {
            _buckets = [];
        }'''

PHT_NEW_1 = '''            /// <summary>
            /// Item associated with this entry.
            /// </summary>
            public T Item;

            /// <summary>
            /// RewindBox (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable): 1-based next index in
            /// _entries for flat bucket chaining (0 = end of chain), replacing per-bucket List&lt;Entry&gt; allocations.
            /// </summary>
            public int Next;

            /// <summary>
            /// Indicates if the entry is partial, which means that this entry is only for a sub-region of the data.
            /// </summary>
            /// <remarks>
            /// Partial entries have no items associated with them. They just indicates that the data might be present on
            /// the table, and one must keep looking for the full entry on other tables of larger data size.
            /// </remarks>
            public readonly bool IsPartial => OwnSize != 0;

            /// <summary>
            /// Creates a new partial hash table entry.
            /// </summary>
            /// <param name="hash">Hash of the data</param>
            /// <param name="ownerData">Full data</param>
            /// <param name="ownSize">Size of the sub-region of data that belongs to this entry</param>
            public Entry(uint hash, byte[] ownerData, int ownSize)
            {
                Hash = hash;
                OwnSize = ownSize;
                Data = ownerData;
                Item = default;
                Next = 0;
            }

            /// <summary>
            /// Creates a new full hash table entry.
            /// </summary>
            /// <param name="hash">Hash of the data</param>
            /// <param name="data">Data</param>
            /// <param name="item">Item associated with this entry</param>
            public Entry(uint hash, byte[] data, T item)
            {
                Hash = hash;
                OwnSize = 0;
                Data = data;
                Item = item;
                Next = 0;
            }

            /// <summary>
            /// Gets the data for this entry, either full or partial.
            /// </summary>
            /// <returns>Data sub-region</returns>
            public readonly ReadOnlySpan<byte> GetData()
            {
                if (OwnSize != 0)
                {
                    return new ReadOnlySpan<byte>(Data)[..OwnSize];
                }

                return Data;
            }
        }

        private int[] _buckets;
        private Entry[] _entries;
        private int _count;

        /// <summary>
        /// Total amount of entries on the hash table.
        /// </summary>
        public int Count => _count;

        /// <summary>
        /// Creates a new instance of the partitioned hash table.
        /// </summary>
        public PartitionHashTable()
        {
            _buckets = [];
            _entries = [];
        }'''

PHT_OLD_2 = '''        private void AddToBucket(uint dataHash, ref Entry entry)
        {
            // RewindBox (adapt_shader_code_table_load): the table only grows here. Outside a batch it has exactly the
            // buckets of its count, as before; inside one, Reserve gave it those of the count the batch leads to.
            int pow2Count = GetPow2Count(++_count);
            if (pow2Count > _buckets.Length)
            {
                Rebuild(pow2Count);
            }

            ref Bucket bucket = ref GetBucketForHash(dataHash);

            AddToBucket(ref bucket, ref entry);
        }

        /// <summary>
        /// Adds an entry to a bucket.
        /// </summary>
        /// <param name="bucket">Bucket to add the entry into</param>
        /// <param name="entry">Entry to be added</param>
        private static void AddToBucket(ref Bucket bucket, ref Entry entry)
        {
            if (bucket.InlineEntry.Data == null)
            {
                bucket.InlineEntry = entry;
            }
            else
            {
                (bucket.MoreEntries ??= []).Add(entry);
            }
        }

        /// <summary>
        /// Creates partial entries on a new hash table for all existing full entries.
        /// </summary>
        /// <remarks>
        /// This should be called every time a new hash table is created, and there are hash
        /// tables with data sizes that are higher than that of the new table.
        /// This will then fill the new hash table with "partial" entries of full entries
        /// on the hash tables with higher size.
        /// </remarks>
        /// <param name="newTable">New hash table</param>
        /// <param name="newEntrySize">Size of the data on the new hash table</param>
        public void FillPartials(PartitionHashTable<T> newTable, int newEntrySize)
        {
            for (int i = 0; i < _buckets.Length; i++)
            {
                ref Bucket bucket = ref _buckets[i];
                ref Entry inlineEntry = ref bucket.InlineEntry;

                if (inlineEntry.Data != null)
                {
                    if (!inlineEntry.IsPartial)
                    {
                        newTable.AddPartial(inlineEntry.Data, newEntrySize);
                    }

                    if (bucket.MoreEntries != null)
                    {
                        foreach (Entry entry in bucket.MoreEntries)
                        {
                            if (entry.IsPartial)
                            {
                                continue;
                            }

                            newTable.AddPartial(entry.Data, newEntrySize);
                        }
                    }
                }
            }
        }

        /// <summary>
        /// Tries to find an item on the table.
        /// </summary>
        /// <param name="dataHash">Hash of <paramref name="data"/></param>
        /// <param name="data">Data to find</param>
        /// <param name="item">Item associated with the data</param>
        /// <returns>True if an item was found, false otherwise</returns>
        private bool TryFindItem(uint dataHash, ReadOnlySpan<byte> data, out T item)
        {
            if (_count == 0)
            {
                item = default;
                return false;
            }

            ref Bucket bucket = ref GetBucketForHash(dataHash);

            if (bucket.InlineEntry.Data != null)
            {
                if (bucket.InlineEntry.Hash == dataHash && bucket.InlineEntry.GetData().SequenceEqual(data))
                {
                    item = bucket.InlineEntry.Item;
                    return true;
                }

                if (bucket.MoreEntries != null)
                {
                    foreach (Entry entry in bucket.MoreEntries)
                    {
                        if (entry.Hash == dataHash && entry.GetData().SequenceEqual(data))
                        {
                            item = entry.Item;
                            return true;
                        }
                    }
                }
            }

            item = default;
            return false;
        }'''

PHT_NEW_2 = '''        private void AddToBucket(uint dataHash, ref Entry entry)
        {
            // RewindBox (adapt_shader_code_table_load): the table only grows here. Outside a batch it has exactly the
            // buckets of its count, as before; inside one, Reserve gave it those of the count the batch leads to.
            int nextCount = _count + 1;
            int pow2Count = GetPow2Count(nextCount);
            if (pow2Count > _buckets.Length)
            {
                RebuildBuckets(pow2Count);
            }

            if (_count == _entries.Length)
            {
                int newCapacity = _entries.Length == 0 ? 4 : _entries.Length * 2;
                Array.Resize(ref _entries, newCapacity);
            }

            int entryIndex = _count;
            _count = nextCount;

            int bucketIndex = (int)(dataHash & (_buckets.Length - 1));
            entry.Next = _buckets[bucketIndex];
            _entries[entryIndex] = entry;
            _buckets[bucketIndex] = entryIndex + 1;
        }

        /// <summary>
        /// Creates partial entries on a new hash table for all existing full entries.
        /// </summary>
        /// <remarks>
        /// This should be called every time a new hash table is created, and there are hash
        /// tables with data sizes that are higher than that of the new table.
        /// This will then fill the new hash table with "partial" entries of full entries
        /// on the hash tables with higher size.
        /// </remarks>
        /// <param name="newTable">New hash table</param>
        /// <param name="newEntrySize">Size of the data on the new hash table</param>
        public void FillPartials(PartitionHashTable<T> newTable, int newEntrySize)
        {
            for (int i = 0; i < _count; i++)
            {
                ref Entry entry = ref _entries[i];

                if (!entry.IsPartial)
                {
                    newTable.AddPartial(entry.Data, newEntrySize);
                }
            }
        }

        /// <summary>
        /// Tries to find an item on the table.
        /// </summary>
        /// <param name="dataHash">Hash of <paramref name="data"/></param>
        /// <param name="data">Data to find</param>
        /// <param name="item">Item associated with the data</param>
        /// <returns>True if an item was found, false otherwise</returns>
        private bool TryFindItem(uint dataHash, ReadOnlySpan<byte> data, out T item)
        {
            if (_count == 0)
            {
                item = default;
                return false;
            }

            int index = _buckets[(int)(dataHash & (_buckets.Length - 1))];

            while (index != 0)
            {
                ref Entry entry = ref _entries[index - 1];

                if (entry.Hash == dataHash && entry.GetData().SequenceEqual(data))
                {
                    item = entry.Item;
                    return true;
                }

                index = entry.Next;
            }

            item = default;
            return false;
        }'''

PHT_OLD_3 = '''            ref Bucket bucket = ref GetBucketForHash(dataHash);

            if (bucket.InlineEntry.Data != null)
            {
                if (bucket.InlineEntry.Hash == dataHash && bucket.InlineEntry.GetData().SequenceEqual(dataSpan))
                {
                    item = bucket.InlineEntry.Item;
                    data = bucket.InlineEntry.Data;
                    return bucket.InlineEntry.IsPartial ? SearchResult.FoundPartial : SearchResult.FoundFull;
                }

                if (bucket.MoreEntries != null)
                {
                    foreach (Entry entry in bucket.MoreEntries)
                    {
                        if (entry.Hash == dataHash && entry.GetData().SequenceEqual(dataSpan))
                        {
                            item = entry.Item;
                            data = entry.Data;
                            return entry.IsPartial ? SearchResult.FoundPartial : SearchResult.FoundFull;
                        }
                    }
                }
            }

            return SearchResult.NotFound;
        }

        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): zero-allocation TryFindItem using InlineMappedDataAccessor.
        internal SearchResult TryFindItemMapped(scoped ref InlineMappedDataAccessor dataAccessor, int size, scoped ref T item, scoped ref byte[] data)
        {
            if (_count == 0)
            {
                return SearchResult.NotFound;
            }

            ReadOnlySpan<byte> dataSpan = dataAccessor.GetSpanAndHash(size, out uint dataHash);

            if (dataSpan.Length != size)
            {
                return SearchResult.NotFound;
            }

            ref Bucket bucket = ref GetBucketForHash(dataHash);

            if (bucket.InlineEntry.Data != null)
            {
                if (bucket.InlineEntry.Hash == dataHash && bucket.InlineEntry.GetData().SequenceEqual(dataSpan))
                {
                    item = bucket.InlineEntry.Item;
                    data = bucket.InlineEntry.Data;
                    return bucket.InlineEntry.IsPartial ? SearchResult.FoundPartial : SearchResult.FoundFull;
                }

                if (bucket.MoreEntries != null)
                {
                    foreach (Entry entry in bucket.MoreEntries)
                    {
                        if (entry.Hash == dataHash && entry.GetData().SequenceEqual(dataSpan))
                        {
                            item = entry.Item;
                            data = entry.Data;
                            return entry.IsPartial ? SearchResult.FoundPartial : SearchResult.FoundFull;
                        }
                    }
                }
            }

            return SearchResult.NotFound;
        }

        // RewindBox (adapt_shader_code_table_load): room for the entries a batch may add, so that the adds of the batch do
        // not rebuild the table at each power of two (each rebuild allocated the buckets and their lists again). The
        // caller ends the batch with TrimExcess.
        public void Reserve(int entries)
        {
            if (entries > 0)
            {
                int pow2Count = GetPow2Count(_count + entries);
                if (pow2Count > _buckets.Length)
                {
                    Rebuild(pow2Count);
                }
            }
        }

        // RewindBox (adapt_shader_code_table_load): back to the buckets of the count, when the batch added fewer entries
        // than reserved (data sharing their first bytes share one partial entry).
        public void TrimExcess()
        {
            if (_count == 0)
            {
                _buckets = [];
            }
            else if (GetPow2Count(_count) != _buckets.Length)
            {
                Rebuild(GetPow2Count(_count));
            }
        }

        /// <summary>
        /// Rebuilds the table for a new count.
        /// </summary>
        /// <param name="newPow2Count">New power of two count of the table</param>
        private void Rebuild(int newPow2Count)
        {
            Bucket[] newBuckets = new Bucket[newPow2Count];

            uint mask = (uint)newPow2Count - 1;

            for (int i = 0; i < _buckets.Length; i++)
            {
                ref Bucket bucket = ref _buckets[i];

                if (bucket.InlineEntry.Data != null)
                {
                    AddToBucket(ref newBuckets[(int)(bucket.InlineEntry.Hash & mask)], ref bucket.InlineEntry);

                    if (bucket.MoreEntries != null)
                    {
                        foreach (Entry entry in bucket.MoreEntries)
                        {
                            Entry entryCopy = entry;
                            AddToBucket(ref newBuckets[(int)(entry.Hash & mask)], ref entryCopy);
                        }
                    }
                }
            }

            _buckets = newBuckets;
        }

        /// <summary>
        /// Gets the bucket for a given hash.
        /// </summary>
        /// <param name="hash">Data hash</param>
        /// <returns>Bucket for the hash</returns>
        private ref Bucket GetBucketForHash(uint hash)
        {
            int index = (int)(hash & (_buckets.Length - 1));

            return ref _buckets[index];
        }'''

PHT_NEW_3 = '''            int index = _buckets[(int)(dataHash & (_buckets.Length - 1))];

            while (index != 0)
            {
                ref Entry entry = ref _entries[index - 1];

                if (entry.Hash == dataHash && entry.GetData().SequenceEqual(dataSpan))
                {
                    item = entry.Item;
                    data = entry.Data;
                    return entry.IsPartial ? SearchResult.FoundPartial : SearchResult.FoundFull;
                }

                index = entry.Next;
            }

            return SearchResult.NotFound;
        }

        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): zero-allocation TryFindItem using InlineMappedDataAccessor.
        internal SearchResult TryFindItemMapped(scoped ref InlineMappedDataAccessor dataAccessor, int size, scoped ref T item, scoped ref byte[] data)
        {
            if (_count == 0)
            {
                return SearchResult.NotFound;
            }

            ReadOnlySpan<byte> dataSpan = dataAccessor.GetSpanAndHash(size, out uint dataHash);

            if (dataSpan.Length != size)
            {
                return SearchResult.NotFound;
            }

            int index = _buckets[(int)(dataHash & (_buckets.Length - 1))];

            while (index != 0)
            {
                ref Entry entry = ref _entries[index - 1];

                if (entry.Hash == dataHash && entry.GetData().SequenceEqual(dataSpan))
                {
                    item = entry.Item;
                    data = entry.Data;
                    return entry.IsPartial ? SearchResult.FoundPartial : SearchResult.FoundFull;
                }

                index = entry.Next;
            }

            return SearchResult.NotFound;
        }

        // RewindBox (adapt_shader_code_table_load): room for the entries a batch may add, so that the adds of the batch do
        // not rebuild the bucket index at each power of two. Caller ends the batch with TrimExcess.
        public void Reserve(int entries)
        {
            if (entries > 0)
            {
                int pow2Count = GetPow2Count(_count + entries);
                if (pow2Count > _buckets.Length)
                {
                    RebuildBuckets(pow2Count);
                }
            }
        }

        // RewindBox (adapt_shader_code_table_load): back to the buckets of the count, when the batch added fewer entries
        // than reserved (data sharing their first bytes share one partial entry).
        public void TrimExcess()
        {
            if (_count == 0)
            {
                _buckets = [];
                _entries = [];
            }
            else
            {
                int targetBuckets = GetPow2Count(_count);
                if (targetBuckets != _buckets.Length)
                {
                    RebuildBuckets(targetBuckets);
                }

                if (_entries.Length > 8 && _entries.Length - _count > (_count >> 2))
                {
                    Array.Resize(ref _entries, _count);
                }
            }
        }

        /// <summary>
        /// Rebuilds the flat bucket index for a new power-of-two bucket count without reallocating entries.
        /// </summary>
        /// <param name="newPow2Count">New power of two count of the table</param>
        private void RebuildBuckets(int newPow2Count)
        {
            int[] newBuckets = new int[newPow2Count];
            uint mask = (uint)newPow2Count - 1;

            for (int i = 0; i < _count; i++)
            {
                ref Entry entry = ref _entries[i];
                int bucketIndex = (int)(entry.Hash & mask);
                entry.Next = newBuckets[bucketIndex];
                newBuckets[bucketIndex] = i + 1;
            }

            _buckets = newBuckets;
        }'''

# --- 7. HorizonStatic.cs (D19) ---

HS_OLD_1 = '''        internal static void HandlePlayReport(PlayReport report) =>
            new Thread(() => PlayReport?.Invoke(report))
            {
                Name = "HLE.PlayReportEvent",
                IsBackground = true,
                Priority = ThreadPriority.AboveNormal
            }.Start();'''

HS_NEW_1 = '''        // RewindBox (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable): expose subscriber check
        // and skip spawning an AboveNormal OS thread when no PlayReport listener is registered.
        internal static bool HasPlayReportHandlers => PlayReport != null;

        internal static void HandlePlayReport(PlayReport report)
        {
            Action<PlayReport> handler = PlayReport;
            if (handler == null)
            {
                return;
            }

            new Thread(() => handler(report))
            {
                Name = "HLE.PlayReportEvent",
                IsBackground = true,
                Priority = ThreadPriority.AboveNormal
            }.Start();
        }'''

# --- 8. PrepoService.cs (D19) ---

PREPO_OLD_1 = '''            StringBuilder builder = new();
            MessagePackObject deserializedReport = MessagePackSerializer.UnpackMessagePackObject(reportBuffer.ToArray());

            PlayReport playReport = new()
            {
                Kind = playReportKind,
                Room = gameRoom,
                ReportData = deserializedReport
            };

            builder.AppendLine();
            builder.AppendLine("PlayReport log:");
            builder.AppendLine($" Kind: {playReportKind}");

            // NOTE: Reports are stored internally and an event is signaled to transmit them.

            if (pid != 0)
            {
                builder.AppendLine($" Pid: {pid}");
                playReport.Pid = pid;
            }
            else
            {
                builder.AppendLine($" ApplicationId: {applicationId}");
                playReport.AppId = applicationId;
            }

            Result result = _arp.GetApplicationInstanceId(out ulong applicationInstanceId, pid);
            if (result.IsFailure)
            {
                return PrepoResult.InvalidPid;
            }

            _arp.GetApplicationLaunchProperty(out ApplicationLaunchProperty applicationLaunchProperty, applicationInstanceId).AbortOnFailure();

            playReport.Version = applicationLaunchProperty.Version;

            builder.AppendLine($" ApplicationVersion: {applicationLaunchProperty.Version}");

            if (!userId.IsNull)
            {
                builder.AppendLine($" UserId: {userId}");
                playReport.UserId = userId;
            }

            builder.AppendLine($" Room: {gameRoom}");
            builder.AppendLine($" Report: {MessagePackObjectFormatter.Format(deserializedReport)}");

            HorizonStatic.HandlePlayReport(playReport);

            Logger.Info?.Print(LogClass.ServicePrepo, builder.ToString());

            return Result.Success;'''

PREPO_NEW_1 = '''            Result result = _arp.GetApplicationInstanceId(out ulong applicationInstanceId, pid);
            if (result.IsFailure)
            {
                return PrepoResult.InvalidPid;
            }

            _arp.GetApplicationLaunchProperty(out ApplicationLaunchProperty applicationLaunchProperty, applicationInstanceId).AbortOnFailure();

            // RewindBox (adapt_unified_demote_unmap_inline_spirv_prepo_and_flat_hashtable): avoid unpacking huge
            // MessagePack play reports and dumping 400-625 KiB of formatted JSON to stderr during boot unless a
            // PlayReport handler or Debug logging is enabled; keep a concise 1-line Info summary.
            bool hasHandlers = HorizonStatic.HasPlayReportHandlers;
            bool debugLog = Logger.Debug != null;

            if (hasHandlers || debugLog)
            {
                MessagePackObject deserializedReport = MessagePackSerializer.UnpackMessagePackObject(reportBuffer.ToArray());

                if (hasHandlers)
                {
                    PlayReport playReport = new()
                    {
                        Kind = playReportKind,
                        Room = gameRoom,
                        ReportData = deserializedReport,
                        Version = applicationLaunchProperty.Version,
                    };

                    if (pid != 0)
                    {
                        playReport.Pid = pid;
                    }
                    else
                    {
                        playReport.AppId = applicationId;
                    }

                    if (!userId.IsNull)
                    {
                        playReport.UserId = userId;
                    }

                    HorizonStatic.HandlePlayReport(playReport);
                }

                if (debugLog)
                {
                    StringBuilder builder = new();
                    builder.AppendLine();
                    builder.AppendLine("PlayReport log:");
                    builder.AppendLine($" Kind: {playReportKind}");

                    if (pid != 0)
                    {
                        builder.AppendLine($" Pid: {pid}");
                    }
                    else
                    {
                        builder.AppendLine($" ApplicationId: {applicationId}");
                    }

                    builder.AppendLine($" ApplicationVersion: {applicationLaunchProperty.Version}");

                    if (!userId.IsNull)
                    {
                        builder.AppendLine($" UserId: {userId}");
                    }

                    builder.AppendLine($" Room: {gameRoom}");
                    builder.AppendLine($" Report: {MessagePackObjectFormatter.Format(deserializedReport)}");

                    Logger.Debug?.Print(LogClass.ServicePrepo, builder.ToString());
                }
            }

            Logger.Info?.Print(LogClass.ServicePrepo, $"PlayReport: Kind={playReportKind} Room={gameRoom} Version={applicationLaunchProperty.Version} Bytes={reportBuffer.Length}");

            return Result.Success;'''


def _check_baselines(source: Path):
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        assert actual == expected, f'{rel}: expected {expected}, got {actual}'


def apply(source: Path) -> list:
    _check_baselines(source)

    pm = source / PHYSICAL_MEMORY
    once(pm, PM_OLD_1, PM_NEW_1)

    buf = source / BUFFER
    once(buf, BUF_OLD_1, BUF_NEW_1)
    once(buf, BUF_OLD_2, BUF_NEW_2)
    once(
        buf,
        '        internal BufferStage LastModifiedStage = BufferStage.None;',
        '        internal BufferStage LastModifiedStage = BufferStage.None;\n'
        '        // RewindBox (Segment 77 P0 #2): play-time epoch of the last CPU ExternalFlush on this buffer (-1 if never).\n'
        '        private int _cpuFeedbackEpoch = -1;',
    )
    once(
        buf,
        '            LastModifiedStage = stage; // RewindBox (adapt_guest_flush_access_kind)',
        '            LastModifiedStage = stage; // RewindBox (adapt_guest_flush_access_kind)\n'
        '            BufferStage maskedStage = stage & BufferStage.StageMask;\n'
        '            if (maskedStage == BufferStage.Copy || maskedStage == BufferStage.Compute)\n'
        '            {\n'
        '                int feedbackEpoch = Volatile.Read(ref _cpuFeedbackEpoch);\n'
        '                if (feedbackEpoch >= 0 && _context.TextureUseEpoch - feedbackEpoch <= 10)\n'
        '                {\n'
        '                    _context.MarkPendingHotBufferFeedback();\n'
        '                }\n'
        '            }',
    )
    once(
        buf,
        '            BackingState.RecordFlush();',
        '            BackingState.RecordFlush();\n'
        '            Volatile.Write(ref _cpuFeedbackEpoch, _context.TextureUseEpoch);',
    )

    sh = source / SHADER
    once(sh, SHADER_OLD_1, SHADER_NEW_1)

    sc = source / SHADER_COLLECTION
    once(sc, SC_OLD_1, SC_NEW_1)

    dcl = source / DISK_CACHE_LOADER
    once(dcl, DCL_OLD_1, DCL_NEW_1)

    pht = source / PARTITION_HASH_TABLE
    once(pht, PHT_OLD_1, PHT_NEW_1)
    once(pht, PHT_OLD_2, PHT_NEW_2)
    once(pht, PHT_OLD_3, PHT_NEW_3)

    hs = source / HORIZON_STATIC
    once(hs, HS_OLD_1, HS_NEW_1)

    prepo = source / PREPO_SERVICE
    once(prepo, PREPO_OLD_1, PREPO_NEW_1)

    return [source / rel for rel in BASELINE]
