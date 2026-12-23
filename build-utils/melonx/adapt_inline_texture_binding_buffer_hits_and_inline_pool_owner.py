"""Lot 31: Inline Texture._poolOwners (zero List/array allocation for single-pool textures), active-stage bitmasks in TextureBindingsManager, inlined BufferCache hit/range lookups, and inlined TextureView usage hot paths.

Root causes proven by physical iPhone IPA 902 (segment 6: W15 bind=194 ms / bufL=75 ms on 88,445 draws,
SetTextureAndSampler 137,976 calls/5 s, W24 CreateTexture 22,240 calls/5 s, managedInUseBytes 348.5 MiB):

1. Texture.cs (22,240 CreateTexture calls in W24):
   - Previously eagerly allocated List<TexturePoolOwner> _poolOwners plus its 4-element backing array (~160 B)
     for every Texture even though ~99% of textures belong to 0 or 1 TexturePool slot.
   - Fix: store the first TexturePoolOwner inline (_firstPoolOwner + _hasFirstPoolOwner) under a dedicated
     System.Threading.Lock _poolOwnersLock, allocating _extraPoolOwners lazily only when a texture is referenced
     by a second pool slot simultaneously (keeping a single .ChannelMemoryManager check via local helper for
     adapt_remap_sweep_range parity).

2. TextureBindingsManager.cs (W15 bind=194 ms on 88,445 draws):
   - Precompute _activeTextureStagesMask and _activeImageStagesMask in SetBindings(CachedShaderBindings) so
     CommitBindings iterates only active graphics stages via BitOperations.TrailingZeroCount instead of calling
     CommitTextureBindings + CommitImageBindings across all 5 graphics stages (80% empty) on every draw, and
     short-circuit CommitRenderScale when stage 0 has no texture/image bindings.

3. BufferCache.cs (W15 bufL=75 ms on 88,445 draws):
   - Mark BufferHitSet, FindBufferHit, RememberBufferHit, RememberIfContains, and GetBufferRange(MultiRange, ...)
     with [MethodImpl(MethodImplOptions.AggressiveInlining)].

4. TextureView.cs (SetTextureAndSampler 137,976 calls / 5 s):
   - Mark PrepareForUsage, ClearUsage, and GetImageView with [MethodImpl(MethodImplOptions.AggressiveInlining)].

No physical iPhone FPS or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

GPU_TEXTURE = 'src/Ryujinx.Graphics.Gpu/Image/Texture.cs'
TEXTURE_BINDINGS_MGR = 'src/Ryujinx.Graphics.Gpu/Image/TextureBindingsManager.cs'
BUFFER_CACHE = 'src/Ryujinx.Graphics.Gpu/Memory/BufferCache.cs'
TEXTURE_VIEW = 'src/Ryujinx.Graphics.Vulkan/TextureView.cs'

BASELINE = {
    GPU_TEXTURE: '4a90d6fb3869cfe789dbfc49a4479df3746f414b3c3f8eba13c78be413d02336',
    TEXTURE_BINDINGS_MGR: 'cec19fa181e625e30cc651b7da8fec3cd45ed58a697711d32a923c5d76fc0280',
    BUFFER_CACHE: '15a0ac41fc996f2e18b1cf221255c3873b0bffa9f9973874d099e87b3a341446',
    TEXTURE_VIEW: 'd2a32f3e84f4b467e7817ce09ec769bd68e99c831ab263a1970414189a66c0ea',
}

# 1. Texture.cs: inline single-slot TexturePoolOwner storage + lazy overflow List
TEX_FIELD_OLD = '''        private int _referenceCount;
        private List<TexturePoolOwner> _poolOwners;
        private bool _disposed;'''

TEX_FIELD_NEW = '''        private int _referenceCount;
        // RewindBox (adapt_inline_texture_binding_buffer_hits_and_inline_pool_owner): store the common single
        // TexturePoolOwner inline under a Lock and allocate _extraPoolOwners lazily only on multi-slot sharing.
        private readonly System.Threading.Lock _poolOwnersLock = new();
        private TexturePoolOwner _firstPoolOwner;
        private bool _hasFirstPoolOwner;
        private List<TexturePoolOwner> _extraPoolOwners;
        private bool _disposed;'''

TEX_INIT_OLD = '''            _viewStorage = this;

            _poolOwners = [];
        }'''

TEX_INIT_NEW = '''            _viewStorage = this;
        }'''

TEX_INC_OLD = '''            lock (_poolOwners)
            {
                _poolOwners.Add(new TexturePoolOwner { Pool = pool, ID = id, GpuAddress = gpuVa });
            }'''

TEX_INC_NEW = '''            lock (_poolOwnersLock)
            {
                TexturePoolOwner owner = new() { Pool = pool, ID = id, GpuAddress = gpuVa };
                if (!_hasFirstPoolOwner)
                {
                    _firstPoolOwner = owner;
                    _hasFirstPoolOwner = true;
                }
                else
                {
                    (_extraPoolOwners ??= new List<TexturePoolOwner>(2)).Add(owner);
                }
            }'''

TEX_DEC_OLD = '''            lock (_poolOwners)
            {
                int references = 0;
                for (int i = 0; i < _poolOwners.Count; i++)
                {
                    if (_poolOwners[i].Pool == pool && (id == -1 || _poolOwners[i].ID == id))
                    {
                        // Pool.Dispose releases one occupied descriptor slot per call.
                        // Keep other slots, and other pools, paired with their references.
                        _poolOwners.RemoveAt(i);
                        references++;
                        break;
                    }
                }

                if (references == 0)
                {
                    // This reference has already been removed.
                    return _referenceCount <= 0;
                }

                Debug.Assert(references == 1);
            }'''

TEX_DEC_NEW = '''            lock (_poolOwnersLock)
            {
                int references = 0;
                if (_hasFirstPoolOwner && _firstPoolOwner.Pool == pool && (id == -1 || _firstPoolOwner.ID == id))
                {
                    // Pool.Dispose releases one occupied descriptor slot per call.
                    // Keep other slots, and other pools, paired with their references.
                    if (_extraPoolOwners != null && _extraPoolOwners.Count > 0)
                    {
                        int last = _extraPoolOwners.Count - 1;
                        _firstPoolOwner = _extraPoolOwners[last];
                        _extraPoolOwners.RemoveAt(last);
                    }
                    else
                    {
                        _firstPoolOwner = default;
                        _hasFirstPoolOwner = false;
                    }

                    references = 1;
                }
                else if (_extraPoolOwners != null)
                {
                    for (int i = 0; i < _extraPoolOwners.Count; i++)
                    {
                        if (_extraPoolOwners[i].Pool == pool && (id == -1 || _extraPoolOwners[i].ID == id))
                        {
                            _extraPoolOwners.RemoveAt(i);
                            references = 1;
                            break;
                        }
                    }
                }

                if (references == 0)
                {
                    // This reference has already been removed.
                    return _referenceCount <= 0;
                }

                Debug.Assert(references == 1);
            }'''

TEX_REMOVE_OLD = '''            lock (_poolOwners)
            {
                foreach (TexturePoolOwner owner in _poolOwners)
                {
                    owner.Pool.ForceRemove(this, owner.ID, deferred);
                }

                _poolOwners.Clear();
            }'''

TEX_REMOVE_NEW = '''            lock (_poolOwnersLock)
            {
                if (_hasFirstPoolOwner)
                {
                    _firstPoolOwner.Pool.ForceRemove(this, _firstPoolOwner.ID, deferred);
                    _firstPoolOwner = default;
                    _hasFirstPoolOwner = false;
                }

                if (_extraPoolOwners != null)
                {
                    for (int i = 0; i < _extraPoolOwners.Count; i++)
                    {
                        TexturePoolOwner owner = _extraPoolOwners[i];
                        owner.Pool.ForceRemove(this, owner.ID, deferred);
                    }

                    _extraPoolOwners.Clear();
                }
            }'''

TEX_TOUCH_OLD = '''            lock (_poolOwners)
            {
                if (_poolOwners.Count == 0)
                {
                    return true;
                }

                foreach (TexturePoolOwner owner in _poolOwners)
                {
                    if (owner.Pool.ChannelMemoryManager == memoryManager && owner.GpuAddress < end && owner.GpuAddress + textureSize > start)
                    {
                        return true;
                    }
                }
            }'''

TEX_TOUCH_NEW = '''            static bool OwnerTouches(in TexturePoolOwner owner, MemoryManager mm, ulong s, ulong e, ulong texSize)
            {
                return owner.Pool.ChannelMemoryManager == mm && owner.GpuAddress < e && owner.GpuAddress + texSize > s;
            }

            lock (_poolOwnersLock)
            {
                if (!_hasFirstPoolOwner)
                {
                    return true;
                }

                if (OwnerTouches(in _firstPoolOwner, memoryManager, start, end, textureSize))
                {
                    return true;
                }

                if (_extraPoolOwners != null)
                {
                    for (int i = 0; i < _extraPoolOwners.Count; i++)
                    {
                        TexturePoolOwner owner = _extraPoolOwners[i];
                        if (OwnerTouches(in owner, memoryManager, start, end, textureSize))
                        {
                            return true;
                        }
                    }
                }
            }'''

TEX_UPDATE_MAP_OLD = '''            lock (_poolOwners)
            {
                ulong address = 0;

                foreach (TexturePoolOwner owner in _poolOwners)
                {
                    if (address == 0 || address == owner.GpuAddress)
                    {
                        address = owner.GpuAddress;

                        owner.Pool.QueueUpdateMapping(this, owner.ID);
                    }
                    else
                    {
                        // If there is a different GPU VA mapping, prefer the first and delete the others.
                        owner.Pool.ForceRemove(this, owner.ID, true);
                    }
                }

                _poolOwners.Clear();
            }'''

TEX_UPDATE_MAP_NEW = '''            lock (_poolOwnersLock)
            {
                ulong address = 0;

                if (_hasFirstPoolOwner)
                {
                    address = _firstPoolOwner.GpuAddress;
                    _firstPoolOwner.Pool.QueueUpdateMapping(this, _firstPoolOwner.ID);
                    _firstPoolOwner = default;
                    _hasFirstPoolOwner = false;
                }

                if (_extraPoolOwners != null)
                {
                    for (int i = 0; i < _extraPoolOwners.Count; i++)
                    {
                        TexturePoolOwner owner = _extraPoolOwners[i];
                        if (address == 0 || address == owner.GpuAddress)
                        {
                            address = owner.GpuAddress;

                            owner.Pool.QueueUpdateMapping(this, owner.ID);
                        }
                        else
                        {
                            // If there is a different GPU VA mapping, prefer the first and delete the others.
                            owner.Pool.ForceRemove(this, owner.ID, true);
                        }
                    }

                    _extraPoolOwners.Clear();
                }
            }'''

# 2. TextureBindingsManager.cs: active-stage bitmasks + inlined CommitRenderScale stage-0 early exit
TBM_USING_OLD = '''using System;
using System.Runtime.CompilerServices;'''

TBM_USING_NEW = '''using System;
using System.Numerics;
using System.Runtime.CompilerServices;'''

TBM_FIELDS_OLD = '''        private TextureBindingInfo[][] _textureBindings;
        private TextureBindingInfo[][] _imageBindings;'''

TBM_FIELDS_NEW = '''        private TextureBindingInfo[][] _textureBindings;
        private TextureBindingInfo[][] _imageBindings;
        // RewindBox (adapt_inline_texture_binding_buffer_hits_and_inline_pool_owner): bitmasks of stages with
        // non-empty texture or image bindings so CommitBindings skips empty graphics stages on every draw.
        private int _activeTextureStagesMask;
        private int _activeImageStagesMask;'''

TBM_SET_OLD = '''        public void SetBindings(CachedShaderBindings bindings)
        {
            _textureBindings = bindings.TextureBindings;
            _imageBindings = bindings.ImageBindings;

            _textureCounts = bindings.TextureCounts;

            SetMaxBindings(bindings.MaxTextureBinding, bindings.MaxImageBinding);
        }'''

TBM_SET_NEW = '''        public void SetBindings(CachedShaderBindings bindings)
        {
            TextureBindingInfo[][] texBindings = bindings.TextureBindings;
            TextureBindingInfo[][] imgBindings = bindings.ImageBindings;

            _textureBindings = texBindings;
            _imageBindings = imgBindings;

            int texMask = 0;
            for (int i = 0; i < texBindings.Length; i++)
            {
                if (texBindings[i].Length != 0)
                {
                    texMask |= 1 << i;
                }
            }

            int imgMask = 0;
            for (int i = 0; i < imgBindings.Length; i++)
            {
                if (imgBindings[i].Length != 0)
                {
                    imgMask |= 1 << i;
                }
            }

            _activeTextureStagesMask = texMask;
            _activeImageStagesMask = imgMask;

            _textureCounts = bindings.TextureCounts;

            SetMaxBindings(bindings.MaxTextureBinding, bindings.MaxImageBinding);
        }'''

TBM_SCALE_OLD = '''        private void CommitRenderScale()
        {
            // Stage 0 total: Compute or Vertex.
            int total = _textureBindings[0].Length + _imageBindings[0].Length;'''

TBM_SCALE_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void CommitRenderScale()
        {
            if (((_activeTextureStagesMask | _activeImageStagesMask) & 1) == 0)
            {
                return;
            }

            // Stage 0 total: Compute or Vertex.
            int total = _textureBindings[0].Length + _imageBindings[0].Length;'''

TBM_COMMIT_OLD = '''            if (_isCompute)
            {
                specStateMatches &= CommitTextureBindings(texturePool, samplerPool, ShaderStage.Compute, 0, poolModified, specState);
                specStateMatches &= CommitImageBindings(texturePool, ShaderStage.Compute, 0, poolModified, specState);
            }
            else
            {
                for (ShaderStage stage = ShaderStage.Vertex; stage <= ShaderStage.Fragment; stage++)
                {
                    int stageIndex = (int)stage - 1;

                    specStateMatches &= CommitTextureBindings(texturePool, samplerPool, stage, stageIndex, poolModified, specState);
                    specStateMatches &= CommitImageBindings(texturePool, stage, stageIndex, poolModified, specState);
                }
            }'''

TBM_COMMIT_NEW = '''            if (_isCompute)
            {
                if ((_activeTextureStagesMask & 1) != 0)
                {
                    specStateMatches &= CommitTextureBindings(texturePool, samplerPool, ShaderStage.Compute, 0, poolModified, specState);
                }

                if ((_activeImageStagesMask & 1) != 0)
                {
                    specStateMatches &= CommitImageBindings(texturePool, ShaderStage.Compute, 0, poolModified, specState);
                }
            }
            else
            {
                int activeMask = _activeTextureStagesMask | _activeImageStagesMask;
                while (activeMask != 0)
                {
                    int stageIndex = BitOperations.TrailingZeroCount(activeMask);
                    int bit = 1 << stageIndex;
                    activeMask &= ~bit;
                    ShaderStage stage = (ShaderStage)(stageIndex + 1);

                    if ((_activeTextureStagesMask & bit) != 0)
                    {
                        specStateMatches &= CommitTextureBindings(texturePool, samplerPool, stage, stageIndex, poolModified, specState);
                    }

                    if ((_activeImageStagesMask & bit) != 0)
                    {
                        specStateMatches &= CommitImageBindings(texturePool, stage, stageIndex, poolModified, specState);
                    }
                }
            }'''

# 3. BufferCache.cs: AggressiveInlining on hot buffer hit cache and GetBufferRange fast path
BC_HIT_OLD = '''        private static int BufferHitSet(ulong address)
        {
            ulong page = address >> 12;

            return (int)((page ^ (page >> 8)) & (BufferHitSets - 1)) * 2;
        }

        private Buffer FindBufferHit(ulong address, ulong size)'''

BC_HIT_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private static int BufferHitSet(ulong address)
        {
            ulong page = address >> 12;

            return (int)((page ^ (page >> 8)) & (BufferHitSets - 1)) * 2;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private Buffer FindBufferHit(ulong address, ulong size)'''

BC_REMEMBER_OLD = '''        private void RememberBufferHit(ulong address, Buffer buffer)'''

BC_REMEMBER_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private void RememberBufferHit(ulong address, Buffer buffer)'''

BC_REMEMBER_IF_OLD = '''        private Buffer RememberIfContains(ulong address, ulong size, Buffer buffer)'''

BC_REMEMBER_IF_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private Buffer RememberIfContains(ulong address, ulong size, Buffer buffer)'''

BC_GET_RANGE_OLD = '''        public BufferRange GetBufferRange(MultiRange range, BufferStage stage, bool write = false)'''

BC_GET_RANGE_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public BufferRange GetBufferRange(MultiRange range, BufferStage stage, bool write = false)'''

# 4. TextureView.cs: AggressiveInlining on PrepareForUsage, ClearUsage, GetImageView
TV_USING_OLD = '''using System.Linq;
using System.Threading;'''

TV_USING_NEW = '''using System.Linq;
using System.Runtime.CompilerServices;
using System.Threading;'''

TV_GET_VIEW_OLD = '''        public Auto<DisposableImageView> GetImageView()
        {
            return _imageView;
        }'''

TV_GET_VIEW_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public Auto<DisposableImageView> GetImageView()
        {
            return _imageView;
        }'''

TV_PREPARE_OLD = '''        public void PrepareForUsage(CommandBufferScoped cbs, PipelineStageFlags flags, List<TextureView> feedbackLoopHazards)
        {
            Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, flags);

            if (feedbackLoopHazards != null && Storage.IsBound(this))
            {
                feedbackLoopHazards.Add(this);
                _hazardUses++;
            }
        }

        public void ClearUsage(List<TextureView> feedbackLoopHazards)'''

TV_PREPARE_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void PrepareForUsage(CommandBufferScoped cbs, PipelineStageFlags flags, List<TextureView> feedbackLoopHazards)
        {
            Storage.QueueWriteToReadBarrier(cbs, AccessFlags.ShaderReadBit, flags);

            if (feedbackLoopHazards != null && Storage.IsBound(this))
            {
                feedbackLoopHazards.Add(this);
                _hazardUses++;
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void ClearUsage(List<TextureView> feedbackLoopHazards)'''


def apply(source: Path) -> list[Path]:
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        assert actual == expected, f'{rel} digest drift: {actual} != {expected}'

    tex = source / GPU_TEXTURE
    once(tex, TEX_FIELD_OLD, TEX_FIELD_NEW)
    once(tex, TEX_INIT_OLD, TEX_INIT_NEW)
    once(tex, TEX_INC_OLD, TEX_INC_NEW)
    once(tex, TEX_DEC_OLD, TEX_DEC_NEW)
    once(tex, TEX_REMOVE_OLD, TEX_REMOVE_NEW)
    once(tex, TEX_TOUCH_OLD, TEX_TOUCH_NEW)
    once(tex, TEX_UPDATE_MAP_OLD, TEX_UPDATE_MAP_NEW)

    tbm = source / TEXTURE_BINDINGS_MGR
    once(tbm, TBM_USING_OLD, TBM_USING_NEW)
    once(tbm, TBM_FIELDS_OLD, TBM_FIELDS_NEW)
    once(tbm, TBM_SET_OLD, TBM_SET_NEW)
    once(tbm, TBM_SCALE_OLD, TBM_SCALE_NEW)
    once(tbm, TBM_COMMIT_OLD, TBM_COMMIT_NEW)

    bc = source / BUFFER_CACHE
    once(bc, BC_HIT_OLD, BC_HIT_NEW)
    once(bc, BC_REMEMBER_OLD, BC_REMEMBER_NEW)
    once(bc, BC_REMEMBER_IF_OLD, BC_REMEMBER_IF_NEW)
    once(bc, BC_GET_RANGE_OLD, BC_GET_RANGE_NEW)

    tv = source / TEXTURE_VIEW
    once(tv, TV_USING_OLD, TV_USING_NEW)
    once(tv, TV_GET_VIEW_OLD, TV_GET_VIEW_NEW)
    once(tv, TV_PREPARE_OLD, TV_PREPARE_NEW)

    return [source / rel for rel in BASELINE]
