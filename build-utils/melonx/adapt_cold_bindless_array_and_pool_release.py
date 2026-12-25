"""Prune cold departed-zone bindless arrays and preserve true texture age during eviction.

Evidence (IPA 973 / Core f3da2161e59f, Hogwarts Legacy 0100F7E00C70E000, Segment 73 physical iPhone 16 Pro):
- Entering Viaduc (00:01:52), pool-only textures climbed to 12,506 (329 MiB) with unused-for-60s = 0 and released = 0,
  pushing VM compressor to 1,241,504 KiB (50,781 decompressions, 91,494 faults in 2.98 s, avail=4%, 5.6 FPS).
- Root cause 1: TexturePool.ScanColdTextures skips any texture with BindlessArrayMembershipCount > 0, while
  TextureBindingsArrayCache keeps up to 768 buffer-backed arrays (minDelta 45,000 touches) from departed zones
  (Cour de Metamorphose / Hall Central) indefinitely without pruning them by play-time epoch age.
- Root cause 2: CacheEntry.RemoveTrackedTexture and ClearTrackedTextures overwrote texture.LastUseEpoch with
  texture.ContextUseEpoch (now), resetting cold textures' age back to 0 s upon array eviction.
- Root cause 3: Traversing Cour de Metamorphose -> Viaduc takes ~44 s, so a fixed 60 s cold threshold misses
  departed-zone textures under device <= 6% pressure before TrimCaches Critical triggers 144 synchronous
  TextureGetData flushes (105.1 ms) and 22,142 CreateTexture re-creations (227.7 ms).

Changes (fail-closed against post-adapt_memory_budget_cache_and_array_lru digests, UTF-8 LF):
- TextureBindingsArrayCache.cs:
  - Track internal int LastUseEpoch = -1 on CacheEntry (updated O(1) in UpdateFromPool and TouchLru).
  - Preserve true age on RemoveTrackedTexture / ClearTrackedTextures (only advance LastUseEpoch up to entry.LastUseEpoch).
  - Register live instances weakly on GpuContext.
  - Add PruneColdEntries(epoch, minimumAge, maxBufferEntries = 256) to evict cold buffer-backed and direct pool arrays,
    clearing GpuContext.ExtraArrayBindings whenever at least one array is pruned so no disposed array remains cached.
- GpuContext.cs:
  - Keep a WeakReference list of TextureBindingsArrayCache instances, cleared on Dispose.
  - In ReleaseColdTextures, compute effectiveAge (halved down to >= 30 s under device <= 6%, still respecting adaptive
    doubling on reloads), prune cold bindless arrays before ScanColdTextures, and log pruned arrays count.
"""
import hashlib
from pathlib import Path

ARRAY_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsArrayCache.cs'
GPU_CONTEXT = 'src/Ryujinx.Graphics.Gpu/GpuContext.cs'
TEXTURE_POOL = 'src/Ryujinx.Graphics.Gpu/Image/TexturePool.cs'
AUTO_DELETE_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/AutoDeleteCache.cs'
TEXTURE_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureCache.cs'

BASELINE = {
    ARRAY_CACHE: '8cd914ed62b01ba4931b49112ece75170f01eb6557143bc397e19491e48d02d4',
    GPU_CONTEXT: '17c2b3853e9175b58be55aab164e9d2697773d715a83d774ecfa81c2fe57d6d5',
    TEXTURE_POOL: '8aecffd320338bed71f94089456947083467eb2e960d96e163a3f649f2ee946c',
    AUTO_DELETE_CACHE: '3761feac1985f1b80ac16e5d49553adfa878c8e558aaab4ca40b39e241d86f81',
    TEXTURE_CACHE: 'd6e8226a23035446af5c2a2234268a0105e173e57f4cbf752bbf027c888daebf',
}

TBAC_LAST_USE_OLD = '''            /// <summary>
            /// RewindBox (adapt_bindless_retention): when a pool entry was last updated (Environment.TickCount64).
            /// </summary>
            public long LastUse;'''

TBAC_LAST_USE_NEW = '''            /// <summary>
            /// RewindBox (adapt_bindless_retention): when a pool entry was last updated (Environment.TickCount64).
            /// </summary>
            public long LastUse;

            /// <summary>
            /// RewindBox (adapt_cold_bindless_array_and_pool_release): play-time epoch (TextureUseEpoch) when this entry was last used; -1 if unset.
            /// </summary>
            internal int LastUseEpoch = -1;'''

TBAC_REMOVE_TRACKED_OLD = '''            internal void RemoveTrackedTexture(Texture texture)
            {
                if (Textures.Remove(texture))
                {
                    if (texture.BindlessArrayMembershipCount > 0)
                    {
                        texture.BindlessArrayMembershipCount--;
                    }

                    texture.LastUseEpoch = texture.ContextUseEpoch;
                }
            }'''

TBAC_REMOVE_TRACKED_NEW = '''            internal void RemoveTrackedTexture(Texture texture)
            {
                if (Textures.Remove(texture))
                {
                    if (texture.BindlessArrayMembershipCount > 0)
                    {
                        texture.BindlessArrayMembershipCount--;
                    }

                    int usedEpoch = LastUseEpoch >= 0 ? LastUseEpoch : texture.ContextUseEpoch;
                    if (usedEpoch > texture.LastUseEpoch)
                    {
                        texture.LastUseEpoch = usedEpoch;
                    }
                }
            }'''

TBAC_CLEAR_TRACKED_OLD = '''                    foreach (Texture texture in Textures.Keys)
                    {
                        if (texture.BindlessArrayMembershipCount > 0)
                        {
                            texture.BindlessArrayMembershipCount--;
                        }

                        texture.LastUseEpoch = texture.ContextUseEpoch;
                    }'''

TBAC_CLEAR_TRACKED_NEW = '''                    int entryEpoch = LastUseEpoch;
                    foreach (Texture texture in Textures.Keys)
                    {
                        if (texture.BindlessArrayMembershipCount > 0)
                        {
                            texture.BindlessArrayMembershipCount--;
                        }

                        int usedEpoch = entryEpoch >= 0 ? entryEpoch : texture.ContextUseEpoch;
                        if (usedEpoch > texture.LastUseEpoch)
                        {
                            texture.LastUseEpoch = usedEpoch;
                        }
                    }'''

TBAC_CTOR_OLD = '''            _cacheFromPool = new Dictionary<CacheEntryFromPoolKey, CacheEntry>();
            _lruCache = [];
        }'''

TBAC_CTOR_NEW = '''            _cacheFromPool = new Dictionary<CacheEntryFromPoolKey, CacheEntry>();
            _lruCache = [];
            _context.RegisterBindingsArrayCache(this);
        }'''

TBAC_UPDATE_POOL_OLD = '''            long now = Environment.TickCount64;
            entry.LastUse = now;'''

TBAC_UPDATE_POOL_NEW = '''            long now = Environment.TickCount64;
            entry.LastUse = now;
            entry.LastUseEpoch = _context.TextureUseEpoch;'''

TBAC_TOUCH_LRU_OLD = '''            entry.CacheTimestamp = ++_currentTimestamp;
        }'''

TBAC_TOUCH_LRU_NEW = '''            entry.CacheTimestamp = ++_currentTimestamp;
            entry.LastUseEpoch = _context.TextureUseEpoch;
        }'''

TBAC_PRUNE_OLD = '''        /// <summary>
        /// Checks if a handle indicates the binding should have all its textures sourced directly from a pool.
        /// </summary>'''

TBAC_PRUNE_NEW = '''        /// <summary>
        /// RewindBox (adapt_cold_bindless_array_and_pool_release): evicts buffer-backed and direct pool arrays
        /// that have not been used for at least <paramref name="minimumAge"/> seconds of play, dropping their
        /// BindlessArrayMembershipCount while preserving each texture's true last-use epoch.
        /// </summary>
        internal int PruneColdEntries(int epoch, int minimumAge, int maxBufferEntries = 256)
        {
            int pruned = 0;
            LinkedListNode<CacheEntryFromBuffer> nextNode = _lruCache.First;

            while (nextNode != null && pruned < maxBufferEntries)
            {
                CacheEntryFromBuffer entry = nextNode.Value;
                if (entry.LastUseEpoch < 0 || epoch - entry.LastUseEpoch < minimumAge)
                {
                    break;
                }

                LinkedListNode<CacheEntryFromBuffer> toRemove = nextNode;
                nextNode = nextNode.Next;
                _lruCache.Remove(toRemove);
                entry.CacheNode = null;
                entry.Disposed = true;
                RemoveFromContentMap(entry);

                if (_cacheFromBuffer.TryGetValue(entry.Key, out BufferBoundsBinding primaryBinding) &&
                    ReferenceEquals(primaryBinding.Entry, entry))
                {
                    _cacheFromBuffer.Remove(entry.Key);
                }

                entry.ClearTrackedTextures();

                if (entry.IsImage)
                {
                    entry.ImageArray.Dispose();
                }
                else
                {
                    entry.TextureArray.Dispose();
                }

                pruned++;
            }

            if (pruned > 0 && _cacheFromBuffer.Count > 2048)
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

            List<CacheEntryFromPoolKey> poolKeysToRemove = null;

            foreach ((CacheEntryFromPoolKey key, CacheEntry entry) in _cacheFromPool)
            {
                if (entry.LastUseEpoch >= 0 && epoch - entry.LastUseEpoch >= minimumAge)
                {
                    (poolKeysToRemove ??= []).Add(key);

                    Interlocked.Decrement(ref TextureArrayInventory.PoolEntries);
                    Interlocked.Add(ref TextureArrayInventory.PoolEntryBytes, -entry.DeltaBytes());
                    entry.ClearTrackedTextures();

                    if (key.IsImage)
                    {
                        entry.ImageArray.Dispose();
                    }
                    else
                    {
                        entry.TextureArray.Dispose();
                    }

                    pruned++;
                }
            }

            if (poolKeysToRemove != null)
            {
                foreach (CacheEntryFromPoolKey key in poolKeysToRemove)
                {
                    _cacheFromPool.Remove(key);
                }

                PublishIdleEntries(Environment.TickCount64);
            }

            if (pruned > 0)
            {
                _context.ExtraArrayBindings.Clear();
            }

            return pruned;
        }

        /// <summary>
        /// Checks if a handle indicates the binding should have all its textures sourced directly from a pool.
        /// </summary>'''

GPU_FIELDS_OLD = '''        private long _coldReleasedTotal;
        private ulong _coldReleasedBytesTotal;'''

GPU_FIELDS_NEW = '''        private long _coldReleasedTotal;
        private ulong _coldReleasedBytesTotal;
        private readonly List<WeakReference<Image.TextureBindingsArrayCache>> _bindingsArrayCaches = new();

        internal void RegisterBindingsArrayCache(Image.TextureBindingsArrayCache cache)
        {
            lock (TexturePools)
            {
                _bindingsArrayCaches.Add(new WeakReference<Image.TextureBindingsArrayCache>(cache));
            }
        }'''

GPU_RELEASE_COLD_OLD = '''            int reloads = 0;
            int pinned = 0;
            int reloadsSinceLastPass;

            lock (TexturePools)
            {
                foreach (Image.TexturePool pool in TexturePools)
                {
                    reloads += pool.ColdReloads;
                    pinned += pool.ColdPinnedSlots;
                    pool.PruneColdReleases(epoch);
                }

                reloadsSinceLastPass = reloads - _coldReloadsAtLastPass;
                _coldReloadsAtLastPass = reloads;

                // Half of the previous pass's releases came back already: textures stay unused longer before release.
                if (_coldReleasedLastPass > 0 && reloadsSinceLastPass * 2 >= _coldReleasedLastPass)
                {
                    _coldTextureAgeSeconds = Math.Min(_coldTextureAgeSeconds * 2, ColdTextureMaximumAgeSeconds);
                }

                foreach (Image.TexturePool pool in TexturePools)
                {
                    int age = proactive ? Math.Max(2 * ColdTextureInitialAgeSeconds, _coldTextureAgeSeconds) : _coldTextureAgeSeconds;
                    pool.ScanColdTextures(epoch, age, true, byteBudget, countBudget, ref stats);
                }
            }

            _lastColdScanColdCount = stats.Cold;
            _coldReleasedLastPass = stats.Released;
            _coldReleasedTotal += stats.Released;
            _coldReleasedBytesTotal += stats.ReleasedBytes;

            Logger.Info?.Print(LogClass.Gpu,
                $"Cold texture release: device {device}% available; pool-only textures {stats.PoolOnly} ({stats.PoolOnlyBytes / TrimMiB} MiB), " +
                $"unused for {(proactive ? Math.Max(2 * ColdTextureInitialAgeSeconds, _coldTextureAgeSeconds) : _coldTextureAgeSeconds)} s {stats.Cold} ({stats.ColdBytes / TrimMiB} MiB), released {stats.Released} " +
                $"({stats.ReleasedBytes / TrimMiB} MiB; at most {countBudget} or {byteBudget / TrimMiB} MiB a pass, proactive {proactive}); " +
                $"reloads of recently released {reloadsSinceLastPass} (pinned slots {pinned}); skipped holding GPU-written data or copy-linked " +
                $"{stats.GpuData} ({stats.GpuDataBytes / TrimMiB} MiB), kept {stats.Kept}; " +
                $"{System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds:F1} ms (adapt_cold_texture_release)");'''

GPU_RELEASE_COLD_NEW = '''            int reloads = 0;
            int pinned = 0;
            int reloadsSinceLastPass;
            int effectiveAge;
            int prunedArrays = 0;

            lock (TexturePools)
            {
                foreach (Image.TexturePool pool in TexturePools)
                {
                    reloads += pool.ColdReloads;
                    pinned += pool.ColdPinnedSlots;
                    pool.PruneColdReleases(epoch);
                }

                reloadsSinceLastPass = reloads - _coldReloadsAtLastPass;
                _coldReloadsAtLastPass = reloads;

                // Half of the previous pass's releases came back already: textures stay unused longer before release.
                if (_coldReleasedLastPass > 0 && reloadsSinceLastPass * 2 >= _coldReleasedLastPass)
                {
                    _coldTextureAgeSeconds = Math.Min(_coldTextureAgeSeconds * 2, ColdTextureMaximumAgeSeconds);
                }

                effectiveAge = proactive
                    ? Math.Max(2 * ColdTextureInitialAgeSeconds, _coldTextureAgeSeconds)
                    : (device <= 6 ? Math.Max(30, _coldTextureAgeSeconds / 2) : _coldTextureAgeSeconds);

                for (int i = _bindingsArrayCaches.Count - 1; i >= 0; i--)
                {
                    if (_bindingsArrayCaches[i].TryGetTarget(out Image.TextureBindingsArrayCache cache))
                    {
                        prunedArrays += cache.PruneColdEntries(epoch, effectiveAge);
                    }
                    else
                    {
                        _bindingsArrayCaches.RemoveAt(i);
                    }
                }

                foreach (Image.TexturePool pool in TexturePools)
                {
                    pool.ScanColdTextures(epoch, effectiveAge, true, byteBudget, countBudget, ref stats);
                }
            }

            _lastColdScanColdCount = stats.Cold;
            _coldReleasedLastPass = stats.Released;
            _coldReleasedTotal += stats.Released;
            _coldReleasedBytesTotal += stats.ReleasedBytes;

            Logger.Info?.Print(LogClass.Gpu,
                $"Cold texture release: device {device}% available; pool-only textures {stats.PoolOnly} ({stats.PoolOnlyBytes / TrimMiB} MiB), " +
                $"unused for {effectiveAge} s {stats.Cold} ({stats.ColdBytes / TrimMiB} MiB), released {stats.Released} " +
                $"({stats.ReleasedBytes / TrimMiB} MiB; at most {countBudget} or {byteBudget / TrimMiB} MiB a pass, proactive {proactive}); " +
                $"reloads of recently released {reloadsSinceLastPass} (pinned slots {pinned}); skipped holding GPU-written data or copy-linked " +
                $"{stats.GpuData} ({stats.GpuDataBytes / TrimMiB} MiB), kept {stats.Kept}; pruned arrays {prunedArrays}; " +
                $"{System.Diagnostics.Stopwatch.GetElapsedTime(start).TotalMilliseconds:F1} ms (adapt_cold_texture_release)");'''

GPU_DISPOSE_OLD = '''            PhysicalMemoryRegistry.Clear();'''

GPU_DISPOSE_NEW = '''            lock (TexturePools)
            {
                _bindingsArrayCaches.Clear();
            }

            PhysicalMemoryRegistry.Clear();'''

# --- Step 2 (Segment 77 P0 #1B): target compatibility filter for direct bindless pools + cold unreferenced GPU flush ---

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

ADC_TRIM_NEW = '''        private const int MaxColdFlushCountPerPass = 64;
        private const ulong MaxColdFlushBytesPerPass = 64UL * 1024 * 1024;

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
            int coldFlushAge = (freeOnly && device >= 0 && device <= DeviceShortPercent) ? 30 : -1;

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

GPU_COLD_LOG_OLD = '''                $"{stats.GpuData} ({stats.GpuDataBytes / TrimMiB} MiB), kept {stats.Kept}; pruned arrays {prunedArrays}; " +'''
GPU_COLD_LOG_NEW = '''                $"{stats.GpuData} ({stats.GpuDataBytes / TrimMiB} MiB), kept {stats.Kept}; pruned arrays {prunedArrays}; " +
                $"targetSkipped {Image.TextureBindingsArrayCache.ConsumeTargetIncompatibleSkips()}; " +'''

# --- Step 3 (Segment 77 P0 #2): submit hot CPU-feedback Copy/Compute syncpoints immediately (no render-pass split) ---

GPU_HOT_FB_FIELD_OLD = '''        private StrictSyncPacer _strictSyncPacer; // GPU thread only'''
GPU_HOT_FB_FIELD_NEW = '''        private StrictSyncPacer _strictSyncPacer; // GPU thread only
        private bool _hasPendingHotBufferFeedback;

        internal void MarkPendingHotBufferFeedback() => _hasPendingHotBufferFeedback = true;'''

GPU_HOT_FB_GUARD_OLD = '''            if (force || _pendingSync || (syncPoint && SyncpointActions.Count > 0))'''
GPU_HOT_FB_GUARD_NEW = '''            if (force || _pendingSync || _hasPendingHotBufferFeedback || (syncPoint && SyncpointActions.Count > 0))'''

GPU_HOT_FB_SYNC_OLD = '''                if (strict && !force && _strictSyncPacer.Defer(caller, System.Diagnostics.Stopwatch.GetTimestamp(), System.Diagnostics.Stopwatch.Frequency))
                {
                    strict = false;
                }'''
GPU_HOT_FB_SYNC_NEW = '''                bool hotFeedback = _hasPendingHotBufferFeedback;
                _hasPendingHotBufferFeedback = false;
                if (hotFeedback)
                {
                    strict = true;
                }

                if (strict && !force && !hotFeedback && _strictSyncPacer.Defer(caller, System.Diagnostics.Stopwatch.GetTimestamp(), System.Diagnostics.Stopwatch.Frequency))
                {
                    strict = false;
                }'''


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
    once(array_cache, TBAC_LAST_USE_OLD, TBAC_LAST_USE_NEW)
    once(array_cache, TBAC_REMOVE_TRACKED_OLD, TBAC_REMOVE_TRACKED_NEW)
    once(array_cache, TBAC_CLEAR_TRACKED_OLD, TBAC_CLEAR_TRACKED_NEW)
    once(array_cache, TBAC_CTOR_OLD, TBAC_CTOR_NEW)
    once(array_cache, TBAC_UPDATE_POOL_OLD, TBAC_UPDATE_POOL_NEW)
    once(array_cache, TBAC_TOUCH_LRU_OLD, TBAC_TOUCH_LRU_NEW)
    once(array_cache, TBAC_PRUNE_OLD, TBAC_PRUNE_NEW)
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
    once(gpu_context, GPU_FIELDS_OLD, GPU_FIELDS_NEW)
    once(gpu_context, GPU_RELEASE_COLD_OLD, GPU_RELEASE_COLD_NEW)
    once(gpu_context, GPU_DISPOSE_OLD, GPU_DISPOSE_NEW)
    once(gpu_context, GPU_TRIM_OLD, GPU_TRIM_NEW)
    once(gpu_context, GPU_TRIM_LOG_OLD, GPU_TRIM_LOG_NEW)
    once(gpu_context, GPU_COLD_LOG_OLD, GPU_COLD_LOG_NEW)
    once(gpu_context, GPU_HOT_FB_FIELD_OLD, GPU_HOT_FB_FIELD_NEW)
    once(gpu_context, GPU_HOT_FB_GUARD_OLD, GPU_HOT_FB_GUARD_NEW)
    once(gpu_context, GPU_HOT_FB_SYNC_OLD, GPU_HOT_FB_SYNC_NEW)

    return [source / rel for rel in BASELINE]
