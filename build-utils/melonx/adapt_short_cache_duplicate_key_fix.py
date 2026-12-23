"""Handle duplicate non-retained TextureDescriptor keys in AutoDeleteCache.AddShortCache.

Cause (IPA 958 / Core 5ee014aeb4d6, Hogwarts Legacy 0100F7E00C70E000, Segment 52 physical iPhone A18 Pro):
- MeloNX-launch.log L26 / MeloNX-stderr.log L192-195 (2026-12-21T08:45:51Z):
  `System.ArgumentException: An item with the same key has already been added. Key: Ryujinx.Graphics.Gpu.Image.TextureDescriptor`
  at `AutoDeleteCache.AddShortCache(Texture, TextureDescriptor&)` <- `TexturePool.InvalidateRangeImpl(UInt64, UInt64)`.
- When a previous short-cache entry for the exact same `TextureDescriptor` is still live in `_shortCache` or
  `_shortCacheBuilder` (`previous.IsRetained == false`, `previous.InLookup == true`, waiting out its two-present expiry)
  and another pool entry with the identical descriptor enters `AddShortCache`, `_shortCacheLookup.TryAdd` returns false,
  the `IsRetained` branch is skipped, and `_shortCacheLookup.Add` throws `ArgumentException`, terminating the render
  worker and quarantining the session.

Change (AutoDeleteCache.AddShortCache):
1. If `texture.ShortCacheEntry != null` on entry, hold a temporary reference before calling `RemoveShortCache(texture)` so
   its refcount cannot drop to zero in between, and reuse that reference for the replacement entry.
2. When `_shortCacheLookup.TryAdd(entry.Descriptor, entry)` returns false:
   - If the existing lookup entry is retained (`previous.IsRetained`), release it exactly as `adapt_short_cache_reuse` does.
   - Otherwise (`previous` is still live in `_shortCache` or `_shortCacheBuilder`), clear `previous.InLookup = false` so
     its upcoming `ProcessShortCache()` expiry or `RemoveShortCache()` skips `TryRetain` and leaves the newer lookup entry
     intact while cleanly releasing `previous`'s texture reference.
   - Replace `_shortCacheLookup[entry.Descriptor] = entry`.

Fast path unchanged (single `TryAdd` lookup when no duplicate exists). Fail closed on drift against the prepared
`AutoDeleteCache.cs` digest.
"""
import hashlib
from adapt_session import once

CACHE = 'src/Ryujinx.Graphics.Gpu/Image/AutoDeleteCache.cs'

BASELINE = {
    CACHE: '3c5c445f8a6961b800056c509b74b5a2c00ef655fed670842e452c75d1688411',
}

ADD_SHORT_CACHE_OLD = '''        public void AddShortCache(Texture texture, ref TextureDescriptor descriptor)
        {
            ShortTextureCacheEntry entry = RentEntry(texture, descriptor, isAutoDelete: false);

            // RewindBox (adapt_short_cache_reuse): one lookup as before; only when the descriptor is already listed, a retained
            // texture listed under it is superseded (released), and anything else still makes Add throw as before.
            if (!_shortCacheLookup.TryAdd(entry.Descriptor, entry))
            {
                if (_shortCacheLookup[entry.Descriptor] is { IsRetained: true } previous)
                {
                    _reuse.ReleasedInvalid++;
                    ReleaseRetainedEntry(previous);
                }

                _shortCacheLookup.Add(entry.Descriptor, entry);
            }

            entry.InLookup = true;
            _shortCacheBuilder.Add(entry);

            texture.ShortCacheEntry = entry;

            texture.IncrementReferenceCount();
        }
'''

ADD_SHORT_CACHE_NEW = '''        public void AddShortCache(Texture texture, ref TextureDescriptor descriptor)
        {
            // RewindBox (adapt_short_cache_duplicate_key_fix): if this texture already sits in the short cache,
            // replace its entry without letting its reference count drop to zero in between.
            bool hadShortCacheEntry = texture.ShortCacheEntry != null;

            if (hadShortCacheEntry)
            {
                texture.IncrementReferenceCount();
                RemoveShortCache(texture);
            }

            ShortTextureCacheEntry entry = RentEntry(texture, descriptor, isAutoDelete: false);

            // RewindBox (adapt_short_cache_reuse + adapt_short_cache_duplicate_key_fix): one lookup on the fast path;
            // if the descriptor is already listed, supersede either a retained entry (releasing it) or a live short-cache
            // entry still awaiting two-present expiry (detaching it from the lookup so its expiry leaves this entry intact).
            if (!_shortCacheLookup.TryAdd(entry.Descriptor, entry))
            {
                ShortTextureCacheEntry previous = _shortCacheLookup[entry.Descriptor];

                if (previous.IsRetained)
                {
                    _reuse.ReleasedInvalid++;
                    ReleaseRetainedEntry(previous);
                }
                else
                {
                    previous.InLookup = false;
                }

                _shortCacheLookup[entry.Descriptor] = entry;
            }

            entry.InLookup = true;
            _shortCacheBuilder.Add(entry);

            texture.ShortCacheEntry = entry;

            if (!hadShortCacheEntry)
            {
                texture.IncrementReferenceCount();
            }
        }
'''


def apply(source):
    for name, expected in BASELINE.items():
        actual = hashlib.sha256((source / name).read_bytes()).hexdigest()
        assert actual == expected, f'{name}: {actual} != {expected}'

    cache = source / CACHE
    once(cache, ADD_SHORT_CACHE_OLD, ADD_SHORT_CACHE_NEW)

    return [cache]
