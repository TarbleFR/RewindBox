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
                if (ctx->recentResidencySet) {
                    id<MTLResidencySet> recent = (id<MTLResidencySet>)ctx->recentResidencySet;
                    [recent addAllocation:(id<MTLAllocation>)allocation];
                    ctx->recentResidencyMembers[key] = allocation;
                    ctx->recentResidencyHasAdditions = true;
                } else {
                    id<MTLResidencySet> rset = (id<MTLResidencySet>)ctx->residencySet;
                    [rset addAllocation:(id<MTLAllocation>)allocation];
                    ctx->residencyHasAdditions = true;
                }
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
            uint64_t retireM4 = 0ull;
            if (ctx->useMetal4Commands) {
                uint64_t cur = ctx->m4TimelineSeq.load(std::memory_order_acquire);
                uint64_t pendingCbs = (ctx->activeCmd4 != nil ? 1ull : 0ull) +
                                      (ctx->pendingPreloadCmd4 != nil ? 1ull : 0ull);
                retireM4 = cur + std::max<uint64_t>(pendingCbs, 1ull);
            }
            DeferredResidencyRemoval rem;
            rem.allocation = allocation;
            rem.bytes = bytes;
            rem.retireSeq = retireSeq;
            rem.retireM4Tick = retireM4;
            auto rit = ctx->recentResidencyMembers.find(key);
            if (rit != ctx->recentResidencyMembers.end()) {
                ctx->recentResidencyMembers.erase(rit);
                ctx->deferredRecentResidencyRemovals.push_back(std::move(rem));
            } else {
                ctx->deferredResidencyRemovals.push_back(std::move(rem));
            }
        }
    }
}

void RemoveResidencyResourceImmediateLocked(DeviceContext *ctx, id allocation, uint64_t bytes) {
    if (!ctx || !allocation) return;
    if (@available(iOS 18.0, macOS 15.0, *)) {
        if (!ctx->residencySet) return;
        const void *key = (__bridge const void *)allocation;
        auto rit = ctx->residencyRefcounts.find(key);
        if (rit == ctx->residencyRefcounts.end()) return;
        if (rit->second > 1u) {
            rit->second--;
            return;
        }
        ctx->residencyRefcounts.erase(rit);
        auto recIt = ctx->recentResidencyMembers.find(key);
        if (recIt != ctx->recentResidencyMembers.end()) {
            ctx->recentResidencyMembers.erase(recIt);
            if (ctx->recentResidencySet) {
                [(id<MTLResidencySet>)ctx->recentResidencySet removeAllocation:(id<MTLAllocation>)allocation];
                ctx->recentResidencyPendingRemovedBytes += bytes;
                ctx->recentResidencyPendingRemovedCount++;
            }
        } else {
            [(id<MTLResidencySet>)ctx->residencySet removeAllocation:(id<MTLAllocation>)allocation];
            ctx->residencyPendingRemovedBytes += bytes;
            ctx->residencyPendingRemovedCount++;
        }
    }
}

void TrackTransientResidencyLocked(DeviceContext *ctx, id allocation, uint64_t bytes) {
    if (!ctx || !allocation) return;
    if (@available(iOS 18.0, macOS 15.0, *)) {
        if (ctx->transientResidencySet) {
            const void *key = (__bridge const void *)allocation;
            uint32_t &refCount = ctx->transientResidencyRefcounts[key];
            refCount++;
            if (refCount == 1u) {
                id<MTLResidencySet> tset = (id<MTLResidencySet>)ctx->transientResidencySet;
                [tset addAllocation:(id<MTLAllocation>)allocation];
                ctx->transientResidencyHasAdditions = true;
            }
            uint64_t retireSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            uint64_t retireM4 = 0ull;
            if (ctx->useMetal4Commands) {
                uint64_t cur = ctx->m4TimelineSeq.load(std::memory_order_acquire);
                uint64_t pendingCbs = (ctx->activeCmd4 != nil ? 1ull : 0ull) +
                                      (ctx->pendingPreloadCmd4 != nil ? 1ull : 0ull);
                retireM4 = cur + std::max<uint64_t>(pendingCbs, 1ull);
            }
            DeferredResidencyRemoval rem;
            rem.allocation = allocation;
            rem.bytes = bytes;
            rem.retireSeq = retireSeq;
            rem.retireM4Tick = retireM4;
            ctx->deferredTransientResidencyRemovals.push_back(std::move(rem));
            return;
        }
    }
    if (!ctx->residencySet) return;
    TrackResidencyResourceLocked(ctx, allocation);
    UntrackResidencyResourceLocked(ctx, allocation, bytes);
}

void CommitResidencyIfNeededLocked(DeviceContext *ctx, bool forceCommit) {
    if (!ctx) return;
    if (@available(iOS 18.0, macOS 15.0, *)) {
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        uint64_t doneM4 = Metal4CompletedTickLocked(ctx);
        bool m4Idle = IsMetal4QueueIdleLocked(ctx);
        bool destroyed = ctx->asyncState && ctx->asyncState->destroyed.load(std::memory_order_acquire);

        if (ctx->transientResidencySet) {
            id<MTLResidencySet> tset = (id<MTLResidencySet>)ctx->transientResidencySet;
            while (!ctx->deferredTransientResidencyRemovals.empty()) {
                const auto &front = ctx->deferredTransientResidencyRemovals.front();
                if (!destroyed &&
                    (front.retireSeq > completedSeq || (!m4Idle && front.retireM4Tick > doneM4))) {
                    break;
                }
                if (front.allocation) {
                    const void *key = (__bridge const void *)front.allocation;
                    auto tit = ctx->transientResidencyRefcounts.find(key);
                    if (tit != ctx->transientResidencyRefcounts.end()) {
                        if (tit->second > 1u) {
                            tit->second--;
                        } else {
                            ctx->transientResidencyRefcounts.erase(tit);
                            [tset removeAllocation:(id<MTLAllocation>)front.allocation];
                            ctx->transientResidencyPendingRemovedBytes += front.bytes;
                            ctx->transientResidencyPendingRemovedCount++;
                        }
                    }
                }
                ctx->deferredTransientResidencyRemovals.pop_front();
            }

            constexpr uint64_t kTransientCommitBytesThreshold = 1ull * 1024ull * 1024ull;
            constexpr uint32_t kTransientCommitCountThreshold = 8u;
            constexpr uint32_t kTransientCommitCadence = 16u;

            bool tPending = ctx->transientResidencyHasAdditions || ctx->transientResidencyPendingRemovedCount > 0u;
            bool tNeedCommit =
                (forceCommit && tPending) ||
                ctx->transientResidencyHasAdditions ||
                ctx->transientResidencyPendingRemovedBytes >= kTransientCommitBytesThreshold ||
                ctx->transientResidencyPendingRemovedCount >= kTransientCommitCountThreshold ||
                (ctx->transientResidencyPendingRemovedCount > 0u &&
                 ctx->transientResidencyCommitsSinceRemoval >= kTransientCommitCadence);

            if (tNeedCommit) {
                [tset commit];
                ctx->transientResidencyHasAdditions = false;
                ctx->transientResidencyPendingRemovedBytes = 0u;
                ctx->transientResidencyPendingRemovedCount = 0u;
                ctx->transientResidencyCommitsSinceRemoval = 0u;
            } else if (ctx->transientResidencyPendingRemovedCount > 0u) {
                ctx->transientResidencyCommitsSinceRemoval++;
            }
        }

        if (!ctx->residencySet) return;
        id<MTLResidencySet> rset = (id<MTLResidencySet>)ctx->residencySet;
        id<MTLResidencySet> recentRset = ctx->recentResidencySet
            ? (id<MTLResidencySet>)ctx->recentResidencySet
            : nil;

        std::vector<id> promoted;
        if (recentRset) {
            while (!ctx->deferredRecentResidencyRemovals.empty()) {
                const auto &front = ctx->deferredRecentResidencyRemovals.front();
                if (!destroyed &&
                    (front.retireSeq > completedSeq || (!m4Idle && front.retireM4Tick > doneM4))) {
                    break;
                }
                if (front.allocation) {
                    const void *key = (__bridge const void *)front.allocation;
                    if (ctx->residencyRefcounts.find(key) == ctx->residencyRefcounts.end()) {
                        [recentRset removeAllocation:(id<MTLAllocation>)front.allocation];
                    }
                }
                ctx->recentResidencyPendingRemovedBytes += front.bytes;
                ctx->recentResidencyPendingRemovedCount++;
                ctx->deferredRecentResidencyRemovals.pop_front();
            }

            bool shouldPromote =
                ctx->recentResidencyMembers.size() >= kRecentResidencyPromoteThreshold ||
                (forceCommit && ctx->recentResidencyMembers.size() >= 128u);
            if (shouldPromote) {
                promoted.reserve(ctx->recentResidencyMembers.size());
                for (const auto &kv : ctx->recentResidencyMembers) {
                    if (kv.second) {
                        [rset addAllocation:(id<MTLAllocation>)kv.second];
                        promoted.push_back(kv.second);
                    }
                }
                ctx->recentResidencyMembers.clear();
                if (!promoted.empty()) {
                    ctx->residencyHasAdditions = true;
                }
            }
        }

        while (!ctx->deferredResidencyRemovals.empty()) {
            const auto &front = ctx->deferredResidencyRemovals.front();
            if (!destroyed &&
                (front.retireSeq > completedSeq || (!m4Idle && front.retireM4Tick > doneM4))) {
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

        constexpr uint64_t removalBytesThreshold = 8ull * 1024ull * 1024ull;
        constexpr uint32_t kRemovalCommitCountThreshold = 128u;
        constexpr uint32_t kRemovalCommitCadence = 120u;

        bool hasPendingChanges = ctx->residencyHasAdditions || ctx->residencyPendingRemovedCount > 0u;
        bool needCommit =
            (forceCommit && hasPendingChanges) ||
            ctx->residencyHasAdditions ||
            ctx->residencyPendingRemovedBytes >= removalBytesThreshold ||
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

        if (recentRset) {
            bool didPromote = !promoted.empty();
            if (didPromote) {
                // Remove promoted entries only AFTER main rset commit completes (zero residency gap),
                // leaving any still-in-flight deferredRecentResidencyRemovals untouched.
                for (id alloc : promoted) {
                    const void *key = (__bridge const void *)alloc;
                    if (ctx->recentResidencyMembers.find(key) == ctx->recentResidencyMembers.end()) {
                        [recentRset removeAllocation:(id<MTLAllocation>)alloc];
                    }
                }
            }

            constexpr uint64_t kRecentRemovalCommitBytesThreshold = 2ull * 1024ull * 1024ull;
            constexpr uint32_t kRecentRemovalCommitCountThreshold = 32u;
            constexpr uint32_t kRecentRemovalCommitCadence = 32u;

            bool rcPending = ctx->recentResidencyHasAdditions || didPromote ||
                             ctx->recentResidencyPendingRemovedCount > 0u;
            bool rcNeedCommit =
                (forceCommit && rcPending) ||
                ctx->recentResidencyHasAdditions ||
                didPromote ||
                ctx->recentResidencyPendingRemovedBytes >= kRecentRemovalCommitBytesThreshold ||
                ctx->recentResidencyPendingRemovedCount >= kRecentRemovalCommitCountThreshold ||
                (ctx->recentResidencyPendingRemovedCount > 0u &&
                 ctx->recentResidencyCommitsSinceRemoval >= kRecentRemovalCommitCadence);

            if (rcNeedCommit) {
                [recentRset commit];
                ctx->recentResidencyHasAdditions = false;
                ctx->recentResidencyPendingRemovedBytes = 0u;
                ctx->recentResidencyPendingRemovedCount = 0u;
                ctx->recentResidencyCommitsSinceRemoval = 0u;
            } else if (ctx->recentResidencyPendingRemovedCount > 0u) {
                ctx->recentResidencyCommitsSinceRemoval++;
            }
        }
    }
}

void ClearInPassShadowsWithoutReplayLocked(DeviceContext *ctx) {
    if (!ctx) return;
    for (uint64_t h : ctx->inPassShadowBufHandles) {
        auto bit = ctx->buffers.find(h);
        if (bit != ctx->buffers.end()) {
            bit->second.inPassShadows.clear();
        }
    }
    ctx->inPassShadowBufHandles.clear();
    ctx->inPassShadowTotalBytes = 0ull;
    ctx->inPassSyncedShadowGen = ctx->inPassShadowGen;
    ctx->inPassSyncedComputeShadowGen = ctx->inPassShadowGen;
}

void FlushInPassShadowsForBufferIntoActiveComputeLocked(DeviceContext *ctx, uint64_t bufHandle) {
    if (!ctx || bufHandle == 0ull || ctx->inPassShadowFlushing) return;
    auto bit = ctx->buffers.find(bufHandle);
    if (bit == ctx->buffers.end() || bit->second.inPassShadows.empty()) return;

    struct FlushingGuard {
        bool &flag;
        ~FlushingGuard() { flag = false; }
    } guard{ctx->inPassShadowFlushing};
    ctx->inPassShadowFlushing = true;

    std::vector<BufferInPassShadow> shadows;
    shadows.swap(bit->second.inPassShadows);

    auto &handles = ctx->inPassShadowBufHandles;
    for (size_t i = 0; i < handles.size(); ++i) {
        if (handles[i] == bufHandle) {
            handles[i] = handles.back();
            handles.pop_back();
            break;
        }
    }

    uint64_t droppedBytes = 0ull;
    for (const auto &sh : shadows) {
        if (sh.end > sh.start) {
            droppedBytes += (sh.end - sh.start);
        }
    }
    if (droppedBytes >= ctx->inPassShadowTotalBytes) {
        ctx->inPassShadowTotalBytes = 0ull;
    } else {
        ctx->inPassShadowTotalBytes -= droppedBytes;
    }
    ctx->inPassShadowGen++;

    bool bg = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
    if (bg) return;

    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    for (const auto &sh : shadows) {
        if (!sh.shadowBuf || sh.end <= sh.start) continue;
        bit = ctx->buffers.find(bufHandle);
        if (bit == ctx->buffers.end() || !bit->second.buffer) return;
        uint64_t sz = sh.end - sh.start;
        bool dstMayAliasTex = DoesRangeOverlapTextureAliasLocked(bit->second, sh.start, sz);
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        if (completedSeq < bit->second.lastGpuMutateSeq) {
            completedSeq = RefreshCompletedCmdSeqLocked(ctx);
        }
        uint64_t completedM4Tick = ctx->useMetal4Commands ? Metal4CompletedTickLocked(ctx) : 0ull;
        bool dstHasPendingGpuWrite =
            DoesBufferRangeHavePendingGpuWriteLocked(
                ctx, bit->second, sh.start, sz, completedSeq, completedM4Tick) ||
            dstMayAliasTex ||
            DoesRangeOverlapNonAliasSourceBufTexLocked(ctx, bit->second, sh.start, sz);
        EncodeCopyBufferLocked(
            ctx,
            /*preload=*/false,
            sh.shadowBuf,
            sh.shadowOff,
            bit->second.buffer,
            sh.start,
            sz,
            /*dstMayAliasTexture=*/dstMayAliasTex,
            /*srcIsImmutableStaging=*/true,
            /*dstNoQueueHazard=*/false,
            /*dstPureWarQueueHazard=*/!dstHasPendingGpuWrite);
        TouchBufferInActiveCmdLocked(
            ctx,
            bit->second,
            nextSeq,
            sh.start,
            sz,
            /*isWrite=*/true,
            /*forceAllDirty=*/false);
    }
}

void FlushAllInPassShadowsIntoActiveComputeLocked(DeviceContext *ctx) {
    if (!ctx || ctx->inPassShadowBufHandles.empty() || ctx->inPassShadowFlushing) return;
    std::vector<uint64_t> handles = ctx->inPassShadowBufHandles;
    for (uint64_t h : handles) {
        FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, h);
    }
}

#if RBX_HAS_METAL4_SDK
static void FlushDeferredM4RenderQueueBarrierLocked(
    DeviceContext *ctx,
    id<MTL4RenderCommandEncoder> enc4,
    bool needVertex) API_AVAILABLE(ios(26.0), macos(26.0));

static void CloseM4ComputeEncoderLocked(DeviceContext *ctx) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!ctx || !ctx->computeEnc4) return;
    FlushPendingBcCopiesLocked(ctx, /*preload=*/false);
    [(id<MTL4ComputeCommandEncoder>)ctx->computeEnc4 endEncoding];
    ctx->computeEnc4 = nil;
    if (ctx->m4ComputeEncHadBlit) {
        ctx->m4ActiveDirtyStages |= kM4StageBlit;
        ctx->m4QueueDirtyStagesForVertex |= kM4StageBlit;
        if (ctx->m4ComputeEncWroteNonTexture || ctx->m4ComputeBlitOverflow) {
            ctx->m4DirtyBufferWriteStagesForVertex |= kM4StageBlit;
        }
    }
    if (ctx->m4ComputeEncHadDispatch) {
        ctx->m4ActiveDirtyStages |= kM4StageDispatch;
        ctx->m4QueueDirtyStagesForVertex |= kM4StageDispatch;
        ctx->m4DirtyBufferWriteStagesForVertex |= kM4StageDispatch;
    }
    ctx->m4PendingQueueAfterForBlit = 0u;
    ctx->m4PendingQueueAfterForDispatch = 0u;
    ctx->m4BlitWarCoveredStages = 0u;
    ctx->m4ComputeBoundShaderSetsMask = 0xFFFu;
    ctx->m4ComputeLastShaderHandle = 0ull;
    ctx->m4ComputeEncDirtyStages = 0u;
    ctx->m4ComputeEncExplicitBarrierAfter = 0u;
    ctx->m4ComputeEncHadDispatch = false;
    ctx->m4ComputeEncHadBlit = false;
    ctx->m4ComputeEncWroteNonTexture = false;
    ctx->m4ComputeBlitWrittenRanges.clear();
    ctx->m4ComputeBlitReadRanges.clear();
    ctx->m4ComputeBlitOverflow = false;
    ctx->m4ComputeBlitWroteTexture = false;
    ctx->m4ComputeBlitWroteBindlessTex = false;
    ctx->m4ComputeBlitReadTexture = false;
    ctx->m4ComputeDispatchWrittenRanges.clear();
    ctx->m4ComputeDispatchReadRanges.clear();
    ctx->m4ComputeDispatchOpaque = false;
    ctx->m4ComputeDispatchReadsTex = false;
    ctx->m4ComputeDispatchWroteTexture = false;
    ctx->m4ComputeDispatchWroteBindlessTex = false;
    ctx->m4ComputeDispatchReadTexOpaque = false;
    ctx->m4ComputeDispatchWriteTexOpaque = false;
    for (uint32_t s = 0u; s < 12u; ++s) {
        ctx->m4ComputeBoundSetReads[s].clear();
        ctx->m4ComputeBoundSetWrites[s].clear();
        ctx->m4ComputeBoundSetOpaque[s] = false;
        ctx->m4ComputeBoundSetReadsTex[s] = false;
        ctx->m4ComputeBoundSetReadTexOpaque[s] = false;
        ctx->m4ComputeBoundSetWritesTex[s] = false;
        ctx->m4ComputeBoundSetWriteTexOpaque[s] = false;
        ctx->m4ComputeBoundSetWritesBindlessTex[s] = false;
    }
    ctx->m4ComputeDiscreteOpaque = false;
    ctx->m4ComputeBoundPsoHandle = 0ull;
}
#endif

void EndActiveEncodersLocked(
    DeviceContext *ctx,
    bool replayInPassShadows,
    bool keepReplayComputeEnc4,
    bool deferInPassShadows) {
    bool bg = ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire);
    bool effectiveDefer = deferInPassShadows && ctx->useMetal4Commands && !bg;
    bool hadEncoder = (ctx->renderEnc != nil || ctx->computeEnc != nil || ctx->blitEnc != nil ||
                       ctx->renderEnc4 != nil || ctx->computeEnc4 != nil);
    bool hadRender = (ctx->renderEnc != nil || ctx->renderEnc4 != nil ||
                      ctx->activeRenderWidth != 0u || ctx->boundRenderPso != nil);
    bool hadCompute = (ctx->computeEnc != nil || ctx->computeEnc4 != nil ||
                       ctx->boundComputePso != nil || ctx->boundComputeBufMask != 0u);
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (ctx->renderEnc4) {
            if (ctx->m4RenderEncPendingQueueBarrier) {
                FlushDeferredM4RenderQueueBarrierLocked(
                    ctx, (id<MTL4RenderCommandEncoder>)ctx->renderEnc4, /*needVertex=*/false);
            }
            [(id<MTL4RenderCommandEncoder>)ctx->renderEnc4 endEncoding];
            ctx->renderEnc4 = nil;
            uint32_t rStages = ctx->m4RenderEncHadDraw
                ? (kM4StageVertex | kM4StageFragment)
                : kM4StageFragment;
            ctx->m4ActiveDirtyStages |= rStages;
            ctx->m4QueueDirtyStagesForVertex |= rStages;
            if (ctx->m4RenderEncWroteBuffer ||
                !ctx->activeRenderWriteBuffers[0].empty() ||
                !ctx->activeRenderWriteBuffers[1].empty() ||
                ctx->inPassHasUntrackedStageBinds) {
                ctx->m4DirtyBufferWriteStagesForVertex |= rStages;
            }
            ctx->m4RenderEncHadDraw = false;
            ctx->m4RenderEncWroteBuffer = false;
            ctx->m4RenderEncPendingVertexBarrier = false;
        }
        if (ctx->computeEnc4 != nil &&
            !ctx->inPassShadowBufHandles.empty() &&
            !ctx->inPassShadowFlushing &&
            replayInPassShadows &&
            !effectiveDefer &&
            !bg) {
            FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
        }
        CloseM4ComputeEncoderLocked(ctx);
    }
#endif
    if (ctx->renderEnc) {
        [ctx->renderEnc endEncoding];
        ctx->renderEnc = nil;
    }
    if (hadRender) {
        ctx->boundRenderPso = nil;
        ctx->boundVsReadsTextures = true;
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
        ctx->encDsStateValid = false;
        ctx->encRasterStateValid = false;
        ctx->encBlendColorValid = false;
        ctx->encViewportsValid = false;
        ctx->encScissorsValid = false;
        ctx->m4BoundVsAddrMask = 0u;
        ctx->m4BoundFsAddrMask = 0u;
        ctx->boundRenderReqVertMask = 0u;
        ctx->boundRenderReqFragMask = 0u;
        std::memset(ctx->boundVbLayouts, 0, sizeof(ctx->boundVbLayouts));
        ctx->boundVertexBufMask = 0u;
        ctx->boundFragmentBufMask = 0u;
        ctx->encoderUsedResMask.clear();
        for (int st = 0; st < 2; ++st) {
            ctx->activeRenderWriteBuffers[st].clear();
            ctx->activeRenderDirtyFallbacks[st].clear();
            ctx->activeRenderBindlessDirtyFallbacks[st].clear();
        }
        for (uint32_t slot = 0u; slot < 31u; ++slot) {
            ctx->inPassBoundVbs[slot].valid = 0u;
            ctx->inPassBoundVbs[slot].touchedFull = 0u;
            ctx->inPassBoundVbs[slot].boundShadow = 0u;
        }
        for (int st = 0; st < 2; ++st) {
            for (int s = 0; s < 2; ++s) {
                ctx->inPassBoundSets[st][s].valid = false;
                ctx->inPassBoundSets[st][s].srcBytes = nullptr;
                ctx->inPassBoundSets[st][s].bufEntryCount = 0u;
                ctx->inPassBoundSets[st][s].bufEntriesOverflow = false;
            }
        }
        ctx->inPassHasUntrackedStageBinds = false;
        ctx->inPassSyncedShadowGen = (effectiveDefer && !ctx->inPassShadowBufHandles.empty())
            ? UINT64_MAX
            : ctx->inPassShadowGen;
    }
    if (ctx->computeEnc) {
        [ctx->computeEnc endEncoding];
        ctx->computeEnc = nil;
    }
    if (hadCompute) {
        ctx->boundComputePso = nil;
        ctx->boundComputeReqBufMask = 0u;
        ctx->boundComputeBufMask = 0u;
        ctx->m4BoundCsAddrMask = 0u;
        ctx->encoderUsedResMask.clear();
        ctx->activeComputeWriteBuffers.clear();
        ctx->activeComputeDirtyFallbacks.clear();
        ctx->activeComputeBindlessDirtyFallbacks.clear();
        for (int s = 0; s < 2; ++s) {
            ctx->inPassBoundComputeSets[s].valid = false;
            ctx->inPassBoundComputeSets[s].srcBytes = nullptr;
            ctx->inPassBoundComputeSets[s].bufEntryCount = 0u;
            ctx->inPassBoundComputeSets[s].bufEntriesOverflow = false;
        }
        ctx->inPassComputeHasUntrackedBinds = false;
        ctx->inPassSyncedComputeShadowGen = (effectiveDefer && !ctx->inPassShadowBufHandles.empty())
            ? UINT64_MAX
            : ctx->inPassShadowGen;
    }
    if (ctx->blitEnc) {
        [ctx->blitEnc endEncoding];
        ctx->blitEnc = nil;
    }
    if (!ctx->inPassShadowBufHandles.empty() && !ctx->inPassShadowFlushing && !effectiveDefer) {
        if (!replayInPassShadows || bg) {
            ClearInPassShadowsWithoutReplayLocked(ctx);
        } else {
            struct FlushingGuard {
                bool &flag;
                ~FlushingGuard() { flag = false; }
            } guard{ctx->inPassShadowFlushing};
            ctx->inPassShadowFlushing = true;
            std::vector<uint64_t> handles;
            handles.swap(ctx->inPassShadowBufHandles);
            ctx->inPassShadowTotalBytes = 0ull;
            uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            for (uint64_t h : handles) {
                auto bit = ctx->buffers.find(h);
                if (bit == ctx->buffers.end()) continue;
                std::vector<BufferInPassShadow> shadows;
                shadows.swap(bit->second.inPassShadows);
                for (const auto &sh : shadows) {
                    if (!sh.shadowBuf || sh.end <= sh.start) continue;
                    uint64_t sz = sh.end - sh.start;
                    uint64_t completedSeq = ctx->asyncState
                        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                        : 0ull;
                    if (completedSeq < bit->second.lastGpuMutateSeq) {
                        completedSeq = RefreshCompletedCmdSeqLocked(ctx);
                    }
                    uint64_t completedM4Tick = ctx->useMetal4Commands ? Metal4CompletedTickLocked(ctx) : 0ull;
                    bool dstMayAliasTex = DoesRangeOverlapTextureAliasLocked(bit->second, sh.start, sz);
                    bool dstHasPendingGpuWrite =
                        DoesBufferRangeHavePendingGpuWriteLocked(
                            ctx, bit->second, sh.start, sz, completedSeq, completedM4Tick) ||
                        dstMayAliasTex ||
                        DoesRangeOverlapNonAliasSourceBufTexLocked(ctx, bit->second, sh.start, sz);
                    EncodeCopyBufferLocked(
                        ctx,
                        /*preload=*/false,
                        sh.shadowBuf,
                        sh.shadowOff,
                        bit->second.buffer,
                        sh.start,
                        sz,
                        /*dstMayAliasTexture=*/dstMayAliasTex,
                        /*srcIsImmutableStaging=*/true,
                        /*dstNoQueueHazard=*/false,
                        /*dstPureWarQueueHazard=*/!dstHasPendingGpuWrite);
                    TouchBufferInActiveCmdLocked(
                        ctx,
                        bit->second,
                        nextSeq,
                        sh.start,
                        sz,
                        /*isWrite=*/true,
                        /*forceAllDirty=*/false);
                }
            }
#if RBX_HAS_METAL4_SDK
            if (@available(iOS 26.0, macOS 26.0, *)) {
                if (!keepReplayComputeEnc4 && ctx->computeEnc4) {
                    CloseM4ComputeEncoderLocked(ctx);
                }
            }
#endif
            if (ctx->blitEnc) {
                [ctx->blitEnc endEncoding];
                ctx->blitEnc = nil;
            }
        }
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
    uint64_t doneM4 = Metal4CompletedTickLocked(ctx);
    bool m4Idle = IsMetal4QueueIdleLocked(ctx);
    uint64_t completedPreload = ctx->completedPreloadTag;
    if (ctx->asyncState) {
        completedPreload = std::max(
            completedPreload,
            ctx->asyncState->completedPreloadTag.load(std::memory_order_acquire));
    }

    while (!ctx->argRingRetired.empty()) {
        const auto &front = ctx->argRingRetired.front();
        if (!forceAll &&
            (front.retireSeq > completedSeq || (!m4Idle && front.retireM4Tick > doneM4))) {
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
             (!m4Idle && front.retireM4Tick > doneM4) ||
             (front.preloadTag != 0ull && front.preloadTag > completedPreload))) {
            break;
        }
        id<MTLBuffer> b = front.buffer;
        uint64_t chunkBytes = front.sizeBytes;
        ctx->uploadRingRetired.pop_front();
        ctx->uploadRingRetiredBytes = (ctx->uploadRingRetiredBytes > chunkBytes)
            ? (ctx->uploadRingRetiredBytes - chunkBytes)
            : 0ull;
        if (!b) continue;
        uint64_t len = static_cast<uint64_t>([b length]);
        if (!forceAll && len <= kUploadRingChunkBytes && ctx->uploadRingFree.size() < kMaxUploadRingPoolChunks) {
            ctx->uploadRingFree.push_back(b);
        } else {
            UntrackResidencyResourceLocked(ctx, b, len);
        }
    }

    while (!ctx->privateScratchRingRetired.empty()) {
        const auto &front = ctx->privateScratchRingRetired.front();
        if (!forceAll &&
            (front.retireSeq > completedSeq ||
             (!m4Idle && front.retireM4Tick > doneM4) ||
             (front.preloadTag != 0ull && front.preloadTag > completedPreload))) {
            break;
        }
        id<MTLBuffer> b = front.buffer;
        uint64_t chunkBytes = front.sizeBytes;
        ctx->privateScratchRingRetired.pop_front();
        ctx->privateScratchRingRetiredBytes = (ctx->privateScratchRingRetiredBytes > chunkBytes)
            ? (ctx->privateScratchRingRetiredBytes - chunkBytes)
            : 0ull;
        if (!b) continue;
        uint64_t len = static_cast<uint64_t>([b length]);
        if (!forceAll && len <= kPrivateScratchRingChunkBytes &&
            ctx->privateScratchRingFree.size() < kMaxPrivateScratchRingPoolChunks) {
            ctx->privateScratchRingFree.push_back(b);
        } else {
            UntrackResidencyResourceLocked(ctx, b, len);
        }
    }
}

void MaybePaceRingRetiredMemoryLocked(DeviceContext *ctx) {
    constexpr uint64_t kRingFlushBytes = 48ull * 1024ull * 1024ull;
    constexpr uint64_t kRingHardCapBytes = 96ull * 1024ull * 1024ull;
    if (!ctx || (ctx->uploadRingRetiredBytes + ctx->privateScratchRingRetiredBytes) < kRingFlushBytes) {
        return;
    }
    if (HasActiveRenderEncLocked(ctx) ||
        ctx->inPassShadowFlushing ||
        ctx->m4FlushingBcCopies ||
        (ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire))) {
        return;
    }
    ReclaimCompletedRingChunksLocked(ctx, false);
    uint64_t retired = ctx->uploadRingRetiredBytes + ctx->privateScratchRingRetiredBytes;
    if (retired < kRingFlushBytes) {
        return;
    }
    if (HasActiveCmdLocked(ctx)) {
        CommitActiveCommandBufferLocked(ctx, false);
    } else if (HasPendingPreloadLocked(ctx)) {
        FlushPendingPreloadLocked(ctx, false);
    }
    ReclaimCompletedRingChunksLocked(ctx, false);
    retired = ctx->uploadRingRetiredBytes + ctx->privateScratchRingRetiredBytes;
    if (retired < kRingHardCapBytes) {
        return;
    }
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (ctx->useMetal4Commands && ctx->timelineEvent4) {
            uint64_t oldestTick = UINT64_MAX;
            if (!ctx->uploadRingRetired.empty() && ctx->uploadRingRetired.front().retireM4Tick > 0ull) {
                oldestTick = std::min(oldestTick, ctx->uploadRingRetired.front().retireM4Tick);
            }
            if (!ctx->privateScratchRingRetired.empty() && ctx->privateScratchRingRetired.front().retireM4Tick > 0ull) {
                oldestTick = std::min(oldestTick, ctx->privateScratchRingRetired.front().retireM4Tick);
            }
            if (oldestTick != UINT64_MAX) {
                oldestTick = std::min(oldestTick, ctx->m4TimelineSeq.load(std::memory_order_acquire));
                if (oldestTick > 0ull && Metal4CompletedTickLocked(ctx) < oldestTick) {
                    id<MTLSharedEvent> ev4 = (id<MTLSharedEvent>)ctx->timelineEvent4;
                    [ev4 waitUntilSignaledValue:oldestTick timeoutMS:50];
                    uint64_t obs = [ev4 signaledValue];
                    if (ctx->asyncState && obs > 0ull) {
                        uint64_t prev = ctx->asyncState->m4CompletedTick.load(std::memory_order_relaxed);
                        while (obs > prev &&
                               !ctx->asyncState->m4CompletedTick.compare_exchange_weak(
                                   prev, obs, std::memory_order_release)) {
                        }
                    }
                }
            }
        }
    }
#endif
    if (!ctx->useMetal4Commands && ctx->lastSubmittedCmd != nil) {
        [ctx->lastSubmittedCmd waitUntilCompleted];
        if (ctx->lastSubmittedCmdSeq > 0ull) {
            AdvanceCompletedSeq(ctx->asyncState, ctx->lastSubmittedCmdSeq);
        }
    }
    ReclaimCompletedRingChunksLocked(ctx, false);
    CommitResidencyIfNeededLocked(ctx, false);
}

void NoteRingChunksCommittedLocked(DeviceContext *ctx, uint64_t cmdSeq, uint64_t m4Tick) {
    if (!ctx || (cmdSeq == 0ull && m4Tick == 0ull)) return;
    if (ctx->argRingActive && ctx->argRingActiveDirty) {
        if (cmdSeq > ctx->argRingActiveLastSeq) ctx->argRingActiveLastSeq = cmdSeq;
        if (m4Tick > ctx->argRingActiveLastM4Tick) ctx->argRingActiveLastM4Tick = m4Tick;
        ctx->argRingActiveDirty = false;
    }
    if (ctx->uploadRingActive && ctx->uploadRingActiveDirty) {
        if (cmdSeq > ctx->uploadRingActiveLastSeq) ctx->uploadRingActiveLastSeq = cmdSeq;
        if (m4Tick > ctx->uploadRingActiveLastM4Tick) ctx->uploadRingActiveLastM4Tick = m4Tick;
        ctx->uploadRingActiveDirty = false;
    }
    if (ctx->privateScratchRingActive && ctx->privateScratchRingActiveDirty) {
        if (cmdSeq > ctx->privateScratchRingActiveLastSeq) ctx->privateScratchRingActiveLastSeq = cmdSeq;
        if (m4Tick > ctx->privateScratchRingActiveLastM4Tick) ctx->privateScratchRingActiveLastM4Tick = m4Tick;
        ctx->privateScratchRingActiveDirty = false;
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
    const bool purgeReleasedEmpty =
        includeActive && keepFreeCount == 0u &&
        !ctx->residencySet && !ctx->recentResidencySet && !ctx->transientResidencySet;
    auto markRingBufferEmpty = [&](id<MTLBuffer> buf) {
        if (purgeReleasedEmpty && buf && buf.heap == nil && buf.storageMode != MTLStorageModeMemoryless) {
            [buf setPurgeableState:MTLPurgeableStateEmpty];
        }
    };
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
            ctx->argRingActiveLastM4Tick = 0;
            ctx->argRingActiveDirty = false;
            if (len <= kArgRingChunkBytes && ctx->argRingFree.size() < keepFreeCount) {
                ctx->argRingFree.push_back(b);
            } else {
                UntrackResidencyResourceLocked(ctx, b, len);
                markRingBufferEmpty(b);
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
            ctx->uploadRingActiveLastM4Tick = 0;
            ctx->uploadRingActivePreloadTag = 0;
            ctx->uploadRingActiveDirty = false;
            if (len <= kUploadRingChunkBytes && ctx->uploadRingFree.size() < keepFreeCount) {
                ctx->uploadRingFree.push_back(b);
            } else {
                UntrackResidencyResourceLocked(ctx, b, len);
                markRingBufferEmpty(b);
                reclaimed += len;
            }
        }
        if (ctx->privateScratchRingActive) {
            id<MTLBuffer> b = ctx->privateScratchRingActive;
            uint64_t len = ctx->privateScratchRingActiveLen;
            ctx->privateScratchRingActive = nil;
            ctx->privateScratchRingActiveLen = 0;
            ctx->privateScratchRingOffset = 0;
            ctx->privateScratchRingActiveLastSeq = 0;
            ctx->privateScratchRingActiveLastM4Tick = 0;
            ctx->privateScratchRingActivePreloadTag = 0;
            ctx->privateScratchRingActiveDirty = false;
            if (len <= kPrivateScratchRingChunkBytes && ctx->privateScratchRingFree.size() < keepFreeCount) {
                ctx->privateScratchRingFree.push_back(b);
            } else {
                UntrackResidencyResourceLocked(ctx, b, len);
                markRingBufferEmpty(b);
                reclaimed += len;
            }
        }
    }

    while (ctx->argRingFree.size() > keepFreeCount) {
        id<MTLBuffer> b = ctx->argRingFree.back();
        ctx->argRingFree.pop_back();
        if (b) {
            uint64_t len = static_cast<uint64_t>([b length]);
            UntrackResidencyResourceLocked(ctx, b, len);
            markRingBufferEmpty(b);
            reclaimed += len;
        }
    }
    while (ctx->uploadRingFree.size() > keepFreeCount) {
        id<MTLBuffer> b = ctx->uploadRingFree.back();
        ctx->uploadRingFree.pop_back();
        if (b) {
            uint64_t len = static_cast<uint64_t>([b length]);
            UntrackResidencyResourceLocked(ctx, b, len);
            markRingBufferEmpty(b);
            reclaimed += len;
        }
    }
    while (ctx->privateScratchRingFree.size() > keepFreeCount) {
        id<MTLBuffer> b = ctx->privateScratchRingFree.back();
        ctx->privateScratchRingFree.pop_back();
        if (b) {
            uint64_t len = static_cast<uint64_t>([b length]);
            UntrackResidencyResourceLocked(ctx, b, len);
            markRingBufferEmpty(b);
            reclaimed += len;
        }
    }

    // Ring buffers remain tracked by the committed MTLResidencySet until retired; never
    // call setPurgeableState:Volatile/Empty on residency-tracked resources.
    (void)markRemainingVolatile;
    if (ctx->argRingFree.empty()) ctx->argRingFreeVolatile = false;
    if (ctx->uploadRingFree.empty()) ctx->uploadRingFreeVolatile = false;
    if (ctx->privateScratchRingFree.empty()) ctx->privateScratchRingFreeVolatile = false;

    if (outReclaimedBytes) {
        *outReclaimedBytes += reclaimed;
    }
}

bool AllocateArgSpaceLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t alignBytes,
    id<MTLBuffer> __unsafe_unretained *outBuf,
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
        uint64_t retireM4 = ctx->argRingActiveDirty
            ? std::max(NextRetireM4TickLocked(ctx),
                       ctx->m4TimelineSeq.load(std::memory_order_acquire) + 1ull)
            : ctx->argRingActiveLastM4Tick;
        ctx->argRingRetired.push_back(RingRetiredChunk{ctx->argRingActive, retireSeq, 0ull, retireM4, ctx->argRingActiveLen});
        ctx->argRingActive = nil;
        ctx->argRingActiveLen = 0;
        ctx->argRingActivePtr = nullptr;
        ctx->argRingActiveGpuAddr = 0;
        ctx->argRingOffset = 0;
        ctx->argRingActiveLastSeq = 0;
        ctx->argRingActiveLastM4Tick = 0;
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
    ctx->argRingActiveLastM4Tick = 0;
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
    id<MTLBuffer> __unsafe_unretained *outBuf,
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
        if (HasPendingPreloadLocked(ctx)) {
            ctx->uploadRingActivePreloadTag = std::max(ctx->uploadRingActivePreloadTag, ctx->pendingPreloadTag);
        }
        return true;
    }

    if (ctx->uploadRingActive) {
        uint64_t retireSeq = ctx->uploadRingActiveDirty
            ? (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1ull)
            : ctx->uploadRingActiveLastSeq;
        uint64_t retireM4 = ctx->uploadRingActiveDirty
            ? std::max(NextRetireM4TickLocked(ctx),
                       ctx->m4TimelineSeq.load(std::memory_order_acquire) + 1ull)
            : ctx->uploadRingActiveLastM4Tick;
        ctx->uploadRingRetired.push_back(RingRetiredChunk{
            ctx->uploadRingActive,
            retireSeq,
            ctx->uploadRingActivePreloadTag,
            retireM4,
            ctx->uploadRingActiveLen,
        });
        ctx->uploadRingRetiredBytes += ctx->uploadRingActiveLen;
        ctx->uploadRingActive = nil;
        ctx->uploadRingActiveLen = 0;
        ctx->uploadRingActivePtr = nullptr;
        ctx->uploadRingActiveGpuAddr = 0;
        ctx->uploadRingOffset = 0;
        ctx->uploadRingActiveLastSeq = 0;
        ctx->uploadRingActiveLastM4Tick = 0;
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
    ctx->uploadRingActiveLastM4Tick = 0;
    ctx->uploadRingActivePreloadTag = HasPendingPreloadLocked(ctx) ? ctx->pendingPreloadTag : 0ull;
    ctx->uploadRingActiveDirty = true;

    *outBuf = ctx->uploadRingActive;
    *outOffset = alignedOff;
    ctx->uploadRingOffset = alignedOff + sizeBytes;
    return true;
}

bool AllocatePrivateScratchSpaceLocked(
    DeviceContext *ctx,
    uint64_t sizeBytes,
    uint64_t alignBytes,
    id<MTLBuffer> __unsafe_unretained *outBuf,
    uint64_t *outOffset) {
    if (!ctx || !ctx->asyncState || !outBuf || !outOffset || sizeBytes == 0u) return false;
    uint64_t align = std::max<uint64_t>(alignBytes, 256ull);
    uint64_t alignedOff = (ctx->privateScratchRingOffset + align - 1ull) & ~(align - 1ull);
    // Persistent StorageModePrivate ring for GPU BCn transcode outputs and intermediate texture/buffer
    // copies — tracked once in residencySet (eliminates per-upload MTLBuffer alloc + [tset commit] IOKit).
    if (ctx->privateScratchRingActive && alignedOff + sizeBytes <= ctx->privateScratchRingActiveLen) {
        *outBuf = ctx->privateScratchRingActive;
        *outOffset = alignedOff;
        ctx->privateScratchRingOffset = alignedOff + sizeBytes;
        ctx->privateScratchRingActiveDirty = true;
        if (HasPendingPreloadLocked(ctx)) {
            ctx->privateScratchRingActivePreloadTag = std::max(ctx->privateScratchRingActivePreloadTag, ctx->pendingPreloadTag);
        }
        return true;
    }

    if (ctx->privateScratchRingActive) {
        uint64_t retireSeq = ctx->privateScratchRingActiveDirty
            ? (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1ull)
            : ctx->privateScratchRingActiveLastSeq;
        uint64_t retireM4 = ctx->privateScratchRingActiveDirty
            ? std::max(NextRetireM4TickLocked(ctx),
                       ctx->m4TimelineSeq.load(std::memory_order_acquire) + 1ull)
            : ctx->privateScratchRingActiveLastM4Tick;
        ctx->privateScratchRingRetired.push_back(RingRetiredChunk{
            ctx->privateScratchRingActive,
            retireSeq,
            ctx->privateScratchRingActivePreloadTag,
            retireM4,
            ctx->privateScratchRingActiveLen,
        });
        ctx->privateScratchRingRetiredBytes += ctx->privateScratchRingActiveLen;
        ctx->privateScratchRingActive = nil;
        ctx->privateScratchRingActiveLen = 0;
        ctx->privateScratchRingOffset = 0;
        ctx->privateScratchRingActiveLastSeq = 0;
        ctx->privateScratchRingActiveLastM4Tick = 0;
        ctx->privateScratchRingActivePreloadTag = 0;
        ctx->privateScratchRingActiveDirty = false;
    }
    alignedOff = 0u;
    ReclaimCompletedRingChunksLocked(ctx, false);

    id<MTLBuffer> chosen = nil;
    while (!ctx->privateScratchRingFree.empty()) {
        size_t foundIdx = SIZE_MAX;
        for (size_t i = 0; i < ctx->privateScratchRingFree.size(); ++i) {
            if (static_cast<uint64_t>([ctx->privateScratchRingFree[i] length]) >= sizeBytes) {
                foundIdx = i;
                break;
            }
        }
        if (foundIdx == SIZE_MAX) break;
        id<MTLBuffer> cand = ctx->privateScratchRingFree[foundIdx];
        ctx->privateScratchRingFree.erase(ctx->privateScratchRingFree.begin() + static_cast<ptrdiff_t>(foundIdx));
        if (!ctx->privateScratchRingFreeVolatile ||
            [cand setPurgeableState:MTLPurgeableStateNonVolatile] != MTLPurgeableStateEmpty) {
            chosen = cand;
            break;
        }
        UntrackResidencyResourceLocked(ctx, cand, static_cast<uint64_t>([cand length]));
    }
    if (ctx->privateScratchRingFree.empty()) {
        ctx->privateScratchRingFreeVolatile = false;
    }
    if (!chosen) {
        uint64_t chunkLen = std::max<uint64_t>(kPrivateScratchRingChunkBytes, sizeBytes);
        chosen = [ctx->device newBufferWithLength:static_cast<NSUInteger>(chunkLen)
                                         options:MTLResourceStorageModePrivate];
        if (!chosen) return false;
        TrackResidencyResourceLocked(ctx, chosen);
    }
    ctx->privateScratchRingActive = chosen;
    ctx->privateScratchRingActiveLen = static_cast<uint64_t>([chosen length]);
    ctx->privateScratchRingActiveLastSeq = 0;
    ctx->privateScratchRingActiveLastM4Tick = 0;
    ctx->privateScratchRingActivePreloadTag = HasPendingPreloadLocked(ctx) ? ctx->pendingPreloadTag : 0ull;
    ctx->privateScratchRingActiveDirty = true;

    *outBuf = ctx->privateScratchRingActive;
    *outOffset = alignedOff;
    ctx->privateScratchRingOffset = alignedOff + sizeBytes;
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
    bool hasPending = HasActiveCmdLocked(ctx) || HasPendingPreloadLocked(ctx);
    uint64_t retireSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + (hasPending ? 1ull : 0ull);
    uint64_t doneM4 = Metal4CompletedTickLocked(ctx);
    uint64_t retireM4 = NextRetireM4TickLocked(ctx);
    bool waitSeq = (retireSeq > 0ull && completed < retireSeq);
    bool waitM4 = (retireM4 > 0ull && doneM4 < retireM4);
    if (!waitSeq && !waitM4) {
        return;
    }
    if (ctx->deferredObjectRetirements.size() >= 8192u) {
        DrainDeferredRetirementsLocked(ctx, false);
    }
    ctx->deferredObjectRetirements.push_back(DeferredObjectRetirement{object, retireSeq, retireM4});
}

void DrainDeferredRetirementsLocked(DeviceContext *ctx, bool forceAll) {
    if (!ctx) return;
    uint64_t completed = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
    uint64_t doneM4 = Metal4CompletedTickLocked(ctx);
    bool m4Idle = IsMetal4QueueIdleLocked(ctx);
    bool drainedAnyObj = false;
    while (!ctx->deferredObjectRetirements.empty()) {
        const auto &front = ctx->deferredObjectRetirements.front();
        if (!forceAll && (front.retireSeq > completed || (!m4Idle && front.retireM4Tick > doneM4))) {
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
        if (!forceAll && (front.retireSeq > completed || (!m4Idle && front.retireM4Tick > doneM4))) {
            break;
        }
        if (front.slot < ctx->visibilitySlotInUse.size()) {
            ctx->visibilitySlotInUse[front.slot] = 0u;
        }
        ctx->deferredVisibilitySlotReleases.pop_front();
    }
    if (forceAll) {
        for (const auto &entry : ctx->tboFallbackPool) {
            if (entry.buffer) {
                if (entry.isVolatile) {
                    [entry.buffer setPurgeableState:MTLPurgeableStateNonVolatile];
                }
                UntrackResidencyResourceLocked(ctx, entry.buffer, entry.sizeBytes);
            }
        }
        ctx->tboFallbackPool.clear();
        ctx->tboFallbackPoolBytes = 0ull;
    } else {
        if (ctx->tboFallbackPool.size() > kMaxTboFallbackPoolBuffers ||
            ctx->tboFallbackPoolBytes > kMaxTboFallbackPoolBytes) {
            size_t idx = 0;
            while (idx < ctx->tboFallbackPool.size() &&
                   (ctx->tboFallbackPool.size() > (kMaxTboFallbackPoolBuffers / 2u) ||
                    ctx->tboFallbackPoolBytes > (kMaxTboFallbackPoolBytes / 2u))) {
                if (ctx->tboFallbackPool[idx].retireSeq <= completed &&
                    (m4Idle || ctx->tboFallbackPool[idx].retireM4Tick <= doneM4)) {
                    uint64_t sb = ctx->tboFallbackPool[idx].sizeBytes;
                    if (ctx->tboFallbackPool[idx].buffer) {
                        if (ctx->tboFallbackPool[idx].isVolatile) {
                            [ctx->tboFallbackPool[idx].buffer setPurgeableState:MTLPurgeableStateNonVolatile];
                        }
                        UntrackResidencyResourceLocked(ctx, ctx->tboFallbackPool[idx].buffer, sb);
                    }
                    ctx->tboFallbackPoolBytes -= std::min(ctx->tboFallbackPoolBytes, sb);
                    ctx->tboFallbackPool.erase(ctx->tboFallbackPool.begin() + static_cast<ptrdiff_t>(idx));
                } else {
                    ++idx;
                }
            }
        }
        // Pooled TBO fallback buffers remain tracked by the committed MTLResidencySet;
        // never call setPurgeableState:Volatile on residency-tracked resources.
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
        rbx_metal::ClearActiveCmdTexturesLocked(ctx);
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

#if RBX_HAS_METAL4_SDK
static inline MTLStages ToMTLStages(uint32_t mask) API_AVAILABLE(ios(26.0), macos(26.0)) {
    MTLStages s = 0;
    if (mask & kM4StageVertex)   s |= MTLStageVertex;
    if (mask & kM4StageFragment) s |= MTLStageFragment;
    if (mask & kM4StageDispatch) s |= MTLStageDispatch;
    if (mask & kM4StageBlit)     s |= MTLStageBlit;
    return s;
}

static void AttachMetal4TickListener(
    id<MTLSharedEvent> ev,
    MTLSharedEventListener *listener,
    uint64_t targetTick,
    std::shared_ptr<AsyncDeviceState> state) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!ev || !listener || !state) return;
    [ev notifyListener:listener atValue:targetTick block:^(id<MTLSharedEvent>, uint64_t val) {
        uint64_t prev = state->m4CompletedTick.load(std::memory_order_relaxed);
        while (val > prev &&
               !state->m4CompletedTick.compare_exchange_weak(prev, val, std::memory_order_release)) {
        }
        std::lock_guard<std::mutex> lk(state->m4TickMutex);
        state->m4TickCv.notify_all();
    }];
}

static void AttachMetal4CommitFeedback(
    MTL4CommitOptions *opts,
    std::shared_ptr<AsyncDeviceState> state,
    dispatch_semaphore_t frameSem,
    bool semOwnedByHandler,
    uint64_t m4Tick,
    uint64_t cmdSeq,
    uint64_t signalVal,
    uint64_t preloadTag,
    const char *origin,
    bool isPresent = false,
    id presentTsHeap = nil,
    bool presentTsHasStart = false,
    uint64_t presentTsFreq = 0ull,
    std::shared_ptr<std::atomic<bool>> presentTsBusy = {},
    uint64_t presentConfigKey = 0ull) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!opts) {
        if (presentTsBusy) presentTsBusy->store(false, std::memory_order_release);
        return;
    }
    if (state) {
        state->inFlightHandlers.fetch_add(1u, std::memory_order_acq_rel);
    }
    [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        if (semOwnedByHandler && frameSem) {
            dispatch_semaphore_signal(frameSem);
        }
        if (fb && fb.error && state) {
            uint32_t errIdx = state->gpuErrorCount.fetch_add(1u, std::memory_order_relaxed);
            NSError *err = fb.error;
            long errCode = static_cast<long>(err ? err.code : -1);
            if (errCode == 1L) {
                state->m4TimeoutCount.fetch_add(1u, std::memory_order_relaxed);
                state->m4FallbackRequested.store(true, std::memory_order_release);
            } else if (errIdx + 1u >= 2u) {
                state->m4FallbackRequested.store(true, std::memory_order_release);
            }
            if (errIdx < 16u) {
                NSLog(@"[RewindBoxMetalRHI] %s Metal4 commit error #%u (tick=%llu seq=%llu domain=%@ code=%ld): %@ userInfo=%@",
                      origin ? origin : "m4",
                      errIdx + 1u,
                      static_cast<unsigned long long>(m4Tick),
                      static_cast<unsigned long long>(cmdSeq),
                      err ? err.domain : @"unknown",
                      errCode,
                      err ? err.localizedDescription : @"unknown",
                      err ? err.userInfo : @{});
            }
        }
        if (state) {
            if (fb && !fb.error) {
                if (!isPresent) {
                    const CFTimeInterval s = fb.GPUStartTime;
                    const CFTimeInterval e = fb.GPUEndTime;
                    if (e > s && s > 0.0) {
                        const double dt = e - s;
                        if (dt > 1e-5 && dt < 0.5) {
                            state->frameGpuAccumNs.fetch_add(static_cast<uint64_t>(dt * 1.0e9),
                                                             std::memory_order_relaxed);
                        }
                    }
                } else {
                    uint64_t cbNs = 0ull;
                    double presMs = -1.0;
                    if (presentTsHeap && presentTsFreq > 0ull) {
                        NSData *tsData = [(id<MTL4CounterHeap>)presentTsHeap
                            resolveCounterRange:NSMakeRange(0, 3)];
                        if (tsData && tsData.length >= 3u * sizeof(MTL4TimestampHeapEntry)) {
                            const auto *entries =
                                reinterpret_cast<const MTL4TimestampHeapEntry *>(tsData.bytes);
                            const uint64_t t0 = entries[0].timestamp;
                            const uint64_t t1 = entries[1].timestamp;
                            const uint64_t t2 = entries[2].timestamp;
                            const double ticksToNs = 1.0e9 / static_cast<double>(presentTsFreq);
                            if (t1 != 0ull && t2 > t1) {
                                const double pMs = static_cast<double>(t2 - t1) * ticksToNs * 1e-6;
                                if (pMs > 0.01 && pMs < 200.0) {
                                    presMs = pMs;
                                }
                            }
                            if (presentTsHasStart && t0 != 0ull && t2 > t0) {
                                const double totCbNs = static_cast<double>(t2 - t0) * ticksToNs;
                                if (totCbNs > 1.0e4 && totCbNs < 5.0e8) {
                                    cbNs = static_cast<uint64_t>(totCbNs);
                                }
                            }
                        }
                    }
                    const uint64_t prevAccumNs =
                        state->frameGpuAccumNs.exchange(0ull, std::memory_order_relaxed);
                    if (cbNs > 0ull || prevAccumNs > 0ull) {
                        const double totalMs = static_cast<double>(prevAccumNs + cbNs) * 1e-6;
                        if (totalMs > 0.01 && totalMs < 200.0) {
                            const double prev = state->lastFrameGpuMs.load(std::memory_order_relaxed);
                            const double next = (prev > 0.01) ? (prev * 0.75 + totalMs * 0.25) : totalMs;
                            state->lastFrameGpuMs.store(next, std::memory_order_relaxed);
                        }
                    }
                    if (presMs > 0.01) {
                        const double prevP = state->lastPresentPassMs.load(std::memory_order_relaxed);
                        const double nextP = (prevP > 0.01) ? (prevP * 0.75 + presMs * 0.25) : presMs;
                        state->lastPresentPassMs.store(nextP, std::memory_order_relaxed);
                        state->lastPresentConfigKey.store(presentConfigKey, std::memory_order_relaxed);
                    }
                    state->lastGpuTimingUpdateNs.store(NowSteadyNs(), std::memory_order_relaxed);
                }
            }
            if (presentTsBusy) {
                presentTsBusy->store(false, std::memory_order_release);
            }
            if (m4Tick > 0ull) {
                uint64_t prev = state->m4CompletedTick.load(std::memory_order_relaxed);
                while (m4Tick > prev &&
                       !state->m4CompletedTick.compare_exchange_weak(prev, m4Tick, std::memory_order_release)) {
                }
                {
                    std::lock_guard<std::mutex> tlk(state->m4TickMutex);
                    state->m4TickCv.notify_all();
                }
            }
            if (cmdSeq > 0ull) AdvanceCompletedSeq(state, cmdSeq);
            if (signalVal > 0ull) AdvanceCompletedSync(state, signalVal);
            if (preloadTag > 0ull) AdvanceCompletedPreloadTag(state, preloadTag);
            if (state->inFlightHandlers.fetch_sub(1u, std::memory_order_acq_rel) == 1u) {
                std::lock_guard<std::mutex> hlk(state->handlersMutex);
                state->handlersCv.notify_all();
            }
        } else if (presentTsBusy) {
            presentTsBusy->store(false, std::memory_order_release);
        }
    }];
}
#endif

uint64_t Metal4CompletedTickLocked(const DeviceContext *ctx) {
    if (!ctx) return 0ull;
    uint64_t done = ctx->asyncState
        ? ctx->asyncState->m4CompletedTick.load(std::memory_order_acquire)
        : 0ull;
#if RBX_HAS_METAL4_SDK
    if (ctx->timelineEvent4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            uint64_t evVal = [(id<MTLSharedEvent>)ctx->timelineEvent4 signaledValue];
            if (evVal > done) done = evVal;
        }
    }
#endif
    return done;
}

uint64_t RefreshCompletedCmdSeqLocked(DeviceContext *ctx) {
    if (!ctx || !ctx->asyncState) return 0ull;
    uint64_t completed = ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire);
    if (ctx->useMetal4Commands && !ctx->m4PendingSeqTicks.empty()) {
        uint64_t doneM4 = Metal4CompletedTickLocked(ctx);
        uint64_t advanced = completed;
        while (!ctx->m4PendingSeqTicks.empty() && ctx->m4PendingSeqTicks.front().second <= doneM4) {
            advanced = std::max(advanced, ctx->m4PendingSeqTicks.front().first);
            ctx->m4PendingSeqTicks.pop_front();
        }
        if (advanced > completed) {
            AdvanceCompletedSeq(ctx->asyncState, advanced);
            completed = advanced;
        }
    }
    return completed;
}

uint64_t NextRetireM4TickLocked(const DeviceContext *ctx) {
    if (!ctx || !ctx->useMetal4Commands) return 0ull;
    uint64_t cur = ctx->m4TimelineSeq.load(std::memory_order_acquire);
    uint64_t pendingCbs = (ctx->activeCmd4 != nil ? 1ull : 0ull) +
                          (ctx->pendingPreloadCmd4 != nil ? 1ull : 0ull);
    return cur + pendingCbs;
}

bool IsMetal4QueueIdleLocked(const DeviceContext *ctx) {
    if (!ctx || !ctx->useMetal4Commands) return true;
    if (ctx->activeCmd4 != nil || ctx->pendingPreloadCmd4 != nil) return false;
    return Metal4CompletedTickLocked(ctx) >= ctx->m4TimelineSeq.load(std::memory_order_acquire);
}

bool IsResourcePreloadActiveLocked(const DeviceContext *ctx, uint64_t lastPreloadTag) {
    if (!ctx || lastPreloadTag == 0ull) return false;
    if (HasPendingPreloadLocked(ctx) && lastPreloadTag == ctx->pendingPreloadTag) {
        return true;
    }
    uint64_t completedPreload = ctx->completedPreloadTag;
    if (ctx->asyncState) {
        completedPreload = std::max(
            completedPreload,
            ctx->asyncState->completedPreloadTag.load(std::memory_order_acquire));
    }
    if (lastPreloadTag <= completedPreload) {
        return false;
    }
    return HasLastPreloadInFlightLocked(ctx);
}

bool HasLastPreloadInFlightLocked(const DeviceContext *ctx) {
    if (!ctx) return false;
    if (ctx->lastPreloadCmd != nil && ctx->lastPreloadCmd.status < MTLCommandBufferStatusCompleted) {
        return true;
    }
    if (ctx->lastPreloadM4Tick > 0ull && Metal4CompletedTickLocked(ctx) < ctx->lastPreloadM4Tick) {
        return true;
    }
    return false;
}

bool HasLastSubmittedInFlightLocked(const DeviceContext *ctx) {
    if (!ctx) return false;
    if (ctx->lastSubmittedCmd != nil) return true;
    if (ctx->lastSubmittedM4Tick > 0ull && Metal4CompletedTickLocked(ctx) < ctx->lastSubmittedM4Tick) {
        return true;
    }
    return false;
}

void Metal4WaitTickUnlocked(std::unique_lock<std::mutex> &lk, DeviceContext *ctx, uint64_t targetTick) {
    if (!ctx || targetTick == 0ull) return;
    if (Metal4CompletedTickLocked(ctx) >= targetTick) return;
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        id<MTLSharedEvent> ev = (id<MTLSharedEvent>)ctx->timelineEvent4;
        MTLSharedEventListener *listener = (MTLSharedEventListener *)ctx->eventListener4;
        std::shared_ptr<AsyncDeviceState> state = ctx->asyncState;
        if (!ev) return;
        lk.unlock();
        auto isDone = [&]() -> bool {
            if ([ev signaledValue] >= targetTick) return true;
            if (state && (state->m4CompletedTick.load(std::memory_order_acquire) >= targetTick ||
                          state->destroyed.load(std::memory_order_acquire))) {
                return true;
            }
            return false;
        };
        if (!isDone()) {
            if (state) {
                if (listener) {
                    AttachMetal4TickListener(ev, listener, targetTick, state);
                }
                auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
                std::unique_lock<std::mutex> wlk(state->m4TickMutex);
                state->m4TickCv.wait_until(wlk, deadline, isDone);
            } else {
                [ev waitUntilSignaledValue:targetTick timeoutMS:5000];
            }
        }
        uint64_t obs = [ev signaledValue];
        if (state && obs > 0ull) {
            uint64_t prev = state->m4CompletedTick.load(std::memory_order_relaxed);
            while (obs > prev &&
                   !state->m4CompletedTick.compare_exchange_weak(prev, obs, std::memory_order_release)) {
            }
        }
        lk.lock();
        if (Metal4CompletedTickLocked(ctx) >= ctx->m4TimelineSeq.load(std::memory_order_acquire)) {
            ctx->m4CommittedDirtyStages = 0u;
            ctx->m4QueueDirtyStages = 0u;
            if (!ctx->activeCmd4) {
                ctx->m4QueueDirtyStagesForVertex = 0u;
                ctx->m4DirtyBufferWriteStagesForVertex = 0u;
            }
        }
    }
#else
    (void)lk;
#endif
}

void Metal4WaitIdleUnlocked(std::unique_lock<std::mutex> &lk, DeviceContext *ctx) {
    if (!ctx || !ctx->useMetal4Commands) return;
    uint64_t target = ctx->m4TimelineSeq.load(std::memory_order_acquire);
    if (target > 0ull) {
        Metal4WaitTickUnlocked(lk, ctx, target);
    }
    // Only advance completed sequences and clear in-flight ticks if the GPU actually reached target.
    if (Metal4CompletedTickLocked(ctx) < target) {
        return;
    }
    uint64_t subSeq = ctx->lastSubmittedCmdSeq;
    uint64_t preTag = ctx->lastPreloadCmdTag;
    if (subSeq > 0ull) {
        AdvanceCompletedSeq(ctx->asyncState, subSeq);
        ctx->lastSubmittedM4Tick = 0ull;
        ctx->lastSubmittedCmdSeq = 0ull;
    }
    if (preTag > 0ull) {
        if (preTag > ctx->completedPreloadTag) ctx->completedPreloadTag = preTag;
        AdvanceCompletedPreloadTag(ctx->asyncState, preTag);
        ctx->lastPreloadM4Tick = 0ull;
        ctx->lastPreloadCmdTag = 0ull;
    }
}

static void ResetMetal4BarrierTrackingLocked(DeviceContext *ctx, bool clearCommitted) {
    if (!ctx) return;
    if (clearCommitted) {
        ctx->m4CommittedDirtyStages = 0u;
        ctx->m4QueueDirtyStages = 0u;
        ctx->m4QueueDirtyStagesForVertex = 0u;
        ctx->m4DirtyBufferWriteStagesForVertex = 0u;
    }
    ctx->m4ActiveDirtyStages = 0u;
    ctx->m4PendingQueueAfterForBlit = 0u;
    ctx->m4PendingQueueAfterForDispatch = 0u;
    ctx->m4ComputeEncDirtyStages = 0u;
    ctx->m4ComputeEncExplicitBarrierAfter = 0u;
    ctx->m4ComputeEncHadDispatch = false;
    ctx->m4ComputeEncHadBlit = false;
    ctx->m4ComputeEncWroteNonTexture = false;
    ctx->m4RenderEncHadDraw = false;
    ctx->m4RenderEncPendingVertexBarrier = false;
    ctx->m4RenderEncPendingQueueBarrier = false;
    ctx->m4PreloadQueueBarrierEmitted = false;
    ctx->m4ActiveCoveredPreloadStages = 0u;
    ctx->m4ActiveCoveredPreloadDispatch = false;
    ctx->m4ActivePreloadBarrierSafe = true;
    ctx->m4DirtyRenderTexKeys.clear();
    ctx->m4DirtyRenderTexOverflow = false;
    ctx->m4PendingPassTexKeys.clear();
    ctx->m4PendingPassTexOverflow = false;
    ctx->m4ActiveWaitTickBeforeCommit = 0ull;
    ctx->m4ComputeBlitWrittenRanges.clear();
    ctx->m4ComputeBlitReadRanges.clear();
    ctx->m4ComputeBlitOverflow = false;
    ctx->m4ComputeBlitWroteTexture = false;
    ctx->m4ComputeBlitReadTexture = false;
    ctx->m4PreloadBlitWrittenRanges.clear();
    ctx->m4PreloadBlitReadRanges.clear();
    ctx->m4PreloadBlitOverflow = false;
    ctx->m4PreloadEncHadDispatch = false;
    ctx->m4PreloadHadDispatch = false;
    ctx->m4PreloadDispatchWrittenRanges.clear();
    ctx->m4PreloadDispatchReadRanges.clear();
    ctx->m4PreloadDispatchOverflow = false;
    ctx->m4PendingBcCopies.clear();
    ctx->m4PendingPreloadBcCopies.clear();
    ctx->m4PendingPreloadTexSubres.clear();
    ctx->m4ComputeDispatchWrittenRanges.clear();
    ctx->m4ComputeDispatchReadRanges.clear();
    ctx->m4ComputeDispatchOpaque = false;
    ctx->m4ComputeDispatchReadsTex = false;
    ctx->m4ComputeDispatchWroteTexture = false;
    ctx->m4ComputeDispatchReadTexOpaque = false;
    ctx->m4ComputeDispatchWriteTexOpaque = false;
    for (uint32_t s = 0u; s < 12u; ++s) {
        ctx->m4ComputeBoundSetReads[s].clear();
        ctx->m4ComputeBoundSetWrites[s].clear();
        ctx->m4ComputeBoundSetOpaque[s] = false;
        ctx->m4ComputeBoundSetReadsTex[s] = false;
        ctx->m4ComputeBoundSetReadTexOpaque[s] = false;
        ctx->m4ComputeBoundSetWritesTex[s] = false;
        ctx->m4ComputeBoundSetWriteTexOpaque[s] = false;
    }
    ctx->m4ComputeDiscreteOpaque = false;
    ctx->m4ComputeBoundPsoHandle = 0ull;
}

bool InitMetal4RuntimeLocked(DeviceContext *ctx) {
    if (!ctx || !ctx->device || !ctx->residencySet) return false;
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (![ctx->device supportsFamily:MTLGPUFamilyMetal4]) {
            return false;
        }
        @try {
            id<MTL4CommandQueue> q4 = [ctx->device newMTL4CommandQueue];
            if (!q4) return false;
            id<MTLResidencySet> rset = (id<MTLResidencySet>)ctx->residencySet;
            [q4 addResidencySet:rset];
            id<MTLResidencySet> recent = (id<MTLResidencySet>)ctx->recentResidencySet;
            if (recent) {
                [q4 addResidencySet:recent];
            }
            id<MTLResidencySet> tset = (id<MTLResidencySet>)ctx->transientResidencySet;
            if (tset) {
                [q4 addResidencySet:tset];
            }
            auto removeQueueResidency = [&]() {
                if (tset) [q4 removeResidencySet:tset];
                if (recent) [q4 removeResidencySet:recent];
                [q4 removeResidencySet:rset];
            };

            id<MTLSharedEvent> ev4 = [ctx->device newSharedEvent];
            if (!ev4) {
                removeQueueResidency();
                return false;
            }
            ev4.label = @"RewindBoxMetal4Timeline";

            auto makeArgTable = [&](NSUInteger maxBufs, NSUInteger maxTexs, NSUInteger maxSamps) -> id<MTL4ArgumentTable> {
                MTL4ArgumentTableDescriptor *td = [[MTL4ArgumentTableDescriptor alloc] init];
                td.maxBufferBindCount = maxBufs;
                td.maxTextureBindCount = maxTexs;
                td.maxSamplerStateBindCount = maxSamps;
                if ([td respondsToSelector:@selector(setInitializeBindings:)]) {
                    td.initializeBindings = YES;
                }
                NSError *terr = nil;
                id<MTL4ArgumentTable> tbl = [ctx->device newArgumentTableWithDescriptor:td error:&terr];
                if (!tbl && maxTexs > 32u) {
                    td.maxTextureBindCount = 32u;
                    terr = nil;
                    tbl = [ctx->device newArgumentTableWithDescriptor:td error:&terr];
                }
                return tbl;
            };

            id<MTL4ArgumentTable> vsTbl = makeArgTable(31u, 128u, 16u);
            id<MTL4ArgumentTable> fsTbl = makeArgTable(31u, 128u, 16u);
            id<MTL4ArgumentTable> csTbl = makeArgTable(31u, 128u, 16u);
            id<MTL4ArgumentTable> preCsTbl = makeArgTable(8u, 4u, 0u);
            MTL4RenderPassDescriptor *rp4 = [[MTL4RenderPassDescriptor alloc] init];
            if (!vsTbl || !fsTbl || !csTbl || !preCsTbl || !rp4) {
                removeQueueResidency();
                return false;
            }

            ctx->m4Slots.clear();
            ctx->m4Slots.reserve(static_cast<size_t>(kMetal4SlotCount));
            ctx->m4TimestampFreq = 0ull;
            if ([ctx->device respondsToSelector:@selector(queryTimestampFrequency)]) {
                ctx->m4TimestampFreq = static_cast<uint64_t>([ctx->device queryTimestampFrequency]);
            }
            bool slotsOk = true;
            for (int i = 0; i < kMetal4SlotCount; ++i) {
                id<MTL4CommandAllocator> alloc = [ctx->device newCommandAllocator];
                id<MTL4CommandBuffer> cb = [ctx->device newCommandBuffer];
                if (!alloc || !cb) {
                    slotsOk = false;
                    break;
                }
                Metal4CommandSlot s;
                s.allocator = alloc;
                s.cmdbuf = cb;
                s.retireTick = 0ull;
                s.inUse = false;
                ctx->m4Slots.push_back(std::move(s));
            }
            if (!slotsOk) {
                ctx->m4Slots.clear();
                removeQueueResidency();
                return false;
            }

            dispatch_queue_attr_t qattr = dispatch_queue_attr_make_with_qos_class(
                DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
            ctx->eventQueue4 = dispatch_queue_create("rewindbox.melonx.metal4.timeline", qattr);
            if (ctx->eventQueue4) {
                ctx->eventListener4 = [[MTLSharedEventListener alloc] initWithDispatchQueue:ctx->eventQueue4];
            }
            ctx->queue4 = q4;
            ctx->timelineEvent4 = ev4;
            ctx->vsArgTable4 = vsTbl;
            ctx->fsArgTable4 = fsTbl;
            ctx->csArgTable4 = csTbl;
            ctx->preloadCsArgTable4 = preCsTbl;
            ctx->cachedRpDesc4 = rp4;
            ctx->m4SlotCursor = 0;
            ctx->activeM4Slot = -1;
            ctx->activeCmd4 = nil;
            ctx->preloadM4Slot = -1;
            ctx->pendingPreloadCmd4 = nil;
            ctx->pendingPreloadEnc4 = nil;
            ctx->renderEnc4 = nil;
            ctx->computeEnc4 = nil;
            ResetMetal4BarrierTrackingLocked(ctx, /*clearCommitted=*/true);
            ctx->m4TimelineSeq.store(0ull, std::memory_order_release);
            ctx->lastSubmittedM4Tick = 0ull;
            ctx->lastPreloadM4Tick = 0ull;
            ctx->useMetal4Commands = true;
            ctx->featureFlags |= RBX_METAL_FEATURE_METAL4_QUEUE;
            return true;
        } @catch (NSException *) {
            ShutdownMetal4RuntimeLocked(ctx);
            return false;
        }
    }
#endif
    return false;
}

void AttachLayerResidencyToQueue4Locked(DeviceContext *ctx, CAMetalLayer *layer) {
    if (!ctx || !layer || !ctx->useMetal4Commands || !ctx->queue4) return;
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        id<MTLResidencySet> layerRs = [layer residencySet];
        if (!layerRs || layerRs == ctx->attachedLayerResidency4) return;
        id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)ctx->queue4;
        if (ctx->attachedLayerResidency4) {
            [q4 removeResidencySet:(id<MTLResidencySet>)ctx->attachedLayerResidency4];
        }
        [q4 addResidencySet:layerRs];
        ctx->attachedLayerResidency4 = layerRs;
    }
#endif
}

void DetachLayerResidencyFromQueue4Locked(DeviceContext *ctx) {
    if (!ctx || !ctx->attachedLayerResidency4) return;
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (ctx->queue4) {
            [(id<MTL4CommandQueue>)ctx->queue4 removeResidencySet:(id<MTLResidencySet>)ctx->attachedLayerResidency4];
        }
    }
#endif
    ctx->attachedLayerResidency4 = nil;
}

void DiscardMetal4SlotLocked(DeviceContext *ctx, int slotIdx) {
    if (!ctx || slotIdx < 0 || static_cast<size_t>(slotIdx) >= ctx->m4Slots.size()) return;
    auto &slot = ctx->m4Slots[static_cast<size_t>(slotIdx)];
    if (!slot.inUse) return;
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (slot.cmdbuf) {
            [(id<MTL4CommandBuffer>)slot.cmdbuf endCommandBuffer];
        }
    }
#endif
    slot.retireTick = 0ull;
    slot.inUse = false;
}

void DiscardActiveMetal4CmdsLocked(DeviceContext *ctx) {
    if (!ctx) return;
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (ctx->pendingPreloadEnc4) {
            ctx->m4PendingPreloadBcCopies.clear();
            [(id<MTL4ComputeCommandEncoder>)ctx->pendingPreloadEnc4 endEncoding];
            ctx->pendingPreloadEnc4 = nil;
        }
        ctx->m4PendingPreloadBcCopies.clear();
        ctx->m4PendingPreloadTexSubres.clear();
        ctx->m4PendingBcCopies.clear();
        if (ctx->preloadM4Slot >= 0) {
            DiscardMetal4SlotLocked(ctx, ctx->preloadM4Slot);
            ctx->preloadM4Slot = -1;
        }
        ctx->pendingPreloadCmd4 = nil;
        if (ctx->renderEnc4 || ctx->computeEnc4 || !ctx->inPassShadowBufHandles.empty()) {
            EndActiveEncodersLocked(ctx, /*replayInPassShadows=*/false, /*keepReplayComputeEnc4=*/false);
        }
        ClearInPassShadowsWithoutReplayLocked(ctx);
        if (ctx->activeM4Slot >= 0) {
            DiscardMetal4SlotLocked(ctx, ctx->activeM4Slot);
            ctx->activeM4Slot = -1;
        }
        ctx->activeCmd4 = nil;
        ctx->flushBeforeNextRenderPass = false;
        ResetMetal4BarrierTrackingLocked(ctx, /*clearCommitted=*/false);
    }
#endif
}

void ShutdownMetal4RuntimeLocked(DeviceContext *ctx) {
    if (!ctx) return;
    DiscardActiveMetal4CmdsLocked(ctx);
    ctx->useMetal4Commands = false;
    DetachLayerResidencyFromQueue4Locked(ctx);
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (ctx->queue4) {
            if (ctx->transientResidencySet) {
                [(id<MTL4CommandQueue>)ctx->queue4 removeResidencySet:(id<MTLResidencySet>)ctx->transientResidencySet];
            }
            if (ctx->recentResidencySet) {
                [(id<MTL4CommandQueue>)ctx->queue4 removeResidencySet:(id<MTLResidencySet>)ctx->recentResidencySet];
            }
            if (ctx->residencySet) {
                [(id<MTL4CommandQueue>)ctx->queue4 removeResidencySet:(id<MTLResidencySet>)ctx->residencySet];
            }
        }
        for (auto &slot : ctx->m4Slots) {
            if (slot.allocator != nil) {
                [(id<MTL4CommandAllocator>)slot.allocator reset];
            }
            slot.tsHeap = nil;
            slot.tsBusy.reset();
            slot.tsStartStamped = false;
        }
    }
#endif
    ctx->m4Slots.clear();
    ctx->m4TimestampFreq = 0ull;
    ctx->m4SlotCursor = 0;
    ctx->activeM4Slot = -1;
    ctx->activeCmd4 = nil;
    ctx->preloadM4Slot = -1;
    ctx->pendingPreloadCmd4 = nil;
    ctx->pendingPreloadEnc4 = nil;
    ctx->renderEnc4 = nil;
    ctx->computeEnc4 = nil;
    ctx->vsArgTable4 = nil;
    ctx->fsArgTable4 = nil;
    ctx->csArgTable4 = nil;
    ctx->preloadCsArgTable4 = nil;
    ctx->cachedRpDesc4 = nil;
    ctx->eventListener4 = nil;
    ctx->timelineEvent4 = nil;
    if (ctx->eventQueue4) {
        dispatch_sync(ctx->eventQueue4, ^{});
        ctx->eventQueue4 = nil;
    }
    ctx->queue4 = nil;
    ctx->lastSubmittedM4Tick = 0ull;
    ctx->lastPreloadM4Tick = 0ull;
    ResetMetal4BarrierTrackingLocked(ctx, /*clearCommitted=*/true);
}

void MaybeFallbackMetal4ToMetal3Locked(DeviceContext *ctx) {
    if (!ctx || !ctx->useMetal4Commands || !ctx->queue) return;
    if (!ctx->asyncState || !ctx->asyncState->m4FallbackRequested.load(std::memory_order_acquire)) {
        return;
    }
    // Only transition at a clean command-buffer boundary (no open Metal 4 CB or encoder).
    if (ctx->activeCmd4 != nil || ctx->pendingPreloadCmd4 != nil ||
        ctx->renderEnc4 != nil || ctx->computeEnc4 != nil || ctx->pendingPreloadEnc4 != nil) {
        return;
    }
    uint32_t timeouts = ctx->asyncState->m4TimeoutCount.load(std::memory_order_relaxed);
    uint32_t errs = ctx->asyncState->gpuErrorCount.load(std::memory_order_relaxed);
    NSLog(@"[RewindBoxMetalRHI] Metal 4 timeout/error detected (timeouts=%u gpuErr=%u); falling back cleanly to Metal 3 command encoding",
          timeouts, errs);
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        // Give any non-hung prior Metal 4 work a brief window to finish cleanly before switching queues.
        uint64_t targetTick = ctx->m4TimelineSeq.load(std::memory_order_acquire);
        id<MTLSharedEvent> ev4 = (id<MTLSharedEvent>)ctx->timelineEvent4;
        if (ev4 && targetTick > 0ull && Metal4CompletedTickLocked(ctx) < targetTick) {
            [ev4 waitUntilSignaledValue:targetTick timeoutMS:250];
        }
    }
#endif
    // Release MetalFX Metal 4 scaler so Metal 3 recreates its compatible scaler on next present.
    ReleaseMetalFxStateLocked(ctx);
    // Unblock any guest sync waiter that was waiting on a timed-out Metal 4 commit.
    uint64_t subSync = ctx->lastSubmittedSync.load(std::memory_order_acquire);
    if (subSync > 0ull) {
        if (ctx->sharedEvent && [ctx->sharedEvent signaledValue] < subSync) {
            ctx->sharedEvent.signaledValue = subSync;
        }
        AdvanceCompletedSync(ctx->asyncState, subSync);
    }
    if (ctx->lastSubmittedCmdSeq > 0ull) {
        AdvanceCompletedSeq(ctx->asyncState, ctx->lastSubmittedCmdSeq);
        ctx->lastSubmittedCmdSeq = 0ull;
    }
    if (ctx->lastPreloadCmdTag > 0ull) {
        if (ctx->lastPreloadCmdTag > ctx->completedPreloadTag) {
            ctx->completedPreloadTag = ctx->lastPreloadCmdTag;
        }
        AdvanceCompletedPreloadTag(ctx->asyncState, ctx->lastPreloadCmdTag);
        ctx->lastPreloadCmdTag = 0ull;
    }
    ctx->lastSubmittedM4Tick = 0ull;
    ctx->lastPreloadM4Tick = 0ull;
    ResetMetal4BarrierTrackingLocked(ctx, /*clearCommitted=*/true);
    ctx->useMetal4Commands = false;
    ctx->m4FellBackToMetal3 = true;
    ctx->featureFlags &= ~RBX_METAL_FEATURE_METAL4_QUEUE;
    // Keep queue4 / m4Slots retained until device destroy so any late GPU work never touches freed allocators.
}

void TrimMetal4OverflowSlotsLocked(DeviceContext *ctx) {
    if (!ctx || ctx->m4Slots.size() <= static_cast<size_t>(kMetal4SlotCount)) return;
    uint64_t doneTick = Metal4CompletedTickLocked(ctx);
    // Shrink only trailing retired slots so indices of in-use activeM4Slot / preloadM4Slot never shift.
    while (ctx->m4Slots.size() > static_cast<size_t>(kMetal4SlotCount)) {
        const auto &back = ctx->m4Slots.back();
        if (back.inUse || back.retireTick > doneTick) {
            break;
        }
        ctx->m4Slots.pop_back();
    }
    if (ctx->m4SlotCursor >= static_cast<int>(ctx->m4Slots.size())) {
        ctx->m4SlotCursor = 0;
    }
}

void RecycleIdleMetal4CommandAllocatorsLocked(DeviceContext *ctx, uint32_t maxSlots) {
    if (!ctx || !ctx->useMetal4Commands || !ctx->device || maxSlots == 0u) return;
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        const uint64_t doneTick = Metal4CompletedTickLocked(ctx);
        const bool m4Idle = IsMetal4QueueIdleLocked(ctx);
        uint32_t recycled = 0u;
        for (auto &slot : ctx->m4Slots) {
            if (recycled >= maxSlots) break;
            if (slot.inUse || (!m4Idle && slot.retireTick > doneTick) || !slot.allocator) {
                continue;
            }
            id<MTL4CommandAllocator> fresh = [ctx->device newCommandAllocator];
            if (!fresh) break;
            slot.allocator = fresh;
            slot.retireTick = 0ull;
            ++recycled;
        }
    }
#else
    (void)maxSlots;
#endif
}

static bool AcquireMetal4SlotLocked(DeviceContext *ctx, int *outSlot, id *outCb4) {
    if (outSlot) *outSlot = -1;
    if (outCb4) *outCb4 = nil;
    if (!ctx || !ctx->useMetal4Commands || !ctx->queue4) return false;
#if RBX_HAS_METAL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        int slotCount = static_cast<int>(ctx->m4Slots.size());
        if (slotCount <= 0) return false;
        uint64_t doneTick = Metal4CompletedTickLocked(ctx);
        int chosen = -1;
        for (int k = 0; k < slotCount; ++k) {
            int idx = (ctx->m4SlotCursor + k) % slotCount;
            const auto &s = ctx->m4Slots[static_cast<size_t>(idx)];
            if (!s.inUse && s.retireTick <= doneTick) {
                chosen = idx;
                break;
            }
        }
        if (chosen < 0 && slotCount < kMetal4MaxSlotCount) {
            // Dynamically grow an overflow allocator+CB instead of stalling or resetting in-flight GPU memory.
            id<MTL4CommandAllocator> alloc = [ctx->device newCommandAllocator];
            id<MTL4CommandBuffer> cb = [ctx->device newCommandBuffer];
            if (alloc && cb) {
                Metal4CommandSlot extra;
                extra.allocator = alloc;
                extra.cmdbuf = cb;
                extra.retireTick = 0ull;
                extra.inUse = false;
                chosen = slotCount;
                ctx->m4Slots.push_back(std::move(extra));
                slotCount = static_cast<int>(ctx->m4Slots.size());
            }
        }
        if (chosen < 0) {
            uint64_t oldestTick = UINT64_MAX;
            for (int k = 0; k < slotCount; ++k) {
                int idx = (ctx->m4SlotCursor + k) % slotCount;
                const auto &s = ctx->m4Slots[static_cast<size_t>(idx)];
                if (!s.inUse && s.retireTick < oldestTick) {
                    oldestTick = s.retireTick;
                    chosen = idx;
                }
            }
            if (chosen < 0) return false;
            if (oldestTick > 0ull && oldestTick != UINT64_MAX) {
                ctx->m4SlotWaits.fetch_add(1u, std::memory_order_relaxed);
                id<MTLSharedEvent> ev4 = (id<MTLSharedEvent>)ctx->timelineEvent4;
                if (ev4 && Metal4CompletedTickLocked(ctx) < oldestTick) {
                    auto waitStart = std::chrono::steady_clock::now();
                    auto deadline = waitStart + std::chrono::milliseconds(3000);
                    while (Metal4CompletedTickLocked(ctx) < oldestTick &&
                           std::chrono::steady_clock::now() < deadline) {
                        [ev4 waitUntilSignaledValue:oldestTick timeoutMS:100];
                    }
                    uint64_t waitUs = static_cast<uint64_t>(
                        std::chrono::duration_cast<std::chrono::microseconds>(
                            std::chrono::steady_clock::now() - waitStart).count());
                    ctx->m4SlotWaitUs.fetch_add(waitUs, std::memory_order_relaxed);
                }
                if (Metal4CompletedTickLocked(ctx) < oldestTick) {
                    // NEVER call [alloc reset] while the GPU may still be reading that allocator!
                    id<MTL4CommandAllocator> emergencyAlloc = [ctx->device newCommandAllocator];
                    id<MTL4CommandBuffer> emergencyCb = [ctx->device newCommandBuffer];
                    if (emergencyAlloc && emergencyCb) {
                        Metal4CommandSlot em;
                        em.allocator = emergencyAlloc;
                        em.cmdbuf = emergencyCb;
                        em.retireTick = 0ull;
                        em.inUse = false;
                        chosen = static_cast<int>(ctx->m4Slots.size());
                        ctx->m4Slots.push_back(std::move(em));
                        slotCount = static_cast<int>(ctx->m4Slots.size());
                    } else {
                        if (ctx->asyncState) {
                            ctx->asyncState->m4FallbackRequested.store(true, std::memory_order_release);
                        }
                        return false;
                    }
                }
            }
        }
        auto &slot = ctx->m4Slots[static_cast<size_t>(chosen)];
        id<MTL4CommandAllocator> alloc = (id<MTL4CommandAllocator>)slot.allocator;
        id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)slot.cmdbuf;
        if (!alloc || !cb) return false;
        slot.inUse = true;
        slot.tsStartStamped = false;
        ctx->m4SlotCursor = (chosen + 1) % slotCount;
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        if (ctx->m4TimestampFreq > 0ull) {
            if (!slot.tsHeap) {
                MTL4CounterHeapDescriptor *hdesc = [[MTL4CounterHeapDescriptor alloc] init];
                hdesc.type = MTL4CounterHeapTypeTimestamp;
                hdesc.count = 3u;
                NSError *herr = nil;
                slot.tsHeap = [ctx->device newCounterHeapWithDescriptor:hdesc error:&herr];
                if (slot.tsHeap && !slot.tsBusy) {
                    slot.tsBusy = std::make_shared<std::atomic<bool>>(false);
                }
            }
            if (slot.tsHeap && slot.tsBusy && !slot.tsBusy->load(std::memory_order_acquire)) {
                [(id<MTL4CounterHeap>)slot.tsHeap invalidateCounterRange:NSMakeRange(0, 3)];
                [cb writeTimestampIntoHeap:(id<MTL4CounterHeap>)slot.tsHeap atIndex:0];
                slot.tsStartStamped = true;
            }
        }
        if (outSlot) *outSlot = chosen;
        if (outCb4) *outCb4 = cb;
        return true;
    }
#endif
    return false;
}

static rbx_metal_status_t CommitActiveOrSlotM4Locked(
    DeviceContext *ctx,
    int slotIdx,
    id cb4Raw,
    uint64_t cmdSeq,
    uint64_t signalVal,
    uint64_t preloadTag,
    id<CAMetalDrawable> drawable,
    uint64_t targetPresentNs,
    dispatch_semaphore_t frameSem,
    bool &acquiredFrameSem,
    const char *origin,
    uint64_t *outM4Tick,
    uint64_t waitBeforeCommitTick = 0ull,
    int preloadSlotIdx = -1,
    id preloadCb4Raw = nil,
    bool isPresent = false,
    id presentTsHeap = nil,
    bool presentTsHasStart = false,
    uint64_t presentTsFreq = 0ull,
    std::shared_ptr<std::atomic<bool>> presentTsBusy = {},
    uint64_t presentConfigKey = 0ull) {
    if (outM4Tick) *outM4Tick = 0ull;
#if RBX_HAS_METAL4_SDK
    if (!ctx || !ctx->queue4 || !cb4Raw || slotIdx < 0 || static_cast<size_t>(slotIdx) >= ctx->m4Slots.size()) {
        return RBX_METAL_ERR_INTERNAL;
    }
    if (@available(iOS 26.0, macOS 26.0, *)) {
        const bool hasPreloadCb = (preloadCb4Raw != nil &&
                                   preloadSlotIdx >= 0 &&
                                   static_cast<size_t>(preloadSlotIdx) < ctx->m4Slots.size());
        id<MTL4CommandBuffer> cb4 = (id<MTL4CommandBuffer>)cb4Raw;
        if (hasPreloadCb) {
            [(id<MTL4CommandBuffer>)preloadCb4Raw endCommandBuffer];
        }
        [cb4 endCommandBuffer];

        uint64_t m4Tick = ctx->m4TimelineSeq.fetch_add(1u, std::memory_order_acq_rel) + 1u;
        CommitResidencyIfNeededLocked(ctx, false);
        NoteRingChunksCommittedLocked(ctx, cmdSeq, m4Tick);
        // Always attach lightweight commit feedback so cmdSeq==0 commits (preload/readbacks/clearProbe)
        // never swallow Metal 4 errors silently and always wake waiters immediately on completion/error.
        MTL4CommitOptions *opts = [[MTL4CommitOptions alloc] init];
        bool semOwned = acquiredFrameSem;
        acquiredFrameSem = false;
        if (presentTsHeap && presentTsBusy) {
            presentTsBusy->store(true, std::memory_order_release);
        }
        AttachMetal4CommitFeedback(
            opts, ctx->asyncState, frameSem, semOwned, m4Tick, cmdSeq, signalVal, preloadTag, origin,
            isPresent, presentTsHeap, presentTsHasStart, presentTsFreq, presentTsBusy, presentConfigKey);

        id<MTL4CommandQueue> q4 = (id<MTL4CommandQueue>)ctx->queue4;
        if (waitBeforeCommitTick > 0ull && ctx->timelineEvent4) {
            [q4 waitForEvent:(id<MTLSharedEvent>)ctx->timelineEvent4 value:waitBeforeCommitTick];
        }
        if (drawable) {
            [q4 waitForDrawable:drawable];
        }
        if (hasPreloadCb) {
            id<MTL4CommandBuffer> cbs[2] = { (id<MTL4CommandBuffer>)preloadCb4Raw, cb4 };
            [q4 commit:cbs count:2 options:opts];
        } else {
            id<MTL4CommandBuffer> cbs[1] = { cb4 };
            [q4 commit:cbs count:1 options:opts];
        }
        ctx->m4Commits.fetch_add(1u, std::memory_order_relaxed);
        if (drawable) {
            [q4 signalDrawable:drawable];
#if !TARGET_OS_SIMULATOR
            std::shared_ptr<AsyncDeviceState> state = ctx->asyncState;
            [drawable addPresentedHandler:^(id<MTLDrawable> presented) {
                CFTimeInterval ts = [presented presentedTime];
                if (ts > 0.0 && state) {
                    uint64_t ns = static_cast<uint64_t>(ts * 1000000000.0);
                    state->lastPresentedTimeNs.store(ns, std::memory_order_release);
                }
            }];
            if (targetPresentNs > 0ull) {
                CFTimeInterval targetSec = static_cast<double>(targetPresentNs) / 1000000000.0;
                CFTimeInterval nowSec = CACurrentMediaTime();
                if (targetSec > nowSec + 0.042) {
                    targetSec = nowSec + 0.042;
                }
                CFTimeInterval delta = targetSec - nowSec;
                if (delta > 0.0005 && delta <= 0.042) {
                    [drawable presentAtTime:targetSec];
                } else {
                    [drawable present];
                }
            } else {
                [drawable present];
            }
#else
            (void)targetPresentNs;
            [drawable present];
#endif
        }
        if (ctx->timelineEvent4) {
            [q4 signalEvent:(id<MTLSharedEvent>)ctx->timelineEvent4 value:m4Tick];
        }
        if (signalVal > 0ull && ctx->sharedEvent) {
            [q4 signalEvent:ctx->sharedEvent value:signalVal];
            ctx->lastSubmittedSync.store(signalVal, std::memory_order_release);
        }
        if (hasPreloadCb) {
            ctx->m4Slots[static_cast<size_t>(preloadSlotIdx)].retireTick = m4Tick;
            ctx->m4Slots[static_cast<size_t>(preloadSlotIdx)].inUse = false;
        }
        ctx->m4Slots[static_cast<size_t>(slotIdx)].retireTick = m4Tick;
        ctx->m4Slots[static_cast<size_t>(slotIdx)].inUse = false;
        if (cmdSeq > 0ull && m4Tick > 0ull) {
            ctx->m4PendingSeqTicks.emplace_back(cmdSeq, m4Tick);
            if (ctx->m4PendingSeqTicks.size() > 64u) {
                ctx->m4PendingSeqTicks.pop_front();
            }
        }
        if (outM4Tick) *outM4Tick = m4Tick;
        return RBX_METAL_OK;
    }
#else
    (void)ctx; (void)slotIdx; (void)cb4Raw; (void)cmdSeq; (void)signalVal;
    (void)preloadTag; (void)drawable; (void)targetPresentNs;
    (void)frameSem; (void)acquiredFrameSem; (void)origin; (void)waitBeforeCommitTick;
    (void)preloadSlotIdx; (void)preloadCb4Raw;
    (void)isPresent; (void)presentTsHeap; (void)presentTsHasStart;
    (void)presentTsFreq; (void)presentTsBusy; (void)presentConfigKey;
#endif
    return RBX_METAL_ERR_UNSUPPORTED;
}

bool EnsureActiveCommandBufferLocked(DeviceContext *ctx) {
    if (!ctx) return false;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands && ctx->queue4) {
        if (ctx->activeCmd4 != nil) return true;
        MaybeFallbackMetal4ToMetal3Locked(ctx);
        if (!ctx->useMetal4Commands) {
            return EnsureCommandBufferLocked(ctx) != nil;
        }
        rbx_metal::ClearActiveCmdTexturesLocked(ctx);
        int slotIdx = -1;
        id cb4 = nil;
        if (!AcquireMetal4SlotLocked(ctx, &slotIdx, &cb4)) {
            MaybeFallbackMetal4ToMetal3Locked(ctx);
            if (!ctx->useMetal4Commands) {
                return EnsureCommandBufferLocked(ctx) != nil;
            }
            return false;
        }
        ctx->activeM4Slot = slotIdx;
        ctx->activeCmd4 = cb4;
        ctx->m4ActiveCoveredPreloadStages = 0u;
        ctx->m4ActiveCoveredPreloadDispatch = false;
        ctx->m4ActivePreloadBarrierSafe = true;
        ctx->m4DirtyRenderTexKeys.clear();
        ctx->m4DirtyRenderTexOverflow = false;
        ctx->m4PendingPassTexKeys.clear();
        ctx->m4PendingPassTexOverflow = false;
        ctx->activeCmdTag++;
        if (ctx->activeCmdTag == 0u) ctx->activeCmdTag = 1u;
        return true;
    }
#endif
    return EnsureCommandBufferLocked(ctx) != nil;
}

static inline const void *TextureRootKeyLocked(id<MTLTexture> tex) {
    if (!tex) return nullptr;
    id<MTLTexture> root = tex;
    while (id<MTLTexture> parent = [root parentTexture]) {
        root = parent;
    }
    if (id<MTLBuffer> backing = [root buffer]) {
        return (__bridge const void *)backing;
    }
    return (__bridge const void *)root;
}

static inline void PushM4DirtyRenderTexKeyLocked(DeviceContext *ctx, const void *rootKey) {
    if (!ctx || !rootKey) return;
    if (ctx->m4RenderEncPendingQueueBarrier && !ctx->m4PendingPassTexOverflow) {
        bool existsPending = false;
        for (const void *existing : ctx->m4PendingPassTexKeys) {
            if (existing == rootKey) {
                existsPending = true;
                break;
            }
        }
        if (!existsPending) {
            if (ctx->m4PendingPassTexKeys.size() >= 64u) {
                ctx->m4PendingPassTexOverflow = true;
            } else {
                ctx->m4PendingPassTexKeys.push_back(rootKey);
            }
        }
    }
    if (ctx->m4DirtyRenderTexOverflow) return;
    for (const void *existing : ctx->m4DirtyRenderTexKeys) {
        if (existing == rootKey) return;
    }
    if (ctx->m4DirtyRenderTexKeys.size() >= 64u) {
        ctx->m4DirtyRenderTexOverflow = true;
        return;
    }
    ctx->m4DirtyRenderTexKeys.push_back(rootKey);
}

static inline bool HasM4DirtyRenderTexKeyLocked(const DeviceContext *ctx, const void *rootKey) {
    if (!ctx || !rootKey) return false;
    if (ctx->m4DirtyRenderTexOverflow) return true;
    for (const void *existing : ctx->m4DirtyRenderTexKeys) {
        if (existing == rootKey) return true;
    }
    return false;
}

static inline bool ClearPassAttachmentsConflictLocked(
    const DeviceContext *ctx,
    MTLRenderPassDescriptor *rp) {
    if (!ctx || !rp || ctx->m4DirtyRenderTexOverflow) return true;
    for (NSUInteger i = 0; i < 8; ++i) {
        if (id<MTLTexture> t = rp.colorAttachments[i].texture) {
            if (HasM4DirtyRenderTexKeyLocked(ctx, TextureRootKeyLocked(t))) return true;
        }
    }
    if (rp.depthAttachment && rp.depthAttachment.texture) {
        if (HasM4DirtyRenderTexKeyLocked(ctx, TextureRootKeyLocked(rp.depthAttachment.texture))) return true;
    }
    if (rp.stencilAttachment && rp.stencilAttachment.texture) {
        if (HasM4DirtyRenderTexKeyLocked(ctx, TextureRootKeyLocked(rp.stencilAttachment.texture))) return true;
    }
    return false;
}

static inline void RecordRenderPassAttachmentsDirtyLocked(
    DeviceContext *ctx,
    MTLRenderPassDescriptor *rp) {
    if (!ctx || !rp) return;
    if (ctx->m4DirtyRenderTexOverflow &&
        (!ctx->m4RenderEncPendingQueueBarrier || ctx->m4PendingPassTexOverflow)) return;
    for (NSUInteger i = 0; i < 8; ++i) {
        if (id<MTLTexture> t = rp.colorAttachments[i].texture) {
            PushM4DirtyRenderTexKeyLocked(ctx, TextureRootKeyLocked(t));
        }
    }
    if (rp.depthAttachment && rp.depthAttachment.texture) {
        PushM4DirtyRenderTexKeyLocked(ctx, TextureRootKeyLocked(rp.depthAttachment.texture));
    }
    if (rp.stencilAttachment && rp.stencilAttachment.texture) {
        PushM4DirtyRenderTexKeyLocked(ctx, TextureRootKeyLocked(rp.stencilAttachment.texture));
    }
}

static inline void RefreshM4CommittedDirtyStagesLocked(DeviceContext *ctx) {
    if (ctx && (ctx->m4CommittedDirtyStages != 0u || ctx->m4QueueDirtyStages != 0u ||
                ctx->m4QueueDirtyStagesForVertex != 0u || ctx->m4DirtyBufferWriteStagesForVertex != 0u) &&
        Metal4CompletedTickLocked(ctx) >= ctx->m4TimelineSeq.load(std::memory_order_acquire)) {
        ctx->m4CommittedDirtyStages = 0u;
        ctx->m4QueueDirtyStages = 0u;
        if (!ctx->activeCmd4 && ctx->m4ActiveDirtyStages == 0u) {
            ctx->m4QueueDirtyStagesForVertex = 0u;
            ctx->m4DirtyBufferWriteStagesForVertex = 0u;
        }
    }
}

#if RBX_HAS_METAL4_SDK
static inline M4BlitRange MakeM4BufferRange(id<MTLBuffer> buf, uint64_t offset, uint64_t size) {
    M4BlitRange r{};
    if (!buf) return r;
    r.resource = (__bridge const void *)buf;
    r.isTexture = false;
    if (size == 0ull) {
        r.isFullResource = true;
        return r;
    }
    r.start = offset;
    r.end = (offset > (UINT64_MAX - size)) ? UINT64_MAX : (offset + size);
    r.isFullResource = false;
    return r;
}

static inline M4BlitRange MakeM4TextureRangeLocked(id<MTLTexture> tex, NSUInteger level, NSUInteger slice) {
    M4BlitRange r{};
    if (!tex) return r;
    NSUInteger absLevel = level;
    NSUInteger absSlice = slice;
    id<MTLTexture> root = tex;
    while (id<MTLTexture> parent = [root parentTexture]) {
        absLevel += [root parentRelativeLevel];
        absSlice += [root parentRelativeSlice];
        root = parent;
    }
    if (id<MTLBuffer> backing = [root buffer]) {
        r.resource = (__bridge const void *)backing;
        r.isTexture = false;
        r.isFullResource = true;
        return r;
    }
    r.resource = (__bridge const void *)root;
    r.start = (static_cast<uint64_t>(absLevel) << 32) | static_cast<uint64_t>(absSlice & 0xFFFFFFFFull);
    r.end = (static_cast<uint64_t>(absLevel + 1u) << 32) | static_cast<uint64_t>((absSlice + 1u) & 0xFFFFFFFFull);
    r.isTexture = true;
    r.isFullResource = false;
    return r;
}

static inline bool M4BlitRangeOverlaps(const M4BlitRange &a, const M4BlitRange &b) {
    if (!a.resource || !b.resource || a.resource != b.resource) return false;
    if (a.isFullResource || b.isFullResource || a.isTexture != b.isTexture) return true;
    if (a.isTexture) {
        uint32_t aL0 = static_cast<uint32_t>(a.start >> 32);
        uint32_t aL1 = static_cast<uint32_t>(a.end >> 32);
        uint32_t aS0 = static_cast<uint32_t>(a.start & 0xFFFFFFFFull);
        uint32_t aS1 = static_cast<uint32_t>(a.end & 0xFFFFFFFFull);
        uint32_t bL0 = static_cast<uint32_t>(b.start >> 32);
        uint32_t bL1 = static_cast<uint32_t>(b.end >> 32);
        uint32_t bS0 = static_cast<uint32_t>(b.start & 0xFFFFFFFFull);
        uint32_t bS1 = static_cast<uint32_t>(b.end & 0xFFFFFFFFull);
        return (aL0 < bL1 && bL0 < aL1) && (aS0 < bS1 && bS0 < aS1);
    }
    return a.start < b.end && b.start < a.end;
}

static inline bool M4BlitListOverlaps(const std::vector<M4BlitRange> &list, const M4BlitRange &probe) {
    if (!probe.resource) return false;
    for (const auto &r : list) {
        if (M4BlitRangeOverlaps(r, probe)) return true;
    }
    return false;
}

static inline void M4PushBlitRange(
    std::vector<M4BlitRange> &list,
    bool &overflow,
    const M4BlitRange &r,
    size_t maxCount = 512u) {
    if (!r.resource || overflow) return;
    if (!r.isTexture) {
        if (r.isFullResource) {
            size_t dst = 0u;
            bool replaced = false;
            for (size_t i = 0u; i < list.size(); ++i) {
                if (list[i].resource == r.resource && !list[i].isTexture) {
                    if (!replaced) {
                        list[dst++] = r;
                        replaced = true;
                    }
                    continue;
                }
                if (dst != i) {
                    list[dst] = list[i];
                }
                ++dst;
            }
            if (replaced) {
                list.resize(dst);
                return;
            }
        } else {
            for (size_t i = 0u; i < list.size(); ++i) {
                auto &e = list[i];
                if (e.resource != r.resource || e.isTexture) continue;
                if (e.isFullResource) return;
                if (e.start <= r.end && r.start <= e.end) {
                    e.start = std::min(e.start, r.start);
                    e.end = std::max(e.end, r.end);
                    for (size_t j = i + 1u; j < list.size(); ) {
                        if (list[j].resource == r.resource && !list[j].isTexture && !list[j].isFullResource &&
                            list[j].start <= e.end && e.start <= list[j].end) {
                            e.start = std::min(e.start, list[j].start);
                            e.end = std::max(e.end, list[j].end);
                            list[j] = list.back();
                            list.pop_back();
                        } else {
                            ++j;
                        }
                    }
                    return;
                }
            }
        }
    } else {
        uint32_t rL0 = static_cast<uint32_t>(r.start >> 32);
        uint32_t rL1 = static_cast<uint32_t>(r.end >> 32);
        uint32_t rS0 = static_cast<uint32_t>(r.start & 0xFFFFFFFFull);
        uint32_t rS1 = static_cast<uint32_t>(r.end & 0xFFFFFFFFull);
        for (const auto &e : list) {
            if (e.resource != r.resource || !e.isTexture) continue;
            if (e.isFullResource) return;
            if (!r.isFullResource) {
                uint32_t eL0 = static_cast<uint32_t>(e.start >> 32);
                uint32_t eL1 = static_cast<uint32_t>(e.end >> 32);
                uint32_t eS0 = static_cast<uint32_t>(e.start & 0xFFFFFFFFull);
                uint32_t eS1 = static_cast<uint32_t>(e.end & 0xFFFFFFFFull);
                if (eL0 <= rL0 && rL1 <= eL1 && eS0 <= rS0 && rS1 <= eS1) {
                    return;
                }
            }
        }
    }
    if (list.size() >= maxCount) {
        overflow = true;
        return;
    }
    list.push_back(r);
}

static inline void TrackM4ComputeSetRangeLocked(
    DeviceContext *ctx,
    uint32_t set,
    const M4BlitRange &range,
    bool isWrite,
    bool isTexture = false) {
    if (!ctx || set >= 12u || !range.resource) return;
    if (isTexture) {
        ctx->m4ComputeBoundSetReadsTex[set] = true;
        if (isWrite) {
            ctx->m4ComputeBoundSetWritesTex[set] = true;
        }
    }
    if (ctx->m4ComputeBoundSetOpaque[set]) return;
    bool opaque = false;
    M4PushBlitRange(ctx->m4ComputeBoundSetReads[set], opaque, range, 64u);
    if (isWrite && !opaque) {
        M4PushBlitRange(ctx->m4ComputeBoundSetWrites[set], opaque, range, 64u);
    }
    if (opaque) {
        ctx->m4ComputeBoundSetOpaque[set] = true;
    }
}

id<MTL4ComputeCommandEncoder> EnsureM4ComputeEncoderLocked(DeviceContext *ctx) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!ctx || !ctx->useMetal4Commands) return nil;
    if (ctx->computeEnc4) return (id<MTL4ComputeCommandEncoder>)ctx->computeEnc4;
    EndActiveEncodersLocked(ctx, /*replayInPassShadows=*/true, /*keepReplayComputeEnc4=*/true, /*deferInPassShadows=*/true);
    if (ctx->computeEnc4) return (id<MTL4ComputeCommandEncoder>)ctx->computeEnc4;
    if (!EnsureActiveCommandBufferLocked(ctx) || !ctx->activeCmd4) return nil;
    id<MTL4ComputeCommandEncoder> enc4 = [(id<MTL4CommandBuffer>)ctx->activeCmd4 computeCommandEncoder];
    if (!enc4) return nil;
    if (ctx->csArgTable4) {
        [enc4 setArgumentTable:(id<MTL4ArgumentTable>)ctx->csArgTable4];
    }
    RefreshM4CommittedDirtyStagesLocked(ctx);
    uint32_t priorStages = ctx->m4CommittedDirtyStages | ctx->m4ActiveDirtyStages;
    if (ctx->pendingPreloadCmd4 != nil) {
        priorStages |= ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit;
    }
    ctx->m4PendingQueueAfterForBlit = priorStages;
    ctx->m4PendingQueueAfterForDispatch = priorStages;
    ctx->m4BlitWarCoveredStages = 0u;
    ctx->m4ComputeBoundShaderSetsMask = 0xFFFu;
    ctx->m4ComputeLastShaderHandle = 0ull;
    ctx->computeEnc4 = enc4;
    ctx->m4ComputeEncDirtyStages = 0u;
    ctx->m4ComputeEncExplicitBarrierAfter = 0u;
    ctx->m4ComputeEncHadDispatch = false;
    ctx->m4ComputeEncHadBlit = false;
    ctx->m4ComputeEncWroteNonTexture = false;
    ctx->m4ComputeBlitWrittenRanges.clear();
    ctx->m4ComputeBlitReadRanges.clear();
    ctx->m4ComputeBlitOverflow = false;
    ctx->m4ComputeBlitWroteTexture = false;
    ctx->m4ComputeBlitWroteBindlessTex = false;
    ctx->m4ComputeBlitReadTexture = false;
    ctx->m4ComputeDispatchWrittenRanges.clear();
    ctx->m4ComputeDispatchReadRanges.clear();
    ctx->m4ComputeDispatchOpaque = false;
    ctx->m4ComputeDispatchReadsTex = false;
    ctx->m4ComputeDispatchWroteTexture = false;
    ctx->m4ComputeDispatchWroteBindlessTex = false;
    ctx->m4ComputeDispatchReadTexOpaque = false;
    ctx->m4ComputeDispatchWriteTexOpaque = false;
    for (uint32_t s = 0u; s < 12u; ++s) {
        ctx->m4ComputeBoundSetReads[s].clear();
        ctx->m4ComputeBoundSetWrites[s].clear();
        ctx->m4ComputeBoundSetOpaque[s] = false;
        ctx->m4ComputeBoundSetReadsTex[s] = false;
        ctx->m4ComputeBoundSetReadTexOpaque[s] = false;
        ctx->m4ComputeBoundSetWritesTex[s] = false;
        ctx->m4ComputeBoundSetWriteTexOpaque[s] = false;
        ctx->m4ComputeBoundSetWritesBindlessTex[s] = false;
    }
    ctx->m4ComputeDiscreteOpaque = false;
    ctx->m4ComputeBoundPsoHandle = 0ull;
    ctx->computeEncEpoch++;
    return enc4;
}

static id<MTL4ComputeCommandEncoder> PrepareM4BlitEncoderLocked(
    DeviceContext *ctx,
    bool preload,
    const M4BlitRange &srcRange,
    const M4BlitRange &dstRange,
    bool dstMayAliasTexture = false,
    bool dstNoQueueHazard = false,
    bool dstPureWarQueueHazard = false,
    bool dstInBindless = true) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!ctx || !ctx->useMetal4Commands) return nil;
    if (preload) {
        if (ctx->uploadRingActive) {
            ctx->uploadRingActivePreloadTag = std::max(ctx->uploadRingActivePreloadTag, ctx->pendingPreloadTag);
        }
        id<MTL4ComputeCommandEncoder> enc4 = (id<MTL4ComputeCommandEncoder>)ctx->pendingPreloadEnc4;
        if (!enc4) {
            if (!ctx->pendingPreloadCmd4) {
                int slotIdx = -1;
                id cb4 = nil;
                if (!AcquireMetal4SlotLocked(ctx, &slotIdx, &cb4)) return nil;
                ctx->preloadM4Slot = slotIdx;
                ctx->pendingPreloadCmd4 = cb4;
            }
            enc4 = [(id<MTL4CommandBuffer>)ctx->pendingPreloadCmd4 computeCommandEncoder];
            if (!enc4) return nil;
            if (ctx->preloadCsArgTable4) {
                [enc4 setArgumentTable:(id<MTL4ArgumentTable>)ctx->preloadCsArgTable4];
            }
            ctx->pendingPreloadEnc4 = enc4;
            ctx->m4PreloadQueueBarrierEmitted = false;
            ctx->m4PreloadBlitWrittenRanges.clear();
            ctx->m4PreloadBlitReadRanges.clear();
            ctx->m4PreloadBlitOverflow = false;
            ctx->m4PreloadEncHadDispatch = false;
            ctx->m4PreloadDispatchWrittenRanges.clear();
            ctx->m4PreloadDispatchReadRanges.clear();
            ctx->m4PreloadDispatchOverflow = false;
        }
        if (!ctx->m4PreloadQueueBarrierEmitted) {
            // pendingPreloadCmd4 executes BEFORE activeCmd4, so synchronize against all prior
            // committed queue stages (m4QueueDirtyStages, which activeCmd4 encoders never clear).
            RefreshM4CommittedDirtyStagesLocked(ctx);
            if (ctx->m4QueueDirtyStages != 0u) {
                [enc4 barrierAfterQueueStages:ToMTLStages(ctx->m4QueueDirtyStages)
                                 beforeStages:(MTLStageBlit | MTLStageDispatch)
                            visibilityOptions:MTL4VisibilityOptionDevice];
                ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
                ctx->m4BarCompQ.fetch_add(1u, std::memory_order_relaxed);
            }
            ctx->m4PreloadQueueBarrierEmitted = true;
        }
        uint32_t preRawStages = 0u;
        uint32_t preWarStages = 0u;
        bool hasPriorPreloadBlit = ctx->m4PreloadBlitOverflow ||
                                   !ctx->m4PreloadBlitWrittenRanges.empty() ||
                                   !ctx->m4PreloadBlitReadRanges.empty();
        if (hasPriorPreloadBlit) {
            bool rawWaw = ctx->m4PreloadBlitOverflow ||
                          (dstRange.resource == nullptr) ||
                          M4BlitListOverlaps(ctx->m4PreloadBlitWrittenRanges, srcRange) ||
                          M4BlitListOverlaps(ctx->m4PreloadBlitWrittenRanges, dstRange);
            if (rawWaw) {
                preRawStages |= kM4StageBlit;
            } else if (M4BlitListOverlaps(ctx->m4PreloadBlitReadRanges, dstRange)) {
                preWarStages |= kM4StageBlit;
            }
        }
        if (ctx->m4PreloadEncHadDispatch) {
            bool rawWaw = ctx->m4PreloadDispatchOverflow ||
                          (dstRange.resource == nullptr) ||
                          M4BlitListOverlaps(ctx->m4PreloadDispatchWrittenRanges, srcRange) ||
                          M4BlitListOverlaps(ctx->m4PreloadDispatchWrittenRanges, dstRange);
            if (rawWaw) {
                preRawStages |= kM4StageDispatch;
            } else if (M4BlitListOverlaps(ctx->m4PreloadDispatchReadRanges, dstRange)) {
                preWarStages |= kM4StageDispatch;
            }
        }
        uint32_t preIntraAfter = preRawStages | preWarStages;
        if (preIntraAfter != 0u) {
            MTL4VisibilityOptions preVis = (preRawStages != 0u)
                ? MTL4VisibilityOptionDevice
                : MTL4VisibilityOptionNone;
            [enc4 barrierAfterEncoderStages:ToMTLStages(preIntraAfter)
                        beforeEncoderStages:(MTLStageBlit | MTLStageDispatch)
                          visibilityOptions:preVis];
            ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
            ctx->m4BarCompIntra.fetch_add(1u, std::memory_order_relaxed);
            if (preRawStages != 0u) {
                if (ctx->m4PreloadBlitOverflow || ctx->m4PreloadDispatchOverflow || dstRange.resource == nullptr) {
                    ctx->m4CiOpq.fetch_add(1u, std::memory_order_relaxed);
                } else {
                    ctx->m4CiRaw.fetch_add(1u, std::memory_order_relaxed);
                }
            } else {
                ctx->m4CiWar.fetch_add(1u, std::memory_order_relaxed);
            }
            if ((preIntraAfter & kM4StageBlit) != 0u) {
                ctx->m4PreloadBlitReadRanges.clear();
                if ((preRawStages & kM4StageBlit) != 0u) {
                    ctx->m4PreloadBlitWrittenRanges.clear();
                    ctx->m4PreloadBlitOverflow = false;
                }
            }
            if ((preIntraAfter & kM4StageDispatch) != 0u) {
                ctx->m4PreloadDispatchReadRanges.clear();
                if ((preRawStages & kM4StageDispatch) != 0u) {
                    ctx->m4PreloadDispatchWrittenRanges.clear();
                    ctx->m4PreloadDispatchOverflow = false;
                    ctx->m4PreloadEncHadDispatch = false;
                }
            }
        }
        M4PushBlitRange(ctx->m4PreloadBlitReadRanges, ctx->m4PreloadBlitOverflow, srcRange);
        M4PushBlitRange(ctx->m4PreloadBlitWrittenRanges, ctx->m4PreloadBlitOverflow, dstRange);
        return enc4;
    }
    id<MTL4ComputeCommandEncoder> enc4 = EnsureM4ComputeEncoderLocked(ctx);
    if (!enc4) return nil;
    if (ctx->pendingPreloadCmd4 != nil) {
        dstNoQueueHazard = false;
        uint32_t preStages = ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit;
        if ((ctx->m4ActiveCoveredPreloadStages & kM4StageBlit) == 0u ||
            (ctx->m4PreloadHadDispatch && (ctx->m4ActiveCoveredPreloadStages & kM4StageDispatch) == 0u)) {
            ctx->m4PendingQueueAfterForBlit |= preStages;
        }
    }
    if (!dstNoQueueHazard && ctx->m4PendingQueueAfterForBlit != 0u) {
        if (dstPureWarQueueHazard && ctx->pendingPreloadCmd4 == nil) {
            if ((ctx->m4ActiveCoveredPreloadStages & kM4StageBlit) == 0u) {
                ctx->m4ActivePreloadBarrierSafe = false;
            }
            // Pure-WAR queue hazard: only wait for prior readers to finish before overwriting.
            // Keep dirty/pending masks intact so any subsequent RAW/WAW still gets VisibilityDevice.
            uint32_t needWar = ctx->m4PendingQueueAfterForBlit & ~ctx->m4BlitWarCoveredStages;
            if (needWar != 0u) {
                [enc4 barrierAfterQueueStages:ToMTLStages(needWar)
                                 beforeStages:MTLStageBlit
                            visibilityOptions:MTL4VisibilityOptionNone];
                ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
                ctx->m4BarCompQ.fetch_add(1u, std::memory_order_relaxed);
                ctx->m4BlitWarCoveredStages |= needWar;
            }
        } else {
            uint32_t waited = ctx->m4PendingQueueAfterForBlit;
            uint32_t preStages = ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit;
            // Coalesce Blit + Dispatch queue-stage wait once per unified MTL4ComputeCommandEncoder.
            [enc4 barrierAfterQueueStages:ToMTLStages(waited | preStages)
                             beforeStages:(MTLStageBlit | MTLStageDispatch)
                        visibilityOptions:MTL4VisibilityOptionDevice];
            ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
            ctx->m4BarCompQ.fetch_add(1u, std::memory_order_relaxed);
            ctx->m4ActiveCoveredPreloadStages |= (kM4StageBlit | kM4StageDispatch);
            ctx->m4CommittedDirtyStages &= ~waited;
            ctx->m4ActiveDirtyStages &= ~waited;
            ctx->m4PendingQueueAfterForBlit = 0u;
            ctx->m4PendingQueueAfterForDispatch &= ~waited;
            ctx->m4BlitWarCoveredStages = 0u;
        }
    } else if ((ctx->m4ActiveCoveredPreloadStages & kM4StageBlit) == 0u) {
        ctx->m4ActivePreloadBarrierSafe = false;
    }
    bool blitWritesTex = dstRange.isTexture ||
                         (dstRange.resource == nullptr) ||
                         dstMayAliasTexture;
    bool blitWritesBindlessTex = blitWritesTex &&
                                 (dstInBindless || dstRange.resource == nullptr || dstMayAliasTexture);
    bool blitReadsTex = srcRange.isTexture;
    bool canDropExplicit = !ctx->m4ComputeDispatchOpaque &&
                           !ctx->m4ComputeBlitOverflow &&
                           !ctx->inPassComputeHasUntrackedBinds &&
                           (dstRange.resource != nullptr) &&
                           !(ctx->m4ComputeDispatchReadTexOpaque && blitWritesBindlessTex) &&
                           !ctx->m4ComputeDispatchWriteTexOpaque;
    uint32_t rawStages = canDropExplicit ? 0u : ctx->m4ComputeEncExplicitBarrierAfter;
    uint32_t warStages = 0u;
    if ((ctx->m4ComputeEncDirtyStages & kM4StageDispatch) != 0u &&
        (rawStages & kM4StageDispatch) == 0u) {
        bool dispatchRawWaw = ctx->m4ComputeDispatchOpaque ||
                              (dstRange.resource == nullptr) ||
                              (ctx->m4ComputeDispatchWriteTexOpaque && (blitWritesTex || blitReadsTex)) ||
                              M4BlitListOverlaps(ctx->m4ComputeDispatchWrittenRanges, srcRange) ||
                              M4BlitListOverlaps(ctx->m4ComputeDispatchWrittenRanges, dstRange);
        if (dispatchRawWaw) {
            rawStages |= kM4StageDispatch;
        } else if ((ctx->m4ComputeDispatchReadTexOpaque && blitWritesBindlessTex) ||
                   M4BlitListOverlaps(ctx->m4ComputeDispatchReadRanges, dstRange)) {
            warStages |= kM4StageDispatch;
        }
    }
    if ((ctx->m4ComputeEncDirtyStages & kM4StageBlit) != 0u &&
        (rawStages & kM4StageBlit) == 0u) {
        bool blitRawWaw = ctx->m4ComputeBlitOverflow ||
                          (dstRange.resource == nullptr) ||
                          M4BlitListOverlaps(ctx->m4ComputeBlitWrittenRanges, srcRange) ||
                          M4BlitListOverlaps(ctx->m4ComputeBlitWrittenRanges, dstRange);
        if (blitRawWaw) {
            rawStages |= kM4StageBlit;
        } else if (M4BlitListOverlaps(ctx->m4ComputeBlitReadRanges, dstRange)) {
            warStages |= kM4StageBlit;
        }
    }
    uint32_t intraAfter = rawStages | warStages;
    if (intraAfter != 0u) {
        MTL4VisibilityOptions vis = (rawStages != 0u)
            ? MTL4VisibilityOptionDevice
            : MTL4VisibilityOptionNone;
        [enc4 barrierAfterEncoderStages:ToMTLStages(intraAfter)
                    beforeEncoderStages:(MTLStageBlit | MTLStageDispatch)
                      visibilityOptions:vis];
        ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
        ctx->m4BarCompIntra.fetch_add(1u, std::memory_order_relaxed);
        if (!canDropExplicit && ctx->m4ComputeEncExplicitBarrierAfter != 0u) {
            ctx->m4CiExp.fetch_add(1u, std::memory_order_relaxed);
        } else if (rawStages != 0u) {
            if (ctx->m4ComputeDispatchOpaque || ctx->m4ComputeBlitOverflow ||
                ctx->inPassComputeHasUntrackedBinds || dstRange.resource == nullptr ||
                ctx->m4ComputeDispatchWriteTexOpaque) {
                ctx->m4CiOpq.fetch_add(1u, std::memory_order_relaxed);
            } else {
                ctx->m4CiRaw.fetch_add(1u, std::memory_order_relaxed);
            }
        } else {
            ctx->m4CiWar.fetch_add(1u, std::memory_order_relaxed);
        }
        ctx->m4ComputeEncDirtyStages &= ~rawStages;
        ctx->m4ComputeEncExplicitBarrierAfter &= ~rawStages;
        if ((intraAfter & kM4StageBlit) != 0u) {
            ctx->m4ComputeBlitReadRanges.clear();
            ctx->m4ComputeBlitReadTexture = false;
            if ((rawStages & kM4StageBlit) != 0u) {
                ctx->m4ComputeBlitWrittenRanges.clear();
                ctx->m4ComputeBlitOverflow = false;
                ctx->m4ComputeBlitWroteTexture = false;
                ctx->m4ComputeBlitWroteBindlessTex = false;
            }
        }
        if ((intraAfter & kM4StageDispatch) != 0u) {
            ctx->m4ComputeDispatchReadRanges.clear();
            ctx->m4ComputeDispatchReadsTex = false;
            ctx->m4ComputeDispatchReadTexOpaque = false;
            if ((rawStages & kM4StageDispatch) != 0u) {
                ctx->m4ComputeDispatchWrittenRanges.clear();
                ctx->m4ComputeDispatchOpaque = false;
                ctx->m4ComputeDispatchWroteTexture = false;
                ctx->m4ComputeDispatchWroteBindlessTex = false;
                ctx->m4ComputeDispatchWriteTexOpaque = false;
            }
        }
    }
    M4PushBlitRange(ctx->m4ComputeBlitReadRanges, ctx->m4ComputeBlitOverflow, srcRange);
    M4PushBlitRange(ctx->m4ComputeBlitWrittenRanges, ctx->m4ComputeBlitOverflow, dstRange);
    if (blitWritesTex) {
        ctx->m4ComputeBlitWroteTexture = true;
    }
    if (blitWritesBindlessTex) {
        ctx->m4ComputeBlitWroteBindlessTex = true;
    }
    if (blitReadsTex) {
        ctx->m4ComputeBlitReadTexture = true;
    }
    if (!dstRange.isTexture) {
        ctx->m4ComputeEncWroteNonTexture = true;
    }
    ctx->m4ComputeEncDirtyStages |= kM4StageBlit;
    ctx->m4ComputeEncHadBlit = true;
    return enc4;
}

void PrepareM4ComputeDispatchBarrierLocked(
    DeviceContext *ctx,
    id<MTL4ComputeCommandEncoder> enc4,
    bool forceOpaque = false) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!ctx || !enc4) return;
    FlushPendingBcCopiesLocked(ctx, /*preload=*/false);
    if (ctx->pendingPreloadCmd4 != nil) {
        uint32_t preStages = ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit;
        if ((ctx->m4ActiveCoveredPreloadStages & kM4StageDispatch) == 0u ||
            (preStages & ~ctx->m4ActiveCoveredPreloadStages) != 0u) {
            ctx->m4PendingQueueAfterForDispatch |= preStages;
        }
    }
    if (ctx->m4PendingQueueAfterForDispatch != 0u) {
        uint32_t waited = ctx->m4PendingQueueAfterForDispatch;
        uint32_t preStages = ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit;
        // Coalesce Blit + Dispatch queue-stage wait once per unified MTL4ComputeCommandEncoder.
        [enc4 barrierAfterQueueStages:ToMTLStages(waited | preStages)
                         beforeStages:(MTLStageBlit | MTLStageDispatch)
                    visibilityOptions:MTL4VisibilityOptionDevice];
        ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
        ctx->m4BarCompQ.fetch_add(1u, std::memory_order_relaxed);
        ctx->m4ActiveCoveredPreloadStages |= (kM4StageBlit | kM4StageDispatch);
        ctx->m4CommittedDirtyStages &= ~waited;
        ctx->m4ActiveDirtyStages &= ~waited;
        ctx->m4PendingQueueAfterForDispatch = 0u;
        ctx->m4PendingQueueAfterForBlit &= ~waited;
        ctx->m4BlitWarCoveredStages = 0u;
    } else if ((ctx->m4ActiveCoveredPreloadStages & kM4StageDispatch) == 0u) {
        ctx->m4ActivePreloadBarrierSafe = false;
    }
    bool curOpaque = forceOpaque || ctx->m4ComputeDiscreteOpaque;
    bool curReadsTex = false;
    bool curReadTexOpaque = false;
    bool curWritesTex = false;
    bool curWritesBindlessTex = false;
    bool curWriteTexOpaque = false;
    uint32_t activeSets = ctx->m4ComputeBoundShaderSetsMask;
    for (uint32_t s = 0u; s < 12u; ++s) {
        if ((activeSets & (1u << s)) == 0u) continue;
        if (ctx->m4ComputeBoundSetOpaque[s]) {
            curOpaque = true;
        }
        if (ctx->m4ComputeBoundSetReadsTex[s]) {
            curReadsTex = true;
        }
        if (ctx->m4ComputeBoundSetReadTexOpaque[s]) {
            curReadTexOpaque = true;
        }
        if (ctx->m4ComputeBoundSetWritesTex[s]) {
            curWritesTex = true;
        }
        if (ctx->m4ComputeBoundSetWritesBindlessTex[s]) {
            curWritesBindlessTex = true;
        }
        if (ctx->m4ComputeBoundSetWriteTexOpaque[s]) {
            curWriteTexOpaque = true;
        }
    }
    bool opaqueReadConflict = (curReadTexOpaque &&
                               (ctx->m4ComputeBlitWroteBindlessTex || ctx->m4ComputeDispatchWroteBindlessTex)) ||
                              (ctx->m4ComputeDispatchReadTexOpaque &&
                               (curWritesBindlessTex || curWriteTexOpaque));
    bool canDropExplicit = !curOpaque &&
                           !ctx->m4ComputeDispatchOpaque &&
                           !ctx->m4ComputeBlitOverflow &&
                           !ctx->inPassComputeHasUntrackedBinds &&
                           !opaqueReadConflict &&
                           !curWriteTexOpaque &&
                           !ctx->m4ComputeDispatchWriteTexOpaque;
    uint32_t rawStages = canDropExplicit ? 0u : ctx->m4ComputeEncExplicitBarrierAfter;
    uint32_t warStages = 0u;
    if ((ctx->m4ComputeEncDirtyStages & kM4StageBlit) != 0u &&
        (rawStages & kM4StageBlit) == 0u) {
        bool blitRawWaw = curOpaque ||
                          ctx->m4ComputeBlitOverflow ||
                          (curReadTexOpaque && ctx->m4ComputeBlitWroteBindlessTex) ||
                          (curWriteTexOpaque && ctx->m4ComputeBlitWroteTexture);
        bool blitWarOnly = (curWriteTexOpaque && ctx->m4ComputeBlitReadTexture);
        for (uint32_t s = 0u; !blitRawWaw && s < 12u; ++s) {
            if ((activeSets & (1u << s)) == 0u) continue;
            for (const auto &r : ctx->m4ComputeBoundSetReads[s]) {
                if (M4BlitListOverlaps(ctx->m4ComputeBlitWrittenRanges, r)) {
                    blitRawWaw = true;
                    break;
                }
            }
            for (const auto &w : ctx->m4ComputeBoundSetWrites[s]) {
                if (blitRawWaw) break;
                if (M4BlitListOverlaps(ctx->m4ComputeBlitWrittenRanges, w)) {
                    blitRawWaw = true;
                    break;
                }
                if (M4BlitListOverlaps(ctx->m4ComputeBlitReadRanges, w)) {
                    blitWarOnly = true;
                }
            }
        }
        if (blitRawWaw) {
            rawStages |= kM4StageBlit;
        } else if (blitWarOnly) {
            warStages |= kM4StageBlit;
        }
    }
    if ((ctx->m4ComputeEncDirtyStages & kM4StageDispatch) != 0u &&
        (rawStages & kM4StageDispatch) == 0u) {
        bool dispRawWaw = curOpaque ||
                          ctx->m4ComputeDispatchOpaque ||
                          (curReadTexOpaque && ctx->m4ComputeDispatchWroteBindlessTex) ||
                          (curWriteTexOpaque && ctx->m4ComputeDispatchWroteTexture) ||
                          (curReadsTex && ctx->m4ComputeDispatchWriteTexOpaque);
        bool dispWarOnly = (curWritesBindlessTex && ctx->m4ComputeDispatchReadTexOpaque) ||
                           (curWriteTexOpaque && ctx->m4ComputeDispatchReadsTex);
        for (uint32_t s = 0u; !dispRawWaw && s < 12u; ++s) {
            if ((activeSets & (1u << s)) == 0u) continue;
            for (const auto &r : ctx->m4ComputeBoundSetReads[s]) {
                if (M4BlitListOverlaps(ctx->m4ComputeDispatchWrittenRanges, r)) {
                    dispRawWaw = true;
                    break;
                }
            }
            for (const auto &w : ctx->m4ComputeBoundSetWrites[s]) {
                if (dispRawWaw) break;
                if (M4BlitListOverlaps(ctx->m4ComputeDispatchWrittenRanges, w)) {
                    dispRawWaw = true;
                    break;
                }
                if (M4BlitListOverlaps(ctx->m4ComputeDispatchReadRanges, w)) {
                    dispWarOnly = true;
                }
            }
        }
        if (dispRawWaw) {
            rawStages |= kM4StageDispatch;
        } else if (dispWarOnly) {
            warStages |= kM4StageDispatch;
        }
    }
    uint32_t intraAfter = rawStages | warStages;
    if (intraAfter != 0u) {
        MTL4VisibilityOptions vis = (rawStages != 0u)
            ? MTL4VisibilityOptionDevice
            : MTL4VisibilityOptionNone;
        [enc4 barrierAfterEncoderStages:ToMTLStages(intraAfter)
                    beforeEncoderStages:(MTLStageBlit | MTLStageDispatch)
                      visibilityOptions:vis];
        ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
        ctx->m4BarCompIntra.fetch_add(1u, std::memory_order_relaxed);
        if (!canDropExplicit && ctx->m4ComputeEncExplicitBarrierAfter != 0u) {
            ctx->m4CiExp.fetch_add(1u, std::memory_order_relaxed);
        } else if (rawStages != 0u) {
            if (curOpaque || ctx->m4ComputeDispatchOpaque || ctx->m4ComputeBlitOverflow ||
                ctx->inPassComputeHasUntrackedBinds || opaqueReadConflict ||
                curWriteTexOpaque || ctx->m4ComputeDispatchWriteTexOpaque) {
                ctx->m4CiOpq.fetch_add(1u, std::memory_order_relaxed);
            } else {
                ctx->m4CiRaw.fetch_add(1u, std::memory_order_relaxed);
            }
        } else {
            ctx->m4CiWar.fetch_add(1u, std::memory_order_relaxed);
        }
        ctx->m4ComputeEncDirtyStages &= ~rawStages;
        ctx->m4ComputeEncExplicitBarrierAfter &= ~rawStages;
        if ((intraAfter & kM4StageBlit) != 0u) {
            ctx->m4ComputeBlitReadRanges.clear();
            ctx->m4ComputeBlitReadTexture = false;
            if ((rawStages & kM4StageBlit) != 0u) {
                ctx->m4ComputeBlitWrittenRanges.clear();
                ctx->m4ComputeBlitOverflow = false;
                ctx->m4ComputeBlitWroteTexture = false;
                ctx->m4ComputeBlitWroteBindlessTex = false;
            }
        }
        if ((intraAfter & kM4StageDispatch) != 0u) {
            ctx->m4ComputeDispatchReadRanges.clear();
            ctx->m4ComputeDispatchReadsTex = false;
            ctx->m4ComputeDispatchReadTexOpaque = false;
            if ((rawStages & kM4StageDispatch) != 0u) {
                ctx->m4ComputeDispatchWrittenRanges.clear();
                ctx->m4ComputeDispatchOpaque = false;
                ctx->m4ComputeDispatchWroteTexture = false;
                ctx->m4ComputeDispatchWroteBindlessTex = false;
                ctx->m4ComputeDispatchWriteTexOpaque = false;
            }
        }
    }
    if (curOpaque) {
        ctx->m4ComputeDispatchOpaque = true;
    } else {
        if (curReadsTex) {
            ctx->m4ComputeDispatchReadsTex = true;
        }
        if (curReadTexOpaque) {
            ctx->m4ComputeDispatchReadTexOpaque = true;
        }
        if (curWritesTex) {
            ctx->m4ComputeDispatchWroteTexture = true;
        }
        if (curWritesBindlessTex) {
            ctx->m4ComputeDispatchWroteBindlessTex = true;
        }
        if (curWriteTexOpaque) {
            ctx->m4ComputeDispatchWriteTexOpaque = true;
        }
        for (uint32_t s = 0u; s < 12u && !ctx->m4ComputeDispatchOpaque; ++s) {
            if ((activeSets & (1u << s)) == 0u) continue;
            for (const auto &r : ctx->m4ComputeBoundSetReads[s]) {
                M4PushBlitRange(ctx->m4ComputeDispatchReadRanges, ctx->m4ComputeDispatchOpaque, r, 256u);
            }
            for (const auto &w : ctx->m4ComputeBoundSetWrites[s]) {
                M4PushBlitRange(ctx->m4ComputeDispatchWrittenRanges, ctx->m4ComputeDispatchOpaque, w, 256u);
            }
        }
    }
    ctx->m4ComputeEncDirtyStages |= kM4StageDispatch;
    ctx->m4ComputeEncHadDispatch = true;
}

static void FlushDeferredM4RenderQueueBarrierLocked(
    DeviceContext *ctx,
    id<MTL4RenderCommandEncoder> enc4,
    bool needVertex) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!ctx || !enc4 || !ctx->m4RenderEncPendingQueueBarrier) return;
    ctx->m4RenderEncPendingQueueBarrier = false;
    RefreshM4CommittedDirtyStagesLocked(ctx);
    uint32_t dirty = ctx->m4CommittedDirtyStages | ctx->m4ActiveDirtyStages;
    bool preloadUncovered = (ctx->pendingPreloadCmd4 != nil) &&
        ((ctx->m4ActiveCoveredPreloadStages & (kM4StageVertex | kM4StageFragment)) != (kM4StageVertex | kM4StageFragment) ||
         (ctx->m4PreloadHadDispatch && !ctx->m4ActiveCoveredPreloadDispatch));
    bool needV = needVertex ||
                 ctx->m4DirtyBufferWriteStagesForVertex != 0u ||
                 preloadUncovered ||
                 (dirty != 0u && ctx->m4QueueDirtyStagesForVertex != 0u);
    uint32_t effectiveDirty = dirty | (needV ? ctx->m4QueueDirtyStagesForVertex : 0u);
    if (effectiveDirty != 0u) {
        MTLStages before = needV ? (MTLStageVertex | MTLStageFragment) : MTLStageFragment;
        uint32_t preloadStages = preloadUncovered
            ? (ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit)
            : 0u;
        uint32_t barrierAfter = effectiveDirty | preloadStages;
        [enc4 barrierAfterQueueStages:ToMTLStages(barrierAfter)
                         beforeStages:before
                    visibilityOptions:MTL4VisibilityOptionDevice];
        ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
        ctx->m4BarRenQ.fetch_add(1u, std::memory_order_relaxed);
        if ((effectiveDirty & (kM4StageVertex | kM4StageFragment)) != 0u) ctx->m4RqR.fetch_add(1u, std::memory_order_relaxed);
        if ((effectiveDirty & kM4StageDispatch) != 0u) ctx->m4RqC.fetch_add(1u, std::memory_order_relaxed);
        if ((effectiveDirty & kM4StageBlit) != 0u) ctx->m4RqB.fetch_add(1u, std::memory_order_relaxed);
        if (preloadStages != 0u) ctx->m4RqP.fetch_add(1u, std::memory_order_relaxed);
        ctx->m4ActiveCoveredPreloadStages |= needV
            ? (kM4StageVertex | kM4StageFragment)
            : kM4StageFragment;
        if (preloadUncovered && ctx->m4PreloadHadDispatch && needV) {
            ctx->m4ActiveCoveredPreloadDispatch = true;
        }
        ctx->m4CommittedDirtyStages &= ~effectiveDirty;
        ctx->m4ActiveDirtyStages &= ~effectiveDirty;
        if (needV) {
            ctx->m4QueueDirtyStagesForVertex = 0u;
            ctx->m4DirtyBufferWriteStagesForVertex = 0u;
            if (((ctx->m4CommittedDirtyStages | ctx->m4ActiveDirtyStages) &
                 (kM4StageVertex | kM4StageFragment)) == 0u) {
                // Swap so the current pass's own attachments and first-draw sampled textures stay tracked
                // while clearing prior passes' keys (even if the prior set had overflowed).
                ctx->m4DirtyRenderTexKeys.swap(ctx->m4PendingPassTexKeys);
                ctx->m4DirtyRenderTexOverflow = ctx->m4PendingPassTexOverflow;
            }
        }
    } else if ((ctx->m4ActiveCoveredPreloadStages & (kM4StageVertex | kM4StageFragment)) !=
               (kM4StageVertex | kM4StageFragment)) {
        ctx->m4ActivePreloadBarrierSafe = false;
    }
    ctx->m4PendingPassTexKeys.clear();
    ctx->m4PendingPassTexOverflow = false;
}

static inline void PrepareM4RenderDrawLocked(
    DeviceContext *ctx,
    id<MTL4RenderCommandEncoder> enc4,
    bool isIndirect = false,
    bool isClear = false) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!ctx || !enc4) return;
    if (ctx->m4RenderEncPendingQueueBarrier) {
        FlushDeferredM4RenderQueueBarrierLocked(
            ctx, enc4, !isClear && (isIndirect || ctx->boundVsReadsTextures));
    }
    if (!isClear && ctx->m4QueueDirtyStagesForVertex != 0u &&
        (isIndirect || ctx->boundVsReadsTextures || ctx->m4DirtyBufferWriteStagesForVertex != 0u)) {
        [enc4 barrierAfterQueueStages:ToMTLStages(ctx->m4QueueDirtyStagesForVertex)
                         beforeStages:MTLStageVertex
                    visibilityOptions:MTL4VisibilityOptionDevice];
        ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
        ctx->m4BarRenQ.fetch_add(1u, std::memory_order_relaxed);
        if ((ctx->m4QueueDirtyStagesForVertex & (kM4StageVertex | kM4StageFragment)) != 0u) ctx->m4RqR.fetch_add(1u, std::memory_order_relaxed);
        if ((ctx->m4QueueDirtyStagesForVertex & kM4StageDispatch) != 0u) ctx->m4RqC.fetch_add(1u, std::memory_order_relaxed);
        if ((ctx->m4QueueDirtyStagesForVertex & kM4StageBlit) != 0u) ctx->m4RqB.fetch_add(1u, std::memory_order_relaxed);
        ctx->m4QueueDirtyStagesForVertex = 0u;
        ctx->m4DirtyBufferWriteStagesForVertex = 0u;
        ctx->m4ActiveCoveredPreloadStages |= kM4StageVertex;
    }
    if (ctx->m4RenderEncPendingVertexBarrier) {
        [enc4 barrierAfterEncoderStages:MTLStageVertex
                    beforeEncoderStages:(MTLStageVertex | MTLStageFragment)
                      visibilityOptions:MTL4VisibilityOptionDevice];
        ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
        ctx->m4BarRenV.fetch_add(1u, std::memory_order_relaxed);
        ctx->m4RenderEncPendingVertexBarrier = false;
    }
    ctx->m4RenderEncHadDraw = true;
}
#endif

rbx_metal_status_t CommitActiveCommandBufferLocked(DeviceContext *ctx, bool waitCompleted) {
    EndActiveEncodersLocked(ctx);
    ctx->urgentFlushRequested.store(false, std::memory_order_release);
    ctx->flushBeforeNextRenderPass = false;
    if (ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire)) {
        if (ctx->pendingPreloadBlit) {
            [ctx->pendingPreloadBlit endEncoding];
            ctx->pendingPreloadBlit = nil;
        }
        ctx->pendingPreloadCmd = nil;
        DiscardActiveMetal4CmdsLocked(ctx);
        ctx->m4PendingPreloadTexSubres.clear();
        ctx->argRingActiveDirty = false;
        ctx->uploadRingActiveDirty = false;
        ctx->privateScratchRingActiveDirty = false;
        ctx->activeCmd = nil;
        rbx_metal::ClearActiveCmdTexturesLocked(ctx);
        return RBX_METAL_OK;
    }
    if (!ctx->dirtyFallbackTextures.empty()) {
        FlushDirtyFallbackTextureBuffersLocked(ctx);
        EndActiveEncodersLocked(ctx);
    }
#if RBX_HAS_METAL4_SDK
    bool coalescedM4Preload = false;
    int coalescedPreloadSlotIdx = -1;
    id coalescedPreloadCb4 = nil;
    uint64_t coalescedPreloadTag = 0ull;
    if (ctx->useMetal4Commands && ctx->queue4 &&
        ctx->activeCmd4 != nil && ctx->pendingPreloadCmd4 != nil &&
        ctx->activeM4Slot >= 0 && ctx->preloadM4Slot >= 0 &&
        ctx->m4ActivePreloadBarrierSafe &&
        ctx->m4ActiveWaitTickBeforeCommit == 0ull) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (ctx->pendingPreloadEnc4) {
                FlushPendingBcCopiesLocked(ctx, /*preload=*/true);
                [(id<MTL4ComputeCommandEncoder>)ctx->pendingPreloadEnc4 endEncoding];
                ctx->pendingPreloadEnc4 = nil;
            }
            ctx->m4PreloadQueueBarrierEmitted = false;
            ctx->m4PreloadBlitWrittenRanges.clear();
            ctx->m4PreloadBlitReadRanges.clear();
            ctx->m4PreloadBlitOverflow = false;
            ctx->m4PreloadEncHadDispatch = false;
            ctx->m4PreloadDispatchWrittenRanges.clear();
            ctx->m4PreloadDispatchReadRanges.clear();
            ctx->m4PreloadDispatchOverflow = false;
            ctx->m4PendingPreloadTexSubres.clear();
            coalescedPreloadSlotIdx = ctx->preloadM4Slot;
            coalescedPreloadCb4 = ctx->pendingPreloadCmd4;
            ctx->preloadM4Slot = -1;
            ctx->pendingPreloadCmd4 = nil;
            coalescedPreloadTag = ctx->pendingPreloadTag;
            if (++ctx->pendingPreloadTag == 0ull) {
                ctx->pendingPreloadTag = 1ull;
            }
            coalescedM4Preload = true;
        }
    }
    if (!coalescedM4Preload) {
        FlushPendingPreloadLocked(ctx, false);
    }
#else
    FlushPendingPreloadLocked(ctx, false);
#endif
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands && ctx->queue4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (!ctx->activeCmd4) {
                if (waitCompleted) {
                    uint64_t targetTick = std::max(ctx->lastSubmittedM4Tick, ctx->lastPreloadM4Tick);
                    id<MTLSharedEvent> ev4 = (id<MTLSharedEvent>)ctx->timelineEvent4;
                    if (targetTick > 0ull && ev4 && Metal4CompletedTickLocked(ctx) < targetTick) {
                        [ev4 waitUntilSignaledValue:targetTick timeoutMS:5000];
                    }
                    if (ctx->lastPreloadM4Tick > 0ull && Metal4CompletedTickLocked(ctx) >= ctx->lastPreloadM4Tick) {
                        if (ctx->lastPreloadCmdTag > ctx->completedPreloadTag) {
                            ctx->completedPreloadTag = ctx->lastPreloadCmdTag;
                        }
                        AdvanceCompletedPreloadTag(ctx->asyncState, ctx->lastPreloadCmdTag);
                        ctx->lastPreloadM4Tick = 0ull;
                        ctx->lastPreloadCmdTag = 0ull;
                    }
                    if (ctx->lastSubmittedCmdSeq > 0ull && Metal4CompletedTickLocked(ctx) >= ctx->lastSubmittedM4Tick) {
                        AdvanceCompletedSeq(ctx->asyncState, ctx->lastSubmittedCmdSeq);
                        ctx->lastSubmittedM4Tick = 0ull;
                        ctx->lastSubmittedCmdSeq = 0ull;
                    }
                    if (ctx->sharedEvent) {
                        uint64_t targetSync = ctx->lastSubmittedSync.load(std::memory_order_acquire);
                        if (targetSync > 0ull && [ctx->sharedEvent signaledValue] < targetSync) {
                            [ctx->sharedEvent waitUntilSignaledValue:targetSync timeoutMS:5000];
                            AdvanceCompletedSync(ctx->asyncState, [ctx->sharedEvent signaledValue]);
                        }
                    }
                }
                return RBX_METAL_OK;
            }
            // CommitActiveOrSlotM4Locked commits residency immediately before [q4 commit:].
            DrainDeferredRetirementsLocked(ctx, false);

            int slotIdx = ctx->activeM4Slot;
            id cb4 = ctx->activeCmd4;
            uint64_t waitBeforeTick = ctx->m4ActiveWaitTickBeforeCommit;
            uint32_t activeStages = ctx->m4ActiveDirtyStages;
            uint32_t coveredPreloadStages = ctx->m4ActiveCoveredPreloadStages;
            ctx->activeM4Slot = -1;
            ctx->activeCmd4 = nil;
            rbx_metal::ClearActiveCmdTexturesLocked(ctx);
            ctx->m4ActiveWaitTickBeforeCommit = 0ull;
            ctx->m4ActiveDirtyStages = 0u;
            ctx->m4ActiveCoveredPreloadStages = 0u;
            ctx->m4ActiveCoveredPreloadDispatch = false;
            ctx->m4ActivePreloadBarrierSafe = true;
            ctx->m4DirtyRenderTexKeys.clear();
            ctx->m4DirtyRenderTexOverflow = false;
            ctx->m4PendingPassTexKeys.clear();
            ctx->m4PendingPassTexOverflow = false;

            uint64_t cmdSeq = ctx->lastCommittedCmdSeq.fetch_add(1u, std::memory_order_acq_rel) + 1u;
            uint64_t signalVal = ctx->pendingSignalSync;
            ctx->pendingSignalSync = 0ull;

            bool noSem = false;
            uint64_t m4Tick = 0ull;
            rbx_metal_status_t st = CommitActiveOrSlotM4Locked(
                ctx, slotIdx, cb4, cmdSeq, signalVal,
                coalescedM4Preload ? coalescedPreloadTag : 0ull,
                nil, 0ull, nil, noSem,
                coalescedM4Preload ? "m4Cmd+Preload" : "m4Cmd",
                &m4Tick,
                coalescedM4Preload ? 0ull : waitBeforeTick,
                coalescedPreloadSlotIdx,
                coalescedPreloadCb4);
            if (st != RBX_METAL_OK) {
                return st;
            }
            rbx_metal::StampQueriesOnCommitLocked(ctx, cmdSeq, m4Tick);
            uint32_t preloadStages = ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit;
            if (coalescedM4Preload) {
                ctx->m4PreloadHadDispatch = false;
                if ((coveredPreloadStages & kM4StageVertex) == 0u) {
                    ctx->m4QueueDirtyStagesForVertex |= preloadStages;
                    ctx->m4DirtyBufferWriteStagesForVertex |= preloadStages;
                }
            }
            uint32_t committedStages = coalescedM4Preload ? (activeStages | preloadStages) : activeStages;
            if (waitBeforeTick > 0ull && !coalescedM4Preload) {
                ctx->m4CommittedDirtyStages = committedStages;
                ctx->m4QueueDirtyStages = committedStages;
            } else {
                ctx->m4CommittedDirtyStages |= committedStages;
                ctx->m4QueueDirtyStages |= committedStages;
            }
            if (coalescedM4Preload) {
                ctx->lastPreloadM4Tick = m4Tick;
                ctx->lastPreloadCmdTag = coalescedPreloadTag;
            }
            ctx->lastSubmittedM4Tick = m4Tick;
            ctx->lastSubmittedCmdSeq = cmdSeq;
            if (waitCompleted && m4Tick > 0ull) {
                id<MTLSharedEvent> ev4 = (id<MTLSharedEvent>)ctx->timelineEvent4;
                if (ev4 && Metal4CompletedTickLocked(ctx) < m4Tick) {
                    auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(5);
                    while (Metal4CompletedTickLocked(ctx) < m4Tick &&
                           std::chrono::steady_clock::now() < deadline) {
                        [ev4 waitUntilSignaledValue:m4Tick timeoutMS:100];
                    }
                }
                if (Metal4CompletedTickLocked(ctx) >= ctx->m4TimelineSeq.load(std::memory_order_acquire)) {
                    ctx->m4CommittedDirtyStages = 0u;
                    ctx->m4QueueDirtyStages = 0u;
                    ctx->m4QueueDirtyStagesForVertex = 0u;
                    ctx->m4DirtyBufferWriteStagesForVertex = 0u;
                }
                AdvanceCompletedSeq(ctx->asyncState, cmdSeq);
                AdvanceCompletedSync(ctx->asyncState, signalVal);
                if (ctx->lastSubmittedM4Tick == m4Tick) {
                    ctx->lastSubmittedM4Tick = 0ull;
                    ctx->lastSubmittedCmdSeq = 0ull;
                }
            }
            MaybeFallbackMetal4ToMetal3Locked(ctx);
            UpdatePeakAllocated(ctx);
            return RBX_METAL_OK;
        }
    }
#endif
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
    rbx_metal::ClearActiveCmdTexturesLocked(ctx);
    ctx->lastPreloadCmd = nil; // Serial queue order guarantees preloads finish before activeCmd
    ctx->lastPreloadCmdTag = 0ull;

    uint64_t cmdSeq = ctx->lastCommittedCmdSeq.fetch_add(1u, std::memory_order_acq_rel) + 1u;
    NoteRingChunksCommittedLocked(ctx, cmdSeq);
    rbx_metal::StampQueriesOnCommitLocked(ctx, cmdSeq, 0ull);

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
            if (completed.status == MTLCommandBufferStatusCompleted) {
                const CFTimeInterval s = completed.GPUStartTime;
                const CFTimeInterval e = completed.GPUEndTime;
                if (e > s && s > 0.0) {
                    const double dt = e - s;
                    if (dt > 1e-5 && dt < 0.5) {
                        state->frameGpuAccumNs.fetch_add(static_cast<uint64_t>(dt * 1.0e9),
                                                         std::memory_order_relaxed);
                    }
                }
            }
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
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands && ctx->queue4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (ctx->pendingPreloadEnc4) {
                FlushPendingBcCopiesLocked(ctx, /*preload=*/true);
                [(id<MTL4ComputeCommandEncoder>)ctx->pendingPreloadEnc4 endEncoding];
                ctx->pendingPreloadEnc4 = nil;
            }
            ctx->m4PreloadQueueBarrierEmitted = false;
            ctx->m4PreloadBlitWrittenRanges.clear();
            ctx->m4PreloadBlitReadRanges.clear();
            ctx->m4PreloadBlitOverflow = false;
            ctx->m4PreloadEncHadDispatch = false;
            ctx->m4PreloadDispatchWrittenRanges.clear();
            ctx->m4PreloadDispatchReadRanges.clear();
            ctx->m4PreloadDispatchOverflow = false;
            ctx->m4PendingPreloadTexSubres.clear();
            uint32_t preStages = ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit;
            ctx->m4PreloadHadDispatch = false;
            if (ctx->pendingPreloadCmd4) {
                int slotIdx = ctx->preloadM4Slot;
                id cb4 = ctx->pendingPreloadCmd4;
                ctx->preloadM4Slot = -1;
                ctx->pendingPreloadCmd4 = nil;
                uint64_t flushedTag = ctx->pendingPreloadTag;
                if (++ctx->pendingPreloadTag == 0ull) {
                    ctx->pendingPreloadTag = 1ull;
                }
                bool noSem = false;
                uint64_t m4Tick = 0ull;
                CommitActiveOrSlotM4Locked(
                    ctx, slotIdx, cb4, 0ull, 0ull, flushedTag, nil, 0ull, nil, noSem, "m4Preload", &m4Tick);
                ctx->lastPreloadM4Tick = m4Tick;
                ctx->lastPreloadCmdTag = flushedTag;
                // Preload waited on m4QueueDirtyStages and ran Blit (and possibly BC Dispatch); keep prior dirty stages in
                // the mask so subsequent CBs without waitForEvent never rely on barrier transitivity.
                ctx->m4CommittedDirtyStages |= preStages;
                ctx->m4QueueDirtyStages |= preStages;
                ctx->m4QueueDirtyStagesForVertex |= preStages;
                ctx->m4DirtyBufferWriteStagesForVertex |= preStages;
                // If activeCmd4 was already open when preload flushed, its encoders did not observe
                // preload's blit; enforce strict queue ordering via waitForEvent before activeCmd4 commits.
                if (ctx->activeCmd4 != nil && m4Tick > 0ull) {
                    ctx->m4ActiveWaitTickBeforeCommit = std::max(ctx->m4ActiveWaitTickBeforeCommit, m4Tick);
                }
            }
            return;
        }
    }
#endif
    if (ctx->pendingPreloadBlit) {
        [ctx->pendingPreloadBlit endEncoding];
        ctx->pendingPreloadBlit = nil;
    }
    if (ctx->pendingPreloadCmd) {
        id<MTLCommandBuffer> preloadCmd = ctx->pendingPreloadCmd;
        ctx->pendingPreloadCmd = nil;
        ctx->m4PendingPreloadTexSubres.clear();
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

rbx_metal_status_t WaitLastSubmittedWorkUnlocked(
    std::unique_lock<std::mutex> &lk,
    DeviceContext *ctx,
    const char *origin) {
    if (!ctx) return RBX_METAL_OK;
    if (ctx->useMetal4Commands) {
        uint64_t targetTick = ctx->lastSubmittedM4Tick;
        uint64_t waitSeq = ctx->lastSubmittedCmdSeq;
        if (targetTick > 0ull) {
            Metal4WaitTickUnlocked(lk, ctx, targetTick);
            if (waitSeq > 0ull) {
                AdvanceCompletedSeq(ctx->asyncState, waitSeq);
            }
            if (ctx->lastSubmittedM4Tick == targetTick) {
                ctx->lastSubmittedM4Tick = 0ull;
                ctx->lastSubmittedCmdSeq = 0ull;
            }
        }
        return RBX_METAL_OK;
    }
    if (ctx->lastSubmittedCmd) {
        id<MTLCommandBuffer> waitCmd = ctx->lastSubmittedCmd;
        return WaitCommandBufferUnlocked(lk, ctx, waitCmd, origin);
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t WaitLastPreloadWorkUnlocked(
    std::unique_lock<std::mutex> &lk,
    DeviceContext *ctx,
    const char *origin) {
    if (!ctx) return RBX_METAL_OK;
    if (ctx->useMetal4Commands) {
        uint64_t targetTick = ctx->lastPreloadM4Tick;
        uint64_t waitTag = ctx->lastPreloadCmdTag;
        if (targetTick > 0ull) {
            Metal4WaitTickUnlocked(lk, ctx, targetTick);
            if (waitTag > ctx->completedPreloadTag) {
                ctx->completedPreloadTag = waitTag;
            }
            AdvanceCompletedPreloadTag(ctx->asyncState, waitTag);
            if (ctx->lastPreloadM4Tick == targetTick) {
                ctx->lastPreloadM4Tick = 0ull;
                ctx->lastPreloadCmdTag = 0ull;
            }
        }
        return RBX_METAL_OK;
    }
    if (ctx->lastPreloadCmd) {
        id<MTLCommandBuffer> preCmd = ctx->lastPreloadCmd;
        return WaitCommandBufferUnlocked(lk, ctx, preCmd, origin);
    }
    return RBX_METAL_OK;
}

#if RBX_HAS_METAL4_SDK
static id<MTL4RenderCommandEncoder> OpenRenderEncoderOnCb4Locked(
    DeviceContext *ctx,
    id<MTL4CommandBuffer> cb4,
    MTLRenderPassDescriptor *rp,
    bool useVisibilityBuffer,
    bool emitQueueBarrier,
    bool clearOnlyPass = false,
    bool isDedicated = false,
    bool deferQueueBarrier = false) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if (!ctx || !cb4 || !rp) return nil;
    MTL4RenderPassDescriptor *d4 = (MTL4RenderPassDescriptor *)ctx->cachedRpDesc4;
    if (!d4) {
        d4 = [[MTL4RenderPassDescriptor alloc] init];
    }
    for (NSUInteger i = 0; i < 8; ++i) {
        MTLRenderPassColorAttachmentDescriptor *sc = rp.colorAttachments[i];
        MTLRenderPassColorAttachmentDescriptor *dc = d4.colorAttachments[i];
        if (!sc || !sc.texture) {
            if (dc.texture != nil || dc.resolveTexture != nil) {
                dc.texture = nil;
                dc.resolveTexture = nil;
                dc.level = 0;
                dc.slice = 0;
                dc.depthPlane = 0;
                dc.loadAction = MTLLoadActionDontCare;
                dc.storeAction = MTLStoreActionDontCare;
            }
            continue;
        }
        dc.texture = sc.texture;
        dc.level = sc.level;
        dc.slice = sc.slice;
        dc.depthPlane = sc.depthPlane;
        dc.resolveTexture = sc.resolveTexture;
        dc.resolveLevel = sc.resolveLevel;
        dc.resolveSlice = sc.resolveSlice;
        dc.loadAction = sc.loadAction;
        dc.storeAction = sc.storeAction;
        dc.clearColor = sc.clearColor;
    }
    MTLRenderPassDepthAttachmentDescriptor *dd = d4.depthAttachment;
    if (rp.depthAttachment && rp.depthAttachment.texture) {
        MTLRenderPassDepthAttachmentDescriptor *sd = rp.depthAttachment;
        dd.texture = sd.texture;
        dd.level = sd.level;
        dd.slice = sd.slice;
        dd.loadAction = sd.loadAction;
        dd.storeAction = sd.storeAction;
        dd.clearDepth = sd.clearDepth;
    } else if (dd.texture != nil) {
        dd.texture = nil;
        dd.level = 0;
        dd.slice = 0;
        dd.loadAction = MTLLoadActionDontCare;
        dd.storeAction = MTLStoreActionDontCare;
    }
    MTLRenderPassStencilAttachmentDescriptor *ds = d4.stencilAttachment;
    if (rp.stencilAttachment && rp.stencilAttachment.texture) {
        MTLRenderPassStencilAttachmentDescriptor *ss = rp.stencilAttachment;
        ds.texture = ss.texture;
        ds.level = ss.level;
        ds.slice = ss.slice;
        ds.loadAction = ss.loadAction;
        ds.storeAction = ss.storeAction;
        ds.clearStencil = ss.clearStencil;
    } else if (ds.texture != nil) {
        ds.texture = nil;
        ds.level = 0;
        ds.slice = 0;
        ds.loadAction = MTLLoadActionDontCare;
        ds.storeAction = MTLStoreActionDontCare;
    }
    d4.visibilityResultBuffer = (useVisibilityBuffer && ctx->visibilityBuffer) ? ctx->visibilityBuffer : nil;
    d4.renderTargetWidth = rp.renderTargetWidth;
    d4.renderTargetHeight = rp.renderTargetHeight;
    d4.renderTargetArrayLength = rp.renderTargetArrayLength;
    d4.defaultRasterSampleCount = rp.defaultRasterSampleCount;

    id<MTL4RenderCommandEncoder> enc4 = [cb4 renderCommandEncoderWithDescriptor:d4];

    // Immediately scrub texture/buffer references from the reusable descriptor.
    d4.renderTargetWidth = 0;
    d4.renderTargetHeight = 0;
    d4.renderTargetArrayLength = 0;
    d4.defaultRasterSampleCount = 0;
    for (NSUInteger i = 0; i < 8; ++i) {
        MTLRenderPassColorAttachmentDescriptor *dc = d4.colorAttachments[i];
        if (dc.texture != nil) dc.texture = nil;
        if (dc.resolveTexture != nil) dc.resolveTexture = nil;
    }
    if (dd.texture != nil) dd.texture = nil;
    if (ds.texture != nil) ds.texture = nil;
    if (d4.visibilityResultBuffer != nil) d4.visibilityResultBuffer = nil;

    if (!enc4) return nil;
    if (ctx->vsArgTable4) {
        [enc4 setArgumentTable:(id<MTL4ArgumentTable>)ctx->vsArgTable4 atStages:MTLRenderStageVertex];
    }
    if (ctx->fsArgTable4) {
        [enc4 setArgumentTable:(id<MTL4ArgumentTable>)ctx->fsArgTable4 atStages:MTLRenderStageFragment];
    }
    if (emitQueueBarrier && deferQueueBarrier && !isDedicated && !clearOnlyPass) {
        ctx->m4RenderEncPendingQueueBarrier = true;
        ctx->m4PendingPassTexKeys.clear();
        ctx->m4PendingPassTexOverflow = false;
    } else if (emitQueueBarrier) {
        if (!isDedicated) {
            ctx->m4RenderEncPendingQueueBarrier = false;
            ctx->m4PendingPassTexKeys.clear();
            ctx->m4PendingPassTexOverflow = false;
        }
        RefreshM4CommittedDirtyStagesLocked(ctx);
        uint32_t dirty = isDedicated
            ? ctx->m4QueueDirtyStages
            : (ctx->m4CommittedDirtyStages | ctx->m4ActiveDirtyStages);
        bool preloadUncovered = !isDedicated && (ctx->pendingPreloadCmd4 != nil) &&
            ((ctx->m4ActiveCoveredPreloadStages & (kM4StageVertex | kM4StageFragment)) != (kM4StageVertex | kM4StageFragment) ||
             (ctx->m4PreloadHadDispatch && !ctx->m4ActiveCoveredPreloadDispatch));
        bool needVertexUpfront = !clearOnlyPass &&
                                 (isDedicated ||
                                  ctx->m4DirtyBufferWriteStagesForVertex != 0u ||
                                  preloadUncovered ||
                                  (dirty != 0u && ctx->m4QueueDirtyStagesForVertex != 0u));
        uint32_t effectiveDirty = dirty | (needVertexUpfront ? ctx->m4QueueDirtyStagesForVertex : 0u);
        bool skipDisjointClear = clearOnlyPass && !isDedicated && !preloadUncovered &&
                                 ((dirty & (kM4StageDispatch | kM4StageBlit)) == 0u) &&
                                 ((ctx->m4CommittedDirtyStages & (kM4StageVertex | kM4StageFragment)) == 0u) &&
                                 !ClearPassAttachmentsConflictLocked(ctx, rp);
        if (skipDisjointClear) {
            // Attachment root keys are disjoint from every prior render target / sampled RT in
            // this command buffer, with no pending compute/blit/preload or cross-CB render work.
            // Keep m4ActiveDirtyStages intact so subsequent draw passes still synchronize cleanly.
        } else if (effectiveDirty != 0u) {
            MTLStages before = needVertexUpfront ? (MTLStageVertex | MTLStageFragment) : MTLStageFragment;
            uint32_t preloadStages = preloadUncovered
                ? (ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit)
                : 0u;
            uint32_t barrierAfter = isDedicated ? effectiveDirty : (effectiveDirty | preloadStages);
            [enc4 barrierAfterQueueStages:ToMTLStages(barrierAfter)
                             beforeStages:before
                        visibilityOptions:MTL4VisibilityOptionDevice];
            ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
            ctx->m4BarRenQ.fetch_add(1u, std::memory_order_relaxed);
            if (!isDedicated) {
                if ((effectiveDirty & (kM4StageVertex | kM4StageFragment)) != 0u) ctx->m4RqR.fetch_add(1u, std::memory_order_relaxed);
                if ((effectiveDirty & kM4StageDispatch) != 0u) ctx->m4RqC.fetch_add(1u, std::memory_order_relaxed);
                if ((effectiveDirty & kM4StageBlit) != 0u) ctx->m4RqB.fetch_add(1u, std::memory_order_relaxed);
                if (preloadStages != 0u) ctx->m4RqP.fetch_add(1u, std::memory_order_relaxed);
                ctx->m4ActiveCoveredPreloadStages |= needVertexUpfront
                    ? (kM4StageVertex | kM4StageFragment)
                    : kM4StageFragment;
                if (preloadUncovered && ctx->m4PreloadHadDispatch && needVertexUpfront) {
                    ctx->m4ActiveCoveredPreloadDispatch = true;
                }
                ctx->m4CommittedDirtyStages &= ~effectiveDirty;
                ctx->m4ActiveDirtyStages &= ~effectiveDirty;
                if (needVertexUpfront) {
                    ctx->m4QueueDirtyStagesForVertex = 0u;
                    ctx->m4DirtyBufferWriteStagesForVertex = 0u;
                }
                if (needVertexUpfront &&
                    ((ctx->m4CommittedDirtyStages | ctx->m4ActiveDirtyStages) &
                     (kM4StageVertex | kM4StageFragment)) == 0u) {
                    ctx->m4DirtyRenderTexKeys.clear();
                    ctx->m4DirtyRenderTexOverflow = false;
                }
            }
        } else if (!isDedicated) {
            if ((!clearOnlyPass && (ctx->m4ActiveCoveredPreloadStages & (kM4StageVertex | kM4StageFragment)) != (kM4StageVertex | kM4StageFragment)) ||
                (clearOnlyPass && (ctx->m4ActiveCoveredPreloadStages & kM4StageFragment) == 0u)) {
                ctx->m4ActivePreloadBarrierSafe = false;
            }
        }
    } else if (!isDedicated) {
        ctx->m4RenderEncPendingQueueBarrier = false;
        ctx->m4PendingPassTexKeys.clear();
        ctx->m4PendingPassTexOverflow = false;
        ctx->m4ActivePreloadBarrierSafe = false;
    }
    if (!isDedicated) {
        RecordRenderPassAttachmentsDirtyLocked(ctx, rp);
    }
    return enc4;
}
#endif

id OpenRenderEncoderFromM3DescLocked(
    DeviceContext *ctx,
    MTLRenderPassDescriptor *rp,
    bool useVisibilityBuffer,
    bool persistentPass,
    bool clearOnlyPass) {
    if (!ctx || !rp) return nil;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (!EnsureActiveCommandBufferLocked(ctx) || !ctx->activeCmd4) return nil;
            id<MTL4RenderCommandEncoder> enc4 = OpenRenderEncoderOnCb4Locked(
                ctx, (id<MTL4CommandBuffer>)ctx->activeCmd4, rp, useVisibilityBuffer,
                /*emitQueueBarrier=*/true, clearOnlyPass, /*isDedicated=*/false,
                /*deferQueueBarrier=*/(persistentPass && !clearOnlyPass));
            if (enc4 && persistentPass) {
                ctx->renderEnc4 = enc4;
                ctx->m4RenderEncHadDraw = false;
                ctx->m4RenderEncWroteBuffer =
                    !ctx->activeRenderWriteBuffers[0].empty() ||
                    !ctx->activeRenderWriteBuffers[1].empty() ||
                    ctx->inPassHasUntrackedStageBinds;
                ctx->m4RenderEncPendingVertexBarrier = false;
            } else if (!enc4) {
                ctx->m4RenderEncPendingQueueBarrier = false;
                ctx->m4PendingPassTexKeys.clear();
                ctx->m4PendingPassTexOverflow = false;
            }
            return enc4;
        }
    }
#endif
    id<MTLCommandBuffer> cmd = EnsureCommandBufferLocked(ctx);
    if (!cmd) return nil;
    if (useVisibilityBuffer && ctx->visibilityBuffer) {
        rp.visibilityResultBuffer = ctx->visibilityBuffer;
    }
    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
    if (enc && persistentPass) {
        ctx->renderEnc = enc;
    }
    return enc;
}

void EndOneShotRenderEncoderLocked(DeviceContext *ctx, id enc, bool clearOnlyPass) {
    if (!ctx || !enc) return;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            [(id<MTL4RenderCommandEncoder>)enc endEncoding];
            uint32_t stages = clearOnlyPass
                ? kM4StageFragment
                : (kM4StageVertex | kM4StageFragment);
            ctx->m4ActiveDirtyStages |= stages;
            ctx->m4QueueDirtyStagesForVertex |= stages;
            return;
        }
    }
#endif
    [(id<MTLRenderCommandEncoder>)enc endEncoding];
}

bool CopyInlineToArgRingLocked(
    DeviceContext *ctx,
    const void *data,
    uint64_t size,
    uint64_t *outGpuAddr) {
    if (!ctx || !data || size == 0ull || !outGpuAddr) return false;
    __unsafe_unretained id<MTLBuffer> ringBuf = nil;
    uint64_t ringOff = 0ull;
    if (!AllocateArgSpaceLocked(ctx, size, 16ull, &ringBuf, &ringOff) || !ringBuf) {
        return false;
    }
    uint8_t *base = (ringBuf == ctx->argRingActive && ctx->argRingActivePtr)
        ? ctx->argRingActivePtr
        : static_cast<uint8_t *>([ringBuf contents]);
    std::memcpy(base + ringOff, data, static_cast<size_t>(size));
    uint64_t baseAddr = (ringBuf == ctx->argRingActive && ctx->argRingActiveGpuAddr != 0ull)
        ? ctx->argRingActiveGpuAddr
        : static_cast<uint64_t>([ringBuf gpuAddress]);
    *outGpuAddr = baseAddr + ringOff;
    return true;
}

rbx_metal_status_t CommitMetal4PresentLocked(
    DeviceContext *ctx,
    id<CAMetalDrawable> drawable,
    id<MTLTexture> srcTex,
    id<MTLSamplerState> samp,
    id<MTLRenderPipelineState> pso,
    uint32_t dw,
    uint32_t dh,
    const void *uniforms,
    uint64_t uniformsSize,
    uint64_t targetPresentNs,
    dispatch_semaphore_t frameSem,
    bool &acquiredInFlightSem,
    uint64_t cmdSeq,
    uint64_t signalVal) {
#if RBX_HAS_METAL4_SDK
    if (!ctx || !ctx->useMetal4Commands || !ctx->queue4 || !drawable) {
        return RBX_METAL_ERR_INTERNAL;
    }
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (!EnsureActiveCommandBufferLocked(ctx) || !ctx->activeCmd4 || ctx->activeM4Slot < 0) {
            return RBX_METAL_ERR_INTERNAL;
        }
        int slotIdx = ctx->activeM4Slot;
        id<MTL4CommandBuffer> cb4 = (id<MTL4CommandBuffer>)ctx->activeCmd4;
        uint64_t waitBeforeTick = ctx->m4ActiveWaitTickBeforeCommit;
        ctx->activeM4Slot = -1;
        ctx->activeCmd4 = nil;
        rbx_metal::ClearActiveCmdTexturesLocked(ctx);
        ctx->m4ActiveWaitTickBeforeCommit = 0ull;
        ctx->m4ActiveCoveredPreloadStages = 0u;
        ctx->m4ActiveCoveredPreloadDispatch = false;
        ctx->m4ActivePreloadBarrierSafe = true;
        ctx->m4DirtyRenderTexKeys.clear();
        ctx->m4DirtyRenderTexOverflow = false;
        ctx->m4PendingPassTexKeys.clear();
        ctx->m4PendingPassTexOverflow = false;

        id presentTsHeap = nil;
        std::shared_ptr<std::atomic<bool>> presentTsBusy;
        bool presentTsHasStart = false;
        uint64_t presentTsFreq = 0ull;
        const uint64_t presentCfgKey =
            (static_cast<uint64_t>(dw & 0xFFFFu)) |
            (static_cast<uint64_t>(dh & 0xFFFFu) << 16) |
            (static_cast<uint64_t>(ctx->presentUpscalerMode & 0x3u) << 32) |
            (static_cast<uint64_t>((ctx->metalFxScaler != nil && ctx->metalFxOutTex != nil) ? 1u : 0u) << 34) |
            (1ull << 35);

        if (pso && srcTex && uniforms && uniformsSize > 0ull) {
            uint64_t uAddr = 0ull;
            if (!CopyInlineToArgRingLocked(ctx, uniforms, uniformsSize, &uAddr)) {
                DiscardMetal4SlotLocked(ctx, slotIdx);
                ctx->m4ActiveDirtyStages = 0u;
                return RBX_METAL_ERR_OOM;
            }
            if (slotIdx >= 0 && static_cast<size_t>(slotIdx) < ctx->m4Slots.size() &&
                ctx->m4TimestampFreq > 0ull) {
                auto &slot = ctx->m4Slots[static_cast<size_t>(slotIdx)];
                if (slot.tsHeap && slot.tsBusy && !slot.tsBusy->load(std::memory_order_acquire)) {
                    if (!slot.tsStartStamped) {
                        [(id<MTL4CounterHeap>)slot.tsHeap invalidateCounterRange:NSMakeRange(0, 3)];
                    }
                    [cb4 writeTimestampIntoHeap:(id<MTL4CounterHeap>)slot.tsHeap atIndex:1];
                    presentTsHeap = slot.tsHeap;
                    presentTsBusy = slot.tsBusy;
                    presentTsHasStart = slot.tsStartStamped;
                    presentTsFreq = ctx->m4TimestampFreq;
                }
            }
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = drawable.texture;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
            id<MTL4RenderCommandEncoder> enc4 = OpenRenderEncoderOnCb4Locked(
                ctx, cb4, rp, /*useVisibilityBuffer=*/false, /*emitQueueBarrier=*/true,
                /*clearOnlyPass=*/false, /*isDedicated=*/false);
            if (!enc4) {
                DiscardMetal4SlotLocked(ctx, slotIdx);
                ctx->m4ActiveDirtyStages = 0u;
                return RBX_METAL_ERR_INTERNAL;
            }
            MTLViewport vp{0.0, 0.0, static_cast<double>(dw), static_cast<double>(dh), 0.0, 1.0};
            [enc4 setViewport:vp];
            [enc4 setRenderPipelineState:pso];
            [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setAddress:uAddr atIndex:0];
            [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setTexture:[srcTex gpuResourceID] atIndex:0];
            if (samp) {
                [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setSamplerState:[samp gpuResourceID] atIndex:0];
            }
            [enc4 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc4 endEncoding];
            if (presentTsHeap) {
                [cb4 writeTimestampIntoHeap:(id<MTL4CounterHeap>)presentTsHeap atIndex:2];
            }
            ctx->m4ActiveDirtyStages |= kM4StageFragment;
        }

        uint32_t activeStages = ctx->m4ActiveDirtyStages;
        ctx->m4ActiveDirtyStages = 0u;
        uint64_t m4Tick = 0ull;
        rbx_metal_status_t st = CommitActiveOrSlotM4Locked(
            ctx, slotIdx, cb4, cmdSeq, signalVal, 0ull,
            pso ? drawable : nil,
            targetPresentNs, frameSem, acquiredInFlightSem, "m4Present", &m4Tick, waitBeforeTick,
            -1, nil,
            /*isPresent=*/(pso != nil),
            presentTsHeap, presentTsHasStart, presentTsFreq, presentTsBusy, presentCfgKey);
        if (st == RBX_METAL_OK) {
            rbx_metal::StampQueriesOnCommitLocked(ctx, cmdSeq, m4Tick);
            if (waitBeforeTick > 0ull) {
                ctx->m4CommittedDirtyStages = activeStages;
                ctx->m4QueueDirtyStages = activeStages;
            } else {
                ctx->m4CommittedDirtyStages |= activeStages;
                ctx->m4QueueDirtyStages |= activeStages;
            }
            ctx->lastSubmittedM4Tick = m4Tick;
            ctx->lastSubmittedCmdSeq = cmdSeq;
        }
        return pso ? st : RBX_METAL_ERR_INTERNAL;
    }
#else
    (void)ctx; (void)drawable; (void)srcTex; (void)samp; (void)pso;
    (void)dw; (void)dh; (void)uniforms; (void)uniformsSize;
    (void)targetPresentNs; (void)frameSem; (void)acquiredInFlightSem;
    (void)cmdSeq; (void)signalVal;
#endif
    return RBX_METAL_ERR_UNSUPPORTED;
}

bool EncodeMetal4ClearProbeLocked(
    DeviceContext *ctx,
    CAMetalLayer *layer,
    float r,
    float g,
    float b,
    float a) {
#if RBX_HAS_METAL4_SDK
    if (!ctx || !ctx->useMetal4Commands || !ctx->queue4 || !layer) return false;
    if (@available(iOS 26.0, macOS 26.0, *)) {
        AttachLayerResidencyToQueue4Locked(ctx, layer);
        id<CAMetalDrawable> drawable = [layer nextDrawable];
        if (!drawable) return false;
        int slotIdx = -1;
        id cb4Raw = nil;
        if (!AcquireMetal4SlotLocked(ctx, &slotIdx, &cb4Raw) || !cb4Raw) return false;
        id<MTL4CommandBuffer> cb4 = (id<MTL4CommandBuffer>)cb4Raw;
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = drawable.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(r, g, b, a);
        id<MTL4RenderCommandEncoder> enc4 = OpenRenderEncoderOnCb4Locked(ctx, cb4, rp, false, false);
        if (!enc4) {
            DiscardMetal4SlotLocked(ctx, slotIdx);
            return false;
        }
        [enc4 endEncoding];
        bool noSem = false;
        uint64_t m4Tick = 0ull;
        rbx_metal_status_t st = CommitActiveOrSlotM4Locked(
            ctx, slotIdx, cb4, 0ull, 0ull, 0ull, drawable, 0ull, nil, noSem, "m4ClearProbe", &m4Tick);
        if (st != RBX_METAL_OK) return false;
        id<MTLSharedEvent> ev4 = (id<MTLSharedEvent>)ctx->timelineEvent4;
        if (ev4 && m4Tick > 0ull) {
            [ev4 waitUntilSignaledValue:m4Tick timeoutMS:5000];
        }
        return true;
    }
#else
    (void)ctx; (void)layer; (void)r; (void)g; (void)b; (void)a;
#endif
    return false;
}

bool EncodeCopyBufferLocked(
    DeviceContext *ctx,
    bool preload,
    id<MTLBuffer> src,
    uint64_t srcOffset,
    id<MTLBuffer> dst,
    uint64_t dstOffset,
    uint64_t size,
    bool dstMayAliasTexture,
    bool srcIsImmutableStaging,
    bool dstNoQueueHazard,
    bool dstPureWarQueueHazard) {
    if (!ctx || !src || !dst || size == 0ull) return false;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            M4BlitRange srcRange = srcIsImmutableStaging ? M4BlitRange{} : MakeM4BufferRange(src, srcOffset, size);
            id<MTL4ComputeCommandEncoder> enc4 = PrepareM4BlitEncoderLocked(
                ctx, preload, srcRange, MakeM4BufferRange(dst, dstOffset, size),
                dstMayAliasTexture, dstNoQueueHazard, dstPureWarQueueHazard, /*dstInBindless=*/false);
            if (!enc4) return false;
            [enc4 copyFromBuffer:src
                    sourceOffset:static_cast<NSUInteger>(srcOffset)
                        toBuffer:dst
               destinationOffset:static_cast<NSUInteger>(dstOffset)
                            size:static_cast<NSUInteger>(size)];
            return true;
        }
    }
#else
    (void)dstMayAliasTexture;
    (void)srcIsImmutableStaging;
    (void)dstNoQueueHazard;
#endif
    id<MTLBlitCommandEncoder> blit = preload ? EnsurePreloadBlitEncoderLocked(ctx) : EnsureBlitEncoderLocked(ctx);
    if (!blit) return false;
    [blit copyFromBuffer:src
            sourceOffset:static_cast<NSUInteger>(srcOffset)
                toBuffer:dst
       destinationOffset:static_cast<NSUInteger>(dstOffset)
                    size:static_cast<NSUInteger>(size)];
    return true;
}

bool EncodeFillBufferLocked(
    DeviceContext *ctx,
    id<MTLBuffer> dst,
    uint64_t offset,
    uint64_t size,
    uint8_t value,
    bool dstMayAliasTexture) {
    if (!ctx || !dst || size == 0ull) return false;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            id<MTL4ComputeCommandEncoder> enc4 = PrepareM4BlitEncoderLocked(
                ctx, /*preload=*/false, M4BlitRange{}, MakeM4BufferRange(dst, offset, size), dstMayAliasTexture);
            if (!enc4) return false;
            [enc4 fillBuffer:dst
                       range:NSMakeRange(static_cast<NSUInteger>(offset), static_cast<NSUInteger>(size))
                       value:value];
            return true;
        }
    }
#else
    (void)dstMayAliasTexture;
#endif
    id<MTLBlitCommandEncoder> blit = EnsureBlitEncoderLocked(ctx);
    if (!blit) return false;
    [blit fillBuffer:dst
               range:NSMakeRange(static_cast<NSUInteger>(offset), static_cast<NSUInteger>(size))
               value:value];
    return true;
}

bool EncodeCopyBufferToTextureLocked(
    DeviceContext *ctx,
    bool preload,
    id<MTLBuffer> src,
    uint64_t srcOffset,
    NSUInteger sourceBytesPerRow,
    NSUInteger sourceBytesPerImage,
    MTLSize sourceSize,
    id<MTLTexture> dst,
    NSUInteger dstSlice,
    NSUInteger dstLevel,
    MTLOrigin dstOrigin,
    MTLBlitOption options,
    bool srcIsImmutableStaging,
    uint64_t srcByteSizeOverride,
    bool dstInBindless,
    uint64_t dstTexHandle) {
    if (!ctx || !src || !dst) return false;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (!ctx->m4FlushingBcCopies) {
                auto &bcQ = preload ? ctx->m4PendingPreloadBcCopies : ctx->m4PendingBcCopies;
                if (!bcQ.empty()) {
                    FlushPendingBcCopiesLocked(ctx, preload);
                }
            }
            M4BlitRange srcRange{};
            if (!srcIsImmutableStaging) {
                uint64_t copyBytes = (srcByteSizeOverride > 0ull)
                    ? srcByteSizeOverride
                    : ((sourceBytesPerImage > 0u)
                        ? static_cast<uint64_t>(sourceBytesPerImage) * std::max<uint64_t>(1ull, static_cast<uint64_t>(sourceSize.depth))
                        : static_cast<uint64_t>(sourceBytesPerRow) * std::max<uint64_t>(1ull, static_cast<uint64_t>(sourceSize.height)) *
                              std::max<uint64_t>(1ull, static_cast<uint64_t>(sourceSize.depth)));
                srcRange = MakeM4BufferRange(src, srcOffset, copyBytes);
            }
            bool dstNoQueueHazard = false;
            bool dstPureWarQueueHazard = false;
            if (!preload && srcIsImmutableStaging && dstTexHandle != 0ull && ctx->pendingPreloadCmd4 == nil) {
                auto dit = ctx->textures.find(dstTexHandle);
                if (dit != ctx->textures.end()) {
                    bool everBound = dit->second.everBoundToGpu;
                    bool unsafeAliasOrImage = (dit->second.sourceBufferHandle != 0u) ||
                                              (dit->second.isAlias != 0u) ||
                                              dit->second.everInBindlessImage;
                    uint64_t lastWriteSeq = dit->second.lastWriteCmdSeq;
                    uint32_t lastWriteTag = dit->second.lastActiveWriteTag;
                    if (dit->second.parentTexHandle != 0ull) {
                        auto pit = ctx->textures.find(dit->second.parentTexHandle);
                        if (pit != ctx->textures.end()) {
                            everBound = everBound || pit->second.everBoundToGpu;
                            unsafeAliasOrImage = unsafeAliasOrImage ||
                                                 (pit->second.sourceBufferHandle != 0u) ||
                                                 (pit->second.isAlias != 0u) ||
                                                 pit->second.everInBindlessImage;
                            lastWriteSeq = std::max(lastWriteSeq, pit->second.lastWriteCmdSeq);
                            if (pit->second.lastActiveWriteTag == ctx->activeCmdTag) {
                                lastWriteTag = ctx->activeCmdTag;
                            }
                        }
                    }
                    uint64_t completedSeq = ctx->asyncState
                        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                        : 0ull;
                    if (!unsafeAliasOrImage) {
                        if (!everBound && !dstInBindless && lastWriteSeq == 0ull && lastWriteTag != ctx->activeCmdTag) {
                            dstNoQueueHazard = true;
                        } else if (lastWriteTag != ctx->activeCmdTag &&
                                   (lastWriteSeq == 0ull || lastWriteSeq <= completedSeq)) {
                            dstPureWarQueueHazard = true;
                        }
                    }
                }
            }
            id<MTL4ComputeCommandEncoder> enc4 = PrepareM4BlitEncoderLocked(
                ctx,
                preload,
                srcRange,
                MakeM4TextureRangeLocked(dst, dstLevel, dstSlice),
                /*dstMayAliasTexture=*/false,
                dstNoQueueHazard,
                dstPureWarQueueHazard,
                dstInBindless);
            if (!enc4) return false;
            [enc4 copyFromBuffer:src
                    sourceOffset:static_cast<NSUInteger>(srcOffset)
               sourceBytesPerRow:sourceBytesPerRow
             sourceBytesPerImage:sourceBytesPerImage
                      sourceSize:sourceSize
                       toTexture:dst
                destinationSlice:dstSlice
                destinationLevel:dstLevel
               destinationOrigin:dstOrigin
                         options:options];
            return true;
        }
    }
#else
    (void)srcIsImmutableStaging;
    (void)srcByteSizeOverride;
#endif
    id<MTLBlitCommandEncoder> blit = preload ? EnsurePreloadBlitEncoderLocked(ctx) : EnsureBlitEncoderLocked(ctx);
    if (!blit) return false;
    [blit copyFromBuffer:src
            sourceOffset:static_cast<NSUInteger>(srcOffset)
       sourceBytesPerRow:sourceBytesPerRow
     sourceBytesPerImage:sourceBytesPerImage
              sourceSize:sourceSize
               toTexture:dst
        destinationSlice:dstSlice
        destinationLevel:dstLevel
       destinationOrigin:dstOrigin
                 options:options];
    return true;
}

bool EncodeCopyTextureToBufferLocked(
    DeviceContext *ctx,
    id<MTLTexture> src,
    NSUInteger srcSlice,
    NSUInteger srcLevel,
    MTLOrigin srcOrigin,
    MTLSize srcSize,
    id<MTLBuffer> dst,
    uint64_t dstOffset,
    NSUInteger dstBytesPerRow,
    NSUInteger dstBytesPerImage,
    MTLBlitOption options) {
    if (!ctx || !src || !dst) return false;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (!ctx->m4PendingBcCopies.empty()) {
                FlushPendingBcCopiesLocked(ctx, /*preload=*/false);
            }
            uint64_t copyBytes = (dstBytesPerImage > 0u)
                ? static_cast<uint64_t>(dstBytesPerImage) * std::max<uint64_t>(1ull, static_cast<uint64_t>(srcSize.depth))
                : static_cast<uint64_t>(dstBytesPerRow) * std::max<uint64_t>(1ull, static_cast<uint64_t>(srcSize.height)) *
                      std::max<uint64_t>(1ull, static_cast<uint64_t>(srcSize.depth));
            id<MTL4ComputeCommandEncoder> enc4 = PrepareM4BlitEncoderLocked(
                ctx,
                /*preload=*/false,
                MakeM4TextureRangeLocked(src, srcLevel, srcSlice),
                MakeM4BufferRange(dst, dstOffset, copyBytes));
            if (!enc4) return false;
            [enc4 copyFromTexture:src
                      sourceSlice:srcSlice
                      sourceLevel:srcLevel
                     sourceOrigin:srcOrigin
                       sourceSize:srcSize
                         toBuffer:dst
                destinationOffset:static_cast<NSUInteger>(dstOffset)
           destinationBytesPerRow:dstBytesPerRow
         destinationBytesPerImage:dstBytesPerImage
                          options:options];
            return true;
        }
    }
#endif
    id<MTLBlitCommandEncoder> blit = EnsureBlitEncoderLocked(ctx);
    if (!blit) return false;
    [blit copyFromTexture:src
              sourceSlice:srcSlice
              sourceLevel:srcLevel
             sourceOrigin:srcOrigin
               sourceSize:srcSize
                 toBuffer:dst
        destinationOffset:static_cast<NSUInteger>(dstOffset)
   destinationBytesPerRow:dstBytesPerRow
 destinationBytesPerImage:dstBytesPerImage
                  options:options];
    return true;
}

bool EncodeCopyTextureToTextureLocked(
    DeviceContext *ctx,
    id<MTLTexture> src,
    NSUInteger srcSlice,
    NSUInteger srcLevel,
    MTLOrigin srcOrigin,
    MTLSize srcSize,
    id<MTLTexture> dst,
    NSUInteger dstSlice,
    NSUInteger dstLevel,
    MTLOrigin dstOrigin,
    bool dstInBindless) {
    if (!ctx || !src || !dst) return false;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (!ctx->m4PendingBcCopies.empty()) {
                FlushPendingBcCopiesLocked(ctx, /*preload=*/false);
            }
            id<MTL4ComputeCommandEncoder> enc4 = PrepareM4BlitEncoderLocked(
                ctx,
                /*preload=*/false,
                MakeM4TextureRangeLocked(src, srcLevel, srcSlice),
                MakeM4TextureRangeLocked(dst, dstLevel, dstSlice),
                /*dstMayAliasTexture=*/false,
                /*dstNoQueueHazard=*/false,
                /*dstPureWarQueueHazard=*/false,
                dstInBindless);
            if (!enc4) return false;
            [enc4 copyFromTexture:src
                      sourceSlice:srcSlice
                      sourceLevel:srcLevel
                     sourceOrigin:srcOrigin
                       sourceSize:srcSize
                        toTexture:dst
                 destinationSlice:dstSlice
                 destinationLevel:dstLevel
                destinationOrigin:dstOrigin];
            return true;
        }
    }
#endif
    id<MTLBlitCommandEncoder> blit = EnsureBlitEncoderLocked(ctx);
    if (!blit) return false;
    [blit copyFromTexture:src
              sourceSlice:srcSlice
              sourceLevel:srcLevel
             sourceOrigin:srcOrigin
               sourceSize:srcSize
                toTexture:dst
         destinationSlice:dstSlice
         destinationLevel:dstLevel
        destinationOrigin:dstOrigin];
    return true;
}

void FlushPendingBcCopiesLocked(DeviceContext *ctx, bool preload) {
    if (!ctx || ctx->m4FlushingBcCopies) return;
    auto &q = preload ? ctx->m4PendingPreloadBcCopies : ctx->m4PendingBcCopies;
    if (q.empty()) return;
    struct BcFlushGuard {
        bool &flag;
        ~BcFlushGuard() { flag = false; }
    } guard{ctx->m4FlushingBcCopies};
    ctx->m4FlushingBcCopies = true;
    std::vector<PendingBcTexCopy> items;
    items.swap(q);
    for (const auto &it : items) {
        if (!it.srcBuf || !it.dstTex) continue;
        EncodeCopyBufferToTextureLocked(
            ctx,
            preload,
            it.srcBuf,
            it.srcOff,
            it.bpr,
            it.bpi,
            it.size,
            it.dstTex,
            it.dstSlice,
            it.dstLevel,
            it.dstOrigin,
            MTLBlitOptionNone,
            /*srcIsImmutableStaging=*/false,
            /*srcByteSizeOverride=*/it.srcBytes,
            it.dstInBindless);
    }
}

bool EncodeInternalComputeDispatchLocked(
    DeviceContext *ctx,
    id<MTLComputePipelineState> pso,
    id<MTLBuffer> b0,
    uint64_t off0,
    id<MTLBuffer> b1,
    uint64_t off1,
    const void *uniforms,
    uint64_t uniformsSize,
    uint32_t uniformSlot,
    id<MTLTexture> t0,
    id<MTLTexture> t1,
    MTLSize gridThreads,
    MTLSize tgSize,
    uint64_t b0Size,
    uint64_t b1Size,
    bool b0IsImmutableStaging,
    bool preload) {
    if (!ctx || !pso) return false;
    if (preload && !ctx->useMetal4Commands) return false;
    (void)b0Size;
    (void)b1Size;
    (void)b0IsImmutableStaging;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (preload) {
                if (t0 || t1 || !b0 || !b1 || b0Size == 0ull || b1Size == 0ull || !ctx->preloadCsArgTable4) {
                    return false;
                }
                if (ctx->uploadRingActive) {
                    ctx->uploadRingActivePreloadTag = std::max(ctx->uploadRingActivePreloadTag, ctx->pendingPreloadTag);
                }
                if (ctx->privateScratchRingActive) {
                    ctx->privateScratchRingActivePreloadTag = std::max(ctx->privateScratchRingActivePreloadTag, ctx->pendingPreloadTag);
                }
                id<MTL4ComputeCommandEncoder> enc4 = (id<MTL4ComputeCommandEncoder>)ctx->pendingPreloadEnc4;
                if (!enc4) {
                    if (!ctx->pendingPreloadCmd4) {
                        int slotIdx = -1;
                        id cb4 = nil;
                        if (!AcquireMetal4SlotLocked(ctx, &slotIdx, &cb4)) return false;
                        ctx->preloadM4Slot = slotIdx;
                        ctx->pendingPreloadCmd4 = cb4;
                    }
                    enc4 = [(id<MTL4CommandBuffer>)ctx->pendingPreloadCmd4 computeCommandEncoder];
                    if (!enc4) return false;
                    [enc4 setArgumentTable:(id<MTL4ArgumentTable>)ctx->preloadCsArgTable4];
                    ctx->pendingPreloadEnc4 = enc4;
                    ctx->m4PreloadQueueBarrierEmitted = false;
                    ctx->m4PreloadBlitWrittenRanges.clear();
                    ctx->m4PreloadBlitReadRanges.clear();
                    ctx->m4PreloadBlitOverflow = false;
                    ctx->m4PreloadEncHadDispatch = false;
                    ctx->m4PreloadDispatchWrittenRanges.clear();
                    ctx->m4PreloadDispatchReadRanges.clear();
                    ctx->m4PreloadDispatchOverflow = false;
                }
                if (!ctx->m4PreloadQueueBarrierEmitted) {
                    RefreshM4CommittedDirtyStagesLocked(ctx);
                    if (ctx->m4QueueDirtyStages != 0u) {
                        [enc4 barrierAfterQueueStages:ToMTLStages(ctx->m4QueueDirtyStages)
                                         beforeStages:(MTLStageBlit | MTLStageDispatch)
                                    visibilityOptions:MTL4VisibilityOptionDevice];
                        ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
                        ctx->m4BarCompQ.fetch_add(1u, std::memory_order_relaxed);
                    }
                    ctx->m4PreloadQueueBarrierEmitted = true;
                }
                M4BlitRange r0 = MakeM4BufferRange(b0, off0, b0Size);
                M4BlitRange r1 = MakeM4BufferRange(b1, off1, b1Size);
                uint32_t preRawStages = 0u;
                uint32_t preWarStages = 0u;
                bool hasPriorPreloadBlit = ctx->m4PreloadBlitOverflow ||
                                           !ctx->m4PreloadBlitWrittenRanges.empty() ||
                                           !ctx->m4PreloadBlitReadRanges.empty();
                if (hasPriorPreloadBlit) {
                    bool blitRaw = ctx->m4PreloadBlitOverflow ||
                                   (!b0IsImmutableStaging && M4BlitListOverlaps(ctx->m4PreloadBlitWrittenRanges, r0)) ||
                                   M4BlitListOverlaps(ctx->m4PreloadBlitWrittenRanges, r1);
                    if (blitRaw) {
                        preRawStages |= kM4StageBlit;
                    } else if (M4BlitListOverlaps(ctx->m4PreloadBlitReadRanges, r1)) {
                        preWarStages |= kM4StageBlit;
                    }
                }
                if (ctx->m4PreloadEncHadDispatch) {
                    bool dispRaw = ctx->m4PreloadDispatchOverflow ||
                                   (!b0IsImmutableStaging && M4BlitListOverlaps(ctx->m4PreloadDispatchWrittenRanges, r0)) ||
                                   M4BlitListOverlaps(ctx->m4PreloadDispatchWrittenRanges, r1);
                    if (dispRaw) {
                        preRawStages |= kM4StageDispatch;
                    } else if (M4BlitListOverlaps(ctx->m4PreloadDispatchReadRanges, r1)) {
                        preWarStages |= kM4StageDispatch;
                    }
                }
                uint32_t preIntraAfter = preRawStages | preWarStages;
                if (preIntraAfter != 0u) {
                    MTL4VisibilityOptions preVis = (preRawStages != 0u)
                        ? MTL4VisibilityOptionDevice
                        : MTL4VisibilityOptionNone;
                    [enc4 barrierAfterEncoderStages:ToMTLStages(preIntraAfter)
                                beforeEncoderStages:(MTLStageBlit | MTLStageDispatch)
                                  visibilityOptions:preVis];
                    ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
                    ctx->m4BarCompIntra.fetch_add(1u, std::memory_order_relaxed);
                    if ((preIntraAfter & kM4StageBlit) != 0u) {
                        ctx->m4PreloadBlitReadRanges.clear();
                        if ((preRawStages & kM4StageBlit) != 0u) {
                            ctx->m4PreloadBlitWrittenRanges.clear();
                            ctx->m4PreloadBlitOverflow = false;
                        }
                    }
                    if ((preIntraAfter & kM4StageDispatch) != 0u) {
                        ctx->m4PreloadDispatchReadRanges.clear();
                        if ((preRawStages & kM4StageDispatch) != 0u) {
                            ctx->m4PreloadDispatchWrittenRanges.clear();
                            ctx->m4PreloadDispatchOverflow = false;
                            ctx->m4PreloadEncHadDispatch = false;
                        }
                    }
                }
                if (!b0IsImmutableStaging) {
                    M4PushBlitRange(ctx->m4PreloadDispatchReadRanges, ctx->m4PreloadDispatchOverflow, r0, 256u);
                }
                M4PushBlitRange(ctx->m4PreloadDispatchWrittenRanges, ctx->m4PreloadDispatchOverflow, r1, 256u);
                if (!ctx->m4PreloadHadDispatch) {
                    ctx->m4ActiveCoveredPreloadStages = 0u;
                    ctx->m4ActiveCoveredPreloadDispatch = false;
                }
                ctx->m4PreloadEncHadDispatch = true;
                ctx->m4PreloadHadDispatch = true;
                id<MTL4ArgumentTable> tbl = (id<MTL4ArgumentTable>)ctx->preloadCsArgTable4;
                [enc4 setComputePipelineState:pso];
                [tbl setAddress:(static_cast<uint64_t>([b0 gpuAddress]) + off0) atIndex:0];
                [tbl setAddress:(static_cast<uint64_t>([b1 gpuAddress]) + off1) atIndex:1];
                if (uniforms && uniformsSize > 0ull) {
                    __unsafe_unretained id<MTLBuffer> uBuf = nil;
                    uint64_t uOff = 0ull;
                    if (!AllocateUploadSpaceLocked(ctx, uniformsSize, 16ull, &uBuf, &uOff) || !uBuf) {
                        return false;
                    }
                    if (ctx->uploadRingActive) {
                        ctx->uploadRingActivePreloadTag = std::max(ctx->uploadRingActivePreloadTag, ctx->pendingPreloadTag);
                    }
                    uint8_t *uBase = (uBuf == ctx->uploadRingActive && ctx->uploadRingActivePtr)
                        ? ctx->uploadRingActivePtr
                        : static_cast<uint8_t *>([uBuf contents]);
                    std::memcpy(uBase + uOff, uniforms, static_cast<size_t>(uniformsSize));
                    uint64_t uBaseGpu = (uBuf == ctx->uploadRingActive && ctx->uploadRingActiveGpuAddr != 0ull)
                        ? ctx->uploadRingActiveGpuAddr
                        : static_cast<uint64_t>([uBuf gpuAddress]);
                    [tbl setAddress:(uBaseGpu + uOff) atIndex:uniformSlot];
                }
                NSUInteger gx = (gridThreads.width + tgSize.width - 1u) / std::max<NSUInteger>(1u, tgSize.width);
                NSUInteger gy = (gridThreads.height + tgSize.height - 1u) / std::max<NSUInteger>(1u, tgSize.height);
                NSUInteger gz = (gridThreads.depth + tgSize.depth - 1u) / std::max<NSUInteger>(1u, tgSize.depth);
                [enc4 dispatchThreadgroups:MTLSizeMake(gx, gy, gz) threadsPerThreadgroup:tgSize];
                return true;
            }
            id<MTL4ComputeCommandEncoder> enc4 = EnsureM4ComputeEncoderLocked(ctx);
            if (!enc4 || !ctx->csArgTable4) return false;
            bool exactBufTracked = (!t0 && !t1 && b0 && b1 && b0Size > 0ull && b1Size > 0ull);
            if (exactBufTracked) {
                if (ctx->pendingPreloadCmd4 != nil) {
                    uint32_t preStages = ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit;
                    if ((ctx->m4ActiveCoveredPreloadStages & kM4StageDispatch) == 0u ||
                        (preStages & ~ctx->m4ActiveCoveredPreloadStages) != 0u) {
                        ctx->m4PendingQueueAfterForDispatch |= preStages;
                    }
                }
                if (ctx->m4PendingQueueAfterForDispatch != 0u) {
                    uint32_t waited = ctx->m4PendingQueueAfterForDispatch;
                    uint32_t preStages = ctx->m4PreloadHadDispatch ? (kM4StageBlit | kM4StageDispatch) : kM4StageBlit;
                    [enc4 barrierAfterQueueStages:ToMTLStages(waited | preStages)
                                     beforeStages:(MTLStageBlit | MTLStageDispatch)
                                visibilityOptions:MTL4VisibilityOptionDevice];
                    ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
                    ctx->m4BarCompQ.fetch_add(1u, std::memory_order_relaxed);
                    ctx->m4ActiveCoveredPreloadStages |= (kM4StageBlit | kM4StageDispatch);
                    ctx->m4CommittedDirtyStages &= ~waited;
                    ctx->m4ActiveDirtyStages &= ~waited;
                    ctx->m4PendingQueueAfterForDispatch = 0u;
                    ctx->m4PendingQueueAfterForBlit &= ~waited;
                    ctx->m4BlitWarCoveredStages = 0u;
                } else if ((ctx->m4ActiveCoveredPreloadStages & kM4StageDispatch) == 0u) {
                    ctx->m4ActivePreloadBarrierSafe = false;
                }
                M4BlitRange r0 = MakeM4BufferRange(b0, off0, b0Size);
                M4BlitRange r1 = MakeM4BufferRange(b1, off1, b1Size);
                uint32_t rawStages = ctx->m4ComputeEncExplicitBarrierAfter;
                uint32_t warStages = 0u;
                if ((ctx->m4ComputeEncDirtyStages & kM4StageBlit) != 0u &&
                    (rawStages & kM4StageBlit) == 0u) {
                    bool blitRaw = ctx->m4ComputeBlitOverflow ||
                                   (!b0IsImmutableStaging && M4BlitListOverlaps(ctx->m4ComputeBlitWrittenRanges, r0)) ||
                                   M4BlitListOverlaps(ctx->m4ComputeBlitWrittenRanges, r1);
                    if (blitRaw) {
                        rawStages |= kM4StageBlit;
                    } else if (M4BlitListOverlaps(ctx->m4ComputeBlitReadRanges, r1)) {
                        warStages |= kM4StageBlit;
                    }
                }
                if ((ctx->m4ComputeEncDirtyStages & kM4StageDispatch) != 0u &&
                    (rawStages & kM4StageDispatch) == 0u) {
                    bool dispRaw = ctx->m4ComputeDispatchOpaque ||
                                   (!b0IsImmutableStaging && M4BlitListOverlaps(ctx->m4ComputeDispatchWrittenRanges, r0)) ||
                                   M4BlitListOverlaps(ctx->m4ComputeDispatchWrittenRanges, r1);
                    if (dispRaw) {
                        rawStages |= kM4StageDispatch;
                    } else if (M4BlitListOverlaps(ctx->m4ComputeDispatchReadRanges, r1)) {
                        warStages |= kM4StageDispatch;
                    }
                }
                uint32_t intraAfter = rawStages | warStages;
                if (intraAfter != 0u) {
                    MTL4VisibilityOptions vis = (rawStages != 0u)
                        ? MTL4VisibilityOptionDevice
                        : MTL4VisibilityOptionNone;
                    [enc4 barrierAfterEncoderStages:ToMTLStages(intraAfter)
                                beforeEncoderStages:(MTLStageBlit | MTLStageDispatch)
                                  visibilityOptions:vis];
                    ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
                    ctx->m4BarCompIntra.fetch_add(1u, std::memory_order_relaxed);
                    if (ctx->m4ComputeEncExplicitBarrierAfter != 0u) {
                        ctx->m4CiExp.fetch_add(1u, std::memory_order_relaxed);
                    } else if (rawStages != 0u) {
                        if (ctx->m4ComputeBlitOverflow || ctx->m4ComputeDispatchOpaque) {
                            ctx->m4CiOpq.fetch_add(1u, std::memory_order_relaxed);
                        } else {
                            ctx->m4CiRaw.fetch_add(1u, std::memory_order_relaxed);
                        }
                    } else {
                        ctx->m4CiWar.fetch_add(1u, std::memory_order_relaxed);
                    }
                    ctx->m4ComputeEncDirtyStages &= ~rawStages;
                    ctx->m4ComputeEncExplicitBarrierAfter &= ~rawStages;
                    if ((intraAfter & kM4StageBlit) != 0u) {
                        ctx->m4ComputeBlitReadRanges.clear();
                        ctx->m4ComputeBlitReadTexture = false;
                        if ((rawStages & kM4StageBlit) != 0u) {
                            ctx->m4ComputeBlitWrittenRanges.clear();
                            ctx->m4ComputeBlitOverflow = false;
                            ctx->m4ComputeBlitWroteTexture = false;
                            ctx->m4ComputeBlitWroteBindlessTex = false;
                        }
                    }
                    if ((intraAfter & kM4StageDispatch) != 0u) {
                        ctx->m4ComputeDispatchReadRanges.clear();
                        ctx->m4ComputeDispatchReadsTex = false;
                        ctx->m4ComputeDispatchReadTexOpaque = false;
                        if ((rawStages & kM4StageDispatch) != 0u) {
                            ctx->m4ComputeDispatchWrittenRanges.clear();
                            ctx->m4ComputeDispatchOpaque = false;
                            ctx->m4ComputeDispatchWroteTexture = false;
                            ctx->m4ComputeDispatchWroteBindlessTex = false;
                            ctx->m4ComputeDispatchWriteTexOpaque = false;
                        }
                    }
                }
                if (!b0IsImmutableStaging) {
                    M4PushBlitRange(ctx->m4ComputeDispatchReadRanges, ctx->m4ComputeDispatchOpaque, r0, 256u);
                }
                M4PushBlitRange(ctx->m4ComputeDispatchWrittenRanges, ctx->m4ComputeDispatchOpaque, r1, 256u);
                ctx->m4ComputeEncDirtyStages |= kM4StageDispatch;
                ctx->m4ComputeEncHadDispatch = true;
            } else {
                PrepareM4ComputeDispatchBarrierLocked(ctx, enc4, /*forceOpaque=*/true);
            }
            id<MTL4ArgumentTable> tbl = (id<MTL4ArgumentTable>)ctx->csArgTable4;
            [enc4 setComputePipelineState:pso];
            if (b0) [tbl setAddress:(static_cast<uint64_t>([b0 gpuAddress]) + off0) atIndex:0];
            if (b1) [tbl setAddress:(static_cast<uint64_t>([b1 gpuAddress]) + off1) atIndex:1];
            if (uniforms && uniformsSize > 0ull) {
                uint64_t uAddr = 0ull;
                if (!CopyInlineToArgRingLocked(ctx, uniforms, uniformsSize, &uAddr)) return false;
                [tbl setAddress:uAddr atIndex:uniformSlot];
            }
            if (t0) [tbl setTexture:[t0 gpuResourceID] atIndex:0];
            if (t1) [tbl setTexture:[t1 gpuResourceID] atIndex:1];
            NSUInteger gx = (gridThreads.width + tgSize.width - 1u) / std::max<NSUInteger>(1u, tgSize.width);
            NSUInteger gy = (gridThreads.height + tgSize.height - 1u) / std::max<NSUInteger>(1u, tgSize.height);
            NSUInteger gz = (gridThreads.depth + tgSize.depth - 1u) / std::max<NSUInteger>(1u, tgSize.depth);
            [enc4 dispatchThreadgroups:MTLSizeMake(gx, gy, gz) threadsPerThreadgroup:tgSize];
            ctx->boundComputePso = nil;
            ctx->boundComputeBufMask = 0u;
            ctx->m4BoundCsAddrMask = 0u;
            ctx->m4ComputeBoundPsoHandle = 0ull;
            if (!exactBufTracked) {
                ctx->m4ComputeDiscreteOpaque = true;
            }
            ctx->computeEncEpoch++;
            return true;
        }
    }
#endif
    id<MTLComputeCommandEncoder> enc = EnsureComputeEncoderLocked(ctx);
    if (!enc) return false;
    [enc setComputePipelineState:pso];
    if (b0) [enc setBuffer:b0 offset:static_cast<NSUInteger>(off0) atIndex:0];
    if (b1) [enc setBuffer:b1 offset:static_cast<NSUInteger>(off1) atIndex:1];
    if (uniforms && uniformsSize > 0ull) {
        [enc setBytes:uniforms length:static_cast<NSUInteger>(uniformsSize) atIndex:uniformSlot];
    }
    if (t0) [enc setTexture:t0 atIndex:0];
    if (t1) [enc setTexture:t1 atIndex:1];
    NSUInteger gx = (gridThreads.width + tgSize.width - 1u) / std::max<NSUInteger>(1u, tgSize.width);
    NSUInteger gy = (gridThreads.height + tgSize.height - 1u) / std::max<NSUInteger>(1u, tgSize.height);
    NSUInteger gz = (gridThreads.depth + tgSize.depth - 1u) / std::max<NSUInteger>(1u, tgSize.depth);
    [enc dispatchThreadgroups:MTLSizeMake(gx, gy, gz) threadsPerThreadgroup:tgSize];
    ctx->boundComputePso = nil;
    ctx->boundComputeBufMask = 0u;
    ctx->computeEncEpoch++;
    return true;
}

rbx_metal_status_t EncodeDedicatedReadbackCopyBufferUnlocked(
    std::unique_lock<std::mutex> &lk,
    DeviceContext *ctx,
    id<MTLBuffer> srcBuf,
    uint64_t offset,
    id<MTLBuffer> staging,
    uint64_t size) {
    if (!ctx || !srcBuf || !staging || size == 0ull) return RBX_METAL_ERR_INTERNAL;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands && ctx->queue4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            int slotIdx = -1;
            id cb4Raw = nil;
            if (!AcquireMetal4SlotLocked(ctx, &slotIdx, &cb4Raw) || !cb4Raw) {
                return RBX_METAL_ERR_INTERNAL;
            }
            id<MTL4CommandBuffer> cb4 = (id<MTL4CommandBuffer>)cb4Raw;
            id<MTL4ComputeCommandEncoder> enc4 = [cb4 computeCommandEncoder];
            if (!enc4) {
                DiscardMetal4SlotLocked(ctx, slotIdx);
                return RBX_METAL_ERR_INTERNAL;
            }
            RefreshM4CommittedDirtyStagesLocked(ctx);
            if (ctx->m4QueueDirtyStages != 0u) {
                [enc4 barrierAfterQueueStages:ToMTLStages(ctx->m4QueueDirtyStages)
                                 beforeStages:MTLStageBlit
                            visibilityOptions:MTL4VisibilityOptionDevice];
                ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
                ctx->m4BarCompQ.fetch_add(1u, std::memory_order_relaxed);
            }
            [enc4 copyFromBuffer:srcBuf
                    sourceOffset:static_cast<NSUInteger>(offset)
                        toBuffer:staging
               destinationOffset:0
                            size:static_cast<NSUInteger>(size)];
            [enc4 endEncoding];
            bool noSem = false;
            uint64_t m4Tick = 0ull;
            rbx_metal_status_t st = CommitActiveOrSlotM4Locked(
                ctx, slotIdx, cb4, 0ull, 0ull, 0ull, nil, 0ull, nil, noSem, "m4BufferRead", &m4Tick);
            if (st != RBX_METAL_OK) return st;
            ctx->m4CommittedDirtyStages |= kM4StageBlit;
            ctx->m4QueueDirtyStages |= kM4StageBlit;
            Metal4WaitTickUnlocked(lk, ctx, m4Tick);
            return RBX_METAL_OK;
        }
    }
#endif
    if (!ctx->queue) return RBX_METAL_ERR_INTERNAL;
    id<MTLCommandBuffer> readCmd = [ctx->queue commandBuffer];
    if (!readCmd) return RBX_METAL_ERR_INTERNAL;
    id<MTLBlitCommandEncoder> blit = [readCmd blitCommandEncoder];
    if (!blit) return RBX_METAL_ERR_INTERNAL;
    [blit copyFromBuffer:srcBuf
            sourceOffset:static_cast<NSUInteger>(offset)
                toBuffer:staging
       destinationOffset:0
                    size:static_cast<NSUInteger>(size)];
    [blit endEncoding];
    [readCmd commit];
    return WaitCommandBufferUnlocked(lk, ctx, readCmd, "bufferReadCopy");
}

rbx_metal_status_t EncodeFullscreenBlitPassLocked(
    DeviceContext *ctx,
    MTLRenderPassDescriptor *rp,
    id<MTLRenderPipelineState> pso,
    id<MTLDepthStencilState> dsState,
    MTLViewport vp,
    const void *uniforms,
    uint64_t uniformsSize,
    id<MTLTexture> srcTex,
    id<MTLSamplerState> samp) {
    if (!ctx || !rp || !pso || !srcTex) return RBX_METAL_ERR_INTERNAL;
    EndActiveEncodersLocked(ctx);
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (!EnsureActiveCommandBufferLocked(ctx) || !ctx->activeCmd4) return RBX_METAL_ERR_INTERNAL;
            uint64_t uAddr = 0ull;
            if (!CopyInlineToArgRingLocked(ctx, uniforms, uniformsSize, &uAddr)) return RBX_METAL_ERR_OOM;
            id<MTL4RenderCommandEncoder> enc4 = OpenRenderEncoderOnCb4Locked(
                ctx, (id<MTL4CommandBuffer>)ctx->activeCmd4, rp, /*useVisibilityBuffer=*/false, /*emitQueueBarrier=*/true);
            if (!enc4) return RBX_METAL_ERR_INTERNAL;
            [enc4 setViewport:vp];
            [enc4 setRenderPipelineState:pso];
            if (dsState) [enc4 setDepthStencilState:dsState];
            [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setAddress:uAddr atIndex:0];
            [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setTexture:[srcTex gpuResourceID] atIndex:0];
            if (samp) {
                [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setSamplerState:[samp gpuResourceID] atIndex:0];
            }
            [enc4 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc4 endEncoding];
            ctx->m4ActiveDirtyStages |= (kM4StageVertex | kM4StageFragment);
            ctx->m4QueueDirtyStagesForVertex |= (kM4StageVertex | kM4StageFragment);
            return RBX_METAL_OK;
        }
    }
#endif
    id<MTLCommandBuffer> cmd = EnsureCommandBufferLocked(ctx);
    if (!cmd) return RBX_METAL_ERR_INTERNAL;
    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
    if (!enc) return RBX_METAL_ERR_INTERNAL;
    [enc setViewport:vp];
    [enc setRenderPipelineState:pso];
    if (dsState) [enc setDepthStencilState:dsState];
    [enc setVertexBytes:uniforms length:static_cast<NSUInteger>(uniformsSize) atIndex:0];
    [enc setFragmentTexture:srcTex atIndex:0];
    if (samp) [enc setFragmentSamplerState:samp atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];
    return RBX_METAL_OK;
}

rbx_metal_status_t EncodeTextureReadback2DUnlocked(
    std::unique_lock<std::mutex> &lk,
    DeviceContext *ctx,
    bool needDedicated,
    bool doMsResolve,
    id<MTLTexture> msView,
    id<MTLTexture> resolvedTex,
    id<MTLRenderPipelineState> resolvePso,
    id<MTLDepthStencilState> resolveDepthState,
    bool isDepthMs,
    MTLPixelFormat resolveStencilFmt,
    NSUInteger mipW,
    NSUInteger mipH,
    id<MTLTexture> srcTex,
    NSUInteger blitSlice,
    uint32_t effMip,
    MTLOrigin blitOrigin,
    uint32_t width,
    uint32_t effH,
    bool splitDepthStencil,
    id<MTLBuffer> dStaging,
    uint64_t dBpr,
    NSUInteger dBpi,
    id<MTLBuffer> sStaging,
    uint64_t sBpr,
    NSUInteger sBpi,
    id<MTLBuffer> staging,
    NSUInteger bpr,
    NSUInteger bpi,
    MTLBlitOption blitOpts,
    uint64_t dStagingOffset,
    uint64_t sStagingOffset,
    uint64_t stagingOffset) {
    if (!ctx) return RBX_METAL_ERR_INTERNAL;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands && ctx->queue4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            int dedicatedSlot = -1;
            id<MTL4CommandBuffer> cb4 = nil;
            if (needDedicated) {
                id rawCb = nil;
                if (!AcquireMetal4SlotLocked(ctx, &dedicatedSlot, &rawCb) || !rawCb) {
                    return RBX_METAL_ERR_INTERNAL;
                }
                cb4 = (id<MTL4CommandBuffer>)rawCb;
            } else {
                EndActiveEncodersLocked(ctx);
                if (!EnsureActiveCommandBufferLocked(ctx) || !ctx->activeCmd4) {
                    return RBX_METAL_ERR_INTERNAL;
                }
                cb4 = (id<MTL4CommandBuffer>)ctx->activeCmd4;
            }
            auto abortDedicated = [&]() {
                if (dedicatedSlot >= 0) {
                    DiscardMetal4SlotLocked(ctx, dedicatedSlot);
                }
            };
            id<MTLTexture> readSrc = srcTex;
            if (doMsResolve) {
                struct MsBlitUniforms {
                    float srcRect[4];
                    float dstRect[4];
                    uint32_t flags[2];
                } u{{0.0f, 0.0f, 1.0f, 1.0f}, {0.0f, 0.0f, 1.0f, 1.0f}, {0u, 0u}};
                uint64_t uAddr = 0ull;
                if (!CopyInlineToArgRingLocked(ctx, &u, sizeof(u), &uAddr)) {
                    abortDedicated();
                    return RBX_METAL_ERR_OOM;
                }
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                if (isDepthMs) {
                    rp.depthAttachment.texture = resolvedTex;
                    rp.depthAttachment.loadAction = MTLLoadActionDontCare;
                    rp.depthAttachment.storeAction = MTLStoreActionStore;
                    if (resolveStencilFmt != MTLPixelFormatInvalid) {
                        rp.stencilAttachment.texture = resolvedTex;
                        rp.stencilAttachment.loadAction = MTLLoadActionDontCare;
                        rp.stencilAttachment.storeAction = MTLStoreActionStore;
                    }
                } else {
                    rp.colorAttachments[0].texture = resolvedTex;
                    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                }
                id<MTL4RenderCommandEncoder> renc4 = OpenRenderEncoderOnCb4Locked(
                    ctx, cb4, rp, /*useVisibilityBuffer=*/false, /*emitQueueBarrier=*/true,
                    /*clearOnlyPass=*/false, /*isDedicated=*/needDedicated);
                if (!renc4) {
                    abortDedicated();
                    return RBX_METAL_ERR_INTERNAL;
                }
                MTLViewport vp{0.0, 0.0, static_cast<double>(mipW), static_cast<double>(mipH), 0.0, 1.0};
                [renc4 setViewport:vp];
                [renc4 setRenderPipelineState:resolvePso];
                if (resolveDepthState) [renc4 setDepthStencilState:resolveDepthState];
                [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setAddress:uAddr atIndex:0];
                [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setTexture:[msView gpuResourceID] atIndex:0];
                [renc4 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [renc4 endEncoding];
                if (!needDedicated) {
                    ctx->m4ActiveDirtyStages |= (kM4StageVertex | kM4StageFragment);
                }
                readSrc = resolvedTex;
            }
            id<MTL4ComputeCommandEncoder> cenc4 = [cb4 computeCommandEncoder];
            if (!cenc4) {
                abortDedicated();
                return RBX_METAL_ERR_INTERNAL;
            }
            RefreshM4CommittedDirtyStagesLocked(ctx);
            uint32_t beforeMask = doMsResolve
                ? (kM4StageVertex | kM4StageFragment)
                : (needDedicated ? ctx->m4QueueDirtyStages : (ctx->m4CommittedDirtyStages | ctx->m4ActiveDirtyStages));
            if (beforeMask != 0u) {
                [cenc4 barrierAfterQueueStages:ToMTLStages(beforeMask)
                                  beforeStages:MTLStageBlit
                             visibilityOptions:MTL4VisibilityOptionDevice];
                ctx->m4Barriers.fetch_add(1u, std::memory_order_relaxed);
                ctx->m4BarCompQ.fetch_add(1u, std::memory_order_relaxed);
                if (!needDedicated) {
                    ctx->m4CommittedDirtyStages &= ~beforeMask;
                    ctx->m4ActiveDirtyStages &= ~beforeMask;
                }
            }
            if (splitDepthStencil) {
                [cenc4 copyFromTexture:readSrc
                           sourceSlice:blitSlice
                           sourceLevel:effMip
                          sourceOrigin:blitOrigin
                            sourceSize:MTLSizeMake(width, effH, 1)
                              toBuffer:dStaging
                     destinationOffset:static_cast<NSUInteger>(dStagingOffset)
                destinationBytesPerRow:static_cast<NSUInteger>(dBpr)
              destinationBytesPerImage:dBpi
                               options:MTLBlitOptionDepthFromDepthStencil];
                [cenc4 copyFromTexture:readSrc
                           sourceSlice:blitSlice
                           sourceLevel:effMip
                          sourceOrigin:blitOrigin
                            sourceSize:MTLSizeMake(width, effH, 1)
                              toBuffer:sStaging
                     destinationOffset:static_cast<NSUInteger>(sStagingOffset)
                destinationBytesPerRow:static_cast<NSUInteger>(sBpr)
              destinationBytesPerImage:sBpi
                               options:MTLBlitOptionStencilFromDepthStencil];
            } else {
                [cenc4 copyFromTexture:readSrc
                           sourceSlice:blitSlice
                           sourceLevel:effMip
                          sourceOrigin:blitOrigin
                            sourceSize:MTLSizeMake(width, effH, 1)
                              toBuffer:staging
                     destinationOffset:static_cast<NSUInteger>(stagingOffset)
                destinationBytesPerRow:bpr
              destinationBytesPerImage:bpi
                               options:blitOpts];
            }
            [cenc4 endEncoding];
            if (needDedicated) {
                bool noSem = false;
                uint64_t m4Tick = 0ull;
                rbx_metal_status_t st = CommitActiveOrSlotM4Locked(
                    ctx, dedicatedSlot, cb4, 0ull, 0ull, 0ull, nil, 0ull, nil, noSem, "m4TexReadback", &m4Tick);
                if (st != RBX_METAL_OK) return st;
                ctx->m4CommittedDirtyStages |= kM4StageBlit;
                ctx->m4QueueDirtyStages |= kM4StageBlit;
                Metal4WaitTickUnlocked(lk, ctx, m4Tick);
                return RBX_METAL_OK;
            }
            ctx->m4ActiveDirtyStages |= kM4StageBlit;
            ctx->m4ActivePreloadBarrierSafe = false;
            rbx_metal_status_t fst = CommitActiveCommandBufferLocked(ctx, false);
            if (fst != RBX_METAL_OK) return fst;
            rbx_metal_status_t pst = WaitLastPreloadWorkUnlocked(lk, ctx, "m4ReadbackPreload");
            if (pst != RBX_METAL_OK) return pst;
            return WaitLastSubmittedWorkUnlocked(lk, ctx, "m4ReadbackCmd");
        }
    }
#endif
    id<MTLCommandBuffer> dedicatedCmd = nil;
    id<MTLCommandBuffer> cmd = nil;
    if (needDedicated && ctx->queue) {
        dedicatedCmd = [ctx->queue commandBuffer];
        cmd = dedicatedCmd;
    } else {
        EndActiveEncodersLocked(ctx);
        cmd = EnsureCommandBufferLocked(ctx);
    }
    if (!cmd) return RBX_METAL_ERR_INTERNAL;
    id<MTLTexture> readSrc = srcTex;
    if (doMsResolve) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        if (isDepthMs) {
            rp.depthAttachment.texture = resolvedTex;
            rp.depthAttachment.loadAction = MTLLoadActionDontCare;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            if (resolveStencilFmt != MTLPixelFormatInvalid) {
                rp.stencilAttachment.texture = resolvedTex;
                rp.stencilAttachment.loadAction = MTLLoadActionDontCare;
                rp.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        } else {
            rp.colorAttachments[0].texture = resolvedTex;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        }
        id<MTLRenderCommandEncoder> renc = [cmd renderCommandEncoderWithDescriptor:rp];
        if (!renc) return RBX_METAL_ERR_INTERNAL;
        struct MsBlitUniforms {
            float srcRect[4];
            float dstRect[4];
            uint32_t flags[2];
        } u{{0.0f, 0.0f, 1.0f, 1.0f}, {0.0f, 0.0f, 1.0f, 1.0f}, {0u, 0u}};
        MTLViewport vp{0.0, 0.0, static_cast<double>(mipW), static_cast<double>(mipH), 0.0, 1.0};
        [renc setViewport:vp];
        [renc setRenderPipelineState:resolvePso];
        if (resolveDepthState) [renc setDepthStencilState:resolveDepthState];
        [renc setVertexBytes:&u length:sizeof(u) atIndex:0];
        [renc setFragmentTexture:msView atIndex:0];
        [renc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [renc endEncoding];
        readSrc = resolvedTex;
    }
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    if (!blit) return RBX_METAL_ERR_INTERNAL;
    if (splitDepthStencil) {
        [blit copyFromTexture:readSrc
                  sourceSlice:blitSlice
                  sourceLevel:effMip
                 sourceOrigin:blitOrigin
                   sourceSize:MTLSizeMake(width, effH, 1)
                     toBuffer:dStaging
            destinationOffset:static_cast<NSUInteger>(dStagingOffset)
       destinationBytesPerRow:static_cast<NSUInteger>(dBpr)
     destinationBytesPerImage:dBpi
                      options:MTLBlitOptionDepthFromDepthStencil];
        [blit copyFromTexture:readSrc
                  sourceSlice:blitSlice
                  sourceLevel:effMip
                 sourceOrigin:blitOrigin
                   sourceSize:MTLSizeMake(width, effH, 1)
                     toBuffer:sStaging
            destinationOffset:static_cast<NSUInteger>(sStagingOffset)
       destinationBytesPerRow:static_cast<NSUInteger>(sBpr)
     destinationBytesPerImage:sBpi
                      options:MTLBlitOptionStencilFromDepthStencil];
    } else {
        [blit copyFromTexture:readSrc
                  sourceSlice:blitSlice
                  sourceLevel:effMip
                 sourceOrigin:blitOrigin
                   sourceSize:MTLSizeMake(width, effH, 1)
                     toBuffer:staging
            destinationOffset:static_cast<NSUInteger>(stagingOffset)
       destinationBytesPerRow:bpr
     destinationBytesPerImage:bpi
                      options:blitOpts];
    }
    [blit endEncoding];
    if (dedicatedCmd) {
        [dedicatedCmd commit];
        return WaitCommandBufferUnlocked(lk, ctx, dedicatedCmd, "readbackCmd");
    }
    rbx_metal_status_t fst = CommitActiveCommandBufferLocked(ctx, false);
    if (fst != RBX_METAL_OK) return fst;
    rbx_metal_status_t pst = WaitLastPreloadWorkUnlocked(lk, ctx, "readbackPreload");
    if (pst != RBX_METAL_OK) return pst;
    return WaitLastSubmittedWorkUnlocked(lk, ctx, "readbackCmd");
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

id<MTLBuffer> EnsureSampArgBufferLocked(
    rbx_metal::DeviceContext *ctx,
    rbx_metal::ResourceArrayRecord &rec,
    uint64_t *outGpuAddr = nullptr) {
    if (rec.sampArgBuffer) {
        if (outGpuAddr) *outGpuAddr = rec.sampArgBufferGpuAddr;
        return rec.sampArgBuffer;
    }
    uint64_t sBytes = static_cast<uint64_t>(rec.count) * sizeof(uint64_t);
    if (sBytes == 0ull || sBytes > rbx_metal::DeviceMaxBufferLengthLocked(ctx)) return nil;
    uint64_t sampHeapId = 0ull;
    rec.sampArgBuffer = rbx_metal::AllocateSmallSharedHeapBufferLocked(ctx, sBytes, &sampHeapId);
    if (!rec.sampArgBuffer) return nil;
    rec.sampArgHeapId = sampHeapId;
    rec.sampArgBufferGpuAddr = static_cast<uint64_t>([rec.sampArgBuffer gpuAddress]);
    uint64_t dummyId = 0ull;
    if (ctx->dummySampler) {
        MTLResourceID rid = [ctx->dummySampler gpuResourceID];
        std::memcpy(&dummyId, &rid, sizeof(dummyId));
    }
    uint64_t *sw = static_cast<uint64_t *>([rec.sampArgBuffer contents]);
    for (uint32_t k = 0u; k < rec.count; ++k) {
        sw[k] = dummyId;
    }
    rec.bufferBytes += sBytes;
    ctx->argumentBuffersBytes += sBytes;
    rbx_metal::UpdatePeakAllocated(ctx);
    if (outGpuAddr) *outGpuAddr = rec.sampArgBufferGpuAddr;
    return rec.sampArgBuffer;
}

id<MTLBuffer> EnsureCombinedArgBufferLocked(
    rbx_metal::DeviceContext *ctx,
    rbx_metal::ResourceArrayRecord &rec,
    uint64_t *outGpuAddr = nullptr) {
    uint64_t cBytes = static_cast<uint64_t>(rec.count) * 2ull * sizeof(uint64_t);
    if (cBytes == 0ull || cBytes > rbx_metal::DeviceMaxBufferLengthLocked(ctx)) return nil;
    if (!rec.combinedArgBuffer) {
        uint64_t combHeapId = 0ull;
        rec.combinedArgBuffer = rbx_metal::AllocateSmallSharedHeapBufferLocked(ctx, cBytes, &combHeapId);
        if (!rec.combinedArgBuffer) return nil;
        rec.combinedArgHeapId = combHeapId;
        rec.combinedArgBufferGpuAddr = static_cast<uint64_t>([rec.combinedArgBuffer gpuAddress]);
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
        const uint64_t *texWords = rec.texArgBuffer
            ? static_cast<const uint64_t *>([rec.texArgBuffer contents])
            : nullptr;
        const uint64_t *sampWords = rec.sampArgBuffer
            ? static_cast<const uint64_t *>([rec.sampArgBuffer contents])
            : nullptr;
        uint64_t *cw = static_cast<uint64_t *>([rec.combinedArgBuffer contents]);
        if (texWords) {
            std::memcpy(cw, texWords, static_cast<size_t>(rec.count) * sizeof(uint64_t));
        } else {
            for (uint32_t k = 0u; k < rec.count; ++k) {
                cw[k] = dummyTexId;
            }
        }
        if (sampWords) {
            std::memcpy(cw + rec.count, sampWords, static_cast<size_t>(rec.count) * sizeof(uint64_t));
        } else {
            for (uint32_t k = 0u; k < rec.count; ++k) {
                cw[rec.count + k] = dummySampId;
            }
        }
        rec.combinedVersion = rec.dataVersion;
    }
    if (outGpuAddr) *outGpuAddr = rec.combinedArgBufferGpuAddr;
    return rec.combinedArgBuffer;
}

id<MTLBuffer> EnsureStridedCombinedBufferLocked(
    rbx_metal::DeviceContext *ctx,
    rbx_metal::ResourceArrayRecord &rec,
    uint32_t stride,
    uint64_t *outGpuAddr = nullptr) {
    if (stride == 0u || stride == rec.count) {
        return EnsureCombinedArgBufferLocked(ctx, rec, outGpuAddr);
    }
    uint64_t sBytes = static_cast<uint64_t>(stride) * 2ull * sizeof(uint64_t);
    if (sBytes == 0ull || sBytes > rbx_metal::DeviceMaxBufferLengthLocked(ctx)) return nil;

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
                uint64_t completedSeq = ctx->asyncState
                    ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                    : 0ull;
                uint64_t committedSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire);
                bool m4Busy = ctx->useMetal4Commands && !rbx_metal::IsMetal4QueueIdleLocked(ctx);
                bool inUse = rbx_metal::HasActiveCmdLocked(ctx) ||
                             rbx_metal::HasPendingPreloadLocked(ctx) ||
                             (completedSeq < committedSeq) ||
                             m4Busy;
                rbx_metal::ReleaseHeapOrResidencyBufferLocked(ctx, victim.buffer, victim.heapId, vLen, inUse);
                rec.bufferBytes -= std::min(rec.bufferBytes, vLen);
                ctx->argumentBuffersBytes -= std::min(ctx->argumentBuffersBytes, vLen);
            }
            rec.combinedStridedBuffers.erase(rec.combinedStridedBuffers.begin());
        }
        uint64_t bufHeapId = 0ull;
        id<MTLBuffer> buf = rbx_metal::AllocateSmallSharedHeapBufferLocked(ctx, sBytes, &bufHeapId);
        if (!buf) return nil;
        uint64_t bufGpuAddr = static_cast<uint64_t>([buf gpuAddress]);
        rec.bufferBytes += sBytes;
        ctx->argumentBuffersBytes += sBytes;
        rbx_metal::UpdatePeakAllocated(ctx);
        rec.combinedStridedBuffers.push_back({stride, 0u, buf, bufGpuAddr, bufHeapId});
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
        const uint64_t *texWords = rec.texArgBuffer
            ? static_cast<const uint64_t *>([rec.texArgBuffer contents])
            : nullptr;
        const uint64_t *sampWords = rec.sampArgBuffer
            ? static_cast<const uint64_t *>([rec.sampArgBuffer contents])
            : nullptr;
        uint64_t *cw = static_cast<uint64_t *>([entry->buffer contents]);
        uint32_t copyN = std::min(stride, rec.count);
        if (texWords && copyN > 0u) {
            std::memcpy(cw, texWords, static_cast<size_t>(copyN) * sizeof(uint64_t));
        }
        for (uint32_t k = (texWords ? copyN : 0u); k < stride; ++k) {
            cw[k] = dummyTexId;
        }
        if (sampWords && copyN > 0u) {
            std::memcpy(cw + stride, sampWords, static_cast<size_t>(copyN) * sizeof(uint64_t));
        }
        for (uint32_t k = (sampWords ? copyN : 0u); k < stride; ++k) {
            cw[stride + k] = dummySampId;
        }
        entry->version = rec.dataVersion;
    }
    if (outGpuAddr) *outGpuAddr = entry->gpuAddr;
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
    uint64_t doneM4 = rbx_metal::Metal4CompletedTickLocked(ctx);
    bool m4Idle = rbx_metal::IsMetal4QueueIdleLocked(ctx);
    while (!ctx->deferredVisibilitySlotReleases.empty() &&
           ctx->deferredVisibilitySlotReleases.front().retireSeq <= completed &&
           (m4Idle || ctx->deferredVisibilitySlotReleases.front().retireM4Tick <= doneM4)) {
        uint32_t rel = ctx->deferredVisibilitySlotReleases.front().slot;
        if (rel < ctx->visibilitySlotInUse.size()) {
            ctx->visibilitySlotInUse[rel] = 0u;
        }
        ctx->deferredVisibilitySlotReleases.pop_front();
    }
    uint32_t cap = std::min<uint32_t>(
        rbx_metal::kMaxOcclusionQuerySlots,
        static_cast<uint32_t>(ctx->visibilitySlotInUse.size()));
    if (cap == 0u) return false;
    uint32_t start = ctx->visibilitySlotCursor % cap;
    for (uint32_t k = 0u; k < cap; ++k) {
        uint32_t i = (start + k) % cap;
        if (ctx->visibilitySlotInUse[i] == 0u) {
            ctx->visibilitySlotInUse[i] = 1u;
            ctx->visibilitySlotCursor = (i + 1u) % cap;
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
        start = ctx->visibilitySlotCursor % cap;
        for (uint32_t k = 0u; k < cap; ++k) {
            uint32_t i = (start + k) % cap;
            if (ctx->visibilitySlotInUse[i] == 0u) {
                ctx->visibilitySlotInUse[i] = 1u;
                ctx->visibilitySlotCursor = (i + 1u) % cap;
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

static void SetRenderVisibilityModeLocked(
    rbx_metal::DeviceContext *ctx,
    MTLVisibilityResultMode mode,
    NSUInteger offset) {
    if (!ctx) return;
#if RBX_HAS_METAL4_SDK
    if (ctx->renderEnc4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            [(id<MTL4RenderCommandEncoder>)ctx->renderEnc4 setVisibilityResultMode:mode offset:offset];
            return;
        }
    }
#endif
    if (ctx->renderEnc) {
        [ctx->renderEnc setVisibilityResultMode:mode offset:offset];
    }
}

bool BindQuerySlotForRenderPassLocked(
    rbx_metal::DeviceContext *ctx,
    rbx_metal::QueryRecord &qrec) {
    if (!ctx || !rbx_metal::HasActiveRenderEncLocked(ctx) ||
        !ctx->activeRenderPassHasVisibilityBuffer || !ctx->visibilityBuffer) {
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
            SetRenderVisibilityModeLocked(ctx, MTLVisibilityResultModeDisabled, 0);
            return false;
        }
        qrec.extraSlots.push_back(rbx_metal::QueryExtraSlot{extra, passSeq});
        bindSlot = extra;
    } else {
        qrec.primarySlotRetireSeq = passSeq;
    }
    qrec.usedInRenderPass = 1u;
    qrec.usedInActiveCmd = 1u;
    qrec.noGpuWrites = 0u;
    uint64_t queryByteOff = static_cast<uint64_t>(bindSlot) * sizeof(uint64_t);
    if (queryByteOff + sizeof(uint64_t) <= static_cast<uint64_t>([ctx->visibilityBuffer length])) {
        SetRenderVisibilityModeLocked(ctx, MTLVisibilityResultModeCounting, static_cast<NSUInteger>(queryByteOff));
        return true;
    }
    return false;
}

id<MTLTexture> GetOrCreateRetypedViewLocked(
    rbx_metal::TextureRecord &rec,
    id<MTLTexture> srcTex,
    MTLTextureType wantType,
    uint8_t expectedTexType,
    bool isSampled,
    uint64_t *outGpuId = nullptr,
    MTLTextureUsage *outUsage = nullptr) {
    if (!srcTex || expectedTexType >= 10u) return nil;
    __strong id<MTLTexture> *cache = isSampled ? rec.sampledRetypedViews : rec.retypedViews;
    uint64_t *idCache = isSampled ? rec.sampledRetypedViewGpuIds : rec.retypedViewGpuIds;
    MTLTextureUsage *usageCache = isSampled ? rec.sampledRetypedViewUsages : rec.retypedViewUsages;
    if (cache[expectedTexType] != nil) {
        if (outGpuId) *outGpuId = idCache[expectedTexType];
        if (outUsage) *outUsage = usageCache[expectedTexType];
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
        uint64_t gid = 0ull;
        MTLResourceID mrid = [view gpuResourceID];
        std::memcpy(&gid, &mrid, sizeof(gid));
        MTLTextureUsage vu = [view usage];
        cache[expectedTexType] = view;
        idCache[expectedTexType] = gid;
        usageCache[expectedTexType] = vu;
        if (outGpuId) *outGpuId = gid;
        if (outUsage) *outUsage = vu;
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

static inline void BindStageBufferActiveLocked(
    rbx_metal::DeviceContext *ctx,
    uint32_t stage,
    __unsafe_unretained id<MTLBuffer> buf,
    uint64_t cachedGpuAddr,
    uint64_t offset,
    uint32_t slot) {
    if (!ctx || !buf || slot > 30u) return;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            uint64_t baseAddr = (cachedGpuAddr != 0ull)
                ? cachedGpuAddr
                : static_cast<uint64_t>([buf gpuAddress]);
            uint64_t finalAddr = baseAddr + offset;
            uint32_t bit = (1u << slot);
            if (stage == RBX_METAL_STAGE_COMPUTE) {
                if (!ctx->computeEnc4 || !ctx->csArgTable4) return;
                if ((ctx->m4BoundCsAddrMask & bit) == 0u || ctx->m4BoundCsAddr[slot] != finalAddr) {
                    [(id<MTL4ArgumentTable>)ctx->csArgTable4 setAddress:finalAddr atIndex:slot];
                    ctx->m4BoundCsAddr[slot] = finalAddr;
                    ctx->m4BoundCsAddrMask |= bit;
                }
                ctx->boundComputeBufMask |= bit;
            } else if (ctx->renderEnc4) {
                if (stage == RBX_METAL_STAGE_VERTEX) {
                    if (ctx->vsArgTable4) {
                        if ((ctx->m4BoundVsAddrMask & bit) == 0u || ctx->m4BoundVsAddr[slot] != finalAddr) {
                            [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setAddress:finalAddr atIndex:slot];
                            ctx->m4BoundVsAddr[slot] = finalAddr;
                            ctx->m4BoundVsAddrMask |= bit;
                        }
                        ctx->boundVertexBufMask |= bit;
                    }
                } else {
                    if (ctx->fsArgTable4) {
                        if ((ctx->m4BoundFsAddrMask & bit) == 0u || ctx->m4BoundFsAddr[slot] != finalAddr) {
                            [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setAddress:finalAddr atIndex:slot];
                            ctx->m4BoundFsAddr[slot] = finalAddr;
                            ctx->m4BoundFsAddrMask |= bit;
                        }
                        ctx->boundFragmentBufMask |= bit;
                    }
                }
            }
            return;
        }
    }
#endif
    (void)cachedGpuAddr;
    if (stage == RBX_METAL_STAGE_COMPUTE) {
        if (!ctx->computeEnc) return;
        [ctx->computeEnc setBuffer:buf offset:static_cast<NSUInteger>(offset) atIndex:slot];
        ctx->boundComputeBufMask |= (1u << slot);
    } else if (ctx->renderEnc) {
        if (stage == RBX_METAL_STAGE_VERTEX) {
            [ctx->renderEnc setVertexBuffer:buf offset:static_cast<NSUInteger>(offset) atIndex:slot];
            ctx->boundVertexBufMask |= (1u << slot);
        } else {
            [ctx->renderEnc setFragmentBuffer:buf offset:static_cast<NSUInteger>(offset) atIndex:slot];
            ctx->boundFragmentBufMask |= (1u << slot);
        }
    }
}

static inline void BindStageBytesActiveLocked(
    rbx_metal::DeviceContext *ctx,
    uint32_t stage,
    const void *data,
    uint64_t size,
    uint32_t slot) {
    if (!ctx || !data || size == 0ull || slot > 30u) return;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (stage == RBX_METAL_STAGE_COMPUTE) {
                if (!ctx->computeEnc4 || !ctx->csArgTable4) return;
            } else if (!ctx->renderEnc4) {
                return;
            }
            uint64_t addr = 0ull;
            if (!rbx_metal::CopyInlineToArgRingLocked(ctx, data, size, &addr)) return;
            uint32_t bit = (1u << slot);
            if (stage == RBX_METAL_STAGE_COMPUTE) {
                [(id<MTL4ArgumentTable>)ctx->csArgTable4 setAddress:addr atIndex:slot];
                ctx->m4BoundCsAddr[slot] = addr;
                ctx->m4BoundCsAddrMask |= bit;
                ctx->boundComputeBufMask |= bit;
            } else if (stage == RBX_METAL_STAGE_VERTEX) {
                if (ctx->vsArgTable4) {
                    [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setAddress:addr atIndex:slot];
                    ctx->m4BoundVsAddr[slot] = addr;
                    ctx->m4BoundVsAddrMask |= bit;
                    ctx->boundVertexBufMask |= bit;
                }
            } else {
                if (ctx->fsArgTable4) {
                    [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setAddress:addr atIndex:slot];
                    ctx->m4BoundFsAddr[slot] = addr;
                    ctx->m4BoundFsAddrMask |= bit;
                    ctx->boundFragmentBufMask |= bit;
                }
            }
            return;
        }
    }
#endif
    if (stage == RBX_METAL_STAGE_COMPUTE) {
        if (!ctx->computeEnc) return;
        [ctx->computeEnc setBytes:data length:static_cast<NSUInteger>(size) atIndex:slot];
        ctx->boundComputeBufMask |= (1u << slot);
    } else if (ctx->renderEnc) {
        if (stage == RBX_METAL_STAGE_VERTEX) {
            [ctx->renderEnc setVertexBytes:data length:static_cast<NSUInteger>(size) atIndex:slot];
            ctx->boundVertexBufMask |= (1u << slot);
        } else {
            [ctx->renderEnc setFragmentBytes:data length:static_cast<NSUInteger>(size) atIndex:slot];
            ctx->boundFragmentBufMask |= (1u << slot);
        }
    }
}

static inline void BindStageTextureActiveLocked(
    rbx_metal::DeviceContext *ctx,
    uint32_t stage,
    id<MTLTexture> tex,
    uint32_t slot) {
    if (!ctx || !tex || slot >= 128u) return;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (stage == RBX_METAL_STAGE_COMPUTE) {
                if (ctx->computeEnc4 && ctx->csArgTable4) {
                    [(id<MTL4ArgumentTable>)ctx->csArgTable4 setTexture:[tex gpuResourceID] atIndex:slot];
                }
            } else if (ctx->renderEnc4) {
                if (stage == RBX_METAL_STAGE_VERTEX) {
                    if (ctx->vsArgTable4) {
                        [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setTexture:[tex gpuResourceID] atIndex:slot];
                    }
                } else {
                    if (ctx->fsArgTable4) {
                        [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setTexture:[tex gpuResourceID] atIndex:slot];
                    }
                }
            }
            return;
        }
    }
#endif
    if (stage == RBX_METAL_STAGE_COMPUTE) {
        if (ctx->computeEnc) [ctx->computeEnc setTexture:tex atIndex:slot];
    } else if (ctx->renderEnc) {
        if (stage == RBX_METAL_STAGE_VERTEX) {
            [ctx->renderEnc setVertexTexture:tex atIndex:slot];
        } else {
            [ctx->renderEnc setFragmentTexture:tex atIndex:slot];
        }
    }
}

static inline void BindStageSamplerActiveLocked(
    rbx_metal::DeviceContext *ctx,
    uint32_t stage,
    id<MTLSamplerState> samp,
    uint32_t slot) {
    if (!ctx || !samp || slot >= 16u) return;
#if RBX_HAS_METAL4_SDK
    if (ctx->useMetal4Commands) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (stage == RBX_METAL_STAGE_COMPUTE) {
                if (ctx->computeEnc4 && ctx->csArgTable4) {
                    [(id<MTL4ArgumentTable>)ctx->csArgTable4 setSamplerState:[samp gpuResourceID] atIndex:slot];
                }
            } else if (ctx->renderEnc4) {
                if (stage == RBX_METAL_STAGE_VERTEX) {
                    if (ctx->vsArgTable4) {
                        [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setSamplerState:[samp gpuResourceID] atIndex:slot];
                    }
                } else {
                    if (ctx->fsArgTable4) {
                        [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setSamplerState:[samp gpuResourceID] atIndex:slot];
                    }
                }
            }
            return;
        }
    }
#endif
    if (stage == RBX_METAL_STAGE_COMPUTE) {
        if (ctx->computeEnc) [ctx->computeEnc setSamplerState:samp atIndex:slot];
    } else if (ctx->renderEnc) {
        if (stage == RBX_METAL_STAGE_VERTEX) {
            [ctx->renderEnc setVertexSamplerState:samp atIndex:slot];
        } else {
            [ctx->renderEnc setFragmentSamplerState:samp atIndex:slot];
        }
    }
}

static inline void FlushEncoderUseBatchLocked(
    rbx_metal::DeviceContext *ctx,
    bool isCompute,
    MTLRenderStages renderStages,
    const std::vector<id<MTLResource>> &batchRead,
    const std::vector<id<MTLResource>> &batchWrite) {
    // Metal 4 manages residency globally via MTLResidencySet attached to MTL4CommandQueue.
    if (ctx->useMetal4Commands) return;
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
    const MTLPixelFormat colorFmts[8],
    uint32_t colorSlots,
    uint32_t targetSlot,
    MTLPixelFormat depthFmt,
    MTLPixelFormat stencilFmt,
    NSUInteger sampleCount,
    id<MTLFunction> fragFn,
    uint32_t fmtKind,
    uint32_t mask4) {
    uint32_t clampedColors = std::min(colorSlots, 8u);
    if (targetSlot >= clampedColors || !fragFn) {
        return nil;
    }
    uint64_t psoKey = 14695981039346656037ull;
    auto mixKey = [&](uint64_t v) {
        psoKey ^= v;
        psoKey *= 1099511628211ull;
    };
    mixKey(static_cast<uint64_t>(clampedColors));
    mixKey(static_cast<uint64_t>(targetSlot));
    for (uint32_t i = 0u; i < clampedColors; ++i) {
        mixKey(static_cast<uint64_t>(colorFmts[i]));
    }
    mixKey(static_cast<uint64_t>(depthFmt));
    mixKey(static_cast<uint64_t>(stencilFmt));
    mixKey(static_cast<uint64_t>(sampleCount));
    mixKey(static_cast<uint64_t>(fmtKind));
    mixKey(static_cast<uint64_t>(mask4));
    auto pit = ctx->inPassClearColorPipelines.find(psoKey);
    if (pit != ctx->inPassClearColorPipelines.end()) {
        return pit->second;
    }
    MTLRenderPipelineDescriptor *rpDesc = [[MTLRenderPipelineDescriptor alloc] init];
    rpDesc.vertexFunction = ctx->clearVertFn;
    rpDesc.fragmentFunction = fragFn;
    rpDesc.rasterSampleCount = sampleCount;
    MTLColorWriteMask mtlMask = MTLColorWriteMaskNone;
    if (mask4 & 1u) mtlMask |= MTLColorWriteMaskRed;
    if (mask4 & 2u) mtlMask |= MTLColorWriteMaskGreen;
    if (mask4 & 4u) mtlMask |= MTLColorWriteMaskBlue;
    if (mask4 & 8u) mtlMask |= MTLColorWriteMaskAlpha;
    for (uint32_t i = 0u; i < clampedColors; ++i) {
        rpDesc.colorAttachments[i].pixelFormat = colorFmts[i];
        if (colorFmts[i] != MTLPixelFormatInvalid) {
            rpDesc.colorAttachments[i].blendingEnabled = NO;
            rpDesc.colorAttachments[i].writeMask = (i == targetSlot) ? mtlMask : MTLColorWriteMaskNone;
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
    if (!ctx || !rbx_metal::HasActiveRenderEncLocked(ctx)) return;
    // In-pass clear overwrites dynamic encoder state and argument-table slot 30.
    // Invalidate cached encoder state flags so the next draw re-syncs cleanly.
    ctx->encDsStateValid = false;
    ctx->encRasterStateValid = false;
    ctx->encViewportsValid = false;
    ctx->encScissorsValid = false;
    ctx->m4BoundVsAddrMask &= ~(1u << 30);
    ctx->m4BoundFsAddrMask &= ~(1u << 30);
    id<MTLDepthStencilState> dsToBind = ctx->lastBoundDsState;
    if (!dsToBind) {
        dsToBind = rbx_metal::GetOrCreateDepthStencilStateLocked(ctx, false, MTLCompareFunctionAlways);
    }
    MTLViewport fullVp{0.0, 0.0, static_cast<double>(ctx->activeRenderWidth), static_cast<double>(ctx->activeRenderHeight), 0.0, 1.0};
    MTLScissorRect fullSc{0u, 0u, ctx->activeRenderWidth, ctx->activeRenderHeight};
#if RBX_HAS_METAL4_SDK
    if (ctx->renderEnc4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
            if (ctx->boundRenderPso) [enc4 setRenderPipelineState:ctx->boundRenderPso];
            if (dsToBind) [enc4 setDepthStencilState:dsToBind];
            if (ctx->lastFrontStencilRef == ctx->lastBackStencilRef) {
                [enc4 setStencilReferenceValue:ctx->lastFrontStencilRef];
            } else {
                [enc4 setStencilFrontReferenceValue:ctx->lastFrontStencilRef backReferenceValue:ctx->lastBackStencilRef];
            }
            [enc4 setCullMode:ctx->lastCullMode];
            [enc4 setFrontFacingWinding:ctx->lastFrontWinding];
            [enc4 setDepthClipMode:ctx->lastDepthClipMode];
            [enc4 setTriangleFillMode:ctx->lastFillMode];
            [enc4 setDepthBias:ctx->lastBiasUnits slopeScale:ctx->lastBiasSlope clamp:ctx->lastBiasClamp];
            if (ctx->lastViewportCount == 1u) {
                [enc4 setViewport:ctx->lastViewports[0]];
            } else if (ctx->lastViewportCount > 1u) {
                [enc4 setViewports:ctx->lastViewports count:ctx->lastViewportCount];
            } else {
                [enc4 setViewport:fullVp];
            }
            if (ctx->lastScissorCount == 1u) {
                [enc4 setScissorRect:ctx->lastScissors[0]];
            } else if (ctx->lastScissorCount > 1u) {
                [enc4 setScissorRects:ctx->lastScissors count:ctx->lastScissorCount];
            } else {
                [enc4 setScissorRect:fullSc];
            }
            return;
        }
    }
#endif
    if (ctx->boundRenderPso) {
        [ctx->renderEnc setRenderPipelineState:ctx->boundRenderPso];
    }
    if (dsToBind) {
        [ctx->renderEnc setDepthStencilState:dsToBind];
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
        [ctx->renderEnc setViewport:fullVp];
    }
    if (ctx->lastScissorCount == 1u) {
        [ctx->renderEnc setScissorRect:ctx->lastScissors[0]];
    } else if (ctx->lastScissorCount > 1u) {
        [ctx->renderEnc setScissorRects:ctx->lastScissors count:ctx->lastScissorCount];
    } else {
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
        rbx_metal::EndActiveEncodersLocked(ctx, /*replayInPassShadows=*/true, /*keepReplayComputeEnc4=*/false, /*deferInPassShadows=*/ctx->useMetal4Commands);
        if (!rbx_metal::EnsureActiveCommandBufferLocked(ctx)) return RBX_METAL_ERR_INTERNAL;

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
            rbx_metal::MarkTextureGpuWrittenLocked(ctx, c.texture, nextSeq);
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
                    rbx_metal::MarkTextureGpuWrittenLocked(ctx, pass_desc->depth_texture, nextSeq);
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
                    rbx_metal::MarkTextureGpuWrittenLocked(ctx, pass_desc->stencil_texture, nextSeq);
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
        id enc = rbx_metal::OpenRenderEncoderFromM3DescLocked(ctx, rp, hasVisBuf, /*persistentPass=*/true);
        if (!enc) return RBX_METAL_ERR_INTERNAL;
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
        std::memset(ctx->boundVbLayouts, 0, sizeof(ctx->boundVbLayouts));
        ctx->boundVertexBufMask = 0u;
        ctx->boundFragmentBufMask = 0u;
        if (ctx->activeQueryHandle != 0 && hasVisBuf && ctx->visibilityBuffer) {
            auto qit = ctx->queries.find(ctx->activeQueryHandle);
            if (qit != ctx->queries.end()) {
                BindQuerySlotForRenderPassLocked(ctx, qit->second);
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
        if (rbx_metal::HasActiveRenderEncLocked(ctx)) {
            rbx_metal::EndActiveEncodersLocked(ctx, /*replayInPassShadows=*/true, /*keepReplayComputeEnc4=*/false, /*deferInPassShadows=*/ctx->useMetal4Commands);
        }
        if (rbx_metal::HasActiveCmdLocked(ctx) &&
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

        // TBDR fast path: keep the active render pass open when clearing any currently bound color attachment (single or MRT)
        uint32_t targetSlot = 8u;
        uint32_t colorSlots = 0u;
        if (rbx_metal::HasActiveRenderEncLocked(ctx)) {
            for (uint32_t k = 0u; k < 8u; ++k) {
                if (ctx->activeColorFormats[k] != MTLPixelFormatInvalid) {
                    colorSlots = k + 1u;
                }
                if (targetSlot == 8u &&
                    ctx->activeColorHandles[k] == texture &&
                    ctx->activeColorSlices[k] == slice &&
                    ctx->activeColorMips[k] == 0u) {
                    targetSlot = k;
                }
            }
        }
        id<MTLFunction> slotFragFn = (targetSlot < 8u)
            ? ((fmtKind == 2u) ? ctx->clearFragSintFns[targetSlot]
                               : ((fmtKind == 1u) ? ctx->clearFragUintFns[targetSlot]
                                                  : ctx->clearFragFloatFns[targetSlot]))
            : nil;
        if (rbx_metal::HasActiveRenderEncLocked(ctx) &&
            ctx->activeQueryHandle == 0u &&
            targetSlot < colorSlots &&
            slotFragFn != nil &&
            rtW == ctx->activeRenderWidth &&
            rtH == ctx->activeRenderHeight &&
            ctx->activeSampleCount == sampleCount &&
            (ctx->boundVertexBufMask & (1u << 30)) == 0u &&
            (ctx->boundFragmentBufMask & (1u << 30)) == 0u) {
            id<MTLRenderPipelineState> inPassPso = GetOrCreateInPassClearColorPipelineLocked(
                ctx,
                ctx->activeColorFormats,
                colorSlots,
                targetSlot,
                ctx->activeDepthFormat,
                ctx->activeStencilFormat,
                sampleCount,
                slotFragFn,
                fmtKind,
                mask4);
            id<MTLDepthStencilState> noDepthDs = rbx_metal::GetOrCreateDepthStencilStateLocked(
                ctx, false, MTLCompareFunctionAlways);
            if (inPassPso && noDepthDs) {
                MTLViewport vp{0.0, 0.0, static_cast<double>(rtW), static_cast<double>(rtH), 0.0, 1.0};
                MTLScissorRect sc{x, y, cw, ch};
                bool drewInPass = false;
#if RBX_HAS_METAL4_SDK
                if (ctx->renderEnc4) {
                    if (@available(iOS 26.0, macOS 26.0, *)) {
                        uint64_t uAddr = 0ull;
                        if (rbx_metal::CopyInlineToArgRingLocked(ctx, &uniforms, sizeof(uniforms), &uAddr) &&
                            ctx->vsArgTable4 && ctx->fsArgTable4) {
                            id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
                            [enc4 setViewport:vp];
                            [enc4 setScissorRect:sc];
                            [enc4 setCullMode:MTLCullModeNone];
                            [enc4 setTriangleFillMode:MTLTriangleFillModeFill];
                            [enc4 setDepthClipMode:MTLDepthClipModeClip];
                            [enc4 setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                            [enc4 setDepthStencilState:noDepthDs];
                            [enc4 setRenderPipelineState:inPassPso];
                            [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setAddress:uAddr atIndex:30];
                            [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setAddress:uAddr atIndex:30];
                            rbx_metal::PrepareM4RenderDrawLocked(ctx, enc4, /*isIndirect=*/false, /*isClear=*/true);
                            [enc4 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                            drewInPass = true;
                        }
                    }
                } else
#endif
                if (ctx->renderEnc) {
                    id<MTLRenderCommandEncoder> enc = ctx->renderEnc;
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
                    drewInPass = true;
                }
                if (drewInPass) {
                    RestoreDynamicRenderStateLocked(ctx);
                    it->second.lastActiveCmdTag = ctx->activeCmdTag;
                    it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                    rbx_metal::MarkTextureGpuWrittenLocked(ctx, it->first, it->second.lastUsedCmdSeq);
                    rbx_metal::TouchAliasSourceBufferLocked(ctx, it->second, it->second.lastUsedCmdSeq, /*isWrite=*/true);
                    rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dstTex);
                    return RBX_METAL_OK;
                }
            }
        }

        if (it->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        bool fullClear = (x == 0u && y == 0u && cw == rtW && ch == rtH &&
                          mask4 == 0xFu && fmtKind == 0u);
        if (fullClear) {
            rbx_metal::EndActiveEncodersLocked(ctx, /*replayInPassShadows=*/true, /*keepReplayComputeEnc4=*/false, /*deferInPassShadows=*/ctx->useMetal4Commands);
            if (!rbx_metal::EnsureActiveCommandBufferLocked(ctx)) return RBX_METAL_ERR_INTERNAL;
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
            id enc = rbx_metal::OpenRenderEncoderFromM3DescLocked(ctx, rp, false, /*persistentPass=*/false, /*clearOnlyPass=*/true);
            if (!enc) return RBX_METAL_ERR_INTERNAL;
            rbx_metal::EndOneShotRenderEncoderLocked(ctx, enc, /*clearOnlyPass=*/true);
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            rbx_metal::MarkTextureGpuWrittenLocked(ctx, it->first, it->second.lastUsedCmdSeq);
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

        rbx_metal::EndActiveEncodersLocked(ctx, /*replayInPassShadows=*/true, /*keepReplayComputeEnc4=*/false, /*deferInPassShadows=*/ctx->useMetal4Commands);
        if (!rbx_metal::EnsureActiveCommandBufferLocked(ctx)) return RBX_METAL_ERR_INTERNAL;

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

        id encRaw = rbx_metal::OpenRenderEncoderFromM3DescLocked(ctx, rp, false, /*persistentPass=*/false);
        if (!encRaw) return RBX_METAL_ERR_INTERNAL;

        MTLViewport vp{0.0, 0.0, static_cast<double>(rtW), static_cast<double>(rtH), 0.0, 1.0};
        MTLScissorRect sc{x, y, cw, ch};
#if RBX_HAS_METAL4_SDK
        if (ctx->useMetal4Commands) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                uint64_t uAddr = 0ull;
                if (!rbx_metal::CopyInlineToArgRingLocked(ctx, &uniforms, sizeof(uniforms), &uAddr) ||
                    !ctx->vsArgTable4 || !ctx->fsArgTable4) {
                    rbx_metal::EndOneShotRenderEncoderLocked(ctx, encRaw);
                    return RBX_METAL_ERR_OOM;
                }
                id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)encRaw;
                [enc4 setViewport:vp];
                [enc4 setScissorRect:sc];
                [enc4 setRenderPipelineState:pso];
                [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setAddress:uAddr atIndex:30];
                [(id<MTL4ArgumentTable>)ctx->fsArgTable4 setAddress:uAddr atIndex:30];
                [enc4 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            }
        } else
#endif
        {
            id<MTLRenderCommandEncoder> enc = (id<MTLRenderCommandEncoder>)encRaw;
            [enc setViewport:vp];
            [enc setScissorRect:sc];
            [enc setRenderPipelineState:pso];
            [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:30];
            [enc setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:30];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
        rbx_metal::EndOneShotRenderEncoderLocked(ctx, encRaw);
        it->second.lastActiveCmdTag = ctx->activeCmdTag;
        it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        rbx_metal::MarkTextureGpuWrittenLocked(ctx, it->first, it->second.lastUsedCmdSeq);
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
        if (rbx_metal::HasActiveRenderEncLocked(ctx) &&
            ctx->activeQueryHandle == 0u &&
            ctx->activeColorCount <= 8u &&
            matchActiveDepth &&
            matchActiveStencil &&
            rtW == ctx->activeRenderWidth &&
            rtH == ctx->activeRenderHeight &&
            ctx->activeSampleCount == sampleCount &&
            (ctx->boundVertexBufMask & (1u << 30)) == 0u) {
            uint32_t colorSlots = 0u;
            for (uint32_t i = 0u; i < 8u; ++i) {
                if (ctx->activeColorFormats[i] != MTLPixelFormatInvalid) colorSlots = i + 1u;
            }
            id<MTLRenderPipelineState> inPassPso = GetOrCreateInPassClearDepthPipelineLocked(
                ctx, ctx->activeColorFormats, colorSlots,
                ctx->activeDepthFormat, ctx->activeStencilFormat, sampleCount);
            if (inPassPso) {
                MTLViewport vp{0.0, 0.0, static_cast<double>(rtW), static_cast<double>(rtH), 0.0, 1.0};
                MTLScissorRect sc{x, y, cw, ch};
                bool drewInPass = false;
#if RBX_HAS_METAL4_SDK
                if (ctx->renderEnc4) {
                    if (@available(iOS 26.0, macOS 26.0, *)) {
                        uint64_t uAddr = 0ull;
                        if (rbx_metal::CopyInlineToArgRingLocked(ctx, &uniforms, sizeof(uniforms), &uAddr) &&
                            ctx->vsArgTable4) {
                            id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
                            [enc4 setViewport:vp];
                            [enc4 setScissorRect:sc];
                            [enc4 setCullMode:MTLCullModeNone];
                            [enc4 setTriangleFillMode:MTLTriangleFillModeFill];
                            [enc4 setDepthClipMode:MTLDepthClipModeClip];
                            [enc4 setDepthBias:0.0f slopeScale:0.0f clamp:0.0f];
                            [enc4 setRenderPipelineState:inPassPso];
                            [enc4 setDepthStencilState:dsState];
                            [enc4 setStencilReferenceValue:(stencil_value & 0xFFu)];
                            [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setAddress:uAddr atIndex:30];
                            rbx_metal::PrepareM4RenderDrawLocked(ctx, enc4, /*isIndirect=*/false, /*isClear=*/true);
                            [enc4 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                            drewInPass = true;
                        }
                    }
                } else
#endif
                if (ctx->renderEnc) {
                    id<MTLRenderCommandEncoder> enc = ctx->renderEnc;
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
                    drewInPass = true;
                }
                if (drewInPass) {
                    RestoreDynamicRenderStateLocked(ctx);
                    it->second.lastActiveCmdTag = ctx->activeCmdTag;
                    it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                    rbx_metal::MarkTextureGpuWrittenLocked(ctx, it->first, it->second.lastUsedCmdSeq);
                    rbx_metal::TouchAliasSourceBufferLocked(ctx, it->second, it->second.lastUsedCmdSeq, /*isWrite=*/true);
                    rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dTex);
                    return RBX_METAL_OK;
                }
            }
        }

        if (it->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) {
            return RBX_METAL_ERR_UNSUPPORTED;
        }
        bool fullDsClear = (x == 0u && y == 0u && cw == rtW && ch == rtH &&
                            (!doStencil || (sMask & 0xFFu) == 0xFFu));
        if (fullDsClear) {
            rbx_metal::EndActiveEncodersLocked(ctx, /*replayInPassShadows=*/true, /*keepReplayComputeEnc4=*/false, /*deferInPassShadows=*/ctx->useMetal4Commands);
            if (!rbx_metal::EnsureActiveCommandBufferLocked(ctx)) return RBX_METAL_ERR_INTERNAL;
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
            id enc = rbx_metal::OpenRenderEncoderFromM3DescLocked(ctx, rp, false, /*persistentPass=*/false, /*clearOnlyPass=*/true);
            if (!enc) return RBX_METAL_ERR_INTERNAL;
            rbx_metal::EndOneShotRenderEncoderLocked(ctx, enc, /*clearOnlyPass=*/true);
            it->second.lastActiveCmdTag = ctx->activeCmdTag;
            it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
            rbx_metal::MarkTextureGpuWrittenLocked(ctx, it->first, it->second.lastUsedCmdSeq);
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

        rbx_metal::EndActiveEncodersLocked(ctx, /*replayInPassShadows=*/true, /*keepReplayComputeEnc4=*/false, /*deferInPassShadows=*/ctx->useMetal4Commands);
        if (!rbx_metal::EnsureActiveCommandBufferLocked(ctx)) return RBX_METAL_ERR_INTERNAL;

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

        id encRaw = rbx_metal::OpenRenderEncoderFromM3DescLocked(ctx, rp, false, /*persistentPass=*/false);
        if (!encRaw) return RBX_METAL_ERR_INTERNAL;

        MTLViewport vp{0.0, 0.0, static_cast<double>(rtW), static_cast<double>(rtH), 0.0, 1.0};
        MTLScissorRect sc{x, y, cw, ch};
#if RBX_HAS_METAL4_SDK
        if (ctx->useMetal4Commands) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                uint64_t uAddr = 0ull;
                if (!rbx_metal::CopyInlineToArgRingLocked(ctx, &uniforms, sizeof(uniforms), &uAddr) ||
                    !ctx->vsArgTable4) {
                    rbx_metal::EndOneShotRenderEncoderLocked(ctx, encRaw);
                    return RBX_METAL_ERR_OOM;
                }
                id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)encRaw;
                [enc4 setViewport:vp];
                [enc4 setScissorRect:sc];
                [enc4 setRenderPipelineState:pso];
                [enc4 setDepthStencilState:dsState];
                [enc4 setStencilReferenceValue:(stencil_value & 0xFFu)];
                [(id<MTL4ArgumentTable>)ctx->vsArgTable4 setAddress:uAddr atIndex:30];
                [enc4 drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            }
        } else
#endif
        {
            id<MTLRenderCommandEncoder> enc = (id<MTLRenderCommandEncoder>)encRaw;
            [enc setViewport:vp];
            [enc setScissorRect:sc];
            [enc setRenderPipelineState:pso];
            [enc setDepthStencilState:dsState];
            [enc setStencilReferenceValue:(stencil_value & 0xFFu)];
            [enc setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:30];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
        rbx_metal::EndOneShotRenderEncoderLocked(ctx, encRaw);
        it->second.lastActiveCmdTag = ctx->activeCmdTag;
        it->second.lastUsedCmdSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        rbx_metal::MarkTextureGpuWrittenLocked(ctx, it->first, it->second.lastUsedCmdSeq);
        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, dTex);
        return RBX_METAL_OK;
    }
}

uint32_t rbx_metal_cmd_is_render_pass_active(rbx_metal_device_t device) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return 0u;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return rbx_metal::HasActiveRenderEncLocked(ctx) ? 1u : 0u;
}

static rbx_metal_status_t ApplyRenderPipelineLocked(
    rbx_metal::DeviceContext *ctx,
    rbx_metal_pipeline_t pipeline) {
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) return RBX_METAL_ERR_INVALID_ARG;
    auto it = ctx->pipelines.find(pipeline);
    if (it == ctx->pipelines.end() || it->second.isCompute || !it->second.renderPso) {
        return RBX_METAL_ERR_INVALID_ARG;
    }
    const auto &prec = it->second;
    bool compatible = (prec.sampleCount == ctx->activeSampleCount) &&
                      (prec.depthStencilAgnostic != 0u ||
                       ((prec.depthFormat == ctx->activeDepthFormat) &&
                        (prec.stencilFormat == ctx->activeStencilFormat)));
    for (uint32_t i = 0u; i < 8u && compatible; ++i) {
        if (prec.colorFormats[i] != ctx->activeColorFormats[i]) {
            compatible = false;
        }
    }
    if (!compatible) {
        ctx->boundRenderPso = nil;
        ctx->boundRenderReqVertMask = 0u;
        ctx->boundRenderReqFragMask = 0u;
        std::memset(ctx->boundVbLayouts, 0, sizeof(ctx->boundVbLayouts));
        return RBX_METAL_ERR_PIPELINE;
    }
    if (ctx->boundRenderPso != prec.renderPso) {
#if RBX_HAS_METAL4_SDK
        if (ctx->renderEnc4) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                [(id<MTL4RenderCommandEncoder>)ctx->renderEnc4 setRenderPipelineState:prec.renderPso];
            }
        } else
#endif
        if (ctx->renderEnc) {
            [ctx->renderEnc setRenderPipelineState:prec.renderPso];
        }
        ctx->boundRenderPso = prec.renderPso;
        ctx->boundVsReadsTextures = prec.vsReadsTextures;
    }
    ctx->boundRenderReqVertMask = prec.requiredVertexBufMask;
    ctx->boundRenderReqFragMask = prec.requiredFragmentBufMask;
    std::memcpy(ctx->boundVbLayouts, prec.vbLayouts, sizeof(ctx->boundVbLayouts));
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_set_render_pipeline(
    rbx_metal_device_t device,
    rbx_metal_pipeline_t pipeline) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ApplyRenderPipelineLocked(ctx, pipeline);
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
#if RBX_HAS_METAL4_SDK
        if (ctx->useMetal4Commands) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                id<MTL4ComputeCommandEncoder> enc4 = rbx_metal::EnsureM4ComputeEncoderLocked(ctx);
                if (!enc4) return RBX_METAL_ERR_INTERNAL;
                if (ctx->boundComputePso != it->second.computePso) {
                    [enc4 setComputePipelineState:it->second.computePso];
                    ctx->boundComputePso = it->second.computePso;
                }
                if (ctx->m4ComputeBoundPsoHandle != pipeline) {
                    ctx->m4ComputeBoundPsoHandle = pipeline;
                }
                ctx->boundTgX = it->second.tgSizeX;
                ctx->boundTgY = it->second.tgSizeY;
                ctx->boundTgZ = it->second.tgSizeZ;
                ctx->boundComputeReqBufMask = it->second.requiredComputeBufMask;
                return RBX_METAL_OK;
            }
        }
#endif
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

static rbx_metal_status_t ApplyDepthStencilStateLocked(
    rbx_metal::DeviceContext *ctx,
    const rbx_metal_depth_stencil_desc_t *desc,
    uint32_t front_stencil_ref,
    uint32_t back_stencil_ref) {
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) return RBX_METAL_OK;

    uint64_t key = HashDepthStencil(*desc);
    id<MTLDepthStencilState> ds = nil;
    auto it = ctx->depthStencilCache.find(key);
    if (it != ctx->depthStencilCache.end()) {
        ds = it->second;
    } else {
        @autoreleasepool {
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
    }
    bool sameDs = ctx->encDsStateValid && (ds == nil || ctx->lastBoundDsState == ds);
    bool sameRefs = ctx->encDsStateValid &&
                    ctx->lastFrontStencilRef == front_stencil_ref &&
                    ctx->lastBackStencilRef == back_stencil_ref;
    if (sameDs && sameRefs) {
        return RBX_METAL_OK;
    }
    if (ds) {
        ctx->lastBoundDsState = ds;
    }
    ctx->lastFrontStencilRef = front_stencil_ref;
    ctx->lastBackStencilRef = back_stencil_ref;
    ctx->encDsStateValid = (ds != nil);
#if RBX_HAS_METAL4_SDK
    if (ctx->renderEnc4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
            if (ds && !sameDs) [enc4 setDepthStencilState:ds];
            if (!sameRefs) {
                if (front_stencil_ref == back_stencil_ref) {
                    [enc4 setStencilReferenceValue:front_stencil_ref];
                } else {
                    [enc4 setStencilFrontReferenceValue:front_stencil_ref backReferenceValue:back_stencil_ref];
                }
            }
        }
    } else
#endif
    if (ctx->renderEnc) {
        if (ds && !sameDs) [ctx->renderEnc setDepthStencilState:ds];
        if (!sameRefs) {
            if (front_stencil_ref == back_stencil_ref) {
                [ctx->renderEnc setStencilReferenceValue:front_stencil_ref];
            } else {
                [ctx->renderEnc setStencilFrontReferenceValue:front_stencil_ref backReferenceValue:back_stencil_ref];
            }
        }
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_set_depth_stencil_state(
    rbx_metal_device_t device,
    const rbx_metal_depth_stencil_desc_t *desc,
    uint32_t front_stencil_ref,
    uint32_t back_stencil_ref) {
    if (!desc) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ApplyDepthStencilStateLocked(ctx, desc, front_stencil_ref, back_stencil_ref);
}

static rbx_metal_status_t ApplyRasterizerStateLocked(
    rbx_metal::DeviceContext *ctx,
    uint32_t cull_mode,
    uint32_t front_face,
    uint32_t depth_clip_mode,
    uint32_t fill_mode,
    float bias_slope,
    float bias_units,
    float bias_clamp) {
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) return RBX_METAL_OK;

    MTLCullMode mc = MTLCullModeNone;
    if (cull_mode == 1u) mc = MTLCullModeFront;
    else if (cull_mode == 2u) mc = MTLCullModeBack;
    MTLWinding winding = (front_face == 0u ? MTLWindingClockwise : MTLWindingCounterClockwise);
    MTLDepthClipMode clipMode = (depth_clip_mode != 0u ? MTLDepthClipModeClamp : MTLDepthClipModeClip);
    MTLTriangleFillMode fmode = (fill_mode != 0u ? MTLTriangleFillModeLines : MTLTriangleFillModeFill);
    float bUnits = std::isfinite(bias_units) ? bias_units : 0.0f;
    float bSlope = std::isfinite(bias_slope) ? bias_slope : 0.0f;
    float bClamp = std::isfinite(bias_clamp) ? bias_clamp : 0.0f;

    bool valid = ctx->encRasterStateValid;
    bool diffCull = !valid || ctx->lastCullMode != mc;
    bool diffWind = !valid || ctx->lastFrontWinding != winding;
    bool diffClip = !valid || ctx->lastDepthClipMode != clipMode;
    bool diffFill = !valid || ctx->lastFillMode != fmode;
    bool diffBias = !valid || ctx->lastBiasUnits != bUnits || ctx->lastBiasSlope != bSlope || ctx->lastBiasClamp != bClamp;
    if (!diffCull && !diffWind && !diffClip && !diffFill && !diffBias) {
        return RBX_METAL_OK;
    }

    ctx->lastCullMode = mc;
    ctx->lastFrontWinding = winding;
    ctx->lastDepthClipMode = clipMode;
    ctx->lastFillMode = fmode;
    ctx->lastBiasUnits = bUnits;
    ctx->lastBiasSlope = bSlope;
    ctx->lastBiasClamp = bClamp;
    ctx->encRasterStateValid = true;

#if RBX_HAS_METAL4_SDK
    if (ctx->renderEnc4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
            if (diffCull) [enc4 setCullMode:mc];
            if (diffWind) [enc4 setFrontFacingWinding:winding];
            if (diffClip) [enc4 setDepthClipMode:clipMode];
            if (diffFill) [enc4 setTriangleFillMode:fmode];
            if (diffBias) [enc4 setDepthBias:bUnits slopeScale:bSlope clamp:bClamp];
        }
    } else
#endif
    if (ctx->renderEnc) {
        if (diffCull) [ctx->renderEnc setCullMode:mc];
        if (diffWind) [ctx->renderEnc setFrontFacingWinding:winding];
        if (diffClip) [ctx->renderEnc setDepthClipMode:clipMode];
        if (diffFill) [ctx->renderEnc setTriangleFillMode:fmode];
        if (diffBias) [ctx->renderEnc setDepthBias:bUnits slopeScale:bSlope clamp:bClamp];
    }
    return RBX_METAL_OK;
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
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ApplyRasterizerStateLocked(ctx, cull_mode, front_face, depth_clip_mode, fill_mode, bias_slope, bias_units, bias_clamp);
}

static rbx_metal_status_t ApplyBlendColorLocked(
    rbx_metal::DeviceContext *ctx,
    float r,
    float g,
    float b,
    float a) {
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) return RBX_METAL_OK;
    float rr = std::isfinite(r) ? r : 0.0f;
    float gg = std::isfinite(g) ? g : 0.0f;
    float bb = std::isfinite(b) ? b : 0.0f;
    float aa = std::isfinite(a) ? a : 0.0f;
    if (ctx->encBlendColorValid &&
        ctx->lastBlendColor[0] == rr &&
        ctx->lastBlendColor[1] == gg &&
        ctx->lastBlendColor[2] == bb &&
        ctx->lastBlendColor[3] == aa) {
        return RBX_METAL_OK;
    }
    ctx->lastBlendColor[0] = rr;
    ctx->lastBlendColor[1] = gg;
    ctx->lastBlendColor[2] = bb;
    ctx->lastBlendColor[3] = aa;
    ctx->encBlendColorValid = true;
#if RBX_HAS_METAL4_SDK
    if (ctx->renderEnc4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            [(id<MTL4RenderCommandEncoder>)ctx->renderEnc4 setBlendColorRed:rr green:gg blue:bb alpha:aa];
        }
    } else
#endif
    if (ctx->renderEnc) {
        [ctx->renderEnc setBlendColorRed:rr green:gg blue:bb alpha:aa];
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_set_blend_color(
    rbx_metal_device_t device,
    float r,
    float g,
    float b,
    float a) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ApplyBlendColorLocked(ctx, r, g, b, a);
}

static rbx_metal_status_t ApplyViewportsLocked(
    rbx_metal::DeviceContext *ctx,
    const rbx_metal_viewport_t *viewports,
    uint32_t count) {
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) return RBX_METAL_OK;
    uint32_t n = std::min(count, 16u);
    MTLViewport vps[16];
    auto finiteOr = [](float v, float fallback) -> float {
        return std::isfinite(v) ? v : fallback;
    };
    bool same = ctx->encViewportsValid && (ctx->lastViewportCount == n);
    for (uint32_t i = 0u; i < n; ++i) {
        double vx = std::clamp(static_cast<double>(finiteOr(viewports[i].x, 0.0f)), -32768.0, 32768.0);
        double vy = std::clamp(static_cast<double>(finiteOr(viewports[i].y, 0.0f)), -32768.0, 32768.0);
        double vw = std::clamp(static_cast<double>(finiteOr(viewports[i].width, 0.0f)), 0.0, 32768.0);
        double vh = std::clamp(static_cast<double>(finiteOr(viewports[i].height, 0.0f)), 0.0, 32768.0);
        double zn = static_cast<double>(std::clamp(finiteOr(viewports[i].znear, 0.0f), 0.0f, 1.0f));
        double zf = static_cast<double>(std::clamp(finiteOr(viewports[i].zfar, 1.0f), 0.0f, 1.0f));
        vps[i] = MTLViewport{vx, vy, vw, vh, zn, zf};
        if (same) {
            const MTLViewport &prev = ctx->lastViewports[i];
            if (prev.originX != vx || prev.originY != vy ||
                prev.width != vw || prev.height != vh ||
                prev.znear != zn || prev.zfar != zf) {
                same = false;
            }
        }
        ctx->lastViewports[i] = vps[i];
    }
    ctx->lastViewportCount = n;
    if (same) {
        return RBX_METAL_OK;
    }
    ctx->encViewportsValid = true;
#if RBX_HAS_METAL4_SDK
    if (ctx->renderEnc4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
            if (n == 1u) {
                [enc4 setViewport:vps[0]];
            } else {
                [enc4 setViewports:vps count:n];
            }
        }
    } else
#endif
    if (ctx->renderEnc) {
        if (n == 1u) {
            [ctx->renderEnc setViewport:vps[0]];
        } else {
            [ctx->renderEnc setViewports:vps count:n];
        }
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_set_viewports(
    rbx_metal_device_t device,
    const rbx_metal_viewport_t *viewports,
    uint32_t count) {
    if (!viewports || count == 0u) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ApplyViewportsLocked(ctx, viewports, count);
}

static rbx_metal_status_t ApplyScissorsLocked(
    rbx_metal::DeviceContext *ctx,
    const rbx_metal_scissor_t *scissors,
    uint32_t count) {
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) return RBX_METAL_OK;
    uint32_t rtW = ctx->activeRenderWidth > 0u ? ctx->activeRenderWidth : 16384u;
    uint32_t rtH = ctx->activeRenderHeight > 0u ? ctx->activeRenderHeight : 16384u;
    uint32_t n = std::min(count, 16u);
    MTLScissorRect srs[16];
    bool same = ctx->encScissorsValid && (ctx->lastScissorCount == n);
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
        if (same) {
            const MTLScissorRect &prev = ctx->lastScissors[i];
            if (prev.x != sx || prev.y != sy || prev.width != sw || prev.height != sh) {
                same = false;
            }
        }
        ctx->lastScissors[i] = srs[i];
    }
    ctx->lastScissorCount = n;
    if (same) {
        return RBX_METAL_OK;
    }
    ctx->encScissorsValid = true;
#if RBX_HAS_METAL4_SDK
    if (ctx->renderEnc4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
            if (n == 1u) {
                [enc4 setScissorRect:srs[0]];
            } else {
                [enc4 setScissorRects:srs count:n];
            }
        }
    } else
#endif
    if (ctx->renderEnc) {
        if (n == 1u) {
            [ctx->renderEnc setScissorRect:srs[0]];
        } else {
            [ctx->renderEnc setScissorRects:srs count:n];
        }
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_set_scissors(
    rbx_metal_device_t device,
    const rbx_metal_scissor_t *scissors,
    uint32_t count) {
    if (!scissors || count == 0u) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ApplyScissorsLocked(ctx, scissors, count);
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
        if (rbx_metal::HasActiveRenderEncLocked(ctx)) {
            ctx->inPassHasUntrackedStageBinds = true;
            ctx->m4RenderEncWroteBuffer = true;
            if (!ctx->inPassShadowBufHandles.empty()) {
                ctx->m4SplitStage.fetch_add(1u, std::memory_order_relaxed);
                rbx_metal::EndActiveEncodersLocked(ctx);
                return RBX_METAL_ERR_PIPELINE;
            }
        }

        id<MTLBuffer> mtlBuf = ctx->zeroBuffer;
        uint64_t gpuAddr = ctx->zeroBufferGpuAddr;
        uint64_t effOffset = 0ull;
        if (buffer != 0u) {
            auto it = ctx->buffers.find(buffer);
            if (it != ctx->buffers.end() && it->second.buffer && offset < it->second.sizeBytes) {
                mtlBuf = it->second.buffer;
                gpuAddr = it->second.gpuAddress;
                effOffset = offset;
                uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                rbx_metal::TouchBufferInActiveCmdLocked(
                    ctx, it->second, nextSeq, offset, size, /*isWrite=*/true, /*forceAllDirty=*/(size == 0ull));
            }
        }

        if (stage == RBX_METAL_STAGE_COMPUTE) {
            ctx->m4ComputeDiscreteOpaque = true;
            if (rbx_metal::HasActiveComputeEncLocked(ctx)) {
                ctx->inPassComputeHasUntrackedBinds = true;
                if (!ctx->inPassShadowBufHandles.empty()) {
                    rbx_metal::FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
                }
            }
        }
        BindStageBufferActiveLocked(ctx, stage, mtlBuf, gpuAddr, effOffset, slot);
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
                    rbx_metal::MarkTextureGpuWrittenLocked(ctx, it->first, it->second.lastUsedCmdSeq);
                    rbx_metal::TouchAliasSourceBufferLocked(ctx, it->second, it->second.lastUsedCmdSeq, /*isWrite=*/true);
                }
            }
        }

        if (stage == RBX_METAL_STAGE_COMPUTE) {
            ctx->m4ComputeDiscreteOpaque = true;
        }
        BindStageTextureActiveLocked(ctx, stage, mtlTex, slot);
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

        BindStageSamplerActiveLocked(ctx, stage, mtlSamp, slot);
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
    if (ctx->activeRenderWriteBuffers[0].empty() && ctx->activeRenderWriteBuffers[1].empty() &&
        ctx->activeRenderDirtyFallbacks[0].empty() && ctx->activeRenderDirtyFallbacks[1].empty() &&
        ctx->activeRenderBindlessDirtyFallbacks[0].empty() && ctx->activeRenderBindlessDirtyFallbacks[1].empty()) {
        return;
    }
    for (int st = 0; st < 2; ++st) {
        for (uint64_t bufHandle : ctx->activeRenderWriteBuffers[st]) {
            auto bit = ctx->buffers.find(bufHandle);
            if (bit != ctx->buffers.end()) {
                rbx_metal::BumpBufferWriteGenerationLocked(ctx, bit->second);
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
            rbx_metal::BumpBufferWriteGenerationLocked(ctx, bit->second);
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
        if (ctx->zeroBuffer) {
            BindStageBufferActiveLocked(ctx, stage, ctx->zeroBuffer, ctx->zeroBufferGpuAddr, 0ull, buffer_slot);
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
    uint64_t chosenGpuAddr = 0ull;
    bool isSamplerOnlyBind = false;
    if (wantKind == 2u) {
        chosenBuf = EnsureSampArgBufferLocked(ctx, rec, &chosenGpuAddr);
        isSamplerOnlyBind = true;
    } else if (wantKind == 1u || wantKind == 4u) {
        chosenBuf = rec.texArgBuffer;
        chosenGpuAddr = rec.texArgBufferGpuAddr;
    } else if (wantKind == 3u) {
        uint32_t stride = (wantSampOff > 0u) ? wantSampOff : rec.count;
        chosenBuf = (stride == rec.count)
            ? EnsureCombinedArgBufferLocked(ctx, rec, &chosenGpuAddr)
            : EnsureStridedCombinedBufferLocked(ctx, rec, stride, &chosenGpuAddr);
    } else {
        if (rec.hasSamplers && !rec.hasTextures) {
            chosenBuf = EnsureSampArgBufferLocked(ctx, rec, &chosenGpuAddr);
            isSamplerOnlyBind = true;
        } else if (rec.hasTextures && rec.hasSamplers) {
            chosenBuf = EnsureCombinedArgBufferLocked(ctx, rec, &chosenGpuAddr);
        } else {
            chosenBuf = rec.texArgBuffer;
            chosenGpuAddr = rec.texArgBufferGpuAddr;
        }
    }
    if (!chosenBuf) {
        return RBX_METAL_ERR_INVALID_ARG;
    }

    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    if (!isSamplerOnlyBind) {
        if (ctx->useMetal4Commands) {
            if (rec.fallbackListDirty) {
                rec.trackedFallbackHandles.clear();
                if (!rec.fallbackHandleRefCount.empty()) {
                    rec.trackedFallbackHandles.reserve(rec.fallbackHandleRefCount.size());
                    for (const auto &fkv : rec.fallbackHandleRefCount) {
                        if (fkv.first != 0ull && fkv.second > 0u) {
                            rec.trackedFallbackHandles.push_back(fkv.first);
                        }
                    }
                }
                rec.fallbackListDirty = false;
            }
            if (rec.trackedDirty) {
                rec.trackedDirty = false;
                rec.trackedResourcesM3Pending = true;
            }
        } else if (rec.trackedDirty || rec.trackedResourcesM3Pending) {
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
            rec.trackedResourcesM3Pending = false;
        }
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
                if (rec.isImage != 0u) {
                    rbx_metal::MarkTextureGpuWrittenLocked(ctx, fbHandle, nextSeq);
                } else {
                    rbx_metal::MarkTextureGpuBoundLocked(ctx, fbHandle);
                }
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
                        rbx_metal::TouchBufferInActiveCmdLocked(
                            ctx,
                            sbt->second,
                            nextSeq,
                            ft->second.sourceBufferOffset,
                            ft->second.sourceBufferSize,
                            /*isWrite=*/(rec.isImage != 0u),
                            /*forceAllDirty=*/(ft->second.sourceBufferSize == 0ull));
                    }
                }
            }
        }
    }

    auto flushBindlessUse = [&](bool isCompute, MTLRenderStages renderStages) {
        if (isSamplerOnlyBind) return;
        // Metal 4 residency is queue-wide via MTLResidencySet (FlushEncoderUseBatchLocked is a
        // no-op). Skip the 7,000+ texture useResources scan and mark active bindless in O(1).
        if (ctx->useMetal4Commands) {
            if (rec.hasTextures != 0u) {
                ctx->activeCmdHasBindlessTextures = true;
            }
            return;
        }
        if (rec.trackedResources.empty()) return;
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
                if (after > before && rec.hasTextures != 0u) {
                    if (!isCompute && ([((id<MTLTexture>)r) usage] & MTLTextureUsageRenderTarget) != 0) {
                        rbx_metal::PushM4DirtyRenderTexKeyLocked(
                            ctx, tit->second.rootKey ? tit->second.rootKey : rbx_metal::TextureRootKeyLocked((id<MTLTexture>)r));
                    }
                    if (canWrite) {
                        rbx_metal::MarkTextureGpuWrittenLocked(ctx, tit->first, nextSeq);
                    } else if (!tit->second.everBoundToGpu) {
                        rbx_metal::MarkTextureGpuBoundLocked(ctx, tit->first);
                    }
                    if (tit->second.lastActiveCmdTag != ctx->activeCmdTag) {
                        tit->second.lastActiveCmdTag = ctx->activeCmdTag;
                        tit->second.lastUsedCmdSeq = nextSeq;
                        rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, (id<MTLTexture>)r);
                    }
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
                        if (rec.hasTextures != 0u) {
                            if (!isCompute && ([((id<MTLTexture>)r) usage] & MTLTextureUsageRenderTarget) != 0) {
                                rbx_metal::PushM4DirtyRenderTexKeyLocked(ctx, rbx_metal::TextureRootKeyLocked((id<MTLTexture>)r));
                            }
                            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, (id<MTLTexture>)r);
                        }
                    }
                } else {
                    if ((mask & (readBit | writeBit)) == 0u) {
                        outRead.push_back(r);
                        mask |= readBit;
                        if (rec.hasTextures != 0u) {
                            if (!isCompute && ([((id<MTLTexture>)r) usage] & MTLTextureUsageRenderTarget) != 0) {
                                rbx_metal::PushM4DirtyRenderTexKeyLocked(ctx, rbx_metal::TextureRootKeyLocked((id<MTLTexture>)r));
                            }
                            rbx_metal::MarkTextureUsedInActiveCmdLocked(ctx, (id<MTLTexture>)r);
                        }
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
        if (!rbx_metal::HasActiveComputeEncLocked(ctx)) return RBX_METAL_OK;
        if (boundSet < 12u && !isSamplerOnlyBind) {
            // Read-only bindless texture_buffer arrays (isBuffer != 0, isImage == 0) only read
            // textures/TBO-aliased buffers (all writes to textures or textureAliasCount > 0 buffers
            // set m4ComputeBlitWroteTexture / m4ComputeDispatchWroteTexture), so they must not
            // mark the compute dispatch as an opaque memory writer.
            if ((rec.isImage != 0u || wantKind == 4u) && rec.hasTextures != 0u) {
                if (rec.isBuffer != 0u) {
                    ctx->m4ComputeBoundSetOpaque[boundSet] = true;
                } else {
                    ctx->m4ComputeBoundSetReadsTex[boundSet] = true;
                    ctx->m4ComputeBoundSetReadTexOpaque[boundSet] = true;
                    ctx->m4ComputeBoundSetWritesTex[boundSet] = true;
                    ctx->m4ComputeBoundSetWriteTexOpaque[boundSet] = true;
                }
            } else if (rec.hasTextures != 0u) {
                ctx->m4ComputeBoundSetReadsTex[boundSet] = true;
                ctx->m4ComputeBoundSetReadTexOpaque[boundSet] = true;
            }
        }
        BindStageBufferActiveLocked(ctx, stage, chosenBuf, chosenGpuAddr, 0ull, buffer_slot);
        flushBindlessUse(true, 0);
    } else if (rbx_metal::HasActiveRenderEncLocked(ctx)) {
        BindStageBufferActiveLocked(ctx, stage, chosenBuf, chosenGpuAddr, 0ull, buffer_slot);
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
        if (stage == RBX_METAL_STAGE_COMPUTE) {
            ctx->m4ComputeDiscreteOpaque = true;
        }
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
        if (!rbx_metal::HasActiveRenderEncLocked(ctx) || slot > 30u) return RBX_METAL_OK;

        id<MTLBuffer> mtlBuf = ctx->zeroBuffer;
        uint64_t gpuAddr = ctx->zeroBufferGpuAddr;
        uint64_t effOffset = 0ull;
        if (buffer != 0u) {
            FlushDirtyFallbackForBufferLocked(ctx, buffer);
            if (slot <= 30u && rbx_metal::HasActiveRenderEncLocked(ctx)) {
                auto it = ctx->buffers.find(buffer);
                if (it != ctx->buffers.end() && it->second.buffer && offset < it->second.sizeBytes) {
                    mtlBuf = it->second.buffer;
                    gpuAddr = it->second.gpuAddress;
                    effOffset = offset;
                    ctx->inPassBoundVbs[slot] = rbx_metal::InPassBoundVbRecord{buffer, offset, 0ull, 1u, 0u, 0u};
                } else {
                    ctx->inPassBoundVbs[slot] = rbx_metal::InPassBoundVbRecord{};
                }
            }
        } else {
            ctx->inPassBoundVbs[slot] = rbx_metal::InPassBoundVbRecord{};
        }
        if (!rbx_metal::HasActiveRenderEncLocked(ctx)) return RBX_METAL_OK;
        BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_VERTEX, mtlBuf, gpuAddr, effOffset, slot);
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
        uint64_t bytes = static_cast<uint64_t>(std::min(count, 64u) * sizeof(uint32_t));
        BindStageBytesActiveLocked(ctx, stage, sizes, bytes, rbx_metal::kBufferSizeSlot);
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
            uint64_t align = std::max<uint64_t>(rec.setArgAlignment[s], 16ull);
            __unsafe_unretained id<MTLBuffer> buf = nil;
            uint64_t off = 0u;
            if (!rbx_metal::AllocateArgSpaceLocked(ctx, len, align, &buf, &off)) {
                return RBX_METAL_ERR_OOM;
            }
            __unsafe_unretained id<MTLArgumentEncoder> enc = rec.setArgEncoders[s];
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
                        __unsafe_unretained id<MTLTexture> dt = rbx_metal::GetDummyTextureForType(ctx, def.texType);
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
    if (!ctx || !rbx_metal::HasActiveRenderEncLocked(ctx) || !ctx->zeroBuffer) return;
    uint32_t missingV = ctx->boundRenderReqVertMask & ~ctx->boundVertexBufMask;
    while (missingV != 0u) {
        uint32_t slot = static_cast<uint32_t>(__builtin_ctz(missingV));
        missingV &= (missingV - 1u);
        if (slot <= 30u) {
            BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_VERTEX, ctx->zeroBuffer, ctx->zeroBufferGpuAddr, 0ull, slot);
        }
    }
    uint32_t missingF = ctx->boundRenderReqFragMask & ~ctx->boundFragmentBufMask;
    while (missingF != 0u) {
        uint32_t slot = static_cast<uint32_t>(__builtin_ctz(missingF));
        missingF &= (missingF - 1u);
        if (slot <= 30u) {
            BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_FRAGMENT, ctx->zeroBuffer, ctx->zeroBufferGpuAddr, 0ull, slot);
        }
    }
}

static void EnsureBoundComputeBuffersLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx || !rbx_metal::HasActiveComputeEncLocked(ctx) || !ctx->zeroBuffer) return;
    uint32_t missingC = ctx->boundComputeReqBufMask & ~ctx->boundComputeBufMask;
    while (missingC != 0u) {
        uint32_t slot = static_cast<uint32_t>(__builtin_ctz(missingC));
        missingC &= (missingC - 1u);
        if (slot <= 30u) {
            BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_COMPUTE, ctx->zeroBuffer, ctx->zeroBufferGpuAddr, 0ull, slot);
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

        if (stage == RBX_METAL_STAGE_COMPUTE && rbx_metal::HasActiveComputeEncLocked(ctx)) {
            ctx->inPassComputeHasUntrackedBinds = true;
            if (!ctx->inPassShadowBufHandles.empty()) {
                rbx_metal::FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
            }
        }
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
                uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
                rbx_metal::TouchBufferInActiveCmdLocked(
                    ctx, bit->second, nextSeq, offset, 0ull, /*isWrite=*/isWritableBuf, /*forceAllDirty=*/true);
                if (isWritableBuf) {
                    if (stage == RBX_METAL_STAGE_COMPUTE) {
                        PushUniqueU64Bounded(ctx->activeComputeWriteBuffers, buffer);
                    } else {
                        int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
                        PushUniqueU64Bounded(ctx->activeRenderWriteBuffers[stIdx], buffer);
                        ctx->m4RenderEncWroteBuffer = true;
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
                if (canWrite) {
                    rbx_metal::MarkTextureGpuWrittenLocked(ctx, texture, tit->second.lastUsedCmdSeq);
                } else {
                    rbx_metal::MarkTextureGpuBoundLocked(ctx, texture);
                }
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
        if (stage != RBX_METAL_STAGE_COMPUTE && rbx_metal::HasActiveRenderEncLocked(ctx)) {
            ctx->inPassHasUntrackedStageBinds = true;
            ctx->m4RenderEncWroteBuffer = true;
            if (!ctx->inPassShadowBufHandles.empty()) {
                ctx->m4SplitStage.fetch_add(1u, std::memory_order_relaxed);
                rbx_metal::EndActiveEncodersLocked(ctx);
                sa.shaderHandle = 0u;
                sa.usedReadRes.clear();
                sa.usedWriteRes.clear();
                sa.pendingBufferSizes.clear();
                return RBX_METAL_ERR_PIPELINE;
            }
        }
        if (stage == RBX_METAL_STAGE_COMPUTE) {
            ctx->m4ComputeDiscreteOpaque = true;
            if (rbx_metal::HasActiveComputeEncLocked(ctx)) {
                ctx->inPassComputeHasUntrackedBinds = true;
                if (!ctx->inPassShadowBufHandles.empty()) {
                    rbx_metal::FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
                }
            }
        }

        bool wroteAnySetBufSizes = false;
        for (uint32_t s = 0u; s < 4u; ++s) {
            if (!sa.setUsed[s] || !sa.setBuf[s] || sa.setSlot[s] > 30u) continue;

            if (sa.setBufSizesId[s] != UINT32_MAX && !sa.pendingBufferSizes.empty() && sa.setEnc[s]) {
                __unsafe_unretained id<MTLBuffer> szBuf = nil;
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

            uint64_t argBaseAddr = (sa.setBuf[s] == ctx->argRingActive) ? ctx->argRingActiveGpuAddr : 0ull;
            BindStageBufferActiveLocked(ctx, stage, sa.setBuf[s], argBaseAddr, sa.setOff[s], sa.setSlot[s]);
        }

        if (!sa.pendingBufferSizes.empty() && !wroteAnySetBufSizes) {
            uint64_t szBytes = static_cast<uint64_t>(std::min<size_t>(sa.pendingBufferSizes.size(), 64u) * sizeof(uint32_t));
            if (szBytes > 0u) {
                BindStageBytesActiveLocked(ctx, stage, sa.pendingBufferSizes.data(), szBytes, rbx_metal::kBufferSizeSlot);
            }
        }

        if (!ctx->useMetal4Commands && (!sa.usedWriteRes.empty() || !sa.usedReadRes.empty())) {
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

static rbx_metal::InPassShadowLookup ResolveInPassBufferForReadLocked(
    rbx_metal::DeviceContext *ctx,
    const rbx_metal::BufferRecord &rec,
    uint64_t offset,
    uint64_t span,
    id<MTLBuffer> __unsafe_unretained *outBuf,
    uint64_t *outGpuAddr,
    uint64_t *outEffOffset,
    uint64_t *outSpanClamp) {
    const rbx_metal::BufferInPassShadow *sh = nullptr;
    auto lk = rbx_metal::LookupInPassShadowLocked(rec, offset, span, &sh);
    if (lk == rbx_metal::InPassShadowLookup::Covered && sh && sh->shadowBuf) {
        if (outBuf) *outBuf = sh->shadowBuf;
        if (outGpuAddr) *outGpuAddr = sh->shadowBufGpuAddr;
        if (outEffOffset) *outEffOffset = sh->shadowOff + (offset - sh->start);
        if (outSpanClamp) *outSpanClamp = sh->end - offset;
        return lk;
    }
    if (lk == rbx_metal::InPassShadowLookup::Partial &&
        ctx &&
        span > 0ull &&
        span <= rbx_metal::kInPassShadowMaxWriteBytes &&
        offset <= rec.sizeBytes &&
        span <= rec.sizeBytes - offset &&
        rec.hostPtr != nullptr &&
        !rbx_metal::DoesRangeOverlapTextureAliasLocked(rec, offset, span) &&
        !rbx_metal::DoesRangeOverlapNonAliasSourceBufTexLocked(ctx, rec, offset, span)) {
        uint64_t completedSeq = ctx->asyncState
            ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
            : 0ull;
        if (completedSeq < rec.lastGpuMutateSeq) {
            completedSeq = rbx_metal::RefreshCompletedCmdSeqLocked(ctx);
        }
        uint64_t completedM4Tick = ctx->useMetal4Commands
            ? rbx_metal::Metal4CompletedTickLocked(ctx)
            : 0ull;
        if (!rbx_metal::DoesBufferRangeHavePendingGpuWriteLocked(
                ctx, rec, offset, span, completedSeq, completedM4Tick)) {
            uint64_t end = offset + span;
            auto it = std::lower_bound(
                rec.inPassShadows.begin(), rec.inPassShadows.end(), offset,
                [](const rbx_metal::BufferInPassShadow &s, uint64_t off) { return s.end <= off; });
            bool allHaveHost = true;
            for (auto cur = it; cur != rec.inPassShadows.end() && cur->start < end; ++cur) {
                if (!cur->shadowHostPtr) {
                    allHaveHost = false;
                    break;
                }
            }
            if (allHaveHost) {
#if TARGET_OS_OSX
                uint64_t baseAlign = ((offset & 255ull) == 0ull) ? 256ull : 16ull;
#else
                uint64_t baseAlign = 16ull;
#endif
                uint64_t subAlign = offset & 15ull;
                __unsafe_unretained id<MTLBuffer> ringBuf = nil;
                uint64_t allocOff = 0ull;
                if (rbx_metal::AllocateUploadSpaceLocked(ctx, span + subAlign, baseAlign, &ringBuf, &allocOff) &&
                    ringBuf) {
                    uint8_t *basePtr = (ringBuf == ctx->uploadRingActive && ctx->uploadRingActivePtr)
                        ? ctx->uploadRingActivePtr
                        : static_cast<uint8_t *>([ringBuf contents]);
                    if (basePtr) {
                        uint64_t effOff = allocOff + subAlign;
                        uint8_t *dstPtr = basePtr + effOff;
                        std::memcpy(dstPtr, static_cast<const uint8_t *>(rec.hostPtr) + offset, static_cast<size_t>(span));
                        for (auto cur = it; cur != rec.inPassShadows.end() && cur->start < end; ++cur) {
                            uint64_t ovS = std::max(offset, cur->start);
                            uint64_t ovE = std::min(end, cur->end);
                            if (ovE > ovS) {
                                std::memcpy(
                                    dstPtr + (ovS - offset),
                                    cur->shadowHostPtr + (ovS - cur->start),
                                    static_cast<size_t>(ovE - ovS));
                            }
                        }
                        uint64_t baseGpu = (ringBuf == ctx->uploadRingActive && ctx->uploadRingActiveGpuAddr != 0ull)
                            ? ctx->uploadRingActiveGpuAddr
                            : static_cast<uint64_t>([ringBuf gpuAddress]);
                        if (outBuf) *outBuf = ringBuf;
                        if (outGpuAddr) *outGpuAddr = baseGpu;
                        if (outEffOffset) *outEffOffset = effOff;
                        if (outSpanClamp) *outSpanClamp = span;
                        return rbx_metal::InPassShadowLookup::Covered;
                    }
                }
            }
        }
    }
    if (lk == rbx_metal::InPassShadowLookup::Partial && ctx) {
        ctx->m4ShadowPartialMiss.fetch_add(1u, std::memory_order_relaxed);
    }
    return lk;
}

static bool PrepareBoundVertexBuffersForDrawLocked(
    rbx_metal::DeviceContext *ctx,
    bool isNonIndexed,
    uint32_t vertexStart,
    uint32_t vertexCount,
    uint32_t instanceCount,
    uint32_t baseInstance,
    uint64_t nextSeq) {
    if (!ctx) return false;
    for (uint32_t slot = 0u; slot < 31u; ++slot) {
        auto &vb = ctx->inPassBoundVbs[slot];
        if (vb.valid == 0u || vb.bufHandle == 0u) continue;
        const auto &layout = ctx->boundVbLayouts[slot];
        if (isNonIndexed && layout.active == 0u) continue;
        auto bit = ctx->buffers.find(vb.bufHandle);
        if (bit == ctx->buffers.end() || !bit->second.buffer || vb.offset >= bit->second.sizeBytes) {
            continue;
        }
        auto &rec = bit->second;
        uint64_t maxAvail = rec.sizeBytes - vb.offset;
        uint64_t boundSpan = (vb.span > 0ull && vb.span <= maxAvail) ? vb.span : maxAvail;
        uint64_t drawOff = vb.offset;
        uint64_t drawSpan = vb.span;
        bool useExactRange = false;

        if (isNonIndexed) {
            uint64_t stride = layout.stride;
            uint64_t elemBytes = std::max<uint64_t>(stride, layout.minElemBytes);
            uint64_t relStart = 0ull;
            uint64_t relEnd = elemBytes;
            if (layout.stepFunction == 2u || stride == 0ull) {
                relStart = 0ull;
                relEnd = elemBytes;
            } else if (layout.stepFunction == 1u) {
                uint64_t stepRate = std::max<uint64_t>(1ull, layout.stepRate);
                uint64_t bi = static_cast<uint64_t>(baseInstance);
                uint64_t ic = static_cast<uint64_t>(std::max(1u, instanceCount));
                uint64_t firstElem = bi / stepRate;
                uint64_t lastElem = (bi + (ic - 1u)) / stepRate;
                // Cover both Vulkan/Ryujinx (baseInstance + i/stepRate) and Metal (instanceID/stepRate) conventions.
                uint64_t altLastElem = bi + ((ic - 1u) / stepRate);
                if (altLastElem > lastElem) lastElem = altLastElem;
                relStart = (firstElem > UINT64_MAX / stride) ? UINT64_MAX : (firstElem * stride);
                uint64_t lastOff = (lastElem > UINT64_MAX / stride) ? UINT64_MAX : (lastElem * stride);
                relEnd = (lastOff > UINT64_MAX - elemBytes) ? UINT64_MAX : (lastOff + elemBytes);
            } else {
                uint64_t vs = static_cast<uint64_t>(vertexStart);
                uint64_t vc = static_cast<uint64_t>(std::max(1u, vertexCount));
                uint64_t lastElem = vs + (vc - 1u);
                relStart = (vs > UINT64_MAX / stride) ? UINT64_MAX : (vs * stride);
                uint64_t lastOff = (lastElem > UINT64_MAX / stride) ? UINT64_MAX : (lastElem * stride);
                relEnd = (lastOff > UINT64_MAX - elemBytes) ? UINT64_MAX : (lastOff + elemBytes);
            }
            if (relStart < boundSpan) {
                if (relEnd > boundSpan) relEnd = boundSpan;
                if (relEnd > relStart) {
                    drawOff = vb.offset + relStart;
                    drawSpan = relEnd - relStart;
                    useExactRange = true;
                }
            }
            if (!useExactRange) {
                drawOff = vb.offset;
                drawSpan = boundSpan;
            }
        }

        if (!rec.inPassShadows.empty()) {
            __unsafe_unretained id<MTLBuffer> sBuf = nil;
            uint64_t sAddr = 0ull;
            uint64_t sOff = 0ull;
            auto lk = ResolveInPassBufferForReadLocked(
                ctx, rec, drawOff, drawSpan, &sBuf, &sAddr, &sOff, nullptr);
            if (lk == rbx_metal::InPassShadowLookup::Partial) {
                ctx->m4SplitVb.fetch_add(1u, std::memory_order_relaxed);
                rbx_metal::EndActiveEncodersLocked(ctx);
                return false;
            }
            if (lk == rbx_metal::InPassShadowLookup::Covered && sBuf) {
                uint64_t rel = drawOff - vb.offset;
                if (rel == 0ull || sOff >= rel) {
                    BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_VERTEX, sBuf, sAddr, sOff - rel, slot);
                    vb.boundShadow = 1u;
                } else {
                    uint64_t fullSpan = rel + drawSpan;
                    if (fullSpan > rbx_metal::kInPassShadowMaxWriteBytes) {
                        ctx->m4SplitVb.fetch_add(1u, std::memory_order_relaxed);
                        rbx_metal::EndActiveEncodersLocked(ctx);
                        return false;
                    }
                    __unsafe_unretained id<MTLBuffer> mBuf = nil;
                    uint64_t mAddr = 0ull;
                    uint64_t mOff = 0ull;
                    auto mlk = ResolveInPassBufferForReadLocked(
                        ctx, rec, vb.offset, fullSpan, &mBuf, &mAddr, &mOff, nullptr);
                    if (mlk != rbx_metal::InPassShadowLookup::Covered || !mBuf) {
                        ctx->m4SplitVb.fetch_add(1u, std::memory_order_relaxed);
                        rbx_metal::EndActiveEncodersLocked(ctx);
                        return false;
                    }
                    BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_VERTEX, mBuf, mAddr, mOff, slot);
                    vb.boundShadow = 1u;
                }
            } else if (vb.boundShadow != 0u) {
                BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_VERTEX, rec.buffer, rec.gpuAddress, vb.offset, slot);
                vb.boundShadow = 0u;
            }
        } else if (vb.boundShadow != 0u) {
            BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_VERTEX, rec.buffer, rec.gpuAddress, vb.offset, slot);
            vb.boundShadow = 0u;
        }

        if (isNonIndexed) {
            rbx_metal::TouchBufferInActiveCmdLocked(
                ctx, rec, nextSeq, drawOff, drawSpan, /*isWrite=*/false, /*forceAllDirty=*/(drawSpan == 0ull));
        } else if (vb.touchedFull == 0u) {
            rbx_metal::TouchBufferInActiveCmdLocked(
                ctx, rec, nextSeq, vb.offset, vb.span, /*isWrite=*/false, /*forceAllDirty=*/(vb.span == 0ull));
            vb.touchedFull = 1u;
        }
    }
    return true;
}

static bool SyncInPassShadowsForDrawLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx || ctx->inPassShadowGen == ctx->inPassSyncedShadowGen) {
        return true;
    }
    if (ctx->inPassHasUntrackedStageBinds) {
        ctx->m4SplitSync.fetch_add(1u, std::memory_order_relaxed);
        rbx_metal::EndActiveEncodersLocked(ctx);
        return false;
    }
    if (!ctx->inPassShadowBufHandles.empty()) {
        for (int stIdx = 0; stIdx < 2; ++stIdx) {
            uint32_t stage = (stIdx == 0) ? RBX_METAL_STAGE_VERTEX : RBX_METAL_STAGE_FRAGMENT;
            MTLRenderStages rs = (stIdx == 0) ? MTLRenderStageVertex : MTLRenderStageFragment;
            for (int s = 0; s < 2; ++s) {
                auto &recSet = ctx->inPassBoundSets[stIdx][s];
                if (!recSet.valid || recSet.argBufSlot > 30u) continue;
                if (!recSet.directOk || recSet.bufEntriesOverflow || !recSet.srcBytes) {
                    ctx->m4SplitSync.fetch_add(1u, std::memory_order_relaxed);
                    rbx_metal::EndActiveEncodersLocked(ctx);
                    return false;
                }
                uint32_t patchOffs[rbx_metal::InPassBoundStageSetRecord::kMaxInPassBoundStageBufs]{};
                uint64_t patchWords[rbx_metal::InPassBoundStageSetRecord::kMaxInPassBoundStageBufs]{};
                uint8_t patchCount = 0u;
                __unsafe_unretained id<MTLBuffer> usedShadowBufs[16]{};
                uint32_t usedShadowCount = 0u;
                for (uint8_t ei = 0u; ei < recSet.bufEntryCount; ++ei) {
                    const auto &e = recSet.bufEntries[ei];
                    if (e.bufHandle == 0u) continue;
                    auto bit = ctx->buffers.find(e.bufHandle);
                    if (bit == ctx->buffers.end() || bit->second.inPassShadows.empty()) continue;
                    if (e.isWritable != 0u) {
                        if (rbx_metal::HasOverlappingInPassShadowLocked(bit->second, e.offset, e.span)) {
                            ctx->m4SplitSync.fetch_add(1u, std::memory_order_relaxed);
                            rbx_metal::EndActiveEncodersLocked(ctx);
                            return false;
                        }
                        continue;
                    }
                    __unsafe_unretained id<MTLBuffer> sBuf = nil;
                    uint64_t sAddr = 0ull;
                    uint64_t sOff = 0ull;
                    auto lk = ResolveInPassBufferForReadLocked(
                        ctx, bit->second, e.offset, e.span, &sBuf, &sAddr, &sOff, nullptr);
                    if (lk == rbx_metal::InPassShadowLookup::Partial) {
                        ctx->m4SplitSync.fetch_add(1u, std::memory_order_relaxed);
                        rbx_metal::EndActiveEncodersLocked(ctx);
                        return false;
                    }
                    if (lk == rbx_metal::InPassShadowLookup::Covered && sBuf) {
                        if (static_cast<size_t>(e.byteOffset) + sizeof(uint64_t) > recSet.alignedBytes) {
                            ctx->m4SplitSync.fetch_add(1u, std::memory_order_relaxed);
                            rbx_metal::EndActiveEncodersLocked(ctx);
                            return false;
                        }
                        uint64_t baseAddr = (sAddr != 0ull) ? sAddr : static_cast<uint64_t>([sBuf gpuAddress]);
                        patchOffs[patchCount] = e.byteOffset;
                        patchWords[patchCount] = baseAddr + sOff;
                        ++patchCount;
                        if (!ctx->useMetal4Commands && usedShadowCount < 16u) {
                            bool dup = false;
                            for (uint32_t k = 0u; k < usedShadowCount; ++k) {
                                if (usedShadowBufs[k] == sBuf) { dup = true; break; }
                            }
                            if (!dup) usedShadowBufs[usedShadowCount++] = sBuf;
                        }
                    }
                }
                if (patchCount > 0u) {
                    __unsafe_unretained id<MTLBuffer> newBuf = nil;
                    uint64_t newOff = 0ull;
                    if (!rbx_metal::AllocateArgSpaceLocked(
                            ctx, recSet.alignedBytes, recSet.alignBytes, &newBuf, &newOff) ||
                        !newBuf) {
                        ctx->m4SplitSync.fetch_add(1u, std::memory_order_relaxed);
                        rbx_metal::EndActiveEncodersLocked(ctx);
                        return false;
                    }
                    uint8_t *dstBase = (newBuf == ctx->argRingActive && ctx->argRingActivePtr)
                        ? ctx->argRingActivePtr
                        : static_cast<uint8_t *>([newBuf contents]);
                    std::memcpy(dstBase + newOff, recSet.srcBytes, static_cast<size_t>(recSet.alignedBytes));
                    for (uint8_t p = 0u; p < patchCount; ++p) {
                        std::memcpy(dstBase + newOff + patchOffs[p], &patchWords[p], sizeof(uint64_t));
                    }
                    recSet.srcBytes = dstBase + newOff;
                    uint64_t argBaseAddr = (newBuf == ctx->argRingActive) ? ctx->argRingActiveGpuAddr : 0ull;
                    BindStageBufferActiveLocked(ctx, stage, newBuf, argBaseAddr, newOff, recSet.argBufSlot);
                    if (!ctx->useMetal4Commands && ctx->renderEnc && usedShadowCount > 0u) {
                        [ctx->renderEnc useResources:usedShadowBufs
                                               count:usedShadowCount
                                               usage:MTLResourceUsageRead
                                              stages:rs];
                    }
                }
            }
        }
    }
    ctx->inPassSyncedShadowGen = ctx->inPassShadowGen;
    return true;
}

static void SyncInPassShadowsForComputeLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx || ctx->inPassShadowGen == ctx->inPassSyncedComputeShadowGen) {
        return;
    }
    auto restoreBoundShadows = [&]() {
        for (int rs = 0; rs < 2; ++rs) {
            auto &rSet = ctx->inPassBoundComputeSets[rs];
            if (!rSet.valid || rSet.argBufSlot > 30u || !rSet.directOk || rSet.bufEntriesOverflow || !rSet.srcBytes) continue;
            uint32_t patchOffs[rbx_metal::InPassBoundStageSetRecord::kMaxInPassBoundStageBufs]{};
            uint64_t patchWords[rbx_metal::InPassBoundStageSetRecord::kMaxInPassBoundStageBufs]{};
            uint8_t patchCount = 0u;
            for (uint8_t ei = 0u; ei < rSet.bufEntryCount; ++ei) {
                auto &e = rSet.bufEntries[ei];
                if (e.bufHandle == 0u || e.boundShadow == 0u) continue;
                auto bit = ctx->buffers.find(e.bufHandle);
                if (bit == ctx->buffers.end() || !bit->second.buffer) {
                    e.boundShadow = 0u;
                    continue;
                }
                if (static_cast<size_t>(e.byteOffset) + sizeof(uint64_t) > rSet.alignedBytes) continue;
                uint64_t baseAddr = (bit->second.gpuAddress != 0ull)
                    ? bit->second.gpuAddress
                    : static_cast<uint64_t>([bit->second.buffer gpuAddress]);
                patchOffs[patchCount] = e.byteOffset;
                patchWords[patchCount] = baseAddr + e.offset;
                ++patchCount;
                e.boundShadow = 0u;
            }
            if (patchCount > 0u) {
                __unsafe_unretained id<MTLBuffer> newBuf = nil;
                uint64_t newOff = 0ull;
                if (rbx_metal::AllocateArgSpaceLocked(
                        ctx, rSet.alignedBytes, rSet.alignBytes, &newBuf, &newOff) &&
                    newBuf) {
                    uint8_t *dstBase = (newBuf == ctx->argRingActive && ctx->argRingActivePtr)
                        ? ctx->argRingActivePtr
                        : static_cast<uint8_t *>([newBuf contents]);
                    std::memcpy(dstBase + newOff, rSet.srcBytes, static_cast<size_t>(rSet.alignedBytes));
                    for (uint8_t p = 0u; p < patchCount; ++p) {
                        std::memcpy(dstBase + newOff + patchOffs[p], &patchWords[p], sizeof(uint64_t));
                    }
                    rSet.srcBytes = dstBase + newOff;
                    uint64_t argBaseAddr = (newBuf == ctx->argRingActive) ? ctx->argRingActiveGpuAddr : 0ull;
                    BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_COMPUTE, newBuf, argBaseAddr, newOff, rSet.argBufSlot);
                }
            }
        }
    };
    if (ctx->inPassComputeHasUntrackedBinds) {
        rbx_metal::FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
        restoreBoundShadows();
        ctx->inPassSyncedComputeShadowGen = ctx->inPassShadowGen;
        return;
    }
    for (int s = 0; s < 2; ++s) {
        auto &recSet = ctx->inPassBoundComputeSets[s];
        if (!recSet.valid || recSet.argBufSlot > 30u) continue;
        if (!recSet.directOk || recSet.bufEntriesOverflow || !recSet.srcBytes) {
            if (!ctx->inPassShadowBufHandles.empty()) {
                rbx_metal::FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
            }
            restoreBoundShadows();
            ctx->inPassSyncedComputeShadowGen = ctx->inPassShadowGen;
            return;
        }
    }

    // Pass 1: flush any shadows overlapping writable compute bindings before resolving reads.
    for (int s = 0; s < 2; ++s) {
        auto &recSet = ctx->inPassBoundComputeSets[s];
        if (!recSet.valid || recSet.argBufSlot > 30u) continue;
        for (uint8_t ei = 0u; ei < recSet.bufEntryCount; ++ei) {
            const auto &e = recSet.bufEntries[ei];
            if (e.bufHandle == 0u || e.isWritable == 0u) continue;
            auto bit = ctx->buffers.find(e.bufHandle);
            if (bit == ctx->buffers.end() || bit->second.inPassShadows.empty()) continue;
            if (rbx_metal::HasOverlappingInPassShadowLocked(bit->second, e.offset, e.span)) {
                rbx_metal::FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, e.bufHandle);
            }
        }
    }

    // Pass 2: resolve read-only bindings to shadow slices or back to real buffers.
    // Repeat at most once if a Partial read triggers a buffer flush that affects another set.
    for (int pass = 0; pass < 2; ++pass) {
        bool flushedInPass = false;
        for (int s = 0; s < 2; ++s) {
            auto &recSet = ctx->inPassBoundComputeSets[s];
            if (!recSet.valid || recSet.argBufSlot > 30u) continue;
            uint32_t patchOffs[rbx_metal::InPassBoundStageSetRecord::kMaxInPassBoundStageBufs]{};
            uint64_t patchWords[rbx_metal::InPassBoundStageSetRecord::kMaxInPassBoundStageBufs]{};
            uint8_t patchCount = 0u;
            bool needRangeBackfill = false;
            bool anyBoundShadowChanged = false;
            for (uint8_t ei = 0u; ei < recSet.bufEntryCount; ++ei) {
                auto &e = recSet.bufEntries[ei];
                if (e.bufHandle == 0u) continue;
                auto bit = ctx->buffers.find(e.bufHandle);
                if (bit == ctx->buffers.end() || !bit->second.buffer) continue;
                auto queueRealPatch = [&]() {
                    if (static_cast<size_t>(e.byteOffset) + sizeof(uint64_t) > recSet.alignedBytes) {
                        rbx_metal::FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
                        return false;
                    }
                    uint64_t baseAddr = (bit->second.gpuAddress != 0ull)
                        ? bit->second.gpuAddress
                        : static_cast<uint64_t>([bit->second.buffer gpuAddress]);
                    patchOffs[patchCount] = e.byteOffset;
                    patchWords[patchCount] = baseAddr + e.offset;
                    ++patchCount;
                    e.boundShadow = 0u;
                    anyBoundShadowChanged = true;
                    needRangeBackfill = true;
                    return true;
                };
                if (!bit->second.inPassShadows.empty()) {
                    if (e.isWritable != 0u) {
                        if (e.boundShadow != 0u && !queueRealPatch()) {
                            ctx->inPassSyncedComputeShadowGen = ctx->inPassShadowGen;
                            return;
                        }
                        continue;
                    }
                    __unsafe_unretained id<MTLBuffer> sBuf = nil;
                    uint64_t sAddr = 0ull;
                    uint64_t sOff = 0ull;
                    auto lk = ResolveInPassBufferForReadLocked(
                        ctx, bit->second, e.offset, e.span, &sBuf, &sAddr, &sOff, nullptr);
                    if (lk == rbx_metal::InPassShadowLookup::Partial) {
                        rbx_metal::FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, e.bufHandle);
                        flushedInPass = true;
                        bit = ctx->buffers.find(e.bufHandle);
                        if (bit != ctx->buffers.end() && bit->second.buffer && e.boundShadow != 0u && !queueRealPatch()) {
                            ctx->inPassSyncedComputeShadowGen = ctx->inPassShadowGen;
                            return;
                        }
                    } else if (lk == rbx_metal::InPassShadowLookup::Covered && sBuf) {
                        if (static_cast<size_t>(e.byteOffset) + sizeof(uint64_t) > recSet.alignedBytes) {
                            rbx_metal::FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
                            ctx->inPassSyncedComputeShadowGen = ctx->inPassShadowGen;
                            return;
                        }
                        uint64_t baseAddr = (sAddr != 0ull) ? sAddr : static_cast<uint64_t>([sBuf gpuAddress]);
                        patchOffs[patchCount] = e.byteOffset;
                        patchWords[patchCount] = baseAddr + sOff;
                        ++patchCount;
                        if (e.boundShadow == 0u) {
                            anyBoundShadowChanged = true;
                        }
                        e.boundShadow = 1u;
                    } else if (e.boundShadow != 0u && !queueRealPatch()) {
                        ctx->inPassSyncedComputeShadowGen = ctx->inPassShadowGen;
                        return;
                    }
                } else if (e.boundShadow != 0u && !queueRealPatch()) {
                    ctx->inPassSyncedComputeShadowGen = ctx->inPassShadowGen;
                    return;
                }
            }
            if (patchCount > 0u) {
                __unsafe_unretained id<MTLBuffer> newBuf = nil;
                uint64_t newOff = 0ull;
                if (!rbx_metal::AllocateArgSpaceLocked(
                        ctx, recSet.alignedBytes, recSet.alignBytes, &newBuf, &newOff) ||
                    !newBuf) {
                    rbx_metal::FlushAllInPassShadowsIntoActiveComputeLocked(ctx);
                    ctx->inPassSyncedComputeShadowGen = ctx->inPassShadowGen;
                    return;
                }
                uint8_t *dstBase = (newBuf == ctx->argRingActive && ctx->argRingActivePtr)
                    ? ctx->argRingActivePtr
                    : static_cast<uint8_t *>([newBuf contents]);
                std::memcpy(dstBase + newOff, recSet.srcBytes, static_cast<size_t>(recSet.alignedBytes));
                for (uint8_t p = 0u; p < patchCount; ++p) {
                    std::memcpy(dstBase + newOff + patchOffs[p], &patchWords[p], sizeof(uint64_t));
                }
                recSet.srcBytes = dstBase + newOff;
                uint64_t argBaseAddr = (newBuf == ctx->argRingActive) ? ctx->argRingActiveGpuAddr : 0ull;
                BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_COMPUTE, newBuf, argBaseAddr, newOff, recSet.argBufSlot);
            }
#if RBX_HAS_METAL4_SDK
            if (ctx->useMetal4Commands && (anyBoundShadowChanged || needRangeBackfill)) {
                bool canRebuildClean = !ctx->m4ComputeBoundSetReadsTex[s] &&
                                       !ctx->m4ComputeBoundSetWritesTex[s] &&
                                       !ctx->m4ComputeBoundSetOpaque[s];
                if (canRebuildClean) {
                    ctx->m4ComputeBoundSetReads[s].clear();
                    ctx->m4ComputeBoundSetWrites[s].clear();
                }
                if (canRebuildClean || needRangeBackfill) {
                    for (uint8_t ei = 0u; ei < recSet.bufEntryCount; ++ei) {
                        const auto &e = recSet.bufEntries[ei];
                        if (e.bufHandle == 0u || e.boundShadow != 0u) continue;
                        auto bit = ctx->buffers.find(e.bufHandle);
                        if (bit == ctx->buffers.end() || !bit->second.buffer) continue;
                        bool bufMayAliasTex = rbx_metal::DoesRangeOverlapTextureAliasLocked(
                            bit->second, e.offset, e.span);
                        rbx_metal::TrackM4ComputeSetRangeLocked(
                            ctx,
                            static_cast<uint32_t>(s),
                            rbx_metal::MakeM4BufferRange(bit->second.buffer, e.offset, e.span),
                            e.isWritable != 0u,
                            /*isTexture=*/bufMayAliasTex);
                    }
                }
            }
#endif
        }
        if (!flushedInPass) break;
    }
    ctx->inPassSyncedComputeShadowGen = ctx->inPassShadowGen;
}

static rbx_metal_status_t ApplyVertexBuffersBatchLocked(
    rbx_metal::DeviceContext *ctx,
    const rbx_metal_vb_bind_t *binds,
    uint32_t count,
    uint64_t preloadedNextSeq = 0ull) {
    if (!binds || count == 0u) return RBX_METAL_OK;
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) return RBX_METAL_ERR_PIPELINE;

    uint32_t n = std::min(count, 32u);
    if (!ctx->dirtyFallbackTextures.empty()) {
        @autoreleasepool {
            for (uint32_t i = 0u; i < n; ++i) {
                if (binds[i].buffer != 0u) {
                    FlushDirtyFallbackForBufferLocked(ctx, binds[i].buffer);
                }
            }
        }
        if (!rbx_metal::HasActiveRenderEncLocked(ctx)) return RBX_METAL_ERR_PIPELINE;
    }

    uint64_t nextSeq = (preloadedNextSeq != 0ull)
        ? preloadedNextSeq
        : (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u);
    for (uint32_t i = 0u; i < n; ++i) {
        uint32_t slot = binds[i].slot;
        if (slot > 30u) continue;
        __unsafe_unretained id<MTLBuffer> mtlBuf = ctx->zeroBuffer;
        uint64_t gpuAddr = ctx->zeroBufferGpuAddr;
        uint64_t effOffset = 0ull;
        if (binds[i].buffer != 0u) {
            auto bit = ctx->buffers.find(binds[i].buffer);
            if (bit != ctx->buffers.end() && bit->second.buffer && binds[i].offset < bit->second.sizeBytes) {
                mtlBuf = bit->second.buffer;
                gpuAddr = bit->second.gpuAddress;
                effOffset = binds[i].offset;
                uint64_t vbSpan = static_cast<uint64_t>(binds[i].reserved);
                (void)nextSeq;
                ctx->inPassBoundVbs[slot] = rbx_metal::InPassBoundVbRecord{binds[i].buffer, binds[i].offset, vbSpan, 1u, 0u, 0u};
            } else {
                ctx->inPassBoundVbs[slot] = rbx_metal::InPassBoundVbRecord{};
            }
        } else {
            ctx->inPassBoundVbs[slot] = rbx_metal::InPassBoundVbRecord{};
        }
        BindStageBufferActiveLocked(ctx, RBX_METAL_STAGE_VERTEX, mtlBuf, gpuAddr, effOffset, slot);
    }
    return RBX_METAL_OK;
}

rbx_metal_status_t rbx_metal_cmd_bind_vertex_buffers_batch(
    rbx_metal_device_t device,
    const rbx_metal_vb_bind_t *binds,
    uint32_t count) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    if (!binds || count == 0u) return RBX_METAL_OK;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ApplyVertexBuffersBatchLocked(ctx, binds, count);
}

static rbx_metal_status_t ApplyStageBatchLocked(
    rbx_metal::DeviceContext *ctx,
    uint32_t stage,
    rbx_metal_shader_t shader,
    uint32_t dirty_set_mask,
    const rbx_metal_stage_arg_item_t *items,
    uint32_t item_count,
    const uint32_t *buffer_sizes,
    uint32_t buffer_size_count,
    uint32_t *out_render_pass_active,
    uint64_t preloadedNextSeq = 0ull) {
    {
        bool isCompute = (stage == RBX_METAL_STAGE_COMPUTE);
        bool hasStageEnc = isCompute
            ? rbx_metal::HasActiveComputeEncLocked(ctx)
            : rbx_metal::HasActiveRenderEncLocked(ctx);
        if (out_render_pass_active) {
            *out_render_pass_active = hasStageEnc ? 1u : 0u;
        }
        if (!hasStageEnc) {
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
                @autoreleasepool {
                    for (uint32_t i = 0u; i < item_count; ++i) {
                        if (items[i].kind == 0u && items[i].handle != 0u) {
                            FlushDirtyFallbackForBufferLocked(ctx, items[i].handle);
                        }
                    }
                }
            }
            if (!ctx->staleSourceBufTextures.empty()) {
                for (uint32_t i = 0u; i < item_count && !ctx->staleSourceBufTextures.empty(); ++i) {
                    if (items[i].handle == 0u || items[i].set >= 12u || (dirty_set_mask & (1u << items[i].set)) == 0u) {
                        continue;
                    }
                    if (items[i].kind == 1u) {
                        auto tit = ctx->textures.find(items[i].handle);
                        if (tit != ctx->textures.end() &&
                            tit->second.markedStale != 0u &&
                            tit->second.countedAsSourceBufTexture != 0u &&
                            tit->second.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
                            @autoreleasepool {
                                rbx_metal::SyncTextureBufferIfStaleLocked(ctx, tit->second);
                            }
                        }
                    } else if (items[i].kind == 3u) {
                        auto rit = ctx->resourceArrays.find(items[i].handle);
                        if (rit != ctx->resourceArrays.end() && !rit->second.fallbackHandleRefCount.empty()) {
                            @autoreleasepool {
                                for (const auto &fkv : rit->second.fallbackHandleRefCount) {
                                    uint64_t fbHandle = fkv.first;
                                    if (fbHandle == 0u || fkv.second == 0u) continue;
                                    auto ft = ctx->textures.find(fbHandle);
                                    if (ft != ctx->textures.end() &&
                                        ft->second.markedStale != 0u &&
                                        ft->second.countedAsSourceBufTexture != 0u &&
                                        ft->second.effectiveStorage != RBX_METAL_STORAGE_MEMORYLESS) {
                                        rbx_metal::SyncTextureBufferIfStaleLocked(ctx, ft->second);
                                        if (ctx->staleSourceBufTextures.empty()) break;
                                    }
                                }
                            }
                        }
                    }
                }
            }
            bool stageEncAfter = isCompute
                ? rbx_metal::HasActiveComputeEncLocked(ctx)
                : rbx_metal::HasActiveRenderEncLocked(ctx);
            if (!stageEncAfter) {
                if (out_render_pass_active) {
                    *out_render_pass_active = 0u;
                }
                return RBX_METAL_OK;
            }
        }

        if (isCompute) {
            uint32_t setsMask = rec.usedSetsMask != 0u ? rec.usedSetsMask : rbx_metal::ComputeShaderUsedSetsMask(rec);
            if (shader != ctx->m4ComputeLastShaderHandle) {
                ctx->m4ComputeDiscreteOpaque = false;
                for (uint32_t s = 0u; s < 12u; ++s) {
                    if ((setsMask & (1u << s)) == 0u) {
                        ctx->m4ComputeBoundSetReads[s].clear();
                        ctx->m4ComputeBoundSetWrites[s].clear();
                        ctx->m4ComputeBoundSetOpaque[s] = false;
                        ctx->m4ComputeBoundSetReadsTex[s] = false;
                        ctx->m4ComputeBoundSetReadTexOpaque[s] = false;
                        ctx->m4ComputeBoundSetWritesTex[s] = false;
                        ctx->m4ComputeBoundSetWriteTexOpaque[s] = false;
                        ctx->m4ComputeBoundSetWritesBindlessTex[s] = false;
                    }
                }
                ctx->m4ComputeLastShaderHandle = shader;
            }
            ctx->m4ComputeBoundShaderSetsMask = setsMask;
            if ((dirty_set_mask & (1u << 1)) != 0u) ctx->activeComputeWriteBuffers.clear();
            if ((dirty_set_mask & (1u << 3)) != 0u) ctx->activeComputeDirtyFallbacks.clear();
            for (uint32_t s = 0u; s < 2u; ++s) {
                if ((dirty_set_mask & (1u << s)) != 0u) {
                    ctx->inPassBoundComputeSets[s].valid = false;
                    ctx->inPassBoundComputeSets[s].srcBytes = nullptr;
                    ctx->inPassBoundComputeSets[s].bufEntryCount = 0u;
                    ctx->inPassBoundComputeSets[s].bufEntriesOverflow = false;
                }
            }
            for (uint32_t s = 0u; s < 12u; ++s) {
                if ((dirty_set_mask & (1u << s)) != 0u) {
                    ctx->m4ComputeBoundSetReads[s].clear();
                    ctx->m4ComputeBoundSetWrites[s].clear();
                    ctx->m4ComputeBoundSetOpaque[s] = false;
                    ctx->m4ComputeBoundSetReadsTex[s] = false;
                    ctx->m4ComputeBoundSetReadTexOpaque[s] = false;
                    ctx->m4ComputeBoundSetWritesTex[s] = false;
                    ctx->m4ComputeBoundSetWriteTexOpaque[s] = false;
                    ctx->m4ComputeBoundSetWritesBindlessTex[s] = false;
                    if (s >= 4u) {
                        EraseSetHandles(ctx->activeComputeBindlessDirtyFallbacks, static_cast<uint8_t>(s));
                    }
                }
            }
            if (dirty_set_mask == 0xFFFu) {
                ctx->m4ComputeDiscreteOpaque = false;
            }
        } else {
            int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
            if ((dirty_set_mask & (1u << 1)) != 0u) ctx->activeRenderWriteBuffers[stIdx].clear();
            if ((dirty_set_mask & (1u << 3)) != 0u) ctx->activeRenderDirtyFallbacks[stIdx].clear();
            for (uint32_t s = 0u; s < 2u; ++s) {
                if ((dirty_set_mask & (1u << s)) != 0u) {
                    ctx->inPassBoundSets[stIdx][s].valid = false;
                    ctx->inPassBoundSets[stIdx][s].srcBytes = nullptr;
                    ctx->inPassBoundSets[stIdx][s].bufEntryCount = 0u;
                    ctx->inPassBoundSets[stIdx][s].bufEntriesOverflow = false;
                }
            }
            for (uint32_t s = 4u; s < 12u; ++s) {
                if ((dirty_set_mask & (1u << s)) != 0u) {
                    EraseSetHandles(ctx->activeRenderBindlessDirtyFallbacks[stIdx], static_cast<uint8_t>(s));
                }
            }
        }

        const bool trackM3UseRes = !ctx->useMetal4Commands;
        auto &batchRead = ctx->scratchBatchRead;
        auto &batchWrite = ctx->scratchBatchWrite;
        if (trackM3UseRes) {
            batchRead.clear();
            batchWrite.clear();
        }

        uint8_t readBit = isCompute
            ? (1u << 4)
            : ((stage == RBX_METAL_STAGE_VERTEX) ? (1u << 0) : (1u << 2));
        uint8_t writeBit = isCompute
            ? (1u << 5)
            : ((stage == RBX_METAL_STAGE_VERTEX) ? (1u << 1) : (1u << 3));

        __unsafe_unretained id<MTLBuffer> setBuf[4]{ nil, nil, nil, nil };
        uint64_t setOff[4]{ 0u, 0u, 0u, 0u };
        uint8_t *setDstPtr[4]{ nullptr, nullptr, nullptr, nullptr };
        __unsafe_unretained id<MTLArgumentEncoder> setEnc[4]{ nil, nil, nil, nil };
        bool setUsed[4]{ false, false, false, false };
        bool setDirectOk[4]{ false, false, false, false };
        bool setEncBound[4]{ false, false, false, false };

        for (uint32_t s = 0u; s < 4u; ++s) {
            if ((dirty_set_mask & (1u << s)) == 0u ||
                rec.setArgBufSlot[s] == UINT32_MAX ||
                !rec.setArgEncoders[s]) {
                continue;
            }
            uint64_t len = std::max<uint64_t>(rec.setArgEncodedLength[s], 64ull);
            uint64_t align = std::max<uint64_t>(rec.setArgAlignment[s], 16ull);
            __unsafe_unretained id<MTLBuffer> buf = nil;
            uint64_t off = 0u;
            if (!rbx_metal::AllocateArgSpaceLocked(ctx, len, align, &buf, &off)) {
                return RBX_METAL_ERR_OOM;
            }
            __unsafe_unretained id<MTLArgumentEncoder> enc = rec.setArgEncoders[s];
            uint8_t *dstBase = (buf == ctx->argRingActive && ctx->argRingActivePtr)
                ? ctx->argRingActivePtr
                : static_cast<uint8_t *>([buf contents]);
            bool useDirect = rec.setDirectArgWriteOk[s] &&
                             dstBase != nullptr &&
                             !rec.setDefaultBytes[s].empty() &&
                             rec.setDefaultBytes[s].size() <= len;
            if (!rec.setDefaultBytes[s].empty() && rec.setDefaultBytes[s].size() <= len && dstBase != nullptr) {
                std::memcpy(
                    dstBase + off,
                    rec.setDefaultBytes[s].data(),
                    rec.setDefaultBytes[s].size());
                if (trackM3UseRes) {
                    MarkDummyBitsUsed(ctx, rec.setDefaultDummyBitmask[s], readBit, batchRead);
                }
                if (!useDirect) {
                    [enc setArgumentBuffer:buf offset:static_cast<NSUInteger>(off)];
                }
            } else {
                useDirect = false;
                [enc setArgumentBuffer:buf offset:static_cast<NSUInteger>(off)];
                for (const auto &def : rec.setDefaults[s]) {
                    if (def.kind == 0u) {
                        if (ctx->zeroBuffer) {
                            [enc setBuffer:ctx->zeroBuffer offset:0 atIndex:def.argId];
                            if (trackM3UseRes) {
                                MarkDummyBitsUsed(ctx, 1u, readBit, batchRead);
                            }
                        }
                    } else if (def.kind == 1u) {
                        __unsafe_unretained id<MTLTexture> dt = rbx_metal::GetDummyTextureForType(ctx, def.texType);
                        if (dt) {
                            [enc setTexture:dt atIndex:def.argId];
                            if (trackM3UseRes) {
                                uint32_t bitIdx = (def.texType < 10u) ? (1u + static_cast<uint32_t>(def.texType)) : 11u;
                                MarkDummyBitsUsed(ctx, static_cast<uint16_t>(1u << bitIdx), readBit, batchRead);
                            }
                        }
                    } else if (ctx->dummySampler) {
                        [enc setSamplerState:ctx->dummySampler atIndex:def.argId];
                    }
                }
            }
            setBuf[s] = buf;
            setOff[s] = off;
            setDstPtr[s] = dstBase ? (dstBase + off) : nullptr;
            setEnc[s] = enc;
            setUsed[s] = true;
            setDirectOk[s] = useDirect;
            setEncBound[s] = !useDirect;
        }

        uint64_t nextSeq = (preloadedNextSeq != 0ull)
            ? preloadedNextSeq
            : (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u);
        const uint8_t *slotKindPtr[4]{};
        size_t slotKindCount[4]{};
        const uint32_t *slotByteOffPtr[4]{};
        size_t slotByteOffCount[4]{};
        const uint8_t *slotTexTypePtr[4]{};
        const uint8_t *slotWritablePtr[4]{};
        size_t slotWritableCount[4]{};
        for (uint32_t s = 0u; s < 4u; ++s) {
            if (!setUsed[s]) continue;
            slotKindPtr[s] = rec.setSlotKind[s].data();
            slotKindCount[s] = rec.setSlotKind[s].size();
            slotByteOffPtr[s] = rec.setSlotByteOffset[s].data();
            slotByteOffCount[s] = rec.setSlotByteOffset[s].size();
            slotTexTypePtr[s] = rec.setSlotTexType[s].data();
            slotWritablePtr[s] = rec.setSlotWritable[s].data();
            slotWritableCount[s] = rec.setSlotWritable[s].size();
        }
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
                if (it.arg_id >= slotKindCount[it.set]) continue;
                const uint8_t slotKind = slotKindPtr[it.set][it.arg_id];
                const bool directSet = setDirectOk[it.set] &&
                                       it.arg_id < slotByteOffCount[it.set] &&
                                       slotByteOffPtr[it.set][it.arg_id] != UINT32_MAX;

                if (it.kind == 0u) {
                    if (slotKind != 0u) continue;
                    __unsafe_unretained id<MTLBuffer> mtlBuf = ctx->zeroBuffer;
                    uint64_t mtlBufAddr = ctx->zeroBufferGpuAddr;
                    NSUInteger effOffset = 0u;
                    bool usedValidBuf = false;
                    if (it.handle != 0u) {
                        auto bit = ctx->buffers.find(it.handle);
                        if (bit != ctx->buffers.end() && bit->second.buffer && it.offset < bit->second.sizeBytes) {
                            mtlBuf = bit->second.buffer;
                            mtlBufAddr = bit->second.gpuAddress;
                            effOffset = static_cast<NSUInteger>(it.offset);
                            bool isWritableBuf = (it.set == 1u) &&
                                (it.arg_id < slotWritableCount[it.set]
                                    ? (slotWritablePtr[it.set][it.arg_id] != 0u)
                                    : true);
                            uint64_t bufSpan = static_cast<uint64_t>(it.reserved);
                            bool shadowedBuf = false;
                            if (it.set < 2u && !bit->second.inPassShadows.empty()) {
                                if (isWritableBuf) {
                                    if (rbx_metal::HasOverlappingInPassShadowLocked(bit->second, it.offset, bufSpan)) {
                                        if (isCompute) {
                                            rbx_metal::FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, it.handle);
                                            bit = ctx->buffers.find(it.handle);
                                            if (bit == ctx->buffers.end() || !bit->second.buffer) continue;
                                            mtlBuf = bit->second.buffer;
                                            mtlBufAddr = bit->second.gpuAddress;
                                            effOffset = static_cast<NSUInteger>(it.offset);
                                        } else {
                                            ctx->m4SplitStage.fetch_add(1u, std::memory_order_relaxed);
                                            rbx_metal::EndActiveEncodersLocked(ctx);
                                            if (out_render_pass_active) *out_render_pass_active = 0u;
                                            return RBX_METAL_OK;
                                        }
                                    }
                                } else {
                                    __unsafe_unretained id<MTLBuffer> sBuf = nil;
                                    uint64_t sAddr = 0ull;
                                    uint64_t sOff = 0ull;
                                    auto lk = ResolveInPassBufferForReadLocked(
                                        ctx, bit->second, it.offset, bufSpan, &sBuf, &sAddr, &sOff, nullptr);
                                    if (lk == rbx_metal::InPassShadowLookup::Partial) {
                                        if (isCompute) {
                                            rbx_metal::FlushInPassShadowsForBufferIntoActiveComputeLocked(ctx, it.handle);
                                            bit = ctx->buffers.find(it.handle);
                                            if (bit == ctx->buffers.end() || !bit->second.buffer) continue;
                                            mtlBuf = bit->second.buffer;
                                            mtlBufAddr = bit->second.gpuAddress;
                                            effOffset = static_cast<NSUInteger>(it.offset);
                                        } else {
                                            ctx->m4SplitStage.fetch_add(1u, std::memory_order_relaxed);
                                            rbx_metal::EndActiveEncodersLocked(ctx);
                                            if (out_render_pass_active) *out_render_pass_active = 0u;
                                            return RBX_METAL_OK;
                                        }
                                    }
                                    if (lk == rbx_metal::InPassShadowLookup::Covered && sBuf) {
                                        mtlBuf = sBuf;
                                        mtlBufAddr = sAddr;
                                        effOffset = static_cast<NSUInteger>(sOff);
                                        shadowedBuf = true;
                                    }
                                }
                            }
                            rbx_metal::TouchBufferInActiveCmdLocked(
                                ctx,
                                bit->second,
                                nextSeq,
                                it.offset,
                                bufSpan,
                                /*isWrite=*/isWritableBuf,
                                /*forceAllDirty=*/(bufSpan == 0ull));
                            if (isWritableBuf) {
                                if (isCompute) {
                                    PushUniqueU64Bounded(ctx->activeComputeWriteBuffers, it.handle);
                                } else {
                                    int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
                                    PushUniqueU64Bounded(ctx->activeRenderWriteBuffers[stIdx], it.handle);
                                    ctx->m4RenderEncWroteBuffer = true;
                                }
                            }
                            if (isCompute) {
#if RBX_HAS_METAL4_SDK
                                bool bufMayAliasTex = !shadowedBuf &&
                                    rbx_metal::DoesRangeOverlapTextureAliasLocked(
                                        bit->second, it.offset, bufSpan);
                                rbx_metal::TrackM4ComputeSetRangeLocked(
                                    ctx,
                                    it.set,
                                    rbx_metal::MakeM4BufferRange(
                                        mtlBuf,
                                        shadowedBuf ? static_cast<uint64_t>(effOffset) : it.offset,
                                        bufSpan),
                                    isWritableBuf,
                                    /*isTexture=*/bufMayAliasTex);
#endif
                            }
                            if (trackM3UseRes) {
                                if (shadowedBuf) {
                                    batchRead.push_back(mtlBuf);
                                } else {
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
                                }
                            }
                            if (it.set < 2u && directSet) {
                                auto &recSet = isCompute
                                    ? ctx->inPassBoundComputeSets[it.set]
                                    : ctx->inPassBoundSets[(stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1][it.set];
                                if (recSet.bufEntryCount < rbx_metal::InPassBoundStageSetRecord::kMaxInPassBoundStageBufs) {
                                    recSet.bufEntries[recSet.bufEntryCount++] =
                                        rbx_metal::InPassBoundStageBufEntry{
                                            it.handle,
                                            it.offset,
                                            bufSpan,
                                            slotByteOffPtr[it.set][it.arg_id],
                                            static_cast<uint8_t>(isWritableBuf ? 1u : 0u),
                                            static_cast<uint8_t>(shadowedBuf ? 1u : 0u)};
                                } else {
                                    recSet.bufEntriesOverflow = true;
                                }
                            }
                            usedValidBuf = true;
                        }
                    }
                    if (trackM3UseRes && !usedValidBuf && mtlBuf) {
                        MarkDummyBitsUsed(ctx, 1u, readBit, batchRead);
                    }
                    if (directSet) {
                        uint64_t baseAddr = (mtlBufAddr != 0ull)
                            ? mtlBufAddr
                            : (mtlBuf ? static_cast<uint64_t>([mtlBuf gpuAddress]) : 0ull);
                        uint64_t word = baseAddr + static_cast<uint64_t>(effOffset);
                        std::memcpy(setDstPtr[it.set] + slotByteOffPtr[it.set][it.arg_id], &word, sizeof(word));
                    } else {
                        if (!setEncBound[it.set]) {
                            [setEnc[it.set] setArgumentBuffer:setBuf[it.set] offset:static_cast<NSUInteger>(setOff[it.set])];
                            setEncBound[it.set] = true;
                        }
                        [setEnc[it.set] setBuffer:mtlBuf offset:effOffset atIndex:it.arg_id];
                    }
                } else if (it.kind == 1u) {
                    if (slotKind != 1u || it.handle == 0u) continue;
                    uint8_t expectedTexType = slotTexTypePtr[it.set][it.arg_id];
                    auto tit = ctx->textures.find(it.handle);
                    if (tit == ctx->textures.end() || tit->second.effectiveStorage == RBX_METAL_STORAGE_MEMORYLESS) continue;

                    const bool isStorageSet = (it.set == 3u);
                    __unsafe_unretained id<MTLTexture> mtlTex = isStorageSet
                        ? (tit->second.storageWriteTexture ? tit->second.storageWriteTexture : tit->second.texture)
                        : (tit->second.sampledTexture ? tit->second.sampledTexture : tit->second.texture);
                    MTLTextureType curTexType = isStorageSet ? tit->second.storageWriteTexType : tit->second.sampledTextureType;
                    MTLTextureUsage curTexUsage = isStorageSet ? tit->second.storageWriteTexUsage : tit->second.sampledTextureUsage;
                    uint64_t curTexGpuId = isStorageSet ? tit->second.storageWriteGpuResourceId : tit->second.sampledGpuResourceId;

                    MTLTextureUsage reqUsage = isStorageSet
                        ? (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
                        : MTLTextureUsageShaderRead;
                    MTLTextureType wantType = rbx_metal::ToMetalTextureType(expectedTexType);
                    if (mtlTex && curTexType != wantType) {
                        @autoreleasepool {
                            uint64_t retypedGpuId = 0ull;
                            MTLTextureUsage retypedUsage = MTLTextureUsageUnknown;
                            __unsafe_unretained id<MTLTexture> retyped = GetOrCreateRetypedViewLocked(
                                tit->second, mtlTex, wantType, expectedTexType, !isStorageSet, &retypedGpuId, &retypedUsage);
                            if (retyped) {
                                mtlTex = retyped;
                                curTexType = wantType;
                                curTexUsage = retypedUsage;
                                curTexGpuId = retypedGpuId;
                            }
                        }
                    }
                    if (mtlTex && (curTexUsage & reqUsage) != 0 && curTexType == wantType) {
#if RBX_HAS_METAL4_SDK
                        if (!isCompute && (curTexUsage & MTLTextureUsageRenderTarget) != 0) {
                            rbx_metal::PushM4DirtyRenderTexKeyLocked(
                                ctx, tit->second.rootKey ? tit->second.rootKey : rbx_metal::TextureRootKeyLocked(mtlTex));
                        }
#endif
                        if (directSet) {
                            uint64_t word = curTexGpuId;
                            if (word == 0ull) {
                                MTLResourceID mrid = [mtlTex gpuResourceID];
                                std::memcpy(&word, &mrid, sizeof(word));
                            }
                            std::memcpy(setDstPtr[it.set] + slotByteOffPtr[it.set][it.arg_id], &word, sizeof(word));
                        } else {
                            if (!setEncBound[it.set]) {
                                [setEnc[it.set] setArgumentBuffer:setBuf[it.set] offset:static_cast<NSUInteger>(setOff[it.set])];
                                setEncBound[it.set] = true;
                            }
                            [setEnc[it.set] setTexture:mtlTex atIndex:it.arg_id];
                        }
                        bool slotWritable = isStorageSet &&
                            (it.arg_id < slotWritableCount[it.set]
                                ? (slotWritablePtr[it.set][it.arg_id] != 0u)
                                : true);
                        bool canWrite = (slotWritable && (curTexUsage & MTLTextureUsageShaderWrite) != 0);
                        if (canWrite && tit->second.isTextureBufferFallback != 0u) {
                            if (isCompute) {
                                PushUniqueU64Bounded(ctx->activeComputeDirtyFallbacks, it.handle);
                            } else {
                                int stIdx = (stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1;
                                PushUniqueU64Bounded(ctx->activeRenderDirtyFallbacks[stIdx], it.handle);
                            }
                        }
                        if (isCompute) {
#if RBX_HAS_METAL4_SDK
                            const void *rKey = tit->second.rootKey
                                ? tit->second.rootKey
                                : rbx_metal::TextureRootKeyLocked(mtlTex);
                            rbx_metal::M4BlitRange tr{};
                            tr.resource = rKey;
                            if (tit->second.isAlias != 0u && tit->second.sourceBufferSize > 0ull) {
                                tr.isTexture = false;
                                tr.start = tit->second.sourceBufferOffset;
                                tr.end = (tit->second.sourceBufferOffset > (UINT64_MAX - tit->second.sourceBufferSize))
                                    ? UINT64_MAX
                                    : (tit->second.sourceBufferOffset + tit->second.sourceBufferSize);
                                tr.isFullResource = false;
                            } else {
                                tr.isTexture = true;
                                if (tit->second.levelCount > 0u && tit->second.sliceCount > 0u) {
                                    tr.isFullResource = false;
                                    uint64_t l0 = static_cast<uint64_t>(tit->second.absBaseLevel);
                                    uint64_t l1 = l0 + static_cast<uint64_t>(tit->second.levelCount);
                                    uint64_t s0 = static_cast<uint64_t>(tit->second.absBaseSlice);
                                    uint64_t s1 = s0 + static_cast<uint64_t>(tit->second.sliceCount);
                                    tr.start = (l0 << 32) | (s0 & 0xFFFFFFFFull);
                                    tr.end = (l1 << 32) | (s1 & 0xFFFFFFFFull);
                                } else {
                                    tr.isFullResource = true;
                                }
                            }
                            rbx_metal::TrackM4ComputeSetRangeLocked(
                                ctx, it.set, tr, canWrite, /*isTexture=*/true);
                            if (canWrite && it.set < 12u) {
                                bool texInBindless = (tit->second.inBindlessArray != 0u || tit->second.bindlessRefCount > 0u);
                                if (!texInBindless && tit->second.parentTexHandle != 0u) {
                                    auto pit = ctx->textures.find(tit->second.parentTexHandle);
                                    if (pit != ctx->textures.end() &&
                                        (pit->second.inBindlessArray != 0u || pit->second.bindlessRefCount > 0u)) {
                                        texInBindless = true;
                                    }
                                }
                                if (texInBindless) {
                                    ctx->m4ComputeBoundSetWritesBindlessTex[it.set] = true;
                                }
                            }
#endif
                        }
                        if (trackM3UseRes) {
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
                        }
                        if (canWrite) {
                            rbx_metal::MarkTextureGpuWrittenLocked(ctx, tit->first, nextSeq);
                        } else if (!tit->second.everBoundToGpu) {
                            rbx_metal::MarkTextureGpuBoundLocked(ctx, tit->first);
                        }
                        if (tit->second.lastActiveCmdTag != ctx->activeCmdTag) {
                            tit->second.lastActiveCmdTag = ctx->activeCmdTag;
                            tit->second.lastUsedCmdSeq = nextSeq;
                            rbx_metal::MarkTextureRecordUsedInActiveCmdLocked(ctx, tit->second, mtlTex);
                        }
                        if (tit->second.sourceBufferHandle != 0u) {
                            auto sbt = ctx->buffers.find(tit->second.sourceBufferHandle);
                            if (sbt != ctx->buffers.end()) {
                                rbx_metal::TouchBufferInActiveCmdLocked(
                                    ctx,
                                    sbt->second,
                                    nextSeq,
                                    tit->second.sourceBufferOffset,
                                    tit->second.sourceBufferSize,
                                    /*isWrite=*/canWrite,
                                    /*forceAllDirty=*/(tit->second.sourceBufferSize == 0ull));
                            }
                        }
                    } else if (mtlTex) {
                        uint32_t warnIdx = ctx->batchTexMismatchWarnCount.fetch_add(1u, std::memory_order_relaxed);
                        if (warnIdx < 16u) {
                            @autoreleasepool {
                                NSLog(@"[RewindBoxMetalRHI] Batch texture binding skipped (stage=%u set=%u arg=%u type=%lu want=%lu usage=0x%lx req=0x%lx)",
                                      stage,
                                      it.set,
                                      it.arg_id,
                                      static_cast<unsigned long>(curTexType),
                                      static_cast<unsigned long>(wantType),
                                      static_cast<unsigned long>(curTexUsage),
                                      static_cast<unsigned long>(reqUsage));
                            }
                        }
                    }
                } else if (it.kind == 2u) {
                    if (slotKind != 2u || it.handle == 0u) continue;
                    auto smpit = ctx->samplers.find(it.handle);
                    if (smpit != ctx->samplers.end() && smpit->second.sampler) {
                        if (directSet && smpit->second.resourceId != 0ull) {
                            uint64_t word = smpit->second.resourceId;
                            std::memcpy(setDstPtr[it.set] + slotByteOffPtr[it.set][it.arg_id], &word, sizeof(word));
                        } else {
                            if (!setEncBound[it.set]) {
                                [setEnc[it.set] setArgumentBuffer:setBuf[it.set] offset:static_cast<NSUInteger>(setOff[it.set])];
                                setEncBound[it.set] = true;
                            }
                            [setEnc[it.set] setSamplerState:smpit->second.sampler atIndex:it.arg_id];
                        }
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
                __unsafe_unretained id<MTLBuffer> szBuf = nil;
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
                    uint32_t szArgId = rec.setBufferSizesArgId[s];
                    if (setDirectOk[s] &&
                        szArgId < rec.setSlotByteOffset[s].size() &&
                        rec.setSlotByteOffset[s][szArgId] != UINT32_MAX) {
                        uint64_t szBaseAddr = (szBuf == ctx->argRingActive && ctx->argRingActiveGpuAddr != 0ull)
                            ? ctx->argRingActiveGpuAddr
                            : static_cast<uint64_t>([szBuf gpuAddress]);
                        uint64_t szWord = szBaseAddr + szOff;
                        std::memcpy(setDstPtr[s] + rec.setSlotByteOffset[s][szArgId], &szWord, sizeof(szWord));
                    } else {
                        if (!setEncBound[s]) {
                            [setEnc[s] setArgumentBuffer:setBuf[s] offset:static_cast<NSUInteger>(setOff[s])];
                            setEncBound[s] = true;
                        }
                        [setEnc[s] setBuffer:szBuf offset:static_cast<NSUInteger>(szOff) atIndex:szArgId];
                    }
                    if (trackM3UseRes) {
                        batchRead.push_back(szBuf);
                    }
                }
            }
            uint32_t slot = rec.setArgBufSlot[s];
            if (s < 2u) {
                auto &recSet = isCompute
                    ? ctx->inPassBoundComputeSets[s]
                    : ctx->inPassBoundSets[(stage == RBX_METAL_STAGE_VERTEX) ? 0 : 1][s];
                recSet.valid = true;
                recSet.directOk = setDirectOk[s];
                recSet.argBufSlot = slot;
                recSet.alignedBytes = std::max<uint64_t>(rec.setArgEncodedLength[s], 64ull);
                recSet.alignBytes = std::max<uint64_t>(rec.setArgAlignment[s], 16ull);
                recSet.srcBytes = (setDirectOk[s] && setDstPtr[s] != nullptr) ? setDstPtr[s] : nullptr;
            }
            uint64_t argBaseAddr = (setBuf[s] == ctx->argRingActive) ? ctx->argRingActiveGpuAddr : 0ull;
            BindStageBufferActiveLocked(ctx, stage, setBuf[s], argBaseAddr, setOff[s], slot);
        }

        if (clampedSizesCount > 0u && !hasAnySetBufSizesSlot && rec.needsBufferSizes) {
            uint64_t szBytes = static_cast<uint64_t>(std::min(clampedSizesCount, 64u) * sizeof(uint32_t));
            if (szBytes > 0u) {
                BindStageBytesActiveLocked(ctx, stage, buffer_sizes, szBytes, rbx_metal::kBufferSizeSlot);
            }
        }

        if (trackM3UseRes && (!batchRead.empty() || !batchWrite.empty())) {
            MTLRenderStages rs = (stage == RBX_METAL_STAGE_VERTEX) ? MTLRenderStageVertex : MTLRenderStageFragment;
            FlushEncoderUseBatchLocked(ctx, isCompute, rs, batchRead, batchWrite);
        }

        if (isCompute && rbx_metal::HasActiveComputeEncLocked(ctx)) {
            ctx->lastComputeBatchEncEpoch = ctx->computeEncEpoch;
        }
        if (out_render_pass_active) {
            *out_render_pass_active = (isCompute
                ? rbx_metal::HasActiveComputeEncLocked(ctx)
                : rbx_metal::HasActiveRenderEncLocked(ctx)) ? 1u : 0u;
        }
        return RBX_METAL_OK;
    }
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
    std::lock_guard<std::mutex> lock(ctx->mutex);
    return ApplyStageBatchLocked(
        ctx,
        stage,
        shader,
        dirty_set_mask,
        items,
        item_count,
        buffer_sizes,
        buffer_size_count,
        out_render_pass_active);
}

static rbx_metal_status_t ExecuteDrawLocked(
    rbx_metal::DeviceContext *ctx,
    uint32_t primitive_type,
    uint32_t vertex_start,
    uint32_t vertex_count,
    uint32_t instance_count,
    uint32_t base_instance) {
    if (vertex_count == 0u || instance_count == 0u) return RBX_METAL_OK;
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) {
        return RBX_METAL_ERR_PIPELINE;
    }
    if (!ctx->boundRenderPso) {
        ctx->droppedDrawCalls.fetch_add(1u, std::memory_order_relaxed);
        return RBX_METAL_ERR_INVALID_ARG;
    }
    if (!SyncInPassShadowsForDrawLocked(ctx)) {
        return RBX_METAL_ERR_PIPELINE;
    }
    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    if (!PrepareBoundVertexBuffersForDrawLocked(
            ctx, /*isNonIndexed=*/true, vertex_start, vertex_count, instance_count, base_instance, nextSeq)) {
        return RBX_METAL_ERR_PIPELINE;
    }
    EnsureBoundRenderBuffersLocked(ctx);
#if RBX_HAS_METAL4_SDK
    if (ctx->renderEnc4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
            rbx_metal::PrepareM4RenderDrawLocked(ctx, enc4);
            [enc4 drawPrimitives:ToMetalPrimitive(primitive_type)
                     vertexStart:vertex_start
                     vertexCount:vertex_count
                   instanceCount:instance_count
                    baseInstance:base_instance];
        }
    } else
#endif
    {
        [ctx->renderEnc drawPrimitives:ToMetalPrimitive(primitive_type)
                           vertexStart:vertex_start
                           vertexCount:vertex_count
                         instanceCount:instance_count
                          baseInstance:base_instance];
    }
    CommitActiveRenderWritesLocked(ctx);
    ctx->drawCalls.fetch_add(1u, std::memory_order_relaxed);
    return RBX_METAL_OK;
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
    return ExecuteDrawLocked(ctx, primitive_type, vertex_start, vertex_count, instance_count, base_instance);
}

static rbx_metal_status_t ExecuteDrawIndexedLocked(
    rbx_metal::DeviceContext *ctx,
    uint32_t primitive_type,
    uint32_t index_type,
    rbx_metal_buffer_t index_buffer,
    uint64_t index_offset,
    uint32_t index_count,
    uint32_t instance_count,
    int32_t base_vertex,
    uint32_t base_instance,
    uint64_t preloadedNextSeq = 0ull) {
    if (index_count == 0u || instance_count == 0u) return RBX_METAL_OK;
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) {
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
        if (!rbx_metal::HasActiveRenderEncLocked(ctx) || !ctx->boundRenderPso) return RBX_METAL_ERR_PIPELINE;
    }
    if (!SyncInPassShadowsForDrawLocked(ctx)) {
        return RBX_METAL_ERR_PIPELINE;
    }
    uint64_t effNextSeq = (preloadedNextSeq != 0ull)
        ? preloadedNextSeq
        : (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u);
    if (!PrepareBoundVertexBuffersForDrawLocked(
            ctx, /*isNonIndexed=*/false, 0u, 0u, instance_count, base_instance, effNextSeq)) {
        return RBX_METAL_ERR_PIPELINE;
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
    __unsafe_unretained id<MTLBuffer> ibMtlBuf = it->second.buffer;
    uint64_t ibGpuAddr = it->second.gpuAddress;
    uint64_t ibEffOffset = index_offset;
    uint64_t ibLen = availIndices * idxAlign;
    if (!it->second.inPassShadows.empty()) {
        __unsafe_unretained id<MTLBuffer> sBuf = nil;
        uint64_t sAddr = 0ull;
        uint64_t sOff = 0ull;
        uint64_t sSpanClamp = 0ull;
        auto lk = ResolveInPassBufferForReadLocked(
            ctx, it->second, index_offset, static_cast<uint64_t>(effIndexCount) * idxAlign,
            &sBuf, &sAddr, &sOff, &sSpanClamp);
        if (lk == rbx_metal::InPassShadowLookup::Partial) {
            ctx->m4SplitIdx.fetch_add(1u, std::memory_order_relaxed);
            rbx_metal::EndActiveEncodersLocked(ctx);
            return RBX_METAL_ERR_PIPELINE;
        }
        if (lk == rbx_metal::InPassShadowLookup::Covered && sBuf) {
            ibMtlBuf = sBuf;
            ibGpuAddr = sAddr;
            ibEffOffset = sOff;
            ibLen = std::min<uint64_t>(ibLen, sSpanClamp);
        }
    }

    EnsureBoundRenderBuffersLocked(ctx);
    MTLIndexType mType = (index_type != 0u) ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
#if RBX_HAS_METAL4_SDK
    if (ctx->renderEnc4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
            rbx_metal::PrepareM4RenderDrawLocked(ctx, enc4);
            uint64_t ibAddr = (ibGpuAddr != 0ull
                ? ibGpuAddr
                : static_cast<uint64_t>([ibMtlBuf gpuAddress])) + ibEffOffset;
            [enc4 drawIndexedPrimitives:ToMetalPrimitive(primitive_type)
                             indexCount:effIndexCount
                              indexType:mType
                            indexBuffer:ibAddr
                      indexBufferLength:static_cast<NSUInteger>(ibLen)
                          instanceCount:instance_count
                             baseVertex:base_vertex
                           baseInstance:base_instance];
        }
    } else
#endif
    {
        [ctx->renderEnc drawIndexedPrimitives:ToMetalPrimitive(primitive_type)
                                   indexCount:effIndexCount
                                    indexType:mType
                                  indexBuffer:ibMtlBuf
                            indexBufferOffset:static_cast<NSUInteger>(ibEffOffset)
                                instanceCount:instance_count
                                   baseVertex:base_vertex
                                 baseInstance:base_instance];
    }
    uint64_t nextSeq = (preloadedNextSeq != 0ull)
        ? preloadedNextSeq
        : (ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u);
    rbx_metal::TouchBufferInActiveCmdLocked(
        ctx, it->second, nextSeq, index_offset, static_cast<uint64_t>(effIndexCount) * idxAlign, /*isWrite=*/false);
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
    return ExecuteDrawIndexedLocked(
        ctx, primitive_type, index_type, index_buffer, index_offset, index_count, instance_count, base_vertex, base_instance);
}

rbx_metal_status_t rbx_metal_cmd_submit_graphics_draw(
    rbx_metal_device_t device,
    const rbx_metal_draw_submit_t *submit,
    uint32_t *out_stage_flags) {
    if (!submit) return RBX_METAL_ERR_INVALID_ARG;
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;

    std::lock_guard<std::mutex> lock(ctx->mutex);
    uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
    uint32_t stageFlags = 0u;
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) {
        if (out_stage_flags) *out_stage_flags = 0u;
        return RBX_METAL_ERR_PIPELINE;
    }
    stageFlags |= 1u;

    const uint32_t flags = submit->flags;
    if ((flags & RBX_METAL_DRAW_FLAG_SET_PSO) != 0u) {
        rbx_metal_status_t st = ApplyRenderPipelineLocked(ctx, submit->pipeline);
        if (st != RBX_METAL_OK) {
            stageFlags |= 2u;
            if (!rbx_metal::HasActiveRenderEncLocked(ctx)) stageFlags &= ~1u;
            if (out_stage_flags) *out_stage_flags = stageFlags;
            return st;
        }
    }
    if ((flags & RBX_METAL_DRAW_FLAG_SET_VBS) != 0u && submit->vb_binds && submit->vb_count > 0u) {
        rbx_metal_status_t st = ApplyVertexBuffersBatchLocked(ctx, submit->vb_binds, submit->vb_count, nextSeq);
        if (st != RBX_METAL_OK) {
            if (!rbx_metal::HasActiveRenderEncLocked(ctx)) stageFlags &= ~1u;
            if (out_stage_flags) *out_stage_flags = stageFlags;
            return st;
        }
        stageFlags |= 16u;
    }
    if ((flags & RBX_METAL_DRAW_FLAG_SET_DS) != 0u) {
        ApplyDepthStencilStateLocked(ctx, &submit->depth_stencil, submit->front_stencil_ref, submit->back_stencil_ref);
    }
    if ((flags & RBX_METAL_DRAW_FLAG_SET_RASTER) != 0u) {
        ApplyRasterizerStateLocked(
            ctx,
            submit->cull_mode,
            submit->front_face,
            submit->depth_clip_mode,
            submit->fill_mode,
            submit->bias_slope,
            submit->bias_units,
            submit->bias_clamp);
    }
    if ((flags & RBX_METAL_DRAW_FLAG_SET_BLEND_COL) != 0u) {
        ApplyBlendColorLocked(ctx, submit->blend_r, submit->blend_g, submit->blend_b, submit->blend_a);
    }
    if ((flags & RBX_METAL_DRAW_FLAG_SET_VIEWPORTS) != 0u && submit->viewports && submit->viewport_count > 0u) {
        ApplyViewportsLocked(ctx, submit->viewports, submit->viewport_count);
    }
    if ((flags & RBX_METAL_DRAW_FLAG_SET_SCISSORS) != 0u && submit->scissors && submit->scissor_count > 0u) {
        ApplyScissorsLocked(ctx, submit->scissors, submit->scissor_count);
    }
    if ((flags & RBX_METAL_DRAW_FLAG_BIND_VS) != 0u) {
        uint32_t rp = 0u;
        rbx_metal_status_t st = ApplyStageBatchLocked(
            ctx,
            RBX_METAL_STAGE_VERTEX,
            submit->vs_shader,
            submit->vs_dirty_mask,
            submit->vs_items,
            submit->vs_item_count,
            submit->vs_buffer_sizes,
            submit->vs_buffer_size_count,
            &rp,
            nextSeq);
        if (st != RBX_METAL_OK || rp == 0u) {
            if (rp == 0u) stageFlags &= ~1u;
            if (out_stage_flags) *out_stage_flags = stageFlags;
            return (rp == 0u) ? RBX_METAL_ERR_PIPELINE : st;
        }
        stageFlags |= 4u;
    }
    if ((flags & RBX_METAL_DRAW_FLAG_BIND_FS) != 0u) {
        uint32_t rp = 0u;
        rbx_metal_status_t st = ApplyStageBatchLocked(
            ctx,
            RBX_METAL_STAGE_FRAGMENT,
            submit->fs_shader,
            submit->fs_dirty_mask,
            submit->fs_items,
            submit->fs_item_count,
            submit->fs_buffer_sizes,
            submit->fs_buffer_size_count,
            &rp,
            nextSeq);
        if (st != RBX_METAL_OK || rp == 0u) {
            if (rp == 0u) stageFlags &= ~1u;
            if (out_stage_flags) *out_stage_flags = stageFlags;
            return (rp == 0u) ? RBX_METAL_ERR_PIPELINE : st;
        }
        stageFlags |= 8u;
    }

    rbx_metal_status_t drawSt = RBX_METAL_OK;
    if ((flags & RBX_METAL_DRAW_FLAG_DO_DRAW) != 0u) {
        if ((flags & RBX_METAL_DRAW_FLAG_INDEXED) != 0u) {
            drawSt = ExecuteDrawIndexedLocked(
                ctx,
                submit->primitive_type,
                submit->index_type,
                submit->index_buffer,
                submit->index_offset,
                submit->count,
                submit->instance_count,
                submit->base_vertex,
                submit->base_instance,
                nextSeq);
        } else {
            drawSt = ExecuteDrawLocked(
                ctx,
                submit->primitive_type,
                submit->vertex_or_index_start,
                submit->count,
                submit->instance_count,
                submit->base_instance);
        }
    }
    if (!rbx_metal::HasActiveRenderEncLocked(ctx)) {
        stageFlags &= ~1u;
    }
    if (out_stage_flags) {
        *out_stage_flags = stageFlags;
    }
    return drawSt;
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
        if (!rbx_metal::HasActiveRenderEncLocked(ctx)) {
            return RBX_METAL_ERR_PIPELINE;
        }
        if (!ctx->boundRenderPso) {
            ctx->droppedDrawCalls.fetch_add(1u, std::memory_order_relaxed);
            return RBX_METAL_ERR_INVALID_ARG;
        }
        FlushDirtyFallbackForBufferLocked(ctx, indirect_buffer);
        if (!rbx_metal::HasActiveRenderEncLocked(ctx) || !ctx->boundRenderPso) return RBX_METAL_ERR_PIPELINE;
        if (!SyncInPassShadowsForDrawLocked(ctx)) {
            return RBX_METAL_ERR_PIPELINE;
        }
        uint64_t vbNextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        if (!PrepareBoundVertexBuffersForDrawLocked(
                ctx, /*isNonIndexed=*/false, 0u, 0u, 0u, 0u, vbNextSeq)) {
            return RBX_METAL_ERR_PIPELINE;
        }
        auto it = ctx->buffers.find(indirect_buffer);
        if (it == ctx->buffers.end() || !it->second.buffer ||
            indirect_offset >= it->second.sizeBytes || (indirect_offset % 4ull) != 0ull ||
            (it->second.sizeBytes - indirect_offset) < 16ull) {
            return RBX_METAL_ERR_INVALID_ARG;
        }
        id<MTLBuffer> indMtlBuf = it->second.buffer;
        uint64_t indGpuAddr = it->second.gpuAddress;
        uint64_t indEffOffset = indirect_offset;
        if (!it->second.inPassShadows.empty()) {
            __unsafe_unretained id<MTLBuffer> sBuf = nil;
            uint64_t sAddr = 0ull;
            uint64_t sOff = 0ull;
            auto lk = ResolveInPassBufferForReadLocked(
                ctx, it->second, indirect_offset, 16ull, &sBuf, &sAddr, &sOff, nullptr);
            if (lk == rbx_metal::InPassShadowLookup::Partial) {
                ctx->m4SplitIdx.fetch_add(1u, std::memory_order_relaxed);
                rbx_metal::EndActiveEncodersLocked(ctx);
                return RBX_METAL_ERR_PIPELINE;
            }
            if (lk == rbx_metal::InPassShadowLookup::Covered && sBuf) {
                indMtlBuf = sBuf;
                indGpuAddr = sAddr;
                indEffOffset = sOff;
            }
        }
        EnsureBoundRenderBuffersLocked(ctx);
#if RBX_HAS_METAL4_SDK
        if (ctx->renderEnc4) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
                rbx_metal::PrepareM4RenderDrawLocked(ctx, enc4, /*isIndirect=*/true);
                uint64_t indAddr = (indGpuAddr != 0ull
                    ? indGpuAddr
                    : static_cast<uint64_t>([indMtlBuf gpuAddress])) + indEffOffset;
                [enc4 drawPrimitives:ToMetalPrimitive(primitive_type)
                      indirectBuffer:indAddr];
            }
        } else
#endif
        {
            [ctx->renderEnc drawPrimitives:ToMetalPrimitive(primitive_type)
                            indirectBuffer:indMtlBuf
                      indirectBufferOffset:static_cast<NSUInteger>(indEffOffset)];
        }
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        rbx_metal::TouchBufferInActiveCmdLocked(
            ctx, it->second, nextSeq, indirect_offset, 16ull, /*isWrite=*/false);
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
        if (!rbx_metal::HasActiveRenderEncLocked(ctx)) {
            return RBX_METAL_ERR_PIPELINE;
        }
        if (!ctx->boundRenderPso) {
            ctx->droppedDrawCalls.fetch_add(1u, std::memory_order_relaxed);
            return RBX_METAL_ERR_INVALID_ARG;
        }
        FlushDirtyFallbackForBufferLocked(ctx, index_buffer);
        FlushDirtyFallbackForBufferLocked(ctx, indirect_buffer);
        if (!rbx_metal::HasActiveRenderEncLocked(ctx) || !ctx->boundRenderPso) return RBX_METAL_ERR_PIPELINE;
        if (!SyncInPassShadowsForDrawLocked(ctx)) {
            return RBX_METAL_ERR_PIPELINE;
        }
        uint64_t vbNextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        if (!PrepareBoundVertexBuffersForDrawLocked(
                ctx, /*isNonIndexed=*/false, 0u, 0u, 0u, 0u, vbNextSeq)) {
            return RBX_METAL_ERR_PIPELINE;
        }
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
        uint64_t availIndices = (ibIt->second.sizeBytes - index_offset) / idxAlign;
        if (availIndices == 0ull) {
            return RBX_METAL_OK;
        }
        id<MTLBuffer> ibMtlBuf = ibIt->second.buffer;
        uint64_t ibGpuAddr = ibIt->second.gpuAddress;
        uint64_t ibEffOffset = index_offset;
        uint64_t ibLen = availIndices * idxAlign;
        if (!ibIt->second.inPassShadows.empty()) {
            __unsafe_unretained id<MTLBuffer> sBuf = nil;
            uint64_t sAddr = 0ull;
            uint64_t sOff = 0ull;
            uint64_t sSpanClamp = 0ull;
            auto lk = ResolveInPassBufferForReadLocked(
                ctx, ibIt->second, index_offset, ibLen, &sBuf, &sAddr, &sOff, &sSpanClamp);
            if (lk == rbx_metal::InPassShadowLookup::Partial) {
                ctx->m4SplitIdx.fetch_add(1u, std::memory_order_relaxed);
                rbx_metal::EndActiveEncodersLocked(ctx);
                return RBX_METAL_ERR_PIPELINE;
            }
            if (lk == rbx_metal::InPassShadowLookup::Covered && sBuf) {
                ibMtlBuf = sBuf;
                ibGpuAddr = sAddr;
                ibEffOffset = sOff;
                ibLen = std::min<uint64_t>(ibLen, sSpanClamp);
            }
        }
        __unsafe_unretained id<MTLBuffer> indMtlBuf = indIt->second.buffer;
        uint64_t indGpuAddr = indIt->second.gpuAddress;
        uint64_t indEffOffset = indirect_offset;
        if (!indIt->second.inPassShadows.empty()) {
            __unsafe_unretained id<MTLBuffer> sBuf = nil;
            uint64_t sAddr = 0ull;
            uint64_t sOff = 0ull;
            auto lk = ResolveInPassBufferForReadLocked(
                ctx, indIt->second, indirect_offset, 20ull, &sBuf, &sAddr, &sOff, nullptr);
            if (lk == rbx_metal::InPassShadowLookup::Partial) {
                ctx->m4SplitIdx.fetch_add(1u, std::memory_order_relaxed);
                rbx_metal::EndActiveEncodersLocked(ctx);
                return RBX_METAL_ERR_PIPELINE;
            }
            if (lk == rbx_metal::InPassShadowLookup::Covered && sBuf) {
                indMtlBuf = sBuf;
                indGpuAddr = sAddr;
                indEffOffset = sOff;
            }
        }
        EnsureBoundRenderBuffersLocked(ctx);
        MTLIndexType mType = (index_type != 0u) ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
#if RBX_HAS_METAL4_SDK
        if (ctx->renderEnc4) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                id<MTL4RenderCommandEncoder> enc4 = (id<MTL4RenderCommandEncoder>)ctx->renderEnc4;
                rbx_metal::PrepareM4RenderDrawLocked(ctx, enc4, /*isIndirect=*/true);
                uint64_t ibAddr = (ibGpuAddr != 0ull
                    ? ibGpuAddr
                    : static_cast<uint64_t>([ibMtlBuf gpuAddress])) + ibEffOffset;
                uint64_t indAddr = (indGpuAddr != 0ull
                    ? indGpuAddr
                    : static_cast<uint64_t>([indMtlBuf gpuAddress])) + indEffOffset;
                [enc4 drawIndexedPrimitives:ToMetalPrimitive(primitive_type)
                                  indexType:mType
                                indexBuffer:ibAddr
                          indexBufferLength:static_cast<NSUInteger>(ibLen)
                             indirectBuffer:indAddr];
            }
        } else
#endif
        {
            [ctx->renderEnc drawIndexedPrimitives:ToMetalPrimitive(primitive_type)
                                        indexType:mType
                                      indexBuffer:ibMtlBuf
                                indexBufferOffset:static_cast<NSUInteger>(ibEffOffset)
                                   indirectBuffer:indMtlBuf
                             indirectBufferOffset:static_cast<NSUInteger>(indEffOffset)];
        }
        uint64_t nextSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) + 1u;
        rbx_metal::TouchBufferInActiveCmdLocked(
            ctx, ibIt->second, nextSeq, index_offset, availIndices * idxAlign, /*isWrite=*/false);
        rbx_metal::TouchBufferInActiveCmdLocked(
            ctx, indIt->second, nextSeq, indirect_offset, 20ull, /*isWrite=*/false);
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
    if (!rbx_metal::HasActiveComputeEncLocked(ctx) || !ctx->boundComputePso) return RBX_METAL_ERR_INVALID_ARG;

    SyncInPassShadowsForComputeLocked(ctx);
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
#if RBX_HAS_METAL4_SDK
    if (ctx->computeEnc4) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            id<MTL4ComputeCommandEncoder> enc4 = (id<MTL4ComputeCommandEncoder>)ctx->computeEnc4;
            rbx_metal::PrepareM4ComputeDispatchBarrierLocked(ctx, enc4);
            [enc4 dispatchThreadgroups:MTLSizeMake(gx, gy, gz)
                 threadsPerThreadgroup:MTLSizeMake(lx, ly, lz)];
        }
    } else
#endif
    {
        [ctx->computeEnc dispatchThreadgroups:MTLSizeMake(gx, gy, gz)
                        threadsPerThreadgroup:MTLSizeMake(lx, ly, lz)];
    }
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

#if RBX_HAS_METAL4_SDK
        if (ctx->computeEnc4) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                // Defer barrier lazily until the next actual compute dispatch or blit so
                // trailing memory barriers before endEncoding never emit dangling workless barriers.
                ctx->m4ComputeEncExplicitBarrierAfter |= ctx->m4ComputeEncDirtyStages;
                return RBX_METAL_OK;
            }
        } else if (ctx->renderEnc4) {
            if (@available(iOS 26.0, macOS 26.0, *)) {
                if (scope_flags == 1u) {
                    if (ctx->m4RenderEncHadDraw) {
                        ctx->m4RenderEncPendingVertexBarrier = true;
                    }
                } else {
                    rbx_metal::EndActiveEncodersLocked(ctx);
                }
                return RBX_METAL_OK;
            }
        }
#endif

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
        std::unique_lock<std::mutex> lock(ctx->mutex);
        if (wait_completed == 2u) {
            if (!ctx->flushBeforeNextRenderPass) {
                return RBX_METAL_ERR_CANCELLED;
            }
            ctx->flushBeforeNextRenderPass = false;
            if (!rbx_metal::HasActiveCmdLocked(ctx) &&
                !rbx_metal::HasPendingPreloadLocked(ctx) &&
                ctx->inPassShadowBufHandles.empty() &&
                ctx->dirtyFallbackTextures.empty()) {
                return RBX_METAL_ERR_CANCELLED;
            }
            return rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
        }
        rbx_metal_status_t st = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
        if (st != RBX_METAL_OK) return st;
        if (wait_completed) {
            return rbx_metal::WaitLastSubmittedWorkUnlocked(lock, ctx, "flush");
        }
        return RBX_METAL_OK;
    }
}

static bool TryFastSignalSyncWithoutCmdLocked(rbx_metal::DeviceContext *ctx) {
    if (!ctx ||
        ctx->pendingSignalSync == 0ull ||
        rbx_metal::HasActiveCmdLocked(ctx) ||
        rbx_metal::HasPendingPreloadLocked(ctx) ||
        !ctx->inPassShadowBufHandles.empty() ||
        !ctx->dirtyFallbackTextures.empty()) {
        return false;
    }
    const uint64_t target = ctx->pendingSignalSync;
    const uint64_t prevSub = ctx->lastSubmittedSync.load(std::memory_order_acquire);
    const uint64_t completedSeq = rbx_metal::RefreshCompletedCmdSeqLocked(ctx);
    const uint64_t committedSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire);
    const bool preloadIdle = !rbx_metal::HasLastPreloadInFlightLocked(ctx);
    if (preloadIdle && completedSeq >= committedSeq) {
        if (ctx->sharedEvent && [ctx->sharedEvent signaledValue] < target) {
            ctx->sharedEvent.signaledValue = target;
        }
        uint64_t curSub = prevSub;
        while (target > curSub &&
               !ctx->lastSubmittedSync.compare_exchange_weak(curSub, target, std::memory_order_release)) {
        }
        rbx_metal::AdvanceCompletedSync(ctx->asyncState, target);
        ctx->pendingSignalSync = 0ull;
        ctx->flushBeforeNextRenderPass = false;
        return true;
    }
#if RBX_HAS_METAL4_SDK
    rbx_metal::MaybeFallbackMetal4ToMetal3Locked(ctx);
    if (ctx->useMetal4Commands && ctx->queue4 && ctx->sharedEvent) {
        if (@available(iOS 26.0, macOS 26.0, *)) {
            if (target > prevSub) {
                [(id<MTL4CommandQueue>)ctx->queue4 signalEvent:ctx->sharedEvent value:target];
                uint64_t curSub = prevSub;
                while (target > curSub &&
                       !ctx->lastSubmittedSync.compare_exchange_weak(curSub, target, std::memory_order_release)) {
                }
            }
            ctx->pendingSignalSync = 0ull;
            ctx->flushBeforeNextRenderPass = false;
            return true;
        }
    }
#endif
    return false;
}

rbx_metal_status_t rbx_metal_sync_signal(
    rbx_metal_device_t device,
    uint64_t sync_id,
    uint8_t flush_now) {
    rbx_metal::DeviceContext *ctx = rbx_metal::FromHandle(device);
    if (!ctx) return RBX_METAL_ERR_NO_DEVICE;
    std::lock_guard<std::mutex> lock(ctx->mutex);
    ctx->pendingSignalSync = std::max(ctx->pendingSignalSync, sync_id);
    if (ctx->asyncState && ctx->asyncState->backgrounded.load(std::memory_order_acquire)) {
        if (sync_id > 0 && ctx->sharedEvent) {
            ctx->lastSubmittedSync.store(sync_id, std::memory_order_release);
            ctx->asyncState->lastCompletedSync.store(sync_id, std::memory_order_release);
            ctx->pendingSignalSync = 0;
        }
        ctx->flushBeforeNextRenderPass = false;
        return RBX_METAL_OK;
    }
    uint64_t waitTarget = ctx->asyncState
        ? ctx->asyncState->waitingSyncTarget.load(std::memory_order_acquire)
        : 0ull;
    bool waiterNeedFlush = (waitTarget > 0ull) && (ctx->pendingSignalSync >= waitTarget);
    if (flush_now == 1u) {
        @autoreleasepool {
            if (TryFastSignalSyncWithoutCmdLocked(ctx)) {
                return RBX_METAL_OK;
            }
            if (!rbx_metal::HasActiveCmdLocked(ctx)) {
                if (!rbx_metal::EnsureActiveCommandBufferLocked(ctx)) return RBX_METAL_ERR_INTERNAL;
            }
            return rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
        }
    }
    if (flush_now == 2u) {
        if (rbx_metal::HasActiveRenderEncLocked(ctx)) {
            ctx->urgentFlushRequested.store(true, std::memory_order_release);
            return RBX_METAL_OK;
        }
        @autoreleasepool {
            if (TryFastSignalSyncWithoutCmdLocked(ctx)) {
                return RBX_METAL_OK;
            }
            if (!rbx_metal::HasActiveCmdLocked(ctx)) {
                if (!rbx_metal::EnsureActiveCommandBufferLocked(ctx)) return RBX_METAL_ERR_INTERNAL;
            }
            return rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
        }
    }
    if (flush_now == 3u) {
        if (waiterNeedFlush) {
            if (rbx_metal::HasActiveRenderEncLocked(ctx)) {
                ctx->urgentFlushRequested.store(true, std::memory_order_release);
                return RBX_METAL_OK;
            }
            @autoreleasepool {
                if (TryFastSignalSyncWithoutCmdLocked(ctx)) {
                    return RBX_METAL_OK;
                }
                if (!rbx_metal::HasActiveCmdLocked(ctx)) {
                    if (!rbx_metal::EnsureActiveCommandBufferLocked(ctx)) return RBX_METAL_ERR_INTERNAL;
                }
                return rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
            }
        }
        if (!TryFastSignalSyncWithoutCmdLocked(ctx)) {
            ctx->flushBeforeNextRenderPass = true;
        }
        return RBX_METAL_OK;
    }
    if (waiterNeedFlush) {
        if (rbx_metal::HasActiveRenderEncLocked(ctx)) {
            ctx->urgentFlushRequested.store(true, std::memory_order_release);
            return RBX_METAL_OK;
        }
        @autoreleasepool {
            if (TryFastSignalSyncWithoutCmdLocked(ctx)) {
                return RBX_METAL_OK;
            }
            if (!rbx_metal::HasActiveCmdLocked(ctx)) {
                if (!rbx_metal::EnsureActiveCommandBufferLocked(ctx)) return RBX_METAL_ERR_INTERNAL;
            }
            return rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
        }
    }
    (void)TryFastSignalSyncWithoutCmdLocked(ctx);
    return RBX_METAL_OK;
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
            bool pendingRenderPassGrace = false;
            bool syncSubmitted = false;
            {
                std::unique_lock<std::mutex> lock(ctx->mutex);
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
                    bool hasRenderEnc = rbx_metal::HasActiveRenderEncLocked(ctx);
                    // Measure grace strictly from waitStart (never reset by new renderPassStartedAt)
                    // so back-to-back render passes cannot starve WaitSync / NoteGuestFlushWaits.
                    // 1 ms lets typical active TBDR passes finish and flush via urgentFlushRequested
                    // at rbx_metal_cmd_end_render_pass without splitting them cross-thread mid-pass.
                    bool graceElapsed = (now - waitStart) >= std::chrono::milliseconds(1);
                    if (!hasRenderEnc) {
                        if (!TryFastSignalSyncWithoutCmdLocked(ctx)) {
                            if (!rbx_metal::HasActiveCmdLocked(ctx)) {
                                rbx_metal::EnsureActiveCommandBufferLocked(ctx);
                            }
                            if (rbx_metal::HasActiveCmdLocked(ctx)) {
                                rbx_metal_status_t st = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
                                if (st != RBX_METAL_OK) {
                                    clearWaitTarget();
                                    return st;
                                }
                            }
                        }
                    } else {
                        ctx->urgentFlushRequested.store(true, std::memory_order_release);
                        if (graceElapsed && rbx_metal::HasActiveCmdLocked(ctx)) {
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
                    rbx_metal::WaitLastSubmittedWorkUnlocked(lock, ctx, "syncWait");
                }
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
                ? 1ull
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
        if (ctx->pendingSignalSync > 0ull &&
            !rbx_metal::HasActiveCmdLocked(ctx) &&
            ctx->dirtyFallbackTextures.empty()) {
            uint64_t completedSeq = ctx->asyncState
                ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                : 0ull;
            uint64_t committedSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire);
            bool preloadIdle = (!rbx_metal::HasPendingPreloadLocked(ctx)) &&
                               (!rbx_metal::HasLastPreloadInFlightLocked(ctx));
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
        rec.submitSeq = 0ull;
        rec.submitM4Tick = 0ull;
        rec.lastUsedCmdSeq = 0ull;
        rec.lastUsedM4Tick = 0ull;
        rec.usedInActiveCmd = 0u;
        rec.noGpuWrites = 0u;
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
        if (it->second.ended != 0u && it->second.submitSeq == 0ull && it->second.noGpuWrites == 0u && ctx->pendingEndedQueries > 0u) {
            ctx->pendingEndedQueries--;
        }
        it->second.ended = 0u;
        it->second.usedInRenderPass = 0u;
        it->second.retiredSamples = 0ull;
        it->second.primarySlotRetireSeq = 0ull;
        it->second.submitSeq = 0ull;
        it->second.submitM4Tick = 0ull;
        it->second.lastUsedCmdSeq = 0ull;
        it->second.lastUsedM4Tick = 0ull;
        it->second.usedInActiveCmd = 0u;
        it->second.noGpuWrites = 0u;
        it->second.signalAtEnd = 0ull;
        if (!it->second.extraSlots.empty()) {
            uint64_t completed = ctx->asyncState
                ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                : 0ull;
            uint64_t retireSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) +
                                 ((rbx_metal::HasActiveCmdLocked(ctx) || rbx_metal::HasPendingPreloadLocked(ctx)) ? 1ull : 0ull);
            uint64_t doneM4 = rbx_metal::Metal4CompletedTickLocked(ctx);
            uint64_t retireM4 = rbx_metal::NextRetireM4TickLocked(ctx);
            bool deferRelease = (retireSeq > 0ull && completed < retireSeq) ||
                                (retireM4 > 0ull && doneM4 < retireM4);
            for (const auto &extra : it->second.extraSlots) {
                if (extra.slot < ctx->visibilitySlotInUse.size()) {
                    if (deferRelease) {
                        ctx->deferredVisibilitySlotReleases.push_back(
                            rbx_metal::DeferredVisibilitySlotRelease{extra.slot, retireSeq, retireM4});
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
        if (rbx_metal::HasActiveRenderEncLocked(ctx) && ctx->activeRenderPassHasVisibilityBuffer && ctx->visibilityBuffer) {
            BindQuerySlotForRenderPassLocked(ctx, it->second);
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
        if (rbx_metal::HasActiveRenderEncLocked(ctx) && ctx->activeRenderPassHasVisibilityBuffer) {
            SetRenderVisibilityModeLocked(ctx, MTLVisibilityResultModeDisabled, 0);
        }
        if (ctx->activeQueryHandle == query) {
            ctx->activeQueryHandle = 0;
        }
        bool wasPending = (it->second.ended != 0u && it->second.submitSeq == 0ull && it->second.noGpuWrites == 0u);
        it->second.ended = 1u;
        it->second.signalAtEnd = ctx->lastSubmittedSync.load(std::memory_order_acquire) + 1u;
        if (it->second.usedInRenderPass == 0u && it->second.extraSlots.empty()) {
            it->second.noGpuWrites = 1u;
            it->second.submitSeq = 0ull;
            it->second.submitM4Tick = 0ull;
            it->second.usedInActiveCmd = 0u;
        } else if (it->second.usedInActiveCmd != 0u && rbx_metal::HasActiveCmdLocked(ctx)) {
            it->second.noGpuWrites = 0u;
            it->second.submitSeq = 0ull;
            it->second.submitM4Tick = 0ull;
        } else {
            it->second.noGpuWrites = 0u;
            it->second.submitSeq = (it->second.lastUsedCmdSeq > 0ull)
                ? it->second.lastUsedCmdSeq
                : ctx->lastCommittedCmdSeq.load(std::memory_order_acquire);
            it->second.submitM4Tick = (it->second.lastUsedM4Tick > 0ull)
                ? it->second.lastUsedM4Tick
                : ctx->lastSubmittedM4Tick;
            it->second.usedInActiveCmd = 0u;
        }
        bool nowPending = (it->second.submitSeq == 0ull && it->second.noGpuWrites == 0u);
        if (!wasPending && nowPending) {
            ctx->pendingEndedQueries++;
        } else if (wasPending && !nowPending && ctx->pendingEndedQueries > 0u) {
            ctx->pendingEndedQueries--;
        }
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

    @autoreleasepool {
        std::unique_lock<std::mutex> lock(ctx->mutex);
        auto it = ctx->queries.find(query);
        if (it == ctx->queries.end()) return RBX_METAL_ERR_INVALID_ARG;
        auto isCompleteLocked = [&](const rbx_metal::QueryRecord &q) -> bool {
            if (q.ended == 0u) return false;
            if (q.noGpuWrites != 0u) return true;
            uint64_t completedSeq = ctx->asyncState
                ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
                : 0ull;
            if (q.submitSeq > 0ull) {
                if (ctx->useMetal4Commands && q.submitM4Tick > 0ull) {
                    return rbx_metal::Metal4CompletedTickLocked(ctx) >= q.submitM4Tick ||
                           completedSeq >= q.submitSeq;
                }
                return completedSeq >= q.submitSeq;
            }
            return !rbx_metal::HasActiveCmdLocked(ctx) &&
                   completedSeq >= ctx->lastCommittedCmdSeq.load(std::memory_order_acquire);
        };
        if (wait_ready && !isCompleteLocked(it->second)) {
            if (it->second.submitSeq == 0ull && it->second.noGpuWrites == 0u &&
                rbx_metal::HasActiveCmdLocked(ctx)) {
                rbx_metal_status_t st = rbx_metal::CommitActiveCommandBufferLocked(ctx, false);
                if (st != RBX_METAL_OK) return st;
                it = ctx->queries.find(query);
                if (it == ctx->queries.end()) return RBX_METAL_ERR_INVALID_ARG;
            }
            if (!isCompleteLocked(it->second)) {
                if (ctx->useMetal4Commands && it->second.submitM4Tick > 0ull) {
                    rbx_metal::Metal4WaitTickUnlocked(lock, ctx, it->second.submitM4Tick);
                } else {
                    rbx_metal::WaitLastSubmittedWorkUnlocked(lock, ctx, "queryRead");
                }
                it = ctx->queries.find(query);
                if (it == ctx->queries.end()) return RBX_METAL_ERR_INVALID_ARG;
            }
        }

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
            *out_ready = (wait_ready != 0u || isCompleteLocked(it->second)) ? 1u : 0u;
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
            if (rbx_metal::HasActiveRenderEncLocked(ctx) && ctx->activeRenderPassHasVisibilityBuffer) {
                SetRenderVisibilityModeLocked(ctx, MTLVisibilityResultModeDisabled, 0);
            }
            ctx->activeQueryHandle = 0;
        }
    uint64_t completed = ctx->asyncState
        ? ctx->asyncState->completedCmdSeq.load(std::memory_order_acquire)
        : 0ull;
    uint64_t retireSeq = ctx->lastCommittedCmdSeq.load(std::memory_order_acquire) +
                         ((rbx_metal::HasActiveCmdLocked(ctx) || rbx_metal::HasPendingPreloadLocked(ctx)) ? 1ull : 0ull);
    uint64_t doneM4 = rbx_metal::Metal4CompletedTickLocked(ctx);
    uint64_t retireM4 = rbx_metal::NextRetireM4TickLocked(ctx);
    bool deferRelease = (retireSeq > 0ull && completed < retireSeq) ||
                        (retireM4 > 0ull && doneM4 < retireM4);
    if (it->second.slot < ctx->visibilitySlotInUse.size()) {
        if (deferRelease) {
            ctx->deferredVisibilitySlotReleases.push_back(
                rbx_metal::DeferredVisibilitySlotRelease{it->second.slot, retireSeq, retireM4});
        } else {
            ctx->visibilitySlotInUse[it->second.slot] = 0u;
        }
    }
    for (const auto &extra : it->second.extraSlots) {
        if (extra.slot < ctx->visibilitySlotInUse.size()) {
            if (deferRelease) {
                ctx->deferredVisibilitySlotReleases.push_back(
                    rbx_metal::DeferredVisibilitySlotRelease{extra.slot, retireSeq, retireM4});
            } else {
                ctx->visibilitySlotInUse[extra.slot] = 0u;
            }
        }
    }
    if (it->second.ended != 0u && it->second.submitSeq == 0ull && it->second.noGpuWrites == 0u && ctx->pendingEndedQueries > 0u) {
        ctx->pendingEndedQueries--;
    }
    ctx->queries.erase(it);
    }
}

} // extern "C"
