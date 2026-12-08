"""Lot 29: Lazy secondary Vulkan TextureViews, 1.5 MiB compressed iOS image placement pooling, BufferHolder/MultiFenceHolder/BufferUsageBitmap hot-path optimizations, 64 KiB shader cache I/O, and O(N log N) ParallelDiskCacheLoader list.

Root causes proven by physical iPhone IPA 902 (segment 6, Hogwarts Legacy 0100f7e00c70e000, pid 4915) and user report
on SSBU launch speed & unified memory RAM pressure:

1. TextureView.cs (CreateTexture 22,240 = 97.7 ms in W24, TextureRelease 1,720 = 6.8 ms, and native MoltenVK RAM):
   - Every TextureView constructor eagerly created 2 to 3 VkImageView / MoltenVK MTLTextureView objects
     (_imageView, _imageViewDraw, _imageViewIdentity, plus _imageView2dArray for 3D textures) even though ~95% of
     game textures (sampled-only BCn/ASTC/RGBA) never bind as framebuffer attachments or storage images.
   - Fix: create _imageViewDraw, _imageViewIdentity, and _imageView2dArray lazily on first GetImageViewForAttachment()
     / GetIdentityImageView() call (with Valid/Storage guard and null-safe Dispose()), cutting eager vkCreateImageView
     calls, MoltenVK native MTLTextureView memory, and Auto<DisposableImageView> managed objects roughly in half for
     sampled-only textures while preserving exact ReferenceEquals identity and swapchain sharing.

2. TextureStorage.cs (Vulkan device memory 99 dedicated image blocks = 191 MiB in segment 6):
   - On iOS, compressed read-only textures (BC1..BC7 / ASTC, never render targets) capped placement heap pooling at
     1 MiB (1024 KiB), leaving 1024x1024 mipmapped BC3/BC7/ASTC textures (~1.33 MiB) as dedicated per-texture
     allocations.
   - Fix: extend compressed non-attachment iOS placement cap to 1.5 MiB (1536 KiB) so 1024x1024 mipmapped textures
     pack 3 per 4 MiB shared MTLHeap instead of dedicated allocations.

3. BufferHolder.cs (BufferSetData 30,327 calls = 63.4 ms in 5 s, plus per-buffer delegate allocations):
   - SignalWrite called _cachedConvertedBuffers.ClearRange on every SetData / write GetBuffer even though 99.9% of
     buffers never hold converted copies. Track _hasConvertedBuffers and inline an O(1) early return.
   - Defer _decrementReferenceCount delegate creation to first GetData() (Volatile read/write), eliminating an Action
     closure allocation on every BufferHolder creation (including unified and transient upload buffers).

4. MultiFenceHolder.cs & BufferUsageBitmap.cs (called millions of times per 5 s in Auto<T>.Get and BufferHolder.SetData):
   - Inline hot AddBufferUse / IsBufferRangeInUse / HasFence / HasAnyFence / ToUnit / Add / OverlapsWith methods.
   - Combine read+write tracking into BufferUsageBitmap.AddReadWrite when write == true (single bounds clamp, shift,
     and cbBase multiply), and short-circuit single-unit (start == end) BitMap.Set / BitMap.IsSet directly.

5. DiskCacheCommon.cs & ParallelDiskCacheLoader.cs (SSBU ~12.6k shaders launch speed & boot allocations):
   - DiskCacheCommon.OpenFile: use 64 KiB FileStream buffer + FileOptions.SequentialScan for read-only shader cache
     streams (instead of 4 KiB default), cutting read() syscalls up to 16x across shared/guest/host TOC & data files
     with zero disk format change and zero impact on adapt_shader_cache_parallel_read invariants.
   - ParallelDiskCacheLoader: replace SortedList<int, (CachedShaderProgram, byte[])> (O(N^2) Array.Copy + GC write
     barriers on out-of-order async translation rebuilds of ~12.6k SSBU shaders) with a pre-sized List sorted once
     in O(N log N) only when _needsHostRegen is true, pre-size _loadedGraphics / _programList / _releasedHostCode
     to programCount, and eagerly clear _programList / _releasedHostCode on normal warm boots (!needsHostRegen).

No physical iPhone FPS, launch-time, or RAM gain claimed until measured on device. Fail closed on drift.
"""
from __future__ import annotations

import hashlib
from pathlib import Path

from adapt_session import once

TEXTURE_VIEW = 'src/Ryujinx.Graphics.Vulkan/TextureView.cs'
TEXTURE_STORAGE = 'src/Ryujinx.Graphics.Vulkan/TextureStorage.cs'
BUFFER_HOLDER = 'src/Ryujinx.Graphics.Vulkan/BufferHolder.cs'
MULTI_FENCE_HOLDER = 'src/Ryujinx.Graphics.Vulkan/MultiFenceHolder.cs'
BUFFER_USAGE_BITMAP = 'src/Ryujinx.Graphics.Vulkan/BufferUsageBitmap.cs'
DISK_CACHE_COMMON = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/DiskCacheCommon.cs'
PARALLEL_DISK_CACHE_LOADER = 'src/Ryujinx.Graphics.Gpu/Shader/DiskCache/ParallelDiskCacheLoader.cs'

NEW_UPSTREAM_GPU = (
    DISK_CACHE_COMMON,
)

BASELINE = {
    TEXTURE_VIEW: '177e6587e2c196e651604906a24cf5e821b438289a4796ab6fc88c873e1251f4',
    TEXTURE_STORAGE: '466ef8c16f525d23a4e7b6d20ab0efaf043d9b0abe04e69b6a8753f2a21e310e',
    BUFFER_HOLDER: 'b23488216b39bb5684f4b2505fbe4d9bb98360728153585659fbc56e0ebd8131',
    MULTI_FENCE_HOLDER: '008adf0641373bcf997a234772ea3eb1d65e0e17180617bcadbdf409d9efd8fe',
    BUFFER_USAGE_BITMAP: 'f32c8b9eca24744450d0fa93f57fd28de24b82d8a8f99d6d27fd84de7ed36c31',
    DISK_CACHE_COMMON: 'a943c594f6ca5ad3468fa420db2bde5a4efe1c6e1653711eb916daab80368a70',
    PARALLEL_DISK_CACHE_LOADER: 'b2c4766616b508de6cd2a8758950bee5e07f054e1f41ac44af88081350a47895',
}

# 1. TextureView.cs: lazy secondary image views (_imageViewDraw, _imageViewIdentity, _imageView2dArray)
TV_FIELDS_OLD = '''        private readonly Auto<DisposableImageView> _imageView;
        private readonly Auto<DisposableImageView> _imageViewDraw;
        private readonly Auto<DisposableImageView> _imageViewIdentity;
        private readonly Auto<DisposableImageView> _imageView2dArray;'''

TV_FIELDS_NEW = '''        private readonly Auto<DisposableImageView> _imageView;
        // RewindBox (adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io): create attachment/identity/3D
        // secondary views lazily on first use so sampled-only textures avoid duplicate vkCreateImageView / MTLTextureView.
        private Auto<DisposableImageView> _imageViewDraw;
        private Auto<DisposableImageView> _imageViewIdentity;
        private Auto<DisposableImageView> _imageView2dArray;
        private readonly ImageUsageFlags _viewUsage;
        private readonly ImageViewType _viewType;
        private bool _triedImageView2dArray;'''

TV_CTOR_OLD = '''            ImageAspectFlags aspectFlags = info.Format.ConvertAspectFlags(info.DepthStencilMode);
            ImageAspectFlags aspectFlagsDepth = info.Format.ConvertAspectFlags();

            ImageSubresourceRange subresourceRange = new(aspectFlags, (uint)firstLevel, levels, (uint)firstLayer, layers);
            ImageSubresourceRange subresourceRangeDepth = new(aspectFlagsDepth, (uint)firstLevel, levels, (uint)firstLayer, layers);

            unsafe Auto<DisposableImageView> CreateImageView(ComponentMapping cm, ImageSubresourceRange sr, ImageViewType viewType, ImageUsageFlags usageFlags)
            {
                ImageViewUsageCreateInfo imageViewUsage = new()
                {
                    SType = StructureType.ImageViewUsageCreateInfo,
                    Usage = usageFlags,
                };

                ImageViewCreateInfo imageCreateInfo = new()
                {
                    SType = StructureType.ImageViewCreateInfo,
                    Image = storage.GetImageForViewCreation(),
                    ViewType = viewType,
                    Format = format,
                    Components = cm,
                    SubresourceRange = sr,
                    PNext = &imageViewUsage,
                };

                gd.Api.CreateImageView(device, in imageCreateInfo, null, out ImageView imageView).ThrowOnError();
                return new Auto<DisposableImageView>(new DisposableImageView(gd.Api, device, imageView), null, storage.GetImage());
            }

            ImageUsageFlags shaderUsage = ImageUsageFlags.SampledBit;

            if (info.Format.IsImageCompatible && (_gd.Capabilities.SupportsShaderStorageImageMultisample || !info.Target.IsMultisample))
            {
                shaderUsage |= ImageUsageFlags.StorageBit;
            }

            _imageView = CreateImageView(componentMapping, subresourceRange, type, shaderUsage);

            // Framebuffer attachments and storage images requires a identity component mapping.
            ComponentMapping identityComponentMapping = new(
                ComponentSwizzle.R,
                ComponentSwizzle.G,
                ComponentSwizzle.B,
                ComponentSwizzle.A);

            _imageViewDraw = CreateImageView(identityComponentMapping, subresourceRangeDepth, type, usage);
            _imageViewIdentity = aspectFlagsDepth == aspectFlags ? _imageViewDraw : CreateImageView(identityComponentMapping, subresourceRange, type, usage);

            // Framebuffer attachments also require 3D textures to be bound as 2D array.
            if (info.Target == Target.Texture3D)
            {
                if (gd.Capabilities.PortabilitySubset.HasFlag(PortabilitySubsetFlags.No3DImageView))
                {
                    if (levels == 1 && (info.Format.IsRtColorCompatible || info.Format.IsDepthOrStencil))
                    {
                        subresourceRange = new ImageSubresourceRange(aspectFlags, (uint)firstLevel, levels, (uint)firstLayer, 1);

                        _imageView2dArray = CreateImageView(identityComponentMapping, subresourceRange, ImageViewType.Type2D, ImageUsageFlags.ColorAttachmentBit);
                    }
                }
                else
                {
                    subresourceRange = new ImageSubresourceRange(aspectFlags, (uint)firstLevel, 1, (uint)firstLayer, (uint)info.Depth);

                    _imageView2dArray = CreateImageView(identityComponentMapping, subresourceRange, ImageViewType.Type2DArray, usage);
                }
            }

            _isValid = 1;'''

TV_CTOR_NEW = '''            _viewUsage = usage;
            _viewType = type;

            ImageAspectFlags aspectFlags = info.Format.ConvertAspectFlags(info.DepthStencilMode);
            ImageSubresourceRange subresourceRange = new(aspectFlags, (uint)firstLevel, levels, (uint)firstLayer, layers);

            ImageUsageFlags shaderUsage = ImageUsageFlags.SampledBit;

            if (info.Format.IsImageCompatible && (_gd.Capabilities.SupportsShaderStorageImageMultisample || !info.Target.IsMultisample))
            {
                shaderUsage |= ImageUsageFlags.StorageBit;
            }

            _imageView = CreateImageView(componentMapping, subresourceRange, type, shaderUsage);

            _isValid = 1;'''

TV_GETTERS_OLD = '''        public Auto<DisposableImageView> GetIdentityImageView()
        {
            return _imageViewIdentity;
        }

        public Auto<DisposableImageView> GetImageViewForAttachment()
        {
            return _imageView2dArray ?? _imageViewDraw;
        }'''

TV_GETTERS_NEW = '''        private unsafe Auto<DisposableImageView> CreateImageView(
            ComponentMapping cm,
            ImageSubresourceRange sr,
            ImageViewType viewType,
            ImageUsageFlags usageFlags)
        {
            ImageViewUsageCreateInfo imageViewUsage = new()
            {
                SType = StructureType.ImageViewUsageCreateInfo,
                Usage = usageFlags,
            };

            ImageViewCreateInfo imageCreateInfo = new()
            {
                SType = StructureType.ImageViewCreateInfo,
                Image = Storage.GetImageForViewCreation(),
                ViewType = viewType,
                Format = VkFormat,
                Components = cm,
                SubresourceRange = sr,
                PNext = &imageViewUsage,
            };

            _gd.Api.CreateImageView(_device, in imageCreateInfo, null, out ImageView imageView).ThrowOnError();
            return new Auto<DisposableImageView>(new DisposableImageView(_gd.Api, _device, imageView), null, Storage.GetImage());
        }

        private Auto<DisposableImageView> EnsureImageViewDraw()
        {
            if (_imageViewDraw != null)
            {
                return _imageViewDraw;
            }

            if (!Valid || Storage == null)
            {
                return _imageView;
            }

            ComponentMapping identityComponentMapping = new(
                ComponentSwizzle.R,
                ComponentSwizzle.G,
                ComponentSwizzle.B,
                ComponentSwizzle.A);

            ImageAspectFlags aspectFlagsDepth = _info.Format.ConvertAspectFlags();
            ImageSubresourceRange subresourceRangeDepth = new(
                aspectFlagsDepth,
                (uint)FirstLevel,
                (uint)_info.Levels,
                (uint)FirstLayer,
                (uint)_info.GetLayers());

            _imageViewDraw = CreateImageView(identityComponentMapping, subresourceRangeDepth, _viewType, _viewUsage);

            if (aspectFlagsDepth == _info.Format.ConvertAspectFlags(_info.DepthStencilMode))
            {
                _imageViewIdentity = _imageViewDraw;
            }

            return _imageViewDraw;
        }

        public Auto<DisposableImageView> GetIdentityImageView()
        {
            if (_imageViewIdentity != null)
            {
                return _imageViewIdentity;
            }

            if (!Valid || Storage == null)
            {
                return _imageView;
            }

            ImageAspectFlags aspectFlags = _info.Format.ConvertAspectFlags(_info.DepthStencilMode);
            ImageAspectFlags aspectFlagsDepth = _info.Format.ConvertAspectFlags();

            if (aspectFlagsDepth == aspectFlags)
            {
                return EnsureImageViewDraw();
            }

            ComponentMapping identityComponentMapping = new(
                ComponentSwizzle.R,
                ComponentSwizzle.G,
                ComponentSwizzle.B,
                ComponentSwizzle.A);

            ImageSubresourceRange subresourceRange = new(
                aspectFlags,
                (uint)FirstLevel,
                (uint)_info.Levels,
                (uint)FirstLayer,
                (uint)_info.GetLayers());

            _imageViewIdentity = CreateImageView(identityComponentMapping, subresourceRange, _viewType, _viewUsage);
            return _imageViewIdentity;
        }

        public Auto<DisposableImageView> GetImageViewForAttachment()
        {
            if (_info.Target == Target.Texture3D)
            {
                if (_imageView2dArray != null)
                {
                    return _imageView2dArray;
                }

                if (!_triedImageView2dArray && Valid && Storage != null)
                {
                    _triedImageView2dArray = true;
                    ImageAspectFlags aspectFlags = _info.Format.ConvertAspectFlags(_info.DepthStencilMode);
                    ComponentMapping identityComponentMapping = new(
                        ComponentSwizzle.R,
                        ComponentSwizzle.G,
                        ComponentSwizzle.B,
                        ComponentSwizzle.A);

                    if (_gd.Capabilities.PortabilitySubset.HasFlag(PortabilitySubsetFlags.No3DImageView))
                    {
                        if (_info.Levels == 1 && (_info.Format.IsRtColorCompatible || _info.Format.IsDepthOrStencil))
                        {
                            ImageSubresourceRange subresourceRange = new(aspectFlags, (uint)FirstLevel, (uint)_info.Levels, (uint)FirstLayer, 1);
                            _imageView2dArray = CreateImageView(identityComponentMapping, subresourceRange, ImageViewType.Type2D, ImageUsageFlags.ColorAttachmentBit);
                        }
                    }
                    else
                    {
                        ImageSubresourceRange subresourceRange = new(aspectFlags, (uint)FirstLevel, 1, (uint)FirstLayer, (uint)_info.Depth);
                        _imageView2dArray = CreateImageView(identityComponentMapping, subresourceRange, ImageViewType.Type2DArray, _viewUsage);
                    }
                }

                if (_imageView2dArray != null)
                {
                    return _imageView2dArray;
                }
            }

            return EnsureImageViewDraw();
        }'''

TV_DISPOSE_OLD = '''                    _imageView.Dispose();
                    _imageView2dArray?.Dispose();

                    if (_imageViewIdentity != _imageView)
                    {
                        _imageViewIdentity.Dispose();
                    }

                    if (_imageViewDraw != _imageViewIdentity)
                    {
                        _imageViewDraw.Dispose();
                    }'''

TV_DISPOSE_NEW = '''                    _imageView.Dispose();
                    _imageView2dArray?.Dispose();

                    if (_imageViewIdentity != null && _imageViewIdentity != _imageView)
                    {
                        _imageViewIdentity.Dispose();
                    }

                    if (_imageViewDraw != null && _imageViewDraw != _imageViewIdentity && _imageViewDraw != _imageView)
                    {
                        _imageViewDraw.Dispose();
                    }'''

# 2. TextureStorage.cs: extend compressed iOS placement heap cap to 1.5 MiB (1024x1024 mipmapped BCn/ASTC = 1.33 MiB)
TS_POOL_OLD = '''                // RewindBox (adapt_unified_memory_zero_copy): extend iOS placement heap pooling up to 1 MiB
                // compressed (4 MiB heaps) and 256 KiB uncompressed non-attachment textures (2 MiB heaps).
                bool poolSmallImage = false;
                bool isCompressed = info.BlockWidth > 1;
                ulong maxPoolImageSize = isCompressed ? 1024UL * 1024 : 256UL * 1024;'''

TS_POOL_NEW = '''                // RewindBox (adapt_unified_memory_zero_copy + adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io):
                // extend iOS placement heap pooling up to 1.5 MiB compressed (3x 1024x1024 mipmapped BCn/ASTC per 4 MiB
                // MTLHeap) and 256 KiB uncompressed non-attachment textures (2 MiB heaps).
                bool poolSmallImage = false;
                bool isCompressed = info.BlockWidth > 1;
                ulong maxPoolImageSize = isCompressed ? 1536UL * 1024 : 256UL * 1024;'''

# 3. BufferHolder.cs: _hasConvertedBuffers O(1) guard on SignalWrite + lazy _decrementReferenceCount delegate
BH_FIELDS_OLD = '''        private CacheByRange<BufferHolder> _cachedConvertedBuffers;'''

BH_FIELDS_NEW = '''        private CacheByRange<BufferHolder> _cachedConvertedBuffers;
        // RewindBox (adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io): skip CacheByRange lookup on
        // SignalWrite (30k+/5s SetData) for the 99.9% of buffers with no converted copies.
        private bool _hasConvertedBuffers;'''

BH_CTOR1_OLD = '''            _flushLock = new ReaderWriterLockSlim();
            _useMirrors = gd.IsTBDR;
            
            _decrementReferenceCount = _buffer.DecrementReferenceCount;'''

BH_CTOR1_NEW = '''            _flushLock = new ReaderWriterLockSlim();
            _useMirrors = gd.IsTBDR;'''

BH_CTOR2_OLD = '''            _flushLock = new ReaderWriterLockSlim();
            _decrementReferenceCount = _buffer.DecrementReferenceCount;
        }

        public BufferHolder(VulkanRenderer gd, Device device, VkBuffer buffer, int size, Auto<MemoryAllocation>[] storageAllocations)'''

BH_CTOR2_NEW = '''            _flushLock = new ReaderWriterLockSlim();
        }

        public BufferHolder(VulkanRenderer gd, Device device, VkBuffer buffer, int size, Auto<MemoryAllocation>[] storageAllocations)'''

BH_SIGNAL_OLD = '''        public void SignalWrite(int offset, int size)
        {
            if (offset == 0 && size == Size)
            {
                _cachedConvertedBuffers.Clear();
            }
            else
            {
                _cachedConvertedBuffers.ClearRange(offset, size);
            }
        }'''

BH_SIGNAL_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void SignalWrite(int offset, int size)
        {
            if (!_hasConvertedBuffers)
            {
                return;
            }

            if (offset == 0 && size == Size)
            {
                _cachedConvertedBuffers.Clear();
                _hasConvertedBuffers = false;
            }
            else
            {
                _cachedConvertedBuffers.ClearRange(offset, size);
            }
        }'''

BH_GETDATA_OLD = '''                return PinnedSpan<byte>.UnsafeFromSpan(result, _decrementReferenceCount);'''

BH_GETDATA_NEW = '''                Action release = Volatile.Read(ref _decrementReferenceCount);
                if (release == null)
                {
                    release = _buffer.DecrementReferenceCount;
                    Volatile.Write(ref _decrementReferenceCount, release);
                }

                return PinnedSpan<byte>.UnsafeFromSpan(result, release);'''

BH_ADD1_OLD = '''                _cachedConvertedBuffers.Add(offset, size, key, holder);
            }

            return holder.GetBuffer();
        }

        public Auto<DisposableBuffer> GetAlignedVertexBuffer'''

BH_ADD1_NEW = '''                _cachedConvertedBuffers.Add(offset, size, key, holder);
                _hasConvertedBuffers = true;
            }

            return holder.GetBuffer();
        }

        public Auto<DisposableBuffer> GetAlignedVertexBuffer'''

BH_ADD2_OLD = '''                _cachedConvertedBuffers.Add(offset, size, key, holder);
            }

            return holder.GetBuffer();
        }

        public Auto<DisposableBuffer> GetBufferTopologyConversion'''

BH_ADD2_NEW = '''                _cachedConvertedBuffers.Add(offset, size, key, holder);
                _hasConvertedBuffers = true;
            }

            return holder.GetBuffer();
        }

        public Auto<DisposableBuffer> GetBufferTopologyConversion'''

BH_ADD3_OLD = '''                _cachedConvertedBuffers.Add(offset, size, key, holder);
            }

            return holder.GetBuffer();
        }

        public bool TryGetCachedConvertedBuffer'''

BH_ADD3_NEW = '''                _cachedConvertedBuffers.Add(offset, size, key, holder);
                _hasConvertedBuffers = true;
            }

            return holder.GetBuffer();
        }

        public bool TryGetCachedConvertedBuffer'''

BH_ADD4_OLD = '''        public void AddCachedConvertedBuffer(int offset, int size, ICacheKey key, BufferHolder holder)
        {
            _cachedConvertedBuffers.Add(offset, size, key, holder);
        }

        public void AddCachedConvertedBufferDependency(int offset, int size, ICacheKey key, Dependency dependency)
        {
            _cachedConvertedBuffers.AddDependency(offset, size, key, dependency);
        }'''

BH_ADD4_NEW = '''        public void AddCachedConvertedBuffer(int offset, int size, ICacheKey key, BufferHolder holder)
        {
            _cachedConvertedBuffers.Add(offset, size, key, holder);
            _hasConvertedBuffers = true;
        }

        public void AddCachedConvertedBufferDependency(int offset, int size, ICacheKey key, Dependency dependency)
        {
            _cachedConvertedBuffers.AddDependency(offset, size, key, dependency);
            _hasConvertedBuffers = true;
        }'''

BH_DISPOSE_OLD = '''            _cachedConvertedBuffers.Dispose();'''

BH_DISPOSE_NEW = '''            _cachedConvertedBuffers.Dispose();
            _hasConvertedBuffers = false;'''

# 4. MultiFenceHolder.cs & BufferUsageBitmap.cs: inline hot buffer-use tracking and combine read+write Add
MFH_METHODS_OLD = '''        public void AddBufferUse(int cbIndex, int offset, int size, bool write)
        {
            _bufferUsageBitmap.Add(cbIndex, offset, size, false);

            if (write)
            {
                _bufferUsageBitmap.Add(cbIndex, offset, size, true);
            }
        }

        /// <summary>
        /// Removes all buffer usage information for a given command buffer.
        /// </summary>
        /// <param name="cbIndex">Index of the command buffer where the buffer is used</param>
        public void RemoveBufferUses(int cbIndex)
        {
            _bufferUsageBitmap?.Clear(cbIndex);
        }

        /// <summary>
        /// Checks if a given range of a buffer is being used by a command buffer still being processed by the GPU.
        /// </summary>
        /// <param name="cbIndex">Index of the command buffer where the buffer is used</param>
        /// <param name="offset">Offset of the buffer being used</param>
        /// <param name="size">Size of the buffer region being used, in bytes</param>
        /// <returns>True if in use, false otherwise</returns>
        public bool IsBufferRangeInUse(int cbIndex, int offset, int size)
        {
            return _bufferUsageBitmap.OverlapsWith(cbIndex, offset, size);
        }

        /// <summary>
        /// Checks if a given range of a buffer is being used by any command buffer still being processed by the GPU.
        /// </summary>
        /// <param name="offset">Offset of the buffer being used</param>
        /// <param name="size">Size of the buffer region being used, in bytes</param>
        /// <param name="write">True if only write usages should count</param>
        /// <returns>True if in use, false otherwise</returns>
        public bool IsBufferRangeInUse(int offset, int size, bool write)
        {
            return _bufferUsageBitmap.OverlapsWith(offset, size, write);
        }'''

MFH_METHODS_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void AddBufferUse(int cbIndex, int offset, int size, bool write)
        {
            if (write)
            {
                _bufferUsageBitmap.AddReadWrite(cbIndex, offset, size);
            }
            else
            {
                _bufferUsageBitmap.Add(cbIndex, offset, size, false);
            }
        }

        /// <summary>
        /// Removes all buffer usage information for a given command buffer.
        /// </summary>
        /// <param name="cbIndex">Index of the command buffer where the buffer is used</param>
        public void RemoveBufferUses(int cbIndex)
        {
            _bufferUsageBitmap?.Clear(cbIndex);
        }

        /// <summary>
        /// Checks if a given range of a buffer is being used by a command buffer still being processed by the GPU.
        /// </summary>
        /// <param name="cbIndex">Index of the command buffer where the buffer is used</param>
        /// <param name="offset">Offset of the buffer being used</param>
        /// <param name="size">Size of the buffer region being used, in bytes</param>
        /// <returns>True if in use, false otherwise</returns>
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public bool IsBufferRangeInUse(int cbIndex, int offset, int size)
        {
            return _bufferUsageBitmap.OverlapsWith(cbIndex, offset, size);
        }

        /// <summary>
        /// Checks if a given range of a buffer is being used by any command buffer still being processed by the GPU.
        /// </summary>
        /// <param name="offset">Offset of the buffer being used</param>
        /// <param name="size">Size of the buffer region being used, in bytes</param>
        /// <param name="write">True if only write usages should count</param>
        /// <returns>True if in use, false otherwise</returns>
        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public bool IsBufferRangeInUse(int offset, int size, bool write)
        {
            return _bufferUsageBitmap.OverlapsWith(offset, size, write);
        }'''

BUB_USINGS_OLD = '''using System.Numerics;
using System.Threading;'''

BUB_USINGS_NEW = '''using System.Numerics;
using System.Runtime.CompilerServices;
using System.Threading;'''

BUB_BODY_OLD = '''        private int ToUnit(int value)
        {
            return _granularityShift >= 0 ? value >> _granularityShift : value / _granularity;
        }

        public void Add(int cbIndex, int offset, int size, bool write)
        {
            if (size == 0)
            {
                return;
            }

            // Some usages can be out of bounds (vertex buffer on amd), so bound if necessary.
            if (offset + size > _size)
            {
                size = _size - offset;
                if (size <= 0)
                {
                    return;
                }
            }

            uint bit = 1u << cbIndex;
            if (write)
            {
                if ((Volatile.Read(ref _writeCbMask) & bit) == 0)
                {
                    Interlocked.Or(ref _writeCbMask, bit);
                }
            }
            else if ((Volatile.Read(ref _readCbMask) & bit) == 0)
            {
                Interlocked.Or(ref _readCbMask, bit);
            }

            int cbBase = cbIndex * _bitsPerCb + (write ? _writeBitOffset : 0);
            int start = cbBase + ToUnit(offset);
            int end = cbBase + ToUnit(offset + size - 1);

            _bitmap.SetRange(start, end);
        }

        public bool OverlapsWith(int cbIndex, int offset, int size, bool write = false)
        {
            if (size == 0)
            {
                return false;
            }

            uint mask = write ? Volatile.Read(ref _writeCbMask) : Volatile.Read(ref _readCbMask);
            if ((mask & (1u << cbIndex)) == 0)
            {
                return false;
            }

            int cbBase = cbIndex * _bitsPerCb + (write ? _writeBitOffset : 0);
            int start = cbBase + ToUnit(offset);
            int end = cbBase + ToUnit(offset + size - 1);

            return _bitmap.IsSet(start, end);
        }

        public bool OverlapsWith(int offset, int size, bool write)
        {
            if (size == 0)
            {
                return false;
            }

            uint mask = write ? Volatile.Read(ref _writeCbMask) : Volatile.Read(ref _readCbMask);
            if (mask == 0)
            {
                return false;
            }

            int start = ToUnit(offset);
            int end = ToUnit(offset + size - 1);
            int writeOffset = write ? _writeBitOffset : 0;

            while (mask != 0)
            {
                int i = BitOperations.TrailingZeroCount(mask);
                mask &= mask - 1;

                int cbBase = i * _bitsPerCb + writeOffset;

                if (_bitmap.IsSet(cbBase + start, cbBase + end))
                {
                    return true;
                }
            }

            return false;
        }'''

BUB_BODY_NEW = '''        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        private int ToUnit(int value)
        {
            return _granularityShift >= 0 ? value >> _granularityShift : value / _granularity;
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void AddReadWrite(int cbIndex, int offset, int size)
        {
            if (size == 0)
            {
                return;
            }

            if (offset + size > _size)
            {
                size = _size - offset;
                if (size <= 0)
                {
                    return;
                }
            }

            uint bit = 1u << cbIndex;
            if ((Volatile.Read(ref _readCbMask) & bit) == 0)
            {
                Interlocked.Or(ref _readCbMask, bit);
            }

            if ((Volatile.Read(ref _writeCbMask) & bit) == 0)
            {
                Interlocked.Or(ref _writeCbMask, bit);
            }

            int startUnit = ToUnit(offset);
            int endUnit = ToUnit(offset + size - 1);
            int readBase = cbIndex * _bitsPerCb;
            int writeBase = readBase + _writeBitOffset;

            if (startUnit == endUnit)
            {
                _bitmap.Set(readBase + startUnit);
                _bitmap.Set(writeBase + startUnit);
            }
            else
            {
                _bitmap.SetRange(readBase + startUnit, readBase + endUnit);
                _bitmap.SetRange(writeBase + startUnit, writeBase + endUnit);
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public void Add(int cbIndex, int offset, int size, bool write)
        {
            if (size == 0)
            {
                return;
            }

            // Some usages can be out of bounds (vertex buffer on amd), so bound if necessary.
            if (offset + size > _size)
            {
                size = _size - offset;
                if (size <= 0)
                {
                    return;
                }
            }

            uint bit = 1u << cbIndex;
            if (write)
            {
                if ((Volatile.Read(ref _writeCbMask) & bit) == 0)
                {
                    Interlocked.Or(ref _writeCbMask, bit);
                }
            }
            else if ((Volatile.Read(ref _readCbMask) & bit) == 0)
            {
                Interlocked.Or(ref _readCbMask, bit);
            }

            int cbBase = cbIndex * _bitsPerCb + (write ? _writeBitOffset : 0);
            int start = cbBase + ToUnit(offset);
            int end = cbBase + ToUnit(offset + size - 1);

            if (start == end)
            {
                _bitmap.Set(start);
            }
            else
            {
                _bitmap.SetRange(start, end);
            }
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public bool OverlapsWith(int cbIndex, int offset, int size, bool write = false)
        {
            if (size == 0)
            {
                return false;
            }

            uint mask = write ? Volatile.Read(ref _writeCbMask) : Volatile.Read(ref _readCbMask);
            if ((mask & (1u << cbIndex)) == 0)
            {
                return false;
            }

            int cbBase = cbIndex * _bitsPerCb + (write ? _writeBitOffset : 0);
            int start = cbBase + ToUnit(offset);
            int end = cbBase + ToUnit(offset + size - 1);

            return start == end ? _bitmap.IsSet(start) : _bitmap.IsSet(start, end);
        }

        [MethodImpl(MethodImplOptions.AggressiveInlining)]
        public bool OverlapsWith(int offset, int size, bool write)
        {
            if (size == 0)
            {
                return false;
            }

            uint mask = write ? Volatile.Read(ref _writeCbMask) : Volatile.Read(ref _readCbMask);
            if (mask == 0)
            {
                return false;
            }

            int start = ToUnit(offset);
            int end = ToUnit(offset + size - 1);
            int writeOffset = write ? _writeBitOffset : 0;

            while (mask != 0)
            {
                int i = BitOperations.TrailingZeroCount(mask);
                mask &= mask - 1;

                int cbBase = i * _bitsPerCb + writeOffset;

                if (start == end ? _bitmap.IsSet(cbBase + start) : _bitmap.IsSet(cbBase + start, cbBase + end))
                {
                    return true;
                }
            }

            return false;
        }'''

# 5. DiskCacheCommon.cs: 64 KiB read-ahead FileStream buffer + SequentialScan for shader cache reads
DCC_OPEN_OLD = '''            try
            {
                return new FileStream(fullPath, mode, access, FileShare.Read);
            }'''

DCC_OPEN_NEW = '''            try
            {
                // RewindBox (adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io): 64 KiB sequential
                // FileStream buffer cuts read() syscalls up to 16x across TOC and compressed shader cache files.
                return new FileStream(
                    fullPath,
                    mode,
                    access,
                    FileShare.Read,
                    65536,
                    writable ? FileOptions.None : FileOptions.SequentialScan);
            }'''

# 6. ParallelDiskCacheLoader.cs: O(1) append List + O(N log N) rebuild sort + pre-sized load lists + eager warm-boot clear
PDCL_FIELD_OLD = '''        private readonly SortedList<int, (CachedShaderProgram, byte[])> _programList;'''

PDCL_FIELD_NEW = '''        // RewindBox (adapt_lazy_texture_views_image_pool_buffer_hotpaths_and_launch_io): avoid O(N^2) SortedList
        // shifts on out-of-order parallel translation rebuilds; sort once in O(N log N) only when rebuilding.
        private readonly List<(int ProgramIndex, CachedShaderProgram Program, byte[] BinaryCode)> _programList;'''

PDCL_CTOR_OLD = '''            _programList = new SortedList<int, (CachedShaderProgram, byte[])>();'''

PDCL_CTOR_NEW = '''            _programList = new List<(int, CachedShaderProgram, byte[])>();'''

PDCL_PRESIZE_OLD = '''            // Reading the host table itself requires no translation thread.
            int programCount = _hostStorage.GetProgramCount();

            _compiledCount = 0;
            _totalCount = programCount;'''

PDCL_PRESIZE_NEW = '''            // Reading the host table itself requires no translation thread.
            int programCount = _hostStorage.GetProgramCount();

            if (programCount > 0)
            {
                _loadedGraphics.EnsureCapacity(programCount);
                _programList.EnsureCapacity(programCount);
                _releasedHostCode.EnsureCapacity(programCount);
            }

            _compiledCount = 0;
            _totalCount = programCount;'''

PDCL_REBUILD_OLD = '''                        int packagedShaders = 0;
                        foreach (KeyValuePair<int, (CachedShaderProgram, byte[])> kv in _programList)
                        {
                            if (!Active)
                            {
                                break;
                            }

                            (CachedShaderProgram program, byte[] binaryCode) = kv.Value;

                            _hostStorage.AddShader(_context, program, binaryCode, streams);

                            _stateChangeCallback(ShaderCacheState.Packaging, ++packagedShaders, _programList.Count);
                        }'''

PDCL_REBUILD_NEW = '''                        _programList.Sort(static (a, b) => a.ProgramIndex.CompareTo(b.ProgramIndex));

                        int packagedShaders = 0;
                        for (int index = 0; index < _programList.Count; index++)
                        {
                            if (!Active)
                            {
                                break;
                            }

                            (_, CachedShaderProgram program, byte[] binaryCode) = _programList[index];

                            _hostStorage.AddShader(_context, program, binaryCode, streams);

                            _stateChangeCallback(ShaderCacheState.Packaging, ++packagedShaders, _programList.Count);
                        }'''

PDCL_CLEAR_OLD = '''            Logger.Info?.Print(LogClass.Gpu, "Shader cache loaded.");'''

PDCL_CLEAR_NEW = '''            _programList.Clear();
            _releasedHostCode.Clear();

            Logger.Info?.Print(LogClass.Gpu, "Shader cache loaded.");'''

PDCL_RESTORE_OLD = '''            for (int index = 0; index < _releasedHostCode.Count; index++)
            {
                int programIndex = _releasedHostCode[index];

                if (_programList.TryGetValue(programIndex, out (CachedShaderProgram, byte[]) value))
                {
                    _programList[programIndex] = (value.Item1, codes[index]);
                }

                if (codes[index] == null)
                {
                    missing++;
                }
            }'''

PDCL_RESTORE_NEW = '''            Dictionary<int, int> indexByProgram = new(_programList.Count);
            for (int i = 0; i < _programList.Count; i++)
            {
                indexByProgram[_programList[i].ProgramIndex] = i;
            }

            for (int index = 0; index < _releasedHostCode.Count; index++)
            {
                int programIndex = _releasedHostCode[index];

                if (indexByProgram.TryGetValue(programIndex, out int slot))
                {
                    var item = _programList[slot];
                    _programList[slot] = (item.ProgramIndex, item.Program, codes[index]);
                }

                if (codes[index] == null)
                {
                    missing++;
                }
            }'''

PDCL_ADD_OLD = '''                _programList.Add(entry.ProgramIndex, (entry.CachedProgram, binaryCode));'''

PDCL_ADD_NEW = '''                _programList.Add((entry.ProgramIndex, entry.CachedProgram, binaryCode));'''


def apply(source: Path) -> list[Path]:
    for rel, expected in BASELINE.items():
        path = source / rel
        actual = hashlib.sha256(path.read_bytes()).hexdigest()
        assert actual == expected, f'{rel} digest drift: {actual} != {expected}'

    tv = source / TEXTURE_VIEW
    once(tv, TV_FIELDS_OLD, TV_FIELDS_NEW)
    once(tv, TV_CTOR_OLD, TV_CTOR_NEW)
    once(tv, TV_GETTERS_OLD, TV_GETTERS_NEW)
    once(tv, TV_DISPOSE_OLD, TV_DISPOSE_NEW)

    ts = source / TEXTURE_STORAGE
    once(ts, TS_POOL_OLD, TS_POOL_NEW)

    bh = source / BUFFER_HOLDER
    once(bh, BH_FIELDS_OLD, BH_FIELDS_NEW)
    once(bh, BH_CTOR1_OLD, BH_CTOR1_NEW)
    once(bh, BH_CTOR2_OLD, BH_CTOR2_NEW)
    once(bh, BH_SIGNAL_OLD, BH_SIGNAL_NEW)
    once(bh, BH_GETDATA_OLD, BH_GETDATA_NEW)
    once(bh, BH_ADD1_OLD, BH_ADD1_NEW)
    once(bh, BH_ADD2_OLD, BH_ADD2_NEW)
    once(bh, BH_ADD3_OLD, BH_ADD3_NEW)
    once(bh, BH_ADD4_OLD, BH_ADD4_NEW)
    once(bh, BH_DISPOSE_OLD, BH_DISPOSE_NEW)

    mfh = source / MULTI_FENCE_HOLDER
    once(mfh, MFH_METHODS_OLD, MFH_METHODS_NEW)

    bub = source / BUFFER_USAGE_BITMAP
    once(bub, BUB_USINGS_OLD, BUB_USINGS_NEW)
    once(bub, BUB_BODY_OLD, BUB_BODY_NEW)

    dcc = source / DISK_CACHE_COMMON
    once(dcc, DCC_OPEN_OLD, DCC_OPEN_NEW)

    pdcl = source / PARALLEL_DISK_CACHE_LOADER
    once(pdcl, PDCL_FIELD_OLD, PDCL_FIELD_NEW)
    once(pdcl, PDCL_CTOR_OLD, PDCL_CTOR_NEW)
    once(pdcl, PDCL_PRESIZE_OLD, PDCL_PRESIZE_NEW)
    once(pdcl, PDCL_REBUILD_OLD, PDCL_REBUILD_NEW)
    once(pdcl, PDCL_CLEAR_OLD, PDCL_CLEAR_NEW)
    once(pdcl, PDCL_RESTORE_OLD, PDCL_RESTORE_NEW)
    once(pdcl, PDCL_ADD_OLD, PDCL_ADD_NEW)

    return [source / rel for rel in BASELINE]
