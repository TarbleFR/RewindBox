// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"

#include <algorithm>
#include <cstring>

namespace rbx_metal {

MTLPixelFormat ToMetalPixelFormat(uint32_t fmt) {
    switch (fmt) {
        case RBX_METAL_FMT_R8_UNORM:        return MTLPixelFormatR8Unorm;
        case RBX_METAL_FMT_RG8_UNORM:       return MTLPixelFormatRG8Unorm;
        case RBX_METAL_FMT_RGBA8_UNORM:     return MTLPixelFormatRGBA8Unorm;
        case RBX_METAL_FMT_RGBA8_SRGB:      return MTLPixelFormatRGBA8Unorm_sRGB;
        case RBX_METAL_FMT_BGRA8_UNORM:     return MTLPixelFormatBGRA8Unorm;
        case RBX_METAL_FMT_BGRA8_SRGB:      return MTLPixelFormatBGRA8Unorm_sRGB;
        case RBX_METAL_FMT_R16_FLOAT:       return MTLPixelFormatR16Float;
        case RBX_METAL_FMT_RG16_FLOAT:      return MTLPixelFormatRG16Float;
        case RBX_METAL_FMT_RGBA16_FLOAT:    return MTLPixelFormatRGBA16Float;
        case RBX_METAL_FMT_R32_FLOAT:       return MTLPixelFormatR32Float;
        case RBX_METAL_FMT_RG32_FLOAT:      return MTLPixelFormatRG32Float;
        case RBX_METAL_FMT_RGBA32_FLOAT:    return MTLPixelFormatRGBA32Float;
        case RBX_METAL_FMT_R11G11B10_FLOAT: return MTLPixelFormatRG11B10Float;
        case RBX_METAL_FMT_RGB10A2_UNORM:   return MTLPixelFormatRGB10A2Unorm;
        case RBX_METAL_FMT_D16_UNORM:       return MTLPixelFormatDepth16Unorm;
        case RBX_METAL_FMT_D24_UNORM_S8:
#if TARGET_OS_OSX
            return MTLPixelFormatDepth24Unorm_Stencil8;
#else
            return MTLPixelFormatDepth32Float_Stencil8;
#endif
        case RBX_METAL_FMT_D32_FLOAT:       return MTLPixelFormatDepth32Float;
        case RBX_METAL_FMT_D32_FLOAT_S8:    return MTLPixelFormatDepth32Float_Stencil8;
        case RBX_METAL_FMT_ASTC_4X4_LDR:    return MTLPixelFormatASTC_4x4_LDR;
        case RBX_METAL_FMT_ASTC_4X4_SRGB:   return MTLPixelFormatASTC_4x4_sRGB;
        case RBX_METAL_FMT_ASTC_5X4_LDR:    return MTLPixelFormatASTC_5x4_LDR;
        case RBX_METAL_FMT_ASTC_5X4_SRGB:   return MTLPixelFormatASTC_5x4_sRGB;
        case RBX_METAL_FMT_ASTC_5X5_LDR:    return MTLPixelFormatASTC_5x5_LDR;
        case RBX_METAL_FMT_ASTC_5X5_SRGB:   return MTLPixelFormatASTC_5x5_sRGB;
        case RBX_METAL_FMT_ASTC_6X5_LDR:    return MTLPixelFormatASTC_6x5_LDR;
        case RBX_METAL_FMT_ASTC_6X5_SRGB:   return MTLPixelFormatASTC_6x5_sRGB;
        case RBX_METAL_FMT_ASTC_6X6_LDR:    return MTLPixelFormatASTC_6x6_LDR;
        case RBX_METAL_FMT_ASTC_6X6_SRGB:   return MTLPixelFormatASTC_6x6_sRGB;
        case RBX_METAL_FMT_ASTC_8X5_LDR:    return MTLPixelFormatASTC_8x5_LDR;
        case RBX_METAL_FMT_ASTC_8X5_SRGB:   return MTLPixelFormatASTC_8x5_sRGB;
        case RBX_METAL_FMT_ASTC_8X6_LDR:    return MTLPixelFormatASTC_8x6_LDR;
        case RBX_METAL_FMT_ASTC_8X6_SRGB:   return MTLPixelFormatASTC_8x6_sRGB;
        case RBX_METAL_FMT_ASTC_8X8_LDR:    return MTLPixelFormatASTC_8x8_LDR;
        case RBX_METAL_FMT_ASTC_8X8_SRGB:   return MTLPixelFormatASTC_8x8_sRGB;
        case RBX_METAL_FMT_ASTC_10X5_LDR:   return MTLPixelFormatASTC_10x5_LDR;
        case RBX_METAL_FMT_ASTC_10X5_SRGB:  return MTLPixelFormatASTC_10x5_sRGB;
        case RBX_METAL_FMT_ASTC_10X6_LDR:   return MTLPixelFormatASTC_10x6_LDR;
        case RBX_METAL_FMT_ASTC_10X6_SRGB:  return MTLPixelFormatASTC_10x6_sRGB;
        case RBX_METAL_FMT_ASTC_10X8_LDR:   return MTLPixelFormatASTC_10x8_LDR;
        case RBX_METAL_FMT_ASTC_10X8_SRGB:  return MTLPixelFormatASTC_10x8_sRGB;
        case RBX_METAL_FMT_ASTC_10X10_LDR:  return MTLPixelFormatASTC_10x10_LDR;
        case RBX_METAL_FMT_ASTC_10X10_SRGB: return MTLPixelFormatASTC_10x10_sRGB;
        case RBX_METAL_FMT_ASTC_12X10_LDR:  return MTLPixelFormatASTC_12x10_LDR;
        case RBX_METAL_FMT_ASTC_12X10_SRGB: return MTLPixelFormatASTC_12x10_sRGB;
        case RBX_METAL_FMT_ASTC_12X12_LDR:  return MTLPixelFormatASTC_12x12_LDR;
        case RBX_METAL_FMT_ASTC_12X12_SRGB: return MTLPixelFormatASTC_12x12_sRGB;
#if TARGET_OS_OSX
        case RBX_METAL_FMT_BC1_RGBA_UNORM:  return MTLPixelFormatBC1_RGBA;
        case RBX_METAL_FMT_BC1_RGBA_SRGB:   return MTLPixelFormatBC1_RGBA_sRGB;
        case RBX_METAL_FMT_BC2_UNORM:       return MTLPixelFormatBC2_RGBA;
        case RBX_METAL_FMT_BC2_SRGB:        return MTLPixelFormatBC2_RGBA_sRGB;
        case RBX_METAL_FMT_BC3_UNORM:       return MTLPixelFormatBC3_RGBA;
        case RBX_METAL_FMT_BC3_SRGB:        return MTLPixelFormatBC3_RGBA_sRGB;
        case RBX_METAL_FMT_BC4_UNORM:       return MTLPixelFormatBC4_RUnorm;
        case RBX_METAL_FMT_BC5_UNORM:       return MTLPixelFormatBC5_RGUnorm;
        case RBX_METAL_FMT_BC6H_UF16:       return MTLPixelFormatBC6H_RGBUfloat;
        case RBX_METAL_FMT_BC7_UNORM:       return MTLPixelFormatBC7_RGBAUnorm;
        case RBX_METAL_FMT_BC7_SRGB:        return MTLPixelFormatBC7_RGBAUnorm_sRGB;
#endif
        default:                            return MTLPixelFormatInvalid;
    }
}

bool IsAstcPixelFormat(uint32_t fmt) {
    return fmt >= RBX_METAL_FMT_ASTC_4X4_LDR && fmt <= RBX_METAL_FMT_ASTC_12X12_SRGB;
}

bool IsDepthOrStencilPixelFormat(uint32_t fmt) {
    return fmt >= RBX_METAL_FMT_D16_UNORM && fmt <= RBX_METAL_FMT_D32_FLOAT_S8;
}

uint64_t EstimateTextureBytes(const rbx_metal_texture_desc_t &desc) {
    uint64_t bppBits = 32;
    switch (desc.pixel_format) {
        case RBX_METAL_FMT_R8_UNORM:
            bppBits = 8; break;
        case RBX_METAL_FMT_RG8_UNORM:
        case RBX_METAL_FMT_R16_FLOAT:
        case RBX_METAL_FMT_D16_UNORM:
            bppBits = 16; break;
        case RBX_METAL_FMT_RG16_FLOAT:
        case RBX_METAL_FMT_RGBA8_UNORM:
        case RBX_METAL_FMT_RGBA8_SRGB:
        case RBX_METAL_FMT_BGRA8_UNORM:
        case RBX_METAL_FMT_BGRA8_SRGB:
        case RBX_METAL_FMT_R32_FLOAT:
        case RBX_METAL_FMT_R11G11B10_FLOAT:
        case RBX_METAL_FMT_RGB10A2_UNORM:
        case RBX_METAL_FMT_D24_UNORM_S8:
        case RBX_METAL_FMT_D32_FLOAT:
            bppBits = 32; break;
        case RBX_METAL_FMT_RGBA16_FLOAT:
        case RBX_METAL_FMT_RG32_FLOAT:
        case RBX_METAL_FMT_D32_FLOAT_S8:
            bppBits = 64; break;
        case RBX_METAL_FMT_RGBA32_FLOAT:
            bppBits = 128; break;
        default:
            bppBits = IsAstcPixelFormat(desc.pixel_format) ? 8 : 32;
            break;
    }
    uint64_t w = std::max<uint64_t>(1, desc.width);
    uint64_t h = std::max<uint64_t>(1, desc.height);
    uint64_t d = std::max<uint64_t>(1, desc.depth_or_layers);
    uint64_t samples = std::max<uint64_t>(1, desc.sample_count);
    uint64_t base = ((w * h * d * samples * bppBits) + 7ull) / 8ull;
    if (desc.mip_levels > 1) {
        base = (base * 4ull) / 3ull;
    }
    return base;
}

void ReleaseAllHeapsLocked(DeviceContext *ctx) {
    ctx->heaps.clear();
}

} // namespace rbx_metal

namespace {

MTLResourceOptions StorageToResourceOptions(uint32_t storage) {
    switch (storage) {
        case RBX_METAL_STORAGE_SHARED:
        case RBX_METAL_STORAGE_UNIFIED_NOCOPY:
            return MTLResourceStorageModeShared;
        case RBX_METAL_STORAGE_MEMORYLESS:
            return MTLResourceStorageModeMemoryless;
        case RBX_METAL_STORAGE_PRIVATE:
        default:
            return MTLResourceStorageModePrivate;
    }
}

MTLStorageMode StorageToMetalMode(uint32_t storage) {
    switch (storage) {
        case RBX_METAL_STORAGE_SHARED:
        case RBX_METAL_STORAGE_UNIFIED_NOCOPY:
            return MTLStorageModeShared;
        case RBX_METAL_STORAGE_MEMORYLESS:
            return MTLStorageModeMemoryless;
        case RBX_METAL_STORAGE_PRIVATE:
        default:
            return MTLStorageModePrivate;
    }
}

MTLTextureType ToMetalTextureType(uint32_t type) {
    switch (type) {
        case RBX_METAL_TEX_1D:         return MTLTextureType1D;
        case RBX_METAL_TEX_2D:         return MTLTextureType2D;
        case RBX_METAL_TEX_2D_ARRAY:   return MTLTextureType2DArray;
        case RBX_METAL_TEX_3D:         return MTLTextureType3D;
        case RBX_METAL_TEX_CUBE:       return MTLTextureTypeCube;
        case RBX_METAL_TEX_CUBE_ARRAY: return MTLTextureTypeCubeArray;
        case RBX_METAL_TEX_2D_MS:      return MTLTextureType2DMultisample;
        default:                       return MTLTextureType2D;
    }
}

MTLTextureUsage ToMetalTextureUsage(uint32_t usage) {
    MTLTextureUsage out = 0;
    if (usage & RBX_METAL_TEX_USAGE_SHADER_READ)   out |= MTLTextureUsageShaderRead;
    if (usage & RBX_METAL_TEX_USAGE_SHADER_WRITE)  out |= MTLTextureUsageShaderWrite;
    if (usage & RBX_METAL_TEX_USAGE_RENDER_TARGET) out |= MTLTextureUsageRenderTarget;
    if (usage & RBX_METAL_TEX_USAGE_PIXEL_VIEW)    out |= MTLTextureUsagePixelFormatView;
    if (usage & RBX_METAL_TEX_USAGE_TRANSIENT_RT)  out |= MTLTextureUsageRenderTarget;
    return out != 0 ? out : MTLTextureUsageShaderRead;
}

id<MTLHeap> EnsureHeapLocked(
    rbx_metal::DeviceContext *ctx,
    rbx_metal::HeapClass heapClass,
    uint64_t requiredBytes,
    uint64_t requiredAlign,
    uint64_t heapCapacityBytes,
    MTLStorageMode storageMode,
    uint64_t *outHeapId) {
    (void)requiredBytes;
    (void)requiredAlign;
    for (auto &[id, entry] : ctx->heaps) {
        if (entry.heapClass != heapClass) {
            continue;
        }
        uint64_t maxAvail = static_cast<uint64_t>([entry.heap maxAvailableSizeWithAlignment:std::max<uint64_t>(requiredAlign, 256ull)]);
        if (maxAvail >= requiredBytes) {
            *outHeapId = id;
            return entry.heap;
        }
    }

    MTLHeapDescriptor *hdesc = [[MTLHeapDescriptor alloc] init];
    hdesc.type = MTLHeapTypeAutomatic;
    hdesc.storageMode = storageMode;
    hdesc.size = static_cast<NSUInteger>(std::max(heapCapacityBytes, requiredBytes + 65536ull));
    id<MTLHeap> heap = [ctx->device newHeapWithDescriptor:hdesc];
    if (!heap) {
        *outHeapId = 0;
        return nil;
    }

    uint64_t heapId = ctx->nextHandle++;
    rbx_metal::HeapBucketEntry entry;
    entry.heap = heap;
    entry.sizeBytes = static_cast<uint64_t>([heap size]);
    entry.activeAllocations = 0;
    entry.heapClass = heapClass;
    ctx->heaps.emplace(heapId, entry);
    *outHeapId = heapId;
    return heap;
}

bool BlitCopyBufferSync(
    id<MTLCommandQueue> queue,
    id<MTLBuffer> src,
    uint64_t srcOffset,
    id<MTLBuffer> dst,
    uint64_t dstOffset,
    uint64_t size) {
    @autoreleasepool {
        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        if (!cmd) return false;
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        if (!blit) return false;
        [blit copyFromBuffer:src
                sourceOffset:static_cast<NSUInteger>(srcOffset)
                    toBuffer:dst
           destinationOffset:static_cast<NSUInteger>(dstOffset)
                        size:static_cast<NSUInteger>(size)];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        return cmd.status == MTLCommandBufferStatusCompleted;
    }
}

} // namespace

extern "C" {

rbx_metal_status_t rbx_metal_buffer_create(
    rbx_metal_device_t device,
    uint64_t size,
    uint32_t storage,
    uint32_t usage,
    uint8_t allow_heap_suballoc,
    rbx_metal_buffer_t *out_buffer) {
    if (!out_buffer || size == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_buffer = 0;
    if (storage == RBX_METAL_STORAGE_MEMORYLESS || storage == RBX_METAL_STORAGE_UNIFIED_NOCOPY) {
        return RBX_METAL_ERR_INVALID_ARG;
    }

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        uint64_t maxLen = static_cast<uint64_t>([ctx->device maxBufferLength]);
        if (size > maxLen) {
            return RBX_METAL_ERR_OOM;
        }

        MTLResourceOptions opts = StorageToResourceOptions(storage);
        id<MTLBuffer> buffer = nil;
        uint64_t heapId = 0;

        if (allow_heap_suballoc &&
            storage == RBX_METAL_STORAGE_SHARED &&
            size <= rbx_metal::kSmallSharedBufferMaxBytes) {
            MTLSizeAndAlign sa = [ctx->device heapBufferSizeAndAlignWithLength:static_cast<NSUInteger>(size) options:opts];
            id<MTLHeap> heap = EnsureHeapLocked(
                ctx,
                rbx_metal::HeapClass::SmallSharedBuffer,
                static_cast<uint64_t>(sa.size),
                static_cast<uint64_t>(sa.align),
                rbx_metal::kSmallSharedBufferHeapBytes,
                MTLStorageModeShared,
                &heapId);
            if (heap) {
                buffer = [heap newBufferWithLength:static_cast<NSUInteger>(size) options:opts];
                if (!buffer) {
                    heapId = 0;
                }
            }
        }

        if (!buffer) {
            buffer = [ctx->device newBufferWithLength:static_cast<NSUInteger>(size) options:opts];
        }
        if (!buffer) {
            return RBX_METAL_ERR_OOM;
        }

        if (heapId != 0) {
            ctx->heaps[heapId].activeAllocations++;
        }

        uint64_t handle = ctx->nextHandle++;
        rbx_metal::BufferRecord rec;
        rec.buffer = buffer;
        rec.sizeBytes = size;
        rec.storage = storage;
        rec.usage = usage;
        rec.heapId = heapId;
        rec.hostPtr = (storage == RBX_METAL_STORAGE_SHARED) ? [buffer contents] : nullptr;
        ctx->buffers.emplace(handle, rec);

        if (storage == RBX_METAL_STORAGE_SHARED) {
            ctx->sharedBuffersBytes += size;
            ctx->sharedBuffersCount++;
        } else {
            ctx->privateBuffersBytes += size;
            ctx->privateBuffersCount++;
        }
        rbx_metal::UpdatePeakAllocated(ctx);
        *out_buffer = handle;
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_buffer_create_unified_nocopy(
    rbx_metal_device_t device,
    void *host_ptr,
    uint64_t size,
    uint32_t usage,
    rbx_metal_release_cb_t release_cb,
    void *user_ctx,
    rbx_metal_buffer_t *out_buffer) {
    if (!out_buffer || !host_ptr || size == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_buffer = 0;

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) {
        return RBX_METAL_ERR_NO_DEVICE;
    }
    if (!ctx->caps.supports_nocopy_16k) {
        return RBX_METAL_ERR_UNSUPPORTED;
    }

    uint64_t page = ctx->caps.page_size_bytes ? ctx->caps.page_size_bytes : 16384ull;
    if ((reinterpret_cast<uintptr_t>(host_ptr) % page) != 0 || (size % page) != 0) {
        return RBX_METAL_ERR_ALIGNMENT;
    }

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        uint64_t maxLen = static_cast<uint64_t>([ctx->device maxBufferLength]);
        if (size > maxLen) {
            return RBX_METAL_ERR_OOM;
        }

        id<MTLBuffer> buffer = [ctx->device
            newBufferWithBytesNoCopy:host_ptr
                              length:static_cast<NSUInteger>(size)
                             options:MTLResourceStorageModeShared
                         deallocator:^(void *pointer, NSUInteger length) {
                             if (release_cb) {
                                 release_cb(user_ctx, pointer, static_cast<uint64_t>(length));
                             }
                         }];
        if (!buffer) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        uint64_t handle = ctx->nextHandle++;
        rbx_metal::BufferRecord rec;
        rec.buffer = buffer;
        rec.sizeBytes = size;
        rec.storage = RBX_METAL_STORAGE_UNIFIED_NOCOPY;
        rec.usage = usage;
        rec.heapId = 0;
        rec.hostPtr = [buffer contents];
        ctx->buffers.emplace(handle, rec);
        ctx->unifiedNoCopyBytes += size;
        ctx->unifiedNoCopyCount++;
        rbx_metal::UpdatePeakAllocated(ctx);
        *out_buffer = handle;
    }
    return RBX_METAL_OK;
}

void rbx_metal_buffer_destroy(rbx_metal_device_t device, rbx_metal_buffer_t buffer) {
    if (buffer == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end()) {
            return;
        }
        const auto &rec = it->second;
        if (rec.storage == RBX_METAL_STORAGE_UNIFIED_NOCOPY) {
            ctx->unifiedNoCopyBytes -= std::min(ctx->unifiedNoCopyBytes, rec.sizeBytes);
            if (ctx->unifiedNoCopyCount > 0) ctx->unifiedNoCopyCount--;
        } else if (rec.storage == RBX_METAL_STORAGE_SHARED) {
            ctx->sharedBuffersBytes -= std::min(ctx->sharedBuffersBytes, rec.sizeBytes);
            if (ctx->sharedBuffersCount > 0) ctx->sharedBuffersCount--;
        } else {
            ctx->privateBuffersBytes -= std::min(ctx->privateBuffersBytes, rec.sizeBytes);
            if (ctx->privateBuffersCount > 0) ctx->privateBuffersCount--;
        }
        if (rec.heapId != 0) {
            auto hit = ctx->heaps.find(rec.heapId);
            if (hit != ctx->heaps.end() && hit->second.activeAllocations > 0) {
                hit->second.activeAllocations--;
            }
        }
        ctx->buffers.erase(it);
    }
}

void *rbx_metal_buffer_contents(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t *out_size) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return nullptr;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    auto it = ctx->buffers.find(buffer);
    if (it == ctx->buffers.end()) return nullptr;
    if (out_size) *out_size = it->second.sizeBytes;
    return it->second.hostPtr;
}

rbx_metal_status_t rbx_metal_buffer_write(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    const void *src,
    uint64_t size) {
    if (!src || size == 0) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    id<MTLBuffer> dstBuf = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLDevice> mtlDev = nil;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end() || offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (it->second.hostPtr) {
            std::memcpy(static_cast<uint8_t *>(it->second.hostPtr) + offset, src, static_cast<size_t>(size));
            return RBX_METAL_OK;
        }
        dstBuf = it->second.buffer;
        queue = ctx->queue;
        mtlDev = ctx->device;
    }

    @autoreleasepool {
        id<MTLBuffer> staging = [mtlDev newBufferWithBytes:src
                                                    length:static_cast<NSUInteger>(size)
                                                   options:MTLResourceStorageModeShared];
        if (!staging) return RBX_METAL_ERR_OOM;
        return BlitCopyBufferSync(queue, staging, 0, dstBuf, offset, size)
                   ? RBX_METAL_OK
                   : RBX_METAL_ERR_INTERNAL;
    }
}

rbx_metal_status_t rbx_metal_buffer_read(
    rbx_metal_device_t device,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    void *dst,
    uint64_t size) {
    if (!dst || size == 0) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    id<MTLBuffer> srcBuf = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLDevice> mtlDev = nil;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->buffers.find(buffer);
        if (it == ctx->buffers.end() || offset > it->second.sizeBytes || size > it->second.sizeBytes - offset) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        if (it->second.hostPtr) {
            std::memcpy(dst, static_cast<const uint8_t *>(it->second.hostPtr) + offset, static_cast<size_t>(size));
            return RBX_METAL_OK;
        }
        srcBuf = it->second.buffer;
        queue = ctx->queue;
        mtlDev = ctx->device;
    }

    @autoreleasepool {
        id<MTLBuffer> staging = [mtlDev newBufferWithLength:static_cast<NSUInteger>(size)
                                                     options:MTLResourceStorageModeShared];
        if (!staging) return RBX_METAL_ERR_OOM;
        if (!BlitCopyBufferSync(queue, srcBuf, offset, staging, 0, size)) {
            return RBX_METAL_ERR_INTERNAL;
        }
        std::memcpy(dst, [staging contents], static_cast<size_t>(size));
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_buffer_copy(
    rbx_metal_device_t device,
    rbx_metal_buffer_t src,
    uint64_t src_offset,
    rbx_metal_buffer_t dst,
    uint64_t dst_offset,
    uint64_t size) {
    if (size == 0) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    id<MTLBuffer> srcBuf = nil;
    id<MTLBuffer> dstBuf = nil;
    id<MTLCommandQueue> queue = nil;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto sit = ctx->buffers.find(src);
        auto dit = ctx->buffers.find(dst);
        if (sit == ctx->buffers.end() || dit == ctx->buffers.end() ||
            src_offset > sit->second.sizeBytes || size > sit->second.sizeBytes - src_offset ||
            dst_offset > dit->second.sizeBytes || size > dit->second.sizeBytes - dst_offset) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        srcBuf = sit->second.buffer;
        dstBuf = dit->second.buffer;
        queue = ctx->queue;
    }
    return BlitCopyBufferSync(queue, srcBuf, src_offset, dstBuf, dst_offset, size)
               ? RBX_METAL_OK
               : RBX_METAL_ERR_INTERNAL;
}

rbx_metal_status_t rbx_metal_texture_create(
    rbx_metal_device_t device,
    const rbx_metal_texture_desc_t *desc,
    rbx_metal_texture_t *out_texture,
    uint32_t *out_effective_storage) {
    if (!desc || !out_texture || desc->width == 0 || desc->height == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    *out_texture = 0;

    MTLPixelFormat mtlFmt = rbx_metal::ToMetalPixelFormat(desc->pixel_format);
    if (mtlFmt == MTLPixelFormatInvalid) {
        return RBX_METAL_ERR_UNSUPPORTED;
    }

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);

        bool wantsMemoryless =
            (desc->storage_hint == RBX_METAL_STORAGE_MEMORYLESS) ||
            ((desc->usage & RBX_METAL_TEX_USAGE_TRANSIENT_RT) != 0 &&
             (desc->usage & (RBX_METAL_TEX_USAGE_SHADER_READ | RBX_METAL_TEX_USAGE_SHADER_WRITE)) == 0);

        uint32_t effectiveStorage = desc->storage_hint;
        if (effectiveStorage == RBX_METAL_STORAGE_UNIFIED_NOCOPY) {
            effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
        }
        if (wantsMemoryless && ctx->caps.supports_memoryless_rt) {
            effectiveStorage = RBX_METAL_STORAGE_MEMORYLESS;
        } else if (effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
        }

        MTLTextureDescriptor *tdesc = [[MTLTextureDescriptor alloc] init];
        tdesc.textureType = ToMetalTextureType(desc->texture_type);
        tdesc.pixelFormat = mtlFmt;
        tdesc.width = desc->width;
        tdesc.height = desc->height;
        uint32_t layersOrDepth = std::max(1u, desc->depth_or_layers);
        if (desc->texture_type == RBX_METAL_TEX_3D) {
            tdesc.depth = layersOrDepth;
            tdesc.arrayLength = 1;
        } else if (desc->texture_type == RBX_METAL_TEX_2D_ARRAY ||
                   desc->texture_type == RBX_METAL_TEX_CUBE_ARRAY) {
            tdesc.depth = 1;
            tdesc.arrayLength = layersOrDepth;
        } else {
            tdesc.depth = 1;
            tdesc.arrayLength = 1;
        }
        tdesc.mipmapLevelCount = std::max(1u, desc->mip_levels);
        tdesc.sampleCount = (desc->texture_type == RBX_METAL_TEX_2D_MS) ? std::max(1u, desc->sample_count) : 1u;
        tdesc.storageMode = StorageToMetalMode(effectiveStorage);
        tdesc.usage = (effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS)
                          ? MTLTextureUsageRenderTarget
                          : ToMetalTextureUsage(desc->usage);

        uint64_t estimatedBytes = rbx_metal::EstimateTextureBytes(*desc);
        id<MTLTexture> texture = nil;
        uint64_t heapId = 0;

        bool canHeap = desc->allow_heap_suballoc &&
                       effectiveStorage == RBX_METAL_STORAGE_PRIVATE &&
                       (desc->usage & RBX_METAL_TEX_USAGE_RENDER_TARGET) == 0 &&
                       !rbx_metal::IsDepthOrStencilPixelFormat(desc->pixel_format);
        if (canHeap) {
            bool isAstc = rbx_metal::IsAstcPixelFormat(desc->pixel_format);
            uint64_t limit = isAstc ? rbx_metal::kAstcPrivateTextureMaxBytes : rbx_metal::kSmallPrivateTextureMaxBytes;
            if (estimatedBytes <= limit) {
                MTLSizeAndAlign sa = [ctx->device heapTextureSizeAndAlignWithDescriptor:tdesc];
                id<MTLHeap> heap = EnsureHeapLocked(
                    ctx,
                    isAstc ? rbx_metal::HeapClass::AstcPrivateTexture : rbx_metal::HeapClass::SmallPrivateTexture,
                    static_cast<uint64_t>(sa.size),
                    static_cast<uint64_t>(sa.align),
                    isAstc ? rbx_metal::kAstcPrivateTextureHeapBytes : rbx_metal::kSmallPrivateTextureHeapBytes,
                    MTLStorageModePrivate,
                    &heapId);
                if (heap) {
                    texture = [heap newTextureWithDescriptor:tdesc];
                    if (!texture) heapId = 0;
                }
            }
        }

        if (!texture) {
            texture = [ctx->device newTextureWithDescriptor:tdesc];
        }
        if (!texture && effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            effectiveStorage = RBX_METAL_STORAGE_PRIVATE;
            tdesc.storageMode = MTLStorageModePrivate;
            tdesc.usage = ToMetalTextureUsage(desc->usage);
            texture = [ctx->device newTextureWithDescriptor:tdesc];
        }
        if (!texture) {
            return RBX_METAL_ERR_OOM;
        }

        if (heapId != 0) {
            ctx->heaps[heapId].activeAllocations++;
        }

        uint64_t handle = ctx->nextHandle++;
        rbx_metal::TextureRecord rec;
        rec.texture = texture;
        rec.estimatedBytes = estimatedBytes;
        rec.effectiveStorage = effectiveStorage;
        rec.width = desc->width;
        rec.height = desc->height;
        rec.heapId = heapId;
        ctx->textures.emplace(handle, rec);

        if (effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            ctx->texturesMemorylessVirtualBytes += estimatedBytes;
            ctx->texturesMemorylessCount++;
        } else {
            ctx->texturesPrivateBytes += estimatedBytes;
            ctx->texturesPrivateCount++;
        }
        rbx_metal::UpdatePeakAllocated(ctx);
        *out_texture = handle;
        if (out_effective_storage) {
            *out_effective_storage = effectiveStorage;
        }
    }
    return RBX_METAL_OK;
}

void rbx_metal_texture_destroy(rbx_metal_device_t device, rbx_metal_texture_t texture) {
    if (texture == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->textures.find(texture);
        if (it == ctx->textures.end()) return;
        const auto &rec = it->second;
        if (rec.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            ctx->texturesMemorylessVirtualBytes -= std::min(ctx->texturesMemorylessVirtualBytes, rec.estimatedBytes);
            if (ctx->texturesMemorylessCount > 0) ctx->texturesMemorylessCount--;
        } else {
            ctx->texturesPrivateBytes -= std::min(ctx->texturesPrivateBytes, rec.estimatedBytes);
            if (ctx->texturesPrivateCount > 0) ctx->texturesPrivateCount--;
        }
        if (rec.heapId != 0) {
            auto hit = ctx->heaps.find(rec.heapId);
            if (hit != ctx->heaps.end() && hit->second.activeAllocations > 0) {
                hit->second.activeAllocations--;
            }
        }
        ctx->textures.erase(it);
    }
}

rbx_metal_status_t rbx_metal_texture_upload_2d(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t mip_level,
    uint32_t slice,
    uint32_t x,
    uint32_t y,
    uint32_t width,
    uint32_t height,
    uint32_t bytes_per_row,
    const void *pixels,
    uint64_t pixel_bytes) {
    if (!pixels || pixel_bytes == 0 || width == 0 || height == 0 || bytes_per_row == 0) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    id<MTLTexture> mtlTex = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLDevice> mtlDev = nil;
    {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->textures.find(texture);
        if (it == ctx->textures.end()) return RBX_METAL_ERR_INVALID_ARG;
        if (it->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        mtlTex = it->second.texture;
        queue = ctx->queue;
        mtlDev = ctx->device;
    }

    @autoreleasepool {
        id<MTLBuffer> staging = [mtlDev newBufferWithBytes:pixels
                                                    length:static_cast<NSUInteger>(pixel_bytes)
                                                   options:MTLResourceStorageModeShared];
        if (!staging) return RBX_METAL_ERR_OOM;

        id<MTLCommandBuffer> cmd = [queue commandBuffer];
        if (!cmd) return RBX_METAL_ERR_INTERNAL;
        id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
        if (!blit) return RBX_METAL_ERR_INTERNAL;

        [blit copyFromBuffer:staging
                sourceOffset:0
           sourceBytesPerRow:bytes_per_row
         sourceBytesPerImage:static_cast<NSUInteger>(pixel_bytes)
                  sourceSize:MTLSizeMake(width, height, 1)
                   toTexture:mtlTex
            destinationSlice:slice
            destinationLevel:mip_level
           destinationOrigin:MTLOriginMake(x, y, 0)];
        [blit endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        return cmd.status == MTLCommandBufferStatusCompleted ? RBX_METAL_OK : RBX_METAL_ERR_INTERNAL;
    }
}

rbx_metal_status_t rbx_metal_memory_trim(
    rbx_metal_device_t device,
    int32_t device_available_percent,
    uint64_t *out_reclaimed_bytes) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    uint64_t reclaimed = 0;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        bool critical = device_available_percent >= 0 && device_available_percent <= 10;
        bool constrained = device_available_percent >= 0 && device_available_percent <= 15;
        uint32_t keepEmptyPerClass = critical ? 0u : (constrained ? 1u : 2u);
        uint32_t emptyKept[3] = {0, 0, 0};

        for (auto it = ctx->heaps.begin(); it != ctx->heaps.end();) {
            if (it->second.activeAllocations == 0) {
                uint8_t cls = static_cast<uint8_t>(it->second.heapClass);
                if (cls < 3 && emptyKept[cls] < keepEmptyPerClass) {
                    emptyKept[cls]++;
                    ++it;
                    continue;
                }
                reclaimed += it->second.sizeBytes;
                it = ctx->heaps.erase(it);
            } else {
                ++it;
            }
        }
        ctx->trimPasses++;
        ctx->trimReclaimedBytes += reclaimed;
    }
    if (out_reclaimed_bytes) *out_reclaimed_bytes = reclaimed;
    return RBX_METAL_OK;
}

} // extern "C"
