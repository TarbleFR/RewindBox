// Copyright 2026 RewindBox
// Licensed under GPLv3 or any later version.

#include "rbx_metal_internal.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>

namespace rbx_metal {

void TrackResidencyResourceLocked(DeviceContext *ctx, id allocation) {
    if (!ctx || !allocation) return;
    if (@available(iOS 18.0, macOS 15.0, *)) {
        if (ctx->residencySet) {
            const void *key = (__bridge const void *)allocation;
            uint32_t &refCount = ctx->residencyRefcounts[key];
            refCount++;
            if (refCount == 1u) {
                id<MTLResidencySet> rset = (id<MTLResidencySet>)ctx->residencySet;
                [rset addAllocation:(id<MTLAllocation>)allocation];
                ctx->residencyHasAdditions = true;
            }
        }
    }
}

void UntrackResidencyResourceLocked(DeviceContext *ctx, id allocation, uint64_t bytes) {
    if (!ctx || !allocation) return;
    if (@available(iOS 18.0, macOS 15.0, *)) {
        if (ctx->residencySet) {
            const void *key = (__bridge const void *)allocation;
            auto it = ctx->residencyRefcounts.find(key);
            if (it != ctx->residencyRefcounts.end()) {
                if (it->second > 1u) {
                    it->second--;
                    return;
                }
                ctx->residencyRefcounts.erase(it);
            }
            uint64_t retireSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            DeferredResidencyRemoval rem;
            rem.allocation = allocation;
            rem.bytes = bytes;
            rem.retireSeq = retireSeq;
            ctx->deferredResidencyRemovals.push_back(std::move(rem));
        }
    }
}

void CommitResidencyIfNeededLocked(DeviceContext *ctx, bool forceCommit) {
    if (!ctx) return;
    if (@available(iOS 18.0, macOS 15.0, *)) {
        if (!ctx->residencySet) return;
        id<MTLResidencySet> rset = (id<MTLResidencySet>)ctx->residencySet;
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        bool destroyed = ctx->asyncState && ctx->asyncState->destroyed.load(std::memory_order_acquire);

        while (!ctx->deferredResidencyRemovals.empty()) {
            const auto &front = ctx->deferredResidencyRemovals.front();
            if (!destroyed && front.retireSeq > completedSeq) {
                break;
            }
            if (front.allocation) {
                const void *key = (__bridge const void *)front.allocation;
                if (ctx->residencyRefcounts.find(key) == ctx->residencyRefcounts.end()) {
                    [rset removeAllocation:(id<MTLAllocation>)front.allocation];
                }
            }
            ctx->residencyPendingRemovedBytes += front.bytes;
            ctx->residencyPendingRemovedCount++;
            ctx->deferredResidencyRemovals.pop_front();
        }

        constexpr uint64_t kRemovalCommitBytesThreshold = 2ull * 1024ull * 1024ull;
        constexpr uint32_t kRemovalCommitCountThreshold = 48u;
        constexpr uint32_t kRemovalCommitCadence = 60u;

        bool hasPendingChanges = ctx->residencyHasAdditions || ctx->residencyPendingRemovedCount > 0u;
        bool needCommit =
            (forceCommit && hasPendingChanges) ||
            ctx->residencyHasAdditions ||
            ctx->residencyPendingRemovedBytes >= kRemovalCommitBytesThreshold ||
            ctx->residencyPendingRemovedCount >= kRemovalCommitCountThreshold ||
            (ctx->residencyPendingRemovedCount > 0u && ctx->residencyCommitsSinceRemoval >= kRemovalCommitCadence);

        if (needCommit) {
            [rset commit];
            ctx->residencyHasAdditions = false;
            ctx->residencyPendingRemovedBytes = 0u;
            ctx->residencyPendingRemovedCount = 0u;
            ctx->residencyCommitsSinceRemoval = 0u;
        } else if (ctx->residencyPendingRemovedCount > 0u) {
            ctx->residencyCommitsSinceRemoval++;
        }
    }
}

void EndActiveEncodersLocked(DeviceContext *ctx) {
    bool hadEncoder = (ctx->renderEnc != nil || ctx->computeEnc != nil || ctx->blitEnc != nil);
    if (ctx->renderEnc) {
        [ctx->renderEnc endEncoding];
        ctx->renderEnc = nil;
        ctx->boundRenderPso = nil;
        ctx->activeRenderWidth = 0u;
        ctx->activeRenderHeight = 0u;
        ctx->activeRenderPassHasVisibilityBuffer = false;
        for (uint32_t i = 0u; i < 8u; ++i) {
            ctx->activeColorFormats[i] = MTLPixelFormatInvalid;
            ctx->activeColorHandles[i] = 0u;
            ctx->activeColorSlices[i] = 0u;
            ctx->activeColorMips[i] = 0u;
        }
        ctx->activeColorCount = 0u;
        ctx->activeDepthFormat = MTLPixelFormatInvalid;
        ctx->activeStencilFormat = MTLPixelFormatInvalid;
        ctx->activeSampleCount = 1u;
        ctx->activeDepthHandle = 0u;
        ctx->activeDepthSlice = 0u;
        ctx->activeDepthMip = 0u;
        ctx->activeStencilHandle = 0u;
        ctx->activeStencilSlice = 0u;
        ctx->activeStencilMip = 0u;
        ctx->lastBoundDsState = nil;
        ctx->lastViewportCount = 0u;
        ctx->lastScissorCount = 0u;
        ctx->boundRenderReqVertMask = 0u;
        ctx->boundRenderReqFragMask = 0u;
        ctx->boundVertexBufMask = 0u;
        ctx->boundFragmentBufMask = 0u;
        ctx->encoderUsedResMask.clear();
        for (int st = 0; st < 2; ++st) {
            ctx->activeRenderWriteBuffers[st].clear();
            ctx->activeRenderDirtyFallbacks[st].clear();
            ctx->activeRenderBindlessDirtyFallbacks[st].clear();
        }
    }
    if (ctx->computeEnc) {
        [ctx->computeEnc endEncoding];
        ctx->computeEnc = nil;
        ctx->boundComputePso = nil;
        ctx->boundComputeReqBufMask = 0u;
        ctx->boundComputeBufMask = 0u;
        ctx->encoderUsedResMask.clear();
        ctx->activeComputeWriteBuffers.clear();
        ctx->activeComputeDirtyFallbacks.clear();
        ctx->activeComputeBindlessDirtyFallbacks.clear();
    }
    if (ctx->blitEnc) {
        [ctx->blitEnc endEncoding];
        ctx->blitEnc = nil;
    }
    if (hadEncoder) {
        ctx->encoderUseEpoch++;
        if (ctx->encoderUseEpoch == 0u) {
            ctx->encoderUseEpoch = 1u;
            for (auto &kv : ctx->buffers) kv.second.encUseEpoch = 0u;
            for (auto &kv : ctx->textures) kv.second.encUseEpoch = 0u;
            for (uint32_t i = 0u; i < 12u; ++i) ctx->dummyEncUseEpoch[i] = 0u;
        }
    }
}

void AdvanceCompletedPreloadTag(const std::shared_ptr<AsyncDeviceState> &state, uint64_t tag) {
    if (!state || tag == 0ull) return;
    uint64_t prev = state->completedPreloadTag.load(std::memory_order_relaxed);
    while (tag > prev &&
           !state->completedPreloadTag.compare_exchange_weak(
               prev, tag, std::memory_order_release)) {
    }
}

void ReclaimCompletedRingChunksLocked(DeviceContext *ctx, bool forceAll) {
    if (!ctx) return;
    uint64_t completedSeq = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
    uint64_t completedPreload = ctx->completedPreloadTag;
    if (ctx->asyncState) {
        completedPreload = std::max(
            completedPreload,
            ctx->asyncState->completedPreloadTag.load(std::memory_order_acquire));
    }

    while (!ctx->argRingRetired.empty()) {
        const auto &front = ctx->argRingRetired.front();
        if (!forceAll && front.retireSeq > completedSeq) {
            break;
        }
        id<MTLBuffer> b = front.buffer;
        ctx->argRingRetired.pop_front();
        if (!b) continue;
        uint64_t len = static_cast<uint64_t>([b length]);
        if (!forceAll && len <= kArgRingChunkBytes && ctx->argRingFree.size() < kMaxArgRingPoolChunks) {
            ctx->argRingFree.push_back(b);
        } else {
            UntrackResidencyResourceLocked(ctx, b, len);
        }
    }

    while (!ctx->uploadRingRetired.empty()) {
        const auto &front = ctx->uploadRingRetired.front();
        if (!forceAll &&
            (front.retireSeq > completedSeq ||
             (front.preloadTag != 0ull && front.preloadTag > completedPreload))) {
            break;
        }
        id<MTLBuffer> b = front.buffer;
        ctx->uploadRingRetired.pop_front();
        if (!b) continue;
        uint64_t len = static_cast<uint64_t>([b length]);
        if (!forceAll && len <= kUploadRingChunkBytes && ctx->uploadRingFree.size() < kMaxUploadRingPoolChunks) {
            ctx->uploadRingFree.push_back(b);
        } else {
            UntrackResidencyResourceLocked(ctx, b, len);
        }
    }
}

void NoteRingChunksCommittedLocked(DeviceContext *ctx, uint64_t cmdSeq) {
    if (!ctx || cmdSeq == 0ull) return;
    if (ctx->argRingActive && ctx->argRingActiveDirty) {
        ctx->argRingActiveLastSeq = cmdSeq;
        ctx->argRingActiveDirty = false;
    }
    if (ctx->uploadRingActive && ctx->uploadRingActiveDirty) {
        ctx->uploadRingActiveLastSeq = cmdSeq;
        ctx->uploadRingActiveDirty = false;
    }
    ReclaimCompletedRingChunksLocked(ctx, false);
}

void ReleaseRingPoolsLocked(
    DeviceContext *ctx,
    size_t keepFreeCount,
    bool includeActive,
    bool markRemainingVolatile,
    uint64_t *outReclaimedBytes) {
    if (!ctx) return;
    uint64_t reclaimed = 0ull;
    ReclaimCompletedRingChunksLocked(ctx, includeActive);

    if (includeActive) {
        if (ctx->argRingActive) {
            id<MTLBuffer> b = ctx->argRingActive;
            uint64_t len = ctx->argRingActiveLen;
            ctx->argRingActive = nil;
            ctx->argRingActiveLen = 0;
            ctx->argRingActivePtr = nullptr;
            ctx->argRingActiveGpuAddr = 0;
            ctx->argRingOffset = 0;
            ctx->argRingActiveLastSeq = 0;
            ctx->argRingActiveDirty = false;
            if (len <= kArgRingChunkBytes && ctx->argRingFree.size() < keepFreeCount) {
                ctx->argRingFree.push_back(b);
            } else {
                UntrackResidencyResourceLocked(ctx, b, len);
                reclaimed += len;
            }
        }
        if (ctx->uploadRingActive) {
            id<MTLBuffer> b = ctx->uploadRingActive;
            uint64_t len = ctx->uploadRingActiveLen;
            ctx->uploadRingActive = nil;
            ctx->uploadRingActiveLen = 0;
            ctx->uploadRingActivePtr = nullptr;
            ctx->uploadRingActiveGpuAddr = 0;
            ctx->uploadRingOffset = 0;
            ctx->uploadRingActiveLastSeq = 0;
            ctx->uploadRingActivePreloadTag = 0;
            ctx->uploadRingActiveDirty = false;
            if (len <= kUploadRingChunkBytes && ctx->uploadRingFree.size() < keepFreeCount) {
                ctx->uploadRingFree.push_back(b);
            } else {
                UntrackResidencyResourceLocked(ctx, b, len);
                reclaimed += len;
            }
        }
    }

    while (ctx->argRingFree.size() > keepFreeCount) {
        id<MTLBuffer> b = ctx->argRingFree.back();
        ctx->argRingFree.pop_back();
        if (b) {
            uint64_t len = static_cast<uint64_t>([b length]);
            if (ctx->argRingFreeVolatile) {
                [b setPurgeableState:MTLPurgeableStateNonVolatile];
            }
            UntrackResidencyResourceLocked(ctx, b, len);
            reclaimed += len;
        }
    }
    while (ctx->uploadRingFree.size() > keepFreeCount) {
        id<MTLBuffer> b = ctx->uploadRingFree.back();
        ctx->uploadRingFree.pop_back();
        if (b) {
            uint64_t len = static_cast<uint64_t>([b length]);
            if (ctx->uploadRingFreeVolatile) {
                [b setPurgeableState:MTLPurgeableStateNonVolatile];
            }
            UntrackResidencyResourceLocked(ctx, b, len);
            reclaimed += len;
        }
    }

    if (markRemainingVolatile) {
        for (id<MTLBuffer> b : ctx->argRingFree) {
            if (b) [b setPurgeableState:MTLPurgeableStateVolatile];
        }
        if (!ctx->argRingFree.empty()) ctx->argRingFreeVolatile = true;
        for (id<MTLBuffer> b : ctx->uploadRingFree) {
            if (b) [b setPurgeableState:MTLPurgeableStateVolatile];
        }
        if (!ctx->uploadRingFree.empty()) ctx->uploadRingFreeVolatile = true;
    } else {
        if (ctx->argRingFree.empty()) ctx->argRingFreeVolatile = false;
        if (ctx->uploadRingFree.empty()) ctx->uploadRingFreeVolatile = false;
    }

    if (outReclaimedBytes) {
        *outReclaimedBytes += reclaimed;
    }
}

bool AllocateArgSpaceLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t alignBytes,
    id<MTLBuffer> *outBuf,
    uint64_t *outOffset) {
    if (!ctx || !ctx->asyncState || !outBuf || !outOffset || sizeBytes == 0u) return false;
    uint64_t align = std::max<uint64_t>(alignBytes, 16ull);
    uint64_t alignedOff = (ctx->argRingOffset + align - 1ull) & ~(align - 1ull);
    // Fast path: bump-allocate linearly across multiple command buffers without per-CB retirement
    // or purgeable state transitions (disjoint byte ranges never alias on unified memory).
    if (ctx->argRingActive && alignedOff + sizeBytes <= ctx->argRingActiveLen) {
        *outBuf = ctx->argRingActive;
        *outOffset = alignedOff;
        ctx->argRingOffset = alignedOff + sizeBytes;
        ctx->argRingActiveDirty = true;
        return true;
    }

    if (ctx->argRingActive) {
        uint64_t retireSeq = ctx->argRingActiveDirty
            ? (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1ull)
            : ctx->argRingActiveLastSeq;
        ctx->argRingRetired.push_back(RingRetiredChunk{ctx->argRingActive, retireSeq, 0ull});
        ctx->argRingActive = nil;
        ctx->argRingActiveLen = 0;
        ctx->argRingActivePtr = nullptr;
        ctx->argRingActiveGpuAddr = 0;
        ctx->argRingOffset = 0;
        ctx->argRingActiveLastSeq = 0;
        ctx->argRingActiveDirty = false;
    }
    alignedOff = 0u;
    ReclaimCompletedRingChunksLocked(ctx, false);

    id<MTLBuffer> chosen = nil;
    while (!ctx->argRingFree.empty()) {
        size_t foundIdx = SIZE_MAX;
        for (size_t i = 0; i < ctx->argRingFree.size(); ++i) {
            if (static_cast<uint64_t>([ctx->argRingFree[i] length]) >= sizeBytes) {
                foundIdx = i;
                break;
            }
        }
        if (foundIdx == SIZE_MAX) break;
        id<MTLBuffer> cand = ctx->argRingFree[foundIdx];
        ctx->argRingFree.erase(ctx->argRingFree.begin() + static_cast<ptrdiff_t>(foundIdx));
        if (!ctx->argRingFreeVolatile ||
            [cand setPurgeableState:MTLPurgeableStateNonVolatile] != MTLPurgeableStateEmpty) {
            chosen = cand;
            break;
        }
        UntrackResidencyResourceLocked(ctx, cand, static_cast<uint64_t>([cand length]));
    }
    if (ctx->argRingFree.empty()) {
        ctx->argRingFreeVolatile = false;
    }
    if (!chosen) {
        uint64_t chunkLen = std::max<uint64_t>(kArgRingChunkBytes, sizeBytes);
        chosen = [ctx->device newBufferWithLength:static_cast<NSUInteger>(chunkLen)
                                         options:MTLResourceStorageModeShared];
        if (!chosen) return false;
        TrackResidencyResourceLocked(ctx, chosen);
    }
    ctx->argRingActive = chosen;
    ctx->argRingActiveLen = static_cast<uint64_t>([chosen length]);
    ctx->argRingActivePtr = static_cast<uint8_t *>([chosen contents]);
    ctx->argRingActiveGpuAddr = [chosen gpuAddress];
    ctx->argRingActiveLastSeq = 0;
    ctx->argRingActiveDirty = true;

    *outBuf = ctx->argRingActive;
    *outOffset = alignedOff;
    ctx->argRingOffset = alignedOff + sizeBytes;
    return true;
}

bool AllocateUploadSpaceLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t alignBytes,
    id<MTLBuffer> *outBuf,
    uint64_t *outOffset) {
    if (!ctx || !ctx->asyncState || !outBuf || !outOffset || sizeBytes == 0u) return false;
    uint64_t align = std::max<uint64_t>(alignBytes, 16ull);
    uint64_t alignedOff = (ctx->uploadRingOffset + align - 1ull) & ~(align - 1ull);
    // Fast path: bump-allocate linearly across multiple command buffers while keeping hot chunks
    // non-volatile and residency-tracked (eliminates per-CB purgeable syscalls and page faults).
    if (ctx->uploadRingActive && alignedOff + sizeBytes <= ctx->uploadRingActiveLen) {
        *outBuf = ctx->uploadRingActive;
        *outOffset = alignedOff;
        ctx->uploadRingOffset = alignedOff + sizeBytes;
        ctx->uploadRingActiveDirty = true;
        if (ctx->pendingPreloadCmd) {
            ctx->uploadRingActivePreloadTag = std::max(ctx->uploadRingActivePreloadTag, ctx->pendingPreloadTag);
        }
        return true;
    }

    if (ctx->uploadRingActive) {
        uint64_t retireSeq = ctx->uploadRingActiveDirty
            ? (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1ull)
            : ctx->uploadRingActiveLastSeq;
        ctx->uploadRingRetired.push_back(RingRetiredChunk{
            ctx->uploadRingActive,
            retireSeq,
            ctx->uploadRingActivePreloadTag,
        });
        ctx->uploadRingActive = nil;
        ctx->uploadRingActiveLen = 0;
        ctx->uploadRingActivePtr = nullptr;
        ctx->uploadRingActiveGpuAddr = 0;
        ctx->uploadRingOffset = 0;
        ctx->uploadRingActiveLastSeq = 0;
        ctx->uploadRingActivePreloadTag = 0;
        ctx->uploadRingActiveDirty = false;
    }
    alignedOff = 0u;
    ReclaimCompletedRingChunksLocked(ctx, false);

    id<MTLBuffer> chosen = nil;
    while (!ctx->uploadRingFree.empty()) {
        size_t foundIdx = SIZE_MAX;
        for (size_t i = 0; i < ctx->uploadRingFree.size(); ++i) {
            if (static_cast<uint64_t>([ctx->uploadRingFree[i] length]) >= sizeBytes) {
                foundIdx = i;
                break;
            }
        }
        if (foundIdx == SIZE_MAX) break;
        id<MTLBuffer> cand = ctx->uploadRingFree[foundIdx];
        ctx->uploadRingFree.erase(ctx->uploadRingFree.begin() + static_cast<ptrdiff_t>(foundIdx));
        if (!ctx->uploadRingFreeVolatile ||
            [cand setPurgeableState:MTLPurgeableStateNonVolatile] != MTLPurgeableStateEmpty) {
            chosen = cand;
            break;
        }
        UntrackResidencyResourceLocked(ctx, cand, static_cast<uint64_t>([cand length]));
    }
    if (ctx->uploadRingFree.empty()) {
        ctx->uploadRingFreeVolatile = false;
    }
    if (!chosen) {
        uint64_t chunkLen = std::max<uint64_t>(kUploadRingChunkBytes, sizeBytes);
        MTLResourceOptions opts = MTLResourceStorageModeShared |
                                  MTLResourceCPUCacheModeWriteCombined;
        chosen = [ctx->device newBufferWithLength:static_cast<NSUInteger>(chunkLen)
                                         options:opts];
        if (!chosen) return false;
        TrackResidencyResourceLocked(ctx, chosen);
    }
    ctx->uploadRingActive = chosen;
    ctx->uploadRingActiveLen = static_cast<uint64_t>([chosen length]);
    ctx->uploadRingActivePtr = static_cast<uint8_t *>([chosen contents]);
    ctx->uploadRingActiveGpuAddr = [chosen gpuAddress];
    ctx->uploadRingActiveLastSeq = 0;
    ctx->uploadRingActivePreloadTag = ctx->pendingPreloadCmd ? ctx->pendingPreloadTag : 0ull;
    ctx->uploadRingActiveDirty = true;

    *outBuf = ctx->uploadRingActive;
    *outOffset = alignedOff;
    ctx->uploadRingOffset = alignedOff + sizeBytes;
    return true;
}

void AdvanceCompletedSeq(const std::shared_ptr<AsyncDeviceState> &state, uint64_t seq) {
    if (!state || seq == 0u) return;
    uint64_t cprev = state->completedCmdSeq.load(std::memory_order_relaxed);
    while (seq > cprev &&
           !state->completedCmdSeq.compare_exchange_weak(
               cprev, seq, std::memory_order_release)) {
    }
}

void AdvanceCompletedSync(const std::shared_ptr<AsyncDeviceState> &state, uint64_t syncVal) {
    if (!state || syncVal == 0u) return;
    uint64_t prev = state->lastCompletedSync.load(std::memory_order_relaxed);
    while (syncVal > prev &&
           !state->lastCompletedSync.compare_exchange_weak(
               prev, syncVal, std::memory_order_release)) {
    }
}

void DeferObjectRetirementLocked(DeviceContext *ctx, id object) {
    if (!ctx || !object) return;
    uint64_t completed = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
    uint64_t retireSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + (ctx->activeCmd ? 1ull : 0ull);
    if (retireSeq == 0ull || completed >= retireSeq) {
        return;
    }
    if (ctx->deferredObjectRetirements.size() >= 8192u) {
        DrainDeferredRetirementsLocked(ctx, false);
    }
    ctx->deferredObjectRetirements.push_back(DeferredObjectRetirement{object, retireSeq});
}

void DrainDeferredRetirementsLocked(DeviceContext *ctx, bool forceAll) {
    if (!ctx) return;
    uint64_t completed = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
    bool drainedAnyObj = false;
    while (!ctx->deferredObjectRetirements.empty()) {
        const auto &front = ctx->deferredObjectRetirements.front();
        if (!forceAll && front.retireSeq > completed) {
            break;
        }
        ctx->deferredObjectRetirements.pop_front();
        drainedAnyObj = true;
    }
    if (drainedAnyObj || forceAll) {
        ReclaimRetiredEmptyHeapsLocked(ctx);
    }
    while (!ctx->deferredVisibilitySlotReleases.empty()) {
        const auto &front = ctx->deferredVisibilitySlotReleases.front();
        if (!forceAll && front.retireSeq > completed) {
            break;
        }
        if (front.slot < ctx->visibilitySlotInUse.size()) {
            ctx->visibilitySlotInUse[front.slot] = 0u;
        }
        ctx->deferredVisibilitySlotReleases.pop_front();
    }
    if (forceAll) {
        ctx->tboFallbackPool.clear();
        ctx->tboFallbackPoolBytes = 0ull;
    } else if (ctx->tboFallbackPool.size() > kMaxTboFallbackPoolBuffers ||
               ctx->tboFallbackPoolBytes > kMaxTboFallbackPoolBytes) {
        size_t idx = 0;
        while (idx < ctx->tboFallbackPool.size() &&
               (ctx->tboFallbackPool.size() > (kMaxTboFallbackPoolBuffers / 2u) ||
                ctx->tboFallbackPoolBytes > (kMaxTboFallbackPoolBytes / 2u))) {
            if (ctx->tboFallbackPool[idx].retireSeq <= completed) {
                uint64_t sb = ctx->tboFallbackPool[idx].sizeBytes;
                ctx->tboFallbackPoolBytes -= std::min(ctx->tboFallbackPoolBytes, sb);
                ctx->tboFallbackPool.erase(ctx->tboFallbackPool.begin() + static_cast<ptrdiff_t>(idx));
            } else {
                ++idx;
            }
        }
    }
}

void NoteCommandBufferErrorLockedOrAsync(
    const std::shared_ptr<AsyncDeviceState> &state,
    id<MTLCommandBuffer> completed,
    const char *origin) {
    if (!state || !completed || completed.status != MTLCommandBufferStatusError) {
        return;
    }
    uint32_t errIdx = state->gpuErrorCount.fetch_add(1u, std::memory_order_relaxed);
    if (errIdx < 16u) {
        NSError *err = completed.error;
        NSLog(@"[RewindBoxMetalRHI] %s GPU command buffer error #%u (%ld): %@",
              origin ? origin : "cmd",
              errIdx + 1u,
              static_cast<long>(err ? err.code : -1),
              err ? err.localizedDescription : @"unknown");
    }
}

void MarkTextureUsedInActiveCmdLocked(DeviceContext *ctx, id<MTLTexture> tex) {
    if (!ctx || !tex) return;
    ctx->activeCmdTextures.insert((__bridge const void *)tex);
    if (id<MTLTexture> parent = [tex parentTexture]) {
        ctx->activeCmdTextures.insert((__bridge const void *)parent);
    }
}

id<MTLCommandBuffer> EnsureCommandBufferLocked(DeviceContext *ctx) {
    if (!ctx->activeCmd && ctx->queue) {
        ctx->activeCmdTextures.clear();
        ctx->activeCmd = [ctx->queue commandBuffer];
        if (ctx->activeCmd) {
            ctx->activeCmdTag++;
            if (ctx->activeCmdTag == 0u) ctx->activeCmdTag = 1u;
        }
    }
    return ctx->activeCmd;
}

id<MTLBlitCommandEncoder> EnsureBlitEncoderLocked(DeviceContext *ctx) {
    if (ctx->blitEnc) return ctx->blitEnc;
    EndActiveEncodersLocked(ctx);
    id<MTLCommandBuffer> cmd = EnsureCommandBufferLocked(ctx);
    if (!cmd) return nil;
    ctx->blitEnc = [cmd blitCommandEncoder];
    return ctx->blitEnc;
}

id<MTLComputeCommandEncoder> EnsureComputeEncoderLocked(DeviceContext *ctx) {
    if (ctx->computeEnc) return ctx->computeEnc;
    EndActiveEncodersLocked(ctx);
    id<MTLCommandBuffer> cmd = EnsureCommandBufferLocked(ctx);
    if (!cmd) return nil;
    ctx->computeEnc = [cmd computeCommandEncoder];
    if (ctx->computeEnc) {
        ctx->computeEncEpoch++;
    }
    return ctx->computeEnc;
}

rbx_metal_status_t CommitActiveCommandBufferLocked(DeviceContext *ctx, bool waitCompleted) {
    EndActiveEncodersLocked(ctx);
    if (ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire)) {
        if (ctx->pendingPreloadBlit) {
            [ctx->pendingPreloadBlit endEncoding];
            ctx->pendingPreloadBlit = nil;
        }
        ctx->pendingPreloadCmd = nil;
        ctx->argRingActiveDirty = false;
        ctx->uploadRingActiveDirty = false;
        ctx->activeCmd = nil;
        ctx->activeCmdTextures.clear();
        return RBX_METAL_OK;
    }
    if (!ctx->dirtyFallbackTextures.empty()) {
        FlushDirtyFallbackTextureBuffersLocked(ctx);
        EndActiveEncodersLocked(ctx);
    }
    FlushPendingPreloadLocked(ctx, false);
    if (!ctx->activeCmd) {
        if (waitCompleted) {
            id<MTLCommandBuffer> waitPre = ctx->lastPreloadCmd;
            if (waitPre) {
                uint64_t waitPreTag = ctx->lastPreloadCmdTag;
                ctx->lastPreloadCmd = nil;
                ctx->lastPreloadCmdTag = 0ull;
                [waitPre waitUntilCompleted];
                if (waitPre.status == MTLCommandBufferStatusError) {
                    NoteCommandBufferErrorLockedOrAsync(ctx->asyncState, waitPre, "preloadWait");
                }
                if (waitPreTag > ctx->completedPreloadTag) {
                    ctx->completedPreloadTag = waitPreTag;
                }
                AdvanceCompletedPreloadTag(ctx->asyncState, waitPreTag);
            }
            if (ctx->lastSubmittedCmd) {
                uint64_t waitSeq = ctx->lastSubmittedCmdSeq;
                [ctx->lastSubmittedCmd waitUntilCompleted];
                if (ctx->lastSubmittedCmd.status == MTLCommandBufferStatusError) {
                    NoteCommandBufferErrorLockedOrAsync(ctx->asyncState, ctx->lastSubmittedCmd, "flushWait");
                }
                AdvanceCompletedSeq(ctx->asyncState, waitSeq);
                ctx->lastSubmittedCmd = nil;
                ctx->lastSubmittedCmdSeq = 0;
            }
            if (ctx->sharedEvent) {
                uint64_t target = ctx->lastSubmittedSync.load(std::memory_order_acquire);
                if ([ctx->sharedEvent signaledValue] < target) {
                    id<MTLCommandBuffer> fenceCmd = [ctx->queue commandBuffer];
                    if (fenceCmd) {
                        [fenceCmd encodeSignalEvent:ctx->sharedEvent value:target];
                        [fenceCmd commit];
                        [fenceCmd waitUntilCompleted];
                        if (ctx->asyncState) {
                            ctx->asyncState->lastCompletedSync.store(target, std::memory_order_release);
                        }
                    }
                }
            }
        }
        return RBX_METAL_OK;
    }

    CommitResidencyIfNeededLocked(ctx, false);
    DrainDeferredRetirementsLocked(ctx, false);

    id<MTLCommandBuffer> cmd = ctx->activeCmd;
    ctx->activeCmd = nil;
    ctx->activeCmdTextures.clear();
    ctx->lastPreloadCmd = nil; // Serial queue order guarantees preloads finish before activeCmd
    ctx->lastPreloadCmdTag = 0ull;

    uint64_t cmdSeq = ctx->lastCommittedCmdSeq.fetch_add(1u, std::memory_order_acq_rel) + 1u;
    NoteRingChunksCommittedLocked(ctx, cmdSeq);
    for (auto &[qid, qrec] : ctx->queries) {
        (void)qid;
        if (qrec.ended && qrec.submitSeq == 0u) {
            qrec.submitSeq = cmdSeq;
        }
    }

    uint64_t signalVal = ctx->pendingSignalSync;
    if (signalVal > 0 && ctx->sharedEvent) {
        [cmd encodeSignalEvent:ctx->sharedEvent value:signalVal];
        ctx->lastSubmittedSync.store(signalVal, std::memory_order_release);
        ctx->pendingSignalSync = 0;
    }
    std::shared_ptr<AsyncDeviceState> state = ctx->asyncState;
    if (state) {
        state->inFlightHandlers.fetch_add(1u, std::memory_order_acq_rel);
    }
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (state) {
            NoteCommandBufferErrorLockedOrAsync(state, completed, "cmdBuffer");
            AdvanceCompletedSeq(state, cmdSeq);
            AdvanceCompletedSync(state, signalVal);
            if (state->inFlightHandlers.fetch_sub(1u, std::memory_order_acq_rel) == 1u) {
                std::lock_guard<std::mutex> hlk(state->handlersMutex);
                state->handlersCv.notify_all();
            }
        }
    }];
    ctx->lastSubmittedCmd = cmd;
    ctx->lastSubmittedCmdSeq = cmdSeq;
    [cmd commit];
    if (waitCompleted) {
        [cmd waitUntilCompleted];
        if (ctx->lastSubmittedCmd == cmd) {
            ctx->lastSubmittedCmd = nil;
            ctx->lastSubmittedCmdSeq = 0;
        }
        AdvanceCompletedSeq(ctx->asyncState, cmdSeq);
        AdvanceCompletedSync(ctx->asyncState, signalVal);
        if (cmd.status != MTLCommandBufferStatusCompleted) {
            NoteCommandBufferErrorLockedOrAsync(ctx->asyncState, cmd, "cmdCommitWait");
            return RBX_METAL_ERR_INTERNAL;
        }
    }
    UpdatePeakAllocated(ctx);
    return RBX_METAL_OK;
}

void CommitPreloadCommandBufferLocked(
    DeviceContext *ctx,
    id<MTLCommandBuffer> preloadCmd,
    uint64_t *outSeq,
    uint64_t preloadTag) {
    // Keep sequence numbers strictly owned by activeCmd so preload completions
    // never retire or mark in-flight activeCmd buffers/textures premature.
    uint64_t boundSeq = ctx ? (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u) : 0ull;
    if (outSeq) *outSeq = boundSeq;
    if (!ctx || !preloadCmd) return;

    CommitResidencyIfNeededLocked(ctx, false);

    std::shared_ptr<AsyncDeviceState> state = ctx->asyncState;
    if (state) {
        state->inFlightHandlers.fetch_add(1u, std::memory_order_acq_rel);
    }
    [preloadCmd addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (state) {
            NoteCommandBufferErrorLockedOrAsync(state, completed, "preloadCmd");
            AdvanceCompletedPreloadTag(state, preloadTag);
            if (state->inFlightHandlers.fetch_sub(1u, std::memory_order_acq_rel) == 1u) {
                std::lock_guard<std::mutex> hlk(state->handlersMutex);
                state->handlersCv.notify_all();
            }
        }
    }];
    ctx->lastPreloadCmd = preloadCmd;
    [preloadCmd commit];
}

id<MTLBlitCommandEncoder> EnsurePreloadBlitEncoderLocked(DeviceContext *ctx) {
    if (!ctx || !ctx->queue) return nil;
    if (ctx->uploadRingActive) {
        ctx->uploadRingActivePreloadTag = std::max(ctx->uploadRingActivePreloadTag, ctx->pendingPreloadTag);
    }
    if (ctx->pendingPreloadBlit) {
        return ctx->pendingPreloadBlit;
    }
    if (!ctx->pendingPreloadCmd) {
        ctx->pendingPreloadCmd = [ctx->queue commandBuffer];
        if (!ctx->pendingPreloadCmd) return nil;
    }
    ctx->pendingPreloadBlit = [ctx->pendingPreloadCmd blitCommandEncoder];
    return ctx->pendingPreloadBlit;
}

void FlushPendingPreloadLocked(DeviceContext *ctx, bool attachFenceBeforeActive) {
    (void)attachFenceBeforeActive;
    if (!ctx) return;
    if (ctx->pendingPreloadBlit) {
        [ctx->pendingPreloadBlit endEncoding];
        ctx->pendingPreloadBlit = nil;
    }
    if (ctx->pendingPreloadCmd) {
        id<MTLCommandBuffer> preloadCmd = ctx->pendingPreloadCmd;
        ctx->pendingPreloadCmd = nil;
        uint64_t flushedTag = ctx->pendingPreloadTag;
        if (++ctx->pendingPreloadTag == 0ull) {
            ctx->pendingPreloadTag = 1ull;
        }
        CommitPreloadCommandBufferLocked(ctx, preloadCmd, nullptr, flushedTag);
        ctx->lastPreloadCmdTag = flushedTag;
    }
}

rbx_metal_status_t WaitCommandBufferUnlocked(
    std::unique_lock<std::mutex> &lk,
    DeviceContext *ctx,
    id<MTLCommandBuffer> cmd,
    const char *origin) {
    if (!ctx || !cmd) return RBX_METAL_OK;
    uint64_t waitSeq = (cmd == ctx->lastSubmittedCmd) ? ctx->lastSubmittedCmdSeq : 0ull;
    std::shared_ptr<AsyncDeviceState> state = ctx->asyncState;
    lk.unlock();
    [cmd waitUntilCompleted];
    if (cmd.status != MTLCommandBufferStatusCompleted) {
        NoteCommandBufferErrorLockedOrAsync(state, cmd, origin ? origin : "waitUnlocked");
        lk.lock();
        return RBX_METAL_ERR_INTERNAL;
    }
    if (waitSeq != 0ull) {
        AdvanceCompletedSeq(state, waitSeq);
    }
    lk.lock();
    if (ctx->lastSubmittedCmd == cmd) {
        ctx->lastSubmittedCmd = nil;
        ctx->lastSubmittedCmdSeq = 0ull;
    }
    if (ctx->lastPreloadCmd == cmd) {
        if (ctx->lastPreloadCmdTag > ctx->completedPreloadTag) {
            ctx->completedPreloadTag = ctx->lastPreloadCmdTag;
        }
        AdvanceCompletedPreloadTag(ctx->asyncState, ctx->lastPreloadCmdTag);
        ctx->lastPreloadCmd = nil;
        ctx->lastPreloadCmdTag = 0ull;
    }
    return RBX_METAL_OK;
}

id<MTLDepthStencilState> GetOrCreateDepthStencilStateLocked(
    DeviceContext *ctx,
    bool depthWrite,
    MTLCompareFunction cmp) {
    if (!ctx || !ctx->device) return nil;
    uint64_t key = (1ull << 63) |
                   (depthWrite ? 1ull : 0ull) |
                   (static_cast<uint64_t>(cmp) << 1);
    auto it = ctx->depthStencilCache.find(key);
    if (it != ctx->depthStencilCache.end()) {
        return it->second;
    }
    MTLDepthStencilDescriptor *dsd = [[MTLDepthStencilDescriptor alloc] init];
    dsd.depthCompareFunction = cmp;
    dsd.depthWriteEnabled = depthWrite ? YES : NO;
    id<MTLDepthStencilState> state = nil;
    @try {
        state = [ctx->device newDepthStencilStateWithDescriptor:dsd];
    } @catch (NSException *) {
        state = nil;
    }
    if (state) {
        ctx->depthStencilCache.emplace(key, state);
    }
    return state;
}

} // namespace rbx_metal

namespace {

MTLPrimitiveType ToMetalPrimitive(uint32_t prim) {
    switch (prim) {
        case RBX_METAL_PRIM_POINT:          return MTLPrimitiveTypePoint;
        case RBX_METAL_PRIM_LINE:           return MTLPrimitiveTypeLine;
        case RBX_METAL_PRIM_LINE_STRIP:     return MTLPrimitiveTypeLineStrip;
        case RBX_METAL_PRIM_TRIANGLE_STRIP: return MTLPrimitiveTypeTriangleStrip;
        case RBX_METAL_PRIM_TRIANGLE:
        default:                            return MTLPrimitiveTypeTriangle;
    }
}

MTLLoadAction ToMetalLoadAction(uint8_t a) {
    switch (a) {
        case 1u:  return MTLLoadActionClear;
        case 2u:  return MTLLoadActionDontCare;
        default:  return MTLLoadActionLoad;
    }
}

MTLStoreAction ToMetalStoreAction(uint8_t a) {
    return a == 1u ? MTLStoreActionDontCare : MTLStoreActionStore;
}

MTLCompareFunction ToDsCompare(uint8_t fn) {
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

MTLStencilOperation ToDsStencilOp(uint8_t op) {
    switch (op) {
        case 1u: return MTLStencilOperationZero;
        case 2u: return MTLStencilOperationReplace;
        case 3u: return MTLStencilOperationIncrementClamp;
        case 4u: return MTLStencilOperationDecrementClamp;
        case 5u: return MTLStencilOperationInvert;
        case 6u: return MTLStencilOperationIncrementWrap;
        case 7u: return MTLStencilOperationDecrementWrap;
        default: return MTLStencilOperationKeep;
    }
}

uint64_t HashDepthStencil(const rbx_metal_depth_stencil_desc_t &d) {
    const uint8_t *p = reinterpret_cast<const uint8_t *>(&d);
    uint64_t h = 14695981039346656037ull;
    for (size_t i = 0; i < sizeof(d) - sizeof(uint32_t); ++i) {
        h ^= p[i];
        h *= 1099511628211ull;
    }
    return h;
}

id<MTLBuffer> EnsureSampArgBufferLocked(rbx_metal::DeviceContext *ctx, rbx_metal::ResourceArrayRecord &rec) {
    if (rec.sampArgBuffer) return rec.sampArgBuffer;
    uint64_t sBytes = static_cast<uint64_t>(rec.count) * sizeof(uint64_t);
    if (sBytes == 0ull || sBytes > static_cast<uint64_t>([ctx->device maxBufferLength])) return nil;
    rec.sampArgBuffer = [ctx->device newBufferWithLength:static_cast<NSUInteger>(sBytes)
                                                options:MTLResourceStorageModeShared];
    if (!rec.sampArgBuffer) return nil;
    uint64_t dummyId = 0ull;
    if (ctx->dummySampler) {
        MTLResourceID rid = [ctx->dummySampler gpuResourceID];
        std::memcpy(&dummyId, &rid, sizeof(dummyId));
    }
    uint64_t *sw = static_cast<uint64_t *>([rec.sampArgBuffer contents]);
    for (uint32_t k = 0u; k < rec.count; ++k) {
        sw[k] = (k < rec.samplerResourceIds.size()) ? rec.samplerResourceIds[k] : dummyId;
    }
    rbx_metal::TrackResidencyResourceLocked(ctx, rec.sampArgBuffer);
    rec.bufferBytes += sBytes;
    ctx->argumentBuffersBytes += sBytes;
    rbx_metal::UpdatePeakAllocated(ctx);
    return rec.sampArgBuffer;
}

id<MTLBuffer> EnsureCombinedArgBufferLocked(rbx_metal::DeviceContext *ctx, rbx_metal::ResourceArrayRecord &rec) {
    uint64_t cBytes = static_cast<uint64_t>(rec.count) * 2ull * sizeof(uint64_t);
    if (cBytes == 0ull || cBytes > static_cast<uint64_t>([ctx->device maxBufferLength])) return nil;
    if (!rec.combinedArgBuffer) {
        rec.combinedArgBuffer = [ctx->device newBufferWithLength:static_cast<NSUInteger>(cBytes)
                                                        options:MTLResourceStorageModeShared];
        if (!rec.combinedArgBuffer) return nil;
        rbx_metal::TrackResidencyResourceLocked(ctx, rec.combinedArgBuffer);
        rec.bufferBytes += cBytes;
        ctx->argumentBuffersBytes += cBytes;
        rbx_metal::UpdatePeakAllocated(ctx);
        rec.combinedVersion = 0u;
    }
    if (rec.combinedVersion != rec.dataVersion) {
        uint64_t dummyTexId = 0ull;
        id<MTLTexture> dt = rec.isBuffer
            ? (ctx->dummyTexBuffer ? ctx->dummyTexBuffer : ctx->dummyTexture)
            : ctx->dummyTexture;
        if (dt) {
            MTLResourceID rid = [dt gpuResourceID];
            std::memcpy(&dummyTexId, &rid, sizeof(dummyTexId));
        }
        uint64_t dummySampId = 0ull;
        if (ctx->dummySampler) {
            MTLResourceID rid = [ctx->dummySampler gpuResourceID];
            std::memcpy(&dummySampId, &rid, sizeof(dummySampId));
        }
        uint64_t *cw = static_cast<uint64_t *>([rec.combinedArgBuffer contents]);
        for (uint32_t k = 0u; k < rec.count; ++k) {
            cw[k] = (k < rec.textureResourceIds.size()) ? rec.textureResourceIds[k] : dummyTexId;
            cw[rec.count + k] = (k < rec.samplerResourceIds.size()) ? rec.samplerResourceIds[k] : dummySampId;
        }
        rec.combinedVersion = rec.dataVersion;
    }
    return rec.combinedArgBuffer;
}

id<MTLBuffer> EnsureStridedCombinedBufferLocked(rbx_metal::DeviceContext *ctx, rbx_metal::ResourceArrayRecord &rec, uint32_t stride) {
    if (stride == 0u || stride == rec.count) {
        return EnsureCombinedArgBufferLocked(ctx, rec);
    }
    uint64_t sBytes = static_cast<uint64_t>(stride) * 2ull * sizeof(uint64_t);
    if (sBytes == 0ull || sBytes > static_cast<uint64_t>([ctx->device maxBufferLength])) return nil;

    rbx_metal::StridedCombinedBuffer *entry = nullptr;
    for (auto &sb : rec.combinedStridedBuffers) {
        if (sb.stride == stride && sb.buffer != nil) {
            entry = &sb;
            break;
        }
    }
    if (!entry) {
        if (rec.combinedStridedBuffers.size() >= 4u) {
            auto &victim = rec.combinedStridedBuffers.front();
            if (victim.buffer) {
                uint64_t vLen = static_cast<uint64_t>([victim.buffer length]);
                rbx_metal::UntrackResidencyResourceLocked(ctx, victim.buffer, vLen);
                rbx_metal::DeferObjectRetirementLocked(ctx, victim.buffer);
                rec.bufferBytes -= std::min(rec.bufferBytes, vLen);
                ctx->argumentBuffersBytes -= std::min(ctx->argumentBuffersBytes, vLen);
            }
            rec.combinedStridedBuffers.erase(rec.combinedStridedBuffers.begin());
        }
        id<MTLBuffer> buf = [ctx->device newBufferWithLength:static_cast<NSUInteger>(sBytes)
                                                    options:MTLResourceStorageModeShared];
        if (!buf) return nil;
        rbx_metal::TrackResidencyResourceLocked(ctx, buf);
        rec.bufferBytes += sBytes;
        ctx->argumentBuffersBytes += sBytes;
        rbx_metal::UpdatePeakAllocated(ctx);
        rec.combinedStridedBuffers.push_back({stride, 0u, buf});
        entry = &rec.combinedStridedBuffers.back();
    }
    if (entry->version != rec.dataVersion) {
        uint64_t dummyTexId = 0ull;
        id<MTLTexture> dt = rec.isBuffer
            ? (ctx->dummyTexBuffer ? ctx->dummyTexBuffer : ctx->dummyTexture)
            : ctx->dummyTexture;
        if (dt) {
            MTLResourceID rid = [dt gpuResourceID];
            std::memcpy(&dummyTexId, &rid, sizeof(dummyTexId));
        }
        uint64_t dummySampId = 0ull;
        if (ctx->dummySampler) {
            MTLResourceID rid = [ctx->dummySampler gpuResourceID];
            std::memcpy(&dummySampId, &rid, sizeof(dummySampId));
        }
        uint64_t *cw = static_cast<uint64_t *>([entry->buffer contents]);
        uint32_t copyN = std::min(stride, rec.count);
        for (uint32_t k = 0u; k < stride; ++k) {
            cw[k] = (k < copyN && k < rec.textureResourceIds.size()) ? rec.textureResourceIds[k] : dummyTexId;
            cw[stride + k] = (k < copyN && k < rec.samplerResourceIds.size()) ? rec.samplerResourceIds[k] : dummySampId;
        }
        entry->version = rec.dataVersion;
    }
    return entry->buffer;
}

uint32_t ReclaimCompletedQueryExtraSlotsLocked(
    rbx_metal::DeviceContext *ctx,
    rbx_metal::QueryRecord &qrec) {
    if (!ctx || !ctx->visibilityBuffer || qrec.extraSlots.empty()) {
        return 0u;
    }
    uint64_t completed = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
    const uint64_t *slots = static_cast<const uint64_t *>([ctx->visibilityBuffer contents]);
    uint32_t reclaimed = 0u;
    size_t writeIdx = 0u;
    for (size_t i = 0u; i < qrec.extraSlots.size(); ++i) {
        const auto &es = qrec.extraSlots[i];
        if (es.retireSeq > 0ull && es.retireSeq <= completed) {
            if (slots && es.slot < rbx_metal::kMaxOcclusionQuerySlots) {
                qrec.retiredSamples += slots[es.slot];
            }
            if (es.slot < ctx->visibilitySlotInUse.size()) {
                ctx->visibilitySlotInUse[es.slot] = 0u;
            }
            ++reclaimed;
        } else {
            qrec.extraSlots[writeIdx++] = es;
        }
    }
    qrec.extraSlots.resize(writeIdx);
    return reclaimed;
}

bool AllocVisibilitySlotLocked(rbx_metal::DeviceContext *ctx, uint32_t *outSlot) {
    if (!ctx || !outSlot || !ctx->visibilityBuffer) return false;
    uint64_t completed = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
    while (!ctx->deferredVisibilitySlotReleases.empty() &&
           ctx->deferredVisibilitySlotReleases.front().retireSeq <= completed) {
        uint32_t rel = ctx->deferredVisibilitySlotReleases.front().slot;
        if (rel < ctx->visibilitySlotInUse.size()) {
            ctx->visibilitySlotInUse[rel] = 0u;
        }
        ctx->deferredVisibilitySlotReleases.pop_front();
    }
    uint32_t cap = std::min<uint32_t>(
        rbx_metal::kMaxOcclusionQuerySlots,
        static_cast<uint32_t>(ctx->visibilitySlotInUse.size()));
    for (uint32_t i = 0u; i < cap; ++i) {
        if (ctx->visibilitySlotInUse[i] == 0u) {
            ctx->visibilitySlotInUse[i] = 1u;
            uint64_t *slots = static_cast<uint64_t *>([ctx->visibilityBuffer contents]);
            if (slots) {
                slots[i] = 0u;
            }
            *outSlot = i;
            return true;
        }
    }
    uint32_t reclaimed = 0u;
    for (auto &[qid, qrec] : ctx->queries) {
        (void)qid;
        if (!qrec.extraSlots.empty()) {
            reclaimed += ReclaimCompletedQueryExtraSlotsLocked(ctx, qrec);
        }
    }
    if (reclaimed > 0u) {
        for (uint32_t i = 0u; i < cap; ++i) {
            if (ctx->visibilitySlotInUse[i] == 0u) {
                ctx->visibilitySlotInUse[i] = 1u;
                uint64_t *slots = static_cast<uint64_t *>([ctx->visibilityBuffer contents]);
                if (slots) {
                    slots[i] = 0u;
                }
                *outSlot = i;
                return true;
            }
        }
    }
    return false;
}

bool BindQuerySlotForRenderPassLocked(
    rbx_metal::DeviceContext *ctx,
    id<MTLRenderCommandEncoder> enc,
    rbx_metal::QueryRecord &qrec) {
    if (!ctx || !enc || !ctx->activeRenderPassHasVisibilityBuffer || !ctx->visibilityBuffer) {
        return false;
    }
    uint64_t passSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1ull;
    uint32_t bindSlot = qrec.slot;
    if (qrec.usedInRenderPass != 0u) {
        if (qrec.extraSlots.size() >= 16u) {
            ReclaimCompletedQueryExtraSlotsLocked(ctx, qrec);
        }
        uint32_t extra = 0u;
        if (!AllocVisibilitySlotLocked(ctx, &extra)) {
            uint32_t warnIdx = ctx->querySlotPoolExhaustedWarnCount.fetch_add(1u, std::memory_order_relaxed);
            if (warnIdx < 16u) {
                NSLog(@"[RewindBoxMetalRHI] Occlusion query visibility slot pool exhausted (%u slots)",
                      rbx_metal::kMaxOcclusionQuerySlots);
            }
            [enc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
            return false;
        }
        qrec.extraSlots.push_back(rbx_metal::QueryExtraSlot{extra, passSeq});
        bindSlot = extra;
    } else {
        qrec.primarySlotRetireSeq = passSeq;
    }
    qrec.usedInRenderPass = 1u;
    uint64_t queryByteOff = static_cast<uint64_t>(bindSlot) * sizeof(uint64_t);
    if (queryByteOff + sizeof(uint64_t) <= static_cast<uint64_t>([ctx->visibilityBuffer length])) {
        [enc setVisibilityResultMode:MTLVisibilityResultModeCounting
                              offset:static_cast<NSUInteger>(queryByteOff)];
        return true;
    }
    return false;
}

id<MTLTexture> GetOrCreateRetypedViewLocked(
    rbx_metal::TextureRecord &rec,
    id<MTLTexture> srcTex,
    MTLTextureType wantType,
    uint8_t expectedTexType,
    bool isSampled) {
    if (!srcTex || expectedTexType >= 10u) return nil;
    __strong id<MTLTexture> *cache = isSampled ? rec.sampledRetypedViews : rec.retypedViews;
    if (cache[expectedTexType] != nil) {
        return cache[expectedTexType];
    }
    MTLTextureType srcType = [srcTex textureType];
    NSUInteger mips = std::max<NSUInteger>(1u, [srcTex mipmapLevelCount]);
    NSRange levelRange = NSMakeRange(0, mips);
    NSRange sliceRange = NSMakeRange(0, 0);
    bool legal = false;

    if (srcType == MTLTextureType2D && wantType == MTLTextureType2DArray) {
        sliceRange = NSMakeRange(0, 1);
        legal = true;
    } else if (srcType == MTLTextureType2DArray && wantType == MTLTextureType2D) {
        if ([srcTex arrayLength] >= 1u) {
            sliceRange = NSMakeRange(0, 1);
            legal = true;
        }
    } else if (srcType == MTLTextureTypeCube && wantType == MTLTextureType2DArray) {
        sliceRange = NSMakeRange(0, 6);
        legal = true;
    } else if (srcType == MTLTextureTypeCube && wantType == MTLTextureTypeCubeArray) {
        sliceRange = NSMakeRange(0, 6);
        legal = true;
    } else if (srcType == MTLTextureTypeCubeArray && wantType == MTLTextureType2DArray) {
        NSUInteger totalSlices = std::max<NSUInteger>(1u, [srcTex arrayLength]) * 6u;
        sliceRange = NSMakeRange(0, totalSlices);
        legal = true;
    } else if (srcType == MTLTextureTypeCubeArray && wantType == MTLTextureTypeCube) {
        if ([srcTex arrayLength] >= 1u) {
            sliceRange = NSMakeRange(0, 6);
            legal = true;
        }
    } else if (srcType == MTLTextureType2DArray && wantType == MTLTextureTypeCube) {
        if ([srcTex arrayLength] >= 6u) {
            sliceRange = NSMakeRange(0, 6);
            legal = true;
        }
    } else if (srcType == MTLTextureType2DArray && wantType == MTLTextureTypeCubeArray) {
        NSUInteger usable = ([srcTex arrayLength] / 6u) * 6u;
        if (usable >= 6u) {
            sliceRange = NSMakeRange(0, usable);
            legal = true;
        }
    } else if (srcType == MTLTextureType1D && wantType == MTLTextureType1DArray) {
        sliceRange = NSMakeRange(0, 1);
        legal = true;
    } else if (srcType == MTLTextureType1DArray && wantType == MTLTextureType1D) {
        if ([srcTex arrayLength] >= 1u) {
            sliceRange = NSMakeRange(0, 1);
            legal = true;
        }
    } else if (srcType == MTLTextureType2DMultisample && wantType == MTLTextureType2DMultisampleArray) {
        sliceRange = NSMakeRange(0, 1);
        legal = true;
    } else if (srcType == MTLTextureType2DMultisampleArray && wantType == MTLTextureType2DMultisample) {
        if ([srcTex arrayLength] >= 1u) {
            sliceRange = NSMakeRange(0, 1);
            legal = true;
        }
    }

    if (!legal) return nil;
    id<MTLTexture> view = nil;
    @try {
        view = [srcTex newTextureViewWithPixelFormat:[srcTex pixelFormat]
                                         textureType:wantType
                                              levels:levelRange
                                              slices:sliceRange];
    } @catch (NSException *) {
        view = nil;
    }
    if (view) {
        cache[expectedTexType] = view;
    }
    return view;
}

static inline void MarkEpochResUsed(
    uint32_t epoch,
    uint32_t &recEpoch,
    uint8_t &recMask,
    id<MTLResource> res,
    uint8_t readBit,
    uint8_t writeBit,
    bool isWrite,
    std::vector<id<MTLResource>> &batchRead,
    std::vector<id<MTLResource>> &batchWrite) {
    if (!res) return;
    if (recEpoch != epoch) {
        recEpoch = epoch;
        recMask = 0u;
    }
    if (isWrite) {
        if ((recMask & writeBit) == 0u) {
            batchWrite.push_back(res);
            recMask |= (readBit | writeBit);
        }
    } else {
        if ((recMask & (readBit | writeBit)) == 0u) {
            batchRead.push_back(res);
            recMask |= readBit;
        }
    }
}

static inline void MarkDummyBitsUsed(
    rbx_metal::DeviceContext *ctx,
    uint16_t dummyBitmask,
    uint8_t readBit,
    std::vector<id<MTLResource>> &batchRead) {
    uint32_t m = dummyBitmask;
    while (m != 0u) {
        uint32_t b = static_cast<uint32_t>(__builtin_ctz(m));
        m &= (m - 1u);
        if (b >= 12u) continue;
        id<MTLResource> r = nil;
        if (b == 0u) {
            r = ctx->zeroBuffer;
        } else {
            r = rbx_metal::GetDummyTextureForType(ctx, b - 1u);
        }
        if (!r) continue;
        if (ctx->dummyEncUseEpoch[b] != ctx->encoderUseEpoch) {
            ctx->dummyEncUseEpoch[b] = ctx->encoderUseEpoch;
            ctx->dummyEncUseMask[b] = 0u;
        }
        if ((ctx->dummyEncUseMask[b] & readBit) == 0u) {
            batchRead.push_back(r);
            ctx->dummyEncUseMask[b] |= readBit;
        }
    }
}

static inline void FlushEncoderUseBatchLocked(
    rbx_metal::DeviceContext *ctx,
    bool isCompute,
    MTLRenderStages renderStages,
    const std::vector<id<MTLResource>> &batchRead,
    const std::vector<id<MTLResource>> &batchWrite) {
    if (isCompute) {
        if (!ctx->computeEnc) return;
        if (!batchWrite.empty()) {
            [ctx->computeEnc useResources:batchWrite.data()
                                    count:batchWrite.size()
                                    usage:(MTLResourceUsageRead | MTLResourceUsageWrite)];
        }
        if (!batchRead.empty()) {
            [ctx->computeEnc useResources:batchRead.data()
                                    count:batchRead.size()
                                    usage:MTLResourceUsageRead];
        }
    } else if (ctx->renderEnc) {
        if (!batchWrite.empty()) {
            [ctx->renderEnc useResources:batchWrite.data()
                                   count:batchWrite.size()
                                   usage:(MTLResourceUsageRead | MTLResourceUsageWrite)
                                  stages:renderStages];
        }
        if (!batchRead.empty()) {
            [ctx->renderEnc useResources:batchRead.data()
                                   count:batchRead.size()
                                   usage:MTLResourceUsageRead
                                  stages:renderStages];
        }
    }
}

static id<MTLRenderPipelineState> GetOrCreateInPassClearColorPipelineLocked(
    rbx_metal::DeviceContext *ctx,
    MTLPixelFormat colorFmt,
    MTLPixelFormat depthFmt,
    MTLPixelFormat stencilFmt,
    NSUInteger sampleCount,
    id<MTLFunction> fragFn,
    uint32_t fmtKind,
    uint32_t mask4) {
    uint64_t psoKey = (static_cast<uint64_t>(colorFmt) << 36) |
                      (static_cast<uint64_t>(depthFmt) << 24) |
                      (static_cast<uint64_t>(stencilFmt) << 12) |
                      (static_cast<uint64_t>(sampleCount) << 8) |
                      (static_cast<uint64_t>(fmtKind) << 4) |
                      static_cast<uint64_t>(mask4);
    auto pit = ctx->inPassClearColorPipelines.find(psoKey);
    if (pit != ctx->inPassClearColorPipelines.end()) {
        return pit->second;
    }
    MTLRenderPipelineDescriptor *rpDesc = [[MTLRenderPipelineDescriptor alloc] init];
    rpDesc.vertexFunction = ctx->clearVertFn;
    rpDesc.fragmentFunction = fragFn;
    rpDesc.rasterSampleCount = sampleCount;
    rpDesc.colorAttachments[0].pixelFormat = colorFmt;
    rpDesc.colorAttachments[0].blendingEnabled = NO;
    MTLColorWriteMask mtlMask = MTLColorWriteMaskNone;
    if (mask4 & 1u) mtlMask |= MTLColorWriteMaskRed;
    if (mask4 & 2u) mtlMask |= MTLColorWriteMaskGreen;
    if (mask4 & 4u) mtlMask |= MTLColorWriteMaskBlue;
    if (mask4 & 8u) mtlMask |= MTLColorWriteMaskAlpha;
    rpDesc.colorAttachments[0].writeMask = mtlMask;
    rpDesc.depthAttachmentPixelFormat = depthFmt;
    rpDesc.stencilAttachmentPixelFormat = stencilFmt;
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = nil;
    @try {
        pso = [ctx->device newRenderPipelineStateWithDescriptor:rpDesc error:&err];
    } @catch (NSException *) {
        pso = nil;
    }
    if (pso) {
        ctx->inPassClearColorPipelines.emplace(psoKey, pso);
    }
    return pso;
}

static id<MTLRenderPipelineState> GetOrCreateInPassClearDepthPipelineLocked(
    rbx_metal::DeviceContext *ctx,
    const MTLPixelFormat colorFmts[8],
    uint32_t colorCount,
    MTLPixelFormat depthFmt,
    MTLPixelFormat stencilFmt,
    NSUInteger sampleCount) {
    uint32_t clampedColors = std::min(colorCount, 8u);
    uint64_t psoKey = 14695981039346656037ull;
    auto mixKey = [&](uint64_t v) {
        psoKey ^= v;
        psoKey *= 1099511628211ull;
    };
    mixKey(static_cast<uint64_t>(clampedColors));
    for (uint32_t i = 0u; i < clampedColors; ++i) {
        mixKey(static_cast<uint64_t>(colorFmts[i]));
    }
    mixKey(static_cast<uint64_t>(depthFmt));
    mixKey(static_cast<uint64_t>(stencilFmt));
    mixKey(static_cast<uint64_t>(sampleCount));
    auto pit = ctx->inPassClearDepthPipelines.find(psoKey);
    if (pit != ctx->inPassClearDepthPipelines.end()) {
        return pit->second;
    }
    MTLRenderPipelineDescriptor *rpDesc = [[MTLRenderPipelineDescriptor alloc] init];
    rpDesc.vertexFunction = ctx->clearDepthVertFn;
    rpDesc.fragmentFunction = nil;
    rpDesc.rasterSampleCount = sampleCount;
    for (uint32_t i = 0u; i < clampedColors; ++i) {
        rpDesc.colorAttachments[i].pixelFormat = colorFmts[i];
        if (colorFmts[i] != MTLPixelFormatInvalid) {
            rpDesc.colorAttachments[i].writeMask = MTLColorWriteMaskNone;
        }
    }
    rpDesc.depthAttachmentPixelFormat = depthFmt;
    rpDesc.stencilAttachmentPixelFormat = stencilFmt;
    NSError *err = nil;
    id<MTLRenderPipelineState> pso = nil;
    @try {
        pso = [ctx->device newRenderPipelineStateWithDescriptor:rpDesc error:&err];
    } @catch (NSException *) {
        pso = nil;
    }
    if (pso) {
        ctx->inPassClearDepthPipelines.emplace(psoKey, pso);
    }
    return pso;
}

static void RestoreDynamicRenderStateLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx || !ctx->renderEnc) return;
    if (ctx->boundRenderPso) {
        [ctx->renderEnc setRenderPipelineState:ctx->boundRenderPso];
    }
    if (ctx->lastBoundDsState) {
        [ctx->renderEnc setDepthStencilState:ctx->lastBoundDsState];
    } else {
        id<MTLDepthStencilState> defDs = rbx_metal::GetOrCreateDepthStencilStateLocked(ctx, false, MTLCompareFunctionAlways);
        if (defDs) {
            [ctx->renderEnc setDepthStencilState:defDs];
        }
    }
    if (ctx->lastFrontStencilRef == ctx->lastBackStencilRef) {
        [ctx->renderEnc setStencilReferenceValue:ctx->lastFrontStencilRef];
    } else {
        [ctx->renderEnc setStencilFrontReferenceValue:ctx->lastFrontStencilRef backReferenceValue:ctx->lastBackStencilRef];
    }
    [ctx->renderEnc setCullMode:ctx->lastCullMode];
    [ctx->renderEnc setFrontFacingWinding:ctx->lastFrontWinding];
    [ctx->renderEnc setDepthClipMode:ctx->lastDepthClipMode];
    [ctx->renderEnc setTriangleFillMode:ctx->lastFillMode];
    [ctx->renderEnc setDepthBias:ctx->lastBiasUnits slopeScale:ctx->lastBiasSlope clamp:ctx->lastBiasClamp];
    if (ctx->lastViewportCount == 1u) {
        [ctx->renderEnc setViewport:ctx->lastViewports[0]];
    } else if (ctx->lastViewportCount > 1u) {
        [ctx->renderEnc setViewports:ctx->lastViewports count:ctx->lastViewportCount];
    } else {
        MTLViewport fullVp{0.0, 0.0, static_cast<double>(ctx->activeRenderWidth), static_cast<double>(ctx->activeRenderHeight), 0.0, 1.0};
        [ctx->renderEnc setViewport:fullVp];
    }
    if (ctx->lastScissorCount == 1u) {
        [ctx->renderEnc setScissorRect:ctx->lastScissors[0]];
    } else if (ctx->lastScissorCount > 1u) {
        [ctx->renderEnc setScissorRects:ctx->lastScissors count:ctx->lastScissorCount];
    } else {
        MTLScissorRect fullSc{0u, 0u, ctx->activeRenderWidth, ctx->activeRenderHeight};
        [ctx->renderEnc setScissorRect:fullSc];
    }
}

} // namespace

extern "C" {

static bool IsSignedIntegerClearFormat(uint32_t fmt);

rbx_metal_status_t rbx_metal_cmd_begin_render_pass(
    rbx_metal_device_t device,
    const rbx_metal_render_pass_desc_t *pass_desc) {
    if (!pass_desc) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        rbx_metal::EndActiveEncodersLocked(ctx);
        id<MTLCommandBuffer> cmd = rbx_metal::EnsureCommandBufferLocked(ctx);
        if (!cmd) return RBX_METAL_ERR_INTERNAL;

        bool hasAnyAttachment = false;
        bool anyNonZeroSlice = false;
        NSUInteger passSampleCount = 0u;
        uint32_t rtW = 0u;
        uint32_t rtH = 0u;
        NSUInteger commonLayerCount = NSUIntegerMax;
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        auto accumRtDim = [&](id<MTLTexture> tex, uint32_t mip) {
            uint32_t w = static_cast<uint32_t>(std::max<NSUInteger>(1u, [tex width] >> mip));
            uint32_t h = static_cast<uint32_t>(std::max<NSUInteger>(1u, [tex height] >> mip));
            rtW = (rtW == 0u) ? w : std::min(rtW, w);
            rtH = (rtH == 0u) ? h : std::min(rtH, h);
        };
        auto accumLayerCount = [&](id<MTLTexture> tex, uint32_t slice, uint32_t mip) {
            MTLTextureType tt = [tex textureType];
            NSUInteger total = 1u;
            if (tt == MTLTextureType3D) {
                total = std::max<NSUInteger>(1u, [tex depth] >> mip);
            } else {
                total = std::max<NSUInteger>(1u, [tex arrayLength] * ((tt == MTLTextureTypeCube || tt == MTLTextureTypeCubeArray) ? 6u : 1u));
            }
            NSUInteger avail = (total > slice) ? (total - slice) : 1u;
            commonLayerCount = std::min(commonLayerCount, avail);
        };
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        MTLPixelFormat rpColorFormats[8]{};
        uint64_t rpColorHandles[8]{};
        uint32_t rpColorSlices[8]{};
        uint32_t rpColorMips[8]{};
        uint32_t rpColorActiveCount = 0u;
        MTLPixelFormat rpDepthFormat = MTLPixelFormatInvalid;
        MTLPixelFormat rpStencilFormat = MTLPixelFormatInvalid;
        uint64_t rpDepthHandle = 0u; uint32_t rpDepthSlice = 0u; uint32_t rpDepthMip = 0u;
        uint64_t rpStencilHandle = 0u; uint32_t rpStencilSlice = 0u; uint32_t rpStencilMip = 0u;
        uint32_t colorCount = std::min(pass_desc->color_count, 8u);
        for (uint32_t i = 0; i < colorCount; ++i) {
            const auto &c = pass_desc->colors[i];
            if (c.texture == 0) continue;
            auto it = ctx->textures.find(c.texture);
            if (it == ctx->textures.end() || !it->second.texture) continue;
            id<MTLTexture> cTex = it->second.texture;
            MTLTextureType ct = [cTex textureType];
            if (([cTex usage] & MTLTextureUsageRenderTarget) == 0 ||
                rbx_metal::IsDepthOrStencilPixelFormat(it->second.pixelFormat) ||
                ct == MTLTextureTypeTextureBuffer ||
                ct == MTLTextureType1D ||
                ct == MTLTextureType1DArray ||
                c.mip_level >= [cTex mipmapLevelCount]) {
                continue;
            }
            if (ct == MTLTextureType3D) {
                NSUInteger mipD = std::max<NSUInteger>(1u, [cTex depth] >> c.mip_level);
                if (c.slice >= mipD) continue;
            } else {
                NSUInteger cSlices = [cTex arrayLength] * ((ct == MTLTextureTypeCube || ct == MTLTextureTypeCubeArray) ? 6u : 1u);
                if (c.slice >= std::max<NSUInteger>(1u, cSlices)) continue;
            }
            NSUInteger cSamples = std::max<NSUInteger>(1u, [cTex sampleCount]);
            if (passSampleCount == 0u) passSampleCount = cSamples;
            else if (cSamples != passSampleCount) continue;

            bool memoryless = (it->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS);
            MTLRenderPassColorAttachmentDescriptor *ca = rp.colorAttachments[i];
            ca.texture = cTex;
            ca.level = c.mip_level;
            if (ct == MTLTextureType3D) {
                ca.slice = 0;
                ca.depthPlane = c.slice;
            } else {
                ca.slice = c.slice;
            }
            ca.loadAction = memoryless && c.load_action == 0 ? MTLLoadActionDontCare : ToMetalLoadAction(c.load_action);
            ca.storeAction = memoryless ? MTLStoreActionDontCare : ToMetalStoreAction(c.store_action);
            if (rbx_metal::IsIntegerPixelFormat(it->second.pixelFormat)) {
                auto decodeIntClear = [&](float v) -> double {
                    if (IsSignedIntegerClearFormat(it->second.pixelFormat)) {
                        int32_t sv = 0;
                        std::memcpy(&sv, &v, sizeof(sv));
                        return static_cast<double>(sv);
                    }
                    uint32_t uv = 0;
                    std::memcpy(&uv, &v, sizeof(uv));
                    return static_cast<double>(uv);
                };
                ca.clearColor = MTLClearColorMake(
                    decodeIntClear(c.clear_r),
                    decodeIntClear(c.clear_g),
                    decodeIntClear(c.clear_b),
                    decodeIntClear(c.clear_a));
            } else {
                ca.clearColor = MTLClearColorMake(
                    std::isfinite(c.clear_r) ? c.clear_r : 0.0,
                    std::isfinite(c.clear_g) ? c.clear_g : 0.0,
                    std::isfinite(c.clear_b) ? c.clear_b : 0.0,
                    std::isfinite(c.clear_a) ? c.clear_a : 1.0);
            }
            rpColorFormats[i] = [cTex pixelFormat];
            rpColorHandles[i] = c.texture;
            rpColorSlices[i] = c.slice;
            rpColorMips[i] = c.mip_level;
            rpColorActiveCount++;
            hasAnyAttachment = true;
            if (c.slice != 0u) anyNonZeroSlice = true;
            accumRtDim(cTex, c.mip_level);
            accumLayerCount(cTex, c.slice, c.mip_level);
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = nextSeq;
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, cTex);
        }

        if (pass_desc->depth_texture != 0) {
            auto dit = ctx->textures.find(pass_desc->depth_texture);
            if (dit != ctx->textures.end() && dit->second.texture) {
                id<MTLTexture> dTex = dit->second.texture;
                MTLTextureType dt = [dTex textureType];
                NSUInteger dSlices = [dTex arrayLength] * ((dt == MTLTextureTypeCube || dt == MTLTextureTypeCubeArray) ? 6u : 1u);
                NSUInteger dSamples = std::max<NSUInteger>(1u, [dTex sampleCount]);
                if (dt != MTLTextureType3D &&
                    dt != MTLTextureTypeTextureBuffer &&
                    dt != MTLTextureType1D &&
                    dt != MTLTextureType1DArray &&
                    rbx_metal::HasDepthAspect(dit->second.pixelFormat) &&
                    ([dTex usage] & MTLTextureUsageRenderTarget) != 0 &&
                    pass_desc->depth_mip < [dTex mipmapLevelCount] &&
                    pass_desc->depth_slice < std::max<NSUInteger>(1u, dSlices) &&
                    (passSampleCount == 0u || dSamples == passSampleCount)) {
                    if (passSampleCount == 0u) passSampleCount = dSamples;
                    bool memoryless = (dit->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS);
                    rp.depthAttachment.texture = dTex;
                    rp.depthAttachment.level = pass_desc->depth_mip;
                    rp.depthAttachment.slice = pass_desc->depth_slice;
                    rp.depthAttachment.loadAction =
                        memoryless && pass_desc->depth_load_action == 0 ? MTLLoadActionDontCare : ToMetalLoadAction(pass_desc->depth_load_action);
                    rp.depthAttachment.storeAction = memoryless ? MTLStoreActionDontCare : ToMetalStoreAction(pass_desc->depth_store_action);
                    rp.depthAttachment.clearDepth =
                        std::isfinite(pass_desc->clear_depth) ? std::clamp(pass_desc->clear_depth, 0.0, 1.0) : 1.0;
                    rpDepthFormat = [dTex pixelFormat];
                    rpDepthHandle = pass_desc->depth_texture;
                    rpDepthSlice = pass_desc->depth_slice;
                    rpDepthMip = pass_desc->depth_mip;
                    hasAnyAttachment = true;
                    if (pass_desc->depth_slice != 0u) anyNonZeroSlice = true;
                    accumRtDim(dTex, pass_desc->depth_mip);
                    accumLayerCount(dTex, pass_desc->depth_slice, pass_desc->depth_mip);
                    dit->second.lastActiveCmdTag = ctx->activeCmdTag;
                    dit->second.lastUsedCmdSeq = nextSeq;
                    rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dTex);
                }
            }
        }

        if (pass_desc->stencil_texture != 0) {
            auto sit = ctx->textures.find(pass_desc->stencil_texture);
            if (sit != ctx->textures.end() && sit->second.texture) {
                id<MTLTexture> sTex = sit->second.texture;
                MTLTextureType st = [sTex textureType];
                NSUInteger sSlices = [sTex arrayLength] * ((st == MTLTextureTypeCube || st == MTLTextureTypeCubeArray) ? 6u : 1u);
                NSUInteger sSamples = std::max<NSUInteger>(1u, [sTex sampleCount]);
                if (st != MTLTextureType3D &&
                    st != MTLTextureTypeTextureBuffer &&
                    st != MTLTextureType1D &&
                    st != MTLTextureType1DArray &&
                    rbx_metal::HasStencilAspect(sit->second.pixelFormat) &&
                    ([sTex usage] & MTLTextureUsageRenderTarget) != 0 &&
                    pass_desc->stencil_mip < [sTex mipmapLevelCount] &&
                    pass_desc->stencil_slice < std::max<NSUInteger>(1u, sSlices) &&
                    (passSampleCount == 0u || sSamples == passSampleCount)) {
                    if (passSampleCount == 0u) passSampleCount = sSamples;
                    bool memoryless = (sit->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS);
                    rp.stencilAttachment.texture = sTex;
                    rp.stencilAttachment.level = pass_desc->stencil_mip;
                    rp.stencilAttachment.slice = pass_desc->stencil_slice;
                    rp.stencilAttachment.loadAction =
                        memoryless && pass_desc->stencil_load_action == 0 ? MTLLoadActionDontCare : ToMetalLoadAction(pass_desc->stencil_load_action);
                    rp.stencilAttachment.storeAction = memoryless ? MTLStoreActionDontCare : ToMetalStoreAction(pass_desc->stencil_store_action);
                    rp.stencilAttachment.clearStencil = pass_desc->clear_stencil;
                    rpStencilFormat = [sTex pixelFormat];
                    rpStencilHandle = pass_desc->stencil_texture;
                    rpStencilSlice = pass_desc->stencil_slice;
                    rpStencilMip = pass_desc->stencil_mip;
                    hasAnyAttachment = true;
                    if (pass_desc->stencil_slice != 0u) anyNonZeroSlice = true;
                    accumRtDim(sTex, pass_desc->stencil_mip);
                    accumLayerCount(sTex, pass_desc->stencil_slice, pass_desc->stencil_mip);
                    sit->second.lastActiveCmdTag = ctx->activeCmdTag;
                    sit->second.lastUsedCmdSeq = nextSeq;
                    rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, sTex);
                }
            }
        }

        if (rtW == 0u) rtW = std::max(1u, pass_desc->render_width);
        if (rtH == 0u) rtH = std::max(1u, pass_desc->render_height);
        if (pass_desc->render_width > 0u) rtW = std::min(rtW, pass_desc->render_width);
        if (pass_desc->render_height > 0u) rtH = std::min(rtH, pass_desc->render_height);

        if (!hasAnyAttachment) {
            rp.defaultRasterSampleCount = 1;
            rp.renderTargetWidth = std::max(1u, rtW);
            rp.renderTargetHeight = std::max(1u, rtH);
        } else if (pass_desc->reserved[0] == 0u && !anyNonZeroSlice && commonLayerCount > 1u && commonLayerCount != NSUIntegerMax) {
            rp.renderTargetArrayLength = commonLayerCount;
        }

        bool hasVisBuf = (ctx->visibilityBuffer != nil);
        if (hasVisBuf) {
            rp.visibilityResultBuffer = ctx->visibilityBuffer;
        }

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        if (!enc) return RBX_METAL_ERR_INTERNAL;
        ctx->renderEnc = enc;
        ctx->boundRenderPso = nil;
        ctx->renderPassStartedAt = std::chrono::steady_clock::now();
        ctx->activeRenderPassHasVisibilityBuffer = hasVisBuf;
        ctx->activeRenderWidth = std::max(1u, rtW);
        ctx->activeRenderHeight = std::max(1u, rtH);
        for (uint32_t i = 0u; i < 8u; ++i) {
            ctx->activeColorFormats[i] = rpColorFormats[i];
            ctx->activeColorHandles[i] = rpColorHandles[i];
            ctx->activeColorSlices[i] = rpColorSlices[i];
            ctx->activeColorMips[i] = rpColorMips[i];
        }
        ctx->activeColorCount = rpColorActiveCount;
        ctx->activeDepthFormat = rpDepthFormat;
        ctx->activeStencilFormat = rpStencilFormat;
        ctx->activeDepthHandle = rpDepthHandle;
        ctx->activeDepthSlice = rpDepthSlice;
        ctx->activeDepthMip = rpDepthMip;
        ctx->activeStencilHandle = rpStencilHandle;
        ctx->activeStencilSlice = rpStencilSlice;
        ctx->activeStencilMip = rpStencilMip;
        ctx->activeSampleCount = static_cast<uint32_t>(passSampleCount > 0u ? passSampleCount : 1u);
        ctx->lastBoundDsState = nil;
        ctx->lastFrontStencilRef = 0u;
        ctx->lastBackStencilRef = 0u;
        ctx->lastCullMode = MTLCullModeNone;
        ctx->lastFrontWinding = MTLWindingClockwise;
        ctx->lastDepthClipMode = MTLDepthClipModeClip;
        ctx->lastFillMode = MTLTriangleFillModeFill;
        ctx->lastBiasUnits = 0.0f;
        ctx->lastBiasSlope = 0.0f;
        ctx->lastBiasClamp = 0.0f;
        ctx->lastViewportCount = 0u;
        ctx->lastScissorCount = 0u;
        ctx->boundRenderReqVertMask = 0u;
        ctx->boundRenderReqFragMask = 0u;
        ctx->boundVertexBufMask = 0u;
        ctx->boundFragmentBufMask = 0u;
        if (ctx->activeQueryHandle != 0 && hasVisBuf && ctx->visibilityBuffer) {
            auto qit = ctx->queries.find(ctx->activeQueryHandle);
            if (qit != ctx->queries.end()) {
                BindQuerySlotForRenderPassLocked(ctx, enc, qit->second);
            }
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_end_render_pass(rbx_metal_device_t device) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (ctx->renderEnc) {
            rbx_metal::EndActiveEncodersLocked(ctx);
        }
        if (ctx->activeCmd &&
            ((ctx->urgentFlushRequested.exchange(false, std::memory_order_acq_rel)) ||
             (ctx->pendingSignalSync > 0ull && ctx->asyncState &&
              ctx->asyncState->waitingSyncTarget.load(std::memory_order_acquire) > 0ull &&
              ctx->pendingSignalSync >= ctx->asyncState->waitingSyncTarget.load(std::memory_order_acquire)))) {
            rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
        }
        return RBX_METAL_OK;
    }
}

static bool IsSignedIntegerClearFormat(uint32_t fmt) {
    switch (fmt) {
        case RBX_METAL_FMT_R8_SINT:
        case RBX_METAL_FMT_RG8_SINT:
        case RBX_METAL_FMT_RGBA8_SINT:
        case RBX_METAL_FMT_R16_SINT:
        case RBX_METAL_FMT_RG16_SINT:
        case RBX_METAL_FMT_RGBA16_SINT:
        case RBX_METAL_FMT_R32_SINT:
        case RBX_METAL_FMT_RG32_SINT:
        case RBX_METAL_FMT_RGBA32_SINT:
            return true;
        default:
            return false;
    }
}

rbx_metal_status_t rbx_metal_cmd_clear_color_rect(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t slice,
    uint32_t x,
    uint32_t y,
    uint32_t width,
    uint32_t height,
    uint32_t write_mask,
    float r,
    float g,
    float b,
    float a) {
    uint32_t mask4 = write_mask & 0xFu;
    if (texture == 0u || width == 0u || height == 0u || mask4 == 0u) {
        return RBX_METAL_OK;
    }
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->textures.find(texture);
        if (it == ctx->textures.end() || !it->second.texture) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        id<MTLTexture> dstTex = it->second.texture;
        MTLTextureType dt = [dstTex textureType];
        if (rbx_metal::IsDepthOrStencilPixelFormat(it->second.pixelFormat) ||
            ([dstTex usage] & MTLTextureUsageRenderTarget) == 0 ||
            dt == MTLTextureTypeTextureBuffer ||
            dt == MTLTextureType1D ||
            dt == MTLTextureType1DArray) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }

        if (dt == MTLTextureType3D) {
            if (slice >= std::max<NSUInteger>(1u, [dstTex depth])) return RBX_METAL_ERR_INVALID_ARG;
        } else {
            NSUInteger slices = [dstTex arrayLength] * ((dt == MTLTextureTypeCube || dt == MTLTextureTypeCubeArray) ? 6u : 1u);
            if (slice >= std::max<NSUInteger>(1u, slices)) return RBX_METAL_ERR_INVALID_ARG;
        }

        uint32_t rtW = static_cast<uint32_t>(std::max<NSUInteger>(1u, [dstTex width]));
        uint32_t rtH = static_cast<uint32_t>(std::max<NSUInteger>(1u, [dstTex height]));
        if (x >= rtW || y >= rtH) return RBX_METAL_OK;
        uint32_t cw = std::min(width, rtW - x);
        uint32_t ch = std::min(height, rtH - y);
        if (cw == 0u || ch == 0u) return RBX_METAL_OK;

        MTLPixelFormat mtlFmt = [dstTex pixelFormat];
        if (mtlFmt == MTLPixelFormatInvalid) return RBX_METAL_ERR_UNSUPPORTED;
        NSUInteger sampleCount = std::max<NSUInteger>(1u, [dstTex sampleCount]);

        id<MTLFunction> fragFn = ctx->clearFragFloatFn;
        if (rbx_metal::IsIntegerPixelFormat(it->second.pixelFormat)) {
            fragFn = IsSignedIntegerClearFormat(it->second.pixelFormat) ? ctx->clearFragSintFn : ctx->clearFragUintFn;
        }
        if (!ctx->clearVertFn || !fragFn) return RBX_METAL_ERR_INTERNAL;

        uint32_t fmtKind = (fragFn == ctx->clearFragSintFn) ? 2u : ((fragFn == ctx->clearFragUintFn) ? 1u : 0u);

        struct ClearUniforms {
            float rect01[4];
            float color[4];
        } uniforms{};
        auto finiteOrZero = [](float v) -> float { return std::isfinite(v) ? v : 0.0f; };
        uniforms.rect01[0] = static_cast<float>(x) / static_cast<float>(rtW);
        uniforms.rect01[1] = static_cast<float>(y) / static_cast<float>(rtH);
        uniforms.rect01[2] = static_cast<float>(x + cw) / static_cast<float>(rtW);
        uniforms.rect01[3] = static_cast<float>(y + ch) / static_cast<float>(rtH);
        if (rbx_metal::IsIntegerPixelFormat(it->second.pixelFormat)) {
            std::memcpy(&uniforms.color[0], &r, sizeof(float));
            std::memcpy(&uniforms.color[1], &g, sizeof(float));
            std::memcpy(&uniforms.color[2], &b, sizeof(float));
            std::memcpy(&uniforms.color[3], &a, sizeof(float));
        } else {
            uniforms.color[0] = finiteOrZero(r);
            uniforms.color[1] = finiteOrZero(g);
            uniforms.color[2] = finiteOrZero(b);
            uniforms.color[3] = finiteOrZero(a);
        }

        // TBDR fast path: keep the active render pass open when clearing the currently bound single color attachment
        if (ctx->renderEnc != nil &&
            ctx->activeQueryHandle == 0u &&
            ctx->activeColorCount == 1u &&
            ctx->activeColorHandles[0] == texture &&
            ctx->activeColorSlices[0] == slice &&
            ctx->activeColorMips[0] == 0u &&
            rtW == ctx->activeRenderWidth &&
            rtH == ctx->activeRenderHeight &&
            ctx->activeSampleCount == sampleCount &&
            (ctx->boundVertexBufMask & (1u << 30)) == 0u &&
            (ctx->boundFragmentBufMask & (1u << 30)) == 0u) {
            id<MTLRenderPipelineState> inPassPso = GetOrCreateInPassClearColorPipelineLocked(
                ctx,
                mtlFmt,
                ctx->activeDepthFormat,
                ctx->activeStencilFormat,
                sampleCount,
                fragFn,
                fmtKind,
                mask4);
            id<MTLDepthStencilState> noDepthDs = rbx_metal::GetOrCreateDepthStencilStateLocked(
                ctx, false, MTLCompareFunctionAlways);
            if (inPassPso && noDepthDs) {
                id<MTLRenderCommandEncoder> enc = ctx->renderEnc;
                MTLViewport vp{0.0, 0.0, static_cast<double>(rtW), static_cast<double>(rtH), 0.0, 1.0};
                MTLScissorRect sc{x, y, cw, ch};
                [enc setViewport:vp];
                [enc setScissorRect:sc];
                [enc setCullMode:MTLCullModeNone];
                [enc setTriangleFillMode:MTLTriangleFillModeFill];
                [enc setDepthClipMode:MTLDepthClipModeClip];
                [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                [enc setDepthStencilState:noDepthDs];
                [enc setRenderPipelineState:inPassPso];
                [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:30];
                [enc setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:30];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                RestoreDynamicRenderStateLocked(ctx);
                it->second.lastActiveCmdTag = ctx->activeCmdTag;
                it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dstTex);
                return RBX_METAL_OK;
            }
        }

        if (it->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        bool fullClear = (x == 0u && y == 0u && cw == rtW && ch == rtH &&
                          mask4 == 0xFu && fmtKind == 0u);
        if (fullClear) {
            rbx_metal::EndActiveEncodersLocked(ctx);
            id<MTLCommandBuffer> cmd = rbx_metal::EnsureCommandBufferLocked(ctx);
            if (!cmd) return RBX_METAL_ERR_INTERNAL;
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = dstTex;
            rp.colorAttachments[0].level = 0;
            if (dt == MTLTextureType3D) {
                rp.colorAttachments[0].slice = 0;
                rp.colorAttachments[0].depthPlane = slice;
            } else {
                rp.colorAttachments[0].slice = slice;
            }
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(
                uniforms.color[0], uniforms.color[1], uniforms.color[2], uniforms.color[3]);
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
            if (!enc) return RBX_METAL_ERR_INTERNAL;
            [enc endEncoding];
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dstTex);
            return RBX_METAL_OK;
        }

        uint64_t psoKey = (static_cast<uint64_t>(mtlFmt) << 20) |
                          (static_cast<uint64_t>(sampleCount) << 8) |
                          (static_cast<uint64_t>(fmtKind) << 4) |
                          static_cast<uint64_t>(mask4);
        id<MTLRenderPipelineState> pso = nil;
        auto pit = ctx->clearPipelines.find(psoKey);
        if (pit != ctx->clearPipelines.end()) {
            pso = pit->second;
        } else {
            MTLRenderPipelineDescriptor *rpDesc = [[MTLRenderPipelineDescriptor alloc] init];
            rpDesc.vertexFunction = ctx->clearVertFn;
            rpDesc.fragmentFunction = fragFn;
            rpDesc.rasterSampleCount = sampleCount;
            rpDesc.colorAttachments[0].pixelFormat = mtlFmt;
            rpDesc.colorAttachments[0].blendingEnabled = NO;
            MTLColorWriteMask mtlMask = MTLColorWriteMaskNone;
            if (mask4 & 1u) mtlMask |= MTLColorWriteMaskRed;
            if (mask4 & 2u) mtlMask |= MTLColorWriteMaskGreen;
            if (mask4 & 4u) mtlMask |= MTLColorWriteMaskBlue;
            if (mask4 & 8u) mtlMask |= MTLColorWriteMaskAlpha;
            rpDesc.colorAttachments[0].writeMask = mtlMask;
            NSError *err = nil;
            @try {
                pso = [ctx->device newRenderPipelineStateWithDescriptor:rpDesc error:&err];
            } @catch (NSException *) {
                pso = nil;
            }
            if (pso) {
                ctx->clearPipelines.emplace(psoKey, pso);
            }
        }
        if (!pso) return RBX_METAL_ERR_PIPELINE;

        rbx_metal::EndActiveEncodersLocked(ctx);
        id<MTLCommandBuffer> cmd = rbx_metal::EnsureCommandBufferLocked(ctx);
        if (!cmd) return RBX_METAL_ERR_INTERNAL;

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dstTex;
        rp.colorAttachments[0].level = 0;
        if (dt == MTLTextureType3D) {
            rp.colorAttachments[0].slice = 0;
            rp.colorAttachments[0].depthPlane = slice;
        } else {
            rp.colorAttachments[0].slice = slice;
        }
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        if (!enc) return RBX_METAL_ERR_INTERNAL;

        MTLViewport vp{0.0, 0.0, static_cast<double>(rtW), static_cast<double>(rtH), 0.0, 1.0};
        MTLScissorRect sc{x, y, cw, ch};
        [enc setViewport:vp];
        [enc setScissorRect:sc];
        [enc setRenderPipelineState:pso];
        [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:30];
        [enc setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:30];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        it->second.lastActiveCmdTag = ctx->activeCmdTag;
        it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dstTex);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_clear_depth_stencil_rect(
    rbx_metal_device_t device,
    rbx_metal_texture_t texture,
    uint32_t slice,
    uint32_t x,
    uint32_t y,
    uint32_t width,
    uint32_t height,
    uint8_t clear_depth,
    float depth,
    uint8_t clear_stencil,
    uint32_t stencil_mask,
    uint32_t stencil_value) {
    uint32_t sMask = stencil_mask & 0xFFu;
    if (texture == 0u || width == 0u || height == 0u || (clear_depth == 0u && (clear_stencil == 0u || sMask == 0u))) {
        return RBX_METAL_OK;
    }
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->textures.find(texture);
        if (it == ctx->textures.end() || !it->second.texture) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        id<MTLTexture> dTex = it->second.texture;
        MTLTextureType dt = [dTex textureType];
        bool hasDepth = rbx_metal::HasDepthAspect(it->second.pixelFormat);
        bool hasStencil = rbx_metal::HasStencilAspect(it->second.pixelFormat);
        bool doDepth = (clear_depth != 0u && hasDepth);
        bool doStencil = (clear_stencil != 0u && hasStencil && sMask != 0u);
        if (!doDepth && !doStencil) {
            return RBX_METAL_OK;
        }
        if (([dTex usage] & MTLTextureUsageRenderTarget) == 0 ||
            dt == MTLTextureTypeTextureBuffer ||
            dt == MTLTextureType1D ||
            dt == MTLTextureType1DArray ||
            dt == MTLTextureType3D) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        NSUInteger slices = [dTex arrayLength] * ((dt == MTLTextureTypeCube || dt == MTLTextureTypeCubeArray) ? 6u : 1u);
        if (slice >= std::max<NSUInteger>(1u, slices)) {
            return RBX_METAL_ERR_INVALID_ARG;
        }

        uint32_t rtW = static_cast<uint32_t>(std::max<NSUInteger>(1u, [dTex width]));
        uint32_t rtH = static_cast<uint32_t>(std::max<NSUInteger>(1u, [dTex height]));
        if (x >= rtW || y >= rtH) return RBX_METAL_OK;
        uint32_t cw = std::min(width, rtW - x);
        uint32_t ch = std::min(height, rtH - y);
        if (cw == 0u || ch == 0u) return RBX_METAL_OK;

        MTLPixelFormat mtlFmt = [dTex pixelFormat];
        if (mtlFmt == MTLPixelFormatInvalid || !ctx->clearDepthVertFn) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        MTLPixelFormat dFmt = hasDepth ? mtlFmt : MTLPixelFormatInvalid;
        MTLPixelFormat sFmt = hasStencil ? mtlFmt : MTLPixelFormatInvalid;
        NSUInteger sampleCount = std::max<NSUInteger>(1u, [dTex sampleCount]);

        id<MTLDepthStencilState> dsState = nil;
        if (!doStencil) {
            dsState = rbx_metal::GetOrCreateDepthStencilStateLocked(ctx, doDepth, MTLCompareFunctionAlways);
        } else {
            uint64_t dsKey = (1ull << 62) |
                             (doDepth ? (1ull << 16) : 0ull) |
                             static_cast<uint64_t>(sMask);
            auto dsIt = ctx->depthStencilCache.find(dsKey);
            if (dsIt != ctx->depthStencilCache.end()) {
                dsState = dsIt->second;
            } else {
                MTLDepthStencilDescriptor *dsDesc = [[MTLDepthStencilDescriptor alloc] init];
                dsDesc.depthCompareFunction = MTLCompareFunctionAlways;
                dsDesc.depthWriteEnabled = doDepth ? YES : NO;
                MTLStencilDescriptor *stDesc = [[MTLStencilDescriptor alloc] init];
                stDesc.stencilCompareFunction = MTLCompareFunctionAlways;
                stDesc.stencilFailureOperation = MTLStencilOperationKeep;
                stDesc.depthFailureOperation = MTLStencilOperationKeep;
                stDesc.depthStencilPassOperation = MTLStencilOperationReplace;
                stDesc.readMask = 0xFFu;
                stDesc.writeMask = sMask;
                dsDesc.frontFaceStencil = stDesc;
                dsDesc.backFaceStencil = stDesc;
                dsState = [ctx->device newDepthStencilStateWithDescriptor:dsDesc];
                if (dsState) {
                    ctx->depthStencilCache.emplace(dsKey, dsState);
                }
            }
        }
        if (!dsState) return RBX_METAL_ERR_INTERNAL;

        struct ClearUniforms {
            float rect01[4];
            float color[4];
        } uniforms{};
        uniforms.rect01[0] = static_cast<float>(x) / static_cast<float>(rtW);
        uniforms.rect01[1] = static_cast<float>(y) / static_cast<float>(rtH);
        uniforms.rect01[2] = static_cast<float>(x + cw) / static_cast<float>(rtW);
        uniforms.rect01[3] = static_cast<float>(y + ch) / static_cast<float>(rtH);
        uniforms.color[0] = std::isfinite(depth) ? std::clamp(depth, 0.0f, 1.0f) : 1.0f;

        bool matchActiveDepth = !doDepth || (ctx->activeDepthHandle == texture && ctx->activeDepthSlice == slice && ctx->activeDepthMip == 0u);
        bool matchActiveStencil = !doStencil || (ctx->activeStencilHandle == texture && ctx->activeStencilSlice == slice && ctx->activeStencilMip == 0u);
        if (ctx->renderEnc != nil &&
            ctx->activeQueryHandle == 0u &&
            ctx->activeColorCount <= 8u &&
            matchActiveDepth &&
            matchActiveStencil &&
            rtW == ctx->activeRenderWidth &&
            rtH == ctx->activeRenderHeight &&
            ctx->activeSampleCount == sampleCount &&
            (ctx->boundVertexBufMask & (1u << 30)) == 0u) {
            id<MTLRenderPipelineState> inPassPso = GetOrCreateInPassClearDepthPipelineLocked(
                ctx, ctx->activeColorFormats, ctx->activeColorCount,
                ctx->activeDepthFormat, ctx->activeStencilFormat, sampleCount);
            if (inPassPso) {
                id<MTLRenderCommandEncoder> enc = ctx->renderEnc;
                MTLViewport vp{0.0, 0.0, static_cast<double>(rtW), static_cast<double>(rtH), 0.0, 1.0};
                MTLScissorRect sc{x, y, cw, ch};
                [enc setViewport:vp];
                [enc setScissorRect:sc];
                [enc setCullMode:MTLCullModeNone];
                [enc setTriangleFillMode:MTLTriangleFillModeFill];
                [enc setDepthClipMode:MTLDepthClipModeClip];
                [enc setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                [enc setRenderPipelineState:inPassPso];
                [enc setDepthStencilState:dsState];
                [enc setStencilReferenceValue:(stencil_value & 0xFFu)];
                [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:30];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                RestoreDynamicRenderStateLocked(ctx);
                it->second.lastActiveCmdTag = ctx->activeCmdTag;
                it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dTex);
                return RBX_METAL_OK;
            }
        }

        if (it->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        bool fullDsClear = (x == 0u && y == 0u && cw == rtW && ch == rtH &&
                            (!doStencil || (sMask & 0xFFu) == 0xFFu));
        if (fullDsClear) {
            rbx_metal::EndActiveEncodersLocked(ctx);
            id<MTLCommandBuffer> cmd = rbx_metal::EnsureCommandBufferLocked(ctx);
            if (!cmd) return RBX_METAL_ERR_INTERNAL;
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            if (doDepth) {
                rp.depthAttachment.texture = dTex;
                rp.depthAttachment.level = 0u;
                rp.depthAttachment.slice = slice;
                rp.depthAttachment.loadAction = MTLLoadActionClear;
                rp.depthAttachment.clearDepth = uniforms.color[0];
                rp.depthAttachment.storeAction = MTLStoreActionStore;
            }
            if (doStencil) {
                rp.stencilAttachment.texture = dTex;
                rp.stencilAttachment.level = 0u;
                rp.stencilAttachment.slice = slice;
                rp.stencilAttachment.loadAction = MTLLoadActionClear;
                rp.stencilAttachment.clearStencil = stencil_value & 0xFFu;
                rp.stencilAttachment.storeAction = MTLStoreActionStore;
            }
            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
            if (!enc) return RBX_METAL_ERR_INTERNAL;
            [enc endEncoding];
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dTex);
            return RBX_METAL_OK;
        }

        uint64_t psoKey = (static_cast<uint64_t>(dFmt) << 24) |
                          (static_cast<uint64_t>(sFmt) << 12) |
                          static_cast<uint64_t>(sampleCount);
        id<MTLRenderPipelineState> pso = nil;
        auto pit = ctx->clearDepthPipelines.find(psoKey);
        if (pit != ctx->clearDepthPipelines.end()) {
            pso = pit->second;
        } else {
            MTLRenderPipelineDescriptor *rpDesc = [[MTLRenderPipelineDescriptor alloc] init];
            rpDesc.vertexFunction = ctx->clearDepthVertFn;
            rpDesc.fragmentFunction = nil;
            rpDesc.depthAttachmentPixelFormat = dFmt;
            rpDesc.stencilAttachmentPixelFormat = sFmt;
            rpDesc.rasterSampleCount = sampleCount;
            NSError *err = nil;
            @try {
                pso = [ctx->device newRenderPipelineStateWithDescriptor:rpDesc error:&err];
            } @catch (NSException *) {
                pso = nil;
            }
            if (!pso) return RBX_METAL_ERR_PIPELINE;
            ctx->clearDepthPipelines.emplace(psoKey, pso);
        }

        rbx_metal::EndActiveEncodersLocked(ctx);
        id<MTLCommandBuffer> cmd = rbx_metal::EnsureCommandBufferLocked(ctx);
        if (!cmd) return RBX_METAL_ERR_INTERNAL;

        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        if (hasDepth) {
            rp.depthAttachment.texture = dTex;
            rp.depthAttachment.level = 0u;
            rp.depthAttachment.slice = slice;
            rp.depthAttachment.loadAction = MTLLoadActionLoad;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
        }
        if (hasStencil) {
            rp.stencilAttachment.texture = dTex;
            rp.stencilAttachment.level = 0u;
            rp.stencilAttachment.slice = slice;
            rp.stencilAttachment.loadAction = MTLLoadActionLoad;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
        }

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        if (!enc) return RBX_METAL_ERR_INTERNAL;

        MTLViewport vp{0.0, 0.0, static_cast<double>(rtW), static_cast<double>(rtH), 0.0, 1.0};
        MTLScissorRect sc{x, y, cw, ch};
        [enc setViewport:vp];
        [enc setScissorRect:sc];
        [enc setRenderPipelineState:pso];
        [enc setDepthStencilState:dsState];
        [enc setStencilReferenceValue:(stencil_value & 0xFFu)];
        [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:30];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];
        it->second.lastActiveCmdTag = ctx->activeCmdTag;
        it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dTex);
        return RBX_METAL_OK;
    }
}

uint32_t rbx_metal_cmd_is_render_pass_active(rbx_metal_device_t device) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return 0u;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ctx->renderEnc != nil ? 1u : 0u;
}

rbx_metal_status_t rbx_metal_cmd_set_render_pipeline(
    rbx_metal_device_t device,
    rbx_metal_pipeline_t pipeline) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    if (!ctx->renderEnc) return RBX_METAL_ERR_INVALID_ARG;
    auto it = ctx->pipelines.find(pipeline);
    if (it == ctx->pipelines.end() || it->second.isCompute || !it->second.renderPso) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    const auto &prec = it->second;
    bool compatible = (prec.sampleCount == ctx->activeSampleCount) &&
                      (prec.depthFormat == ctx->activeDepthFormat) &&
                      (prec.stencilFormat == ctx->activeStencilFormat);
    for (uint32_t i = 0u; i < 8u && compatible; ++i) {
        if (prec.colorFormats[i] != ctx->activeColorFormats[i]) {
            compatible = false;
        }
    }
    if (!compatible) {
        ctx->boundRenderPso = nil;
        ctx->boundRenderReqVertMask = 0u;
        ctx->boundRenderReqFragMask = 0u;
        return RBX_METAL_ERR_PIPELINE;
    }
    if (ctx->boundRenderPso != prec.renderPso) {
        [ctx->renderEnc setRenderPipelineState:prec.renderPso];
        ctx->boundRenderPso = prec.renderPso;
    }
    ctx->boundRenderReqVertMask = prec.requiredVertexBufMask;
    ctx->boundRenderReqFragMask = prec.requiredFragmentBufMask;
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_set_compute_pipeline(
    rbx_metal_device_t device,
    rbx_metal_pipeline_t pipeline) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->pipelines.find(pipeline);
        if (it == ctx->pipelines.end() || !it->second.isCompute || !it->second.computePso) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        id<MTLComputeCommandEncoder> enc = rbx_metal::EnsureComputeEncoderLocked(ctx);
        if (!enc) return RBX_METAL_ERR_INTERNAL;
        if (ctx->boundComputePso != it->second.computePso) {
            [enc setComputePipelineState:it->second.computePso];
            ctx->boundComputePso = it->second.computePso;
        }
        ctx->boundTgX = it->second.tgSizeX;
        ctx->boundTgY = it->second.tgSizeY;
        ctx->boundTgZ = it->second.tgSizeZ;
        ctx->boundComputeReqBufMask = it->second.requiredComputeBufMask;
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_set_depth_stencil_state(
    rbx_metal_device_t device,
    const rbx_metal_depth_stencil_desc_t *desc,
    uint32_t front_stencil_ref,
    uint32_t back_stencil_ref) {
    if (!desc) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->renderEnc) return RBX_METAL_OK;

        uint64_t key = HashDepthStencil(*desc);
        id<MTLDepthStencilState> ds = nil;
        auto it = ctx->depthStencilCache.find(key);
        if (it != ctx->depthStencilCache.end()) {
            ds = it->second;
        } else {
            MTLDepthStencilDescriptor *dd = [[MTLDepthStencilDescriptor alloc] init];
            dd.depthWriteEnabled = (desc->depth_test_enable && desc->depth_write_enable) ? YES : NO;
            dd.depthCompareFunction = desc->depth_test_enable ? ToDsCompare(desc->depth_compare) : MTLCompareFunctionAlways;
            if (desc->stencil_enable) {
                MTLStencilDescriptor *f = [[MTLStencilDescriptor alloc] init];
                f.stencilCompareFunction = ToDsCompare(desc->front_compare);
                f.stencilFailureOperation = ToDsStencilOp(desc->front_fail_op);
                f.depthFailureOperation = ToDsStencilOp(desc->front_depth_fail_op);
                f.depthStencilPassOperation = ToDsStencilOp(desc->front_pass_op);
                f.readMask = desc->front_read_mask;
                f.writeMask = desc->front_write_mask;
                dd.frontFaceStencil = f;

                MTLStencilDescriptor *b = [[MTLStencilDescriptor alloc] init];
                b.stencilCompareFunction = ToDsCompare(desc->back_compare);
                b.stencilFailureOperation = ToDsStencilOp(desc->back_fail_op);
                b.depthFailureOperation = ToDsStencilOp(desc->back_depth_fail_op);
                b.depthStencilPassOperation = ToDsStencilOp(desc->back_pass_op);
                b.readMask = desc->back_read_mask;
                b.writeMask = desc->back_write_mask;
                dd.backFaceStencil = b;
            }
            @try {
                ds = [ctx->device newDepthStencilStateWithDescriptor:dd];
            } @catch (NSException *) {
                ds = nil;
            }
            if (ds) {
                ctx->depthStencilCache.emplace(key, ds);
            }
        }
        if (ds) {
            [ctx->renderEnc setDepthStencilState:ds];
            ctx->lastBoundDsState = ds;
        }
        ctx->lastFrontStencilRef = front_stencil_ref;
        ctx->lastBackStencilRef = back_stencil_ref;
        if (front_stencil_ref == back_stencil_ref) {
            [ctx->renderEnc setStencilReferenceValue:front_stencil_ref];
        } else {
            [ctx->renderEnc setStencilFrontReferenceValue:front_stencil_ref backReferenceValue:back_stencil_ref];
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_set_rasterizer_state(
    rbx_metal_device_t device,
    uint32_t cull_mode,
    uint32_t front_face,
    uint32_t depth_clip_mode,
    uint32_t fill_mode,
    float bias_slope,
    float bias_units,
    float bias_clamp) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->renderEnc) return RBX_METAL_OK;

        MTLCullMode mc = MTLCullModeNone;
        if (cull_mode == 1u) mc = MTLCullModeFront;
        else if (cull_mode == 2u) mc = MTLCullModeBack;
        MTLWinding winding = (front_face == 0u ? MTLWindingClockwise : MTLWindingCounterClockwise);
        MTLDepthClipMode clipMode = (depth_clip_mode != 0u ? MTLDepthClipModeClamp : MTLDepthClipModeClip);
        MTLTriangleFillMode fmode = (fill_mode != 0u ? MTLTriangleFillModeLines : MTLTriangleFillModeFill);
        float bUnits = std::isfinite(bias_units) ? bias_units : 0.0f;
        float bSlope = std::isfinite(bias_slope) ? bias_slope : 0.0f;
        float bClamp = std::isfinite(bias_clamp) ? bias_clamp : 0.0f;

        ctx->lastCullMode = mc;
        ctx->lastFrontWinding = winding;
        ctx->lastDepthClipMode = clipMode;
        ctx->lastFillMode = fmode;
        ctx->lastBiasUnits = bUnits;
        ctx->lastBiasSlope = bSlope;
        ctx->lastBiasClamp = bClamp;

        [ctx->renderEnc setCullMode:mc];
        [ctx->renderEnc setFrontFacingWinding:winding];
        [ctx->renderEnc setDepthClipMode:clipMode];
        [ctx->renderEnc setTriangleFillMode:fmode];
        [ctx->renderEnc setDepthBias:bUnits slopeScale:bSlope clamp:bClamp];
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_set_blend_color(
    rbx_metal_device_t device,
    float r,
    float g,
    float b,
    float a) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (ctx->renderEnc) {
            [ctx->renderEnc setBlendColorRed:(std::isfinite(r) ? r : 0.0f)
                                       green:(std::isfinite(g) ? g : 0.0f)
                                        blue:(std::isfinite(b) ? b : 0.0f)
                                       alpha:(std::isfinite(a) ? a : 0.0f)];
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_set_viewports(
    rbx_metal_device_t device,
    const rbx_metal_viewport_t *viewports,
    uint32_t count) {
    if (!viewports || count == 0u) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->renderEnc) return RBX_METAL_OK;
        uint32_t n = std::min(count, 16u);
        MTLViewport vps[16];
        auto finiteOr = [](float v, float fallback) -> float {
            return std::isfinite(v) ? v : fallback;
        };
        for (uint32_t i = 0u; i < n; ++i) {
            double vx = std::clamp(static_cast<double>(finiteOr(viewports[i].x, 0.0f)), -32768.0, 32768.0);
            double vy = std::clamp(static_cast<double>(finiteOr(viewports[i].y, 0.0f)), -32768.0, 32768.0);
            double vw = std::clamp(static_cast<double>(finiteOr(viewports[i].width, 0.0f)), 0.0, 32768.0);
            double vh = std::clamp(static_cast<double>(finiteOr(viewports[i].height, 0.0f)), 0.0, 32768.0);
            double zn = static_cast<double>(std::clamp(finiteOr(viewports[i].znear, 0.0f), 0.0f, 1.0f));
            double zf = static_cast<double>(std::clamp(finiteOr(viewports[i].zfar, 1.0f), 0.0f, 1.0f));
            vps[i] = MTLViewport{vx, vy, vw, vh, zn, zf};
            ctx->lastViewports[i] = vps[i];
        }
        ctx->lastViewportCount = n;
        if (n == 1u) {
            [ctx->renderEnc setViewport:vps[0]];
        } else {
            [ctx->renderEnc setViewports:vps count:n];
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_set_scissors(
    rbx_metal_device_t device,
    const rbx_metal_scissor_t *scissors,
    uint32_t count) {
    if (!scissors || count == 0u) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->renderEnc) return RBX_METAL_OK;
        uint32_t rtW = ctx->activeRenderWidth > 0u ? ctx->activeRenderWidth : 16384u;
        uint32_t rtH = ctx->activeRenderHeight > 0u ? ctx->activeRenderHeight : 16384u;
        uint32_t n = std::min(count, 16u);
        MTLScissorRect srs[16];
        for (uint32_t i = 0u; i < n; ++i) {
            uint32_t sx = scissors[i].x;
            uint32_t sy = scissors[i].y;
            uint32_t sw = scissors[i].width;
            uint32_t sh = scissors[i].height;
            if (sx >= rtW) {
                sx = 0u;
                sw = 0u;
            } else {
                sw = std::min(sw, rtW - sx);
            }
            if (sy >= rtH) {
                sy = 0u;
                sh = 0u;
            } else {
                sh = std::min(sh, rtH - sy);
            }
            srs[i] = MTLScissorRect{sx, sy, sw, sh};
            ctx->lastScissors[i] = srs[i];
        }
        ctx->lastScissorCount = n;
        if (n == 1u) {
            [ctx->renderEnc setScissorRect:srs[0]];
        } else {
            [ctx->renderEnc setScissorRects:srs count:n];
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_bind_buffer(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t slot,
    rbx_metal_buffer_t buffer,
    uint64_t offset,
    uint64_t size) {
    (void)size;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (slot > 30u) return RBX_METAL_ERR_INVALID_ARG;

        id<MTLBuffer> mtlBuf = ctx->zeroBuffer;
        NSUInteger effOffset = 0;
        if (buffer != 0u) {
            auto it = ctx->buffers.find(buffer);
            if (it != ctx->buffers.end() && it->second.buffer && offset < it->second.sizeBytes) {
                mtlBuf = it->second.buffer;
                effOffset = static_cast<NSUInteger>(offset);
                it->second.lastActiveCmdTag = ctx->activeCmdTag;
                it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            }
        }

        if (stage == RBX_METAL_STAGE_COMPUTE) {
            if (!ctx->computeEnc) return RBX_METAL_OK;
            [ctx->computeEnc setBuffer:mtlBuf offset:effOffset atIndex:slot];
            ctx->boundComputeBufMask |= (1u << slot);
        } else if (ctx->renderEnc) {
            if (stage == RBX_METAL_STAGE_VERTEX) {
                [ctx->renderEnc setVertexBuffer:mtlBuf offset:effOffset atIndex:slot];
                ctx->boundVertexBufMask |= (1u << slot);
            } else {
                [ctx->renderEnc setFragmentBuffer:mtlBuf offset:effOffset atIndex:slot];
                ctx->boundFragmentBufMask |= (1u << slot);
            }
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_bind_texture(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t slot,
    rbx_metal_texture_t texture) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (slot >= 128u) return RBX_METAL_ERR_INVALID_ARG;

        id<MTLTexture> mtlTex = ctx->dummyTexture;
        if (texture != 0u) {
            auto it = ctx->textures.find(texture);
            if (it != ctx->textures.end() &&
                it->second.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
                rbx_metal::SyncTextureBufferIfStaleLocked(ctx, it->second);
                id<MTLTexture> cand = it->second.sampledTexture ? it->second.sampledTexture : it->second.texture;
                if (cand && ([cand usage] & (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)) != 0) {
                    mtlTex = cand;
                    it->second.lastActiveCmdTag = ctx->activeCmdTag;
                    it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                }
            }
        }

        if (stage == RBX_METAL_STAGE_COMPUTE) {
            if (ctx->computeEnc) [ctx->computeEnc setTexture:mtlTex atIndex:slot];
        } else if (ctx->renderEnc) {
            if (stage == RBX_METAL_STAGE_VERTEX) {
                [ctx->renderEnc setVertexTexture:mtlTex atIndex:slot];
            } else {
                [ctx->renderEnc setFragmentTexture:mtlTex atIndex:slot];
            }
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_bind_sampler(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t slot,
    rbx_metal_sampler_t sampler) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (slot >= 16u) return RBX_METAL_ERR_INVALID_ARG;

        id<MTLSamplerState> mtlSamp = ctx->dummySampler;
        if (sampler != 0u) {
            auto it = ctx->samplers.find(sampler);
            if (it != ctx->samplers.end() && it->second.sampler) {
                mtlSamp = it->second.sampler;
            }
        }

        if (stage == RBX_METAL_STAGE_COMPUTE) {
            if (ctx->computeEnc) [ctx->computeEnc setSamplerState:mtlSamp atIndex:slot];
        } else if (ctx->renderEnc) {
            if (stage == RBX_METAL_STAGE_VERTEX) {
                [ctx->renderEnc setVertexSamplerState:mtlSamp atIndex:slot];
            } else {
                [ctx->renderEnc setFragmentSamplerState:mtlSamp atIndex:slot];
            }
        }
        return RBX_METAL_OK;
    }
}

static void PushUniqueU64Bounded(std::vector<uint64_t> &vec, uint64_t val) {
    if (val == 0u || vec.size() >= 64u) return;
    for (uint64_t existing : vec) {
        if (existing == val) return;
    }
    vec.push_back(val);
}

static void PushUniqueSetHandleBounded(std::vector<std::pair<uint8_t, uint64_t>> &vec, uint8_t set, uint64_t val) {
    if (val == 0u || vec.size() >= 128u) return;
    for (const auto &existing : vec) {
        if (existing.first == set && existing.second == val) return;
    }
    vec.emplace_back(set, val);
}

static void EraseSetHandles(std::vector<std::pair<uint8_t, uint64_t>> &vec, uint8_t set) {
    vec.erase(
        std::remove_if(vec.begin(), vec.end(), [set](const std::pair<uint8_t, uint64_t> &e) {
            return e.first == set;
        }),
        vec.end());
}

static void MarkFallbackDirtyWriteLocked(rbx_metal::DeviceContext *ctx, uint64_t texHandle) {
    if (!ctx || texHandle == 0u) return;
    auto tit = ctx->textures.find(texHandle);
    if (tit != ctx->textures.end() &&
        tit->second.isTextureBufferFallback != 0u &&
        tit->second.fallbackDirtyWrite == 0u) {
        tit->second.fallbackDirtyWrite = 1u;
        ctx->dirtyFallbackTextures.push_back(texHandle);
    }
}

static void CommitActiveRenderWritesLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx) return;
    for (int st = 0; st < 2; ++st) {
        for (uint64_t bufHandle : ctx->activeRenderWriteBuffers[st]) {
            auto bit = ctx->buffers.find(bufHandle);
            if (bit != ctx->buffers.end()) {
                bit->second.writeGeneration++;
            }
        }
        for (uint64_t texHandle : ctx->activeRenderDirtyFallbacks[st]) {
            MarkFallbackDirtyWriteLocked(ctx, texHandle);
        }
        for (const auto &entry : ctx->activeRenderBindlessDirtyFallbacks[st]) {
            MarkFallbackDirtyWriteLocked(ctx, entry.second);
        }
    }
}

static void CommitActiveComputeWritesLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx) return;
    for (uint64_t bufHandle : ctx->activeComputeWriteBuffers) {
        auto bit = ctx->buffers.find(bufHandle);
        if (bit != ctx->buffers.end()) {
            bit->second.writeGeneration++;
        }
    }
    for (uint64_t texHandle : ctx->activeComputeDirtyFallbacks) {
        MarkFallbackDirtyWriteLocked(ctx, texHandle);
    }
    for (const auto &entry : ctx->activeComputeBindlessDirtyFallbacks) {
        MarkFallbackDirtyWriteLocked(ctx, entry.second);
    }
}

static rbx_metal_status_t BindResourceArrayBatchLocked(
    rbx_metal::DeviceContext *ctx,
    uint32_t stage,
    uint32_t buffer_slot,
    rbx_metal_resource_array_t array,
    rbx_metal_shader_t shaderHandleOverride,
    uint8_t boundSet,
    bool deferUseResources,
    std::vector<id<MTLResource>> &outRead,
    std::vector<id<MTLResource>> &outWrite) {
    if (!ctx || buffer_slot > 30u) return RBX_METAL_ERR_INVALID_ARG;

    if (array == 0u) {
        if (stage == RBX_METAL_STAGE_COMPUTE) {
            if (ctx->computeEnc && ctx->zeroBuffer) {
                [ctx->computeEnc setBuffer:ctx->zeroBuffer offset:0 atIndex:buffer_slot];
                ctx->boundComputeBufMask |= (1u << buffer_slot);
            }
        } else if (ctx->renderEnc && ctx->zeroBuffer) {
            if (stage == RBX_METAL_STAGE_VERTEX) {
                [ctx->renderEnc setVertexBuffer:ctx->zeroBuffer offset:0 atIndex:buffer_slot];
                ctx->boundVertexBufMask |= (1u << buffer_slot);
            } else {
                [ctx->renderEnc setFragmentBuffer:ctx->zeroBuffer offset:0 atIndex:buffer_slot];
                ctx->boundFragmentBufMask |= (1u << buffer_slot);
            }
        }
        return RBX_METAL_OK;
    }

    auto it = ctx->resourceArrays.find(array);
    if (it == ctx->resourceArrays.end()) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    auto &rec = it->second;

    uint8_t wantKind = 0u;
    uint32_t wantSampOff = 0u;
    rbx_metal_shader_t activeSh = shaderHandleOverride;
    if (activeSh == 0u && stage <= RBX_METAL_STAGE_COMPUTE) {
        activeSh = ctx->activeStageArgs[stage].shaderHandle;
    }
    if (activeSh != 0u) {
        auto sit = ctx->shaders.find(activeSh);
        if (sit != ctx->shaders.end()) {
            for (uint32_t s = 4u; s < 8u; ++s) {
                if (sit->second.setArgBufSlot[s] == buffer_slot) {
                    wantKind = sit->second.extraSetKind[s - 4u];
                    wantSampOff = sit->second.extraSetSamplerOffset[s - 4u];
                    break;
                }
            }
        }
    }

    id<MTLBuffer> chosenBuf = nil;
    bool isSamplerOnlyBind = false;
    if (wantKind == 2u) {
        chosenBuf = EnsureSampArgBufferLocked(ctx, rec);
        isSamplerOnlyBind = true;
    } else if (wantKind == 1u || wantKind == 4u) {
        chosenBuf = rec.texArgBuffer;
    } else if (wantKind == 3u) {
        uint32_t stride = (wantSampOff > 0u) ? wantSampOff : rec.count;
        chosenBuf = (stride == rec.count)
            ? EnsureCombinedArgBufferLocked(ctx, rec)
            : EnsureStridedCombinedBufferLocked(ctx, rec, stride);
    } else {
        if (rec.hasSamplers && !rec.hasTextures) {
            chosenBuf = EnsureSampArgBufferLocked(ctx, rec);
            isSamplerOnlyBind = true;
        } else if (rec.hasTextures && rec.hasSamplers) {
            chosenBuf = EnsureCombinedArgBufferLocked(ctx, rec);
        } else {
            chosenBuf = rec.texArgBuffer;
        }
    }
    if (!chosenBuf) {
        return RBX_METAL_ERR_INVALID_ARG;
    }

    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    if (!isSamplerOnlyBind && rec.trackedDirty) {
        rec.trackedResources.clear();
        rec.trackedTextureHandles.clear();
        rec.trackedFallbackHandles.clear();
        uint32_t scanEnd = std::min<uint32_t>(rec.maxPopulatedSlotEnd, static_cast<uint32_t>(rec.slotResources.size()));
        std::unordered_set<const void *> seen;
        seen.reserve(scanEnd);
        std::unordered_set<uint64_t> seenFb;
        for (uint32_t idx = 0u; idx < scanEnd; ++idx) {
            id<MTLResource> r = rec.slotResources[idx];
            if (r) {
                const void *k = (__bridge const void *)r;
                if (seen.insert(k).second) {
                    rec.trackedResources.push_back(r);
                    uint64_t th = (idx < rec.slotTextureHandles.size()) ? rec.slotTextureHandles[idx] : 0ull;
                    rec.trackedTextureHandles.push_back(th);
                }
            }
            uint64_t fbh = (idx < rec.fallbackTextureHandles.size()) ? rec.fallbackTextureHandles[idx] : 0ull;
            if (fbh != 0ull && seenFb.insert(fbh).second) {
                rec.trackedFallbackHandles.push_back(fbh);
            }
        }
        rec.trackedDirty = false;
    }

    if (!isSamplerOnlyBind && !rec.trackedFallbackHandles.empty()) {
        for (uint64_t fbHandle : rec.trackedFallbackHandles) {
            if (fbHandle == 0u) continue;
            auto ft = ctx->textures.find(fbHandle);
            if (ft != ctx->textures.end()) {
                if (!deferUseResources) {
                    rbx_metal::SyncTextureBufferIfStaleLocked(ctx, ft->second);
                }
                ft->second.lastActiveCmdTag = ctx->activeCmdTag;
                ft->second.lastUsedCmdSeq = nextSeq;
                if (rec.isImage != 0u && ft->second.isTextureBufferFallback != 0u) {
                    if (stage == RBX_METAL_STAGE_COMPUTE) {
                        PushUniqueSetHandleBounded(ctx->activeComputeBindlessDirtyFallbacks, boundSet, fbHandle);
                    } else {
                        int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
                        PushUniqueSetHandleBounded(ctx->activeRenderBindlessDirtyFallbacks[stIdx], boundSet, fbHandle);
                    }
                }
                if (ft->second.sourceBufferHandle != 0u) {
                    auto sbt = ctx->buffers.find(ft->second.sourceBufferHandle);
                    if (sbt != ctx->buffers.end()) {
                        sbt->second.lastActiveCmdTag = ctx->activeCmdTag;
                        sbt->second.lastUsedCmdSeq = nextSeq;
                    }
                }
            }
        }
    }

    auto flushBindlessUse = [&](bool isCompute, MTLRenderStages renderStages) {
        if (isSamplerOnlyBind || rec.trackedResources.empty()) return;
        uint8_t stageBit = isCompute ? 4u : ((renderStages == MTLRenderStageVertex) ? 1u : 2u);
        if (rec.encUseEpoch == ctx->encoderUseEpoch &&
            rec.encUseDataVersion == rec.dataVersion &&
            (rec.encUseStageMask & stageBit) != 0u) {
            return;
        }
        uint8_t readBit = isCompute ? (1u << 4) : ((renderStages == MTLRenderStageVertex) ? (1u << 0) : (1u << 2));
        uint8_t writeBit = isCompute ? (1u << 5) : ((renderStages == MTLRenderStageVertex) ? (1u << 1) : (1u << 3));
        if (!deferUseResources) {
            outWrite.clear();
            outRead.clear();
        }
        size_t nRes = rec.trackedResources.size();
        for (size_t idx = 0u; idx < nRes; ++idx) {
            id<MTLResource> r = rec.trackedResources[idx];
            if (!r) continue;
            bool canWrite = false;
            if (rec.isImage != 0u && rec.hasTextures != 0u) {
                id<MTLTexture> tex = (id<MTLTexture>)r;
                canWrite = (([tex usage] & MTLTextureUsageShaderWrite) != 0);
            }
            uint64_t th = (idx < rec.trackedTextureHandles.size()) ? rec.trackedTextureHandles[idx] : 0ull;
            auto tit = (th != 0ull) ? ctx->textures.find(th) : ctx->textures.end();
            if (tit != ctx->textures.end()) {
                size_t before = canWrite ? outWrite.size() : outRead.size();
                MarkEpochResUsed(
                    ctx->encoderUseEpoch,
                    tit->second.encUseEpoch,
                    tit->second.encUseMask,
                    r,
                    readBit,
                    writeBit,
                    canWrite,
                    outRead,
                    outWrite);
                size_t after = canWrite ? outWrite.size() : outRead.size();
                if (after > before && rec.hasTextures != 0u && tit->second.lastActiveCmdTag != ctx->activeCmdTag) {
                    tit->second.lastActiveCmdTag = ctx->activeCmdTag;
                    tit->second.lastUsedCmdSeq = nextSeq;
                    rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, (id<MTLTexture>)r);
                }
            } else if (th != 0ull) {
                // Texture handle was already destroyed; never re-pin its GPU pages via useResources.
                continue;
            } else {
                const void *k = (__bridge const void *)r;
                uint8_t &mask = ctx->encoderUsedResMask[k];
                if (canWrite) {
                    if ((mask & writeBit) == 0u) {
                        outWrite.push_back(r);
                        mask |= (readBit | writeBit);
                        if (rec.hasTextures != 0u) rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, (id<MTLTexture>)r);
                    }
                } else {
                    if ((mask & (readBit | writeBit)) == 0u) {
                        outRead.push_back(r);
                        mask |= readBit;
                        if (rec.hasTextures != 0u) rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, (id<MTLTexture>)r);
                    }
                }
            }
        }
        if (!deferUseResources) {
            FlushEncoderUseBatchLocked(ctx, isCompute, renderStages, outRead, outWrite);
        }
        if (rec.encUseEpoch != ctx->encoderUseEpoch || rec.encUseDataVersion != rec.dataVersion) {
            rec.encUseEpoch = ctx->encoderUseEpoch;
            rec.encUseDataVersion = rec.dataVersion;
            rec.encUseStageMask = stageBit;
        } else {
            rec.encUseStageMask |= stageBit;
        }
    };

    if (stage == RBX_METAL_STAGE_COMPUTE) {
        if (!ctx->computeEnc) return RBX_METAL_OK;
        [ctx->computeEnc setBuffer:chosenBuf offset:0 atIndex:buffer_slot];
        ctx->boundComputeBufMask |= (1u << buffer_slot);
        flushBindlessUse(true, 0);
    } else if (ctx->renderEnc) {
        if (stage == RBX_METAL_STAGE_VERTEX) {
            [ctx->renderEnc setVertexBuffer:chosenBuf offset:0 atIndex:buffer_slot];
            ctx->boundVertexBufMask |= (1u << buffer_slot);
        } else {
            [ctx->renderEnc setFragmentBuffer:chosenBuf offset:0 atIndex:buffer_slot];
            ctx->boundFragmentBufMask |= (1u << buffer_slot);
        }
        MTLRenderStages stages = (stage == RBX_METAL_STAGE_VERTEX) ? MTLRenderStageVertex : MTLRenderStageFragment;
        flushBindlessUse(false, stages);
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_bind_resource_array(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t buffer_slot,
    rbx_metal_resource_array_t array) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        return BindResourceArrayBatchLocked(
            ctx,
            stage,
            buffer_slot,
            array,
            0u,
            0xFFu,
            false,
            ctx->scratchBatchRead,
            ctx->scratchBatchWrite);
    }
}

rbx_metal_status_t rbx_metal_cmd_bind_vertex_buffer(
    rbx_metal_device_t device,
    uint32_t slot,
    rbx_metal_buffer_t buffer,
    uint64_t offset) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->renderEnc || slot > 30u) return RBX_METAL_OK;

        id<MTLBuffer> mtlBuf = ctx->zeroBuffer;
        NSUInteger effOffset = 0;
        if (buffer != 0u) {
            FlushDirtyFallbackForBufferLocked(ctx, buffer);
            if (slot <= 30u && ctx->renderEnc) {
                auto it = ctx->buffers.find(buffer);
                if (it != ctx->buffers.end() && it->second.buffer && offset < it->second.sizeBytes) {
                    mtlBuf = it->second.buffer;
                    effOffset = static_cast<NSUInteger>(offset);
                    it->second.lastActiveCmdTag = ctx->activeCmdTag;
                    it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                }
            }
        }
        if (!ctx->renderEnc) return RBX_METAL_OK;
        [ctx->renderEnc setVertexBuffer:mtlBuf offset:effOffset atIndex:slot];
        ctx->boundVertexBufMask |= (1u << slot);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_push_buffer_sizes(
    rbx_metal_device_t device,
    uint32_t stage,
    const uint32_t *sizes,
    uint32_t count) {
    if (!sizes || count == 0u) return RBX_METAL_OK;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        uint32_t clampedCount = std::min(count, 128u);
        if (stage <= RBX_METAL_STAGE_COMPUTE) {
            auto &sa = ctx->activeStageArgs[stage];
            if (sa.shaderHandle != 0u) {
                sa.pendingBufferSizes.assign(sizes, sizes + clampedCount);
                return RBX_METAL_OK;
            }
        }
        NSUInteger bytes = static_cast<NSUInteger>(std::min(count, 64u) * sizeof(uint32_t));
        if (stage == RBX_METAL_STAGE_COMPUTE) {
            if (ctx->computeEnc) {
                [ctx->computeEnc setBytes:sizes length:bytes atIndex:rbx_metal::kBufferSizeSlot];
                ctx->boundComputeBufMask |= (1u << rbx_metal::kBufferSizeSlot);
            }
        } else if (ctx->renderEnc) {
            if (stage == RBX_METAL_STAGE_VERTEX) {
                [ctx->renderEnc setVertexBytes:sizes length:bytes atIndex:rbx_metal::kBufferSizeSlot];
                ctx->boundVertexBufMask |= (1u << rbx_metal::kBufferSizeSlot);
            } else {
                [ctx->renderEnc setFragmentBytes:sizes length:bytes atIndex:rbx_metal::kBufferSizeSlot];
                ctx->boundFragmentBufMask |= (1u << rbx_metal::kBufferSizeSlot);
            }
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_begin_stage_args(
    rbx_metal_device_t device,
    uint32_t stage,
    rbx_metal_shader_t shader) {
    if (stage > RBX_METAL_STAGE_COMPUTE) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);

        auto &sa = ctx->activeStageArgs[stage];
        sa.shaderHandle = 0u;
        sa.usedReadRes.clear();
        sa.usedWriteRes.clear();
        sa.pendingBufferSizes.clear();
        if (stage == RBX_METAL_STAGE_COMPUTE) {
            ctx->activeComputeWriteBuffers.clear();
            ctx->activeComputeDirtyFallbacks.clear();
        } else {
            int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
            ctx->activeRenderWriteBuffers[stIdx].clear();
            ctx->activeRenderDirtyFallbacks[stIdx].clear();
        }
        for (uint32_t s = 0u; s < 4u; ++s) {
            sa.setBuf[s] = nil;
            sa.setOff[s] = 0u;
            sa.setSlot[s] = UINT32_MAX;
            sa.setBufSizesId[s] = UINT32_MAX;
            sa.setEnc[s] = nil;
            sa.setUsed[s] = false;
        }

        if (shader == 0u) return RBX_METAL_OK;
        auto sit = ctx->shaders.find(shader);
        if (sit == ctx->shaders.end()) return RBX_METAL_ERR_INVALID_ARG;
        const auto &rec = sit->second;
        sa.shaderHandle = shader;

        for (uint32_t s = 0u; s < 4u; ++s) {
            if (rec.setArgBufSlot[s] == UINT32_MAX || !rec.setArgEncoders[s]) {
                continue;
            }
            uint64_t len = std::max<uint64_t>(rec.setArgEncodedLength[s], 64ull);
            uint64_t align = std::max<uint64_t>(rec.setArgAlignment[s], 256ull);
            id<MTLBuffer> buf = nil;
            uint64_t off = 0u;
            if (!rbx_metal::AllocateArgSpaceLocked(ctx, len, align, &buf, &off)) {
                return RBX_METAL_ERR_OOM;
            }
            id<MTLArgumentEncoder> enc = rec.setArgEncoders[s];
            if (!rec.setDefaultBytes[s].empty() && rec.setDefaultBytes[s].size() <= len) {
                std::memcpy(
                    static_cast<uint8_t *>([buf contents]) + off,
                    rec.setDefaultBytes[s].data(),
                    rec.setDefaultBytes[s].size());
                [enc setArgumentBuffer:buf offset:static_cast<NSUInteger>(off)];
                uint32_t m = rec.setDefaultDummyBitmask[s];
                while (m != 0u) {
                    uint32_t b = static_cast<uint32_t>(__builtin_ctz(m));
                    m &= (m - 1u);
                    if (b == 0u) {
                        if (ctx->zeroBuffer && sa.usedReadRes.size() < 4096u) sa.usedReadRes.push_back(ctx->zeroBuffer);
                    } else {
                        id<MTLTexture> dt = rbx_metal::GetDummyTextureForType(ctx, b - 1u);
                        if (dt && sa.usedReadRes.size() < 4096u) sa.usedReadRes.push_back(dt);
                    }
                }
            } else {
                [enc setArgumentBuffer:buf offset:static_cast<NSUInteger>(off)];
                for (const auto &def : rec.setDefaults[s]) {
                    if (def.kind == 0u) {
                        if (ctx->zeroBuffer) {
                            [enc setBuffer:ctx->zeroBuffer offset:0 atIndex:def.argId];
                            if (sa.usedReadRes.size() < 4096u) {
                                sa.usedReadRes.push_back(ctx->zeroBuffer);
                            }
                        }
                    } else if (def.kind == 1u) {
                        id<MTLTexture> dt = rbx_metal::GetDummyTextureForType(ctx, def.texType);
                        if (dt) {
                            [enc setTexture:dt atIndex:def.argId];
                            if (sa.usedReadRes.size() < 4096u) {
                                sa.usedReadRes.push_back(dt);
                            }
                        }
                    } else {
                        if (ctx->dummySampler) {
                            [enc setSamplerState:ctx->dummySampler atIndex:def.argId];
                        }
                    }
                }
            }
            sa.setBuf[s] = buf;
            sa.setOff[s] = off;
            sa.setSlot[s] = rec.setArgBufSlot[s];
            sa.setBufSizesId[s] = rec.setBufferSizesArgId[s];
            sa.setEnc[s] = enc;
            sa.setUsed[s] = true;
        }
        return RBX_METAL_OK;
    }
}

static bool IsValidStageArgSlot(
    const rbx_metal::DeviceContext *ctx,
    const rbx_metal::ActiveStageArgs &sa,
    uint32_t set,
    uint32_t arg_id,
    uint8_t expected_kind,
    uint8_t *outTexType = nullptr,
    uint8_t *outWritable = nullptr) {
    if (!ctx || set >= 4u || sa.shaderHandle == 0u || !sa.setUsed[set] || !sa.setEnc[set]) return false;
    auto sit = ctx->shaders.find(sa.shaderHandle);
    if (sit == ctx->shaders.end()) return false;
    const auto &kinds = sit->second.setSlotKind[set];
    if (arg_id < kinds.size()) {
        if (kinds[arg_id] == expected_kind) {
            if (outTexType) *outTexType = sit->second.setSlotTexType[set][arg_id];
            if (outWritable) {
                const auto &wr = sit->second.setSlotWritable[set];
                *outWritable = (arg_id < wr.size()) ? wr[arg_id] : ((set == 1u || set == 3u) ? 1u : 0u);
            }
            return true;
        }
        return false;
    }
    return false;
}

static void EnsureBoundRenderBuffersLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx || !ctx->renderEnc || !ctx->zeroBuffer) return;
    uint32_t missingV = ctx->boundRenderReqVertMask & ~ctx->boundVertexBufMask;
    while (missingV != 0u) {
        uint32_t slot = static_cast<uint32_t>(__builtin_ctz(missingV));
        missingV &= (missingV - 1u);
        if (slot <= 30u) {
            [ctx->renderEnc setVertexBuffer:ctx->zeroBuffer offset:0 atIndex:slot];
            ctx->boundVertexBufMask |= (1u << slot);
        }
    }
    uint32_t missingF = ctx->boundRenderReqFragMask & ~ctx->boundFragmentBufMask;
    while (missingF != 0u) {
        uint32_t slot = static_cast<uint32_t>(__builtin_ctz(missingF));
        missingF &= (missingF - 1u);
        if (slot <= 30u) {
            [ctx->renderEnc setFragmentBuffer:ctx->zeroBuffer offset:0 atIndex:slot];
            ctx->boundFragmentBufMask |= (1u << slot);
        }
    }
}

static void EnsureBoundComputeBuffersLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx || !ctx->computeEnc || !ctx->zeroBuffer) return;
    uint32_t missingC = ctx->boundComputeReqBufMask & ~ctx->boundComputeBufMask;
    while (missingC != 0u) {
        uint32_t slot = static_cast<uint32_t>(__builtin_ctz(missingC));
        missingC &= (missingC - 1u);
        if (slot <= 30u) {
            [ctx->computeEnc setBuffer:ctx->zeroBuffer offset:0 atIndex:slot];
            ctx->boundComputeBufMask |= (1u << slot);
        }
    }
}

rbx_metal_status_t rbx_metal_cmd_set_stage_arg_buffer(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t set,
    uint32_t arg_id,
    rbx_metal_buffer_t buffer,
    uint64_t offset) {
    if (stage > RBX_METAL_STAGE_COMPUTE || set >= 4u) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);

        auto &sa = ctx->activeStageArgs[stage];
        uint8_t slotWritable = 0u;
        if (!IsValidStageArgSlot(ctx, sa, set, arg_id, 0u, nullptr, &slotWritable)) return RBX_METAL_OK;
        bool isWritableBuf = (set == 1u && slotWritable != 0u);

        id<MTLBuffer> mtlBuf = ctx->zeroBuffer;
        NSUInteger effOffset = 0u;
        if (buffer != 0u) {
            FlushDirtyFallbackForBufferLocked(ctx, buffer);
            auto bit = ctx->buffers.find(buffer);
            if (bit != ctx->buffers.end() && bit->second.buffer && offset < bit->second.sizeBytes) {
                mtlBuf = bit->second.buffer;
                effOffset = static_cast<NSUInteger>(offset);
                bit->second.lastActiveCmdTag = ctx->activeCmdTag;
                bit->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                if (isWritableBuf) {
                    if (stage == RBX_METAL_STAGE_COMPUTE) {
                        PushUniqueU64Bounded(ctx->activeComputeWriteBuffers, buffer);
                    } else {
                        int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
                        PushUniqueU64Bounded(ctx->activeRenderWriteBuffers[stIdx], buffer);
                    }
                }
            }
        }
        [sa.setEnc[set] setBuffer:mtlBuf offset:effOffset atIndex:arg_id];
        if (mtlBuf) {
            if (isWritableBuf) {
                if (sa.usedWriteRes.size() < 4096u) sa.usedWriteRes.push_back(mtlBuf);
            } else {
                if (sa.usedReadRes.size() < 4096u) sa.usedReadRes.push_back(mtlBuf);
            }
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_set_stage_arg_texture(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t set,
    uint32_t arg_id,
    rbx_metal_texture_t texture) {
    if (stage > RBX_METAL_STAGE_COMPUTE || set >= 4u) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);

        auto &sa = ctx->activeStageArgs[stage];
        uint8_t expectedTexType = RBX_METAL_TEX_2D;
        uint8_t slotWritable = 0u;
        if (!IsValidStageArgSlot(ctx, sa, set, arg_id, 1u, &expectedTexType, &slotWritable)) return RBX_METAL_OK;
        if (texture == 0u) return RBX_METAL_OK; // Keep typed dummy texture placed by begin_stage_args

        auto tit = ctx->textures.find(texture);
        if (tit != ctx->textures.end() &&
            tit->second.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
            rbx_metal::SyncTextureBufferIfStaleLocked(ctx, tit->second);
            id<MTLTexture> mtlTex = (set == 3u)
                ? tit->second.texture
                : (tit->second.sampledTexture ? tit->second.sampledTexture : tit->second.texture);
            if (set == 3u && mtlTex) {
                MTLPixelFormat pf = [mtlTex pixelFormat];
                if (pf == MTLPixelFormatRGBA8Unorm_sRGB || pf == MTLPixelFormatBGRA8Unorm_sRGB) {
                    id<MTLTexture> parent = [mtlTex parentTexture];
                    if (parent &&
                        ([parent usage] & MTLTextureUsageShaderWrite) != 0 &&
                        [parent textureType] == [mtlTex textureType] &&
                        [parent width] == [mtlTex width] &&
                        [parent height] == [mtlTex height] &&
                        [parent mipmapLevelCount] == [mtlTex mipmapLevelCount] &&
                        [parent arrayLength] == [mtlTex arrayLength]) {
                        mtlTex = parent;
                    }
                }
            }
            MTLTextureUsage reqUsage = (set == 3u)
                ? (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
                : MTLTextureUsageShaderRead;
            MTLTextureType wantType = rbx_metal::ToMetalTextureType(expectedTexType);
            if (mtlTex && [mtlTex textureType] != wantType) {
                id<MTLTexture> retyped = GetOrCreateRetypedViewLocked(tit->second, mtlTex, wantType, expectedTexType, set != 3u);
                if (retyped) {
                    mtlTex = retyped;
                }
            }
            if (mtlTex && ([mtlTex usage] & reqUsage) != 0 &&
                [mtlTex textureType] == wantType) {
                [sa.setEnc[set] setTexture:mtlTex atIndex:arg_id];
                bool canWrite = (set == 3u && slotWritable != 0u && ([mtlTex usage] & MTLTextureUsageShaderWrite) != 0);
                if (canWrite) {
                    if (sa.usedWriteRes.size() < 4096u) sa.usedWriteRes.push_back(mtlTex);
                    if (tit->second.isTextureBufferFallback != 0u) {
                        if (stage == RBX_METAL_STAGE_COMPUTE) {
                            PushUniqueU64Bounded(ctx->activeComputeDirtyFallbacks, texture);
                        } else {
                            int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
                            PushUniqueU64Bounded(ctx->activeRenderDirtyFallbacks[stIdx], texture);
                        }
                    }
                } else {
                    if (sa.usedReadRes.size() < 4096u) sa.usedReadRes.push_back(mtlTex);
                }
                tit->second.lastActiveCmdTag = ctx->activeCmdTag;
                tit->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, mtlTex);
            } else {
                uint32_t warnIdx = ctx->stageTextureMismatchWarnCount.fetch_add(1u, std::memory_order_relaxed);
                if (warnIdx < 16u) {
                    NSLog(@"[RewindBoxMetalRHI] Stage arg texture rejected (stage=%u set=%u arg=%u wantType=%u gotType=%lu usage=0x%lx fmt=%u)",
                          stage,
                          set,
                          arg_id,
                          expectedTexType,
                          static_cast<unsigned long>(mtlTex ? [mtlTex textureType] : 0),
                          static_cast<unsigned long>(mtlTex ? [mtlTex usage] : 0),
                          tit->second.pixelFormat);
                }
            }
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_set_stage_arg_sampler(
    rbx_metal_device_t device,
    uint32_t stage,
    uint32_t set,
    uint32_t arg_id,
    rbx_metal_sampler_t sampler) {
    if (stage > RBX_METAL_STAGE_COMPUTE || set >= 4u) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);

        auto &sa = ctx->activeStageArgs[stage];
        if (!IsValidStageArgSlot(ctx, sa, set, arg_id, 2u)) return RBX_METAL_OK;
        if (sampler == 0u) return RBX_METAL_OK;

        auto sit = ctx->samplers.find(sampler);
        if (sit != ctx->samplers.end() && sit->second.sampler) {
            [sa.setEnc[set] setSamplerState:sit->second.sampler atIndex:arg_id];
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_commit_stage_args(
    rbx_metal_device_t device,
    uint32_t stage) {
    if (stage > RBX_METAL_STAGE_COMPUTE) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);

        auto &sa = ctx->activeStageArgs[stage];
        if (sa.shaderHandle == 0u) return RBX_METAL_OK;

        bool wroteAnySetBufSizes = false;
        for (uint32_t s = 0u; s < 4u; ++s) {
            if (!sa.setUsed[s] || !sa.setBuf[s] || sa.setSlot[s] > 30u) continue;

            if (sa.setBufSizesId[s] != UINT32_MAX && !sa.pendingBufferSizes.empty() && sa.setEnc[s]) {
                id<MTLBuffer> szBuf = nil;
                uint64_t szOff = 0u;
                uint64_t szBytes = static_cast<uint64_t>(sa.pendingBufferSizes.size()) * sizeof(uint32_t);
                if (rbx_metal::AllocateArgSpaceLocked(ctx, szBytes, 16ull, &szBuf, &szOff) && szBuf) {
                    std::memcpy(static_cast<uint8_t *>([szBuf contents]) + szOff,
                                sa.pendingBufferSizes.data(),
                                static_cast<size_t>(szBytes));
                    [sa.setEnc[s] setArgumentBuffer:sa.setBuf[s] offset:static_cast<NSUInteger>(sa.setOff[s])];
                    [sa.setEnc[s] setBuffer:szBuf offset:static_cast<NSUInteger>(szOff) atIndex:sa.setBufSizesId[s]];
                    if (sa.usedReadRes.size() < 4096u) {
                        sa.usedReadRes.push_back(szBuf);
                    }
                    wroteAnySetBufSizes = true;
                }
            }

            if (stage == RBX_METAL_STAGE_COMPUTE) {
                if (ctx->computeEnc) {
                    [ctx->computeEnc setBuffer:sa.setBuf[s]
                                        offset:static_cast<NSUInteger>(sa.setOff[s])
                                       atIndex:sa.setSlot[s]];
                    ctx->boundComputeBufMask |= (1u << sa.setSlot[s]);
                }
            } else if (ctx->renderEnc) {
                if (stage == RBX_METAL_STAGE_VERTEX) {
                    [ctx->renderEnc setVertexBuffer:sa.setBuf[s]
                                             offset:static_cast<NSUInteger>(sa.setOff[s])
                                            atIndex:sa.setSlot[s]];
                    ctx->boundVertexBufMask |= (1u << sa.setSlot[s]);
                } else {
                    [ctx->renderEnc setFragmentBuffer:sa.setBuf[s]
                                               offset:static_cast<NSUInteger>(sa.setOff[s])
                                              atIndex:sa.setSlot[s]];
                    ctx->boundFragmentBufMask |= (1u << sa.setSlot[s]);
                }
            }
        }

        if (!sa.pendingBufferSizes.empty() && !wroteAnySetBufSizes) {
            NSUInteger szBytes = static_cast<NSUInteger>(std::min<size_t>(sa.pendingBufferSizes.size(), 64u) * sizeof(uint32_t));
            if (szBytes > 0u) {
                if (stage == RBX_METAL_STAGE_COMPUTE) {
                    if (ctx->computeEnc) {
                        [ctx->computeEnc setBytes:sa.pendingBufferSizes.data() length:szBytes atIndex:rbx_metal::kBufferSizeSlot];
                        ctx->boundComputeBufMask |= (1u << rbx_metal::kBufferSizeSlot);
                    }
                } else if (ctx->renderEnc) {
                    if (stage == RBX_METAL_STAGE_VERTEX) {
                        [ctx->renderEnc setVertexBytes:sa.pendingBufferSizes.data() length:szBytes atIndex:rbx_metal::kBufferSizeSlot];
                        ctx->boundVertexBufMask |= (1u << rbx_metal::kBufferSizeSlot);
                    } else {
                        [ctx->renderEnc setFragmentBytes:sa.pendingBufferSizes.data() length:szBytes atIndex:rbx_metal::kBufferSizeSlot];
                        ctx->boundFragmentBufMask |= (1u << rbx_metal::kBufferSizeSlot);
                    }
                }
            }
        }

        if (!sa.usedWriteRes.empty() || !sa.usedReadRes.empty()) {
            bool isCompute = (stage == RBX_METAL_STAGE_COMPUTE);
            if ((isCompute && ctx->computeEnc) || (!isCompute && ctx->renderEnc)) {
                uint8_t readBit = isCompute
                    ? (1u << 4)
                    : ((stage == RBX_METAL_STAGE_VERTEX) ? (1u << 0) : (1u << 2));
                uint8_t writeBit = isCompute
                    ? (1u << 5)
                    : ((stage == RBX_METAL_STAGE_VERTEX) ? (1u << 1) : (1u << 3));
                auto &batchWrite = ctx->scratchBatchWrite;
                auto &batchRead = ctx->scratchBatchRead;
                batchWrite.clear();
                batchRead.clear();
                for (id<MTLResource> r : sa.usedWriteRes) {
                    if (!r) continue;
                    const void *k = (__bridge const void *)r;
                    uint8_t &mask = ctx->encoderUsedResMask[k];
                    if ((mask & writeBit) == 0u) {
                        batchWrite.push_back(r);
                        mask |= (readBit | writeBit);
                    }
                }
                for (id<MTLResource> r : sa.usedReadRes) {
                    if (!r) continue;
                    const void *k = (__bridge const void *)r;
                    uint8_t &mask = ctx->encoderUsedResMask[k];
                    if ((mask & (readBit | writeBit)) == 0u) {
                        batchRead.push_back(r);
                        mask |= readBit;
                    }
                }
                if (isCompute) {
                    if (!batchWrite.empty()) {
                        [ctx->computeEnc useResources:batchWrite.data()
                                                count:batchWrite.size()
                                                usage:(MTLResourceUsageRead | MTLResourceUsageWrite)];
                    }
                    if (!batchRead.empty()) {
                        [ctx->computeEnc useResources:batchRead.data()
                                                count:batchRead.size()
                                                usage:MTLResourceUsageRead];
                    }
                } else {
                    MTLRenderStages rs = (stage == RBX_METAL_STAGE_VERTEX) ? MTLRenderStageVertex : MTLRenderStageFragment;
                    if (!batchWrite.empty()) {
                        [ctx->renderEnc useResources:batchWrite.data()
                                               count:batchWrite.size()
                                               usage:(MTLResourceUsageRead | MTLResourceUsageWrite)
                                              stages:rs];
                    }
                    if (!batchRead.empty()) {
                        [ctx->renderEnc useResources:batchRead.data()
                                               count:batchRead.size()
                                               usage:MTLResourceUsageRead
                                              stages:rs];
                    }
                }
            }
        }

        sa.shaderHandle = 0u;
        sa.usedReadRes.clear();
        sa.usedWriteRes.clear();
        sa.pendingBufferSizes.clear();
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_bind_vertex_buffers_batch(
    rbx_metal_device_t device,
    const rbx_metal_vb_bind_t *binds,
    uint32_t count) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    if (!binds || count == 0u) return RBX_METAL_OK;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    if (!ctx->renderEnc) return RBX_METAL_ERR_PIPELINE;

    uint32_t n = std::min(count, 32u);
    if (!ctx->dirtyFallbackTextures.empty()) {
        @autoreleasepool {
            for (uint32_t i = 0u; i < n; ++i) {
                if (binds[i].buffer != 0u) {
                    FlushDirtyFallbackForBufferLocked(ctx, binds[i].buffer);
                }
            }
        }
        if (!ctx->renderEnc) return RBX_METAL_ERR_PIPELINE;
    }

    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    for (uint32_t i = 0u; i < n; ++i) {
        uint32_t slot = binds[i].slot;
        if (slot > 30u) continue;
        id<MTLBuffer> mtlBuf = ctx->zeroBuffer;
        NSUInteger effOffset = 0u;
        if (binds[i].buffer != 0u) {
            auto bit = ctx->buffers.find(binds[i].buffer);
            if (bit != ctx->buffers.end() && bit->second.buffer && binds[i].offset < bit->second.sizeBytes) {
                mtlBuf = bit->second.buffer;
                effOffset = static_cast<NSUInteger>(binds[i].offset);
                bit->second.lastActiveCmdTag = ctx->activeCmdTag;
                bit->second.lastUsedCmdSeq = nextSeq;
            }
        }
        [ctx->renderEnc setVertexBuffer:mtlBuf offset:effOffset atIndex:slot];
        ctx->boundVertexBufMask |= (1u << slot);
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_bind_stage_batch(
    rbx_metal_device_t device,
    uint32_t stage,
    rbx_metal_shader_t shader,
    uint32_t dirty_set_mask,
    const rbx_metal_stage_arg_item_t *items,
    uint32_t item_count,
    const uint32_t *buffer_sizes,
    uint32_t buffer_size_count,
    uint32_t *out_render_pass_active) {
    if (stage > RBX_METAL_STAGE_COMPUTE) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);

        bool isCompute = (stage == RBX_METAL_STAGE_COMPUTE);
        if (out_render_pass_active) {
            *out_render_pass_active = isCompute
                ? ((ctx->computeEnc != nil) ? 1u : 0u)
                : ((ctx->renderEnc != nil) ? 1u : 0u);
        }
        if ((isCompute && !ctx->computeEnc) || (!isCompute && !ctx->renderEnc)) {
            return RBX_METAL_OK;
        }
        if (shader == 0u || dirty_set_mask == 0u) {
            return RBX_METAL_OK;
        }
        if (isCompute && dirty_set_mask != 0xFFFu && ctx->lastComputeBatchEncEpoch != ctx->computeEncEpoch) {
            return RBX_METAL_ERR_PIPELINE;
        }
        auto sit = ctx->shaders.find(shader);
        if (sit == ctx->shaders.end()) return RBX_METAL_ERR_INVALID_ARG;
        const auto &rec = sit->second;

        if (items && item_count > 0u) {
            if (!ctx->dirtyFallbackTextures.empty()) {
                for (uint32_t i = 0u; i < item_count; ++i) {
                    if (items[i].kind == 0u && items[i].handle != 0u) {
                        FlushDirtyFallbackForBufferLocked(ctx, items[i].handle);
                    }
                }
            }
            if (ctx->liveNonAliasSourceBufTextures > 0u) {
                for (uint32_t i = 0u; i < item_count; ++i) {
                    if (items[i].handle == 0u || items[i].set >= 12u || (dirty_set_mask & (1u << items[i].set)) == 0u) {
                        continue;
                    }
                    if (items[i].kind == 1u) {
                        auto tit = ctx->textures.find(items[i].handle);
                        if (tit != ctx->textures.end() && tit->second.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
                            rbx_metal::SyncTextureBufferIfStaleLocked(ctx, tit->second);
                        }
                    } else if (items[i].kind == 3u) {
                        auto rit = ctx->resourceArrays.find(items[i].handle);
                        if (rit != ctx->resourceArrays.end()) {
                            const auto &fbList = (!rit->second.trackedDirty && !rit->second.trackedFallbackHandles.empty())
                                ? rit->second.trackedFallbackHandles
                                : rit->second.fallbackTextureHandles;
                            for (uint64_t fbHandle : fbList) {
                                if (fbHandle == 0u) continue;
                                auto ft = ctx->textures.find(fbHandle);
                                if (ft != ctx->textures.end() && ft->second.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
                                    rbx_metal::SyncTextureBufferIfStaleLocked(ctx, ft->second);
                                }
                            }
                        }
                    }
                }
            }
            if ((isCompute && !ctx->computeEnc) || (!isCompute && !ctx->renderEnc)) {
                if (out_render_pass_active) {
                    *out_render_pass_active = isCompute
                        ? ((ctx->computeEnc != nil) ? 1u : 0u)
                        : ((ctx->renderEnc != nil) ? 1u : 0u);
                }
                return RBX_METAL_OK;
            }
        }

        if (isCompute) {
            if ((dirty_set_mask & (1u << 1)) != 0u) ctx->activeComputeWriteBuffers.clear();
            if ((dirty_set_mask & (1u << 3)) != 0u) ctx->activeComputeDirtyFallbacks.clear();
            for (uint32_t s = 4u; s < 12u; ++s) {
                if ((dirty_set_mask & (1u << s)) != 0u) {
                    EraseSetHandles(ctx->activeComputeBindlessDirtyFallbacks, static_cast<uint8_t>(s));
                }
            }
        } else {
            int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
            if ((dirty_set_mask & (1u << 1)) != 0u) ctx->activeRenderWriteBuffers[stIdx].clear();
            if ((dirty_set_mask & (1u << 3)) != 0u) ctx->activeRenderDirtyFallbacks[stIdx].clear();
            for (uint32_t s = 4u; s < 12u; ++s) {
                if ((dirty_set_mask & (1u << s)) != 0u) {
                    EraseSetHandles(ctx->activeRenderBindlessDirtyFallbacks[stIdx], static_cast<uint8_t>(s));
                }
            }
        }

        auto &batchRead = ctx->scratchBatchRead;
        auto &batchWrite = ctx->scratchBatchWrite;
        batchRead.clear();
        batchWrite.clear();

        uint8_t readBit = isCompute
            ? (1u << 4)
            : ((stage == RBX_METAL_STAGE_VERTEX) ? (1u << 0) : (1u << 2));
        uint8_t writeBit = isCompute
            ? (1u << 5)
            : ((stage == RBX_METAL_STAGE_VERTEX) ? (1u << 1) : (1u << 3));

        id<MTLBuffer> setBuf[4]{ nil, nil, nil, nil };
        uint64_t setOff[4]{ 0u, 0u, 0u, 0u };
        id<MTLArgumentEncoder> setEnc[4]{ nil, nil, nil, nil };
        bool setUsed[4]{ false, false, false, false };

        for (uint32_t s = 0u; s < 4u; ++s) {
            if ((dirty_set_mask & (1u << s)) == 0u ||
                rec.setArgBufSlot[s] == UINT32_MAX ||
                !rec.setArgEncoders[s]) {
                continue;
            }
            uint64_t len = std::max<uint64_t>(rec.setArgEncodedLength[s], 64ull);
            uint64_t align = std::max<uint64_t>(rec.setArgAlignment[s], 256ull);
            id<MTLBuffer> buf = nil;
            uint64_t off = 0u;
            if (!rbx_metal::AllocateArgSpaceLocked(ctx, len, align, &buf, &off)) {
                return RBX_METAL_ERR_OOM;
            }
            id<MTLArgumentEncoder> enc = rec.setArgEncoders[s];
            if (!rec.setDefaultBytes[s].empty() && rec.setDefaultBytes[s].size() <= len) {
                uint8_t *dstBase = (buf == ctx->argRingActive && ctx->argRingActivePtr)
                    ? ctx->argRingActivePtr
                    : static_cast<uint8_t *>([buf contents]);
                std::memcpy(
                    dstBase + off,
                    rec.setDefaultBytes[s].data(),
                    rec.setDefaultBytes[s].size());
                MarkDummyBitsUsed(ctx, rec.setDefaultDummyBitmask[s], readBit, batchRead);
                [enc setArgumentBuffer:buf offset:static_cast<NSUInteger>(off)];
            } else {
                [enc setArgumentBuffer:buf offset:static_cast<NSUInteger>(off)];
                for (const auto &def : rec.setDefaults[s]) {
                    if (def.kind == 0u) {
                        if (ctx->zeroBuffer) {
                            [enc setBuffer:ctx->zeroBuffer offset:0 atIndex:def.argId];
                            MarkDummyBitsUsed(ctx, 1u, readBit, batchRead);
                        }
                    } else if (def.kind == 1u) {
                        id<MTLTexture> dt = rbx_metal::GetDummyTextureForType(ctx, def.texType);
                        if (dt) {
                            [enc setTexture:dt atIndex:def.argId];
                            uint32_t bitIdx = (def.texType < 10u) ? (1u + static_cast<uint32_t>(def.texType)) : 11u;
                            MarkDummyBitsUsed(ctx, static_cast<uint16_t>(1u << bitIdx), readBit, batchRead);
                        }
                    } else if (ctx->dummySampler) {
                        [enc setSamplerState:ctx->dummySampler atIndex:def.argId];
                    }
                }
            }
            setBuf[s] = buf;
            setOff[s] = off;
            setEnc[s] = enc;
            setUsed[s] = true;
        }

        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        if (items && item_count > 0u) {
            for (uint32_t i = 0u; i < item_count; ++i) {
                const auto &it = items[i];
                if (it.kind == 3u) {
                    if (it.set < 12u && (dirty_set_mask & (1u << it.set)) != 0u) {
                        BindResourceArrayBatchLocked(
                            ctx,
                            stage,
                            it.arg_id,
                            it.handle,
                            shader,
                            static_cast<uint8_t>(it.set),
                            true,
                            batchRead,
                            batchWrite);
                    }
                    continue;
                }
                if (it.set >= 4u || !setUsed[it.set] || !setEnc[it.set]) continue;
                const auto &kinds = rec.setSlotKind[it.set];
                if (it.arg_id >= kinds.size()) continue;

                if (it.kind == 0u) {
                    if (kinds[it.arg_id] != 0u) continue;
                    id<MTLBuffer> mtlBuf = ctx->zeroBuffer;
                    NSUInteger effOffset = 0u;
                    bool usedValidBuf = false;
                    if (it.handle != 0u) {
                        auto bit = ctx->buffers.find(it.handle);
                        if (bit != ctx->buffers.end() && bit->second.buffer && it.offset < bit->second.sizeBytes) {
                            mtlBuf = bit->second.buffer;
                            effOffset = static_cast<NSUInteger>(it.offset);
                            bit->second.lastActiveCmdTag = ctx->activeCmdTag;
                            bit->second.lastUsedCmdSeq = nextSeq;
                            bool isWritableBuf = (it.set == 1u) &&
                                (it.arg_id < rec.setSlotWritable[it.set].size()
                                    ? (rec.setSlotWritable[it.set][it.arg_id] != 0u)
                                    : true);
                            if (isWritableBuf) {
                                if (isCompute) {
                                    PushUniqueU64Bounded(ctx->activeComputeWriteBuffers, it.handle);
                                } else {
                                    int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
                                    PushUniqueU64Bounded(ctx->activeRenderWriteBuffers[stIdx], it.handle);
                                }
                            }
                            MarkEpochResUsed(
                                ctx->encoderUseEpoch,
                                bit->second.encUseEpoch,
                                bit->second.encUseMask,
                                mtlBuf,
                                readBit,
                                writeBit,
                                isWritableBuf,
                                batchRead,
                                batchWrite);
                            usedValidBuf = true;
                        }
                    }
                    if (!usedValidBuf && mtlBuf) {
                        MarkDummyBitsUsed(ctx, 1u, readBit, batchRead);
                    }
                    [setEnc[it.set] setBuffer:mtlBuf offset:effOffset atIndex:it.arg_id];
                } else if (it.kind == 1u) {
                    if (kinds[it.arg_id] != 1u || it.handle == 0u) continue;
                    uint8_t expectedTexType = rec.setSlotTexType[it.set][it.arg_id];
                    auto tit = ctx->textures.find(it.handle);
                    if (tit == ctx->textures.end() || tit->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) continue;

                    id<MTLTexture> mtlTex = (it.set == 3u)
                        ? tit->second.texture
                        : (tit->second.sampledTexture ? tit->second.sampledTexture : tit->second.texture);
                    if (it.set == 3u && mtlTex) {
                        MTLPixelFormat pf = [mtlTex pixelFormat];
                        if (pf == MTLPixelFormatRGBA8Unorm_sRGB || pf == MTLPixelFormatBGRA8Unorm_sRGB) {
                            id<MTLTexture> parent = [mtlTex parentTexture];
                            if (parent &&
                                ([parent usage] & MTLTextureUsageShaderWrite) != 0 &&
                                [parent textureType] == [mtlTex textureType] &&
                                [parent width] == [mtlTex width] &&
                                [parent height] == [mtlTex height] &&
                                [parent mipmapLevelCount] == [mtlTex mipmapLevelCount] &&
                                [parent arrayLength] == [mtlTex arrayLength]) {
                                mtlTex = parent;
                            }
                        }
                    }
                    MTLTextureUsage reqUsage = (it.set == 3u)
                        ? (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
                        : MTLTextureUsageShaderRead;
                    MTLTextureType wantType = rbx_metal::ToMetalTextureType(expectedTexType);
                    if (mtlTex && [mtlTex textureType] != wantType) {
                        id<MTLTexture> retyped = GetOrCreateRetypedViewLocked(tit->second, mtlTex, wantType, expectedTexType, it.set != 3u);
                        if (retyped) {
                            mtlTex = retyped;
                        }
                    }
                    if (mtlTex && ([mtlTex usage] & reqUsage) != 0 && [mtlTex textureType] == wantType) {
                        [setEnc[it.set] setTexture:mtlTex atIndex:it.arg_id];
                        bool slotWritable = (it.set == 3u) &&
                            (it.arg_id < rec.setSlotWritable[it.set].size()
                                ? (rec.setSlotWritable[it.set][it.arg_id] != 0u)
                                : true);
                        bool canWrite = (slotWritable && ([mtlTex usage] & MTLTextureUsageShaderWrite) != 0);
                        if (canWrite && tit->second.isTextureBufferFallback != 0u) {
                            if (isCompute) {
                                PushUniqueU64Bounded(ctx->activeComputeDirtyFallbacks, it.handle);
                            } else {
                                int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
                                PushUniqueU64Bounded(ctx->activeRenderDirtyFallbacks[stIdx], it.handle);
                            }
                        }
                        MarkEpochResUsed(
                            ctx->encoderUseEpoch,
                            tit->second.encUseEpoch,
                            tit->second.encUseMask,
                            mtlTex,
                            readBit,
                            writeBit,
                            canWrite,
                            batchRead,
                            batchWrite);
                        if (tit->second.lastActiveCmdTag != ctx->activeCmdTag) {
                            tit->second.lastActiveCmdTag = ctx->activeCmdTag;
                            tit->second.lastUsedCmdSeq = nextSeq;
                            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, mtlTex);
                        }
                    } else if (mtlTex) {
                        uint32_t warnIdx = ctx->batchTexMismatchWarnCount.fetch_add(1u, std::memory_order_relaxed);
                        if (warnIdx < 16u) {
                            NSLog(@"[RewindBoxMetalRHI] Batch texture binding skipped (set=%u arg=%u type=%lu want=%lu usage=0x%lx req=0x%lx)",
                                  it.set,
                                  it.arg_id,
                                  static_cast<unsigned long>([mtlTex textureType]),
                                  static_cast<unsigned long>(wantType),
                                  static_cast<unsigned long>([mtlTex usage]),
                                  static_cast<unsigned long>(reqUsage));
                        }
                    }
                } else if (it.kind == 2u) {
                    if (kinds[it.arg_id] != 2u || it.handle == 0u) continue;
                    auto smpit = ctx->samplers.find(it.handle);
                    if (smpit != ctx->samplers.end() && smpit->second.sampler) {
                        [setEnc[it.set] setSamplerState:smpit->second.sampler atIndex:it.arg_id];
                    }
                }
            }
        }

        bool hasAnySetBufSizesSlot = false;
        for (uint32_t s = 0u; s < 4u; ++s) {
            if (rec.setBufferSizesArgId[s] != UINT32_MAX) {
                hasAnySetBufSizesSlot = true;
                break;
            }
        }
        uint32_t clampedSizesCount = (buffer_sizes && buffer_size_count > 0u) ? std::min(buffer_size_count, 128u) : 0u;
        for (uint32_t s = 0u; s < 4u; ++s) {
            if (!setUsed[s] || !setBuf[s] || rec.setArgBufSlot[s] > 30u) continue;
            if (rec.setBufferSizesArgId[s] != UINT32_MAX && clampedSizesCount > 0u && setEnc[s]) {
                id<MTLBuffer> szBuf = nil;
                uint64_t szOff = 0u;
                uint64_t szBytes = static_cast<uint64_t>(clampedSizesCount) * sizeof(uint32_t);
                if (rbx_metal::AllocateArgSpaceLocked(ctx, szBytes, 16ull, &szBuf, &szOff) && szBuf) {
                    uint8_t *szBase = (szBuf == ctx->argRingActive && ctx->argRingActivePtr)
                        ? ctx->argRingActivePtr
                        : static_cast<uint8_t *>([szBuf contents]);
                    std::memcpy(
                        szBase + szOff,
                        buffer_sizes,
                        static_cast<size_t>(szBytes));
                    [setEnc[s] setArgumentBuffer:setBuf[s] offset:static_cast<NSUInteger>(setOff[s])];
                    [setEnc[s] setBuffer:szBuf offset:static_cast<NSUInteger>(szOff) atIndex:rec.setBufferSizesArgId[s]];
                    batchRead.push_back(szBuf);
                }
            }
            uint32_t slot = rec.setArgBufSlot[s];
            if (isCompute) {
                if (ctx->computeEnc) {
                    [ctx->computeEnc setBuffer:setBuf[s] offset:static_cast<NSUInteger>(setOff[s]) atIndex:slot];
                    ctx->boundComputeBufMask |= (1u << slot);
                }
            } else if (ctx->renderEnc) {
                if (stage == RBX_METAL_STAGE_VERTEX) {
                    [ctx->renderEnc setVertexBuffer:setBuf[s] offset:static_cast<NSUInteger>(setOff[s]) atIndex:slot];
                    ctx->boundVertexBufMask |= (1u << slot);
                } else {
                    [ctx->renderEnc setFragmentBuffer:setBuf[s] offset:static_cast<NSUInteger>(setOff[s]) atIndex:slot];
                    ctx->boundFragmentBufMask |= (1u << slot);
                }
            }
        }

        if (clampedSizesCount > 0u && !hasAnySetBufSizesSlot && rec.needsBufferSizes) {
            NSUInteger szBytes = static_cast<NSUInteger>(std::min(clampedSizesCount, 64u) * sizeof(uint32_t));
            if (szBytes > 0u) {
                if (isCompute) {
                    if (ctx->computeEnc) {
                        [ctx->computeEnc setBytes:buffer_sizes length:szBytes atIndex:rbx_metal::kBufferSizeSlot];
                        ctx->boundComputeBufMask |= (1u << rbx_metal::kBufferSizeSlot);
                    }
                } else if (ctx->renderEnc) {
                    if (stage == RBX_METAL_STAGE_VERTEX) {
                        [ctx->renderEnc setVertexBytes:buffer_sizes length:szBytes atIndex:rbx_metal::kBufferSizeSlot];
                        ctx->boundVertexBufMask |= (1u << rbx_metal::kBufferSizeSlot);
                    } else {
                        [ctx->renderEnc setFragmentBytes:buffer_sizes length:szBytes atIndex:rbx_metal::kBufferSizeSlot];
                        ctx->boundFragmentBufMask |= (1u << rbx_metal::kBufferSizeSlot);
                    }
                }
            }
        }

        if (!batchRead.empty() || !batchWrite.empty()) {
            MTLRenderStages rs = (stage == RBX_METAL_STAGE_VERTEX) ? MTLRenderStageVertex : MTLRenderStageFragment;
            FlushEncoderUseBatchLocked(ctx, isCompute, rs, batchRead, batchWrite);
        }

        if (isCompute && ctx->computeEnc != nil) {
            ctx->lastComputeBatchEncEpoch = ctx->computeEncEpoch;
        }
        if (out_render_pass_active) {
            *out_render_pass_active = isCompute
                ? ((ctx->computeEnc != nil) ? 1u : 0u)
                : ((ctx->renderEnc != nil) ? 1u : 0u);
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_draw(
    rbx_metal_device_t device,
    uint32_t primitive_type,
    uint32_t vertex_start,
    uint32_t vertex_count,
    uint32_t instance_count,
    uint32_t base_instance) {
    if (vertex_count == 0u || instance_count == 0u) return RBX_METAL_OK;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    if (!ctx->renderEnc) {
        return RBX_METAL_ERR_PIPELINE;
    }
    if (!ctx->boundRenderPso) {
        ctx->droppedDrawCalls.fetch_add(1u, std::memory_order_relaxed);
        return RBX_METAL_ERR_INVALID_ARG;
    }
    EnsureBoundRenderBuffersLocked(ctx);
    [ctx->renderEnc drawPrimitives:ToMetalPrimitive(primitive_type)
                       vertexStart:vertex_start
                       vertexCount:vertex_count
                     instanceCount:instance_count
                      baseInstance:base_instance];
    CommitActiveRenderWritesLocked(ctx);
    ctx->drawCalls.fetch_add(1u, std::memory_order_relaxed);
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_draw_indexed(
    rbx_metal_device_t device,
    uint32_t primitive_type,
    uint32_t index_type,
    rbx_metal_buffer_t index_buffer,
    uint64_t index_offset,
    uint32_t index_count,
    uint32_t instance_count,
    int32_t base_vertex,
    uint32_t base_instance) {
    if (index_count == 0u || instance_count == 0u) return RBX_METAL_OK;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    if (!ctx->renderEnc) {
        return RBX_METAL_ERR_PIPELINE;
    }
    if (!ctx->boundRenderPso) {
        ctx->droppedDrawCalls.fetch_add(1u, std::memory_order_relaxed);
        return RBX_METAL_ERR_INVALID_ARG;
    }
    if (!ctx->dirtyFallbackTextures.empty()) {
        @autoreleasepool {
            FlushDirtyFallbackForBufferLocked(ctx, index_buffer);
        }
        if (!ctx->renderEnc || !ctx->boundRenderPso) return RBX_METAL_ERR_PIPELINE;
    }
    auto it = ctx->buffers.find(index_buffer);
    if (it == ctx->buffers.end() || !it->second.buffer) return RBX_METAL_ERR_INVALID_ARG;
    uint64_t idxAlign = (index_type != 0u) ? 4ull : 2ull;
    if (index_offset >= it->second.sizeBytes || (index_offset % idxAlign) != 0ull) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    uint64_t availIndices = (it->second.sizeBytes - index_offset) / idxAlign;
    if (availIndices == 0ull) {
        return RBX_METAL_OK;
    }
    uint32_t effIndexCount = static_cast<uint32_t>(std::min<uint64_t>(index_count, availIndices));

    EnsureBoundRenderBuffersLocked(ctx);
    MTLIndexType mType = (index_type != 0u) ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
    [ctx->renderEnc drawIndexedPrimitives:ToMetalPrimitive(primitive_type)
                               indexCount:effIndexCount
                                indexType:mType
                              indexBuffer:it->second.buffer
                        indexBufferOffset:static_cast<NSUInteger>(index_offset)
                            instanceCount:instance_count
                               baseVertex:base_vertex
                             baseInstance:base_instance];
    it->second.lastActiveCmdTag = ctx->activeCmdTag;
    it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    CommitActiveRenderWritesLocked(ctx);
    ctx->drawCalls.fetch_add(1u, std::memory_order_relaxed);
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_draw_indirect(
    rbx_metal_device_t device,
    uint32_t primitive_type,
    rbx_metal_buffer_t indirect_buffer,
    uint64_t indirect_offset) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->renderEnc) {
            return RBX_METAL_ERR_PIPELINE;
        }
        if (!ctx->boundRenderPso) {
            ctx->droppedDrawCalls.fetch_add(1u, std::memory_order_relaxed);
            return RBX_METAL_ERR_INVALID_ARG;
        }
        FlushDirtyFallbackForBufferLocked(ctx, indirect_buffer);
        if (!ctx->renderEnc || !ctx->boundRenderPso) return RBX_METAL_ERR_PIPELINE;
        auto it = ctx->buffers.find(indirect_buffer);
        if (it == ctx->buffers.end() || !it->second.buffer ||
            indirect_offset >= it->second.sizeBytes || (indirect_offset % 4ull) != 0ull ||
            (it->second.sizeBytes - indirect_offset) < 16ull) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        EnsureBoundRenderBuffersLocked(ctx);
        [ctx->renderEnc drawPrimitives:ToMetalPrimitive(primitive_type)
                        indirectBuffer:it->second.buffer
                  indirectBufferOffset:static_cast<NSUInteger>(indirect_offset)];
        it->second.lastActiveCmdTag = ctx->activeCmdTag;
        it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        CommitActiveRenderWritesLocked(ctx);
        ctx->drawCalls.fetch_add(1u, std::memory_order_relaxed);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_draw_indexed_indirect(
    rbx_metal_device_t device,
    uint32_t primitive_type,
    uint32_t index_type,
    rbx_metal_buffer_t index_buffer,
    uint64_t index_offset,
    rbx_metal_buffer_t indirect_buffer,
    uint64_t indirect_offset) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (!ctx->renderEnc) {
            return RBX_METAL_ERR_PIPELINE;
        }
        if (!ctx->boundRenderPso) {
            ctx->droppedDrawCalls.fetch_add(1u, std::memory_order_relaxed);
            return RBX_METAL_ERR_INVALID_ARG;
        }
        FlushDirtyFallbackForBufferLocked(ctx, index_buffer);
        FlushDirtyFallbackForBufferLocked(ctx, indirect_buffer);
        if (!ctx->renderEnc || !ctx->boundRenderPso) return RBX_METAL_ERR_PIPELINE;
        auto ibIt = ctx->buffers.find(index_buffer);
        auto indIt = ctx->buffers.find(indirect_buffer);
        if (ibIt == ctx->buffers.end() || !ibIt->second.buffer ||
            indIt == ctx->buffers.end() || !indIt->second.buffer) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        uint64_t idxAlign = (index_type != 0u) ? 4ull : 2ull;
        if (index_offset >= ibIt->second.sizeBytes || (index_offset % idxAlign) != 0ull ||
            indirect_offset >= indIt->second.sizeBytes || (indirect_offset % 4ull) != 0ull ||
            (indIt->second.sizeBytes - indirect_offset) < 20ull) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        EnsureBoundRenderBuffersLocked(ctx);
        MTLIndexType mType = (index_type != 0u) ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
        [ctx->renderEnc drawIndexedPrimitives:ToMetalPrimitive(primitive_type)
                                    indexType:mType
                                  indexBuffer:ibIt->second.buffer
                            indexBufferOffset:static_cast<NSUInteger>(index_offset)
                               indirectBuffer:indIt->second.buffer
                         indirectBufferOffset:static_cast<NSUInteger>(indirect_offset)];
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        ibIt->second.lastActiveCmdTag = ctx->activeCmdTag;
        ibIt->second.lastUsedCmdSeq = nextSeq;
        indIt->second.lastActiveCmdTag = ctx->activeCmdTag;
        indIt->second.lastUsedCmdSeq = nextSeq;
        CommitActiveRenderWritesLocked(ctx);
        ctx->drawCalls.fetch_add(1u, std::memory_order_relaxed);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_dispatch_compute(
    rbx_metal_device_t device,
    uint32_t groups_x,
    uint32_t groups_y,
    uint32_t groups_z,
    uint32_t tg_x,
    uint32_t tg_y,
    uint32_t tg_z) {
    if (groups_x == 0u || groups_y == 0u || groups_z == 0u) return RBX_METAL_OK;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    if (!ctx->computeEnc || !ctx->boundComputePso) return RBX_METAL_ERR_INVALID_ARG;

    EnsureBoundComputeBuffersLocked(ctx);
    NSUInteger lx = tg_x > 0u ? tg_x : ctx->boundTgX;
    NSUInteger ly = tg_y > 0u ? tg_y : ctx->boundTgY;
    NSUInteger lz = tg_z > 0u ? tg_z : ctx->boundTgZ;
    NSUInteger maxThreads = [ctx->boundComputePso maxTotalThreadsPerThreadgroup];
    NSUInteger gx = groups_x;
    NSUInteger gy = groups_y;
    NSUInteger gz = groups_z;
    if (maxThreads > 0u) {
        NSUInteger origLy = std::max<NSUInteger>(1u, ly);
        NSUInteger origLz = std::max<NSUInteger>(1u, lz);
        lx = std::clamp<NSUInteger>(lx, 1u, maxThreads);
        ly = std::clamp<NSUInteger>(origLy, 1u, maxThreads / std::max<NSUInteger>(1u, lx));
        lz = std::clamp<NSUInteger>(origLz, 1u, maxThreads / std::max<NSUInteger>(1u, lx * ly));
        if (ly < origLy) {
            gy = (gy * origLy + ly - 1u) / ly;
        }
        if (lz < origLz) {
            gz = (gz * origLz + lz - 1u) / lz;
        }
    }
    [ctx->computeEnc dispatchThreadgroups:MTLSizeMake(gx, gy, gz)
                    threadsPerThreadgroup:MTLSizeMake(lx, ly, lz)];
    CommitActiveComputeWritesLocked(ctx);
    ctx->computeDispatches.fetch_add(1u, std::memory_order_relaxed);
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_memory_barrier(
    rbx_metal_device_t device,
    uint32_t scope_flags) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);

        MTLBarrierScope scope = MTLBarrierScopeBuffers | MTLBarrierScopeTextures;
        if (scope_flags == 1u) scope = MTLBarrierScopeBuffers;
        else if (scope_flags == 2u) scope = MTLBarrierScopeTextures;

        if (ctx->computeEnc) {
            [ctx->computeEnc memoryBarrierWithScope:scope];
        } else if (ctx->renderEnc) {
            if (scope_flags == 1u) {
                [ctx->renderEnc memoryBarrierWithScope:MTLBarrierScopeBuffers
                                           afterStages:MTLRenderStageVertex
                                          beforeStages:(MTLRenderStageVertex | MTLRenderStageFragment)];
            } else {
                // Apple TBDR GPUs (iOS) disallow MTLRenderStageFragment texture barriers; ending the render encoder
                // flushes tile writes coherently so the next draw reopens a load pass.
                rbx_metal::EndActiveEncodersLocked(ctx);
            }
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_cmd_flush(
    rbx_metal_device_t device,
    uint8_t wait_completed) {
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        id<MTLCommandBuffer> waitCmd = nil;
        uint64_t waitSeq = 0;
        {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            rbx_metal_status_t st = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            if (st != RBX_METAL_OK) return st;
            if (wait_completed) {
                waitCmd = ctx->lastSubmittedCmd;
                waitSeq = ctx->lastSubmittedCmdSeq;
            }
        }
        if (waitCmd) {
            [waitCmd waitUntilCompleted];
            if (waitCmd.status != MTLCommandBufferStatusCompleted) {
                rbx_metal::NoteCommandBufferErrorLockedOrAsync(ctx->asyncState, waitCmd, "flush");
                return RBX_METAL_ERR_INTERNAL;
            }
            rbx_metal::AdvanceCompletedSeq(ctx->asyncState, waitSeq);
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_sync_signal(
    rbx_metal_device_t device,
    uint64_t sync_id,
    uint8_t flush_now) {
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        ctx->pendingSignalSync = std::max(ctx->pendingSignalSync, sync_id);
        if (ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire)) {
            if (sync_id > 0 && ctx->sharedEvent) {
                ctx->lastSubmittedSync.store(sync_id, std::memory_order_release);
                ctx->asyncState->lastCompletedSync.store(sync_id, std::memory_order_release);
                ctx->pendingSignalSync = 0;
            }
            return RBX_METAL_OK;
        }
        uint64_t waitTarget = ctx->asyncState
            ? ctx->asyncState->waitingSyncTarget.load(std::memory_order_acquire)
            : 0ull;
        bool waiterNeedFlush = (waitTarget > 0ull) && (ctx->pendingSignalSync >= waitTarget);
        if (flush_now) {
            if (!ctx->activeCmd) {
                id<MTLCommandBuffer> cmd = rbx_metal::EnsureCommandBufferLocked(ctx);
                if (!cmd) return RBX_METAL_ERR_INTERNAL;
            }
            return rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
        }
        if (waiterNeedFlush) {
            if (ctx->renderEnc != nil) {
                ctx->urgentFlushRequested.store(true, std::memory_order_release);
                return RBX_METAL_OK;
            }
            if (!ctx->activeCmd) {
                id<MTLCommandBuffer> cmd = rbx_metal::EnsureCommandBufferLocked(ctx);
                if (!cmd) return RBX_METAL_ERR_INTERNAL;
            }
            return rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
        }
        if (!ctx->activeCmd && ctx->pendingSignalSync > 0ull) {
            uint64_t completedSeq = ctx->asyncState
                ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                : 0ull;
            uint64_t committedSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire);
            bool preloadIdle = (!ctx->pendingPreloadCmd) &&
                               (!ctx->lastPreloadCmd || ctx->lastPreloadCmd.status >= MTLCommandBufferStatusCompleted);
            if (preloadIdle && completedSeq >= committedSeq) {
                uint64_t target = ctx->pendingSignalSync;
                if (ctx->sharedEvent && [ctx->sharedEvent signaledValue] < target) {
                    ctx->sharedEvent.signaledValue = target;
                }
                uint64_t prevSub = ctx->lastSubmittedSync.load(std::memory_order_relaxed);
                while (target > prevSub &&
                       !ctx->lastSubmittedSync.compare_exchange_weak(prevSub, target, std::memory_order_release)) {
                }
                rbx_metal::AdvanceCompletedSync(ctx->asyncState, target);
                ctx->pendingSignalSync = 0ull;
            }
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_sync_wait(
    rbx_metal_device_t device,
    uint64_t sync_id) {
    if (sync_id == 0u) return RBX_METAL_OK;
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    std::shared_ptr<rbx_metal::AsyncDeviceState> state = ctx->asyncState;
    if (state && state->lastCompletedSync.load(std::memory_order_acquire) >= sync_id) {
        return RBX_METAL_OK;
    }

    if (state) {
        uint64_t wprev = state->waitingSyncTarget.load(std::memory_order_relaxed);
        while (sync_id > wprev &&
               !state->waitingSyncTarget.compare_exchange_weak(
                   wprev, sync_id, std::memory_order_release)) {
        }
    }

    @autoreleasepool {
        auto clearWaitTarget = [&]() {
            if (!state) return;
            uint64_t cur = state->waitingSyncTarget.load(std::memory_order_acquire);
            while (cur == sync_id &&
                   !state->waitingSyncTarget.compare_exchange_weak(
                       cur, 0ull, std::memory_order_release)) {
            }
        };

        const auto waitStart = std::chrono::steady_clock::now();
        const auto deadline = waitStart + std::chrono::milliseconds(5000);
        for (;;) {
            id<MTLSharedEvent> ev = nil;
            id<MTLCommandBuffer> waitCmd = nil;
            uint64_t waitSeq = 0;
            bool pendingRenderPassGrace = false;
            bool syncSubmitted = false;
            {
                std::lock_guard<std::mutex> lock(ctx->mutex);
                ev = ctx->sharedEvent;
                if (state && state->backgrounded.load(std::memory_order_acquire)) {
                    clearWaitTarget();
                    return RBX_METAL_OK;
                }
                if (ev && [ev signaledValue] >= sync_id) {
                    rbx_metal::AdvanceCompletedSync(state, [ev signaledValue]);
                    clearWaitTarget();
                    return RBX_METAL_OK;
                }
                uint64_t submittedSync = ctx->lastSubmittedSync.load(std::memory_order_acquire);
                if (submittedSync < sync_id && ctx->pendingSignalSync >= sync_id) {
                    auto now = std::chrono::steady_clock::now();
                    auto graceRef = (ctx->renderEnc != nil && ctx->renderPassStartedAt > waitStart)
                        ? ctx->renderPassStartedAt
                        : waitStart;
                    bool graceElapsed =
                        (now - graceRef) >= std::chrono::milliseconds(2);
                    if (ctx->renderEnc == nil) {
                        if (!ctx->activeCmd) {
                            rbx_metal::EnsureCommandBufferLocked(ctx);
                        }
                        if (ctx->activeCmd) {
                            rbx_metal_status_t st = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
                            if (st != RBX_METAL_OK) {
                                clearWaitTarget();
                                return st;
                            }
                        }
                    } else {
                        ctx->urgentFlushRequested.store(true, std::memory_order_release);
                        bool safetyFallback = (now - waitStart) >= std::chrono::milliseconds(250);
                        if ((graceElapsed || safetyFallback) && ctx->activeCmd) {
                            rbx_metal_status_t st = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
                            if (st != RBX_METAL_OK) {
                                clearWaitTarget();
                                return st;
                            }
                        } else {
                            pendingRenderPassGrace = true;
                        }
                    }
                    submittedSync = ctx->lastSubmittedSync.load(std::memory_order_acquire);
                }
                syncSubmitted = (submittedSync >= sync_id);
                if (!ev && syncSubmitted) {
                    waitCmd = ctx->lastSubmittedCmd;
                    waitSeq = ctx->lastSubmittedCmdSeq;
                }
            }

            if (waitCmd) {
                [waitCmd waitUntilCompleted];
                rbx_metal::AdvanceCompletedSeq(state, waitSeq);
            }
            if (!ev) {
                clearWaitTarget();
                return RBX_METAL_OK;
            }
            uint64_t obs = [ev signaledValue];
            rbx_metal::AdvanceCompletedSync(state, obs);
            if (obs >= sync_id) {
                clearWaitTarget();
                return RBX_METAL_OK;
            }
            auto now = std::chrono::steady_clock::now();
            if (now >= deadline) {
                clearWaitTarget();
                return RBX_METAL_OK;
            }
            uint64_t remMs = static_cast<uint64_t>(
                std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count());
            uint64_t sliceMs = (pendingRenderPassGrace || !syncSubmitted)
                ? std::clamp<uint64_t>(remMs, 1ull, 2ull)
                : std::clamp<uint64_t>(remMs, 1ull, 10ull);
            if (!state || !state->backgrounded.load(std::memory_order_acquire)) {
                [ev waitUntilSignaledValue:sync_id timeoutMS:sliceMs];
            }
            obs = [ev signaledValue];
            rbx_metal::AdvanceCompletedSync(state, obs);
            if (obs >= sync_id) {
                clearWaitTarget();
                return RBX_METAL_OK;
            }
        }
    }
}

uint64_t rbx_metal_sync_current(rbx_metal_device_t device) {
    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return 0u;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        if (ctx->pendingSignalSync > 0ull && !ctx->activeCmd) {
            uint64_t completedSeq = ctx->asyncState
                ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                : 0ull;
            uint64_t committedSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire);
            bool preloadIdle = (!ctx->pendingPreloadCmd) &&
                               (!ctx->lastPreloadCmd || ctx->lastPreloadCmd.status >= MTLCommandBufferStatusCompleted);
            if (preloadIdle && completedSeq >= committedSeq) {
                uint64_t target = ctx->pendingSignalSync;
                if (ctx->sharedEvent && [ctx->sharedEvent signaledValue] < target) {
                    ctx->sharedEvent.signaledValue = target;
                }
                uint64_t prevSub = ctx->lastSubmittedSync.load(std::memory_order_relaxed);
                while (target > prevSub &&
                       !ctx->lastSubmittedSync.compare_exchange_weak(prevSub, target, std::memory_order_release)) {
                }
                rbx_metal::AdvanceCompletedSync(ctx->asyncState, target);
                ctx->pendingSignalSync = 0ull;
            }
        }
        uint64_t completed = ctx->asyncState ? ctx->asyncState->lastCompletedSync.load(std::memory_order_acquire) : 0u;
        if (ctx->sharedEvent) {
            uint64_t val = [ctx->sharedEvent signaledValue];
            return std::max(val, completed);
        }
        return completed;
    }
}

rbx_metal_status_t rbx_metal_query_create(
    rbx_metal_device_t device,
    rbx_metal_query_t *out_query) {
    if (!out_query) return RBX_METAL_ERR_INVALID_ARG;
    *out_query = 0;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        uint32_t chosenSlot = rbx_metal::kMaxOcclusionQuerySlots;
        if (!AllocVisibilitySlotLocked(ctx, &chosenSlot)) {
            return RBX_METAL_ERR_OOM;
        }

        rbx_metal::QueryRecord rec;
        rec.slot = chosenSlot;
        rec.usedInRenderPass = 0u;
        rec.extraSlots.clear();
        rec.retiredSamples = 0ull;
        rec.primarySlotRetireSeq = 0ull;
        rec.signalAtEnd = 0;
        rec.ended = 0;
        uint64_t handle = ctx->queries.insert(std::move(rec));
        *out_query = handle;
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_query_begin(
    rbx_metal_device_t device,
    rbx_metal_query_t query) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->queries.find(query);
        if (it == ctx->queries.end()) return RBX_METAL_ERR_INVALID_ARG;
        it->second.ended = 0u;
        it->second.usedInRenderPass = 0u;
        it->second.retiredSamples = 0ull;
        it->second.primarySlotRetireSeq = 0ull;
        it->second.submitSeq = 0ull;
        it->second.signalAtEnd = 0ull;
        if (!it->second.extraSlots.empty()) {
            uint64_t completed = ctx->asyncState
                ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                : 0ull;
            uint64_t retireSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) +
                                 ((ctx->activeCmd != nil || ctx->pendingPreloadCmd != nil) ? 1ull : 0ull);
            bool deferRelease = (retireSeq > 0ull && completed < retireSeq);
            for (const auto &extra : it->second.extraSlots) {
                if (extra.slot < ctx->visibilitySlotInUse.size()) {
                    if (deferRelease) {
                        ctx->deferredVisibilitySlotReleases.push_back(
                            rbx_metal::DeferredVisibilitySlotRelease{extra.slot, retireSeq});
                    } else {
                        ctx->visibilitySlotInUse[extra.slot] = 0u;
                    }
                }
            }
            it->second.extraSlots.clear();
        }
        if (ctx->visibilityBuffer && it->second.slot < rbx_metal::kMaxOcclusionQuerySlots) {
            uint64_t *slots = static_cast<uint64_t *>([ctx->visibilityBuffer contents]);
            slots[it->second.slot] = 0ull;
        }
        ctx->activeQueryHandle = query;
        if (ctx->renderEnc && ctx->activeRenderPassHasVisibilityBuffer && ctx->visibilityBuffer) {
            BindQuerySlotForRenderPassLocked(ctx, ctx->renderEnc, it->second);
        }
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_query_end(
    rbx_metal_device_t device,
    rbx_metal_query_t query) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->queries.find(query);
        if (it == ctx->queries.end()) return RBX_METAL_ERR_INVALID_ARG;
        if (ctx->renderEnc && ctx->activeRenderPassHasVisibilityBuffer) {
            [ctx->renderEnc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
        }
        if (ctx->activeQueryHandle == query) {
            ctx->activeQueryHandle = 0;
        }
        it->second.ended = 1u;
        it->second.signalAtEnd = ctx->lastSubmittedSync.load(std::memory_order_acquire) + 1u;
        it->second.submitSeq = ctx->activeCmd ? 0ull : ctx->lastCommittedCmdSeq.load(std::memory_order_acquire);
        return RBX_METAL_OK;
    }
}

rbx_metal_status_t rbx_metal_query_read(
    rbx_metal_device_t device,
    rbx_metal_query_t query,
    uint8_t wait_ready,
    uint64_t *out_value,
    uint8_t *out_ready) {
    if (!out_value) return RBX_METAL_ERR_INVALID_ARG;
    *out_value = 0u;
    if (out_ready) *out_ready = 0u;

    std::shared_ptr<rbx_metal::DeviceContext> ctxSp = rbx_metal::AcquireDevice(device);
    rbx_metal::DeviceContext *ctx = ctxSp.get();
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    id<MTLCommandBuffer> waitCmd = nil;
    uint64_t waitSeq = 0;
    {
    @autoreleasepool {
            std::lock_guard<std::mutex> lock(ctx->mutex);
            auto it = ctx->queries.find(query);
            if (it == ctx->queries.end()) return RBX_METAL_ERR_INVALID_ARG;
            if (wait_ready) {
                if (ctx->activeCmd) {
                    rbx_metal_status_t st = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
                    if (st != RBX_METAL_OK) return st;
                }
                waitCmd = ctx->lastSubmittedCmd;
                waitSeq = ctx->lastSubmittedCmdSeq;
            }
        }
        if (waitCmd) {
            [waitCmd waitUntilCompleted];
            rbx_metal::AdvanceCompletedSeq(ctx->asyncState, waitSeq);
        }

        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->queries.find(query);
        if (it == ctx->queries.end()) return RBX_METAL_ERR_INVALID_ARG;

        if (!ctx->visibilityBuffer || it->second.slot >= rbx_metal::kMaxOcclusionQuerySlots) {
            return RBX_METAL_ERR_INTERNAL;
        }
        const uint64_t *slots = static_cast<const uint64_t *>([ctx->visibilityBuffer contents]);
        uint64_t total = it->second.retiredSamples + slots[it->second.slot];
        for (const auto &extra : it->second.extraSlots) {
            if (extra.slot < rbx_metal::kMaxOcclusionQuerySlots) {
                total += slots[extra.slot];
            }
        }
        *out_value = total;
        if (out_ready) {
            uint64_t completedSeq = ctx->asyncState ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire) : 0u;
            bool isEnded = (it->second.ended != 0u);
            bool seqDone = (wait_ready != 0u) ||
                           ((it->second.submitSeq > 0u)
                                ? (it->second.submitSeq <= completedSeq)
                                : (!ctx->activeCmd && completedSeq >= ctx->lastCommittedCmdSeq.load(std::memory_order_acquire)));
            *out_ready = (isEnded && seqDone) ? 1u : 0u;
        }
        return RBX_METAL_OK;
    }
}

void rbx_metal_query_destroy(
    rbx_metal_device_t device,
    rbx_metal_query_t query) {
    if (query == 0) return;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return;
    @autoreleasepool {
        std::lock_guard<std::mutex> lock(ctx->mutex);
        auto it = ctx->queries.find(query);
        if (it == ctx->queries.end()) return;
        if (ctx->activeQueryHandle == query) {
            if (ctx->renderEnc && ctx->activeRenderPassHasVisibilityBuffer) {
                [ctx->renderEnc setVisibilityResultMode:MTLVisibilityResultModeDisabled offset:0];
            }
            ctx->activeQueryHandle = 0;
        }
    uint64_t completed = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
    uint64_t retireSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) +
                         ((ctx->activeCmd != nil || ctx->pendingPreloadCmd != nil) ? 1ull : 0ull);
    bool deferRelease = (retireSeq > 0ull && completed < retireSeq);
    if (it->second.slot < ctx->visibilitySlotInUse.size()) {
        if (deferRelease) {
            ctx->deferredVisibilitySlotReleases.push_back(
                rbx_metal::DeferredVisibilitySlotRelease{it->second.slot, retireSeq});
        } else {
            ctx->visibilitySlotInUse[it->second.slot] = 0u;
        }
    }
    for (const auto &extra : it->second.extraSlots) {
        if (extra.slot < ctx->visibilitySlotInUse.size()) {
            if (deferRelease) {
                ctx->deferredVisibilitySlotReleases.push_back(
                    rbx_metal::DeferredVisibilitySlotRelease{extra.slot, retireSeq});
            } else {
                ctx->visibilitySlotInUse[extra.slot] = 0u;
            }
        }
    }
    ctx->queries.erase(it);
    }
}

} // extern "C"
