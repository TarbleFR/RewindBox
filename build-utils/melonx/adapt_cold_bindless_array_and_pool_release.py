"""Target-compatible direct bindless pool filtering, bounded AutoDeleteCache cold flush, and hot CPU-feedback sync.

History & Segment 78 retirement:
- Segment 73 (faa68b658) added `PruneColdEntries` / `_bindingsArrayCaches` weak-ref registry / `LastUseEpoch`
  array pruning to try releasing pool-only textures pinned by bindless arrays. Across 4 consecutive physical
  iPhone IPAs (Segments 74, 75, 77, 78 on Hogwarts Legacy 0100F7E00C70E000), `ReleaseColdTextures` reported
  `unused for 30 s 0 (0 MiB), released 0` because Hogwarts uses a single live global direct `Texture2D`
  bindless array bound every frame. Per the mandatory 2-IPA rule, the dead `PruneColdEntries` /
  `_bindingsArrayCaches` / `LastUseEpoch` array-pruning code is retired cleanly here.
- Segment 77 P0 #1B (`targetSkipped`) IS KEPT: `36,029` incompatible descriptors skipped in Segment 78,
  reducing pool-only textures from 13,027 (284 MiB) to 8,311 (267 MiB).
- Segment 78 `AutoDeleteCache` fix: `coldFlushAge` was previously gated on `device <= DeviceShortPercent` (7%),
  leaving `kept 146 MiB` and `143 MiB` with `coldFlushed 0 MiB` during Warning trims at `device 9-10%`.
  Widen Warning cold flush to `device <= 12%` (age 45 s; 30 s at `device <= DeviceShortPercent`).
- Segment 77 P0 #2 (`MarkPendingHotBufferFeedback`) IS KEPT: reduced `Compute+StorageWrite` waits from
  128-210 ms/5 s to 12.9-35.3 ms/5 s.
- Segment 79 retirement of `b398b06a6`: forcing `Force | Strict` in `CopyBufferSingleRange` added
  40-74 strict `other` syncs per 5 s without reducing `syncs behind 4` on the four `Copy 14400 B` buffers
  (`NoteGuestFlushWaits` remained 1,872-3,337 ms/5 s in Segment 79), so it is reverted cleanly here.
- Segment 79 retirement of `ReleaseColdTextures`: across 3 consecutive physical iPhone IPAs (Segments 77,
  78, 79), `ReleaseColdTextures` reported `unused for 120 s 0 (0 MiB), released 0` while burning 4.0-4.9 ms
  on `GPU.MainThread` because 100% of Hogwarts pool-only textures belong to the live global bindless array.
  The call in `CheckHostMemory` is retired (keeping `TextureUseEpoch` for `AutoDeleteCache`,
  `Buffer.SignalModified`, and `MeasurePoolTextures`), and `targetSkipped` logging moves into the 30 s
  `Host memory: pool-only textures` report.

Changes (fail-closed against post-adapt_memory_budget_cache_and_array_lru digests, UTF-8 LF):
- TexturePool.cs / TextureBindingsArrayCache.cs:
  - Target compatibility filtering (`IsDescriptorTargetCompatible`) for direct bindless pool arrays +
    `targetSkipped` diagnostic counter.
- AutoDeleteCache.cs / TextureCache.cs / GpuContext.cs:
  - Bounded cold flush of unreferenced GPU-modified textures on Warning trims (`<= 12%`: 45 s, `<= 7%`: 30 s).
  - Log `targetSkipped` in `GpuContext.CheckHostMemory` and retire the dead `ReleaseColdTextures` call.
  - Track `_hasPendingHotBufferFeedback` so hot CPU-feedback writes bypass `StrictSyncPacer`.
"""
import hashlib
from pathlib import Path

ARRAY_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
GPU_CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
TEXTURE_POOL = 'src/Ryujinx.Graphics.Gpu/Image/TexturePool.cs'
AUTO_DELETE_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/AutoDeleteCache.cs'
TEXTURE_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureCache.cs'
KTHREAD = 'src/Ryujinx.HLE/HOS/Kernel/Threading/KThread.cs'

BASELINE = {
    ARRAY_CACHE: '8cd914ed62b01ba4931b49112ece75170f01eb6557143bc397e19491e48d02d4',
    GPU_CONTEXT: '17c2b3853e9175b58be55aab164e9d2697773d715a83d774ecfa81c2fe57d6d5',
    TEXTURE_POOL: '8aecffd320338bed71f94089456947083467eb2e960d96e163a3f649f2ee946c',
    AUTO_DELETE_CACHE: '3761feac1985f1b80ac16e5d49553adfa878c8e558aaab4ca40b39e241d86f81',
    TEXTURE_CACHE: 'd6e8226a23035446af5c2a2234268a0105e173e57f4cbf752bbf027c888daebf',
    KTHREAD: 'e7e1cfe6579c60323e06d4c7a50d1c611a66d33b6ba55b5b8d0820f9f9c12537',
}

# --- Step 1 (Segment 77 P0 #1B): target compatibility filter for direct bindless pools + cold unreferenced GPU flush ---

TP_FIELD_OLD = '''        private readonly BitMap _invalidMap;'''
TP_FIELD_NEW = '''        private readonly BitMap _invalidMap;
        private BitMap _targetFilteredMap;
        private bool _hasTargetFilteredMap;'''

TP_INVAL_OLD = '''                if (texture != null || _invalidMap.IsSet(id))
                {
                    // The item was removed or the id is no longer known to be invalid: its binding may change.
                    LogDeltaChange(id);
                }

                _invalidMap.Clear(id);'''

TP_INVAL_NEW = '''                if (texture != null || _invalidMap.IsSet(id) || (_hasTargetFilteredMap && _targetFilteredMap.IsSet(id)))
                {
                    // The item was removed or the id is no longer known to be invalid/filtered: its binding may change.
                    LogDeltaChange(id);
                }

                _invalidMap.Clear(id);
                if (_hasTargetFilteredMap)
                {
                    _targetFilteredMap.Clear(id);
                }'''

TP_COMPAT_OLD = '''        internal Texture PeekForBindingDelta(int id, out bool knownInvalid)'''
TP_COMPAT_NEW = '''        /// <summary>
        /// RewindBox (adapt_cold_bindless_array_and_pool_release): checks whether pool slot <paramref name="id"/>
        /// describes a texture whose target is compatible with <paramref name="bindingTarget"/> before materializing
        /// a host texture or pinning BindlessArrayMembershipCount in a direct pool array.
        /// </summary>
        internal bool IsDescriptorTargetCompatible(int id, Target bindingTarget, out bool targetMismatch)
        {
            targetMismatch = false;
            if ((uint)id >= Items.Length || _invalidMap.IsSet(id))
            {
                return false;
            }

            ref readonly TextureDescriptor descriptor = ref GetDescriptorRef(id);
            if (!MemoryManager.ValidateAddress(descriptor.UnpackAddress()))
            {
                _invalidMap.Set(id);
                return false;
            }

            bool isLinear = descriptor.UnpackTextureDescriptorType() == TextureDescriptorType.Linear;
            TextureTarget textureTarget = descriptor.UnpackTextureTarget();
            bool canBeMultisample = !isLinear &&
                (textureTarget == TextureTarget.Texture2D || textureTarget == TextureTarget.Texture2DArray);
            bool isMultisample = false;
            if (canBeMultisample)
            {
                TextureMsaaMode msaaMode = descriptor.UnpackTextureMsaaMode();
                isMultisample = msaaMode.SamplesInX() != 1 || msaaMode.SamplesInY() != 1;
            }

            Target target = textureTarget.Convert(isMultisample);
            if (target == Target.Texture1D)
            {
                target = Target.Texture2D;
            }
            else if (target == Target.Texture1DArray)
            {
                target = Target.Texture2DArray;
            }

            bool compatible = target == bindingTarget || target switch
            {
                Target.Texture1D or Target.Texture1DArray => bindingTarget is Target.Texture1D or Target.Texture1DArray,
                Target.Texture2D or Target.Texture2DArray => bindingTarget is Target.Texture2D or Target.Texture2DArray,
                Target.Cubemap or Target.CubemapArray => bindingTarget is Target.Cubemap or Target.CubemapArray,
                Target.Texture2DMultisample or Target.Texture2DMultisampleArray => bindingTarget is Target.Texture2DMultisample or Target.Texture2DMultisampleArray,
                _ => false,
            };

            if (!compatible)
            {
                if (!_hasTargetFilteredMap)
                {
                    _targetFilteredMap = new BitMap(Items.Length);
                    _hasTargetFilteredMap = true;
                }

                _targetFilteredMap.Set(id);
                targetMismatch = true;
            }

            return compatible;
        }

        internal Texture PeekForBindingDelta(int id, out bool knownInvalid)'''

TBAC_SKIP_COUNTER_OLD = '''        /// <summary>
        /// Checks if a handle indicates the binding should have all its textures sourced directly from a pool.
        /// </summary>'''

TBAC_SKIP_COUNTER_NEW = '''        private static long _targetIncompatibleSkips;

        internal static long ConsumeTargetIncompatibleSkips() => Interlocked.Exchange(ref _targetIncompatibleSkips, 0);

        /// <summary>
        /// Checks if a handle indicates the binding should have all its textures sourced directly from a pool.
        /// </summary>'''

TBAC_DELTA_UNCHANGED_OLD = '''            public bool DeltaUnchanged(int index, TexturePool texturePool, SamplerPool samplerPool, bool isSampler, bool aliasesMoved)
            {
                if (isSampler)
                {
                    Sampler sampler = samplerPool?.GetCachedItem(index);

                    return sampler != null && sampler == DeltaSamplers[index] && !sampler.IsDisposed;
                }

                Texture item = texturePool.PeekForBindingDelta(index, out bool knownInvalid);
                Texture texture = DeltaTextures[index];

                if (item != PoolItemAt(index))
                {
                    return false;
                }

                if (item == null)
                {
                    return knownInvalid && texture == null;
                }

                return texture != null && texture.InvalidatedSequence == DeltaSequences[index] &&
                    (!aliasesMoved || texture == item);
            }'''

TBAC_DELTA_UNCHANGED_NEW = '''            public bool DeltaUnchanged(int index, TexturePool texturePool, SamplerPool samplerPool, bool isSampler, bool aliasesMoved, Target bindingTarget)
            {
                if (isSampler)
                {
                    Sampler sampler = samplerPool?.GetCachedItem(index);

                    return sampler != null && sampler == DeltaSamplers[index] && !sampler.IsDisposed;
                }

                Texture item = texturePool.PeekForBindingDelta(index, out bool knownInvalid);
                Texture texture = DeltaTextures[index];

                if (item != PoolItemAt(index))
                {
                    return false;
                }

                if (texture == null && DeltaHosts[index] == null)
                {
                    if (item == null)
                    {
                        return knownInvalid || !texturePool.IsDescriptorTargetCompatible(index, bindingTarget, out _);
                    }

                    return !texturePool.IsDescriptorTargetCompatible(index, bindingTarget, out _);
                }

                if (item == null)
                {
                    return knownInvalid && texture == null;
                }

                return texture != null && texture.InvalidatedSequence == DeltaSequences[index] &&
                    (!aliasesMoved || texture == item);
            }'''

TBAC_POOL_LOOP_OLD = '''                    if (isSampler)
                    {
                        sampler = samplerPool?.Get(index);
                    }
                    else
                    {
                        ref readonly TextureDescriptor descriptor = ref texturePool.GetForBinding(index, bindingInfo.FormatInfo, out texture);

                        if (texture != null)
                        {
                            texture.InBindlessArray = true; // RewindBox (adapt_array_log_membership)
                            entry.NoteMember(texture); // RewindBox (adapt_array_membership_filter)
                            entry.AddTrackedTexture(texture, texture.InvalidatedSequence);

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
                    }

                    ITexture hostTexture = texture?.GetTargetTexture(bindingInfo.Target);
                    ISampler hostSampler = sampler?.GetHostSampler(texture);

                    if (deltaCapable)
                    {
                        entry.RecordDelta(
                            index,
                            isSampler ? null : texturePool.PeekForBindingDelta(index, out _),
                            texture,
                            hostTexture,
                            isSampler ? samplerPool?.GetCachedItem(index) : null,
                            hostSampler,
                            replacing: false);
                    }'''

TBAC_POOL_LOOP_NEW = '''                    if (isSampler)
                    {
                        sampler = samplerPool?.Get(index);
                    }
                    else if (!texturePool.IsDescriptorTargetCompatible(index, bindingInfo.Target, out bool targetMismatch))
                    {
                        if (targetMismatch)
                        {
                            Interlocked.Increment(ref _targetIncompatibleSkips);
                        }
                    }
                    else
                    {
                        texturePool.GetForBinding(index, bindingInfo.FormatInfo, out texture);
                    }

                    ITexture hostTexture = texture?.GetTargetTexture(bindingInfo.Target);
                    Texture trackedTexture = hostTexture != null ? texture : null;
                    if (!isSampler && trackedTexture != null)
                    {
                        trackedTexture.InBindlessArray = true; // RewindBox (adapt_array_log_membership)
                        entry.NoteMember(trackedTexture); // RewindBox (adapt_array_membership_filter)
                        entry.AddTrackedTexture(trackedTexture, trackedTexture.InvalidatedSequence);

                        if (isStore)
                        {
                            trackedTexture.SignalModified();
                        }

                        if (resScaleUnsupported && trackedTexture.ScaleMode != TextureScaleMode.Blacklisted)
                        {
                            // Scaling textures used on arrays is currently not supported.

                            trackedTexture.BlacklistScale();
                        }
                    }

                    ISampler hostSampler = sampler?.GetHostSampler(trackedTexture);

                    if (deltaCapable)
                    {
                        entry.RecordDelta(
                            index,
                            isSampler ? null : texturePool.PeekForBindingDelta(index, out _),
                            trackedTexture,
                            hostTexture,
                            isSampler ? samplerPool?.GetCachedItem(index) : null,
                            hostSampler,
                            replacing: false);
                    }'''

TBAC_DELTA_CALL1_OLD = '''                    if (index >= length || entry.DeltaUnchanged(index, texturePool, samplerPool, isSampler, round == 0 && aliasesMoved))'''
TBAC_DELTA_CALL1_NEW = '''                    if (index >= length || entry.DeltaUnchanged(index, texturePool, samplerPool, isSampler, round == 0 && aliasesMoved, bindingInfo.Target))'''

TBAC_DELTA_CALL2_OLD = '''                        if (!entry.DeltaUnchanged(index, texturePool, samplerPool, isSampler, aliasesMoved: false))'''
TBAC_DELTA_CALL2_NEW = '''                        if (!entry.DeltaUnchanged(index, texturePool, samplerPool, isSampler, aliasesMoved: false, bindingInfo.Target))'''

TBAC_DELTA_LOOP_OLD = '''                    if (isSampler)
                    {
                        sampler = samplerPool?.Get(index);
                    }
                    else
                    {
                        texturePool.GetForBinding(index, bindingInfo.FormatInfo, out texture);

                        // As in the full rebuild: signal and blacklist before the host texture is read.
                        if (texture != null)
                        {
                            if (isStore)
                            {
                                texture.SignalModified();
                            }

                            if (resScaleUnsupported && texture.ScaleMode != TextureScaleMode.Blacklisted)
                            {
                                texture.BlacklistScale();
                            }
                        }
                    }

                    ITexture hostTexture = texture?.GetTargetTexture(bindingInfo.Target);
                    ISampler hostSampler = sampler?.GetHostSampler(texture);

                    if (hostTexture != null && texture.Target == Target.TextureBuffer)
                    {
                        // Buffer textures rebind their storage on every update: rebuild the whole array.
                        return false;
                    }

                    // Update the guest pool bookkeeping, even if the
                    // resolved host view (or sampler) stays the same.
                    bool sameHost = isSampler
                        ? ReferenceEquals(entry.DeltaHostSamplers[index], hostSampler)
                        : ReferenceEquals(entry.DeltaHosts[index], hostTexture);
                    entry.RecordDelta(
                        index,
                        isSampler ? null : texturePool.PeekForBindingDelta(index, out _),
                        texture,
                        hostTexture,
                        isSampler ? samplerPool?.GetCachedItem(index) : null,
                        hostSampler,
                        replacing: true);'''

TBAC_DELTA_LOOP_NEW = '''                    if (isSampler)
                    {
                        sampler = samplerPool?.Get(index);
                    }
                    else if (!texturePool.IsDescriptorTargetCompatible(index, bindingInfo.Target, out bool targetMismatch))
                    {
                        if (targetMismatch)
                        {
                            Interlocked.Increment(ref _targetIncompatibleSkips);
                        }
                    }
                    else
                    {
                        texturePool.GetForBinding(index, bindingInfo.FormatInfo, out texture);
                    }

                    ITexture hostTexture = texture?.GetTargetTexture(bindingInfo.Target);
                    Texture trackedTexture = hostTexture != null ? texture : null;
                    if (!isSampler && trackedTexture != null)
                    {
                        if (isStore)
                        {
                            trackedTexture.SignalModified();
                        }

                        if (resScaleUnsupported && trackedTexture.ScaleMode != TextureScaleMode.Blacklisted)
                        {
                            trackedTexture.BlacklistScale();
                        }
                    }

                    ISampler hostSampler = sampler?.GetHostSampler(trackedTexture);

                    if (hostTexture != null && trackedTexture.Target == Target.TextureBuffer)
                    {
                        // Buffer textures rebind their storage on every update: rebuild the whole array.
                        return false;
                    }

                    // Update the guest pool bookkeeping, even if the
                    // resolved host view (or sampler) stays the same.
                    bool sameHost = isSampler
                        ? ReferenceEquals(entry.DeltaHostSamplers[index], hostSampler)
                        : ReferenceEquals(entry.DeltaHosts[index], hostTexture);
                    entry.RecordDelta(
                        index,
                        isSampler ? null : texturePool.PeekForBindingDelta(index, out _),
                        trackedTexture,
                        hostTexture,
                        isSampler ? samplerPool?.GetCachedItem(index) : null,
                        hostSampler,
                        replacing: true);'''

ADC_TRIM_OLD = '''        public ulong Trim(MemoryPressureLevel level, bool freeOnly = false)
        {
            LastTrimKeptBytes = 0;'''

ADC_TRIM_NEW = '''        private const int MaxColdFlushCountPerPass = 4;
        private const ulong MaxColdFlushBytesPerPass = 16UL * 1024 * 1024;
        private const ulong MinColdFlushTextureBytes = 256UL * 1024;

        public ulong LastTrimColdFlushedBytes { get; private set; }

        public ulong Trim(MemoryPressureLevel level, bool freeOnly = false, int coldFlushAgeSeconds = -1, int currentEpoch = 0)
        {
            LastTrimKeptBytes = 0;
            LastTrimColdFlushedBytes = 0;'''

ADC_CALL_OLD = '''            if (freeOnly || OnlyUnreferencedTrim)
            {
                TrimUnreferencedTextures(target, flush: !freeOnly);

                return before - _totalSize + retained;
            }'''

ADC_CALL_NEW = '''            if (freeOnly || OnlyUnreferencedTrim)
            {
                TrimUnreferencedTextures(target, flush: !freeOnly, coldFlushAgeSeconds: coldFlushAgeSeconds, currentEpoch: currentEpoch);

                return before - _totalSize + retained;
            }'''

ADC_UNREF_OLD = '''        private void TrimUnreferencedTextures(ulong target, bool flush = false)
        {
            ulong kept = 0;
            LinkedListNode<Texture> node = _textures.First;

            while (_totalSize > target && node != null)
            {
                LinkedListNode<Texture> next = node.Next;
                Texture texture = node.Value;

                if (texture.HasOneReference() && (flush || !texture.Group.AnyHandleModified()))
                {
                    // As RemoveLeastUsedTexture: resolve copies other handles deferred from this texture before it
                    // is released (they read its host texture). No flush: no handle holds GPU-written data.
                    // RewindBox (adapt_device_critical_trim): with flush, GPU-written data is flushed as RemoveLeastUsedTexture
                    // flushes it (untracked, unless the CPU dirtied the memory since).
                    if (!texture.CheckModified(false))
                    {
                        texture.Group.SynchronizeDependents(texture);

                        if (flush && texture.Group.AnyHandleModified())
                        {
                            texture.FlushModified(false);
                        }
                    }

                    _totalSize -= texture.CacheSize;
                    texture.CacheSize = 0;

                    _textures.Remove(node);

                    texture.DecrementReferenceCount();
                    texture.CacheNode = null;
                }
                else
                {
                    kept += texture.CacheSize;
                }

                // Disposal never edits this list; stop rather than walk a node that left it.
                node = next != null && next.List == _textures ? next : null;
            }

            LastTrimKeptBytes = kept;
        }'''

ADC_UNREF_NEW = '''        private void TrimUnreferencedTextures(ulong target, bool flush = false, int coldFlushAgeSeconds = -1, int currentEpoch = 0)
        {
            ulong kept = 0;
            ulong coldFlushedBytes = 0;
            int coldFlushedCount = 0;
            LinkedListNode<Texture> node = _textures.First;

            while (_totalSize > target && node != null)
            {
                LinkedListNode<Texture> next = node.Next;
                Texture texture = node.Value;
                bool hasOneRef = texture.HasOneReference();
                bool isModified = hasOneRef && texture.Group.AnyHandleModified();
                bool canColdFlush = hasOneRef &&
                    !flush &&
                    isModified &&
                    coldFlushAgeSeconds > 0 &&
                    texture.CacheSize >= MinColdFlushTextureBytes &&
                    texture.LastUseEpoch > 0 &&
                    currentEpoch >= texture.LastUseEpoch &&
                    currentEpoch - texture.LastUseEpoch >= coldFlushAgeSeconds &&
                    coldFlushedCount < MaxColdFlushCountPerPass &&
                    coldFlushedBytes < MaxColdFlushBytesPerPass;

                if (hasOneRef && (flush || !isModified || canColdFlush))
                {
                    // As RemoveLeastUsedTexture: resolve copies other handles deferred from this texture before it
                    // is released (they read its host texture). No flush: no handle holds GPU-written data.
                    // RewindBox (adapt_device_critical_trim / adapt_cold_bindless_array_and_pool_release): with flush
                    // or bounded cold flush of departed-zone render targets, GPU-written data is flushed first.
                    ulong evictedSize = texture.CacheSize;
                    if (!texture.CheckModified(false))
                    {
                        texture.Group.SynchronizeDependents(texture);

                        if ((flush || canColdFlush) && texture.Group.AnyHandleModified())
                        {
                            texture.FlushModified(false);
                        }
                    }

                    _totalSize -= texture.CacheSize;
                    texture.CacheSize = 0;

                    _textures.Remove(node);

                    texture.DecrementReferenceCount();
                    texture.CacheNode = null;

                    if (canColdFlush)
                    {
                        coldFlushedCount++;
                        coldFlushedBytes += evictedSize;
                    }
                }
                else
                {
                    kept += texture.CacheSize;
                }

                // Disposal never edits this list; stop rather than walk a node that left it.
                node = next != null && next.List == _textures ? next : null;
            }

            LastTrimKeptBytes = kept;
            LastTrimColdFlushedBytes = coldFlushedBytes;
        }'''

TC_TRIM_OLD = '''        public ulong Trim(MemoryPressureLevel level, bool freeOnly = false)
        {
            return _cache.Trim(level, freeOnly);
        }

        /// <summary>
        /// Bytes of textures the last trim kept (in use by a pool or holding GPU-written data).
        /// </summary>
        public ulong LastTrimKeptBytes => _cache.LastTrimKeptBytes;'''

TC_TRIM_NEW = '''        public ulong Trim(MemoryPressureLevel level, bool freeOnly = false, int coldFlushAgeSeconds = -1, int currentEpoch = 0)
        {
            return _cache.Trim(level, freeOnly, coldFlushAgeSeconds, currentEpoch);
        }

        /// <summary>
        /// Bytes of textures the last trim kept (in use by a pool or holding GPU-written data).
        /// </summary>
        public ulong LastTrimKeptBytes => _cache.LastTrimKeptBytes;

        /// <summary>
        /// Bytes of cold unreferenced GPU-modified textures flushed and evicted in the last Warning trim.
        /// </summary>
        public ulong LastTrimColdFlushedBytes => _cache.LastTrimColdFlushedBytes;'''

GPU_TRIM_OLD = '''            ulong evicted = 0;
            ulong kept = 0;
            ulong bufferBytes = 0;

            Image.AutoDeleteCache.OnlyUnreferencedTrim = deviceCritical;

            try
            {
                foreach (PhysicalMemory physicalMemory in PhysicalMemoryRegistry.Values)
                {
                    evicted += physicalMemory.TextureCache.Trim(level, freeOnly);
                    kept += physicalMemory.TextureCache.LastTrimKeptBytes;
                    ulong buffers = physicalMemory.BufferCache.Trim(level, deviceCritical);
                    evicted += buffers;
                    bufferBytes += buffers;
                }
            }'''

GPU_TRIM_NEW = '''            ulong evicted = 0;
            ulong kept = 0;
            ulong coldFlushed = 0;
            ulong bufferBytes = 0;
            int coldFlushAge = freeOnly && device >= 0
                ? (device <= DeviceShortPercent ? 30 : (device <= 12 ? 45 : -1))
                : -1;

            Image.AutoDeleteCache.OnlyUnreferencedTrim = deviceCritical;

            try
            {
                foreach (PhysicalMemory physicalMemory in PhysicalMemoryRegistry.Values)
                {
                    evicted += physicalMemory.TextureCache.Trim(level, freeOnly, coldFlushAge, TextureUseEpoch);
                    kept += physicalMemory.TextureCache.LastTrimKeptBytes;
                    coldFlushed += physicalMemory.TextureCache.LastTrimColdFlushedBytes;
                    ulong buffers = physicalMemory.BufferCache.Trim(level, deviceCritical);
                    evicted += buffers;
                    bufferBytes += buffers;
                }
            }'''

GPU_TRIM_LOG_OLD = '''            string retained = freeOnly ? $"; device short only: kept {kept / TrimMiB} MiB of textures in use or holding GPU data" : string.Empty;'''
GPU_TRIM_LOG_NEW = '''            string retained = freeOnly ? $"; device short only: kept {kept / TrimMiB} MiB of textures in use or holding GPU data, coldFlushed {coldFlushed / TrimMiB} MiB" : string.Empty;'''

GPU_RETIRE_COLD_OLD = '''            TextureUseEpoch = (int)(_texturePlayMilliseconds / 1000);
            ReleaseColdTextures(device, now, out _);'''
GPU_RETIRE_COLD_NEW = '''            TextureUseEpoch = (int)(_texturePlayMilliseconds / 1000);
            // RewindBox (Segment 79 retirement): ReleaseColdTextures reported released 0 across 3 consecutive IPAs
            // (Segments 77-79) while spending 4.0-4.9 ms on GPU.MainThread; TextureUseEpoch remains active.'''

GPU_COLD_LOG_OLD = '''                $"Host memory: pool-only textures {pools.PoolOnly} ({pools.PoolOnlyBytes / TrimMiB} MiB, in no budget), " +
                $"unused for {_coldTextureAgeSeconds} s {pools.Cold} ({pools.ColdBytes / TrimMiB} MiB), unused but holding GPU-written data or copy-linked " +
                $"{pools.GpuData} ({pools.GpuDataBytes / TrimMiB} MiB); cold release so far {_coldReleasedTotal} textures " +
                $"({_coldReleasedBytesTotal / TrimMiB} MiB), reloads {reloads}, pinned slots {pinned}; " +
                $"pool ids holding a texture {pools.UsedIds} (highest {pools.HighestId}) in {pools.UsedPages} pages of 1024 of " +
                $"{pools.PoolIds} ids (adapt_pool_id_occupancy); " +'''
GPU_COLD_LOG_NEW = '''                $"Host memory: pool-only textures {pools.PoolOnly} ({pools.PoolOnlyBytes / TrimMiB} MiB, active global bindless table), " +
                $"gpu-written or copy-linked {pools.GpuData} ({pools.GpuDataBytes / TrimMiB} MiB), pinned slots {pinned}; " +
                $"pool ids holding a texture {pools.UsedIds} (highest {pools.HighestId}) in {pools.UsedPages} pages of 1024 of " +
                $"{pools.PoolIds} ids (adapt_pool_id_occupancy); " +
                $"targetSkipped {Image.TextureBindingsArrayCache.ConsumeTargetIncompatibleSkips()}; " +'''

# --- Step 3 (Segment 77 P0 #2): submit hot CPU-feedback Copy/Compute syncpoints immediately (no render-pass split) ---

GPU_HOT_FB_FIELD_OLD = '''        private StrictSyncPacer _strictSyncPacer; // GPU thread only'''
GPU_HOT_FB_FIELD_NEW = '''        private StrictSyncPacer _strictSyncPacer; // GPU thread only
        private bool _hasPendingHotBufferFeedback;
        private long _lastHotFeedbackStrictTicks;
        private long _lastQueuedCounterPollTicks;

        internal void MarkPendingHotBufferFeedback() => _hasPendingHotBufferFeedback = true;'''

GPU_QUEUED_POLL_OLD = '''        internal void ProcessQueuedSyncpoints()
        {
            SubmitDeferredReports(demanded: false);
            bool submitted = false;
            while (_queuedSyncpoints.Count != 0)
            {
                var head = _queuedSyncpoints.Peek();
                double age = System.Diagnostics.Stopwatch.GetElapsedTime(head.Timestamp).TotalMilliseconds;
                bool ready = Array.TrueForAll(head.Reports, static report => report.IsReady);
                if (!ready && age < QueuedSyncpointMaxAgeMs) return;'''

GPU_QUEUED_POLL_NEW = '''        internal void ProcessQueuedSyncpoints()
        {
            SubmitDeferredReports(demanded: !GPFifo.HasCommandBuffers);
            bool submitted = false;
            while (_queuedSyncpoints.Count != 0)
            {
                var head = _queuedSyncpoints.Peek();
                double age = System.Diagnostics.Stopwatch.GetElapsedTime(head.Timestamp).TotalMilliseconds;
                bool ready = Array.TrueForAll(head.Reports, static report => report.IsReady);
                if (!ready && age < QueuedSyncpointMaxAgeMs)
                {
                    long pollNow = System.Diagnostics.Stopwatch.GetTimestamp();
                    if (pollNow - _lastQueuedCounterPollTicks >= System.Diagnostics.Stopwatch.Frequency / 1000L)
                    {
                        _lastQueuedCounterPollTicks = pollNow;
                        Renderer.UpdateCounters();
                    }
                    return;
                }'''

GPU_HOT_FB_GUARD_OLD = '''            if (force || _pendingSync || (syncPoint && SyncpointActions.Count > 0))'''
GPU_HOT_FB_GUARD_NEW = '''            if (force || _pendingSync || (_hasPendingHotBufferFeedback && caller != "CreatePendingSyncs") || (syncPoint && SyncpointActions.Count > 0))'''

GPU_HOT_FB_SYNC_OLD = '''                if (strict && !force && _strictSyncPacer.Defer(caller, System.Diagnostics.Stopwatch.GetTimestamp(), System.Diagnostics.Stopwatch.Frequency))
                {
                    strict = false;
                }'''
GPU_HOT_FB_SYNC_NEW = '''                bool hotFeedback = false;
                if (_hasPendingHotBufferFeedback && caller != "CreatePendingSyncs")
                {
                    _hasPendingHotBufferFeedback = false;
                    long nowHot = System.Diagnostics.Stopwatch.GetTimestamp();
                    if (_lastHotFeedbackStrictTicks == 0 ||
                        nowHot - _lastHotFeedbackStrictTicks >= System.Diagnostics.Stopwatch.Frequency / 500L)
                    {
                        _lastHotFeedbackStrictTicks = nowHot;
                        hotFeedback = true;
                        strict = true;
                    }
                }

                if (strict && !force && !hotFeedback && _strictSyncPacer.Defer(caller, System.Diagnostics.Stopwatch.GetTimestamp(), System.Diagnostics.Stopwatch.Frequency))
                {
                    strict = false;
                }'''

KTHREAD_SCHED_EVENT_OLD = '''        public Ryujinx.Common.AdaptiveSpinEvent SchedulerWaitEvent => _schedulerWaitEvent;'''
KTHREAD_SCHED_EVENT_NEW = '''        public Ryujinx.Common.AdaptiveSpinEvent SchedulerWaitEvent
        {
            get
            {
                string pendingName = System.Threading.Volatile.Read(ref _rbxPendingGuestName);
                if (pendingName != null &&
                    System.Threading.Volatile.Read(ref _rbxQosTierApplied) < 2 &&
                    ReferenceEquals(System.Threading.Thread.CurrentThread, _rbxGuestHostThread))
                {
                    ApplyGuestHostQosTier(pendingName);
                }
                return _schedulerWaitEvent;
            }
        }'''

KTHREAD_START_OLD = '''        private void ThreadStart()
        {
            Ryujinx.Common.HostThreadClass.RaiseCurrentThread(); // RewindBox (adapt_host_thread_class)
            _schedulerWaitEvent.Wait();'''

KTHREAD_START_NEW = '''        // RewindBox (Segment 82 / 84): 3-tier Apple Silicon QoS hierarchy so Render/GPU.MainThread (p47)
        // stay ahead of frame-critical guest threads (USER_INTERACTIVE -2 = p45), while non-frame
        // audio/taskgraph/IO guest workers run on E-cores (USER_INITIATED 0 = p37) instead of stealing P-cores.
        private System.Threading.Thread _rbxGuestHostThread;
        private string _rbxPendingGuestName;
        private int _rbxQosTierApplied;

        [System.Runtime.InteropServices.DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "pthread_set_qos_class_self_np")]
        private static extern int RbxSetQosClassSelf(uint qosClass, int relativePriority);

        private static bool IsBackgroundOrAudioGuestThread(string name)
        {
            return name.IndexOf("AK__", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("TaskGraph", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("PoolThread", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("AsyncLoading", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("FAsync", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("IOThread", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("FileIO", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("StatsThread", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("Audio", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("Http", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("Online", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("Background", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("Compression", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("ResInflate", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("ResLoading", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("FileAsync", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("nuscFile", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("TaskWorker2", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("{Fs}", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("sindou", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("VSync Count", System.StringComparison.OrdinalIgnoreCase) >= 0 ||
                   name.IndexOf("AudioDevice", System.StringComparison.OrdinalIgnoreCase) >= 0;
        }

        private void ApplyGuestHostQosTier(string guestName)
        {
            if (!System.OperatingSystem.IsIOS() && !System.OperatingSystem.IsMacOS() && !System.OperatingSystem.IsMacCatalyst())
            {
                return;
            }

            if (string.IsNullOrEmpty(guestName))
            {
                if (System.Threading.Interlocked.CompareExchange(ref _rbxQosTierApplied, 1, 0) == 0)
                {
                    try { RbxSetQosClassSelf(0x21u, -2); } catch { }
                }
                return;
            }

            if (System.Threading.Interlocked.Exchange(ref _rbxQosTierApplied, 2) == 2)
            {
                return;
            }

            System.Threading.Volatile.Write(ref _rbxPendingGuestName, null);
            try
            {
                if (IsBackgroundOrAudioGuestThread(guestName))
                {
                    RbxSetQosClassSelf(0x19u, 0);
                }
                else
                {
                    RbxSetQosClassSelf(0x21u, -2);
                }
            }
            catch
            {
            }
        }

        private void ThreadStart()
        {
            Ryujinx.Common.HostThreadClass.RaiseCurrentThread(); // RewindBox (adapt_host_thread_class)
            _schedulerWaitEvent.Wait();
            _rbxGuestHostThread = System.Threading.Thread.CurrentThread;
            ApplyGuestHostQosTier(null);
            try
            {
                string initialName = GetThreadName();
                if (!string.IsNullOrEmpty(initialName))
                {
                    ApplyGuestHostQosTier(initialName);
                }
            }
            catch
            {
            }'''

KTHREAD_NAME_OLD = '''                return Encoding.UTF8.GetString(nameBytes[..nameLength]);'''

KTHREAD_NAME_NEW = '''                string resolvedName = Encoding.UTF8.GetString(nameBytes[..nameLength]);
                if (resolvedName.Length > 0 &&
                    System.Threading.Volatile.Read(ref _rbxQosTierApplied) < 2)
                {
                    if (ReferenceEquals(System.Threading.Thread.CurrentThread, _rbxGuestHostThread))
                    {
                        ApplyGuestHostQosTier(resolvedName);
                    }
                    else
                    {
                        System.Threading.Volatile.Write(ref _rbxPendingGuestName, resolvedName);
                    }
                }
                return resolvedName;'''

def once(path: Path, old: str, new: str) -> None:
    text = path.read_text(encoding='utf-8').replace('\r\n', '\n')
    count = text.count(old)
    if count != 1:
        raise ValueError(f'{path}: expected 1 match for anchor, got {count}: {old[:80]!r}')
    updated = text.replace(old, new, 1)
    with path.open('w', encoding='utf-8', newline='\n') as handle:
        handle.write(updated)


def apply(source):
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        if actual != expected:
            raise ValueError(f'adapt_cold_bindless_array_and_pool_release: unexpected digest for {rel}: {actual} != {expected}')

    array_cache = source / ARRAY_CACHE
    once(array_cache, TBAC_SKIP_COUNTER_OLD, TBAC_SKIP_COUNTER_NEW)
    once(array_cache, TBAC_DELTA_UNCHANGED_OLD, TBAC_DELTA_UNCHANGED_NEW)
    once(array_cache, TBAC_POOL_LOOP_OLD, TBAC_POOL_LOOP_NEW)
    once(array_cache, TBAC_DELTA_CALL1_OLD, TBAC_DELTA_CALL1_NEW)
    once(array_cache, TBAC_DELTA_CALL2_OLD, TBAC_DELTA_CALL2_NEW)
    once(array_cache, TBAC_DELTA_LOOP_OLD, TBAC_DELTA_LOOP_NEW)

    texture_pool = source / TEXTURE_POOL
    once(texture_pool, TP_FIELD_OLD, TP_FIELD_NEW)
    once(texture_pool, TP_INVAL_OLD, TP_INVAL_NEW)
    once(texture_pool, TP_COMPAT_OLD, TP_COMPAT_NEW)

    auto_delete = source / AUTO_DELETE_CACHE
    once(auto_delete, ADC_TRIM_OLD, ADC_TRIM_NEW)
    once(auto_delete, ADC_CALL_OLD, ADC_CALL_NEW)
    once(auto_delete, ADC_UNREF_OLD, ADC_UNREF_NEW)

    texture_cache = source / TEXTURE_CACHE
    once(texture_cache, TC_TRIM_OLD, TC_TRIM_NEW)

    gpu_context = source / GPU_CONTEXT
    once(gpu_context, GPU_TRIM_OLD, GPU_TRIM_NEW)
    once(gpu_context, GPU_TRIM_LOG_OLD, GPU_TRIM_LOG_NEW)
    once(gpu_context, GPU_RETIRE_COLD_OLD, GPU_RETIRE_COLD_NEW)
    once(gpu_context, GPU_COLD_LOG_OLD, GPU_COLD_LOG_NEW)
    once(gpu_context, GPU_HOT_FB_FIELD_OLD, GPU_HOT_FB_FIELD_NEW)
    once(gpu_context, GPU_HOT_FB_GUARD_OLD, GPU_HOT_FB_GUARD_NEW)
    once(gpu_context, GPU_HOT_FB_SYNC_OLD, GPU_HOT_FB_SYNC_NEW)
    once(gpu_context, GPU_QUEUED_POLL_OLD, GPU_QUEUED_POLL_NEW)

    kthread = source / KTHREAD
    once(kthread, KTHREAD_SCHED_EVENT_OLD, KTHREAD_SCHED_EVENT_NEW)
    once(kthread, KTHREAD_START_OLD, KTHREAD_START_NEW)
    once(kthread, KTHREAD_NAME_OLD, KTHREAD_NAME_NEW)

    return [source / rel for rel in BASELINE]
