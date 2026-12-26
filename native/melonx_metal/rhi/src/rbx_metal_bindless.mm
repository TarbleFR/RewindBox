// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"

#include <algorithm>
#include <cfloat>
#include <cmath>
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

bool RemoveHandleSlotMapping(rbx_metal::ResourceArrayRecord &rec, uint64_t handle, uint32_t slotIdx) {
    if (handle == 0ull) return false;
    auto it = rec.handleToSlots.find(handle);
    if (it == rec.handleToSlots.end()) return false;
    auto &slots = it->second;
    for (size_t i = 0u; i < slots.size(); ++i) {
        if (slots[i] == slotIdx) {
            slots[i] = slots.back();
            slots.pop_back();
            break;
        }
    }
    if (slots.empty()) {
        rec.handleToSlots.erase(it);
        return true;
    }
    return false;
}

bool AddHandleSlotMapping(rbx_metal::ResourceArrayRecord &rec, uint64_t handle, uint32_t slotIdx) {
    if (handle == 0ull) return false;
    auto &slots = rec.handleToSlots[handle];
    bool isNew = slots.empty();
    slots.push_back(slotIdx);
    return isNew;
}

void RetainBindlessRefLocked(rbx_metal::DeviceContext *ctx, uint64_t handle, bool isImage) {
    if (!ctx || handle == 0ull) return;
    auto tit = ctx->textures.find(handle);
    if (tit == ctx->textures.end()) return;
    tit->second.bindlessRefCount++;
    tit->second.inBindlessArray = 1u;
    tit->second.everBoundToGpu = true;
    if (isImage) {
        tit->second.everInBindlessImage = true;
    }
    if (tit->second.parentTexHandle != 0u && tit->second.parentTexHandle != handle) {
        auto pit = ctx->textures.find(tit->second.parentTexHandle);
        if (pit != ctx->textures.end()) {
            pit->second.bindlessRefCount++;
            pit->second.inBindlessArray = 1u;
            pit->second.everBoundToGpu = true;
            if (isImage) {
                pit->second.everInBindlessImage = true;
            }
        }
    }
}

void ReleaseBindlessRefLocked(
    rbx_metal::DeviceContext *ctx,
    uint64_t handle,
    uint64_t explicitParentHandle,
    bool skipSelf) {
    if (!ctx || handle == 0ull) return;
    bool hasActive = rbx_metal::HasActiveCmdLocked(ctx);
    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    uint64_t parentHandle = explicitParentHandle;
    if (!skipSelf) {
        auto tit = ctx->textures.find(handle);
        if (tit != ctx->textures.end()) {
            if (parentHandle == 0ull) {
                parentHandle = tit->second.parentTexHandle;
            }
            if (tit->second.bindlessRefCount > 0u) {
                tit->second.bindlessRefCount--;
            }
            tit->second.inBindlessArray = (tit->second.bindlessRefCount > 0u) ? 1u : 0u;
            tit->second.lastUsedCmdSeq = std::max(tit->second.lastUsedCmdSeq, nextSeq);
            if (hasActive) {
                tit->second.lastActiveCmdTag = ctx->activeCmdTag;
            }
        }
    }
    if (parentHandle != 0ull && parentHandle != handle) {
        auto pit = ctx->textures.find(parentHandle);
        if (pit != ctx->textures.end()) {
            if (pit->second.bindlessRefCount > 0u) {
                pit->second.bindlessRefCount--;
            }
            pit->second.inBindlessArray = (pit->second.bindlessRefCount > 0u) ? 1u : 0u;
            if (!skipSelf) {
                pit->second.lastUsedCmdSeq = std::max(pit->second.lastUsedCmdSeq, nextSeq);
                if (hasActive) {
                    pit->second.lastActiveCmdTag = ctx->activeCmdTag;
                }
            }
        }
    }
}

uint32_t GrowSlotVectorSize(size_t currentSize, uint32_t neededIndex, uint32_t maxCount) {
    uint64_t required = static_cast<uint64_t>(neededIndex) + 1ull;
    if (required <= currentSize) {
        return static_cast<uint32_t>(currentSize);
    }
    if (maxCount <= 4096u) {
        return maxCount;
    }
    uint64_t chunked = (required + 4095ull) & ~4095ull;
    uint64_t doubled = static_cast<uint64_t>(currentSize) * 2ull;
    uint64_t grown = std::max(chunked, doubled);
    return static_cast<uint32_t>(std::min<uint64_t>(maxCount, grown));
}

} // namespace

namespace rbx_metal {

void ScrubDestroyedTextureFromResourceArraysLocked(
    DeviceContext *ctx,
    uint64_t textureHandle,
    uint64_t parentTexHandle) {
    if (!ctx || textureHandle == 0ull || ctx->resourceArrays.empty()) {
        return;
    }
    for (auto &kv : ctx->resourceArrays) {
        ResourceArrayRecord &rec = kv.second;
        auto hit = rec.handleToSlots.find(textureHandle);
        if (hit != rec.handleToSlots.end()) {
            uint64_t oldVersion = rec.dataVersion;
            bool syncCombined = (rec.combinedArgBuffer != nil) && (rec.combinedVersion == oldVersion);
            id<MTLTexture> dummyTex = rec.isBuffer
                ? (ctx->dummyTexBuffer ? ctx->dummyTexBuffer : ctx->dummyTexture)
                : ctx->dummyTexture;
            uint64_t dummyId = dummyTex ? ResourceIdToU64([dummyTex gpuResourceID]) : 0ull;
            uint64_t *texWords = rec.texArgBuffer ? static_cast<uint64_t *>([rec.texArgBuffer contents]) : nullptr;
            uint64_t *combWords = syncCombined ? static_cast<uint64_t *>([rec.combinedArgBuffer contents]) : nullptr;

            bool touched = false;
            for (uint32_t i : hit->second) {
                if (i >= rec.count) continue;
                touched = true;
                if (i < rec.slotResources.size()) {
                    rec.slotResources[i] = nil;
                }
                if (i < rec.slotTextureHandles.size()) {
                    rec.slotTextureHandles[i] = 0ull;
                }
                if (i < rec.fallbackTextureHandles.size()) {
                    rec.fallbackTextureHandles[i] = 0ull;
                }
                if (texWords) {
                    texWords[i] = dummyId;
                }
                if (combWords) {
                    combWords[i] = dummyId;
                }
                for (auto &sb : rec.combinedStridedBuffers) {
                    if (sb.buffer != nil && sb.version == oldVersion && i < sb.stride) {
                        uint64_t *cw = static_cast<uint64_t *>([sb.buffer contents]);
                        cw[i] = dummyId;
                    }
                }
            }
            rec.handleToSlots.erase(hit);
            ReleaseBindlessRefLocked(ctx, textureHandle, parentTexHandle, /*skipSelf=*/true);

            if (touched) {
                rec.dataVersion++;
                if (syncCombined) {
                    rec.combinedVersion = rec.dataVersion;
                }
                for (auto &sb : rec.combinedStridedBuffers) {
                    if (sb.buffer != nil && sb.version == oldVersion) {
                        sb.version = rec.dataVersion;
                    }
                }
            }
        }

        if (rec.fallbackHandleRefCount.erase(textureHandle) > 0u) {
            rec.fallbackListDirty = true;
            if (!rec.trackedFallbackHandles.empty()) {
                rec.trackedFallbackHandles.erase(
                    std::remove(rec.trackedFallbackHandles.begin(), rec.trackedFallbackHandles.end(), textureHandle),
                    rec.trackedFallbackHandles.end());
            }
        }

        // Metal 3 trackedResources scrub (empty on Metal 4 so O(1) skipped).
        size_t nTracked = std::min(rec.trackedResources.size(), rec.trackedTextureHandles.size());
        if (nTracked > 0u) {
            size_t dst = 0u;
            for (size_t src = 0u; src < nTracked; ++src) {
                if (rec.trackedTextureHandles[src] == textureHandle) {
                    continue;
                }
                if (dst != src) {
                    rec.trackedResources[dst] = rec.trackedResources[src];
                    rec.trackedTextureHandles[dst] = rec.trackedTextureHandles[src];
                }
                ++dst;
            }
            if (dst < rec.trackedResources.size()) {
                rec.trackedResources.resize(dst);
                rec.trackedTextureHandles.resize(dst);
            }
        }
    }
}

} // namespace rbx_metal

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
        float aniso = std::isfinite(desc->max_anisotropy) ? desc->max_anisotropy : 1.0f;
        sd.maxAnisotropy = std::clamp<NSUInteger>(static_cast<NSUInteger>(std::clamp(aniso, 1.0f, 16.0f) + 0.5f), 1u, 16u);
        float minLod = std::isfinite(desc->min_lod) ? std::max(0.0f, desc->min_lod) : 0.0f;
        float maxLod = std::isfinite(desc->max_lod) ? std::max(desc->max_lod, minLod) : FLT_MAX;
        sd.lodMinClamp = minLod;
        sd.lodMaxClamp = maxLod;
        sd.compareFunction = desc->compare_enable ? ToMetalCompare(desc->compare_func) : MTLCompareFunctionNever;
        sd.supportArgumentBuffers = YES;

        id<MTLSamplerState> sampler = nil;
        @try {
            sampler = [ctx->device newSamplerStateWithDescriptor:sd];
        } @catch (NSException *) {
            sampler = nil;
        }
        if (!sampler) return RBX_METAL_ERR_OOM;

        rbx_metal::SamplerRecord rec;
        rec.sampler = sampler;
        rec.resourceId = ResourceIdToU64([sampler gpuResourceID]);
        uint64_t handle = ctx->samplers.insert(std::move(rec));
        *out_sampler = handle;
        return RBX_METAL_OK;
    }
}

void rbx_metal_sampler_destroy(rbx_metal_device_t device, rbx_metal_sampler_t sampler) {
    if (sampler == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->samplers.find(sampler);
        if (it != ctx->samplers.end()) {
            if (it->second.sampler) {
                rbx_metal::DeferObjectRetirementLocked(ctx, it->second.sampler);
            }
            ctx->samplers.erase(it);
        }
    }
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
        uint64_t slots = static_cast<uint64_t>(count);
        uint64_t bufBytes = slots * sizeof(uint64_t);
        if (bufBytes > rbx_metal::DeviceMaxBufferLengthLocked(ctx)) {
            return RBX_METAL_ERR_OOM;
        }

        uint64_t texHeapId = 0ull;
        id<MTLBuffer> texArgBuf = rbx_metal::AllocateSmallSharedHeapBufferLocked(ctx, bufBytes, &texHeapId);
        if (!texArgBuf) return RBX_METAL_ERR_OOM;

        id<MTLTexture> placeholderTex = is_buffer
            ? (ctx->dummyTexBuffer ? ctx->dummyTexBuffer : ctx->dummyTexture)
            : ctx->dummyTexture;
        uint64_t dummyTexId = ResourceIdToU64([placeholderTex gpuResourceID]);
        uint64_t *words = static_cast<uint64_t *>([texArgBuf contents]);
        for (uint32_t i = 0; i < count; ++i) {
            words[i] = dummyTexId;
        }

        rbx_metal::ResourceArrayRecord rec;
        rec.texArgBuffer = texArgBuf;
        rec.texArgBufferGpuAddr = static_cast<uint64_t>([texArgBuf gpuAddress]);
        rec.texArgHeapId = texHeapId;
        rec.count = count;
        rec.isImage = is_image;
        rec.isBuffer = is_buffer;
        rec.bufferBytes = bufBytes;
        // Keep per-slot tracking vectors sparse/lazy: texArgBuffer & sampArgBuffer already hold the
        // authoritative GPU resource IDs in shared memory, while slotResources/slotTextureHandles/
        // fallbackTextureHandles grow on demand only up to the highest populated non-null slot.
        rec.trackedDirty = false;
        uint64_t handle = ctx->resourceArrays.insert(std::move(rec));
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

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->resourceArrays.find(array);
        if (it == ctx->resourceArrays.end() || !it->second.texArgBuffer) return RBX_METAL_ERR_INVALID_ARG;
        auto &rec = it->second;
        if (start_index > rec.count || count > rec.count - start_index) {
            return RBX_METAL_ERR_INVALID_ARG;
        }

        uint64_t oldVersion = rec.dataVersion;
        id<MTLTexture> dummyTex = rec.isBuffer
            ? (ctx->dummyTexBuffer ? ctx->dummyTexBuffer : ctx->dummyTexture)
            : ctx->dummyTexture;
        uint64_t dummyId = ResourceIdToU64([dummyTex gpuResourceID]);
        uint64_t *texWords = static_cast<uint64_t *>([rec.texArgBuffer contents]);
        bool syncCombined = (rec.combinedArgBuffer != nil) && (rec.combinedVersion == oldVersion);
        uint64_t *combWords = syncCombined ? static_cast<uint64_t *>([rec.combinedArgBuffer contents]) : nullptr;

        bool anyNonNullTex = false;
        bool anySlotChanged = false;
        for (uint32_t i = 0; i < count; ++i) {
            uint32_t slotIdx = start_index + i;
            rbx_metal_texture_t h = textures[i];
            id<MTLResource> curRes = (slotIdx < rec.slotResources.size()) ? rec.slotResources[slotIdx] : nil;
            uint64_t oldSlotHandle = (slotIdx < rec.slotTextureHandles.size()) ? rec.slotTextureHandles[slotIdx] : 0ull;
            uint64_t oldFbHandle = (slotIdx < rec.fallbackTextureHandles.size()) ? rec.fallbackTextureHandles[slotIdx] : 0ull;
            if (h == 0u &&
                curRes == nil &&
                oldSlotHandle == 0ull &&
                oldFbHandle == 0ull &&
                texWords[slotIdx] == dummyId) {
                continue;
            }
            uint64_t rid = dummyId;
            id<MTLResource> slotRes = nil;
            bool isBackingBufferTex = false;
            if (h != 0u) {
                anyNonNullTex = true;
                auto tit = ctx->textures.find(h);
                if (tit != ctx->textures.end() && tit->second.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
                    if (!rbx_metal::HasActiveRenderEncLocked(ctx) && !rbx_metal::HasActiveComputeEncLocked(ctx)) {
                        rbx_metal::SyncTextureBufferIfStaleLocked(ctx, tit->second);
                    }
                    isBackingBufferTex = (tit->second.sourceBufferHandle != 0u);
                    id<MTLTexture> useTex = rec.isImage
                        ? (tit->second.storageWriteTexture ? tit->second.storageWriteTexture : tit->second.texture)
                        : (tit->second.sampledTexture ? tit->second.sampledTexture : tit->second.texture);
                    MTLTextureUsage useUsage = rec.isImage
                        ? tit->second.storageWriteTexUsage
                        : tit->second.sampledTextureUsage;
                    uint64_t recRid = rec.isImage
                        ? tit->second.storageWriteGpuResourceId
                        : tit->second.sampledGpuResourceId;
                    MTLTextureUsage reqMask = rec.isImage
                        ? (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
                        : MTLTextureUsageShaderRead;
                    if (useTex && (useUsage & reqMask) != 0) {
                        rid = recRid != 0ull ? recRid : ResourceIdToU64([useTex gpuResourceID]);
                        slotRes = useTex;
                    }
                }
            }
            if (curRes != slotRes) {
                if (slotRes != nil && slotIdx >= rec.slotResources.size()) {
                    rec.slotResources.resize(GrowSlotVectorSize(rec.slotResources.size(), slotIdx, rec.count), nil);
                }
                if (slotIdx < rec.slotResources.size()) {
                    rec.slotResources[slotIdx] = slotRes;
                }
                rec.trackedDirty = true;
                anySlotChanged = true;
            }
            uint64_t newSlotHandle = (slotRes != nil) ? h : 0ull;
            if (oldSlotHandle != newSlotHandle) {
                if (RemoveHandleSlotMapping(rec, oldSlotHandle, slotIdx)) {
                    ReleaseBindlessRefLocked(ctx, oldSlotHandle, 0ull, /*skipSelf=*/false);
                }
                if (AddHandleSlotMapping(rec, newSlotHandle, slotIdx)) {
                    RetainBindlessRefLocked(ctx, newSlotHandle, rec.isImage != 0u);
                }
                if (newSlotHandle != 0ull && slotIdx >= rec.slotTextureHandles.size()) {
                    rec.slotTextureHandles.resize(GrowSlotVectorSize(rec.slotTextureHandles.size(), slotIdx, rec.count), 0ull);
                }
                if (slotIdx < rec.slotTextureHandles.size()) {
                    rec.slotTextureHandles[slotIdx] = newSlotHandle;
                }
                anySlotChanged = true;
            }
            uint64_t newFbHandle =
                (slotRes != nil && (rec.isBuffer || isBackingBufferTex || [static_cast<id<MTLTexture>>(slotRes) textureType] == MTLTextureTypeTextureBuffer))
                ? h
                : 0ull;
            if (oldFbHandle != newFbHandle) {
                if (oldFbHandle != 0ull) {
                    auto fbit = rec.fallbackHandleRefCount.find(oldFbHandle);
                    if (fbit != rec.fallbackHandleRefCount.end()) {
                        if (fbit->second <= 1u) {
                            rec.fallbackHandleRefCount.erase(fbit);
                        } else {
                            fbit->second--;
                        }
                    }
                }
                if (newFbHandle != 0ull) {
                    rec.fallbackHandleRefCount[newFbHandle]++;
                    if (slotIdx >= rec.fallbackTextureHandles.size()) {
                        rec.fallbackTextureHandles.resize(GrowSlotVectorSize(rec.fallbackTextureHandles.size(), slotIdx, rec.count), 0ull);
                    }
                }
                if (slotIdx < rec.fallbackTextureHandles.size()) {
                    rec.fallbackTextureHandles[slotIdx] = newFbHandle;
                }
                rec.fallbackListDirty = true;
                rec.trackedDirty = true;
                anySlotChanged = true;
            }
            if (texWords[slotIdx] != rid) {
                texWords[slotIdx] = rid;
                if (combWords) combWords[slotIdx] = rid;
                for (auto &sb : rec.combinedStridedBuffers) {
                    if (sb.buffer != nil && sb.version == oldVersion && slotIdx < sb.stride) {
                        uint64_t *cw = static_cast<uint64_t *>([sb.buffer contents]);
                        cw[slotIdx] = rid;
                    }
                }
                anySlotChanged = true;
            }
        }
        if (anyNonNullTex) {
            rec.hasTextures = 1u;
            uint32_t endIdx = start_index + count;
            if (endIdx > rec.maxPopulatedSlotEnd) {
                rec.maxPopulatedSlotEnd = std::min(endIdx, rec.count);
            }
        }
        if (anySlotChanged) {
            rec.dataVersion++;
            if (syncCombined) {
                rec.combinedVersion = rec.dataVersion;
            }
            for (auto &sb : rec.combinedStridedBuffers) {
                if (sb.buffer != nil && sb.version == oldVersion) {
                    sb.version = rec.dataVersion;
                }
            }
        }
        return RBX_METAL_OK;
    }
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

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->resourceArrays.find(array);
        if (it == ctx->resourceArrays.end()) return RBX_METAL_ERR_INVALID_ARG;
        auto &rec = it->second;
        if (rec.isImage || start_index > rec.count || count > rec.count - start_index) {
            return RBX_METAL_ERR_INVALID_ARG;
        }

        uint64_t oldVersion = rec.dataVersion;

        bool anyNonNullSamp = false;
        for (uint32_t i = 0; i < count; ++i) {
            if (samplers[i] != 0u) {
                anyNonNullSamp = true;
                break;
            }
        }

        uint64_t dummyId = ResourceIdToU64([ctx->dummySampler gpuResourceID]);
        if (!rec.sampArgBuffer && !anyNonNullSamp) {
            return RBX_METAL_OK;
        }
        bool createdSampBuf = false;
        if (!rec.sampArgBuffer && anyNonNullSamp) {
            uint64_t sBytes = static_cast<uint64_t>(rec.count) * sizeof(uint64_t);
            uint64_t sampHeapId = 0ull;
            rec.sampArgBuffer = rbx_metal::AllocateSmallSharedHeapBufferLocked(ctx, sBytes, &sampHeapId);
            if (!rec.sampArgBuffer) return RBX_METAL_ERR_OOM;
            rec.sampArgHeapId = sampHeapId;
            rec.sampArgBufferGpuAddr = static_cast<uint64_t>([rec.sampArgBuffer gpuAddress]);
            uint64_t *sw = static_cast<uint64_t *>([rec.sampArgBuffer contents]);
            for (uint32_t k = 0; k < rec.count; ++k) sw[k] = dummyId;
            rec.bufferBytes += sBytes;
            ctx->argumentBuffersBytes += sBytes;
            createdSampBuf = true;
        }

        if (anyNonNullSamp) {
            rec.hasSamplers = 1u;
        }
        uint64_t *sampWords = static_cast<uint64_t *>([rec.sampArgBuffer contents]);
        bool syncCombined = (rec.combinedArgBuffer != nil) && (rec.combinedVersion == oldVersion);
        uint64_t *combWords = syncCombined ? static_cast<uint64_t *>([rec.combinedArgBuffer contents]) : nullptr;

        bool anySlotChanged = createdSampBuf;
        for (uint32_t i = 0; i < count; ++i) {
            uint32_t slotIdx = start_index + i;
            rbx_metal_sampler_t h = samplers[i];
            if (h == 0u && sampWords[slotIdx] == dummyId) {
                continue;
            }
            uint64_t rid = dummyId;
            if (h != 0u) {
                auto sit = ctx->samplers.find(h);
                if (sit != ctx->samplers.end() && sit->second.sampler) {
                    rid = sit->second.resourceId;
                }
            }
            if (sampWords[slotIdx] != rid) {
                sampWords[slotIdx] = rid;
                if (combWords) combWords[rec.count + slotIdx] = rid;
                for (auto &sb : rec.combinedStridedBuffers) {
                    if (sb.buffer != nil && sb.version == oldVersion && slotIdx < sb.stride) {
                        uint64_t *cw = static_cast<uint64_t *>([sb.buffer contents]);
                        cw[sb.stride + slotIdx] = rid;
                    }
                }
                anySlotChanged = true;
            }
        }
        if (anySlotChanged) {
            rec.dataVersion++;
            if (syncCombined) {
                rec.combinedVersion = rec.dataVersion;
            }
            for (auto &sb : rec.combinedStridedBuffers) {
                if (sb.buffer != nil && sb.version == oldVersion) {
                    sb.version = rec.dataVersion;
                }
            }
        }
        return RBX_METAL_OK;
    }
}

void rbx_metal_resource_array_destroy(
    rbx_metal_device_t device,
    rbx_metal_resource_array_t array) {
    if (array == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->resourceArrays.find(array);
        if (it == ctx->resourceArrays.end()) return;
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        uint64_t committedSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire);
        bool m4Busy = ctx->useMetal4Commands && !rbx_metal::IsMetal4QueueIdleLocked(ctx);
        bool inUse = rbx_metal::HasActiveCmdLocked(ctx) ||
                     rbx_metal::HasPendingPreloadLocked(ctx) ||
                     (completedSeq < committedSeq) ||
                     m4Busy;
        if (it->second.texArgBuffer) {
            rbx_metal::ReleaseHeapOrResidencyBufferLocked(
                ctx, it->second.texArgBuffer, it->second.texArgHeapId,
                static_cast<uint64_t>([it->second.texArgBuffer length]), inUse);
        }
        if (it->second.sampArgBuffer) {
            rbx_metal::ReleaseHeapOrResidencyBufferLocked(
                ctx, it->second.sampArgBuffer, it->second.sampArgHeapId,
                static_cast<uint64_t>([it->second.sampArgBuffer length]), inUse);
        }
        if (it->second.combinedArgBuffer) {
            rbx_metal::ReleaseHeapOrResidencyBufferLocked(
                ctx, it->second.combinedArgBuffer, it->second.combinedArgHeapId,
                static_cast<uint64_t>([it->second.combinedArgBuffer length]), inUse);
        }
        for (const auto &sb : it->second.combinedStridedBuffers) {
            if (sb.buffer) {
                rbx_metal::ReleaseHeapOrResidencyBufferLocked(
                    ctx, sb.buffer, sb.heapId,
                    static_cast<uint64_t>([sb.buffer length]), inUse);
            }
        }
        for (const auto &kv : it->second.handleToSlots) {
            ReleaseBindlessRefLocked(ctx, kv.first, 0ull, /*skipSelf=*/false);
        }
        it->second.handleToSlots.clear();
        ctx->argumentBuffersBytes -= std::min(ctx->argumentBuffersBytes, it->second.bufferBytes);
        ctx->resourceArrays.erase(it);
    }
}

} // extern "C"
