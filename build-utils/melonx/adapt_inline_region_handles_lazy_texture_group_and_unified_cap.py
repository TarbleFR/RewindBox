"""Lot 32: Inline RegionHandle storage & lazy Lock, zero-LINQ MultiRegionHandle merge, lazy TextureGroup/TextureGroupHandle overlap & dependency lists, lazy BufferHolder._flushLock, and 256 MiB unified buffer cap.

Root causes proven by physical iPhone IPA 902 (segment 6: managedInUseBytes 348.5 MiB / Gen2 204 MiB,
heap 214 -> 389 MiB, W24 CreateTexture 22,240 calls/5 s) and source audit of MeloNX Gen2 retainers:

1. RegionHandle.cs (65,000-130,000+ granular 4 KiB buffer/texture handles retained permanently in Gen2):
   - Previously eagerly allocated 7 auxiliary heap objects (~272 B) on EVERY RegionHandle:
     * private readonly Lock _preActionLock = new(); (only used on ~5% handles calling RegisterAction),
     * _regions and _guestRegions Lists (never read anywhere in the class!),
     * _allRegions List + backing array (even though 99.9% of handles have 2-3 VirtualRegions).
   - Fix: remove dead _regions/_guestRegions fields, store up to 3 VirtualRegions inline (_region0/_region1/_region2)
     with lazy _extraRegions overflow List, allocate _preActionLock lazily via Interlocked.CompareExchange,
     iterate inline without List enumerators, and clear region references inside TrackingLock on Dispose().
   - Saves 7 Gen2 heap objects (~264 B net) per RegionHandle (~26 MiB / 700k live Gen2 objects per 100k handles).

2. MultiRegionHandle.cs:
   - Replace handles.Cast<RegionHandle>() LINQ iterator allocation in constructor merge loop with direct
     foreach (IRegionHandle rawHandle in handles).

3. TextureCache.cs, TextureGroup.cs & TextureGroupHandle.cs (22,240+ CreateTexture calls/5 s):
   - Lazily allocate TextureCache incompatibleOverlaps list, TextureGroup._incompatibleOverlaps,
     TextureGroupHandle._overlaps, and TextureGroupHandle._dependencies (all null when empty, preserving public
     List properties on TextureGroupHandle for API/test parity).
   - Lock on the internal TextureGroupHandle instance instead of lock(Overlaps) so _overlaps stays null on ~98%
     of textures without child views; add SignalOverlapsModifiedDirty helpers for TextureGroup.
   - Replace LINQ .Any(...), .RemoveAll(...), Array.Exists(..., lambda), and empty Dependencies.ToArray() calls
     with zero-allocation direct loops.

4. Buffer.cs (Apple Silicon unified memory zero-copy expansion):
   - Raise UnifiedBufferMaxSize from 64 MiB to 256 MiB so large UE4/open-world streaming buffers (64-256 MiB)
     alias guest RAM zero-copy via VK_EXT_external_memory_host instead of duplicating Metal RAM (cleanly falls
     back to CreateBuffer if host import fails).

5. BufferHolder.cs:
   - Lazily allocate ReaderWriterLockSlim _flushLock on first GetData() call instead of eagerly on every Vulkan
     BufferHolder (eliminates an undisposed ~112 B ReaderWriterLockSlim on ~99% of buffers).

No physical iPhone FPS or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

REGION_HANDLE = 'src/Ryujinx.Memory/Tracking/RegionHandle.cs'
MULTI_REGION_HANDLE = 'src/Ryujinx.Memory/Tracking/MultiRegionHandle.cs'
TEXTURE_CACHE = 'src/Ryujinx.Graphics.Gpu/Image/TextureCache.cs'
TEXTURE_GROUP = 'src/Ryujinx.Graphics.Gpu/Image/TextureGroup.cs'
TEXTURE_GROUP_HANDLE = 'src/Ryujinx.Graphics.Gpu/Image/TextureGroupHandle.cs'
GPU_BUFFER = 'src/Ryujinx.Graphics.Gpu/Memory/Buffer.cs'
BUFFER_HOLDER = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
SHADER_INFO_BUILDER = 'src/Ryujinx.Graphics.Gpu/Shader/ShaderInfoBuilder.cs'

BASELINE = {
    REGION_HANDLE: '5669d4ec4282dfefd797353884600fd9a4c0579df6205a26a2954eca89ecec1a',
    MULTI_REGION_HANDLE: 'f686e9edb49d5566b571f3fa6aabcce25c58cc61c19396ae44ef206464a17415',
    TEXTURE_CACHE: '3397541504f81dadfbe35204a1da53df7ff16d1498ce8fcb42048cef41d8b6c0',
    TEXTURE_GROUP: 'a6c5dc932f3a80e179085397da3409cf04122468917e977d97c5eb90520ac068',
    TEXTURE_GROUP_HANDLE: '0de5cf236ba800abf2860c72812d5e6526c3ed5e4949dadff10d19891d52d343',
    GPU_BUFFER: '97cb55e35cb06e15b46537bcf6e6c624874d629157202bca9c2dedcdd37ef5f4',
    BUFFER_HOLDER: '1c5e23178fb4fbeeae114e8a27e84581bee450f2f2b7e374cda21d579bdd05f1',
    SHADER_INFO_BUILDER: '3a2ac7f066c6024e9ff577b989949c0720152149444c9b405955ee9d022ec89c',
}

# 1. RegionHandle.cs: inline 3-slot VirtualRegion storage + lazy Lock
RH_FIELDS_OLD = '''        private readonly Lock _preActionLock = new();
        private RegionSignal _preAction; // Action to perform before a read or write. This will block the memory access.
        private RegionSignal _writePreAction; // RewindBox (adapt_unified_memory_zero_copy): runs before CPU write only, keeping PROT_READ.
        private PreciseRegionSignal _preciseAction; // Action to perform on a precise read or write.
        private readonly List<VirtualRegion> _regions;
        private readonly List<VirtualRegion> _guestRegions;
        private readonly List<VirtualRegion> _allRegions;
        private readonly MemoryTracking _tracking;'''

RH_FIELDS_NEW = '''        // RewindBox (adapt_inline_region_handles_lazy_texture_group_and_unified_cap): allocate _preActionLock lazily
        // and store up to 3 VirtualRegions inline instead of pinning 3 Lists + 3 backing arrays + 1 Lock per handle in Gen2.
        private Lock _preActionLock;
        private RegionSignal _preAction; // Action to perform before a read or write. This will block the memory access.
        private RegionSignal _writePreAction; // RewindBox (adapt_unified_memory_zero_copy): runs before CPU write only, keeping PROT_READ.
        private PreciseRegionSignal _preciseAction; // Action to perform on a precise read or write.
        private VirtualRegion _region0;
        private VirtualRegion _region1;
        private VirtualRegion _region2;
        private List<VirtualRegion> _extraRegions;
        private readonly MemoryTracking _tracking;

        private Lock GetPreActionLock()
        {
            Lock preActionLock = Volatile.Read(ref _preActionLock);
            if (preActionLock != null)
            {
                return preActionLock;
            }

            Lock created = new();
            return Interlocked.CompareExchange(ref _preActionLock, created, null) ?? created;
        }'''

RH_CTOR1_OLD = '''            _tracking = tracking;

            _regions = tracking.GetVirtualRegionsForHandle(address, size, false);
            _guestRegions = GetGuestRegions(tracking, address, size, flags);
            _allRegions = new List<VirtualRegion>(_regions.Count + _guestRegions.Count);

            InitializeRegions();
        }

        /// <summary>
        /// Create a new region handle. The handle is registered with the given tracking object,
        /// and will be notified of any changes to the specified region.
        /// </summary>
        /// <param name="tracking">Tracking object for the target memory block</param>
        /// <param name="address">Virtual address of the region to track</param>
        /// <param name="size">Size of the region to track</param>
        /// <param name="realAddress">The real, unaligned address of the handle</param>
        /// <param name="realSize">The real, unaligned size of the handle</param>
        /// <param name="id">Handle ID</param>
        /// <param name="flags">Region flags</param>
        /// <param name="mapped">True if the region handle starts mapped</param>
        internal RegionHandle(MemoryTracking tracking, ulong address, ulong size, ulong realAddress, ulong realSize, int id, RegionFlags flags, bool mapped = true)
        {
            Bitmap = new ConcurrentBitmap(1, mapped);

            Id = id;

            Unmapped = !mapped;

            Address = address;
            Size = size;
            EndAddress = address + size;

            RealAddress = realAddress;
            RealSize = realSize;
            RealEndAddress = realAddress + realSize;

            _tracking = tracking;

            _regions = tracking.GetVirtualRegionsForHandle(address, size, false);
            _guestRegions = GetGuestRegions(tracking, address, size, flags);
            _allRegions = new List<VirtualRegion>(_regions.Count + _guestRegions.Count);

            InitializeRegions();
        }'''

RH_CTOR1_NEW = '''            _tracking = tracking;

            InitializeRegions(
                tracking.GetVirtualRegionsForHandle(address, size, false),
                GetGuestRegions(tracking, address, size, flags));
        }

        /// <summary>
        /// Create a new region handle. The handle is registered with the given tracking object,
        /// and will be notified of any changes to the specified region.
        /// </summary>
        /// <param name="tracking">Tracking object for the target memory block</param>
        /// <param name="address">Virtual address of the region to track</param>
        /// <param name="size">Size of the region to track</param>
        /// <param name="realAddress">The real, unaligned address of the handle</param>
        /// <param name="realSize">The real, unaligned size of the handle</param>
        /// <param name="id">Handle ID</param>
        /// <param name="flags">Region flags</param>
        /// <param name="mapped">True if the region handle starts mapped</param>
        internal RegionHandle(MemoryTracking tracking, ulong address, ulong size, ulong realAddress, ulong realSize, int id, RegionFlags flags, bool mapped = true)
        {
            Bitmap = new ConcurrentBitmap(1, mapped);

            Id = id;

            Unmapped = !mapped;

            Address = address;
            Size = size;
            EndAddress = address + size;

            RealAddress = realAddress;
            RealSize = realSize;
            RealEndAddress = realAddress + realSize;

            _tracking = tracking;

            InitializeRegions(
                tracking.GetVirtualRegionsForHandle(address, size, false),
                GetGuestRegions(tracking, address, size, flags));
        }'''

RH_INIT_OLD = '''        private void InitializeRegions()
        {
            _allRegions.AddRange(_regions);
            _allRegions.AddRange(_guestRegions);

            foreach (VirtualRegion region in _allRegions)
            {
                region.Handles.Add(this);
            }
        }'''

RH_INIT_NEW = '''        private void AddRegionSlot(VirtualRegion region)
        {
            if (_region0 == null)
            {
                _region0 = region;
            }
            else if (_region1 == null)
            {
                _region1 = region;
            }
            else if (_region2 == null)
            {
                _region2 = region;
            }
            else
            {
                (_extraRegions ??= new List<VirtualRegion>(4)).Add(region);
            }
        }

        private void InitializeRegions(List<VirtualRegion> regions, List<VirtualRegion> guestRegions)
        {
            for (int i = 0; i < regions.Count; i++)
            {
                VirtualRegion region = regions[i];
                AddRegionSlot(region);
                region.Handles.Add(this);
            }

            for (int i = 0; i < guestRegions.Count; i++)
            {
                VirtualRegion region = guestRegions[i];
                AddRegionSlot(region);
                region.Handles.Add(this);
            }
        }'''

RH_SIGNAL_LOCK_OLD = '''                try
                {
                    lock (_preActionLock)
                    {
                        _preAction?.Invoke(maxAddress, minEndAddress - maxAddress);'''

RH_SIGNAL_LOCK_NEW = '''                try
                {
                    lock (GetPreActionLock())
                    {
                        _preAction?.Invoke(maxAddress, minEndAddress - maxAddress);'''

RH_REPROTECT_OLD = '''            lock (_tracking.TrackingLock)
            {
                foreach (VirtualRegion region in _allRegions)
                {
                    protectionChanged |= region.UpdateProtection();
                }
            }'''

RH_REPROTECT_NEW = '''            lock (_tracking.TrackingLock)
            {
                if (_region0 != null)
                {
                    protectionChanged |= _region0.UpdateProtection();
                }

                if (_region1 != null)
                {
                    protectionChanged |= _region1.UpdateProtection();
                }

                if (_region2 != null)
                {
                    protectionChanged |= _region2.UpdateProtection();
                }

                if (_extraRegions != null)
                {
                    for (int i = 0; i < _extraRegions.Count; i++)
                    {
                        protectionChanged |= _extraRegions[i].UpdateProtection();
                    }
                }
            }'''

RH_REG_ACTION_OLD = '''            lock (_preActionLock)
            {
                RegionSignal lastAction = Interlocked.Exchange(ref _preAction, action);

                if (lastAction == null && action != lastAction)
                {
                    lock (_tracking.TrackingLock)
                    {
                        foreach (VirtualRegion region in _allRegions)
                        {
                            region.UpdateProtection();
                        }
                    }
                }
            }'''

RH_REG_ACTION_NEW = '''            lock (GetPreActionLock())
            {
                RegionSignal lastAction = Interlocked.Exchange(ref _preAction, action);

                if (lastAction == null && action != lastAction)
                {
                    lock (_tracking.TrackingLock)
                    {
                        _region0?.UpdateProtection();
                        _region1?.UpdateProtection();
                        _region2?.UpdateProtection();

                        if (_extraRegions != null)
                        {
                            for (int i = 0; i < _extraRegions.Count; i++)
                            {
                                _extraRegions[i].UpdateProtection();
                            }
                        }
                    }
                }
            }'''

RH_ADD_CHILD_OLD = '''        internal void AddChild(VirtualRegion region)
        {
            if (region.Guest)
            {
                _guestRegions.Add(region);
            }
            else
            {
                _regions.Add(region);
            }

            _allRegions.Add(region);
        }'''

RH_ADD_CHILD_NEW = '''        internal void AddChild(VirtualRegion region)
        {
            AddRegionSlot(region);
        }'''

RH_DISPOSE_OLD = '''            lock (_tracking.TrackingLock)
            {
                foreach (VirtualRegion region in _allRegions)
                {
                    region.RemoveHandle(this);
                }
            }'''

RH_DISPOSE_NEW = '''            lock (_tracking.TrackingLock)
            {
                if (_region0 != null)
                {
                    _region0.RemoveHandle(this);
                    _region0 = null;
                }

                if (_region1 != null)
                {
                    _region1.RemoveHandle(this);
                    _region1 = null;
                }

                if (_region2 != null)
                {
                    _region2.RemoveHandle(this);
                    _region2 = null;
                }

                if (_extraRegions != null)
                {
                    for (int i = 0; i < _extraRegions.Count; i++)
                    {
                        _extraRegions[i].RemoveHandle(this);
                    }

                    _extraRegions = null;
                }
            }'''

# 2. MultiRegionHandle.cs: remove handles.Cast<RegionHandle>() LINQ allocation
MRH_CAST_OLD = '''                foreach (RegionHandle handle in handles.Cast<RegionHandle>())
                {'''

MRH_CAST_NEW = '''                // RewindBox (adapt_inline_region_handles_lazy_texture_group_and_unified_cap): avoid LINQ Cast iterator allocation.
                foreach (IRegionHandle rawHandle in handles)
                {
                    RegionHandle handle = (RegionHandle)rawHandle;'''

# 3. TextureCache.cs: lazy incompatibleOverlaps list & direct loop instead of LINQ .Any()
TC_LIST_OLD = '''                List<TextureIncompatibleOverlap> incompatibleOverlaps = [];'''

TC_LIST_NEW = '''                // RewindBox (adapt_inline_region_handles_lazy_texture_group_and_unified_cap): allocate incompatibleOverlaps lazily (~99.9% empty).
                List<TextureIncompatibleOverlap> incompatibleOverlaps = null;'''

TC_ANY_OLD = '''                        if (!overlap.IsView && dataOverlaps && !incompatibleOverlaps.Any(incompatible => incompatible.Group == overlap.Group))
                        {
                            incompatibleOverlaps.Add(new TextureIncompatibleOverlap(overlap.Group, compatibility));
                        }'''

TC_ANY_NEW = '''                        if (!overlap.IsView && dataOverlaps)
                        {
                            bool alreadyAdded = false;
                            if (incompatibleOverlaps != null)
                            {
                                TextureGroup overlapGroup = overlap.Group;
                                for (int k = 0; k < incompatibleOverlaps.Count; k++)
                                {
                                    if (incompatibleOverlaps[k].Group == overlapGroup)
                                    {
                                        alreadyAdded = true;
                                        break;
                                    }
                                }
                            }

                            if (!alreadyAdded)
                            {
                                (incompatibleOverlaps ??= []).Add(new TextureIncompatibleOverlap(overlap.Group, compatibility));
                            }
                        }'''

# 4. TextureGroup.cs: lazy _incompatibleOverlaps + direct loops + SignalOverlapsModifiedDirty helpers
TG_PROP_OLD = '''        public bool HasIncompatibleOverlaps => _incompatibleOverlaps.Count > 0;'''

TG_PROP_NEW = '''        public bool HasIncompatibleOverlaps => _incompatibleOverlaps != null && _incompatibleOverlaps.Count > 0;'''

TG_FIELD_OLD = '''        private readonly List<TextureIncompatibleOverlap> _incompatibleOverlaps;
        private bool _incompatibleOverlapsDirty = true;
        private readonly bool _flushIncompatibleOverlaps;'''

TG_FIELD_NEW = '''        // RewindBox (adapt_inline_region_handles_lazy_texture_group_and_unified_cap): lazy _incompatibleOverlaps (null when empty).
        private List<TextureIncompatibleOverlap> _incompatibleOverlaps;
        private bool _incompatibleOverlapsDirty;
        private readonly bool _flushIncompatibleOverlaps;'''

TG_CTOR_OLD = '''            _incompatibleOverlaps = incompatibleOverlaps;
            _flushIncompatibleOverlaps = TextureCompatibility.IsFormatHostIncompatible(storage.Info, context.Capabilities);'''

TG_CTOR_NEW = '''            _incompatibleOverlaps = incompatibleOverlaps != null && incompatibleOverlaps.Count > 0 ? incompatibleOverlaps : null;
            _incompatibleOverlapsDirty = _incompatibleOverlaps != null;
            _flushIncompatibleOverlaps = TextureCompatibility.IsFormatHostIncompatible(storage.Info, context.Capabilities);'''

TG_INIT_OV_OLD = '''        public void InitializeOverlaps()
        {
            foreach (TextureIncompatibleOverlap overlap in _incompatibleOverlaps)
            {
                if (overlap.Compatibility == TextureViewCompatibility.LayoutIncompatible)
                {
                    CreateCopyDependency(overlap.Group, false);
                }

                overlap.Group._incompatibleOverlaps.Add(new TextureIncompatibleOverlap(this, overlap.Compatibility));
                overlap.Group._incompatibleOverlapsDirty = true;
            }

            if (_incompatibleOverlaps.Count > 0)
            {
                SignalIncompatibleOverlapModified();
            }
        }'''

TG_INIT_OV_NEW = '''        private void RemoveIncompatibleOverlapGroup(TextureGroup target)
        {
            List<TextureIncompatibleOverlap> list = _incompatibleOverlaps;
            if (list == null)
            {
                return;
            }

            for (int i = list.Count - 1; i >= 0; i--)
            {
                if (list[i].Group == target)
                {
                    list.RemoveAt(i);
                }
            }
        }

        public void InitializeOverlaps()
        {
            List<TextureIncompatibleOverlap> overlaps = _incompatibleOverlaps;
            if (overlaps == null || overlaps.Count == 0)
            {
                return;
            }

            for (int i = 0; i < overlaps.Count; i++)
            {
                TextureIncompatibleOverlap overlap = overlaps[i];
                if (overlap.Compatibility == TextureViewCompatibility.LayoutIncompatible)
                {
                    CreateCopyDependency(overlap.Group, false);
                }

                (overlap.Group._incompatibleOverlaps ??= []).Add(new TextureIncompatibleOverlap(this, overlap.Compatibility));
                overlap.Group._incompatibleOverlapsDirty = true;
            }

            SignalIncompatibleOverlapModified();
        }'''

TG_FLUSH_OV_OLD = '''        public bool FlushIncompatibleOverlapsIfNeeded()
        {
            if (_flushIncompatibleOverlaps && _incompatibleOverlapsDirty)
            {
                bool flushed = false;

                foreach (TextureIncompatibleOverlap overlap in _incompatibleOverlaps)
                {
                    flushed |= overlap.Group.Storage.FlushModified(true);
                }

                _incompatibleOverlapsDirty = false;

                return flushed;
            }
            else
            {
                return false;
            }
        }'''

TG_FLUSH_OV_NEW = '''        public bool FlushIncompatibleOverlapsIfNeeded()
        {
            if (_flushIncompatibleOverlaps && _incompatibleOverlapsDirty)
            {
                bool flushed = false;

                if (_incompatibleOverlaps != null)
                {
                    for (int i = 0; i < _incompatibleOverlaps.Count; i++)
                    {
                        flushed |= _incompatibleOverlaps[i].Group.Storage.FlushModified(true);
                    }
                }

                _incompatibleOverlapsDirty = false;

                return flushed;
            }
            else
            {
                return false;
            }
        }'''

TG_SHOULD_FLUSH_OLD = '''        private bool ShouldFlushTriggerTracking()
        {
            foreach (TextureIncompatibleOverlap overlap in _incompatibleOverlaps)
            {
                if (overlap.Group._flushIncompatibleOverlaps)
                {
                    return true;
                }
            }

            return false;
        }'''

TG_SHOULD_FLUSH_NEW = '''        private bool ShouldFlushTriggerTracking()
        {
            if (_incompatibleOverlaps != null)
            {
                for (int i = 0; i < _incompatibleOverlaps.Count; i++)
                {
                    if (_incompatibleOverlaps[i].Group._flushIncompatibleOverlaps)
                    {
                        return true;
                    }
                }
            }

            return false;
        }'''

TG_TRACKED_OV_OLD = '''                        if (tracked)
                        {
                            group.Modified = false;

                            foreach (Texture texture in group.Overlaps)
                            {
                                texture.SignalModifiedDirty();
                            }
                        }'''

TG_TRACKED_OV_NEW = '''                        if (tracked)
                        {
                            group.Modified = false;
                            group.SignalOverlapsModifiedDirty();
                        }'''

TG_CLEAR_OV_OLD = '''        private void ClearIncompatibleOverlaps(Texture texture)
        {
            if (_incompatibleOverlapsDirty)
            {
                foreach (TextureIncompatibleOverlap incompatible in _incompatibleOverlaps)
                {
                    incompatible.Group.ClearModified(texture.Range, this);

                    incompatible.Group.SignalIncompatibleOverlapModified();
                }

                _incompatibleOverlapsDirty = false;
            }
        }'''

TG_CLEAR_OV_NEW = '''        private void ClearIncompatibleOverlaps(Texture texture)
        {
            if (_incompatibleOverlapsDirty)
            {
                if (_incompatibleOverlaps != null)
                {
                    for (int i = 0; i < _incompatibleOverlaps.Count; i++)
                    {
                        TextureGroup group = _incompatibleOverlaps[i].Group;
                        group.ClearModified(texture.Range, this);
                        group.SignalIncompatibleOverlapModified();
                    }
                }

                _incompatibleOverlapsDirty = false;
            }
        }'''

TG_ABSORB_OLD = '''            foreach (TextureIncompatibleOverlap incompatible in other._incompatibleOverlaps)
            {
                RegisterIncompatibleOverlap(incompatible, false);

                incompatible.Group._incompatibleOverlaps.RemoveAll(overlap => overlap.Group == other);
            }'''

TG_ABSORB_NEW = '''            if (other._incompatibleOverlaps != null)
            {
                for (int i = 0; i < other._incompatibleOverlaps.Count; i++)
                {
                    TextureIncompatibleOverlap incompatible = other._incompatibleOverlaps[i];
                    RegisterIncompatibleOverlap(incompatible, false);
                    incompatible.Group.RemoveIncompatibleOverlapGroup(other);
                }
            }'''

TG_REG_OV_OLD = '''        public void RegisterIncompatibleOverlap(TextureIncompatibleOverlap other, bool copy)
        {
            if (!_incompatibleOverlaps.Any(overlap => overlap.Group == other.Group))
            {
                if (copy && other.Compatibility == TextureViewCompatibility.LayoutIncompatible)
                {
                    // Any of the group's views may share compatibility, even if the parents do not fully.
                    CreateCopyDependency(other.Group, false);
                }

                _incompatibleOverlaps.Add(other);
                other.Group._incompatibleOverlaps.Add(new TextureIncompatibleOverlap(this, other.Compatibility));
            }

            other.Group.SignalIncompatibleOverlapModified();
            SignalIncompatibleOverlapModified();
        }'''

TG_REG_OV_NEW = '''        public void RegisterIncompatibleOverlap(TextureIncompatibleOverlap other, bool copy)
        {
            bool exists = false;
            if (_incompatibleOverlaps != null)
            {
                for (int i = 0; i < _incompatibleOverlaps.Count; i++)
                {
                    if (_incompatibleOverlaps[i].Group == other.Group)
                    {
                        exists = true;
                        break;
                    }
                }
            }

            if (!exists)
            {
                if (copy && other.Compatibility == TextureViewCompatibility.LayoutIncompatible)
                {
                    // Any of the group's views may share compatibility, even if the parents do not fully.
                    CreateCopyDependency(other.Group, false);
                }

                (_incompatibleOverlaps ??= []).Add(other);
                (other.Group._incompatibleOverlaps ??= []).Add(new TextureIncompatibleOverlap(this, other.Compatibility));
            }

            other.Group.SignalIncompatibleOverlapModified();
            SignalIncompatibleOverlapModified();
        }'''

TG_CLEAR_MOD_OV_OLD = '''                        handle.Modified = false;
                        handle.DeferredCopy = null;
                        Storage.SignalModifiedDirty();

                        lock (handle.Overlaps)
                        {
                            foreach (Texture texture in handle.Overlaps)
                            {
                                texture.SignalModifiedDirty();
                            }
                        }'''

TG_CLEAR_MOD_OV_NEW = '''                        handle.Modified = false;
                        handle.DeferredCopy = null;
                        Storage.SignalModifiedDirty();
                        handle.SignalOverlapsModifiedDirtyLocked();'''

TG_FLUSH_ACT_OV_OLD = '''                Storage.SignalModifiedDirty();

                lock (handle.Overlaps)
                {
                    foreach (Texture texture in handle.Overlaps)
                    {
                        texture.SignalModifiedDirty();
                    }
                }'''

TG_FLUSH_ACT_OV_NEW = '''                Storage.SignalModifiedDirty();
                handle.SignalOverlapsModifiedDirtyLocked();'''

TG_DISPOSE_OV_OLD = '''            foreach (TextureIncompatibleOverlap incompatible in _incompatibleOverlaps)
            {
                incompatible.Group._incompatibleOverlaps.RemoveAll(overlap => overlap.Group == this);
            }'''

TG_DISPOSE_OV_NEW = '''            if (_incompatibleOverlaps != null)
            {
                for (int i = 0; i < _incompatibleOverlaps.Count; i++)
                {
                    _incompatibleOverlaps[i].Group.RemoveIncompatibleOverlapGroup(this);
                }

                _incompatibleOverlaps.Clear();
            }'''

# 5. TextureGroupHandle.cs: lazy _overlaps and _dependencies + lock (this) + zero-LINQ CheckDirty
TGH_PROPS_OLD = '''        /// <summary>
        /// The textures which this handle overlaps with.
        /// </summary>
        public List<Texture> Overlaps { get; }

        /// <summary>
        /// The CPU memory tracking handles that cover this handle.
        /// </summary>
        public RegionHandle[] Handles { get; }

        /// <summary>
        /// True if a texture overlapping this handle has been modified. Is set false when the flush action is called.
        /// </summary>
        public bool Modified { get; set; }

        /// <summary>
        /// Dependencies to handles from other texture groups.
        /// </summary>
        public List<TextureDependency> Dependencies { get; }'''

TGH_PROPS_NEW = '''        // RewindBox (adapt_inline_region_handles_lazy_texture_group_and_unified_cap): lazily allocate
        // _overlaps (~98% empty) and _dependencies (~99.9% empty) while keeping public List properties.
        private List<Texture> _overlaps;
        private List<TextureDependency> _dependencies;

        /// <summary>
        /// The textures which this handle overlaps with.
        /// </summary>
        public List<Texture> Overlaps => _overlaps ??= [];

        /// <summary>
        /// The CPU memory tracking handles that cover this handle.
        /// </summary>
        public RegionHandle[] Handles { get; }

        /// <summary>
        /// True if a texture overlapping this handle has been modified. Is set false when the flush action is called.
        /// </summary>
        public bool Modified { get; set; }

        /// <summary>
        /// Dependencies to handles from other texture groups.
        /// </summary>
        public List<TextureDependency> Dependencies => _dependencies ??= [];'''

TGH_CTOR_OLD = '''            Offset = offset;
            Size = (int)size;
            Overlaps = [];
            Dependencies = [];'''

TGH_CTOR_NEW = '''            Offset = offset;
            Size = (int)size;'''

TGH_DIRTY_OLD = '''        private void DirtyAction()
        {
            // Notify all textures that belong to this handle.

            _group.Storage.SignalGroupDirty();

            lock (Overlaps)
            {
                foreach (Texture overlap in Overlaps)
                {
                    overlap.SignalGroupDirty();
                }
            }

            DeferredCopy = null;
        }'''

TGH_DIRTY_NEW = '''        private void DirtyAction()
        {
            // Notify all textures that belong to this handle.

            _group.Storage.SignalGroupDirty();

            lock (this)
            {
                if (_overlaps != null)
                {
                    for (int i = 0; i < _overlaps.Count; i++)
                    {
                        _overlaps[i].SignalGroupDirty();
                    }
                }
            }

            DeferredCopy = null;
        }

        internal void SignalOverlapsModifiedDirty()
        {
            if (_overlaps != null)
            {
                for (int i = 0; i < _overlaps.Count; i++)
                {
                    _overlaps[i].SignalModifiedDirty();
                }
            }
        }

        internal void SignalOverlapsModifiedDirtyLocked()
        {
            lock (this)
            {
                if (_overlaps != null)
                {
                    for (int i = 0; i < _overlaps.Count; i++)
                    {
                        _overlaps[i].SignalModifiedDirty();
                    }
                }
            }
        }'''

TGH_RECALC_OLD = '''        public void RecalculateOverlaps(TextureGroup group, IEnumerable<Texture> views)
        {
            // Overlaps can be accessed from the memory tracking signal handler, so access must be atomic.
            lock (Overlaps)
            {
                int endOffset = Offset + Size;

                Overlaps.Clear();

                foreach (Texture view in views)
                {
                    int viewOffset = group.FindOffset(view);
                    if (viewOffset < endOffset && Offset < viewOffset + (int)view.Size)
                    {
                        Overlaps.Add(view);
                    }
                }
            }
        }'''

TGH_RECALC_NEW = '''        public void RecalculateOverlaps(TextureGroup group, IEnumerable<Texture> views)
        {
            // Overlaps can be accessed from the memory tracking signal handler, so access must be atomic.
            lock (this)
            {
                int endOffset = Offset + Size;

                _overlaps?.Clear();

                foreach (Texture view in views)
                {
                    int viewOffset = group.FindOffset(view);
                    if (viewOffset < endOffset && Offset < viewOffset + (int)view.Size)
                    {
                        (_overlaps ??= []).Add(view);
                    }
                }
            }
        }'''

TGH_ADD_REM_OV_OLD = '''        public void AddOverlap(int offset, Texture view)
        {
            // Overlaps can be accessed from the memory tracking signal handler, so access must be atomic.

            if (OverlapsWith(offset, (int)view.Size))
            {
                lock (Overlaps)
                {
                    Overlaps.Add(view);
                }
            }
        }

        /// <summary>
        /// Removes a single texture view as an overlap if its range overlaps.
        /// </summary>
        /// <param name="offset">The offset of the view in the group</param>
        /// <param name="view">The texture to add as an overlap</param>
        public void RemoveOverlap(int offset, Texture view)
        {
            // Overlaps can be accessed from the memory tracking signal handler, so access must be atomic.

            if (OverlapsWith(offset, (int)view.Size))
            {
                lock (Overlaps)
                {
                    Overlaps.Remove(view);
                }
            }
        }'''

TGH_ADD_REM_OV_NEW = '''        public void AddOverlap(int offset, Texture view)
        {
            // Overlaps can be accessed from the memory tracking signal handler, so access must be atomic.

            if (OverlapsWith(offset, (int)view.Size))
            {
                lock (this)
                {
                    (_overlaps ??= []).Add(view);
                }
            }
        }

        /// <summary>
        /// Removes a single texture view as an overlap if its range overlaps.
        /// </summary>
        /// <param name="offset">The offset of the view in the group</param>
        /// <param name="view">The texture to add as an overlap</param>
        public void RemoveOverlap(int offset, Texture view)
        {
            // Overlaps can be accessed from the memory tracking signal handler, so access must be atomic.

            if (OverlapsWith(offset, (int)view.Size))
            {
                lock (this)
                {
                    _overlaps?.Remove(view);
                }
            }
        }'''

TGH_SIG_MOD_OLD = '''            foreach (TextureDependency dependency in Dependencies)
            {
                dependency.SignalModified();
            }'''

TGH_SIG_MOD_NEW = '''            if (_dependencies != null)
            {
                for (int i = 0; i < _dependencies.Count; i++)
                {
                    _dependencies[i].SignalModified();
                }
            }'''

TGH_SYNC_DEP_OLD = '''        public void SynchronizeDependents()
        {
            foreach (TextureDependency dependency in Dependencies)
            {
                TextureGroupHandle otherHandle = dependency.Other.Handle;

                if (otherHandle.DeferredCopy == this)
                {
                    otherHandle._group.Storage.SynchronizeMemory();
                }
            }
        }'''

TGH_SYNC_DEP_NEW = '''        public void SynchronizeDependents()
        {
            if (_dependencies != null)
            {
                for (int i = 0; i < _dependencies.Count; i++)
                {
                    TextureGroupHandle otherHandle = _dependencies[i].Other.Handle;

                    if (otherHandle.DeferredCopy == this)
                    {
                        otherHandle._group.Storage.SynchronizeMemory();
                    }
                }
            }
        }'''

TGH_SYNC_ACT_OLD = '''            lock (Overlaps)
            {
                foreach (Texture texture in Overlaps)
                {
                    texture.SignalModifiedDirty();
                }
            }'''

TGH_SYNC_ACT_NEW = '''            SignalOverlapsModifiedDirtyLocked();'''

TGH_DEFER_OLD = '''        public void DeferCopy(TextureGroupHandle copyFrom)
        {
            Modified = false;
            DeferredCopy = copyFrom;

            _group.Storage.SignalGroupDirty();

            foreach (Texture overlap in Overlaps)
            {
                overlap.SignalGroupDirty();
            }
        }'''

TGH_DEFER_NEW = '''        public void DeferCopy(TextureGroupHandle copyFrom)
        {
            Modified = false;
            DeferredCopy = copyFrom;

            _group.Storage.SignalGroupDirty();

            if (_overlaps != null)
            {
                for (int i = 0; i < _overlaps.Count; i++)
                {
                    _overlaps[i].SignalGroupDirty();
                }
            }
        }'''

TGH_CREATE_DEP_OLD = '''            // Does this dependency already exist?
            foreach (TextureDependency existing in Dependencies)
            {
                if (existing.Other.Handle == other)
                {
                    // Do not need to create it again. May need to set the dirty flag.
                    return;
                }
            }

            _group.HasCopyDependencies = true;
            other._group.HasCopyDependencies = true;

            TextureDependency dependency = new(this);
            TextureDependency otherDependency = new(other);

            dependency.Other = otherDependency;
            otherDependency.Other = dependency;

            Dependencies.Add(dependency);
            other.Dependencies.Add(otherDependency);

            // Recursively create dependency:
            // All of this handle's dependencies must depend on the other.
            foreach (TextureDependency existing in Dependencies.ToArray())
            {
                if (existing != dependency && existing.Other.Handle != other)
                {
                    existing.Other.Handle.CreateCopyDependency(other);
                }
            }

            // All of the other handle's dependencies must depend on this.
            foreach (TextureDependency existing in other.Dependencies.ToArray())
            {
                if (existing != otherDependency && existing.Other.Handle != this)
                {
                    existing.Other.Handle.CreateCopyDependency(this);

                    if (copyToOther && Modified)
                    {
                        existing.Other.Handle.DeferCopy(this);
                    }
                }
            }'''

TGH_CREATE_DEP_NEW = '''            // Does this dependency already exist?
            if (_dependencies != null)
            {
                for (int i = 0; i < _dependencies.Count; i++)
                {
                    if (_dependencies[i].Other.Handle == other)
                    {
                        // Do not need to create it again. May need to set the dirty flag.
                        return;
                    }
                }
            }

            _group.HasCopyDependencies = true;
            other._group.HasCopyDependencies = true;

            TextureDependency dependency = new(this);
            TextureDependency otherDependency = new(other);

            dependency.Other = otherDependency;
            otherDependency.Other = dependency;

            List<TextureDependency> deps = _dependencies ??= [];
            List<TextureDependency> otherDeps = other._dependencies ??= [];

            deps.Add(dependency);
            otherDeps.Add(otherDependency);

            // Recursively create dependency:
            // All of this handle's dependencies must depend on the other.
            if (deps.Count > 1)
            {
                foreach (TextureDependency existing in deps.ToArray())
                {
                    if (existing != dependency && existing.Other.Handle != other)
                    {
                        existing.Other.Handle.CreateCopyDependency(other);
                    }
                }
            }

            // All of the other handle's dependencies must depend on this.
            if (otherDeps.Count > 1)
            {
                foreach (TextureDependency existing in otherDeps.ToArray())
                {
                    if (existing != otherDependency && existing.Other.Handle != this)
                    {
                        existing.Other.Handle.CreateCopyDependency(this);

                        if (copyToOther && Modified)
                        {
                            existing.Other.Handle.DeferCopy(this);
                        }
                    }
                }
            }'''

TGH_REM_CHECK_OLD = '''        public void RemoveDependency(TextureDependency dependency)
        {
            Dependencies.Remove(dependency);
        }

        /// <summary>
        /// Check if any of this handle's memory tracking handles are dirty.
        /// </summary>
        /// <returns>True if at least one of the handles is dirty</returns>
        private bool CheckDirty()
        {
            return Array.Exists(Handles, handle => handle.Dirty);
        }'''

TGH_REM_CHECK_NEW = '''        public void RemoveDependency(TextureDependency dependency)
        {
            _dependencies?.Remove(dependency);
        }

        /// <summary>
        /// Check if any of this handle's memory tracking handles are dirty.
        /// </summary>
        /// <returns>True if at least one of the handles is dirty</returns>
        private bool CheckDirty()
        {
            for (int i = 0; i < Handles.Length; i++)
            {
                if (Handles[i].Dirty)
                {
                    return true;
                }
            }

            return false;
        }'''

TGH_HAS_INHERIT_DETACH_OLD = '''        public bool HasDependencyTo(TextureGroup group)
        {
            foreach (TextureDependency dep in Dependencies)
            {
                if (dep.Other.Handle._group == group)
                {
                    return true;
                }
            }

            return false;
        }

        /// <summary>
        /// Inherit modified flags and dependencies from another texture handle.
        /// </summary>
        /// <param name="old">The texture handle to inherit from</param>
        /// <param name="withCopies">Whether the handle should inherit copy dependencies or not</param>
        public void Inherit(TextureGroupHandle old, bool withCopies)
        {
            Modified |= old.Modified;

            if (withCopies)
            {
                foreach (TextureDependency dependency in old.Dependencies.ToArray())
                {
                    CreateCopyDependency(dependency.Other.Handle);

                    if (dependency.Other.Handle.DeferredCopy == old)
                    {
                        dependency.Other.Handle.DeferredCopy = this;
                    }
                }

                DeferredCopy = old.DeferredCopy;
            }
        }

        /// <summary>
        /// Check if this region overlaps with another.
        /// </summary>
        /// <param name="address">Base address</param>
        /// <param name="size">Size of the region</param>
        /// <returns>True if overlapping, false otherwise</returns>
        public bool OverlapsWith(int offset, int size)
        {
            return Offset < offset + size && offset < Offset + Size;
        }

        /// <summary>
        /// Removes reciprocal copy links after this handle is retired.
        /// Pending sync actions and deferred copies keep their existing lifetime.
        /// </summary>
        internal void DetachDependencies()
        {
            foreach (TextureDependency dependency in Dependencies.ToArray())
            {
                dependency.Other.Handle.RemoveDependency(dependency.Other);
            }

            Dependencies.Clear();
        }'''

TGH_HAS_INHERIT_DETACH_NEW = '''        public bool HasDependencyTo(TextureGroup group)
        {
            if (_dependencies != null)
            {
                for (int i = 0; i < _dependencies.Count; i++)
                {
                    if (_dependencies[i].Other.Handle._group == group)
                    {
                        return true;
                    }
                }
            }

            return false;
        }

        /// <summary>
        /// Inherit modified flags and dependencies from another texture handle.
        /// </summary>
        /// <param name="old">The texture handle to inherit from</param>
        /// <param name="withCopies">Whether the handle should inherit copy dependencies or not</param>
        public void Inherit(TextureGroupHandle old, bool withCopies)
        {
            Modified |= old.Modified;

            if (withCopies)
            {
                if (old._dependencies is { Count: > 0 } oldDeps)
                {
                    foreach (TextureDependency dependency in oldDeps.ToArray())
                    {
                        CreateCopyDependency(dependency.Other.Handle);

                        if (dependency.Other.Handle.DeferredCopy == old)
                        {
                            dependency.Other.Handle.DeferredCopy = this;
                        }
                    }
                }

                DeferredCopy = old.DeferredCopy;
            }
        }

        /// <summary>
        /// Check if this region overlaps with another.
        /// </summary>
        /// <param name="address">Base address</param>
        /// <param name="size">Size of the region</param>
        /// <returns>True if overlapping, false otherwise</returns>
        public bool OverlapsWith(int offset, int size)
        {
            return Offset < offset + size && offset < Offset + Size;
        }

        /// <summary>
        /// Removes reciprocal copy links after this handle is retired.
        /// Pending sync actions and deferred copies keep their existing lifetime.
        /// </summary>
        internal void DetachDependencies()
        {
            if (_dependencies is { Count: > 0 } deps)
            {
                foreach (TextureDependency dependency in deps.ToArray())
                {
                    dependency.Other.Handle.RemoveDependency(dependency.Other);
                }

                deps.Clear();
            }
        }'''

# 6. Buffer.cs: raise UnifiedBufferMaxSize from 64 MiB to 256 MiB
BUF_CAP_OLD = '''        private const ulong UnifiedBufferMinSize = 16 * 1024;
        private const ulong UnifiedBufferMaxSize = 64 * 1024 * 1024;'''

BUF_CAP_NEW = '''        private const ulong UnifiedBufferMinSize = 16 * 1024;
        // RewindBox (adapt_inline_region_handles_lazy_texture_group_and_unified_cap): allow unified zero-copy
        // aliasing up to 256 MiB for large streaming vertex/storage buffers (falls back cleanly if import fails).
        private const ulong UnifiedBufferMaxSize = 256 * 1024 * 1024;'''

# 7. BufferHolder.cs: lazy ReaderWriterLockSlim _flushLock
BH_FIELD_OLD = '''        private readonly ReaderWriterLockSlim _flushLock;
        private FenceHolder _flushFence;'''

BH_FIELD_NEW = '''        // RewindBox (adapt_inline_region_handles_lazy_texture_group_and_unified_cap): allocate _flushLock lazily
        // on first GetData() instead of eagerly pinning an undisposed ReaderWriterLockSlim on every BufferHolder.
        private ReaderWriterLockSlim _flushLock;
        private FenceHolder _flushFence;

        private ReaderWriterLockSlim GetFlushLock()
        {
            ReaderWriterLockSlim flushLock = Volatile.Read(ref _flushLock);
            if (flushLock != null)
            {
                return flushLock;
            }

            ReaderWriterLockSlim created = new();
            ReaderWriterLockSlim existing = Interlocked.CompareExchange(ref _flushLock, created, null);
            if (existing != null)
            {
                created.Dispose();
                return existing;
            }

            return created;
        }'''

BH_CTOR1_OLD = '''            _flushLock = new ReaderWriterLockSlim();
            _useMirrors = gd.IsTBDR;
        }

        public BufferHolder(VulkanRenderer gd, Device device, VkBuffer buffer, Auto<MemoryAllocation> allocation, int size, BufferAllocationType type, BufferAllocationType currentType, int offset)
        {
            _gd = gd;
            _device = device;
            _allocation = allocation.GetUnsafe();
            _allocationAuto = allocation;
            _allocationImported = true;
            _waitable = new MultiFenceHolder(size);
            _buffer = new Auto<DisposableBuffer>(new DisposableBuffer(gd.Api, device, buffer), this, _waitable, _allocationAuto);
            _bufferHandle = buffer.Handle;
            Size = size;
            _map = _allocation.HostPointer + offset;

            _baseType = type;
            _activeType = currentType;

            _flushLock = new ReaderWriterLockSlim();
        }

        public BufferHolder(VulkanRenderer gd, Device device, VkBuffer buffer, int size, Auto<MemoryAllocation>[] storageAllocations)
        {
            _gd = gd;
            _device = device;
            _waitable = new MultiFenceHolder(size);
            _buffer = new Auto<DisposableBuffer>(new DisposableBuffer(gd.Api, device, buffer), _waitable, storageAllocations);
            _bufferHandle = buffer.Handle;
            Size = size;

            _baseType = BufferAllocationType.Sparse;
            _activeType = BufferAllocationType.Sparse;

            _flushLock = new ReaderWriterLockSlim();
        }'''

BH_CTOR1_NEW = '''            _useMirrors = gd.IsTBDR;
        }

        public BufferHolder(VulkanRenderer gd, Device device, VkBuffer buffer, Auto<MemoryAllocation> allocation, int size, BufferAllocationType type, BufferAllocationType currentType, int offset)
        {
            _gd = gd;
            _device = device;
            _allocation = allocation.GetUnsafe();
            _allocationAuto = allocation;
            _allocationImported = true;
            _waitable = new MultiFenceHolder(size);
            _buffer = new Auto<DisposableBuffer>(new DisposableBuffer(gd.Api, device, buffer), this, _waitable, _allocationAuto);
            _bufferHandle = buffer.Handle;
            Size = size;
            _map = _allocation.HostPointer + offset;

            _baseType = type;
            _activeType = currentType;
        }

        public BufferHolder(VulkanRenderer gd, Device device, VkBuffer buffer, int size, Auto<MemoryAllocation>[] storageAllocations)
        {
            _gd = gd;
            _device = device;
            _waitable = new MultiFenceHolder(size);
            _buffer = new Auto<DisposableBuffer>(new DisposableBuffer(gd.Api, device, buffer), _waitable, storageAllocations);
            _bufferHandle = buffer.Handle;
            Size = size;

            _baseType = BufferAllocationType.Sparse;
            _activeType = BufferAllocationType.Sparse;
        }'''

BH_GETDATA_OLD = '''        public PinnedSpan<byte> GetData(int offset, int size)
        {
            _flushLock.EnterReadLock();

            WaitForFlushFence();

            Span<byte> result;

            if (_map != nint.Zero)
            {
                result = GetDataStorage(offset, size);

                // Need to be careful here, the buffer can't be unmapped while the data is being used.
                _buffer.IncrementReferenceCount();

                _flushLock.ExitReadLock();

                Action release = Volatile.Read(ref _decrementReferenceCount);
                if (release == null)
                {
                    release = _buffer.DecrementReferenceCount;
                    Volatile.Write(ref _decrementReferenceCount, release);
                }

                return PinnedSpan<byte>.UnsafeFromSpan(result, release);
            }

            BackgroundResource resource = _gd.BackgroundResources.Get();

            PinnedSpan<byte> pinned;

            if (_gd.CommandBufferPool.OwnedByCurrentThread)
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.BufferRead; // RewindBox (adapt_submit_causes)
                _gd.FlushAllCommands();

                pinned = resource.GetFlushBuffer().GetBufferDataPinned(_gd.CommandBufferPool, this, offset, size);
            }
            else
            {
                pinned = resource.GetFlushBuffer().GetBufferDataPinned(resource.GetPool(), this, offset, size);
            }

            _flushLock.ExitReadLock();

            return pinned;
        }'''

BH_GETDATA_NEW = '''        public PinnedSpan<byte> GetData(int offset, int size)
        {
            ReaderWriterLockSlim flushLock = GetFlushLock();
            flushLock.EnterReadLock();

            WaitForFlushFence();

            Span<byte> result;

            if (_map != nint.Zero)
            {
                result = GetDataStorage(offset, size);

                // Need to be careful here, the buffer can't be unmapped while the data is being used.
                _buffer.IncrementReferenceCount();

                flushLock.ExitReadLock();

                Action release = Volatile.Read(ref _decrementReferenceCount);
                if (release == null)
                {
                    release = _buffer.DecrementReferenceCount;
                    Volatile.Write(ref _decrementReferenceCount, release);
                }

                return PinnedSpan<byte>.UnsafeFromSpan(result, release);
            }

            BackgroundResource resource = _gd.BackgroundResources.Get();

            PinnedSpan<byte> pinned;

            if (_gd.CommandBufferPool.OwnedByCurrentThread)
            {
                RenderStageTimer.NextSubmitCause = RenderStageTimer.SubmitCause.BufferRead; // RewindBox (adapt_submit_causes)
                _gd.FlushAllCommands();

                pinned = resource.GetFlushBuffer().GetBufferDataPinned(_gd.CommandBufferPool, this, offset, size);
            }
            else
            {
                pinned = resource.GetFlushBuffer().GetBufferDataPinned(resource.GetPool(), this, offset, size);
            }

            flushLock.ExitReadLock();

            return pinned;
        }'''

BH_DISPOSE_OLD = '''            _flushLock.EnterWriteLock();

            ClearFlushFence();

            _flushLock.ExitWriteLock();'''

BH_DISPOSE_NEW = '''            ReaderWriterLockSlim flushLock = Volatile.Read(ref _flushLock);
            if (flushLock != null)
            {
                flushLock.EnterWriteLock();

                ClearFlushFence();

                flushLock.ExitWriteLock();
            }'''

# 8. ShaderInfoBuilder.cs: reuse ReadOnlyCollection<T>.Empty for empty descriptor/usage sets at shader load
SIB_BUILD_OLD = '''            for (int index = 0; index < totalSets; index++)
            {
                descriptors[index] = new ResourceDescriptorCollection(_resourceDescriptors[index].ToArray().AsReadOnly());
                usages[index] = new ResourceUsageCollection(_resourceUsages[index].ToArray().AsReadOnly());

                foreach (ResourceUsage usage in _resourceUsages[index])
                {
                    hasShaderWrites |= usage.Write;
                }
            }'''

SIB_BUILD_NEW = '''            // RewindBox (adapt_inline_region_handles_lazy_texture_group_and_unified_cap): reuse ReadOnlyCollection.Empty
            // for empty descriptor/usage sets across ~12.6k shaders at launch.
            for (int index = 0; index < totalSets; index++)
            {
                List<ResourceDescriptor> descList = _resourceDescriptors[index];
                List<ResourceUsage> usageList = _resourceUsages[index];

                descriptors[index] = new ResourceDescriptorCollection(descList.Count == 0
                    ? System.Collections.ObjectModel.ReadOnlyCollection<ResourceDescriptor>.Empty
                    : descList.ToArray().AsReadOnly());
                usages[index] = new ResourceUsageCollection(usageList.Count == 0
                    ? System.Collections.ObjectModel.ReadOnlyCollection<ResourceUsage>.Empty
                    : usageList.ToArray().AsReadOnly());

                for (int u = 0; u < usageList.Count; u++)
                {
                    hasShaderWrites |= usageList[u].Write;
                }
            }'''


def apply(source: Path) -> list[Path]:
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        assert actual == expected, f'{rel} digest drift: {actual} != {expected}'

    rh = source / REGION_HANDLE
    once(rh, RH_FIELDS_OLD, RH_FIELDS_NEW)
    once(rh, RH_CTOR1_OLD, RH_CTOR1_NEW)
    once(rh, RH_INIT_OLD, RH_INIT_NEW)
    once(rh, RH_SIGNAL_LOCK_OLD, RH_SIGNAL_LOCK_NEW)
    once(rh, RH_REPROTECT_OLD, RH_REPROTECT_NEW)
    once(rh, RH_REG_ACTION_OLD, RH_REG_ACTION_NEW)
    once(rh, RH_ADD_CHILD_OLD, RH_ADD_CHILD_NEW)
    once(rh, RH_DISPOSE_OLD, RH_DISPOSE_NEW)

    mrh = source / MULTI_REGION_HANDLE
    once(mrh, MRH_CAST_OLD, MRH_CAST_NEW)

    tc = source / TEXTURE_CACHE
    once(tc, TC_LIST_OLD, TC_LIST_NEW)
    once(tc, TC_ANY_OLD, TC_ANY_NEW)

    tg = source / TEXTURE_GROUP
    once(tg, TG_PROP_OLD, TG_PROP_NEW)
    once(tg, TG_FIELD_OLD, TG_FIELD_NEW)
    once(tg, TG_CTOR_OLD, TG_CTOR_NEW)
    once(tg, TG_INIT_OV_OLD, TG_INIT_OV_NEW)
    once(tg, TG_FLUSH_OV_OLD, TG_FLUSH_OV_NEW)
    once(tg, TG_SHOULD_FLUSH_OLD, TG_SHOULD_FLUSH_NEW)
    once(tg, TG_TRACKED_OV_OLD, TG_TRACKED_OV_NEW)
    once(tg, TG_CLEAR_OV_OLD, TG_CLEAR_OV_NEW)
    once(tg, TG_ABSORB_OLD, TG_ABSORB_NEW)
    once(tg, TG_REG_OV_OLD, TG_REG_OV_NEW)
    once(tg, TG_CLEAR_MOD_OV_OLD, TG_CLEAR_MOD_OV_NEW)
    once(tg, TG_FLUSH_ACT_OV_OLD, TG_FLUSH_ACT_OV_NEW)
    once(tg, TG_DISPOSE_OV_OLD, TG_DISPOSE_OV_NEW)

    tgh = source / TEXTURE_GROUP_HANDLE
    once(tgh, TGH_PROPS_OLD, TGH_PROPS_NEW)
    once(tgh, TGH_CTOR_OLD, TGH_CTOR_NEW)
    once(tgh, TGH_DIRTY_OLD, TGH_DIRTY_NEW)
    once(tgh, TGH_RECALC_OLD, TGH_RECALC_NEW)
    once(tgh, TGH_ADD_REM_OV_OLD, TGH_ADD_REM_OV_NEW)
    once(tgh, TGH_SIG_MOD_OLD, TGH_SIG_MOD_NEW)
    once(tgh, TGH_SYNC_DEP_OLD, TGH_SYNC_DEP_NEW)
    once(tgh, TGH_SYNC_ACT_OLD, TGH_SYNC_ACT_NEW)
    once(tgh, TGH_DEFER_OLD, TGH_DEFER_NEW)
    once(tgh, TGH_CREATE_DEP_OLD, TGH_CREATE_DEP_NEW)
    once(tgh, TGH_REM_CHECK_OLD, TGH_REM_CHECK_NEW)
    once(tgh, TGH_HAS_INHERIT_DETACH_OLD, TGH_HAS_INHERIT_DETACH_NEW)

    buf = source / GPU_BUFFER
    once(buf, BUF_CAP_OLD, BUF_CAP_NEW)

    bh = source / BUFFER_HOLDER
    once(bh, BH_FIELD_OLD, BH_FIELD_NEW)
    once(bh, BH_CTOR1_OLD, BH_CTOR1_NEW)
    once(bh, BH_GETDATA_OLD, BH_GETDATA_NEW)
    once(bh, BH_DISPOSE_OLD, BH_DISPOSE_NEW)

    sib = source / SHADER_INFO_BUILDER
    once(sib, SIB_BUILD_OLD, SIB_BUILD_NEW)

    return [source / rel for rel in BASELINE]
