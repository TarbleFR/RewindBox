// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"

#include <algorithm>
#include <cstring>

static_assert(sizeof(MTLResourceID) == sizeof(uint64_t), "MTLResourceID must be 64-bit");

namespace {

MTLSamplerMinMagFilter ToMetalMinMag(uint32_t f) {
    return f != 0u ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
}

MTLSamplerMipFilter ToMetalMip(uint32_t f) {
    switch (f) {
        case 1u:  return MTLSamplerMipFilterNearest;
        case 2u:  return MTLSamplerMipFilterLinear;
        default:  return MTLSamplerMipFilterNotMipmapped;
    }
}

MTLSamplerAddressMode ToMetalAddress(uint32_t mode) {
    switch (mode) {
        case 1u: return MTLSamplerAddressModeMirrorClampToEdge;
        case 2u: return MTLSamplerAddressModeRepeat;
        case 3u: return MTLSamplerAddressModeMirrorRepeat;
        case 4u: return MTLSamplerAddressModeClampToBorderColor;
        default: return MTLSamplerAddressModeClampToEdge;
    }
}

MTLSamplerBorderColor ToMetalBorderColor(uint32_t c) {
    switch (c) {
        case 1u:  return MTLSamplerBorderColorOpaqueBlack;
        case 2u:  return MTLSamplerBorderColorOpaqueWhite;
        default:  return MTLSamplerBorderColorTransparentBlack;
    }
}

MTLCompareFunction ToMetalCompare(uint32_t fn) {
    switch (fn) {
        case 0u: return MTLCompareFunctionNever;
        case 1u: return MTLCompareFunctionLess;
        case 2u: return MTLCompareFunctionEqual;
        case 3u: return MTLCompareFunctionLessEqual;
        case 4u: return MTLCompareFunctionGreater;
        case 5u: return MTLCompareFunctionNotEqual;
        case 6u: return MTLCompareFunctionGreaterEqual;
        default: return MTLCompareFunctionAlways;
    }
}

uint64_t ResourceIdToU64(MTLResourceID rid) {
    uint64_t val = 0;
    std::memcpy(&val, &rid, sizeof(val));
    return val;
}

} // namespace

extern "C" {

rbx_metal_status_t rbx_metal_sampler_create(
    rbx_metal_device_t device,
    const rbx_metal_sampler_desc_t *desc,
    rbx_metal_sampler_t *out_sampler) {
    if (!desc || !out_sampler) return RBX_METAL_ERR_INVALID_ARG;
    *out_sampler = 0;

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
        sd.minFilter = ToMetalMinMag(desc->min_filter);
        sd.magFilter = ToMetalMinMag(desc->mag_filter);
        sd.mipFilter = ToMetalMip(desc->mip_filter);
        sd.sAddressMode = ToMetalAddress(desc->address_u);
        sd.tAddressMode = ToMetalAddress(desc->address_v);
        sd.rAddressMode = ToMetalAddress(desc->address_w);
        sd.borderColor = ToMetalBorderColor(desc->border_color);
        sd.maxAnisotropy = std::clamp<NSUInteger>(static_cast<NSUInteger>(desc->max_anisotropy + 0.5f), 1u, 16u);
        sd.lodMinClamp = std::max(0.0f, desc->min_lod);
        sd.lodMaxClamp = desc->max_lod > desc->min_lod ? desc->max_lod : FLT_MAX;
        sd.compareFunction = desc->compare_enable ? ToMetalCompare(desc->compare_func) : MTLCompareFunctionNever;
        sd.supportArgumentBuffers = YES;

        id<MTLSamplerState> sampler = [ctx->device newSamplerStateWithDescriptor:sd];
        if (!sampler) return RBX_METAL_ERR_OOM;

        uint64_t handle = ctx->nextHandle++;
        rbx_metal::SamplerRecord rec;
        rec.sampler = sampler;
        rec.resourceId = ResourceIdToU64([sampler gpuResourceID]);
        ctx->samplers.emplace(handle, rec);
        *out_sampler = handle;
        return RBX_METAL_OK;
    }
}

void rbx_metal_sampler_destroy(rbx_metal_device_t device, rbx_metal_sampler_t sampler) {
    if (sampler == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    ctx->samplers.erase(sampler);
}

rbx_metal_status_t rbx_metal_resource_array_create(
    rbx_metal_device_t device,
    uint32_t count,
    uint8_t is_image,
    uint8_t is_buffer,
    rbx_metal_resource_array_t *out_array) {
    if (!out_array || count == 0u) return RBX_METAL_ERR_INVALID_ARG;
    *out_array = 0;

    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        uint64_t slots = is_image ? static_cast<uint64_t>(count) : static_cast<uint64_t>(count) * 2ull;
        uint64_t bufBytes = slots * sizeof(uint64_t);
        if (bufBytes > static_cast<uint64_t>([ctx->device maxBufferLength])) {
            return RBX_METAL_ERR_OOM;
        }

        id<MTLBuffer> argBuf = [ctx->device newBufferWithLength:static_cast<NSUInteger>(bufBytes)
                                                       options:MTLResourceStorageModeShared];
        if (!argBuf) return RBX_METAL_ERR_OOM;

        uint64_t dummyTexId = ResourceIdToU64([ctx->dummyTexture gpuResourceID]);
        uint64_t dummySampId = ResourceIdToU64([ctx->dummySampler gpuResourceID]);
        uint64_t *words = static_cast<uint64_t *>([argBuf contents]);
        for (uint32_t i = 0; i < count; ++i) {
            words[i] = dummyTexId;
        }
        if (!is_image) {
            for (uint32_t i = 0; i < count; ++i) {
                words[count + i] = dummySampId;
            }
        }

        rbx_metal::TrackResidencyResourceLocked(ctx, argBuf);

        uint64_t handle = ctx->nextHandle++;
        rbx_metal::ResourceArrayRecord rec;
        rec.argBuffer = argBuf;
        rec.count = count;
        rec.isImage = is_image;
        rec.isBuffer = is_buffer;
        rec.bufferBytes = bufBytes;
        ctx->resourceArrays.emplace(handle, std::move(rec));
        ctx->argumentBuffersBytes += bufBytes;
        rbx_metal::UpdatePeakAllocated(ctx);
        *out_array = handle;
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_resource_array_set_textures(
    rbx_metal_device_t device,
    rbx_metal_resource_array_t array,
    uint32_t start_index,
    uint32_t count,
    const rbx_metal_texture_t *textures) {
    if (!textures || count == 0u) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    std::lock_guard<std::mutex> lock(ctx->mutex);
    auto it = ctx->resourceArrays.find(array);
    if (it == ctx->resourceArrays.end() || !it->second.argBuffer) return RBX_METAL_ERR_INVALID_ARG;
    auto &rec = it->second;
    if (start_index > rec.count || count > rec.count - start_index) {
        return RBX_METAL_ERR_INVALID_ARG;
    }

    uint64_t dummyId = ResourceIdToU64([ctx->dummyTexture gpuResourceID]);
    uint64_t *words = static_cast<uint64_t *>([rec.argBuffer contents]);
    for (uint32_t i = 0; i < count; ++i) {
        rbx_metal_texture_t h = textures[i];
        if (h == 0u) {
            words[start_index + i] = dummyId;
            continue;
        }
        auto tit = ctx->textures.find(h);
        if (tit != ctx->textures.end() && tit->second.texture &&
            tit->second.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
            words[start_index + i] = ResourceIdToU64([tit->second.texture gpuResourceID]);
            if (!ctx->residencySet && rec.trackedResources.size() < 4096u) {
                rec.trackedResources.push_back(tit->second.texture);
            }
        } else {
            words[start_index + i] = dummyId;
        }
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_resource_array_set_samplers(
    rbx_metal_device_t device,
    rbx_metal_resource_array_t array,
    uint32_t start_index,
    uint32_t count,
    const rbx_metal_sampler_t *samplers) {
    if (!samplers || count == 0u) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    std::lock_guard<std::mutex> lock(ctx->mutex);
    auto it = ctx->resourceArrays.find(array);
    if (it == ctx->resourceArrays.end() || !it->second.argBuffer) return RBX_METAL_ERR_INVALID_ARG;
    auto &rec = it->second;
    if (rec.isImage || start_index > rec.count || count > rec.count - start_index) {
        return RBX_METAL_ERR_INVALID_ARG;
    }

    uint64_t dummyId = ResourceIdToU64([ctx->dummySampler gpuResourceID]);
    uint64_t *words = static_cast<uint64_t *>([rec.argBuffer contents]);
    for (uint32_t i = 0; i < count; ++i) {
        rbx_metal_sampler_t h = samplers[i];
        if (h == 0u) {
            words[rec.count + start_index + i] = dummyId;
            continue;
        }
        auto sit = ctx->samplers.find(h);
        words[rec.count + start_index + i] =
            (sit != ctx->samplers.end() && sit->second.sampler) ? sit->second.resourceId : dummyId;
    }
    return RBX_METAL_OK;
}

void rbx_metal_resource_array_destroy(
    rbx_metal_device_t device,
    rbx_metal_resource_array_t array) {
    if (array == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    auto it = ctx->resourceArrays.find(array);
    if (it == ctx->resourceArrays.end()) return;
    if (it->second.argBuffer) {
        rbx_metal::UntrackResidencyResourceLocked(ctx, it->second.argBuffer);
    }
    ctx->argumentBuffersBytes -= std::min(ctx->argumentBuffersBytes, it->second.bufferBytes);
    ctx->resourceArrays.erase(it);
}

} // extern "C"
