"""Lot 19: PoolCache Touch + TextureBindingsManager pool retention, content-addressed + incremental
CacheEntryFromBuffer & TextureArray no-op/tight-range updates, and O(1) 2-way descriptor set cache +
CmdBindDescriptorSets dedup + zero-double-copy template writes (every title).

Observed in IPA 899 live capture (Hogwarts Legacy, core 1964f0701, segment 3, 27 core-performance windows):
- GPU.MainThread saturated at 2,215-3,143 ms / 5s (bindings 551-1,050 ms / 12-26 MiB, compute 356-721 ms):
  * ComputeClass.SendSignalingPcasB calls SetComputeSamplerPool and SetComputeTexturePool on every dispatch
    (8,000-13,000 / 5s), and TextureBindingsManager unconditionally nulled _samplerPool and _texturePool even
    when (gpuVa, maximumId) was unchanged, forcing ~26,000 MemoryManager.Translate + PoolCache.FindOrCreate
    lookups per 5s.
  * TextureBindingsArrayCache.UpdateFromBuffer emitted 2,236-3,385 whole writes (168k-380k elements), 586-2,119
    sets added, and 614-2,333 texture array barrier rebuilds per 5s (plus 55k-63k SetTextureArraySeparate calls
    costing 102-303 ms / 5s). UE4 ring-buffer constant buffers churn CacheEntryFromBufferKey._textureBufferBounds
    even when the resolved ArrayLength handles match an existing cached array, and reused entries re-uploaded all
    textures and all samplers whole (even all-null samplers) instead of sending only changed ranges.
- NeoStation.MeloNX.Render saturated at 2,331-3,542 ms / 5s:
  * draw prepare descriptors = 1,028-1,272 ms / 5s (4.2-8.2M descriptors written, 110k-191k uniform +
    68k-119k texture + 26k-41k storage sets) and SetTextureAndSampler = 64-141 ms / 5s (509k-997k calls).
  * FindWrittenDescriptorSet and NoteWrittenDescriptorSet hashed the same descriptor bytes twice on every miss,
    the per-program associative cache held only 8/4/2/1 linear-scanned slots, CmdBindDescriptorSets was issued
    even when the exact set was already bound on the same (CommandBuffer, PipelineBindPoint, PipelineLayout,
    setIndex), UpdateAndBind double-copied every DescriptorImageInfo/BufferView through scratch arrays and
    re-referenced dummy resources per descriptor, and record struct Equals on BufferRef/TextureRef/ImageRef
    invoked generic EqualityComparer<T>.Default.Equals millions of times per 5s.

Changes:
1. PoolCache.cs (joins from upstream): add Touch(T pool) to verify liveness (CacheNode != null) and refresh
   LRU position/timestamp in O(1) without address translation or list scan.
2. TextureBindingsManager.cs: preserve _samplerPool / _texturePool in SetSamplerPool / SetTexturePool when
   (gpuVa, maximumId) is unchanged, and verify/refresh via PoolCache.Touch in GetPools().
3. TextureBindingsArrayCache.cs: deduplicate UpdateFromBuffer entries across ring-buffer constant buffer
   addresses via an intrusive hash map keyed on (IsImage, Target, ArrayLength, TexturePool, SamplerPool,
   SamplerIndex, packed handles) while keeping a per-boundsKey (Entry, LastSequenceNumber) fast path; reuse
   unshared entries in place on fixed-CB mutations; send incremental range writes (and skip all-null samplers)
   when updating existing buffer-backed arrays.
4. TextureArray.cs: skip no-op elements in SetRange(ISampler) and SetRange(ITexture) and record/dirty only the
   tight changed sub-range [firstChanged, lastChanged], returning early when no element changed.
5. ShaderCollection.cs: replace linear WrittenSetCache with an O(1) 2-way set-associative cache (up to 32/16/8/4/2/1
   slots, <= 16 KiB SOH) and pass the precomputed 64-bit hash from FindWrittenDescriptorSet to
   NoteWrittenDescriptorSet (eliminating double FNV-1a hashing on every miss).
6. DescriptorSetUpdater.cs: use direct ReferenceEquals structs for BufferRef/TextureRef/ImageRef, clear stale
   _bufferTextureRefs/_bufferImageRefs when binding TextureView, cache dummy resource references per CB, write
   Texture/Image template descriptors directly into setData via a local TemplateDataWriter.Reserve<T> (preserving
   BindingSizedDescriptorScratch bounds checks), forward the single precomputed hash into NoteWrittenDescriptorSet,
   and deduplicate CmdBindDescriptorSets per (CommandBuffer, PipelineBindPoint, PipelineLayout, setIndex) with
   invalidation on command buffer changes, restores, copies, and push descriptor updates.

Fail closed: all 6 files must match their exact Lot 18 (1964f0701) preparation SHA-256 digests.
Rollback: drop this adapter from prepare_embedded.py, ORDER, and the contract/plan files.
"""
import hashlib

from adapt_session import once

POOL_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/PoolCache.cs'
BINDINGS_MANAGER = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsManager.cs'
ARRAY_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
TEXTURE_ARRAY = 'src/Ryujinx.Graphics.Vulkan/TextureArray.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DESCRIPTOR_UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'

# The preparation of Core 1964f0701 (Lot 18): all 6 files as the previous 208 adapters leave them
# (PoolCache.cs unchanged from upstream).
BASELINE = {
    POOL_CACHE: '13966f7199f927701be8e8779297cb4e8328a1999f079d6dc739c103b668c900',
    BINDINGS_MANAGER: '7ba7e2ae76eb37bfd6a268cd26cb4960eea17ccd343e73e5317369e128d78232',
    ARRAY_CACHE: '26271c8ce4a5d7d17ee89d2f9063b89d6f0adb196a5e37b5ecb0fc1754f9413a',
    TEXTURE_ARRAY: '194fddff067f1f4171ffe4d4224245904932ec45ecd592a5e068eb2205ab0313',
    SHADER_COLLECTION: 'd614f7565fdbc9e1b43cda1aabf4beefb880a4691fd4cf28d85bd6f478c2f209',
    DESCRIPTOR_UPDATER: 'e393e488e17af6308faa30f973a91ba50771f39291def2c6a87f703fe4044d62',
}

# --- 1. PoolCache.cs: O(1) Touch(T pool) ---

PC_OLD = '''        public void Tick()
        {
            _currentTimestamp++;
        }'''

PC_NEW = '''        public void Tick()
        {
            _currentTimestamp++;
        }

        // RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): refresh a cached pool reference
        // in O(1) without address translation or linked-list scan; returns false if evicted/disposed.
        internal bool Touch(T pool)
        {
            LinkedListNode<T> node = pool.CacheNode;
            if (node == null)
            {
                return false;
            }

            if (node != _pools.Last)
            {
                _pools.Remove(node);
                _pools.AddLast(node);
            }

            pool.CacheTimestamp = _currentTimestamp;
            return true;
        }'''

# --- 2. TextureBindingsManager.cs: preserve unchanged pools across SetSamplerPool / SetTexturePool ---

TBM_SET_OLD = '''        public void SetSamplerPool(ulong gpuVa, int maximumId, SamplerIndex samplerIndex)
        {
            _samplerPoolGpuVa = gpuVa;
            _samplerPoolMaximumId = maximumId;
            _samplerIndex = samplerIndex;
            _samplerPool = null;
        }

        /// <summary>
        /// Sets the current texture pool to be used.
        /// </summary>
        /// <param name="gpuVa">Start GPU virtual address of the pool</param>
        /// <param name="maximumId">Maximum ID of the pool (total count minus one)</param>
        public void SetTexturePool(ulong gpuVa, int maximumId)
        {
            _texturePoolGpuVa = gpuVa;
            _texturePoolMaximumId = maximumId;
            _texturePool = null;
        }'''

TBM_SET_NEW = '''        public void SetSamplerPool(ulong gpuVa, int maximumId, SamplerIndex samplerIndex)
        {
            // RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): keep the resolved pool when
            // (gpuVa, maximumId) is unchanged (ComputeClass.SendSignalingPcasB sets both before every dispatch).
            if (_samplerPoolGpuVa != gpuVa || _samplerPoolMaximumId != maximumId)
            {
                _samplerPoolGpuVa = gpuVa;
                _samplerPoolMaximumId = maximumId;
                _samplerPool = null;
            }

            _samplerIndex = samplerIndex;
        }

        /// <summary>
        /// Sets the current texture pool to be used.
        /// </summary>
        /// <param name="gpuVa">Start GPU virtual address of the pool</param>
        /// <param name="maximumId">Maximum ID of the pool (total count minus one)</param>
        public void SetTexturePool(ulong gpuVa, int maximumId)
        {
            if (_texturePoolGpuVa != gpuVa || _texturePoolMaximumId != maximumId)
            {
                _texturePoolGpuVa = gpuVa;
                _texturePoolMaximumId = maximumId;
                _texturePool = null;
            }
        }'''

TBM_GET_OLD = '''            TexturePool texturePool = _texturePool;
            SamplerPool samplerPool = _samplerPool;

            if (texturePool == null)
            {
                ulong poolAddress = memoryManager.Translate(_texturePoolGpuVa);

                if (poolAddress != MemoryManager.PteUnmapped)
                {
                    texturePool = _texturePoolCache.FindOrCreate(_channel, poolAddress, _texturePoolMaximumId, _bindingsArrayCache);
                    _texturePool = texturePool;
                }
            }

            if (samplerPool == null)
            {
                ulong poolAddress = memoryManager.Translate(_samplerPoolGpuVa);

                if (poolAddress != MemoryManager.PteUnmapped)
                {
                    samplerPool = _samplerPoolCache.FindOrCreate(_channel, poolAddress, _samplerPoolMaximumId, _bindingsArrayCache);
                    _samplerPool = samplerPool;
                }
            }'''

TBM_GET_NEW = '''            TexturePool texturePool = _texturePool;
            SamplerPool samplerPool = _samplerPool;

            if (texturePool != null && !_texturePoolCache.Touch(texturePool))
            {
                texturePool = null;
                _texturePool = null;
            }

            if (texturePool == null)
            {
                ulong poolAddress = memoryManager.Translate(_texturePoolGpuVa);

                if (poolAddress != MemoryManager.PteUnmapped)
                {
                    texturePool = _texturePoolCache.FindOrCreate(_channel, poolAddress, _texturePoolMaximumId, _bindingsArrayCache);
                    _texturePool = texturePool;
                }
            }

            if (samplerPool != null && !_samplerPoolCache.Touch(samplerPool))
            {
                samplerPool = null;
                _samplerPool = null;
            }

            if (samplerPool == null)
            {
                ulong poolAddress = memoryManager.Translate(_samplerPoolGpuVa);

                if (poolAddress != MemoryManager.PteUnmapped)
                {
                    samplerPool = _samplerPoolCache.FindOrCreate(_channel, poolAddress, _samplerPoolMaximumId, _bindingsArrayCache);
                    _samplerPool = samplerPool;
                }
            }'''

# --- 3. TextureBindingsArrayCache.cs: content-addressed UpdateFromBuffer + incremental range writes ---

AC_USING_OLD = '''using System.Collections.Generic;
using System.Runtime.InteropServices;'''

AC_USING_NEW = '''using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;'''

AC_ENTRY_OLD = '''            /// <summary>
            /// Key for this entry on the cache.
            /// </summary>
            public readonly CacheEntryFromBufferKey Key;

            /// <summary>
            /// Linked list node used on the texture bindings array cache.
            /// </summary>
            public LinkedListNode<CacheEntryFromBuffer> CacheNode;

            /// <summary>
            /// Timestamp set on the last use of the array by the cache.
            /// </summary>
            public int CacheTimestamp;

            /// <summary>
            /// All pool texture IDs along with their textures.
            /// </summary>
            public readonly Dictionary<int, (Texture, TextureDescriptor)> TextureIds;

            /// <summary>
            /// All pool sampler IDs along with their samplers.
            /// </summary>
            public readonly Dictionary<int, (Sampler, SamplerDescriptor)> SamplerIds;

            // RewindBox (adapt_buffer_array_handles_dma_simd_and_fence_mask): snapshot only the ArrayLength
            // packed handles read by TextureHandle.ReadPackedId rather than the full constant buffer.
            private int[] _cachedHandles;
            private SamplerIndex _cachedSamplerIndex;
            private bool _handlesValid;

            private int _lastSequenceNumber;

            /// <summary>
            /// Creates a new array cache entry.
            /// </summary>
            /// <param name="key">Key for this entry on the cache</param>
            /// <param name="array">Backend texture array</param>
            /// <param name="texturePool">Texture pool where the array textures are located</param>
            /// <param name="samplerPool">Sampler pool where the array samplers are located</param>
            public CacheEntryFromBuffer(ref CacheEntryFromBufferKey key, ITextureArray array, TexturePool texturePool, SamplerPool samplerPool) : base(array, texturePool, samplerPool)
            {
                Key = key;
                _lastSequenceNumber = -1;
                TextureIds = new Dictionary<int, (Texture, TextureDescriptor)>();
                SamplerIds = new Dictionary<int, (Sampler, SamplerDescriptor)>();
            }

            /// <summary>
            /// Creates a new array cache entry.
            /// </summary>
            /// <param name="key">Key for this entry on the cache</param>
            /// <param name="array">Backend image array</param>
            /// <param name="texturePool">Texture pool where the array textures are located</param>
            /// <param name="samplerPool">Sampler pool where the array samplers are located</param>
            public CacheEntryFromBuffer(ref CacheEntryFromBufferKey key, IImageArray array, TexturePool texturePool, SamplerPool samplerPool) : base(array, texturePool, samplerPool)
            {
                Key = key;
                _lastSequenceNumber = -1;
                TextureIds = new Dictionary<int, (Texture, TextureDescriptor)>();
                SamplerIds = new Dictionary<int, (Sampler, SamplerDescriptor)>();
            }

            /// <inheritdoc/>
            public override void Reset()
            {
                base.Reset();
                TextureIds.Clear();
                SamplerIds.Clear();
                _handlesValid = false;
            }

            /// <summary>
            /// Updates the cached packed texture/sampler handles read for this array.
            /// </summary>
            public int[] UpdateHandles(
                int handle,
                int arrayLength,
                SamplerIndex samplerIndex,
                ReadOnlySpan<int> cachedTextureBuffer,
                ReadOnlySpan<int> cachedSamplerBuffer)
            {
                _handlesValid = false;

                int[] handles = _cachedHandles;

                if (handles == null || handles.Length != arrayLength)
                {
                    handles = new int[arrayLength];
                    _cachedHandles = handles;
                }

                const int step = Constants.TextureHandleSizeInBytes / sizeof(int);

                for (int index = 0; index < arrayLength; index++)
                {
                    handles[index] = TextureHandle.ReadPackedId(handle + index * step, cachedTextureBuffer, cachedSamplerBuffer);
                }

                _cachedSamplerIndex = samplerIndex;
                return handles;
            }

            /// <summary>
            /// Marks the current cached handle snapshot as committed to the backend array.
            /// </summary>
            public void MarkHandlesValid()
            {
                _handlesValid = true;
            }

            /// <summary>
            /// Checks if the sequence number matches the one used on the last call to this method.
            /// </summary>
            /// <param name="currentSequenceNumber">Current sequence number</param>
            /// <returns>True if the sequence numbers match, false otherwise</returns>
            public bool MatchesSequenceNumber(int currentSequenceNumber)
            {
                if (_lastSequenceNumber == currentSequenceNumber)
                {
                    return true;
                }

                _lastSequenceNumber = currentSequenceNumber;

                return false;
            }

            /// <summary>
            /// Checks if all packed handles read for this array match the cached handles.
            /// </summary>
            public bool MatchesHandles(
                int handle,
                int arrayLength,
                SamplerIndex samplerIndex,
                ReadOnlySpan<int> cachedTextureBuffer,
                ReadOnlySpan<int> cachedSamplerBuffer)
            {
                int[] handles = _cachedHandles;

                if (!_handlesValid || _cachedSamplerIndex != samplerIndex || handles == null || handles.Length != arrayLength)
                {
                    return false;
                }

                const int step = Constants.TextureHandleSizeInBytes / sizeof(int);

                for (int index = 0; index < arrayLength; index++)
                {
                    if (handles[index] != TextureHandle.ReadPackedId(handle + index * step, cachedTextureBuffer, cachedSamplerBuffer))
                    {
                        return false;
                    }
                }

                return true;
            }'''

AC_ENTRY_NEW = '''            /// <summary>
            /// Primary key that created this entry on the cache.
            /// </summary>
            public readonly CacheEntryFromBufferKey Key;

            // RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): content-addressed sharing
            // across ring-buffer constant buffer addresses and per-element host snapshots for incremental range updates.
            public readonly bool IsImage;
            public readonly Target Target;
            public readonly int ArrayLength;
            public TexturePool EntryTexturePool => TexturePool;
            public SamplerPool EntrySamplerPool => SamplerPool;
            public ulong ContentHash;
            public bool InContentMap;
            public CacheEntryFromBuffer NextSameHash;
            public bool Disposed;
            public int BoundsRefCount;

            /// <summary>
            /// Linked list node used on the texture bindings array cache.
            /// </summary>
            public LinkedListNode<CacheEntryFromBuffer> CacheNode;

            /// <summary>
            /// Timestamp set on the last use of the array by the cache.
            /// </summary>
            public int CacheTimestamp;

            /// <summary>
            /// All pool texture IDs along with their textures.
            /// </summary>
            public readonly Dictionary<int, (Texture, TextureDescriptor)> TextureIds;

            /// <summary>
            /// All pool sampler IDs along with their samplers.
            /// </summary>
            public readonly Dictionary<int, (Sampler, SamplerDescriptor)> SamplerIds;

            // RewindBox (adapt_buffer_array_handles_dma_simd_and_fence_mask): snapshot only the ArrayLength
            // packed handles read by TextureHandle.ReadPackedId rather than the full constant buffer.
            private int[] _cachedHandles;
            private SamplerIndex _cachedSamplerIndex;
            private bool _handlesValid;

            private ITexture[] _lastHostTextures;
            private ISampler[] _lastHostSamplers;
            private bool _hasLastHosts;
            private bool _hasNonNullSampler;

            public bool HasLastHosts => _hasLastHosts;
            public bool HasNonNullSampler => _hasNonNullSampler;
            public ITexture[] LastHostTextures => _lastHostTextures;
            public ISampler[] LastHostSamplers => _lastHostSamplers;

            /// <summary>
            /// Creates a new array cache entry.
            /// </summary>
            /// <param name="key">Key for this entry on the cache</param>
            /// <param name="array">Backend texture array</param>
            /// <param name="texturePool">Texture pool where the array textures are located</param>
            /// <param name="samplerPool">Sampler pool where the array samplers are located</param>
            public CacheEntryFromBuffer(ref CacheEntryFromBufferKey key, ITextureArray array, TexturePool texturePool, SamplerPool samplerPool) : base(array, texturePool, samplerPool)
            {
                Key = key;
                IsImage = key.IsImage;
                Target = key.Target;
                ArrayLength = key.ArrayLength;
                TextureIds = new Dictionary<int, (Texture, TextureDescriptor)>();
                SamplerIds = new Dictionary<int, (Sampler, SamplerDescriptor)>();
            }

            /// <summary>
            /// Creates a new array cache entry.
            /// </summary>
            /// <param name="key">Key for this entry on the cache</param>
            /// <param name="array">Backend image array</param>
            /// <param name="texturePool">Texture pool where the array textures are located</param>
            /// <param name="samplerPool">Sampler pool where the array samplers are located</param>
            public CacheEntryFromBuffer(ref CacheEntryFromBufferKey key, IImageArray array, TexturePool texturePool, SamplerPool samplerPool) : base(array, texturePool, samplerPool)
            {
                Key = key;
                IsImage = key.IsImage;
                Target = key.Target;
                ArrayLength = key.ArrayLength;
                TextureIds = new Dictionary<int, (Texture, TextureDescriptor)>();
                SamplerIds = new Dictionary<int, (Sampler, SamplerDescriptor)>();
            }

            /// <summary>
            /// Clears guest texture/pool bookkeeping while preserving host snapshots for incremental range updates.
            /// </summary>
            public void ResetBindingsForRefresh()
            {
                base.Reset();
                TextureIds.Clear();
                SamplerIds.Clear();
            }

            /// <inheritdoc/>
            public override void Reset()
            {
                ResetBindingsForRefresh();
                _handlesValid = false;
                ClearLastHosts();
            }

            /// <summary>
            /// Copies the packed handle span into this entry's handle snapshot.
            /// </summary>
            public int[] SetHandlesFromSpan(ReadOnlySpan<int> handlesSpan, SamplerIndex samplerIndex)
            {
                _handlesValid = false;

                int[] handles = _cachedHandles;

                if (handles == null || handles.Length != handlesSpan.Length)
                {
                    handles = new int[handlesSpan.Length];
                    _cachedHandles = handles;
                }

                handlesSpan.CopyTo(handles);
                _cachedSamplerIndex = samplerIndex;
                return handles;
            }

            public int[] CachedHandles => _cachedHandles;

            /// <summary>
            /// Marks the current cached handle snapshot as committed to the backend array.
            /// </summary>
            public void MarkHandlesValid()
            {
                _handlesValid = true;
            }

            /// <summary>
            /// Checks if all packed handles match the cached snapshot.
            /// </summary>
            public bool MatchesHandlesSpan(ReadOnlySpan<int> handlesSpan, SamplerIndex samplerIndex)
            {
                int[] handles = _cachedHandles;

                return _handlesValid &&
                    _cachedSamplerIndex == samplerIndex &&
                    handles != null &&
                    handles.Length == handlesSpan.Length &&
                    handles.AsSpan().SequenceEqual(handlesSpan);
            }

            public void RecordLastHosts(bool isImage, ITexture[] textures, ISampler[] samplers, int length, bool hasAnySampler)
            {
                if (_lastHostTextures == null || _lastHostTextures.Length != length)
                {
                    _lastHostTextures = new ITexture[length];
                }

                Array.Copy(textures, _lastHostTextures, length);

                if (!isImage && hasAnySampler)
                {
                    if (_lastHostSamplers == null || _lastHostSamplers.Length != length)
                    {
                        _lastHostSamplers = new ISampler[length];
                    }

                    Array.Copy(samplers, _lastHostSamplers, length);
                    _hasNonNullSampler = true;
                }
                else
                {
                    if (_lastHostSamplers != null)
                    {
                        Array.Clear(_lastHostSamplers);
                    }

                    _hasNonNullSampler = false;
                }

                _hasLastHosts = true;
            }

            public ISampler[] EnsureLastHostSamplers(int length)
            {
                if (_lastHostSamplers == null || _lastHostSamplers.Length != length)
                {
                    _lastHostSamplers = new ISampler[length];
                }

                return _lastHostSamplers;
            }

            public void SetHasNonNullSampler(bool hasAnySampler)
            {
                _hasNonNullSampler = hasAnySampler;
            }

            public void ClearLastHosts()
            {
                _hasLastHosts = false;
                _hasNonNullSampler = false;

                if (_lastHostTextures != null)
                {
                    Array.Clear(_lastHostTextures);
                }

                if (_lastHostSamplers != null)
                {
                    Array.Clear(_lastHostSamplers);
                }
            }'''

AC_FIELDS_OLD = '''        private readonly Dictionary<CacheEntryFromBufferKey, CacheEntryFromBuffer> _cacheFromBuffer;
        private readonly Dictionary<CacheEntryFromPoolKey, CacheEntry> _cacheFromPool;
        private readonly LinkedList<CacheEntryFromBuffer> _lruCache;'''

AC_FIELDS_NEW = '''        private struct BufferBoundsBinding
        {
            public CacheEntryFromBuffer Entry;
            public int LastSequenceNumber;
        }

        private readonly Dictionary<CacheEntryFromBufferKey, BufferBoundsBinding> _cacheFromBuffer;
        private readonly Dictionary<ulong, CacheEntryFromBuffer> _cacheByContent;
        private readonly Dictionary<CacheEntryFromPoolKey, CacheEntry> _cacheFromPool;
        private readonly LinkedList<CacheEntryFromBuffer> _lruCache;
        private int[] _handleReadScratch = Array.Empty<int>();
        private List<CacheEntryFromBufferKey> _staleBoundsKeys;'''

AC_CTOR_OLD = '''            _cacheFromBuffer = new Dictionary<CacheEntryFromBufferKey, CacheEntryFromBuffer>();
            _cacheFromPool = new Dictionary<CacheEntryFromPoolKey, CacheEntry>();
            _lruCache = [];'''

AC_CTOR_NEW = '''            _cacheFromBuffer = new Dictionary<CacheEntryFromBufferKey, BufferBoundsBinding>();
            _cacheByContent = new Dictionary<ulong, CacheEntryFromBuffer>();
            _cacheFromPool = new Dictionary<CacheEntryFromPoolKey, CacheEntry>();
            _lruCache = [];'''

AC_UPDATE_BUF_OLD = '''        private void UpdateFromBuffer(
            TexturePool texturePool,
            SamplerPool samplerPool,
            ShaderStage stage,
            int stageIndex,
            int textureBufferIndex,
            bool isImage,
            SamplerIndex samplerIndex,
            in TextureBindingInfo bindingInfo)
        {
            (textureBufferIndex, int samplerBufferIndex) = TextureHandle.UnpackSlots(bindingInfo.CbufSlot, textureBufferIndex);

            bool separateSamplerBuffer = textureBufferIndex != samplerBufferIndex;
            bool isCompute = stage == ShaderStage.Compute;

            ref BufferBounds textureBufferBounds = ref _channel.BufferManager.GetUniformBufferBounds(isCompute, stageIndex, textureBufferIndex);
            ref BufferBounds samplerBufferBounds = ref _channel.BufferManager.GetUniformBufferBounds(isCompute, stageIndex, samplerBufferIndex);

            CacheEntryFromBuffer entry = GetOrAddEntry(
                texturePool,
                samplerPool,
                bindingInfo,
                isImage,
                ref textureBufferBounds,
                out bool isNewEntry);

            bool poolsModified = entry.PoolsModified();
            bool isStore = bindingInfo.Flags.HasFlag(TextureUsageFlags.ImageStore);
            bool resScaleUnsupported = bindingInfo.Flags.HasFlag(TextureUsageFlags.ResScaleUnsupported);

            ReadOnlyRegion cachedTextureRegion = default;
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

                if (entry.MatchesHandles(bindingInfo.Handle, bindingInfo.ArrayLength, samplerIndex, cachedTextureBuffer, cachedSamplerBuffer))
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

            if (!isNewEntry)
            {
                entry.Reset();
            }

            PD.Count(PD.Counter.ArrayBufferElements, bindingInfo.ArrayLength);

            int[] cachedHandles = entry.UpdateHandles(
                bindingInfo.Handle,
                bindingInfo.ArrayLength,
                samplerIndex,
                cachedTextureBuffer,
                cachedSamplerBuffer);

            ISampler[] samplers = null;
            ITexture[] textures = null;

            try
            {
                // RewindBox (adapt_array_rebuild_allocations): pool-sized arrays come from the bounded large slots.
                samplers = isImage ? null : RentRebuildScratch(_samplerBindingScratch, _largeSamplerBindingScratch, bindingInfo.ArrayLength);
                textures = RentRebuildScratch(_textureBindingScratch, _largeTextureBindingScratch, bindingInfo.ArrayLength);

                for (int index = 0; index < bindingInfo.ArrayLength; index++)
                {
                    int packedId = cachedHandles[index];
                    int textureId = TextureHandle.UnpackTextureId(packedId);
                    int samplerId;

                    if (samplerIndex == SamplerIndex.ViaHeaderIndex)
                    {
                        samplerId = textureId;
                    }
                    else
                    {
                        samplerId = TextureHandle.UnpackSamplerId(packedId);
                    }

                    ref readonly TextureDescriptor descriptor = ref texturePool.GetForBinding(textureId, bindingInfo.FormatInfo, out Texture texture);

                    if (texture != null)
                    {
                        texture.InBindlessArray = true; // RewindBox (adapt_array_log_membership)
                        entry.NoteMember(texture); // RewindBox (adapt_array_membership_filter)
                        entry.Textures[texture] = texture.InvalidatedSequence;

                        if (isStore)
                        {
                            texture.SignalModified();
                        }

                        if (resScaleUnsupported && texture.ScaleMode != TextureScaleMode.Blacklisted)
                        {
                            // Scaling textures used on arrays is currently not supported.

                            texture.BlacklistScale();
                        }
                    }

                    entry.TextureIds[textureId] = (texture, descriptor);

                    ITexture hostTexture = texture?.GetTargetTexture(bindingInfo.Target);
                    ISampler hostSampler = null;

                    if (!isImage && bindingInfo.Target != Target.TextureBuffer)
                    {
                        Sampler sampler = samplerPool?.Get(samplerId);

                        entry.SamplerIds[samplerId] = (sampler, samplerPool?.GetDescriptorRef(samplerId) ?? default);

                        hostSampler = sampler?.GetHostSampler(texture);
                    }

                    if (hostTexture != null && texture.Target == Target.TextureBuffer)
                    {
                        // Ensure that the buffer texture is using the correct buffer as storage.
                        // Buffers are frequently re-created to accommodate larger data, so we need to re-bind
                        // to ensure we're not using a old buffer that was already deleted.
                        if (isImage)
                        {
                            _channel.BufferManager.SetBufferTextureStorage(stage, entry.ImageArray, hostTexture, texture.Range, bindingInfo, index);
                        }
                        else
                        {
                            _channel.BufferManager.SetBufferTextureStorage(stage, entry.TextureArray, hostTexture, texture.Range, bindingInfo, index);
                        }
                    }
                    else if (isImage)
                    {
                        textures[index] = hostTexture;
                    }
                    else
                    {
                        samplers[index] = hostSampler;
                        textures[index] = hostTexture;
                    }
                }

                if (isImage)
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

                entry.MarkHandlesValid();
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
        }'''

AC_UPDATE_BUF_NEW = '''        private static ulong ComputeBufferContentHash(
            bool isImage,
            Target target,
            int arrayLength,
            TexturePool texturePool,
            SamplerPool samplerPool,
            SamplerIndex samplerIndex,
            ReadOnlySpan<int> handles)
        {
            ulong hash = 14695981039346656037UL;
            hash = (hash ^ (isImage ? 1UL : 0UL)) * 1099511628211UL;
            hash = (hash ^ (ulong)(uint)target) * 1099511628211UL;
            hash = (hash ^ (ulong)(uint)arrayLength) * 1099511628211UL;
            hash = (hash ^ (ulong)(uint)RuntimeHelpers.GetHashCode(texturePool)) * 1099511628211UL;
            hash = (hash ^ (ulong)(uint)RuntimeHelpers.GetHashCode(samplerPool)) * 1099511628211UL;
            hash = (hash ^ (ulong)(uint)samplerIndex) * 1099511628211UL;

            ReadOnlySpan<ulong> pairs = MemoryMarshal.Cast<int, ulong>(handles);
            for (int i = 0; i < pairs.Length; i++)
            {
                hash = (hash ^ pairs[i]) * 1099511628211UL;
            }

            if ((handles.Length & 1) != 0)
            {
                hash = (hash ^ (ulong)(uint)handles[^1]) * 1099511628211UL;
            }

            return hash;
        }

        private void AddToContentMap(CacheEntryFromBuffer entry)
        {
            if (entry.InContentMap)
            {
                return;
            }

            if (_cacheByContent.TryGetValue(entry.ContentHash, out CacheEntryFromBuffer head))
            {
                entry.NextSameHash = head;
            }
            else
            {
                entry.NextSameHash = null;
            }

            _cacheByContent[entry.ContentHash] = entry;
            entry.InContentMap = true;
        }

        private void RemoveFromContentMap(CacheEntryFromBuffer entry)
        {
            if (!entry.InContentMap)
            {
                return;
            }

            if (_cacheByContent.TryGetValue(entry.ContentHash, out CacheEntryFromBuffer head))
            {
                if (ReferenceEquals(head, entry))
                {
                    if (entry.NextSameHash != null)
                    {
                        _cacheByContent[entry.ContentHash] = entry.NextSameHash;
                    }
                    else
                    {
                        _cacheByContent.Remove(entry.ContentHash);
                    }
                }
                else
                {
                    CacheEntryFromBuffer prev = head;
                    while (prev != null && !ReferenceEquals(prev.NextSameHash, entry))
                    {
                        prev = prev.NextSameHash;
                    }

                    if (prev != null)
                    {
                        prev.NextSameHash = entry.NextSameHash;
                    }
                }
            }

            entry.NextSameHash = null;
            entry.InContentMap = false;
        }

        private CacheEntryFromBuffer FindByContent(
            ulong hash,
            bool isImage,
            Target target,
            int arrayLength,
            TexturePool texturePool,
            SamplerPool samplerPool,
            SamplerIndex samplerIndex,
            ReadOnlySpan<int> handles)
        {
            if (!_cacheByContent.TryGetValue(hash, out CacheEntryFromBuffer candidate))
            {
                return null;
            }

            while (candidate != null)
            {
                if (!candidate.Disposed &&
                    candidate.IsImage == isImage &&
                    candidate.Target == target &&
                    candidate.ArrayLength == arrayLength &&
                    ReferenceEquals(candidate.EntryTexturePool, texturePool) &&
                    ReferenceEquals(candidate.EntrySamplerPool, samplerPool) &&
                    candidate.MatchesHandlesSpan(handles, samplerIndex))
                {
                    return candidate;
                }

                candidate = candidate.NextSameHash;
            }

            return null;
        }

        private void TouchLru(CacheEntryFromBuffer entry)
        {
            if (entry.CacheNode != null)
            {
                if (entry.CacheNode != _lruCache.Last)
                {
                    _lruCache.Remove(entry.CacheNode);
                    _lruCache.AddLast(entry.CacheNode);
                }
            }
            else
            {
                entry.CacheNode = _lruCache.AddLast(entry);
            }

            entry.CacheTimestamp = ++_currentTimestamp;
        }

        private void BindBoundsKey(in CacheEntryFromBufferKey key, CacheEntryFromBuffer entry, int sequenceNumber)
        {
            if (_cacheFromBuffer.TryGetValue(key, out BufferBoundsBinding prev))
            {
                if (!ReferenceEquals(prev.Entry, entry))
                {
                    if (prev.Entry != null && !prev.Entry.Disposed && prev.Entry.BoundsRefCount > 0)
                    {
                        prev.Entry.BoundsRefCount--;
                    }

                    entry.BoundsRefCount++;
                }
            }
            else
            {
                entry.BoundsRefCount++;
            }

            _cacheFromBuffer[key] = new BufferBoundsBinding
            {
                Entry = entry,
                LastSequenceNumber = sequenceNumber,
            };
        }

        private static void SendBufferArrayRangeUpdates(
            CacheEntryFromBuffer entry,
            bool isImage,
            ITexture[] textures,
            ISampler[] samplers,
            int length,
            bool hasAnySampler)
        {
            const int BufferDeltaGapLimit = 4;

            if (!isImage && (hasAnySampler || entry.HasNonNullSampler))
            {
                ISampler[] lastSamplers = entry.EnsureLastHostSamplers(length);
                IArrayRangeWriter<ISampler> samplerWriter = entry.TextureArray as IArrayRangeWriter<ISampler>;

                if (samplerWriter != null)
                {
                    int runStart = -1;
                    int runEnd = -1;

                    for (int i = 0; i < length; i++)
                    {
                        ISampler current = samplers[i];
                        if (ReferenceEquals(lastSamplers[i], current))
                        {
                            continue;
                        }

                        lastSamplers[i] = current;

                        if (runStart < 0)
                        {
                            runStart = i;
                            runEnd = i;
                        }
                        else if (i - runEnd - 1 <= BufferDeltaGapLimit)
                        {
                            runEnd = i;
                        }
                        else
                        {
                            samplerWriter.SetRange(runStart, samplers.AsSpan(runStart, runEnd - runStart + 1));
                            runStart = i;
                            runEnd = i;
                        }
                    }

                    if (runStart >= 0)
                    {
                        samplerWriter.SetRange(runStart, samplers.AsSpan(runStart, runEnd - runStart + 1));
                    }
                }
                else
                {
                    bool anySamplerChanged = false;
                    for (int i = 0; i < length; i++)
                    {
                        if (!ReferenceEquals(lastSamplers[i], samplers[i]))
                        {
                            lastSamplers[i] = samplers[i];
                            anySamplerChanged = true;
                        }
                    }

                    if (anySamplerChanged)
                    {
                        entry.TextureArray.SetSamplers(0, samplers);
                    }
                }

                entry.SetHasNonNullSampler(hasAnySampler);
            }

            ITexture[] lastTextures = entry.LastHostTextures;
            IArrayRangeWriter<ITexture> textureWriter = isImage
                ? entry.ImageArray as IArrayRangeWriter<ITexture>
                : entry.TextureArray as IArrayRangeWriter<ITexture>;

            if (textureWriter != null)
            {
                int runStart = -1;
                int runEnd = -1;

                for (int i = 0; i < length; i++)
                {
                    ITexture current = textures[i];
                    if (ReferenceEquals(lastTextures[i], current))
                    {
                        continue;
                    }

                    lastTextures[i] = current;

                    if (runStart < 0)
                    {
                        runStart = i;
                        runEnd = i;
                    }
                    else if (i - runEnd - 1 <= BufferDeltaGapLimit)
                    {
                        runEnd = i;
                    }
                    else
                    {
                        textureWriter.SetRange(runStart, textures.AsSpan(runStart, runEnd - runStart + 1));
                        runStart = i;
                        runEnd = i;
                    }
                }

                if (runStart >= 0)
                {
                    textureWriter.SetRange(runStart, textures.AsSpan(runStart, runEnd - runStart + 1));
                }
            }
            else
            {
                bool anyTextureChanged = false;
                for (int i = 0; i < length; i++)
                {
                    if (!ReferenceEquals(lastTextures[i], textures[i]))
                    {
                        lastTextures[i] = textures[i];
                        anyTextureChanged = true;
                    }
                }

                if (anyTextureChanged)
                {
                    if (isImage)
                    {
                        entry.ImageArray.SetImages(0, textures);
                    }
                    else
                    {
                        entry.TextureArray.SetTextures(0, textures);
                    }
                }
            }
        }

        private void UpdateFromBuffer(
            TexturePool texturePool,
            SamplerPool samplerPool,
            ShaderStage stage,
            int stageIndex,
            int textureBufferIndex,
            bool isImage,
            SamplerIndex samplerIndex,
            in TextureBindingInfo bindingInfo)
        {
            (textureBufferIndex, int samplerBufferIndex) = TextureHandle.UnpackSlots(bindingInfo.CbufSlot, textureBufferIndex);

            bool separateSamplerBuffer = textureBufferIndex != samplerBufferIndex;
            bool isCompute = stage == ShaderStage.Compute;

            ref BufferBounds textureBufferBounds = ref _channel.BufferManager.GetUniformBufferBounds(isCompute, stageIndex, textureBufferIndex);
            ref BufferBounds samplerBufferBounds = ref _channel.BufferManager.GetUniformBufferBounds(isCompute, stageIndex, samplerBufferIndex);

            bool isStore = bindingInfo.Flags.HasFlag(TextureUsageFlags.ImageStore);
            bool resScaleUnsupported = bindingInfo.Flags.HasFlag(TextureUsageFlags.ResScaleUnsupported);
            int arrayLength = bindingInfo.ArrayLength;
            int currentSequenceNumber = _context.SequenceNumber;

            CacheEntryFromBufferKey boundsKey = new(
                isImage,
                bindingInfo,
                texturePool,
                samplerPool,
                ref textureBufferBounds);

            bool hasBounds = _cacheFromBuffer.TryGetValue(boundsKey, out BufferBoundsBinding boundsBinding) &&
                boundsBinding.Entry != null &&
                !boundsBinding.Entry.Disposed;

            CacheEntryFromBuffer boundsEntry = hasBounds ? boundsBinding.Entry : null;
            bool boundsPoolsModified = false;

            if (hasBounds)
            {
                boundsPoolsModified = boundsEntry.PoolsModified();

                if (!boundsPoolsModified &&
                    boundsBinding.LastSequenceNumber == currentSequenceNumber &&
                    boundsEntry.ValidateTextures())
                {
                    TouchLru(boundsEntry);
                    RemoveLeastUsedEntries();
                    boundsEntry.SynchronizeMemory(isStore, resScaleUnsupported);

                    if (isImage)
                    {
                        SetImageArray(stage, bindingInfo, boundsEntry.ImageArray);
                    }
                    else
                    {
                        SetTextureArray(stage, bindingInfo, boundsEntry.TextureArray);
                    }

                    return;
                }
            }

            ReadOnlyRegion cachedTextureRegion = default;
            ReadOnlyRegion cachedSamplerRegion = default;

            try
            {
            cachedTextureRegion = textureBufferBounds.Range.GetSize() == 0
                ? default(ReadOnlyRegion)
                : _channel.MemoryManager.Physical.GetReadOnlyRegion(textureBufferBounds.Range);
            ReadOnlySpan<int> cachedTextureBuffer = MemoryMarshal.Cast<byte, int>(cachedTextureRegion.Span);
            ReadOnlySpan<int> cachedSamplerBuffer;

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

            if (_handleReadScratch.Length < arrayLength)
            {
                _handleReadScratch = new int[arrayLength];
            }

            Span<int> handlesSpan = _handleReadScratch.AsSpan(0, arrayLength);
            const int step = Constants.TextureHandleSizeInBytes / sizeof(int);

            for (int index = 0; index < arrayLength; index++)
            {
                handlesSpan[index] = TextureHandle.ReadPackedId(bindingInfo.Handle + index * step, cachedTextureBuffer, cachedSamplerBuffer);
            }

            CacheEntryFromBuffer entry;
            bool isNewEntry = false;
            bool handlesChanged = false;
            ulong contentHash = 0;

            if (hasBounds && boundsEntry.MatchesHandlesSpan(handlesSpan, samplerIndex))
            {
                boundsBinding.LastSequenceNumber = currentSequenceNumber;
                _cacheFromBuffer[boundsKey] = boundsBinding;
                TouchLru(boundsEntry);
                RemoveLeastUsedEntries();

                if (!boundsPoolsModified && boundsEntry.ValidateTextures())
                {
                    boundsEntry.SynchronizeMemory(isStore, resScaleUnsupported);

                    if (isImage)
                    {
                        SetImageArray(stage, bindingInfo, boundsEntry.ImageArray);
                    }
                    else
                    {
                        SetTextureArray(stage, bindingInfo, boundsEntry.TextureArray);
                    }

                    return;
                }

                entry = boundsEntry;
            }
            else
            {
                contentHash = ComputeBufferContentHash(
                    isImage,
                    bindingInfo.Target,
                    arrayLength,
                    texturePool,
                    samplerPool,
                    samplerIndex,
                    handlesSpan);

                CacheEntryFromBuffer found = FindByContent(
                    contentHash,
                    isImage,
                    bindingInfo.Target,
                    arrayLength,
                    texturePool,
                    samplerPool,
                    samplerIndex,
                    handlesSpan);

                if (found != null)
                {
                    BindBoundsKey(boundsKey, found, currentSequenceNumber);
                    TouchLru(found);
                    RemoveLeastUsedEntries();

                    if (!found.PoolsModified() && found.ValidateTextures())
                    {
                        found.SynchronizeMemory(isStore, resScaleUnsupported);

                        if (isImage)
                        {
                            SetImageArray(stage, bindingInfo, found.ImageArray);
                        }
                        else
                        {
                            SetTextureArray(stage, bindingInfo, found.TextureArray);
                        }

                        return;
                    }

                    entry = found;
                }
                else if (hasBounds && boundsEntry.BoundsRefCount == 1)
                {
                    RemoveFromContentMap(boundsEntry);
                    boundsBinding.LastSequenceNumber = currentSequenceNumber;
                    _cacheFromBuffer[boundsKey] = boundsBinding;
                    TouchLru(boundsEntry);
                    RemoveLeastUsedEntries();
                    entry = boundsEntry;
                    handlesChanged = true;
                }
                else
                {
                    entry = CreateBufferEntry(ref boundsKey, texturePool, samplerPool, bindingInfo, isImage);
                    BindBoundsKey(boundsKey, entry, currentSequenceNumber);
                    TouchLru(entry);
                    RemoveLeastUsedEntries();
                    isNewEntry = true;
                    handlesChanged = true;
                }
            }

            if (!isNewEntry)
            {
                entry.ResetBindingsForRefresh();
            }

            PD.Count(PD.Counter.ArrayBufferElements, arrayLength);

            int[] cachedHandles = (isNewEntry || handlesChanged)
                ? entry.SetHandlesFromSpan(handlesSpan, samplerIndex)
                : entry.CachedHandles;

            ISampler[] samplers = null;
            ITexture[] textures = null;
            bool committed = false;

            try
            {
                // RewindBox (adapt_array_rebuild_allocations): pool-sized arrays come from the bounded large slots.
                samplers = isImage ? null : RentRebuildScratch(_samplerBindingScratch, _largeSamplerBindingScratch, arrayLength);
                textures = RentRebuildScratch(_textureBindingScratch, _largeTextureBindingScratch, arrayLength);

                bool hasTextureBuffer = false;
                bool hasAnySampler = false;

                for (int index = 0; index < arrayLength; index++)
                {
                    int packedId = cachedHandles[index];
                    int textureId = TextureHandle.UnpackTextureId(packedId);
                    int samplerId;

                    if (samplerIndex == SamplerIndex.ViaHeaderIndex)
                    {
                        samplerId = textureId;
                    }
                    else
                    {
                        samplerId = TextureHandle.UnpackSamplerId(packedId);
                    }

                    ref readonly TextureDescriptor descriptor = ref texturePool.GetForBinding(textureId, bindingInfo.FormatInfo, out Texture texture);

                    if (texture != null)
                    {
                        texture.InBindlessArray = true; // RewindBox (adapt_array_log_membership)
                        entry.NoteMember(texture); // RewindBox (adapt_array_membership_filter)
                        entry.Textures[texture] = texture.InvalidatedSequence;

                        if (isStore)
                        {
                            texture.SignalModified();
                        }

                        if (resScaleUnsupported && texture.ScaleMode != TextureScaleMode.Blacklisted)
                        {
                            // Scaling textures used on arrays is currently not supported.

                            texture.BlacklistScale();
                        }
                    }

                    entry.TextureIds[textureId] = (texture, descriptor);

                    ITexture hostTexture = texture?.GetTargetTexture(bindingInfo.Target);
                    ISampler hostSampler = null;

                    if (!isImage && bindingInfo.Target != Target.TextureBuffer)
                    {
                        Sampler sampler = samplerPool?.Get(samplerId);

                        entry.SamplerIds[samplerId] = (sampler, samplerPool?.GetDescriptorRef(samplerId) ?? default);

                        hostSampler = sampler?.GetHostSampler(texture);
                    }

                    if (hostTexture != null && texture.Target == Target.TextureBuffer)
                    {
                        hasTextureBuffer = true;

                        // Ensure that the buffer texture is using the correct buffer as storage.
                        // Buffers are frequently re-created to accommodate larger data, so we need to re-bind
                        // to ensure we're not using a old buffer that was already deleted.
                        if (isImage)
                        {
                            _channel.BufferManager.SetBufferTextureStorage(stage, entry.ImageArray, hostTexture, texture.Range, bindingInfo, index);
                        }
                        else
                        {
                            _channel.BufferManager.SetBufferTextureStorage(stage, entry.TextureArray, hostTexture, texture.Range, bindingInfo, index);
                        }
                    }
                    else if (isImage)
                    {
                        textures[index] = hostTexture;
                    }
                    else
                    {
                        samplers[index] = hostSampler;
                        textures[index] = hostTexture;
                        if (hostSampler != null)
                        {
                            hasAnySampler = true;
                        }
                    }
                }

                if (!isNewEntry && !hasTextureBuffer && entry.HasLastHosts)
                {
                    SendBufferArrayRangeUpdates(entry, isImage, textures, samplers, arrayLength, hasAnySampler);
                }
                else
                {
                    if (isImage)
                    {
                        entry.ImageArray.SetImages(0, textures);
                    }
                    else
                    {
                        if (hasAnySampler || (!isNewEntry && entry.HasNonNullSampler))
                        {
                            entry.TextureArray.SetSamplers(0, samplers);
                        }

                        entry.TextureArray.SetTextures(0, textures);
                    }

                    if (!hasTextureBuffer)
                    {
                        entry.RecordLastHosts(isImage, textures, samplers, arrayLength, hasAnySampler);
                    }
                    else
                    {
                        entry.ClearLastHosts();
                    }
                }

                if (isImage)
                {
                    SetImageArray(stage, bindingInfo, entry.ImageArray);
                }
                else
                {
                    SetTextureArray(stage, bindingInfo, entry.TextureArray);
                }

                entry.MarkHandlesValid();

                if (isNewEntry || handlesChanged)
                {
                    entry.ContentHash = contentHash;
                    AddToContentMap(entry);
                }

                committed = true;
            }
            finally
            {
                if (!committed)
                {
                    RemoveFromContentMap(entry);
                    entry.Reset();
                }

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
        }'''

AC_GET_OR_ADD_OLD = '''        private CacheEntryFromBuffer GetOrAddEntry(
            TexturePool texturePool,
            SamplerPool samplerPool,
            in TextureBindingInfo bindingInfo,
            bool isImage,
            ref BufferBounds textureBufferBounds,
            out bool isNew)
        {
            CacheEntryFromBufferKey key = new(
                isImage,
                bindingInfo,
                texturePool,
                samplerPool,
                ref textureBufferBounds);

            isNew = !_cacheFromBuffer.TryGetValue(key, out CacheEntryFromBuffer entry);

            if (isNew)
            {
                int arrayLength = bindingInfo.ArrayLength;

                if (isImage)
                {
                    IImageArray array = _context.Renderer.CreateImageArray(arrayLength, bindingInfo.Target == Target.TextureBuffer);

                    _cacheFromBuffer.Add(key, entry = new CacheEntryFromBuffer(ref key, array, texturePool, samplerPool));
                }
                else
                {
                    ITextureArray array = _context.Renderer.CreateTextureArray(arrayLength, bindingInfo.Target == Target.TextureBuffer);

                    _cacheFromBuffer.Add(key, entry = new CacheEntryFromBuffer(ref key, array, texturePool, samplerPool));
                }
            }

            if (entry.CacheNode != null)
            {
                _lruCache.Remove(entry.CacheNode);
                _lruCache.AddLast(entry.CacheNode);
            }
            else
            {
                entry.CacheNode = _lruCache.AddLast(entry);
            }

            entry.CacheTimestamp = ++_currentTimestamp;

            RemoveLeastUsedEntries();

            return entry;
        }

        /// <summary>
        /// Remove entries from the cache that have not been used for some time.
        /// </summary>
        private void RemoveLeastUsedEntries()
        {
            LinkedListNode<CacheEntryFromBuffer> nextNode = _lruCache.First;

            while (nextNode != null && _currentTimestamp - nextNode.Value.CacheTimestamp >= MinDeltaForRemoval)
            {
                LinkedListNode<CacheEntryFromBuffer> toRemove = nextNode;
                nextNode = nextNode.Next;
                _cacheFromBuffer.Remove(toRemove.Value.Key);
                _lruCache.Remove(toRemove);

                if (toRemove.Value.Key.IsImage)
                {
                    toRemove.Value.ImageArray.Dispose();
                }
                else
                {
                    toRemove.Value.TextureArray.Dispose();
                }
            }
        }'''

AC_GET_OR_ADD_NEW = '''        private CacheEntryFromBuffer CreateBufferEntry(
            ref CacheEntryFromBufferKey key,
            TexturePool texturePool,
            SamplerPool samplerPool,
            in TextureBindingInfo bindingInfo,
            bool isImage)
        {
            int arrayLength = bindingInfo.ArrayLength;

            if (isImage)
            {
                IImageArray array = _context.Renderer.CreateImageArray(arrayLength, bindingInfo.Target == Target.TextureBuffer);

                return new CacheEntryFromBuffer(ref key, array, texturePool, samplerPool);
            }
            else
            {
                ITextureArray array = _context.Renderer.CreateTextureArray(arrayLength, bindingInfo.Target == Target.TextureBuffer);

                return new CacheEntryFromBuffer(ref key, array, texturePool, samplerPool);
            }
        }

        /// <summary>
        /// Remove entries from the cache that have not been used for some time.
        /// </summary>
        private void RemoveLeastUsedEntries()
        {
            LinkedListNode<CacheEntryFromBuffer> nextNode = _lruCache.First;
            bool removedAny = false;

            while (nextNode != null && _currentTimestamp - nextNode.Value.CacheTimestamp >= MinDeltaForRemoval)
            {
                LinkedListNode<CacheEntryFromBuffer> toRemove = nextNode;
                nextNode = nextNode.Next;
                CacheEntryFromBuffer entry = toRemove.Value;
                _lruCache.Remove(toRemove);
                entry.CacheNode = null;
                entry.Disposed = true;
                RemoveFromContentMap(entry);

                if (_cacheFromBuffer.TryGetValue(entry.Key, out BufferBoundsBinding primaryBinding) &&
                    ReferenceEquals(primaryBinding.Entry, entry))
                {
                    _cacheFromBuffer.Remove(entry.Key);
                }

                removedAny = true;

                if (entry.IsImage)
                {
                    entry.ImageArray.Dispose();
                }
                else
                {
                    entry.TextureArray.Dispose();
                }
            }

            if (removedAny && _cacheFromBuffer.Count > 2048)
            {
                List<CacheEntryFromBufferKey> stale = _staleBoundsKeys ??= new List<CacheEntryFromBufferKey>();
                stale.Clear();

                foreach ((CacheEntryFromBufferKey key, BufferBoundsBinding binding) in _cacheFromBuffer)
                {
                    if (binding.Entry == null || binding.Entry.Disposed)
                    {
                        stale.Add(key);
                    }
                }

                for (int i = 0; i < stale.Count; i++)
                {
                    _cacheFromBuffer.Remove(stale[i]);
                }

                stale.Clear();
            }
        }'''

# --- 4. TextureArray.cs: skip unchanged elements & tight RecordChange in SetRange ---

TA_SAMPLERS_OLD = '''        public void SetRange(int index, ReadOnlySpan<ISampler> samplers)
        {
            // EncodingPolicy.IncrementalArrayDescriptors: a small update keeps the distinct samplers counted, a large one has
            // them counted again at the next use.
            bool counted = _incremental && !_referencesInvalid && samplers.Length <= LargeChange;

            for (int i = 0; i < samplers.Length; i++)
            {
                int slot = index + i;
                // RewindBox (adapt_bindless_retention): preserve delivered exceptions (buffer array null, out-of-range index).
                if (_paged)
                {
                    if ((uint)slot >= (uint)_length)
                    {
                        throw new IndexOutOfRangeException();
                    }
                }
                else
                {
                    _ = _views[slot];
                }

                SamplerHolder previousHolder = counted ? SamplerHolderAt(slot) : null;
                SamplerHolder currentHolder;

                try
                {
                    currentHolder = samplers[i] as SamplerHolder;
                }
                catch
                {
                    currentHolder = null;
                }

                if (_paged)
                {
                    int page = slot >> PageShift;
                    int offset = slot & PageMask;
                    if (currentHolder != null)
                    {
                        EnsureSamplerPage(page)[offset] = currentHolder;
                    }
                    else if (_samplerPages != null && _samplerPages[page] != null)
                    {
                        _samplerPages[page][offset] = null;
                    }
                }
                else
                {
                    if (currentHolder != null && _samplers == null)
                    {
                        _samplers = new SamplerHolder[_views.Length];
                        Inventory(0, (long)_samplers.Length * IntPtr.Size);
                    }

                    if (_samplers != null)
                    {
                        _samplers[slot] = currentHolder;
                    }
                }

                if (counted && _leases)
                {
                    SwapSamplerMember(previousHolder, currentHolder);
                }
                else if (counted)
                {
                    SwapReference(_samplerReferences, previousHolder?.GetSampler(), currentHolder?.GetSampler(), ref _newSamplerReferences);
                }
            }

            if (_incremental)
            {
                _referencesInvalid |= !counted;
                RecordChange(index, samplers.Length);
            }

            SetDirty(storageChanged: false);
        }'''

TA_SAMPLERS_NEW = '''        public void SetRange(int index, ReadOnlySpan<ISampler> samplers)
        {
            // EncodingPolicy.IncrementalArrayDescriptors: a small update keeps the distinct samplers counted, a large one has
            // them counted again at the next use.
            bool counted = _incremental && !_referencesInvalid && samplers.Length <= LargeChange;
            int firstChanged = -1;
            int lastChanged = -1;

            for (int i = 0; i < samplers.Length; i++)
            {
                int slot = index + i;
                // RewindBox (adapt_bindless_retention): preserve delivered exceptions (buffer array null, out-of-range index).
                if (_paged)
                {
                    if ((uint)slot >= (uint)_length)
                    {
                        throw new IndexOutOfRangeException();
                    }
                }
                else
                {
                    _ = _views[slot];
                }

                SamplerHolder previousHolder = SamplerHolderAt(slot);
                SamplerHolder currentHolder;

                try
                {
                    currentHolder = samplers[i] as SamplerHolder;
                }
                catch
                {
                    currentHolder = null;
                }

                // RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): skip no-op elements.
                if (ReferenceEquals(previousHolder, currentHolder))
                {
                    continue;
                }

                if (firstChanged < 0)
                {
                    firstChanged = slot;
                }

                lastChanged = slot;

                if (_paged)
                {
                    int page = slot >> PageShift;
                    int offset = slot & PageMask;
                    if (currentHolder != null)
                    {
                        EnsureSamplerPage(page)[offset] = currentHolder;
                    }
                    else if (_samplerPages != null && _samplerPages[page] != null)
                    {
                        _samplerPages[page][offset] = null;
                    }
                }
                else
                {
                    if (currentHolder != null && _samplers == null)
                    {
                        _samplers = new SamplerHolder[_views.Length];
                        Inventory(0, (long)_samplers.Length * IntPtr.Size);
                    }

                    if (_samplers != null)
                    {
                        _samplers[slot] = currentHolder;
                    }
                }

                if (counted && _leases)
                {
                    SwapSamplerMember(previousHolder, currentHolder);
                }
                else if (counted)
                {
                    SwapReference(_samplerReferences, previousHolder?.GetSampler(), currentHolder?.GetSampler(), ref _newSamplerReferences);
                }
            }

            if (firstChanged < 0)
            {
                return;
            }

            if (_incremental)
            {
                _referencesInvalid |= !counted;
                RecordChange(firstChanged, lastChanged - firstChanged + 1);
            }

            SetDirty(storageChanged: false);
        }'''

TA_TEXTURES_OLD = '''        public void SetRange(int index, ReadOnlySpan<ITexture> textures)
        {
            bool storageChanged = false;
            // EncodingPolicy.IncrementalArrayDescriptors: a small update keeps the distinct views counted, a large one has them
            // counted again at the next use.
            bool counted = _incremental && !_referencesInvalid && textures.Length <= LargeChange;
            // RewindBox (adapt_array_storage_counts): a small change moves the storage counts instead of emptying the set.
            bool countedStorages = _incremental && _storageCountsValid && _storages != null && !_storagesDirty &&
                textures.Length <= LargeChange;

            for (int i = 0; i < textures.Length; i++)
            {
                ITexture texture = textures[i];

                if (texture is TextureBuffer textureBuffer)
                {
                    _bufferTextureRefs[index + i] = textureBuffer;
                }
                else if (texture is TextureView view)
                {
                    int slot = index + i;
                    TextureView previous;
                    if (_paged)
                    {
                        if ((uint)slot >= (uint)_length)
                        {
                            throw new IndexOutOfRangeException();
                        }
                        TextureView[] vp = EnsureViewPage(slot >> PageShift);
                        previous = vp[slot & PageMask];
                        vp[slot & PageMask] = view;
                    }
                    else
                    {
                        previous = _views[slot];
                        _views[slot] = view;
                    }

                    storageChanged |= !ReferenceEquals(previous?.Storage, view.Storage);

                    if (countedStorages && !ReferenceEquals(previous?.Storage, view.Storage))
                    {
                        MoveStorage(previous?.Storage, view.Storage); // RewindBox (adapt_array_storage_counts)
                    }

                    if (counted && _leases)
                    {
                        SwapMember(previous, view); // RewindBox (adapt_array_reference_leases)
                    }
                    else if (counted)
                    {
                        SwapReference(_viewReferences, previous?.GetImageView(), view.GetImageView(), ref _newViewReferences);
                    }
                }
                else if (!_isBuffer)
                {
                    int slot = index + i;
                    TextureView previous;
                    if (_paged)
                    {
                        if ((uint)slot >= (uint)_length)
                        {
                            throw new IndexOutOfRangeException();
                        }
                        TextureView[] vp = _viewPages[slot >> PageShift];
                        if (vp == null)
                        {
                            continue;
                        }
                        previous = vp[slot & PageMask];
                        vp[slot & PageMask] = null;
                    }
                    else
                    {
                        previous = _views[slot];
                        _views[slot] = null;
                    }

                    storageChanged |= previous?.Storage != null;

                    if (countedStorages && previous?.Storage != null)
                    {
                        MoveStorage(previous.Storage, null); // RewindBox (adapt_array_storage_counts)
                    }

                    if (counted && _leases)
                    {
                        SwapMember(previous, null); // RewindBox (adapt_array_reference_leases)
                    }
                    else if (counted)
                    {
                        SwapReference(_viewReferences, previous?.GetImageView(), null, ref _newViewReferences);
                    }
                }
                else
                {
                    _bufferTextureRefs[index + i] = null;
                }
            }

            if (_incremental)
            {
                _referencesInvalid |= !counted;
                RecordChange(index, textures.Length);
            }

            // RewindBox (adapt_array_storage_counts): a counted change has kept the set up to date; any other empties it.
            _storageSetChanged |= storageChanged && countedStorages;
            SetDirty(storageChanged && !countedStorages);
        }'''

TA_TEXTURES_NEW = '''        public void SetRange(int index, ReadOnlySpan<ITexture> textures)
        {
            bool storageChanged = false;
            bool anyBuffer = false;
            int firstChanged = -1;
            int lastChanged = -1;
            // EncodingPolicy.IncrementalArrayDescriptors: a small update keeps the distinct views counted, a large one has them
            // counted again at the next use.
            bool counted = _incremental && !_referencesInvalid && textures.Length <= LargeChange;
            // RewindBox (adapt_array_storage_counts): a small change moves the storage counts instead of emptying the set.
            bool countedStorages = _incremental && _storageCountsValid && _storages != null && !_storagesDirty &&
                textures.Length <= LargeChange;

            for (int i = 0; i < textures.Length; i++)
            {
                ITexture texture = textures[i];

                if (texture is TextureBuffer textureBuffer)
                {
                    _bufferTextureRefs[index + i] = textureBuffer;
                    anyBuffer = true;
                }
                else if (texture is TextureView view)
                {
                    int slot = index + i;
                    TextureView previous;
                    if (_paged)
                    {
                        if ((uint)slot >= (uint)_length)
                        {
                            throw new IndexOutOfRangeException();
                        }
                        TextureView[] vp = _viewPages[slot >> PageShift];
                        previous = vp?[slot & PageMask];
                        if (ReferenceEquals(previous, view))
                        {
                            continue;
                        }
                        vp ??= EnsureViewPage(slot >> PageShift);
                        vp[slot & PageMask] = view;
                    }
                    else
                    {
                        previous = _views[slot];
                        if (ReferenceEquals(previous, view))
                        {
                            continue;
                        }
                        _views[slot] = view;
                    }

                    if (firstChanged < 0)
                    {
                        firstChanged = slot;
                    }

                    lastChanged = slot;

                    storageChanged |= !ReferenceEquals(previous?.Storage, view.Storage);

                    if (countedStorages && !ReferenceEquals(previous?.Storage, view.Storage))
                    {
                        MoveStorage(previous?.Storage, view.Storage); // RewindBox (adapt_array_storage_counts)
                    }

                    if (counted && _leases)
                    {
                        SwapMember(previous, view); // RewindBox (adapt_array_reference_leases)
                    }
                    else if (counted)
                    {
                        SwapReference(_viewReferences, previous?.GetImageView(), view.GetImageView(), ref _newViewReferences);
                    }
                }
                else if (!_isBuffer)
                {
                    int slot = index + i;
                    TextureView previous;
                    if (_paged)
                    {
                        if ((uint)slot >= (uint)_length)
                        {
                            throw new IndexOutOfRangeException();
                        }
                        TextureView[] vp = _viewPages[slot >> PageShift];
                        if (vp == null)
                        {
                            continue;
                        }
                        previous = vp[slot & PageMask];
                        if (previous == null)
                        {
                            continue;
                        }
                        vp[slot & PageMask] = null;
                    }
                    else
                    {
                        previous = _views[slot];
                        if (previous == null)
                        {
                            continue;
                        }
                        _views[slot] = null;
                    }

                    if (firstChanged < 0)
                    {
                        firstChanged = slot;
                    }

                    lastChanged = slot;

                    storageChanged |= previous.Storage != null;

                    if (countedStorages && previous.Storage != null)
                    {
                        MoveStorage(previous.Storage, null); // RewindBox (adapt_array_storage_counts)
                    }

                    if (counted && _leases)
                    {
                        SwapMember(previous, null); // RewindBox (adapt_array_reference_leases)
                    }
                    else if (counted)
                    {
                        SwapReference(_viewReferences, previous.GetImageView(), null, ref _newViewReferences);
                    }
                }
                else
                {
                    _bufferTextureRefs[index + i] = null;
                    anyBuffer = true;
                }
            }

            if (firstChanged < 0 && !anyBuffer)
            {
                return;
            }

            if (_incremental && firstChanged >= 0)
            {
                _referencesInvalid |= !counted;
                RecordChange(firstChanged, lastChanged - firstChanged + 1);
            }

            // RewindBox (adapt_array_storage_counts): a counted change has kept the set up to date; any other empties it.
            _storageSetChanged |= storageChanged && countedStorages;
            SetDirty(storageChanged && !countedStorages);
        }'''

# --- 5. ShaderCollection.cs: O(1) 2-way set-associative WrittenSetCache + single hash ---

SC_CACHE_CLASS_OLD = '''        private sealed class WrittenSetCache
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
        }'''

SC_CACHE_CLASS_NEW = '''        // RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): O(1) 2-way set-associative
        // descriptor cache (bounded <= 16 KiB SOH) replacing linear scan and eliminating double hashing on misses.
        private sealed class WrittenSetCache
        {
            public readonly Auto<DescriptorSetCollection>[] Sets;
            public readonly ulong[] Hashes;
            public readonly byte[] Data;
            public readonly byte[] PairVictim;
            public readonly int Stride;
            public readonly int PairMask;
            public long Generation;

            public WrittenSetCache(int capacity, int stride)
            {
                Sets = new Auto<DescriptorSetCollection>[capacity];
                Hashes = new ulong[capacity];
                Data = stride > 0 ? new byte[capacity * stride] : Array.Empty<byte>();
                int pairs = capacity >= 2 ? capacity >> 1 : 1;
                PairVictim = new byte[pairs];
                PairMask = pairs - 1;
                Stride = stride;
            }
        }'''

SC_METHODS_OLD = '''        public Auto<DescriptorSetCollection> FindWrittenDescriptorSet(int setIndex, ReadOnlySpan<byte> data)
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
        }'''

SC_METHODS_NEW = '''        public Auto<DescriptorSetCollection> FindWrittenDescriptorSet(int setIndex, ReadOnlySpan<byte> data, out ulong hash)
        {
            if (HasMinimalLayout || _plce.SharedWithHelper || data.Length > MaxWrittenDescriptorData)
            {
                hash = 0;
                return null;
            }

            hash = HashDescriptorData(data);

            WrittenSetCache[] caches = _writtenCaches;
            if (caches == null)
            {
                return null;
            }

            WrittenSetCache cache = caches[setIndex];
            if (cache == null || cache.Generation != _plce.DescriptorSetGeneration || cache.Stride != data.Length)
            {
                return null;
            }

            int stride = cache.Stride;
            Auto<DescriptorSetCollection>[] sets = cache.Sets;
            ulong[] hashes = cache.Hashes;
            byte[] buffer = cache.Data;

            if (sets.Length == 1)
            {
                Auto<DescriptorSetCollection> single = sets[0];
                if (single != null && hashes[0] == hash && (stride == 0 || data.SequenceEqual(buffer.AsSpan(0, stride))))
                {
                    return single;
                }

                return null;
            }

            int baseSlot = ((int)(hash ^ (hash >> 32)) & cache.PairMask) << 1;

            Auto<DescriptorSetCollection> way0 = sets[baseSlot];
            if (way0 != null && hashes[baseSlot] == hash && data.SequenceEqual(buffer.AsSpan(baseSlot * stride, stride)))
            {
                return way0;
            }

            Auto<DescriptorSetCollection> way1 = sets[baseSlot + 1];
            if (way1 != null && hashes[baseSlot + 1] == hash && data.SequenceEqual(buffer.AsSpan((baseSlot + 1) * stride, stride)))
            {
                return way1;
            }

            return null;
        }

        /// <summary>
        /// RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): records the set just taken from
        /// the layout's cursor and written through the template with <paramref name="data"/> and precomputed <paramref name="hash"/>.
        /// </summary>
        public void NoteWrittenDescriptorSet(int setIndex, Auto<DescriptorSetCollection> set, ReadOnlySpan<byte> data, ulong hash)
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
                Array.Clear(cache.Sets);
                Array.Clear(cache.PairVictim);
            }

            int slot;
            if (cache.Sets.Length == 1)
            {
                slot = 0;
            }
            else
            {
                int pair = (int)(hash ^ (hash >> 32)) & cache.PairMask;
                int baseSlot = pair << 1;

                if (cache.Sets[baseSlot] == null)
                {
                    slot = baseSlot;
                }
                else if (cache.Sets[baseSlot + 1] == null)
                {
                    slot = baseSlot + 1;
                }
                else
                {
                    byte victim = cache.PairVictim[pair];
                    cache.PairVictim[pair] = (byte)(victim ^ 1);
                    slot = baseSlot + victim;
                }
            }

            if (cache.Stride > 0)
            {
                data.CopyTo(cache.Data.AsSpan(slot * cache.Stride, cache.Stride));
            }

            cache.Hashes[slot] = hash;
            cache.Sets[slot] = set;
        }

        private static int WrittenSetSlotCapacity(int length)
        {
            if (length <= 0)
            {
                return 1;
            }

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
        }'''

# --- 6. DescriptorSetUpdater.cs: direct ReferenceEquals structs, dummy CB cache, TemplateDataWriter.Reserve<T>, single hash, CmdBindDescriptorSets dedup ---

DSU_WRITER_OLD = '''            Span<byte> setData = _setData.AsSpan(0, template.Size);
            DescriptorSetTemplateWriter tu = new(setData);'''

DSU_WRITER_NEW = '''            Span<byte> setData = _setData.AsSpan(0, template.Size);
            TemplateDataWriter tu = new(setData);'''

DSU_REFS_OLD = '''        private record struct BufferRef
        {
            public Auto<DisposableBuffer> Buffer;
            public int Offset;
            public bool Write;

            public BufferRef(Auto<DisposableBuffer> buffer)
            {
                Buffer = buffer;
                Offset = 0;
                Write = true;
            }

            public BufferRef(Auto<DisposableBuffer> buffer, ref BufferRange range)
            {
                Buffer = buffer;
                Offset = range.Offset;
                Write = range.Write;
            }
        }

        private record struct TextureRef
        {
            public ShaderStage Stage;
            public TextureView View;
            public Auto<DisposableImageView> ImageView;
            public Auto<DisposableSampler> Sampler;

            public TextureRef(ShaderStage stage, TextureView view, Auto<DisposableImageView> imageView, Auto<DisposableSampler> sampler)
            {
                Stage = stage;
                View = view;
                ImageView = imageView;
                Sampler = sampler;
            }
        }

        private record struct ImageRef
        {
            public ShaderStage Stage;
            public TextureView View;
            public Auto<DisposableImageView> ImageView;

            public ImageRef(ShaderStage stage, TextureView view, Auto<DisposableImageView> imageView)
            {
                Stage = stage;
                View = view;
                ImageView = imageView;
            }
        }'''

DSU_REFS_NEW = '''        // RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): direct inline pointer/value
        // equality avoids generic EqualityComparer<T>.Default.Equals on 600k-1M descriptor setter calls per 5s,
        // and TemplateDataWriter.Reserve<T> writes directly into setData without touching DescriptorSetTemplateUpdater.cs.
        private ref struct TemplateDataWriter
        {
            private Span<byte> _data;

            public TemplateDataWriter(Span<byte> data)
            {
                _data = data;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public void Push<T>(ReadOnlySpan<T> values) where T : unmanaged
            {
                Span<T> target = MemoryMarshal.Cast<byte, T>(_data);

                values.CopyTo(target);

                _data = _data[(Unsafe.SizeOf<T>() * values.Length)..];
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public Span<T> Reserve<T>(int count) where T : unmanaged
            {
                Span<T> target = MemoryMarshal.Cast<byte, T>(_data)[..count];

                _data = _data[(Unsafe.SizeOf<T>() * count)..];

                return target;
            }
        }

        private struct BufferRef : IEquatable<BufferRef>
        {
            public Auto<DisposableBuffer> Buffer;
            public int Offset;
            public bool Write;

            public BufferRef(Auto<DisposableBuffer> buffer)
            {
                Buffer = buffer;
                Offset = 0;
                Write = true;
            }

            public BufferRef(Auto<DisposableBuffer> buffer, ref BufferRange range)
            {
                Buffer = buffer;
                Offset = range.Offset;
                Write = range.Write;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public readonly bool Equals(BufferRef other)
            {
                return ReferenceEquals(Buffer, other.Buffer) && Offset == other.Offset && Write == other.Write;
            }
        }

        private struct TextureRef : IEquatable<TextureRef>
        {
            public ShaderStage Stage;
            public TextureView View;
            public Auto<DisposableImageView> ImageView;
            public Auto<DisposableSampler> Sampler;

            public TextureRef(ShaderStage stage, TextureView view, Auto<DisposableImageView> imageView, Auto<DisposableSampler> sampler)
            {
                Stage = stage;
                View = view;
                ImageView = imageView;
                Sampler = sampler;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public readonly bool Equals(TextureRef other)
            {
                return Stage == other.Stage &&
                    ReferenceEquals(View, other.View) &&
                    ReferenceEquals(ImageView, other.ImageView) &&
                    ReferenceEquals(Sampler, other.Sampler);
            }
        }

        private struct ImageRef : IEquatable<ImageRef>
        {
            public ShaderStage Stage;
            public TextureView View;
            public Auto<DisposableImageView> ImageView;

            public ImageRef(ShaderStage stage, TextureView view, Auto<DisposableImageView> imageView)
            {
                Stage = stage;
                View = view;
                ImageView = imageView;
            }

            [MethodImpl(MethodImplOptions.AggressiveInlining)]
            public readonly bool Equals(ImageRef other)
            {
                return Stage == other.Stage &&
                    ReferenceEquals(View, other.View) &&
                    ReferenceEquals(ImageView, other.ImageView);
            }
        }'''

DSU_FIELDS_OLD = '''        private readonly BufferHolder _dummyBuffer;
        private readonly TextureView _dummyTexture;
        private readonly SamplerHolder _dummySampler;'''

DSU_FIELDS_NEW = '''        private readonly BufferHolder _dummyBuffer;
        private readonly TextureView _dummyTexture;
        private readonly SamplerHolder _dummySampler;
        private readonly Auto<DisposableImageView> _dummyImageViewAuto;
        private readonly Auto<DisposableSampler> _dummySamplerAuto;
        private ulong _dummyReferencedCbHandle;
        private ImageView _dummyImageViewValue;
        private Silk.NET.Vulkan.Sampler _dummySamplerValue;

        // RewindBox (adapt_pool_cache_buffer_array_content_and_descriptor_fast_paths): per-bind-point tracking of the
        // currently bound DescriptorSet handles on the active command buffer + pipeline layout to elide redundant
        // CmdBindDescriptorSets P/Invoke + MoltenVK calls.
        private ulong _boundGraphicsCbHandle;
        private ulong _boundGraphicsLayoutHandle;
        private ulong[] _boundGraphicsSets = new ulong[16];
        private ulong _boundComputeCbHandle;
        private ulong _boundComputeLayoutHandle;
        private ulong[] _boundComputeSets = new ulong[16];'''

DSU_CTOR_OLD = '''            _templateUpdater = new();
        }'''

DSU_CTOR_NEW = '''            _dummyImageViewAuto = _dummyTexture.GetImageView();
            _dummySamplerAuto = _dummySampler.GetSampler();
            _templateUpdater = new();
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void EnsureDummyReferenced(CommandBufferScoped cbs)
        {
            ulong cbHandle = cbs.CommandBuffer.Handle;
            if (_dummyReferencedCbHandle != cbHandle)
            {
                _dummyImageViewValue = _dummyImageViewAuto.Get(cbs).Value;
                _dummySamplerValue = _dummySamplerAuto.Get(cbs).Value;
                _dummyReferencedCbHandle = cbHandle;
            }
        }

        private void InvalidateBoundDescriptorSets()
        {
            _boundGraphicsCbHandle = 0;
            _boundGraphicsLayoutHandle = 0;
            _boundComputeCbHandle = 0;
            _boundComputeLayoutHandle = 0;
            _dummyReferencedCbHandle = 0;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void BindDescriptorSetIfNeeded(
            CommandBufferScoped cbs,
            PipelineBindPoint pbp,
            PipelineLayout layout,
            int setIndex,
            DescriptorSet[] sets)
        {
            ulong cbHandle = cbs.CommandBuffer.Handle;
            ulong layoutHandle = layout.Handle;

            if (sets.Length == 1 && (uint)setIndex < 64u)
            {
                ulong setHandle = sets[0].Handle;
                if (pbp == PipelineBindPoint.Graphics)
                {
                    if (_boundGraphicsCbHandle != cbHandle || _boundGraphicsLayoutHandle != layoutHandle)
                    {
                        Array.Clear(_boundGraphicsSets);
                        _boundGraphicsCbHandle = cbHandle;
                        _boundGraphicsLayoutHandle = layoutHandle;
                    }

                    if (setIndex >= _boundGraphicsSets.Length)
                    {
                        Array.Resize(ref _boundGraphicsSets, setIndex + 8);
                    }

                    if (_boundGraphicsSets[setIndex] == setHandle && setHandle != 0)
                    {
                        return;
                    }

                    _boundGraphicsSets[setIndex] = setHandle;
                }
                else if (pbp == PipelineBindPoint.Compute)
                {
                    if (_boundComputeCbHandle != cbHandle || _boundComputeLayoutHandle != layoutHandle)
                    {
                        Array.Clear(_boundComputeSets);
                        _boundComputeCbHandle = cbHandle;
                        _boundComputeLayoutHandle = layoutHandle;
                    }

                    if (setIndex >= _boundComputeSets.Length)
                    {
                        Array.Resize(ref _boundComputeSets, setIndex + 8);
                    }

                    if (_boundComputeSets[setIndex] == setHandle && setHandle != 0)
                    {
                        return;
                    }

                    _boundComputeSets[setIndex] = setHandle;
                }
            }
            else
            {
                if (pbp == PipelineBindPoint.Graphics)
                {
                    _boundGraphicsCbHandle = 0;
                }
                else if (pbp == PipelineBindPoint.Compute)
                {
                    _boundComputeCbHandle = 0;
                }
            }

            _gd.Api.CmdBindDescriptorSets(cbs.CommandBuffer, pbp, layout, (uint)setIndex, 1, sets, 0, ReadOnlySpan<uint>.Empty);
        }'''

DSU_COPYFROM_OLD = '''            _pdSequence = other._pdSequence;
            _updateDescriptorCacheCbIndex = true;
            _dirty = DirtyFlags.All;'''

DSU_COPYFROM_NEW = '''            _pdSequence = other._pdSequence;
            _updateDescriptorCacheCbIndex = true;
            _dirty = DirtyFlags.All;
            InvalidateBoundDescriptorSets();'''

DSU_SETIMAGE_OLD = '''                ImageRef newRef = new(stage, view, view.GetIdentityImageView());
                changed = !iRef.Equals(newRef) || _bufferImageRefs[binding] != null;
                iRef = newRef;'''

DSU_SETIMAGE_NEW = '''                ImageRef newRef = new(stage, view, view.GetIdentityImageView());
                bool hadBuffer = _bufferImageRefs[binding] != null;
                changed = !iRef.Equals(newRef) || hadBuffer;
                iRef = newRef;
                if (hadBuffer)
                {
                    _bufferImageRefs[binding] = null;
                }'''

DSU_SETTEX_OLD = '''                TextureRef newRef = new(stage, view, view.GetImageView(), ((SamplerHolder)sampler)?.GetSampler());
                changed = !iRef.Equals(newRef) || _bufferTextureRefs[binding] != null;
                iRef = newRef;'''

DSU_SETTEX_NEW = '''                TextureRef newRef = new(stage, view, view.GetImageView(), ((SamplerHolder)sampler)?.GetSampler());
                bool hadBuffer = _bufferTextureRefs[binding] != null;
                changed = !iRef.Equals(newRef) || hadBuffer;
                iRef = newRef;
                if (hadBuffer)
                {
                    _bufferTextureRefs[binding] = null;
                }'''

DSU_SETTEX_ID_OLD = '''                TextureRef newRef = new(stage, view, view.GetIdentityImageView(), ((SamplerHolder)sampler)?.GetSampler());
                bool changed = !_textureRefs[binding].Equals(newRef) || _bufferTextureRefs[binding] != null;
                _textureRefs[binding] = newRef;'''

DSU_SETTEX_ID_NEW = '''                TextureRef newRef = new(stage, view, view.GetIdentityImageView(), ((SamplerHolder)sampler)?.GetSampler());
                bool hadBuffer = _bufferTextureRefs[binding] != null;
                bool changed = !_textureRefs[binding].Equals(newRef) || hadBuffer;
                _textureRefs[binding] = newRef;
                if (hadBuffer)
                {
                    _bufferTextureRefs[binding] = null;
                }'''

DSU_UPDATE_BIND_OLD = '''                else if (setIndex == PipelineBase.TextureSetIndex)
                {
                    if (!segment.IsArray)
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            Span<DescriptorImageInfo> textures = TemplateScratch(_textures, Constants.MaxTexturesPerStage);

                            for (int i = 0; i < count; i++)
                            {
                                int index = binding + i;
                                ref var texture = ref textures[index];
                                ref var refs = ref _textureRefs[index];

                                texture.ImageView = refs.ImageView?.Get(cbs).Value ?? default;
                                texture.Sampler = refs.Sampler?.Get(cbs).Value ?? default;

                                if (texture.ImageView.Handle == 0)
                                {
                                    texture.ImageView = _dummyTexture.GetImageView().Get(cbs).Value;
                                }

                                if (texture.Sampler.Handle == 0)
                                {
                                    texture.Sampler = _dummySampler.GetSampler().Get(cbs).Value;
                                }
                            }

                            tu.Push<DescriptorImageInfo>(textures.Slice(binding, count));
                        }
                        else
                        {
                            Span<BufferView> bufferTextures = TemplateScratch(_bufferTextures, Constants.MaxTexturesPerStage);

                            for (int i = 0; i < count; i++)
                            {
                                int index = binding + i;
                                bufferTextures[index] = _bufferTextureRefs[index]?.GetBufferView(cbs, false) ?? default;
                            }

                            tu.Push<BufferView>(bufferTextures.Slice(binding, count));
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            tu.Push(_textureArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture, _dummySampler));
                        }
                        else
                        {
                            tu.Push(_textureArrayRefs[binding].Array.GetBufferViews(cbs));
                        }
                    }
                }
                else if (setIndex == PipelineBase.ImageSetIndex)
                {
                    if (!segment.IsArray)
                    {
                        if (segment.Type != ResourceType.BufferImage)
                        {
                            Span<DescriptorImageInfo> images = TemplateScratch(_images, Constants.MaxImagesPerStage);

                            for (int i = 0; i < count; i++)
                            {
                                int index = binding + i;
                                images[index].ImageView = _imageRefs[index].ImageView?.Get(cbs).Value ?? _dummyTexture.GetImageView().Get(cbs).Value;
                            }

                            tu.Push<DescriptorImageInfo>(images.Slice(binding, count));
                        }
                        else
                        {
                            Span<BufferView> bufferImages = TemplateScratch(_bufferImages, Constants.MaxImagesPerStage);

                            for (int i = 0; i < count; i++)
                            {
                                int index = binding + i;
                                bufferImages[index] = _bufferImageRefs[index]?.GetBufferView(cbs, true) ?? default;
                            }

                            tu.Push<BufferView>(bufferImages.Slice(binding, count));
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            tu.Push(_imageArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture));
                        }
                        else
                        {
                            tu.Push(_imageArrayRefs[binding].Array.GetBufferViews(cbs));
                        }
                    }
                }
            }

            // RewindBox (adapt_descriptor_set_reuse): the set this program wrote last at this index, with the same bytes, since
            // its layout's set cursors last restarted, holds what a new set would: it is bound again, nothing written. Get
            // makes the command buffer recording hold it, as for a set taken from the cursor (only a bit test when it does).
            Auto<DescriptorSetCollection> written = program.FindWrittenDescriptorSet(setIndex, setData);
            DescriptorSet[] sets;

            if (written != null)
            {
                sets = written.Get(cbs).GetSets();
            }
            else
            {
                Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                var dsc = taken.Get(cbs);

                if (!program.HasMinimalLayout)
                {
                    if (isNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }
                }

                sets = dsc.GetSets();
                WriteSetData(sets[0], template, setData);
                program.NoteWrittenDescriptorSet(setIndex, taken, setData);

                // RewindBox (adapt_same_program_descriptors): sets written and their descriptors, per window.
                RenderDetail.DescriptorSetWrites[setIndex]++;
                RenderDetail.DescriptorsWritten += descriptorsWritten;
            }

            _gd.Api.CmdBindDescriptorSets(cbs.CommandBuffer, pbp, _program.PipelineLayout, (uint)setIndex, 1, sets, 0, ReadOnlySpan<uint>.Empty);'''

DSU_UPDATE_BIND_NEW = '''                else if (setIndex == PipelineBase.TextureSetIndex)
                {
                    if (!segment.IsArray)
                    {
                        int scratchLimit = EncodingPolicy.BindingSizedDescriptorScratch ? _textures.Length : Constants.MaxTexturesPerStage;
                        if ((uint)binding > (uint)scratchLimit || (uint)(binding + count) > (uint)scratchLimit)
                        {
                            throw new IndexOutOfRangeException();
                        }

                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            Span<DescriptorImageInfo> dst = tu.Reserve<DescriptorImageInfo>(count);

                            for (int i = 0; i < count; i++)
                            {
                                ref var refs = ref _textureRefs[binding + i];
                                ImageView imageView = refs.ImageView?.Get(cbs).Value ?? default;
                                Silk.NET.Vulkan.Sampler sampler = refs.Sampler?.Get(cbs).Value ?? default;

                                if (imageView.Handle == 0 || sampler.Handle == 0)
                                {
                                    EnsureDummyReferenced(cbs);
                                    if (imageView.Handle == 0)
                                    {
                                        imageView = _dummyImageViewValue;
                                    }

                                    if (sampler.Handle == 0)
                                    {
                                        sampler = _dummySamplerValue;
                                    }
                                }

                                dst[i] = new DescriptorImageInfo
                                {
                                    Sampler = sampler,
                                    ImageView = imageView,
                                    ImageLayout = ImageLayout.General,
                                };
                            }
                        }
                        else
                        {
                            Span<BufferView> dst = tu.Reserve<BufferView>(count);

                            for (int i = 0; i < count; i++)
                            {
                                dst[i] = _bufferTextureRefs[binding + i]?.GetBufferView(cbs, false) ?? default;
                            }
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            tu.Push(_textureArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture, _dummySampler));
                        }
                        else
                        {
                            tu.Push(_textureArrayRefs[binding].Array.GetBufferViews(cbs));
                        }
                    }
                }
                else if (setIndex == PipelineBase.ImageSetIndex)
                {
                    if (!segment.IsArray)
                    {
                        int scratchLimit = EncodingPolicy.BindingSizedDescriptorScratch ? _images.Length : Constants.MaxImagesPerStage;
                        if ((uint)binding > (uint)scratchLimit || (uint)(binding + count) > (uint)scratchLimit)
                        {
                            throw new IndexOutOfRangeException();
                        }

                        if (segment.Type != ResourceType.BufferImage)
                        {
                            Span<DescriptorImageInfo> dst = tu.Reserve<DescriptorImageInfo>(count);

                            for (int i = 0; i < count; i++)
                            {
                                Auto<DisposableImageView> imageAuto = _imageRefs[binding + i].ImageView;
                                ImageView imageView;
                                if (imageAuto != null)
                                {
                                    imageView = imageAuto.Get(cbs).Value;
                                }
                                else
                                {
                                    EnsureDummyReferenced(cbs);
                                    imageView = _dummyImageViewValue;
                                }

                                dst[i] = new DescriptorImageInfo
                                {
                                    ImageView = imageView,
                                    ImageLayout = ImageLayout.General,
                                };
                            }
                        }
                        else
                        {
                            Span<BufferView> dst = tu.Reserve<BufferView>(count);

                            for (int i = 0; i < count; i++)
                            {
                                dst[i] = _bufferImageRefs[binding + i]?.GetBufferView(cbs, true) ?? default;
                            }
                        }
                    }
                    else
                    {
                        if (segment.Type != ResourceType.BufferTexture)
                        {
                            tu.Push(_imageArrayRefs[binding].Array.GetImageInfos(_gd, cbs, _dummyTexture));
                        }
                        else
                        {
                            tu.Push(_imageArrayRefs[binding].Array.GetBufferViews(cbs));
                        }
                    }
                }
            }

            // RewindBox (adapt_descriptor_set_reuse): the set this program wrote last at this index, with the same bytes, since
            // its layout's set cursors last restarted, holds what a new set would: it is bound again, nothing written. Get
            // makes the command buffer recording hold it, as for a set taken from the cursor (only a bit test when it does).
            Auto<DescriptorSetCollection> written = program.FindWrittenDescriptorSet(setIndex, setData, out ulong setHash);
            DescriptorSet[] sets;

            if (written != null)
            {
                sets = written.Get(cbs).GetSets();
            }
            else
            {
                Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                var dsc = taken.Get(cbs);

                if (!program.HasMinimalLayout)
                {
                    if (isNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }
                }

                sets = dsc.GetSets();
                WriteSetData(sets[0], template, setData);
                program.NoteWrittenDescriptorSet(setIndex, taken, setData, setHash);

                // RewindBox (adapt_same_program_descriptors): sets written and their descriptors, per window.
                RenderDetail.DescriptorSetWrites[setIndex]++;
                RenderDetail.DescriptorsWritten += descriptorsWritten;
            }

            BindDescriptorSetIfNeeded(cbs, pbp, _program.PipelineLayout, setIndex, sets);'''

DSU_BIND_NO_TEMPLATE_OLD = '''            var sets = dsc.GetSets();

            _gd.Api.CmdBindDescriptorSets(cbs.CommandBuffer, pbp, _program.PipelineLayout, (uint)setIndex, 1, sets, 0, ReadOnlySpan<uint>.Empty);
        }


        [MethodImpl(MethodImplOptions.AggressiveInlining)]'''

DSU_BIND_NO_TEMPLATE_NEW = '''            var sets = dsc.GetSets();

            BindDescriptorSetIfNeeded(cbs, pbp, _program.PipelineLayout, setIndex, sets);
        }


        [MethodImpl(MethodImplOptions.AggressiveInlining)]'''

DSU_BIND_FALLBACK_OLD = '''            var sets = dsc.GetSets();

            _gd.Api.CmdBindDescriptorSets(cbs.CommandBuffer, pbp, _program.PipelineLayout, (uint)setIndex, 1, sets, 0, ReadOnlySpan<uint>.Empty);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void UpdateAndBindUniformBufferPd'''

DSU_BIND_FALLBACK_NEW = '''            var sets = dsc.GetSets();

            BindDescriptorSetIfNeeded(cbs, pbp, _program.PipelineLayout, setIndex, sets);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void UpdateAndBindUniformBufferPd'''

DSU_PD_OLD = '''            if (updatedBindings > 0)
            {
                DescriptorSetTemplate template = _program.GetPushDescriptorTemplate(updatedBindings);
                _templateUpdater.CommitPushDescriptor(_gd, cbs, template, _program.PipelineLayout);
            }'''

DSU_PD_NEW = '''            if (updatedBindings > 0)
            {
                DescriptorSetTemplate template = _program.GetPushDescriptorTemplate(updatedBindings);
                _templateUpdater.CommitPushDescriptor(_gd, cbs, template, _program.PipelineLayout);
                ulong layoutHandle = _program.PipelineLayout.Handle;
                if (_program.IsCompute)
                {
                    if (_boundComputeLayoutHandle != layoutHandle)
                    {
                        _boundComputeCbHandle = 0;
                        _boundComputeLayoutHandle = 0;
                    }
                    else
                    {
                        _boundComputeSets[0] = 0;
                    }
                }
                else
                {
                    if (_boundGraphicsLayoutHandle != layoutHandle)
                    {
                        _boundGraphicsCbHandle = 0;
                        _boundGraphicsLayoutHandle = 0;
                    }
                    else
                    {
                        _boundGraphicsSets[0] = 0;
                    }
                }
            }'''

DSU_EXTRA_OLD = '''                    if (sets != null)
                    {
                        _gd.Api.CmdBindDescriptorSets(cbs.CommandBuffer, pbp, _program.PipelineLayout, (uint)setIndex, 1, sets, 0, ReadOnlySpan<uint>.Empty);
                    }'''

DSU_EXTRA_NEW = '''                    if (sets != null)
                    {
                        BindDescriptorSetIfNeeded(cbs, pbp, _program.PipelineLayout, setIndex, sets);
                    }'''

DSU_SIG_CB_OLD = '''        public void SignalCommandBufferChange()
        {
            _updateDescriptorCacheCbIndex = true;
            _dirty = DirtyFlags.All;

            _uniformSet.Clear();
            _storageSet.Clear();
            AdvancePdSequence();
        }'''

DSU_SIG_CB_NEW = '''        public void SignalCommandBufferChange()
        {
            _updateDescriptorCacheCbIndex = true;
            _dirty = DirtyFlags.All;

            _uniformSet.Clear();
            _storageSet.Clear();
            AdvancePdSequence();
            InvalidateBoundDescriptorSets();
        }'''


def _sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def apply(source):
    for rel, expected in BASELINE.items():
        actual = _sha(source / rel)
        assert actual == expected, f'{rel}: expected {expected}, got {actual}'

    pool_cache = source / POOL_CACHE
    once(pool_cache, PC_OLD, PC_NEW)

    bindings_manager = source / BINDINGS_MANAGER
    once(bindings_manager, TBM_SET_OLD, TBM_SET_NEW)
    once(bindings_manager, TBM_GET_OLD, TBM_GET_NEW)

    array_cache = source / ARRAY_CACHE
    once(array_cache, AC_USING_OLD, AC_USING_NEW)
    once(array_cache, AC_ENTRY_OLD, AC_ENTRY_NEW)
    once(array_cache, AC_FIELDS_OLD, AC_FIELDS_NEW)
    once(array_cache, AC_CTOR_OLD, AC_CTOR_NEW)
    once(array_cache, AC_UPDATE_BUF_OLD, AC_UPDATE_BUF_NEW)
    once(array_cache, AC_GET_OR_ADD_OLD, AC_GET_OR_ADD_NEW)

    texture_array = source / TEXTURE_ARRAY
    once(texture_array, TA_SAMPLERS_OLD, TA_SAMPLERS_NEW)
    once(texture_array, TA_TEXTURES_OLD, TA_TEXTURES_NEW)

    shader_collection = source / SHADER_COLLECTION
    once(shader_collection, SC_CACHE_CLASS_OLD, SC_CACHE_CLASS_NEW)
    once(shader_collection, SC_METHODS_OLD, SC_METHODS_NEW)

    descriptor_updater = source / DESCRIPTOR_UPDATER
    once(descriptor_updater, DSU_REFS_OLD, DSU_REFS_NEW)
    once(descriptor_updater, DSU_FIELDS_OLD, DSU_FIELDS_NEW)
    once(descriptor_updater, DSU_CTOR_OLD, DSU_CTOR_NEW)
    once(descriptor_updater, DSU_COPYFROM_OLD, DSU_COPYFROM_NEW)
    once(descriptor_updater, DSU_SETIMAGE_OLD, DSU_SETIMAGE_NEW)
    once(descriptor_updater, DSU_SETTEX_OLD, DSU_SETTEX_NEW)
    once(descriptor_updater, DSU_SETTEX_ID_OLD, DSU_SETTEX_ID_NEW)
    once(descriptor_updater, DSU_WRITER_OLD, DSU_WRITER_NEW)
    once(descriptor_updater, DSU_UPDATE_BIND_OLD, DSU_UPDATE_BIND_NEW)
    once(descriptor_updater, DSU_BIND_NO_TEMPLATE_OLD, DSU_BIND_NO_TEMPLATE_NEW)
    once(descriptor_updater, DSU_BIND_FALLBACK_OLD, DSU_BIND_FALLBACK_NEW)
    once(descriptor_updater, DSU_PD_OLD, DSU_PD_NEW)
    once(descriptor_updater, DSU_EXTRA_OLD, DSU_EXTRA_NEW)
    once(descriptor_updater, DSU_SIG_CB_OLD, DSU_SIG_CB_NEW)

    return [
        pool_cache,
        bindings_manager,
        array_cache,
        texture_array,
        shader_collection,
        descriptor_updater,
    ]
