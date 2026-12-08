"""Lot 24: zero-alloc ShaderLookup + specialization MRU, bounded SOH MemoryStreamManager, TBDR draw auto-flush, hot alloc trims.

Derived directly from physical iPhone Segment 5 logs (IPA 900 fb5dcea53, Super Smash Bros. Ultimate):
1. gpuWork.shader (PD.Work.ShaderLookup): 2,800 lookups / 5 s allocating 3.3 MiB / 5 s in steady 60 FPS play
   (~1.2 KiB per hit) and 31-52 MiB / 5 s in bursts. Root causes:
   - ShaderCache._gpPrograms / _cpPrograms cached only a single CachedShaderProgram per ShaderAddresses / gpuVa;
     alternating specializations at the same address missed on every draw and fell back to full Maxwell bytecode
     binary-search hashing in PartitionedHashTable.
   - SmartDataAccessor allocated a new SortedList<int, HashState>() + keys[]/values[] per stage lookup and boxed
     struct ShaderCodeAccessor into IDataAccessor.
   - MemoryManager.GetSpanMapped allocated new byte[mappedSize] on every binary-search step when shader code
     crossed non-contiguous physical pages.
   Fix:
   - Cache (CachedShaderProgram Program, ShaderSpecializationList SpecList) per ShaderAddresses / gpuVa in
     ShaderCache; when guest code matches (zero-alloc MappedSequenceEqual) and only specialization changed,
     resolve directly in SpecList in O(1) with 0 bytes allocated.
   - Add stack-allocated InlineMappedDataAccessor (16-entry [InlineArray] hash cache, ArrayPool<byte>.Shared for
     fragmented ranges, zero boxing) + MemoryManager.TryGetContiguousSpanMapped / ReadMappedInto used by
     ShaderCacheHashTable and ComputeShaderCacheHashTable.
2. Managed LOH retention (904 MiB managed heap: gen2 483 MiB + LOH 379 MiB, 25-57 ms GC pauses):
   - MemoryStreamManager._shared used default new RecyclableMemoryStreamManager() (128 KiB LOH blocks, unlimited
     small and large free pools), permanently hoarding PPTC/font/stream 128 KiB blocks in LOH even after Dispose()
     and GC CompactOnce.
   - Configure BlockSize = 64 KiB (below the 85 KB LOH threshold -> compactable SOH), UseExponentialLargeBuffer =
     true, MaximumBufferSize = 4 MiB, MaximumSmallPoolFreeBytes = 4 MiB, MaximumLargePoolFreeBytes = 4 MiB.
3. Apple Silicon TBDR mid-pass render pass splits (fast flush mode 275/278 frames, 505 draw auto-flush / 5 s ->
   485 same framebuffer again after DrawIndexed):
   - In AutoFlushCounter.ShouldFlushDraw, raise the non-paced TBDR speculative mid-pass flush timer from 1.5 ms to
     6 ms (explicit sync waits still flush immediately via SyncManager, and inter-pass ShouldFlushAttachmentChange
     is unchanged).
4. Hot-path CPU / managed allocation trims:
   - MultiFenceHolder.HasAnyFence + BufferHolder.SetData fast-path skips 4x Stopwatch.GetTimestamp() + PD.Measure
     when writing to an idle host-mapped buffer (up to 104k BufferSetData calls / 5 s).
   - GPFifoDevice / GpuChannel / NvHostChannelDeviceFile: stackalloc + _wordPool.Rent for 4/6/8-int host wait &
     increment command buffers on every SubmitGpfifo (0 heap allocs per submit).
   - Syscall.ReplyAndReceive / ReplyAndReceiveWithUserBuffer: stackalloc int[handlesCount] (<= 64) and pooled
     ArrayPool<KSynchronizationObject>.Shared with try/finally cleanup (0 heap allocs per HLE server receive).

No physical device FPS, RAM, or GC pause claim until verified on an iPhone build. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

MEMORY_STREAM_MANAGER = 'src/Ryujinx.Common/Memory/MemoryStreamManager.cs'
GPU_MEMORY_MANAGER = 'src/Ryujinx.Graphics.Gpu/Memory/MemoryManager.cs'
PARTITION_HASH_TABLE = 'src/Ryujinx.Graphics.Gpu/Shader/HashTable/PartitionHashTable.cs'
PARTITIONED_HASH_TABLE = 'src/Ryujinx.Graphics.Gpu/Shader/HashTable/PartitionedHashTable.cs'
SHADER_CACHE_HASH_TABLE = 'src/Ryujinx.Graphics.Gpu/Shader/ShaderCacheHashTable.cs'
COMPUTE_SHADER_CACHE_HASH_TABLE = 'src/Ryujinx.Graphics.Gpu/Shader/ComputeShaderCacheHashTable.cs'
SHADER_CACHE = 'src/Ryujinx.Graphics.Gpu/Shader/ShaderCache.cs'
MULTI_FENCE_HOLDER = 'src/Ryujinx.Graphics.Vulkan/MultiFenceHolder.cs'
BUFFER_HOLDER = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
AUTO_FLUSH_COUNTER = 'src/Ryujinx.Graphics.Vulkan/AutoFlushCounter.cs'
GPFIFO_DEVICE = 'src/Ryujinx.Graphics.Gpu/Engine/GPFifo/GPFifoDevice.cs'
GPU_CHANNEL = 'src/Ryujinx.Graphics.Gpu/GpuChannel.cs'
NV_HOST_CHANNEL = 'src/Ryujinx.HLE/HOS/Services/Nv/NvDrvServices/NvHostChannel/NvHostChannelDeviceFile.cs'
SYSCALL = 'src/Ryujinx.HLE/HOS/Kernel/SupervisorCall/Syscall.cs'

NEW_UPSTREAM_HLE = (MEMORY_STREAM_MANAGER,)

BASELINE = {
    MEMORY_STREAM_MANAGER: '9570898385eca429b43d038f489467ddc343674b6e343fbc34bc587e77389bab',
    GPU_MEMORY_MANAGER: '33e91976e5f2efbae5d40efef900b2b4c016902fffcb2722912142ed9b4c9c9e',
    PARTITION_HASH_TABLE: '30f81c89c31e071e0e38aaa36aff3fa0ec43f367cf5277de61d599e1ec1682f1',
    PARTITIONED_HASH_TABLE: '1577665b8536644cc8e0d0fee7a9038152f116e10ba1a4cf11b04e7c096e1a80',
    SHADER_CACHE_HASH_TABLE: '98f5d598cafb7c132f8971a84b57caef26fedf74fe67f7394461dbafe4d83d06',
    COMPUTE_SHADER_CACHE_HASH_TABLE: '6d16874e4b6099a4db8b57cae0f64802592c1d25b0ad7dfcfd525d5c456376a4',
    SHADER_CACHE: '14a32719c1daeb4a34372299485418f6216d85a5dadbaca6d8e9de0062913836',
    MULTI_FENCE_HOLDER: '0223a60c4be35afac30ba6d6f1f14bd317be7b19bca9d04b231c822c21c59d5f',
    BUFFER_HOLDER: 'eec79188347c1e89fb1a9e248d84d1275074276a2bff88483aab00aa9fd3644e',
    AUTO_FLUSH_COUNTER: 'f57f210071235b5a9217c24ddec9439fa3d9e8a38769af5047c693eb747df98d',
    GPFIFO_DEVICE: 'dd5d92810942d4c88e331ff6e8c8048395513079dea47aa123677adea9927fd6',
    GPU_CHANNEL: 'd470e989097361ca292bd008f4516d4f43f1294f36d739226ea64d15a31787eb',
    NV_HOST_CHANNEL: 'b6396dabeaf88fb7cd04a1f6fc244cf3e6bc7670b0d00eba9fd7017c5af8dd6e',
    SYSCALL: 'dfdaba926729f17ba7169bad376abbcf1ea7c400c5bda5bcc817bab687fcdff9',
}

# 1. src/Ryujinx.Common/Memory/MemoryStreamManager.cs
MSM_OLD = '''        private static readonly RecyclableMemoryStreamManager _shared = new();
'''

MSM_NEW = '''        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): 64 KiB blocks stay below the 85 KB LOH threshold
        // (compactable SOH instead of pinned LOH) and bounded free pools stop PPTC loads and transient streams from
        // hoarding hundreds of MiB of LOH blocks for the lifetime of the process.
        private static readonly RecyclableMemoryStreamManager _shared = new(
            new RecyclableMemoryStreamManager.Options
            {
                BlockSize = 64 * 1024,
                LargeBufferMultiple = 64 * 1024,
                MaximumBufferSize = 4 * 1024 * 1024,
                UseExponentialLargeBuffer = true,
                MaximumSmallPoolFreeBytes = 4 * 1024 * 1024,
                MaximumLargePoolFreeBytes = 4 * 1024 * 1024,
            });
'''

# 2. src/Ryujinx.Graphics.Gpu/Memory/MemoryManager.cs
MM_MAPPED_OLD = '''            else
            {
                PD.Count(PD.Counter.ReadCopies);
                PD.Count(PD.Counter.ReadCopyBytes, mappedSize);
                Span<byte> data = new byte[mappedSize];

                ReadImpl(va, data, tracked);

                return data;
            }
        }
'''

MM_MAPPED_NEW = '''            else
            {
                PD.Count(PD.Counter.ReadCopies);
                PD.Count(PD.Counter.ReadCopyBytes, mappedSize);
                Span<byte> data = new byte[mappedSize];

                ReadImpl(va, data, tracked);

                return data;
            }
        }

        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): zero-alloc companion to GetSpanMapped for
        // PartitionedHashTable lookups. Returns true with a direct physical span when contiguous (or empty/unmapped);
        // returns false with mappedSize > 0 when pages are physically fragmented so the caller can read into a pooled buffer.
        internal bool TryGetContiguousSpanMapped(ulong va, int size, out ReadOnlySpan<byte> span, out int mappedSize)
        {
            if (size <= 0)
            {
                span = ReadOnlySpan<byte>.Empty;
                mappedSize = 0;
                return true;
            }

            if (!ValidateAddress(va) || !IsMappedOnPhysical(va))
            {
                span = ReadOnlySpan<byte>.Empty;
                mappedSize = 0;
                return true;
            }

            bool isContiguous = true;
            ulong endVa = va + (ulong)size;
            ulong endVaAligned = (endVa + PageMask) & ~PageMask;
            ulong currentVa = va & ~PageMask;

            int pages = (int)((endVaAligned - currentVa) / PageSize);

            for (int page = 0; page < pages - 1; page++)
            {
                ulong nextVa = currentVa + PageSize;
                ulong nextPa = Translate(nextVa);

                if (!ValidateAddress(nextVa) || !IsMappedOnPhysical(nextVa))
                {
                    break;
                }

                if (Translate(currentVa) + PageSize != nextPa)
                {
                    isContiguous = false;
                }

                currentVa += PageSize;
            }

            currentVa += PageSize;

            if (currentVa > endVa)
            {
                currentVa = endVa;
            }

            mappedSize = (int)(currentVa - va);

            if (isContiguous)
            {
                (PhysicalMemory physicalMemory, ulong address) = TranslateWithPhysicalMemory(va);
                span = physicalMemory.GetSpan(address, mappedSize, false);
                return true;
            }

            span = ReadOnlySpan<byte>.Empty;
            return false;
        }

        internal void ReadMappedInto(ulong va, Span<byte> data)
        {
            ReadImpl(va, data, tracked: false);
        }
'''

# 3. src/Ryujinx.Graphics.Gpu/Shader/HashTable/PartitionHashTable.cs
PHT_FIND_OLD = '''            return SearchResult.NotFound;
        }

        // RewindBox (adapt_shader_code_table_load): room for the entries a batch may add, so that the adds of the batch do
'''

PHT_FIND_NEW = '''            return SearchResult.NotFound;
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
'''

# 4. src/Ryujinx.Graphics.Gpu/Shader/HashTable/PartitionedHashTable.cs
PDHT_USING_OLD = '''using System;
using System.Collections.Generic;
using System.Diagnostics;

namespace Ryujinx.Graphics.Gpu.Shader.HashTable
{
'''

PDHT_USING_NEW = '''using Ryujinx.Graphics.Gpu.Memory;
using System;
using System.Buffers;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.CompilerServices;

namespace Ryujinx.Graphics.Gpu.Shader.HashTable
{
    // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): stack-allocated SmartDataAccessor for GPU mapped shader
    // code lookups. Eliminates per-stage SortedList<int, HashState>, struct IDataAccessor boxing, and fragmented
    // GetSpanMapped byte[] heap allocations during PartitionedHashTable binary searches.
    internal ref struct InlineMappedDataAccessor
    {
        private const int MaxCachedHashes = 16;

        [InlineArray(MaxCachedHashes)]
        private struct CachedSizesBuffer
        {
            private int _element0;
        }

        [InlineArray(MaxCachedHashes)]
        private struct CachedStatesBuffer
        {
            private HashState _element0;
        }

        private readonly MemoryManager _memoryManager;
        private readonly ulong _baseAddress;
        private ReadOnlySpan<byte> _data;
        private byte[] _rentedBuffer;
        private int _rentedValidLength;
        private CachedSizesBuffer _cachedSizes;
        private CachedStatesBuffer _cachedStates;
        private int _cachedCount;

        public InlineMappedDataAccessor(MemoryManager memoryManager, ulong baseAddress)
        {
            _memoryManager = memoryManager;
            _baseAddress = baseAddress;
            _data = ReadOnlySpan<byte>.Empty;
            _rentedBuffer = null;
            _rentedValidLength = 0;
            _cachedSizes = default;
            _cachedStates = default;
            _cachedCount = 0;
        }

        public ReadOnlySpan<byte> GetSpan(int length)
        {
            if (_data.Length < length)
            {
                if (_memoryManager.TryGetContiguousSpanMapped(_baseAddress, length, out ReadOnlySpan<byte> contiguous, out int mappedSize))
                {
                    _data = contiguous;
                }
                else if (mappedSize > 0)
                {
                    if (_rentedBuffer == null || _rentedBuffer.Length < mappedSize)
                    {
                        byte[] next = ArrayPool<byte>.Shared.Rent(mappedSize);
                        if (_rentedBuffer != null)
                        {
                            if (_rentedValidLength > 0)
                            {
                                _rentedBuffer.AsSpan(0, _rentedValidLength).CopyTo(next);
                            }

                            ArrayPool<byte>.Shared.Return(_rentedBuffer);
                        }

                        _rentedBuffer = next;
                    }

                    if (mappedSize > _rentedValidLength)
                    {
                        _memoryManager.ReadMappedInto(
                            _baseAddress + (ulong)_rentedValidLength,
                            _rentedBuffer.AsSpan(_rentedValidLength, mappedSize - _rentedValidLength));
                        _rentedValidLength = mappedSize;
                    }

                    _data = _rentedBuffer.AsSpan(0, mappedSize);
                }
                else
                {
                    _data = ReadOnlySpan<byte>.Empty;
                }
            }
            else if (_data.Length > length)
            {
                return _data[..length];
            }

            return _data;
        }

        public ReadOnlySpan<byte> GetSpanAndHash(int length, out uint hash)
        {
            ReadOnlySpan<byte> data = GetSpan(length);
            hash = data.Length == length ? CalcHashCached(data) : 0;
            return data;
        }

        private uint CalcHashCached(ReadOnlySpan<byte> data)
        {
            int bestSize = -1;
            HashState state = default;

            for (int i = 0; i < _cachedCount; i++)
            {
                int cachedHashSize = _cachedSizes[i];
                if (cachedHashSize < data.Length && cachedHashSize > bestSize)
                {
                    bestSize = cachedHashSize;
                    state = _cachedStates[i];
                }
            }

            if (bestSize < 0)
            {
                state = new HashState();
                state.Initialize();
            }

            state.Continue(data);
            int alignedLen = data.Length & ~7;

            bool updated = false;
            for (int i = 0; i < _cachedCount; i++)
            {
                if (_cachedSizes[i] == alignedLen)
                {
                    _cachedStates[i] = state;
                    updated = true;
                    break;
                }
            }

            if (!updated && _cachedCount < MaxCachedHashes)
            {
                int idx = _cachedCount++;
                _cachedSizes[idx] = alignedLen;
                _cachedStates[idx] = state;
            }

            return state.Finalize(data);
        }

        public void Dispose()
        {
            if (_rentedBuffer != null)
            {
                ArrayPool<byte>.Shared.Return(_rentedBuffer);
                _rentedBuffer = null;
                _rentedValidLength = 0;
            }
        }
    }
'''

PDHT_ENTRY_OLD = '''            public PartitionHashTable<T>.SearchResult TryFindItem(scoped ref SmartDataAccessor dataAccessor, scoped ref T item, scoped ref byte[] data)
            {
                return _table.TryFindItem(ref dataAccessor, Size, ref item, ref data);
            }
'''

PDHT_ENTRY_NEW = '''            public PartitionHashTable<T>.SearchResult TryFindItem(scoped ref SmartDataAccessor dataAccessor, scoped ref T item, scoped ref byte[] data)
            {
                return _table.TryFindItem(ref dataAccessor, Size, ref item, ref data);
            }

            internal PartitionHashTable<T>.SearchResult TryFindItemMapped(scoped ref InlineMappedDataAccessor dataAccessor, scoped ref T item, scoped ref byte[] data)
            {
                return _table.TryFindItemMapped(ref dataAccessor, Size, ref item, ref data);
            }
'''

PDHT_FIND_OLD = '''            data = null;
            return false;
        }
    }
}
'''

PDHT_FIND_NEW = '''            data = null;
            return false;
        }

        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): zero-allocation GPU mapped lookup.
        internal bool TryFindItemMapped(MemoryManager memoryManager, ulong baseAddress, out T item, out byte[] data)
        {
            InlineMappedDataAccessor sda = new(memoryManager, baseAddress);

            try
            {
                item = default;
                data = null;

                int left = 0;
                int right = _sizeTable.Count;

                while (left != right)
                {
                    int index = left + ((right - left) >> 1);

                    PartitionHashTable<T>.SearchResult result = _sizeTable[index].TryFindItemMapped(ref sda, ref item, ref data);

                    if (result == PartitionHashTable<T>.SearchResult.FoundFull)
                    {
                        return true;
                    }

                    if (result == PartitionHashTable<T>.SearchResult.NotFound)
                    {
                        right = index;
                    }
                    else /* if (result == PartitionHashTable<T>.SearchResult.FoundPartial) */
                    {
                        left = index + 1;
                    }
                }

                data = null;
                return false;
            }
            finally
            {
                sda.Dispose();
            }
        }
    }
}
'''

# 5. src/Ryujinx.Graphics.Gpu/Shader/ShaderCacheHashTable.cs
SCHT_IDCACHE_OLD = '''            public readonly bool TryFind(IDataAccessor dataAccessor, out int id, out byte[] data)
            {
                return _cache.TryFindItem(dataAccessor, out id, out data);
            }
'''

SCHT_IDCACHE_NEW = '''            public readonly bool TryFind(IDataAccessor dataAccessor, out int id, out byte[] data)
            {
                return _cache.TryFindItem(dataAccessor, out id, out data);
            }

            public readonly bool TryFindMapped(MemoryManager memoryManager, ulong baseAddress, out int id, out byte[] data)
            {
                return _cache.TryFindItemMapped(memoryManager, baseAddress, out id, out data);
            }
'''

SCHT_ADD_OLD = '''        public void Add(CachedShaderProgram program)
        {
            IdTable idTable = new();

            foreach (CachedShaderStage shader in program.Shaders)
            {
                if (shader == null)
                {
                    continue;
                }

                if (shader.Info != null)
                {
                    switch (shader.Info.Stage)
                    {
                        case ShaderStage.Vertex:
                            idTable.VertexBId = _vertexBCache.Add(shader.Code);
                            break;
                        case ShaderStage.TessellationControl:
                            idTable.TessControlId = _tessControlCache.Add(shader.Code);
                            break;
                        case ShaderStage.TessellationEvaluation:
                            idTable.TessEvaluationId = _tessEvaluationCache.Add(shader.Code);
                            break;
                        case ShaderStage.Geometry:
                            idTable.GeometryId = _geometryCache.Add(shader.Code);
                            break;
                        case ShaderStage.Fragment:
                            idTable.FragmentId = _fragmentCache.Add(shader.Code);
                            break;
                    }
                }
                else
                {
                    idTable.VertexAId = _vertexACache.Add(shader.Code);
                }
            }

            if (!_shaderPrograms.TryGetValue(idTable, out ShaderSpecializationList specList))
            {
                specList = [];
                _shaderPrograms.Add(idTable, specList);
            }

            specList.Add(program);
        }
'''

SCHT_ADD_NEW = '''        public void Add(CachedShaderProgram program)
        {
            AddAndGetSpecList(program);
        }

        internal ShaderSpecializationList AddAndGetSpecList(CachedShaderProgram program)
        {
            IdTable idTable = new();

            foreach (CachedShaderStage shader in program.Shaders)
            {
                if (shader == null)
                {
                    continue;
                }

                if (shader.Info != null)
                {
                    switch (shader.Info.Stage)
                    {
                        case ShaderStage.Vertex:
                            idTable.VertexBId = _vertexBCache.Add(shader.Code);
                            break;
                        case ShaderStage.TessellationControl:
                            idTable.TessControlId = _tessControlCache.Add(shader.Code);
                            break;
                        case ShaderStage.TessellationEvaluation:
                            idTable.TessEvaluationId = _tessEvaluationCache.Add(shader.Code);
                            break;
                        case ShaderStage.Geometry:
                            idTable.GeometryId = _geometryCache.Add(shader.Code);
                            break;
                        case ShaderStage.Fragment:
                            idTable.FragmentId = _fragmentCache.Add(shader.Code);
                            break;
                    }
                }
                else
                {
                    idTable.VertexAId = _vertexACache.Add(shader.Code);
                }
            }

            if (!_shaderPrograms.TryGetValue(idTable, out ShaderSpecializationList specList))
            {
                specList = [];
                _shaderPrograms.Add(idTable, specList);
            }

            specList.Add(program);
            return specList;
        }
'''

SCHT_TRYFIND_OLD = '''        public bool TryFind(
            GpuChannel channel,
            ref GpuChannelPoolState poolState,
            ref GpuChannelGraphicsState graphicsState,
            ShaderAddresses addresses,
            out CachedShaderProgram program,
            out CachedGraphicsGuestCode guestCode)
        {
            MemoryManager memoryManager = channel.MemoryManager;
            IdTable idTable = new();
            guestCode = new CachedGraphicsGuestCode();

            program = null;

            bool found = TryGetId(_vertexACache, memoryManager, addresses.VertexA, out idTable.VertexAId, out guestCode.VertexACode);
            found &= TryGetId(_vertexBCache, memoryManager, addresses.VertexB, out idTable.VertexBId, out guestCode.VertexBCode);
            found &= TryGetId(_tessControlCache, memoryManager, addresses.TessControl, out idTable.TessControlId, out guestCode.TessControlCode);
            found &= TryGetId(_tessEvaluationCache, memoryManager, addresses.TessEvaluation, out idTable.TessEvaluationId, out guestCode.TessEvaluationCode);
            found &= TryGetId(_geometryCache, memoryManager, addresses.Geometry, out idTable.GeometryId, out guestCode.GeometryCode);
            found &= TryGetId(_fragmentCache, memoryManager, addresses.Fragment, out idTable.FragmentId, out guestCode.FragmentCode);

            if (found && _shaderPrograms.TryGetValue(idTable, out ShaderSpecializationList specList))
            {
                return specList.TryFindForGraphics(channel, ref poolState, ref graphicsState, out program);
            }

            return false;
        }

        /// <summary>
        /// Tries to get the ID of a single cached shader stage.
        /// </summary>
        /// <param name="idCache">ID cache of the stage</param>
        /// <param name="memoryManager">GPU memory manager</param>
        /// <param name="baseAddress">Base address of the shader</param>
        /// <param name="id">ID, if found</param>
        /// <param name="data">Cached guest code, if found</param>
        /// <returns>True if a cached shader is found, false otherwise</returns>
        private static bool TryGetId(IdCache idCache, MemoryManager memoryManager, ulong baseAddress, out int id, out byte[] data)
        {
            if (baseAddress == 0)
            {
                id = 0;
                data = null;
                return true;
            }

            ShaderCodeAccessor codeAccessor = new(memoryManager, baseAddress);
            return idCache.TryFind(codeAccessor, out id, out data);
        }
'''

SCHT_TRYFIND_NEW = '''        public bool TryFind(
            GpuChannel channel,
            ref GpuChannelPoolState poolState,
            ref GpuChannelGraphicsState graphicsState,
            ShaderAddresses addresses,
            out CachedShaderProgram program,
            out CachedGraphicsGuestCode guestCode)
        {
            return TryFind(channel, ref poolState, ref graphicsState, addresses, out program, out guestCode, out _);
        }

        internal bool TryFind(
            GpuChannel channel,
            ref GpuChannelPoolState poolState,
            ref GpuChannelGraphicsState graphicsState,
            ShaderAddresses addresses,
            out CachedShaderProgram program,
            out CachedGraphicsGuestCode guestCode,
            out ShaderSpecializationList specList)
        {
            MemoryManager memoryManager = channel.MemoryManager;
            IdTable idTable = new();
            guestCode = new CachedGraphicsGuestCode();

            program = null;
            specList = null;

            bool found = TryGetId(_vertexACache, memoryManager, addresses.VertexA, out idTable.VertexAId, out guestCode.VertexACode);
            found &= TryGetId(_vertexBCache, memoryManager, addresses.VertexB, out idTable.VertexBId, out guestCode.VertexBCode);
            found &= TryGetId(_tessControlCache, memoryManager, addresses.TessControl, out idTable.TessControlId, out guestCode.TessControlCode);
            found &= TryGetId(_tessEvaluationCache, memoryManager, addresses.TessEvaluation, out idTable.TessEvaluationId, out guestCode.TessEvaluationCode);
            found &= TryGetId(_geometryCache, memoryManager, addresses.Geometry, out idTable.GeometryId, out guestCode.GeometryCode);
            found &= TryGetId(_fragmentCache, memoryManager, addresses.Fragment, out idTable.FragmentId, out guestCode.FragmentCode);

            if (found && _shaderPrograms.TryGetValue(idTable, out specList))
            {
                return specList.TryFindForGraphics(channel, ref poolState, ref graphicsState, out program);
            }

            return false;
        }

        /// <summary>
        /// Tries to get the ID of a single cached shader stage.
        /// </summary>
        /// <param name="idCache">ID cache of the stage</param>
        /// <param name="memoryManager">GPU memory manager</param>
        /// <param name="baseAddress">Base address of the shader</param>
        /// <param name="id">ID, if found</param>
        /// <param name="data">Cached guest code, if found</param>
        /// <returns>True if a cached shader is found, false otherwise</returns>
        private static bool TryGetId(IdCache idCache, MemoryManager memoryManager, ulong baseAddress, out int id, out byte[] data)
        {
            if (baseAddress == 0)
            {
                id = 0;
                data = null;
                return true;
            }

            return idCache.TryFindMapped(memoryManager, baseAddress, out id, out data);
        }
'''

# 6. src/Ryujinx.Graphics.Gpu/Shader/ComputeShaderCacheHashTable.cs
CSCHT_ADD_OLD = '''        public void Add(CachedShaderProgram program)
        {
            ShaderSpecializationList specList = _cache.GetOrAdd(program.Shaders[0].Code, []);
            specList.Add(program);
            _shaderPrograms.Add(program);
        }
'''

CSCHT_ADD_NEW = '''        public void Add(CachedShaderProgram program)
        {
            AddAndGetSpecList(program);
        }

        internal ShaderSpecializationList AddAndGetSpecList(CachedShaderProgram program)
        {
            ShaderSpecializationList specList = _cache.GetOrAdd(program.Shaders[0].Code, []);
            specList.Add(program);
            _shaderPrograms.Add(program);
            return specList;
        }
'''

CSCHT_FIND_OLD = '''        public bool TryFind(
            GpuChannel channel,
            GpuChannelPoolState poolState,
            GpuChannelComputeState computeState,
            ulong gpuVa,
            out CachedShaderProgram program,
            out byte[] cachedGuestCode)
        {
            program = null;
            ShaderCodeAccessor codeAccessor = new(channel.MemoryManager, gpuVa);
            bool hasSpecList = _cache.TryFindItem(codeAccessor, out ShaderSpecializationList specList, out cachedGuestCode);

            return hasSpecList && specList.TryFindForCompute(channel, poolState, computeState, out program);
        }
'''

CSCHT_FIND_NEW = '''        public bool TryFind(
            GpuChannel channel,
            GpuChannelPoolState poolState,
            GpuChannelComputeState computeState,
            ulong gpuVa,
            out CachedShaderProgram program,
            out byte[] cachedGuestCode)
        {
            return TryFind(channel, poolState, computeState, gpuVa, out program, out cachedGuestCode, out _);
        }

        internal bool TryFind(
            GpuChannel channel,
            GpuChannelPoolState poolState,
            GpuChannelComputeState computeState,
            ulong gpuVa,
            out CachedShaderProgram program,
            out byte[] cachedGuestCode,
            out ShaderSpecializationList specList)
        {
            program = null;
            bool hasSpecList = _cache.TryFindItemMapped(channel.MemoryManager, gpuVa, out specList, out cachedGuestCode);

            return hasSpecList && specList.TryFindForCompute(channel, poolState, computeState, out program);
        }
'''

# 7. src/Ryujinx.Graphics.Gpu/Shader/ShaderCache.cs
SC_FIELDS_OLD = '''        private readonly Dictionary<ulong, CachedShaderProgram> _cpPrograms;
        private readonly Dictionary<ShaderAddresses, CachedShaderProgram> _gpPrograms;
'''

SC_FIELDS_NEW = '''        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): retain the specialization list alongside the MRU
        // program so alternating specializations at the same guest code addresses resolve in O(1) with 0 allocations.
        private readonly Dictionary<ulong, (CachedShaderProgram Program, ShaderSpecializationList SpecList)> _cpPrograms;
        private readonly Dictionary<ShaderAddresses, (CachedShaderProgram Program, ShaderSpecializationList SpecList)> _gpPrograms;
'''

SC_CTOR_OLD = '''            _cpPrograms = new Dictionary<ulong, CachedShaderProgram>();
            _gpPrograms = new Dictionary<ShaderAddresses, CachedShaderProgram>();
'''

SC_CTOR_NEW = '''            _cpPrograms = new Dictionary<ulong, (CachedShaderProgram Program, ShaderSpecializationList SpecList)>();
            _gpPrograms = new Dictionary<ShaderAddresses, (CachedShaderProgram Program, ShaderSpecializationList SpecList)>();
'''

SC_GET_CP_OLD = '''            if (_cpPrograms.TryGetValue(gpuVa, out CachedShaderProgram cpShader) && IsShaderEqual(channel, poolState, computeState, cpShader, gpuVa))
            {
                return cpShader;
            }

            using var gpuWork = PD.Track(PD.Work.ShaderLookup);

            if (_computeShaderCache.TryFind(channel, poolState, computeState, gpuVa, out cpShader, out byte[] cachedGuestCode))
            {
                _cpPrograms[gpuVa] = cpShader;
                return cpShader;
            }
'''

SC_GET_CP_NEW = '''            if (_cpPrograms.TryGetValue(gpuVa, out var cachedCp) && IsShaderEqual(channel.MemoryManager, cachedCp.Program.Shaders[0], gpuVa))
            {
                if (cachedCp.Program.SpecializationState.MatchesCompute(channel, ref poolState, computeState, true))
                {
                    return cachedCp.Program;
                }

                if (cachedCp.SpecList != null && cachedCp.SpecList.TryFindForCompute(channel, poolState, computeState, out CachedShaderProgram matchedCp))
                {
                    _cpPrograms[gpuVa] = (matchedCp, cachedCp.SpecList);
                    return matchedCp;
                }
            }

            using var gpuWork = PD.Track(PD.Work.ShaderLookup);

            if (_computeShaderCache.TryFind(channel, poolState, computeState, gpuVa, out CachedShaderProgram cpShader, out byte[] cachedGuestCode, out ShaderSpecializationList cpSpecList))
            {
                _cpPrograms[gpuVa] = (cpShader, cpSpecList);
                return cpShader;
            }
'''

SC_ADD_CP_OLD = '''            _computeShaderCache.Add(cpShader);
            EnqueueProgramToSave(cpShader, hostProgram, shaderSourcesArray);
            _cpPrograms[gpuVa] = cpShader;
'''

SC_ADD_CP_NEW = '''            ShaderSpecializationList addedCpSpecList = _computeShaderCache.AddAndGetSpecList(cpShader);
            EnqueueProgramToSave(cpShader, hostProgram, shaderSourcesArray);
            _cpPrograms[gpuVa] = (cpShader, addedCpSpecList);
'''

SC_GET_GP_OLD = '''            if (_gpPrograms.TryGetValue(addresses, out CachedShaderProgram gpShaders) && IsShaderEqual(channel, ref poolState, ref graphicsState, gpShaders, addresses))
            {
                return gpShaders;
            }

            using var gpuWork = PD.Track(PD.Work.ShaderLookup);

            if (_graphicsShaderCache.TryFind(channel, ref poolState, ref graphicsState, addresses, out gpShaders, out CachedGraphicsGuestCode cachedGuestCode))
            {
                _gpPrograms[addresses] = gpShaders;
                return gpShaders;
            }
'''

SC_GET_GP_NEW = '''            if (_gpPrograms.TryGetValue(addresses, out var cachedGp) && IsGraphicsShaderCodeEqual(channel.MemoryManager, cachedGp.Program, addresses))
            {
                if (MatchesGraphicsSpecialization(channel, ref poolState, ref graphicsState, cachedGp.Program))
                {
                    return cachedGp.Program;
                }

                if (cachedGp.SpecList != null && cachedGp.SpecList.TryFindForGraphics(channel, ref poolState, ref graphicsState, out CachedShaderProgram matchedGp))
                {
                    _gpPrograms[addresses] = (matchedGp, cachedGp.SpecList);
                    return matchedGp;
                }
            }

            using var gpuWork = PD.Track(PD.Work.ShaderLookup);

            if (_graphicsShaderCache.TryFind(channel, ref poolState, ref graphicsState, addresses, out CachedShaderProgram gpShaders, out CachedGraphicsGuestCode cachedGuestCode, out ShaderSpecializationList gpSpecList))
            {
                _gpPrograms[addresses] = (gpShaders, gpSpecList);
                return gpShaders;
            }
'''

SC_ADD_GP_OLD = '''            _graphicsShaderCache.Add(gpShaders);

            // We don't currently support caching shaders that have been converted to compute.
            if (vertexAsCompute == null)
            {
                EnqueueProgramToSave(gpShaders, hostProgram, shaderSourcesArray);
            }

            _gpPrograms[addresses] = gpShaders;
'''

SC_ADD_GP_NEW = '''            ShaderSpecializationList addedGpSpecList = _graphicsShaderCache.AddAndGetSpecList(gpShaders);

            // We don't currently support caching shaders that have been converted to compute.
            if (vertexAsCompute == null)
            {
                EnqueueProgramToSave(gpShaders, hostProgram, shaderSourcesArray);
            }

            _gpPrograms[addresses] = (gpShaders, addedGpSpecList);
'''

SC_EQUAL_OLD = '''        private static bool IsShaderEqual(
            GpuChannel channel,
            ref GpuChannelPoolState poolState,
            ref GpuChannelGraphicsState graphicsState,
            CachedShaderProgram gpShaders,
            ShaderAddresses addresses)
        {
            ReadOnlySpan<ulong> addressesSpan = addresses.AsSpan();

            for (int stageIndex = 0; stageIndex < gpShaders.Shaders.Length; stageIndex++)
            {
                CachedShaderStage shader = gpShaders.Shaders[stageIndex];

                ulong gpuVa = addressesSpan[stageIndex];

                if (!IsShaderEqual(channel.MemoryManager, shader, gpuVa))
                {
                    return false;
                }
            }

            bool vertexAsCompute = gpShaders.VertexAsCompute != null;
            bool usesDrawParameters = gpShaders.Shaders[1]?.Info.UsesDrawParameters ?? false;

            return gpShaders.SpecializationState.MatchesGraphics(
                channel,
                ref poolState,
                ref graphicsState,
                vertexAsCompute,
                usesDrawParameters,
                checkTextures: true);
        }
'''

SC_EQUAL_NEW = '''        private static bool IsGraphicsShaderCodeEqual(MemoryManager memoryManager, CachedShaderProgram gpShaders, ShaderAddresses addresses)
        {
            ReadOnlySpan<ulong> addressesSpan = addresses.AsSpan();

            for (int stageIndex = 0; stageIndex < gpShaders.Shaders.Length; stageIndex++)
            {
                CachedShaderStage shader = gpShaders.Shaders[stageIndex];

                ulong gpuVa = addressesSpan[stageIndex];

                if (!IsShaderEqual(memoryManager, shader, gpuVa))
                {
                    return false;
                }
            }

            return true;
        }

        private static bool MatchesGraphicsSpecialization(
            GpuChannel channel,
            ref GpuChannelPoolState poolState,
            ref GpuChannelGraphicsState graphicsState,
            CachedShaderProgram gpShaders)
        {
            bool vertexAsCompute = gpShaders.VertexAsCompute != null;
            bool usesDrawParameters = gpShaders.Shaders[1]?.Info.UsesDrawParameters ?? false;

            return gpShaders.SpecializationState.MatchesGraphics(
                channel,
                ref poolState,
                ref graphicsState,
                vertexAsCompute,
                usesDrawParameters,
                checkTextures: true);
        }
'''

# 8. src/Ryujinx.Graphics.Vulkan/MultiFenceHolder.cs
MFH_OLD = '''        public bool HasFence(int cbIndex)
        {
            return Fences[cbIndex] != null;
        }
'''

MFH_NEW = '''        public bool HasFence(int cbIndex)
        {
            return Fences[cbIndex] != null;
        }

        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): O(1) idle check for BufferHolder.SetData.
        public bool HasAnyFence => Volatile.Read(ref _fenceMask) != 0;
'''

# 9. src/Ryujinx.Graphics.Vulkan/BufferHolder.cs
BH_OLD = '''                if (!needsFlush)
                {
                    WaitForFences(offset, dataSize);

                    data[..dataSize].CopyTo(new Span<byte>((void*)(_map + offset), dataSize));
'''

BH_NEW = '''                if (!needsFlush)
                {
                    if (_waitable.HasAnyFence)
                    {
                        WaitForFences(offset, dataSize);
                    }

                    data[..dataSize].CopyTo(new Span<byte>((void*)(_map + offset), dataSize));
'''

# 10. src/Ryujinx.Graphics.Vulkan/AutoFlushCounter.cs
AFC_TIMER_OLD = '''        private readonly static long _pacedFramebufferFlushTimer = Stopwatch.Frequency * 6 / 1000;
        private readonly static long _pacedDrawFlushTimer = Stopwatch.Frequency * 12 / 1000;
'''

AFC_TIMER_NEW = '''        private readonly static long _pacedFramebufferFlushTimer = Stopwatch.Frequency * 6 / 1000;
        private readonly static long _pacedDrawFlushTimer = Stopwatch.Frequency * 12 / 1000;
        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): on TBDR GPUs (Apple Silicon), speculative
        // mid-pass draw auto-flushes split active render passes (store + reload of attachments).
        private readonly static long _tbdrDrawFlushTimer = Stopwatch.Frequency * 6 / 1000;
'''

AFC_DRAW_OLD = '''                long flushTimeout = SubmitPacing.Paced ? _pacedDrawFlushTimer : _drawFlushTimer; // adapt_paced_strict_syncs
'''

AFC_DRAW_NEW = '''                long flushTimeout = SubmitPacing.Paced ? _pacedDrawFlushTimer : (_gd.IsTBDR ? _tbdrDrawFlushTimer : _drawFlushTimer); // adapt_paced_strict_syncs, adapt_shader_lookup_loh_pool_and_hot_allocs
'''

# 11. src/Ryujinx.Graphics.Gpu/Engine/GPFifo/GPFifoDevice.cs
GPFIFO_PUSH_OLD = '''        internal void PushHostCommandBuffer(GPFifoProcessor processor, int[] commandBuffer)
        {
            _commandBufferQueue.Enqueue(new CommandBuffer
            {
                Processor = processor,
                Type = CommandBufferType.Prefetch,
                Words = commandBuffer,
                EntryAddress = ulong.MaxValue,
                EntryCount = (uint)commandBuffer.Length,
            });
        }
'''

GPFIFO_PUSH_NEW = '''        internal void PushHostCommandBuffer(GPFifoProcessor processor, int[] commandBuffer)
        {
            _commandBufferQueue.Enqueue(new CommandBuffer
            {
                Processor = processor,
                Type = CommandBufferType.Prefetch,
                Words = commandBuffer,
                EntryAddress = ulong.MaxValue,
                EntryCount = (uint)commandBuffer.Length,
            });
        }

        // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): pooled host command buffer path for SubmitGpfifo.
        internal void PushHostCommandBuffer(GPFifoProcessor processor, ReadOnlySpan<int> commandBuffer)
        {
            int count = commandBuffer.Length;
            int[] words = _wordPool.Rent(count);
            commandBuffer.CopyTo(words);

            _commandBufferQueue.Enqueue(new CommandBuffer
            {
                Processor = processor,
                Type = CommandBufferType.Prefetch,
                Words = words,
                PooledWords = true,
                EntryAddress = ulong.MaxValue,
                EntryCount = (uint)count,
            });
        }
'''

# 12. src/Ryujinx.Graphics.Gpu/GpuChannel.cs
GPU_CHAN_OLD = '''        public void PushHostCommandBuffer(int[] commandBuffer)
        {
            lock (_submissionGate)
            {
                ObjectDisposedException.ThrowIf(_retiring, this);
                _device.PushHostCommandBuffer(_processor, commandBuffer);
            }
        }
'''

GPU_CHAN_NEW = '''        public void PushHostCommandBuffer(int[] commandBuffer)
        {
            lock (_submissionGate)
            {
                ObjectDisposedException.ThrowIf(_retiring, this);
                _device.PushHostCommandBuffer(_processor, commandBuffer);
            }
        }

        public void PushHostCommandBuffer(ReadOnlySpan<int> commandBuffer)
        {
            lock (_submissionGate)
            {
                ObjectDisposedException.ThrowIf(_retiring, this);
                _device.PushHostCommandBuffer(_processor, commandBuffer);
            }
        }
'''

# 13. src/Ryujinx.HLE/HOS/Services/Nv/NvDrvServices/NvHostChannel/NvHostChannelDeviceFile.cs
NV_SUBMIT_OLD = '''            if (header.Flags.HasFlag(SubmitGpfifoFlags.FenceWait) && !_device.System.HostSyncpoint.IsSyncpointExpired(header.Fence.Id, header.Fence.Value))
            {
                Channel.PushHostCommandBuffer(CreateWaitCommandBuffer(header.Fence));
            }
'''

NV_SUBMIT_NEW = '''            if (header.Flags.HasFlag(SubmitGpfifoFlags.FenceWait) && !_device.System.HostSyncpoint.IsSyncpointExpired(header.Fence.Id, header.Fence.Value))
            {
                Span<int> waitWords = stackalloc int[4];
                FillWaitCommandBuffer(header.Fence, waitWords);
                Channel.PushHostCommandBuffer((ReadOnlySpan<int>)waitWords);
            }
'''

NV_INC_CALL_OLD = '''            if (header.Flags.HasFlag(SubmitGpfifoFlags.FenceIncrement))
            {
                Channel.PushHostCommandBuffer(CreateIncrementCommandBuffer(ref header.Fence, header.Flags));
            }
'''

NV_INC_CALL_NEW = '''            if (header.Flags.HasFlag(SubmitGpfifoFlags.FenceIncrement))
            {
                Span<int> incWords = stackalloc int[8];
                int incCount = FillIncrementCommandBuffer(ref header.Fence, header.Flags, incWords);
                Channel.PushHostCommandBuffer((ReadOnlySpan<int>)incWords[..incCount]);
            }
'''

NV_BUILDERS_OLD = '''        private static int[] CreateWaitCommandBuffer(NvFence fence)
        {
            int[] commandBuffer = new int[4];

            // SyncpointValue = fence.Value;
            commandBuffer[0] = 0x2001001C;
            commandBuffer[1] = (int)fence.Value;

            // SyncpointAction(fence.id, increment: false, switch_en: true);
            commandBuffer[2] = 0x2001001D;
            commandBuffer[3] = (((int)fence.Id << 8) | (0 << 0) | (1 << 4));

            return commandBuffer;
        }

        private int[] CreateIncrementCommandBuffer(ref NvFence fence, SubmitGpfifoFlags flags)
        {
            bool hasWfi = !flags.HasFlag(SubmitGpfifoFlags.SuppressWfi);

            int[] commandBuffer;

            int offset = 0;

            if (hasWfi)
            {
                commandBuffer = new int[8];

                // WaitForInterrupt(handle)
                commandBuffer[offset++] = 0x2001001E;
                commandBuffer[offset++] = 0x0;
            }
            else
            {
                commandBuffer = new int[6];
            }

            // SyncpointValue = 0x0;
            commandBuffer[offset++] = 0x2001001C;
            commandBuffer[offset++] = 0x0;

            // Increment the syncpoint 2 times. (mitigate a hardware bug)

            // SyncpointAction(fence.id, increment: true, switch_en: false);
            commandBuffer[offset++] = 0x2001001D;
            commandBuffer[offset++] = (((int)fence.Id << 8) | (1 << 0) | (0 << 4));

            // SyncpointAction(fence.id, increment: true, switch_en: false);
            commandBuffer[offset++] = 0x2001001D;
            commandBuffer[offset++] = (((int)fence.Id << 8) | (1 << 0) | (0 << 4));

            return commandBuffer;
        }
'''

NV_BUILDERS_NEW = '''        private static void FillWaitCommandBuffer(NvFence fence, Span<int> commandBuffer)
        {
            // SyncpointValue = fence.Value;
            commandBuffer[0] = 0x2001001C;
            commandBuffer[1] = (int)fence.Value;

            // SyncpointAction(fence.id, increment: false, switch_en: true);
            commandBuffer[2] = 0x2001001D;
            commandBuffer[3] = (((int)fence.Id << 8) | (0 << 0) | (1 << 4));
        }

        private static int FillIncrementCommandBuffer(ref NvFence fence, SubmitGpfifoFlags flags, Span<int> commandBuffer)
        {
            bool hasWfi = !flags.HasFlag(SubmitGpfifoFlags.SuppressWfi);

            int offset = 0;

            if (hasWfi)
            {
                // WaitForInterrupt(handle)
                commandBuffer[offset++] = 0x2001001E;
                commandBuffer[offset++] = 0x0;
            }

            // SyncpointValue = 0x0;
            commandBuffer[offset++] = 0x2001001C;
            commandBuffer[offset++] = 0x0;

            // Increment the syncpoint 2 times. (mitigate a hardware bug)

            // SyncpointAction(fence.id, increment: true, switch_en: false);
            commandBuffer[offset++] = 0x2001001D;
            commandBuffer[offset++] = (((int)fence.Id << 8) | (1 << 0) | (0 << 4));

            // SyncpointAction(fence.id, increment: true, switch_en: false);
            commandBuffer[offset++] = 0x2001001D;
            commandBuffer[offset++] = (((int)fence.Id << 8) | (1 << 0) | (0 << 4));

            return offset;
        }
'''

# 14. src/Ryujinx.HLE/HOS/Kernel/SupervisorCall/Syscall.cs
SYSCALL_RR_OLD = '''            int[] handles = new int[handlesCount];

            if (!KernelTransfer.UserToKernelArray<int>(handlesPtr, handles))
            {
                return KernelResult.UserCopyFailed;
            }

            if (timeout > 0)
            {
                timeout += KTimeManager.DefaultTimeIncrementNanoseconds;
            }

            return ReplyAndReceive(out handleIndex, handles, replyTargetHandle, timeout);
'''

SYSCALL_RR_NEW = '''            // RewindBox (adapt_shader_lookup_loh_pool_and_hot_allocs): handlesCount <= 0x40, stackalloc avoids heap churn.
            Span<int> handles = stackalloc int[handlesCount];

            if (!KernelTransfer.UserToKernelArray<int>(handlesPtr, handles))
            {
                return KernelResult.UserCopyFailed;
            }

            if (timeout > 0)
            {
                timeout += KTimeManager.DefaultTimeIncrementNanoseconds;
            }

            return ReplyAndReceive(out handleIndex, handles, replyTargetHandle, timeout);
'''

SYSCALL_RRCORE_OLD = '''            KSynchronizationObject[] syncObjsArray = ArrayPool<KSynchronizationObject>.Shared.Rent(handles.Length);

            Span<KSynchronizationObject> syncObjs = syncObjsArray.AsSpan(0, handles.Length);

            for (int index = 0; index < handles.Length; index++)
            {
                KSynchronizationObject obj = currentProcess.HandleTable.GetObject<KSynchronizationObject>(handles[index]);

                if (obj == null)
                {
                    return KernelResult.InvalidHandle;
                }

                syncObjs[index] = obj;
            }

            Result result = Result.Success;

            if (replyTargetHandle != 0)
            {
                KServerSession replyTarget = currentProcess.HandleTable.GetObject<KServerSession>(replyTargetHandle);

                if (replyTarget == null)
                {
                    result = KernelResult.InvalidHandle;
                }
                else
                {
                    result = replyTarget.Reply();
                }
            }

            if (result == Result.Success)
            {
                if (timeout > 0)
                {
                    timeout += KTimeManager.DefaultTimeIncrementNanoseconds;
                }

                while ((result = _context.Synchronization.WaitFor(syncObjs, timeout, out handleIndex)) == Result.Success)
                {
                    KServerSession session = currentProcess.HandleTable.GetObject<KServerSession>(handles[handleIndex]);

                    if (session == null)
                    {
                        break;
                    }

                    if ((result = session.Receive()) != KernelResult.NotFound)
                    {
                        break;
                    }
                }
            }

            ArrayPool<KSynchronizationObject>.Shared.Return(syncObjsArray, true);

            return result;
'''

SYSCALL_RRCORE_NEW = '''            KSynchronizationObject[] syncObjsArray = ArrayPool<KSynchronizationObject>.Shared.Rent(handles.Length);

            try
            {
                Span<KSynchronizationObject> syncObjs = syncObjsArray.AsSpan(0, handles.Length);

                for (int index = 0; index < handles.Length; index++)
                {
                    KSynchronizationObject obj = currentProcess.HandleTable.GetObject<KSynchronizationObject>(handles[index]);

                    if (obj == null)
                    {
                        return KernelResult.InvalidHandle;
                    }

                    syncObjs[index] = obj;
                }

                Result result = Result.Success;

                if (replyTargetHandle != 0)
                {
                    KServerSession replyTarget = currentProcess.HandleTable.GetObject<KServerSession>(replyTargetHandle);

                    if (replyTarget == null)
                    {
                        result = KernelResult.InvalidHandle;
                    }
                    else
                    {
                        result = replyTarget.Reply();
                    }
                }

                if (result == Result.Success)
                {
                    if (timeout > 0)
                    {
                        timeout += KTimeManager.DefaultTimeIncrementNanoseconds;
                    }

                    while ((result = _context.Synchronization.WaitFor(syncObjs, timeout, out handleIndex)) == Result.Success)
                    {
                        KServerSession session = currentProcess.HandleTable.GetObject<KServerSession>(handles[handleIndex]);

                        if (session == null)
                        {
                            break;
                        }

                        if ((result = session.Receive()) != KernelResult.NotFound)
                        {
                            break;
                        }
                    }
                }

                return result;
            }
            finally
            {
                ArrayPool<KSynchronizationObject>.Shared.Return(syncObjsArray, true);
            }
'''

SYSCALL_RRUB_OLD = '''            int[] handles = new int[handlesCount];

            if (!KernelTransfer.UserToKernelArray<int>(handlesPtr, handles))
            {
                currentProcess.MemoryManager.UnborrowIpcBuffer(messagePtr, messageSize);

                return KernelResult.UserCopyFailed;
            }

            KSynchronizationObject[] syncObjs = new KSynchronizationObject[handlesCount];

            for (int index = 0; index < handlesCount; index++)
            {
                KSynchronizationObject obj = currentProcess.HandleTable.GetObject<KSynchronizationObject>(handles[index]);

                if (obj == null)
                {
                    currentProcess.MemoryManager.UnborrowIpcBuffer(messagePtr, messageSize);

                    return KernelResult.InvalidHandle;
                }

                syncObjs[index] = obj;
            }

            if (replyTargetHandle != 0)
            {
                KServerSession replyTarget = currentProcess.HandleTable.GetObject<KServerSession>(replyTargetHandle);

                if (replyTarget == null)
                {
                    result = KernelResult.InvalidHandle;
                }
                else
                {
                    result = replyTarget.Reply(messagePtr, messageSize);
                }
            }

            if (result == Result.Success)
            {
                if (timeout > 0)
                {
                    timeout += KTimeManager.DefaultTimeIncrementNanoseconds;
                }

                while ((result = _context.Synchronization.WaitFor(syncObjs, timeout, out handleIndex)) == Result.Success)
                {
                    KServerSession session = currentProcess.HandleTable.GetObject<KServerSession>(handles[handleIndex]);

                    if (session == null)
                    {
                        break;
                    }

                    if ((result = session.Receive(messagePtr, messageSize)) != KernelResult.NotFound)
                    {
                        break;
                    }
                }
            }

            currentProcess.MemoryManager.UnborrowIpcBuffer(messagePtr, messageSize);

            return result;
'''

SYSCALL_RRUB_NEW = '''            Span<int> handles = stackalloc int[handlesCount];

            if (!KernelTransfer.UserToKernelArray<int>(handlesPtr, handles))
            {
                currentProcess.MemoryManager.UnborrowIpcBuffer(messagePtr, messageSize);

                return KernelResult.UserCopyFailed;
            }

            KSynchronizationObject[] syncObjsArray = ArrayPool<KSynchronizationObject>.Shared.Rent(handlesCount);

            try
            {
                Span<KSynchronizationObject> syncObjs = syncObjsArray.AsSpan(0, handlesCount);

                for (int index = 0; index < handlesCount; index++)
                {
                    KSynchronizationObject obj = currentProcess.HandleTable.GetObject<KSynchronizationObject>(handles[index]);

                    if (obj == null)
                    {
                        currentProcess.MemoryManager.UnborrowIpcBuffer(messagePtr, messageSize);

                        return KernelResult.InvalidHandle;
                    }

                    syncObjs[index] = obj;
                }

                if (replyTargetHandle != 0)
                {
                    KServerSession replyTarget = currentProcess.HandleTable.GetObject<KServerSession>(replyTargetHandle);

                    if (replyTarget == null)
                    {
                        result = KernelResult.InvalidHandle;
                    }
                    else
                    {
                        result = replyTarget.Reply(messagePtr, messageSize);
                    }
                }

                if (result == Result.Success)
                {
                    if (timeout > 0)
                    {
                        timeout += KTimeManager.DefaultTimeIncrementNanoseconds;
                    }

                    while ((result = _context.Synchronization.WaitFor(syncObjs, timeout, out handleIndex)) == Result.Success)
                    {
                        KServerSession session = currentProcess.HandleTable.GetObject<KServerSession>(handles[handleIndex]);

                        if (session == null)
                        {
                            break;
                        }

                        if ((result = session.Receive(messagePtr, messageSize)) != KernelResult.NotFound)
                        {
                            break;
                        }
                    }
                }

                currentProcess.MemoryManager.UnborrowIpcBuffer(messagePtr, messageSize);

                return result;
            }
            finally
            {
                ArrayPool<KSynchronizationObject>.Shared.Return(syncObjsArray, true);
            }
'''


def _check_baseline(source: Path) -> None:
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == expected, f'baseline drift in {rel}: {actual} != {expected}'


def apply(source: Path) -> list[Path]:
    _check_baseline(source)

    once(source / MEMORY_STREAM_MANAGER, MSM_OLD, MSM_NEW)
    once(source / GPU_MEMORY_MANAGER, MM_MAPPED_OLD, MM_MAPPED_NEW)
    once(source / PARTITION_HASH_TABLE, PHT_FIND_OLD, PHT_FIND_NEW)

    once(source / PARTITIONED_HASH_TABLE, PDHT_USING_OLD, PDHT_USING_NEW)
    once(source / PARTITIONED_HASH_TABLE, PDHT_ENTRY_OLD, PDHT_ENTRY_NEW)
    once(source / PARTITIONED_HASH_TABLE, PDHT_FIND_OLD, PDHT_FIND_NEW)

    once(source / SHADER_CACHE_HASH_TABLE, SCHT_IDCACHE_OLD, SCHT_IDCACHE_NEW)
    once(source / SHADER_CACHE_HASH_TABLE, SCHT_ADD_OLD, SCHT_ADD_NEW)
    once(source / SHADER_CACHE_HASH_TABLE, SCHT_TRYFIND_OLD, SCHT_TRYFIND_NEW)

    once(source / COMPUTE_SHADER_CACHE_HASH_TABLE, CSCHT_ADD_OLD, CSCHT_ADD_NEW)
    once(source / COMPUTE_SHADER_CACHE_HASH_TABLE, CSCHT_FIND_OLD, CSCHT_FIND_NEW)

    once(source / SHADER_CACHE, SC_FIELDS_OLD, SC_FIELDS_NEW)
    once(source / SHADER_CACHE, SC_CTOR_OLD, SC_CTOR_NEW)
    once(source / SHADER_CACHE, SC_GET_CP_OLD, SC_GET_CP_NEW)
    once(source / SHADER_CACHE, SC_ADD_CP_OLD, SC_ADD_CP_NEW)
    once(source / SHADER_CACHE, SC_GET_GP_OLD, SC_GET_GP_NEW)
    once(source / SHADER_CACHE, SC_ADD_GP_OLD, SC_ADD_GP_NEW)
    once(source / SHADER_CACHE, SC_EQUAL_OLD, SC_EQUAL_NEW)

    once(source / MULTI_FENCE_HOLDER, MFH_OLD, MFH_NEW)
    once(source / BUFFER_HOLDER, BH_OLD, BH_NEW)

    once(source / AUTO_FLUSH_COUNTER, AFC_TIMER_OLD, AFC_TIMER_NEW)
    once(source / AUTO_FLUSH_COUNTER, AFC_DRAW_OLD, AFC_DRAW_NEW)

    once(source / GPFIFO_DEVICE, GPFIFO_PUSH_OLD, GPFIFO_PUSH_NEW)
    once(source / GPU_CHANNEL, GPU_CHAN_OLD, GPU_CHAN_NEW)

    once(source / NV_HOST_CHANNEL, NV_SUBMIT_OLD, NV_SUBMIT_NEW)
    once(source / NV_HOST_CHANNEL, NV_INC_CALL_OLD, NV_INC_CALL_NEW)
    once(source / NV_HOST_CHANNEL, NV_BUILDERS_OLD, NV_BUILDERS_NEW)

    once(source / SYSCALL, SYSCALL_RR_OLD, SYSCALL_RR_NEW)
    once(source / SYSCALL, SYSCALL_RRCORE_OLD, SYSCALL_RRCORE_NEW)
    once(source / SYSCALL, SYSCALL_RRUB_OLD, SYSCALL_RRUB_NEW)

    return [source / rel for rel in BASELINE]
