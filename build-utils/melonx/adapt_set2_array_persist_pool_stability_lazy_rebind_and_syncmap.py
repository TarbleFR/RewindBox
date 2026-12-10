#!/usr/bin/env python3
"""Lot 44 (Segment 17 IPA 910 / Lot 43 deep optimization):
1. Axis D23 — Compact array-sequence keying for Set 2 (TextureSetIndex) shaders containing
   incremental non-buffer TextureArrays (DescriptorSetUpdater + TextureArray + ShaderCollection):
   keys PersistentSetCache / WrittenSetCache on compact SOH scalar handles + (ArrayId, ChangeSequence)
   instead of copying 12-98 KiB into _setData or bypassing caches (>16 KiB MaxWrittenDescriptorData);
   on hit skips GetImageInfos, MaterializePagedImageInfos (no LOH alloc), _setData copy, hash, set
   allocation, and vkUpdateDescriptorSetWithTemplate; on miss streams paged arrays directly into
   _setData without LOH flat allocation. Also raises Set 2/3 PersistentSetSlotCapacity for 8-16 KiB
   from 1 to 4 ways (<= 64 KiB SOH).
2. Axis D24/B17 — Descriptor pool churn elimination (PipelineLayoutCacheEntry + PipelineLayoutCache +
   DescriptorSetManager + ShaderCollection): tracks active working-set demand per (layout, set) across
   all 16 CB slots instead of trimming individual borrowed slots (was releasing ~7,060 sets & creating
   ~604 pools / 30 s while cached total stayed flat at ~21.6k); adds 2-hit admission filter on Set 0
   Uniform PersistentSetCache + 4096-draw streaming bypass so streaming UBO shaders never allocate
   wasted persistent sets/Data; extends 32-set rollover pools to <= 128 descriptors (all normal VS+FS
   Set 2 layouts) and exact 8-set pools to <= 512 descriptors.
3. Axis D25 — Lazy draw-time Rebind for Index/Vertex buffers + O(1) mirror bounds (PipelineBase +
   BufferHolder): stops BufferSetData -> Rebind from eagerly creating throwaway StagingBuffer mirrors,
   calling CmdBindIndexBuffer/CmdBindVertexBuffers2, or triggering mid-pass ClearMirrors pass breaks
   before DrawIndexed; adds O(1) [minOffset, maxEnd) bounds & settled-buffer fast path in BufferHolder.
4. Axis D26 — Bounded 8-entry per-TextureBuffer VkBufferView reuse cache + exact StorageVersion dirty
   elision (TextureBuffer + DescriptorSetUpdater): eliminates vkCreateBufferView/vkDestroyBufferView
   churn and DescriptorResourceEpoch._imageRing invalidations on repeating dynamic buffer-texture slices,
   and skips redundant DirtyFlags.Texture/Image marks when TextureBuffer storage is unchanged.
5. Axis D27 — Multi-segment streaming Uniform stackalloc fast path (DescriptorSetUpdater) + waiter-gated
   SyncMap.AssignSync (SyncMap): extends zero-overhead streaming Set 0 writes to multi-segment VS+FS
   graphics shaders (<= 36 UBO bindings on stack) and avoids ~2,400/5 s AutoResetEvent.Set() kernel
   signals when no thread awaits WaitSyncAvailability.
"""
import hashlib
from pathlib import Path

TEXTURE_ARRAY = 'src/Ryujinx.Graphics.Vulkan/TextureArray.cs'
TEXTURE_BUFFER = 'src/Ryujinx.Graphics.Vulkan/TextureBuffer.cs'
SHADER_COLLECTION = 'src/Ryujinx.Graphics.Vulkan/ShaderCollection.cs'
DESCRIPTOR_UPDATER = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetUpdater.cs'
PLCE = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCacheEntry.cs'
PLC = 'src/Ryujinx.Graphics.Vulkan/PipelineLayoutCache.cs'
DSM = 'src/Ryujinx.Graphics.Vulkan/DescriptorSetManager.cs'
PIPELINE_BASE = 'src/Ryujinx.Graphics.Vulkan/PipelineBase.cs'
BUFFER_HOLDER = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
SYNC_MAP = 'src/Ryujinx.Graphics.GAL/Multithreading/SyncMap.cs'

BASELINE = {
    TEXTURE_ARRAY: 'c55c3ab4bd1e56b44542f4888e07eb41e79b2f189026f7f4c71e9a2d912fc8fa',
    TEXTURE_BUFFER: 'd9605cd8ed55f0bb749dc0390445ccd13540935d10fa5068175ef35a2c043fc5',
    SHADER_COLLECTION: 'ce502e10a349c2a6dc69ee941094d4ceb1141c95955fb72935eef013911311ab',
    DESCRIPTOR_UPDATER: 'b3953b89f48302c3ac3f8bf3da1e2c20ad7b9714b5de4d92dfd4af8a7e3605e1',
    PLCE: '9d6ba549fa75d9093db81a025e5fd4ebe4ec39ca87b4807c732bbce0a7ec67c2',
    PLC: '085b43ef1709fe0b8e07d121166c0e5833bc49de8c4380cbb0002d9216a17bac',
    DSM: 'b297bc4bf2c5291a566fe395749319d1db7255c2b6742b90bfa90efdef1b32c2',
    PIPELINE_BASE: 'a33d139896db26bb2244294d04c1acce9846525ff539b3eb66c1e0479c629118',
    BUFFER_HOLDER: '3529204ee7d99efbf8c563df8d8c6a7b5b47b1ff4d152eae6fc711fa63cdad3e',
    SYNC_MAP: 'db9f32728fbba061aa16ab6d2021c0c5ba4d4f1c97bb501e38f57cced689bcb8',
}


def once(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding='utf-8-sig')
    assert text.count(old) == 1, (str(path), old[:100], text.count(old))
    path.write_text(text.replace(old, new, 1), encoding='utf-8', newline='\n')


# ---------------------------------------------------------------------------
# 1. TextureArray.cs: monotonic ArrayId, EnsureReferencesAndSequence, CopyImageInfosTo
# ---------------------------------------------------------------------------
TA_ID_OLD = '''        private readonly VulkanRenderer _gd;'''

TA_ID_NEW = '''        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): monotonic identity
        // for compact Set 2 TextureArray descriptor-set caching without copying full DescriptorImageInfo payloads.
        private static long _nextArrayId;
        private readonly long _arrayId = System.Threading.Interlocked.Increment(ref _nextArrayId);

        internal bool IsIncremental => _incremental;
        internal int Length => _length;
        internal long ArrayId => _arrayId;

        private readonly VulkanRenderer _gd;'''

TA_COPY_OLD = '''        private DescriptorImageInfo[] MaterializePagedImageInfos(ImageView dummyView, Silk.NET.Vulkan.Sampler dummySmp)
        {
            EnsureDummyPage(dummyView, dummySmp);

            DescriptorImageInfo[] flat = new DescriptorImageInfo[_length];
            for (int p = 0; p < _texturePages.Length; p++)
            {
                int pageBase = p << PageShift;
                int len = PageLength(p);
                DescriptorImageInfo[] src = _texturePages[p] ?? _dummyPage;
                src.AsSpan(0, len).CopyTo(flat.AsSpan(pageBase, len));
            }
            return flat;
        }'''

TA_COPY_NEW = '''        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): update CB ownership
        // references and dirty elements, returning the authoritative change sequence for compact Set 2 caching.
        internal long EnsureReferencesAndSequence(CommandBufferScoped cbs, TextureView dummyTexture, SamplerHolder dummySampler)
        {
            AddReferences(cbs, dummyTexture, dummySampler);
            RefreshValues(dummyTexture, dummySampler);
            return _changeSequence;
        }

        // Stream resolved DescriptorImageInfo elements straight into the caller's template buffer without
        // allocating a flat LOH array when _paged is true.
        internal void CopyImageInfosTo(Span<DescriptorImageInfo> destination, TextureView dummyTexture, SamplerHolder dummySampler)
        {
            ImageView dummyView = (_dummyView ??= dummyTexture.GetImageView()).GetUnsafe().Value;
            Silk.NET.Vulkan.Sampler dummySmp = (_dummySampler ??= dummySampler.GetSampler()).GetUnsafe().Value;
            int filled;

            if (_paged)
            {
                EnsureDummyPage(dummyView, dummySmp);
                filled = Math.Min(_length, destination.Length);
                for (int p = 0; p < _texturePages.Length; p++)
                {
                    int pageBase = p << PageShift;
                    if (pageBase >= filled)
                    {
                        break;
                    }

                    int len = Math.Min(PageLength(p), filled - pageBase);
                    DescriptorImageInfo[] src = _texturePages[p] ?? _dummyPage;
                    src.AsSpan(0, len).CopyTo(destination.Slice(pageBase, len));
                }
            }
            else
            {
                filled = Math.Min(_textures.Length, destination.Length);
                _textures.AsSpan(0, filled).CopyTo(destination);
            }

            if (filled < destination.Length)
            {
                destination[filled..].Fill(new DescriptorImageInfo
                {
                    ImageLayout = ImageLayout.General,
                    ImageView = dummyView,
                    Sampler = dummySmp,
                });
            }
        }

        private DescriptorImageInfo[] MaterializePagedImageInfos(ImageView dummyView, Silk.NET.Vulkan.Sampler dummySmp)
        {
            EnsureDummyPage(dummyView, dummySmp);

            DescriptorImageInfo[] flat = new DescriptorImageInfo[_length];
            for (int p = 0; p < _texturePages.Length; p++)
            {
                int pageBase = p << PageShift;
                int len = PageLength(p);
                DescriptorImageInfo[] src = _texturePages[p] ?? _dummyPage;
                src.AsSpan(0, len).CopyTo(flat.AsSpan(pageBase, len));
            }
            return flat;
        }'''


# ---------------------------------------------------------------------------
# 2. TextureBuffer.cs: bounded 8-entry VkBufferView cache + StorageVersion tracking
# ---------------------------------------------------------------------------
TB_FIELDS_OLD = '''        private BufferHandle _bufferHandle;
        private int _offset;
        private int _size;
        private Auto<DisposableBufferView> _bufferView;

        private int _bufferCount;
        private BufferHolder _bufferIdentity;'''

TB_FIELDS_NEW = '''        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): bounded per-TextureBuffer
        // view cache for repeating dynamic slices on the same BufferHolder, plus monotonic storage versions for
        // exact DescriptorSetUpdater dirty elision and reduced DescriptorResourceEpoch._imageRing invalidations.
        private const int ViewCacheCapacity = 8;

        private struct CachedViewEntry
        {
            public BufferHandle Handle;
            public int Offset;
            public int Size;
            public Auto<DisposableBufferView> View;
        }

        private BufferHandle _bufferHandle;
        private int _offset;
        private int _size;
        private Auto<DisposableBufferView> _bufferView;

        private int _bufferCount;
        private BufferHolder _bufferIdentity;

        private CachedViewEntry[] _viewCache;
        private int _viewCacheCount;
        private int _viewCacheNextEvict;
        private int _storageVersion;

        internal static int GlobalStorageVersion;
        internal int StorageVersion => _storageVersion;'''

TB_RELEASE_OLD = '''        private void ReleaseImpl()
        {
            _bufferView?.Dispose();
            _bufferView = null;
        }'''

TB_RELEASE_NEW = '''        private void ReleaseCachedViews()
        {
            if (_viewCache != null && _viewCacheCount > 0)
            {
                for (int i = 0; i < _viewCacheCount; i++)
                {
                    _viewCache[i].View?.Dispose();
                    _viewCache[i] = default;
                }

                _viewCacheCount = 0;
                _viewCacheNextEvict = 0;
            }
        }

        private void ReleaseImpl()
        {
            _bufferView?.Dispose();
            _bufferView = null;
            ReleaseCachedViews();
            _storageVersion++;
            GlobalStorageVersion++;
        }'''

TB_SETSTORAGE_OLD = '''            _bufferHandle = buffer.Handle;
            _offset = buffer.Offset;
            _size = buffer.Size;
            _bufferIdentity = identity;

            ReleaseImpl();'''

TB_SETSTORAGE_NEW = '''            BufferHandle oldHandle = _bufferHandle;
            int oldOffset = _offset;
            int oldSize = _size;
            Auto<DisposableBufferView> oldView = _bufferView;
            bool sameIdentity = identity != null && ReferenceEquals(_bufferIdentity, identity);

            _bufferHandle = buffer.Handle;
            _offset = buffer.Offset;
            _size = buffer.Size;
            _bufferIdentity = identity;

            if (sameIdentity)
            {
                Auto<DisposableBufferView> reused = null;
                int hitIndex = -1;

                if (_viewCache != null)
                {
                    for (int i = 0; i < _viewCacheCount; i++)
                    {
                        ref CachedViewEntry entry = ref _viewCache[i];
                        if (entry.Handle == buffer.Handle && entry.Offset == buffer.Offset && entry.Size == buffer.Size)
                        {
                            reused = entry.View;
                            hitIndex = i;
                            break;
                        }
                    }
                }

                if (hitIndex >= 0)
                {
                    if (oldView != null)
                    {
                        _viewCache[hitIndex] = new CachedViewEntry
                        {
                            Handle = oldHandle,
                            Offset = oldOffset,
                            Size = oldSize,
                            View = oldView,
                        };
                    }
                    else
                    {
                        int last = --_viewCacheCount;
                        if (hitIndex != last)
                        {
                            _viewCache[hitIndex] = _viewCache[last];
                        }

                        _viewCache[last] = default;
                    }

                    _bufferView = reused;
                }
                else
                {
                    if (oldView != null)
                    {
                        _viewCache ??= new CachedViewEntry[ViewCacheCapacity];

                        if (_viewCacheCount < ViewCacheCapacity)
                        {
                            _viewCache[_viewCacheCount++] = new CachedViewEntry
                            {
                                Handle = oldHandle,
                                Offset = oldOffset,
                                Size = oldSize,
                                View = oldView,
                            };
                        }
                        else
                        {
                            int evict = _viewCacheNextEvict;
                            _viewCache[evict].View?.Dispose();
                            _viewCache[evict] = new CachedViewEntry
                            {
                                Handle = oldHandle,
                                Offset = oldOffset,
                                Size = oldSize,
                                View = oldView,
                            };
                            _viewCacheNextEvict = (evict + 1) & (ViewCacheCapacity - 1);
                        }
                    }

                    _bufferView = null;
                }

                _storageVersion++;
                GlobalStorageVersion++;
            }
            else
            {
                ReleaseImpl();
            }'''


# ---------------------------------------------------------------------------
# 3. ShaderCollection.cs: Set2HasTextureArray, 2-hit Set 0 persistent admission,
#    4096 streaming bypass, 4-way 8..16 KiB Set 2/3 capacity
# ---------------------------------------------------------------------------
SC_PROP_OLD = '''        public ResourceBindingSegment[][] BindingSegments { get; }
        internal DescriptorSetUpdater.DirtyFlags BufferViewDirtyFlags { get; }'''

SC_PROP_NEW = '''        public ResourceBindingSegment[][] BindingSegments { get; }
        internal DescriptorSetUpdater.DirtyFlags BufferViewDirtyFlags { get; }
        internal bool Set2HasTextureArray { get; }'''

SC_PSC_FIELDS_OLD = '''            public int LastHitEpoch;
            public int ConsecutiveMisses;
            public int BypassRemaining;'''

SC_PSC_FIELDS_NEW = '''            public int LastHitEpoch;
            public int ConsecutiveMisses;
            public int BypassRemaining;
            // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): 4-slot 2-hit
            // admission filter for Set 0 Uniform persistent caching so streaming UBO shaders never allocate
            // wasted sets while alternating 2..4 UBO working sets still admit cleanly.
            public ulong LastProbeHash0;
            public ulong LastProbeHash1;
            public ulong LastProbeHash2;
            public ulong LastProbeHash3;

            public bool MatchOrRecordProbeHash(ulong hash)
            {
                ulong key = hash == 0 ? 1UL : hash;
                if (LastProbeHash0 == key || LastProbeHash1 == key || LastProbeHash2 == key || LastProbeHash3 == key)
                {
                    return true;
                }

                LastProbeHash3 = LastProbeHash2;
                LastProbeHash2 = LastProbeHash1;
                LastProbeHash1 = LastProbeHash0;
                LastProbeHash0 = key;
                return false;
            }

            public void ClearProbeHashes()
            {
                LastProbeHash0 = 0;
                LastProbeHash1 = 0;
                LastProbeHash2 = 0;
                LastProbeHash3 = 0;
            }'''

SC_PSC_RELEASE_OLD = '''                Data = null;
                return freed;'''

SC_PSC_RELEASE_NEW = '''                Data = null;
                ClearProbeHashes();
                return freed;'''

SC_CTOR_OLD = '''            BindingSegments = BuildBindingSegments(resourceLayout.SetUsages, out bool usesBufferTextures);
            BufferViewDirtyFlags = DescriptorSetUpdater.BufferViewSets(BindingSegments);'''

SC_CTOR_NEW = '''            BindingSegments = BuildBindingSegments(resourceLayout.SetUsages, out bool usesBufferTextures);
            BufferViewDirtyFlags = DescriptorSetUpdater.BufferViewSets(BindingSegments);
            Set2HasTextureArray = HasIncrementalArrayCandidateInSet2(BindingSegments);'''

SC_HELPER_OLD = '''        private static ResourceBindingSegment[][] BuildBindingSegments(ReadOnlyCollection<ResourceUsageCollection> setUsages, out bool usesBufferTextures)'''

SC_HELPER_NEW = '''        private static bool HasIncrementalArrayCandidateInSet2(ResourceBindingSegment[][] segments)
        {
            if (segments.Length <= PipelineBase.TextureSetIndex)
            {
                return false;
            }

            bool hasImageArray = false;
            foreach (ResourceBindingSegment segment in segments[PipelineBase.TextureSetIndex])
            {
                if (segment.IsArray)
                {
                    if (segment.Type == ResourceType.BufferTexture)
                    {
                        return false;
                    }

                    hasImageArray = true;
                }
            }

            return hasImageArray;
        }

        private static ResourceBindingSegment[][] BuildBindingSegments(ReadOnlyCollection<ResourceUsageCollection> setUsages, out bool usesBufferTextures)'''

SC_WRITTEN_BYPASS_OLD = '''            if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 32)
            {
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 1024;
                Array.Clear(cache.Sets);
                cache.Data = null;
                return;
            }'''

SC_WRITTEN_BYPASS_NEW = '''            if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 32)
            {
                cache.ConsecutiveMisses = 0;
                cache.BypassRemaining = 4096;
                Array.Clear(cache.Sets);
                cache.Data = null;
                return;
            }'''

SC_PERSIST_SINGLE_OLD = '''                    cache.ConsecutiveMisses = 0;
                    cache.BypassRemaining = 0;
                    hit = true;
                    return single;
                }

                if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 16)
                {
                    cache.BypassRemaining = 1024;
                    return null;
                }'''

SC_PERSIST_SINGLE_NEW = '''                    cache.ConsecutiveMisses = 0;
                    cache.BypassRemaining = 0;
                    cache.ClearProbeHashes();
                    hit = true;
                    return single;
                }

                if (setIndex == PipelineBase.UniformSetIndex)
                {
                    if (++cache.ConsecutiveMisses >= 16)
                    {
                        _plce.ReleasePersistentCache(cache);
                        cache.ConsecutiveMisses = 0;
                        cache.BypassRemaining = 4096;
                        return null;
                    }

                    if (!cache.MatchOrRecordProbeHash(hash))
                    {
                        return null;
                    }

                    cache.ConsecutiveMisses = 0;
                }'''

SC_PERSIST_MULTI_OLD = '''                        cache.ConsecutiveMisses = 0;
                        cache.BypassRemaining = 0;
                        hit = true;
                        return candidate;
                    }
                }
            }

            if (setIndex == PipelineBase.UniformSetIndex && ++cache.ConsecutiveMisses >= 16)
            {
                cache.BypassRemaining = 1024;
                return null;
            }'''

SC_PERSIST_MULTI_NEW = '''                        cache.ConsecutiveMisses = 0;
                        cache.BypassRemaining = 0;
                        cache.ClearProbeHashes();
                        hit = true;
                        return candidate;
                    }
                }
            }

            if (setIndex == PipelineBase.UniformSetIndex)
            {
                if (++cache.ConsecutiveMisses >= 16)
                {
                    _plce.ReleasePersistentCache(cache);
                    cache.ConsecutiveMisses = 0;
                    cache.BypassRemaining = 4096;
                    return null;
                }

                if (!cache.MatchOrRecordProbeHash(hash))
                {
                    return null;
                }

                cache.ConsecutiveMisses = 0;
            }'''

SC_PERSIST_CAP_OLD = '''            if (length <= 8192)
            {
                return 8;
            }

            return 1;'''

SC_PERSIST_CAP_NEW = '''            if (length <= 8192)
            {
                return 8;
            }

            if (length <= 16384)
            {
                return 4;
            }

            return 1;'''


# ---------------------------------------------------------------------------
# 4. DescriptorSetUpdater.cs: compact Set 2 array caching, multi-segment Set 0
#    streaming stackalloc, exact TextureBuffer StorageVersion dirty elision
# ---------------------------------------------------------------------------
DSU_FIELDS_OLD = '''        private byte[] _setData = new byte[512];'''

DSU_FIELDS_NEW = '''        private byte[] _setData = new byte[512];
        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): compact SOH key buffer
        // for Set 2 shaders containing incremental TextureArrays, plus TextureBuffer storage version tracking.
        private byte[] _compactKeyData = new byte[512];
        private readonly int[] _bufferTextureVersions;
        private readonly int[] _bufferImageVersions;
        private int _lastBufferViewGlobalVersion = -1;'''

DSU_CTOR_OLD = '''            _bufferTextureRefs = new TextureBuffer[Constants.MaxTextureBindings * 2];
            _bufferImageRefs = new TextureBuffer[Constants.MaxImageBindings * 2];'''

DSU_CTOR_NEW = '''            _bufferTextureRefs = new TextureBuffer[Constants.MaxTextureBindings * 2];
            _bufferImageRefs = new TextureBuffer[Constants.MaxImageBindings * 2];
            _bufferTextureVersions = new int[Constants.MaxTextureBindings * 2];
            _bufferImageVersions = new int[Constants.MaxImageBindings * 2];'''

DSU_COPYFROM_OLD = '''            Array.Copy(other._bufferTextureRefs, _bufferTextureRefs, _bufferTextureRefs.Length);
            Array.Copy(other._bufferImageRefs, _bufferImageRefs, _bufferImageRefs.Length);'''

DSU_COPYFROM_NEW = '''            Array.Copy(other._bufferTextureRefs, _bufferTextureRefs, _bufferTextureRefs.Length);
            Array.Copy(other._bufferImageRefs, _bufferImageRefs, _bufferImageRefs.Length);
            Array.Copy(other._bufferTextureVersions, _bufferTextureVersions, _bufferTextureVersions.Length);
            Array.Copy(other._bufferImageVersions, _bufferImageVersions, _bufferImageVersions.Length);
            _lastBufferViewGlobalVersion = -1;'''

DSU_SETPROGRAM_SAME_OLD = '''            if (ReferenceEquals(program, _program))
            {
                RenderDetail.SameProgramSets++;
                _updateDescriptorCacheCbIndex = true;
                _dirty |= program.BufferViewDirtyFlags;
                return;
            }'''

DSU_SETPROGRAM_SAME_NEW = '''            if (ReferenceEquals(program, _program))
            {
                RenderDetail.SameProgramSets++;
                _updateDescriptorCacheCbIndex = true;
                if (program.BufferViewDirtyFlags != DirtyFlags.None)
                {
                    int bvVer = TextureBuffer.GlobalStorageVersion;
                    if (bvVer != _lastBufferViewGlobalVersion)
                    {
                        _lastBufferViewGlobalVersion = bvVer;
                        _dirty |= program.BufferViewDirtyFlags;
                    }
                }
                return;
            }'''

DSU_SETIMAGE_OLD = '''            if (image is TextureBuffer imageBuffer)
            {
                _bufferImageRefs[binding] = imageBuffer;
            }
            else if (image is TextureView view)
            {
                ref ImageRef iRef = ref _imageRefs[binding];
                Auto<DisposableImageView> identityView = view.GetIdentityImageView();
                bool hadBuffer = _bufferImageRefs[binding] != null;

                if (ReferenceEquals(iRef.View, view))
                {
                    PipelineStageFlags stageFlags = stage.ConvertToPipelineStageFlags();
                    view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                    if (FeedbackLoopHazards != null && view.Storage.IsBound(view) && !FeedbackLoopHazards.Contains(view))
                    {
                        view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                    }

                    changed = iRef.Stage != stage || !ReferenceEquals(iRef.ImageView, identityView) || hadBuffer;
                    if (changed)
                    {
                        iRef = new ImageRef(stage, view, identityView);
                        if (hadBuffer)
                        {
                            _bufferImageRefs[binding] = null;
                        }
                    }
                }
                else
                {
                    iRef.View?.ClearUsage(FeedbackLoopHazards);
                    view.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);

                    iRef = new ImageRef(stage, view, identityView);
                    if (hadBuffer)
                    {
                        _bufferImageRefs[binding] = null;
                    }
                }
            }
            else
            {
                changed = !_imageRefs[binding].Equals(default(ImageRef)) || _bufferImageRefs[binding] != null;
                _imageRefs[binding] = default;
                _bufferImageRefs[binding] = null;
            }'''

DSU_SETIMAGE_NEW = '''            if (image is TextureBuffer imageBuffer)
            {
                int ver = imageBuffer.StorageVersion;
                changed = !ReferenceEquals(_bufferImageRefs[binding], imageBuffer) ||
                          _bufferImageVersions[binding] != ver ||
                          _imageRefs[binding].View != null;
                if (changed)
                {
                    _imageRefs[binding].View?.ClearUsage(FeedbackLoopHazards);
                    _imageRefs[binding] = default;
                    _bufferImageRefs[binding] = imageBuffer;
                    _bufferImageVersions[binding] = ver;
                }
            }
            else if (image is TextureView view)
            {
                ref ImageRef iRef = ref _imageRefs[binding];
                Auto<DisposableImageView> identityView = view.GetIdentityImageView();
                bool hadBuffer = _bufferImageRefs[binding] != null;

                if (ReferenceEquals(iRef.View, view))
                {
                    PipelineStageFlags stageFlags = stage.ConvertToPipelineStageFlags();
                    view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                    if (FeedbackLoopHazards != null && view.Storage.IsBound(view) && !FeedbackLoopHazards.Contains(view))
                    {
                        view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                    }

                    changed = iRef.Stage != stage || !ReferenceEquals(iRef.ImageView, identityView) || hadBuffer;
                    if (changed)
                    {
                        iRef = new ImageRef(stage, view, identityView);
                        if (hadBuffer)
                        {
                            _bufferImageRefs[binding] = null;
                            _bufferImageVersions[binding] = 0;
                        }
                    }
                }
                else
                {
                    iRef.View?.ClearUsage(FeedbackLoopHazards);
                    view.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);

                    iRef = new ImageRef(stage, view, identityView);
                    if (hadBuffer)
                    {
                        _bufferImageRefs[binding] = null;
                        _bufferImageVersions[binding] = 0;
                    }
                }
            }
            else
            {
                changed = !_imageRefs[binding].Equals(default(ImageRef)) || _bufferImageRefs[binding] != null;
                _imageRefs[binding] = default;
                _bufferImageRefs[binding] = null;
                _bufferImageVersions[binding] = 0;
            }'''

DSU_SETTEX_OLD = '''            if (texture is TextureBuffer textureBuffer)
            {
                _bufferTextureRefs[binding] = textureBuffer;
            }
            else if (texture is TextureView view)
            {
                ref TextureRef iRef = ref _textureRefs[binding];
                Auto<DisposableImageView> imageView = view.GetImageView();
                Auto<DisposableSampler> samplerAuto = ((SamplerHolder)sampler)?.GetSampler();
                bool hadBuffer = _bufferTextureRefs[binding] != null;

                if (ReferenceEquals(iRef.View, view))
                {
                    PipelineStageFlags stageFlags = stage.ConvertToPipelineStageFlags();
                    view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                    if (FeedbackLoopHazards != null && view.Storage.IsBound(view) && !FeedbackLoopHazards.Contains(view))
                    {
                        view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                    }

                    changed = iRef.Stage != stage || !ReferenceEquals(iRef.ImageView, imageView) ||
                              !ReferenceEquals(iRef.Sampler, samplerAuto) || hadBuffer;
                    if (changed)
                    {
                        iRef = new TextureRef(stage, view, imageView, samplerAuto);
                        if (hadBuffer)
                        {
                            _bufferTextureRefs[binding] = null;
                        }
                    }
                }
                else
                {
                    iRef.View?.ClearUsage(FeedbackLoopHazards);
                    view.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);

                    iRef = new TextureRef(stage, view, imageView, samplerAuto);
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                    }
                }
            }
            else
            {
                changed = !_textureRefs[binding].Equals(default(TextureRef)) || _bufferTextureRefs[binding] != null;
                _textureRefs[binding] = default;
                _bufferTextureRefs[binding] = null;
            }'''

DSU_SETTEX_NEW = '''            if (texture is TextureBuffer textureBuffer)
            {
                int ver = textureBuffer.StorageVersion;
                changed = !ReferenceEquals(_bufferTextureRefs[binding], textureBuffer) ||
                          _bufferTextureVersions[binding] != ver ||
                          _textureRefs[binding].View != null;
                if (changed)
                {
                    _textureRefs[binding].View?.ClearUsage(FeedbackLoopHazards);
                    _textureRefs[binding] = default;
                    _bufferTextureRefs[binding] = textureBuffer;
                    _bufferTextureVersions[binding] = ver;
                }
            }
            else if (texture is TextureView view)
            {
                ref TextureRef iRef = ref _textureRefs[binding];
                Auto<DisposableImageView> imageView = view.GetImageView();
                Auto<DisposableSampler> samplerAuto = ((SamplerHolder)sampler)?.GetSampler();
                bool hadBuffer = _bufferTextureRefs[binding] != null;

                if (ReferenceEquals(iRef.View, view))
                {
                    PipelineStageFlags stageFlags = stage.ConvertToPipelineStageFlags();
                    view.Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, stageFlags);
                    if (FeedbackLoopHazards != null && view.Storage.IsBound(view) && !FeedbackLoopHazards.Contains(view))
                    {
                        view.PrepareForUsage(cbs, stageFlags, FeedbackLoopHazards);
                    }

                    changed = iRef.Stage != stage || !ReferenceEquals(iRef.ImageView, imageView) ||
                              !ReferenceEquals(iRef.Sampler, samplerAuto) || hadBuffer;
                    if (changed)
                    {
                        iRef = new TextureRef(stage, view, imageView, samplerAuto);
                        if (hadBuffer)
                        {
                            _bufferTextureRefs[binding] = null;
                            _bufferTextureVersions[binding] = 0;
                        }
                    }
                }
                else
                {
                    iRef.View?.ClearUsage(FeedbackLoopHazards);
                    view.PrepareForUsage(cbs, stage.ConvertToPipelineStageFlags(), FeedbackLoopHazards);

                    iRef = new TextureRef(stage, view, imageView, samplerAuto);
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                        _bufferTextureVersions[binding] = 0;
                    }
                }
            }
            else
            {
                changed = !_textureRefs[binding].Equals(default(TextureRef)) || _bufferTextureRefs[binding] != null;
                _textureRefs[binding] = default;
                _bufferTextureRefs[binding] = null;
                _bufferTextureVersions[binding] = 0;
            }'''

DSU_SETTEX_ID_OLD = '''                if (changed)
                {
                    iRef = newRef;
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                    }
                    SignalDirty(DirtyFlags.Texture);
                }'''

DSU_SETTEX_ID_NEW = '''                if (changed)
                {
                    iRef = newRef;
                    if (hadBuffer)
                    {
                        _bufferTextureRefs[binding] = null;
                        _bufferTextureVersions[binding] = 0;
                    }
                    SignalDirty(DirtyFlags.Texture);
                }'''

DSU_UPDATE_ALL_OLD = '''        public void UpdateAndBindDescriptorSets(CommandBufferScoped cbs, PipelineBindPoint pbp)
        {
            if ((_dirty & DirtyFlags.All) == 0)
            {
                return;
            }

            var program = _program;'''

DSU_UPDATE_ALL_NEW = '''        public void UpdateAndBindDescriptorSets(CommandBufferScoped cbs, PipelineBindPoint pbp)
        {
            var program = _program;

            if (program != null && program.BufferViewDirtyFlags != DirtyFlags.None)
            {
                int bvVer = TextureBuffer.GlobalStorageVersion;
                if (bvVer != _lastBufferViewGlobalVersion)
                {
                    _lastBufferViewGlobalVersion = bvVer;
                    _dirty |= program.BufferViewDirtyFlags;
                }
            }

            if ((_dirty & DirtyFlags.All) == 0)
            {
                return;
            }'''

DSU_FASTPATHS_OLD = '''            // RewindBox (adapt_lazy_dedup_templates_4way_persist_vb_elision_and_readahead): direct zero-copy streaming
            // Uniform path when both PersistentSetCache and WrittenSetCache are in adaptive bypass for single-segment Set 0.
            if (setIndex == PipelineBase.UniformSetIndex && !allowPersistent &&
                bindingSegments.Length == 1 && program.ShouldBypassWrittenUniform())
            {
                ResourceBindingSegment segment = bindingSegments[0];
                int binding = segment.Binding;
                int count = segment.Count;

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

                Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                var dsc = taken.Get(cbs);

                if (!program.HasMinimalLayout && isNew)
                {
                    Initialize(cbs, setIndex, dsc);
                }

                DescriptorSet[] directSets = dsc.GetSets();
                WriteSetData(directSets[0], template, MemoryMarshal.AsBytes(_uniformBuffers.AsSpan(binding, count)));

                RenderDetail.DescriptorSetWrites[setIndex]++;
                RenderDetail.DescriptorsWritten += count;
                BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, setIndex, directSets);
                return;
            }'''

DSU_FASTPATHS_NEW = '''            // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): direct streaming Uniform
            // fast path for both single-segment (zero-copy) and multi-segment VS+FS graphics Set 0 (stackalloc <= 36 UBOs).
            if (setIndex == PipelineBase.UniformSetIndex && !allowPersistent && program.ShouldBypassWrittenUniform())
            {
                if (bindingSegments.Length == 1)
                {
                    ResourceBindingSegment segment = bindingSegments[0];
                    int binding = segment.Binding;
                    int count = segment.Count;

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

                    Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                    var dsc = taken.Get(cbs);

                    if (!program.HasMinimalLayout && isNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }

                    DescriptorSet[] directSets = dsc.GetSets();
                    WriteSetData(directSets[0], template, MemoryMarshal.AsBytes(_uniformBuffers.AsSpan(binding, count)));

                    RenderDetail.DescriptorSetWrites[setIndex]++;
                    RenderDetail.DescriptorsWritten += count;
                    BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, setIndex, directSets);
                    return;
                }
                else if (template.Size <= 36 * Unsafe.SizeOf<DescriptorBufferInfo>())
                {
                    Span<DescriptorBufferInfo> stackBuf = stackalloc DescriptorBufferInfo[36];
                    int written = 0;

                    for (int s = 0; s < bindingSegments.Length; s++)
                    {
                        ResourceBindingSegment segment = bindingSegments[s];
                        int binding = segment.Binding;
                        int count = segment.Count;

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

                        _uniformBuffers.AsSpan(binding, count).CopyTo(stackBuf.Slice(written, count));
                        written += count;
                    }

                    Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(setIndex, out var isNew);
                    var dsc = taken.Get(cbs);

                    if (!program.HasMinimalLayout && isNew)
                    {
                        Initialize(cbs, setIndex, dsc);
                    }

                    DescriptorSet[] directSets = dsc.GetSets();
                    WriteSetData(directSets[0], template, MemoryMarshal.AsBytes(stackBuf[..written]));

                    RenderDetail.DescriptorSetWrites[setIndex]++;
                    RenderDetail.DescriptorsWritten += written;
                    BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, setIndex, directSets);
                    return;
                }
            }

            // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): compact SOH keying for
            // Set 2 shaders containing incremental TextureArrays so persistent/written caching works for any array size
            // without copying 12-98 KiB payloads or materializing paged LOH arrays on cache hits.
            if (setIndex == PipelineBase.TextureSetIndex && program.Set2HasTextureArray &&
                EncodingPolicy.IncrementalArrayDescriptors &&
                TryUpdateAndBindSet2ArrayCompact(cbs, program, template, bindingSegments, pbp))
            {
                return;
            }'''

DSU_COMPACT_HELPER_OLD = '''        // RewindBox (adapt_descriptor_set_reuse): DescriptorSetTemplateUpdater.Commit, from the gathered bytes.'''

DSU_COMPACT_HELPER_NEW = '''        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): compact SOH keying for Set 2
        // shaders containing incremental non-buffer TextureArrays.
        private bool TryUpdateAndBindSet2ArrayCompact(
            CommandBufferScoped cbs,
            ShaderCollection program,
            DescriptorSetTemplate template,
            ResourceBindingSegment[] bindingSegments,
            PipelineBindPoint pbp)
        {
            int scratchLimit = EncodingPolicy.BindingSizedDescriptorScratch ? _textures.Length : Constants.MaxTexturesPerStage;
            int compactUlongs = 0;
            long descriptorsWritten = 0;

            for (int s = 0; s < bindingSegments.Length; s++)
            {
                ResourceBindingSegment segment = bindingSegments[s];
                int binding = segment.Binding;
                int count = segment.Count;
                descriptorsWritten += count;

                if (!segment.IsArray)
                {
                    if ((uint)binding > (uint)scratchLimit || (uint)(binding + count) > (uint)scratchLimit)
                    {
                        throw new IndexOutOfRangeException();
                    }

                    compactUlongs += segment.Type != ResourceType.BufferTexture ? count * 2 : count;
                }
                else
                {
                    if (segment.Type == ResourceType.BufferTexture ||
                        (uint)binding >= (uint)_textureArrayRefs.Length ||
                        _textureArrayRefs[binding].Array is not TextureArray ta ||
                        !ta.IsIncremental ||
                        ta.Length != count)
                    {
                        return false;
                    }

                    compactUlongs += 2;
                }
            }

            int compactBytes = compactUlongs * sizeof(ulong);
            if (_compactKeyData.Length < compactBytes)
            {
                _compactKeyData = new byte[(compactBytes + 511) & ~511];
            }

            Span<byte> keyData = _compactKeyData.AsSpan(0, compactBytes);
            Span<ulong> keyWords = MemoryMarshal.Cast<byte, ulong>(keyData);
            int kw = 0;

            for (int s = 0; s < bindingSegments.Length; s++)
            {
                ResourceBindingSegment segment = bindingSegments[s];
                int binding = segment.Binding;
                int count = segment.Count;

                if (!segment.IsArray)
                {
                    if (segment.Type != ResourceType.BufferTexture)
                    {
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

                            keyWords[kw++] = imageView.Handle;
                            keyWords[kw++] = sampler.Handle;
                        }
                    }
                    else
                    {
                        for (int i = 0; i < count; i++)
                        {
                            BufferView bv = _bufferTextureRefs[binding + i]?.GetBufferView(cbs, false) ?? default;
                            keyWords[kw++] = bv.Handle;
                        }
                    }
                }
                else
                {
                    TextureArray ta = _textureArrayRefs[binding].Array;
                    long seq = ta.EnsureReferencesAndSequence(cbs, _dummyTexture, _dummySampler);
                    keyWords[kw++] = (ulong)ta.ArrayId;
                    keyWords[kw++] = (ulong)seq;
                }
            }

            DescriptorSet[] sets;
            Auto<DescriptorSetCollection> persistent = program.TryGetPersistentDescriptorSet(
                PipelineBase.TextureSetIndex,
                keyData,
                out ulong setHash,
                out long persistentEpoch,
                out bool persistentHit,
                out bool persistentIsNew,
                out int persistentSlot);

            if (persistentHit)
            {
                sets = persistent.Get(cbs).GetSets();
                BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, PipelineBase.TextureSetIndex, sets);
                return true;
            }

            if (persistent != null)
            {
                var dsc = persistent.Get(cbs);
                if (!program.HasMinimalLayout && persistentIsNew)
                {
                    Initialize(cbs, PipelineBase.TextureSetIndex, dsc);
                }

                sets = dsc.GetSets();
                WriteCompactSet2Data(sets[0], template, bindingSegments, keyWords);
                ulong bucketMask = ComputeCompactSet2BucketMask(bindingSegments, keyWords);
                program.CommitPersistentDescriptorSet(PipelineBase.TextureSetIndex, persistentSlot, keyData, setHash, persistentEpoch, bucketMask);

                RenderDetail.DescriptorSetWrites[PipelineBase.TextureSetIndex]++;
                RenderDetail.DescriptorsWritten += descriptorsWritten;
                BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, PipelineBase.TextureSetIndex, sets);
                return true;
            }

            Auto<DescriptorSetCollection> written = program.FindWrittenDescriptorSetWithHash(PipelineBase.TextureSetIndex, keyData, setHash);
            if (written != null)
            {
                sets = written.Get(cbs).GetSets();
                BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, PipelineBase.TextureSetIndex, sets);
                return true;
            }

            Auto<DescriptorSetCollection> taken = program.GetNewDescriptorSetCollection(PipelineBase.TextureSetIndex, out var isNew);
            var takenDsc = taken.Get(cbs);
            if (!program.HasMinimalLayout && isNew)
            {
                Initialize(cbs, PipelineBase.TextureSetIndex, takenDsc);
            }

            sets = takenDsc.GetSets();
            WriteCompactSet2Data(sets[0], template, bindingSegments, keyWords);
            program.NoteWrittenDescriptorSet(PipelineBase.TextureSetIndex, taken, keyData, setHash);

            RenderDetail.DescriptorSetWrites[PipelineBase.TextureSetIndex]++;
            RenderDetail.DescriptorsWritten += descriptorsWritten;
            BindDescriptorSetIfNeeded(cbs, pbp, _program.LayoutEntry, PipelineBase.TextureSetIndex, sets);
            return true;
        }

        private void WriteCompactSet2Data(
            DescriptorSet set,
            DescriptorSetTemplate template,
            ResourceBindingSegment[] bindingSegments,
            ReadOnlySpan<ulong> keyWords)
        {
            if (_setData.Length < template.Size)
            {
                _setData = new byte[(template.Size + 511) & ~511];
            }

            Span<byte> setData = _setData.AsSpan(0, template.Size);
            TemplateDataWriter tu = new(setData);
            int kw = 0;

            for (int s = 0; s < bindingSegments.Length; s++)
            {
                ResourceBindingSegment segment = bindingSegments[s];
                int count = segment.Count;

                if (!segment.IsArray)
                {
                    if (segment.Type != ResourceType.BufferTexture)
                    {
                        Span<DescriptorImageInfo> dst = tu.Reserve<DescriptorImageInfo>(count);
                        for (int i = 0; i < count; i++)
                        {
                            ulong imgHandle = keyWords[kw++];
                            ulong smpHandle = keyWords[kw++];
                            dst[i] = new DescriptorImageInfo
                            {
                                Sampler = new Silk.NET.Vulkan.Sampler(smpHandle),
                                ImageView = new ImageView(imgHandle),
                                ImageLayout = ImageLayout.General,
                            };
                        }
                    }
                    else
                    {
                        Span<BufferView> dst = tu.Reserve<BufferView>(count);
                        for (int i = 0; i < count; i++)
                        {
                            dst[i] = new BufferView(keyWords[kw++]);
                        }
                    }
                }
                else
                {
                    kw += 2;
                    Span<DescriptorImageInfo> dst = tu.Reserve<DescriptorImageInfo>(count);
                    _textureArrayRefs[segment.Binding].Array.CopyImageInfosTo(dst, _dummyTexture, _dummySampler);
                }
            }

            WriteSetData(set, template, setData);
        }

        private static ulong ComputeCompactSet2BucketMask(ResourceBindingSegment[] bindingSegments, ReadOnlySpan<ulong> keyWords)
        {
            ulong mask = 0;
            int kw = 0;

            for (int s = 0; s < bindingSegments.Length; s++)
            {
                ResourceBindingSegment segment = bindingSegments[s];
                int count = segment.Count;

                if (!segment.IsArray)
                {
                    int words = segment.Type != ResourceType.BufferTexture ? count * 2 : count;
                    for (int i = 0; i < words; i++)
                    {
                        mask |= DescriptorResourceEpoch.BucketBit(keyWords[kw++]);
                    }
                }
                else
                {
                    kw += 2;
                }
            }

            return mask;
        }

        // RewindBox (adapt_descriptor_set_reuse): DescriptorSetTemplateUpdater.Commit, from the gathered bytes.'''

DSU_CB_CHANGE_OLD = '''            AdvancePdSequence();
            InvalidateBoundDescriptorSets();'''

DSU_CB_CHANGE_NEW = '''            AdvancePdSequence();
            InvalidateBoundDescriptorSets();
            _lastBufferViewGlobalVersion = -1;'''


# ---------------------------------------------------------------------------
# 5. PipelineLayoutCacheEntry.cs: active working-set trim (stops 7k sets/30s churn),
#    ReleasePersistentCache helper, exact rollover up to 512 descriptors
# ---------------------------------------------------------------------------
PLCE_FIELDS_OLD = '''        private readonly int[] _slotPeak;
        private int _lastUseEpoch;
        private int _cachedSets;
        internal bool SharedWithHelper;'''

PLCE_FIELDS_NEW = '''        private readonly int[] _slotPeak;
        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): per-set active working-set
        // tracking across all 16 CB slots so TryBorrowDescriptorSet slot rotation never triggers pool trim churn.
        private readonly int[] _cachedSetsPerSet;
        private readonly int[] _setTotalPeak;
        private readonly int[] _setWindowPeak;
        private int _lastUseEpoch;
        private int _cachedSets;
        internal bool SharedWithHelper;'''

PLCE_CTOR_OLD = '''            _dsCacheCursor = new int[setsCount];
            _slotPeak = new int[CommandBufferPool.MaxCommandBuffers * setsCount]; // RewindBox (adapt_descriptor_set_trim)'''

PLCE_CTOR_NEW = '''            _dsCacheCursor = new int[setsCount];
            _slotPeak = new int[CommandBufferPool.MaxCommandBuffers * setsCount]; // RewindBox (adapt_descriptor_set_trim)
            _cachedSetsPerSet = new int[setsCount];
            _setTotalPeak = new int[setsCount];
            _setWindowPeak = new int[setsCount];'''

PLCE_ROLLOVER_OLD = '''                if (gd.IsMoltenVk && count is > 0 and <= 128 && !DescriptorSetLayoutsUpdateAfterBind[setIndex])'''

PLCE_ROLLOVER_NEW = '''                if (gd.IsMoltenVk && count is > 0 and <= 512 && !DescriptorSetLayoutsUpdateAfterBind[setIndex])'''

PLCE_FOLD_OLD = '''            for (int set = 0; set < sets; set++)
            {
                if (_dsCacheCursor[set] > _slotPeak[baseIndex + set])
                {
                    _slotPeak[baseIndex + set] = _dsCacheCursor[set];
                }
            }'''

PLCE_FOLD_NEW = '''            CommandBufferPool cbp = null;

            for (int set = 0; set < sets; set++)
            {
                int cursor = _dsCacheCursor[set];
                if (cursor > _slotPeak[baseIndex + set])
                {
                    _slotPeak[baseIndex + set] = cursor;
                }

                if (cursor > 0)
                {
                    if (cursor > _setWindowPeak[set])
                    {
                        _setWindowPeak[set] = cursor;
                    }

                    if (_cachedSetsPerSet[set] > _setWindowPeak[set])
                    {
                        cbp ??= _gd.CommandBufferPool;
                        int inFlight = cursor;
                        for (int cb = 0; cb < _dsCache.Length; cb++)
                        {
                            if (cb == _dsLastCbIndex)
                            {
                                continue;
                            }

                            List<Auto<DescriptorSetCollection>> other = _dsCache[cb][set];
                            if (other.Count > 0 && other[0].HasRentedCommandBufferDependency(cbp))
                            {
                                int lo = 1;
                                int hi = other.Count;
                                while (lo < hi)
                                {
                                    int mid = (lo + hi) >> 1;
                                    if (other[mid].HasRentedCommandBufferDependency(cbp))
                                    {
                                        lo = mid + 1;
                                    }
                                    else
                                    {
                                        hi = mid;
                                    }
                                }

                                inFlight += lo;
                            }
                        }

                        if (inFlight > _setWindowPeak[set])
                        {
                            _setWindowPeak[set] = inFlight;
                        }
                    }
                }
            }'''

PLCE_TRIM_OLD = '''            if (_cachedSets > 0)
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

                        // RewindBox (adapt_replay_warmup_promote_pool_churn_and_streaming_written_bypass): pace
                        // active-layout slot peak decay to every 4 epochs (2 under severe pressure) instead of
                        // every 1 s so rotating CB slots do not dispose and reallocate descriptor pools every frame.
                        if (_slotPeak[peakIndex] > 0 && (idle || (pressure ? (epoch & 1) == 0 : (epoch & 3) == 0)))
                        {
                            int decay = Math.Max(1, _slotPeak[peakIndex] >> 3);
                            _slotPeak[peakIndex] -= decay;
                        }
                    }
                }
            }'''

PLCE_TRIM_NEW = '''            if (_cachedSets > 0)
            {
                if (idle)
                {
                    for (int cb = 0; cb < _dsCache.Length; cb++)
                    {
                        for (int set = 0; set < sets; set++)
                        {
                            int inUse = (cb == _dsLastCbIndex && lastRecording) ? _dsCacheCursor[set] : 0;
                            List<Auto<DescriptorSetCollection>> list = _dsCache[cb][set];
                            int count = Math.Min(list.Count - inUse, budget - released);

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
                                _cachedSetsPerSet[set] -= count;
                            }

                            _slotPeak[cb * sets + set] = 0;
                        }
                    }

                    Array.Clear(_setTotalPeak);
                    Array.Clear(_setWindowPeak);
                }
                else
                {
                    // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): active layouts
                    // share sets freely across CB slots via TryBorrowDescriptorSet; trim only when total cached sets
                    // for a set index exceed its cross-CB working peak + margin, eliminating ~7k sets/30s pool churn.
                    CommandBufferPool cbp = _gd.CommandBufferPool;

                    for (int set = 0; set < sets; set++)
                    {
                        int inUseLast = lastRecording ? _dsCacheCursor[set] : 0;
                        int workingPeak = Math.Max(_setTotalPeak[set], Math.Max(_setWindowPeak[set], inUseLast));
                        int margin = pressure ? Math.Max(2, workingPeak >> 3) : Math.Max(4, workingPeak >> 2);
                        int targetTotal = Math.Max(inUseLast, workingPeak + margin);
                        int excess = Math.Min(_cachedSetsPerSet[set] - targetTotal, budget - released);

                        for (int cb = 0; cb < _dsCache.Length && excess > 0; cb++)
                        {
                            int minKeep = cb == _dsLastCbIndex ? inUseLast : 0;
                            List<Auto<DescriptorSetCollection>> list = _dsCache[cb][set];
                            int maxFree = Math.Min(list.Count - minKeep, excess);
                            if (maxFree <= 0)
                            {
                                continue;
                            }

                            int freeCount = 0;
                            while (freeCount < maxFree && !list[list.Count - 1 - freeCount].HasRentedCommandBufferDependency(cbp))
                            {
                                freeCount++;
                            }

                            if (freeCount > 0)
                            {
                                int start = list.Count - freeCount;

                                for (int index = start; index < list.Count; index++)
                                {
                                    list[index].Dispose();
                                }

                                list.RemoveRange(start, freeCount);
                                released += freeCount;
                                excess -= freeCount;
                                _cachedSets -= freeCount;
                                _cachedSetsPerSet[set] -= freeCount;
                            }
                        }

                        if (pressure ? (epoch & 1) == 0 : (epoch & 7) == 0)
                        {
                            int cur = _setTotalPeak[set];
                            int decayed = cur > 0 ? cur - Math.Max(1, cur >> 3) : 0;
                            _setTotalPeak[set] = Math.Max(_setWindowPeak[set], decayed);
                            _setWindowPeak[set] = 0;
                        }
                    }
                }
            }'''

PLCE_STALE_UNIFORM_OLD = '''                                    if (staleUniform && !idle && persistent.ConsecutiveMisses >= 14)
                                    {
                                        persistent.ConsecutiveMisses = 14;
                                        persistent.BypassRemaining = 1024;
                                    }
                                    else
                                    {
                                        persistent.ConsecutiveMisses = 0;
                                        persistent.BypassRemaining = 0;
                                    }'''

PLCE_STALE_UNIFORM_NEW = '''                                    if (staleUniform && !idle)
                                    {
                                        persistent.ConsecutiveMisses = 0;
                                        persistent.BypassRemaining = 4096;
                                        persistent.ClearProbeHashes();
                                    }
                                    else
                                    {
                                        persistent.ConsecutiveMisses = 0;
                                        persistent.BypassRemaining = 0;
                                        persistent.ClearProbeHashes();
                                    }'''

PLCE_UNREG_OLD = '''        internal void UnregisterPersistentCache(ShaderCollection.PersistentSetCache cache)
        {
            lock (_persistentCachesLock)
            {
                _persistentCaches?.Remove(cache);
                int freed = cache.ReleaseAll();
                if (freed > 0)
                {
                    _persistentCachedSets -= freed;
                }
            }
        }'''

PLCE_UNREG_NEW = '''        internal void ReleasePersistentCache(ShaderCollection.PersistentSetCache cache)
        {
            lock (_persistentCachesLock)
            {
                int freed = cache.ReleaseAll();
                if (freed > 0)
                {
                    _persistentCachedSets -= freed;
                }
            }
        }

        internal void UnregisterPersistentCache(ShaderCollection.PersistentSetCache cache)
        {
            lock (_persistentCachesLock)
            {
                _persistentCaches?.Remove(cache);
                int freed = cache.ReleaseAll();
                if (freed > 0)
                {
                    _persistentCachedSets -= freed;
                }
            }
        }'''

PLCE_GETNEW_OLD = '''                if (TryBorrowDescriptorSet(setIndex, list))
                {
                    isNew = false;
                    return list[index];
                }

                Auto<DescriptorSetCollection> dsc = _descriptorSetManager.AllocateDescriptorSet(
                    _gd.Api,
                    DescriptorSetLayouts[setIndex],
                    _poolSizes[setIndex],
                    setIndex,
                    _consumedDescriptorsPerSet[setIndex],
                    DescriptorSetLayoutsUpdateAfterBind[setIndex],
                    _rolloverPoolSizes[setIndex]);

                list.Add(dsc);
                _cachedSets++; // RewindBox (adapt_descriptor_set_trim)
                isNew = true;
                return dsc;'''

PLCE_GETNEW_NEW = '''                if (TryBorrowDescriptorSet(setIndex, list))
                {
                    if (list.Count > _setWindowPeak[setIndex])
                    {
                        _setWindowPeak[setIndex] = list.Count;
                    }

                    isNew = false;
                    return list[index];
                }

                Auto<DescriptorSetCollection> dsc = _descriptorSetManager.AllocateDescriptorSet(
                    _gd.Api,
                    DescriptorSetLayouts[setIndex],
                    _poolSizes[setIndex],
                    setIndex,
                    _consumedDescriptorsPerSet[setIndex],
                    DescriptorSetLayoutsUpdateAfterBind[setIndex],
                    _rolloverPoolSizes[setIndex]);

                list.Add(dsc);
                _cachedSets++; // RewindBox (adapt_descriptor_set_trim)
                int totalForSet = ++_cachedSetsPerSet[setIndex];
                if (totalForSet > _setWindowPeak[setIndex])
                {
                    _setWindowPeak[setIndex] = totalForSet;
                }

                isNew = true;
                return dsc;'''


# ---------------------------------------------------------------------------
# 6. PipelineLayoutCache.cs: gentler idle window (40 s normal / 15 s severePressure)
# ---------------------------------------------------------------------------
PLC_IDLE_OLD = '''            int idleEpochs = severePressure ? 10 : 20;'''
PLC_IDLE_NEW = '''            int idleEpochs = severePressure ? 15 : 40;'''


# ---------------------------------------------------------------------------
# 7. DescriptorSetManager.cs: 32-set rollover up to <= 128 descriptors (VS+FS Set 2),
#    exact 8-set pool up to <= 512 descriptors
# ---------------------------------------------------------------------------
DSM_ROLLOVER_OLD = '''            if (replacing && !updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 64 &&
                !rolloverPoolSizes.IsEmpty && rolloverPoolSizes.Length <= 8)'''

DSM_ROLLOVER_NEW = '''            if (replacing && !updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 128 &&
                !rolloverPoolSizes.IsEmpty && rolloverPoolSizes.Length <= 8)'''

DSM_EXACT_OLD = '''            if (!updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 128 && !rolloverPoolSizes.IsEmpty)'''

DSM_EXACT_NEW = '''            if (!updateAfterBind && setsCount == 1 && descriptorsCount is > 0 and <= 512 && !rolloverPoolSizes.IsEmpty)'''


# ---------------------------------------------------------------------------
# 8. PipelineBase.cs: lazy draw-time Rebind for Index/Vertex buffers +
#    _boundVertexBuffersMask + post-descriptor shared-buffer rebind guard
# ---------------------------------------------------------------------------
PB_FIELD_OLD = '''        private readonly VertexBufferState[] _vertexBuffers;
        private ulong _vertexBuffersDirty;'''

PB_FIELD_NEW = '''        private readonly VertexBufferState[] _vertexBuffers;
        private ulong _vertexBuffersDirty;
        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): superset mask of bound VB slots.
        private ulong _boundVertexBuffersMask;'''

PB_CTOR_OLD = '''            _vertexBuffers[0] = new VertexBufferState(emptyVb.GetBuffer(), 0, 0, EmptyVbSize);
            _vertexBuffersDirty = ulong.MaxValue >> (64 - _vertexBuffers.Length);'''

PB_CTOR_NEW = '''            _vertexBuffers[0] = new VertexBufferState(emptyVb.GetBuffer(), 0, 0, EmptyVbSize);
            _vertexBuffersDirty = ulong.MaxValue >> (64 - _vertexBuffers.Length);
            _boundVertexBuffersMask = 1UL;'''

PB_REBIND_OLD = '''        internal void Rebind(Auto<DisposableBuffer> buffer, int offset, int size)
        {
            _descriptorSetUpdater.Rebind(buffer, offset, size);

            if (_indexBuffer.Overlaps(buffer, offset, size))
            {
                _indexBuffer.BindIndexBuffer(Gd, Cbs);
            }

            for (int i = 0; i < _vertexBuffers.Length; i++)
            {
                if (_vertexBuffers[i].Overlaps(buffer, offset, size))
                {
                    _vertexBuffers[i].BindVertexBuffer(Gd, Cbs, (uint)i, ref _newState, _vertexBufferUpdater);
                }
                else if (_vertexHandleBindings[i].Overlaps(buffer, offset, size))
                {
                    // RewindBox (adapt_vertex_handle_rebind): a buffer bound by handle, found through the buffer it resolved
                    // to, is bound again before the next draw, with every byte written until then (one mirror for them all).
                    _vertexBuffersDirty |= 1UL << i;
                }
            }

            _vertexBufferUpdater.Commit(Cbs);
        }'''

PB_REBIND_NEW = '''        internal void Rebind(Auto<DisposableBuffer> buffer, int offset, int size)
        {
            _descriptorSetUpdater.Rebind(buffer, offset, size);

            // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): defer index and vertex
            // buffer rebinds to draw time (RecreateGraphicsPipelineIfNeeded) so consecutive BufferSetData updates
            // coalesce into a single mirror/bind without throwaway StagingBuffer copies or mid-pass ClearMirrors breaks.
            if (_indexBuffer.Overlaps(buffer, offset, size))
            {
                _needsIndexBufferRebind = true;
            }

            ulong mask = _boundVertexBuffersMask;
            while (mask != 0)
            {
                int i = BitOperations.TrailingZeroCount(mask);
                mask &= mask - 1;

                if (_vertexBuffers[i].Overlaps(buffer, offset, size) ||
                    _vertexHandleBindings[i].Overlaps(buffer, offset, size))
                {
                    _vertexBuffersDirty |= 1UL << i;
                }
            }
        }'''

PB_SETVB_BIND_OLD = '''                    if (vb != null)
                    {
                        int binding = i + 1;
                        int descriptorIndex = validCount++;'''

PB_SETVB_BIND_NEW = '''                    if (vb != null)
                    {
                        int binding = i + 1;
                        int descriptorIndex = validCount++;
                        _boundVertexBuffersMask |= 1UL << binding;'''

PB_SETVB_NULL_OLD = '''                        stale.AttributeScalarAlignment = oldScalarAlign;
                        _vertexBuffersDirty &= ~(1UL << binding);
                    }'''

PB_SETVB_NULL_NEW = '''                        stale.AttributeScalarAlignment = oldScalarAlign;
                        _vertexBuffersDirty &= ~(1UL << binding);
                        _boundVertexBuffersMask &= ~(1UL << binding);
                    }'''

PB_POSTDESC_OLD = '''            _descriptorSetUpdater.UpdateAndBindDescriptorSets(Cbs, PipelineBindPoint.Graphics);
            RenderStageTimer.BarrierTicks += descriptorStart - barrierStart;
            RenderStageTimer.DescriptorTicks += RenderStageTimer.Now() - descriptorStart;

            _renderPassHadSuccessfulDraw = true;'''

PB_POSTDESC_NEW = '''            _descriptorSetUpdater.UpdateAndBindDescriptorSets(Cbs, PipelineBindPoint.Graphics);
            RenderStageTimer.BarrierTicks += descriptorStart - barrierStart;
            RenderStageTimer.DescriptorTicks += RenderStageTimer.Now() - descriptorStart;

            // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): if a descriptor or VB/IB
            // bind cleared mirrors on a shared mega-buffer, bind any newly dirtied VB/IB before the draw executes.
            if ((_needsIndexBufferRebind && _indexBufferPattern == null) || _vertexBuffersDirty != 0)
            {
                if (_needsIndexBufferRebind && _indexBufferPattern == null)
                {
                    _indexBuffer.BindIndexBuffer(Gd, Cbs);
                    _needsIndexBufferRebind = false;
                }

                if (_vertexBuffersDirty != 0)
                {
                    while (_vertexBuffersDirty != 0)
                    {
                        int i = BitOperations.TrailingZeroCount(_vertexBuffersDirty);
                        _vertexBuffers[i].BindVertexBuffer(Gd, Cbs, (uint)i, ref _newState, _vertexBufferUpdater);
                        _vertexBuffersDirty &= ~(1UL << i);
                    }

                    _vertexBufferUpdater.Commit(Cbs);

                    if (_needsIndexBufferRebind && _indexBufferPattern == null)
                    {
                        _indexBuffer.BindIndexBuffer(Gd, Cbs);
                        _needsIndexBufferRebind = false;
                    }
                }
            }

            _renderPassHadSuccessfulDraw = true;'''


# ---------------------------------------------------------------------------
# 9. BufferHolder.cs: O(1) mirror [minOffset, maxEnd) bounds + settled fast path
# ---------------------------------------------------------------------------
BH_FIELDS_OLD = '''        private Dictionary<ulong, StagingBufferReserved> _mirrors;
        private bool _useMirrors;'''

BH_FIELDS_NEW = '''        private Dictionary<ulong, StagingBufferReserved> _mirrors;
        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): O(1) bounds for active mirrors.
        private int _mirrorsMinOffset = int.MaxValue;
        private int _mirrorsMaxEnd;
        private bool _useMirrors;'''

BH_ADD_MIRROR_OLD = '''                _mirrors.Add(key, mirror);

                buffer = mirror.Buffer.GetBuffer();'''

BH_ADD_MIRROR_NEW = '''                _mirrors.Add(key, mirror);
                if (offset < _mirrorsMinOffset)
                {
                    _mirrorsMinOffset = offset;
                }

                int mirrorEnd = offset + size;
                if (mirrorEnd > _mirrorsMaxEnd)
                {
                    _mirrorsMaxEnd = mirrorEnd;
                }

                buffer = mirror.Buffer.GetBuffer();'''

BH_CLEAR_ALL_OLD = '''            if (_pendingPages != null)
            {
                _mirrors.Clear();
                if (_pendingPageCount > 0)'''

BH_CLEAR_ALL_NEW = '''            if (_pendingPages != null)
            {
                if (_mirrors.Count > 0)
                {
                    _mirrors.Clear();
                    _mirrorsMinOffset = int.MaxValue;
                    _mirrorsMaxEnd = 0;
                }

                if (_pendingPageCount > 0)'''

BH_CLEAR_RANGE_OLD = '''        public void ClearMirrors(CommandBufferScoped cbs, int offset, int size)
        {
            // Clear mirrors in the given range, and submit overlapping pending data.

            if (_pendingPages != null)'''

BH_CLEAR_RANGE_NEW = '''        public void ClearMirrors(CommandBufferScoped cbs, int offset, int size)
        {
            // Clear mirrors in the given range, and submit overlapping pending data.

            if (_pendingPageCount > 0 || (_mirrors != null && _mirrors.Count > 0))'''

BH_REMOVE_MIRRORS_OLD = '''        public bool RemoveOverlappingMirrors(int offset, int size)
        {
            bool removed = false;
            foreach (ulong key in _mirrors.Keys)
            {
                (int keyOffset, int keySize) = FromMirrorKey(key);
                if (offset < (long)keyOffset + keySize && keyOffset < (long)offset + size)
                {
                    // Dictionary.Remove preserves the active enumerator on .NET 10.
                    removed |= _mirrors.Remove(key);
                }
            }

            return removed;
        }'''

BH_REMOVE_MIRRORS_NEW = '''        public bool RemoveOverlappingMirrors(int offset, int size)
        {
            if (_mirrors == null || _mirrors.Count == 0 ||
                offset >= _mirrorsMaxEnd || (long)offset + size <= _mirrorsMinOffset)
            {
                return false;
            }

            bool removed = false;
            foreach (ulong key in _mirrors.Keys)
            {
                (int keyOffset, int keySize) = FromMirrorKey(key);
                if (offset < (long)keyOffset + keySize && keyOffset < (long)offset + size)
                {
                    // Dictionary.Remove preserves the active enumerator on .NET 10.
                    removed |= _mirrors.Remove(key);
                }
            }

            if (removed && _mirrors.Count == 0)
            {
                _mirrorsMinOffset = int.MaxValue;
                _mirrorsMaxEnd = 0;
            }

            return removed;
        }'''

BH_SETDATA_FAST1_OLD = '''                    data[..dataSize].CopyTo(new Span<byte>((void*)(_map + offset), dataSize));

                    if (_pendingPages != null)'''

BH_SETDATA_FAST1_NEW = '''                    data[..dataSize].CopyTo(new Span<byte>((void*)(_map + offset), dataSize));

                    if (_pendingPageCount > 0 || (_mirrors != null && _mirrors.Count > 0))'''

BH_SETDATA_FAST2_OLD = '''            if (_pendingPages != null)
            {
                bool removed = _pendingDataRanges.Remove(offset, dataSize);
                if (RemoveOverlappingMirrors(offset, dataSize))'''

BH_SETDATA_FAST2_NEW = '''            if (_pendingPageCount > 0 || (_mirrors != null && _mirrors.Count > 0))
            {
                bool removed = _pendingDataRanges.Remove(offset, dataSize);
                if (RemoveOverlappingMirrors(offset, dataSize))'''


# ---------------------------------------------------------------------------
# 10. SyncMap.cs: waiter-gated AssignSync (zero AutoResetEvent.Set when no waiters)
# ---------------------------------------------------------------------------
SYNCMAP_OLD = '''        private readonly HashSet<ulong> _inFlight = [];
        private readonly AutoResetEvent _inFlightChanged = new(false);
        private readonly ThreadedRenderer _renderer;
        private readonly WaitHandle[] _waitHandles;

        internal SyncMap(ThreadedRenderer renderer)
        {
            _renderer = renderer;
            _waitHandles = new[] { _inFlightChanged, renderer.FailureWaitHandle };
        }

        internal void CreateSyncHandle(ulong id)
        {
            lock (_inFlight)
            {
                _inFlight.Add(id);
            }
        }

        internal void AssignSync(ulong id)
        {
            lock (_inFlight)
            {
                _inFlight.Remove(id);
            }

            _inFlightChanged.Set();
        }

        internal void WaitSyncAvailability(ulong id)
        {
            _renderer.ThrowIfFailed();
            // Blocks until the handle is available.

            bool signal = false;

            while (true)
            {
                lock (_inFlight)
                {
                    if (!_inFlight.Contains(id))
                    {
                        break;
                    }
                }

                _renderer.ThrowIfFailed();
                WaitHandle.WaitAny(_waitHandles);
                _renderer.ThrowIfFailed();
                signal = true;
            }

            _renderer.ThrowIfFailed();

            if (signal)
            {
                // Signal other threads which might still be waiting.
                _inFlightChanged.Set();
            }
        }'''

SYNCMAP_NEW = '''        private readonly HashSet<ulong> _inFlight = [];
        private readonly AutoResetEvent _inFlightChanged = new(false);
        private readonly ThreadedRenderer _renderer;
        private readonly WaitHandle[] _waitHandles;
        // RewindBox (adapt_set2_array_persist_pool_stability_lazy_rebind_and_syncmap): guarded by _inFlight;
        // avoids ~2,400/5 s AutoResetEvent.Set() kernel signals in CreateSyncCommand when no thread is waiting.
        private int _waiters;

        internal SyncMap(ThreadedRenderer renderer)
        {
            _renderer = renderer;
            _waitHandles = new[] { _inFlightChanged, renderer.FailureWaitHandle };
        }

        internal void CreateSyncHandle(ulong id)
        {
            lock (_inFlight)
            {
                _inFlight.Add(id);
            }
        }

        internal void AssignSync(ulong id)
        {
            bool wake;

            lock (_inFlight)
            {
                _inFlight.Remove(id);
                wake = _waiters > 0;
            }

            if (wake)
            {
                _inFlightChanged.Set();
            }
        }

        internal void WaitSyncAvailability(ulong id)
        {
            _renderer.ThrowIfFailed();
            // Blocks until the handle is available.

            bool signal = false;

            while (true)
            {
                lock (_inFlight)
                {
                    if (!_inFlight.Contains(id))
                    {
                        break;
                    }

                    _waiters++;
                }

                try
                {
                    _renderer.ThrowIfFailed();
                    WaitHandle.WaitAny(_waitHandles);
                    _renderer.ThrowIfFailed();
                    signal = true;
                }
                finally
                {
                    lock (_inFlight)
                    {
                        _waiters--;
                    }
                }
            }

            _renderer.ThrowIfFailed();

            if (signal)
            {
                bool wakeOthers;
                lock (_inFlight)
                {
                    wakeOthers = _waiters > 0;
                }

                if (wakeOthers)
                {
                    // Signal other threads which might still be waiting.
                    _inFlightChanged.Set();
                }
            }
        }'''


def apply(source: Path) -> list[Path]:
    for rel, expected in BASELINE.items():
        actual = hashlib.sha256((source / rel).read_bytes()).hexdigest()
        assert actual == expected, (rel, actual, expected)

    ta = source / TEXTURE_ARRAY
    once(ta, TA_ID_OLD, TA_ID_NEW)
    once(ta, TA_COPY_OLD, TA_COPY_NEW)

    tb = source / TEXTURE_BUFFER
    once(tb, TB_FIELDS_OLD, TB_FIELDS_NEW)
    once(tb, TB_RELEASE_OLD, TB_RELEASE_NEW)
    once(tb, TB_SETSTORAGE_OLD, TB_SETSTORAGE_NEW)

    sc = source / SHADER_COLLECTION
    once(sc, SC_PROP_OLD, SC_PROP_NEW)
    once(sc, SC_PSC_FIELDS_OLD, SC_PSC_FIELDS_NEW)
    once(sc, SC_PSC_RELEASE_OLD, SC_PSC_RELEASE_NEW)
    once(sc, SC_CTOR_OLD, SC_CTOR_NEW)
    once(sc, SC_HELPER_OLD, SC_HELPER_NEW)
    once(sc, SC_WRITTEN_BYPASS_OLD, SC_WRITTEN_BYPASS_NEW)
    once(sc, SC_PERSIST_SINGLE_OLD, SC_PERSIST_SINGLE_NEW)
    once(sc, SC_PERSIST_MULTI_OLD, SC_PERSIST_MULTI_NEW)
    once(sc, SC_PERSIST_CAP_OLD, SC_PERSIST_CAP_NEW)

    dsu = source / DESCRIPTOR_UPDATER
    once(dsu, DSU_FIELDS_OLD, DSU_FIELDS_NEW)
    once(dsu, DSU_CTOR_OLD, DSU_CTOR_NEW)
    once(dsu, DSU_COPYFROM_OLD, DSU_COPYFROM_NEW)
    once(dsu, DSU_SETPROGRAM_SAME_OLD, DSU_SETPROGRAM_SAME_NEW)
    once(dsu, DSU_SETIMAGE_OLD, DSU_SETIMAGE_NEW)
    once(dsu, DSU_SETTEX_OLD, DSU_SETTEX_NEW)
    once(dsu, DSU_SETTEX_ID_OLD, DSU_SETTEX_ID_NEW)
    once(dsu, DSU_UPDATE_ALL_OLD, DSU_UPDATE_ALL_NEW)
    once(dsu, DSU_FASTPATHS_OLD, DSU_FASTPATHS_NEW)
    once(dsu, DSU_COMPACT_HELPER_OLD, DSU_COMPACT_HELPER_NEW)
    once(dsu, DSU_CB_CHANGE_OLD, DSU_CB_CHANGE_NEW)

    plce = source / PLCE
    once(plce, PLCE_FIELDS_OLD, PLCE_FIELDS_NEW)
    once(plce, PLCE_CTOR_OLD, PLCE_CTOR_NEW)
    once(plce, PLCE_ROLLOVER_OLD, PLCE_ROLLOVER_NEW)
    once(plce, PLCE_FOLD_OLD, PLCE_FOLD_NEW)
    once(plce, PLCE_TRIM_OLD, PLCE_TRIM_NEW)
    once(plce, PLCE_STALE_UNIFORM_OLD, PLCE_STALE_UNIFORM_NEW)
    once(plce, PLCE_UNREG_OLD, PLCE_UNREG_NEW)
    once(plce, PLCE_GETNEW_OLD, PLCE_GETNEW_NEW)

    plc = source / PLC
    once(plc, PLC_IDLE_OLD, PLC_IDLE_NEW)

    dsm = source / DSM
    once(dsm, DSM_ROLLOVER_OLD, DSM_ROLLOVER_NEW)
    once(dsm, DSM_EXACT_OLD, DSM_EXACT_NEW)

    pb = source / PIPELINE_BASE
    once(pb, PB_FIELD_OLD, PB_FIELD_NEW)
    once(pb, PB_CTOR_OLD, PB_CTOR_NEW)
    once(pb, PB_REBIND_OLD, PB_REBIND_NEW)
    once(pb, PB_SETVB_BIND_OLD, PB_SETVB_BIND_NEW)
    once(pb, PB_SETVB_NULL_OLD, PB_SETVB_NULL_NEW)
    once(pb, PB_POSTDESC_OLD, PB_POSTDESC_NEW)

    bh = source / BUFFER_HOLDER
    once(bh, BH_FIELDS_OLD, BH_FIELDS_NEW)
    once(bh, BH_ADD_MIRROR_OLD, BH_ADD_MIRROR_NEW)
    once(bh, BH_CLEAR_ALL_OLD, BH_CLEAR_ALL_NEW)
    once(bh, BH_CLEAR_RANGE_OLD, BH_CLEAR_RANGE_NEW)
    once(bh, BH_REMOVE_MIRRORS_OLD, BH_REMOVE_MIRRORS_NEW)
    once(bh, BH_SETDATA_FAST1_OLD, BH_SETDATA_FAST1_NEW)
    once(bh, BH_SETDATA_FAST2_OLD, BH_SETDATA_FAST2_NEW)

    sm = source / SYNC_MAP
    once(sm, SYNCMAP_OLD, SYNCMAP_NEW)

    return [ta, tb, sc, dsu, plce, plc, dsm, pb, bh, sm]
