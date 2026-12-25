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

BASELINE = {
    ARRAY_CACHE: '8cd914ed62b01ba4931b49112ece75170f01eb6557143bc397e19491e48d02d4',
    GPU_CONTEXT: '17c2b3853e9175b58be55aab164e9d2697773d715a83d774ecfa81c2fe57d6d5',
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

    gpu_context = source / GPU_CONTEXT
    once(gpu_context, GPU_FIELDS_OLD, GPU_FIELDS_NEW)
    once(gpu_context, GPU_RELEASE_COLD_OLD, GPU_RELEASE_COLD_NEW)
    once(gpu_context, GPU_DISPOSE_OLD, GPU_DISPOSE_NEW)

    return [source / rel for rel in BASELINE]
